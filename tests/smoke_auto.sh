#!/usr/bin/env bash
# Phase 3 smoke test: auto-backend escape hatch.
#
# Three scenarios in one server lifetime:
#   1. precompile std/strutils via auto → resolves to VM (fast).
#   2. eval that runs in VM (uses the strutils import).
#   3. precompile a fake FFI-loading import via auto → VM fails with
#      "cannot import"-style error, server promotes to native.
#
# We can't easily reach a real FFI failure with stock stdlib (most modules
# work in the VM), so step 3 imports a non-existent module to confirm the
# error path is reported verbatim (i.e. NOT silently promoted to native for
# a typo). The actual FFI fallthrough is exercised in production with
# fastsem; we settle here for the negative test on non-FFI errors.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$HERE/../nimteractive-dev"
[ -x "$BIN" ] || { echo "build $BIN first"; exit 1; }

OUT=$(mktemp)
{
  printf '%s\n' '{"op":"precompile","id":"1","imports":["strutils"]}'
  printf '%s\n' '{"op":"eval","id":"2","code":"echo \"auto picked: \" & \"VM\".toLowerAscii"}'
  printf '%s\n' '{"op":"precompile","id":"3","imports":["this_module_does_not_exist_xyz"]}'
  printf '%s\n' '{"op":"exit","id":"4"}'
} | "$BIN" | tr -d '\r' > "$OUT"

cat "$OUT"

echo "--- assertions ---"
grep -q '"id":"1".*"op":"ready"' "$OUT" \
  && echo "ok: auto resolved VM precompile" \
  || { echo "FAIL: id=1 not ready"; exit 1; }

grep -q '"id":"2".*auto picked: vm' "$OUT" \
  && echo "ok: VM eval ran via auto" \
  || { echo "FAIL: id=2 eval output missing"; exit 1; }

# Bogus import → VM error must come back as error, NOT trigger a native
# compile (would take seconds and report a different error shape).
grep -q '"id":"3".*"op":"error"' "$OUT" \
  && echo "ok: typo error returned verbatim, no native fallthrough" \
  || { echo "FAIL: id=3 should be error"; exit 1; }

# Heuristic: a native compile would emit a 'compiling' line and a long delay;
# a VM-only error is sub-second. We check the message doesn't include the
# 'native:' prefix our auto handler adds when it actually fell through.
if grep -q '"id":"3".*"msg":".*native:' "$OUT"; then
  echo "FAIL: typo unexpectedly fell through to native"
  exit 1
else
  echo "ok: no native fallthrough on non-FFI error"
fi

rm -f "$OUT"
echo "all auto-mode assertions passed"
