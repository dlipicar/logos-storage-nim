## What the module's runs over core build from one checkout (plan §2.3 rule 1, §7.2,
## §7.3): the module's library against that checkout's SDK, and core's and the daemon's
## programs. Used by `fetch_bundle.nim` (over a logos-core-nim checkout, for core's
## `test_storage_fetch`) and by `test_module_hosted.nim` (over a logosd-nim checkout, the
## lifecycle over logosd).
##
## [IMPL] Since the split, a checkout's `nimble.paths` (`nimble setup -l`, or its Nix
## package's configure phase) names what it is built with: `logos_sdk_common` and
## `logos_sdk`, and for logosd-nim `logos_core` too. Those are what is used here, so there
## is one SDK and one core per build, and the checkout's commit names them by its
## `nimble.lock`. That the installs are the lock's is the checkout's own check
## (`tools/check_installs.nim`, G436).
##
## [IMPL] The library is built with the SDK of the checkout it runs under, not the module's
## pinned install (`logos_sdk.pin`): in a copy of this tree's tracked files whose
## `nimble.paths` names the checkout's two SDK directories in place of this tree's. A
## command-line `--path` would not do: Nim puts the paths `nimble.paths` names first.
##
## The programs are built as their packages build them (logosd-nim's `nix/daemon.nix`,
## core's `nix/core.nix`): logosd, logosctl and logos-module-host as programs, and the CLI
## module's library `liblcn_call` as a library with its own `NimMain` prefix, no signal
## handlers and its export list. The packages are orc release; plan §8 also runs the hosted
## suites under orc and refc builds (`HostBuild`). Each is compiled in the logosd-nim
## checkout, so its configuration and `nimble.paths` apply, to core's Module Host as well.
## logosd has no compiled-in digest for `liblcn_call`, so a session names it with
## `cli.artifact`.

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
  SdkPackages = ["logos_sdk_common", "logos_sdk"] ## each its package's directory too

let storageTree* = currentSourcePath().parentDir.parentDir.parentDir

type
  CoreBuildError* = object of CatchableError

  HostBuild* = enum ## how core's programs are built (plan §8)
    orcRelease = "orc-release" ## as core's packages are
    orc = "orc"
    refc = "refc"

  CoreTools* = object ## core's and the daemon's programs, each an absolute path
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

proc checkoutCommit*(checkout, package: string, committed: openArray[string]): string =
  ## The commit of `checkout`, which must hold `package`'s nimble file. The paths in
  ## `committed` must have no change: the commit names what is built from them.
  if not fileExists(checkout / (package & ".nimble")):
    fail(checkout & " is not a checkout of " & package)
  for path in committed:
    if run(["git", "-C", checkout, "status", "--porcelain", "--", path]).len > 0:
      fail(
        checkout & ": " & path &
          " has changes not committed; the commit would not name it"
      )
  run(["git", "-C", checkout, "rev-parse", "HEAD"])

func pathOf(line: string): string =
  ## The directory a line of `nimble.paths` names, or "".
  const (before, after) = ("--path:\"", "\"")
  if line.startsWith(before) and line.endsWith(after) and
      line.len > before.len + after.len:
    result = line[before.len ..< line.len - after.len]

proc pathHolding*(checkout, entry: string): string =
  ## The directory, of those `checkout`'s `nimble.paths` names, that holds the file or
  ## directory `entry`. Exactly one must.
  let paths = checkout / "nimble.paths"
  if not fileExists(paths):
    fail(checkout & " has no nimble.paths: run `nimble setup -l` there")
  var held: seq[string]
  for line in readFile(paths).splitLines:
    let dir = pathOf(line)
    if dir.len > 0 and (dirExists(dir / entry) or fileExists(dir / entry)):
      held.add(dir)
  if held.len != 1:
    fail(
      paths & " names " & $held.len & " directories that hold " & entry & ", not one"
    )
  held[0]

