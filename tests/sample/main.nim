## Sample program for the nimdbg tests: several modules, nested calls,
## and the kinds of values the variables view has to cope with.
import std/[strutils, tables]
import shapes

const greeting = "hello"

proc describe(s: Shape): string =
  let a = area(s, 2.0)
  result = s.name & " " & formatFloat(a, ffDecimal, 1)

proc total(values: openArray[int]): int =
  for v in values:
    result += v

var all: seq[Shape]
for (name, sides) in [("triangle", 3), ("square", 4)]:
  let shape = makeShape(name, sides)
  all.add shape

let sides = countSides(all)
let list = chain(3)
let sum = total([1, 2, 3])
echo greeting, " ", describe(all[1]), " ", sides["triangle"], " ", sum, " ", list.next.value
