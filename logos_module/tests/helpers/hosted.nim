## storage_module under logosd (plan §7.3, §4.1): the builds, the daemon configuration,
## logosd as a child process, and `logosctl` as an operator runs it. For
## `test_module_hosted` and `test_env_switches`.
##
## `LCN_DAEMON_DIR` names a logosd-nim checkout with its `nimble.paths`, whose sources and
## `nimble.lock` must be committed. The harness builds that commit's logosd, logosctl and
## `liblcn_call`, the logos-module-host of the core it is built with, and the module's
## library against the SDK it is built with (`tools/corebuild.nim`), into
## `logos_module/build/hosted/`: the programs by daemon commit and `N4_HOSTS` (orc, refc
## or orc-release; unset, orc-release for a release test build, else orc: plan §8), the
## library by daemon commit, storage revision and mode. Each is reused while those are the
## same; a storage tree with changes rebuilds the library at each run. Builds of other
## commits or revisions are removed. `N4_MODULE_LIBRARY` names a library built
## elsewhere, the Nix package's, which is run in place of that build.
##
## The daemon configuration (N-6a's model):
## - storage_module `hosted_dynamic`, placement `process`, started by the orchestrator, with
##   its configuration declaration and a provisioned value: loopback, `extip`, no
##   bootstrap node, an `info` text log;
## - `runtime.stop_deadline_ms` 15000 and `shutdown_grace_ms` 20000, storage's figures
##   (§3.8, §4.2);
## - `transport.write_stall_timeout_ms` 10000, so a 1 MiB response is not cut off while
##   the reader drains others (5-3a; core `d89d332`);
## - `runtime.module_host_env`: the poisoning environment (§4.1), each name set in
##   logosd's environment;
## - `capability-authority` with one operator rule: `lcn_call` may discover the module's
##   three contract views and route to and call its primary contract (DAEMON.md §7a,
##   "Grants").
##
## A deployment's directory is under TMPDIR when its endpoints fit `sun_path`, else under
## /tmp (DAEMON.md §2: a session path of at most 75 bytes on macOS, 79 on Linux).

import std/[algorithm, json, monotimes, os, osproc, posix, streams, strutils, times]

import pkg/unittest2

import logos_sdk_common/cbor
import logos_sdk_common/codegen/common_types
import logos_sdk_common/crypto/blake3
import logos_sdk_common/iface/accept

import ../../tools/corebuild

export corebuild, json

const
  DaemonVar* = "LCN_DAEMON_DIR"
  HostsVar* = "N4_HOSTS" ## how the programs are built (`hostBuild`)
  Module* = "storage_module"
  Instance* = "storage"
  CliInstance = "lcn_call" ## [DAEMON.md §7a] the CLI module's reserved instance id
  StopDeadlineMs* = 15_000 ## [plan §3.8, §4.2] storage's stop deadline
  ShutdownGraceMs* = 20_000 ## [plan §4.2] the shared shutdown grace
  WriteStallMs = 10_000 ## as core's harness sets it (d89d332)
  CallMs* = 120_000 ## [IMPL] only bounds a wait for what comes
  Mi* = 1_048_576
  SessionMax = (when defined(macosx): 75 else: 79)
  ## The shared interfaces the module implements, in logos_sdk_common's contracts.
  Interfaces = ["lcn_storage_fetch.cddl", "lcn_metrics_source.cddl"]
  ## What is built from a logosd-nim checkout: its sources, and the lock that names its
  ## core and SDK.
  DaemonSources = [
    "logosd.nim", "logosctl.nim", "lcn_call.nim", "logos_daemon", "config.nims",
    "nimble.lock",
  ]
  ## [plan §4.1] The poisoning environment. Each of these names a directory of the
  ## deployment's, which must stay empty.
  PoisonDirs* = [
    "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
    "XDG_RUNTIME_DIR", "STORAGE_DATA_DIR",
  ]
  ## Storage's own names for its configuration (confutils, prefix `storage`), each with a
  ## value that would show if it were read, and libplum's `DEBUG`. No value reaches the
  ## LAN's router even if read: `extip` makes no port-mapping request.
  PoisonValues* = [
    ("STORAGE_LISTEN_IP", "10.9.9.9"),
    ("STORAGE_LISTEN_PORT", "1"),
    ("STORAGE_NAT", "extip:10.9.9.9"),
    ("STORAGE_LOG_LEVEL", "trace"),
    ("STORAGE_BOOTSTRAP_NODE", "spr:not-a-record"),
    ("STORAGE_MIX_ENABLED", "true"),
    ("DEBUG", "1"),
  ]

