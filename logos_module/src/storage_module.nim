## storage_module: the Logos Storage node as a thread-confined kit module (plan §3.2,
## §3.6, §3.8; G425, G430). Every handler runs on the context's module thread, where
## the inner node lives.
##
## N-4.2's part: the configuration, the inner node's start and readiness,
## `storage.start` / `stop` / `status`, the info methods, `fetch_readiness`, and
## `destroyModule` in §3.8's order. N-4.3's: `lcn.storage_fetch`'s reads, served by
## `module/fetchserve` (G428), whose bytes go back in each call's own Response. N-4.4's:
## the data methods, over `module/transfers` (file transfers, sessions, the drain) and
## `module/dataops` (the store), whose bytes too go back in each call's own Response.

{.push raises: [], gcsafe.}

import std/[atomics, locks, sets, strutils]
from std/times import Time

import pkg/chronos
import pkg/libp2p/cid
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/peerinfo
import pkg/libp2p/routing_record
import pkg/metrics
import pkg/questionable/results
from pkg/libp2p/switch import peerInfo
from pkg/chronicles/options import LogLevel
from pkg/chronicles/topics_registry import getTopicState, setTopicState, TopicState
from pkg/chronicles/topics_registry import nil

import pkg/storage/discovery
import pkg/storage/naming/dht
import pkg/storage/naming/publisher
import pkg/storage/node
import pkg/storage/stores/repostore
import pkg/storage/utils/nameutils

import ../generated/storage_module_kit
import ./module/config
import ./module/dataops
import ./module/fetchserve
import ./module/innernode
import ./module/readiness
import ./module/transfers

const
  ModuleVersion* = "0.1.0" ## [IMPL] storage_module's own version
  MaxDrain = 600_000'u32 ## `storage.stop`'s `drain_ms` bound (§3.8)
  DefaultDrain = 30_000'u32
  MaxDetail = 256 ## `storage.failure`'s `detail` bound
  ExcludedMetrics = ["nim_runtime_info"] ## as libstorage's `storage_get_metrics`

type
  NodeState {.pure.} = enum
    running
    stopping
    stopped

  StopOutcome = object
    drained, cancelled: uint32
    discoveryStopped: bool

  StorageModule* = ref object
    services: ModuleServices
    settings: ModuleSettings
    node: InnerNode
    poll: ReadinessPoll
    fetch: FetchServer ## `lcn.storage_fetch`'s reads; one per running inner node
    transfers: Transfers ## file transfers, sessions, delayed operations; per node
    data: DataOps ## the store methods; per node
    state: NodeState
    stopping: Future[StopOutcome].Raising([]) ## the `storage.stop` that runs, if any
    destroying: bool

# Answers -----------------------------------------------------------------------------

func clip(detail: string): string =
  if detail.len <= MaxDetail:
    detail
  else:
    detail[0 ..< MaxDetail - 3] & "..."

const
  UntaggedVersion* = "untagged build"
    ## storage's own text for a build whose tree has no tag (`conf.nim`, getStorageVersion).
  UnknownRevision* = "unknown"
  MaxVersionText = 64 ## storage.library_version_response: `tstr .size (1..64)`

func versionText*(value: string): string =
  ## [IMPL] storage's version as library_version answers it. Storage takes it from
  ## `staticExec("git describe …")`, which returns git's error text too: a tree with no
  ## git history (an archive, a Nix source) or no tag gives "fatal: …", which is no
  ## version. Anything that is not a tag (empty, over 64 characters, with whitespace, or
  ## git's "fatal:") answers "untagged build", storage's own words for a build with no tag.
  let v = value.strip
  if v == UntaggedVersion or (
    v.len in 1 .. MaxVersionText and not v.startsWith("fatal:") and
    not v.contains(Whitespace)
  ): v else: UntaggedVersion

func revisionText*(value: string): string =
  ## [IMPL] storage's revision as library_version answers it: a hexadecimal commit from
  ## `staticExec("git rev-parse --short HEAD")`, or "unknown" when git gave none.
  let v = value.strip
  if v.len in 4 .. 40 and v.allCharsInSet(HexDigits): v else: UnknownRevision

func storageFailure(code: StorageFailureCodeKind, detail: string): StorageFailure =
  StorageFailure(
    code: StorageFailureCode(kind: code),
    detail:
      if detail.len == 0:
        Opt.none(string)
      else:
        Opt.some(clip(detail)),
  )

template refusal[R](T: typedesc[R], code: StorageFailureCodeKind, detail: string): R =
  ## The `{ failure }` arm of any of the contract's responses.
  T(
    kind: typeof(default(T).kind).Map_failure,
    arm_Map_failure:
      typeof(default(T).arm_Map_failure)(failure: storageFailure(code, detail)),
  )

template refuse[R](
    T: typedesc[R], code: StorageFailureCodeKind, detail: string
): untyped =
  Result[T, InvocationFailure].ok(refusal(T, code, detail))

func storageReadiness(r: Readiness): StorageReadiness =
  case r
  of Readiness.starting:
    StorageReadiness(kind: StorageReadinessKind.Starting)
  of Readiness.ready:
    StorageReadiness(kind: StorageReadinessKind.Ready)
  of Readiness.offline:
    StorageReadiness(kind: StorageReadinessKind.Offline)

func fetchReadiness(r: Readiness): LcnNSStorageFetchReadiness =
  case r
  of Readiness.starting:
    LcnNSStorageFetchReadiness(kind: LcnNSStorageFetchReadinessKind.Starting)
  of Readiness.ready:
    LcnNSStorageFetchReadiness(kind: LcnNSStorageFetchReadinessKind.Ready)
  of Readiness.offline:
    LcnNSStorageFetchReadiness(kind: LcnNSStorageFetchReadinessKind.Offline)

proc readinessNow(m: StorageModule): Readiness =
  ## `offline` while stopped (the poll's stop sets it) and before the first poll.
  if m.poll.isNil or m.state != NodeState.running: Readiness.offline else: m.poll.state

func toLogLevel(level: StorageLogLevel): LogLevel =
  case level.kind
  of StorageLogLevelKind.Trace: LogLevel.TRACE
  of StorageLogLevelKind.Debug: LogLevel.DEBUG
  of StorageLogLevelKind.Info: LogLevel.INFO
  of StorageLogLevelKind.Notice: LogLevel.NOTICE
  of StorageLogLevelKind.Warn: LogLevel.WARN
  of StorageLogLevelKind.Error: LogLevel.ERROR
  of StorageLogLevelKind.Fatal: LogLevel.FATAL

