## The lifecycle over the daemon's binaries (plan §7.3; G430, G432): storage_module as a
## `hosted_dynamic` operator instance of logosd, which the orchestrator starts, driven as an
## operator drives it, with `logosctl` and `logosctl call` through `lcn_call`. The builds
## and the daemon configuration are `helpers/hosted.nim`'s; `LCN_DAEMON_DIR` names the
## logosd-nim checkout, and unset, the suite says it did not run.
##
## The cases run in order over one session, as one deployment's life: the status, an
## object through the upload and download sessions, logosd's restart, `storage.stop` then
## `module stop` and `module start`, the host ended mid-upload and then at `storage.stop`'s
## close, and last the poisoning environment, set from the first start on, checked to
## have changed nothing. A case's failure leaves the later ones failing too.
##
## logosd runs with the orchestrator's default restart policy, so a killed host's instance
## is realized again in a new host at once. The cases that end the host tell its end by
## the Runtime's diagnostic in logosd's log, not by the instance's `host-terminated`
## state, which a slow build leaves before a poll sees it.
##
## The host is ended at the close as near as a test of the shipped library can: once the
## close's log line is written, before the stop answers. The close itself takes 0 to 2 ms
## on the Mac, so the end may come just after it returns; a pause inside it would need a
## test build of the module.

import std/[monotimes, os, osproc, posix, streams, strutils, times]

import pkg/unittest2

import ./helpers/hosted

const
  CloseLine = "storage_module: closing the node" ## `innernode.stop`'s, at info
  HostEndedLines = [
    "runtime: the Module Host of " & Instance & " ended unexpectedly",
    "runtime: the Module Host of " & Instance &
      " ended: the carrier to the Module Host failed",
  ]
    ## [DECISIONS G268 (d)] The Runtime's two diagnostics of an end nobody ordered, which
    ## logosd logs at info. Which one a kill gives is a race: on Linux a socket whose other
    ## side ended with frames unread answers ECONNRESET, a failure of the carrier.

let daemonDir = getEnv(DaemonVar)

proc ms(since: MonoTime): int64 =
  (getMonoTime() - since).inMilliseconds

proc host(d: Deployment): Pid =
  ## The storage instance's host, which must run (lcn_call's runs beside it).
  result = d.storageHost()
  doAssert result != 0, "no host holds the storage instance's state"

proc waitLine(d: Deployment, lines: openArray[string], offset: int64, ms: int): bool =
  ## Whether one of `lines` is written to logosd's standard error past `offset` within
  ## `ms`. It reads as soon as the file grows: the caller acts on the line at once.
  let until = getMonoTime() + initDuration(milliseconds = ms)
  var seen = offset
  while getMonoTime() < until:
    let size = getFileSize(d.errPath)
    if size > seen:
      var f = open(d.errPath)
      f.setFilePos(offset)
      let text = f.readAll()
      f.close()
      for line in lines:
        if line in text:
          return true
      seen = size

proc terminated(d: Deployment, pid: Pid, mark: int64): bool =
  ## Whether the killed host `pid` ended and logosd's Runtime saw it end unexpectedly
  ## (HOST-CONFIG, "A host that ends by itself"): the Runtime's diagnostic, which logosd
  ## logs, written past `mark`. Not the instance's `host-terminated` state: the
  ## orchestrator's restart policy, on by default, realizes the instance again in a new
  ## host, and on a slow build it is back to `ready` before a poll sees the state.
  result = pid.gone(ShutdownGraceMs) and d.waitLine(HostEndedLines, mark, CallMs)
  if not result:
    checkpoint("module status: " & d.moduleStatus() & "\nlogosd's log:\n" & d.logText)

if daemonDir.len == 0:
  suite "storage_module over logosd (plan §7.3)":
    test "skipped: LCN_DAEMON_DIR is not set":
      echo "  [skipped] LCN_DAEMON_DIR is not set: the lifecycle over logosd did not run (N-4 plan §7.3)"
      skip()
