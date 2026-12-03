## A small evaluator for Nim expressions over the live values of the program:
## what Watch, hover, the debug console and breakpoint conditions run.
##
## Supported: variables and paths (a.b, a[i], t["key"], refs are followed),
## number / string / char / bool literals and nil, enum values by name,
## + - * / div mod shl shr, &, == != < <= > >=, and or xor not, in / notin,
## and a few built-ins: len high low abs min max ord contains startsWith
## endsWith isNil. The program's own module-level procs can be called too,
## through thunks the instrumenter generates for them (see dbgAddProc).

import std/[strutils, parseutils]
import nimdbg_values

type
  EvKind* = enum evInt, evFloat, evBool, evStr, evChar, evNil, evSym, evSlot, evVoid
  Ev* = object
    kind*: EvKind
    i*: BiggestInt      ## int / bool / char value, or an enum's ordinal
    f*: float
    s*: string          ## string value, or an enum value's / unknown name
    slot*: DbgSlot      ## for evSlot, and for evSym that came from a variable
    known*: bool        ## evSym: resolved from an enum variable
  Lookup* = proc(name: string, slot: var DbgSlot): bool
  CallProc* = proc(name: string, args: openArray[Ev], res: var Ev): int
    ## Calls a proc of the program: 0 = no such proc, 1 = done,
    ## 2 = it exists but not for these arguments.
  EvalError* = object of CatchableError

  TokKind = enum tkInt, tkFloat, tkStr, tkChar, tkIdent, tkOp, tkEnd
  Tok = object
    kind: TokKind
    text: string
  Parser = object
    toks: seq[Tok]
    pos: int
    lookup: Lookup
    callProc: CallProc
    skip: int           # > 0 inside the unevaluated side of and / or

proc fail(msg: string) {.noreturn.} = raise newException(EvalError, msg)

proc tokenize(e: string): seq[Tok] =
  var i = 0
  while i < e.len:
    let c = e[i]
    if c in Whitespace:
      inc i
    elif c in Digits:
      var j = i
      var isFloat = false
      while j < e.len and (e[j] in Digits or e[j] == '_' or
            (e[j] == '.' and j + 1 < e.len and e[j + 1] in Digits)):
        if e[j] == '.': isFloat = true
        inc j
      if j < e.len and e[j] in {'e', 'E'} and j + 1 < e.len and
         (e[j + 1] in Digits or e[j + 1] in {'+', '-'}):
        isFloat = true
        inc j, 2
        while j < e.len and e[j] in Digits: inc j
      result.add Tok(kind: (if isFloat: tkFloat else: tkInt), text: e[i ..< j].replace("_", ""))
      if j < e.len and e[j] == '\'':   # type suffix such as 'i32
        inc j
        while j < e.len and e[j].isAlphaNumeric: inc j
      i = j
    elif c.isAlphaAscii or c == '_':
      var j = i
      while j < e.len and (e[j].isAlphaNumeric or e[j] == '_'): inc j
      result.add Tok(kind: tkIdent, text: e[i ..< j])
      i = j
    elif c == '"':
      var j = i + 1
      var s = ""
      while j < e.len and e[j] != '"':
        if e[j] == '\\' and j + 1 < e.len:
          inc j
          case e[j]
          of 'n': s.add '\n'
          of 't': s.add '\t'
          of 'r': s.add '\r'
          of '0': s.add '\0'
          else: s.add e[j]
        else: s.add e[j]
        inc j
      if j >= e.len: fail "unterminated string"
      result.add Tok(kind: tkStr, text: s)
      i = j + 1
    elif c == '\'':
      var j = i + 1
      var ch = ' '
      if j < e.len and e[j] == '\\' and j + 1 < e.len:
        inc j
        ch = case e[j]
          of 'n': '\n'
          of 't': '\t'
          of 'r': '\r'
          of '0': '\0'
          else: e[j]
      elif j < e.len: ch = e[j]
      inc j
      if j >= e.len or e[j] != '\'': fail "unterminated character literal"
      result.add Tok(kind: tkChar, text: $ch)
      i = j + 1
    else:
      var op = $c
      if i + 1 < e.len and e[i .. i + 1] in ["==", "!=", "<=", ">="]: op = e[i .. i + 1]
      if op.len == 1 and c notin {'+', '-', '*', '/', '&', '<', '>', '.', '[', ']', '(', ')', ',', '$'}:
        fail "unexpected character '" & c & "'"
      result.add Tok(kind: tkOp, text: op)
      i += op.len
  result.add Tok(kind: tkEnd)

