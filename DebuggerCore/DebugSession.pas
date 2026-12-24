unit DebugSession;

// Frontend-neutral debugger core facade. Owns the debug engine (IDebugTarget),
// the aggregate debug-info set + symbol readers, the source resolver, the
// expression evaluator and value formatter, plus an explicit session state
// machine. Exposes SEMANTIC operations returning the neutral records in
// DebugSessionTypes -- no JSON, no DAP ids. Both the DAP frontend and the MCP
// frontend sit on this one core.
//
// Threading: the session does NOT own a thread. It is pumped cooperatively by a
// single host loop calling Pump (which must run on the same thread that called
// Launch/Attach, because WaitForDebugEvent is thread-affine). Stops/exits arrive
// during Pump via the engine callbacks and surface as OnSessionStopped /
// OnSessionExited plus a bumped StopGeneration (the async-wait signal).
//
// Symbol loading (main exe + runtime DLL/BPL sidecars) lives in the shared
// TModuleSymbolLoader (FLoader). Multi-module IS wired: FLoader.EnsureModuleForPC
// loads a module's symbols on demand -- called at each stop, for every unresolved
// call-stack frame (then the stack is re-walked so its lines resolve), and for
// every already-loaded module when a breakpoint is set. Modules with no Delphi
// sidecar stay address-only (nothing to resolve).

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, System.Variants,
  System.Math, Winapi.Windows,
  DebugSessionTypes, DebugTarget, DebugInfoTypes, DebugInfoSet,
  MapFileReader, RsmFileReader, TD32FileReader, ModuleSymbolLoader,
  DelphiRtti, DelphiValueReaders, ExprEval, WinDebuggerBase, WinDebuggerX86,
  SourceResolver, SafeCallPolicy,
  VariableExpander, BreakpointEval, ExceptionRules, ValueEncoders, DapProtocol,
  LiveCodeAnalysis, ZydisDisassembler, CodePatchMap, LineProbes, ProfilerHost, CoverageCollector;

const
  // Frame index meaning "the caller has no opinion -- use the session's default
  // frame". Distinct from 0, which is a request for the TOP frame and is just as
  // explicit as any other index. A frontend that received no frame from its
  // client passes this; one that received a frame passes the frame.
  DEFAULT_FRAME_INDEX = -1;

type
  TSessionStoppedEvent = procedure(const Info: TStopInfo) of object;
  TSessionExitedEvent  = procedure(ExitCode: Integer) of object;
  TSessionOutputEvent  = procedure(Kind: TOutputKind; const Text: string) of object;

  // Additive frontend hooks (all optional). Fired IN ADDITION to the session's
  // own handling, never replacing it -- a no-op when unsubscribed.
  TSessionDllLoadedEvent      = procedure(const Name, Path: string;
                                  Base, ImageSize: UInt64) of object;
  TSessionModuleSymbolsEvent  = procedure(Module: TModuleSymbols) of object;
  TSessionBpChangedEvent      = procedure(const SourceFile: string;
                                  Line: Integer; Verified: Boolean) of object;
  // A data breakpoint the session REMOVED on its own, with the reason. Today
  // that is exactly one case: a frame-scoped watchpoint whose frame has exited
  // (increment 6 of docs/DATA_BREAKPOINTS_PLAN.md). The user must be told -- a
  // watchpoint silently left on dead stack reports hits that are lies.
  TSessionDataBpRemovedEvent  = procedure(const Bp: TSessionDataBreakpoint;
                                  const Reason: string) of object;

  // Whose stack frame an address lies in, if it lies in one.
  TStackOwnership = (
    soNotOnStack,   // a global, the heap
    soFrame,
    soUnknown       // on a stack, below it or in a frame that was not found
  );

  TDebugSession = class
  private
    // Engine + symbols.
    FDebugger:   IDebugTarget;
    FDebugInfo:  TDebugInfoSet;
    FLoader:     TModuleSymbolLoader;  // shared synchronous symbol/module loader
    FRtti:       TDelphiRtti;
    FReaders:    TDelphiValueReader;
    FResolver:   TSourceResolver;
    // Kept here rather than only on FReaders: the reader is freed and recreated
    // on teardown, and a value a frontend set for one request must neither be
    // lost by nor survive that.
    FMaxStringLength: Integer;

    // Session config / state.
    FState:              TDebugSessionState;
    FStartedByAttach:    Boolean;
    FStopGeneration:     UInt64;
    FStoppedOnException: Boolean;
    FStopReason:         TStopReason;
    FStopTid:            Cardinal;
    // True while a call-stack frame is explicitly selected (SelectFrame).
    // Guards the DEFAULT frame below, so an explicit selection always wins.
    FFrameSelected:      Boolean;
    // Which frame that selection names, so a stack walk that has to make other
    // frames active for a moment (AppendFrameArguments) can put it back.
    FSelectedFrameIndex: Integer;
    // Index into FLastFrames of the frame the session serves when the client has
    // selected none. See DefaultFrameIndexFor for what decides it, and
    // docs/DAP_DEBUGGER_ARCHITECTURE.md "Frames versus the active frame" for why the
    // set of frames and the frame locals come from are two different questions.
    FDefaultFrameIndex:  Integer;
    FExePath:            string;
    FMapPath:            string;
    FRsmPath:            string;
    FRsmDisabled:        Boolean;
    FLastFrames:         TArray<TStackFrame>;
    // Thread the cached frames belong to. A frame INDEX is only meaningful
    // together with its thread: the client can walk another thread's stack and
    // then select one of ITS frames, and pairing that index with the stopped
    // thread's cache would read another thread's RBP (wrong-thread locals).
    FLastFramesTid:      Cardinal;

    // Breakpoints.
    FBreakpoints: TList<TSessionBreakpoint>;
    FPendingBps:  TList<TBpSpec>;
    FBpSpecs:     TDictionary<string, TBpSpec>;   // lcase file -> last spec, for repost on module load
    FBpVerified:  TDictionary<string, Boolean>;   // 'lcasefile|line' -> last-known verified state, for flip detection
    // Code maps and routine analyses of the loaded modules, built on demand:
    // what decides whether a source breakpoint may be planted at an address
    // and where its copies go (LiveCodeAnalysis.pas). Owned here, asked by the
    // engine through IBreakpointPlacement; emptied whenever the process or
    // its symbol providers go away.
    FCodeAnalysis: TLiveCodeAnalysis;
    FLastDeferredCheck: UInt64;   // GetTickCount64 of the last RejudgeBreakpoints... check
    // The standing requests for line probes (LineProbes.pas): which modules
    // carry one-shot probes on which line records, armed through the engine's
    // ICodePatchTarget on the records the analysis above confirms. Empty, and
    // never consulted beyond a count, until a caller asks for probes.
    FLineProbes: TLineProbeHost;
    FLastProbeRetry: UInt64;      // GetTickCount64 of the last RetryWaitingLineProbes
    // An unattended run (RunProfile): the tick at which its duration elapses
    // (0: none), and whether the program is left running then.
    FRunDeadline:    UInt64;
    FRunKeepRunning: Boolean;
    // A run nobody attends that needs a stop before the program runs (routine
    // timing loads its runtime at a stop): the entry stop is taken and the
    // program continued at once, without reporting it.
    FContinueAfterEntry: Boolean;
    // The profiler of this session (ProfilerHost.pas): one collection at a
    // time, on top of the line probes above. While none runs, every hook the
    // session gives it is one test of FProfiler.Active and nothing else.
    FProfiler: TProfilerHost;
    // An attached process that ends with the session (Attach's KillOnDetach).
    FKillOnDetach: Boolean;

    // Data breakpoints (watchpoints; increment 4 of docs/DATA_BREAKPOINTS_PLAN.md).
    // Unlike source breakpoints there is no per-file grouping -- SetDataBreakpoints
    // replaces the WHOLE set on every call, mirroring DAP's own setDataBreakpoints.
    FDataBreakpoints: TList<TSessionDataBreakpoint>;
    FNextDataBpId:    Integer;
    // Set by PruneStaleDataBreakpoints when the watchpoint that produced THIS
    // stop is the one just found stale, so the stop description says the hit
    // landed on reused stack instead of reading like a genuine change. Cleared
    // at the start of every stop.
    FStaleDataBpNote: string;

    // Launch/attach-configured runtime-module sidecar overrides (empty = today's
    // auto-discovery; applied in HandleDllLoaded).
    FModulesConfig: TArray<TSessionModuleConfig>;

    // Runtime-loaded modules (DLL/BPL) symbol management lives in FLoader.

    // Nested-variable-expansion engine (shared with the DAP frontend). Owns the
    // per-stop handle table; the session wires its symbol/reader deps + resets it.
    FExpander:   TVariableExpander;

    // Conditional / hit-count / logpoint breakpoint evaluation (shared engine).
    FBpEval:     TBpEvaluator;
    // Set by HandleBpHit when a breakpoint's condition would not evaluate, read
    // (and cleared) by the next stop report so the frontend can name the reason.
    FBpConditionError: string;
    // Conditions already announced on the console, keyed by breakpoint address +
    // condition text. Once per breakpoint per session: the stop itself repeats as
    // long as the user keeps continuing, but the explanation only needs saying
    // once, and editing the condition makes it a different key.
    FAnnouncedBadConditions: TDictionary<string, Boolean>;

    // Which getters may be auto-evaluated (SafeCallPolicy.pas). Owned here,
    // handed to the expander by SyncExpander like every other dependency.
    FSafePolicy: TSafeCallPolicy;

    // Output ring buffers (MCP has no async channel -> drained on demand).
    FDebuggeeOutput: TList<string>;   // program stdout
    FDebuggerOutput: TList<string>;   // debugger-generated (logpoints, notices, logged exceptions)
    // Exceptions a `log` / `logStack` rule reported, as data, oldest first. Bounded:
    // a program that raises in a loop must not grow the debugger without limit, so
    // past EXCEPTION_LOG_CAPACITY the oldest entry goes and the drop is counted.
    FExceptionLog:        TList<TLoggedException>;
    FExceptionLogDropped: Integer;
    FExceptionLogSeq:     Integer;

    // Events.
    FOnStopped: TSessionStoppedEvent;
    FOnExited:  TSessionExitedEvent;
    FOnOutput:  TSessionOutputEvent;
    // The failure PumpGuarded reported last: one that recurs on every turn of
    // the front end's loop is said once, not a hundred times a second.
    FLastPumpFailure: string;
    // The index failures of symbol readers already told to the user (a reader's
    // background index thread that raised): each is said once.
    FReportedIndexFailures: TList<string>;
    FLastIndexFailureCheck: UInt64;
    FOnDllLoadedHook:           TSessionDllLoadedEvent;
    FOnModuleSymbolsLoadedHook: TSessionModuleSymbolsEvent;
    FOnBreakpointChanged:       TSessionBpChangedEvent;
    // Set once the breakpoints placed before the process existed have been
    // re-evaluated against its memory (HandleDllLoaded).
    FInitialBindabilityChecked: Boolean;
    FOnDataBpRemoved:           TSessionDataBpRemovedEvent;
    FOnSymbolsArrived:          TNotifyEvent;
    FOnSymbolWaitChanged:       TNotifyEvent;

    function  Readers: TDelphiValueReader;
    procedure SetMaxStringLength(Value: Integer);
    procedure SetState(NewState: TDebugSessionState);
    // Shared body of StepOver / StepInto / StepOut: posts the command, or
    // routes to the run-to-handler path at an exception stop.
    function  PostSourceStep(Kind: TCommandKind; ThreadId: DWORD;
                out RefusalReason: string): Boolean;
    function  BuildAndWireDebugger(PreferredBase: UInt64): Boolean;
    procedure ApplyPendingBreakpoints;
    // Resolves a data-breakpoint expression to a live VA: a literal address
    // ("$hex" / "0xhex" / a plain decimal), else a global/unit variable via the
    // same resolution the evaluator uses. Distinguishes "no such symbol" from
    // "that IS a symbol, but a LOCAL" (RejectReason names which, so the caller
    // is told WHY rather than just that it failed) -- KnownLocal is set only in
    // the second case. ModuleName/Rva are populated when Addr falls inside a
    // module GetModules currently knows about; '' / 0 otherwise.
    function  ResolveDataBpAddress(const Expression: string; out Addr: UInt64;
                out ModuleName: string; out Rva: UInt64; out KnownLocal: Boolean;
                out RejectReason: string): Boolean;
    // Resolves and arms ONE spec via IDebugTarget.ApplyDataBreakpointCommand,
    // filling in every field of the returned record including the failure
    // case (Verified=False, Message=why).
    function  ArmOneDataBreakpoint(const Spec: TDataBpSpec): TSessionDataBreakpoint;
    // "expression: old -> new (thread N)" from the engine's last watchpoint
    // hit. Shared by HandleTargetStopped (the OnStopped event) and Snapshot
    // (a later poll) so the two never disagree.
    function  BuildDataBreakpointDescription: string;
    // Is the frame a dbsLocal watchpoint was scoped to still on its thread's
    // stack? Answerable only AT A STOP, which is why staleness is detected at a
    // stop and nowhere else.
    function  FrameStillLive(const Frame: TDataBpFrameScope): Boolean;
    // Whose frame Addr lies in.
    function  FindStackOwner(Addr: UInt64; FirstTid: Cardinal; out Owner: TStackFrame;
                out Tid: Cardinal): TStackOwnership;
    function  ParameterOfFrameHolds(const Frame: TStackFrame; Addr: UInt64): Boolean;
    // Called at every stop, before the stop is reported. Removes (and clears the
    // hardware slot of) every frame-scoped watchpoint whose frame is gone, and
    // fires OnDataBreakpointRemoved for each. Runs only when a frame-scoped
    // watchpoint exists, so an ordinary stop costs nothing.
    procedure PruneStaleDataBreakpoints;
    // Byte width to watch for a resolved local/global, from its declared type.
    // 0 = could not be established at one of the four hardware widths, which is
    // a REFUSAL (never a rounded guess -- the hardware ignores the low address
    // bits, so a wrong width watches a neighbouring cell).
    function  WatchWidthForType(const TypeHint: string; TypeKind: Byte): Integer;
    // Byte width of a type whose size the language fixes (0 = not one of them).
    // Shared by the watchpoint width and the memory extent so the two cannot
    // drift apart, and consulted BEFORE the type table: a per-unit type id that
    // mis-resolves gives a size that is wrong without looking wrong.
    function  NamedTypeByteSize(const TypeName: string; PtrSize: Integer): Integer;
    // Where a value's BYTES live when they are not in the variable's own slot.
    // Delphi's reference types -- string, dynamic array, class instance,
    // interface -- store one pointer and keep the payload elsewhere, so the
    // slot's bytes are the pointer and nothing a user wants to look at. Returns
    // the payload address for those, and 0 for a value type (an Integer, a
    // record, a static array), whose own storage already IS its bytes.
    // Fills TSessionVariable.DataAddress / TSessionEvalResult.DataAddress.
    // Refuses (0) anything that is not a plausible, readable target address, so
    // a frontend never opens a memory view on a nil or a small ordinal that
    // happens to sit in a pointer-typed slot.
    function  PayloadAddress(TypeKind: Byte; const TypeHint: string; RawValue: UInt64): UInt64;
    // How many bytes the value occupies, measured where it can be measured and
    // 0 where it cannot. Fills TSessionVariable.ValueSize, which a memory view
    // draws as the variable's formal extent -- so an unjustified number here
    // would draw a neighbour's bytes as part of this variable. Handle is the
    // expansion the value already carries, if any: a dynamic array's element
    // size and count were established when it was minted.
    function  ValueByteSize(TypeKind: Byte; const TypeHint: string;
                Address, DataAddress: UInt64; Handle: TVarHandle): UInt64;
    // Widest of the four hardware widths (capped at Preferred) that Addr is
    // naturally aligned to. Used ONLY when the caller did not name a width: a
    // width the caller DID name is honoured strictly, and a misaligned one is
    // refused rather than quietly narrowed. Without this, watching the byte just
    // past the end of an array -- an odd address, more often than not -- was
    // refused for "not aligned to 8 bytes", which is the exact case the feature
    // exists for.
    function  WidthFittingAddress(Addr: UInt64; Preferred: Integer): Integer;
    // True when Expr is a single identifier and therefore names a SYMBOL whose
    // storage is the watch target. Anything else is an expression, and the two
    // are resolved differently -- see AddressExpressionFor.
    function  IsBareIdentifier(const Expr: string): Boolean;
    // The expression whose VALUE is the address to watch:
    //
    //   `@Arr[High(Arr)]`  -> itself      (a leading @ already names an address)
    //   `Arr[High(Arr)]`   -> `@(...)`    (watch that element's own storage)
    //
    // so a user who writes the address gets the address, and a user who writes
    // the thing gets the thing's storage. A bare identifier never reaches here.
    function  AddressExpressionFor(const Expr: string): string;
    // Evaluate an address-valued expression in a frame, with target calls
    // disabled: an address to watch must not be produced by running code in the
    // debuggee. False with a reason that names the expression.
    function  TryEvaluateAddress(const Expr: string; FrameIndex: Integer;
                ThreadId: Cardinal; out Addr: UInt64; out ErrMsg: string): Boolean;
    // Free + recreate-empty the symbol infrastructure so its memory-mapped files
    // (target .exe TD32 section, .rsm, BPL .dcp) are released on terminate/detach.
    procedure ReleaseSymbolProviders;
    function  ResolveEffectiveStop(const SourceFile: string; SourceLine: Integer;
                out EffFile: string; out EffLine: Integer): Boolean;
    // The single place the reported-frame cache is replaced. The cache, the
    // thread it belongs to and the DEFAULT frame index are one fact in three
    // fields, and every path that re-walks the stack must leave all three
    // agreeing -- an out-of-date default indexes a frame from a previous walk.
    procedure SetLastFrames(const Frames: TArray<TStackFrame>; Tid: Cardinal);
    // Which frame locals / evaluate resolve against when the client selected
    // none. 0 for an ordinary stop: the stopped RIP IS the frame of interest.
    // At an EXCEPTION stop it is the first frame that has a source file --
    // the stopped RIP is then inside whatever raised or faulted (RTL raise
    // plumbing, or OS code that took the fault), which has no user locals,
    // while the frame that does is further down the same stack.
    function  DefaultFrameIndexFor(const Frames: TArray<TStackFrame>): Integer;
    // True only when the current stop is an exception stop AND that exception
    // was a Delphi `raise`. Gates the raise-plumbing trim: above a raise the
    // leading frames are RTL plumbing by construction, above a hardware fault
    // the top frame IS the fault and must survive.
    function  StoppedOnDelphiRaise: Boolean;
    // Points the engine at FLastFrames[FDefaultFrameIndex] without marking a
    // selection, so a later explicit SelectFrame still wins. False when the
    // default frame cannot carry locals (no frame pointer) -- the caller then
    // leaves the engine on the raw stopped context rather than guessing.
    function  ApplyDefaultFrame: Boolean;
    function  FrameToSession(const F: TStackFrame; Index: Integer): TSessionFrame;
    function  LocalToSession(const LV: TLocalValue): TSessionVariable;
    // Closure body support (increment B1b): when stopped inside an anonymous method
    // (`...$ActRec.$0$Body`), the captured variables are FIELDS of the hidden Self
    // ($ActRec) object, not stack locals -- and no provider carries the anon proc's
    // stack locals. Surface the captured vars by locating Self in the frame and
    // reading its debug-info fields.
    function  IsAnonBodyFunc(const Fn: string): Boolean;
    // A bare identifier, so the closure-capture fallback in EvaluateForFrame is
    // only tried for names a captured variable could have.
    function  IsPlainIdentifier(const S: string): Boolean;
    // Finds the closure Self ($ActRec object) for the stopped frame by scanning the
    // param registers + RBP/RSP-relative slots for a VMT-valid object whose class is
    // an $ActRec activation record with debug-info members. False when not found.
    function  TryFindClosureSelf(out SelfAddr: UInt64; out ClassName: string): Boolean;
    procedure AppendClosureCapturedLocals(var Locals: TArray<TSessionVariable>);
    procedure AppendFrameArguments(var Frames: TArray<TSessionFrame>);
    function  DeclaredSignatureOf(const F: TSessionFrame): string;
    function  ParametersWithoutARecord(const F: TSessionFrame;
                const Recorded, Others: TArray<TLocalValue>): TArray<string>;
    procedure RestoreFrameSelection;
    procedure AppendBareHandlerException(var Vars: TArray<TSessionVariable>);
    // Surface the anon method's own declared parameters (arg1..argN) from the
    // decoded signature + Win64 ABI home slots (no provider carries their slots).
    procedure AppendAnonMethodParams(var Locals: TArray<TSessionVariable>;
                const FnName, CloClass: string);
    function  FormatExprValue(const E: TExprValue): string;
    // A record is shown by its address and type, not by its first bytes.
    function  IsRecordInMemory(const LV: TLocalValue): Boolean;
    function  RecordText(const LV: TLocalValue): string;
    // setVariable shared encode+write: dispatch ValueStr to the byte encoders
    // (enum-by-name / enum-ordinal / primitive, each at the type's TRUE width)
    // or the string-allocation path, then write into the debuggee at TargetAddr.
    // False + ErrMsg on any failure; the caller surfaces ErrMsg verbatim.
    function  EncodeAndWriteValue(TargetAddr: UInt64;
                const TypeHint, ValueStr: string; out ErrMsg: string): Boolean;

    // Nested expansion lives in FExpander (VariableExpander); GetChildren and
    // LocalToSession delegate to it. SyncExpander pushes current deps into it.
    procedure SyncExpander;

    // Breakpoint condition/hit/logpoint eval lives in FBpEval (BreakpointEval).

    // Engine callbacks (match the IDebugTarget callback signatures).
    procedure HandleTargetStopped(Reason: TStopReason; const SourceFile: string;
                SourceLine: Integer);
    procedure HandleTargetExited(ExitCode: Integer);
    procedure HandleTargetOutput(const Text: string);
    procedure HandleEngineNotice(const Text: string);
    procedure HandleExceptionLogged(const Entry: TLoggedException);
    function  HandleBpHit(const BP: TBreakpointRec): Boolean;
    procedure HandleDllLoaded(const Name, Path: string; Base, ImageSize: UInt64);
    procedure HandleDllUnloaded(const Name: string; Base: UInt64);

    // Fired by FLoader when a runtime module's symbols (its TD32 line table) load,
    // so breakpoints set before the module was present can re-post and bind.
    procedure HandleModuleSymbolsLoaded(Module: TModuleSymbols);
    // Default sink for the loader's user-facing console messages (symbol-load
    // notices, "no debug info" diagnostic, stale-file warnings). Routes them into
    // the session's debugger-output buffer + OnSessionOutput so a frontend that
    // does NOT override FLoader.OnConsole (the MCP server) still surfaces them via
    // get_debugger_output. The DAP frontend overrides OnConsole with its own sink.
    procedure HandleLoaderConsole(const Msg: string);
    function  HaveBreakpoints: Boolean;
    function  ModuleOwnsPendingBreakpoint(Module: TModuleSymbols): Boolean;
    // Re-evaluate the verified state of every stored spec's line; update the stored
    // breakpoint record (what ListBreakpoints reports) and fire OnBreakpointChanged
    // for each line that flipped to verified.
    procedure NotifyBreakpointFlips;
    procedure StoreVerifiedState(const BpId: string; Verified: Boolean);
    // True when the line resolves and the engine will refuse to plant at EVERY
    // address it would use for it. False when that cannot be established yet
    // (no process, module not mapped).
    function  SourceLineLandsOnlyOnData(const SourceFile: string; Line: Integer): Boolean;
    // The engine's own decision for one address (TWinDebugger.
    // SourcePlantIsRefused), asked from this side: the analysis when it has a
    // verdict, the zero-byte test when it has none.
    function  SourcePlantWouldBeRefused(VA: UInt64): Boolean;
    // The verified state of a source line: it resolves, and not only to data.
    function  SourceLineIsBindable(const SourceFile: string; Line: Integer): Boolean;
    // What the code analysis reads the target through, and how it finds the
    // module an address is in.
    function  ReadCodeForAnalysis(VA: UInt64; Buf: Pointer; Size: Integer): Integer;
    function  LookupModuleForAnalysis(VA: UInt64; out Info: TLiveModuleInfo): Boolean;
    // The two questions the engine asks about a source breakpoint.
    function  HandleJudgePlant(VA: UInt64; out Reason: string): TPlantVerdict;
    function  HandlePlantCopies(VA: UInt64): TArray<UInt64>;
    // A module that was not relocated at its load event reached its entry
    // point: its breakpoints are judged again, with the analysis this time.
    procedure HandleModuleRelocated(Base: UInt64);
    // The prefetcher's readers were registered for a module: what the analysis
    // concluded from its previous provider set is dropped.
    procedure HandleProvidersPublished(Module: TModuleSymbols);
    // While stopped: a module the analysis had to decline (image not relocated,
    // a provider still indexing) can be analysed now -> judge the breakpoints
    // again. Paced, because the pump calls it on every turn.
    procedure RejudgeBreakpointsOfModulesThatBecameReady;
    // Line probes: the engine behind the requests (nil without a process), a
    // loaded module by name with its debug information loaded, and the three
    // moments the session hands the requests a chance to be armed. Nothing a
    // request raises leaves these: they run inside the engine's event loop.
    function  LineProbeEngine: ICodePatchTarget;
    function  LookupModuleForLineProbes(const ModuleName: string; out Base: UInt64): Boolean;
    procedure ArmLineProbesAtModuleLoad(const ModuleName: string);
    procedure ArmLineProbesAtEntryPoint(Base: UInt64);
    procedure RetryWaitingLineProbes;
    // Paced, from Pump: tells the user, once per reader, that the background
    // index of one of its symbol files could not be built.
    procedure ReportBackgroundIndexFailures;
    procedure KeepLineProbeResults;
    // The profiler's view of a loaded module, by name and load address (0: the
    // mapping of that name loaded last); with LoadSymbols its debug information
    // is loaded synchronously first (as for line probes).
    function  FindModuleForProfiler(const ModuleName: string; Base: UInt64; LoadSymbols: Boolean;
                out Module: TSessionModule): Boolean;
    // What the profiler has to know about the process, told before it exists;
    // and the collection a launch or attach asks for, started then, so that
    // the first instruction of the process is already measured.
    procedure TellProfilerAboutTheProcess(const ProgramArgs, SourceRoot: string;
                const ExtraSourcePaths: TArray<string>);
    procedure StartProfileOfTheLaunch(const Spec: TProfileSpec);
    procedure EndProfileRunAtItsDeadline;
    // The engine is gone (detach or kill): a running collection ends.
    procedure EndProfileWithTheEngine(Detached: Boolean);
    // Address breakpoints (docs/DISASSEMBLY_PLAN.md increment 5). Identity is
    // (ModuleName, Rva), resolved from the caller's absolute address at SET
    // time against GetModules -- never a bare VA, which is meaningless across
    // a relaunch or an ASLR-rebased package.
    function  ResolveModuleForAddress(Address: UInt64;
                out ModuleName: string; out ModuleBase: UInt64): Boolean;
    // Translates a FRIENDLY module name (as stored in TSessionBreakpoint.ModuleName
    // and reported to a caller -- the exe's own lowercase filename for the main
    // module) into the identity the ENGINE expects on TAddrBpSpec.ModuleName: ''
    // for the main exe, matching TWinDebugger's own convention (FDllBases only
    // ever holds runtime-loaded DLL/BPL entries, never the main exe -- exactly
    // like FImageBase is consulted separately from FDllBases everywhere else in
    // the engine). Anything else (a real DLL/BPL name) passes through unchanged.
    function  EngineModuleNameFor(const FriendlyModuleName: string): string;
    function  HaveAddressBreakpoints: Boolean;
    // Re-derives Verified/Address/Message for every stored address breakpoint
    // against the CURRENT module table, then reposts each affected module's
    // whole address-breakpoint set to the engine (which drops/replants
    // depending on whether that module is loaded right now). ExtraModule, when
    // non-empty, forces an explicit clear command for a module that no longer
    // owns ANY address breakpoint (a removal can empty a module's set
    // entirely, in which case it would not otherwise appear in this sweep).
    procedure RepostAddressBreakpoints(const ExtraModule: string = '');
    procedure ApplyModuleConfig(Module: TModuleSymbols; const AName, APath: string);
    // Registers everything the symbol prefetcher finished, and reposts
    // breakpoints once if anything arrived. No-op unless stopped.
    procedure PublishPrefetchedSymbols;
    // The part of it that serves a step waiting for symbols: registers what the
    // prefetcher finished once the module the step stands in is among it. True
    // when something was registered.
    function  PublishForAWaitingStep: Boolean;
    procedure HandleSymbolWaitChanged;
    // Guarded exception-filter/rule passthrough. No-op when FiltersSet=False and
    // Rules is empty, so a default config reproduces today's behaviour exactly.
    procedure ApplyExceptionConfig(FiltersSet: Boolean; Filters: TExceptionFilters;
                const DelphiFilter: string; const Rules: TArray<TExceptionRule>);
    // holdThreadsAtBreakpoints false turns the engine's hold off; the default
    // leaves it on.
    procedure ApplyBreakpointThreadHold(HoldOff: Boolean);
  public
    constructor Create;
    destructor Destroy; override;

    // Lifecycle.
    function  Launch(const Opts: TLaunchOptions): Boolean;
    function  Attach(Pid: Cardinal; KillOnDetach: Boolean;
                const Opts: TAttachOptions): Boolean;
    /// <summary>Ends the session and leaves the process running, whether it
    /// was launched or attached to (dsDetached).</summary>
    procedure Detach;
    /// <summary>Ends the session: a launched process is terminated, an
    /// attached one as its attach's KillOnDetach says (dsTerminated).</summary>
    /// <param name="EndAnAttachedProcessToo">True: an attached process is
    /// terminated as well, whatever its attach said.</param>
    procedure Terminate(EndAnAttachedProcessToo: Boolean = False);
    /// <summary>The usual end: detach from a process attached without
    /// KillOnDetach, terminate any other.</summary>
    procedure StopDebugging;
    procedure Pump;        // process one debug event; must run on the launch thread
    /// <summary>Pump for a front end's main loop. An exception that escapes the
    /// pump is reported as a debugger notice (once for as long as it stays the
    /// same) and logged, instead of ending the caller's loop and with it the
    /// adapter or the MCP server. Must run on the launch thread, like
    /// Pump.</summary>
    /// <returns>False when the pump raised, True otherwise.</returns>
    function  PumpGuarded: Boolean;

    // State.
    function  State: TDebugSessionState;
    function  HasExited: Boolean;
    function  StopGeneration: UInt64;
    // OS process id of the live debuggee (0 when there is none / after teardown).
    function  DebuggeeProcessId: Cardinal;

    // Control (return immediately; the resulting stop arrives via Pump).
    // NB: named ContinueExecution, not Continue -- a method named Continue would
    // shadow the loop-control keyword inside this class's own methods (a bare
    // `Continue;` in any loop here would silently CALL it and resume the target).
    procedure ContinueExecution;
    // ThreadId selects the thread to step (0 = the currently-stopped thread).
    // While the step runs, every other thread is frozen so only this one
    // advances (per-thread stepping); run control afterwards targets it.
    //
    // Two shapes, and the difference is only in how a refusal is delivered.
    // A source-level step never refuses at an ORDINARY stop -- but at a
    // first-chance EXCEPTION stop all three mean "run to the handler that
    // receives this exception", and that can refuse (see
    // IDebugTarget.StepToExceptionHandler). The `out RefusalReason` overloads
    // report it; the parameterless ones discard it and are the long-standing
    // fire-and-forget form.
    function  StepOver(ThreadId: DWORD; out RefusalReason: string): Boolean; overload;
    function  StepInto(ThreadId: DWORD; out RefusalReason: string): Boolean; overload;
    function  StepOut (ThreadId: DWORD; out RefusalReason: string): Boolean; overload;
    procedure StepOver(ThreadId: DWORD = 0); overload;
    procedure StepInto(ThreadId: DWORD = 0); overload;
    procedure StepOut (ThreadId: DWORD = 0); overload;
    // True while the debuggee is stopped on an exception it has not been
    // allowed to deliver yet. At such a stop the three steps above route to the
    // run-to-handler path instead of their usual line-based behaviour.
    function  StoppedOnUndeliveredException: Boolean;
    // Why the last step abandoned itself, or '' when it completed normally.
    function  LastStepNote: string;
    // One MACHINE INSTRUCTION rather than one source line
    // (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 1). Unlike the three above it can
    // REFUSE -- there is no line table to fall back on in the code this exists
    // for, so an instruction whose length cannot be decoded, or a frame whose
    // return address cannot be proven, is answered with False and a reason
    // rather than with a step to somewhere plausible. False leaves the session
    // stopped exactly where it was.
    function  StepInstruction(Kind: TInstructionStepKind; ThreadId: DWORD;
                out RefusalReason: string): Boolean;
    procedure Pause;
    // The step-isolation deadlock detector, switched at session time (the
    // "Toggle Auto-Release of Frozen Threads" command / the
    // set_step_isolation_release tool). Needs a live engine; before launch it
    // is a no-op and the state reports the defaults.
    procedure SetStepIsolationAutoRelease(Enabled: Boolean; ReleaseMs: Integer = 0);
    function  GetStepIsolationState: TStepIsolationState;

    // Breakpoints.
    function  SetBreakpoints(const SourceFile: string;
                const Specs: TArray<TBpLineSpec>): TArray<TSessionBreakpoint>;
    // Adds ONE line's breakpoint, or replaces the one already on that line, and
    // keeps the file's other lines. SetBreakpoints replaces the whole file's set
    // (the DAP contract); a caller that adds breakpoints one at a time needs this.
    // Like any set for the file, it restarts the hit counts of its other lines.
    function  SetBreakpoint(const SourceFile: string;
                const Spec: TBpLineSpec): TSessionBreakpoint;
    function  ListBreakpoints: TArray<TSessionBreakpoint>;
    procedure RemoveAllBreakpoints;
    // Re-post every stored spec to the engine and fire OnBreakpointChanged for any
    // line that just flipped to verified. Public so an out-of-band symbol load (the
    // DAP background loader registering providers directly) can drive rebind and the
    // single gutter re-colour path without duplicating the flip detection.
    procedure RepostBreakpoints;

    // Breakpoint at an ABSOLUTE ADDRESS rather than a source line
    // (docs/DISASSEMBLY_PLAN.md increment 5) -- what makes a disassembly view
    // actionable. The address is resolved to (ModuleName, Rva) against the
    // CURRENT module table (GetModules) at set time and that pair, not the
    // bare VA, is the breakpoint's identity: it re-resolves to a fresh VA
    // whenever the named module (re)loads, exactly like a source breakpoint's
    // deferred binding. An address inside a module that is NOT currently
    // loaded cannot be attributed to anything -- refused with Verified=False
    // and Message set, never planted at a VA that may belong to something
    // else once a module maps there. Conditions/hit-counts/logpoints reuse
    // the same per-breakpoint machinery source breakpoints already use.
    // Idempotent: setting the same (module, rva) again replaces the prior
    // entry rather than duplicating it. Appears in ListBreakpoints alongside
    // source breakpoints, Kind=bkAddress.
    function  SetAddressBreakpoint(Address: UInt64;
                const Condition, HitCondition, LogMessage: string): TSessionBreakpoint;
    // Removes one address breakpoint by its Id (as returned by
    // SetAddressBreakpoint / ListBreakpoints). False when no bkAddress entry
    // has that Id.
    function  RemoveAddressBreakpoint(const Id: string): Boolean;

    // The safe-getter policy's user file (SafeCallPolicy.pas): what the
    // frontend's "always evaluate this property" / "never" actions write.
    // Key spelling comes from TSessionVariable.SafelistKey, so the row and the
    // archive cannot disagree. Reload also drops every cached verdict, which
    // is what makes an external hand-edit take effect without a relaunch.
    procedure SafelistAdd(const Key: string; Deny: Boolean);
    procedure SafelistRemove(const Key: string);
    procedure SafelistReload;
    // The safelist key for a property EXPRESSION (`Application.ComponentCount`),
    // built the same way the expansion builds it: evaluate the owner, take its
    // runtime class, join `class.property`. VS Code does not propagate a
    // variable's custom fields into a context-menu command, only standard ones
    // like evaluateName -- so the frontend cannot pass the key the row carried
    // and must pass the expression instead. '' when it does not name a
    // getter-backed property (nothing to permit).
    function  SafelistKeyForExpression(const Expr: string): string;

    // Data breakpoints (watchpoints; increment 4 of docs/DATA_BREAKPOINTS_PLAN.md).
    // Mirrors the source-breakpoint API's shape, but SetDataBreakpoints
    // replaces the WHOLE set on every call (no per-file grouping exists for an
    // address), matching DAP's own setDataBreakpoints semantics. Only callable
    // while State = dsStopped: arming reads/writes live thread contexts, which
    // are only stable at a stop (the same reason DAP's own dataBreakpointInfo /
    // setDataBreakpoints only make sense there). Each spec is resolved and
    // armed independently and reports its OWN Verified/Message -- one bad
    // expression does not fail the others.
    function  SetDataBreakpoints(const Specs: TArray<TDataBpSpec>): TArray<TSessionDataBreakpoint>;
    function  ListDataBreakpoints: TArray<TSessionDataBreakpoint>;
    procedure RemoveAllDataBreakpoints;
    // Can this variable be watched, and at what address/width? The neutral
    // engine behind DAP's dataBreakpointInfo request (increment 6).
    //
    // Name is resolved in frame FrameIndex of thread ThreadId (0 = the stopped
    // thread) exactly as the locals view resolves it, then as a global, then as
    // a literal address. A LOCAL comes back Kind=dbsLocal with Frame filled in:
    // its address is only valid while that frame lives, and the caller must
    // hand Frame back in the spec so the session can retire the watchpoint the
    // moment the frame is gone.
    //
    // Everything that cannot be justified is REFUSED with a Reason: a
    // register-allocated local (no address at all), a type whose width is not
    // 1/2/4/8, a misaligned address, an unknown name. Never a rounded guess.
    // Resolve a watch target. Name is a bare symbol (local or global, whose
    // STORAGE is watched), a literal address, or an expression -- `Arr[High(Arr)]`
    // watches that element, `@Arr[High(Arr)]` watches the address it yields, and
    // pointer arithmetic reaches the bytes on either side of a buffer, which is
    // what a "who is corrupting my array" hunt actually needs.
    //
    // AsAddress makes the expression an ADDRESS unconditionally (DAP's
    // `dataBreakpointInfo.asAddress`, which is how VS Code's "Add data
    // breakpoint at address" panel asks). RequestedBytes is the width the caller
    // NAMED: honoured strictly, and refused when the address is not aligned to
    // it. 0 means "choose one", and the choice never refuses -- see
    // WidthFittingAddress.
    function  GetDataBreakpointInfo(const Name: string; FrameIndex: Integer;
                ThreadId: Cardinal = 0; AsAddress: Boolean = False;
                RequestedBytes: Integer = 0): TDataBpTargetInfo;
    /// <summary>The spec for a data breakpoint named by the user, resolved now, in
    /// the frame the target is stopped in.</summary>
    /// <remarks>SetDataBreakpoints resolves Expression again whenever the set
    /// changes, by then in another frame: only a literal and a global mean the same
    /// there. Any other expression is replaced by the address it has now, and a
    /// local named bare is refused.</remarks>
    /// <param name="Expression">What the user wrote.</param>
    /// <param name="SizeBytes">The width to watch: 1, 2, 4 or 8.</param>
    /// <param name="WriteOnly">False: read or write.</param>
    /// <returns>The spec; Refusal is set when it cannot be armed.</returns>
    function  DataBreakpointSpecFor(const Expression: string; SizeBytes: Integer; WriteOnly: Boolean): TDataBpSpec;

    // Introspection (valid only when State = dsStopped).
    function  GetCallStack: TArray<TSessionFrame>; overload;
    // Per-thread call stack (read-only). Delegates to the engine's TID-scoped
    // stack walk; does NOT disturb the stopped thread's cached FLastFrames.
    function  GetCallStack(ThreadId: Cardinal): TArray<TSessionFrame>; overload;
    // Opt-in brute-force sweep of the thread's stack for return addresses, for
    // when the exact walk STOPS in code with no unwind data and the question
    // becomes "which of my routines is underneath this". Separate from
    // GetCallStack on purpose: the results are positions, not a chain.
    function  GetRawStackScan(ThreadId: Cardinal = 0;
                MaxItems: Integer = 0): TArray<TSessionFrame>;
    // Every image mapped in the debuggee, main module first, with its symbol
    // state and the debug-info formats that actually loaded for it. Valid
    // whenever a process exists -- it describes the address space, not a stop.
    function  GetModules: TArray<TSessionModule>;
    function  GetModuleSources: TArray<TSessionModuleSources>;
    function  GetCurrentLocation(out FnName, SrcFile: string;
                out Line: Integer): Boolean;
    function  GetLocals: TArray<TSessionVariable>;
    function  GetVariable(const Name: string): TSessionVariable;
    function  GetChildren(Handle: TVarHandle): TArray<TSessionVariable>;
    function  Evaluate(const Expr: string): TSessionEvalResult;
    // Frame-scoped rich evaluate. Selects FrameIndex (clears after), runs the
    // expression evaluator, then applies the SAME value decoration the DAP
    // evaluate handler used to do inline: derive a class name from the runtime
    // VMT when the static type is missing, render nil-class globals as `nil`,
    // and mint an expansion handle for a class / record / Variant-array result
    // (Expandable + non-zero Handle, valid for the current stop generation).
    // No warm-up and no miss-cache live here -- those stay in the frontend, which
    // re-invokes this on a miss after warming the relevant module providers.
    // ThreadId qualifies FrameIndex (see SelectFrame); 0 = the cached thread.
    // AllowCalls=False forbids running anything in the debuggee: no methods, no
    // property getters, no speculative parameterless invocation. Pass False for
    // a HOVER, where the user rested the mouse and did not ask for an effect.
    // Plain reads still resolve.
    function  EvaluateForFrame(const Expr: string; FrameIndex: Integer;
                ThreadId: Cardinal = 0;
                AllowCalls: Boolean = True): TSessionEvalResult;
    function  GetExceptionDetails: TSessionExceptionInfo;
    function  Snapshot: TCompactSnapshot;

    // Exception break configuration. ParseExceptionFilters maps the wire names
    // ('delphi'/'av'/'all'/'unhandled') to the engine filter set; a frontend uses
    // it to fill TLaunchOptions.ExceptionFilters, or calls SetExceptionFilters to
    // change them on a live session. Returns False if there is no active debuggee.
    class function ParseExceptionFilters(const Names: TArray<string>): TExceptionFilters;
    function  SetExceptionFilters(const Names: TArray<string>;
                const DelphiClasses: string): Boolean;
    // Replace the engine's exception-rule table on a live session (unlike the
    // launch/attach path, an empty table is applied too: it clears the rules).
    // Returns False if there is no active debuggee.
    function  SetExceptionRules(const Rules: TArray<TExceptionRule>): Boolean;

    // Threads.
    function  GetThreads: TArray<TSessionThread>;
    function  GetStoppedThreadId: Cardinal;

    // Frame selection: re-root GetLocals/Evaluate/GetVariable on a caller frame.
    // ClearFrame drops the selection and restores the DEFAULT frame. A selected
    // frame MUST be cleared within the same request cycle -- the engine's active
    // frame is global and is cleared on the next stop, so leaving it set across a
    // resume silently reads the wrong frame's locals.
    //
    // Every index is an EXPLICIT selection, index 0 included, and an explicit
    // selection always beats DefaultFrameIndex: a client that asks for the
    // frame the fault happened in gets THAT frame -- empty locals and all --
    // rather than a helpful substitute it did not ask for. Pass
    // DEFAULT_FRAME_INDEX to mean "no opinion, use the session's default".
    procedure SelectFrame(Index: Integer); overload;
    // Select frame Index OF THREAD ThreadId. A frame index is only meaningful
    // together with its thread, so when ThreadId is not the thread the frame
    // cache belongs to, that thread's stack is walked first. ThreadId = 0 means
    // "whatever the cache already holds" (the plain overload).
    procedure SelectFrame(Index: Integer; ThreadId: Cardinal); overload;
    procedure ClearFrame;
    // Index into the frames GetCallStack last reported that locals / evaluate
    // resolve against when no frame is explicitly selected. Always 0 except at
    // an exception stop; a frontend can use it to show the user WHICH frame it
    // answered for. Valid for the current stop only.
    property  DefaultFrameIndex: Integer read FDefaultFrameIndex;
    // Why the target is stopped. Already carried inside the stop snapshot; also
    // exposed on its own because a caller often needs just this one fact -- e.g.
    // to tell "not stopped on an exception at all" from "stopped on one whose
    // Delphi object does not exist yet".
    property  StopReason: TStopReason read FStopReason;

    // Registers (stopped thread). The NAMES follow the target's bitness: a
    // 32-bit debuggee reports EIP/ESP/EBP/EAX..EDI (4 bytes each) and no
    // R8..R15 at all, because those registers do not exist at that width --
    // listing them, zero, next to a 16-hex EAX told the user something false
    // about the machine being debugged.
    function  GetRegisters: TArray<TRegisterValue>;
    // Both spellings are accepted wherever a register is named, on either
    // bitness, so a caller that learnt "RAX" from a 64-bit session keeps
    // working against a 32-bit one (and vice versa). What is REPORTED is
    // always the name that belongs to the target.
    function  SetRegister(const Name: string; Value: UInt64): Boolean;
    // The register row as it is reported now, found by either spelling.
    // Callers use it to answer a write with what actually landed in the
    // thread context rather than with what was asked for.
    function  TryGetRegister(const Name: string; out Reg: TRegisterValue): Boolean;

    // Write paths (setVariable). Encode ValueStr at the target's TRUE storage
    // width, write it into the debuggee, then re-read for the refreshed display.
    // On success return True with NewValue/NewType set to the refreshed render;
    // on failure return False with NewValue carrying the human-readable error
    // text (NewType then empty) so a frontend can surface it verbatim.
    //   SetLocalVariable  -- a top-frame local resolved via EvaluateName; for a
    //     parameter passed by reference that is the caller's variable.
    //   SetFieldVariable  -- a writable backing field of an exRsmMembers class /
    //     record expansion handle (only those handles expose writable fields).
    function  SetLocalVariable(const Name, ValueStr: string;
                out NewValue, NewType: string): Boolean;
    function  SetFieldVariable(Handle: TVarHandle; const Name, ValueStr: string;
                out NewValue, NewType: string): Boolean;

    // Goto / set-next-statement. GetGotoTargetVA resolves a source file+line to a
    // target VA through the debug-info line table (basename-keyed, full provider
    // chain). SetInstructionPointer moves RIP to that VA (guarded on dsStopped) and
    // invalidates the cached/selected frame state, since the moved RIP makes the
    // last stack walk and any active frame stale.
    function  GetGotoTargetVA(const SourceFile: string; Line: Integer;
                out VA: UInt64): Boolean;
    function  SetInstructionPointer(VA: UInt64): Boolean;

    // Source-path resolution passthrough (search roots configured at Launch/Attach).
    function  ResolveSourcePath(const NameOrPath: string): string;
    // Lazily load the main module's .rsm type info (idempotent, latched).
    procedure EnsureMainRsm;

    // Output.
    function  DrainDebuggeeOutput: TArray<string>;
    function  DrainDebuggerOutput: TArray<string>;
    // The logged-exception entries since the last drain, oldest first. Dropped =
    // how many older entries the bound discarded since the last drain.
    function  DrainExceptionLog(out Dropped: Integer): TArray<TLoggedException>;

    // Read-only access to the shared engines the session owns+frees, so a
    // frontend can drive nested expansion / symbol load / lookups directly.
    property Expander:  TVariableExpander  read FExpander;
    property Loader:    TModuleSymbolLoader read FLoader;
    property DebugInfo: TDebugInfoSet      read FDebugInfo;
    // The engine itself + its lazily-created RTTI reader and value reader, plus the
    // source resolver: read-only so a frontend can keep its introspection handlers
    // driving the single owned engine directly during the ownership-transfer phase.
    property Debugger:       IDebugTarget     read FDebugger;
    /// <summary>Code maps and routine analyses of the loaded modules, built on
    /// demand. Exposed for diagnostics and tests; the session owns it.</summary>
    property CodeAnalysis:   TLiveCodeAnalysis read FCodeAnalysis;
    /// <summary>One-shot probes on line records: requests by module name,
    /// armed on the records the routine analysis confirms, and what they
    /// recorded (LineProbes.pas). To be used on the thread that calls
    /// <c>Pump</c>. The session owns it.</summary>
    property LineProbes:     TLineProbeHost read FLineProbes;
    /// <summary>The profiler of this session: its one collection (coverage),
    /// and the stored sessions a query reads (ProfilerHost.pas). A front end
    /// starts a collection on the live session with <c>StartProfile</c>, or
    /// before the process exists with <c>TLaunchOptions.Profile</c>. To be
    /// used on the thread that calls <c>Pump</c>. The session owns it.</summary>
    property Profiler:       TProfilerHost read FProfiler;
    /// <summary>Starts a collection on the live session: "from now on".</summary>
    /// <param name="Spec">What to collect.</param>
    /// <param name="Error">Why it was refused.</param>
    /// <returns>False when there is no live process, a collection is running
    /// already, or the specification is refused; nothing is armed then.</returns>
    function StartProfile(const Spec: TProfileSpec; out Error: string): Boolean;
    /// <summary>Stops the running collection and writes its results; the
    /// debug session goes on.</summary>
    /// <param name="Error">Why there was nothing to stop.</param>
    function StopProfile(out Error: string): Boolean;
    /// <summary>Launches a program for a collection that runs unattended: the
    /// collection of <c>Opts.Profile</c> is armed with the launch, the program
    /// is NOT stopped at its entry point, and the collection ends when the
    /// program does or when the duration elapses. The one driver behind a
    /// front end's "run and collect": the caller pumps the session and reads
    /// <c>Profiler.Status</c>; nothing here waits.</summary>
    /// <param name="Opts">As for <c>Launch</c>; <c>Profile</c> must ask for a
    /// collection and <c>StopAtEntry</c> is ignored.</param>
    /// <param name="DurationSeconds">After this long the collection is ended
    /// (its probes taken out, its results written). 0: until the program ends.</param>
    /// <param name="KeepRunning">What becomes of the program when the duration
    /// elapses: True leaves it running under the debugger, False ends it.</param>
    /// <returns>True when the program was started.</returns>
    /// <exception cref="Exception">As for <c>Launch</c>, and when no
    /// collection is asked for.</exception>
    function RunProfile(const Opts: TLaunchOptions; DurationSeconds: Integer; KeepRunning: Boolean): Boolean;
    /// <summary>Seconds until the duration of an unattended run elapses.</summary>
    /// <returns>-1 when no run with a duration is in progress.</returns>
    function ProfileRunSecondsLeft: Integer;
    property Rtti:           TDelphiRtti      read FRtti;
    property SourceResolver: TSourceResolver  read FResolver;
    // Lazily create (if the process handle is available) and return the RTTI
    // reader. Idempotent; returns nil only when no process handle exists yet.
    function EnsureRtti: TDelphiRtti;
    // The shared leaf value reader (Variant / string decode / interface recovery),
    // refreshed to the current Debugger/Rtti on each call.
    function GetReaders: TDelphiValueReader;
    // Truncation limit of every string the value reader decodes, in the string's
    // Length units (DelphiValueReaders.DEFAULT_MAX_STRING_LENGTH). A frontend
    // raises it for ONE request that returns a single value and restores it in a
    // finally: lists of values keep the default, or a request would multiply its
    // output by the number of variables.
    property MaxStringLength: Integer read FMaxStringLength write SetMaxStringLength;

    property OnSessionStopped: TSessionStoppedEvent read FOnStopped write FOnStopped;
    property OnSessionExited:  TSessionExitedEvent  read FOnExited  write FOnExited;
    property OnSessionOutput:  TSessionOutputEvent  read FOnOutput  write FOnOutput;
    // Additive module/breakpoint hooks (fired in addition to the session's own
    // handling). A frontend uses these to run its PACKAGEINFO-gated eager probe
    // and re-colour verified breakpoints; unsubscribed = no behaviour change.
    property OnDllLoadedHook: TSessionDllLoadedEvent
      read FOnDllLoadedHook write FOnDllLoadedHook;
    property OnModuleSymbolsLoadedHook: TSessionModuleSymbolsEvent
      read FOnModuleSymbolsLoadedHook write FOnModuleSymbolsLoadedHook;
    property OnBreakpointChanged: TSessionBpChangedEvent
      read FOnBreakpointChanged write FOnBreakpointChanged;
    // Fired when the session retires a data breakpoint by itself (a frame-scoped
    // watchpoint whose frame has exited). Unsubscribed = the watchpoint is still
    // removed, the user simply is not told -- so a frontend that offers
    // frame-scoped watchpoints must subscribe.
    property OnDataBreakpointRemoved: TSessionDataBpRemovedEvent
      read FOnDataBpRemoved write FOnDataBpRemoved;
    /// <summary>The step in flight stands in a module whose symbols are still
    /// being read, and waits for them with the whole program held. The session's
    /// state stays <c>dsRunning</c>: no stop has been reported. <c>Pause</c>
    /// ends the wait and stops there.</summary>
    /// <returns>Which module, and for how long; <c>Waiting</c> is False when no
    /// step waits.</returns>
    function  SymbolWait: TSymbolWaitState;
    /// <summary>Fired when <c>SymbolWait</c> begins and when it ends, on the
    /// thread that pumps. For a front end that says what the step is waiting
    /// for.</summary>
    property OnSymbolWaitChanged: TNotifyEvent read FOnSymbolWaitChanged write FOnSymbolWaitChanged;
    // Fired from Pump, on the dispatch thread, when the background prefetcher has
    // just registered a module's symbol providers WHILE THE TARGET IS STOPPED.
    // Anything the client already rendered from the old provider set (a stack with
    // nameless frames above all) is now improvable, so a frontend uses this to push
    // a refresh -- the DAP sends `invalidated`. Unsubscribed = no behaviour change:
    // the provider-set revision has bumped either way, so the next request
    // recomputes regardless.
    property OnSymbolsArrivedWhileStopped: TNotifyEvent
      read FOnSymbolsArrived write FOnSymbolsArrived;
    // Diagnostic: what the loader knows about a runtime module RIGHT NOW, without
    // triggering any load. Used by the integration tests to assert that a module
    // nobody set a breakpoint in still had its symbols ready at the first stop.
    function ModuleSymbolState(const ModuleName: string): TSymbolAvailability;
  end;

