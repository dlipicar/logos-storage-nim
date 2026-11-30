## What the module's runs over core build from one core checkout (plan §2.3 rule 1, §7.2,
## §7.3): the module's library against that core's SDK, and core's own programs. Used by
## `fetch_bundle.nim` (core's `test_storage_fetch`) and by `test_module_hosted.nim` (the
## lifecycle over logosd).
##
## [IMPL] The library is built with the SDK of the core it runs under, not the module's
## pinned install (`logos_sdk.pin`): in a copy of this tree's tracked files whose
## `nimble.paths` names `<core>/sdk/src` in place of the pinned install, one SDK per build.
## A command-line `--path` would not do: Nim puts the paths `nimble.paths` names first.
##
## Core's programs are built as its packages build them (core's `flake.nix`): logosd,
## logosctl and logos-module-host as programs, and the CLI module's library `liblcn_call`
## as a library with its own `NimMain` prefix, no signal handlers and its export list.
## The packages are orc release; plan §8 also runs the hosted suites under orc and refc
## builds (`HostBuild`). Each is compiled in the core checkout, so core's own
## configuration and `nimble.paths` apply. logosd has no compiled-in digest for
## `liblcn_call`, so a session names it with `cli.artifact`.

import std/[os, osproc, strutils]

import logos_sdk_common/commitment
import logos_sdk_common/crypto/blake3
import logos_sdk_common/iface/accept
import logos_sdk_common/contracts/rc_types
import logos_sdk/testing/kitbuild

export kitbuild

const
  LibName* = "logos_storage_module"
  ConfigRoot* = "storage.configuration"
  LibraryVar* = "N4_MODULE_LIBRARY" ## a library built elsewhere (`givenLibrary`)

let storageTree* = currentSourcePath().parentDir.parentDir.parentDir

type
  CoreBuildError* = object of CatchableError

  HostBuild* = enum ## how core's programs are built (plan §8)
    orcRelease = "orc-release" ## as core's packages are
    orc = "orc"
    refc = "refc"

  CoreTools* = object ## core's programs, each an absolute path
    logosd*, logosctl*, moduleHost*, cliLibrary*: string
    cliHash*: seq[byte] ## the BLAKE3-256 of `cliLibrary`, for `cli.artifact`

proc fail(msg: string) {.noreturn.} =
  raise newException(CoreBuildError, msg)

proc run*(cmd: openArray[string], dir = ""): string =
  ## `cmd`'s output, stripped; a failure raises with the output.
  let (output, code) = execCmdEx(quoteShellCommand(cmd), workingDir = dir)
  if code != 0:
    fail(cmd.join(" ") & " failed (" & $code & "):\n" & output)
  output.strip

proc fileHash*(path: string): seq[byte] =
  ## BLAKE3-256 of the file, as a host configuration's `artifact.hash`.
  let bytes = readFile(path)
  @(blake3(bytes.toOpenArrayByte(0, bytes.high)))

proc configurationDeclaration*(document: string): (seq[byte], seq[byte], seq[byte]) =
  ## The configuration declaration as a host configuration carries it, then the schema's
  ## root and `storage.configuration`'s subtree root, recomputed from the text (pins as
  ## data).
  let set = acceptContractSet(document).valueOr:
    fail("the configuration schema: " & error)
  let m = set.primary.model
  let d = m.find(ConfigRoot)
  if d.isNone:
    fail(ConfigRoot & " is not in the configuration schema")
  let
    schema = @(schemaRoot(m))
    subtree = @(declarationRoot(m, d.get))
    bytes = encode(
      LogosNSModuleConfigurationConfigurationDeclaration(
        schema: LogosNSModuleConfigurationSchemaBinding(
          document: document,
          root: ConfigRoot,
          schema_commitment: LogosNSModuleConfigurationSchemaCommitment(
            schema_root: schema, schema_subtree_root: subtree
          ),
        )
      )
    ).valueOr:
      fail("the configuration declaration does not encode: " & $error)
  (bytes, schema, subtree)

proc coreCommit*(core: string, committed: openArray[string]): string =
  ## The checkout's commit. The directories in `committed` must have no change: the
  ## commit names what is built from them.
  if not dirExists(core / "sdk" / "src" / "logos_sdk"):
    fail(core & " is not a core checkout")
  for dir in committed:
    if run(["git", "-C", core, "status", "--porcelain", "--", dir]).len > 0:
      fail(
        core & ": " & dir & "/ has changes not committed; the commit would not name it"
      )
  run(["git", "-C", core, "rev-parse", "HEAD"])

proc storageRevision*(): string =
  ## This tree's revision, with `-dirty` when a tracked file differs from it.
  result = run(["git", "-C", storageTree, "rev-parse", "HEAD"])
  if run(["git", "-C", storageTree, "status", "--porcelain", "--untracked-files=no"]).len >
      0:
    result.add("-dirty")

proc copyTree(dst: string) =
  ## This tree's tracked files, as they are in the working tree, into `dst`.
  for path in run(["git", "-C", storageTree, "ls-files", "-z"]).split('\0'):
    if path.len == 0:
      continue
    let (src, to) = (storageTree / path, dst / path)
    createDir(to.parentDir)
    if symlinkExists(src):
      createSymlink(expandSymlink(src), to)
    elif fileExists(src):
      copyFileWithPermissions(src, to)

