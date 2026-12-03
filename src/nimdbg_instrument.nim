## Compile-time half of nimdbg: `debugFile` reads a Nim source file, parses
## it, and weaves the debugger into it.
##
##   * Before every statement:   if dbgHot(file, line, site): dbgCheck()
##   * Around every proc body:   dbgEnter(...) / dbgLeave()   (the call stack)
##   * After every declaration:  dbgLocal(slot, x)            (where x lives)
##   * Around every `yield` of an inline iterator: dbgYieldBegin / dbgYieldEnd,
##     so the iterator's frame steps aside while the loop body runs.
##   * Async procs and closure iterators keep their slots in their own
##     state, and step off the stack around every `await` / `yield`.
##   * Templates made of statements get hooks and a small slot table of
##     their own, declared wherever the template is expanded.
##   * Around every try with except branches: dbgTryIn / dbgTrySet, so that an
##     exception nobody will catch is noticed where it is raised.
##   * Imports of other project modules are redirected to instrumented copies,
##     so the whole program can be debugged, not just its main file.
##
## The module's source is never changed on disk: a generated wrapper module in
## nimdbg's cache folder calls `debugFile` on the original path.

import std/[macros, os, strutils]
import nimdbg_runtime, nimdbg_eval

const
  nimdbgCache {.strdefine.} = ""            # folder for the wrapper modules
  nimdbgAlso {.strdefine.} = ""             # extra source folders to debug, PathSep-separated
  ownDir = currentSourcePath().parentDir    # never instrument nimdbg itself

type
  Scope = seq[tuple[name: string, vid: int]]
  Ctx = object
    ## Everything collected about one module.
    path, dir: string
    lines: seq[int]              # lines with a statement to stop on
    localNames: seq[string]      # per local variable id
    localSlots: seq[int]         # its slot in its routine's frame
    localRoutines: seq[int]      # the routine that owns it
    lists: seq[seq[int]]         # distinct "locals in scope" lists
    siteList: seq[int]           # per hook: index into `lists`
    routines: seq[string]
    globalNames: seq[string]
  RCtx = object
    ## The routine (or module top level) being instrumented.
    nslots: int
    routineId: int
    inRoutine: bool      # a real routine: may also run at compile time
    ext: bool            # async proc / closure iterator: slots in its own state
    inlineIter: bool     # `yield` hands control to the caller's loop body
    inTemplate: bool
    envSym, slotsSym: NimNode   # where an `ext` routine or template keeps its slots
    moduleLevel: bool

const
  routineDefs = {nnkProcDef, nnkFuncDef, nnkMethodDef, nnkConverterDef,
                 nnkIteratorDef, nnkLambda, nnkDo}
  importKinds = {nnkImportStmt, nnkFromStmt, nnkImportExceptStmt, nnkIncludeStmt}
  # Left untouched: nothing in them runs as ordinary code at run time.
  opaque = {nnkMacroDef, nnkTypeSection, nnkStaticStmt,
            nnkExportStmt, nnkExportExceptStmt, nnkPragma, nnkMixinStmt,
            nnkBindStmt, nnkUsingStmt, nnkCommentStmt}
  # Statements the debugger never stops on (declarations, not actions).
  noStop = opaque + routineDefs + importKinds +
           {nnkEmpty, nnkConstSection, nnkTemplateDef}

let fileId {.compileTime.} = ident"nimdbgFile"

# ---------------------------------------------------------------- imports ----

proc fnv(s: string): string =
  ## A small stable hash, so each source file gets its own wrapper folder.
  var h = 2166136261'u32
  for c in s: h = (h xor uint32(ord(c))) * 16777619'u32
  toHex(h.int64, 8).toLowerAscii

