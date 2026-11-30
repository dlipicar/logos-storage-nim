## storage_module's transfers (plan §3.6, §3.7, §3.8; G100, G429, G430): the file
## transfers (`upload_file`, `download_to_file`), the chunked sessions, the module's
## other delayed operations, and how `storage.stop` and destroy end them.
##
## The bytes of a session go back in each call's own Response, to the caller's route;
## a file transfer reads or writes a path in this module's own namespace. Nothing here
## sends a payload anywhere else (the owner's decentralized-communication rule).
##
## One per running inner node, as `fetchserve`'s server. It imports no SDK module:
## storage_module maps the results to the contract's arms, and gives each long
## operation a `PublishProgress` that sends its invocation-scoped events. Everything
## runs on the module thread (plan §3.2).

{.push raises: [], gcsafe.}

import std/[mimetypes, options, os, sysrand, tables]

import pkg/chronos
import pkg/libp2p/cid
import pkg/libp2p/stream/[bufferstream, lpstream]
import pkg/questionable
import pkg/questionable/results

import pkg/storage/blocktype
import pkg/storage/manifest
import pkg/storage/node
import pkg/storage/storagetypes
import pkg/storage/units
import pkg/storage/stores/repostore
from pkg/storage/stores/blockstore import BlockNotFoundError

import ./config
import ./paths
import ./refusal

export refusal, paths

const
  MaxSessionsPerCaller* = 16 ## [IMPL] plan §3.6's bounds
  MaxSessions* = 256
  SessionIdleMs {.intdefine: "storageModuleSessionIdleMs".} = 600_000
    ## [IMPL] 10 minutes; a test build shortens it
  SessionIdle* = SessionIdleMs.milliseconds
  SweepEvery = min(30_000, max(SessionIdleMs div 4, 100)).milliseconds
  MaxChunk* = 1_048_576 ## `download_chunk`'s `max` and `upload_chunk`'s `data` bound
  MinReadSize = 4096 ## [IMPL] `download_to_file`'s `chunk_size` is clamped to this...
  ProgressGap = 100.milliseconds ## at most ten progress events per second
  CloseWait = 2.seconds
    ## [IMPL] how long `close` waits for the calls it woke to leave the sessions

type
  CallerKey* = tuple[runtime, module: string]
    ## [plan §3.6] a session's owner: the caller's Runtime and module instance

  PublishProgress* = proc(bytes: uint64, total: Opt[uint64]): Future[void].Raising([]) {.
    gcsafe, raises: []
  .} ## sends one invocation-scoped progress event; nil sends none

  Progress = ref object ## a ref: async procs cannot capture a `var`
    publish: PublishProgress
    total: Opt[uint64]
    lastPercent: int
    lastBytes: uint64
    lastAt: Moment
    sent: bool

  Counter = ref object
    bytes: uint64

  Session* = ref object of RootObj
    id: string
    owner: CallerKey
    lastUse: Moment
    busy: bool ## a call of the session is in flight
    draining: bool ## it had a call in flight when `storage.stop` began
    closed: bool
    closedBy: string ## why the module ended it, for a call it woke

  UploadSession = ref object of Session
    stream: BufferStream
    store: Future[?!Cid]
    blockSize: int
    accepted: uint64
    stored: Counter

  DownloadSession = ref object of Session
    reader: LPStream ## nil for one block, which `leftover` holds whole
    size: uint64
    private: bool
    pending: Future[int].Raising([CancelledError, LPStreamError])
      ## a read kept across calls: a call that times out or is cancelled never
      ## cancels it, so no byte is lost, and the next call takes its bytes
    buf: seq[byte]
    leftover: seq[byte]

  FileTransfer = ref object
    work: FutureBase
    draining: bool
    stopReason: string ## set when the stop or destroy cancels it

  Opened = object
    reader: LPStream ## a manifest's dataset; nil for one block
    data: seq[byte] ## the one block, read from the store
    size: uint64
    hasTotal: bool ## a manifest's dataset: its size is known up front

  StopCounts* = object
    drained*, cancelled*: uint32

  Transfers* = ref object
    node: StorageNodeRef
    repo: RepoStore
    settings: ModuleSettings
    sessions: Table[string, Session]
    perCaller: Table[CallerKey, int]
    files: seq[FileTransfer]
    ops: seq[FutureBase] ## the delayed operations in flight, cancelled at the stop
    stopping: bool ## new transfers answer `stopping`
    closed: bool
    holding: int ## draining transfers that have not ended
    allEnded: Future[void].Raising([CancelledError])
    counts: StopCounts
    active: int ## calls inside the sessions
    allLeft: Future[void].Raising([CancelledError])
    sweeper: Future[void].Raising([])
    closing: Future[void].Raising([]) ## the stop's or destroy's cancellations, shared

