## storage_module's `lcn.storage_fetch` reads (plan §3.5; G428, G91 (a), G395, G5).
##
## A read answers its bytes in its own Response. Nothing here sends a payload anywhere
## else: the bytes go back to the caller over the caller's route, and the Runtime stays
## on the control path (the owner's decentralized-communication rule).
##
## The object is a manifest CID's dataset. A read that misses a block waits on the
## object's background download (`startBackgroundDownload`), never on a ranged one, and
## through the download it found, never through a plain `NetworkStore.getBlock`, which
## would take whichever download of the tree the table yields first (plan §3.5). It
## waits on the download's own want handle for each block, raced against its bound:
## that handle is shared by every waiter of the block, and its cancel callback drops the
## block's request, so it is never cancelled here.
##
## It imports no SDK module: storage_module maps these results to the contract's arms.
## Everything runs on the module thread (plan §3.2).

{.push raises: [], gcsafe.}

import std/[atomics, options, tables]

import pkg/chronos
import pkg/libp2p/cid
import pkg/libp2p/multicodec
import pkg/questionable/results

import pkg/storage/blocktype
import pkg/storage/manifest
import pkg/storage/node
import pkg/storage/storagetypes
import pkg/storage/stores/repostore
from pkg/storage/stores/blockstore import BlockNotFoundError
import pkg/storage/blockexchange/engine/engine
import pkg/storage/blockexchange/engine/downloadmanager
from pkg/storage/downloadtransport import DownloadTransport

import ./config

export DownloadTransport, atomics

const
  MaxLength* = 1_048_576'u32 ## [SPEC STORAGE-FETCH §3] a read's `length` bound
  MaxOwnDownloads* = 4
    ## [IMPL] A2: the module's own unclaimed downloads at once (plan §3.5).
  CloseWait = 2.seconds ## [IMPL] how long `close` waits for the reads it woke to leave.
  MaxWakes = 64
    ## [IMPL] a guard: wakes for one block before the read gives up on its download.

type
  FetchCode* {.pure.} = enum
    ## STORAGE-FETCH §3's failure codes.
    invalidLength
    invalidLocator
    notReady
    unavailable
    outOfRange

  FetchError* = object
    code*: FetchCode
    detail*: string ## the module's own short text; storage's messages never pass

  DownloadView* {.pure.} = enum
    ## How a read sees the download it would wait on, for one block it does not hold.
    none ## no download of the object over the read's transport
    running ## running, and not past the block
    past ## past the block, or complete: the block came and left the local store
    failed ## ended without the block (its retries ran out)
    cancelled ## ended before it completed (an operator, the stop, a replacement)

  Step* {.pure.} = enum
    ## What a read does next for a block it does not hold (`nextStep`).
    wait ## wait on the download's handle for the block
    start ## start the object's download (A2 applies)
    replace ## end the module's own download and start a new one
    leftOther ## refuse: the block left under a download the module does not own
    leftAgain ## refuse: the block left again after this call's replacement
    failed ## refuse: the download this read waited on ended without the block
    cancelled ## refuse: the download this read waited on was ended

  ObjectKey = tuple[tree: Cid, transport: DownloadTransport]

  ObjectRecord = ref object
    ## One object's download as fetchserve knows it, while reads wait on it or its idle
    ## clock runs.
    key: ObjectKey
    md: ManifestDescriptor
    download: ActiveDownload ## the download reads wait on; nil when none is known
    own: bool ## fetchserve started it, and no `storage.fetch` claimed it since
    waiting: int ## reads in their wait phase on this object
    idleGen: int
    idle: Future[void].Raising([])
    endReason: string ## why the module ended the download, for the reads it woke

  ReadState = ref object ## One read's own state, for the cleanup after a cancellation.
    rec: ObjectRecord ## set once the read joins the object's record

  FetchServer* = ref object
    node: StorageNodeRef
    repo: RepoStore
    settings: FetchSettings
    transport: DownloadTransport
    records: Table[ObjectKey, ObjectRecord]
    closing: Future[void].Raising([CancelledError])
    closed: bool
    active: int ## reads and stats inside this server
    allLeft: Future[void].Raising([CancelledError])

  FetchCounters* = object
    ## [IMPL] What the reads did to downloads, as plain atomics: any thread may read
    ## them (the tests do, from their own thread). Process-wide.
    started*: Atomic[int] ## the module's own downloads started
    adopted*: Atomic[int] ## downloads the module found running and waited on
    replaced*: Atomic[int] ## own downloads replaced after a block left the store
    endedIdle*: Atomic[int] ## own downloads ended by the idle rule
    endedCancelled*: Atomic[int] ## own downloads ended by A1
    endedStop*: Atomic[int] ## own downloads ended by the stop or destroy
    endedOperator*: Atomic[int] ## own downloads ended for `storage.remove` (N-4.4)
    lookupsOpen*: Atomic[int] ## manifest lookups that have not finished