function DescribeStepIsolation(const S: TStepIsolationState): string;

implementation

uses
  System.IOUtils, System.DateUtils, PeSymbolSupport;

const
  // Delphi System.TTypeKind ordinals (as returned by TDebugInfoSet.LookupTypeKind).
  TK_CLASS     = 7;
  TK_INTERFACE = 15;
  TK_RECORD    = 14;
  TK_MRECORD   = 22;

  // Total budget (ms) for background symbol-index waits during ONE interactive
  // stop operation (stop handling + a call-stack / locals / evaluate read). Bounds
  // the cumulative TRsmFile.WaitForIndex cost across every just-loaded module so a
  // form-open that runtime-loads many BPLs cannot freeze the dispatch/pump thread
  // (F14). Correctness-critical waits outside this window (BP binding, module load)
  // are unbounded. Symbols not ready within the budget fill in on the next request.
  INTERACTIVE_WAIT_BUDGET_MS = 3000;

threadvar
  // Nesting depth of TInteractiveWaitGuard on THIS thread. Thread-local for the
  // same reason as TRsmFile.InteractiveDeadlineTicks, which it arms: the budget
  // belongs to the thread servicing the stop. As a process-wide class var, a
  // guard created on any other thread (the symbol prefetcher, a test worker)
  // could see depth 1 and skip arming, or reach depth 0 in its own destructor
  // and DISARM the dispatch thread's F14 protection in the middle of a stop.
  GInteractiveWaitDepth: Integer;

type
  // Reentrant scope guard: while any interactive stop operation is on the stack it
  // arms TRsmFile.InteractiveDeadlineTicks; the OUTERMOST guard on this thread owns
  // the deadline so nested reads share one budget. ARC clears it at scope exit.
  TInteractiveWaitGuard = class(TInterfacedObject)
  public
    constructor Create;
    destructor  Destroy; override;
  end;

constructor TInteractiveWaitGuard.Create;
begin
  inherited;
  if GInteractiveWaitDepth = 0 then
    TRsmFile.InteractiveDeadlineTicks := GetTickCount64 + INTERACTIVE_WAIT_BUDGET_MS;
  Inc(GInteractiveWaitDepth);
end;

destructor TInteractiveWaitGuard.Destroy;
begin
  Dec(GInteractiveWaitDepth);
  if GInteractiveWaitDepth = 0 then
    TRsmFile.InteractiveDeadlineTicks := 0;
  inherited;
end;

// Arm the interactive index-wait budget for the duration of the caller's scope.
// Usage: `var G := InteractiveWait;` at the top of an interactive stop method.
function InteractiveWait: IInterface;
begin
  Result := TInteractiveWaitGuard.Create;
end;

{ TDebugSession }

constructor TDebugSession.Create;
begin
  inherited Create;
  FDebugInfo  := TDebugInfoSet.Create;
  FResolver   := TSourceResolver.Create;
  FMaxStringLength := DEFAULT_MAX_STRING_LENGTH;
  FBreakpoints := TList<TSessionBreakpoint>.Create;
  FPendingBps  := TList<TBpSpec>.Create;
  FBpSpecs     := TDictionary<string, TBpSpec>.Create;
  FBpVerified  := TDictionary<string, Boolean>.Create;
  FCodeAnalysis := TLiveCodeAnalysis.Create(ReadCodeForAnalysis, LookupModuleForAnalysis);
  // The decoder is found the way the engine's own disassembler finds it: next
  // to this executable, else the repository's copy.
  FCodeAnalysis.ZydisDllPath := ResolveZydisDllPathForThisExe;
  FCodeAnalysis.OnLog :=
    procedure(const Text: string)
    begin
      DapLog(Text);
    end;
  FLineProbes := TLineProbeHost.Create(FCodeAnalysis,
    function: ICodePatchTarget
    begin
      Result := LineProbeEngine;
    end,
    LookupModuleForLineProbes);
  FLineProbes.OnLog :=
    procedure(const Text: string)
    begin
      DapLog(Text);
    end;
  var ProfilerEnvironment := Default(TCollectorEnvironment);
  ProfilerEnvironment.LineProbes := FLineProbes;
  ProfilerEnvironment.Analysis   := FCodeAnalysis;
  ProfilerEnvironment.Engine :=
    function: ICodePatchTarget
    begin
      Result := LineProbeEngine;
    end;
  ProfilerEnvironment.FindModule := FindModuleForProfiler;
  ProfilerEnvironment.Modules :=
    function: TArray<TSessionModule>
    begin
      Result := GetModules;
    end;
  ProfilerEnvironment.Log :=
    procedure(const Text: string)
    begin
      DapLog(Text);
    end;
  FProfiler := TProfilerHost.Create(ProfilerEnvironment);
  FDataBreakpoints := TList<TSessionDataBreakpoint>.Create;
  FDebuggeeOutput := TList<string>.Create;
  FDebuggerOutput := TList<string>.Create;
  FReportedIndexFailures := TList<string>.Create;
  FExceptionLog   := TList<TLoggedException>.Create;
  FExpander    := TVariableExpander.Create;
  FBpEval      := TBpEvaluator.Create;
  FAnnouncedBadConditions := TDictionary<string, Boolean>.Create;
  // The safe-getter policy: user dir (env-overridable, which is how the tests
  // keep their hands off the real user file) + the adapter's own directory for
  // the shipped archives. Source dirs arrive at Launch/Attach.
  FSafePolicy  := TSafeCallPolicy.Create(DefaultSafelistUserDir,
                    ExtractFilePath(ParamStr(0)));
  FRsmDisabled := GetEnvironmentVariable('NO_RSM') = '1';
  FLoader      := TModuleSymbolLoader.Create;
  FLoader.DebugInfo       := FDebugInfo;
  FLoader.IsRsmDisabled   := FRsmDisabled;
  FLoader.OnSymbolsLoaded  := HandleModuleSymbolsLoaded;
  FLoader.OnProvidersPublished := HandleProvidersPublished;
  FLoader.OnConsole        := HandleLoaderConsole;
  // ShouldRetryModule / RequiresFor stay nil (no launch-config retry, no
  // PACKAGEINFO requires) -- the neutral core is single-module oriented.
  FState := dsNone;
