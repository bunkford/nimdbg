## The terminal front end of nimdbg: a full-screen UI that talks to the
## debugged program with the same Debug Adapter Protocol messages VS Code uses.
## It runs in its own process, so a crash in the program cannot take the UI
## (or the terminal's state) down with it.

import std/[os, strutils, json, tables, sets, terminal]
from std/unicode import runeLen, runeSubStr
import nimdbg_dapio, nimdbg_child
when defined(windows):
  import std/winlean
else:
  import std/[posix, termios]

type
  FrameInfo = object
    id, line: int
    name, path: string
  VarNode = object
    name, value, typ, path: string
    reference, depth: int
  Key = enum kNone, kUp, kDown, kPageUp, kPageDown, kEnter, kTab, kEsc, kBackspace, kChar
  Prompt = enum pNone, pEvaluate, pWatch, pCondition
  Ui = object
    toProg, fromProg, childOut: Fd
    child: Child
    reqSeq: int
    events: seq[JsonNode]
    running, ended: bool
    status: string
    frames: seq[FrameInfo]
    selFrame: int
    viewPath: string
    sources: Table[string, seq[string]]   # file -> lines (1-based)
    cursor, viewTop: int
    bps: Table[string, seq[int]]
    vars: seq[VarNode]
    expanded: HashSet[string]
    varSel, varTop: int
    focusVars: bool
    outLines: seq[string]
    allOutput: string
    separateTerminal: bool   # the program runs in another terminal
    thread: int                         # the thread being looked at
    conds: Table[string, string]        # "path:line" -> breakpoint condition
    watches: seq[string]
    prompt: Prompt
    input: string
    failed: bool                        # the last request was refused…
    message: string                     # …with this explanation

var
  ttyFd = noFd        # the keyboard
  screenOpen = false

