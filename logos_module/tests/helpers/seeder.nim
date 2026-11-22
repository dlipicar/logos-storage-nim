## A plain `StorageServer` on a thread of its own, for the module's tests: one
## `StorageServer` per thread (plan §3.2, S4). By default it is a seeder,
## `extip:127.0.0.1` with no bootstrap node (plan §7.1). Its SPR comes back over a
## channel; `stop` ends it. It starts no port mapping: `extip` never maps. With a key
## and a port, a new peer can stand in for one that stopped (§7.1's "a new seeder at
## the same address": the bootstrap SPR names the peer's id as well as its address).
##
## `startProvider` is a seeder that holds objects first (N-4.3's `test_module_fetch`):
## each stored with advertising on, so the DHT finds it. An object can lose its blocks
## from an index on, so that a download of it stalls there, and the provider can hold
## a manifest-codec block whose bytes do not decode as a manifest.

import std/[net, os, strutils]

import pkg/chronos
import pkg/chronos/threadsync
import pkg/confutils
import pkg/libp2p/crypto/crypto
import pkg/libp2p/stream/bufferstream
import pkg/libp2p/protocols/protocol # `codec=`, for the generic `StorageServer.new`
import pkg/questionable/results

import pkg/storage/blocktype
import pkg/storage/conf
import pkg/storage/discovery
import pkg/storage/manifest
import pkg/storage/node
import pkg/storage/storagetypes
import pkg/storage/stores/repostore
import pkg/storage/rng
import pkg/storage/storage
import pkg/storage/utils/spr

type
  PeerArgs = object
    dataDir: string
    args: seq[string]
    key: seq[byte] ## empty: a random key
    objects: seq[string] ## files to store, in order
    dropFrom: seq[int] ## per object: its blocks from this index on are deleted; -1 none
    junk: bool ## also hold a manifest-codec block that does not decode
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr

  HelperPeer* = ref object
    ## A ref: the thread keeps a pointer to its `Thread` object, which must not move.
    thread: Thread[PeerArgs]
    sprs: ptr Channel[string]
    stopSignal: ThreadSignalPtr
    spr*: string ## empty if the peer failed to start; `error` says why
    cids*: seq[string] ## the stored objects' manifest CIDs, as text, in order
    junkCid*: string ## the undecodable manifest block's CID, as text

proc peerMain(a: PeerArgs) {.thread.} =
  proc run() {.async.} =
    var server: StorageServer
    try:
      createDir(a.dataDir / "repo")
      let conf = StorageConf.load(
        cmdLine = @["--data-dir=" & a.dataDir] & a.args, quitOnFailure = false
      )
      let key =
        if a.key.len > 0:
          PrivateKey.init(a.key).tryGet()
        else:
          PrivateKey.random(Rng.instance().libp2pRng).tryGet()
      server = StorageServer.new(conf, key)
      await server.start()
      var cids: seq[string]
      for i, path in a.objects:
        let bytes = cast[seq[byte]](readFile(path))
        let stream = BufferStream.new()
        let stored = server.node.store(stream, advertise = true)
        var at = 0
        while at < bytes.len:
          let upTo = min(at + 65536, bytes.len)
          await stream.pushData(bytes[at ..< upTo])
          at = upTo
        await stream.pushEof()
        let cid = (await stored).tryGet()
        if a.dropFrom[i] >= 0:
          let md =
            Manifest.decode((await server.repoStore.getBlock(cid)).tryGet()).tryGet()
          for index in a.dropFrom[i] ..< md.blocksCount:
            (await server.repoStore.delBlock(md.treeCid, index)).tryGet()
        cids.add $cid
      if a.junk:
        let blk = Block
          .new(cast[seq[byte]]("n4.3: not a manifest"), codec = ManifestCodec)
          .tryGet()
        (await server.repoStore.putBlock(blk)).tryGet()
        await server.node.discovery.provide(blk.cid)
        cids.add $blk.cid
      a.sprs[].send(server.node.switch.peerInfo.toSpr().tryGet())
      for c in cids:
        a.sprs[].send(c)
    except CatchableError as exc:
      a.sprs[].send("error: " & exc.msg)
      return

    await a.stopSignal.wait()
    await server.stop()
    await server.close()

  waitFor run()

proc newPeerKey*(): seq[byte] =
  ## A key for `startPeer`, to start a peer with the same id again.
  PrivateKey.random(Rng.instance().libp2pRng).tryGet().getBytes().tryGet()

proc freePort*(): int =
  ## A loopback TCP port that was free a moment ago.
  let socket = newSocket()
  defer:
    socket.close()
  socket.bindAddr(net.Port(0), "127.0.0.1")
  int(socket.getLocalAddr()[1])

proc startPeer*(
    dataDir: string,
    args: seq[string],
    key: seq[byte] = @[],
    objects: seq[string] = @[],
    dropFrom: seq[int] = @[],
    junk = false,
): HelperPeer =
  ## A peer with `args` as storage's command-line options, `--data-dir` aside.
  doAssert dropFrom.len == objects.len
  result = HelperPeer()
  result.sprs = cast[ptr Channel[string]](allocShared0(sizeof(Channel[string])))
  result.sprs[].open()
  result.stopSignal = ThreadSignalPtr.new().expect("a thread signal")
  createThread(
    result.thread,
    peerMain,
    PeerArgs(
      dataDir: dataDir,
      args: args,
      key: key,
      objects: objects,
      dropFrom: dropFrom,
      junk: junk,
      sprs: result.sprs,
      stopSignal: result.stopSignal,
    ),
  )
  let reply = result.sprs[].recv()
  if not reply.startsWith("error: "):
    result.spr = reply
    for _ in objects:
      result.cids.add result.sprs[].recv()
    if junk:
      result.junkCid = result.sprs[].recv()
  else:
    joinThread(result.thread)
    raise newException(CatchableError, "helper peer: " & reply)

proc startSeeder*(dataDir: string, port: int, key: seq[byte] = @[]): HelperPeer =
  startPeer(
    dataDir,
    @["--nat=extip:127.0.0.1", "--listen-ip=127.0.0.1", "--listen-port=" & $port],
    key,
  )

proc startProvider*(
    dataDir: string, port: int, objects: seq[string], dropFrom: seq[int], junk = false
): HelperPeer =
  ## A seeder holding `objects` (see the header).
  startPeer(
    dataDir,
    @["--nat=extip:127.0.0.1", "--listen-ip=127.0.0.1", "--listen-port=" & $port],
    objects = objects,
    dropFrom = dropFrom,
    junk = junk,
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
