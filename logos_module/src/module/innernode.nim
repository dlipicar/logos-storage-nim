## storage_module's inner node (plan §3.4 and §3.8; G427, G430): the state directory,
## the key, the `StorageServer`, its start, and its stop in §3.8's order.
##
## It imports no SDK module: the kit layer maps these results to the module's answers.
## Everything here runs on the module thread (plan §3.2), and one `StorageServer` at a
## time lives on it (S4: taskpools keeps its root worker in a threadvar).
##
## Storage is wrapped as it is (the owner's rule, 2026-11-22; G432). Its `start` and
## `stop` leave one defect the module must handle (upstream draft #208): a `start` that
## fails after it armed maintenance's timer leaves `stop` a no-op, and a `stop` that
## fails can skip the timer's stop. `close` then shuts the stores under the armed timer,
## and its next tick crashes the process. After either failure, `stopParts` stops the
## parts itself before `close`. It reads two private fields through `privateAccess`,
## `maintenance` and `mixTransport`, so a rename there fails this module's build. Re-read storage's `start` and `stop` at
## each bump (README).

{.push raises: [], gcsafe.}

import std/[algorithm, importutils, options, os, sequtils, sets, strutils, tables]

import pkg/chronos
import pkg/questionable/results
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
from pkg/libp2p/connmanager import PeerEventKind
from pkg/libp2p/switch import connectedPeers, removePeerEventHandler, stop
from pkg/libp2p/protocols/kademlia import stop
from pkg/libp2p/protocols/kademlia/find import lookupCheck
from pkg/libp2p/protocols/connectivity/autonatv2/service import stop
from pkg/libp2p/services/autorelayservice import isRunning, stop
from pkg/libp2p_mix_transport/transport import stop
# `StorageServer.new` is generic (`T: type`), so it is instantiated here, and its
# `ManifestProtocol.new` assigns `self.codec`: libp2p's `codec=` must be in scope.
import pkg/libp2p/protocols/protocol
from pkg/libp2p/protocols/kademlia/routing_table import peerCount

import pkg/storage/conf
import pkg/storage/discovery
import pkg/storage/logutils
import pkg/storage/node
import pkg/storage/storage
from pkg/storage/blockexchange/engine/engine import detach
from pkg/storage/downloadtransport import DownloadTransport
from pkg/storage/naming/publisher import stop
from pkg/storage/nat import NatConfig, stop
from pkg/storage/serviceproviders import stop
from pkg/storage/stores/maintenance import stop
from pkg/storage/stores/repostore import stop
from pkg/storage/utils/fileutils import checkAndCreateDataDir
from pkg/storage/utils/keyutils import setupKey

import ./natdefault

export conf, storage

const
  KeyFileName* = "key"
    ## `<state>/key`, made at the first start and never overwritten (§4.1)
  StopBudget* = 5.seconds
    ## §3.8: the stop waits for Kademlia's stop until this long after it began.
  SwitchStopBound* = 5.seconds
    ## [G432] `stopParts` races the switch's stop against this, as storage's own `stop`
    ## does with its `SwitchStopTimeout`: a dial abandoned before the stop can hold
    ## `switch.stop` for the dialer's whole timeout.

type
  StillStoppingError* = object of CatchableError
    ## `storage.start`'s `still-stopping`: the last stop's Kademlia stop still runs.

  UncleanStopError* = object of CatchableError
    ## `storage.start`'s `unclean-stop`: the last node's stop or close failed, so it may
    ## still hold the stores, a socket or a loop. A new node on this thread would open
    ## the same repository beside it, so the instance must be released instead.

  InnerNode* = ref object
    conf: StorageConf
    natDefault: bool ## `conf.nat` is the default `extip`, found again at each start
    server: StorageServer
    kadStop: Future[void] ## the last stop's `kad.stop()`, which may still run
    unclean: string
      ## Set when a stop, a close, or the parts' stop or close after a failed start
      ## failed; never cleared. After a failed start, `stopParts` should leave it unset:
      ## it is the backstop for a path nobody has found (Fable,
      ## storage-partial-start.md §3).

  StopReport* = object
    hadServer*: bool ## false: there was no node to stop
    kadStopped*: bool ## Kademlia's stop ended inside the budget
    stopError*: string ## `StorageServer.stop`'s failure
    partsError*: string ## `stopParts`'s failures, after a failed `StorageServer.stop`
    closeError*: string
    stopMs*, closeMs*, totalMs*: int64
    openAfter*: seq[(string, int64)]
      ## chronos's tracker counters still open when the stop returned (§3.8: the dials
      ## in flight at the budget's end, and nothing else)

