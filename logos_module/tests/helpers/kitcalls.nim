## storage_module's exported C symbols, called as an ABI caller calls them, for the
## in-process suites (plan §7.1): the configuration input, a loopback node without
## bootstrap nodes, and the node's `status` and readiness.
##
## The publish callback is this file's, not kitruntime's: kitruntime's `record`
## grows a garbage-collected global seq on the module thread. Under refc (storage's
## memory manager) that buffer belongs to the module thread's heap, which is freed
## when the thread ends, so the next module's publish or a `setLen` on it reads
## freed memory (SIGSEGV in `setLengthSeqV2`). This callback keeps only plain values
## in its globals.
##
## Loopback only: the node is `extip:127.0.0.1` with no bootstrap node, so nothing
## asks the LAN's router for anything (the owner's F1).

import std/[locks, monotimes, os, strutils, times]

import pkg/unittest2
import logos_sdk_common/cbor
import logos_sdk_common/pins
import logos_sdk_common/testing/kitruntime

import ../../generated/storage_module_kit

export cbor, kitruntime, storage_module_kit

proc smInit*(
  input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
): LogosResult {.
  importc: "logos_storage_module_MODULE_init", cdecl, gcsafe, raises: []
.}

proc smDestroy*(
  module: ptr LogosModuleContext
) {.importc: "logos_storage_module_MODULE_destroy", cdecl, gcsafe, raises: [].}

proc smFree*(
  module: ptr LogosModuleContext, p: pointer
) {.importc: "logos_storage_module_MODULE_free", cdecl, gcsafe, raises: [].}

proc smDispatch*(
  module: ptr LogosModuleContext,
  methodName: cstring,
  params: ptr UncheckedArray[uint8],
  paramsLen: csize_t,
  outResponse: ptr ptr UncheckedArray[uint8],
  outResponseLen: ptr csize_t,
): LogosResult {.
  importc: "logos_storage_module_MODULE_dispatch", cdecl, gcsafe, raises: []
.}

const ReadinessEvent* = "lcn.storage_fetch.fetch_readiness_changed_event"

proc configInput*(value: CborValue): seq[byte] =
  ## One `logos.module_configuration.configuration_input` for storage_module's kit.
  encodeCbor(
    cborMap(
      (cbor("value"), cbor(encodeCbor(value))),
      (
        cbor("schema_commitment"),
        cborMap(
          (cbor("commitment_model"), cbor(CommitmentModelId)),
          (cbor("schema_root"), cbor(configurationRoots.schemaRoot)),
          (cbor("schema_subtree_root"), cbor(configurationRoots.subtreeRoot)),
          (cbor("hash_profile"), cbor(HashProfileId)),
          (cbor("hash_suite"), cbor(HashSuiteId)),
        ),
      ),
      (cbor("value_revision"), cbor(1'u64)),
    )
  )

proc aloneConfig*(threads = 0'u16): CborValue =
  ## A node without bootstrap nodes: `extip`, on loopback, at any free port.
  ## `threads` other than 0 sets the taskpool's size (`node.threads`).
  let network = (
    cbor"network",
    cborMap(
      (cbor"listen_ip", cbor"127.0.0.1"),
      (cbor"nat", cborMap((cbor"extip", cbor"127.0.0.1"))),
    ),
  )
  let log = (cbor"log", cborMap((cbor"level", cbor"warn")))
  if threads == 0:
    cborMap(network, log)
  else:
    cborMap(network, log, (cbor"node", cborMap((cbor"threads", cbor(threads)))))

const MaxNotes = 4096

var
  noteLock: Lock
  noteState: byte
  notes: array[MaxNotes, array[16, char]]
    ## The readiness value's name, lowercased and NUL-padded: no heap memory.
  noteCount, otherCount: int
initLock(noteLock)

proc `$`(a: array[16, char]): string =
  for c in a:
    if c == '\0':
      break
    result.add c

proc notePublish(
    userData: pointer,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): CErrorCode {.cdecl, gcsafe, raises: [].} =
  ## The module's publish callback, on the module thread. Its temporaries are the
  ## module thread's and end with this call; the globals hold plain values only.
  doAssert userData == addr noteState
  if $eventName == ReadinessEvent:
    var bytes = newSeq[byte](int(cborDataLen))
    for i in 0 ..< int(cborDataLen):
      bytes[i] = cborData[i]
    let e = LcnNSStorageFetchFetchReadinessChangedEvent.decode(bytes)
    doAssert e.isOk, "a readiness event that does not decode"
    var name: array[16, char]
    let text = toLowerAscii($e.get.readiness.kind)
    for i in 0 ..< min(text.len, name.len):
      name[i] = text[i]
    {.cast(gcsafe).}:
      withLock noteLock:
        if noteCount < MaxNotes:
          notes[noteCount] = name
        inc noteCount
  else:
    {.cast(gcsafe).}:
      withLock noteLock:
        inc otherCount
  CErrorCode(0)

proc freshDir*(name: string): string =
  result = getTempDir() / "n4-module" / name
  removeDir(result)
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc initModule*(
    stateDir: string, config: CborValue, ctx: var ptr LogosModuleContext
): (int, string) =
  let configuration = configInput(config)
  var i = input(stateDir = cstring(stateDir), configuration = configuration)
  i.publishUserData = addr noteState
  i.publish = notePublish
  ctx = nil
  let r = smInit(addr i, addr ctx)
  (int(r.code), (if r.message == nil: "" else: $r.message))

proc request*[T](v: T): seq[byte] =
  encode(v).get

proc callOk*[Resp](ctx: ptr LogosModuleContext, bare: string, params: seq[byte]): Resp =
  let c = call(smDispatch, smFree, ctx, bare, params)
  checkpoint bare & ": " & $c.code
  doAssert c.code == ecOk, bare & " answered " & $c.code
  Resp.decode(c.response).get

proc status*(ctx: ptr LogosModuleContext): StorageStatusResponse =
  callOk[StorageStatusResponse](ctx, "status", request(StorageStatusRequest()))

proc readinessOf*(s: StorageStatusResponse): StorageReadinessKind =
  doAssert s.kind == StorageStatusResponseKind.Map_node_peers_readiness
  s.arm_Map_node_peers_readiness.readiness.kind

proc nodeOf*(
    s: StorageStatusResponse
): StorageStatusResponseARMapNodePeersReadinessNodeChoiceKind =
  s.arm_Map_node_peers_readiness.node.kind

proc waitReady*(
    ctx: ptr LogosModuleContext, within = initDuration(seconds = 10)
): bool =
  let until = getMonoTime() + within
  while getMonoTime() < until:
    if status(ctx).readinessOf == StorageReadinessKind.Ready:
      return true
    sleep(50)
  false

proc readinessEvents*(): seq[string] =
  ## The readiness values published since the last `clearPublished`, in order.
  withLock noteLock:
    for i in 0 ..< min(noteCount, MaxNotes):
      result.add $notes[i]

proc otherPublished*(): int =
  ## The events other than readiness published since the last `clearPublished`.
  withLock noteLock:
    result = otherCount

proc clearPublished*() =
  withLock noteLock:
    noteCount = 0
    otherCount = 0

template failureOf*(r: untyped): StorageFailureCodeKind =
  r.arm_Map_failure.failure.code.kind
