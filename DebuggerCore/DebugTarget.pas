unit DebugTarget;

// Target-agnostic debugger contract used by the DAP layer and the expression
// evaluator. The Win64 process-API implementation is `TWinDebugger`
// (WinDebuggerBase.pas); a future Win32 (or attach-mode, or remote) target
// implements the same interface.
//
// Types previously declared inside WinDebuggerBase.pas (TStopReason,
// TRegisterSnapshot, TLocalValue, TStackFrame, the event callback
// signatures, TBreakpointRec, TBpSpec, TCommand) live here so that
// alternative implementations don't have to depend on WinDebuggerBase.

interface

uses
  System.SysUtils, Winapi.Windows, DebugInfoTypes, ExceptionRules, TargetLayout,
  Disassembler;

type
  // srAttach: the break that ends an attach, kept as a stop on request
  // (IAttachStopTarget). Last on purpose: the ordinals of the others stay.
  TStopReason = (srEntry, srBreakpoint, srStep, srException, srPause,
    srDataBreakpoint, srAttach);

  // Instruction-granularity stepping (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 1).
  // Deliberately NOT the same as the source-level TStepMode: "advance until the
  // source line changes" has no terminating condition in code with no line
  // table, which is exactly the code someone steps through one instruction at a
  // time.
  //
  //   iskInto -- one trap-flag step; land wherever it goes, including inside a
  //              callee.
  //   iskOver -- the same, EXCEPT for an instruction that must not be
  //              single-stepped: a `call` (stepping it would enter the callee)
  //              and a `rep`-prefixed string instruction (the trap fires once
  //              per ITERATION, so a trap-flag step retires one iteration and
  //              leaves the PC where it was). Both run to a one-shot breakpoint
  //              at PC + the DECODED length instead.
  //   iskOut  -- run to this frame's return address, which comes from `.pdata`
  //              on x64 and from [EBP+4] on x86 (IDebugTarget's own
  //              CallerReturnAddress). Where neither can prove one, it REFUSES;
  //              unlike the source-level step-out it never degrades to
  //              single-stepping, which cannot terminate without a line table.
  TInstructionStepKind = (iskInto, iskOver, iskOut);

  // A fully-decided instruction step, handed to the debug loop. The DECISION
  // (decode, refuse, choose trap flag vs one-shot) is made on the requesting
  // thread while the target is stopped, because a refusal has to be synchronous;
  // the EXECUTION has to happen on the Run thread, because ContinueDebugEvent
  // must be called from the thread that called WaitForDebugEvent. This record is
  // what crosses between the two.
  TInstrStepPlan = record
    Kind:        TInstructionStepKind;
    // True  -> arm the trap flag and take exactly one step.
    // False -> plant a one-shot breakpoint at ResumeVA and run full speed.
    UseTrapFlag: Boolean;
    ResumeVA:    UInt64;
    // Smallest stack pointer a ResumeVA hit may have and still be OUR step
    // landing. A recursive callee returns to the SAME address one (or many)
    // frames deeper, where the stack pointer is LOWER; without this the step
    // reports the right address in the wrong incarnation. 0 = no constraint.
    MinResumeSP: UInt64;
  end;

  // A step taken at a FIRST-CHANCE EXCEPTION stop.
  //
  // At an exception there is no "next line": the faulting instruction is not
  // going to complete, and the flow of control that continues from here is the
  // SEH dispatch. So all three source-level step kinds mean the same thing
  // there -- run to the first `except` or `finally` block up the stack that
  // actually receives this exception, and stop in the user's own source.
  //
  // The trap flag cannot express that. Measured with DevTools\ExcHandlerProbe
  // (docs/EH_FORMAT_NOTES.md): armed at the stop and resumed with
  // DBG_EXCEPTION_NOT_HANDLED, TF produces NO single-step event at all on
  // native x64, and on WOW64 only for a software raise, landing inside
  // ntdll32!KiUserExceptionDispatcher. A one-shot breakpoint planted at the
  // handler block is the only mechanism that works.
  //
  // Decided on the requesting thread (a refusal has to be synchronous) and
  // executed on the Run thread, exactly like TInstrStepPlan.
  TExceptionStepPlan = record
    // Every plantable block of the first frame that can receive the exception.
    // More than one when that frame's `except` carries several `on` clauses:
    // only the MATCHING clause's block ever executes, so planting all of them
    // and letting the first hit win is exact, whereas re-deriving Delphi's
    // class-matching rules here would be a second implementation of them.
    HandlerVAs:  TArray<UInt64>;
    // The thread whose exception this is. A hit on another thread is somebody
    // else's exception passing through the same block and must not end the step.
    ThreadId:    DWORD;
    // What the landing is, for the log and for the stop's own description:
    // "finally in Level2Finally (ExcNestFixture.dpr:58)".
    Description: string;
  end;

  // What an `except` block is, when one has been located from a routine's own
  // exception-dispatch data.
  //   ehbOnClause   -- the block of an `on <X>: <Class> do` clause. The alias
  //                    X names the exception object for the block's extent.
  //   ehbBareExcept -- a bare `except .. end`. The object has no source-level
  //                    name at all, which is what `$exception` exists for.
  // The two are mutually exclusive for one block, and that is load-bearing:
  // offering both names for the same handler would put a stale alias next to a
  // live pseudo-variable.
  TExcHandlerBlockKind = (ehbNone, ehbOnClause, ehbBareExcept);

  // One located `except` block of the routine a PC is standing in.
  //
  // [StartVA, EndVA) is the block's real extent, not a guess: dcc wraps every
  // handler body in a compiler-generated `try .. finally` (it is what calls
  // System.@DoneExcept), and that finally's scope-table entry is the narrowest
  // protected range containing the block's second byte. See docs/EH_FORMAT_NOTES.md.
  TExcHandlerBlock = record
    Kind:       TExcHandlerBlockKind;
    StartVA:    UInt64;   // first instruction of the block
    EndVA:      UInt64;   // one past its last instruction
    ClassVmtVA: UInt64;   // ehbOnClause only: the VMT the `on` clause names
  end;

  // How one synthetic-call argument has to be materialised in the TARGET.
  //
  // This replaces a plain "is it a float" Boolean, which was sufficient on x64 --
  // there every argument occupies exactly one 8-byte slot BY POSITION and only
  // the register file (integer vs XMM) differs -- and is not sufficient on x86.
  // Measured with DevTools\Win32FloatArgProbe:
  //
  //   * A parameter takes one of EAX/EDX/ECX only if it fits 32 bits AND is not
  //     a float. Everything else goes on the stack and consumes NO register
  //     slot, so ordinals declared after it keep taking registers:
  //     `Foo(A: Integer; B: Double; C: Integer)` puts A in EAX, B on the stack
  //     and C in EDX.
  //   * Stack widths differ: Single 4, Double 8, Int64/Currency 8, and
  //     Extended 12 -- ten bytes padded to a 4-byte boundary.
  //
  // ArgValues carries each value in the TARGET's own encoding for its type: a
  // Single as its 4-byte pattern, a Currency as the scaled Int64. The one
  // exception is Extended, which travels as DOUBLE bits because that is all an
  // 8-byte slot can hold; the x86 placement widens it to 80 bits on the way in.
  TSyntheticArgKind = (
    sakOrdinal,    // fits one pointer-sized register slot
    sakInt64,      // 8 bytes, integer-shaped -- Currency and Comp included
    sakSingle,     // 4-byte IEEE
    sakDouble,     // 8-byte IEEE, plus TDateTime and the Double aliases
    sakExtended    // 10-byte x87 on Win32; a true alias of Double on Win64
  );

  // DAP exception-filter switches. Each flag toggles whether a class of
  // exceptions stops the debuggee at the user-visible level. Defaults
  // (delphi=on, av=on, all=off, unhandled=on) match the historical
  // hardcoded behaviour so the filter UI is purely additive.
  TExceptionFilter = (
    efDelphi,         // first-chance Delphi-raised exceptions ($0EEDFADE)
    efAccessViolation,// first-chance access violations
    efAllFirstChance, // every other first-chance exception (noisy)
    efUnhandled       // second-chance / never-handled exceptions
  );
  TExceptionFilters = set of TExceptionFilter;

