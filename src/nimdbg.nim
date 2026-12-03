## nimdbg: a source-level debugger for Nim programs, written in Nim.
##
##   nimdbg app.nim [line] [-- args]   debug in this terminal
##   nimdbg serve app.nim [-- args]    run the program here; the UI attaches
##   nimdbg attach                     …from another terminal (for full-screen
##                                     or interactive programs)
##   nimdbg dap                        debug adapter for VS Code / code-server
##   nimdbg package [out.vsix]         build the VS Code extension package
##   nimdbg install-vscode             package it and install it
##
## How it works: the program is recompiled with the debugger woven in
## (nimdbg_instrument.nim) and linked with a small run-time
## (nimdbg_runtime.nim) that speaks the Debug Adapter Protocol over two named
## pipes. This tool builds that program and is the other end of the pipes.
## No gdb or other outside debugger is involved.

import std/[os, osproc, strutils, json, posix, hashes]
import nimdbg_dapio, nimdbg_tui, nimdbg_zip

const libDir = currentSourcePath().parentDir   # where the nimdbg_*.nim modules live

# ----------------------------------------------------------------- build ----

proc build(target: string, nimFlags: seq[string] = @[],
           also: seq[string] = @[]): tuple[ok: bool, bin, log: string] =
  ## Compiles an instrumented copy of `target` (and of the project modules it
  ## imports) into nimdbg's cache folder. Nothing is written next to the source.
  let src = absolutePath(target).normalizedPath
  let name = src.splitFile.name
  let cache = getCacheDir("nimdbg")
  let key = toHex(hash(src))
  # The main module is a two-line wrapper that expands to the instrumented
  # source. It is placed next to the source for the duration of the build, so
  # the project's nim.cfg / config.nims still apply, and removed afterwards.
  # (Wrappers for imported modules live in the cache folder.)
  let content = "import nimdbg_instrument\ndebugFile(" & escape(src) & ", true)\n"
  var wrapper = src.parentDir / ("nimdbg_main_" & name & ".nim")
  var temporary = true
  try:
    writeFile(wrapper, content)
  except IOError, OSError:
    # Read-only source folder: build from the cache folder instead.
    temporary = false
    createDir(cache / "mods" / ("main_" & key))
    wrapper = cache / "mods" / ("main_" & key) / (name & ".nim")
    writeFile(wrapper, content)
  # Config that belongs to the main file alone (app.nims, app.nim.cfg) has to
  # follow it under the wrapper's name.
  var copies: seq[string]
  for ext in [".nims", ".nim.cfg"]:
    let own = src.changeFileExt("") & ext
    if fileExists(own):
      let copy = wrapper.changeFileExt("") & ext
      try:
        copyFile(own, copy)
        copies.add copy
      except IOError, OSError: discard
  result.bin = cache / "bin" / key / name
  createDir(result.bin.parentDir)
  # Nim's own stack traces are switched off: nimdbg keeps the call stack
  # itself, and the program runs a good deal faster without both.
  var cmd = "nim c --hints:off --verbosity:0 --threads:on" &
    " --stackTrace:off --lineTrace:off --opt:speed" &
    " --path:" & quoteShell(libDir) &
    " " & quoteShell("-d:nimdbgCache=" & cache / "mods") &
    " --nimcache:" & quoteShell(cache / "nimcache" / key) &
    " -o:" & quoteShell(result.bin)
  var folders: seq[string]
  for dir in also & getEnv("NIMDBG_ALSO").split(':'):
    if dir.len > 0: folders.add absolutePath(expandTilde(dir)).normalizedPath
  if folders.len > 0: cmd.add " " & quoteShell("-d:nimdbgAlso=" & folders.join(":"))
  for flag in nimFlags: cmd.add " " & quoteShell(flag)
  cmd.add " " & quoteShell(wrapper)
  let (log, code) = execCmdEx(cmd)
  if temporary: removeFile(wrapper)
  for copy in copies: removeFile(copy)
  result.log = log
  result.ok = code == 0

