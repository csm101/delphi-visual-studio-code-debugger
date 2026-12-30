# PROJECT_STATE

High-level permanent state of the Delphi Win64 DAP debugger for VS Code.
Transient task cursors live in `TASK_RESUME.md`, not here.

## Architecture status

```
VS Code  ── DAP (JSON over stdio) ──>  VisualStudioCodeDelphiDebugger.exe  ── Win32 Debug API ──>  Debuggee.exe
```

- `VisualStudioCodeDelphiDebugger\VisualStudioCodeDelphiDebugger.dpr`: entry point, message loop.
- `DebuggerCore\DapProtocol.pas`: DAP framing (`Content-Length`), JSON I/O, log file.
- `VisualStudioCodeDelphiDebugger\DapServer.pas`: request dispatcher (launch, breakpoints, stepping,
  stackTrace, variables, evaluate, setVariable).
- **Two frontends over one core.** `DebugSession.pas` (`TDebugSession`) is a
  JSON-free core facade that owns the engine + symbols + `TSourceResolver` +
  a `TDebugSessionState` machine and returns the neutral records in
  `DebugSessionTypes.pas`. Two frontends sit on it: `TDapServer` (VS Code / DAP)
  and `TMcpServer` (`McpServer.pas`, `McpJson.pas`, `McpToolSchemas.pas`) — a
  Model Context Protocol stdio server (`DelphiDebuggerMcp.exe`, `scripts/build_mcp.bat`)
  exposing semantic tools to an autonomous agent (Claude Code). `ProcessEnum.pas`
  backs process listing + a pre-attach architecture gate. See `MCP_SERVER.md` and
  the "Two frontends" section of `DAP_DEBUGGER_ARCHITECTURE.md`. Status: the MCP
  frontend covers a monolithic-target vertical slice + most inspection and is the
  first consumer of `TDebugSession`; `TDapServer` is not yet rewritten onto the
  facade (Phase B). Tests: `DebuggerTests\DebugSessionTests.pas` (protocol-free),
  `DebuggerTests\McpE2ETests.pas` (end-to-end over MCP stdio).
- `DebuggerCore\DebugTarget.pas`: target-agnostic
  `IDebugTarget` interface and the shared types (`TStopReason`,
  `TRegisterSnapshot`, `TLocalValue`, `TStackFrame`, `TBreakpointRec`,
  `TBpSpec`, `TCommand`, callback signatures). DapServer + ExprEval
  talk only to `IDebugTarget`; concrete back-ends register themselves
  by implementing it.
- `DebuggerCore\WinDebuggerBase.pas`: Windows debug loop, INT3 plant/remove,
  single-step, thread context hijack for synthetic remote calls,
  StackWalk64-based unwinding. `TWinDebugger = class(TInterfacedObject,
  IDebugTarget)` — lifetime managed by the interface refcount. Architecture
  neutral except for a virtual seam, of which it is also the x64
  implementation.
- `DebuggerCore\WinDebuggerX86.pas`: `TWin32Debugger = class(TWinDebugger)` —
  debugs a 32-bit (WOW64) target from the same 64-bit adapter. Overrides only
  the seam (target layout, stack-walk machine type, WOW64 thread context,
  prologue decode, offset bases, synthetic-call ABI) and inherits the event
  loop, breakpoints, stepping, module handling and the synthetic-call pump.
  The class is chosen in `TDebugSession.BuildAndWireDebugger` from the target
  PE's `IMAGE_FILE_HEADER.Machine`. See "Target architecture" in
  `DAP_DEBUGGER_ARCHITECTURE.md`.
- `DebuggerCore\TargetLayout.pas`: `TTargetLayout` — the DEBUGGEE's pointer
  size, dynamic-array header shape and VMT slot offsets, as a plain data
  record (a virtual call per pointer would shatter bulk reads into syscalls).
  `SizeOf(Pointer)` describes the adapter, not the process being decoded.
- `DebuggerCore\MapFileReader.pas`: parses Delphi `.map`, RVA <-> source line.
  Still used for nested-procedure parent linkage (`_ZZ` mangled publics) and as
  a secondary line/function provider. BPL candidate detection no longer depends on MAP.
- `DebuggerCore\TD32FileReader.pas`: Borland TD32 reader for the `.debug`
  PE section emitted by `dcc64 -V`. Implements ISourceLineProvider + IFunctionNameProvider +
  IGlobalSymbolProvider + ILocalSymbolProvider (last one gated by `ExposeLocals` so RSM keeps
  primacy for variable typing) + IClassMemberProvider + IEnumInfoProvider +
  IMethodSignatureProvider (`TryGetMethodParams`: on-demand decode of a class
  method's declared params via FIELDLIST -> LF_METHOD -> LF_METHODLIST ->
  LF_MFUNCTION -> LF_ARGLIST; used to surface anon-method-body params).
  Now parses the SST_TYPES / SST_GLOBAL_TYPES type tables (LF_POINTER /
  LF_CLASS / LF_STRUCTURE / LF_ENUM / LF_PROCEDURE), so globals and
  locals carry resolved TypeHints (`Globals : TGlobals`) without
  relying on a live VMT or RSM fallback. FIELDLIST sub-record decoding
  is deferred (Borland $0030..$003A leaves; tracked in
  `KNOWN_UNKNOWNS.md`). Registered before MAP in the provider chain.
  Also reads an EXTERNAL `.tds` (dcc64 -VT) via `LoadFromTdsFile` when the exe has
  no embedded `.debug` (second file mapping for the CodeView blob + the companion
  exe's PE section table; `.tds` offsets are ImageBase-biased, handled by
  `SegOffsetToRva`). Stale-gated. See `DEBUG_INFO_FORMATS_TODO.md` (P3, DONE).
  See `TD32_FORMAT_NOTES.md`.
- `DebuggerCore\RsmFileReader.pas`: reverse-engineered Delphi `.rsm`/`.dcp` reader
  for type/local/global metadata (`TRsmFile` parses BOTH formats). NO LONGER
  REQUIRED for a mono exe -- see "RSM is optional" below. Still the reader for a
  BPL's `.dcp` (the package's rich debug info).
- `DebuggerCore\JclDebugReader.pas`: JCL (JEDI Code Library) debug-info provider.
  Reads the MAP-derived symbol table JCL stores as a linked `JCLDEBUG` PE section
  or a sidecar `.jdbg`, via JCL's `TJclBinDebugScanner`. Implements
  ISourceLineProvider + IFunctionNameProvider (address->location + proc name),
  registered BELOW TD32 and ABOVE MAP. No line->address (BP binding stays on
  TD32) and no `_ZZ` nested-proc linkage (JCL drops the mangled EH publics).
  Opt-in via the `JCL_DEBUG` define, DEFAULT ON; `-D JCL_DEBUG_OFF` compiles it
  out with zero JclDebug dependency. See `DEBUG_INFO_FORMATS_TODO.md` (P1, DONE).
- `DebuggerCore\DebugInfoSet.pas` / `DebugInfoTypes.pas`: aggregate debug info
  view consumed by the rest of the adapter.
- `DebuggerCore\DelphiValueReaders.pas`: leaf value
  readers / formatters extracted from `DapServer` to shrink the god-class.
  `TDelphiValueReader` (Variant decode `FormatVariantAt` / `LooksLikeVariantAt`,
  Delphi long-string + null-terminated readers, interface-reference recovery)
  plus standalone `FormatFloatNicely` / `FormatDelphiDateTime` /
  `FormatHexAscii` and the `var*` VType constants. Depends only on
  `IDebugTarget` + `TDelphiRtti`; no callback into `DapServer`. The `Readers`
  getter in `DapServer` creates it lazily and refreshes Debugger/Rtti on each
  access. `FormatLocalValue` / `FormatTyped` / `FormatLocalType` stay in
  `DapServer` (they drive the variables view) and call into this unit.
  Stage 1 of the `DapServer` de-god-classing (4894 → ~4350 lines).
- `Debugme.dpr`: trivial test target. Extended on demand to validate features.
  It runs to completion in well under a second, so `--attach-demo` exists to make
  it attachable: it loops raising and catching the exception named in
  `Debugme.ExceptionSettings.json`, the repository's worked example of a
  project-scoped rule file. A normal run is unaffected.
  Never used as ground truth — every feature must work on real Delphi Win64
  binaries.
- `DebuggerTests\`: DUnitX integration test suite. Launches the adapter,
  exercises BPs / locals / step / globals / evaluate.
  Run with `cmd /c "C:\Athens\GitHub\Win64Debugger\DebuggerTests\build_and_run.bat"`.
  Current status (v0.9.3): **1430 found / 1426 pass / 0 fail / 4 ignored**,
  in ~80 s (~12 s build + ~68 s of tests across 8 concurrent worker processes).
  Set `RUNTESTS_JOBS=1` for the sequential path — same results, ~440 s. See
  "Parallel execution" in `CLAUDE.md`.
  Attach/detach tests self-skip when SeDebugPrivilege
  isn't held; run elevated to exercise them. The count includes the TD32
  + RSM reader unit tests (`TD32ReaderTests`, `RsmReaderTests`), the
  code-review regression tests (`BugRegressionTests`) and the DAP
  integration surface. NOTE: new test fixtures must be registered in
  their unit's `initialization` (`TDUnitX.RegisterTestFixture`); RTTI
  discovery alone does not see otherwise-unreferenced fixture classes.
  - **Dual-scenario parity (monolithic exe + runtime BPL).** Every DAP
    integration test runs TWICE: `TDebuggerTests` launches the monolithic
    `TestTarget.exe`; its subclass `TDebuggerTestsBpl` (overrides
    `Scenario`->`tsBpl`, registered explicitly) launches `TestHost.exe`, which
    `LoadPackage`s `TestSubject.bpl`. The subject code is compiled ONCE into
    `TestTarget\TestTargetCore.pas` and linked into BOTH the exe and the BPL,
    so the same markers/values exercise both layouts. Tests route their launch
    through the scenario-aware `LaunchTarget` helper (which, under `tsBpl`,
    points at `TestHost.exe` and injects the `TestSubject.bpl` module ahead of
    any extra runtime packages the test loads). Genuinely exe-only cases
    (program-main-block RSM inline locals at `MAIN_*` markers, attach) self-skip
    under `tsBpl` via `SkipIfBpl` / a `StartSession` auto-skip. Build of the
    host+BPL is wired into `build_and_run.bat` via `build_host.bat`.
  - **Win32 coverage (`TWin32RunControlTests`).** `build_target.bat`,
    `build_host.bat` and `build_package.bat` also produce
    `TestTarget\Win32\Debug\` and 32-bit `TestSubject.bpl` / `TestHost.exe`
    from the SAME sources via `dcc32` — a behavioural difference is then the
    debugger's, not the fixture's. The `.cfg` files are not forked: `dcc` reads
    the config first and the command line second and the last `-E` / `-NU` /
    `-LE` / `-LN` wins, so the output is redirected by override rather than by
    a duplicate config that would go stale unnoticed. Deliberately a separate
    fixture, not a bitness subclass of `TDebuggerTests`: most of those tests
    assume features that arrived incrementally, so subclassing would have
    landed a large block of red that communicates nothing. Where a value
    legitimately differs per bitness (`NativeUInt`, addresses) the tests
    compare the SHAPE against the 64-bit control, and assert the difference
    where it is real — with a guard that fails if the member disappears from
    the fixture, so the check cannot go vacuous.
  - **`RUNTESTS_ONLY` env var** filters `RunTests.exe` to tests whose full name
    contains the substring (case-insensitive), for fast iteration on a subset
    instead of the full doubled suite. Inert when unset; full-suite behavior is
    unchanged.

VS Code side:
- `install\local.delphi-win64-debug\package.json`: the single canonical
  extension manifest. Registers the `delphi-win64` debug type, declares the
  full launch-config schema (including `exceptionRules`), and references the
  adapter via the relative path `./VisualStudioCodeDelphiDebugger.exe`. No
  `main` field, so no `extension.js` is required. Installed by
  `install\Install.exe`, which packages it into a `.vsix` and installs via
  `code --install-extension` (required on VS Code 1.96+; folder copy is no
  longer loaded), or `scripts/install-dev.bat` (points at build output).

IDE integration:
- `C:\Athens\sharedlibraries\shareddesign\IdeHooks\DGVisualStudioCodeIntegration.pas`
  (a separate proprietary repository on the maintainer's machine, not present in
  a fresh clone of this project):
  Delphi IDE plugin (installed via `IdeHooksD26/D28/D29.dpk`) that adds an
  "Open in Visual Studio Code" action (Ctrl+\) to the Tools menu.
  On trigger: saves all modules, generates/updates the `.code-workspace` (or
  `.vscode/settings.json` for folder mode), writes `launch.json` and
  `tasks.json`, then opens VS Code reusing an existing window for the same
  workspace or opening a new one.
  Generated `launch.json` config fields for `.dpr` projects:
  `type: delphi-win64`, `program`, `mapFile`, `rsmFile`, `sourceRoot`,
  `sourceSearchPaths` (collected from project DCC_UnitSearchPath + global
  Win64 registry library paths). For `.dpk` packages: adds `modules:
  [{name, map}]` and uses the configured host application as `program`.
  `sourceSearchPaths` always starts with `${env:BDS}/source`.

## What works in which configuration

`WHAT_WORKS_WHERE.md` is the per-configuration matrix: monolithic exe vs.
package host, crossed with x64 vs. x86, with every cell either measured or
explicitly left blank. Read it before answering "does the debugger support X" —
the answer usually depends on the configuration, and more often on whether the
module you are standing in carries debug information at all.

## Implemented features

Exception rules through MCP (2026-11-09, requested by the session building the
GlassBox app-automation component):
- **The MCP server applies exception rules -- the agent's, and only those.**
  Before, no MCP tool filled the rule table at all: the only way for an agent to
  see a handled exception was a break filter, which stopped the main thread of
  the application it was driving. Every launch / attach tool now takes
  `exceptionRules` (inline) or `exceptionRulesFile` (a file the agent names, read
  once by the call), strictly validated; `set_exception_rules` replaces them on
  the live session. The VS Code rule files (`<Project>.ExceptionSettings*.json`,
  the machine-wide `exceptionRules.json`) are deliberately NEVER read by the MCP
  server: they are the human's preferences for debugging by hand, and parallel
  agent sessions may need different rules. New tools: `set_exception_rules`,
  `get_exception_rules`, `get_exception_log` (class, message, code, raise site and
  frames of every `log` / `logStack` match, as data). The attach tools accept
  `exceptionFilters` too, and `exceptionFilters: []` is no longer read as "not
  given": like `set_exception_filters` with `[]` it disables every exception stop,
  `unhandled` included. `["unhandled"]` is the setting that keeps crash stops.
- **A logged exception is debugger output, not program output.** The engine
  reports it structured (`IDebugTarget.OnExceptionLogged`); its text goes to
  `get_debugger_output` and, in VS Code, to the Debug Console as `console`
  instead of the program's `stdout`.
- Rule parsing and the VS Code rule-file chain moved out of `DapServer` into
  `DebuggerCore\ExceptionRuleFiles.pas`; the MCP server uses only the parser. Mechanism in
  `DAP_DEBUGGER_ARCHITECTURE.md` "Per-exception rule engine"; tests in
  `TEST_CATALOG.md` F.2 / F.3.

A console debuggee has standard handles of its own (2026-11-08, reported from a
session building an MCP server for driving Delphi apps):
- **A launched console program no longer shares the DAP / MCP protocol
  channel.** Windows gave it the debugger's own stdin and stdout, so its writes
  landed between protocol messages and its reads consumed client requests. The
  report was `continue_and_wait` never returning, not even at its timeout, when
  `GlassboxTests.exe` (a DUnitX console runner) stopped on a first-chance
  exception: the reply arrived glued behind the runner's unterminated output and
  the client dropped it. The same corrupted the DAP channel of any console
  program debugged from VS Code. Now a console image (PE `Subsystem` = CUI) gets
  stdin from the NUL device and stdout + stderr into a pipe the engine drains
  into the program output: DAP `output` events (category `stdout`) and MCP
  `get_debuggee_output`. GUI programs are unchanged. Mechanism in
  `DAP_DEBUGGER_ARCHITECTURE.md` "Debuggee standard handles"; tests in
  `TEST_CATALOG.md` section Z, on the new fixtures
  `DebuggerTests\TestTarget\StdioConsoleSample.dpr` / `StdioGuiSample.dpr`;
  diagnostic probe `DevTools\McpStdioProbe`.
- **MCP `pause_execution` / `wait_until_stopped` on a debuggee already stopped
  answer at once** with the current snapshot. They used to wait for a next stop
  that never came and answer only at the timeout (30 s for `pause_execution`),
  which in the same report looked like a second hang. Test:
  `McpE2ETests.PauseAndWait_WhenAlreadyStopped_AnswerAtOnce`.
- **Output of a function the debugger calls is no longer lost or blocking.** A
  synthetic call (an evaluation that invokes a function or getter) pumps debug
  events on its own, and that pump neither read the stdio pipe nor kept
  `OutputDebugString` text: a console callee writing more than 64 KB blocked
  until the call's watchdog failed the evaluation, and debug strings were
  dropped. The pump now drains the pipe, and both kinds of output are held for
  the call's duration and reported when it ends. Test:
  `McpE2ETests.ConsoleDebuggee_OutputOfAnEvaluatedCall_IsReported`.

Synthetic-call results are released (2026-10-31):
- **What an evaluation's function call returns is released when the debuggee
  next runs**: strings, BSTRs, interfaces and Variants, through the debuggee's
  own RTL finalizer in the callee's module (`RetainCallResult`,
  `ReleaseSyntheticCallLeftovers`). Before, every evaluation leaked its result
  for the life of the process, and an interface result kept its object alive.
  Also released before a breakpoint auto-continues (false condition, logpoint)
  and before a clean detach. Strings the debugger builds (literal arguments,
  concatenations) share 64 KB regions freed at the same moment, instead of one
  64 KB reservation each, never freed. Dynamic arrays and managed records are
  still not released (`KNOWN_UNKNOWNS.md`). Test:
  `McpE2ETests.CallResults_*ReleasedWhenTheDebuggeeResumes` (x64 + Win32) on
  `DebuggerTests\TestTarget\CallResultSample.dpr`; mechanism in
  `DAP_DEBUGGER_ARCHITECTURE.md` "What a synthetic call leaves behind".

Long strings and memory blocks over MCP (2026-10-31):
- **`maxStringLength` on `get_variable` / `evaluate_expression`** (default 4096,
  ceiling 1 048 576, out of range = tool error) raises the single truncation
  limit of every string reader (`TDelphiValueReader.MaxStringLength`, owned by
  `TDebugSession.MaxStringLength`) for that request only, restored in a
  `finally`; DAP, hover and the list tools keep 4096. Above 4096 a header
  length is believed only when the header is plausible and
  `IDebugTarget.IsRangeReadable` (`VirtualQueryEx`) confirms the memory;
  otherwise the default applies and the marker says `length not trusted`.
  Reads are chunked (`DebugTarget.ReadMemoryPrefix`, 64 KB, page-by-page
  fallback) so a partial read keeps what it got; a cut never splits a
  surrogate pair, a UTF-8 sequence or a DBCS pair.
- **`read_memory`**: `count` up to 1 048 576, partial reads (`partial`,
  `failedAt`), `format` `utf16`/`utf8`/`ansi` (+ `codePage`, `stopAtNull`);
  `hex` output unchanged. No tool declares
  `_meta["anthropic/maxResultSizeChars"]` (0.8.0 did, on these three):
  Claude Code then saves a large result to a file the model reads in pieces,
  instead of putting up to 500 000 characters straight into its context
  (`MCP_SERVER.md`, "Result size").
- Defects fixed on the way: an AnsiString-family string over 4096 bytes
  rendered as `''`; a PAnsiChar/PWideChar longer than one 256-element chunk
  kept only its last chunk, carried no marker at the limit, and failed when the
  fixed chunk crossed into an unreadable page; the `…` of every truncation
  marker compiled as `â€¦` (the unit has no BOM; now `#$2026`); the by-name
  `WideString` fallback read a BSTR with the UnicodeString rule.