else:
  let built = prepare(daemonDir)
  echo "  daemon ", built.daemon, " (", built.hosts, "), storage ", built.storage
  var d = newDeployment(built, "n4h")
  let big = content(3 * Mi + 7, "n4.5 hosted big")
  let one = content(1, "n4.5 hosted one")
  var bigCid, oneCid, peerId: string

  suite "storage_module over logosd (plan §7.3)":
    suiteTeardown:
      d.release()
      if not existsEnv("N4_KEEP_HOSTED"):
        removeDir(d.base)

    test "the orchestrator starts it, and logosctl call storage_module storage.status answers ready":
      check d.start()
      check d.waitState("ready")
      check not d.readyStatus().isNil
      let p = d.call("storage.peer_id")
      check not p.isNil
      peerId = p{"peer_id"}.getStr
      check peerId.len > 0

    test "an object uploaded through upload_init, upload_chunk and upload_finalize reads back through download_init and download_chunk":
      let up = d.upload(big)
      bigCid = up.cid
      check up.locator.len > 0
      check d.held(bigCid)
      check d.readBack(bigCid) == big
      oneCid = d.upload(one).cid
      check d.readBack(oneCid) == one
      check d.manifestCids().len == 2

    test "after logosd's restart it comes back ready with no call, with the same peer id and the objects held":
      check d.stopDaemon() == 0
      check d.start()
      check d.waitState("ready")
      check not d.readyStatus().isNil
      check d.call("storage.peer_id"){"peer_id"}.getStr == peerId
      check d.held(bigCid)
      check d.held(oneCid)

    test "storage.stop, then logosctl module stop: the instance is unloaded inside the stop deadline, and module start brings it back":
      let pid = d.host()
      let s = d.call("storage.stop")
      check not s.isNil
      check s{"discovery_stopped"}.getBool
      check d.call("storage.status"){"node"}.getStr == "stopped"
      let began = getMonoTime()
      let r = d.ctl("module", "stop", Module, "--instance", Instance)
      check r.code == 0
      check d.waitState("unloaded")
      let took = ms(began)
      echo "  module stop to unloaded after storage.stop: ", took, " ms"
      check took < StopDeadlineMs
      check pid.gone(ShutdownGraceMs)
      check d.storageHost() == 0
      # The stop is the instance's intent until a start: logosd's next start leaves it
      # unloaded. `module start` realizes it again, a new node over the same state.
      check d.ctl("module", "start", Module, "--instance", Instance).code == 0
      check d.waitState("ready")
      check not d.readyStatus().isNil
      check d.call("storage.peer_id"){"peer_id"}.getStr == peerId
      check d.held(bigCid)

    test "the host ended mid-upload: after a restart the finished objects are held and readable, and the unfinished upload has no manifest":
      let manifests = d.manifestCids()
      let unfinished = d.upload(content(3 * Mi, "n4.5 hosted unfinished"), chunks = 2)
      check unfinished.cid.len == 0
      let pid = d.host()
      let mark = getFileSize(d.errPath)
      check kill(pid, SIGKILL) == 0
      check d.terminated(pid, mark)
      check d.stopDaemon() == 0
      check d.start()
      check d.waitState("ready")
      check not d.readyStatus().isNil
      check d.call("storage.peer_id"){"peer_id"}.getStr == peerId
      check d.manifestCids() == manifests
      check d.readBack(bigCid) == big
      check d.readBack(oneCid) == one
      # The session went with the host.
      let c = d.ctl(
        "call", Module, "storage.upload_finalize", "session=" & unfinished.session
      )
      check "session-unknown" in c.stdout

    test "the host ended at storage.stop's close, before the stop answered: after a restart the node starts and its repository is consistent":
      let manifests = d.manifestCids()
      let pid = d.host()
      let mark = getFileSize(d.errPath)
      let stop = d.startCall("storage.stop")
      let inClose = d.waitLine([CloseLine], mark, CallMs)
      check kill(pid, SIGKILL) == 0
      check inClose
      # The stop never answered: the host ended between the close's start and the answer.
      let answer = stop.outputStream.readAll()
      let code = stop.waitForExit()
      stop.close()
      checkpoint("storage.stop: exit " & $code & ": " & answer)
      check code != 0
      check "\"discovery_stopped\"" notin answer
      check d.terminated(pid, mark)
      check d.stopDaemon() == 0
      check d.start()
      check d.waitState("ready")
      check not d.readyStatus().isNil
      check d.call("storage.peer_id"){"peer_id"}.getStr == peerId
      check d.manifestCids() == manifests
      check d.readBack(bigCid) == big
      check d.readBack(oneCid) == one

    test "the poisoning environment changed nothing: no directory it names was written, and the node kept its configuration":
      check d.poisonUntouched()
      let dir = d.call("storage.data_dir"){"path"}.getStr
      check dir.startsWith(d.session / "state")
      check fileExists(dir / "key")
      let dbg = d.call("storage.debug")
      check not dbg.isNil
      check dbg{"addrs"}.len > 0
      for a in dbg{"addrs"}:
        check a.getStr.startsWith("/ip4/127.0.0.1/")
      # Not STORAGE_LISTEN_PORT's 1, and still extip at 127.0.0.1, not STORAGE_NAT's.
      check "10.9.9.9" notin $dbg
      check "/tcp/1/" notin $dbg
