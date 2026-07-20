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

→ {"op": "complete",   "code": "df[\"", "cursor": 4, "id": "4"}
← {"op": "completions","id": "4", "items": ["col1", "col2"]}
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
   `imports + procs + history` into one script
2. `compiler.compileToLib` writes it to `tmp/<tag>.nim` and runs
   `nim c --app:lib -d:release --nimcache:<key>/nimcache -o:<tag>.so`
3. `dlopen`s the `.so` — Nim's `--app:lib` output runs `NimMain` as a
   POSIX constructor at load time, executing all top-level statements
   (imports, procs, every prior history line, and the new code) and
   producing the stdout captured via a pipe
4. `dlclose`s immediately — nothing needs to survive across the boundary
   since the next eval recompiles everything from scratch anyway
5. Only the new output delta (bytes past the previous run's length) is
   returned to the caller

`:procs t` blocks go through the same path (`setProcs`), just clearing
`history` first — same documented trade-off as before: variables that
depended on the old proc signatures are gone and must be re-established.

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
