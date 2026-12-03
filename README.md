# nimdbg

A source-level debugger for [Nim](https://nim-lang.org), written in Nim.

- Breakpoints, step over / into / out, pause, and continue.
- Conditional breakpoints, hit counts and logpoints.
- Expressions in Watch, hover and the debug console: `total * 2 > limit`,
  `shape.tags[0] & "!"`, `color == blue and i in seen`, and calls to your
  own procs: `area(shape, 2.0)`, `shape.describe`.
- Stops on exceptions: where they are raised, or when nobody catches them.
- Works across the modules of your project, not just the main file.
- Works across threads: every thread has its own call stack.
- Call stack with the local variables of every frame: procs, iterators,
  async procs, closures and the variables they captured, templates.
- Variables shown under their Nim names, and expandable: seqs, arrays,
  objects, tuples, refs and tables open into their parts.
- Fast: a program under the debugger runs faster than an ordinary
  `nim c` debug build (see [Speed](#speed)).
- Two front ends: **VS Code / code-server**, and a **terminal UI**.
- The only requirement is the Nim compiler (2.0 or later). No gdb, no lldb.

Developed and tested on Linux and Windows (10 or later). macOS should work
(it uses only POSIX calls) but is untested.

## Install

### VS Code / code-server

Install the `.vsix` ("Extensions: Install from VSIX…", or
`code --install-extension nimdbg-0.5.0.vsix`).

The package contains Nim source, not a binary. The first time you start a
debug session, the extension compiles the debugger with your own `nim`, which
takes a few seconds. If `nim` is not on the editor's `PATH`, set
`nimdbg.nimPath`.

### Command line

```
git clone https://github.com/bunkford/nimdbg && cd nimdbg
nim c -d:release -o:bin/nimdbg src/nimdbg.nim
```

Put `bin/nimdbg` (`bin\nimdbg.exe` on Windows) on your `PATH`. Keep the `src` folder where it is: the
debugger compiles those files into the programs it debugs.

## Use

### In the editor

Open a `.nim` file, set breakpoints in the gutter, and press F5. Without a
`launch.json` the current file is debugged. To customise:

```json
{
  "name": "nimdbg: debug current Nim file",
  "type": "nimdbg",
  "request": "launch",
  "program": "${file}",
  "cwd": "${fileDirname}",
  "args": [],
  "stopOnEntry": true,
  "console": "internalConsole",
  "nimFlags": []
}
```

| Setting | Meaning |
|---|---|
| `program` | The `.nim` file to debug. |
| `args` | Command-line arguments for the program. |
| `cwd` | Folder the program runs in. Default: the file's folder. |
| `stopOnEntry` | Stop on the first statement of the main module. Default: `true`. |
| `console` | `internalConsole` shows output in the Debug Console. `integratedTerminal` runs the program in a terminal, for programs that read the keyboard or draw full-screen. |
| `nimFlags` | Extra compiler flags, such as `["-d:release"]`. |
| `alsoDebug` | Source folders outside the project whose modules should be debuggable too: a package's folder, a vendored library. An `import pkg/module` is looked up as `<folder>/pkg/module.nim`. On the command line: the `NIMDBG_ALSO` environment variable, folders separated by `:` (`;` on Windows). |

Right-click the gutter for a conditional breakpoint (an expression), a hit
count (`5`, `>= 5`, `== 5`, `% 5` for every fifth pass) or a logpoint (a
message; `{expression}` parts are replaced by their values). The Breakpoints
view has two exception switches: *All exceptions* and *Unhandled exceptions*.

### Expressions

Watch, hover, the debug console, conditions and logpoints understand:

| | |
|---|---|
| Variables and paths | `total`, `shape.tags[0]`, `table["key"]`, `node.next.value` (refs are followed) |
| Literals | `42`, `1.5`, `"text"`, `'c'`, `true`, `nil`, and enum values by name |
| Arithmetic | `+ - * / div mod shl shr`, unary `-` |
| Comparison | `== != < <= > >=`, `in`, `notin` |
| Logic | `and or xor not` (`and` / `or` short-circuit, so `p != nil and p.x > 0` is safe) |
| Strings | `&`, `$x` |
| Built-ins | `len high low abs min max ord contains startsWith endsWith isNil` |
| Your procs | `area(shape, 2.0)`, `shape.area(2.0)`, `makeShape("hex", 6).sides` |

The expression is interpreted by the debugger, not compiled by Nim. It can
call the module-level procs and funcs of the instrumented modules, as long
as they are not generic and take no `var` parameters. Arguments are passed as
they are: a number for a number, a string for a string, an enum value by
name, and for anything else a variable (or call result) of exactly the
parameter's type. The call really runs in your program, side effects
included; a proc that never returns will hang the debugger.

### In the terminal

```
nimdbg app.nim              # stop on the first statement
nimdbg app.nim 42           # run to line 42, then stop
nimdbg app.nim -- a b c     # pass arguments to the program
```

| Key | Action |
|---|---|
| `n` | next line (step over) |
| `s` | step into |
| `o` | step out |
| `c` | continue |
| `p` or Ctrl-C | pause a running program |
| `↑` `↓` PgUp PgDn | move the cursor |
| `b` | toggle a breakpoint on the cursor line |
| `B` | breakpoint with a condition on the cursor line |
| `e` | evaluate an expression |
| `w` / `x` | add a watch / remove the selected watch |
| `t` | show the next thread |
| `u` / `d` | select the caller / callee frame |
| `f` | show the next source file of the program |
| Tab | switch between the source and the variables |
| Enter | expand or collapse the selected variable |
| `q` | quit |

Extra compiler flags go in the `NIMDBG_NIMFLAGS` environment variable. The
project's `nim.cfg` / `config.nims` and the main file's own `app.nims` /
`app.nim.cfg` apply as usual.

For a program that needs the terminal to itself, use two terminals:

```
nimdbg serve app.nim        # terminal 1: the program runs here
nimdbg attach               # terminal 2: the debugger UI
```

## How it works

Nim has no debug information of its own that maps cleanly back to Nim
variables, so nimdbg does not inspect the compiled program from outside.
It recompiles the program with the debugger woven in:

1. `nimdbg` generates a two-line wrapper module that calls the `debugFile`
   macro on your source file.
2. The macro (`src/nimdbg_instrument.nim`) parses the file and inserts
   - a hook before every statement: it notes the position in a thread-local
     and tests one global flag and one byte of a per-file breakpoint table,
   - enter / leave calls around every proc and iterator body (the call
     stack); async procs and closure iterators step off the stack at every
     `await` / `yield` and back on when resumed,
   - a note around every `try … except`, so an exception that nothing will
     catch is recognised at the `raise`,
   - a registration after every `var`, `let`, `const`, parameter and loop
     variable (where the value lives and how to print its type).

   Imports of other modules in your project are redirected to instrumented
   copies, built the same way. Your files are never modified.
3. The program is linked with a small run-time (`src/nimdbg_runtime.nim`).
   It starts one extra thread, which speaks the
   [Debug Adapter Protocol](https://microsoft.github.io/debug-adapter-protocol/)
   over two named pipes (FIFOs on Linux and macOS, `\\.\pipe\…` pipes on
   Windows) for the whole life of the program. When a thread
   stops, the others park at their next statement.
4. `nimdbg` is the other end of those pipes: `nimdbg dap` relays to VS Code,
   and the terminal UI is a client of the same protocol.

A program built this way behaves normally when it is not started by nimdbg.

## Speed

The hook in front of each statement is a handful of inlined instructions, and
the instrumented program is built with `--opt:speed` and without Nim's own
stack-trace bookkeeping (nimdbg keeps the call stack itself). A loop-heavy
benchmark on a Raspberry Pi, running under the debugger with no breakpoint
in the way:

| Build | Time |
|---|---|
| `nim c -d:release` | 142 ms |
| under nimdbg | 458 ms |
| `nim c` (ordinary debug build) | 1095 ms |

Run-time checks (bounds, overflow, nil) stay on. While you are stepping, or
when a line has a breakpoint whose condition is false, every pass goes
through the debugger and is slower.

## Limits

What is left follows from how nimdbg works:

- **Only instrumented code can be stepped through**: your project, plus the
  folders in `alsoDebug`. Everything else (the standard library, other
  packages) runs at full speed, and "step into" steps over calls into it.
  The standard library itself is not meant to be listed in `alsoDebug`.
- **Macros are not stepped through**: they run at compile time. The code
  they generate runs without hooks. Expression templates have no statements
  to stop on; `{.dirty.}` templates are left as they are.
- **A closure shows the outer variables it uses.** The others no longer
  exist once the enclosing proc has returned.
- **"Unhandled" is judged from the instrumented code.** When an exception is
  raised and no `try … except` of yours around it catches that type, nimdbg
  stops right there, with all variables. If library code up the stack would
  have caught it, that stop was not needed: just continue.
- **Async stacks** show the chain of procs awaiting each other (`fetch`,
  then `total (awaiting)`, …) when a proc awaits a call directly; a future
  that was stored and awaited later, or awaited through a combinator, is not
  linked. Tested with `std/asyncdispatch`.
- **Pausing a busy or blocked program** shows the stack as of the last
  statement of your own code that ran.
- **Expressions call only simple procs** (see [Expressions](#expressions)).
- **Threads are required**: the program is built with `--threads:on`.

## Development

```
nimble test     # builds bin/nimdbg and runs tests/test_dap.nim
nimble vsix     # builds nimdbg-<version>.vsix
bin/nimdbg install-vscode   # builds the .vsix and installs it
```

| Path | What it is |
|---|---|
| `src/nimdbg.nim` | Command-line tool: build step, VS Code adapter, packaging. |
| `src/nimdbg_instrument.nim` | The `debugFile` macro. |
| `src/nimdbg_runtime.nim` | Linked into the debugged program. |
| `src/nimdbg_values.nim` | How values are printed, expanded and read. |
| `src/nimdbg_eval.nim` | The expression evaluator. |
| `src/nimdbg_tui.nim` | Terminal UI. |
| `src/nimdbg_dapio.nim` | Protocol framing and the named-pipe session. |
| `src/nimdbg_sys.nim` | Pipe reads, writes and waiting, for POSIX and Windows. |
| `src/nimdbg_child.nim` | Starting the program and reporting how it ended. |
| `src/nimdbg_zip.nim` | Minimal ZIP writer used to build the `.vsix`. |
| `vscode/extension.nim` | Extension glue, compiled to JavaScript with `nim js`. |
| `vscode/package.json` | Extension manifest. The version here is the version of the `.vsix`. |
| `tests/` | Sample programs and a protocol-level test (`nimble test`). |

Before publishing the extension, set `publisher` in `vscode/package.json`
to your own publisher ID.

## License

MIT
