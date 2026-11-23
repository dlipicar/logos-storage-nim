## storage_module's store methods (plan §3.5, §3.6; G425, G100): `exists`, `fetch` and
## its status, `remove`, `manifests`, the advertise state, `download_manifest` and
## `connect`. The delayed ones run under `Transfers`' tracking, so `storage.stop` and
## destroy cancel and join them.
##
## One per running inner node. It imports no SDK module: storage_module maps the results
## to the contract's arms. Everything runs on the module thread (plan §3.2).

{.push raises: [], gcsafe.}

import std/[algorithm, options, tables]

import pkg/chronos
import pkg/libp2p/cid
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
import pkg/questionable
import pkg/questionable/results

import pkg/storage/manifest
import pkg/storage/node
import pkg/storage/stores/repostore
import pkg/storage/blockexchange/engine/engine
import pkg/storage/blockexchange/engine/downloadmanager
from pkg/storage/stores/blockstore import BlockNotFoundError

import ./config
import ./fetchserve
import ./refusal
import ./transfers

const
  MaxFinishedFetches = 256
    ## [IMPL] the finished `storage.fetch` records kept for `fetch_status`
  DefaultManifestsLimit* = 256'u16
  MaxManifestsLimit* = 1024'u16

type
  FetchRecord = ref object
    id: uint64
    manifestCid: Cid
    tree: Cid
    total: uint64
    download: ActiveDownload ## nil when it had finished before the module saw it

  FetchStatus* = object
    blocksDone*, blocksTotal*: uint64
    done*: bool

  RemovedKind* {.pure.} = enum
    blockOnly
    dataset

  ManifestEntry* = object
    cid*, treeCid*: string
    datasetSize*: uint64
    filename*, mimetype*: Opt[string]

  ManifestPage* = object
    entries*: seq[ManifestEntry]
    next*: Opt[string]

  ManifestInfo* = object
    treeCid*: string
    datasetSize*: uint64
    blockSize*: uint32
    filename*, mimetype*: Opt[string]

  DataOps* = ref object
    node: StorageNodeRef
    repo: RepoStore
    settings: ModuleSettings
    fetch: FetchServer
    transfers: Transfers
    fetches: Table[uint64, FetchRecord]
    finished: seq[uint64] ## finished records, oldest first

  ManifestCollector = ref object
    found: seq[tuple[text: string, m: Manifest]]

proc new*(
    T: type DataOps,
    node: StorageNodeRef,
    repo: RepoStore,
    settings: ModuleSettings,
    fetch: FetchServer,
    transfers: Transfers,
): DataOps =
  DataOps(
    node: node, repo: repo, settings: settings, fetch: fetch, transfers: transfers
  )

func shortText(v: ?string): Opt[string] =
  ## A manifest's filename or mimetype as the contract carries it, `tstr .size (1..255)`.
  if v.isSome and v.get.len in 1 .. 255:
    Opt.some(v.get)
  else:
    Opt.none(string)

func notManifest(what: string): Refusal =
  refusal(StorageFailureCodeKind.Invalid_cid, what & " needs a manifest CID")

proc cancelled(d: DataOps): Refusal =
  if d.transfers.isClosed:
    stoppingNow()
  else:
    failed("the call was cancelled")