proc spawn(bin, cwd: string, args: seq[string], session: string,
           capture: bool): tuple[pid: Pid, outFd: cint] =
  ## Starts the instrumented program. With `capture`, its stdout and stderr
  ## come back through `outFd` and it gets no stdin.
  var fds: array[2, cint]
  result.outFd = -1
  if capture and pipe(fds) != 0: quit("nimdbg: cannot create a pipe", 1)
  let pid = fork()
  if pid < 0: quit("nimdbg: cannot start the program", 1)
  if pid == 0:
    discard chdir(cwd.cstring)
    putEnv("NIMDBG_DAP_IN", toProgPath(session))
    putEnv("NIMDBG_DAP_OUT", fromProgPath(session))
    if capture:
      discard dup2(fds[1], 1)
      discard dup2(fds[1], 2)
      discard posix.close(fds[0])
      discard posix.close(fds[1])
      let devNull = posix.open("/dev/null", O_RDONLY)
      discard dup2(devNull, 0)
    let argv = allocCStringArray(@[bin] & args)
    discard execv(bin.cstring, argv)
    exitnow(127)
  result.pid = pid
  if capture:
    discard posix.close(fds[1])
    result.outFd = fds[0]

proc splitArgs(args: seq[string]): tuple[own, program: seq[string]] =
  ## Everything after `--` is passed to the debugged program.
  let at = args.find("--")
  if at < 0: (args, newSeq[string]()) else: (args[0 ..< at], args[at + 1 .. ^1])

proc buildOrQuit(target: string): string =
  if not fileExists(target): quit("nimdbg: no such file: " & target, 1)
  echo "nimdbg: building ", target, " …"
  let b = build(target, getEnv("NIMDBG_NIMFLAGS").splitWhitespace())
  if not b.ok:
    stderr.write b.log
    quit("nimdbg: the program did not compile", 1)
  b.bin

# -------------------------------------------------------------- terminal ----

proc runTerminal(args: seq[string]) =
  let (own, progArgs) = splitArgs(args)
  let target = own[0]
  let line = if own.len > 1: (try: parseInt(own[1]) except ValueError: 0) else: 0
  let bin = buildOrQuit(target)
  let src = absolutePath(target).normalizedPath
  let session = getTempDir() / ("nimdbg_" & $getpid())
  createSession(session)
  let (pid, outFd) = spawn(bin, src.parentDir, progArgs, session, capture = true)
  var status: cint
  let conn = connectSession(session, proc(): bool = waitpid(pid, status, WNOHANG) == 0)
  if not conn.ok:
    removeSession(session)
    quit("nimdbg: the program ended before the debugger could attach", 1)
  runTui(conn.toProg, conn.fromProg, outFd, pid, src, line)
  removeSession(session)

proc sharedSession(): string = getCacheDir("nimdbg") / "session"

proc runServe(args: seq[string]) =
  ## The program gets this terminal to itself; `nimdbg attach` is the UI.
  let (own, progArgs) = splitArgs(args)
  if own.len == 0: quit("usage: nimdbg serve <file.nim> [-- args]", 1)
  let bin = buildOrQuit(own[0])
  let src = absolutePath(own[0]).normalizedPath
  createDir(getCacheDir("nimdbg"))
  createSession(sharedSession())
  writeFile(sharedSession() / "main", src)
  echo "nimdbg: waiting for the debugger UI. In another terminal, run:  nimdbg attach"
  putEnv("NIMDBG_DAP_IN", toProgPath(sharedSession()))
  putEnv("NIMDBG_DAP_OUT", fromProgPath(sharedSession()))
  setCurrentDir(src.parentDir)
  let argv = allocCStringArray(@[bin] & progArgs)
  discard execv(bin.cstring, argv)
  quit("nimdbg: could not start " & bin, 1)