var fetchCounters*: FetchCounters

func fetchError(code: FetchCode, detail: string): FetchError =
  FetchError(code: code, detail: detail)

func unavailable(detail: string): FetchError =
  fetchError(FetchCode.unavailable, detail)

# The pure parts --------------------------------------------------------------------

func checkLength*(length: uint32): Result[void, FetchError] =
  ## [SPEC STORAGE-FETCH §3] check 1: 1 to 1,048,576.
  if length == 0 or length > MaxLength:
    return err(fetchError(FetchCode.invalidLength, "length is 1 to 1048576"))
  ok()

proc parseLocator*(locator: openArray[byte]): Result[Cid, FetchError] =
  ## [G5; plan §3.5] check 2: the binary form of a manifest CID. Bytes that do not decode
  ## as a CID, or a CID of another codec, are `invalid-locator`.
  let cid = Cid.init(locator).valueOr:
    return err(fetchError(FetchCode.invalidLocator, "the locator is not a CID"))
  let codec = cid.contentType().valueOr:
    return err(fetchError(FetchCode.invalidLocator, "the locator is not a CID"))
  if codec != ManifestCodec:
    return
      err(fetchError(FetchCode.invalidLocator, "the locator is not a manifest CID"))
  ok(cid)

func readDeadline*(
    private: bool, began, waitFrom: Moment, settings: FetchSettings
): Moment =
  ## [plan §3.5 (3), P1] A direct read waits `read_timeout_ms` for its blocks, from when
  ## its manifest was in hand. A private read waits until the private lookup bound plus
  ## `read_timeout_ms` after the call began, using what its lookup left.
  if private:
    began + settings.privateLookupTimeout + settings.readTimeout
  else:
    waitFrom + settings.readTimeout

func nextStep*(view: DownloadView, own, waitedOn, replaced: bool): Step =
  ## [IMPL, G428; planning's ruling] The replacement rule, for a block the read does not
  ## hold. `own`: the download is the module's own and unclaimed. `waitedOn`: this read
  ## waited on that download. `replaced`: this call already replaced a download.
  ## - a running download not past the block: wait;
  ## - none: start one;
  ## - past the block (it came and left): the module's own is replaced once per call; a
  ##   second time in the same call, or under a download the module does not own, the
  ##   read answers `unavailable`;
  ## - one this read waited on that failed or was ended: `unavailable`; one it never
  ##   waited on that is over (an earlier call's): start a new one.
  case view
  of DownloadView.running:
    Step.wait
  of DownloadView.none:
    Step.start
  of DownloadView.past:
    if not own:
      Step.leftOther
    elif replaced:
      Step.leftAgain
    else:
      Step.replace
  of DownloadView.failed:
    if waitedOn: Step.failed else: Step.start
  of DownloadView.cancelled:
    if waitedOn: Step.cancelled else: Step.start

