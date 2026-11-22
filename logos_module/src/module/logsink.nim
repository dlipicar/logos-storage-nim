## storage_module's log output (plan §3.3): chronicles' output goes to standard error
## only, at the configured level and topic directives. There is no log file and no
## standard output: the Module Host passes the module's standard error on.

{.push raises: [], gcsafe.}

import std/terminal

import pkg/chronicles
import pkg/questionable/results

import pkg/storage/conf

type LogSinkFormat* {.pure.} = enum
  Text = "text"
  Json = "json"
  None = "none"

# Writer state in plain globals: under refc, a closure environment made on the module
# thread would be freed by that thread's GC while chronicles still held it (storage's
# conf.nim says the same).
var plainText: bool

proc writeStderr(msg: LogOutputStr) =
  try:
    stderr.write(msg)
    stderr.flushFile()
  except IOError as err:
    logLoggingFailure(cstring(msg), err)

proc noOutput(logLevel: LogLevel, msg: LogOutputStr) =
  discard

proc textOutput(logLevel: LogLevel, msg: LogOutputStr) =
  ## As storage's `auto` does for standard output: colours on a terminal, none
  ## otherwise.
  if plainText:
    writeStderr(stripAnsi(msg))
  else:
    writeStderr(msg)

proc jsonOutput(logLevel: LogLevel, msg: LogOutputStr) =
  writeStderr(msg)

proc setLogLevel*(level: string): ?!void =
  ## `log.level`, as storage's `--log-level`: a level (`trace` … `fatal`), then
  ## `;level:topic` directives (the level first, as chronicles reads them).
  try:
    updateLogLevel(level)
  except ValueError as exc:
    return failure(exc.msg)
  success()

proc setupLogSink*(format: LogSinkFormat, level: string): ?!void =
  ?setLogLevel(level)

  when defaultChroniclesStream.outputs.type.arity != 3:
    {.error: "storage_module needs storage's three chronicles sinks (config.nims)".}
  else:
    plainText = not isatty(stderr)
    defaultChroniclesStream.outputs[0].writer =
      if format == LogSinkFormat.Text: textOutput else: noOutput
    defaultChroniclesStream.outputs[1].writer =
      if format == LogSinkFormat.Json: jsonOutput else: noOutput
    defaultChroniclesStream.outputs[2].writer = noOutput

  success()