# ---------------------------------------------------------------- values ----

proc ofInt(i: BiggestInt): Ev = Ev(kind: evInt, i: i)
proc ofBool(b: bool): Ev = Ev(kind: evBool, i: ord(b))
proc ofStr(s: string): Ev = Ev(kind: evStr, s: s)

proc evLoad*(slot: DbgSlot): Ev =
  ## Turns a variable into a value the evaluator can compute with.
  if slot.ops == nil: fail "value not available"
  case slot.ops.kind
  of vkInt: ofInt(slot.ops.getInt(slot.p))
  of vkFloat: Ev(kind: evFloat, f: slot.ops.getFloat(slot.p))
  of vkBool: ofBool(slot.ops.getInt(slot.p) != 0)
  of vkChar: Ev(kind: evChar, i: slot.ops.getInt(slot.p))
  of vkString: ofStr(slot.ops.getStr(slot.p))
  of vkEnum: Ev(kind: evSym, i: slot.ops.getInt(slot.p), s: slot.ops.getStr(slot.p),
                slot: slot, known: true)
  of vkPointer, vkOther: Ev(kind: evSlot, slot: slot)

proc typeName(v: Ev): string =
  case v.kind
  of evInt: "int"
  of evFloat: "float"
  of evBool: "bool"
  of evStr: "string"
  of evChar: "char"
  of evNil: "nil"
  of evVoid: "void"
  of evSym: (if v.known: $v.slot.ops.typ else: "unknown name")
  of evSlot: $v.slot.ops.typ

proc evShow*(v: Ev): string =
  case v.kind
  of evInt: $v.i
  of evFloat: $v.f
  of evBool: $(v.i != 0)
  of evStr: escape(v.s)
  of evChar: "'" & escape($chr(v.i.int and 0xFF), "", "") & "'"
  of evNil: "nil"
  of evVoid: "(no value)"
  of evSym: v.s
  of evSlot: show(v.slot)

proc evType*(v: Ev): string = typeName(v)

proc isNilValue(v: Ev): bool =
  v.kind == evNil or (v.kind == evSlot and v.slot.ops.kind == vkPointer and
                      v.slot.ops.getInt(v.slot.p) == 0)

proc number(v: Ev, f: var float): bool =
  if v.kind == evInt: (f = v.i.float; true)
  elif v.kind == evFloat: (f = v.f; true)
  else: false

proc equal(a, b: Ev): bool =
  var x, y: float
  if a.kind == evInt and b.kind == evInt: return a.i == b.i
  if number(a, x) and number(b, y): return x == y
  if a.kind == evNil or b.kind == evNil: return isNilValue(a) and isNilValue(b)
  if a.kind == evSym or b.kind == evSym:
    if a.kind == evSym and b.kind == evSym: return cmpIgnoreStyle(a.s, b.s) == 0
    let (sym, other) = if a.kind == evSym: (a, b) else: (b, a)
    if other.kind == evInt and sym.known: return sym.i == other.i
    if other.kind == evStr: return sym.s == other.s
    fail "cannot compare " & typeName(a) & " with " & typeName(b)
  if a.kind != b.kind: fail "cannot compare " & typeName(a) & " with " & typeName(b)
  case a.kind
  of evBool, evChar: a.i == b.i
  of evStr: a.s == b.s
  of evSlot:
    if a.slot.ops.kind == vkPointer and b.slot.ops.kind == vkPointer:
      a.slot.ops.getInt(a.slot.p) == b.slot.ops.getInt(b.slot.p)
    else: show(a.slot) == show(b.slot)
  else: false

proc less(a, b: Ev): bool =
  var x, y: float
  if a.kind == evInt and b.kind == evInt: return a.i < b.i
  if number(a, x) and number(b, y): return x < y
  if a.kind == evStr and b.kind == evStr: return a.s < b.s
  if a.kind == evChar and b.kind == evChar: return a.i < b.i
  if a.kind == evSym and b.kind == evSym and a.known and b.known: return a.i < b.i
  fail "cannot order " & typeName(a) & " and " & typeName(b)