# The node's start -------------------------------------------------------------------

proc onReadiness(m: StorageModule): ReadinessChanged =
  ## Publishes `fetch_readiness_changed_event` (STORAGE-FETCH §4), except while the
  ## instance is destroyed: events stop then (G437).
  let services = m.services
  return proc(state: Readiness) {.gcsafe, raises: [].} =
    if m.destroying:
      return
    let sent = services.publish(
      LcnNSStorageFetchFetchReadinessChangedEvent(readiness: fetchReadiness(state))
    )
    if sent.isErr:
      discard # [IMPL] no delivery guarantee for events (R l.1162)

proc rules(m: StorageModule): ReadinessRules =
  ReadinessRules(
    hasBootstrap: m.node.hasBootstrap,
    offlineAfter: m.settings.fetch.offlineAfter,
    networkPhaseTimeout: m.settings.fetch.networkPhaseTimeout,
  )

proc beginReadiness(m: StorageModule) =
  ## After the start: a new readiness poll, and a new read server over the new node.
  m.poll = ReadinessPoll.new(m.node, m.rules, m.onReadiness)
  m.poll.start()
  m.fetch =
    FetchServer.new(m.node.server.node, m.node.server.repoStore, m.settings.fetch)
  m.transfers = Transfers.new(m.node.server.node, m.node.server.repoStore, m.settings)
  m.data = DataOps.new(
    m.node.server.node, m.node.server.repoStore, m.settings, m.fetch, m.transfers
  )
  m.state = NodeState.running

proc startNode(
    m: StorageModule
): Future[Result[void, StorageFailure]] {.async: (raises: []).} =
  ## The inner node's start, then readiness. `still-stopping` and `unclean-stop` come
  ## from the inner node's own checks.
  let started =
    try:
      await m.node.start()
    except CancelledError:
      return err(storageFailure(StorageFailureCodeKind.Failed, "cancelled"))
  if started.isErr:
    let e = started.error
    if e of StillStoppingError:
      return err(storageFailure(StorageFailureCodeKind.Still_stopping, e.msg))
    if e of UncleanStopError:
      return err(storageFailure(StorageFailureCodeKind.Unclean_stop, e.msg))
    return err(storageFailure(StorageFailureCodeKind.Failed, e.msg))
  m.beginReadiness()
  ok()

proc stopNode(
    m: StorageModule, budget: Duration
): Future[StopReport] {.async: (raises: []).} =
  ## §3.8's order once the transfers are gone: the waiting reads (they answer
  ## `unavailable` at once, and the module's own downloads end), the readiness poll,
  ## then the inner node's stop (Kademlia's stop, `StorageServer.stop` and `close`,
  ## then the wait for Kademlia until `budget` from now).
  let began = Moment.now()
  if not m.transfers.isNil:
    # After a drain this only joins what it cancelled; otherwise (destroy) every
    # transfer and delayed operation is cancelled at once.
    let transfers = m.transfers
    m.transfers = nil
    m.data = nil
    await transfers.close()
  if not m.fetch.isNil:
    let server = m.fetch
    m.fetch = nil
    await server.close()
  if not m.poll.isNil:
    await m.poll.stop()
  let left = budget - (Moment.now() - began)
  let report = await m.node.stop(max(left, ZeroDuration))
  m.state = NodeState.stopped
  report

proc runStop(
    m: StorageModule, drainMs: uint32
): Future[StopOutcome] {.async: (raises: []).} =
  # 1-3: new transfers answer `stopping`; running file transfers and sessions with a
  # call in flight get `drain_ms`; the rest are cancelled, then the delayed
  # operations. A waiting `lcn.storage_fetch` read is no transfer: `stopNode` ends it at
  # once, and it answers `unavailable`, which its consumer retries.
  let counts =
    if m.transfers.isNil:
      StopCounts()
    else:
      await m.transfers.drain(int64(drainMs).milliseconds)
  let report = await m.stopNode(StopBudget)
  if report.openAfter.len > 0 or not report.kadStopped:
    warn "storage_module: stop left work",
      kadStopped = report.kadStopped,
      openAfter = $report.openAfter,
      totalMs = report.totalMs
  StopOutcome(
    drained: counts.drained,
    cancelled: counts.cancelled,
    discoveryStopped: report.kadStopped,
  )

# Lifecycle ---------------------------------------------------------------------------

const LiveRefusal* =
  "storage_module: another instance is live in this process (one live instance per process)"

var liveInstance: Atomic[bool]
  ## [DECISIONS G111, G935] One live instance per process: taken by an `_init` before it
  ## touches anything, given back when that `_init` fails or its instance is destroyed. A
  ## second instance would share the log sink, the metrics registry and storage's other
  ## process-wide state with the first; one after the other they are fine
  ## (tests/test_module_cycles).

proc initInstance(
    _: type StorageModule, init: ModuleInit, config: StorageConfiguration
): Future[Result[StorageModule, InvocationFailure]] {.async: (raises: []).} =
  ## §3.3 and §3.4: the configuration, the log sink, then the inner node's start.
  ## `_init` returns once storage's `start` has: with a stalled bootstrap node, after
  ## one AutoNAT dial timeout, about 60 s (README).
  type R = Result[StorageModule, InvocationFailure]
  if init.stateDir.isNone:
    return R.err(failure(ecModule, "storage_module needs a state directory"))
  let settings = ModuleSettings.fromConfiguration(config, init.stateDir.get).valueOr:
    return
      R.err(failure(ecInvalidParams, "storage_module's configuration: " & error.msg))
  setupLogSink(settings.logFormat, settings.logLevel).isOkOr:
    return
      R.err(failure(ecInvalidParams, "storage_module's log settings: " & error.msg))

  let m = StorageModule(
    services: init.services,
    settings: settings,
    node: InnerNode.new(settings.conf, settings.natDefault),
    state: NodeState.stopped,
  )
  let started = await m.startNode()
  if started.isErr:
    return R.err(
      failure(
        ecModule,
        "storage_module could not start: " & started.error.detail.get("failed"),
      )
    )
  R.ok(m)

