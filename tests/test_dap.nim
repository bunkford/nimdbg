## End-to-end test: drives `nimdbg dap` the way VS Code would, against the
## multi-module program in tests/sample.
##
##   nim c -r tests/test_dap.nim

import std/[os, osproc, json, strutils]
import ../src/nimdbg_dapio

const
  root = currentSourcePath().parentDir.parentDir
  mainFile = root / "tests" / "sample" / "main.nim"
  shapesFile = root / "tests" / "sample" / "shapes.nim"
  extrasFile = root / "tests" / "sample" / "extras.nim"
  spinFile = root / "tests" / "sample" / "spin.nim"
  laterFile = root / "tests" / "sample" / "later.nim"
  appFile = root / "tests" / "sample" / "proj" / "app.nim"
  toolFile = root / "tests" / "sample" / "proj" / "vendor" / "pkgx" / "tool.nim"

var
  toDap, fromDap: Fd
  seqNo = 0
  failures = 0
  transcript: seq[JsonNode]   # events seen so far

proc check(cond: bool, what: string) =
  if cond: echo "  ok    ", what
  else:
    echo "  FAIL  ", what
    inc failures

proc lineOf(file, text: string): int =
  ## Line numbers are looked up by content so the samples can be edited freely.
  var n = 0
  for line in lines(file):
    inc n
    if text in line: return n
  quit("test setup: `" & text & "` not found in " & file, 1)

proc request(command: string, args: JsonNode = newJObject()): JsonNode =
  inc seqNo
  let id = seqNo
  sendMessage(toDap, %*{"seq": id, "type": "request", "command": command, "arguments": args})
  while true:
    let msg = readMessage(fromDap)
    if msg.isNil: quit("the adapter closed the connection during `" & command & "`", 1)
    if msg{"type"}.getStr == "response" and msg{"request_seq"}.getInt == id: return msg
    transcript.add msg

proc waitEvent(name: string): JsonNode =
  for i, e in transcript:
    if e{"event"}.getStr == name:
      result = e
      transcript.delete(i)
      return
  while true:
    let msg = readMessage(fromDap)
    if msg.isNil: quit("the adapter closed the connection while waiting for `" & name & "`", 1)
    if msg{"event"}.getStr == name: return msg
    transcript.add msg

proc frames(thread = 1): JsonNode =
  request("stackTrace", %*{"threadId": thread})["body"]["stackFrames"]

proc variables(reference: int): JsonNode =
  request("variables", %*{"variablesReference": reference})["body"]["variables"]

proc find(vars: JsonNode, name: string): JsonNode =
  for v in vars:
    if v["name"].getStr == name: return v
  newJNull()

proc scopeVars(frameId: int, scope: string): JsonNode =
  for s in request("scopes", %*{"frameId": frameId})["body"]["scopes"]:
    if s["name"].getStr.startsWith(scope): return variables(s["variablesReference"].getInt)
  newJArray()

proc eval(expression: string, frameId: int): string =
  let r = request("evaluate", %*{"expression": expression, "frameId": frameId})
  if r["success"].getBool: r["body"]["result"].getStr else: "<" & r{"message"}.getStr & ">"

var adapter: Process

proc start(program: string, stopOnEntry: bool, also: seq[string] = @[]) =
  adapter = startProcess(root / "bin" / addFileExt("nimdbg", ExeExt), args = ["dap"], options = {})
  toDap = Fd(adapter.inputHandle)
  fromDap = Fd(adapter.outputHandle)
  transcript.setLen(0)
  let init = request("initialize", %*{"adapterID": "nimdbg"})
  check init["body"]{"supportsConditionalBreakpoints"}.getBool, "the adapter offers conditional breakpoints"
  let launched = request("launch", %*{"program": program, "stopOnEntry": stopOnEntry,
                                      "alsoDebug": also})
  check launched["success"].getBool, program.extractFilename & " builds and launches"
  if not launched["success"].getBool:
    # Say why: the message, and the compiler's output from the Debug Console.
    echo "        ", launched{"message"}.getStr
    for e in transcript:
      if e{"event"}.getStr == "output": stdout.write e{"body", "output"}.getStr
    quit(1)
  discard waitEvent("initialized")

