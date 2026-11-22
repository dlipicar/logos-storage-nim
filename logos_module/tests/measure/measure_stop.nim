## §3.8's measurements of the inner node's stop (plan §3.8, before G430 fixes its
## figures). Not part of the suite: each case takes minutes. Run one case per process:
##
##   measure_stop holder-late [stopAtS] [bootstrapTimeoutS] [nat]
##     a node whose only bootstrap node is a stalled holder. Storage's `start` returns
##     once its AutoNAT dial to the holder gives up, and the program reports when; the
##     stop comes `stopAtS` later (default 10 s), with Kademlia's own bootstrap dial in
##     flight. With `bootstrapTimeoutS`, Kademlia's bootstrap timeout is set to it
##     before the node starts (the withdrawn trial of a shorter `bootstrapTimeout`;
##     storage's own is `bucketRefreshTime`, 10 min). After the stop's 5 s, the program
##     waits for Kademlia's stop to end and reports when. `nat` is `extip:127.0.0.1`
##     (the default, spike S3's configuration) or another `--nat` value.
##   measure_stop leave [limitS]
##     how long a seeder that stopped stays in a node's routing table.
##   measure_stop watch [upS]
##     the routing table against libp2p's connected peers, among a seeder and two
##     peers for `upS`, then for 120 s after the seeder stops (readiness's offline rule).
##   measure_stop live [peers] [upS] [rounds]
##     `peers` helper peers on threads of their own (a seeder and peers bootstrapped
##     from it). In each round a node bootstrapped from the seeder runs for
##     `upS`, then stops: how often a stop meets a dial in flight.
##
## Nothing is sent to the LAN's router: every node is `extip:127.0.0.1` by default, with
## loopback bootstrap nodes, so storage builds no port mapper. A `nat` argument of
## `auto` would build one: never on the LAN.

import std/[importutils, os, strutils]
from std/times import now, format

import pkg/chronos
import pkg/confutils
import pkg/libp2p/protocols/protocol
from pkg/libp2p/switch import connectedPeers
import pkg/questionable/results

import pkg/storage/discovery
import pkg/storage/node

import ../../src/module/innernode
import ../../src/module/logsink
import ../helpers/holder
import ../helpers/seeder

proc tmpRoot(): string =
  getTempDir() / "n4-measure"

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

proc say(msg: string) =
  echo now().format("HH:mm:ss"), " ", msg

proc listen(
    node: InnerNode, bootstrapTimeout: Duration
): Future[void] {.async: (raises: [CatchableError]).} =
  ## `InnerNode.start`, with Kademlia's bootstrap timeout set between
  ## `StorageServer.new` and its start when `bootstrapTimeout` is not zero.
  if bootstrapTimeout == ZeroDuration:
    (await node.start()).tryGet()
    return
  privateAccess(InnerNode)
  checkStateDir(node.stateDir).tryGet()
  let server = StorageServer.new(node.conf, loadKey(node.stateDir).tryGet())
  server.node.discovery.kad.config.bootstrapTimeout = bootstrapTimeout
  node.server = server
  await server.start()

proc holderLate(stopAt, bootstrapTimeout: Duration, nat: string) {.async.} =
  let stalled = startHolder()
  let node = InnerNode.new(
    load(freshDir("holder-late"), @["--nat=" & nat, "--bootstrap-node=" & stalled.spr])
  )
  let startBegan = Moment.now()
  await node.listen(bootstrapTimeout)
  say "started at nat " & nat & " after " & $(Moment.now() - startBegan).milliseconds &
    " ms; bootstrap timeout " & $bootstrapTimeout & "; stop in " & $stopAt
  var last = 0
  let t0 = Moment.now()
  while Moment.now() - t0 < stopAt:
    await sleepAsync(500.milliseconds)
    if stalled.accepts != last:
      last = stalled.accepts
      say "holder accepts " & $last & " at " & $(Moment.now() - t0).milliseconds & " ms"
  say "holder accepts " & $stalled.accepts & ", open " & $openCounters()

  let began = Moment.now()
  let report = await node.stop()
  say "stop returned: total " & $report.totalMs & " ms (stop " & $report.stopMs &
    ", close " & $report.closeMs & "), kad stopped " & $report.kadStopped &
    ", open after " & $report.openAfter & ", holder accepts " & $stalled.accepts

  while node.stillStopping and Moment.now() - began < 480.seconds:
    await sleepAsync(1.seconds)
  say "kad stop ended " & $(not node.stillStopping) & " after " &
    $(Moment.now() - began).milliseconds & " ms from the stop; open " & $openCounters() &
    ", holder accepts " & $stalled.accepts
  stalled.stop()