proc length(v: Ev): int =
  if v.kind == evStr: return v.s.len
  if v.kind == evSlot:
    if v.slot.ops.len != nil: return v.slot.ops.len(v.slot.p, v.slot.n)
    let kids = kidsOf(v.slot)
    if kids.len == 1 and kids[0].name == "[]": return length(evLoad(kids[0].slot))
    if v.slot.ops.kids != nil: return kids.len
  fail typeName(v) & " has no len"

proc field(v: Ev, name: string, found: var bool): Ev =
  ## v.name, looking through refs the way Nim does.
  found = false
  if v.kind != evSlot: return
  var slot = v.slot
  for attempt in 0 .. 8:
    let kids = kidsOf(slot)
    for k in kids:
      if cmpIgnoreStyle(k.name, name) == 0:
        found = true
        return evLoad(k.slot)
    if kids.len == 1 and kids[0].name == "[]": slot = kids[0].slot
    else: break

proc element(v, key: Ev): Ev =
  if v.kind == evStr:
    if key.kind != evInt: fail "a string is indexed by an integer"
    if key.i < 0 or key.i >= v.s.len:
      fail "index " & $key.i & " out of bounds (len " & $v.s.len & ")"
    return Ev(kind: evChar, i: ord(v.s[key.i.int]))
  if v.kind != evSlot: fail "cannot index " & typeName(v)
  var slot = v.slot
  for attempt in 0 .. 8:
    if slot.ops.index != nil and key.kind == evInt:
      let r = slot.ops.index(slot.p, slot.n, key.i.int)
      if r.ops == nil:
        fail "index " & $key.i & " out of bounds (len " & $slot.ops.len(slot.p, slot.n) & ")"
      return evLoad(r)
    let kids = kidsOf(slot)
    let want = "[" & evShow(key) & "]"
    for k in kids:
      if k.name == want: return evLoad(k.slot)
    if kids.len == 1 and kids[0].name == "[]": slot = kids[0].slot
    else: break
  fail "no element " & evShow(key) & " in " & typeName(v)

proc contains(container, item: Ev): bool =
  if container.kind == evStr:
    if item.kind == evChar: return chr(item.i.int and 0xFF) in container.s
    if item.kind == evStr: return item.s in container.s
    fail "a string can only contain characters or strings"
  if container.kind != evSlot: fail "cannot search in " & typeName(container)
  for k in kidsOf(container.slot):
    try:
      if equal(evLoad(k.slot), item): return true
    except EvalError: discard
  false

# ---------------------------------------------------------------- parser ----

proc peek(p: Parser): Tok = p.toks[p.pos]
proc next(p: var Parser): Tok =
  result = p.toks[p.pos]
  if p.pos < p.toks.high: inc p.pos
proc isOp(p: Parser, text: string): bool =
  let t = p.peek
  (t.kind == tkOp or t.kind == tkIdent) and t.text == text
proc expect(p: var Parser, text: string) =
  if not p.isOp(text): fail "expected '" & text & "'"
  discard p.next

proc expr(p: var Parser, minPrec = 1): Ev