const
  DEFAULT_EXCEPTION_FILTERS: TExceptionFilters =
    [efDelphi, efAccessViolation, efUnhandled];

type

  // A 64-bit SUPERSET of both register files. A 32-bit target fills the same
  // fields from its own registers -- Eip into Rip, Esp into Rsp, and so on --
  // leaving R8..R15 zero, so a consumer that reads a physical name gets a
  // correct value on x64 and a meaningless one on x86.
  //
  // Consumers that want a ROLE ("the program counter", "the frame pointer")
  // rather than a specific physical register must use the accessors below.
  // Physical names are for the x64 implementation itself and for the DAP
  // Registers view, which is deliberately showing the machine's real registers.
  TRegisterSnapshot = record
    Rip, Rsp, Rbp:                           UInt64;
    Rax, Rbx, Rcx, Rdx, Rsi, Rdi:            UInt64;
    R8,  R9,  R10, R11, R12, R13, R14, R15:  UInt64;
    EFlags:                                  UInt32;
    Valid:                                   Boolean;

    function Pc: UInt64;        // RIP / EIP
    function StackPtr: UInt64;  // RSP / ESP
    function FramePtr: UInt64;  // RBP / EBP
  end;

  // The debug-register file, expressed as a ROLE rather than a layout: DR0..DR3
  // hold the watched addresses, DR6 reports what fired, DR7 controls arming.
  // Both bitnesses share this 64-bit shape; a 32-bit target simply never fills
  // the high halves, exactly as TRegisterSnapshot works.
  TDebugRegisters = record
    Dr:  array[0..3] of UInt64;
    Dr6: UInt64;
    Dr7: UInt64;
  end;

  // A hardware watchpoint hit, as the event pump saw it. The firing THREAD is
  // part of the answer, not decoration: "who wrote this" is the question a
  // watchpoint exists to answer.
  TWatchpointHit = record
    ThreadId:   DWORD;
    Slot:       Integer;  // lowest DR that fired, -1 when none
    FiredSlots: Byte;     // bitmask: two slots can trip on one instruction
    Address:    UInt64;   // what that DR was armed on
    Pc:         UInt64;   // where the target was when the trap arrived
    SizeBytes:  Integer;  // width the slot was armed at, for OldValue/NewValue
    // A write watchpoint traps AFTER the store completes, so NewValue is read
    // at the trap; OldValue is whatever NewValue was at the PREVIOUS hit (or at
    // arm time for the first one) -- captured by the allocator, not decoded
    // from the trap itself. Zero-extended into the low SizeBytes.
    OldValue:   UInt64;
    NewValue:   UInt64;
    Description: string;  // the allocator's OwnerDescription -- who asked for it
  end;

  // What one data-breakpoint command asks the engine to do, queued and run on
  // the debug thread exactly like a source breakpoint spec (arming touches
  // thread contexts). Clear=True targets an existing Slot instead of arming a
  // new address.
  TDataBpArmSpec = record
    Clear:            Boolean;
    Slot:             Integer;   // meaningful only when Clear = True
    Address:          UInt64;
    SizeBytes:        Integer;
    WriteOnly:        Boolean;
    OwnerDescription: string;
  end;

  TLocalValue = record
    Name:       string;
    TypeHint:   string;
    RbpOffset:  Integer;
    Address:    UInt64;
    Kind:       TLocalKind;
    RawValue:   UInt64;
    ValueValid: Boolean;
    DerefValue: UInt64;
    DerefValid: Boolean;
    ParamStatus: TSymbolParamStatus;
                             // Parameter, body local, or not stated by any
                             // provider. Decides a question the TYPE cannot: an
                             // open array and a dynamic array have identical
                             // type records, and an open array only ever occurs
                             // as a parameter. The unknown state is load-bearing
                             // -- see TSymbolParamStatus.
    PointeeKind: Byte;       // What this local's type POINTS AT (0 = unknown).
                             // A different question from TypeKind and not
                             // derivable from the spelling: a dynamic array and
                             // a plain typed pointer both read `^T`, so only the
                             // provider that owns the type table can say which
                             // one a `^T` local really is. Reading a genuine
                             // `^T2` as an array of T2 because it happens to
                             // point at a live `array of T1` header renders a
                             // wrong length and strides past the buffer.
    TypeKind:    Byte;       // The kind of this local's own declared type, already
                             // resolved by the provider that produced it
                             // (TK_DYNARRAY, TK_RECORD, ...; 0 = unknown).
                             // A resolved ANSWER rather than a type id, because
                             // an id only means something inside the table it
                             // came from -- TD32 and RSM number the same local
                             // differently, and swapping them resolves to an
                             // unrelated type.
    RegId:      Word;        // 0 = stack-allocated (Address valid).
                             // > 0 = register-allocated; runtime value
                             // read through GetRegisters instead of
                             // ReadProcessMemoryAt(Address).
    Unavailable: string;     // '' = the value was read. Otherwise why it is
                             // not readable at this point of the routine (an
                             // x64 leaf that has not stored the parameter yet,
                             // or never does): Address is 0, ValueValid False,
                             // and the value renders as `<Type: reason>`.
    ExtentBytes: Integer;    // For a variable with no known type: how many bytes
                             // it has at most, from the address of the next
                             // symbol. 0 = not bounded, or the type is known.
    TypeInfoAddr: UInt64;    // The type's RTTI in the debuggee, 0 = none known.
    SlotAddress: UInt64;     // 0 = the value is in its own slot, at Address.
                             // Otherwise the parameter was passed by reference
                             // under the type of the value (a const record, for
                             // one): the slot at SlotAddress holds the pointer
                             // and Address is where the value is.
  end;

  // WHICH mechanism produced a frame. Diagnostic only -- nothing branches on it
  // -- but a stack is assembled by several independent mechanisms and a frame
  // that turns out to be wrong reads exactly like a correct one, so without this
  // the first question after "this frame is bogus" ("who emitted it?") can only
  // be answered by guessing. It has been answered wrongly three times.
  TFrameOrigin = (
    foUnknown,          // not tagged (a producer that has not been instrumented)
    foSeed,             // frame 0, straight from the thread context
    foEbpChain,         // followed a saved-EBP link that validated
    foPrologueProbe,    // return address found near ESP, frame not yet established
    foFramelessRecover, // inserted for a framed caller a frameless routine hid
    foDbgHelpTail,      // spliced from dbghelp below a verified join
    foDbgHelpWhole,     // dbghelp's entire walk, taken because ours had nothing
    foSynthesizedSeed,  // walker produced nothing; frame 0 rebuilt from context
    // Raw stack scan (opt-in, see IDebugTarget.RawStackCandidates). NEVER
    // produced by the ordinary walk, and never mixed into it: these say where a
    // return address IS, not that it is still live.
    foRawProven,        // decoded: the instruction ending here IS a call
    foRawUnproven,      // in executable code, but no boundary to decode from
    // x86: unwound by following the code of its callee to the `ret` (the slot
    // of the return address, what the `ret` removes, EBP after the return).
    // The frame of a caller that no saved-EBP link leads to -- the caller of a
    // routine without a frame -- has this origin. Last on purpose: the values
    // above keep their ordinals.
    foCodePath
  );

  TStackFrame = record
    IP:           UInt64;
    FunctionName: string;
    SourceFile:   string;
    SourceLine:   Integer;
    // The frame pointer register (RBP / EBP) as this frame has it. On x86 the
    // caller of a routine without a frame has its OWN EBP here (the callee
    // never changed it), and the routine without a frame has that same value:
    // it has no frame of its own. 0 when the walk does not know it.
    FrameRBP:     UInt64;
    // The stack pointer of the frame: for a caller, what it is once its callee
    // has returned. 0 when the walk does not know it.
    FrameRSP:     UInt64;
    FuncEntryVA:  UInt64;   // VA of the frame's function entry (for prolog)
    Origin:       TFrameOrigin;
  end;

  // One word of the thread's stack that could be a return address.
  //
  // "Could": position is established, LIVENESS IS NOT. A return address left by
  // a call that has already returned is still sitting there and still decodes
  // as call-adjacent, and nothing on the stack distinguishes it from a live one
  // without a frame chain -- which is precisely what is missing when this is
  // used. Callers must present these apart from walked frames, never merged.
  TRawStackCandidate = record
    StackAddr: UInt64;   // where the word was found (orders the results)
    PC:        UInt64;   // the code address the word holds
    Proven:    Boolean;  // the instruction ending at PC was DECODED as a call
  end;

  // Which identity a breakpoint carries. A SOURCE breakpoint is keyed on
  // (SourceFile, SourceLine); an ADDRESS breakpoint is keyed on
  // (ModuleName, Rva) instead -- see TAddrBpSpec. Internal one-shot/step
  // breakpoints (stepping, raise-catch, resume points) are created with the
  // default bkSource and are never reported through this distinction anyway:
  // they live only in the engine's own FBreakpoints, never in
  // TDebugSession's separate user-facing breakpoint list.
  TBreakpointKind = (bkSource, bkAddress);

  TBreakpointRec = record
    VA:           UInt64;
    Rva:          UInt64;
    OrigByte:     Byte;
    SourceFile:   string;
    SourceLine:   Integer;
    IsOneShot:    Boolean;
    IsPlanted:    Boolean;
    Condition:    string;
    HitCondition: string;
    LogMessage:   string;
    HitCount:     Integer;
    Kind:         TBreakpointKind;  // bkSource (default) or bkAddress
    ModuleName:   string;           // bkAddress only: '' = main exe, else lowercase file name
    // Set by PlantInt3 when it declined to plant a user's source breakpoint
    // here: the address is not the start of an instruction. A refused record
    // owns no byte and takes no hit; it stays in the list so that the line is
    // still known to carry a breakpoint.
    Refused:      Boolean;
    // The record is a COPY of a source breakpoint: the same line emitted a
    // second time in another piece of the same routine (x64: the funclet of a
    // `finally` block). The records of one source line share one hit count.
    IsCopy:       Boolean;
    // bkSource registered before the startup break: the address of its line
    // record, from which Rva is decided again once the image can be read (the
    // entry rule reads the routine's code). 0 once decided.
    LineRva:      UInt64;
    // A one-shot that ends a run past a `rep` string instruction, planted at
    // the instruction after it (TWinDebugger.StartRunPast).
    RunPast:      Boolean;
  end;

  // The managed result kinds a synthetic call can leave behind, one per RTL
  // finalizer (see IDebugTarget.RetainCallResult). Dynamic arrays and records
  // with managed fields are absent on purpose: their finalizers need the
  // type's TypeInfo address, which the call site does not have.
  TCallResultKind = (crkUnicodeString, crkAnsiString, crkWideString,
    crkInterface, crkVariant);

  TCommandKind = (ckContinue, ckStepInto, ckStepOver, ckStepOut, ckPause,
    ckSetBreakpoints, ckSetDataBreakpoints, ckSetAddressBreakpoints,
    ckStepInstruction, ckStepToHandler);

  TBpSpec = record
    SourceFile:    string;
    Lines:         TArray<Integer>;
    Conditions:    TArray<string>;
    HitConditions: TArray<string>;
    LogMessages:   TArray<string>;
  end;

  // Address-breakpoint set for ONE module, identity-keyed the same way TBpSpec
  // is keyed by SourceFile: a repost REPLACES every address breakpoint
  // previously registered for ModuleName, never merges. Rvas are offsets from
  // the module's OWN base, resolved by the CALLER (TDebugSession, which owns
  // the module table via GetModules) -- the engine only knows how to turn a
  // currently-loaded module's name into its live base address (FImageBase for
  // '', FDllBases otherwise) and plant there. A module not currently loaded
  // means the whole spec is silently dropped: no VA can be computed, so
  // nothing is planted and nothing lingers half-resolved
  // (docs/DISASSEMBLY_PLAN.md, "Address breakpoints").
  TAddrBpSpec = record
    ModuleName:    string;   // '' = the main exe; lowercase file name otherwise
    Rvas:          TArray<UInt64>;
    Conditions:    TArray<string>;
    HitConditions: TArray<string>;
    LogMessages:   TArray<string>;
  end;

  TCommand = record
    Kind:       TCommandKind;
    ThreadId:   DWORD;    // step target for ckStep*: 0 = the currently-stopped thread
    BpSpec:     TBpSpec;
    DataBpSpec: TDataBpArmSpec;
    AddrBpSpec: TAddrBpSpec;
    InstrStep:  TInstrStepPlan;   // ckStepInstruction only
    ExcStep:    TExceptionStepPlan;  // ckStepToHandler only
  end;

  TOnStopped     = procedure(Reason: TStopReason; const SourceFile: string;
    SourceLine: Integer) of object;
  TOnExited      = procedure(ExitCode: Integer) of object;
  TOnOutput      = procedure(const Text: string) of object;
  TOnDllLoaded   = procedure(const Name, Path: string;
    Base, ImageSize: UInt64) of object;
  TOnDllUnloaded = procedure(const Name: string; Base: UInt64) of object;
  TOnBpHit       = function(const BP: TBreakpointRec): Boolean of object;

  /// <summary>What the owner of a session's code analysis says about planting
  /// a user's source breakpoint at an address.</summary>
  TPlantVerdict = (
    /// <summary>Nothing is known about the address: no decoder, no code map
    /// for its module, or the module is not analysable yet. The engine falls
    /// back to its own test (the byte there must not be zero).</summary>
    pvNoAnalysis,
    /// <summary>Plant: the address is a proven instruction start, or nothing
    /// shows that it is not one.</summary>
    pvPlant,
    /// <summary>Do not plant: the address is shown to be something else than
    /// the start of an instruction.</summary>
    pvRefuse
  );

  /// <summary>Asked by the engine before it writes a user's source breakpoint.</summary>
  /// <param name="VA">Address the breakpoint would be written at.</param>
  /// <param name="Reason">For <c>pvRefuse</c>: what the address is, in words
  /// a user can read.</param>
  /// <returns>The verdict.</returns>
  TOnJudgePlant  = function(VA: UInt64; out Reason: string): TPlantVerdict of object;

  /// <summary>Asked by the engine for the other places a source line's code
  /// was emitted a second time within the same routine.</summary>
  /// <param name="VA">An address the line's breakpoint is planted at.</param>
  /// <returns>The addresses of the copies; empty when there are none or
  /// nothing is known.</returns>
  TOnPlantCopies = function(VA: UInt64): TArray<UInt64> of object;

  /// <summary>Told by the engine that a module which was mapped but NOT yet
  /// relocated at its load event has reached its entry point: it is relocated
  /// now and none of its code has run. Whatever was decided about its
  /// breakpoints at the load event can be decided again.</summary>
  /// <param name="Base">The module's load address.</param>
  TOnModuleRelocated = procedure(Base: UInt64) of object;

  // An exception that a `log` / `logStack` rule reported without stopping the
  // debuggee. Structured, so a frontend can hand it to a client as data instead
  // of a line of text to parse.
  TLoggedException = record
    Sequence:       Integer;                // numbered by the session, 1-based; the engine leaves 0
    ThreadId:       Cardinal;
    Code:           Cardinal;               // Win32 exception code
    Address:        UInt64;                 // ExceptionAddress
    FirstChance:    Boolean;
    ExceptionClass: string;                 // Delphi class, or a synthetic name for a native exception
    Message:        string;
    Action:         TExceptionAction;       // eaLog or eaLogStack
    RaiseFile:      string;                 // first frame with source; '' = not resolved
    RaiseLine:      Integer;
    Frames:         TArray<TStackFrame>;    // the raising thread's stack; eaLogStack only
  end;
  TOnExceptionLogged = procedure(const Entry: TLoggedException) of object;

  // Abstract debug-target contract. Implementations: TWinDebugger today,
  // future TWin32Debugger / TAttachedDebugger / TRemoteDebugger.
  // The step isolation as it stands in a live session.
  TStepIsolationState = record
    FrozenPerStep: Boolean;   // False under stepIsolation "none": nothing is ever frozen
    AutoRelease:   Boolean;   // the deadlock detector may release the frozen threads
    ReleaseMs:     Integer;   // the wait-state threshold that applies while AutoRelease
  end;

  /// <summary>Where a source breakpoint goes, and who is asked. A small
  /// interface of its own because <c>IDebugTarget</c> has a second implementer
  /// in the tests: the session obtains this one with <c>Supports</c>, and an
  /// engine that does not implement it simply plants as it always did.</summary>
  IBreakpointPlacement = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7312}']
    /// <summary>Installs the two questions the engine asks about a user's
    /// source breakpoint. Both run on the engine's thread, inside its event
    /// loop; an exception raised by either is logged and read as "nothing
    /// known".</summary>
    /// <param name="Judge">May the breakpoint be written at this address; nil
    /// leaves the engine with its own zero-byte test.</param>
    /// <param name="Copies">Where else the line's code was emitted within the
    /// same routine; nil plants no copies.</param>
    /// <param name="Relocated">Called at the entry point of a module that was
    /// not relocated at its load event; what it re-posts is planted before the
    /// module's first instruction runs. Nil: nothing is told.</param>
    procedure SetSourcePlantAdvice(const Judge: TOnJudgePlant; const Copies: TOnPlantCopies;
      const Relocated: TOnModuleRelocated);
    /// <summary>The addresses a source breakpoint on a line is planted at, as
    /// the engine would compute them now: one per line-table provider that
    /// knows the line, moved off a routine's entry onto its first statement,
    /// plus the copies <c>TOnPlantCopies</c> names.</summary>
    /// <param name="SourceFile">Source file name; a path is reduced to it.</param>
    /// <param name="Line">1-based line.</param>
    /// <returns>Virtual addresses, without repeats. Empty when the line
    /// resolves nowhere, and before the image base is known.</returns>
    function SourceBreakpointAddresses(const SourceFile: string; Line: Integer): TArray<UInt64>;
  end;

  /// <summary>Asks whether line information is on its way for the module that
  /// holds an address: being read, or read and not published yet.</summary>
  /// <param name="VA">A code address of the program.</param>
  /// <param name="ModuleName">The module's display name.</param>
  /// <returns>False when nothing is coming: what the readers say now is all
  /// there is to know.</returns>
  TOnLineSymbolsPending = function(VA: UInt64; out ModuleName: string): Boolean of object;

  /// <summary>Told when a step begins or stops waiting for symbols.</summary>
  TOnSymbolWaitChanged = procedure of object;

  /// <summary>A step that waits for the line information of the module it
  /// landed in. Default(TSymbolWaitState): no step waits.</summary>
  TSymbolWaitState = record
    Waiting:    Boolean;
    /// <summary>Where the step stands.</summary>
    VA:         UInt64;
    ModuleName: string;
    ElapsedMs:  UInt64;
  end;

  /// <summary>Steps that land in a module whose symbols are not there yet
  /// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "A step into a module whose symbols are
  /// on their way"). The engine keeps the debug event of the landing, so the
  /// whole program stands still, and puts the question again on every turn of
  /// its loop; when nothing is coming any more the landing is judged as if it
  /// had just happened. An interface of its own because <c>IDebugTarget</c> has
  /// a second implementer in the tests; obtained with <c>Supports</c>.</summary>
  ISymbolWaitTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7320}']
    /// <summary>Installs the question. Without it no step waits.</summary>
    /// <param name="Pending">Runs on the engine's thread, and only when a step
    /// has met code without a line; it must not wait and must not
    /// parse.</param>
    /// <param name="Changed">Called when a wait begins and when it ends, with
    /// <c>SymbolWait</c> already saying so; may be nil.</param>
    procedure SetSymbolWaitAdvice(const Pending: TOnLineSymbolsPending; const Changed: TOnSymbolWaitChanged);
    /// <summary>The wait in progress, if any.</summary>
    function SymbolWait: TSymbolWaitState;
  end;

  /// <summary>What the break that ends an attach does. Windows raises a
  /// breakpoint on a thread of its own inside the target once every thread and
  /// module of the process has been reported; the engine consumes it and lets
  /// the program run on unless it is asked, through this interface and before
  /// <c>Attach</c>, to report it as a stop (<c>srAttach</c>). An interface of
  /// its own because <c>IDebugTarget</c> has a second implementer in the
  /// tests.</summary>
  IAttachStopTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7316}']
    /// <summary>Chooses what the attach break does.</summary>
    /// <param name="Value">True: the program is left stopped at the break and
    /// a stop is reported for it, on the program's main thread. False (the
    /// default): the break is consumed and the program runs on.</param>
    procedure SetStopAfterAttach(Value: Boolean);
  end;

  /// <summary>What the engine's event loop had to put right, for reports and
  /// tests. An interface of its own because <c>IDebugTarget</c> has a second
  /// implementer in the tests; obtained with <c>Supports</c>.</summary>
  IEventLoopStats = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7317}']
    /// <summary>Breakpoint traps that arrived after the breakpoint whose byte
    /// raised them had been removed, and whose thread was put back on its
    /// instruction instead of being handed a breakpoint exception.</summary>
    /// <returns>Count since the process started.</returns>
    function LateBreakpointTraps: Integer;
    /// <summary>Debug events whose handling raised before the event was
    /// continued, and which the loop then continued itself.</summary>
    /// <returns>Count since the engine was created.</returns>
    function EventsContinuedAfterAFailedHandler: Integer;
  end;

  /// <summary>The hold of the other threads while one thread runs the
  /// instruction under a breakpoint whose byte is away
  /// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "The other threads are held while the
  /// byte is away"): its switch, and what it had to put right. An interface of
  /// its own because <c>IDebugTarget</c> has a second implementer in the
  /// tests; obtained with <c>Supports</c>.</summary>
  IBreakpointHoldTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7318}']
    /// <summary>Turns the hold on (the default) or off for the session.</summary>
    /// <param name="Enabled">False lets every other thread run while one
    /// thread steps over a breakpoint's instruction: cheaper with hundreds of
    /// threads, but a thread can then pass that breakpoint unseen.</param>
    procedure SetBreakpointThreadHold(Enabled: Boolean);
    /// <summary>Whether the hold is on.</summary>
    function BreakpointThreadHold: Boolean;
    /// <summary>Times the hold's watchdog released the other threads because
    /// no debug event came while they were held.</summary>
    /// <returns>Count since the engine was created.</returns>
    function HoldWatchdogReleases: Integer;
    /// <summary>Re-arms completed at a continue because their thread had left
    /// the instruction without the single step or the run's end being
    /// seen.</summary>
    /// <returns>Count since the engine was created.</returns>
    function StaleRearmOwnersCompleted: Integer;
    /// <summary>Times a thread that owes a re-arm was found past its
    /// instruction at a continue with no event of it read since it stood on
    /// the address: its single step was still to come, and the re-arm was
    /// kept for it.</summary>
    /// <returns>Count since the engine was created.</returns>
    function RearmStepsFoundOnTheirWay: Integer;
    /// <summary>Times a thread that owes a re-arm was found suspended by
    /// another party at a continue, and nobody was held for it.</summary>
    /// <returns>Count since the engine was created.</returns>
    function RearmOwnersFoundSuspended: Integer;
    /// <summary>Runs past a <c>rep</c> instruction that ended inside a call
    /// the debugger made (a condition, a watch).</summary>
    /// <returns>Count since the engine was created.</returns>
    function RunPastsFinishedInCalls: Integer;
  end;

  IDebugTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7311}']
    // Process state.
    function  ProcessHandle: THandle;
    function  ImageBase: UInt64;
    function  HasExited: Boolean;
    function  LastExceptionDesc: string;
    function  LastExceptionClass: string;
    function  LastExceptionMessage: string;
    // True when the last reported exception was a Delphi `raise` ($0EEDFADE),
    // False for a hardware fault (access violation, divide by zero, ...).
    // The CLASS NAME cannot answer this: the RTL names a hardware AV
    // EAccessViolation too, so only the raw exception code separates them.
    // Callers need the distinction because everything above a Delphi raise is
    // RTL plumbing BY CONSTRUCTION, while the top frame of a hardware fault is
    // the fault itself and is the answer.
    function  LastExceptionIsDelphiRaise: Boolean;
    // VA of the live Delphi exception object at the current exception stop
    // (0 when not stopped on a Delphi raise). Surfaced as the `$exception`
    // pseudo-local so the object is inspectable in the Variables panel.
    function  CurrentExceptionObject: UInt64;
    // The exception the `except` block the stopped PC is standing IN is
    // currently handling, and what kind of block that is.
    //
    // A different question from CurrentExceptionObject, which is the last raise
    // this debugger SAW. That one stays set for the rest of the session -- long
    // after the handler returned and the RTL freed the object -- so it cannot
    // answer "is there an exception in scope right now" without lying every
    // time the answer is no. This asks the RTL's own per-thread raise list
    // (System.ExceptObject), which is right by construction, nested handlers
    // included.
    //
    // Kind is ehbNone whenever the PC is not inside a handler this debugger can
    // locate. Reason names what is missing whenever the answer is False, so a
    // caller can say WHY instead of showing nothing.
    function  TryGetHandlerException(out Kind: TExcHandlerBlockKind;
                out ObjVA: UInt64; out Reason: string): Boolean;

    // The thread's last Win32 error and last NTSTATUS, read out of its TEB.
    // TID = 0 means the stopped thread.
    //
    // Two values rather than one because they answer different halves of the
    // same question: LastError is what a Win32 wrapper stored, LastStatus is
    // what the native call underneath it returned, and the second is usually
    // the one that says WHY. Reason names what is missing when the answer is
    // False -- an unknown thread, a TEB that failed its own self-check -- so a
    // caller can say so instead of showing a zero that means nothing.
    function  TryGetThreadLastError(TID: DWORD; out LastError, LastStatus: DWORD;
                out Reason: string): Boolean;

    // Memory I/O.
    function  ReadProcessMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    function  WriteMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    // Like WriteMemoryAt, but reports how many bytes actually landed instead
    // of collapsing every outcome to a Boolean. DAP `writeMemory`'s
    // `allowPartial` (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 3) needs the true
    // count when a write crosses from writable into read-only/unmapped
    // memory; MCP's all-or-nothing `write_memory` keeps using WriteMemoryAt.
    // Returns whatever WriteProcessMemory itself reports (0..Size); never
    // guesses at a partial count.
    function  WriteMemoryPartial(VA: UInt64; Buf: Pointer; Size: NativeUInt): NativeUInt;
    // True when every byte of [VA, VA + Size) lies in committed memory that is
    // neither PAGE_NOACCESS nor a guard page (VirtualQueryEx), WITHOUT reading
    // it. Lets a caller decide whether a length it found in target memory can be
    // believed before it allocates and reads that many bytes: a garbage string
    // header claiming hundreds of megabytes is answered by a few region queries.
    function  IsRangeReadable(VA, Size: UInt64): Boolean;
    // Like ReadProcessMemoryAt, but for reading CODE a caller intends to
    // disassemble or otherwise inspect as instructions rather than data.
    // Two differences (docs/DISASSEMBLY_PLAN.md, "Traps"):
    //   1. Any byte the debugger itself planted an INT3 over (a user
    //      breakpoint) is returned as the ORIGINAL opcode, not $CC -- reading
    //      raw process memory at a planted breakpoint would otherwise show
    //      `int3` where the user's code actually is.
    //   2. A request that runs past the end of the committed region TRUNCATES
    //      instead of failing outright -- a disassembly window near the end
    //      of a section is a normal case, not an error.
    // Returns the number of bytes actually placed in Buf (0..Size); 0 means
    // nothing at VA was readable at all. Never raises for a partially-mapped
    // request.
    function  ReadCodeMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): NativeUInt;
    // Greatest address strictly below VA that is a PROVEN instruction
    // boundary belonging to the same routine as VA, taken from debug info
    // (the line table, or the routine's own entry when there is no line
    // there). x86/x64 cannot be decoded backwards, so this -- plus decoding
    // FORWARD from it and checking the result lands exactly on VA -- is the
    // only exact way to find instructions preceding an address
    // (docs/DISASSEMBLY_PLAN.md, "before"). False when no debug-info provider
    // owns VA's routine at all; callers needing a boundary for a
    // symbol-less module fall back to NearestExportedEntryBefore, never to
    // a guess here.
    function  NearestInstructionBoundaryBefore(VA: UInt64;
                out BoundaryVA: UInt64): Boolean;
    // Boundary source of last resort: the nearest PE export-table entry at
    // or before VA, scoped to whichever loaded module VA falls inside. Used
    // only after NearestInstructionBoundaryBefore fails -- a module with NO
    // debug info at all (a third-party package, an OS DLL) still gives a
    // genuinely PROVEN boundary through its export directory, if it has
    // one: an export entry IS the exact address GetProcAddress would return,
    // not a guess. Read from the LIVE mapped image, not a file on disk.
    // False when VA is in no module the debugger has logged, the owning
    // module has no export directory, or every export lies at or after VA.
    function  NearestExportedEntryBefore(VA: UInt64;
                out BoundaryVA: UInt64): Boolean;
    function  RvaToVA(Rva: UInt64): UInt64;
    // The inverse, for a caller holding a live address that has to be looked up
    // in debug info keyed by RVA (a frame's entry, say). Only the debugger knows
    // where the image landed.
    function  VAToRva(VA: UInt64): UInt64;
    // Memory layout of the TARGET's address space. Callers decoding target
    // structures must take strides and header offsets from here rather than
    // from SizeOf(Pointer), which describes the debugger and not the debuggee.
    function  TargetLayout: TTargetLayout;

    // Thread enumeration. GetThreadIds lists every live thread (in
    // creation order). GetThreadName returns a human-readable label --
    // either the Win10+ SetThreadDescription string or a synthetic
    // "Thread <tid>" fallback. GetStoppedThreadId returns the tid the
    // debug loop is currently parked on (or 0 if running).
    function  GetThreadIds: TArray<DWORD>;
    function  GetThreadName(TID: DWORD): string;
    function  GetStoppedThreadId: DWORD;

    // Registers and locals target the stopped thread. Stack frames can be
    // walked for any thread (read-only) via the TID overload; the no-arg form
    // walks the stopped thread.
    function  GetRegisters: TRegisterSnapshot;
    function  GetStackFrames: TArray<TStackFrame>; overload;
    function  GetStackFrames(TID: DWORD): TArray<TStackFrame>; overload;
    // Brute-force sweep of the thread's stack for words that could be return
    // addresses, symbolicated like ordinary frames but carrying foRawProven /
    // foRawUnproven. Opt-in and deliberately separate from GetStackFrames: it
    // is for the case where the walk STOPS -- inside code with no unwind data
    // and no frame pointer -- and the question is no longer "what is the call
    // stack" but "which of MY routines is somewhere underneath this".
    //
    // Ordered by stack address, nearest the top of the stack first. FrameRBP is
    // 0 throughout: these are addresses, not frames, so no locals can be read
    // from them.
    function  GetRawStackFrames(TID: DWORD;
                MaxItems: Integer = 0): TArray<TStackFrame>;
    // Re-resolve source/function/entry for frames already found, without
    // walking or sweeping again. Exists because a caller that loads a module's
    // symbols in response to a nameless frame must not pay for a second sweep
    // of a multi-megabyte stack just to see the names.
    function  ResymbolicateFrames(
                const Frames: TArray<TStackFrame>): TArray<TStackFrame>;
    // The class whose method the SELECTED frame is executing, or '' outside a
    // method. Names the Pascal scope an unqualified identifier is resolved in,
    // which is what makes a class-nested enum's members visible: with the
    // default {$SCOPEDENUMS OFF} they live in the CLASS's scope.
    function  CurrentScopeClassName: string;
    function  GetLocalValues: TArray<TLocalValue>;
    // Select / clear the active call-stack frame (DAP frameId). When a
    // non-top frame is active, GetLocalValues and the evaluator read that
    // frame's locals. Clear (or set 0) restores the stopped top frame.
    procedure SetActiveFrame(FrameRBP, FuncEntryVA: UInt64; const FuncName: string;
                FramePC: UInt64 = 0);
    procedure ClearActiveFrame;
    // Win64 home-slot address of ABI parameter ParamIndex (0-based; for a method
    // Self is 0, the first declared param is 1) for the frame locals are
    // currently read from (the active frame if selected, else the stopped top
    // frame). Computed from the frame's RBP + prologue (sub rsp N + extra pushes):
    // the RCX home slot sits at RBP + N + extraPushBytes + 16. 0 if unavailable.
    // Used to surface parameters of a frame no local/param provider describes
    // (an anonymous-method body), placing each declared param at its ABI slot.
    function  CurrentFrameParamHomeAddr(ParamIndex: Integer): UInt64;
    /// <summary>The value of a declared parameter of the same frame, found
    /// through its home slot: for a routine whose parameters have no symbol
    /// record.</summary>
    /// <param name="ParamIndex">As for <c>CurrentFrameParamHomeAddr</c>.</param>
    /// <param name="Param">The declared parameter.</param>
    /// <param name="Value">The value, or why it is unavailable. The name is left
    /// to the caller.</param>
    /// <returns>False when the frame has no home slots to look at.</returns>
    function  ReadParamAtHomeSlot(ParamIndex: Integer; const Param: TMethodParam; out Value: TLocalValue): Boolean;
    function  EvaluateName(const Name: string; out Value: TLocalValue): Boolean;
    // Local-only / global-only variants used by ExprEval to enforce the
    // local -> Self.<name> -> global resolution priority.
    function  EvaluateLocalName(const Name: string; out Value: TLocalValue): Boolean;
    function  EvaluateGlobalName(const Name: string; out Value: TLocalValue): Boolean;
    /// <summary>The variable `UnitName.Name`.</summary>
    /// <param name="UnitName">The unit; its last components are enough when only one unit ends
    /// that way, as `Forms` for `Vcl.Forms`.</param>
    /// <param name="Name">The variable.</param>
    /// <param name="MayAbbreviate">Whether the last components are accepted at all.</param>
    /// <param name="Value">The variable's value.</param>
    /// <param name="Refusal">Why there is an answer but not one value: several variables match.</param>
    /// <returns>True when exactly one variable matches.</returns>
    function  EvaluateUnitGlobal(const UnitName, Name: string; MayAbbreviate: Boolean; out Value: TLocalValue;
                out Refusal: string): Boolean;

    // --- Hardware watchpoints (debug registers) ------------------------------
    // The raw per-thread primitive and what the event pump saw. Increment 2 of
    // docs/DATA_BREAKPOINTS_PLAN.md stops deliberately here: no slot allocator, no
    // replication onto other threads, no stop reason. What the increment buys
    // is that the stepping engine no longer mistakes a watchpoint hit for its
    // own completed step -- both arrive as the same single-step exception.
    //
    // Arming refuses rather than rounds: Slot must be 0..3, SizeBytes one of
    // 1/2/4/8 (8 only on a 64-bit target), and Address must be aligned to
    // SizeBytes -- the hardware ignores the low address bits, so a misaligned
    // request would silently watch a neighbouring cell.
    function  ArmHardwareWatchpoint(TID: DWORD; Slot: Integer; Address: UInt64;
                SizeBytes: Integer; WriteOnly: Boolean): Boolean;
    function  DisarmHardwareWatchpoint(TID: DWORD; Slot: Integer): Boolean;
    function  HardwareWatchpointHitCount: Integer;
    function  LastHardwareWatchpointHit: TWatchpointHit;

    // Process-wide allocator (increment 3 of docs/DATA_BREAKPOINTS_PLAN.md): picks a
    // free slot and arms it on EVERY thread the debugger knows about -- live now,
    // created later, or already running at attach -- and keeps it that way until
    // ClearDataWatchpoint or detach. The raw per-thread pair above only ever
    // touches one thread, which is correct for a probe or a single-thread test
    // and wrong for a real watchpoint: a slot armed on the thread that reads a
    // variable and not on the one that writes it reports success while
    // answering nothing. Exhaustion of the four hardware slots is refused
    // explicitly, naming what already holds them -- never silently drops the
    // fifth request.
    function  SetDataWatchpoint(Address: UInt64; SizeBytes: Integer; WriteOnly: Boolean;
                const OwnerDescription: string; out Slot: Integer;
                out RefusalReason: string): Boolean;
    function  ClearDataWatchpoint(Slot: Integer): Boolean;
    // Session-facing entry point (increment 4): posts Spec through the command
    // queue -- arming touches thread contexts, same reason ckSetBreakpoints
    // does -- then drains and executes it immediately, so the caller gets the
    // REAL arming outcome (slot exhaustion, misalignment) synchronously rather
    // than an optimistic prediction. Result mirrors SetDataWatchpoint /
    // ClearDataWatchpoint's own True/False.
    function  ApplyDataBreakpointCommand(const Spec: TDataBpArmSpec;
                out Slot: Integer; out RefusalReason: string): Boolean;

    // --- Instruction-granularity stepping (docs/ASSEMBLY_LEVEL_DEBUGGING.md inc 1) --
    // Steps ThreadId (0 = the currently-stopped thread) by exactly one machine
    // instruction, per TInstructionStepKind. Returns False WITHOUT resuming the
    // debuggee and fills RefusalReason when the step cannot be taken exactly:
    // no live debuggee, the debuggee is running, an unknown thread, a decoder
    // that is unavailable or cannot decode the bytes at the PC, or (iskOut) a
    // return address that cannot be proven. This project refuses rather than
    // guesses an instruction length or a plausible-looking address.
    //
    // True means the step was ACCEPTED and the debuggee resumed; the resulting
    // stop arrives on the normal OnStopped path with reason srStep, exactly like
    // the source-level steps.
    function  StepInstruction(Kind: TInstructionStepKind; ThreadId: DWORD;
                out RefusalReason: string): Boolean;

    // --- Source-level stepping at a FIRST-CHANCE EXCEPTION stop ---------------
    // True while the debuggee is stopped on an exception that has NOT been
    // delivered yet, i.e. the pending debug event still has to be released with
    // DBG_EXCEPTION_NOT_HANDLED so the program's own handler runs.
    function  StoppedOnUndeliveredException: Boolean;
    // Steps to the handler that will receive the pending exception: plants a
    // one-shot at the block of the first frame that can receive it, delivers the
    // exception, and reports the landing as srStep. All three source-level step
    // kinds route here at such a stop -- see TExceptionStepPlan.
    //
    // Returns False WITHOUT resuming the debuggee and fills RefusalReason when
    // the handler cannot be PROVEN: no decodable frame, a language handler that
    // is not Delphi's, a scope table that does not decode, or (32-bit) a
    // try/finally or bare `except`, whose block address the fs:[0] registration
    // record simply does not carry. Refusing is the shipped behaviour; this
    // project does not deliver an exception and hope.
    function  StepToExceptionHandler(ThreadId: DWORD;
                out RefusalReason: string): Boolean;
    // Why the last step abandoned itself, or '' when it completed normally.
    // Non-empty exactly when a stop was reported that the step did NOT reach.
    function  LastStepNote: string;
    // Replaces the disassembler instruction stepping decodes with. Injection
    // seam: production leaves it unset and the engine builds a Zydis-backed one
    // on first use, while a test can supply a double (notably an unavailable
    // backend, which the process-wide one-shot Zydis load latch makes impossible
    // to produce by pointing the loader at a bad path -- see docs/TRAPS.md).
    procedure SetInstructionDisassembler(const Disasm: IDisassembler);

    // Mutators (used by `setVariable` and the synthetic remote-call path).
    function  SetRegisterByName(const Name: string; Value: UInt64): Boolean;
    function  SetInstructionPointer(VA: UInt64): Boolean;
    function  AllocateRemoteString(const Text, TypeHint: string;
                out NewPtr: UInt64): Boolean;
    function  SetStringVariable(TargetAddr: UInt64;
                const Text, TypeHint: string): Boolean;

    // A managed value a synthetic call returned through its hidden result slot
    // is a reference the debuggee now owes a release for: a string with its
    // reference count raised, a newly allocated BSTR, an interface after
    // _AddRef, a Variant holding any of these. Real code drops that reference
    // when the caller's temporary goes out of scope; the debugger must do the
    // same or every evaluation leaks it into the debuggee. RetainCallResult
    // records the value now in SlotVA (read immediately: the slot is reused by
    // the next call); the engine finalizes it through the debuggee's own RTL
    // routine for that type just before the debuggee next runs -- not at once,
    // because the value is displayed and expanded until the stop ends.
    // CalleeVA picks WHICH RTL copy releases it: the one in the callee's module.
    procedure RetainCallResult(CalleeVA: UInt64; Kind: TCallResultKind; SlotVA: UInt64);

    // Synthetic remote-call infrastructure (used by ExprEval).
    function  TryResolveSymbolVA(const Name: string; out VA: UInt64): Boolean;
    // True when VA lies on a committed, executable page. Lets ExprEval refuse
    // to invoke a name that resolved to a DATA global (e.g. a unit `var`) as if
    // it were a parameterless function -- calling a data address as code runs
    // the variable's bytes as instructions and returns garbage / faults.
    function  AddressIsExecutable(VA: UInt64): Boolean;
    // True while a synthetic remote call (RunMethodCall) is pumping. Lets the
    // stdin thread decide whether an incoming control command should cancel it.
    function  RemoteCallInFlight: Boolean;
    // Requests the in-flight synthetic call (if any) to abort at the next pump
    // iteration. Thread-safe; a no-op when no call is running.
    procedure RequestAbortRemoteCall;
    // An AUTO-CALL WINDOW bounds a BURST of synthetic calls nobody asked for
    // one by one -- the getters a safelist authorises while rendering a
    // Variables request. An explicit "expand to evaluate" click can afford the
    // full per-call budget: the user asked, and is watching a progress cue. An
    // automatic call cannot, because there are as many of them as there are
    // rows, and a single getter that blocks would otherwise freeze the panel
    // for the whole watchdog timeout, once per hung row.
    //
    // So the caller opens a window around the burst, and inside it every call
    // gets the SHORTER of its own reduced budget and whatever is left of the
    // window. Nested opens keep the outer deadline: the burst is the thing
    // being bounded, not the nesting.
    //
    // Same-thread by construction (the request handler that renders the rows is
    // the thread that pumps the call), so this needs no synchronisation, unlike
    // the cross-thread RequestAbortRemoteCall above.
    procedure BeginAutoCallWindow(TotalMs: Cardinal);
    procedure EndAutoCallWindow;
    // True when a window is open and its deadline has passed. Asked BEFORE a
    // call, so a row that is already past the deadline costs nothing at all
    // rather than paying an abort to find out.
    function  AutoCallWindowExhausted: Boolean;
    // Resolves a bare class NAME to its runtime class reference (TClass = the
    // VMT address), scoped to the active frame's `uses` so a same-named class
    // in another unit is not picked. Used as the Self argument when invoking a
    // class function via `TFoo.ClassMethod`. VA=0 / False when not resolvable.
    function  TryResolveClassRef(const ClassName: string; out VA: UInt64): Boolean;
    // Resolves a named CONSTANT (e.g. an inlined `const X = 1`) to its value,
    // scoped to the active frame's `uses`. The value has no runtime storage, so
    // this reads it from debug info (RSM `$25` records). False when unknown.
    function  TryResolveConstValue(const Name: string;
                out Value: Int64; out TypeHint: string): Boolean;
    function  GetRemoteScratchSlot(MinSize: NativeUInt): UInt64;
    function  RunMethodCall(FuncVA: UInt64;
                const ArgValues: array of UInt64;
                const ArgKinds:  array of TSyntheticArgKind;
                out IntResult, FloatResultLow: UInt64): Boolean;
    // Why the last RunMethodCall failed, in the debuggee's own words -- the
    // raised exception's class and message, or the fault. '' when the last call
    // succeeded or failed before reaching the target. Only meaningful
    // immediately after a False return.
    function  LastSyntheticCallError: string;
    // Arguments are POSITIONAL, not register-named: which physical register (or
    // stack slot) each one lands in is the implementation's business, and the
    // answer differs per architecture. Delphi's 32-bit `register` convention
    // passes the first three in EAX/EDX/ECX with the rest pushed, and returns
    // floats on the x87 stack rather than in an SSE register, so a signature
    // spelled ArgRcx/RaxResult would be a lie there.
    function  RunRemoteCallEx(FuncVA: UInt64;
                Arg0, Arg1, Arg2, Arg3: UInt64;
                out IntResult, FloatResultLow: UInt64): Boolean;

    // Forwards to the target's debug-info set; here for evaluator
    // convenience so it doesn't need its own DebugInfoSet ref.
    function  LookupEnumInfo(const TypeName: string;
                out Info: TRsmEnumInfo): Boolean;

    // Exception-filter UI: which categories of debuggee exceptions surface
    // as user-visible stops. Default is DEFAULT_EXCEPTION_FILTERS.
    procedure SetExceptionFilters(Filters: TExceptionFilters);
    // Step isolation: how long a step may keep every other thread frozen while
    // the stepped thread sits in a wait with no owner the debugger can see.
    // 0 = never release; STEP_ISOLATION_NONE = never freeze at all.
    procedure SetStepIsolation(ReleaseMs: Integer);
    // Session-time switch for the deadlock detector ("Toggle Auto-Release of
    // Frozen Threads" / set_step_isolation_release). Off = strict isolation
    // for the rest of the session; on = the configured threshold, or ReleaseMs
    // when > 0. Applies to a step already in flight.
    procedure SetStepIsolationAutoRelease(Enabled: Boolean; ReleaseMs: Integer = 0);
    function  GetStepIsolationState: TStepIsolationState;
    // Per-class refinement of the `delphi` filter. When non-empty, a
    // first-chance Delphi raise only stops if the raised class name (read
    // via the standard EObject.ClassName lookup) appears in this comma-
    // separated, case-insensitive list. Empty (default) = stop on every
    // Delphi raise (legacy behaviour).
    procedure SetDelphiClassFilter(const ClassNames: string);
    // Per-exception rule table (from launch.json `exceptionRules`). Evaluated
    // before the filter decision: a matching rule's action (ignore / log /
    // logStack / break) wins; with no match the filter selection above
    // decides. Empty (default) = filters alone, legacy behaviour.
    procedure SetExceptionRules(const Rules: TArray<TExceptionRule>);

    // Lifecycle / control.
    // CommandLine: the quoted program path followed by its arguments.
    // CaptureStdio: give the process standard handles of its own -- stdin reads
    // the NUL device, stdout and stderr go into a pipe forwarded through OnOutput
    // -- instead of the ones a console child receives from this process, which
    // are the DAP / MCP protocol channel.
    procedure Launch(const CommandLine, WorkingDir: string; StopAtEntry, CaptureStdio: Boolean);
    // Attach to an already-running process. After return, debug events
    // flow as if we had launched it; the kernel injects an initial
    // breakpoint to mark "attach completed". Detach behaviour on
    // disconnect depends on `KillOnDetach` (False = leave the target
    // running by calling DebugActiveProcessStop).
    procedure Attach(ProcessId: Cardinal; KillOnDetach: Boolean);
    /// <summary>Decides what the next <c>Terminate</c> does with the process,
    /// whoever started it: True ends it, False detaches cleanly and leaves it
    /// running (kill-on-exit is turned off as well, so the process also
    /// survives a debugger that dies before the detach). Must be called on the
    /// thread that owns the debug session.</summary>
    /// <param name="Kill">True: terminate; False: detach.</param>
    procedure SetKillOnDetach(Kill: Boolean);
    /// <summary>Ends the debug session: terminates the process or detaches
    /// from it, as <c>Attach</c>'s KillOnDetach (launch: terminate) or a later
    /// <c>SetKillOnDetach</c> decided.</summary>
    procedure Terminate;
    procedure PostCommand(const Cmd: TCommand);
    procedure ProcessOneEvent;

    // Event hookup. Plain methods (not properties) on the interface so
    // every implementation has the same getter/setter pair without
    // having to declare them separately.
    function  GetOnStopped: TOnStopped;
    procedure SetOnStopped(const Value: TOnStopped);
    function  GetOnExited: TOnExited;
    procedure SetOnExited(const Value: TOnExited);
    function  GetOnOutput: TOnOutput;
    procedure SetOnOutput(const Value: TOnOutput);
    // Lines the DEBUGGER says about itself (a step's isolation released, ...),
    // as opposed to OnOutput, which carries the debuggee's output.
    function  GetOnNotice: TOnOutput;
    procedure SetOnNotice(const Value: TOnOutput);
    function  GetOnDllLoaded: TOnDllLoaded;
    procedure SetOnDllLoaded(const Value: TOnDllLoaded);
    function  GetOnDllUnloaded: TOnDllUnloaded;
    procedure SetOnDllUnloaded(const Value: TOnDllUnloaded);
    function  GetOnBpHit: TOnBpHit;
    procedure SetOnBpHit(const Value: TOnBpHit);
    // A `log` / `logStack` exception rule matched. Unassigned, the engine writes
    // the same report as text through OnOutput instead.
    function  GetOnExceptionLogged: TOnExceptionLogged;
    procedure SetOnExceptionLogged(const Value: TOnExceptionLogged);

    property OnStopped:    TOnStopped     read GetOnStopped     write SetOnStopped;
    property OnExited:      TOnExited      read GetOnExited      write SetOnExited;
    property OnOutput:      TOnOutput      read GetOnOutput      write SetOnOutput;
    property OnNotice:      TOnOutput      read GetOnNotice      write SetOnNotice;
    property OnDllLoaded:   TOnDllLoaded   read GetOnDllLoaded   write SetOnDllLoaded;
    property OnDllUnloaded: TOnDllUnloaded read GetOnDllUnloaded write SetOnDllUnloaded;
    property OnBpHit:       TOnBpHit       read GetOnBpHit       write SetOnBpHit;
    property OnExceptionLogged: TOnExceptionLogged read GetOnExceptionLogged write SetOnExceptionLogged;
  end;