# Refusals ----------------------------------------------------------------------------

func pathRefusal(e: PathError): Refusal =
  case e.code
  of PathCode.invalidPath:
    refusal(StorageFailureCodeKind.Invalid_path, e.detail)
  of PathCode.notPermitted:
    refusal(StorageFailureCodeKind.Path_not_permitted, e.detail)
  of PathCode.unavailable:
    refusal(StorageFailureCodeKind.Path_unavailable, e.detail)

func sessionUnknown(): Refusal =
  refusal(StorageFailureCodeKind.Session_unknown, "no such session")

func sessionBusy(): Refusal =
  refusal(StorageFailureCodeKind.Invalid_argument, "the session has a call in flight")

func cancelledCall(): Refusal =
  failed("the call was cancelled")

proc ended(s: Session): Refusal =
  ## A call the module's own end of the session woke.
  if s.closedBy.len > 0:
    refusal(StorageFailureCodeKind.Stopping, s.closedBy)
  else:
    sessionUnknown()

proc checkBlockSize*(chunkSize: Opt[uint32]): Result[int, Refusal] =
  ## [plan §3.6] An upload's block size: storage's bounds, a power of two from 4 KiB to
  ## 512 KiB; absent, storage's default (64 KiB).
  if chunkSize.isNone:
    return ok(int(DefaultBlockSize))
  let size = uint64(chunkSize.get)
  if size < MinBlockSize or size > MaxBlockSize or not isPowerOfTwo(size):
    return err(
      refusal(
        StorageFailureCodeKind.Invalid_argument,
        "chunk_size is a power of two from 4096 to 524288",
      )
    )
  ok(int(size))

proc quotaFull(t: Transfers, blockSize: int): bool =
  ## [IMPL] storage's `store` says only "Unable to store block", so a quota failure is
  ## told from the repository's figures: no room for one more block.
  int64(t.repo.quotaUsedBytes) + int64(t.repo.quotaReservedBytes) + int64(blockSize) >
    int64(t.repo.quotaMaxBytes)

proc storeRefusal(t: Transfers, blockSize: int, msg: string): Refusal =
  if t.quotaFull(blockSize):
    refusal(StorageFailureCodeKind.Quota_exceeded, "the store's quota is full")
  else:
    failed("the upload could not be stored: " & msg)

# Progress ----------------------------------------------------------------------------

func progress(publish: PublishProgress, total: Opt[uint64]): Progress =
  Progress(publish: publish, total: total, lastPercent: -1)

proc due(p: Progress, bytes: uint64): bool =
  ## [plan §3.6] At most once per percent (with a total) and ten per second.
  if p.publish.isNil:
    return false
  let now = Moment.now()
  if p.sent and now - p.lastAt < ProgressGap:
    return false
  if p.total.isSome:
    let t = p.total.get
    let percent =
      if t == 0:
        100
      else:
        int(min(bytes, t) * 100 div t)
    if percent <= p.lastPercent:
      return false
    p.lastPercent = percent
  elif p.sent and bytes == p.lastBytes:
    return false
  p.lastBytes = bytes
  p.lastAt = now
  p.sent = true
  true

proc report(p: Progress, bytes: uint64) {.async: (raises: []).} =
  ## A total caps the count: storage pads an upload's last block, so the bytes it
  ## stored can pass the bytes it took.
  let b =
    if p.total.isSome:
      min(bytes, p.total.get)
    else:
      bytes
  if p.due(b):
    await p.publish(b, p.total)

# The registry ------------------------------------------------------------------------

proc sweep(t: Transfers) {.async: (raises: []).}

proc new*(
    T: type Transfers, node: StorageNodeRef, repo: RepoStore, settings: ModuleSettings
): Transfers =
  ## One per running inner node: `drain` or `close` ends it before the node stops.
  result = Transfers(
    node: node,
    repo: repo,
    settings: settings,
    allEnded: Future[void].Raising([CancelledError]).init("transfers.allEnded"),
    allLeft: Future[void].Raising([CancelledError]).init("transfers.allLeft"),
  )
  result.sweeper = result.sweep()

proc acceptsNew*(t: Transfers): Result[void, Refusal] =
  ## [plan §3.8, step 1] A new transfer during a stop answers `stopping`.
  if t.closed or t.stopping:
    return err(stoppingNow())
  ok()

proc isStopping*(t: Transfers): bool =
  t.closed or t.stopping

proc isClosed*(t: Transfers): bool =
  ## The stop's or destroy's cancellations have begun.
  t.closed

proc enter(t: Transfers) =
  inc t.active