proc call(p: var Parser, name: string, args: seq[Ev]): Ev =
  ## The built-in procs. `args[0]` is the receiver for method-call syntax.
  if p.skip > 0: return ofInt(0)
  var mismatch = false
  if p.callProc != nil:
    var res: Ev
    var code = 0
    try: code = p.callProc(name, args, res)
    except EvalError: raise
    except Exception as e:
      fail name & " raised " & $e.name & ": " & e.msg
    if code == 1: return res
    mismatch = code == 2
  proc need(n: int) =
    if args.len != n: fail name & " takes " & $n & " argument(s)"
  case name.normalize
  of "len": (need 1; ofInt(length(args[0])))
  of "high": (need 1; ofInt(length(args[0]) - 1))
  of "low": (need 1; ofInt(0))
  of "isnil": (need 1; ofBool(isNilValue(args[0])))
  of "abs":
    need 1
    if args[0].kind == evInt: ofInt(abs(args[0].i))
    elif args[0].kind == evFloat: Ev(kind: evFloat, f: abs(args[0].f))
    else: fail "abs needs a number"
  of "min", "max":
    need 2
    let pickFirst = if name.normalize == "min": less(args[0], args[1]) else: less(args[1], args[0])
    if pickFirst: args[0] else: args[1]
  of "ord":
    need 1
    if args[0].kind in {evInt, evBool, evChar} or (args[0].kind == evSym and args[0].known):
      ofInt(args[0].i)
    else: fail "ord needs an ordinal value"
  of "contains": (need 2; ofBool(contains(args[0], args[1])))
  of "startswith", "endswith":
    need 2
    if args[0].kind != evStr or args[1].kind != evStr: fail name & " needs two strings"
    if name.normalize == "startswith": ofBool(args[0].s.startsWith(args[1].s))
    else: ofBool(args[0].s.endsWith(args[1].s))
  else:
    if mismatch:
      fail "no '" & name & "' takes these " & $args.len & " argument(s) (values are passed " &
           "as they are: an int for an int, a variable of exactly the parameter's type…)"
    fail "'" & name & "' is not a proc of the program that can be called from here " &
         "(module-level, not generic) nor one of len, high, low, abs, min, max, ord, " &
         "contains, startsWith, endsWith, isNil"

proc arguments(p: var Parser): seq[Ev] =
  p.expect "("
  while not p.isOp(")"):
    result.add p.expr()
    if p.isOp(","): discard p.next
    elif not p.isOp(")"): fail "expected ',' or ')'"
  p.expect ")"

proc primary(p: var Parser): Ev =
  let t = p.next
  case t.kind
  of tkInt:
    var v: BiggestInt
    if parseBiggestInt(t.text, v) == 0: fail "bad number " & t.text
    result = ofInt(v)
  of tkFloat:
    var v: float
    if parseFloat(t.text, v) == 0: fail "bad number " & t.text
    result = Ev(kind: evFloat, f: v)
  of tkStr: result = ofStr(t.text)
  of tkChar: result = Ev(kind: evChar, i: ord(t.text[0]))
  of tkIdent:
    case t.text
    of "true": result = ofBool(true)
    of "false": result = ofBool(false)
    of "nil": result = Ev(kind: evNil)
    else:
      if p.isOp("("):
        let args = p.arguments()
        return p.call(t.text, args)
      var slot: DbgSlot
      if p.skip == 0 and p.lookup(t.text, slot): result = evLoad(slot)
      else: result = Ev(kind: evSym, s: t.text)   # maybe an enum value's name
  of tkOp:
    if t.text == "(":
      result = p.expr()
      p.expect ")"
    else: fail "unexpected '" & t.text & "'"
  of tkEnd: fail "the expression ends too early"

proc postfix(p: var Parser): Ev =
  result = p.primary()
  while true:
    if p.isOp("."):
      discard p.next
      let name = p.next
      if name.kind != tkIdent: fail "expected a name after '.'"
      if result.kind == evSym and not result.known and p.skip == 0:
        fail "unknown variable '" & result.s & "'"
      var found = false
      let f = if p.skip > 0: ofInt(0) else: field(result, name.text, found)
      if p.skip > 0:
        if p.isOp("("): discard p.arguments()
      elif found: result = f
      else:
        var args = @[result]
        if p.isOp("("): args.add p.arguments()
        result = p.call(name.text, args)
    elif p.isOp("["):
      discard p.next
      let key = p.expr()
      p.expect "]"
      if result.kind == evSym and not result.known and p.skip == 0:
        fail "unknown variable '" & result.s & "'"
      if p.skip == 0: result = element(result, key)
    else: break

proc unary(p: var Parser): Ev =
  if p.isOp("not"):
    discard p.next
    let v = p.unary()
    if p.skip > 0: return v
    if v.kind != evBool: fail "'not' needs a bool"
    return ofBool(v.i == 0)
  if p.isOp("-") or p.isOp("+"):
    let op = p.next.text
    let v = p.unary()
    if p.skip > 0: return v
    if v.kind == evInt: return ofInt(if op == "-": -v.i else: v.i)
    if v.kind == evFloat: return Ev(kind: evFloat, f: (if op == "-": -v.f else: v.f))
    fail "'" & op & "' needs a number"
  if p.isOp("$"):
    discard p.next
    let v = p.unary()
    return if v.kind == evStr: v else: ofStr(evShow(v))
  p.postfix()

