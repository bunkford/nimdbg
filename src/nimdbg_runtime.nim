## Run-time half of nimdbg, linked into the program being debugged.
##
## The instrumented program (see nimdbg_instrument.nim) notes its position
## before every statement, tells this module when procs are entered and left,
## and records where every variable lives. A service thread inside the program
## talks Debug Adapter Protocol over two named pipes; the other end is
## `nimdbg`: its VS Code adapter or its terminal UI.
##
## The hook in front of each statement is a few inlined instructions: store the
## position in a thread-local, test one global and one byte of a per-file
## table. Only when one of those is set does the program call `dbgCheck`, which
## decides whether to stop. When a thread stops, the others park at their next
## statement, and the service thread answers requests about all of them.

when not compileOption("threads"):
  {.error: "nimdbg needs --threads:on (the default in Nim 2)".}

import std/[os, strutils, json, exitprocs, locks, volatile, sets]
import nimdbg_dapio, nimdbg_values, nimdbg_eval
export nimdbg_values, volatile, nimdbg_eval

type
  FileRec* = object
    ## What the hooks of one module need at hand.
    flags*: ptr UncheckedArray[uint8]   ## per line: non-zero = a breakpoint
    id*: int32
  Pos* = object
    file*: ptr FileRec
    line*: int32                  ## negative: on line -line of a template
    site*: int32
    tpl*: ptr UncheckedArray[DbgSlot]   ## that template's variables…
    tsite*: int32                       ## …and which of them are in scope

  Bp = object
    id, line, wanted, hits: int
    cond, hit, log: string
  FileInfo = object
    path, name: string
    stoppable: seq[bool]           # per line
    bps: seq[Bp]
    localNames: seq[string]        # per local variable id
    localSlots: seq[int32]         # its slot within its routine's frame
    localRoutines: seq[int32]      # the routine it belongs to
    lists: seq[seq[int32]]         # distinct "locals in scope" lists
    siteList: seq[int32]           # per hook site: index into `lists`
    routines: seq[string]
    globalNames: seq[string]
    globals: seq[DbgSlot]
  Frame = object
    callerPos: Pos                 # where the thread was when this was entered
    ownPos: Pos                    # where a suspended iterator will go on
    file, routine, base, prev: int32
    tries: int32                   # try statements with except branches it is inside
    suspended: bool                # an iterator whose loop body is running
    ext: ptr UncheckedArray[DbgSlot]   # async procs and closure iterators keep
                                       # their slots with their own state…
    env: ptr DbgEnv                    # …next to this
  DbgMatcher* = proc(e: ref Exception): bool {.nimcall, gcsafe, raises: [].}
    ## Would this try statement's except branches catch `e`? (nil: anything)
  DbgEnv* = object
    ## What an async proc or closure iterator keeps while it is not running.
    tries: int32
    frames: seq[Frame]             # inline iterators it was in the middle of
    slots: seq[DbgSlot]
    matchers: seq[DbgMatcher]
    id: int                        # 0: not started yet
    parent: ptr DbgEnv             # the async proc that awaits this one
    parentId: int
    file, routine: int32
    own: ptr UncheckedArray[DbgSlot]
    pos: Pos                       # where it stepped aside
  DbgThunk* = proc(args: openArray[Ev], res: var Ev): bool {.nimcall.}
    ## Calls one proc of the program with debugger values; false when the
    ## arguments do not fit its parameters.
  Mode = enum mRun, mStepInto, mStepOver, mStepOut
  Trace = object
    file, routine, line: int32
  ThreadState = object
    id: int
    frames: ptr UncheckedArray[Frame]
    slots: ptr UncheckedArray[DbgSlot]
    nframes, capFrames, nslots, capSlots: int32
    cur: int32                     # the frame that is executing, or -1
    depth: int32                   # frames that are not suspended
    stepDepth: int32
    mode: Mode
    entryStop: bool
    stepFromTpl: bool              # the step started inside a template
    reported: bool                 # the exception in flight was already shown
    awaitStep: pointer             # "next" over an await: go on when this resumes
    pos: ptr Pos                   # that thread's dbgPos
    matchers: seq[DbgMatcher]      # of every try statement it is inside
    raised: seq[Trace]             # the stack when it last raised
    post: seq[Trace]               # shown after an unhandled exception
  HandleKind = enum hkLocals, hkGlobals, hkValue, hkAwaiting
  Handle = object
    kind: HandleKind
    thread: ptr ThreadState
    env: ptr DbgEnv
    frame, file: int
    slot: DbgSlot

const
  frameIdSpan = 100_000            # frameId = threadId * span + frame index
  awaitingIds = 50_000             # …or this + an index into `awaiting`
  armStep = 2
  armStopped = 4

var
  dbgPos* {.threadvar.}: Pos       ## where this thread is
  dbgArmed*: int                   ## non-zero: every statement calls dbgCheck
  dbgThread {.threadvar.}: ptr ThreadState
  lastAside {.threadvar.}: ptr DbgEnv   # the async proc that last began to wait
  isService {.threadvar.}: bool
  inCheck {.threadvar.}: bool      # the debugger itself is running here

var
  active = false                   # is a debugger attached?
  closed = false
  lock: Lock                       # guards everything below
  resumed: Cond
  files: seq[FileInfo]
  recs: seq[ptr FileRec]
  threads: seq[ptr ThreadState]
  nextThreadId = 1
  worldStopped = false
  parked = 0
  stoppedThread = 0
  stopText, stopName: string
  stopUnhandled = false
  pauseReq = false
  pauseThread = 0
  breakRaised = false
  breakUncaught = true
  stopOnEntry = true
  configured = false
  inFd, outFd: Fd
  dapSeq = 0
  handles: seq[Handle]
  pending: seq[tuple[path: string, bp: Bp]]   # for files not loaded yet
  nextBpId = 0
  service: Thread[void]
  envLock: Lock                    # guards the next two
  liveEnvs: HashSet[pointer]       # async procs / closure iterators that exist
  nextEnvId = 0
  awaiting: seq[ptr DbgEnv]        # shown as stack frames during this stop
  procs: seq[tuple[name: string, arity: int, thunk: DbgThunk]]

when defined(windows):
  proc exitNow(code: cint) {.importc: "_exit", header: "<stdlib.h>", noreturn.}
