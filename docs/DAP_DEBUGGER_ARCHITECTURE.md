# DAP Debugger Architecture

Living specification for the Delphi Win64 DAP adapter implemented under
`VisualStudioCodeDelphiDebugger/`. Source of truth is the code; if this document and the
code disagree, the code wins. Update this file whenever a module's
responsibilities, threading model, or external contract changes.

Companion documents:
- `RSM_FORMAT_NOTES.md`, `RSM_RECORD_TYPES.md`, `RSM_FIELD_OFFSETS.md` —
  symbol-information format we consume.
- `KNOWN_UNKNOWNS.md` — open questions blocking further work.

## High-level wiring

```
VS Code ── DAP (JSON over stdio) ── VisualStudioCodeDelphiDebugger.exe ── Win32 Debug API ── Debuggee.exe
                                          │
                                          └── reads .map, .rsm, source files
```

The adapter is a single Win64 process, and that one binary debugs both x64 and
32-bit (WOW64) targets — see "Target architecture" below. VS Code spawns it via
the local debug-type extension and exchanges DAP messages on stdin/stdout. The
adapter spawns the debuggee with `DEBUG_ONLY_THIS_PROCESS`.

## Two frontends over one core (DAP + MCP)

The debugger engine is exposed through two frontends:

```
                 TDebugSession  (DebugSession.pas — JSON-free core facade)
                 owns: IDebugTarget engine + symbols + source + state machine
                  │                                   │
        TDapServer (VS Code, DAP)          TMcpServer (agent, JSON-RPC/MCP)
```

- `IDebugTarget` (`DebugTarget.pas`) is the low-level, frontend-neutral engine
  contract; `TWinDebugger` implements it.
- `TDebugSession` (`DebugSession.pas`) is a higher-level, still JSON-free facade
  that owns the engine plus the aggregate debug-info set, symbol readers, the
  `TSourceResolver`, the evaluator/value-formatter, and an explicit
  `TDebugSessionState` machine. It returns the neutral records in
  `DebugSessionTypes.pas` (no DAP ids) and drives async waits via a monotonic
  `StopGeneration` bumped on every stop/exit.
- `TMcpServer` (`McpServer.pas`) is a second frontend: newline-delimited JSON-RPC
  2.0 over stdio, exposing semantic tools to an autonomous agent. It shares the
  engine via `TDebugSession`; it does NOT round-trip through DAP. Shipped as a
  separate exe (`DelphiDebuggerMcp.exe`, `scripts/build_mcp.bat`). See `MCP_SERVER.md`.
- **Current status:** the MCP frontend is built on `TDebugSession` and covers
  launch/attach, breakpoints (incl. conditional/hit/logpoint), stepping, stack,
  locals + nested expansion (class/record/dynamic-array), evaluate, and multi-
  module/BPL symbols (see `MCP_SERVER.md`).
- **Phase B (delete DAP↔core duplication) — in progress.** `TDapServer` is being
  rewritten to delegate to the shared core instead of keeping its own copies:
  - **Source resolution: DONE.** `TDapServer.ResolveSourcePath` /
    `ResolveUnitToSource` now delegate to a shared `TSourceResolver`
    (`DebuggerCore\SourceResolver.pas`), configured from the source roots in
    `SetupDebugSession` / `HandleLaunch`. The ~230-line inline search +
    `FSourcePathCache` were removed; DAP suite stays byte-compatible.
  - **Remaining (blocked on session feature-parity):** the variable-expansion
    orchestration (the `Append*` family) can only move down once `TDebugSession`
    matches the DAP's expansion features (getter properties, Variant arrays), else
    the DAP would regress. Symbol-loading delegation is complicated by the DAP's
    background loader vs the session's synchronous loader. These stay as follow-up.
  Protocol-free coverage: `DebuggerTests\DebugSessionTests.pas`; MCP end-to-end:
  `DebuggerTests\McpE2ETests.pas`.

## Modules

- `VisualStudioCodeDelphiDebugger.dpr` — entry point. Calls
  `DapServer.RunDapServer`, unless the command line asks for the one-shot
  `--list-processes [name]` query (see `ProcessListJson.pas`), in which case it
  prints the process list and exits without starting the DAP loop.
- `ProcessListJson.pas` — `--list-processes [name]`: `ProcessEnum` serialized as
  a single line of UTF-8 JSON on stdout
  (`pid`, `parentPid`, `sessionId`, `name`, `path`, `commandLine`, `arch`,
  `canDebug`, `reason`). This is what the VS Code extension's attach process
  picker reads. It replaced parsing `tasklist` output in the extension, which
  was localized (the `N/A` placeholder is `N/D` on an Italian Windows), could
  not report a target's architecture, and did not expose the command line — the
  field that distinguishes two instances of one application. `tasklist /V` also
  measured 82 s for a full enumeration against 66 ms for this mode.
- `DapProtocol.pas` — DAP framing (`Content-Length` headers, JSON
  parsing), stdin/stdout I/O, log file at `%TEMP%\dap_adapter.log`,
  shared `TBpSpec` / `TCommand` types used by both layers.
- `DapServer.pas` — DAP request dispatcher. Owns the DAP-side state
  (capabilities, pending breakpoints, source paths) and the DAP message
  loop. Translates each DAP request into either an immediate JSON
  response or a `TCommand` posted to the debug thread.
- `WinDebuggerBase.pas` — `TWinDebugger`: the Windows debug loop. Drives
  `WaitForDebugEvent`, manages INT3 plant/remove, single-step, breakpoint
  reactivation, StackWalk64-based unwinding, synthetic remote calls into the
  debuggee, and the local/global variable readout. Everything here except the
  architecture seam (see "Target architecture" below) is bitness-neutral; the
  class doubles as the x64 implementation of that seam.
- `WinDebuggerX86.pas` — `TWin32Debugger`, a descendant of `TWinDebugger` that
  debugs a 32-bit (WOW64) target. It overrides only the architecture seam and
  inherits the event loop, breakpoints, stepping, module handling and the
  synthetic-call pump unchanged. Its call stack is walked from the code of
  each frame with the x86 walker of `SampleWalk.pas` ("Stack walking").
- `TargetLayout.pas` — `TTargetLayout`, the memory layout of the DEBUGGEE
  (pointer size, dynamic-array header shape, VMT slot offsets) as a plain data
  record. `SizeOf(Pointer)` describes the adapter and says nothing about the
  address space being decoded.
- `Disassembler.pas` — the disassembly seam (`DISASSEMBLY_PLAN.md` increment
  2): `IDisassembler`, `TDisasmInstruction`, `TDisasmMachineMode`,
  `TDisasmByteReader`. No third-party reference — see "Disassembly seam"
  below.
- `ZydisDisassembler.pas` — `TZydisDisassembler`, the Zydis-backed
  `IDisassembler` implementation. Everything that wants disassembly TEXT goes
  through it and never through `ZydisApi.pas`.
- `ZydisApi.pas` — the dynamic-load import unit for `Zydis.dll`. Two ways to
  decode one instruction: `ZydisDecodeOne` (length and text) and
  `ZydisDecodeDetail` (class, displacement and immediates with their byte
  offsets, branch target; no text and no operand decode, about 80 ns an
  instruction). The fields are read at offsets measured against the pinned
  headers (`ThirdParty\Zydis\PROVENANCE.md`, "Measured struct layout"). Fails
  closed without the DLL.
- `RoutineAnalysis.pas` — `TRoutineAnalyzer`: the analysis of one routine's
  code by following control flow from proven places. Boundaries, branch
  targets, tables, handler entries, call sites and unwinder windows, exits, and
  for each line record a verdict: confirmed, not code, or unconfirmed. Depends
  on `CodeMap.pas`, `Disassembler.pas` and `ZydisApi.pas` only; bytes come
  through a reader callback, so it runs on a file and on a live process. See
  "Routine analysis" below. Its first user is the breakpoint path, through
  `LiveCodeAnalysis.pas`.
- `LiveCodeAnalysis.pas` — `TLiveCodeAnalysis`: the code maps and routine
  analyzers of the modules of a LIVE session, built on demand and owned by
  `TDebugSession`. It answers the two questions the engine asks before it
  plants a source breakpoint: may the byte be written at this address, and
  where else was the line's code emitted within the same routine. Knows no
  session and no engine class: bytes through a reader, modules through a lookup
  callback. See "Breakpoints" below.
- `PeImageFile.pas` — `TPeImageFile`: a PE file mapped read-only and readable
  by virtual address, with the signature of `TDisasmByteReader`. It is what
  lets the routine analysis run on a binary that is never started (the sweep
  tool, the static tests). Depends on nothing of the engine.
- `MapFileReader.pas` — parses the Delphi `.map`. Supplies
  `ISourceLineProvider` (RVA ↔ source line), `IFunctionNameProvider`
  (RVA ↔ public symbol, lookup by name, enclosing-procedure mapping
  via Itanium-mangled `_ZZ…E…` symbols).
- `RsmFileReader.pas` — parses the Delphi `.rsm`. Supplies
  `ILocalSymbolProvider` and `IGlobalSymbolProvider`.
- `DebugInfoSet.pas` / `DebugInfoTypes.pas` — aggregate provider
  registry plus the shared types (`TSourceLocation`, `TLocalSymbol`,
  `TGlobalSymbol`, `TLocalKind`). `DebugInfoTypes.pas` also declares the two
  whole-table interfaces, `ILineRecordProvider` and `IRoutineRangeProvider`,
  which the aggregate registry does not route: their only consumer is the code
  map, which is handed the providers of one module.
- `CodeMap.pas` — `TModuleCodeMap`: the routines and line records of ONE
  module, joined once, in module-relative RVAs. Depends on
  `DebugInfoTypes.pas` and on nothing else of the engine, so it can be built
  from a binary on disk as well as from a module of a live session. See "Code
  map" below. A live session builds one per module, lazily, for the breakpoint
  path (`LiveCodeAnalysis.pas`).
- `ProfileScope.pas` — `TProfileScope`: the `include` / `exclude` lists of a
  profiling or coverage collection, parsed once and applied to code maps.
  Depends on `CodeMap.pas` only. See "Scope" below. Used by the coverage
  collector.
- `SqliteApi.pas` — the binding to the SQLite that ships with Windows
  (`winsqlite3.dll`), loaded dynamically from the system directory, and
  `TSqliteDatabase` / `TSqliteStatement` over it. RTL and Windows API only.
- `ProfileStore.pas`, `ProfileSessions.pas`, `ProfileReference.pas` — the
  results store of a collection (`TProfileStore`), the sessions root and the
  session registry (`TProfileSessionRegistry`), and the coverage reference read
  from built binaries (`TReferenceBinary`, `AddReferenceToStore`). See "Results
  store" below. The store and the registry are used by the coverage collector
  and the report text; the reference by the tests and a DevTool only so far.
- `CoverageCollector.pas`, `ProfilerHost.pas`, `SourceTreeIndex.pas`,
  `CoverageReport.pas` — coverage, stage 1: one collection on one-shot line
  probes (`TCoverageCollector`), the profiler of a debug session
  (`TProfilerHost`, `TDebugSession.Profiler`), the source directories listed
  once (`TSourceTreeIndex`), and the text tables read from a session's
  database. JSON-free; the MCP server's `McpProfilerTools.pas` is their first
  front end. See "Coverage collector" below.
- `PackageInfoReader.pas` — `ReadPackageInfo` / `ParsePackageInfo`: the unit
  list and the requires list of a binary's `PACKAGEINFO` resource, read from
  the file mapped as data. RTL and Windows API only. The DAP front end's
  `TDllModule` reads its package membership through it (see "DLL / BPL
  candidate detection"), and the scope's module-level question takes its unit
  list from it.
- `ModuleSymbolLoader.pas` — the shared, SYNCHRONOUS symbol/module loader
  (`TModuleSymbolLoader`) both frontends delegate to. Owns the runtime-module
  registry (`TModuleSymbols`; the DAP subclasses it as `TDllModule` for the
  PACKAGEINFO membership test via `ModuleClass`) and every per-module load
  primitive: `LoadMainModule` (RSM→TD32-primary→MAP), `RegisterModuleRecord` /
  `RemoveModuleRecord`, `EnsureModule{Rsm,TD32,Map,Dcp}`, `LoadModuleSymbols`,
  `ModuleForPC` / `EnsureModuleForPC`, `ModuleRvaRange`, `AddModuleProvider`.
  It is thread-agnostic and adds no thread/queue: all provider mutation runs on
  the caller's debug-loop/dispatch thread (`FDebugInfo` is not thread-safe).
  Frontend behaviour is injected as hooks — `OnSymbolsLoaded` (breakpoint
  re-post/re-colour), `ShouldRetryModule` (DAP = launch-config retry, session =
  none), `RequiresFor` (DAP = PACKAGEINFO requires, session = none), plus
  diagnostic/console log sinks. The invariants preserved verbatim: provider
  order RSM-before-TD32-before-MAP-before-DCP with the main TD32 front-inserted
  as Primary; RVA shift = `Base − exeImageBase` under `{$Q-}`; DLL MAP added
  RANGE-SCOPED like RSM/TD32/DCP — `EnsureModuleMap` registers it through
  `AddModuleProvider` (`ModuleSymbolLoader.pas:1216`), which adds it to the flat
  name/line lists AND to the ranged RVA lists, so an RVA the module owns that its
  ranged TD32 cannot name (an anonymous-method body, for which TD32 emits no proc
  symbol) falls through to the MAP instead of being blocked by an "owned but none"
  answer. (This line previously stated the opposite, "DLL MAP added UNSCOPED".
  That was a diagnosis from a field round, later RETRACTED — it was the wrong
  explanation for the bogus `Application` RVA `$1C38`, and it survived here after
  the code had moved on. A module MAP's RVAs are shifted into exe-RVA space and
  range-scoped, so a `vcl290` RVA cannot surface as a bare `$1C38`.); the
  per-module `*Tried`
  probe-once negative cache; `SymbolFileIsStale`'s 2 s grace. The DAP keeps its
  background loader (still off by default), progress/spinner, and evaluate
  warm-up caches on top of the shared synchronous primitives.

## Disassembly seam

Full design and verification detail lives in `DISASSEMBLY_PLAN.md`
("The seam", "Verified in increment 2"); this section is the pointer to where
it sits in the module graph and the one engine primitive it added.

- `IDisassembler` (`Disassembler.pas`) is frontend- and library-neutral, same
  discipline as `IDebugTarget`: no third-party type crosses it.
  `TZydisDisassembler` (`ZydisDisassembler.pas`) is the only implementation
  and the only unit outside `ZydisApi.pas` that references Zydis. Both
  frontends consume it now: MCP's `disassemble` tool (increment 4,
  `MCPDebugger\McpServer.pas`, `TMcpServer.HandleDisassemble`) and DAP's
  `disassemble` request (increment 6, `VisualStudioCodeDelphiDebugger\
  DapServer.pas`, `TDapServer.HandleDisassemble`) build the SAME
  `TZydisDisassembler` the same way — `FDebugger.TargetLayout.PointerSize`
  picks the machine mode, `FDebugger.ReadCodeMemoryAt` is the byte reader,
  `FDebugInfo` + `FDebugger.ImageBase` drive symbolication — each frontend
  keeping its own small `ResolveZydisDllPath`/`DefaultZydisDllPath` pair
  rather than sharing a unit across the two separate executables.
- Bytes reach the backend through a caller-supplied `TDisasmByteReader`
  callback, not through `IDebugTarget` directly, so the backend itself knows
  nothing about live sessions, breakpoints, or file formats. A live-session
  caller wires the callback to `IDebugTarget.ReadCodeMemoryAt`; a static-file
  caller (`DevTools\Disasm.exe`'s file+RVA mode) wires it to a plain
  file read.
- **`IDebugTarget.ReadCodeMemoryAt(VA, Buf, Size): NativeUInt`**
  (`DebugTarget.pas`, implemented once in `WinDebuggerBase.pas` and shared
  unchanged by `TWin32Debugger` — breakpoint planting and `FProcess` are
  already architecture-neutral) is the one new engine primitive this
  increment added. It behaves like `ReadProcessMemoryAt` except: any of the
  debugger's OWN planted `INT3` bytes in the returned window are restored to
  `FBreakpoints[].OrigByte`, and a request running past the end of the
  committed `VirtualQueryEx` region truncates instead of failing. Both
  properties matter beyond disassembly — any future caller that wants to
  read CODE rather than data should reach for this over
  `ReadProcessMemoryAt`.
- Symbolication (`Symbol`, `SrcFile`, `SrcLine` on `TDisasmInstruction`, and
  the inline `; Name+offset` comment appended to a resolvable direct
  call/jmp/jcc's `Text`) goes through `TDebugInfoSet.RvaToFunctionName` /
  `RvaToFunctionStart` / `RvaToSourceLine` — the exact calls
  `WinDebuggerBase.pas` makes to name an ordinary stack frame (see "Frame
  symbol attribution" below). A live session hands the disassembler its own
  `TDebugInfoSet` (multi-module aware); a static-file probe builds one from
  the sibling `.rsm`/`.map` in the same provider order
  `TModuleSymbolLoader.LoadMainModule` uses for a main exe.

### DAP `disassemble` and `instructionPointerReference`

Full design/decision detail and every proof lives in `DISASSEMBLY_PLAN.md`
("Decision: backward disassembly is proven-boundary-only", "Verified in
increment 6"); this is the pointer to where it sits and the one thing worth
restating here: **the DAP spec itself, not a project convention, decides how
an unprovable instruction is expressed.**

- `instructionPointerReference` (`'0x' + IntToHex(F.IP, 1)`) is added to
  EVERY `StackFrame` `HandleStackTrace` emits, including raw-scan and
  nameless frames — `TSessionFrame.IP` is always populated. This is what
  enables VS Code's "Open Disassembly View" action from the Call Stack.
- `HandleDisassemble` splits `instructionOffset` into a backward span
  (`TrueNegCount = -instructionOffset`, when negative) and a forward span
  (`PosSkip = instructionOffset`, when positive) — mutually exclusive. The
  backward span is answered by `Disassembler.DisassembleBackward`, called
  with the FULL span length (never pre-clamped to `instructionCount`) so that
  the landing proof covers every slot the response might need, then sliced
  client-side to the requested window — this is what makes a "far" backward
  request (one that never reaches `memoryReference`) return the earliest
  provable/unprovable slots rather than the ones nearest the current PC. The
  forward span is a plain `IDisassembler.Disassemble` call.
- **Every slot the backend could not produce — an unproven backward span
  (no boundary, or a decode that does not land exactly), or a forward read
  that ran off unmapped memory — is filled by
  `BuildInvalidDapInstruction`: `presentationHint: 'invalid'`, no
  `instructionBytes`, `instruction: '??'`, and a synthetic filler `address`
  anchored on the nearest thing actually proven** (the real boundary address
  when the natural chain from it is shorter than asked; `memoryReference`
  itself when nothing at all could be proven). This is not an adapter
  convention invented for this feature: `DisassembleArguments
  .instructionCount` in the DAP spec (`debugAdapterProtocol.json`) states an
  adapter "must return exactly this number of instructions - any unavailable
  instructions should be replaced with an implementation-defined 'invalid
  instruction' value", and `DisassembledInstruction.presentationHint`'s
  `invalid` value is documented for exactly this: "filler" that "cannot be
  reached by the program". A genuine `db XX` (real bytes, unrecognised
  encoding) is NOT marked `invalid` — that distinction is preserved through
  this path exactly as it already is over MCP.
- **Not verified by this codebase: real VS Code behaviour.** Every assertion
  is at the DAP protocol layer through the same synchronous test client
  (`DebuggerTests\DapClient.pas`) every other integration test in this suite
  uses. No test drives an actual VS Code Disassembly View against the
  adapter.

### DAP memory: readMemory/writeMemory, memoryReference — increment 3

`ASSEMBLY_LEVEL_DEBUGGING.md` increment 3 owns the decision record (which
variables carry a `memoryReference` and why); this is the mechanism and the
wire contract. Handlers: `TDapServer.HandleReadMemory`/`HandleWriteMemory`
(`DapServer.pas`), dispatched from `ProcessRequest` on `'readMemory'`/
`'writeMemory'`. Coverage: `TEST_CATALOG.md` section R.

- **`readMemory`** reuses `IDebugTarget.ReadCodeMemoryAt` — the SAME call
  `disassemble` already makes, not a second read path. That primitive
  restores the debugger's own planted `INT3` bytes within the returned
  window and truncates at the end of the committed `VirtualQueryEx` region
  instead of failing. The DAP response mirrors that truncation directly: a
  short (or zero-length) read is a `success: true` response with
  `unreadableBytes = count - bytesActuallyRead` and `data` covering only
  what was read (the `data` key is omitted entirely, not sent empty, when
  nothing was readable). `count` and `memoryReference` are DAP-required
  fields; a request missing `count` is refused (`Args.FindValue('count') =
  nil`), never silently treated as `count = 0` — an absent required field is
  a malformed request, not "read nothing". `data` is base64 via
  `TNetEncoding.Base64String` specifically: the default
  `TNetEncoding.Base64`/`TBase64Encoding.Create` wraps output at 76
  characters with embedded CRLFs, which is wrong for a JSON string field;
  `Base64String` (`TBase64StringEncoding`) is the single-line variant.

- **`writeMemory`** uses a new engine primitive,
  `IDebugTarget.WriteMemoryPartial(VA, Buf, Size): NativeUInt`
  (`WinDebuggerBase.pas`, shared by `TWin32Debugger` unchanged — same
  inheritance as `WriteMemoryAt`/`ReadProcessMemoryAt`). It performs the
  identical `VirtualProtectEx(PAGE_READWRITE)` / `WriteProcessMemory` /
  `VirtualProtectEx(restore)` sequence `WriteMemoryAt` already used, but
  returns the actual byte count `WriteProcessMemory` reports instead of
  collapsing every outcome to a Boolean. It is a SEPARATE function body
  rather than `WriteMemoryAt` rewritten in terms of it, because
  `WriteMemoryAt`'s `if FProcess = 0 then Exit(False)` guard fires
  unconditionally (even for `Size = 0`), and a `Result = Size` wrapper
  around `WriteMemoryPartial` would get that one edge case wrong (`0 = 0`
  reads as success). MCP's `write_memory` keeps using the plain, unchanged
  `WriteMemoryAt` — no reason for it to change shape.

  The DAP `allowPartial` contract (`WriteMemoryArguments`, DAP spec):
  - **absent/false**: the response is `success: false` whenever fewer than
    `Length(data)` bytes actually landed. This adapter ATTEMPTS the write
    first and reports what happened, rather than pre-verifying writability
    across the whole requested range before touching anything (the shape
    the spec suggests for this case). Consequence, stated plainly because it
    is the one place behaviour does not match the spec's suggested
    *implementation strategy* (though it does match its *observable
    contract* — never a false "succeeded"): a refused write can already have
    changed however many bytes were writable before the boundary
    (`WriteProcessMemory` is not transactional). The refusal message states
    that count explicitly (`"... N bytes were already changed in the
    debuggee ..."`) so the caller is not left assuming zero effect.
  - **true**: `success: true`; body carries `bytesWritten` (the true count)
    and `offset` (always `0` — this handler only ever attempts ONE
    contiguous write starting at the requested address; it never skips a
    leading unwritable span, only truncates a trailing one).
  - `data` is a required field; a request missing it is refused
    (`Args.FindValue('data') = nil`), never treated as "write zero bytes".

- **`memoryReference` on variables**: `TSessionVariable` (`DebugSessionTypes.pas`)
  gained an `Address: UInt64` field, `0` meaning "no real address" — the
  exact convention `TLocalValue.Address <> 0` already established throughout
  this codebase. `EmitVar` (`DapServer.pas`) adds `memoryReference` to a
  `variables` row only when `V.Address <> 0`; a missing reference is silence,
  never a fabricated `0x0`. Producers, and the reasoning for each:
  - `TDebugSession.LocalToSession` sets it from `LV.Address` — covers every
    top-level Locals-scope row (plain locals, closure-captured fields,
    anon-method params, all of which already flow through this one
    function).
  - `VariableExpander.pas`, five sites, each setting `.Address` from a value
    the SAME function already dereferences to produce the displayed value —
    `MemberFieldToSession` (`FieldAddr`), `ExpandRttiTyped`
    (`F.FieldAddr`), `ExpandProperties`'s field-backed branch only
    (`FieldAddr` — the getter-backed branch deliberately does not),
    `ExpandDynArray` (`ElemAddr`), `ExpandVariantArray` (`ElemAddr`).
  - `TDapServer.BuildCurrentExceptionRef` grew an `out ObjAddr: UInt64`
    (the live exception object's own address), threaded into both the
    `$exception` row `AppendExceptionLocal` builds and the `evaluate`
    response for the literal expression `"$exception"`.
  - Never set (stays the record's zero default): a register-resident local
    (no provider sets `LV.Address` for one); the `Registers` scope (built
    directly in `HandleVariables`, never through `EmitVar` — a CPU register
    is not a byte-addressable location at all); a synthetic group row
    (`Kind = vkGroup`); a getter-backed property's evaluated SCALAR result
    (`ExpandPropertyGetter`'s `'(value)'` leaf — the value came from a
    synthetic method CALL, not a read of an existing slot); an indexed
    property leaf. A getter that returns a STRUCTURED value is the one
    non-obvious case: `ExpandPropertyGetter` hands a class/record result off
    to `ExpandViaMembers` on the real address the getter returned, so THOSE
    fields still get `memoryReference` — they are genuine memory regardless
    of how the base address was obtained; only the getter's own un-expanded
    result is addressless.
  - Also emitted on `evaluate`/watch results (`HandleEvaluate`), by the same
    rule: the payload address when the value is a reference, the expression's
    own storage otherwise, and nothing at all for an rvalue. Without it VS Code
    offered no "View Binary Data" on a watch row, so the only way to dump a
    string or an array was to find it in the Locals tree.

- **Not verified**: no test drives a real VS Code memory inspector against
  the adapter (same caveat `disassemble`'s own section already records for
  the Disassembly View) or exercises the "debuggee is running" refusal gate
  on either request (racy to construct reliably; the gate itself
  `FSession.State <> dsStopped` is the same shape `HandleDisassemble` already
  uses). `memoryReference` on a nested field/array/Variant-array element has
  no DAP-level end-to-end test — only the top-level Locals case is driven
  through a real adapter session; the five `VariableExpander.pas` sites are
  covered by inspection (each sets `.Address` from a value already used for
  a real read one line away), not by a dedicated fixture.

## Target architecture: one adapter, x64 and WOW64 x86

**One 64-bit adapter binary debugs both bitnesses.** A 64-bit process can debug
a 32-bit one; the reverse is impossible. A second, 32-bit build was rejected on
a concrete constraint rather than on taste: the MCP server is registered once at
editor startup with a fixed command, long before any target exists, so it could
never pick a per-bitness binary — two binaries would force an IPC proxy for no
gain.

The split runs along one line:

- **Behaviour** differences — thread context and registers, stack walking,
  prologue decoding, the call ABI — go behind `IDebugTarget`, as virtual methods
  overridden by `TWin32Debugger`.
- **Layout** differences — pointer size, dynamic-array header, VMT slot offsets
  — go in `TTargetLayout`, a plain data record consulted while decoding a buffer
  that has already been read.

### Both loaders are mapped: which modules a WOW64 session keeps

A WOW64 process has BOTH loaders mapped — the 32-bit ntdll the target executes
(`C:\Windows\SysWOW64\ntdll.dll`, based below 4 GB) and the 64-bit
ntdll / `wow64.dll` / `wow64cpu.dll` / `wow64win.dll` layer that translates its
syscalls. The debug loop is 64-bit, so it receives `LOAD_DLL` for all of them.

`IsForeignBitnessModule` drops the 64-bit half at the door in a 32-bit session
(`HandleLoadDll`), for two reasons:

- Nothing in it is usable: no application code runs there, it never appears in
  the 32-bit stack this debugger walks, and no breakpoint can be placed in it.
- Both ntdlls arrive under the file name `ntdll.dll`, and `FDllBases` /
  `FDllSizes` are keyed by that name, so whichever loaded second silently
  overwrote the first. Dropping the foreign half removes the collision by
  construction instead of by convention.

**The test is one-directional on purpose.** "Base above 4 GB means 64-bit" holds
only because we already know the process is WOW64, where a 32-bit module cannot
be there. The converse does NOT hold: a 64-bit process can legitimately map an
image below 4 GB (a DLL with a low preferred base that did not have to be
relocated), so a symmetric rule would discard a real module in a 64-bit session.
A 64-bit target has no foreign modules to drop in the first place — the loader
refuses a machine mismatch — so the guard is a no-op there.

`RegisterModuleWithDbgHelp` still runs for every module, dropped ones included:
it costs nothing and `StackWalk64`'s requirements are not ours to second-guess.

Guarded by `Modules_Win32Session_ExcludesTheWow64Layer`, which asserts both
halves — the 32-bit session keeps exactly one `ntdll.dll` and it is the SysWOW64
one, and the 64-bit control still sees the modules above 4 GB.

### The architecture seam

`TWin32Debugger` (`DebuggerCore\WinDebuggerX86.pas`) overrides exactly these and
nothing else:

| Method | What the x86 override does |
|---|---|
| `TargetLayout` | returns `TTargetLayout.For32Bit` |
| `StackWalkMachineType` | `IMAGE_FILE_MACHINE_I386` |
| `ReadThreadRegisters` | `Wow64GetThreadContext` |
| `SetThreadPc` | `Wow64SetThreadContext` |
| `SetRegisterByName` | `Wow64Get/SetThreadContext` by name; refuses `R8`..`R15` (ASSEMBLY_LEVEL_DEBUGGING.md increment 6) |
| `SetThreadTrapFlag` | `Wow64SetThreadContext`, EFLAGS bit `$100` |
| `ReadDebugRegisters` / `WriteDebugRegisters` | `Wow64Get/SetThreadContext` with `WOW64_CONTEXT_DEBUG_REGISTERS`; the registers are 32 bits wide, so the widening is the whole difference |
| `FillStackWalkContext` | seeds `StackWalk64` from a WOW64 context |
| `ReadPrologInfo` | x86 byte-pattern decoder (x86 has no `.pdata`) |
| `LocalsOffsetBase` / `ParamsOffsetBase` | 0 — see "x86 frame model" |
| `PrepareSyntheticCall` | EAX/EDX/ECX, no shadow space |
| `ReadSyntheticCallResult` | EAX |
| `CurrentFrameParamHomeAddr` | 0 — there is no x86 analogue |

Everything else is inherited unchanged, which is the point: the debug event
loop, breakpoint planting, stepping, module handling and the synthetic-call
event pump (with its abort-on-raise path and watchdog) are architecture neutral.

`FillStackWalkContext` takes a buffer typed `TContext` because that is the
larger and correctly aligned of the two structures; the smaller WOW64 context is
written at its start, and `StackWalk64` mutates it opaquely as it unwinds, so
the walk never reads the buffer's declared fields again.

### Choosing the class

The factory is `TDebugSession.BuildAndWireDebugger`, the single construction
site. It picks by reading `IMAGE_FILE_HEADER.Machine` from the **on-disk** PE
(`MapFileReader.ReadPEMachine`).

`IsWow64Process2` cannot be used here: it needs a live process handle and cannot
answer until `CREATE_PROCESS_DEBUG_EVENT`, which is long after the object has
been built. `TWinDebugger`'s own WOW64 probe at that event still runs, but it is
now only a redundant confirmation that the live process agrees with what was
constructed (its advisory console text predates Win32 support and is stale —
noted in `PROJECT_STATE.md`).

### `TTargetLayout` is data, not an interface

Deliberately a plain record: a virtual call per pointer would shatter bulk reads
into syscalls, and these values are consulted inside decode loops where a branch
is free but a dispatch is not. **The rule it encodes: read a region once, then
decode the local buffer with these numbers — never ask the target a question per
field.**

`IDebugTarget` exposes `TargetLayout`. `TDelphiRtti` reads through a raw process
handle rather than through the interface, so it is told its layout at
construction instead (at each of the three sites where `TDebugSession` creates
it).

Consumers so far: the dynamic-array header reads, the closure/`$ActRec` and
`Self` stack scans, VMT slot reads, the published-RTTI walk (below), and every
"pointer-shaped" value read (`LocalReadSize` in `DelphiValueReaders`, which
separates genuinely 8-byte types — `Int64`, `Double`, `Currency`, `TDateTime` —
from pointer-sized ones that take the target's pointer size).

#### Walking `TTypeData` / `TPropInfo`

`TDelphiRtti.GetClassProperties` enumerates a class's published properties by
walking the RTTI records in target memory. Every pointer in them is a **target**
pointer, so the record stride and each field offset are expressed in
`FLayout.PointerSize`. Getting this wrong does not fail loudly: a 64-bit walk of
a 32-bit target consumes 18 bytes where the record is 10, desynchronises on the
first entry, and simply matches no property by name — which looks like "this
class has no published properties" and quietly routes every property expression
to the debug-info fallback instead.

The accessor kind (field / virtual / static) is encoded in the **top byte of the
getter pointer**, so its shift follows the pointer width too: `System.TypInfo`
defines `PROPSLOT_MASK` as `$FF000000` at 32-bit and `$FF00000000000000` at
64-bit.

The same rule governs every other RTTI table `TDelphiRtti` walks, and each one
has a fixed part whose size is a function of the pointer width rather than a
constant:

| Record | Fixed part |
|---|---|
| `TPropInfo` | `4*ptr + 10` |
| `TFieldExEntry` | `ptr + 5` |
| `TRecordTypeField` | `2*ptr + 1` (both `TManagedField` members are pointer-width, the offset included) |
| `tkDynArray` `TTypeData` | `elType` at `+4`, `elType2` at `+8+ptr` |

There is deliberately **no `ReadU64`** on `TDelphiRtti`. Everything eight bytes
wide in these records is a pointer or a `NativeInt`, so a fixed-width read is
wrong on a 32-bit target — and wrong quietly, by splicing the neighbouring field
into the high half and desynchronising the remainder of the walk. `ReadVmtSlot`
and `ReadTargetPointer` are the only ways in.

That fallback is why the symptom presented as a *type-name* difference rather
than as missing properties: TD32 still produced correct values, but its
primitive `$0041` collapses `Double`, `TDateTime` and `Real` onto one id, so a
`TDateTime` property came back typed `Double` and lost its date rendering. The
alias survives only in the debuggee's live RTTI (and in the `.rsm` type table);
TD32 cannot express it.

#### A var-out `Result` is typed `^T`, and the caret is the ABI

TD32 renders the `Result` local of a function that returns through the hidden
var-out slot as a POINTER to the real return type — measured on TestTarget:

| function | declared return | TD32 `Result` hint |
|---|---|---|
| `DoCalcUStr` | `UnicodeString` | `^string` |
| `DoCalcVariant` | `Variant` | `^Variant` |
| `DoCalcBigRec` | `TPoint3D` | `^TPoint3D` |

That is faithful — the slot really does hold a pointer the routine writes
through — but it is the calling convention, not the type. `TryGetReturnTypeFromResultLocal`
fed the hint straight to `TypeNameToKind`, which resolves nothing for `^Variant`
or `^TPoint3D`, so the return kind stayed unknown and the slot was read as an
8-byte scalar: `W.DoCalcVariant()` showed `3` (the `varInteger` VType word) and
`W.DoCalcBigRec()` showed `0x3FF8000000000000`, the double `1.5`, which is the
record's FIRST FIELD. Strings escaped it only because the caret is stripped
separately further down the string path — which is precisely why the defect
survived: the one case anybody tried worked.

The caret is now stripped at the source, but ONLY when the pointee's kind is one
that genuinely travels through the var-out slot (managed families plus records).
A function returning a pointer BY VALUE in RAX also has a caret in its `Result`
hint, and stripping that one would read the pointee instead of the pointer.

Pinned by `Test_Eval_VarOutReturn_DirectCall_IsDecoded`, which asserts the
Variant's value, the record's type AND expandability, and keeps the string case
as a control.

STILL OPEN: `W.DoCalcDynArr()` returns `[85899345930, 30, []]` (`0x14_0000000A`
= elements 20 and 10 read as one 8-byte element). The cause is now measured, and
it is NOT the same one:

```
DoCalcDynArr.Result  $B4B9  LF_POINTER -> $B4BA LF_POINTER -> $B4BC leaf=$32 -> Integer
RunEvalTests.Scores  $B4BA             LF_POINTER -> $B4BC leaf=$32 -> Integer
```

A dynamic array is `LF_POINTER -> leaf $32` in TD32, and the var-out `Result`
carries exactly ONE extra `LF_POINTER` — it is literally the next link of the
same chain as the working local. So stripping one caret would be right here too;
the caret-strip above declines to do it because it decides by NAME, and
`TypeNameToKind('^Integer')` cannot tell a dyn array from a pointer.

Fixing it properly means deciding by the TYPE ID rather than the name.
`TTD32FileReader.TypeKindById` already answers exactly this question, but it is
private and not surfaced through `TDebugInfoSet`; exposing it is a new provider
interface, i.e. a cross-cutting change rather than a patch. The alternative — 
strip a caret whenever the pointee itself starts with `^` — is a heuristic that
would misfire on a function returning a pointer-to-pointer by value. Deliberately
left for a reviewed decision.

#### `WideString` is a BSTR, not a Delphi long string

The two look identical — a pointer to UTF-16 data with a 4-byte prefix below it
— and the prefix means different things:

| Type | Prefix at `Ptr-4` | Read as |
|---|---|---|
| `UnicodeString` | `TStrRec.length`, in **elements** | `len` chars |
| `WideString` | `SysAllocStringLen` byte count, in **BYTES** | `len div 2` chars |

One reader served both, so every `WideString` came back at exactly twice its
length: `'w_hello'` (7 chars) rendered as `'w_hello'` + the NUL terminator +
three words of `BAADF00D` heap fill, on both bitnesses. `AnsiString`,
`UTF8String` and `RawByteString` were unaffected, which is what isolated it to
the BSTR rule rather than to the UTF-16 decode.

`ReadDelphiWideString` and `ReadDelphiUnicodeString` now share
`ReadUtf16Prefixed(Ptr, LengthIsBytes)` and `FormatStringByPointer` dispatches
`TK_WSTRING` to the former. Pinned by
`Test_Eval_WideStringProperty_HasNoTrailingGarbage`, which asserts the EXACT
rendering — a `Contains('w_hello')` check passed happily while the garbage was
still there.

#### String length limit

Every string reader in `TDelphiValueReader` honours ONE limit,
`MaxStringLength`, in the string's own Length units (UTF-16 units for
`UnicodeString`/`WideString`/`PWideChar`, bytes for the AnsiString family and
`PAnsiChar`). It is 4096 (`DEFAULT_MAX_STRING_LENGTH`) for every display path.
The owner is `TDebugSession.MaxStringLength`, re-applied by `Readers` on every
call so it survives the reader being freed and recreated at teardown; the MCP
frontend raises it for one `get_variable` / `evaluate_expression` request
(`maxStringLength`) and restores it in a `finally`. A function or method result
goes through the same readers (`FormatExprValue` → `FormatLocalValue` →
`FormatStringByPointer`), so it is covered too. The evaluator's own operand
readers (`ConcatStrings`, `TryReadTextOperand`, cap 65 536) are not display
paths and keep refusing rather than truncating.

- **Length-prefixed** (`ReadUtf16Prefixed`, `ReadDelphiAnsiBytes`): the header
  length is used as-is up to 4096. Beyond it, only when the limit was raised,
  `WhyStrRecLengthIsNotTrusted` / `WhyBstrLengthIsNotTrusted` check the header
  (`TStrRec` at `Ptr-12`: codePage, elemSize, refCnt, length — the same offsets
  on both bitnesses; a BSTR has only its byte length, checked for evenness and a
  null terminator) and `IDebugTarget.IsRangeReadable` the payload. A failed check
  reads the default amount and says why in the marker.
- **Null-terminated** (`ReadNullTerminated`): accumulates every chunk (the old
  loop overwrote the result with the last 256-element chunk), reads up to one
  element past the limit so a string of exactly the limit is not "truncated", and
  ends each read on a page boundary, retrying a failed multi-page read up to the
  end of the current page — a terminator in the last bytes of a region is found
  without touching the next page.
- **Chunked reads** (`DebugTarget.ReadMemoryPrefix`, 64 KB, page-by-page retry
  of a failed chunk) return the readable prefix; a reader reports it with
  `…(K of N chars readable; read failed at 0x…)`. Only a read that yields
  nothing fails.
- A cut that is not the string's real end is moved back to a whole character:
  `WholeUtf16Prefix` (unpaired high surrogate), `WholeCharacterPrefix` (UTF-8
  sequence; DBCS pair walked from the start, since a trail byte can look like a
  lead byte; `RawByteString` untouched), using the code page in the string's
  header.
- Markers start with `TRUNCATION_MARK` (`#$2026`). It is a code point, not a
  literal: `DelphiValueReaders.pas` has no BOM, dcc reads it as ANSI, and the
  literal `'…'` compiled into `'â€¦'` for as long as it existed.

#### Float types wider than the value slot

Every value is decoded from an 8-byte `RawValue`. Three float types do not fit
it, and each fails silently rather than loudly if read at the wrong width:

| Type | Win32 | Win64 |
|---|---|---|
| `Extended` | **10** (x87) | 8 (a true alias of `Double`) |
| `Extended80` | 10 | **10** |
| `Real48` | 6 | 6 |

Sizes measured with `DevTools\Win32FloatAbiProbe`, which dual-compiles so both
columns come from the compiler rather than from documentation.

`ReadValueSlotRaw` (`DelphiValueReaders`) is the single entry point for reading a
value slot. It consults `WideFloatByteSize` first and narrows those three to
`Double` bits — the encoding every formatter downstream expects — before falling
back to `LocalReadSize` for everything else. Precision beyond a `Double` is lost,
which is the price of the slot and vastly better than the alternative: reading 8
of an `Extended`'s 10 bytes keeps the **mantissa** and discards the **exponent**,
reporting 2.75 as `-1.7E-77`.

`Real48` is the pre-8087 Borland software float — 8-bit exponent biased by 129 in
the **lowest** byte, 39-bit fraction, one sign bit. Nothing about it resembles an
IEEE double, so it gets its own decoder, transcribed from the RTL's `_Real2Ext`
rather than reconstructed.

**Writing has the same problem and needs the same table.** `setVariable` encodes
the new value into the target's own representation, and the generic
`EncodeValueForType` emits 8 bytes of IEEE double for anything it classifies as a
float. Into a 10-byte Win32 `Extended` that leaves the top two bytes — the sign
and exponent — holding the variable's *previous* contents. Measured, by disabling
the fix and re-running the round-trip test: setting a Win32 `Extended` to `9.5`
read back as `3.002136`. `TryEncodeWideFloat` is therefore tried **before**
`EncodeValueForType`, exactly as the enum encoders already are, and builds the
80-bit or Real48 pattern by hand — the adapter is a 64-bit binary where
`Extended` *is* `Double`, so the FPU cannot widen it for us.

`TDynArrayRec` is the clearest case, since unlike the string header Delphi did
not make it bitness-neutral:

```
Win64   _Padding(4) RefCnt(4) Length: NativeInt(8)   -> length at data-8, 8 wide
Win32               RefCnt(4) Length: NativeInt(4)   -> length at data-4, 4 wide
```

Reading one with the other's shape does not fail; it splices the refcount into
the length and returns a plausible wrong number.

### `TRegisterSnapshot` is a superset, and roles beat physical names

`TRegisterSnapshot` is a 64-bit **superset of both register files**. A 32-bit
target fills the same fields from EIP/ESP/EBP and leaves R8..R15 zero. That is
why the role accessors `Pc` / `StackPtr` / `FramePtr` exist: a consumer asking
for a role gets a correct answer on both bitnesses, while one reading a physical
64-bit name gets a meaningless one on x86. Physical register names are
legitimate in exactly two places — the x64 implementation itself, and the
register views (DAP's `Registers` scope and MCP's `get_registers`), which do
not pass the superset through: `TDebugSession.GetRegisters` renames and
narrows the rows to the target's own register file, so an x86 target is
described as an x86 machine rather than as a 64-bit record with holes in it.

### WOW64 debug events

Measured against a live WOW64 target (`DevTools\Wow64StackProbe.dpr`), not taken
from documentation:

- An INT3 in 32-bit code arrives as `STATUS_WX86_BREAKPOINT` (`$4000001F`), not
  `EXCEPTION_BREAKPOINT`. A loop testing only the native code never sees a user
  breakpoint and re-dispatches the target's own trap forever.
- A single step raises `STATUS_WX86_SINGLE_STEP` (`$4000001E`), **not**
  `EXCEPTION_SINGLE_STEP`. This is the half that was at risk of being assumed:
  it does not follow from the breakpoint half. The probe set EFLAGS.TF through
  `Wow64SetThreadContext` and observed the code on the next event.
- The **first** stop of a WOW64 target is a native `$80000003` at a 64-bit
  `ntdll` address, with the 32-bit side still at `EBP = 0`; it yields one frame
  and is not unwindable. Every later 32-bit stop is `$4000001F`.

Both codes are accepted at all four sites (the two `HandleException` case labels
and the two comparisons in the synthetic-call pump). The constants are untyped,
because a typed constant is not a compile-time constant in Delphi and cannot
appear as a case label. Win64 is unaffected: a native x64 target cannot raise
them.

### x86 stack walking

What Phase 0 measured, and what it does not cover: `StackWalk64` with
`IMAGE_FILE_MACHINE_I386` plus a WOW64 context unwinds the frames of a 32-bit
Delphi target that HAVE a frame. dbghelp contributes **nothing** to that walk:
invade-only, every module registered explicitly, and both callbacks nil all
give byte-identical output with a nil `FuncTableEntry` throughout. The result
rests on `StackWalk64`'s built-in frame-pointer chain plus its first-frame
`[ESP]` heuristic -- and a frame-pointer chain loses the caller of every
routine without a frame. The call stack of a 32-bit target is therefore walked
by the engine itself, from the code of each frame; `StackWalk64` is only its
last resort ("Stack walking", "The walk is a seam; x86 unwinds each frame from
its code").

The i386 walk does not survive a still-planted INT3 (the walker takes a stack
address as a return address and loses the real caller), but that is not a state
the adapter is ever in: at a breakpoint hit it already restores the original
byte and rewinds the program counter before anything walks. The corrupted walk
is reproducible only with the probe's `-nopatch` mode.

### x86 frame model

The opposite of x64 in the one way that matters: **`mov ebp,esp` PRECEDES the
allocation**. Consequences:

- In a routine that has a frame and has set it up, the return address is at
  `[EBP+4]` and the caller's frame at `[EBP]`, so **no frame size is needed to
  walk** it. dcc32 gives a routine a frame only when it has something to
  address through EBP (locals, stack parameters, an exception frame),
  optimization off included: in a routine without one EBP is still an
  ancestor's, and `[EBP+4]` is where that ancestor returns to. That case is
  the walk's business ("Stack walking"), not a matter of offsets.
- A debug-info offset is already relative to the frame pointer — locals at
  negative offsets, parameters at positive ones — so `LocalsOffsetBase` and
  `ParamsOffsetBase` are 0. The x64 bases exist only because its frame pointer
  is established *after* the allocation, so an offset needs re-anchoring.

The prologue decoder (ported verbatim from the candidate `PrologProbe` validated
across 17 deliberately shaped routines, not adapted from the x64 matcher):

- Delphi allocates with `add esp,-N` (`83 C4` / `81 C4`, **negative
  immediate**), not `sub esp,N`. A decoder looking only for `sub` reports frame
  size zero on nearly every routine.
- The matcher must require `$55` (`push ebp`) followed **immediately** by
  `8B EC` (`mov ebp,esp`; `89 E5` is the alternate encoding). That adjacency is
  what rejects an optimised frame in which EBP was pushed as an ordinary
  callee-saved register.
- Pushes and allocations appear in either order and may repeat, so the decode
  accumulates rather than expecting a fixed sequence. `push ecx` reserving a
  slot and `push ebx` saving a register are the same instruction.
- A frame larger than a page uses a 16-byte stack-probe loop carrying its page
  count as an immediate (plus 4 bytes for the EAX it saves).

### x86 calling convention (synthetic calls)

Delphi's 32-bit `register` convention: the first three arguments travel in
**EAX, EDX, ECX** in declaration order; the rest go on the stack. No shadow
space, no 16-byte alignment requirement. The result comes back in EAX.

The stack **order** was measured, not read: documentation disagrees with itself
here. `PrologProbe` compiled an eight-parameter routine with `dcc32` and found
A/B/C spilled to EBP−4/−8/−12 (the register three) and the rest at D=+24,
E=+20, F=+16, G=+12, H=+8. H sitting closest to the return address means H was
pushed **last**, so stack arguments are pushed **left to right** — the opposite
of cdecl. Laying the frame out by hand, argument *i* of *n* lands at
`[ESP + 4 + 4*(n-1-i)]`.

### Argument placement, and why the seam carries a kind

Measured with `DevTools\Win32FloatArgProbe`, which reports each parameter's
offset from EBP under `-$O-` (negative = spilled from a register, positive =
passed on the stack):

```
IntDoubleInt(A: Integer; B: Double; C: Integer)
    A    EBP-8    REGISTER
    B    EBP+8    stack
    C    EBP-12   REGISTER
```

- **A parameter takes one of EAX/EDX/ECX only if it fits 32 bits AND is not a
  float.** Everything else goes on the stack and consumes *no* slot, so ordinals
  declared after it keep taking registers: `C` above, declared third, still gets
  the *second* register. `Int64` and `Currency` behave exactly like floats here.
- **Stack widths are not uniform:** `Single` 4, `Double` 8, `Int64` and
  `Currency` 8, `Extended` **12** (10 bytes padded to a 4-byte boundary).

Hence `IDebugTarget.RunMethodCall` carries `ArgKinds: array of
TSyntheticArgKind` rather than a plain "is it a float" Boolean. On x64 the kind
only chooses the register file — every argument occupies one 8-byte slot by
position — so that side is unchanged. On x86 it decides both whether the
argument competes for a register and how many stack bytes it occupies, and the
placement runs as two passes: register slots to the ordinals in declaration
order, then the stack in declaration order with the first argument at the
*highest* address.

`Extended` travels through the seam as **Double bits**, because that is all an
8-byte `ArgValues` slot can carry; the x86 placement widens it to 80 bits.

**Known limitation:** the kind is derived from the *calling expression's* type,
not the callee's *declared parameter* type, which the debug info does not
surface. Passing `0.25` (typed `Double` by the evaluator) to a `Single`
parameter is therefore still wrong — and was equally wrong on x64 before any of
this. Integer literals are typed `Int64` for storage, so `TExprValue.IsIntLiteral`
marks them and a literal that fits 32 bits is passed as an ordinal; without that,
`Foo(3)` put a 4-byte ordinal parameter on the stack as 8 bytes and the callee
read a register that was never set.

### x86 return values: EDX:EAX and the x87 stack

A 64-bit integer result comes back in **EDX:EAX**, which
`ReadSyntheticCallResult` combines into `IntResult`. Putting the EDX half into
the high 32 bits of a 32-bit result is harmless — it is exactly what x64 does
with the upper bytes of RAX, and every consumer masks by the declared type.

Float results come back on the **x87 stack**, which no thread context exposes:
the WOW64 context reports FP state as of the last WOW64 transition, not the
live stack, so ST(0) reads back as a reset image no matter which context flags
are requested. The engine therefore returns the synthetic call into a small
**capture stub** planted in the debuggee:

```
DD 35 <abs32>   fnsave  [scratch]     ; 108-byte image; cannot fault
DD 25 <abs32>   frstor  [scratch]     ; put the debuggee's FPU state straight back
E9  <rel32>     jmp     RemoteCallTrap
```

`fnsave` was chosen over `fstp` precisely because it **cannot fault on an empty
stack**. An `fstp` stub would raise invalid-operation on an integer-returning
call, so it could only be planted when a float result is expected — and the seam
never learns what the callee returns, only which *arguments* are floats. The
unconditional stub removes that requirement entirely: the saved FNSAVE tag word
says whether ST(0) was occupied, and when it was not, the float slot stays zero
and the result is read as an integer one.

**The trap in reading that image:** the tag word is indexed by **physical**
register number (via TOP), but the saved register **area** is in **stack order**
with ST(0) always in the first slot. Scaling the register offset by TOP reads
ST(7) and yields a plausible wrong number.

#### Return encodings differ per type, and the formatters expect the x64 ones

Measured with `DevTools\Win32FloatAbiProbe` (32-bit; build it with
`DevTools\build_one32.bat`, since `build_all.bat` is a dcc64 sweep): on Win32
**every** float-family type returns in ST(0) — `Currency` included, where Win64
instead returns a scaled `Int64` in RAX. `Currency` arrives already **scaled**
(19.95 comes back as 199500.0).

The value formatters in `ExprEval.AsDouble` read three different raw encodings —
a `Single` as its 4-byte pattern, a `Currency` as the scaled `Int64` it divides
by 10000, everything else as `Double` bits. Since the x86 engine converts the
80-bit register to `Double` bits on the way out, two of those have to be undone.
`TExprEvaluator.NormaliseFloatReturn` does it in one place, called from **both**
return sites (`ApplyMethodCall` and `InvokeGetter`) because a property
expression resolves through the first of those on x86 and the second on x64.
Skipping it does not produce an error — a `Single` reads as 0 (the low half of a
`Double` that narrows exactly is all zeroes) and a `Currency` as a trillions
figure.

### No x86 parameter home slot

`CurrentFrameParamHomeAddr` returns 0 (its documented "unavailable") on x86, and
that is not a gap to be filled with a positional formula. The first three
parameters have no stack home at all, they are spilled to **negative** EBP
offsets, and stack parameters run in **reverse** declaration order — `Self` is
provably not at `EBP+8`. The answer has to come from debug-info symbol offsets.

### Declared scope limitation

Win32 locals and parameters are supported for **`-$O-` builds only**. `-$O+`
omits the frame pointer routinely, and without it the EBP-relative offsets in
debug info have nothing to anchor to.

### MAP segment tables and the target's pointer width

Delphi prints the MAP segment-table `Start` column at the **target's** pointer
width: 8 hex digits for PE32, 16 for PE32+.

```
0001:00401000          .text   CODE     (PE32)
0001:0000000000401000  .text   CODE     (PE32+)
```

Body addresses in a MAP are segment-relative and must be rebased **per
segment** (`LinearStart − ImageBase` for that segment), never by a flat
constant. A derived base is trustworthy because it can be checked: it must equal
the `VirtualAddress` of the PE section with the same name — with `.tls` the
known exception on both platforms (its MAP `Start` is not that section's
`VirtualAddress`; on a 32-bit build it is 0, i.e. below the preferred base, so
the segment stays unregistered). `DevTools\MapSegBaseProbe.dpr` performs exactly
that identity check.

Assuming one width is not a loud failure. `ParseSegmentTableEager` sliced a
fixed 16 characters, so on a PE32 MAP the slice ran past the address into the
next column, failed the hex test, and **every** segment line was skipped —
leaving `FSegmentBaseRvas` empty. All three consumers read that dictionary with
`TryGetValue` defaulting to 0, so nothing raised: every emitted RVA silently
degraded into a bare segment offset, which landed inside a neighbouring function
and made the MAP report a different source file than TD32 for the same address.
The parse now scans the hex run and accepts 8 or 16 digits terminated by
whitespace or end of line. `MAP_SIDECAR_MAGIC` was bumped `MIX2` → `MIX3` at the
same time: sidecars written by an earlier build baked `MinRva` values computed
from an empty segment table and must not be reused.

The segment table is the ONLY place in a MAP where `SSSS:XXXXXXXX` is a linear
address. The detailed map of segments, the publics and the line numbers that
follow it use the same notation for segment-RELATIVE offsets, with 8 hex digits
on both bitnesses. `ParseSegmentTableEager` used to scan a 512 KB prefix and
separate the two with `linear >= preferred base`, which holds only while every
offset stays below the preferred base. Once `.text` passes 4 MB, a detailed-map
row (`0001:063EF864 000587E8 C=CODE ... M=Unit`) clears that test and the last
one read overwrites segment 1's base. Every `.text` RVA is then wrong while the
line lookup still succeeds, so every breakpoint reports verified and the plant
fails at an unmapped address (GitHub issue #12). The parse now stops at the
first blank line after a table row: the table is one contiguous block on both
bitnesses. `MAP_SIDECAR_MAGIC` went `MIX4` → `MIX6`, because the sidecar bakes
`MinRva = segment base + offset` and a big image's sidecar had the corrupted
base in it.

One source file owns several `Line numbers for` sections: its unit's `.text`
and `.itext` (initialization/finalization, a program's main block) are separate
sections, and every unit that instantiates a generic gets a section of its own
for the generic's source file (`UnitX(System.Generics.Collections.pas)`). The
unit index (`FUnitSections`) keeps a list of sections per upper-cased file name,
and loading a file parses all of them in MAP order. With first-wins, a line in
a later section had no address and an address in one had no line. The sidecar
stores one record per section, so a file name may repeat in it; that change
shares the `MIX6` bump (`MIX5` was an unreleased intermediate layout).

Sections of different files **interleave in address**. A unit's generic
instantiations, its `.inc` files and C files `#include`d into one another sit
between the unit's own lines. The address → line lookup (`RvaToSourceLine`)
therefore cannot load just "the section that starts closest before the
address". Each section carries `MinRva` and `MaxRva` (its first and last
record). A section lists its records in ascending address order: 0 exceptions
in 167k sections of the two Hydra2 MAPs, counted by `DevTools\MapLineRvaProbe`.
`FSectionsByRva` is sorted by `MinRva` and carries a prefix maximum of `MaxRva`.
`UnitKeysNearRva` walks back from the last section starting at or before the
address, loading every file whose section can hold a record within
`MAX_LINE_SPAN` (512 bytes) of it. It stops once the prefix maximum falls below
that window. Only then is the nearest preceding record looked up. The old
"answer from what is loaded, load only on a miss" returned a neighbouring file's
line whenever one happened to be loaded, so the answer depended on what had been
looked up before.

Two sections can also hold a record at the **same** address. On a real MAP this
happens at a unit boundary: a unit's section ends with a record at the unit's
end address, which is the next unit's first record. The later section in the
MAP wins (`StoreLineRecord`). Sections are listed in link order, so that is the
unit whose code starts there. Each loaded record keeps its section's
`DataOffset` for exactly this comparison.

`FSortedRvas` (the sorted keys of `FRvaToLoc`) is maintained by merging each
batch of newly loaded RVAs into it (`MergePendingRvas`), not by re-sorting
everything loaded after every file. On a 139 MB MAP the re-sort had made single
lookups take ~2 s once enough files were loaded.

**Not every line record is where it claims to be.** The "Detailed map of
segments" says which unit's code each address belongs to (`ReadUnitCodeRanges`
turns its CODE / ICODE rows into RVA ranges). Checked against it, a MAP holds
"ghost" records that lie in ANOTHER unit's code. There are two kinds:

- a Win32 unit's final `end.` sits 4–7 bytes past the unit, inside the next
  unit's first routine (1410 of 6594 units on the Win32 Hydra2 MAP; none on the
  Win64 TestTarget MAP);
- a unit that instantiates a generic whose code it does not keep gets a
  one-record `.itext` section of the generic's file at an unrelated address
  (531 on the same MAP: `Oracle.pas` `Pkg<T>`, `System.Generics.*`; the
  linker mechanism is open in `KNOWN_UNKNOWNS.md`).

In all, `DevTools\MapLineRvaProbe` counts 2062 ghost records on the Win32
Hydra2 MAP and 740 on the Win64 one.

Taken at face value they put another unit's line on an address. The live
symptom: a step-into on Win32 stopped 4 bytes into a routine and showed the
previous unit's `end.`. `ParseUnitSectionAt` therefore drops a record that
falls outside its own section's unit, and binding a breakpoint to such a line
fails, since it has no code. A unit the detailed map does not list, or a MAP
without one, is not checked. That is why each section in the index (and the
sidecar, `MIX7`) carries its `UnitName`.

The nearest-preceding-record search is also bounded to the unit containing the
address (`NearestRecordIsInSameUnit`). A Win32 unit initialization typically
opens with a ~12-byte prologue before its first record, and the nearest record
before those bytes is the previous unit's last line. "No line" is the answer
there.

**Binding waits for the index; address lookups do not.** `EnsureUnitByKey`
used to record a file as loaded even when the background index was not yet
published, so a miss stuck, and it read `FUnitSections` while the worker was
still filling it. A breakpoint set right after launch (VS Code sends
`setBreakpoints` at once) stayed unverified for the whole session, and nothing
re-asks when the MAP finishes indexing. It became systematic once the sidecar
held one record per section: on a 5.8 MB `.text` fixture the sidecar took ~100 ms
to read against a 50 ms wait. Now nothing is recorded before `FIndexReady`,
and `SourceLineToRva` waits for the index (`WaitForIndexUpTo`, 15 s bound; a
359 MB MAP is ready in under 3 s). It stops waiting at once when no worker
exists or the worker ended without publishing. Address → line keeps the 50 ms
wait: a stack walk made while indexing is pending is redone, not cached. The
sidecar is read through a `TBufferedFileStream`.

`ReadPEPreferredBase` must read the right field for the right magic: PE32+ keeps
`ImageBase` at optional header `+$18` as 8 bytes, PE32 at `+$1C` as 4 bytes
(PE32+ widened the field and dropped the preceding `BaseOfData`). Falling back
to a hardcoded `$400000` for PE32 is not harmless — a module with a non-default
preferred base then gets every segment base wrong, and a runtime BPL is exactly
where that arises.

## Threading model

Two threads run inside the adapter:

1. **Main / debug thread** — owns the `TWinDebugger` instance, calls
   `WaitForDebugEvent`, mutates breakpoint state, invokes
   `ContinueDebugEvent`. Also drains the request queue and writes DAP
   responses on stdout.
2. **Stdin reader thread** — created in `TDapServer.Run` as an anonymous
   `TThread`. Reads framed DAP messages from stdin and pushes them as
   `TJSONObject` instances into a `TThreadedQueue`.

The reader pushes; the main thread pops. The queue itself synchronises;
no other shared mutable state crosses threads.

`PostCommand` enqueues `TCommand` records onto a separate queue
(`FCommandQueue`, guarded by `FQueueLock`) consumed by the debug thread
in `ProcessCommandQueue`. This is how DAP-side intent (continue, step,
setBreakpoints) reaches the debug loop without blocking the reader.

The Windows debug API requires that all `WaitForDebugEvent` /
`ContinueDebugEvent` calls happen on the thread that called
`CreateProcess`. Both happen on the main thread; the reader thread
never touches them.

### Symbol index build (`TRsmFile.LoadFromFile`)

A third, transient thread exists per symbol file: `LoadFromFile` memory-maps
the container, parses the user-type table synchronously, then forks an
anonymous thread that builds the index (`BuildIndexAndPublish`) and persists it
to the `<file>.idx` sidecar.

That thread is **kept and joined**, not detached. `TRsmFile` and `TMapFile` both
used to start it with `TThread.CreateAnonymousThread(...).Start` and drop the
reference, so the worker outlived nothing in particular — including the object
whose dictionaries, critical section and mapped view it was writing. The
destructor freed all three while the worker was inside them.

That surfaced as an intermittent `Invalid pointer operation` during teardown, in
`FreeingASession_TerminatesWhatItLaunchedOnBothBitnesses`: it errored once in a
full suite run and then passed 6/6 in isolation, because in isolation the parse
finishes before the session is freed. Freeing a critical section another thread
is inside is not a race that shows up reliably — it shows up when the machine is
busy, which is exactly when a user is debugging.

Both readers now keep the reference (`FIndexThread`, `FreeOnTerminate := False`)
and join it first thing in the destructor, with an interlocked cancel flag the
MAP worker checks per line so the join returns promptly instead of waiting out a
multi-megabyte scan. `TSymbolPrefetcher` already did exactly this; the two file
readers did not. A re-load also joins before starting a second worker.

The tail of that thread has a fixed order: **serialise → publish readiness →
write the file**.

- Serialisation happens under `FLock`, before `FIndexReady`, and must stay
  there: once the index is ready, lazy lookups mutate the very containers the
  serialiser enumerates (`FProcLocals` above all), so serialising afterwards
  would make the sidecar depend on which lookups happened to land first — and
  a `TDictionary` rehash under a `for-in` is an access violation, not a wrong
  answer.
- `FIndexReady` is set *before* the file write, so symbol availability is not
  coupled to I/O latency on a shared or network output directory.
- `FIndexReady` is set in a `finally` that also covers the phase waves. A
  reader that never publishes readiness makes every subsequent `WaitForIndex`
  burn its full 60 s budget — that is how a failed sidecar write used to hang
  the debugger for a minute per lookup.

That build runs in **two waves**, and the split is load-bearing:

- **Wave 1 (producers)** — `ParsePerUnitImports`, `ParseTypeDeclarationSection`,
  `ParseTypeInfoSection`, `IndexClassMemberRecords`. Each walks the whole byte
  buffer and fills containers no other wave-1 phase reads, so they fan out
  across cores and cost ~max(phase) rather than the sum.
- **Wave 2 (consumers)** — `ScanForProcOffsets` (via `TryParseGlobalAt`) and
  `CollectMainBlockLocals`. Both resolve type hints through
  `OwningUnitContext` + `ResolveTypeIdInUnit`, which read `FUnitAnchors`,
  `FUnitImports`, `FTypeIdToName`, `FClassHashCandidates` and `FUserTypes` —
  all wave-1 output.

Running all six in one flat fan-out (the shape before 2026-07-20) made the
build both lossy and non-deterministic: hints were resolved against
half-filled dictionaries, so three consecutive cold builds of the same
`.rsm` produced three different sidecars, each missing a different subset of
the resolved type hints — and the degraded index was then cached in the
`.idx` and reused by every later session. It also read `FTypeIdToName` /
`FClassHashCandidates` without `FLock` while a sibling task wrote them under
it, which is an access-violation risk on a `TDictionary` rehash, not merely a
wrong answer. Any new phase must be classified as producer or consumer and
placed in the right wave.

The sidecar is serialised into a `TMemoryStream` (`SerializeIndexToStream`) and
that buffer is written to disk in one go. The encoder emits one field at a
time; against a raw `TFileStream` that is one `WriteFile` syscall per field
(~246,000 of them for a 45 MB `.dcp`) and it dominated the whole cold build.
Never swap that sink back for an unbuffered stream. `TMapFile`'s unit-index
sidecar uses a `TBufferedFileStream` for the same reason.

Publication (`PublishSidecar`) writes a per-process/per-thread `.tmp` next to
the target and renames it into place with `MoveFileEx(...,
MOVEFILE_REPLACE_EXISTING)`, so no reader can observe a half-written index.
Losing the rename race is fine — whatever is already there was published by
another writer and is complete. A writer must **never** delete or truncate a
sidecar it did not write, and no failure in this path may escape into the index
thread (`DevTools\PrebuildIdx` running alongside a live session is the everyday
way to hit it).

Sidecar strings are UTF-8 with a 16-bit length prefix and a `$FFFF` escape that
introduces a 32-bit length. The escape exists because the length used to be a
silently truncating `UInt16` assignment: a payload over 64 KB desynchronised
the rest of the stream undetectably. Files under 64 KB per string encode
exactly as before, so `RSM_SIDECAR_MAGIC` is unchanged.

**F14 invariant.** The freeze recorded as F14 was caused by unbounded
*waiting*, not by the work: the build was already off-thread and the dispatch
thread was asleep in `WaitForIndex`. The invariant to preserve is *the
dispatch thread never blocks unboundedly on symbol state* (enforced by
`InteractiveDeadlineTicks` / `TInteractiveWaitGuard`). Starting symbol work
earlier, fire-and-forget, does not violate it.

`TRsmFile.InteractiveDeadlineTicks` and `TInteractiveWaitGuard`'s nesting
depth are **thread-local**. They were process-wide class vars, which meant any
non-dispatch thread inherited the stop budget (abandoning its own index build
half-way) and cleared it when its own scope ended (disarming F14 protection in
the middle of a stop). Covered by
`RsmReaderTests.InteractiveDeadline_IsPerThread`.

## Symbol prefetcher (ON by default)

**Status:** enabled. `SYMBOL_PREFETCH=0`, or `SetSymbolPrefetchEnabled(False)`,
turns it off, and that is the first thing to try if symbol behaviour ever looks
timing-dependent again.

It shipped disabled for a period: with it on, the full suite intermittently lost
one to three requests per run to a 30 s response timeout, always in the BPL
fixture, always on the first request after a stop, never in isolation. That no
longer reproduces -- three consecutive full parallel runs (1332 tests, 8 workers,
~2500 adapter launches) came back clean, with 409 modules parsed on the worker,
42 dispatch-thread loads correctly declined while the worker held a claim, 380
drains, and a single operation anywhere above 500 ms. The likeliest cause of the
change is the TD32 reader work that landed in between (names and type names no
longer materialised at parse time, line tables no longer held in dictionaries),
which cut what a prefetched module allocates while the dispatch thread reads a
sibling reader.

The diagnostics that establish this are permanent. Every prefetch parse, drain
and declined load is logged; the DAP loop reports any request or pump turn over
`SLOW_OP_MS` (500 ms); and `DAP_LOG=1` gives each adapter a log of its own
(`DAP_LOG_PATH`), without which the eight adapters a parallel run keeps alive
interleave into one useless file.

`TSymbolPrefetcher`, inside `DebuggerCore\ModuleSymbolLoader.pas`, so BOTH
frontends get it (the earlier, shelved, environment-variable-gated loader lived
in `DapServer.pas` and MCP had nothing).

Why it exists: with no breakpoint set — the normal state right after attach —
`HandleDllLoaded`'s eager gate never fires and nothing is parsed for any
module. The first stop then paid a full synchronous parse per module on the
stack, measured at 98–652 ms per real BPL, and until it finished those frames
had no names.

Shape:

```
LOAD_DLL  --(dispatch thread)--> EnqueuePrefetch: CLAIM the module, push a
                                 VALUE SNAPSHOT of it onto the queue
worker    --(one thread)-------> build brand-new readers from the snapshot
Pump      --(dispatch thread)--> DrainPrefetch -> PublishPrefetch: register
                                 the finished readers, clear the claim
```

Rules, each of which is load-bearing:

- **One writer.** The worker never touches a `TModuleSymbols`, the registry,
  the `TDebugInfoSet` or any already-registered reader. It gets a
  `TPrefetchRequest` value copy and returns objects nothing else has seen.
  `TDebugInfoSet` therefore still needs no lock.
- **Claim before parse.** `PrefetchInFlight` is set at enqueue and cleared at
  publication, both on the dispatch thread, so it needs no lock. While it is
  set no `EnsureModule*` may parse that module. The shelved loader omitted this
  and both threads parsed the same file concurrently.
- **Never mark a claimed module as tried.** An `EnsureModule*` that declines
  because of a claim must not set the `*Tried` flag, or a transient gap becomes
  a permanent nameless frame.
- **Steal back, never wait.** `PrefetchBlocks` tries `TryRevoke`: if the
  request is still queued the dispatch thread takes it and parses in-line,
  which is exactly the pre-prefetch cost. If the worker has already started, the
  caller DECLINES — the frame is nameless for that one request and refills on
  the next. An earlier revision waited briefly instead (750 ms, further capped
  by the interactive budget) and that alone reproduced the failure that got the
  previous background loader disabled: one request per full-suite run timing out
  in the BPL fixture, invisible in isolation and invisible in the mono fixture.
  A bound is not sufficient, because publication, breakpoint reposting and
  further module loads all run on the same thread and compound. Do not put a
  wait back. What this protects is the DISPATCH THREAD. A step that needs an
  answer waits without blocking it ("Stepping", "A step into a module whose
  symbols are on their way"): the program is held, the pump turns.
- **Publish only while the program is held by a debug event**
  (`TDebugSession.PublishPrefetchedSymbols`, called from `Pump` on both sides
  of `ProcessOneEvent`): at a reported stop, or while a step waits for the
  symbols of the module it landed in, once THAT module's outcome is there.
  Registering providers leads to re-posting breakpoint specs, and re-posting
  rewrites planted INT3s. Doing that while the debuggee is actually executing
  opens an unplant/replant window it can run straight through — an
  intermittently missed breakpoint. With a debug event outstanding the kernel
  lets no thread of the program run, so the window does not exist, reported
  stop or not. Results otherwise queue until the next stop.
- **Every popped request gets an outcome**, whatever happens to its parse: a
  failure, a cancellation or the death of the worker gives an empty one. A claim
  without an outcome would leave the module unread for the session, and a step
  that waits for it would wait forever. `ClaimBringsLinesTo` releases a claim
  that no request stands behind.
- **A shutdown cancels the parse in progress.** Terminate and detach join the
  worker, and the TD32 of a large binary takes seconds (5.4 s for a 591 MB
  executable, 3.4 s for a 172 MB one). `TTD32FileReader.CancelRequested` is
  asked for each module of the directory and every 4096 records; the worker also
  asks between formats. What cannot be interrupted is one sort of the line
  tables (0.9 s on the 591 MB file) and one read of a `.rsm`.
- **One repost per drain, not per module.** A drain can publish a dozen modules
  at once; reposting every spec a dozen times is pure churn on the very thread
  this feature exists to unload.
- **Enqueue last in `HandleDllLoaded`**, after the eager gate and after
  `OnDllLoadedHook`. Both are synchronous breakpoint-binding paths that must
  bind before the debuggee is resumed; claiming the module first would demote
  that hard requirement to best-effort.
- **The stop path does not enqueue.** A module needed *now* is cheaper to parse
  in-line than to hand over and wait for. Prefetch is for modules needed later.
- **No RTL synchronize queue.** Publication is drained from
  `TDebugSession.Pump`, not `TThread.Queue`: the DAP loop calls
  `CheckSynchronize` but the MCP loop does not, so a `TThread.Queue` handoff
  would pass every DAP test and never register anything under MCP.

On by default; `SYMBOL_PREFETCH=0` turns it off.

## Code map

`docs/PROFILER_COVERAGE_PLAN.md`, increment 2. Coverage needs every line record
of a module, sampling needs to name any address, instrumentation needs routine
boundaries. The providers answer point lookups; asking them once per address
for 2.8 million records is not a plan. The code map is the whole of one
module's routines and line records, joined once.

### The two provider interfaces

`ILineRecordProvider.LineRecordTable(out Complete)` returns a
`TLineRecordTable`: the records sorted by RVA, one per distinct address, each
with a file index, a line and a unit index, plus the file table (name and
path as recorded) and the unit table those indexes point into.
`IRoutineRangeProvider.RoutineRanges(out Complete)` returns the routines
sorted by start, one per distinct start: start, exclusive end, name, unit
name, and `EndIsApproximate`. Both answer in the RVA space every other method
of the same provider uses, and both build a fresh result on every call:
nothing is cached, because a published reader must stay immutable.

| | TD32 and `.tds` (`TTD32FileReader`) | MAP (`TMapFile`) | JDBG (`TJclFileReader`) |
|---|---|---|---|
| line records | the reader's frozen row table | every "Line numbers for" section, parsed on the calling thread | the stream's (address, line) pairs |
| file path | name only (the reader drops the directory at parse time) | as written in the section header | as stored in the stream |
| unit of a record | the module of its SOURCE_MODULE table | the unit named by the section header | the unit segment holding the address |
| routines | procedure records, range as recorded | publics outside DATA/BSS/TLS | named symbols |
| routine end | exact | approximate | approximate |
| unit of a routine | not supplied (the map fills it, see below) | the unit of the detailed map of segments holding its start | the unit segment holding its start |
| `Complete` | always True | False until the section index (lines) or the publics (routines) are ready; waits up to 15 s while a worker is building them, and not at all when none is (nothing was loaded: no file, an empty file) | True when the stream is valid |
| a part of the tables (`ICodeMapWindowProvider`) | yes | no | no |

Mechanisms worth knowing:

- **TD32 line rows do not hold their module.** A row is (RVA, file, line), 16
  bytes. `LineRowModules` reads the module back by walking the mapped
  SOURCE_MODULE tables a second time, pair for pair in the order
  `ParseSourceModule` walks them, so that where two pairs share an address the
  module assigned is that of the pair the parse kept. Measured at 140 ms for
  2 880 014 records. The module's unit is `FModIndexUnit`, the base name of the
  module's first source file. The check that this names the right unit is
  independent of it: the unit-scoped procedure index is built from the SYMBOL
  streams, and `Td32_LineRecordUnit_IsTheUnitThatDeclaresTheRoutine` requires
  the two to agree.
- **TD32 procedure rows can repeat a start address.** Of the rows sharing a
  start the last is reported, because that is the one `FindProcIndex`, and so
  `RvaToFunctionStart` / `RvaToFunctionName`, answers with.
- **A MAP enumeration does not load the MAP into the reader.** The lazy
  per-unit tables (`FRvaToLoc`, `FLineToRva`) are neither read nor filled: the
  sections are parsed straight into the result. Those tables are confined to
  the thread that drives the lookups, so the enumeration is also the only
  whole-table path that is safe from another thread, and a reader asked for
  its table once does not hold millions of line strings afterwards. The two
  rules of the lazy path are applied here too: a record outside the code of
  its section's own unit is left out, and of two sections with a record at one
  address the later one wins.
- **A MAP routine's end** is the next public, capped by the end of the unit's
  code in the detailed map of segments and by `MAX_FUNC_SPAN` (256 KB), the
  same limit `PublicCanContain` applies to a point lookup.
- **A JDBG routine's end** is the next symbol or the start of the next unit
  segment. That is what `ProcNameFromAddr` implements by refusing a symbol
  that lies below the start of the unit holding the address.
- **The JDBG table knows more than the JCL lookup.**
  `TJclBinDebugScanner.SourceNameFromAddr` reports a source name only when it
  meets a LATER entry of the source table, so `RvaToSourceLine` has no answer
  for the addresses of the last source file of an image (on `TestTarget.exe`,
  the 40 records of the program's main block). The enumeration reads the table
  directly and has them. `Jdbg_Markers_AreLineRecordsInTheRoutineJclNames`
  pins the difference to exactly that shape.

### `TModuleCodeMap`

`TModuleCodeMap.Build(ModuleName, LineProvider, RoutineProvider, RvaShift,
ImageSize, Resolver)`. `PickProviders` chooses the two providers from a
module's list in order of preference, and prefers one provider that supplies
both tables over an earlier one that supplies one: lines and ranges read from
the same format agree by construction. It returns False when the module's
formats cannot supply both, which is how a module with only `.rsm` or `.dcp`
is reported as not measurable.

- **Module-relative RVAs.** The engine's RVA space is anchored at the main
  executable and a DLL/BPL's providers answer shifted by `Base - exeImageBase`
  (`ModuleRvaRange`). `RvaShift` is that value (0 for a reader opened on the
  file, and for the main executable); the map subtracts it with wrap-around,
  because the shift of a module loaded BELOW the executable is the difference
  modulo 2^64. A map built from the file and one built through a shifted
  provider are identical, which is what lets a stored result outlive the load
  address. RVAs are 32-bit: a PE image is smaller than 4 GB.
- **Records and routines outside the image are dropped and counted**
  (`DroppedLineCount`, `DroppedRoutineCount`), as are a repeated address and a
  record without a valid file. A provider's table is verified sorted and
  re-sorted if it is not, since every lookup bisects.
- **Which routine a record is in.** The routine with the nearest start at or
  below the record, and only if the record is below that routine's end — the
  rule `FindProcIndex` applies, so the map and `RvaToFunctionStart` agree
  record by record even where ranges overlap. A routine's records are
  therefore contiguous (`FirstLine`, `LineCount`).
- **A record outside every routine range is kept, flagged and counted**
  (`RoutineIndex = -1`, `OutsideRoutineCount`), never dropped and never to be
  patched: some of them point at data (`TD32_FORMAT_NOTES.md`, "What a line
  record points at").
- **`CodeLength`** is the distance to the next record or to the end of the
  record's routine, whichever is nearer; for a record outside every routine,
  to the next record or the next routine. Where ranges overlap a routine stops
  owning addresses at the next routine's start.
- **Units.** One table for both sides. A provider may know the unit of its
  records and not of its routines (TD32) or the reverse, so a routine without
  a unit takes that of its first record and a record without one takes its
  routine's.
- **Source paths** go through the `Resolver` callback, once per file at build
  time, so the unit does not depend on `TSourceResolver` and a map can be
  built with no session at all.
- **Lookups:** `FindLine` (the record AT an address), `FindLineCovering`,
  `FindRoutine`, `FindFiles` (by name, narrowed by a recorded or resolved path
  when one matches), `LinesAt(file, line)` and `LinesOfFile`. The (file, line)
  index is the record indexes ordered by (file, line, RVA), built with two
  stable counting passes over records that are already in RVA order.
- **A second routine provider** (`Build`'s last argument,
  `PickSecondRoutineProvider`). TD32 has no procedure record for the body of
  an anonymous method, so its line records lie outside every routine; a MAP
  names the body. The second provider is asked only when the first leaves
  records out, and only about those. One of its ranges becomes a routine
  (`TCodeMapRoutine.FromSecondProvider`, `EndIsApproximate` always) when all
  of this holds: it holds such a record; it STARTS in a gap between two
  routines of the first provider (a range starting inside one would take over
  the records behind its start, since an address belongs to the routine with
  the nearest start at or below it); and a line record of the range's own unit
  starts exactly on its first byte. It is cut at the next routine of the first
  provider. Nothing changes for a record the first provider covers
  (`SecondProviderRoutineCount`, `SecondProviderRefusedCount`).
  The last condition is not caution for its own sake. A MAP lists the class
  data of a unit among the publics of the code segment (`Unit..TClass`), and
  on x86 the record of the previous unit's final `end.` lands a few bytes into
  it. Without the condition that data became a "routine", the routine analysis
  decoded it as instructions from its first byte, and the `end.` record came
  out as whatever the garbage decode made of it — on a live image, sometimes
  "confirmed", so the breakpoint 0.9.3 refused was planted again. Measured on
  the 32-bit fixture: 13 ranges taken without the condition, 10 with it; on a
  530 MB image 3 818 and 2 694, with the set of "not code" records unchanged
  (2 607) either way.

A map is immutable once built and can be read from any thread.

Measured with `DevTools\CodeMapDump` on a 620 MB x64 and a 530 MB x86 image
(2 880 014 and 2 791 210 line records, 422 648 and 407 064 routines): built in
436 and 401 ms; tables 90.1 and 87.2 MB (24 bytes per line record, 32 per
routine, 4 per record for the (file, line) index) plus 40.3 and 34.1 MB of
routine names, which are shared with the reader while it is alive.

### The part of the map one routine needs

Half a second and 100 MB is what the first source breakpoint in a large module
paid for the map until 0.9.3, on the thread that dispatches debug events
("Breakpoints", "What is built, and when"). A breakpoint asks about ONE
address. `TModuleCodeMap.BuildAround(ModuleName, Provider, RvaShift, ImageSize,
Rva)` builds what the whole map holds about the routine that contains that
address and nothing else:

- routine 0: the routine with the nearest start at or below the address, when
  the address is below its end (the rule of `FindRoutine`);
- routine 1, when a routine follows: only its start, which is where routine 0
  stops owning addresses when the two ranges overlap;
- the line records of routine 0, taken through the same `TakeLineRecords` the
  whole table goes through (module-relative, one per address, a record outside
  the image or without a valid file dropped).

It needs a provider that can answer for a part of its tables,
`ICodeMapWindowProvider`: `RoutineAtOrBelow` (the row `RoutineRanges` reports
for the nearest start at or below an address, and the next start),
`LineRecordsIn` (the rows of `LineRecordTable` in an address range, without the
unit of each: the walk that recovers it is what the whole table costs),
`LineRecordFileCount` and `RoutinesNamedLike`. `TTD32FileReader` implements it
with two bisections of its frozen tables; a MAP and a JDBG do not, and a module
that has only those gets the whole map as before.

A part has no file names, no units and none of the module's other records:
only questions about addresses inside routine 0 may be put to it
(`TModuleCodeMap.IsPart`).

**It is never a guess.** `BuildAround` answers nil whenever the whole map
would not put the address inside a routine of this provider -- the body of an
anonymous method, a unit's final `end.`, a record between two routines -- and
whenever the provider's answer is not the plain case (a row outside the image,
rows out of order). The caller then builds the whole map, which is the
reference. What an address inside a routine of the FIRST provider gets from the
whole map does not depend on the second provider either: a range of the second
provider becomes a routine only in a gap between two routines of the first, so
it never bounds one of them.

**In a live session.** `TLiveCodeAnalysis` takes a module's providers from
`TModuleSymbolLoader.CodeMapProviders` (`Td32Iface` or `TdsIface`, then
`MapIface`, then `JclIface`; for the main executable the main readers in the
same order) with `RvaShift` from `TModuleSymbolLoader.ModuleRvaRange`. When one
provider supplies both tables and implements `ICodeMapWindowProvider`, the
module is answered routine by routine and its whole map is built the first
time a question needs it (`EnsureWholeMap`): an address `BuildAround` declines,
or a request about every record of the module (`ConfirmedLineRecords`, the line
probes). Otherwise the whole map is built at the first question, as before.
The second routine provider is passed for a 32-bit module only (on x64 `.pdata`
gives the entry of an anonymous method's body), and never waited for: a MAP
whose publics are still being indexed is left out and the map is built once
more when they are ready. What was built for a module is dropped when the
module unloads and when its providers change. See "Breakpoints", "What is
built, and when", for what it costs.

## Scope

`docs/PROFILER_COVERAGE_PLAN.md`, increment 3. `ProfileScope.pas`,
`TProfileScope`: what a collection measures, as a decision over a code map. It
depends on `CodeMap.pas` and on nothing else of the engine, is created from a
`TProfileScopeOptions` (include list, exclude list, source root, reference
set), and is immutable afterwards.

### Grammar

An entry is `kind:pattern`. The kind is the text before the FIRST colon, so a
pattern may hold a drive letter (`file:C:\src\*.pas`); a path with no kind is
therefore not a unit but an unknown kind. An entry with no colon is a unit.
`*` matches any run of characters, `?` exactly one, nothing else is special,
and everything is compared without regard to case. An unknown kind or an empty
pattern is an error (`EProfileScopeError`, or `TryCreate`'s `Error`) that names
the list and the entry, for every offender at once; so are a source root that
is not an absolute path and a reference file that is neither an absolute path
nor a bare name.

| kind | matched against |
|---|---|
| `module:` | the module's file name, with or without its extension |
| `unit:`, or no kind | the full unit name of the line record (`System.SysUtils`; the last segment alone does not match). For a generic instantiated in another unit this is the INSTANTIATING unit |
| `file:` with a path separator | the file's path: resolved, else recorded, else the bare name; `/` equals `\`; the whole path must match |
| `file:` without one | the file name alone |
| `class:` | the class part of the routine name; a routine without one matches no `class:` pattern, not even `*` |
| `routine:` with a class part | the whole routine name (`TWidget.Create`, `*.Create`) |
| `routine:` without one | the routine part alone (`Create` is every Create) |

### The routine name

The name is taken as the provider spells it (`TCodeMapRoutine.Name`, which is
what `RvaToFunctionName` returns), and no provider puts the unit in it. It is
split at the LAST dot outside `<...>` and `{...}`: class part before, routine
part after (`TProfileScope.SplitRoutineName`). The TD32 rows are measured on
the fixtures (`DevTools\CodeMapDump -lines`, and pinned by
`ClassAndRoutinePatterns_FollowTheProvidersNames`). The MAP rows are the
publics of the fixture `.map` with the reader's strip of the first segment
applied by hand, not the output of a run; JDBG is listed with the MAP because
JCL builds its names from the same publics and `TJclFileReader` joins its two
words with a dot — inferred from the reader, not measured.

| provider | name | class part | routine part |
|---|---|---|---|
| TD32 | `TWidget.Create` | `TWidget` | `Create` |
| TD32 | `InnerNested` (nested routine: its own name only) | | `InnerNested` |
| TD32, 64-bit | `TDictionary__2<Integer, System.UnicodeString>.Create` | `TDictionary__2<Integer, System.UnicodeString>` | `Create` |
| TD32, 32-bit | `%TList__1.Add$qqrxp40System@Generics@Collections@%TList__1$i%` | `%TList__1` | `Add$qqrxp40...` |
| TD32, 32-bit | `%TDictionary__2.$bctr$qqrv` (constructor; `$bdtr` is the destructor) | `%TDictionary__2` | `$bctr$qqrv` |
| MAP, JDBG | `{System.Generics.Collections}TList<System.Integer>.Add` | `{System.Generics.Collections}TList<System.Integer>` | `Add` |
| MAP, JDBG | `RunTypeSampler$ActRec.$0$Body` (anonymous method) | `RunTypeSampler$ActRec` | `$0$Body` |

What the grammar cannot express, as a consequence:

- A routine of ONE unit when another unit has a routine of the same name. The
  name carries no unit, and the entries of a list are alternatives, never a
  conjunction. Include the unit and exclude what is not wanted.
- One overload; a nested routine through its parent (TD32 names it by its own
  name only).
- An anonymous method under TD32: its body has no procedure record, so its
  line records lie outside every routine and are never in scope.
- A generic instantiation by one spelling. TD32 writes `TList__1<Integer>` in
  a 64-bit image and keeps the mangled name in a 32-bit one, where the class
  part is `%TList__1` with no type arguments (two instantiations of one generic
  cannot be told apart by class) and the routine part carries the mangled
  signature (`routine:Add` does not match, `routine:Add$*` does). MAP and JDBG
  write a third form. `class:*TList*` matches all three.
- A class nested in another by the outer name alone: its class part is
  `TOuter.TInner`.
- With the MAP as the routine provider, a routine of a unit with a dotted name
  keeps what follows the unit's first segment (`SysUtils.TEncoding.GetBytes`),
  which ends up in the class part. The MAP reader strips one segment only.

### Decision

Exclusion wins: a record that matches any `exclude` entry is out, and an
excluding `module:` entry empties the module. Otherwise, with at least one
`include` entry, a record is in when it matches any of them. With no `include`
the default applies (`TProfileScope.Basis` says which):

1. **Reference set** (`HasReferenceFiles`): the record's file is in it. An
   entry that is an absolute path matches the file whose resolved path (the
   recorded one, for a file that did not resolve) is that path; an entry that
   is a bare name matches every file of that name. An empty reference set is
   still a reference set and selects nothing. It replaces the two defaults
   below; a later increment fills it from the reference binaries of a
   coverage session.
2. **Source root**: the record's file RESOLVES to a path under the root. A
   file that did not resolve is under nothing — a recorded path says where the
   file was when it was compiled. "Under" is a prefix test on normalised
   absolute paths (`TProfileScope.IsPathUnder`: lowercase, `/` as `\`, `.` and
   `..` folded, no trailing separator) that ends at a separator, so
   `C:\src2\a.pas` is not under `C:\src`. Short (8.3) names, links and
   substituted drives are not resolved.
3. **Neither**: every record of the main module, nothing of any other.

Two rules hold whatever the lists say:

- A line record outside every routine range is never in scope. Those the lists
  would have selected are counted (`SelectedOutsideRoutineCount`).
- A routine is in scope exactly when one of its line records is. A routine
  without line records never is, even when a `routine:` entry names it:
  nothing measured on it could be keyed by source (rule 2 of the plan).

`Evaluate(Map, IsMainModule)` returns a `TModuleScope`: one Boolean per line
record and per routine of the map, and the counts. Patterns are matched once
per file, unit and routine, so the pass over the line records is a few array
reads each.

### The module-level question

`ModuleMayHoldScope(ModuleName, IsMainModule, UnitNames, UnitNamesKnown)` is
asked before a module's debug information is parsed, and answers True whenever
it cannot rule the module out. It rules out:

- a module an excluding `module:` entry matches;
- a module with a known, non-empty unit list every unit of which is excluded;
- under an include list of `module:` and `unit:` entries only: a module that
  no `module:` entry matches and that has no unit both included and not
  excluded (with an unknown unit list, only when the list has no `unit:` entry
  at all);
- under the main-module default: every module but the main one.

It never rules a module out by its units when the scope is decided by source
files (source root, reference set, a `file:` entry) or by routine names
(`class:`, `routine:`): generic code written in a file is compiled into
whichever module instantiates it, and no unit list says where. The unit list of
a package is `TPackageInfo.ContainedUnits` (`PackageInfoReader.pas`); a Delphi
executable carries the same resource.

**Wired in increment 7.** `TProfilerHost.Start` creates the scope of a
collection from the include and exclude lists and the session's source root,
and `TCoverageCollector` asks both questions of it ("Coverage collector").
`TModuleScope.OutsideRoutines` was added then: one flag per line record for the
records `SelectedOutsideRoutineCount` counts. They stay out of scope; a line
collector may measure the ones the routine analysis proves to be code.

## Routine analysis

`docs/PROFILER_COVERAGE_PLAN.md`, increment 4. `RoutineAnalysis.pas`,
`TRoutineAnalyzer`: what a patch written into a routine has to know, and which
line records can be trusted. Its first user is the breakpoint path: a source
breakpoint is refused on an address the analysis shows not to be the start of
an instruction, and on x64 its copies in the funclets of the same routine are
found through it ("Breakpoints", below).

### Input and output

A `TRoutineAnalysisInput` names the machine mode, a byte reader
(`TDisasmByteReader`: a file through `TPeImageFile.Read`, or a live process
through `IDebugTarget.ReadCodeMemoryAt`), the address of the module's first
byte in that reader's address space, and the module's `TModuleCodeMap`. The
base is also what absolute addresses stored in the image are relative to: the
preferred base for a file, the load address for a live module — so a relocated
live image and its file give the same result (pinned by the dynamic test).
On x64 the exception directory is read from the PE header through the same
reader unless the input names it.

`Analyze(RoutineIndex)` returns a `TRoutineAnalysis`:

- `Flags`: one word per byte of the routine. `rbfBoundary` / `rbfInterior`
  (a proven instruction), `rbfTarget` (control arrives other than by falling
  through), `rbfAddressRef` (the address appears as an immediate or a
  displacement: a possible target, never a place decoding started from),
  `rbfJumpTable` / `rbfClauseTable`, `rbfReturnAddr`, `rbfWindow` (x64),
  `rbfHandlerEntry`, `rbfStub` (x86), `rbfTableEntry`, `rbfLine`; the top four
  bits hold the instruction kind at a boundary. `rbfBarrier` is what may not
  sit strictly inside a patched span.
- `Lines`: each line record with a verdict and its reason, and for a confirmed
  one the end of its first straight-line block.
- `CallSites` (call, return address, direct target, x64 window end), `Exits`
  (every `ret` and leaving jump, with its role), `JumpTables`,
  `HandlerEntries`, `ClauseTables`.
- `Complete`, and when not, why and where the first break was.

An analyzer keeps scratch buffers between routines: one per thread.

### The three verdicts

| verdict | meaning | reasons |
|---|---|---|
| `lvConfirmed` | a decode that started at a proven place arrives exactly here | boundary |
| `lvNotCode` | shown to be something else | inside a proven instruction; inside a jump table; inside a clause table; not reached and the byte is zero; not reached and the bytes are no instruction; outside every routine on the last line of its unit's own file — the unit's final `end.` ("Breakpoints", "A unit's final `end.`") |
| `lvUnconfirmed` | not reached, no proof either way | what stands before it (an indirect jump, a `ret` / `jmp`, a trap, a stopped decode, a table, nothing); outside every routine; unreadable; decoder unavailable |

The last two are never merged. A probe needs the first; a breakpoint is to be
refused only on the second, because an unconfirmed record can be perfectly good
code — the body of an anonymous method on x86 is one.

The zero-byte rule is the 0.9.3 stopgap's, kept as one reason among several: no
statement dcc32 or dcc64 compiles starts with `$00`. It applies only to a
record the decode did NOT reach.

### Proven places

Decoding never starts at a line record. It follows control flow from:

1. the routine's entry, every direct branch target and every in-routine call
   target;
2. x64: every function `.pdata` lists inside the routine's range, and every
   block the scope and clause tables behind `_DelphiExceptionHandler` name
   (`EH_FORMAT_NOTES.md`): finally funclets (`Handler` 0), the handler funclet
   of a `safecall` routine (1), bare `except` blocks (2), clause blocks. The
   language handler is identified by NAME — the code map's,
   or, in a package, the name of the import its thunk jumps through — never by
   shape: under another language handler the same fields mean something else;
3. the entries of recognised jump tables: `jmp [reg*4+T]` with `T` inside the
   routine (dcc32's table directly after the jump, and its second form with a
   byte index table between the jump and `T`), and for anything else every
   routine address the eight instructions before the jump name, tried as a
   table of absolute addresses and, on x64, of offsets from each candidate
   base;
4. x86: what a `push imm32` of an address of the routine leads to. An `E9`
   jump out of the routine that fits before the routine's end is a handler
   stub; `stub + 5` is the clause table when the stub goes to
   `@HandleOnException` and code otherwise; an address directly behind
   `stub; jmp` is the continuation a `try..finally` pushed. Any other pushed
   address of the routine is data (a string literal far more often than code)
   and only gets `rbfAddressRef`.

A path ends at a `ret`, an unconditional jump, a trap, an instruction already
decoded, the routine's end, or a call to a routine that never returns
(`System.@Halt0` by the code map's name, or through an import thunk when the
module imports it): what follows the call that ends a program's main block is
data.

### Indirect jumps

| shape | what it is | effect |
|---|---|---|
| `jmp [disp32]` / `jmp [rip+disp32]`, slot outside the routine | a jump through one fixed slot: an import thunk, a procedure variable | an exit; the routine stays complete |
| x86 `pop reg; jmp reg` directly in front of an `E9` jump out of the routine | the end of a finally block | not an exit; the routine stays complete |
| through a recognised table | a `case`, or hand-written dispatch | the entries are followed |
| anything else | unknown | the routine is NOT complete |

### What "not complete" means

A byte on a proven path that does not decode, two proven decodes that disagree
about boundaries, an instruction that crosses the routine's end, an unexplained
indirect jump, or an exception table that cannot be read. The records confirmed
before the break stay confirmed; nothing else of the routine is trusted, and no
multi-byte patch may go anywhere in it.

### Windows and exits

On x64 each call site carries the window of its return address — the
instructions `RtlVirtualUnwind` may read there when it tests for an epilogue:
an optional `add rsp, imm` (`48 83 C4` / `48 81 C4`) or `lea rsp, [..]`
(`48`/`49 8D` with `rsp` as destination), any number of `pop r64`, and the one
instruction after them. A return address is always in its own window.

An exit has a kind (`ret`, direct jump, conditional jump, jump through a slot,
unexplained indirect jump) and a role. Not every `ret` is an exit of the
routine: on x64 a `ret` inside a funclet returns to the unwinder or the RTL
(`rerFuncletReturn`; a funclet is a `.pdata` function a scope entry with
`Handler` 0 or 1 names); on x86 the `pop reg; jmp reg` or `ret` directly in
front of a found stub ends a finally block (`rerFinallyExit`), and the stub's
own jump is never executed by the routine (`rerHandlerStub`).

### Anonymous methods

Their bodies have no TD32 procedure record, so their line records lie outside
every routine of the code map. On x64 `UnmappedFunctions` lists the `.pdata`
functions that hold such records — a root function plus the funclets that
directly follow it — and `AnalyzeUnmapped` analyses one from its
`BeginAddress`. On x86 nothing proves an entry: the records are unconfirmed,
unless the code map was built with a MAP as its second routine provider ("Code
map"), which names the body and makes it an ordinary routine.
`AnalyzeLine(LineIndex)` routes a single record to whichever applies.

What the code of a 32-bit image says about such a body (measured 2026-11-30,
`TimingSample.exe` x86, `RunAnon`): the MAP names the body
(`RunAnon$ActRec.$0$Body`) and, at another address of `.text`, the closure's
class (`..RunAnon$ActRec`: type data, not code -- a MAP public in a code
section is no evidence of code). The only instruction in the image that
reaches the body is one `jmp rel32` in the interface method table's adjustor
stub (`83 C0 F4` `add eax, -$0C`, then `E9`), which sits between RTTI bytes,
is named by no debug information, and is reached only through the table
(data). So no decode from a proven place arrives at the body's entry; the code
map's own condition (a TD32 line record of the unit at the MAP address) makes
two debug-information producers agree, nothing more. Coverage gives such a
body only `$CC` forms; routine and line timing leave it untimed.

### An address that is not a line record, and the pieces of a routine

Two entry points exist for the breakpoint path.

`AnalyzeAddress(Rva)` gives a verdict for ANY address: the record's own when a
line record of the code map starts there, otherwise what the flags of the
routine holding the address say about that byte (a boundary, the inside of an
instruction, a table, or not reached — with the same zero-byte and
does-not-decode tests a record gets). A line-table provider other than the one
the code map was built from can name an address the map has no record for; the
question "is this the start of an instruction" still has to be answerable.

`CodeRegionOf(Rva, RegionStart, RootStart)` says, on x64, which PIECE of a
routine an address is in, as `.pdata` divides it: the body
(`RegionStart = RootStart`) or one of its funclets, through nested funclets.
Two line records of one source line in two different pieces are the same code
emitted twice; two in the same piece are not. `PiecesOfRoot(RootStart)` is the
reverse: every `.pdata` function whose root is that body.

### One routine without the module's map

An analyzer can be made WITHOUT a code map (`TRoutineAnalysisInput.CodeMap`
nil) and asked through `AnalyzeAddressIn(Part, Rva)`, where `Part` is the part
of the map `TModuleCodeMap.BuildAround` builds for the address ("Code map",
"The part of the map one routine needs"). What the analysis of one routine
reads of the REST of the module is two things, and the input supplies both:

- `NamedRoutines`: the module's routines whose name contains `Ha` -- the filter
  the analysis applies to the map's routines before it looks for the ones it
  recognises by name (`Halt0`, the Delphi language handler, the x86 exception
  stubs);
- `RoutineNameAt`: the name of the routine at an address, by the rule of
  `FindRoutine`, for a language handler that is not one of those.

Everything else an address inside a routine needs is that routine, the start
of the next one and the routine's own records -- the part -- plus `.pdata` and
the import table, which the analyzer reads from the image. What an address
OUTSIDE every routine needs is not (the other records of its file for a unit's
final `end.`, the functions `.pdata` lists beside the map's for the body of an
anonymous method): such an analyzer is never asked about one, because no part
exists for it. A verdict's `LineIndex` indexes the part, which is gone when the
call returns; `TLiveCodeAnalysis` clears it.

### Cost

Each instruction is decoded once, through `ZydisDecodeDetail`; nothing on the
path builds a string. A routine's bytes are read in one call; exception tables
through a small cache of 64 KB chunks. Measured with
`DevTools\RoutineAnalysisSweep` on a 620 MB x64 and a 530 MB x86 image, every
routine that owns a line record (411 229 and 398 810 routines, 21.6 and 18.9
million instructions): 3.1 and 2.6 s, about 145 and 140 ns an instruction, of
which the decoder alone is 75 to 90 (the tool's `-decodebench`). Setting an
analyzer up (names, imports, `.pdata`, funclet links) takes 60 and 25 ms. For
scale: loading the TD32 of the same image takes 5 s.

### How it is proved

`DebuggerTests\RoutineAnalysisTests.pas`. The static tests compare every claim
with a second decode whose facts come from the instruction's text. The dynamic
test single-steps `AnalysisSample` under the engine and requires every address
the processor stopped at to be a boundary the analysis found, every executed
line record to be confirmed, and every transfer of control to arrive at an
address flagged as a target. `RoutineAnalysisSweep` asserts over whole binaries
that no two decoded instructions overlap and that confirmed records and
boundaries are the same set, and its `-without` option switches one source of
proven places off to show what it buys.

## Code patches

`docs/PROFILER_COVERAGE_PLAN.md`, increment 5. Everything the engine writes into
the target's code that is not a breakpoint. This section is the **one-shot line
probe**, a `$CC` on the first byte of a line record that is taken away at its
first hit and recorded by (module, RVA). It says that a line ran, not how often.
The probes that count (increment 10) are the map's second table: "Counting
probes", below.

| unit | what | who uses it |
|---|---|---|
| `CodePatchMap.pas` | `TCodePatchMap` (the patched bytes of one process) and `ICodePatchTarget` (the engine's entry points) | `TWinDebugger` owns the map and implements the interface; callers reach it with `Supports`, like `IBreakpointPlacement` |
| `LineProbes.pas` | `TLineProbeHost`: standing requests by module NAME, armed on the records the routine analysis confirms, at the right moment of each mapping | `TDebugSession.LineProbes` |
| `LiveCodeAnalysis.pas` | `ConfirmedLineRecords` (the records a probe may take), `SecondProviderPending` | the host |

Its user is the coverage collector ("Coverage collector" below), which chooses
the addresses by scope and writes the results into the store. A request names a
module and a set of module-relative addresses, or "every line record"; the
results are a sorted array of module-relative addresses, readable while the
process runs and after it has ended.

### A hit

The first thread that executes the `$CC` traps. The hook at the top of the
breakpoint case of `HandleException` -- ahead of the breakpoint list and of the
log line there -- finds the address armed, records the hit, compares the byte
(still `$CC`?) and writes the program's byte back, puts the thread back on the
instruction and continues it. No stop is reported, nothing is single-stepped,
and no stepping state is touched: not `FStoppedTid`, not `FStepMode`, not a
pending re-arm. The thread's trap flag survives the breakpoint trap -- the
processor saves `EFLAGS` before it clears `TF` for the handler, and Windows
hands that saved value back -- so a thread that was being single-stepped gets
its single step after the real instruction, one debug event later than
without the probe. Measured on both bitnesses: clearing `TF` in the hook makes
`Steps_AcrossLinesThatHaveNotFired_LandWhereTheyLandWithoutProbes` run free
after the second step.

### The map

Per mapped module a table of entries sorted by RVA: `Rva`, `State`, `Kind`,
`Len`, `Saved` (eight bytes). The states are armed, fired, suspended (for a
synthetic call), parked (hit during a pause: "A pause" below), withdrawn and
lost (the byte was no longer ours when it was to
be restored). Hits of a mapping that went are kept by result key, so a module
unloaded and loaded again is patched afresh -- minus what already ran, which a
one-shot has nothing more to say about -- and keeps what it had recorded.

Arming sorts the addresses and writes them in **runs**: consecutive addresses
less than a page apart, inside one `VirtualQueryEx` region, at most 64 KB. A run
is one read and at most one write: the probes and the program's bytes between
them, rewritten unchanged (a planted breakpoint's `$CC` among them is read and
written back as it is). The write makes the run's pages execute-read-write,
writes, restores the protection `VirtualProtectEx` returned -- exact, since one
region has one protection -- and flushes the instruction cache. Every image page
written becomes private to the process. While the process is not stopped its
threads are suspended for the writes -- and each `SuspendThread` is followed by
a `GetThreadContext`, because `SuspendThread` returns before the thread has
stopped (`HoldEveryThread`); at a stop or inside a debug event it is frozen
anyway. Taking probes away works the same way, comparing each byte before it
is given back. A run write that fails can still have written a prefix
(`WriteProcessMemory` stops at the first page it cannot write): the run is read
again, and every `$CC` that arrived is tracked as an armed probe
(`Map_AWriteThatFailsPartWay_TracksTheBytesItWrote`).

A module's table stays once it has been armed, even with nothing left armed in
it: it is what says that this mapping has been dealt with
(`ICodePatchTarget.ModuleIsArmed`). It goes at the module's unload.

**Module events inside a synthetic call.** The pump of `RunMethodCall` sees the
module events of the call (an evaluation that loads or frees a library, a
getter that unloads a package). It queues them (`NoteModuleEventSeenInCall`:
for a load, the name and path are taken from the event's file handle while it
is valid; for an unload, the mapping's code patches are dropped at once), and
at the next turn of the main loop, before its commands and its next event,
`DeliverModuleEventsSeenInCalls` does in the order they came what the main
loop does at such an event:

- an unload: `ForgetUnloadedModule`, shared with `HandleUnloadDll` -- the
  engine's module tables, the breakpoint records in the range (dropped, nothing
  written: "Breakpoints", "One byte, several records"), and the session's
  `HandleDllUnloaded` (module record, analysis, line-probe requests);
- a load: `NoteLoadedModule`, shared with `HandleLoadDll` -- dbghelp, the
  engine's module tables, the session's `HandleDllLoaded` (module record,
  symbols when the module owns a pending breakpoint, the breakpoints re-posted
  and planted, line-probe requests, the prefetcher).

A load and the unload of the same mapping that are both still in the queue
cancel: nobody was told of that module (the loader maps some images twice in
passing). An unload followed by a load at the same address is a NEW mapping
and both are delivered; up to 0.9.3 the load cancelled the unload, which left
the breakpoints of the first mapping flagged planted in a mapping that never
had their bytes.

A module the call loaded has run its entry point by the time the call
returns, so a fixed-base image that had to move is relocated by then and is
told to the session as such (`WatchModuleRelocation`, as for a module present
at attach). When the call did NOT return (aborted, timed out, raised), the
loader may have been cut half-way, and the module gets the ordinary watch on
its entry point.

Before the unloads were delivered the session kept the first mapping's module
record, a reload got a second one, and a lookup by name found the stale one --
an arming attempt at an address nothing was mapped at ("no module is mapped at
..."). That only shows when the reload lands at another address, and where an
image lands depends on what else on the machine has it mapped: the test passed
alone and failed under the parallel suite. `ProfilerSample -pkgeval -pkgmove`
takes the first address before the reload and makes it deterministic
(`Package_UnloadedByAnEvaluationThenReloaded_IsArmedAgain`). Before the loads
were delivered (0.9.4) the session never heard of a module an evaluation
loaded: it was not in the module list, its symbols were not loaded, and a
breakpoint in its source stayed unbound while the program ran the line
(`Package_LoadedByAnEvaluation_IsReportedToTheSession`). What stays as it was:
the breakpoints of such a module are planted after the call, so the code the
call itself ran in it -- its initialization -- is not stopped in, and its
lines are not recorded by a probe. `TLineProbeHost` also re-arms a request
whose mapping the engine no longer holds (`ModuleIsArmed`); with the events
delivered, that is a guard.

**Bytes the program writes over a probe.** Only the debugger's own writes tell
the map (`WriteMemoryAt`, `WriteMemoryPartial`). A program that patches its own
code -- a hooking library (DDetours, madExcept, EurekaLog) writing a jump over a
routine's entry, an unpacker -- replaces a probe's `$CC` without telling anyone.
Two places notice: the overlay sees a byte that is not `$CC` under an armed
entry, leaves it as it is (it is the program's) and gives the entry up; and
`PlantInt3` adopts a probe's byte only while the `$CC` is really there
(`ProgramRewritesAProbedByte_ReadersShowItsByte_AndABreakpointPlantedThereFires`).

Shaped for the forms still to come: an entry has a length, and the overlay,
the restore and the purge work on spans. What a five-byte patch adds is storage
for more saved bytes and a table that maps a trampoline address back to its
entry.

### A pause, and a clear

`docs/PROFILER_COVERAGE_PLAN.md`, increment 8 (`profile_pause`,
`profile_resume`, `profile_clear`).

**A paused map arms but ignores.** `TCodePatchMap.Pause` sets a flag and
writes nothing. From then on `Fire` does everything a hit does -- the thread
has to run its instruction, so the program's byte goes back, compared first --
except recording: the entry becomes **parked** (`cpsParked`) and its address
goes on a list. `Resume` writes the listed entries back the way the end of a
synthetic call writes the suspended ones back (`RearmListed`: a byte a
breakpoint holds is taken over without a write, a `$CC` nobody owns is given
up as lost), with the threads held when the process runs. `EndPause` gives
them up instead (withdrawn, nothing written): a collection that ends while
paused.

| | disarm at the pause, arm again at the resume | arm but ignore (built) |
|---|---|---|
| the pause itself | every thread held, every armed byte written back: the writes of a whole scope (288 ms in the map for 2.9 million probes, 123 MB of pages) | a flag |
| while paused | the program runs at full speed | one debug event (54 to 62 µs) at the first pass over each line that had not run yet |
| a module that loads while paused | must be remembered and analysed at the resume | armed at its load event as always; its hits are parked |
| the resume | the analysis of every module again, or its results kept; the same writes again | the parked entries only |
| a trap queued across the boundary | two more windows in which a byte goes while its trap is in flight | none: a parked entry is a tombstone like a fired one (`TrapAt` answers `cptSpent`) |

The cost of the built form is bounded by the number of lines, once each; the
other form pays for the whole scope twice at every pause, and its failure mode
is the one "The detach" below was hard to get right.

What follows from "parked is neither armed nor fired":

- the invariant "the byte is `$CC` iff a breakpoint is planted or a probe is
  armed" holds: a parked probe does not hold the byte, so `PlantInt3`,
  `SuspendInt3At` and `DeleteBreakpointRecord` treat the address as any other;
- a second request for the same addresses leaves a parked entry alone (`Arm`
  re-arms only what was withdrawn);
- `ICodePatchTarget.ParkedProbes` lists them per module, because "the probes of
  a module" -- what the collector registers in the store as the module's lines
  -- is armed + parked + hit (`docs/TRAPS.md`);
- inside a synthetic call nothing changes for the calling thread (suspended,
  re-armed when the call ends); a suspended probe another thread reaches while
  paused stays suspended instead of becoming a hit;
- a module unloaded while paused drops its parked entries with the rest.

**A clear** (`TCodePatchMap.RearmFired`): the addresses of every fired entry
are collected per module, `ClearHits` forgets every hit (fired becomes
withdrawn, the hits kept from unloaded mappings go), and `Arm` writes those
addresses back in runs. A patch that was withdrawn for another reason is not
brought back. `Map_AHitWhilePaused_IsParkedNotRecorded_AndWrittenBackAtTheResume`,
`Map_RearmFired_ForgetsTheHits_AndWritesTheFiredPatchesBack`; end to end in
`TEST_CATALOG.md`, "AL".

### One byte, two owners

A breakpoint and a probe can sit on one address. The rule both sides keep:

    the byte is $CC  <=>  a breakpoint record is planted there OR a probe is armed there

| operation | with a probe armed on the address |
|---|---|
| `PlantInt3` | saves the PROGRAM's byte, which the map holds (`HoldsInt3At`), and writes nothing -- while the probe's `$CC` is really there; a byte the program wrote over it gives the probe up and the breakpoint plants as anywhere else |
| `SuspendInt3At` (transient: the thread runs the instruction once) | leaves the `$CC`: the thread traps once more, for the probe, which records the line and gives the byte back itself |
| `DeleteBreakpointRecord` | leaves the `$CC` to the probe |
| arming a probe where a breakpoint is planted | takes the program's byte from the breakpoint and writes nothing |
| taking probes away | leaves the bytes the breakpoints hold |
| a hit | both owners: the hook records the probe (no restore while a breakpoint is planted) and hands the event on; the breakpoint path does what it always did |

### The hooks

| hook | test | negative control |
|---|---|---|
| ahead of the breakpoint list in `HandleException` | `Probes_AgreeWithTheProgramsOwnRecord_LineForLine` | removed: both bitnesses die on the first probe ($80000003 / $4000001F) |
| ahead of the breakpoint handling in `RunMethodCall`'s pump: a probe the CALLING thread meets is suspended, not recorded, and armed again when the call ends; another thread's hit is recorded | `Evaluation_ThatRunsProbedLines_LeavesThemUnrecordedAndArmed` | hook removed: the call fails with an access violation; recorded instead of suspended: four hits recorded and four probes lost; not re-armed: four probes lost and the program's own call unrecorded |
| tombstones: an address once patched is remembered for the life of its mapping, and a breakpoint trap there whose byte is no longer `$CC` is rewound and continued (a second thread at a one-shot, a probe taken away while its trap was queued). Breakpoint records have tombstones of their own in the engine ("Breakpoints", "A trap that outlives its breakpoint") | `SeveralThreadsThroughLinesNeverExecuted_EveryThreadRunsEveryLineOnce`, `TrapQueuedBeforeTheProbesAreTakenAway_IsRewoundNotHandedToTheProgram` | removed: x64 dies with $C0000005 / exit code 1; x86 survives (see `TRAPS.md`), and only the late-trap counter shows it |
| compare before restore, in a hit and in taking probes away | `Map_RestoreComparesFirst_AByteTheProgramChangedIsLeftAlone` | each compare removed: the program's byte is overwritten |
| a record whose own byte is `$CC` (the program's `int 3`) is refused | `ProgramsOwnInt3_IsNeverArmed_AndIsAnnouncedOnlyWhileProbesAreArmed`, `Map_TheProgramsOwnBreakpointInstruction_IsRefused` | removed: armed, and the program's `int 3` recorded as a hit (the byte test of the late-trap path keeps it from looping) |
| module unload drops the mapping's entries without writing; in the main loop and in the synthetic call's pump | `Package_LoadedUnloadedLoadedAgain_IsArmedAtEachLoadAndKeepsItsHits`, `Map_UnloadDropsWithoutWriting_KeepsTheHits_AndDoesNotArmThemAgain` | removed: the second mapping is not armed and the map still lists the first |
| clean detach: every probe restored in the block of `Terminate` that restores breakpoints, then the queued breakpoint events dealt with | `AttachArmDetach_RefusedWithoutAcceptance_ThenTheProgramRunsOnThroughArmedLines`, `Detach_WithTrapsQueued_PutsEveryThreadBackOnItsInstruction` | no restore: exit code 1 on both bitnesses; no drain: 3 runs of 3 fail; draining only what is already queued: 5 runs of 5 fail on at least one bitness |
| the held event released under the EVENT thread's id (`ReleasePendingEvent`), in the detach and in the kill: at a pause stop that is the injected break-in thread, not the thread reported | `Detach_AtAPauseStop_ReleasesTheHeldEvent_AndTheQueuedTrapsAreRewound`, `Terminate_AtAPauseStop_EndsTheProcessWithoutWaiting` | released under the reported thread: the detached program dies on a queued trap (3 runs of 3, 4 to 6 attempts of 6); the kill waits out its 3 s drain (3 000 / 3 047 ms) |
| the drain waits for the single step of a thread that owes a re-arm and is past its instruction | `Detach_AtAPauseStop_...` (four threads round a logpoint) | not awaited: 7 attempts of 24 crash |
| a thread past the instruction it owes a re-arm, with no event of it read since it stood there, keeps the re-arm until its single step arrives (`TPendingRearm.EventSinceOnVA`), so the drain knows it owes that event | `BreakpointByteTests.Continue_WithAnOwnersSingleStepStillOnItsWay_KeepsItsReArm`, `Detach_AtAPauseStop_...` | completed as "left unseen": 852 to 2 755 early completions per bitness and run, 5 runs of 5 fail; the detach at a pause stop crashed 7 attempts of 660 (unhandled `$80000004`) |
| the drain rewinds only a trap on an address that held a byte of OURS; any other breakpoint exception is the program's | `Detach_WithASoftwareBreakpointExceptionQueued_HandsItToTheProgram` | rewinding any byte that is not `$CC`: the program's `RaiseException(EXCEPTION_BREAKPOINT)` is swallowed (exit code 3), 3 runs of 3, both bitnesses |
| a thread that owes a re-arm and traps on a byte of ours that went back since (a probe written under it, given back by another thread's hit or taken away while its trap was queued) is put back on the instruction, its re-arm kept | `ParkedOnAProbeAnotherThreadGaveBack_TheThreadRunsTheInstructionOnce` | taken for the program's own `int 3`: x64 resumes one byte in and dies (exit code 1); x86 runs on in this fixture, and only the late-trap counter shows it |
| attach with `killOnDetach` false refuses arming unless the request accepts the risk | `AttachArmDetach_...` | removed: arming accepted |
| the notice for a breakpoint instruction nobody planted, while probes are armed | `ProgramsOwnInt3_...` | removed: no notice |
| a memory write over a probe makes the byte the program's (`WriteMemoryAt`, `WriteMemoryPartial`) | `MemoryWrittenOverAProbe_IsTheProgramsAndABreakpointPlantedThereFires` | removed: a breakpoint planted there later adopts a `$CC` that is not in the target and never fires |
| `PlantInt3`, `SuspendInt3At`, `DeleteBreakpointRecord`, arming and disarming under a breakpoint (table above) | `ProbeThenBreakpoint_...`, `BreakpointThenProbe_...`, `ResumedFromALineWithBreakpointAndProbe_...`, `BreakpointRemovedBeforeTheProbeFires_...`, `ProbeTakenAwayUnderABreakpoint_...` | each removed: a stray `$CC`, a lost hit, or a breakpoint that stops firing |

**The detach.** After every byte is back (written with the threads held when
the process runs), a thread that executed one of ours just before still owes a
breakpoint event: queued, or still being raised in the kernel. So does a thread
that owes a breakpoint its re-arm and has run the instruction: its single step.
`DebugActiveProcessStop` completes such an event as "not handled": the thread,
one byte into an instruction whose first byte is the program's again, takes a
breakpoint exception nobody planted, or a single step nobody asked for. So the
engine (`ThreadsBehindARestoredByte`) finds every thread whose program counter
is one past an address that held a byte of ours, and every thread that owes a
re-arm and stands past its instruction, without keeping it suspended (a thread
suspended while it raises would queue its event after the detach, to nobody).
The same holds for every trap flag the engine set and no exception of the
thread has answered yet (`FTrapArmedAt`, kept by `SetTrapFlag` with the program
counter it was armed at, cleared in `NoteEventInHand` by an exception or the
thread's exit): a step that was running when the detach came (a range step
single-stepping a long line), or a thread whose step another thread's stop cut
short. While the thread is suspended for the look, its flag is cleared; past
the address it was armed at, the instruction has run, the single step is on its
way and the drain waits for it. Until 2026-11-30 `ThawStepFrozenThreads` only
zeroed `FStepTid` and the flag stayed: the detached program died of an
unhandled `$80000004` whenever the stepping thread had not run its instruction
yet -- always when another party of the program held that thread suspended
across the detach (`Detach_WhileAStepOverSingleStepsALongLine_...`).
The held event is released -- under the event thread's id, and with the status
that stop asked for (`FPendingContinueStatus`, consumed like every other
resume): at a first-chance exception stop that is "not handled", so the
exception goes on to the program's own handler. Up to 0.9.3 it was released
with `DBG_CONTINUE` whatever the stop: a Delphi `raise` the program was about
to handle returned like a call and the program carried on behind it
(`Detach_AtAFirstChanceExceptionStop_LeavesTheExceptionToTheProgram`). Then
`DrainQueuedEventsBeforeDetach` reads events until each of those threads has
delivered its event and the queue is empty, for at most 1.5 s per silent thread
(one that ran a one-byte instruction there) and 4 s in all. A breakpoint trap is
rewound only at an address that held a byte of ours and holds no `$CC` now;
every other breakpoint exception (a `CD 03`, a `RaiseException`) is the
program's. Queued single steps are completed with `DBG_CONTINUE` and their trap
flag cleared, every other exception is handed to the program as the detach
would have. It runs on every clean detach, probes or not; with nothing in
flight it reads an empty queue. The log says how many threads owed an event,
how many events were read and in how long.

"Owes a re-arm" is only as good as the table: a thread whose single step is
still on its way must keep its entry until that step arrives. A continue that
found such a thread past its instruction used to complete its re-arm as
"left unseen" (see "Persistent breakpoint re-arming", "An owner that has left
its instruction unseen is completed"); at a pause stop that came before the
step, the drain then had nobody to wait for, read an empty queue while the
step was still inside the kernel, and the program died on it after the
detach (7 attempts of 660).

"Held a byte of ours" is any address that did, not only the bytes the detach
itself takes away -- a breakpoint removed before the detach included, by its
tombstone ("Breakpoints", "A trap that outlives its breakpoint"). A byte given back just before the stop the detach starts
from -- the breakpoint a thread was continued over, a probe another thread
fired -- can have a trap in flight on a thread the stop froze half-way: with the
narrower set, a detach at a pause stop with four threads round a logpoint
crashed the program in 1 attempt of 24. The price is the grace period for a
thread that happens to stand right after a one-byte instruction that once
carried a byte of ours (a `push rbp` whose probe fired); never met in the
suite.

**The foreign `int 3`.** A breakpoint instruction at an address the debugger did
not plant is handed to the program, as always. While probes are armed the
debugger output also says so, once per address (and per mapping; eight at most):
a program that copies its own code (a hooking library relocating a routine's
first bytes) copies a probe's `$CC` with it, to an address no table knows. A
breakpoint instruction in a module nothing was armed in (the loader's, a
`DebugBreak`) is not announced.

### Readers of code

Every reader of code sees the program's bytes, never a probe or a breakpoint:

| reader | how |
|---|---|
| `ReadCodeMemoryAt` (the disassembler, the routine analysis, DAP `disassemble`, the session's code reads) | overlay of planted breakpoints and armed probes (`OverlayProgramBytes`) |
| `ReadProcessMemoryAt` (every value reader, DAP `readMemory`) | overlay of armed probes, one comparison while none is; a planted breakpoint is still visible there, as before |
| x86 call-site proof (`CallSiteVerdictAt`) and the recovery pass of the walker | `ReadCodeExact` |
| x86 prologue probe (`TWin32Debugger` prologue decode) | `ReadCodeExact` |
| x86 handler-stub test of a step at an exception stop (`PlanExceptionStep`) | `ReadCodeExact` |
| x64 prologue matcher (strategy 2 of the frame-size probe) | `ReadCodeMemoryAt` |
| import-thunk test of a step over (`FF 25`) | `ReadCodeExact` |
| the `mov rax,[rip+..]` test of an x64 `on` clause block | `ReadCodeExact` |
| the adjustor thunk of an interface method (`TDelphiRtti`) | the session sets `TDelphiRtti.CodeReader` to `ReadCodeMemoryAt` |
| `StackWalk64` | a read routine instead of `nil` (below) |

Not readers of code, and left raw: the PE header and export reads, the exception
class and message, the debug string, unwind data, stacks, TEBs, the engine's own
allocations. `ReadByte` stays raw on purpose: it answers "is a `$CC` physically
there".

**`StackWalk64` gets a read routine.** dbghelp reads the code at every return
address to test for an epilogue, and must see the program there. For a `$CC`
it makes no difference -- a `$CC` is not an epilogue, and the unwind codes it
falls back to are right (increment 1) -- so no test can fail on it today; it is
in place for the jump and call forms. It also serves reads from whole pages
cached for one walk, with the overlay applied, which is what `TRAPS.md` asked
for: `ProbeCostProbe -walk` on a 35-frame x64 stack, `WalkRawFrames` took 1 121
and 1 130 µs per walk before and 97 and 102 µs after, same frames. For a
32-bit target an address with its upper 32 bits all set and bit 31 set is
folded back to 32 bits before it is read: dbghelp's i386 walker carries
addresses sign-extended (`GetStackFrames` met `$FFFFFFFFB5C34A23` for
`$B5C34A23`), and such a read would otherwise fail for every address from
`$80000000` up of a large-address-aware target. Any other address above 4 GB
fails as it should. Not tested: no fixture is large-address-aware with code or
stack above 2 GB, and whether dbghelp hands sign-extended addresses to the read
routine (rather than only returning them as frame PCs) was not measured.

### When a module's probes go in

A `$CC` could be written the moment a module is mapped, but the analysis that
confirms a record reads absolute addresses out of the code, and those are only
right once the module is relocated. `TLineProbeHost` arms a request:

| module | moment |
|---|---|
| the main executable, asked for before the process exists | at the first module event of the process (the load of `ntdll`), when the executable is mapped and relocated and none of its code has run. The plan names the first breakpoint event; both precede the executable's first instruction, and this one is the earlier |
| the main executable, or any loaded module, asked for at a stop | at the request |
| a DLL or package that loads later | at its load event, before its entry point (its initialization) runs |
| a fixed-base image the loader had to move | at the one-shot on its entry point (`ModuleReachedItsEntryPoint` -> `HandleModuleRelocated`): relocated, and none of its code has run |
| a module present at attach | at the request; a request made before the attach is armed at the synthesized load events (the program's threads do not run between them) |
| a module loaded while probes are armed elsewhere | as any module that loads later; an already armed module is not touched |
| a module whose debug information was not ready (a provider still indexing) | at a paced retry from `Pump` (every 250 ms, running or stopped); lines that ran before it are not recorded |

The symbols of a module that has a request are loaded synchronously at its load
event, as for a module that owns a pending breakpoint. On x86 a MAP is the
second routine provider (it names the bodies of anonymous methods); armed while
it is still indexing, a request is armed for everything else, says it is
partial, and the retry arms the rest once the index is ready -- checking that
cheaply first, without analysing anything while it is not. A request the engine
refuses as a whole (`killOnDetach`, no process) is not retried at module events.

### Stepping, and the debugger's own calls

| situation | what happens |
|---|---|
| step into, step over within a line, an instruction step (trap flag) reaching an unfired probe on the stepped thread | the probe's trap is consumed; the trap flag survives it; the single step arrives after the real instruction, exactly where it would have |
| a step lands on a line start whose probe has not fired | it lands there (the single step stops before the instruction); the probe fires when the thread resumes, so the line is recorded when it runs |
| step over / out running a callee to a one-shot | every probe the callee meets is consumed; a step one-shot on a probed address shares the byte (table above) |
| another thread's probe hit during a step (isolation released or off) | consumed; no step state is read or written |
| a thread that owes a breakpoint its re-arm meets the probe on the same address | the probe fires and gives the byte back; the thread runs the instruction with its trap flag (set again by the hook, belt and braces) and the re-arm plants the breakpoint |
| `StepOffOnly` (a step one-shot hit by another thread) on a probed address | the probe fires (no restore while the one-shot is planted); the step-off proceeds as before |
| a step at an exception stop on x86 whose handler stub carries a probe | the planner reads the stub as code (`jmp rel32`), and the dispatch executes the stub's `$CC`: consumed, the dispatch goes on (`StepAtAnExceptionStop_WithAProbeOnTheHandlerStub_LandsInTheHandler`; with the stub read raw the step is refused) |
| the debugger's synthetic call (an evaluation, a condition) runs a probed line | suspended (byte back, not recorded) and armed again when the call ends; meanwhile another thread can run that line unrecorded |

The single step that re-arms a persistent breakpoint used to drive the step
machinery whatever thread it came from (`KNOWN_UNKNOWNS.md`, "Read from the
code, not reproduced"). Reproduced: a logpoint on a line a second thread runs
while the main thread steps over a call that waits for it
(`StepOver_WhileAnotherThreadRunsThroughALogpoint_LandsOnItsOwnThread`, isolation
released after 200 ms and none, both bitnesses): without a guard the step
landed on the other thread, at the logpoint's line, 3 runs of 3. The re-arm
branch of the single-step case now continues a thread that is not the
stepper's (`StepTargetHitByOtherThread`) without touching the step.

### Cost

Measured with `DevTools\LineProbeCost` and `DevTools\BreakpointHitCost`
(numbers in `DevTools\README.md`): one first hit 54 to 62 µs on both bitnesses;
deciding which of the 2.88 million records of a 590 MB x64 image take a probe,
3.4 s (4.0 s with the code map), on the thread that dispatches debug events;
arming them, 288 ms in the map, 4 781 writes covering 107 MB, 123 MB of pages
made private; 2.29 million probes armed in a live process in 215 ms with 142
writes. Without probes the engine pays one integer comparison per breakpoint
event, a call that returns at once in `PlantInt3` / `SuspendInt3At` /
`DeleteBreakpointRecord`, and one comparison per `ReadProcessMemoryAt`; a
breakpoint that does not stop cost the same per pass before and after the
change, within the noise between two rounds of one build.

### Limits

- A probe goes only where the routine analysis CONFIRMS the record; the
  interface itself trusts its caller (the tests arm handler stubs and routine
  entries through it directly).
- Lines another thread runs while a synthetic call has their probes suspended
  are not recorded.
- Hits are counted by address; a line is recorded once (stage 1 of coverage).
- Arming a whole large module costs seconds of analysis at its load event.
- **A hooking library inside the program copies probes, for certain.** A
  library that relocates the first bytes of a routine before it writes its
  jump (DDetours, madExcept, EurekaLog) copies whatever is there. A request for
  a whole executable is armed at the first module event, before any of the
  program's code runs, so every routine such a library hooks later carries a
  probe on its entry: the copied `$CC` lands in the library's trampoline, at an
  address no table knows, and the first call through the hook raises a
  breakpoint exception that is handed to the program (as any `int 3` the
  debugger did not plant), which normally ends it. Not occasionally -- for
  every hooked routine whose entry line had not run before the hook was
  installed. The notice about a foreign breakpoint
  instruction says what happened; the remedy is to leave such routines (or the
  units that hook them) out of the request.

## Instruction relocation

`docs/PROFILER_COVERAGE_PLAN.md`, increment 9. `InsnRelocator.pas` copies a run
of whole instructions to another address so that the copy does exactly what
the run did in place: what a jump patch needs for the instructions it
displaces, and the foundation of the counting probes ("Counting probes"
below, increment 10), which check every copy with it before they install it.
`InsnRelocatorCheck.pas` is its independent
check, with the decoder as the only oracle, and the differential that applies
the check to every instruction of an analysed module.

| unit | what |
|---|---|
| `InsnRelocator.pas` | `PrepareRelocation` → `TRelocation`; `TRelocation.Emit`; `TRelocAddressRange`; `RelocateInstructions` (both steps in one call) |
| `InsnRelocatorCheck.pas` | `TRelocationChecker` (one relocation, any number of copies), `CheckRelocationEverywhere` (a relocation at every test address and one step outside its range), `TRelocationDifferential` (every instruction and every line run of analysed routines) |

Both depend on `ZydisApi` and the machine-mode type of `Disassembler`; the
differential also on `RoutineAnalysis`. Neither loads Zydis: the one-shot load
latch (`docs/TRAPS.md`) belongs to whoever owns the DLL path, and without the
decoder every run is refused. Neither allocates memory in a target nor writes
to one.

### Two steps

The size of a copy never depends on where it goes, so a caller prepares,
learns the size and the range, allocates, and emits:

- `PrepareRelocation(Mode, A, Bytes, Count, Options)` decodes the run with
  `ZydisDecodeDetail`, decides per instruction how it is copied or why it
  cannot be, lays out a template whose address-dependent fields are zero, lists
  those fields (`Fixups`: offset, the end of the instruction they are relative
  to, the absolute target), and computes `Range`.
- `TRelocation.Emit(B)` copies the template and fills each field with
  `target - (B + NextOffset)`; an address outside `Range` is refused (and a
  field that would not fit inside it raises: that would be a defect of the
  unit, and a truncated field a silent wrong jump).

### How an instruction is copied

| original | copy | `TRelocHow` |
|---|---|---|
| anything that depends on no address | byte for byte | `rhVerbatim` |
| a RIP-relative operand (x64) | byte for byte, the 32-bit displacement at the offset the decoder reports rewritten to the same absolute address (an immediate behind it stays) | `rhRipRelative` |
| `jmp rel32`, `jcc rel32` | the same prefixes and opcode, a new rel32 to the same target | `rhBranchRel32` |
| `jmp rel8` | prefixes, `E9 rel32` | `rhJumpWidened` |
| `jcc rel8` (`70+cc`) | prefixes, `0F 80+cc rel32` | `rhJccWidened` |
| `loop`, `loope`, `loopne`, `jrcxz` / `jecxz` | the same instruction with rel8 2 (to the long jump), `EB 05` (not taken: over it), `E9 rel32` to the target | `rhBranchExpanded` |
| a call, with `rcpAsJump` and the call the whole run | `E8` → `E9` to the same target; `FF /2` → `FF /4` with the same operand (re-based when RIP-relative) | `rhCallAsJump` |

A short branch is widened ALWAYS, also where its rel8 would still reach: a copy
whose size depended on its address could not be allocated before it was laid
out. The expansion touches no register and no flag the original did not. The
prefixes in front of a branch (segment / branch hints, `bnd`, REX) are kept in
front of the new form. Absolute operands are never touched: an x86 jump table,
`push offset`, a `mov` from a global, a far jump stay as they are.

When control can run off the end of the run -- its last instruction is not an
unconditional jump, a return, `hlt` / `ud2`, or a call copied as a jump -- the
copy ends with the **continuation**, `jmp rel32` to the first address after
the run (`HasContinuation`, `ContinuationOffset`). So a copy is complete code:
a caller puts its payload IN FRONT of it and nothing behind it.

A branch from the run to the run's first byte is kept: in a trampoline that is
the patch, and entering it again is entering the line again (the payload counts
it, as a `$CC` there would have trapped).

### Calls

A call is refused by default (`rcpRefuse`, `rrCall`): the plan never displaces
a call, because the copy would push an address of the trampoline as the return
address ("Calls are never displaced"). With `rcpAsJump` the run must be exactly
one call, and the copy is the jump that completes a call **retargeted in
place**: the call at the site still pushes the original return address and
then lands in the trampoline, which counts and jumps on. Refused as a jump
(`rrCallNotConvertible`): a call that is not the whole run, a far call
(`FF /3`, `9A`), and an operand read through the stack pointer (`call
[rsp+8]`, `call rsp`), which the retargeted call has already moved by a slot.
A copy that calls is never produced, and the check refuses one.

### What is refused, and why

| `TRelocRefusal` | when | why |
|---|---|---|
| `rrDecoderUnavailable` | Zydis not loaded | nothing can be decoded |
| `rrEmptyRun` | no bytes | -- |
| `rrNotWholeInstructions` | bytes that do not decode, or an instruction cut by the end of the run | the run must be whole instructions |
| `rrCall` | a call, default policy | the return address would be the trampoline's |
| `rrCallNotConvertible` | as above | the jump would not complete the call exactly |
| `rrTrap` | `int3`, `int n`, `into`, `int1` | the exception names the instruction's own address on every execution, and a debugger answers an `int3` at an address it does not know as a foreign breakpoint |
| `rrBranchIntoRun` | a relative branch strictly inside the run | those bytes are overwritten by the patch |
| `rrReferenceIntoRun` | a RIP-relative or absolute memory operand anywhere in the run, an address-sized immediate strictly inside it | the program would read the patch, or later jump into overwritten bytes |
| `rrBranchOperandSize` | `66` on a relative branch or call | 32-bit code truncates the target to 16 bits; on 64-bit code the vendors disagree |
| `rrAddressSizeOverride` | `67` on a RIP-relative operand or a relative branch | the address is formed in 32 bits, which the decoder's target does not model (on `loop`/`jrcxz` it selects the counter; not supported, never seen in compiled code) |
| `rrUnsupportedRelative` | `xbegin`, a relative branch of a shape the unit does not know | no re-encoding |
| `rrOutOfReach` | `Emit` at an address outside `Range`; or `Range` empty | a rel32 field would not reach |

### Where a copy may stand

`Range` is one interval. On x64 it is the addresses `B` such that every field of
the copy reaches its target (RIP-relative targets, branch targets, the
continuation), a rel32 field that ends at `SiteJumpEnd` reaches `B` (the patch
jump at the site: the run's address plus five for a displaced run, the end of
the call for a call retargeted in place), and the copy ends inside the address
space. The arithmetic does not wrap: an operand that reaches its address only
by wrapping under zero is refused (no compiled code does that). On x86 a rel32
wraps at 4 GB and reaches everything: the range is every address at which the
copy ends below 4 GB.

`Range` says nothing about what the caller puts in front of the copy. For a
payload of N bytes: `RequireReach(-N + k, Target)` for a field of the payload
that ends k bytes into it, `RequireReachedFrom(SiteJumpEnd, -N)` for the patch
jump to the payload's first byte, and `Shifted(-N)` for the range of the
trampoline's start. `Intersect` combines it with what an allocator can offer.

### What a relocation reports beside the bytes

- `Instructions`: per original instruction its offset and length in the run
  and in the copy, how it was copied, its kind. `InstructionAt(CopyOffset)`.
- `Exits`: every way out of the copy, in order -- a direct jump, the taken side
  of a conditional, an indirect or far jump, a return, `hlt`/`ud2`, a call as a
  jump, the continuation -- with the absolute target when there is one.
- `Positions`: every instruction boundary of the copy and the state of the
  program it stands for (`PositionAt`). At the first byte of an instruction's
  copy that is the instruction's own address (`AtInstructionStart`); inside an
  expansion, past the branch, it is the next instruction (not taken) or the
  target (taken); at the continuation, the first address after the run. A call
  copied as a jump carries `StackAdjust` (4 or 8): the call retargeted in place
  has already pushed its return address, which the original call pushes again,
  so a thread sent back there must have it popped. This is what the fault
  redirect and the stepper of increment 10 read.

### The check

`TRelocationChecker.Prepare` decodes the run again, apart from the relocator,
and `Check(B, Code)` decodes the copy from its first byte to its last at `B`.
Each original instruction must reappear as the same text (Zydis prints a
relative branch and a RIP-relative operand as the absolute address it
designates, computed by its formatter from the runtime address -- not by the
arithmetic of `ZydisApi` the relocator used -- and prints `jmp rel8` and
`rel32`, and the two forms of each `jcc`, alike), with the same branch target,
memory target and kind, and the same bytes outside the displacement (all
bytes for a verbatim copy, the prefixes for a branch). A call asked for as a
jump must be the original's text with `jmp` for `call`; a `loop` / `jrcxz` must
be the three-instruction expansion; the continuation must be there exactly when
the run lets control through. The shape is recognised from the ORIGINAL, never
from the relocator's claim. The map, the exits and the positions are derived
again from the two decodes and compared. `CheckWithoutRange` is the same
without consulting `Range`: a copy forced one step outside the range must
still fail it, which shows the range exact and not merely safe.

The check costs a few microseconds per copy: cheap enough to run on every
trampoline before it is installed.

### The differential

`TRelocationDifferential.AddRoutine` relocates every proven instruction of an
analysed routine as a run of one, every call a second time as a jump, and at
every confirmed line record the run a five-byte patch there would displace,
and checks each at the addresses of `RelocTestAddresses` (both ends of the
range -- on x64 two gigabytes from a target --, `A + $20`, `A ± $10000` and the
middle on x64; `A + $20`, half the 4 GB space away and `$10000` on x86) and one
step outside the range. It also counts the line runs that points 1, 2, 3 and 6
of the jump rule admit and that hold no call: the runs a jump patch would
really displace. `DevTools\RelocationSweep` runs it over a whole binary.

Measured (2026-11-28, Delphi 12 Athens, compiler 36.0; failures 0 everywhere):

| module | instructions relocated / tried | line runs relocated / tried | admitted runs relocated | copies checked | time |
|---|---|---|---|---|---|
| `AnalysisSample`, `TestTarget`, `TestPackage` (the suite) | x64 11 528 / 13 150, x86 14 536 / 16 188 | x64 1 816 / 2 053, x86 1 715 / 1 969 | all | x64 89 796, x86 89 515 | 0.3 s per bitness |
| `Hydra2SingleEXE.exe` x64, 620 MB | 18 790 543 / 21 568 704 | 2 609 368 / 2 869 362 | 1 858 786 / 1 858 786 | 145 068 426 | 339 s |
| `Hydra2SingleEXE.exe` x86, 530 MB | 16 603 071 / 18 934 941 | 2 348 894 / 2 606 790 | 2 224 322 / 2 224 322 | 106 419 050 | 236 s |

Every refused single instruction is a call (by design), except on the x86
image four traps and one `67`-prefixed branch; every refused line run holds a
call, except 145 / 138 with a branch strictly into the run (which rule 3 does
not admit either) and on x86 twelve with a trap and one with the `67` prefix.
Of the runs the jump rule admits, every one is relocated. Calls copied as
jumps: all but one on x64 and 20 on x86 (`DevTools\README.md` has the
breakdown and the examples). Every address one step outside a range was
refused, and every copy forced there failed the check.

### Limits

- The run must be the program's own bytes. Reading them through the patch map
  (never the live bytes, which may hold `$CC`s) is the caller's job.
- `66` / `67` on a branch, `xbegin`, and a wrapping RIP-relative operand are
  refused rather than modelled; none occurs in the binaries measured.
- The decoder is the oracle: an instruction whose meaning depends on its
  address in a way the decoder's text does not show would pass the check.
  None is known in user-mode code beyond the ones refused. Increment 10's
  equivalence test (a fixture run with a counting probe on every line) is the
  dynamic oracle.

## Counting probes

`docs/PROFILER_COVERAGE_PLAN.md`, increment 10. A counting probe survives its own
hit: the code it overwrites runs in a TRAMPOLINE, and the trampoline counts.
The one-shot probes ("Code patches") stay as they are; the counting ones are
the second table of the map of patched bytes.

| unit | what |
|---|---|
| `CountingProbeForms.pas` | `ChooseCountingForm` (which form a confirmed record gets, from the routine analysis and the program's bytes, for a file or a live module alike), the public types, and `ICountingPatchTarget` (GUID `...7315`): the engine's entry points |
| `CountingPatches.pas` | `TCountingPatchTable`: sites, pools, trampolines, counters, install / withdraw, the overlay, the address map |
| `LiveCodeAnalysis.pas` | `CountingProbePlans`: the form of every confirmed record of a module (the records `ConfirmedLineRecords` returns) |
| `LineProbes.pas` | `TLineProbeRequest.Counting`: a standing request armed at the same moments as one-shots ("When a module's probes go in"); `TLineProbeHost.Counts` |
| `WinDebuggerBase.pas` | memory near a module, the live state at a write, and the hooks below |

Its user is the coverage collector ("Coverage collector", stage 2, increment
11): a counting site on every record a form fits, a one-shot on the rest.
`ICountingPatchTarget` is an interface of its own, not more methods on
`ICodePatchTarget`: that one has a recording fake in the tests, and the
counting types would make the two units depend on each other. The operations
of a collection on its probes (`ClearProbeHits`, `RearmFiredProbes`,
`PauseProbes`, `ResumeProbes` of `ICodePatchTarget`) reach the counting probes
as well: below, "Counts".

### The forms as built

A SITE is where the patch goes, inside the line's first straight-line block
(it runs once per entry into the line); its SPAN the program's bytes the patch
takes over. The patch writes five bytes (or the length of a call through
memory); the rest of a displaced span keeps its bytes.

| form | written at the site | trampoline at T | where |
|---|---|---|---|
| retargeted call, direct | `E8` kept, rel32 → T | payload, `jmp callee` | the call that ends the block (the analysis proved it) |
| retargeted call, through memory (5+ bytes) | `90`... `E8 rel32` → T, ending where the call ended | payload, `jmp` through the same operand (re-based when RIP-relative) | the same; refused when the operand is read through the stack pointer |
| jump | `E9 rel32` → T | payload, displaced run re-based, `jmp S + n` | jump rule points 1-4 and 6 (point 5 at the write) |
| call form (x64) | `E8 rel32` → T | `mov dword [rsp], lo(T+16)`, `mov dword [rsp+4], hi(T+16)`, `ret`; payload; displaced run; `jmp S + n` | points 1-5: a site where the system unwinder reads |
| entered by `$CC` (only with exact counts) | `CC` on the line record | the instruction re-based, `jmp S + n`; none when the relocator refuses it (a call): stepped in place | a confirmed record no form above fits |

The payload, the same for every form: x64 `9C | F0 48 FF 05 d32 | 9D`
(`pushfq; lock inc qword [rip+counter]; popfq`, 10 bytes); x86
`9C | F0 83 05 c32 01 | F0 83 15 c32+4 00 | 9D` (`pushfd; lock add dword
[c], 1; lock adc dword [c+4], 0; popfd`, 18 bytes: a 64-bit counter, each half
atomic, the carry added by the thread that made it). The flags are always
saved: nothing proves them dead. Nothing is kept below the stack pointer: a
thread the debugger hijacks inside the payload (a synthetic call) pushes below
the saved flags and comes back to them.

**The choice** (`ChooseCountingForm`), cheapest first: the call that ends the
block, retargeted (direct: a plain `E8`; through memory: five bytes or more
and accepted by the relocator as a jump); else, in a routine analysed
completely, the first site of the block, the line start first, whose span --
the shortest run of proven whole instructions of five bytes or more, inside
the routine -- has no barrier, line start or table strictly inside, no call,
every instruction relocatable, and on x64 no instruction in the window of a
return address: a jump there; else the first such site barred only by rule 6:
the call form (x64). A routine whose entry only a MAP names (x86 anonymous
methods) gets no patch form: a multi-byte patch is not written on a decode
that may have started in data. A record no patch fits gets `cfNone` and the
reason; which fallback it deserves (a one-shot, nothing) is the caller's
decision -- unless the request allows the `$CC`-entered form
(`TCountingFormOptions.AllowEntered`, a collection with exact counts): then
every confirmed record no patch fits gets it (`ChooseEnteredForm`), the
MAP-only ones included, since a `$CC` displaces nothing a decode from data
could have misplaced (a one-shot goes there too).

Measured (`DevTools\LineProbeCost -file -counting`, shares of the confirmed
records):

| image | retargeted call | jump | call form | none |
|---|---|---|---|---|
| `TestTarget.exe` x64 (1 894) | 39.7 % | 50.5 % | 6.8 % | 3.1 % |
| `TestTarget.exe` x86 (1 928) | 33.8 % | 57.5 % | -- | 8.7 % |
| `CountingSample.exe` x64 (298) | 35.9 % | 46.0 % | 6.7 % | 11.4 % |
| `CountingSample.exe` x86 (288) | 34.4 % | 49.7 % | -- | 16.0 % |
| `Hydra2SingleEXE.exe` x64 (2 876 724, 5.8 s) | 45.8 % | 44.7 % | 5.5 % | 3.9 % |
| `Hydra2SingleEXE.exe` x86 (2 753 921, 5.0 s) | 40.7 % | 49.2 % | -- | 10.1 % |

The share left without a form is the one increment 0 measured (3.9 % and
10.1 % on the large images, 3.1 % / 8.8 % on `TestTarget`); retargeting is
preferred over a jump that would also fit, which moves a few points from the
jump column to the retargeted one. Without a form, large x64 image: 101 481
a barrier in every candidate span, 7 360 too short, 2 898 a call in every
span, 24 incomplete routines; x86: 147 044 too short, 124 405 a barrier,
6 063 a call, 545 incomplete.

### The `$CC`-entered form

Increment 11; only for a collection with exact counts, on the records no
patch fits. The site is one `$CC` on the line record, owned by the counting
table like any span (`Written` 1, `Patch[0] = $CC`, `Span` the instruction's
length): installed, withdrawn, compared, overlaid and dropped at an unload as
every site is. The count is the debugger's own (`LastCount`, no counter in the
target). At install the instruction is relocated alone: when the relocator
takes it, its copy and a jump back to the next instruction are the site's
trampoline; when it refuses (a call: calls are never displaced; anything else
it refuses), or no pool is in reach, or the copy fails its check, the site has
no trampoline and is stepped in place.

| the trap | what happens |
|---|---|
| a thread executes the `$CC` (`ConsumeEnteredTrap`, ahead of the breakpoint list, after the one-shot hook) | counted; with a copy the thread is sent there (`SetRIP`, one debug event); without one the program's byte goes back (`TakeEnteredByteAway`, compared first), the thread is rewound and runs the instruction under a pending re-arm with `EnteredCounted` set (the hold keeps the other threads off the line, a `rep` is run past, an exception or the thread's exit completes it), and `RearmInt3At` writes the `$CC` back (`PutEnteredByteBack`, compared first): two debug events |
| a breakpoint record planted on the site | the breakpoint is on top, as on every counting site: it saved the patch's first byte (`PlantInt3` forces `$CC` even while a pass in place has the byte away), its hit is its own and nothing is counted; when the thread runs on, the re-arm single step executes the site's `$CC` and the pass is counted then. Both owners get every pass, one debug event apart |
| a thread counted for this pass traps on the address again before its single step (the byte planted again under it: another owner's re-arm, a breakpoint) | not a second pass: the records there are suspended, the byte goes away again and the thread runs on (this precedes the breakpoint-on-top rule: deferring to the breakpoint there looped for ever) |
| a trap from a site that is no longer installed (taken away while the trap was queued) | counted, rewound (`EnteredLateTrap`); `HeldAnInt3OfOurs` answers for every entered site, so the detach's drain rewinds such a thread too |
| inside a synthetic call | the calling thread's pass is not counted (it is the debugger's own doing); another thread's is. With a copy either goes there; in place the calling thread goes through the call's own skips, another thread through a pending re-arm, as breakpoints do in the pump |
| a step in flight on the thread | counted; the copy is stepped through like any trampoline (`StepOnThroughTrampoline`), the pass in place lands through the re-arm and is judged as the step's |

The trap flag survives the breakpoint trap, so a thread that owes a re-arm, or
is being stepped, makes its single step after the copied instruction.

### Memory near a module

A POOL is one reservation of 256 KB: 192 KB of trampolines (execute-read,
written through the code writer, which makes the pages writable for the
write and gives the protection back) and 64 KB of counters (read-write, 8192
of 8 bytes). On x64 it is taken from the free region nearest the module,
below it first, then above (`TWinDebugger.AllocNear`, `VirtualQueryEx`
region by region), inside `[module end - 2 GB, module base + 2 GB]`: every
site of the module reaches it and it reaches every target of the module.
Each site's own relocation range is checked as well (a copy may name a target
in another module); a site no pool serves is refused (`csrNoMemoryInReach`).
On x86 the system chooses, below 4 GB. Pools and trampolines are never freed
while the process lives (a thread or a hooking library may still pass through
one after its site went away); a pool is forgotten with the process.

### Install and withdraw

`ArmCountingProbes` refuses as a whole without a process, without a module
at the base, and for a process attached with killOnDetach false unless the
request accepts it (the same rule as one-shots, although a debugger that dies
leaves working code behind here: trampolines are complete). The threads are
held unless the process is stopped. Per site, against the live process:

- the program's bytes of the span (`ReadCodeMemoryAt`: breakpoints and probes
  taken out), and the raw bytes: equal, except that a planted breakpoint may
  hold the site's first byte (anything else of ours in the span -- a one-shot
  probe -- refuses the site: `csrNotTheProgramsBytes`);
- rule 5: no breakpoint strictly inside the span (`csrBreakpointInSpan`); no
  thread strictly inside it, and none one byte past a byte of ours at its end
  (its trap would rewind it into the patch) (`csrThreadInSpan`);
- the relocation prepared again from those bytes, a pool in reach, the copy
  emitted, and checked by the decoder (`TRelocationChecker`) before anything
  is written (`csrCheckFailed` would be a defect of the relocator).

The trampolines are written first, in one write per pool, then the sites in
runs (nearby sites inside one region: one read, one write). A run that fails
is reconciled site by site from what the target holds: the patch whole is
installed, the program's bytes are not, anything else is put back -- a
half-written jump never stays.

Withdrawing compares every span with the patch before it gives the
program's bytes back, per span; a span that is not wholly the patch any more
is left alone and lost. A thread standing inside the written bytes (only
possible after the nops of a retargeted call through memory) is moved to the
site -- once the span is known to be still ours, never before: bytes the
program wrote there are its own, and so is a thread inside them (review of
increment 10; `Withdraw_MovesAThreadOnlyOutOfASpanThatIsStillOurs`, control:
the move before the compare moves both threads). The counter stays readable
after a withdraw.

**Withdrawn sites that come back.** A site withdrawn with its collection
(`DisarmCountingProbes`: `profile_stop`, the end of a collection that leaves
the program running, a detach) is marked reusable, and the next request for
its mapping installs it again in place -- its own trampoline and counter --
when the program's bytes there are still the ones it saved and rule 5 holds.
Without that a second collection in the same process found every record's
site taken (`csrBadSite`) and fell back to one-shots. A site withdrawn for a
reason -- a fault sent back, a breakpoint inside its span, a memory write over
it -- or lost never comes back in its mapping: a displaced instruction that
faulted would fault again in the copy at every pass (a debug event and a
withdraw each), the breakpoint may still be there, and written bytes need a
new analysis. Its count stops there and is reported as a lower bound
(`TCountingProbeCount.Exact` False: `N+`). A pause and a clear withdraw
nothing: the counters go on and the counts are corrected (below).

**One-shots never inside a span** (review of increment 10).
`ArmOneShotProbes` refuses an address an installed site's span holds
(`TCodePatchArmOutcome.InsideCountingSpan`): on the site it would overwrite the
patch's first byte, further in it would sit in bytes that do not run while
the patch is in. `OneShots_AreNeverArmedInsideACountingSpan`; control: without
the guard the one-shots land in the spans and both bitnesses die with
`$C0000005`.

### Breakpoints over counting sites

| situation | what happens |
|---|---|
| a breakpoint planted on a site | it saves the RAW byte, the patch's first byte (`E9`, `E8`, `90`); its hit stops at the site, `SuspendInt3At` writes the patch byte back, and the re-arm single step runs the patch: it lands in the trampoline, which a step in flight steps through (below) |
| a site installed under a planted breakpoint | the `$CC` stays; bytes 1.. of the patch are written; every planted record there takes the patch's first byte as its saved byte |
| a breakpoint planted inside a span (not on its first byte) | the site is taken away first (`PlantInt3`), then the breakpoint plants as anywhere |
| a site withdrawn under a breakpoint | the `$CC` stays, bytes 1.. go back, the records take the program's first byte |
| readers | `OverlayProgramBytes`: one-shots, then breakpoints (a site's breakpoint gives back the patch byte), then the counting spans; `ReadProcessMemoryAt` the same with a breakpoint's `$CC` on a site left visible, as everywhere in that reader |
| a memory write over a span | the site is taken away first (`WriteMemoryAt`, `WriteMemoryPartial`): a write into a displaced instruction would otherwise never run |

### What never shows a trampoline address

| where | what |
|---|---|
| a first-chance fault in a trampoline (main loop, first thing in `HandleException`; the pump of a synthetic call, other threads) | `RedirectTrampolineFault`: the site is taken away, the thread put at the program's address of the faulting instruction (for the head and the payload: the site) with the stack pointer the program had there (the relocator's `StackAdjust` for a call copied as a jump, plus what the head pushed) and, inside a payload, the program's flags from the stack (on x86 the `lock add` has changed the register by the time the `lock adc` faults), continued with `DBG_CONTINUE`; the instruction faults again where the program's tables expect it. A guard page fault happens once (the system takes the guard away as it raises it): the guard is put back on the page first (`GuardPageArmedAgain`), and when that fails the fault is passed on as it stands. Announced once per fault. A site whose bytes are not the program's again is not redirected. A fault of the CALLING thread of a synthetic call ends the call as before (its context goes back to the stop) |
| a stack walk | both `FillStackWalkContext` (x64 and the x86 override) map the seed: PC to the program's address, SP plus the push |
| a stop | frame 0 comes from the mapped seed; the stop address of an attach stop (`ProgramPc`); a step never stops inside (below); a fault never stops inside (above) |
| a data breakpoint report | the address is mapped before it is recorded and reported |
| the sampler | `TStackSampler.PcMapper`, applied before the walk; what a sampler assigns there is the engine's `IStackSampleTarget.SamplePcMapper` (the test rig and `SampleWalkCost` do; no session creates a sampler before increment 13) |
| registers (the user's view: `GetRegisters`, so `get_registers`, DAP Registers, a register in an expression) | the program's state: program counter and stack pointer mapped, and inside a payload the flags read from the stack (`ShowProgramState`). A write of the program counter, the stack pointer or the flags of a thread inside a trampoline, and a jump to a line, are refused (`ControlRegisterWriteRefused`): on a thread that has pushed the flags in a payload it would leave the stack a word short (measured: both bitnesses crash). Every other register is written as always. The engine's own logic reads the machine (`ReadThreadRegisters`, `CurrentRIP`, `CurrentRSP`) |

`MapAddress` keeps, per site, every instruction boundary of the trampoline:
the program's address it stands for, what to add to the stack pointer,
whether it is the first byte of a copied instruction (the copy's positions
come from the relocator, `PositionAt`; the head's are the site with what the
head has pushed), and whether the program's flags are on the stack there
(`MapAddressFully`). It takes the table's lock: any thread may ask. So does
`Overlay`, which walks the modules and marks a site lost when the program
wrote over it, and every change of a site's state (review of increment 10:
the overlay did not, and a reader off the pump thread raced installs and
unloads; `Overlay_TakesTheTablesLock`). The range scans (the overlay, the check
before a memory write) start from the index (`IndexAtOrBefore` of the window
minus the longest span); the write check used to look at every site of every
module (`SitesTouching_GoesThroughTheIndex_...`: 200 sites, at most 4 looked
at for a one-byte write; control: 200).

### Counts

What `CountingProbeCounts` reports per line record is what a collection
records: the counter as last read minus what the last clear took as zero
(`ClearCounts`: every counter's value now; a clear, the start of a
collection), and while paused the value at the start of the pause
(`PauseCounts`); the end of a pause adds what the counters gained during it to
that zero (`ResumeCounts`). The counters in the target are never written: no
lock is needed against the threads that increment them. The `$CC`-entered
form's counts follow the same rule. A count is `Exact` unless one of its
sites stopped counting (withdrawn for a reason, or lost). Counts of mappings
that went are kept by result key, with their exactness, and forgotten by a
clear.

### Stepping

A single step that lands in a trampoline while a step owns the thread is
stepped on until it leaves (`StepOnThroughTrampoline`, in the single-step
path, which a breakpoint's re-arm single step now goes through as well): at
the continuation, at a branch target of the copy, or at the callee of a
retargeted call with the original return address on the stack. No step logic
sees a trampoline address.

A breakpoint on a site saved the patch's first byte, so its re-arm single step
runs the patch and lands in the trampoline; the program's instruction runs a
few steps later, in the copy. No rule is needed for that: the re-arm landing is
judged like any other single step's ("Persistent breakpoint re-arming"), and
stepping on through the copy is what judging it would do -- a copied
instruction past the site's stands for an address inside the span, and a span
has no line start strictly inside it, so a step into or a range step over keeps
stepping there. The first address of the program the thread reaches is judged
exactly as the plain engine judges the landing of the same instruction: the
callee of a retargeted call, or the address after the span. Until the re-arm
landing was judged, a rule (`LandingOfARearmThroughATrampoline`) left that
first program address unjudged to reproduce the old defect; it did not even
manage that when the next line carried a probe too (a step into from a
one-instruction loop line skipped the next line with probes and stopped in the
middle of it without), and it is gone.

Instruction-granularity steps are refused while any counting site is
installed (`StepInstruction`), with the reason.

### Modules, the process, the detach

A module unload drops the mapping's sites without writing, after reading
their counters (the pools are not the module's: the counters are still
there); the counts are kept by (result key, line record), so a package
loaded again is counted afresh and keeps what it had. At the process's exit
the counters are read once more: ReadProcessMemory still works at
`EXIT_PROCESS_DEBUG_EVENT` (measured: the counts of every fixture run are
read there). A clean detach withdraws every site with the threads held, in
the block of `Terminate` that restores breakpoints; a thread standing in a
trampoline then runs on to the program's code. `HeldAByteOfOurs` answers for
every byte a counting site ever owned in the mapping; the detach's search for
threads owing a trap (`ThreadsBehindARestoredByte`) asks only about bytes that
held a `$CC` (a thread at the end of a span owes nothing).

### The hooks

| hook | test | negative control |
|---|---|---|
| fault redirect | `Equivalence_...`, `FaultRedirect_PayloadsThatFault_...` | off: x64 dies with `$C0000005` at the displaced read and at every payload fault; x86 dies at the payload faults and computes the same at the displaced read (no fault sent back) -- increment 1's measurement again |
| step on through a trampoline | `Steps_AcrossCountingSites_...` | off: steps land in trampolines and run free ("no stop"), both bitnesses |
| no rule for a re-arm through a trampoline (the old `LandingOfARearmThroughATrampoline` removed) | `Steps_AcrossCountingSites_...`, every `StepLandingTests` scenario with probes | the old rule put back on top of the judged re-arm landing: probed steps land one line further than plain ones -- x64 `Nested` 172 174 instead of 172 173 174; `StepLandingSample` one-instruction line 78 instead of 77 and loop line 144 instead of 143 (both bitnesses), x86 call line in `Inner` instead of `Outer` |
| stack-walk seed mapping | `ThreadInsideAPayload_...` | off: frame 0 is the trampoline address, the frames differ (x64: none named) |
| breakpoint inside a span takes the site away | `Breakpoint_InsideASpan_...` | off: the `$CC` lands in the jump's rel32; x64 dies with `$C000001D`, x86 computes a wrong sum (exit code 3) |
| a memory write takes the site away | `MemoryWrite_OverASpan_...` | off: the site stays, the program dies (x64 exit 1, x86 `$C0000005`) |
| the counting overlay for readers | `MemoryWrite_OverASpan_...` | off: `ReadCodeMemoryAt` shows the patch |
| detach withdraws | `Detach_WithCountingSites_...` | off: the program still computes the same (a trampoline is complete code), the site does not hold the program's bytes |
| install under a breakpoint gives it the patch's first byte | `Breakpoint_OnASiteOfEachForm_...` | off: the jump and call-form sites with the breakpoint first die or hang (x64 exit 1, x86 still running at the timeout); a retargeted call is unaffected (its first byte is the program's) |
| rule 6 in the choice | `Rule6_JumpsWhereTheUnwinderReads_...` | is itself the control: with rule 6 off the x64 program does not end as alone |
| the program's flags from the stack at a payload fault | `PayloadFault_AfterThePayloadChangedTheFlags_...` | off: the site runs with the register's flags, both bitnesses |
| the guard put back before a guard page fault is sent back | `GuardPageFault_InATrampoline_...` | off: the program sees `guard=2/2` instead of `3/3`, both bitnesses |
| a one-shot refused inside a span | `OneShots_AreNeverArmedInsideACountingSpan` | off: 560 / 614 one-shots in spans, both programs die with `$C0000005` |
| the user's view of a thread in a payload, control writes refused | `ThreadInsideAPayload_RegistersShowTheProgram_...` | off: the view shows the trampoline, the payload's flags, a stack pointer a word short; the write of the program counter is accepted and both programs crash |
| the `$CC`-entered hook, rule "counted already" before "breakpoint on top" | `Entered_BreakpointOnASite_...` | counted at the breakpoint's own trap too: 18 for 9 passes; the site stepped in place loops (2 stops of 7, the program still running at the timeout) |
| the `$CC` written back when a pass in place completes (`RearmInt3At`) | `Entered_LinesNoPatchFits_...` | off: the site stepped in place counts 1 of 7 passes (its byte never comes back) |

### Cost

Without a counting request: one Boolean per breakpoint event, per non-trap
exception, per single step and per read of code; nothing allocated. A
breakpoint that does not stop costs the same per pass before and after
(`DevTools\BreakpointHitCost`, `ProfilerSample -spin 20000`, two rounds each:
x64 151.4 / 143.1 µs before, 151.6 / 152.0 after; x86 194.0 / 176.8 before,
180.2 / 167.5 after).

With a probe on every line: `CountingSample` installs 264 sites (x64) / 242
(x86) in 2.6 ms after 2-9 ms of analysis; 5.3 / 6.6 KB of trampolines.
`PrebuildIdx -verify` over twenty `.rsm` sidecars, built with TD32 and run
under the engine with a counting probe on all of its 2 614 confirmed lines
(1 059 retargeted calls, 1 324 jumps, 76 call forms, 155 without a form):
exit code 0 (nothing mismatched) like the plain run, 2.43 billion passes
counted, 1.56 s -> 6.71 s (median of 3): the atomic increment on counters
two workers share. That is increment 11's overhead question.

Increment 11, the same workload (2 571 confirmed lines: 1 038 retargeted
calls, 1 307 jumps, 76 call forms, 150 without a form; 2.65 billion passes,
median of 3, `DAP_LOG=0`):

| `PrebuildIdx -verify` | no probes | counting probes | per pass |
|---|---|---|---|
| one worker (`-j 1`) | 1.64 s | 7.79 s | 2.3 ns |
| eight workers (`-j 8`) | 1.22 s | 10.97 s | 3.7 ns |
| eight workers, one counter per 64-byte line (experiment, not kept) | 1.23 s | 11.16 s | -- |

The cost with one worker is `pushf` / `lock inc` / `popf` uncontended; with
eight it is the same counters incremented by every worker (true sharing: the
workers run the same parsing lines). Giving every counter a cache line of its
own changed nothing, so false sharing between neighbouring counters is not
the cause, and the stride stays 8 bytes. Per-thread counters would remove the
sharing at the price of a thread-local slot, a register and a counter array
per thread and site, summed at every read; not built. A program whose hot
lines run on many threads at once pays this.

The `$CC`-entered form (`LineProbeCost -live -counting -exact`, median of
5): on `CountingSample` x64 244 616 passes through 45 entered sites cost
10.8 s against 0.09 s counting -- 43.8 µs a pass; x86 162 396 passes through
60 sites, 52.9 µs a pass. Stepped in place a pass is two debug events.
`PrebuildIdx -verify` with exact counts was not run to its end: its lines
without a form include loop lines it passes hundreds of millions of times.

Without a collection the breakpoint path costs the same
(`BreakpointHitCost`, `ProfilerSample -spin 20000`, the engine of `HEAD`
before and the changed one after, two rounds each): x64 151.0 / 153.8 µs
before, 152.3 / 153.1 after; x86 201.6 / 172.1 before, 178.4 / 180.8 after.

### Limits

- The `$CC`-entered form costs a debug event per pass (two in place): on a
  line in a hot loop it dominates the run ("Cost").
- The flags are always saved: no liveness proof.
- A site withdrawn for a reason (a fault, a breakpoint inside the span, a
  memory write) does not come back in its mapping; its line reads `N+` from
  then on, with exact counts too. A displaced instruction that faults is the
  common case (`NilRead` in the fixture).
- The call form is refused in a process with hardware shadow stacks
  (`GetProcessMitigationPolicy`); not tested.
- A hooking library that copies a routine's first bytes copies a patch's
  jump or call: it relocates it (works, through our trampoline for good) or
  copies it verbatim (breaks, as increment 1 measured).

## Results store

`docs/PROFILER_COVERAGE_PLAN.md`, increment 6. Where the results of a collection
live: one SQLite database per session, in a session directory. It is the
interchange format between front ends (a finished collection is read from the
file, never from the process that produced it), and several runs of several
executables, written by different server processes, append to one database.

| unit | what |
|---|---|
| `SqliteApi.pas` | the binding to `winsqlite3.dll`; `TSqliteDatabase`, `TSqliteStatement` |
| `ProfileStore.pas` | `TProfileStore`: schema, runs, module registration, hits, the reference, summaries, queries |
| `ProfileSessions.pas` | `TProfileSessionRegistry`: the sessions root, ids, names, the default session, archives, delete |
| `ProfileReference.pas` | `TReferenceBinary`, `AddReferenceToStore`: the coverage reference read from built binaries |

Written by the coverage collector and read by the report text
(`CoverageReport.pas`) behind the MCP query tools: "Coverage collector" below.
The tests (`TEST_CATALOG.md`, "AG", "AH") and `DevTools\ProfileStoreProbe` are
its other users.

### SQLite from Windows

- `winsqlite3.dll` is loaded at first use, once per process, from the system
  directory only (`LOAD_LIBRARY_SEARCH_SYSTEM32`). A missing library, a missing
  export or a version older than 3.8.2 makes `SqliteAvailable` answer False with
  the reason; opening a database then raises `ESqliteUnavailable` carrying it.
  Nothing is raised at load time and nothing else of the engine depends on it.
  `SqliteProbeLibrary` checks another DLL without touching the binding.
- **x86: `stdcall`.** Measured on the SysWOW64 copy (3.53.4): `sqlite3_close`,
  `sqlite3_close_v2`, `sqlite3_finalize`, `sqlite3_reset` and `sqlite3_errcode`
  return with their one pushed argument removed by the callee. The
  `sqlite3.dll` that sqlite.org ships is `cdecl` on x86, so shipping it beside
  the server (assumption 11's fallback) means changing every declaration. On x64
  there is one convention. The binding is only exercised on x64: the runner,
  the adapter and the MCP server are 64-bit programs.
- Text crosses as UTF-8, integers as 64-bit; blobs and NULL are bound; named
  parameters are looked up once per statement. The SQL avoids what an old
  library refuses: no UPSERT (3.24), window functions, row values, `RETURNING`,
  `VACUUM INTO`. The tests use `pragma_table_info` (3.16), the store does not.

### The schema

`schema_info.version` is the version of the schema **shared** with the reference
profiler (`net-android-debugger-profiler`, `ResultSchema.cs`): 4. The native
tables have their own version in `native_schema_info` (same three columns): 1.
A database with either version newer than the build is refused, naming both
versions; a database without `native_schema_info` (one the reference profiler
wrote) is refused as "not written by this debugger". An older native version is
to be upgraded in place by migration steps when opened for writing; version 1
is the first, so none exist, and such a file is refused for writing.

Shared, created with the reference's DDL character for character (columns,
types, defaults, indexes; pinned by
`SharedTables_MatchTheReferenceProfilersDdl_ColumnByColumn`): `schema_info`,
`session`, `segment`, `method`, `thread`, `sample_stat`, `sample_tree`,
`sample_edge`, `timing_stat`, `timing_tree`. Not created: `type`,
`alloc_by_type`, `alloc_by_site`, `heap_snapshot`, `heap_by_type` (a managed
heap). Native:

| table | rows |
|---|---|
| `native_schema_info` | the native version |
| `run` | one per execution that added results: program, arguments, start, end, state, exit code, server pid, machine, stops, synthetic calls |
| `module` | one per module identity: name, path, file size, image size, time stamp, bitness, formats, `is_reference`, `is_measured`, records, unmatched hits |
| `run_module` | which modules each run measured |
| `source_file` | one per source identity: name, recorded and resolved path, SHA-256, line count, modification time, `in_scope`, `conflict_of` |
| `routine_lines` | the lines of each routine of each file as first recorded: what tells two files of one key apart |
| `method_identity` | what makes code-map routines one `method` row, and its `source_file` id |
| `module_line` | per module and (file, line, method): records, records that ran |
| `coverage_hit` | per (module, RVA): hits, exact, and the run's last write (idempotence) |
| `coverage_line` | per (file, line, method): records, records that ran, hits, exact, `from_reference`, `from_measured` |
| `coverage_method`, `coverage_file` | lines, lines covered; calls (routine); routines, routines covered (file) |
| `reference` | the binaries that fix the total: path, module, size, time stamp, format, when read, lines, stale files |
| `notice` | what was noticed instead of used silently, one per kind, module and file |
| `sample_line`, `line_stat` | per (file, line, method): samples (written by a sampling collection, "Sampling profiler"), and line-level time (empty until its increment) |

A sampling session writes the shared `thread`, `sample_stat`, `sample_tree`
and `sample_edge` as the reference does (one tree root per thread, method
-1), `session.mode = 'Sampling'` as the reference spells it, and `method` rows
through the same identity as coverage's (`RegisterSampledModule`: a module's
sampled records register their files and routines and write no coverage
line); routines known without a source line (an export, `(no symbols)`) get a
`method_identity` of their own (`EnsureMethod`, keyed by module, unit, name
and start).

What sharing forced:

- **Two version numbers.** The shared `version` must say 4 for the viewer to
  read `method.source_file` (it checks `>= 4`), so the native schema cannot use
  it.
- **`method` is one row per routine by SOURCE identity** (unit, name, source
  file, first line), so that the same routine in a package and in an executable
  is one routine. Its `module` and `runtime_method_id` (module-relative RVA)
  name the module it was first seen in, the reference first when there is one;
  the other instances are in `module_line`. `method.source_file` is text (the
  resolved path, else the name): the link to `source_file` is native
  (`method_identity`). `signature` is empty (TD32 names carry no signature on
  x64 and a mangled one inside the name on x86); `token` and `is_wait_frame` are 0.
- **`session`** holds one row for a session that may span many runs:
  `package` is the program's file name at creation, `mode` is `Coverage`,
  `spec_json` the collection's specification; `device_serial`, `trace_file`,
  `total_samples`, `samples_with_stack` and `duration_ms` stay NULL. The runs are
  the native `run` table.
- **The viewer knows no `Coverage` mode**: it opens a store database, reads the
  session, segments, methods and their sources, and lists the sessions root and
  archives (`ReferenceViewer_ReadsAStoreDatabase_WithItsOwnCode`), and has no
  report for it.

**The rollback journal, not WAL.** The reference viewer's SQLite (FireDAC,
`OpenMode=ReadOnly`) fails with "disk I/O error" on a WAL database whose `-shm`
file is gone, which it is as soon as the last writer closes it; the same file in
rollback mode opens. The reference profiler's own databases are rollback-journal
too: its `PRAGMA journal_mode = WAL` runs inside a transaction, where SQLite
ignores it (`docs/TRAPS.md`). A connection has a busy timeout of 60 s and 32 MB
of page cache; every write is one `BEGIN IMMEDIATE` transaction.

### Source identity

The plan's key ("the path the debug information recorded, otherwise unit and
file name, plus a hash") does not separate two files of one name in practice:
TD32 and JDBG record names only, two `Unit1.pas` are both unit `Unit1`, and a
resolver that finds the first file of a name gives both the same path and so the
same hash. Built instead:

1. The **key** is the resolved path, normalised (`TProfileScope.NormalizedAbsolutePath`),
   when the file was found; the recorded path when it is absolute; otherwise
   the file name alone (`name:unit1.pas`). The unit is not in it: a generic's
   file is referenced from every instantiating unit.
2. A file registered under a key the session has is **checked by its line
   tables**. A routine name (unit and routine) the two have in common AGREES
   when one of the session's line lists of that routine equals one of the new
   module's (lists, so that overloads and linker-dropped routines do not
   contradict), and DISAGREES otherwise. More agreements than disagreements is
   the same file; the routines that differ are named in a
   `routine-lines-differ` notice and each module's hits stay on the lines it
   recorded. Otherwise it is another file, or the source changed above the
   routines between the builds: the new file gets a row of its own, `key#2`,
   `conflict_of` pointing at the first, and an `identity-conflict` notice names
   the routines and both line lists. A file known by name only must in
   addition share at least one routine. Each candidate row of the key is tried
   in order. The majority, rather than "any disagreement splits", is measured:
   `TestSubject.bpl` for x64 and for x86 disagree on one routine of
   `TestTargetCore.pas` (`RunDeepNestedRaise`, a record on line 971 only on
   x86) and one of `TestTargetConflict1.pas` (`TouchSharedAmbiguous1`, a
   record on line 75 only on x64) and agree on all the others; the strict rule
   split both files (negative control of
   `SameUnitsCompiledForBothBitnesses_AreOneFileEach_TheRoutinesThatDifferReported`).
3. The **SHA-256** of the resolved file is kept from the first registration; a
   later module that reads other content on disk, while its line tables agree,
   is merged and noticed (`content-changed`).

Measured: `TestTargetCore.pas` and the thirteen other subject units in
`TestTarget.exe` and `TestSubject.bpl` merge without a conflict or a differing
routine on each bitness (assumption 18), and the x86 and x64 builds merge with
two routines reported. A file whose only common routine differs cannot be
decided by a majority: `TestTarget.dpr`'s main block has a record on line 52
on x86 only, so the x86 and x64 `TestTarget.dpr` are two files of a session
that holds both executables (reported).

### Modules, runs and hits

- **Module identity** = file name, PE `TimeDateStamp`, `SizeOfImage`, file size
  (`TStoreModuleIdentity.Key`; the Delphi linker writes the real build time).
  The path is not part of it: a copied binary is the same module. A **rebuilt**
  module is another module row; its hits are kept by (module, RVA) apart from
  the old build's and meet them only at source lines. If the rebuild moved
  lines, rule 2 above splits the file.
- **Registration** (`RegisterModule`) takes the code map and the records a
  collector armed (module-relative RVAs). It creates the source files, routines
  and lines, records per (module, file, line, method) how many records the line
  has, and returns a `TStoreModule` that maps an RVA to its line row. A second
  registration of the same identity and origin writes only what is new (1.4 s
  for the largest image, against 3.8 s the first time).
- **Hits** (`AddHits`) are written by (module, RVA). Nil counts mean one-shots:
  each record that ran adds 1 per run (a lower bound, "1+"; `hits_exact` 0).
  Counts mean exact counters, cumulative over the run. Either way a write is
  idempotent within a run (`last_run_id`, `last_run_hits`): a collector writes
  everything it has at a snapshot and again at the end, and only the difference
  is added. A counter that went backwards counts as restarted.
- `records` of a line = the most records it has in one module; `records_ran` =
  the most that ran in one module. So a `finally` line's funclet copy counts in
  its own module, and the same line in a package and an executable is not two
  records.
- `calls` of a routine = the hits of its first record.
- An address that is no registered record is counted on the module
  (`unmatched_hits`) and noticed, never attributed.
- `ClearHits` forgets every hit and keeps lines, routines and the reference.
  `ClearRunHits(run, modules)` forgets what ONE run added and lets it add it
  again: for each module the run wrote through, the rows of `coverage_hit`
  whose `last_run_id` is the run give back `last_run_hits` (a row left with
  nothing goes), `module_line.records_ran` is recounted for the lines they
  touch, `coverage_line` loses the same amounts and takes the largest
  `records_ran` of its modules, `coverage_method.calls` loses what the entry
  records added, and the summaries of the routines and files concerned are
  recomputed. With one run in the session it is `ClearHits`. `hits_exact` is
  not restored: a line that was counted inexactly once stays "at least".
- Two processes: every write reads what it needs (the module's known hits)
  inside its `BEGIN IMMEDIATE`, so a second writer waits and then sees the first
  one's rows. `TwoProcessesAppendingToOneSession_LoseNothing` and its negative
  control: without the transaction 1 333 of 1 866 records lost updates.

### Aggregation and queries

`coverage_line`, `coverage_method` and `coverage_file` are maintained at every
write, for the rows the write touched (set-based statements over temporary id
tables; line rows written in primary-key order -- in hash order the same 700 000
updates took 14 s instead of 2.4 s). A line is covered when any of its rows has
hits. Queries: `Totals`, `Summary` (by module, unit, file, class, routine; most
uncovered lines first), `LinesOfFile`, `SourceFiles` / `FindSourceFiles`,
`Runs`, `Notices`, `ReferenceFiles`, `CountOf`; `Database` for a front end's own
read-only SQL. `LastTimings` says where the last write spent its time.

### The reference

`TReferenceBinary.Read` loads a binary's debug information the way a session
loads a module's (embedded TD32, else a fresh `.tds`; a fresh MAP, waited for
until its publics are indexed; JCL data linked in or in a fresh `.jdbg`), runs
`TLiveCodeAnalysis.ConfirmedLineRecords` over the file (the call a collector arms
with), and builds the code map with the resolver. `Select` keeps the confirmed
records in the reference's scope: an include list or a source root as for a
collection -- the records the scope selects inside a routine range AND the
ones it selects outside every range, as the collector asks for them (on x64
the bodies of anonymous methods; left out until increment 8, they were lines
"found only in measured modules" of a session with a scoped reference: 4 of
`ProfilerSample`, 6 769 records of the large image) -- and with neither,
records whose file is the own source of their unit
(file name = unit name) and, when the binary has `PACKAGEINFO`, a unit it
contains. `AddReferenceToStore` reads every binary first and writes afterwards
(`TReferenceOptions.AllOrNothing`: one binary that cannot be measured and
nothing is written, which is what the front ends ask for -- a total that
silently lacks one of its binaries would be read as the project's); for each it calls
`TProfileStore.AddReference`, which registers the binary as a module with
`is_reference` and the lines as `from_reference`, and reports:

- a resolved source file newer than the binary (`source-newer-than-binary`);
- a line record of a unit's own file past the end of that file
  (`line-beyond-end-of-file`; own file only, because generic code carries line
  numbers past the end of the instantiating unit's file);
- a source file not found (`source-not-found`).

They count as stale files in the `reference` row and in the result; the lines
are added anyway. `ReferenceFiles` is the reference set a collection's scope
takes (`TProfileScopeOptions.HasReferenceFiles`). A measured module's line in a
reference file that the reference lacks (a generic only a test instantiates)
joins the total, whether or not it ran (the plan names only the case where it
ran). The reference binary measured itself (a package the tests load) is the
same module identity: its lines become `from_measured` as well. `References`
lists the binaries (one row per path, as read last): what the report header
names the total by (`CoverageReport.CoverageTotalLine`).

A front end reaches it through `TProfilerHost.AddReference` (a stored session,
or a new one created to hold it; needs no debug session) and through
`TProfileSpec.Reference` (read into the session of a run before the run
starts). Either way the scope is the request's include list, else its source
root, else the binary's own units, and the next collection that opens the
session takes `ReferenceFiles` as its scope unless it has an include list
(`TProfilerHost.ScopeOptions`).

### The registry

- Root: `DELPHI_DEBUGGER_SESSIONS_ROOT`, else
  `%LOCALAPPDATA%\DelphiWin64Debugger\sessions`, or one passed to the
  constructor. `CreateSessionAt` / `SessionAt` use a directory of their own.
- Layout, that of the reference profiler (its viewer's `ListSessions` and
  `ListArchives` read it): `<root>\<id>\session.db`, `session.json` (`Id`,
  `Name`, `Mode`, `Package`, `CreatedUtc`, `Product`; written beside and moved
  over), `archives\<name>.db` + `<name>.json`.
- Id: `yyyyMMdd-HHmmss-<name or program>-<mode>`, local time, characters
  outside `[A-Za-z0-9._]` as `_`; creating the directory reserves it, so a
  second process in the same second gets `-2`. The name lives in
  `session.json`; `Rename` changes it, never the id. `Find` takes an id or a
  name only one session has.
- Default session: the one this process created last under that root, else
  the newest directory (ids sort by time).
- Archive: SQLite's backup API, safe while the session is written; it opens
  like a session. Delete: the database first, refused while any process has it
  open, so a session is never left half deleted.

### How the next increments call it

| caller | calls |
|---|---|
| `TCoverageCollector` (increment 7, built) | as planned: `TProfilerHost` does `Registry.CreateSession` and `OpenStore`; the collector `BeginRun`; at each module's arming `TStoreModuleIdentity.FromFile(path)` and `RegisterModule(run, identity, map, RVAs)` -- the map from `TLiveCodeAnalysis.TryGetCodeMap`, the RVAs from `ICodePatchTarget.ArmedProbes` and the hits; at a snapshot and at the end `AddHits(run, module, LineProbes.Hits(name), nil)` and `AddSegment`; `SetRunNote`, `EndRun` with the exit code (none unless the program ended by itself) and the stops; `SetSessionState`. Synthetic calls are not counted: a one-shot they meet is not recorded at all |
| `coverage_summary`, `coverage_uncovered`, `profile_annotate_source`, `profile_report` (7, built: `CoverageReport.pas`) | `Summary`, `FindSourceFiles` + `LinesOfFile`, `RoutineLines` (added: the lines routine by routine, with the state of the LINE), `Totals`, `Notices`, `Runs`, read-only stores |
| `profile_sessions` (7, built), `profile_rename_session`, `profile_delete_session` (8, built: `TProfilerHost.RenameSession` / `DeleteSession`) | `Sessions`, `DefaultSession`, `Find`, `Rename`, `Delete`; a delete is refused for the session of the running collection |
| `appendTo` (8, built: `TProfilerHost.OpenSessionOfTheRun`) | `Find`, `OpenStore`, then the collector's own `BeginRun`: accumulation is not a separate operation. At the end the session row becomes `Ready` only when no other run is `Collecting` under a live server (`TCoverageCollector.OtherRunIsCollecting`) |
| `coverage_reference`, `reference` (8, built: `TProfilerHost.AddReference`, `ReferenceIntoStore`) | `AddReferenceToStore(store, options)` with `AllOrNothing`; `Totals`, `References`; the next collection takes `ReferenceFiles` as its scope |
| `coverage_diff` (8, built: `CoverageReport.CoverageDiffText`) | two read-only stores, `SourceFiles` + `LinesOfFile` per file, matched by `TStoreSourceFile.Identity` |
| `profile_archive`, `profile_archives` (8, built: `TProfilerHost.ArchiveSession`, `CoverageReport.ProfileArchivesText`) | `Archive` (after a snapshot of the running collection), `Archives`; an archive is opened by its path (`TProfilerHost.FindArchive`: its id reads `session@archive`) |
| `profile_clear` (8, built) | `ClearRunHits(run, the run's module registrations)`, `AddSegment('clear')` |
| the command-line tool (step 2) | `CreateSessionAt(dir)` / `SessionAt(dir)` for an explicit directory, the same writes per test executable, `Totals` for the threshold, the queries for the exporters |

### Cost

Measured with `DevTools\ProfileStoreProbe` (`DevTools\README.md`) on the 591 MB
x64 image, scope = its own source tree (5 907 files), database on disk:

| | |
|---|---|
| debug information (TD32 + MAP) / routine analysis / code map | 7.4 s / 4.1 s / 0.5 s |
| records confirmed / in scope | 2 876 724 / 739 631 |
| reference into the store | 6.9 s: 702 473 lines, 101 062 routines, 4 329 files, 45 notices |
| the same module registered as measured, first time / next run | 3.8 s / 1.4 s |
| every record hit, one write / again in the same run / a second run, half | 4.8 s (154 000 records/s) / 0.4 s / 2.2 s |
| database file after all that | 119 MB |

Fixtures: a reference of `TestSubject.bpl` (1 826 records) in 16 ms, its hits
in 8 ms.

Through the MCP server, 2026-11-28 (`coverage_reference` with `name` and the
source tree as `sourceRoot`, the same image; one call): 20.6 s; 2 876 724
records confirmed, 746 400 in scope (the anonymous-method bodies now among
them), 708 617 lines, 40 stale files, a 113 MB database; `coverage_summary` on
that session, 0.9 s. The fixtures' `CoverageAccumApp.exe` (43 records): 45 ms.

### Limits

- `hits_exact` of a line is not restored by a per-run clear.
- A file not resolved and sharing no routine with a file of its name is kept
  apart even when it is the same file: nothing shows that it is.
- A file with one routine in common whose lines differ (a `.dpr` main block
  across bitnesses) is split; a source edited below most of its routines is
  merged, with the routines that moved reported.
- The binding was not run in a 32-bit process.
- The reference viewer has no report for a coverage session.

## Coverage collector

`docs/PROFILER_COVERAGE_PLAN.md`, increments 7 and 8: coverage, stage 1 — which
lines ran — and the whole lifecycle of a collection; increment 11: stage 2,
how often (below, "Stage 2: counts"). The first user of the code map, the
scope, the line probes and the store together, and the first thing above the
session that a front end can call.

### Stage 2: counts

The request a collector makes for a module (`ConsiderLoaded`) is for counting
probes (`TLineProbeRequest.Counting`, `TCountingFormOptions.AllForms`) with a
one-shot on every confirmed record no counting site took
(`OneShotFallback`: no form fits, or the engine refused the site at the
write); `TProfileSpec.ExactCounts` adds the `$CC`-entered form for the
records no patch fits, so that only refused sites keep a one-shot. What a
module's probes are (`Register`) is the one-shots armed, parked or hit plus
every counting site in whatever state and every count kept from a mapping that
went. A write (`WriteHits`) reads the counts and the one-shot hits of each
module (`ReadResults`) and makes two store writes: exact counts, and lower
bounds -- a count that stopped before the end, a one-shot as 1, a one-shot
folded into the count of the same record (a later mapping where its site was
refused). `TProfileStore.AddHits` takes them with `Exact` False; both are
cumulative over the run, and the store adds what is new since the run's last
write, so a snapshot followed by the final write counts once and `appendTo`
sums runs. A snapshot writes nothing while the sum of the counts and the
records that ran are unchanged.

| | one-shot (stage 1, and the fallback) | counting site |
|---|---|---|
| a line's hits | `1+` per run (a lower bound) | the count; `N+` when the site stopped counting |
| pause | a hit parks the probe (byte back, nothing recorded), the resume writes it back | the site stays and counts; the engine leaves out what the counter gained while paused |
| clear | the fired probes are written back, this run's hits forgotten | the counters' values now are the new zero; this run's hits forgotten in the store |
| a second collection in the process | `ClearProbeHits`, fired probes armed again | `ClearCounts`; the sites the first one took away cleanly come back (above) |

`profile_status` gives the forms in the program now (`probeForms`), whether
the collection counts exactly (`exactCounts`) and the passes through
`$CC`-entered sites (`enteredPasses`); `armed` counts the counting sites with
the one-shots.

| unit | what |
|---|---|
| `CoverageCollector.pas` | `TCoverageCollector`: one collection on one-shot probes, through the life of a process |
| `ProfilerHost.pas` | `TProfilerHost`: the profiler of one debug session (`TDebugSession.Profiler`): one collection at a time, the registry of stored sessions, what may start |
| `SourceTreeIndex.pas` | `TSourceTreeIndex`: where the session's source files are, for thousands of names at once |
| `CoverageReport.pas` | the text tables a front end shows, read from a session's database |
| `MCPDebugger\McpProfilerTools.pas`, `McpProfilerToolSchemas.pas` | the MCP front end: argument parsing and transport only (`MCP_SERVER.md`, "Coverage: which lines ran") |

Nothing in `DebuggerCore` speaks JSON to a client, and a front end that is not
the MCP server needs no code from `MCPDebugger\`: the specification of a
collection is a plain record (`TProfileSpec`, `DebugSessionTypes.pas`), a
collection is armed with a launch through `TLaunchOptions.Profile` /
`TAttachOptions.Profile`, started on a live session with
`TDebugSession.StartProfile`, or run unattended with `TDebugSession.RunProfile`,
and every report is a function of a `TProfileStore`.

### One collection per debug session

`TProfilerHost.Start` refuses, in this order: no process to measure; a
collection already running (named, with its session id); a process attached to
with `killOnDetach` false whose request does not carry
`AcceptBreakpointBytesLeftBehind` (`AttachRefusal`; the engine's own refusal,
`ICodePatchTarget.ArmOneShotProbes`, is the backstop behind it and is
translated into the same words); a mode that is not built, a scope that does
not parse, a results store that cannot be used (`ValidateSpec`). Nothing is
created before all of that passed, so a refused request leaves no session on
disk. `TDebugSession.Launch` and `Attach` call `ValidateSpec` (and
`AttachRefusal`) before the process exists: a launch whose measurement cannot
be collected is refused whole.

Then: the stored session of the run (`OpenSessionOfTheRun`: created by
`TProfileSessionRegistry.CreateSession`, `session.spec_json` holding the
specification, or an existing one found for `AppendTo`), its store opened for
writing, the reference read into it when the specification names one, the
scope (`TProfileScope`: the include and exclude lists, else the reference's
files when the session has a reference, else the session's source root), and a
collector. States: `Idle -> Collecting <-> Paused -> Finalizing -> Ready`, or
`Failed`. The finished collection stays readable through the host (`Status`)
until the next one starts -- and a request that is refused leaves it readable:
it is replaced only once the session of the new run is open. Its results are
in its database either way.

**Inert when unused.** The host is created with the session and holds nothing
until a collection starts: no registry, no index, no database. Every hook of
the session is `if FProfiler.Active then ...`, one test of a Boolean
(`Session_WithoutACollection_StoresNothing`).

### What a collector does with a module

A module is **considered** (`TCoverageCollector.Consider`) at the first moment
its code can be analysed:

| moment | who calls |
|---|---|
| the start of the collection, for every module loaded then | `Start` |
| the first module event of the process, for the main executable (it has no load event; a collection armed with the launch met it as "not loaded") | `ModuleLoaded` |
| its load event, before `TLineProbeHost.ModuleLoaded` | `TDebugSession.HandleDllLoaded` |
| its entry point, for a fixed-base image the loader had to move | `HandleModuleRelocated` |
| a retry four times a second from `Pump`, for a module whose debug information was not ready, or that was armed without its second routine provider | `Tick` |

Considering is, in order:

1. **Ruled out before anything is parsed?** `TProfileScope.ModuleMayHoldScope`,
   with the module's unit list from PACKAGEINFO when the scope could rule it
   out by units (an include list of `module:` / `unit:` entries, or an exclude
   list). Under the default scope no module is ruled out, as increment 3 found.
2. **Its debug information, loaded synchronously** and quietly
   (`TModuleSymbolLoader.LoadModuleSymbols(Module, Quiet)`): a collection asks
   about every module that loads, the system's own included, and "No debug
   info for module ..." is for a module somebody needed
   (`ArmedWithTheLaunch_...`; with the notice left on, sixteen system libraries
   were announced at a launch).
3. **Its code map**, from `TLiveCodeAnalysis.TryGetCodeMap` — the map the
   breakpoint path uses, now built with resolved source paths (below). No map:
   the module is `Waiting` when the reason passes by itself, `NotMeasurable`
   otherwise.
4. **The records in scope** (`TProfileScope.Evaluate`), plus the records the
   lists select that lie outside every routine range
   (`TModuleScope.OutsideRoutines`, added for this). The scope does not count
   those as in scope, and the collector does not decide about them either: it
   asks the line probes for them, and the probes go only where the routine
   analysis **confirms** a record. For these it confirms exactly the ones that
   are code — on x64 the body of an anonymous method, whose entry only `.pdata`
   knows — and leaves the ones that point at data. Without this an anonymous
   method was never measured on x64
   (`ArmedWithTheLaunch_...`: "line 259 (mark 29) is not measured").
5. **A request to the line probes** (`TLineProbeHost.Arm`) for the addresses
   not asked for before. A module that came back gets a request with no
   address: that arms the standing request in the new mapping at once.
6. **Registration in the store** (`TProfileStore.RegisterModule`) with the
   records that carry a probe or carried one that fired
   (`ICodePatchTarget.ArmedProbes` and the hits). That set, not "in scope", is
   what the session counts: a confirmed record the engine left out (the
   program's own `int 3`) could never be seen to run. Skipped when the module
   is registered with exactly that many records already.

A request the engine refuses as a whole is about the process, not the module:
the collection fails, and nothing stays armed.

**Results are kept by module name; a mapping is a name and a base.** The loader
maps an image a second time in passing, and the unload of one mapping can
arrive after the load of the next: at a launch of an executable built with
runtime packages, `rtl290.bpl` was reported loaded at its preferred base,
unloaded, loaded there again and loaded where it stays, and a lookup by name
answered with the mapping that was gone ("no readable PE header" — the module
stayed `waiting` for ever). So every event carries the base, an entry follows
one mapping, a mapping that is armed and still there keeps the name, an unload
of another mapping of the name is ignored, and the unload of the entry's own
mapping looks for another that is still there. `FindModuleForProfiler` and
`LookupModuleForLineProbes` both answer with the mapping loaded LAST when no
base is given. Not reproducible on demand, so no test pins it; two different
images of one file name in one process are measured as one module.

### Resolved source paths

The default scope ("every file that resolves under the source root") and the
store's source identity both need `TCodeMapFile.ResolvedPath`, and the live
code map was built without a resolver: the breakpoint path does not need one.
`TSourceResolver` cannot fill it either — a name it does not find costs a walk
of the whole source root, and a code map names every file of a module, the
RTL's included.

`TSourceTreeIndex` lists the directories once per debug session and answers
every name from a dictionary, in the resolver's own order (the source root and
one level below; the executable's directory, its parent and grandparent; each
search path with two levels below; the source root to six levels, skipping
`.git`, `__history` and `__recovery`), so a file is found where a stop would
show it (`SourceTreeIndex_FindsEachFileWhereTheResolverFindsIt` compares the
two name by name). `TLiveCodeAnalysis.PathResolver` is set to it when the first
collection starts; setting it drops the maps built so far (what is known about
relocation stays), and every map built afterwards carries resolved paths.
Without a collection the property is nil and nothing lists a directory.

### Hits, and how a collection ends

Hits are read by module name from the line probes (`TLineProbeHost.Hits`) and
written through the module's registration (`TProfileStore.AddHits`, idempotent
within a run, so every write passes everything).

- **Snapshot** (`TCoverageCollector.Snapshot`): `TProfilerHost.OpenResults`
  calls it when a query names the session of the running collection, so a front
  end always reads the database and still sees a live session. Nothing is
  written when no module has a new hit.
- **The end** (`Finish`), whatever causes it: the probes are taken away first
  when the program goes on (`profile_stop`: `TLineProbeHost.Disarm`, threads
  held), the last hits are written with a `final` segment, the run is closed
  (`EndRun`; an exit code only when the program ended by itself; `run.note`
  says how it ended), the session row becomes `Ready`, and the database is
  closed. A store that cannot be written makes the collection `Failed`, never
  an exception in the debug loop.

| end | hook | hits read from |
|---|---|---|
| the program exits | `HandleTargetExited`, before `OnSessionExited` | the engine, which still answers |
| `StopProfile` | the front end | the engine, after the probes are out |
| detach, terminate, the session object going away | `Detach` / `Terminate`, after the engine restored its bytes and the line probes took the results over | the line probes' kept results |
| the launch fails after the collection was armed | `Launch` / `Attach` | — (the session reads `Failed`) |

A second collection in the same process starts with
`ICodePatchTarget.ClearProbeHits`: the hits of the first are not its own, and
the probes that fired for the first can be armed again
(`ProfileStop_EndsTheCollection_AndASecondOneMeasuresFromThenOn`).

### The lifecycle

| what | where | how |
|---|---|---|
| a run that nobody attends | `TDebugSession.RunProfile(Opts, DurationSeconds, KeepRunning)` | `Launch` without the entry stop, with the collection of `Opts.Profile`; a deadline that `Pump` checks (`EndProfileRunAtItsDeadline`): the collection ends first (`TProfilerHost.DurationElapsed`, while the engine can still take its probes out), then the program unless it is to be kept. Nothing waits: the caller pumps and reads `Profiler.Status`. The one driver the plan asks for -- the MCP tools poll it, a command-line tool loops on it |
| several programs in one session | `TProfileSpec.AppendTo` | the host finds the session and opens its store; the collector begins a run of its own. Two server processes may collect into one session at once: every write is one `BEGIN IMMEDIATE` transaction. The session row reads `Collecting` while any run does under a live server, and `StoredSessionState` reads `abandoned` when every unfinished run was written by a process that is gone |
| the reference | `TProfileSpec.Reference`, `TProfilerHost.AddReference` | "Results store", "The reference" |
| pause / resume | `TCoverageCollector.Pause` / `Resume`, `TProfileSpec.StartPaused` | `ICodePatchTarget.PauseProbes` / `ResumeProbes` ("Code patches", "A pause, and a clear"). A pause writes what was recorded so far. Everything else goes on while paused: modules are considered, armed and registered, the collection can end |
| clear | `TCoverageCollector.Clear` | `RearmFiredProbes`, then `TProfileStore.ClearRunHits` for this run's registrations and a `clear` segment |
| snapshot | `TCoverageCollector.Snapshot(Requested)` | the write every query triggers; asked for by name it records a segment even with nothing new and reads the totals for `Status` |
| exit code | `TCollectionStatus.HasExitCode` / `ExitCode` | set when the program ended by itself |

**What a module's probes are.** `Register` hands the store the records that
are armed, parked or hit. Until the pause existed that was "armed or hit"; a
probe hit during a pause is neither, and a module registered again meanwhile
(a 32-bit module whose MAP finished indexing) lost a line.

**What ends a pause.** A collection that ends while paused gives its parked
probes up before anything else (`ResumeProbes(False)`); a collection that
starts in a process where an earlier one ended paused does the same, with
`ClearProbeHits`.

### The MCP server

`TMcpServer.DispatchToolsCall` delegates every `profile_*` / `coverage_*` name
to `McpProfilerTools.CallProfilerTool`; the launch and attach handlers parse
`profile` with `TryParseProfileArg`. Control tools answer JSON, query tools
text (`SendToolText`). `initialize` answers `instructions`. The status and the
snapshots carry `profile` (`CollectionToJson`).

**The deferred reply has a kind.** The server answers a wait-class tool later,
from its loop, and has one slot for that (`TPendingWait`). `wkStop` waits for
the next stop of the debuggee or its end and answers the snapshot; `wkProfile`
(`profile_run`, `profile_wait`) also ends when the collection does and when
the debuggee is already stopped, and answers where the run stands
(`McpProfilerTools.RunStateToJson`). Both answer at their deadline with the
state as it is. `ArmWait` used to overwrite a pending wait without answering
it; now a wait-class call that arrives while the slot is taken is refused
before it does anything (`AnsweredBecauseACallIsWaiting`, the first statement
of `DispatchToolsCall`), naming the tool that waits and its request id.
`pause_execution` is carried out instead and answered at once: the stop
belongs to the call that was waiting. A wait also ends when the session is
detached under it.

`profile_run` builds its launch from the same three builders the launch tools
use (`TryLaunchOptionsFromProgram` / `FromConfig` / `FromProject`), switches
the exception stops off unless the call asks for some, and calls
`TDebugSession.RunProfile`.

Found on the way, in the released server: the end of the input was never
recognised. `TThreadedQueue<T>.PopItem` on a queue that was shut down and is
empty answers `wrSignaled` with no item, not `wrAbandoned`; the loop took that
for a message and turned without a pause for as long as the process lived. A
server whose client had gone kept a core busy and its debuggee alive. The loop
now ends there, and the session's destructor ends the debug session and the
collection (`ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection`).

### Cost

Measured on the fixtures, 2026-11-28 (`profile_status`, `ms` per module; the
adapter log for the rest):

| | |
|---|---|
| `ProfilerSample.exe` x64, 590 records in scope: code map, scope, analysis, arming, store | 9 to 10 ms |
| `launch_debuggee` to the entry stop, `ProfilerSample.exe`, with / without `profile` | about 120 ms either way |
| `CoverageStartSample.exe` (built with runtime packages), with / without `profile` | 530 ms / 230 ms: the difference is `rtl290.bpl`, whose `.map` beside it in the RAD Studio `bin` directory is loaded and indexed (35 949 publics, no line record) |
| every query tool on a session of 558 lines | 8 to 20 ms |

Not measured: a host with a hundred packages (the question increment 3 left
for this increment). Every module with a TD32, MAP or JDBG is loaded and mapped
at its load event under the default scope, on the thread that dispatches debug
events; the numbers of "Code patches", "Cost" say what a large module costs.

### Limits

- A line no counting form fits reads `N+` unless the collection counts
  exactly; with exact counts, a line whose site was withdrawn for a reason
  (a displaced instruction that faults) reads `N+` from then on.
- Without a reference the total is the lines the measured modules hold
  (increment 8).
- A line the debugger's own call runs is not recorded; a line that ran before
  a module's debug information was ready is not either (`Waiting`, `Partial`).
- Hits reach the database at a query and at the end. A server that is killed
  leaves the session `collecting` with what the last query wrote; the reports
  show it as `abandoned` once the process that wrote it is gone
  (`CoverageReport.StoredSessionState`).
- A pause costs one debug event for each line that runs for the first time
  while it lasts.
- On a 32-bit build a unit's final `end.` can be recorded as a line of the
  routine that follows it in the image (`docs/TRAPS.md`).
- The source directories are listed once per debug session: a file created
  later is not found by a later collection of the same session.

## Main loop

`TDapServer.Run`:

```
while not exited do
  drain MsgQueue (non-blocking) → ProcessRequest          // DAP requests
  if launched then FSession.PumpGuarded                   // one debug event, 10 ms timeout
  if FSession.HasExited then drain remaining queue and exit
```

Each iteration handles every queued DAP request followed by at most one
debug event. The 10 ms timeout caps latency when both ends are
quiet. `TMcpServer.Run` has the same shape: one JSON-RPC message, the pump,
then the deferred answer of an armed wait.

### Build switches, and where an exception goes

The adapter (`VisualStudioCodeDelphiDebugger.cfg` and its `.dproj`), the MCP
server (`MCPDebugger\DelphiDebuggerMcp.cfg`) and the test runner
(`DebuggerTests\RunTests.cfg`) are compiled with range and overflow checking
(`-$R+ -$Q+`): the two front ends raise in the same places, and the suite --
most of which runs the engine inside `RunTests.exe` -- runs what ships
(`TRAPS.md` has what it cost when they differed, and the form a unit uses to
switch a check off round arithmetic that wraps on purpose). An `EIntOverflow`
or `ERangeError`, like any other exception, ends up here:

| raised in | adapter (DAP) | MCP server |
|---|---|---|
| a request handler | `ProcessRequest` answers `success:false`, "Internal adapter error: ..." and logs the stack; the session goes on | `DispatchToolsCall` answers a tool error, "EIntOverflow: Integer overflow"; the session goes on |
| the deferred answer of a wait (`wait_until_stopped`, `continue_and_wait`, a step) | — | `AnswerPendingWait` answers a tool error. Until 0.9.4 it left `Run`: the server ended |
| the pump: the handling of a debug event, or the front end's own stop handler | the engine continues the event the handler left outstanding ("A handler that raises", below); `TDebugSession.PumpGuarded`: a notice in the Debug Console that says whether the event was continued, the stack in the log, the loop goes on. Until 0.9.4 it left `Run`: the adapter printed "Fatal: ..." and ended, and a launched debuggee with it | the same; the notice is in `get_debugger_output`. Until 0.9.4 the server ended |
| the handling of one event in the pump of a synthetic call | never leaves the pump (`RecoverFromAFailedCallEvent`, below): the event is continued, or the call ends there as for a fault; a notice once, the stack in the log | the same |
| the host's callback at a module load, a symbol format being loaded | caught where it is raised and logged ("OnDllLoaded host exception", "TDS load failed ... continuing with MAP"): the module goes without that format | the same |
| a reader's index thread (`TMapFile`, `TRsmFile`) | caught at the top of the thread: logged with its stack ("[MAP] INDEX THREAD FAILED", "[RSM] ..."), the index no longer reported pending, and the session says once per file what is missing ("The index of X.map could not be built (EIntOverflow: ...): this MAP is used without its line records and its publics") | the same |
| the symbol prefetcher's worker (`TSymbolPrefetcher`) | each module is parsed under a guard of its own (logged, an empty outcome publishes and clears the module's claim, the dispatch thread loads it itself); the rest of the loop is guarded at the top of the thread: every queued request is answered empty and later ones at once | the same |
| a JSON-RPC method that is not a tool call | — | logged; the request is not answered |

`PumpGuarded` does not finish what the pump was doing: the event is continued
but whatever its handler was about -- a hit to count, a logpoint, a step to land
-- is lost, and a stop whose notification raised is held but not announced.
`Pump` itself still raises, for a host that runs in the caller's process and
must see the exception -- a test asserting inside a callback.
`PumpGuarded_AStopHandlerThatRaises_IsReportedOnceAndTheSessionGoesOn`.

TD32 (`TTD32FileReader`) and the JCL reader start no thread of their own: they
load on the dispatch thread or on the prefetcher's worker, where the guards
above apply.

### A handler that raises

Between `WaitForDebugEvent` and `ContinueDebugEvent` the whole debuggee is
suspended. A handler that raised in between left it so for ever: the front
end's loop survived, nothing continued the event. Every continue of the engine
now goes through `ContinueEvent`, which keeps the **event in hand**
(`TEventInHand`, noted by `NoteEventInHand` at every read of the main loop and
of the synthetic call's pump) and marks it released only when Windows accepted
the continue under that event's own thread. `ProcessOneEvent` wraps the turn
(commands, then one event): when anything raised, `ContinueEventAfterAFailedHandler`
continues the event in hand if it is still outstanding, and re-raises.

Never continued there: an event already continued (the exception came after
it), and the event of a REPORTED stop (`FIsStopped`), held on purpose until a
resume command releases it -- the stop is still a stop when only its
notification raised. An exception stop gets the "not handled" its handler sets
after the notification, so the program's own handler still runs at the
continue. A resume command that raised after clearing `FIsStopped` and before
releasing the event left it with nobody to release it: that one is continued.

The status, by kind (`ContinueTheEventInHandSafely`):

| event | continued with | and first |
|---|---|---|
| create process, create thread, exit thread, exit process, load / unload DLL, debug string, RIP | `DBG_CONTINUE` (Windows ignores the status) | a thread whose creation was not handled is entered in the thread table (every later event on it needs its handle); a thread's exit completes a re-arm it owed; the exit of the process is reported (its handler does that after its continue) |
| an exception that is neither a breakpoint nor a single step | `DBG_EXCEPTION_NOT_HANDLED`: the program's own handlers get it. `DBG_CONTINUE` would dismiss it: a Delphi `raise` returns like a call, an access violation runs again for ever | a re-arm the thread owed is completed (its single step will not come) |
| a single step | `DBG_CONTINUE`: every single step is the engine's | trap flag cleared, the re-arm the thread owed planted |
| a breakpoint | decided from the target as it is (`SafeStatusForAFailedTrapHandler`), so it does not matter how far the handler got: one byte past an address whose `$CC` is gone and that was ours (a record, a probe, a tombstone) -> rewound, re-arm owed, `DBG_CONTINUE`; one byte past a planted record -> what the hit path does first (byte away, rewound, re-arm), no hit counted; a probe -> fired; standing on such an address already -> `DBG_CONTINUE`; anything else (the program's `int 3`, a `RaiseException`, the loader's, an attach or a pause break, which expect either answer) -> `DBG_EXCEPTION_NOT_HANDLED`, as always | |
| any event whose thread a synthetic call put back (`ContinueAsIs`: the call returned, faulted, hit a watchpoint, or ended on a failure) | `DBG_CONTINUE`, nothing else: the thread stands where the engine had it before the call | |

A step in flight whose thread is the event's is abandoned (its one-shots taken
away, the threads it froze resumed, `FLastStepNote` says why). Each
continuation is logged with the event, the status and the failure, and counted
(`IEventLoopStats.EventsContinuedAfterAFailedHandler`); `PumpGuarded` reads the
count to say in its notice that the program runs on.

**The pump of a synthetic call** (`RunMethodCall`) reads the whole process's
events while the call runs on a thread whose context it rewrote. An exception
that left it would leave the event outstanding with the calling thread inside
the call; continued later by anyone, that thread ran on to the call's return
trap, which the main loop handed to the program. So the handling of each event
is guarded (`RecoverFromAFailedCallEvent`): an event continued already -> the
pump goes on; an EXCEPTION event of the calling thread -> the call ends as for
a fault (the thread put back, the event held in place of the stop's,
`ContinueAsIs`, the evaluation fails with "internal error of the debugger");
any other event -> continued with the status above and the pump goes on (a
module load on the calling thread is one of these: cutting the call there
would leave the loader half-way, holding its lock). The failure is logged with
its stack and told once ("internal error while a function of the program ran
for the debugger"). What that event's handling was about is lost: a module
loaded by such an event is not told to the session.

`DebugEventHookForTests` (a class variable, nil in production) is called with
every event the two loops read, before its handling; the tests make it raise.
Tests in `TEST_CATALOG.md`, "AN".

### The attach stop

`DebugActiveProcess` makes Windows report the process as if it were starting:
`CREATE_PROCESS_DEBUG_EVENT`, a `CREATE_THREAD_DEBUG_EVENT` for every thread
that exists, a `LOAD_DLL_DEBUG_EVENT` for every module that is mapped. It then
starts a thread of its own inside the target (`DbgUiRemoteBreakin`, the
mechanism `DebugBreakProcess` uses for a pause) that executes a breakpoint
instruction: the **attach break**, the first breakpoint event of the session.

`TWinDebugger.HandleException` takes that event in its "first break" branch
(`not FFirstBreak`): the breakpoints registered so far are planted, and the
event is continued. No stop is reported, and the program runs on. That is what
an attach always did, what the DAP adapter relies on (`TDapServer.HandleAttach`
answers the `attach` request as soon as `TDebugSession.Attach` returns and
expects no `stopped` event), and what made the MCP attach tools slow: they
answer with the next stop, the engine reported none, and they answered
`{"state":"running"}` when their 30 s wait ran out (measured 30 047 ms).

On request the break is kept as a stop (`IAttachStopTarget.SetStopAfterAttach`,
set by `TDebugSession.Attach` from `TAttachOptions.StopAfterAttach` before the
engine attaches): the event is held, `FStopEventTid` is the break-in thread
(the id the event is released under, as for a pause stop), the thread reported
is the program's main thread (`PickPauseReportTid`: the break-in thread has no
stack of the program's), and the reason is `srAttach` (`attach` over MCP).
Everything set up at the synthesized events is in place at that stop, and no
thread of the program has run since the attach: breakpoints are planted, and
the probes of a collection armed with the attach are in ("When a module's
probes go in"). Continuing, detaching and ending from there are the paths of a
pause stop.

| | x64 | x86 (WOW64) |
|---|---|---|
| the attach break | `$80000003` in `ntdll!DbgBreakPoint` | the same: the break-in thread is a native thread, the event carries the native code and an address in the 64-bit `ntdll` |
| a second break | none | none. (At a LAUNCH a WOW64 process raises two, the native loader break and a `$4000001F` from the 32-bit loader; an attach has only the one) |
| `attach_to_process` to its answer | 84 to 99 ms | 62 to 63 ms |

The MCP server asks for the stop (owner decision 2026-11-28); DAP does not and
is unchanged. If the break cannot be raised -- every thread of the target is
suspended -- no stop comes and the MCP tool answers `running` after 30 s, as
before. Tests in `TEST_CATALOG.md`, "AL".

### Ending a session: detach or terminate

`IDebugTarget.Terminate` ends the session one of two ways, as the engine's
`FKillOnDetach` says: kill (`TerminateProcess`, then the drain of the exit
events) or the clean detach (every planted byte, code patch and counting site
back, held events released, trap flags cleared, `DebugActiveProcessStop`). A
launch sets it True, an attach takes it from `killOnDetach`.
`IDebugTarget.SetKillOnDetach` changes it before the call; `False` also turns
kill-on-exit off (`DebugSetProcessKillOnExit(False)`, on the thread that owns
the debug session, which is the one that calls `Terminate`), so a process let
go survives a debugger that dies before the detach completes.

| session call | launched process | attached, `killOnDetach` false | attached, `killOnDetach` true |
|---|---|---|---|
| `TDebugSession.Detach` (MCP `detach_debugger`) | left running | left running | left running |
| `TDebugSession.Terminate` | ended | left running | ended |
| `TDebugSession.Terminate(True)` (MCP `terminate_debuggee`, DAP `terminateDebuggee: true`) | ended | ended | ended |
| `TDebugSession.StopDebugging` (MCP `stop_debugging`, DAP without the argument) | ended | left running | ended |

Before the field test of 0.10.0 `detach_debugger` on a launched session KILLED
the program (the launch's `FKillOnDetach`) and answered
`{"state":"detached","hasExited":false}`; `terminate_debuggee` on an attach
without `killOnDetach` detached.

DAP `disconnect` (`HandleDisconnect`; `supportTerminateDebuggee` is declared,
without which VS Code strips the argument): `terminateDebuggee: true` ends the
process, an attached one too; `false` leaves it running, a launched one too,
except an attach configured with `killOnDetach: true`, which asked for the end
whenever the session stops; absent, the convention (`StopDebugging`). Before,
the argument was ignored. Tests: `DisconnectDapTests`, MCP
`Detach_OfALaunchedProgram_LeavesItRunning_ItEndsByItself`.

A console program launched by the debugger has its standard output in a pipe
the session reads (`LaunchWithCapturedStdio`). Detached, the read end is closed
with the session: the program's next write to it fails (`KNOWN_UNKNOWNS.md`).

### Run loop / disconnect robustness

The Run loop must terminate cleanly and never burn CPU when idle.
Three guards enforce this (`DapServer.pas`):

- **Quit on disconnect.** `HandleDisconnect` sets `FQuit := True` after
  sending its response and calling `FDebugger.Terminate`. The loop checks
  `FQuit` at the top of each iteration and after draining the queue, so it
  exits even when the target never reports exit (detached, kill-on-detach,
  or already dead). Relying on `FDebugger.HasExited` alone left orphaned
  adapters running forever.
- **No busy-spin.** `PopItem` uses a 0 ms timeout, so when there is no
  debug event to process (`FDebugger` nil / pre-launch) and the queue is
  empty, the iteration would spin a core at 100%. A `DidWork` flag tracks
  whether the iteration processed an event or a request; if not, the loop
  `Sleep(10)`s. The `ProcessOneEvent` 10 ms timeout still throttles the
  active-debugging case (so there is no added latency there).
- **No empty responses.** `ProcessRequest` ignores any message whose
  `command` is empty (logs once, sends nothing). A message with no command
  is not a DAP request; answering it with an empty success response
  (`command:""`) was the amplification vector that, fed back in a loopback
  condition, once drove a multi-million-line `dap_adapter.log` (7.3 GB,
  filled the scratch disk).
- **An unknown but NAMED command is refused, not silently succeeded.** The
  constraint that produced the old empty-success answer is right — a client left
  unanswered waits forever — but "success" is the wrong way to satisfy it: a
  client that acts on it sees a silent no-op, the user presses something and
  nothing happens, and there is no error anywhere. An error response unblocks the
  client just as well and is true. `cancel` is the one allowlisted exception,
  answered as a genuine no-op: the client is abandoning a request, and "done" is
  honest either way. Every optional request this adapter does not implement
  (`terminate`, `restart`, `restartFrame`, `stepBack`, `reverseContinue`,
  `setFunctionBreakpoints`, `setExpression`, `completions`, `loadedSources`,
  `breakpointLocations`, `terminateThreads`, `stepInTargets`) is gated on a
  capability this adapter does not advertise, so a compliant client never sends
  one and no user-visible error toast follows from the change.

`stdin` EOF (client closed the pipe) flows through `ReadMessage` → nil →
stdin thread `DoShutDown` → `PopItem` returns `wrAbandoned`, which sends a
`terminated` event, sets `FQuit`, and exits. The 256 MB per-process
`DapLog` cap (`DapProtocol.pas`) remains as a last-resort disk guard.
Covered by `Test_EmptyCommandMessage_Ignored_AdapterStaysResponsive`.

`TWinDebugger.ProcessOneEvent`:

```
try                                                       // "A handler that raises"
  ProcessCommandQueue                                     // DAP → debugger
  WaitForDebugEvent(10); NoteEventInHand                  // OS → debugger
  DrainDebuggeeStdio                                      // console debuggee → output
  dispatch by event code
except
  ContinueEventAfterAFailedHandler; raise
```

## Debuggee standard handles

A launched console program shares the adapter's console, and when it gets no
standard handles of its own Windows hands it duplicates of the adapter's, even
with `bInheritHandles = False`. Those are the protocol channel, for the DAP
adapter and the MCP server alike: the debuggee's writes landed between protocol
messages and its reads consumed the client's requests (`docs/TRAPS.md`). So
`TDebugSession.Launch` reads the image's PE `Subsystem`
(`PeSymbolSupport.ReadPESubsystem`) and, for `IMAGE_SUBSYSTEM_WINDOWS_CUI`,
launches with `CaptureStdio`. `TWinDebugger.LaunchWithCapturedStdio` then gives
the debuggee handles of its own:

- **stdin** is the NUL device, so a read returns end-of-file at once. Nothing can
  be typed into a debuggee; an interactive console program sees empty input.
- **stdout and stderr** share one anonymous 64 KB pipe. `DrainDebuggeeStdio`
  reads it without blocking (`PeekNamedPipe`) and forwards the text through
  `OnOutput`, the path `OutputDebugString` text takes: a DAP `output` event with
  category `stdout`, and MCP `get_debuggee_output`. Stderr is not told apart from
  stdout.
- **Inheritance** is limited to exactly those two handles by
  `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`. A bare `bInheritHandles = True` would also
  pass every inheritable handle of the adapter, the protocol pipes included.
- **Order.** `ProcessOneEvent` drains before it dispatches each debug event,
  while the whole debuggee is suspended, so text written before a stop reaches
  the client ahead of the stop. It also drains on every idle tick, because a
  running debuggee blocks in `WriteFile` once the pipe is full.
  `HandleExitProcess` drains and flushes before it reports the exit.
- **During a synthetic call.** `RunMethodCall` pumps debug events itself, and
  drains on every turn of that pump too: a callee that writes more than the
  pipe holds would otherwise block in `WriteFile` until the call's watchdog gave
  up on it. What the call produces, captured stdio and `OutputDebugString` text
  alike, is held (`FProgramOutputHoldDepth`, through `ReportProgramOutput`, the
  single exit for program output) and reported when the outermost call ends,
  after the evaluation's own work is done. Before, that pump read no stdio and
  dropped `OutputDebugString` events.
- **Decoding.** UTF-8 when the bytes are valid UTF-8, the ANSI code page
  otherwise: a Delphi program's `Write` into a pipe produces
  `DefaultSystemCodePage`, because `System.TextOpen` uses the console code page
  only for a character device. A UTF-8 sequence cut in two by a read is held back
  until the next read.
- **GUI programs are left alone.** They get none of the adapter's standard
  handles anyway, and valid ones would change what they observe compared with a
  run outside the debugger.
- **No window or console flag** is involved, on either path: an `SW_HIDE` meant
  for a console once hid VCL main forms instead.

Limits: `terminate` releases the pipe without a last drain, so
what the debuggee wrote in its final milliseconds can be lost. An attached
process keeps the handles it already had, and nothing of it is captured.

## DLL / BPL candidate detection

During `LOAD_DLL_DEBUG_EVENT` storms, the adapter must decide quickly whether
the newly loaded module can host any pending source breakpoint.

- For Delphi packages (`.bpl`), `TDllModule.ContainsSourceFile` uses the
  standard package metadata (`PACKAGEINFO` resource, `RT_RCDATA`) and reads
  the contained unit list once per module. This is the same metadata surfaced
  by RTL `System.SysUtils.GetPackageInfo`.
- The resource is read by `PackageInfoReader.ReadPackageInfo` in
  `DebuggerCore` (the file mapped with `LOAD_LIBRARY_AS_DATAFILE`, so nothing
  runs and the file's bitness does not matter), which returns the contained
  units and the required packages as recorded, and whether the resource was
  read to its end. What stays in `TDllModule` is the front end's use of it:
  the read-once latch, the lookup dictionary, the requires list lowercased and
  without extension for the uses-graph global tier, and the membership rule
  below. `ContainsSourceFile` itself did not move: the base
  `TModuleSymbols.ContainsSourceFile` keeps its conservative answer, so the
  MCP front end behaves as before.
- Lookup key is the source basename without extension (`Foo.pas -> foo`), with
  support for namespaced units by indexing both the full unit name and the last
  segment (`Vcl.Forms` and `Forms`): `PackageInfoReader.PackageUnitLookupKeys`.
- For BPLs, `PACKAGEINFO` is authoritative: if the unit is not present (or
  package metadata cannot be read), the module is rejected immediately with no
  MAP fallback.
- A resource that stops early keeps the units read before that point for later
  lookups, and answers False on the first one. That is the behaviour the
  in-line parser had before the move, kept as it was.
- Fallback (non-BPL only): MAP sidecar membership index, then TD32 source-file
  list.

`launch.json` `modules` also acts as an eager-probing allow-list: when non-empty,
non-listed modules are tracked but skipped by the startup probe.

## Breakpoints

Stored in `FBreakpoints: TList<TBreakpointRec>`. Each record carries:

- `Rva` — symbol-resolved offset, stable across runs.
- `VA` — runtime address, recomputed when `FImageBase` becomes known.
- `OrigByte` — byte saved before planting `0xCC`.
- `SourceFile`, `SourceLine` — for reporting.
- `IsOneShot`, `IsPlanted`.
- `Refused` — a user's source breakpoint the engine declined to write (see "The
  analysis decides" below); `IsCopy` — the same line emitted a second time in
  the same routine (see "A line emitted twice").

Plant lifecycle:

1. DAP `setBreakpoints` arrives. `DapServer` resolves each line via
   `FDebugInfo.SourceLineToRva`, builds a `TBpSpec`, and posts it via
   `ckSetBreakpoints` (or queues to `FPendingBps` if launch hasn't
   happened yet).
2. `DoSetBreakpoints` clears existing breakpoints in the file, then for
   each line and each address it resolves to either plants `INT3`
   immediately and adds the line's copies (post-startup) or simply
   registers the spec (pre-startup).
3. The OS startup `EXCEPTION_BREAKPOINT` triggers
   `ApplyAllBreakpoints`, which recomputes VA from `Rva + ImageBase`,
   plants every registered persistent breakpoint and adds its copies.

**A breakpoint on `begin` is moved to the body** (`BreakpointBodyRva`). A
routine's `begin` line resolves to its ENTRY address, where the prologue has not
yet spilled `Self` or any by-register parameter — so every local read there
returns the CALLER's frame bytes, correctly typed and flagged as nothing.
Measured on a parameter the caller passed as 1234: without the move it reads 99
on x64 and 13023708 on x86. The destination is the first address inside the
routine whose line record differs from the entry's — the same boundary
`FunctionBodyStartVA` derives for the step-into pivot, taken from the line table
because a 32-bit target has no `.pdata` to consult. A routine whose body shares
the entry's line record (a one-liner, a frameless `asm` body) has no such
address and is left at the entry rather than guessed past.

**The record at a routine's entry** is not always the `begin`
(`EntryRecordKind`, `X86Decode.StartsWithPreambleInstruction`). dcc32 and dcc64
give the `begin` line a record only when they compile code for it — the frame,
saved registers, spilled parameters, initialised locals, the implicit try of
managed locals — and that code starts with a push, a stack adjustment
(`sub esp` / `add esp,-N` / `lea esp`), `mov ebp,esp`, `enter`, an x64 leaf's
spill of a parameter to its home slot (`mov [rsp+8..20h], reg`, an SSE store),
or an optimised x86 constructor's `test dl, dl` followed by its allocation path
(`jz`, `add esp,-16`, the call to the class allocator). The same `test dl, dl`
followed by anything else is the FIRST STATEMENT of a frameless method whose
first statement is `if <Boolean second parameter> then` (a setter:
`TStrings.SetWriteBOM`, `TGraphic.SetModified`; both bitnesses, no x64
constructor starts with it): taken for a preamble until 2026-11-29, a breakpoint
on that `if` stopped on the next statement. Measured with `RoutineEntryProbe`
on Hydra2SingleEXE before and after the refinement: 14 x64 and 25 x86 routines
move from "statement line, preamble instruction" to "statement line, no
preamble instruction", and 12 Indy setters per bitness (`if AValue then
begin`, which the oracle counts as `begin` lines) become statements too; the
x86 constructors (42 by the oracle) stay preambles, and the one x86 statement
line still starting with `test dl, dl` is a generic constructor
(`TConverter<T>.Create`) whose recorded line the oracle reads from another
copy of the unit. A routine without that code
(x86: no locals and no stack parameters; x64: a leaf without parameters) has
no record for its `begin`, and the record at its entry is its FIRST
STATEMENT. The line table cannot tell the two apart (both are followed by the
next line); the first instruction at the entry, read through the overlay, can.
Taking every entry record for the `begin` moved a breakpoint on such a first
statement to the second one, and ran a step into the routine on past it (x86
`Outer` landed on its second line, an x64 frameless leaf on its `end`).
Measured against the source text of every routine of the fixtures and of
Hydra2SingleEXE, both bitnesses (`DevTools\RoutineEntryProbe`):

| | x86 | x64 |
|---|---|---|
| `begin` line, preamble instruction | 318 321 | 374 104 |
| `begin` line, no preamble instruction | 546 | 249 |
| statement line, no preamble instruction (fixed) | 13 642 | 10 491 |
| statement line, preamble instruction | 50 877 | 10 253 |

The second row is optimised library code (Embarcadero RTL, VCL, Indy) whose
`begin` holds no preamble: a register move, a class constructor's counter, the
jump to a loop's test. Stopping at its entry there is harmless (no frame is set
up; the registers are intact). The last row is almost all an oracle that read
the wrong or a stale file of the same name; the rest keep the old behaviour:
hand-written `asm` whose first instruction is a `push`, and a unit's
finalization whose first statement shares the entry's record with the
prologue (`KNOWN_UNKNOWNS.md`). A frameless routine whose body starts with a
loop has a `begin` record holding only the jump to the loop's test (x86): it is
reported as a statement, so a step into stops at the entry -- the old rule ran
on to the loop's BODY, and when the loop did not run the step ran free.

A breakpoint registered before the process has an image (the session posts
its breakpoints before the process reports it) cannot read the entry: it is
bound as before, keeps its line record's address (`TBreakpointRec.LineRva`),
and is decided again at the startup break
(`RebindSourceBreakpointsOfTheStartup`). Today the session posts the specs
again at every module load before that break, so the rebind finds nothing to
change; it keeps the binding independent of that.

**One byte, several records.** Two source lines can resolve to one address
(the move above maps `begin` onto the first statement), a source breakpoint and
an address breakpoint can sit on the same instruction, and a breakpoint and its
copy are records of their own. The `$CC` therefore belongs to the ADDRESS, not
to a record, and there is no "remove the breakpoint byte of this record". There
are three operations and nothing else touches the byte:

| operation | what it does | used by |
|---|---|---|
| `PlantInt3(record)` | the record claims the byte: it writes `$CC`, or adopts the program's byte a planted sibling already saved and writes nothing | every plant |
| `SuspendInt3At(VA)` / `RearmInt3At(VA)` | TRANSIENT: the program's byte goes back and EVERY record at the address is marked unplanted, so that the instruction can run once; the re-arm plants all of them again | the hit path, `UnpatchBpAtRip`, the skip inside a synthetic call, the clean detach |
| `DeleteBreakpointRecord(index)` | PERMANENT: the record goes; the byte goes back only when no other planted record at the address needs it | `ClearBreakpointsByFile`, `ClearAddressBreakpointsByModule`, `ClearStepBps` |

Two things are not among them, on purpose:

- **A module unload writes nothing.** The records in the unloaded range are
  dropped (`ForgetUnloadedModule`); the bytes they saved belong to a mapping
  that is going or gone. Up to 0.9.3 they were "given back" there. At an
  unload event of the main loop that was a write into a mapping about to
  disappear; for an unload seen inside a synthetic call, which is dealt with
  after the call, it was a write into whatever the call had put at that
  address since
  (`Package_UnloadedByAnEvaluationThatTakesItsAddress_GetsNoByteOfTheOldMapping`:
  one byte of the old code in memory the program had just allocated).
- **A memory write goes UNDER a planted breakpoint.** `WriteMemoryAt` and
  `WriteMemoryPartial` (a memory editor, DAP `writeMemory`, `setVariable`)
  write the caller's bytes with `$CC` kept at every address where a record is
  planted (`BufferKeepingPlantedInt3`), and every planted record there takes
  the byte written as the program's (`AdoptBytesWrittenUnderBreakpoints`).
  The rule "the byte is `$CC` while a record is planted there" therefore
  holds across a write, readers of code see the new byte, and that byte is
  what comes back when the breakpoint goes. Up to 0.9.3 the write replaced
  the `$CC` and told only the patch map: the breakpoint stopped firing while
  its record said "planted", and later put the byte it had saved over what
  the user had written
  (`MemoryWrittenOverABreakpoint_GoesUnderIt_AndIsWhatTheBreakpointGivesBack`).
  A probe armed on a written address is still given up, as before.

Three defects of 0.9.3 came from one `RemoveInt3(record)` doing both jobs:

- *Deleting a record restored the byte under its siblings.* Every
  `SetAddressBreakpoint` re-posts the module's whole address set, so a source
  breakpoint sharing its address with an address breakpoint stopped firing at
  the next one: the delete put the program's byte back, and the re-plant then
  adopted a byte that was no longer there.
- *The hit path suspended one record.* With two records on an address the
  re-arm found the second still flagged "planted", adopted its byte and skipped
  the write. Breakpoints on `begin` and on the first statement of the same
  routine fired twice and never again.
- *Resuming looked at one record.* A breakpoint added on the very address the
  thread is stopped at is planted at once, while the record that stopped the
  thread is still suspended. `UnpatchBpAtRip` looked at that suspended record,
  left the new `$CC` in place and ran the thread onto it, and the re-arm branch
  of `HandleException` continued one byte into the instruction. It now asks
  whether ANY persistent record at the address is planted. (On x64 the
  instruction happened to decode from its second byte as another instruction
  of the same length, so the program carried on with a wrong value and nothing
  else showed.)

The transient removal is never suppressed because a sibling shares the byte:
the thread is parked on it and must run the real instruction next. A line
probe armed on the address is the one exception: its `$CC` stays, the thread
traps once more for the probe, and the probe gives the byte back ("Code
patches", "One byte, two owners").

Which record takes a hit (`FindBreakpointByVA`): with one record at an address
— every case but the ones above — that record. Where a one-shot and a
persistent record share an address (a user breakpoint set on a step's target
while the step was in flight) the persistent one answers, and the one-shot is
spent by the hit: the persistent path already knows how to be a step's landing,
which is what `PlantStepBp` relies on when the user breakpoint was there first.
`ClearStepBps` deletes the ONE-SHOT at an address, never whatever record is
found there. A hit on an address with several persistent records is one hit for
each (`PersistentHitStops`): each is put to the host's condition / hit count /
logpoint, and the hit stops when any of them says so. An address breakpoint
counts its own hits. A SOURCE breakpoint counts per line: every record of the
same file and line -- its other addresses and its copies, see below -- carries
one count, raised once by a hit on any of them, because a hit condition such
as `>= 2` is about passes through the line. Counted per record, a breakpoint
with `>= 2` in a `finally` block that runs once plainly and once for an
exception saw one hit in each copy and never stopped
(`HitCondition_OnALineWithACopy_CountsPassesThroughTheLine`).

**A trap that outlives its breakpoint.** Several threads can execute one `$CC`
within the same microseconds. Each gets a breakpoint event and the debugger
reads them one at a time: the first is reported as a stop, the others wait in
the queue with their program counter one byte into the instruction. While the
record exists the hit path knows such an event (a record whose byte is
suspended: "Persistent breakpoint re-arming"). Once the record is GONE -- the
user removed the breakpoint at that stop (DAP `setBreakpoints` with fewer
lines, `remove_all_breakpoints`, `remove_breakpoint_at_address`), a step's
one-shot was spent by one thread or cleared when the step ended -- "no record
here" meant "not ours", and the event went to the program as a breakpoint
exception at an address that holds none. Measured on the report's scenario
(attach to `ProfilerSample -wait-debugger -hot`, a breakpoint set while four
workers spin through its line, removed at its stop): three late traps per run,
each handed on as "not handled"; on x64 the program died with exit code 1 or
`$C0000005`, 3 runs of 3. x86 survives a stale trap handed to it
(`TRAPS.md`).

So the engine keeps a **tombstone** of every address a breakpoint record held
a `$CC` at (`RememberBreakpointByte`, called by every successful `PlantInt3`:
source, address, copy and one-shot records alike), for as long as the mapping
lives: purged at the module's unload (`ForgetUnloadedModule`, also for an
unload seen inside a synthetic call, at the next turn of the main loop) and at
the process's exit. A breakpoint trap that no record and no probe answers for
is a **late trap** (`LateTrapOfARemovedBreakpoint`) when all of this holds:

1. no breakpoint record is at the address (one planted or suspended has its
   own path), and the patch map did not take the event;
2. the byte there now is NOT `$CC`;
3. the thread's program counter is the address plus one.

The thread is put back on the instruction and the event continued with
`DBG_CONTINUE`; the instruction then runs with the program's own byte. The rule
that separates such a trap from the program's OWN `int 3` executed later at a
remembered address is condition 2: that byte IS `$CC` when its event is read,
so the event goes to the program, as always. `RaiseException
(EXCEPTION_BREAKPOINT)` fails condition 3 (its thread stands inside the
system's raise, not one byte past the exception address), and a two-byte
`CD 03` is reported at its second byte, which is not a remembered address
unless a breakpoint was once planted inside that instruction. What the rule
cannot tell apart, and takes for a late trap: that last case, and a program
that writes a `$CC` at a remembered address itself, runs it and takes it back
before the event is read.

The same rule is applied wherever such an event can be read:

| where | what it does with a late trap |
|---|---|
| the breakpoint case of `HandleException`, after the pending re-arm branch and ahead of the pause test | rewound and continued; a pause asked for meanwhile is not taken for it |
| the pump of a synthetic call (`RunMethodCall`), after its stale-hit test | rewound and continued, the call goes on (it used to fall through to the plain `DBG_CONTINUE` and resume the thread one byte in) |
| the drain of a clean detach (`DrainQueuedEventsBeforeDetach`), and `ThreadsBehindARestoredByte`, which finds the threads whose trap is still to come | rewound before `DebugActiveProcessStop`; a thread one byte past a tombstone is waited for |
| the fallback of a failed handler (`SafeStatusForAFailedTrapHandler`, "Main loop", "A handler that raises") | a tombstone counts as a byte of ours |

The probes' own tombstones stay in the patch map ("Code patches", "The
hooks"); a breakpoint and a probe that shared an address are recognised by
whichever answers first, the map, which runs ahead of the breakpoint list.
Interplay with the rest: a thread that owes a re-arm of a removed breakpoint
completes it against no record (nothing is planted); a breakpoint planted again
at the address before the queued trap is read takes it as an ordinary hit
(a record exists). A tombstone is never written, costs a dictionary entry per
address ever planted, and is counted when it rewinds
(`IEventLoopStats.LateBreakpointTraps`). Tests in `TEST_CATALOG.md`, "AN".

**The analysis decides whether a source breakpoint is planted.** Not every line
record is code. On a 32-bit image the record of a unit's final `end.` points at
a data byte after the unit's last routine; a few records of generic
instantiations land on zero bytes on x64; others lie in the middle of an
instruction or inside a table (`TD32_FORMAT_NOTES.md`, "What a line record
points at"). A `$CC` written there is never executed and never restored: it
changes a constant or a table of the program. The 32-bit fixture then loops on
an access violation in the RTL; the 64-bit one dies with one when the patched
entry of a jump table is used.

`PlantInt3` asks before it writes (`SourcePlantIsRefused`). The question goes
to the session's `TLiveCodeAnalysis` through `IBreakpointPlacement` — a small
interface of its own beside `IDebugTarget`, which `TWinDebugger` implements and
the session obtains with `Supports`; the engine class knows no session. The
answer is one of three (`TPlantVerdict`):

| answer | when | effect |
|---|---|---|
| `pvRefuse` | the routine analysis SHOWS the address to be something else than the start of an instruction: inside a decoded instruction, inside a jump table or a clause table, not reached and the byte is `$00`, not reached and the bytes are no instruction, or the final `end.` of a unit (below) | nothing is written; the record is flagged `Refused` |
| `pvPlant` | a proven instruction boundary, or an address the analysis could not confirm either way | planted as before |
| `pvNoAnalysis` | no decoder (`Zydis.dll` missing), no code map for the module (only `.rsm` or `.dcp`), a provider that is still indexing or cannot enumerate everything, or an image not known to be relocated ("When the analysis cannot answer yet", below) | the test of 0.9.3 applies unchanged: refused when the byte is `$00` |

"Could not confirm" is not "refused", and that is the whole difference from the
rule a probe will need. On x86 without a MAP the body of an anonymous method is
unconfirmed — nothing proves its entry — and breakpoints there work.

A refusal goes to the log and, once per address and per load of its module, to
the user as a notice that names the reason the analysis gave. One-shot
breakpoints (steps, the entry stop) and address breakpoints are never refused:
those are addresses the engine or the user chose on purpose. A refused record
owns no byte and takes no hit, so `FindBreakpointByVA` does not return it and
it cannot shadow a step's target.

The session keeps the reported state in step (`SourceLineIsBindable`): a line
is unverified when the engine would refuse EVERY address it would use for it.
The addresses are asked of the engine (`SourceBreakpointAddresses`: after the
move off `begin`, with the copies), the verdict of the same analysis. That is
decided at once for a breakpoint set while the process exists, and at the first
module event (`HandleDllLoaded`, once) for one set before it did, which is the
first moment the executable's bytes can be read; the usual
`OnBreakpointChanged` event carries the flip to the client.

What is built, and when (`LiveCodeAnalysis.pas`):

- Per module, on the first question about an address in it: a
  `TRoutineAnalyzer` that reads through `IDebugTarget.ReadCodeMemoryAt`, so it
  sees the program's bytes under planted breakpoints and armed line probes.
  NOT the module's code map, when its provider can supply the part of it one
  routine needs ("Code map", "The part of the map one routine needs"): a TD32
  or `.tds` reader can. A module known from a MAP or a JDBG alone gets its
  whole map here, as every module did up to 0.9.3.
- Per address, on the first question about it: the part of the map for the
  routine that holds it (two bisections and the routine's records) and the
  analysis of that ONE routine. The verdict is kept, so re-arming a breakpoint
  after a hit is a dictionary lookup and never an analysis.
- The module's whole code map (with a MAP as second routine provider on a
  32-bit module), the first time a question needs it: an address outside every
  routine of the provider -- the body of an anonymous method, a unit's final
  `end.` -- or every record of the module (line probes). The verdicts given
  from parts stay: they are the ones the whole map gives
  (`PartOfTheMap_AnswersWhatTheWholeMapAnswers_ForEveryRecordOfTheFixtures`,
  and `BreakpointPlanProbe -compare` over a large image). Measured
  2026-11-28 with `-compare 4`, every fourth line record and the byte behind
  it, verdict, plant decision and copies: on the 620 MB x64 image 1 440 008
  addresses, 8 514 of which needed the whole map, no difference; on the 530 MB
  x86 image, without its MAP and with it, 1 395 606 addresses, 9 517 for the
  whole map, no difference.
- The copies of a line ("A line emitted twice", below) without the whole map
  as well: the other pieces of the routine are `.pdata` functions
  (`TRoutineAnalyzer.PiecesOfRoot`), and the records of the line are looked
  for in those instead of among every record of the file.
- A module's map, analyzer and verdicts go when the module unloads and when its
  providers change; everything goes when the process exits. Anything keyed by
  address must not survive an unload (`TRAPS.md`).
- A module the analysis cannot read yet -- a provider still indexing, an image
  not known to be relocated -- is not analysed and not remembered, and
  `pvNoAnalysis` is the answer until it can be ("When the analysis cannot
  answer yet", below).
- Where the proof is weakest there is a floor: in a routine known only from a
  MAP (its entry is a name, which nothing in the binary proves to be code) a
  record whose byte is `$00` is refused whatever the decode says.

Measured with `DevTools\BreakpointPlanProbe` (the same class over a file; the
debug information is loaded when the session starts, breakpoint or not, and is
not part of these figures):

| image | first source breakpoint, whole map built (up to 0.9.3; the tool's `-whole`) | memory | first source breakpoint, routine by routine | memory |
|---|---|---|---|---|
| fixtures (1.3 MB) | 1 to 4 ms | 0.1 MB | 0.8 to 1.1 ms | 0.1 to 1.3 MB |
| x64, 620 MB, 2.88 million line records | 487 to 532 ms, 419 to 470 of them the code map | 102.6 MB | 64 to 66 ms, 0.12 of them the routine's part of the map | 12.9 MB |
| x86, 530 MB, 2.79 million line records, no MAP | 432 ms, 406 of them the code map | 87.3 MB | 28 ms, 0.10 of them the part | 0.4 MB |
| the same with its MAP (145 MB) as second routine provider | 659 ms, 634 of them the code map | 87.4 MB | 32 ms, 0.04 of them the part | 0.1 MB |

Up to 0.9.3 that was half a second, once per module and per load, on the
thread that dispatches debug events: at the first breakpoint set in a stopped
session, or at the first module event when breakpoints were set before the
launch. What is left is the analyzer's set-up, which is still read for the
whole module: `.pdata` and the funclet links on x64 (65 ms, 13 MB for 422 648
functions), the import names and the pass over the routine names on x86. It is
not hidden behind a thread. Every later breakpoint costs its routine: 0.15 to
0.17 ms for an address in another routine of the large images, a microsecond
for the same address again. A breakpoint on an address outside every routine
of the provider builds the whole map then, at the old price, once.

What is still planted that should not be: a record the analysis cannot confirm
and cannot refute (34 682 of 2.79 million on the large x86 image, 2 108 of 2.88
million on the x64 one — mostly the bodies of anonymous methods without a MAP
and code behind an unexplained indirect jump, which are good code), and a
skewed record that happens to land on an instruction boundary, which no static
test tells from a good one. What 0.9.3 planted and is refused now: 1 415 records
on the x86 image and 500 on the x64 one (inside an instruction, in a table,
undecodable), beside the 1 192 and 682 zero-byte records it already refused.

**A unit's final `end.`.** On a 32-bit image the line record of a unit's final
`end.` points a few bytes past the unit's last routine, at nothing the program
executes. Most of those bytes are `$00` and were refused already. The rest
happen to decode -- `4F` is `dec edi` -- and a decode that nothing leads to
proves nothing either way: the record was "unconfirmed", and planted. It is
recognised by what it IS instead (`TRoutineAnalyzer.IsFinalEndOfUnit`, reason
`lvrFinalEndOfUnit`, verdict "not code"). All three conditions are needed:

1. the record lies outside every routine, after BOTH routine providers;
2. its line is the highest line of its source file among the module's records,
   and no record of that line lies inside a routine
   (`TModuleCodeMap.LastLineOutsideRoutines`);
3. the file is the unit's OWN source (`UnitA.pas` for a record of `UnitA`), and
   on x64 no record of the line lies in a function `.pdata` lists.

Condition 3 is what the large images added. The compiler numbers some
synthesised code of an instantiated generic PAST the end of the file it names
(`System.Generics.Defaults.pas:65506`, recorded in `System.Net.Mime`): the
highest "line" of that file, outside every routine without a MAP, and real
code. It is never in the unit's own file. On x64 one such record sits inside a
`.pdata` function, which has a proven entry and is analysed from it.

Why a refusal there cannot hide code: a statement of a unit's initialization or
finalization section, the section's closing `end.` included, lies INSIDE the
routine named after the unit on both bitnesses, so condition 1 excludes it; the
body of an anonymous method outside every routine is never on the last line of
the file that declares it, because the unit's `end.` follows it. What is
refused is a line on which the user can only have meant "the end of the unit",
and where the alternative is a `$CC` written into the bytes between two units.

Measured over the files with `DevTools\BreakpointPlanProbe -lastlines`:

| image | records outside every routine | last line of their file | taken by the rule | byte `$00` / no instruction / decodes |
|---|---|---|---|---|
| `TestTarget.exe` x86, with its MAP / without | 4 / 32 | 4 | 4 | 4 / 0 / 0 |
| `TestSubject.bpl` x64 | 29, 28 of them in a `.pdata` function | 1 | 1 | 1 / 0 / 0 |
| the other fixtures | 0 on x86; 0 to 28 on x64, all in a `.pdata` function | 0 | 0 | |
| x86, 530 MB, with its MAP | 2 075 | 1 425 | 1 421 | 827 / 17 / 577 |
| the same without the MAP | 14 740 | 1 427 | 1 421 | 827 / 17 / 577 |
| x64, 620 MB | 14 468, 13 388 of them in a `.pdata` function | 3, and 1 more in a `.pdata` function | 0 | |

So the rule adds 577 refusals on the large x86 image -- the records on bytes
that decode, which were planted -- and none anywhere else: on x64 a unit's
final `end.` has no record of this kind, and the three candidates there are
generic code under another unit's file, on zero bytes, refused as such. The six
x86 records on the last line of a file that the rule does NOT take are all
under another unit's file; two of them are the code numbered past the end of
the file (`Winapi.EdgeUtils.pas:65462`, `System.Generics.Defaults.pas:65506`),
which only the run without the MAP leaves outside every routine.

Checked against the sources: of the 1 421, the line reads `end.` in 1 201; the
source was not found for 102; in 2 it reads `finalization`, an empty
finalization section whose keyword line carries the unit's last record
(`Soap.WebServExp.pas:1944`, `JvThemes.pas:2207`) and which has no code either;
in 116 it reads something else, in sources edited after the binary was built
(six sampled: every one modified later than the executable and 9 to 24 lines
longer than the recorded line).

No fixture has such a record on bytes that decode, so the tests change the
byte -- in the reader for the decision function, in the live process for the
session (`FinalEndOfAUnit_OnBytesThatDecode_IsRefused`) -- and a hand-built
table holds the cases that must NOT be refused
(`FinalEndOfAUnit_Synthetic_OnlyTheLastLineOfTheUnitsOwnFileOutsideEveryRoutine`).

**When the analysis cannot answer yet.** Three situations, one behaviour: no
answer now (`pvNoAnalysis`, the fallback applies), nothing kept that would have
to be thrown away, and the breakpoints judged again when the answer exists.

- *A provider is still indexing.* A MAP builds its index on a thread of its
  own, and asked for its tables before that it WAITS, up to fifteen seconds
  (`TMapFile.RoutineRanges`). The analysis runs on the thread that dispatches
  debug events and must not: `BuildState` asks `IBackgroundIndexProvider`
  first, for the first provider and for the second alike, and does not touch
  the tables of one that is pending. With the second provider pending the map
  is built without it; with the first pending nothing is built. "Pending"
  means a worker is running that will publish the index
  (`TMapFile.BackgroundIndexingPending`). A `TMapFile` with nothing to index
  -- never loaded, a file that is not there, an empty file that cannot be
  mapped, a worker that ended without publishing -- answered "pending" for
  ever up to 0.9.3, and the module was never analysed; it is "not pending"
  now, its tables are empty and incomplete, and it falls under the next case
  (`IndexingPending_WithNoFileToIndex_IsFalse`).
- *The tables are incomplete.* A provider that is not indexing and still says
  it could not enumerate everything gives a map in which a missing record reads
  as "outside every routine". That map is not used. The module's state is kept
  WITHOUT it, so the tables are not read again for every breakpoint; the next
  change of the module's providers drops the state.
- *The image is not known to be relocated.* See the next paragraph.

`TLiveCodeAnalysis` remembers the modules it declined (`DeferredCount`). While
the session is stopped, `TDebugSession.Pump` asks every 250 ms whether one of
them can be analysed now (`TakeModulesThatBecameReady`, which looks at the
providers and builds nothing) and re-posts the breakpoints when one can -- only
while stopped, like the publication of prefetched symbols, because a re-post
rewrites planted bytes.

*The prefetcher's providers.* A module's analysis is built from the providers
it has at that moment, and a verdict given is answered again without looking.
The prefetcher registers a module's readers later, from the dispatch thread
(`PublishPrefetch`); `TModuleSymbolLoader.OnProvidersPublished` fires per module
that gained one, and the session forgets what the analysis built for it BEFORE
the re-post that follows. Without that, a module whose MAP a load hook had read
early kept the map built from the MAP alone
(`Analysis_ProvidersPublishedByThePrefetcher_AreUsedAtTheNextQuestion`).

**A module relocated after its load event.** An image with a dynamic base is
relocated when it is mapped. A fixed-base image mapped at its preferred base
needs no relocation. A fixed-base image whose preferred base is TAKEN is mapped
elsewhere and relocated by the loader after the debugger has seen its load
event and before its entry point runs: at the load event the absolute addresses
in its code -- every jump-table entry among them -- still assume the preferred
base. The analysis must not read it then, so the breakpoints planted at the
load event get the fallback: no copy in a funclet, and a record inside a table
of addresses (bytes that are not zero) is planted.

Two measured facts shape the fix:

- At the load event such an image is recognisable: the `ImageBase` field of its
  mapped header names another address than the one it is mapped at.
- That field is NEVER rewritten. It says the preferred base at the entry point
  and at every later stop, on both bitnesses. Nothing read from the image tells
  "not yet relocated" from "relocated".

So the engine watches (`TWinDebugger.WatchModuleRelocation`): for such a module
it plants a one-shot on the entry point, the first moment at which the image is
relocated and none of its code has run. When it fires
(`ModuleReachedItsEntryPoint`) the session is told (`TOnModuleRelocated`, the
third hook of `IBreakpointPlacement.SetSourcePlantAdvice`): it marks the module
relocated (`TLiveCodeAnalysis.MarkRelocated`), forgets what was concluded about
it and re-posts the breakpoints, which the engine plants before the thread is
continued -- as at a load event. The thread is not reported stopped. Costs one
debug event per such module and load; an image with a dynamic base, which is
every image a current toolchain produces by default, pays nothing.

A module of that kind that was already loaded when the session ATTACHED is
relocated by definition and is marked at once. One with no entry point is never
marked: there is no moment to hang the check on, and it keeps the fallback.
The mark goes with the unload (`ModuleUnloaded`), not with a mere change of
providers. Fixture: `BreakpointSampleLib.dll` (`{$IMAGEBASE $3A000000}`,
`{$DYNAMICBASE OFF}`), loaded by `BreakpointSample -lib` after it has reserved
that address; `ModuleRelocatedAfterItsLoadEvent_IsJudgedAgainAtItsEntryPoint`.

**A line emitted twice gets a breakpoint in each copy (x64).** dcc64 emits a
`finally` block twice: inline, for a plain pass through `try..finally`, and as
a funclet the exception dispatch (and `Exit`) calls. The line has a record in
each, and a line-table provider answers with ONE address per line, so a
breakpoint in a `finally` block stopped on one path only — and a block that
only an exception ever runs had a verified breakpoint that never fired.

The rule (`TLiveCodeAnalysis.CopiesOf`, registered by
`TWinDebugger.AddCopiesOfSourceBreakpoint`): `.pdata` divides a routine into
its body and its funclets. For the record a provider answered with, each OTHER
piece of the SAME routine that holds records of the same file and line
contributes one more breakpoint, on its lowest record. Three things follow:

- Records in the same piece are never copies of each other. A `for` line has
  two records as well — the initialisation and the loop-back test — both in
  the body, and a breakpoint on it keeps stopping once per entry into the loop.
- Only the lowest record of a piece. A `for` line inside a `finally` block has
  four records, two in each copy; the breakpoint goes on the initialisation of
  each.
- Another routine holding the same line (a generic instantiated twice) is not
  a copy. That is the old behaviour, unchanged: one instantiation is bound.

A copy is a record of its own (`TBreakpointRec.IsCopy`): same file, line,
condition and log message, and one hit count with the record it copies (see
"One byte, several records"). Copies come from the analysis of the live image,
so a breakpoint registered before the startup break gets them when
`ApplyAllBreakpoints` plants it.

A line never gets two records on one address. `DoSetBreakpoints` receives one
candidate per line-table provider, and a second provider can name the very
record that was just registered as the first one's copy (a MAP that answers
with the funclet where TD32 answers with the inline block). A candidate for
which a record of the same file, line and address exists is skipped
(`SourceRecordExists`); comparing candidates with each other, as before, missed
it, and the second record logged every logpoint twice
(`SecondProviderNamingTheCopy_DoesNotGiveTheLineASecondRecord`).

On x86 there is nothing to copy: dcc32 emits a `finally` block once, the plain
path falls into it and `System.@HandleFinally` calls the same code
(`Win32_FinallyBlock_StopsOnBothPathsAtOneAddress`).

A stop in a funclet is a stop in a function of its own, whose `rbp` is not the
routine's: what it shows is in "Local variable readout", "Frames whose locals
are not at rbp".

**The `end;` of a routine with an implicit finally stops on the plain path
only, and that is a decision (0.9.4).** The cleanup of managed locals is a
`finally` block the compiler writes; its line is the routine's `end;`. dcc64
emits it twice like any other, but the funclet has NO line record: the `end;`
line has one record, in the body (measured on `BreakpointSample`,
`ImplicitFinally`). A copy there could be derived -- the scope table of the
routine names the funclet and the range it protects, and the record covering
the end of that range is the inline cleanup -- but it is not planted, for
three reasons:

1. Nothing in the debug information ties that funclet to a source line. For a
   written `finally` line the copy is a line record of the same file and line;
   here it would be an inference from the exception tables, unmeasured on real
   binaries, and a wrong inference stops the user on a line that is not what
   is running.
2. What runs there is not a statement of the user's. On the exception path
   the routine never reaches its `end;`: execution left it at the `raise` or
   at the call that raised, and the dispatcher runs the cleanup while it
   unwinds. A breakpoint on `end;` is set to look at the routine as it
   returns; a stop in the middle of an unwind, from which a step leads into
   the RTL's dispatch and not to the caller, is another thing under the same
   line.
3. The written `finally` line is different in exactly that: the user's own
   statement runs on both paths, and a breakpoint that misses one of them
   misses a statement.

The two bitnesses agree in this: on x86 too a breakpoint on such an `end;`
stops on the plain path only: the exception path does not pass through the
first byte of the line's record, which is where the breakpoint is (measured on
`BreakpointSample`; the opposite had been assumed, on the grounds that dcc32
emits a finally block once). `EndOfARoutineWithAnImplicitFinally_StopsWhereTheCompilerPutItsLine`
pins one stop on each bitness, so that a change is a decision and not an
accident. Should the second stop ever be wanted on x64, the derivation above
is where to start, and a stop there shows the right locals since 0.9.4.

**A module mapped below the executable.** The engine's addresses are relative
to the main image (`RvaToVA`, `VAToRva`), and a module's providers answer
shifted by `Base - exeImageBase`. For a module mapped UNDER the executable
that difference wraps, so the whole RVA space is taken modulo 2^64 and both
conversions wrap on purpose, in every build. Up to 0.9.3 `VAToRva` answered 0
for an address under the image base: a breakpoint there bound and fired (the
forward direction wrapped), but the stop had no source line, a step did not
know the line it started on, and the x86 call-site proof declined the address
outright. `RvaToVA` in turn raised `EIntOverflow` for such a module in a build
with overflow checking, which is the adapter and nothing else. Which modules
land there: a fixed-base DLL the loader had to move (low on x64), and any DLL
without a dynamic base under an executable that has one. Fixture:
`LowModuleSample.exe` (`{$IMAGEBASE $60000000}`, no dynamic base) loads
`BreakpointSampleLib.dll` (`$3A000000`) without taking its address first, so
the DLL is under the executable on both bitnesses and in every run
(`StopInAModuleMappedBelowTheExecutable_HasItsSourceLine`). The 35 call sites
of `VAToRva` all pass the result to a provider lookup, a comparison within one
routine, or `RvaToVA`; the two that tested "below the image base" first
(`NearestInstructionBoundaryBefore`, `FunctionEntryOf`) now refuse only the
image base itself.

### A condition that will not evaluate STOPS, and says why

`TBpEvaluator.Decide` (`BreakpointEval.pas`) gates a fired breakpoint on
condition → hit count → logpoint. Three outcomes matter here, and one of them
used to be silent:

| Condition | Decision |
|---|---|
| evaluates non-zero | stop |
| evaluates zero | resume |
| **cannot be evaluated at all** | **stop**, carrying the reason |

The last row used to resume. That policy optimises for the wrong failure: a
breakpoint that never fires is indistinguishable from a code path that is never
reached, and the user acts on the wrong conclusion. Stopping too often is a
nuisance they see and fix in seconds. It is also what the Delphi IDE does — a
message box, then a stop — so it is the behaviour this audience already expects.

The hit-count gate is deliberately **skipped** on that path: a hit condition
such as `%100` would otherwise swallow the very stop that reports the fault.

The reason travels out of the core as `TStopInfo.BreakpointConditionError` (and
`TCompactSnapshot.BreakpointConditionError`, so the MCP snapshot carries it as
`breakpointConditionError`). The DAP frontend puts it in the `stopped` event's
`description` / `text` — the inline widget where exception and watchpoint stops
already explain themselves, VS Code having no modal equivalent of the IDE's
message box — and emits a Debug Console line **once per breakpoint per session**
(keyed on breakpoint VA + condition text, so editing the condition re-announces
it). The stop itself repeats for as long as the user keeps continuing; the
explanation does not need to.

That console line is a fourth output kind, `okNotice`. `okDebugger` diagnostics
go to the Output channel, which is exactly where this would be buried: a notice
is the debugger complaining about something the USER wrote, so it belongs beside
their program's own output.

### The verified-state event reports BOTH directions

`TDebugSession.NotifyBreakpointFlips` re-derives every stored spec's line against
the current providers, compares it with `FBpVerified` and fires
`OnBreakpointChanged` on a transition. `TDapServer.SessionBreakpointChanged` is
the single re-colour path: it maps `file|line` back to the numeric id VS Code was
given and emits the DAP `breakpoint` / `changed` event.

It used to fire only on the transition TO verified, and `HandleDllUnloaded` only
reposted ADDRESS breakpoints. So a source breakpoint in a package unit went solid
when the package loaded and stayed solid after it unloaded — the debugger
claiming a breakpoint was armed when its line no longer resolved at all.
`HandleDllUnloaded` now calls `NotifyBreakpointFlips` as well, and the event
carries `Verified` through to the DAP body. The unverified transition also
emits a diagnostics line: a marker turning grey in a gutter nobody is looking at
is easy to miss, and its effect — execution running straight past the line — is
otherwise indistinguishable from the line never being reached.

### Address breakpoints (DISASSEMBLY_PLAN.md increment 5)

A second breakpoint IDENTITY alongside `(SourceFile, Line)`: `(ModuleName, Rva)`,
where `ModuleName` is the friendly lowercase file name (`''` reserved at the
ENGINE layer only, for the main exe — see the trap below) and `Rva` is the
offset from THAT module's own base, resolved once from the caller's absolute
address against `TDebugSession.GetModules` (the same table `disassemble`'s
symbolication already uses).

- `TBreakpointKind` (`bkSource` / `bkAddress`) on both `TBreakpointRec`
  (engine) and `TSessionBreakpoint` (session), defaulting to `bkSource` so
  every pre-existing code path is unaffected.
- **Refuse, never plant unresolved.** An address inside a module that is not
  currently loaded cannot be attributed to anything and is refused outright
  (`Verified=False` + a reason) — unlike a source breakpoint, there is no
  "register now, plant later" pending state for an address breakpoint.
- **Rebind on reload reuses the source-breakpoint mechanism's SHAPE, not its
  code.** `TDebugSession.RepostAddressBreakpoints` (called from
  `SetAddressBreakpoint`, `RemoveAddressBreakpoint`, `HandleDllLoaded` and
  `HandleDllUnloaded`) re-derives `Verified`/`Address`/`Message` against the
  CURRENT module table and reposts each affected module's whole address-bp
  set to the engine (`ckSetAddressBreakpoints` → `TWinDebugger.
  DoSetAddressBreakpoints`, which mirrors `DoSetBreakpoints`: clear this
  module's existing address breakpoints first, then resolve the module's
  LIVE base — `FImageBase` for `''`, `FDllBases` otherwise — and plant, or
  drop the whole spec silently if the module cannot be resolved right now).
- **Module unload needed no new engine code.**
  `TWinDebugger.HandleUnloadDll`'s existing VA-range unplant sweep is
  kind-agnostic and already removes an address breakpoint's plant when its
  module unloads; only the SESSION-level `Verified` flag needs updating
  (`HandleDllUnloaded` → `RepostAddressBreakpoints`), because the identity
  `(ModuleName, Rva)` survives the unload and rebinds on the next load of
  the same module name — proven with `TestPackage.bpl`'s existing
  `--reload-package` load/unload/load lifecycle (`AddrBp_Bpl_UnloadReload_
  Rebinds` in `DebuggerTests\DebugSessionTests.pas`).
- **Trap: the main-exe module-name sentinel differs between layers.** The
  ENGINE's own convention for "the main exe" is `''` (`FDllBases` is
  populated only for runtime-loaded DLLs/BPLs by `HandleLoadDll`, never for
  the main exe, whose base comes from `FImageBase` instead — checked
  separately everywhere else in the engine). The SESSION's `GetModules`
  names the main exe by its real lowercase filename instead, for sensible
  reporting. `TDebugSession.EngineModuleNameFor` is the ONE translation
  point between the two conventions, used wherever a `TAddrBpSpec` is built
  for the engine. Missing this translation resolves the address FINE at the
  session layer (`Verified=True`) while the engine silently drops the plant
  — caught by the first positive test in this increment, not by inspection;
  full detail in `DISASSEMBLY_PLAN.md` "Verified in increment 5".
- **DAP**: `setInstructionBreakpoints` replaces the WHOLE address-breakpoint
  set on every call (per the DAP spec — there is no per-file scoping for an
  instruction reference), using `FInstrBpIds` to remove exactly what the
  PREVIOUS call planted before adding the new list (mirrors `FDataBpOwnIds`'s
  role in the MCP server for data breakpoints). Capability
  `supportsInstructionBreakpoints: true` is a pure SERVER→CLIENT
  advertisement with no corresponding CLIENT-declared capability to check
  (unlike `supportsInvalidatedEvent`), confirmed against the DAP spec.
- **MCP**: `set_breakpoint_at_address` (singular ADD/idempotent-replace,
  keyed by the resolved `(module, rva)`) and `remove_breakpoint_at_address`.
  See `MCP_SERVER.md`.

Hit lifecycle:

1. `EXCEPTION_BREAKPOINT` at `ExceptionAddress = VA`. `RIP` is already
   `VA + 1`.
2. If the thread owes exactly this address a re-arm, it trapped on it
   before its single step: see "Persistent breakpoint re-arming" below for
   the two cases.
3. Otherwise, find the breakpoint, `SuspendInt3At(VA)` (the program's
   byte back for every record at the address), set `RIP := VA`, record
   `FStoppedTid`.
4. One-shot: delete from list. If it matched a pending step-over /
   step-out target, fire `srStep`; if `FStopAtEntry`, fire `srEntry`.
5. Persistent: arm the thread's pending re-arm (`ArmPendingRearm`, which
   sets TF), count the hit and put every persistent record at the address
   to the host, fire `srBreakpoint` when one of them stops. That thread's
   next single step replants (`RearmInt3At`).

## Stepping

**Per-thread targeting.** A step command carries the thread to step
(`TCommand.ThreadId`, 0 = the currently-stopped thread). The DAP `next`/`stepIn`/
`stepOut` handlers read `Args.threadId` (validated against the live thread set);
the MCP `step_*` tools read a `threadId` arg; both pass it through
`TDebugSession.Step*`. In the debug loop the step case resolves `StepTid`
(`Cmd.ThreadId` else `FStoppedTid`) and reads RIP/RSP, arms TF, and computes the
return address for THAT thread. `FreezeThreadsForStep(StepTid)` then
`SuspendThread`s every other thread before the resume, so only the stepped thread
runs during the single-stepped (trap-flag) phases — the Win32 debug API resumes
all threads on `ContinueDebugEvent`, but the explicit suspend survives it.
`ReportStopped` is the single choke point that thaws them
(`ThawStepFrozenThreads`) on every stop path. Threads born mid-step are frozen
(`HandleCreateThread`); a thread that exits is dropped from the freeze set, and if
the stepped thread itself exits mid-step everything is thawed to avoid an
all-frozen deadlock.

**The freeze holds for the whole step; a detected deadlock releases it.** The
freeze covers stepped-over calls too -- a callee that computes for seconds
keeps the other threads frozen for those seconds, which is the contract "one
thread at a time". It is given up only when the stepped thread is shown to be
waiting for a frozen one, in two tiers checked from `ProcessOneEvent` whenever
a frozen step produces no event (`CheckStepIsolation`, every 250 ms):

1. *Precise* -- Wait Chain Traversal (`advapi32`: `OpenThreadWaitChainSession`
   / `GetThreadWaitChain`, out-of-process, critical sections included) on the
   stepping thread. If the chain ends on a thread this step froze, the freeze
   is the deadlock: released at once, and the announcement names the lock kind
   and the thread ("a critical section held by thread N, which this step
   froze"). The call runs on a helper thread (`TWctProbe`) because it was
   measured to block for a minute on a thread that is just waking up; the pump
   asks and reads, never waits.
2. *Heuristic* -- a wait with no owner the OS can name (an event, a semaphore,
   I/O): once the stepping thread has consumed no CPU (`GetThreadTimes`) for
   `stepIsolationReleaseMs` -- default 3000, deliberately high because a
   stepped-over call may legitimately wait on a slow external event -- the
   others are released. A CPU-bound callee keeps accruing time and never
   triggers this.

Configuration: the launch/attach attributes `stepIsolationReleaseMs` (number;
`0` = never release, strict; negative = never freeze) and `stepIsolation`
(`"auto"` | `"none"`, the IDE's behaviour), the same names as MCP arguments
of `launch_debuggee` / `launch_project` / `attach_to_process` /
`attach_to_project`; resolved by `ResolveStepIsolation` (`DebugSessionTypes`)
into `TWinDebugger.SetStepIsolation`. Every release is announced once through
the engine's `OnNotice` event (the debugger's own output: the "Delphi Debugger"
channel and MCP `get_debugger_output`), and `ckPause` releases everything
before `DebugBreakProcess` (`HandleCreateThread` also leaves the break-in
thread alone while a pause is pending). After a release the threads are frozen
again when the step's resume breakpoint lands and single-stepping continues.
**The switch.** The detector can be turned off for the rest of a session --
the user who is debugging the contention itself wants the others to stay
frozen -- through the custom request `delphiSetStepIsolationRelease`
({`enabled`?, `releaseMs`?}; no `enabled` = toggle; the reply carries the
resulting `enabled` / `releaseMs` / `frozenPerStep` and a one-line `text`),
wired to the Call Stack title-bar button next to the raw-stack toggle, and
through the MCP tool `set_step_isolation_release` (state
in `get_debug_session_status.stepIsolation`). OFF = `EffectiveStepReleaseMs` 0:
`CheckStepIsolation` runs neither tier. ON = the configured threshold, or one
given with the switch, or the default when the configuration was strict (0
starts OFF). `stepIsolation: "none"` leaves the switch meaningless and the
text says so. The switch is read on every probe, so turning it ON during a
stalled strict step releases that step. `DescribeStepIsolation` (DebugSession)
is the one sentence per state both frontends show. The button shows the state
itself: a VS Code command has one icon and one title, so there is one command
per state (`toggleStepIsolationRelease` while ON, unlock icon;
`enableStepIsolationRelease` while OFF, lock icon; `stepIsolationNoneInfo`
under "none", crossed circle), and the manifest picks the visible one by the
context key `delphiStepAutoRelease` (`'on'` | `'off'` | `'none'`), which the
extension's `StepIsolationTracker` publishes from the adapter's custom event
`delphiStepIsolation` -- sent when a launch or attach succeeds and after every
change -- and from the reply to a toggle.
The freeze was never what scoped the LANDING: `FStepTid` does -- a transient
step breakpoint or the step's target one-shot reached by another thread is
stepped off and re-armed (`StepTargetHitByOtherThread` →
`RearmStepBpAfterForeignHit`), and a persistent user breakpoint at the step's
target hit by another thread is that thread's breakpoint, not the step landing.
No single step of another thread decides the step either: the single-step case
drops every single step whose thread is not `FStepTid` right after re-planting
whatever that thread owed, before any step mode looks at it. Two kinds arrive:
the re-arm of a breakpoint the thread ran through (a logpoint, a false
condition), and the trap flag of a step of the thread's own that another
thread's breakpoint stop cut short, whose next single step comes in during the
next step of another thread. The second used to be judged as the step's
landing and ended it on the wrong thread
(`StepInto_FromABreakpointOtherThreadsRunThrough_LandsOnTheSteppedThread`,
3 runs of 3 with the guard on the re-arm path only).
Found 2026-09-06 as `F10` on `Application.Initialize;` hanging forever (the
callee waits on a worker the step froze; Pause could not break in because the
break-in thread was frozen as well); the freeze had behaved this way since the
initial import. Fixtures: `RunStepWaitFixture`, `RunStepCpuFixture`,
`RunStepCsFixture` in `TestTargetCore.pas`; tests `StepOver_*` in
`DebugSessionTests.pas` (x64 and Win32).

The persistent-BP re-arm is kept per thread (`FPendingRearms`, keyed by thread
id), so stepping a different thread neither steals nor drops another thread's
pending re-arm, and neither does a hit on another thread. After the step,
the single-step handler sets `FStoppedTid := StepTid`, so run control keeps
targeting the stepped thread. (`ResumeTid` — the thread whose pending event is
released — stays the event thread, not `StepTid`.)

Three modes plus a none state:

- `smOver`: **range-based single-step.** Capture the current function's start
  RVA (`RvaToFunctionStart` → `FStepFuncStart`) and the start source line, then
  enable TF. On each single-step:
  - **Inside the function, not at its entry RVA** (`RvaInStepFunc` and
    `Rva <> FStepFuncStart`): a new source line is the landing → stop; otherwise
    keep single-stepping.
  - **Outside the function, or back at its entry RVA** (a recursive self-call):
    the RSP delta across the single instruction that crossed the boundary tells a
    CALL (pushed a return address → RSP decreased) from a RET (popped → RSP
    increased). On a call, plant a one-shot resume BP at `[RSP]` (the return into
    the function) and run full-speed; when it fires, resume single-stepping. On a
    return, the step completed in the caller → stop.

    That `[RSP]` read is **one TARGET pointer wide** (`ReadTargetPointer`), and
    the resume-SP guard advances by `TargetLayout.PointerSize`, not a literal 8 —
    the width the matching RET pops. Reading 8 bytes on a 32-bit target splices
    the next stack word into the high half; observed in the field as a resume BP
    planted at `$5196C430B5AA25BC` (low half the real return address, high half an
    unrelated `rtl290.bpl` address), which failed to plant and let the step-over
    run free. The step-over FALLBACK path (import thunk / no function range)
    validates its return address with `IsPlausibleReturnAddress`, the same guard
    `smOut` uses, so a bad unwind degrades to single-stepping instead of patching
    an INT3 into an arbitrary byte.

  The per-step decision lives in one place (`HandleSmOverStep`), called from the
  single-step handler for every single step of the stepping thread, a
  persistent breakpoint's re-arm single step included. That matters: when the
  step starts on a line that carries a user BP, the re-arm runs the line's
  `call` and lands at the callee **entry** — `HandleSmOverStep` must evaluate
  there (where `[RSP]` is still the return address); one more blind step would
  be past the callee's prologue push and read a corrupted `[RSP]`, planting the
  resume BP on a stack address and running free. A step over BY RETURN ADDRESS
  (the fallback below, `FStepOverVA <> 0`) never single-steps: a single step
  then is the re-arm of the breakpoint the step started on, and it continues
  without judging. Handed to `HandleSmOverStep`, it was judged with the
  function and stack pointer of an earlier step and the step stopped one
  instruction into the system DLL
  (`StepOver_FromABreakpointOnAnImportThunk_LandsInTheCaller`). Nor does a
  range step that is RUNNING TO ITS RESUME BREAKPOINT (`FStepResumeVA <> 0`):
  the stepping thread runs free in the callee, and a single step of it then is
  the re-arm of a breakpoint it met there that did not stop (a logpoint, a
  false condition). Judged as a range step from inside the callee, `[RSP]` was
  taken for a return address and the step stopped inside the callee (x64 `Outer`
  with a logpoint in `Inner`, `StepOver_ACallWhoseCalleeMeetsABreakpointThat...`).
  The rule's other half: when a user breakpoint occupies the resume address,
  `PlantStepBp` plants nothing there, and only that breakpoint's hit can end the
  run. If it stops, it ends the step as a breakpoint stop (as before). If it
  does not stop, its hit by the stepping thread at or above the stepped frame's
  stack pointer (not a deeper recursion returning to the same site) IS the
  resume landing (`StepResumeLandsOnBreakpoint` → `LandOnStepResume`, the same
  code as the resume one-shot's). Without it the step, which no longer judges
  that run's single steps, ran free; before either rule it went on
  single-stepping and, from a line of one call before a line of one
  instruction, landed a line too far
  (`StepOver_ToAReturnAddressThatCarriesABreakpointThat...`). When a resume BP fires, the return address is re-checked for a
  new line first: a line that is a single parameterless call (`Foo;`) returns
  straight onto the next line's `call`, and stepping that instruction blindly
  would step over it too, chaining through the whole block.

  **A `rep` string instruction is stepped as one instruction.** Under the trap
  flag it traps once per iteration with the program counter still on it, so a
  step into gave up after 10 000 events in the middle of the instruction and a
  step over took one event per byte moved. Every step that would set the trap
  flag again at such an instruction (`KeepSingleStepping`: `smInto`, the range
  step over, the resume landing's single-stepping) runs to the instruction
  after it on a one-shot instead (`StartRunPast`), and the landing there is
  judged as the single step that completed it (`FinishRunPastAt` →
  `JudgeSingleStepLanding`). A record already at that address (a user
  breakpoint) ends the run with its own hit; one that does not stop is still
  the step's landing, judged there and not put to the host ("Persistent
  breakpoint re-arming", "What the run's end can meet").

  Membership is decided by RVA range, **not** by RSP magnitude, so stepping from
  a function's `begin` (entry RSP, before the prologue allocates the frame) works
  — the earlier RSP-recursion-guard approach treated every post-prologue
  same-frame line as a deeper recursive frame, skipped them all, and ran free out
  of the function (the debugger appeared to freeze). Following the actual taken
  branch also means a not-taken `if cond then raise` can no longer let execution
  run away.

  **Raise during step-over:** a `raise` does not return to the call's return
  address — it unwinds into this function's `except`/`finally` handler. When a
  genuine unwinding exception (Delphi raise / access violation) passes through
  while a run-to-return is in flight, `PlantInFuncStepBps` arms one-shot BPs on
  every line of the stepped function (binary-search to `FStepFuncStart` in the
  sorted line RVAs, then a windowed forward scan — cost is the function's own line
  count, never the whole program) so the step lands on the handler. Armed once per
  step, only for real unwinds, never for first-chance noise.

  `FStepBpVAs` tracks the transient one-shot BPs (resume + raise-catch);
  `ClearStepBps` drops them on the landing, on a user BP that pre-empts the step,
  or on an exception. A re-arm single step is judged like any other, so the
  step goes on (trap flag set again) or lands exactly as after any single step
  — stepping off a line that carried a persistent BP never runs free. Fallback
  when the function range is unavailable (import thunk, publics not yet
  parsed): the caller's return address, else `smInto` single-step.
- `smInto`: enable TF, walk single-step events until the source
  location changes or a 10000-step safety cap fires. The "from"
  source location is captured before the first step.

  **Sourceless code pivots to the return address, and the landing there is
  judged.** A single step that lands where no line exists (a system DLL, a DLL
  or package without line info) runs to the caller's return address on a
  one-shot (`smOut`, `FStepOverVA`, and `FStepIntoReturnVA`). That address is
  usually in the MIDDLE of the line the step started from: on
  `if IsModuleEnabled('X') then` the call returns to the `test`/`jz` of the
  same line. It used to be reported as the step's landing -- the same line at a
  later address (field test, Vega, both bitnesses). Now `StepIntoReturnLanding`
  judges it like a single step of the step into: back on the from-line, the
  step goes on single-stepping (`smInto` again, threads frozen again) to a new
  line; anywhere else it is the landing. All three paths a one-shot landing
  takes call it (the one-shot hit, a user breakpoint at the address,
  `StepTargetLandsAt`).

  **An import thunk is not a landing.** The compiler gives the thunk of an
  `external` declaration (`jmp [IAT]`, `FF 25`, `48 FF 25` on x64) the line of
  that declaration, so a step into `NoDebugAdd(2, 3)` stopped ON the
  declaration. A landing whose instruction jumps through memory is stepped
  through (`IsJumpThroughMemoryAt`): the next landing is the routine it jumps
  to -- its first statement when it has source (a DLL or package with line
  info: the step ENTERS it), else the pivot above. Test:
  `StepInto_ALineThatTestsACallsResult_LandsOnTheNextLineOrInTheCallee`
  (`StepLandingSample -callresult`: NoDebugLib.dll, kernel32, and
  BreakpointSampleLib.dll with line info; stepped onto each line and from a
  breakpoint on it).

  A thunk without a line (its module's symbols are not there yet, or it has
  none) is stepped through like one with a line: it used to pivot, and a call
  from a package without line info into one that has it was stepped over.

  **"No line" is not taken for an answer while the line may be on its way**: see
  "A step into a module whose symbols are on their way" below.

  **An interface call is stepped through its adjustor stub.** An interface
  method table points at stubs that correct `Self` from the interface to the
  object and go on to the method. They have no line, so the step used to pivot
  and step over the method. `GoesThroughInterfaceStub` keeps single-stepping in
  one until it is left; what comes next is judged like any landing, so a method
  without source still ends on the next line. Recognition is in two parts:
  - *The code* (`InterfaceStubs.pas`, `DecodeInterfaceStub`): every shape dcc64
    and dcc32 emit, and nothing else. `Self` is in `rcx`, in `eax` (register
    convention) or at `[esp+4]` (the others); the offset is one byte or four; the
    method is reached by a direct jump, through the VMT (virtual) or through the
    RTL's lookup (dynamic), whose own code is passed over as part of the stub.
  - *The caller's intention* (`MethodTableHolds`): the reference in that
    register or slot must point at a method table that holds the address the call
    went to. Code that merely starts like a stub fails this.

  Tests: `InterfaceStepTests.pas`.

  **Entry-preamble skip.** A callee's ENTRY address already maps to a source
  line, so the "new source line" test is satisfied by the callee's very first
  instruction — before its prologue has established the frame and before the
  register arguments (RCX/RDX/R8/R9, XMM0..3) have been spilled to their home
  slots. Reported there, `Self` and every by-register parameter are read out of
  the CALLER's frame: plausible values, correct-looking types, no warning. So
  when a would-be landing is still inside the entry preamble, the step runs on to
  `FunctionBodyStartVA` instead — a one-shot BP + full-speed resume, reported as
  a step by the existing run-to-`FStepOverVA` path (single-stepping would dive
  into the sourceless RTL helpers a preamble may call). Breakpoints were never
  affected: they bind to the line-table address of the statement, which is
  exactly the address this computes. A routine without a preamble has nothing
  to run past: its entry record is its first statement ("Breakpoints", "The
  record at a routine's entry"), and `FunctionBodyStartVA` answers 0 for it.

  `FunctionBodyStartVA` derives the boundary from the binary, never from
  instruction guessing: `.pdata`/`UNWIND_INFO` gives the function's exact extent
  and `SizeOfProlog`, and the line table gives the real boundary — the first
  address inside the function whose line record differs from the ENTRY's record.
  `SizeOfProlog` alone is **not** enough: it covers only the unwind-relevant
  frame setup (`push rbp; push regs; sub rsp,N; mov rbp,rsp`), while Delphi's
  `mov [rbp+home],rcx` argument spills come after it and are attributed to the
  routine's `begin` line. When no differing record exists (a routine written
  entirely on one line) the prologue end is used, which for a leaf/frameless
  routine (`SizeOfProlog` 0, as for a chained `UNWIND_INFO`) is the entry itself —
  so a routine with no prologue still stops at its first instruction. No unwind
  info, unreadable memory or an unknown `UNWIND_INFO` version all yield 0 and the
  step falls back to the previous behaviour.
- `smOut`: call `CallerReturnAddress` (`StackWalk64` consumed once for
  the current frame, then once for the caller; the second
  `AddrPC.Offset` is the resume RIP). The result is accepted only if
  `IsPlausibleReturnAddress` holds (executable, inside a module dbghelp
  knows) — without unwind info `StackWalk64` returns whatever `[RSP]`
  held, and planting an INT3 on that would patch unrelated data. Plant a
  one-shot INT3 there. Reading `[RSP]` directly is **not** correct — only
  at function entry, before the prologue moves RSP.

  Fallback when no caller can be found: `smInto` single-step, but with
  `FStepFromLoc` seeded and `FStepMinSP` set to the current RSP. The
  single-step stop is accepted only at a strictly HIGHER RSP, i.e. once
  the frame really was left. Without both, the first trap satisfied the
  new-line test a few bytes into the same function and a failed step-out
  reported success.

### A step into a module whose symbols are on their way

A step is decided by asking whether an address has a source line. While the
background prefetcher is still reading the module (or has finished and not
published), nothing registered knows the line, and "not yet" was read as "no":
a step into the first routine of a package just loaded stepped over it.

**The step is parked.** When a landing has no line and the module it is in has
lines on their way, the engine keeps the debug event of the landing
(`FSymbolWait`, `BeginSymbolWait`) instead of continuing it. For the program
that is an ordinary stop: the kernel lets none of its threads run, so nothing
can pass a breakpoint, deadlock or change. For the engine it is an ordinary turn
of the loop: `ProcessCommandsAndOneEvent` takes commands and
`WaitForDebugEvent` times out after 10 ms. The session's state stays `running`,
since no stop was reported. Each turn (`CheckSymbolWait`) asks again; when
nothing is on its way any more, the session has published what there was, and
the landing is judged from the start, as if it had just been read. A failed or
cancelled load ends the wait like a successful one, and the address is then
sourceless code.

**Who is asked.** The engine knows nothing of modules' symbol files: the session
gives it `TModuleSymbolLoader.LineSymbolsPendingFor` (`ISymbolWaitTarget
.SetSymbolWaitAdvice`, `DebugTarget.pas`). True only when

- the address is in a module claimed by the prefetcher, or in one whose `.map`
  is still being indexed in the background, or in one nobody has read (the
  prefetcher is off: `LoadIfUnread` then reads it on the spot), AND
- a source of LINES exists for it: TD32 in the binary (`Td32DataPresent`: the
  headers and the trailer, nothing mapped), a usable `.tds`, a `.map`, JCL data.
  A `.rsm` and a `.dcp` hold no lines. Answered once per module.

A module the OS owns is never claimed, and one without debug information fails
the second condition: neither waits, whatever the worker is doing. An address
that has a line is never asked about, so a step that meets no such module pays
nothing. A request still in the queue moves to its head (`Prioritize`).

**Where it applies.** Every place that ends or directs a source-level step:

| place | what is parked |
|---|---|
| step into, a landing without a line (a call, an import thunk's target, a virtual method, a `ret`), also from the re-arm of a breakpoint on the line | the single-step landing (`LandingWaitsForSymbols`) |
| step over / out returning into such a module, and the return from sourceless code of a step into | the landing (`LandOnStepTarget` → `StepTargetWaitsForSymbols`): the address was right before too, but it was reported without a line, and a step into could not tell "still on the from-line" |
| step into / over asked for at a stop inside such a module | the command (`CommandWaitsForSymbols`): it needs the line it starts from and the routine's line range |
| step at an exception stop | nothing: it is REFUSED, naming the module, when a frame that may hold the handler is in one (`DescribeUserCodeAt`). The stop is reported already, and the user can step again |
| instruction steps | nothing: they need no line |

A step into the call that LOADS a module does not wait: `LoadLibrary` is the
system's code, the step runs to the return address, and the module's
initialization runs free, as with its symbols read.

**During the wait**

- *Pause* reports a stop (`srPause`) where the step stands, at once: there is no
  thread to break in with, and none is needed.
- *Terminate, disconnect, detach* go through `Terminate` / `Detach` as at a
  stop, and cancel the parse in progress.
- *Breakpoints* are planted and removed as at a stop. Continue and further steps
  are dropped, as during any step.
- *Other debug events* cannot arrive: Windows delivers the next one after the
  event held is continued. They are handled then, in order.
- *Step isolation* keeps the other threads suspended; its deadlock check is
  skipped (nothing runs, so nothing is stuck) and its clock starts again at the
  end. The same for the watchdog of `holdThreadsAtBreakpoints`.
- The front ends are told (`TDebugSession.OnSymbolWaitChanged`, `SymbolWait`):
  the adapter puts "the step waits for the symbols of X (Pause stops here)" in
  its progress title, the MCP server adds `waitingForSymbols` to the status and
  to the snapshot a timed-out `step_into` answers with.

**No upper limit.** Every request gets an outcome, so the wait ends when the
worker does; the module is at the head of the queue, so it waits for at most the
one being parsed and its own (each at most some seconds, see "Symbol
prefetcher"). A limit would bring the defect back for exactly the packages large
enough to reach it, and Pause is always there.

Tests: `PendingStepTests.pas`, `TEST_CATALOG.md` section BB.
`TSymbolPrefetcher.HookForTests` holds the worker; `TWinDebugger
.SymbolWaitOffForTests` is the negative control. Neither is assigned by a
shipped program.

### Stepping at an exception stop

At a first-chance exception stop there is no "next source line": the faulting
instruction is not going to complete, and the flow of control that continues
from here is SEH dispatch. So **all three source-level step kinds mean the same
thing there** — run to the first `except` or `finally` block up the stack that
actually receives the exception, and land in the USER's source. Mode
`smToHandler`.

**Why it was broken.** `HandleException` parks such a stop with
`FPendingContinueStatus := DBG_EXCEPTION_NOT_HANDLED` so the program's own
handler still runs — and the three step command handlers each overwrote it with
`DBG_CONTINUE` before resuming. `ckContinue` consumed it correctly (which is why
an unhandled AV still terminated the process as it should) while every STEP
swallowed the exception. For a hardware fault that re-executes the faulting
instruction, which faults again: the reported symptom was the same exception
logged forever. The three handlers now **consume** the status the way
`ckContinue` does, and a step at such a stop never reaches them anyway.

**The mechanism is a one-shot breakpoint, and it has to be.** Measured with
`DevTools\ExcHandlerProbe` (`EH_FORMAT_NOTES.md`): arming `EFLAGS.TF` at the stop
and resuming with `DBG_EXCEPTION_NOT_HANDLED` produces NO single-step event at
all on native x64, and on WOW64 only for a software raise, landing inside
`ntdll32!KiUserExceptionDispatcher`. "Deliver it and see where we land" is not
available, so the block address must be DERIVED.

**The flow.**

1. `TDebugSession.PostSourceStep` (the shared body of `StepOver`/`StepInto`/
   `StepOut`) asks `IDebugTarget.StoppedOnUndeliveredException`. At an ordinary
   stop it posts `ckStepOver`/`ckStepInto`/`ckStepOut` exactly as before; at an
   exception stop it calls `StepToExceptionHandler` instead.
2. `TWinDebugger.StepToExceptionHandler` decides SYNCHRONOUSLY on the requesting
   thread — the same split `StepInstruction` uses, for the same reason: a
   refusal must reach the caller as a failed request, not as a wait that never
   resolves. `PlanExceptionStep` (virtual; x64 in `WinDebuggerBase`, x86
   overridden in `WinDebuggerX86`) produces a `TExceptionStepPlan` or a reason.
3. `ckStepToHandler` → `DoStepToHandler` on the Run thread plants a one-shot on
   every block in the plan and releases the pending event with
   **`DBG_EXCEPTION_NOT_HANDLED`**. Delivering the exception IS the mechanism.
4. The block hit reports `srStep`.

**Which blocks get planted, and why more than one.** Every clause block of every
scope entry that covers the frame's PC. Only the MATCHING `on` clause ever
executes, so letting the first hit win is exact — whereas re-deriving Delphi's
class matching (ancestors, re-raise, interface clauses) here would be a second
implementation of it, and a wrong match plants in a block that never runs, which
reads as a step that hung. The same argument covers a routine that nests a `try`
inside another `try`: both covering entries are planted and the innermost simply
gets there first, so no assumption about the scope table's ordering is needed.
`Win64_Step_LandsInTheMATCHINGClauseOfTwo` pins this against a fixture whose
FIRST clause does not match.

**Which frame.** The walk goes from frame 0 upward and stops at the first frame
that can receive the exception. A frame whose PC does not map to a source line
is SKIPPED whatever handler it declares: the step exists to put the user in
their own source, and refusing on `kernelbase!RaiseException` (which every
Delphi raise passes through, and which declares an MSVC
`__C_specific_handler`) would make the whole feature unreachable.

**What it refuses.** A refusal names what is missing and leaves the session
stopped exactly where it was. This project prefers that to a confident wrong
answer, so there is no fallback to a plausible stop point anywhere in this path.

| case | outcome |
|---|---|
| x64 `try/finally` | lands on the finally funclet |
| x64 bare `except` | lands on the block (`Handler` = 2, `Target` = the block) |
| x64 `except` with `on` clauses | lands on the matching clause's block |
| x64, first receiving frame declares a non-Delphi language handler | REFUSES, naming the handler |
| x64, scope table does not decode | REFUSES, naming which part |
| x86 `except` with `on` clauses | lands on the matching clause's block |
| **x86 `try/finally`** | **REFUSES** |
| **x86 bare `except`** | **REFUSES** |
| no frame protects the code at all | REFUSES, and says to use continue |

The two x86 refusals are a **decision**, not an omission. The `fs:[0]`
registration record for those two constructs carries no table, so only the
dispatch stub is derivable — and a hit on the stub is the SEH SEARCH pass, i.e.
it fires before that frame is known to receive the exception and before the block
runs. The stub's address does resolve to the `finally` line through the line
table, which would make stopping there *look* right while naming the wrong
execution phase. Refusing and saying so was chosen over that.

**Threads are deliberately NOT frozen for this step.** Every other step in this
engine advances a handful of instructions; this one runs the OS's exception
dispatch and Delphi's unwind, which take the memory manager's locks — freezing a
thread that holds one turns a step into a process-wide deadlock. The landing is
kept thread-scoped by `ExcStepLandedAt` instead, and a hit from another thread
goes through `RearmStepBpAfterForeignHit` like every other foreign step-BP hit.

**The loop cannot come back.** Two independent reasons. The exception is now
delivered, so the faulting instruction is not re-executed. And if the same
exception code re-fires at the same address while an `smToHandler` step is in
flight, the step ABANDONS itself, emits `[Step] the step to <landing> made no
progress: ...` and records it in `LastStepNote`, which the session exposes, so
one stop says what happened instead of the log filling up.

**Landing lines.** Two line-table attributions look wrong and are not (measured,
`EH_FORMAT_NOTES.md`): a clause block's first instruction is attributed to the
`on` line rather than to the statement inside it, and a bare `except`'s block
address is attributed to the last line of the `try` body.

**DAP / MCP surface.** `next`/`stepIn`/`stepOut` keep sending their success
response BEFORE stepping at an ordinary stop (unchanged). At an exception stop
the decision is synchronous, so the response waits for it and a refusal reaches
VS Code as a failed request whose reason is at `body.error.format`. The MCP
`step_*` tools return the refusal through `SendToolError` instead of arming a
wait that would never resolve.

### A rejected transient step breakpoint must be stepped OFF, not re-planted

Both the `smOver` recursion guard and its `smInstr` twin can decide that a
one-shot step breakpoint fired for someone else — a deeper recursive incarnation
returning to the very same address, or another thread. The breakpoint has to stay
armed, and the obvious move (plant the INT3 straight back and resume) does not
work: the hit handler has already restored the original byte and rewound the PC
onto that address, so the thread re-traps on the same instruction the instant it
resumes, forever. Measured as an unbounded `BP hit / PlantInt3 OK` loop in
`%TEMP%\dap_adapter.log` while building instruction stepping; the identical
defect was latent in the source-level `smOver` guard and is fixed with it.

`RearmStepBpAfterForeignHit` does the dance a persistent breakpoint hit already
does: re-add the record UNPLANTED, arm the thread's pending re-arm
(`ArmPendingRearm`, which sets the trap flag), and let the re-arm path plant it
after one step. The entry's `StepOffOnly` flag marks that trap as one that
DECIDES NOTHING, so the re-arm path resumes the in-flight step untouched instead
of letting `HandleSmOverStep` (or the instruction step) read it as progress.
The flag lives in the thread's entry and ends with it; it used to be a field of
the engine (`FSteppingOffStepBp`) that every reported stop had to reset.

## Instruction granularity (ASSEMBLY_LEVEL_DEBUGGING.md increment 1)

`smInstr` is a mode of its own, not a flag on `smInto`/`smOver`: those terminate
on a new SOURCE LINE, and the code instruction stepping exists for has no line
table at all. The engine surface is
`IDebugTarget.StepInstruction(Kind, ThreadId, out RefusalReason): Boolean` with
`TInstructionStepKind = (iskInto, iskOver, iskOut)`, mirrored by
`TDebugSession.StepInstruction`. No DAP or MCP surface yet — increments 2 and 4.

**Two phases, because the two constraints pull apart.** A refusal has to be
synchronous (the caller must learn "this cannot be stepped exactly" rather than
wait for a stop that never comes), but `ContinueDebugEvent` must be called from
the thread that called `WaitForDebugEvent`. So the REQUESTING thread decides —
read-only: registers, `ReadCodeMemoryAt`, `CallerReturnAddress` — and produces a
`TInstrStepPlan`; the Run thread executes an already-decided plan through
`ckStepInstruction` and decides nothing. The plan is `UseTrapFlag` (one trap-flag
step) or a `ResumeVA` to run to, plus `MinResumeSP`.

**The rules:**

- `iskInto` — one trap-flag step, landing wherever it goes including inside a
  callee.
- `iskOver` — the same, except for an instruction that must not be single-stepped:
  a `call`, and a `rep`-prefixed string instruction. Both run to a one-shot
  breakpoint at PC + the DECODED length, which is exact because the disassembler
  just produced it.
- `rep` is completed as a whole by `iskInto` TOO. A trap-flag step at a
  `rep`-prefixed instruction traps once per ITERATION and leaves the PC exactly
  where it was (measured, both bitnesses), so "one instruction" would appear not
  to advance and a caller looping until it does would take one stop per byte
  moved. A string move has no callee, so nothing is lost. From a breakpoint on
  the `rep`, the breakpoint's re-arm single step runs one iteration first; the
  re-arm then runs on to the same address ("Persistent breakpoint re-arming",
  "A breakpoint on a `rep` instruction"), whose one-shot is the step's, and the
  step lands there (`Steps_FromABreakpointOnARepInstruction_...`).
- `iskOut` — `CallerReturnAddress` (`.pdata` on x64; on x86 the same unwind as
  the call stack: the code from the program counter to the routine's `ret`
  names the slot of the return address, `[EBP+4]` being what it falls back on
  — the seam already exists) filtered through `IsPlausibleReturnAddress`, then
  a one-shot there. Where neither can prove an address it REFUSES; unlike source `smOut` it
  never degrades to single-stepping, which has no terminating condition without a
  line table.
- Everything refuses when the disassembler backend is unavailable, quoting
  `IDisassembler.StatusText` — including `iskOut`, which decodes nothing itself:
  a surface where two of three kinds refuse and the third silently works is a
  worse contract than one sentence. There is no fallback decoder in this project
  and an instruction length is never guessed; bytes that do not decode are
  refused too.

**Reused rather than reinvented:** `FStepOverVA` holds the resume address,
`FStepResumeSP` the stack-pointer guard, and `PlantStepBp`/`ClearStepBps`/
`FreezeThreadsForStep` are the same one-shot and per-thread machinery source
stepping uses. The one-shot is thread-scoped twice over — every other thread is
frozen for the duration, and `InstrStepLandedAt` re-checks the thread AND
requires `RSP >= MinResumeSP` (the RSP at decision time for a call/rep, since
call+ret nets to zero; plus one target pointer for a step-out, the minimum the
matching RET pops). Without that, a recursive callee returning to the same
address one frame deeper ends the step at the right instruction in the wrong
incarnation.

**Classification comes from the decoder's own mnemonic text** (`call`, `rep` /
`repe` / `repz` / `repne` / `repnz` as the leading token), the same discipline
`ZydisDisassembler`'s direct-branch whitelist already applies — nothing
re-derives from raw bytes what the decoder was asked to produce. The decode goes
through `ReadCodeMemoryAt`, so an instruction carrying one of our own planted
INT3 bytes decodes as the user's opcode rather than as `int3`. The disassembler
is built lazily per engine instance (mode from `TargetLayout.PointerSize`, no
symbolication — stepping needs lengths, not names) and can be replaced through
`SetInstructionDisassembler`, which is how a test injects an unavailable backend
without touching the process-wide one-shot Zydis load latch.

**Watchpoints are handled by the existing DR6 branch, unchanged**: a slot bit
without `BS` while `FStepMode <> smNone` is recorded and resumed, so a watchpoint
firing inside a stepped-over call cannot be reported as the instruction step
completing.

### Instruction granularity (DAP) — increment 2

`supportsSteppingGranularity: true` (`HandleInitialize`). `next` / `stepIn` /
`stepOut` each check `arguments.granularity` first
(`TDapServer.WantsInstructionGranularity`, an exact case-insensitive match on
`"instruction"` — absent, `"statement"`, or `"line"` all take the untouched
pre-increment-2 path). A match routes to `HandleInstructionStep`, which maps
the command to the engine's `TInstructionStepKind` (`next` → `iskOver`,
`stepIn` → `iskInto`, `stepOut` → `iskOut`) and calls
`TDebugSession.StepInstruction` — the SAME facade `DebuggerTests\
InstructionStepTests.pas` drives directly, increment 1's engine primitive,
unmodified.

**Threading stays exactly as increment 1 required.** `ProcessRequest` — and
therefore every `Handle*` method, including `HandleInstructionStep` — runs on
the adapter's single request-processing loop (`TDapServer.Run`), the same
thread `HandleStackTrace` already calls dbghelp from. `TDebugSession.
StepInstruction`'s decision phase (decode, refuse, or choose trap-flag vs
one-shot) is synchronous and read-only, so it executes inline on that thread;
only an ACCEPTED plan crosses to the Run thread (`ckStepInstruction`), exactly
as increment 1 built it. No third thread was introduced.

**A refusal reaches the client as a failed request, not a silent no-op.**
This is the point of doing the call BEFORE answering, unlike the pre-existing
`HandleNext`/`HandleStepIn`/`HandleStepOut`, which send `success: true`
unconditionally and only THEN attempt the (fire-and-forget, always-succeeds)
source-level step. `HandleInstructionStep` calls `StepInstruction` first; a
`False` result sends `FIO.SendErrorResponse(Seq, Cmd, RefusalReason)`
(`success: false`, `message: RefusalReason`) and returns without touching
`FSession` state or emitting a `stopped` event. The one refusal reliably
reachable from OUTSIDE the process (a real DAP client, not the engine test
harness) is "not running" — `HandleInstructionStep` checks `FLaunched` itself,
matching the idiom every other stop-dependent handler already uses
(`HandleStackTrace`, `HandleDisassemble`, `HandleSetVariable`), before
`TDebugSession.StepInstruction` would in any case refuse the same way with its
own message (`FDebugger = nil`). The other two increment-1 refusal reasons
are NOT reachable through the DAP wire protocol: `StepThreadFromArgs` folds
any `threadId` that does not match a live thread back to 0 ("the currently
stopped thread"), so a bogus DAP thread id can never reach the engine's
"thread is not live" refusal; and there is no launch-config knob to force the
Zydis backend unavailable from outside the process (only the in-process
`SetInstructionDisassembler` seam `InstructionStepTests.pas` uses). Both
remain fully covered at the engine level.

Test coverage: `DebuggerTests\InstructionStepDapTests.pas` (mono fixture,
`InstructionStepSample.exe`/`.map`/`.rsm` — the same fixture increment 1
built). See `TEST_CATALOG.md`.

### Registers and instruction stepping (MCP) — increment 4

**Registers.** `TMcpServer` (`MCPDebugger\McpServer.pas`) adds `get_registers`
and `set_register`, going through the exact session-level path DAP's
`Registers` scope (`REGISTERS_VAR_REF` in `DapServer.pas`) has used for a long
time — `TDebugSession.GetRegisters` / `SetRegister`, which themselves call
`IDebugTarget.GetRegisters` / `SetRegisterByName`. No second read/write
mechanism was introduced; the MCP tools are a thin JSON frontend over the same
facade, gated on `FSession.State = dsStopped` the same way every other
stop-only MCP tool is (`get_call_stack`, `get_locals`, ...) even though the
underlying session call degrades quietly (an empty array) rather than refusing
on its own — the explicit gate is what turns that into a readable refusal
instead of an empty, ambiguous result.

`McpJson.RegisterToJson`/`RegisterListToJson` format each register as
`{name, value, size}`, `value` a variable-width hex string (`'0x' +
IntToHex(Value, 1)`), the same convention `DisasmInstructionToJson` and
`DataBreakpointToJson` already use for addresses — never a bare JSON number,
since a 64-bit register does not fit an IEEE double without loss. `size` is 8
for the 64-bit registers, 4 for `EFlags`. `set_register` parses its `value`
argument with the MCP-local `ParseAddress` helper (the same `"0x.."`/`"$.."`/
decimal parsing `read_memory`/`write_memory`/`disassemble`/
`set_breakpoint_at_address` already share — a plain string, not
`DebuggerCore`'s `TryStrToUInt64Lit` DAP happens to use for the same job, so
no cross-project dependency was added for it), then calls
`FSession.SetRegister` and re-reads the register from a fresh
`FSession.GetRegisters` call to build the response, so the response proves the
write reached the thread context instead of merely echoing the request back.
An unrecognised name is refused (`isError:true`, `"Unknown register
\"<name>\"."`), never silently ignored — matching `TWinDebugger.
SetRegisterByName`'s own case-insensitive name set (`RIP`, `RSP`, `RBP`,
`RAX`..`RDI`, `R8`..`R15`, `EFlags`).

Register names follow the TARGET's bitness. `TDebugSession.GetRegisters`
reports `EIP`, `ESP`, `EBP`, `EAX`..`EDI`, `EFlags` (`Size` 4) and no
`R8`..`R15` when `TargetLayout.Is64Bit` is False. `TRegisterSnapshot` is a
64-bit superset of both register files — a 32-bit target fills the low half of
each field and leaves the extended registers zero — and the session used to
hand that superset straight out whatever the target was, so a WOW64 session
showed a `RAX` holding a zero-extended `EAX` in 16 hex digits next to eight
registers reading `0` that the CPU does not have at that width. Zero was the
shape of the record, not a measurement.

Both spellings are accepted wherever a register is NAMED — `SameRegisterName`
(`DebugTarget.pas`) compares them with the width prefix stripped, so `EAX` and
`RAX` are the same register on either bitness and a caller that learnt one set
of names is not stranded. What is REPORTED back is always the name the target
owns. `R8`..`R15` have no 32-bit spelling and match only themselves, which is
what keeps writing `R8` on a 32-bit target a refusal rather than an accidental
alias. On a 64-bit target an `E`-spelling narrows the value to 32 bits before
the write and lets it zero-extend into the full register, which is what the
hardware does.

`TDebugSession.TryGetRegister` is that lookup, and both frontends use it to
build the response to a write, so neither re-implements the name matching:
`setVariable` on the DAP `Registers` scope and MCP's `set_register` answer
with the row as it reads NOW.

`SetRegisterByName` originally had NO WOW64 override — resolved in
`ASSEMBLY_LEVEL_DEBUGGING.md` increment 6, which is the authoritative writeup
(what was measured, both outcomes considered, why Outcome 1 was taken even
though the round-trip defect turned out not to reproduce at a real stop —
only R8..R15 did). Summary: `TWin32Debugger.SetRegisterByName` now overrides
the base with `Wow64Get/SetThreadContext`, accepts either spelling of the
registers a 32-bit target has (`EIP`/`ESP`/`EBP`/`EAX`..`EDI`/`EFlags`, and
their `R`-named equivalents), and refuses `R8`..`R15` outright (no logical
register exists on x86 at that width). DAP's
`setVariable`-on-`Registers`-scope path shares the identical fix, proven by a
dedicated test file (`RegisterWriteDapTests.pas`) — the two surfaces do not
diverge.

A successful `setVariable` on the `Registers` scope answers with the new
`value` and `type`, formatted by `DescribeRegister` — the SAME formatter the
`variables` listing uses, because the two must agree: VS Code replaces the row
it is displaying with whatever the response carries and keeps it until the next
`variables` request. The response body used to go out empty, which is not a
cosmetic omission — the client blanked the register, leaving the name standing
with no value after it, while the write itself had succeeded. Guarded per
bitness by `X64_/Win32_SetVariable_Register_ResponseCarriesNewValue`, which
assert the response and the scope agree rather than merely that something was
sent.

**Instruction-granularity stepping** is a `granularity` argument
(`"statement"`, default; `"instruction"`) on the EXISTING `step_over`/
`step_into`/`step_out` MCP tools, not a fourth `step_instruction` tool — see
`ASSEMBLY_LEVEL_DEBUGGING.md` increment 4 for why that shape was chosen over a
separate tool. `TMcpServer.HandleStepTool` is the single dispatch point all
three funnel through: an unrecognised `granularity` value is refused
(`isError:true`) before anything else runs; `"instruction"` calls
`TDebugSession.StepInstruction` (Kind = `iskOver`/`iskInto`/`iskOut` per
tool, the SAME 1:1 mapping increment 2's `HandleInstructionStep` uses) and
only arms the async wait (`ArmWait`) when it returns `True` — exactly
increment 2's "decide before answering" ordering, and for the analogous
reason: `step_over`/`step_into`/`step_out` were fire-and-forget before this
(they always succeed at the source-level), so a refusal has to be surfaced
explicitly rather than read as a wait that silently never resolves.
`"statement"` (default or explicit) is the pre-existing fire-and-forget
`FSession.StepOver`/`StepInto`/`StepOut` call, untouched.

**RED control that mattered**: the naive negative control for the `step_out`
Kind mapping — reverting the dispatch so `granularity` is never read — does
NOT fail `StepOut_Instruction_LandsInTheCaller`, for the identical reason
`TASK_RESUME.md` already recorded for the DAP version of this same test in
increment 2: in this non-recursive fixture scenario the pre-existing
STATEMENT-level `step_out` also lands correctly in the immediate caller (same
`FStepOverVA`/`FStepResumeSP` one-shot machinery `iskOut` reuses), so
disabling the granularity check alone changes nothing observable. The valid
control, proven instead: swap the `Kind` passed to `HandleStepTool` for the
`step_out` tool from `iskOut` to `iskInto` — the step then stays inside the
callee, and the "landed in caller" assertion fails on both bitnesses.

Test coverage: `DebuggerTests\McpE2ETests.pas` (registers + stepping
sections), reusing increment 1's `InstructionStepSample.exe`/`.map`/`.rsm`
fixture for the stepping tests. See `TEST_CATALOG.md`, section Q.

## Stack walking

Uses `StackWalk64` with `dbghelp.dll`'s `SymFunctionTableAccess64` /
`SymGetModuleBase64`. The machine type comes from the virtual
`StackWalkMachineType` (`IMAGE_FILE_MACHINE_AMD64`, or
`IMAGE_FILE_MACHINE_I386` for a WOW64 target — see "Target architecture"); the
seed context comes from `FillStackWalkContext`. Everything below describes the
x64 path, where dbghelp does the unwinding; on i386 it contributes nothing, and
the engine walks the stack itself ("The walk is a seam", below). `SymInitialize` is
invoked lazily (`EnsureSymInitialized`) with `fInvadeProcess = True`,
which enumerates only the modules mapped **at that instant** — including
the main exe, which never produces a `LOAD_DLL` event.

Every module mapped later is registered explicitly:
`HandleLoadDll` → `RegisterModuleWithDbgHelp` (`SymLoadModuleExW`), and
`HandleUnloadDll` → `SymUnloadModule64`. This is required, not optional:
without it a runtime-loaded BPL has no dbghelp entry,
`SymFunctionTableAccess64` returns nil for every address inside it, and
`StackWalk64` silently degrades to the AMD64 leaf convention
(`return address := [RSP]`). Just past a Delphi prologue RSP equals RBP,
so `[RSP]` is an uninitialised local and the walk stops after one frame.
The symptom depended purely on when the first stack walk happened: a
client that walked the stack at the entry stop (VS Code does) froze the
module list before any package existed.

The frame walk reports source/file via `FDebugInfo.RvaToSourceLine` and
function names via `RvaToFunctionName`, both stopping at 30 frames.

`GetStackFrames` caches its result keyed by the walked thread's TID and its
SEED `RIP+RSP`, and by `TDebugInfoSet.Revision`. The seed values must be
captured before the walk: `StackWalk64` mutates the `TContext` it is given
into each unwound frame's register state, so writing the key from `Ctx`
after the loop stored the LAST frame's registers under a key compared
against the live seed — a healthy walk never matched it.
VS Code issues `stackTrace` twice per stop and `scopes`/`evaluate` also need the
frames; without the cache each call re-walks the whole stack. The key
auto-invalidates (any step/goto/continue changes RIP or RSP); RSP is part of the
key so a recursive function stopping at the same RIP at different depths is not
served stale frames. The revision part invalidates cached unresolved frames when
new module providers (TD32/MAP/RSM/DCP) are loaded after a stop.

While `TDebugInfoSet.AnyBackgroundIndexingPending` is True the cache is neither
served nor stored. A walk made against an index that is still building yields
names that are missing only because the answer was not ready yet; caching it
pinned that outcome for the entire stop, so every later `stackTrace` in the same
stop replayed the same blank frames and the client could not retry short of
resuming. Re-walking during that bounded window costs a repeated `StackWalk64`,
never blocks, and stops as soon as the indexes are ready — the first complete
result is the one that gets pinned.

### The walk is a seam; x86 unwinds each frame from its code

`TWinDebugger.WalkRawFrames` yields the raw frames -- where each executes, its
frame pointer register, its stack pointer -- and `GetStackFrames` symbolicates
them. Separating the two lets a target architecture replace the unwind strategy
without touching the (identical) source/function/line resolution that follows.

- **x64** drives StackWalk64. `.pdata`/UNWIND_INFO is exact, and dbghelp's
  context copy carries the unwound RBP each frame's BPREL decode needs.
- **x86** (`TWin32Debugger.WalkRawFrames`) unwinds each frame from the CODE of
  its callee, with the walker the sampling profiler was given
  (`SampleWalk.pas`, `TSampleModuleTable.WalkFrames`; the mechanism is under
  "Sampling walkers", "x86: a frame is unwound from its code"). The
  instructions are followed from the frame's address to the routine's `ret`,
  which says where the return address is, how many bytes of arguments the
  `ret` removes and what EBP holds after the return: the caller's three
  registers.

Why not the saved-EBP links, which is what this walk followed until 0.9.4:
`[EBP+4]` is the return address of the routine EBP belongs to, and dcc32 gives
a routine a frame only when it has something to address through EBP. A
`procedure` that just calls another has none, so the return address into ITS
caller is in no link, and the chain steps over that caller -- for every such
routine anywhere on the stack, not only on top. Measured on
`FramelessStackSample` (routines with a frame, `Keeper*`, alternating with
routines without one), stopped in the leaf:

```
source, x64, x86 since 0.9.4   Leaf < KeeperOne < HopOne < KeeperTwo < HopThree < HopTwo < KeeperThree < main
x86 links alone (0.9.3)        Leaf <             HopOne < KeeperTwo < HopThree <          KeeperThree < main
```

(and that is WITH the recovery pass below, which put `KeeperTwo` and
`KeeperThree` back; stopped in `HopThree` the links alone showed `HopThree <
main`). On a real 32-bit application a routine without a frame is on most
stacks.

**The registers of a frame.** Each raw frame carries the three the unwind
worked out: where it executes, its stack pointer once its callee has returned
(past the return address and the arguments the callee's `ret` removes), and
EBP as that frame has it. For the caller of a routine without a frame EBP is
the caller's OWN -- the callee never changed it -- which is what makes the
locals of a recovered frame readable: `TStackFrame.FrameRBP` is that value,
and selecting the frame reads its locals through it like any other
(`FrameRSP` carries the stack pointer). A routine without a frame reports the
same EBP as its caller, because that is what the register holds while it runs;
it has no EBP-relative locals, and its prologue is not one the locals decode
recognises, so the frame lists none rather than its caller's. When the code of
a callee writes EBP in a way the walk does not follow, or what comes out does
not lie in the frame (not 4-byte aligned, below the frame's stack pointer,
more than 1 MB above it), the frame is reported with frame pointer 0, which the
locals decode already treats as "refuse".

What the walk adds around the walker, and what it kept from before:

- **The stack** is copied with one read from the stack pointer to the stack
  base the thread's 32-bit TEB gives (64 KB at most; what lies beyond is read
  word by word, sound here because the process is stopped). A frame the walk
  is led to outside the thread's stack ends it.
- **Code is read as the program's** (`ReadProgramBytes`: breakpoints and code
  patches overlaid), a page at a time, and kept with one plan per address for
  as long as the module stays mapped. `TWinDebugger.ModuleMapChanged` tells
  the walker when a module is loaded, unloaded or relocated after its load
  event; what was kept of that mapping goes.
- **The call-site proof is an extra check.** The walker believes a slot when
  it holds an address in an executable section of a known module that follows
  a `call`, judged from the bytes in front of it -- a filter. The engine has
  the line table, so it adds its proof (`CallSiteVerdictAt`, next section,
  through `TSampleModuleTable.ReturnAddressCheck`): a slot whose address is
  PROVEN not to follow a call is refused, and the frame goes to its next
  candidate slot and then to its link. An address the decoder cannot judge
  (the system's code, which has no line table) is left to the walker's own
  test. Proofs are kept per address for one revision of the symbol providers
  and not at all while an index is still being built.
- **The saved-EBP link** (`[EBP+4]`, `[EBP]`) is what a frame falls back on
  when its code cannot be followed or nothing it names passes: EBP at or above
  the frame's stack pointer, 4-byte aligned, within 1 MB, the return address
  in executable code of a module. `TFrameOrigin` says which of the two
  produced a frame (`code-path`, `ebp-chain`). On the main thread of the
  fixtures two frames come from links: the callers of the main block and of
  `BaseThreadInitThunk`, routines that never return and so have no `ret` to
  follow the code to. Everything else comes from code.
- **The prologue probe and the recovery of a caller a link stepped over**
  (below) are still there, behind the code path: the first when no second
  frame was found at all, the second for a frame that came from a link.
- **dbghelp supplies the tail** when the walk stops before the thread's start,
  at a matched join and with every frame validated, as before. A walk that
  reaches the start (a return address or saved frame pointer of zero) asks
  dbghelp nothing -- which is where most of the time went.

**Cost** of one `WalkRawFrames` of a stopped thread, measured 2026-11-28 with
`DevTools\ProbeCostProbe -walk` (its own 32-bit build as the debuggee,
`-recurse 4 / 24 / 54 / 119`; Ryzen 9 5950X, the machine busy with another
suite run), median of 7 rounds of 200 walks, microseconds:

| frames | before (links, recovery pass, dbghelp every time) | now, call-site proofs kept | now, every proof made again |
|---|---|---|---|
| 10 | 470 | 8.8 | 47 |
| 30 | 1 377 | 12.6 | 166 |
| 60 | 2 287 | 18.0 | 342 |
| 125 | 5 061 | 29.6 | 735 |

The middle column is a walk over addresses seen before in the session (a step,
the second thread with the same stack). The last is what the proofs cost when
none is kept -- about 6 µs per frame, the decode of the code in front of each
return address through the target -- and so the upper bound for the first walk
of a stack; that first walk also follows the code of each new address once (4
to 14 µs, "Sampling walkers"), which this measurement does not show. The
increment 0 figures of `PROFILER_COVERAGE_PLAN.md` for the same four stacks
(1 483 / 5 319 / 10 246 / 21 750 µs) are from before `StackWalk64` was given a
caching read routine. `GetStackFrames` adds the naming of each frame and keeps
the result for the stop.

Phase 0 concluded from a synthetic target that dbghelp's i386 unwind was good
enough; the field disproved it. Debugging a design-time package inside
`bds.exe`, dbghelp returned `0x14FF318` — a **stack address** — as the caller of
a Delphi frame, fabricating a bogus frame and losing the real caller, so the
join into the VCL frames was junk.

**`CallerReturnAddress`** -- step-out, the run-to-return of a step-over that
starts in an import thunk, the pivot of a step-into that lands in code without
source, instruction-level step-out -- is the same unwind for one frame. It read
`[EBP+4]` until 0.9.4, so a step-out from a routine without a frame, or from
the first instructions of any routine, ran past the real caller and stopped
one or more routines further out.

**The switch.** `X86_CODE_WALK=0` in the environment of the adapter or the MCP
server leaves the saved-EBP links with the prologue probe and the recovery
pass: the walk as it was, for comparing the two on a real application.
In-process it is `TWin32Debugger.StopWalkRules` without `swrCodePath`, which is
what the negative control of every test in `X86CallStackTests.pas` uses.

"Inside a known module" means the debugger's OWN module table, built from the
`CREATE_PROCESS` / `LOAD_DLL` debug events, not dbghelp's. On a WOW64 target
dbghelp claims no module for the 32-bit `kernel32`/`ntdll`, so asking it refused
every OS return address and truncated the stack at the last framed Delphi
routine. That behaviour was recorded for a while as an inherent i386 limitation.
It was not: measured on Hydra2, the walk goes straight through the OS frames
once the module test stops lying.

Both consumers of dbghelp output — the tail splice below a verified join, and
the "chain produced nothing, take dbghelp's answer" path — go through one
routine that applies the same validation. They did not: the second copied
dbghelp's array verbatim, checked by nothing, which is where the fabricated
frame below the OS tail was coming from. Frame provenance is carried on every
frame (`TFrameOrigin`, printed by `LiveSessionProbe` as `origin=`) precisely so
that question is answerable by measurement rather than by inference; three
earlier fixes were aimed at the wrong producer.

### Proving a stack word is a return address (x86)

The proof below has three users: the walk's extra check of every return address
a code path names (above), the prologue probe, and the raw stack scan.

The prologue probe is what the walk does when neither the code nor a link gave
a second frame. With the links alone that was ordinary rather than exotic:
inside a routine's prologue the frame is not established yet, `[EBP+4]` belongs
to the CALLER, and a constructor's compiler-generated preamble is already
attributed to the routine's first source line. The code path now handles that
case by itself (`push ebp; mov ebp, esp` ahead on the path means the return
address is on top of the stack as it stands), and the probe is left for a
program counter whose code cannot be followed. The pushed return address is
then still near the top of the stack, so the walker probes a small window above
ESP.

That probe is only sound if it can tell a live return address from any other
code address lying on the stack, and the test for that is exact:

- `X86Decode.CallSiteEndsAt` decodes FORWARD from a known instruction boundary
  and reports whether a boundary lands on the candidate with a `call` ending
  there. x86 is not self-synchronising, so reading backwards cannot answer this.
- The boundary comes from the line table (a line record inside a routine starts
  an instruction, with the rare exceptions measured in `TD32_FORMAT_NOTES.md`,
  "What a line record points at"), restricted to the routine that contains the byte **before** the
  candidate — which is where the instruction ENDING at the candidate lives. The
  routine entry is the fallback when the module has symbols but no lines.
- That `-1` is load-bearing. Anchoring on the routine containing the candidate
  itself has no answer when the candidate IS a function entry: no boundary
  exists before it inside its own routine, so the verdict came back
  `csaUndecidable` and the frame was kept unproven. Measured on Hydra2, the
  impossible frame below the OS tail was exactly that case — the entry of the
  program's main block, whose preceding byte is a `ret`.
- Only addresses inside the MAIN image are judged at all. RVAs are relative to
  it, so an address in any other module would become a meaningless offset that
  can land on an unrelated routine of the executable; refusing outright is what
  keeps the OS frames undecidable, and therefore kept.
- Three outcomes, and only `csaYes` accepts. `csaUndecidable` is deliberately
  distinct from `csaNo`: an opcode the decoder does not know, or a span it
  cannot resolve, must never be read as "not a call".

The earlier version scanned a few bytes backwards for a call-shaped encoding.
It accepted the address Delphi pushes with `push offset @@finallyHandler`, and
the recovered frame named the right routine while pointing at its `finally`
block — a wrong frame is worse than a missing one, because every frame on
screen looks equally real.

### Raw stack scan (opt-in)

`IDebugTarget.GetRawStackFrames` / `TDebugSession.GetRawStackScan` sweep a
thread's whole stack for words that could be return addresses. Nothing calls
them from the ordinary walk, and their results are never merged into it.

Why, given that the walk is exact: **the exact walk stops**. On i386 there is no
unwind data, so where neither the code of a routine can be followed to its
`ret` nor a saved-EBP link leads on, there is nothing left to follow (far rarer
since the walk follows the code, 0.9.4, than when it had the links alone).
Truncating is the right answer to "what is the call stack"; it is the wrong
answer to "which of my routines is underneath this", which is the question a
bug report actually asks.

How it differs from the JCL/madExcept equivalent: those accept a word if it
points at executable memory, which any function pointer, VMT slot or dead frame
satisfies. Here every candidate goes to `CallSiteVerdictAt`, and `foRawProven`
means the instruction ending at that address was **decoded** and is a `call`.
The boundary to decode from comes from the line table, so the modules the user
builds — including their BPLs — get proven answers. Foreign code with no line
table comes back `foRawUnproven` and is reported rather than dropped, because
dropping it loses the shape of the chain.

What stays unknowable is **liveness**. A return address left by a call that has
already returned still sits in the popped frame and still decodes as
call-adjacent; nothing distinguishes it from a live one without the frame chain
that is missing by assumption. Measured on the recursion fixture, the sweep
returns the live chain *and* `InitUnits` / `@StartExe` / `TObject.Create` from
unit initialisation, which finished long before. So the sweep reports where
return addresses ARE, `FrameRBP` is 0 throughout (no locals can be read off a
position), and `TFrameOrigin` carries the distinction to the frontend so it
cannot be lost by accident.

Cost is bounded: the stack extent comes from the target's memory map (one
allocation, walked upward while the allocation base holds — no TEB needed),
reads are 64 KB at a time, module containment is a binary search over a sorted
snapshot, page protection is cached per region, and the sweep caps at 4 MB and
logs when it does. Each sweep logs its size, hit count and duration.

Measured on Hydra2 (real 32-bit multi-BPL ERP client), the sweep surfaced
`QBFCreateForm` in `qbfd29.bpl`, four DevExpress routines in `cxlibraryrs29.bpl`
and `CheckSize` / `CMVisibleChanged` in the executable — user code the walked
stack did not show.

**DAP surface.** `"rawStackScan": true` in the launch/attach config appends the
sweep BELOW the walked frames — appended, never interleaved, so the real call
stack still reads top-to-bottom. Each appended frame is marked twice, because
either marker alone can be lost: the name is prefixed `[raw]` (decoded as a
call) or `[raw?]` (no line table to decode from), which survives a copy-paste
into a bug report, and `presentationHint: "subtle"` greys the row. Default off:
a user who has not asked for the sweep must never see a position sitting next
to a real frame. Raw frames go into the same `FLastFrames` array so a `frameId`
still indexes one list; selecting one is harmless because its `FrameRBP` is 0,
so locals come back empty rather than decoded off an unrelated frame.

**Toggling it mid-session.** The flag used to be read once, at launch, so
reaching for the sweep meant editing `launch.json` and restarting — losing the
very stop that motivated it. The custom request `delphiSetRawStackScan`
(`{"enabled": bool}`, or no argument to toggle) flips it in place and echoes the
resulting state in its response body, so a client labels its button from what
the adapter did rather than from what it assumed. VS Code caches the call stack
and will not re-request it because a setting changed, so an `invalidated` event
(`areas: ["stacks"]`) follows — sent only to a client that declared
`supportsInvalidatedEvent`, and only while stopped. The extension binds this to
a Call Stack title-bar button whose confirmation restates, every single time,
that raw entries are POSITIONS on the stack rather than callers.

One trap this uncovered: `NearestInstructionBoundaryBefore` had been bounded to
the main image. RVAs are a single space anchored at the main image and every
module's provider registers inside it, so that bound made code in a runtime
package permanently undecidable — and the user's own code mostly lives in
packages. Containment is decided by whether a provider owns the address; an
address none covers (kernel32, ntdll) still fails `RvaToFunctionStart` and stays
undecidable, which is what preserves the OS tail.

### Recovering a caller the chain stepped over (x86)

Since 0.9.4 this is the SECOND line of defence. A frame unwound from the code
of its callee has no hole in front of it, so the pass looks only at a frame
that came from a saved-EBP link -- the caller of a routine whose code could not
be followed either. Before, with the links alone, it was the only thing that
put such a caller back, and it could do so for one shape only (a routine
without a frame BETWEEN two with one, reached through a direct call): the
caller of a leaf without a frame, and a routine without a frame called by
another, stayed lost.

A FRAMELESS routine between two framed ones is invisible to the chain: it never
pushed EBP, so the link from its callee steps straight over it to its caller.
What goes missing is not the frameless routine — its PC is still reported, as
the return address its callee saved — but the FRAMED CALLER above it, whose own
return address nobody stored. `TStringList.CustomSort` is exactly this shape:
stopped in a comparer the RTL calls back into, the routine that started the sort
was absent while every frame on screen was real. dbghelp does not know the frame
either, so there is nothing to defer to.

The walker recovers it by identifying the routine from the other side and then
confirming it on the stack — three conditions, all required:

1. the frame ABOVE the gap sits at the return address of a call; if that call is
   DIRECT, its target names the missing routine exactly (an indirect call names
   nothing, and the hole is left alone);
2. the missing routine's own return address is one of the stack words the chain
   skipped, and `CallSiteEndsAt` PROVES which word follows a call;
3. the match must be UNIQUE — two candidates mean decline.

Measured on the RTL-callback fixture, the recovered x86 stack is now identical
to the x64 one frame for frame, including the caller's line number (79, the
call site) rather than 81 (the `finally`), which is what the first, unsound
attempt produced.

Validation is empirical, against ground truth the binaries already carry: every
line-table address is an instruction boundary, so decoding must land on each one
(`DevTools\X86DecodeProbe.exe`).

Scale mattered. Over 9 940 routines and 70 476 spans there were zero unknown
opcodes — and that was misleading. A 497 MB production binary (393 124 routines,
2 354 868 spans) surfaced 61, of which one was a genuine gap rather than data:
the Athens RTL emits **AVX**, so `System.Move` opens `C5 FC 10 08`
(`vmovups xmm1,[eax]`) and ends `C5 F8 77` (`vzeroupper`). Refusing there would
blind the walker inside one of the most-stepped routines in any program. VEX is
now decoded — the prefix changes the opcode map and the operand size, never the
modrm/SIB/displacement/immediate structure that determines LENGTH, so the
existing maps are reused and any form outside them still refuses.

The remaining unresolved spans (0.28 % at scale) are DATA in the code stream:
the exception-handler table after `jmp @HandleAnyException`, and the jump table
of every large `case`. No linear decode can cross either, and there the decoder
reports undecidable. That is why the probe reports counts rather than a verdict:
adding coverage lowers unknowns without raising broken spans, whereas a WRONG
length desynchronises and raises them — which is how the VEX work was confirmed
(6 528 → 6 502 broken).

## Sampling walkers

`DebuggerCore\SampleWalk.pas` (`PROFILER_COVERAGE_PLAN.md`, increment 12). The
walk described above answers "where is this thread" once per stop and may take a
millisecond. A sampler asks a thousand times a second, of a thread it has
suspended for that purpose only, so it has walkers of its own: no dbghelp, no
symbol provider, nothing that belongs to the pump thread. The sampling profiler
of increment 13 calls them ("Sampling profiler" below). The x86 one already
has a second user: since 0.9.4 the stop-time call stack of a 32-bit target is
built on it (`TWin32Debugger.WalkRawFrames`, "The walk is a seam" above),
through `WalkFrames`, which returns each frame with its registers, and
`ReturnAddressCheck`, through which the engine adds its call-site proof.
Neither is used by a sample.

| piece | what it is |
|---|---|
| `TSampleModuleTable` | the modules of one target (base, size) and everything read of them: the function table and pages of unwind information and code (x64), pages of code and one plan per address (x86). `Walk` turns registers and a copied stack into return addresses; `WalkFrames` is the same walk with the registers of each frame (`TSampleFrame`: address, stack pointer, frame pointer register, how it was found), for the debugger's own call stack |
| `TStackSampler` | one sample: suspend, context, one read of the stack, resume, walk. Needs a process handle, a thread handle and a table, and no debugger |
| `IStackSampleTarget` | what the engine hands a sampler: the process handle, the bitness, the modules and threads known now, the program's bytes under breakpoints and code patches, and `ReferenceWalk` (the stop-time walk as raw addresses: the oracle). `TWinDebugger` implements it; callers reach it with `Supports` |
| `TSampleRegisters`, `TSampleStack`, `TSampleWalk` | the seed of a walk, the copy it runs over, and how it ended (`sweBottom`, `sweMaxFrames`, `sweStackCopyEnd`, `sweStackRange`, `sweUnknownCode`, `sweBadUnwindData`, `sweBrokenChain`) |

Frames come back as raw virtual addresses, the program counter first. Naming
them is not part of a sample.

### A sample

`TStackSampler.Capture` suspends the thread, reads `CONTEXT_CONTROL` and
`CONTEXT_INTEGER` (x64: the unwind needs every non-volatile register) or the
WOW64 control registers, copies the stack from the stack pointer to the stack
base or `StackCopyBytes` (64 KB by default) with one `ReadProcessMemory`, and
resumes. Reading the context is also what waits for the suspension to take
hold. The walk then runs on the copy, with the thread running again.

The bounds of a thread's stack come from its TEB (`StackBase`,
`DeallocationStack`; the 32-bit TEB at `TEB64 + $2000` for a WOW64 thread,
checked against its own `Self` field) and are read once per thread
(`DescribeThread`). A stack pointer outside them discards the sample
(`smoSpOutsideStack`, counted in `Discarded`).

### x64: the system's unwind, over a copy

A frame is unwound as `RtlVirtualUnwind` does it (`EH_FORMAT_NOTES.md`, "what
the system unwinder reads at a return address" and "What a walker has to
implement"):

1. the function entry of the frame's address, by binary search in the module's
   `.pdata` (`RUNTIME_FUNCTION_INDIRECT` followed); none means a leaf, return
   address at `[RSP]`;
2. the epilogue test on the code at the frame's address -- an optional
   `add rsp, imm` or `lea rsp, [frame register + disp]`, any number of `pop`,
   then a `ret`, or a `jmp` that leaves the function (to another function, or
   to the function's own first instruction; a jump into another fragment of
   the same function does not count). In an epilogue the rest of it is run:
   the adjustment, the pops, the return;
3. otherwise the unwind codes, only those whose instruction has run when the
   address is inside the prologue: `UWOP_PUSH_NONVOL`, `UWOP_ALLOC_SMALL` /
   `_LARGE`, `UWOP_SET_FPREG`, `UWOP_SAVE_NONVOL` / `_FAR` (relative to the
   established frame), `UWOP_PUSH_MACHFRAME`; the XMM saves are skipped, and
   so are the epilogue descriptors of a version 2 `UNWIND_INFO`;
4. chained unwind information, to its end.

Code of no module (a thunk built at run time) is a leaf once; twice in a row
ends the walk (`sweUnknownCode`). A caller's stack pointer must lie above its
callee's unless a machine frame was crossed.

### x86: a frame is unwound from its code

There is no unwind information, and the saved-EBP chain alone drops frames: a
routine that has not set its frame up yet, has already taken it down, or never
has one leaves EBP pointing at an ancestor's frame, and the chain then skips
that routine's caller. dcc32 gives no frame to a routine without locals and
stack parameters even with optimization off, so this is not a matter of
`System.Move` only: in the fixture the main block's frame is lost behind every
`procedure` that just calls another.

So each frame is unwound from its code. From the frame's address (the program
counter for the top frame, a return address for the others -- both instruction
boundaries) the instructions are followed forward to the routine's `ret`:
straight on past calls and conditional jumps, through unconditional ones and
`jmp [import]`; when that way ends without a `ret` (a loop, an indirect jump)
the taken side of the conditional jumps met so far is tried, last first, no
instruction twice. On the way the effect on ESP and EBP is counted: `push`,
`pop`, `add`/`sub`/`lea esp`, `mov esp, ebp`, `leave`, `pop ebp`, `popad`,
`ret imm16`. At the `ret` that gives a **plan**: where the return address is
(a distance from ESP, or from EBP once the code has loaded ESP from it), how
many bytes of arguments the `ret` removes, and what EBP holds after the return
(unchanged, or the word at a known slot). The caller's frame is then (return
address, slot + 4 + removed bytes, that EBP).

- A direct call on the way, or one through an import slot, moves ESP by what
  the `ret` of its callee removes (`RetPopOf`, kept per address). A call
  through a register or an object has an unknown effect: the path is
  *uncertain*, the other ways to a `ret` are then followed too, and the plan
  keeps up to three candidate slots, certain ones first.
- `push ebp; mov ebp, esp` ahead on the path means the frame is not set up
  yet: the return address is on top of the stack as it stands.
- dcc32 leaves a `finally` block with `pop eax; jmp eax`; the path continues
  at the continuation behind the two jumps of the handler stub
  (`EH_FORMAT_NOTES.md`).
- **What a plan names is checked on the stack before it is believed**: the
  slot must lie in the frame (not below its stack pointer) and hold an address
  in an executable section of a known module that follows a `call` (the bytes
  in front of it, in all seven encodings of a near call). The check reads
  backwards, so it is a filter and not a proof; it is applied to the one slot
  the code named, never to search a stack.
- When the path cannot be followed or no candidate passes, the frame falls
  back on its saved-EBP link (`[EBP+4]`, `[EBP]`), with EBP at or above the
  stack pointer, 4-byte aligned, within 1 MB, and the return address in
  executable code of a module. `TSampleWalk.FramesByCode` and `FramesByChain`
  count the two; `TopRule` says how frame 1 was found.
- **A slot that holds the timing runtime's return thunk** (`ReturnThunk`, rule
  `swrReturnThunk`): before either check, the value is mapped to the program's
  return address the runtime saved, through `ReturnMapper` and the stack's
  `ThreadId` ("Routine timing", "The thunk in the debugger's stacks");
  `TSampleWalkStats.ThunksMapped` counts them. One comparison per frame while
  no runtime is loaded (`ReturnThunk` 0).

A plan depends on the code alone, so it is kept per address: a warm walk is one
dictionary lookup and three or four reads of the copy per frame.

### What is read, and when

The function table of an x64 module is read once, whole, on the first address
seen in the module. Everything else -- headers, unwind information, code -- is
read a page (4 KB) at a time through the table's read procedure and kept for as
long as the module stays in the table; a page that cannot be read is remembered
as such. A warm walk reads nothing from the target
(`Table_AWarmWalkReadsNothing...`). `RemoveModule` drops everything kept of a
mapping, and `SyncModules` replaces a module whose size changed: a module
mapped again is read again, never served from what was kept.

The read procedure must deliver the **program's** bytes. Through
`IStackSampleTarget.ReadProgramBytes` it does (`ReadCodeExact`: breakpoints and
code patches overlaid). With a breakpoint planted on the `ret` of an epilogue
and the thread on the `pop` in front of it, a table that reads raw memory
loses the stack on both bitnesses; one that reads through the engine does not
(`Code_UnderABreakpoint_IsReadAsTheProgramsOwn`).

### Threads

`TSampleModuleTable` takes its own lock in `AddModule`, `RemoveModule`,
`SyncModules` and every walk, so the pump thread can report modules while a
sampler thread walks. The read procedure is called under that lock, from
whichever thread walks, on a cold address only. `TStackSampler` owns the
buffers a capture fills and belongs to one thread at a time.
`IStackSampleTarget` itself is for the pump thread: its methods read the
engine's module, thread and breakpoint tables. That includes
`ReadProgramBytes`, so a sampler on a thread of its own cannot call it as it
stands -- see "Limits".

### How it is called

```pascal
// pump thread, when a collection starts
Supports(Session.Debugger, IStackSampleTarget, Target);
Table := TSampleModuleTable.Create(Target.SampleTargetIs64Bit, ReadProgramBytes);
Table.SyncModules(Target.SampleModules);
// pump thread, at every module event
Table.AddModule(Base, Size, Name);      Table.RemoveModule(Base);

// sampler thread
Sampler := TStackSampler.Create(Target.SampleProcessHandle, Is64, Table);
Thread  := Sampler.DescribeThread(ThreadId, Handle);             // once per thread
if Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot) then      // every tick
  Tree.Add(@Frames[0], Shot.Walk.Count);                         // raw addresses
```

`Capture` and `WalkCaptured` are the two halves of `Sample`, for a sampler that
wants to walk later or not at all.

### How it is proved

`DebuggerTests\SampleWalkTests.pas`, fixture
`DebuggerTests\TestTarget\SampleWalkSample.dpr`; `TEST_CATALOG.md`, section AJ.

- **Rules, on a made-up image.** A page of code, a function table and unwind
  information (x64) or plain code (x86) laid out by hand, a stack to match, and
  the walk must come out as the layout says. Each rule has a switch
  (`TSampleModuleTable.Rules`), and each test then takes its rule away and
  requires a different walk: the negative control runs with the test.
- **x64 against dbghelp.** `ReferenceWalk` is `StackWalk64` with the engine's
  read routine. Frame for frame at every stop of the fixture and of the
  package fixtures, at every instruction of a single-stepped stretch (prologues,
  epilogues, a leaf, `System.Move`), and at 4 500 random suspensions of a
  running thread per run of the test (60 000 with `DevTools\SampleWalkCost
  -cost -verify`): no difference.
- **x86 has no such oracle.** When the walker was written the engine's own walk
  followed the saved-EBP links and lost the frames this one exists to find;
  since 0.9.4 the engine's walk IS this walker, so agreeing with it shows only
  that the engine adds and loses nothing around it (required: identical at
  every stop, at every single-stepped instruction and at every random
  suspension). That the walker is right rests on the other two: the fixture's
  own routines on the stack are the chain the source says, and that chain
  equals, stop for stop, the one the x64 run shows, which is checked against
  dbghelp. The control of every comparison is a table without `swrCodePath`
  over the same stacks -- the saved-EBP links alone -- which must walk them
  differently (217 of 250 walks at the fixture's stops).

### Cost

Measured 2026-11-28 with `DevTools\SampleWalkCost` (Ryzen 9 5950X, Windows 11
build 26300, the machine busy with other builds; `DevTools\README.md` has the
commands). Microseconds, medians.

One sample of a running thread:

| | x64 | x86, `Wow64SuspendThread` | x86, `SuspendThread` |
|---|---|---|---|
| suspend | 1.6 | 16.6 | 1.6 |
| context | 9.3 | 14.8 | 11.0 |
| copy (about 1 KB of stack) | 1.8 | 3.4 | 1.7 |
| resume | 2.0 | 2.4 | 2.0 |
| walk, 7 or 8 frames | 1.2 | 1.8 | 0.9 |
| **total** | **16.0** | **38.7** | **17.3** |
| total with 34 frames | 18.8 (walk 4.7) | | 19.6 (walk 3.3) |

The walk alone, over one copy, against the depth of the stack (the engine's
walk of the same stack beside it: `ReferenceWalk`, which also reads the
thread's context; on x86 it is built on this walker since 0.9.4, and the
column in front of it is what it was when it followed the saved-EBP links and
asked dbghelp every time):

| frames | x64 | x64, engine | x86 | x86, engine before 0.9.4 | x86, engine |
|---|---|---|---|---|---|
| 11 / 12 | 0.82 | 68 | 0.61 | 523 | 31 |
| 31 / 32 | 2.12 | 115 | 1.51 | 1 334 | 45 |
| 61 / 62 | 3.87 | 194 | 2.73 | 3 042 | 46 |
| 126 / 127 | 7.74 | 334 | 5.49 | 5 857 | 65 |

0.06 to 0.08 µs per frame on x64, 0.04 to 0.05 on x86. The first time an
address is seen costs more: a page read (x64), or 4 to 14 µs to follow its code
(x86).

On a WOW64 thread a plain `SuspendThread` gave a usable 32-bit context in every
one of 300 000 samples of a thread that enters the kernel on every pass of its
loop (95 % of them caught inside the system), and none was discarded; it costs
15 µs less per sample than `Wow64SuspendThread`. That is a measurement, not a
guarantee: a window of a few instructions in the 32-to-64-bit transition would
not show in 300 000 samples.

### Limits

- **A stack deeper than the copy ends at the copy** (`sweStackCopyEnd`): the
  frames found are right, the rest is missing. The fixtures use at most 12 KB
  (x64, 150 calls deep) and 6 KB (x86); what a real application needs is not
  measured. `TSampleWalk.StackBytesNeeded` says what each walk used.
  `ReadBeyondCopy` lets a walk read on, and is only sound while the thread is
  still suspended.
- **`ReadProgramBytes` belongs to the pump thread.** The sampler of increment
  13 reads through `ISamplingSupport.ReadProgramBytesAnyThread` instead
  ("Sampling profiler", "The program's bytes").
- **x64, function tables added at run time** (`RtlAddFunctionTable`, a JIT) are
  not consulted: such code is "code of no module".
- **x64, version 2 unwind information**: the epilogue is found from the code,
  as for version 1, not from the descriptors. Twelve frames of the fixture run
  have it (in `ntdll`, under an exception dispatch) and agree with dbghelp.
- **x64, chained unwind information** is pinned on the made-up image only: no
  frame of any live walk had it (`kernelbase` has 1 674 such entries).
- **x86, a call of unknown effect** (through a register or an object, with
  arguments its callee removes) on the path of a routine without a frame names
  the wrong slot. The check then rejects it and the frame falls back on the
  chain, which loses that routine's caller as the bare chain always did. A
  stale return address sitting exactly in the wrong slot would be believed;
  none was seen.
- **x86, the walk ends where the chain ends** when the code cannot be followed
  either: there is no dbghelp tail. Every walk of the fixtures reached the
  thread's start.
- **x86, inside a `finally` block run by an unwind** the stack shows the
  routine and its callers, not the exception dispatch between them (the code
  path leads out of the routine the way a normal pass does). The stop-time
  walk shows the same.
- **Code that changes after it was read** (a program that rewrites itself) is
  walked with what was read first.
- **A program counter in memory the engine allocated** (the trampolines of
  increment 10) is code of no module unless the sampler has a `PcMapper`; the
  sampling profiler sets the engine's (`IStackSampleTarget.SamplePcMapper`).

## Sampling profiler

`DebuggerCore\SamplingProfiler.pas` (`TSamplingProfiler`), `SamplingSupport.pas`
(`ISamplingSupport`, `ISamplingListener`), `SamplingReport.pas` (the text
tables); `PROFILER_COVERAGE_PLAN.md`, increment 13. Front-end neutral like
`TCoverageCollector`: `TProfilerHost` owns it for a collection with
`mode = "sampling"`, and the MCP server reaches it only through the host and
the store. Nothing of it exists, and the engine's hooks are one nil test each,
while no sampling collection runs.

### The sampler thread

A thread of its own (`TSamplerThread`, "DelphiDebugger sampler", priority
highest) -- never the pump thread, where a slow tool handler would open gaps.
It waits on a periodic high-resolution waitable timer (`intervalMs`, default
1, at most 1000) and at each tick (`TSamplerCore.TickOnce`) looks at every
thread of the program:

1. **The cycle counter.** `QueryThreadCycleTime`; a thread whose counter moved
   by less than `SAMPLING_CYCLE_THRESHOLD_US` (50 µs at the processor's nominal
   rate, calibrated against the performance counter when the collection binds
   to the process) since its previous tick **did not run**: it is not
   suspended, and the sample is counted on the stack captured last time, as a
   wall sample without CPU. A thread seen for the first time is captured.
2. Otherwise **a capture** (`TStackSampler.Capture`: suspend, context, one copy
   of the stack, resume), the walk over the copy after the resume, each frame
   turned into a key (module mapping id, RVA; a return address stands for the
   call before it, so RVA - 1), and the path added to a raw tree per thread.
   A CPU sample. No naming, no dbghelp, no symbol provider.

**The threshold, measured** (`DevTools\SamplingCost -cycles`, every thread
captured at every tick, `SamplingSample -blocked 1500`, about 7 600 moves per
bitness): a blocked or suspended thread's counter moves 2 to 16 µs per tick
(the cost of its own suspend and resume; 99.9 %), a running thread's 512 to
2 048 µs; between 16 and 512 µs lie 13 (x64) and 12 (x86) moves. 50 µs is in
the gap with a factor 3 to either side.

**A sample's two kinds.** Wall: every thread at every tick taken. CPU: the
thread ran since its previous tick, and its leaf -- past frames in code of no
module -- is not a wait frame. Wait frames are the exports of `ntdll.dll` and
`win32u.dll` a blocked thread sits in (`IsWaitRoutine`: the `Nt`/`Zw` system
calls whose name starts with `Wait`, `DelayExecution`, `RemoveIoCompletion`,
`ReplyWaitReceivePort`, `UserGetMessage`, `UserMsgWaitForMultipleObjects`,
`UserWaitMessage`, `UserRealWaitMessage`, `SignalAndWaitForSingleObject`),
marked `is_wait_frame` in the `method` table.

**Timer.** A periodic timer, not a relative one set again after each tick: that
added the tick and the timer's slack to every interval. Asked for 1 ms, the
machine gives a mean of 1.40 to 1.43 ms either way, with or without
`timeBeginPeriod(1)`, which is therefore not called (the plan's "raise the
system timer resolution" is not needed: the high-resolution timer does not
depend on it). The interval really got is recorded in every segment's note and
reported (`meanIntervalMs`). Before Windows 10 1803 (no high-resolution timer)
the resolution is raised for the collection's length, and a plain waitable
timer used.

### No samples while the engine holds the program

The engine tells the sampler (`ISamplingListener.EngineBusyChanged`, on the
pump thread) when it makes the program stand still for its own purposes, and a
tick then takes nothing (`ticksSkipped`):

- a debug event in the engine's hands (`NoteEventInHand` until the continue:
  the kernel holds every thread of the program meanwhile);
- a reported stop (`FIsStopped`), a step in flight (`FStepTid`, step
  isolation), a synthetic call (`FInRemoteCall`), the re-arm hold
  (`FRearmHeld`, `FPendingRearms`), a pause requested.

The continue re-evaluates (`SyncSamplingBusy` after `ContinueDebugEvent`).
Going busy takes the gate's capture lock, so it returns only once no thread is
suspended by the sampler: the re-arm hold and step isolation never meet a
thread the sampler holds. `Terminate` tells the listener "busy" and removes it
before anything else. A sampling collection is therefore blind to a program
that passes a breakpoint that does not stop thousands of times a second (every
pass is a debug event): it measures the time between.

### Threads and modules

The engine reports every thread (`ThreadStarted` at the create event, at the
attach, and for every thread known when the listener is set; `ThreadEnded` at
the exit event, before it closes its handle). The gate duplicates the handle
and posts it to an inbox the sampler thread empties at each tick; the module
mappings go through the same inbox (`ModuleAdded` / `ModuleRemoved`, from the
session's module events, each mapping with an id of its own), and into the
walkers' `TSampleModuleTable`, which has its own lock. A sample of a thread
that has ended fails its suspend and the thread is dropped.

### The program's bytes

The walkers read code (x64 epilogues, x86 code paths) a page at a time, once per
page, on the sampler thread. **Chosen: read off the pump with a copy of the
breakpoint bytes, not handed to the pump.** While a listener is set the engine
keeps, beside every breakpoint byte it writes or takes back
(`WriteBreakpointByte`, the only path to `WriteByte`), the program's byte in
`FSampleBytes` under `FSampleBytesLock`; `ReadProgramBytesAnyThread` reads raw
memory under the same lock and overlays that copy, then the counting spans
(`TCountingPatchTable.Overlay`, which has its own lock). The `$CC` enters the
copy before it is written and leaves after the program's byte is back, so a
read under the lock never sees one of ours without its byte. Handing the reads
to the pump was not chosen: a cold page would wait for the pump, which a tool
handler or a symbol load can keep for seconds, and a capture is taken with the
thread already resumed. Not overlaid: the one-shots of the patch map
(`TCodePatchMap`, no lock) -- they exist only under a coverage collection, and
the two kinds of collection do not run together.

### Naming, and the tables

On the pump thread, in batches: every 500 ms while the collection runs, at
every snapshot (each query tool takes one), at a module's unload, when the
engine is about to detach or end the program (`EngineGoing`), and at the end.
Each distinct key is named once (`TFrameNames`):

1. through the session's code map of its mapping (`TLiveCodeAnalysis.TryGetCodeMap`,
   with the module's debug information loaded synchronously first): the line
   record that covers the address, registered in the store as coverage
   registers its records (`RegisterSampledModule`: the same source identity
   and `method` rows, no coverage lines), so a routine and a line are one row
   whoever wrote them. An address inside a routine that no record covers is
   counted for the routine without a line;
2. a code map still being indexed waits for a later round, except at the end;
3. a module that went, or one whose session map is unavailable: **a code map
   built from its file** (`ProfileReference.CodeMapOfFile`: TD32 or `.tds`, MAP,
   JDBG, no routine analysis), once per file. The unload event comes after the
   image is unmapped, so the session's map is already gone then (measured:
   "no module with a readable image is loaded at that address");
4. otherwise the export at or below the address (`ISamplingSupport.ExportedRoutineAt`,
   while the module is mapped): `ntdll.dll!NtWaitForSingleObject`;
5. otherwise `<module>!(no symbols)`; code of no module is one routine,
   `(code in no module)`.

`WriteResults` copies the raw tree under its lock, names the new keys, merges
raw nodes whose routines are the same into the named tree (one root per thread,
method -1, as the reference), and writes, in one transaction, replacing what an
earlier write left (results are cumulative from the start, as in the
reference):

| table | content |
|---|---|
| `thread` | one row per thread sampled: OS id, samples, first and last ms |
| `sample_stat` | per routine: `inclusive` (on the stack, once per sample), `exclusive` (the leaf), `inclusive_cpu`, `exclusive_cpu` |
| `sample_tree` | the named tree; a thread's root has method -1 and no parent; counts as above |
| `sample_edge` | per (caller, callee) adjacent on a stack: samples |
| `sample_line` | per (file, line, routine): exclusive by the line of the program counter, inclusive by the line of each frame (a call site, or the leaf's own line), once per sample |
| `session` | `total_samples`, `samples_with_stack`, `duration_ms` |
| `segment` | one per write, its note: interval asked and got, ticks and skipped, samples and cpu, captures and lost, cost of a capture, frames in no module, sampler CPU |

### The lifecycle

As coverage's: armed with a launch or attach (`profile`), `profile_start` on a
live session, `profile_run`; pause and resume (a tick takes nothing while
paused), clear (a new generation of the raw tree: what was sampled is
forgotten, threads keep their slots), snapshot, stop, and the end with the
process, the detach or the kill. A sampling collection takes `name`,
`startPaused` and `intervalMs`; `include` / `exclude` / `reference` /
`appendTo` / `exactCounts` are refused by name (it samples the whole process;
the query tools filter). It writes nothing into the program, so an attach with
killOnDetach false needs no acceptance.

**Sampling and coverage do not share one collection.** One collection per debug
session, as before: a coverage collection's counting probes put trampolines in
the hot paths and its `$CC` forms make debug events the sampler then has to
skip, so a combined run would measure the probes. They run one after the other,
each in its own session. (A sampling collection over counting probes armed by
other means is mapped correctly: samples in a trampoline are attributed to the
site through the engine's `SamplePcMapper`.)

### WOW64

`Wow64SuspendThread` stays (`TStackSampler.UseWow64Suspend`): that a plain
`SuspendThread` leaves a valid 32-bit context in the transition window is still
not proven (`KNOWN_UNKNOWNS.md`), and it costs 41 to 49 µs a capture against 20
to 25 on x64. `profile_status` says which (`wow64Suspend`).

### Cost

`DevTools\SamplingCost -run` (DAP_LOG=0, median of 3, Ryzen 9 5950X, Windows 11
26300):

| | x64 | x86 |
|---|---|---|
| one capture, suspend to the path in the tree (`SamplingSample -spin`, 5 threads) | 22.7 µs | 45.2 µs |
| sampler thread CPU at 1 ms (`-spin`, 1 400 ticks) | 2.0 % of a core | 3.3 % |
| `SamplingSample -spin 2000` wall: undebugged / debugged / sampled | 2 007 / 2 016 / 2 082 ms (+3.3 %) | 2 009 / 2 032 / 2 067 ms (+1.7 %) |
| `PrebuildIdx -verify -j 1` (TestTarget\Win64\Debug, 26 sidecars) | 1 718 / 1 851 / 2 033 ms (+9.9 %), sampler 2.4 % | -- |
| `PrebuildIdx -verify -j 8` | 1 210 / 1 316 / 1 631 ms (+24 %), sampler 4.0 % | -- |

Every sidecar verified under sampling (no mismatch). The cost to the program
grows with its threads: every tick suspends each thread that ran, and a thread
suspended while it holds a lock stalls the ones waiting for it (eight workers
contending on the memory manager: +24 %). Naming costs the pump thread a
synchronous load of the debug information of every module that has samples,
once.

### Limits

- **A routine that is not in the code map** of a module that has one (the RTL's
  start-up, in a program whose System unit has no line records) is named by
  the export at or below the address -- `AcquireExceptionObject` for a frame
  of the start-up code -- which is the nearest name, not the routine.
- **Wall samples of a thread that did not run carry its last stack**, which is
  right for a blocked thread and approximate for one that ran less than 50 µs
  in a tick.
- **The re-arm hold, a debug event per pass**: see above.
- **Thread names** are not read (`thread.name` stays empty).
- **Node ids of `profile_tree`** hold until the next write of a running
  collection.

## Routine timing

`PROFILER_COVERAGE_PLAN.md`, increment 14: calls, total and self time per
routine and per call path, measured by a runtime that lives in the target;
increment 15 (x64, then x86 in the Win32 remainder): hits, self and total time
per source line (`level: "line"`, "Line-level time" below).

| unit | what |
|---|---|
| `ProfilerRuntime\ProfRtCore.pas` | the runtime's logic (Pascal, no RTL service, no import, no heap): thread slots, shadow stacks, call-tree nodes, line nodes, the clock |
| `ProfilerRuntime\ProfRtStubs.pas` | the entry, exit and line stubs (asm, both bitnesses), the x86 return thunk, `ProfRtAttach`, the exports |
| `ProfilerRuntime\DelphiProfRt64.dpr`, `DelphiProfRt32.dpr` | the two DLLs, built by `ProfilerRuntime\build.bat` (optimised, no debug information, no checks), shipped beside the MCP server |
| `DebuggerCore\TimingArena.pas` | the layout of the memory the runtime and the debugger share; the same unit in both |
| `DebuggerCore\TimingProbeForms.pas` | `ChooseTimingSites` (the entry and exit sites of a routine, from the routine analysis), `ITimingPatchTarget` (GUID `...7319`) |
| `DebuggerCore\CountingPatches.pas` | `InstallTiming`, `BuildTimingSite`: timing sites are sites of the counting table |
| `DebuggerCore\WinDebuggerBase.pas` | the load of the runtime, the arena, `ArmTimingSites` / `DisarmTimingSites`, the arena kept at the exit event |
| `DebuggerCore\TimingProfiler.pas` | `TTimingProfiler`: one collection with `mode = "timing"`, owned by `TProfilerHost` |
| `DebuggerCore\TimingReport.pas` | `profile_timings`, the timing tree and the report, read from the store |

### The runtime in the target

A Delphi DLL per bitness, loaded with `LoadLibraryExW(path, 0,
DONT_RESOLVE_DLL_REFERENCES)`: the Windows loader maps and relocates it
(decision 7), and its entry point -- the Delphi RTL's start-up, which sets the
loading thread's locale and, on x86, `FNINIT`s its FPU -- never runs. So nothing
in it may need the RTL initialised or an import bound: integer code, the
compiler's atomic intrinsics, `rdtsc` and two TEB reads. Nothing in it
allocates, locks or calls the system.

**Delivery.** `ITimingPatchTarget.LoadTimingRuntime`, at a stop, with two calls
the engine makes on the stopped thread through the synthetic-call machinery:
`LoadLibraryExW` (on x86 a stdcall routine called through Delphi's register
convention: three empty register arguments, then the three real ones in
reverse order, which that convention pushes left to right), then the runtime's
`ProfRtAttach(arena)`. Refused, with the reason, while the program runs, at a
stop on an exception, inside another call, and while a thread owns the loader
lock (`PEB.LoaderLock.OwningThread`, the 32-bit PEB on WOW64). Once per
process; the module and the arena stay until the process ends -- after a stop
of the collection, after a detach (threads may still be inside a trampoline, and
on x86 frames may still return through the thunk). The DLL is looked for beside
the program that hosts the engine, then in `DELPHI_PROFRT_DIR`, then in
`ProfilerRuntime\Win64|Win32\Debug` of the repository the host was built in.

**The moment.** A collection armed with a launch or an attach waits for the
first stop: the entry stop of a launch, the attach stop. A launch that would
not stop at the entry (`RunProfile`, a launch whose `StopAtEntry` is False)
stops there all the same and goes on by itself (`TDebugSession.
HandleTargetStopped`, `FContinueAfterEntry`): the stop is not reported. At the
entry stop no `initialization` section has run, in the executable or in a
static package. `profile_start` on a live session needs the program stopped.

**The arena** (`TimingArena.pas`, layout version 2): allocated by the engine
with `VirtualAllocEx` (commit, read-write: 84 MB on a 64-bit target, 21 MB on a
32-bit one, untouched pages cost no memory), header filled by the engine, the
address handed to the runtime once. The header carries what the engine changes
while the program runs (`Paused`, `Epoch`) and the runtime's counters of what it
could not record. One thread slot per thread (claimed with one `lock xadd`,
published in a hash by thread id with one `lock cmpxchg`); a slot whose id comes
back with another stack base belonged to a thread that has gone, and the new
thread claims its own. Per slot a shadow stack (512 frames of 72 bytes: entry
stack pointer, start time, time in timed callees, node, flags, epoch, the x86
original return address, and the frame's open line: its node, start, time in
callees, epoch). Nodes are call paths: (parent node, routine), one root per
thread, found through a hash and claimed atomically; a node is only ever
written by its own thread, so the figures need no lock. Two tables the engine
writes before it installs a module's sites: per routine id a
`TTimingRoutineInfo` (the lines its entry opens, its entry adjustment), per line
id the routine it belongs to. Their capacities (512 K routines and 1 M lines on
x64, 128 K / 256 K on x86) bound what a collection can give ids to; a routine or
line beyond them is left untimed.

**An event.** A stub (`ProfRtEnterStub`, `ProfRtLeaveStub`, `ProfRtLineStub`) is
reached from a trampoline with `push id; call [slot]`; it saves the flags and
every register a callee may change (on x64 the XMM ones too), calls the logic
and returns with `ret pointer-size`. The program's stack pointer at the site is
the stub's plus two pointers. On x64 the stub saves `rbp` first, so that the
program's `rbp`, flags, `rax`-`r11` and `rbx` sit at fixed places below the
site's stack pointer (`S - 24` down to `S - 96`); on x86 `ebp` at `S - 12`, then
the flags, `eax`, `ecx`, `edx`, `ebx`, `esi`, `edi` down to `S - 40` (`ebx`,
`esi`, `edi` and `ebp` are the logic's to keep and saved all the same, so that
every register has its place; arena version 3). The debugger reads them there
for a thread it stops inside the runtime (below).

- **Entry** (`RtEnter`): the thread's slot; a thread already inside the runtime
  records nothing (`Reentries`: a thread the debugger stopped in here and made
  run code); frames whose entry stack pointer is not below the site's are gone
  and closed as exception leaves; the node of (top frame's node, routine); the
  frame pushed; its start time read last, so the bookkeeping is the caller's.
- **Exit** (`RtLeave`): frames below the site's stack pointer were unwound by an
  exception and are closed as exception leaves; the top frame closes only when
  its entry stack pointer is the site's -- the payload of an exit site runs
  just before the `ret`, with the stack pointer the routine was entered with --
  otherwise the exit is not this frame's (`UnmatchedLeaves`).
- **Closing a frame** adds its duration to the node (`calls`, `total`, `self` =
  total minus timed callees, `min`, `max`, `exception_leaves`) and to the
  parent frame's callee time; a frame opened while paused, or before the last
  clear (its epoch), records nothing.

The clock is `rdtsc`, read only with the slot's guard taken (so a thread
stopped at the clock is a thread whose events drop). The collection refuses to
start on a processor without an invariant time stamp counter (CPUID
`80000007h`, EDX bit 8: assumption 13); ticks become nanoseconds at the rate the
engine measures against `QueryPerformanceCounter` over the whole collection
(over a 20 ms spin when the collection is younger than 0.2 s). `QueryPerformanceCounter`
was not chosen for the runtime: a call into `ntdll` from inside a probe, and
measured at 18.0 ns a read against 7.9 for `rdtsc` (`TimingCost -clock`,
median of seven rounds of ten million; two reads per timed call).

### Entry and exit sites

`ChooseTimingSites`, from the routine analysis:

| site | where | span | trampoline |
|---|---|---|---|
| entry | the routine's first byte | its first instructions, five bytes or more, no call, no branch out, no `ret` | `push id; call [enter]`, the displaced run, `jmp S + n` |
| entry on a call | the routine's first call, when fewer than five bytes come before it (x64 `sub rsp, N; call ...`; x86 often the call itself, or `push ebx; mov ebx, eax; call ...`) and they only move the stack pointer by what their bytes say (x64: `push r64`, `sub rsp, imm`, `mov r64, r64`; x86: `push r32`, `push imm`, `sub esp, imm`, `add esp, -imm`, and what writes no `esp`: `mov` into another register or into memory, 8-bit `mov`, `mov r32, imm`, `xor` / `sub` / `add` / `and` / `or` / `test` / `cmp` between registers) | the `E8` call, retargeted: still a call, its target the trampoline | `push id or TIMING_ID_ENTRY_ADJUSTED; call [enter]; jmp callee` |
| exit, x64 and x86 | each `ret` of the routine (role `rerRoutineExit`: not a funclet's, not a finally block's) | the shortest run that ENDS with the `ret` and makes five bytes: the epilogue, instructions that only fall through | the epilogue re-based, `push id; call [leave]`, the `ret` |

An entry on a call reaches the runtime with the stack pointer the call left;
the routine's own (the address of its return address) is that plus its
`EntryAdjust` (the pushes, the `sub`, the call's return address), which the
engine writes into the routine's table entry and the runtime adds when the id
carries `TIMING_ID_ENTRY_ADJUSTED`. Nothing in front of the call may be a branch
or a branch target, so the call runs once per entry. That times the 1.5 % of
x64 routines increment 14 left out (`TimingSample.CallsAtOnce`), and on x86 the
routines whose first instruction is followed by a call (`CallsAtOnce` there is
`call CountAtOnce; ret`: `EntryAdjust` 4, and the `ret` alone is too short for
an exit site, so it is timed through the return thunk as well: both bits in the
pushed id, the thunk written into the routine's own slot at the site's stack
pointer plus 4).

x64 functions that only `.pdata` knows -- the bodies of anonymous methods, whose
line records lie outside every routine of the code map -- are planned like
routines (`TLiveCodeAnalysis.UnmappedTimingPlans`, the analysis coverage already
runs on them), in scope when one of their records is (`TModuleScope.
OutsideRoutines`), and stored as a `method` row of their own named
`<unit>.anonymous method at line N` (the store names records outside routines
after their unit and file only, which would merge every body of a file).

The jump rule holds as for counting spans (complete routine, proven
instructions, no barrier strictly inside, relocatable, rule 6 with the call form
on x64), with one difference: a line start strictly inside a span is allowed
(no line probe goes into a timed routine; a breakpoint planted there takes the
site away first, as in every span). A routine whose entry and exit spans would
overlap is too short. On x64 a routine is timed when its entry and every exit
take a site; one exit without a site leaves it untimed (0.4 % of the routines
of the large x64 image).

**x86: the exits.** Measured with `DevTools\TimingSiteSurvey` (files only):

| image | routines | entry takes a site | every exit takes a site | an exit does not | of those, never called directly |
|---|---|---|---|---|---|
| `Hydra2SingleEXE.exe` x86 | 398 810 | 97.7 % | 59.5 % | 38.1 % | 61.5 % |
| `Hydra2SingleEXE.exe` x64 | 411 229 | 98.5 % | 98.2 % | 0.4 % | 49.8 % |
| `TestTarget.exe` x86 | 422 | 99.5 % | 73.2 % | 26.3 % | 49.5 % |

Exit sites on x86: 59.2 % of 404 568 exits (none: 76 358 too short, 84 346 a
barrier inside -- the continuation of a `finally`, a branch target --, 4 183
jumps out). Timing at the call sites cannot catch 61.5 % of the routines that
need it (never called directly: virtual methods, events, method pointers) nor
any of the 14.1 % of calls that are indirect; merged spans were measured at
increment 0 to bring 45 % down to 40 % only. **Chosen: the return address is
replaced at entry, for the routines that need it** (`TIMING_ID_REPLACE_RETURN`
in the pushed id): the entry stub saves the routine's return address in the
frame and writes the address of `ProfRtReturnThunk` over it; the routine's `ret`
(`ret N` too) lands in the thunk, which asks `RtReturnThunk` for the original
address -- the shallowest frame whose entry stack pointer is below the thunk's
-- closes the frame (and deeper ones an exception left) and returns there with
every register and the flags intact. The x86 exception dispatch reads the
`fs:[0]` chain, never a return address: measured, Delphi exceptions unwind
replaced frames and reach their handlers (`TimingSample -calls`, `Raiser`). The
other routines keep their exit sites, so 59.5 % of the routines keep their
return addresses for the program's own stack tracers and the debugger's walker.
With the replacement, 97.7 % of the routines of the large x86 image are timed.

**The thunk in the debugger's stacks** (the Win32 remainder). A stack slot that
holds the thunk's address stands for the program's return address the runtime
saved: the shadow frame whose entry stack pointer is that slot and whose flags
say `TIMING_FRAME_REPLACED` holds it (`TimingShadow.TimingReplacedReturn`: the
thread's slot through the arena's thread hash, its open frames in one read).

- The x86 walk (`SampleWalk.pas`, rule `swrReturnThunk`): a return address read
  from a slot a code path names, or from a saved-EBP link, that equals the
  table's `ReturnThunk` is mapped through its `ReturnMapper` (the stack's
  `ThreadId` says whose shadow stack) before anything judges it -- the slot
  check, the call-site proof. The walk goes on to the program's caller. The
  stop-time walk (`TWin32Debugger.WalkTable`) and every sampler set both
  (`IStackSampleTarget.SampleReturnThunk`, `TSamplerCore.Bind`): a sampling
  collection that follows a timing one still meets frames the timing
  collection replaced, for as long as they live.
- Step out: `CallerReturnAddress` is the walk's frame 1, so its one-shot goes
  on the program's return address; the routine's `ret` runs the thunk, which
  returns there with the stack pointer of the plain run.
- A step judged by single steps that reaches the runtime -- the routine's `ret`
  lands in the thunk, a line site's trampoline calls a stub -- keeps stepping
  until it is back in the program (`StepOnThroughTimingRuntime`, x86 only): the
  thunk returns to the program's address and the step is judged there, as
  without a collection. Judged inside the runtime, a step over a routine's last
  line stopped in the thunk.
- A thread at the thunk's first instruction (the `ret` has run, nothing is
  pushed): the frame the thunk will close -- the shallowest open frame whose
  entry stack pointer is below the thread's -- gives the program counter
  (`TimingShadow.TimingThunkReturn`, the runtime's own rule).

**What the program's own stack tracer sees** cannot be mapped from outside.
While a timing collection is armed on a 32-bit program, a routine timed through
the thunk (an exit no site fits: about 38 % of the routines of a large image;
in `TimingSample` `Outer`, `WithFinally`, `Raiser`, `LineWork`, `ThunkTwice`,
`ThunkSpin`, `CallsAtOnce`) has `DelphiProfRt32.dll`'s `ProfRtReturnThunk` in
its return slot. An in-process tracer that walks return addresses (JCL's
`JclStackTrace`, madExcept, EurekaLog, a `TStackTrace` of its own) reads that
address for the routine's caller, and one that keeps only words a call precedes
(`ValidCallSite`) drops the frame and the rest of that chain from it: the
caller of every such routine on the stack is missing or named as the runtime.
Exception dispatch is not affected (it follows the `fs:[0]` chain). It lasts
while such a frame is on a stack: from the routine's entry with the collection
armed until it returns, a frame entered before the collection stopped included.
Routines with an exit site, and every routine with no collection, are shown as
always.

### Line-level time

`level: "line"` (increment 15), both bitnesses (the 32-bit refusal of increment
15 is gone with the Win32 remainder).

**Sites.** For every timed routine, `ChooseTimingSites` with `LineSites` gives
each confirmed line record one of three things:

- the records before the end of the entry span (the `begin`, and for an entry
  on a call the records up to the call): the first is the routine's
  `EntryLine`, the last other one its `SpanLine`; the entry opens them (a pass
  each);
- a record inside an exit span (the `end`): that exit's line; the exit site
  pushes `TIMING_EXIT_LINE or line` instead of the routine's id (which an exit
  does not use) and records the line's pass before it closes the frame;
- every other record: a cheap counting form (`ChooseCountingForm` without the
  `$CC`-entered form: a retargeted call, a jump, the call form), a LINE site
  whose trampoline is the entry's with the line stub's slot
  (`push line; call [line]`, the displaced run, `jmp S + n`; on a call
  `push line or TIMING_LINE_RETARGETED; call [line]; jmp callee`). A form whose
  span would meet a timing span, or no form at all, leaves the line without an
  event: its time is the previous line's.

Line ids are per (routine id, file, line), so the records of one line share an
id; the engine writes the line's routine into the line table.

x86, a routine timed through the return thunk: its line sites are chosen as
above with no exit span planted (none meets a site, none takes a record). The
record every `ret` of the routine lies in (its `end`), when no form fits it,
is passed by the thunk: the routine's table entry carries it
(`TTimingRoutineInfo.ExitLine`), and `RtReturnThunk` opens it at the frame's
close, a pass with no time, as an exit site does (`ChooseThunkExitLine`).

**The runtime.** Each shadow frame keeps its open line (node, start, time in
timed callees, epoch). A line event (`RtLine`): frames below the program's
stack pointer at the site (one pointer above the stub's for a retargeted call)
were left by an exception and are closed as exception leaves; then, if the
thread's top frame is a frame of the line's routine, its open line is closed and
the new one opened; otherwise the event counts the pass and nothing else
(`LinesOutsideFrame`: a routine with no frame of its own on the shadow stack --
a `finally` funclet the system unwinder runs during an exception, a routine
begun before the collection, one deeper than the shadow stack). A frame's open
line is closed whenever the frame is: at its exit, at an exception leave, at the
x86 thunk. A line node is (the thread's root node, `TIMING_LINE_NODE or line`):
per line and thread, whatever the call path; its `Calls` are passes, its
`Depth` the activations of the line open on the thread.

**What the numbers are.** `hits`: passes (a `for` header counts its entry and
every back edge, as coverage does). `self`: from the line's pass to the next
event of the same frame, less the time spent in timed callees meanwhile (the
child time a closing frame hands its parent goes to the parent's open line
too). `total`: the same with the callees, added only when the line's open
activations on the thread drop to zero -- the outermost activation -- so a line
that recurses into its own routine is counted once, and a line's total is never
above its routine's. Both include the probes' cost of the events inside them
(no compensation), and the bookkeeping of an event is in neither line (each
line's time starts after the event's own reads). An exception that leaves a
line closes it when the next event of an outer frame (or that frame's exit)
reconciles the shadow stack: its time runs up to there, the unwinding
included. `line_stat` (shared schema) holds the sums over threads per (file,
line, method), written at every read with `timing_stat`; `profile_annotate_source`
reads it (`TimingReport.TimingAnnotateText`).

### A thread stopped inside the runtime

x64. `FillStackWalkContext` (the seed of every walk: the call stack, the
sampler's reference walk) maps a thread whose program counter lies in the
runtime module out of it (`MapOutOfTimingRuntime`): the thread's slot in the
arena (by thread id, live, its guard taken: `InRuntime`) records the site's
stack pointer and the return address into the trampoline; the return address
is mapped out of the trampoline (`TCountingPatchTable.MapAddress`), and the
saved registers are read below the stack pointer where the stub put them. The
walk starts at the site as the program, and the runtime's frames -- stubs with
no unwind data a walker could cross -- are not shown. The registers view still
shows the machine. In the few instructions of an event before its slot is
found, and after the guard is given back, nothing is mapped. Nothing of this
runs without the runtime loaded.

x86 (`TWin32Debugger.MapOutOfTimingRuntime32`, from `FillStackWalkContext` and
from `CallerReturnAddress`, so a step out of such a stop leaves the program's
frame): the slot is found through the arena's thread hash
(`TimingShadow.FindTimingThread`); three places.

| where the thread stands | `InRuntime` | the program counter | the stack pointer | the registers (`edi` .. `ebp`) |
|---|---|---|---|---|
| in an event | `TIMING_IN_EVENT` | `SiteReturn` mapped out of the trampoline | `SiteSP` plus the map's adjustment | at `SiteSP - 40` .. `SiteSP - 12` |
| in the return thunk | `TIMING_IN_THUNK` (set by `RtReturnThunk` while it closes the frames, with `SiteReturn` = the program's own return address, `SiteSP` = the stack pointer the `ret` left) | `SiteReturn` | `SiteSP` | at `SiteSP - 36` .. `SiteSP - 8` |
| at the thunk's first instruction | (not yet) | the frame the thunk will close (`TimingThunkReturn`) | unchanged | unchanged |

Elsewhere in the runtime -- the few instructions of an event before its slot is
found and after the guard is given back, the thunk before `RtReturnThunk` has
found its frame -- nothing is mapped and the runtime's frames show.

### The collector

`TTimingProfiler` (`TimingProfiler.pas`), the collector pattern of
`TSamplingProfiler`: `TProfilerHost` owns it for a collection with `mode =
"timing"`; it takes `include` / `exclude` / `name` / `startPaused` /
`acceptBreakpointBytesLeftBehind`, and refuses `appendTo`, `reference`,
`exactCounts`, `intervalMs` by name. One collection per debug session: timing,
coverage and sampling never share one (the trampolines and the runtime would be
in what the others measure).

A module is considered when the runtime is in (every loaded module at that
moment, later ones at their load event, a module whose debug information was
still indexing at a later pump turn): its code map, the routines the scope
selects (a routine is in scope when one of its line records is), their plans
(`TLiveCodeAnalysis.TimingPlans`, and on x64 `UnmappedTimingPlans`), the routines
registered in the store (`RegisterSampledModule`, through each routine's first
line record: the `method` rows sampling writes; at line level every record with
an event too), an id per routine (and per line) for the collection, the
runtime's tables for the new ids, and the sites (`ArmTimingSites`: the counting
table's checks against the live process, writes in runs, threads held unless
the process is stopped). The plans make sure of the module's whole code map,
which rebuilds it when better debug information has arrived since it was
handed out: the map in hand is then freed and the selection's indexes belong to
another map. A module whose map changed under its plans is considered again at
a later turn (before that check: an `ERangeError` in the range-checked runner at
the first read of the map after the plans, in two of six filtered runs of the
timing tests, 2026-11-30). The check compares `TModuleCodeMap.Serial`, read
before the plans: compared by reference it let through a rebuilt map that the
memory manager had put at the freed one's address, and the same `ERangeError`
came back now and then (a load-sensitive `DetachWithTheRuntimeLoaded`, located
with `RUNTESTS_TRACE_CHECKS=1`). The runtime module itself is never timed. A site withdrawn
with a collection comes back for the next one in the same mapping, with the new
id written into its trampoline.

**Reading.** At every query (`OpenResults` -> `Snapshot`), at a pause and a
clear, at the end. The engine copies the header, the threads and the nodes in
use (`ReadTimingArena`); at the process's exit event it keeps that copy before
the event is continued (`KeepTimingArena`): after it the memory is gone. Per
node: `timing_tree` (one root per thread, method -1, its total the sum of its
children; nodes a clear left behind count nothing); per routine, `timing_stat`:
calls, self, min, max and exception leaves summed over its nodes, total over the
nodes with no ancestor of the same routine (recursion counted once); `thread`
rows (calls entered as `samples`); at line level `line_stat` from the line
nodes, which the tree and the roots' totals leave out. Each write replaces the
last one.

**Pause, clear, stop.** Pause writes `Paused` = 1: frames still open and close,
nothing is recorded. Clear increments `Epoch`: what was recorded reads as zero
(each node zeroes itself at its next update), and activations begun before are
not recorded. Stop takes the sites away (`DisarmTimingSites`, threads held) and
writes the results; the runtime stays.

### Cost

`DevTools\TimingCost` (DAP_LOG=0, Ryzen 9 5950X, median of 3):

| | x64 | x86 |
|---|---|---|
| one timed call, entry and exit (`TimingSample -loop 20000000`, `Twice`) | 55 ns | 66 ns (increment 14); Win32 remainder, median of 5, two rounds: 73.5 ns the runtime of `HEAD`, 75.1 / 74.7 ns the one with the fixed register layout |
| one call timed through the return thunk (`-thunkloop 20000000`, `ThunkTwice`: entry site and thunk) | -- | 76.0 ns `HEAD`, 80.7 / 80.4 ns now: the thunk costs about 5 ns more than an exit site |
| `PrebuildIdx -verify -j 1` (27 sidecars, 112 routines timed, 1.27 million calls) | 1 708 -> 2 215 ms (+30 %), every sidecar verified | a 32-bit build (`dcc32 -V -VN -VR -GD`, the same 27 sidecars): 989 routines timed, 420 through the thunk, 5.23 million calls: 1 740 -> 2 446 ms (+41 %), every sidecar verified |
| `PrebuildIdx -verify -j 8` (58 threads) | 1 397 -> 1 781 ms (+27 %), every sidecar verified | -- |
| loading the runtime (both calls in the target) | 0.6-0.8 ms | 0.9 ms |
| arena (increment 15: frames of 72 bytes, the routine and line tables) | 84 MB committed (60 before) | 21 MB (15 before) |
| one line pass, level line (`TimingSample -lineloop 10000000`: three passes a loop pass, no call; 30 million passes) | 33.3 ns (debugged 93 ms, per routine 156 ms, per line 1 156 ms) | 44.7 / 45.8 / 45.2 ns (debugged 81 ms, per line 1 497-1 512 ms) |
| `PrebuildIdx -verify -j 1`, level line (119 routines, 2 178 lines with a site, 169 without an event; 3.02 billion passes) | debugged 1 860 ms, per routine 1 813 ms, per line 54 317 ms (29x): 17.4 ns per pass; exit code 0, no sidecar mismatched | the 32-bit build: 2 558 lines with a site, 115 opened by an entry, 436 passed at an exit or by the thunk, 266 without an event; 2.91 billion passes: debugged 1 718 ms, per routine 2 398 ms, per line 65 989 ms (27.5x): 21.8 ns per pass; exit code 0, no sidecar mismatched |

The per-call figure is the probes' own cost, in the times reported (no
compensation): a routine that does nothing reads about 50 ns per call; a line
pass's own cost (about 20-30 ns) is in the line that runs across the event.
A program whose hot loops are a few instructions a line runs tens of times
slower per line: line level is for finding the line inside a routine the
routine level has already named.

Without a timing collection the breakpoint path costs the same
(`BreakpointHitCost`, `ProfilerSample -spin 20000`, the engine of `HEAD` before
and the changed one after, two rounds each): x64 127.0 / 162.0 µs before,
153.7 / 156.4 after; x86 186.1 / 209.2 before, 201.5 / 177.0 after -- the
spread of one build between rounds is larger than the difference. Increment 15,
x64: 134.3 / 161.1 µs before, 139.4 / 133.2 after. The Win32 remainder (four
rounds x64, two x86, median of 3 each): x64 133.0 / 127.9 / 138.8 / 151.9 µs
before, 139.9 / 155.5 / 130.3 / 131.2 after; x86 154.9 / 157.3 before, 155.7 /
164.8 after.

Large x86 image (`TimingSiteSurvey`, `Hydra2SingleEXE.exe` x86, 398 810
routines): entries 97.7 % jump, 0.7 % on the routine's first call (new), 1.6 %
none (2.3 % before); with the return thunk 98.4 % of the routines are timed
(97.7 % before).

### Limits

- x86: anonymous-method bodies are not timed, at either level: only a MAP names
  their entry, and nothing in the code proves it (the body is reached only
  through the closure's interface method table, data, by an adjustor stub that
  no debug information names); a multi-byte patch there would rest on the debug
  information alone. Their time is their caller's.
- On x86, while a collection is armed, a routine timed through the return thunk
  shows the thunk to the program's own stack tracers (above, "The thunk in the
  debugger's stacks"). The debugger's call stack, its step out and steps, and
  every sampler map it back.
- A thread stopped inside the runtime: its call stack is the program's, its
  registers view still the machine's. Stopped in the few instructions of an
  event before its slot is found or after its guard is given back (on x86 also
  in the thunk before `RtReturnThunk` has found the frame), it shows the
  runtime's frames.
- Line level: a line no cheap probe fits (or whose probe would meet an entry
  or exit span) has no event, and its time is the previous line's; the `$CC`
  form is never used for time. A finally block the system unwinder runs during
  an exception counts its lines' passes with no time; that time is in the line
  the exception left. On x86 the same holds for the lines of an `except`
  handler: Delphi's `_HandleOnException` jumps to the handler with `ebp` the
  frame's but `esp` still on the dispatcher's stack, below the frames the
  exception left, so the handler's lines are passes without their frame
  (`TimingSample -lines`: 15 of 15 handled raises, 0 on x64); their time is in
  the line the exception left, up to the routine's next event after the
  handler. Below the shadow stack's 512 frames, the lines of a recursion are
  taken against the deepest frame of the routine there is (the top frame); the
  lines of any other routine count as passes without time.
- Elapsed time, probe cost included; per-thread, so a preempted routine counts
  the time it waited.
- Coverage and timing one after the other in one process: the spans of the
  first collection's withdrawn sites stay reserved in the counting table, so
  the second refuses a site that overlaps one (coverage falls back to a
  one-shot there; timing leaves the routine untimed). A withdrawn timing site
  is never reused as a counting site (`Install` checks `Timing`); guarded, no
  test builds the sequence.
- A thread slot is never given back: a program that creates more than 1 024
  threads (256 on x86) in its life loses the events of the later ones
  (`noThreadSlot`). Recursion deeper than 512 timed frames drops the deeper
  entries (`tooDeep`).

## Frames versus the active frame

A stop answers two questions that look like one, and conflating them cost a
real defect: **which frames exist** and **which frame the session answers for**.

- `TDebugSession.GetCallStack` answers the first. It reports EVERY frame the
  walk produced, including the one the exception was delivered in — an
  `ntdll` frame that took an access violation is the whole reason the user
  opened the debugger, and it stays at index 0.
- `TDebugSession.DefaultFrameIndex` answers the second. It is the frame that
  `GetLocals`, a frame-less `Evaluate`, and `GetCurrentLocation` resolve
  against when the client has not selected one.

Naming frame 0 and naming no frame must produce the SAME answer at an ordinary
stop, because they describe the same frame — and for a long time they did not.
`SelectFrame(0)` CLEARED the active frame, on the reasoning that the stopped RIP
already is frame 0. True about the code location, false about what the engine
then knows: the cached frame record also carries the function's NAME and entry
address, and the no-frame path (`ApplyDefaultFrame`) SETS both. A main-block
inline variable is keyed by the program procedure's name, so the same expression
resolved with no `frameId` and answered `<name: not found>` with `frameId: 0`,
which is what VS Code's watch always sends. `SelectFrame` now selects index 0
like any other index; only a frame with no frame pointer still clears.

`DefaultFrameIndexFor` computes it, and the rule has exactly two cases:

| stop | default frame |
|---|---|
| ordinary (breakpoint, step, pause, data breakpoint) | 0 — the stopped RIP *is* the frame of interest |
| exception | the first frame that has a source file |

At an exception stop the thread is parked wherever the exception was
*delivered*: inside the RTL's raise machinery for a Delphi `raise`, inside OS
code for a hardware fault. Neither has user locals. The frame that does is the
nearest one below it with a source file — and "has a source file" is a property
of the frame, not an inference about intent. It is set once per stop, in
`HandleTargetStopped`, so DAP, MCP and the session API cannot disagree about it,
and recomputed by `SetLastFrames` on every re-walk so it can never index a frame
from a previous walk. Frames of a NON-stopped thread always default to 0: that
thread's top frame is an ordinary frame.

### Why this is not the old trim

`TSourceResolver.TrimRaisePlumbing` used to *delete* the leading frames — every
frame, up to the first whose source resolved on disk — and the trimmed array was
assigned to `FLastFrames`, so the frames were not hidden, they were gone. For a
Delphi `raise` that produced the right answer for the wrong reason. For a
hardware fault it discarded the fault. The trim now drops only frames it can
NAME as raise plumbing (`IsRaisePlumbingFrame`, exact match on the last name
segment), never the whole stack; everything else that used to depend on the trim
depends on `DefaultFrameIndex` instead.

### Explicit selection always wins

`SelectFrame(Index)` is an explicit selection for **every** index, 0 included,
and beats the default. A client that clicks the faulting frame gets that frame —
empty locals and all — rather than a different frame's variables under its name.
`ClearFrame` drops the selection and restores the default.

"The client named frame 0" and "the client named no frame" therefore have to
stay distinguishable, which is what `DEFAULT_FRAME_INDEX` (= -1) is for. Each
frontend decides by the PRESENCE of the field, never its value:

- DAP `scopes` / `evaluate`: `Args.FindValue('frameId') <> nil`. The spec makes
  `frameId` mandatory on `scopes`, so in practice VS Code always names a frame
  there; a `variables` request on the Locals scope that arrives before any
  `scopes` takes the default.
- MCP: `Args.FindValue('frameIndex') <> nil`. Omitting `frameIndex` takes the
  default; passing `frameIndex: 0` asks for the top frame.

A consequence worth stating plainly: at an exception stop VS Code auto-focuses
frame 0 and issues `scopes(frameId: 0)`, so the Variables panel shows that
frame's locals — empty for OS code, with `$exception` still present because it
is frame-independent. Selecting the frame below it in the Call Stack shows the
raising procedure's variables. This is the honest reading of the protocol: the
adapter cannot distinguish the client's automatic focus from a user's click, and
answering for a frame the client did not name is the failure mode this whole
section exists to prevent.

## Frame symbol attribution

Every `TSessionFrame` carries `ModuleName` and
`Symbols: TSymbolAvailability` (`DebugInfoTypes.pas`:
`saUnknownModule` / `saNoSymbols` / `saIndexing` / `saLoaded`), filled in
`TDebugSession.FrameToSession` from `TModuleSymbolLoader.DescribeAddress`.
`DescribeAddress` covers the main exe (matched against `IDebugTarget.ImageBase`
plus the PE `SizeOfImage`, since the exe is deliberately absent from the runtime
module registry) as well as every registered DLL/BPL, and is purely descriptive —
it never triggers a symbol load, so it is safe to call while rendering a stack.

This exists because a frame the providers cannot name used to render identically
in three different situations: an address in no known module, a module built
without debug info, and a module whose index is still building. The DAP frontend
emits `moduleId` and names such a frame `0x… (module: reason)`; the MCP frontend
emits `module` plus a `symbols` field on every frame.

### Argument values on a frame

A frame reads `EdgeFactorial(N: 3)`, not just `EdgeFactorial`. Which call went
wrong is a question about the values; the routine names only say the route.

`TDebugSession.AppendFrameArguments` fills `TSessionFrame.Arguments` after the
stack is built. Per frame it makes that frame active
(`SetActiveFrame` with its RBP / entry / IP — the same call `SelectFrame` makes),
reads its locals, and keeps the ones marked `spsParameter`.

This is the only part of the stack path that costs debuggee round trips, so it
is bounded on three axes and the bounds are visible rather than silent: the top
**16 frames** (the ones a human reads), **8 arguments** per frame with a
trailing `...` when there are more, and **40 characters** per value. The hex
echo the shared formatter appends to integers (`1  (0x1)`) is stripped — right
in the Variables panel, twice the width in a label whose whole purpose is the
value.

`RestoreFrameSelection` puts back whatever frame the client had selected.
Walking the stack must not move the frame the Variables panel is showing.

**Which symbols are the parameters** is decided in the TD32 reader
(`MarkParametersByDeclaredCount`), and neither half of it is guessed: the COUNT
comes from the routine's own signature record (`LF_PROCEDURE` / `LF_MFUNCTION`
`parmCount`, plus the implicit `Self` when `thisType` is set), and the ORDER
comes from the symbol stream, which emits a routine's symbols in declaration
order. If the signature claims more parameters than the routine has symbols,
nothing is marked — confident wrong labels on real variables are worse than
none.

The offsets cannot answer it, which is worth stating because it looks like they
should. Measured on `TWidget.Sum5` (`DevTools\LocalsLookupProbe`):

| | Self | A | B | C | D | E | Result |
|---|---:|---:|---:|---:|---:|---:|---:|
| x64 | +16 | +24 | +32 | +40 | +48 | +56 | −4 |
| x86 | −4 | −8 | −12 | +16 | +12 | +8 | −16 |

On x86 the register-passed parameters are spilled to negative offsets among the
body locals, and only the stack-passed tail is positive. A sign test would be
right on x64 and confidently wrong on x86.

**On x64 the count is not enough, and the sign is used.** dcc64 writes NO
symbol record for a parameter the routine never reads; dcc32 does. Measured in
the field on `TfrmTABPuntiVendita.DataSetAfterOpen(DataSet: TDataSet)` (its
Win64 BPL's symbols: `Self` alone; Win32: `Self`, `DataSet`) and on
`BreakpointSample -params`. Counting the first N records then took a body local
for the missing parameter (`forzagirobtnClick(Sender)` showed its local `frm`
as the argument, VCL's `TControl.WndProc` showed `KeyState`, `WheelMsg`), or,
with fewer records than declared parameters, marked nothing and the frame read
the bare declared type. So on a PE32+ image (`MarkX64Parameters`) a record is a
parameter only when it is within the declared count AND above the frame
(offset > 0); a record below it is a body local; a register record (offset 0)
stays unknown. x86 keeps the count rule.

A parameter the signature declares but no record stands for is **not left
out** of the frame's label: `ParametersWithoutARecord` matches the declared
types against the recorded parameters in order and appends each unmatched one
as `<TDataSet: no debug record>` (when the order does not line up, only the
number missing is said). Its value is gone: dcc64 does not spill a parameter it
never reads, so there is nothing on the frame to read. `get_locals` lists the
recorded symbols only.

**When a frame has no parameter symbols at all**, the label falls back to the
routine's DECLARED parameter list, read from its own signature record
(`TryGetProcSignatureByRva`: `LF_PROCEDURE` argList at payload+8, or
`LF_MFUNCTION` at payload+16 with `Self` implied by a nonzero `thisType`). A
module built without local symbols still carries type records, so a frame there
reads `NoLocalsAdd(Integer, Integer)` instead of a bare name — which at least
says the routine takes arguments, and separates overloads that otherwise render
alike.

Types only, and no invented names: a CV ARGLIST is a list of type ids and holds
no parameter names, so `arg1`, `arg2` would dress a positional list up as source
it is not. The two shapes stay distinguishable on sight — values render as
`N: 3`, declared types as a bare `Integer`.

The merge in `DebugInfoSet` is **upgrade-only** for this field: a provider
claiming "parameter" is stating a positive finding, while one claiming "local"
may only mean that its format cannot tell. RSM tags nothing but `var`/`out`
parameters, so before this rule an RSM augment silently downgraded every
by-value argument TD32 had correctly identified — and the arguments came out
empty, which reads as "this frame has none".

### Naming a frame from the module's export table

When no provider owns the address, `TWinDebugger.SymbolicateAddress` falls back
to the export directory of the module containing it
(`NameFromModuleExports` -> `ExportedSymbolAt` -> `ExportIndexOf`). The frame is
rendered `module!Routine+$offset`, e.g. `ntdll.dll!RtlUserThreadStart+$21`.

- The directory is read out of the **live image** with `ReadProcessMemoryAt`, in
  a single read of the whole export data directory, then parsed locally. A read
  per field would mean thousands of round-trips into a stopped debuggee for a
  module the size of ntdll, on the path a human is waiting on.
- The result is cached per module base (`FExportIndexes`), **including when it is
  empty**, so a module without exports is walked once and not once per frame.
- Forwarders are skipped: their "address" is a string inside the export
  directory, and the code they name lives in a different module entirely.
- `Symbols` stays `saNoSymbols`. An export-derived name is not symbols, and the
  three-way distinction above must survive the frame acquiring a label.

What this can and cannot say is the whole point of the `!` in the rendering: an
export table records where each **exported** routine starts, so an address inside
a routine that is not exported is attributed to the exported one before it. On
x64 that is usually exact for the OS tail (`RtlUserThreadStart` is exported); in
a WOW64 process the 32-bit ntdll does not export its thread starter.

The `+$offset` alone did not make that clear: in the field a Win32 frame inside
`System.Classes.StdWndProc` (not exported) read `rtl290.bpl!...WriteHeight+$..`
and was taken for the routine. Measured on the shipped rtl290.map:
`StdWndProc` starts 12 bytes after the exported `TDataModule.WriteHeight`, so no
distance threshold can tell; only the routine's extent can
(`ExportExtentHolds`):

| what is known | rendering |
|---|---|
| offset 0, or x64 `.pdata` puts the address in the export's routine (chained parts followed to the primary) | `rtl290.bpl!System.Classes.TDataModule.WriteHeight+$C` |
| x64 `.pdata` puts it in another routine | `rtl290.bpl+$1341F8 (not exported; after System.Classes.TDataModule.WriteHeight+$C)`, no entry address |
| nothing says where the export ends (x86, or no `.pdata` entry) | `ntdll.dll!RtlGetAppContainerNamedObjectPath+$230 (nearest export)` |

A `.map` or `.jdbg` beside the module gives the real name before any of this is
reached (the ordinary symbol path; `bin\rtl290.map` names `StdWndProc`). The
export table is the last resort.

**Delphi package exports are demangled** (`PeSymbolSupport.DelphiExportDisplayName`,
also for the sampling profiler's export-named frames): dcc32's
`@Vcl@Controls@TControl@Click$qqrv` and dcc64's `_ZN3Vcl8Controls8TControl5ClickEv`
both read `Vcl.Controls.TControl.Click`, a constructor (`C1`..`C3`) `Create`; any
other shape (a system DLL's `CreateFileW`, a template, a substitution) is shown
as it is. The wait-frame rule of the sampler still matches the raw name.

### Placeholder source for a frame with no source file (DAP)

Naming such a frame is not enough. A DAP `stackFrame` with **no `source` at all**
gives the client nothing to open, so a stop in sourceless code is
indistinguishable in the editor from no stop at all: the debug view does not come
forward, no editor appears, and the only sign the target stopped is that it went
quiet. Reported from the field on a design-time package session, where the IDE
stopped at `0x76549F54 (kernelbase.dll: no symbols)` and the editor did nothing.

Every frame that would otherwise carry no `source` now gets one built on a
**`sourceReference`** rather than a path (`TDapServer.AttachPlaceholderSource`),
with `origin` set to the module. **No `presentationHint`** — `deemphasize` was
tried first, to grey the entry and keep it out of recent files, and it defeated
the entire point: VS Code treats a deemphasized source as one the user is not
meant to look at and will not open it when the frame is focused, so the stop
stayed just as invisible as it was with no source at all (verified in the
field: the frame label rendered, but no editor ever appeared). The `source`
request (`HandleSource`) returns a generated document that names the address,
the module and the function, states plainly that the debugger IS stopped
there, and spells out which of the four `TSymbolAvailability` reasons applies
together with what to do about it.

References are minted per frame LABEL and reused (`FSynthSourceRefs` /
`FSynthSourceTexts`), so the client can cache content and a long session does not
mint a reference per stack request. They start at 1 because 0 means "use the
path".

MCP needs no equivalent: it has no editor to drive, and it already reports
`module` + `symbols` on every frame.

Pinned by `Test_SourcelessFrame_HasPlaceholderDocument`, which uses the parked
worker thread (`Sleep(INFINITE)`, so the bottom of its stack is always
ntdll/kernel32) and fails loudly if no sourceless frame is present rather than
passing vacuously.

#### The document's content — increment 5 (ASSEMBLY_LEVEL_DEBUGGING.md)

MEASURED 2026-08-09 in VS Code: selecting a sourceless frame opens THIS
document, not the client's own Disassembly View — the placeholder does not
compete with disassembly, it precludes it (`KNOWN_UNKNOWNS.md`'s "does the
placeholder suppress VS Code's own disassembly" question is answered by this
one fact and the entry has been removed). So the document has to carry the
weight on its own, and `SyntheticSourceText` (`DapServer.pas`) now does:

**And the follow-up question — "then why not just get out of the way and let the
client show its own disassembly?" — is also MEASURED, 2026-08-09, not argued.**
The adapter cannot open a Disassembly View: DAP has no request for it, so the
only levers are attaching a `source` or not. The launch flag
`noSourcePlaceholder: false` was added to suppress the placeholder entirely and
run exactly that comparison. Result, from the maintainer at the keyboard:
**with no source attached, double-clicking a sourceless frame does NOTHING.**
VS Code offers no fallback of its own. So the real choice was never "our
document versus the client's disassembly view" — it was "our document versus
silence", which is the condition this document was built to end.

The flag stays, and not as a leftover: it is how that measurement was made, and
it is how it gets re-made against a different editor or a future VS Code, where
the answer may differ. Default is `true` — the placeholder is attached.

1. The header, unchanged from before this increment: address, module,
   function, which of the four `TSymbolAvailability` reasons applies, and
   advice specific to that reason.
2. A disassembly section, `BuildPlaceholderDisassembly`, appended below it.
   Same mechanism the `disassemble` request uses (`DISASSEMBLY_PLAN.md`
   increment 6): the same `TZydisDisassembler` construction, the same
   `IDebugTarget.ReadCodeMemoryAt` byte reader (restores this debugger's own
   planted `INT3` bytes before decoding — never a raw read, so a breakpoint
   sitting on the current instruction cannot show up as `int3`), the same
   symbol/line lookups. `NearestInstructionBoundaryBefore`, falling back to
   `NearestExportedEntryBefore`, plus `DisassembleBackward` supply up to 8
   PROVEN instructions before the frame's PC (proven-boundary-only, per
   `DISASSEMBLY_PLAN.md`'s "before" decision — no boundary or an unproven span
   means fewer, or zero, "before" lines, never a guessed one); a plain forward
   `Disassemble` call supplies 16 instructions starting exactly at the PC (so
   the current instruction is always the first forward line). Each line
   (`FormatPlaceholderInstruction`) shows the address, the nearest symbol +
   offset or an explicit `(no symbol)` — never a blank column — the decoded
   mnemonic, and, when the line table has one for THAT INSTRUCTION'S OWN
   address (independently of whether the frame's own PC has one), the source
   file and line: the resolved full path when `ResolveSourcePath` finds it,
   or the bare name plus "(not found in the source path)" when it does not —
   naming the file IS the actionable answer in exactly that case
   (`ASSEMBLY_LEVEL_DEBUGGING.md`'s "line known, file missing" distinction).
   The current instruction gets a `=>` marker AND a `<-- current instruction`
   suffix — both, so the mark survives being read as either a symbol or plain
   text.
3. **Zydis is optional.** When `IDisassembler.Available` is False, the section
   is one line naming the REAL reason (`Disasm.StatusText`) — never a guess,
   never a claim that decoding failed for a reason it did not. When nothing
   at all was readable at the PC (unmapped/protected memory), the section
   says that plainly instead of rendering an empty list.
4. A closing line about the Disassembly View, phrased so it is true whether
   or not a "jump to disassembly" command exists in the Call Stack context
   menu (unconfirmed, and the plan explicitly forbids writing a sentence that
   assumes it): "An editor's own Disassembly View, **where it offers one**,
   can show more of this routine than this snippet, with gutter breakpoints
   and scrolling."

Verified end-to-end via the parked-worker-thread fixture (the same one
`Test_SourcelessFrame_HasPlaceholderDocument` uses): the ntdll/kernel32 case
(`saNoSymbols`) renders a real decoded syscall stub with the current
instruction marked and every line honestly `(no symbol)`. The `saLoaded`
case (debug info loaded, this address not covered by it) uses the identical
`BuildPlaceholderDisassembly` code path — only the header's `Reason`/`Advice`
text differs, which is unchanged pre-increment-5 code — but was not exercised
by an automated fixture in this increment: `DebuggerTests\TestTarget\
NoSourceStop.dpr` was built for exactly this, but at the time an exception stop
on it did not reach a sourceless frame at all. That was `TrimRaisePlumbing`
discarding the faulting frame, not a property of the stop — see "Frames versus
the active frame" above. `NoSourceStop.exe -os` now reports the faulting `ntdll`
frame at index 0, so it IS usable as a sourceless-frame fixture; the `saLoaded`
rendering still has no automated coverage.

## Local variable readout

`GetLocalValues`:

1. Read `RIP`, look up the enclosing function name and entry RVA.
2. `CollectLocalsForFrame` — for each `TLocalSymbol`, compute
   `Address = RBP + ((RbpOffset div 2) + FrameSize)` and read the value. For
   a parameter passed by reference the address, the type and the value are
   those of the caller's variable ("Parameters passed by reference" below).
3. Walk the lexical-scope chain via
   `IFunctionNameProvider.GetEnclosingProcedure`. Each parent's RBP is
   recovered from the hidden parent-frame pointer at
   `ChildRBP + ChildFrameSize + 0x10` (Win64 home slot for RCX).
   Locals from each parent are surfaced prefixed with the ENCLOSING ROUTINE'S
   OWN NAME plus a dot (`RunOuter.Total`, not `parent.Total`), so a name at
   depth 2 says which routine it came from; cap at depth 32.

The read width per local comes from `LocalReadSize` (`DelphiValueReaders`),
which distinguishes genuinely 8-byte types from pointer-sized ones; the latter
take the TARGET's pointer size, so a pointer local on a 32-bit target reads its
own 4-byte slot instead of that slot plus its neighbour.

`FrameSize` is read by disassembling the prologue (`ReadPrologInfo`, virtual —
the x86 decoder is described under "Target architecture"). On x64:
- `55 48 83 EC NN`               → `NN` (frame < 128)
- `55 48 81 EC NN NN NN NN`      → `imm32`
- a frame larger than a page inserts a fixed 22-byte stack-probe loop between
  the pushes and the real `sub rsp`, which the matcher steps over after
  verifying its signature at the expected offsets.

`ReadPrologInfo` also reports whether the prologue was **understood**, and all
four callers are obliged to check it. A failed match used to return zero, which
is indistinguishable from a function with no locals, so every address derived
from the frame size was silently wrong rather than absent. "No frame
recognised" now means refuse: the parameter home slot returns its documented
"unavailable" 0, the parent-frame walk stops, and `CollectLocalsForFrame`
reports no locals. This matters beyond large frames — a pure-`asm` routine that
never names a parameter compiles without a frame at all while debug info still
lists the parameter, and the RTL is full of them.

The offset bases (`LocalsOffsetBase` / `ParamsOffsetBase`) are virtual too: the
x64 anchors below exist because its frame pointer is established after the
allocation, and they are 0 on x86.

### Frames whose locals are not at rbp (x64)

Every address above is "the frame's `rbp` plus an offset", and
`TStackFrame.FrameRBP` is that base. Two kinds of frame have no `rbp` of their
own; for those the stack walk puts the address the SAME offsets work from into
`FrameRBP` (`TWinDebugger.AdjustFrameBasesForLocals`, called by
`GetStackFrames`), and `GetLocalValues` and `CurrentFrameParamHomeAddr` take
frame 0's base from there (`TopFrameLocalsBase`). x86 is not touched: dcc32
gives every such routine a frame and runs a finally block in it.

**A routine without a frame pointer.** A routine with parameters and no locals
is compiled as `sub rsp, N` alone: its parameters are spilled to their home
slots and addressed through `rsp`, and `rbp` is still the CALLER's. Read at
`rbp + offset`, a parameter was read out of the caller's frame -- the same
wrong value at every depth of a recursion and in every frame of the stack
(`Recurse` of `BreakpointSample`: 5495392 for `Depth`). The debug information
records the offsets as if a `push rbp` had been made, so the base is the
frame's stack pointer minus eight: `home slot of the first parameter = base +
N + ExtraPushBytes + 16` as in a routine with a frame. The frame's stack
pointer is what `StackWalk64` unwound for it (`TRawStackFrame.StackPtr`).
Recognised by its first bytes (`RoutineHasNoFramePointer`: pushes of
non-volatile registers other than `rbp`, then `sub rsp, imm`); the frame size
still comes from the unwind data, as for any routine. What lies BELOW the frame
of such a routine (an optimized one that spills or keeps a local in memory)
counts from the stack pointer itself, eight bytes higher
(`CollectLocalsForFrame`).

**A leaf routine** (one that calls nothing and, under `-$O-`, has no local)
does not even allocate. dcc64 still gives it a `.pdata` entry, whose
`UNWIND_INFO` has no code and no frame register: that is how it is recognised
(`RoutineIsLeaf`, part of `RoutineHasNoFramePointer`), from the unwind data and
not from the absence of a `push rbp`. Because that unwind data is valid,
`ReadPrologInfo` accepts it with frame size 0, and before 0.10.0 its parameters
were read at the caller's `rbp + offset`: `Self` read 761200320 and a
parameter a code address. rsp never moves in a leaf, so the base is the stack
pointer of frame 0 minus eight, the same rule as above with N = 0; the records
give the offsets of a `push rbp` that was not made (`TD32_FORMAT_NOTES.md`,
"Parameters of an x64 leaf routine"). The caller's frame is untouched by a
leaf (StackWalk64 takes the return address at `[rsp]`, `rbp` is the caller's
own), so its locals were right before and stay right.

A leaf's register parameters are in memory only once it has stored them, and
the stores are the first instructions of the routine (`mov [rsp+8], rcx`, ...).
`CollectLocalsForFrame` decodes them (`DecodeLeafHomeStores`: the register the
convention assigns to the slot, every width, `movsd`/`movss` for xmm) and, per
record, by the slot it names (offset - 8 from rsp):

| slot | value |
|---|---|
| 40 and up (a stack parameter) | memory, from the call on |
| 8..32, stored, pc past the store | memory |
| 8..32, stored, pc at or before the store | the register it arrives in, for a type whose value IS the register (ordinal, character, class, pointer, string, interface, dynamic array, a `var` parameter's pointer); otherwise unavailable, `<T: in rcx: not stored yet>` |
| 8..32, never stored (an `asm` body, a shape not measured) | unavailable, `<T: kept in a register: the routine does not store it>` |
| below 8 (a local of a routine with no frame) | unavailable, `<T: not in memory: the routine has no frame>` |

An unavailable local carries its reason in `TLocalValue.Unavailable`, has no
address and renders `<Type: reason>` in the Variables panel, the frame's
arguments and an evaluation (where it is the error text); it never takes part
in the shared-address check (`DropAddressCollisions` exempts every local
without an address). With `-$O+` a leaf's register parameters have no record at
all and the frame's arguments name them `<T: no debug record>`; a stack
parameter has one and is read through rsp like any other. x86 needs none of
this: dcc32 gives a routine that keeps its parameters in memory a frame.

Not covered: a stop on the first instructions of a routine that HAS a frame,
before its `mov rbp, rsp` (`push ebp` on x86) -- reached only by an address
breakpoint or an instruction step; the step-into pivot runs past it
(`KNOWN_UNKNOWNS.md`).

**Parameters passed by reference under the type of the value.** A `const`
record of 8 bytes is passed as a pointer, while its debug record types the slot
as the record (`TD32_FORMAT_NOTES.md`, section of that name, has the whole table).
Before 0.10.0 the pointer's own bytes were decoded as the record: `Pair.X` read
-238027524.

- **Who decides.** The TD32 reader, once per routine when its locals are read
  (`TTD32FileReader.StateSlotContents`), from the rules in
  `ParameterPassing.pas`: type shape and size, convention, offset, and on x86
  the code, the stack layout and the mangled name, in that order. No rule looks
  at the value. The verdict is `TLocalSymbol.SlotContent`:

| `SlotContent` | what the engine does |
|---|---|
| `spValue` | reads the slot as before |
| `spPointer` | reads a pointer from the slot and the value at its target |
| `spUndecided` | unavailable: `the debug information does not say whether it was passed by value or by reference` |
| `spUnstated` | a type the rule does not concern, or another reader: as before |

- **One place follows the pointer.** `TWinDebugger.FollowToTheValue`, inside
  `CollectLocalsForFrame`. The local's `Address` is then the record's and
  `SlotAddress` the slot's, so locals, expansion, frame arguments, evaluation
  and assignment all work on the record without knowing about the pointer, and
  a write cannot land on it. Two parameters given the same record share an
  address without colliding: `DropAddressCollisions` compares slots.
- **Before the pointer is stored** (`TLocalSymbol.SlotStoredRva`) the slot holds
  old bytes: `<TR8: in a register: not stored yet>`; an x64 leaf reads the
  pointer from the register instead. A pointer to nothing reads `<TR16: passed
  by reference: nothing can be read at $0>`.
- **`var`, `out` and `[ref] const`, of every type**, go through the same step:
  next section.
- **An anonymous method's parameters** have no record; `ReadParamAtHomeSlot`
  applies the x64 rule to the home slot. One passed by value is copied where
  nothing records it: `<TR16: the routine keeps it where no debug record says>`.
- **In the call stack** a record argument reads `Pair: $12F8A0 (TLeafPair)`, the
  text of the Variables panel. A recorded parameter that cannot be told from the
  body's locals (a trailing by-value copy on x64) reads `<T: not told apart from
  the locals>`.
- **Without TD32** (a `.rsm` alone) such a parameter has no type and is shown as
  the raw slot, as before.

Tests: `ParameterValueTests.pas` (`ParameterSample`, both bitnesses).

**A `var` parameter is the caller's variable.** `TLocalValue` has one address, one
type and one value, and for a parameter passed by reference they are the
variable's; `SlotAddress <> 0` is the only trace of the pointer. Up to 0.10.0 the
slot, the pointer in it and the value behind it travelled in separate fields
(`RawValue`, `DerefValue`, `DerefPtr`), and each consumer chose one: an evaluation
gave the VALUE as the address (`Counter` = 41 at `0x29`), the data breakpoint
watched the address equal to the value, and the width was the pointer's.

- **What says that a parameter is one** (`TLocalSymbol.DeclaredPassing`). TD32
  gives `var X: Integer` and `X: PInteger` the same type, `^Integer`; the
  routine's mangled name tells them apart (`MangledParametersX86`,
  `MangledParametersX64` in `ParameterPassing.pas`). The `.rsm` has a tag for `var`.
- **Where nothing says it** (a nested routine has no mangled name, and dcc32 cuts a
  long one), a pointer to a simple type is taken for a `var` parameter and any
  other pointer for a pointer (`KNOWN_UNKNOWNS.md`).
- **A reference to nothing** (nil, or memory that cannot be read) makes the
  parameter unavailable: `passed by reference: nothing can be read at $0`. It has
  no value, no address, cannot be watched, and an assignment is refused with that
  reason.
- **The address is right even when it is a surprise**: for a `[ref] const` of an
  enumeration dcc32 stores a copy and passes the address of the copy.

**A finally funclet.** dcc64 emits a `finally` block a second time as a
function of its own that the exception dispatch calls -- and `Exit` through
the block, with `mov rdx, [rbp+28h]; call` -- with the routine's frame in
`rdx`. The funclet then sets up a frame of its OWN (`push rbp; [pushes;]
[sub rsp, N;] mov rbp, rsp`) and reaches the routine's locals through:

| what the block does | where the routine's frame is |
|---|---|
| no call | `rdx`, throughout (`mov eax, [rdx+3Ch]`) |
| a call | `rbx`, saved right after the prologue (`mov rbx, rdx`) |
| a `try` of its own | a slot of its own frame (`mov [rbp+8], rdx`) |

So a stop in a funclet read the routine's locals from the funclet's frame:
plausible names, values from somewhere else. `FuncletHolding` recognises the
case (the pc is in a `.pdata` function that starts inside the routine and that
the routine's scope table names as the target of a `finally`), and
`DecodeFuncletFrameKeeping` reads from the funclet's first bytes which of the
three it is. Then:

- in the prologue (frame 0 only): `rdx`, which nothing has touched yet;
- kept in a register or a slot: that register as unwound for the frame
  (`TRawStackFrame.NonVolatile`), or the slot read through the funclet's own
  `rbp` -- also for a funclet that is the CALLER of the routine stopped in;
- kept in `rdx` by the block itself: `rdx`, accepted when it is the frame of
  an activation of the routine further out on the same stack; failing that,
  the nearest such activation.

A `finally` nested in a `finally` block runs in the same funclet as its inline
copy: the compiler puts a thunk in front (`sub rsp; mov rdx, [rdx+8]; call`)
that turns the outer funclet's frame into the routine's. The thunk has no line
record and its shape is not recognised; a stop there keeps the old base.

Tests: `RoutineWithoutAFramePointer_ShowsItsOwnParameterInEveryActivation`,
`StopsInFuncletsAndFramelessRoutines_ShowTheRoutinesOwnLocals`,
`LeafRoutines_ShowTheirOwnSelfAndParameters_AndTheCallersLocals`
(`BreakpointSample -recurse`, `-locals`, `-leaf`),
`LeafHomeStores_DecodedFromTheMeasuredBytes`,
`UnavailableLocal_RendersItsReason_AndIsNoCollision`.

### Cross-unit local disambiguation

`TDebugInfoSet.GetLocalsForFunctionByRva` prefers each provider's RVA-keyed
lookup (TD32). On a miss it falls back to the name-keyed lookup, which is
ambiguous when a proc name is declared in more than one unit of a binary:
RSM's `FProcOffsets` is last-wins, so it can surface the wrong unit's locals.

The miss-path resolves the frame's source unit (`RvaToSourceLine` →
basename) and, for any provider implementing `IUnitScopedLocalProvider`,
tries `GetLocalsForFunctionInUnit(name, unit)` first. `TRsmFile` implements
it by scanning only that unit's RSM section (located via the unit anchors —
no RVA index required) for a matching proc header. This is gated by
`NameCollidesAcrossUnits`, an O(1) check after a one-time lazy scan
(`EnsureCollisionSet`, reads the mapped file so it works on the sidecar
fast path), so names that do not collide pay nothing and the prior perf
regression cannot recur. The unit-scoped result is used only when it
returns locals; otherwise the existing by-name path runs unchanged, so the
fallback is never worse. Covered by
`UnitScopedLocals_PicksRightUnitForCollidingProc`.

### Cross-unit / cross-binary global disambiguation

`TDebugInfoSet.FindGlobalForRva(Rva, Name)` resolves a global the way Delphi
scope rules would at the current stop, in three tiers:

1. **Cross-unit, same binary (Layer 1).** `UnitNameForRva(Rva)` gives the
   frame's source unit. For the provider whose RVA range contains `Rva` (the
   frame's owning binary), `TryUnitScopedGlobal` asks any
   `IUnitScopedGlobalProvider` (TD32) for the copy declared in that unit,
   gated by the O(1) `GlobalNameCollidesAcrossUnits` check so non-colliding
   names cost nothing. TD32 attributes each per-module GDATA32/LDATA32 global
   to its unit via `FModIndexUnit` (built in `ParseSourceModule`). Covered by
   `TD32ReaderTests.Globals_UnitScoped_DisambiguatesCollidingGlobal` +
   `Test_CrossUnitGlobal_Unit1/2_PicksOwnType`.
2. **Cross-binary collision (Layer 2).** Globals are registered per binary via
   `AddProviderForModule` into `FRangedGlobals` (provider + `[Lo, Hi)` RVA
   range). `FindGlobalForRva` queries the provider whose range contains `Rva`
   — the frame's OWNING binary — and returns its `FindGlobal` hit BEFORE the
   flat fallback. So when the same global name is declared in several loaded
   binaries (exe + BPLs), the in-scope binary's copy wins regardless of load
   order. Covered by `Test_Bpl_CrossBinaryGlobalCollision_PicksOwnBinary`
   (GCrossBinAmbiguous = Integer in TestPackage, Double in TestPackage2; at a
   TestPackage2 frame it resolves to Double, never TestPackage's Integer).
   The unique-name cross-BPL case (watch a BPL global from another frame) is
   covered by `Test_Bpl_UniqueGlobal_ResolvesFromExeFrame`.
3. **Uses-graph (`TryRequiresClosureGlobal`).** When the global is not in the
   frame's own binary, the binaries it `requires` (transitively) are queried
   before the flat fallback, so a required package's global beats an unrelated
   module's same-named one — in particular the always-loaded main exe, which
   would otherwise shadow every package global by load order. The requires
   graph comes from each BPL's `PACKAGEINFO` (`TDllModule.RequiredPackages`),
   threaded into the ranged-global providers via `AddProviderForModule`
   (`ModuleName` + `Requires`). Because symbol providers load lazily (a package
   the debuggee never stopped in has none registered), `DapServer` warms the
   frame-binary's requires-closure on identifier watches in a package frame
   (`WarmupRequiresClosureForPC`) so the required package's global is available.
   Covered by `Test_Bpl_UsesGraphGlobal_PrefersRequiredPackage` (GUsesGraph =
   333 in the required TestPackage, 444 in the unrelated host; at a TestPackage2
   frame it resolves to 333).
4. **Flat fallback.** `FindGlobal` across all providers, first hit. Reached
   only when the frame's binary and its requires-closure do not declare the name.

Remaining finer point (not a correctness gap today): when two different
required packages both declare the name, tier 3 returns the first in requires
order, not the frame source-unit's exact uses last-wins. Tracked in
`KNOWN_UNKNOWNS.md`.

### Per-unit `uses` scoping of watch identifiers

When the user types an UNQUALIFIED name in a watch/hover, it must resolve the
way the Delphi compiler would at the current source unit: the frame's own unit
shadows everything it `uses`; among the units it uses, last-wins on a collision.
The same SAME-NAME-in-many-units problem the globals tiers solve for data also
applies to functions, classes/types, class methods, and constants. The uses
graph is the RSM `63 35` clusters (`IUnitUsesProvider.GetUnitUses`; the compiler
already resolved each cluster to the owning unit + its dependency set).

Resolution is keyed on the frame's source unit (`UnitNameForRva`) plus that
graph, with a flat first-hit fallback so non-colliding names are unaffected:

- **Free functions / qualified `Class.Method`** — `TWinDebugger.TryResolveSymbolVA`
  routes through `TDebugInfoSet.NameToRvaScoped`. Per-unit proc/method
  attribution is `IUnitScopedFuncProvider.FindFuncRvaInUnit` (TD32 `FUnitProcs`,
  keyed `unit|name` incl. `unit|class.method`, built from the proc record's
  owning `ModIndex`).
- **Class reference / class methods** — `TFoo.ClassMethod` in a watch resolves
  the class to the in-scope unit's VMT. The Delphi MAP emits a class VMT as the
  public `Unit..Class` (double dot), so `TryResolveClassVmtScoped` picks the
  frame-visible unit's `Unit..ClassName` for the `Self`/`TClass` argument, while
  the method symbol is scoped as above. ExprEval treats a bare class name
  followed by `.` as a type reference (`TExprValue.IsTypeRef`) and invokes the
  class function via `ApplyMethodCall(..., ClassRefSelf, ForceClassMethod)`.
- **Constants** — untyped ordinal consts (`const X = 1`) are compile-time
  inlined: no storage, no public symbol. The value comes from the RSM `$25`
  records (`IUnitScopedConstProvider`, `EnsureUnitConstsParsed`), attributed to
  the unit whose `63 35` cluster opened the surrounding block.
  `TryResolveConstScoped` applies the same own-unit-shadows / uses-last-wins /
  flat-fallback policy; ExprEval resolves it as the last `ResolveIdent` tier.

Covered by `Test_UsesScope_Type/ClassMethod/Const_PicksUsedUnit` (host unit uses
A,B — not C — so type/function/class-method/const each resolve to unit B's copy:
`SizeOf(TDupRec)`=8, `DupFunc`=2, `TDup.Tag`=2, `DupConst`=2).

## Variables / scopes (DAP side)

Two scopes returned by `scopes`:

- `Locals` — `LOCALS_VAR_REF = 1000`. Backed by `GetLocalValues`.
- `Registers` — `REGISTERS_VAR_REF = 1001`. Backed by `GetRegisters`.

`variables` for a scope formats each value via `FormatLocalValue` /
`FormatLocalType`, type-aware: integers, floats, `TDateTime`, chars,
ANSI/Unicode/RawByte/UTF8 strings, `Variant` (16-byte `TVarData`),
C-string pointers (`PChar`/`PAnsiChar`), Delphi aliases (`Real`,
`Extended` → Double, etc.).

The variant decode is wrapped in `{$Q-}{$R-}` because raw-bit casts like
`Int32(Raw and $FFFFFFFF)` would trip overflow checks under `{$Q+}`.

### Class / record member grouping

Expanding a class or record whose type exposes **properties** splits the
children into synthetic group rows (`presentationHint.kind = "virtual"`):

- `properties` (first) — `ekRsmProps`. Regular (non event-handler) properties.
  The consumer of a class usually cares about the exposed interface, so
  properties lead.
- `event handlers` — `ekRsmEvents`. Properties whose type is a method pointer
  (`procedure(...) of object`, e.g. `TNotifyEvent` / `OnClick`). `IsEventHandlerProp`
  detects them via `TypeKind = tkMethod` or the `procedure of object` label.
  Only emitted when at least one such property exists.
- `fields` — `ekRsmMembers` with `NoGroup = True`. Lists the backing fields
  flat; keeps `setVariable` working (it resolves a field by name through this
  ref).

Types **without** properties keep the flat field list (no pointless single
`fields` wrapper). The split happens at expand time in `AppendRttiVariables`
(`ekRsmMembers`, `NoGroup = False`) once the member table is known.

Property value resolution (`AppendRsmProperties`):

- **indexed (array) property** (`property P[Index]: T`): a leaf, never
  auto-evaluated. Its getter needs an index argument and there is no general way
  to enumerate the valid indices — the index type is arbitrary (Integer, string,
  anything), there is no standard count property, and no guaranteed 0/1 base.
  Shown as value `(indexed property)`, type `T [indexed]`, `variablesReference`
  0. The user can still read a specific element with an explicit watch
  (`Obj.P[i]`, handled by the evaluator's indexed-accessor path). Detected in
  TD32: the property descriptor record carries a non-zero index-args type at
  offset +6 (a plain scalar property — field- or getter-backed — leaves it zero);
  surfaced as `TClassMember.IsIndexed`.
- **field-backed** (`read FX`, resolved via `PropertyBackingFieldOffset` — getter
  hash → sibling field, or the TD32 `FieldOffset`): read inline like a field,
  labelled with the property name/type.
- **getter-backed** (`read GetX`): deferred. The row is an `ekPropertyGetter`
  node with a placeholder value; the getter runs in the target **only when the
  user expands the row** (`AppendPropertyGetterChildren` re-evaluates the
  property expression via `TExprEvaluator`, top frame). A scalar result becomes
  a single `(value)` leaf; a class/record result expands into its own grouped
  members. Writing properties is not supported (use the `fields` group).
  The getter call needs the method's address: `ResolveRsmMethodProp` asks
  `TryResolveSymbolVA(ClassName + '.' + Method)`. The MAP qualifies methods
  with the unit but **without** the dotted namespace
  (`Forms.TApplication.GetMainFormHandle`), so `NameToRva` matches the
  `Class.Method` pair via a last-two-segments index (ignoring the unit prefix,
  and precisely — the bare last segment collides across classes, e.g.
  `TcxControlHintHelper.GetHintControl`).

## Evaluate / watch

`evaluate` accepts a Pascal expression, with Pascal's own operator precedence
(`ExprEval.pas`; the per-level grammar is on the `ParseXxx` declarations there):

| Level | Operators |
|---|---|
| comparison (loosest) | `=` `<>` `<` `<=` `>` `>=` `in` `is` `as` |
| additive | `+` `-` `or` `xor` |
| multiplicative | `*` `/` `div` `mod` `and` `shl` `shr` |
| unary | `@` `-` `not` `[expr]` (dereference) |
| suffix (tightest) | `.field` `[index]` `(args)` |

`and` sitting with the multiplicative operators — and therefore binding tighter
than any comparison — is what makes `Flags and MASK = 0` mean what it means in
the user's own source, and is why `(a > 1) and (b < 2)` needs its parentheses
here exactly as it does in Delphi.

Operands: registers, locals (own or an enclosing routine's), globals by
`NameToRva`, integer / float / string / character literals (`$…`, `0x…`,
`1.0e6`, `'text'`, `#13#10`), set literals, enum elements, casts to a known
type name, and the intrinsics `Length` `SizeOf` `Ord` `High` `Low` `Assigned`
`Pred` `Succ` `Abs` `Chr` `Trunc` `Round` `Int` `Frac` `Copy` `Pos`
`UpperCase` `LowerCase`. An intrinsic that is NOT implemented is refused by
name with the reason, never as an unresolved symbol.

**Operand types.** `+ - * / div mod shl shr and or xor`, the unary `-` and `not`
are applied only to the operands Delphi accepts them on
(`TExprEvaluator.OperatorApplies`, on the classes of `OperandClassOf`); anything
else is refused with the operation and both types: `<operator "+" cannot be
applied to "string" and "Integer">`. `GText + 1` used to add 1 to the address of the
text. Strings and characters concatenate, whatever their families. A pointer
takes `+` and `-` with an integer and `-` with a pointer; the result is shown as
the number it always was, and is still a pointer for the next operator
(`TExprValue.IsPointerSum`), so `(P + 2) - P` works. An operand whose type is not
known is not refused on that account.

Relational operators between string operands compare CHARACTERS (ordinal,
`CompareStr`), across the UnicodeString / WideString / AnsiString / ShortString
families and against a `Char`. Comparing a string with a non-text operand is
refused rather than silently compared as a number.

Two budgets bound ONE expression, reset per `Evaluate` call:
`MAX_EXPR_NESTING` = 64 parser levels (`((((((…` is user input like any other,
and both `ParseExpr` and `ParseUnary` guard it — `-` and `not` recurse straight
back into `ParseUnary` without passing through `ParseExpr`), and
`MAX_EXPR_CALLS` = 32 calls into the debuggee, counted at `ApplyMethodCall`,
which is the single choke point every method, class method, free routine and
property getter goes through.

A failure from an inner sub-expression wins over the punctuation complaint
around it: `(` … `)` and `[` … `]` report "missing `)`" / "missing `]`" only when
what they enclose parsed cleanly. Otherwise a depth bound or an unresolved name
surfaced as a bracket error the user could not act on.

`evaluateForHovers` is advertised so VS Code uses the same path for
hover data tips.

### Bare-identifier resolution order (`ExprEval.ResolveIdent`)

A bare name is resolved in this order, matching Delphi scope rules:

1. CPU register (`rax`, `rbp`, …).
2. Local (own frame, then parent frames by short name).
3. `Self.<name>` when stopped inside a method.
4. **Parameterless free-function call** — a bare function name in Delphi *is*
   a call (`Now` ≡ `Now()`), so `ApplyMethodCall` is tried before the data
   global lookup.
5. Data global / public symbol (`EvaluateGlobalName` → `NameToRva`).
6. Named constant (`$25` RSM records), then enum literal, then type name.

#### The suffix chain belongs to the operand of `@`

`@` is parsed as `'@' ApplySuffixes(ParsePrimary)`, not `'@' ParsePrimary`:
`@Rec.Field`, `@Arr[I]` and `@(expr)` name the address of what the WHOLE chain
denotes. Parsing only the primary left the parser sitting on the rest of the
expression and reporting it as an unexpected token, which made every "address of
an element" spelling unusable — including the ones watchpoints on a computed
address depend on (`DATA_BREAKPOINTS_PLAN.md`, case 4).

#### Static arrays are indexable, and have bounds

Two gaps found the same way, both about `array[a..b] of T`:

- `Rec.Buf[1]` fell through to accessor-call dispatch and answered
  `<Buf not found>` — for a member that had resolved, one step earlier, AS an
  array. The `.Ident[...]` disambiguation lists the indexable type shapes
  (string, `TArray<>`, `array of`, `^Elem`) and static arrays were missing from
  it, so the `[...]` was read as an indexed property's arguments.
- `High` / `Low` / `Length` did not know them either, although
  `ParseStaticArrayDims` already existed for indexing and the bounds are IN the
  type — no target read is needed at all. `High(Arr)` is how a user names the
  last element without hard-coding an index the next edit invalidates.

#### A member lookup stays scoped to its receiver

`ApplyDot`'s step 4 resolves a nested-proc parent local (`ComputeNested.X`) by
looking the LEAF name up on its own, because there is no receiver in that form —
`ComputeNested` is a routine name.

That step must not run when there IS a receiver, or `Obj.Member` and a bare
`Member` become the same query. Measured on a live VCL form,
`Self.HandleAllocated` and `HandleAllocated` both answered 1362375204 with no
type: the VCL method name also exists as a symbol, so the leaf lookup found it
and read it as data. `Self.Perform` did the same, and it is the same mechanism
that made `Application.Title` answer with code bytes. The user is shown a number
about an object that has no such member.

It is now gated on the base being a class instance. `ComputeNested.X` keeps
working because a routine name is not one. A RECORD base is not covered yet — it
is not a class instance either, so it still reaches the leaf lookup. Asserted by
`MemberLookup_DoesNotFallBackToAGlobalOnBothBitnesses`, which also checks a real
member still resolves, so the guard cannot degenerate into a blanket refusal.

#### A callable reports its ADDRESS, not the code at it

Step 5 may legitimately land on a CODE address: a routine referenced by name is
in an executable page and is the symbol the user asked for. The resolver already
distinguishes that from a mis-match — it accepts a code-resident hit only when
the address is a FUNCTION ENTRY, which a data global's address never is.

What it then reports has to differ, because a callable is not a variable: there
is nothing at its address to read as a value, only its machine code. Reading it
anyway produced, measured on a real 32-bit VCL application, `VCL` = 1796744703
(`FF 25 18 6B`, the start of an import thunk) and, in the test target on both
bitnesses, `0xEC834855` (`push rbp; sub rsp`) and `0x55EC8B55`
(`push ebp; mov ebp,esp`). Prologues presented as values, with nothing marking
them.

The address is reported instead, typed `Pointer`. Nothing is inferred: the
branch is only reached once the resolver has established the symbol is a
function entry and that no data candidate exists. Asserted by
`ProcedureName_ReportsItsAddressNotItsCodeOnBothBitnesses`.

#### A typeless global: refused, with only its own bytes

Step 5 can also resolve an address with no TYPE, which is what a release build
gives: a detailed MAP and no embedded debug info. Such a global is refused ("No
type, no value" below), and the message gives the bytes at the address. With no
type there is no width, and the first version read a full pointer's worth,
folding the following globals into it: on the `MapOnlyGlobals` fixture a `Byte`
holding 5 read back as -1091589627 on both bitnesses.

The read is bounded by the distance to the next symbol (`ISymbolExtentProvider`,
answered by the MAP). That is a fact rather than an estimate — two symbols
cannot overlap — and it only ever narrows, so a known type still decides the
width. The query blocks on the publics parse on purpose: an answer that depended
on whether a background thread had finished would make the VALUE depend on
timing.

**The same rule on a MEMBER (`ExprEval.ApplyDot`).** `Obj.M` with no
parentheses is a call too, and for a long time it was not treated as one: a
member that matched no property (path 1), no field (path 2) and no RSM class
member (path 3) fell through to the qualified-name lookup, which found the
METHOD'S OWN CODE ADDRESS and read it as data. `W.GetSelf` returned
`0x83EC8B55` on Win32 and `0xEC834855` on Win64 — the `push ebp; mov ebp,esp`
and `push rbp; sub rsp` of `GetSelf` itself — and every chain built on it
(`W.GetSelf.Name`) inherited the garbage. Path **3c** now calls a member whose
declared parameter list is EMPTY, using `TryGetMethodParams` as the guard, so a
method that takes arguments is still never auto-called. Properties and fields
resolve first, so a member sharing a method's name is unaffected. Pinned by
`Test_Eval_ParameterlessMethod_NoParens_IsCalled`.

**Data-global-not-callable guard.** Step 4 resolves the name via
`TryResolveSymbolVA` → `NameToRva`, which indexes data globals as well as
procedures (a global's storage address is looked up the same way a proc's
entry is). Without a guard, a watch on a unit `var` (e.g. SampleApp's `Globals`,
which lives cross-binary in `libSharedFormsD29.bpl` at RVA `$6F198`) resolves to
the variable's **data address** and `RunMethodCall` then executes the
variable's bytes as x64 code — returning garbage in RAX (a different value, and
a different runtime-VMT-guessed type, on every step) or faulting
(`RunMethodCall: ABORT 0xC0000005`). `ApplyMethodCall` now refuses the
free-proc call when `IDebugTarget.AddressIsExecutable(FuncVA)` is false (the
target is not on a committed `PAGE_EXECUTE*` page), so resolution falls through
to step 5 and the global is *read* instead of *called*. Methods (step 3 paths)
are unaffected. `AddressIsExecutable` is a single `VirtualQueryEx`, paid only
on the free-proc path of an otherwise-unresolved bare name.

> Why the global was unresolved on SampleApp in the first place: the main
> `SampleApp.exe` is a with-runtime-packages build; its embedded TD32 covers only
> ~33 statically-linked units. `GlobalsU` is not one — it is contained in
> `libSharedFormsD29.bpl`, so `Globals` is absent from the exe's symbols and is
> resolved cross-binary from the package's TD32 (diagnose unit coverage with
> `TTD32FileReader.DiagFindSymbolRecords`).

### Negative-result index for unresolved identifier watches

VS Code re-evaluates every WATCH entry (and every hovered identifier) on
*every* stop. On a large multi-module target an UNRESOLVED bare identifier
used to cost seconds each, repeated per watch per step — the dominant
step-over latency (measured ~6.2 s/miss on SampleApp, ~13 s wall per F10 with
two failing watches). Two layered causes, both fixed:

- `TWinDebugger.EvaluateGlobalName` ran a blind 5 s `Sleep`-retry loop on
  each miss (added to let MAP publics finish background indexing after a
  module warm-up). It now consults `FGlobalMissCache` (lcase name →
  `TDebugInfoSet.Revision` at which the name was confirmed absent) and
  returns immediately on a repeat miss. The miss is recorded only AFTER the
  full retry window elapses, so a symbol that resolves once indexing
  finishes is never cached as missing prematurely.
  The *first* miss of a name no longer blind-sleeps the whole 5 s either: the
  retry exits the instant no provider is still building its index
  (`TDebugInfoSet.AnyBackgroundIndexingPending`, aggregating the optional
  `IBackgroundIndexProvider` — only `TMapFile` implements it, returning
  `not FPubsReady`). So a genuinely-absent name at a *warm* stop (every
  publics table already parsed — the common case) returns in one `NameToRva`
  pass instead of ~5 s; the 5 s cap only bounds the wait while a MAP publics
  parse is actually in flight. NB: `IBackgroundIndexProvider` must keep a
  GUID distinct from every other provider interface — a duplicate makes
  `Supports` hand back the wrong vtable and the aggregator calls a
  mismatched method (a `...0009` clash with `IUnitScopedConstProvider` made
  `AnyBackgroundIndexingPending` invoke `FindConstInUnit` with garbage
  out-params → AV).
- `TDapServer.HandleEvaluate` keeps an `FEvalMissCache` (key
  `lcase(name)|funcEntryVA|revision` → the `<name: not found>` string). A
  bare single identifier that fully misses ExprEval's whole resolution
  chain (global + enum-literal + constant tiers) is served from this O(1)
  index on the next identical watch instead of re-scanning the symbol
  tables. Only bare identifiers are cached (compound expressions can have
  side effects or frame-sensitive values); only confirmed misses
  (`not Val.IsValid`) are stored, so a resolvable name is never suppressed.
- `WarmupSymbolProvidersForEvaluate` (the lazy module symbol warm-up on a
  failed evaluate) is gated on the provider revision: it iterates the DLL
  module list at most once per revision instead of on every miss.

All three keys are the provider revision, so a module load (which bumps
`Revision` via `AddProviderForModule`) transparently invalidates the caches
and a newly-loadable symbol is retried. Net: repeated unresolved watches
drop from ~6.2 s to ~0.03 s; per-step wall on the SampleApp repro from ~13 s
to ~0.7 s (the residual is the genuine work of the *resolving* watch plus
the locals readout, not lookup).

### Names qualified with a unit (`TExprEvaluator.TryUnitQualified`)

`logon.VersieSamengesteld`, `Vcl.Forms.Application`. The longest dotted prefix
that names a unit is the unit, whatever follows the variable is left to the
suffixes. The scoping is Delphi's: a local, or a member of `Self`, with the name
of the unit hides it.

TD32 lists unit variables without their unit, so the attribution comes from
(`IUnitGlobalProvider`, `TUnitGlobal`): the MAP publics, which carry the full
unit name, dots included; and the TD32 link names, for a package without a MAP
(`_ZN3Vcl5Forms11ApplicationE`, `@Vcl@Forms@Application`). Two units that
declare the same name are therefore told apart. A unit that is known and has no
such variable is refused (`... has no variable X of unit Y`), never answered with
another unit's.

### A reference, a pointer, or the value itself

Where the members of a value are is decided in one place in `ExprEval.pas`, and
every consumer (`.Member`, `.Method(...)`, `.P[I]`, `^`, a bare name in a method)
asks it:

| routine | question |
|---|---|
| `IsStoredInPlace` | are the bytes at `Address` the value: a record or an old-style `object`? |
| `IsObjectReference` | is it a class reference, held in `RawValue`? |
| `TryFollowPointer` | what a `^TRec`, `^TOldObj` or `^TFoo` points at, followed once |
| `ReceiverOf` | the value whose members `V.` names: `P.Field` is `P^.Field` |

`Foo^` on a class variable, which Delphi does not compile, is the object itself
(`ObjectItself`): the same reference, without the address of the variable, so that
nothing is written over the variable and `@Foo^` is the object's address. A second
caret is refused, and so are a caret on a record and on nil. A pointer type a
`.rsm` has by name only (`PFoo`) is followed when the value came with its RTTI (a
field), and refused otherwise. A class reference that leads to no object, one not
created yet or freed, is refused: its bytes used to be shown as fields.

**Old-style `object` types** are records to the evaluator: the readers give them
that kind (`TD32_FORMAT_NOTES.md`, "Classes, interfaces and old-style `object`
types share a leaf"). Up to 0.10.1 TD32 called them classes, and 0.10.1, which
trusted that, took the first field of the object for its address.

**Methods of a value stored in place**, records included (`TryBindInPlaceMethod`):
`Self` is the address of the value. A virtual method is taken from the object's own
VMT, at the offset and slot TD32 states, and only when the routine found there has
the name of the method. Refused with the reason: a VMT pointer that is nil or leads
elsewhere (the constructor has not run), a VMT whose place the `.rsm` does not
state, an overloaded method, a constructor, a wrong number of arguments.

A bare `Echo(3)` or `Cells[2]` in a method is `Self`'s. Elsewhere the short name of
a method still finds its symbol, and the call is refused: it ran with its first
argument as `Self`.

**A record parameter without TD32.** A `.rsm` types the slot of `const R: TRec` as
`TRec` and does not say that it holds an address.
`CollectLocalsForFrame.StateRecordPassing` applies the compiler's rule
(`ParameterPassing.pas`); where that needs the calling convention, the value is
refused.

### Members are looked up by class level (`InstanceMembers.pas`)

`TInstanceMembers` holds the declared members of an object level by level, from
its run-time class to `TObject`. A lookup starts at the class the expression is
in (the declared type, or the class of the method the code is stopped in) and
goes to the ancestors, so the most derived declaration visible from there wins:
in `TFrmBase = class(TForm)` with its own `FTag`, `FTag` is that one, and
`TComponent(Self).FTag`, or `FTag` in a method of `TComponent`, is the
ancestor's. Methods and properties follow the same order; a virtual method is
then dispatched on the object. Expansion lists every declaration, each with its
own value, and an assignment writes the field the lookup found.

The levels are filled from TD32, the `.rsm`, and RTTI, which also corrects the
first two: the `.rsm` ties a member to its class with a 16-bit hash, which
collides, and a field whose offset RTTI gives to another name is dropped.

**The default property and the index.** `X[I]` on an object reads the default
array property of the nearest class that has one. `Obj.P[I]` is an indexed
property's argument when `P` is one, and otherwise an index on the VALUE of
`P`. The members of a generic instantiation are found by the addresses of its
methods in the VMT (`IGenericClassProvider`), since RTTI, TD32 and the MAP each
spell its name differently.

**An x86 getter's result is 32 bits.** `edx` is part of it only for a 64-bit
type; read as `EDX:EAX`, an object reference carried garbage in its upper half.

### No type, no value

A value whose type cannot be established is refused, in watches, locals, frame
arguments and expansion alike: `its type is not in the loaded debug information`,
or `its type is not known yet, the symbols are still loading` while a reader is
still at work (`TDebugInfoSet.WhyTypeIsUnknown`). It used to be read as an
object pointer, and the class found at that address was named. Only a variable
declared as a class or as an untyped pointer is looked at that way now. A cast
(`TFoo(X)`) and `@X` still work on such a name, since they supply what is missing.

The declared type comes from TD32 or from the `.rsm`, and it serves a variable that
is nil as well. A `.rsm` names the types a unit declares in the id sequence of its
imports (`RSM_RECORD_TYPES.md`). It does not say what a pointer points to, what an
array holds or what an unnamed type is: a variable of those is refused.

**The object at that address is not the answer.** When a variable has no type and
what it holds is the address of a live instance, the class found there is named in
the reason, with the cast that reads it: `TThing(GThing) reads it as one`
(`TExprEvaluator`, `ObjectFoundThere`). It is not used as the type. An integer, a
`Pointer` or a slot nobody wrote can hold the address of an object and pass every
check an object variable passes, so the value would be right most of the time and
invented the rest, with nothing to tell the two apart. Whoever reads the reason
knows the program; the debugger does not.

**A reference that leads to no object**, freed or never assigned, is shown as what it
holds, `$1234 (TWidget)`, and has no fields. An evaluation used to show the address of
the variable in that form, and offered the bytes there as the object's fields.

A class symbol is not a routine. The MAP names the VMT and the start of the class
data, both in the code section, so `TFoo(X)` with a class the debug information
does not describe used to CALL those bytes. A cast to the object's own class or an
ancestor is now decided by RTTI, any other use is refused
(`<X is a class, not a procedure>`).

`TDebugInfoSet.TypesWithheldForTests` makes type resolution fail on purpose, for
the tests.

### What a call returns, and when it is refused

The result of an explicit call decides how the call is MADE: a string, a record
or an interface is written where a hidden argument points, and that argument
moves the others. So the result is looked up before the call and never guessed
(`ApplyMethodCall`): the declared type of the property, else the routine's
signature in TD32 (`TryGetRoutineResult`), else its `Result` symbol, whose record
says register or hidden pointer.

| what is known | what happens |
|---|---|
| type and passing | called, shown typed |
| a procedure | called: `called, it is a procedure and returns nothing` |
| a constructor | refused: it takes a flag no debug record shows |
| the type, not how it comes back | refused |
| nothing, the call has no arguments | called with a scratch buffer as hidden argument, which a routine without one ignores; the raw register is shown and labelled: `called, the type of its result is not in the loaded debug information; raw register value: RAX = $...` (`EAX` on x86) |
| nothing, the call has arguments | refused: `not called, the loaded debug information does not say what it returns, and a result such as a string or a record changes how the arguments are passed` |

Up to 0.10.0 an unknown result was an `Integer`, or a string when the first
argument was one. `Generic.GetPList()` showed the low half of a pointer as a
number, and `ReturnNamed(7)` ran with its argument in the place of the result
pointer: an access violation in the debuggee, or memory written. The price of the
last row is paid by programs with a `.rsm` alone: there a procedure cannot be told
from a function whose `Result` has no record, so a call with arguments to either
(`IntToStr(5)` included) is refused. With TD32 both are known.

**An abstract getter.** `TStrings.Get`, which `Strings` names, is abstract: its symbol
is a jump to `System.@AbstractError`, and the VMT slot of the declaring class holds
that routine directly, the same for every abstract method, so the slot does not say
which method it is. `IsAbstractMethod` recognises the jump and gives what the
object's own VMT has in those slots; the one with the getter's name is called
(`TryBindOverride`). When there is not exactly one, the call is refused, never made:
it would raise `EAbstractError` in the program.

**A number becomes what the parameter is.** An argument of a method is converted to
the declared type (`AsParameter`): a literal `2.0` for a `Currency` is 20000, one for
a `Single` has four bytes. It was passed as the `Double` or `Integer` the expression
had.

The labelled text is `TExprValue.NoValue`: it is shown, and any operator, cast or
member applied to it is refused.

A record, a set or a static array of 1, 2 or 4 bytes (and 8 on x64) comes back in
the register (`FitsAResultRegister`); its bytes are written to the scratch buffer
so that its fields read like those of any other.

### Classes compiled with an older TObject

`TObject` had no `Equals`, `GetHashCode` and `ToString` in Delphi 2007. The slots below
the VMT address are three pointers closer to it (`VmtShortHeaderShift`, 12 bytes, x86
only), and there is no table of extended fields after the published ones. Which
header a class has is read from the class: its VMT self pointer is in one place or
the other (`TDelphiRtti.HasShortHeader`), and with neither it is no VMT. The version of
the compiler is not looked at. Before, no object of such a program passed the check
of a live instance and class variables were refused. `string`, `TCaption` and the other
aliases of it are ANSI there, which their RTTI says (`tkLString`).

### Variant arrays

The header (`TVarArray`) contains a pointer, so its data pointer and bounds are at 16
and 24 on x64, 12 and 16 on x86 (`TTargetLayout.VarArrayDataOffset`,
`VarArrayBoundsOffset`).

## setVariable

Backed by `EncodeValueForType` for primitives, dates, floats, chars,
booleans, sized integers. Strings hand off to
`TWinDebugger.SetStringVariable`, which:

1. Allocates an immortal Delphi string buffer (RefCnt = -1) in the
   debuggee via `VirtualAllocEx` and `WriteProcessMemory`.
2. Resolves `@UStrAsg` (UnicodeString family) or `@LStrAsg` (AnsiString
   family) via the debug info.
3. Hijacks the stopped thread to invoke that helper through
   `RunRemoteCall`.

A parameter passed by reference needs nothing of its own: its `Address` is the
caller's variable. One that is unavailable is refused with its reason.

## Memory views

Three questions a memory view asks, and where each is answered.

**Which address holds the value.** `memoryReference` is emitted on a variable
row (`EmitVar`) and on an `evaluate` result, from `TSessionVariable.Address` —
except for a REFERENCE-typed value, where `DataAddress` wins. A `string`, a
dynamic array, a class instance and an interface all occupy one pointer, so dumping the slot shows the pointer and never the
characters or the elements. A parameter passed by reference follows the same rule
from the caller's variable. `TDebugSession.PayloadAddress` owns that rule; a
plain typed pointer is deliberately NOT in it, because there the pointer IS the
value and `P^` is how Pascal asks for the pointee. An rvalue (`A + 1`, a call's
result) has no address and gets no reference at all.

**How many bytes belong to it.** `TSessionVariable.ValueSize`, from
`TDebugSession.ValueByteSize`, and answered from EVIDENCE rather than from the
declared kind — TD32 leaves a plain `string` local's kind at 0, so a
kind-only rule silently reported "unknown" for the commonest case. In order: a
dynamic array's already-validated expansion (element size × count), the string
header (`Length × ElemSize`, same shape on both bitnesses), the object's
`InstanceSize` from its VMT, then the declared type size. Anything else stays 0,
which the view renders as "extent unknown" and highlights nothing — an invented
range would claim a neighbouring variable's bytes.

The extension reads it through the custom request **`delphiMemoryExtent`**
(`{memoryReference}` → `{address, name, type, size | sizeUnknown |
unknownReference}`). It is custom because no standard DAP request carries a
value's byte extent. `FMemoryExtents` records it where the reference is minted,
which is the only moment the name, the type and the size are all in hand.

**When the bytes on screen went stale.** DAP's `invalidated` event covers stacks
and variables, not memory, so an open pane keeps showing what it read once. The
adapter emits the standard **`memory`** event at every stop, after `setVariable`
(local and field), after `writeMemory` and after Set Next Statement, gated on
the client's `supportsMemoryEvent`. Which panes are open is inferred from the
`readMemory` requests themselves (`FMemoryViews`: one entry per reference,
widest span, capped at 32, cleared at launch) — DAP has no "a pane was opened"
message, and none for closing one either, so a stale entry costs one re-read.

VS Code's own hex pane is a file abstraction in which the reference IS byte 0:
it cannot scroll before the value, mark the value's extent, or show what
changed. Those three are why the extension carries its own view
(`install/local.delphi-win64-debug/memoryView.js`), which reads through the same
`readMemory` — with NEGATIVE offsets, which the adapter has always accepted and
no client ever asked for.

## Synthetic remote call

The calling convention and the event pump are separate concerns, and only the
first is architecture-specific:

- `PrepareSyntheticCall` marshals the arguments, lays out the stack and points
  the thread at the callee; `ReadSyntheticCallResult` reads the result from the
  thread that has just hit the return trap. Both are virtual — the x86 versions
  are described under "Target architecture".
- Everything between them is shared, because it is architecture neutral: the
  abort-on-raise path, the watchdog, the skip-and-single-step handling for
  planted breakpoints hit inside the injected call, and `EXIT_PROCESS`.

Arguments across the boundary are **positional** (`Arg0..Arg3`, `IntResult`,
`FloatResultLow`). The earlier signature announced the physical register each
argument lands in, which is the implementation's business and is simply false on
Win32.

`RunRemoteCall(FuncVA, Arg0, Arg1)`:

1. Lazy-allocate a single-byte `0xCC` trap page (`FRemoteCallTrap`).
2. Save full thread context.
3. Build a Win64 ABI call frame (`PrepareSyntheticCall`, x64):
   - `RSP := (saved.RSP and not 15) - 40` — 16-byte aligned + 32 bytes
     shadow space + 8 bytes return address. RSP at callee entry must
     be `8 mod 16`.
   - Write the trap address at `[RSP]` so the callee's `RET` jumps to
     our trap.
   - `RIP := FuncVA`, `RCX := Arg0`, `RDX := Arg1` (floats to XMM0..3;
     arguments five onward at `[RSP+40]`).
   - Clear TF in `EFlags` — inheriting it from a breakpoint handler
     causes a single-step exception per instruction inside the helper
     and hangs the pump loop.
4. Mark the call in flight (`FInRemoteCall`, so the continue below releases
   the re-arm hold instead of applying it), continue the event the stop holds
   (`ReleasePendingEvent`: at a pause or an attach stop that is the break-in
   thread's, not the reported thread's), then pump `WaitForDebugEvent(100ms)`
   until a breakpoint fires at the trap on our thread. Unrelated events are
   passed through with `DBG_CONTINUE`. Until 2026-11-29 the continue was made
   under the reported thread's id: at a pause it failed without a word, the
   process stayed frozen and every call was abandoned by the 8 s watchdog
   (`TRAPS.md`); and it was made before the call counted as in flight, so a
   condition's call at a breakpoint hit ran with every other thread held.
5. Restore the saved context.

This path is used today for `@UStrAsg`/`@LStrAsg`. Any future feature
that wants to run debuggee code (remote `Format`, custom getters, etc.)
should reuse it.

### What a synthetic call leaves behind, and when it is released

A function returning a managed type writes its result through a hidden pointer
to a slot the debugger provides (`GetRemoteScratchSlot`). What lands there is a
reference the debuggee's RTL now owes a release for: a string with its count
raised, a new BSTR, an interface after `_AddRef`, a Variant holding any of
these. Real code drops it when the caller's temporary goes out of scope. The
debugger used to read it and then zero the slot for the next call, so every
evaluation leaked the value into the debuggee for the life of the process -- and
an interface result kept its object alive, which changes what the program does.

- `IDebugTarget.RetainCallResult(CalleeVA, Kind, SlotVA)` records the value
  (a pointer, or a whole `TVarData`, copied out at once because the slot is
  reused). Called by `ExprEval` from `ApplyMethodCall` and `InvokeGetter`, and
  only for a type known for certain: a bound return type, or a property's RTTI
  kind. What an unknown result left in the buffer is never released, because
  finalizing a value with the wrong routine corrupts the debuggee's heap. TD32 names a returned interface `^IFoo`; that one is
  recognised by the value instead -- the pointer written into the slot decodes
  through an IMT adjustor thunk (`TDelphiRtti.ObjectFromInterfaceThunk`).
- `ReleaseSyntheticCallLeftovers` runs just before the debuggee runs again: at
  the head of every resuming command in `ProcessCommandQueue`, before the
  auto-continue of a breakpoint whose condition or log message was false/only
  logged, and before a clean detach. Not earlier: until the stop ends the values
  are displayed and expanded. Each value is copied into the scratch slot and
  handed to the RTL finalizer for its kind (`@UStrClr`, `@LStrClr`, `@WStrClr`,
  `@IntfClear`, `System.Variants.@VarClr`) through `RunMethodCall`. At a
  first-chance exception stop no call can be made, so the release waits for the
  next resume that allows one.
- **Which RTL copy** (`TryResolveFinalizer`): the one that allocated the value,
  i.e. the callee's module -- a symbol there, else that module's export
  directory, else any other module's exports (the packaged case: `rtl<ver>.bpl`
  carries no debug information and exports the routines under the names in
  `EXPORTS_X64` / `EXPORTS_X86`, read from the package with `tdump -ee -m`).
  Cached per module and kind.
- The strings the debugger builds itself (`AllocateRemoteString`: literal
  arguments, concatenations) are carved out of 64 KB regions and freed at the
  same moment. One `VirtualAllocEx` per string used to reserve 64 KB of address
  space each, for ever. Freeing them at resume matches what Delphi promises a
  callee about a string argument: with refCnt -1, every assignment that keeps one
  (`_UStrAsg`, `_LStrAsg`, `_WStrAsg`; `setVariable` goes through them) copies it.
- Not released: dynamic arrays and records with managed fields. Their finalizers
  (`_DynArrayClear`, `_FinalizeRecord`) need the type's `TypeInfo`, which the
  call site does not have (`KNOWN_UNKNOWNS.md`).

### Cancellation + watchdog (a hung call must never freeze the adapter)

The injected call runs on the debuggee's stopped THREAD, driven by the single
debug-loop thread; you cannot kill it as an adapter worker. If the call never
returns to the trap (a getter that blocks on a wait, spins, or pumps a message
loop), an `INFINITE` wait would hang the whole adapter -- and because request
dispatch is single-threaded (`Run` drains one `ProcessRequest` at a time), every
later request, **step-over included**, queues behind it. The stdin reader thread
keeps reading but nothing drains.

So the pump is cancellable:

- It waits with a 100 ms slice, not `INFINITE`.
- `FInRemoteCall`/`FAbortRemoteCall` are atomics. While a call is in flight the
  **stdin thread** (`TDapServer.Run`) sets `FAbortRemoteCall` the instant it
  reads a control command (`next`/`stepIn`/`stepOut`/`continue`/`pause`/
  `disconnect`/`terminate`) -- the user pressing step-over IS the cancel signal.
- On an abort request, or an 8 s watchdog deadline, the pump `SuspendThread`s the
  call thread, sets its `RIP := FRemoteCallTrap`, and `ResumeThread`s it. The
  forced INT3 surfaces as the trap event, so the existing completion path runs
  (restore `SavedCtx`) but returns `False` -- the watch shows the call failed
  rather than a garbage value. A 2 s secondary deadline guards the forced-trap
  window; if even that doesn't surface, the pump restores `SavedCtx` and bails.
  `RemoteCallInFlight`/`RequestAbortRemoteCall` expose this on `IDebugTarget`.

NB this is the safety net for the GENERAL case (a genuinely slow/blocking
getter). The common trigger -- a speculative bare-identifier "call" of a unit
name / type / procedure -- is refused upstream (see "Bare-identifier resolution
order": a speculative free call needs a bindable return type), so it never
reaches the pump.

## Persistent breakpoint re-arming

A thread cannot execute the instruction under a `$CC`, so the byte is taken
away for ONE thread and ONE instruction:

1. INT3 hits → `SuspendInt3At(VA)`, set `RIP := VA`, arm the thread's
   pending re-arm (`ArmPendingRearm`: `FPendingRearms[tid] := VA`, TF set),
   fire `srBreakpoint`.
2. User issues continue → `ContinueDebugEvent`, the original byte
   executes one step, the single-step exception arrives on that thread.
3. In `EXCEPTION_SINGLE_STEP`: the thread's entry is removed,
   `RearmInt3At(VA)`, resume.

Both halves work on the ADDRESS: every record there is suspended and every
record there is planted again ("One byte, several records", under
"Breakpoints").

**The re-arm single step is the first single step of the step.** When the
thread is resumed by a step from a breakpoint (or meets one that does not stop
while single-stepping), the single step that re-plants the byte has also run
the instruction under it. After re-planting, the branch drops only a
`StepOffOnly` trap (the step-off of a transient step breakpoint that fired for
another thread, which decides nothing); everything else falls through to the
ordinary single-step judgement, with the same address and the same rules: the
other-thread guard, the trampoline step-through, then the step mode -- an
instruction step reports it, a step into stops on a new source line or enters
the callee by the step-into rules (body start, sourceless pivot), a range step
over goes through `HandleSmOverStep`, and a step whose landing is a one-shot
(step out, step over by return address, an instruction step over a call)
continues. It used to be passed over -- a step into set the trap flag again and
judged only the NEXT single step -- so a step into from a breakpoint on a line
of one instruction skipped the next line (or stopped one instruction into it,
when it was longer: the right line from the wrong address), and on x86 a step
into from a line that starts with a call came out one call level too deep: the
callee's first instruction, a call in a routine without a frame, ran unjudged
(`StepLandingTests.pas`, `TEST_CATALOG.md` section AQ). An instruction that
raises sends no single step at all; the re-arm is completed at the exception,
as below.

**The other threads are held while the byte is away** (`ApplyRearmHold`). The
byte goes away for ONE thread and ONE instruction, and every other thread used
to run in that window: with two threads hitting a breakpoint in a tight loop
(each hit a false condition) the byte was away for most of the time the process
ran, and a third thread passed the breakpoint unseen (measured 8 passes of 8
before the fix; `ConditionalBreakpoint_PassedByThreadsInATightLoop_...`, 4-5
stops of 8 with the hold switched off). Now, at every continue
(`ContinueEvent`), while a thread that owes a re-arm RUNS, every thread that
does not owe one is suspended once (`FRearmHeld`), and all are released
when no owner runs any more. Rules:

- **Owners are never held.** Two threads at one breakpoint (a hit queued
  behind another's) run their instructions side by side, each under its trap
  flag; a held thread that becomes an owner is released.
- **An owner that cannot run gives its byte back.** A step's isolation freezes
  the other threads for the whole step; an owner among them could never run
  its instruction, so the stepped thread would both pass its breakpoint unseen
  and wait on it forever. Its byte is planted again (`ParkFrozenRearmOwners`, at
  the freeze and when a frozen thread's queued hit arms a re-arm); when the
  thread runs it traps on the byte, which the existing "owner traps on the
  address it owes" path takes away again without counting a hit.
- **The same for an owner another party keeps suspended** (`SettleRearmOwners`,
  at every continue). The program's own `SuspendThread`, a crash reporter's or
  a profiler's thread snapshot, a suspend that landed while the owner was in the
  kernel delivering its trap: the owner never executes its instruction, and the
  thread that would resume it is one the hold suspends -- the program hung for
  ever (`Continue_WithTheOwnerSuspendedByTheProgram_HoldsNobodyForIt`). A
  `SuspendThread` / `ResumeThread` pair reads its suspend count without changing
  it (one held by the hold is resumed first: owners are judged on their own);
  above zero, nobody is held for it and its byte is parked (unless a probe's
  `$CC` is there: the address traps already, and the probe keeps its byte --
  planted over it, the breakpoint took the byte from the probe, and
  `ParkedOnAProbeAnotherThreadGaveBack_...`, which suspends the owner itself to
  stage its race, saw the probe's byte stay). Measured: the
  count does not include the freeze of a pending debug event (the threads
  test, whose owners are all read while the process is frozen, keeps holding).
  Two calls per owner and continue, owners being one or two.
- **An owner that has left its instruction unseen is completed**
  (`RearmOwnerHasLeft`, at every continue, the process frozen). Its single step
  or its run's end was consumed elsewhere -- the end of a run past a `rep`
  skipped inside a synthetic call, an end passed while its byte was away -- and
  the hold took it for running: every other thread was suspended at every
  continue while it ran free, and a thread waiting for one of them waited for
  ever (`Continue_AfterARunEndSkippedInACall_CompletesTheOwnerLeftBehind`).
  An owner still on its way stands on the address it owes, one byte past it
  (trapped on it, planted again under it, the trap queued: `TRAPS.md`), or, for
  a run past a `rep`, on the `rep`, on the run's end, or one byte past the end
  with the end's record still there. A plain owner anywhere else has run the
  instruction under its trap flag, and it has left only if an event of its
  thread was read since it last stood on the address
  (`TPendingRearm.EventSinceOnVA`: set by `NoteEventInHand`, in both pumps;
  cleared by the arm, by a continue that finds it on the address, and wherever
  a trap on the address puts it back there). Without one, its single step is on
  its way -- queued behind the event being continued, or still being raised
  inside the kernel, where a thread can stay frozen across several events of
  other threads -- and it is kept (`RearmStepsFoundOnTheirWay`) and runs as an
  owner until that step arrives. Up to `148d050` it was completed there: the
  entry then no longer said that the thread owed the engine an event, and a
  detach at a stop that came first (a pause) did not wait for it; the single
  step reached the detached program as an unhandled `$80000004` at the
  instruction after the breakpoint, exit code 1 -- 7 attempts of 660 of
  `Detach_AtAPauseStop_...`, both bitnesses, alone and under load
  (`Continue_WithAnOwnersSingleStepStillOnItsWay_KeepsItsReArm`: 852 to 2 755
  such completions per bitness and run of `BreakpointByteSample -threads`).
  The thread's trap flag cannot tell the two apart: the context of a thread
  that has just taken its single step can still show it set (3 of 37 owners
  read past their instruction at a detach). Where the owner has left, its
  re-arm completes now (`StaleRearmOwnersCompleted`); a single step of it still
  queued then finds no entry and is judged as any other.
  An owner armed while handling the event being continued stands on its
  address by construction and is not read: the commonest continue, a hit that
  does not stop, costs no context read.
- **An owner running past a `rep` towards an address whose byte is away waits**
  (`RunPastEndIsAway`). Two threads can run past one `rep` to the same end: the
  first to arrive steps off the one-shot there with its byte away (the second
  run still needs the record), and a foreign thread that meets the one-shot does
  the same. In that one instruction the second owner -- which runs, owners being
  never held -- could finish its `rep` and pass the end unseen. It is held until
  the byte is back. The chain cannot close: the end of a run is always above its
  `rep`.
- **A watchdog for what a continue cannot see** (`CheckRearmHoldWatchdog`, in the
  main loop's idle branch). No debug event for 250 ms while threads are held:
  the owners that run are given up on until their next debug event
  (`FRearmExemptOwners`), their byte is parked, the hold is released, and the
  log says so (`HoldWatchdogReleases`). A correct engine never needs it in the
  cases the tests build; `Continue_WithASuspendedOwnerTheHoldCannotSee_...`
  hides the suspend count through a seam to prove it works. A `rep` over
  hundreds of megabytes outlasts it too: the parked byte stops the owner at its
  next interrupt, it steps off and runs on, and the hold comes back.
- **No hold across a system call** (`syscall`, `sysenter`, `int n`, decided
  once at the arm, `TPendingRearm.AtSystemCall`): the one instruction can wait
  in the kernel for a held thread.
- **Not while stopped, nor during a synthetic call, nor while a pause is
  asked for.** `ReportStopped` releases the hold (an evaluation at the stop, or
  a condition's function call, `FInRemoteCall`, runs the program as it did
  before); the resume puts it back. A pause releases it so the break-in
  thread runs, and so does a clean detach before it restores the bytes. The
  call counts as in flight before its first continue: made at a breakpoint hit
  whose condition calls a function, that continue found the calling thread
  owing the hit's re-arm and held every other thread for the whole call, so a
  function that needed another thread waited for the call's watchdog
  (`ConditionCall_NeedingAnotherThread_IsNotHeld`).
- **Off on request**: `holdThreadsAtBreakpoints: false` in a launch or attach
  configuration, the MCP launch and attach tools' argument of the same name
  (`MCP_SERVER.md`), `IBreakpointHoldTarget.SetBreakpointThreadHold`. Nothing
  is held then, and nothing of the above runs.
- Threads created while the hold is on are held by the next continue; an
  exiting thread leaves the set before its handle closes. The set (thread id
  and the handle it was suspended through) is filled from empty and emptied at
  every pass of a breakpoint that does not stop: nothing is looked up then (the
  old code searched the list once per thread, 45 000 comparisons per pass at 300
  threads), and a hold re-applied over held threads indexes them once. A
  `TDictionary` measured slower than both: 25 to 47 us more per pass at 300
  threads than the old list, its table freed by every `Clear` (`TRAPS.md`) and
  its hashing dearer than a short scan.

Chosen over executing the instruction out of line (a displaced copy through
`InsnRelocator`): every instruction can be held for, a copy only what the
relocator can relocate (a second mechanism for the rest would remain), and the
copy would have to stand in for the instruction's effect on the return address
of a `call`. The cost is two calls (`SuspendThread`, `ResumeThread`) per other
thread and pass, plus, per owner and continue, the pair that reads its suspend
count. Measured with `DevTools\BreakpointHitCost` on
`BreakpointByteSample -cost 5000 K` (K idle threads besides the main one;
median per pass of a breakpoint that does not stop over 5 runs; two rounds,
interleaved with the same tool built against the engine of `9b2b79c` and with
`-nohold`; 2026-11-29, this machine):

| | K = 0 | K = 64 | K = 300 |
|---|---|---|---|
| x64 9b2b79c | 155 / 164 us | 212 / 238 us | 471 / 535 us |
| x64 now, hold on | 151 / 155 us | 228 / 211 us | 496 / 444 us |
| x64 now, hold off | 170 / 160 us | 161 / 167 us | 199 / 199 us |
| x86 9b2b79c | 201 / 180 us | 237 / 224 us | 474 / 494 us |
| x86 now, hold on | 177 / 181 us | 254 / 270 us | 468 / 498 us |
| x86 now, hold off | 181 / 173 us | 209 / 193 us | 235 / 231 us |

Between rounds one build moves by up to 60 us at K = 300 (`9b2b79c`: 471 and
535 us on x64), more than the difference between the builds, which overlap at
K = 0 and K = 300 on both bitnesses. One exception is unexplained: x86 at
K = 64 measured 17 to 46 us higher than `9b2b79c` in both rounds (and in an
earlier pair of rounds with a dictionary for the set). The hold itself costs
about 0.9 us per held thread on x64 and 0.8 on x86 (hold on minus hold off at
K = 300).

`NtSuspendProcess` / `NtResumeProcess` instead of a call per thread, measured
with a one-off probe on a process with 300 idle threads outside a debug event:
67.5 us per round against 211 us for the per-thread pair, 0.18 against 0.66 us
per thread. Not taken: `NtResumeProcess` decrements every thread of the
process, so keeping the guarantees needs the per-thread bookkeeping anyway
(owners resumed after the process suspend and suspended again before the
process resume; a thread created while the hold is on suspended on its own, or
a thread created suspended would be resumed by the release); the call is
undocumented and what it does to threads created during the suspension is
not specified; and its saving, about 0.5 us per thread and pass, is what
`holdThreadsAtBreakpoints: false` buys in full where it matters.

**A breakpoint on a `rep` instruction** (`StartRunPast`). The re-arm single
step of such an instruction retires ONE iteration and leaves the thread on it
(`TRAPS.md`). Planted again at once, the byte stopped the thread on every
iteration (six continues, six stops at one `rep movsb`; a step from it stopped
on it again as a breakpoint). When the re-arm single step lands on the address
it owes and the instruction there is a `rep` string instruction, the thread
runs on to the instruction after it on a one-shot (`TRunPast`, the byte still
away, the other threads still held); there the re-arm completes and the
landing is judged as the single step that would have completed the
instruction (`FinishRunPastAt` → `JudgeSingleStepLanding`): a continue goes
on, a step into or over lands on the next line, an instruction step on the
next instruction. A record already at that address -- an instruction step's own
one-shot, a user breakpoint -- ends the run with its hit instead. An exception
in the middle of the instruction, or the thread's exit, abandons the run and
completes the re-arm (`CompletePendingRearm`).

What the run's end can meet (`FinishRunPastAt`):

- **Another run's one-shot** (two threads run past one `rep`; the first to plant
  owns the record): the run ends as on its own -- the landing is judged. It used
  to end as a foreign hit, stepped off with "decides nothing", and a step that
  had started on the `rep` lost its landing.
- **A record of somebody else whose hit is the landing of the step in flight on
  the thread** (a logpoint or a false condition on the instruction after the
  `rep`, met by a step into or over): the hit is that landing, judged at the
  record's address before its instruction runs and not put to the host, as any
  step that lands on a breakpoint. Asked, the breakpoint continued the hit, its
  re-arm single step was judged instead, and the step landed one instruction
  late, on the line after (`Steps_FromARepToABreakpointThatDoesNotStop_...`).
- **The step's own target**, when the run's one-shot was there first and the
  step planted none (an instruction step from a thread stopped in the middle of
  a re-arm run -- a data breakpoint during the `rep`, a pause): the step stops
  there (`StepTargetLandsAt`). Judged as a single step instead, an instruction
  step by one-shot took no single step, continued, and the program ran on
  (`InstructionStep_FromTheMiddleOfARepRunPast_Lands`).

A step abandoned because the handling of one of its events failed
(`AbandonTheStepOf`) abandons its run too: left behind, the run's one-shot went
back after the thread stepped off it and trapped the thread again at its next
pass (`StepHandlerThatRaises_AtTheEndOfARunPast_LeavesNoOneShot`).

**Inside a synthetic call** (`RunMethodCall`), where the hold is off and the
threads run: the end of a run is finished there (`FinishRunPastInCall`: the
re-arm completes, the one-shot goes or is handed on, nothing is judged). Skipped
as a planted breakpoint, the run never ended: its re-arm stayed owed and its
`rep`'s byte away, and from the next continue the hold suspended every other
thread while the owner ran free -- a pause, then an evaluation, then the program
hung (`Evaluation_WhileAThreadRunsPastARepBreakpoint_EndsTheRunInTheCall`). A
thread other than the calling one that meets a planted breakpoint during the
call steps off it through a pending re-arm (`StepOffOnly`, no hit counted), as
in the main loop, instead of a pump-local skip: its single step can arrive after
the call, and the hold covers it then. A `rep` under such a re-arm, or under the
calling thread's own skip, is run past as in the main loop; planted again at
once, its byte had stopped the thread on every iteration, one event each, for as
long as the call ran.

**The pending re-arm is per THREAD** (`FPendingRearms: thread id -> address`).
A thread executes one instruction between two of its traps, so it owes at most
one address; the process can owe as many as it has threads. It was one slot
for the whole process (`FPendingReactivateVA` / `FReactivateTid`): with two
threads hitting two breakpoints close together the second hit overwrote the
first, the first thread's single step found nothing to re-arm, and that
breakpoint stayed without its byte until something re-posted it
(`Rearm_TwoLogpointsOnTwoThreads_BothLogEveryPass`: one of two logpoints
stopped logging after a few passes).

What completes or drops an entry, besides the single step:

- **A thread resumed from a planted address** (`UnpatchBpAtRip`, before every
  continue and step). The thread did not hit that breakpoint -- it was stepped
  onto the line, or the breakpoint was set on the line it stands on -- so it
  owes nothing yet. The byte is suspended and the re-arm ARMED, so that it goes
  back after one instruction. It used to go back at the next reported stop:
  in a loop the remaining passes ran straight through
  (`Rearm_BreakpointOnTheLineAThreadResumesFrom_StopsTheNextPass`), and a
  step-out whose return address is the thread's own PC -- recursion -- never
  landed, since no one-shot is planted on an address a breakpoint owns
  (`Rearm_StepOutToTheAddressTheThreadIsAt_LandsInTheCaller`).
- **Resuming with `DBG_EXCEPTION_NOT_HANDLED`** (the first-chance exception
  stop). The thread does not execute the instruction at its PC next: the
  exception is delivered. Nothing is suspended and nothing armed -- a trap flag
  does not survive the dispatch, and a byte taken away for an instruction that
  is not about to run would stay away. The `$CC` stays in place, as it does on
  any other instruction of the faulting routine, and fires if the handler
  resumes there (`Rearm_ExceptionStopOnAPlantedAddress_DoesNotLoseTheBreakpoint`).
- **An exception on a thread that owes a re-arm** (any code but breakpoint and
  single step, first thing in `HandleException`). The instruction under the
  breakpoint faulted: the dispatch discards the trap flag and the single step
  never comes. The address is planted again at once (`CompletePendingRearm`);
  left pending, the breakpoint stopped once and never again
  (`Rearm_InstructionUnderTheBreakpointFaults_TheBreakpointStopsTheNextPass`).
- **The thread exits** → planted again. **The module unloads** → entries inside
  it are dropped with its records.
- **The owning thread traps ON the address it owes**, before its single step.
  Two cases, told apart by whether a planted record of ours is there. If one
  is, the `$CC` is OURS: the address was planted again while the thread was
  parked on it (the file's breakpoints edited at the stop, a re-post at a
  module load) and another thread was resumed first, so nothing looked at this
  thread's PC. The byte is suspended again, the thread put back on the
  instruction, the trap flag set, the entry kept, and no hit is reported -- the
  thread already reported this one. If none is, the program's own byte there
  is an `int3` and it has just executed: plant and continue. This branch used
  to be the second case only, and continued the first one byte into the
  instruction (`Rearm_BreakpointRecreatedUnderAParkedThread_ThenAnotherThreadStepped`).
- **Inside a synthetic call** (`RunMethodCall` pumps debug events itself). A
  thread that executed the `$CC` just before the stop has its event still
  queued, with its PC one byte in, and the address is suspended by the time
  the pump sees it. "No planted record there" used to mean "not ours" and the
  thread was continued where it stood. A hit on an address that has a record
  and whose byte is currently NOT `$CC` is such a stale hit and is treated like
  a hit on a planted one: rewound, stepped off, re-planted. The byte test keeps
  a program's own `int3` under a suspended record out of it. A single step
  that completes ANOTHER thread's pending re-arm is honoured in the pump too
  (`Rearm_HitQueuedBehindAStop_SurvivesAFunctionCallAtThatStop`). When the
  record is gone altogether (removed at the stop the call is made at), the
  address's tombstone answers instead ("Breakpoints", "A trap that outlives
  its breakpoint").
- **A clean detach** clears the trap flag of EVERY thread that owes a re-arm,
  not of the stopped one only: a thread that hit a breakpoint and was left
  parked while another was stepped still carries it, and raises a single-step
  exception in a process nobody is debugging any more
  (`Rearm_CleanDetach_ClearsTheTrapFlagOfEveryThreadThatOwesOne`).

## Hardware watchpoints and the single-step branch

A hardware data breakpoint hit is delivered as a SINGLE-STEP exception —
`$80000004`, or `$4000001E` under WOW64 — which is the same event the whole
sequence above consumes. The exception code cannot separate them; `DR6` can, and
nothing else can:

- `B0..B3` name the slot(s) that fired;
- `BS` (bit 14) says the trap flag caused this trap;
- both are set when one instruction did both.

`TWinDebugger.TakeDebugTrapCause` is the FIRST thing the branch does, before the
trap flag is cleared and before any other state is touched — on WOW64 the slot
bits do not survive an intervening `Wow64SetThreadContext`. It reads `DR6`, masks
it (the reserved bits read back as ones), and writes zero back, because the CPU
never clears `DR6` itself.

The branch then behaves as follows:

- no slot bit → exactly the pre-existing path, and while no slot is armed the
  register file is never opened at all, so stepping costs what it always did;
- a slot bit without `BS` → a watchpoint fired while the target was running free.
  It is recorded (`HardwareWatchpointHitCount` / `LastHardwareWatchpointHit`) and
  resumed; the stepping engine never sees the event, and any in-flight step is
  left to its own resume breakpoint;
- a slot bit with `BS` → one instruction both completed our step and tripped the
  watchpoint. The hit is recorded and the step is allowed to complete.

Arming is `ArmHardwareWatchpoint(TID, Slot, Address, SizeBytes, WriteOnly)`,
which REFUSES a bad slot, an unsupported size, an 8-byte watch on a 32-bit
target or a misaligned address rather than rounding it — the hardware ignores the
low address bits, so a rounded request would silently watch a neighbouring cell
and report success. The DR7 bit maths is architecture-neutral and lives once in
`TWinDebugger`; only the register access is behind the funnel.

### Data breakpoints: the request flows

Complete as of 2026-08-08; the full record of what was measured and what was
deliberately not built is in `DATA_BREAKPOINTS_PLAN.md`.

**`dataBreakpointInfo`** (adapter: `HandleDataBreakpointInfo`; engine:
`TDebugSession.GetDataBreakpointInfo`). The client sends a `name` plus either
the CONTAINER's `variablesReference` (what VS Code does from the Variables
tree) or a `frameId`. A container reference carries no frame, so the Locals
scope resolves against `FLastScopeFrameId` — the frame the `scopes` request was
last made for, which is the same frame the following `variables` request
resolves against. The session tries a literal address, then a LOCAL of that
frame, then a global, derives the watch width from the declared type, and
returns either a `dataId` or a refusal with the reason in `description`.
Refused (never guessed): an unavailable local, with its reason, a
register-allocated local, a frame with no frame
pointer, a type with no 1/2/4/8 width, a misaligned address against a width the
CALLER named, the Registers scope, and an expansion handle (an object/record
field — the expander answers in values, not addresses).

When none of those match, the name is treated as an EXPRESSION, by one rule
shared with MCP: a bare identifier is a symbol (watched at its own storage);
`@X` is already an address; anything else is watched where it lives, via
`@(...)`. An unknown bare NAME stays "unresolved symbol" rather than being
reinterpreted as arithmetic. This is what makes `Arr[High(Arr)]` and
`@Rec.Buf[0]` watchable — the targets a buffer-overrun hunt needs, which belong
to no variable a user could right-click.

The adapter also advertises **`supportsDataBreakpointBytes`**, which is what
makes VS Code offer "Add Data Breakpoint at Address" — the only place in its UI
where a watch target can be TYPED rather than picked off a Variables row. That
form sends `asAddress: true` plus `bytes`, and no `variablesReference`, so the
container guards above do not apply to it: the request carries nothing but text
the user wrote. `bytes` outside 1/2/4/8 is refused naming the widths that exist.

A width the caller did NOT name is chosen by `WidthFittingAddress` — the widest
of 1/2/4/8 the address is naturally aligned to — so an unspecified width never
produces a refusal. Before this, a literal address always took the pointer width
and was then refused unless 8-aligned, which rejected the byte after a buffer
almost every time: the main case the feature exists for.

`accessTypes` is `["write","readWrite"]` and never contains `read`: x86/x64 has
no read-only watchpoint, so listing one would advertise a filter that cannot be
applied. `canPersist` is `false` for a frame-scoped local and `true` otherwise.

**The `dataId` is adapter-private and self-contained**, because
`setDataBreakpoints` sends nothing but the id and an access type, and VS Code
persists data breakpoints across sessions:

- `d1|g|<size>|<name>` — a global by NAME, re-resolved at set time;
- `d1|a|<size>|<module>|<rva>|<name>` — an address as module+RVA (bare VA outside
  every image), so it survives a rebased package. `<name>` is what to CALL it at
  a hit: a target that came from an expression must keep reading as that
  expression rather than as the hex address it resolved to. The expression itself
  is deliberately NOT stored — it cannot be re-evaluated in a frame that no
  longer exists — so only the display name travels. An id written before this
  field existed has five fields and still decodes;
- `d1|l|<size>|<nonce>|<tid>|<base>|<entry>|<addr>|<name>` — a frame-scoped
  local, stamped with a per-run nonce so an id from a previous process is
  refused by name instead of re-armed at whatever now lives at that address.

**`setDataBreakpoints`** (adapter: `HandleSetDataBreakpoints`) is a whole-set
replace, which is exactly what `TDebugSession.SetDataBreakpoints` already was.
Entries that fail to decode, and `accessType:"read"`, are answered per entry
without being sent to the session. The whole request is refused per entry while
the target is RUNNING — arming touches live thread contexts — rather than
letting the session refuse everything with one sentence, which would make
already-armed watchpoints look newly broken.

**A parameter passed by reference** is watched at the caller's variable, which
outlives the routine, so the frame that counts is not the routine's
(`FindStackOwner`). A global or a heap cell gets no frame at all and is watched
until removed; a variable on a stack gets the frame it lies in, on whichever
thread. In no frame that can be found, it is refused, since it could not be
retired. An expression that resolves to a stack cell (`@Counter`) is scoped the
same way; a typed literal address never is.

**From MCP** the spec is made by `DataBreakpointSpecFor`, in the frame of the stop.
The whole set is resolved again whenever it changes, by then in another frame,
so an expression other than a bare global name is stored as the address it had.
A bare name that is a local is refused, also when a global has the same name.

**Frame lifetime.** A local's address is a stack slot. `TDataBpSpec` carries
`TDataBpFrameScope` (thread + frame base + function entry VA), and
`TDebugSession.PruneStaleDataBreakpoints` runs at EVERY stop — the only moment
a stack is readable — walking the owning thread RAW (`GetStackFrames(Tid)`: no
symbolication, no trim, no cache write) for a frame matching that pair. Gone →
the slot is cleared, the watchpoint dropped, and `OnDataBreakpointRemoved`
fires; the adapter turns that into a Debug Console line and a `breakpoint`
removed event. `ArmOneDataBreakpoint` runs the same test, so the client's next
whole-set replace cannot put it back. One case is undetectable by construction
and is documented rather than guessed at: the same routine re-entered at the
same stack depth reproduces the same frame identity, so the watchpoint follows
the same local of a new invocation — it can never drift onto a different
variable.

**The stop.** `srDataBreakpoint` maps to DAP reason `"data breakpoint"`, with
`description`/`text` = `expr: $old -> $new (thread N)`. The reason case was
missing until increment 6, which made a watchpoint stop arrive with no `reason`
at all — the DAP twin of the `McpJson.ReasonName` gap increment 5 fixed.

## Exception handling

- `EXCEPTION_BREAKPOINT` other than the OS startup break and our trap:
  treated as a missed BP and passed through with
  `DBG_EXCEPTION_NOT_HANDLED`.
- First-chance access violations (`0xC0000005`) and Delphi-raised
  language exceptions (`0x0EEDFADE`): always reported as `srException`
  with `DBG_EXCEPTION_NOT_HANDLED` so the program's `try..except` still
  has a shot.
- Other first-chance exceptions: silently passed through.
- Second-chance: always reported.

While such a stop is live, `IDebugTarget.StoppedOnUndeliveredException` is True
and the pending debug event still has to be released with
`DBG_EXCEPTION_NOT_HANDLED`. Two consumers depend on that flag:
`RunMethodCall` refuses to inject a synthetic call there (it would consume the
event with `DBG_CONTINUE` and swallow the exception), and a source-level step
routes to the run-to-handler path instead of its usual line-based behaviour —
see "Stepping at an exception stop" under Stepping, and `EH_FORMAT_NOTES.md`
for the dispatch-data layouts it reads.

Which classes surface is governed by the `setExceptionBreakpoints` filters
(`delphi` / `av` / `all` / `unhandled`). VS Code sends the enabled ids two
ways: the legacy `filters: [string]` array, and — once any filter advertises
`supportsCondition` (the `delphi` filter does) — the richer
`filterOptions: [{ filterId, condition? }]` form, leaving `filters` EMPTY.
`HandleSetExceptionBreakpoints` reads BOTH, and inside `filterOptions` accepts
the spec key `filterId` (preferred) and the legacy `filter` key. Reading only
`filter` made every first-chance filter a no-op under real VS Code (only the
forced `unhandled` stayed on); the test client masked it by populating
`filters` and using `filter`. Regression: `Test_ExceptionFilter_ClassMatch_Stops`
now drives the real shape (empty `filters`, ids under `filterOptions.filterId`).

### Thread-name announcements (`0x406D1388`)

`MS_VC_EXCEPTION` is not a program error: it is a message addressed to the
debugger. A thread raises it to declare its own name — Delphi does so from
`TThread.NameThreadForDebugging`, guarded by `IsDebuggerPresent`.

`HandleException` has a dedicated `case` branch for it, placed **before** the
filter/rule machinery, so it can never surface as a stop: not with the `all`
first-chance filter on, and not via any user rule. `CaptureAnnouncedThreadName`
decodes it and the event is resumed with `DBG_CONTINUE` (which dismisses the
exception, exactly what `RaiseException`'s caller expects). The
`RunMethodCall` event pump consumes it too, since the main dispatch never sees
events raised during an injected call.

Decoding: `RaiseException` copies the raiser's `THREADNAME_INFO` verbatim into
`ExceptionInformation`, so the `ULONG_PTR` words *are* the structure —
`[0]` = `dwType` (must be `$1000`), `[1]` = `szName` (a `PAnsiChar` in the
**debuggee's** address space), `[2]` = `dwThreadID` in its low dword. On Win64
`dwFlags` shares `[2]`'s high dword (padding puts `szName` at offset 8); a
WOW64 raiser sends the same first three words zero-extended from its
4-byte-pointer struct, with `dwFlags` in `[3]` — so one decoding covers both
bitnesses. A producer that passes a *pointer to* the structure in `[1]` is
handled by a fallback that validates `dwType` before trusting anything.

The string is read cross-process by `ReadRemoteAnsiString`: chunked reads that
never cross a page boundary (`ReadProcessMemory` fails the whole request if any
byte is unmapped, which would lose a name sitting near the end of a mapped
page), scan stopping at the first control byte, hard cap of 255 chars, and an
unreadable pointer simply yields no name.

`dwThreadID` of `-1` means "the calling thread"; any other value is honoured
only when it names a thread already in `FThreads`, so a stray word can never
relabel an unrelated thread. Otherwise the event's own `dwThreadId` is used.

Names land in `FThreadNames` (id -> name) and are dropped on
`EXIT_THREAD_DEBUG_EVENT`, because the OS recycles thread ids.
`GetThreadName` prefers an announced name, then `GetThreadDescription` (the
Win10 1607+ API, only populated if the program called `SetThreadDescription`),
then the `Thread <id>` fallback. The lookup happens per request, so a name
announced long after the thread was created is reflected by the next `threads`
request. Covered by `Test_Threads_NameThreadForDebugging_SurfacesLive`
(unnamed at the first stop, named at the second) and
`Test_Threads_NameAnnouncement_NeverStops_WithAllFilter`.

### Class name and message on a stop

On an exception stop the adapter reports both the raised class and the message:

- **Class** — `ReadDelphiExceptionClass` reads the exception object (pointer in
  `ExceptionInformation[1]`, falling back to `[0]` on pre-Athens RTL), follows
  the VMT to TypeInfo (`VMT+(-168)`), and decodes the ShortString class name.
- **Message** — `ReadDelphiExceptionMessage` reads `Exception.FMessage`, the
  first field after the VMT pointer, so at offset 8 on Win64. It is a
  UnicodeString: pointer to the chars, element count at `[data-4]`.
- **Access violations** (`0xC0000005`, no Delphi object yet) get a synthesised
  message from the exception record: `Access violation at $RIP reading/writing
  address $fault` (`ExceptionInformation[0]` = 0 read / 1 write, `[1]` = fault
  address).

`TWinDebugger` exposes `LastExceptionClass`, `LastExceptionMessage`, and the
combined `LastExceptionDesc` (`"Class: Message"`). The `stopped` event carries
the combined form in both `description` and `text`. The adapter also advertises
`supportsExceptionInfoRequest` and answers `exceptionInfo` with
`exceptionId` = class, `description` = message, `breakMode` = `always`, and
`details` = `{ typeName, message }`, so VS Code fills the exception details
panel. Covered by `Test_ExceptionStop_DescriptionHasClassAndMessage` and
`Test_ExceptionInfo_ReportsClassAndMessage` (target raises
`Exception.Create('exc-test')`).

### Per-exception rule engine

`ExceptionRules.pas` is a pure matcher (no process state, independently
unit-tested in `ExceptionRulesTests`): an ordered `TArray<TExceptionRule>` plus
a decoded exception (class chain, message, raise-site unit/line) → first-match-wins
`TExceptionAction` (`eaIgnore` / `eaLog` / `eaLogStack` / `eaBreak`). A rule's
criteria (`ClassNames` any-of exact on the runtime/leaf class, `ClassIsNames`
any-of against the runtime class OR any ancestor, `Codes` any-of on the Win32
exception code, `MessageSub` substring,
`MessageRegex`, `UnitName`, `MatchUnknownUnit`, `LineFrom`/`LineTo`) are AND-ed;
an unset criterion is a wildcard. The matcher takes the class **chain** (runtime
class at index 0, then ancestors); `class` checks index 0 only, `classIs` checks
the whole chain. `TWinDebugger.ReadDelphiExceptionClassChain` builds it by walking
the RTTI `ParentInfo` links (each tkClass `TypeInfo` is Kind + ShortString name +
`TTypeData`, whose `ParentInfo` sits at TypeData + pointer size; `TObject`'s is
nil). A non-Delphi exception (access violation) has no object, so its chain is the
single synthetic class name. `RulesNeedRaiseSite` lets the caller skip the stack
walk when no rule references unit/line.

`code` is the only criterion that can target a NATIVE exception (raised through
`RaiseException`, e.g. `0xE06D7363` from a C++ DLL): those carry no exception
object, so class and message do not exist for them. `0x406D1388` is the one
native code rules cannot see -- it is consumed as thread-name protocol traffic
before the rule engine runs (see "Thread-name announcements"). The
matcher takes the raw `ExceptionCode` alongside the decoded fields; the overloads
without it pass `NO_EXCEPTION_CODE` (0), which never satisfies a `code` rule.
`ParseExceptionCode` accepts `0x…`, `$…`, decimal and signed decimal.

`ExceptionRuleFiles.ParseExceptionRulesArray` (DebuggerCore, shared by both
frontends) builds the table from a JSON rule array (`class`/`classIs`
string|array, `code` string|number|array, `message`, `messageRegex`, `unit` with
the `*unknown*` token, `line`/`lineFrom`/`lineTo`, mandatory `action`; keys
starting with `_` are comments). Its `Problems` out-parameter names every finding
as `rule #N: ...`: an entry that must be skipped (no valid action, an unparsable
`code`, a `messageRegex` that does not compile, not an object) and an unknown key,
which leaves the rule in place. `ParseExceptionRulesDocument` accepts the two
shapes a rules file has (a bare array, or an object with an `exceptionRules`
array) and reports any other. A VS Code rule FILE is read leniently -- problems go
to the diagnostic log -- while the MCP server refuses an agent's rules on any
problem (see "MCP frontend" below). The table reaches the debugger via
`IDebugTarget.SetExceptionRules` in both the launch and attach paths.

#### The precedence chain (VS Code / DAP only)

`ExceptionRuleFiles.TExceptionRuleChain` holds the rule-file tiers of a DAP
session, ordered narrowest scope first, and the table handed to the engine
(`Combined`) is simply their rules concatenated -- so first-match-wins across the
whole chain is the same rule it always was, over a longer list.
`LoadFiles(ProjectFile, GlobalPath)` replaces the tiers, `ReloadChangedFiles` is
the hot-reload below. Only the DAP frontend has one (`TDapServer.FRuleChain`,
filled by `ApplyExceptionRules` once per launch/attach): the MCP server never
reads these files (see "MCP frontend").

| # | Tier | Source | Scope |
|---|---|---|---|
| 1 | `project (local)` | `<Project>.ExceptionSettings.local.json` | this developer, this machine |
| 2 | `project (shared)` | `<Project>.ExceptionSettings.json` | the project, shared with its team |
| 3 | `machine-wide` | `%USERPROFILE%\.DelphiWinDebugger\exceptionRules.json` | every project on the machine |

Tier 3 is the original machine-wide file, unchanged: toggled by
`useGlobalExceptionRules` (default true) and relocated by
`globalExceptionRulesPath` (`DefaultGlobalExceptionRulesPath` supplies the
default). The integration test client passes `useGlobalExceptionRules:false` so
the dev machine's real file can't perturb the suite;
`Test_GlobalExceptionRules_FileApplied` exercises the loader against a temp file.

Tiers 1 and 2 exist only when the configuration names the Delphi project it
debugs, through the optional `delphiProjectFile` launch/attach argument -- the
`.dpr`, `.dpk` or (what the RAD Studio OTA actually reports) `.dproj` path, which
the IDE plugin writes as `${workspaceFolder}`-relative and VS Code substitutes
before the request arrives. `ProjectExceptionRulesPath` /
`LocalProjectExceptionRulesPath` (`ExceptionRules.pas`) derive the two file names
from its directory and base name, so all three project spellings name the same
pair. This is the scope a Delphi developer actually works in: a `.dpk` loaded by
a host that hosts dozens of other packages carries its own rules, wherever it is
loaded from and whoever launched the host.

`delphiProjectFile` is optional and is the ONLY thing that turns those two tiers
on. Absent -- a hand-written launch.json, or a plugin older than the field -- no
sidecar path is derived and the machine-wide file is the whole chain
(`WithoutDelphiProjectFile_TheSidecarsAreNotRead`). A value still carrying an
unexpanded `${...}` is logged and ignored rather than used as a literal directory
name.

**`exceptionRules` inside a launch configuration is NOT a tier and is not read.**
It was one until this landed, and the consequence was that "Debug X" and "Attach
to X" -- one project, started two ways -- were free to disagree about which
exceptions matter. Which rules apply and how the session started are orthogonal,
so the scope was removed rather than kept beside the ones that mean something.
Nothing in the DAP frontend parses the key from a launch request any more.
Pinned by
`RulesInTheLaunchRequest_AreNotRead`, which sends the array the old way and
requires that it change nothing.

All three files go through the same `LoadExceptionRulesFile`: strict JSON, either
a bare array or an object with an `exceptionRules` key, and a missing or
malformed file yields no rules instead of an error. They are NOT JSONC -- that is
launch.json's shape, not theirs.

#### Hot-reload on resume

Every tier carries the mtime last seen at its path. The continue / step handlers
call `ReloadExceptionRuleFilesIfChanged` before posting the resume command: each
tier whose mtime moved is reloaded in place, the combined table is pushed via
`SetExceptionRules`, and each reloaded tier is named on the console. So a user
can edit any rules file while stopped and have it take effect on resume without
restarting the session -- and because an absent file has an mtime of its own (0),
CREATING a sidecar mid-session counts as a change too
(`SidecarCreatedMidSession_IsPickedUpOnResume`). Every tier is a file, so this
covers the whole chain.

Covered by `Test_GlobalExceptionRules_HotReloadOnResume` for the machine-wide
file and by `TProjectExceptionRulesTests` / `TPackageExceptionRulesTests`
(`ProjectExceptionRulesTests.pas`) for the project tiers -- including each seam
proved in BOTH directions (breaking where the wider tier ignores, and ignoring
where it breaks), the attach path, the bare-array shape, a malformed file, and a
rule scoped to `TestPackage.dpk` firing inside a host executable that knows
nothing about the package.

The integration client's `TDapClient.LaunchWithRules` delivers its rules through
a project sidecar in a scratch directory of its own, since a launch request is no
longer a channel for them. Tests about the rule ENGINE rather than about scoping
therefore did not change.

In `HandleException` the class/message/description are decoded unconditionally;
the filter selection yields a fallback `eaBreak`/`eaIgnore`; then if any rules
exist, a match overrides the action. The raise site (`RaiseSiteLocation`) is the
first stack frame with known source — for a Delphi `raise` the exception address
is in the RTL, so frame 0 is sourceless and the walk finds the user frame; for an
AV frame 0 is the faulting line. `eaBreak` keeps the existing stop path
(`ReportStopped` + pending `DBG_EXCEPTION_NOT_HANDLED`); `eaLog`/`eaLogStack`
report the exception through `ReportLoggedException` then pass through;
`eaIgnore` passes through silently. The step-over raise-arming
(`PlantInFuncStepBps`) still runs on the pass-through path. Covered by
`Test_ExceptionRule_Ignore_Resumes`,
`Test_ExceptionRule_Break_OverridesFilterOff`,
`Test_ExceptionRule_Log_ResumesAndLogs`,
`Test_ExceptionRule_Code_MatchesNativeOnly` (target switch
`--run-native-exception-test`: a native `0xE0424242` raise followed by a Delphi
raise — the code rule must break on the first and leave the second to the
filters) and `Test_ExceptionRule_Code_Decimal_BreaksOnNative`.

#### Logged exceptions

`ReportLoggedException` builds a `TLoggedException` (`DebugTarget.pas`: thread,
code, address, first-chance flag, class, message, action, the raise site, and for
`eaLogStack` the raising thread's `GetStackFrames`) and hands it to
`IDebugTarget.OnExceptionLogged`. The raise site is the one the rule match already
walked for, or for `eaLogStack` the first frame with source; an `eaLog` whose
rules needed no raise site does not walk the stack just to fill it. An engine
with no listener writes the old text through `OnOutput`.

`TDebugSession.HandleExceptionLogged` numbers the entry, keeps it in a bounded
list (`EXCEPTION_LOG_CAPACITY` = 1000 between two drains; older entries are
dropped and counted) for `DrainExceptionLog`, and emits the text form --
`[Exception] Class: Message at $addr` plus one indented line per frame -- as
`okLogPoint` into the debugger output. Before, that text went through the
program-output path: DAP showed it as the program's `stdout` and MCP mixed it
into `get_debuggee_output` with whatever the program wrote. It is output the
user's own rule asked for, which is what `okLogPoint` already meant for a
logpoint, so in VS Code it is now a `console` line in the Debug Console.

#### MCP frontend

**The MCP server never reads the VS Code rule files** -- neither the project's
`<Project>.ExceptionSettings*.json` nor the machine-wide `exceptionRules.json`,
whoever names the project (DDK, a launch.json's `delphiProjectFile`). Those files
are the preferences of the human debugging by hand in VS Code; what an agent asks
of the debugger is not the same thing, and several agent sessions may debug in
parallel, each with rules of its own. So an MCP session's rules live in the
session (`TMcpServer.FSessionRules`) and come only from the agent:

- `exceptionRules` (inline array) or `exceptionRulesFile` (the path of a JSON
  rules document the agent wrote or chose -- a bare array or an object with an
  `exceptionRules` array) on every launch / attach tool, through
  `TMcpServer.ApplyExceptionArgs`. At most one of the two. A file is read once,
  by the call that names it, and never watched: there is no hot-reload in MCP.
- `set_exception_rules` with `rules` or `rulesFile` (exactly one), which replaces
  them on the live session (`TDebugSession.SetExceptionRules`, which unlike the
  launch path also applies an empty table).

Both are parsed strictly (`TryAgentRulesArgs`): any finding
`ParseExceptionRulesArray` reports fails the call and changes nothing. A VS Code
file can be lenient because its author reads the log; an agent that mistypes
`clas` would otherwise get a rule with no class criterion, which matches every
exception.

`ApplyExceptionArgs` also takes `exceptionFilters` / `delphiExceptionClasses`,
now on the attach tools too. The presence of the array is what sets them, so `[]`
means "no first-chance stops" as the tool schema always said; it used to be read
as "not given". It first makes sure the session can start
(`EnsureFreshSessionForStart`, then `dsNone`), so a launch the session would
reject does not leave `get_exception_rules` describing rules no debuggee runs
under.

`get_exception_rules` returns the session's rules, and `get_exception_log`
drains `DrainExceptionLog` as data -- each entry with its frames' unit, file,
line, address and module, so an agent driving the application (GlassBox) reads
class, message and stack of every handled exception without the debuggee ever
stopping.

### `$lasterror` / `$laststatus` pseudo-variables

The stopped thread's `LastErrorValue` and `LastStatusValue`, read out of its TEB
(`IDebugTarget.TryGetThreadLastError`). "Which error did that call fail with" is
otherwise a question you answer by adding logging and rebuilding, and the value
is sitting in the target the whole time.

Two values because they answer different halves: `LastError` is what a Win32
wrapper stored, `LastStatus` is the NTSTATUS the native call underneath it
returned, and the second is usually the one that explains the first.

**Finding the TEB is the part that needed care.**
`NtQueryInformationThread(ThreadBasicInformation)` answers in the DEBUGGER's
bitness: for a WOW64 thread it reports the 64-bit TEB, which is not where the
32-bit code stores its error. `TWin32Debugger` overrides `TryGetThreadTeb` to
step to the 32-bit TEB at `TEB64 + $2000`, and the offsets travel with it
(`LastErrorOffset` / `LastStatusOffset`: `$68` / `$1250` on x64, `$34` / `$BF4`
on x86) — the three are virtual as a group so one cannot be overridden without
the others.

Neither TEB is trusted on the strength of a documented offset: each is
self-checked through `NtTib.Self`, which must point back at the TEB it was found
at. If a future Windows moves the structure, the lookup fails and says so
instead of returning a plausible number read out of the wrong place. That check
is also what makes the `+$2000` convention safe to rely on at all.

Surfaced through the expression evaluator rather than as a panel, because that
is the cheapest place that reaches everything at once: Watch, hover, breakpoint
conditions and MCP `evaluate_expression`, with no UI to add. MCP `get_threads`
carries `lastError` / `lastStatus` per thread as well — "which thread failed" is
exactly the question a multi-threaded stop raises — and omits both fields when
the TEB could not be read, so an absent field never looks like a zero (a zero
`LastError` is a real answer: the last call succeeded).

Guarded by `LastError_MatchesWhatTheTargetItselfSaw`, whose fixture makes an API
fail and records `GetLastError` in a global from inside the target. The test then
requires the debugger's cross-process read to equal it. That comparison is the
whole point on a WOW64 target: only the running code knows which of its two TEBs
it writes to.

### `$exception` pseudo-variable

Two sources, tried in this order.

**At an exception stop**, the debugger's own record of the raise it just
reported: `FExceptionObjAddr`, exposed via
`IDebugTarget.CurrentExceptionObject`, with `DapServer.FStoppedOnException` (set
in `OnStopped` from the reason) as the gate.

**Away from one**, the `except` block the PC is standing in, via
`IDebugTarget.TryGetHandlerException`. That is what keeps `$exception` alive for
the WHOLE handler rather than only at the instant of the raise: it locates the
block from the routine's own x64 exception-dispatch data
(`TryGetExceptHandlerBlockAt`) and reads the object from the RTL's per-thread
raise list by calling `System.ExceptObject` in the target -- resolved in the
module the handler is executing in, falling back to the export directory for a
packaged RTL that ships without symbols. `CurrentExceptionObject` cannot answer
this question: it is the last raise the debugger SAW and stays set for the rest
of the session, long after the handler returned and the object was freed.

Offered only for a BARE `except .. end`. Inside an `on X: ... do` clause the
alias is listed as an ordinary local instead, and showing one object under two
names in one Locals scope reads as two variables. x64 only -- a 32-bit binary
has no `.pdata`, so nothing in it states a block's extent; the refusal from
`ExceptHandlerScopeUnavailableReason` says so rather than rendering an empty row
(`Win32_BareHandlerException_RefusesWithAReason` is the both-bitness control).

`DapServer` prepends the synthetic `$exception` row to the Locals scope via
`AppendExceptionLocal`; `TDebugSession.AppendBareHandlerException` does the same
for the MCP frontend.

`$exception` is also a token of the EXPRESSION language
(`TExprEvaluator.ResolveCurrentException`), matched in `ParsePrimary` ahead of
the integer-literal scanner -- `$` opens a Pascal hex literal and `$e` is a
valid one, so the scanner used to consume two characters and leave `xception`
as an unexpected token. It resolves to an ordinary class-typed operand, which is
what makes `$exception.Message` and `$exception is EMyError` work and, more to
the point, what makes `$exception` usable in a BREAKPOINT CONDITION -- that path
runs through `BreakpointEval` and never sees the frontend's literal-string
intercept. Where no exception is in scope it yields
`<no exception in scope: ...>` carrying the refusal reason, never a parse error
about a name the user typed correctly.

`HandleEvaluate` keeps its short-circuit for the bare literal `$exception`
because that path also mints the `Class: Message` display and a
`memoryReference`, matching the Locals row; anything dotted or compound goes to
the parser. The shared `BuildCurrentExceptionRef` builds the
inline `Class: Message` value and an expansion ref (`ekRsmMembers` when the class
is in RSM/TD32, else `ekClass` RTTI reader). `HandleEvaluate` short-circuits a
bare `$exception` through the same builder (frame-independent, resolved before
frame selection) so it works in Watch/hover and as the row's `evaluateName`.
Covered by `Test_ExceptionLocal_ShowsExceptionObject`.

## Source-file resolution

`ResolveSourcePath` searches roots for a basename, top-level + one
level deep (or two levels deep for any root whose basename happens to
be `source`, matching the Delphi install layout). Roots come from:

- `sourceRoot` in the launch config (one path).
- `sourceSearchPaths` array in the launch config (each entry may also contain
  `;`-separated sub-paths).
- `%BDS%\source` if `BDS` is set.

Nothing is hardcoded; the user must supply real paths via launch.json
or environment.

Results are cached (`FSourcePathCache`, keyed by lowercase basename; `''` =
known-missing). The roots are fixed for the session, so a name always resolves
the same way. The filesystem scan is the dominant `stackTrace` cost on a deep
stack: frames in RTL / VCL / third-party code carry a source basename whose file
is not under the roots, so each one triggers a full root scan that fails — ~1.5 s
across ~20 frames, repeated for every `stackTrace`. The cache makes every stop
after the first instant.

## Delphi projects without the IDE (MCP server)

An agent has a `.dproj` and nothing else: no VS Code, no generated
`launch.json`, no DDK. The units, all in `MCPDebugger\`:

| Unit | What it does |
|---|---|
| `DelphiInstallations.pas` | the installed versions (registry, `rsvars.bat` present), the choice among them with its reason and its certainty, `.delphi-debugger.json`, the IDE's environment variables |
| `DelphiProject.pas` | reads a project through MSBuild; turns it into the same `TDdkDebugTarget` record a DDK answer becomes, so everything after it is shared |
| `DebugBuildOptions.pas` | writes debug options into one configuration of the `.dproj`, as text |
| `ProjectBuild.pas` | an MSBuild run in the background, and the messages of its logs |
| `ChildProcess.pas` | a helper program with captured output: NUL as input, three inherited handles, a job that ends with the object |
| `McpProjectTools.pas` | the four tools' arguments and JSON |

**Reading.** The properties of a `.dproj` refer to each other, to the platform
and configuration and to `EnvOptions.proj`, so only MSBuild can evaluate them. A
project written into a temporary directory imports the `.dproj` and has one
target, `WriteLinesToFile`, that writes the properties wanted; no compiler runs.
0.16 to 0.36 s, 0.19 on average, over 175 projects of three source trees. The
importing project has the NAME of the real one: the targets derive the output
name from `$(MSBuildProjectName)`. Relative results are resolved against the real
project's directory. Platforms and configurations are taken from the text.

**The package suffix.** `{$LIBSUFFIX AUTO}` is `<DllSuffix>$(Auto)</DllSuffix>`
in a `.dproj`, and the targets define no `$(Auto)`: `FinalOutput` comes out
without the suffix although the compiler writes `Pkg290.bpl`. The importing
project defines `Auto` (`TDelphiRelease.PackageVersion`). A project without
`DllSuffix` is looked up in its main source; several values under conditions are
settled by the module that is on disk, or reported as a doubt.

**The IDE's environment variables** (Tools > Options > IDE > Environment
Variables) are in `HKCU\Software\Embarcadero\BDS\<ver>\Environment Variables`
and nowhere MSBuild looks (`environment.proj` is written by the IDE and imported
by nobody). A `Debugger_HostApplication` of `$(APPDIR)\Win64\Debug\App.exe`
evaluated to `C:\Win64\Debug\App.exe` without them. They are given to every
MSBuild the server starts, expanded, except `PATH`.

**Which Delphi.** Request, `.delphi-debugger.json`, the only one installed, the
compiler's signature in the image already built, `ProjectVersion`. The signature
is the text "Embarcadero Delphi for Win64 compiler version 36.0" in the first
100 bytes of `.rdata`; finding the image takes an evaluation, so the first
choice is made without it and the evaluation repeated when it says otherwise.
`ProjectVersion` names a set (20.3: Delphi 12.3 and 13.0).

**Who describes a path.** With DDK installed a path alone goes to DDK, so that
it means the same as `ddkProject` in VS Code; the `.dproj` is read when the call
names a platform, configuration, Delphi or host application, when there is no
DDK, and when `ddk.exe` answers `unrecognized subcommand` (versions before
`debug-target`). Any other error of DDK is the answer. The price: a path alone
can launch another configuration on a machine with DDK than on one without;
`describedBy` in the reply says which it was.

**Host application of a program.** It is what starts, as in the IDE and in DDK.
Its bitness is not compared with the project's: it may start the program as a
process of its own, which the debugger does not follow, and the reply warns.

**Building.** `DCC_UseMSBuildExternally=true` always, no other property. The
messages come from an errors-only and a warnings-only log in UTF-8, parsed by
code, since the word before it is translated with Windows. The wait is the
server's deferred reply (`wkBuild`), whose end is the build's and not the
debuggee's.

## DDK integration (project knowledge from delphi-devkit)

A launch or attach needs a dozen things the debugger cannot know on its own: the
executable — or, for a package / DLL project, the Host Application that loads
it — the `.map` / `.rsm`, the source root and a couple of hundred search paths
(dproj unit and include paths, the IDE's Library and Browsing Path,
`$(BDS)\source`), the project's own `.bpl` / `.dll` with their `.map` / `.rsm`
/ `.dcp`, and the run arguments. Two things know them: the RAD Studio plugin,
which writes them into `launch.json`, and **delphi-devkit (DDK)**
(`Snowcaloid.delphi-devkit`), which describes a project's *debug target* in a
debugger-agnostic JSON:

```json
{ "project_id": 596, "project": "libAboutD29", "project_file": ".../libAboutD29.dproj",
  "kind": "package", "executable": ".../Hydra2.exe", "host_application": ".../Hydra2.exe",
  "platform": "Win64", "bitness": 64, "symbols": { "map": "...", "rsm": "..." },
  "source_root": "...", "source_search_paths": [ "..." ],
  "modules": [ { "name": "libAboutD29.bpl", "binary": "...", "map": "...", "rsm": "...", "dcp": "..." } ],
  "args": [], "warnings": [ "..." ] }
```

Three ways to obtain it, and both frontends consume it:

| Consumer | Where the target comes from | Where the mapping lives |
|---|---|---|
| VS Code extension, a configuration with `ddkProject` (or `delphiProjectFile` and no `program`) | the DDK extension's `ddk.debug.getDebugTarget` command when installed (activated on demand); else `ddk.exe debug-target <ref> --json`, located through `DDK_EXE`, PATH, then `%USERPROFILE%\.vscode\extensions\snowcaloid.delphi-devkit-*\server\ddk.exe`; else an error naming what to install | `ddkTarget.js`, pure `configurationFromDebugTarget(config, target)` |
| MCP `launch_project` / `attach_to_project` / `coverage_reference` with a DDK id or name, or a path and nothing forced (`IsDescribedByDdk`; otherwise the `.dproj` is read: "Delphi projects without the IDE" above) | `ddk.exe`, located as above with `--ddk-exe <path>` first | `DdkTarget.pas`, `LaunchOptionsFromTarget` / `AttachOptionsFromTarget` onto the same `TLaunchOptions` / `TAttachOptions` the launch.json reader produces |

DDK itself starts sessions with the two-line configuration
`{ "type": "delphi", "request": "launch" | "attach", "ddkProject": "<name or id>" }`
(context menu, palette, Ctrl+Alt+F9, one dynamic entry per project in the debug
dropdown) and writes no launch.json; the extension owning the `delphi` type
resolves it. That resolution runs in
`resolveDebugConfigurationWithSubstitutedVariables`, AFTER VS Code's variable
substitution, so a hand-written `ddkProject` may still use `${...}`; the attach
picker keeps running in the first pass (`resolveDebugConfiguration`), before
substitution, because a `${command:...}` processId must stay unexpanded there
or it would prompt twice — and it runs again on the DDK-filled configuration,
since DDK is what supplies `processName`.

**Precedence.** A value the user wrote in the configuration is never overwritten
by DDK's, whatever it is: `program`, `args`, `sourceSearchPaths` (an explicit
empty array included), any of them. DDK fills only what is absent: `program` =
`executable`; `mapFile` / `rsmFile` = `symbols`; `sourceRoot`;
`sourceSearchPaths`; `modules` = the modules that have a `binary` (null
sidecars omitted rather than passed as null, so the session probes next to the
module as usual); `args`; `delphiProjectFile` = `project_file` (so
project-scoped exception rules apply automatically, scoped to the PACKAGE
project for a package, not to its host); for an attach, `processName` =
basename(`executable`) and `program` = `executable`, after which the existing
single-instance / picker semantics apply. `ddkProject` takes precedence over
`delphiProjectFile` as the reference; the latter is passed as a path reference
otherwise. `bitness: null` (a non-Windows platform) is a refusal carrying DDK's
warning text; every other warning is a non-blocking notification (extension) or
the `ddkWarnings` array in the tool reply (MCP). Errors from DDK — an ambiguous
reference with its candidate list, an unknown project, no `ddk.exe` — are shown
or returned verbatim, never rephrased.

**The alias.** The Marketplace extension (`mca-software.delphi-debugger`)
contributes `delphi` as the primary debug type and `delphi-win64` — the original
name — as a second entry with the same adapter and the same attributes, so
every existing `launch.json` and the RAD Studio plugin's output keep working
unchanged. Both types share the adapter descriptor factory, the tracker
factories, the configuration provider and every command; `when` clauses accept
either. Command ids (`delphi-win64.*`) and setting keys are unchanged on
purpose: `${command:delphi-win64.pickProcess}` is referenced from generated
launch.json files.

**The MCP server's channels.** For Claude Code there is one: the plugin
`delphi-debugger-profiler@mca-software` (built by
`scripts\build_claude_plugin.ps1` into a repository of its own, listed by the
catalog `csm101/claude-plugins`), which carries the server and the skills. The
extension and `Setup.exe` install that plugin instead of registering the server
themselves, because two channels meant two sets of tool names, one of them
without skills. For everything else it ships inside the VSIX (registered with
VS Code's MCP registry through `vscode.lm.registerMcpServerDefinitionProvider`
under the id `delphi-debugger`, and mirrored to
`%LOCALAPPDATA%\DelphiWin64Debugger\DelphiDebuggerMcp.exe` by a rename-then-copy
that tolerates a running server — `mcpServer.js`), in the setup zip
(`Setup.exe` + `register-mcp.ps1`, same folder, same name), and from source.
The tests: `install/extension-tests/test-ddk-target.js`, `test-ddk-provider.js`,
`test-mcp-distribution.js`, `test-claude-lifecycle.js`;
`DebuggerTests\DdkTargetTests.pas`; `McpE2ETests.LaunchProject_*` (a stand-in
`ddk.cmd` through `--ddk-exe`); `scripts\smoke_test_setup.bat` for `Setup.exe`.

**Claude Code follows the extension's lifecycle.** Decided by the maintainer: an
installed debugger is one Claude Code can use, so nothing is asked; and (since
0.11.0) it gets there through the plugin only.

- *Refresh at editor start.* The extension activates on `onStartupFinished` as
  well as on the debug and view events, so after an update the stable copy is
  refreshed at the next editor start. Before, only the first Delphi debug
  session or the opening of the Modules view activated it.
- *Install or update the plugin, once per install of a copy.* `syncClaudeOncePerInstall`
  (`extension.js`) keys the work on `<version>|<installedTimestamp>`, read from
  this copy's entry in the editor's `extensions.json`
  (`updateCheck.readInstallEntry`) and kept in the globalState key
  `delphiWin64.mcp.claudeSyncedFor`. The timestamp is new at every install,
  update and reinstall. So an update of the extension updates the plugin; a
  plugin the user removed by hand stays removed until the next install; and a
  start does not spawn the `claude` CLI every time. The key is NOT stored when
  the CLI is absent or refused (no network, no `git`), so those are asked again
  at the next start.
- *What it does.* `mcpServer.syncClaudePlugin` asks `claude plugin list --json`
  whether the plugin is there. If not: `claude plugin marketplace add
  csm101/claude-plugins --json`, then `claude plugin install <id> --json`. If
  so: `claude plugin marketplace update mca-software`, then `claude plugin
  update <id> --json`. It answers `no-claude`, `installed`, `updated`,
  `current` or `failed`. The verdict of a command is the `outcome` field of the
  last JSON line it prints, not its exit code: `claude plugin update` of a
  plugin that does not exist prints a failure and exits 0 (CLI 2.1.358). The
  CLI runs from the home folder, because `claude mcp get` also sees
  project-scoped servers of the directory it runs in.
- *The registration of earlier versions.* Versions up to 0.10 ran `claude mcp
  add delphi-debugger -s user` on the stable copy. Beside the plugin that lists
  all 81 tools twice, so after the plugin is in place — and only then: a
  failed install leaves the machine as it was — `removeClaudeRegistrations`
  drops the names `delphi-debugger` and `delphi-win64-debugger` when the
  `Command:` line of `claude mcp get` is the stable copy. A registration on
  another executable, such as a development build, is someone's decision: it
  is kept and reported (`foreign`), in the log and in the notice. The notice is
  shown when the plugin was installed or updated, or a registration removed.
  The stable copy itself stays and is still refreshed: agents configured by
  hand point at it.
- *At uninstall.* `package.json` declares
  `"scripts": { "vscode:uninstall": "node ./uninstall.js" }`. VS Code runs it
  with plain Node, no `vscode` API, at a restart after a COMPLETE uninstall
  when VS Code deletes the extension from disk, and never for an update. The
  shared-process cleanup (`ExtensionsScanner.cleanUp`,
  `deleteExtensionsMarkedForRemoval`) runs the hook, BEFORE it deletes the
  folder (so `require('./mcpServer')` still works), and deletes the folder, only
  for extensions listed in `<extensions dir>\.obsolete`. After a CLI uninstall
  (`code --uninstall-extension`) the entry leaves `extensions.json` at once but
  the folder is not yet marked: the first start marks it ("Marked extension as
  removed" in `sharedprocess.log`) and the SECOND start runs the hook ("Running
  post uninstall script"). Measured with VS Code 1.142 in an isolated
  `--extensions-dir` / `--user-data-dir` instance; the UI uninstall path was not
  measured. The hook acts only when no VS Code-family
  editor (the copy's own extensions folder plus `%USERPROFILE%\.vscode`,
  `.vscode-insiders`, `.cursor`, `.windsurf`, `.vscode-oss`, `.trae`) still
  lists the extension in its `extensions.json`: the entry, not the folder, says
  "installed", because the folder outlives the entry (the editor drops the
  entry at uninstall time; the folder stays on disk until the cleanup above).
  In that live run the hook logged `Still installed in
  %USERPROFILE%\.vscode\extensions` (spelled out in the log) and touched
  nothing, correctly: the machine's regular VS Code still had the extension.
  Otherwise it removes the Claude Code registrations (both names) that
  still point at the stable copy (left by a version before 0.11.0 that never
  reached the plugin); leaves the plugin, which works without the extension
  and may have been installed for its own sake, saying in the log how to
  remove it; removes the same entries from VS Code's and
  Insiders' user `mcp.json` (plain-JSON files only; one with comments is left);
  and deletes the stable folder's server, `Zydis.dll`, `Zydis-LICENSE.txt` and
  `*.oldN` files, then the folder if it is empty (a file someone else put
  there survives). A file locked by a running server is reported, not retried.
  It logs to `%TEMP%\delphi-debugger-uninstall.log`.
- *`register-mcp.ps1`.* With `-Plugin` (what `Setup.exe` passes) it does for
  Claude Code what the extension does: plugin installed or updated, then the
  registrations on the given exe removed; `-Unregister -Plugin` uninstalls the
  plugin as well. Without `-Plugin` it registers the given exe with `claude mcp
  add`, which is now only for a development build (`install-dev.bat`). VS Code's user `mcp.json` is
  written only with `-VsCode` (`install-dev.bat` passes it): the extension
  registers itself with VS Code through the provider API since 0.7.0, so an
  entry there listed the server twice. Without `-VsCode` the script only
  REMOVES entries pointing at the given exe, the duplicates earlier `Setup.exe`
  versions wrote. `-Unregister <exe>` removes only the registrations (Claude
  Code and `mcp.json`) pointing at that exe; `-Unregister` alone keeps the old
  unconditional behaviour.
- *`Setup.exe` (`install\Install.dpr`).* Per editor it reads `extensions.json`
  (`InstalledCopyIn`, `MayInstallOver`). A Marketplace copy (`metadata.source`
  = `gallery`) is left alone with a message to uninstall it first: installing
  the `.vsix` over it would pin it, since VS Code records a `.vsix` install as
  pinned and never auto-updates it. A copy newer than the installer's is not
  downgraded (`--force` used to). When any editor kept its own copy the MCP
  step is skipped, because that copy owns the stable folder and the
  registration. `Setup.exe --uninstall` runs `<cli> --uninstall-extension` in
  each detected editor (a Marketplace copy, or a missing CLI, is reported and
  kept), then, only if no editor still has the extension, runs
  `register-mcp.ps1 -Unregister <stable exe> -Plugin` and deletes the stable
  folder's files. Unlike the extension's uninstall hook it removes the plugin
  too: it is the explicit way back for what the installer put on the machine.

## DAP capabilities advertised

| Capability                              | Value |
|-----------------------------------------|-------|
| `supportsConfigurationDoneRequest`      | true  |
| `supportsFunctionBreakpoints`           | false |
| `supportsConditionalBreakpoints`        | true  |
| `supportsHitConditionalBreakpoints`     | true  |
| `supportsLogPoints`                     | true  |
| `exceptionBreakpointFilters`            | delphi / av / all / unhandled |
| `supportsExceptionFilterOptions`        | true  |
| `supportsExceptionInfoRequest`          | true  |
| `supportsStepInTargetsRequest`          | false |
| `supportsEvaluateForHovers`             | true  |
| `supportsSetVariable`                   | true  |
| `supportsGotoTargetsRequest`            | true  |
| `supportsDataBreakpoints`               | true  |
| `supportsDataBreakpointBytes`           | true  |
| `supportsInstructionBreakpoints`        | true  |
| `supportsDisassembleRequest`            | true  |
| `supportsModulesRequest`                | true  |
| `supportsSteppingGranularity`            | true  |
| `supportsReadMemoryRequest`             | true, unless `--no-stock-memory-view` |
| `supportsWriteMemoryRequest`            | true, unless `--no-stock-memory-view` |
| `supportsProgressReporting`             | true  |

`--no-stock-memory-view` withdraws the two memory capabilities without
disabling the requests: the VS Code extension passes it because it ships its
own memory view, and reaches the requests through `customRequest`, which is not
gated on an advertised capability.

Two CLIENT capabilities are read back out of the `initialize` arguments and
gated on, because sending either event to a client that never declared it is a
protocol error the spec leaves the client free to reject:

| Client capability          | What it gates |
|----------------------------|---------------|
| `supportsInvalidatedEvent` | the `invalidated` event (raw-stack toggle redraw) |
| `supportsMemoryEvent`      | the `memory` event (hex pane refresh at a stop) |

Anything else is currently absent (function breakpoints, `setExpression`).

## Known assumptions and limits

- A launched console program's output reaches the client, its input does not:
  stdin is the NUL device (see "Debuggee standard handles").
- Multi-thread aware. Every live thread is reported (`threads`), any thread's
  stack + locals/watches are inspectable read-only at a stop, and step
  over/into/out act on the selected thread while the others are frozen (see
  "Stepping" and `PROJECT_STATE.md`). Synthetic-call evaluation still runs on the
  stopped thread (frame-independent, so it needs no per-thread targeting).
- Both x64 and 32-bit (WOW64) targets are supported from the same 64-bit
  adapter binary; the class is chosen from the target's PE header (see "Target
  architecture"). On a 32-bit target, locals and parameters require a `-$O-`
  build, and a synthetic call refuses float arguments rather than approximating
  them.
- `.rsm` is the only source of local/global variable metadata; if it
  isn't present, locals/globals scopes are empty but stepping and
  source mapping still work via `.map`.
- `FrameSize` derivation relies on the standard Delphi prologue. JIT
  or hand-rolled native code without `push rbp; sub rsp, NN` will
  return `FrameSize = 0` and the locals readout will be wrong for
  that frame.

## Mechanisms recovered from the task journal (2026-08-08)

Facts that lived only in `TASK_RESUME.md` until it was cut back to a cursor. Each
was measured when it was written; none is restated elsewhere in this document.

### Target architecture and pointer width

- **One 64-bit adapter binary debugs both x64 and WOW64 x86 targets, and the
  two-binary alternative was rejected on a concrete constraint**: the MCP server
  is registered once at editor startup with a fixed command, long before any
  target exists, so it cannot pick a per-bitness binary. Two binaries would force
  an IPC proxy for no gain. `Win64Debugger.pas` was renamed `WinDebuggerBase.pas`
  alongside `WinDebuggerX86.pas`; the repository, extension and MCP names are
  deliberately unchanged.
- **Host and target pointer size are different things, and on x64 every site that
  conflates them is correct by accident.** Five such sites were found, each in a
  different layer: `LocalReadSize` (stack locals), `SyntheticLocal` (expanded
  fields), `PrimTypeSize` and `SizeForKind` (ExprEval), and — the worst —
  `GetClassProperties`' walk of the published-RTTI records, which disabled live
  RTTI entirely on x86 while still returning plausible values through the
  debug-info fallback. **A wrong pointer width rarely fails loudly**: three of the
  four degraded into a fallback or a plausible number rather than an error. Assume
  any remaining one is currently invisible.
- **Exception readers are pointer-width sensitive.** `Exception.FMessage` is the
  first field after the VMT pointer, so offset 4 on Win32 and 8 on Win64;
  `VMT -> TypeInfo` is at -72 (Win32) / -168 (Win64); `ParentInfo` follows at
  `+PointerSize`, not a literal `+8`. All of it must go through
  `ReadTargetPointer` / `TargetLayout.VmtTypeInfo`.
- **One root cause, four symptoms**: `FExceptionObjAddr` is published ONLY when the
  exception-class read succeeds, so any failure of that read also removes
  `$exception` from the evaluator AND leaves exception-TYPE filters nothing to
  match.

### Stack walking

- **`NearestInstructionBoundaryBefore` must not be bounded to the main image.**
  RVAs are one space anchored there and every module registers inside it, so the
  bound made runtime-package code permanently undecidable — and the user's own
  code mostly lives in packages. Separately: when the candidate IS a function
  entry there is no boundary before it, so the decode must anchor on the routine
  containing the byte BEFORE the candidate. That decode proves `ret`, not `call`,
  and correctly rejects the fabricated frame.
- **On a 32-bit target `StackWalk64` can return frame 0's PC SIGN-EXTENDED to 64
  bits** (`$B5C34A23` -> `$FFFFFFFFB5C34A23`), matching no module and losing the
  source line — even when the adapter had already resolved the stop correctly.
  Frame 0's PC is therefore re-anchored to the authoritative seed PC,
  symbolication follows `Frame.IP` rather than `SF.AddrPC.Offset`, and a 32-bit
  frame address above 4 GB stops the walk. Why dbghelp sign-extends is NOT
  root-caused; the fix is to stop asking it for a value already held exactly.

### Evaluation and the synthetic call

- **Member access through an interface reference is exact, not heuristic.** Debug
  info emits no member list for an interface, and the reference addresses a field
  INSIDE the object; the containing object is recovered by walking back to the
  first candidate with a valid VMT whose instance size REACHES the reference
  address. Only the containing object can cover that address (`cfbc3ad`).
- **x87 capture stub, the trap that cost three wrong conclusions**: the FNSAVE tag
  word is indexed by PHYSICAL register, but the saved register AREA is in STACK
  order with ST(0) always FIRST. Multiplying the register offset by TOP reads
  ST(7). The tag word only reports whether ST(0) was occupied; if not, the float
  slot stays zero and the call is read as an integer one (`IntResult` = EDX:EAX).
- **The x87 stack does NOT leak across synthetic calls — do not "fix" it.** The
  `fnsave`/`frstor` capture stub restores the callee's state including the
  un-popped result, but `RunMethodCall` saves the thread context with
  `CONTEXT_FULL` / `CONTEXT_FLOATING_POINT` before the call and restores it after
  reading the result (`WinDebuggerBase.pas:3277` / `:3335`). On a WOW64 thread that
  is the same physical x87 stack. Measured: 12 consecutive float evaluations, all
  correct.
- **Win64 parameter home-slot address for the current frame** =
  `RBP + subRspN + extraPush + 16 + 8*paramIndex` (the same anchor
  `ReadParentFramePointer` uses). For a method, `Self` is ABI slot 0 and declared
  parameters start at slot 1.
- **A small POD record return (<= 8 bytes) is packed in RAX under the Win64 ABI**,
  not returned through the hidden var-out slot. Routing every record through the
  hidden slot yields a bogus zero AND shifts the user arguments by one, so return
  handling must be size-routed.
- **`AnsiString` / `UTF8String` decoding must read the code page from
  `TStrRec.codePage`** (a Word at `Ptr-12`). Using the system ANSI code page gives
  mojibake for any string whose code page is not the default.
- **Set-typed variables are byte-granular.** `setVariable` must write exactly the
  provider-reported size — 3, 5, 6 and 7 bytes are real — through a little-endian
  byte loop. A `case 1,2,4` store plus a packing table that rounds 3 -> 4 writes
  wrong bytes into the debuggee and corrupts the neighbouring variable.
- **Variant-array expansion** reads the `varArray` header, enumerates bounds in
  USER declaration order, and caps enumerated elements at 1024 (verified against
  `Arr1D=[10..50]` 1-D and `Mat[1,1]=1.5` / `Mat[2,3]=7.25` 2-D).
- **Evaluate warm-up is scope-bounded, and Delphi has NO transitive uses**: a bare
  identifier's visibility is exactly the frame's unit plus its DIRECT uses.
  `DebugInfoSet.ScopeUnitsForFrame(FrameRva)` returns that set, and
  `DapServer.WarmupUsesScopeForFrame` loads only the modules owning those units
  (`Module.ContainsSourceFile`). On a miss with a known scope the identifier is
  REJECTED as out of scope — no brute-force sweep. The all-modules
  `WarmupSymbolProvidersForEvaluate` runs only when no uses graph exists for the
  frame, and is still O(N) over eligible modules: a launch config naming a module
  in a shared BPL output directory WITH PREFETCH DISABLED still hits the 7-55 s
  worst case (prefetch is off by default).

### Symbol loading and the prefetcher

- **`TRsmFile` does NOT implement `IFunctionNameProvider`** — only
  `TD32FileReader`, `MapFileReader` and `JclDebugReader` do. Frame NAMES are
  therefore gated on `EnsureModuleTD32/Map/Jcl` having run for that module (~157 ms
  of synchronous TD32 per module, lazily at the stop). The `.idx` sidecar governs a
  different symptom: locals and types arriving late.
- **TD32 in a monolithic exe PHYSICALLY CONTAINS the rich data long assumed to be
  RSM-only**: enum info (kind 3 names, sets kind 6 with base type), full class
  member lists with offsets including non-RTTI members, `Result` locals for every
  getter (the return ABI), and the parent-class hierarchy. TD32 is already
  front-inserted as Primary in `FMemberProviders` / `FEnumProviders`. The NO_RSM
  gaps were routing and fidelity problems, not missing data.
- **Accepted narrow prefetch hole**: a breakpoint SET WHILE THE TARGET IS RUNNING,
  in a module whose prefetch the worker has already started, does not bind on that
  call — the sweep declines rather than waits, and publication is held until the
  next stop, where the drain repost binds it. Modules owning a breakpoint at their
  `LOAD_DLL` event are unaffected (the eager gate loads them synchronously and
  `EnqueuePrefetch` then skips them).
- **"No debug info for module X"** (`LoadModuleSymbols`, the debugger's output:
  the "Delphi Debugger" channel, MCP `get_debugger_output`) is said once per
  module FILE per session (`ShouldAnnounceNoSymbols`, keyed by the lower-case
  full path), and never for a module under the Windows directory, which never
  has Delphi debug information (logged to the diagnostic log instead). It used
  to be said once per module RECORD: a DLL loaded over and over (a printer
  driver, `hp1100sd.dll`, dozens of times in the field) gets a new record per
  load, and every system DLL a stack crossed was announced, burying the notice
  for the program's own modules. Test:
  `ModulesWithoutDebugInfo_AnnouncedOncePerFile_SystemModulesNever`
  (`BreakpointSample -reload`).

### Session and MCP behaviour

- **MCP `launch_debuggee` FORCES stop-at-entry by design.** The session Run loop
  pumps debug events continuously, so breakpoints must be set while the process is
  parked at entry, before `continue_and_wait`, or the target races past them.
- **Ownership in `TDebugSession`**: `FMap` / `FTD32` / `FRsm` are
  `TInterfacedObject` instances owned by `FDebugInfo` through ARC. The destructor
  must NOT free them.
- **`FindBreakpointByVA` cannot become a VA -> index hash map**: it returns a LIST
  INDEX used for `FBreakpoints[idx]` mutation and `.Delete(idx)`, and every
  per-step one-shot delete shifts indices. Any O(1) lookup must key on identity,
  not position. Descoped as not worth the refactor risk below ~100 breakpoints.
- **Pre-attach gate rule** (`ProcessEnum.CanDebug`): an x64 host accepts BOTH x64
  and x86 (WOW64) targets; ARM64 is refused as UNVERIFIED, which is a different
  claim from impossible. Demanding that the target match the debugger's
  architecture wrongly reported every 32-bit process as not attachable while the
  engine attached to them perfectly well. Pinned by
  `Json_Wow64Target_IsAttachableFromAnX64Debugger`.
- **`QueryFullProcessImageNameW` and `PROCESSOR_ARCHITECTURE_ARM64` are not
  declared in this Delphi's `Winapi.Windows`** and are imported manually in
  `ProcessEnum`, following the pattern already in `DapServer.pas`.
- **Provider-interface GUIDs share a prefix differing only in the last suffix**;
  the last allocated are `...0014` (`ILineRecordProvider`) and `...0015`
  (`IRoutineRangeProvider`), and the NEXT FREE is `0016`. A duplicate makes `Supports` hand back the wrong vtable silently — a
  `...0011` clash with `IThreadLocalNameProvider` wrote a `TArray` result through
  the address of a `Boolean` and errored 13 tests far from the cause.
  `TProviderInterfaceTests.ProviderInterfaceGuids_AreUnique` pins pairwise
  distinctness; its list is hand-maintained.
- **`get_source_files` contract**: `ISourceFileListProvider` + `TSourceFileEntry`
  (`DebugInfoTypes.pas`), implemented by `TTD32FileReader` (`Complete` always true)
  and `TMapFile` (`Complete` mirrors `FIndexReady` — the unit-section index IS the
  "Line numbers for" set). Exposed through `TModuleSymbols.SourceFileList`,
  `TModuleSymbolLoader.MainSourceFileList` (the exe sits outside the runtime module
  registry, so it needs its own) and `TDebugSession.GetModuleSources`. Only
  ALREADY-LOADED formats are queried, so enumeration never stalls a session parsing
  a 500 MB sidecar.
- **The extension's hover-provider registration must stay guarded**: an editor of
  the VS Code family lacking `registerEvaluatableExpressionProvider` would throw
  out of `activate()` and lose the DEBUG TYPE with it. The JS tests under
  `install/local.delphi-win64-debug/test/` are run by
  `install/extension-tests/run.bat`, which the release procedure calls.
