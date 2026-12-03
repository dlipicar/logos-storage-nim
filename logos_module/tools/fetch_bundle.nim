## The provider bundle for core's `tests/test_storage_fetch.nim` (plan §7.2; DECISIONS
## G395, G428): storage_module as `lcn.storage_fetch`'s provider in place of the fake.
## Core never builds or imports storage's code. It reads the directory this tool writes,
## named by `LCN_STORAGE_FETCH_PROVIDER`:
##
## - `lib/liblogos_storage_module.{dylib,so}`: a test build, through the SDK's kitbuild,
##   with strict destroy on (G438) and storage's switch set (§3.1), in this program's
##   mode (release, as below); never the shipped library;
## - `core-commit`: the core commit whose SDK the library was built with. Core's suite
##   refuses a bundle from another commit;
## - `build.txt`: the storage tree, the compiler and the switches;
## - `storage_module.cddl`, `storage_module_configuration.cddl`: the contract documents;
## - `configuration-declaration.cbor`: the configuration declaration, as a host
##   configuration carries it;
## - `configuration.cbor`: the provisioned value: loopback, no bootstrap node, short
##   bounds, so readiness is `ready` with no network (§3.4);
## - `state/`: a state directory seeded through storage_module itself, in this process:
##   the node's key and a repository holding the objects;
## - `fixture.json`: each object's locator, size, BLAKE3 and content; the absent locator;
##   the probe's object.
##
## The objects' bytes are the ones the fake names `fetch-fake/<size>/<seed>`
## (STORAGE-FETCH §6): BLAKE3's extendable output over the seed. So core's suite knows
## what it reads, and the markers of P-13's carrier trace, without reading the bundle.
##
## Usage, from the storage tree, as the module's suites are built (storage's config.nims,
## refc, path mode):
##
##     nim c -r -d:release logos_module/tools/fetch_bundle.nim <core checkout> <bundle dir>
##
## The library is built with the SDK of the core it is tested under, the one the core
## checkout's `nimble.paths` names (`corebuild.nim`). The checkout's `nimble.lock` must be
## committed, since `core-commit` names the SDK by it. After the move to the module's
## repository: `nimble fetchBundle`.

import std/[json, os, sequtils, strutils]

import pkg/libp2p/cid

import logos_sdk_common/cbor
import logos_sdk_common/crypto/blake3
import logos_sdk_common/contracts/rc_types

import ../src/storage_module
import ../tests/helpers/[datacalls, kitcalls, locators]
import ./corebuild

const
  Mi = 1_048_576
  Piece = Mi ## `upload_chunk`'s largest `data`
  ## The objects: as the fake's suite has them (1 B, 3 MiB + 7), and the probe's 4 MiB.
  ## `objects[0]` takes the harness's four concurrent reads.
  Objects = [
    ("big", 3 * Mi + 7, "n4.5 big"),
    ("one", 1, "n4.5 one"),
    ("probe", 4 * Mi, "n4.5 probe"),
  ]

let bundler = moduleCaller("fetch-bundle")

proc die(msg: string) {.noreturn.} =
  stderr.writeLine "fetch_bundle: " & msg
  quit(2)

proc hexOf(b: openArray[byte]): string =
  for x in b:
    result.add(toHex(x, 2).toLowerAscii)

proc content(size: int, seed: string): seq[byte] =
  ## The bytes `fetch-fake/<size>/<seed>` names (STORAGE-FETCH §6).
  result = newSeq[byte](size)
  var h: Blake3Hasher
  h.init()
  h.update(seed)
  h.finish(0, result)

