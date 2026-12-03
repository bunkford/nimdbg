## Second sample for the nimdbg tests: iterators, nested procs, templates,
## conditions, exceptions and threads.

type Color = enum red, green, blue

iterator evens(limit: int): int =
  var n = 0
  while n <= limit:
    yield n
    n += 2

template twice(body: untyped) =
  var round = 0
  while round < 2:
    body
    inc round

proc outer(base: int): int =
  var bonus = 10
  proc inner(x: int): int =
    result = x + base + bonus
  result = inner(1)

proc loop(): int =
  var color = red
  for i in 0 ..< 100:
    if i == 50: color = blue
    result += i
  if color == green: result = 0

proc risky(n: int): int =
  if n > 2:
    raise newException(ValueError, "too big: " & $n)
  result = n

proc caught(): int =
  try: result = risky(5)
  except ValueError: result = -1

proc work(id: int) {.thread.} =
  var mine = id * 100
  mine += 1
  discard mine

var workers: array[2, Thread[int]]

var sum = 0
for e in evens(6):
  sum += e
var count = 0
twice:
  inc count
let o = outer(5)
let l = loop()
let c = caught()
for i in 0 .. 1: createThread(workers[i], work, i + 1)
joinThreads(workers)
echo sum, " ", count, " ", o, " ", l, " ", c
discard risky(9)
