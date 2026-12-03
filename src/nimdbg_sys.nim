## The few operating-system calls nimdbg needs, for POSIX and for Windows:
## raw reads and writes on pipes, and waiting until one of several pipes (or
## the keyboard) has something to read.
##
## An `Fd` is a file descriptor on POSIX and a HANDLE on Windows.

when defined(windows):
  import std/winlean
else:
  import std/posix

when defined(windows):
  type Fd* = Handle
else:
  type Fd* = cint

const noFd* = Fd(-1)   # also INVALID_HANDLE_VALUE

when defined(windows):
  type
    InputRecord* = object
      ## A console INPUT_RECORD, as far as a KEY_EVENT_RECORD goes.
      eventType*: uint16
      pad: uint16
      keyDown*: int32
      repeatCount*, virtualKey*, scanCode*: uint16
      ch*: uint16
      controlKeys*: uint32

  const
    keyEvent* = 1'u16
    vkPrior* = 0x21'u16
    vkNext* = 0x22'u16
    vkUp* = 0x26'u16
    vkDown* = 0x28'u16

  proc getFileType(h: Handle): uint32
    {.stdcall, dynlib: "kernel32", importc: "GetFileType".}
  proc peekPipe(h: Handle, buf: pointer, size: uint32,
                bytesRead, available, left: ptr uint32): int32
    {.stdcall, dynlib: "kernel32", importc: "PeekNamedPipe".}
  proc peekConsoleInput*(h: Handle, rec: ptr InputRecord, len: uint32,
                         count: ptr uint32): int32
    {.stdcall, dynlib: "kernel32", importc: "PeekConsoleInputW".}
  proc readConsoleInput*(h: Handle, rec: ptr InputRecord, len: uint32,
                         count: ptr uint32): int32
    {.stdcall, dynlib: "kernel32", importc: "ReadConsoleInputW".}
  proc winSleep(ms: uint32) {.stdcall, dynlib: "kernel32", importc: "Sleep".}
  proc tickCount(): uint64 {.stdcall, dynlib: "kernel32", importc: "GetTickCount64".}

  proc isKey*(r: InputRecord): bool =
    ## A key press the terminal UI reacts to (not a key release, not Shift
    ## alone, not a mouse or focus event).
    r.eventType == keyEvent and r.keyDown != 0 and
      (r.ch != 0 or r.virtualKey in [vkPrior, vkNext, vkUp, vkDown])

  proc consoleHasKey(h: Handle): bool =
    ## Drops console events that are not key presses, then says whether a key
    ## press is waiting.
    while true:
      var r: InputRecord
      var n: uint32
      if peekConsoleInput(h, addr r, 1, addr n) == 0: return true   # let the read fail
      if n == 0: return false
      if r.isKey: return true
      discard readConsoleInput(h, addr r, 1, addr n)

  proc readyNow(h: Handle): bool =
    case getFileType(h)
    of 3:   # FILE_TYPE_PIPE
      var available: uint32
      # A broken pipe counts as readable: the read then reports the end.
      if peekPipe(h, nil, 0, nil, addr available, nil) == 0: true
      else: available > 0
    of 2:   # FILE_TYPE_CHAR: the console
      consoleHasKey(h)
    else: true

proc stdinFd*(): Fd =
  when defined(windows): getStdHandle(STD_INPUT_HANDLE) else: 0.cint

proc stdoutFd*(): Fd =
  when defined(windows): getStdHandle(STD_OUTPUT_HANDLE) else: 1.cint

proc readSome*(fd: Fd, buf: pointer, len: int): int =
  ## Like POSIX `read`: the number of bytes read, 0 at the end, < 0 on error.
  when defined(windows):
    var got: int32
    if readFile(fd, buf, len.int32, addr got, nil) == 0: 0   # broken pipe = the end
    else: got.int
  else:
    posix.read(fd, buf, len)

proc writeSome*(fd: Fd, buf: pointer, len: int): int =
  when defined(windows):
    var put: int32
    if writeFile(fd, buf, len.int32, addr put, nil) == 0: -1
    else: put.int
  else:
    posix.write(fd, buf, len)

proc closeFd*(fd: Fd) =
  when defined(windows): discard closeHandle(fd)
  else: discard posix.close(fd)

proc sleepMs*(ms: int) =
  when defined(windows): winSleep(ms.uint32)
  else: discard usleep((ms * 1000).Useconds)

proc readyToRead*(fds: openArray[Fd], timeoutMs: int): seq[bool] =
  ## Waits until at least one of `fds` can be read (or is at its end), or the
  ## time is up (`timeoutMs` < 0: no limit). Says which ones are ready.
  result = newSeq[bool](fds.len)
  when defined(windows):
    # Windows cannot wait on pipes and the console together, so this looks
    # at each in turn, at short intervals.
    let start = tickCount()
    while true:
      var any = false
      for i, fd in fds:
        result[i] = readyNow(fd)
        any = any or result[i]
      if any: return
      let waited = int(tickCount() - start)
      if timeoutMs >= 0 and waited >= timeoutMs: return
      sleepMs(if timeoutMs >= 0: clamp(timeoutMs - waited, 1, 5) else: 5)
  else:
    var p = newSeq[TPollfd](fds.len)
    for i, fd in fds: p[i] = TPollfd(fd: fd, events: POLLIN)
    if poll(addr p[0], Tnfds(p.len), timeoutMs.cint) <= 0: return
    for i in 0 ..< p.len:
      result[i] = (p[i].revents and (POLLIN or POLLHUP)) != 0
