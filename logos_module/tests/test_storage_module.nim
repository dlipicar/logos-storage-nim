## storage_module through its exported C symbols, in process (plan §7.1), as an ABI
## caller makes the calls: `_MODULE_init` with a configuration input, the node's
## methods, the info methods, `storage.stop` then `storage.start`, the readiness
## events, refused configurations, and `_MODULE_destroy` with its time.
##
## Loopback only: the node is `extip:127.0.0.1` with no bootstrap node, so nothing
## asks the LAN's router for anything (the owner's F1).

import std/[monotimes, os, strutils, times]

import pkg/unittest2
import logos_sdk/cbor
import logos_sdk/pins
import logos_sdk/testing/kitruntime

import ../generated/storage_module_kit
import ../src/storage_module

proc smInit(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.
  importc: "logos_storage_module_MODULE_init", cdecl, gcsafe, raises: []
.}

proc smDestroy(
  module: ptr LogosModuleContext
) {.importc: "logos_storage_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc smFree(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_storage_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc smDispatch(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_storage_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

const ReadinessEvent = "lcn.storage_fetch.fetch_readiness_changed_event"

proc configInput(value: CborValue): seq[byte] =
  ## One `logos.module_configuration.configuration_input` for storage_module's kit.
  encodeCbor(
    cborMap(
      (cbor("value"), cbor(encodeCbor(value))),
      (
        cbor("schema_commitment"),
        cborMap(
          (cbor("commitment_model"), cbor(CommitmentModelId)),
          (cbor("schema_root"), cbor(configurationRoots.schemaRoot)),
          (cbor("schema_subtree_root"), cbor(configurationRoots.subtreeRoot)),
          (cbor("hash_profile"), cbor(HashProfileId)),
          (cbor("hash_suite"), cbor(HashSuiteId)),
        ),
      ),
      (cbor("value_revision"), cbor(1'u64)),
    )
  )

proc aloneConfig(): CborValue =
  ## A node without bootstrap nodes: `extip`, on loopback, at any free port.
  cborMap(
    (
      cbor"network",
      cborMap(
        (cbor"listen_ip", cbor"127.0.0.1"),
        (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
      ),
    ),
    (cbor"log", cborMap((cbor"level", cbor"warn"))),
  )

proc freshDir(name: string): string =
  result = getTempDir() / "n4-module" / name
  removeDir(result)
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc initModule(
    stateDir: string, config: CborValue, ctx: var ptr LogosModuleContext
): (int, string) =
  let configuration = configInput(config)
  var i = input(stateDir = cstring(stateDir), configuration = configuration)
  ctx = nil
  let r = smInit(addr i, addr ctx)
  (int(r.code), (if r.message == nil: "" else: $r.message))

proc request[T](v: T): seq[byte] =
  encode(v).get

proc callOk[Resp](ctx: ptr LogosModuleContext, bare: string, params: seq[byte]): Resp =
  let c = call(smDispatch, smFree, ctx, bare, params)
  checkpoint bare & ": " & $c.code
  doAssert c.code == ecOk, bare & " answered " & $c.code
  Resp.decode(c.response).get

proc status(ctx: ptr LogosModuleContext): StorageStatusResponse =
  callOk[StorageStatusResponse](ctx, "status", request(StorageStatusRequest()))

proc readinessOf(s: StorageStatusResponse): StorageReadinessKind =
  doAssert s.kind == StorageStatusResponseKind.Map_node_peers_readiness
  s.arm_Map_node_peers_readiness.readiness.kind

proc nodeOf(
    s: StorageStatusResponse
): StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind =
  s.arm_Map_node_peers_readiness.node.kind

proc waitReady(ctx: ptr LogosModuleContext, within = initDuration(seconds = 10)): bool =
  let until = getMonoTime() + within
  while getMonoTime() < until:
    if status(ctx).readinessOf == StorageReadinessKind.Ready:
      return true
    sleep(50)
  false

proc readinessEvents(): seq[string] =
  ## The readiness values published so far, in order.
  withLock publishedLock:
    for (name, payload, _) in published:
      if name == ReadinessEvent:
        let e = LcnNSStorageFetchFetchReadinessChangedEvent.decode(payload).get
        result.add toLowerAscii($e.readiness.kind)

proc clearPublished() =
  withLock publishedLock:
    published.setLen(0)

template failureOf(r: untyped): StorageFailureCodeKind =
  r.arm_Map_failure.failure.code.kind

suite "storage_module through its C symbols":
  test "init, the node's methods, stop, start and destroy":
    clearPublished()
    let dir = freshDir("lifecycle")
    var ctx: ptr LogosModuleContext
    let (code, message) = initModule(dir, aloneConfig(), ctx)
    checkpoint message
    check code == 0
    check ctx != nil

    check waitReady(ctx)
    let s = status(ctx)
    check s.nodeOf == StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind.Running
    check s.arm_Map_node_peers_readiness.peers == 0

    let fr = callOk[LcnNSStorageFetchFetchReadinessResponse](
      ctx, "fetch_readiness", request(LcnNSStorageFetchFetchReadinessRequest())
    )
    check fr.readiness.kind == LcnNSStorageFetchReadinessKind.Ready

    # The info methods.
    let lv = callOk[StorageLibraryVersionResponse](
      ctx, "library_version", request(StorageLibraryVersionRequest())
    )
    check lv.kind == StorageLibraryVersionResponseKind.Map_revision_version
    check lv.arm_Map_revision_version.version.len > 0
    let mv = callOk[StorageModuleVersionResponse](
      ctx, "module_version", request(StorageModuleVersionRequest())
    )
    check mv.arm_Map_version.version == ModuleVersion
    let dd =
      callOk[StorageDataDirResponse](ctx, "data_dir", request(StorageDataDirRequest()))
    check dd.arm_Map_path.path == dir
    let pid =
      callOk[StoragePeerIdResponse](ctx, "peer_id", request(StoragePeerIdRequest()))
    check pid.kind == StoragePeerIdResponseKind.Map_peer_id
    let peerId = pid.arm_Map_peer_id.peer_id
    check peerId.len > 0
    let sp = callOk[StorageSprResponse](ctx, "spr", request(StorageSprRequest()))
    check sp.arm_Map_spr.spr.startsWith("spr:")
    let dbg = callOk[StorageDebugResponse](ctx, "debug", request(StorageDebugRequest()))
    check dbg.kind == StorageDebugResponseKind.Map_addrs_peer_id_routing_table_spr
    let d = dbg.arm_Map_addrs_peer_id_routing_table_spr
    check d.peer_id == peerId
    check d.routing_table.local.peer_id == peerId
    check d.routing_table.peers.len == 0
    check d.spr == sp.arm_Map_spr.spr
    let space =
      callOk[StorageSpaceResponse](ctx, "space", request(StorageSpaceRequest()))
    check space.arm_Map_quota_max_bytes_quota_reserved_bytes_quota_used_bytes_total_blocks.quota_max_bytes ==
      20'u64 * 1024 * 1024 * 1024
    let metrics = callOk[StorageCollectMetricsResponse](
      ctx, "collect_metrics", request(StorageCollectMetricsRequest())
    )
    check metrics.kind == StorageCollectMetricsResponseKind.Map_metrics
    for m in metrics.arm_Map_metrics.metrics:
      check m.name.startsWith("logos_storage_") or not m.name.contains("storage")

    let unknownTopic = callOk[StorageSetLogLevelResponse](
      ctx,
      "set_log_level",
      request(
        StorageSetLogLevelRequest(
          level: StorageLogLevel(kind: StorageLogLevelKind.Info),
          topics: Opt.some(
            @[
              StorageSetLogLevelRequestTopicsLIMap(
                topic: "no-such-topic",
                level: StorageLogLevel(kind: StorageLogLevelKind.Trace),
              )
            ]
          ),
        )
      ),
    )
    check unknownTopic.kind == StorageSetLogLevelResponseKind.Map_failure
    check unknownTopic.failureOf == StorageFailureCodeKind.Invalid_argument
    let levelSet = callOk[StorageSetLogLevelResponse](
      ctx,
      "set_log_level",
      request(
        StorageSetLogLevelRequest(
          level: StorageLogLevel(kind: StorageLogLevelKind.Warn)
        )
      ),
    )
    check levelSet.kind == StorageSetLogLevelResponseKind.Map

    # A data method before N-4.4, and a read before N-4.3.
    let ex = callOk[StorageExistsResponse](
      ctx, "exists", request(StorageExistsRequest(cid: "zDvZRwzm"))
    )
    check ex.kind == StorageExistsResponseKind.Map_failure
    check ex.failureOf == StorageFailureCodeKind.Failed
    let st = callOk[LcnNSStorageFetchStatObjectResponse](
      ctx, "stat_object", request(LcnNSStorageFetchStatObjectRequest(`object`: @[1'u8]))
    )
    check st.kind == LcnNSStorageFetchStatObjectResponseKind.Map_failure
    check st.arm_Map_failure.failure.code.kind ==
      LcnNSStorageFetchFailureCodeChoiceKind.Unavailable

    # storage.stop: the preparation method.
    let stopBegan = getMonoTime()
    let stopped =
      callOk[StorageStopResponse](ctx, "stop", request(StorageStopRequest()))
    echo "  measured: storage.stop ", (getMonoTime() - stopBegan).inMilliseconds, " ms"
    check stopped.kind == StorageStopResponseKind.Map_cancelled_discovery_stopped_drained
    let o = stopped.arm_Map_cancelled_discovery_stopped_drained
    check o.drained == 0 and o.cancelled == 0
    check o.discovery_stopped
    let after = status(ctx)
    check after.nodeOf ==
      StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind.Stopped
    check after.readinessOf == StorageReadinessKind.Offline
    let notStarted =
      callOk[StoragePeerIdResponse](ctx, "peer_id", request(StoragePeerIdRequest()))
    check notStarted.kind == StoragePeerIdResponseKind.Map_failure
    check notStarted.failureOf == StorageFailureCodeKind.Not_started
    let st2 = callOk[LcnNSStorageFetchStatObjectResponse](
      ctx, "stat_object", request(LcnNSStorageFetchStatObjectRequest(`object`: @[1'u8]))
    )
    check st2.arm_Map_failure.failure.code.kind ==
      LcnNSStorageFetchFailureCodeChoiceKind.Not_ready
    # A second stop answers at once.
    let again = callOk[StorageStopResponse](ctx, "stop", request(StorageStopRequest()))
    check again.arm_Map_cancelled_discovery_stopped_drained.discovery_stopped
    let tooLong = callOk[StorageStopResponse](
      ctx, "stop", request(StorageStopRequest(drain_ms: Opt.some(600_001'u32)))
    )
    check tooLong.failureOf == StorageFailureCodeKind.Invalid_argument

    # storage.start: a new node, the same key.
    let started =
      callOk[StorageStartResponse](ctx, "start", request(StorageStartRequest()))
    check started.kind == StorageStartResponseKind.Map_readiness
    check waitReady(ctx)
    let pid2 =
      callOk[StoragePeerIdResponse](ctx, "peer_id", request(StoragePeerIdRequest()))
    check pid2.arm_Map_peer_id.peer_id == peerId
    let startedAgain =
      callOk[StorageStartResponse](ctx, "start", request(StorageStartRequest()))
    check startedAgain.arm_Map_readiness.readiness.kind == StorageReadinessKind.Ready

    check readinessEvents() == @["ready", "offline", "ready"]

    let began = getMonoTime()
    smDestroy(ctx)
    let took = getMonoTime() - began
    echo "  measured: destroy after a restart ", took.inMilliseconds, " ms"
    check took < initDuration(seconds = 5)

  test "a refused configuration fails init in the module's words":
    let dir = freshDir("refused")
    var ctx: ptr LogosModuleContext
    let (code, message) = initModule(dir, cborMap(), ctx)
    check code == ord(ecInvalidParams)
    check message.contains("needs at least one network.bootstrap node")
    check ctx == nil

    # Not a value of the schema: the kit refuses it before the module sees it.
    let (code2, _) =
      initModule(dir, cborMap((cbor"network", cborMap((cbor"nat", cbor"upnp")))), ctx)
    check code2 == ord(ecInvalidParams)
    check ctx == nil

  test "a destroy right after init, and init again on the same state":
    let dir = freshDir("again")
    var ctx: ptr LogosModuleContext
    for round in 1 .. 2:
      checkpoint "round " & $round
      let (code, message) = initModule(dir, aloneConfig(), ctx)
      checkpoint message
      check code == 0
      let began = getMonoTime()
      smDestroy(ctx)
      let took = getMonoTime() - began
      echo "  measured: destroy right after init ", took.inMilliseconds, " ms"
      check took < initDuration(seconds = 5)
    check fileExists(dir / "key")
