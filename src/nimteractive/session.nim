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
  HistEntry = object
    code: string
    names: seq[string]  ## top-level let/var/const/proc names this entry declares

  Session* = ref object
    key: string
    blockCounter: int
    imports: string
    procs: string
    history: seq[HistEntry]
    kernelSchema: string  ## user's `type Kernel = object ...` source, "" if unset
    kernelPtr: pointer    ## host-owned, persists across :procs reloads and eval replay
    kernelSize: int

var gSession*: Session

proc newSession*(): Session =
  result = Session()

proc initGlobalSession*() =
  gSession = newSession()

proc declaredNames(code: string): seq[string] =
  ## Heuristic, line-based scan for names a block of code declares at top
  ## level — not a real parser, just enough to drive redefinition-shadowing
  ## (see evalBlock). Misses multi-line declarations split across lines
  ## before the first `=`, which is rare in practice.
  for rawLine in code.splitLines:
    let line = rawLine.strip()
    for prefix in ["let ", "var ", "const "]:
      if line.startsWith(prefix):
        let rest = line[prefix.len..^1]
        let eqIdx = rest.find('=')
        let namesPart = if eqIdx >= 0: rest[0..<eqIdx] else: rest
        for n in namesPart.split(','):
          var nm = n.strip(chars = Whitespace + {'(', ')'})
          let colonIdx = nm.find(':')
          if colonIdx >= 0: nm = nm[0..<colonIdx].strip()
          if nm.len > 0 and nm[0] in {'a'..'z', 'A'..'Z', '_'}:
            result.add(nm)
    if line.startsWith("proc "):
      let rest = line[5..^1]
      var nameEnd = rest.len
      let parenIdx = rest.find('(')
      if parenIdx >= 0 and parenIdx < nameEnd: nameEnd = parenIdx
      let starIdx = rest.find('*')
      if starIdx >= 0 and starIdx < nameEnd: nameEnd = starIdx
      let nm = rest[0..<nameEnd].strip()
      if nm.len > 0: result.add(nm)

proc withoutShadowed(entries: seq[HistEntry], names: seq[string]): seq[HistEntry] =
  ## Drop any history entry that declares a name being redefined by `names`
  ## — this is the "hot reload" mechanism: re-running an edited block that
  ## redeclares `let lines = ...` replaces the old declaration's entire
  ## entry (imports/side-effects included, like re-running an edited
  ## notebook cell) instead of erroring with "redefinition of 'lines'".
  if names.len == 0: return entries
  for e in entries:
    var shadowed = false
    for n in e.names:
      if n in names:
        shadowed = true
        break
    if not shadowed: result.add(e)

proc kernelTypeSource(s: Session): string =
  ## Always emit a `Kernel` type, even if no :kernel block was ever set, so
  ## eval scripts can unconditionally declare a `ptr Kernel` parameter.
  if s.kernelSchema.len > 0: s.kernelSchema else: "type Kernel = object\n"

proc referencesKernel(code: string): bool =
  ## Heuristic identifier scan (same spirit as declaredNames): does this
  ## block touch the persistent kernel at all? Used to decide whether the
  ## block's effect already persists on its own (in kernel memory) and so
  ## should run once rather than being replayed via history like an
  ## ordinary local-variable binding.
  for tok in code.split({' ', '\t', '\n', '(', ')', '.', ',', ':', '[', ']',
                         '=', '+', '-', '*', '/', '\'', '"', '{', '}', ';'}):
    if tok == "kernel": return true

proc scriptFor(s: Session, entries: seq[HistEntry]): string =
  result = s.imports
  result &= "\n" & s.kernelTypeSource()
  if s.procs != "": result &= "\n" & s.procs
  for entry in entries:
    result &= "\n" & entry.code

proc fullScript(s: Session): string =
  s.scriptFor(s.history)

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

type EntryProc = proc (kernel: pointer) {.cdecl, gcsafe.}