type
  Built* = object
    tools*: CoreTools
    library*: string
    daemon*, storage*: string ## the daemon commit and the storage revision
    hosts*: HostBuild
    primary*: seq[byte] ## the module's primary root
    implements*: seq[seq[byte]] ## its interfaces' roots, in `_implements` order

  Ran* = object
    code*: int
    stdout*, stderr*: string

  Deployment* = object
    built*: Built
    base*: string ## the deployment's directory
    session*: string ## `base/s`
    poison*: string ## `base/poison`: one directory per name of `PoisonDirs`
    extraEnv*: seq[(string, string)] ## more names for `module_host_env`, with values
    logosd*: Pid
    running*: bool
    starts*: int
    errPath*: string ## the current logosd's standard error, the hosts' too

var environ {.importc.}: cstringArray

proc hexOf*(b: openArray[byte]): string =
  for x in b:
    result.add(toHex(x, 2).toLowerAscii)

proc bytesOfHex*(s: string): seq[byte] =
  result = newSeq[byte](s.len div 2)
  for i in 0 ..< result.len:
    result[i] = byte(parseHexInt(s[2 * i .. 2 * i + 1]))

proc content*(size: int, seed: string): seq[byte] =
  ## Deterministic bytes: BLAKE3's extendable output over `seed` (as the bundle's).
  result = newSeq[byte](size)
  var h: Blake3Hasher
  h.init()
  h.update(seed)
  h.finish(0, result)

# -- the builds --

proc keepOnly(dir: string, keep: openArray[string]) =
  ## Removes every build in `dir` but `keep`.
  if not dirExists(dir):
    return
  for kind, path in walkDir(dir):
    if kind == pcDir and path.extractFilename notin keep:
      removeDir(path)

proc hostBuild*(): HostBuild =
  ## `N4_HOSTS` (`orc`, `refc` or `orc-release`); unset, orc-release for a release test
  ## build and orc otherwise, so the release library goes with the orc-release hosts
  ## (plan §8).
  let given = getEnv(HostsVar)
  if given.len == 0:
    return (when defined(release): orcRelease else: orc)
  try:
    parseEnum[HostBuild](given)
  except ValueError:
    raise newException(
      CoreBuildError, HostsVar & "=" & given & ": not orc, refc or orc-release"
    )

proc prepare*(daemon: string): Built =
  ## The programs and the module's library for `daemon`'s commit (header).
  let daemon = absolutePath(daemon)
  result.daemon = checkoutCommit(daemon, "logos_daemon", DaemonSources)
  result.storage = storageRevision()
  result.hosts = hostBuild()
  let root = storageTree / "logos_module" / "build" / "hosted"
  let libMode = (when defined(release): "release" else: "debug")
  let libStem = "module-" & result.daemon[0 ..< 12] & "-" & result.storage & "-"
  # The other builds of this daemon and revision stay, for the next leg.
  var keep: seq[string]
  for h in HostBuild:
    keep.add("daemon-" & result.daemon & "-" & $h)
  for m in ["release", "debug"]:
    keep.add(libStem & m)
  keepOnly(root, keep)
  let toolsDir = root / ("daemon-" & result.daemon & "-" & $result.hosts)
  if fileExists(toolsDir / "built"):
    result.tools = coreToolsIn(toolsDir)
  else:
    removeDir(toolsDir)
    result.tools = buildCoreTools(daemon, toolsDir, result.hosts)
    writeFile(toolsDir / "built", result.daemon & "\n")
  let libDir = root / (libStem & libMode)
  result.library = libDir / (DynlibFormat % LibName)
  let given = givenLibrary()
  if given.len > 0:
    # A library built elsewhere (`N4_MODULE_LIBRARY`): copied in at each run, with no
    # `built` mark, so the next run without it builds this tree's own.
    removeDir(libDir)
    createDir(libDir)
    copyFileWithPermissions(given, result.library)
  elif result.storage.endsWith("-dirty") or not fileExists(libDir / "built"):
    removeDir(libDir)
    createDir(libDir)
    let work = getTempDir() / ("n4-hosted-" & $getCurrentProcessId())
    let (lib, _) = buildModuleLibrary(daemon, work)
    copyFileWithPermissions(lib, result.library)
    removeDir(work)
    writeFile(libDir / "built", result.daemon & "\n" & result.storage & "\n")
  # The roots, recomputed from the texts (pins as data): the module's contract with the
  # interfaces as the daemon's SDK has them.
  var docs: seq[string]
  for file in Interfaces:
    docs.add(sdkContract(daemon, file))
  let set = acceptContractSet(
    readFile(storageTree / "logos_module" / "storage_module.cddl"), docs
  ).valueOr:
    raise newException(CoreBuildError, "storage_module's contract set: " & error)
  result.primary = @(set.primary.root)
  for c in set.interfaces:
    result.implements.add(@(c.root))

