# nimteractive

Persistent warm Nim session for interactive use from Emacs org-babel and Jupyter.

## The Problem

Interactive data work needs real Nim: heavy libraries (datamancer,
arraymancer) that lean on generics, C interop, and dynlib bindings. An
earlier version of this project evaluated blocks with NimScript's VM
(`compiler/nimeval`'s `Interpreter`) for "instant" eval. NimScript is an
AST interpreter with **no FFI** — it cannot `import` anything that touches
compiled C code, which is exactly what datamancer/arraymancer do. That
approach could never run the target workload; it's been replaced.

## Architecture

One layer, replayed through the real compiler on every eval:

```
┌──────────────────────────────────────────────────────────────────┐
│  SESSION  (growing script: imports + procs + history)            │
│                                                                    │
│  Each eval block appends to `history` and replays the whole      │
│  accumulated script for real:                                    │
│                                                                    │
│    write .nim file → `nim c --app:lib` against a persistent      │
│    nimcache dir (keyed by sha256(imports | nim version |         │
│    nimble.lock)) → dlopen the .so (Nim's --app:lib output runs   │
│    NimMain as a POSIX constructor, executing all top-level       │
│    statements and producing stdout) → dlclose immediately        │
│                                                                    │
│  Because the nimcache is shared and persistent, only the new     │
│  delta needs re-codegen/re-link per block — datamancer's heavy   │
│  import cost is paid once, at :precompile time.                  │
└──────────────────────────────────────────────────────────────────┘
```

Every replay is self-contained (imports+procs+history+new code compiled
as one program), so cross-block `let`/`var` state works for free — no
typed value store or cross-`.so` ABI needed. The trade-off: eval is a
real compile+link, not instant. Sub-second once the nimcache is warm,
not zero.

### Hot reload (redefinition-shadowing)

History isn't just a growing string — each entry tracks the top-level
`let`/`var`/`const`/`proc` names it declares (`declaredNames` in
session.nim, a line-based heuristic, not a real parser). When a new
block redeclares an existing name, the earlier entry that declared it is
dropped from the replay before compiling, instead of erroring with
"redefinition of 'x'". This lets you edit-and-rerun the same conceptual
block repeatedly, like a REPL cell, without resetting the whole session.

Known limitation: if a later, *unrelated* block already reads the first
declaration before it gets shadowed by a second redefinition, that
in-between block is left with a dangling reference once the name it
depends on disappears from the replay — no dependency tracking, so this
surfaces as a compile error rather than being silently handled. Recover
by re-running (or removing) the affected block.

### Persistent kernel (`:kernel t`)

Redefinition-shadowing solves *editing* a block; it doesn't solve
`:procs t` wiping `history` on every reload, which forces you to re-pay
whatever an earlier block's setup cost was (e.g. loading a big
dataframe) just to tweak an unrelated helper proc. Nim's own real hot
code reloading (`--hotCodeReloading:on`) was investigated as a fix and
rejected — it forces `-d:useNimRtl`, which doesn't compile alongside
`osproc` on this Nim version (open upstream bug, Nim issue #23162), and
`osproc` is load-bearing for `compiler.nim`'s own `nim c` invocation.

The `:kernel t` block type takes a different approach, modeled on how
NimForUE reloads Unreal plugin code without Nim's HCR: durable state
lives in memory the *host* (the running `nimteractive` process) owns
directly, never inside a disposable `.so` — the `.so` only supplies
behavior that operates on that memory through a stable, pre-declared
type. A `:kernel t` block's body must be exactly a type declaration:

```org
#+begin_src nim :session analysis :kernel t
type Kernel = object
  df: DataFrame
  fitted: bool
#+end_src
```

`setKernel` compiles a throwaway probe module just to get
`sizeof(Kernel)`, then `alloc0`s that many bytes on the host side and
keeps the pointer in `Session.kernelPtr` for the life of the process.
Every later eval script — the ordinary replayed kind — is compiled with
an unconditional `type Kernel = ...` (this schema, or an empty
placeholder if no `:kernel` block was ever set) and its guarded body
becomes a `proc nimteractive_entry(kernel: ptr Kernel) {.exportc,
dynlib.}`; the host calls that proc explicitly right after `dlopen`,
passing `Session.kernelPtr`, instead of relying on the `--app:lib` ctor
auto-run (see `runLibEntry` in session.nim). `:procs t` reloads
(`setProcs`) still clear `history`, exactly as before — they never
touch `kernelPtr`, which is the whole point.

A block that references the identifier `kernel` at all (`referencesKernel`
in session.nim, a heuristic token scan like `declaredNames`) is treated
as one-shot: it runs, its effect on kernel memory persists on its own,
and it is *not* added to `history` — replaying it would just re-pay
whatever it cost on every later unrelated eval, which is exactly the
cost this feature exists to avoid. The trade-off: any local `let`/`var`
such a block declares is not carried forward to later blocks (since it's
never replayed) — read kernel fields directly (`kernel.df`) from each
block that needs them instead.

Confirmed by a standalone spike (`spike/kernel-reload/` on branch
`kernel-state-reload`) before implementing this: 200 alternating swaps
between two independently-compiled `.so` versions, mutating a shared
`ptr State` with a growable `seq[string]` field, ran clean under
AddressSanitizer — no heap corruption, no use-after-free, no leaks. That
was the open question (whether separately-compiled `.so`s can safely
grow/free an ORC-managed value passed by pointer without a shared
runtime), and it held up empirically on this Nim 2.2.8/macOS arm64 setup.

Known limitation: redeclaring `:kernel t` with a changed schema resets
the data (old bytes are `dealloc`'d, new storage is zero-initialized) —
there's no attempt to migrate field values across a layout change, the
same wall Nim's own HCR hits with live instances.

```org
# 1. Core chunk — run once, triggers compilation if cache miss
#+begin_src nim :session analysis :precompile t
import datamancer
import fastsem
#+end_src

# 2. Procs chunk — re-executed (and history cleared) on every run
#+begin_src nim :session analysis :procs t
proc normalize(df: DataFrame, col: string): DataFrame =
  let mu = df[col].mean
  let sd = df[col].std
  result = df.mutate(col, (c: float) => (c - mu) / sd)
#+end_src

# 3. Regular eval blocks — real compile against the warm nimcache
#+begin_src nim :session analysis
let df = readCsv("data.csv")
let clean = df.normalize("score")
echo clean.head(5)
#+end_src
```

## Protocol

Line-delimited JSON over stdin/stdout. Synchronous request/response per message.

```
→ {"op": "eval",       "code": "...", "id": "1"}
← {"op": "result",     "id": "1", "stdout": "...", "value": "..."}
← {"op": "error",      "id": "1", "msg": "..."}

→ {"op": "precompile", "imports": ["datamancer", "fastsem"], "id": "2"}
← {"op": "compiling",  "id": "2"}
← {"op": "ready",      "id": "2", "cache_hit": true, "elapsed_ms": 80}

→ {"op": "load_procs", "code": "...", "id": "3"}
← {"op": "compiling",  "id": "3"}
← {"op": "reloaded",   "id": "3", "elapsed_ms": 1200}

→ {"op": "set_kernel", "code": "type Kernel = object\n  df: DataFrame\n", "id": "4"}
← {"op": "compiling",  "id": "4"}
← {"op": "kernel_ready", "id": "4", "elapsed_ms": 300}

→ {"op": "complete",   "code": "df[\"", "cursor": 4, "id": "5"}
← {"op": "completions","id": "5", "items": ["col1", "col2"]}
```

## File Layout

```
nimteractive/
├── nimteractive.nimble
├── DESIGN.md
├── src/
│   ├── nimteractive.nim        # entry point / server loop
│   └── nimteractive/
│       ├── protocol.nim        # JSON message types, read/write
│       ├── compiler.nim        # cache key/dir helpers, compileToLib
│       └── session.nim         # growing script, compile+dlopen+dlclose eval
├── tests/
│   └── smoke-test.org          # org-babel regression fixture
└── ob-nimteractive.el          # org-babel backend + comint buffer
```

## Cache Strategy

Cache key: `sha256(sorted_imports | nim_version | nimble.lock)`

Stored in `~/.cache/nimteractive/<hash>/`:
- `nimcache/` — Nim's own incremental build cache, persistent across evals
  in the session; this is what keeps a datamancer-heavy delta compile fast
- `tmp/<tag>.nim`, `tmp/<tag>.so` — per-eval source/library, removed right
  after each `dlclose`

Cache invalidates automatically on Nim upgrade or package version change.

## Eval Mechanism

1. `evalBlock` appends the new code to `history` and composes
   `imports + Kernel type + procs + history` into one script (attempt 1;
   attempts 2/3 retry with `echo`/`discard` wrapping for expression
   statements — see `session.nim`)
2. `compiler.compileToLib` writes it to `tmp/<tag>.nim` and runs
   `nim c --app:lib -d:release --nimcache:<key>/nimcache -o:<tag>.so`
3. `dlopen`s the `.so`. Everything except the new block's own code is
   plain declarations (imports, the `Kernel` type, `:procs`-defined
   procs, replayed history) — no side effects at `--app:lib`'s ctor
   auto-run. The new block's guarded body is instead the definition of
   `proc nimteractive_entry(kernel: ptr Kernel) {.exportc, dynlib.}`,
   which `runLibEntry` looks up via `symAddr` and calls explicitly right
   after `dlopen`, passing `Session.kernelPtr` — that call is where the
   block's code actually executes and stdout is produced (captured via
   a pipe around the whole `loadLib`/call/`unloadLib` sequence)
4. `dlclose`s immediately after — nothing else needs to survive across
   the boundary, since the next eval recompiles everything from scratch
   anyway, *except* whatever the block wrote into `kernel.*` fields,
   which lives in host memory outside the `.so` entirely (see "Persistent
   kernel" above)
5. Begin/end markers bracket the block's own stdout so it can be
   extracted exactly, regardless of what earlier history entries print
   when replayed alongside it

`:procs t` blocks go through the same compile path (`setProcs`), just
clearing `history` first — same documented trade-off as before:
variables that depended on the old proc signatures are gone and must be
re-established. Kernel data is the exception: `setProcs` never touches
`kernelPtr`, so state declared via `:kernel t` survives a `:procs`
reload untouched.

## Emacs Integration

- `*Nimteractive:<name>*` comint buffer — interactive terminal, shared process with ob
- `C-c C-v z` — jump to (or start) the session buffer (like ESS)
- `RET` — send expression from comint buffer
- `:session <name>` header — named sessions, multiple sessions supported
- Opening a nim block with `C-c '` shows the session buffer alongside the edit buffer

## Out of Scope (for now)

- Checkpoint/restore of VM state
- VS Code extension
- TCP socket transport (stdin/stdout pipe only)