proc runLibEntry(soPath: string; kernelPtr: pointer): tuple[stdout: string, err: string] =
  ## Like runLib, but instead of relying on ctor auto-run, explicitly looks
  ## up and calls `nimteractive_entry(kernel: ptr Kernel)` after dlopen —
  ## the compiled unit's top level has no side-effecting statements in this
  ## path, only declarations, so this is the only place the block's code
  ## actually executes. Passing kernelPtr this way is what lets the block's
  ## writes to `kernel.*` persist in host-owned memory across separate
  ## dlopen/dlclose cycles (see spike/kernel-reload/).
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
    let entry = cast[EntryProc](lib.symAddr("nimteractive_entry"))
    if entry == nil:
      runErr = "internal error: nimteractive_entry symbol not found in " & soPath
    else:
      entry(kernelPtr)
    unloadLib(lib)

  stdout.flushFile()
  discard dup2(savedOut, STDOUT_FILENO)
  discard close(savedOut)

  var buf = newString(65536)
  let n = read(pipefd[0], addr buf[0], 65536)
  discard close(pipefd[0])

  let captured = if n > 0: buf[0..<n] else: ""
  result = (captured.strip(leading = false), runErr)

proc evalRawEntry(s: Session, script: string, tag: string, kernelPtr: pointer): tuple[stdout: string, err: string] =
  let (soPath, compileErr) = compiler.compileToLib(s.key, script, tag)
  if compileErr != "":
    return ("", compileErr)
  result = runLibEntry(soPath, kernelPtr)
  removeFile(soPath)
  removeFile(s.key.tmpDir / (tag & ".nim"))

const
  RuntimeErrorMarker = "\x01NIMTERACTIVE_RUNTIME_ERROR\x01"
  BeginMarker = "\x02NIMTERACTIVE_BEGIN\x02"
  EndMarker = "\x02NIMTERACTIVE_END\x02"

proc wrapGuarded(code: string): string =
  ## Bare `except:` does NOT catch Defect-derived exceptions (AssertionDefect,
  ## IndexDefect, ...) — those propagate out uncaught and abort the whole
  ## host process (confirmed: `doAssert false` inside an eval block killed
  ## the entire nimteractive server, not just that eval). `except Defect:`
  ## does catch them, so the block runs inside this guard.
  ## `import`/`from` lines have to stay outside the entry proc (Nim only
  ## allows them at top level), so they're hoisted out rather than indented.
  ## The rest of the code becomes the body of `nimteractive_entry`, called
  ## explicitly by runLibEntry with a pointer to the persistent kernel —
  ## the compiled unit's top level has no side-effecting statements left,
  ## only declarations, so nothing runs twice via the dlopen ctor.
  ## Begin/end markers bracket the block's own output so runGuarded can
  ## extract exactly this block's contribution regardless of what earlier
  ## history entries print when replayed alongside it — a byte-offset
  ## delta doesn't work once entries can be dropped (see withoutShadowed).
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
  result &= "proc nimteractive_entry(kernel: ptr Kernel) {.exportc, dynlib.} =\n"
  result &= "  echo \"" & BeginMarker & "\"\n"
  result &= "  try:\n"
  result &= indent(body.join("\n"), 4) & "\n"
  result &= "  except CatchableError, Defect:\n"
  result &= "    echo \"" & RuntimeErrorMarker & "\", getCurrentExceptionMsg()\n"
  result &= "  echo \"" & EndMarker & "\"\n"

proc runGuarded(s: Session; prefix: string; code: string; tag: string): tuple[stdout: string, err: string] =
  let (full, err) = s.evalRawEntry(prefix & "\n" & wrapGuarded(code), tag, s.kernelPtr)
  if err != "":
    return ("", err)
  let beginIdx = full.find(BeginMarker)
  if beginIdx < 0:
    return ("", "internal error: output markers not found in: " & full)
  let contentStart = full.find('\n', beginIdx) + 1
  let endIdx = full.find(EndMarker, contentStart)
  let content = if endIdx >= 0: full[contentStart ..< endIdx] else: full[contentStart..^1]
  let runtimeIdx = content.find(RuntimeErrorMarker)
  if runtimeIdx >= 0:
    return ("", content[runtimeIdx + RuntimeErrorMarker.len ..^ 1].strip())
  result = (content.strip(leading = false), "")

proc resetKernel(s: Session) =
  if s.kernelPtr != nil:
    dealloc(s.kernelPtr)
  s.kernelPtr = nil
  s.kernelSize = 0
  s.kernelSchema = ""

proc setImports*(s: Session; imports: seq[string]): tuple[stdout: string, err: string] =
  s.imports = imports.mapIt("import " & it).join("\n")
  s.procs = ""
  s.history = @[]
  s.resetKernel()
  s.key = compiler.cacheKey(imports)
  result = s.evalRaw(s.imports, s.nextTag())

