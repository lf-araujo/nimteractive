## nimteractive — persistent warm Nim session server.
## Reads line-delimited JSON requests from stdin, writes responses to stdout.
##
## Three backend selectors, picked per request via the "backend" field:
##   "auto"   — try VM first; promote to native on FFI/importc errors (default).
##              The promoted backend sticks for subsequent eval/load_procs
##              requests in the session until the next :precompile.
##   "vm"     — NimScript VM. Fast eval, no FFI/importc support.
##   "native" — Compiled subprocess (Path B). Supports fastsem, arraymancer,
##              etc. Pays a per-eval compile cost.
##
## A session can hold a VM interpreter and a native core simultaneously.

import std/[times, strutils, sequtils]
import nimteractive/[protocol, session, native]

var gCore: NativeCore  # nil until a native :precompile succeeds
var gNativeImports: seq[string]
var gAutoBackend: Backend = beVm
  ## Resolved choice for backend=auto. Updated by handlePrecompileAuto;
  ## consulted by eval/load_procs when the request comes in as auto.

# ---------------------------------------------------------------------------
# Promotion rule for backend=auto.
#
# At :precompile the only code under evaluation is `import <module>`. So the
# failure modes are narrow:
#   - "cannot open file" → the user mistyped a module. Return the error
#     verbatim; promoting to native would just burn a slow compile to surface
#     the same message.
#   - everything else → the module exists but the VM can't handle it
#     (`importc`'d C calls, missing runtime routines like `deallocShared`,
#     SIMD intrinsics, …). Native always handles these, so we promote.
#
# Exhaustive marker matching turned out to be brittle: arraymancer fails with
# "attempting to call undeclared routine: 'deallocShared'", fastsem with
# something else, and so on. Inverting the rule (treat anything that isn't
# a missing-module error as FFI-flavoured) covers the cases we care about
# without a growing allowlist.
# ---------------------------------------------------------------------------

proc shouldPromoteOnVmFail(msg: string): bool =
  "cannot open file" notin msg.toLowerAscii

# ---------------------------------------------------------------------------
# Worker procs — pure: do the work, return a result tuple, never send.
# The handlers below decide what to send and when.
# ---------------------------------------------------------------------------

proc tryPrecompileVm(imports: seq[string]):
    tuple[err: string; elapsedMs: int] =
  let t0 = epochTime()
  let code = imports.mapIt("import " & it).join("\n")
  let (_, err) = gSession.setImports(code)
  result = (err, int((epochTime() - t0) * 1000))

proc tryPrecompileNative(imports: seq[string]):
    tuple[core: NativeCore; err: string; elapsedMs: int; cacheHit: bool] =
  let (core, elapsed, cacheHit, err) = startNativeCore(imports)
  result = (core, err, elapsed, cacheHit)

# ---------------------------------------------------------------------------
# Precompile handlers
# ---------------------------------------------------------------------------

