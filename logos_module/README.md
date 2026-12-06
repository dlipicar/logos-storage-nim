# storage_module

The Logos Core module over the storage library. Its contract is `storage_module.cddl`, its
configuration schema is `storage_module_configuration.cddl`, and `generated/` holds the kit that
`lcn-gen kit --confined --async-api` writes from them (do not edit it).

Until the lift, the module builds in path mode against an SDK installed by hand. `logos_sdk.pin` names
that install, and storage's `storage.nimble` and `nimble.lock` stay upstream's ([DECISIONS I128]). The
Nix package needs neither: it builds against its core input's SDK ("The Nix package", below).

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

## Serving `lcn.storage_fetch`

The module serves the Package Manager's reads (`src/module/fetchserve.nim`; [DECISIONS G428]):
- **The locator** is the binary form of a manifest CID: CIDv1, storage's manifest codec. Bytes that
  are not a CID, or a CID of another codec, answer `invalid-locator`. A manifest CID whose bytes do not
  decode as a manifest answers `unavailable` ([DECISIONS G5]).
- **The bytes go back in the call's own Response,** over the caller's route. Nothing relays them
  through the Runtime.
- **Reads retrieve an object from its start.** A read that misses a block waits on the object's one
  background download, which all reads of the object share. A read at an offset waits for the bytes
  before it, so a consumer that reads in order waits only for its own range.
- **The bounds.** A manifest lookup waits at most `fetch.lookup_timeout_ms` (60 s; over mix,
  `fetch.private_lookup_timeout_ms`, 120 s) and is cancelled then. A direct read then waits
  `fetch.read_timeout_ms` (60 s) for its blocks; a private read waits until 180 s after its call
  began. A read at its bound answers `unavailable`, and its `detail` says how many blocks the download
  holds. The download goes on, and a retry of the same offset joins it.