proc initModule(
    _: type StorageModule, init: ModuleInit, config: StorageConfiguration
): Future[Result[StorageModule, InvocationFailure]] {.async: (raises: []).} =
  ## [G111, G935] A second live instance is refused with `ecModule` before it touches
  ## anything: no log sink, no state directory, no node.
  type R = Result[StorageModule, InvocationFailure]
  var free = false
  if not liveInstance.compareExchange(free, true):
    return R.err(failure(ecModule, LiveRefusal))
  let made = await StorageModule.initInstance(init, config)
  if made.isErr:
    liveInstance.store(false)
  made

proc destroyModule(m: StorageModule) {.async: (raises: []).} =
  ## §3.8 without a preparation: cancel every transfer at once, end the waiting reads
  ## and the module's own downloads, and the poll;
  ## Kademlia's stop, `StorageServer.stop` and `close`; then the wait for Kademlia until
  ## 5 s after destroy began. After a `storage.stop` it only waits out what that stop
  ## left, up to the same point.
  let began = Moment.now()
  m.destroying = true
  if not m.transfers.isNil:
    # A stop's drain ends at once: its transfers are cancelled now.
    await m.transfers.close()
  if not m.stopping.isNil and not m.stopping.finished:
    discard await noCancel(m.stopping)
  let report = await m.stopNode(StopBudget - (Moment.now() - began))
  info "storage_module destroyed",
    hadServer = report.hadServer,
    kadStopped = report.kadStopped,
    stopMs = report.stopMs,
    closeMs = report.closeMs,
    totalMs = int64((Moment.now() - began).milliseconds),
    openAfter = $report.openAfter
  liveInstance.store(false)

# storage.start, storage.stop, storage.status -----------------------------------------

proc start(
    m: StorageModule, request: StorageStartRequest, inv: Invocation
): Future[Result[StorageStartResponse, InvocationFailure]] {.async: (raises: []).} =
  ## Undoes `storage.stop` (§3.8): at once on a running node; after a stop a new
  ## node from the instance's configuration, answering once storage's `start` has.
  type R = StorageStartResponse
  if m.state == NodeState.stopping and not m.stopping.isNil:
    discard await noCancel(m.stopping)
  if m.state == NodeState.stopped:
    let started = await m.startNode()
    if started.isErr:
      return Result[R, InvocationFailure].ok(
        R(
          kind: StorageStartResponseKind.Map_failure,
          arm_Map_failure: StorageStartResponseARMapFailureMap(failure: started.error),
        )
      )
  Result[R, InvocationFailure].ok(
    R(
      kind: StorageStartResponseKind.Map_readiness,
      arm_Map_readiness: StorageStartResponseARMapReadinessMap(
        readiness: storageReadiness(m.readinessNow)
      ),
    )
  )

proc stop(
    m: StorageModule, request: StorageStopRequest, inv: Invocation
): Future[Result[StorageStopResponse, InvocationFailure]] {.async: (raises: []).} =
  ## The declared preparation method (§3.8). A second call during a stop waits for
  ## the same stop; on a stopped node it answers at once.
  type R = StorageStopResponse
  let drainMs = request.drain_ms.get(DefaultDrain)
  if drainMs > MaxDrain:
    return
      refuse(R, StorageFailureCodeKind.Invalid_argument, "drain_ms is at most 600000")
  var outcome: StopOutcome
  case m.state
  of NodeState.running:
    # A cancelled call does not cut the stop short: it runs to its end.
    m.state = NodeState.stopping
    m.stopping = m.runStop(drainMs)
    outcome = await noCancel(m.stopping)
  of NodeState.stopping:
    outcome = await noCancel(m.stopping)
  of NodeState.stopped:
    outcome = StopOutcome(discoveryStopped: not m.node.stillStopping)
  Result[R, InvocationFailure].ok(
    R(
      kind: StorageStopResponseKind.Map_cancelled_discovery_stopped_drained,
      arm_Map_cancelled_discovery_stopped_drained: StorageStopResponseARMapCancelledDiscoveryStoppedDrainedMap(
        drained: outcome.drained,
        cancelled: outcome.cancelled,
        discovery_stopped: outcome.discoveryStopped,
      ),
    )
  )

proc status(
    m: StorageModule, request: StorageStatusRequest
): Result[StorageStatusResponse, InvocationFailure] =
  ## [IMPL] `peers` counts the connected peers, not the routing table (G427).
  type
    R = StorageStatusResponse
    N = StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind

  let node =
    case m.state
    of NodeState.running: N.Running
    of NodeState.stopping: N.Stopping
    of NodeState.stopped: N.Stopped
  let peers =
    if m.state == NodeState.running:
      uint32(m.node.connectedPeers().len)
    else:
      0'u32
  ok(
    R(
      kind: StorageStatusResponseKind.Map_node_peers_readiness,
      arm_Map_node_peers_readiness: StorageStatusResponseARMapNodePeersReadinessMap(
        node: StorageStatusResponseARMapNodePeersReadinessNodeChoice(kind: node),
        peers: peers,
        readiness: storageReadiness(m.readinessNow),
      ),
    )
  )

# The info methods --------------------------------------------------------------------

template needsNode(m: StorageModule, T: typedesc) =
  ## G97: `not-started` while the node is stopped or stopping.
  if m.state != NodeState.running or m.node.server.isNil:
    return refuse(T, StorageFailureCodeKind.Not_started, "the node is stopped")

proc library_version(
    m: StorageModule, request: StorageLibraryVersionRequest
): Result[StorageLibraryVersionResponse, InvocationFailure] =
  ok(
    StorageLibraryVersionResponse(
      kind: StorageLibraryVersionResponseKind.Map_revision_version,
      arm_Map_revision_version: StorageLibraryVersionResponseARMapRevisionVersionMap(
        version: versionText(storageVersion), revision: revisionText(storageRevision)
      ),
    )
  )

proc module_version(
    m: StorageModule, request: StorageModuleVersionRequest
): Result[StorageModuleVersionResponse, InvocationFailure] =
  ok(
    StorageModuleVersionResponse(
      kind: StorageModuleVersionResponseKind.Map_version,
      arm_Map_version:
        StorageModuleVersionResponseARMapVersionMap(version: ModuleVersion),
    )
  )

