## nimteractive — persistent warm Nim session server.
## Reads line-delimited JSON requests from stdin, writes responses to stdout.
##
## Session buffer structure:
##   imports  <- set by "precompile" op, warms module graph
##   procs    <- set by "load_procs" op, replaced on each reload
##   history  <- "eval" ops appended sequentially
##   kernel   <- set by "set_kernel" op: host-owned persistent memory for a
##               user-declared `type Kernel = object ...`. Eval blocks that
##               reference `kernel` run once (not replayed via history) —
##               their effect on kernel memory persists on its own, and
##               survives a "load_procs" reload since that only clears
##               history, never the kernel.
##
## State persists across evals. Changing procs clears history (expected)
## but never the kernel. Changing imports resets everything, kernel
## included (module graph rebuilt).

import std/[times, strutils]
import nimteractive/[protocol, session]

proc handlePrecompile(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let t0 = epochTime()
  let (_, err) = gSession.setImports(req.imports)
  let elapsed = int((epochTime() - t0) * 1000)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkReady, cacheHit: false, elapsedMs: elapsed)

proc handleLoadProcs(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let t0 = epochTime()
  let (_, err) = gSession.setProcs(req.procsCode)
  let elapsed = int((epochTime() - t0) * 1000)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkReloaded, elapsedMs: elapsed)

proc handleSetKernel(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let t0 = epochTime()
  let (_, err) = gSession.setKernel(req.kernelCode)
  let elapsed = int((epochTime() - t0) * 1000)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkKernelReady, elapsedMs: elapsed)

proc handleEval(req: Request) =
  let (stdout, err) = gSession.evalBlock(req.evalCode)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkResult, stdout: stdout, value: "")

proc handleComplete(req: Request) =
  # Placeholder — symbol completion from module graph is a future feature
  send Response(id: req.id, kind: rkCompletions, items: @[])

proc handleExit(req: Request) =
  send Response(id: req.id, kind: rkResult, stdout: "bye", value: "")
  stdout.flushFile()
  quit(0)

const Prompt = "nim> "

proc sendPrompt() =
  stdout.write("\n" & Prompt)
  stdout.flushFile()

proc main() =
  initGlobalSession()
  sendPrompt()
  for line in stdin.lines:
    let line = line.strip()
    if line == "": continue
    try:
      let req = parseRequest(line)
      case req.op
      of opPrecompile: handlePrecompile(req)
      of opLoadProcs:  handleLoadProcs(req)
      of opSetKernel:  handleSetKernel(req)
      of opEval:       handleEval(req)
      of opComplete:   handleComplete(req)
      of opExit:       handleExit(req)
    except:
      send Response(id: "?", kind: rkError, msg: getCurrentExceptionMsg())
    sendPrompt()

main()