proc pathsFor(core: string): string =
  ## This tree's `nimble.paths` with the pinned SDK install replaced by `<core>/sdk/src`.
  var swapped = 0
  for line in readFile(storageTree / "nimble.paths").splitLines:
    if "/pkgs2/logos_sdk-" in line:
      result.add("--path:\"" & core / "sdk" / "src" & "\"\n")
      inc swapped
    elif line.len > 0:
      result.add(line & "\n")
  if swapped != 1:
    fail("nimble.paths names " & $swapped & " logos_sdk installs, not one")

proc givenLibrary*(): string =
  ## The library `N4_MODULE_LIBRARY` names, as an absolute path, or "" when it is unset:
  ## a library built elsewhere, the Nix package's (`nix/storage-module.nix`), which the
  ## module's runs over core take in place of their own build, whatever their mode. Its
  ## file name must be the library's.
  let given = getEnv(LibraryVar)
  if given.len == 0:
    return ""
  result = absolutePath(given)
  if not fileExists(result):
    fail(LibraryVar & "=" & given & ": no such file")
  if extractFilename(result) != DynlibFormat % LibName:
    fail(LibraryVar & "=" & given & ": not " & (DynlibFormat % LibName))

proc buildModuleLibrary*(core, work: string): (string, string) =
  ## The library, built under `work`, and the storage revision it was built from. The
  ## build is strict (G438) with this program's memory manager and mode. `work` must be
  ## outside this tree: Nim also reads the configuration files of a source's parent
  ## directories, so a copy inside it would take this tree's `nimble.paths` too. With
  ## `N4_MODULE_LIBRARY` set, nothing is built: the library is that one (`givenLibrary`).
  let given = givenLibrary()
  if given.len > 0:
    return (given, storageRevision())
  let work = absolutePath(work)
  if work.isRelativeTo(storageTree):
    fail(work & " is inside the storage tree; build the library outside it")
  let copy = work / "tree"
  removeDir(copy)
  let revision = storageRevision()
  copyTree(copy)
  writeFile(copy / "nimble.paths", pathsFor(core))
  let source = copy / "logos_module" / "src" / "storage_module.nim"
  # The build must take the SDK from the core checkout: nothing else names logos_sdk.
  let dump = run([getCurrentCompilerExe(), "dump", "--hints:off", source])
  if "/pkgs2/logos_sdk-" in dump or (core / "sdk" / "src") notin dump:
    fail("the copy's search paths do not name " & core / "sdk" / "src" & " alone")
  let tr = KitTree(
    sources: @[copy / "logos_module" / "src"],
    generated: @[copy / "logos_module" / "generated"],
    build: work / "kit",
  )
  (
    buildKitLibraryIn(tr, "storage_module.nim", LibName, exports = "storage_module"),
    revision,
  )

proc buildCoreTools*(core, dir: string, hosts = orcRelease): CoreTools =
  ## Core's programs and `liblcn_call`, built as `hosts` says, into `dir` (`bin/`,
  ## `libexec/logos-core/`, `lib/logos-core/`, where core's packages put them), each from
  ## its own nimcache, removed after its build.
  let nim = getCurrentCompilerExe()
  let cache = dir / "nimcache"
  let mode =
    case hosts
    of orcRelease:
      @["--mm:orc", "-d:release"]
    of orc:
      @["--mm:orc"]
    of refc:
      @["--mm:refc"]
  proc build(source, output: string, extra: openArray[string] = []) =
    createDir(output.parentDir)
    discard run(
      @[nim, "c", "--hints:off"] & mode & @extra &
        @["--nimcache:" & cache, "-o:" & output, source],
      dir = core,
    )
    removeDir(cache)

  result.logosd = dir / "bin" / "logosd"
  result.logosctl = dir / "bin" / "logosctl"
  result.moduleHost = dir / "libexec" / "logos-core" / "logos-module-host"
  result.cliLibrary = dir / "lib" / "logos-core" / (DynlibFormat % "lcn_call")
  build("src/logosd.nim", result.logosd)
  build("src/logosctl.nim", result.logosctl)
  build("src/logos_module_host.nim", result.moduleHost)
  let exportList =
    when defined(macosx):
      "--passL:-Wl,-exported_symbols_list,src/logos_core/cli/lcn_call_kit.exports"
    else:
      "--passL:-Wl,--version-script=src/logos_core/cli/lcn_call_kit.map"
  build(
    "src/lcn_call.nim",
    result.cliLibrary,
    ["-d:noSignalHandler", "--app:lib", "--nimMainPrefix:liblcn_call", exportList],
  )
  result.cliHash = fileHash(result.cliLibrary)

proc coreToolsIn*(dir: string): CoreTools =
  ## The programs `buildCoreTools` wrote into `dir`.
  result.logosd = dir / "bin" / "logosd"
  result.logosctl = dir / "bin" / "logosctl"
  result.moduleHost = dir / "libexec" / "logos-core" / "logos-module-host"
  result.cliLibrary = dir / "lib" / "logos-core" / (DynlibFormat % "lcn_call")
  for p in [result.logosd, result.logosctl, result.moduleHost, result.cliLibrary]:
    if not fileExists(p):
      fail(p & " is missing")
  result.cliHash = fileHash(result.cliLibrary)
