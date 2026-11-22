## Readiness (plan §3.4, G427): the step function on its own, then the poll over a
## real inner node on loopback: with a seeder, with no bootstrap node, with a dead
## seed, with a stalled bootstrap peer, with a seeder that stops and comes back, and
## with a peer that accepts and resets.
##
## No run sends to the LAN's router: every node is `extip:127.0.0.1`, where storage
## builds no AutoNAT client and so no port mapper.

import std/[os, sequtils]

import pkg/asynctest/chronos/unittest2
import pkg/chronos
import pkg/confutils
import pkg/libp2p/switch as libp2p_switch
import pkg/questionable/results

import pkg/storage/node

import ../src/module/innernode
import ../src/module/logsink
import ../src/module/readiness
import ./helpers/holder
import ./helpers/resetter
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

const Fast = ReadinessCadence(
  tick: 100.milliseconds,
  probeFanOut: 3,
  probeEvery: 300.milliseconds,
  offlineProbeEvery: 500.milliseconds,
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
      connected = false,
      answered = false,
      sinceStart = 1.seconds,
      sinceEvidence = ZeroDuration,
  ): ReadinessInputs =
    ReadinessInputs(
      connected: connected,
      answered: answered,
      sinceStart: sinceStart,
      sinceEvidence: sinceEvidence,
    )

  test "starting until there is evidence: a connected peer or an answered probe":
    check Readiness.starting.next(inputs(connected = true), withBoot) == Readiness.ready
    check Readiness.starting.next(inputs(answered = true), withBoot) == Readiness.ready
    check Readiness.starting.next(inputs(), withBoot) == Readiness.starting
    check Readiness.starting.next(inputs(), alone) == Readiness.ready

  test "offline when the timeout passes in starting, with bootstrap nodes":
    check Readiness.starting.next(inputs(sinceStart = 119.seconds), withBoot) ==
      Readiness.starting
    check Readiness.starting.next(inputs(sinceStart = 120.seconds), withBoot) ==
      Readiness.offline
    # Without bootstrap nodes the first step is `ready`.
    check Readiness.starting.next(inputs(sinceStart = 120.seconds), alone) ==
      Readiness.ready

  test "with bootstrap nodes, offline after offline_after with no connected peer and no answer":
    check Readiness.ready.next(inputs(sinceEvidence = 29.seconds), withBoot) ==
      Readiness.ready
    check Readiness.ready.next(inputs(sinceEvidence = 30.seconds), withBoot) ==
      Readiness.offline
    check Readiness.ready.next(
      inputs(connected = true, sinceEvidence = 30.seconds), withBoot
    ) == Readiness.ready
    check Readiness.ready.next(
      inputs(answered = true, sinceEvidence = 30.seconds), withBoot
    ) == Readiness.ready

  test "without bootstrap nodes, nothing makes it offline but the stop":
    check Readiness.ready.next(
      inputs(sinceEvidence = 1.hours, sinceStart = 2.hours), alone
    ) == Readiness.ready

  test "back to ready on an answered probe, not on a bare connection":
    check Readiness.offline.next(inputs(answered = true), withBoot) == Readiness.ready
    check Readiness.offline.next(inputs(connected = true), withBoot) == Readiness.offline
    check Readiness.offline.next(inputs(), withBoot) == Readiness.offline
    check Readiness.offline.next(inputs(), alone) == Readiness.ready

