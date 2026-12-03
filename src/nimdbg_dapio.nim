## Reading and writing Debug Adapter Protocol messages (the JSON messages
## VS Code uses to talk to a debugger) on raw pipes.

import std/[json, strutils]
import nimdbg_sys
export nimdbg_sys

when defined(windows):
  import std/[os, winlean]
else:
  import std/posix

proc hasInput*(fd: Fd, timeoutMs: int): bool =
  readyToRead([fd], timeoutMs)[0]

proc readMessage*(fd: Fd): JsonNode =
  ## Blocks for one message; returns nil when the other side has gone away.
  ## Reads byte-exact so nothing beyond this message is consumed.
  var header = ""
  while not header.endsWith("\r\n\r\n"):
    var c: char
    if readSome(fd, addr c, 1) != 1: return nil
    header.add c
  var length = 0
  for line in header.splitLines():
    if line.toLowerAscii.startsWith("content-length:"):
      length = parseInt(line.split(':')[1].strip())
  var body = newString(length)
  var got = 0
  while got < length:
    let n = readSome(fd, addr body[got], length - got)
    if n <= 0: return nil
    got += n
  try: result = parseJson(body)
  except CatchableError: result = newJObject()

proc sendMessage*(fd: Fd, node: JsonNode) =
  let body = $node
  let msg = "Content-Length: " & $body.len & "\r\n\r\n" & body
  var sent = 0
  while sent < msg.len:
    let n = writeSome(fd, unsafeAddr msg[sent], msg.len - sent)
    if n <= 0: return
    sent += n

# ------------------------------------------------------------- sessions ----
# The debugged program and its front end (VS Code adapter or terminal UI)
# talk through two named pipes that belong to a session folder.
#
# On POSIX they are FIFOs inside the folder, made by the front end. On Windows
# they are named pipes (\\.\pipe\…) whose names are derived from the folder;
# the program creates them when it starts and the front end connects to them.

when defined(windows):
  proc pipeName(session, which: string): string =
    var name = "nimdbg"
    for c in session:
      name.add(if c in {'\\', '/', ':'}: '_' else: c)
    r"\\.\pipe\" & name & "_" & which

  proc toProgPath*(session: string): string = pipeName(session, "to_program")
  proc fromProgPath*(session: string): string = pipeName(session, "from_program")
else:
  proc toProgPath*(session: string): string = session & "/to_program"
  proc fromProgPath*(session: string): string = session & "/from_program"

proc createSession*(session: string) =
  when defined(windows):
    try: createDir(session)
    except OSError: discard
  else:
    discard mkdir(session.cstring, 0o700)
    discard unlink(toProgPath(session).cstring)
    discard unlink(fromProgPath(session).cstring)
    discard mkfifo(toProgPath(session).cstring, 0o600)
    discard mkfifo(fromProgPath(session).cstring, 0o600)

proc removeSession*(session: string) =
  when defined(windows):
    try: removeDir(session)
    except OSError: discard
  else:
    discard unlink(toProgPath(session).cstring)
    discard unlink(fromProgPath(session).cstring)
    discard rmdir(session.cstring)

when defined(windows):
  proc createNamedPipeW(name: WideCString, openMode, pipeMode, maxInstances,
                        outSize, inSize, timeout: uint32, security: pointer): Handle
    {.stdcall, dynlib: "kernel32", importc: "CreateNamedPipeW".}
  proc connectNamedPipe(h: Handle, overlapped: pointer): int32
    {.stdcall, dynlib: "kernel32", importc: "ConnectNamedPipe".}

  const
    errorPipeConnected = 535

  proc openPipe(path: string, access: int32): Fd =
    ## The front end's end of one of the program's pipes, or noFd if the
    ## program has not created it yet.
    result = createFileW(newWideCString(path), access, 0, nil, OPEN_EXISTING, 0, 0)
    if result == INVALID_HANDLE_VALUE: result = noFd

proc connectSession*(session: string, alive: proc(): bool, timeoutMs = -1):
    tuple[ok: bool, toProg, fromProg: Fd] =
  ## Front-end side: waits for the program to open its ends of the pipes.
  ## `alive` lets the caller give up when the program died before connecting.
  var waited = 0
  when defined(windows):
    result.fromProg = noFd
    result.toProg = noFd
    while true:
      if result.fromProg == noFd:
        result.fromProg = openPipe(fromProgPath(session), GENERIC_READ)
      if result.fromProg != noFd:
        result.toProg = openPipe(toProgPath(session), GENERIC_WRITE)
        if result.toProg != noFd: break
      if not alive() or (timeoutMs >= 0 and waited >= timeoutMs):
        if result.fromProg != noFd: closeFd(result.fromProg)
        return
      sleepMs(20)
      waited += 20
  else:
    result.fromProg = posix.open(fromProgPath(session).cstring, O_RDONLY or O_NONBLOCK)
    if result.fromProg < 0: return
    while true:
      result.toProg = posix.open(toProgPath(session).cstring, O_WRONLY or O_NONBLOCK)
      if result.toProg >= 0: break
      if not alive() or (timeoutMs >= 0 and waited >= timeoutMs):
        discard posix.close(result.fromProg)
        return
      sleepMs(20)
      waited += 20
    # Both ends are connected: go back to ordinary blocking I/O.
    for fd in [result.toProg, result.fromProg]:
      discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) and not O_NONBLOCK)
  result.ok = true

proc acceptSession*(toProgPath, fromProgPath: string): tuple[ok: bool, inFd, outFd: Fd] =
  ## Program side: opens its ends of the pipes, waiting for the front end.
  when defined(windows):
    # Only one client, only from this machine, and only if no other process
    # already owns the name.
    const
      flags = FILE_FLAG_FIRST_PIPE_INSTANCE.uint32
      mode = 0x8'u32   # PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS
    let outFd = createNamedPipeW(newWideCString(fromProgPath),
      PIPE_ACCESS_OUTBOUND.uint32 or flags, mode, 1, 65536, 65536, 0, nil)
    if outFd == INVALID_HANDLE_VALUE: return
    let inFd = createNamedPipeW(newWideCString(toProgPath),
      PIPE_ACCESS_INBOUND.uint32 or flags, mode, 1, 65536, 65536, 0, nil)
    if inFd == INVALID_HANDLE_VALUE:
      closeFd(outFd)
      return
    for fd in [outFd, inFd]:
      if connectNamedPipe(fd, nil) == 0 and getLastError() != errorPipeConnected:
        closeFd(outFd)
        closeFd(inFd)
        return
    (true, inFd, outFd)
  else:
    let outFd = posix.open(fromProgPath.cstring, O_WRONLY)
    let inFd = posix.open(toProgPath.cstring, O_RDONLY)
    (outFd >= 0 and inFd >= 0, inFd, outFd)