- **The longest call, at the defaults:** `stat_object` 60 s direct and 120 s private (the lookup bound);
  `read_object` 120 s and 180 s (the lookup bound plus `fetch.read_timeout_ms`). A consumer's per-call
  deadline sits above these (the Package Manager's `read_deadline_ms`, 300 s by default), so a deployment
  that raises the bounds raises the consumer's deadline too: nothing checks the two against each other.
- **The module's own downloads.** With no read waiting, one ends after `fetch.download_idle_ms`
  (30 s). A cancelled read that was the only one waiting ends it at once. At most four run at once: a
  read that would start a fifth answers `unavailable`, "too many objects downloading". A download an
  operator's `storage.fetch` started is never ended by these rules, and does not count.
- **Advertising off.** Fetched manifests are stored with advertising off, so neither a manifest nor
  its blocks are announced or served to peers. Fetched blocks take the block TTL and count against
  the quota. A read that needs a new download while the quota has no room for one block answers
  `unavailable`.
- **A block that leaves the local store** (its TTL expired) under a running download: the module
  ends its own download and starts a new one, which fetches only what the store lacks. Every read
  waiting on the old one moves to the new one. A block that leaves again in the same call, or under an
  operator's download, answers `unavailable`.
- **A limit, a batch partly delivered:** a block that arrived in a batch only partly delivered, and left
  the store before the rest of that batch arrived, is not seen as gone. A read waiting on it waits out
  its bound. Once the batch completes, the next read sees the download past the block and replaces it.
- **A limit, one peer search per 3 s:** storage searches for an object's providers at most once every
  3 s, for all downloads together. A download that stalls, because no peer offers the blocks it needs,
  retries its search about every 3 s and takes that slot each time. While one runs, a download of
  another object, or a manifest lookup, may wait long for its first search: 12 s, and over 30 s, in the
  module's tests. A read of it can wait out its bound. The module's own stalled download ends by the
  idle rule, 30 s after the last read that waited on it (upstream draft #216).
- **While not `ready`,** an object whose manifest and needed blocks are all local is served; any other
  read answers `not-ready`. `storage.stop` and destroy end waiting reads at once (`unavailable`), and
  until a `storage.start` every read answers `not-ready`.

## The data methods

The `storage.*` methods that move data (`src/module/transfers.nim`, `src/module/dataops.nim`,
`src/module/paths.nim`; plan §3.6–§3.8, [DECISIONS G429, G99]). Every payload goes in the call's
own Request or Response, over the caller's route; nothing relays it through the Runtime.

- **Sessions belong to their caller:** its Runtime and module instance. Another caller's call with
  the id answers `session-unknown`, as for an id that does not exist. A system service, and a call
  through `_MODULE_dispatch` (which has no caller), cannot open or use one: `invalid-argument`. Ids
  are 128 random bits, as hex. At most 16 sessions per caller and 256 in all (`session-limit`). A
  session unused for 10 minutes ends (checked every 30 s). A session takes one call at a time: a call
  while another of the same session runs answers `invalid-argument`.
- **Uploads.** `upload_init` starts storage's store at once, and each `upload_chunk` returns once the
  store has taken its chunk, so at most one chunk waits in a session. Its answer is the bytes the
  session has taken so far. `upload_finalize` ends the data and waits for the tree and the manifest.
  `chunk_size` is the block size: a power of two from 4096 to 524288, 65536 by default. Storage says
  only "Unable to store block" when the store refuses one, so `quota-exceeded` is told from the
  repository's figures: no room for one more block. An upload that ends any other way (cancelled,
  idle, stopped) leaves no manifest; its blocks expire by the block TTL.
- **Downloads.** With `local`, the store must hold the object's manifest; blocks it lacks are still
  fetched. Without it, the manifest is looked up first, within `fetch.lookup_timeout_ms` (over mix
  `fetch.private_lookup_timeout_ms`): `timed-out` at the bound, and `not-found` once storage's own ten
  tries (3 s apart) find nothing. A CID that is not a manifest's is one block, read whole from the
  store (over mix: `unavailable`, a private download needs a manifest CID). `download_chunk` answers
  at most `max` bytes (1 MiB, the default and the cap). It waits `fetch.read_timeout_ms` for them (over
  mix, the private lookup bound plus that), then answers `timed-out` and keeps the read: the next call
  takes its bytes. At `eof` the session ends.
- **Paths** name the module's own filesystem namespace, never the caller's ([DECISIONS G99]): absolute,
  without `..`, inside `files.import_roots` (`upload_file`) or `files.export_roots`
  (`download_to_file`), compared after resolving symbolic links. Both lists are empty by default, so
  the path methods are off until the operator names directories. A path outside every root answers
  `path-not-permitted`, and a missing one is `path-unavailable` only when its nearest existing
  directory is inside a root: outside, nothing is told about what exists. `download_to_file` creates
  its target exclusively (`O_EXCL | O_NOFOLLOW`, mode 0600), never overwrites, and removes the file
  if the download fails or is cancelled. The check and the open are two steps, so **a root must not be
  writable by anyone the operator does not trust**: a link swapped in between them is followed by an
  upload's open. On Windows the exclusive create is a check before the open [IMPL].
- **Progress events** (`upload_progress_event`, `download_progress_event`) go to the calling route
  alone: invocation-scoped, at most once per percent and ten a second. The last one can fall inside
  that limit and not be sent; the call's answer says the transfer ended. `bytes` never passes `total`
  (storage pads an upload's last block).
- **Advertising.** Uploads advertise by default (`advertise`). A manifest a data method fetches from
  the network directly is stored with advertising on, as storage's `fetchManifest` stores it; over mix,
  off. A manifest the store holds keeps its state. `lcn.storage_fetch`'s reads store theirs with
  advertising off, and a later `storage.fetch` of that object leaves it off. `store.advertise_content`
  turns storage's advertiser off as a whole.
- **`storage.fetch`** starts storage's background download once the manifest is in hand, and gives its
  id. A download of the object over the same transport that runs already gives that id, the module's
  own for a read included: from then on it is the operator's, and the idle rule and a cancelled read no
  longer end it. Storage forgets a download once it completes, so `fetch_status` answers from the
  module's own records, the last 256 finished ones kept. `fetch_cancel` of an unknown download answers
  `{}`.
- **`storage.remove`** of a manifest CID removes the dataset. It first ends `lcn.storage_fetch`'s own
  download of the object (a read waiting on it answers `unavailable`, "the download was ended: the
  object was removed"). While an operator's `storage.fetch` of it runs, it removes nothing and answers
  `fetch-running`. A `download_init` session of the object is not ended: the blocks it still reads are
  fetched again, with no manifest, and expire by the block TTL [IMPL]. Storage keeps a block that a
  dataset references until it expires, so removing one answers `invalid-argument`.
- **`manifests`** lists the store's manifests in the order of their CID text, a page at a time: `after`
  is exclusive, `limit` is 256 by default and at most 1024, and `next` is absent on the last page.
- **`connect`** with no address looks the peer up first. The whole call is bounded by
  `fetch.lookup_timeout_ms`: `timed-out`.
- **`storage.stop`'s drain** (plan §3.8): new transfers answer `stopping`. Idle sessions end at once
  and count as `cancelled`. File transfers and sessions with a call in flight get `drain_ms`; one whose
  call ends within it ends and counts as `drained`, and the rest are cancelled ("storage.stop cancelled
  the transfer"). `_MODULE_destroy` cancels every transfer at once.
- **Private transfers.** `private` is each download's own choice, false when absent: true moves the
  whole download to mix, its manifest lookup and its blocks ([DECISIONS G147]). It needs `mix.enabled`
  and `mix.dht_proxies`, else `mix-not-configured`. (`fetch.private` is the same choice for
  `lcn.storage_fetch`'s reads.) There is no node-wide toggle: storage dropped its own
  (`togglePrivateQueries`, upstream `e7269721`), and the module wraps what ships. Private transfers
  are slow by design: on loopback mix, about 20 s for a one-block object and
  about 18 KB/s after that (the N-4.1 spike's S7, plan §5.3), since each of a round trip's six hops adds a random
  delay with a 100 ms mean. A real mix network is slower.

## Names: the Storage Name Service

The `storage.name_*` methods (v2) wrap storage v0.6.0's name service (`storage/naming/`): a signed DHT
record that maps a label under a node's key to a CID, and can be published again with another CID.

- **A name is the node's, not the caller's.** Records are signed with the node's identity key, so every
  caller granted `storage.name_publish` or `storage.name_stop_publishing` shares one set of labels, and
  can replace or drop a label another caller published. Both are administrative methods: a policy that
  gives a caller this contract's data methods names them (`access.methods`) and leaves these two out. The
  other four change no name of the node's.
- **The caller chooses what the node signs:** the label and the CID, with the node's identity key. A CID is
  any CIDv1 of up to 128 bytes, and nothing checks that the store holds its object. The signature is made
  under the domain `logos-name-record` (`storage/naming/record.nim`), so it counts for a name record only.
- **`name_publish`** signs the record, keeps it in the node's metadata store, advertises it and answers
  its `name_key`. An advertisement that fails is only logged, so the answer does not say that a peer holds
  the record.
- **`seqnum` is the caller's.** Absent or 0, it is the current time in seconds. One lower than the stored
  record's, or equal to it with another CID, is `invalid-argument`. So after a publish at the highest
  value, the default is refused as lower until `name_stop_publishing` deletes the stored record. The DHT's
  copies at the high value still win over a newer record with a lower one, until they expire.
- **Lifetime.** A record expires after 8 hours. While the node runs, storage signs and advertises every
  stored record again at each start and every 4 hours. Records signed by another key (a replaced
  `<state>/key`, "Keys" below) stay in the store and are skipped.
- **`name_stop_publishing`** deletes the stored record. Copies in the DHT stay until they expire.
- **`name_resolve`** (by name key) and **`name_resolve_key`** (by the publisher's peer id and the label)
  answer without `cid` when the DHT has no record. A peer id that does not hold its public key is
  `invalid-argument`.
- **`name_refresh`** advertises the record the DHT holds again, unchanged. Any node can do it, and it does
  not extend the expiry. `not-found` when there is none.
- **`name_is_key`** only parses its argument, and answers while the node is stopped. The others answer
  `not-started` then.

## Metrics: `lcn.metrics_source`

v2 implements the shared interface `lcn.metrics_source` (logos-sdk-common,
`contracts/lcn_metrics_source.cddl`), which `openmetrics_module` collects from over a route:
- **`collect_metrics`** answers the process's metrics registry, typed. Storage's own metrics are named
  `logos_storage_...`, values are the float's decimal text, and `nim_runtime_info` is left out. It answers
  while the node is stopped too.
- **`collect_open_metrics_text`** always answers `unavailable`, "use collect_metrics".

v1's `storage.collect_metrics` is gone ("The contract's versions" below). There is no metrics HTTP server.

## Keys: the two files in the state directory

The node's identity is two files in its state directory. There is no method to import a key: an
operator who keeps an identity places its files ([DECISIONS G480]).
- **`<state>/key`**: the libp2p node key, a secp256k1 private key in libp2p's encoding (storage's
  `setupKey`). Its mode must be exactly 0600: any other, 0400 included, refuses the start.
- **`<state>/mix-identity`**: the mix identity, 64 bytes, the Curve25519 public key then the private
  key. Storage refuses a file of another size, or whose public key is not the private key's. Its mode
  is not checked, by storage or by the module: an operator who places one sets it to 0600 (upstream
  draft #221).
- **When they are read:** at each start of the inner node, so at `_init` and at each `storage.start`
  after a `storage.stop`. A file placed or replaced before the first start, or between a stop and a
  start, takes effect then. A replaced file gives the node another identity, silently: another peer
  id, or another mix identity, and peers that knew the old one no longer find it.
- **Made when missing,** at that start (`mix-identity` only with `mix.enabled`), and never overwritten.
  A bad file, at the wrong mode or not a key, stops the start: `_init` fails, or `storage.start`
  answers `failed` with storage's message. The module leaves the file as it is (`tests/test_innernode`'s
  malformed-key and malformed-mix-identity cases).
- **Nothing erases them.** They are plain files, so a backup of the state directory holds them, and
  the module holds the key in ordinary memory, which refc never wipes. The key file's name is not
  configurable, by design.

## Expiry: fixed when a block is stored

Every block the node stores gets its expiry when it is stored: now plus `store.block_ttl_ms` (30 days
by default). There is no method to change an object's expiry ([DECISIONS G480]; storage's own path for
it has no caller, upstream draft #222).
- **A seeder sets `store.block_ttl_ms` before its first upload.** Raising it later does not extend what
  the store already holds; only blocks stored after the change get the new figure.
- **`storage.remove` retires an object** before its expiry.
- **An instance that both seeds and fetches** keeps the blocks it fetched for other nodes as long as
  its own: there is one TTL for both. So do not combine the two roles in one instance, or remove what
  was fetched.

## The environment: two log switches

The module reads no environment variable that changes what the node does. It never calls storage's
`StorageConf.load`, so storage's own variables (`STORAGE_*`) are never read. It has no home directory
and no configuration file: the data directory is the state directory. A hosted instance gets only the
names in the daemon's `runtime.module_host_env` (core's HOST-CONFIG). Two variables change log output
only (plan §4.1):
- **`DEBUG=1`** makes libplum's own logging verbose. It is read when port mapping starts
  (`storage/nat.nim:55`), so only with `network.nat` set to `auto`.
- **`NO_COLOR`** turns off colours in chronicles' text output. The module already writes plain text
  when its standard error is not a terminal, as under a Module Host.

`tests/test_env_switches` runs a hosted instance with `NO_COLOR=1`, and `tests/test_module_hosted` runs
with a poisoning environment (`HOME`, `XDG_*`, `STORAGE_*`, `DEBUG=1`) and checks that nothing else
changes.

## Running under logosd

`tests/test_module_hosted` drives the module as an operator does: logosd and logosctl, built from the
logosd-nim checkout `LCN_DAEMON_DIR` names, and the logos-module-host of the core that checkout is built
with, with the module's library built against its SDK (`tests/helpers/hosted.nim`,
`tools/corebuild.nim`). Its daemon configuration is the model for a deployment:
- storage_module `hosted_dynamic`, placement `process`, in `orchestration.start`, with its
  configuration declaration and a provisioned value;
- `runtime.stop_deadline_ms` 15000 and `shutdown_grace_ms` 20000: past the stop deadline a Module Host
  is ended, and the stop deadline leaves room for the close of a large repository;
- `transport.write_stall_timeout_ms` 10000, so a 1 MiB response is not cut off while its reader is busy;
- `implements` with both interfaces' roots, `lcn.storage_fetch` and `lcn.metrics_source`;
- an operator rule that lets `lcn_call` discover the three contract views (`storage_module` and the two
  interfaces) and route to and call the primary one, for `logosctl call storage_module …`;
- no `orchestration.restart`: the orchestrator's default policy realizes the instance again in a new
  host as soon as its host ends by itself.

Until core's orchestrator calls the preparation method (the wave 3 core step), an operator calls
`storage.stop` before `logosctl module stop`; a release then only frees memory. `module stop` is the
instance's intent until a `module start`: logosd's next start leaves it unloaded. `module start` makes a
new node over the same state directory, with the same peer id and objects.

A host ended in an upload, or at `storage.stop`'s close, leaves a consistent repository: after the next
start, every finished object is held and readable, an unfinished upload has no manifest, and its blocks
expire by the block TTL. The suite ends the host once the close's log line is written and before the stop
answers. The close takes a few milliseconds, so the end can come just after it. The restart policy opens
the repository again at once, in a new host; the instance's `host-terminated` state lasts only until then,
so the suite tells the end by logosd's log line: `runtime: the Module Host of storage ended unexpectedly`,
or `… ended: the carrier to the Module Host failed`, when the carrier's failure came first (G268).

To run it: `LCN_DAEMON_DIR=<logosd-nim checkout>`, set up with `nimble setup -l` (its `nimble.paths` names
the core and the SDK), its sources and `nimble.lock` committed. `N4_HOSTS` builds the programs `orc`,
`refc` or `orc-release`. Unset, it is `orc-release` for a `-d:release` test build and `orc` otherwise, so
the release library goes with the release hosts. `N4_KEEP_HOSTED=1` keeps the
deployment's directory and logs. `N4_MODULE_LIBRARY=<file>` runs a library built elsewhere, the Nix
package's, in place of the suite's own build, whatever the test build's mode; `tools/fetch_bundle` takes
it too, and names it in the bundle's `build.txt`. `tests/test_env_switches` uses the same harness for
its `NO_COLOR` case.

## One process: one live instance, closed hooks, and `rand()`

On a phone the module shares the app's process with core's Runtime and the other modules' libraries, and
on a Linux desktop several `direct_dynamic` modules can share logosd's. Three things follow.

- **One live instance per process** ([DECISIONS G111, G935]). Storage keeps process-wide state (its
  log sink, chronos' dispatcher, the libp2p and lsquic globals), so while one instance is live, a second
  `_init` is refused with `LOGOS_ERR_MODULE`, "another instance is live in this process", before it
  touches anything: no state directory, thread or descriptor of its own, and the first instance runs on.
  After the first one's `_destroy` a new instance may start, as the suites' do one after another.
  `tests/test_storage_module` checks both.
- **BoringSSL's allocator hooks are closed** ([DECISIONS G934]). BoringSSL, which storage carries for
  lsquic, declares `OPENSSL_memory_alloc`, `_free` and `_get_size` weak and undefined on ELF, so another
  library in the process that defines them would take over BoringSSL's allocations. `link/hidden.c` is in
  the link beside the version script on every ELF target (the Linux desktop and Android): it makes the
  three references hidden, so the linker binds them to nothing inside the library. The Nix builds check
  the result with `link/closed-hooks.sh`, which refuses any `OPENSSL_memory_*` entry in the dynamic
  table, with no name allowed. Never `--defsym` (it crashes under ld.bfd) and never
  `-z nodynamic-undefined-weak` (it changes every other weak reference). Mach-O has no such hooks: the
  macOS and iOS builds name none, and the iOS build says so.
- **Loading the library reseeds libc's `rand()`:** lsquic's `lsquic_global_init` calls `srand` with a seed
  from `RAND_bytes` when the library loads, process-wide, so a host's `rand()` sequence does not survive
  the load.

## The Nix package

`flake.nix`, in this directory, builds the module with Nix: `packages.<system>.storage-module` for
x86_64-linux, aarch64-linux and aarch64-darwin, against the split Logos Core SDK inputs
`logos-sdk-common` and `logos-sdk-nim` (`nix/storage-module.nix`):

    nix build 'git+file://<storage checkout>?ref=logos-core-module&dir=logos_module'

- **No `nimble setup` and no SDK install.** Storage's own `nix/default.nix` brings the compiler,
  cmake and the C++ runtime for LevelDB, and `nix/storage-module.nix` overrides its `configurePhase`
  to fetch and lay out what `nimble.lock` pins (submodules included) under the G651 dir-name rule
  (`<name>-rev-<vcsRevision>` for `#`-prefixed revision pins, refusing names outside
  `[A-Za-z0-9._+-]`, while leaving upstream `nix/default.nix` untouched). Nim 2.2.14 comes from
  `logos-sdk-common`'s overlay over its nixpkgs, which is the commit storage's flake pins.
- **The flake is in `logos_module/`,** so storage's own files, its root `flake.nix` included, stay
  upstream's. Its source is still the whole tree. At the lift it becomes the module repository's flake.
- **Storage's dependencies are fetched when the flake is evaluated.** Upstream's `nix/default.nix` takes
  them with `builtins.fetchGit` (l.29-34), not as fixed-output derivations, so `nix build` clones them
  before it builds. Storage is wrapped as it is, so that stays.
- **A deployment build, with its flags stated in `nix/storage-module.nix`,** not `tools/corebuild.nim`'s,
  which build the suites' strict libraries: release, refc ([DECISIONS G431]), the kit's export list, its
  own `NimMain` prefix, no signal handlers. It is **not strict** ([DECISIONS G438]): a destroy that
  leaves something registered writes one line to stderr, where the suites' library aborts. Storage's
  `-d:disableMarchNative` comes with it, so the library runs on any CPU of its platform.
- **Upstream's stand-in git,** which answers every command with `<version>-<commit>`: `library_version`
  answers that as `version`, and `unknown` as `revision` (below).
- **The build checks** that `generated/` is what the core input's `lcn-gen` writes (regenerate it when
  core's generator changes, and move `logos_sdk.pin` with it), runs `lcn-gen lint-callbacks` over `src/`,
  `generated/` and `tools/` ([DECISIONS G464-G467]), and refuses an output that holds core's
  strict-destroy or test-hook marker.
- **Nixpkgs is core's.** When it is not the commit storage's own `flake.lock` pins, evaluation warns and
  the build goes on.
- **The output** is laid out as a bundle's: `lib/liblogos_storage_module.{dylib,so}`,
  `configuration-declaration.cbor` (`tools/declaration.nim`, checked against the kit's roots), and the
  two schemas.
- **A flake that runs the module under logosd** takes this one as an input, with
  `inputs.logos-core-nim.follows` naming its own core input, so the library is built with the SDK of the
  core that runs it.
- **The suites run the package's library** with `N4_MODULE_LIBRARY=<package>/lib/liblogos_storage_module.dylib`
  (`.so` on Linux), as above.
- **On Linux the link carries `link/hidden.c`** and the build runs `link/closed-hooks.sh` on the library
  ([DECISIONS G934], above). `legacyPackages.<system>.controls.storage-module-open-hooks` is the same
  build without it, which must fail; `checks.<system>.closed-hooks-planted` runs the check over two small
  libraries, one closed and one open.

## Phones: Android and iOS

The module builds for Android x86_64 and arm64 (API 33) and for arm64 iOS devices and the arm64
simulator (iOS 15.0), with the same switches as the desktop package: refc, release, storage's
`-d:disableMarchNative`, the kit's export list, its own `NimMain` prefix, no signal handlers. Storage is
wrapped as it is: each native dependency's flags come from the caller, here, and no upstream source
changes ([DECISIONS G936, G937]).

- **Android** (`nix/android.nix`, on x86_64-linux, where logos-sdk-common has the NDK):

      nix build '…?dir=logos_module#storage-module-android-x86_64'   # and -arm64

  gives `lib/liblogos_storage_module.so`, linked by the NDK's clang and lld with the version script,
  `link/hidden.c`, the NDK's static C++ runtime (`-lc++_static -lc++abi`, so the app ships no
  `libc++_shared.so`), SQLite without runtime loadable extensions (`-DSQLITE_OMIT_LOAD_EXTENSION`, so
  no `dlopen`/`dlsym`), and 16 KiB pages. The build uses unwrapped Nim's config without nixpkgs' host
  `os`/`cpu` overrides so `config.nims` sees the target Android ABI, then runs `link/closed-hooks.sh`
  and logos-sdk-common's audit of a library for a phone (`mobile-audit`, G910) and keeps both in
  `build.txt`. `legacyPackages.x86_64-linux.controls.storage-module-android-x86_64-open-hooks` is the
  planted control.
- **iOS** (`nix/ios.nix`, on aarch64-darwin): Xcode is the one input Nix does not pin, so the build
  happens when the app runs, outside any Nix shell:

      nix run '…?dir=logos_module#build-ios-storage-module' -- build/ios

  writes `iphoneos/LogosStorageModule.framework` and `iphonesimulator/LogosStorageModule.framework`
  (also with `-DSQLITE_OMIT_LOAD_EXTENSION`), each audited, and `build.txt`, which also says what the
  symbol tables hold of BoringSSL's hooks (nothing).
- **LevelDB's configure is skipped on both:** its package runs `cmake` on its vendored tree at compile
  time unless `build/Makefile` exists, and the result is never on the include path. The phone builds put a
  stub there, as storage's own Windows build does.
- **The tests:** `tests/mobile.list` names what runs on a phone: `test_storage_module`, the contract
  suite, on both platforms. Every other suite says why it does not (a host program, `git`, `nim dump`, or
  the step it belongs to). `nix run '…#test-android'` runs it on the x86_64 emulator (x86_64-linux;
  `storage-module-android-suites-arm64` builds and checks the arm64 programs, which nothing runs) and `nix run '…#test-ios'` on the simulator, by logos-sdk-common's
  runners. As on the desktop, the suite compiles the module into the test program.

## The contract's versions, and the frozen configuration schema

The contract is at **v2**, and **v2 does not extend v1** ([DECISIONS G480], the owner, 2026-12-02).
`storage.collect_metrics` went, with its two types, when the module took `lcn.metrics_source`, whose
`collect_metrics` has the same bare name (INTERFACE l.319-322), so it cannot come back. v2 also adds the
name service (`storage.name_*`). A consumer, route or policy rule that names v1's root does not reach v2:
it has to name v2's, and take metrics from `lcn.metrics_source`.

`contracts/` holds the frozen records:
- `v1.cddl` and `v1_configuration.cddl`, the contract and its configuration schema as frozen at
  `ca6b8687`;
- `v2.cddl`, the contract as it is now. v2 has no configuration schema of its own: v1's holds, with
  the same schema commitment, so a configuration retained under v1 stays eligible (CONFIGURATION l.145);
- `v1.freeze` and `v2.freeze`, a line for each text, in that order: `<commit> <path> <schema root>`.

Every declaration of both documents is frozen, and so are the defaults `src/module/config.nim` applies.
A change to one is a new version, with its own record, never an edit in place.
`tests/test_contract_freeze` recomputes the roots from the records, and fails when a declaration of the
live contract or schema is not the frozen one. It needs only the SDK, `results` and `unittest2`.

**Comments.**
- **The contract's are free:** they are no part of a root (COMMITMENT l.196). The kit embeds the contract's
  text, though, so after a change to one `generated/` is written again.
- **The configuration schema's are not.** The freeze compares declarations only, but core identifies an
  instance's configuration binding by `bindingDigest` (logos-core-nim, `src/logos_core/runtime/config.nim`),
  a hash over the document's whole text. A changed comment is a changed binding, so every existing
  instance must be replaced by a new one (CONFIGURATION l.255): its state transferred, its configuration
  supplied again. Do not edit a comment there without a reason that is worth that. Corrections to what the
  schema's comments say go here, below.

### What storage v0.6.0 changed under the frozen schema

`a8baf69d` moved the module from storage `4fe02344` to `31291f47`. The schema kept its members, and these
now do something else than at `ca6b8687`. Where a comment in the schema says otherwise, this list holds.

`network.nat_tuning`:
- **`max_queue_size`, `min_confidence_permille`:** no effect, since storage removed both settings. A
  `max_queue_size` of 0 was refused at `ca6b8687`, and is accepted now. A `min_confidence_permille` over
  1000 is still refused.
- **`num_peers_to_ask`:** was how many peers an AutoNAT round contacted. Now it is the target number of
  connected peers eligible for AutoNAT callbacks. Below it, the node looks for AutoNAT servers through
  service discovery and connects to them. 0 is refused, as before.
- **`observed_addr_min_replies`:** was how many identify replies must show an address before it is used.
  Now it is how many distinct peers must report the same address before AutoNAT probes it. It is capped at
  the number of bootstrap nodes, as before.
- **`schedule_interval_ms`:** is also the interval of those service lookups now, and of the lookups for
  relays and DHT proxies. With `mix.enabled` it counts at `nat` = `extip` too.
- **`max_relays`:** is also how many relays the node keeps looking for.

`mix`:
- **`dht_proxies`:** `_init` accepts every value it accepted, since it only parses the records. What a
  record is good for changed:
  - it is used only when it carries a `/mix` address of its own peer, where a plain address was enough.
    A record without one is skipped, with no error;
  - the protocol is `/storage/dht-proxy/2.0.0`, over the Mix transport, which nodes of before v0.6.0 do not
    speak;
  - only a node run with storage's `--dht-proxy-server` answers, and the module never sets it. So another
    storage_module with `mix.enabled`, which answered at `ca6b8687`, does not now;
  - proxies that service discovery finds are used as well. With no usable one, private lookups fail.
- **`dht_proxy_max_in_flight`:** no effect, since only a DHT proxy server reads it.
- **`pool`:** was the whole relay pool. Its members stay in the pool, and relays found by service discovery
  are added.
- **`enabled`, with `nat` = `extip`:** the node also advertises itself as a Mix relay.

`network.autonat_server` and `network.relay_server`: the node also advertises the service in service
discovery.

**At each bump of storage,** diff `storage/conf.nim` and where its settings are read: removed settings,
defaults, descriptions, validation. Record here each change of effect under the frozen schema. The baseline
is every value that a released version accepted under the same schema commitment: a change that makes one
fail `_init`, or changes what an absent member does, is decided before the bump merges.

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
| the Nix package (storage's stand-in git answers every command with the package version) | `<storage.nimble's version>-<commit>`, the commit's first 8 digits (e.g. `0.5.3-ac3ec274`), or `<version>-dirty` when Nix has no commit for the tree (see below) | `unknown` |
| no git history (a tree from `git archive`, a tarball, a Nix source, a global Nimble install) | `untagged build` | `unknown` |

Nix has the commit when another flake takes this one as an input, locked by commit, as a flake that
runs the module under logosd does. It has none for a tree with changes, nor for this flake built
directly with `--override-input`, which changes its lock: the package then answers `0.5.3-dirty`.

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
