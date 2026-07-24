import core

proc bump(s: ptr State) {.exportc, dynlib.} =
  inc s.counter
  s.total += 1.5
  s.tags.add "v1-" & $s.counter
  echo "v1: counter=", s.counter, " total=", s.total, " tags=", s.tags
