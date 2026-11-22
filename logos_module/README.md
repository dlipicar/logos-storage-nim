# storage_module

The Logos Core module over the storage library. Its contract is `storage_module.cddl`, its
configuration schema is `storage_module_configuration.cddl`, and `generated/` holds the kit that
`lcn-gen kit --confined --async-api` writes from them (do not edit it).

Until the lift, the module builds in path mode against an SDK installed by hand. `logos_sdk.pin` names
that install, and storage's `storage.nimble` and `nimble.lock` stay upstream's ([DECISIONS I128]).

This README is not complete yet: N-4.5 completes it (N-4 plan §1 item 11, §6). It states so far:

## Start: a stalled bootstrap node and the startup deadline

`_init` returns once storage's own `start` has, and `storage.start` after a `storage.stop` answers the
same way. That `start` waits for its AutoNAT dials to the bootstrap nodes, made concurrently. A
bootstrap node that accepts and never answers holds it for one dial timeout, about 60 s (measured by
`tests/test_readiness`'s stalled-node case). With a startup deadline under about 65 s, a start against
a stalled bootstrap node fails: the Runtime moves the instance to `error`. The Runtime's default
`startup_deadline_ms` is 120 s. Readiness begins at `_init`'s return, and
`fetch.network_phase_timeout_ms` bounds only the wait for evidence after it ([DECISIONS G136, G427]).
L1, storage's start split in two, was dropped under the owner's rule (2026-11-22): the module wraps
storage as it is.

## NAT: the default address

When `network.nat` is absent, it is `extip` at a default address. The module then never sends a
port-mapping request (UPnP, NAT-PMP or PCP), and storage builds no port mapper. The inner node finds the
address at each start, `_init` and every `storage.start` after a stop, in this order, each failure
leading to the next ([DECISIONS G426]; `src/module/natdefault.nim`):
1. the listen address, when it is not a wildcard;
2. the local address toward the first bootstrap address that is an IP literal of the listen address's
   family;
3. with bootstrap nodes, the local address toward a documentation address of the listen family,
   `192.0.2.1` (RFC 5737) or `2001:db8::1` (RFC 3849): the default route's interface;
4. otherwise, or with no bootstrap node, 127.0.0.1.

The local addresses come from a connected UDP socket, which sends no packet, and no name is ever looked
up: a bootstrap address named by DNS is skipped. A step fails when there is no route, and step 3 also
when the answer is a loopback or unspecified address. On IPv6, a link-local answer fails too.

With no external address, the node announces its interface address. Behind NAT, such a node
downloads but cannot serve: no peer can reach it. A node that started with no network announces
127.0.0.1 until its next start. A node that must serve sets `network.nat` to
`{extip: <its external address>}`, or to `auto`, which maps a port on the router when AutoNAT finds
the node unreachable. `auto` needs a bootstrap node, and `autonat_server` and `relay_server` need an
explicit `extip`.

## Bumping storage

At each bump of the storage pin, re-read storage's `start` and `stop` (`storage/storage.nim`).
Storage's `stop` does nothing after a `start` that failed, and a `stop` that fails can skip the rest.
Either way, `close` would shut the stores under maintenance's armed timer, and its next tick crashes
the process (upstream draft #208). So after either failure the module stops storage's parts itself
(`stopParts` in `src/module/innernode.nim`): maintenance first, each stop guarded on its own, and the
switch's stop raced against 5 s ([DECISIONS G432]). It reads two private fields, `maintenance` and
`mixTransport`, through `privateAccess`. A rename fails the module's build, but a new part, or a new
order of start or stop, would not, so it needs this reading. `tests/test_innernode`'s failed-start
case shows the remedy.

## Readiness: one tick after `_init`, and the limit for a vanished host

`ready` never comes inside `_init`. The readiness poll's first tick comes one tick, 1 s, after `_init`
returns, so a change is always published after `_init` or `storage.start` has returned. A node with a
reachable bootstrap node is `ready` about 1 s after `_init`: over `tests/test_module_cycles`' 50 cycles,
the median was 1008 ms on Linux and 1030 ms on the Mac ([DECISIONS G427]).

A peer whose machine vanishes sends no close. Its connection stays open until libp2p's five-minute
idle timeout, so `offline` can come up to about 5.5 minutes after such a loss ([DECISIONS G427];
`src/module/readiness.nim`).

## `library_version` in a build without storage's git history

`library_version` answers storage's `storageVersion` and `storageRevision` (`storage/conf.nim`). Storage
computes them at compile time by running `git describe --tags --abbrev=0` and `git rev-parse --short
HEAD` in the directory of `storage/`. Git's error text comes back as the result, so the module
checks both values before answering ([IMPL]; `versionText` and `revisionText` in
`src/storage_module.nim`):

| Where storage's sources are | `version` | `revision` |
|---|---|---|
| a git checkout of storage, with tags | the last tag | the short commit |
| a git checkout without tags (a fork, a `--no-tags` clone) | `untagged build` | the short commit |
| no git history (a tree from `git archive`, a tarball, a Nix source, a global Nimble install) | `untagged build` | `unknown` |

`version` is `untagged build` when storage's text is empty, longer than 64 characters, contains
whitespace, or starts with git's `fatal:`. `untagged build` is storage's own wording for a build with no
tag. `revision` is `unknown` unless the text is 4 to 40 hexadecimal digits. Both answers stay within
the contract's `tstr .size (1..64)`.

The module cannot correct one case: storage installed by Nimble in local deps mode
(`nimbledeps/pkgs2/…`) inside another project's git tree. Git then answers for that project, so
`library_version` gives its tag and commit, which look like valid values. This matters after the lift
if the module takes storage that way. The upstream draft is #203.

## Development: a worktree's `nimbledeps`

A worktree of this branch takes storage's installed dependencies from the main checkout. The SDK's
program is the exception: it comes from the branch's own pin.
- `nimble.paths`: copied from the main checkout, with its `logos_sdk` line naming the install that
  `logos_sdk.pin` names, `pkgs2/logos_sdk-<version>-<install_sha1>`. It is not committed.
- `nimbledeps/`: a directory of the worktree's own, not a link to the main checkout's. `pkgs2`,
  `nimbledata2.json`, `packages_official.json` and `official-nim-releases.json` are links to the main
  checkout's. `bin/` is its own, and its `lcn-gen` links to
  `../pkgs2/logos_sdk-<version>-<install_sha1>/lcn-gen`; `leveldbtool` and `ntu` link to the same
  targets as the main checkout's.

The pin belongs to the branch, so its program does too. The main checkout's `bin/lcn-gen` follows the
last SDK installed there, which can be another branch's. `tests/test_installs_match_lock` fails when
`lcn-gen` resolves into an install other than the pinned one, and skips when there is no `lcn-gen` (a
machine that only runs the suites, where nothing regenerates the kit).

A machine that only runs the suites still keeps the SDK as a Nimble install: a copy in a directory
named `pkgs2`, as `pkgs2/logos_sdk-<version>-<install_sha1>`, which `nimble.paths` names. The SDK's
lockcheck reads the name, version and checksum from that path, so a copy anywhere else is no
install, and the suite fails.