proc runAttach() =
  let session = sharedSession()
  if not fileExists(session / "main"):
    quit("nimdbg: nothing to attach to. Start the program with:  nimdbg serve <file.nim>", 1)
  let conn = connectSession(session, proc(): bool = true, timeoutMs = 3000)
  if not conn.ok:
    quit("nimdbg: no program is waiting. Start one with:  nimdbg serve <file.nim>", 1)
  runTui(conn.toProg, conn.fromProg, -1, 0, readFile(session / "main"), 0)

# --------------------------------------------------------- VS Code adapter ----

proc describeExit(status: cint): tuple[code: int, note: string] =
  if WIFSIGNALED(status):
    let sig = WTERMSIG(status)
    (128 + sig.int, "nimdbg: the program crashed (" &
      (if sig == SIGSEGV: "segmentation fault" else: "signal " & $sig) & ")\n")
  else:
    (WEXITSTATUS(status).int, "")

proc runAdapter() =
  ## Speaks to VS Code on stdin/stdout. Answers `initialize`, builds and starts
  ## the program on `launch`, then relays messages between the two and turns
  ## the program's output and exit status into protocol events.
  signal(SIGPIPE, SIG_IGN)
  var counter = 1_000_000   # kept apart from the program's own sequence numbers
  proc send(node: JsonNode) =
    inc counter
    node["seq"] = %counter
    sendMessage(1, node)
  proc respond(req: JsonNode, body: JsonNode = newJObject(), ok = true, message = "") =
    var res = %*{"type": "response", "request_seq": req{"seq"}.getInt,
                 "command": req{"command"}.getStr, "success": ok, "body": body}
    if message.len > 0: res["message"] = %message
    send(res)
  proc output(category, text: string) =
    send(%*{"type": "event", "event": "output",
            "body": {"category": category, "output": text}})
  proc fail(req: JsonNode, message: string) =
    respond(req, ok = false, message = message)
    send(%*{"type": "event", "event": "terminated"})
    quit(1)

  # Phase 1: until VS Code says what to debug.
  var clientHasTerminal = false
  var launch: JsonNode
  while launch.isNil:
    let req = readMessage(0)
    if req.isNil: quit(0)
    case req{"command"}.getStr
    of "initialize":
      clientHasTerminal = req{"arguments", "supportsRunInTerminalRequest"}.getBool
      respond(req, %*{"supportsConfigurationDoneRequest": true,
                      "supportsEvaluateForHovers": true,
                      "supportsLoadedSourcesRequest": true,
                      "supportsConditionalBreakpoints": true,
                      "supportsHitConditionalBreakpoints": true,
                      "supportsLogPoints": true,
                      "supportsExceptionInfoRequest": true,
                      "supportsTerminateRequest": true,
                      "exceptionBreakpointFilters": [
                        {"filter": "raised", "label": "All exceptions",
                         "description": "Stop wherever an exception is raised, caught or not.",
                         "default": false},
                        {"filter": "uncaught", "label": "Unhandled exceptions",
                         "description": "Stop when an exception is about to end the program.",
                         "default": true}]})
    of "launch": launch = req
    of "disconnect":
      respond(req)
      quit(0)
    else: respond(req)

  let args = launch{"arguments"}
  let program = args{"program"}.getStr
  if not fileExists(program): fail(launch, "nimdbg: no such file: " & program)
  output("console", "nimdbg: building " & program & " …\n")
  var flags: seq[string]
  for f in args{"nimFlags"}.getElems: flags.add f.getStr
  var also: seq[string]
  for d in args{"alsoDebug"}.getElems: also.add d.getStr
  let b = build(program, flags, also)
  if not b.ok:
    output("stderr", b.log)
    fail(launch, "nimdbg: the program did not compile (see the Debug Console)")

  var cwd = args{"cwd"}.getStr
  if cwd.len == 0: cwd = absolutePath(program).parentDir
  var progArgs: seq[string]
  for a in args{"args"}.getElems: progArgs.add a.getStr
  let session = getTempDir() / ("nimdbg_" & $getpid())
  createSession(session)

  # Phase 2: start the program, in the Debug Console or in a real terminal.
  let console = args{"console"}.getStr("internalConsole")
  let inTerminal = clientHasTerminal and console in ["integratedTerminal", "externalTerminal"]
  var pid: Pid = 0
  var childOut: cint = -1
  var status: cint
  var reaped = false
  if inTerminal:
    var argv = %[b.bin]
    for a in progArgs: argv.add %a
    send(%*{"type": "request", "command": "runInTerminal", "arguments": {
      "kind": (if console == "externalTerminal": "external" else: "integrated"),
      "title": "nimdbg: " & program.extractFilename, "cwd": cwd, "args": argv,
      "env": {"NIMDBG_DAP_IN": toProgPath(session),
              "NIMDBG_DAP_OUT": fromProgPath(session)}}})
  else:
    (pid, childOut) = spawn(b.bin, cwd, progArgs, session, capture = true)
  let conn = connectSession(session,
    proc(): bool =
      if pid == 0: return true
      if waitpid(pid, status, WNOHANG) == pid: reaped = true
      not reaped,
    timeoutMs = (if inTerminal: 30_000 else: -1))
  if not conn.ok:
    removeSession(session)
    fail(launch, "nimdbg: the program ended before the debugger could attach")
  sendMessage(conn.toProg, launch)   # the program answers the launch itself

  # Phase 3: relay.
  var sawTerminated = false
  var programGone = false
  proc drainOutput() =
    if childOut < 0: return
    var buf: array[4096, char]
    let n = posix.read(childOut, addr buf[0], buf.len)
    if n > 0:
      var text = newString(n)
      copyMem(addr text[0], addr buf[0], n)
      output("stdout", text)
    else:
      discard posix.close(childOut)
      childOut = -1

  while true:
    var fds: seq[TPollfd] = @[TPollfd(fd: 0, events: POLLIN)]
    if not programGone: fds.add TPollfd(fd: conn.fromProg, events: POLLIN)
    if childOut >= 0: fds.add TPollfd(fd: childOut, events: POLLIN)
    if poll(addr fds[0], Tnfds(fds.len), -1) <= 0: continue
    for p in fds:
      if (p.revents and (POLLIN or POLLHUP)) == 0: continue
      if p.fd == 0:
        let msg = readMessage(0)
        if msg.isNil:   # VS Code went away
          if pid != 0 and not reaped: discard kill(pid, SIGKILL)
          removeSession(session)
          quit(0)
        if msg{"type"}.getStr == "response": continue   # reply to runInTerminal
        if programGone:
          respond(msg)
          if msg{"command"}.getStr in ["disconnect", "terminate"]:
            removeSession(session)
            quit(0)
        else:
          sendMessage(conn.toProg, msg)
      elif p.fd == conn.fromProg and not programGone:
        let msg = readMessage(conn.fromProg)
        if msg.isNil:
          # The program is gone: report how it ended.
          programGone = true
          while childOut >= 0: drainOutput()
          var code = 0
          if pid != 0:
            if not reaped: discard waitpid(pid, status, 0)
            let (c, note) = describeExit(status)
            code = c
            if note.len > 0: output("stderr", note)
          send(%*{"type": "event", "event": "exited", "body": {"exitCode": code}})
          if not sawTerminated: send(%*{"type": "event", "event": "terminated"})
        else:
          if msg{"event"}.getStr == "terminated": sawTerminated = true
          sendMessage(1, msg)
      elif p.fd == childOut:
        drainOutput()

