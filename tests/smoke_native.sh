#!/usr/bin/env bash
# Phase 1 smoke test: drive the server's native backend end-to-end.
# Precompiles with std/strutils (lightweight), then evals a block that calls
# into it. Proves: host compiles, spawns, accepts plugin .so, runs it, returns
# captured stdout.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$HERE/../nimteractive-dev"
[ -x "$BIN" ] || { echo "build $BIN first"; exit 1; }

# Clean slate so we observe a cold host compile.
rm -rf ~/.cache/nimteractive

# Three messages, each one line of JSON.
{
  printf '%s\n' '{"op":"precompile","id":"1","backend":"native","imports":["strutils"]}'
  printf '%s\n' '{"op":"eval","id":"2","backend":"native","code":"echo \"hello from native \" & \"REPL\".toLowerAscii"}'
  printf '%s\n' '{"op":"exit","id":"3"}'
} | "$BIN" | tr -d '\r'
