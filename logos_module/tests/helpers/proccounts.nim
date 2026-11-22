## The process's own counts for the cycle suites (plan §5.2, §7.1): open descriptors,
## threads, resident memory and malloc's live blocks and bytes. macOS and Linux.

import std/[os, posix, strformat, strutils]

when defined(macosx):
  type ProcTaskInfo {.importc: "struct proc_taskinfo", header: "<libproc.h>".} = object
    pti_resident_size: uint64
    pti_threadnum: int32

  proc procPidInfo(
    pid: cint, flavor: cint, arg: uint64, buffer: pointer, size: cint
  ): cint {.importc: "proc_pidinfo", header: "<libproc.h>".}

  const ProcPidTaskInfo = 4.cint

  type MallocStatistics {.importc: "malloc_statistics_t", header: "<malloc/malloc.h>".} = object
    blocks_in_use: cuint
    size_in_use: csize_t

  proc mallocZoneStatistics(
    zone: pointer, stats: ptr MallocStatistics
  ) {.importc: "malloc_zone_statistics", header: "<malloc/malloc.h>".}

elif defined(linux):
  type MallInfo2 {.importc: "struct mallinfo2", header: "<malloc.h>".} = object
    uordblks: csize_t
    hblks: csize_t
    hblkhd: csize_t

  proc mallinfo2(): MallInfo2 {.importc, header: "<malloc.h>".}

type Counts* = object
  fds*, threads*: int
  rssKiB*: int64
  mallocBytes*: int64
  mallocBlocks*: int64
    ## macOS: every zone's blocks in use; Linux: glibc has no block count, so the
    ## mmapped chunks only (`hblks`), and `mallocBytes` is `uordblks + hblkhd`.

const FdDir = when defined(macosx): "/dev/fd" else: "/proc/self/fd"

proc counts*(): Counts =
  for _ in walkDir(FdDir):
    inc result.fds
  dec result.fds # the directory's own descriptor while it is listed
  when defined(macosx):
    var info: ProcTaskInfo
    let n = procPidInfo(
      cint(getCurrentProcessId()), ProcPidTaskInfo, 0, addr info, cint(sizeof(info))
    )
    doAssert n == cint(sizeof(info)), "proc_pidinfo failed"
    result.threads = int(info.pti_threadnum)
    result.rssKiB = int64(info.pti_resident_size div 1024)
    var stats: MallocStatistics
    mallocZoneStatistics(nil, addr stats)
    result.mallocBlocks = int64(stats.blocks_in_use)
    result.mallocBytes = int64(stats.size_in_use)
  else:
    for line in lines("/proc/self/status"):
      if line.startsWith("Threads:"):
        result.threads = parseInt(line.split(':')[1].strip)
      elif line.startsWith("VmRSS:"):
        result.rssKiB = parseBiggestInt(line.split(':')[1].strip.split(' ')[0])
    let m = mallinfo2()
    result.mallocBlocks = int64(m.hblks)
    result.mallocBytes = int64(m.uordblks + m.hblkhd)

proc descriptorKinds*(): string =
  ## The open descriptors by kind (fstat), the program's 0-2 included.
  var sock, pipe, reg, chr, other: int
  for kind, path in walkDir(FdDir):
    let fd = cint(parseInt(path.extractFilename))
    var st: Stat
    if fstat(fd, st) != 0:
      continue
    if S_ISSOCK(st.st_mode):
      inc sock
    elif S_ISFIFO(st.st_mode):
      inc pipe
    elif S_ISREG(st.st_mode):
      inc reg
    elif S_ISCHR(st.st_mode):
      inc chr
    else:
      inc other
  &"sockets={sock} pipes={pipe} files={reg} chardevs={chr} other={other}"

proc `$`*(c: Counts): string =
  &"fds={c.fds} threads={c.threads} rss={c.rssKiB} KiB " &
    &"malloc={c.mallocBytes} B in {c.mallocBlocks} blocks"