proc sdkContract*(checkout, file: string): string =
  ## The text of a contract of `checkout`'s logos_sdk_common.
  let dir = pathHolding(checkout, "logos_sdk_common") / "logos_sdk_common" / "contracts"
  if not fileExists(dir / file):
    fail(dir & " has no " & file)
  readFile(dir / file)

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

proc holdsSdk(dir: string): bool =
  for package in SdkPackages:
    if dirExists(dir / package):
      return true

proc pathsFor(checkout: string): string =
  ## This tree's `nimble.paths` with its SDK directories replaced by `checkout`'s.
  for line in readFile(storageTree / "nimble.paths").splitLines:
    let dir = pathOf(line)
    if line.len > 0 and not (dir.len > 0 and dir.holdsSdk):
      result.add(line & "\n")
  for package in SdkPackages:
    result.add("--path:\"" & pathHolding(checkout, package) & "\"\n")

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

proc buildModuleLibrary*(checkout, work: string): (string, string) =
  ## The library, built under `work` against the SDK `checkout` is built with, and the
  ## storage revision it was built from. The build is strict (G438) with this program's
  ## memory manager and mode. `work` must be outside this tree: Nim also reads the
  ## configuration files of a source's parent directories, so a copy inside it would take
  ## this tree's `nimble.paths` too. With `N4_MODULE_LIBRARY` set, nothing is built: the
  ## library is that one (`givenLibrary`).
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
  writeFile(copy / "nimble.paths", pathsFor(checkout))
  let source = copy / "logos_module" / "src" / "storage_module.nim"
  # The build must take the SDK from the checkout: no other search path may hold it.
  let dump = run([getCurrentCompilerExe(), "dump", "--hints:off", source])
  for package in SdkPackages:
    let want = pathHolding(checkout, package)
    var found = 0
    for dir in dump.splitLines:
      if dir.isAbsolute and dirExists(dir / package):
        if not sameFile(dir, want):
          fail("the copy's search paths take " & package & " from " & dir & " too")
        inc found
    if found == 0:
      fail("the copy's search paths do not name " & want)
  let tr = KitTree(
    sources: @[copy / "logos_module" / "src"],
    generated: @[copy / "logos_module" / "generated"],
    build: work / "kit",
  )
  (
    buildKitLibraryIn(tr, "storage_module.nim", LibName, exports = "storage_module"),
    revision,
  )

proc buildCoreTools*(daemon, dir: string, hosts = orcRelease): CoreTools =
  ## The daemon's programs, `liblcn_call` and core's Module Host, from the logosd-nim
  ## checkout `daemon` and the core its `nimble.paths` names, built as `hosts` says, into
  ## `dir` (`bin/`, `libexec/logos-core/`, `lib/logos-core/`, where logosd's package puts
  ## them), each from its own nimcache, removed after its build.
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
      dir = daemon,
    )
    removeDir(cache)

  result.logosd = dir / "bin" / "logosd"
  result.logosctl = dir / "bin" / "logosctl"
  result.moduleHost = dir / "libexec" / "logos-core" / "logos-module-host"
  result.cliLibrary = dir / "lib" / "logos-core" / (DynlibFormat % "lcn_call")
  build("logosd.nim", result.logosd)
  build("logosctl.nim", result.logosctl)
  # Core's program, from a copy in the checkout's build directory, so the checkout's
  # configuration and paths apply wherever its core is (as `nix/daemon.nix` builds core's
  # Package Manager library).
  const hostSource = "logos_module_host.nim"
  let hostDir = daemon / "build" / ("module-host-src-" & $getCurrentProcessId())
  createDir(hostDir)
  copyFile(pathHolding(daemon, hostSource) / hostSource, hostDir / hostSource)
  try:
    build(hostDir / hostSource, result.moduleHost)
  finally:
    removeDir(hostDir)
  let exportList =
    when defined(macosx):
      "--passL:-Wl,-exported_symbols_list,logos_daemon/cli/lcn_call_kit.exports"
    else:
      "--passL:-Wl,--version-script=logos_daemon/cli/lcn_call_kit.map"
  build(
    "lcn_call.nim",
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
