## Invocations of storage_module's data methods, submitted to `_MODULE_async_api` as a
## Runtime submits them (INTERFACE §2.9.2; DECISIONS G338), for test_module_data
## (plan §7.1). Unlike `asyncinv`, each call names its caller (a module instance or a
## system service, on any Runtime), its parameters live in shared memory (an
## `upload_chunk` takes up to 1 MiB), and the invocation-scoped events it receives are
## counted, with the last progress value: the progress events of one call reach that
## call alone (plan §3.6).
##
## Fixed storage, never GC'd memory: the module thread writes the completion here, the
## publisher thread the events, and the test's thread reads both.

{.push raises: [], gcsafe.}

import std/[atomics, os, strutils]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/testing/kitruntime

import ../../generated/storage_module_types

export atomics

type
  Who* = object
    kind*: uint32
    runtime*, module*: string

  DataCall* = object
    inv*: LogosProviderInvocation ## first: the kit's pointer is the call's
    context: LogosInvocationContext
    callerKind: uint32
    runtime: array[32, char]
    module: array[32, char]
    methodName: array[32, char]
    params: ptr UncheckedArray[uint8]
    paramsLen: int
    completes*, releases*: Atomic[int]
    cancelled: Atomic[bool]
    result*: LogosResult
    response: ptr UncheckedArray[uint8]
    responseLen: int
    owner: LogosResponseOwner
    uploadEvents*, downloadEvents*, otherEvents*: Atomic[int]
    lastBytes*: Atomic[uint64] ## the last progress event's `bytes`
    lastTotal*: Atomic[int64] ## its `total`, or -1 when absent
    answered: bool ## `answerOf` released the response

const Slots* = 64

var dcalls*: array[Slots, DataCall]

proc smAsyncApi(): ptr LogosAsyncProviderApi {.
  importc: "logos_storage_module_MODULE_async_api", cdecl, gcsafe, raises: []
.}

func moduleCaller*(module: string, runtime = runtimeId): Who =
  Who(kind: CallerModule, runtime: runtime, module: module)

func serviceCaller*(runtime = runtimeId): Who =
  Who(kind: CallerSystemService, runtime: runtime)

proc viewOf(a: var array[32, char]): LogosUtf8View =
  var n = 0
  while n < a.len and a[n] != '\0':
    inc n
  if n == 0:
    return LogosUtf8View()
  LogosUtf8View(data: cast[ptr UncheckedArray[uint8]](addr a[0]), len: csize_t(n))

proc callOf(c: ptr LogosInvocationContext): ptr DataCall =
  cast[ptr DataCall](c.state)

