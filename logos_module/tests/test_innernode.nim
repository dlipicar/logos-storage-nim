## The inner node without the kit (plan §3.4, §3.8, §4.1): the state directory, the
## key, the two phases and the stop in §3.8's order, on loopback.
##
## No run sends to the LAN's router: the nodes are `extip:127.0.0.1`, or `none` with a
## loopback bootstrap peer. At `none` L3's guard returns before `initPlum`; the test
## reads the mapper's `plumInitialized` afterwards to show it.

import std/[heapqueue, importutils, os, strutils]

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/confutils
import pkg/libp2p/crypto/crypto
import pkg/questionable/results

import pkg/storage/nat
import pkg/storage/node
import pkg/storage/utils/addrutils
import pkg/storage/utils/natutils

import ../src/module/innernode
import ../src/module/logsink
import ./helpers/seeder

proc tmpRoot(): string =
  getTempDir() / "n4-innernode"

proc freshDir(name: string): string =
  result = tmpRoot() / name
  removeDir(result)
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc load(stateDir: string, args: seq[string]): StorageConf =
  StorageConf.load(
    cmdLine =
      @["--data-dir=" & stateDir, "--listen-ip=127.0.0.1", "--listen-port=0"] & args,
    quitOnFailure = false,
  )

proc listenPort(n: InnerNode): Port =
  for a in n.server.node.switch.peerInfo.listenAddrs:
    let p = getTcpPort(a)
    if p.isSome:
      return p.get

proc liveTimers(dueAfter = ZeroDuration): int =
  ## Timers on this thread's loop that are still armed and due more than `dueAfter`
  ## from now.
  let after = Moment.now() + dueAfter
  for i in 0 ..< getThreadDispatcher().timers.len:
    let timer = getThreadDispatcher().timers[i]
    if not timer.function.function.isNil and timer.finishAt > after:
      inc result

discard setupLogSink(
  when defined(n4TestLogs): LogSinkFormat.Text else: LogSinkFormat.None, "info"
)

suite "the state directory and the key":
  test "a missing state directory is refused":
    let res = checkStateDir(tmpRoot() / "absent")
    check res.isErr
    check "does not exist" in res.error.msg

  test "the mode becomes 0700 and the repo directory is made":
    let dir = freshDir("mode")
    setFilePermissions(
      dir, {fpUserRead, fpUserWrite, fpUserExec, fpGroupRead, fpOthersRead}
    )
    check checkStateDir(dir).isOk
    check getFilePermissions(dir) == {fpUserRead, fpUserWrite, fpUserExec}
    check dirExists(dir / "repo")

  test "a state directory it cannot use is refused":
    let dir = freshDir("unusable")
    writeFile(dir / "repo", "") # a file where the repo directory goes
    let res = checkStateDir(dir)
    check res.isErr
    check "cannot use its state directory" in res.error.msg

  test "the key is made at the first start with mode 0600, then read, never rewritten":
    let dir = freshDir("key")
    let first = loadKey(dir).tryGet()
    check getFilePermissions(dir / KeyFileName) == {fpUserRead, fpUserWrite}
    let bytes = readFile(dir / KeyFileName)
    let second = loadKey(dir).tryGet()
    check first == second
    check readFile(dir / KeyFileName) == bytes

  test "a key file at another mode is refused":
    let dir = freshDir("unsafe-key")
    discard loadKey(dir).tryGet()
    setFilePermissions(dir / KeyFileName, {fpUserRead, fpUserWrite, fpGroupRead})
    let res = loadKey(dir)
    check res.isErr
    check "<state>/key" in res.error.msg