- Tests: `TStringReaderLimitTests` (fake memory), `McpE2ETests.LongStrings_*`,
  `ReadMemory_*`, `ToolSchemas_NoResultSizeMeta_*` on the new fixture
  `DebuggerTests\TestTarget\LongStringSample.dpr`. Contract in `MCP_SERVER.md`
  "Long strings and memory blocks".

Step isolation (2026-09-06, found during the DDK live verification, not a
regression):
- **A step keeps every other thread frozen for the whole step, stepped-over
  calls included, and releases them only on a detected deadlock**: Wait Chain
  Traversal on the stepping thread ending on a frozen thread (released at
  once, lock and thread named), or a CPU-idle wait on an unowned object lasting
  `stepIsolationReleaseMs` (default 3000; `0` never releases; `stepIsolation:
  "none"` never freezes). The detector can be switched off and on during a
  session (command "Toggle Auto-Release of Frozen Threads", custom request
  `delphiSetStepIsolationRelease`, MCP `set_step_isolation_release`, state in
  `get_debug_session_status`). Pause releases everything before the break-in.
  Every release is announced in the debugger output. Tests:
  `StepOver_CallWaitingOnAnotherThread_Completes` (x64 + Win32),
  `StepOver_CpuBoundCallee_KeepsOtherThreadsFrozen`,
  `StepOver_CalleeBlockedOnHeldCriticalSection_ReleasedByWaitChain`,
  `StepOver_StrictIsolation_NeverReleases`, `StepOver_IsolationNone_NeverFreezes`,
  `StepIsolation_AttributeResolution`, `Pause_DuringStepOverThatNeverReturns_BreaksIn`,
  `Test_StepProgress_SupersedesAnOpenVariablesBusyPeriod`; mechanism in
  `DAP_DEBUGGER_ARCHITECTURE.md` "Stepping", rules in `TRAPS.md`.

Project knowledge from the `.dproj` alone (MCP server; not in a release yet):
- **`describe_project`, `configure_debug_build`, `build_project`, `build_wait`**,
  and a `.dproj` path accepted by `launch_project`, `attach_to_project`,
  `profile_run` and `coverage_reference`, with `platform`, `config`, `delphi` and
  `hostApplication`. MSBuild evaluates the project; the Delphi version is decided
  from evidence and asked for when the evidence does not decide. Mechanism in
  `DAP_DEBUGGER_ARCHITECTURE.md`, "Delphi projects without the IDE"; tools in
  `MCP_SERVER.md`, "Delphi projects"; tests in `TEST_CATALOG.md`, "BG".

Project knowledge from delphi-devkit (DDK):
- **A configuration names a DDK project and nothing else** (`ddkProject`, or
  `delphiProjectFile` without `program`). The extension's configuration
  provider (after variable substitution) obtains the debug target from the DDK
  extension's command, else from `ddk.exe` (`DDK_EXE`, PATH, the packaged
  extension's bundled copy), and fills `program` (the Host Application for a
  package / DLL), `mapFile` / `rsmFile`, `sourceRoot`, `sourceSearchPaths`,
  `modules` (only those with a binary), `args`, `delphiProjectFile`, and for
  an attach `processName` (then the existing picker). A value the user wrote is
  never overwritten; a non-Windows target is refused with DDK's warning text;
  other warnings are notifications. Pure mapping in `ddkTarget.js`, tested in
  `install/extension-tests/test-ddk-target.js`; the provider and the old-copy
  warning in `test-ddk-provider.js`.
- **MCP `launch_project` / `attach_to_project`**, given a DDK id or name, run `ddk.exe debug-target`
  and map the reply through `MCPDebugger\DdkTarget.pas` onto the same
  `TLaunchOptions` / `TAttachOptions` the launch.json reader produces
  (`DdkTargetTests.pas` on the fixture; `McpE2ETests.LaunchProject_*` end to
  end through a stand-in `ddk.cmd` named with `--ddk-exe`). DDK's warnings ride
  in the reply as `ddkWarnings`; DDK's errors are the tool error verbatim.
  Project-scoped exception rules are not applied on the MCP side (the rule-file
  loader lives in the DAP adapter; the MCP server has never read rule files).

Installation lifecycle (the MCP server and Claude Code):
- **Claude Code follows the extension, without being asked (2026-10-21, not yet
  released).** The extension activates on `onStartupFinished`, so after an
  update the stable copy `%LOCALAPPDATA%\DelphiWin64Debugger\DelphiDebuggerMcp.exe`
  is refreshed at the next editor start. Once per install of a copy, when the
  `claude` CLI is on PATH and `delphi-debugger` is not registered, it runs
  `claude mcp add delphi-debugger -s user` on that copy (a registration on
  another executable is left alone). A `vscode:uninstall` hook (`uninstall.js`)
  removes the registration, the matching `mcp.json` entries and the stable
  folder when VS Code deletes the uninstalled extension from disk, at a later
  restart (after a CLI uninstall, the second start; measured with VS Code
  1.142, UI path not measured: `TRAPS.md` "Releases").
- **`Setup.exe` respects Marketplace installs.** An editor holding the
  Marketplace copy is left alone (a `.vsix` over it would pin it), a newer copy
  is not downgraded, and the MCP step is skipped when any editor kept its own
  copy. New `Setup.exe --uninstall`. `scripts\register-mcp.ps1` writes VS Code's
  `mcp.json` only with `-VsCode`; `-Unregister <exe>` removes only what points
  at that exe.
- Tests: `install/extension-tests/test-claude-lifecycle.js` (registration rules,
  once-per-install key, uninstall hook against a real temporary profile),
  `test-manifest.js` (activation event, hook declared and shipped), and
  `scripts\smoke_test_setup.bat` (install, `--uninstall`, Marketplace copy, with
  stand-in `claude`/`code` CLIs in `scripts\setup-smoke\`; fails on the released
  0.7.2 `Setup.exe`). Mechanism and rules in `DAP_DEBUGGER_ARCHITECTURE.md` "The
  MCP server's channels"; what these tests do not prove, in
  `TEST_CATALOG.md` "What the suite does NOT prove".

Target architecture:
- **Win32 (32-bit / WOW64) targets — SHIPPED.** One 64-bit adapter binary
  debugs both bitnesses; a 64-bit process can debug a 32-bit one, and the
  reverse is impossible. Working on a 32-bit target and verified against the
  64-bit control: launch, breakpoint binding and firing (including deferred
  binding into a not-yet-loaded package), stepping (into / over), stack unwind
  past recursion with demangled Pascal names and source lines, locals and
  parameters, object expansion (fields, strings, nil references), expression
  evaluation including getter-backed properties (which means the debugger
  hijacks the stopped thread and runs code in the debuggee), and the multi-BPL
  case — a breakpoint inside a runtime package, unwinding across the module
  boundary into the host.
  Synthetic calls return the full float family (`Single`, `Double`, `Real`,
  `Extended`, `TDateTime`, `Currency`) and `Int64` correctly: results come off
  the x87 stack via an `fnsave` capture stub, and out of EDX:EAX for 64-bit
  integers. Variables of the float types that do not fit the 8-byte value slot
  read correctly too — `Extended` (10 bytes of x87 on Win32), `Extended80`
  (10 on both) and the pre-8087 `Real48` (6 on both).
  Synthetic calls also PASS every argument class correctly: Delphi's 32-bit
  `register` convention gives a register slot only to a non-float that fits 32
  bits, and puts everything else on the stack at 4, 8 or 12 bytes without
  consuming a slot.
  The x86 stack walk unwinds every frame from its callee's code (since the
  0.9.4 work on the profiler branch, shared with the sampling walker of
  `SampleWalk.pas`): the path from a frame's address to its routine's `ret`
  gives the return-address slot and EBP after the return, so a FRAMELESS
  routine anywhere on the stack no longer hides its caller, and every frame
  carries its own ESP and EBP for locals and evaluation. The saved-EBP link is
  each frame's fallback; the line-table call-site proof is an extra check.
  Before that, the walk followed the saved-EBP chain and lost the caller of
  every frameless routine except, through a recovery pass, one between two
  framed ones. Constructors are named from the MAP, because dcc32 records no
  declared name for them.
  An interface local is labelled with the CONCRETE class behind it on both
  bitnesses, by decoding the IMT adjustor thunk — three reads at addresses the
  reference itself supplies, no search. The dcc32 encodings were measured
  (`DevTools\Win32ImtThunkProbe.dpr`), not inferred from the x64 ones.
  A nested procedure sees its enclosing routine's variables by bare name, as
  Delphi's lexical scoping says it should. That needed CodeView's `pParent`
  back-pointer: dcc32 emits every proc at top level in the symbol stream and a
  flat `Unit.Inner` in the MAP, so `pParent` is the only record that the two
  routines are related at all (`TD32_FORMAT_NOTES.md`).
- **Limitation:** Win32 locals and parameters are supported for `-$O-` builds
  only; `-$O+` omits the frame pointer routinely. Separately, and on both
  architectures, a synthetic call's argument types come from the calling
  expression rather than the callee's declared parameters, which the debug info
  does not surface. See `KNOWN_UNKNOWNS.md`.

Stepping / control:
- Launch with `DEBUG_ONLY_THIS_PROCESS`, optional `stopAtEntry`.
- Launch (CreateProcess + DEBUG_ONLY_THIS_PROCESS, hidden console) and
  Attach (DebugActiveProcess, requires SeDebugPrivilege; auto-elevation
  via AdjustTokenPrivileges if available). Disconnect mode configurable
  via launch.json `killOnDetach` (default False for attach,
  always-true for launch).
- Architecture check at CREATE_PROCESS_DEBUG_EVENT: the target's image machine
  is read via `IsWow64Process2` (fallback `IsWow64Process`). It predates Win32
  support and is now only meaningful as an assertion that the live process
  agrees with the class chosen from the on-disk PE header — the debugger class
  itself is selected earlier, in `TDebugSession.BuildAndWireDebugger`, because
  `IsWow64Process2` cannot answer until the process exists. The advisory
  `[FATAL]` text (`WarnIfUnsupportedTargetArchitecture` in
  `WinDebuggerBase.pas`) was rewritten with the Win32 work and is accurate: it
  fires only when the live process DISAGREES with the on-disk PE header the
  class was chosen from, and says so — which means the launched image is not the
  one that was inspected. Agreement is the normal case and prints nothing.
- Source-line breakpoints from VS Code gutter, accurate verification state.
- Step over (F10), step into (F11, walks until next source line),
  step out (Shift+F11, uses `StackWalk64` for caller resume RIP).
- Continue (F5), pause (via `DebugBreakProcess` injected breakpoint).
- First-chance exception break with correct `DBG_EXCEPTION_NOT_HANDLED` passthrough.
- Exception filter UI (DAP `setExceptionBreakpoints`): four toggles
  surfaced in VS Code's BREAKPOINTS view — `delphi` (first-chance
  Delphi raises), `av` (first-chance access violations), `all` (every
  first-chance), `unhandled` (second-chance, force-on). Defaults match
  the legacy hardcoded behaviour.
- Per-class refinement of the `delphi` filter via the standard DAP
  `filterOptions` `condition` field: comma- or semicolon-separated
  class-name list (e.g. `EAccessViolation, EConvertError`); empty =
  every Delphi raise. The raised class name is read from the
  TypeInfo Kind+ShortString stored at VMT[-168] (Athens 36 layout —
  see `DelphiRtti.pas` for the full table).
- Per-exception rules, which override the filters on a first-match-wins basis.
  Three scopes, narrowest first: `<Project>.ExceptionSettings.local.json` and
  `<Project>.ExceptionSettings.json`, both next to the `.dpr`/`.dpk`/`.dproj` a
  configuration names via the optional `delphiProjectFile` argument, then the
  machine-wide file. The project files are what let a package carry its own rules
  into whatever host process loads it; without `delphiProjectFile` only the
  machine-wide file applies. Every scope is a file and every file is re-read on
  resume, so edits (and newly created files) apply without restarting.
  `exceptionRules` inside a launch configuration is NOT a scope and is not read.
  See `DAP_DEBUGGER_ARCHITECTURE.md` -> "The precedence chain".
- Set Next Statement via DAP `gotoTargets`/`goto`.

Symbol / source resolution:
- TD32 + MAP based RVA <-> line. TD32 is the primary provider, parsing
  the `.debug` PE section (SOURCE_MODULE / ALIGN_SYMBOLS / GLOBAL_SYMBOLS
  / NAMES subsections). MAP remains required for nested-proc parent linkage
  (`_ZZ` path) used by outer-scope locals in nested frames.
- Itanium-style demangler converts `dcc64`-emitted names (e.g.
  `_ZN10Testtarget7TWidget11DoCalcInt64Ev`) into MAP-style
  `Class.Method` strings, with special-case rewrites for
  `initialization`/`finalization` synthetic procedures (mapped to the
  unit name, which is the key RSM uses for main-block locals).
- ASLR: actual `ImageBase` from `CREATE_PROCESS_DEBUG_INFO` vs preferred base.
- Delphi RTL/VCL source resolution via `sourceSearchPaths` config and the
  `BDS` env var. No hardcoded Delphi install paths.
- Background symbol PREFETCH -- ON BY DEFAULT since 2026-08-29
  (`SYMBOL_PREFETCH=0` turns it off). (`TSymbolPrefetcher` in
  `DebuggerCore\ModuleSymbolLoader.pas`, shared by both frontends). A module's
  readers are built on a worker thread at its LOAD_DLL event and registered on
  the dispatch thread at the next stop, instead of being parsed synchronously by
  the first stop that needs them (98-652 ms per real BPL, TD32 being 68-71% of
  it). Single load path: a module is claimed before the worker starts, the
  dispatch thread steals a still-queued request back rather than waiting for it,
  and no `EnsureModule*` ever parses a claimed module. Provider registration
  stays single-threaded, so `TDebugInfoSet` still needs no lock. Design rules
  and the reason behind each are in `DAP_DEBUGGER_ARCHITECTURE.md` -> "Symbol
  prefetcher". `SYMBOL_PREFETCH=0` restores the purely lazy behaviour.
  It was disabled for a period over an unexplained intermittent request timeout
  in the BPL fixture; that stopped reproducing after the TD32 reader work, and
  three consecutive clean full parallel runs are what turned it back on.
- DAP emits `invalidated(stacks)` when prefetched symbols register while
  stopped, so a stack drawn with nameless frames refills without user action.

Memory inspection:
- **A memory view of the extension's own** (`install\local.delphi-win64-debug\
  memoryView.js`, command `View Memory (Delphi)`, an inline icon on a Variables
  or Watch row). It exists because the editor's built-in pane is a file
  abstraction in which the `memoryReference` IS byte 0: it cannot scroll before
  the value, mark which bytes belong to it, or show what changed. This one reads
  through the adapter's own `readMemory` with NEGATIVE offsets, sizes its rows to
  the pane, takes any row width (a 2D array reads as one at its own width),
  marks the value's extent and its first byte, flashes the bytes that changed
  since the last stop anywhere in the block, and writes a byte behind an explicit
  toggle. No hex-editor extension needed. The built-in pane is withdrawn by
  `--no-stock-memory-view` (the extension passes it; setting
  `delphi-win64.stockMemoryView` brings it back), which drops the two
  capabilities WITHOUT disabling the requests.
- Supporting adapter work, all in `DAP_DEBUGGER_ARCHITECTURE.md` -> "Memory
  views": `memoryReference` on variables AND on `evaluate` results, pointing at
  the PAYLOAD for reference types; `TSessionVariable.ValueSize` (evidence-driven,
  0 when not established); the custom request `delphiMemoryExtent`; and the
  standard `memory` event, emitted at every stop and after any write the adapter
  performs, so an open pane refreshes.

Variable inspection (RSM-driven):
- Local variables for the current procedure.
- Parent-procedure locals visible from inside nested procedures (walks
  scope chain to arbitrary depth).
- Locals declared in the program's main `begin..end` block (variant `$46`
  marker, attached to the proc named after the ExePath basename).
- Global variables with decoded `typeId`.
- Registers scope.
- Type-aware formatting: integers, floats, `TDateTime`, chars, ANSI/Unicode
  strings, Variants, C-string pointers, char literals, Delphi aliases.
- Dynamic-array locals render in Pascal `[...]` notation: an empty (nil)
  array shows `[]` (not `0  (0x0)`), a live one previews its elements
  (`[10, 20, 30]`, capped) instead of surfacing the raw data pointer as a
  giant integer. TD32 flattens `array of T` / `TArray<T>` to `^T`; the
  formatter validates the dyn-array header (len at ptr-8, refcount at
  ptr-12) before treating a `^T` body local as an array, so a genuine
  typed pointer still formats normally. Restricted to body locals
  (`lkLocal`); `^Char` families stay string pointers.

Variable expansion (RTTI-driven, `DelphiRtti.pas`):
- Class instance field expansion (all visibility levels, all ancestor classes)
  via VMT extended RTTI (`TFieldExEntry` records). Validated on `TFoo`.
- Record field expansion via TypeInfo `tkRecord`/`tkMRecord` field table.
- Dynamic-array element enumeration (up to 1024 elements,
  `VariableExpander.pas`; the 512 cap belongs to the RTTI walk in
  `DelphiRtti.pas`, which is a different limit).
- Nested expansion: each expandable field gets its own `variablesReference`.

Class-member resolution (RSM-driven, `RsmFileReader.ParseClassMemberSection`):
- Parses `$2C` field, `$2E` method, `$2F` constructor, `$31` property records.
- Groups members by class via the trailing `08 <classHash> FF` block and the
  16-bit hash from the matching `$2A` class declaration.
- Property → accessor binding by 16-bit hash matching: property's
  `getterHash16` (after `$80`) ↔ field's `9C 09 hash16` or method's
  `E2 bodyHash16`.
- `ExprEval.ApplyDot` consults the RSM member table when TPropInfo /
  extended RTTI miss (covers `{$M-}` classes, private/public unpublished
  members, default-array indexed properties).

Evaluate / watch:
- Qualified identifiers (e.g. `Increment.d1`).
- Registers, address-of, memory dereference, literals.
- `$lasterror` / `$laststatus` — the stopped thread's TEB values (what
  `GetLastError` would return in that thread, and the NTSTATUS underneath it),
  also emitted per thread by MCP `get_threads`. The TEB is located per bitness
  and self-checked through `NtTib.Self`, because a WOW64 thread has two TEBs and
  the one the OS reports to a 64-bit debugger is not the one the target writes
  to (`DAP_DEBUGGER_ARCHITECTURE.md`).
- Pascal grammar with DELPHI's precedence: comparison (`=` `<>` `<` `<=`
  `>` `>=` `in` `is` `as`) < add (`+` `-` `or` `xor`) < mul (`*` `/`
  `div` `mod` `and` `shl` `shr`) < unary (`-` `not` `@` `[]`) < primary.
  `and` sits with the multiplicative operators and `or`/`xor` with the
  additive ones, both binding TIGHTER than any comparison — which is why
  `(a > 1) and (b < 2)` needs its parentheses here exactly as in Delphi.
  It used to be the other way round (C-like), so `Flags and MASK = 0`
  silently meant `Flags and (MASK = 0)`.
- Relational operators between STRING operands compare characters
  (ordinal, `CompareStr`), across UnicodeString / WideString /
  AnsiString (code page from the string's own `TStrRec`) / ShortString,
  and against a `Char`. `nil` reads as the empty string, since that is
  how Delphi stores one. A string against a non-text operand is refused
  with a reason. Previously these compared HEAP POINTERS, so `S = 'abc'`
  was False whatever S held.
- Bounded per expression: `MAX_EXPR_NESTING` = 64 parser levels,
  `MAX_EXPR_CALLS` = 32 calls into the debuggee.
- Mixed int / float arithmetic auto-promotes to Double; `/` always yields
  Double like Pascal source.
- String concat with `+` allocates a new immortal Delphi string in the
  debuggee.
- Boolean ops `and` / `or` / `xor` / `not` are logical for Boolean
  operands and bitwise for integer operands.
- Sub-8-byte primitives are sign-/zero-extended via `MaskByType` before
  arithmetic and comparison so `Integer` / `Boolean` / module enums
  behave as in source. Module enums consult `LookupEnumInfo` at
  comparison time to mask to their actual storage width.
- Pascal keyword literals: `True`, `False`, `nil` (recognised before
  generic identifier resolution).
- Bare enum values: `wmPaused`-style identifiers resolve through
  `IEnumInfoProvider.TryResolveEnumLiteral` when they don't match any
  local / global, so `Mode = wmPaused` works without a type qualifier.
- Type casts: `Integer(x)`, `Double(42)`, `Cardinal(p)`, etc.
  Numeric→numeric is a bit-reinterpret with width masking; int↔float
  converts. Class casts (`TFoo(p)`, `TObject(obj)`) preserve the
  pointer and stamp the new TypeHint; recognised module-class names
  resolve through `IClassMemberProvider.GetClassMembers`.
- `is` / `as` operators (RTTI-driven): walk the VMT/TypeInfo parent
  chain to compare class names. `is TObject` short-circuits True for
  any class instance. `as` failure surfaces as an error string in the
  watch (no debuggee crash, no silent pass-through).
- Built-in intrinsics: `Length(s | dynarray)`, `SizeOf(type)`,
  `Ord(enum)`, `Low(t)` / `High(t)` for ordinals / enums / arrays /
  strings, `Assigned`, `Pred`, `Succ`, `Abs`, `Chr`, `Trunc`, `Round`,
  `Int`, `Frac`, and — on the string reader above — `Copy`, `Pos`,
  `UpperCase`, `LowerCase` (ASCII-only, as the RTL's are).
- A Delphi intrinsic that is NOT implemented (`Inc`, `Dec`, `Format`,
  `SetLength`, `TypeInfo`, `Write`, …) is refused by name with the
  reason, from a table in `TryUnsupportedIntrinsicAdvice`. It is compiler
  magic with no callable symbol, so without the table it fell through to
  symbol resolution and came back as "not found" — which reads as an
  accusation about the user's variable rather than a statement about the
  function.
- Character literals (`#65`, `#$41`) and literal runs (`'a'#13#10'b'` is
  one constant; a lone `#N` is a `Char`). Float literals take an
  exponent (`1e6`, `1.5e-3`). A leading-dot float (`.5`) is refused by
  name — Pascal, unlike C, requires the digit.