# ------------------------------------------------------------- packaging ----

proc package(outPath = ""): string =
  ## Builds the .vsix. It carries the Nim sources, not a binary: the extension
  ## compiles the debugger with the user's own Nim the first time it is used.
  let root = libDir.parentDir
  let vscodeDir = root / "vscode"
  if not fileExists(vscodeDir / "package.json"):
    quit("nimdbg: packaging needs the nimdbg repository (vscode/package.json not found)", 1)
  let manifest = parseFile(vscodeDir / "package.json")
  let
    name = manifest["name"].getStr
    version = manifest["version"].getStr
    publisher = manifest["publisher"].getStr
  # The extension's glue code is Nim too, compiled to JavaScript.
  let js = getTempDir() / ("nimdbg_extension_" & $getpid() & ".js")
  let (log, code) = execCmdEx("nim js -d:release --hints:off --verbosity:0 -o:" &
    quoteShell(js) & " " & quoteShell(vscodeDir / "extension.nim"))
  if code != 0:
    stderr.write log
    quit("nimdbg: could not compile vscode/extension.nim", 1)

  var entries: seq[ZipEntry]
  proc put(name, data: string) = entries.add((name: name, data: data, mode: 0o644))
  put("[Content_Types].xml",
    """<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="json" ContentType="application/json"/>
  <Default Extension="vsixmanifest" ContentType="text/xml"/>
  <Default Extension="js" ContentType="application/javascript"/>
  <Default Extension="nim" ContentType="text/plain"/>
  <Default Extension="md" ContentType="text/markdown"/>
  <Default Extension="txt" ContentType="text/plain"/>
</Types>
""")
  put("extension.vsixmanifest",
    """<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
  <Metadata>
    <Identity Language="en-US" Id="$1" Version="$2" Publisher="$3"/>
    <DisplayName>$4</DisplayName>
    <Description xml:space="preserve">$5</Description>
    <Categories>Debuggers</Categories>
  </Metadata>
  <Installation>
    <InstallationTarget Id="Microsoft.VisualStudio.Code"/>
  </Installation>
  <Dependencies/>
  <Assets>
    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>
    <Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/README.md" Addressable="true"/>
    <Asset Type="Microsoft.VisualStudio.Services.Content.License" Path="extension/LICENSE.txt" Addressable="true"/>
  </Assets>
</PackageManifest>
""" % [name, version, publisher, manifest["displayName"].getStr,
       manifest["description"].getStr])
  put("extension/package.json", readFile(vscodeDir / "package.json"))
  put("extension/extension.js", readFile(js))
  put("extension/README.md", readFile(root / "README.md"))
  put("extension/LICENSE.txt", readFile(root / "LICENSE"))
  for file in walkFiles(libDir / "*.nim"):
    put("extension/src/" & file.extractFilename, readFile(file))
  removeFile(js)

  result = if outPath.len > 0: outPath else: root / (name & "-" & version & ".vsix")
  writeFile(result, zipArchive(entries))
  echo "nimdbg: wrote ", result