suite "the inner node: two phases and the stop":
  var seed: HelperPeer

  setupAll:
    seed = startSeeder(freshDir("seeder"), 0)

  teardownAll:
    seed.stop()

  test "a node without bootstrap nodes: both phases, then a stop that leaves nothing open":
    let node = InnerNode.new(load(freshDir("alone"), @["--nat=extip:127.0.0.1"]))
    check (await node.startListening()).isOk
    check node.listenPort != Port(0)
    check node.networkPhase == NetworkPhase.notStarted

    node.startNetworkPhase()
    check eventually(node.networkPhase == NetworkPhase.succeeded, timeout = 10_000)

    let report = await node.stop()
    check report.hadServer
    check report.kadStopped
    check report.networkJoined
    check report.stopError == "" and report.closeError == ""
    check report.openAfter.len == 0
    check report.totalMs < 5_000
    check node.server.isNil
    check node.unclean == ""
    checkpoint "stop " & $report.stopMs & " ms, close " & $report.closeMs & " ms"

  test "a node at nat none with a bootstrap peer: the table fills, libplum never starts":
    privateAccess(NatPortMapper)
    let node = InnerNode.new(
      load(freshDir("none"), @["--nat=none", "--bootstrap-node=" & seed.spr])
    )
    check node.hasBootstrap
    check (await node.startListening()).isOk
    node.startNetworkPhase()
    check eventually(node.networkPhase == NetworkPhase.succeeded, timeout = 10_000)
    check eventually(node.peerCount >= 1, timeout = 10_000)

    let mapper = node.server.natMapper
    check mapper.isSome
    check mapper.get.natConfig.nat == NatStrategy.NatNone
    check not mapper.get.plumInitialized

    let report = await node.stop()
    check report.kadStopped
    check report.networkJoined
    check report.openAfter.len == 0
    check not mapper.get.plumInitialized
    echo "  kad.stop with a live peer: stop total ",
      report.totalMs, " ms (stop ", report.stopMs, ", close ", report.closeMs, ")"

  test "a new node over the same state directory keeps its peer id":
    let dir = freshDir("restart")
    let node = InnerNode.new(load(dir, @["--nat=extip:127.0.0.1"]))
    check (await node.startListening()).isOk
    let peerId = node.server.node.switch.peerInfo.peerId
    discard await node.stop()

    check (await node.startListening()).isOk
    check node.server.node.switch.peerInfo.peerId == peerId
    let report = await node.stop()
    check report.openAfter.len == 0

  test "a listening phase that fails says why":
    let held = createStreamServer(initTAddress("127.0.0.1:0"))
    let port = held.localAddress.port
    let before = openCounters()
    # Armed timers due later than a minute: storage's maintenance sleep would be
    # one (`--block-mi` is 10 min by default). The stop's own 5 s timer is not.
    let longBefore = liveTimers(1.minutes)
    let node = InnerNode.new(
      StorageConf.load(
        cmdLine = @[
          "--data-dir=" & freshDir("port-in-use"),
          "--listen-ip=127.0.0.1",
          "--listen-port=" & $port,
          "--nat=extip:127.0.0.1",
        ],
        quitOnFailure = false,
      )
    )
    let res = await node.startListening()
    check res.isErr
    check "could not start listening" in res.error.msg
    check node.server.isNil
    # A failed listen whose close worked sets no mark: a later start may retry.
    check node.unclean == ""
    echo "  failed listen: ", res.error.msg
    check openCounters() == before
    # L1's amendment (A): a failed `startListening` stops what it started, so the
    # maintenance timer is not left armed over the closed store. Storage's own suite
    # tests it at `--block-mi=1`; here, no timer due later than a minute is left.
    check liveTimers(1.minutes) == longBefore
    await held.closeWait()

  test "a failed stop or close marks the node, and it refuses to start again":
    check uncleanFrom(StopReport()) == ""
    check uncleanFrom(StopReport(stopError: "a")) == "stop: a"
    check uncleanFrom(StopReport(closeError: "b")) == "close: b"
    check uncleanFrom(StopReport(stopError: "a", closeError: "b")) == "stop: a; close: b"

    # No test can make storage's stop or close fail without a fault seam in storage,
    # so the mark is set here as a failed close sets it.
    privateAccess(InnerNode)
    let dir = freshDir("unclean")
    let node = InnerNode.new(load(dir, @["--nat=extip:127.0.0.1"]))
    node.unclean = "close: the test's"
    for attempt in 1 .. 2:
      let res = await node.startListening()
      check res.isErr
      check res.error of UncleanStopError
      check "did not stop cleanly" in res.error.msg
      check node.server.isNil
    # Refused before the listening phase's first step.
    check not fileExists(dir / KeyFileName)

  test "a Kademlia stop still running refuses a start until it ends":
    privateAccess(InnerNode)
    let node =
      InnerNode.new(load(freshDir("still-stopping"), @["--nat=extip:127.0.0.1"]))
    let pending = newFuture[void]("a Kademlia stop still running")
    node.kadStop = pending
    let res = await node.startListening()
    check res.isErr
    check res.error of StillStoppingError
    check node.unclean == ""

    pending.complete()
    check (await node.startListening()).isOk
    let report = await node.stop()
    check report.openAfter.len == 0
