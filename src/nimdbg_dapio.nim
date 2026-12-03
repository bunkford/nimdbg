## Reading and writing Debug Adapter Protocol messages (the JSON messages
## VS Code uses to talk to a debugger) on raw file descriptors.

import std/[json, posix, strutils]

proc hasInput*(fd: cint, timeoutMs: int): bool =
  var p = TPollfd(fd: fd, events: POLLIN)
  poll(addr p, Tnfds(1), timeoutMs.cint) > 0

proc readMessage*(fd: cint): JsonNode =
  ## Blocks for one message; returns nil when the other side has gone away.
  ## Reads byte-exact so nothing beyond this message is consumed.
  var header = ""
  while not header.endsWith("\r\n\r\n"):
    var c: char
    if posix.read(fd, addr c, 1) != 1: return nil
    header.add c
  var length = 0
  for line in header.splitLines():
    if line.toLowerAscii.startsWith("content-length:"):
      length = parseInt(line.split(':')[1].strip())
  var body = newString(length)
  var got = 0
  while got < length:
    let n = posix.read(fd, addr body[got], length - got)
    if n <= 0: return nil
    got += n
  try: result = parseJson(body)
  except CatchableError: result = newJObject()

proc sendMessage*(fd: cint, node: JsonNode) =
  let body = $node
  let msg = "Content-Length: " & $body.len & "\r\n\r\n" & body
  var sent = 0
  while sent < msg.len:
    let n = posix.write(fd, unsafeAddr msg[sent], msg.len - sent)
    if n <= 0: return
    sent += n

# ------------------------------------------------------------- sessions ----
# The debugged program and its front end (VS Code adapter or terminal UI)
# talk through two named pipes in a session folder.

proc toProgPath*(session: string): string = session & "/to_program"
proc fromProgPath*(session: string): string = session & "/from_program"

proc createSession*(session: string) =
  discard mkdir(session.cstring, 0o700)
  discard unlink(toProgPath(session).cstring)
  discard unlink(fromProgPath(session).cstring)
  discard mkfifo(toProgPath(session).cstring, 0o600)
  discard mkfifo(fromProgPath(session).cstring, 0o600)

proc removeSession*(session: string) =
  discard unlink(toProgPath(session).cstring)
  discard unlink(fromProgPath(session).cstring)
  discard rmdir(session.cstring)

proc connectSession*(session: string, alive: proc(): bool, timeoutMs = -1):
    tuple[ok: bool, toProg, fromProg: cint] =
  ## Front-end side: waits for the program to open its ends of the pipes.
  ## `alive` lets the caller give up when the program died before connecting.
  result.fromProg = posix.open(fromProgPath(session).cstring, O_RDONLY or O_NONBLOCK)
  if result.fromProg < 0: return
  var waited = 0
  while true:
    result.toProg = posix.open(toProgPath(session).cstring, O_WRONLY or O_NONBLOCK)
    if result.toProg >= 0: break
    if not alive() or (timeoutMs >= 0 and waited >= timeoutMs):
      discard posix.close(result.fromProg)
      return
    discard usleep(20_000)
    waited += 20
  # Both ends are connected: go back to ordinary blocking I/O.
  for fd in [result.toProg, result.fromProg]:
    discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) and not O_NONBLOCK)
  result.ok = true