proc breakAt(file: string, bps: JsonNode): JsonNode =
  request("setBreakpoints", %*{"source": {"path": file}, "breakpoints": bps})["body"]["breakpoints"]

proc go(thread = 1): JsonNode =
  discard request("continue", %*{"threadId": thread})
  waitEvent("stopped")

proc outputSoFar(category: string): string =
  for e in transcript:
    if e{"event"}.getStr == "output" and e{"body", "category"}.getStr == category:
      result.add e["body"]["output"].getStr

proc extras() =
  echo "iterators"
  start(extrasFile, false)
  let iterLine = lineOf(extrasFile, "n += 2")
  let sumLine = lineOf(extrasFile, "sum += e")
  discard breakAt(extrasFile, %*[{"line": iterLine}])
  discard request("setExceptionBreakpoints", %*{"filters": []})
  discard request("configurationDone")
  discard waitEvent("stopped")
  var fr = frames()
  check fr.len == 2 and fr[0]["name"].getStr == "evens" and fr[0]["line"].getInt == iterLine,
        "a breakpoint inside an inline iterator"
  check fr[1]["line"].getInt == sumLine - 1, "…called from the for loop"
  var locals = scopeVars(fr[0]["id"].getInt, "Locals")
  check locals.find("n"){"value"}.getStr == "0" and locals.find("limit"){"value"}.getStr == "6",
        "the iterator's locals and parameters"
  check eval("n + limit * 2", fr[0]["id"].getInt) == "12", "an arithmetic expression"

  echo "conditions"
  discard breakAt(extrasFile, %*[{"line": sumLine, "condition": "e == 4"}])
  discard go()
  fr = frames()
  check fr.len == 1 and fr[0]["line"].getInt == sumLine, "a conditional breakpoint in the loop body"
  check eval("e", fr[0]["id"].getInt) == "4" and eval("sum", fr[0]["id"].getInt) == "2",
        "…stops only when the condition holds"
  discard breakAt(extrasFile, %*[])
  discard request("next", %*{"threadId": 1})
  discard waitEvent("stopped")
  fr = frames()
  check fr[0]["line"].getInt == sumLine and eval("e", fr[0]["id"].getInt) == "6",
        "next steps over the iterator to the following round"

  echo "templates and logpoints"
  let roundLine = lineOf(extrasFile, "inc round")
  discard breakAt(extrasFile, %*[
    {"line": lineOf(extrasFile, "inc count"), "logMessage": "count is {count}, twice {count * 2}"},
    {"line": roundLine}])
  discard go()
  fr = frames()
  check fr[0]["line"].getInt == roundLine, "a breakpoint inside a template"
  check "count is 0, twice 0" in outputSoFar("console"), "a logpoint prints without stopping"
  check eval("count", fr[0]["id"].getInt) == "1", "…and the program went on"

  echo "nested procs"
  discard breakAt(extrasFile, %*[{"line": lineOf(extrasFile, "result = x + base + bonus")}])
  discard go()
  fr = frames()
  check fr.len == 3 and fr[0]["name"].getStr == "inner" and fr[1]["name"].getStr == "outer",
        "the call stack is inner <- outer <- module"
  locals = scopeVars(fr[0]["id"].getInt, "Locals")
  check locals.find("x"){"value"}.getStr == "1", "the nested proc's own parameter"
  check locals.find("base"){"value"}.getStr == "5" and locals.find("bonus"){"value"}.getStr == "10",
        "…and the enclosing proc's locals"
  check eval("x + base + bonus == 16", fr[0]["id"].getInt) == "true", "an expression over both"

  echo "hit counts and enums"
  let loopLine = lineOf(extrasFile, "result += i")
  discard breakAt(extrasFile, %*[{"line": loopLine, "hitCondition": "10"}])
  discard go()
  check eval("i", frames()[0]["id"].getInt) == "9", "a hit count of 10 stops on the tenth pass"
  discard breakAt(extrasFile, %*[{"line": loopLine, "condition": "i > 40 and color == blue"}])
  discard go()
  let loopFrame = frames()[0]["id"].getInt
  check eval("i", loopFrame) == "50", "a condition comparing an enum"
  check eval("color", loopFrame) == "blue" and eval("ord(color) + 1", loopFrame) == "3",
        "enum values in expressions"
  check eval("nosuch + 1", loopFrame).startsWith("<unknown variable"), "errors are reported"
  check eval("loop()", loopFrame) == "4950", "calling a proc of the program"
  check eval("outer(1) + outer(2)", loopFrame) == "25", "…inside a larger expression"
  check "ValueError" in eval("risky(9)", loopFrame), "a call that raises reports the exception"
  check eval("risky(\"x\")", loopFrame).startsWith("<no 'risky' takes"), "arguments are type-checked"
  discard breakAt(extrasFile, %*[{"line": loopLine, "condition": "outer(i) == 81"}])
  discard go()
  check eval("i", frames()[0]["id"].getInt) == "70", "a condition that calls a proc"

  echo "exceptions"
  discard breakAt(extrasFile, %*[])
  discard request("setExceptionBreakpoints", %*{"filters": ["raised", "uncaught"]})
  var stopped = go()
  check stopped["body"]["reason"].getStr == "exception" and
        "too big: 5" in stopped["body"]{"text"}.getStr, "stops where an exception is raised"
  fr = frames()
  check fr[0]["name"].getStr == "risky" and fr[1]["name"].getStr == "caught", "…with the full stack"
  check scopeVars(fr[0]["id"].getInt, "Locals").find("n"){"value"}.getStr == "5", "…and variables"
  check request("exceptionInfo", %*{"threadId": 1})["body"]["exceptionId"].getStr == "ValueError",
        "exceptionInfo names the exception"

  echo "threads"
  discard request("setExceptionBreakpoints", %*{"filters": ["uncaught"]})
  let workLine = lineOf(extrasFile, "mine += 1")
  discard breakAt(extrasFile, %*[{"line": workLine}])
  stopped = go()
  let worker = stopped["body"]["threadId"].getInt
  check stopped["body"]["reason"].getStr == "breakpoint" and worker != 1,
        "a breakpoint in another thread"
  var ids: seq[int]
  for t in request("threads")["body"]["threads"]: ids.add t["id"].getInt
  check 1 in ids and worker in ids, "both threads are listed"
  fr = frames(worker)
  check fr[0]["name"].getStr == "work" and fr[0]["line"].getInt == workLine, "the worker's stack"
  let mine = scopeVars(fr[0]["id"].getInt, "Locals").find("mine"){"value"}.getStr
  check mine in ["100", "200"], "the worker's locals"
  check frames(1)[0]["source"]["path"].getStr == extrasFile, "the main thread's stack"
  discard breakAt(extrasFile, %*[])
  discard request("next", %*{"threadId": worker})
  stopped = waitEvent("stopped")
  check stopped["body"]["threadId"].getInt == worker and
        frames(worker)[0]["line"].getInt == workLine + 1, "stepping the worker"

  echo "unhandled exception"
  discard breakAt(extrasFile, %*[])
  stopped = go(worker)
  check stopped["body"]["reason"].getStr == "exception" and
        "too big: 9" in stopped["body"]{"text"}.getStr, "stops on an unhandled exception"
  fr = frames()
  if fr.len != 2: echo fr.pretty
  check fr.len == 2 and fr[0]["name"].getStr == "risky" and
        fr[0]["line"].getInt == lineOf(extrasFile, "raise newException"), "…showing where it was raised"
  check request("exceptionInfo", %*{"threadId": 1})["body"]["breakMode"].getStr == "unhandled",
        "…marked as unhandled"
  check scopeVars(fr[0]["id"].getInt, "Locals").find("n"){"value"}.getStr == "9",
        "…with its variables still there"
  discard request("continue", %*{"threadId": 1})
  let code = waitEvent("exited")["body"]["exitCode"].getInt
  if code != 1: echo "exit code ", code, "\n", outputSoFar("stderr")
  check code == 1, "exit code 1"
  discard waitEvent("terminated")
  check "12 2 16 4950 -1" in outputSoFar("stdout"), "the program computed the same results"
  check "risky" in outputSoFar("stdout") or "risky" in outputSoFar("stderr"), "a traceback is printed"
  discard request("disconnect")
  adapter.close()