# -- the daemon configuration --

proc commitmentOf(root: seq[byte]): CborValue =
  toCbor(SchemaCommitment(schema_root: root))

proc artifactOf(id, path: string): CborValue =
  cborMap(
    (cbor"id", cbor(id)),
    (cbor"local_path", cbor(path)),
    (cbor"hash", cbor(fileHash(path))),
    (cbor"hash_suite", cbor(SchemaCommitment().hash_suite)),
  )

proc before(a, b: CborValue): int =
  let (x, y) = (encodeCbor(a), encodeCbor(b))
  for i in 0 ..< min(x.len, y.len):
    if x[i] != y[i]:
      return cmp(x[i], y[i])
  cmp(x.len, y.len)

proc setOf(items: openArray[CborValue]): CborValue =
  ## [AUTHORITY-POLICY.md] An array of the policy is a set: ascending by its elements'
  ## deterministic-CBOR bytes.
  var s = @items
  s.sort(before)
  cborArray(s)

proc callerRule(b: Built): CborValue =
  ## [DAEMON.md §7a, "Grants"] `lcn_call` may discover each view, and route to and call
  ## the primary one.
  let full =
    setOf([cbor"discover", cbor"establish-route", cbor"renew-route", cbor"call"])
  var scopes = @[
    cborMap(
      (cbor"kind", cbor"provider-access"),
      (cbor"contract", commitmentOf(b.primary)),
      (cbor"actions", full),
    )
  ]
  for root in b.implements:
    scopes.add(
      cborMap(
        (cbor"kind", cbor"provider-access"),
        (cbor"contract", commitmentOf(root)),
        (cbor"actions", cborArray(cbor"discover")),
      )
    )
  cborMap(
    (cbor"kind", cbor"allow"),
    (cbor"subject", cborMap((cbor"instances", cborArray(cbor(CliInstance))))),
    (cbor"scopes", setOf(scopes)),
  )