- Set algebra on set operands: `+` union, `-` difference, `*`
  intersection (bitmask ops; `TExprValue.IsSet` routes them).
- Open-array parameter indexing: a `^Element` base (how `array of T`
  params are typed) is indexed as a direct pointer — no dyn-array length
  header, no up-front bounds. `TExprValue.DerefPtr` makes a var/ref-param
  base index through its pointer (Address), not the pointee.
- Method calls with side effects execute in the debuggee and the mutation
  persists across subsequent evaluations.
- A watch/hover that invokes a method which RAISES (or AVs) is aborted
  cleanly: `RunMethodCall` restores the pre-call context and returns
  failure on a Delphi raise / AV / second-chance during the synthetic
  call, so the watch shows an error instead of hanging the adapter.
  `RunRemoteCallEx` (TPropInfo property-getter path, @UStrAsg writes)
  delegates to `RunMethodCall`, so getters get the same abort + the
  EXIT_PROCESS handling (an AV in a getter used to livelock the event
  pump forever). Synthetic calls are REFUSED while stopped on an
  exception: consuming the pending event with DBG_CONTINUE swallowed the
  raise and corrupted the continue status of the trap event.
- A planted breakpoint (user BP or transient step BP) hit INSIDE the
  callee of a synthetic call is skipped transparently: restore byte,
  rewind RIP, single-step, re-plant, keep pumping (per-thread pending-skip
  map; skips still in flight when the pump exits are re-planted, the
  thread's RIP is still at the BP so nothing is lost). No nested stop is
  surfaced and HitCount is untouched. The BP keeps firing on normal
  execution afterwards.
- Deref of unmapped memory returns a graceful read-failure result; the
  session stays alive.
- Type names usable as values (no value, just TypeHint+Size). Drives
  `SizeOf(Integer)` / `Low(TWorkMode)`-style intrinsic calls.
- `evaluateForHovers` capability advertised; hover context handled
  identically to repl/watch.

Breakpoint kinds:
- Source-line BPs (always-on or conditional).
- Conditional BPs (DAP `condition`): expression evaluated at hit; non-zero =
  stop, zero = silent continue, and a condition that CANNOT BE EVALUATED = stop
  with the reason (`stopped.description`/`text`, plus one Debug Console line per
  breakpoint per session). The hit-count gate is skipped on that path so a
  `%N` hit condition cannot swallow the report. Matches the Delphi IDE; the old
  "eval failure = silent continue" is the one failure nothing reveals.
- Hit-count BPs (DAP `hitCondition`): supports `N`, `=N`, `>N`, `>=N`, `%N`.
- Log-points (DAP `logMessage`): never stops; emits `output` event with
  `{expr}` placeholders rendered through the same evaluator. `{{` / `}}`
  escape to literal braces.

setVariable:
- Primitives, floats, dates, chars, sized integer writes.
- Enum-by-name (`Gap := geC`): resolved type-scoped via
  `LookupEnumInfo(TypeHint)` (ordinal = MinValue + index in Names, so
  gapped enums map correctly); width from a type provider else Delphi
  default packing. A literal from an unrelated enum is rejected.
- Enum-by-ordinal (`Gap := 2`) and set-by-bitmask (`Modes := 6`): encoded
  at the type's true storage width (provider size, else Delphi default
  packing from the highest member ordinal; unknown width = write REFUSED).
  Enums are range-checked against MinValue..MaxValue; set bitmasks must
  fit the slot. These encoders run BEFORE the generic unknown-type
  fallback, which writes 8 bytes and used to clobber the fields following
  a 1/2-byte enum/set slot.
- Strings via in-process `@UStrAsg` / `@LStrAsg` (no refcount leak).
  Synthetic remote call hijacks the stopped thread, clears TF, aligns RSP.
- `var` parameters: dereferences `V.RawValue` so the caller's storage is
  modified, not the parameter slot.
- Invalid writes (type mismatch) return DAP `success:false` with an error
  message; the session is unaffected.

Call stack:
- `StackWalk64` with `SymInitialize(invade=True)` for `.pdata` unwind. The
  invade sweep sees only the modules mapped when it runs, so every later
  `LOAD_DLL` is registered with `SymLoadModuleExW` and every `UNLOAD_DLL` with
  `SymUnloadModule64` — without that, a runtime-loaded BPL has no unwind info
  and the walk collapses to a single frame (see DAP_DEBUGGER_ARCHITECTURE.md).
- Function names per frame, source line per frame when available.
- **Argument VALUES per frame** — `EdgeFactorial(N: 3)`, not just the routine
  name. Bounded on purpose (top 16 frames, 8 arguments each, 40 characters per
  value) because it is the only part of the stack path that reads debuggee
  memory. Which symbols are parameters comes from the routine's declared
  parameter count plus the symbol stream's declaration order, never from the
  offset sign — on x86 the register-passed parameters are spilled among the body
  locals (`TD32_FORMAT_NOTES.md`).
- Frames in modules NO provider owns — ntdll, kernel32, any DLL shipped without
  debug info — are named from that module's export directory, read out of the
  live image and cached per module (`module!Routine+$offset`, e.g.
  `ntdll.dll!RtlUserThreadStart+$21`). The `!` marks the answer as export-derived:
  it says where the nearest EXPORTED routine starts, so a non-exported routine is
  attributed to the export before it, and `Symbols` stays `saNoSymbols`.
- Caller frames (every frame but frame 0) are symbolicated at the return
  address MINUS 1, so the reported line/function is the call site rather than
  the instruction after it (an `Assert` call no longer reports the next line).
  Guarded against `VAToRva` returning 0 for frames outside known modules
  (overflow checks are on).
- Per-thread call stacks: `GetStackFrames(TID)` walks any thread read-only
  (the whole process is frozen at a stop), and `HandleStackTrace` honors the
  DAP `threadId`. Selecting a thread shows its own stack; its frames' locals
  and watches resolve from the frame RBP.
- Per-thread STEPPING / run control: step over/into/out act on the
  DAP/MCP-selected thread (`TCommand.ThreadId`; 0 = the stopped thread). While a
  step runs, every OTHER thread is `SuspendThread`-frozen so only the stepped
  thread advances -- the Win32 debug API resumes all threads on
  `ContinueDebugEvent`, but an explicit suspend survives the continue, so the
  others stay frozen until the next reported stop thaws them (single choke point:
  `ReportStopped`). Threads created mid-step are frozen too; the freeze set is
  kept consistent across thread exit, and if the stepped thread itself exits
  mid-step everything is thawed to avoid an all-frozen deadlock. The persistent-
  BP re-arm is gated on the owning thread (`FReactivateTid`) so stepping a
  different thread neither consumes nor loses another thread's pending re-arm,
  and a second thread hitting the same BP VA is a genuine hit, not a swallowed
  re-arm. After the step, run control targets the stepped thread (the single-step
  handler makes it `FStoppedTid`). Inherent limit (as in VS Code): if the stepped
  thread blocks on a lock held by a frozen thread, the step cannot complete.
  Covered by `DebugSessionTests.PerThreadStep_StepsOnlySelectedThread` (two
  spinner threads; stepping one advances only its counter, the other stays put).
- An exception stop keeps EVERY frame, including the one the exception was
  delivered in, and reports locals/evaluate/location for a separate DEFAULT
  frame — the first frame with a source file. `TSourceResolver.TrimRaisePlumbing`
  drops only frames it can NAME as raise plumbing (`@RaiseExcept` / `@Assert` /
  `AssertErrorHandler` / ...) and never the whole stack;
  `TDebugSession.DefaultFrameIndex` (set once per stop in `HandleTargetStopped`)
  decides which frame answers. `SelectFrame(Index)` is explicit for every index
  including 0 and always beats the default; `DEFAULT_FRAME_INDEX` (-1) is how a
  frontend says its client named no frame. Full rationale:
  `DAP_DEBUGGER_ARCHITECTURE.md`, "Frames versus the active frame". This replaced
  an earlier trim that deleted every leading frame whose source could not be
  opened, which discarded the faulting frame of a hardware fault outright.

## Real-world production test target

`C:\Athens\sample_app\SampleAppSingleExe.dpr` — a large monolithic Delphi Win64 application.

Debug symbol file sizes (as of 2026-05-11):
- `Win64\Debug\SampleAppSingleExe.rsm` — **780.7 MB**
- `Win64\Debug\SampleAppSingleExe.map` — **353.2 MB**
- `Win64\Debug\SampleApp.rsm` — 2.2 MB (separate BPL or library RSM)

This is the primary scale stress test. Any feature that works on `Debugme`
must also work here. Known implications:
- RSM and MAP must **never** be fully loaded into memory eagerly at launch.
  Lazy/on-demand loading per-module is mandatory at this scale.
- Symbol lookup and source-line resolution must stay fast despite file size.
- Startup time (adapter launch to first BP hit) is a visible UX metric here.
- The adapter's working set at idle must remain reasonable.

The lazy MAP scan (`perf: skip DLL MAP load via fast text scan before full parse`)
and lazy RSM loading (`feat: lazy multi-module DLL/BPL debug symbol loading`)
were introduced specifically to handle this scale.