proc dcCaller(
    invocation: ptr LogosInvocationContext, outCaller: ptr LogosCallerView
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let dc = callOf(invocation)
  outCaller[] = LogosCallerView(
    kind: dc.callerKind,
    runtimeInstanceId: viewOf(dc.runtime),
    moduleInstanceId: viewOf(dc.module),
  )
  LogosResult()

proc dcCancelled(
    invocation: ptr LogosInvocationContext
): bool {.cdecl, gcsafe, raises: [].} =
  callOf(invocation).cancelled.load

proc dcPublish(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## On the publisher thread. Its temporaries end with this call; the call's slot
  ## takes plain values only.
  let dc = callOf(invocation)
  let name = $eventName
  var bytes = newSeq[byte](int(cborDataLen))
  for i in 0 ..< int(cborDataLen):
    bytes[i] = cborData[i]
  if name.contains("upload_progress"):
    let e = StorageUploadProgressEvent.decode(bytes)
    doAssert e.isOk, "an upload progress event that does not decode"
    dc.lastBytes.store(e.get.bytes)
    dc.lastTotal.store(
      if e.get.total.isSome:
        int64(e.get.total.get)
      else:
        -1
    )
    dc.uploadEvents += 1
  elif name.contains("download_progress"):
    let e = StorageDownloadProgressEvent.decode(bytes)
    doAssert e.isOk, "a download progress event that does not decode"
    dc.lastBytes.store(e.get.bytes)
    dc.lastTotal.store(
      if e.get.total.isSome:
        int64(e.get.total.get)
      else:
        -1
    )
    dc.downloadEvents += 1
  else:
    dc.otherEvents += 1
  LogosResult()

var dcVtable = LogosInvocationContextVtable(
  abiVersion: 1,
  structSize: csize_t(sizeof(LogosInvocationContextVtable)),
  caller: dcCaller,
  isCancelled: dcCancelled,
  publish: dcPublish,
)

proc dcComplete(
    inv: ptr LogosProviderInvocation,
    r: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.cdecl, gcsafe, raises: [].} =
  let dc = cast[ptr DataCall](inv)
  dc.result = r
  dc.response = response
  dc.responseLen = int(len)
  dc.owner = owner
  dc.completes += 1

proc dcRelease(inv: ptr LogosProviderInvocation) {.cdecl, gcsafe, raises: [].} =
  cast[ptr DataCall](inv).releases += 1

proc copyInto(dst: var array[32, char], s: string) =
  doAssert s.len < dst.len
  for k, c in s:
    dst[k] = c

proc slot(i: int): ptr DataCall =
  {.cast(gcsafe).}:
    addr dcalls[i]

proc prepare*(i: int, who: Who, bare: string, params: openArray[byte]): ptr DataCall =
  ## `dcalls[i]`, cleared, as an invocation of `bare` by `who` with `params`. The
  ## slot's previous call must have been released.
  let dc = slot(i)
  if dc.params != nil:
    deallocShared(dc.params)
  zeroMem(dc, sizeof(DataCall))
  dc.callerKind = who.kind
  copyInto(dc.runtime, who.runtime)
  copyInto(dc.module, who.module)
  copyInto(dc.methodName, bare)
  dc.paramsLen = params.len
  if params.len > 0:
    dc.params = cast[ptr UncheckedArray[uint8]](allocShared0(params.len))
    copyMem(dc.params, unsafeAddr params[0], params.len)
  dc.lastTotal.store(-1)
  dc.context = LogosInvocationContext(vtable: addr dcVtable, state: dc)
  dc.inv = LogosProviderInvocation(
    abiVersion: AsyncProviderAbiVersion,
    structSize: csize_t(sizeof(LogosProviderInvocation)),
    `method`: cast[cstring](addr dc.methodName[0]),
    paramsCbor: dc.params,
    paramsCborLen: csize_t(params.len),
    context: addr dc.context,
    complete: dcComplete,
    executionRelease: dcRelease,
  )
  dc

proc submit*(module: ptr LogosModuleContext, dc: ptr DataCall) =
  smAsyncApi().submit(module, addr dc.inv)

proc cancel*(module: ptr LogosModuleContext, dc: ptr DataCall) =
  ## As a Runtime cancels: the context says so first, then the hook.
  dc.cancelled.store(true)
  smAsyncApi().requestCancel(module, addr dc.inv)

proc settledIn*(dc: ptr DataCall, ms = 30_000): bool =
  var waited = 0
  while dc.releases.load == 0 and waited < ms:
    sleep(1)
    inc waited
  dc.releases.load > 0

proc completed*(dc: ptr DataCall): bool =
  dc.completes.load > 0

proc ok*(dc: ptr DataCall): bool =
  checkOutcome(
    dc.result, completionShape(dc.response, csize_t(dc.responseLen), dc.owner)
  ).isOk

proc responseOf*(dc: ptr DataCall): seq[byte] =
  for i in 0 ..< dc.responseLen:
    result.add(dc.response[i])

proc clear*(dc: ptr DataCall) =
  ## Releases the completion's response, on this thread.
  let o = dc.owner
  dc.owner = LogosResponseOwner()
  if not o.release.isNil:
    o.release(o.state)

proc nameOf*(dc: ptr DataCall): string =
  for c in dc.methodName:
    if c == '\0':
      break
    result.add c

proc answerOf*[Resp](dc: ptr DataCall, T: typedesc[Resp], ms = 30_000): Resp =
  ## The settled call's response, decoded; the completion is released.
  doAssert not dc.answered, dc.nameOf & ": its response was taken already"
  doAssert dc.settledIn(ms), dc.nameOf & " did not settle"
  doAssert dc.ok, dc.nameOf & " did not answer LOGOS_OK"
  let bytes = dc.responseOf
  dc.answered = true
  let decoded = T.decode(bytes)
  dc.clear()
  doAssert decoded.isOk,
    dc.nameOf & ": a response that does not decode as " & $T & ": " & decoded.error &
      " (" & $bytes.len & " bytes)"
  decoded.get

proc callAs*[Resp](
    module: ptr LogosModuleContext,
    who: Who,
    bare: string,
    params: seq[byte],
    T: typedesc[Resp],
    i = Slots - 1,
    ms = 30_000,
): Resp =
  ## One call, waited for.
  let dc = prepare(i, who, bare, params)
  submit(module, dc)
  answerOf(dc, T, ms)

{.pop.}