func blockRange*(
    offset: uint64, length: uint32, size, blockSize: uint64
): Result[tuple[n, first, last: uint64], FetchError] =
  ## [SPEC STORAGE-FETCH §3] check 4 and the blocks a read needs: `offset > size` is
  ## `out-of-range`; `n = min(length, size - offset)`, 0 at `offset = size`.
  if offset > size:
    return err(fetchError(FetchCode.outOfRange, "offset is past the object's end"))
  let n = min(uint64(length), size - offset)
  if n == 0:
    return ok((n: 0'u64, first: 0'u64, last: 0'u64))
  ok((n: n, first: offset div blockSize, last: (offset + n - 1) div blockSize))

# The server --------------------------------------------------------------------------

proc new*(
    T: type FetchServer, node: StorageNodeRef, repo: RepoStore, settings: FetchSettings
): FetchServer =
  ## One per running inner node: `close` ends it before the node stops.
  FetchServer(
    node: node,
    repo: repo,
    settings: settings,
    transport: if settings.private: DownloadTransport.Mix else: DownloadTransport.Direct,
    closing: Future[void].Raising([CancelledError]).init("fetchserve.closing"),
    allLeft: Future[void].Raising([CancelledError]).init("fetchserve.allLeft"),
  )

proc manager(s: FetchServer): DownloadManager =
  s.node.engine.downloadManager

proc alive(s: FetchServer, d: ActiveDownload): bool =
  ## Still in storage's table: neither ended nor released after its completion.
  not d.isNil and not d.cancelled and s.manager.getDownload(d.id, d.treeCid).isSome

proc ownRunning*(s: FetchServer): int =
  ## A2's count: the module's own unclaimed downloads that still run.
  for rec in s.records.values:
    if rec.own and s.alive(rec.download):
      inc result

proc waitingOn*(s: FetchServer, tree: Cid): int =
  ## The reads waiting on `tree`'s download, over the server's transport (for tests).
  s.records.withValue((tree: tree, transport: s.transport), rec):
    return rec[].waiting
  0

proc ownDownloadOf*(s: FetchServer, tree: Cid): Option[uint64] =
  ## The id of the module's own unclaimed download of `tree`, if one runs (for tests
  ## and N-4.4's `storage.fetch`).
  s.records.withValue((tree: tree, transport: s.transport), rec):
    if rec[].own and s.alive(rec[].download):
      return some(rec[].download.id)
  none(uint64)

proc ownsDownload*(
    s: FetchServer, tree: Cid, transport: DownloadTransport, id: uint64
): bool =
  ## Whether download `id` of `tree` is the module's own unclaimed one (N-4.4's
  ## `storage.remove`: any other background download is an operator's).
  s.records.withValue((tree: tree, transport: transport), rec):
    return rec[].own and not rec[].download.isNil and rec[].download.id == id
  false

proc viewOf(s: FetchServer, d: ActiveDownload, index: uint64): DownloadView =
  if d.isNil:
    return DownloadView.none
  let done = d.completionFuture
  if done.finished:
    if done.completed:
      let succeeded =
        try:
          done.value.isOk
        except CatchableError:
          false
      return if succeeded: DownloadView.past else: DownloadView.failed
    return DownloadView.cancelled
  if not s.alive(d):
    return DownloadView.cancelled
  let scheduler = d.ctx.scheduler
  if index < scheduler.completedWatermark:
    return DownloadView.past
  let batch = scheduler.batchSizeCount
  for start in scheduler.completedOutOfOrderItems:
    if index >= start and index < start + batch:
      return DownloadView.past
  DownloadView.running

proc held(
    s: FetchServer, tree: Cid, index: uint64
): Future[Option[Block]] {.async: (raises: [CancelledError]).} =
  ## The block, if the local store holds it.
  let r = await s.repo.getBlock(BlockAddress(treeCid: tree, index: index))
  if r.isOk:
    some(r.get)
  else:
    none(Block)

proc disarm(rec: ObjectRecord) =
  inc rec.idleGen
  if not rec.idle.isNil and not rec.idle.finished:
    rec.idle.cancelSoon()
  rec.idle = nil

proc endDownload(s: FetchServer, rec: ObjectRecord, reason: string): bool =
  ## Ends the module's own download of `rec`, if it runs; true if it did. Blocks
  ## already fetched stay.
  if rec.own and s.alive(rec.download):
    rec.endReason = reason
    discard s.node.cancelBackgroundDownload(rec.download.id, rec.key.tree)
    return true
  false

proc dropRecord(s: FetchServer, rec: ObjectRecord, endOwn: bool, reason = ""): bool =
  ## Forgets `rec`; with `endOwn`, ends its download first. True if a download ended.
  rec.disarm()
  if endOwn:
    result = s.endDownload(rec, reason)
  s.records.withValue(rec.key, current):
    if current[] == rec:
      s.records.del(rec.key)

proc idleWatch(s: FetchServer, rec: ObjectRecord, gen: int) {.async: (raises: []).} =
  ## [plan §3.5, the idle rule] The module's own unclaimed download ends after
  ## `download_idle_ms` with no read waiting.
  try:
    await sleepAsync(s.settings.downloadIdle)
  except CancelledError:
    return
  if s.closed or rec.idleGen != gen or rec.waiting > 0:
    return
  if s.dropRecord(rec, endOwn = rec.own, reason = "the download was idle"):
    fetchCounters.endedIdle += 1

proc join(s: FetchServer, st: ReadState, md: ManifestDescriptor): ObjectRecord =
  ## The read enters its wait phase on the object: its idle clock stops.
  let key = (tree: md.manifest.treeCid, transport: s.transport)
  let rec = s.records.mgetOrPut(key, ObjectRecord(key: key, md: md))
  inc rec.waiting
  rec.disarm()
  st.rec = rec
  rec

proc leave(s: FetchServer, st: ReadState, cancelled: bool) =
  ## The read leaves its wait phase. The last read to leave the module's own download
  ## starts its idle clock; a cancelled read that was the only one waiting ends it at
  ## once (A1). A read that ends at its own bound leaves it running (plan §3.5).
  let rec = st.rec
  st.rec = nil
  if rec.isNil or s.closed:
    return
  dec rec.waiting
  if rec.waiting > 0:
    return
  if not rec.own:
    discard s.dropRecord(rec, endOwn = false)
  elif cancelled:
    if s.dropRecord(rec, endOwn = true, reason = "the only waiting read was cancelled"):
      fetchCounters.endedCancelled += 1
  else:
    inc rec.idleGen
    rec.idle = s.idleWatch(rec, rec.idleGen)

proc enter(s: FetchServer) =
  inc s.active

proc exit(s: FetchServer) =
  dec s.active
  if s.closed and s.active == 0 and not s.allLeft.finished:
    s.allLeft.complete()

proc stopping(): FetchError =
  unavailable("storage_module is stopping")

# The manifest ------------------------------------------------------------------------

proc manifestOf(
    s: FetchServer, cid: Cid, ready: bool
): Future[Result[ManifestDescriptor, FetchError]] {.async: (raises: [CancelledError]).} =
  ## [plan §3.5 (3)] The manifest from the local store, or, while `ready`, from
  ## `fetchManifest` with advertising off, bounded by the module itself and cancelled
  ## at the bound.
  type R = Result[ManifestDescriptor, FetchError]
  let local = await s.repo.getBlock(cid)
  if local.isOk:
    let m = Manifest.decode(local.get).valueOr:
      return R.err(unavailable("the object's manifest does not decode"))
    return R.ok(ManifestDescriptor(manifest: m, manifestCid: cid))
  if not ready:
    return R.err(fetchError(FetchCode.notReady, "storage_module is not ready"))

  let bound =
    if s.settings.private: s.settings.privateLookupTimeout else: s.settings.lookupTimeout
  let lookup = s.node.fetchManifest(cid, advertise = false, transport = s.transport)
  fetchCounters.lookupsOpen += 1
  lookup.addCallback(
    proc(_: pointer) {.gcsafe, raises: [].} =
      fetchCounters.lookupsOpen -= 1
  )
  let timer = sleepAsync(bound)
  try:
    discard await race(FutureBase(lookup), FutureBase(timer), FutureBase(s.closing))
  except CancelledError as exc:
    timer.cancelSoon()
    await noCancel lookup.cancelAndWait()
    raise exc
  timer.cancelSoon()
  if not lookup.finished:
    await noCancel lookup.cancelAndWait()
    if s.closed:
      return R.err(stopping())
    return R.err(unavailable("the object was not found within the lookup bound"))
  let fetched = await lookup # finished: no wait
  let m = fetched.valueOr:
    if error of BlockNotFoundError:
      return R.err(unavailable("the object was not found"))
    return R.err(unavailable("the object's manifest could not be fetched or decoded"))
  R.ok(ManifestDescriptor(manifest: m, manifestCid: cid))

proc stat*(
    s: FetchServer, cid: Cid, ready: bool
): Future[Result[uint64, FetchError]] {.async: (raises: []).} =
  ## `stat_object` after checks 1 and 2: the dataset's size from the manifest alone. It
  ## starts no download.
  type R = Result[uint64, FetchError]
  if s.closed:
    return R.err(fetchError(FetchCode.notReady, "storage_module is stopping"))
  s.enter()
  defer:
    s.exit()
  try:
    let md = ?(await s.manifestOf(cid, ready))
    R.ok(uint64(md.manifest.datasetSize))
  except CancelledError:
    R.err(unavailable("the call was cancelled"))

# The read ----------------------------------------------------------------------------

proc quotaLeft(s: FetchServer): int =
  int(s.repo.quotaMaxBytes) - int(s.repo.quotaUsedBytes) - int(
    s.repo.quotaReservedBytes
  )

proc startDownload(
    s: FetchServer, rec: ObjectRecord, replacing: bool
): Future[Result[void, FetchError]] {.async: (raises: [CancelledError]).} =
  ## Starts the object's background download, or adopts one that runs (an operator's).
  ## `replacing`: the module's own download it replaces was ended just before.
  type R = Result[void, FetchError]
  let running = s.manager.getBackgroundDownload(rec.key.tree, rec.key.transport)
  if running.isSome:
    rec.download = running.get
    rec.own = false
    fetchCounters.adopted += 1
    return R.ok()
  if not replacing and s.ownRunning() >= MaxOwnDownloads:
    return R.err(unavailable("too many objects downloading"))
  if s.quotaLeft() < int(rec.md.manifest.blockSize):
    return R.err(unavailable("the store's quota is full"))
  let id = (await s.node.startBackgroundDownload(rec.md, transport = rec.key.transport)).valueOr:
    return R.err(unavailable("the object's download could not start"))
  let d = s.manager.getDownload(id, rec.key.tree)
  if d.isNone:
    return R.err(unavailable("the object's download could not start"))
  rec.download = d.get
  rec.own = true
  rec.endReason = ""
  fetchCounters.started += 1
  R.ok()

func progressText(d: ActiveDownload, first, last: uint64): string =
  "the read bound passed: the download holds " & $d.ctx.received & " of " &
    $d.ctx.totalBlocks & " blocks, and this read needs blocks " & $first & " to " & $last

func copyBlock*(
    dst: var seq[byte], data: openArray[byte], index, blockSize, offset, n: uint64
): bool =
  ## Copies block `index`'s part of `[offset, offset + n)` into `dst`, which holds that
  ## range. False if the block ends before its part does: a block the manifest does
  ## not describe. A padded last block is cut at `offset + n`, so at the dataset's size.
  let
    blockStart = index * blockSize
    lo = max(offset, blockStart)
    want = min(offset + n, blockStart + blockSize)
  if want <= lo:
    return true
  if uint64(data.len) < want - blockStart:
    return false
  for i in lo ..< want:
    dst[int(i - offset)] = data[int(i - blockStart)]
  true

proc readBlocks(
    s: FetchServer,
    st: ReadState,
    md: ManifestDescriptor,
    offset, n, first, last: uint64,
    deadline: Moment,
): Future[Result[seq[byte], FetchError]] {.async: (raises: [CancelledError]).} =
  type R = Result[seq[byte], FetchError]
  let
    tree = md.manifest.treeCid
    blockSize = uint64(md.manifest.blockSize)
  var
    data = newSeq[byte](int(n))
    waitedOn: ActiveDownload = nil
    replaced = false
    timer: Future[void].Raising([CancelledError]) = nil
  defer:
    if not timer.isNil and not timer.finished:
      timer.cancelSoon()

  for index in first .. last:
    var
      blk = none(Block)
      wakes = 0
    while blk.isNone:
      blk = await s.held(tree, index)
      if blk.isSome:
        break
      if s.closed:
        return R.err(stopping())
      let rec =
        if st.rec.isNil:
          s.join(st, md)
        else:
          st.rec
      var d = rec.download
      if d != waitedOn and not s.alive(d):
        # Over before this read saw it, or none known: as if there were none.
        rec.download = nil
        d = nil
      let view = s.viewOf(d, index)
      case nextStep(view, rec.own, not d.isNil and d == waitedOn, replaced)
      of Step.start:
        ?(await s.startDownload(rec, replacing = false))
      of Step.replace:
        # End the module's own download first (storage returns the running one for the
        # same tree and transport), then start its replacement, whose scan asks only
        # for the blocks the store lacks. Every read waiting on the old download wakes
        # and moves to the new one (Fable §13.2 R2).
        discard s.endDownload(rec, "replaced: a block left the local store")
        ?(await s.startDownload(rec, replacing = true))
        replaced = true
        fetchCounters.replaced += 1
      of Step.leftOther:
        return R.err(unavailable("a block left the local store"))
      of Step.leftAgain:
        return R.err(unavailable("a block left the local store again during this read"))
      of Step.failed:
        return R.err(unavailable("the download ended without a block of the object"))
      of Step.cancelled:
        return R.err(
          unavailable(
            if rec.endReason.len > 0:
              "the download was ended: " & rec.endReason
            else:
              "the download was cancelled"
          )
        )
      of Step.wait:
        waitedOn = d
        let address = BlockAddress(treeCid: tree, index: index)
        # The handle first, then the store: a block stored in between completes it.
        let handle = d.getWantHandle(address)
        blk = await s.held(tree, index)
        if blk.isSome:
          discard d.completeWantHandle(address, blk)
          break
        if not handle.finished:
          if timer.isNil:
            timer = sleepAsync(max(deadline - Moment.now(), ZeroDuration))
          discard
            await race(FutureBase(handle), FutureBase(timer), FutureBase(s.closing))
        if s.closed:
          return R.err(stopping())
        if handle.completed:
          blk =
            try:
              let got = await handle # finished: no wait
              if got.isOk:
                some(got.get)
              else:
                none(Block)
            except CancelledError:
              none(Block)
          if blk.isSome:
            break
        elif not timer.isNil and timer.finished:
          return R.err(unavailable(progressText(d, first, last)))
        inc wakes
        if wakes > MaxWakes:
          return
            R.err(unavailable("the download did not deliver a block of the object"))

    let b = blk.get
    if not copyBlock(data, b.data[], index, blockSize, offset, n):
      return R.err(unavailable("a block is shorter than the object's manifest says"))
  R.ok(data)

proc read*(
    s: FetchServer, cid: Cid, offset: uint64, length: uint32, ready: bool, began: Moment
): Future[Result[seq[byte], FetchError]] {.async: (raises: []).} =
  ## `read_object` after checks 1 and 2, and after the node is known to run: the rest of
  ## check 3, check 4, then the bytes, cut to the dataset's size (the last block is
  ## padded). While not `ready`, only an object held locally is served.
  type R = Result[seq[byte], FetchError]
  if s.closed:
    return R.err(fetchError(FetchCode.notReady, "storage_module is stopping"))
  s.enter()
  let st = ReadState()
  var cancelled = false
  defer:
    s.leave(st, cancelled)
    s.exit()
  try:
    let md = ?(await s.manifestOf(cid, ready))
    let size = uint64(md.manifest.datasetSize)
    let blockSize = uint64(md.manifest.blockSize)
    let (n, first, last) = ?blockRange(offset, length, size, blockSize)
    if n == 0:
      return R.ok(newSeq[byte]())
    if not ready:
      # [SPEC STORAGE-FETCH §3] `not-ready` unless the provider holds the object's
      # needed blocks locally.
      for index in first .. last:
        if (await s.held(md.manifest.treeCid, index)).isNone:
          return R.err(fetchError(FetchCode.notReady, "storage_module is not ready"))
    let deadline = readDeadline(s.settings.private, began, Moment.now(), s.settings)
    return await s.readBlocks(st, md, offset, n, first, last, deadline)
  except CancelledError:
    cancelled = true
    return R.err(unavailable("the call was cancelled"))

# The operator's side (N-4.4) and the stop --------------------------------------------

proc claim*(s: FetchServer, tree: Cid, transport: DownloadTransport) =
  ## `storage.fetch` of an object whose download the module started: from now on it is
  ## the operator's, so neither the idle rule nor A1 nor a replacement ends it.
  s.records.withValue((tree: tree, transport: transport), rec):
    rec[].own = false
    rec[].disarm()

proc endOwn*(s: FetchServer, tree: Cid, reason: string): bool =
  ## `storage.remove` (and `storage.fetch_cancel`) first end the module's own
  ## unclaimed downloads of `tree`, over either transport. The reads waiting on them
  ## answer `unavailable` with `reason`. True if one was ended.
  for transport in DownloadTransport:
    var rec: ObjectRecord = nil
    s.records.withValue((tree: tree, transport: transport), r):
      rec = r[]
    if not rec.isNil and s.endDownload(rec, reason):
      fetchCounters.endedOperator += 1
      result = true

proc close*(s: FetchServer) {.async: (raises: []).} =
  ## Before the node stops (plan §3.8, steps 1-3 and destroy's step 1): waiting reads
  ## answer `unavailable` at once, idle clocks stop, and the module's own downloads end.
  ## Then it waits up to `CloseWait` for the woken reads to leave.
  if s.closed:
    return
  s.closed = true
  s.closing.complete()
  for rec in s.records.values:
    rec.disarm()
    if s.endDownload(rec, "storage_module is stopping"):
      fetchCounters.endedStop += 1
  s.records.clear()
  if s.active == 0:
    return
  let timer = sleepAsync(CloseWait)
  try:
    discard await race(FutureBase(s.allLeft), FutureBase(timer))
  except CancelledError:
    discard
  timer.cancelSoon()
