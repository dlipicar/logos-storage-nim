## test_env_switches (plan §4.1, §7.1; the owner's item E; spike S6, S8): the two
## environment variables the module's paths read change nothing but log output.
## - `NO_COLOR`, by running: a hosted instance with `NO_COLOR=1` through
##   `module_host_env`, beside one without it. Neither's log has a colour escape, since
##   the module writes plain text when its standard error is not a terminal, and both
##   answer readiness, a read and `storage.status` alike. Needs `LCN_DAEMON_DIR`
##   (`helpers/hosted.nim`); unset, that case says it did not run.
## - `DEBUG`, by reading: libplum's switch is read only when port mapping starts, never at
##   `extip`, and no test runs port mapping (the owner's ruling: nothing is sent to the
##   LAN's router), so running cannot show anything. Its check is S6's source list as a
##   static test: every environment or home lookup in storage, the module and the
##   packages they are built with is one S6 read, and the only `DEBUG` read is in
##   `initPlum`, port mapping's start.
## - The libp2p extensions storage's switch set names are registered in this build (S8).

import std/[algorithm, os, sequtils, strutils]

import pkg/unittest2
import pkg/libp2p/[cid, multicodec, multihash]

import ./helpers/hosted

const
  Lookups =
    ["getEnv", "existsEnv", "envPairs", "getHomeDir", "getConfigDir", "getCacheDir"]
  ## Directories that no module path compiles.
  Skipped = [
    "tests", "test", "examples", "example", "tools", "docs", "doc", "benchmarks",
    "testing",
  ]
  ## The same, for directories that only a package's whole source tree has (Nix's
  ## `nimbledeps`): Nimble's installs leave them out.
  SkippedTrees =
    ["constantine/benchmarks-threadpool/", "libp2p/interop/", "libp2p/simulation/"]
  ## [S6] Each lookup, as `<package>/<path>: <line>`, and why it is harmless.
  S6 = [
    (
      "storage/conf.nim: getHomeDir() / dataDir",
      "defaultDataDir(): only confutils' defaults and StorageConf.load call it, never the module",
    ),
    (
      "storage/nat.nim: if getEnv(\"DEBUG\") == \"1\": PlumLogLevel.Verbose else: PlumLogLevel.None",
      "libplum's log level, at port mapping's start (`initPlum`)",
    ),
    ("chronicles/chronicles/log_output.nim: when declared(getEnv):", "NO_COLOR, below"),
    (
      "chronicles/chronicles/log_output.nim: getEnv(\"NO_COLOR\").len > 0",
      "colours off in text output",
    ),
    (
      "chronos/chronos/asyncproc.nim: from std/os import quoteShell, quoteShellWindows, quoteShellPosix, envPairs",
      "process spawning, which storage never does",
    ),
    (
      "chronos/chronos/asyncproc.nim: export quoteShell, quoteShellWindows, quoteShellPosix, envPairs",
      "the same",
    ),
    (
      "chronos/chronos/asyncproc.nim: for key, value in envPairs(): inc(res)",
      "the same",
    ),
    ("chronos/chronos/asyncproc.nim: for key, value in envPairs():", "the same"),
    ("confutils/confutils.nim: if existsEnv(envKey):", "load only"),
    ("confutils/confutils.nim: let envContent = getEnv(envKey)", "load only"),
    (
      "confutils/confutils/shell_completion.nim: let comp_line = os.getEnv(\"COMP_LINE\")",
      "shell completion only",
    ),
    (
      "confutils/confutils/shell_completion.nim: parseInt(os.getEnv(\"COMP_POINT\", \"0\"))",
      "shell completion only",
    ),
    (
      "libp2p/libp2p/utils/debug.nim: getHomeDir() / libp2p_dump_dir",
      "compiled only with -d:libp2p_dump",
    ),
  ]

let tree = currentSourcePath().parentDir.parentDir.parentDir

proc packageDirs(): seq[(string, string)] =
  ## Each package `nimble.paths` names, with its name: storage's, the module's, and the
  ## installed ones (`pkgs2/<name>-<version>-<checksum>`).
  result.add(("storage", tree / "storage"))
  result.add(("logos_module", tree / "logos_module" / "src"))
  for line in readFile(tree / "nimble.paths").splitLines:
    let at = line.find("/pkgs2/")
    if at < 0:
      continue
    let dir = line[line.find('"') + 1 ..< line.rfind('"')]
    let leaf = dir.extractFilename
    let parts = leaf.rsplit('-', maxsplit = 2)
    if parts[0] == "unittest2":
      continue # test binaries only (S6)
    result.add((parts[0], dir))

