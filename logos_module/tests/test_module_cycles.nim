## §5.2's step 2 (plan §5.2, §3.8; N-4.2): storage_module's init, `ready` and
## destroy, prepared (`storage.stop` first) and unprepared, many times in one
## process, under the kit's strict build (G438). After each destroy the process's
## descriptors and threads are back at their baseline, taken after a warm-up; a
## running node adds the module thread, the kit's publisher thread and the
## taskpool's workers and nothing else, so no libplum thread ever appears (`nat` is
## `extip`, F1). The kit writes no diagnostic, and the strict build does not abort.
##
## LevelDB's background thread is one per process (`Env::Default`), starts at the
## first compaction (the fifth open of the same store, once level 0 holds four
## files) and never ends (plan §3.8). The test starts it before anything is counted,
## so the baseline holds it.
##
## Memory is reported, not asserted: §7.1's `test_module_lifecycle` asserts malloc's
## live blocks against the named allowance.
##
## Loopback only (`helpers/kitcalls`): nothing asks the LAN's router for anything.
## `N4_CYCLES` sets the number of counted cycles (default 50).

when not defined(lcnKitStrictDestroy):
  {.
    error:
      "test_module_cycles runs strict only; test_module_cycles.nims sets lcnKitStrictDestroy"
  .}

import std/[algorithm, monotimes, os, posix, strformat, strutils, times]

import pkg/unittest2

import pkg/leveldbstatic/raw

import ../src/storage_module
import ./helpers/[kitcalls, proccounts]

const
  TaskpoolThreads = 3'u16
  RunningThreads = 2 + int(TaskpoolThreads) - 1
    ## [IMPL] What a running node adds: the kit's module thread, which is the
    ## taskpool's root, the kit's publisher thread (confinedrt `publisherMain`), and
    ## the taskpool's `numThreads - 1` workers (taskpools 0.2.3, `Taskpool.new`).
  KitPrefix = "logos module kit (confined): "
  Settle = initDuration(seconds = 2)

type Cycle = object
  prepared: bool
  initMs, readyMs, stopMs, destroyMs, settleMs: int64
  running, after: Counts

proc cycleCount(): int =
  let v = getEnv("N4_CYCLES")
  if v.len == 0:
    50
  else:
    parseInt(v)

proc ms(d: times.Duration): int64 =
  d.inMilliseconds

proc back(c, baseline: Counts): bool =
  c.fds == baseline.fds and c.threads == baseline.threads