proc wrapperFor(source: string): string =
  ## Creates (if needed) the instrumented stand-in for `source` and returns
  ## its path without extension. It keeps the module's name, in its own folder.
  let dir = nimdbgCache / fnv(source)
  let name = source.splitFile.name
  let file = dir / (name & ".nim")
  let content = "import nimdbg_instrument\ndebugFile(" & escape(source) & ", false)\n"
  if not fileExists(file) or staticRead(file) != content:
    # createDir is not available at compile time, so a shell command does it.
    when defined(windows):
      # cmd.exe's own mkdir (there may be no mkdir.exe); it makes parent
      # folders too, and complains if the folder already exists.
      discard staticExec("cmd /c if not exist " & quoteShell(dir) & " mkdir " & quoteShell(dir))
    else:
      discard staticExec("mkdir -p " & quoteShell(dir))
    writeFile(file, content)
  dir / name

proc modulePaths(n: NimNode): seq[string] =
  ## The path(s) an import item names: a, a/b, ../a, "a/b.nim", a/[b, c].
  case n.kind
  of nnkIdent, nnkSym: result = @[$n]
  of nnkStrLit .. nnkTripleStrLit: result = @[n.strVal]
  of nnkPrefix:
    for p in modulePaths(n[1]): result.add $n[0] & p
  of nnkInfix:
    if $n[0] == "/":
      for a in modulePaths(n[1]):
        for b in modulePaths(n[2]): result.add a & "/" & b
  of nnkBracket:
    for item in n:
      for p in modulePaths(item): result.add p
  else: discard

proc resolve(ctx: Ctx, path: string): string =
  ## The project file an import refers to, or "" (stdlib, packages, …).
  if nimdbgCache.len == 0: return ""
  if path.startsWith("std/") or path.startsWith("pkg/") or path.startsWith("system/"):
    return ""
  var candidate = if path.isAbsolute: path else: ctx.dir / path
  if not candidate.endsWith(".nim"): candidate.add ".nim"
  candidate = candidate.normalizedPath
  if fileExists(candidate) and candidate.parentDir != ownDir: return candidate
  # Not next to the importing file: maybe in a folder the user asked to have
  # debugged as well (a package, a vendored library).
  if not path.isAbsolute:
    for dir in nimdbgAlso.split(PathSep):
      if dir.len == 0: continue
      var other = dir / path
      if not other.endsWith(".nim"): other.add ".nim"
      other = other.normalizedPath
      if fileExists(other): return other
  ""

proc redirect(ctx: Ctx, item: NimNode): seq[NimNode] =
  ## One import item -> the same import, with project modules replaced by
  ## their instrumented stand-ins.
  var target = item
  var alias: NimNode = nil
  if item.kind == nnkInfix and $item[0] == "as":
    target = item[1]
    alias = item[2]
  let paths = modulePaths(target)
  if paths.len == 0: return @[item]
  var anyProject = false
  for p in paths:
    if ctx.resolve(p).len > 0: anyProject = true
  if not anyProject: return @[item]
  for p in paths:
    let source = ctx.resolve(p)
    var node =
      if source.len > 0: newLit(wrapperFor(source))
      else: parseExpr(p)   # one of a mixed group, e.g. std module in [a, b]
    if alias != nil: node = infix(node, "as", alias)
    result.add node

proc rewriteImport(ctx: Ctx, n: NimNode): NimNode =
  result = n.copyNimNode
  case n.kind
  of nnkImportStmt:
    for item in n:
      for r in ctx.redirect(item): result.add r
  of nnkFromStmt, nnkImportExceptStmt:
    let r = ctx.redirect(n[0])
    result.add(if r.len == 1: r[0] else: n[0])
    for i in 1 ..< n.len: result.add n[i]
  of nnkIncludeStmt:
    # The wrapper lives elsewhere, so relative includes must become absolute.
    for item in n:
      let paths = modulePaths(item)
      var done = false
      if paths.len == 1:
        var candidate = if paths[0].isAbsolute: paths[0] else: ctx.dir / paths[0]
        if not candidate.endsWith(".nim"): candidate.add ".nim"
        if fileExists(candidate):
          result.add newLit(candidate.normalizedPath)
          done = true
      if not done: result.add item
  else: result = n

# ------------------------------------------------------------- variables ----

