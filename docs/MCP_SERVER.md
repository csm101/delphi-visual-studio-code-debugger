# Delphi Win64 Debugger — MCP Server

`DelphiDebuggerMcp.exe` exposes the debugger as a set of **semantic MCP tools** so
an autonomous agent (Claude Code) can drive it without touching the Debug Adapter
Protocol. It is a second frontend over the same engine as the VS Code DAP adapter:

```
                 TDebugSession  (DebugSession.pas — JSON-free core facade)
                 owns: IDebugTarget engine + symbols + source + state machine
                  │                                   │
        TDapServer (VS Code, DAP)          TMcpServer (agent, JSON-RPC/MCP)
```

The MCP server speaks **JSON-RPC 2.0 over stdio, newline-delimited** (the MCP
stdio transport — one compact JSON message per line). `stdout` carries only
protocol traffic; diagnostics go to `%TEMP%\mcp_adapter.log`.

## Build

```bat
call scripts\build_mcp.bat
```

Output: `MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe`.
(The full test pipeline `DebuggerTests\build_and_run.bat` also builds it.)

The compiler options are in `MCPDebugger\DelphiDebuggerMcp.cfg`, beside the
`.dpr`: range and overflow checking on (`-$R+ -$Q+`), as in the DAP adapter and
the test runner, so the two front ends raise in the same places
(`DAP_DEBUGGER_ARCHITECTURE.md`, "Build switches, and where an exception
goes"), and `-GD` for a detailed `.map`.

## Distribution: one release, three channels

The server is registered under the name **`delphi-debugger`** everywhere (the
earlier name `delphi-win64-debugger` is removed wherever a registration step
finds it).

- **The Marketplace extension** (`mca-software.delphi-debugger`) bundles
  `DelphiDebuggerMcp.exe` next to the adapter. On activation the extension
  registers it with VS Code's own MCP registry through
  `vscode.lm.registerMcpServerDefinitionProvider` (VS Code 1.101+; the API's
  absence is tolerated), so VS Code-hosted agents see it with no `mcp.json` and
  it updates with the extension. For agents outside VS Code the path must be
  stable, so the extension also keeps a copy at
  `%LOCALAPPDATA%\DelphiWin64Debugger\DelphiDebuggerMcp.exe` — the folder
  `Setup.exe` uses — and refreshes it when the bundled exe is newer. The
  extension activates on `onStartupFinished`, so after an update the copy is
  refreshed at the next editor start (it used to wait for the first Delphi
  debug session or the Modules view). Windows
  refuses to overwrite or delete a running exe but allows renaming it, so the
  running file is renamed to the first free `.oldN` name, the new one copied
  under the original name, and every `*.old*` deleted where possible (a locked
  one goes at a later activation). All of it silent: at most a line in the
  "Delphi Debugger" output channel. **Claude Code gets the plugin**
  (`delphi-debugger-profiler@mca-software`, see "The Claude Code plugin"
  below) WITHOUT being asked, once per install or update of the extension:
  installed when missing, updated when present, and then the `claude mcp add`
  registration of versions up to 0.10 is removed when it points at the stable
  copy. The command **Delphi: Install or Update the Claude Code Plugin** does
  the same on request and skips with a message when the `claude` CLI is not on
  PATH. The rules are in `DAP_DEBUGGER_ARCHITECTURE.md` "The MCP server's
  channels".
- **The setup zip** (`Setup.exe`, `scripts/build_setup_zip.bat`): run it and
  accept "Also install the MCP debug server and its Claude Code plugin?". It
  copies `DelphiDebuggerMcp.exe` to the same stable folder and
  `register-mcp.ps1 -Plugin` gives **Claude Code** the plugin. It does not
  write VS Code's user `mcp.json`: the extension registers itself with VS Code
  (since 0.7.0), and an entry there listed the server twice. The route for
  machines without VS Code, Claude Desktop, and offline installs. `Setup.exe
  --uninstall` is the way back, and an editor holding the Marketplace copy is
  left alone (same section of the architecture document).
- **From source:** `scripts/install-dev.bat` builds the MCP server and registers
  the build-output exe (so a `scripts/build_mcp.bat` rebuild is picked up on
  restart), or directly `powershell -ExecutionPolicy Bypass -File
  scripts/register-mcp.ps1 <path-to-DelphiDebuggerMcp.exe> [-VsCode]` —
  idempotent. VS Code's user `mcp.json` is written only with `-VsCode`
  (`install-dev.bat` passes it); without it the script removes the `mcp.json`
  entries pointing at that exe. `-Unregister <exe>` removes only the
  registrations pointing at that exe; `-Unregister` alone removes the names
  whatever they point at.

Restart Claude Code / reload VS Code to pick a registration up. WinGet (a stable,
on-PATH install of adapter + server) is the planned follow-up once the first
Marketplace release is out.

## Command line

`DelphiDebuggerMcp.exe [--ddk-exe <path>]`. The one switch names `ddk.exe` for
`launch_project` / `attach_to_project` when it is on neither PATH nor `DDK_EXE`;
unknown switches are ignored, so a client that passes its own arguments does not
lose the server.

**The server ends when its standard input ends**, which is how a stdio client
goes away. It then ends its debug session as `stop_debugging` would (a launched
debuggee is terminated, an attached one detached from) and finishes a running
coverage collection, so the session on disk reads `ready`. Until 2026-11-28 it
did not: the end of the input was taken for a message, and a server whose
client had gone kept running, with a core busy and its debuggee alive
(`ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection`).

## Register manually

Stdio MCP server, no arguments. Either add a `.mcp.json` at your project root:

```json
{
  "mcpServers": {
    "delphi-debugger": {
      "command": "C:\\Athens\\GitHub\\Win64Debugger\\MCPDebugger\\Win64\\Debug\\DelphiDebuggerMcp.exe"
    }
  }
}
```

or register it from the CLI:

```
claude mcp add delphi-debugger -- "C:\Athens\GitHub\Win64Debugger\MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe"
```

To attach to processes owned by another user or elevated targets, run the client
(and thus the server) elevated so `SeDebugPrivilege` is available.

## Tool surface

81 tools. `initialize` also answers an `instructions` string
(`McpProfilerTools.SERVER_INSTRUCTIONS`): the debugging workflow and the
coverage workflows (a run, several programs into one session, the reference)
in a paragraph, which a client hands to its model with the tool list, so the
tool descriptions do not repeat it.

### Delphi projects
A project is the path of its `.dproj` (or of the `.dpr` / `.dpk` beside it).
Neither VS Code nor delphi-devkit is needed: MSBuild evaluates the project
(`DelphiProject.pas`; about 0.2 s, nothing is compiled). Common arguments:
`platform` (`Win32` / `Win64`), `config`, `delphi` (`"12"`, `"Delphi 11"`,
`"23.0"`); without them the project's own defaults apply. A platform or
configuration the project does not have is refused with the list of those it has.

- `describe_project` — `project`: a `.dproj`, or a directory (default: the
  current one), which lists the projects under it and the installed Delphi
  versions. Of a project: `kind`, `platforms`, `configs`, `delphi` (`version`,
  `because`, and `uncertain` when it has to be asked), `output` (`path`,
  `exists`, `bitness`, `map`, `rsm`), `hostApplication`, `args`, `cwd`,
  `debugOptions` (`complete`, `missing`) and `launchConfigurations`: the VS Code
  configurations that name the project or start its program, with the
  `projectFile` each was written for (a host application is started by those of
  its packages too). They are listed, never merged: `launch_from_config` uses
  one when the user names it. Those it would refuse are left out: no `program`,
  or a process picker. `ddk` is there when a launch by path alone may go
  through DDK (below).
- `configure_debug_build` — writes the options the debugger needs into ONE build
  configuration (`config`, default `Debug`) of the `.dproj`, so that every later
  build has them, the IDE's included. Only what is missing on some Windows
  platform of the project is touched, the file keeps its encoding and layout, and
  without `apply: true` the changes are only listed. A read-only file is refused.
  Afterwards one build with `rebuild: true` is needed (`TRAPS.md`, "Building").
  The options: `DCC_Optimize=false`, `DCC_DebugInformation=2`,
  `DCC_LocalDebugSymbols=true`, `DCC_MapFile=3`, `DCC_DebugInfoInExe=true`
  (TD32), `DCC_RemoteDebug=true` (`.rsm`), `DCC_UseMSBuildExternally=true`.
- `build_project` — a `.dproj` or `.groupproj`; `rebuild` (default false: Make,
  only what changed), `waitSeconds` (default 30, 0 to 600). MSBuild runs in the
  background with the IDE's environment variables and
  `DCC_UseMSBuildExternally=true`, nothing else is forced: no defines, no debug
  options. The answer: `build` = `succeeded`, `failed`, `cancelled` or `running`,
  `errors` / `warnings` (`file`, `line`, `code`, `message`; the first 50 / 20,
  with the counts), `advice` when the failure needs a word (the program is
  running; a Community Edition does not compile outside the IDE) and `logFile`.
  One build at a time; the debugger tools stay available.
- `build_wait` — waits again; `cancel: true` ends the build, compiler included.

**Which Delphi.** In this order: `delphi` in the call; `.delphi-debugger.json`
beside the project or in a directory above it; the only one installed; the
compiler that made the program already built (its version is in the image);
`ProjectVersion` in the `.dproj`. When the last two contradict each other, or
do not decide, the choice is *uncertain*: good enough to read and launch,
`build_project` refuses and asks. The file belongs in the repository, so the
answer is given once for everybody:

```json
{ "delphi": "12", "projects": { "*D28.dproj": "11" } }
```

A mask in `projects` that matches the project's file name wins over `delphi`.

### Session & process
- `launch_project` — **prefer this over `launch_debuggee`.** Args: `project`
  (required: a project file, or a DDK project id or name), `platform`, `config`,
  `delphi`, `hostApplication` (the program to run instead of the one the project
  names), `args` (instead of the project's run parameters), `cwd` (instead of
  the project's), `exceptionFilters`, `delphiExceptionClasses` as in
  `launch_debuggee`. What the call says always wins over the `.dproj`. The
  project's host application is what runs, with the project's own symbols bound
  when it loads its module; a program without one runs itself. A program that
  has one can still be run directly: pass its own path as `hostApplication`. **It does not compile, and does not check whether
  the program is older than the sources** (on a large project that check takes a
  minute): call `build_project` when sources changed. Refused: a program that is
  not built, and one built for another platform, which means that the project
  puts both platforms into one directory. The reply is the entry-stop snapshot
  plus `describedBy` (`dproj`, or `ddk`: below), `project`, `projectFile`,
  `projectKind`, `platform`, `config`, `delphi` and `warnings` (debug options missing, no `.map` / `.rsm`, a package not
  built).
- `launch_project` with **delphi-devkit (DDK)** installed. DDK answers for a
  project id or name, for the path of a project when the call has none of
  `platform`, `config`, `delphi` and `hostApplication`, as `ddkProject` does in
  VS Code, and for a `.dpr` / `.dpk` that has no `.dproj`. The platform, the
  configuration and the host application are then the ones active in DDK, and
  `platform` / `config` are refused where there is no `.dproj` path. A path with
  one of the four is read from the `.dproj`, and so is every path when the DDK
  found has no `debug-target` command. The reply says `describedBy: "ddk"`. The
  server runs `ddk.exe debug-target <project> --json` (located through
  `--ddk-exe`, then `DDK_EXE`, then PATH, then the packaged DDK extension's
  bundled copy), maps the reply onto the same launch request `launch_from_config`
  builds — executable or Host Application, `.map` / `.rsm`, source root and
  search paths, the project's own modules that exist on disk with their
  `.map` / `.rsm` / `.dcp`, the fused run arguments — and launches through the
  existing path. **Always stops at entry**, like `launch_debuggee`. The reply is
  the entry-stop snapshot plus `platform`, `config`, `ddkProject`,
  `ddkProjectFile`, `ddkKind` and `ddkWarnings` (missing or stale `.map` / `.rsm`, a package not built).
  Errors from DDK — an ambiguous reference with its candidate list, an unknown
  project, `ddk.exe` not found — come back verbatim as the tool error. A
  project on a non-Windows platform (DDK reports `bitness: null`) is refused
  with DDK's warning text.
- `attach_to_project` — the same, for a running instance of the project's
  executable (the program, or the Host Application of a package / DLL). Args:
  `project`, `platform`, `config`, `delphi`, `hostApplication`, `processId` (to pick one of several running
  instances; otherwise one instance attaches directly and several fail with the
  candidate list, as `attach_to_process` does), `killOnDetach`.
- `list_debuggable_processes` — pid, exe name/path, command line, parent pid,
  start time, architecture. Optional `nameFilter`.
- `launch_debuggee` — start a target under the debugger. **Always stops at entry**
  so you can set breakpoints before any user code runs; then `continue_and_wait`.
  Args: `program` (required), `args`, `cwd` (working directory of the program; one
  that does not exist is an error that names it; without it the program starts in
  this server's own), `mapFile`, `rsmFile`, `sourceRoot`,
  `sourceSearchPaths` (array of additional source roots — `;`-separated and
  `${env:VAR}` supported), `workspaceFolder`, `stepIsolationReleaseMs` /
  `stepIsolation` (a step keeps every other thread frozen, stepped-over calls
  included; released at once when the stepped thread waits on a lock a frozen
  thread holds, after this many ms — default 3000 — when it waits on an
  unowned object; `0` never releases, `"none"` never freezes; each release is
  reported by `get_debugger_output`). The same two arguments exist on
  `launch_project`, `attach_to_process` and `attach_to_project`.
  `holdThreadsAtBreakpoints` (boolean, default `true`, on every launch and
  attach tool, `*_from_config` and `profile_run` included; a tool argument
  only, never read from a `launch.json`): while one thread executes the
  instruction under a breakpoint -- the breakpoint's byte is away for that one
  instruction: a logpoint, a false condition, a hit count not reached, a resume
  from the breakpoint -- every other thread is suspended, so none of them passes
  the breakpoint unseen. `false` lets the other threads run: about 1 us cheaper
  per other thread and pass of a breakpoint that does not stop (the difference
  that matters with hundreds of threads and a breakpoint hit thousands of times),
  at the price of hits missed while the byte is away. The same attribute exists
  in the extension's launch and attach configurations
  (`DAP_DEBUGGER_ARCHITECTURE.md`, "The other threads are held while the byte
  is away").
- `launch_from_config` — launch from an existing VS Code `launch.json` or
  `.code-workspace` (the same file the DAP debugger uses; a workspace keeps its
  configurations under `launch`), so you need not restate program / map / rsm /
  source paths. Reads a `delphi` (or `delphi-win64`) configuration; JSONC
  (comments, trailing commas) and `${workspaceFolder}` / `${env:VAR}` are handled.
  Args: `configFile` (defaults to `.vscode\launch.json` under the current
  directory), `configName` (defaults to the first Delphi entry),
  `workspaceFolder` (defaults to the folder holding `.vscode`, or to a
  workspace's first folder), `cwd` (instead of the configuration's own).
  `attach_from_config` reads the same files.
  Only **project knowledge** is taken from the configuration: program, symbol
  files, source paths, arguments, working directory (`cwd`). The human's **run-control preferences** —
  `exceptionFilters`, `stepIsolation` — are deliberately not read: a
  configuration that silences every exception must not blind the agent, and
  which exceptions to stop on is the agent's call while it debugs
  (`set_exception_filters`, `set_step_isolation_release`, or the arguments of
  the tool). Nor is `delphiProjectFile` used to find rule files: see
  "Exception rules" below.
- `attach_to_process` — by `processId` or `processName`. An ambiguous name returns
  the candidate list instead of guessing; a different-architecture target is
  rejected. `killOnDetach` (default false). **The attach stops**: the program
  is paused where it was and the tool answers at once with that stop
  (`state: stopped`, `stopReason: attach`, the program's main thread and its
  location, the top frames), as the Delphi IDE does. Measured 60 to 100 ms on
  both bitnesses. `continue_and_wait` lets the program run on; breakpoints,
  `profile_start` and everything else that wants a stopped program can be
  done first. The same holds for `attach_to_project` and `attach_from_config`.
  (Until 2026-11-28 the engine consumed the break that ends an attach and the tool
  answered `state: running` when its 30 s wait ran out.) Only when Windows
  cannot raise that break in the target -- a process whose threads are all
  suspended -- does the tool still answer `running` after 30 s.
- **Exception rules**, on every launch / attach tool above: `exceptionRules`
  (an inline array, same schema as the VS Code rule files) or
  `exceptionRulesFile` (the path of a JSON rules document — a bare array or an
  object with an `exceptionRules` array — read once by that call, never
  watched); at most one. A malformed rule fails the call. **These are the only
  rules an MCP session runs under.** The VS Code rule files —
  `<Project>.ExceptionSettings*.json` and the machine-wide
  `%USERPROFILE%\.DelphiWinDebugger\exceptionRules.json` — are the preferences
  of the human debugging by hand and are never read by this server, whoever
  names the project: what an agent asks of the debugger is not what the user
  wants in VS Code, and parallel agent sessions may need different rules for
  the same program. The attach tools also take `exceptionFilters` /
  `delphiExceptionClasses`. An explicit `exceptionFilters: []` disables every
  exception stop, `unhandled` included, so a crash ends the process without a
  stop; `["unhandled"]` silences first-chance stops and keeps crashes. Mechanism: `DAP_DEBUGGER_ARCHITECTURE.md`,
  "Per-exception rule engine", "MCP frontend".
- `set_exception_rules` — `rules` (`[]` removes them) or `rulesFile`, exactly
  one: replace the session's rules on the live session. Returns them, as
  `get_exception_rules`. Typical use, an agent driving the application:
  `[{"classIs": "Exception", "action": "logStack"}]` — every Delphi raise is
  recorded and the debuggee never stops, so the application keeps answering.
- `get_exception_rules` — the session's rules in evaluation order: `rules`,
  `ruleCount`.
- `get_exception_log` — what `log` / `logStack` rules recorded since the last
  call, oldest first: `entries` (`sequence`, `threadId`, `code`, `address`,
  `module`, `firstChance`, `exceptionClass`, `message`, `action`, `raiseSite`
  {`file`, `unit`, `line`} or null, and for `logStack` `frames` [{`function`,
  `unit`, `file`, `line`, `address`, `module`}], top first) and `dropped` (older
  entries discarded beyond 1000 between two calls). The same records appear as
  text in `get_debugger_output`, never in `get_debuggee_output`.
- **A coverage collection**, on every launch / attach tool above: `profile`
  (`{"mode":"coverage"}` plus optional `include`, `exclude`, `name`,
  `appendTo`, `reference`, `startPaused`), armed before the first instruction
  of the process, or at the attach. The call still stops at entry (at the
  attach). See "Coverage: which lines ran".
- `detach_debugger` — leave the process running, whether the session launched
  it or attached to it (`killOnDetach` does not apply): every breakpoint byte,
  code patch and probe goes back, kill-on-exit is turned off, and the program
  carries on without a debugger. Before 0.10.0 it killed a launched program and
  still answered `"state":"detached"`. A console program launched by the
  server loses its standard output, which went to the session (see
  `docs/KNOWN_UNKNOWNS.md`).
- `terminate_debuggee` — kill it, an attached one too.
- `stop_debugging` — detach an attached session (unless its attach asked for
  `killOnDetach`), terminate a launched one.
- `get_debug_session_status` — state + current location when stopped, plus
  `stepIsolation` (`frozenPerStep`, `autoRelease`, `releaseMs`, `text`) and,
  when a coverage collection was started in the session, `profile`
  (`sessionId`, `mode`, `state`). While a step waits for the symbols of the
  module it has entered (a package just loaded), the state is `running` and
  `waitingForSymbols` (`module`, `address`, `elapsedMs`, `text`) is there; a
  `step_into` whose own wait ran out carries it too. The step is still in
  flight: `wait_until_stopped`, or `pause_execution` to stop where it is.
- `set_step_isolation_release` — `enabled` (required), `releaseMs` (optional):
  the step-isolation deadlock detector for the rest of the session. A step
  keeps every other thread frozen; with auto-release ON (the default) they are
  released when the stepped thread is found waiting on one of them. OFF = strict
  isolation, for debugging exactly that contention one thread at a time — a
  stepped-over call that waits on a frozen thread then waits until
  `pause_execution`. Applies to a step already in flight. Returns the resulting
  state in the same shape as the status.

### Breakpoints
- `set_breakpoint` — `sourceFile`, `line`, plus optional `condition` (stop only
  when a Pascal expression is true, e.g. `"i = 3"`), `hitCondition`
  (`"5"`/`">5"`/`">=5"`/`"%5"`), and `logMessage` (a logpoint: does not stop,
  emits the message with `{expr}` substituted to the debugger output). Adds the
  breakpoint, or replaces the one already on that line; the file's other
  breakpoints stay. Returns `verified`.
- `set_breakpoints` — set several at once (`breakpoints` array of the same
  fields); each listed file's set is replaced, unlisted files untouched.
- `list_breakpoints`, `remove_all_breakpoints` — return/clear BOTH source and
  address breakpoints (see below); each entry carries `kind: "source"` or
  `"address"`.

**Breakpoint conditions.** A `condition` that evaluates to zero suppresses the
stop. A condition that **cannot be evaluated at all** — a typo, a name that is
not in scope on that line — makes the breakpoint **stop anyway**, and the stop
carries `breakpointConditionError` naming the condition and the reason. The
opposite policy (treat a failed evaluation as false) is the one failure nothing
reveals: the breakpoint silently never fires and the caller concludes the code
path is dead. The hit-count gate is skipped on that path, so a `"%100"` hit
condition cannot swallow the report, and the same text is appended once per
breakpoint to `get_debugger_output`.
- `set_breakpoint_at_address` — a breakpoint at an ABSOLUTE ADDRESS rather
  than a source line (`DISASSEMBLY_PLAN.md` increment 5), for a frame with no
  symbols or an address found by inspection (`disassemble`, `get_call_stack`,
  `get_raw_stack_scan` all echo an `address` field made exactly for this).
  Args: `address` (`"0x..."` or decimal, required), `condition`,
  `hitCondition`, `logMessage` (same semantics as `set_breakpoint`). The
  address is resolved to `(module, rva)` against the CURRENTLY LOADED modules
  and stored as that pair, never as the bare address: an address is
  meaningless across a relaunch or an ASLR-rebased package, so it re-resolves
  to a fresh address whenever that module (re)loads. An address inside a
  module that is NOT currently loaded is refused (`verified:false` with a
  `message`) rather than planted somewhere that may belong to something else
  once a module maps there. Setting the same address again REPLACES the
  prior entry (idempotent, keyed by the resolved module+rva), rather than
  duplicating it. Returns a one-element array, same shape as `set_breakpoint`.
- `remove_breakpoint_at_address` — remove one address breakpoint by `id`
  (from `set_breakpoint_at_address` or `list_breakpoints`). Returns the
  remaining breakpoints (source and address).

### Data breakpoints (watchpoints)
Hardware watchpoints (`DR0`-`DR3`): stop when a memory location is written (or
read-or-written — there is no read-only watchpoint on x86/x64). Only 4 slots
exist, shared by the whole process; the 5th request is refused by name (what
already holds the slots), never silently dropped. The session must be
`stopped` to set or remove one (arming touches live thread contexts).
- `set_data_breakpoint` — `expression` (a literal address like `"0x1234"`, a
  global/unit variable name — locals named bare are refused with a reason, their
  address is only valid for the frame's lifetime — or an EXPRESSION, resolved by
  one rule: a bare identifier is watched at its own storage, `@X` is already an
  address, anything else is watched where IT lives. So `Arr[High(Arr)]` watches
  the last element and `@Rec.Buf[0]` the first byte of a buffer: the targets a
  "who writes past my array" hunt needs, which belong to no variable at all.
  `@Counter` watches a local, or for a parameter passed by reference the caller's
  variable; if that lies on a stack, the watchpoint is removed when its frame
  exits. An expression is resolved once, in the frame of the stop),
  `size` (1/2/4/8, address must
  already be aligned), `access` (`"write"`, or `"readWrite"` to also catch
  reads — it ALSO fires on writes, it does not filter them out; `"read"`
  alone is refused outright, never silently downgraded). Returns the new
  watchpoint: `id`, `expression`, `size`, `access`, `verified`, `address`
  (plus `module`/`rva` when resolved inside a known module), `slot` (0-3, or
  `-1` when refused), and `message` (a refusal reason, or the read-or-write
  caveat when `access` is `"readWrite"`).
- `list_data_breakpoints` — every tracked watchpoint in the same shape.
- `remove_data_breakpoint` — by `id`; frees the hardware slot and returns the
  remaining list.

A watchpoint stop reports `stopReason: "dataBreakpoint"` (from
`get_compact_debug_snapshot` / `continue_and_wait` / any wait-class tool) plus
`dataBreakpointDescription`: `"expression: $old -> $new (thread N)"` — the
watched expression, the old and new values, and the THREAD that wrote it
(also in the snapshot's own `thread` field) in one string, since which thread
did it is frequently the whole answer.

### Registers (`ASSEMBLY_LEVEL_DEBUGGING.md` increment 4)
The MCP equivalent of DAP's long-standing writable `Registers` scope — same
`TDebugSession.GetRegisters`/`SetRegister` path, no second mechanism. Requires
the session to be stopped.
- `get_registers` — the general-purpose registers of the currently stopped
  thread, NAMED for the target's bitness: RIP, RSP, RBP, RAX..RDI, R8..R15,
  EFlags (18 rows, `size` 8 except 4 for `EFlags`) on a 64-bit target; EIP,
  ESP, EBP, EAX..EDI, EFlags (10 rows, `size` 4) on a 32-bit one, with no
  `R8`..`R15` at all — there is no such register at that width. Each row is
  `{name, value, size}`; `value` is a hex string (`"0x..."`, never a bare
  number — a 64-bit register does not fit a JSON/IEEE double without loss).
- `set_register` — `name` (case-insensitive; either spelling works on either
  bitness, so `EAX` and `RAX` name the same register, and on a 64-bit target
  an `E`-name writes the low 32 bits and zero-extends as the hardware does)
  and `value` (decimal or `0x`-hex). Returns the register's NEW value, RE-READ
  from the thread so the response proves the write rather than echoing the
  request back — which is also how a value truncated to a 32-bit register
  becomes visible. A name the target has no such register for is refused
  (`isError:true`), never silently ignored: `R8`..`R15` on a 32-bit target are
  an error, not an alias.

### Execution (event-driven — the stop is folded into the response, no sleeps)
- `continue_and_wait` (optional `timeoutMs`), `step_over`, `step_into`,
  `step_out`, `pause_execution`, `wait_until_stopped`. Each returns a compact
  snapshot of the new state.
- `pause_execution` and `wait_until_stopped` wait for the NEXT stop. On a
  debuggee that is already stopped (or has exited) no further stop will come, so
  they answer at once with the current snapshot rather than when the timeout
  expires (30 s for `pause_execution`).
- **One waiting call at a time.** The server holds one deferred reply. The
  wait-class tools are the launch and attach tools, `continue_and_wait`, the
  three steps, `pause_execution`, `wait_until_stopped`, `profile_run` and
  `profile_wait`; one that arrives while another is still waiting is refused
  with an error that names the waiting call, its request id and the seconds it
  has left (`step_over was not started: continue_and_wait (request id 7) is
  still waiting for the debuggee and answers by itself within 22 s. ...`).
  Until 2026-11-28 the second call silently took the reply slot and the first one
  never answered. Tools that do not wait work meanwhile
  (`get_debug_session_status`, `profile_status`, `profile_stop`,
  `set_breakpoint`). `pause_execution` is the exception: while a call waits it
  is carried out and answers at once with `{"pauseRequested":true,
  "answeredBy":"continue_and_wait (request id 7)", ...}`; the stop is the
  answer of the call that was waiting.
- A waiting call also answers when the session ends under it
  (`terminate_debuggee`, `detach_debugger`, `stop_debugging`).
- `step_over`/`step_into`/`step_out` take an optional `granularity`:
  `"statement"` (default) is the pre-existing source-level step; `"instruction"`
  (`ASSEMBLY_LEVEL_DEBUGGING.md` increment 4) steps exactly ONE machine
  instruction instead — landing wherever it goes for `step_into`, running to
  PC + the decoded length without single-stepping a `call` or a `rep`-prefixed
  string instruction for `step_over`, and running to a PROVEN return address
  (`.pdata` on x64; on x86 the slot the code of the routine names, as for the
  call stack) for `step_out`. Unlike the statement-level
  step (which always succeeds), an instruction-granularity step CAN BE REFUSED
  — no disassembler backend available, bytes that do not decode, or (for
  `step_out`) no provable return address — and a refusal comes back as
  `isError:true` with the reason instead of a snapshot; nothing moves. Useful
  in code with no line table (a runtime package built without debug info),
  where a source-level step has no terminating condition.

### Inspection (valid while stopped)
- `get_compact_debug_snapshot` — state, stop reason, thread, current location,
  top frames, top-frame locals, exception info if any,
  `dataBreakpointDescription` when the stop reason is `dataBreakpoint`, and
  `breakpointConditionError` when the stop happened BECAUSE the breakpoint's
  condition could not be evaluated (one round trip). Without that last field the
  stop looks unconditional, which is the one thing this snapshot could not
  otherwise tell you — see "Breakpoint conditions" below.
- `get_call_stack` frames carry an `arguments` field — the frame's parameters
  already formatted (`N: 3`, `Self: TWidget($...), A: 1`). Its own field rather
  than folded into `function`, so routine names stay comparable across frames.
  Absent when the frame has none, when its symbols do not identify the parameter
  slots, or when the frame is deeper than the 16 the values are read for.
- `get_current_source_location`, `get_call_stack`, `get_locals`,
  `get_variable` (`name` — one named variable, with an expansion handle when it is
  a local class/record/array), `evaluate_expression` (`expression` — Pascal,
  with **Delphi's own operator precedence**: `and` binds with `*`, `or`/`xor`
  with `+`, both tighter than any comparison, so `(a > 1) and (b < 2)` needs its
  parentheses here exactly as in source. String comparison compares characters,
  not heap pointers. Operands Delphi refuses are refused, `SomeString + 1` for one.
  For a parameter passed by reference `address` and `sizeBytes` are those of the
  caller's variable. A call whose result type is not recorded answers with the raw
  register, labelled, and no `type`; with arguments it is not made),
  `get_exception_details`,
  `get_debuggee_output` (the program's output: its `OutputDebugString` text and,
  for a console program, what it wrote to stdout and stderr; a console program's
  stdin reads as empty), `get_debugger_output` (logpoint messages, exceptions
  recorded by `log` / `logStack` rules, and debugger notices). A console program never writes into this server's own stdout: it is
  launched with standard handles of its own (`DAP_DEBUGGER_ARCHITECTURE.md`,
  "Debuggee standard handles").
- `get_threads` — every thread at the stop, and per thread its `lastError` (the
  TEB `LastErrorValue`, i.e. what `GetLastError` would return in THAT thread) and
  `lastStatus` (the NTSTATUS underneath it, usually the half that says why).
  Answers "which thread failed and with what" without adding logging and
  rebuilding. Both fields are omitted when the TEB could not be read, so an
  absent field never reads as a zero — and a zero is a real answer meaning the
  last call succeeded. The same two values are available for the stopped thread
  through `evaluate_expression` as `$lasterror` / `$laststatus`.
- `get_loaded_modules` — every image mapped in the debuggee (executable first,
  then each DLL / runtime package) with `base`, `size`, `symbols` and
  `formats`. `symbols` uses the same vocabulary as the frames (`loaded`,
  `noSymbols`, `indexing`); `formats` lists what actually REGISTERED (`td32`,
  `map`, `rsm`, `dcp`, `jdbg`, `tds`), not what was looked for — so an empty
  list beside `noSymbols` means the binary carries none, rather than a sidecar
  merely being absent. Answers the two questions a nameless frame raises, and
  tells whether a breakpoint that has not bound is waiting for a package that
  is not loaded yet. Valid while running, not only while stopped.
- `get_source_files` (`module`, `nameOnly`) — the source files the loaded debug
  info can name, grouped by owning module. This is the file spelling
  `set_breakpoint` expects, so it replaces guessing a name from a unit or a
  path. Each group carries `listedBy` (the format that produced the list:
  `td32`, `tds` or `map`), `complete` (`false` while an index is still filling —
  the list is partial, re-ask shortly) and `fileCount`. `listedBy: null` means
  the module's loaded formats **cannot enumerate** — `.rsm`, `.dcp` and `.jdbg`
  map addresses but hold no file index — which is *unknown*, not "this module
  has no source files"; a breakpoint there may still bind. Only formats already
  loaded are consulted, so enumerating never triggers a parse and a module whose
  sidecars have not been probed yet can be absent; `get_loaded_modules` says
  which those are. Valid while running, not only while stopped.
- `get_raw_stack_scan` (`threadId`, `maxItems`) — **last resort, and not a call
  stack.** Brute-force sweep of the thread's stack for words that could be
  return addresses, for when `get_call_stack` stops short: a 32-bit target
  carries no unwind data, so the walk ends at the first routine built without a
  frame pointer. Every hit is marked `kind:"rawStackHit"` plus `proven` —
  `true` means the instruction ending there was decoded and is a `call`, `false`
  means there was no line table to decode from. Neither value says the routine
  is still on the current chain: a call that has already returned leaves its
  return address behind. Report these as places the program *has been*, never as
  callers. (On x64 every hit is `proven:false` — the call-site decoder is x86
  only.)
- `expand_variable` (`handle`) — read the child fields of a class instance or
  record. `get_locals` / `get_compact_debug_snapshot` mark an expandable value
  with `expandable:true` and a `handle`; pass that handle here. Nested
  classes/records in the result carry their own handles, so object graphs are
  walked step by step. Handles are valid until the next stop.
- `disassemble` (`address` | `frameIndex`/`threadId`, `count`, `before`) —
  machine-code disassembly (Zydis, x86/x64, either bitness) for the case an
  agent cannot safely do by hand: a frame inside a package with no symbols,
  diagnosing a failed synthetic call, or naming which call a raw-stack-scan
  hit follows. `address` is the exact `"0x..."` string a stack frame
  (`get_call_stack`) or a raw-stack-scan hit (`get_raw_stack_scan`) **already
  carries in its own `address` field** — no separate lookup, no re-parsing of
  display text; feed it straight back in. `frameIndex`/`threadId` (the same
  convention `get_locals`/`get_variable`/`evaluate_expression` use, not a
  separate opaque frameId) resolves to that frame's instruction pointer
  instead. Each instruction reports `address`, `bytes`, Intel-syntax `text`,
  `decoded` (false → `text` is `"db XX"`, never a guessed mnemonic — the
  exact-or-nothing contract `X86Decode.pas` already has), and `symbol`/
  `sourceFile`/`sourceLine` when a provider knows one. `available:false` with
  a `reason` and no `instructions`/`before` at all means Zydis could not load
  (missing DLL, wrong version, no VC++ runtime) — the ORDINARY case on a
  machine without it, never an error and never a partial result. Optional
  `before` asks for instructions PRECEDING the address; x86/x64 cannot be
  decoded backwards, so it is answered ONLY from a PROVEN earlier instruction
  boundary (debug info, or a module's PE export table when it has none) that
  decodes forward to land EXACTLY on the address — otherwise it comes back
  `refused:true` with a reason, while the forward `instructions` are
  untouched (a refused `before` is not a failed call). Requires the session
  to be stopped. Full design and the "no heuristics" reasoning behind
  `before` are in `DISASSEMBLY_PLAN.md`.

### Long strings and memory blocks

Every string the value readers decode is cut at **4096** of its Length units —
UTF-16 code units for `string`/`UnicodeString`/`WideString`/`PWideChar`, bytes
for `AnsiString`/`UTF8String`/`RawByteString`/`PAnsiChar` — and a cut string ends
in a marker inside the quotes:

| Marker | Meaning |
|---|---|
| `…(N chars total)` | cut at the limit; the header says N |
| `…(more than N chars)` | a null-terminated string with no terminator within the limit |
| `…(K of N chars readable; read failed at 0x…)` | the characters run into unreadable memory |
| `…(K chars read, no terminator before unreadable memory at 0x…)` | same, for a null-terminated string |
| `…(header claims N chars; length not trusted: <reason>)` | see below |

A cut never splits a character: no unpaired UTF-16 surrogate, no incomplete
UTF-8 sequence, no lone DBCS lead byte (decided by the code page in the string's
own header; `RawByteString` is raw bytes and is not trimmed).

- `maxStringLength` (integer, optional) on **`get_variable` and
  `evaluate_expression` only** raises the limit for that one request: default
  4096, ceiling 1 048 576; a value outside `1..1048576` (or not an integer) is a
  tool error, never clamped. It applies to every string the request decodes,
  including the string a called function returns (`LongTextOf(10000)`), and is
  restored afterwards, so DAP, hover and every list keep the default.
  `get_locals`, `expand_variable` and `get_compact_debug_snapshot` do not take it
  — they would multiply the output by the number of variables; read a long field
  in full with `get_variable`/`evaluate_expression` on that field.
- **Above 4096 a header length is not believed blindly.** On an uninitialised or
  freed variable it is garbage, so before reading past the default the reader
  checks: `UnicodeString` elemSize 2 and codePage 1200; AnsiString family elemSize
  1; refCnt -1 or ≥ 1; `WideString` (BSTR, length in bytes) an even length and a
  null terminator in place; and in every case that `[Ptr, Ptr + length)` is
  readable (`VirtualQueryEx`, through `IDebugTarget.IsRangeReadable`). A failed
  check falls back to the default limit and says so in the marker.
  Null-terminated strings have no header: the limit itself and page-bounded reads
  protect them.
- `read_memory` (`address`, `count`, `format`, `codePage`, `stopAtNull`):
  `count` is `1..1048576` (was `1..4096`). The block is read in 64 KB chunks; one
  that runs into unreadable memory returns the bytes before it with
  `bytesRead`, `partial:true` and `failedAt` (the first unreadable address)
  instead of failing — nothing readable at all is still an error. `format`
  `"hex"` (default) returns exactly what it always did for a fully read block.
  `"utf16"`, `"utf8"` and `"ansi"` (with `codePage`, default the system ANSI code
  page, echoed as `codePage`) return the block as `text` — half the size of hex —
  with `bytesRead`, `bytesDecoded`, `chars` and `format`; the end of the block is
  moved back to a whole character. `stopAtNull` (text formats only) stops at the
  first null character and reports `stoppedAtNull`. `codePage` with a non-ansi
  format, `stopAtNull` with hex, or an uninstalled code page is a tool error.
- **Result size.** Claude Code saves a text tool result over 50 000 characters
  or 25 000 tokens to a file and hands the model its path, which the model then
  reads in pieces (<https://code.claude.com/docs/en/mcp>, "MCP output limits and
  warnings"). That is the intended behaviour for a long string or a large
  memory block, so **no tool declares `_meta["anthropic/maxResultSizeChars"]`**:
  a tool that does has that value used IN PLACE OF `MAX_MCP_OUTPUT_TOKENS`, and
  up to 500 000 characters — well over 100 000 tokens, far more for hex — would
  land whole in the model's context. (0.8.0 declared it on
  `get_variable`, `evaluate_expression` and `read_memory`.) A text format still
  halves what `read_memory` produces.

### Coverage: which lines ran

`docs/PROFILER_COVERAGE_PLAN.md`, increments 7 and 8: stage 1 of code coverage
with its whole lifecycle. An agent runs a program with a collection armed and
asks which source lines ran; several programs can add to one result, and the
built binaries of the project under test can fix what the percentage is a
percentage of.

- **Counting probes (increment 11).** Every line in scope carries a probe
  that counts each pass where one fits -- the call that ends the line's first
  block retargeted, a jump or a call to a trampoline that counts and runs what
  it displaced -- which is most lines (on the large images measured, 96 % of
  the x64 records and 90 % of the x86 ones). Hits read the count. A line no
  counting probe fits carries a one-shot (a breakpoint byte taken away at its
  first hit) and reads `N+`, a lower bound: `1+` after one run, one more for
  each further run of a session that holds several. **`exactCounts: true`**
  counts those lines too, with a breakpoint byte the debugger counts at every
  pass -- one debug event (about 60 µs) per pass, so a hot loop through such a
  line is slow. A line whose probe stopped counting before the end (its
  displaced instruction faulted, a breakpoint was set inside it, memory was
  written over it) also reads `N+`. Every table's header says which kind of
  number it shows. It is **line** coverage, not branch or condition coverage.
- **One collection per debug session**, one at a time. The debugger stays
  usable while it runs: breakpoints, steps and evaluations work as without it.
- **Results live in a database per session** (SQLite, `session.db`) under
  `%LOCALAPPDATA%\DelphiWin64Debugger\sessions\<session id>\`, or under the
  root `DELPHI_DEBUGGER_SESSIONS_ROOT` names. The query tools read that file,
  never the collector: they work with no debug session at all, after the
  program is gone, and from another server process. A session id is
  `yyyyMMdd-HHmmss-<name or program>-coverage`.
- **Nothing is read from the user's VS Code configuration.** What a collection
  measures comes through the tool's arguments; a `profile` written into a
  `launch.json` is ignored (`LaunchFromConfig_TakesTheProfileFromTheCall_NeverFromTheFile`).

**Arming.** Every launch and attach tool takes an optional `profile` object;
`profile_start` and `profile_run` take the same fields as their own arguments.

| field | meaning |
|---|---|
| `mode` | `"coverage"` — the default — or `"sampling"` (see "Sampling: where the time goes"). `instrumenting` is refused by name |
| `include` | what to measure: `kind:pattern` entries with `*` and `?` — `unit:`, `file:`, `class:`, `routine:`, `module:`; an entry with no kind is a unit. Default: every source file that is found under the session's `sourceRoot` (the additional search paths are not part of it); without a `sourceRoot`, the main module |
| `exclude` | entries of the same form to leave out; exclusion wins |
| `name` | a name for the stored session; it goes into the session id |
| `appendTo` | a stored session (an id, or a name only one session has) this run is added to, instead of creating one — see "Several programs, one session". Not together with `name` |
| `reference` | paths of the built binaries of the project under test, read into the session before the run — see "The reference: what the percentage is a percentage of" |
| `startPaused` | arm now, record from `profile_resume` on — see "Pause, resume, clear, snapshot" |
| `exactCounts` | `true`: count the lines no cheap counting probe fits too (else they read `N+`), at a debug event per pass |
| `acceptBreakpointBytesLeftBehind` | required (`true`) to collect in a process attached with `killOnDetach` false — see below |
| `level` | timing only: `"routine"` (default) or `"line"` — see "Routine timing" |

An unknown field is refused by name; `intervalMs` belongs to a sampling
collection and is refused on a coverage one, `level` to a timing one. A
malformed scope entry is
refused naming every offender. A refused `profile` -- an `appendTo` that names
no session and a `reference` that cannot be read included -- refuses the
launch before a process exists, and nothing of it stays on disk.

**When to arm.** What a collection sees depends on when it starts:

| started | sees |
|---|---|
| `profile` on the launch tool | everything from the first instruction: the start-up of statically imported DLLs, every unit's `initialization`, the program. The launch still stops at entry |
| `profile_start` at the entry stop | everything except the start-up of statically imported DLLs that are not packages (it ran before the entry point). The `initialization` sections of the executable and of statically required packages have not run yet and are seen |
| `profile_start` later | from then on. A line that ran before has a probe and reads `0` |
| `profile` on an attach tool, `profile_start` at the attach stop | from the attach on: the attach stops the program, the probes go in, and the first line it runs afterwards is recorded |

**Attached processes.** With `killOnDetach` false Windows keeps the process
alive if the debugger dies, and a debugger that died cannot take its breakpoint
bytes back: the program would stop at its next unexecuted line. A collection
there is refused — by the attach tool and by `profile_start`, before anything
is armed or stored — until the request carries
`acceptBreakpointBytesLeftBehind: true`. With `killOnDetach` true it needs no
acceptance. A clean detach takes every probe back.

**How a collection ends.** Each end writes the last hits, closes the run and
releases the database; `profile_status` says which it was (`endedBy`).

| end | what happens |
|---|---|
| the program exits | the run records its exit code |
| `profile_stop` | the probes are taken out of the program (threads held), the program keeps running under the debugger; a later `profile_start` begins a new session that measures from then on |
| the `durationSeconds` of a `profile_run` elapse | as `profile_stop`; the program is then ended, or left running with `keepRunning` |
| `detach_debugger`, `terminate_debuggee`, `stop_debugging` | as the tool says; the run has no exit code |
| the server ends (its client went away) | as `terminate_debuggee` / `detach_debugger` |

A server that is killed leaves its session `collecting` on disk;
`profile_sessions` shows it as `abandoned` once the process that wrote it is
gone, with what a query had flushed before.

**A run that may outlast the call: `profile_run` and `profile_wait`.**

- `profile_run` — launches a program with a collection armed and lets it run
  to its end: **no stop at entry, and no stop on an exception** unless the call
  passes `exceptionFilters` or `exceptionRules` (a test program raises and
  handles exceptions all the time, and nobody is there to continue it; a crash
  ends the process and the run records its exit code). Arguments: exactly one
  of `program`, `project` (a DDK project, as `launch_project`) or `configFile`
  (+ `configName`, as `launch_from_config`); the launch arguments of
  `launch_debuggee` (`args`, `cwd`, `sourceRoot`, `sourceSearchPaths`, `mapFile`,
  `rsmFile`, the exception arguments, the step isolation); the fields of a
  collection (`include`, `exclude`, `name`, `appendTo`, `reference`,
  `startPaused`); `waitSeconds` (default 30, at most 600): the longest this
  call waits; `durationSeconds` (default 0: until the program ends): end the
  collection after this long and end the program, or leave it running under
  the debugger with `keepRunning`. An argument the tool does not have is
  refused by name.
- `profile_wait` — `waitSeconds`. Waits again, for the collection of this
  debug session whatever started it. It answers at once when there is nothing
  to wait for (the collection has ended, there is none, the debuggee is
  stopped).

Both answer the same JSON, **within `waitSeconds`**, never later: the server
reports no progress and handles no cancellation, and a client is entitled to
give up on a silent request.

| `run` | means | then |
|---|---|---|
| `ended` | the collection has ended: `endedBy`, `exitCode` when the program ended by itself, `lines`, `linesCovered`, `percent` | the query tools |
| `running` | the wait is over and the program still runs: `probes`, `hits` so far, `runEndsInSeconds` when a duration was given | `profile_wait` again; the query tools read what was recorded so far; `profile_stop` ends it now |
| `stopped` | the debuggee hit a stop (a breakpoint set before the run, an exception the call asked to stop on, a `pause_execution`): `stop` holds the snapshot | `continue_and_wait`, then `profile_wait` |
| `none` | `profile_wait` with no collection in this debug session | — |

```
{"run":"running","debuggee":"running","state":"collecting","sessionId":"20261128-211040-smoke-coverage","probes":16,"hits":12,"pending":0,"next":"profile_wait waits again; profile_stop ends the collection now"}
{"run":"ended","debuggee":"exited","state":"ready","sessionId":"20261128-211040-smoke-coverage","endedBy":"the program ended","exitCode":0,"probes":16,"hits":15,"lines":16,"linesCovered":15,"percent":93.8,"pending":0,"next":"coverage_summary, coverage_uncovered and profile_report read the results"}
```

**Several programs, one session: `appendTo`.** A project's tests are usually
several executables. The first run creates the session; every later one names
it (`appendTo: <session id or name>`, on `profile_run`, `profile_start` or a
launch's `profile`) and adds a run to it. Lines are matched by source file and
line number, so a unit two test programs link is one set of lines, and each
program's own units are lines only it can cover.

- Counts add up: a line that ran 9 times in each of two runs reads `18`; on a
  one-shot it reads `2+` (one per run).
- The runs may be written by different server processes, and **at the same
  time**: every write is one transaction of the session's database. While one
  of them still collects, the session reads `collecting`; the run that ends
  last makes it `ready`.
- A rebuilt program is another module of the session; its lines meet the old
  build's where the source lines are the same.
- `profile_report` lists the runs: program, arguments, exit code, how each ended.

**The reference: what the percentage is a percentage of.** Without one, the
total of a session is the lines its measured programs happen to hold: a unit no
test links, and a routine the linker dropped from every test program, do not
exist for it, and the percentage flatters. A **reference** is the built
binaries of the project under test -- the application's executable, a package,
several of them -- read as files; nothing is run. Every line with code in them
becomes a line of the session, covered or not.

- `coverage_reference` — `binaries` (paths) or `project` (a `.dproj` or a DDK project: its
  executable, or the modules of the project that are built); `sessionId` (the
  session that takes it; default: this debug session's collection, else the
  last session) or `name` (create a session of that name to hold the
  reference, for a reference that is in place before the first run);
  `sourceRoot`, `include`, `exclude`, `sourceSearchPaths`. Needs no debug
  session. Returns JSON: per binary its `formats`, `records` (line records a
  probe could take), `recordsInScope`, `lines`, `staleFiles`, `ms`; then the
  session's `lines`, `linesCovered`, `percent`, `referenceLines`,
  `measuredOnlyLines`.
- The `reference` field of a collection does the same before its run starts.
- **Which lines of a binary are the reference.** The `include` list when one
  is given; else the source files found under `sourceRoot`; with neither, the
  units of the binary itself (a file named after its unit, and for a package
  one of the units it contains) -- which leaves out the generics it
  instantiates from other libraries and its include files. For an application
  executable pass `sourceRoot` or `include`: its "own units" are every unit
  compiled with debug information.
- **It fixes the scope of the runs added afterwards**: without an `include`
  list they measure the reference's source files (`scope: the source files of
  the reference`), so test code, the RTL and third-party units stay out of the
  probes and out of the total. A session that was measured with a wider scope
  before it got its reference keeps those lines: the header counts them
  (`plus N line(s) found only in the measured modules`).
- **All or nothing.** A binary that does not exist, or has no line records
  with routine ranges (no TD32, `.map` or JCL debug data), refuses the whole
  request; nothing is added and no session is created.
- **Stale sources.** A source file newer than the binary, or shorter than its
  line records, is counted in `staleFiles` and listed under `notices` in
  `profile_report`; its lines are added all the same.
- Cost: the fixtures' executable (43 line records) in 45 ms; a 590 MB
  executable with a 139 MB `.map`, scoped by its source tree, is measured in
  `docs/DAP_DEBUGGER_ARCHITECTURE.md`, "Results store", "Cost".

**Pause, resume, clear, snapshot.**

- `profile_pause` — stops recording without ending the collection.
  **Every probe stays where it is.** A counting probe goes on counting and the
  debugger leaves out what it gained while paused (its value is read at both
  ends): a line that ran 3 times before the pause, 5 times while paused and
  twice after reads `5`. A one-shot that is hit while paused is taken away as
  at any hit (the thread has to run its instruction) and NOT recorded, and
  `profile_resume` writes those back. So a line that ran only while paused
  reads `0`. The alternative -- taking every probe out at the pause and arming
  them again at the resume -- was not chosen: it stops every thread twice for
  writes over the whole scope and has to analyse modules that loaded
  meanwhile. `profile_status` shows `state: paused` and `parked` (one-shots
  waiting to be written back).
- `profile_resume` — records again; also what ends a `startPaused`.
- `profile_clear` — forgets what the running collection recorded so far **in
  this run**: the counters' values now are the new zero, and the one-shots
  that had fired are written back. It measures from now on. In a session with
  earlier runs (`appendTo`) their hits stay.
- `profile_snapshot` — writes what was recorded so far into the database and
  returns the status with `lines`, `linesCovered`, `percent`, `newlyRan`. The
  query tools do this by themselves; a snapshot is for another process that
  reads the session, and for the totals in one call.
- A collection that ends while it is paused ends as it stands: what was
  recorded before the pause is its result.

**Control tools** (JSON):

- `profile_start` — `mode`, `include`, `exclude`, `name`, `appendTo`,
  `reference`, `startPaused`, `acceptBreakpointBytesLeftBehind`. Starts a
  collection on the live session (stopped or running). Returns the status.
- `profile_stop` — ends the running collection. Returns the status, with
  `lines`, `linesCovered`, `percent`.
- `profile_pause`, `profile_resume`, `profile_clear`, `profile_snapshot` — as
  above; each returns the status. Refused with the reason when no collection is
  running, and for a pause that is already in force / a resume without one.
- `profile_status` — the collection of this debug session: `state`
  (`collecting`, `paused`, `ready`, `failed`; `idle` with `lastStoredSession`
  when none was started), `sessionId`, `mode`, `armedAtLaunch`, `scope` (the
  rule that decides it, in words), `exactCounts`, `database`, `probes` (line
  records that carry or carried a probe: what the session counts), `hits` (of
  those, the ones that ran so far), `armed` (probes in the program right now:
  counting probes and one-shots), `probeForms` (the probes in the program now
  by form: `retargetedCall`, `jump`, `callForm`, `entered`, and `oneShot`, the
  records on one-shots), `enteredPasses` (passes counted through `entered`
  probes, one debug event each), `parked` (while paused),
  `pending` (modules not fully armed yet: wait for 0 before a run whose first
  lines matter on a 32-bit target), `stops`, `runEndsInSeconds` (a
  `profile_run` with a duration), and `modules` — only the measured ones —
  each with `name`, `state` (`armed`, `partial`, `waiting`, `refused`,
  `notLoaded`), `recordsInScope`, `probes`, `hits`, `loads`, `ms`, `note`.
  `notMeasurable` names modules that have debug information without a line
  table (`.rsm` / `.dcp` only); `modulesWithNothingInScope` counts the rest.
  Once ended: `endedBy`, `exitCode` (when the program ended by itself),
  `lines`, `linesCovered`, `percent`; the three totals also after a snapshot
  or a clear.

**Stored sessions** (the registry of results; none of these needs a debug
session):

- `profile_sessions` — `max` (default 20). The stored sessions, newest first
  (text).
- `profile_archive` — `sessionId`, `name` (default: the date and time). Keeps
  a consistent copy of the session's results as they are now (of a running
  collection: with what it recorded so far), under
  `<session>\archives\<name>.db`. Returns `sessionId`, `archive`, `database`,
  `createdUtc`. **An archive reads like a session**: pass its `database` path
  as `sessionId` to any query tool; its header reads `session=<id>@<name>`.
  The typical use is `coverage_diff` between a session and an archive taken
  before a run.
- `profile_archives` — `sessionId`. The archives of a session with their
  database paths (text).
- `profile_rename_session` — `sessionId` (required), `name` (empty removes
  it). The id never changes; the new name finds the session from then on.
- `profile_delete_session` — `sessionId` (required: there is no default).
  Deletes the session with its archives. Refused for the session of the running
  collection (`profile_stop` first) and while another process has its database
  open; a session is never left half deleted.

`get_debug_session_status` and every snapshot (`get_compact_debug_snapshot`,
the replies of the launch, attach and wait-class tools) carry
`profile: {sessionId, mode, state}` when a collection was started in the
session, so an agent that only debugs still learns one is running.

**Query tools** (text tables; all take `sessionId` — an id, a name only one
session has, or the database path of an archive; default: this debug session's
collection, else the session this server created last, else the newest on
disk). A query about the running collection first writes what was recorded so
far, so results are readable while the program runs or is stopped.

- `coverage_summary` — `by` (`module` | `unit` default | `file` | `class` |
  `routine`), `sort` (`uncovered` default | `percent` | `hits` | `name`), `top`
  (default 40, 0 = all), `filter` (a text the name contains, or a `*` / `?`
  pattern for the whole name).
- `coverage_uncovered` — `file`, `unit`, `routine` (narrow it), `top` (routines,
  default 50). The lines that did not run, per routine, as ranges. Two
  uncovered lines are one range unless a line that RAN lies between them;
  comments and labels do not break a range.
- `profile_annotate_source` — `sourceFile` (required: a name, a path or a path
  suffix), `routine`, `onlyUncovered`, `context` (default 2). The file with the
  hits beside each line.
- `profile_report` — totals, runs, the reference (its binaries, their lines,
  when they were read), modules, the least covered units, notices, and the
  path of the database.
- `coverage_diff` — `other` (required: the session to compare with),
  `sessionId` (the first one), `top` (files, default 20, 0 = all), `filter`.
  The lines that ran in one session and not in the other, file by file. Lines
  are matched by source file and line number, so the two sessions may hold
  different programs; "only A" means the line ran in A and did not run in B,
  whether B has code there or not.

```
A session=20261128-211040-smoke-coverage mode=Coverage state=ready runs=2 name="smoke" lines=27 covered=24 (88.9%)
B session=20261128-211040-smoke-coverage@after_A mode=Coverage state=ready runs=1 lines=16 covered=15 (93.8%)
lines are matched by source file and line number; "only A" = ran in A and did not run in B (or B has no code there); line coverage, not branch coverage
only A: 9 line(s) in 2 file(s); only B: 0 line(s) in 0 file(s); ran in both: 15 line(s)
 only A  only B  file, then the lines  (most differing lines first)
      5       0  C:\src\CoverageAccumOnlyB.pas  (B does not hold this file)
                 A: 14-16, 18-20
      4       0  C:\src\CoverageAccumShared.pas
                 A: 31-33, 35
```

Every table that states a percentage starts with the same three lines: the
session, **what the total is the total of**, and how to read the hits. The
second line is one of:

```
total = lines with code in scope found in the measured modules (no reference: code that no measured module links is not in the total)
total = lines with code in the reference CoverageAccumApp.exe (code that no measured module links counts as not run)
total = lines with code in the reference CoverageAccumApp.exe, plus 4 line(s) found only in the measured modules
```

A reference of several binaries is named `A.bpl + B.bpl`, and `+ N more` past
the third.

The third line says how to read the hits: `hits are exact counts; ...` when
every line that ran was counted, `hits are exact counts, except "N+" = ran, at
least N times (no counting probe fits the line; exactCounts counts it); ...`
when some carry a one-shot, and the stage 1 text (`hits "N+" = ran, at least N
times (one-shot probes do not count); ...`) for a session of one-shots only.

```
session=20261129-064416-CountingSample-coverage mode=Coverage state=ready runs=1
total = lines with code in scope found in the measured modules (no reference: code that no measured module links is not in the total)
hits are exact counts, except "N+" = ran, at least N times (no counting probe fits the line; exactCounts counts it); line coverage, not branch coverage
   lines  covered       %    calls  routine  (by routine, most run first; 12 of 43 rows)
       6        6  100.0%     1973  CountingSample.Fib
      16       16  100.0%       41  CountingSample.Classify
       5        5  100.0%       17  CountingSample.RaiseWhen
     323      266   82.4%           TOTAL (session)
```

The `TOTAL (session)` row is the session's own total, not the sum of the rows
shown (a line belongs to every unit or class one of its instantiations is in,
and `top` / `filter` cut rows). `calls` appears for `by: routine` only.

```
uncovered: 3 line(s) in 3 routine(s), of 10 routine(s) with 31 line(s) of code in the whole session
 uncov  lines  first  routine: lines that did not run
C:\src\CoverageStartSample.dpr
     1      5     48  Coveragestartsample: 51
C:\src\CoverageStartUnit.pas
     1      5     20  ExeUnitValue: 23
```

```
C:\src\CountingSample.dpr  session=20261129-064416-CountingSample-coverage state=ready
hits: exact counts, "N+" = ran, at least N times (not counted); 0 = has code and did not run; blank = no code. 266 of 323 line(s) with code ran (82.4%)
routine "Loops": 1 routine(s) of this file match
  line   hits  source
   116      1  begin
   117     26    for var I := 1 to 25 do
   118     25      Tick(1);
   119      1    var J := 0;
   120     18    while J < 17 do begin
   121     17      Tick(2);
   122     1+      Inc(J);
   123           end;
```

A loop header's count is the sum of its records: the entry and the back edge
(`26` for a loop of 25). `Inc(J)` is too short for any counting probe and
reads `1+`; with `exactCounts` it reads `17`.

A narrowed listing (`routine`, `onlyUncovered`) prints `...` where it skips
lines. When the file changed on disk since the session recorded it, a `note:`
line says so; when the source is not on this machine only the lines with code
are listed.

What is measured, and what is not:

- A line is measured when its line record is **confirmed as the first byte of
  an instruction** by the routine analysis. Records that are not (a unit's
  final `end.` pointing at data, a record in the middle of an instruction) get
  no probe and are no line of the session: they are neither covered nor
  uncovered. `recordsInScope` minus `probes` in `profile_status` is how many.
- The body of an anonymous method is measured on both bitnesses; on x64 it has
  no routine of its own in the debug information and is listed under
  `(outside routines)`.
- Without a reference the total is the lines the measured modules hold: a unit
  no measured module links, and a routine the linker dropped, do not exist for
  it. The second header line says so in every table. Even with one, code the
  reference binary itself does not contain -- a private routine nothing calls,
  a generic nobody instantiates -- is not in the total.
- **A unit's final `end.` on a 32-bit build.** dcc32 gives it a line record
  that can land on the first byte of whatever the linker placed next. When that
  is a routine, the line reads as a line of that routine and as run when the
  routine ran; on x64 the same line is the unit's own start-up code. One line
  per unit at most; it does not move a comparison of two sessions of the same
  programs.
- **The entry stop fires the entry line.** A collection armed with a launch
  records the program's first line at the entry stop, where the thread stands
  on it and has not run it yet.
- A module without TD32, MAP or JDBG line records cannot be measured;
  `profile_status` names it under `notMeasurable` when it has other debug
  information.
- A line the debugger itself runs (an evaluation, a breakpoint condition) is
  not recorded: its probe is put back when the call ends.
- Two different images of the same file name in one process are measured as
  one module.
- Not built yet: the instrumenting profiler, a DDK project as the `reference`
  field of a collection (`coverage_reference` takes one).

### Sampling: where the time goes

`docs/PROFILER_COVERAGE_PLAN.md`, increment 13; mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Sampling profiler". A thread of the server
looks at every thread of the program at a fixed interval and records its stack;
the tables say which routines, lines and call paths the samples fell in.

**Arming.** The same tools as coverage with `mode: "sampling"`: `profile` on a
launch or attach tool, `profile_start`, `profile_run` (`mode` and `intervalMs`
are its arguments). It takes `name`, `startPaused` and **`intervalMs`**
(milliseconds between samples, 1..1000, default 1; the interval really got --
about 1.4 ms for 1 -- is in `profile_status` as `meanIntervalMs` and in every
table's header). `include`, `exclude`, `reference`, `appendTo` and
`exactCounts` are refused by name: a sampler measures the whole process, and
the query tools filter. One collection per debug session: sampling and coverage
are not collected together (each in its own session, one after the other). A
sampling collection writes nothing into the program, so an attach with
`killOnDetach` false needs no acceptance. A session id ends in `-sampling`.

**What a number is.** A sample is one thread at one tick. `incl` counts a
sample once when the routine is anywhere on the thread's stack, `excl` when it
is the leaf. The `_cpu` columns count only the samples of a thread that **ran**
since its previous tick (its cycle counter moved by 50 µs or more) and whose
leaf is not a **wait frame** (`[wait]`: a kernel or message wait of `ntdll` /
`win32u`). A thread that did not run is not suspended: its sample is a wall
sample on the stack it had last time. No sample is taken while the debugger
holds the program -- a stop, a step, an evaluation, a debug event in hand --
so a program that passes a breakpoint that does not stop at a high rate is
sampled only between passes. Every query reads the database, so it works
after the program is gone and from another server process.

| tool | answers |
|---|---|
| `profile_hotspots` | `id incl excl incl_cpu excl_cpu %  routine [wait]`, ordered by `excl_cpu` by default (`exclusive: false` for inclusive, `cpuOnly: false` for wall samples with wait frames shown); `%` is of the column's total named in the header; `top` (30), `filter` |
| `profile_flat` | the same, by inclusive CPU samples; `top` (50), `filter` |
| `profile_tree` | `node depth incl excl incl_cpu excl_cpu  routine`: one root per thread (`thread <tid>`); `nodeId` lists that node's children, largest first, `+` marks a node with children; node ids hold until the next write of a running collection |
| `profile_callers`, `profile_callees` | `id samples  routine`: the routines that stood directly under (callers) or over (callees) `routine` -- a method id from `profile_hotspots`, or a name or `*` pattern (of several, the one with the most samples, and the header says how many matched) -- on a stack, with the samples of each edge |
| `profile_threads` | `tid samples cpu %cpu first_ms last_ms`, and the routine the thread spent most samples in as the leaf |
| `profile_annotate_source` | `line incl excl incl_cpu excl_cpu  source`: excl by the line of the program counter, incl by the line of each frame (a call site, or the line itself); `routine`, `context`; `onlyUncovered` is refused |
| `profile_report` | the ten hottest routines by CPU, the runs, the threads, and the database's path |
| `profile_status` | JSON: `samples`, `ranSamples`, `intervalMs`, `meanIntervalMs`, `timer`, `ticks`, `ticksSkipped`, `captures`, `capturesLost`, `meanCaptureUs`, `threads`, `threadsSeen`, `framesInNoModule`, `samplerCpuMs`, `elapsedMs`, `cycleThreshold`, `wow64Suspend`, `stops` |

`profile_run` answers `samples` and `ranSamples` beside the run's state. A
coverage query tool (`coverage_summary`, `coverage_uncovered`, `coverage_diff`)
asked about a sampling session, or a sampling one about a coverage session,
says which tools read it.

Every table starts with the same header:

```text
session=20261130-132114-SamplingSample-sampling mode=Sampling state=ready samples=4305 cpu=1076 duration=1.5 s
counts are samples (one thread at one tick); incl = routine on the stack, excl = routine on top; cpu, *_cpu = only ticks in which the thread ran and was not in a wait (how: ran = ran, waits included)
how: the program ended; interval 1 ms asked, 1.398 ms got (high-resolution waitable timer); ticks 1079, skipped 2 (debugger holding the program or paused); samples 4305, ran 1079 (wait frames included); captures 1083, lost 0, 22.7 us each; frames in no module 1; sampler cpu 27 ms in 1551 ms
```

Two counts of "the thread ran", told apart: the header's `cpu` (and every
`*_cpu` column) leaves out the samples whose leaf is a wait frame; the `how:`
line's `ran` (and `ranSamples` in `profile_status` / `profile_run`) counts every
sample of a thread that ran since its previous tick, waits included, and is
known before the frames are named. Both used to be called cpu: a field test
read `cpu=1997` in the header and `cpu 3395` below it for the same session.

**Naming.** A frame is named from its module's code map (routine, source file
and line, the same routine rows a coverage session has), else the export at or
below it (`ntdll.dll!NtWaitForSingleObject`; a Delphi package's mangled export
as the routine is written, `vcl290.bpl!Vcl.Controls.TControl.Click`), else
`<module>!(no symbols)`;
code of no module is `(code in no module)`. A package unloaded during the
collection is named from its file. A frame inside a counting probe's
trampoline is the probe's line.

**Cost** (x64 / x86): one capture 23 / 45 µs; the sampler thread 2 to 4 % of a
core at 1 ms; a single-threaded program 2 to 10 % slower than under the
debugger alone, one whose threads contend for a lock more (eight workers on
the memory manager: +24 %).

### Routine timing: calls and time per routine

`docs/PROFILER_COVERAGE_PLAN.md`, increment 14; mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Routine timing". A runtime loaded into the
program (`DelphiProfRt64.dll` / `DelphiProfRt32.dll`, beside the server) is
called at the entry and at the exits of every routine in scope, and keeps per
thread and per call path the calls and the time.

**Arming.** The same tools with `mode: "timing"`: `profile` on a launch or
attach tool, `profile_start`, `profile_run`. It takes `include`, `exclude`,
`name`, `startPaused`, `level` (`"line"`: time per source line as well,
increment 15, both bitnesses) and `acceptBreakpointBytesLeftBehind` (required in a
process attached with `killOnDetach` false: the entry and exit patches stay
if the debugger dies); `appendTo`, `reference`, `exactCounts` and `intervalMs`
are refused by name. The runtime is loaded at a stop: a launch or attach
armed with it loads it at its first stop (`profile_run` stops at the entry for
that and goes on by itself); `profile_start` needs the debuggee stopped. The
scope is coverage's: routines with a line in the source files under
`sourceRoot`, or the `include` list. A session id ends in `-instrumenting`;
`session.mode` is `Instrumenting`, as in the reference profiler.

**What a number is.** Elapsed time between a routine's entry and its return,
in the thread that ran it, from the processor's time stamp counter (the
collection is refused on a processor whose counter is not invariant). `total`:
the routine and its callees, each activation once (a recursive routine's inner
levels are inside its outer ones). `self`: total minus the timed callees
(untimed code -- the RTL, the system -- stays in self). `avg` = total / calls;
`min` / `max`: one activation's total. `exc`: activations an exception unwound
past the routine's exit. The probes' own cost (about 55 ns per call on x64,
66 on x86) is in the figures.

| tool | answers |
|---|---|
| `profile_timings` | `id calls total_ms self_ms avg_us min_us max_us exc  routine`; `sort` total (default), self, calls, avg, max; `top` (30), `filter` |
| `profile_tree` | `node depth calls total_ms self_ms  routine`: one root per thread (its total the sum of its children's), `nodeId` expands a node |
| `profile_report` | the fifteen routines with the most self time, the runs, the threads and their calls, the database's path |
| `profile_status` | JSON: `runtimeLoaded`, `runtime`, `arenaKB`, `loadMs`, `routinesTimed`, `routinesNotTimed`, `returnAddressReplaced` (x86), `sites` (`jump`, `callForm`, `retargetedCall`, `refused`), `level`, `lines` at level line (`withSite`, `openedByEntry`, `passedAtExit`, `withoutEvent`, `passes`, `passesOutsideFrame`), `threads`, `enters`, `calls`, `exceptionLeaves`, `nodes`, `notRecorded` (`noThreadSlot`, `noNode`, `tooDeep`, `reentries`, `exitsWithoutFrame`), `ticksPerUs`, `modules`; `waiting` while the runtime waits for a stop |
| `profile_annotate_source` | level line: the source with `line hits self_ms total_ms` beside each line; `routine` and `context` narrow it. A session timed per routine is refused, saying so |

A coverage or sampling query tool asked about a timing session says which
tools read it. `profile_run` answers `routinesTimed` and `calls`.

**Time per line** (`level: "line"`). Every line of a timed routine that a
cheap probe fits (a retargeted call, a jump, the call form) reports its pass to
the runtime; the routine's `begin` is opened by its entry, its `end` passed at
its exit. `hits`: passes (as coverage counts them: a `for` header counts its
entry and every back edge). `self`: from the line's pass to the next line of
the same activation of the routine, timed callees left out (untimed code, the
RTL included, stays in it). `total`: the same with the callees, counted for the
outermost activation of the line on a thread only, so a line that recurses into
its own routine is not counted twice. A line no probe fits shows blank: its
time is in the line before it. A pass of a line whose routine is not the
thread's top frame (a `finally` block the system unwinder runs during an
exception; on x86 also the lines of an `except` handler, which Delphi runs on
the exception dispatcher's stack) counts as a pass with no time
(`lines.passesOutsideFrame`). On x86 the `end` of a routine timed through its
return address is passed by the runtime's thunk. About 17-33 ns per line pass
on x64 and 22-45 ns on x86 (`TimingCost -run -line`), in the figures: a program
made of short lines in hot loops runs tens of times slower (29x / 27x for
`PrebuildIdx -verify`), so narrow the scope to the routines the routine level
named.

```text
TimingSample.dpr  session=20261130-183137-TimingSample-instrumenting state=ready level=line
   256         30       0.001       0.001  begin
   257         30       0.001       0.001    Inc(GLineWork);                     // LINE:LW_COUNT
   258         30       0.317       0.317    SpinWork(LINE_UNIT);                // LINE:LW_ONE
   259         30       0.948       0.948    SpinWork(3 * LINE_UNIT);            // LINE:LW_THREE
   260        240       0.005       0.005    for var I := 1 to LINE_LOOP do      // LINE:LW_LOOP
   261        210       0.004       0.004      Inc(GLoopBody);                   // LINE:LW_LOOP_BODY
   262         30       0.007       0.638    LineCallee;                         // LINE:LW_CALL
   263         30       0.000       0.000  end;
```

```text
session=20261130-143321-TimingCost-instrumenting mode=Instrumenting state=ready routines=11 calls=737 duration=0.1 s
times are elapsed (rdtsc), probe cost included; total = routine and its callees, each activation once (recursion not counted twice); self = total minus timed callees; avg = total / calls; min / max = one activation; exc = activations left by an exception
how: the program ended; 3.400 ticks per ns; threads 1, nodes 21 of 524288; dropped: no thread 0, no node 0, too deep 0, re-entries 0, exits without a frame 0, lost returns 0
   id     calls    total_ms     self_ms    avg_us    min_us    max_us   exc  routine   (ordered by total)
   15         1       1.237       0.017    1237.0    1237.0    1237.0     0  TimingSample.RunCalls
    9        25       1.172       0.003      46.9      34.8     107.1     0  TimingSample.Catcher
    8        25       1.169       0.005      46.8      34.7     106.0    25  TimingSample.PassThrough
    7        25       1.164       1.164      46.6      34.7     103.0    25  TimingSample.Raiser
    4        50       0.036       0.019       0.7       0.6       7.2     0  TimingSample.Outer
    1       330       0.009       0.009       0.0       0.0       2.3     0  TimingSample.Leaf
```

**What is not timed** (`routinesNotTimed`): a routine too short for two
patches, on x64 a routine one of whose exits takes no patch, and on x86 the
bodies of anonymous methods (only a MAP names their entry, and nothing in the
code proves it). A routine without a frame whose first instruction is followed
by a call is entered through that call, retargeted, on both bitnesses; on x64
an anonymous method's body (known from `.pdata`) is timed as a routine named
`<unit>.anonymous method at line N`. On x86 a routine whose exit takes no patch
is timed through its return address (`returnAddressReplaced`): while such a
frame lives, the program's own stack traces show the runtime's thunk
(`DelphiProfRt32.dll`) in place of that routine's caller. The debugger's call
stack, its steps and the sampler map it back to the caller.

No raw DAP identifiers cross the boundary: frames carry a semantic `index`,
breakpoints a `file|line` id, variables a formatted value.

## Typical workflow

1. `list_debuggable_processes` → find or confirm a target (or skip for launch).
2. `launch_debuggee { program, sourceRoot }` → stops at entry.
3. `set_breakpoint { sourceFile, line }`.
4. `continue_and_wait` → snapshot at the breakpoint.
5. `get_call_stack`, `get_locals`, `evaluate_expression`.
6. `step_over` / `step_into` / `continue_and_wait` to progress.
7. `terminate_debuggee` (launched) or `detach_debugger` (attached).

Coverage of one run:

1. `profile_run { program, sourceRoot }` → the program runs to its end with
   every line in scope armed; `run: "ended"` with the totals, or
   `run: "running"` after `waitSeconds`, then `profile_wait` until it ends.
2. `coverage_summary` → which units are least covered; `coverage_uncovered
   { unit }` → the line ranges a test still has to reach;
   `profile_annotate_source { sourceFile, routine }` → the source with `1+` /
   `0` beside each line.
3. `profile_report` for the overview and the path of the database;
   `profile_sessions` for the earlier ones.

Coverage of a project by its test programs:

1. `coverage_reference { name: "my project", binaries: [the project's built
   package or executable], sourceRoot }` → a session that holds every line of
   the project, none covered.
2. `profile_run { program: <test program>, sourceRoot, appendTo: <sessionId> }`
   for each test program.
3. `coverage_summary { sessionId }` → the percentage of the project's lines;
   `coverage_uncovered` → what no test reaches.
4. `profile_archive` before a change, `coverage_diff { other: <archive path> }`
   after the next run → what the change gained or lost.

Coverage while debugging: `launch_debuggee { ..., profile: {"mode":"coverage"} }`
stops at entry with every line in scope armed (or `profile_start` on a live
session, to measure from then on); `continue_and_wait`, breakpoints and steps
work as without it; `profile_pause` / `profile_resume` leave a stretch out;
`profile_stop` ends it while the program runs.

## Current limitations (Phase A)

- **Multi-module / BPL** targets are supported: when a package (`.bpl`/DLL) loads
  at runtime, its symbols (TD32 in the module, plus adjacent `.map`/`.rsm`/`.dcp`
  sidecars) are loaded and breakpoints set in its units plant once it is in
  memory. Sidecars are auto-discovered next to the module. Load is currently
  synchronous and eager (every sidecar-bearing module when breakpoints exist);
  a source-membership gate to avoid loading unrelated packages is a follow-up.
- Nested variable expansion covers **class fields, records, and dynamic arrays**
  (`expand_variable`; array elements carry their own handles). Getter-backed
  **properties** and **Variant arrays** are not yet expanded.
- `attach_to_process` is implemented (pid, ambiguous-name rejection, pre-attach
  architecture gate) and stops the program (`TMcpAttachTests`, both bitnesses,
  against a program the test started itself: no privilege is needed for that).
  Attaching to a process found by NAME is covered by an elevation-gated test
  (`DebugActiveProcess` on another user's process needs `SeDebugPrivilege`),
  exercised when the runner is elevated and skipped otherwise.

These are tracked for the next phase. The DAP adapter is unaffected by any of the
above — it is untouched by the MCP work.

## Design decision: no `get_scopes` / `get_arguments` (recorded 2026-08-08)

Both are intentionally absent. The neutral model exposes a direct `get_locals`
plus opaque variable handles instead of scope-reference indirection, and arguments
are not reliably separable from locals without parameter metadata — DAP does not
separate them either, so the indirection would buy nothing and imply a distinction
the debug info cannot back.