func ms(d: Duration): int64 =
  d.milliseconds

proc openCounters*(): seq[(string, int64)] =
  ## chronos's tracker counters on this thread whose opens and closes differ:
  ## transports, servers and streams still open.
  for name, counter in getThreadDispatcher().counters:
    if counter.opened != counter.closed:
      result.add((name, int64(counter.opened) - int64(counter.closed)))

proc new*(T: type InnerNode, conf: StorageConf, natDefault = false): InnerNode =
  ## `conf.dataDir` is the module's state directory (D21); `config.nim` sets it. With
  ## `natDefault`, each start replaces `conf.nat`'s address with the default one
  ## found then (`natdefault.nim`): a node that started offline then announces its
  ## interface address from its next start on.
  InnerNode(conf: conf, natDefault: natDefault)

func stateDir*(n: InnerNode): string =
  string(n.conf.dataDir)

func server*(n: InnerNode): StorageServer =
  n.server

func hasBootstrap*(n: InnerNode): bool =
  n.conf.bootstrapNodes.len > 0

func unclean*(n: InnerNode): string =
  ## Why the last node did not stop cleanly, or "". Once set, `start` refuses
  ## and the module reports the failure, so the instance is released and realized
  ## again on a new thread.
  n.unclean

func uncleanFrom*(report: StopReport): string =
  ## The mark a stop's report sets: its stop, parts and close errors, or "".
  for (name, error) in [
    ("stop", report.stopError),
    ("parts", report.partsError),
    ("close", report.closeError),
  ]:
    if error.len > 0:
      if result.len > 0:
        result.add "; "
      result.add name & ": " & error

func stillStopping*(n: InnerNode): bool =
  ## Kademlia's stop from the last stop has not ended: `storage.start` answers
  ## `still-stopping` until it has (§3.8).
  not n.kadStop.isNil and not n.kadStop.finished

proc peerCount*(n: InnerNode): int =
  ## The routing table's peers. Zero without a node. Not readiness's input (G427): the
  ## table holds the bootstrap nodes from construction, unprobed, and a peer leaves it
  ## only an hour after its last useful reply.
  if n.server.isNil:
    0
  else:
    n.server.node.discovery.kad.rtable.peerCount()

proc connectedPeers*(n: InnerNode): seq[PeerId] =
  ## Peers with an open connection, in either direction: readiness's first kind of
  ## evidence (§3.4, G427). Empty without a node.
  if not n.server.isNil:
    result = n.server.node.switch.connectedPeers()

proc probeTargets*(n: InnerNode, count: int): seq[PeerRecord] =
  ## Up to `count` peers for readiness's probe (G427): the routing table's, most
  ## recently seen first, then any bootstrap node not among them.
  ##
  ## [IMPL] A bootstrap node's addresses come from its SPR when the address book has
  ## none. Identify replaces a peer's addresses with the ones it announces, filtered by
  ## this node's address policy, and drops the entry when none passes: when a bootstrap
  ## node or the external address is public, storage's policy is
  ## `dialableMixAddressPolicy`, so a seed on a private or loopback address keeps no
  ## address once it has been identified.
  if n.server.isNil or count <= 0:
    return
  var
    boot: Table[PeerId, PeerRecord]
    taken: HashSet[PeerId]
  for spr in n.conf.bootstrapNodes:
    boot[spr.data.peerId] = spr.data
  var peers = n.server.node.discovery.routingTable().peers
  peers.sort(
    proc(a, b: RoutingPeer): int =
      if a.lastSeen > b.lastSeen:
        -1
      elif a.lastSeen < b.lastSeen:
        1
      else:
        0
  )
  for peer in peers:
    if result.len == count:
      return
    let record =
      if peer.record.addresses.len > 0:
        peer.record
      else:
        boot.getOrDefault(peer.record.peerId, peer.record)
    if record.addresses.len > 0:
      result.add record
      taken.incl record.peerId
  for spr in n.conf.bootstrapNodes:
    if result.len == count:
      return
    if spr.data.peerId notin taken and spr.data.addresses.len > 0:
      result.add spr.data
      taken.incl spr.data.peerId

proc probe*(
    n: InnerNode, peer: PeerRecord
): Future[bool] {.async: (raises: [CancelledError]).} =
  ## Kademlia's own liveness probe (G427): a FIND_NODE for the peer's own key, bounded
  ## by Kademlia's RPC timeout (5 s). True when the peer answers; a reply leaves a
  ## connection behind.
  if n.server.isNil:
    return false
  await n.server.node.discovery.kad.lookupCheck(
    peer.peerId, peer.addresses.mapIt(it.address)
  )

