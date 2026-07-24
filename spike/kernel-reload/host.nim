## Persistent "kernel" process: owns State in memory that outlives any
## single reloadable .so. Reload = compile new .so, dlopen it, look up
## its exported proc, call it with a pointer to the SAME State memory,
## dlclose the old one. No Nim HCR, no -d:useNimRtl, no osproc needed
## at runtime (the .so's are precompiled by the test harness below).

import std/dynlib
import core

type BumpProc = proc (s: ptr State) {.cdecl, gcsafe.}

var state = create(State)  # raw alloc: host owns this memory, never freed by a .so

proc callBump(libPath: string) =
  let lib = loadLib(libPath)
  if lib == nil:
    echo "FAILED to load ", libPath
    quit 1
  let bump = cast[BumpProc](lib.symAddr("bump"))
  if bump == nil:
    echo "FAILED to find symbol 'bump' in ", libPath
    quit 1
  bump(state)
  unloadLib(lib)

echo "=== v1 loaded ==="
callBump("logic_v1.dylib")
callBump("logic_v1.dylib")
callBump("logic_v1.dylib")
echo "state after 3x v1 bump: counter=", state.counter, " total=", state.total

echo "=== swapping to v2 (state must persist across this) ==="
callBump("logic_v2.dylib")
echo "state after 1x v2 bump: counter=", state.counter, " total=", state.total
doAssert state.counter == 13, "expected 3 + 10 = 13, got " & $state.counter
doAssert state.total == 104.5, "expected 4.5 + 100.0 = 104.5, got " & $state.total

echo "=== swap back to v1 (also must persist) ==="
callBump("logic_v1.dylib")
echo "state after 1x v1 bump again: counter=", state.counter, " total=", state.total
doAssert state.counter == 14
doAssert state.total == 106.0
doAssert state.tags == @["v1-1", "v1-2", "v1-3", "v2-13", "v1-14"]
echo "tags after all swaps: ", state.tags

echo "PASS: state (including a live ORC seq[string]) survived two module swaps with no HCR machinery."
