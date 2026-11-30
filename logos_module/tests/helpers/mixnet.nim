## A loopback mix network for test_module_mix (plan §7.1; S7; G147), as the N-4.1 spike
## ran it: every node's keys are made, and every pool written, before anything starts,
## at loopback ports chosen first. Storage takes a node's pool at its start, so a pool
## must list nodes that have not started yet.
##
## A node's libp2p key is kept in memory for a helper peer (`startPeer` takes it), or
## written as storage writes it (`setupKey`) for the module, which reads `<state>/key`.
## Its mix keys are always in `<data dir>/mix-identity`, where storage looks.

import std/[json, os]

import pkg/libp2p/crypto/crypto
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
import pkg/libp2p/signed_envelope
import pkg/libp2p_mix/[curve25519, mix_node]
import pkg/libp2p_mix_transport/address/parse
import pkg/questionable/results
import pkg/stew/[base64, byteutils]

import pkg/storage/rng
import pkg/storage/utils/keyutils
import pkg/storage/utils/mixidentity
import pkg/storage/utils/spr

import logos_sdk_common/cbor

type MixNode* = object
  dir*: string ## its data directory
  port*: int
  keyBytes*: seq[byte] ## its libp2p key, for `startPeer`
  peerId*: string
  multiaddr*: string
  mixPublicKey*: string ## hex
  libp2pPublicKey*: string ## hex
  spr*: string

proc mixNode*(dir: string, port: int, keyFile = false): MixNode =
  ## A node's identity at `port`, its keys made now. With `keyFile`, the libp2p key is
  ## written to `dir/key` as storage writes it.
  createDir(dir)
  setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
  let key =
    if keyFile:
      setupKey(dir / "key").tryGet()
    else:
      PrivateKey.random(Rng.instance().libp2pRng).tryGet()
  let (mixPub, _) = loadOrGenerateMixKeys(dir / "mix-identity").tryGet()
  let pid = PeerId.init(key).tryGet()
  let address = MultiAddress.init("/ip4/127.0.0.1/tcp/" & $port).tryGet()
  let pubKey = key.getPublicKey().tryGet()
  let mixAddr = MixPubInfo.init(pid, address, mixPub, pubKey.skkey).toMixAddress().tryGet()
  let rec =
    SignedPeerRecord.init(key, PeerRecord.init(pid, @[address, mixAddr])).tryGet()
  MixNode(
    dir: dir,
    port: port,
    keyBytes: key.getBytes().tryGet(),
    peerId: $pid,
    multiaddr: $address,
    mixPublicKey: byteutils.toHex(fieldElementToBytes(mixPub)),
    libp2pPublicKey: byteutils.toHex(pubKey.getRawBytes().tryGet()),
    spr: SprPrefix & Base64Url.encode(rec.encode()),
  )

proc poolJson*(nodes: openArray[MixNode]): string =
  ## Storage's inline pool (`--mix-pool-json`, `mixidentity.nim`).
  var relays = newJArray()
  for n in nodes:
    let e = newJObject()
    e["peerId"] = newJString(n.peerId)
    e["multiAddr"] = newJString(n.multiaddr)
    e["mixPubKey"] = newJString(n.mixPublicKey)
    e["libp2pPubKey"] = newJString(n.libp2pPublicKey)
    relays.add e
  let pool = newJObject()
  pool["version"] = newJInt(1)
  pool["relays"] = relays
  $pool

proc typedPool*(nodes: openArray[MixNode]): CborValue =
  ## The module's `mix.pool` (G147).
  var entries: seq[CborValue]
  for n in nodes:
    entries.add cborMap(
      (cbor"peer_id", cbor(n.peerId)),
      (cbor"multiaddr", cbor(n.multiaddr)),
      (cbor"mix_public_key", cbor(n.mixPublicKey)),
      (cbor"libp2p_public_key", cbor(n.libp2pPublicKey)),
    )
  cborArray(entries)

proc others*(nodes: openArray[MixNode], i: int): seq[MixNode] =
  for j, n in nodes:
    if j != i:
      result.add n

proc helperArgs*(nodes: openArray[MixNode], i: int, proxy: int): seq[string] =
  ## A helper's command line: mix on, every other node in its pool, `proxy` as its DHT
  ## mix proxy, node 0 as its bootstrap node (node 0 has none).
  result = @[
    "--nat=extip:127.0.0.1",
    "--listen-ip=127.0.0.1",
    "--listen-port=" & $nodes[i].port,
    "--mix-enabled=true",
    "--dht-proxy-server=true",
    "--mix-pool-json=" & poolJson(nodes.others(i)),
    "--dht-mix-proxy=" & nodes[proxy].spr,
  ]
  if i != 0:
    result.add "--bootstrap-node=" & nodes[0].spr
