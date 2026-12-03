## Third sample for the nimdbg tests: a busy loop to interrupt.
import std/[times, os]

var n = 0
let start = epochTime()
while epochTime() - start < 20:
  inc n
  if n mod 1000 == 0: sleep(1)