proc data_dir(
    m: StorageModule, request: StorageDataDirRequest
): Result[StorageDataDirResponse, InvocationFailure] =
  ## A host path in the module's own namespace (§3.7), granted to the operator only.
  ok(
    StorageDataDirResponse(
      kind: StorageDataDirResponseKind.Map_path,
      arm_Map_path: StorageDataDirResponseARMapPathMap(path: m.node.stateDir),
    )
  )

proc peer_id(
    m: StorageModule, request: StoragePeerIdRequest
): Result[StoragePeerIdResponse, InvocationFailure] =
  m.needsNode(StoragePeerIdResponse)
  ok(
    StoragePeerIdResponse(
      kind: StoragePeerIdResponseKind.Map_peer_id,
      arm_Map_peer_id: StoragePeerIdResponseARMapPeerIdMap(
        peer_id: $m.node.server.node.switch.peerInfo.peerId
      ),
    )
  )

proc spr(
    m: StorageModule, request: StorageSprRequest
): Result[StorageSprResponse, InvocationFailure] =
  m.needsNode(StorageSprResponse)
  let text = m.node.server.node.discovery.getSpr().valueOr:
    return refuse(StorageSprResponse, StorageFailureCodeKind.Failed, error.msg)
  ok(
    StorageSprResponse(
      kind: StorageSprResponseKind.Map_spr,
      arm_Map_spr: StorageSprResponseARMapSprMap(spr: text),
    )
  )

func addrTexts(addrs: openArray[MultiAddress]): seq[string] =
  for a in addrs:
    result.add $a

proc debug(
    m: StorageModule, request: StorageDebugRequest
): Result[StorageDebugResponse, InvocationFailure] =
  ## Typed from `Discovery.routingTable` (§3.6).
  type
    R = StorageDebugResponse
    Table = StorageDebugResponseARMapAddrsPeerIdRoutingTableSprRoutingTableMap
    Local = StorageDebugResponseARMapAddrsPeerIdRoutingTableSprRoutingTableLocalMap

  m.needsNode(R)
  let
    d = m.node.server.node.discovery
    info = m.node.server.node.switch.peerInfo
    text = d.getSpr().valueOr:
      return refuse(R, StorageFailureCodeKind.Failed, error.msg)
    table = d.routingTable()
    now = Moment.now()
  var peers: seq[StorageRoutingPeer]
  for p in table.peers:
    var addrs: seq[string]
    for a in p.record.addresses:
      addrs.add $a.address
    peers.add StorageRoutingPeer(
      peer_id: $p.record.peerId,
      addrs: addrs,
      last_seen_ms: uint64(max((now - p.lastSeen).milliseconds, 0)),
    )
  var localAddrs: seq[string]
  for a in table.localNode.addresses:
    localAddrs.add $a.address
  ok(
    R(
      kind: StorageDebugResponseKind.Map_addrs_peer_id_routing_table_spr,
      arm_Map_addrs_peer_id_routing_table_spr: StorageDebugResponseARMapAddrsPeerIdRoutingTableSprMap(
        peer_id: $info.peerId,
        addrs: addrTexts(info.addrs),
        spr: text,
        routing_table: Table(
          local: Local(peer_id: $table.localNode.peerId, addrs: localAddrs),
          peers: peers,
        ),
      ),
    )
  )

func metricHelp(c: Collector): string =
  ## As libstorage's `jsonHelp`: the text after `# HELP <name> `.
  let prefix = "# HELP " & c.name & " "
  if c.help.startsWith(prefix):
    c.help[prefix.len .. ^1].strip(leading = false, trailing = true)
  else:
    ""

func metricKind(c: Collector): Opt[LcnNSMetricsSourceMetricKindKind] =
  ## As libstorage's `jsonType`; a collector of another type is left out [IMPL].
  let parts = c.typ.splitWhitespace()
  if parts.len != 4 or parts[0] != "#" or parts[1] != "TYPE" or parts[2] != c.name:
    return Opt.none(LcnNSMetricsSourceMetricKindKind)
  case parts[3]
  of "counter":
    Opt.some(LcnNSMetricsSourceMetricKindKind.Counter)
  of "gauge":
    Opt.some(LcnNSMetricsSourceMetricKindKind.Gauge)
  of "histogram":
    Opt.some(LcnNSMetricsSourceMetricKindKind.Histogram)
  of "summary":
    Opt.some(LcnNSMetricsSourceMetricKindKind.Summary)
  else:
    Opt.none(LcnNSMetricsSourceMetricKindKind)

func metricName(name: string): string =
  ## libstorage's prefix (`addMetricsPrefix`): redundant `logos`, `storage` and `_`
  ## fragments are dropped, and `logos_storage_` put in front.
  const fragments = ["logos", "storage", "_"]
  var at = 0
  while true:
    var found = false
    for f in fragments:
      if name.continuesWith(f, at):
        at += f.len
        found = true
        break
    if not found:
      break
  if at == name.len:
    name
  else:
    "logos_storage_" & name[at .. ^1]

var collected {.threadvar.}: seq[LcnNSMetricsSourceMetric]

proc collect_metrics(
    m: StorageModule, request: LcnNSMetricsSourceCollectMetricsRequest
): Result[LcnNSMetricsSourceCollectMetricsResponse, InvocationFailure] =
  ## `lcn.metrics_source.collect_metrics`: typed metrics with `logos_storage_` prefix.
  collected.setLen(0)
  {.cast(gcsafe).}:
    withLock defaultRegistry.lock:
      for c in defaultRegistry.collectors:
        if c.name in ExcludedMetrics:
          continue
        let kind = metricKind(c)
        if kind.isNone:
          continue
        let help = clip(metricHelp(c))
        proc addMetric(
            name: string,
            value: float64,
            labels: openArray[string] = [],
            labelValues: openArray[string] = [],
            timestamp: Time,
        ) {.gcsafe, raises: [].} =
          var ls: seq[LcnNSMetricsSourceLabel]
          for i in 0 ..< min(labels.len, labelValues.len):
            ls.add LcnNSMetricsSourceLabel(name: labels[i], value: labelValues[i])
          collected.add LcnNSMetricsSourceMetric(
            name: metricName(name),
            kind: LcnNSMetricsSourceMetricKind(kind: kind.get),
            help: help,
            value: $value,
            labels: ls,
          )

        try:
          metrics.collect(c, addMetric)
        except CatchableError:
          discard
  ok(
    LcnNSMetricsSourceCollectMetricsResponse(
      kind: LcnNSMetricsSourceCollectMetricsResponseKind.Map_metrics,
      arm_Map_metrics:
        LcnNSMetricsSourceCollectMetricsResponseARMapMetricsMap(metrics: move collected),
    )
  )

