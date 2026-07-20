## Session: growing script buffer, replayed through a real compiler each eval.
##
## Every eval re-runs imports+procs+history+newCode as one program: write it
## to a .nim file, `nim c --app:lib` it against a persistent nimcache dir
## (keyed by imports/nim-version/lockfile, see compiler.nim), dlopen the
## resulting .so, call its exported NimMain (which executes the module's
## top-level statements — that's where all the work and stdout happen),
## then dlclose immediately. Nothing needs to survive across the .so
## boundary since each replay is self-contained, so unlike a persistent
## plugin architecture there is no reason to leak the library.
##
## This replaces an earlier NimScript-VM-based implementation. NimScript is
## an AST interpreter with no FFI, so it could never import datamancer/
## arraymancer/fastsem-style packages that lean on C interop or dynlib
## bindings — the actual reason interactive use never worked.

import std/[dynlib, os, posix, strutils, sequtils]
import ./compiler

type
  Session* = ref object
    key: string
    blockCounter: int
    imports: string
    procs: string
    history: string
    outputBaseline: int

var gSession*: Session

proc newSession*(): Session =
  result = Session()

proc initGlobalSession*() =
  gSession = newSession()

proc fullScript(s: Session): string =
  result = s.imports
  if s.procs != "": result &= "\n" & s.procs
  if s.history != "": result &= "\n" & s.history

proc nextTag(s: Session; suffix: string = ""): string =
  inc s.blockCounter
  result = "block_" & $s.blockCounter
  if suffix != "": result &= "_" & suffix

proc runLib(soPath: string): tuple[stdout: string, err: string] =
  ## dlopen `soPath`. Nim's `--app:lib` output registers NimMain as a POSIX
  ## constructor (NIM_POSIX_INIT), so it runs automatically as part of
  ## dlopen itself — that's where top-level statements execute and stdout
  ## comes from. Calling NimMain again by hand would just re-run everything
  ## a second time, so we don't. dlclose immediately after.
  var pipefd: array[2, cint]
  if pipe(pipefd) != 0:
    return ("", "pipe() failed")

  let savedOut = dup(STDOUT_FILENO)
  discard dup2(pipefd[1], STDOUT_FILENO)
  discard close(pipefd[1])

  var runErr = ""
  let lib = loadLib(soPath)
  if lib == nil:
    runErr = "could not dlopen " & soPath
  else:
    unloadLib(lib)

  stdout.flushFile()
  discard dup2(savedOut, STDOUT_FILENO)
  discard close(savedOut)

  var buf = newString(65536)
  let n = read(pipefd[0], addr buf[0], 65536)
  discard close(pipefd[0])

  let captured = if n > 0: buf[0..<n] else: ""
  result = (captured.strip(leading = false), runErr)

proc evalRaw(s: Session, script: string, tag: string): tuple[stdout: string, err: string] =
  let (soPath, compileErr) = compiler.compileToLib(s.key, script, tag)
  if compileErr != "":
    return ("", compileErr)
  result = runLib(soPath)
  removeFile(soPath)
  removeFile(s.key.tmpDir / (tag & ".nim"))

const RuntimeErrorMarker = "\x01NIMTERACTIVE_RUNTIME_ERROR\x01"

proc wrapGuarded(code: string): string =
  ## Bare `except:` does NOT catch Defect-derived exceptions (AssertionDefect,
  ## IndexDefect, ...) — those propagate out of NimMain uncaught and abort the
  ## whole host process (confirmed: `doAssert false` inside an eval block
  ## kills the entire nimteractive server, not just that eval). `except
  ## Defect:` does catch them, so the block runs inside this guard.
  ## `import`/`from` lines have to stay outside the try (Nim only allows
  ## them at top level), so they're hoisted out rather than indented.
  var imports, body: seq[string]
  for line in code.splitLines:
    let s = line.strip()
    if s.startsWith("import ") or s.startsWith("import\t") or s.startsWith("from "):
      imports.add(line)
    else:
      body.add(line)
  result = ""
  if imports.len > 0:
    result &= imports.join("\n") & "\n"
  result &= "try:\n" & indent(body.join("\n"), 2) &
    "\nexcept CatchableError, Defect:\n" &
    "  echo \"" & RuntimeErrorMarker & "\", getCurrentExceptionMsg()"

proc runGuarded(s: Session; prefix: string; code: string; tag: string): tuple[stdout: string, err: string] =
  let (full, err) = s.evalRaw(prefix & "\n" & wrapGuarded(code), tag)
  if err != "":
    return ("", err)
  let idx = full.find(RuntimeErrorMarker)
  if idx >= 0:
    return ("", full[idx + RuntimeErrorMarker.len ..^ 1].strip())
  result = (full, "")

proc setImports*(s: Session; imports: seq[string]): tuple[stdout: string, err: string] =
  s.imports = imports.mapIt("import " & it).join("\n")
  s.procs = ""
  s.history = ""
  s.outputBaseline = 0
  s.key = compiler.cacheKey(imports)
  result = s.evalRaw(s.imports, s.nextTag())

proc setProcs*(s: Session; code: string): tuple[stdout: string, err: string] =
  s.procs = code
  s.history = ""
  s.outputBaseline = 0
  result = s.evalRaw(s.imports & "\n" & s.procs, s.nextTag())

proc deltaOut(s: Session; full: string): string =
  if full.len > s.outputBaseline: full[s.outputBaseline..^1].strip()
  else: ""

proc evalBlock*(s: Session; code: string): tuple[stdout: string, err: string] =
  ## Append to history, replay full script, return only the new output delta.
  ## If the expression "has to be used", retry with `echo` (prints the value),
  ## then fall back to `discard` for types with no $ operator.
  let trimmed = code.strip()

  # Attempt 1: as-is
  block:
    let (full, err) = s.runGuarded(s.fullScript(), trimmed, s.nextTag())
    if err == "":
      s.history &= "\n" & trimmed
      let newOut = s.deltaOut(full)
      s.outputBaseline = full.len
      return (newOut, "")
    elif "has to be used" notin err:
      return ("", err)  # real error, don't touch history

  # Attempt 2: wrap in echo — shows the value like a proper REPL
  block:
    let echoCode = "echo " & trimmed
    let (full, err) = s.runGuarded(s.fullScript(), echoCode, s.nextTag("echo"))
    if err == "":
      s.history &= "\n" & echoCode
      let newOut = s.deltaOut(full)
      s.outputBaseline = full.len
      return (newOut, "")

  # Attempt 3: discard — for types with no $ operator
  block:
    let discardCode = "discard " & trimmed
    let (full, err) = s.runGuarded(s.fullScript(), discardCode, s.nextTag("discard"))
    if err == "":
      s.history &= "\n" & discardCode
      let newOut = s.deltaOut(full)
      s.outputBaseline = full.len
      return (newOut, "")

  # All attempts failed — return error without touching history
  result = ("", "error: " & trimmed)

proc resetSession*(s: Session) =
  s.imports = ""
  s.procs = ""
  s.history = ""
  s.outputBaseline = 0
