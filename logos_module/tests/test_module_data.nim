## storage_module's data methods (plan §3.6, §3.7, §3.8, §7.1; G429, G99), in process,
## through the module's exported C symbols. Calls go through `_MODULE_async_api` with a
## caller of the test's choosing (`helpers/datacalls`), so sessions can be shown to
## belong to their caller and progress events to reach their own call alone.
##
## - The path rules of `module/paths`, pure: roots, links, the form, the exclusive
##   create.
## - A node alone (no bootstrap node), with an import and an export root: upload
##   sessions and their bounds and idle rule, `upload_file` and `download_to_file` with
##   G99's paths, download sessions (a single block too), `exists`, the advertise
##   state, `manifests` paging, `download_manifest`, `remove`, `fetch` of a held
##   object, `connect`, and `storage.stop` ending an idle session.
## - Against a provider seeder on its own thread: downloads over the network, a session
##   at its read bound and its one-call-at-a-time rule, `storage.stop`'s drain (one
##   budget too short, one long enough), `_MODULE_destroy` with transfers in flight,
##   and N-4.3's deferred cases: a claimed download, `storage.remove` mid-download,
##   `fetch-running` under an operator's fetch, and fetched manifests not advertised.
##
## Mix (a typed pool, the loopback private download) is test_module_mix's.
##
## Loopback only: every node is `extip:127.0.0.1`, so nothing asks the LAN's router for
## anything (the owner's F1).

when not defined(lcnKitStrictDestroy):
  {.
    error:
      "test_module_data runs strict only; test_module_data.nims sets lcnKitStrictDestroy"
  .}

import std/[algorithm, monotimes, os, sequtils]
from std/times import initDuration, inMilliseconds

import pkg/unittest2
import pkg/libp2p/cid
import pkg/libp2p/crypto/crypto
import pkg/libp2p/peerid
import pkg/results

import ../src/storage_module # the module's C symbols
import ../src/module/fetchserve
import ../src/module/paths
import ./helpers/[datacalls, kitcalls, locators, seeder]

const
  IdleMs {.intdefine: "storageModuleSessionIdleMs".} = 600_000
  SweepMs = min(30_000, max(IdleMs div 4, 100))
  BlockBytes = 65536
  MiB = 1_048_576
  LookupMs = 2000 ## alone: an absent object's lookup bound
  NetLookupMs = 6000 ## against the provider
  ReadMs = 3000
  FetchIdleMs = 2000

static:
  doAssert IdleMs <= 10_000, "test_module_data.nims sets a short session idle limit"

# Shared pieces -----------------------------------------------------------------------

proc pattern(n, seed: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 131 + (i div BlockBytes) * 17 + seed * 29) and 0xff)

proc msSince(t: MonoTime): int64 =
  (getMonoTime() - t).inMilliseconds

let
  root = freshDir("data")
  inRoot = root / "in"
  outRoot = root / "out"
  outside = root / "outside"
for d in [inRoot, outRoot, outside]:
  createDir(d)

