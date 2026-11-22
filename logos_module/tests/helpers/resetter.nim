## A libp2p peer that accepts every connection and closes it 200 ms later, and speaks
## no Kademlia (G427's "a seeder that accepts and resets"): each dial to it connects,
## and each probe to it fails. It runs on a thread of its own, so its connections stay
## out of the test thread's chronos counters. Its SPR is its own, at a loopback address.

import std/atomics

import pkg/chronos
import pkg/chronos/threadsync
import pkg/libp2p/builders
import pkg/libp2p/connmanager
import pkg/libp2p/multiaddress
import pkg/libp2p/peerid
import pkg/libp2p/switch
import pkg/questionable/results

import pkg/storage/rng
import pkg/storage/utils/spr

const ResetAfter = 200.milliseconds

type
  ResetterArgs = object
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr
    connects: ptr Atomic[int]

  Resetter* = ref object
    ## A ref: the thread keeps a pointer to its `Thread` object, which must not move.
    thread: Thread[ResetterArgs]
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr
    connects: ptr Atomic[int]
    spr*: string

proc resetterMain(a: ResetterArgs) {.thread.} =
  proc run() {.async.} =
    let switch = SwitchBuilder
      .new()
      .withRng(Rng.instance().libp2pRng)
      .withAddresses(@[MultiAddress.init("/ip4/127.0.0.1/tcp/0").tryGet()])
      .withTcpTransport({ServerFlags.ReuseAddr})
      .withNoise()
      .withYamux()
      .withSignedPeerRecord(true)
      .build()

    proc resetLater(peerId: PeerId) {.async: (raises: []).} =
      try:
        await sleepAsync(ResetAfter)
        await switch.disconnect(peerId)
      except CancelledError:
        discard

    proc onConnected(
        peerId: PeerId, event: ConnEvent
    ) {.async: (raises: [CancelledError]).} =
      discard a.connects[].fetchAdd(1)
      asyncSpawn resetLater(peerId)

    switch.addConnEventHandler(onConnected, ConnEventKind.Connected)
    await switch.start()
    a.sprs[].send(switch.peerInfo.toSpr().tryGet())

    await a.stopSignal.wait()
    await switch.stop()

  waitFor run()

proc startResetter*(): Resetter =
  result = Resetter()
  result.sprs = cast[ptr Channel[string]](allocShared0(sizeof(Channel[string])))
  result.sprs[].open()
  result.connects = cast[ptr Atomic[int]](allocShared0(sizeof(Atomic[int])))
  result.stopSignal = ThreadSignalPtr.new().expect("a thread signal")
  createThread(
    result.thread,
    resetterMain,
    ResetterArgs(
      sprs: result.sprs, stopSignal: result.stopSignal, connects: result.connects
    ),
  )
  result.spr = result.sprs[].recv()

proc connects*(r: Resetter): int =
  ## Connections it has accepted so far.
  r.connects[].load()

proc stop*(r: Resetter) =
  if r.stopSignal.isNil:
    return
  discard r.stopSignal.fireSync()
  joinThread(r.thread)
  discard r.stopSignal.close()
  r.stopSignal = nil
  r.sprs[].close()
  deallocShared(r.sprs)
  deallocShared(r.connects)
