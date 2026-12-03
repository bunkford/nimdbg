## Starting the debugged program, and finding out how it ended.

import nimdbg_sys

when defined(windows):
  import std/[osproc, os, strtabs, strutils, winlean]
  type Child* = object
    started: bool
    p: Process
    code: int
    done: bool
else:
  import std/[os, posix]
  type Child* = object
    started: bool
    pid: Pid
    status: cint
    done: bool

proc spawnChild*(bin, cwd: string, args: seq[string],
                 env: openArray[(string, string)], capture: bool): tuple[child: Child, outFd: Fd] =
  ## Starts the program with `env` added to the environment. With `capture`,
  ## its stdout and stderr come back through `outFd` and it gets no stdin.
  result.outFd = noFd
  when defined(windows):
    let table = newStringTable(modeCaseInsensitive)
    for k, v in envPairs(): table[k] = v
    for (k, v) in env: table[k] = v
    let options = if capture: {poStdErrToStdOut} else: {poParentStreams}
    try:
      result.child.p = startProcess(bin, cwd, args, table, options)
    except OSError as e:
      quit("nimdbg: cannot start the program: " & e.msg, 1)
    result.child.started = true
    if capture:
      discard closeHandle(Handle(result.child.p.inputHandle))   # no stdin: reads see the end
      result.outFd = Fd(result.child.p.outputHandle)
  else:
    var fds: array[2, cint]
    if capture and pipe(fds) != 0: quit("nimdbg: cannot create a pipe", 1)
    let pid = fork()
    if pid < 0: quit("nimdbg: cannot start the program", 1)
    if pid == 0:
      discard chdir(cwd.cstring)
      for (k, v) in env: putEnv(k, v)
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
    result.child = Child(started: true, pid: pid)
    if capture:
      discard posix.close(fds[1])
      result.outFd = fds[0]

proc started*(c: Child): bool = c.started

proc running*(c: var Child): bool =
  ## Does not block. False once the program has ended (or never started).
  if not c.started or c.done: return false
  when defined(windows):
    let code = c.p.peekExitCode
    if code != -1:
      c.code = code
      c.done = true
  else:
    if waitpid(c.pid, c.status, WNOHANG) == c.pid: c.done = true
  not c.done

proc wait*(c: var Child): tuple[code: int, crash: string] =
  ## Waits for the program to end. `crash` describes how it crashed, or is "".
  if not c.started: return
  when defined(windows):
    if not c.done:
      c.code = c.p.waitForExit
      c.done = true
    # A crash ends a Windows program with an NTSTATUS error code.
    let status = cast[uint32](c.code.int32)
    result.code = status.int
    if status >= 0xC0000000'u32:
      result.crash = case status
        of 0xC0000005'u32: "access violation"
        of 0xC00000FD'u32: "stack overflow"
        of 0xC0000094'u32: "integer division by zero"
        else: "exception 0x" & toHex(status)
  else:
    if not c.done:
      discard waitpid(c.pid, c.status, 0)
      c.done = true
    if WIFSIGNALED(c.status):
      let sig = WTERMSIG(c.status)
      result.code = 128 + sig.int
      result.crash = if sig == SIGSEGV: "segmentation fault" else: "signal " & $sig
    else:
      result.code = WEXITSTATUS(c.status).int

proc kill*(c: var Child) =
  if not c.started or c.done: return
  when defined(windows): c.p.kill()
  else: discard posix.kill(c.pid, SIGKILL)
