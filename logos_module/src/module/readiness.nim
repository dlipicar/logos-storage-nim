## storage_module's readiness (plan §3.4, G427, G136; STORAGE-FETCH §4).
##
## **Evidence** that the node can reach the network is a connected peer, or a
## routing-table peer that answers a probe (G427). The table's count is not evidence:
## it holds the bootstrap nodes from construction, unprobed, and a peer leaves it only
## an hour after its last useful reply.
##
## | State | When |
## |---|---|
## | `starting` | from `_init`'s return, which comes after storage's whole `start`, until there is evidence |
## | `ready` | with bootstrap nodes, there is evidence. With none: at the first tick |
## | stays `ready` | while a peer is connected; when none is, the poll probes at once, then every `probeEvery` |
## | `offline` | with bootstrap nodes: no connected peer and no probe answered for `offlineAfter`, or `networkPhaseTimeout` passes in `starting`. Any node: the inner node is stopped |
## | back to `ready` | a probe is answered, not a bare connection; the poll probes every `offlineProbeEvery` while `offline` |
##
## **The probe** is Kademlia's `lookupCheck`: a FIND_NODE for the peer's own key, under
## Kademlia's 5 s RPC timeout, sent to `probeFanOut` table peers, most recently seen
## first. A read that arrives while `offline` starts one at once (`noteRead`) and still
## answers not-ready. There is no separate hold-down: `offline` needs `offlineAfter`
## without evidence and `ready` again needs a reply, so a peer that accepts and resets
## gives at most one pair of events in each `offlineAfter`.
##
## **[IMPL]** A connected peer whose last probe failed, or whose probe is in flight, is
## not evidence until it answers one: the probe's own dial would otherwise count.
##
## **The limit** (the README states it): a peer whose machine vanishes sends no close,
## so its connection lingers until libp2p's five-minute idle timeout, and `offline` can
## come up to about 5.5 minutes after such a loss.
##
## nim-libp2p 2.3.5 has no hook for either input (S3), so a poll on the module thread
## reads them once a `tick`. `ready` never waits on `KadDHT.waitBootstrap()`, which a
## stalled bootstrap node holds for minutes. Changes are passed to `onChange` (the kit
## layer publishes them as `fetch_readiness_changed_event`); the first state is what
## `fetch_readiness` answers, and is not passed.

{.push raises: [], gcsafe.}

import std/sets

import pkg/chronos
import pkg/libp2p/peerid
import pkg/libp2p/routing_record

import ./innernode

type
  Readiness* {.pure.} = enum
    starting = "starting"
    ready = "ready"
    offline = "offline"

  ReadinessRules* = object
    hasBootstrap*: bool
    offlineAfter*: Duration ## `fetch.offline_after_ms`
    networkPhaseTimeout*: Duration
      ## `fetch.network_phase_timeout_ms`: how long `starting` waits for evidence after
      ## `_init`'s return. Storage's `start` has no network phase of its own to time
      ## (L1 dropped, 2026-11-22); the key keeps its name.

  ReadinessCadence* = object
    ## How often the poll looks and probes. All [IMPL] (G427 leaves them to N-4).
    tick*: Duration ## how often the inputs are read
    probeFanOut*: int ## table peers asked in one round
    probeEvery*: Duration
      ## between rounds in `starting` and `ready` while no peer is connected; the first
      ## round comes at once
    offlineProbeEvery*: Duration ## between rounds while `offline`

  ReadinessInputs* = object
    connected*: bool ## a connected peer counts as evidence now
    answered*: bool ## a probe was answered since the last step
    sinceStart*: Duration ## since the poll began, at the start's end
    sinceEvidence*: Duration
      ## since the last evidence, or since the poll began if there was none

  ReadinessChanged* = proc(state: Readiness) {.gcsafe, raises: [].}

  ReadinessPoll* = ref object
    node: InnerNode
    rules: ReadinessRules
    cadence: ReadinessCadence
    onChange: ReadinessChanged
    state: Readiness
    began: Moment
    lastEvidence: Moment
    nextProbe: Moment ## the next round is due then, once no peer counts
    answered: bool ## a round's reply not yet stepped
    failing: HashSet[PeerId] ## peers whose last probe failed
    inFlight: HashSet[PeerId]
    rounds, answers: int
    round: Future[void]
    loop: Future[void]

const DefaultCadence* = ReadinessCadence(
  tick: 1.seconds, probeFanOut: 3, probeEvery: 5.seconds, offlineProbeEvery: 30.seconds
)

func next*(state: Readiness, i: ReadinessInputs, r: ReadinessRules): Readiness =
  ## One step. The poll's stop sets `offline` itself.
  case state
  of Readiness.starting:
    if not r.hasBootstrap or i.connected or i.answered:
      Readiness.ready
    elif i.sinceStart >= r.networkPhaseTimeout:
      Readiness.offline
    else:
      Readiness.starting
  of Readiness.ready:
    if not r.hasBootstrap or i.connected or i.answered:
      Readiness.ready
    elif i.sinceEvidence >= r.offlineAfter:
      Readiness.offline
    else:
      Readiness.ready
  of Readiness.offline:
    # A bare connection is not enough to come back: a peer that accepts and resets
    # would flip the state on each attempt.
    if not r.hasBootstrap or i.answered: Readiness.ready else: Readiness.offline

