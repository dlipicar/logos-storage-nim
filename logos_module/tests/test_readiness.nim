## Readiness (plan §3.4, G427): the step function on its own, then the poll over a
## real inner node on loopback, with a seeder and with a stalled bootstrap peer.
##
## No run sends to the LAN's router: the nodes are `extip:127.0.0.1`, or `none` with
## loopback bootstrap peers, where L3's guard returns before `initPlum`.

import std/os

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/confutils
import pkg/questionable/results

import ../src/module/innernode
import ../src/module/logsink
import ../src/module/readiness
import ./helpers/holder
import ./helpers/seeder

proc tmpRoot(): string =
  getTempDir() / "n4-readiness"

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

discard setupLogSink(
  when defined(n4TestLogs): LogSinkFormat.Text else: LogSinkFormat.None, "info"
)

suite "readiness's step":
  let
    withBoot = ReadinessRules(
      hasBootstrap: true, offlineAfter: 30.seconds, networkPhaseTimeout: 120.seconds
    )
    alone = ReadinessRules(
      hasBootstrap: false, offlineAfter: 30.seconds, networkPhaseTimeout: 120.seconds
    )

  proc inputs(
      phase: NetworkPhase, peers = 0, sinceStart = 1.seconds, emptyFor = ZeroDuration
  ): ReadinessInputs =
    ReadinessInputs(
      networkPhase: phase, peers: peers, sinceStart: sinceStart, emptyFor: emptyFor
    )

  test "starting while the network phase runs, inside its timeout":
    check Readiness.starting.next(inputs(NetworkPhase.running, peers = 3), withBoot) ==
      Readiness.starting
    check Readiness.starting.next(inputs(NetworkPhase.running), alone) ==
      Readiness.starting

  test "ready once the network phase has ended and, with bootstrap nodes, the table holds a peer":
    check Readiness.starting.next(inputs(NetworkPhase.succeeded, peers = 1), withBoot) ==
      Readiness.ready
    check Readiness.starting.next(inputs(NetworkPhase.succeeded), withBoot) ==
      Readiness.starting
    check Readiness.starting.next(inputs(NetworkPhase.succeeded), alone) ==
      Readiness.ready

  test "offline when the network phase's timeout passes in starting":
    check Readiness.starting.next(
      inputs(NetworkPhase.running, sinceStart = 120.seconds), withBoot
    ) == Readiness.offline
    check Readiness.starting.next(
      inputs(NetworkPhase.succeeded, sinceStart = 121.seconds), withBoot
    ) == Readiness.offline
    check Readiness.starting.next(
      inputs(NetworkPhase.running, sinceStart = 120.seconds), alone
    ) == Readiness.offline

  test "with bootstrap nodes, offline once the table has been empty for offline_after":
    check Readiness.ready.next(
      inputs(NetworkPhase.succeeded, emptyFor = 29.seconds), withBoot
    ) == Readiness.ready
    check Readiness.ready.next(
      inputs(NetworkPhase.succeeded, emptyFor = 30.seconds), withBoot
    ) == Readiness.offline

  test "without bootstrap nodes, an empty table never makes it offline":
    check Readiness.ready.next(
      inputs(NetworkPhase.succeeded, emptyFor = 1.hours, sinceStart = 2.hours), alone
    ) == Readiness.ready

  test "back to ready when the table fills again":
    check Readiness.offline.next(inputs(NetworkPhase.succeeded, peers = 1), withBoot) ==
      Readiness.ready
    check Readiness.offline.next(inputs(NetworkPhase.succeeded), withBoot) ==
      Readiness.offline
    check Readiness.offline.next(inputs(NetworkPhase.running, peers = 1), withBoot) ==
      Readiness.offline

  test "a failed network phase is offline from any state":
    for state in Readiness:
      check state.next(inputs(NetworkPhase.failed, peers = 5), withBoot) ==
        Readiness.offline
      check state.next(inputs(NetworkPhase.failed), alone) == Readiness.offline

suite "readiness over a node on loopback":
  var seed: HelperPeer

  setupAll:
    seed = startSeeder(freshDir("seeder"), 0)

  teardownAll:
    seed.stop()

  test "with a bootstrap seeder at nat none: starting, then ready; offline at the stop":
    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(freshDir("boot"), @["--nat=none", "--bootstrap-node=" & seed.spr])
    )
    check (await node.startListening()).isOk
    node.startNetworkPhase()
    let poll = ReadinessPoll.new(
      node,
      ReadinessRules(
        hasBootstrap: true, offlineAfter: 2.seconds, networkPhaseTimeout: 10.seconds
      ),
      record,
      interval = 100.milliseconds,
    )
    poll.start()
    check poll.state == Readiness.starting

    check eventually(poll.state == Readiness.ready, timeout = 10_000)
    check events == @[Readiness.ready]

    await poll.stop()
    check events == @[Readiness.ready, Readiness.offline]
    let report = await node.stop()
    check report.kadStopped
    check report.openAfter.len == 0

  test "without bootstrap nodes: ready, and still ready with an empty table past offline_after":
    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(load(freshDir("alone"), @["--nat=extip:127.0.0.1"]))
    check (await node.startListening()).isOk
    node.startNetworkPhase()
    let poll = ReadinessPoll.new(
      node,
      ReadinessRules(
        hasBootstrap: false,
        offlineAfter: 300.milliseconds,
        networkPhaseTimeout: 10.seconds,
      ),
      record,
      interval = 100.milliseconds,
    )
    poll.start()
    check eventually(poll.state == Readiness.ready, timeout = 5_000)
    await sleepAsync(1.seconds)
    check node.peerCount == 0
    check poll.state == Readiness.ready
    check events == @[Readiness.ready]

    await poll.stop()
    discard await node.stop()

  test "a stalled bootstrap node holds the network phase: offline at its timeout, then the stop":
    # The stop's figures are §3.8's measurement of a destroy during the network phase
    # against the holder: L1's AutoNAT dial and Kademlia's bootstrap dial are both in
    # flight to it.
    var
      events: seq[Readiness]
      stalled = startHolder()
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(freshDir("stalled"), @["--nat=none", "--bootstrap-node=" & stalled.spr])
    )
    check (await node.startListening()).isOk
    node.startNetworkPhase()
    let poll = ReadinessPoll.new(
      node,
      ReadinessRules(
        hasBootstrap: true, offlineAfter: 2.seconds, networkPhaseTimeout: 1.seconds
      ),
      record,
      interval = 100.milliseconds,
    )
    poll.start()
    check eventually(poll.state == Readiness.offline, timeout = 5_000)
    check events == @[Readiness.offline]
    check node.networkPhase == NetworkPhase.running
    check stalled.accepts >= 1

    await poll.stop()
    let report = await node.stop()
    echo "  stop during the network phase, against the holder: total ",
      report.totalMs, " ms (stop ", report.stopMs, ", close ", report.closeMs,
      "), kad stopped ", report.kadStopped, ", network phase joined ",
      report.networkJoined, ", open after ", report.openAfter, ", holder accepts ",
      stalled.accepts
    check report.totalMs < 6_000
    stalled.stop()