proc dataConfig(
    spr = "", lookupMs = LookupMs, readMs = ReadMs, idleMs = FetchIdleMs, roots = true
): CborValue =
  var network = @[
    (cbor"listen_ip", cbor"127.0.0.1"),
    (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
  ]
  if spr.len > 0:
    network.add((cbor"bootstrap", cborArray(cbor(spr))))
  var entries = @[
    (cbor"network", cborMap(network)),
    (cbor"log", cborMap((cbor"level", cbor"warn"))),
    (
      cbor"fetch",
      cborMap(
        (cbor"lookup_timeout_ms", cbor(uint64(lookupMs))),
        (cbor"read_timeout_ms", cbor(uint64(readMs))),
        (cbor"download_idle_ms", cbor(uint64(idleMs))),
      ),
    ),
  ]
  if roots:
    entries.add(
      (
        cbor"files",
        cborMap(
          (cbor"import_roots", cborArray(cbor(inRoot))),
          (cbor"export_roots", cborArray(cbor(outRoot))),
        ),
      )
    )
  cborMap(entries)

var ctx: ptr LogosModuleContext

let
  app1 = moduleCaller("app-1")
  app2 = moduleCaller("app-2")
  app1Elsewhere = moduleCaller("app-1", runtime = "runtime-b")
  service = serviceCaller()

template run(who: Who, bare: string, req: typed, T: typedesc): untyped =
  callAs(ctx, who, bare, request(req), T)

template isFailure(r: untyped): bool =
  r.kind == typeof(r.kind).Map_failure

template codeOf(r: untyped): StorageFailureCodeKind =
  r.arm_Map_failure.failure.code.kind

template detailOf(r: untyped): string =
  r.arm_Map_failure.failure.detail.get("")

template refused(r: untyped, code: StorageFailureCodeKind): bool =
  ## `r` once: a call written in its place runs once, and `answerOf` releases the
  ## response it decodes.
  block:
    let v = r
    v.isFailure and v.codeOf == code

template requireArm(r: untyped, arm: untyped) =
  ## `require r.kind == arm`, the failure printed first: a failed `require` quits the
  ## binary at once, its checkpoints unprinted.
  let v = r
  if v.kind != arm and v.isFailure:
    echo "  ", astToStr(r), " failed: ", v.codeOf, ": ", v.detailOf
  require v.kind == arm

proc last(): ptr DataCall =
  ## The slot `callAs` uses: the last call's events stay there until the next.
  addr dcalls[Slots - 1]

# Calls

proc uploadInit(
    who: Who,
    chunkSize = Opt.none(uint32),
    filename = Opt.none(string),
    mimetype = Opt.none(string),
    advertise = Opt.none(bool),
): StorageUploadInitResponse =
  run(
    who,
    "upload_init",
    StorageUploadInitRequest(
      chunk_size: chunkSize,
      filename: filename,
      mimetype: mimetype,
      advertise: advertise,
    ),
    StorageUploadInitResponse,
  )

proc sessionOf(r: StorageUploadInitResponse): string =
  doAssert r.kind == StorageUploadInitResponseKind.Map_session,
    "upload_init refused: " & (if r.isFailure: r.detailOf else: "")
  r.arm_Map_session.session

proc chunk(who: Who, id: string, data: seq[byte]): StorageUploadChunkResponse =
  run(
    who,
    "upload_chunk",
    StorageUploadChunkRequest(session: id, data: data),
    StorageUploadChunkResponse,
  )

proc finalize(who: Who, id: string): StorageUploadFinalizeResponse =
  run(
    who,
    "upload_finalize",
    StorageUploadFinalizeRequest(session: id),
    StorageUploadFinalizeResponse,
  )

proc cancelUpload(who: Who, id: string): StorageUploadCancelResponse =
  run(
    who,
    "upload_cancel",
    StorageUploadCancelRequest(session: id),
    StorageUploadCancelResponse,
  )

proc upload(
    data: seq[byte],
    piece = 100_000,
    chunkSize = Opt.none(uint32),
    filename = Opt.none(string),
    mimetype = Opt.none(string),
    advertise = Opt.none(bool),
    who = app1,
): string =
  ## An object uploaded through a session; its manifest CID as text.
  let id = uploadInit(who, chunkSize, filename, mimetype, advertise).sessionOf
  var at = 0
  while at < data.len:
    let upTo = min(at + piece, data.len)
    let c = chunk(who, id, data[at ..< upTo])
    doAssert c.kind == StorageUploadChunkResponseKind.Map_bytes
    doAssert c.arm_Map_bytes.bytes == uint64(upTo)
    at = upTo
  let f = finalize(who, id)
  doAssert f.kind == StorageUploadFinalizeResponseKind.Map_cid_locator,
    "upload_finalize refused: " & (if f.isFailure: f.detailOf else: "")
  f.arm_Map_cid_locator.cid

proc uploadFile(
    path: string, chunkSize = Opt.none(uint32), advertise = Opt.none(bool)
): StorageUploadFileResponse =
  run(
    app1,
    "upload_file",
    StorageUploadFileRequest(path: path, chunk_size: chunkSize, advertise: advertise),
    StorageUploadFileResponse,
  )

proc toFileReq(
    cid, path: string, local = Opt.some(true), private = Opt.none(bool)
): seq[byte] =
  request(
    StorageDownloadToFileRequest(cid: cid, path: path, local: local, private: private)
  )

proc toFile(
    cid, path: string, local = Opt.some(true), private = Opt.none(bool)
): StorageDownloadToFileResponse =
  callAs(
    ctx,
    app1,
    "download_to_file",
    toFileReq(cid, path, local, private),
    StorageDownloadToFileResponse,
  )

proc dlInit(
    who: Who, cid: string, local = Opt.some(true), private = Opt.none(bool)
): StorageDownloadInitResponse =
  run(
    who,
    "download_init",
    StorageDownloadInitRequest(cid: cid, local: local, private: private),
    StorageDownloadInitResponse,
  )

proc dlSession(r: StorageDownloadInitResponse): string =
  doAssert r.kind == StorageDownloadInitResponseKind.Map_session_size,
    "download_init refused: " & (if r.isFailure: r.detailOf else: "")
  r.arm_Map_session_size.session

proc dlChunkReq(id: string, max = Opt.none(uint32)): seq[byte] =
  request(StorageDownloadChunkRequest(session: id, max: max))

proc dlChunk(
    who: Who, id: string, max = Opt.none(uint32)
): StorageDownloadChunkResponse =
  callAs(ctx, who, "download_chunk", dlChunkReq(id, max), StorageDownloadChunkResponse)

proc dlCancel(who: Who, id: string): StorageDownloadCancelResponse =
  run(
    who,
    "download_cancel",
    StorageDownloadCancelRequest(session: id),
    StorageDownloadCancelResponse,
  )

proc pullAll(who: Who, id: string, max = Opt.none(uint32)): seq[byte] =
  ## The session's bytes to `eof`; each chunk at most `max`.
  let bound = int(max.get(uint32(MiB)))
  for _ in 0 ..< 10_000:
    let c = dlChunk(who, id, max)
    doAssert c.kind == StorageDownloadChunkResponseKind.Map_data_eof,
      "download_chunk refused: " & (if c.isFailure: c.detailOf else: "")
    doAssert c.arm_Map_data_eof.data.len <= bound
    result.add c.arm_Map_data_eof.data
    if c.arm_Map_data_eof.eof:
      return
  doAssert false, "no eof"

proc pullPrefix(who: Who, id: string, n: int): seq[byte] =
  ## The session's first `n` bytes, however its reads split them. A read that meets its
  ## bound answers `timed-out` and goes on (the contract), and the next call takes it up:
  ## a stalled object's first blocks come after a peer search, and storage makes one
  ## every 3 s for all downloads (README).
  for _ in 0 ..< 40:
    if result.len >= n:
      break
    let c = dlChunk(who, id, Opt.some(uint32(n - result.len)))
    if c.refused(StorageFailureCodeKind.Timed_out):
      continue
    doAssert c.kind == StorageDownloadChunkResponseKind.Map_data_eof,
      "download_chunk refused: " & (if c.isFailure: c.detailOf else: "")
    doAssert not c.arm_Map_data_eof.eof, "eof before the stall"
    result.add c.arm_Map_data_eof.data
  doAssert result.len == n, "the first bytes never arrived"

proc existsOf(cid: string): StorageExistsResponse =
  run(app1, "exists", StorageExistsRequest(cid: cid), StorageExistsResponse)

proc held(cid: string): bool =
  let r = existsOf(cid)
  doAssert r.kind == StorageExistsResponseKind.Map_exists
  r.arm_Map_exists.exists

proc advertiseOf(cid: string): StorageGetAdvertiseResponse =
  run(
    app1,
    "get_advertise",
    StorageGetAdvertiseRequest(cid: cid),
    StorageGetAdvertiseResponse,
  )

proc advertised(cid: string): bool =
  let r = advertiseOf(cid)
  doAssert r.kind == StorageGetAdvertiseResponseKind.Map_advertise
  r.arm_Map_advertise.advertise

proc setAdvertise(cid: string, on: bool): StorageSetAdvertiseResponse =
  run(
    app1,
    "set_advertise",
    StorageSetAdvertiseRequest(cid: cid, advertise: on),
    StorageSetAdvertiseResponse,
  )

proc manifestsPage(
    after = Opt.none(string), limit = Opt.none(uint16)
): StorageManifestsResponse =
  run(
    app1,
    "manifests",
    StorageManifestsRequest(after: after, limit: limit),
    StorageManifestsResponse,
  )

proc allManifests(limit: uint16): seq[StorageManifestEntry] =
  var after = Opt.none(string)
  for _ in 0 ..< 1000:
    let p = manifestsPage(after, Opt.some(limit))
    doAssert p.kind == StorageManifestsResponseKind.Map_manifests
    let page = p.arm_Map_manifests
    doAssert page.manifests.len <= int(limit)
    result.add page.manifests
    if page.next.isNone:
      return
    after = page.next
  doAssert false, "manifests never ended"

proc manifestOf(cid: string): StorageDownloadManifestResponse =
  run(
    app1,
    "download_manifest",
    StorageDownloadManifestRequest(cid: cid),
    StorageDownloadManifestResponse,
  )

proc removeOf(cid: string): StorageRemoveResponse =
  run(app1, "remove", StorageRemoveRequest(cid: cid), StorageRemoveResponse)

proc removedKind(
    r: StorageRemoveResponse
): StorageRemoveResponseARMapRemovedRemovedChoiceKind =
  doAssert r.kind == StorageRemoveResponseKind.Map_removed,
    "remove refused: " & (if r.isFailure: r.detailOf else: "")
  r.arm_Map_removed.removed.kind

proc fetchOf(cid: string, private = Opt.none(bool)): StorageFetchResponse =
  run(
    app1, "fetch", StorageFetchRequest(cid: cid, private: private), StorageFetchResponse
  )

proc fetchId(r: StorageFetchResponse): uint64 =
  doAssert r.kind == StorageFetchResponseKind.Map_download_id,
    "fetch refused: " & (if r.isFailure: r.detailOf else: "")
  r.arm_Map_download_id.download_id

proc fetchStatusOf(cid: string, id: uint64): StorageFetchStatusResponse =
  run(
    app1,
    "fetch_status",
    StorageFetchStatusRequest(cid: cid, download_id: id),
    StorageFetchStatusResponse,
  )

proc fetchCancelOf(cid: string, id: uint64): StorageFetchCancelResponse =
  run(
    app1,
    "fetch_cancel",
    StorageFetchCancelRequest(cid: cid, download_id: id),
    StorageFetchCancelResponse,
  )

proc waitFetched(cid: string, id: uint64, ms = 20_000): bool =
  let t0 = getMonoTime()
  while msSince(t0) < ms:
    let s = fetchStatusOf(cid, id)
    if s.kind == StorageFetchStatusResponseKind.Map_blocks_done_blocks_total_done and
        s.arm_Map_blocks_done_blocks_total_done.done:
      return true
    sleep(100)
  false

proc connectTo(peer: string, addrs = Opt.none(seq[string])): StorageConnectResponse =
  run(
    app1,
    "connect",
    StorageConnectRequest(peer_id: peer, addrs: addrs),
    StorageConnectResponse,
  )

proc stopReq(drainMs = Opt.none(uint32)): seq[byte] =
  request(StorageStopRequest(drain_ms: drainMs))

proc startNode() =
  let r =
    callAs(ctx, service, "start", request(StorageStartRequest()), StorageStartResponse)
  doAssert not r.isFailure,
    "storage.start refused: " & (if r.isFailure: r.detailOf else: "")
  doAssert waitReady(ctx, initDuration(seconds = 30))

proc locatorText(cid: string): seq[byte] =
  locatorOf(Cid.init(cid).get)

proc readObject(
    locator: seq[byte], offset: uint64, length: uint32
): LcnNSStorageFetchReadObjectResponse =
  callOk[LcnNSStorageFetchReadObjectResponse](
    ctx,
    "read_object",
    request(
      LcnNSStorageFetchReadObjectRequest(
        `object`: locator, offset: offset, length: length
      )
    ),
  )

proc readAll(cid: string, size: int): seq[byte] =
  let locator = locatorText(cid)
  var at = 0
  while at < size:
    let r = readObject(locator, uint64(at), uint32(min(MiB, size - at)))
    doAssert r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data,
      "read_object refused"
    result.add r.arm_Map_data.data
    at += r.arm_Map_data.data.len

proc peerIdOf(key: seq[byte]): string =
  $PeerId.init(PrivateKey.init(key).get).get

# The path rules, pure ----------------------------------------------------------------

suite "module/paths":
  let p = root / "paths"
  let realRoot = p / "real"
  let linkRoot = p / "link"
  let away = p / "away"
  createDir(realRoot)
  createDir(away)
  createSymlink(realRoot, linkRoot)
  writeFile(realRoot / "f", "f")
  writeFile(away / "g", "g")
  createSymlink(away / "g", realRoot / "out-link")
  createDir(p / "real2")
  writeFile(p / "real2" / "h", "h")

  test "no root: path-not-permitted, whatever the path":
    let r = checkImport(realRoot / "f", [])
    check r.isErr and r.error.code == PathCode.notPermitted
    check r.error.detail == "no root is configured for this method"
    check checkExport(realRoot / "new", []).error.code == PathCode.notPermitted

  test "the form: absolute, no `..`, no NUL":
    check checkImport("f", [realRoot]).error.code == PathCode.invalidPath
    # As text: `/` would normalize the `..` away.
    check checkImport(realRoot & "/../real/f", [realRoot]).error.code ==
      PathCode.invalidPath
    check checkImport(realRoot & "/f\0x", [realRoot]).error.code == PathCode.invalidPath
    check checkExport("new", [realRoot]).error.code == PathCode.invalidPath

  test "roots compare resolved: a linked root works, a sibling prefix does not":
    check checkImport(realRoot / "f", [linkRoot]).isOk
    check checkImport(linkRoot / "f", [realRoot]).isOk
    # `real2` starts with `real`, but is not inside it.
    check checkImport(p / "real2" / "h", [realRoot]).error.code == PathCode.notPermitted

  test "a link out of the root is outside it; a missing file tells nothing outside":
    check checkImport(realRoot / "out-link", [realRoot]).error.code ==
      PathCode.notPermitted
    check checkImport(realRoot / "missing", [realRoot]).error.code ==
      PathCode.unavailable
    check checkImport(away / "missing", [realRoot]).error.code == PathCode.notPermitted
    check checkImport(realRoot, [realRoot]).error.code == PathCode.unavailable

  test "an export target: new, in an existing directory inside a root":
    check checkExport(realRoot / "new", [realRoot]).get ==
      expandFilename(realRoot) / "new"
    check checkExport(realRoot / "f", [realRoot]).error.code == PathCode.unavailable
    check checkExport(realRoot / "out-link", [realRoot]).error.code ==
      PathCode.unavailable
    check checkExport(realRoot / "nodir" / "new", [realRoot]).error.code ==
      PathCode.unavailable
    check checkExport(away / "new", [realRoot]).error.code == PathCode.notPermitted

  test "the exclusive create never writes through what is there":
    let t = realRoot / "created"
    let f = createExclusive(t)
    check f.isOk
    if f.isOk:
      f.get.write("x")
      f.get.close()
    check readFile(t) == "x"
    check createExclusive(t).error.code == PathCode.unavailable
    check createExclusive(realRoot / "out-link").error.code == PathCode.unavailable
    check readFile(away / "g") == "g"
    when defined(posix):
      check getFilePermissions(t) == {fpUserRead, fpUserWrite}

# A node alone ------------------------------------------------------------------------

let
  small = pattern(300_000, 1)
  fileBytes = pattern(3 * MiB + 5, 2)
  oneBlock = pattern(4096, 3)
writeFile(inRoot / "f.bin", cast[string](fileBytes))
writeFile(outside / "o.bin", "outside")
createSymlink(outside / "o.bin", inRoot / "link")
createDir(inRoot / "sub")
createSymlink(outside / "nothing", outRoot / "dangle")

var
  smallCid, fileCid, blockOnlyCid: string
  uploaded: seq[string] ## every manifest the alone node holds

suite "the data methods, alone":
  test "the module starts, with an import and an export root":
    let stateDir = root / "state-alone"
    createDir(stateDir)
    let (code, message) = initModule(stateDir, dataConfig(), ctx)
    checkpoint message
    require code == 0
    require waitReady(ctx)

  test "an upload session: chunks, finalize, and the object reads back":
    let id = uploadInit(
      app1, filename = Opt.some("a.bin"), mimetype = Opt.some("application/x-test")
    ).sessionOf
    check id.len == 32
    var at = 0
    while at < small.len:
      let upTo = min(at + 100_000, small.len)
      let c = chunk(app1, id, small[at ..< upTo])
      check c.kind == StorageUploadChunkResponseKind.Map_bytes
      if c.kind == StorageUploadChunkResponseKind.Map_bytes:
        check c.arm_Map_bytes.bytes == uint64(upTo) # what the session took so far
      check last().uploadEvents.load == 0 # chunks send none
      at = upTo
    clearPublished()
    let f = finalize(app1, id)
    require f.kind == StorageUploadFinalizeResponseKind.Map_cid_locator
    smallCid = f.arm_Map_cid_locator.cid
    uploaded.add smallCid
    check f.arm_Map_cid_locator.locator == locatorText(smallCid)
    # Its progress, to this call alone: no module-wide event.
    check last().uploadEvents.load >= 1
    check last().lastTotal.load == int64(small.len)
    check last().lastBytes.load <= uint64(small.len)
    check otherPublished() == 0
    # The session ended with the upload.
    check chunk(app1, id, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)

    check readAll(smallCid, small.len) == small
    check held(smallCid)
    let m = manifestOf(smallCid)
    require m.kind ==
      StorageDownloadManifestResponseKind.Map_block_size_dataset_size_tree_cid
    let info = m.arm_Map_block_size_dataset_size_tree_cid
    check info.dataset_size == uint64(small.len)
    check info.block_size == uint32(BlockBytes)
    check info.filename == Opt.some("a.bin")
    check info.mimetype == Opt.some("application/x-test")

  test "a session is its caller's: another caller's call answers session-unknown":
    let id = uploadInit(app1).sessionOf
    check chunk(app2, id, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)
    check chunk(app1Elsewhere, id, @[1'u8]).refused(
      StorageFailureCodeKind.Session_unknown
    )
    check cancelUpload(app2, id).refused(StorageFailureCodeKind.Session_unknown)
    check dlChunk(app1, id).refused(StorageFailureCodeKind.Session_unknown)
      # not a download
    # A system service, and `_MODULE_dispatch` (no caller): no sessions.
    let s = uploadInit(service)
    check s.refused(StorageFailureCodeKind.Invalid_argument)
    check s.detailOf == "sessions need a module caller"
    check chunk(service, id, @[1'u8]).refused(StorageFailureCodeKind.Invalid_argument)
    let viaDispatch = callOk[StorageUploadInitResponse](
      ctx, "upload_init", request(StorageUploadInitRequest())
    )
    check viaDispatch.refused(StorageFailureCodeKind.Invalid_argument)
    # The owner's call works, and the cancel ends the session.
    check chunk(app1, id, @[1'u8, 2]).kind == StorageUploadChunkResponseKind.Map_bytes
    check cancelUpload(app1, id).kind == StorageUploadCancelResponseKind.Map
    check chunk(app1, id, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)
    check cancelUpload(app1, id).refused(StorageFailureCodeKind.Session_unknown)

  test "chunk_size: a power of two from 4096 to 524288":
    for bad in [0'u32, 1000, 2048, 4097, 1_048_576, 6000]:
      let r = uploadInit(app1, chunkSize = Opt.some(bad))
      check r.refused(StorageFailureCodeKind.Invalid_argument)
      check r.detailOf == "chunk_size is a power of two from 4096 to 524288"
    check uploadFile(inRoot / "f.bin", chunkSize = Opt.some(3000'u32)).refused(
      StorageFailureCodeKind.Invalid_argument
    )
    # 4096: one block of exactly 4096 bytes, so its CID is the CID of those bytes.
    let cid = upload(oneBlock, chunkSize = Opt.some(4096'u32))
    uploaded.add cid
    let m = manifestOf(cid)
    require m.kind ==
      StorageDownloadManifestResponseKind.Map_block_size_dataset_size_tree_cid
    check m.arm_Map_block_size_dataset_size_tree_cid.block_size == 4096
    blockOnlyCid = $blockCid(oneBlock)
    check held(blockOnlyCid)

  test "the session bounds: 16 per caller, 256 in all":
    var opened: seq[(Who, string)]
    let first = moduleCaller("bound-0")
    for i in 0 ..< 16:
      opened.add (first, uploadInit(first).sessionOf)
    let over = uploadInit(first)
    check over.refused(StorageFailureCodeKind.Session_limit)
    check over.detailOf == "this caller has 16 sessions open"
    # Another caller still opens, up to 256 in all.
    for c in 1 ..< 16:
      let who = moduleCaller("bound-" & $c)
      for i in 0 ..< 16:
        opened.add (who, uploadInit(who).sessionOf)
    check opened.len == 256
    let full = uploadInit(moduleCaller("bound-16"))
    check full.refused(StorageFailureCodeKind.Session_limit)
    check full.detailOf == "256 sessions are open"
    check dlInit(moduleCaller("bound-16"), smallCid).refused(
      StorageFailureCodeKind.Session_limit
    )
    # One ends: its caller opens again.
    check cancelUpload(first, opened[0][1]).kind == StorageUploadCancelResponseKind.Map
    opened[0] = (first, uploadInit(first).sessionOf)
    for (who, id) in opened:
      check cancelUpload(who, id).kind == StorageUploadCancelResponseKind.Map

  test "the idle rule: a session unused for its idle limit ends":
    let used = uploadInit(app1).sessionOf
    let unused = uploadInit(app1).sessionOf
    let t0 = getMonoTime()
    var taken = 0
    while msSince(t0) < 2 * IdleMs:
      let c = chunk(app1, used, @[7'u8])
      check c.kind == StorageUploadChunkResponseKind.Map_bytes
      inc taken
      sleep(IdleMs div 3)
    check taken >= 5
    check chunk(app1, unused, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)
    sleep(IdleMs + SweepMs + 500)
    check chunk(app1, used, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)

  test "upload_file: G99's paths, and the progress of its own call":
    for (path, code) in [
      ("f.bin", StorageFailureCodeKind.Invalid_path),
      (inRoot & "/../in/f.bin", StorageFailureCodeKind.Invalid_path),
      (outside / "o.bin", StorageFailureCodeKind.Path_not_permitted),
      (inRoot / "link", StorageFailureCodeKind.Path_not_permitted),
      (inRoot / "missing", StorageFailureCodeKind.Path_unavailable),
      (outside / "missing", StorageFailureCodeKind.Path_not_permitted),
      (inRoot / "sub", StorageFailureCodeKind.Path_unavailable),
      (outRoot / "x", StorageFailureCodeKind.Path_not_permitted), # no import root
    ]:
      checkpoint path
      check uploadFile(path).refused(code)
    clearPublished()
    let r = uploadFile(inRoot / "f.bin")
    require r.kind == StorageUploadFileResponseKind.Map_cid_locator
    fileCid = r.arm_Map_cid_locator.cid
    uploaded.add fileCid
    let events = last().uploadEvents.load
    echo "  measured: upload_file of 3 MiB + 5 sent ", events, " progress events"
    check events >= 1 and events <= 101
    check last().lastTotal.load == int64(fileBytes.len)
    check last().lastBytes.load <= uint64(fileBytes.len)
    check otherPublished() == 0
    let m = manifestOf(fileCid)
    require m.kind ==
      StorageDownloadManifestResponseKind.Map_block_size_dataset_size_tree_cid
    check m.arm_Map_block_size_dataset_size_tree_cid.filename == Opt.some("f.bin")
    check m.arm_Map_block_size_dataset_size_tree_cid.dataset_size ==
      uint64(fileBytes.len)
    check readAll(fileCid, fileBytes.len) == fileBytes

  test "download_to_file: a new file inside an export root, never overwriting":
    let target = outRoot / "f-copy.bin"
    clearPublished()
    let r = toFile(fileCid, target)
    require r.kind == StorageDownloadToFileResponseKind.Map_bytes
    check r.arm_Map_bytes.bytes == uint64(fileBytes.len)
    check readFile(target) == cast[string](fileBytes)
    check last().downloadEvents.load >= 1
    check last().lastTotal.load == int64(fileBytes.len)
    check otherPublished() == 0
    let again = toFile(fileCid, target)
    check again.refused(StorageFailureCodeKind.Path_unavailable)
    check again.detailOf == "the target exists: a download never overwrites"
    check toFile(fileCid, outRoot / "dangle").refused(
      StorageFailureCodeKind.Path_unavailable
    )
    check toFile(fileCid, outRoot / "nodir" / "x").refused(
      StorageFailureCodeKind.Path_unavailable
    )
    check toFile(fileCid, outside / "x").refused(
      StorageFailureCodeKind.Path_not_permitted
    )
    check toFile(fileCid, inRoot / "x").refused(
      StorageFailureCodeKind.Path_not_permitted
    )
    check toFile(fileCid, "x").refused(StorageFailureCodeKind.Invalid_path)
    # A failed download leaves no file.
    let absent = $absentManifestCid("to file")
    check toFile(absent, outRoot / "absent.bin").refused(
      StorageFailureCodeKind.Not_found
    )
    check not fileExists(outRoot / "absent.bin")
    check toFile(fileCid, outRoot / "p.bin", private = Opt.some(true)).refused(
      StorageFailureCodeKind.Mix_not_configured
    )
    check toFile("not a cid", outRoot / "q.bin").refused(
      StorageFailureCodeKind.Invalid_cid
    )
    # One block, written whole.
    check toFile(blockOnlyCid, outRoot / "block.bin").kind ==
      StorageDownloadToFileResponseKind.Map_bytes
    check readFile(outRoot / "block.bin") == cast[string](oneBlock)

  test "download sessions: chunks to eof, `max` respected, then the session ends":
    let opened = dlInit(app1, smallCid)
    let id = opened.dlSession
    check opened.arm_Map_session_size.size == uint64(small.len)
    check pullAll(app1, id, Opt.some(70_000'u32)) == small
    check dlChunk(app1, id).refused(StorageFailureCodeKind.Session_unknown)
    # The default `max`: 1 MiB.
    let big = dlInit(app1, fileCid).dlSession
    check pullAll(app1, big) == fileBytes
    # A cancel mid-way ends it; another caller's call does not see it.
    let mid = dlInit(app1, fileCid).dlSession
    check dlChunk(app1, mid, Opt.some(1000'u32)).kind ==
      StorageDownloadChunkResponseKind.Map_data_eof
    check dlChunk(app2, mid).refused(StorageFailureCodeKind.Session_unknown)
    check dlChunk(service, mid).refused(StorageFailureCodeKind.Invalid_argument)
    check dlCancel(app2, mid).refused(StorageFailureCodeKind.Session_unknown)
    check dlCancel(app1, mid).kind == StorageDownloadCancelResponseKind.Map
    check dlChunk(app1, mid).refused(StorageFailureCodeKind.Session_unknown)
    # A single block: read whole from the store.
    let one = dlInit(app1, blockOnlyCid)
    check one.arm_Map_session_size.size == 4096
    check pullAll(app1, one.dlSession, Opt.some(1000'u32)) == oneBlock

  test "download_init's refusals":
    let absent = $absentManifestCid("download_init")
    let local = dlInit(app1, absent)
    check local.refused(StorageFailureCodeKind.Not_found)
    let t0 = getMonoTime()
    let looked = dlInit(app1, absent, local = Opt.some(false))
    let ms = msSince(t0)
    echo "  measured: an absent object's download_init, alone, after ",
      ms,
      " ms: ",
      (if looked.isFailure: $looked.codeOf & " " & looked.detailOf
      else: "an answer")
    check looked.refused(StorageFailureCodeKind.Timed_out) or
      looked.refused(StorageFailureCodeKind.Unavailable)
    check ms < LookupMs + 2000
    check dlInit(app1, "not a cid").refused(StorageFailureCodeKind.Invalid_cid)
    check dlInit(app1, smallCid, private = Opt.some(true)).refused(
      StorageFailureCodeKind.Mix_not_configured
    )
    check dlInit(service, smallCid).refused(StorageFailureCodeKind.Invalid_argument)
    check dlInit(app1, $blockCid(pattern(10, 9))).refused(
      StorageFailureCodeKind.Not_found
    )

  test "exists and the advertise state":
    check held(smallCid) and held(blockOnlyCid)
    check not held($absentManifestCid("exists"))
    check existsOf("not a cid").refused(StorageFailureCodeKind.Invalid_cid)
    check advertised(smallCid) # uploads advertise by default
    let quiet = upload(pattern(5000, 4), advertise = Opt.some(false))
    uploaded.add quiet
    check not advertised(quiet)
    check setAdvertise(smallCid, false).kind == StorageSetAdvertiseResponseKind.Map
    check not advertised(smallCid)
    check setAdvertise(smallCid, true).kind == StorageSetAdvertiseResponseKind.Map
    check advertised(smallCid)
    check advertiseOf(blockOnlyCid).refused(StorageFailureCodeKind.Invalid_cid)
    check setAdvertise(blockOnlyCid, true).refused(StorageFailureCodeKind.Invalid_cid)
    let absent = $absentManifestCid("advertise")
    check advertiseOf(absent).refused(StorageFailureCodeKind.Not_found)
    check setAdvertise(absent, true).refused(StorageFailureCodeKind.Not_found)

  test "manifests: every held manifest once, in CID order, a page at a time":
    for i in 0 ..< 4:
      uploaded.add upload(pattern(1000 + i, 20 + i), filename = Opt.some("m" & $i))
    let wanted = uploaded.sorted()
    for limit in [1'u16, 2, 3, 1024]:
      let all = allManifests(limit)
      check all.mapIt(it.cid) == wanted
    let entry = allManifests(1024).filterIt(it.cid == smallCid)
    check entry.len == 1
    if entry.len == 1:
      check entry[0].dataset_size == uint64(small.len)
      check entry[0].filename == Opt.some("a.bin")
    # `after` is exclusive; past the last, an empty page.
    let tail = manifestsPage(Opt.some(wanted[^2]), Opt.some(10'u16))
    check tail.arm_Map_manifests.manifests.mapIt(it.cid) == @[wanted[^1]]
    check tail.arm_Map_manifests.next.isNone
    let none = manifestsPage(Opt.some(wanted[^1]))
    check none.arm_Map_manifests.manifests.len == 0
    check manifestsPage(Opt.some("not a cid")).refused(
      StorageFailureCodeKind.Invalid_cid
    )

  test "download_manifest's refusals":
    check manifestOf(blockOnlyCid).refused(StorageFailureCodeKind.Invalid_cid)
    check manifestOf("not a cid").refused(StorageFailureCodeKind.Invalid_cid)
    let r = manifestOf($absentManifestCid("download_manifest"))
    check r.refused(StorageFailureCodeKind.Timed_out) or
      r.refused(StorageFailureCodeKind.Unavailable)

  test "fetch of a held object, its status, and its cancel":
    let id = fetchOf(fileCid).fetchId
    check waitFetched(fileCid, id)
    let s = fetchStatusOf(fileCid, id).arm_Map_blocks_done_blocks_total_done
    check s.blocks_done == s.blocks_total and s.blocks_total == 49 # 3 MiB + 5
    let unknown = fetchStatusOf(fileCid, id + 1000)
    check unknown.refused(StorageFailureCodeKind.Not_found)
    check unknown.detailOf == "no such download"
    check fetchStatusOf(smallCid, id).refused(StorageFailureCodeKind.Not_found)
    check fetchCancelOf(fileCid, id).kind == StorageFetchCancelResponseKind.Map
    check fetchStatusOf(fileCid, id).refused(StorageFailureCodeKind.Not_found)
    check fetchCancelOf(fileCid, id).kind == StorageFetchCancelResponseKind.Map
    check fetchOf(blockOnlyCid).refused(StorageFailureCodeKind.Invalid_cid)
    check fetchOf(fileCid, private = Opt.some(true)).refused(
      StorageFailureCodeKind.Mix_not_configured
    )
    let absent = fetchOf($absentManifestCid("fetch"))
    check absent.refused(StorageFailureCodeKind.Timed_out) or
      absent.refused(StorageFailureCodeKind.Unavailable)

  test "remove: a dataset, a block of one, and what is not held":
    let gone = upload(pattern(9000, 30))
    let blk = $blockCid(pattern(9000, 30) & newSeq[byte](BlockBytes - 9000))
    check held(blk) # the last block is padded
    # Storage keeps a block that a dataset references.
    let inUse = removeOf(blk)
    check inUse.refused(StorageFailureCodeKind.Invalid_argument)
    check inUse.detailOf ==
      "the block is part of a dataset: remove the dataset by its manifest CID"
    check held(blk)
    check removeOf(gone).removedKind ==
      StorageRemoveResponseARMapRemovedRemovedChoiceKind.Dataset
    check not held(gone)
    check not held(blk)
    check gone notin allManifests(1024).mapIt(it.cid)
    check removeOf(gone).refused(StorageFailureCodeKind.Not_found)
    check removeOf(blk).refused(StorageFailureCodeKind.Not_found)
    check removeOf("not a cid").refused(StorageFailureCodeKind.Invalid_cid)

  test "connect: its refusals, and a peer on loopback":
    let r = connectTo("not a peer")
    check r.refused(StorageFailureCodeKind.Invalid_argument)
    check r.detailOf == "peer_id is not a peer id"
    let key = newPeerKey()
    let id = peerIdOf(key)
    check connectTo(id, Opt.some(@["not an address"])).refused(
      StorageFailureCodeKind.Invalid_argument
    )
    let nobody = connectTo(id, Opt.some(@["/ip4/127.0.0.1/tcp/" & $freePort()]))
    check nobody.refused(StorageFailureCodeKind.Unavailable) or
      nobody.refused(StorageFailureCodeKind.Timed_out)
    let port = freePort()
    let peer = startSeeder(root / "connect-peer", port, key)
    let reached = connectTo(id, Opt.some(@["/ip4/127.0.0.1/tcp/" & $port]))
    check reached.kind == StorageConnectResponseKind.Map
    if reached.isFailure:
      echo "  ", reached.detailOf
    peer.stop()

  test "storage.stop ends an idle session; the next node knows none":
    let id = uploadInit(app1).sessionOf
    let stop = callAs(ctx, service, "stop", stopReq(), StorageStopResponse)
    require stop.kind == StorageStopResponseKind.Map_cancelled_discovery_stopped_drained
    let counts = stop.arm_Map_cancelled_discovery_stopped_drained
    check counts.cancelled == 1 and counts.drained == 0
    check chunk(app1, id, @[1'u8]).refused(StorageFailureCodeKind.Not_started)
    check uploadInit(app1).refused(StorageFailureCodeKind.Not_started)
    check existsOf(smallCid).refused(StorageFailureCodeKind.Not_started)
    startNode()
    check chunk(app1, id, @[1'u8]).refused(StorageFailureCodeKind.Session_unknown)
    check held(smallCid)

  test "destroy":
    smDestroy(ctx)
    ctx = nil

# Against a provider ------------------------------------------------------------------

let objectsDir = root / "objects"
createDir(objectsDir)

# P (2 MiB), Q (one block, never read until its test), and S1-S4: four blocks each,
# blocks 2 and 3 gone from the provider, so a download of one stalls there.
var
  files: seq[string]
  drops: seq[int]
  contents: seq[seq[byte]]
for (name, n, seed, drop) in [
  ("p", 2 * MiB, 41, -1),
  ("q", 1000, 42, -1),
  ("s1", 4 * BlockBytes, 51, 2),
  ("s2", 4 * BlockBytes, 52, 2),
  ("s3", 4 * BlockBytes, 53, 2),
  ("s4", 4 * BlockBytes, 54, 2),
]:
  let bytes = pattern(n, seed)
  writeFile(objectsDir / name, cast[string](bytes))
  files.add objectsDir / name
  drops.add drop
  contents.add bytes

let provider = startProvider(root / "provider", freePort(), files, drops)
let
  pCid = provider.cids[0]
  qCid = provider.cids[1]
  netState = root / "state-net"

proc stalled(k: int): string =
  provider.cids[1 + k]

const FarOffset = 3'u64 * BlockBytes # in block 3, which no provider holds

proc netInit() =
  let (code, message) =
    initModule(netState, dataConfig(provider.spr, lookupMs = NetLookupMs), ctx)
  checkpoint message
  doAssert code == 0
  doAssert waitReady(ctx, initDuration(seconds = 30))

proc readReq(cid: string, offset: uint64, length: uint32): seq[byte] =
  request(
    LcnNSStorageFetchReadObjectRequest(
      `object`: locatorText(cid), offset: offset, length: length
    )
  )

proc readAnswer(dc: ptr DataCall, ms = 30_000): LcnNSStorageFetchReadObjectResponse =
  answerOf(dc, LcnNSStorageFetchReadObjectResponse, ms)

proc answered(dc: ptr DataCall, ms = 30_000): StorageFailureCodeKind =
  ## A settled data call's failure code (any of the data methods' responses share the
  ## failure arm's layout): decoded as `download_chunk`'s.
  let r = answerOf(dc, StorageDownloadChunkResponse, ms)
  doAssert r.isFailure, "the call did not fail"
  checkpoint r.detailOf
  r.codeOf

suite "the data methods against a provider":
  test "the module starts, bootstrapped from the provider, and finds the objects":
    createDir(netState)
    netInit()
    # The provider's announcements reach the DHT in their own time: a stat retries
    # until its object is found. Q is left for its own test.
    for cid in provider.cids:
      if cid == qCid:
        continue
      var found = false
      for attempt in 0 ..< 10:
        let s = callOk[LcnNSStorageFetchStatObjectResponse](
          ctx,
          "stat_object",
          request(LcnNSStorageFetchStatObjectRequest(`object`: locatorText(cid))),
        )
        if s.kind == LcnNSStorageFetchStatObjectResponseKind.Map_size:
          found = true
          break
      check found

  test "download_to_file over the network, with its progress":
    let target = outRoot / "p.bin"
    let r = toFile(pCid, target, local = Opt.some(false))
    requireArm(r, StorageDownloadToFileResponseKind.Map_bytes)
    check r.arm_Map_bytes.bytes == uint64(2 * MiB)
    check readFile(target) == cast[string](contents[0])
    check last().downloadEvents.load >= 1
    check last().lastTotal.load == int64(2 * MiB)

  test "a session at its read bound keeps its read, and takes one call at a time":
    let id = dlInit(app1, stalled(1), local = Opt.some(false)).dlSession
    check pullPrefix(app1, id, 2 * BlockBytes) == contents[2][0 ..< 2 * BlockBytes]
    let waiting = prepare(1, app1, "download_chunk", dlChunkReq(id))
    let t0 = getMonoTime()
    submit(ctx, waiting)
    sleep(300)
    let busy = dlChunk(app1, id)
    check busy.refused(StorageFailureCodeKind.Invalid_argument)
    check busy.detailOf == "the session has a call in flight"
    let r = answerOf(waiting, StorageDownloadChunkResponse)
    check r.refused(StorageFailureCodeKind.Timed_out)
    check r.detailOf == "no bytes arrived within the read bound; the read goes on"
    check msSince(t0) >= ReadMs - 100
    check dlCancel(app1, id).kind == StorageDownloadCancelResponseKind.Map

  test "storage.stop: idle sessions end, the rest are cancelled at drain_ms":
    let busy = dlInit(app1, stalled(2), local = Opt.some(false)).dlSession
    check pullPrefix(app1, busy, 2 * BlockBytes) == contents[3][0 ..< 2 * BlockBytes]
    # Opened after the busy session's first blocks, which may take longer than the
    # idle limit (test_module_data.nims): idle, but not ended by the idle rule.
    let idle = dlInit(app1, pCid).dlSession
    let pending = prepare(1, app1, "download_chunk", dlChunkReq(busy))
    submit(ctx, pending)
    let file = prepare(
      2,
      app1,
      "download_to_file",
      toFileReq(stalled(3), outRoot / "s3.bin", Opt.some(false)),
    )
    submit(ctx, file)
    sleep(1000)
    let stop = prepare(3, service, "stop", stopReq(Opt.some(1000'u32)))
    let t0 = getMonoTime()
    submit(ctx, stop)
    sleep(300)
    # New transfers answer `stopping` while the drain runs.
    check uploadInit(app1).refused(StorageFailureCodeKind.Stopping)
    check toFile(pCid, outRoot / "late.bin").refused(StorageFailureCodeKind.Stopping)
    check fetchOf(pCid).refused(StorageFailureCodeKind.Stopping)
    let counts =
      answerOf(stop, StorageStopResponse).arm_Map_cancelled_discovery_stopped_drained
    echo "  measured: storage.stop with drain_ms 1000 after ", msSince(t0), " ms"
    checkpoint "drained " & $counts.drained & ", cancelled " & $counts.cancelled
    check counts.drained == 0 and counts.cancelled == 3
    let p = answerOf(pending, StorageDownloadChunkResponse)
    check p.refused(StorageFailureCodeKind.Stopping)
    check p.detailOf == "storage.stop cancelled the transfer"
    let f = answerOf(file, StorageDownloadToFileResponse)
    check f.refused(StorageFailureCodeKind.Stopping)
    check not fileExists(outRoot / "s3.bin")
    check dlChunk(app1, idle).refused(StorageFailureCodeKind.Not_started)
    startNode()

  test "storage.stop: transfers that end within drain_ms are drained":
    let busy = dlInit(app1, stalled(2), local = Opt.some(false)).dlSession
    check pullPrefix(app1, busy, 2 * BlockBytes) == contents[3][0 ..< 2 * BlockBytes]
    let pending = prepare(1, app1, "download_chunk", dlChunkReq(busy))
    submit(ctx, pending)
    let file = prepare(
      2,
      app1,
      "download_to_file",
      toFileReq(stalled(3), outRoot / "s3b.bin", Opt.some(false)),
    )
    submit(ctx, file)
    sleep(500)
    let t0 = getMonoTime()
    let stop =
      callAs(ctx, service, "stop", stopReq(Opt.some(10_000'u32)), StorageStopResponse)
    let ms = msSince(t0)
    echo "  measured: storage.stop with drain_ms 10000, both ending at their bound, after ",
      ms, " ms"
    let counts = stop.arm_Map_cancelled_discovery_stopped_drained
    checkpoint "drained " & $counts.drained & ", cancelled " & $counts.cancelled
    check counts.drained == 2 and counts.cancelled == 0
    check ms < 8000
    check answerOf(pending, StorageDownloadChunkResponse).refused(
      StorageFailureCodeKind.Timed_out
    )
    check answerOf(file, StorageDownloadToFileResponse).refused(
      StorageFailureCodeKind.Timed_out
    )
    check not fileExists(outRoot / "s3b.bin")
    startNode()

  test "destroy with transfers in flight ends them first":
    let busy = dlInit(app1, stalled(1)).dlSession
    check pullPrefix(app1, busy, 2 * BlockBytes) == contents[2][0 ..< 2 * BlockBytes]
    let pending = prepare(1, app1, "download_chunk", dlChunkReq(busy))
    submit(ctx, pending)
    let file = prepare(
      2,
      app1,
      "download_to_file",
      toFileReq(stalled(4), outRoot / "s4.bin", Opt.some(false)),
    )
    submit(ctx, file)
    let lookup = prepare(
      3,
      app1,
      "download_init",
      request(
        StorageDownloadInitRequest(
          cid: $absentManifestCid("destroy"), local: Opt.some(false)
        )
      ),
    )
    submit(ctx, lookup)
    sleep(1000)
    let t0 = getMonoTime()
    smDestroy(ctx)
    ctx = nil
    echo "  measured: destroy with three transfers in flight ", msSince(t0), " ms"
    for dc in [pending, file, lookup]:
      check dc.settledIn(1000)
      if dc.ok:
        check answered(dc) == StorageFailureCodeKind.Stopping
      else:
        dc.clear()
    check not fileExists(outRoot / "s4.bin")

  test "a claimed download: storage.fetch takes over the module's own":
    netInit()
    let s0 = fetchCounters.started.load
    let read = prepare(1, app1, "read_object", readReq(stalled(1), FarOffset, 10))
    submit(ctx, read)
    sleep(500)
    check fetchCounters.started.load == s0 + 1
    let id = fetchOf(stalled(1)).fetchId
    check fetchCounters.started.load == s0 + 1 # the same download
    let r = readAnswer(read)
    check r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_failure
    # Claimed, the idle rule leaves it alone.
    let idle0 = fetchCounters.endedIdle.load
    sleep(FetchIdleMs + 1500)
    check fetchCounters.endedIdle.load == idle0
    let st = fetchStatusOf(stalled(1), id)
    requireArm(st, StorageFetchStatusResponseKind.Map_blocks_done_blocks_total_done)
    check not st.arm_Map_blocks_done_blocks_total_done.done
    check st.arm_Map_blocks_done_blocks_total_done.blocks_total == 4
    check fetchCancelOf(stalled(1), id).kind == StorageFetchCancelResponseKind.Map
    check fetchStatusOf(stalled(1), id).refused(StorageFailureCodeKind.Not_found)

  test "storage.remove mid-download ends the module's own download first":
    let e0 = fetchCounters.endedOperator.load
    let read = prepare(1, app1, "read_object", readReq(stalled(2), FarOffset, 10))
    submit(ctx, read)
    sleep(500)
    check removeOf(stalled(2)).removedKind ==
      StorageRemoveResponseARMapRemovedRemovedChoiceKind.Dataset
    let r = readAnswer(read, 2000)
    check r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_failure
    if r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_failure:
      check r.arm_Map_failure.failure.code.kind ==
        LcnNSStorageFetchFailureCodeChoiceKind.Unavailable
      check r.arm_Map_failure.failure.detail.get("") ==
        "the download was ended: the object was removed"
    check fetchCounters.endedOperator.load == e0 + 1
    check not held(stalled(2))
    sleep(1000) # no later block brings it back
    check not held(stalled(2))

  test "storage.remove under an operator's fetch answers fetch-running":
    let id = fetchOf(stalled(3)).fetchId
    let r = removeOf(stalled(3))
    check r.refused(StorageFailureCodeKind.Fetch_running)
    check r.detailOf ==
      "a storage.fetch of the object runs: cancel it with storage.fetch_cancel first"
    check held(stalled(3))
    check fetchCancelOf(stalled(3), id).kind == StorageFetchCancelResponseKind.Map
    check removeOf(stalled(3)).removedKind ==
      StorageRemoveResponseARMapRemovedRemovedChoiceKind.Dataset

  test "manifests a read fetched are not advertised, a storage.fetch after it either":
    var r = readObject(locatorText(qCid), 0, 1000)
    for attempt in 0 ..< 5:
      if r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data:
        break
      r = readObject(locatorText(qCid), 0, 1000)
    if r.kind != LcnNSStorageFetchReadObjectResponseKind.Map_data:
      echo "  read_object of Q failed: ", r.arm_Map_failure.failure.detail.get("")
    require r.kind == LcnNSStorageFetchReadObjectResponseKind.Map_data
    check r.arm_Map_data.data == contents[1]
    check not advertised(qCid)
    let id = fetchOf(qCid).fetchId
    check waitFetched(qCid, id)
    check not advertised(qCid)

  test "the provider stops":
    if not ctx.isNil:
      smDestroy(ctx)
      ctx = nil
    provider.stop()
