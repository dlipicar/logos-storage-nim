## `lcn.storage_fetch` served by storage_module (plan §3.5, §7.1; G428), in process,
## through the module's exported C symbols.
##
## - The pure rules of `module/fetchserve`: the length, the locator, the range, the
##   bytes cut from a padded block, the read's deadline (P1), and the replacement rule,
##   with a block that leaves a second time in one call (no second replacement).
## - Against a provider seeder on its own thread, first with bounds as long as a cold
##   download needs: a first read's time, the SDK's harness `callChecks` with four
##   handles, the locators, a manifest that does not decode, `stat_object` starting no
##   download, concurrent reads sharing one download, and last a stalled object's held
##   blocks, whose download the destroy ends. Then, over the same state
##   directory with short bounds: a read at its bound and a retry that joins, the idle
##   rule, A1, A2 and the lookup bound. Then `starting` (a held object served, one not
##   held `not-ready`), and blocks that expire under the module through storage's own
##   maintenance.
##
## The cases that need `storage.fetch`, `storage.remove`, `get_advertise` or mix are
## test_module_data's (a claimed download, a remove mid-download, fetched manifests not
## advertised) and test_module_mix's (the private wait end to end, a read bound to its
## transport).
##
## Loopback only: every node is `extip:127.0.0.1`, so nothing asks the LAN's router for
## anything (the owner's F1).

when not defined(lcnKitStrictDestroy):
  {.
    error:
      "test_module_fetch runs strict only; test_module_fetch.nims sets lcnKitStrictDestroy"
  .}

import std/[monotimes, os, sequtils, strutils]
from std/times import initDuration, inMilliseconds

import pkg/unittest2
import pkg/chronos/timer
import pkg/libp2p/cid

import logos_sdk_common/testing/testroute
from logos_sdk/testing/storagefetch import
  FetchFixture, FetchTarget, FetchObject, objectOf, callChecks

import ../src/storage_module
import ../src/module/config
import ../src/module/fetchserve
import ./helpers/[asyncinv, kitcalls, locators, seeder]

const
  BlockBytes = 65536
  MiB = 1_048_576
  LookupMs = 6000
  ColdReadMs = 30_000 ## the first instance's read bound: room for a cold download
  ColdIdleMs = 120_000 ## and its idle limit: no download ends by it in that instance
  ReadMs = 3000 ## the second's
  IdleMs = 2000

# The pure rules ----------------------------------------------------------------------

