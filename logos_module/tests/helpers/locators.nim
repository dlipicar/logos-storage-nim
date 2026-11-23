## `lcn.storage_fetch` locators for the module's tests (plan §3.5, G5): the binary form
## of a manifest CID, and CIDs that are not one.

import pkg/libp2p/cid
import pkg/libp2p/multicodec
import pkg/libp2p/multihash
import pkg/questionable/results

import pkg/storage/storagetypes

proc cidOver(data: openArray[byte], codec: MultiCodec): Cid =
  let mh = MultiHash.digest("sha2-256", data).get
  Cid.init(CIDv1, codec, mh).get

proc blockCid*(data: openArray[byte]): Cid =
  ## The CID storage gives a block of `data` (CIDv1, sha2-256): an upload's last block
  ## is padded to the block size first.
  cidOver(data, BlockCodec)

proc absentManifestCid*(seed: string): Cid =
  ## A well-formed manifest CID whose bytes nobody holds.
  cidOver(cast[seq[byte]]("n4.3 absent " & seed), ManifestCodec)

proc locatorOf*(cid: Cid): seq[byte] =
  cid.data.buffer

proc absentLocator*(seed = "a"): seq[byte] =
  locatorOf(absentManifestCid(seed))

proc blockLocator*(): seq[byte] =
  ## A block CID: a CID, but not a manifest's.
  locatorOf(cidOver(cast[seq[byte]]("n4.3 a block"), BlockCodec))