proc guardVm(code: NimNode): NimNode =
  ## Procs can also run at compile time, where the debugger must do nothing.
  quote do:
    when nimvm: discard
    else: `code`

proc names(n: NimNode, into: var seq[string]) =
  case n.kind
  of nnkIdent:
    if $n != "_": into.add $n
  of nnkPostfix: names(n[1], into)        # exported: x*
  of nnkPragmaExpr: names(n[0], into)     # x {.threadvar.}
  of nnkVarTuple:
    for i in 0 ..< n.len - 1: names(n[i], into)
  else: discard

proc register(ctx: var Ctx, rc: var RCtx, sc: var seq[Scope], name: string,
              isConst: bool, iterParam = false): NimNode =
  ## Books a variable and returns the statement that reports where it lives.
  if rc.inTemplate and isConst: return newEmptyNode()
  let id = ident(name)
  var call: NimNode
  if rc.moduleLevel and sc.len == 1:
    # A true global: lives as long as the program.
    let idx = newLit(ctx.globalNames.len)
    ctx.globalNames.add name
    let setter = if isConst: bindSym"dbgConstGlobal" else: bindSym"dbgGlobal"
    call = newCall(setter, fileId, idx, id)
  else:
    let slot = newLit(rc.nslots)
    sc[^1].add((name: name, vid: ctx.localNames.len))
    ctx.localNames.add name
    ctx.localSlots.add rc.nslots
    ctx.localRoutines.add rc.routineId
    inc rc.nslots
    let setter =
      if isConst: bindSym"dbgConstLocal"
      elif iterParam: bindSym"dbgIterParam"
      else: bindSym"dbgLocal"
    call =
      if rc.inTemplate: newCall(bindSym"dbgTplLocal", rc.slotsSym, slot, id)
      else: newCall(setter, slot, id)
  # `compiles` keeps anything we cannot track from breaking the build.
  result = quote do:
    when compiles(`call`):
      {.cast(noSideEffect).}:
        `call`
  if rc.inRoutine: result = guardVm(result)

proc declare(ctx: var Ctx, rc: var RCtx, sc: var seq[Scope], stmt: NimNode): seq[NimNode] =
  ## Registers the variables a `var` / `let` / `const` statement introduces.
  if stmt.kind notin {nnkVarSection, nnkLetSection, nnkConstSection}: return
  for def in stmt:
    var found: seq[string]
    if def.kind in {nnkIdentDefs, nnkConstDef}:
      for i in 0 ..< def.len - 2: names(def[i], found)
    elif def.kind == nnkVarTuple:
      names(def, found)
    for name in found:
      let r = ctx.register(rc, sc, name, stmt.kind == nnkConstSection)
      if r.kind != nnkEmpty: result.add r

proc hook(ctx: var Ctx, rc: RCtx, sc: seq[Scope], line: int): NimNode =
  ctx.lines.add line
  let
    check = bindSym"dbgCheck"
    lineLit = newLit(line)
  # Which locals are in scope here? Inner names hide outer ones.
  var visible: seq[int]
  var seen: seq[string]
  for si in countdown(sc.high, 0):
    for ni in countdown(sc[si].high, 0):
      if sc[si][ni].name notin seen:
        seen.add sc[si][ni].name
        visible.insert(sc[si][ni].vid, 0)
  var listIdx = ctx.lists.find(visible)
  if listIdx < 0:
    ctx.lists.add visible
    listIdx = ctx.lists.high
  let site = newLit(ctx.siteList.len)
  ctx.siteList.add listIdx
  if rc.inTemplate:
    let hot = bindSym"dbgHotTpl"
    let slots = rc.slotsSym
    result = quote do:
      {.cast(noSideEffect).}:
        if `hot`(`fileId`, `lineLit`, `site`, `slots`): `check`()
  else:
    let hot = bindSym"dbgHot"
    result = quote do:
      {.cast(noSideEffect).}:
        if `hot`(`fileId`, `lineLit`, `site`): `check`()
  if rc.inRoutine: result = guardVm(result)

# ---------------------------------------------------------------- helpers ----

