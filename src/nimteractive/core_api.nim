## Shared ABI between the core host binary and hot-loaded plugin .so's.
##
## Both sides compile this module from the same source, producing identical
## struct layouts. The host owns one `NimtxCtx` value; plugins receive
## `ptr NimtxCtx` and read/write its fields through inline procs whose code
## is duplicated into each .so but operates on the same struct in memory.
##
## With -d:useMalloc, allocations from any .so go through libc malloc/free
## (single shared heap), so blobs put by the host are valid for plugins to
## read, and vice versa.
##
## State transfer protocol (see native.nim for the orchestration):
##   - dumpState  (in old session.so, before dlclose):
##       for each persistent var, putBlob(name, addr var, sizeof(var)),
##       then zeroMem(addr var, sizeof(var)) to neutralise the destructor.
##   - restoreOrInit (in new session.so, after dlopen):
##       if hasBlob(name), takeBlob copies the bytes into the new .so's var
##       in-place (no Nim assignment, refcount preserved); otherwise the
##       generated initializer expression runs.

import std/tables

type
  Slot* = object
    p*: pointer
    size*: int

  NimtxCtx* = object
    slots*: Table[string, Slot]

proc putBlob*(ctx: ptr NimtxCtx; name: string; src: pointer; size: int) =
  ## Copy `size` bytes from `src` into a freshly-malloc'd slot under `name`.
  ## Replaces any prior slot with the same name.
  if ctx[].slots.hasKey(name):
    dealloc(ctx[].slots[name].p)
  let p = alloc(size)
  copyMem(p, src, size)
  ctx[].slots[name] = Slot(p: p, size: size)

proc hasBlob*(ctx: ptr NimtxCtx; name: string): bool {.inline.} =
  ctx[].slots.hasKey(name)

proc takeBlob*(ctx: ptr NimtxCtx; name: string; dst: pointer; size: int): bool =
  ## If `name` has a slot of matching `size`, copy its bytes into `dst` and
  ## drop the slot (caller now owns the bytes). Returns true on success.
  ## Mismatched-size slots are dropped without copying — caller falls back
  ## to running the initializer.
  if not ctx[].slots.hasKey(name):
    return false
  let s = ctx[].slots[name]
  ctx[].slots.del(name)
  if s.size == size:
    copyMem(dst, s.p, size)
    dealloc(s.p)
    return true
  dealloc(s.p)
  return false

proc dropBlob*(ctx: ptr NimtxCtx; name: string) =
  ## Discard any slot under `name`, freeing its bytes. Used when the user
  ## re-declares a name in a fresh block — we want the new initializer to
  ## run rather than restoring the old value.
  if ctx[].slots.hasKey(name):
    dealloc(ctx[].slots[name].p)
    ctx[].slots.del(name)