proc installVscode() =
  let vsix = package()
  for editor in ["code-server", "code", "codium"]:
    if findExe(editor).len > 0:
      echo "nimdbg: installing into ", editor, " …"
      if execCmd(editor & " --install-extension " & quoteShell(vsix) & " --force") == 0:
        echo "nimdbg: installed. Reload the editor window to activate it."
        return
  echo "nimdbg: could not install automatically. In the editor, run ",
       "\"Extensions: Install from VSIX…\" and pick ", vsix

# ------------------------------------------------------------------ main ----

const usage = """
usage:
  nimdbg <file.nim> [line] [-- args]   debug in this terminal
  nimdbg serve <file.nim> [-- args]    run the program in this terminal and wait for…
  nimdbg attach                        …the debugger UI, started in another terminal
  nimdbg dap                           debug adapter for VS Code / code-server
  nimdbg package [out.vsix]            build the VS Code extension package
  nimdbg install-vscode                build the package and install it"""

proc main() =
  let args = commandLineParams()
  if args.len == 0 or args[0] in ["-h", "--help", "help"]:
    echo usage
    quit(if args.len == 0: 1 else: 0)
  case args[0]
  of "dap": runAdapter()
  of "serve": runServe(args[1 .. ^1])
  of "attach": runAttach()
  of "package": discard package(if args.len > 1: args[1] else: "")
  of "install-vscode": installVscode()
  else: runTerminal(args)

main()
