import std/importutils
import std/os
import std/sequtils

import pkg/chronos
import pkg/confutils
import pkg/questionable/results

from pkg/libp2p/protocols/connectivity/autonatv2/service import AutonatV2Service

import ../asynctest
import ./helpers
import ./examples
import ../../storage/conf
import ../../storage/discovery
import ../../storage/node
import ../../storage/rng as storage_rng
import ../../storage/storage
from ../../storage/stores/maintenance import BlockMaintainer
from ../../storage/utils/timer import Timer
import ../../storage/utils/addrutils
import ../../storage/utils/spr

suite "StorageServer - extip":
  let dataDir = getTempDir() / "StorageServerTest"

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "an extip node only announces its extip address during the startup":
    let
      port = await nextFreePort(40500)
      config = StorageConf.load(
        cmdLine =
          @["--data-dir=" & dataDir, "--nat=extip:7.7.7.2", "--listen-port=" & $port],
        quitOnFailure = false,
      )
      server = StorageServer.new(config, PrivateKey.example)

    var announced: seq[seq[string]]
    server.node.switch.peerInfo.addObserver(
      proc(p: PeerInfo) {.gcsafe, raises: [].} =
        announced.add(p.addrs.mapIt($it))
    )

    await server.start()
    await server.stop()
    await server.close()

    check announced.deduplicate() == @[@["/ip4/7.7.7.2/tcp/" & $port]]

suite "StorageServer - Kad address policy":
  let
    dataDir = getTempDir() / "StorageServerTest"
    publicAddr = MultiAddress.init("/ip4/204.168.234.45/tcp/8070").expect("valid")
    privateAddr = MultiAddress.init("/ip4/10.1.0.85/tcp/8070").expect("valid")

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "on a public network, the DHT only keeps the public address of a peer":
    let peer = newStandardSwitch().peerInfo
    peer.addrs = @[publicAddr, privateAddr]

    let
      config = StorageConf.load(
        cmdLine =
          @["--data-dir=" & dataDir, "--bootstrap-node=" & peer.toSpr().tryGet()],
        quitOnFailure = false,
      )
      server = StorageServer.new(config, PrivateKey.example)
      dhtAddrs = server.node.discovery.routingTable().peers[0].record.addresses.mapIt(
        $it.address
      )

    await server.close()

    check dhtAddrs == @[$publicAddr]

proc newYamuxPeer(): Switch =
  ## A bootstrap peer storage's switch can talk to: storage muxes with Yamux.
  SwitchBuilder
    .new()
    .withAddresses(@[MultiAddress.init("/ip4/127.0.0.1/tcp/0").expect("valid")])
    .withRng(storage_rng.Rng.instance().libp2pRng)
    .withNoise()
    .withYamux()
    .withTcpTransport()
    .build()

proc loadConf(dataDir: string, args: seq[string]): Future[StorageConf] {.async.} =
  let port = await nextFreePort(40600)
  return StorageConf.load(
    cmdLine =
      @["--data-dir=" & dataDir, "--listen-ip=127.0.0.1", "--listen-port=" & $port] &
      args,
    quitOnFailure = false,
  )

suite "StorageServer - the two halves of start":
  let dataDir = getTempDir() / "StorageServerTest"

  setup:
    createDir(dataDir / "repo")

  teardown:
    removeDir(dataDir)

  test "startNetwork before startListening fails":
    let server = StorageServer.new(
      await loadConf(dataDir, @["--nat=extip:7.7.7.2"]), PrivateKey.example
    )

    expect StorageError:
      await server.startNetwork()

    await server.close()

  test "startListening listens and leaves AutoNAT unstarted; stop and close follow it":
    # AutoNAT is never started here, so nothing probes reachability and the port
    # mapper never runs: no UPnP, NAT-PMP or PCP leaves the test.
    privateAccess(AutonatV2Service)
    let peer = newYamuxPeer()
    await peer.start()

    let server = StorageServer.new(
      await loadConf(dataDir, @["--bootstrap-node=" & peer.peerInfo.toSpr().tryGet()]),
      PrivateKey.example,
    )

    await server.startListening()

    check server.node.switch.peerInfo.listenAddrs.anyIt(
      getTcpPort(it).isSome and getTcpPort(it).get != Port(0)
    )
    check server.autonatService.isSome
    check server.autonatService.get.scheduleHandle.isNil

    await server.stop()
    await server.close()
    await peer.stop()

  test "start after startListening completes the start":
    # What it shows: `start` after `startListening` returns, the node is then
    # connected to its bootstrap peer, and `stop` and `close` follow. What it
    # does not show: that `startNetwork`'s AutoNAT server dial made that
    # connection. Kademlia's bootstrap, which `switch.start` launches in the
    # background during `startListening`, can make the same connection, and an
    # extip node has no AutoNAT client to check instead. The nat auto test
    # above shows that `startListening` leaves AutoNAT unstarted.
    let peer = newYamuxPeer()
    await peer.start()

    let server = StorageServer.new(
      await loadConf(
        dataDir,
        @["--nat=extip:7.7.7.2", "--bootstrap-node=" & peer.peerInfo.toSpr().tryGet()],
      ),
      PrivateKey.example,
    )

    await server.startListening()
    await server.start()

    check server.node.switch.isConnected(peer.peerInfo.peerId)

    await server.stop()
    await server.close()
    await peer.stop()

  test "a failed startListening stops what it started, so close leaves nothing running":
    # The listen port is taken, so `switch.start` fails after the repo store and
    # maintenance's timer have started. Before the fix, `stop` refused the node
    # (not listening), the timer stayed armed after `close`, and its next block
    # check read the closed store: SIGSEGV within `--block-mi`.
    privateAccess(StorageServer)
    privateAccess(BlockMaintainer)
    privateAccess(Timer)
    let held = createStreamServer(initTAddress("127.0.0.1:0"))
    let server = StorageServer.new(
      StorageConf.load(
        cmdLine = @[
          "--data-dir=" & dataDir,
          "--listen-ip=127.0.0.1",
          "--listen-port=" & $held.localAddress.port,
          "--nat=extip:7.7.7.2",
          "--block-mi=1",
        ],
        quitOnFailure = false,
      ),
      PrivateKey.example,
    )

    expect CatchableError:
      await server.startListening()

    check server.maintenance.timer.loopFuture.isNil
    await server.close()
    # A maintenance interval and a half: the timer would have fired by now.
    await sleepAsync(1500.milliseconds)
    check server.maintenance.timer.loopFuture.isNil
    await held.closeWait()