proc checkStateDir*(stateDir: string): ?!void =
  ## §3.4, the start's first step: the state directory exists, has mode
  ## 0700 and can be written, so that `StorageServer.new`'s datastore `expect`s cannot
  ## fire. Storage's own check sets the mode when it differs, as libstorage's does.
  if stateDir.len == 0 or not dirExists(stateDir):
    return failure("storage_module's state directory does not exist: " & stateDir)

  # Storage's check passes a file where the repo directory goes, so the
  # directory is checked after it.
  if not checkAndCreateDataDir(stateDir) or not checkAndCreateDataDir(stateDir / "repo") or
      not dirExists(stateDir / "repo"):
    return failure(
      "storage_module cannot use its state directory, which needs mode 0700: " & stateDir
    )

  let probe = stateDir / ".write-check"
  try:
    writeFile(probe, "")
    removeFile(probe)
  except CatchableError as exc:
    return failure("storage_module cannot write in its state directory: " & exc.msg)

  success()

proc loadKey*(stateDir: string): ?!StoragePrivateKey =
  ## The node's key at `<state>/key` (secp256k1, mode 0600): made at the first start,
  ## then read, never overwritten. Storage's own `setupKey` refuses a key file whose
  ## mode is not 0600.
  without key =? setupKey(stateDir / KeyFileName), err:
    return failure("storage_module cannot use its key at <state>/key: " & err.msg)
  success key

proc stopParts(s: StorageServer): Future[string] {.async: (raises: []).} =
  ## [G432] The remedy for #208: the parts' stops, each guarded on its own, after a
  ## failed `start` or a failed `stop` and before `close`. Each one returns at once on
  ## a part that never started or already stopped (Fable, storage-partial-start.md §1;
  ## re-read at each bump). In order:
  ## 1. bootstrap dials, maintenance, name publisher and service providers first:
  ##    maintenance and namePublisher read the stores that `close` shuts;
  ## 2. the NAT mapper and hole-punch handler, when present (none at `extip`);
  ## 3. mix's transport, its BlockExchange instance and its address mapper, as storage's `stop` does;
  ## 4. AutoRelay when it runs, and AutoNAT when there is one;
  ## 5. the switch, raced against `SwitchStopBound`;
  ## 6. the node (its tracked futures and its engine), then the repo store.
  ## The caller has started Kademlia's stop, so the switch's own call to it returns at
  ## once. Returns the failures, joined, or "". A switch stop that outlasts its bound
  ## is not one: storage's own `stop` only warns of it too.
  privateAccess(StorageServer)
  var failures: seq[string]
  let
    node = s.node
    switch = node.switch

  if not s.bootstrapDials.isNil:
    await noCancel s.bootstrapDials.cancelAndWait()

  if not s.maintenance.isNil:
    await s.maintenance.stop()

  if not s.namePublisher.isNil:
    await s.namePublisher.stop()

  if s.serviceProviders.isSome:
    await s.serviceProviders.get.stop()

  if s.natMapper.isSome:
    s.natMapper.get.stop()

  if s.holePunchHandler.isSome:
    switch.removePeerEventHandler(s.holePunchHandler.get, PeerEventKind.Joined)

  node.discovery.mixPeerTransport = nil
  if not s.mixTransport.isNil:
    try:
      await noCancel s.mixTransport.stop()
    except CatchableError as exc:
      failures.add "mix transport: " & exc.msg
    await node.engine.detach(DownloadTransport.Mix)
    s.mixTransport = nil

  if not s.mixMapper.isNil:
    switch.peerInfo.addressMappers.keepItIf(it != s.mixMapper)
    s.mixMapper = nil

  if s.autoRelayService.isSome and s.autoRelayService.get.isRunning:
    try:
      await noCancel s.autoRelayService.get.stop(switch)
    except CatchableError as exc:
      failures.add "AutoRelay: " & exc.msg

  if s.autonatService.isSome:
    try:
      await noCancel s.autonatService.get.stop(switch)
    except CatchableError as exc:
      failures.add "AutoNAT: " & exc.msg

  let
    switchStop = switch.stop()
    bound = sleepAsync(SwitchStopBound)
  try:
    discard await noCancel race(switchStop, bound)
  except CatchableError as exc:
    failures.add "switch: " & exc.msg
  if not switchStop.finished:
    warn "storage_module: the switch's stop outlasted its bound, continuing",
      bound = SwitchStopBound
  else:
    bound.cancelSoon()
    if not switchStop.completed:
      failures.add "switch: its stop was cancelled"

  try:
    await noCancel node.stop()
  except CatchableError as exc:
    failures.add "node: " & exc.msg

  await s.repoStore.stop()
  failures.join("; ")

