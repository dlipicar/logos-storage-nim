## storage_module over mix (plan §7.1; S7; G147), in process, through the module's
## exported C symbols: the loopback private download, one test file with its own
## timeout, out of every cycle and leak loop.
##
## Four helper `StorageServer`s, each on a thread of its own (`helpers/seeder`): node 0
## the bootstrap node and DHT mix proxy, node 1 the provider (two one-block objects),
## nodes 2 and 3 relays. The module is node 4, the requester. Every node's keys and
## every pool are made before anything starts (`helpers/mixnet`), at loopback ports
## chosen first. A mix path is 3 hops: the requester takes 2 relays from its pool besides
## the destination, node 0 allowed as one (S7).
##
## - A mix-enabled module with a typed pool (`mix.pool`) starts.
## - The private wait end to end: with `fetch.private`, a cold `read_object` waits for the
##   manifest and its block over mix, within the call's private bound (P1).
## - `download_init` and `download_manifest` with `private`, the object held.
## - A read bound to its transport: with `fetch.private` off, a direct read of an object
##   that an operator's private `storage.fetch` is downloading starts its own direct
##   download; it does not wait on the mix one.
##
## S7 measured about 20 s for a one-block object over loopback mix: each hop adds an
## exponential delay with a 100 ms mean, 3 hops each way per round trip.
##
## Loopback only: every node is `extip:127.0.0.1`, so nothing asks the LAN's router for
## anything (the owner's F1).

when not defined(lcnKitStrictDestroy):
  {.
    error:
      "test_module_mix runs strict only; test_module_mix.nims sets lcnKitStrictDestroy"
  .}

import std/[monotimes, os]
from std/times import initDuration, inMilliseconds

import pkg/unittest2
import pkg/libp2p/cid

import ../src/storage_module
import ../src/module/fetchserve
import ./helpers/[datacalls, kitcalls, locators, mixnet, seeder]

const
  TimeoutS = 420 ## the whole file's: a hang is a failure, not a stuck run
  ObjectBytes = 1000

proc watchdog(seconds: int) {.thread.} =
  sleep(seconds * 1000)
  echo "test_module_mix: no end within ", seconds, " s"
  quit(1)

var dog: Thread[int]
createThread(dog, watchdog, TimeoutS)

proc pattern(n, seed: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 131 + seed * 29) and 0xff)

proc msSince(t: MonoTime): int64 =
  (getMonoTime() - t).inMilliseconds

let root = freshDir("mix")
let stateDir = root / "module"

# Every identity first: four helpers, then the module, whose key storage reads from
# `<state>/key`.
var nodes: seq[MixNode]
for i in 0 .. 3:
  nodes.add mixNode(root / ("n" & $i), freePort())
nodes.add mixNode(stateDir, freePort(), keyFile = true)

let
  one = pattern(ObjectBytes, 61)
  two = pattern(ObjectBytes, 62)
createDir(root / "objects")
writeFile(root / "objects" / "one", cast[string](one))
writeFile(root / "objects" / "two", cast[string](two))