### Per-unit and per-binary symbol-type resolution

RSM TypeIds are **per-unit**, not global, so a symbol's type must be resolved
against its OWNING unit's import list (`ResolveTypeIdInUnit` / `OwningUnitContext`
in `RsmFileReader.pas`) before the global `FTypeIdToName` map (which collides
across units on big multi-unit binaries). This is applied uniformly to class
members, locals, unit/program globals and main-block locals. On the global map a
Variant local once mis-resolved to `Word` (SampleApp frmMainMdiU `v`).

Each binary (main exe + each BPL/DLL) has its OWN reader instance
(`TTD32FileReader`/`TRsmFile`) with its own unit tables, so resolution is
per-binary correct. TD32 routes locals by per-binary RVA (shifted keys). The RSM
by-name locals fallback (RSM has no RVA index) is routed to the binary that OWNS
the frame RVA via `TDebugInfoSet.AddProviderForModule` + the RVA-range check in
`GetLocalsForFunctionByRva`, so a same-named proc in another BPL cannot win the
cross-provider merge. The cross-UNIT same-binary by-name collision remains bounded
by RSM's name-keyed format (see `KNOWN_UNKNOWNS.md`).

## Open milestones (roadmap)

**Next, in this order: profiler and code coverage (decided 2026-11-26).** The
plan, its increments and the assumptions it still has to measure are in
`PROFILER_COVERAGE_PLAN.md`. Work is on the branch `feat/profiler-coverage`.
Done so far: increments 0 and 1, the measurements and the feasibility of the
patches (four DevTools: `LineSiteSurvey`, `ProbeCostProbe`,
`LoaderTimingProbe`, `PatchFeasibilityProbe`; no engine code yet). The design
held; what it rests on was measured on one Windows build only. Increment 2,
the code map (`CodeMap.pas`, `ILineRecordProvider`, `IRoutineRangeProvider`),
is the first engine code: it enumerates every routine and line record of a
module and nothing uses it yet. Increment 3, the scope (`ProfileScope.pas`:
which lines of a code map an `include` / `exclude` request selects; the
PACKAGEINFO reader now in the core as `PackageInfoReader.pas`), is done too.
So is increment 4: `RoutineAnalysis.pas` decodes a routine by following
control flow and says of each line record whether it is a proven instruction
boundary, proven not to be code, or neither; and the engine's own breakpoints
are its first user (`LiveCodeAnalysis.pas`). A source breakpoint is refused
only where the analysis shows there is no instruction, which replaces the
0.9.3 stopgap; on x64 a breakpoint inside a `finally` also stops when an
exception runs the block; and seven defects of the released engine in how a
breakpoint is suspended, re-armed and deleted are fixed (list in the plan,
"Verified in increment 4, second half"). These fixes are on
`feat/profiler-coverage` only; none is in a release yet. The owner decided
(2026-11-27) to bring the debugger fixes to `main` as 0.9.4 after some days of
use from the branch on real projects. Increment 5 is done too:
the patch map (`CodePatchMap.pas`) and one-shot line probes (`LineProbes.pas`),
a `$CC` on every confirmed line that records the line's first execution and
lets the program run on without a stop; every reader of code sees the
program's bytes through the map. Not reachable from MCP yet. The test fixtures
no longer open dialogs: they write their failures instead (`CLAUDE.md`).
Increment 6 is done: the results store (`ProfileStore.pas`, SQLite through
`winsqlite3.dll`, schema shared with the reference profiler), the session
registry, accumulation of several runs and processes into one session, and
the reference project read from its binaries. Increment 7 is done: coverage
stage 1 over MCP, eight new tools (58 in all), a collection armed with a
launch or attach (`profile`) or started on a live session, text-table answers.
Increment 12, the sampling walkers, is done too, ahead of its turn (own x64
and x86 stack walkers over a copied stack: a sample costs 16-17 µs). Ten open
defects of the released engine are fixed for 0.9.4 (list in the commit
`e260514`; among them the first breakpoint in a large module, 0.5 s -> 65 ms,
and locals in frameless routines and funclets on x64). The debugger's own x86
call stack, which lost the caller of every frameless routine, is rebuilt on
the sampling walker's x86 unwind (for 0.9.4); with it step-out, step into a
system call and frame-scoped data breakpoints from frameless routines are
fixed. Increment 8 is done: the whole collection lifecycle over MCP
(`profile_run` / `profile_wait`, `appendTo`, pause, resume, clear, snapshot,
archives, `coverage_reference`, `coverage_diff`; 70 tools), and the MCP attach
tools now stop the program and answer at once (owner decision) instead of
answering `running` after 30 s. Three more released-engine defects are fixed:
removing a breakpoint while other threads' traps on it were queued killed the
debuggee (tombstones for breakpoint addresses, as the probes have); a debug
event whose handler raised was never continued; a symbol reader's index thread
that raised left its index pending for ever. Increment 9 is done: the
instruction relocator that counting probes will need (0 failures over 251
million relocated copies of both large images, checked by the decoder).
Increment 10 is done except its `$CC`-entered form: counting probes (retargeted
call, jump with trampoline, call form on x64) install, count, step, fault and
detach correctly on both bitnesses; not reachable from MCP yet. Step into from
a breakpoint now lands where it should (a released-engine defect: it skipped
a one-instruction line, and on x86 went one call level too deep); so do step
over through an import thunk and a step cut short by another thread's
breakpoint. Four more: a frameless routine's first statement is no longer
skipped by a breakpoint or a step into; a step over whose callee meets a
logpoint lands on the next line; a breakpoint on a `rep` instruction stops
once per execution; and other threads no longer pass a breakpoint while its
byte is away for one thread (they are held during the re-arm step: about
0.9 µs per other thread per pass; launch/attach option
`holdThreadsAtBreakpoints`, default true, turns it off). An independent review
of that hold found two ways it could freeze the program (an owner left behind
by a `rep` run during an evaluation; an owner suspended by the program
itself); both are fixed, with a 250 ms watchdog as a backstop. Fixed with them:
an evaluation that calls a function at a pause or attach stop never worked
(the stop's event was continued on the wrong thread). Increment 11 is done:
coverage with exact hit counts (counting probes, the `$CC`-entered form for
`exactCounts`, one-shots as the fallback), through the same MCP tools.
A detach right after pausing a busy program could kill it (a thread's
single step still on its way was forgotten by the hold's owner check): fixed,
0 failures in 3 600 attempts under load against 5 in 360 before. Increment 13
is done: a sampling profiler over MCP (`profile_hotspots`, `profile_tree`,
callers, callees, threads; CPU and wall samples; per-line samples), 76 tools.
Increment 14 is done: routine-level timing (calls, total and self time,
exception leaves, call paths) by a runtime DLL loaded into the target,
`profile_timings`, 77 tools. Increment 15 is done on Win64: line-level time
(`level: "line"`: hits, self and total per line in `profile_annotate_source`),
and the Win64 limits of increment 14 closed. The profiler plan is complete on
Win64. The Win32 remainder is done too: line-level time on x86, the return
thunk no longer visible in the debugger's x86 stacks, frameless routines
that call at once timed; x86 anonymous-method bodies stay untimed (no proven
entry). A field test on the owner's large application (2026-12-02, 32- and
64-bit, monolithic and with runtime packages) passed, and the seven defects
it found are fixed: `detach_debugger` now really detaches a launched program
(DAP honours an explicit `terminateDebuggee`), step into on a line that tests
a call's result, x64 parameters without a debug record and locals shown as
arguments, demangled export names (and no wrong routine name presented as
certain), sampling counts labelled, no "No debug info" noise. Suite on the
branch then: 1839 found / 1835 pass / 0 fail / 4 ignored. Two more wrong-value
defects found on the way are fixed too: `Self` and the parameters of an x64
leaf routine, and parameters passed by reference but recorded as values
(`const` records above all, `ParameterPassing.pas`). Suite: 1851 found / 1847
pass / 0 fail / 4 ignored (2026-12-22). Version 0.10.0, with all of this,
was released on 2026-12-22 from `main`, where the branch is merged.
Version 0.10.1 (released 2026-12-23) holds fixes only, plus `cwd` at launch:
step into a package still being read and through an interface, members that
hide an ancestor's, unresolved types, indexed and default properties,
unit-qualified globals, addresses of `var` parameters, operand types and
unknown result types (issues #11, #14, #15). Suite: 1904 found / 1900 pass /
0 fail / 4 ignored.
Version 0.10.2 (released 2026-12-24) repairs two regressions of 0.10.1, `Foo^.Field`
on a class variable and the fields of old-style `object` types, and supports
the latter throughout. Suite: 1920 found / 1916 pass / 0 fail / 4 ignored.
Version 0.10.3 (released 2026-12-24) reads the types of globals and locals from the
`.rsm` of small units, repairs what 0.10.1 and 0.10.2 had broken (string list
items, Delphi 2007 objects) and adds the comparison between versions,
`DevTools\ExprDiffProbe`, to the release procedure. Suite: 1942 found / 1938
pass / 0 fail / 4 ignored.
Version 0.11.0 (prepared 2026-12-30, not released: the owner publishes it
together with the plugin's repositories and the site) makes the MCP server work
from a `.dproj` alone (`describe_project`, `configure_debug_build`,
`build_project`, `build_wait`, 81 tools) and gives it to Claude Code as a plugin
with three skills, the only channel towards Claude Code: the extension and
`Setup.exe` install and update it. Suite: 1979 found / 1975 pass / 0 fail / 4
ignored (one load-sensitive at 8 workers,
`Prefetcher_ReportsStagesAndMovesAQueuedRequestToTheHead`, green alone). The
"What's new" text is `dist\whatsnew-v0.11.0.md`; the site
(`mca-software.github.io`) holds the plugin's page and the manual at 81 tools
in a local commit, not pushed.
Next: the Claude Code plugin (with skills for debugging, performance and
coverage), then the roadmap's command-line tools and VS Code views.

1. **The MCP server gains a profiler and code coverage** — one server, one
   engine. Coverage at line level by instrumentation, a hit count for every
   line; a sampling profiler; an instrumenting profiler at routine level and at
   line level. AQtime is the reference for the concepts, the maintainer's
   .NET-for-Android profiler for the tool names and the data model. A release
   can follow increment 8 (coverage that only tells which lines ran, if wanted
   on its own), 11 (coverage with hit counts), 13 (sampling) and 15 (the
   instrumenting profiler).
2. **Command-line tools** — coverage accumulated over several test executables
   of one codebase, console or interactive, with a report at the end and a
   minimum-percentage check for CI; a profiler run from a shell. New front ends
   over what step 1 builds: arming at launch, the "run until exit" driver, the
   session database, the exporters.
3. **VS Code** — coverage shown in the editor after an explicit run, the way
   NCrunch marks lines, and profiler results browsable there. The same engine
   API behind DAP custom requests; the DAP adapter does not change before this
   step.
4. **Much later: continuous testing** — rebuild and re-run the affected tests on
   every change. Not planned yet.

Distribution (owner, 2026-11-29 and 2026-12-30): **a Claude Code plugin**, the
ONLY channel towards Claude Code since 0.11.0. Built and tried 2026-12-30, in
private repositories until the owner makes them public with 0.11.0.

- `plugin\` holds the manifest and three skills in English (`delphi-debug`,
  `delphi-performance`, `delphi-coverage`). `scripts\build_claude_plugin.bat`
  assembles them with the server into `dist\claude-plugin`;
  `scripts\publish_claude_plugin.ps1 -Push` commits that to the plugin's
  repository, `csm101/delphi-debugger-profiler-for-claude`. The version is the
  extension's.
- The catalog (marketplace `mca-software`) is a repository of its own,
  `csm101/claude-plugins`, so that other plugins can be listed and only what is
  installed is downloaded. It does not change with a release.
- Tried: installation from GitHub into a separate configuration, and one headless
  session (Sonnet) per skill on a small project; all three found the answer
  through the tools.
- The extension and `Setup.exe` install and update that plugin instead of
  registering the server (`mcpServer.syncClaudePlugin`, `register-mcp.ps1
  -Plugin`), and remove the registration earlier versions made once the plugin
  is in place; `DAP_DEBUGGER_ARCHITECTURE.md` "The MCP server's channels".
  Tried for real in the separate configuration: a registration on the stable
  copy replaced by the plugin in 15 s, a second run "up to date" in 12 s.
- `make_release.bat` assembles the plugin and prepares its commit;
  `make_release.bat -PublishPlugin` pushes it after the release is published
  and before the Marketplace upload (`HOW_TO_CREATE_A_NEW_RELEASE.md` step 8).
- Open: a trial with a real `ddk.exe`; the update path from one published
  version of the plugin to the next has run only against the stand-in CLI.

A shared results viewer (owner, 2026-12-01; not scheduled yet):

- **`mca-profiler-viewer`**, a repository of its own for the desktop viewer of
  profiling and coverage results (today NapGui, inside
  `net-android-debugger-profiler\gui`). Named after neither language because
  it serves both products, which write the same database schema.
  - It holds the viewer and the **schema specification**, versioned: the one
    source of truth that both profilers test their databases against (today
    this repository compares column by column with the other repository's
    `ResultSchema.cs`, and `DebuggerTests\ViewerCheck` compiles the viewer's
    store unit from a sibling folder).
  - **Not a git submodule** of either profiler: neither compiles the viewer,
    only its executable is needed; the viewer depends on DevExpress, which an
    open-source repository must not require to build; and the schema is code
    in C# there and in Delphi here, so only the specification can be shared.
  - The installers may offer to download the viewer from its own releases.
  - It needs: a coverage mode (today it shows a Delphi session as mode
    "Unknown" with no report), per-line hits joined through
    `method_identity` / `source_file`, and the timing and sampling views over
    the native tables.

Everything below keeps its own status and is not scheduled ahead of these.

Integration with delphi-devkit (DDK), in this order:
- **DDK as the source of project knowledge — debugger half DONE (2026-09-06,
  branch `feat/ddk-integration`); the DDK half is on DDK's `feat/debug-target`
  branch, going upstream as a pull request.** What landed here: the
  extension is `mca-software.delphi-debugger` on the Marketplace with the
  `delphi` debug type (`delphi-win64` kept as an alias); `ddkProject` in a
  configuration is resolved through DDK's `ddk.debug.getDebugTarget` command
  or `ddk.exe debug-target --json` (`ddkTarget.js`, never overwriting what the
  user wrote); the MCP server has `launch_project` / `attach_to_project` on
  the same target (`DdkTarget.pas`, `--ddk-exe`); the MCP server ships in the
  VSIX, is registered with VS Code's MCP registry, mirrored to
  `%LOCALAPPDATA%\DelphiWin64Debugger` and registered with Claude Code (since
  2026-10-21 automatically, once per install; see "Installation lifecycle"),
  under the name `delphi-debugger`. Remaining: **WinGet** — a
  stable, on-PATH install of adapter + MCP server for machines without the
  Marketplace — once the first Marketplace release is out. The original plan,
  for the record: proposal posted on issue #1
  of this repository (2026-09-05). DDK grows a neutral, debugger-agnostic
  "debug target" query (CLI `--json` / MCP / LSP / VS Code command): project file,
  kind, executable or host application, config / platform / bitness,
  `.map` / `.rsm` / `.dcp` / `.bpl`, source root and search paths (dproj unit +
  include path, IDE Library and Browsing Path, `$(BDS)\source`), modules, fused
  run parameters, staleness warnings. This repository consumes it: the extension
  resolves `{ "type": "delphi", "request": "launch"|"attach", "ddkProject": "<name>" }`
  by asking DDK (VS Code command when DDK is installed, else `ddk.exe`), the MCP
  server gains `launch_project` / `attach_to_project`, and `delphiProjectFile`
  comes from DDK so project-scoped exception rules apply automatically. Attach
  keeps the existing process picker, filtered to the project's executable, when
  more than one instance runs. Both halves are written here; the DDK half goes
  upstream as a pull request. Decided 2026-09-05: DDK's DelphiLSP integration is
  treated as gone (upstream's `lsp` branch removes it), so the registry and macro
  helpers the query needs are written fresh against upstream `main`, not reused.
  Also planned alongside: a real Marketplace publisher and a `delphi` debug type
  with `delphi-win64` kept as an alias.
- **Setup zip: ship each binary once (next release).** The 0.7.0 zip carries the same
  binaries three times: the loose extension folder (adapter + MCP server +
  Zydis.dll), the VSIX (the same files again), and a root copy of
  `DelphiDebuggerMcp.exe` + `Zydis.dll` for the `%LOCALAPPDATA%` install —
  27 MB unpacked, 11.3 MB zipped, against 5 MB for 0.6.4. Target layout:
  `Setup.exe` + the VSIX + `register-mcp.ps1` + `INSTALL_INSTRUCTIONS.md`,
  about 6.5 MB. `Setup.exe` then takes the MCP server and `Zydis.dll` for the
  stable copy from INSIDE the VSIX (it is a zip: `System.Zip`, the unit it
  already uses), and the "package the folder itself when no VSIX is bundled"
  fallback in `Install.dpr` goes, together with the loose folder in
  `scripts/build_setup_zip.bat`. Repository mode keeps building from the
  staged folder. Decided 2026-09-06 for the release after 0.7.0; no change to
  the staged 0.7.0. Postponed on 2026-10-21: 0.7.1 shipped the MAP,
  frames-cache, file-lock and MCP fixes on their own, and 0.7.2 only the
  extension README for the first Marketplace listing, both in the same layout.
- **Custom IDE registry key (`bds.exe -r<Key>`) — LATER, separate PR, not in use
  today.** RAD Studio can run against `HKCU\Software\Embarcadero\<Key>\<ver>`
  instead of `...\BDS\<ver>` (`-r` switch), giving one installation several
  independent Library / Browsing Path / known-package sets — the way to work on
  several Vega branches with different component versions without them treading
  on each other. Everything that reads the IDE's registry must then take the key
  as an input instead of assuming `BDS`: DDK (library/browsing paths,
  environment-variable overrides — most naturally a property of a DDK compiler
  configuration, so a workspace picks "Delphi 12 / branch X"), the launch
  configuration (an attribute naming the key, for a debugger run without DDK),
  and the RAD Studio plugin, which already resolves paths through
  `IOTAServices.GetBaseRegistryKey` of the running instance and only needs to
  write that key down. Keep the door open in the debug-target design (the key
  is one more field of the target); build it after the DDK integration lands.

Debugger features:
- **External review feedback (Delphi-PRAXiS, 2026-08-26) -- four of five DONE.**
  Issues #2 (NAMES spans), #3 (export-table frame naming), #4 (C++Builder FB0A)
  and #5 (appended CodeView blob) are implemented, tested and measured; #6
  (map only the blob) is answered with measurements and left undone, with a
  different trade proposed in its place. Details and numbers in
  `FORUM_FEEDBACK_PLAN.md`, which also holds the one item still without a plan:
  rebuilding a full procedure signature from the Borland mangling instead of
  truncating at `$`, so a frame can read `Increment Proc(var x: Integer)`.
- **Debug-info format coverage.** JCL debug info (`.jdbg` / linked `JCLDEBUG`
  section) — DONE (`JclDebugReader.pas`, registered below TD32 / above MAP; opt-in
  `JCL_DEBUG` define, default ON). Verified it does NOT carry the `_ZZ` nested-proc
  linkage (JCL drops the mangled EH publics), so the SampleApp outer-scope-locals gap
  is unchanged; JCL is a MAP-equivalent line/proc fallback for TD32/MAP-less
  modules. Remaining: DCU debug info, `.dcp`-linked (likely already covered), and
  external `.tds`. Full plan + decisions in `DEBUG_INFO_FORMATS_TODO.md`.
- PE import-table reader so MAP can be dropped entirely.
- Child process tracking.
- **Data breakpoints / watchpoints ("stop when this address is written") — DONE,
  all six increments (2026-08-08).** Available over MCP and over DAP ("Break on
  Value Change" in VS Code's Variables context menu). Full plan, measurements and
  increment list in `DATA_BREAKPOINTS_PLAN.md`; the limitations that survive are
  listed at the end of this entry.
  * **Built:** debug registers as a fourth role behind the thread-context funnel
    (`ReadDebugRegisters` / `WriteDebugRegisters`, with the `Wow64` variant in
    `WinDebuggerX86`); the `DR6` disambiguation in the event pump, because a hit
    arrives as a SINGLE-STEP exception — the same event the stepping engine
    consumes — sampled BEFORE anything else touches the thread context and
    cleared afterwards; and the real allocator, `IDebugTarget.SetDataWatchpoint`
    / `ClearDataWatchpoint`, which arms a slot on EVERY thread (present and
    every thread created afterwards, via `HandleCreateThread`), rolls back on
    partial failure, refuses exhaustion by name rather than stealing a slot, and
    is cleared on clean detach before `DebugActiveProcessStop`. Attach needs no
    separate arming path: Windows synthesizes a `CREATE_THREAD_DEBUG_EVENT` for
    every thread already running in the target, which arrives through the same
    handler. Tested on both bitnesses (worker-thread attribution, thread created
    after arm) and x64-only where the scenario needs four distinct globals or
    the attach path (slot exhaustion, clean detach), with negative controls run
    and reverted for the replication loop, the exhaustion refusal and the
    detach-clears-watchpoints step.
  * **Session API + real stop reason (increment 4).** `TDebugSession.SetDataBreakpoints`
    / `ListDataBreakpoints` / `RemoveAllDataBreakpoints` (whole-set replace,
    mirroring DAP's own `setDataBreakpoints`; only works while `dsStopped`).
    Resolves a literal address or a global/unit name, refuses a local BY NAME
    (lifetime tied to a frame; needs `dataBreakpointInfo`, increment 6). A new
    `srDataBreakpoint` stop reason fires for a genuine free-run hit, with
    old->new capture and the firing thread in `DataBreakpointDescription` --
    but only when no step owns the thread; a hit during an in-flight step
    keeps the increment-2/3 behaviour (recorded, not reported, so the step's
    own resume breakpoint still lands correctly). A watchpoint firing inside a
    synthetic call (`RunMethodCall`) now aborts it like a raise, which also
    fixed a latent DR6-leak bug the old fall-through would have introduced.
  * **MCP tool surface (increment 5).** `set_data_breakpoint(expression, size,
    access)` / `list_data_breakpoints` / `remove_data_breakpoint(id)` in
    `MCPDebugger\McpServer.pas` / `McpToolSchemas.pas`, JSON in `McpJson.pas`.
    `access="read"` is refused outright (no hardware equivalent to represent);
    `"readWrite"` arms and carries the no-read-only-watchpoint caveat in its
    message. The session's `SetDataBreakpoints` is whole-set-replace
    (increment 4) but the MCP tools want one-at-a-time add/remove with a
    STABLE id, so the MCP layer keeps its own accumulated spec list + a
    parallel MCP-owned id array and resends the whole list on every mutation
    -- a read-modify-write adapter over the replace-all primitive, no session
    API change. Also fixed in this pass: `McpJson.ReasonName` had no case for
    `srDataBreakpoint`, so a watchpoint stop reported `stopReason:"unknown"`
    over MCP -- a real latent bug, not something increment 5 introduced.
  * **DAP surface + watchpoints on LOCALS (increment 6).** Capability
    `supportsDataBreakpoints`, requests `dataBreakpointInfo` and
    `setDataBreakpoints`, and the `stopped` event with reason
    `"data breakpoint"` carrying `expr: $old -> $new (thread N)` as its
    `description`. `TDebugSession.GetDataBreakpointInfo(name, frameIndex,
    threadId)` is the neutral engine behind the first request: it resolves a
    literal address, a LOCAL of the named frame, or a global (in that order),
    derives the watch width from the declared type, and refuses anything it
    cannot justify (register-allocated local, no 1/2/4/8 width, misaligned
    address, unknown name) instead of guessing one.
    A local's address is only valid while its frame lives, so a local spec
    carries that frame's identity (`TDataBpFrameScope`: thread + frame base +
    function entry VA). `PruneStaleDataBreakpoints` runs at EVERY stop — the
    only moment a stack can be read — and the first time the frame is gone it
    clears the hardware slot, drops the watchpoint and fires
    `OnDataBreakpointRemoved`, which the DAP layer turns into a Debug Console
    line and a `breakpoint` removed event. Re-arming the same `dataId`
    afterwards is refused by name. `read` access is refused outright and
    `accessTypes` never advertises it: x86/x64 has no read-only watchpoint.
  * **Limitations that remain** (all deliberate, all reported to the user
    rather than smoothed over): watching a FIELD of an expanded object/record
    is refused (an expansion handle carries no address); a `setDataBreakpoints`
    request that arrives while the target is RUNNING is refused per entry
    (arming touches live thread contexts), so a watchpoint deleted from the
    UI mid-run stays armed until the next stop; and one staleness case is
    undetectable by construction — the SAME routine re-entered at the SAME
    stack depth reproduces the same frame identity, so the watchpoint follows
    the same local of a new invocation. It can never drift onto a DIFFERENT
    variable, which is the failure the mechanism exists to prevent.
  Ranked above disassembly in diagnostic value: "who writes this variable" has no
  other answer.
- **Disassembly + address breakpoints — DONE, all seven increments
  (2026-08-09), not committed.** `IDisassembler` + Zydis backend +
  symbolication + `DevTools\Disasm.exe` (increment 2); measured coverage
  against an independent oracle (`DevTools\DisasmCoverage.exe` vs dumpbin,
  13.2M instruction positions compared across the test fixtures,
  `rtl290.bpl`/`vcl290.bpl`, and a 500+ MB real binary both bitnesses, zero
  mnemonic divergences — increment 3); MCP `disassemble` shipped (increment
  4); DAP `disassemble` + `instructionPointerReference` shipped (increment
  6). Full plan, decisions and increments in `DISASSEMBLY_PLAN.md`. In
  short: complete ISA coverage is a requirement (target code is not only
  Delphi-compiled), so the backend is **Zydis** (MIT, committed DLL + pinned
  submodule under `ThirdParty\Zydis`, ONE x64 DLL because machine mode is a
  decoder parameter), behind an `IDisassembler` seam, dynamically loaded and
  fail-closed — undecodable renders `db XX`, missing DLL reports
  UNAVAILABLE. `X86Decode.pas` stays for the dependency-free call-site
  proving path. Coverage is measured against an independent oracle
  (dumpbin), not claimed.
  **Backward disassembly ("instructions before this address") is
  proven-boundary-only across BOTH frontends**, by deliberate decision:
  refuses rather than heuristically scanning backward when no proven
  boundary decodes forward to land exactly on the target. MCP's `before`
  parameter (increment 4) and DAP's negative `instructionOffset` (increment
  6) both call the SAME mechanism (`Disassembler.DisassembleBackward` fed a
  boundary from `IDebugTarget.NearestInstructionBoundaryBefore` /
  `NearestExportedEntryBefore`) rather than each deriving their own. DAP
  expresses a refusal through the DAP spec's own mechanism for it —
  `DisassembledInstruction.presentationHint: 'invalid'`, with the response
  still carrying EXACTLY `instructionCount` entries as the spec requires —
  not a project-invented convention; see `DISASSEMBLY_PLAN.md` "Decision:
  backward disassembly is proven-boundary-only" and "Verified in increment
  6".
  **Address breakpoints — increment 5, DONE.** Stored as module+RVA (a bare
  VA does not survive relaunch or a rebased package), resolved from the
  caller's absolute address against the current module table and refused
  outright when unattributable; rebind-on-reload reuses the shape of the
  existing source-breakpoint deferred-bind path (module unload needed no new
  engine code — the existing VA-range unplant sweep is kind-agnostic).
  Engine + session (`DebugSession.SetAddressBreakpoint`/
  `RemoveAddressBreakpoint`), MCP (`set_breakpoint_at_address`/
  `remove_breakpoint_at_address`), and DAP (`setInstructionBreakpoints` +
  `supportsInstructionBreakpoints`) all shipped; proven on both bitnesses at
  the MCP layer and on the BPL fixture (`TestPackage.bpl`'s existing
  unload/reload lifecycle) at all three layers. Full detail in
  `DISASSEMBLY_PLAN.md` "Verified in increment 5", including a genuine
  cross-layer identity bug the tests caught on their first run.
  **DAP `disassemble` + `instructionPointerReference` — increment 6, DONE.**
  `instructionPointerReference` on every stack frame enables VS Code's "Open
  Disassembly View" from the Call Stack; `disassemble` shares the exact same
  `TZydisDisassembler` construction MCP's tool uses. Proven at the DAP
  protocol layer on both the mono and BPL fixture (capability advertised,
  field cross-checked against the independent Registers-scope RIP oracle,
  forward decode, a proven negative-offset case, and a fully-refused
  negative-offset case at an address with no boundary in either direction).
  **Limitations that remain, stated plainly:** no test drives a real VS Code
  Disassembly View, only the DAP protocol layer; no DAP-layer Win32 coverage
  for `disassemble` (bitness is proven at the MCP layer, same scoping choice
  as increment 5's `setInstructionBreakpoints`); the mixed
  backward-and-forward `instructionOffset` case is covered by construction,
  not by a dedicated test. Full detail in `DISASSEMBLY_PLAN.md` "Verified in
  increment 6" and `TEST_CATALOG.md` "M. Disassembly".
  **Increment 7, packaging — DONE (2026-08-09).** `Zydis.dll` now ships next
  to every installed adapter (`install\Install.exe`, both portable-zip and
  repository-mode staging, plus `scripts/update-install.bat`/`scripts/build_setup_zip.bat`)
  and MCP server install (`%LOCALAPPDATA%\DelphiWin64Debugger\`), with the
  MIT licence text alongside it. The committed DLL was relinked `/MT` (static
  CRT) — measured +16.3% size (576,512 -> 670,720 bytes) for dropping the
  VC++ redistributable dependency entirely (`dumpbin /DEPENDENTS`:
  `KERNEL32.dll` only). Verified live, not assumed: the built adapter and MCP
  server exes were each copied with `Zydis.dll` into a scratch directory with
  no relationship to this repository, launched from there, and driven with a
  real client over each frontend's own wire protocol through a real
  `launch`/`disassemble` round trip — both returned real decoded instructions,
  not a refusal. Full detail in `DISASSEMBLY_PLAN.md` "Verified in increment
  7" and `ThirdParty\Zydis\PROVENANCE.md`.
- **Assembly-level debugging — ALL SIX INCREMENTS DONE (2026-08-09).**
  `IDebugTarget.StepInstruction(iskInto|iskOver|iskOut, ThreadId, out
  RefusalReason)` and its `TDebugSession` facade step exactly ONE machine
  instruction, with no line table required, surfaced on DAP
  (`granularity: "instruction"` on `next`/`stepIn`/`stepOut`) and MCP
  (`granularity` on `step_over`/`step_into`/`step_out`). Step-over runs past a
  `call` with a one-shot at PC + the DECODED length; a `rep`-prefixed
  instruction is completed the same way by BOTH into and over, because a
  trap-flag step at one retires a single ITERATION and leaves the PC where it
  was (measured, both bitnesses). Step-out takes the return address from
  `.pdata` on x64 / `[EBP+4]` on x86 and REFUSES where neither proves one.
  Everything refuses when the disassembler backend is unavailable — there is
  no fallback decoder in this project and a length is never guessed. DAP
  `readMemory`/`writeMemory` + `memoryReference`, MCP registers
  (`get_registers`/`set_register`), and a WOW64 register-write fix
  (`Wow64Get/SetThreadContext`, refusing `R8`..`R15` outright) round out the
  plan. The placeholder document a sourceless frame gets (increment 5, last)
  now carries real disassembly around the frame's PC instead of only a
  paragraph of explanation — measured in VS Code that the client opens the
  adapter's placeholder, never its own Disassembly View, so the placeholder
  has to carry that weight itself. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`
  "Instruction granularity" and "The document's content — increment 5";
  decisions and their negative controls in `ASSEMBLY_LEVEL_DEBUGGING.md`;
  tests in `TEST_CATALOG.md` "O." through "T.". Fixed a latent HANG in the
  source-level step-over on the way: a transient step breakpoint rejected by
  the recursion guard was re-planted under the parked PC and re-trapped
  forever. Surfaced, not fixed, while building increment 5: an exception
  stop's reported frame 0 does not reliably resolve to the true faulting
  address in code with no debug info (`KNOWN_UNKNOWNS.md`).
- Win32 (32-bit) targets — **DONE**. Run control, locals, object expansion,
  evaluation and the multi-BPL case all work on a WOW64 target from the same
  64-bit adapter binary. See "Target architecture" under Implemented features
  and in `DAP_DEBUGGER_ARCHITECTURE.md`; what is still open (x86 float / Int64
  synthetic-call results, `-$O+` locals, Win32 TLS segment bases) is in
  `KNOWN_UNKNOWNS.md`.
- Per-thread STEPPING / run-control — **DONE** (step over/into/out target the
  DAP/MCP-selected thread; read-only per-thread inspection was already done).
  Synthetic-call evaluation still targets `FStoppedTid` (frame-independent, so
  it does not need per-thread targeting). See "Per-thread stepping" under
  Implemented features and `DAP_DEBUGGER_ARCHITECTURE.md`.

Variable / type system:
- Generics: `TList<T>` / `TDictionary<K,V>` / nested generics already inspect +
  enumerate (tests `Test_Types_GenericList_*`, `Test_E2_*`). No known generic gap.
- **Anonymous methods / closure capture frames — DONE** (increments A, B1a, B1b,
  and anon-method params; all un-gated, mono/BPL/NO_RSM green). Expanding a live
  closure value shows its captured fields; stopping inside the anon body shows the
  captured vars AND the anon method's own declared params (`arg1`..`argN`). See the
  closure increments below and "Variable inspection" above. Reverse-engineering
  findings kept for reference:
  * An anon method value is a REFCOUNTED interface (`Invoke` + IInterface). The
    captured state lives in a compiler-generated `…$ActRec` class instance.
  * OBJECT RECOVERY: the local holds an interface pointer that points INTO the
    object (at the interface field), not at its header. `object = interfaceRef - K`
    (K=24 in the probe); recover by scanning `interfaceRef - K*8`, K=0..8, and
    validating the candidate VMT (readable ClassName ShortString, sane InstanceSize).
  * FIELD NAMES ARE NOT IN RUNTIME RTTI: `$ActRec` has `VMT[-160]=nil` (no extended
    field table), so DelphiRtti's VMT field enumeration finds nothing -- closure
    expansion must be DEBUG-INFO-driven (GetClassMembers on the `…$ActRec` class).
  * DEBUG INFO HAS IT EVERYWHERE (corrected): the captured field names/offsets are in
    the embedded TD32 (exe AND bpl) and the `.rsm`; TD32 already DECODES the class
    FIELDLIST. The only catch was a NAME-KEY mismatch: TD32 keys the class in the
    Itanium-mangled `_ActRec` form while the runtime VMT ClassName + RSM use the source
    `$ActRec` form. Fixed: `TTD32FileReader.GetClassMembers` retries `$`->`_`. So this
    is NOT RSM-format-only -- it works from TD32 (BPL + NO_RSM) too.
  * INCREMENT A -- DONE (2026-07-18). A live `reference to procedure/function` local
    is now EXPANDABLE: `TVariableExpander.TryRecoverClosureObject` recovers the
    `$ActRec` object (scan `interfaceRef - K*8`, VMT-validate, accept only a class
    whose name contains `$ActRec` with debug-info members), then mints an
    `exRsmMembers` expansion so the captured fields render from
    `GetClassMembers($ActRec)`. WORKS IN EVERY SCENARIO (mono / BPL / NO_RSM): TD32
    decodes the `$ActRec` FIELDLIST and `GetClassMembers` retries `$`->`_`
    (commit `d7c2324`), so the captured members come from TD32, not only the mono
    `.rsm`. Test `Test_Closure_ExpandsCapturedFields` (un-gated, all scenarios).
  * INCREMENT B -- still open, DEEP; FULLY CHARACTERIZED 2026-07-18. Stopped INSIDE
    the anon body (`CLOSURE_BODY`, line 453 -> RVA $15DE10), the frame mis-resolves and
    yields ZERO locals. Where the anon-body proc (`RunClosureSampler$ActRec.$0$Body`) is
    (and isn't), verified with a raw ALIGN_SYMBOLS dump + reader probes:
      - TD32 `.debug`: NO proc symbol for the anon body at all (the only ClosureSampler
        record is the OUTER proc $0204 at $15DE60). It has the LINE (453->$15DE10) from
        SOURCE_MODULE but no GPROC/LPROC, so RvaToFunctionName / GetLocalsForFunctionByRva
        return nothing. (Not the `Friendly=''` skip -- forcing raw names in changed the
        proc count by 0.)
      - MAP: also returns (none) for RvaToFunctionName($15DE10), but HAS the line AND the
        `$pdata$_ZN...RunClosureSampler_ActRec7_0_Body` mangled symbol -- the same shape
        MapFileReader already correlates for `_ZZ$pdata$` nested procs (FRvaToParent).
      - RSM/DCP: HAS the proc name `RunClosureSampler$ActRec.$0$Body` and its locals, but
        no RVA index (no line table), so it can't do RVA->proc by itself.
    B1a -- FRAME RESOLUTION: DONE (2026-07-18). It turned out the MAP already has a
    PLAIN code public `TestTargetCore.RunClosureSampler$ActRec.$0$Body` at the anon
    body's start RVA -- `MapFileReader` was just DROPPING every `$`-containing public
    (a too-broad `$pdata$`/`$unwind$` skip). Narrowed the skip to only `$pdata$` /
    `$unwind$`; now RvaToFunctionName($15DE10) -> `RunClosureSampler$ActRec.$0$Body`
    (was clamping to a neighbouring `TList<>`). No .pdata parsing needed after all.
    Suite still 819/817/0/0/2.
    B1b -- CAPTURED VARS INSIDE THE BODY: DONE (2026-07-18). No provider carries the
    anon proc's stack locals (TD32 has no proc symbol -> no BPREL32; RSM returns none
    for `RunClosureSampler$ActRec.$0$Body`), so `TDebugSession.GetLocals` now, when the
    frame is an anon body (`IsAnonBodyFunc`), locates the hidden Self via
    `TryFindClosureSelf` (scan the param registers + an RBP/RSP window for a VMT-valid
    object whose class contains `$ActRec` with debug-info members) and surfaces its
    captured fields as locals (read at Self+offset, formatted through LocalToSession).
    So stopped inside a closure the captured vars appear as locals (CapInt/CapStr).
    Works in EVERY scenario (mono / NO_RSM / BPL). Test
    `Test_Closure_CapturedVarsVisibleInBody`. The BPL case needed the module MAP
    to be RANGE-SCOPED: `EnsureModuleMap` now registers it via `AddModuleProvider`
    (was flat `AddProvider`), so the anon-body frame name -- which only the MAP has --
    falls through the ranged BPL-TD32 (owned-but-none) instead of being blocked.
  * ANON-METHOD PARAMS -- DONE (2026-07-19). The anon body's OWN declared params
    (e.g. `procedure(X: Integer)`, invoked `Clo(7)`) are now surfaced. No local/param
    provider carries their stack slots (the anon body frame has no BPREL/local
    record), but the method SIGNATURE does: new TD32 method-signature decoder
    (`IMethodSignatureProvider.TryGetMethodParams`) walks the class FIELDLIST
    LF_METHOD -> LF_METHODLIST -> LF_MFUNCTION -> LF_ARGLIST on demand
    (Borland ARGLIST = count(u16) + count*type(u32); methodlist entry = attr(2)+
    mfunction(4)). `TDebugSession.AppendAnonMethodParams` maps each declared param
    to its Win64 ABI home slot via `IDebugTarget.CurrentFrameParamHomeAddr`
    (RBP + subRspN + extraPush + 16 + 8*abiIndex; Self is slot 0, declared params
    start at slot 1) and reads the value. Names are unavailable (a CV ARGLIST is a
    bare type list) so params surface positionally as `arg1`..`argN`. General +
    ABI-correct (no hardcoding); works mono / BPL / NO_RSM. VERIFIED across 8
    signatures (`RunClosureParamSampler`, markers `CLOP_*`, tests
    `Test_ClosureParam_*`): 2 ints, string, **Double (XMM spilled to the home slot
    correctly)**, Int64, Boolean, **object (displays `$addr (TWidget)` + expandable**
    -- `GetTypeName` resolves the pointer-to-class param to the class), mixed
    int/string/float/bool (positional slot mapping), and **6 ints (args 5-6 spill
    past the 4-slot register home area onto the stack -- the positional formula still
    resolves them)**. Verified with a one-off closure-parameter probe (findings recorded
    here; the probe itself was not retained). A per-param try/except
    guard keeps one bad param from dropping the other locals. Limits: values masked
    by type width; a `var`/`const` scalar param shows the passed pointer, not the
    pointee; params surface only for a CAPTURING closure (a non-capturing lambda has
    no `$ActRec` Self to anchor from); assumes the standard Delphi prologue (the same
    assumption the whole local readout makes -- and we never debug optimised targets).
  * TryFindClosureSelf STALE-OBJECT FIX (2026-07-19). The closure Self was located
    by a blind register/stack scan for any VMT-valid `$ActRec`; with more than one
    closure fixture live it could latch onto a STALE `$ActRec` pointer left on the
    stack by an earlier closure -> wrong class -> wrong/absent methods. Now Self is
    read DIRECTLY from its Win64 ABI home slot (`CurrentFrameParamHomeAddr(0)` --
    Self is param 0), which is exact; the scan remains only as a fallback. Surfaced
    by the multi-signature param fixture (the string/mixed closures picked up the
    earlier `RunClosureSampler$ActRec`).
  * FIXTURE CAVEAT (learned the hard way): adding a CAPTURING closure INSIDE an
    existing proc (`RunTypeSampler`) broke 26 of its own `TYPES_BODY` local-inspection
    tests -- capturing a variable relocates the outer proc's frame layout, so its
    other locals no longer resolve at the expected RBP offsets. The closure fixture
    MUST live in its OWN dedicated proc. Reverted for now; re-add in a separate proc
    when implementing.
    Proven by one-off probes: an in-process closure-layout dumper plus a closure
    inspection probe driven through the adapter (findings above are the retained record).

Evaluate / expression grammar:
- All Pascal syntax wired and tested: array / string indexing, method
  calls, free-procedure / function calls, property access, comparison
  / arithmetic / boolean ops, string concat, enum literals + `[a, b]`
  set literals, `True` / `False` / `nil`, sub-8-byte type masking,
  type casts (primitive + class), `is` / `as`, `Length` / `SizeOf` /
  `Ord` / `Low` / `High` intrinsics. Return-type ABI dispatch is
  driven by reading the function's `Result` local out of the RSM
  `$28` record (var-out functions tag `Result` as `$23` instead of
  `$20`).

- **Safe-getter safelist — increment 1 SHIPPED (0.6.0), increments 2-4 open.**
  A property backed by a getter cannot be expanded without CALLING it, and an
  arbitrary getter can allocate, lock or raise inside a stopped process. The
  safelist is the list of getters a call is allowed to be made for automatically.
  * **Built:** `DebuggerCore\SafeCallPolicy.pas` — five discovery tiers with a
    fixed precedence (`user.safelist.json` > source-anchored ancestor walk >
    source-path pool > user-global generated > shipped), category verdicts
    applied in `AllowsAutoCall` (pure / trusted / mayRaise call automatically;
    lazyInit / conditional / unsafe / deny never do), per-archive parse that is
    lazy and mtime-validated, atomic sorted writes of the user file, and
    `DELPHI_DEBUGGER_SAFELIST_DIR` to redirect it in tests. When a call is
    allowed the expander runs EXACTLY the call the "expand to evaluate" click
    would have made (`EvaluateGetterInto`) — no second call path. Rows carry
    `SafelistKey` (declaring class + getter name, falling back to class +
    property); indexed properties stay excluded. DAP: `delphiSafelistAdd` /
    `delphiSafelistRemove` / `delphiSafelistReload` plus an
    `invalidated(variables)` event so the panel re-renders at once, with
    `delphiSafelistKey` on the rows; VS Code contributes Always / Never entries
    to the Variables and Watch context menus. Tests: `SafeCallPolicyTests` (9),
    `SafelistDapTests` (2).
  * **Increment 2a — the automatic-call time budget — DONE.** An authorised
    getter used to be called with the same 8 s watchdog as an explicit "expand
    to evaluate" click, so ONE blocking getter froze the Variables panel for the
    whole timeout, once per authorised row. What bounds the wait now is the
    BURST, not the call: `IDebugTarget.BeginAutoCallWindow` /
    `EndAutoCallWindow` / `AutoCallWindowExhausted`, opened by
    `ExpandProperties` around a whole property group for `AUTO_CALL_WINDOW_MS`
    (1000), with each call inside it clamped to
    `min(now + REMOTE_CALL_AUTO_TIMEOUT_MS, window deadline)` — 400 ms, declared
    beside the 8 s constant it qualifies. Past the deadline a row defers without
    calling at all, and a call the watchdog cut short defers too rather than
    rendering `<evaluation cancelled>` as if it were the value, so the user's own
    click still gets the full budget. Two consequences, both deliberate: the
    outcome depends on ROW ORDER (a blocking getter eats the window, so rows
    after it defer until re-expanded), and a cut-short getter leaves the debuggee
    thread inside its blocking call, so nothing else can be called on that thread
    until the block ends (`TRAPS.md` -> "Synthetic calls into the debuggee").
    Regression: `SafelistDapTests.AnAuthorisedGetterThatHangs_DefersInsteadOfHoldingThePanel`
    against `TWidget.SlowScore`, a getter that sleeps 5 s. The budget is
    hardcoded on purpose; a launch.json setting is the answer only if real use
    shows the fallback is too eager.
  * **Open, design settled 2026-08-12:** (2b) an entry-byte hook sniff (`E9` /
    `FF25` -> defer rather than call, because a hooked getter is not the code the
    safelist vouched for) — the work there is telling a DETOUR from Delphi's own
    legitimate import thunks, which are `FF25` too, by resolving the jump target
    and checking whether it lands in the module the symbol belongs to; (3) the
    AI-agent contract — a JSON schema, a `SafelistProbe` lint, the
    agent itself under `DevTools\safelist\`, and a distributed RTL archive, which
    is where `dependsOn` resolution lands (direct cross-library, and virtual via
    the concrete class VMT); (4) optional machine screening with Zydis for the
    hover tier. **Hover stays call-free until (4) exists.**

Manual verification still open (needs a human in VS Code; no code is blocked on it):
- Memory view: payload behaviour on a string and on a dynamic array in both
  panels, a byte WRITE through the `edit` toggle, and whether the changed-byte
  highlight survives the pane's own re-measure.
- `F10` at an exception stop lands on the `except` / `finally` that receives it;
  on an x86 `try/finally` it must REFUSE with a visible reason — the refusal is
  the correct behaviour, not a defect.
- Breakpoints panel -> "Add Data Breakpoint at Address", which has never been
  driven by hand.
- Hydra2: breakpoint in a BPL loaded after startup, then locals and evaluate.
  The only core use case the suite does not reproduce.

Project / packaging:
- Publish the VS Code extension instead of manual local install.

Rich VS Code GUI extension (partly built):
- The extension is no longer a bare debug-type contribution. It has a `main`,
  activation events, commands (exception-rules editor, rule wizard, raw-stack
  toggle, process picker, update check), a `DebugAdapterTrackerFactory`, a
  `DebugAdapterDescriptorFactory`, two webviews (the exception-rules editor and
  the memory view) and its own node test suite (`install\extension-tests\run.bat`,
  no bundler and no `node_modules` — plain CommonJS, deliberately).
- Both channels to the adapter are in use: custom REQUESTS
  (`delphiSetRawStackScan`, `delphiMemoryExtent`) and custom EVENTS
  (`delphiProgress`, `delphiLog`), plus the standard ones the tracker watches.
- Still unbuilt, in rough order of value: a loaded-modules / BPL tree (the
  first natural TreeView, and the one that answers "which module has symbols"),
  a thread/stack dashboard, a register grid, an RSM + TD32 symbol/type
  explorer, inline value decorations.
- Related: ties into the status-bar / progress-cue UI-feedback item.

Diagnostic logging:
- `%TEMP%\dap_adapter.log` is opt-in via `"diagnosticLog": true` in
  launch.json (or env var `DAP_LOG=1`). Default: off.

Architecture / portability:
- **`IDebugTarget` abstraction** — DONE. Lives in `DebugTarget.pas`.
  `DapServer.FDebugger` and `TExprEvaluator.FDebugger` are typed as
  `IDebugTarget`; `TWinDebugger` is the only implementation today.
  Win32 / Windows-ARM (or attach-mode, remote, …) implementations
  plug in without touching the DAP layer or evaluator.

Small defects seen in the live Hydra2 multi-BPL session of 2026-09-22 (the
session itself found nothing broken; `set_breakpoint` and the config reader were
fixed in the same pass):
- `get_loaded_modules` lists `vcl290.bpl` five times, including the 32-bit copy
  from `bin\`, at bases later reused by other packages. Likely resource-only
  loads, or unloads that never leave the list; cause not verified.
- `launch_from_config` / `attach_from_config` ignore `modules` (per-package
  `.map` / `.rsm` / `.dcp` overrides), which the DAP launch reads. That one is
  project knowledge and belongs in the reader; `exceptionFilters` and
  `stepIsolation` deliberately do not (see `MCP_SERVER.md`).
- A frame whose parameter the compiler never stored (an unused `Sender`)
  shows `"arguments": "TObject"`, the type without a name.

## Important technical discoveries

- **A console child receives its parent's standard handles even with
  `bInheritHandles = False` (2026-11-08).** When a console-subsystem process is
  created sharing its parent's console and without `STARTF_USESTDHANDLES`,
  Windows hands it duplicates of the parent's standard handles, pipes included.
  Measured with `DevTools\McpStdioProbe`: the debuggee's output reached the MCP
  client's pipe, and its `ReadFile` on stdin took 64 bytes of the client's next
  request. A GUI-subsystem child receives none of them. Only an explicit
  `STARTF_USESTDHANDLES` launch, with inheritance limited by
  `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, keeps the protocol channel to the
  debugger alone (`docs/TRAPS.md`).
- **An ended session must not hold the debuggee's build outputs (2026-09-21).**
  The MCP server keeps an ended `TDebugSession` until the next launch, so
  anything it holds stays locked, and rebuilding the target failed with
  `F2039` until the server was killed. `DevTools\SessionEndLockProbe` found two
  holders.
  (1) `TTD32FileReader.LoadFromFile` maps the exe BEFORE finding out it has no
  TD32, and raised without unmapping. On a MAP-only exe the reader is then never
  registered, so nothing released it, and the exe stayed locked even after the
  session was freed, until the process exited. It now unmaps on any failed load
  (both `LoadFromFile` and `LoadFromTdsFile`).
  (2) At a natural exit the session released only the TD32 readers
  (`ReleaseMainSymbolMapping`). The MAP, RSM and JCL readers kept the `.map` and
  `.rsm` mapped; they are released too now, and re-latched for a reload.
  What remains right at the end is the kernel tearing the exited process down:
  the image section goes a moment AFTER the last debug event, well within a
  second (`SessionEnd_ReleasesTheDebuggeeFiles` allows a grace period for it).
- **Two stops can share thread, RIP and RSP (2026-09-21).** One routine called
  from two sites of the same frame reaches a breakpoint inside it at the same
  RIP and RSP; only the return address above the frame differs. The engine's
  per-stop frames cache (`GetStackFrames`) was keyed by exactly those three and
  never cleared between stops, on the assumption that "any step/continue
  changes RIP or RSP". So the second stop showed the first call site as its
  caller, for every debug-info format. `ReportStopped` now clears the cache
  (`CallStack_SameRoutineFromTwoCallSites_ShowsEachCaller`). The stale stack
  first looked like a different defect — "continue after stepping onto a
  breakpoint re-stops on it" — until the frame-1 return address showed the
  second stop was the SECOND call, correctly reached.
- **A MAP's `SSSS:XXXXXXXX` is a linear address only in the segment table
  (2026-09-21, GitHub issue #12).** Everything after it uses the same notation
  for segment-relative offsets. The segment-table scan relied on those offsets
  staying below the preferred base; on an image whose `.text` exceeds 4 MB the
  detailed map overwrote segment 1's base, and every MAP-bound breakpoint was
  reported verified but planted at an unmapped address. The scan now ends with
  the table. Verifying the fix on the real 139 MB / 359 MB Hydra2 MAPs
  (`DevTools\MapLineRvaProbe`) exposed three more MAP-reader defects that no
  fixture can: only a file's first `Line numbers for` section was indexed
  (`.itext`, generic instantiations), address → line answered from whatever
  happened to be loaded (wrong file, order-dependent), and a full re-sort after
  every file load. All fixed in the same change. A follow-up drops "ghost" line
  records, i.e. records lying in another unit's code according to the detailed
  map (a Win32 unit's `end.` inside the next unit's first routine: 1410 of 6594
  units on Hydra2). It also fixes a race that left a breakpoint bound during
  MAP indexing unverified for the whole session. See
  `DAP_DEBUGGER_ARCHITECTURE.md`, "MAP segment tables and the target's pointer
  width".
- **Host and target pointer size are not the same thing (2026-07-25).** On x64
  they coincide, so every site that conflates them is correct *by accident*.
  Pointing the debugger at a different bitness found three such sites that
  nothing else would have: the `$ActRec` closure scan and the `Self` stack scan
  strode target memory by the host's `SizeOf(Pointer)`; `LocalReadSize` returned
  8 for everything "pointer-sized or unknown"; and `ExprEval`'s own read path
  (`PrimTypeSize` / `SizeForKind`) did the same, independently, so a string
  handle read 8 bytes and rendered as a read failure. The failure mode is
  consistent and nasty: the neighbouring slot is spliced into the high half and
  the result is a *plausible* wrong value, not an error. The width rule now
  lives in one place, `LocalReadSize` in `DelphiValueReaders`, and the strides
  come from `TTargetLayout`.
- **Three latent x64 defects found while building Win32 support (2026-07-25),
  all independent of it:**
  1. The byte-pattern prologue matcher was blind to the x64 stack-probe loop
     emitted for frames larger than a page (`push rbp` then `B8 <size>`, not
     `sub rsp`), so it reported frame size 0. Measured with
     `DevTools\PrologProbe.exe`: a routine whose real frame is 16464 bytes read
     as 0, and its locals then resolved 16408 bytes below the frame. Masked in
     practice because the `.pdata` strategy normally answers first — but it
     breaks for any module without unwind data.
  2. An unrecognised prologue was indistinguishable from a zero-byte frame.
     `ReadPrologInfo` now reports whether the prologue was understood and all
     four callers refuse rather than guess (a pure-`asm` routine can be
     frameless while debug info still lists its parameters, and the RTL is full
     of them). See "Local variable readout" in `DAP_DEBUGGER_ARCHITECTURE.md`.
  3. `ReadPEPreferredBase` rejected any image that was not PE32+ and fell back
     to a hardcoded `$400000`. PE32 keeps `ImageBase` at a different offset
     (optional header `+$1C`) and a different width (4 bytes), so a PE32 module
     with a non-default preferred base had every segment base corrupted — and a
     runtime BPL is exactly where that arises.
- **Win32 tooling, kept as stable probes** (`DevTools\`, argv-driven, documented
  in `DevTools\README.md`). Each derives its constants by searching with an
  identity predicate the compiler can verify, and the ones that measure layout
  are compiled with both `dcc32` and `dcc64` so the `dcc64` column must
  reproduce the values already in the shipping code before the `dcc32` column is
  trusted — no 32-bit constant is a scaled 64-bit one.
  - `VmtProbe` — VMT metadata slot offsets by identity predicate.
  - `PrologProbe` — prologue shapes across 17 deliberately shaped routines, with
    the return-address slot located at run time so a wrong decoder shows up as a
    mismatch instead of a plausible number. Carries a verbatim copy of the
    shipping x64 matcher, updated in step, or it stops being evidence.
  - `Wow64StackProbe` — launches a 32-bit target under the debug API and walks
    it with `StackWalk64` / `IMAGE_FILE_MACHINE_I386`; `-step` reports which
    exception code a single step raises.
  - `MapSegBaseProbe` — cross-checks derived MAP segment bases against the PE
    section table.
  - `Td32ProcNesting` — walks TD32 proc records and their `pParent` links.
  - `Win32SessionProbe` — drives a real `TDebugSession` end to end (bind, fire,
    stop location, stack, locals, expansion, evaluation). Nothing in it is
    32-bit specific, which is the point: the same probe against either bitness
    makes a difference between two runs a real difference.

- **MCP session/process lifecycle bugs from a real DGOdacTests session (2026-07-17).**
  Three defects reported driving `DelphiDebuggerMcp.exe`; two fixed, one disproved:
  - **Session stuck after terminate (FIXED).** `TDebugSession.Launch/Attach` reject any
    state other than `dsNone`; after a debuggee ended the server kept the terminal-state
    session forever, so every later `launch_debuggee` failed with "A debug session is
    already active". Fix: `TMcpServer.EnsureFreshSessionForStart` recreates `FSession`
    when it is in `dsExited/dsDetached/dsTerminated` (or `HasExited`), called at the top
    of every launch/attach handler (and `PerformAttach`). A genuinely live session is left
    intact so a concurrent start is still rejected.
  - **Zombie debuggee locked the .exe (FIXED).** `TWinDebugger.Terminate`'s kill path
    called `TerminateProcess` but never consumed the resulting `EXIT_PROCESS` event, so the
    debug object held the killed process as a zombie -- image section mapped, `.exe` locked,
    rebuild `F2039` -- until the debugger process itself exited. Fix: `DrainUntilExit`
    pumps `WaitForDebugEvent`/`ContinueDebugEvent` until the terminal exit (3 s cap; falls
    back to `DebugActiveProcessStop`), then `CloseTargetHandles` closes the process/thread
    handles immediately. `Destroy` now delegates to `CloseTargetHandles` (idempotent).
    Regression: `DebugSessionTests.Terminate_ReapsDebuggeeProcess` (new
    `TDebugSession.DebuggeeProcessId` accessor + `OpenProcess`/`GetExitCodeProcess` poll).
  - **"verified breakpoint never fires" (NOT a wrong-file bind).** Reported on
    `Oracle.pas:2018` in a 57 MB DGOdacTests.exe; suspected basename collision with
    `doa\Oracle.pas`. Probed the real exe: TD32 `SourceLineToRva("oracle.pas",2018)` binds
    UNIQUELY to `$988A00 = TOracleQuery.FieldOptional`, round-tripping to `oracle.pas:2018`
    -- the correct DGOdac unit. TD32 NAMES stores only the BASENAME (`oracle.pas`, no
    directory), so full-path disambiguation is impossible AND unnecessary here (line 2018
    has code in only one unit; DOA's line 2018 is a type decl with no line record). The
    engine plants at the same RVA `DoSetBreakpoints` resolves, and BPs set at entry plant
    via `ApplyAllBreakpoints` (FFirstBreak already true). **Reproduced as WORKING
    (2026-07-17):** a probe driving `TDebugSession` directly against the real DGOdacTests.exe
    with the exact launch args (a one-off breakpoint-fire repro harness) reports `verified=True`
    and stops at `Oracle.pas:2018` in `TOracleQuery.FieldOptional` (reason=breakpoint) on the
    FIRST continue, before any exception. So bind/plant/fire is correct in the current build;
    the user's original non-firing was not reproducible -- most likely environmental /
    data-dependent, or a compromised session (the same session then hit the terminate/relaunch
    bugs above). Tooling: the TD32 line-binding check is now `DevTools\Td32LineLookup.exe
    <module> <src> <line>`; the fire repro itself was a one-off harness (not retained).


- **RSM sidecar `.idx` freeze -- root cause + fix (2026-07-02).** The multi-second
  (30-70 s) SampleApp stall before the first step was `TRsmFile.LoadProcIndexFromSidecar`,
  NOT the eval module-loading sweep. The sidecar deserializer declared its loop
  counters (`I, J`) and section counts as `UInt32`; `for I := 0 to Count - 1` with
  `Count = 0` underflows `Count - 1` to $FFFFFFFF -> ~4 billion iterations over garbage.
  SampleApp has zero proc-locals (`ProcLocalsCount = 0`), so the cache failed on EVERY
  load after the first (which writes the sidecar) -- the freeze hit the 2nd+ session.
  Fixes (in `RsmFileReader` + `RsmDecoders`): signed loop counters with `Integer(Count)`
  bounds; sidecar read into a `TMemoryStream` up front (no per-field syscalls);
  `SidecarGuardCount` rejects any count that can't fit the remaining bytes (corrupt
  sidecar fails in ~0 ms instead of minutes of paging); `ExtractTypeInfoNames` /
  `ParseUserTypeTable` swapped the O(n^2) `Result + [Name]` append for a `TList`.
  Measured on SampleApp.rsm (2.2 MB): load = ~80 ms cold, ~0 ms warm -- and the sidecar
  cache now succeeds for the first time (it had never once loaded). For reference,
  TD32 full LoadFromFile is 157 ms (90% in ParseAllTypeTables); RSM was the real cost.

- **Cold `.idx` build: 2.2-2.4x faster and now REPRODUCIBLE (2026-07-20).**
  cxLibraryRS29.dcp (45.5 MB) 1200 -> 523 ms, Spring.Base.dcp 907 -> 374,
  DapAdapter.rsm 399 -> 164, TestTarget.rsm 299 -> 107 (median of 3, warm page
  cache, sidecar deleted per run). Four things mattered, in order:
  (a) the sidecar writers wrote one field per `WriteFile` syscall — a
  `TBufferedFileStream` took cxLibrary's write from 585 ms to ~10 ms, and that
  write sits *before* `FIndexReady`, so it was half the time `WaitForIndex`
  blocks; (b) `ParseUserTypeTable` called NESTED functions once per byte, and a
  nested function carries a static link so it can never be inlined — prefilter
  at the call site (same fix as `ScanForProcOffsets`); (c) fixed multi-byte
  anchors are one unaligned `PUInt64` compare, not a byte-compare chain;
  (d) the phase fan-out is now two waves (producers, then the consumers that
  read their output). Before (d) the build was lossy and non-deterministic —
  three cold builds of one `.rsm` produced three different sidecars, each
  missing a different subset of resolved type hints, and the degraded index was
  what got cached. Compiling `DebuggerCore` with `-$O+` was measured and is NOT
  worth it (~5%): these scans are memory-bound. `DevTools\PrebuildIdx.exe`
  builds sidecars for a whole directory offline and `-verify` SHA-256-compares
  them, which is the byte-identity harness for future parser changes.

- **RSM is optional (2026-07-01).** The debugger is fully functional without a
  `.rsm` file; TD32 (embedded `.debug`, always in sync with the binary) is the
  primary debug-info source.
  - **Shipped `.rsm` policy: load only if FRESH.** `EnsureMainRsm` / `EnsureDllRsm`
    skip a `.rsm` that is older than its binary (`SymbolFileIsStale`) and fall
    back to TD32 -- a stale `.rsm` can no longer silently mis-type variables (the
    original motivation). Absent `.rsm` -> TD32. `NO_RSM=1` forces it off entirely
    (used to validate the TD32-only path).
  - **`.dcp` is the same format as `.rsm`** (both read by `TRsmFile`) and is NOT
    gated. A BPL target is fully served by its `.dcp` + TD32 -- it never needed
    `.rsm`. Only a monolithic exe (no `.dcp`) ever used `.rsm`.
  - **Where the `.dcp` IS** (`ModuleSymbolLoader.ProbeDcpPath`): beside the
    package, and failing that in Delphi's installed layout, where `Bpl` and
    `Dcp` are SIBLING trees under the platform folder
    (`...\Studio\23.0\Bpl\Win64\libFoo.bpl` <-> `...\Dcp\Win64\libFoo.dcp`).
    Probing only beside the package -- which is what it did -- meant that for
    every IDE-installed package, i.e. most of a real application's, the `.dcp`
    was never found and the five capabilities below were silently lost.
    Measured on Hydra2: a `TDateTime` local read as a bare `Double`.
  - **5 capabilities remain RSM-format-only** -- available on a BPL (via `.dcp`)
    or a mono exe with a fresh `.rsm`, lost only for a mono exe WITHOUT `.rsm`:
    `.dpr` program-main-block inline-var locals; date/time alias fidelity
    (`TDate`/`TTime`/`TDateTime`, else shown as `Double`); cross-unit uses-scope
    resolution; unit-scoped consts; a nested-proc inline `Variant`. Guarded in the
    suite by `SkipIfNoRsm` (skips only in the mono scenario under `NO_RSM=1`).
  - Eval/property/method/enum/is-as tests use a **portable named-proc receiver**
    (`W`/`S` in `RunEvalTests`, marker `EVAL_BODY`, both scenarios) instead of the
    `.dpr` main-block `TheWidget`/`TheStuff`, so they exercise the real TD32 path.
  - Regression: `Test_StaleRsm_IgnoredFallsBackToTd32` backdates a temp `.rsm` and
    asserts a `TDate` local falls back to the TD32 base type.
  - See `KNOWN_UNKNOWNS.md` ("RSM dependency removed -- RESOLVED") for the probes
    and the full analysis.

- Delphi `.rsm` is Embarcadero's own format. Reverse-engineered.
  - Local var record (classic): `20 [LEN] [NAME] 66 00 00 [TYPEID] [OFFSET]`
    (5-byte payload).
  - Local var record (inline format): `20 [LEN] [NAME] 66 00 01 [?]
    [TYPEID] [OFFSET]` (6-byte payload).
  - Main-block locals use marker `$46` instead of `$66`. Same payload.
  - Filter to `FormatFlag = 1` when scanning `$46` records to skip RTL
    globals that share the byte.
  - User type table is consecutive `66 [LEN] [NAME] [HASH4]` records right
    after the `65 06 System [3 bytes]` unit reference.
  - Procedure metadata between name and first local var is variable length
    (12 or 13 bytes observed); scan with an upper bound.
  - **Win64 RSM has no source line-number table.** Exhaustive search
    confirmed. Line<->RVA mapping comes from the TD32 SOURCE_MODULE
    subsection in the EXE's `.debug` PE section (preferred) or the
    MAP file's "Line numbers for" sections (fallback). The RSM was
    not designed to carry line info on Win64.
  - **`$2C` field with class type** -- carries an ODD 2-byte VLE
    TypeId equal to the matching `$2A` class declaration's TRAILER
    hash, not its declaration TypeId. `LookupTypeName` checks both
    `FTypeIdToName` (declaration TypeId) and `FClassHashCandidates`
    (trailer hash). Verified against `Exception.FInnerException` =
    `Exception`.
  - Tag `0x25` = named constant record (`const FOO = 'foo'` confirmed).
  - `63 9E` = EH/unwind symbol records (`$unwind$_`, `$pdata$_`); fill
    inter-procedure gaps in the symbol area.
  - `10 0F lo hi` = relocation/fixup entries for embedded stripped proc
    code; RVA = `(hi*256+lo)*32+16`; scattered through entire RSM.
  - Module record near end of RSM: `31 02 ED ED [flags][pathlen][path]
    [startRVA u4][codeLen u4][...]`.
- **Delphi Athens 36 Win64 VMT layout (empirical)** — the source constants
  in `System.pas` (`vmtTypeInfo=-144`, `vmtFieldTable=-136`) do NOT match
  what the compiled runtime actually uses:
  - VMT[-176] = SelfPtr (matches source `vmtSelfPtr`)
  - VMT[-168] = TypeInfo/ClassInfo address (source calls this `vmtIntfTable`)
  - VMT[-160] = pointer to `TVmtFieldTable` (source calls this `vmtAutoTable`)
  - VMT[-152] = InitTable (source `vmtInitTable`)
  - VMT[-144] = 0 for classes without `{$M+}` (source calls this `vmtTypeInfo`)
  - VMT[-136] = ShortString class-name + padding + TypeInfo pointer composite
  - VMT[-128] = raw `InstanceSize` integer (not a method table pointer)
  - VMT[-112..-96] = ClassName / InstanceSize / Parent (match source)
  `DelphiRtti.pas` uses `VMT64_TYPEINFO = -168` and `VMT64_FIELDTABLE = -160`.
  These offsets now live per target bitness in `TTargetLayout`; the Win32 values
  and the measurement method are in `TD32_FORMAT_NOTES.md` ("Runtime VMT slot
  offsets per target bitness"). A slot is one TARGET pointer wide, never a fixed
  8 bytes.
  The `TVmtFieldTable` at VMT[-160]^: `Count(2) + ClassTab(8) + ExCount(2) +
  TFieldExEntry[]`. For classes without `{$M+}`, Count=0; ExCount = number of
  extended fields. Each `TFieldExEntry` = Flags(1) + TypeRef:PPTypeInfo(8) +
  Offset(4) + Name:ShortString + AttrData(2).
- **Debug event loop — ContinueDebugEvent must be called for EVERY event**,
  including first-chance exceptions the debugger does not stop on. Failing to
  call it leaves the process permanently suspended. Non-stopping first-chance
  exceptions must use `DBG_EXCEPTION_NOT_HANDLED` so the program's own SEH
  handler runs. Stopping exceptions (AV, Delphi `$0EEDFADE`, second-chance)
  also store `DBG_EXCEPTION_NOT_HANDLED` in `FPendingContinueStatus` so that
  when the user presses Continue, the exception is passed to the program's
  `try/except` handler rather than being silently swallowed. That status is
  **consumed**, never overwritten: the three step command handlers each assigned
  `DBG_CONTINUE` over it, which swallowed the exception and (for a hardware
  fault) re-executed the faulting instruction forever. See
  `DAP_DEBUGGER_ARCHITECTURE.md` → "Stepping at an exception stop" and
  `TRAPS.md`.
- **Stepping at an exception stop — implemented.** All three source-level step
  kinds run to the first `except` / `finally` block up the stack that actually
  receives the exception, via a one-shot breakpoint at a handler address derived
  from the binary (the trap flag does not survive exception dispatch — measured).
  Where the block cannot be PROVEN it refuses with a reason that names what is
  missing: on x86 that is every `try/finally` and every bare `except`, whose
  `fs:[0]` registration record carries no table. Formats in `EH_FORMAT_NOTES.md`,
  flow and refusal table in `DAP_DEBUGGER_ARCHITECTURE.md`, tests in
  `TEST_CATALOG.md` section V.
  Common "noise" first-chance codes seen in large Delphi apps:
  `STATUS_GUARD_PAGE_VIOLATION` ($80000001, fires on every stack/heap page
  growth), C++ SEH probing, CLR internal exceptions.
- **`$exception` as an expression token — implemented.** It is matched in
  `TExprEvaluator.ParsePrimary` before the integer-literal scanner (`$` opens a
  Pascal hex literal and `$e` is a valid one, so the scanner used to eat two
  characters and leave `xception` behind) and resolves to an ordinary
  class-typed operand. That is what makes `$exception.Message` work, and what
  makes `$exception` usable in a BREAKPOINT CONDITION — a path that never sees
  the DAP frontend's literal-string intercept, which is the only reason the name
  appeared to work at all before. No exception in scope yields
  `<no exception in scope: <reason>>`, never a parse error.
- **`$exception` for the whole life of a bare handler — implemented (x64).**
  A bare `except .. end` names its exception nothing and, measured, stores it
  nowhere: the block's first instruction is a `nop`. The object exists only on
  the RTL's per-thread raise list, so the debugger asks the RTL —
  `System.ExceptObject`, called in the target, resolved in the module the
  handler runs in and falling back to that module's export directory for a
  packaged RTL that ships without symbols (`TryResolveExportedRoutine`; getting
  this wrong reads another RTL's empty raise list and reports, confidently,
  that nothing is being handled). Gated on the PC being inside a bare-except
  block, so the row appears for every stop in the handler and disappears at its
  end. `IDebugTarget.TryGetHandlerException`; surfaced by
  `DapServer.AppendExceptionLocal` and `TDebugSession.AppendBareHandlerException`.
  Never offered beside an `on E:` alias. x86 refuses with a reason that names
  the limitation rather than rendering nothing.
- **The `on E:` alias of a handler in a PROGRAM MAIN BLOCK — implemented
  (x64).** `get_locals` lists it while, and only while, the stop is lexically
  inside that clause. It is not an ordinary local and never was: dcc gives a
  main-block alias a module-level static rather than a frame slot (measured on
  both bitnesses), so every symbol reader files it as a program-wide global —
  which is why `evaluate E` answered there long before Locals listed it, and why
  no amount of RSM scope-walking would have found it. The adapter locates the
  `on`-clause block from the routine's own scope + clause tables, decodes the
  block's first instruction (the store of the exception object into the alias)
  to learn the slot, and names it from the globals table.
  `TWinDebugger.TryGetExceptHandlerBlockAt` / `TryGetHandlerAliasLocal`; formats
  and the block-extent rule in `EH_FORMAT_NOTES.md`. Withdrawn again at the end
  of the block, which is what keeps it out of a sibling bare `except`, where the
  static holds a dangling pointer to the already-freed previous exception.
  x86 declines (no `.pdata`, so no block extents); a handler inside a PROCEDURE
  is unaffected on both bitnesses, its alias being a plain stack local.
- **Pause button** — implemented via `DebugBreakProcess`, which injects a
  temporary thread that executes `INT3`. The resulting `EXCEPTION_BREAKPOINT`
  arrives with an unknown VA (not in our BP list). Detected by `FPauseRequested`
  flag. Do NOT rewind RIP: the injected thread resumes from RIP+1 and exits
  normally on `ContinueDebugEvent`.
- Synthetic remote call into the debuggee:
  - Allocate trap byte (single `0xCC`) once via `VirtualAllocEx`, reuse.
  - Save full context, set `RIP` to target, `RCX`/`RDX` to args.
  - `RSP := (saved.RSP and not 15) - 40` for 16-byte alignment + shadow space
    so RSP is `8 mod 16` at callee entry per Win64 ABI.
  - Clear TF in `EFlags` before resuming. Inheriting TF from a breakpoint
    handler causes a single-step exception per instruction (hung the
    debugger when called from inside `@UStrAsg`).
  - Stacked arguments (5th and later): with the return address written at
    [RSP], the callee's 32-byte home area is [RSP+8..RSP+39], so arg 5
    goes at [RSP+40], arg 6 at [RSP+48], ... Writing them at [RSP+32]
    lands arg 5 in R9's home slot (clobbered by callee spills) while the
    callee reads garbage from the real +40 slot.
  - The injected call's return address is a one-shot trap INT3. If the
    callee RAISES, the exception unwinds PAST the synthetic frame and the
    trap is never hit — the wait loop must detect this (Delphi raise / AV /
    second-chance on the call thread) and abort: restore the saved context
    and return failure, while the thread is cleanly stopped at the
    exception event. Without it a watch/hover on a raising method hangs the
    whole adapter. Benign first-chance noise (guard-page) is passed
    through so legitimate calls still complete. Note: a pure Delphi raise
    continued with DBG_CONTINUE makes RaiseException RETURN (the raise is
    silently suppressed and the callee completes); only an AV livelocks —
    that is why the abort matters for both, and why the regression test
    uses an AV getter.
- Delphi string layout (`TStrRec`): `CodePage(2) + ElemSize(2) + RefCnt(4) +
  Length(4) + chars + null`. `RefCnt = -1` marks an immortal literal — used
  for the buffer we hand to `@UStrAsg` so the runtime never tries to free it.
- `var` parameters in Win64 Delphi pass a pointer in the parameter slot. To
  edit the caller's variable, write through that pointer — overwriting the
  slot just makes the parameter point elsewhere for the rest of the callee.
- **`$66` / `$62` / `$46` local-offset uses Delphi's variable-length signed
  encoding (VLE)**. After the marker / FormatFlag / TypeId bytes the offset
  payload is one or two bytes:
  - LSB of byte[0] = 0  →  1-byte encoding, decoded value = `SAR(Int8(byte[0]), 1)`.
  - LSB of byte[0] = 1  →  2-byte encoding, decoded value =
    `SAR(Int16(byte[0] | byte[1] shl 8), 2)`.
  The decoded value is the RBP-relative displacement RELATIVE TO a per-direction
  base: locals (negative displacements) anchor to `N − ExtraPushBytes`,
  parameters (positive displacements, addressed in the caller's shadow space
  above the prologue saves) anchor to `N + ExtraPushBytes`, where `N` is the
  operand of `sub rsp, N` in the prologue and `ExtraPushBytes` is the total
  of extra `push r64` instructions between `push rbp` and `sub rsp`.
- **Delphi VarArray storage order**: `TVarArray.Bounds` is stored in REVERSE
  declaration order — `Bounds[0]` is the outermost (last declared, slowest
  varying) dim, `Bounds[DimCount-1]` is the innermost. Addressing is
  column-major in user dims (first user index varies fastest). For
  `VarArrayCreate([1,3,1,4], varDouble)`, `Mat[i,j]` lives at
  `(i-LB_i) + (j-LB_j) * EC_i` in element units.
- **Delphi Win64 prologue patterns** observed:
  - `push rbp; mov rbp, rsp; sub rsp, N` — small leaf procs without managed
    locals. RBP at top of locals.
  - `push rbp; [push rX...]; sub rsp, N; mov rbp, rsp` — procs with managed
    locals (Variants, strings, dynarrays) or callee-preserved registers in
    use. RBP at BOTTOM of locals; locals live at positive RBP offsets in
    `[0..N)`. ExtraPushBytes counts the inter `push r64`s.
  Both patterns end up with the same local-addressing convention because RSM
  encodes offsets relative to `N − ExtraPushBytes` regardless of which prolog
  pattern is used.
- **Anonymous proc record (`$28 $00`)** holds the main-block locals in the RSM;
  the named program proc (`$28 0A TestTarget`) has no locals. Parser searches
  backward ≤256 bytes for the anonymous record as fallback.
- **`ReadFrameSize` must skip extra `push r64` instructions** between `push rbp`
  and `sub rsp, N`. Each extra push adds 8 to the effective frame size so that
  RBP-relative offsets resolve correctly.
- Step-out: read `[RSP]` is only correct at function entry. After the
  prologue moves `RSP` for locals + shadow space, the return address is no
  longer at `[RSP]`. Use `StackWalk64` (which honours `.pdata`) to get the
  caller's resume RIP from anywhere in the callee.
- **Identifying the OWNING module of code under runtime-package sharing.** When
  an exe and its runtime packages share a single RTL package, the `System`
  globals `IsLibrary` and `HInstance` hold the MAIN module's values everywhere
  (an exe host -> `IsLibrary=False`), even inside a loaded BPL — so they CANNOT
  tell exe-hosted code apart from package-hosted code. The reliable test is to
  resolve the module from a CODE ADDRESS that physically lives in the unit:
  `VirtualQuery(@SomeLocalProc).AllocationBase` is that module's load base, and
  `GetModuleFileName(base, ...)` yields its path (`.exe` vs `.bpl`). Used by
  `TestTargetCore.RunningInsidePackageModule` to run the portable object-method
  scenario only inside `TestSubject.bpl` (validated by a one-off module-ownership
  probe that called `VirtualQuery`/`GetModuleFileName` from both hosts; the finding
  above is the retained record).
- **RSM robustness fixes the TestTargetCore relocation surfaced** (all in the
  adapter, all green): (1) `DecodeClassMemberHash` decodes the 1-byte
  `$08 lo $FF` member hash as `$00lo` for unit-section Variant-D classes;
  (2) `ParseTypeDeclarationSection` also registers the even 1-byte low-byte
  class-hash candidate so those members bind; (3) `GetClassMembers` rejects
  built-in scalar/string type names (`IsBuiltinScalarTypeName`) — a primitive is
  never a class, which stops the 1-byte-hash collision from making
  `GetClassMembers('Integer')` spuriously true (it had broken `Integer(3.9)` ->
  class-cast -> raw bits); (4) `DapServer.FieldDrillDownRef` consults the live
  object's RTTI at the same offset before refusing a non-expandable RSM leaf —
  rescues a generic backing field (`TList<T>.FItems`) whose per-unit type-id
  mis-resolved.

## Build / run commands (stable)

Full rebuild (Debugme + VisualStudioCodeDelphiDebugger):

```bat
call scripts\build_debug.bat
```

Adapter only (faster iteration):

```bat
call scripts\build_dap.bat
```

Manual debug target build:

```bat
call rsvars.bat
dcc64 Debugme.dpr
```

Outputs:

```
samples\Debugme\Win64\Debug\Debugme.exe
samples\Debugme\Win64\Debug\Debugme.rsm
samples\Debugme\Win64\Debug\Debugme.map
VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe
```

RSM smoke test (`DevTools` tree, sources include the project's
`RsmFileReader` directly):

```bat
cmd /c "C:\Athens\GitHub\Win64Debugger\DevTools\build_all.bat"
DevTools\Win64\Debug\TestRsmParser.exe samples\Debugme\Win64\Debug\Debugme.rsm
```

VS Code:
- Open `DelphiDebuggerProj.code-workspace`, not the folder.
- Local extension lives in
  `%USERPROFILE%\.vscode\extensions\local.delphi-win64-debug\`.

## Diagnostic logging

`%TEMP%\dap_adapter.log`, line-timestamped. **Off by default**
(`DapProtocol.pas`); turned on by `"diagnosticLog": true` in `launch.json`, or
by `DAP_LOG=1` in the environment. One previous generation is kept beside it as
`dap_adapter.1.log`.

## Repository and release invariants (recorded 2026-08-08)

- **Branch topology (corrected 2026-08-23).** The branch of record is `main`,
  locally and on GitHub. There is nothing else.

  It used to say that `public-main` carried the real lineage and that `main` was
  an unrelated private archive never to be merged — and that sentence conflated
  two different branches that happen to share a name. The **local** `main` was
  the unrelated private archive; the **remote** `main` was, and is, the public
  default branch on the same lineage as everything else. Acting on the note as
  written, a push on 2026-08-10 created a second remote branch `public-main` and
  from 2026-08-12 all work went there, while `origin/main` — the repository's
  DEFAULT branch, and so what every visitor and every `git clone` gets — froze at
  the 12 August tree. It also silently broke `scripts/make_release.ps1`, whose
  `--target main` had been correct until that day: v0.5.0, v0.6.0, v0.6.1 and
  v0.6.2 all tagged the frozen commit instead of what they shipped.

  Resolved on 2026-08-23: `public-main` was merged into `main`, pushed, and
  deleted on both sides. The private archive is the local branch
  `obsolete-main` (root `5b447d4`, no upstream, never pushed, **never merge
  it** — it shares no ancestor with anything public). It exists on one disk
  only; back it up with `git bundle` rather than trusting the branch.
- **The extension manifest version is the single place the release script reads.**
- **The debug type is `delphi` since the Marketplace release; `delphi-win64` is
  an alias with identical attributes and is never removed**: renaming it breaks
  every existing `launch.json` and the RAD Studio plugin's output. The
  extension command ids (`delphi-win64.*`) and setting keys stay as they are
  for the same reason (`${command:delphi-win64.pickProcess}` is referenced
  from generated launch.json files). Only the diagnostics output channel was
  renamed (`Delphi Debug` -> `Delphi Debugger`) to match the command category.
- **The extension id is `mca-software.delphi-debugger`; the old sideloaded id
  `local.delphi-win64-debug` must never be installed beside it** (two
  contributors of one debug type make VS Code ask at every session start).
  The extension warns and offers the removal; `Install.exe` uninstalls it.
- **The MCP server's name is `delphi-debugger`** everywhere: in VS Code's MCP
  registry, inside the Claude Code plugin (whose tools are therefore
  `mcp__plugin_delphi-debugger-profiler_delphi-debugger__…`), and in the
  registration of a development build made by `register-mcp.ps1 <exe>`. The
  `claude mcp add` registrations of versions up to 0.10 (that name and the older
  `delphi-win64-debugger`) are removed once the plugin is installed, when they
  point at the stable copy.
- **Registrations that point at another executable are never touched** by the
  extension's sync, its command, its uninstall hook, `Setup.exe` or
  `register-mcp.ps1 -Unregister <exe>`: a development build registered under the
  same name is someone's decision. Only a plain `register-mcp.ps1 <exe>`
  replaces it, because the user asked for exactly that.
- **One source per editor: Marketplace or `Setup.exe`, not both.** A `.vsix`
  installed over a Marketplace copy is recorded as pinned and never updates.
  `Setup.exe` leaves such an editor alone.
- **Two distribution channels since 0.7.1 (2026-10-21).** The VS Code
  Marketplace (`mca-software.delphi-debugger`, uploaded by hand) is the route for
  VS Code and Insiders, and the editor updates it. The setup zip on GitHub stays
  for Cursor, Windsurf, VSCodium and Trae (the Microsoft Marketplace does not
  serve them, and the extension is not on Open VSX), for offline machines, and
  for machines that only want the MCP server. This supersedes the 2026-08-03
  decision to distribute by installer only.