proc discardServer(n: InnerNode) {.async: (raises: []).} =
  ## After a failed start: storage's `stop` does nothing then (#208), so the parts are
  ## stopped here, then `close` shuts what `StorageServer.new` opened.
  if n.server.isNil:
    return
  n.kadStop = n.server.node.discovery.kad.stop()
  var mark = ""
  let parts = await noCancel n.server.stopParts()
  if parts.len > 0:
    warn "storage_module: stopping a node that failed to start", error = parts
    mark = "parts after a failed start: " & parts
  try:
    await noCancel n.server.close()
  except CatchableError as exc:
    warn "storage_module: closing a node that failed to start", error = exc.msg
    if mark.len > 0:
      mark.add "; "
    mark.add "close after a failed start: " & exc.msg
  if mark.len > 0:
    n.unclean = mark
  n.server = nil

proc start*(n: InnerNode): Future[?!void] {.async: (raises: [CancelledError]).} =
  ## The start (§3.4), one phase: the state directory, the key, `StorageServer.new`,
  ## then storage's own `start`. It returns when that does, after the bootstrap
  ## AutoNAT dials: a stalled bootstrap node holds it for one dial timeout, about 60 s
  ## (README). The owner's rule (2026-11-22) dropped L1's split.
  if not n.server.isNil:
    return failure("storage_module's node is already built")
  if n.unclean.len > 0:
    return failure(
      newException(
        UncleanStopError,
        "storage_module's last node did not stop cleanly (" & n.unclean &
          "); the instance must be released",
      )
    )
  if n.stillStopping:
    return failure(
      newException(StillStoppingError, "storage_module's last node is still stopping")
    )

  ?checkStateDir(n.stateDir)
  let key = ?loadKey(n.stateDir)

  var conf = n.conf
  if n.natDefault:
    conf.nat =
      NatConfig(hasExtIp: true, extIp: defaultExtIp(conf.listenIp, conf.bootstrapNodes))
    info "storage_module: network.nat is unset, so the node announces its default address",
      address = $conf.nat.extIp

  try:
    n.server = StorageServer.new(conf, key)
  except CatchableError as exc:
    return failure("storage_module could not build its node: " & exc.msg)

  try:
    await n.server.start()
  except CancelledError as exc:
    await n.discardServer()
    raise exc
  except CatchableError as exc:
    await n.discardServer()
    return failure("storage_module's node could not start: " & exc.msg)

  success()

proc stop*(
    n: InnerNode, budget = StopBudget
): Future[StopReport] {.async: (raises: []).} =
  ## §3.8's order, for a destroy and for `storage.stop` after its drain. The caller has
  ## cancelled its transfers and the readiness poll already.
  ## 1. Kademlia's stop is started, so `switch.stop`'s own call to it returns at once;
  ## 2. `StorageServer.stop`; when it fails, `stopParts` (#208, G432);
  ## 3. `close`: the durable work comes first;
  ## 4. Kademlia's stop is awaited until `budget` after the stop began, an absolute
  ##    point. Dials still in flight then are the counted leftover.
  let began = Moment.now()
  var report = StopReport(hadServer: not n.server.isNil)
  if n.server.isNil:
    report.kadStopped = not n.stillStopping
    return report

  n.kadStop = n.server.node.discovery.kad.stop()

  let stopBegan = Moment.now()
  try:
    await noCancel n.server.stop()
  except CatchableError as exc:
    report.stopError = exc.msg
  if report.stopError.len > 0:
    report.partsError = await noCancel n.server.stopParts()
  report.stopMs = ms(Moment.now() - stopBegan)

  # Logged before the close: a stop that hangs there is visible, and the hosted suite
  # ends the host at the close by it (plan §7.3).
  info "storage_module: closing the node"
  let closeBegan = Moment.now()
  try:
    await noCancel n.server.close()
  except CatchableError as exc:
    report.closeError = exc.msg
  report.closeMs = ms(Moment.now() - closeBegan)
  let mark = uncleanFrom(report)
  if mark.len > 0:
    n.unclean = mark

  let left = began + budget - Moment.now()
  if left > ZeroDuration:
    try:
      # Through `allFutures`: `withTimeout` cancels what it wraps, and Kademlia's stop
      # must run on.
      discard await allFutures(@[FutureBase(n.kadStop)]).withTimeout(left)
    except CancelledError:
      discard

  report.kadStopped = n.kadStop.finished
  report.totalMs = ms(Moment.now() - began)
  report.openAfter = openCounters()

  n.server = nil
  return report