suite "fetchserve's rules":
  test "the length, the locator, the range":
    check checkLength(0).isErr and checkLength(0).error.code == FetchCode.invalidLength
    check checkLength(1).isOk and checkLength(MaxLength).isOk
    check checkLength(MaxLength + 1).error.code == FetchCode.invalidLength
    check parseLocator([1'u8, 2, 3]).error.code == FetchCode.invalidLocator
    check parseLocator(blockLocator()).error.code == FetchCode.invalidLocator
    let absent = absentManifestCid("rules")
    check parseLocator(locatorOf(absent)).get == absent

    let size = 3'u64 * MiB + 17
    check blockRange(size + 1, 1, size, BlockBytes).error.code == FetchCode.outOfRange
    check blockRange(size, 1, size, BlockBytes).get.n == 0
    let r = blockRange(size - 10, MaxLength, size, BlockBytes).get
    check r.n == 10 and r.first == 48 and r.last == 48
    let r2 = blockRange(BlockBytes - 1, 2, size, BlockBytes).get
    check r2.n == 2 and r2.first == 0 and r2.last == 1

  test "the bytes of a padded last block are cut at the range's end":
    var dst = newSeq[byte](5)
    let padded = newSeqWith(BlockBytes, 7'u8)
    check copyBlock(dst, padded, 2, BlockBytes, 2 * BlockBytes, 5)
    check dst == newSeqWith(5, 7'u8)
    var short = newSeq[byte](10)
    check not copyBlock(short, newSeq[byte](4), 0, BlockBytes, 0, 10)

  test "P1: a direct read waits read_timeout_ms, a private one until the call's bound":
    let s = FetchSettings(
      lookupTimeout: 60.seconds,
      privateLookupTimeout: 120.seconds,
      readTimeout: 60.seconds,
    )
    let began = Moment.now()
    check readDeadline(false, began, began + 5.seconds, s) == began + 65.seconds
    # Private: 180 s after the call began, whatever the lookup used of it.
    check readDeadline(true, began, began, s) == began + 180.seconds
    check readDeadline(true, began, began + 100.seconds, s) == began + 180.seconds

  test "the replacement rule, and a block that leaves a second time in one call":
    check nextStep(DownloadView.running, true, false, false) == Step.wait
    check nextStep(DownloadView.none, false, false, false) == Step.start
    # The module's own download is past a block that left: replaced, once per call.
    check nextStep(DownloadView.past, true, true, false) == Step.replace
    check nextStep(DownloadView.past, true, true, true) == Step.leftAgain
    # An operator's download is left alone.
    check nextStep(DownloadView.past, false, true, false) == Step.leftOther
    # One this read waited on that ended: unavailable; an earlier call's: a new start.
    check nextStep(DownloadView.failed, true, true, false) == Step.failed
    check nextStep(DownloadView.cancelled, true, true, false) == Step.cancelled
    check nextStep(DownloadView.failed, true, false, false) == Step.start
    check nextStep(DownloadView.cancelled, false, false, true) == Step.start

    # One call, as `readBlocks` walks it over a store view where the block left, came
    # back with the replacement, and left again before the read took it.
    var replaced = false
    var steps: seq[Step]
    for view in [
      DownloadView.running, DownloadView.past, DownloadView.running, DownloadView.past
    ]:
      let step = nextStep(view, own = true, waitedOn = true, replaced = replaced)
      steps.add step
      if step == Step.replace:
        replaced = true
      if step in {Step.leftAgain, Step.leftOther, Step.failed, Step.cancelled}:
        break
    check steps == @[Step.wait, Step.replace, Step.wait, Step.leftAgain]

# Against a provider ------------------------------------------------------------------

proc pattern(n, seed: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 131 + (i div BlockBytes) * 17 + seed * 29) and 0xff)

proc fetchMap(lookupMs = LookupMs, readMs = ReadMs, idleMs = IdleMs): CborValue =
  cborMap(
    (cbor"lookup_timeout_ms", cbor(uint64(lookupMs))),
    (cbor"read_timeout_ms", cbor(uint64(readMs))),
    (cbor"download_idle_ms", cbor(uint64(idleMs))),
  )

proc fetchConfig(spr: string, fetch: CborValue, store = cborNull()): CborValue =
  var entries = @[
    (
      cbor"network",
      cborMap(
        (cbor"listen_ip", cbor"127.0.0.1"),
        (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
        (cbor"bootstrap", cborArray(cbor(spr))),
      ),
    ),
    (cbor"log", cborMap((cbor"level", cbor"warn"))),
    (cbor"fetch", fetch),
  ]
  if store != cborNull():
    entries.add((cbor"store", store))
  cborMap(entries)

proc readReq(locator: seq[byte], offset: uint64, length: uint32): seq[byte] =
  request(
    LcnNSStorageFetchReadObjectRequest(
      `object`: locator, offset: offset, length: length
    )
  )

proc readSync(
    ctx: ptr LogosModuleContext, locator: seq[byte], offset: uint64, length: uint32
): LcnNSStorageFetchReadObjectResponse =
  callOk[LcnNSStorageFetchReadObjectResponse](
    ctx, "read_object", readReq(locator, offset, length)
  )

proc statSync(
    ctx: ptr LogosModuleContext, locator: seq[byte]
): LcnNSStorageFetchStatObjectResponse =
  callOk[LcnNSStorageFetchStatObjectResponse](
    ctx, "stat_object", request(LcnNSStorageFetchStatObjectRequest(`object`: locator))
  )

proc readAsync(
    i: int,
    ctx: ptr LogosModuleContext,
    locator: seq[byte],
    offset: uint64,
    length: uint32,
): ptr AsyncCall =
  result = prepare(i, "read_object", readReq(locator, offset, length))
  submit(ctx, result)

proc readResult(ac: ptr AsyncCall, ms = 30_000): LcnNSStorageFetchReadObjectResponse =
  doAssert ac.settledIn(ms), "a read did not settle"
  doAssert ac.ok, "a read did not answer LOGOS_OK"
  result = LcnNSStorageFetchReadObjectResponse.decode(ac.responseOf).get
  ac.clear()

template codeOf(r: untyped): LcnNSStorageFetchFailureCodeChoiceKind =
  r.arm_Map_failure.failure.code.kind

template detailOf(r: untyped): string =
  r.arm_Map_failure.failure.detail.get("")

template dataOf(r: untyped): seq[byte] =
  r.arm_Map_data.data

proc isData(r: LcnNSStorageFetchReadObjectResponse): bool =
  r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data

proc msSince(t: MonoTime): int64 =
  (getMonoTime() - t).inMilliseconds

proc waitCount(c: var Atomic[int], want: int, ms: int): bool =
  var waited = 0
  while c.load != want and waited < ms:
    sleep(20)
    waited += 20
  c.load == want

let
  root = freshDir("fetch")
  objectsDir = root / "objects"
createDir(objectsDir)

# The objects: A (1 B), B (3 MiB + 17: the last block partial), C (2 MiB, for the
# shared download), and S1-S5, four blocks each with blocks 2 and 3 gone from the
# provider, so a download of one stalls there.
var
  files: seq[string]
  drops: seq[int]
  contents: seq[seq[byte]]
for (name, n, seed, drop) in [
  ("a", 1, 1, -1),
  ("b", 3 * MiB + 17, 2, -1),
  ("c", 2 * MiB, 3, -1),
  ("s1", 4 * BlockBytes, 11, 2),
  ("s2", 4 * BlockBytes, 12, 2),
  ("s3", 4 * BlockBytes, 13, 2),
  ("s4", 4 * BlockBytes, 14, 2),
  ("s5", 4 * BlockBytes, 15, 2),
]:
  let bytes = pattern(n, seed)
  writeFile(objectsDir / name, cast[string](bytes))
  files.add objectsDir / name
  drops.add drop
  contents.add bytes

let provider = startProvider(root / "provider", freePort(), files, drops, junk = true)

proc loc(i: int): seq[byte] =
  locatorOf(Cid.init(provider.cids[i]).get)

let
  locA = loc(0)
  locB = loc(1)
  locC = loc(2)
  junk = locatorOf(Cid.init(provider.junkCid).get)
  stateDir = root / "state"

proc stalled(k: int): seq[byte] =
  ## S1-S5's locators, k from 1.
  loc(2 + k)

const FarOffset = 3'u64 * BlockBytes # in block 3, which no provider holds

var ctx: ptr LogosModuleContext

suite "lcn.storage_fetch against a provider":
  test "the module starts, bootstrapped from the provider, and holds the manifests":
    createDir(stateDir)
    let (code, message) = initModule(
      stateDir,
      fetchConfig(provider.spr, fetchMap(readMs = ColdReadMs, idleMs = ColdIdleMs)),
      ctx,
    )
    checkpoint message
    require code == 0
    require waitReady(ctx, initDuration(seconds = 30))
    # The provider's announcements reach the DHT in their own time: each stat retries
    # until its object is found. A stat starts no download.
    for i in 0 ..< provider.cids.len:
      var size = 0'u64
      for attempt in 0 ..< 10:
        let s = statSync(ctx, loc(i))
        if s.kind == LcnNSStorageFetchStatObjectResponseKind.Map_size:
          size = s.arm_Map_size.size
          break
      check size == uint64(contents[i].len)
    check fetchCounters.started.load == 0
    check fetchCounters.lookupsOpen.load == 0

  test "a first read waits for its download to find the provider":
    let t0 = getMonoTime()
    let a = readSync(ctx, locA, 0, 1)
    echo "  measured: a first read, cold, after ", msSince(t0), " ms"
    check a.isData
    if a.isData:
      check a.dataOf == contents[0]
    check fetchCounters.started.load == 1

  test "a cold object read in order, 1 MiB at a time":
    var at = 0'u64
    while at < uint64(contents[1].len):
      let t0 = getMonoTime()
      let r = readSync(ctx, locB, at, MaxLength)
      echo "  measured: the 3 MiB + 17 object at ", at, " in ", msSince(t0), " ms"
      check r.isData
      if not r.isData:
        echo "  ", r.detailOf
        break
      let upTo = min(at + MiB, uint64(contents[1].len))
      check r.dataOf == contents[1][at ..< upTo]
      at = upTo

  test "the SDK's call checks, over four handles":
    let t0 = getMonoTime()
    var routes: seq[ptr TestRoute]
    for i in 0 .. 3:
      routes.add newRoute(rmDirect, module = ctx, dispatch = smDispatch, free = smFree)
    let target = FetchTarget(
      handles: routes.mapIt(it.routeHandle),
      subscribes: false,
      wait: initDuration(seconds = 10),
    )
    let fixture = FetchFixture(
      objects: @[objectOf(locB, contents[1]), objectOf(locA, contents[0])],
      absent: absentLocator("call checks"),
    )
    let problems = callChecks(target, fixture)
    echo "  measured: the call checks in ", msSince(t0), " ms"
    for p in problems:
      echo "  problem: ", p
    check problems.len == 0
    for r in routes:
      check not r.outstanding
      r.dispose()

  test "locators: not a CID, not a manifest's; a manifest that does not decode":
    let garbage = @[1'u8, 2, 3]
    check statSync(ctx, garbage).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator
    check readSync(ctx, garbage, 0, 1).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator
    check readSync(ctx, blockLocator(), 0, 1).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator
    check statSync(ctx, blockLocator()).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_locator
    # The length is checked first.
    check readSync(ctx, garbage, 0, 0).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Invalid_length
    let st = statSync(ctx, junk)
    check st.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    checkpoint st.detailOf
    let rd = readSync(ctx, junk, 0, 1)
    check rd.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check fetchCounters.lookupsOpen.load == 0

  test "stat_object starts no download":
    let before = fetchCounters.started.load
    let s = statSync(ctx, stalled(2))
    check s.arm_Map_size.size == uint64(4 * BlockBytes)
    check fetchCounters.started.load == before

  test "concurrent reads of one object share one download":
    let before = fetchCounters.started.load
    let calls = [
      readAsync(0, ctx, locC, 0, MaxLength),
      readAsync(1, ctx, locC, MiB, MaxLength),
      readAsync(2, ctx, locC, MiB div 2, 100),
    ]
    let wants = [
      contents[2][0 ..< MiB],
      contents[2][MiB ..< 2 * MiB],
      contents[2][MiB div 2 ..< MiB div 2 + 100],
    ]
    for i, ac in calls:
      let r = readResult(ac)
      check r.isData
      if r.isData:
        check r.dataOf == wants[i]
    check fetchCounters.started.load == before + 1

  # Last in this instance: a download that stalls retries its peer search about every
  # 3 s, and storage allows one search per 3 s for all downloads, so a download that
  # starts while one stalls may wait long for its first search (README, "Serving
  # `lcn.storage_fetch`"; upstream draft #216). The reads above each need one.
  test "a stalled object's held blocks are served, and its download runs on":
    let before = fetchCounters.started.load
    let near = readSync(ctx, stalled(1), 0, 2 * BlockBytes)
    check near.isData
    if near.isData:
      check near.dataOf == contents[3][0 ..< 2 * BlockBytes]
    check fetchCounters.started.load == before + 1
    check fetchCounters.endedIdle.load == 0

  test "with short bounds, over the same state":
    let s0 = fetchCounters.endedStop.load
    smDestroy(ctx)
    ctx = nil
    # The stalled download of S1 ended with the destroy.
    check fetchCounters.endedStop.load >= s0 + 1
    let (code, message) =
      initModule(stateDir, fetchConfig(provider.spr, fetchMap()), ctx)
    checkpoint message
    require code == 0
    require waitReady(ctx, initDuration(seconds = 30))

  test "a read at its bound answers how far the download got; the download goes on":
    let before = fetchCounters.started.load
    let t0 = getMonoTime()
    let r = readSync(ctx, stalled(1), FarOffset, 10)
    let ms = msSince(t0)
    echo "  measured: a read at its bound after ", ms, " ms"
    check r.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check r.detailOf.contains("the read bound passed")
    check ms >= ReadMs - 100 and ms < ReadMs + 3000
    check fetchCounters.started.load == before + 1
    # The download goes on: a retry of the same offset joins it.
    let again = readSync(ctx, stalled(1), FarOffset, 10)
    check again.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check fetchCounters.started.load == before + 1
    check fetchCounters.endedCancelled.load == 0
    check fetchCounters.endedIdle.load == 0

  test "the idle rule: the download ends after download_idle_ms with no read waiting":
    let e0 = fetchCounters.endedIdle.load
    sleep(IdleMs div 2)
    check fetchCounters.endedIdle.load == e0
    check waitCount(fetchCounters.endedIdle, e0 + 1, IdleMs + 2000)
    # Never under a waiting read: the read waits longer than the idle limit.
    let e1 = fetchCounters.endedIdle.load
    let r = readSync(ctx, stalled(2), FarOffset, 10)
    check r.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check fetchCounters.endedIdle.load == e1
    check waitCount(fetchCounters.endedIdle, e1 + 1, IdleMs + 2000)

  test "A1: a cancelled read that was the only one waiting ends the download at once":
    let c0 = fetchCounters.endedCancelled.load
    let alone = readAsync(3, ctx, stalled(3), FarOffset, 10)
    sleep(500)
    cancel(ctx, alone)
    check alone.settledIn(2000)
    alone.clear()
    check waitCount(fetchCounters.endedCancelled, c0 + 1, 1000)
    # With another read waiting, a cancel ends only its own wait.
    let first = readAsync(4, ctx, stalled(4), FarOffset, 10)
    let second = readAsync(5, ctx, stalled(4), FarOffset, 10)
    sleep(500)
    cancel(ctx, first)
    check first.settledIn(2000)
    first.clear()
    sleep(200)
    check fetchCounters.endedCancelled.load == c0 + 1
    let r = readResult(second)
    check r.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check fetchCounters.endedCancelled.load == c0 + 1

  test "A2: a fifth object answers unavailable while four of the module's downloads run":
    sleep(IdleMs + 1000) # the downloads before this one end by the idle rule
    let c0 = fetchCounters.endedCancelled.load
    var waiting: seq[ptr AsyncCall]
    for k in 1 .. 4:
      waiting.add readAsync(5 + k, ctx, stalled(k), FarOffset, 10)
    sleep(500)
    let t0 = getMonoTime()
    let fifth = readSync(ctx, stalled(5), FarOffset, 10)
    check fifth.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check fifth.detailOf == "too many objects downloading"
    check msSince(t0) < 1500
    for ac in waiting:
      cancel(ctx, ac)
    for ac in waiting:
      check ac.settledIn(2000)
      ac.clear()
    check waitCount(fetchCounters.endedCancelled, c0 + 4, 1000)
    # With the four gone, the fifth starts its download and waits for its bound.
    let before = fetchCounters.started.load
    let later = readSync(ctx, stalled(5), FarOffset, 10)
    check later.detailOf.contains("the read bound passed")
    check fetchCounters.started.load == before + 1

  test "the lookup bound: an absent object answers unavailable, its lookup cancelled":
    let t0 = getMonoTime()
    let r = readSync(ctx, absentLocator("lookup bound"), 0, 1)
    let ms = msSince(t0)
    echo "  measured: an absent object after ", ms, " ms"
    check r.codeOf == LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
    check r.detailOf == "the object was not found within the lookup bound"
    check ms >= LookupMs - 100 and ms < LookupMs + 3000
    check waitCount(fetchCounters.lookupsOpen, 0, 500)

  test "starting: a held object is served, one not held answers not-ready":
    smDestroy(ctx)
    ctx = nil
    # A bootstrap node that no longer listens: readiness stays `starting`.
    let gone = startSeeder(root / "gone", freePort())
    let goneSpr = gone.spr
    gone.stop()
    let (code, message) = initModule(stateDir, fetchConfig(goneSpr, fetchMap()), ctx)
    checkpoint message
    require code == 0
    check status(ctx).readinessOf == StorageReadinessKind.Starting
    check statSync(ctx, locA).arm_Map_size.size == 1
    let a = readSync(ctx, locA, 0, 1)
    check a.isData and a.dataOf == contents[0]
    let b = readSync(ctx, locB, 2 * MiB, MaxLength)
    check b.isData and b.dataOf == contents[1][2 * MiB ..< 3 * MiB]
    let tail = readSync(ctx, locB, 3 * MiB - 100, MaxLength)
    check tail.isData and tail.dataOf == contents[1][3 * MiB - 100 ..< 3 * MiB + 17]
    check readSync(ctx, stalled(1), FarOffset, 10).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Not_ready
    check readSync(ctx, absentLocator("starting"), 0, 1).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Not_ready
    check statSync(ctx, absentLocator("starting")).codeOf ==
      LcnNSStorageFetchFailureCodeChoiceKind.Not_ready
    check status(ctx).readinessOf == StorageReadinessKind.Starting
    smDestroy(ctx)
    ctx = nil

  test "blocks that expire under the module come back through a new download":
    # Storage's own expiry: a short block TTL and maintenance interval, and an idle
    # limit long enough that only the expiry takes the blocks.
    let expiryDir = root / "state-expiry"
    createDir(expiryDir)
    let store = cborMap(
      (cbor"block_ttl_ms", cbor(3000'u64)),
      (cbor"maintenance_interval_ms", cbor(500'u64)),
    )
    let (code, message) = initModule(
      expiryDir,
      fetchConfig(provider.spr, fetchMap(readMs = 15_000, idleMs = 60_000), store),
      ctx,
    )
    checkpoint message
    require code == 0
    require waitReady(ctx, initDuration(seconds = 30))
    var first = readSync(ctx, locC, 0, MaxLength)
    for attempt in 0 ..< 10:
      if first.isData:
        break
      first = readSync(ctx, locC, 0, MaxLength)
    check first.isData and first.dataOf == contents[2][0 ..< MiB]
    let whole = readSync(ctx, locC, MiB, MaxLength)
    check whole.isData

    # One read of an expired block.
    sleep(6000)
    var before = fetchCounters.started.load
    let one = readSync(ctx, locC, MiB, MaxLength)
    check one.isData and one.dataOf == contents[2][MiB ..< 2 * MiB]
    check fetchCounters.started.load == before + 1

    # Two reads issued together both get their bytes from one new download.
    sleep(6000)
    before = fetchCounters.started.load
    let x = readAsync(0, ctx, locC, 0, MaxLength)
    let y = readAsync(1, ctx, locC, MiB, MaxLength)
    let rx = readResult(x)
    let ry = readResult(y)
    check rx.isData and rx.dataOf == contents[2][0 ..< MiB]
    check ry.isData and ry.dataOf == contents[2][MiB ..< 2 * MiB]
    check fetchCounters.started.load == before + 1
    smDestroy(ctx)
    ctx = nil

  test "the provider stops":
    if not ctx.isNil:
      smDestroy(ctx)
    provider.stop()