proc exit(t: Transfers) =
  dec t.active
  if t.closed and t.active == 0 and not t.allLeft.finished:
    t.allLeft.complete()

proc release(t: Transfers, draining: bool, byStop: bool) =
  ## Counts a transfer that ended. During the drain one that ends by itself is
  ## `drained`; the stop's cancellations are `cancelled`.
  if byStop:
    inc t.counts.cancelled
  elif draining:
    inc t.counts.drained
  if draining:
    dec t.holding
    if t.holding == 0 and not t.allEnded.finished:
      t.allEnded.complete()

proc newSessionId(): Result[string, Refusal] =
  ## [plan §3.6] 128 random bits, as hex.
  var bytes: array[16, byte]
  if not urandom(bytes):
    return err(failed("no random bytes for a session id"))
  const digits = "0123456789abcdef"
  var id = newString(32)
  for i, b in bytes:
    id[2 * i] = digits[int(b shr 4)]
    id[2 * i + 1] = digits[int(b and 0x0f)]
  ok(id)

proc admit(t: Transfers, owner: CallerKey): Result[string, Refusal] =
  ## The session bounds, then a fresh id.
  if t.sessions.len >= MaxSessions:
    return err(refusal(StorageFailureCodeKind.Session_limit, "256 sessions are open"))
  if t.perCaller.getOrDefault(owner, 0) >= MaxSessionsPerCaller:
    return err(
      refusal(StorageFailureCodeKind.Session_limit, "this caller has 16 sessions open")
    )
  for _ in 0 ..< 4:
    let id = ?newSessionId()
    if id notin t.sessions:
      return ok(id)
  err(failed("no fresh session id"))

proc register(t: Transfers, s: Session) =
  s.lastUse = Moment.now()
  t.sessions[s.id] = s
  t.perCaller.mgetOrPut(s.owner, 0) += 1

proc forget(t: Transfers, s: Session, byStop: bool, reason = "") =
  ## Drops `s` from the table, once. Its resources go in `teardown`.
  if s.closed:
    return
  s.closed = true
  s.closedBy = reason
  t.sessions.del(s.id)
  t.perCaller.withValue(s.owner, n):
    dec n[]
    if n[] <= 0:
      t.perCaller.del(s.owner)
  t.release(s.draining, byStop)

proc teardown(s: Session) {.async: (raises: []).} =
  ## Ends what a session holds: an upload's store and stream, a download's read and
  ## stream. A stopped upload leaves no manifest; its blocks expire by TTL.
  if s of UploadSession:
    let u = UploadSession(s)
    if not u.store.isNil and not u.store.finished:
      await u.store.cancelAndWait()
    await u.stream.close()
  elif s of DownloadSession:
    let d = DownloadSession(s)
    if not d.pending.isNil and not d.pending.finished:
      await d.pending.cancelAndWait()
    if not d.reader.isNil:
      await d.reader.close()

proc endSession(
    t: Transfers, s: Session, byStop: bool, reason = ""
) {.async: (raises: []).} =
  t.forget(s, byStop, reason)
  await s.teardown()

proc callEnded(t: Transfers, s: Session) {.async: (raises: []).} =
  ## [plan §3.8, step 2] A session the drain holds ends once its call in flight does,
  ## as `drained`.
  if s.draining and not s.closed:
    await t.endSession(s, byStop = false, "storage.stop ended the session")

proc lookup(t: Transfers, owner: CallerKey, id: string): Result[Session, Refusal] =
  ## [plan §3.6] Another caller's session answers as one that does not exist.
  t.sessions.withValue(id, s):
    if s[].owner == owner:
      return ok(s[])
  err(sessionUnknown())

proc sweep(t: Transfers) {.async: (raises: []).} =
  ## [plan §3.6] A session idle for `SessionIdle` ends.
  try:
    while true:
      await sleepAsync(SweepEvery)
      let now = Moment.now()
      var idle: seq[Session]
      for s in t.sessions.values:
        if not s.busy and now - s.lastUse >= SessionIdle:
          idle.add s
      for s in idle:
        await t.endSession(s, byStop = false)
  except CancelledError:
    discard

proc track*(t: Transfers, fut: FutureBase) =
  ## A delayed operation's own future, cancelled and joined when the node stops.
  t.ops.add fut

proc untrack*(t: Transfers, fut: FutureBase) =
  for i in countdown(t.ops.high, 0):
    if t.ops[i] == fut:
      t.ops.del(i)
      return

# Opening an object -------------------------------------------------------------------

proc lookupBound*(t: Transfers, transport: DownloadTransport): Duration =
  if transport == DownloadTransport.Mix:
    t.settings.fetch.privateLookupTimeout
  else:
    t.settings.fetch.lookupTimeout