proc guard(rc: RCtx, code: NimNode): NimNode =
  if rc.inRoutine: guardVm(code) else: code

proc norm(name: string): string =
  ## Nim's identifier equality: first character as is, the rest loosely.
  if name.len > 0: result = name[0 .. 0] & name[1 .. ^1].replace("_", "").toLowerAscii

proc guardTries(rc: RCtx, saved, code: NimNode, catches: seq[NimNode] = @[]): NimNode =
  ## `code` catches exceptions: tell the run-time while it is running, and
  ## which ones (`catches` empty: all of them).
  let
    tryIn = bindSym"dbgTryIn"
    restore = rc.guard(newCall(bindSym"dbgTrySet", saved))
    anything = newAssignment(saved, newCall(tryIn, newNilLit()))
  var note = anything
  if catches.len > 0:
    let e = ident"nimdbgRaised"
    var test: NimNode
    for t in catches:
      let one = infix(e, "of", t)
      test = if test.isNil: one else: infix(test, "or", one)
    let matcher = newProc(newEmptyNode(),
      [ident"bool", newIdentDefs(e, newTree(nnkRefTy, ident"Exception"))],
      newStmtList(test), nnkLambda,
      newTree(nnkPragma, ident"nimcall", ident"gcsafe",
              newTree(nnkExprColonExpr, ident"raises", newTree(nnkBracket))))
    let precise = newAssignment(saved, newCall(tryIn, matcher))
    let probe = matcher.copyNimTree
    note = quote do:
      when compiles(`probe`): `precise`
      else: `anything`
  result = newNimNode(nnkStmtListExpr)
  result.add newTree(nnkVarSection, newTree(nnkIdentDefs, saved, ident"int32", newEmptyNode()))
  result.add rc.guard(note)
  result.add newTree(nnkTryStmt, code, newTree(nnkFinally, newStmtList(restore)))

proc thunkFor(n: NimNode): NimNode =
  ## For a module-level proc: the statement that lets expressions call it.
  ## The thunk turns debugger values into arguments; `when compiles` drops it
  ## for procs it cannot serve (generic, `var` parameters, …).
  var name = n[0]
  if name.kind == nnkPostfix: name = name[1]
  if name.kind != nnkIdent or n[2].kind != nnkEmpty or n[6].kind == nnkEmpty: return nil
  let params = n[3]
  var types: seq[NimNode]
  for i in 1 ..< params.len:
    let def = params[i]
    if def.kind != nnkIdentDefs: return nil
    var ty = def[^2]
    if ty.kind == nnkEmpty:
      if def[^1].kind == nnkEmpty: return nil
      ty = newCall(ident"typeof", def[^1].copyNimTree)
    elif ty.kind in {nnkVarTy, nnkCommand}: return nil
    elif ty.kind == nnkBracketExpr and ty[0].kind == nnkIdent and
         norm($ty[0]) in ["openarray", "varargs"]:
      ty = newTree(nnkBracketExpr, ident"seq", ty[1].copyNimTree)   # a seq fits
    else: ty = ty.copyNimTree
    for j in 0 ..< def.len - 2: types.add ty.copyNimTree
  let
    args = ident"nimdbgArgs"
    res = ident"nimdbgRes"
    ev = bindSym"Ev"
  var body = newStmtList()
  var call = newCall(name)
  var missing: NimNode
  for i, ty in types:
    let tmp = ident("nimdbgT" & $i)
    let p = ident("nimdbgP" & $i)
    body.add newTree(nnkVarSection, newTree(nnkIdentDefs, tmp, ty, newEmptyNode()))
    body.add newLetStmt(p, newCall(bindSym"dbgArg",
      newTree(nnkBracketExpr, args, newLit(i)), tmp))
    let isNil = infix(p, "==", newNilLit())
    missing = if missing.isNil: isNil else: infix(missing, "or", isNil)
    call.add newTree(nnkDerefExpr, p)
  if not missing.isNil:
    body.add newIfStmt((missing, newStmtList(newTree(nnkReturnStmt, ident"false"))))
  body.add newCall(bindSym"dbgRet", res, call)
  body.add newAssignment(ident"result", ident"true")
  let thunk = newProc(newEmptyNode(),
    [ident"bool", newIdentDefs(args, newTree(nnkBracketExpr, ident"openArray", ev)),
     newIdentDefs(res, newTree(nnkVarTy, ev))],
    body, nnkLambda, newTree(nnkPragma, ident"nimcall"))
  let
    probe = thunk.copyNimTree
    add = bindSym"dbgAddProc"
    nameLit = newLit($name)
    arity = newLit(types.len)
  result = quote do:
    when compiles(`probe`): `add`(`nameLit`, `arity`, `thunk`)