proc new*(
    T: type ReadinessPoll,
    node: InnerNode,
    rules: ReadinessRules,
    onChange: ReadinessChanged,
    cadence = DefaultCadence,
): ReadinessPoll =
  ReadinessPoll(
    node: node,
    rules: rules,
    cadence: cadence,
    onChange: onChange,
    state: Readiness.starting,
  )

func state*(p: ReadinessPoll): Readiness =
  p.state

func probeRounds*(p: ReadinessPoll): int =
  ## Probe rounds started so far.
  p.rounds

func probeAnswers*(p: ReadinessPoll): int =
  ## Probes answered so far.
  p.answers

proc set(p: ReadinessPoll, state: Readiness) =
  if state != p.state:
    p.state = state
    p.onChange(state)

proc counted(p: ReadinessPoll): bool =
  ## A connected peer counts as evidence, unless its last probe failed or its probe is
  ## in flight.
  for peer in p.node.connectedPeers():
    if peer notin p.failing and peer notin p.inFlight:
      return true
  false

proc step(p: ReadinessPoll, now: Moment, connected: bool) =
  let answered = p.answered
  p.answered = false
  if connected or answered:
    p.lastEvidence = now
  p.set(
    p.state.next(
      ReadinessInputs(
        connected: connected,
        answered: answered,
        sinceStart: now - p.began,
        sinceEvidence: now - p.lastEvidence,
      ),
      p.rules,
    )
  )

proc runRound(p: ReadinessPoll) {.async: (raises: [CancelledError]).} =
  inc p.rounds
  let targets = p.node.probeTargets(p.cadence.probeFanOut)
  var probes: seq[Future[bool]]
  for target in targets:
    p.inFlight.incl target.peerId
    probes.add p.node.probe(target)
  try:
    await allFutures(probes)
  except CancelledError as exc:
    for probe in probes:
      await noCancel probe.cancelAndWait()
    p.inFlight.clear()
    raise exc

  var answered = false
  for i, target in targets:
    p.inFlight.excl target.peerId
    if probes[i].completed() and probes[i].value():
      answered = true
      inc p.answers
      p.failing.excl target.peerId
    else:
      p.failing.incl target.peerId
  let now = Moment.now()
  p.nextProbe =
    now + (
      if p.state == Readiness.offline: p.cadence.offlineProbeEvery
      else: p.cadence.probeEvery
    )
  if answered:
    # Step at once: a reader waiting on `ready` waits one probe, not one tick more.
    p.answered = true
    let connected = p.counted()
    p.step(now, connected)

proc probeIfDue(p: ReadinessPoll, now: Moment, connected: bool) =
  if connected:
    # When the last counted peer goes, the first round comes at once.
    p.nextProbe = now
    return
  if not p.rules.hasBootstrap:
    return
  if not p.round.isNil and not p.round.finished:
    return
  if now < p.nextProbe:
    return
  p.round = p.runRound()

proc tick(p: ReadinessPoll) =
  let
    now = Moment.now()
    connected = p.counted()
  p.step(now, connected)
  p.probeIfDue(now, connected)

proc noteRead*(p: ReadinessPoll) =
  ## A read arrived. While `offline` it starts a probe at once (G427), unless one is
  ## in flight; the read itself still answers not-ready.
  if p.state != Readiness.offline or p.loop.isNil:
    return
  let now = Moment.now()
  p.nextProbe = now
  p.probeIfDue(now, p.counted())

proc run(p: ReadinessPoll) {.async: (raises: [CancelledError]).} =
  # [IMPL] The first tick comes one `tick` after the start, never inside it: the start
  # runs inside `_init`, whose node may already hold a connection from storage's
  # AutoNAT dials, and no event is published before `_init` returns.
  while true:
    await sleepAsync(p.cadence.tick)
    p.tick()

proc start*(p: ReadinessPoll) =
  ## At the start's end, in `starting`; the first tick comes one `tick` later.
  doAssert p.loop.isNil
  p.began = Moment.now()
  p.lastEvidence = p.began
  p.nextProbe = p.began
  p.state = Readiness.starting
  p.loop = p.run()

proc stop*(p: ReadinessPoll) {.async: (raises: []).} =
  ## Cancels the poll and any probe round before the inner node stops (§3.4), so
  ## nothing of the module's own runs after the close, and sets `offline`.
  if not p.loop.isNil:
    await noCancel p.loop.cancelAndWait()
    p.loop = nil
  if not p.round.isNil:
    await noCancel p.round.cancelAndWait()
    p.round = nil
  p.set(Readiness.offline)