proc namesLookup(line: string): bool =
  ## Whether the line names one of `Lookups` as a whole word.
  for w in Lookups:
    var at = line.find(w)
    while at >= 0:
      let before = at == 0 or line[at - 1] notin IdentChars
      let after = at + w.len >= line.len or line[at + w.len] notin IdentChars
      if before and after:
        return true
      at = line.find(w, at + 1)

proc lookupHits(): seq[string] =
  ## Every line of a Nim source in those packages that names a lookup, as
  ## `<package>/<path>: <line>`. (Storage builds without PCRE, so no `re`.)
  for (name, dir) in packageDirs():
    for path in walkDirRec(dir, relative = true):
      if not path.endsWith(".nim") or path.split(DirSep).anyIt(it in Skipped):
        continue
      if SkippedTrees.anyIt((name & "/" & path.replace(DirSep, '/')).startsWith(it)):
        continue
      for line in lines(dir / path):
        if line.namesLookup:
          result.add(name & "/" & path & ": " & line.strip)
  result.sort()

suite "the environment: two log switches (plan §4.1)":
  test "DEBUG by reading: every lookup on the module's paths is one S6 read, and DEBUG is read only in initPlum":
    var known: seq[string]
    for (hit, why) in S6:
      known.add(hit)
    known.sort()
    let hits = lookupHits()
    for h in hits:
      if h notin known:
        checkpoint(
          "a lookup S6 did not read (read it, then add it here with the reason): " & h
        )
    for k in known:
      if k notin hits:
        checkpoint("S6's lookup is gone or changed (re-read it): " & k)
    check hits == known

    # The one DEBUG read is inside port mapping's start, which only `nat = auto` runs.
    let nat = readFile(tree / "storage" / "nat.nim").splitLines
    var inside = ""
    var reads = 0
    for line in nat:
      if line.startsWith("method ") or line.startsWith("proc "):
        inside = line
      if "\"DEBUG\"" in line:
        inc reads
        check inside.startsWith("method initPlum*(")
    check reads == 1

  test "NO_COLOR by running: a hosted instance with NO_COLOR=1 answers as one without it, and neither log has a colour escape":
    let daemon = getEnv(DaemonVar)
    if daemon.len == 0:
      echo "  [skipped] LCN_DAEMON_DIR is not set: NO_COLOR's hosted case did not run (N-4 plan §7.1)"
      skip()
    else:
      let built = prepare(daemon)
      let data = content(Mi + 3, "n4.5 no-color")
      # Each instance's status and whether its read matched; not the bytes, which a
      # failure would print.
      var answers: seq[(string, string, bool)]
      for (name, env) in [
        ("n4e", newSeq[(string, string)]()), ("n4c", @[("NO_COLOR", "1")])
      ]:
        checkpoint(name)
        var d = newDeployment(built, name, env)
        try:
          check d.start()
          check d.waitState("ready")
          let s = d.readyStatus()
          check not s.isNil
          let cid = d.upload(data).cid
          answers.add(
            (s{"node"}.getStr, s{"readiness"}.getStr, d.readBack(cid) == data)
          )
          let log = d.logText
          check '\e' notin log
          check "storage_module" in log # the module's own lines are there
        finally:
          d.release()
          removeDir(d.base)
      check answers.len == 2
      check answers[0] == ("running", "ready", true)
      check answers[1] == answers[0]

suite "the switch set's libp2p extensions are registered (S8)":
  test "storage's multicodecs, and its content ids":
    let text = readFile(tree / "storage" / "multicodec_exts.nim")
    var names: seq[string] # each `("<name>", 0x…)` of its list
    var at = text.find("(\"")
    while at >= 0:
      let close = text.find('"', at + 2)
      if close > 0 and text.continuesWith("\", 0x", close):
        names.add(text[at + 2 ..< close])
      at = text.find("(\"", at + 1)
    check names.len >= 3
    let contentIds = readFile(tree / "storage" / "contentids_exts.nim")
    let mh = MultiHash.digest("sha2-256", [1'u8, 2, 3]).get
    for n in names:
      checkpoint(n)
      check MultiCodec.codec(n) != InvalidMultiCodec
      if ("\"" & n & "\"") in contentIds:
        check Cid.init(CIDv1, MultiCodec.codec(n), mh).isOk
