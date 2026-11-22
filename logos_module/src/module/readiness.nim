## storage_module's readiness (plan §3.4, G427, G136; STORAGE-FETCH §4).
##
## | State | When |
## |---|---|
## | `starting` | from `_init`'s return until the network phase succeeds |
## | `ready` | with bootstrap nodes: the network phase has ended and the routing table holds a peer. With none: once the network phase ends |
## | `offline` | with bootstrap nodes: the table stays empty for `offlineAfter` after `ready`. Any node: `networkPhaseTimeout` passes in `starting`, the network phase fails, or the inner node is stopped |
## | back to `ready` | when the table fills again |
##
## nim-libp2p 2.3.5's routing table has no hook (S3), so a poll on the module thread
## reads its count once a second. `ready` never waits on `KadDHT.waitBootstrap()`,
## which a stalled bootstrap node holds for minutes. Changes are passed to `onChange`
## (the kit layer publishes them as `fetch_readiness_changed_event`); the first state
## is what `fetch_readiness` answers, and is not passed.

{.push raises: [], gcsafe.}

import pkg/chronos

import ./innernode

type
  Readiness* {.pure.} = enum
    starting = "starting"
    ready = "ready"
    offline = "offline"

  ReadinessRules* = object
    hasBootstrap*: bool
    offlineAfter*: Duration ## `fetch.offline_after_ms`
    networkPhaseTimeout*: Duration ## `fetch.network_phase_timeout_ms`

  ReadinessInputs* = object
    networkPhase*: NetworkPhase
    peers*: int ## the routing table's count
    sinceStart*: Duration ## since the poll began, at the listening phase's end
    emptyFor*: Duration ## how long the table has been empty since it last held a peer

  ReadinessChanged* = proc(state: Readiness) {.gcsafe, raises: [].}

  ReadinessPoll* = ref object
    node: InnerNode
    rules: ReadinessRules
    interval: Duration
    onChange: ReadinessChanged
    state: Readiness
    began: Moment
    lastPeer: Moment
    loop: Future[void]

func connected(i: ReadinessInputs, r: ReadinessRules): bool =
  i.networkPhase == NetworkPhase.succeeded and (not r.hasBootstrap or i.peers > 0)

func next*(state: Readiness, i: ReadinessInputs, r: ReadinessRules): Readiness =
  ## One poll's step. The poll's stop sets `offline` itself.
  if i.networkPhase == NetworkPhase.failed:
    return Readiness.offline

  case state
  of Readiness.starting:
    if i.connected(r):
      Readiness.ready
    elif i.sinceStart >= r.networkPhaseTimeout:
      Readiness.offline
    else:
      Readiness.starting
  of Readiness.ready:
    if r.hasBootstrap and i.peers == 0 and i.emptyFor >= r.offlineAfter:
      Readiness.offline
    else:
      Readiness.ready
  of Readiness.offline:
    if i.connected(r): Readiness.ready else: Readiness.offline

proc new*(
    T: type ReadinessPoll,
    node: InnerNode,
    rules: ReadinessRules,
    onChange: ReadinessChanged,
    interval = 1.seconds,
): ReadinessPoll =
  ReadinessPoll(
    node: node,
    rules: rules,
    interval: interval,
    onChange: onChange,
    state: Readiness.starting,
  )

func state*(p: ReadinessPoll): Readiness =
  p.state

proc set(p: ReadinessPoll, state: Readiness) =
  if state != p.state:
    p.state = state
    p.onChange(state)

proc tick(p: ReadinessPoll) =
  let
    now = Moment.now()
    peers = p.node.peerCount()
  if peers > 0:
    p.lastPeer = now
  p.set(
    p.state.next(
      ReadinessInputs(
        networkPhase: p.node.networkPhase,
        peers: peers,
        sinceStart: now - p.began,
        emptyFor: now - p.lastPeer,
      ),
      p.rules,
    )
  )

proc run(p: ReadinessPoll) {.async: (raises: [CancelledError]).} =
  while true:
    p.tick()
    await sleepAsync(p.interval)

proc start*(p: ReadinessPoll) =
  ## At the listening phase's end, with the network phase started.
  doAssert p.loop.isNil
  p.began = Moment.now()
  p.lastPeer = p.began
  p.state = Readiness.starting
  p.loop = p.run()

proc stop*(p: ReadinessPoll) {.async: (raises: []).} =
  ## Cancels the poll before the inner node stops (§3.4), so nothing of the module's
  ## own runs after the close, and sets `offline`.
  if not p.loop.isNil:
    await noCancel p.loop.cancelAndWait()
    p.loop = nil
  p.set(Readiness.offline)
