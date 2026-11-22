## storage_module's inner node (plan §3.4 and §3.8; G427, G430): the state directory,
## the key, the `StorageServer`, its two phases, and its stop in §3.8's order.
##
## It imports no SDK module: the kit layer maps these results to the module's answers.
## Everything here runs on the module thread (plan §3.2), and one `StorageServer` at a
## time lives on it (S4: taskpools keeps its root worker in a threadvar).

{.push raises: [], gcsafe.}

import std/[algorithm, os, sequtils, sets, tables]

import pkg/chronos
import pkg/questionable/results
import pkg/libp2p/peerid
import pkg/libp2p/routing_record
from pkg/libp2p/switch import connectedPeers
from pkg/libp2p/protocols/kademlia import stop
from pkg/libp2p/protocols/kademlia/find import lookupCheck
# `StorageServer.new` is generic (`T: type`), so it is instantiated here, and its
# `ManifestProtocol.new` assigns `self.codec`: libp2p's `codec=` must be in scope.
import pkg/libp2p/protocols/protocol
from pkg/libp2p/protocols/kademlia/routing_table import peerCount

import pkg/storage/conf
import pkg/storage/discovery
import pkg/storage/logutils
import pkg/storage/node
import pkg/storage/storage
from pkg/storage/utils/fileutils import checkAndCreateDataDir
from pkg/storage/utils/keyutils import setupKey

export conf, storage

const
  KeyFileName* = "key"
    ## `<state>/key`, made at the first start and never overwritten (§4.1)
  StopBudget* = 5.seconds
    ## §3.8: the stop waits for Kademlia's stop until this long after it began.

type
  StillStoppingError* = object of CatchableError
    ## `storage.start`'s `still-stopping`: the last stop's Kademlia stop still runs.

  UncleanStopError* = object of CatchableError
    ## `storage.start`'s `unclean-stop`: the last node's stop or close failed, so it may
    ## still hold the stores, a socket or a loop. A new node on this thread would open
    ## the same repository beside it, so the instance must be released instead.

  NetworkPhase* {.pure.} = enum
    notStarted
    running
    succeeded
    failed

  InnerNode* = ref object
    conf: StorageConf
    server: StorageServer
    networkFut: Future[void]
    networkPhase: NetworkPhase
    networkError: string
    kadStop: Future[void] ## the last stop's `kad.stop()`, which may still run
    unclean: string
      ## Set when a stop, a close or a failed listen's close failed; never cleared.
      ## Storage's own rollback and `close` (L1) should leave it unset: it is the
      ## backstop for a path nobody has found (Fable, storage-partial-start.md §3).

  StopReport* = object
    hadServer*: bool ## false: there was no node to stop
    kadStopped*: bool ## Kademlia's stop ended inside the budget
    networkJoined*: bool ## the network phase had ended by then too
    stopError*, closeError*: string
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

proc new*(T: type InnerNode, conf: StorageConf): InnerNode =
  ## `conf.dataDir` is the module's state directory (D21); `config.nim` sets it.
  InnerNode(conf: conf)

func stateDir*(n: InnerNode): string =
  string(n.conf.dataDir)

func server*(n: InnerNode): StorageServer =
  n.server

func networkPhase*(n: InnerNode): NetworkPhase =
  n.networkPhase

func networkError*(n: InnerNode): string =
  n.networkError

func hasBootstrap*(n: InnerNode): bool =
  n.conf.bootstrapNodes.len > 0

func unclean*(n: InnerNode): string =
  ## Why the last node did not stop cleanly, or "". Once set, `startListening` refuses
  ## and the module reports the failure, so the instance is released and realized
  ## again on a new thread.
  n.unclean

func uncleanFrom*(report: StopReport): string =
  ## The mark a stop's report sets: its stop error and its close error, or "".
  if report.stopError.len > 0:
    result = "stop: " & report.stopError
  if report.closeError.len > 0:
    if result.len > 0:
      result.add "; "
    result.add "close: " & report.closeError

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
  ## this node's address policy, and drops the entry when none passes: at `none` or
  ## `upnp`, storage's policy is `dialableMixAddressPolicy`, so a seed on a private or
  ## loopback address keeps no address once it has been identified.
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
  ## §3.4, the listening phase's first step: the state directory exists, has mode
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

