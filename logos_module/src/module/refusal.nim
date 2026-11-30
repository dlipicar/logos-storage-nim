## The data methods' refusals and the pieces they share (plan §3.6; G425): a code of
## `storage.failure_code` with the module's own short text, a CID given as text, the
## transport a call asks for, and a lookup bounded by the module itself.

{.push raises: [], gcsafe.}

import pkg/chronos
import pkg/libp2p/cid
import pkg/libp2p/multicodec
import pkg/questionable/results

import pkg/storage/blocktype
import pkg/storage/discovery
import pkg/storage/manifest
import pkg/storage/node
import pkg/storage/blockexchange/engine/engine
from pkg/storage/stores/blockstore import BlockNotFoundError
from pkg/storage/downloadtransport import DownloadTransport

import ../../generated/storage_module_types

export storage_module_types, DownloadTransport

type Refusal* = object
  code*: StorageFailureCodeKind
  detail*: string

func refusal*(code: StorageFailureCodeKind, detail: string): Refusal =
  Refusal(code: code, detail: detail)

func failed*(detail: string): Refusal =
  refusal(StorageFailureCodeKind.Failed, detail)

func notStarted*(): Refusal =
  refusal(StorageFailureCodeKind.Not_started, "the node is stopped")

func stoppingNow*(): Refusal =
  refusal(StorageFailureCodeKind.Stopping, "storage.stop is draining the transfers")

proc parseCidText*(text: string): Result[Cid, Refusal] =
  ## [plan §3.6] A CID as text, checked by decoding.
  let cid = Cid.init(text).valueOr:
    return err(refusal(StorageFailureCodeKind.Invalid_cid, "the text is not a CID"))
  ok(cid)

proc isManifestCid*(cid: Cid): bool =
  let codec = cid.contentType().valueOr:
    return false
  codec == ManifestCodec

proc transportFor*(
    node: StorageNodeRef, private: bool
): Result[DownloadTransport, Refusal] =
  ## A call's transport (G147): Mix when it asks for privacy, checked before storage is
  ## called. Storage's own condition for a lookup over mix (`discovery.nim`, `find`): mix
  ## enabled and a DHT mix proxy configured; and the mix transport attached.
  if not private:
    return ok(DownloadTransport.Direct)
  if node.discovery.mixProto.isNil or node.discovery.mixPeerTransport.isNil or
      node.discovery.dhtMixProxies.len == 0 or
      node.engine.contextFor(DownloadTransport.Mix).isNil:
    return err(
      refusal(
        StorageFailureCodeKind.Mix_not_configured,
        "mix is not enabled on this node, or it has no DHT mix proxy",
      )
    )
  ok(DownloadTransport.Mix)

proc boundedManifest*(
    node: StorageNodeRef,
    cid: Cid,
    advertise: bool,
    transport: DownloadTransport,
    bound: Duration,
): Future[Result[Manifest, Refusal]] {.async: (raises: [CancelledError]).} =
  ## `fetchManifest`, from the store or the network, bounded by the module and
  ## cancelled at the bound: `timed-out`. Storage ends its own retries (10, 3 s apart)
  ## with `BlockNotFoundError`: `not-found`. Anything else (a block that does not
  ## decode as a manifest, a store that fails) is `unavailable`.
  type R = Result[Manifest, Refusal]
  let lookup = node.fetchManifest(cid, advertise = advertise, transport = transport)
  let timer = sleepAsync(bound)
  try:
    discard await race(FutureBase(lookup), FutureBase(timer))
  except CancelledError as exc:
    timer.cancelSoon()
    await noCancel lookup.cancelAndWait()
    raise exc
  timer.cancelSoon()
  if not lookup.finished:
    await noCancel lookup.cancelAndWait()
    return R.err(
      refusal(StorageFailureCodeKind.Timed_out, "the manifest was not found in time")
    )
  let fetched = await lookup # finished: no wait
  let m = fetched.valueOr:
    if error of BlockNotFoundError:
      return
        R.err(refusal(StorageFailureCodeKind.Not_found, "the object was not found"))
    return R.err(
      refusal(
        StorageFailureCodeKind.Unavailable,
        "the manifest could not be fetched or decoded",
      )
    )
  R.ok(m)

{.pop.}