proc later() =
  echo "async procs"
  start(laterFile, false)
  let doubledLine = lineOf(laterFile, "let doubled")
  discard breakAt(laterFile, %*[{"line": doubledLine}])
  discard request("setExceptionBreakpoints", %*{"filters": ["uncaught"]})
  discard request("configurationDone")
  discard waitEvent("stopped")
  var fr = frames()
  check fr[0]["name"].getStr == "fetch" and fr[0]["line"].getInt == doubledLine,
        "a breakpoint after an await has the async proc on the stack"
  var locals = scopeVars(fr[0]["id"].getInt, "Locals")
  check locals.find("x"){"value"}.getStr == "1" and locals.find("before"){"value"}.getStr == "2",
        "…with its parameters and locals"
  check fr.len == 3 and fr[1]["name"].getStr == "total (awaiting)" and
        fr[1]["line"].getInt == lineOf(laterFile, "sum += await"), "under it, the proc that awaits it"
  check scopeVars(fr[1]["id"].getInt, "Locals").find("i"){"value"}.getStr == "1" and
        eval("sum + i * 10", fr[1]["id"].getInt) == "10", "…with its variables"
  let sumLine = lineOf(laterFile, "sum += await")
  discard breakAt(laterFile, %*[{"line": sumLine}])
  discard go()
  fr = frames()
  check fr[0]["name"].getStr == "total" and eval("sum + i", fr[0]["id"].getInt) == "4",
        "locals of an async proc survive its awaits"
  discard breakAt(laterFile, %*[])
  discard request("next", %*{"threadId": 1})
  discard waitEvent("stopped")
  fr = frames()
  check fr[0]["name"].getStr == "total" and fr[0]["line"].getInt == lineOf(laterFile, "return sum"),
        "next over an await goes on in the same proc"
  check eval("sum", fr[0]["id"].getInt) == "6", "…after the awaited call finished"

  echo "closure iterators and closures"
  discard breakAt(laterFile, %*[{"line": lineOf(laterFile, "inc at")}])
  discard go()
  fr = frames()
  locals = scopeVars(fr[0]["id"].getInt, "Locals")
  check fr[0]["name"].getStr == "countTo" and locals.find("at"){"value"}.getStr == "1" and
        locals.find("limit"){"value"}.getStr == "3", "a closure iterator's frame and locals"
  discard breakAt(laterFile, %*[{"line": lineOf(laterFile, "result = x + amount")}])
  discard go()
  fr = frames()
  locals = scopeVars(fr[0]["id"].getInt, "Locals")
  check fr.len == 2, "a closure called after its maker returned"
  check locals.find("amount"){"value"}.getStr == "5" and locals.find("calls"){"value"}.getStr == "1",
        "…still shows the variables it captured"

  echo "template variables"
  discard breakAt(laterFile, %*[{"line": lineOf(laterFile, "inc round")},
                                {"line": lineOf(laterFile, "yield value")}])
  discard go()
  fr = frames()
  check scopeVars(fr[0]["id"].getInt, "Locals").find("round"){"value"}.getStr == "0",
        "a variable declared inside a template"
  check eval("round + rounds", fr[0]["id"].getInt) == "1", "…usable in expressions"
  discard breakAt(laterFile, %*[{"line": lineOf(laterFile, "yield value")}])
  discard go()
  fr = frames()
  check fr[0]["name"].getStr == "entries" and
        "tea" in scopeVars(fr[0]["id"].getInt, "Locals").find("t"){"value"}.getStr,
        "a table parameter of an inline iterator"
  discard breakAt(laterFile, %*[{"line": lineOf(laterFile, "var again")}])
  discard go()
  discard request("next", %*{"threadId": 1})
  discard waitEvent("stopped")
  discard request("next", %*{"threadId": 1})
  discard waitEvent("stopped")
  check frames()[0]["line"].getInt == lineOf(laterFile, "inc again"),
        "next steps over a template's own lines, into the block passed to it"

  echo "pausing a blocked program"
  discard breakAt(laterFile, %*[])
  discard request("continue", %*{"threadId": 1})
  sleep(500)
  discard request("pause", %*{"threadId": 1})
  var stopped = waitEvent("stopped")
  fr = frames()
  check stopped["body"]["reason"].getStr == "pause" and
        fr[0]["line"].getInt == lineOf(laterFile, "sleep(1500)"), "pause while the program sleeps"
  check eval("s", fr[0]["id"].getInt) == "-4", "…with its variables (caught exceptions did not stop it)"

  echo "an exception nobody will catch"
  stopped = go()
  check stopped["body"]["reason"].getStr == "exception" and
        "nobody catches this" in stopped["body"]{"text"}.getStr, "stops where it is raised"
  fr = frames()
  check fr.len == 4 and fr[0]["name"].getStr == "fail",
        "…with the whole stack, although an except of another type is around it"
  check scopeVars(fr[0]["id"].getInt, "Locals").find("depth"){"value"}.getStr == "0" and
        scopeVars(fr[2]["id"].getInt, "Locals").find("marker"){"value"}.getStr == "22",
        "…and the variables of every frame"
  discard request("continue", %*{"threadId": 1})
  check waitEvent("exited")["body"]["exitCode"].getInt == 1, "the program then ends, without stopping twice"
  check "6 6 6 2 3 -4" in outputSoFar("stdout"), "the program computed the same results"
  discard request("disconnect")
  adapter.close()