else:
  proc exitNow(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

proc `=destroy`*(env: DbgEnv) =
  if env.id != 0 and active:
    {.cast(gcsafe).}:
      {.cast(noSideEffect).}:
        acquire(envLock)
        try: liveEnvs.excl cast[pointer](unsafeAddr env)
        except Exception: discard
        release(envLock)
  `=destroy`(env.frames)
  `=destroy`(env.slots)
  `=destroy`(env.matchers)

template dbgHot*(f: ptr FileRec, l, s: int32): bool =
  ## The hook in front of every statement: note the position, and say whether
  ## the debugger wants a look.
  dbgPos.file = f
  dbgPos.line = l
  dbgPos.site = s
  (volatileLoad(addr dbgArmed) != 0 or volatileLoad(addr f.flags[l]) != 0)

template dbgHotTpl*(f: ptr FileRec, l, s: int32, slots: untyped): bool =
  ## The same for a statement of a template, which runs inside the frame of
  ## whatever routine uses the template: that frame's own position is kept.
  dbgPos.file = f
  dbgPos.line = -l
  dbgPos.tsite = s
  dbgPos.tpl = cast[ptr UncheckedArray[DbgSlot]](addr slots)
  (volatileLoad(addr dbgArmed) != 0 or volatileLoad(addr f.flags[l]) != 0)

proc arm(bit: int) = discard atomicOrFetch(addr dbgArmed, bit, ATOMIC_SEQ_CST)
proc disarm(bit: int) = discard atomicAndFetch(addr dbgArmed, not bit, ATOMIC_SEQ_CST)

proc rearm() =
  var stepping = pauseReq
  for t in threads:
    if t.mode != mRun: stepping = true
  if stepping: arm(armStep) else: disarm(armStep)

# ------------------------------------------------------ frames and slots ----

proc newThread(): ptr ThreadState =
  result = createShared(ThreadState)
  result.capFrames = 256
  result.frames = cast[ptr UncheckedArray[Frame]](allocShared(sizeof(Frame) * 256))
  result.capSlots = 1024
  result.slots = cast[ptr UncheckedArray[DbgSlot]](allocShared(sizeof(DbgSlot) * 1024))
  result.cur = -1
  result.pos = addr dbgPos
  dbgThread = result

proc send(node: JsonNode) =
  inc dapSeq
  node["seq"] = %dapSeq
  sendMessage(outFd, node)

proc event(name: string, body: JsonNode = newJObject()) =
  send(%*{"type": "event", "event": name, "body": body})

proc threadGone() {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    let t = dbgThread
    if t == nil: return
    dbgThread = nil
    inCheck = true
    acquire(lock)
    try:
      for i in 0 ..< threads.len:
        if threads[i] == t:
          threads.delete(i)
          break
      for h in handles.mitems:
        if h.thread == t: h.thread = nil
      rearm()
      if not closed: event("thread", %*{"reason": "exited", "threadId": t.id})
    except Exception: discard
    release(lock)
    inCheck = false
    deallocShared(t.frames)
    deallocShared(t.slots)
    reset(t.raised)
    reset(t.post)
    reset(t.matchers)
    deallocShared(t)

proc adoptThread(): ptr ThreadState =
  ## The first instrumented proc a new thread runs brings it here.
  result = newThread()
  inCheck = true
  acquire(lock)
  try:
    result.id = nextThreadId
    inc nextThreadId
    threads.add result
    if not closed: event("thread", %*{"reason": "started", "threadId": result.id})
  except Exception: discard
  release(lock)
  inCheck = false
  try: onThreadDestruction(proc () {.closure, gcsafe, raises: [].} = threadGone())
  except Exception: discard

proc push(t: ptr ThreadState, file, routine, nslots: int32,
          ext: ptr UncheckedArray[DbgSlot]) {.inline.} =
  if t.nframes == t.capFrames:
    t.capFrames *= 2
    t.frames = cast[ptr UncheckedArray[Frame]](
      reallocShared(t.frames, sizeof(Frame) * t.capFrames))
  if t.nslots + nslots > t.capSlots:
    t.capSlots = (t.nslots + nslots) * 2
    t.slots = cast[ptr UncheckedArray[DbgSlot]](
      reallocShared(t.slots, sizeof(DbgSlot) * t.capSlots))
  let i = t.nframes
  let fr = addr t.frames[i]
  fr.callerPos = dbgPos
  fr.file = file
  fr.routine = routine
  fr.base = t.nslots
  fr.prev = t.cur
  fr.tries = 0
  fr.suspended = false
  fr.ext = ext
  fr.env = nil
  if nslots > 0: zeroMem(addr t.slots[t.nslots], sizeof(DbgSlot) * nslots)
  t.nslots += nslots
  t.cur = i
  t.nframes = i + 1
  inc t.depth
  dbgPos.site = -1

proc dbgEnter*(f: ptr FileRec, routine, nslots: int32) {.gcsafe, noSideEffect, raises: [].} =
  ## A routine (or a module's top level) starts running.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      if not active or isService: return
      var t = dbgThread
      if t == nil: t = adoptThread()
      push(t, f.id, routine, nslots, nil)

proc dbgEnterExt*(f: ptr FileRec, routine: int32, slots: pointer,
                  env: ptr DbgEnv) {.gcsafe, noSideEffect, raises: [].} =
  ## An async proc or closure iterator starts running. Its variables outlive
  ## each stretch of running, so their slots live with them, not on the stack.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      if not active or isService: return
      var t = dbgThread
      if t == nil: t = adoptThread()
      push(t, f.id, routine, 0, cast[ptr UncheckedArray[DbgSlot]](slots))
      t.frames[t.cur].env = env
      env.file = f.id
      env.routine = routine
      env.own = cast[ptr UncheckedArray[DbgSlot]](slots)
      acquire(envLock)
      try:
        inc nextEnvId
        env.id = nextEnvId
        liveEnvs.incl cast[pointer](env)
      except Exception: discard
      release(envLock)

proc dbgAwaitMark*() {.gcsafe, noSideEffect, raises: [].} =
  ## Before the operand of an `await` is evaluated…
  {.cast(noSideEffect).}: lastAside = nil

proc dbgAwaitLink*(env: ptr DbgEnv) {.gcsafe, noSideEffect, raises: [].} =
  ## …and after: an async proc that started waiting meanwhile is the one this
  ## proc is about to wait for. Remembered so the stack can show who awaits whom.
  {.cast(noSideEffect).}:
    let child = lastAside
    if child != nil and child != env and env.id != 0:
      child.parent = env
      child.parentId = env.id

proc dbgStepAside*(env: ptr DbgEnv, awaiting: bool) {.gcsafe, noSideEffect, raises: [].} =
  ## An async proc awaits, or a closure iterator yields: it leaves the stack
  ## until it is resumed, possibly from somewhere else entirely.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t == nil or t.cur < 0: return
      let k = t.cur
      let fr = addr t.frames[k]
      if fr.ext == nil: return
      if awaiting and t.mode == mStepOver and t.depth <= t.stepDepth:
        t.awaitStep = fr.ext       # "next" means: until this proc goes on
      env.tries = fr.tries
      env.pos = dbgPos
      lastAside = env
      # Inline iterators it is in the middle of step aside with it.
      env.frames.setLen(0)
      env.slots.setLen(0)
      env.matchers.setLen(0)
      var held = fr.tries.int
      for i in k + 1 ..< t.nframes: held += t.frames[i].tries
      if held > 0 and held <= t.matchers.len:
        try:
          for i in t.matchers.len - held ..< t.matchers.len: env.matchers.add t.matchers[i]
          t.matchers.setLen(t.matchers.len - held)
        except Exception: discard
      if t.nframes > k + 1:
        try:
          let base = t.frames[k + 1].base
          for i in k + 1 ..< t.nframes:
            var saved = t.frames[i]
            saved.prev -= k.int32
            saved.base -= base
            env.frames.add saved
          for i in base ..< t.nslots: env.slots.add t.slots[i]
          t.nslots = base
        except Exception: discard
      t.cur = fr.prev
      dbgPos = fr.callerPos
      dec t.depth
      t.nframes = k

proc dbgStepBack*(f: ptr FileRec, routine: int32, slots: pointer,
                  env: ptr DbgEnv) {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      if not active or isService: return
      var t = dbgThread
      if t == nil: t = adoptThread()
      push(t, f.id, routine, 0, cast[ptr UncheckedArray[DbgSlot]](slots))
      let k = t.cur
      t.frames[k].tries = env.tries
      t.frames[k].env = env
      try:
        for m in env.matchers: t.matchers.add m
      except Exception: discard
      if env.frames.len > 0:
        let base = t.nslots
        let cur = t.cur
        for saved in env.frames:
          push(t, saved.file, saved.routine, 0, nil)
          let fr = addr t.frames[t.nframes - 1]
          fr.callerPos = saved.callerPos
          fr.ownPos = saved.ownPos
          fr.prev = saved.prev + k
          fr.base = saved.base + base
          fr.tries = saved.tries
          fr.suspended = true
          dec t.depth
        t.cur = cur
        if t.nslots + env.slots.len.int32 > t.capSlots:
          t.capSlots = (t.nslots + env.slots.len.int32) * 2
          t.slots = cast[ptr UncheckedArray[DbgSlot]](
            reallocShared(t.slots, sizeof(DbgSlot) * t.capSlots))
        for slot in env.slots:
          t.slots[t.nslots] = slot
          inc t.nslots
      if t.awaitStep == slots:
        t.awaitStep = nil
        t.stepDepth = t.depth

proc dbgTryIn*(matcher: DbgMatcher): int32 {.gcsafe, noSideEffect, raises: [].} =
  ## A try statement with except branches begins. Knowing which are active
  ## tells the debugger, when something is raised, whether the program is
  ## going to catch it.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t != nil and t.cur >= 0:
        result = t.frames[t.cur].tries
        t.frames[t.cur].tries = result + 1
        try: t.matchers.add matcher
        except Exception: discard

proc dbgTrySet*(count: int32) {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t != nil and t.cur >= 0:
        let fr = addr t.frames[t.cur]
        let drop = fr.tries - count
        if drop > 0 and drop <= t.matchers.len: t.matchers.setLen(t.matchers.len - drop)
        fr.tries = count

proc dbgLeave*() {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t == nil or t.nframes == 0: return
      let i = t.nframes - 1
      let fr = addr t.frames[i]
      if not fr.suspended:
        # (a suspended iterator is left when its loop is exited with `break`)
        t.cur = fr.prev
        dbgPos = fr.callerPos
        dec t.depth
      if fr.tries > 0 and fr.tries <= t.matchers.len:
        t.matchers.setLen(t.matchers.len - fr.tries)
      t.nslots = fr.base
      t.nframes = i

proc dbgYieldBegin*() {.gcsafe, noSideEffect, raises: [].} =
  ## An inline iterator yields: its frame steps aside while the loop body,
  ## which belongs to the caller, runs.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t == nil or t.cur < 0: return
      let fr = addr t.frames[t.cur]
      fr.suspended = true
      t.cur = fr.prev
      dec t.depth
      fr.ownPos = dbgPos
      dbgPos = fr.callerPos        # back on the `for` line

proc dbgYieldEnd*() {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t == nil: return
      for i in countdown(t.nframes - 1, 0):
        let fr = addr t.frames[i]
        if fr.suspended and fr.prev == t.cur:
          fr.suspended = false
          dbgPos = fr.ownPos
          t.cur = i
          inc t.depth
          return

proc dbgSetLocal*(idx: int, slot: DbgSlot) {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      let t = dbgThread
      if t != nil and t.cur >= 0:
        let fr = addr t.frames[t.cur]
        if fr.ext != nil: fr.ext[idx] = slot
        else: t.slots[fr.base + idx] = slot

proc dbgSetGlobal*(f: ptr FileRec, idx: int, slot: DbgSlot) {.gcsafe, noSideEffect, raises: [].} =
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      if active and not closed and idx < files[f.id].globals.len:
        files[f.id].globals[idx] = slot

template dbgLocal*(idx: int, x: untyped) =
  ## Emitted after a local variable (or parameter) comes into existence.
  when (x is openArray) or (x is varargs): dbgSetLocal(idx, dbgSlotOA(x))
  else: dbgSetLocal(idx, dbgSlotFor(addr x))

proc dbgBits*[T](dst: pointer, x: T) {.inline.} =
  copyMem(dst, unsafeAddr x, sizeof(T))

template dbgIterParam*(idx: int, x: untyped) =
  ## The parameters of an inline iterator are not variables: the compiler
  ## pastes the caller's argument in their place, so they may have no
  ## address. Seqs are tracked through their elements; of anything else the
  ## debugger keeps a bitwise snapshot (which shares the data, and is never
  ## destroyed).
  when (x is openArray) or (x is varargs) or (x is seq):
    dbgSetLocal(idx, dbgSlotOA(x))
  else:
    var nimdbgCopy {.noinit.}: array[(sizeof(typeof(x)) + 15) div 8, uint64]
    dbgBits(addr nimdbgCopy, x)
    dbgSetLocal(idx, dbgSlotFor(cast[ptr typeof(x)](addr nimdbgCopy)))

template dbgTplLocal*(slots: untyped, idx: int, x: untyped) =
  ## A variable declared inside a template.
  slots[idx] = dbgSlotFor(addr x)

template dbgGlobal*(f: ptr FileRec, idx: int, x: untyped) =
  dbgSetGlobal(f, idx, dbgSlotFor(addr x))

# Constants have no address: a copy that lives as long as the program does.
template dbgConstLocal*(idx: int, x: untyped) =
  block:
    let nimdbgCopy {.global.} = x
    dbgSetLocal(idx, dbgSlotFor(addr nimdbgCopy))

template dbgConstGlobal*(f: ptr FileRec, idx: int, x: untyped) =
  block:
    let nimdbgCopy {.global.} = x
    dbgSetGlobal(f, idx, dbgSlotFor(addr nimdbgCopy))

# ------------------------------------------------------ looking at state ----

type Level = tuple[idx: int, pos: Pos]

proc chain(t: ptr ThreadState): seq[Level] =
  ## The call stack, innermost first, with where each frame currently is.
  var i = t.cur.int
  var pos = t.pos[]
  while i >= 0:
    result.add((idx: i, pos: pos))
    pos = t.frames[i].callerPos
    i = t.frames[i].prev

proc traceOf(t: ptr ThreadState): seq[Trace] =
  for level in chain(t):
    let fr = t.frames[level.idx]
    result.add Trace(file: (if level.pos.file != nil: level.pos.file.id else: fr.file),
                     routine: fr.routine, line: abs(level.pos.line))

proc siteVids(f: FileInfo, site: int): seq[int32] =
  if site >= 0 and site < f.siteList.len: f.lists[f.siteList[site]] else: @[]

proc frameLocals(t: ptr ThreadState, frame: int): seq[DbgKid] =
  ## The locals in scope where `frame` currently is (innermost names last).
  ## A nested proc also sees the locals of the procs around it, for as long
  ## as those are still running.
  let levels = chain(t)
  var at = -1
  for i, level in levels:
    if level.idx == frame: at = i
  if at < 0: return
  let fr = t.frames[frame]
  let f = addr files[fr.file]
  proc slotOf(fr: Frame, i: int32): DbgSlot =
    if fr.ext != nil: fr.ext[i] else: t.slots[fr.base + i]
  for vid in siteVids(f[], levels[at].pos.site):
    if f.localRoutines[vid] == fr.routine:
      let slot = slotOf(fr, f.localSlots[vid])
      if slot.ops != nil: result.add DbgKid(name: f.localNames[vid], slot: slot)
    else:
      for j in at + 1 ..< levels.len:
        let outer = t.frames[levels[j].idx]
        if outer.file == fr.file and outer.routine == f.localRoutines[vid]:
          if vid in siteVids(f[], levels[j].pos.site):
            let slot = slotOf(outer, f.localSlots[vid])
            if slot.ops != nil: result.add DbgKid(name: f.localNames[vid], slot: slot)
          break
  # Inside a template: the variables the template itself declared.
  let pos = levels[at].pos
  if pos.line < 0 and pos.tpl != nil and pos.file != nil:
    let tf = addr files[pos.file.id]
    for vid in siteVids(tf[], pos.tsite):
      let slot = pos.tpl[tf.localSlots[vid]]
      if slot.ops != nil: result.add DbgKid(name: tf.localNames[vid], slot: slot)

proc envLocals(env: ptr DbgEnv): seq[DbgKid] =
  ## The locals of an async proc that is waiting.
  let f = addr files[env.file]
  for vid in siteVids(f[], env.pos.site):
    if f.localRoutines[vid] == env.routine:
      let slot = env.own[f.localSlots[vid]]
      if slot.ops != nil: result.add DbgKid(name: f.localNames[vid], slot: slot)

proc fileGlobals(file: int): seq[DbgKid] =
  for i, slot in files[file].globals:
    if slot.ops != nil:
      result.add DbgKid(name: files[file].globalNames[i], slot: slot)

proc findName(t: ptr ThreadState, frame: int, env: ptr DbgEnv, name: string,
              slot: var DbgSlot): bool =
  ## A variable as code in `frame` (or in the waiting async proc `env`) would
  ## see it: locals, then the module's globals, then other modules' globals.
  if env != nil or (t != nil and frame >= 0):
    let locals = if env != nil: envLocals(env) else: frameLocals(t, frame)
    for i in countdown(locals.high, 0):
      if cmpIgnoreStyle(locals[i].name, name) == 0:
        slot = locals[i].slot
        return true
  let own = if env != nil: env.file.int
            elif t != nil and frame >= 0: t.frames[frame].file.int else: -1
  if own >= 0:
    for k in fileGlobals(own):
      if cmpIgnoreStyle(k.name, name) == 0:
        slot = k.slot
        return true
  for fi in 0 ..< files.len:
    if fi != own:
      for k in fileGlobals(fi):
        if cmpIgnoreStyle(k.name, name) == 0:
          slot = k.slot
          return true
  false

proc lookupIn(t: ptr ThreadState, frame: int, env: ptr DbgEnv = nil): Lookup =
  result = proc(name: string, slot: var DbgSlot): bool = findName(t, frame, env, name, slot)

proc dbgAddProc*(name: string, arity: int, thunk: DbgThunk) =
  ## A module-level proc announces that expressions may call it.
  if not active: return
  acquire(lock)
  procs.add((name: name, arity: arity, thunk: thunk))
  release(lock)

proc callProgram(name: string, args: openArray[Ev], res: var Ev): int =
  for p in procs:
    if cmpIgnoreStyle(p.name, name) == 0:
      result = 2
      if p.arity == args.len and p.thunk(args, res): return 1

proc dbgArg*[T](e: Ev, tmp: var T): ptr T =
  ## A debugger value as an argument of type T, or nil if it does not fit.
  if e.kind in {evSlot, evSym} and e.slot.ops == dbgOps[T]():
    return cast[ptr T](e.slot.p)    # a variable of exactly that type
  result = addr tmp
  when T is SomeInteger:
    if e.kind != evInt: return nil
    when sizeof(T) < 8:
      if e.i < BiggestInt(low(T)) or e.i > BiggestInt(high(T)): return nil
    tmp = cast[T](e.i)
  elif T is SomeFloat:
    if e.kind == evFloat: tmp = T(e.f)
    elif e.kind == evInt: tmp = T(e.i)
    else: return nil
  elif T is bool:
    if e.kind != evBool: return nil
    tmp = e.i != 0
  elif T is char:
    if e.kind != evChar: return nil
    tmp = chr(e.i.int and 0xFF)
  elif T is string:
    if e.kind != evStr: return nil
    tmp = e.s
  elif T is enum:
    if e.kind != evSym or e.known: return nil
    var found = false
    when compiles((for v in low(T) .. high(T): discard)):
      for v in low(T) .. high(T):
        if cmpIgnoreStyle($v, e.s) == 0:
          tmp = v
          found = true
    if not found: return nil
  elif T is ref or T is ptr or T is pointer:
    if e.kind != evNil: return nil
    tmp = nil
  else:
    result = nil

template dbgRet*(res: var Ev, call: untyped) =
  ## Runs the call and hands its result to the debugger. The result is kept
  ## in memory of its own, so it can be looked into like a variable.
  when typeof(call) is void:
    call
    res = Ev(kind: evVoid)
  else:
    let nimdbgCell = createShared(typeof(call))
    nimdbgCell[] = call
    res = evLoad(dbgSlotFor(nimdbgCell))

proc interpolate(message: string, lookup: Lookup): string =
  ## A logpoint's text: {expression} parts are replaced by their values.
  var i = 0
  while i < message.len:
    if message[i] == '{':
      let close = message.find('}', i)
      if close < 0:
        result.add message[i .. ^1]
        break
      try:
        let v = evaluate(message[i + 1 ..< close], lookup, callProgram)
        result.add(if v.kind == evStr: v.s else: evShow(v))
      except CatchableError:
        result.add "{" & getCurrentExceptionMsg() & "}"
      i = close + 1
    else:
      result.add message[i]
      inc i

proc hitWanted(spec: string, hits: int): bool =
  ## Hit conditions: "5" or ">= 5", "> 5", "== 5", "% 5" (every 5th).
  var s = spec.strip()
  var op = ">="
  for candidate in [">=", "==", "<=", ">", "<", "%", "="]:
    if s.startsWith(candidate):
      op = candidate
      s = s[candidate.len .. ^1].strip()
      break
  var n = 0
  try: n = parseInt(s)
  except ValueError: return true
  case op
  of ">=": hits >= n
  of ">": hits > n
  of "==", "=": hits == n
  of "<=": hits <= n
  of "<": hits < n
  else: n > 0 and hits mod n == 0

# ============================================== Debug Adapter Protocol ====

proc snap(f: FileInfo, line: int): int =
  ## The first line at or after `line` that has a statement to stop on.
  for l in max(line, 1) ..< f.stoppable.len:
    if f.stoppable[l]: return l
  0

proc respond(req: JsonNode, body: JsonNode = newJObject(), ok = true, message = "") =
  var res = %*{"type": "response", "request_seq": req{"seq"}.getInt,
               "command": req{"command"}.getStr, "success": ok, "body": body}
  if message.len > 0: res["message"] = %message
  send(res)

proc output(text: string, category = "console") =
  event("output", %*{"category": category, "output": text})

proc findFile(path: string): int =
  for i, f in files:
    if f.path == path: return i
  for i, f in files:
    try:
      if sameFile(f.path, path): return i
    except CatchableError: discard
  -1

proc sourceJson(file: int): JsonNode =
  %*{"name": files[file].name, "path": files[file].path}

proc findThread(id: int): ptr ThreadState =
  for t in threads:
    if t.id == id: return t
  nil

proc varJson(name: string, slot: DbgSlot): JsonNode =
  var reference = 0
  if slot.ops.kids != nil:
    handles.add Handle(kind: hkValue, slot: slot)
    reference = handles.len
  %*{"name": name, "value": show(slot), "type": $slot.ops.typ,
     "variablesReference": reference}

proc place(file: int, bp: var Bp): JsonNode =
  ## Puts a breakpoint on its line (the next line with a statement).
  let line = files[file].snap(bp.wanted)
  if line > 0:
    bp.line = line
    files[file].bps.add bp
    recs[file].flags[line] = 1
    %*{"id": bp.id, "verified": true, "line": line}
  else:
    %*{"id": bp.id, "verified": false, "line": bp.wanted, "message":
       "no statement to stop on at or after this line"}

proc breakpointHit(t: ptr ThreadState, pos: Pos): bool =
  ## The thread is on a line with breakpoints: does one of them stop it?
  let f = addr files[pos.file.id]
  var lookup: Lookup
  for bp in f.bps.mitems:
    if bp.line != abs(pos.line): continue
    if lookup == nil: lookup = lookupIn(t, t.cur)
    if bp.cond.len > 0:
      try:
        if not evaluateBool(bp.cond, lookup, callProgram): continue
      except CatchableError:
        output("nimdbg: condition `" & bp.cond & "` at " & f.name & ":" & $bp.line &
               ": " & getCurrentExceptionMsg() & "\n")
        return true
    inc bp.hits
    if bp.hit.len > 0 and not hitWanted(bp.hit, bp.hits): continue
    if bp.log.len > 0:
      output(interpolate(bp.log, lookup) & "\n")
      continue
    result = true

proc resume() =
  handles.setLen(0)   # addresses are only good while stopped
  awaiting.setLen(0)
  for t in threads: t.post.setLen(0)
  worldStopped = false
  disarm(armStopped)
  rearm()
  broadcast(resumed)

proc park() =
  inc parked
  while worldStopped: wait(resumed, lock)
  dec parked

proc stopWorld(t: ptr ThreadState, reason: string, text = "") =
  ## Called with the lock held: stops every thread, reports, and waits here
  ## until the user continues.
  worldStopped = true
  arm(armStopped)
  stoppedThread = t.id
  stopText = text
  t.mode = mRun
  t.entryStop = false
  t.awaitStep = nil
  try: flushFile(stdout)
  except CatchableError: discard
  # Give the other threads a moment to reach their next statement and park.
  var waited = 0
  while parked < threads.len - 1 and waited < 10:
    release(lock)
    sleep(1)
    acquire(lock)
    inc waited
  var body = %*{"reason": reason, "threadId": t.id, "allThreadsStopped": true}
  if text.len > 0:
    body["text"] = %text
    body["description"] = %("Paused on exception")
  event("stopped", body)
  while worldStopped: wait(resumed, lock)

proc dbgCheck*() {.gcsafe, noSideEffect, raises: [].} =
  ## Called by a hook when the debugger may want to stop the program here.
  {.cast(noSideEffect).}:
    {.cast(gcsafe).}:
      if isService or inCheck or not active: return
      let t = dbgThread
      if t == nil or t.cur < 0: return
      inCheck = true
      acquire(lock)
      try:
        if worldStopped: park()
        if not closed:
          var reason = ""
          if pauseReq:
            pauseReq = false
            reason = "pause"
          else:
            case t.mode
            of mRun: discard
            of mStepInto: reason = if t.entryStop: "entry" else: "step"
            of mStepOver:
              # ("next" does not wander into the lines of a template, unless
              # that is where it started)
              if t.awaitStep == nil and t.depth <= t.stepDepth and
                 (dbgPos.line > 0 or t.stepFromTpl): reason = "step"
            of mStepOut:
              if t.depth < t.stepDepth: reason = "step"
          let pos = dbgPos
          if pos.file.flags[abs(pos.line)] != 0 and breakpointHit(t, pos) and reason.len == 0:
            reason = "breakpoint"
          if reason.len > 0: stopWorld(t, reason)
      except Exception: discard
      release(lock)
      inCheck = false

# ------------------------------------------------------------ exceptions ----

proc describe(e: ref Exception): string = $e.name & ": " & e.msg

proc willBeCaught(t: ptr ThreadState, e: ref Exception): bool =
  ## Is the thread inside a try statement with an except branch for `e`?
  ## Async procs count too: their exceptions end up in a future.
  for m in t.matchers:
    if m == nil or m(e): return true
  for level in chain(t):
    if t.frames[level.idx].ext != nil: return true

proc onRaise(e: ref Exception): bool {.nimcall, gcsafe.} =
  ## Runs whenever the program raises.
  result = true
  {.cast(gcsafe).}:
    if isService or inCheck or not active or closed: return
    let t = dbgThread
    if t == nil or t.cur < 0: return
    # `raise` without an argument passes on the exception being handled.
    let again = cast[pointer](getCurrentException()) == cast[pointer](e)
    inCheck = true
    try:
      if not again:
        t.raised = traceOf(t)
        t.reported = false
        # No try around it in the program's own code: nothing will catch it,
        # so stop now, while the stack and its variables are still there.
        let doomed = breakUncaught and not willBeCaught(t, e)
        if breakRaised or doomed:
          acquire(lock)
          try:
            if worldStopped: park()
            if not closed:
              stopName = $e.name
              stopUnhandled = doomed
              t.reported = doomed
              stopWorld(t, "exception", describe(e))
          finally: release(lock)
    except Exception: discard
    inCheck = false

const gotoExceptions = compileOption("exceptions", "goto")
when gotoExceptions:
  proc nimErrorFlag(): ptr bool {.importc: "nimErrorFlag", nodecl.}

proc onUnhandled(e: ref Exception) {.nimcall, tags: [], gcsafe, raises: [].} =
  ## Nobody caught it: the program is about to die. The stack has already
  ## unwound, so what is shown is where it was raised, without variables.
  {.cast(gcsafe).}:
    {.cast(tags: []).}:
      if isService or not active or closed: return
      let t = dbgThread
      if t == nil: return
      inCheck = true
      # The program is in "an exception is travelling" mode, in which every
      # call returns at once: switch that off while the debugger works.
      when gotoExceptions:
        let errorFlag = nimErrorFlag()
        let wasError = errorFlag[]
        errorFlag[] = false
      try:
        var trace = "Traceback (most recent call last, from nimdbg)\n"
        acquire(lock)
        try:
          for i in countdown(t.raised.high, 0):
            let tr = t.raised[i]
            trace.add files[tr.file].name & "(" & $tr.line & ") " &
                      files[tr.file].routines[tr.routine] & "\n"
          if breakUncaught and not closed and not t.reported:
            if worldStopped: park()
            t.post = t.raised
            stopName = $e.name
            stopUnhandled = true
            stopWorld(t, "exception", describe(e))
        finally: release(lock)
        flushFile(stdout)
        stderr.write trace
      except Exception: discard
      when gotoExceptions: errorFlag[] = wasError
      inCheck = false

# -------------------------------------------------------------- requests ----

proc frameOf(id: int): tuple[t: ptr ThreadState, frame: int] =
  ## What a frameId refers to; frame -1 when it has no variables.
  result.t = findThread(id div frameIdSpan)
  result.frame = id mod frameIdSpan
  if result.t == nil or result.t.post.len > 0 or result.frame >= result.t.nframes:
    result.frame = -1

proc setBreakpoints(args: JsonNode): JsonNode =
  result = newJArray()
  let path = args{"source", "path"}.getStr
  let fi = findFile(path)
  var kept: seq[tuple[path: string, bp: Bp]]
  for p in pending:
    if p.path != path: kept.add p
  pending = kept
  if fi >= 0:
    for bp in files[fi].bps: recs[fi].flags[bp.line] = 0
    files[fi].bps.setLen(0)
  for item in args{"breakpoints"}.getElems:
    inc nextBpId
    var bp = Bp(id: nextBpId, wanted: item{"line"}.getInt,
                cond: item{"condition"}.getStr.strip(),
                hit: item{"hitCondition"}.getStr.strip(),
                log: item{"logMessage"}.getStr)
    if fi < 0:
      # Maybe a module that has not been imported yet: remember it.
      pending.add((path: path, bp: bp))
      result.add %*{"id": bp.id, "verified": false, "line": bp.wanted, "message":
        "not (yet) part of the running program"}
    else:
      result.add place(fi, bp)

proc stackTrace(args: JsonNode): JsonNode =
  var frames = newJArray()
  let t = findThread(args{"threadId"}.getInt(stoppedThread))
  if t != nil and worldStopped:
    if t.post.len > 0:
      for i, tr in t.post:
        frames.add %*{"id": t.id * frameIdSpan + frameIdSpan - 1 - i,
                      "name": files[tr.file].routines[tr.routine],
                      "line": max(tr.line.int, 1), "column": 1,
                      "source": sourceJson(tr.file)}
    else:
      for level in chain(t):
        let fr = t.frames[level.idx]
        let file = if level.pos.file != nil: level.pos.file.id else: fr.file
        frames.add %*{"id": t.id * frameIdSpan + level.idx,
                      "name": files[fr.file].routines[fr.routine],
                      "line": max(abs(level.pos.line).int, 1), "column": 1,
                      "source": sourceJson(file)}
        if fr.ext != nil and fr.env != nil:
          # An async proc: under it, the procs that are waiting for it.
          acquire(envLock)
          var env = fr.env.parent
          var id = fr.env.parentId
          var shown = 0
          while env != nil and cast[pointer](env) in liveEnvs and env.id == id and shown < 64:
            var at = awaiting.find(env)
            if at < 0:
              awaiting.add env
              at = awaiting.high
            frames.add %*{"id": t.id * frameIdSpan + awaitingIds + at,
                          "name": files[env.file].routines[env.routine] & " (awaiting)",
                          "line": max(abs(env.pos.line).int, 1), "column": 1,
                          "source": sourceJson(env.file)}
            id = env.parentId
            env = env.parent
            inc shown
          release(envLock)
  let total = frames.len
  let start = args{"startFrame"}.getInt
  let levels = args{"levels"}.getInt
  if start > 0 or (levels > 0 and levels < total):
    var part = newJArray()
    for i in start ..< (if levels > 0: min(total, start + levels) else: total):
      part.add frames[i]
    frames = part
  %*{"stackFrames": frames, "totalFrames": total}

proc scopes(args: JsonNode): JsonNode =
  var list = newJArray()
  let id = args{"frameId"}.getInt
  let (t, frame) = frameOf(id)
  if t != nil and worldStopped:
    var file = -1
    let waiting = id mod frameIdSpan - awaitingIds
    if waiting >= 0 and waiting < awaiting.len:
      file = awaiting[waiting].file
      handles.add Handle(kind: hkAwaiting, env: awaiting[waiting])
      list.add %*{"name": "Locals", "variablesReference": handles.len, "expensive": false}
    elif frame >= 0:
      file = t.frames[frame].file
      handles.add Handle(kind: hkLocals, thread: t, frame: frame)
      list.add %*{"name": "Locals", "variablesReference": handles.len, "expensive": false}
    else:
      let i = frameIdSpan - 1 - id mod frameIdSpan
      if i >= 0 and i < t.post.len: file = t.post[i].file
    if file >= 0:
      handles.add Handle(kind: hkGlobals, file: file)
      list.add %*{"name": "Globals (" & files[file].name & ")",
                  "variablesReference": handles.len, "expensive": false}
  %*{"scopes": list}

proc variables(args: JsonNode): JsonNode =
  var list = newJArray()
  let which = args{"variablesReference"}.getInt
  if worldStopped and which >= 1 and which <= handles.len:
    let h = handles[which - 1]
    let kids =
      case h.kind
      of hkLocals: (if h.thread != nil: frameLocals(h.thread, h.frame) else: @[])
      of hkGlobals: fileGlobals(h.file)
      of hkAwaiting: envLocals(h.env)
      of hkValue: kidsOf(h.slot)
    # Show each name once: an inner variable hides an outer one.
    for i, k in kids:
      var hidden = false
      if h.kind != hkValue:
        for j in i + 1 ..< kids.len:
          if kids[j].name == k.name: hidden = true
      if not hidden: list.add varJson(k.name, k.slot)
  %*{"variables": list}

proc evaluateRequest(req, args: JsonNode) =
  if not worldStopped:
    respond(req, ok = false, message = "the program is running")
    return
  var t: ptr ThreadState
  var frame = -1
  var env: ptr DbgEnv
  if args{"frameId"} != nil:
    (t, frame) = frameOf(args{"frameId"}.getInt)
    let waiting = args{"frameId"}.getInt mod frameIdSpan - awaitingIds
    if waiting >= 0 and waiting < awaiting.len:
      env = awaiting[waiting]
      frame = -1
  else:
    t = findThread(stoppedThread)
    if t != nil and t.post.len == 0: frame = t.cur
  try:
    let v = evaluate(args{"expression"}.getStr, lookupIn(t, frame, env), callProgram)
    var reference = 0
    if v.kind == evSlot and v.slot.ops.kids != nil:
      handles.add Handle(kind: hkValue, slot: v.slot)
      reference = handles.len
    respond(req, %*{"result": evShow(v), "type": evType(v), "variablesReference": reference})
  except Exception:
    respond(req, ok = false, message = getCurrentExceptionMsg())

proc step(req, args: JsonNode, mode: Mode) =
  if worldStopped:
    let t = findThread(args{"threadId"}.getInt(stoppedThread))
    for other in threads: other.mode = mRun
    if t != nil and t.post.len == 0:
      t.mode = mode
      t.stepDepth = t.depth
      t.awaitStep = nil
      t.stepFromTpl = t.pos.line < 0
    respond(req)
    event("continued", %*{"threadId": args{"threadId"}.getInt(stoppedThread),
                          "allThreadsContinued": true})
    resume()
  else: respond(req)

proc handle(req: JsonNode) =
  let args = req{"arguments"}
  case req{"command"}.getStr
  of "launch":
    stopOnEntry = args{"stopOnEntry"}.getBool(true)
    respond(req)
    event("initialized")
  of "setBreakpoints":
    respond(req, %*{"breakpoints": setBreakpoints(args)})
  of "setExceptionBreakpoints":
    breakRaised = false
    breakUncaught = false
    for f in args{"filters"}.getElems:
      if f.getStr == "raised": breakRaised = true
      if f.getStr == "uncaught": breakUncaught = true
    respond(req)
  of "configurationDone":
    respond(req)
    configured = true
    broadcast(resumed)
  of "threads":
    var list = newJArray()
    for t in threads:
      list.add %*{"id": t.id, "name": (if t.id == 1: "main" else: "thread " & $t.id)}
    respond(req, %*{"threads": list})
  of "loadedSources":
    var list = newJArray()
    for i in 0 ..< files.len: list.add sourceJson(i)
    respond(req, %*{"sources": list})
  of "stackTrace": respond(req, stackTrace(args))
  of "scopes": respond(req, scopes(args))
  of "variables": respond(req, variables(args))
  of "evaluate": evaluateRequest(req, args)
  of "exceptionInfo":
    respond(req, %*{"exceptionId": stopName, "description": stopText,
                    "breakMode": (if stopUnhandled: "unhandled" else: "always")})
  of "continue":
    respond(req, %*{"allThreadsContinued": true})
    if worldStopped:
      for t in threads: t.mode = mRun
      resume()
  of "next": step(req, args, mStepOver)
  of "stepIn": step(req, args, mStepInto)
  of "stepOut": step(req, args, mStepOut)
  of "pause":
    if not worldStopped:
      pauseReq = true
      pauseThread = args{"threadId"}.getInt(1)
      rearm()
    respond(req)
  of "disconnect", "terminate":
    respond(req)
    closed = true
    try: flushFile(stdout)
    except CatchableError: discard
    exitNow(0)
  else:
    respond(req)

proc softPause() =
  ## Pause was asked for, but no thread came by a statement: they are all
  ## blocked (sleeping, reading, waiting) or deep in library code. Stop the
  ## world as it stands; a thread that wakes up parks at its next statement.
  acquire(lock)
  if pauseReq and not worldStopped and not closed:
    pauseReq = false
    worldStopped = true
    arm(armStopped)
    rearm()
    var t = findThread(pauseThread)
    if t == nil: t = threads[0]
    stoppedThread = t.id
    stopText = ""
    try: event("stopped", %*{"reason": "pause", "threadId": t.id, "allThreadsStopped": true})
    except CatchableError: discard
  release(lock)

proc serve() {.thread.} =
  ## The service thread: answers the front end for the whole life of the
  ## program, whether it is running or stopped.
  isService = true
  {.cast(gcsafe).}:
    while true:
      if pauseReq and not hasInput(inFd, 200):
        softPause()
        continue
      var req: JsonNode
      try: req = readMessage(inFd)
      except CatchableError: req = nil
      if req.isNil:
        if closed: return
        exitNow(0)    # the front end went away: nothing left to debug for
      acquire(lock)
      if not closed:
        try: handle(req)
        except CatchableError:
          try: respond(req, ok = false, message = getCurrentExceptionMsg())
          except CatchableError: discard
      release(lock)

proc dbgFinish*() =
  ## The program is over. Called as the main module's last statement, and as
  ## an exit handler for programs that end through `quit` or an exception.
  if closed or not active: return
  inCheck = true
  when gotoExceptions: nimErrorFlag()[] = false   # set after an unhandled exception
  acquire(lock)
  closed = true
  disarm(armStep or armStopped)
  try: event("terminated")
  except CatchableError: discard
  release(lock)

proc boot() =
  ## Connects to the front end, if the program was started by nimdbg.
  let outPath = getEnv("NIMDBG_DAP_OUT")
  let inPath = getEnv("NIMDBG_DAP_IN")
  if outPath.len == 0 or inPath.len == 0: return   # run as a normal program
  let conn = acceptSession(inPath, outPath)
  if not conn.ok: return
  inFd = conn.inFd
  outFd = conn.outFd
  initLock(lock)
  initLock(envLock)
  initCond(resumed)
  let main = newThread()
  main.id = nextThreadId
  inc nextThreadId
  threads.add main
  active = true
  globalRaiseHook = onRaise
  unhandledExceptionHook = onUnhandled
  createThread(service, serve)
  acquire(lock)
  while not configured: wait(resumed, lock)   # launch + breakpoints arrive here
  release(lock)
  addExitProc(dbgFinish)

var booted = false

proc dbgRegister*(path: string, isMain: bool, lines: openArray[int],
                  localNames: openArray[string], localSlots: openArray[int],
                  localRoutines: openArray[int], lists: openArray[int],
                  siteList: openArray[int], routines: openArray[string],
                  globalNames: openArray[string]): ptr FileRec =
  ## First thing every instrumented module runs: describes itself.
  ## Every list ends with one dummy element (so none is ever an empty literal);
  ## `lists` holds the "locals in scope" lists back to back, each ended by -1.
  if not booted:
    booted = true
    boot()
  var f = FileInfo(path: path, name: path.extractFilename,
                   localNames: localNames[0 ..< localNames.high],
                   routines: routines[0 ..< routines.high],
                   globalNames: globalNames[0 ..< globalNames.high])
  var maxLine = 0
  for l in lines: maxLine = max(maxLine, l)
  f.stoppable = newSeq[bool](maxLine + 2)
  for l in lines: f.stoppable[l] = true
  f.stoppable[0] = false
  for i in 0 ..< localSlots.high: f.localSlots.add localSlots[i].int32
  for i in 0 ..< localRoutines.high: f.localRoutines.add localRoutines[i].int32
  for i in 0 ..< siteList.high: f.siteList.add siteList[i].int32
  var current: seq[int32]
  for i in 0 ..< lists.high:
    if lists[i] < 0:
      f.lists.add current
      current = @[]
    else:
      current.add lists[i].int32
  f.globals = newSeq[DbgSlot](f.globalNames.len)
  result = createShared(FileRec)
  result.flags = cast[ptr UncheckedArray[uint8]](allocShared0(maxLine + 2))
  if not active:
    result.id = files.len.int32
    files.add f
    recs.add result
    return
  inCheck = true
  acquire(lock)
  result.id = files.len.int32
  files.add f
  recs.add result
  let id = files.high
  # Breakpoints that were set before this module was loaded.
  var kept: seq[tuple[path: string, bp: Bp]]
  for p in pending.mitems:
    var ours = p.path == path
    if not ours:
      try: ours = sameFile(p.path, path)
      except CatchableError: discard
    if ours: event("breakpoint", %*{"reason": "changed", "breakpoint": place(id, p.bp)})
    else: kept.add p
  pending = kept
  event("loadedSource", %*{"reason": "new", "source": sourceJson(id)})
  if isMain and stopOnEntry:
    threads[0].mode = mStepInto
    threads[0].entryStop = true
    rearm()
  release(lock)
  inCheck = false