proc bundleConfig(): CborValue =
  ## [plan §7.2] Loopback at a free port, `extip`, no bootstrap node, and bounds short
  ## enough that the absent object's `unavailable` comes in seconds. [IMPL] Errors only in
  ## the log: storage warns at each start without a bootstrap node, into core's output.
  cborMap(
    (
      cbor"network",
      cborMap(
        (cbor"listen_ip", cbor"127.0.0.1"),
        (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
      ),
    ),
    (cbor"log", cborMap((cbor"level", cbor"error"))),
    (
      cbor"fetch",
      cborMap(
        (cbor"lookup_timeout_ms", cbor(3000'u64)),
        (cbor"read_timeout_ms", cbor(3000'u64)),
      ),
    ),
  )

proc declaration(document: string): seq[byte] =
  ## The configuration declaration, checked against the kit's own roots.
  let (bytes, schema, subtree) =
    try:
      configurationDeclaration(document)
    except CoreBuildError as e:
      die(e.msg)
  if schema != @(configurationRoots.schemaRoot) or
      subtree != @(configurationRoots.subtreeRoot):
    die("the configuration schema's roots are not the kit's: regenerate the kit")
  bytes

proc upload(ctx: ptr LogosModuleContext, data: seq[byte]): (string, seq[byte]) =
  ## One object through an upload session: its CID and its locator.
  let init = callAs(
    ctx,
    bundler,
    "upload_init",
    request(StorageUploadInitRequest()),
    StorageUploadInitResponse,
  )
  if init.kind != StorageUploadInitResponseKind.Map_session:
    die("upload_init refused")
  let id = init.arm_Map_session.session
  var at = 0
  while at < data.len:
    let upTo = min(at + Piece, data.len)
    let c = callAs(
      ctx,
      bundler,
      "upload_chunk",
      request(StorageUploadChunkRequest(session: id, data: data[at ..< upTo])),
      StorageUploadChunkResponse,
    )
    if c.kind != StorageUploadChunkResponseKind.Map_bytes or
        c.arm_Map_bytes.bytes != uint64(upTo):
      die("upload_chunk refused")
    at = upTo
  let f = callAs(
    ctx,
    bundler,
    "upload_finalize",
    request(StorageUploadFinalizeRequest(session: id)),
    StorageUploadFinalizeResponse,
    ms = 120_000,
  )
  if f.kind != StorageUploadFinalizeResponseKind.Map_cid_locator:
    die("upload_finalize refused")
  (f.arm_Map_cid_locator.cid, f.arm_Map_cid_locator.locator)

proc seed(state: string): JsonNode =
  ## [plan §7.2] The state directory, seeded through the module: it makes its key at the
  ## first start, then holds each object. The fixture's entries.
  var ctx: ptr LogosModuleContext
  let (code, message) = initModule(state, bundleConfig(), ctx)
  if code != 0:
    die("storage_module's init failed: " & message)
  if not waitReady(ctx):
    die("storage_module did not become ready")
  result = newJArray()
  for (name, size, seedText) in Objects:
    let data = content(size, seedText)
    let (cidText, locator) = upload(ctx, data)
    if locator != locatorOf(Cid.init(cidText).get):
      die(name & ": the locator is not the manifest CID's bytes")
    let held = callAs(
      ctx,
      bundler,
      "exists",
      request(StorageExistsRequest(cid: cidText)),
      StorageExistsResponse,
    )
    if held.kind != StorageExistsResponseKind.Map_exists or
        not held.arm_Map_exists.exists:
      die(name & ": not held after its upload")
    result.add(
      %*{
        "name": name,
        "cid": cidText,
        "locator": hexOf(locator),
        "size": size,
        "blake3": hexOf(blake3(data)),
        "content": "fetch-fake/" & $size & "/" & seedText,
      }
    )
  smDestroy(ctx)

proc main() =
  if paramCount() != 2:
    die("usage: fetch_bundle <core checkout> <bundle dir>")
  let core = absolutePath(paramStr(1))
  let outDir = absolutePath(paramStr(2))
  let commit =
    try:
      checkoutCommit(core, "logos_core", ["nimble.lock"])
    except CoreBuildError as e:
      die(e.msg)
  if dirExists(outDir):
    # Only a bundle, or nothing, is replaced.
    if not fileExists(outDir / "core-commit") and toSeq(walkDir(outDir)).len > 0:
      die(outDir & " exists and is not a bundle")
    removeDir(outDir)
  createDir(outDir)
  let work = outDir / ".build"
  let (lib, revision) =
    try:
      buildModuleLibrary(core, work)
    except CoreBuildError as e:
      die(e.msg)
  createDir(outDir / "lib")
  copyFileWithPermissions(lib, outDir / "lib" / extractFilename(lib))
  let state = outDir / "state"
  createDir(state)
  setFilePermissions(state, {fpUserRead, fpUserWrite, fpUserExec})
  let objects = seed(state)
  let configDoc =
    readFile(storageTree / "logos_module" / "storage_module_configuration.cddl")
  copyFile(
    storageTree / "logos_module" / "storage_module.cddl", outDir / "storage_module.cddl"
  )
  writeFile(outDir / "storage_module_configuration.cddl", configDoc)
  writeFile(
    outDir / "configuration-declaration.cbor", cast[string](declaration(configDoc))
  )
  writeFile(outDir / "configuration.cbor", cast[string](encodeCbor(bundleConfig())))
  var probe = ""
  for o in objects:
    if o["name"].getStr == "probe":
      probe = o["locator"].getStr
  writeFile(
    outDir / "fixture.json",
    pretty(
      %*{
        "objects": objects,
        "absent": hexOf(absentLocator("n4.5 bundle")),
        "probe": probe,
      }
    ) & "\n",
  )
  let library =
    if givenLibrary().len > 0:
      LibraryVar & ", " & lib
    else:
      "kitbuild, " & kitVariantOf(kitMm) & ", strict destroy"
  writeFile(
    outDir / "build.txt",
    "storage: " & revision & "\ncore: " & commit & "\nnim: " & getCurrentCompilerExe() &
      "\nlibrary: " & library & "\n",
  )
  writeFile(outDir / "core-commit", commit & "\n")
  removeDir(work)
  echo "fetch_bundle: ", outDir, " for core ", commit, " (storage ", revision, ")"

main()