function FrameOriginName(Origin: TFrameOrigin): string;

// True when two register names denote the same physical register regardless of
// the width prefix -- "EAX" and "RAX", "EIP" and "RIP". Register rows are named
// for the target's bitness, so a caller that learnt one spelling keeps working
// against a target of the other width. R8..R15 have no 32-bit spelling and
// match only themselves, which is what keeps a write to "R8" on a 32-bit target
// a refusal rather than an accidental alias of some other register.
function SameRegisterName(const A, B: string): Boolean;

const
  // Granularity of every chunked read of target memory. Windows commits and
  // protects memory per page, and the page is 4 KB on both x86 and x64.
  TARGET_PAGE_SIZE = 4096;

// Reads up to Count bytes at VA into Buf (resized to Count by the caller or not:
// it is resized here) and returns how many leading bytes were actually read.
// Reads in 64 KB chunks; a chunk that fails is retried page by page, so a block
// that runs into unreadable memory yields everything readable before it instead
// of nothing. FailedAt is the first address that could not be read, or 0 when the
// whole block was read.
function ReadMemoryPrefix(const Target: IDebugTarget; VA: UInt64; Count: Integer;
  var Buf: TBytes; out FailedAt: UInt64): Integer;

implementation

uses
  System.Math;

function SameRegisterName(const A, B: string): Boolean;

  // "rax" -> "ax", "eip" -> "ip". Anything else is returned lowercased but
  // otherwise untouched, so "r8" and "eflags" compare literally.
  function WithoutWidthPrefix(const Name: string): string;
  begin
    Result := LowerCase(Name);
    if (Length(Result) <> 3) or not CharInSet(Result[1], ['r', 'e']) then
      Exit;
    for var Core in ['ax', 'bx', 'cx', 'dx', 'si', 'di', 'sp', 'bp', 'ip'] do
      if Copy(Result, 2, 2) = Core then
        Exit(Core);
  end;

