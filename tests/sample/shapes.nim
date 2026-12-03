## Helper module for the nimdbg tests: imported by main.nim.
import std/tables

type
  Shape* = object
    name*: string
    sides*: int
    tags*: seq[string]
  Node* = ref object
    value*: int
    next*: Node

var created* = 0

proc makeShape*(name: string, sides: int): Shape =
  inc created
  result = Shape(name: name, sides: sides)
  result.tags.add "made"

proc area*(s: Shape, size: float): float =
  let factor = s.sides.float / 4
  result = size * size * factor

proc countSides*(shapes: openArray[Shape]): Table[string, int] =
  for s in shapes:
    result[s.name] = s.sides

proc chain*(n: int): Node =
  for i in countdown(n, 1):
    result = Node(value: i, next: result)