proc leave(limit: Duration) {.async.} =
  ## How long a seeder that stopped stays in a node's routing table.
  let seed = startSeeder(freshDir("leave-seed"), 0)
  let node = InnerNode.new(
    load(freshDir("leave"), @["--nat=extip:127.0.0.1", "--bootstrap-node=" & seed.spr])
  )
  (await node.start()).tryGet()
  while node.peerCount == 0:
    await sleepAsync(100.milliseconds)
  say "table " & $node.peerCount & " peers; stopping the seeder"
  seed.stop()
  let t0 = Moment.now()
  while node.peerCount > 0 and Moment.now() - t0 < limit:
    await sleepAsync(1.seconds)
  say "table " & $node.peerCount & " peers " & $(Moment.now() - t0).seconds &
    " s after the seeder stopped"
  let report = await node.stop()
  say "stop total " & $report.totalMs & " ms, kad stopped " & $report.kadStopped &
    ", open after " & $report.openAfter

proc watch(up: Duration) {.async.} =
  ## The routing table against libp2p's connected peers, for readiness's offline rule:
  ## among a seeder and two peers, then after the seeder stops.
  var helpers: seq[HelperPeer]
  helpers.add startSeeder(freshDir("watch-seed"), 0)
  for i in 1 .. 2:
    helpers.add startPeer(
      freshDir("watch-peer" & $i),
      @[
        "--nat=extip:127.0.0.1",
        "--listen-ip=127.0.0.1",
        "--listen-port=0",
        "--bootstrap-node=" & helpers[0].spr,
      ],
    )
  let node = InnerNode.new(
    load(
      freshDir("watch"),
      @["--nat=extip:127.0.0.1", "--bootstrap-node=" & helpers[0].spr],
    )
  )
  (await node.start()).tryGet()
  proc connected(): int =
    node.server.node.switch.connectedPeers().len

  let t0 = Moment.now()
  while Moment.now() - t0 < up:
    await sleepAsync(10.seconds)
    say "up " & $(Moment.now() - t0).seconds & " s: table " & $node.peerCount &
      ", connected " & $connected()
  helpers[0].stop()
  let t1 = Moment.now()
  say "seeder stopped"
  while Moment.now() - t1 < 120.seconds:
    await sleepAsync(5.seconds)
    say "after " & $(Moment.now() - t1).seconds & " s: table " & $node.peerCount &
      ", connected " & $connected()
  let report = await node.stop()
  say "stop total " & $report.totalMs & " ms, kad stopped " & $report.kadStopped &
    ", open after " & $report.openAfter
  for h in helpers[1 ..^ 1]:
    h.stop()

proc live(peers: int, up: Duration, rounds: int) {.async.} =
  var helpers: seq[HelperPeer]
  helpers.add startSeeder(freshDir("seed"), 0)
  for i in 1 ..< peers:
    helpers.add startPeer(
      freshDir("peer" & $i),
      @[
        "--nat=extip:127.0.0.1",
        "--listen-ip=127.0.0.1",
        "--listen-port=0",
        "--bootstrap-node=" & helpers[0].spr,
      ],
    )
  say $peers & " helper peers up"

  var met = 0
  for round in 1 .. rounds:
    let node = InnerNode.new(
      load(
        freshDir("live" & $round),
        @["--nat=extip:127.0.0.1", "--bootstrap-node=" & helpers[0].spr],
      )
    )
    (await node.start()).tryGet()
    await sleepAsync(up)
    let peersSeen = node.peerCount
    let report = await node.stop()
    if not report.kadStopped or report.openAfter.len > 0:
      inc met
    say "round " & $round & ": table " & $peersSeen & " peers; stop total " &
      $report.totalMs & " ms (stop " & $report.stopMs & ", close " & $report.closeMs &
      "), kad stopped " & $report.kadStopped & ", open after " & $report.openAfter
    while node.stillStopping:
      await sleepAsync(1.seconds)

  say "stops that met a dial in flight: " & $met & " of " & $rounds
  for h in helpers:
    h.stop()

when isMainModule:
  discard setupLogSink(
    when defined(n4TestLogs): LogSinkFormat.Text else: LogSinkFormat.None, "info"
  )
  let args = commandLineParams()
  proc arg(i: int, default: int): int =
    if args.len > i:
      parseInt(args[i])
    else:
      default

  case (if args.len > 0: args[0] else: "")
  of "holder-late":
    waitFor holderLate(
      arg(1, 10).seconds,
      arg(2, 0).seconds,
      if args.len > 3:
        args[3]
      else:
        "extip:127.0.0.1",
    )
  of "leave":
    waitFor leave(arg(1, 900).seconds)
  of "watch":
    waitFor watch(arg(1, 300).seconds)
  of "live":
    waitFor live(arg(1, 3), arg(2, 180).seconds, arg(3, 5))
  else:
    quit "usage: measure_stop holder-late [stopAtS] [bootstrapTimeoutS] [nat] | leave [limitS] | watch [upS] | live [peers] [upS] [rounds]"