proc project() =
  echo "project settings"
  start(appFile, false, @[toolFile.parentDir.parentDir])
  let bps = breakAt(toolFile, %*[{"line": lineOf(toolFile, "result = t")}])
  discard request("configurationDone")
  discard waitEvent("stopped")
  let fr = frames()
  check fr[0]["source"]["path"].getStr == toolFile and fr[0]["name"].getStr == "triple",
        "a module found through --path is debugged when its folder is listed in alsoDebug"
  check eval("t", fr[0]["id"].getInt) == "6", "…with its variables"
  discard request("continue", %*{"threadId": 1})
  discard waitEvent("exited")
  check "special on" in outputSoFar("stdout"), "app.nims of the main file is applied"
  discard request("disconnect")
  adapter.close()

proc spin() =
  echo "pause"
  start(spinFile, false)
  discard request("configurationDone")
  sleep(300)
  check request("evaluate", %*{"expression": "n"})["success"].getBool == false,
        "no evaluation while the program runs"
  discard request("pause", %*{"threadId": 1})
  let stopped = waitEvent("stopped")
  check stopped["body"]["reason"].getStr == "pause", "pause interrupts a running loop"
  let top = frames()[0]["id"].getInt
  check eval("n > 0", top) == "true", "…and the program had been running"
  let bps = breakAt(spinFile, %*[{"line": lineOf(spinFile, "inc n")}])
  check bps[0]["verified"].getBool, "a breakpoint set while stopped"
  check go()["body"]["reason"].getStr == "breakpoint", "…is hit"
  discard request("disconnect")
  discard waitEvent("exited")
  adapter.close()