end;

destructor TDebugSession.Destroy;
begin
  // A session going away still OWNS whatever it started. Dropping the engine
  // reference without saying so left a launched debuggee running with nobody
  // able to control it any more: during a suite run hundreds piled up, alive
  // until the runner exited and Windows collected them, loading the machine
  // enough to make timing-sensitive behaviour (the symbol-index warm-up) worse.
  //
  // StopDebugging already encodes the ownership rule -- terminate what we
  // launched, DETACH from what we attached to -- so an attached process we were
  // asked to leave running is still left running.
  if FDebugger <> nil then
    try
      StopDebugging;
    except
      // Teardown must not raise out of a destructor; the engine may already be
      // gone (target exited, adapter shutting down).
      on E: Exception do
        DapLog('TDebugSession.Destroy: StopDebugging raised ' + E.ClassName +
               ': ' + E.Message);
    end;
  FDebugger := nil;  // release the IDebugTarget refcount (engine teardown)
  FreeAndNil(FProfiler);     // before the line probes and the analysis it drives
  FreeAndNil(FLineProbes);   // before the analysis it asks
  FreeAndNil(FCodeAnalysis);
  FReaders.Free;
  FRtti.Free;
  FExpander.Free;        // frees only its handle table; reader refs not owned
  FBpEval.Free;          // owns nothing; reader/rtti refs not owned
  FAnnouncedBadConditions.Free;
  FSafePolicy.Free;
  FExceptionLog.Free;
  FDebuggerOutput.Free;
  FReportedIndexFailures.Free;
  FDebuggeeOutput.Free;
  FLoader.Free;          // removes its module providers from FDebugInfo, frees
                         // the registry; main readers released below via ARC
  FDataBreakpoints.Free;
  FBpVerified.Free;
  FBpSpecs.Free;
  FPendingBps.Free;
  FBreakpoints.Free;
  FResolver.Free;
  FDebugInfo.Free;       // releases provider refs; readers auto-destroy (ARC)
  inherited;
end;

procedure TDebugSession.ReleaseSymbolProviders;
begin
  // The symbol readers memory-map their files (the target .exe's TD32 `.debug`
  // section, the .rsm, each BPL's .dcp). Left alive after teardown they keep the
  // .exe LOCKED (blocking a rebuild) and hold a lot of RAM until the next launch.
  // Free them here and recreate empty infrastructure so the session object stays
  // valid (destructor + a later relaunch both work; every read is gated on
  // dsStopped, so nothing touches these between now and the next launch). F17.
  FExpander.Reset;             // drop cached expansion handles into the old readers
  FCodeAnalysis.Clear;         // maps and verdicts of a process that is gone
  FreeAndNil(FReaders);        // holds a now-stale FDebugInfo ref
  FreeAndNil(FRtti);           // the process handle is dead after teardown
  // Preserve the loader's frontend-configured hooks across the recreate. The DAP
  // sets ModuleClass (enriched TDllModule) / ShouldRetryModule / RequiresFor /
  // OnLog / OnConsole ONCE at construction; without carrying them over, a relaunch
  // on the same session would silently lose the enriched module class + PACKAGEINFO
  // uses-graph + log sinks (multi-BPL binding + console notices would break).
  // Explicit types: a method-pointer property read with `var x := ...` inference
  // would be treated as an auto-invocation of the pointer (E2035), not a capture.
  var SavedModuleClass: TModuleSymbolsClass     := FLoader.ModuleClass;
  var SavedShouldRetry: TModuleRetryPredicate   := FLoader.ShouldRetryModule;
  var SavedRequiresFor: TModuleRequiresSupplier := FLoader.RequiresFor;
  var SavedOnLog:       TModuleLoaderLog        := FLoader.OnLog;
  var SavedOnConsole:   TModuleLoaderLog        := FLoader.OnConsole;
  FLoader.Free;                // removes its module providers from FDebugInfo, frees registry
  FDebugInfo.Free;             // releases provider refs -> main readers unmap files (ARC)
  SetLength(FLastFrames, 0);
  FLastFramesTid := 0;

  FDebugInfo := TDebugInfoSet.Create;
  FLoader    := TModuleSymbolLoader.Create;
  FLoader.DebugInfo       := FDebugInfo;
  FLoader.IsRsmDisabled   := FRsmDisabled;
  FLoader.OnSymbolsLoaded := HandleModuleSymbolsLoaded;
  FLoader.OnProvidersPublished := HandleProvidersPublished;
  FLoader.OnConsole       := HandleLoaderConsole;
  // Reapply the frontend hooks captured above (nil for the neutral core / MCP).
  if SavedModuleClass <> nil then FLoader.ModuleClass := SavedModuleClass;
  if Assigned(SavedShouldRetry) then FLoader.ShouldRetryModule := SavedShouldRetry;
  if Assigned(SavedRequiresFor) then FLoader.RequiresFor := SavedRequiresFor;
  if Assigned(SavedOnLog) then FLoader.OnLog := SavedOnLog;
  if Assigned(SavedOnConsole) then FLoader.OnConsole := SavedOnConsole;
end;

function TDebugSession.Readers: TDelphiValueReader;
begin
  if FReaders = nil then
    FReaders := TDelphiValueReader.Create(FDebugInfo, FDebugger, FRtti)
  else begin
    FReaders.Debugger := FDebugger;
    FReaders.Rtti     := FRtti;
  end;
  FReaders.MaxStringLength := FMaxStringLength;
  Result := FReaders;
end;

procedure TDebugSession.SetMaxStringLength(Value: Integer);
begin
  FMaxStringLength := Value;
  if FReaders <> nil then
    FReaders.MaxStringLength := Value;
end;

function TDebugSession.EnsureRtti: TDelphiRtti;
begin
  if (FRtti = nil) and (FDebugger <> nil) and (FDebugger.ProcessHandle <> 0) then begin
    FRtti := TDelphiRtti.Create(FDebugger.ProcessHandle, FDebugger.TargetLayout);
    // The one place the RTTI reader looks at CODE (the adjustor thunk of an
    // interface method): through the engine, which shows the program's bytes
    // under a breakpoint or a code patch.
    FRtti.CodeReader :=
      function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
      begin
        Result := (FDebugger <> nil) and (FDebugger.ReadCodeMemoryAt(VA, Buf, Size) = Size);
      end;
  end;
  Result := FRtti;
end;

function TDebugSession.GetReaders: TDelphiValueReader;
begin
  Result := Readers;
end;

procedure TDebugSession.SetState(NewState: TDebugSessionState);
begin
  FState := NewState;
end;

function TDebugSession.State: TDebugSessionState;
begin
  Result := FState;
end;

function TDebugSession.HasExited: Boolean;
begin
  Result := (FState in [dsExited, dsTerminated]) or
            ((FDebugger <> nil) and FDebugger.HasExited);
end;

function TDebugSession.StopGeneration: UInt64;
begin
  Result := FStopGeneration;
end;

function TDebugSession.DebuggeeProcessId: Cardinal;
begin
  Result := 0;
  if (FDebugger <> nil) and (FDebugger.ProcessHandle <> 0) then
    Result := GetProcessId(FDebugger.ProcessHandle);
end;

function TDebugSession.BuildAndWireDebugger(PreferredBase: UInt64): Boolean;
begin
  // The target's architecture decides the class, and it has to be known BEFORE
  // the object exists. IsWow64Process2 cannot answer until
  // CREATE_PROCESS_DEBUG_EVENT, which is long after construction; the on-disk
  // PE header can answer now. TWinDebugger's own TargetIsWow64 check remains,
  // demoted to an assertion that the live process agrees with what we built.
  if ReadPEMachine(FExePath) = IMAGE_FILE_MACHINE_I386 then
    FDebugger := TWin32Debugger.Create(FDebugInfo, PreferredBase)
  else
    FDebugger := TWinDebugger.Create(FDebugInfo, PreferredBase);
  FDebugger.OnStopped     := HandleTargetStopped;
  FDebugger.OnExited      := HandleTargetExited;
  FDebugger.OnOutput      := HandleTargetOutput;
  FDebugger.OnNotice      := HandleEngineNotice;
  FDebugger.OnBpHit       := HandleBpHit;
  FDebugger.OnExceptionLogged := HandleExceptionLogged;
  FDebugger.OnDllLoaded   := HandleDllLoaded;
  FDebugger.OnDllUnloaded := HandleDllUnloaded;
  // The readers of a new process are new: what one of them fails at is said again.
  FReportedIndexFailures.Clear;
  // Where a source breakpoint may be written, and where its copies go, is
  // decided by the analysis this session owns. An engine without the
  // interface plants as it always did.
  FCodeAnalysis.Clear;
  // The requests for line probes stand; what the previous process recorded goes.
  FLineProbes.NewProcess;
  var Placement: IBreakpointPlacement;
  if Supports(FDebugger, IBreakpointPlacement, Placement) then
    Placement.SetSourcePlantAdvice(HandleJudgePlant, HandlePlantCopies, HandleModuleRelocated);
  // A step that lands in a module whose symbols are on their way waits for them.
  var Waiting: ISymbolWaitTarget;
  if Supports(FDebugger, ISymbolWaitTarget, Waiting) then
    Waiting.SetSymbolWaitAdvice(FLoader.LineSymbolsPendingFor, HandleSymbolWaitChanged);
  FLoader.Debugger := FDebugger;  // now available for DLL RVA-shift math
  Result := True;
end;

procedure TDebugSession.ApplyPendingBreakpoints;
begin
  for var Spec in FPendingBps do begin
    var Cmd: TCommand;
    Cmd.Kind   := ckSetBreakpoints;
    Cmd.BpSpec := Spec;
    FDebugger.PostCommand(Cmd);
  end;
  FPendingBps.Clear;
end;

// A configuration joins ${workspaceFolder} to "/Win64/Debug/App.exe". Windows
// opens such a path, but ExtractFileName does not split on '/', so every name
// derived from it -- the main module's first -- would carry the directories.
// GetFullPathName, under ExpandFileName, turns every '/' into '\'.
function NativeFullPath(const Path: string): string;
begin
  if Path = '' then
    Exit('');
  Result := ExpandFileName(Path);
end;

function TDebugSession.Launch(const Opts: TLaunchOptions): Boolean;
begin
  Result := False;
  if FState <> dsNone then
    raise Exception.Create('A debug session is already active');
  if not FileExists(Opts.ExePath) then
    raise Exception.CreateFmt('Program not found: %s', [Opts.ExePath]);
  var WorkingDir := '';
  if Opts.WorkingDir <> '' then begin
    WorkingDir := NativeFullPath(Opts.WorkingDir);
    if not DirectoryExists(WorkingDir) then
      raise Exception.CreateFmt('Working directory (cwd) not found: %s', [WorkingDir]);
  end;
  // A collection that cannot be collected refuses the launch before anything
  // exists: a process started without the measurement it was started for
  // would have to be thrown away.
  var ProfileError: string;
  if Opts.Profile.Requested and
     not TProfilerHost.ValidateSpec(Opts.Profile, Opts.SourceRoot, ProfileError) then
    raise Exception.Create('The profile of the launch was refused: ' + ProfileError);

  SetState(dsLaunching);
  FStartedByAttach := False;
  FExePath := NativeFullPath(Opts.ExePath);
  if Opts.MapPath <> '' then FMapPath := NativeFullPath(Opts.MapPath)
  else                       FMapPath := ChangeFileExt(FExePath, '.map');
  if Opts.RsmPath <> '' then FRsmPath := NativeFullPath(Opts.RsmPath)
  else                       FRsmPath := ChangeFileExt(FExePath, '.rsm');
  FResolver.Configure(Opts.SourceRoot, FExePath, Opts.ExtraSourcePaths);
  // The safelist containment rule anchors on source directories; these are the
  // ones the launch configuration knows about.
  FSafePolicy.RegisterSourceDirs([Opts.SourceRoot] + Opts.ExtraSourcePaths);

  FModulesConfig := Opts.Modules;
  FLoader.LoadMainModule(FExePath, FMapPath, FRsmPath);
  var PreferredBase := ReadPEPreferredBase(FExePath);
  BuildAndWireDebugger(PreferredBase);
  ApplyExceptionConfig(Opts.ExceptionFiltersSet, Opts.ExceptionFilters,
    Opts.DelphiClassFilter, Opts.ExceptionRules);
  if Opts.StepIsolationSet then
    FDebugger.SetStepIsolation(Opts.StepIsolationReleaseMs);
  ApplyBreakpointThreadHold(Opts.BreakpointThreadHoldOff);
  FKillOnDetach := True;
  TellProfilerAboutTheProcess(Opts.Args, Opts.SourceRoot, Opts.ExtraSourcePaths);
  StartProfileOfTheLaunch(Opts.Profile);

  var CmdLine := '"' + FExePath + '"';
  if Opts.Args <> '' then
    CmdLine := CmdLine + ' ' + Opts.Args;
  // A console program would otherwise share this process's console AND its
  // standard handles, which are the DAP / MCP protocol channel (see
  // TWinDebugger.LaunchWithCapturedStdio). A GUI program receives no standard
  // handles from us either way, so it keeps exactly what it has without a debugger.
  // Routine timing loads its runtime into the program at a stop: a launch
  // that would not stop at the entry stops there all the same, and goes on by
  // itself (HandleTargetStopped).
  FContinueAfterEntry := Opts.Profile.Requested and SameText(Opts.Profile.Mode.Trim, PROFILE_SPEC_TIMING) and
    not Opts.StopAtEntry;
  var CaptureStdio := ReadPESubsystem(FExePath) = IMAGE_SUBSYSTEM_WINDOWS_CUI;
  try
    FDebugger.Launch(CmdLine, WorkingDir, Opts.StopAtEntry or FContinueAfterEntry, CaptureStdio);
  except
    on E: Exception do begin
      FProfiler.LaunchFailed(E.Message);
      FDebugger := nil;
      SetState(dsNone);
      raise Exception.CreateFmt('Cannot start "%s": %s', [FExePath, E.Message]);
    end;
  end;
  SetState(dsRunning);
  ApplyPendingBreakpoints;
  Result := True;
end;

function TDebugSession.Attach(Pid: Cardinal; KillOnDetach: Boolean;
  const Opts: TAttachOptions): Boolean;
begin
  Result := False;
  if FState <> dsNone then
    raise Exception.Create('A debug session is already active');
  if Opts.ProgramPath = '' then
    raise Exception.Create('Attach requires a resolved program path');
  var ProfileError := '';
  if Opts.Profile.Requested then begin
    ProfileError := TProfilerHost.AttachRefusal(Opts.Profile, True, KillOnDetach);
    if ProfileError = '' then
      TProfilerHost.ValidateSpec(Opts.Profile, Opts.SourceRoot, ProfileError);
    if ProfileError <> '' then
      raise Exception.Create('The profile of the attach was refused: ' + ProfileError);
  end;

  SetState(dsAttaching);
  FStartedByAttach := True;
  FExePath := NativeFullPath(Opts.ProgramPath);
  if Opts.MapPath <> '' then FMapPath := NativeFullPath(Opts.MapPath)
  else                       FMapPath := ChangeFileExt(FExePath, '.map');
  if Opts.RsmPath <> '' then FRsmPath := NativeFullPath(Opts.RsmPath)
  else                       FRsmPath := ChangeFileExt(FExePath, '.rsm');
  FResolver.Configure(Opts.SourceRoot, FExePath, Opts.ExtraSourcePaths);
  // The safelist containment rule anchors on source directories; these are the
  // ones the launch configuration knows about.
  FSafePolicy.RegisterSourceDirs([Opts.SourceRoot] + Opts.ExtraSourcePaths);

  FModulesConfig := Opts.Modules;
  FLoader.LoadMainModule(FExePath, FMapPath, FRsmPath);
  BuildAndWireDebugger(ReadPEPreferredBase(FExePath));
  ApplyExceptionConfig(Opts.ExceptionFiltersSet, Opts.ExceptionFilters,
    Opts.DelphiClassFilter, Opts.ExceptionRules);
  if Opts.StepIsolationSet then
    FDebugger.SetStepIsolation(Opts.StepIsolationReleaseMs);
  ApplyBreakpointThreadHold(Opts.BreakpointThreadHoldOff);
  FKillOnDetach := KillOnDetach;
  TellProfilerAboutTheProcess('', Opts.SourceRoot, Opts.ExtraSourcePaths);
  StartProfileOfTheLaunch(Opts.Profile);
  var AttachStop: IAttachStopTarget;
  if Opts.StopAfterAttach and Supports(FDebugger, IAttachStopTarget, AttachStop) then
    AttachStop.SetStopAfterAttach(True);
  try
    FDebugger.Attach(Pid, KillOnDetach);
  except
    on E: Exception do begin
      FProfiler.LaunchFailed(E.Message);
      FDebugger := nil;
      SetState(dsNone);
      raise Exception.CreateFmt('Cannot attach to PID %d: %s', [Pid, E.Message]);
    end;
  end;
  SetState(dsRunning);
  ApplyPendingBreakpoints;
  Result := True;
end;

procedure TDebugSession.Detach;
begin
  if FDebugger = nil then
    Exit;
  // A detach leaves the process running, whoever started it: a launched
  // process too (its kill-on-exit is turned off first), and an attached one
  // whose attach asked for KillOnDetach. Ending it is Terminate's job.
  FRunDeadline := 0;
  // A sampler stops before the engine lets the process go.
  if FProfiler.Active then
    FProfiler.EngineGoing;
  FDebugger.SetKillOnDetach(False);
  FDebugger.Terminate;
  KeepLineProbeResults;
  FDebugger := nil;
  EndProfileWithTheEngine(True);
  SetState(dsDetached);
  ReleaseSymbolProviders;   // unlock the target's symbol files (F17)
end;

procedure TDebugSession.Terminate(EndAnAttachedProcessToo: Boolean);
begin
  FRunDeadline := 0;
  // A sampler stops, and names its frames, while the process still answers.
  if FProfiler.Active and (FDebugger <> nil) then
    FProfiler.EngineGoing;
  // A launched process ends; an attached one as its attach's KillOnDetach
  // says, unless the caller asks for its end explicitly (DAP's
  // terminateDebuggee: true).
  if FDebugger <> nil then begin
    if EndAnAttachedProcessToo then
      FDebugger.SetKillOnDetach(True);
    FDebugger.Terminate;
  end;
  KeepLineProbeResults;
  FDebugger := nil;
  EndProfileWithTheEngine(FStartedByAttach and not FKillOnDetach and not EndAnAttachedProcessToo);
  SetState(dsTerminated);
  ReleaseSymbolProviders;   // unlock the target's symbol files (F17)
end;

procedure TDebugSession.StopDebugging;
begin
  if FStartedByAttach and not FKillOnDetach then
    Detach
  else
    Terminate;
end;

procedure TDebugSession.Pump;
begin
  if (FDebugger = nil) or not (FState in [dsLaunching, dsAttaching, dsRunning, dsStopped]) then
    Exit;
  // Register whatever the symbol prefetcher finished, BEFORE handling the next
  // debug event, so a stop that is about to be reported symbolicates against the
  // most complete provider set available.
  //
  // This is the ONLY publication point, and it is deliberately here rather than
  // in an RTL synchronize queue: TThread.Queue would be pumped by the DAP's
  // CheckSynchronize but is never drained by the MCP loop, so modules would parse
  // forever and never register under MCP while every DAP test passed.
  //
  // Only while the program is HELD by a debug event: a reported stop, or a step
  // that waits for the symbols of the module it landed in (the engine keeps the
  // event of the landing). Registering providers leads to reposting breakpoint
  // specs, and reposting rewrites planted INT3s. Doing that from the pump while
  // the debuggee is genuinely executing opens an unplant/replant window the
  // target can run straight through -- an intermittently missed breakpoint,
  // which is a correctness regression far worse than a late frame name. Results
  // simply queue until then, which is exactly when they are needed.
  PublishPrefetchedSymbols;
  FDebugger.ProcessOneEvent;
  PublishPrefetchedSymbols;
  RejudgeBreakpointsOfModulesThatBecameReady;
  RetryWaitingLineProbes;
  ReportBackgroundIndexFailures;
  if FProfiler.Active then
    FProfiler.Pump;
  if FRunDeadline <> 0 then
    EndProfileRunAtItsDeadline;
end;

procedure TDebugSession.EndProfileRunAtItsDeadline;
begin
  if GetTickCount64 < FRunDeadline then
    Exit;
  FRunDeadline := 0;
  // The collection first, while the engine can still take its probes out.
  if FProfiler.Active then
    FProfiler.DurationElapsed;
  if FRunKeepRunning or (FDebugger = nil) then
    Exit;
  // The run started the program; it ends with the run.
  Terminate;
end;

function TDebugSession.RunProfile(const Opts: TLaunchOptions; DurationSeconds: Integer;
  KeepRunning: Boolean): Boolean;
begin
  if not Opts.Profile.Requested then
    raise Exception.Create('A profile run needs a collection: Opts.Profile names none');
  var RunOpts := Opts;
  RunOpts.StopAtEntry := False;
  Result := Launch(RunOpts);
  FRunKeepRunning := KeepRunning;
  FRunDeadline := 0;
  if Result and (DurationSeconds > 0) then
    FRunDeadline := GetTickCount64 + UInt64(DurationSeconds) * 1000;
end;

function TDebugSession.ProfileRunSecondsLeft: Integer;
begin
  if FRunDeadline = 0 then
    Exit(-1);
  var Now64 := GetTickCount64;
  if Now64 >= FRunDeadline then
    Exit(0);
  Result := Integer((FRunDeadline - Now64 + 999) div 1000);
end;

function TDebugSession.PumpGuarded: Boolean;
// Every request of the two front ends answers with an error when its handler
// raises, and the session goes on. The pump was the one stage of their loops
// with nothing round it: an exception in the handling of a debug event, or in
// the front end's own stop handler, left the loop and ended the process -- the
// adapter with "Fatal: Integer overflow" on stderr, the MCP server likewise,
// taking a launched debuggee with it. The cause is not swallowed here: it goes
// to the user as a debugger notice and to the log with its stack.
//
// What this cannot do is finish what the pump was doing. The engine continues
// a debug event whose handler raised before continuing it, so the program runs
// on (TWinDebugger.ContinueEventAfterAFailedHandler), but whatever that handler
// was about -- a hit to count, a logpoint, a step to land -- is lost; and a stop
// whose notification raised is held but not announced. The notice says which.

  // How many debug events the engine had to continue itself so far because
  // their handler raised first (an engine without the count: none).
  function EventsTheEngineContinued: Integer;
  begin
    Result := 0;
    var Stats: IEventLoopStats;
    if Supports(FDebugger, IEventLoopStats, Stats) then
      Result := Stats.EventsContinuedAfterAFailedHandler;
  end;

