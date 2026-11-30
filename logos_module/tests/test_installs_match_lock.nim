## Every install `nimble.paths` names against storage's `nimble.lock`, and the SDK against
## its pin (plan §2.3's rule 2, §7.1; DECISIONS G436, I128).
##
## Nimble 0.26.2 never compares a lock's checksums with what it installs (S10, draft #191),
## so a stale, wrong or altered install fails this suite, not only a run's setup step:
##
## - **every lock entry:** the directory `nimble.paths` names for it carries the checksum
##   suffix the entry names, through the SDK's `logos_sdk/testing/lockcheck`;
## - **the SDK:** storage's lock does not name it until the lift (I128), so `lockcheck`
##   reports its install as one the lock does not have: that one finding is expected, and
##   the SDK is checked against `logos_module/logos_sdk.pin` instead: exactly one
##   `logos_sdk` install, with the pinned version and checksum; this binary compiled
##   against that directory; and the `lcn-gen` link in `nimbledeps/bin` resolving into it
##   (W2-P's O2 case: the libraries follow `nimble.paths`, the program link follows the
##   last install).

import std/[compilesettings, os, strutils]

import pkg/unittest2
import logos_sdk_common/testing/lockcheck

const
  Module = currentSourcePath.parentDir.parentDir
  Root = Module.parentDir
  PinFile = Module / "logos_sdk.pin"
  SdkName = "logos_sdk"
  CompiledPaths = querySettingSeq(MultipleValueSetting.searchPaths)

proc pinField(text, key: string): string =
  for line in text.splitLines:
    let entry = line.strip
    if entry.len == 0 or entry.startsWith("#") or '=' notin entry:
      continue
    let at = entry.find('=')
    if entry[0 ..< at].strip == key:
      return entry[at + 1 .. ^1].strip
  ""

proc sdkInstalls(pathsText: string): seq[Install] =
  for path in nimblePaths(pathsText):
    var install: Install
    if installOf(path, install) and install.name == SdkName:
      result.add install

proc samePlace(a, b: string): bool =
  ## The same directory once symbolic links are resolved (a worktree's `nimbledeps` is
  ## often a link to another checkout's).
  try:
    expandFilename(a) == expandFilename(b)
  except OSError:
    false

let
  pin = readFile(PinFile)
  pathsText =
    if fileExists(Root / "nimble.paths"):
      readFile(Root / "nimble.paths")
    else:
      ""

suite "the installs against the lock and the SDK's pin":
  test "the pin names a core commit, a version and an install checksum":
    check pinField(pin, "core_commit").len == 40
    check pinField(pin, "version").len > 0
    check pinField(pin, "install_sha1").len == 40

  test "every lock entry has the one install nimble.paths names, with its checksum":
    when not compiles(lockMismatches("", "", srcDirs = [("", "")])):
      # [DECISIONS G468] Nimble lists a fetched package's install and its srcDir both
      # (draft #199): storage's lrucache, merkletree, npeg and zippy. An SDK older than
      # core 1844ef4 counts each pair as two installs, so this check waits for an SDK
      # with G468 (`lockMismatches`' `srcDirs`), and turns on by itself with one.
      checkpoint "the installed logos_sdk's lockcheck predates G468 (core 1844ef4)"
      skip()
    else:
      # The SDK's install is the one finding allowed: storage's lock does not name it
      # until the lift (I128), and lockcheck reports an install the lock lacks.
      var sdkFindings, others: seq[string]
      for f in installMismatches(Root):
        var install: Install
        let dir =
          f.split(": nimble.paths names an install nimble.lock does not have")[0]
        if dir != f and installOf(dir, install) and install.name == SdkName:
          sdkFindings.add f
        else:
          others.add f
      checkpoint others.join("\n")
      check others.len == 0
      check sdkFindings.len == 1

  test "the SDK nimble.paths names is the pinned install":
    let sdks = sdkInstalls(pathsText)
    checkpoint $sdks
    check sdks.len == 1
    if sdks.len == 1:
      check sdks[0].version == pinField(pin, "version")
      check sdks[0].checksum == pinField(pin, "install_sha1")
      check dirExists(sdks[0].dir)

  test "this binary was compiled against that SDK":
    let sdks = sdkInstalls(pathsText)
    check sdks.len == 1
    if sdks.len == 1:
      var found = false
      for p in CompiledPaths:
        if samePlace(p, sdks[0].dir):
          found = true
      checkpoint CompiledPaths.join("\n")
      check found

  test "the lcn-gen link resolves into that SDK":
    let link = Root / "nimbledeps" / "bin" / "lcn-gen"
    let sdks = sdkInstalls(pathsText)
    check sdks.len == 1
    if not symlinkExists(link):
      # [IMPL] A machine that only runs the suites (server.lan) installs the SDK's
      # library without its program; the kit is committed, so nothing regenerates there.
      checkpoint link & " is not there: nothing can regenerate the kit on this machine"
      skip()
    elif sdks.len == 1:
      var target = expandSymlink(link)
      if not target.isAbsolute:
        target = link.parentDir / target
      checkpoint link & " -> " & target
      check samePlace(target.parentDir, sdks[0].dir)
