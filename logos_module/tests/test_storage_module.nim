## storage_module through its exported C symbols, in process (plan §7.1), as an ABI
## caller makes the calls: `_MODULE_init` with a configuration input, the node's
## methods, the info methods, `storage.stop` then `storage.start`, the readiness
## events, refused configurations, `_MODULE_destroy` with its time, and a second live
## instance refused (G111, G935).
##
## Loopback only (`helpers/kitcalls`): nothing asks the LAN's router for anything.
## The contract suite on the phones too (`tests/mobile.list`, G938).

when not defined(lcnKitStrictDestroy):
  {.
    error:
      "test_storage_module runs strict only; test_storage_module.nims sets lcnKitStrictDestroy"
  .}

import std/[monotimes, os, strutils, times]
when defined(linux):
  import std/sequtils

import pkg/libp2p/cid
import pkg/unittest2

from pkg/storage/conf import storageVersion, storageRevision

import ../src/storage_module
import ./helpers/kitcalls
import ./helpers/locators

suite "library_version's texts":
  test "a build without git history answers within the contract":
    # staticExec returns git's error text: a tree with no .git, or no tag.
    let notRepo = "fatal: not a git repository (or any of the parent directories): .git"
    check versionText(notRepo) == UntaggedVersion
    check versionText("fatal: No names found, cannot describe anything.") ==
      UntaggedVersion
    check versionText("") == UntaggedVersion
    check versionText(UntaggedVersion) == UntaggedVersion
    check versionText("v0.5.3") == "v0.5.3"
    check versionText("v" & "1".repeat(64)) == UntaggedVersion
    check revisionText(notRepo) == UnknownRevision
    check revisionText("") == UnknownRevision
    check revisionText("863530d9") == "863530d9"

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
    check lv.arm_Map_revision_version.version == versionText(storageVersion)
    check lv.arm_Map_revision_version.revision == revisionText(storageRevision)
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
    let metrics = callOk[LcnNSMetricsSourceCollectMetricsResponse](
      ctx, "collect_metrics", request(LcnNSMetricsSourceCollectMetricsRequest())
    )
    check metrics.kind == LcnNSMetricsSourceCollectMetricsResponseKind.Map_metrics
    var sawStorageMetric = false
    for m in metrics.arm_Map_metrics.metrics:
      check m.name.startsWith("logos_storage_") or not m.name.contains("storage")
      if m.name.startsWith("logos_storage_"):
        sawStorageMetric = true
    check sawStorageMetric

    let om = callOk[LcnNSMetricsSourceCollectOpenMetricsTextResponse](
      ctx,
      "collect_open_metrics_text",
      request(LcnNSMetricsSourceCollectOpenMetricsTextRequest()),
    )
    check om.kind == LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_failure
    check om.arm_Map_failure.failure.code.kind ==
      LcnNSMetricsSourceFailureCodeChoiceKind.Unavailable

    # Storage Name Service (SNS, v0.6.0): name_is_key, name_publish, name_resolve,
    # name_resolve_key, name_refresh, name_stop_publishing.
    let notKey = callOk[StorageNameIsKeyResponse](
      ctx, "name_is_key", request(StorageNameIsKeyRequest(name_key: "not-a-name-key"))
    )
    check notKey.kind == StorageNameIsKeyResponseKind.Map_is_key
    check not notKey.arm_Map_is_key.is_key

    let publishedCid = $absentManifestCid("sns")
    let pub = callOk[StorageNamePublishResponse](
      ctx,
      "name_publish",
      request(StorageNamePublishRequest(label: "test-label", cid: publishedCid)),
    )
    if pub.kind == StorageNamePublishResponseKind.Map_failure:
      checkpoint "name_publish failure: code=" & $pub.arm_Map_failure.failure.code.kind &
        " detail=" & pub.arm_Map_failure.failure.detail.get("")
    check pub.kind == StorageNamePublishResponseKind.Map_name_key
    let nameKey = pub.arm_Map_name_key.name_key
    check nameKey.len > 0

    let isKey = callOk[StorageNameIsKeyResponse](
      ctx, "name_is_key", request(StorageNameIsKeyRequest(name_key: nameKey))
    )
    check isKey.kind == StorageNameIsKeyResponseKind.Map_is_key
    check isKey.arm_Map_is_key.is_key

    let resolved = callOk[StorageNameResolveResponse](
      ctx, "name_resolve", request(StorageNameResolveRequest(name_key: nameKey))
    )
    check resolved.kind == StorageNameResolveResponseKind.Map
    if resolved.arm_Map.cid.isSome:
      check resolved.arm_Map.cid.get == publishedCid

    let resolvedKey = callOk[StorageNameResolveKeyResponse](
      ctx,
      "name_resolve_key",
      request(StorageNameResolveKeyRequest(peer_id: peerId, label: "test-label")),
    )
    check resolvedKey.kind == StorageNameResolveKeyResponseKind.Map
    if resolvedKey.arm_Map.cid.isSome:
      check resolvedKey.arm_Map.cid.get == publishedCid

    let badRefresh = callOk[StorageNameRefreshResponse](
      ctx, "name_refresh", request(StorageNameRefreshRequest(name_key: "not-a-name-key"))
    )
    check badRefresh.kind == StorageNameRefreshResponseKind.Map_failure
    check badRefresh.failureOf == StorageFailureCodeKind.Invalid_argument

    let stopPub = callOk[StorageNameStopPublishingResponse](
      ctx,
      "name_stop_publishing",
      request(StorageNameStopPublishingRequest(label: "test-label")),
    )
    check stopPub.kind == StorageNameStopPublishingResponseKind.Map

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

    # A data method's CID that does not decode (N-4.4), and a locator that is no CID
    # (STORAGE-FETCH §3: the locator is checked before availability).
    let ex = callOk[StorageExistsResponse](
      ctx, "exists", request(StorageExistsRequest(cid: "zDvZRwzm"))
    )
    check ex.kind == StorageExistsResponseKind.Map_failure
    check ex.failureOf == StorageFailureCodeKind.Invalid_cid
    let st = callOk[LcnNSStorageFetchStatObjectResponse](
      ctx, "stat_object", request(LcnNSStorageFetchStatObjectRequest(`object`: @[1'u8]))
    )
    check st.kind == LcnNSStorageFetchStatObjectResponseKind.Map_failure
    check st.arm_Map_failure.failure.code.kind ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator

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
      ctx,
      "stat_object",
      request(LcnNSStorageFetchStatObjectRequest(`object`: absentLocator())),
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
    # `auto` without a bootstrap node: refused before anything starts, so nothing can
    # reach libplum.
    let (code, message) =
      initModule(dir, cborMap((cbor"network", cborMap((cbor"nat", cbor"auto")))), ctx)
    check code == ord(ecInvalidParams)
    check message.contains("needs at least one network.bootstrap node")
    check ctx == nil

    # Not values of the schema: the kit refuses them before the module sees them.
    for mode in ["upnp", "none"]:
      let (code2, _) =
        initModule(dir, cborMap((cbor"network", cborMap((cbor"nat", cbor(mode))))), ctx)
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

when defined(linux):
  proc openCounts(): (int, int) =
    ## The process's open descriptors and threads (Linux and Android's /proc).
    (toSeq(walkDir("/proc/self/fd")).len, toSeq(walkDir("/proc/self/task")).len)

suite "one live instance per process (G111, G935)":
  test "a second live instance is refused before it touches anything":
    let first = freshDir("first")
    let second = freshDir("second")
    var a, b: ptr LogosModuleContext
    let (code, message) = initModule(first, aloneConfig(), a)
    checkpoint message
    check code == 0
    check a != nil
    check waitReady(a)
    when defined(linux):
      let before = openCounts()

    let (refusedCode, refusal) = initModule(second, aloneConfig(), b)
    check refusedCode == ord(ecModule)
    check refusal == LiveRefusal
    check b == nil
    # Nothing in its state directory: no key, no repository.
    var written = 0
    for _ in walkDir(second):
      inc written
    check written == 0
    when defined(linux):
      # The refused instance's module thread is gone, and it left no descriptor.
      var after = openCounts()
      let deadline = getMonoTime() + initDuration(seconds = 5)
      while after != before and getMonoTime() < deadline:
        sleep(50)
        after = openCounts()
      checkpoint "descriptors and threads before " & $before & ", after " & $after
      check after == before

    # The first one runs on, and answers.
    check status(a).nodeOf ==
      StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind.Running
    smDestroy(a)

    # Once it is destroyed, the next one starts.
    let (againCode, againMessage) = initModule(second, aloneConfig(), b)
    checkpoint againMessage
    check againCode == 0
    check b != nil
    check waitReady(b)
    smDestroy(b)