proc startLevelDbThread(path: string) =
  ## LevelDB's one background thread (`PosixEnv::StartThread`, on the first
  ## `Schedule`): a compaction of an empty store of the test's own schedules it.
  let options = leveldb_options_create()
  leveldb_options_set_create_if_missing(options, 1'u8)
  var err: cstring
  let db = leveldb_open(options, cstring(path), addr err)
  doAssert db != nil and err == nil, "leveldb_open failed"
  leveldb_compact_range(db, nil, 0, nil, 0)
  leveldb_close(db)
  leveldb_options_destroy(options)

proc runCycle(dir: string, prepared: bool, baseline: Counts, settle: bool): Cycle =
  result.prepared = prepared
  clearPublished()
  var ctx: ptr LogosModuleContext
  let began = getMonoTime()
  let (code, message) = initModule(dir, aloneConfig(TaskpoolThreads), ctx)
  doAssert code == 0 and ctx != nil, "init failed: " & message
  let initDone = getMonoTime()
  result.initMs = ms(initDone - began)
  doAssert waitReady(ctx), "not ready within 10 s"
  result.readyMs = ms(getMonoTime() - initDone)
  result.running = counts()
  if prepared:
    let stopBegan = getMonoTime()
    let stopped =
      callOk[StorageStopResponse](ctx, "stop", request(StorageStopRequest()))
    result.stopMs = ms(getMonoTime() - stopBegan)
    doAssert stopped.kind ==
      StorageStopResponseKind.Map_cancelled_discovery_stopped_drained
    doAssert stopped.arm_Map_cancelled_discovery_stopped_drained.discovery_stopped
  let destroyBegan = getMonoTime()
  smDestroy(ctx)
  let destroyed = getMonoTime()
  result.destroyMs = ms(destroyed - destroyBegan)
  result.after = counts()
  if settle:
    # A thread joined at destroy can take a moment to leave the kernel's count.
    while not result.after.back(baseline) and getMonoTime() - destroyed < Settle:
      sleep(10)
      result.after = counts()
    result.settleMs = ms(getMonoTime() - destroyed)

proc spread(values: seq[int64]): string =
  let s = values.sorted
  &"median {s[s.len div 2]} ms, max {s[^1]} ms"

suite "storage_module's init and destroy cycles (strict build)":
  test "descriptors and threads back to the baseline, prepared and unprepared":
    let n = cycleCount()
    let dir = freshDir("cycles")
    let errPath = dir.parentDir / "cycles-stderr.txt"
    echo "  stderr during the cycles (the kit's diagnostics, storage's warnings): ",
      errPath

    # stderr into a file before anything is counted, so its descriptors are in the
    # baseline.
    let saved = dup(2)
    let f = posix.open(cstring(errPath), O_WRONLY or O_CREAT or O_TRUNC, 0o600)
    doAssert saved >= 0 and f >= 0
    doAssert dup2(f, 2) >= 0
    discard posix.close(f)

    let leveldbDir = freshDir("cycles-leveldb") / "store"
    var
      initial, loaded, baseline, final: Counts
      all: seq[Cycle]
    try:
      initial = counts()
      startLevelDbThread(leveldbDir)
      loaded = counts()
      # Warm-up, one of each: the runtimes' one-time allocations.
      discard runCycle(dir, prepared = true, loaded, settle = false)
      discard runCycle(dir, prepared = false, loaded, settle = false)
      sleep(100)
      baseline = counts()
      for i in 1 .. n:
        all.add runCycle(dir, prepared = (i mod 2 == 1), baseline, settle = true)
      final = counts()
    finally:
      discard dup2(saved, 2)
      discard posix.close(saved)

    echo "  at the start:   ", initial
    echo "  LevelDB's thread started: ", loaded
    echo "  baseline:       ", baseline
    for i in [0, 1, 9, all.len div 2, all.len - 1]:
      if i >= 0 and i < all.len:
        let c = all[i]
        echo &"  cycle {i + 1:>3} ({(if c.prepared: \"prepared\" else: \"unprepared\")}): " &
          &"running {c.running}; after destroy {c.after}"
    echo "  final:          ", final
    echo "  descriptor kinds at the end: ", descriptorKinds()
    var initMs, readyMs, stopMs, preparedMs, unpreparedMs, settleMs: seq[int64]
    for c in all:
      initMs.add c.initMs
      readyMs.add c.readyMs
      settleMs.add c.settleMs
      if c.prepared:
        stopMs.add c.stopMs
        preparedMs.add c.destroyMs
      else:
        unpreparedMs.add c.destroyMs
    echo &"  measured over {n} cycles: init {spread(initMs)}; ready {spread(readyMs)}"
    echo &"  measured: storage.stop {spread(stopMs)}; destroy after it {spread(preparedMs)}"
    echo &"  measured: destroy unprepared {spread(unpreparedMs)}; settle {spread(settleMs)}"
    echo &"  reported: rss {final.rssKiB - baseline.rssKiB:+} KiB, malloc " &
      &"{final.mallocBytes - baseline.mallocBytes:+} B in " &
      &"{final.mallocBlocks - baseline.mallocBlocks:+} blocks over {n} cycles"

    check loaded.threads == initial.threads + 1
    for i, c in all:
      checkpoint &"cycle {i + 1}: running {c.running}; after {c.after}"
      check c.running.threads - baseline.threads == RunningThreads
      check c.after.back(baseline)
    check final.fds == baseline.fds
    check final.threads == baseline.threads

    let diagnostics = readFile(errPath)
    var kitLines: seq[string]
    for line in diagnostics.splitLines:
      if line.contains(KitPrefix):
        kitLines.add line
    checkpoint kitLines.join("\n")
    check kitLines.len == 0