proc declared(n: NimNode, into: var seq[string]) =
  ## Every name a piece of code declares, anywhere inside it.
  var found: seq[string]
  case n.kind
  of nnkVarSection, nnkLetSection, nnkConstSection:
    for def in n:
      if def.kind in {nnkIdentDefs, nnkConstDef}:
        for i in 0 ..< def.len - 2: names(def[i], found)
      elif def.kind == nnkVarTuple: names(def, found)
  of nnkForStmt:
    for i in 0 ..< n.len - 2: names(n[i], found)
  of nnkFormalParams:
    for i in 1 ..< n.len:
      if n[i].kind == nnkIdentDefs:
        for j in 0 ..< n[i].len - 2: names(n[i][j], found)
  of nnkExceptBranch:
    if n.len > 1 and n[0].kind == nnkInfix and n[0].len == 3: names(n[0][2], found)
  else: discard
  for name in found: into.add norm(name)
  for child in n: declared(child, into)

proc used(n: NimNode, into: var seq[string]) =
  ## Every name a piece of code reads or writes as a value (not field names,
  ## named arguments, types or the names of procs being called).
  case n.kind
  of nnkIdent: into.add norm($n)
  of nnkDotExpr: used(n[0], into)
  of nnkExprEqExpr, nnkExprColonExpr: used(n[1], into)
  of nnkCall, nnkCommand, nnkCallStrLit, nnkObjConstr:
    if n[0].kind != nnkIdent: used(n[0], into)
    for i in 1 ..< n.len: used(n[i], into)
  of nnkIdentDefs, nnkConstDef: used(n[^1], into)
  of nnkFormalParams, nnkTypeSection, nnkPragma, nnkGenericParams, nnkTemplateDef,
     nnkMacroDef, nnkCast, nnkConv: discard
  else:
    for child in n: used(child, into)

# ------------------------------------------------------------ statements ----

proc instr(ctx: var Ctx, rc: var RCtx, sc: var seq[Scope], n: NimNode): NimNode

proc instrList(ctx: var Ctx, rc: var RCtx, sc: var seq[Scope], n: NimNode,
               newScope: bool, first: seq[NimNode] = @[]): NimNode =
  ## Instruments a list of statements: a hook goes in front of each one.
  if newScope: sc.add @[]
  result = newNimNode(nnkStmtList, n)
  for f in first: result.add f
  for stmt in n:
    if stmt.kind notin noStop:
      let line = stmt.lineInfoObj.line
      if line > 0: result.add ctx.hook(rc, sc, line)
    var done = ctx.instr(rc, sc, stmt)
    if stmt.kind in {nnkCall, nnkCommand} and stmt[0].kind == nnkIdent and
       not rc.inTemplate and norm($stmt[0]) in ["doassertraises", "expect"]:
      done = rc.guardTries(genSym(nskVar, "nimdbgTries"), done)   # they catch
    result.add done
    if rc.moduleLevel and sc.len == 1 and stmt.kind in {nnkProcDef, nnkFuncDef}:
      let thunk = thunkFor(stmt)
      if not thunk.isNil: result.add thunk
    for r in ctx.declare(rc, sc, stmt): result.add r   # visible from here on
  if newScope: discard sc.pop()

