## Cache key computation and stdlib path discovery.
## The precompile step warms up the module graph inside the running process;
## no separate host binary is needed.

import std/[os, osproc, sha1, algorithm, strutils]

const CacheBase = "~/.cache/nimteractive"

proc cacheDir*(): string =
  expandTilde(CacheBase)

proc nimVersion*(): string =
  let (output, _) = execCmdEx("nim --version")
  result = output.splitLines()[0]

proc lockfileHash*(): string =
  let lf = getCurrentDir() / "nimble.lock"
  if fileExists(lf): $secureHash(readFile(lf))
  else: ""

proc cacheKey*(imports: seq[string]): string =
  let raw = imports.sorted.join("|") & "|" & nimVersion() & "|" & lockfileHash()
  result = ($secureHash(raw))[0..15]

proc sessionCacheDir*(key: string): string =
  cacheDir() / key

proc procsSo*(key: string): string =
  sessionCacheDir(key) / "procs.so"

proc procsSource*(key: string): string =
  sessionCacheDir(key) / "procs.nim"

proc tmpDir*(key: string): string =
  sessionCacheDir(key) / "tmp"

proc nimcacheDir*(key: string): string =
  sessionCacheDir(key) / "nimcache"

proc compileToLib*(key: string; source: string; tag: string): tuple[soPath: string, err: string] =
  ## Compile `source` for real (not NimScript) into a shared library, reusing
  ## a persistent nimcache dir keyed by `key` so heavy imports (datamancer,
  ## arraymancer, ...) only pay generic instantiation / C compilation once.
  ## `tag` must be unique per call site (caller's job) to avoid clobbering
  ## concurrent/retry compiles sharing the same cache dir.
  let dir = tmpDir(key)
  createDir(dir)
  createDir(nimcacheDir(key))
  let srcPath = dir / (tag & ".nim")
  let soPath = dir / (tag & ".so")
  writeFile(srcPath, source)
  let cmd = "nim c --app:lib -d:release --hints:off --warnings:off " &
            "--nimcache:" & quoteShell(nimcacheDir(key)) & " " &
            "-o:" & quoteShell(soPath) & " " & quoteShell(srcPath)
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    return ("", output)
  result = (soPath, "")
