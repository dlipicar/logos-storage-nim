# storage_module

The Logos Core module over the storage library. Its contract is `storage_module.cddl`, its
configuration schema is `storage_module_configuration.cddl`, and `generated/` holds the kit that
`lcn-gen kit --confined --async-api` writes from them (do not edit it).

Until the lift, the module builds in path mode against an SDK installed by hand. `logos_sdk.pin` names
that install, and storage's `storage.nimble` and `nimble.lock` stay upstream's ([DECISIONS I128]).

This README is not complete yet: N-4.5 completes it (N-4 plan §1 item 11, §6). It states so far:

## Readiness: the limit for a vanished host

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