proc routineName(n: NimNode): string =
  var name = n[0]
  if name.kind == nnkPostfix: name = name[1]
  case name.kind
  of nnkIdent, nnkSym: $name
  of nnkAccQuoted: (if name.len > 0: $name[0] else: "?")
  else: "<anonymous proc>"

proc hasPragma(n: NimNode, names: openArray[string]): bool =
  let pragmas = n[4]
  if pragmas.kind != nnkPragma: return false
  for p in pragmas:
    var name = p
    if name.kind in {nnkExprColonExpr, nnkCall}: name = name[0]
    if name.kind == nnkDotExpr: name = name[1]
    if name.kind in {nnkIdent, nnkSym}:
      for wanted in names:
        if cmpIgnoreStyle($name, wanted) == 0: return true

proc instrRoutine(ctx: var Ctx, outer: RCtx, outerScopes: seq[Scope], n: NimNode): NimNode =
  let body = n[6]
  if body.kind == nnkEmpty: return n   # forward declaration
  if outer.inTemplate: return n        # part of what the template generates
  let routineId = ctx.routines.len
  ctx.routines.add routineName(n)
  # Closure iterators and async procs are resumed from arbitrary places: they
  # keep their slots in their own state and re-enter the stack when resumed.
  let closureIter = n.kind == nnkIteratorDef and
    (n[0].kind == nnkEmpty or n.hasPragma(["closure"]))
  let ext = closureIter or n.hasPragma(["async", "multisync"])
  var rc = RCtx(inRoutine: true, routineId: routineId, ext: ext,
                inlineIter: n.kind == nnkIteratorDef and not closureIter)
  if ext:
    rc.envSym = genSym(nskVar, "nimdbgEnv")
    rc.slotsSym = genSym(nskVar, "nimdbgSlots")
  # A nested proc sees the locals of the procs around it.
  var sc = outerScopes
  sc.add newSeq[tuple[name: string, vid: int]]()
  var first: seq[NimNode]
  let params = n[3]
  if params.kind == nnkFormalParams:
    var found: seq[string]
    for i in 1 ..< params.len:
      if params[i].kind == nnkIdentDefs:
        for j in 0 ..< params[i].len - 2: names(params[i][j], found)
    if params[0].kind != nnkEmpty and n.kind != nnkIteratorDef: found.add "result"
    for name in found:
      let r = ctx.register(rc, sc, name, false, iterParam = rc.inlineIter)
      if r.kind != nnkEmpty: first.add r
  # The outer variables a nested proc really uses are captured in its closure:
  # they are registered as its own too, so they can be shown when the proc is
  # called after the outer one has returned.
  if n.kind != nnkIteratorDef and outerScopes.len > 0:
    var mine, uses, taken: seq[string]
    declared(params, mine)
    declared(body, mine)
    used(body, uses)
    for si in countdown(outerScopes.high, 0):
      for ni in countdown(outerScopes[si].high, 0):
        let name = outerScopes[si][ni].name
        let key = norm(name)
        if key in uses and key notin mine and key notin taken and key != "result":
          taken.add key
          let r = ctx.register(rc, sc, name, false)
          if r.kind != nnkEmpty: first.add r
  let list = if body.kind == nnkStmtList: body else: newStmtList(body)
  var newBody = ctx.instrList(rc, sc, list, newScope = true, first = first)
  let leave = guardVm(newCall(bindSym"dbgLeave"))
  if ext:
    let
      env = rc.envSym
      slots = rc.slotsSym
      count = newLit(max(rc.nslots, 1))
      envType = bindSym"DbgEnv"
      slotType = bindSym"DbgSlot"
      enterCall = newCall(bindSym"dbgEnterExt", fileId, newLit(routineId),
                          newCall(ident"addr", slots), newCall(ident"addr", env))
      enter = guardVm(quote do:
        {.cast(noSideEffect).}:
          `enterCall`)
    newBody = quote do:
      var `env`: `envType`
      var `slots`: array[`count`, `slotType`]
      `enter`
      try: `newBody`
      finally: `leave`
  else:
    let
      enterCall = newCall(bindSym"dbgEnter", fileId, newLit(routineId), newLit(rc.nslots))
      enter = guardVm(quote do:
        {.cast(noSideEffect).}:
          `enterCall`)
    newBody = quote do:
      `enter`
      try: `newBody`
      finally: `leave`
  result = n.copyNimNode
  for i in 0 ..< n.len:
    result.add(if i == 6: newBody else: n[i])