proc localManifest(
    d: DataOps, cid: Cid
): Future[Result[Manifest, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[Manifest, Refusal]
  let blk = (await d.repo.getBlock(cid)).valueOr:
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

# exists ------------------------------------------------------------------------------

proc exists*(
    d: DataOps, cid: Cid
): Future[Result[bool, Refusal]] {.async: (raises: []).} =
  ## Whether the local store holds the block or manifest `cid`.
  try:
    ok(await d.node.hasLocalBlock(cid))
  except CancelledError:
    err(d.cancelled())

# fetch -------------------------------------------------------------------------------

proc keepFinished(d: DataOps) =
  ## Drops the oldest finished records beyond the bound.
  var i = 0
  while i < d.finished.len:
    let id = d.finished[i]
    d.fetches.withValue(id, rec):
      let f = rec[].download
      if not f.isNil and not f.completionFuture.finished:
        d.finished.delete(i)
        continue
    inc i
  while d.finished.len > MaxFinishedFetches:
    d.fetches.del(d.finished[0])
    d.finished.delete(0)

proc noteFinished(d: DataOps) =
  for id, rec in d.fetches:
    let f = rec.download
    if (f.isNil or f.completionFuture.finished) and id notin d.finished:
      d.finished.add id
  d.keepFinished()

proc fetchWork(
    d: DataOps, cid: Cid, transport: DownloadTransport
): Future[Result[uint64, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[uint64, Refusal]
  let m = ?(
    await d.node.boundedManifest(
      cid, advertiseFor(transport), transport, d.transfers.lookupBound(transport)
    )
  )
  if d.transfers.isStopping:
    return R.err(stoppingNow())
  let tree = m.treeCid
  # A download `lcn.storage_fetch` started is the operator's from now on (plan §3.5).
  d.fetch.claim(tree, transport)
  let md = ManifestDescriptor(manifest: m, manifestCid: cid)
  let id = (await d.node.startBackgroundDownload(md, transport = transport)).valueOr:
    return
      R.err(refusal(StorageFailureCodeKind.Unavailable, "the download could not start"))
  if id notin d.fetches:
    let running = d.node.engine.downloadManager.getDownload(id, tree)
    d.fetches[id] = FetchRecord(
      id: id,
      manifestCid: cid,
      tree: tree,
      total: uint64(m.blocksCount),
      download: if running.isSome: running.get else: nil,
    )
  d.noteFinished()
  R.ok(id)

proc fetchObject*(
    d: DataOps, cid: Cid, transport: DownloadTransport
): Future[Result[uint64, Refusal]] {.async: (raises: []).} =
  ## `storage.fetch`: the object's manifest (from the store, or looked up within the
  ## lookup bound), then storage's background download of it into the store. A
  ## download of the object that runs already, the module's own for a read included,
  ## gives its id.
  type R = Result[uint64, Refusal]
  if not isManifestCid(cid):
    return R.err(notManifest("storage.fetch"))
  ?d.transfers.acceptsNew()
  let work = d.fetchWork(cid, transport)
  d.transfers.track(FutureBase(work))
  try:
    return await work
  except CancelledError:
    return R.err(d.cancelled())
  finally:
    d.transfers.untrack(FutureBase(work))

proc record(d: DataOps, cid: Cid, id: uint64): Opt[FetchRecord] =
  d.fetches.withValue(id, rec):
    if rec[].manifestCid == cid:
      return Opt.some(rec[])
  Opt.none(FetchRecord)

proc fetchStatus*(d: DataOps, cid: Cid, id: uint64): Result[FetchStatus, Refusal] =
  ## [IMPL] From the module's own record: storage releases a background download once
  ## it completes, so its table forgets it.
  let rec = d.record(cid, id).valueOr:
    return err(refusal(StorageFailureCodeKind.Not_found, "no such download"))
  let f = rec.download
  if f.isNil:
    return ok(FetchStatus(blocksDone: rec.total, blocksTotal: rec.total, done: true))
  let p = f.ctx.progress()
  let total = if p.totalBlocks > 0: p.totalBlocks else: rec.total
  let done = f.completionFuture
  if done.finished:
    let succeeded =
      done.completed and (
        try:
          done.value.isOk
        except CatchableError:
          false
      )
    if succeeded:
      return ok(FetchStatus(blocksDone: total, blocksTotal: total, done: true))
    return err(
      failed(
        "the download ended without completing: " & $p.blocksCompleted & " of " & $total &
          " blocks"
      )
    )
  ok(FetchStatus(blocksDone: p.blocksCompleted, blocksTotal: total, done: false))

proc fetchCancel*(d: DataOps, cid: Cid, id: uint64) =
  ## Ends the operator's download; an unknown one is already gone.
  let rec = d.record(cid, id).valueOr:
    return
  discard d.node.cancelBackgroundDownload(id, rec.tree)
  d.fetches.del(id)
  let at = d.finished.find(id)
  if at >= 0:
    d.finished.delete(at)

# remove ------------------------------------------------------------------------------

proc operatorDownload(d: DataOps, tree: Cid): bool =
  ## [G425] A background download of `tree` that is not `lcn.storage_fetch`'s own
  ## unclaimed one: an operator's `storage.fetch`.
  let manager = d.node.engine.downloadManager
  for transport in DownloadTransport:
    let running = manager.getBackgroundDownload(tree, transport)
    if running.isSome and not d.fetch.ownsDownload(tree, transport, running.get.id):
      return true
  false

proc referenced(
    d: DataOps, cid: Cid
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Whether a dataset in the store references block `cid`.
  try:
    let count = await d.repo.blockRefCount(cid)
    count.isOk and count.get > 0
  except CancelledError as exc:
    raise exc
  except CatchableError:
    false

proc removeWork(
    d: DataOps, cid: Cid
): Future[Result[RemovedKind, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[RemovedKind, Refusal]
  if not isManifestCid(cid):
    if not (await d.node.hasLocalBlock(cid)):
      return R.err(
        refusal(StorageFailureCodeKind.Not_found, "the store does not hold the block")
      )
    let deleted =
      try:
        await d.node.delete(cid)
      except CancelledError as exc:
        raise exc
      except CatchableError as e:
        return R.err(failed("the block could not be removed: " & e.msg))
    if deleted.isErr:
      # Storage keeps a block that a dataset references, until it expires.
      if await d.referenced(cid):
        return R.err(
          refusal(
            StorageFailureCodeKind.Invalid_argument,
            "the block is part of a dataset: remove the dataset by its manifest CID",
          )
        )
      return R.err(failed("the block could not be removed: " & deleted.error.msg))
    return R.ok(RemovedKind.blockOnly)

  let m = ?(await d.localManifest(cid))
  if d.operatorDownload(m.treeCid):
    return R.err(
      refusal(
        StorageFailureCodeKind.Fetch_running,
        "a storage.fetch of the object runs: cancel it with storage.fetch_cancel first",
      )
    )
  discard d.fetch.endOwn(m.treeCid, "the object was removed")
  let deleted =
    try:
      await d.node.delete(cid)
    except CancelledError as exc:
      raise exc
    except CatchableError as e:
      return R.err(failed("the object could not be removed: " & e.msg))
  deleted.isOkOr:
    return R.err(failed("the object could not be removed: " & error.msg))
  R.ok(RemovedKind.dataset)

proc remove*(
    d: DataOps, cid: Cid
): Future[Result[RemovedKind, Refusal]] {.async: (raises: []).} =
  ## `storage.remove`: a manifest CID removes the dataset, any other CID one block. It
  ## first ends `lcn.storage_fetch`'s own unclaimed download of the object; while an
  ## operator's `storage.fetch` of it runs, it removes nothing (`fetch-running`).
  type R = Result[RemovedKind, Refusal]
  let work = d.removeWork(cid)
  d.transfers.track(FutureBase(work))
  try:
    return await work
  except CancelledError:
    return R.err(d.cancelled())
  finally:
    d.transfers.untrack(FutureBase(work))

# manifests ---------------------------------------------------------------------------

proc manifestsWork(
    d: DataOps, after: Opt[Cid], limit: int
): Future[Result[ManifestPage, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[ManifestPage, Refusal]
  let c = ManifestCollector()
  let onManifest = proc(cid: Cid, m: Manifest) {.gcsafe, raises: [].} =
    c.found.add((text: $cid, m: m))
  try:
    await d.node.iterateManifests(onManifest)
  except CancelledError as exc:
    raise exc
  except CatchableError as e:
    return R.err(failed("the manifests could not be listed: " & e.msg))
  c.found.sort(
    proc(a, b: tuple[text: string, m: Manifest]): int =
      cmp(a.text, b.text)
  )
  let from0 =
    if after.isSome:
      $after.get
    else:
      ""
  var page: ManifestPage
  var more = false
  for (text, m) in c.found:
    if from0.len > 0 and text <= from0:
      continue
    if page.entries.len >= limit:
      more = true
      break
    page.entries.add ManifestEntry(
      cid: text,
      treeCid: $m.treeCid,
      datasetSize: uint64(m.datasetSize),
      filename: shortText(m.filename),
      mimetype: shortText(m.mimetype),
    )
  if more:
    page.next = Opt.some(page.entries[^1].cid)
  R.ok(page)

proc manifests*(
    d: DataOps, after: Opt[Cid], limit: Opt[uint16]
): Future[Result[ManifestPage, Refusal]] {.async: (raises: []).} =
  ## `storage.manifests`, paged in CID text order: `next` is the `after` of the next
  ## page. [IMPL] `limit` is clamped to 1..1024.
  type R = Result[ManifestPage, Refusal]
  let n = int(clamp(limit.get(DefaultManifestsLimit), 1'u16, MaxManifestsLimit))
  let work = d.manifestsWork(after, n)
  d.transfers.track(FutureBase(work))
  try:
    return await work
  except CancelledError:
    return R.err(d.cancelled())
  finally:
    d.transfers.untrack(FutureBase(work))

# The advertise state -----------------------------------------------------------------

proc getAdvertise*(
    d: DataOps, cid: Cid
): Future[Result[bool, Refusal]] {.async: (raises: []).} =
  ## Whether the dataset is announced and served: storage's state, for a manifest the
  ## store holds (storage answers true for one it does not).
  type R = Result[bool, Refusal]
  if not isManifestCid(cid):
    return R.err(notManifest("the advertise state"))
  try:
    if not (await d.node.hasLocalBlock(cid)):
      return R.err(
        refusal(StorageFailureCodeKind.Not_found, "the store does not hold the object")
      )
    let advertised = (await d.node.isAdvertised(cid)).valueOr:
      return R.err(failed("the advertise state could not be read"))
    R.ok(advertised)
  except CancelledError:
    R.err(d.cancelled())

proc setAdvertise*(
    d: DataOps, cid: Cid, advertise: bool
): Future[Result[void, Refusal]] {.async: (raises: []).} =
  ## storage's `setAdvertise`. With `store.advertise_content` false the advertiser
  ## announces nothing, whatever the state.
  type R = Result[void, Refusal]
  if not isManifestCid(cid):
    return R.err(notManifest("the advertise state"))
  try:
    if not (await d.node.hasLocalBlock(cid)):
      return R.err(
        refusal(StorageFailureCodeKind.Not_found, "the store does not hold the object")
      )
    (await d.node.setAdvertise(cid, advertise)).isOkOr:
      return R.err(failed("the advertise state could not be set"))
    R.ok()
  except CancelledError:
    R.err(d.cancelled())

# download_manifest -------------------------------------------------------------------

proc downloadManifest*(
    d: DataOps, cid: Cid, transport: DownloadTransport
): Future[Result[ManifestInfo, Refusal]] {.async: (raises: []).} =
  ## The manifest, from the store or looked up within the lookup bound (and then
  ## stored).
  type R = Result[ManifestInfo, Refusal]
  if not isManifestCid(cid):
    return R.err(notManifest("download_manifest"))
  let work = d.node.boundedManifest(
    cid, advertiseFor(transport), transport, d.transfers.lookupBound(transport)
  )
  d.transfers.track(FutureBase(work))
  var found: Result[Manifest, Refusal]
  try:
    found = await work
  except CancelledError:
    return R.err(d.cancelled())
  finally:
    d.transfers.untrack(FutureBase(work))
  let m = ?found
  R.ok(
    ManifestInfo(
      treeCid: $m.treeCid,
      datasetSize: uint64(m.datasetSize),
      blockSize: uint32(m.blockSize),
      filename: shortText(m.filename),
      mimetype: shortText(m.mimetype),
    )
  )

# connect -----------------------------------------------------------------------------

proc connectWork(
    d: DataOps, peer: PeerId, given: seq[MultiAddress]
): Future[Result[void, Refusal]] {.async: (raises: [CancelledError]).} =
  type R = Result[void, Refusal]
  var addrs = given
  if addrs.len == 0:
    let found =
      try:
        await d.node.findPeer(peer)
      except CancelledError as exc:
        raise exc
      except CatchableError:
        return R.err(
          refusal(StorageFailureCodeKind.Unavailable, "the peer could not be looked up")
        )
    if found.isNone:
      return
        R.err(refusal(StorageFailureCodeKind.Unavailable, "the peer was not found"))
    for a in found.get.addresses:
      addrs.add a.address
  try:
    await d.node.connect(peer, addrs)
  except CancelledError as exc:
    raise exc
  except CatchableError:
    return R.err(
      refusal(StorageFailureCodeKind.Unavailable, "the peer could not be reached")
    )
  R.ok()

proc connect*(
    d: DataOps, peerText: string, addrTexts: seq[string]
): Future[Result[void, Refusal]] {.async: (raises: []).} =
  ## storage's `connect`; with no address, the peer is looked up first. [IMPL] The
  ## whole call is bounded by `fetch.lookup_timeout_ms`: `timed-out`.
  type R = Result[void, Refusal]
  let peer = PeerId.init(peerText).valueOr:
    return R.err(
      refusal(StorageFailureCodeKind.Invalid_argument, "peer_id is not a peer id")
    )
  var addrs: seq[MultiAddress]
  for text in addrTexts:
    let a = MultiAddress.init(text).valueOr:
      return R.err(
        refusal(
          StorageFailureCodeKind.Invalid_argument, "an address is not a multiaddress"
        )
      )
    addrs.add a
  let work = d.connectWork(peer, addrs)
  d.transfers.track(FutureBase(work))
  defer:
    d.transfers.untrack(FutureBase(work))
  let timer = sleepAsync(d.settings.fetch.lookupTimeout)
  try:
    discard await race(FutureBase(work), FutureBase(timer))
  except CancelledError:
    timer.cancelSoon()
    await noCancel work.cancelAndWait()
    return R.err(d.cancelled())
  timer.cancelSoon()
  if not work.finished:
    await noCancel work.cancelAndWait()
    return R.err(
      refusal(StorageFailureCodeKind.Timed_out, "the peer was not reached in time")
    )
  if work.cancelled:
    return R.err(d.cancelled())
  try:
    await work
  except CancelledError:
    R.err(d.cancelled())

{.pop.}
