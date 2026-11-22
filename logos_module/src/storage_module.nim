## storage_module: the Logos Storage node as a thread-confined kit module (plan §3.2,
## §3.6, §3.8; G425, G430). Every handler runs on the context's module thread, where
## the inner node lives.
##
## N-4.2's part: the configuration, the inner node's start and readiness,
## `storage.start` / `stop` / `status`, the info methods, `fetch_readiness`, and
## `destroyModule` in §3.8's order. N-4.3's: `lcn.storage_fetch`'s reads, served by
## `module/fetchserve` (G428), whose bytes go back in each call's own Response. The
## data methods answer `failed`, "not built", until N-4.4.

{.push raises: [], gcsafe.}

import std/[locks, sets, strutils]
from std/times import Time

import pkg/chronos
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
import pkg/storage/node
import pkg/storage/stores/repostore

import ../generated/storage_module_kit
import ./module/config
import ./module/fetchserve
import ./module/innernode
import ./module/readiness

const
  ModuleVersion* = "0.1.0" ## [IMPL] storage_module's own version
  MaxDrain = 600_000'u32 ## `storage.stop`'s `drain_ms` bound (§3.8)
  DefaultDrain = 30_000'u32
  MaxDetail = 256 ## `storage.failure`'s `detail` bound
  NotBuilt = "not built yet (N-4.4)"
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
  # 1-3: no file transfers exist before N-4.4, so none to drain or cancel. A waiting
  # `lcn.storage_fetch` read is no transfer: `stopNode` ends it at once, and it answers
  # `unavailable`, which its consumer retries.
  discard drainMs
  let report = await m.stopNode(StopBudget)
  if report.openAfter.len > 0 or not report.kadStopped:
    warn "storage_module: stop left work",
      kadStopped = report.kadStopped,
      openAfter = $report.openAfter,
      totalMs = report.totalMs
  StopOutcome(drained: 0, cancelled: 0, discoveryStopped: report.kadStopped)

# Lifecycle ---------------------------------------------------------------------------

proc initModule(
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

proc destroyModule(m: StorageModule) {.async: (raises: []).} =
  ## §3.8 without a preparation: end the waiting reads and the module's own downloads
  ## (file transfers come with N-4.4) and the poll;
  ## Kademlia's stop, `StorageServer.stop` and `close`; then the wait for Kademlia until
  ## 5 s after destroy began. After a `storage.stop` it only waits out what that stop
  ## left, up to the same point.
  let began = Moment.now()
  m.destroying = true
  if not m.stopping.isNil and not m.stopping.finished:
    discard await m.stopping
  let report = await m.stopNode(StopBudget - (Moment.now() - began))
  info "storage_module destroyed",
    hadServer = report.hadServer,
    kadStopped = report.kadStopped,
    stopMs = report.stopMs,
    closeMs = report.closeMs,
    totalMs = int64((Moment.now() - began).milliseconds),
    openAfter = $report.openAfter

# storage.start, storage.stop, storage.status -----------------------------------------

proc start(
    m: StorageModule, request: StorageStartRequest, inv: Invocation
): Future[Result[StorageStartResponse, InvocationFailure]] {.async: (raises: []).} =
  ## Undoes `storage.stop` (§3.8): at once on a running node; after a stop a new
  ## node from the instance's configuration, answering once storage's `start` has.
  type R = StorageStartResponse
  if m.state == NodeState.stopping and not m.stopping.isNil:
    discard await m.stopping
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
    m.state = NodeState.stopping
    m.stopping = m.runStop(drainMs)
    outcome = await m.stopping
  of NodeState.stopping:
    outcome = await m.stopping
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

func metricKind(c: Collector): Opt[StorageMetricKindChoiceKind] =
  ## As libstorage's `jsonType`; a collector of another type is left out [IMPL].
  let parts = c.typ.splitWhitespace()
  if parts.len != 4 or parts[0] != "#" or parts[1] != "TYPE" or parts[2] != c.name:
    return Opt.none(StorageMetricKindChoiceKind)
  case parts[3]
  of "counter":
    Opt.some(StorageMetricKindChoiceKind.Counter)
  of "gauge":
    Opt.some(StorageMetricKindChoiceKind.Gauge)
  of "histogram":
    Opt.some(StorageMetricKindChoiceKind.Histogram)
  of "summary":
    Opt.some(StorageMetricKindChoiceKind.Summary)
  else:
    Opt.none(StorageMetricKindChoiceKind)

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

var collected {.threadvar.}: seq[StorageMetric]

proc collect_metrics(
    m: StorageModule, request: StorageCollectMetricsRequest
): Result[StorageCollectMetricsResponse, InvocationFailure] =
  ## `collectMetrics()`, typed: `value` is the float's decimal text (§3.6).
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
          var ls: seq[StorageMetricLabel]
          for i in 0 ..< min(labels.len, labelValues.len):
            ls.add StorageMetricLabel(name: labels[i], value: labelValues[i])
          collected.add StorageMetric(
            name: metricName(name),
            kind: StorageMetricKindChoice(kind: kind.get),
            help: help,
            value: $value,
            labels: ls,
          )

        try:
          metrics.collect(c, addMetric)
        except CatchableError:
          discard
  ok(
    StorageCollectMetricsResponse(
      kind: StorageCollectMetricsResponseKind.Map_metrics,
      arm_Map_metrics:
        StorageCollectMetricsResponseARMapMetricsMap(metrics: move collected),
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

template notBuilt(name: untyped, Req, Resp: typedesc) =
  proc name(m: StorageModule, request: Req): Result[Resp, InvocationFailure] =
    refuse(Resp, StorageFailureCodeKind.Failed, NotBuilt)

notBuilt(connect, StorageConnectRequest, StorageConnectResponse)
notBuilt(
  toggle_private_queries, StorageTogglePrivateQueriesRequest,
  StorageTogglePrivateQueriesResponse,
)
notBuilt(upload_file, StorageUploadFileRequest, StorageUploadFileResponse)
notBuilt(upload_init, StorageUploadInitRequest, StorageUploadInitResponse)
notBuilt(upload_chunk, StorageUploadChunkRequest, StorageUploadChunkResponse)
notBuilt(upload_finalize, StorageUploadFinalizeRequest, StorageUploadFinalizeResponse)
notBuilt(upload_cancel, StorageUploadCancelRequest, StorageUploadCancelResponse)
notBuilt(download_to_file, StorageDownloadToFileRequest, StorageDownloadToFileResponse)
notBuilt(download_init, StorageDownloadInitRequest, StorageDownloadInitResponse)
notBuilt(download_chunk, StorageDownloadChunkRequest, StorageDownloadChunkResponse)
notBuilt(download_cancel, StorageDownloadCancelRequest, StorageDownloadCancelResponse)
notBuilt(
  download_manifest, StorageDownloadManifestRequest, StorageDownloadManifestResponse
)
notBuilt(exists, StorageExistsRequest, StorageExistsResponse)
notBuilt(fetch, StorageFetchRequest, StorageFetchResponse)
notBuilt(fetch_status, StorageFetchStatusRequest, StorageFetchStatusResponse)
notBuilt(fetch_cancel, StorageFetchCancelRequest, StorageFetchCancelResponse)
notBuilt(remove, StorageRemoveRequest, StorageRemoveResponse)
notBuilt(manifests, StorageManifestsRequest, StorageManifestsResponse)
notBuilt(get_advertise, StorageGetAdvertiseRequest, StorageGetAdvertiseResponse)
notBuilt(set_advertise, StorageSetAdvertiseRequest, StorageSetAdvertiseResponse)

exportStorageModule(StorageModule)
