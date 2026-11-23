## The inner node without the kit (plan §3.4, §3.8, §4.1): the state directory, the
## key, the start and the stop in §3.8's order, and the remedy for a failed start
## (#208, G432), on loopback.
##
## No run sends to the LAN's router: every node is `extip:127.0.0.1`. At `extip`
## storage builds no AutoNAT client, so no port mapper and no libplum; a test checks
## that no mapper exists.

import std/[heapqueue, importutils, os, strutils]

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/confutils
import pkg/libp2p/crypto/crypto
import pkg/libp2p_mix/curve25519
import pkg/questionable/results

import pkg/storage/node
import pkg/storage/utils/addrutils

import ../src/module/innernode
import ../src/module/logsink
import ./helpers/[mixnet, seeder]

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

  test "a malformed key file is refused, stops the start, and is never rewritten":
    # README, placed key files: a file at mode 0600 that is not a libp2p-encoded
    # secp256k1 key.
    let dir = freshDir("malformed-key")
    createDir(dir / "repo")
    let bad = "not a libp2p key"
    writeFile(dir / KeyFileName, bad)
    setFilePermissions(dir / KeyFileName, {fpUserRead, fpUserWrite})
    let res = loadKey(dir)
    check res.isErr
    check "<state>/key" in res.error.msg

    let node = InnerNode.new(load(dir, @["--nat=extip:127.0.0.1"]))
    let start = await node.start()
    check start.isErr
    check "<state>/key" in start.error.msg
    check node.server.isNil
    check node.unclean == ""
    check readFile(dir / KeyFileName) == bad
    check getFilePermissions(dir / KeyFileName) == {fpUserRead, fpUserWrite}