proc handlePrecompileVm(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let r = tryPrecompileVm(req.imports)
  if r.err != "":
    send Response(id: req.id, kind: rkError, msg: r.err)
  else:
    send Response(id: req.id, kind: rkReady, cacheHit: false, elapsedMs: r.elapsedMs)

proc adoptNativeCore(core: NativeCore; imports: seq[string]) =
  if gCore != nil:
    gCore.shutdown()
  gCore = core
  gNativeImports = imports

proc handlePrecompileNative(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let r = tryPrecompileNative(req.imports)
  if r.err != "":
    send Response(id: req.id, kind: rkError, msg: r.err)
    return
  adoptNativeCore(r.core, req.imports)
  send Response(id: req.id, kind: rkReady,
                cacheHit: r.cacheHit, elapsedMs: r.elapsedMs)

proc handlePrecompileAuto(req: Request) =
  ## Try VM, fall through to native if and only if the VM error looks like an
  ## FFI/importc problem. Other errors (syntax, missing module) get returned
  ## as-is so users don't pay a native compile for a typo.
  send Response(id: req.id, kind: rkCompiling)
  let vm = tryPrecompileVm(req.imports)
  if vm.err == "":
    gAutoBackend = beVm
    send Response(id: req.id, kind: rkReady,
                  cacheHit: false, elapsedMs: vm.elapsedMs)
    return
  if not shouldPromoteOnVmFail(vm.err):
    send Response(id: req.id, kind: rkError, msg: vm.err)
    return
  # Module exists but VM can't run it → promote to native.
  let nat = tryPrecompileNative(req.imports)
  if nat.err != "":
    send Response(id: req.id, kind: rkError,
                  msg: "vm: " & vm.err & "\nnative: " & nat.err)
    return
  adoptNativeCore(nat.core, req.imports)
  gAutoBackend = beNative
  send Response(id: req.id, kind: rkReady,
                cacheHit: nat.cacheHit, elapsedMs: nat.elapsedMs)

proc handlePrecompile(req: Request) =
  case req.backend
  of beAuto:   handlePrecompileAuto(req)
  of beVm:     handlePrecompileVm(req)
  of beNative: handlePrecompileNative(req)

# ---------------------------------------------------------------------------
# load_procs and eval handlers
# ---------------------------------------------------------------------------

proc resolveBackend(b: Backend): Backend =
  if b == beAuto: gAutoBackend else: b

proc handleLoadProcsVm(req: Request) =
  send Response(id: req.id, kind: rkCompiling)
  let t0 = epochTime()
  let (_, err) = gSession.setProcs(req.procsCode)
  let elapsed = int((epochTime() - t0) * 1000)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkReloaded, elapsedMs: elapsed)

proc handleLoadProcsNative(req: Request) =
  if gCore == nil:
    send Response(id: req.id, kind: rkError,
                  msg: "native :procs requires a prior native :precompile")
    return
  send Response(id: req.id, kind: rkCompiling)
  let t0 = epochTime()
  let r = loadProcsNative(gCore, gNativeImports, req.procsCode)
  let elapsed = int((epochTime() - t0) * 1000)
  if r.err != "":
    send Response(id: req.id, kind: rkError, msg: r.err)
  else:
    send Response(id: req.id, kind: rkReloaded, elapsedMs: elapsed)

proc handleLoadProcs(req: Request) =
  case resolveBackend(req.backend)
  of beAuto:   handleLoadProcsVm(req)  # unreachable; resolveBackend never returns beAuto
  of beVm:     handleLoadProcsVm(req)
  of beNative: handleLoadProcsNative(req)

proc handleEvalVm(req: Request) =
  let (stdout, err) = gSession.evalBlock(req.evalCode)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkResult, stdout: stdout, value: "")

proc handleEvalNative(req: Request) =
  if gCore == nil:
    send Response(id: req.id, kind: rkError,
                  msg: "native backend requested but no :precompile has run")
    return
  let (stdout, err) = evalNative(gCore, gNativeImports, req.evalCode)
  if err != "":
    send Response(id: req.id, kind: rkError, msg: err)
  else:
    send Response(id: req.id, kind: rkResult, stdout: stdout, value: "")

proc handleEval(req: Request) =
  case resolveBackend(req.backend)
  of beAuto:   handleEvalVm(req)  # unreachable; resolveBackend never returns beAuto
  of beVm:     handleEvalVm(req)
  of beNative: handleEvalNative(req)

proc handleComplete(req: Request) =
  send Response(id: req.id, kind: rkCompletions, items: @[])

proc handleExit(req: Request) =
  if gCore != nil: gCore.shutdown()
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
      of opEval:       handleEval(req)
      of opComplete:   handleComplete(req)
      of opExit:       handleExit(req)
    except:
      send Response(id: "?", kind: rkError, msg: getCurrentExceptionMsg())
    sendPrompt()

main()