proc instrTemplate(ctx: var Ctx, outer: RCtx, n: NimNode): NimNode =
  ## Templates that are made of statements get hooks, so they can be stepped
  ## through, and a slot table for the variables they declare. Expression
  ## templates and {.dirty.} ones are left alone.
  let body = n[6]
  if outer.inTemplate or body.kind != nnkStmtList or n.hasPragma(["dirty"]): return n
  let params = n[3]
  if params.kind == nnkFormalParams and params[0].kind != nnkEmpty:
    if params[0].kind != nnkIdent or $params[0] notin ["void", "untyped"]: return n
    if $params[0] == "untyped" and body.len == 1: return n   # an expression
  let routineId = ctx.routines.len
  ctx.routines.add "template " & routineName(n)
  var rc = RCtx(inRoutine: true, inTemplate: true, routineId: routineId,
                slotsSym: ident"nimdbgTplSlots")
  var sc: seq[Scope] = @[newSeq[tuple[name: string, vid: int]]()]
  var newBody = ctx.instrList(rc, sc, body, newScope = true)
  newBody.insert(0, newTree(nnkVarSection, newTree(nnkIdentDefs, rc.slotsSym,
    newTree(nnkBracketExpr, ident"array", newLit(max(rc.nslots, 1)), bindSym"DbgSlot"),
    newEmptyNode())))
  result = n.copyNimNode
  for i in 0 ..< n.len:
    result.add(if i == 6: newBody else: n[i])

proc aside(rc: RCtx, awaiting: bool): NimNode =
  rc.guard(newCall(bindSym"dbgStepAside", newCall(ident"addr", rc.envSym), newLit(awaiting)))

proc back(rc: RCtx): NimNode =
  rc.guard(newCall(bindSym"dbgStepBack", fileId, newLit(rc.routineId),
                   newCall(ident"addr", rc.slotsSym), newCall(ident"addr", rc.envSym)))