proc hostedConfig*(): CborValue =
  ## The provisioned value: loopback at a free port, `extip`, no bootstrap node, and an
  ## `info` text log, which has the close's line (`innernode.stop`).
  cborMap(
    (
      cbor"network",
      cborMap(
        (cbor"listen_ip", cbor"127.0.0.1"),
        (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
      ),
    ),
    (cbor"log", cborMap((cbor"level", cbor"info"))),
  )

proc hostEnvNames(d: Deployment): seq[string] =
  for n in PoisonDirs:
    result.add(n)
  for (n, _) in PoisonValues:
    result.add(n)
  for (n, _) in d.extraEnv:
    result.add(n)

proc daemonConfig(d: Deployment): CborValue =
  let b = d.built
  let (declaration, _, _) = configurationDeclaration(
    readFile(storageTree / "logos_module" / "storage_module_configuration.cddl")
  )
  var names: seq[CborValue]
  for n in d.hostEnvNames:
    names.add(cbor(n))
  var implements: seq[CborValue]
  for root in b.implements:
    implements.add(commitmentOf(root))
  cborMap(
    (cbor"format", cbor"logos-core-nim.daemon-config.v1"),
    (
      cbor"runtime",
      cborMap(
        (cbor"runtime_instance_id", cbor"assigned-by-init"),
        (cbor"stop_deadline_ms", cbor(uint64(StopDeadlineMs))),
        (cbor"shutdown_grace_ms", cbor(uint64(ShutdownGraceMs))),
        (cbor"module_host", cbor(b.tools.moduleHost)),
        (cbor"module_host_env", cborArray(names)),
      ),
    ),
    (
      cbor"policy",
      cborMap(
        (cbor"kind", cbor"capability-authority"),
        (cbor"source", cbor"operator"),
        (cbor"recovery", cbor(true)),
        (cbor"rules", cborArray(callerRule(b))),
      ),
    ),
    (
      cbor"modules",
      cborArray(
        cborMap(
          (cbor"instance", cbor(Instance)),
          (cbor"module", cbor(Module)),
          (
            cbor"implementation",
            cborMap(
              (cbor"strategy", cbor"hosted_dynamic"),
              (cbor"placement", cbor"process"),
              (cbor"artifact", artifactOf(Module, b.library)),
            ),
          ),
          (cbor"primary_contract", commitmentOf(b.primary)),
          (cbor"implements", cborArray(implements)),
          (cbor"state_assignment", cbor(Instance)),
          (cbor"configuration", cbor(declaration)),
          (cbor"provisioned_configuration", cbor(encodeCbor(hostedConfig()))),
        )
      ),
    ),
    (cbor"orchestration", cborMap((cbor"start", cborArray(cbor(Instance))))),
    (
      cbor"transport",
      cborMap((cbor"write_stall_timeout_ms", cbor(uint64(WriteStallMs)))),
    ),
    (cbor"cli", cborMap((cbor"artifact", artifactOf(CliInstance, b.tools.cliLibrary)))),
  )

# -- processes --

proc spawn(
    exe: string, args: openArray[string], env: seq[string], outPath, errPath: string
): Pid =
  ## `exe args` with `env` only, standard input from /dev/null, standard output and
  ## error to the files. `posix_spawn`, as logosd starts its hosts.
  var fa: Tposix_spawn_file_actions
  doAssert posix_spawn_file_actions_init(fa) == 0
  doAssert posix_spawn_file_actions_addopen(fa, 0, "/dev/null", O_RDONLY, 0) == 0
  doAssert posix_spawn_file_actions_addopen(
    fa, 1, cstring(outPath), O_WRONLY or O_CREAT or O_TRUNC, 0o600
  ) == 0
  doAssert posix_spawn_file_actions_addopen(
    fa, 2, cstring(errPath), O_WRONLY or O_CREAT or O_TRUNC, 0o600
  ) == 0
  var attr: Tposix_spawnattr
  doAssert posix_spawnattr_init(attr) == 0
  let argv = allocCStringArray(@[exe] & @args)
  let envp = allocCStringArray(env)
  let r = posix_spawn(result, cstring(exe), fa, attr, argv, envp)
  deallocCStringArray(argv)
  deallocCStringArray(envp)
  discard posix_spawn_file_actions_destroy(fa)
  discard posix_spawnattr_destroy(attr)
  doAssert r == 0, "posix_spawn " & exe & ": " & $strerror(r)

proc exitOf(status: cint): int =
  if WIFEXITED(status):
    int(WEXITSTATUS(status))
  elif WIFSIGNALED(status):
    128 + int(WTERMSIG(status))
  else:
    -1

proc waitPid(pid: Pid, ms: int): int =
  ## The exit code, or -1 while it still runs at the deadline.
  let until = getMonoTime() + initDuration(milliseconds = ms)
  while true:
    var status: cint
    let r = waitpid(pid, status, WNOHANG)
    if r == pid:
      return exitOf(status)
    if r < 0 or getMonoTime() >= until:
      return -1
    sleep(10)

when defined(macosx):
  proc procListAllPids(
    buf: pointer, size: cint
  ): cint {.importc: "proc_listallpids", header: "<libproc.h>".}

  proc procPidPath(
    pid: cint, buf: pointer, size: uint32
  ): cint {.importc: "proc_pidpath", header: "<libproc.h>".}

  proc procPidInfo(
    pid, flavor: cint, arg: uint64, buf: pointer, size: cint
  ): cint {.importc: "proc_pidinfo", header: "<libproc.h>".}

  proc procPidFdInfo(
    pid, fd, flavor: cint, buf: pointer, size: cint
  ): cint {.importc: "proc_pidfdinfo", header: "<libproc.h>".}

  type
    ProcFdInfo {.importc: "struct proc_fdinfo", header: "<sys/proc_info.h>".} = object
      fd {.importc: "proc_fd".}: int32
      kind {.importc: "proc_fdtype".}: uint32

    VnodeInfoPath {.
      importc: "struct vnode_info_path", header: "<sys/proc_info.h>", incompleteStruct
    .} = object
      path {.importc: "vip_path".}: array[1024, char] # MAXPATHLEN

    VnodeFdInfoWithPath {.
      importc: "struct vnode_fdinfowithpath",
      header: "<sys/proc_info.h>",
      incompleteStruct
    .} = object
      vip {.importc: "pvip".}: VnodeInfoPath

  let
    listFds {.importc: "PROC_PIDLISTFDS", header: "<sys/proc_info.h>".}: cint
    vnodePathInfo {.importc: "PROC_PIDFDVNODEPATHINFO", header: "<sys/proc_info.h>".}:
      cint
    vnodeKind {.importc: "PROX_FDTYPE_VNODE", header: "<sys/proc_info.h>".}: cint

proc openFiles(pid: Pid): seq[string] =
  ## The paths of the files `pid` holds open, as the kernel resolves them.
  when defined(macosx):
    let need = procPidInfo(cint(pid), listFds, 0, nil, 0)
    if need <= 0:
      return
    var fds = newSeq[ProcFdInfo](need div sizeof(ProcFdInfo) + 16)
    let got = procPidInfo(
      cint(pid), listFds, 0, addr fds[0], cint(fds.len * sizeof(ProcFdInfo))
    )
    for i in 0 ..< max(0, int(got)) div sizeof(ProcFdInfo):
      if fds[i].kind == uint32(vnodeKind):
        var info: VnodeFdInfoWithPath
        let size = cint(sizeof(info))
        if procPidFdInfo(cint(pid), fds[i].fd, vnodePathInfo, addr info, size) == size:
          result.add($cast[cstring](addr info.vip.path[0]))
  elif defined(linux):
    for kind, fd in walkDir("/proc" / $pid / "fd"):
      try:
        result.add(expandSymlink(fd))
      except OSError:
        discard # closed meanwhile

proc hostPids*(program: string): seq[Pid] =
  ## The live processes whose executable is `program`: a host's argv is its bare name,
  ## so only the executable tells this build's hosts from another's (core's
  ## `modulehostbuild.nim`).
  let want =
    try:
      expandFilename(program)
    except OSError:
      program
  when defined(macosx):
    var pids = newSeq[cint](16384)
    let n = procListAllPids(addr pids[0], cint(pids.len * sizeof(cint)))
    var buf: array[4096, char]
    for i in 0 ..< min(int(n), pids.len):
      let pid = pids[i]
      if pid > 0 and procPidPath(pid, addr buf[0], uint32(buf.len)) > 0 and
          $cast[cstring](addr buf[0]) == want:
        result.add(Pid(pid))
  elif defined(linux):
    # A zombie's `exe` cannot be read, which leaves zombies out.
    var buf: array[4096, char]
    for kind, path in walkDir("/proc"):
      let name = path.extractFilename
      if kind == pcDir and name.len > 0 and name.allCharsInSet(Digits):
        let n = readlink(cstring(path / "exe"), cast[cstring](addr buf[0]), buf.len)
        if n > 0 and n < buf.len:
          var exe = newString(n)
          copyMem(addr exe[0], addr buf[0], n)
          if exe == want:
            result.add(Pid(parseInt(name)))

proc gone*(pid: Pid, ms: int): bool =
  ## Whether `pid` has ended and been reaped within `ms`.
  let until = getMonoTime() + initDuration(milliseconds = ms)
  while kill(pid, 0) == 0:
    if getMonoTime() >= until:
      return false
    sleep(10)
  true

# -- a deployment --

proc shortBase(name: string): string =
  ## `<TMPDIR or /tmp>/<name>-<pid>`, made fresh, 0700.
  let leaf = name & "-" & $getCurrentProcessId()
  var root = getEnv("TMPDIR", "/tmp").strip(leading = false, chars = {'/'})
  if root.len == 0 or (root / leaf / "s").len > SessionMax:
    root = "/tmp"
  result = root / leaf
  removeDir(result)
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc ctl*(d: Deployment, args: varargs[string]): Ran =
  ## One `logosctl` command on the session, in JSON.
  let p = startProcess(
    d.built.tools.logosctl,
    args = @["--session-dir", d.session, "--json", "--timeout", $CallMs] & @args,
    options = {},
  )
  result.stdout = p.outputStream.readAll()
  result.stderr = p.errorStream.readAll()
  result.code = p.waitForExit()
  p.close()

proc logText*(d: Deployment): string =
  try:
    readFile(d.errPath)
  except IOError:
    ""

proc call*(d: Deployment, meth: string, args: varargs[string]): JsonNode =
  ## `logosctl call storage_module METH ARGS`: the response, or nil with the reason in a
  ## checkpoint.
  let r = d.ctl(@["call", Module, meth] & @args)
  var j: JsonNode
  try:
    j = parseJson(r.stdout)
  except CatchableError:
    discard
  if r.code == 0 and not j.isNil and j{"status"}.getStr == "ok":
    return j{"result"}
  checkpoint("logosctl call " & meth & ": exit " & $r.code & ": " & r.stdout & r.stderr)
  nil

proc startCall*(d: Deployment, meth: string, args: varargs[string]): Process =
  ## The same call, not waited for.
  startProcess(
    d.built.tools.logosctl,
    args =
      @[
        "--session-dir", d.session, "--json", "--timeout", $CallMs, "call", Module, meth
      ] & @args,
    options = {},
  )

proc newDeployment*(
    b: Built, name: string, extraEnv: seq[(string, string)] = @[]
): Deployment =
  ## A session with the daemon configuration (header), written with `logosctl init`.
  result = Deployment(built: b, base: shortBase(name), extraEnv: extraEnv)
  result.session = result.base / "s"
  result.poison = result.base / "poison"
  for n in PoisonDirs:
    createDir(result.poison / n)
  let path = result.base / "daemon-config.cbor"
  writeFile(path, cast[string](encodeCbor(result.daemonConfig())))
  let r = result.ctl("init", "--config", "@" & path)
  doAssert r.code == 0, "logosctl init: " & r.stdout & r.stderr

proc logosdEnv(d: Deployment): seq[string] =
  ## This process's environment with the poisoning names set.
  var set: seq[(string, string)]
  for n in PoisonDirs:
    set.add((n, d.poison / n))
  for (n, v) in PoisonValues:
    set.add((n, v))
  for (n, v) in d.extraEnv:
    set.add((n, v))
  var i = 0
  while environ[i] != nil:
    let kv = $environ[i]
    var keep = true
    for (n, _) in set:
      if kv.startsWith(n & "="):
        keep = false
    if keep:
      result.add(kv)
    inc i
  for (n, v) in set:
    result.add(n & "=" & v)

proc start*(d: var Deployment): bool =
  ## logosd, until its socket answers `status`.
  inc d.starts
  d.errPath = d.base / ("logosd-" & $d.starts & ".err")
  d.logosd = spawn(
    d.built.tools.logosd,
    ["--session-dir", d.session, "--log-level", "info"],
    d.logosdEnv,
    d.base / ("logosd-" & $d.starts & ".out"),
    d.errPath,
  )
  d.running = true
  let until = getMonoTime() + initDuration(milliseconds = CallMs)
  while getMonoTime() < until:
    if waitPid(d.logosd, 0) >= 0:
      d.running = false
      checkpoint("logosd ended at its start:\n" & d.logText)
      return false
    if d.ctl("status").code == 0:
      return true
    sleep(50)
  checkpoint("logosd did not answer status:\n" & d.logText)
  false

proc waitState*(d: Deployment, state: string): bool =
  ## `logosctl module wait` for the instance's `state`.
  let r = d.ctl("module", "wait", Module, "--instance", Instance, "--state", state)
  if r.code != 0:
    checkpoint(
      "module wait " & state & ": exit " & $r.code & ": " & r.stdout & r.stderr &
        "\nlogosd's log:\n" & d.logText
    )
  r.code == 0

proc moduleStatus*(d: Deployment): string =
  ## `logosctl module status`'s output, as text.
  let r = d.ctl("module", "status", Module, "--instance", Instance)
  r.stdout & r.stderr

proc stopDaemon*(d: var Deployment): int =
  ## `logosctl daemon stop --wait`, then logosd's exit code.
  if not d.running:
    return 0
  let r = d.ctl("daemon", "stop", "--wait")
  if r.code != 0:
    checkpoint("daemon stop: " & r.stdout & r.stderr)
  result = waitPid(d.logosd, ShutdownGraceMs + CallMs)
  if result < 0:
    discard kill(d.logosd, SIGKILL)
    discard waitPid(d.logosd, 10_000)
    checkpoint("logosd did not end after daemon stop:\n" & d.logText)
  d.running = false

proc release*(d: var Deployment) =
  ## Ends logosd, and any host of this build left behind.
  if d.running:
    discard d.stopDaemon()
  for pid in hostPids(d.built.tools.moduleHost):
    discard kill(pid, SIGKILL)

proc storageHost*(d: Deployment): Pid =
  ## The storage instance's host while its node runs, 0 if none: of this build's hosts,
  ## the one holding a LevelDB `LOCK` of the node's repository open, under the session's
  ## instance state (`state/modules/`). lcn_call's host runs the same program with the
  ## same arguments and environment (core's `hostsup.nim`, `module_host_env`), so what
  ## the node itself holds open tells them apart. Two such hosts fail the call.
  let modules = expandFilename(d.session / "state" / "modules") & "/"
  var found: seq[Pid]
  for pid in hostPids(d.built.tools.moduleHost):
    for f in openFiles(pid):
      if f.startsWith(modules) and f.extractFilename == "LOCK":
        found.add(pid)
        break
  doAssert found.len <= 1, "hosts holding the node's repository: " & $found
  if found.len == 1:
    result = found[0]

proc readyStatus*(d: Deployment): JsonNode =
  ## `storage.status` once it answers a running node, `ready`, else nil at `CallMs`: with
  ## no bootstrap node, readiness turns `ready` at the poll's first tick, 1 s after `_init`
  ## (README, "Readiness"), so after the instance's own `ready`.
  let until = getMonoTime() + initDuration(milliseconds = CallMs)
  var last: JsonNode
  while getMonoTime() < until:
    last = d.call("storage.status")
    if not last.isNil and last{"node"}.getStr == "running" and
        last{"readiness"}.getStr == "ready":
      return last
    sleep(200)
  checkpoint("storage.status: " & $last)

proc poisonUntouched*(d: Deployment): bool =
  ## Every directory a poisoning name gave is still empty.
  result = true
  for n in PoisonDirs:
    for kind, path in walkDir(d.poison / n):
      checkpoint(n & " was written: " & path)
      result = false

# -- data through the contract --

proc upload*(
    d: Deployment, data: seq[byte], chunks = int.high
): tuple[cid, locator, session: string] =
  ## `upload_init`, then `upload_chunk` with 1 MiB pieces, then `upload_finalize`. With
  ## `chunks`, stops after that many pieces and returns the open session only.
  let init = d.call("storage.upload_init")
  doAssert not init.isNil and init{"session"}.getStr.len == 32, "upload_init"
  result.session = init["session"].getStr
  var (at, sent) = (0, 0)
  while at < data.len and sent < chunks:
    let upTo = min(at + Mi, data.len)
    let piece = d.base / "piece"
    writeFile(piece, cast[string](data[at ..< upTo]))
    let c =
      d.call("storage.upload_chunk", "session=" & result.session, "data=@" & piece)
    doAssert not c.isNil and c{"bytes"}.getBiggestInt == upTo, "upload_chunk"
    at = upTo
    inc sent
  if at < data.len:
    return
  let f = d.call("storage.upload_finalize", "session=" & result.session)
  doAssert not f.isNil and f{"cid"}.getStr.len > 0, "upload_finalize"
  result.cid = f["cid"].getStr
  result.locator = f["locator"].getStr

proc readBack*(d: Deployment, cid: string): seq[byte] =
  ## The object through `download_init` (local) and `download_chunk` until `eof`.
  let init = d.call("storage.download_init", "cid=" & cid, "local=true")
  doAssert not init.isNil and init{"session"}.getStr.len == 32, "download_init"
  let session = init["session"].getStr
  while true:
    let c = d.call("storage.download_chunk", "session=" & session)
    doAssert not c.isNil, "download_chunk"
    result.add(bytesOfHex(c["data"].getStr))
    if c["eof"].getBool:
      break

proc held*(d: Deployment, cid: string): bool =
  let e = d.call("storage.exists", "cid=" & cid)
  not e.isNil and e{"exists"}.getBool

proc manifestCids*(d: Deployment): seq[string] =
  ## Every manifest the store holds, sorted.
  let m = d.call("storage.manifests", "limit=1024")
  doAssert not m.isNil and m{"next"}.isNil, "manifests"
  for e in m["manifests"]:
    result.add(e["cid"].getStr)
  result.sort()