suite "readiness over a node on loopback":
  var seed: HelperPeer

  setupAll:
    seed = startSeeder(freshDir("seeder"), 0)

  teardownAll:
    seed.stop()

  proc rules(offlineAfter, networkPhaseTimeout: Duration): ReadinessRules =
    ReadinessRules(
      hasBootstrap: true,
      offlineAfter: offlineAfter,
      networkPhaseTimeout: networkPhaseTimeout,
    )

  test "with a bootstrap seeder: starting, then ready; offline at the stop":
    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(freshDir("boot"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & seed.spr])
    )
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(node, rules(2.seconds, 10.seconds), record, Fast)
    poll.start()
    check poll.state == Readiness.starting

    check eventually(poll.state == Readiness.ready, timeout = 10_000)
    check events == @[Readiness.ready]

    await poll.stop()
    check events == @[Readiness.ready, Readiness.offline]
    let report = await node.stop()
    check report.kadStopped
    check report.openAfter.len == 0

  test "all bootstrap nodes dead at start: starting, then offline at the timeout":
    # G427's F1: the table holds the bootstrap nodes from construction, unprobed, so its
    # count says nothing about a dead seed. The seed here is a seeder that has stopped:
    # its loopback port refuses. Before G427 the node turned ready within 0.4 s.
    let dead = startSeeder(freshDir("dead-seed"), 0)
    let deadSpr = dead.spr
    dead.stop()

    var events: seq[(Readiness, Duration)]
    let t0 = Moment.now()
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add (state, Moment.now() - t0)

    let node = InnerNode.new(
      load(freshDir("dead"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & deadSpr])
    )
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(node, rules(2.seconds, 6.seconds), record, Fast)
    poll.start()
    check eventually(poll.state == Readiness.offline, timeout = 8_000)
    echo "  dead seed: table ",
      node.peerCount, ", events ", events, ", probe rounds ", poll.probeRounds,
      ", answers ", poll.probeAnswers
    check node.peerCount == 1
    check events.len == 1
    check events.len > 0 and events[0][0] == Readiness.offline
    check events.len > 0 and events[0][1] >= 6.seconds
    check poll.probeRounds >= 2
    check poll.probeAnswers == 0

    await poll.stop()
    discard await node.stop()

  test "a ready node whose connections are all closed stays ready, with no event":
    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(freshDir("idle"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & seed.spr])
    )
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(node, rules(1.seconds, 10.seconds), record, Fast)
    poll.start()
    check eventually(poll.state == Readiness.ready, timeout = 10_000)

    # What an idle node meets after libp2p's five-minute idle timeout (G427's F2).
    let answersBefore = poll.probeAnswers
    for peer in node.connectedPeers():
      await node.server.node.switch.disconnect(peer)
    check eventually(poll.probeAnswers > answersBefore, timeout = 5_000)
    await sleepAsync(3.seconds) # three times offline_after
    echo "  closed connections: probe rounds ",
      poll.probeRounds,
      ", answers ",
      poll.probeAnswers,
      ", connected now ",
      node.connectedPeers().len
    check poll.state == Readiness.ready
    check events == @[Readiness.ready]

    await poll.stop()
    discard await node.stop()

  test "the only peer stops: offline after offline_after; a new seeder at the same address brings it back":
    let
      key = newPeerKey()
      port = freePort()
    var first = startSeeder(freshDir("only-seed"), port, key)

    var events: seq[(Readiness, Duration)]
    let t0 = Moment.now()
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add (state, Moment.now() - t0)

    let node = InnerNode.new(
      load(
        freshDir("only"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & first.spr]
      )
    )
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(node, rules(2.seconds, 10.seconds), record, Fast)
    poll.start()
    check eventually(poll.state == Readiness.ready, timeout = 10_000)
    # While the seed lives, connections and answered probes keep the node ready.
    await sleepAsync(3.seconds)
    check events.len == 1

    let stoppedAt = Moment.now() - t0
    first.stop()
    check eventually(poll.state == Readiness.offline, timeout = 6_000)
    # Offline comes offline_after after the last evidence, which may be a probe
    # answered up to one round before the stop.
    check events.len == 2 and events[1][1] > stoppedAt and
      events[1][1] - stoppedAt <= 2.seconds + 1500.milliseconds

    let second = startSeeder(freshDir("only-seed-again"), port, key)
    check eventually(poll.state == Readiness.ready, timeout = 5_000)
    echo "  only peer: stopped at ", stoppedAt.milliseconds, " ms, events ", events
    check events.len == 3
    check events.len == 3 and
      events.mapIt(it[0]) == @[Readiness.ready, Readiness.offline, Readiness.ready]

    await poll.stop()
    discard await node.stop()
    second.stop()

  test "a read while offline starts a probe at once":
    let dead = startSeeder(freshDir("read-dead-seed"), 0)
    let deadSpr = dead.spr
    dead.stop()

    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(freshDir("read"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & deadSpr])
    )
    check (await node.start()).isOk
    # No scheduled round after the first: only the read starts one.
    let poll = ReadinessPoll.new(
      node,
      rules(2.seconds, 1.seconds),
      record,
      ReadinessCadence(
        tick: 100.milliseconds,
        probeFanOut: 3,
        probeEvery: 1.minutes,
        offlineProbeEvery: 1.minutes,
      ),
    )
    poll.start()
    check eventually(poll.state == Readiness.offline, timeout = 5_000)
    check eventually(poll.probeRounds == 1, timeout = 3_000)
    await sleepAsync(500.milliseconds)
    check poll.probeRounds == 1

    poll.noteRead()
    check poll.probeRounds == 2
    poll.noteRead() # the round is in flight or just ended: at most one more
    check poll.probeRounds <= 3
    check poll.state == Readiness.offline
    check events == @[Readiness.offline]

    await poll.stop()
    discard await node.stop()

  test "a peer that accepts and resets gives a bounded number of events":
    let flaky = startResetter()
    var events: seq[(Readiness, Duration)]
    let t0 = Moment.now()
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add (state, Moment.now() - t0)

    let node = InnerNode.new(
      load(
        freshDir("flaky"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & flaky.spr]
      )
    )
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(node, rules(2.seconds, 4.seconds), record, Fast)
    poll.start()
    await sleepAsync(10.seconds)
    echo "  accept-and-reset peer: connects ",
      flaky.connects, ", events ", events, ", probe rounds ", poll.probeRounds,
      ", answers ", poll.probeAnswers
    # At most `ready` on the first bare connection, then `offline` for good: coming
    # back needs an answered probe, and this peer answers none.
    check events.len in 1 .. 2
    check poll.state == Readiness.offline
    check poll.probeAnswers == 0
    check flaky.connects >= 3

    await poll.stop()
    discard await node.stop()
    flaky.stop()

  test "without bootstrap nodes: ready, and still ready with an empty table past offline_after":
    var events: seq[Readiness]
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(load(freshDir("alone"), @["--nat=extip:127.0.0.1"]))
    check (await node.start()).isOk
    let poll = ReadinessPoll.new(
      node,
      ReadinessRules(
        hasBootstrap: false,
        offlineAfter: 300.milliseconds,
        networkPhaseTimeout: 10.seconds,
      ),
      record,
      Fast,
    )
    poll.start()
    check eventually(poll.state == Readiness.ready, timeout = 5_000)
    await sleepAsync(1.seconds)
    check node.peerCount == 0
    check poll.state == Readiness.ready
    check events == @[Readiness.ready]
    check poll.probeRounds == 0

    await poll.stop()
    discard await node.stop()

  test "a stalled bootstrap node holds the start for one dial timeout, then offline, then the stop":
    # Storage's `start` waits for its AutoNAT dial to each bootstrap node (L1 dropped,
    # 2026-11-22): against a holder that accepts and never answers, that is one dial
    # timeout. The README's startup-deadline note rests on this figure. The stop's
    # figures are §3.8's against the holder: Kademlia's own dial to it may be in flight.
    var
      events: seq[Readiness]
      stalled = startHolder()
    proc record(state: Readiness) {.gcsafe, raises: [].} =
      events.add state

    let node = InnerNode.new(
      load(
        freshDir("stalled"),
        @["--nat=extip:127.0.0.1", "--bootstrap-node=" & stalled.spr],
      )
    )
    let startBegan = Moment.now()
    check (await node.start()).isOk
    let startMs = (Moment.now() - startBegan).milliseconds
    check stalled.accepts >= 1
    let poll = ReadinessPoll.new(node, rules(2.seconds, 1.seconds), record, Fast)
    poll.start()
    check eventually(poll.state == Readiness.offline, timeout = 5_000)
    check events == @[Readiness.offline]

    await poll.stop()
    let report = await node.stop()
    echo "  stalled bootstrap node: start ",
      startMs, " ms; stop total ", report.totalMs, " ms (stop ", report.stopMs,
      ", close ", report.closeMs, "), kad stopped ", report.kadStopped, ", open after ",
      report.openAfter, ", holder accepts ", stalled.accepts
    check startMs >= 30_000 and startMs < 65_000
    check report.totalMs < 6_000
    stalled.stop()