begin
  Result := WithoutWidthPrefix(A) = WithoutWidthPrefix(B);
end;

function FrameOriginName(Origin: TFrameOrigin): string;
const
  Names: array[TFrameOrigin] of string = (
    'unknown', 'seed', 'ebp-chain', 'prologue-probe', 'frameless-recover',
    'dbghelp-tail', 'dbghelp-whole', 'synth-seed', 'raw-proven', 'raw-unproven',
    'code-path');
begin
  Result := Names[Origin];
end;

function TRegisterSnapshot.Pc: UInt64;
begin
  Result := Rip;
end;

function TRegisterSnapshot.StackPtr: UInt64;
begin
  Result := Rsp;
end;

function TRegisterSnapshot.FramePtr: UInt64;
begin
  Result := Rbp;
end;

function ReadMemoryPrefix(const Target: IDebugTarget; VA: UInt64; Count: Integer;
  var Buf: TBytes; out FailedAt: UInt64): Integer;
const
  CHUNK_SIZE = 64 * 1024;

  // Reads Size bytes at At into Buf[Offset..] one page at a time and returns how
  // many leading bytes made it.
  function ReadPageByPage(At: UInt64; Offset, Size: Integer): Integer;
  begin
    Result := 0;
    while Result < Size do begin
      var Cursor := At + UInt64(Result);
      var BytesToPageEnd := TARGET_PAGE_SIZE - Integer(Cursor mod TARGET_PAGE_SIZE);
      var Piece := Min(Size - Result, BytesToPageEnd);
      if not Target.ReadProcessMemoryAt(Cursor, @Buf[Offset + Result], Piece) then
        Exit;
      Inc(Result, Piece);
    end;
  end;

begin
  FailedAt := 0;
  Result := 0;
  SetLength(Buf, Max(Count, 0));
  while Result < Count do begin
    var Piece := Min(CHUNK_SIZE, Count - Result);
    var At := VA + UInt64(Result);
    if Target.ReadProcessMemoryAt(At, @Buf[Result], Piece) then begin
      Inc(Result, Piece);
      Continue;
    end;
    var Salvaged := ReadPageByPage(At, Result, Piece);
    Inc(Result, Salvaged);
    if Salvaged < Piece then begin
      FailedAt := VA + UInt64(Result);
      Break;
    end;
  end;
  SetLength(Buf, Result);
end;

end.