proc main() =
  echo "launch"
  start(mainFile, true)

  let areaLine = lineOf(shapesFile, "let factor")
  let bp = request("setBreakpoints", %*{"source": {"path": shapesFile},
                                        "breakpoints": [{"line": areaLine}]})
  check bp["body"]["breakpoints"].len == 1, "a breakpoint in an imported module is accepted"
  discard request("configurationDone")

  echo "stop on entry"
  var stopped = waitEvent("stopped")
  check stopped["body"]["reason"].getStr == "entry", "stops on entry"
  var fr = frames()
  check fr[0]["source"]["path"].getStr == mainFile, "…in the main module"
  check fr[0]["line"].getInt == lineOf(mainFile, "var all: seq[Shape]"), "…on its first statement"

  echo "breakpoint in an imported module"
  discard request("continue", %*{"threadId": 1})
  stopped = waitEvent("stopped")
  check stopped["body"]["reason"].getStr == "breakpoint", "stops at the breakpoint"
  fr = frames()
  check fr[0]["source"]["path"].getStr == shapesFile and fr[0]["line"].getInt == areaLine,
        "…in shapes.nim on the right line"
  check fr.len == 3 and fr[0]["name"].getStr == "area" and fr[1]["name"].getStr == "describe",
        "the call stack is area <- describe <- module"

  echo "variables"
  let top = fr[0]["id"].getInt
  var locals = scopeVars(top, "Locals")
  check locals.find("size"){"value"}.getStr == "2.0", "a parameter of the innermost frame"
  let s = locals.find("s")
  check s{"variablesReference"}.getInt > 0, "an object can be expanded"
  let fields = variables(s{"variablesReference"}.getInt)
  check fields.find("name"){"value"}.getStr == "\"square\"", "…into its fields"
  let tags = variables(fields.find("tags"){"variablesReference"}.getInt)
  check tags.find("[0]"){"value"}.getStr == "\"made\"", "…and a seq field into its elements"
  check scopeVars(top, "Globals").find("created"){"value"}.getStr == "2",
        "globals of the imported module"

  let caller = fr[1]["id"].getInt
  locals = scopeVars(caller, "Locals")
  check locals.find("s").kind != JNull, "locals of a caller frame"
  check locals.find("a").kind == JNull, "…without variables not yet declared there"

  let module = fr[2]["id"].getInt
  let globals = scopeVars(module, "Globals")
  check globals.find("greeting"){"value"}.getStr == "\"hello\"", "a constant"
  check globals.find("sum"){"value"}.getStr == "6", "a global of the main module"

  echo "evaluate"
  check eval("s.tags[0]", top) == "\"made\"", "a path through an object and a seq"
  check eval("all[1].sides", module) == "4", "indexing a global seq"
  check eval("sides[\"triangle\"]", module) == "3", "a table entry by key"
  check eval("list.next.value", module) == "2", "following refs"
  check eval("all.len", module) == "2", ".len"
  check eval("s.sides * 2 + all.len", top) == "10", "an expression"
  check eval("s.name & \"!\"", top) == "\"square!\"", "string concatenation"
  check eval("\"made\" in s.tags and s.sides >= 4", top) == "true", "in, and, comparisons"
  check eval("area(s, 1.0)", top) == "1.0" and eval("s.area(3)", top) == "9.0",
        "calling a proc with an object, also as a method"
  check eval("makeShape(\"hex\", 6).sides + total(all[0].tags.len.chain.value.countdownList)", top).startsWith("<"),
        "an unknown proc is reported"
  check eval("makeShape(\"hex\", 6).sides", top) == "6", "the result of a call can be looked into"
  check eval("describe(all[0])", module) == "\"triangle 3.0\"", "a call returning a string"

  echo "stepping"
  discard request("next", %*{"threadId": 1})
  discard waitEvent("stopped")
  fr = frames()
  check fr[0]["line"].getInt == areaLine + 1, "next moves one line"
  check scopeVars(fr[0]["id"].getInt, "Locals").find("factor"){"value"}.getStr == "1.0",
        "…and the new local appears"
  discard request("stepOut", %*{"threadId": 1})
  discard waitEvent("stopped")
  fr = frames()
  check fr[0]["name"].getStr == "describe", "step out returns to the caller"
  discard request("setBreakpoints", %*{"source": {"path": shapesFile}, "breakpoints": []})

  echo "finish"
  discard request("continue", %*{"threadId": 1})
  let exited = waitEvent("exited")
  check exited["body"]["exitCode"].getInt == 0, "exit code 0"
  discard waitEvent("terminated")
  var output = ""
  for e in transcript:
    if e{"event"}.getStr == "output" and e{"body", "category"}.getStr == "stdout":
      output.add e["body"]["output"].getStr
  check "hello square 4.0 3 6 2" in output, "the program's output is forwarded"
  discard request("disconnect")
  adapter.close()
  extras()
  later()
  project()
  spin()

  if failures == 0: echo "all checks passed"
  else: quit($failures & " check(s) failed", 1)

main()