begin
  Result := True;
  var ContinuedBefore := EventsTheEngineContinued;
  try
    Pump;
  except
    on E: Exception do begin
      Result := False;
      var Failure := E.ClassName + ': ' + E.Message;
      if Failure = FLastPumpFailure then
        Exit;
      FLastPumpFailure := Failure;
      DapLog('EXCEPTION in the debug-event pump: ' + Failure);
      if E.StackTrace <> '' then
        DapLog('  raised at:'#13#10 + E.StackTrace);
      var WhatBecameOfIt := 'The session is kept, but what the debugger was doing is incomplete: if a stop is ' +
        'not shown, stop the session and start it again.';
      if EventsTheEngineContinued > ContinuedBefore then
        WhatBecameOfIt := 'The session is kept and the debug event was continued, so the program runs on; what ' +
          'the debugger was doing with that event is incomplete (a breakpoint hit, a logpoint or a step may ' +
          'have been lost).';
      HandleEngineNotice(Format('Delphi debugger: internal error while handling a debug event (%s). %s ' +
        'The debugger log has the details.', [Failure, WhatBecameOfIt]));
    end;
  end;
end;

procedure TDebugSession.ReportBackgroundIndexFailures;
const
  CHECK_EVERY_MS = 250;
begin
  var Now64 := GetTickCount64;
  if Now64 - FLastIndexFailureCheck < CHECK_EVERY_MS then
    Exit;
  FLastIndexFailureCheck := Now64;
  for var Failure in FDebugInfo.BackgroundIndexFailures do begin
    if FReportedIndexFailures.Contains(Failure) then
      Continue;
    FReportedIndexFailures.Add(Failure);
    HandleEngineNotice('Delphi debugger: ' + Failure + ' The debugger log has the details.');
  end;
end;

procedure TDebugSession.RejudgeBreakpointsOfModulesThatBecameReady;
const
  CHECK_EVERY_MS = 250;
begin
  // Only while STOPPED, for the reason PublishPrefetchedSymbols gives: a
  // repost rewrites planted INT3s, and the debuggee must not be running
  // through them meanwhile.
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  if FCodeAnalysis.DeferredCount = 0 then
    Exit;
  var Now64 := GetTickCount64;
  if Now64 - FLastDeferredCheck < CHECK_EVERY_MS then
    Exit;
  FLastDeferredCheck := Now64;
  var Ready := False;
  try
    Ready := FCodeAnalysis.TakeModulesThatBecameReady;
  except
    on E: Exception do
      DapLog('code analysis: the check for modules that became analysable raised ' +
        E.ClassName + ': ' + E.Message);
  end;
  if Ready and HaveBreakpoints then
    RepostBreakpoints;
end;

procedure TDebugSession.HandleModuleRelocated(Base: UInt64);
begin
  // Runs inside the engine's event loop, at the module's entry point; the
  // engine plants what is posted here before the module's code runs.
  FCodeAnalysis.MarkRelocated(Base);
  FCodeAnalysis.ForgetModule(Base);
  if HaveBreakpoints then
    RepostBreakpoints;
  // The first moment the module's code can be analysed, and none of it has
  // run: the probes a request asked for in it go in here.
  // A collection first: it decides WHICH records of the module are asked for.
  if FProfiler.Active then
    FProfiler.ModuleRelocated;
  ArmLineProbesAtEntryPoint(Base);
end;

function TDebugSession.LineProbeEngine: ICodePatchTarget;
begin
  Result := nil;
  if FDebugger <> nil then
    Supports(FDebugger, ICodePatchTarget, Result);
end;

function TDebugSession.LookupModuleForLineProbes(const ModuleName: string;
  out Base: UInt64): Boolean;
begin
  Base := 0;
  if (FDebugger = nil) or (FLoader = nil) then
    Exit(False);
  if SameText(ModuleName, ExtractFileName(FExePath)) then begin
    Base := FDebugger.ImageBase;
    Exit(Base <> 0);
  end;
  // The mapping of that name that was loaded LAST: where two are listed -- the
  // loader maps an image at its preferred base, and again where it stays, and
  // the unload of the first can arrive after the load of the second -- the
  // older one is the one that is going. (The coverage collector picks the same
  // one: FindModuleForProfiler.)
  for var I := FLoader.Modules.Count - 1 downto 0 do begin
    var Module := FLoader.Modules[I];
    if (Module.Base = 0) or not SameText(Module.Name, ModuleName) then
      Continue;
    // Synchronously: the probes have to be in before the module's code runs,
    // and the prefetcher publishes only at the next stop. Free when the
    // module's formats were already probed.
    FLoader.LoadModuleSymbols(Module);
    Base := Module.Base;
    Exit(True);
  end;
  Result := False;
end;

procedure TDebugSession.ArmLineProbesAtModuleLoad(const ModuleName: string);
begin
  if (FLineProbes = nil) or not FLineProbes.HasRequests then
    Exit;
  try
    FLineProbes.ModuleLoaded(ModuleName);
  except
    on E: Exception do
      DapLog(Format('line probes: arming at the load of %s raised %s: %s',
        [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TDebugSession.ArmLineProbesAtEntryPoint(Base: UInt64);
begin
  if (FLineProbes = nil) or not FLineProbes.HasRequests then
    Exit;
  try
    FLineProbes.ModuleRelocated(Base);
  except
    on E: Exception do
      DapLog(Format('line probes: arming at the entry point of $%x raised %s: %s',
        [Base, E.ClassName, E.Message]));
  end;
end;

procedure TDebugSession.RetryWaitingLineProbes;
const
  RETRY_EVERY_MS = 250;
begin
  // A request waits when its module's debug information was not ready at the
  // module's load event (a MAP still indexing, readers the prefetcher has not
  // published). Unlike a breakpoint repost this is safe while the program
  // runs: arming writes single bytes with the threads held, and takes nothing
  // away. Lines that ran before the retry are not recorded.
  if (FDebugger = nil) or (FLineProbes = nil) or not FLineProbes.HasWaiting then
    Exit;
  if not (FState in [dsRunning, dsStopped]) then
    Exit;
  var Now64 := GetTickCount64;
  if Now64 - FLastProbeRetry < RETRY_EVERY_MS then
    Exit;
  FLastProbeRetry := Now64;
  try
    FLineProbes.RetryWaiting;
  except
    on E: Exception do
      DapLog('line probes: the retry raised ' + E.ClassName + ': ' + E.Message);
  end;
end;

procedure TDebugSession.KeepLineProbeResults;
begin
  if (FLineProbes = nil) or (FDebugger = nil) then
    Exit;
  try
    FLineProbes.EngineGoingAway(LineProbeEngine);
  except
    on E: Exception do
      DapLog('line probes: taking the results over raised ' + E.ClassName + ': ' + E.Message);
  end;
end;

procedure TDebugSession.TellProfilerAboutTheProcess(const ProgramArgs, SourceRoot: string;
  const ExtraSourcePaths: TArray<string>);
begin
  var Facts := Default(TProfilerSessionFacts);
  Facts.ProgramPath      := FExePath;
  Facts.Arguments        := ProgramArgs;
  Facts.SourceRoot       := SourceRoot;
  Facts.ExtraSourcePaths := ExtraSourcePaths;
  Facts.Attached         := FStartedByAttach;
  Facts.KillOnDetach     := FKillOnDetach;
  FProfiler.SessionStarting(Facts);
end;

procedure TDebugSession.StartProfileOfTheLaunch(const Spec: TProfileSpec);
// Runs after the engine object exists and before the process does: the
// collector's requests stand, and every module is armed at its load event --
// the executable at the first one, before any of its code has run.
begin
  if not Spec.Requested then
    Exit;
  var Error: string;
  if FProfiler.Start(Spec, True, Error) then
    Exit;
  FDebugger := nil;
  SetState(dsNone);
  raise Exception.Create('The profile was refused: ' + Error);
end;

procedure TDebugSession.EndProfileWithTheEngine(Detached: Boolean);
begin
  if FProfiler.Active then
    FProfiler.EngineGone(Detached);
end;

function TDebugSession.StartProfile(const Spec: TProfileSpec; out Error: string): Boolean;
begin
  if (FDebugger = nil) or not (FState in [dsRunning, dsStopped]) or FDebugger.HasExited then begin
    Error := 'No live debuggee. Launch or attach first; to measure a program from its first instruction, ' +
      'pass the collection as the profile of the launch.';
    Exit(False);
  end;
  Result := FProfiler.Start(Spec, False, Error);
end;

function TDebugSession.StopProfile(out Error: string): Boolean;
begin
  Result := FProfiler.Stop(Error);
end;

procedure TDebugSession.HandleProvidersPublished(Module: TModuleSymbols);
begin
  if (Module <> nil) and (FCodeAnalysis <> nil) then
    FCodeAnalysis.ForgetModule(Module.Base);
end;

function TDebugSession.SymbolWait: TSymbolWaitState;
begin
  Result := Default(TSymbolWaitState);
  var Waiting: ISymbolWaitTarget;
  if Supports(FDebugger, ISymbolWaitTarget, Waiting) then
    Result := Waiting.SymbolWait;
end;

procedure TDebugSession.HandleSymbolWaitChanged;
begin
  if Assigned(FOnSymbolWaitChanged) then
    FOnSymbolWaitChanged(Self);
end;

function TDebugSession.PublishForAWaitingStep: Boolean;
begin
  var Wait := SymbolWait;
  if not Wait.Waiting then
    Exit(False);
  // The prefetcher is off: read here, as a stop in the module would.
  if FLoader.LoadIfUnread(Wait.VA) then
    Exit(True);
  // The step waits for ONE module. What the prefetcher finishes meanwhile stays
  // queued, so the breakpoints are posted again once and not once per module.
  if not FLoader.PrefetchFinishedFor(Wait.VA) then
    Exit(False);
  Result := FLoader.DrainPrefetch;
end;

procedure TDebugSession.PublishPrefetchedSymbols;
begin
  var Published := False;
  if FState = dsStopped then
    Published := FLoader.DrainPrefetch
  else if FState = dsRunning then
    Published := PublishForAWaitingStep;
  if not Published then
    Exit;
  // ONE repost for the whole drain, not one per module: a drain can publish a
  // dozen modules at once and each repost rewrites every spec.
  var RepostStart := GetTickCount64;
  RepostBreakpoints;
  var RepostMs := GetTickCount64 - RepostStart;
  if (RepostMs >= 200) and Assigned(FLoader.OnLog) then
    FLoader.OnLog(Format('Repost after a prefetch drain took %d ms', [RepostMs]));
  // Nobody shows a stack while a step is in flight.
  if (FState = dsStopped) and Assigned(FOnSymbolsArrived) then
    FOnSymbolsArrived(Self);
end;

function TDebugSession.ModuleSymbolState(const ModuleName: string): TSymbolAvailability;
begin
  var Wanted := LowerCase(ModuleName);
  for var M in FLoader.Modules do
    if M.Name = Wanted then
      Exit(M.SymbolAvailability);
  Result := saUnknownModule;
end;

procedure TDebugSession.ContinueExecution;
begin
  if FDebugger = nil then
    raise Exception.Create('No active debuggee to continue');
  var Cmd: TCommand;
  Cmd.Kind := ckContinue;
  FDebugger.PostCommand(Cmd);
  SetState(dsRunning);
end;

function TDebugSession.StoppedOnUndeliveredException: Boolean;
begin
  Result := (FDebugger <> nil) and FDebugger.StoppedOnUndeliveredException;
end;

function TDebugSession.LastStepNote: string;
begin
  if FDebugger = nil then
    Exit('');
  Result := FDebugger.LastStepNote;
end;

// The one place the three source-level steps are decided. At an ordinary stop
// this posts the command and follows the session into dsRunning, exactly as
// before. At a first-chance exception stop there is no "next line" to step to,
// so all three route to the run-to-handler path -- which decides SYNCHRONOUSLY
// and may refuse, in which case the session stays stopped exactly where it was
// rather than waiting for a stop that never comes.
function TDebugSession.PostSourceStep(Kind: TCommandKind; ThreadId: DWORD;
  out RefusalReason: string): Boolean;
begin
  RefusalReason := '';
  if FDebugger = nil then
    raise Exception.Create('No active debuggee to step');
  if FDebugger.StoppedOnUndeliveredException then begin
    Result := FDebugger.StepToExceptionHandler(ThreadId, RefusalReason);
    if Result then
      SetState(dsRunning);
    Exit;
  end;
  var Cmd: TCommand;
  Cmd.Kind     := Kind;
  Cmd.ThreadId := ThreadId;
  FDebugger.PostCommand(Cmd);
  SetState(dsRunning);
  Result := True;
end;

function TDebugSession.StepOver(ThreadId: DWORD; out RefusalReason: string): Boolean;
begin
  Result := PostSourceStep(ckStepOver, ThreadId, RefusalReason);
end;

function TDebugSession.StepInto(ThreadId: DWORD; out RefusalReason: string): Boolean;
begin
  Result := PostSourceStep(ckStepInto, ThreadId, RefusalReason);
end;

function TDebugSession.StepOut(ThreadId: DWORD; out RefusalReason: string): Boolean;
begin
  Result := PostSourceStep(ckStepOut, ThreadId, RefusalReason);
end;

procedure TDebugSession.StepOver(ThreadId: DWORD = 0);
var
  Ignored: string;
begin
  PostSourceStep(ckStepOver, ThreadId, Ignored);
end;

procedure TDebugSession.StepInto(ThreadId: DWORD = 0);
var
  Ignored: string;
begin
  PostSourceStep(ckStepInto, ThreadId, Ignored);
end;

procedure TDebugSession.StepOut(ThreadId: DWORD = 0);
var
  Ignored: string;
begin
  PostSourceStep(ckStepOut, ThreadId, Ignored);
end;

function TDebugSession.StepInstruction(Kind: TInstructionStepKind;
  ThreadId: DWORD; out RefusalReason: string): Boolean;
begin
  RefusalReason := '';
  if FDebugger = nil then begin
    RefusalReason := 'no active debuggee to step';
    Exit(False);
  end;
  if FState <> dsStopped then begin
    RefusalReason := 'the debuggee is not stopped';
    Exit(False);
  end;
  // The engine decides and refuses synchronously; the session only follows it
  // into dsRunning when the step was actually accepted, so a refusal leaves the
  // session exactly as it was rather than waiting for a stop that never comes.
  Result := FDebugger.StepInstruction(Kind, ThreadId, RefusalReason);
  if Result then
    SetState(dsRunning);
end;

procedure TDebugSession.SetStepIsolationAutoRelease(Enabled: Boolean; ReleaseMs: Integer);
begin
  if FDebugger <> nil then
    FDebugger.SetStepIsolationAutoRelease(Enabled, ReleaseMs);
end;

function TDebugSession.GetStepIsolationState: TStepIsolationState;
begin
  if FDebugger <> nil then
    Exit(FDebugger.GetStepIsolationState);
  Result.FrozenPerStep := True;
  Result.AutoRelease   := True;
  Result.ReleaseMs     := DEFAULT_STEP_ISOLATION_RELEASE_MS;
end;

// One sentence per state, shared by the status bar (DAP custom request) and the
// MCP tool, so the two never describe the same setting differently.
function DescribeStepIsolation(const S: TStepIsolationState): string;
begin
  if not S.FrozenPerStep then
    Exit('Auto-release of frozen threads: not applicable - this session never freezes other ' +
      'threads for a step (stepIsolation "none")');
  if S.AutoRelease then
    Exit('Auto-release of frozen threads: ON - a step-over that waits on a thread this step ' +
      'froze is released after ' + FormatFloat('0.0', S.ReleaseMs / 1000, TFormatSettings.Invariant) +
      ' s, or at once when the lock''s owner is known')
  else
    Exit('Auto-release of frozen threads: OFF - other threads stay frozen for the whole step, even ' +
      'if the stepped-over call waits on one of them; use Pause to break in');
end;

procedure TDebugSession.Pause;
begin
  if FDebugger = nil then
    raise Exception.Create('No active debuggee to pause');
  var Cmd: TCommand;
  Cmd.Kind := ckPause;
  FDebugger.PostCommand(Cmd);
end;

function TDebugSession.SetBreakpoints(const SourceFile: string;
  const Specs: TArray<TBpLineSpec>): TArray<TSessionBreakpoint>;
begin
  var Spec: TBpSpec;
  Spec.SourceFile := SourceFile;
  SetLength(Spec.Lines,         Length(Specs));
  SetLength(Spec.Conditions,    Length(Specs));
  SetLength(Spec.HitConditions, Length(Specs));
  SetLength(Spec.LogMessages,   Length(Specs));

  // Drop any prior breakpoints for this file (a set replaces the file's set).
  for var I := FBreakpoints.Count - 1 downto 0 do
    if SameText(FBreakpoints[I].SourceFile, SourceFile) then
      FBreakpoints.Delete(I);

  SetLength(Result, Length(Specs));
  for var I := 0 to High(Specs) do begin
    Spec.Lines[I]         := Specs[I].Line;
    Spec.Conditions[I]    := Specs[I].Condition;
    Spec.HitConditions[I] := Specs[I].HitCondition;
    Spec.LogMessages[I]   := Specs[I].LogMessage;

    var Bp := Default(TSessionBreakpoint);   // Kind = bkSource
    Bp.Id           := LowerCase(ExtractFileName(SourceFile)) + '|' + IntToStr(Specs[I].Line);
    Bp.SourceFile   := SourceFile;
    Bp.Line         := Specs[I].Line;
    Bp.Verified     := SourceLineIsBindable(SourceFile, Specs[I].Line);
    Bp.Condition    := Specs[I].Condition;
    Bp.HitCondition := Specs[I].HitCondition;
    Bp.LogMessage   := Specs[I].LogMessage;
    Bp.HitCount     := 0;
    FBreakpoints.Add(Bp);
    // Seed the flip-detection baseline so a later module-load repost only fires
    // OnBreakpointChanged for a line that actually transitions to verified.
    FBpVerified.AddOrSetValue(Bp.Id, Bp.Verified);
    Result[I] := Bp;
  end;

  // Retain the spec so it can be re-posted when a DLL/BPL that owns its source
  // loads after the breakpoint was set.
  FBpSpecs.AddOrSetValue(LowerCase(SourceFile), Spec);

  // Load symbols for an already-in-memory module that OWNS this source (notably a
  // package loaded BEFORE an attach) so the breakpoint resolves now -- for a launch
  // the BPL loads after the breakpoint and is handled in HandleDllLoaded. Gated by
  // ContainsSourceFile so an unrelated sidecar-bearing module is not parsed.
  // Idempotent (per-module tried-flags).
  for var M in FLoader.Modules do
    if M.ContainsSourceFile(SourceFile) then
      FLoader.LoadModuleSymbols(M);

  if FDebugger <> nil then begin
    var Cmd: TCommand;
    Cmd.Kind   := ckSetBreakpoints;
    Cmd.BpSpec := Spec;
    FDebugger.PostCommand(Cmd);
  end
  else
    FPendingBps.Add(Spec);
end;

function TDebugSession.SetBreakpoint(const SourceFile: string;
  const Spec: TBpLineSpec): TSessionBreakpoint;

  function IsAnotherLineOfTheFile(const Bp: TSessionBreakpoint): Boolean;
  begin
    if Bp.Kind <> bkSource then
      Exit(False);
    // The same key SetBreakpoints drops a file's set by.
    if not SameText(Bp.SourceFile, SourceFile) then
      Exit(False);
    Result := Bp.Line <> Spec.Line;
  end;

begin
  var Specs: TArray<TBpLineSpec> := nil;
  for var Bp in FBreakpoints do begin
    if not IsAnotherLineOfTheFile(Bp) then
      Continue;
    var Kept := Default(TBpLineSpec);
    Kept.Line         := Bp.Line;
    Kept.Condition    := Bp.Condition;
    Kept.HitCondition := Bp.HitCondition;
    Kept.LogMessage   := Bp.LogMessage;
    Specs := Specs + [Kept];
  end;
  // SetBreakpoints answers in the order of Specs, so the new line is the last.
  var Bps := SetBreakpoints(SourceFile, Specs + [Spec]);
  Result := Bps[High(Bps)];
end;

function TDebugSession.BuildDataBreakpointDescription: string;
begin
  Result := '';
  if FDebugger = nil then
    Exit;
  var Hit := FDebugger.LastHardwareWatchpointHit;
  var Name := Hit.Description;
  if Name = '' then
    Name := Format('$%x', [Hit.Address]);
  Result := Format('%s: $%x -> $%x (thread %d)',
    [Name, Hit.OldValue, Hit.NewValue, Hit.ThreadId]);
  // The hit that produced THIS stop came from a watchpoint whose frame had
  // already exited: the cell it names is reused stack, not the variable the
  // user asked about. Saying "old -> new" alone would be a lie.
  if FStaleDataBpNote <> '' then
    Result := Result + ' -- ' + FStaleDataBpNote;
end;

function TDebugSession.ListBreakpoints: TArray<TSessionBreakpoint>;
begin
  Result := FBreakpoints.ToArray;
end;

const
  LOCAL_REFUSED = 'local variables are not supported yet -- their lifetime is ' +
    'tied to the stack frame (dataBreakpointInfo, increment 6); watch the ' +
    'containing global, or pass a literal address, instead';

function TDebugSession.DataBreakpointSpecFor(const Expression: string; SizeBytes: Integer; WriteOnly: Boolean): TDataBpSpec;
begin
  Result := Default(TDataBpSpec);
  Result.Expression := Expression;
  Result.SizeBytes  := SizeBytes;
  Result.WriteOnly  := WriteOnly;
  if (FDebugger = nil) or (FState <> dsStopped) then
    Exit;
  var Info := GetDataBreakpointInfo(Expression, DEFAULT_FRAME_INDEX, 0, False, SizeBytes);
  if IsBareIdentifier(Expression) then begin
    // The local hides a global of the same name.
    if Info.Kind = dbsLocal then
      Result.Refusal := LOCAL_REFUSED;
    Exit;
  end;
  if not Info.CanWatch then
    Exit;
  Result.Expression  := Format('$%x', [Info.Address]);
  Result.DisplayName := Trim(Expression);
  Result.Frame       := Info.Frame;
end;

function TDebugSession.ResolveDataBpAddress(const Expression: string; out Addr: UInt64;
  out ModuleName: string; out Rva: UInt64; out KnownLocal: Boolean;
  out RejectReason: string): Boolean;

  // A literal address: "$hex", "0xhex", or a plain decimal. Anything else
  // falls through to symbol resolution.
  function TryParseLiteral(const S: string; out V: UInt64): Boolean;
  var
    Norm: string;
  begin
    Norm := S;
    if (Norm <> '') and (Norm[1] = '$') then
      // already Delphi hex syntax
    else if (Length(Norm) > 2) and (Norm[1] = '0') and
            CharInSet(Norm[2], ['x', 'X']) then
      Norm := '$' + Copy(Norm, 3, MaxInt)
    else if not ((Norm <> '') and CharInSet(Norm[1], ['0'..'9'])) then
      Exit(False);
    Result := TryStrToUInt64(Norm, V);
  end;

var
  Expr: string;
  V:    UInt64;
  LV:   TLocalValue;
begin
  Result       := False;
  Addr         := 0;
  ModuleName   := '';
  Rva          := 0;
  KnownLocal   := False;
  RejectReason := '';
  Expr := Trim(Expression);

  if TryParseLiteral(Expr, V) then begin
    Addr   := V;
    Result := True;
  end else if (FDebugger <> nil) and FDebugger.EvaluateGlobalName(Expr, LV) and
              (LV.Address <> 0) then begin
    Addr   := LV.Address;
    Result := True;
  end else if (FDebugger <> nil) and FDebugger.EvaluateLocalName(Expr, LV) then begin
    // A real symbol, but its address only means something for the lifetime of
    // the frame that owns it -- refuse explicitly rather than arm a watchpoint
    // that will silently start watching reused stack once the frame is gone.
    KnownLocal   := True;
    RejectReason := LOCAL_REFUSED;
    Exit(False);
  end else if not IsBareIdentifier(Expr) then begin
    // An expression, resolved by the same rule GetDataBreakpointInfo uses:
    // `@X` is an address, anything else is watched at its own storage. A bare
    // identifier never reaches here -- an unknown NAME must stay "unresolved
    // symbol" rather than be reinterpreted as arithmetic.
    var EvalErr: string;
    if not TryEvaluateAddress(AddressExpressionFor(Expr), DEFAULT_FRAME_INDEX, 0,
             V, EvalErr) then begin
      RejectReason := EvalErr;
      Exit(False);
    end;
    Addr   := V;
    Result := True;
  end else begin
    RejectReason := 'unresolved symbol: ' + Expr;
    Exit(False);
  end;

  for var M in GetModules do
    if (M.Size > 0) and (Addr >= M.Base) and (Addr < M.Base + M.Size) then begin
      ModuleName := M.Name;
      Rva        := Addr - M.Base;
      Break;
    end;
end;

function TDebugSession.ArmOneDataBreakpoint(const Spec: TDataBpSpec): TSessionDataBreakpoint;
begin
  Result := Default(TSessionDataBreakpoint);
  Inc(FNextDataBpId);
  Result.Id         := 'databp' + IntToStr(FNextDataBpId);
  Result.Expression := Spec.Expression;
  Result.SizeBytes   := Spec.SizeBytes;
  Result.WriteOnly   := Spec.WriteOnly;
  Result.Slot        := -1;
  Result.DisplayName := Spec.DisplayName;
  Result.Frame       := Spec.Frame;

  if Spec.Refusal <> '' then begin
    Result.Message := Spec.Refusal;
    Exit;
  end;

  // A frame-scoped spec carries an address that was resolved against ONE live
  // frame. Re-arming it after that frame has exited would watch reused stack,
  // which is the whole failure mode frame scoping exists to prevent -- so the
  // liveness test runs here too, not only at the stop-time prune.
  if Spec.Frame.Scoped and not FrameStillLive(Spec.Frame) then begin
    var Shown := Spec.DisplayName;
    if Shown = '' then
      Shown := Spec.Expression;
    Result.Message := Format('the stack frame that owned %s (thread %d) is no longer ' +
      'on the stack -- its address is now reused stack; select the variable again ' +
      'in a live frame', [Shown, Spec.Frame.ThreadId]);
    Exit;
  end;

  if not (Spec.SizeBytes in [1, 2, 4, 8]) then begin
    Result.Message := Format('unsupported size %d bytes (must be 1, 2, 4 or 8)',
      [Spec.SizeBytes]);
    Exit;
  end;

  var Addr:       UInt64;
  var ModName:    string;
  var Rva:        UInt64;
  var KnownLocal: Boolean;
  var Reason:     string;
  if not ResolveDataBpAddress(Spec.Expression, Addr, ModName, Rva, KnownLocal, Reason) then begin
    Result.Message := Reason;
    Exit;
  end;

  if (Addr mod UInt64(Spec.SizeBytes)) <> 0 then begin
    Result.Message := Format('address $%x is not aligned to %d bytes',
      [Addr, Spec.SizeBytes]);
    Exit;
  end;

  Result.ModuleName := ModName;
  Result.Rva        := Rva;
  Result.Address     := Addr;

  if FDebugger = nil then begin
    Result.Message := 'no active debug session';
    Exit;
  end;

  var ArmSpec: TDataBpArmSpec;
  ArmSpec := Default(TDataBpArmSpec);
  ArmSpec.Address          := Addr;
  ArmSpec.SizeBytes        := Spec.SizeBytes;
  ArmSpec.WriteOnly        := Spec.WriteOnly;
  // What a stop description will call this watchpoint. A frame-scoped local
  // arrives as a literal address, so without DisplayName every hit would read
  // "$19fe44: ..." instead of naming the variable the user picked.
  if Spec.DisplayName <> '' then
    ArmSpec.OwnerDescription := Spec.DisplayName
  else
    ArmSpec.OwnerDescription := Spec.Expression;

  var Slot: Integer;
  var RefusalReason: string;
  if FDebugger.ApplyDataBreakpointCommand(ArmSpec, Slot, RefusalReason) then begin
    Result.Slot     := Slot;
    Result.Verified := True;
    // x86 has no read-only hardware watchpoint: a caller that asked for
    // read-or-write did not filter anything, and the honest thing is to say
    // so rather than let a surprise write-hit look like a bug.
    if not Spec.WriteOnly then
      Result.Message := 'no read-only watchpoint on this CPU -- also fires on writes';
  end else
    Result.Message := RefusalReason;
end;

function TDebugSession.SetDataBreakpoints(
  const Specs: TArray<TDataBpSpec>): TArray<TSessionDataBreakpoint>;
begin
  SetLength(Result, Length(Specs));
  if (FDebugger = nil) or (FState <> dsStopped) then begin
    for var I := 0 to High(Specs) do begin
      Result[I] := Default(TSessionDataBreakpoint);
      Result[I].Expression := Specs[I].Expression;
      Result[I].SizeBytes  := Specs[I].SizeBytes;
      Result[I].WriteOnly  := Specs[I].WriteOnly;
      Result[I].Slot       := -1;
      Result[I].Message    := 'data breakpoints can only be set while stopped';
    end;
    Exit;
  end;

  // Whole-set replace, mirroring DAP's own setDataBreakpoints -- there is no
  // per-file grouping for an address the way there is for a source line.
  RemoveAllDataBreakpoints;
  for var I := 0 to High(Specs) do begin
    var Bp := ArmOneDataBreakpoint(Specs[I]);
    FDataBreakpoints.Add(Bp);
    Result[I] := Bp;
  end;
end;

function TDebugSession.ListDataBreakpoints: TArray<TSessionDataBreakpoint>;
begin
  Result := FDataBreakpoints.ToArray;
end;

procedure TDebugSession.RemoveAllDataBreakpoints;
begin
  if FDebugger <> nil then
    for var Bp in FDataBreakpoints do
      if Bp.Slot >= 0 then begin
        var ClearSpec: TDataBpArmSpec;
        ClearSpec := Default(TDataBpArmSpec);
        ClearSpec.Clear := True;
        ClearSpec.Slot  := Bp.Slot;
        var Slot: Integer;
        var Reason: string;
        FDebugger.ApplyDataBreakpointCommand(ClearSpec, Slot, Reason);
      end;
  FDataBreakpoints.Clear;
end;

// A local's address is a stack slot, and a stack slot means the variable the
// user picked only while the frame that owns it is still there. There is no way
// to be told when a frame is popped -- a `ret` is not an event -- so the frame
// is checked at every STOP, which is the only moment the stack can be read.
//
// Identity is (FrameBase, FuncEntryVA), not FrameBase alone: an unrelated
// routine reaching the same stack depth gets the same base and would otherwise
// look like the original frame.
//
// One case remains undetectable BY CONSTRUCTION, and is a limitation rather
// than a bug: the SAME routine called again at the SAME stack depth produces an
// identical (FrameBase, FuncEntryVA) pair. The watchpoint then follows the same
// local of a NEW invocation -- the same variable in the same routine, a
// different call. It can never drift onto a DIFFERENT variable, which is the
// failure this whole mechanism exists to prevent.
function TDebugSession.FrameStillLive(const Frame: TDataBpFrameScope): Boolean;
begin
  Result := False;
  if (not Frame.Scoped) or (FDebugger = nil) or (FState <> dsStopped) then
    Exit;
  var Tid := Frame.ThreadId;
  if Tid = 0 then
    Tid := FStopTid;
  // The RAW walk on purpose: no symbol loading, no raise-plumbing trim, and no
  // write to the stopped thread's frame cache. This runs at every stop while a
  // frame-scoped watchpoint exists, and it only needs geometry.
  for var F in FDebugger.GetStackFrames(Tid) do
    if (F.FrameRBP = Frame.FrameBase) and (F.FuncEntryVA = Frame.FuncEntryVA) then
      Exit(True);
end;

// A parameter the routine of Frame has in its CALLER's part of the stack.
function TDebugSession.ParameterOfFrameHolds(const Frame: TStackFrame; Addr: UInt64): Boolean;
begin
  Result := False;
  FDebugger.SetActiveFrame(Frame.FrameRBP, Frame.FuncEntryVA, Frame.FunctionName, Frame.IP);
  try
    for var LV in FDebugger.GetLocalValues do begin
      if (LV.RegId <> 0) or (LV.RbpOffset <= 0) or (LV.SlotAddress <> 0) or (LV.Address = 0) then
        Continue;
      var Extent := ValueByteSize(LV.TypeKind, LV.TypeHint, LV.Address, 0, 0);
      if Extent < UInt64(FDebugger.TargetLayout.PointerSize) then
        Extent := FDebugger.TargetLayout.PointerSize;
      if (Addr >= LV.Address) and (Addr - LV.Address < Extent) then
        Exit(True);
    end;
  finally
    FDebugger.ClearActiveFrame;
  end;
end;

// A frame reaches from its stack pointer to its caller's. The caller's is the
// one it has once the callee has returned, and just above it are the callee's
// parameters: they live as long as the CALLEE does.
function TDebugSession.FindStackOwner(Addr: UInt64; FirstTid: Cardinal; out Owner: TStackFrame;
  out Tid: Cardinal): TStackOwnership;
const
  X64_HOME_BYTES = 32;

  function AllocationHolding(VA: UInt64): UInt64;
  begin
    var Mbi: TMemoryBasicInformation;
    Result := 0;
    if VirtualQueryEx(FDebugger.ProcessHandle, Pointer(VA), Mbi, SizeOf(Mbi)) = SizeOf(Mbi) then
      if (Mbi.State = MEM_COMMIT) and (Mbi.Type_9 = MEM_PRIVATE) then
        Result := UInt64(Mbi.AllocationBase);
  end;

  function OwnerAmong(const Frames: TArray<TStackFrame>): TStackOwnership;
  begin
    var Index := High(Frames);
    while (Index >= 0) and (Frames[Index].FrameRSP > Addr) do
      Dec(Index);
    if (Index < 0) or (Frames[Index].FrameRSP = 0) then
      Exit(soUnknown);
    if (Index > 0) and
       ((FDebugger.TargetLayout.Is64Bit and (Addr - Frames[Index].FrameRSP < X64_HOME_BYTES)) or
        ParameterOfFrameHolds(Frames[Index - 1], Addr)) then
      Dec(Index);
    Owner := Frames[Index];
    if Owner.FrameRBP = 0 then
      Exit(soUnknown);
    Result := soFrame;
  end;

begin
  Owner := Default(TStackFrame);
  Tid   := FirstTid;
  var Allocation := AllocationHolding(Addr);
  if Allocation = 0 then
    Exit(soNotOnStack);
  for var Candidate in [FirstTid] + TArray<Cardinal>(FDebugger.GetThreadIds) do begin
    // The raw walk, as in FrameStillLive.
    var Frames := FDebugger.GetStackFrames(Candidate);
    if (Length(Frames) = 0) or (AllocationHolding(Frames[0].FrameRSP) <> Allocation) then
      Continue;
    Tid := Candidate;
    Exit(OwnerAmong(Frames));
  end;
  Result := soNotOnStack;
end;

procedure TDebugSession.PruneStaleDataBreakpoints;
begin
  FStaleDataBpNote := '';
  if (FDebugger = nil) or (FDataBreakpoints.Count = 0) then
    Exit;

  var AnyScoped := False;
  for var Bp in FDataBreakpoints do
    if Bp.Frame.Scoped then begin
      AnyScoped := True;
      Break;
    end;
  if not AnyScoped then
    Exit;

  // When THIS stop is a watchpoint hit, remember which address fired, so a hit
  // produced by the very watchpoint being retired can be labelled as landing on
  // reused stack instead of being reported as a genuine change.
  var HitAddress: UInt64 := 0;
  if FStopReason = srDataBreakpoint then
    HitAddress := FDebugger.LastHardwareWatchpointHit.Address;

  for var I := FDataBreakpoints.Count - 1 downto 0 do begin
    var Bp := FDataBreakpoints[I];
    if not Bp.Frame.Scoped then
      Continue;
    if FrameStillLive(Bp.Frame) then
      Continue;

    var Shown := Bp.DisplayName;
    if Shown = '' then
      Shown := Bp.Expression;

    if Bp.Slot >= 0 then begin
      var ClearSpec: TDataBpArmSpec;
      ClearSpec       := Default(TDataBpArmSpec);
      ClearSpec.Clear := True;
      ClearSpec.Slot  := Bp.Slot;
      var Slot: Integer;
      var Reason: string;
      FDebugger.ApplyDataBreakpointCommand(ClearSpec, Slot, Reason);
    end;
    FDataBreakpoints.Delete(I);

    if (HitAddress <> 0) and (HitAddress = Bp.Address) then
      FStaleDataBpNote := Format('STALE: the frame that owned %s has exited, so this ' +
        'hit was on reused stack, not on the variable; the data breakpoint has been ' +
        'removed', [Shown]);

    if Assigned(FOnDataBpRemoved) then
      FOnDataBpRemoved(Bp, Format('data breakpoint on %s removed: the stack frame that ' +
        'owned it (thread %d) has exited, so its address is now reused stack',
        [Shown, Bp.Frame.ThreadId]));
  end;
end;

function TDebugSession.WidthFittingAddress(Addr: UInt64; Preferred: Integer): Integer;
begin
  if not (Preferred in [1, 2, 4, 8]) then
    Preferred := 8;
  Result := Preferred;
  while (Result > 1) and ((Addr mod UInt64(Result)) <> 0) do
    Result := Result div 2;
end;

function TDebugSession.IsBareIdentifier(const Expr: string): Boolean;
begin
  var S := Trim(Expr);
  if S = '' then
    Exit(False);
  if not CharInSet(S[1], ['A'..'Z', 'a'..'z', '_']) then
    Exit(False);
  for var I := 2 to Length(S) do
    if not CharInSet(S[I], ['A'..'Z', 'a'..'z', '0'..'9', '_']) then
      Exit(False);
  Result := True;
end;

function TDebugSession.AddressExpressionFor(const Expr: string): string;
begin
  var S := Trim(Expr);
  if (S <> '') and (S[1] = '@') then
    Result := S
  else
    Result := '@(' + S + ')';
end;

function TDebugSession.TryEvaluateAddress(const Expr: string; FrameIndex: Integer;
  ThreadId: Cardinal; out Addr: UInt64; out ErrMsg: string): Boolean;
begin
  Addr   := 0;
  ErrMsg := '';
  var Ev := EvaluateForFrame(Expr, FrameIndex, ThreadId, {AllowCalls} False);
  if not (Ev.Success and Ev.IsValid) then begin
    ErrMsg := Format('%s could not be evaluated to an address', [Expr]);
    if Ev.ErrorText <> '' then
      ErrMsg := ErrMsg + ' -- ' + Ev.ErrorText;
    Exit(False);
  end;
  if Ev.RawValue = 0 then begin
    ErrMsg := Format('%s evaluates to nil, which is not an address to watch', [Expr]);
    Exit(False);
  end;
  Addr   := Ev.RawValue;
  Result := True;
end;

// The three rules below live in TVariableExpander, which has every dependency
// they need -- the debuggee, the runtime RTTI, the type tables and the
// expansion table -- and which builds the rows that most need them: a field of
// an expanded object, an element of an array. Answering them here as well would
// mean two implementations of "where are this value's bytes", and the two would
// drift. These are the session's face on them; SyncExpander has already pointed
// the expander at the current debugger and providers.
function TDebugSession.PayloadAddress(TypeKind: Byte; const TypeHint: string; RawValue: UInt64): UInt64;
begin
  SyncExpander;
  Result := FExpander.PayloadAddress(TypeKind, TypeHint, RawValue);
end;

function TDebugSession.NamedTypeByteSize(const TypeName: string; PtrSize: Integer): Integer;
begin
  Result := FExpander.NamedTypeByteSize(TypeName, PtrSize);
end;

function TDebugSession.ValueByteSize(TypeKind: Byte; const TypeHint: string;
  Address, DataAddress: UInt64; Handle: TVarHandle): UInt64;
begin
  SyncExpander;
  Result := FExpander.ValueByteSize(TypeKind, TypeHint, Address, DataAddress, Handle);
end;

function TDebugSession.WatchWidthForType(const TypeHint: string;
  TypeKind: Byte): Integer;
const
  // Delphi TTypeKind ordinals whose STORAGE is one pointer: the variable itself
  // holds a reference. Watching it answers "when is this reference reassigned",
  // which is the only thing a hardware slot can answer about them.
  TK_CLASS_    = 7;
  TK_LSTRING   = 10;
  TK_WSTRING   = 11;
  TK_INTERFACE_= 15;
  TK_DYNARRAY  = 17;
  TK_USTRING   = 18;
  TK_CLASSREF  = 19;
  TK_POINTER   = 20;
var
  PtrSize: Integer;
begin
  PtrSize := 8;
  if FDebugger <> nil then
    PtrSize := FDebugger.TargetLayout.PointerSize;

  // One list, shared with ValueByteSize (NamedTypeByteSize). `Extended` comes
  // back as 10 on Win32 from there and is refused below, which is the correct
  // outcome: no hardware watchpoint width fits it.
  Result := NamedTypeByteSize(TypeHint, PtrSize);
  // Before the size of the type: for a class that is the size of the OBJECT.
  var Kind := TypeKind;
  if (Kind = 0) and (FDebugInfo <> nil) and (TypeHint <> '') then
    Kind := FDebugInfo.LookupTypeKind(TypeHint);
  if (Result = 0) and (Kind in [TK_CLASS_, TK_LSTRING, TK_WSTRING, TK_INTERFACE_,
                                TK_DYNARRAY, TK_USTRING, TK_CLASSREF, TK_POINTER]) then
    Result := PtrSize;
  if Result = 0 then begin
    var Sz: Integer;
    if (FDebugInfo <> nil) and FDebugInfo.GetTypeSize(TypeHint, Sz) and (Sz > 0) then
      Result := Sz;
  end;
  // Anything the hardware cannot express is NOT rounded down to a slot that
  // would watch part of the variable and part of its neighbour.
  if not (Result in [1, 2, 4, 8]) then
    Result := 0;
end;

function TDebugSession.GetDataBreakpointInfo(const Name: string; FrameIndex: Integer;
  ThreadId: Cardinal; AsAddress: Boolean; RequestedBytes: Integer): TDataBpTargetInfo;
const
  LITERAL_ADDRESS = 'literal address';
var
  Tid: Cardinal;

  procedure Refuse(const AReason: string);
  begin
    Result.CanWatch := False;
    Result.Reason   := AReason;
  end;

  // A literal address: "$hex", "0xhex", or a plain decimal.
  function TryParseLiteral(const S: string; out V: UInt64): Boolean;
  begin
    var Norm := S;
    if (Norm <> '') and (Norm[1] = '$') then
      // already Delphi hex syntax
    else if (Length(Norm) > 2) and (Norm[1] = '0') and CharInSet(Norm[2], ['x', 'X']) then
      Norm := '$' + Copy(Norm, 3, MaxInt)
    else if not ((Norm <> '') and CharInSet(Norm[1], ['0'..'9'])) then
      Exit(False);
    Result := TryStrToUInt64(Norm, V);
  end;

  procedure FillModule(Addr: UInt64);
  begin
    for var M in GetModules do
      if (M.Size > 0) and (Addr >= M.Base) and (Addr < M.Base + M.Size) then begin
        Result.ModuleName := M.Name;
        Result.Rva        := Addr - M.Base;
        Break;
      end;
  end;

  procedure ScopeToFrame(const Frame: TStackFrame; OwnerTid: Cardinal);
  begin
    Result.Kind              := dbsLocal;
    Result.Frame.Scoped      := True;
    Result.Frame.ThreadId    := OwnerTid;
    Result.Frame.FrameBase   := Frame.FrameRBP;
    Result.Frame.FuncEntryVA := Frame.FuncEntryVA;
  end;

  // Shared tail for every target that resolved to a plain address: the caller's
  // width if it named one (refusing a misalignment rather than narrowing behind
  // its back), otherwise the widest one that fits the address.
  procedure AcceptAddress(Addr: UInt64; TypeWidth: Integer;
    const Shown, How: string);
  begin
    var Width := RequestedBytes;
    if Width in [1, 2, 4, 8] then begin
      if (Addr mod UInt64(Width)) <> 0 then begin
        Refuse(Format('$%x is not aligned to the %d bytes requested', [Addr, Width]));
        Exit;
      end;
    end
    else begin
      var Preferred := TypeWidth;
      if not (Preferred in [1, 2, 4, 8]) then
        Preferred := FDebugger.TargetLayout.PointerSize;
      Width := WidthFittingAddress(Addr, Preferred);
    end;

    Result.CanWatch    := True;
    Result.Kind        := dbsAddress;
    Result.Address     := Addr;
    Result.SizeBytes   := Width;
    Result.DisplayName := Shown;
    FillModule(Addr);
    Result.Description := Format('%s: %d bytes at $%x (%s)', [Shown, Width, Addr, How]);
    // An expression can name a cell of the stack as well as a variable can.
    var Owner:    TStackFrame;
    var OwnerTid: Cardinal;
    if (How <> LITERAL_ADDRESS) and (FindStackOwner(Addr, Tid, Owner, OwnerTid) = soFrame) then
      ScopeToFrame(Owner, OwnerTid);
  end;

begin
  Result := Default(TDataBpTargetInfo);
  // The access types that genuinely exist on this CPU. `read` is absent on
  // purpose and must never be added: x86/x64 has no read-only watchpoint, and
  // advertising one would promise a filter the hardware cannot apply.
  Result.AccessWrite     := True;
  Result.AccessReadWrite := True;
  Result.ReadWriteCaveat := 'no read-only watchpoint on this CPU -- ' +
    '"readWrite" also fires on writes';

  var Expr := Trim(Name);
  if Expr = '' then begin
    Refuse('no variable name given');
    Exit;
  end;
  if (FDebugger = nil) or (FState <> dsStopped) then begin
    Refuse('data breakpoints can only be resolved while the target is stopped');
    Exit;
  end;

  Tid := ThreadId;
  if Tid = 0 then
    Tid := FStopTid;

  // A literal address is unambiguous and needs no frame at all.
  var LitAddr: UInt64;
  if TryParseLiteral(Expr, LitAddr) then begin
    AcceptAddress(LitAddr, 0, Format('$%x', [LitAddr]), LITERAL_ADDRESS);
    Exit;
  end;

  // The caller says this expression IS an address (DAP's asAddress). Its VALUE
  // is the target, whatever it looks like -- no symbol lookup, no @ rewriting.
  if AsAddress then begin
    var EvAddr: UInt64;
    var EvErr:  string;
    if not TryEvaluateAddress(Expr, FrameIndex, Tid, EvAddr, EvErr) then begin
      Refuse(EvErr);
      Exit;
    end;
    AcceptAddress(EvAddr, 0, Expr, 'computed address');
    Exit;
  end;

  // Make sure the frame cache holds the thread the caller means, so FrameIndex
  // resolves against the right stack (a frame index is only meaningful together
  // with its thread).
  if (Tid = FStopTid) and (Length(FLastFrames) = 0) then
    GetCallStack;
  SelectFrame(FrameIndex, Tid);
  try
    var LV: TLocalValue;
    if FDebugger.EvaluateLocalName(Expr, LV) then begin
      Result.Kind := dbsLocal;
      if LV.Unavailable <> '' then begin
        Refuse(Format('%s has no address here: %s', [Expr, LV.Unavailable]));
        Exit;
      end;
      if LV.RegId > 0 then begin
        Refuse(Format('%s is held in a register in this frame, so it has no address ' +
          'a hardware watchpoint could watch', [Expr]));
        Exit;
      end;
      if (FrameIndex < 0) or (FrameIndex >= Length(FLastFrames)) then begin
        Refuse('no such stack frame');
        Exit;
      end;
      var ViaRef   := LV.SlotAddress <> 0;
      var OwnerTid := Tid;
      var OnStack  := True;
      var Frm      := Default(TStackFrame);
      if ViaRef then begin
        // The variable outlives the routine it was passed to: what counts is
        // the frame it is in, if it is in one.
        case FindStackOwner(LV.Address, Tid, Frm, OwnerTid) of
          soNotOnStack: OnStack := False;
          soUnknown:
            begin
              Refuse(Format('%s refers to $%x, on a stack but in no frame that could be found, so the ' +
                'watchpoint could not be retired when that frame exits', [Expr, LV.Address]));
              Exit;
            end;
        end;
      end
      else begin
        Frm.FrameRBP     := FLastFrames[FrameIndex].FrameRBP;
        Frm.FuncEntryVA  := FLastFrames[FrameIndex].FuncEntryVA;
        Frm.FunctionName := FLastFrames[FrameIndex].FunctionName;
      end;
      if OnStack and (Frm.FrameRBP = 0) then begin
        Refuse(Format('the frame holding %s has no frame pointer, so the watchpoint ' +
          'could not be retired when the frame exits', [Expr]));
        Exit;
      end;

      var Addr := LV.Address;
      if Addr = 0 then begin
        Refuse(Format('%s has no address in this frame', [Expr]));
        Exit;
      end;

      var Width := WatchWidthForType(LV.TypeHint, LV.TypeKind);
      if Width = 0 then begin
        Refuse(Format('cannot watch %s: its type (%s) has no 1/2/4/8-byte width a ' +
          'hardware watchpoint can express', [Expr, LV.TypeHint]));
        Exit;
      end;
      if (Addr mod UInt64(Width)) <> 0 then begin
        Refuse(Format('the address of %s ($%x) is not aligned to its %d-byte width',
          [Expr, Addr, Width]));
        Exit;
      end;

      Result.CanWatch    := True;
      Result.Kind        := dbsAddress;
      Result.Address     := Addr;
      Result.SizeBytes   := Width;
      Result.DisplayName := Expr;
      FillModule(Addr);
      if not OnStack then begin
        Result.Description := Format('%s: %s, %d bytes at $%x (the variable passed by reference)',
          [Expr, LV.TypeHint, Width, Addr]);
        Exit;
      end;
      ScopeToFrame(Frm, OwnerTid);
      var Where := Frm.FunctionName;
      if Where = '' then
        Where := Format('frame %d', [FrameIndex]);
      Result.Description := Format('%s: %s, %d bytes at $%x (local of %s on thread %d)',
        [Expr, LV.TypeHint, Width, Addr, Where, OwnerTid]);
      if ViaRef then
        Result.Description := Result.Description + ' [the variable passed by reference]';
      Exit;
    end;

    var GV: TLocalValue;
    if FDebugger.EvaluateGlobalName(Expr, GV) and (GV.Address <> 0) then begin
      var GWidth := WatchWidthForType(GV.TypeHint, GV.TypeKind);
      if GWidth = 0 then begin
        Refuse(Format('cannot watch %s: its type (%s) has no 1/2/4/8-byte width a ' +
          'hardware watchpoint can express', [Expr, GV.TypeHint]));
        Exit;
      end;
      if (GV.Address mod UInt64(GWidth)) <> 0 then begin
        Refuse(Format('the address of %s ($%x) is not aligned to its %d-byte width',
          [Expr, GV.Address, GWidth]));
        Exit;
      end;
      Result.CanWatch    := True;
      Result.Kind        := dbsGlobal;
      Result.Address     := GV.Address;
      Result.SizeBytes   := GWidth;
      Result.DisplayName := Expr;
      FillModule(GV.Address);
      Result.Description := Format('%s: %s, %d bytes at $%x (global)',
        [Expr, GV.TypeHint, GWidth, GV.Address]);
      Exit;
    end;

    // Not a symbol. If it is a bare identifier there is nothing left to try --
    // an unknown name must not be silently reinterpreted as arithmetic. Anything
    // else is an expression, and its own storage (or the address it yields) is
    // a legitimate watch target: `Arr[High(Arr)]` for the last element,
    // `@Arr[0]` for the buffer's first byte, `PByte(@Arr[0]) - 1` for the byte
    // BEFORE it -- the classic "who is writing past my array" hunt.
    if IsBareIdentifier(Expr) then begin
      Refuse('unresolved symbol: ' + Expr);
      Exit;
    end;

    var ExprAddr: UInt64;
    var ExprErr:  string;
    if not TryEvaluateAddress(AddressExpressionFor(Expr), FrameIndex, Tid,
             ExprAddr, ExprErr) then begin
      Refuse(ExprErr);
      Exit;
    end;

    // The width comes from what the expression DENOTES, when that is known: for
    // `Arr[I]` the element type, so watching one element does not spill into the
    // next. An address the user spelled with @ denotes no storage of its own,
    // so it falls through to the address-fitted width.
    var TypeWidth := 0;
    if not ((Expr <> '') and (Trim(Expr)[1] = '@')) then begin
      var Denoted := EvaluateForFrame(Expr, FrameIndex, Tid, {AllowCalls} False);
      if Denoted.Success and Denoted.IsValid then
        TypeWidth := WatchWidthForType(Denoted.TypeName, 0);
    end;
    AcceptAddress(ExprAddr, TypeWidth, Expr, 'expression');
  finally
    ClearFrame;
  end;
end;

procedure TDebugSession.RemoveAllBreakpoints;
begin
  // Post an empty spec per known source file FIRST so the engine clears the
  // planted INT3s. The old code cleared the lists before iterating them, so it
  // posted nothing and the breakpoints stayed planted in the target.
  if FDebugger <> nil then begin
    for var KV in FBpSpecs do begin
      var Cmd: TCommand;
      Cmd.Kind              := ckSetBreakpoints;
      Cmd.BpSpec            := Default(TBpSpec);
      Cmd.BpSpec.SourceFile := KV.Value.SourceFile;  // empty Lines => clear the file
      FDebugger.PostCommand(Cmd);
    end;
    // Address breakpoints: one empty-Rvas clear command per module that
    // currently owns one, same reasoning as the source-file loop above.
    var AddrModules := TDictionary<string, Byte>.Create;
    try
      for var Bp in FBreakpoints do
        if Bp.Kind = bkAddress then
          AddrModules.AddOrSetValue(Bp.ModuleName, 0);
      for var ModName in AddrModules.Keys do begin
        var Cmd: TCommand;
        Cmd.Kind                  := ckSetAddressBreakpoints;
        Cmd.AddrBpSpec            := Default(TAddrBpSpec);
        // Translate to the engine's own '' sentinel for the main exe -- see
        // EngineModuleNameFor.
        Cmd.AddrBpSpec.ModuleName := EngineModuleNameFor(ModName);  // empty Rvas => clears the module
        FDebugger.PostCommand(Cmd);
      end;
    finally
      AddrModules.Free;
    end;
  end;
  FBreakpoints.Clear;
  FPendingBps.Clear;
  FBpSpecs.Clear;
  FBpVerified.Clear;
end;

function TDebugSession.DefaultFrameIndexFor(
  const Frames: TArray<TStackFrame>): Integer;
begin
  // An ordinary stop is where the user put it: the stopped RIP is the answer.
  Result := 0;
  if not FStoppedOnException then
    Exit;
  // An exception stop is not. The thread is parked wherever the exception was
  // delivered -- inside the RTL's raise machinery for a Delphi `raise`, inside
  // OS code for a hardware fault -- and none of that has user locals. The frame
  // that does is the nearest one BELOW it with a source file, and "has a source
  // file" is a property of the frame, not a guess about intent.
  //
  // Note what this deliberately does NOT do: it does not remove the frames above
  // it. The fault frame stays in the call stack, because it is the one thing the
  // user opened the debugger for; it simply is not where locals come from.
  for var I := 0 to High(Frames) do
    if Frames[I].SourceFile <> '' then
      Exit(I);
  // No frame has source at all. Answering with the top frame is honest -- it is
  // the frame the thread is actually in -- and it is what an ordinary stop does.
end;

procedure TDebugSession.SetLastFrames(const Frames: TArray<TStackFrame>;
  Tid: Cardinal);
begin
  FLastFrames    := Frames;
  FLastFramesTid := Tid;
  // A default frame only means anything for the STOPPED thread: it exists
  // because that thread's top frame can be the raise/fault site rather than the
  // code that has the locals. Another thread's walk has no such top frame, and
  // its frame 0 is a perfectly ordinary frame.
  if Tid = FStopTid then
    FDefaultFrameIndex := DefaultFrameIndexFor(Frames)
  else
    FDefaultFrameIndex := 0;
end;

function TDebugSession.ApplyDefaultFrame: Boolean;
begin
  Result := False;
  if FDebugger = nil then
    Exit;
  if Length(FLastFrames) = 0 then
    GetCallStack;   // fills the cache AND recomputes the default index
  var Idx := FDefaultFrameIndex;
  if (Idx < 0) or (Idx > High(FLastFrames)) then
    Exit;
  // Index 0 STILL needs the retarget when the reported stack was TRIMMED, which
  // is exactly the case at a Delphi raise: reported frame 0 is the raise site,
  // several frames above the raw stopped context. This used to exit early on
  // Idx = 0 -- correct only while nothing was ever trimmed, and it served NO
  // locals at all the moment trimming came back, because the engine stayed on
  // the raw context: a nameless kernelbase frame with nothing to decode.
  // A frame with no frame pointer cannot have its locals decoded. Leaving the
  // engine on the raw stopped context is a refusal; pointing it at a frame whose
  // base is unknown would decode SOMETHING at a wrong address and present it.
  if FLastFrames[Idx].FrameRBP = 0 then
    Exit;
  FDebugger.SetActiveFrame(FLastFrames[Idx].FrameRBP, FLastFrames[Idx].FuncEntryVA,
    FLastFrames[Idx].FunctionName, FLastFrames[Idx].IP);
  Result := True;
end;

function TDebugSession.StoppedOnDelphiRaise: Boolean;
begin
  Result := FStoppedOnException and (FDebugger <> nil) and
    FDebugger.LastExceptionIsDelphiRaise;
end;

function TDebugSession.ResolveEffectiveStop(const SourceFile: string;
  SourceLine: Integer; out EffFile: string; out EffLine: Integer): Boolean;
begin
  EffFile := SourceFile;
  EffLine := SourceLine;
  Result  := EffFile <> '';
  if Result or (FDebugger = nil) then
    Exit;
  // Exception raised in RTL plumbing: walk to the first frame with source.
  var Frames := FResolver.TrimRaisePlumbing(FDebugger.GetStackFrames, StoppedOnDelphiRaise);
  SetLastFrames(Frames, FStopTid);
  for var F in Frames do
    if F.SourceFile <> '' then begin
      EffFile := F.SourceFile;
      EffLine := F.SourceLine;
      Exit(True);
    end;
end;

procedure TDebugSession.HandleTargetStopped(Reason: TStopReason;
  const SourceFile: string; SourceLine: Integer);
begin
  var Guard := InteractiveWait;  // bound symbol-index waits during the stop (F14)
  FFrameSelected := False;       // a fresh stop clears any prior frame selection
  FSelectedFrameIndex := -1;
  if FDebugger <> nil then
    FDebugger.ClearActiveFrame;
  SetLength(FLastFrames, 0);
  FLastFramesTid     := 0;
  // Recomputed by SetLastFrames as soon as this stop's stack is walked, which
  // happens below in ResolveEffectiveStop or at the first GetCallStack.
  FDefaultFrameIndex := 0;
  FExpander.Reset;             // expansion handles are valid only within a stop
  FStoppedOnException := Reason = srException;
  FStopReason := Reason;
  if FProfiler.Active then
    FProfiler.StopReported;
  if FContinueAfterEntry and (Reason = srEntry) then begin
    FContinueAfterEntry := False;
    ContinueExecution;
    Exit;
  end;
  // Only a breakpoint stop can carry one, and HandleBpHit assigns it (empty or
  // not) on every breakpoint it decides. Clearing here stops one leaking into the
  // next step or exception stop.
  if Reason <> srBreakpoint then
    FBpConditionError := '';
  EnsureRtti;
  if FDebugger <> nil then begin
    FLoader.EnsureModuleForPC(FDebugger.GetRegisters.Pc);  // load DLL/BPL symbols at the stop
    FStopTid := FDebugger.GetStoppedThreadId;
  end;

  var EffFile: string;
  var EffLine: Integer;
  ResolveEffectiveStop(SourceFile, SourceLine, EffFile, EffLine);

  SetState(dsStopped);
  Inc(FStopGeneration);

  // Settle the DEFAULT frame here, at the stop, rather than letting each
  // consumer work it out: DAP, MCP and the session API must all answer for the
  // same frame, and a rule re-derived in three places is a rule that drifts.
  // Only an exception stop can need it (see DefaultFrameIndexFor), and only
  // when the stack has not already been walked above -- an ordinary stop pays
  // nothing. GetCallStack refuses before dsStopped, so it goes after SetState.
  if FStoppedOnException and (Length(FLastFrames) = 0) then
    GetCallStack;

  // A stop is the only moment a stack can be read, so it is the only moment a
  // frame-scoped watchpoint can be found stale. Do it BEFORE the stop is
  // reported: when the stale watchpoint is what caused this very stop, the
  // description must say the hit landed on reused stack.
  PruneStaleDataBreakpoints;

  if Assigned(FOnStopped) then begin
    var Info: TStopInfo;
    Info.Reason      := Reason;
    Info.SourceFile  := EffFile;
    Info.SourceLine  := EffLine;
    Info.FunctionName := '';
    if FDebugger <> nil then begin
      var FnName: string;
      var SrcFile: string;
      var Ln: Integer;
      if GetCurrentLocation(FnName, SrcFile, Ln) then
        Info.FunctionName := FnName;
    end;
    Info.OsThreadId  := FStopTid;
    if (Reason = srException) and (FDebugger <> nil) then
      Info.ExceptionDescription := FDebugger.LastExceptionDesc;
    if Reason = srDataBreakpoint then
      Info.DataBreakpointDescription := BuildDataBreakpointDescription;
    Info.BreakpointConditionError := FBpConditionError;
    FOnStopped(Info);
  end;
end;

procedure TDebugSession.HandleTargetExited(ExitCode: Integer);
begin
  SetState(dsExited);
  Inc(FStopGeneration);
  FRunDeadline := 0;
  // Before anybody is told: a front end that reacts to the exit reads the
  // results of the collection from its database. The engine still answers for
  // the hits it recorded.
  if FProfiler.Active then
    FProfiler.ProcessExited(ExitCode);
  if Assigned(FOnExited) then
    FOnExited(ExitCode);
  // Nothing of the process is left to analyse, and the maps below share their
  // routine names with the readers that are about to go.
  FCodeAnalysis.Clear;
  FLineProbes.ProcessGone;
  // The main exe AND every runtime BPL keep their own binary memory-mapped for
  // the loader's whole life (embedded TD32). On an attach the session outlives
  // the target, so those mappings lock each file on disk and block a rebuild
  // until the server exits. Release them now that the process is gone; a later
  // launch/attach reloads fresh readers from the new module-load events.
  if FLoader <> nil then begin
    FLoader.ReleaseMainSymbolMapping;
    FLoader.ReleaseModuleSymbolMappings;
  end;
end;

procedure TDebugSession.HandleTargetOutput(const Text: string);
begin
  FDebuggeeOutput.Add(Text);
  if Assigned(FOnOutput) then
    FOnOutput(okDebuggee, Text);
end;

// What the engine says about itself (a step's isolation released, ...): the
// debugger's own output, never the program's.
procedure TDebugSession.HandleEngineNotice(const Text: string);
begin
  FDebuggerOutput.Add(Text);
  if Assigned(FOnOutput) then
    FOnOutput(okNotice, Text);
end;

const
  // Entries kept between two drains of the exception log. Generous for an agent
  // that drains after every action; small enough that a raise in a tight loop
  // costs a bounded amount of memory (a logStack entry carries a whole stack).
  EXCEPTION_LOG_CAPACITY = 1000;

// "[Exception] Class: Message at $address", then for logStack one indented line
// per frame -- the text the engine used to write itself.
function FormatLoggedException(const Entry: TLoggedException): string;
begin
  var Desc := Entry.ExceptionClass;
  if Entry.Message <> '' then
    Desc := Desc + ': ' + Entry.Message;
  Result := Format('[Exception] %s at $%x', [Desc, Entry.Address]);
  for var Frame in Entry.Frames do begin
    var Where := Frame.FunctionName;
    if Frame.SourceFile <> '' then
      Where := Format('%s (%s:%d)', [Frame.FunctionName, ExtractFileName(Frame.SourceFile), Frame.SourceLine]);
    Result := Result + sLineBreak + '    ' + Where;
  end;
end;

// A `log` / `logStack` exception rule matched. The entry is kept as data for a
// client that drains it (MCP `get_exception_log`), and the same report goes out
// as text with the logpoints: it is output the user's own rules asked for, about
// the program, and not the program's own stdout it used to be mixed into.
procedure TDebugSession.HandleExceptionLogged(const Entry: TLoggedException);
begin
  Inc(FExceptionLogSeq);
  var Numbered := Entry;
  Numbered.Sequence := FExceptionLogSeq;
  if FExceptionLog.Count >= EXCEPTION_LOG_CAPACITY then begin
    FExceptionLog.Delete(0);
    Inc(FExceptionLogDropped);
  end;
  FExceptionLog.Add(Numbered);

  var Text := FormatLoggedException(Numbered);
  FDebuggerOutput.Add(Text);
  if Assigned(FOnOutput) then
    FOnOutput(okLogPoint, Text);
end;

// Called by the engine when a planted breakpoint fires. Delegates the condition /
// hit-count / logpoint decision to the shared evaluator; on a logpoint it emits the
// rendered text to the debugger-output buffer and resumes. Returns True to stop,
// False to silently resume.
function TDebugSession.HandleBpHit(const BP: TBreakpointRec): Boolean;
begin
  // A conditional / logpoint hit can fire before any frontend request has forced
  // the main .rsm to load; the condition/log expression evaluator needs it.
  EnsureMainRsm;
  EnsureRtti;
  FBpEval.Debugger  := FDebugger;
  FBpEval.Rtti      := FRtti;
  FBpEval.DebugInfo := FDebugInfo;
  FBpEval.Readers   := Readers;
  FBpConditionError := '';
  var LogText: string;
  var ConditionError: string;
  case FBpEval.Decide(BP.Condition, BP.HitCondition, BP.LogMessage, BP.HitCount,
         LogText, ConditionError) of
    bpStop: begin
      // Carried to the stop report so the frontend can name the reason inline.
      // The console line is emitted once per breakpoint per session: the stop
      // repeats as long as the user keeps continuing, the explanation need not.
      FBpConditionError := ConditionError;
      if ConditionError <> '' then begin
        var Key := IntToHex(BP.VA, 16) + '|' + BP.Condition;
        if not FAnnouncedBadConditions.ContainsKey(Key) then begin
          FAnnouncedBadConditions.Add(Key, True);
          FDebuggerOutput.Add(ConditionError);
          if Assigned(FOnOutput) then
            FOnOutput(okNotice, ConditionError);
        end;
      end;
      Result := True;
    end;
    bpLog: begin
      FDebuggerOutput.Add(LogText);
      // A logpoint message is the USER's, not the debugger's: it goes where the
      // program's own output goes, not into the diagnostics channel. It stays
      // in FDebuggerOutput as well, because the MCP `get_debugger_output` tool
      // is documented as returning logpoint messages AND debugger notices.
      if Assigned(FOnOutput) then
        FOnOutput(okLogPoint, LogText);
      Result := False;
    end;
  else
    Result := False;   // bpResume
  end;
end;

function TDebugSession.HaveBreakpoints: Boolean;
begin
  Result := (FBreakpoints.Count > 0) or (FPendingBps.Count > 0) or (FBpSpecs.Count > 0);
end;

// True when the module owns the source file of any pending breakpoint spec, so it
// is worth eager-loading its symbols. ContainsSourceFile is authoritative for the
// frontend's module subclass (DAP's TDllModule: PACKAGEINFO / MAP index).
function TDebugSession.ModuleOwnsPendingBreakpoint(Module: TModuleSymbols): Boolean;
begin
  Result := False;
  for var Spec in FBpSpecs.Values do
    if Module.ContainsSourceFile(Spec.SourceFile) then
      Exit(True);
end;

// Fired by FLoader after a runtime module's TD32 (its line table) loads; re-post
// every stored spec so a breakpoint set before the module was present binds.
procedure TDebugSession.HandleModuleSymbolsLoaded(Module: TModuleSymbols);
begin
  // The module has providers it did not have a moment ago: whatever was
  // concluded about it without them is worked out again on the next question.
  if Module <> nil then
    FCodeAnalysis.ForgetModule(Module.Base);
  RepostBreakpoints;
  if Assigned(FOnModuleSymbolsLoadedHook) then
    FOnModuleSymbolsLoadedHook(Module);
end;

procedure TDebugSession.HandleLoaderConsole(const Msg: string);
begin
  FDebuggerOutput.Add(Msg);
  if Assigned(FOnOutput) then
    FOnOutput(okDebugger, Msg);
end;

procedure TDebugSession.RepostBreakpoints;
begin
  if FDebugger = nil then
    Exit;
  for var KV in FBpSpecs do begin
    var Cmd: TCommand;
    Cmd.Kind   := ckSetBreakpoints;
    Cmd.BpSpec := KV.Value;
    FDebugger.PostCommand(Cmd);
  end;
  // A repost happens when a module's symbols just became available; a line that
  // could not resolve before may resolve now -> tell a subscribed frontend to
  // re-colour its gutter.
  NotifyBreakpointFlips;
end;

function TDebugSession.ResolveModuleForAddress(Address: UInt64;
  out ModuleName: string; out ModuleBase: UInt64): Boolean;
begin
  ModuleName := '';
  ModuleBase := 0;
  for var M in GetModules do
    if (M.Base <> 0) and (M.Size > 0) and
       (Address >= M.Base) and (Address < M.Base + M.Size) then begin
      ModuleName := M.Name;
      ModuleBase := M.Base;
      Exit(True);
    end;
  Result := False;
end;

function TDebugSession.EngineModuleNameFor(const FriendlyModuleName: string): string;
begin
  Result := FriendlyModuleName;
  for var M in GetModules do
    if M.IsMain and SameText(M.Name, FriendlyModuleName) then
      Exit('');
end;

function TDebugSession.HaveAddressBreakpoints: Boolean;
begin
  for var Bp in FBreakpoints do
    if Bp.Kind = bkAddress then
      Exit(True);
  Result := False;
end;

// Re-derives Verified/Address/Message for every stored address breakpoint
// against the CURRENT module table, then reposts each affected module's
// whole address-breakpoint set to the engine. Called after a module loads
// (rebind: the module may now resolve, possibly at a different base than
// last time) and after one unloads (the engine has already unplanted --
// HandleUnloadDll removes any breakpoint whose VA falls in the unloaded
// range regardless of kind -- so this only needs to flip Verified off and
// leave the identity in place for a later reload).
procedure TDebugSession.RepostAddressBreakpoints(const ExtraModule: string = '');
begin
  if FDebugger = nil then
    Exit;
  var Modules := GetModules;
  var ByModule := TDictionary<string, TList<Integer>>.Create;
  try
    for var I := 0 to FBreakpoints.Count - 1 do begin
      if FBreakpoints[I].Kind <> bkAddress then
        Continue;
      var Key := FBreakpoints[I].ModuleName;
      if not ByModule.ContainsKey(Key) then
        ByModule.Add(Key, TList<Integer>.Create);
      ByModule[Key].Add(I);
    end;
    // A module whose LAST address breakpoint was just removed no longer has
    // any FBreakpoints entry to derive it from; seed it explicitly so the
    // clear command below still reaches the engine.
    if (ExtraModule <> '') and not ByModule.ContainsKey(ExtraModule) then
      ByModule.Add(ExtraModule, TList<Integer>.Create);

    for var KV in ByModule do begin
      var ModBase: UInt64 := 0;
      var Loaded := False;
      for var M in Modules do
        if SameText(M.Name, KV.Key) and (M.Base <> 0) then begin
          ModBase := M.Base;
          Loaded  := True;
          Break;
        end;

      for var Idx in KV.Value do begin
        var Bp := FBreakpoints[Idx];
        Bp.Verified := Loaded;
        if Loaded then begin
          Bp.Address := ModBase + Bp.Rva;
          Bp.Message := '';
        end else
          Bp.Message := Format('Module "%s" is not currently loaded.', [Bp.ModuleName]);
        FBreakpoints[Idx] := Bp;
      end;

      var Spec: TAddrBpSpec;
      // The engine's own sentinel for "the main exe" is '' (matching FDllBases,
      // which never holds an entry for it) -- translate the friendly name
      // (what FBreakpoints/reporting use) at this one boundary.
      Spec.ModuleName := EngineModuleNameFor(KV.Key);
      SetLength(Spec.Rvas,          KV.Value.Count);
      SetLength(Spec.Conditions,    KV.Value.Count);
      SetLength(Spec.HitConditions, KV.Value.Count);
      SetLength(Spec.LogMessages,   KV.Value.Count);
      for var J := 0 to KV.Value.Count - 1 do begin
        var Bp := FBreakpoints[KV.Value[J]];
        Spec.Rvas[J]          := Bp.Rva;
        Spec.Conditions[J]    := Bp.Condition;
        Spec.HitConditions[J] := Bp.HitCondition;
        Spec.LogMessages[J]   := Bp.LogMessage;
      end;
      var Cmd: TCommand;
      Cmd.Kind       := ckSetAddressBreakpoints;
      Cmd.AddrBpSpec := Spec;
      FDebugger.PostCommand(Cmd);
    end;
  finally
    for var L in ByModule.Values do
      L.Free;
    ByModule.Free;
  end;
end;

function TDebugSession.SetAddressBreakpoint(Address: UInt64;
  const Condition, HitCondition, LogMessage: string): TSessionBreakpoint;
begin
  Result := Default(TSessionBreakpoint);
  Result.Kind         := bkAddress;
  Result.Address      := Address;
  Result.Condition    := Condition;
  Result.HitCondition := HitCondition;
  Result.LogMessage   := LogMessage;

  if FDebugger = nil then begin
    Result.Message := 'No active debug session -- launch or attach before setting an address breakpoint.';
    Exit;
  end;

  var ModuleName: string;
  var ModuleBase: UInt64;
  if not ResolveModuleForAddress(Address, ModuleName, ModuleBase) then begin
    Result.Message := Format(
      '0x%x is not inside any currently loaded module -- an address ' +
      'breakpoint cannot be attributed until the owning module is loaded.',
      [Address]);
    Exit;
  end;

  Result.ModuleName := ModuleName;
  Result.Rva         := Address - ModuleBase;
  Result.Id          := 'addr:' + ModuleName + ':' + IntToHex(Result.Rva, 1);
  Result.Verified    := True;

  // Idempotent: replace any prior entry with the SAME (module, rva) identity.
  for var I := FBreakpoints.Count - 1 downto 0 do
    if (FBreakpoints[I].Kind = bkAddress) and (FBreakpoints[I].Id = Result.Id) then
      FBreakpoints.Delete(I);
  FBreakpoints.Add(Result);

  RepostAddressBreakpoints;
end;

function TDebugSession.RemoveAddressBreakpoint(const Id: string): Boolean;
begin
  Result := False;
  var ModuleName := '';
  for var I := FBreakpoints.Count - 1 downto 0 do
    if (FBreakpoints[I].Kind = bkAddress) and (FBreakpoints[I].Id = Id) then begin
      ModuleName := FBreakpoints[I].ModuleName;
      FBreakpoints.Delete(I);
      Result := True;
      Break;   // ids are unique
    end;
  if Result then
    RepostAddressBreakpoints(ModuleName);
end;

// Writes the new verified state into the stored TSessionBreakpoint record. Records
// in the list are value types, so the whole record has to be read back, patched and
// re-assigned by index. Bp.Id uses the same 'lcasefile|line' formula as the flip key.
procedure TDebugSession.StoreVerifiedState(const BpId: string; Verified: Boolean);
begin
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if FBreakpoints[I].Id <> BpId then
      Continue;
    var Bp := FBreakpoints[I];
    Bp.Verified := Verified;
    FBreakpoints[I] := Bp;
    Exit;
  end;
end;

// The session-side half of the engine's refusal in TWinDebugger.PlantInt3 (see
// SourcePlantIsRefused there for what is refused and why). The engine keeps the
// program safe on its own; this only keeps the reported state honest, and only
// when the bytes can already be read -- which is the case for a breakpoint set
// at a stop, the way the MCP front end sets them. A breakpoint set before the
// process exists is reported from the symbols alone, as before, re-evaluated
// at the first module event (HandleDllLoaded), and the engine's notice says
// what happened to it.
//
// The addresses are the ENGINE's (IBreakpointPlacement.
// SourceBreakpointAddresses), not the line table's: the engine moves a
// breakpoint off a routine's entry and adds the copies of a line, and the
// verdict has to be about where the byte would really go. The line is refused
// only when every one of them is.
function TDebugSession.SourceLineLandsOnlyOnData(const SourceFile: string;
  Line: Integer): Boolean;
begin
  Result := False;
  if (FDebugger = nil) or (FDebugInfo = nil) then
    Exit;
  var Base := FDebugger.ImageBase;
  if Base = 0 then
    Exit;
  var Addresses: TArray<UInt64> := nil;
  var Placement: IBreakpointPlacement;
  if Supports(FDebugger, IBreakpointPlacement, Placement) then
    Addresses := Placement.SourceBreakpointAddresses(SourceFile, Line)
  else
    for var Rva in FDebugInfo.SourceLineToRvaCandidates(SourceFile, Line) do begin
      {$IFOPT Q+}{$DEFINE DBGSESS_RESTORE_Q}{$Q-}{$ENDIF}
      Addresses := Addresses + [Base + Rva];
      {$IFDEF DBGSESS_RESTORE_Q}{$Q+}{$UNDEF DBGSESS_RESTORE_Q}{$ENDIF}
    end;
  if Length(Addresses) = 0 then
    Exit;
  for var VA in Addresses do
    if not SourcePlantWouldBeRefused(VA) then
      Exit(False);
  Result := True;
end;

function TDebugSession.SourcePlantWouldBeRefused(VA: UInt64): Boolean;
begin
  var Reason: string;
  case HandleJudgePlant(VA, Reason) of
    pvPlant:
      Exit(False);
    pvRefuse:
      Exit(True);
  end;
  var FirstByte: Byte := 0;
  if FDebugger.ReadCodeMemoryAt(VA, @FirstByte, 1) <> 1 then
    Exit(False);   // not mapped (yet): nothing is known about this address
  Result := FirstByte = 0;
end;

function TDebugSession.ReadCodeForAnalysis(VA: UInt64; Buf: Pointer; Size: Integer): Integer;
begin
  if (FDebugger = nil) or (Size <= 0) then
    Exit(0);
  // Through the engine's code reader: the program's own bytes where a
  // breakpoint is planted, and a short read instead of a failure at the end
  // of a region.
  Result := Integer(FDebugger.ReadCodeMemoryAt(VA, Buf, NativeUInt(Size)));
end;

function TDebugSession.LookupModuleForAnalysis(VA: UInt64;
  out Info: TLiveModuleInfo): Boolean;
begin
  Info := Default(TLiveModuleInfo);
  if (FDebugger = nil) or (FLoader = nil) then
    Exit(False);
  var MainBase := FDebugger.ImageBase;
  if (MainBase <> 0) and (VA >= MainBase) and (VA - MainBase < FLoader.MainImageSize) then begin
    Info.Name      := LowerCase(ExtractFileName(FExePath));
    Info.Base      := MainBase;
    Info.Size      := FLoader.MainImageSize;
    Info.RvaShift  := 0;
    Info.Providers := FLoader.CodeMapProviders(nil);
    Exit(True);
  end;
  var Module := FLoader.ModuleForPC(VA);
  if Module = nil then
    Exit(False);
  var Lo, Hi: UInt64;
  if not FLoader.ModuleRvaRange(Module, Lo, Hi) then
    Exit(False);
  Info.Name      := Module.Name;
  Info.Base      := Module.Base;
  Info.Size      := Module.ImageSize;
  Info.RvaShift  := Lo;
  Info.Providers := FLoader.CodeMapProviders(Module);
  Result := True;
end;

// Runs on the engine's thread, inside its event loop (PlantInt3), and from
// SetBreakpoints. A defect in the analysis must cost the analysis and nothing
// else, so nothing it raises leaves this method.
function TDebugSession.HandleJudgePlant(VA: UInt64; out Reason: string): TPlantVerdict;
begin
  Reason := '';
  Result := pvNoAnalysis;
  if FCodeAnalysis = nil then
    Exit;
  try
    Result := FCodeAnalysis.JudgeAddress(VA, Reason);
  except
    on E: Exception do begin
      DapLog(Format('code analysis: the verdict for $%x raised %s: %s',
        [VA, E.ClassName, E.Message]));
      Reason := '';
      Result := pvNoAnalysis;
    end;
  end;
end;

function TDebugSession.HandlePlantCopies(VA: UInt64): TArray<UInt64>;
begin
  Result := nil;
  if FCodeAnalysis = nil then
    Exit;
  try
    Result := FCodeAnalysis.CopiesOf(VA);
  except
    on E: Exception do begin
      DapLog(Format('code analysis: the copies of $%x raised %s: %s',
        [VA, E.ClassName, E.Message]));
      Result := nil;
    end;
  end;
end;

function TDebugSession.SourceLineIsBindable(const SourceFile: string;
  Line: Integer): Boolean;
begin
  var Rva: UInt64;
  if not FDebugInfo.SourceLineToRva(SourceFile, Line, Rva) then
    Exit(False);
  Result := not SourceLineLandsOnlyOnData(SourceFile, Line);
end;

procedure TDebugSession.NotifyBreakpointFlips;
begin
  if FDebugInfo = nil then
    Exit;
  for var KV in FBpSpecs do begin
    var Spec := KV.Value;
    for var Line in Spec.Lines do begin
      var Key := LowerCase(ExtractFileName(Spec.SourceFile)) + '|' + IntToStr(Line);
      var Verified := SourceLineIsBindable(Spec.SourceFile, Line);
      var Prev := False;
      FBpVerified.TryGetValue(Key, Prev);
      if Verified = Prev then
        Continue;
      FBpVerified.AddOrSetValue(Key, Verified);
      // F22: FBreakpoints is what ListBreakpoints returns, and the MCP frontend
      // serialises that array verbatim. Without this write it stayed frozen at the
      // value computed when the breakpoint was SET, so a breakpoint in a package
      // loaded later was still reported unverified while it was planted and firing.
      // Both directions are stored: a module unload that makes the line stop
      // resolving must not leave a client believing the breakpoint is still live.
      StoreVerifiedState(Key, Verified);
      // BOTH directions. Reporting only the transition to verified told the user
      // the good news and never the bad: when the owning module unloaded, the
      // line stopped resolving and the gutter marker stayed solid -- the
      // debugger claiming a breakpoint was armed when it was not.
      if Assigned(FOnBreakpointChanged) then
        FOnBreakpointChanged(Spec.SourceFile, Line, Verified);
    end;
  end;
end;

procedure TDebugSession.HandleDllLoaded(const Name, Path: string;
  Base, ImageSize: UInt64);
begin
  var M := FLoader.RegisterModuleRecord(Name, Path, Base, ImageSize);
  ApplyModuleConfig(M, Name, Path);

  // A breakpoint set before the process existed was reported from the symbols
  // alone. The first module event is the first moment the executable's bytes can
  // be read, so re-evaluate once here: a line that lands only on data (see
  // SourceLineLandsOnlyOnData) flips to unverified before the program runs,
  // instead of staying a solid marker on a breakpoint the engine refused.
  if (not FInitialBindabilityChecked) and HaveBreakpoints and
     (FDebugger <> nil) and (FDebugger.ImageBase <> 0) then begin
    FInitialBindabilityChecked := True;
    NotifyBreakpointFlips;
  end;

  // Eagerly load a newly-loaded module's symbols ONLY when it actually owns a
  // pending breakpoint's source (so the breakpoint resolves + plants once the
  // module is in memory), then re-post the specs. Gating on ContainsSourceFile
  // (authoritative PACKAGEINFO/MAP-index via the frontend's TModuleSymbols
  // subclass) stops a many-package host from parsing every unrelated sidecar-
  // bearing BPL on each load -- the repost-storm / seq-timeout freeze class.
  if HaveBreakpoints and ModuleOwnsPendingBreakpoint(M) then begin
    FLoader.LoadModuleSymbols(M);
    RepostBreakpoints;
  end;

  // Address breakpoints need no symbols to rebind -- only the module's live
  // base, which is already known at this point (RegisterModuleRecord just
  // set it). Re-derive Verified/Address and replant against it, exactly like
  // the source-breakpoint gate above and for the same reason: this runs
  // BEFORE the debuggee is resumed, and the module's own init code can run
  // past an address the instant this event is continued.
  if HaveAddressBreakpoints then
    RepostAddressBreakpoints;

  if Assigned(FOnDllLoadedHook) then
    FOnDllLoadedHook(Name, Path, Base, ImageSize);

  // Line probes asked for in this module go in NOW, for the reason the
  // breakpoints above are planted now: its code runs the instant this event
  // is continued. (A fixed-base image the loader had to move cannot be
  // analysed yet; its request waits for HandleModuleRelocated.) The same call
  // arms the main executable when it was asked for before the process
  // existed: the first module event is the first moment its bytes can be read.
  // A running collection goes first: it works out which records of the module
  // are in its scope and asks the line probes for exactly those.
  if FProfiler.Active then
    FProfiler.ModuleLoaded(Name, Base);
  ArmLineProbesAtModuleLoad(Name);

  // Everything else goes to the background prefetcher. This is the WHEN fix: a
  // module's ~150 ms - 0.65 s of TD32 parsing now happens on a worker at
  // LOAD_DLL time instead of synchronously at the first stop that touches it.
  //
  // LAST on purpose. Both synchronous breakpoint-binding paths above -- the gate
  // and the frontend's own eager probe in OnDllLoadedHook -- must bind the module
  // BEFORE the debuggee is resumed, because a package's initialization code runs
  // the instant this event is continued. Enqueueing earlier would let the worker
  // claim the module and turn that hard requirement into a best-effort one: the
  // breakpoint would only plant when the prefetch published, by which time the
  // code it guards has already executed. EnqueuePrefetch is a no-op for anything
  // those paths just loaded.
  FLoader.EnqueuePrefetch(M);
end;

procedure TDebugSession.ApplyModuleConfig(Module: TModuleSymbols;
  const AName, APath: string);

  function BaseName(const S: string): string;
  begin
    var T := Trim(S);
    var P := LastDelimiter('/\:', T);   // 1-based; 0 when no separator present
    if P > 0 then
      T := Copy(T, P + 1, MaxInt);
    Result := LowerCase(T);
  end;

  function Matches(const ACfgName, ACandidate: string): Boolean;
  begin
    var C := BaseName(ACfgName);
    var N := BaseName(ACandidate);
    if (C = '') or (N = '') then
      Exit(False);
    if C = N then
      Exit(True);
    Result := SameText(ChangeFileExt(C, ''), ChangeFileExt(N, ''));
  end;

begin
  if Length(FModulesConfig) = 0 then
    Exit;
  for var Cfg in FModulesConfig do
    if Matches(Cfg.Name, AName) or Matches(Cfg.Name, APath) then begin
      if Cfg.MapPath <> '' then Module.MapPath := Cfg.MapPath;
      if Cfg.RsmPath <> '' then Module.RsmPath := Cfg.RsmPath;
      if Cfg.DcpPath <> '' then Module.DcpPath := Cfg.DcpPath;
      Exit;
    end;
end;

procedure TDebugSession.ApplyExceptionConfig(FiltersSet: Boolean;
  Filters: TExceptionFilters; const DelphiFilter: string;
  const Rules: TArray<TExceptionRule>);
begin
  if FDebugger = nil then
    Exit;
  if FiltersSet then begin
    FDebugger.SetExceptionFilters(Filters);
    FDebugger.SetDelphiClassFilter(DelphiFilter);
  end;
  if Length(Rules) > 0 then
    FDebugger.SetExceptionRules(Rules);
end;

procedure TDebugSession.ApplyBreakpointThreadHold(HoldOff: Boolean);
begin
  if (FDebugger = nil) or not HoldOff then
    Exit;
  var Hold: IBreakpointHoldTarget;
  if Supports(FDebugger, IBreakpointHoldTarget, Hold) then
    Hold.SetBreakpointThreadHold(False);
end;

class function TDebugSession.ParseExceptionFilters(
  const Names: TArray<string>): TExceptionFilters;
begin
  Result := [];
  for var N in Names do
    if      SameText(N, 'delphi')    then Include(Result, efDelphi)
    else if SameText(N, 'av')        then Include(Result, efAccessViolation)
    else if SameText(N, 'all')       then Include(Result, efAllFirstChance)
    else if SameText(N, 'unhandled') then Include(Result, efUnhandled);
end;

function TDebugSession.SetExceptionFilters(const Names: TArray<string>;
  const DelphiClasses: string): Boolean;
begin
  Result := FDebugger <> nil;
  if not Result then
    Exit;
  FDebugger.SetExceptionFilters(ParseExceptionFilters(Names));
  FDebugger.SetDelphiClassFilter(DelphiClasses);
end;

function TDebugSession.SetExceptionRules(const Rules: TArray<TExceptionRule>): Boolean;
begin
  Result := FDebugger <> nil;
  if Result then
    FDebugger.SetExceptionRules(Rules);
end;

procedure TDebugSession.HandleDllUnloaded(const Name: string; Base: UInt64);
begin
  // A sampling collection names the module's frames while its code map and
  // export table are still there.
  if FProfiler.Active then
    FProfiler.ModuleUnloading(Name, Base);
  // Keyed by address, so it must not survive the unload: the loader maps a
  // module, unmaps it and maps it (or another) again at the same address.
  FCodeAnalysis.ModuleUnloaded(Base);
  FLineProbes.ModuleUnloaded(Name);
  FLoader.RemoveModuleRecord(Name, Base);
  // After the record is gone: the collector looks for another mapping of the
  // same name that is still there.
  if FProfiler.Active then
    FProfiler.ModuleUnloaded(Name, Base);
  // The engine has already unplanted any breakpoint (of either kind) whose VA
  // fell in this module's range (TWinDebugger.HandleUnloadDll, VA-range based,
  // kind-agnostic). An address breakpoint's IDENTITY survives regardless --
  // (ModuleName, Rva) still names the same intended instruction -- so this
  // only needs to flip Verified off; a later HandleDllLoaded for the same
  // module name rebinds and replants at whatever base it reloads at.
  if HaveAddressBreakpoints then
    RepostAddressBreakpoints;
  // A SOURCE breakpoint in a unit of this module resolved through the provider
  // that has just gone away, so its line no longer binds. Re-deriving the
  // verified state here is what turns the gutter marker back to grey; without
  // it the only flips ever reported were the ones on the way UP.
  NotifyBreakpointFlips;
end;

function TDebugSession.FrameToSession(const F: TStackFrame;
  Index: Integer): TSessionFrame;
begin
  Result := Default(TSessionFrame);
  Result.Index        := Index;
  Result.FunctionName := F.FunctionName;
  Result.SourceFile   := FResolver.Resolve(F.SourceFile);
  if Result.SourceFile = '' then
    Result.SourceFile := F.SourceFile;
  Result.SourceLine   := F.SourceLine;
  Result.IP           := F.IP;
  Result.FrameRBP     := F.FrameRBP;
  Result.FuncEntryVA  := F.FuncEntryVA;
  Result.Origin       := F.Origin;
  // Owning module + symbol state. A frame the providers could not name arrives
  // here with FunctionName = '' and no explanation; this is the only place that
  // still knows WHICH module the address belongs to and whether that module has
  // symbols at all. Purely descriptive -- it loads nothing (the eager
  // EnsureModuleForPC sweep in GetCallStack has already run by now).
  Result.Symbols := FLoader.DescribeAddress(F.IP, Result.ModuleName);
end;

function TDebugSession.GetCallStack: TArray<TSessionFrame>;
begin
  var Guard := InteractiveWait;   // bound per-frame symbol-index waits (F14)
  Result := nil;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  var Frames := FDebugger.GetStackFrames;
  // Load symbols for any runtime module (DLL/BPL) owning an unresolved frame,
  // then re-walk so its source/function names resolve.
  var NeedRefresh := False;
  for var F in Frames do
    if (F.SourceFile = '') or (F.FunctionName = '') then begin
      FLoader.EnsureModuleForPC(F.IP);
      NeedRefresh := True;
    end;
  if NeedRefresh then
    Frames := FDebugger.GetStackFrames;
  Frames := FResolver.TrimRaisePlumbing(Frames, StoppedOnDelphiRaise);
  SetLastFrames(Frames, FStopTid);
  SetLength(Result, Length(Frames));
  for var I := 0 to High(Frames) do
    Result[I] := FrameToSession(Frames[I], I);
  AppendFrameArguments(Result);
end;

procedure TDebugSession.AppendFrameArguments(var Frames: TArray<TSessionFrame>);
// Fills in each frame's ARGUMENTS, so a stack reads `Increment(x: 42)` rather
// than `Increment`. Which call went wrong is usually a question about the
// values, not about the route.
//
// This is the one place in the stack path that costs debuggee round trips: each
// frame has to be made active and its parameter slots read. Hence the depth
// bound -- the frames a human reads are at the top, and a 200-frame recursion
// must not turn every stop into hundreds of reads.
//
// The frame's own selection state is restored afterwards. Walking the stack
// must not move the frame the Variables panel is showing.
const
  MAX_FRAMES_WITH_ARGUMENTS = 16;
  MAX_ARGUMENTS_PER_FRAME   = 8;
  MAX_VALUE_CHARS           = 40;

  // The shared value formatter echoes every integer in hex (`1  (0x1)`), which
  // is right in the Variables panel and wrong in a frame label: it doubles the
  // width of the one thing the label is for. Drop the echo -- and only the
  // echo, which is a fixed shape the formatter owns: two spaces, `(0x`, hex,
  // `)`, at the very end.
  function WithoutHexEcho(const S: string): string;
  begin
    Result := S;
    if not S.EndsWith(')') then
      Exit;
    var Marker := S.LastIndexOf('  (0x');
    if Marker > 0 then
      Result := Copy(S, 1, Marker);
  end;

  function Rendered(const LV: TLocalValue): string;
  begin
    if IsRecordInMemory(LV) then
      Exit(LV.Name + ': ' + RecordText(LV));
    Result := WithoutHexEcho(Readers.FormatLocalValue(LV));
    // One line, whatever the value was: a multi-line rendering would break the
    // frame label it is going into.
    Result := Result.Replace(#13, ' ').Replace(#10, ' ');
    if Length(Result) > MAX_VALUE_CHARS then
      Result := Copy(Result, 1, MAX_VALUE_CHARS - 3) + '...';
    Result := LV.Name + ': ' + Result;
  end;

begin
  if (FDebugger = nil) or (FState <> dsStopped) then
    Exit;
  var Depth := Length(Frames);
  if Depth > MAX_FRAMES_WITH_ARGUMENTS then
    Depth := MAX_FRAMES_WITH_ARGUMENTS;
  try
    for var I := 0 to Depth - 1 do begin
      if (Frames[I].FrameRBP = 0) or (Frames[I].FunctionName = '') then
        Continue;
      FDebugger.SetActiveFrame(Frames[I].FrameRBP, Frames[I].FuncEntryVA,
        Frames[I].FunctionName, Frames[I].IP);
      var Parts: TArray<string> := [];
      var Recorded: TArray<TLocalValue> := [];
      var Others: TArray<TLocalValue> := [];
      var Cut := False;
      for var LV in FDebugger.GetLocalValues do begin
        if LV.ParamStatus <> spsParameter then begin
          Others := Others + [LV];
          Continue;
        end;
        Recorded := Recorded + [LV];
        Parts := Parts + [Rendered(LV)];
        if Length(Parts) >= MAX_ARGUMENTS_PER_FRAME then begin
          // Say that the list was cut rather than present a partial one as
          // complete: a frame with nine arguments must not read like a frame
          // with eight.
          Parts := Parts + ['...'];
          Cut := True;
          Break;
        end;
      end;
      if Length(Parts) = 0 then begin
        Frames[I].Arguments := DeclaredSignatureOf(Frames[I]);
        Continue;
      end;
      // A parameter the debug info holds no record of (dcc64 writes none for
      // one the routine never reads) is named by its declared type, not left
      // out: a frame must not read as if it took fewer arguments than it does.
      if not Cut then
        for var Missing in ParametersWithoutARecord(Frames[I], Recorded, Others) do
          Parts := Parts + ['<' + Missing + '>'];
      Frames[I].Arguments := string.Join(', ', Parts);
    end;
  finally
    RestoreFrameSelection;
  end;
end;

function TDebugSession.DeclaredSignatureOf(const F: TSessionFrame): string;
// What the routine DECLARES, for a frame whose stack slots no local/parameter
// record describes -- a module built without local debug info still has type
// records. `Increment(Integer)` beats `Increment`: it says the routine takes an
// argument at all, and distinguishes overloads that otherwise render alike.
//
// Types only, deliberately: a CV ARGLIST is a bare list of type ids and carries
// no parameter names. Inventing `arg1`, `arg2` would dress a positional list up
// as source it is not. `Self` is left out for the same reason it is left out of
// a declaration.
//
// The two shapes stay distinguishable on sight: values render as `N: 3`,
// declared types as a bare `Integer`.
begin
  Result := '';
  if (FDebugInfo = nil) or (F.FuncEntryVA = 0) or (FDebugger = nil) then
    Exit;
  var Params: TArray<TMethodParam>;
  var HasSelf: Boolean;
  if not FDebugInfo.TryGetProcSignatureByRva(FDebugger.VAToRva(F.FuncEntryVA),
       Params, HasSelf) then
    Exit;
  var Parts: TArray<string> := [];
  for var P in Params do
    if P.TypeName <> '' then
      Parts := Parts + [P.TypeName]
    else
      Parts := Parts + ['?'];
  Result := string.Join(', ', Parts);
end;

function TDebugSession.ParametersWithoutARecord(const F: TSessionFrame;
  const Recorded, Others: TArray<TLocalValue>): TArray<string>;
// The declared types of the parameters no symbol record stands for, in
// declaration order. The declared list (types only, no Self) is matched
// against the recorded parameters by type, in order; when that does not line
// up, only how many are missing is known. Others are the frame's symbols that
// are not known to be parameters.

  function SameParameterType(const Hint, Declared: string): Boolean;
  begin
    if SameText(Hint, Declared) then
      Exit(True);
    // A var or const parameter passed by reference is recorded as a pointer
    // to its type on one side or the other.
    Result := SameText(Hint.TrimLeft(['^']), Declared.TrimLeft(['^']));
  end;

  // A record or an array passed by value is copied below the frame, where one
  // that no parameter follows looks like a body local of the same type.
  function MayBeAmongTheLocals(const Param: TMethodParam): Boolean;
  begin
    if Param.SlotContent <> spPointer then
      Exit(False);
    for var LV in Others do
      if SameParameterType(LV.TypeHint, Param.TypeName) then
        Exit(True);
    Result := False;
  end;

begin
  Result := [];
  if (FDebugInfo = nil) or (F.FuncEntryVA = 0) or (FDebugger = nil) then
    Exit;
  var Params: TArray<TMethodParam>;
  var HasSelf: Boolean;
  if not FDebugInfo.TryGetProcSignatureByRva(FDebugger.VAToRva(F.FuncEntryVA), Params, HasSelf) then
    Exit;
  var Explicit: TArray<TLocalValue> := [];
  for var LV in Recorded do
    if not SameText(LV.Name, 'Self') then
      Explicit := Explicit + [LV];
  if Length(Params) <= Length(Explicit) then
    Exit;
  var Next := 0;
  for var P in Params do begin
    if (Next < Length(Explicit)) and SameParameterType(Explicit[Next].TypeHint, P.TypeName) then begin
      Inc(Next);
      Continue;
    end;
    var TypeName := P.TypeName;
    if TypeName = '' then
      TypeName := '?';
    if MayBeAmongTheLocals(P) then
      Result := Result + [TypeName + ': not told apart from the locals']
    else
      Result := Result + [TypeName + ': no debug record'];
  end;
  if Next = Length(Explicit) then
    Exit;
  Result := [Format('%d parameter(s): no debug record', [Length(Params) - Length(Explicit)])];
end;

procedure TDebugSession.RestoreFrameSelection;
// Puts back whatever frame was active before something walked the stack. With
// no explicit selection that is "none", which is what the default-frame logic
// in GetLocals expects to find.
begin
  if FDebugger = nil then
    Exit;
  FDebugger.ClearActiveFrame;
  if FFrameSelected and (FSelectedFrameIndex >= 0) and
     (FSelectedFrameIndex < Length(FLastFrames)) and
     (FLastFrames[FSelectedFrameIndex].FrameRBP <> 0) then
    FDebugger.SetActiveFrame(FLastFrames[FSelectedFrameIndex].FrameRBP,
      FLastFrames[FSelectedFrameIndex].FuncEntryVA,
      FLastFrames[FSelectedFrameIndex].FunctionName,
      FLastFrames[FSelectedFrameIndex].IP);
end;

// The formats a runtime module actually registered, read off the provider
// references themselves. A `*Tried` flag would say only that a format was
// looked for.
function FormatsOf(M: TModuleSymbols): TArray<string>;
begin
  Result := [];
  if M.Td32Iface <> nil then Result := Result + ['td32'];
  if M.TdsIface  <> nil then Result := Result + ['tds'];
  if M.MapIface  <> nil then Result := Result + ['map'];
  if M.RsmIface  <> nil then Result := Result + ['rsm'];
  if M.DcpIface  <> nil then Result := Result + ['dcp'];
  if M.JclIface  <> nil then Result := Result + ['jdbg'];
end;

function TDebugSession.GetModules: TArray<TSessionModule>;
begin
  Result := nil;
  if (FDebugger = nil) or (FLoader = nil) then
    Exit;

  var Main := Default(TSessionModule);
  Main.IsMain  := True;
  Main.Path    := FExePath;
  Main.Name    := LowerCase(ExtractFileName(FExePath));
  Main.Base    := FDebugger.ImageBase;
  Main.Size    := FLoader.MainImageSize;
  Main.Symbols := FLoader.MainSymbolAvailability;
  Main.Formats := FLoader.MainSymbolFormats;
  Result := [Main];

  for var M in FLoader.Modules do begin
    var Rec := Default(TSessionModule);
    Rec.Name    := M.Name;
    Rec.Path    := M.FullPath;
    Rec.Base    := M.Base;
    Rec.Size    := M.ImageSize;
    Rec.Symbols := M.SymbolAvailability;
    Rec.Formats := FormatsOf(M);
    Result := Result + [Rec];
  end;
end;

function TDebugSession.FindModuleForProfiler(const ModuleName: string; Base: UInt64; LoadSymbols: Boolean;
  out Module: TSessionModule): Boolean;
begin
  Module := Default(TSessionModule);
  if (FDebugger = nil) or (FLoader = nil) then
    Exit(False);
  if SameText(ModuleName, ExtractFileName(FExePath)) and ((Base = 0) or (Base = FDebugger.ImageBase)) then begin
    Module.IsMain  := True;
    Module.Path    := FExePath;
    Module.Name    := LowerCase(ExtractFileName(FExePath));
    Module.Base    := FDebugger.ImageBase;
    Module.Size    := FLoader.MainImageSize;
    Module.Symbols := FLoader.MainSymbolAvailability;
    Module.Formats := FLoader.MainSymbolFormats;
    Exit(Module.Base <> 0);
  end;
  // Newest first: the loader maps an image a second time in passing, and the
  // mapping that stays is not always the first one its events reported.
  for var I := FLoader.Modules.Count - 1 downto 0 do begin
    var M := FLoader.Modules[I];
    if (M.Base = 0) or not SameText(M.Name, ModuleName) then
      Continue;
    if (Base <> 0) and (M.Base <> Base) then
      Continue;
    // Synchronously, for the reason LookupModuleForLineProbes gives: the
    // probes have to be in before the module's code runs.
    if LoadSymbols then
      FLoader.LoadModuleSymbols(M, True);
    Module.Name    := M.Name;
    Module.Path    := M.FullPath;
    Module.Base    := M.Base;
    Module.Size    := M.ImageSize;
    Module.Symbols := M.SymbolAvailability;
    Module.Formats := FormatsOf(M);
    Exit(True);
  end;
  Result := False;
end;

// Every source file the loaded debug info can name, grouped by owning module.
//
// Like GetModules, deliberately NOT gated on being stopped: which files are
// covered is a property of what has been loaded, and the question is most
// useful before running -- it is how a caller learns the file spelling that
// set_breakpoint expects instead of guessing at it.
//
// Only formats that already loaded are asked. A module whose sidecars have not
// been probed yet reports what it has so far rather than triggering a parse:
// enumerating sources must not be the thing that stalls a session for seconds.
function TDebugSession.GetModuleSources: TArray<TSessionModuleSources>;
begin
  Result := nil;
  if (FDebugger = nil) or (FLoader = nil) then
    Exit;

  var Main := Default(TSessionModuleSources);
  Main.Module  := LowerCase(ExtractFileName(FExePath));
  Main.IsMain  := True;
  Main.Formats := FLoader.MainSymbolFormats;
  Main.Files   := FLoader.MainSourceFileList(Main.ListedBy, Main.Complete);
  Result := [Main];

  for var M in FLoader.Modules do begin
    var Rec := Default(TSessionModuleSources);
    Rec.Module  := M.Name;
    Rec.Formats := FormatsOf(M);
    Rec.Files   := M.SourceFileList(Rec.ListedBy, Rec.Complete);
    Result := Result + [Rec];
  end;
end;

// Opt-in raw sweep of the stopped thread's stack. Never called by GetCallStack
// and never merged into it: a raw hit says a return address to that routine is
// PRESENT on the stack, not that the routine is on the current chain. The
// distinction is carried per frame in Origin (foRawProven / foRawUnproven) so a
// frontend cannot lose it by accident.
//
// Modules are warmed the same way the walk warms them, or every frame in a
// runtime package would come back nameless -- which for this feature is the
// whole answer, since its point is naming the user's own code underneath
// foreign frames.
function TDebugSession.GetRawStackScan(ThreadId: Cardinal;
  MaxItems: Integer): TArray<TSessionFrame>;
begin
  var Guard := InteractiveWait;
  Result := nil;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  var Tid := ThreadId;
  if Tid = 0 then
    Tid := FStopTid;
  var Frames := FDebugger.GetRawStackFrames(Tid, MaxItems);
  var NeedRefresh := False;
  for var F in Frames do
    if (F.SourceFile = '') or (F.FunctionName = '') then begin
      FLoader.EnsureModuleForPC(F.IP);
      NeedRefresh := True;
    end;
  // Re-resolve, do NOT sweep again: the sweep reads the whole stack and a
  // second pass over several megabytes to pick up names just loaded would
  // double the cost of the feature for nothing.
  if NeedRefresh then
    Frames := FDebugger.ResymbolicateFrames(Frames);
  SetLength(Result, Length(Frames));
  for var I := 0 to High(Frames) do
    Result[I] := FrameToSession(Frames[I], I);
end;

function TDebugSession.GetCallStack(ThreadId: Cardinal): TArray<TSessionFrame>;
begin
  var Guard := InteractiveWait;   // bound per-frame symbol-index waits (F14)
  Result := nil;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  // The stopped thread goes through the full trim + FLastFrames caching path so
  // frame selection stays consistent; a non-current thread is a read-only walk
  // that must NOT clobber the stopped thread's cached frames.
  if ThreadId = FStopTid then
    Exit(GetCallStack);
  var Frames := FDebugger.GetStackFrames(ThreadId);
  var NeedRefresh := False;
  for var F in Frames do
    if (F.SourceFile = '') or (F.FunctionName = '') then begin
      FLoader.EnsureModuleForPC(F.IP);
      NeedRefresh := True;
    end;
  if NeedRefresh then
    Frames := FDebugger.GetStackFrames(ThreadId);
  SetLength(Result, Length(Frames));
  for var I := 0 to High(Frames) do
    Result[I] := FrameToSession(Frames[I], I);
end;

function TDebugSession.GetThreads: TArray<TSessionThread>;
begin
  Result := nil;
  if FDebugger = nil then
    Exit;
  var Ids := FDebugger.GetThreadIds;
  SetLength(Result, Length(Ids));
  for var I := 0 to High(Ids) do begin
    Result[I]            := Default(TSessionThread);
    Result[I].Index      := I;
    Result[I].OsThreadId := Ids[I];
    Result[I].Name       := FDebugger.GetThreadName(Ids[I]);
    Result[I].IsStopped  := FState = dsStopped;
    Result[I].IsCurrent  := Ids[I] = FStopTid;
    // Per thread, not just for the stopped one: "which thread failed" is
    // exactly the question a multi-threaded stop raises, and the TEB of every
    // frozen thread is readable at the same moment.
    var Reason: string;
    Result[I].HasLastError := FDebugger.TryGetThreadLastError(Ids[I],
      Result[I].LastError, Result[I].LastStatus, Reason);
  end;
end;

function TDebugSession.GetStoppedThreadId: Cardinal;
begin
  Result := FStopTid;
end;

procedure TDebugSession.SelectFrame(Index: Integer);
begin
  SelectFrame(Index, 0);
end;

procedure TDebugSession.SelectFrame(Index: Integer; ThreadId: Cardinal);
begin
  if FDebugger = nil then
    Exit;
  // "No opinion": drop any selection and fall back to the session's default.
  // This is what a frontend passes when its client named no frame at all, and
  // it is the ONLY way to ask for the default -- index 0 is a request for the
  // top frame, not an absence of one.
  if Index = DEFAULT_FRAME_INDEX then begin
    ClearFrame;
    Exit;
  end;
  // The cache holds ONE thread's frames. The client can walk another thread's
  // stack (GetCallStack(tid) deliberately does not clobber the cache) and then
  // select one of ITS frames; pairing that index with the stopped thread's cache
  // read ANOTHER thread's RBP/entry, so the Variables panel showed a complete,
  // plausible set of locals belonging to a different thread. Re-walk on mismatch.
  if (ThreadId <> 0) and (ThreadId <> FLastFramesTid) then
    SetLastFrames(FDebugger.GetStackFrames(ThreadId), ThreadId);
  // Index refers to the frames cached by the last GetCallStack. A frame lacking
  // an RBP cannot have its locals decoded, so it clears instead.
  //
  // Frame 0 is SELECTED like any other, including for the stopped thread. It
  // used to clear instead, on the reasoning that the stopped RIP already is
  // that frame -- true about the code location, false about what the engine
  // then knows: the cached frame record also carries the function's NAME and
  // entry address, and clearing throws both away. A main-block inline variable
  // is keyed by the program procedure's name, so it resolved when no frame was
  // named (that path SETS the default frame, name included) and reported
  // "<name: not found>" when the client named frame 0 -- which VS Code's watch
  // always does. Same stop, same frame, two answers.
  var Selectable := (Index >= 0) and (Index < Length(FLastFrames)) and
                    (FLastFrames[Index].FrameRBP <> 0);
  if Selectable then
    FDebugger.SetActiveFrame(FLastFrames[Index].FrameRBP, FLastFrames[Index].FuncEntryVA,
      FLastFrames[Index].FunctionName, FLastFrames[Index].IP)
  else
    FDebugger.ClearActiveFrame;
  // EVERY index the caller named counts as user-chosen, index 0 included. It
  // used to exclude frame 0, which was harmless only while the raise-plumbing
  // trim guaranteed frame 0 was the user's own frame; now that the fault frame
  // survives, "the client asked for frame 0" and "the client asked for nothing"
  // have to stay distinguishable, or a user clicking the faulting frame silently
  // gets a different frame's locals under its name.
  //
  // Named-a-real-frame, not Selectable: a frame whose locals cannot be decoded
  // (no frame pointer -- typical of OS code) must answer "none", not fall
  // through to a frame the caller never asked for. An index the cache cannot
  // resolve at all is not a selection and leaves the default in charge.
  FFrameSelected := (Index >= 0) and (Index < Length(FLastFrames));
  FSelectedFrameIndex := Index;
end;

procedure TDebugSession.ClearFrame;
begin
  FFrameSelected := False;
  FSelectedFrameIndex := -1;
  if FDebugger <> nil then
    FDebugger.ClearActiveFrame;
end;

function TDebugSession.GetRegisters: TArray<TRegisterValue>;

  procedure Emit(const AName: string; AValue: UInt64; ASize: Byte);
  begin
    var R: TRegisterValue;
    R.Name  := AName;
    R.Value := AValue;
    R.Size  := ASize;
    Result := Result + [R];
  end;

begin
  Result := nil;
  if FDebugger = nil then
    Exit;
  var Regs := FDebugger.GetRegisters;
  if not Regs.Valid then
    Exit;
  // The snapshot is a 64-bit superset of both register files: a 32-bit target
  // fills the low half of each field and leaves R8..R15 zero. Report what the
  // target actually HAS -- 32-bit names, 32-bit width, and no extended
  // registers -- instead of the superset's shape.
  if not FDebugger.TargetLayout.Is64Bit then begin
    Emit('EIP', Regs.Rip, 4);  Emit('ESP', Regs.Rsp, 4);  Emit('EBP', Regs.Rbp, 4);
    Emit('EAX', Regs.Rax, 4);  Emit('EBX', Regs.Rbx, 4);  Emit('ECX', Regs.Rcx, 4);
    Emit('EDX', Regs.Rdx, 4);  Emit('ESI', Regs.Rsi, 4);  Emit('EDI', Regs.Rdi, 4);
    Emit('EFlags', Regs.EFlags, 4);
    Exit;
  end;
  Emit('RIP', Regs.Rip, 8);  Emit('RSP', Regs.Rsp, 8);  Emit('RBP', Regs.Rbp, 8);
  Emit('RAX', Regs.Rax, 8);  Emit('RBX', Regs.Rbx, 8);  Emit('RCX', Regs.Rcx, 8);
  Emit('RDX', Regs.Rdx, 8);  Emit('RSI', Regs.Rsi, 8);  Emit('RDI', Regs.Rdi, 8);
  Emit('R8',  Regs.R8,  8);  Emit('R9',  Regs.R9,  8);  Emit('R10', Regs.R10, 8);
  Emit('R11', Regs.R11, 8);  Emit('R12', Regs.R12, 8);  Emit('R13', Regs.R13, 8);
  Emit('R14', Regs.R14, 8);  Emit('R15', Regs.R15, 8);
  Emit('EFlags', Regs.EFlags, 4);
end;

function TDebugSession.TryGetRegister(const Name: string;
  out Reg: TRegisterValue): Boolean;
begin
  Reg := Default(TRegisterValue);
  for var R in GetRegisters do
    if SameRegisterName(R.Name, Name) then begin
      Reg := R;
      Exit(True);
    end;
  Result := False;
end;

function TDebugSession.SetRegister(const Name: string; Value: UInt64): Boolean;
begin
  Result := (FDebugger <> nil) and FDebugger.SetRegisterByName(Name, Value);
end;

function TDebugSession.GetGotoTargetVA(const SourceFile: string; Line: Integer;
  out VA: UInt64): Boolean;
begin
  VA     := 0;
  Result := False;
  if (FDebugInfo = nil) or (FDebugger = nil) then
    Exit;
  // Basename, as everywhere else -- providers key their line tables on it. The
  // aggregate set queries the full provider chain (TD32 primary, MAP fallback).
  var Rva: UInt64;
  if not FDebugInfo.SourceLineToRva(ExtractFileName(SourceFile), Line, Rva) then
    Exit;
  VA     := FDebugger.RvaToVA(Rva);
  Result := True;
end;

function TDebugSession.SetInstructionPointer(VA: UInt64): Boolean;
begin
  Result := False;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  if not FDebugger.SetInstructionPointer(VA) then
    Exit;
  // The RIP moved: the last stack walk is stale and any explicitly-selected frame
  // no longer applies. Clear both so a scopes/evaluate issued before the client
  // re-stacks resolves against the new top frame, not a pre-goto cached frame.
  SetLength(FLastFrames, 0);
  FLastFramesTid := 0;
  FDebugger.ClearActiveFrame;
  Result := True;
end;

function TDebugSession.EncodeAndWriteValue(TargetAddr: UInt64;
  const TypeHint, ValueStr: string; out ErrMsg: string): Boolean;
var
  // 16, not 8: a Win32 `Extended` is 10 bytes wide.
  Buf:  array[0..15] of Byte;
  Size: Integer;
begin
  Result := False;
  ErrMsg := '';
  // Enum targets first (literal name, then numeric ordinal at the enum's TRUE
  // width), then the float types whose target width the generic encoder gets
  // wrong. EncodeValueForType writes 8 bytes for anything it calls a float and
  // for its unknown-type fallback, which would clobber what follows a 1/2-byte
  // enum/set slot and would half-write a 10-byte Extended.
  if TryEncodeEnumByName(FDebugInfo, ValueStr, TypeHint, Buf, Size) or
     TryEncodeEnumOrdinal(FDebugInfo, ValueStr, TypeHint, Buf, Size) or
     TryEncodeWideFloat(ValueStr, TypeHint,
       FDebugger.TargetLayout.PointerSize, Buf, Size) or
     EncodeValueForType(ValueStr, TypeHint, Buf, Size, ErrMsg) then begin
    if not FDebugger.WriteMemoryAt(TargetAddr, @Buf[0], Size) then begin
      ErrMsg := Format('Memory write failed at 0x%x', [TargetAddr]);
      Exit;
    end;
    Exit(True);
  end;
  if ErrMsg = '__STRING_PATH__' then begin
    // String type -- hand off to the RTL helper. SetStringVariable allocates a
    // new literal buffer and invokes @UStrAsg/@LStrAsg in the debuggee so the
    // old string's refcount is properly decremented.
    if not FDebugger.SetStringVariable(TargetAddr,
        StripStringQuotes(ValueStr), TypeHint) then begin
      ErrMsg := 'String assignment failed (could not invoke RTL helper)';
      Exit;
    end;
    Exit(True);
  end;
  // ErrMsg already carries the encoder's specific rejection text.
end;

function TDebugSession.SetLocalVariable(const Name, ValueStr: string;
  out NewValue, NewType: string): Boolean;
var
  V:      TLocalValue;
  ErrMsg: string;
begin
  Result   := False;
  NewValue := '';
  NewType  := '';
  if (FState <> dsStopped) or (FDebugger = nil) then begin
    NewValue := 'Not running';
    Exit;
  end;
  // Look up the target variable to discover its type and address.
  var Found := FDebugger.EvaluateName(Name, V);
  if Found and (V.Unavailable <> '') then begin
    NewValue := Format('Cannot assign "%s": %s', [Name, V.Unavailable]);
    Exit;
  end;
  if not Found or (V.Address = 0) then begin
    NewValue := Format('Cannot find variable "%s"', [Name]);
    Exit;
  end;
  if not EncodeAndWriteValue(V.Address, V.TypeHint, ValueStr, ErrMsg) then begin
    NewValue := ErrMsg;
    Exit;
  end;
  // Refresh via a fresh EvaluateName so the render reflects the new bytes.
  if FDebugger.EvaluateName(Name, V) then begin
    NewValue := Readers.FormatLocalValue(V);
    NewType  := Readers.FormatLocalType(V);
  end;
  Result := True;
end;

function TDebugSession.SetFieldVariable(Handle: TVarHandle;
  const Name, ValueStr: string; out NewValue, NewType: string): Boolean;
var
  FieldAddr:         UInt64;
  FieldType, ErrMsg: string;
begin
  Result   := False;
  NewValue := '';
  NewType  := '';
  if (FState <> dsStopped) or (FDebugger = nil) then begin
    NewValue := 'Not running';
    Exit;
  end;
  SyncExpander;  // TryGetWritableField reads members through the current deps
  // Only member (exRsmMembers) expansions expose writable backing fields; the
  // expander returns the absolute field address + declared type.
  if not FExpander.TryGetWritableField(Handle, Name, FieldAddr, FieldType) then begin
    NewValue := Format('setVariable not supported for field "%s"', [Name]);
    Exit;
  end;
  if not EncodeAndWriteValue(FieldAddr, FieldType, ValueStr, ErrMsg) then begin
    NewValue := ErrMsg;
    Exit;
  end;
  // Build a refreshed display from a fresh read at the field address, at the
  // FIELD's own width. Eight bytes folds the neighbouring field into the high
  // half on a 32-bit target, which for a pointer-shaped field (a string, an
  // object) yields an address outside the process and a read failure where the
  // write in fact succeeded.
  var FreshRaw: UInt64 := 0;
  if FDebugger.ReadProcessMemoryAt(FieldAddr, @FreshRaw,
       LocalReadSize(FieldType, FDebugger.TargetLayout.PointerSize)) then begin
    var Lv := Default(TLocalValue);
    Lv.Name       := Name;
    Lv.TypeHint   := FieldType;
    Lv.Address    := FieldAddr;
    Lv.RawValue   := FreshRaw;
    Lv.ValueValid := True;
    NewValue := Readers.FormatLocalValue(Lv);
    NewType  := FieldType;
  end;
  Result := True;
end;

function TDebugSession.ResolveSourcePath(const NameOrPath: string): string;
begin
  Result := FResolver.Resolve(NameOrPath);
  if Result = '' then
    Result := NameOrPath;
end;

procedure TDebugSession.EnsureMainRsm;
begin
  FLoader.EnsureMainRsm;
end;

function TDebugSession.GetCurrentLocation(out FnName, SrcFile: string;
  out Line: Integer): Boolean;
begin
  var Guard := InteractiveWait;   // bound symbol-index waits (F14)
  FnName  := '';
  SrcFile := '';
  Line    := 0;
  Result  := False;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  var Frames := FDebugger.GetStackFrames;
  if (Length(Frames) > 0) and ((Frames[0].SourceFile = '') or (Frames[0].FunctionName = '')) then begin
    FLoader.EnsureModuleForPC(Frames[0].IP);
    Frames := FDebugger.GetStackFrames;
  end;
  Frames := FResolver.TrimRaisePlumbing(Frames, StoppedOnDelphiRaise);
  if Length(Frames) = 0 then
    Exit;

  // WHICH FRAMES EXIST and WHICH FRAME THE SESSION ANSWERS FOR are different
  // questions, and conflating them is what made an access violation inside ntdll
  // report the Delphi caller as the faulting frame. The stack keeps every frame,
  // including the fault; the location reported for the stop is the DEFAULT
  // frame's -- the same frame locals and evaluate use, by the same rule, so the
  // three cannot disagree about where the debugger thinks it is.
  //
  // At an ordinary stop that is frame 0, unchanged. At an exception stop it is
  // the first frame with source: on a Delphi `raise` the raise site, on a
  // hardware fault the nearest calling code, while GetCallStack still shows the
  // fault at index 0.
  var Chosen := DefaultFrameIndexFor(Frames);

  FnName  := Frames[Chosen].FunctionName;
  SrcFile := FResolver.Resolve(Frames[Chosen].SourceFile);
  if SrcFile = '' then
    SrcFile := Frames[Chosen].SourceFile;
  Line    := Frames[Chosen].SourceLine;
  Result  := True;
end;

// Pushes the current symbol/reader/rtti references into the shared expander just
// before use. FRtti and FReaders are created lazily on the first stop, so the
// expander must pick up whatever exists at point of use, not at construction.
function TDebugSession.SafelistKeyForExpression(const Expr: string): string;
begin
  Result := '';
  var Dotted := Trim(Expr);
  var LastDot := Dotted.LastIndexOf('.');
  if LastDot <= 0 then
    Exit;   // no `owner.member`: nothing to key a property on
  var OwnerExpr := Dotted.Substring(0, LastDot).Trim;
  var Member    := Dotted.Substring(LastDot + 1).Trim;
  if (OwnerExpr = '') or (Member = '') then
    Exit;
  // An index or a call in the member half is not a plain property name.
  if (Member.IndexOfAny(['[', ']', '(', ')']) >= 0) then
    Exit;

  // Evaluate the OWNER for its runtime class -- the same class the expansion
  // would key on, so the key written here matches the key the row looks up.
  // Calls are disabled: naming a property must not run one to find its owner.
  var Owner := EvaluateForFrame(OwnerExpr, DEFAULT_FRAME_INDEX, 0, {AllowCalls=}False);
  if (not Owner.Success) or (Owner.TypeName = '') then
    Exit;
  // Strip any decoration the type carries; the class name is the bare leading
  // identifier (e.g. 'TApplication' out of 'TApplication').
  var Cls := Owner.TypeName.Trim;
  var Sp := Cls.IndexOf(' ');
  if Sp > 0 then
    Cls := Cls.Substring(0, Sp);
  if Cls = '' then
    Exit;
  Result := LowerCase(Cls + '.' + Member);
end;

procedure TDebugSession.SafelistAdd(const Key: string; Deny: Boolean);
begin
  FSafePolicy.AddUser(Key, Deny);
end;

procedure TDebugSession.SafelistRemove(const Key: string);
begin
  FSafePolicy.RemoveUser(Key);
end;

procedure TDebugSession.SafelistReload;
begin
  FSafePolicy.Reload;
end;

procedure TDebugSession.SyncExpander;
begin
  FExpander.Debugger  := FDebugger;
  FExpander.DebugInfo := FDebugInfo;
  FExpander.TD32      := FLoader.MainTD32;
  FExpander.Rtti      := FRtti;
  FExpander.Readers   := Readers;
  FExpander.Policy    := FSafePolicy;
end;

function TDebugSession.LocalToSession(const LV: TLocalValue): TSessionVariable;
begin
  Result := Default(TSessionVariable);
  Result.Name         := LV.Name;
  Result.Value        := Readers.FormatLocalValue(LV);
  Result.TypeName     := Readers.FormatLocalType(LV);
  Result.Kind         := vkScalar;
  Result.Expandable   := False;
  Result.Handle       := 0;
  Result.EvaluateName := LV.Name;
  // Not readable at this point (an x64 leaf before it stores the parameter):
  // nothing to point a memory view at and nothing to expand.
  if LV.Unavailable <> '' then
    Exit;
  // The local's own storage address (0 for a register-resident local -- every
  // provider already leaves Address unset in that case, which is why the rest
  // of this codebase already tests LV.Address <> 0 as "has a real address").
  // Feeds DAP's `memoryReference` (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 3).
  Result.Address      := LV.Address;
  // ...and where its BYTES are, when the slot only holds a reference to them.
  // A `string` local's own eight bytes are a pointer; someone opening a memory
  // view on it wants the characters (increment: "View Binary Data" on anything
  // with a derivable address).
  Result.DataAddress  := PayloadAddress(LV.TypeKind, LV.TypeHint, LV.RawValue);
  // Attach an expansion handle when the value is a class/record/array/Variant.
  SyncExpander;
  FExpander.ClassifyLocal(LV, Result);
  // After ClassifyLocal: a dynamic array's extent comes from the expansion it
  // just minted, which already measured element size and count.
  Result.ValueSize := ValueByteSize(LV.TypeKind, LV.TypeHint, Result.Address,
                        Result.DataAddress, Result.Handle);

  if IsRecordInMemory(LV) then
    Result.Value := RecordText(LV);
end;

function TDebugSession.IsRecordInMemory(const LV: TLocalValue): Boolean;
// A RECORD has no scalar value, so the generic formatter rendered its first
// bytes as a number: a `packed record A: Byte; B: Integer; C: Word` holding
// 1/2/3 was listed as 513 -- which is $0201, the first two fields read as an
// integer -- and a TPoint2D as 0. The watch path already presents a record as
// `$addr (TypeName)` and expands its fields; the locals list and the arguments
// of a frame did not, so the same variable read differently depending on where
// you looked at it.
// Records only: a set renders as [Red, Blue], a dynamic array as [10, 20, 30]
// and a string as its text, all of which are already right.
begin
  Result := (LV.Address <> 0) and (LV.TypeHint <> '') and (FDebugInfo <> nil) and
    (FDebugInfo.LookupTypeKind(LV.TypeHint) in [TK_RECORD, TK_MRECORD]);
end;

function TDebugSession.RecordText(const LV: TLocalValue): string;
begin
  Result := Format('$%x (%s)', [LV.Address, LV.TypeHint]);
end;

function TDebugSession.GetChildren(Handle: TVarHandle): TArray<TSessionVariable>;
begin
  var Guard := InteractiveWait;   // bound symbol-index waits (F14)
  Result := nil;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;
  SyncExpander;
  Result := FExpander.GetChildren(Handle);
end;

// A bare `except .. end` catches an exception it gives no name to, so nothing
// in the frame's locals refers to it and there is nothing for the user to type
// into a watch either. Surface it as `$exception`, for as long as the stop
// stays inside that block.
//
// Only for the BARE form. An `on X: ... do` clause already names the object,
// and that name is an ordinary local row -- listing the same object twice under
// two names in one Locals scope is worse than listing it once.
procedure TDebugSession.AppendBareHandlerException(
  var Vars: TArray<TSessionVariable>);
begin
  if FDebugger = nil then Exit;
  var Kind: TExcHandlerBlockKind;
  var ObjVA: UInt64;
  var Reason: string;
  if not FDebugger.TryGetHandlerException(Kind, ObjVA, Reason) then Exit;
  if Kind <> ehbBareExcept then Exit;
  if (ObjVA < 65536) or (EnsureRtti = nil) or not EnsureRtti.IsClassInstance(ObjVA) then Exit;

  var V := Default(TSessionVariable);
  V.Name         := '$exception';
  V.EvaluateName := '$exception';
  V.TypeName     := EnsureRtti.GetInstanceClassName(ObjVA);
  if V.TypeName = '' then
    V.TypeName := 'Exception';
  V.Value := V.TypeName;
  if (ObjVA = FDebugger.CurrentExceptionObject) and
     (FDebugger.LastExceptionMessage <> '') then
    V.Value := V.TypeName + ': ' + FDebugger.LastExceptionMessage;
  V.Kind       := vkClass;
  V.Address    := ObjVA;
  V.Expandable := True;
  SyncExpander;
  V.Handle := FExpander.MakeClassExpansion(ObjVA, V.TypeName, '$exception');
  Vars := Vars + [V];
end;

function TDebugSession.GetLocals: TArray<TSessionVariable>;
begin
  var Guard := InteractiveWait;   // bound symbol-index waits (F14)
  Result := nil;
  if (FState <> dsStopped) or (FDebugger = nil) then
    Exit;

  // At an exception stop the raw stopped RIP sits wherever the exception was
  // delivered -- RTL raise plumbing, or OS code that took a hardware fault --
  // and neither has user locals. With no frame explicitly selected, answer for
  // the session's DEFAULT frame instead, so a nested proc that raised still
  // shows its locals (F11) and an access violation inside ntdll still shows the
  // locals of the code that called it. ClearActiveFrame in the finally keeps
  // run-control on the raw stopped context.
  var Retarget := FStoppedOnException and (not FFrameSelected) and ApplyDefaultFrame;
  try
    var Locals := FDebugger.GetLocalValues;
    SetLength(Result, Length(Locals));
    for var I := 0 to High(Locals) do
      Result[I] := LocalToSession(Locals[I]);
    // Inside an anonymous method body, the captured variables live in the hidden
    // Self ($ActRec) object, not the (empty) stack-local set -- surface them.
    AppendClosureCapturedLocals(Result);
    AppendBareHandlerException(Result);
  finally
    if Retarget then
      FDebugger.ClearActiveFrame;
  end;
end;

// True for a bare identifier -- no dots, indexing, calls or operators. Keeps the
// closure-capture fallback to names a captured variable could actually have,
// rather than retrying it for every failed expression.
function TDebugSession.IsPlainIdentifier(const S: string): Boolean;
begin
  Result := False;
  if S = '' then
    Exit;
  if not CharInSet(S[1], ['A'..'Z', 'a'..'z', '_']) then
    Exit;
  for var I := 2 to Length(S) do
    if not CharInSet(S[I], ['A'..'Z', 'a'..'z', '0'..'9', '_']) then
      Exit;
  Result := True;
end;

function TDebugSession.IsAnonBodyFunc(const Fn: string): Boolean;
begin
  // Compiler-generated closure body, e.g. `RunClosureSampler$ActRec.$0$Body`.
  Result := Fn.Contains('$ActRec') and Fn.Contains('$Body');
end;

function TDebugSession.TryFindClosureSelf(out SelfAddr: UInt64;
  out ClassName: string): Boolean;

  // Last dot-separated segment, so a qualified runtime class name and an
  // unqualified one compare equal.
  function Unqualified(const S: string): string;
  begin
    Result := S;
    var Dot := Result.LastIndexOf('.');
    if Dot >= 0 then
      Result := Result.Substring(Dot + 1);
  end;

  // The $ActRec class THIS frame belongs to, taken from its own function name:
  // `Unit.RunClosureSampler$ActRec.$0$Body` -> `RunClosureSampler$ActRec`.
  function ExpectedActRecClass: string;
  begin
    Result := '';
    var Fn, Src: string;
    var Ln: Integer;
    if not GetCurrentLocation(Fn, Src, Ln) then
      Exit;
    var Dot := Fn.LastIndexOf('.');       // drop `.$0$Body`
    if Dot < 0 then
      Exit;
    Result := Unqualified(Fn.Substring(0, Dot));
    if not Result.Contains('$ActRec') then
      Result := '';
  end;

var
  WantClass: string;

  function Consider(P: UInt64; RequireExactClass: Boolean): Boolean;
  begin
    Result := False;
    if (P < 65536) or (FRtti = nil) or not FRtti.IsClassInstance(P) then Exit;
    var Cn := FRtti.GetInstanceClassName(P);
    if (Cn = '') or not Cn.Contains('$ActRec') then Exit;
    // Accepting ANY activation record found by the scan is how a STALE pointer
    // left by an earlier closure gets picked up -- and on a 32-bit target the
    // scan is the only path, because there is no parameter home slot to read
    // Self from. That made the captured set depend on leftover register and
    // stack contents: the same test listed CapStr but not CapInt on some runs
    // and both on others. The frame's own name says which activation record it
    // belongs to, so demand that one.
    if RequireExactClass and (WantClass <> '') and
       not SameText(Unqualified(Cn), WantClass) then
      Exit;
    var Members: TArray<TClassMember>;
    if (FDebugInfo = nil) or not FDebugInfo.GetClassMembers(Cn, Members) or
       (Length(Members) = 0) then Exit;
    SelfAddr := P; ClassName := Cn; Result := True;
  end;

  // Registers first, then a bounded stack window around the frame and stack
  // pointers. Stack slots are the TARGET's pointer size, not the debugger's:
  // an 8-byte stride over a 32-bit stack visits every other slot and covers
  // twice the intended window.
  function ScanFor(RequireExactClass: Boolean): Boolean;
  begin
    Result := False;
    var Layout := FDebugger.TargetLayout;
    var Regs := FDebugger.GetRegisters;
    for var R in [Regs.Rcx, Regs.Rdx, Regs.R8, Regs.R9, Regs.Rbx,
                  Regs.Rsi, Regs.Rdi, Regs.R12, Regs.R13, Regs.R14, Regs.R15] do
      if Consider(R, RequireExactClass) then Exit(True);
    for var Anchor in [Regs.FramePtr, Regs.StackPtr] do begin
      if Anchor = 0 then Continue;
      for var K := -16 to 32 do begin
        var Slot: UInt64 := 0;
        {$IFOPT Q+}{$DEFINE DBGSESS_RESTORE_Q}{$Q-}{$ENDIF}{$IFOPT R+}{$DEFINE DBGSESS_RESTORE_R}{$R-}{$ENDIF}
        var SlotAddr := Anchor + UInt64(Int64(K) * Layout.PointerSize);
        {$IFDEF DBGSESS_RESTORE_Q}{$Q+}{$UNDEF DBGSESS_RESTORE_Q}{$ENDIF}{$IFDEF DBGSESS_RESTORE_R}{$R+}{$UNDEF DBGSESS_RESTORE_R}{$ENDIF}
        if FDebugger.ReadProcessMemoryAt(SlotAddr, @Slot, Layout.PointerSize) and
           Consider(Slot, RequireExactClass) then
          Exit(True);
      end;
    end;
  end;

begin
  Result := False;
  SelfAddr := 0; ClassName := '';
  if FDebugger = nil then Exit;
  // Self is ABI parameter 0 (RCX) of the anon body method, spilled to its Win64
  // home slot. Read it DIRECTLY -- exact, and (unlike a blind register/stack scan)
  // it cannot pick up a STALE `$ActRec` pointer left on the stack by an unrelated
  // closure that ran earlier, which would resolve the wrong class + methods.
  WantClass := ExpectedActRecClass;
  var Layout := FDebugger.TargetLayout;
  var SelfHome := FDebugger.CurrentFrameParamHomeAddr(0);
  if SelfHome <> 0 then begin
    var SelfPtr: UInt64 := 0;
    if FDebugger.ReadProcessMemoryAt(SelfHome, @SelfPtr, Layout.PointerSize) and
       Consider(SelfPtr, True) then
      Exit(True);
  end;
  // Fallback (home slot unreadable / prologue not recognised / no home-slot
  // formula at all, which is the case on x86). Two passes: first demanding the
  // activation record this frame actually belongs to, then -- only if that
  // finds nothing, e.g. because the runtime class name is spelled differently
  // from the symbol -- accepting any, which is the pre-existing behaviour.
  if ScanFor(True) then
    Exit(True);
  Result := ScanFor(False);
end;

procedure TDebugSession.AppendClosureCapturedLocals(
  var Locals: TArray<TSessionVariable>);
begin
  if (FDebugger = nil) or (FDebugInfo = nil) then Exit;
  var FnName, Src: string;
  var Line: Integer;
  if not GetCurrentLocation(FnName, Src, Line) or not IsAnonBodyFunc(FnName) then Exit;
  var SelfAddr: UInt64;
  var CloClass: string;
  if not TryFindClosureSelf(SelfAddr, CloClass) then begin
    // We KNOW this frame is an anonymous-method body, so it has captured
    // variables whether or not we can reach them. Resolving them needs the
    // $ActRec class members from the symbol index, and every interactive read
    // waits only a bounded time for that index -- so on a cold one the captures
    // silently vanish and the variables view looks like the closure captured
    // nothing. Say so instead: an empty list is indistinguishable from a
    // truthful answer, and this one is not truthful.
    var Pending := Default(TSessionVariable);
    Pending.Name         := '<captured>';
    Pending.Value        := '<symbols not ready -- refresh to retry>';
    Pending.EvaluateName := '';
    Locals := Locals + [Pending];
    Exit;
  end;
  var Members: TArray<TClassMember>;
  if FDebugInfo.GetClassMembers(CloClass, Members) then
    for var M in Members do begin
      if M.Kind <> cmkField then Continue;
      // Skip the activation-record base internals so only the user's captured vars
      // surface. TD32 returns the base TInterfacedObject-like fields too (a name-based
      // skip is robust across mono/BPL; the DeclClass form varies by scenario, RSM
      // leaves it empty). Captured user vars never carry these names.
      if SameText(M.Name, 'FRefCount') or SameText(M.Name, 'FMonitor') then Continue;
      var LV := Default(TLocalValue);
      LV.Name       := M.Name;
      LV.Address    := SelfAddr + UInt64(M.FieldOffset);
      LV.TypeHint   := M.TypeName;
      LV.Kind       := lkLocal;
      // Read the field at its OWN width. Eight bytes unconditionally folds the
      // NEXT field into the high half on a 32-bit target: a captured `string`
      // came back as $2A030181CC -- a ten-digit address in a four-byte process --
      // and rendered as a read failure. An Integer survived it only because the
      // formatter masks the high half away.
      LV.ValueValid := FDebugger.ReadProcessMemoryAt(LV.Address, @LV.RawValue,
        LocalReadSize(LV.TypeHint, FDebugger.TargetLayout.PointerSize));
      Locals := Locals + [LocalToSession(LV)];
    end;
  AppendAnonMethodParams(Locals, FnName, CloClass);
end;

// Surface the anonymous method's OWN declared parameters. No local/param provider
// carries their stack slots (the anon body frame has no BPREL/local record), but
// the method SIGNATURE does (TD32 ARGLIST). Map each declared param to its Win64
// ABI home slot -- Self is slot 0, so declared params start at slot 1 -- and read
// the value. A CV ARGLIST is a bare type list with no names, so parameters are
// labelled positionally (arg1, arg2, ...).
procedure TDebugSession.AppendAnonMethodParams(
  var Locals: TArray<TSessionVariable>; const FnName, CloClass: string);
begin
  var MethodName := FnName;
  var Dot := FnName.LastIndexOf('.');
  if Dot >= 0 then
    MethodName := FnName.Substring(Dot + 1);
  var Params: TArray<TMethodParam>;
  var HasSelf: Boolean;
  if not FDebugInfo.TryGetMethodParams(CloClass, MethodName, Params, HasSelf) then Exit;
  for var I := 0 to High(Params) do begin
    var AbiIndex := I;
    if HasSelf then Inc(AbiIndex);   // Self occupies ABI slot 0
    var LV: TLocalValue;
    if not FDebugger.ReadParamAtHomeSlot(AbiIndex, Params[I], LV) then
      Continue;
    LV.Name := Format('arg%d', [I + 1]);
    // A single param that fails to read / format must not lose the other locals.
    try
      Locals := Locals + [LocalToSession(LV)];
    except
      on E: Exception do
        DapLog(Format('AnonParams:   arg%d format EXC %s: %s', [I + 1, E.ClassName, E.Message]));
    end;
  end;
end;

// Resolve a single named variable. Prefers a top-frame local (so the result
// carries an expansion handle for a class/record/array); otherwise falls back to
// evaluating the name as an expression (fields, globals, dotted paths).
function TDebugSession.GetVariable(const Name: string): TSessionVariable;
begin
  Result := Default(TSessionVariable);
  Result.Name         := Name;
  Result.EvaluateName := Name;
  if (FState <> dsStopped) or (FDebugger = nil) then begin
    Result.Value := '<not stopped>';
    Exit;
  end;
  for var V in GetLocals do
    if SameText(V.Name, Name) then
      Exit(V);
  var R := Evaluate(Name);
  if R.Success then begin
    Result.Value    := R.Value;
    Result.TypeName := R.TypeName;
  end
  else
    Result.Value := R.ErrorText;
end;

function TDebugSession.FormatExprValue(const E: TExprValue): string;
begin
  // Delegated rather than duplicated. This used to be a byte-identical copy of
  // the expander's, and the two drifted: the expander's learned to carry
  // ValueKind -- the only thing that tells a flattened dynamic array from a
  // genuine typed pointer, both spelled `^T` -- while this one kept dropping
  // it, so expanding `MRec.Tags` rendered `[4, 5, 6]` and evaluating the same
  // field rendered a bare address.
  Result := FExpander.FormatExprValue(E);
end;

function TDebugSession.Evaluate(const Expr: string): TSessionEvalResult;
begin
  // Delegate to the rich frame-scoped path so a bare Evaluate gets the same
  // class/handle decoration (F8). No frame was named, so it resolves against the
  // session's DEFAULT frame -- which at an exception stop is the frame that
  // raised or called the faulting code, not the raise/fault site itself (F11).
  Result := EvaluateForFrame(Expr, DEFAULT_FRAME_INDEX);
end;

// Frame-scoped rich evaluate: ExprEval + the full class/VMT/nil/variant-array
// decoration block, ported verbatim from the DAP evaluate handler so both the
// DAP and MCP frontends produce identical hover/watch rendering and expandable
// results. Warm-up + miss-cache stay in the frontend, which re-invokes this on a
// miss (IsValid=False) after warming module providers.
function TDebugSession.EvaluateForFrame(const Expr: string;
  FrameIndex: Integer; ThreadId: Cardinal = 0;
  AllowCalls: Boolean = True): TSessionEvalResult;
begin
  var Guard := InteractiveWait;   // bound symbol-index waits (F14)
  Result := Default(TSessionEvalResult);
  if (FState <> dsStopped) or (FDebugger = nil) or (FDebugger.ProcessHandle = 0) then begin
    Result.Success   := False;
    Result.IsValid   := False;
    Result.ErrorText := 'Cannot evaluate: the debuggee is not stopped. Pause or wait for a stop first.';
    Result.Value     := Result.ErrorText;
    Exit;
  end;

  EnsureRtti;    // lazy-create FRtti so ExprEval / VMT probes can read the target
  SyncExpander;  // MakeClassExpansion / MakeVariantArrayExpansion need current deps

  // SelectFrame reads the trimmed frame cache; at an exception stop it needs it
  // populated so frame 0 retargets off the RTL raise-plumbing to the user frame (F11).
  // Selecting a frame indexes the cache the last GetCallStack filled, and an
  // index into an EMPTY cache is silently unselectable -- evaluation then falls
  // back to the stopped top frame and answers with the WRONG frame's locals
  // rather than saying anything. A caller that asks for frame N without having
  // fetched the stack (an MCP evaluate, a watch issued before the stack panel
  // is opened) hit exactly that. Fill the cache first, through GetCallStack, so
  // the indexing matches what a client would have seen.
  if (Length(FLastFrames) = 0) and (FStoppedOnException or (FrameIndex > 0)) then
    GetCallStack;
  // DEFAULT_FRAME_INDEX means the caller named no frame, which is NOT the same
  // as naming frame 0: clearing alone would evaluate against the raw stopped
  // context, and at an exception stop that is the raise/fault site with no user
  // locals in scope. Point the engine at the default frame without recording a
  // selection, so this stays overridable by an explicit one.
  if FrameIndex = DEFAULT_FRAME_INDEX then begin
    ClearFrame;
    ApplyDefaultFrame;
  end
  else
    SelectFrame(FrameIndex, ThreadId);
  try
    var Val: TExprValue := Default(TExprValue);
    var Display: string;
    var Eval := TExprEvaluator.Create(FDebugger, FRtti, FDebugInfo, AllowCalls);
    // A denied getter is refused even in a watch / Debug Console, where calls
    // are otherwise allowed because the user typed the expression. Only DENY
    // bites here -- auto-evaluation of an allowed getter still needs no help, a
    // typed watch already consented. nil when there is no policy.
    if FSafePolicy <> nil then
      Eval.CallVetoed :=
        function(MethodKey: string): Boolean
        begin
          Result := FSafePolicy.Resolve([MethodKey]) = svDeny;
        end;
    try
      if Eval.Evaluate(Expr, Val) then begin
        if not FExpander.TryFormatExprValue(Val, Display) then begin
          Val.IsValid  := False;
          Val.TypeHint := Display;
        end;
      end else
        Display := Val.TypeHint;  // error message like '<X: not found>'
    finally
      Eval.Free;
    end;

    // A variable CAPTURED by an anonymous method is listed among the locals but
    // was not resolvable by name: inside a closure body the captured variables
    // are fields of the hidden $ActRec Self object, and only this layer knows
    // that -- the evaluator sees an empty stack-local set and answers
    // `<CapStr: not found>` for a name the variables view is displaying right
    // next to it. Look it up the same way the locals list builds it.
    if not Val.IsValid and IsPlainIdentifier(Expr) then begin
      var Captured: TArray<TSessionVariable>;
      AppendClosureCapturedLocals(Captured);
      for var C in Captured do
        if SameText(C.Name, Expr) then begin
          Result.Success    := True;
          Result.IsValid    := True;
          Result.Value      := C.Value;
          Result.TypeName   := C.TypeName;
          Result.Handle     := C.Handle;
          Result.Expandable := C.Expandable;
          // A captured variable is a field of the hidden $ActRec object, so it
          // has just as real an address as any other field -- carry it, or a
          // watch on it would be the one row in the panel with no memory view.
          Result.Address     := C.Address;
          Result.DataAddress := C.DataAddress;
          Result.ValueSize   := C.ValueSize;
          Exit;
        end;
    end;

    // An untyped `Pointer` that holds an object is shown as that object. For any
    // other declared type the bits prove nothing: a set, an integer or an array
    // whose value happens to be the address of an object is not one.
    if Val.IsValid and SameText(Val.TypeHint, 'Pointer') and FExpander.Readers.IsDeclaredObject(Val.TypeHint, 0, Val.RawValue) then
      Val.TypeHint := FRtti.GetInstanceClassName(Val.RawValue);

    // Class / record decoration: show `$addr (TFoo)` (or `nil (TFoo)`), and mint a
    // member/RTTI expansion so the frontend can offer an expand chevron.
    var ExpHandle: TVarHandle := 0;
    var Kind: Byte := 0;
    if (Val.TypeHint <> '') and (FDebugInfo <> nil) then
      Kind := FDebugInfo.LookupTypeKind(Val.TypeHint);
    // Win64 spills the `E` of an `on E: Exception do` clause as a pointer to the
    // reference. The declared type says a class, so a slot that holds no object
    // while what it points at is one is that second pointer.
    if Val.IsValid and (Kind = TK_CLASS) and (Val.RawValue >= 65536) and (FRtti <> nil) and
       not FRtti.IsClassInstance(Val.RawValue) then begin
      var Reference: UInt64 := 0;
      if FDebugger.ReadProcessMemoryAt(Val.RawValue, @Reference, FDebugger.TargetLayout.PointerSize) and
         FExpander.Readers.IsDeclaredObject(Val.TypeHint, Kind, Reference) then
        Val.RawValue := Reference;
    end;
    // A Variant is a LEAF: FormatLocalValue has already decoded the TVarData
    // into `varInteger: 142`, and overwriting that with the address form throws
    // the value away. It gets here because the underlying TVarData IS a struct,
    // so whether the decoration fires depends on what the binary's type table
    // happens to expose -- on Win32 `Variant` reported members and every
    // Variant-returning call rendered as `$1060000 (Variant)`, while the same
    // expression on Win64 rendered correctly. Same test the reader dispatches
    // on, so the two cannot disagree about what counts as a Variant.
    // The VarArray expansion below still runs: it only mints a handle.
    var RendersAsVariant :=
      SameText(Val.TypeHint, 'Variant') or SameText(Val.TypeHint, 'OleVariant') or
      SameText(Val.TypeHint, 'TVarData') or (Kind = TK_VARIANT);
    if Val.IsValid and (Val.TypeHint <> '') and (not RendersAsVariant) and
       ((Kind = 0) or IsExpandableTKind(Kind)) then begin
      var Members: TArray<TClassMember>;
      var HasMembers := FExpander.GetDisplayMembers(Val.TypeHint, Members) and
                        (Length(Members) > 0);
      var IsClassInst := FExpander.Readers.IsDeclaredObject(Val.TypeHint, Kind, Val.RawValue);
      if IsExpandableTKind(Kind) or HasMembers or IsClassInst then begin
        // A reference that leads to no object (freed, never assigned) is still what
        // the variable holds. Its own address is neither the value nor an object.
        var IsDeadReference := (Kind = TK_CLASS) and not IsClassInst;
        var DisplayAddr: UInt64;
        if IsClassInst or IsDeadReference then
          DisplayAddr := Val.RawValue
        else
          DisplayAddr := Val.Address;
        // Which class to NAME. The locals reader labels an object with the class
        // its VMT says it IS (FormatTyped prefers the runtime name over the
        // declared one), and this path labelled it with the DECLARED type, so
        // the same object read differently depending on which pane asked.
        // Measured on Hydra2: `AOwner`, declared TComponent and holding the
        // TApplication, was `(TApplication)` in locals and `(TComponent)` from
        // evaluate.
        //
        // Only the LABEL changes. Result.TypeName keeps the declared type and
        // the expansion is still minted from it, so member resolution cannot
        // start depending on whether a runtime class happens to be covered by
        // the loaded debug info.
        var DisplayType := Val.TypeHint;
        if IsClassInst then begin
          var RuntimeClass := FRtti.GetInstanceClassName(Val.RawValue);
          if RuntimeClass <> '' then
            DisplayType := RuntimeClass;
        end;
        if (Kind = TK_CLASS) and (Val.RawValue = 0) then
          Display := Format('nil (%s)', [DisplayType])
        else
          Display := Format('$%x (%s)', [DisplayAddr, DisplayType]);
        if (DisplayAddr >= 65536) and (HasMembers or IsClassInst) and not IsDeadReference then
          ExpHandle := FExpander.MakeClassExpansion(DisplayAddr, Val.TypeHint, Expr);
      end;
    end;

    // VarArray Variant: mint an array expansion (returns 0 for non-arrays). Runs
    // after class/record decoration so a class ref doesn't trigger it.
    if (ExpHandle = 0) and Val.IsValid and (Val.Address <> 0) then
      ExpHandle := FExpander.MakeVariantArrayExpansion(Val.Address, Expr);

    Result.Success    := Val.IsValid;
    Result.IsValid    := Val.IsValid;
    Result.RawValue   := Val.RawValue;
    // A watch row is addressable exactly when the expression named storage --
    // an lvalue. `Sum + 1` and a method's return value are rvalues and stay at
    // 0, which is what stops a frontend offering a memory view on a number that
    // exists nowhere in the debuggee.
    Result.Address := Val.Address;
    // Kind here is the DECLARED type's kind, already resolved above for the
    // decoration block; ValueKind is what the expression YIELDS and answers for
    // the cases a name cannot (TD32 spells a dynamic array like a pointer).
    var PayloadKind := Kind;
    if PayloadKind = 0 then
      PayloadKind := Val.ValueKind;
    Result.DataAddress := PayloadAddress(PayloadKind, Val.TypeHint, Val.RawValue);
    Result.ValueSize   := ValueByteSize(PayloadKind, Val.TypeHint, Result.Address,
                            Result.DataAddress, ExpHandle);
    Result.Value      := Display;
    Result.TypeName   := Val.TypeHint;
    Result.Handle     := ExpHandle;
    Result.Expandable := ExpHandle <> 0;
    if not Val.IsValid then
      Result.ErrorText := Display;
  finally
    ClearFrame;  // never leave a stale active frame across a resume
  end;
end;

function TDebugSession.GetExceptionDetails: TSessionExceptionInfo;
begin
  Result := Default(TSessionExceptionInfo);
  if FDebugger = nil then
    Exit;
  Result.ExceptionClass := FDebugger.LastExceptionClass;
  Result.Message        := FDebugger.LastExceptionMessage;
  Result.Description    := FDebugger.LastExceptionDesc;
  Result.OsThreadId     := FStopTid;
  Result.ObjectVA       := FDebugger.CurrentExceptionObject;
  Result.Frames         := GetCallStack;
end;

function TDebugSession.Snapshot: TCompactSnapshot;
const
  // A generous preview so the compact snapshot is not misleadingly shallow (F12).
  // get_call_stack still returns the complete stack.
  MAX_TOP_FRAMES = 32;
begin
  var Guard := InteractiveWait;   // one shared symbol-index budget for the whole snapshot (F14)
  Result := Default(TCompactSnapshot);
  Result.State      := FState;
  Result.StopReason := FStopReason;
  Result.OsThreadId := FStopTid;
  if FState <> dsStopped then
    Exit;

  var FnName, SrcFile: string;
  var Ln: Integer;
  if GetCurrentLocation(FnName, SrcFile, Ln) then begin
    Result.CurrentFunction := FnName;
    Result.CurrentFile     := SrcFile;
    Result.CurrentLine     := Ln;
  end;

  var Frames := GetCallStack;
  if Length(Frames) > MAX_TOP_FRAMES then
    SetLength(Frames, MAX_TOP_FRAMES);
  Result.TopFrames := Frames;
  Result.Locals    := GetLocals;

  if FStoppedOnException then begin
    Result.HasException := True;
    Result.Exception_   := GetExceptionDetails;
  end;
  if FStopReason = srDataBreakpoint then
    Result.DataBreakpointDescription := BuildDataBreakpointDescription;
  Result.BreakpointConditionError := FBpConditionError;
end;

function TDebugSession.DrainDebuggeeOutput: TArray<string>;
begin
  Result := FDebuggeeOutput.ToArray;
  FDebuggeeOutput.Clear;
end;

function TDebugSession.DrainExceptionLog(out Dropped: Integer): TArray<TLoggedException>;
begin
  Result  := FExceptionLog.ToArray;
  Dropped := FExceptionLogDropped;
  FExceptionLog.Clear;
  FExceptionLogDropped := 0;
end;

function TDebugSession.DrainDebuggerOutput: TArray<string>;
begin
  Result := FDebuggerOutput.ToArray;
  FDebuggerOutput.Clear;
end;


end.