proc collect_open_metrics_text(
    m: StorageModule, request: LcnNSMetricsSourceCollectOpenMetricsTextRequest
): Result[LcnNSMetricsSourceCollectOpenMetricsTextResponse, InvocationFailure] =
  ok(
    LcnNSMetricsSourceCollectOpenMetricsTextResponse(
      kind: LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_failure,
      arm_Map_failure: LcnNSMetricsSourceCollectOpenMetricsTextResponseARMapFailureMap(
        failure: LcnNSMetricsSourceFailure(
          code: LcnNSMetricsSourceFailureCodeChoice(
            kind: LcnNSMetricsSourceFailureCodeChoiceKind.Unavailable
          ),
          detail: Opt.some("use collect_metrics"),
        )
      ),
    )
  )

proc set_log_level(
    m: StorageModule, request: StorageSetLogLevelRequest
): Result[StorageSetLogLevelResponse, InvocationFailure] =
  ## `updateLogLevel`, typed. Until the next start of the instance (no live
  ## reconfiguration). An unknown topic is `invalid-argument`, and then nothing changes.
  type R = StorageSetLogLevelResponse
  let topics = request.topics.get(@[])
  for t in topics:
    if getTopicState(t.topic).isNil:
      return
        refuse(R, StorageFailureCodeKind.Invalid_argument, "unknown topic: " & t.topic)
  topics_registry.setLogLevel(toLogLevel(request.level))
  for t in topics:
    discard setTopicState(t.topic, TopicState.Normal, toLogLevel(t.level))
  ok(R(kind: StorageSetLogLevelResponseKind.Map))

proc space(
    m: StorageModule, request: StorageSpaceRequest
): Result[StorageSpaceResponse, InvocationFailure] =
  type R = StorageSpaceResponse
  m.needsNode(R)
  let repo = m.node.server.repoStore
  ok(
    R(
      kind:
        StorageSpaceResponseKind.Map_quota_max_bytes_quota_reserved_bytes_quota_used_bytes_total_blocks,
      arm_Map_quota_max_bytes_quota_reserved_bytes_quota_used_bytes_total_blocks: StorageSpaceResponseARMapQuotaMaxBytesQuotaReservedBytesQuotaUsedBytesTotalBlocksMap(
        total_blocks: uint64(repo.totalBlocks),
        quota_max_bytes: uint64(repo.quotaMaxBytes),
        quota_used_bytes: uint64(repo.quotaUsedBytes),
        quota_reserved_bytes: uint64(repo.quotaReservedBytes),
      ),
    )
  )

# lcn.storage_fetch (G428) -------------------------------------------------------------

proc fetch_readiness(
    m: StorageModule, request: LcnNSStorageFetchFetchReadinessRequest
): Result[LcnNSStorageFetchFetchReadinessResponse, InvocationFailure] =
  ok(LcnNSStorageFetchFetchReadinessResponse(readiness: fetchReadiness(m.readinessNow)))

func fetchCode(code: FetchCode): LcnNSStorageFetchFailureCodeChoiceKind =
  case code
  of FetchCode.invalidLength:
    LcnNSStorageFetchFailureCodeChoiceKind.Invalid_length
  of FetchCode.invalidLocator:
    LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator
  of FetchCode.notReady:
    LcnNSStorageFetchFailureCodeChoiceKind.Not_ready
  of FetchCode.unavailable:
    LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
  of FetchCode.outOfRange:
    LcnNSStorageFetchFailureCodeChoiceKind.Out_of_range

proc fetchFailure(m: StorageModule, e: FetchError): LcnNSStorageFetchFailure =
  ## [SPEC STORAGE-FETCH §3] A response arm, never `NOT_READY`; `detail` is the
  ## module's own text. A `not-ready` answer while the node runs notes the read, which
  ## starts a probe while offline (G427).
  if e.code == FetchCode.notReady and not m.poll.isNil and m.state == NodeState.running:
    m.poll.noteRead()
  LcnNSStorageFetchFailure(
    code: LcnNSStorageFetchFailureCodeChoice(kind: fetchCode(e.code)),
    detail: Opt.some(clip(e.detail)),
  )

proc fetchServer(m: StorageModule): Result[FetchServer, FetchError] =
  ## Check 3's first part: `not-ready` unless the inner node runs (§3.5).
  if m.state != NodeState.running or m.fetch.isNil:
    return err(
      FetchError(
        code: FetchCode.notReady, detail: "storage_module is " & $m.readinessNow
      )
    )
  ok(m.fetch)

proc statRefusal(
    m: StorageModule, e: FetchError
): Result[LcnNSStorageFetchStatObjectResponse, InvocationFailure] =
  ok(
    LcnNSStorageFetchStatObjectResponse(
      kind: LcnNSStorageFetchStatObjectResponseKind.Map_failure,
      arm_Map_failure:
        LcnNSStorageFetchStatObjectResponseARMapFailureMap(failure: m.fetchFailure(e)),
    )
  )

proc readRefusal(
    m: StorageModule, e: FetchError
): Result[LcnNSStorageFetchReadObjectResponse, InvocationFailure] =
  ok(
    LcnNSStorageFetchReadObjectResponse(
      kind: LcnNSStorageFetchReadObjectResponseKind.Map_failure,
      arm_Map_failure:
        LcnNSStorageFetchReadObjectResponseARMapFailureMap(failure: m.fetchFailure(e)),
    )
  )

