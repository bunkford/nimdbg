# Package

version       = "0.5.0"
author        = "the nimdbg authors"
description   = "A source-level debugger for Nim, written in Nim: terminal UI and VS Code adapter"
license       = "MIT"
srcDir        = "src"
bin           = @["nimdbg"]
binDir        = "bin"
installExt    = @["nim"]   # the debugger compiles these into the programs it debugs

# Dependencies

requires "nim >= 2.0.0"

# Tasks

task test, "Run the end-to-end test":
  exec "nim c --hints:off -o:bin/nimdbg src/nimdbg.nim"
  exec "nim c --hints:off -r tests/test_dap.nim"

task vsix, "Build the VS Code extension package":
  exec "nim c --hints:off -o:bin/nimdbg src/nimdbg.nim"
  exec (when defined(windows): r"bin\nimdbg.exe" else: "bin/nimdbg") & " package"
