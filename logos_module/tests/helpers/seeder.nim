## A plain `StorageServer` on a thread of its own, for the module's tests: one
## `StorageServer` per thread (plan §3.2, S4). By default it is a seeder,
## `extip:127.0.0.1` with no bootstrap node (plan §7.1). Its SPR comes back over a
## channel; `stop` ends it. It starts no port mapping: `extip` never maps.

import std/[os, strutils]

import pkg/chronos
import pkg/chronos/threadsync
import pkg/confutils
import pkg/libp2p/crypto/crypto
import pkg/libp2p/protocols/protocol # `codec=`, for the generic `StorageServer.new`
import pkg/questionable/results

import pkg/storage/conf
import pkg/storage/node
import pkg/storage/rng
import pkg/storage/storage
import pkg/storage/utils/spr

type
  PeerArgs = object
    dataDir: string
    args: seq[string]
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr

  HelperPeer* = ref object
    ## A ref: the thread keeps a pointer to its `Thread` object, which must not move.
    thread: Thread[PeerArgs]
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr
    spr*: string ## empty if the peer failed to start; `error` says why

proc peerMain(a: PeerArgs) {.thread.} =
  proc run() {.async.} =
    var server: StorageServer
    try:
      createDir(a.dataDir / "repo")
      let conf = StorageConf.load(
        cmdLine = @["--data-dir=" & a.dataDir] & a.args, quitOnFailure = false
      )
      server =
        StorageServer.new(conf, PrivateKey.random(Rng.instance().libp2pRng).tryGet())
      await server.start()
      a.sprs[].send(server.node.switch.peerInfo.toSpr().tryGet())
    except CatchableError as exc:
      a.sprs[].send("error: " & exc.msg)
      return

    await a.stopSignal.wait()
    await server.stop()
    await server.close()

  waitFor run()

proc startPeer*(dataDir: string, args: seq[string]): HelperPeer =
  ## A peer with `args` as storage's command-line options, `--data-dir` aside.
  result = HelperPeer()
  result.sprs = cast[ptr Channel[string]](allocShared0(sizeof(Channel[string])))
  result.sprs[].open()
  result.stopSignal = ThreadSignalPtr.new().expect("a thread signal")
  createThread(
    result.thread,
    peerMain,
    PeerArgs(
      dataDir: dataDir, args: args, sprs: result.sprs, stopSignal: result.stopSignal
    ),
  )
  let reply = result.sprs[].recv()
  if not reply.startsWith("error: "):
    result.spr = reply
  else:
    joinThread(result.thread)
    raise newException(CatchableError, "helper peer: " & reply)

proc startSeeder*(dataDir: string, port: int): HelperPeer =
  startPeer(
    dataDir,
    @["--nat=extip:127.0.0.1", "--listen-ip=127.0.0.1", "--listen-port=" & $port],
  )

proc stop*(p: HelperPeer) =
  ## Stops and closes the peer, and waits for its thread.
  if p.stopSignal.isNil:
    return
  discard p.stopSignal.fireSync()
  joinThread(p.thread)
  discard p.stopSignal.close()
  p.stopSignal = nil
  p.sprs[].close()
  deallocShared(p.sprs)