proc stat_object(
    m: StorageModule, request: LcnNSStorageFetchStatObjectRequest, inv: Invocation
): Future[Result[LcnNSStorageFetchStatObjectResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  ## [SPEC STORAGE-FETCH §3] The locator, then availability; the size from the
  ## manifest alone, with no download started (§3.5).
  let cid = parseLocator(request.`object`).valueOr:
    return m.statRefusal(error)
  let server = m.fetchServer().valueOr:
    return m.statRefusal(error)
  let size = (await server.stat(cid, m.readinessNow == Readiness.ready)).valueOr:
    return m.statRefusal(error)
  ok(
    LcnNSStorageFetchStatObjectResponse(
      kind: LcnNSStorageFetchStatObjectResponseKind.Map_size,
      arm_Map_size: LcnNSStorageFetchStatObjectResponseARMapSizeMap(size: size),
    )
  )

proc read_object(
    m: StorageModule, request: LcnNSStorageFetchReadObjectRequest, inv: Invocation
): Future[Result[LcnNSStorageFetchReadObjectResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  ## [SPEC STORAGE-FETCH §3] The length, the locator, availability, then the range.
  ## The bytes go back in this Response, to the caller's route only (§3.5). A cancelled
  ## call ends its own wait, and the module's own download with it when it was the
  ## only read waiting (A1).
  let began = Moment.now()
  checkLength(request.length).isOkOr:
    return m.readRefusal(error)
  let cid = parseLocator(request.`object`).valueOr:
    return m.readRefusal(error)
  let server = m.fetchServer().valueOr:
    return m.readRefusal(error)
  var data = (
    await server.read(
      cid, request.offset, request.length, m.readinessNow == Readiness.ready, began
    )
  ).valueOr:
    return m.readRefusal(error)
  ok(
    LcnNSStorageFetchReadObjectResponse(
      kind: LcnNSStorageFetchReadObjectResponseKind.Map_data,
      arm_Map_data: LcnNSStorageFetchReadObjectResponseARMapDataMap(data: move data),
    )
  )

# The data methods (N-4.4) ------------------------------------------------------------

template refuseWith[R](T: typedesc[R], r: Refusal): untyped =
  Result[T, InvocationFailure].ok(refusal(T, r.code, r.detail))

template answer[R](
    T: typedesc[R], kindName, armName: untyped, value: untyped
): untyped =
  Result[T, InvocationFailure].ok(
    T(kind: typeof(default(T).kind).kindName, armName: value)
  )

const NodeStopped = "the node is stopped"

proc nodeStopped(m: StorageModule): bool =
  ## G97: the methods that need the node answer `not-started` while it is stopped or
  ## stopping. (An `async` handler cannot use `needsNode`: a template's `return` is
  ## not the handler's.)
  m.state != NodeState.running or m.node.server.isNil or m.data.isNil

proc transfersStopped(m: StorageModule): bool =
  ## G97: `not-started` while the node is stopped. During a stop's drain a new
  ## transfer answers `stopping` (from `Transfers`), and a session the drain holds
  ## goes on.
  m.state == NodeState.stopped or m.transfers.isNil or m.data.isNil

proc sessionOwner(inv: Invocation): Result[CallerKey, Refusal] =
  ## [plan §3.6] A session belongs to its caller's Runtime and module instance. A caller
  ## with no module-instance view (a system service, or a `_MODULE_dispatch` call, which
  ## has no caller) cannot open or use one.
  const NoModule = "sessions need a module caller"
  let c = inv.caller().valueOr:
    return err(refusal(StorageFailureCodeKind.Invalid_argument, NoModule))
  if c.kind != ckModule or c.moduleInstance.isNone:
    return err(refusal(StorageFailureCodeKind.Invalid_argument, NoModule))
  ok((runtime: c.runtimeInstance, module: c.moduleInstance.get))

proc uploadProgress(inv: Invocation): PublishProgress =
  ## [plan §3.6] Invocation-scoped: to the calling route alone.
  return proc(bytes: uint64, total: Opt[uint64]) {.async: (raises: []).} =
    let sent =
      await inv.publishScoped(StorageUploadProgressEvent(bytes: bytes, total: total))
    if sent.isErr:
      discard # [IMPL] no delivery guarantee for events (R l.1162)

proc downloadProgress(inv: Invocation): PublishProgress =
  return proc(bytes: uint64, total: Opt[uint64]) {.async: (raises: []).} =
    let sent =
      await inv.publishScoped(StorageDownloadProgressEvent(bytes: bytes, total: total))
    if sent.isErr:
      discard

proc callTransport(
    m: StorageModule, private: Opt[bool]
): Result[DownloadTransport, Refusal] =
  m.node.server.node.transportFor(private.get(false))

func locator(cid: Cid): seq[byte] =
  ## The object's `lcn.storage_fetch` locator: the binary form of its manifest CID (G5).
  cid.data.buffer

# Uploads

proc upload_file(
    m: StorageModule, request: StorageUploadFileRequest, inv: Invocation
): Future[Result[StorageUploadFileResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageUploadFileResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = (
    await m.transfers.uploadFile(
      request.path, request.chunk_size, request.advertise.get(true), uploadProgress(inv)
    )
  ).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_cid_locator,
    arm_Map_cid_locator,
    StorageUploadFileResponseARMapCidLocatorMap(cid: $cid, locator: locator(cid)),
  )

proc upload_init(
    m: StorageModule, request: StorageUploadInitRequest, inv: Invocation
): Future[Result[StorageUploadInitResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageUploadInitResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  let id = m.transfers.uploadInit(
    owner,
    request.filename,
    request.mimetype,
    request.chunk_size,
    request.advertise.get(true),
  ).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_session,
    arm_Map_session,
    StorageUploadInitResponseARMapSessionMap(session: id),
  )

proc upload_chunk(
    m: StorageModule, request: StorageUploadChunkRequest, inv: Invocation
): Future[Result[StorageUploadChunkResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageUploadChunkResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  let bytes = (await m.transfers.uploadChunk(owner, request.session, request.data)).valueOr:
    return refuseWith(R, error)
  answer(
    R, Map_bytes, arm_Map_bytes, StorageUploadChunkResponseARMapBytesMap(bytes: bytes)
  )

proc upload_finalize(
    m: StorageModule, request: StorageUploadFinalizeRequest, inv: Invocation
): Future[Result[StorageUploadFinalizeResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageUploadFinalizeResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  let cid = (
    await m.transfers.uploadFinalize(owner, request.session, uploadProgress(inv))
  ).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_cid_locator,
    arm_Map_cid_locator,
    StorageUploadFinalizeResponseARMapCidLocatorMap(cid: $cid, locator: locator(cid)),
  )

proc upload_cancel(
    m: StorageModule, request: StorageUploadCancelRequest, inv: Invocation
): Future[Result[StorageUploadCancelResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageUploadCancelResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  (await m.transfers.uploadCancel(owner, request.session)).isOkOr:
    return refuseWith(R, error)
  answer(R, Map, arm_Map, StorageUploadCancelResponseARMapMap())

# Downloads

proc download_to_file(
    m: StorageModule, request: StorageDownloadToFileRequest, inv: Invocation
): Future[Result[StorageDownloadToFileResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageDownloadToFileResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let transport = m.callTransport(request.private).valueOr:
    return refuseWith(R, error)
  let bytes = (
    await m.transfers.downloadToFile(
      cid,
      request.path,
      request.local.get(false),
      transport,
      request.chunk_size,
      downloadProgress(inv),
    )
  ).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_bytes,
    arm_Map_bytes,
    StorageDownloadToFileResponseARMapBytesMap(bytes: bytes),
  )

proc download_init(
    m: StorageModule, request: StorageDownloadInitRequest, inv: Invocation
): Future[Result[StorageDownloadInitResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageDownloadInitResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let transport = m.callTransport(request.private).valueOr:
    return refuseWith(R, error)
  let opened = (
    await m.transfers.downloadInit(owner, cid, request.local.get(false), transport)
  ).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_session_size,
    arm_Map_session_size,
    StorageDownloadInitResponseARMapSessionSizeMap(
      session: opened.id, size: opened.size
    ),
  )

proc download_chunk(
    m: StorageModule, request: StorageDownloadChunkRequest, inv: Invocation
): Future[Result[StorageDownloadChunkResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageDownloadChunkResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  var chunk = (await m.transfers.downloadChunk(owner, request.session, request.max)).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_data_eof,
    arm_Map_data_eof,
    StorageDownloadChunkResponseARMapDataEofMap(data: move chunk.data, eof: chunk.eof),
  )

proc download_cancel(
    m: StorageModule, request: StorageDownloadCancelRequest, inv: Invocation
): Future[Result[StorageDownloadCancelResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageDownloadCancelResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let owner = sessionOwner(inv).valueOr:
    return refuseWith(R, error)
  (await m.transfers.downloadCancel(owner, request.session)).isOkOr:
    return refuseWith(R, error)
  answer(R, Map, arm_Map, StorageDownloadCancelResponseARMapMap())

proc download_manifest(
    m: StorageModule, request: StorageDownloadManifestRequest, inv: Invocation
): Future[Result[StorageDownloadManifestResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageDownloadManifestResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let transport = m.callTransport(request.private).valueOr:
    return refuseWith(R, error)
  let info = (await m.data.downloadManifest(cid, transport)).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_block_size_dataset_size_tree_cid,
    arm_Map_block_size_dataset_size_tree_cid,
    StorageDownloadManifestResponseARMapBlockSizeDatasetSizeTreeCidMap(
      tree_cid: info.treeCid,
      dataset_size: info.datasetSize,
      block_size: info.blockSize,
      filename: info.filename,
      mimetype: info.mimetype,
    ),
  )

# The store

proc exists(
    m: StorageModule, request: StorageExistsRequest, inv: Invocation
): Future[Result[StorageExistsResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageExistsResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let held = (await m.data.exists(cid)).valueOr:
    return refuseWith(R, error)
  answer(
    R, Map_exists, arm_Map_exists, StorageExistsResponseARMapExistsMap(exists: held)
  )

proc fetch(
    m: StorageModule, request: StorageFetchRequest, inv: Invocation
): Future[Result[StorageFetchResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageFetchResponse
  if m.transfersStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let transport = m.callTransport(request.private).valueOr:
    return refuseWith(R, error)
  let id = (await m.data.fetchObject(cid, transport)).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_download_id,
    arm_Map_download_id,
    StorageFetchResponseARMapDownloadIdMap(download_id: id),
  )

proc fetch_status(
    m: StorageModule, request: StorageFetchStatusRequest
): Result[StorageFetchStatusResponse, InvocationFailure] =
  type R = StorageFetchStatusResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let st = m.data.fetchStatus(cid, request.download_id).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_blocks_done_blocks_total_done,
    arm_Map_blocks_done_blocks_total_done,
    StorageFetchStatusResponseARMapBlocksDoneBlocksTotalDoneMap(
      blocks_done: st.blocksDone, blocks_total: st.blocksTotal, done: st.done
    ),
  )

proc fetch_cancel(
    m: StorageModule, request: StorageFetchCancelRequest
): Result[StorageFetchCancelResponse, InvocationFailure] =
  type R = StorageFetchCancelResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  m.data.fetchCancel(cid, request.download_id)
  answer(R, Map, arm_Map, StorageFetchCancelResponseARMapMap())

proc remove(
    m: StorageModule, request: StorageRemoveRequest, inv: Invocation
): Future[Result[StorageRemoveResponse, InvocationFailure]] {.async: (raises: []).} =
  type
    R = StorageRemoveResponse
    K = StorageRemoveResponseARMapRemovedRemovedChoiceKind

  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let removed = (await m.data.remove(cid)).valueOr:
    return refuseWith(R, error)
  let kind =
    case removed
    of RemovedKind.blockOnly: K.Block
    of RemovedKind.dataset: K.Dataset
  answer(
    R,
    Map_removed,
    arm_Map_removed,
    StorageRemoveResponseARMapRemovedMap(
      removed: StorageRemoveResponseARMapRemovedRemovedChoice(kind: kind)
    ),
  )

proc manifests(
    m: StorageModule, request: StorageManifestsRequest, inv: Invocation
): Future[Result[StorageManifestsResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageManifestsResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  var after = Opt.none(Cid)
  if request.after.isSome:
    let cid = parseCidText(request.after.get).valueOr:
      return refuseWith(R, error)
    after = Opt.some(cid)
  let page = (await m.data.manifests(after, request.limit)).valueOr:
    return refuseWith(R, error)
  var entries: seq[StorageManifestEntry]
  for e in page.entries:
    entries.add StorageManifestEntry(
      cid: e.cid,
      tree_cid: e.treeCid,
      dataset_size: e.datasetSize,
      filename: e.filename,
      mimetype: e.mimetype,
    )
  answer(
    R,
    Map_manifests,
    arm_Map_manifests,
    StorageManifestsResponseARMapManifestsMap(manifests: entries, next: page.next),
  )

proc get_advertise(
    m: StorageModule, request: StorageGetAdvertiseRequest, inv: Invocation
): Future[Result[StorageGetAdvertiseResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageGetAdvertiseResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let advertised = (await m.data.getAdvertise(cid)).valueOr:
    return refuseWith(R, error)
  answer(
    R,
    Map_advertise,
    arm_Map_advertise,
    StorageGetAdvertiseResponseARMapAdvertiseMap(advertise: advertised),
  )

proc set_advertise(
    m: StorageModule, request: StorageSetAdvertiseRequest, inv: Invocation
): Future[Result[StorageSetAdvertiseResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageSetAdvertiseResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  (await m.data.setAdvertise(cid, request.advertise)).isOkOr:
    return refuseWith(R, error)
  answer(R, Map, arm_Map, StorageSetAdvertiseResponseARMapMap())

proc connect(
    m: StorageModule, request: StorageConnectRequest, inv: Invocation
): Future[Result[StorageConnectResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageConnectResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  (await m.data.connect(request.peer_id, request.addrs.get(@[]))).isOkOr:
    return refuseWith(R, error)
  answer(R, Map, arm_Map, StorageConnectResponseARMapMap())

# Storage Name Service (SNS, v0.6.0) ---------------------------------------------------

proc name_publish(
    m: StorageModule, request: StorageNamePublishRequest, inv: Invocation
): Future[Result[StorageNamePublishResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageNamePublishResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let cid = parseCidText(request.cid).valueOr:
    return refuseWith(R, error)
  let sequence =
    if request.seqnum.isSome and request.seqnum.get != 0'u64:
      request.seqnum
    else:
      Opt.none(uint64)
  try:
    let signed = (
      await m.node.server.namePublisher.publish(request.label, cid, sequence)
    ).valueOr:
      let code =
        if "seqnum" in error.msg or "Label" in error.msg:
          StorageFailureCodeKind.Invalid_argument
        else:
          StorageFailureCodeKind.Failed
      return refuse(R, code, error.msg)
    return answer(
      R,
      Map_name_key,
      arm_Map_name_key,
      StorageNamePublishResponseARMapNameKeyMap(name_key: nameKeyString(signed)),
    )
  except CancelledError:
    return refuse(R, StorageFailureCodeKind.Unavailable, "operation cancelled")

proc name_stop_publishing(
    m: StorageModule, request: StorageNameStopPublishingRequest, inv: Invocation
): Future[Result[StorageNameStopPublishingResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageNameStopPublishingResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  try:
    (await m.node.server.namePublisher.stopPublishing(request.label)).isOkOr:
      let code =
        if "Label" in error.msg:
          StorageFailureCodeKind.Invalid_argument
        else:
          StorageFailureCodeKind.Failed
      return refuse(R, code, error.msg)
    return answer(R, Map, arm_Map, StorageNameStopPublishingResponseARMapMap())
  except CancelledError:
    return refuse(R, StorageFailureCodeKind.Unavailable, "operation cancelled")

proc name_refresh(
    m: StorageModule, request: StorageNameRefreshRequest, inv: Invocation
): Future[Result[StorageNameRefreshResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageNameRefreshResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let name = parseName(request.name_key).valueOr:
    return refuse(R, StorageFailureCodeKind.Invalid_argument, error.msg)
  try:
    (await m.node.server.node.discovery.refresh(name)).isOkOr:
      let code =
        if error.isNoNameRecordError:
          StorageFailureCodeKind.Not_found
        else:
          StorageFailureCodeKind.Unavailable
      return refuse(R, code, error.msg)
    return answer(R, Map, arm_Map, StorageNameRefreshResponseARMapMap())
  except CancelledError:
    return refuse(R, StorageFailureCodeKind.Unavailable, "operation cancelled")

proc name_resolve(
    m: StorageModule, request: StorageNameResolveRequest, inv: Invocation
): Future[Result[StorageNameResolveResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = StorageNameResolveResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let name = parseName(request.name_key).valueOr:
    return refuse(R, StorageFailureCodeKind.Invalid_argument, error.msg)
  try:
    let cidOpt = (await m.node.server.node.discovery.resolve(name)).valueOr:
      return refuse(R, StorageFailureCodeKind.Unavailable, error.msg)
    let cidText =
      if cidOpt.isSome:
        Opt.some($cidOpt.get)
      else:
        Opt.none(string)
    return answer(R, Map, arm_Map, StorageNameResolveResponseARMapMap(cid: cidText))
  except CancelledError:
    return refuse(R, StorageFailureCodeKind.Unavailable, "operation cancelled")

proc name_is_key(
    m: StorageModule, request: StorageNameIsKeyRequest
): Result[StorageNameIsKeyResponse, InvocationFailure] =
  type R = StorageNameIsKeyResponse
  answer(
    R,
    Map_is_key,
    arm_Map_is_key,
    StorageNameIsKeyResponseARMapIsKeyMap(is_key: parseName(request.name_key).isOk),
  )

proc name_resolve_key(
    m: StorageModule, request: StorageNameResolveKeyRequest, inv: Invocation
): Future[Result[StorageNameResolveKeyResponse, InvocationFailure]] {.
    async: (raises: [])
.} =
  type R = StorageNameResolveKeyResponse
  if m.nodeStopped:
    return refuse(R, StorageFailureCodeKind.Not_started, NodeStopped)
  let publicKey = parsePublicKey(request.peer_id).valueOr:
    return refuse(R, StorageFailureCodeKind.Invalid_argument, error.msg)
  try:
    let cidOpt = (
      await m.node.server.node.discovery.resolve(publicKey, request.label)
    ).valueOr:
      return refuse(R, StorageFailureCodeKind.Unavailable, error.msg)
    let cidText =
      if cidOpt.isSome:
        Opt.some($cidOpt.get)
      else:
        Opt.none(string)
    return answer(R, Map, arm_Map, StorageNameResolveKeyResponseARMapMap(cid: cidText))
  except CancelledError:
    return refuse(R, StorageFailureCodeKind.Unavailable, "operation cancelled")

exportStorageModule(StorageModule)