proc moduleConfig(private: bool): CborValue =
  cborMap(
    (
      cbor"network",
      cborMap(
        (cbor"listen_ip", cbor"127.0.0.1"),
        (cbor"listen_port", cbor(uint64(nodes[4].port))),
        (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
        (cbor"bootstrap", cborArray(cbor(nodes[0].spr))),
      ),
    ),
    (cbor"log", cborMap((cbor"level", cbor"warn"))),
    (
      cbor"mix",
      cborMap(
        (cbor"enabled", cbor(true)),
        (cbor"pool", typedPool(nodes[0 .. 3])),
        (cbor"dht_proxies", cborArray(cbor(nodes[0].spr))),
      ),
    ),
    (cbor"fetch", cborMap((cbor"private", cbor(private)))),
  )

var
  ctx: ptr LogosModuleContext
  helpers: seq[HelperPeer]
  oneCid, twoCid: string

let app = moduleCaller("mix-app")

template run(bare: string, req: typed, T: typedesc): untyped =
  callAs(ctx, app, bare, request(req), T, ms = 200_000)

template isFailure(r: untyped): bool =
  r.kind == typeof(r.kind).Map_failure

template detailOf(r: untyped): string =
  r.arm_Map_failure.failure.detail.get("")

template requireArm(r: untyped, arm: untyped) =
  ## `require r.kind == arm`, the failure printed first: a failed `require` quits the
  ## binary at once, its checkpoints unprinted.
  let v = r
  if v.kind != arm and v.isFailure:
    echo "  ", astToStr(r), " failed: ", v.detailOf
  require v.kind == arm

proc readSync(cid: string): LcnNSStorageFetchReadObjectResponse =
  callOk[LcnNSStorageFetchReadObjectResponse](
    ctx,
    "read_object",
    request(
      LcnNSStorageFetchReadObjectRequest(
        `object`: locatorOf(Cid.init(cid).get), offset: 0, length: ObjectBytes
      )
    ),
  )

suite "a loopback mix network":
  test "the helpers start: the bootstrap node and proxy, the provider, two relays":
    for i in 0 .. 3:
      let t0 = getMonoTime()
      let proxy = if i == 0: 1 else: 0
      let objects =
        if i == 1:
          @[root / "objects" / "one", root / "objects" / "two"]
        else:
          @[]
      let drops =
        if i == 1:
          @[-1, -1]
        else:
          @[]
      helpers.add startPeer(
        nodes[i].dir, helperArgs(nodes, i, proxy), nodes[i].keyBytes, objects, drops
      )
      echo "  measured: helper ", i, " started in ", msSince(t0), " ms"
    oneCid = helpers[1].cids[0]
    twoCid = helpers[1].cids[1]

  test "a mix-enabled module with a typed pool starts":
    createDir(stateDir / "unused")
      # the state directory exists already: it holds the keys
    let (code, message) = initModule(stateDir, moduleConfig(private = true), ctx)
    if code != 0:
      echo "  init: ", message
    require code == 0
    require waitReady(ctx, initDuration(seconds = 30))

  test "the private wait end to end: a cold read over mix":
    let s0 = fetchCounters.started.load
    let t0 = getMonoTime()
    let r = readSync(oneCid)
    echo "  measured: a cold private read of one block after ", msSince(t0), " ms"
    check r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data
    if r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data:
      check r.arm_Map_data.data == one
    else:
      echo "  ", r.arm_Map_failure.failure.detail.get("")
    check fetchCounters.started.load == s0 + 1

  test "download_init and download_manifest with private, the object held":
    let m = run(
      "download_manifest",
      StorageDownloadManifestRequest(cid: oneCid, private: Opt.some(true)),
      StorageDownloadManifestResponse,
    )
    check m.kind ==
      StorageDownloadManifestResponseKind.Map_block_size_dataset_size_tree_cid
    if m.isFailure:
      echo "  download_manifest failed: ", m.detailOf
    let d = run(
      "download_init",
      StorageDownloadInitRequest(cid: oneCid, private: Opt.some(true)),
      StorageDownloadInitResponse,
    )
    requireArm(d, StorageDownloadInitResponseKind.Map_session_size)
    let c = run(
      "download_chunk",
      StorageDownloadChunkRequest(session: d.arm_Map_session_size.session),
      StorageDownloadChunkResponse,
    )
    requireArm(c, StorageDownloadChunkResponseKind.Map_data_eof)
    check c.arm_Map_data_eof.data == one
    check c.arm_Map_data_eof.eof

  test "a read bound to its transport does not wait on another transport's download":
    smDestroy(ctx)
    ctx = nil
    let (code, message) = initModule(stateDir, moduleConfig(private = false), ctx)
    if code != 0:
      echo "  init: ", message
    require code == 0
    require waitReady(ctx, initDuration(seconds = 30))
    # An operator's private fetch: the manifest over mix, then a mix download.
    let t0 = getMonoTime()
    let f = run(
      "fetch",
      StorageFetchRequest(cid: twoCid, private: Opt.some(true)),
      StorageFetchResponse,
    )
    echo "  measured: storage.fetch over mix answered after ", msSince(t0), " ms"
    requireArm(f, StorageFetchResponseKind.Map_download_id)
    let id = f.arm_Map_download_id.download_id
    # A direct read of the same object starts a direct download of its own.
    let s0 = fetchCounters.started.load
    let a0 = fetchCounters.adopted.load
    let read = prepare(
      1,
      app,
      "read_object",
      request(
        LcnNSStorageFetchReadObjectRequest(
          `object`: locatorOf(Cid.init(twoCid).get), offset: 0, length: ObjectBytes
        )
      ),
    )
    submit(ctx, read)
    sleep(1000)
    check fetchCounters.started.load == s0 + 1
    check fetchCounters.adopted.load == a0
    # The mix download completes; the read answers either way (its block may land
    # through the mix download).
    var done = false
    let t1 = getMonoTime()
    while msSince(t1) < 120_000 and not done:
      let st = run(
        "fetch_status",
        StorageFetchStatusRequest(cid: twoCid, download_id: id),
        StorageFetchStatusResponse,
      )
      if st.kind == StorageFetchStatusResponseKind.Map_blocks_done_blocks_total_done:
        done = st.arm_Map_blocks_done_blocks_total_done.done
      else:
        echo "  fetch_status: ", st.detailOf
        break
      sleep(500)
    echo "  measured: the mix download of one block done after ", msSince(t0), " ms"
    check done
    let r = answerOf(read, LcnNSStorageFetchReadObjectResponse, 200_000)
    echo "  the direct read answered ",
      (
        if r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data: "with the data"
        else: r.arm_Map_failure.failure.detail.get("")
      )

  test "the module, then the helpers, stop":
    let t0 = getMonoTime()
    if not ctx.isNil:
      smDestroy(ctx)
      ctx = nil
    echo "  measured: the module's destroy ", msSince(t0), " ms"
    for i in countdown(helpers.high, 0):
      helpers[i].stop()