proc readBound(t: Transfers, private: bool): Duration =
  ## [IMPL] a session's or a file download's wait for its next bytes: as a
  ## `lcn.storage_fetch` read's (plan §3.5), `read_timeout_ms`, or over mix the private
  ## lookup bound plus it.
  if private:
    t.settings.fetch.privateLookupTimeout + t.settings.fetch.readTimeout
  else:
    t.settings.fetch.readTimeout

proc localManifest(
    t: Transfers, cid: Cid
): Future[Result[Manifest, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[Manifest, Refusal]
  let blk = (await t.repo.getBlock(cid)).valueOr:
    if error of BlockNotFoundError:
      return R.err(
        refusal(StorageFailureCodeKind.Not_found, "the store does not hold the object")
      )
    return R.err(failed("the store could not be read"))
  let m = Manifest.decode(blk).valueOr:
    return R.err(
      refusal(
        StorageFailureCodeKind.Unavailable, "the object's manifest does not decode"
      )
    )
  R.ok(m)

func advertiseFor*(transport: DownloadTransport): bool =
  ## [IMPL] A manifest a download stores is advertised as storage's default has it,
  ## except over mix: announcing it would tell the network who fetched it.
  transport == DownloadTransport.Direct

proc openObject(
    t: Transfers, cid: Cid, local: bool, transport: DownloadTransport
): Future[Result[Opened, Refusal]] {.async: (raises: [CancelledError]).} =
  ## storage's `retrieve`, with the manifest lookup bounded by the module. A manifest
  ## CID names a dataset: without `local` its manifest is fetched first, then the
  ## stream fetches the blocks the store lacks. With `local` the store must hold the
  ## manifest and blocks locally (storage v0.6.0 passes `fetchLocal = local`). Any other
  ## CID is one block, which the store must hold: it is read whole, not streamed.
  type R = Result[Opened, Refusal]
  if not isManifestCid(cid):
    if transport == DownloadTransport.Mix:
      return R.err(
        refusal(
          StorageFailureCodeKind.Unavailable, "a private download needs a manifest CID"
        )
      )
    let blk = (await t.repo.getBlock(cid)).valueOr:
      if error of BlockNotFoundError:
        return R.err(
          refusal(StorageFailureCodeKind.Not_found, "the store does not hold the block")
        )
      return R.err(failed("the store could not be read"))
    let data = blk.data[]
    return R.ok(Opened(data: data, size: uint64(data.len)))
  if not local:
    discard ?(
      await t.node.boundedManifest(
        cid, advertiseFor(transport), transport, t.lookupBound(transport)
      )
    )
  let m = ?(await t.localManifest(cid))
  let reader = (
    await t.node.retrieve(
      cid, local = local, advertise = advertiseFor(transport), transport = transport
    )
  ).valueOr:
    if error of BlockNotFoundError:
      return R.err(
        refusal(StorageFailureCodeKind.Not_found, "the store does not hold the object")
      )
    return R.err(
      refusal(StorageFailureCodeKind.Unavailable, "the object could not be opened")
    )
  R.ok(Opened(reader: reader, size: uint64(m.datasetSize), hasTotal: true))

proc boundedRead(
    reader: LPStream, buf: ptr byte, len: int, bound: Duration
): Future[Result[int, Refusal]] {.async: (raises: [CancelledError]).} =
  ## One `readOnce`, cancelled at `bound` (`timed-out`): for a file download, which
  ## ends on any failure, so a lost read loses nothing.
  type R = Result[int, Refusal]
  let read = reader.readOnce(buf, len)
  let timer = sleepAsync(bound)
  try:
    discard await race(FutureBase(read), FutureBase(timer))
  except CancelledError as exc:
    timer.cancelSoon()
    await noCancel read.cancelAndWait()
    raise exc
  timer.cancelSoon()
  if not read.finished:
    await noCancel read.cancelAndWait()
    return R.err(
      refusal(
        StorageFailureCodeKind.Timed_out, "no bytes arrived within the read bound"
      )
    )
  try:
    R.ok(await read)
  except LPStreamEOFError:
    R.ok(0)
  except LPStreamError:
    R.err(refusal(StorageFailureCodeKind.Unavailable, "the object could not be read"))

# Uploads -----------------------------------------------------------------------------

proc toOption(v: Opt[string]): ?string =
  if v.isSome:
    some(v.get)
  else:
    string.none

proc startStore(
    t: Transfers,
    stream: BufferStream,
    filename, mimetype: Opt[string],
    blockSize: int,
    advertise: bool,
    stored: Counter,
): Future[?!Cid] =
  let onBlockStored = proc(chunk: seq[byte]) {.gcsafe, raises: [].} =
    stored.bytes += uint64(chunk.len)
  t.node.store(
    LPStream(stream),
    toOption(filename),
    toOption(mimetype),
    NBytes(blockSize),
    onBlockStored,
    advertise,
  )

proc storeResult(
    t: Transfers, store: Future[?!Cid], blockSize: int
): Result[Cid, Refusal] =
  ## A finished store's outcome.
  if store.cancelled:
    return err(failed("the upload was cancelled"))
  if store.failed:
    return err(t.storeRefusal(blockSize, store.error.msg))
  let r =
    try:
      store.read()
    except CatchableError as e:
      return err(t.storeRefusal(blockSize, e.msg))
  let cid = r.valueOr:
    return err(t.storeRefusal(blockSize, error.msg))
  ok(cid)

proc awaitStore(
    store: Future[?!Cid], stored: Counter, p: Progress
) {.async: (raises: [CancelledError]).} =
  ## Waits for the store to finish, sending progress as its blocks are stored.
  while not store.finished:
    let tick = sleepAsync(ProgressGap)
    try:
      discard await race(FutureBase(store), FutureBase(tick))
    finally:
      tick.cancelSoon()
    await p.report(stored.bytes)

proc uploadInit*(
    t: Transfers,
    owner: CallerKey,
    filename, mimetype: Opt[string],
    chunkSize: Opt[uint32],
    advertise: bool,
): Result[string, Refusal] =
  ## `upload_init`: a session whose chunks storage's `store` takes as they come.
  ?t.acceptsNew()
  let blockSize = ?checkBlockSize(chunkSize)
  let id = ?t.admit(owner)
  let stream = BufferStream.new(timeout = ZeroDuration)
    # no idle close: the module's own idle rule ends a session
  let stored = Counter()
  let s = UploadSession(
    id: id, owner: owner, stream: stream, blockSize: blockSize, stored: stored
  )
  s.store = t.startStore(stream, filename, mimetype, blockSize, advertise, stored)
  t.register(s)
  ok(id)

proc uploadChunk*(
    t: Transfers, owner: CallerKey, id: string, data: seq[byte]
): Future[Result[uint64, Refusal]] {.async: (raises: []).} =
  ## `upload_chunk`: the answer is the bytes the session has taken so far. It returns
  ## once the stream takes the chunk, so at most one chunk waits in the session.
  type R = Result[uint64, Refusal]
  let s = ?t.lookup(owner, id)
  if not (s of UploadSession):
    return R.err(sessionUnknown())
  let u = UploadSession(s)
  if u.busy:
    return R.err(sessionBusy())
  if u.store.finished:
    let outcome = t.storeResult(u.store, u.blockSize)
    await t.endSession(u, byStop = false)
    if outcome.isErr:
      return R.err(outcome.error)
    return R.err(failed("the upload ended"))
  u.busy = true
  t.enter()
  try:
    try:
      await u.stream.pushData(data)
    except CancelledError:
      # A push cancelled while it waited added nothing: the session goes on.
      return R.err(cancelledCall())
    except LPStreamError:
      discard # the store ended and closed the stream: its outcome says why
    if u.closed:
      return R.err(u.ended())
    if u.store.finished:
      let outcome = t.storeResult(u.store, u.blockSize)
      await t.endSession(u, byStop = false)
      if outcome.isErr:
        return R.err(outcome.error)
      return R.err(failed("the upload ended"))
    u.accepted += uint64(data.len)
    return R.ok(u.accepted)
  finally:
    u.busy = false
    u.lastUse = Moment.now()
    await t.callEnded(u)
    t.exit()

proc uploadFinalize*(
    t: Transfers, owner: CallerKey, id: string, publish: PublishProgress
): Future[Result[Cid, Refusal]] {.async: (raises: []).} =
  ## `upload_finalize`: the end of the data, then the tree and the manifest. Progress
  ## counts the bytes stored against the bytes the session took.
  type R = Result[Cid, Refusal]
  let s = ?t.lookup(owner, id)
  if not (s of UploadSession):
    return R.err(sessionUnknown())
  let u = UploadSession(s)
  if u.busy:
    return R.err(sessionBusy())
  u.busy = true
  t.enter()
  defer:
    u.busy = false
    t.exit()
  let p = progress(publish, Opt.some(u.accepted))
  try:
    try:
      await u.stream.pushEof()
    except LPStreamError:
      discard # the store ended and closed the stream: its outcome says why
    await awaitStore(u.store, u.stored, p)
  except CancelledError:
    await t.endSession(u, byStop = false)
    return R.err(cancelledCall())
  if u.closed:
    return R.err(u.ended())
  let outcome = t.storeResult(u.store, u.blockSize)
  await t.endSession(u, byStop = false)
  outcome

proc uploadCancel*(
    t: Transfers, owner: CallerKey, id: string
): Future[Result[void, Refusal]] {.async: (raises: []).} =
  type R = Result[void, Refusal]
  let s = ?t.lookup(owner, id)
  if not (s of UploadSession):
    return R.err(sessionUnknown())
  await t.endSession(s, byStop = false, "upload_cancel ended the session")
  R.ok()

proc fileTransfer(t: Transfers): FileTransfer =
  result = FileTransfer()
  t.files.add result
  t.enter()

proc finish(t: Transfers, f: FileTransfer) =
  for i in countdown(t.files.high, 0):
    if t.files[i] == f:
      t.files.del(i)
      t.release(f.draining, byStop = f.stopReason.len > 0)
      t.exit()
      return

proc guessMimetype(path: string): Opt[string] =
  ## As libstorage's upload: from the file's extension.
  let ext = splitFile(path).ext
  if ext.len < 2:
    return Opt.none(string)
  let m =
    try:
      newMimetypes().getMimetype(ext[1 .. ^1], "")
    except CatchableError:
      ""
  if m.len in 1 .. 255:
    Opt.some(m)
  else:
    Opt.none(string)

proc uploadFileWork(
    t: Transfers,
    f: File,
    real: string,
    size: uint64,
    blockSize: int,
    advertise: bool,
    publish: PublishProgress,
): Future[Result[Cid, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[Cid, Refusal]
  let stream = BufferStream.new(timeout = ZeroDuration)
  let stored = Counter()
  let name = extractFilename(real)
  let store = t.startStore(
    stream,
    if name.len in 1 .. 255:
      Opt.some(name)
    else:
      Opt.none(string),
    guessMimetype(real),
    blockSize,
    advertise,
    stored,
  )
  let p = progress(publish, Opt.some(size))
  try:
    var buf = newSeq[byte](blockSize)
    while not store.finished:
      let n =
        try:
          f.readBuffer(addr buf[0], blockSize)
        except IOError:
          return R.err(
            refusal(
              StorageFailureCodeKind.Path_unavailable, "the file could not be read"
            )
          )
      if n == 0:
        break
      try:
        await stream.pushData(buf[0 ..< n])
      except LPStreamError:
        break # the store ended: its outcome says why
      await p.report(stored.bytes)
    try:
      await stream.pushEof()
    except LPStreamError:
      discard
    await awaitStore(store, stored, p)
    t.storeResult(store, blockSize)
  finally:
    if not store.finished:
      await noCancel store.cancelAndWait()
    await noCancel stream.close()

proc uploadFile*(
    t: Transfers,
    path: string,
    chunkSize: Opt[uint32],
    advertise: bool,
    publish: PublishProgress,
): Future[Result[Cid, Refusal]] {.async: (raises: []).} =
  ## `upload_file` (G99): a file inside `files.import_roots`, uploaded whole.
  type R = Result[Cid, Refusal]
  ?t.acceptsNew()
  let blockSize = ?checkBlockSize(chunkSize)
  let real = checkImport(path, t.settings.importRoots).valueOr:
    return R.err(pathRefusal(error))
  let f = openForRead(real).valueOr:
    return R.err(pathRefusal(error))
  defer:
    f.close()
  let size =
    try:
      uint64(f.getFileSize())
    except IOError:
      return R.err(
        refusal(StorageFailureCodeKind.Path_unavailable, "the file could not be read")
      )
  let ft = t.fileTransfer()
  defer:
    t.finish(ft)
  let work = t.uploadFileWork(f, real, size, blockSize, advertise, publish)
  ft.work = work
  try:
    return await work
  except CancelledError:
    if ft.stopReason.len > 0:
      return R.err(refusal(StorageFailureCodeKind.Stopping, ft.stopReason))
    return R.err(cancelledCall())

# Downloads ---------------------------------------------------------------------------

proc downloadInit*(
    t: Transfers, owner: CallerKey, cid: Cid, local: bool, transport: DownloadTransport
): Future[Result[tuple[id: string, size: uint64], Refusal]] {.async: (raises: []).} =
  ## `download_init`: a session over storage's stream of the object, which the caller
  ## pulls with `download_chunk`.
  type R = Result[tuple[id: string, size: uint64], Refusal]
  ?t.acceptsNew()
  discard ?t.admit(owner)
  let opening = t.openObject(cid, local, transport)
  t.track(FutureBase(opening))
  var opened: Result[Opened, Refusal]
  try:
    opened = await opening
  except CancelledError:
    return R.err(
      if t.closed:
        stoppingNow()
      else:
        cancelledCall()
    )
  finally:
    t.untrack(FutureBase(opening))
  var o = ?opened
  if t.stopping or t.closed:
    if not o.reader.isNil:
      await noCancel o.reader.close()
    return R.err(stoppingNow())
  let id = t.admit(owner).valueOr:
    if not o.reader.isNil:
      await noCancel o.reader.close()
    return R.err(error)
  let s = DownloadSession(
    id: id,
    owner: owner,
    reader: o.reader,
    size: o.size,
    private: transport == DownloadTransport.Mix,
  )
  if o.reader.isNil:
    s.leftover = move o.data
  else:
    s.buf = newSeq[byte](MaxChunk)
  t.register(s)
  R.ok((id: id, size: o.size))

proc downloadChunk*(
    t: Transfers, owner: CallerKey, id: string, max: Opt[uint32]
): Future[Result[tuple[data: seq[byte], eof: bool], Refusal]] {.async: (raises: []).} =
  ## `download_chunk`: up to `max` bytes, waiting for them while blocks arrive. At its
  ## bound it answers `timed-out` and keeps the read; at `eof` the session ends.
  type R = Result[tuple[data: seq[byte], eof: bool], Refusal]
  let s = ?t.lookup(owner, id)
  if not (s of DownloadSession):
    return R.err(sessionUnknown())
  let d = DownloadSession(s)
  if d.busy:
    return R.err(sessionBusy())
  let want = int(clamp(max.get(uint32(MaxChunk)), 1'u32, uint32(MaxChunk)))
  d.busy = true
  t.enter()
  try:
    if d.leftover.len == 0 and not d.reader.isNil:
      if d.pending.isNil:
        if d.reader.atEof:
          await t.endSession(d, byStop = false)
          return R.ok((data: newSeq[byte](), eof: true))
        d.pending = d.reader.readOnce(addr d.buf[0], want)
      let timer = sleepAsync(t.readBound(d.private))
      try:
        discard await race(FutureBase(d.pending), FutureBase(timer))
      except CancelledError:
        timer.cancelSoon()
        return R.err(cancelledCall())
      timer.cancelSoon()
      if d.closed:
        return R.err(d.ended())
      if not d.pending.finished:
        return R.err(
          refusal(
            StorageFailureCodeKind.Timed_out,
            "no bytes arrived within the read bound; the read goes on",
          )
        )
      let read = d.pending
      d.pending = nil
      let n =
        try:
          await read
        except CancelledError:
          return R.err(d.ended())
        except LPStreamEOFError:
          0
        except LPStreamError:
          await t.endSession(d, byStop = false)
          return R.err(
            refusal(StorageFailureCodeKind.Unavailable, "the object could not be read")
          )
      d.leftover = d.buf[0 ..< n]

    let take = min(want, d.leftover.len)
    var data = d.leftover[0 ..< take]
    d.leftover = d.leftover[take .. ^1]
    let eof =
      d.leftover.len == 0 and (d.reader.isNil or data.len == 0 or d.reader.atEof)
    if eof:
      await t.endSession(d, byStop = false)
    return R.ok((data: move data, eof: eof))
  finally:
    d.busy = false
    d.lastUse = Moment.now()
    await t.callEnded(d)
    t.exit()

proc downloadCancel*(
    t: Transfers, owner: CallerKey, id: string
): Future[Result[void, Refusal]] {.async: (raises: []).} =
  type R = Result[void, Refusal]
  let s = ?t.lookup(owner, id)
  if not (s of DownloadSession):
    return R.err(sessionUnknown())
  await t.endSession(s, byStop = false, "download_cancel ended the session")
  R.ok()

proc writeAll(f: File, data: openArray[byte]): Result[void, Refusal] =
  if data.len == 0:
    return ok()
  try:
    if f.writeBuffer(unsafeAddr data[0], data.len) != data.len:
      return err(
        refusal(
          StorageFailureCodeKind.Path_unavailable, "the target could not be written"
        )
      )
  except IOError:
    return err(
      refusal(
        StorageFailureCodeKind.Path_unavailable, "the target could not be written"
      )
    )
  ok()

proc downloadFileWork(
    t: Transfers,
    cid: Cid,
    target: string,
    local: bool,
    transport: DownloadTransport,
    readSize: int,
    publish: PublishProgress,
): Future[Result[uint64, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[uint64, Refusal]
  let o = ?(await t.openObject(cid, local, transport))
  var f: File
  var created = false
  var complete = false
  try:
    f = createExclusive(target).valueOr:
      return R.err(pathRefusal(error))
    created = true
    let p = progress(
      publish,
      if o.hasTotal:
        Opt.some(o.size)
      else:
        Opt.none(uint64),
    )
    var written = 0'u64
    if o.reader.isNil:
      ?f.writeAll(o.data)
      written = uint64(o.data.len)
      await p.report(written)
    else:
      var buf = newSeq[byte](readSize)
      let bound = t.readBound(transport == DownloadTransport.Mix)
      while not o.reader.atEof:
        let n = ?(await boundedRead(o.reader, addr buf[0], readSize, bound))
        if n == 0:
          break
        ?f.writeAll(buf.toOpenArray(0, n - 1))
        written += uint64(n)
        await p.report(written)
    try:
      f.flushFile()
    except IOError:
      return R.err(
        refusal(
          StorageFailureCodeKind.Path_unavailable, "the target could not be written"
        )
      )
    complete = true
    R.ok(written)
  finally:
    if created:
      f.close()
      if not complete:
        try:
          removeFile(target)
        except OSError:
          discard
    if not o.reader.isNil:
      await noCancel o.reader.close()

proc downloadToFile*(
    t: Transfers,
    cid: Cid,
    path: string,
    local: bool,
    transport: DownloadTransport,
    chunkSize: Opt[uint32],
    publish: PublishProgress,
): Future[Result[uint64, Refusal]] {.async: (raises: []).} =
  ## `download_to_file` (G99): a new file inside `files.export_roots`, created
  ## exclusively and written by the module. A download that fails or is cancelled
  ## removes the file it created.
  type R = Result[uint64, Refusal]
  ?t.acceptsNew()
  let target = checkExport(path, t.settings.exportRoots).valueOr:
    return R.err(pathRefusal(error))
  let readSize = int(
    clamp(
      chunkSize.get(uint32(DefaultBlockSize)), uint32(MinReadSize), uint32(MaxChunk)
    )
  )
  let ft = t.fileTransfer()
  defer:
    t.finish(ft)
  let work = t.downloadFileWork(cid, target, local, transport, readSize, publish)
  ft.work = work
  try:
    return await work
  except CancelledError:
    if ft.stopReason.len > 0:
      return R.err(refusal(StorageFailureCodeKind.Stopping, ft.stopReason))
    return R.err(cancelledCall())

# The stop and destroy ----------------------------------------------------------------

proc cancelRest(t: Transfers, reason: string): Future[void].Raising([])

proc waitLeft(t: Transfers) {.async: (raises: []).} =
  if t.active == 0:
    return
  let timer = sleepAsync(CloseWait)
  try:
    discard await race(FutureBase(t.allLeft), FutureBase(timer))
  except CancelledError:
    discard
  timer.cancelSoon()

proc drain*(
    t: Transfers, budget: Duration
): Future[StopCounts] {.async: (raises: []).} =
  ## [plan §3.8, steps 1-3] New transfers answer `stopping`. Idle sessions end at once;
  ## file transfers and sessions with a call in flight get `budget` to finish, and the
  ## rest are cancelled. Then the delayed operations are cancelled, and every future
  ## joined.
  t.stopping = true
  var idle: seq[Session]
  for s in t.sessions.values:
    if s.busy:
      s.draining = true
      inc t.holding
    else:
      idle.add s
  for f in t.files:
    f.draining = true
    inc t.holding
  for s in idle:
    await t.endSession(s, byStop = true, "storage.stop ended the session")
  if t.holding > 0:
    let timer = sleepAsync(budget)
    try:
      discard await race(FutureBase(t.allEnded), FutureBase(timer))
    except CancelledError:
      discard
    timer.cancelSoon()
  await t.cancelRest("storage.stop cancelled the transfer")
  t.counts

proc close*(t: Transfers) {.async: (raises: []).} =
  ## [plan §3.8, destroy's step 1] Every transfer and operation cancelled at once and
  ## joined.
  t.stopping = true
  await t.cancelRest("storage_module is stopping")

proc cancelRestOnce(t: Transfers, reason: string) {.async: (raises: []).} =
  if not t.sweeper.isNil and not t.sweeper.finished:
    await t.sweeper.cancelAndWait()
  var sessions: seq[Session]
  for s in t.sessions.values:
    sessions.add s
  for s in sessions:
    await t.endSession(s, byStop = true, reason)
  var works: seq[FutureBase]
  for f in t.files:
    f.stopReason = reason
    if not f.work.isNil and not f.work.finished:
      works.add FutureBase(f.work.cancelAndWait())
  let ops = t.ops
  t.ops.setLen(0)
  for op in ops:
    if not op.finished:
      works.add FutureBase(op.cancelAndWait())
  await noCancel allFutures(works)
  await t.waitLeft()

proc cancelRest(t: Transfers, reason: string): Future[void].Raising([]) =
  ## Once: a stop's drain and a destroy that meets it join the same cancellations.
  if t.closing.isNil:
    t.closed = true
    t.closing = t.cancelRestOnce(reason)
  noCancel(t.closing)

{.pop.}