proc setProcs*(s: Session; code: string): tuple[stdout: string, err: string] =
  ## Deliberately does NOT touch kernel state — that's the whole point:
  ## data a user has put in the kernel (see setKernel) survives a :procs
  ## redefinition, unlike history (which this does clear, same as before).
  s.procs = code
  s.history = @[]
  result = s.evalRaw(s.imports & "\n" & s.kernelTypeSource() & "\n" & s.procs, s.nextTag())

proc setKernel*(s: Session; schemaCode: string): tuple[stdout: string, err: string] =
  ## `schemaCode` must define `type Kernel = object ...` — nothing else.
  ## Compiles a throwaway probe to get sizeof(Kernel), then (re)allocates
  ## persistent, host-owned, zero-initialized storage of that size. Existing
  ## kernel data is lost on redeclaration (layout may have changed — no
  ## attempt to migrate old field values, matching Nim's own HCR limitation
  ## that live instances can't survive a type-layout change).
  let tag = s.nextTag("kernel")
  let probe = s.imports & "\n" & schemaCode & "\nproc nimteractive_kernel_size(): int {.exportc, dynlib.} = sizeof(Kernel)\n"
  let (soPath, compileErr) = compiler.compileToLib(s.key, probe, tag)
  if compileErr != "":
    return ("", compileErr)
  defer:
    removeFile(soPath)
    removeFile(s.key.tmpDir / (tag & ".nim"))

  let lib = loadLib(soPath)
  if lib == nil:
    return ("", "could not dlopen kernel schema probe")
  let sizeFn = cast[proc(): int {.cdecl, gcsafe.}](lib.symAddr("nimteractive_kernel_size"))
  if sizeFn == nil:
    unloadLib(lib)
    return ("", "schema must define 'type Kernel = object ...' with nothing else")
  let size = sizeFn()
  unloadLib(lib)

  s.resetKernel()
  s.kernelSize = size
  s.kernelPtr = alloc0(size)
  s.kernelSchema = schemaCode
  result = ("kernel ready (" & $size & " bytes)", "")

proc evalBlock*(s: Session; code: string): tuple[stdout: string, err: string] =
  ## Append to history, replay full script, return this block's own output.
  ## If a new entry redeclares a name an earlier entry declared (hot
  ## reload), the earlier entry is dropped from the replay first. If the
  ## expression "has to be used", retry with `echo` (prints the value),
  ## then fall back to `discard` for types with no $ operator.
  let trimmed = code.strip()

  # A block that touches the persistent kernel already gets its persistence
  # for free from kernel memory — replaying it via history would just
  # re-pay whatever it cost (e.g. an expensive load into a kernel field)
  # on every later unrelated eval, exactly the cost this feature exists to
  # avoid. So it runs once and is not added to history. Its effect (the
  # kernel field writes) persists on its own; any local `let`/`var` it
  # declares is NOT visible to later blocks — access kernel data directly
  # via `kernel.field` in each block that needs it instead.
  let oneShot = referencesKernel(trimmed)

  # Attempt 1: as-is
  block:
    let names = declaredNames(trimmed)
    let candidateHist = s.history.withoutShadowed(names)
    let (output, err) = s.runGuarded(s.scriptFor(candidateHist), trimmed, s.nextTag())
    if err == "":
      if not oneShot:
        s.history = candidateHist & HistEntry(code: trimmed, names: names)
      return (output, "")
    elif "has to be used" notin err:
      return ("", err)  # real error, don't touch history

  # Attempt 2: wrap in echo — shows the value like a proper REPL
  block:
    let echoCode = "echo " & trimmed
    let (output, err) = s.runGuarded(s.fullScript(), echoCode, s.nextTag("echo"))
    if err == "":
      if not oneShot:
        s.history.add HistEntry(code: echoCode, names: @[])
      return (output, "")

  # Attempt 3: discard — for types with no $ operator
  block:
    let discardCode = "discard " & trimmed
    let (output, err) = s.runGuarded(s.fullScript(), discardCode, s.nextTag("discard"))
    if err == "":
      if not oneShot:
        s.history.add HistEntry(code: discardCode, names: @[])
      return (output, "")

  # All attempts failed — return error without touching history
  result = ("", "error: " & trimmed)

proc resetSession*(s: Session) =
  s.imports = ""
  s.procs = ""
  s.history = @[]
  s.resetKernel()