proc precedence(op: string): int =
  case op
  of "or", "xor": 1
  of "and": 2
  of "==", "!=", "<", "<=", ">", ">=", "in", "notin": 3
  of "&": 4
  of "+", "-": 5
  of "*", "/", "div", "mod", "shl", "shr": 6
  else: 0

proc arithmetic(op: string, a, b: Ev): Ev =
  var x, y: float
  if a.kind == evInt and b.kind == evInt and op != "/":
    case op
    of "+": return ofInt(a.i + b.i)
    of "-": return ofInt(a.i - b.i)
    of "*": return ofInt(a.i * b.i)
    of "div", "mod":
      if b.i == 0: fail "division by zero"
      return ofInt(if op == "div": a.i div b.i else: a.i mod b.i)
    of "shl": return ofInt(a.i shl b.i)
    of "shr": return ofInt(a.i shr b.i)
    else: discard
  if number(a, x) and number(b, y) and op in ["+", "-", "*", "/"]:
    case op
    of "+": return Ev(kind: evFloat, f: x + y)
    of "-": return Ev(kind: evFloat, f: x - y)
    of "*": return Ev(kind: evFloat, f: x * y)
    else: return Ev(kind: evFloat, f: x / y)
  for v in [a, b]:
    if v.kind == evSym and not v.known: fail "unknown variable '" & v.s & "'"
  fail "'" & op & "' cannot be applied to " & typeName(a) & " and " & typeName(b)

proc expr(p: var Parser, minPrec = 1): Ev =
  result = p.unary()
  while true:
    let t = p.peek
    if t.kind notin {tkOp, tkIdent}: break
    let op = t.text
    let prec = precedence(op)
    if prec == 0 or prec < minPrec: break
    discard p.next
    if op == "and" or op == "or":
      # Short-circuit: the right side is parsed but not evaluated when the
      # left side already decides the result (so `x != nil and x.v > 0` works).
      if p.skip == 0 and result.kind != evBool: fail "'" & op & "' needs bools"
      let decided = p.skip == 0 and ((op == "and" and result.i == 0) or (op == "or" and result.i != 0))
      if decided: inc p.skip
      let right = p.expr(prec + 1)
      if decided: dec p.skip
      elif p.skip == 0:
        if right.kind != evBool: fail "'" & op & "' needs bools"
        result = right
      continue
    let right = p.expr(prec + 1)
    if p.skip > 0: continue
    case op
    of "xor":
      if result.kind != evBool or right.kind != evBool: fail "'xor' needs bools"
      result = ofBool(result.i != right.i)
    of "==": result = ofBool(equal(result, right))
    of "!=": result = ofBool(not equal(result, right))
    of "<": result = ofBool(less(result, right))
    of ">": result = ofBool(less(right, result))
    of "<=": result = ofBool(not less(right, result))
    of ">=": result = ofBool(not less(result, right))
    of "in": result = ofBool(contains(right, result))
    of "notin": result = ofBool(not contains(right, result))
    of "&":
      proc text(v: Ev): string =
        if v.kind == evStr: v.s
        elif v.kind == evChar: $chr(v.i.int and 0xFF)
        else: fail "'&' needs strings"
      result = ofStr(text(result) & text(right))
    else: result = arithmetic(op, result, right)

proc evaluate*(expression: string, lookup: Lookup, callProc: CallProc = nil): Ev =
  ## Evaluates `expression`; raises EvalError with a readable message.
  var p = Parser(toks: tokenize(expression), lookup: lookup, callProc: callProc)
  result = p.expr()
  if p.peek.kind != tkEnd: fail "unexpected '" & p.peek.text & "'"
  if result.kind == evSym and not result.known:
    fail "unknown variable '" & result.s & "'"

proc evaluateBool*(expression: string, lookup: Lookup, callProc: CallProc = nil): bool =
  let v = evaluate(expression, lookup, callProc)
  if v.kind != evBool: fail "the condition is " & typeName(v) & ", not a bool"
  v.i != 0