suite "the inner node: the start and the stop":
  var seed: HelperPeer

  setupAll:
    seed = startSeeder(freshDir("seeder"), 0)

  teardownAll:
    seed.stop()

  test "a node without bootstrap nodes: the start, then a stop that leaves nothing open":
    let node = InnerNode.new(load(freshDir("alone"), @["--nat=extip:127.0.0.1"]))
    check (await node.start()).isOk
    check node.listenPort != Port(0)

    let report = await node.stop()
    check report.hadServer
    check report.kadStopped
    check report.stopError == "" and report.partsError == "" and report.closeError == ""
    check report.openAfter.len == 0
    check report.totalMs < 5_000
    check node.server.isNil
    check node.unclean == ""
    checkpoint "stop " & $report.stopMs & " ms, close " & $report.closeMs & " ms"

  test "a node at extip with a bootstrap peer: the table fills, no port mapper exists":
    let node = InnerNode.new(
      load(
        freshDir("extip-peer"),
        @["--nat=extip:127.0.0.1", "--bootstrap-node=" & seed.spr],
      )
    )
    check node.hasBootstrap
    check (await node.start()).isOk
    check eventually(node.peerCount >= 1, timeout = 10_000)

    # No AutoNAT client at extip, so no mapper: nothing can reach libplum.
    check node.server.natMapper.isNone
    check node.server.autonatService.isNone

    let report = await node.stop()
    check report.kadStopped
    check report.openAfter.len == 0
    echo "  kad.stop with a live peer: stop total ",
      report.totalMs, " ms (stop ", report.stopMs, ", close ", report.closeMs, ")"

  test "the default address is found again at each start":
    # `natDefault`: the configuration's address (here a stale one) is replaced at the
    # start by the one found then, the listen address at a concrete listen address.
    let node = InnerNode.new(
      load(freshDir("nat-default"), @["--nat=extip:10.9.9.9"]), natDefault = true
    )
    check (await node.start()).isOk
    check node.server.config.nat.hasExtIp
    check $node.server.config.nat.extIp == "127.0.0.1"
    let report = await node.stop()
    check report.openAfter.len == 0

  test "a malformed mix-identity stops the start and is never rewritten":
    # README, placed key files: storage reads `<state>/mix-identity` (64 bytes, the
    # public key then the private one) at each start with mix enabled. Storage does
    # not check its mode (ISSUES.md); the module does not either (owner's rule).
    let relay = mixNode(tmpRoot() / "mix-relay", 1)
    let args = @[
      "--nat=extip:127.0.0.1", "--mix-enabled", "--mix-pool-json=" & poolJson([relay])
    ]
    let dir = freshDir("malformed-mix")
    let size = 2 * FieldElementSize # storage's MixIdentityFileSize, not exported
    let bad = [("short", "not a mix identity"), ("inconsistent", newString(size))]
    for (what, bytes) in bad:
      checkpoint what
      writeFile(dir / "mix-identity", bytes)
      let before = openCounters()
      let node = InnerNode.new(load(dir, args))
      let res = await node.start()
      check res.isErr
      check "could not start" in res.error.msg
      check "mix-identity" in res.error.msg
      echo "  ", what, " mix-identity: ", res.error.msg
      check node.server.isNil
      check node.unclean == ""
      check openCounters() == before
      check readFile(dir / "mix-identity") == bytes

    # The same configuration starts once the file is gone: storage makes a new one.
    removeFile(dir / "mix-identity")
    let node = InnerNode.new(load(dir, args))
    check (await node.start()).isOk
    check getFileSize(dir / "mix-identity") == size
    let report = await node.stop()
    check report.openAfter.len == 0

  test "a new node over the same state directory keeps its peer id":
    let dir = freshDir("restart")
    let node = InnerNode.new(load(dir, @["--nat=extip:127.0.0.1"]))
    check (await node.start()).isOk
    let peerId = node.server.node.switch.peerInfo.peerId
    discard await node.stop()

    check (await node.start()).isOk
    check node.server.node.switch.peerInfo.peerId == peerId
    let report = await node.stop()
    check report.openAfter.len == 0

  test "a start that fails says why, and stops what it started":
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
    let res = await node.start()
    check res.isErr
    check "could not start" in res.error.msg
    check node.server.isNil
    # A failed start whose parts' stop and close worked sets no mark: a later start
    # may retry.
    check node.unclean == ""
    echo "  failed listen: ", res.error.msg
    check openCounters() == before
    # The remedy (#208, G432): storage's `start` armed maintenance's timer before the
    # listen failed, and its `stop` does nothing then, so `stopParts` stops it. Without
    # it the timer would tick over the closed store (Fable, storage-partial-start.md).
    # Here, no timer due later than a minute is left.
    check liveTimers(1.minutes) == longBefore
    await held.closeWait()

  test "a failed stop or close marks the node, and it refuses to start again":
    check uncleanFrom(StopReport()) == ""
    check uncleanFrom(StopReport(stopError: "a")) == "stop: a"
    check uncleanFrom(StopReport(closeError: "b")) == "close: b"
    check uncleanFrom(StopReport(stopError: "a", closeError: "b")) == "stop: a; close: b"
    check uncleanFrom(StopReport(stopError: "a", partsError: "p", closeError: "b")) ==
      "stop: a; parts: p; close: b"

    # No test can make storage's stop or close fail without a fault seam in storage,
    # so the mark is set here as a failed close sets it.
    privateAccess(InnerNode)
    let dir = freshDir("unclean")
    let node = InnerNode.new(load(dir, @["--nat=extip:127.0.0.1"]))
    node.unclean = "close: the test's"
    for attempt in 1 .. 2:
      let res = await node.start()
      check res.isErr
      check res.error of UncleanStopError
      check "did not stop cleanly" in res.error.msg
      check node.server.isNil
    # Refused before the start's first step.
    check not fileExists(dir / KeyFileName)

  test "a Kademlia stop still running refuses a start until it ends":
    privateAccess(InnerNode)
    let node =
      InnerNode.new(load(freshDir("still-stopping"), @["--nat=extip:127.0.0.1"]))
    let pending = newFuture[void]("a Kademlia stop still running")
    node.kadStop = pending
    let res = await node.start()
    check res.isErr
    check res.error of StillStoppingError
    check node.unclean == ""

    pending.complete()
    check (await node.start()).isOk
    let report = await node.stop()
    check report.openAfter.len == 0
