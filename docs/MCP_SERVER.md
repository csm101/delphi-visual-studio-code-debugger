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
  "Delphi Debugger" output channel. The command **Delphi: Register MCP Server
  with Claude Code** runs `claude mcp add delphi-debugger -s user -- "<stable
  path>"` (replacing whatever the name pointed at) and skips with a message when
  the `claude` CLI is not on PATH. Claude Code is also registered WITHOUT being
  asked, once per install of the extension, and unregistered when the extension
  is uninstalled; the rules are in `DAP_DEBUGGER_ARCHITECTURE.md` "The MCP
  server's three channels".
- **The setup zip** (`Setup.exe`, `scripts/build_setup_zip.bat`): run it and
  accept "Also install and register the MCP debug server?". It copies
  `DelphiDebuggerMcp.exe` to the same stable folder and `register-mcp.ps1`
  registers it with **Claude Code** (`claude mcp add … -s user`). It does not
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

### Session & process
- `launch_project` — **prefer this over `launch_debuggee` / `launch_from_config`
  when delphi-devkit (DDK) is present.** Args: `project` (required: a DDK
  project id, a project name, or a `.dproj` / `.dpr` / `.dpk` path; a path DDK
  does not manage is described ad hoc, `compiler` picking its compiler), `args`
  (overrides the run parameters DDK reports), `stopAtEntry`,
  `exceptionFilters`, `delphiExceptionClasses` as in `launch_debuggee`. The
  server runs `ddk.exe debug-target <project> --json` (located through
  `--ddk-exe`, then `DDK_EXE`, then PATH, then the packaged DDK extension's
  bundled copy), maps the reply onto the same launch request `launch_from_config`
  builds — executable or Host Application, `.map` / `.rsm`, source root and
  search paths, the project's own modules that exist on disk with their
  `.map` / `.rsm` / `.dcp`, the fused run arguments — and launches through the
  existing path. **Always stops at entry**, like `launch_debuggee`. The reply is
  the entry-stop snapshot plus `ddkProject`, `ddkProjectFile`, `ddkKind` and
  `ddkWarnings` (missing or stale `.map` / `.rsm`, a package not built).
  Errors from DDK — an ambiguous reference with its candidate list, an unknown
  project, `ddk.exe` not found — come back verbatim as the tool error. A
  project on a non-Windows platform (DDK reports `bitness: null`) is refused
  with DDK's warning text.
- `attach_to_project` — the same, for a running instance of the project's
  executable (the program, or the Host Application of a package / DLL). Args:
  `project`, `compiler`, `processId` (to pick one of several running
  instances; otherwise one instance attaches directly and several fail with the
  candidate list, as `attach_to_process` does), `killOnDetach`.
- `list_debuggable_processes` — pid, exe name/path, command line, parent pid,
  start time, architecture. Optional `nameFilter`.
- `launch_debuggee` — start a target under the debugger. **Always stops at entry**
  so you can set breakpoints before any user code runs; then `continue_and_wait`.
  Args: `program` (required), `args`, `mapFile`, `rsmFile`, `sourceRoot`,
  `sourceSearchPaths` (array of additional source roots — `;`-separated and
  `${env:VAR}` supported), `workspaceFolder`, `stepIsolationReleaseMs` /
  `stepIsolation` (a step keeps every other thread frozen, stepped-over calls
  included; released at once when the stepped thread waits on a lock a frozen
  thread holds, after this many ms — default 3000 — when it waits on an
  unowned object; `0` never releases, `"none"` never freezes; each release is
  reported by `get_debugger_output`). The same two arguments exist on
  `launch_project`, `attach_to_process` and `attach_to_project`.
- `launch_from_config` — launch from an existing VS Code `launch.json` or
  `.code-workspace` (the same file the DAP debugger uses; a workspace keeps its
  configurations under `launch`), so you need not restate program / map / rsm /
  source paths. Reads a `delphi` (or `delphi-win64`) configuration; JSONC
  (comments, trailing commas) and `${workspaceFolder}` / `${env:VAR}` are handled.
  Args: `configFile` (defaults to `.vscode\launch.json` under the current
  directory), `configName` (defaults to the first Delphi entry),
  `workspaceFolder` (defaults to the folder holding `.vscode`, or to a
  workspace's first folder). `attach_from_config` reads the same files.
  Only **project knowledge** is taken from the configuration: program, symbol
  files, source paths, arguments. The human's **run-control preferences** —
  `exceptionFilters`, `stepIsolation` — are deliberately not read: a
  configuration that silences every exception must not blind the agent, and
  which exceptions to stop on is the agent's call while it debugs
  (`set_exception_filters`, `set_step_isolation_release`, or the arguments of
  the tool). Nor is `delphiProjectFile` used to find rule files: see
  "Exception rules" below.
- `attach_to_process` — by `processId` or `processName`. An ambiguous name returns
  the candidate list instead of guessing; a different-architecture target is
  rejected. `killOnDetach` (default false).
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
- `detach_debugger` — leave the process running.
- `terminate_debuggee` — kill it.
- `stop_debugging` — detach an attached session, terminate a launched one.
- `get_debug_session_status` — state + current location when stopped, plus
  `stepIsolation` (`frozenPerStep`, `autoRelease`, `releaseMs`, `text`).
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
  "who writes past my array" hunt needs, which belong to no variable at all),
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
  not heap pointers),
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
  architecture gate). The live-attach stop handshake is covered by an
  elevation-gated test (`DebugActiveProcess` needs `SeDebugPrivilege`), so it is
  exercised when the runner is elevated and skipped otherwise.

These are tracked for the next phase. The DAP adapter is unaffected by any of the
above — it is untouched by the MCP work.

## Design decision: no `get_scopes` / `get_arguments` (recorded 2026-08-08)

Both are intentionally absent. The neutral model exposes a direct `get_locals`
plus opaque variable handles instead of scope-reference indirection, and arguments
are not reliably separable from locals without parameter metadata — DAP does not
separate them either, so the indirection would buy nothing and imply a distinction
the debug info cannot back.
