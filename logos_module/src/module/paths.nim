## storage_module's paths (plan §3.7; G429, G99; Q4 (a)). A path names this module's own
## filesystem namespace, never the caller's. It is absolute, has no `..`, and lies
## inside one of the configured roots, compared after resolving symbolic links; both
## lists are empty by default, so the path methods are off until the operator names
## directories. The check and the open are two steps, so a download opens its target
## exclusively (create, never overwrite) and writes it itself, and the README says a
## root must not be writable by anyone the operator does not trust.

{.push raises: [], gcsafe.}

import std/[os, strutils]
import pkg/results
when defined(posix):
  import std/posix

  var O_NOFOLLOW {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
    ## not in std/posix; Linux and macOS both define it

type
  PathCode* {.pure.} = enum
    invalidPath ## relative, or with a `..` component
    notPermitted ## outside every root, or no root configured
    unavailable
      ## a root or file that cannot be read or written, a missing file, a target that exists

  PathError* = object
    code*: PathCode
    detail*: string

func pathError(code: PathCode, detail: string): PathError =
  PathError(code: code, detail: detail)

proc checkForm(path: string): Result[void, PathError] =
  ## [G429] Absolute only, and no `..` component. Never resolved against a working
  ## directory.
  if path.len == 0 or not isAbsolute(path):
    return err(pathError(PathCode.invalidPath, "the path is not absolute"))
  if '\0' in path:
    return err(pathError(PathCode.invalidPath, "the path holds a NUL byte"))
  for part in path.split({DirSep, AltSep}):
    if part == "..":
      return err(pathError(PathCode.invalidPath, "the path has a '..' component"))
  ok()

proc resolved(path: string): Result[string, string] =
  ## The path with every symbolic link resolved (`realpath`). It must exist.
  try:
    ok(expandFilename(path))
  except OSError as e:
    err(e.msg)

func inside(path, root: string): bool =
  ## `path` is `root` or below it; both resolved.
  if path == root:
    return true
  let prefix =
    if root.endsWith(DirSep):
      root
    else:
      root & DirSep
  path.startsWith(prefix)

proc withinRoots(path: string, roots: openArray[string]): Result[void, PathError] =
  ## `path` (resolved) lies inside one of `roots`, each resolved now: a root may itself
  ## be a link. A root that cannot be resolved is skipped.
  if roots.len == 0:
    return
      err(pathError(PathCode.notPermitted, "no root is configured for this method"))
  for root in roots:
    let r = resolved(root).valueOr:
      continue
    if inside(path, r):
      return ok()
  err(pathError(PathCode.notPermitted, "the path is outside every configured root"))

proc missing(path: string, roots: openArray[string], what: string): PathError =
  ## A path that does not resolve: `path-unavailable` when its nearest existing ancestor
  ## lies inside a root, else `path-not-permitted`. Outside the roots, nothing is told
  ## about what exists.
  var at = parentDir(path)
  while at.len > 0:
    let r = resolved(at)
    if r.isOk:
      let inRoots = withinRoots(r.get, roots)
      if inRoots.isErr:
        return inRoots.error
      return pathError(PathCode.unavailable, what)
    let up = parentDir(at)
    if up == at:
      break
    at = up
  pathError(PathCode.notPermitted, "the path is outside every configured root")

proc checkImport*(path: string, roots: openArray[string]): Result[string, PathError] =
  ## `upload_file`'s path, inside `files.import_roots`: an existing regular file. The
  ## answer is the resolved path, which the upload opens.
  ?checkForm(path)
  let real = resolved(path).valueOr:
    return err(missing(path, roots, "the file does not exist"))
  ?withinRoots(real, roots)
  try:
    if getFileInfo(real).kind != pcFile:
      return err(pathError(PathCode.unavailable, "the path is not a regular file"))
  except OSError as e:
    return err(pathError(PathCode.unavailable, "the file cannot be read: " & e.msg))
  ok(real)

proc checkExport*(path: string, roots: openArray[string]): Result[string, PathError] =
  ## `download_to_file`'s path, inside `files.export_roots`: a file that does not exist
  ## yet, in an existing directory. The answer is the target, its directory resolved.
  ?checkForm(path)
  let name = extractFilename(path)
  if name.len == 0:
    return err(pathError(PathCode.invalidPath, "the path names no file"))
  let dir = resolved(parentDir(path)).valueOr:
    return err(missing(parentDir(path), roots, "the target's directory does not exist"))
  ?withinRoots(dir, roots)
  let target = dir / name
  if symlinkExists(target) or fileExists(target) or dirExists(target):
    return err(
      pathError(PathCode.unavailable, "the target exists: a download never overwrites")
    )
  ok(target)

proc createExclusive*(target: string): Result[File, PathError] =
  ## Opens `target` for writing, created now: it fails if anything is there, a link
  ## included, so a target that appeared since the check is never written through.
  when defined(posix):
    let fd = posix.open(
      cstring(target),
      O_WRONLY or O_CREAT or O_EXCL or O_NOFOLLOW or O_CLOEXEC,
      Mode(0o600),
    )
    if fd < 0:
      let e = osErrorMsg(osLastError())
      return err(pathError(PathCode.unavailable, "the target cannot be created: " & e))
    var f: File
    if not open(f, FileHandle(fd), fmWrite):
      discard posix.close(fd)
      return err(pathError(PathCode.unavailable, "the target cannot be opened"))
    ok(f)
  else:
    # [IMPL] No exclusive create here: the check above is the only guard.
    if fileExists(target) or symlinkExists(target):
      return err(
        pathError(
          PathCode.unavailable, "the target exists: a download never overwrites"
        )
      )
    var f: File
    if not open(f, target, fmWrite):
      return err(pathError(PathCode.unavailable, "the target cannot be created"))
    ok(f)

proc openForRead*(real: string): Result[File, PathError] =
  var f: File
  if not open(f, real, fmRead):
    return err(pathError(PathCode.unavailable, "the file cannot be read"))
  ok(f)

{.pop.}
