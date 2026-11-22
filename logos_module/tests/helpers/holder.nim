## A peer that accepts every TCP connection and never writes (spike S3's holder.py):
## each libp2p dial to it connects, then its negotiation stalls. It runs on a thread of
## its own, so the connections it holds stay out of the test thread's chronos counters.
## Its SPR is signed with a key of its own, at its loopback address.

import std/atomics

import pkg/chronos
import pkg/chronos/threadsync
import pkg/libp2p/crypto/crypto
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
import pkg/libp2p/signed_envelope
import pkg/stew/base64

import pkg/storage/rng
import pkg/storage/utils/spr

type
  HolderArgs = object
    ports: ptr Channel[int]
    stopSignal: ThreadSignalPtr
    accepts: ptr Atomic[int]

  Holder* = ref object
    ## A ref: the thread keeps a pointer to its `Thread` object, which must not move.
    thread: Thread[HolderArgs]
    ports: ptr Channel[int]
    stopSignal: ThreadSignalPtr
    accepts: ptr Atomic[int]
    port*: int
    spr*: string

proc holderMain(a: HolderArgs) {.thread.} =
  proc run() {.async.} =
    var held: seq[StreamTransport]

    proc onAccept(
        server: StreamServer, client: StreamTransport
    ) {.async: (raises: []).} =
      held.add client
      discard a.accepts[].fetchAdd(1)

    let server = createStreamServer(initTAddress("127.0.0.1:0"), onAccept, {ReuseAddr})
    server.start()
    a.ports[].send(int(server.localAddress.port))

    await a.stopSignal.wait()
    for client in held:
      await client.closeWait()
    server.stop()
    await server.closeWait()

  waitFor run()

proc startHolder*(): Holder =
  result = Holder()
  result.ports = cast[ptr Channel[int]](allocShared0(sizeof(Channel[int])))
  result.ports[].open()
  result.accepts = cast[ptr Atomic[int]](allocShared0(sizeof(Atomic[int])))
  result.stopSignal = ThreadSignalPtr.new().expect("a thread signal")
  createThread(
    result.thread,
    holderMain,
    HolderArgs(
      ports: result.ports, stopSignal: result.stopSignal, accepts: result.accepts
    ),
  )
  result.port = result.ports[].recv()

  let
    key = PrivateKey.random(Rng.instance().libp2pRng).expect("a key")
    address =
      MultiAddress.init("/ip4/127.0.0.1/tcp/" & $result.port).expect("an address")
    record = SignedPeerRecord
      .init(key, PeerRecord.init(PeerId.init(key).expect("a peer id"), @[address]))
      .expect("a signed record")
  result.spr = SprPrefix & Base64Url.encode(record.encode())

proc accepts*(h: Holder): int =
  ## Connections accepted so far: one per dial that reached it.
  h.accepts[].load()

proc stop*(h: Holder) =
  if h.stopSignal.isNil:
    return
  discard h.stopSignal.fireSync()
  joinThread(h.thread)
  discard h.stopSignal.close()
  h.stopSignal = nil
  h.ports[].close()
  deallocShared(h.ports)
  deallocShared(h.accepts)