proc instr(ctx: var Ctx, rc: var RCtx, sc: var seq[Scope], n: NimNode): NimNode =
  if n.kind in importKinds: return ctx.rewriteImport(n)
  if n.len == 0 or n.kind in opaque or n.kind == nnkConstSection: return n
  if rc.ext and n.kind in {nnkCommand, nnkCall} and n.len == 2 and n[0].eqIdent("await"):
    # The awaited call runs with this proc on the stack; then the proc steps
    # aside until the future completes.
    let fut = genSym(nskLet, "nimdbgFuture")
    let awaited = newTree(n.kind, n[0], fut)
    result = newNimNode(nnkStmtListExpr)
    result.add rc.guard(newCall(bindSym"dbgAwaitMark"))
    result.add newLetStmt(fut, ctx.instr(rc, sc, n[1]))
    result.add rc.guard(newCall(bindSym"dbgAwaitLink", newCall(ident"addr", rc.envSym)))
    result.add rc.aside(true)
    result.add newTree(nnkTryStmt, awaited, newTree(nnkFinally, newStmtList(rc.back())))
    return
  case n.kind
  of nnkStmtList:
    result = ctx.instrList(rc, sc, n, newScope = true)
  of routineDefs:
    result = ctx.instrRoutine(rc, sc, n)
  of nnkTemplateDef:
    result = ctx.instrTemplate(rc, n)
  of nnkYieldStmt:
    result = n.copyNimNode
    for child in n: result.add ctx.instr(rc, sc, child)
    if rc.inlineIter:
      result = newStmtList(guardVm(newCall(bindSym"dbgYieldBegin")), result,
                           guardVm(newCall(bindSym"dbgYieldEnd")))
    elif rc.ext:
      result = newStmtList(rc.aside(false), result, rc.back())
  of nnkTryStmt:
    var hasExcept = false
    for child in n:
      if child.kind == nnkExceptBranch: hasExcept = true
    if not hasExcept or rc.inTemplate:
      result = n.copyNimNode
      for child in n: result.add ctx.instr(rc, sc, child)
    else:
      # Inside an except branch the try no longer catches anything.
      let saved = genSym(nskVar, "nimdbgTries")
      var inner = n.copyNimNode
      var catches: seq[NimNode]
      var catchesAll = false
      for child in n:
        if child.kind == nnkExceptBranch:
          if child.len == 1: catchesAll = true
          for i in 0 ..< child.len - 1:
            var t = child[i]
            if t.kind == nnkInfix and t.len == 3: t = t[1]   # except E as e
            catches.add t.copyNimTree
      if catchesAll: catches = @[]
      for child in n:
        if child.kind == nnkExceptBranch:
          var branch = child.copyNimNode
          for i in 0 ..< child.len - 1: branch.add child[i]
          branch.add newStmtList(rc.guard(newCall(bindSym"dbgTrySet", saved)),
                                 ctx.instr(rc, sc, child[^1]))
          inner.add branch
        else:
          inner.add ctx.instr(rc, sc, child)
      result = rc.guardTries(saved, inner, catches)
  of nnkWhenStmt:
    # `when` branches do not open a scope: their variables stay visible after.
    result = n.copyNimNode
    for branch in n:
      var b = branch.copyNimNode
      for i in 0 ..< branch.len:
        if i == branch.len - 1 and branch[i].kind == nnkStmtList:
          b.add ctx.instrList(rc, sc, branch[i], newScope = false)
        else:
          b.add branch[i]
      result.add b
  of nnkForStmt:
    result = n.copyNimNode
    for i in 0 ..< n.len - 1: result.add ctx.instr(rc, sc, n[i])
    sc.add @[]
    var loopVars: seq[string]
    for i in 0 ..< n.len - 2: names(n[i], loopVars)
    var first: seq[NimNode]
    for name in loopVars:
      let r = ctx.register(rc, sc, name, false)
      if r.kind != nnkEmpty: first.add r
    let body = if n[^1].kind == nnkStmtList: n[^1] else: newStmtList(n[^1])
    result.add ctx.instrList(rc, sc, body, newScope = true, first = first)
    discard sc.pop()
  else:
    result = n.copyNimNode
    for child in n: result.add ctx.instr(rc, sc, child)

proc bracket[T](items: seq[T], dummy: T): NimNode =
  ## An array literal ending in one dummy element, so it is never empty.
  result = newNimNode(nnkBracket)
  for item in items: result.add newLit(item)
  result.add newLit(dummy)

macro debugFile*(path: static string, isMain: static bool): untyped =
  ## Expands to the whole of `path`, instrumented for nimdbg.
  var ctx = Ctx(path: path, dir: path.parentDir)
  ctx.routines.add "<module " & path.splitFile.name & ">"
  var rc = RCtx(moduleLevel: true)
  var sc: seq[Scope] = @[newSeq[tuple[name: string, vid: int]]()]
  let ast = parseStmt(staticRead(path), path)
  let body = ctx.instrList(rc, sc, ast, newScope = false)

  var flat: seq[int]
  for list in ctx.lists:
    for vid in list: flat.add vid
    flat.add -1
  let register = newCall(bindSym"dbgRegister", newLit(path), newLit(isMain),
    bracket(ctx.lines, 0), bracket(ctx.localNames, ""), bracket(ctx.localSlots, 0),
    bracket(ctx.localRoutines, 0),
    bracket(flat, -1), bracket(ctx.siteList, 0), bracket(ctx.routines, ""),
    bracket(ctx.globalNames, ""))
  result = newStmtList(
    newLetStmt(fileId, register),
    newCall(bindSym"dbgEnter", fileId, newLit(0), newLit(rc.nslots)),
    body,
    newCall(bindSym"dbgLeave"))
  if isMain: result.add newCall(bindSym"dbgFinish")
