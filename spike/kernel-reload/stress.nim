import std/dynlib
import core

type BumpProc = proc (s: ptr State) {.cdecl, gcsafe.}

var state = create(State)

proc callBump(libPath: string) =
  let lib = loadLib(libPath)
  doAssert lib != nil
  let bump = cast[BumpProc](lib.symAddr("bump"))
  doAssert bump != nil
  bump(state)
  unloadLib(lib)

for i in 1..200:
  callBump(if i mod 2 == 0: "logic_v1.dylib" else: "logic_v2.dylib")

echo "final counter=", state.counter, " total=", state.total, " tags.len=", state.tags.len
doAssert state.tags.len == 200
for t in state.tags:
  doAssert t.len > 0
echo "PASS: 200 alternating swaps, seq grew across many reallocations, no corruption."
