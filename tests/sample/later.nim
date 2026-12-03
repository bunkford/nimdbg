## Fourth sample for the nimdbg tests: async procs, closure iterators,
## closures that outlive their maker, template variables, a blocked program,
## and an exception nobody catches.
import std/[asyncdispatch, tables, os]

proc fetch(x: int): Future[int] {.async.} =
  let before = x + 1
  await sleepAsync(5)
  let doubled = x * 2
  return doubled + before - before

proc total(): Future[int] {.async.} =
  var sum = 0
  for i in 1 .. 2:
    sum += await fetch(i)
  return sum

iterator countTo(limit: int): int {.closure.} =
  var at = 1
  while at <= limit:
    yield at
    inc at

proc makeAdder(amount: int): proc(x: int): int =
  var calls = 0
  result = proc(x: int): int =
    inc calls
    result = x + amount

template repeatTwice(body: untyped) =
  var round = 0
  while round < 2:
    body
    inc round

iterator entries(t: Table[string, int]): int =
  for value in t.values:
    yield value

proc safe(n: int): int =
  try:
    if n > 0: raise newException(ValueError, "caught " & $n)
  except ValueError:
    result = -n

proc mismatch(n: int): int =
  try:
    if n > 0: raise newException(IOError, "caught further out")
  except ValueError:
    result = -1

proc outerCatch(): int =
  try: result = mismatch(3)
  except IOError: result = -2

proc fail(depth: int): int =
  let marker = depth * 11
  try:
    if depth == 0: raise newException(IOError, "nobody catches this")
  except ValueError:
    discard          # the wrong kind: does not catch an IOError
  result = fail(depth - 1) + marker

let asyncSum = waitFor total()
var seen = 0
let counter = countTo
for value in counter(3): seen += value
let add5 = makeAdder(5)
let added = add5(1)
var rounds = 0
repeatTwice:
  inc rounds
let prices = {"tea": 3}.toTable
var bill = 0
for price in entries(prices):
  bill += price
var again = 0
repeatTwice:
  inc again
let s = safe(4) + outerCatch() + 2
echo asyncSum, " ", seen, " ", added, " ", rounds, " ", bill, " ", s
sleep(1500)
echo fail(2)
