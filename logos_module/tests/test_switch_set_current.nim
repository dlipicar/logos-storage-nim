## test_switch_set_current (plan §3.1 and §7.1; spike S8): the module's switch set is
## storage's config.nims at the pin plus the named additions in
## logos_module/config.nims, and nothing else.
##
## Three parts:
## - where storage's set comes from: the four `libp2p_*_exts` paths name storage's own
##   files, and on the storage branch that storage is the checkout around the module;
## - a snapshot of storage's config.nims (S8: `nim dump` sees neither define values
##   nor options such as `--opt` or `passC`), so any change upstream fails here until
##   the module is checked against it;
## - `nim dump`'s define names, the module's against storage's, which must differ by
##   the named additions alone. This binary's own settings are checked as well.
##
## Rewrite the snapshot after reviewing storage's change: compile with
## `-d:updateSwitchSnapshot`, which writes the file and fails.

import std/[compilesettings, json, os, osproc, sequtils, sets, strutils]

import pkg/unittest2

const
  moduleDir = currentSourcePath().parentDir.parentDir
  snapshotFile = moduleDir / "tests" / "fixtures" / "storage-config-nims.snapshot"
  # The additions in logos_module/config.nims, by name.
  addedDefines = ["chronicles_runtime_filtering", "chronicles_log_level"]

  multicodecExts {.strdefine: "libp2p_multicodec_exts".} = ""
  multihashExts {.strdefine: "libp2p_multihash_exts".} = ""
  contentidsExts {.strdefine: "libp2p_contentids_exts".} = ""
  multiaddressExts {.strdefine: "libp2p_multiaddress_exts".} = ""
  chroniclesLogLevel {.strdefine: "chronicles_log_level".} = ""

  storageRoot = multicodecExts.parentDir.parentDir

proc normalized(text: string): seq[string] =
  ## The configuration's code lines, comments and blank lines left out and the
  ## indentation kept (it says which `when` branch a switch is in). nph writes
  ## `--opt:` and its value on two lines; they are joined.
  var lines: seq[string]
  for raw in text.splitLines:
    let stripped = raw.strip()
    if stripped.len == 0 or stripped.startsWith("#"):
      continue
    lines.add raw.strip(leading = false)

  var i = 0
  while i < lines.len:
    let line = lines[i]
    if line.strip().startsWith("--") and line.endsWith(":") and i + 1 < lines.len:
      result.add line & lines[i + 1].strip()
      i += 2
    else:
      result.add line
      inc i

proc definedSymbols(file: string): HashSet[string] =
  ## `nim dump` of `file`: the configuration Nim reads for it, with no compile.
  let (output, code) = execCmdEx(
    quoteShellCommand(
      [getCurrentCompilerExe(), "dump", "--hints:off", "--dump.format:json", file]
    )
  )
  doAssert code == 0, "nim dump failed for " & file & ":\n" & output
  # NimScript's echo output, if any, comes before the JSON object.
  let dump = parseJson(output[output.find('{') .. ^1])
  for symbol in dump["defined_symbols"]:
    result.incl symbol.getStr

suite "storage_module's switch set":
  test "the four libp2p_*_exts paths are storage's own":
    for (path, name) in [
      (multicodecExts, "multicodec"),
      (multihashExts, "multihash"),
      (contentidsExts, "contentids"),
      (multiaddressExts, "multiaddress"),
    ]:
      check path == storageRoot / "storage" / name & "_exts.nim"
      check fileExists(path)

    check fileExists(storageRoot / "config.nims")
    if fileExists(moduleDir.parentDir / "storage.nimble"):
      # On the storage branch: the checkout around logos_module/, nothing shadowing it.
      check storageRoot == moduleDir.parentDir

  test "storage's config.nims equals the snapshot taken at the pin":
    let current = normalized(readFile(storageRoot / "config.nims"))
    when defined(updateSwitchSnapshot):
      writeFile(
        snapshotFile,
        "# storage's config.nims, normalized by test_switch_set_current.\n" &
          current.join("\n") & "\n",
      )
      checkpoint "snapshot written to " & snapshotFile & "; rebuild without the define"
      fail()
    else:
      let snapshot = normalized(readFile(snapshotFile))
      if current != snapshot:
        for line in current:
          if line notin snapshot:
            checkpoint "new in storage's config.nims: " & line
        for line in snapshot:
          if line notin current:
            checkpoint "gone from storage's config.nims: " & line
      check current == snapshot

  test "the module's defines are storage's plus the named additions":
    let
      storageSet = definedSymbols(storageRoot / "storage.nim")
      moduleSet = definedSymbols(currentSourcePath())

    check moduleSet - storageSet == toHashSet(addedDefines)
    check storageSet - moduleSet == initHashSet[string]()
    # Storage's set reached the module: a few of its defines, by name.
    for symbol in ["metrics", "nimTypeNames", "chronosHandleException", "withoutPCRE"]:
      check symbol in moduleSet

  test "this binary was built with the module's set":
    check chroniclesLogLevel == "TRACE"
    check defined(chronicles_runtime_filtering)
    check defined(metrics)
    check compileOption("threads")
    check querySetting(SingleValueSetting.mm) == "refc"

    # `--passL` from a configuration file is not in `querySetting(linkOptions)`, so
    # the build record Nim writes into the nimcache is read: the configuration files
    # it ran and the link command it used.
    let
      record = parseJson(
        readFile(
          querySetting(SingleValueSetting.nimcacheDir) /
            querySetting(SingleValueSetting.projectName) & ".json"
        )
      )
      configFiles = record["configFiles"].getElems().mapIt(it.getStr)
      linkCommand = record["linkcmd"].getStr

    check storageRoot / "config.nims" in configFiles
    check moduleDir / "config.nims" in configFiles
    when defined(linux):
      check " -lstdc++" in linkCommand
    elif defined(macosx):
      check " -lc++" in linkCommand
