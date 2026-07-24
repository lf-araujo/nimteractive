import core

proc bump(s: ptr State) {.exportc, dynlib.} =
  inc s.counter, 10
  s.total += 100.0
  s.tags.add "v2-" & $s.counter
  echo "v2: counter=", s.counter, " total=", s.total, " tags=", s.tags, " (new behavior, +10/+100)"