proc discardServer(n: InnerNode) {.async: (raises: []).} =
  ## After a failed listening phase: close what `StorageServer.new` opened.
  if n.server.isNil:
    return
  try:
    await noCancel n.server.close()
  except CatchableError as exc:
    warn "storage_module: closing a node that failed to listen", error = exc.msg
    n.unclean = "close after a failed listen: " & exc.msg
  n.server = nil

proc startListening*(
    n: InnerNode
): Future[?!void] {.async: (raises: [CancelledError]).} =
  ## The listening phase (§3.4): the state directory, the key, `StorageServer.new`,
  ## then L1's `startListening`. It returns when the switch listens.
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

  try:
    n.server = StorageServer.new(n.conf, key)
  except CatchableError as exc:
    return failure("storage_module could not build its node: " & exc.msg)

  n.networkFut = nil
  n.networkPhase = NetworkPhase.notStarted
  n.networkError = ""

  try:
    await n.server.startListening()
  except CancelledError as exc:
    await n.discardServer()
    raise exc
  except CatchableError as exc:
    await n.discardServer()
    return failure("storage_module's node could not start listening: " & exc.msg)

  success()

proc runNetwork(n: InnerNode) {.async: (raises: [CancelledError]).} =
  n.networkPhase = NetworkPhase.running
  try:
    await n.server.startNetwork()
    n.networkPhase = NetworkPhase.succeeded
  except CancelledError as exc:
    n.networkPhase = NetworkPhase.failed
    n.networkError = "cancelled"
    raise exc
  except CatchableError as exc:
    n.networkPhase = NetworkPhase.failed
    n.networkError = exc.msg

proc startNetworkPhase*(n: InnerNode) =
  ## The network phase (§3.4), a tracked future on the module thread: L1's
  ## `startNetwork`, which holds the bootstrap AutoNAT dials and AutoNAT's start.
  ## Readiness then waits for the routing table.
  doAssert not n.server.isNil and n.networkFut.isNil
  n.networkFut = n.runNetwork()

proc stop*(
    n: InnerNode, budget = StopBudget
): Future[StopReport] {.async: (raises: []).} =
  ## §3.8's order, for a destroy and for `storage.stop` after its drain. The caller has
  ## cancelled its transfers and the readiness poll already.
  ## 1. the network phase is cancelled, and joined below;
  ## 2. Kademlia's stop is started, so `switch.stop`'s own call to it returns at once;
  ## 3. `StorageServer.stop`, then `close`: the durable work comes first;
  ## 4. Kademlia's stop and the network phase are awaited until `budget` after the stop
  ##    began, an absolute point. Dials still in flight then are the counted leftover.
  let began = Moment.now()
  var report = StopReport(hadServer: not n.server.isNil)
  if n.server.isNil:
    report.kadStopped = not n.stillStopping
    report.networkJoined = true
    return report

  let network = n.networkFut
  if not network.isNil and not network.finished:
    network.cancelSoon()

  n.kadStop = n.server.node.discovery.kad.stop()

  let stopBegan = Moment.now()
  try:
    await noCancel n.server.stop()
  except CatchableError as exc:
    report.stopError = exc.msg
  report.stopMs = ms(Moment.now() - stopBegan)

  let closeBegan = Moment.now()
  try:
    await noCancel n.server.close()
  except CatchableError as exc:
    report.closeError = exc.msg
  report.closeMs = ms(Moment.now() - closeBegan)
  let mark = uncleanFrom(report)
  if mark.len > 0:
    n.unclean = mark

  var waits = @[FutureBase(n.kadStop)]
  if not network.isNil:
    waits.add FutureBase(network)
  let left = began + budget - Moment.now()
  if left > ZeroDuration:
    try:
      discard await allFutures(waits).withTimeout(left)
    except CancelledError:
      discard

  report.kadStopped = n.kadStop.finished
  report.networkJoined = network.isNil or network.finished
  report.totalMs = ms(Moment.now() - began)
  report.openAfter = openCounters()

  n.server = nil
  n.networkFut = nil
  n.networkPhase = NetworkPhase.notStarted
  return report
