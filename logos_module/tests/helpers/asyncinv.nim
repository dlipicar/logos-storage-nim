## Invocations submitted to storage_module's `_MODULE_async_api` as a Runtime submits
## them (INTERFACE §2.9.2; DECISIONS G338), for the reads a test runs at once and
## cancels (plan §7.1, A1). Fixed storage, never GC'd memory: the module thread writes
## the completion here, and the test's thread reads it.
##
## A trimmed copy of core's `sdk/tests/support/fakeprovider.nim`, which the installed
## SDK does not ship: one caller, no publish hook, no completion probe.

{.push raises: [], gcsafe.}

import std/[atomics, os]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/testing/kitruntime

export atomics

type AsyncCall* = object
  inv*: LogosProviderInvocation ## first: the kit's pointer is the call's
  context: LogosInvocationContext
  id: array[24, char] ## the caller's module instance, NUL-terminated
  methodName: array[24, char]
  params: array[512, uint8]
  completes*, releases*: Atomic[int]
  cancelled: Atomic[bool]
  result*: LogosResult
  response: ptr UncheckedArray[uint8]
  responseLen: int
  owner: LogosResponseOwner

var calls*: array[16, AsyncCall]

proc smAsyncApi*(): ptr LogosAsyncProviderApi {.
  importc: "logos_storage_module_MODULE_async_api", cdecl, gcsafe, raises: []
.}

proc view(s: cstring): LogosUtf8View =
  LogosUtf8View(data: cast[ptr UncheckedArray[uint8]](s), len: csize_t(s.len))

proc callOf(c: ptr LogosInvocationContext): ptr AsyncCall =
  cast[ptr AsyncCall](c.state)

proc acCaller(
    invocation: ptr LogosInvocationContext, outCaller: ptr LogosCallerView
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let ac = callOf(invocation)
  outCaller[] = LogosCallerView(
    kind: CallerModule,
    runtimeInstanceId: view(cstring(runtimeId)),
    moduleInstanceId: view(cast[cstring](addr ac.id[0])),
  )
  LogosResult()

proc acCancelled(
    invocation: ptr LogosInvocationContext
): bool {.cdecl, gcsafe, raises: [].} =
  callOf(invocation).cancelled.load

proc acPublish(
    invocation: ptr LogosInvocationContext,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult()

var acVtable = LogosInvocationContextVtable(
  abiVersion: 1,
  structSize: csize_t(sizeof(LogosInvocationContextVtable)),
  caller: acCaller,
  isCancelled: acCancelled,
  publish: acPublish,
)

proc acComplete(
    inv: ptr LogosProviderInvocation,
    r: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.cdecl, gcsafe, raises: [].} =
  let ac = cast[ptr AsyncCall](inv)
  ac.result = r
  ac.response = response
  ac.responseLen = int(len)
  ac.owner = owner
  ac.completes += 1

proc acRelease(inv: ptr LogosProviderInvocation) {.cdecl, gcsafe, raises: [].} =
  cast[ptr AsyncCall](inv).releases += 1

proc prepare*(i: int, bare: string, params: openArray[byte]): ptr AsyncCall =
  ## `calls[i]`, cleared, as an invocation of `bare` with `params`.
  {.cast(gcsafe).}:
    let ac = addr calls[i]
  zeroMem(ac, sizeof(AsyncCall))
  const id = "fetch-test"
  doAssert bare.len < ac.methodName.len and params.len <= ac.params.len
  for k, c in id:
    ac.id[k] = c
  for k, c in bare:
    ac.methodName[k] = c
  for k, b in params:
    ac.params[k] = b
  ac.context = LogosInvocationContext(vtable: addr acVtable, state: ac)
  ac.inv = LogosProviderInvocation(
    abiVersion: AsyncProviderAbiVersion,
    structSize: csize_t(sizeof(LogosProviderInvocation)),
    `method`: cast[cstring](addr ac.methodName[0]),
    paramsCbor: cast[ptr UncheckedArray[uint8]](addr ac.params[0]),
    paramsCborLen: csize_t(params.len),
    context: addr ac.context,
    complete: acComplete,
    executionRelease: acRelease,
  )
  ac

proc submit*(module: ptr LogosModuleContext, ac: ptr AsyncCall) =
  smAsyncApi().submit(module, addr ac.inv)

proc cancel*(module: ptr LogosModuleContext, ac: ptr AsyncCall) =
  ## As a Runtime cancels: the context says so first, then the hook (l.2109).
  ac.cancelled.store(true)
  smAsyncApi().requestCancel(module, addr ac.inv)

proc settledIn*(ac: ptr AsyncCall, ms = 10_000): bool =
  ## Whether `ac` was released within `ms`.
  var waited = 0
  while ac.releases.load == 0 and waited < ms:
    sleep(1)
    inc waited
  ac.releases.load > 0

proc ok*(ac: ptr AsyncCall): bool =
  ## Completed with LOGOS_OK and a response.
  checkOutcome(
    ac.result, completionShape(ac.response, csize_t(ac.responseLen), ac.owner)
  ).isOk

proc responseOf*(ac: ptr AsyncCall): seq[byte] =
  for i in 0 ..< ac.responseLen:
    result.add(ac.response[i])

proc clear*(ac: ptr AsyncCall) =
  ## Releases the completion's response, on this thread.
  let o = ac.owner
  ac.owner = LogosResponseOwner()
  if not o.release.isNil:
    o.release(o.state)

{.pop.}
