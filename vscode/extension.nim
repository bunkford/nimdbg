## The VS Code side of nimdbg, written in Nim and compiled to JavaScript
## (`nim js`). It does two things:
##
##   * the first time a debug session starts, it compiles the debugger from
##     the Nim sources shipped inside the extension (`src/`), using the user's
##     own Nim compiler; the result is kept in the extension's storage folder;
##   * it tells VS Code to use that program (`nimdbg dap`) as the debug adapter.
##
## Shipping sources instead of a binary keeps the .vsix platform-independent.

import std/jsffi

proc require(name: cstring): JsObject {.importjs: "require(#)".}
proc newPromise(executor: proc(resolve, reject: proc(value: JsObject))): JsObject
  {.importjs: "new Promise(#)".}
proc resolved(value: JsObject): JsObject {.importjs: "Promise.resolve(#)".}
proc newExecutable(vscode: JsObject, command: cstring, args: seq[cstring]): JsObject
  {.importjs: "new #.DebugAdapterExecutable(#, #)".}
proc newError(message: cstring): JsObject {.importjs: "new Error(#)".}

var module {.importc, nodecl.}: JsObject
var process {.importc, nodecl.}: JsObject

let
  vscode = require("vscode")
  childProcess = require("child_process")
  fs = require("fs")
  path = require("path")

proc ensureBuilt(context: JsObject): JsObject =
  ## A promise for the path of the compiled debugger, building it if needed.
  let version = context.extension.packageJSON.version.to(cstring)
  let storage = context.globalStorageUri.fsPath.to(cstring)
  let exe = if process.platform.to(cstring) == cstring"win32": ".exe" else: ""
  let binary = path.join(storage, cstring("nimdbg-" & $version & exe)).to(cstring)
  if fs.existsSync(binary).to(bool):
    return resolved(binary.toJs)

  let nim = vscode.workspace.getConfiguration("nimdbg").get("nimPath", cstring"nim").to(cstring)
  let source = path.join(context.extensionPath, cstring"src", cstring"nimdbg.nim").to(cstring)
  let options = newJsObject()
  options.location = vscode.ProgressLocation.Notification
  options.title = cstring"nimdbg: building the debugger (first use only)…"

  result = newPromise(proc(resolve, reject: proc(value: JsObject)) =
    discard fs.mkdirSync(storage, JsObject{recursive: true})
    discard vscode.window.withProgress(options, proc(): JsObject =
      newPromise(proc(done, failed: proc(value: JsObject)) =
        let args = @[cstring"c", cstring"-d:release", cstring"--hints:off",
                     cstring("-o:" & $binary), source]
        discard childProcess.execFile(nim, args,
          proc(error, stdout, stderr: JsObject) =
            if error.isNull or error.isUndefined:
              resolve(binary.toJs)
            else:
              let message = cstring("nimdbg could not be built. Is Nim installed and on the " &
                "PATH (or set in the nimdbg.nimPath setting)?\n" & $stderr.to(cstring))
              discard vscode.window.showErrorMessage(message)
              reject(newError(message))
            done(jsNull)))))

proc activate(context: JsObject) =
  # Which program is the debug adapter?
  let factory = newJsObject()
  factory.createDebugAdapterDescriptor = proc(session: JsObject): JsObject =
    ensureBuilt(context).then(proc(binary: JsObject): JsObject =
      newExecutable(vscode, binary.to(cstring), @[cstring"dap"]))
  discard context.subscriptions.push(
    vscode.debug.registerDebugAdapterDescriptorFactory(cstring"nimdbg", factory))

  # F5 on a Nim file with no launch.json: debug that file.
  let provider = newJsObject()
  provider.resolveDebugConfiguration = proc(folder, config: JsObject): JsObject =
    if config["type"].isUndefined and config["request"].isUndefined:
      let editor = vscode.window.activeTextEditor
      if not editor.isUndefined and editor.document.languageId.to(cstring) == cstring"nim":
        config["type"] = cstring"nimdbg"
        config["name"] = cstring"nimdbg: debug current Nim file"
        config["request"] = cstring"launch"
        config["program"] = cstring"${file}"
        config["cwd"] = cstring"${fileDirname}"
        config["stopOnEntry"] = true
    config
  discard context.subscriptions.push(
    vscode.debug.registerDebugConfigurationProvider(cstring"nimdbg", provider))

proc deactivate() = discard

module.exports.activate = activate
module.exports.deactivate = deactivate