when defined(windows):
  proc getConsoleOutputCP(): uint32 {.stdcall, dynlib: "kernel32", importc: "GetConsoleOutputCP".}
  proc setConsoleOutputCP(cp: uint32): int32 {.stdcall, dynlib: "kernel32", importc: "SetConsoleOutputCP".}

  var
    ttyOut = noFd     # the screen
    savedIn, savedOut: int32
    savedCP: uint32

  proc ttyWrite(s: string) =
    if s.len > 0: discard writeSome(ttyOut, unsafeAddr s[0], s.len)

  proc openConsole(name: string): Fd =
    result = createFileW(newWideCString(name), GENERIC_READ or GENERIC_WRITE,
                         FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING, 0, 0)
    if result == INVALID_HANDLE_VALUE: quit("nimdbg: the terminal UI needs a console", 1)

  proc openScreen() =
    ttyFd = openConsole("CONIN$")
    ttyOut = openConsole("CONOUT$")
    discard getConsoleMode(ttyFd, addr savedIn)
    discard getConsoleMode(ttyOut, addr savedOut)
    savedCP = getConsoleOutputCP()
    # Keys one at a time, no echo, and Ctrl-C arrives as a key (it means
    # "pause"): no ENABLE_PROCESSED_INPUT (1), ENABLE_LINE_INPUT (2),
    # ENABLE_ECHO_INPUT (4), ENABLE_MOUSE_INPUT (0x10) or VT input (0x200).
    discard setConsoleMode(ttyFd, savedIn and not 0x217'i32)
    # The screen understands the same escape sequences as a POSIX terminal
    # (ENABLE_VIRTUAL_TERMINAL_PROCESSING), and UTF-8.
    discard setConsoleMode(ttyOut, savedOut or 0x4'i32)
    discard setConsoleOutputCP(65001)
    ttyWrite "\e[?1049h\e[?25l\e[?7l\e[2J"
    screenOpen = true

  proc closeScreen() =
    if not screenOpen: return
    screenOpen = false
    ttyWrite "\e[0m\e[?7h\e[?25h\e[?1049l"
    discard setConsoleMode(ttyFd, savedIn)
    discard setConsoleMode(ttyOut, savedOut)
    discard setConsoleOutputCP(savedCP)

  proc readKey(ch: var char): Key =
    var r: InputRecord
    var n: uint32
    while true:
      if readConsoleInput(ttyFd, addr r, 1, addr n) == 0 or n == 0: return kNone
      if r.isKey: break
    case r.virtualKey
    of vkUp: return kUp
    of vkDown: return kDown
    of vkPrior: return kPageUp
    of vkNext: return kPageDown
    else: discard
    case r.ch
    of 13, 10: kEnter
    of 9: kTab
    of 8, 0x7f: kBackspace
    of 27: kEsc
    of 1 .. 7, 11, 12, 14 .. 26, 28 .. 0x7e:
      ch = r.ch.char
      kChar
    else: kNone   # outside ASCII

else:
  var savedTty: Termios

  proc ttyWrite(s: string) =
    if s.len > 0: discard posix.write(ttyFd, unsafeAddr s[0], s.len)

  proc openScreen() =
    ttyFd = posix.open("/dev/tty", O_RDWR)
    if ttyFd < 0: quit("nimdbg: the terminal UI needs a terminal", 1)
    discard tcGetAttr(ttyFd, addr savedTty)
    var raw = savedTty
    # No echo, no line buffering, and Ctrl-C arrives as a key (it means "pause").
    raw.c_lflag = raw.c_lflag and not (ICANON or ECHO or ISIG)
    raw.c_cc[VMIN] = 1.char
    raw.c_cc[VTIME] = 0.char
    discard tcSetAttr(ttyFd, TCSANOW, addr raw)
    ttyWrite "\e[?1049h\e[?25l\e[?7l\e[2J"
    screenOpen = true

  proc closeScreen() =
    if not screenOpen: return
    screenOpen = false
    ttyWrite "\e[0m\e[?7h\e[?25h\e[?1049l"
    discard tcSetAttr(ttyFd, TCSANOW, addr savedTty)

  proc readKey(ch: var char): Key =
    var c: char
    if posix.read(ttyFd, addr c, 1) != 1: return kNone
    case c
    of '\r', '\n': return kEnter
    of '\t': return kTab
    of '\x7f', '\b': return kBackspace
    of '\e':
      if not hasInput(ttyFd, 25): return kEsc
      var a, b: char
      if posix.read(ttyFd, addr a, 1) != 1 or (a != '[' and a != 'O'): return kNone
      if posix.read(ttyFd, addr b, 1) != 1: return kNone
      case b
      of 'A': return kUp
      of 'B': return kDown
      of '5', '6':
        var tilde: char
        discard posix.read(ttyFd, addr tilde, 1)
        return if b == '5': kPageUp else: kPageDown
      else: return kNone
    else:
      ch = c
      return kChar

proc clip(s: string, width: int): string =
  if width <= 0: ""
  elif s.runeLen <= width: s
  else: s.runeSubStr(0, width - 1) & "…"

proc clean(s: string): string =
  for c in s:
    if c == '\t': result.add "  "
    elif c < ' ' or c == '\x7f': result.add ' '
    else: result.add c

# -------------------------------------------------------------- protocol ----

proc post(ui: var Ui, command: string, args: JsonNode = newJObject()): int =
  ## Sends a request without waiting for the answer.
  inc ui.reqSeq
  sendMessage(ui.toProg, %*{"seq": ui.reqSeq, "type": "request",
                            "command": command, "arguments": args})
  ui.reqSeq

proc request(ui: var Ui, command: string, args: JsonNode = newJObject()): JsonNode =
  ## Sends a request and waits for its answer (the program's debugger thread
  ## answers whether the program is running or stopped).
  result = newJObject()
  ui.failed = false
  if ui.ended: return
  let id = ui.post(command, args)
  while true:
    let msg = readMessage(ui.fromProg)
    if msg.isNil:
      ui.ended = true
      return
    if msg{"type"}.getStr == "response":
      if msg{"request_seq"}.getInt == id:
        ui.failed = not msg{"success"}.getBool(true)
        ui.message = msg{"message"}.getStr
        return msg{"body"}
    else:
      ui.events.add msg

proc lines(ui: var Ui, path: string): seq[string] =
  if path notin ui.sources:
    var l = @[""]
    try:
      for line in readFile(path).splitLines(): l.add line
    except CatchableError: l.add "(cannot read " & path & ")"
    ui.sources[path] = l
  ui.sources[path]

proc loadKids(ui: var Ui, reference, depth: int, prefix: string) =
  let body = ui.request("variables", %*{"variablesReference": reference})
  for v in body{"variables"}.getElems:
    let node = VarNode(name: v{"name"}.getStr, value: v{"value"}.getStr,
                       typ: v{"type"}.getStr, depth: depth,
                       reference: v{"variablesReference"}.getInt,
                       path: prefix & "/" & v{"name"}.getStr)
    ui.vars.add node
    if node.reference > 0 and node.path in ui.expanded:
      ui.loadKids(node.reference, depth + 1, node.path)

proc loadVars(ui: var Ui) =
  ## Fetches the variable tree of the selected frame, re-opening whatever
  ## the user had expanded.
  ui.vars = @[]
  if ui.frames.len == 0: return
  if ui.watches.len > 0:
    ui.vars.add VarNode(name: "Watch", depth: 0, path: "Watch")
    for w in ui.watches:
      let r = ui.request("evaluate", %*{"expression": w, "context": "watch",
                                        "frameId": ui.frames[ui.selFrame].id})
      let node = VarNode(name: w, depth: 1, path: "Watch/" & w,
                         value: (if ui.failed: "<" & ui.message & ">" else: r{"result"}.getStr),
                         reference: (if ui.failed: 0 else: r{"variablesReference"}.getInt))
      ui.vars.add node
      if node.reference > 0 and node.path in ui.expanded:
        ui.loadKids(node.reference, 2, node.path)
  let body = ui.request("scopes", %*{"frameId": ui.frames[ui.selFrame].id})
  for scope in body{"scopes"}.getElems:
    var name = scope{"name"}.getStr
    let path = if name.startsWith("Globals"): "Globals" else: name
    ui.vars.add VarNode(name: name, reference: scope{"variablesReference"}.getInt,
                        depth: 0, path: path)
    if path in ui.expanded:
      ui.loadKids(scope{"variablesReference"}.getInt, 1, path)
  ui.varSel = clamp(ui.varSel, 0, max(0, ui.vars.high))

proc showFrame(ui: var Ui) =
  if ui.frames.len == 0: return
  let f = ui.frames[ui.selFrame]
  ui.viewPath = f.path
  ui.cursor = f.line
  ui.viewTop = max(1, f.line - 8)
  ui.loadVars()

proc refresh(ui: var Ui) =
  ## Called when the program has just stopped.
  ui.frames = @[]
  let body = ui.request("stackTrace", %*{"threadId": ui.thread})
  for f in body{"stackFrames"}.getElems:
    ui.frames.add FrameInfo(id: f{"id"}.getInt, line: f{"line"}.getInt,
                            name: f{"name"}.getStr, path: f{"source", "path"}.getStr)
  ui.selFrame = 0
  ui.showFrame()

proc sendBreakpoints(ui: var Ui, path: string) =
  var list = newJArray()
  for l in ui.bps.getOrDefault(path):
    var bp = %*{"line": l}
    let cond = ui.conds.getOrDefault(path & ":" & $l)
    if cond.len > 0: bp["condition"] = %cond
    list.add bp
  let body = ui.request("setBreakpoints", %*{"source": {"path": path}, "breakpoints": list})
  # The program may move a breakpoint to the next line it can stop on.
  var actual: seq[int]
  var i = 0
  for bp in body{"breakpoints"}.getElems:
    let l = bp{"line"}.getInt
    let wanted = list[i]{"line"}.getInt
    if l != wanted and (path & ":" & $wanted) in ui.conds:
      ui.conds[path & ":" & $l] = ui.conds[path & ":" & $wanted]
      ui.conds.del(path & ":" & $wanted)
    if l > 0 and l notin actual: actual.add l
    inc i
  if actual.len > 0 or list.len == 0: ui.bps[path] = actual

proc addOutput(ui: var Ui, text: string) =
  ui.allOutput.add text
  if ui.outLines.len == 0: ui.outLines.add ""
  for c in text:
    if c == '\n': ui.outLines.add ""
    elif c != '\r': ui.outLines[^1].add c

# --------------------------------------------------------------- drawing ----

proc draw(ui: var Ui) =
  let tw = max(terminalWidth(), 60)
  let th = max(terminalHeight(), 14)
  let rightW = clamp(tw * 2 div 5, 30, 70)
  let leftW = tw - rightW - 1
  let outH = if ui.separateTerminal: 0 else: clamp(th div 5, 2, 8)
  let srcH = th - 2 - (if outH > 0: outH + 1 else: 0)

  let src = if ui.viewPath.len > 0: ui.lines(ui.viewPath) else: @[""]
  ui.cursor = clamp(ui.cursor, 1, max(1, src.high))
  if ui.cursor < ui.viewTop: ui.viewTop = ui.cursor
  if ui.cursor >= ui.viewTop + srcH: ui.viewTop = ui.cursor - srcH + 1
  ui.viewTop = clamp(ui.viewTop, 1, max(1, src.high - srcH + 1))

  var current = 0   # line the selected frame is on, if it is in this file
  if not ui.running and not ui.ended and ui.frames.len > 0 and
     ui.frames[ui.selFrame].path == ui.viewPath:
    current = ui.frames[ui.selFrame].line
  let fileBps = ui.bps.getOrDefault(ui.viewPath)

  var b = "\e[H\e[7m" & clip(" nimdbg · " & ui.viewPath.extractFilename & " · " &
          ui.status, tw) & "\e[K\e[0m\r\n"
  for i in 0 ..< srcH:
    let ln = ui.viewTop + i
    if ln <= src.high:
      b.add(if ln notin fileBps: " "
            elif (ui.viewPath & ":" & $ln) in ui.conds: "\e[38;5;208m◆\e[0m"
            else: "\e[38;5;196m●\e[0m")
      b.add(if ln == current: "\e[38;5;220m▶\e[0m" else: " ")
      let num = align($ln, 4)
      if ln == ui.cursor and not ui.focusVars: b.add "\e[7m" & num & "\e[0m"
      else: b.add "\e[38;5;244m" & num & "\e[0m"
      b.add " "
      let text = clip(clean(src[ln]), leftW - 8)
      if ln == current: b.add "\e[48;5;236m\e[1m" & text
      else: b.add text
    b.add "\e[0m\e[K\r\n"

  if outH > 0:
    let label = "─── program output "
    b.add "\e[38;5;244m" & label & repeat("─", max(0, tw - label.runeLen)) & "\e[0m\e[K\r\n"
    var shown = ui.outLines
    if shown.len > 0 and shown[^1].len == 0: shown.setLen(shown.len - 1)
    for i in 0 ..< outH:
      let idx = shown.len - outH + i
      if idx >= 0 and idx < shown.len: b.add clip(clean(shown[idx]), tw)
      b.add "\e[K\r\n"

  let help =
    if ui.ended: "press q to close"
    elif ui.running: "p pause · b breakpoint · q quit"
    elif ui.focusVars: "↑↓ select · enter expand/collapse · x remove watch · tab back to source · q quit"
    else: "n next · s into · o out · c continue · b/B breakpoint/conditional · e evaluate · " &
          "w watch · u/d frame · t thread · f file · tab variables · q quit"
  if ui.prompt != pNone:
    let label = case ui.prompt
      of pEvaluate: "evaluate"
      of pWatch: "watch"
      else: "break at line " & $ui.cursor & " when (empty: always)"
    b.add "\e[1m" & label & ":\e[0m " & clip(ui.input, tw - label.len - 4) & "\e[7m \e[0m\e[K"
  else:
    b.add "\e[2m" & clip(help, tw) & "\e[0m\e[K"

  # Right-hand side: the variable tree on top, the call stack underneath.
  let stackH = min(ui.frames.len + 1, max(3, srcH div 3))
  let varH = srcH - stackH - 1
  if ui.varSel < ui.varTop: ui.varTop = ui.varSel
  if ui.varSel >= ui.varTop + varH: ui.varTop = ui.varSel - varH + 1
  ui.varTop = clamp(ui.varTop, 0, max(0, ui.vars.len - varH))
  var rows: seq[string]
  for i in 0 ..< varH:
    let idx = ui.varTop + i
    if idx >= ui.vars.len:
      rows.add ""
      continue
    let v = ui.vars[idx]
    var row = repeat("  ", v.depth)
    row.add(if v.reference == 0: "  " elif v.path in ui.expanded: "▾ " else: "▸ ")
    let selected = ui.focusVars and idx == ui.varSel
    if v.depth == 0:
      row.add "\e[1m" & v.name & "\e[0m"
    else:
      let room = rightW - 2 - v.depth * 2 - 2 - v.name.runeLen - 3
      row.add "\e[38;5;110m" & v.name & "\e[0m = \e[38;5;220m" & clip(clean(v.value), room) & "\e[0m"
    rows.add(if selected: "\e[7m" & row.replace("\e[0m", "\e[0m\e[7m") else: row)
  rows.add "\e[38;5;244m" & repeat("─", rightW - 2) & "\e[0m"
  rows.add "\e[1mcall stack\e[0m"
  for i, f in ui.frames:
    if rows.len >= srcH: break
    rows.add (if i == ui.selFrame: "\e[38;5;220m▶\e[0m " else: "  ") &
             clip(f.name, rightW - 30) & "\e[2m  " & f.path.extractFilename & ":" & $f.line & "\e[0m"
  for i in 0 ..< srcH:
    b.add "\e[" & $(i + 2) & ";" & $(leftW + 1) & "H\e[0m\e[38;5;244m│\e[0m "
    if i < rows.len: b.add rows[i]
    b.add "\e[0m\e[K"
  ttyWrite b

# ----------------------------------------------------------------- input ----

proc resume(ui: var Ui, command: string) =
  discard ui.request(command, %*{"threadId": ui.thread})
  ui.running = true
  ui.status = "running…  (p or Ctrl-C to pause)"

proc toggleBreakpoint(ui: var Ui) =
  if ui.viewPath.len == 0: return
  var list = ui.bps.getOrDefault(ui.viewPath)
  let at = list.find(ui.cursor)
  if at >= 0:
    list.delete(at)
    ui.conds.del(ui.viewPath & ":" & $ui.cursor)
  else: list.add ui.cursor
  ui.bps[ui.viewPath] = list
  ui.sendBreakpoints(ui.viewPath)

proc submit(ui: var Ui) =
  ## The user pressed Enter in a prompt.
  let text = ui.input.strip()
  let kind = ui.prompt
  ui.prompt = pNone
  ui.input = ""
  case kind
  of pEvaluate:
    if text.len == 0 or ui.frames.len == 0: return
    let r = ui.request("evaluate", %*{"expression": text, "context": "repl",
                                      "frameId": ui.frames[ui.selFrame].id})
    ui.status = text & "  =  " & (if ui.failed: "<" & ui.message & ">" else: r{"result"}.getStr)
    ui.addOutput("» " & ui.status & "\n")
  of pWatch:
    if text.len > 0 and text notin ui.watches:
      ui.watches.add text
      ui.expanded.incl "Watch"
      ui.loadVars()
  of pCondition:
    var list = ui.bps.getOrDefault(ui.viewPath)
    if ui.cursor notin list: list.add ui.cursor
    ui.bps[ui.viewPath] = list
    if text.len > 0: ui.conds[ui.viewPath & ":" & $ui.cursor] = text
    else: ui.conds.del(ui.viewPath & ":" & $ui.cursor)
    ui.sendBreakpoints(ui.viewPath)
  of pNone: discard

proc nextThread(ui: var Ui) =
  ## Cycles through the program's threads.
  var ids: seq[int]
  for t in ui.request("threads"){"threads"}.getElems: ids.add t{"id"}.getInt
  if ids.len == 0: return
  ui.thread = ids[(ids.find(ui.thread) + 1) mod ids.len]
  ui.refresh()
  ui.status = "thread " & $ui.thread & " of " & $ids.len &
    (if ui.frames.len > 0: " · line " & $ui.frames[0].line else: " · not running Nim code")

proc nextFile(ui: var Ui) =
  ## Cycles the source pane through the program's instrumented files.
  let body = ui.request("loadedSources")
  var paths: seq[string]
  for s in body{"sources"}.getElems: paths.add s{"path"}.getStr
  if paths.len == 0: return
  let at = paths.find(ui.viewPath)
  ui.viewPath = paths[(at + 1) mod paths.len]
  ui.cursor = 1
  ui.viewTop = 1

proc onKey(ui: var Ui, key: Key, ch: char): bool =
  ## Returns true when the UI should close.
  if ui.prompt != pNone:
    case key
    of kEnter: ui.submit()
    of kEsc:
      ui.prompt = pNone
      ui.input = ""
    of kBackspace:
      if ui.input.len > 0: ui.input.setLen(ui.input.len - 1)
    of kChar:
      if ch >= ' ': ui.input.add ch
    else: discard
    return false
  if key == kChar and (ch == 'q' or ch == 'Q'): return true
  if ui.ended: return false
  if ui.running:
    if key == kChar:
      case ch
      of 'p', 'P', '\x03': discard ui.request("pause", %*{"threadId": ui.thread})
      of 'b': ui.toggleBreakpoint()
      else: discard
    return false
  let step = if key in {kPageUp, kPageDown}: 15 else: 1
  case key
  of kUp, kPageUp:
    if ui.focusVars: ui.varSel = max(0, ui.varSel - step)
    else: ui.cursor = max(1, ui.cursor - step)
  of kDown, kPageDown:
    if ui.focusVars: ui.varSel = min(max(0, ui.vars.high), ui.varSel + step)
    else: ui.cursor += step
  of kTab: ui.focusVars = not ui.focusVars
  of kEnter:
    if ui.focusVars and ui.varSel < ui.vars.len and ui.vars[ui.varSel].reference > 0:
      let path = ui.vars[ui.varSel].path
      if path in ui.expanded: ui.expanded.excl path else: ui.expanded.incl path
      ui.loadVars()
  of kChar:
    case ch
    of 'n', 'N': ui.resume("next")
    of 's', 'S': ui.resume("stepIn")
    of 'o', 'O': ui.resume("stepOut")
    of 'c', 'C': ui.resume("continue")
    of 'b': ui.toggleBreakpoint()
    of 'B':
      ui.prompt = pCondition
      ui.input = ui.conds.getOrDefault(ui.viewPath & ":" & $ui.cursor)
    of 'e', 'E': ui.prompt = pEvaluate
    of 'w', 'W': ui.prompt = pWatch
    of 'x', 'X':
      if ui.focusVars and ui.varSel < ui.vars.len and ui.vars[ui.varSel].path.startsWith("Watch/") and
         ui.vars[ui.varSel].depth == 1:
        let at = ui.watches.find(ui.vars[ui.varSel].name)
        if at >= 0: ui.watches.delete(at)
        ui.loadVars()
    of 't', 'T': ui.nextThread()
    of 'k': discard ui.onKey(kUp, ' ')
    of 'j': discard ui.onKey(kDown, ' ')
    of ' ': discard ui.onKey(kEnter, ' ')
    of 'u', 'U':   # up the stack: towards the caller
      if ui.selFrame < ui.frames.high:
        inc ui.selFrame
        ui.showFrame()
    of 'd', 'D':
      if ui.selFrame > 0:
        dec ui.selFrame
        ui.showFrame()
    of 'f', 'F': ui.nextFile()
    else: discard
  of kNone, kEsc, kBackspace: discard
  false

proc onEvent(ui: var Ui, msg: JsonNode) =
  case msg{"event"}.getStr
  of "stopped":
    ui.running = false
    ui.thread = msg{"body", "threadId"}.getInt(1)
    ui.refresh()
    if ui.frames.len > 0:
      let text = msg{"body", "text"}.getStr
      ui.status = "stopped at line " & $ui.frames[0].line & " (" &
                  msg{"body", "reason"}.getStr & (if text.len > 0: ": " & text else: "") & ")" &
                  (if ui.thread != 1: " · thread " & $ui.thread else: "")
  of "output":
    ui.addOutput(msg{"body", "output"}.getStr)
  of "terminated":
    ui.ended = true
  else: discard

proc describeExit(child: var Child): string =
  let (code, crash) = child.wait()
  if crash.len > 0: "program crashed (" & crash & ")"
  else: "program finished (exit code " & $code & ")"

proc runTui*(toProg, fromProg, childOut: Fd, child: Child,
             mainPath: string, startLine: int) =
  ## The UI's main loop. `childOut` is noFd and `child` was never started
  ## when the program runs in another terminal (`nimdbg serve` + `nimdbg attach`).
  var ui = Ui(toProg: toProg, fromProg: fromProg, childOut: childOut,
              child: child, viewPath: mainPath, cursor: 1, viewTop: 1,
              separateTerminal: childOut == noFd, running: true, status: "starting…",
              thread: 1)
  ui.expanded.incl "Locals"
  ui.expanded.incl "Globals"
  when not defined(windows): signal(SIGPIPE, SIG_IGN)

  # Handshake: launch, initial breakpoint, go.
  discard ui.request("launch", %*{"stopOnEntry": startLine <= 0})
  if startLine > 0:
    ui.bps[mainPath] = @[startLine]
    ui.sendBreakpoints(mainPath)   # applied when the main module loads
    ui.bps[mainPath] = @[startLine]
  discard ui.request("configurationDone")

  openScreen()
  var exitNote = ""
  while true:
    while ui.events.len > 0:
      let e = ui.events[0]
      ui.events.delete(0)
      ui.onEvent(e)
    if ui.ended and exitNote.len == 0:
      # Collect whatever the program still printed, and how it ended.
      if ui.childOut != noFd:
        var buf: array[4096, char]
        while true:
          let n = readSome(ui.childOut, addr buf[0], buf.len)
          if n <= 0: break
          var text = newString(n)
          copyMem(addr text[0], addr buf[0], n)
          ui.addOutput(text)
        closeFd(ui.childOut)
        ui.childOut = noFd
      exitNote = "program finished"
      if ui.child.started: exitNote = describeExit(ui.child)
      ui.status = exitNote
      ui.running = false
      ui.frames = @[]
      ui.vars = @[]
    ui.draw()

    var fds = @[ttyFd]
    if not ui.ended: fds.add ui.fromProg
    if ui.childOut != noFd: fds.add ui.childOut
    let ready = readyToRead(fds, 500)   # the timeout also redraws on resize
    for i, fd in fds:
      if not ready[i]: continue
      if fd == ttyFd:
        var ch: char
        let key = readKey(ch)
        if key == kChar and ch == '\x03' and not ui.running: continue
        if ui.onKey(key, ch):
          if not ui.ended: discard ui.post("disconnect")
          if not ui.ended: ui.child.kill()
          closeScreen()
          if ui.allOutput.len > 0: stdout.write ui.allOutput
          if exitNote.len > 0: echo "nimdbg: ", exitNote
          return
      elif fd == ui.fromProg and not ui.ended:
        let msg = readMessage(ui.fromProg)
        if msg.isNil: ui.ended = true
        elif msg{"type"}.getStr == "event": ui.events.add msg
      elif fd == ui.childOut:
        var buf: array[4096, char]
        let n = readSome(ui.childOut, addr buf[0], buf.len)
        if n > 0:
          var text = newString(n)
          copyMem(addr text[0], addr buf[0], n)
          ui.addOutput(text)
        else:
          closeFd(ui.childOut)   # the program closed its output
          ui.childOut = noFd
