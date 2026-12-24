unit WinDebuggerBase;

// TWinDebugger: the architecture-neutral half of the engine -- the debug event
// loop, breakpoints, stepping, module handling and the synthetic-call pump --
// plus the x64 implementation of the architecture seam as its default.
// TWin32Debugger (WinDebuggerX86.pas) overrides that seam and inherits
// everything else unchanged.
//
// The unit was called Win64Debugger until 32-bit targets landed, at which point
// the name described neither the class nor what it debugs.

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections,
  Winapi.Windows,
  DapProtocol, DebugInfoTypes, DebugInfoSet, DebugTarget, ExceptionRules,
  TargetLayout, DelphiValueReaders,
  Disassembler,        // IDisassembler: exact instruction lengths for stepping
  InterfaceStubs,      // DecodeInterfaceStub, for a step into through an interface
  ZydisDisassembler,   // the only backend today; reached ONLY through the seam
  X86Decode,   // TCallSiteAnswer: the call-site verdict seam (x86 supplies it)
  CodePatchMap,        // TCodePatchMap, ICodePatchTarget: what is written into code besides breakpoints
  CountingProbeForms,  // ICountingPatchTarget: the counting forms of a line probe
  CountingPatches,     // TCountingPatchTable: their sites and trampolines
  TimingProbeForms,    // ITimingPatchTarget: the entry and exit sites of timed routines
  TimingArena,         // the arena the timing runtime and the engine share
  TimingShadow,        // x86: the program's return address of a frame the runtime's thunk replaced
  SampleWalk,          // IStackSampleTarget: what a stack sampler needs from the engine
  ParameterPassing,    // SlotContentX64, SlotContentX86
  SamplingSupport;     // ISamplingSupport: what a sampler on a thread of its own needs besides

type
  // One unwound frame before symbolication: where the code is and where its
  // frame pointer is. Separating the WALK from the naming is what lets a target
  // architecture replace the unwind strategy without touching the (identical)
  // source/function/line resolution that follows it.
  TRawStackFrame = record
    PC:       UInt64;
    FramePtr: UInt64;
    Origin:   TFrameOrigin;   // which mechanism produced it (diagnostic)
    // The frame's stack pointer: for a caller, what it is once its callee has
    // returned. 0 when the walk does not know it (an x86 frame taken from
    // dbghelp). On x64 it is also what a frame WITHOUT an rbp of its own is
    // addressed through (TWinDebugger.AdjustFrameBasesForLocals).
    StackPtr: UInt64;
    // x64 only, for the same adjustment: rdx as the thread has it (meaningful
    // in frame 0 only), and the non-volatile registers as unwound for the
    // frame -- the ones a funclet keeps its routine's frame in. Zero on x86.
    Rdx:      UInt64;
    NonVolatile: array[0..6] of UInt64;   // rbx, rsi, rdi, r12, r13, r14, r15
  end;

  // One entry of a module's export directory, kept sorted by RVA so an address
  // can be attributed to the exported routine that starts at or before it.
  // This is the LAST resort of symbolication: it names code in modules that
  // carry no debug info of any kind (ntdll, kernel32, a third-party DLL), which
  // is why the top of every thread's stack used to read as an anonymous address.
  TExportedSymbol = record
    Rva:  Cardinal;
    Name: string;
  end;
  TExportSymbolIndex = TArray<TExportedSymbol>;

  // Why a single-step exception ($80000004, or $4000001E under WOW64) arrived.
  // The exception code is the same for a completed single step and a hardware
  // watchpoint hit, so only DR6 can separate them:
  //
  //   B0..B3 (bits 0..3) name the slot(s) that fired;
  //   BS     (bit 14)    says the trap flag caused this trap.
  //
  // Both can be set at once -- one instruction can complete our step AND write
  // a watched cell. Measured identical on native x64 and on WOW64
  // (DevTools\DataBpProbe, `-tfstep`), which is why the pump needs no state of
  // its own to tell the two apart.
  TDebugTrapCause = record
    FiredSlots:   Byte;     // bitmask of B0..B3
    TrapFlagStep: Boolean;  // BS
  end;

  // Allocator state for ONE hardware slot, thread-independent by design: DR0..DR3
  // are per-thread registers, but "which slot holds which address, for whom" is a
  // single process-wide fact. Replication onto the actual threads is a SEPARATE
  // step (arm-on-every-live-thread, arm-on-create, arm-on-attach, clear-on-detach)
  // driven off this record, never inferred from it.
  TWatchSlotState = record
    InUse:       Boolean;
    Address:     UInt64;
    SizeBytes:   Integer;
    WriteOnly:   Boolean;
    Description: string;   // who asked for it, e.g. an expression or "GCounter";
                           // '' when armed through the raw per-thread primitive
                           // directly (tests, probes) rather than the allocator.
    // "old -> new" is the whole point of a data breakpoint (docs/DATA_BREAKPOINTS_PLAN.md
    // "Reporting a hit"). A write watchpoint traps AFTER the store completes, so
    // NewValue is readable at the stop; OldValue only exists because it was
    // captured HERE at arm time and refreshed at every hit -- read at Address
    // the moment the slot is claimed, zero-extended into the low SizeBytes.
    OldValue:    UInt64;
  end;

  // One managed value a synthetic call returned, awaiting its release (see
  // IDebugTarget.RetainCallResult). Bytes is the slot's content at the time of
  // the call: a pointer, or a whole TVarData.
  TRetainedCallResult = record
    Kind:     TCallResultKind;
    CalleeVA: UInt64;
    Bytes:    TBytes;
  end;

  // A breakpoint address whose $CC was taken away so that ONE thread can run
  // the instruction there, and which goes back when that thread's single step
  // arrives. One per thread: two threads at two breakpoints are two pending
  // re-arms, and one slot for the process let the second overwrite the first,
  // whose address then stayed unplanted until the next repost.
  TPendingRearm = record
    VA: UInt64;
    // The step exists ONLY to move the thread off a transient step breakpoint
    // that fired for someone else (see RearmStepBpAfterForeignHit). That trap
    // advances one instruction but decides nothing: whichever step is in
    // flight must resume exactly as it was, or the trap it did not ask for is
    // mistaken for progress.
    StepOffOnly: Boolean;
    // The instruction at VA is a system call (syscall, sysenter, int n): it
    // may wait in the kernel for another thread, so no thread is held for it
    // (TWinDebugger.ApplyRearmHold).
    AtSystemCall: Boolean;
    // A $CC-entered counting site at VA counted this pass already: the
    // thread runs the instruction in place, and a trap on VA before its
    // single step (the byte planted again under it) is not a second pass.
    EnteredCounted: Boolean;
    // An event of the thread was read after the engine last had it standing
    // on VA with its trap flag set (the arm, a continue that found it there,
    // a trap on VA put back onto it). Until then a thread found past VA has
    // executed the instruction and its single step is on its way -- queued,
    // or still being raised inside the kernel -- and the re-arm is not
    // complete: completed early, the thread owed an event no table knew of,
    // and a detach left it to reach the program (TWinDebugger.
    // RearmOwnerHasLeft).
    EventSinceOnVA: Boolean;
  end;

  // A thread running past a `rep` string instruction (TWinDebugger.
  // StartRunPast). A single step retires one iteration of such an instruction
  // and leaves the thread on it, so the engine plants a one-shot at the
  // instruction after it and lets the thread run there.
  TRunPast = record
    // The `rep` instruction, and the instruction after it.
    FromVA: UInt64;
    ToVA:   UInt64;
    // The run is the rest of a breakpoint's re-arm: the byte at FromVA is away
    // until the thread reaches ToVA (its pending re-arm stays recorded).
    OwesRearm: Boolean;
    // A one-shot of the run's own was planted at ToVA; False when a record
    // already sat there and its hit ends the run instead.
    OwnOneShot: Boolean;
  end;

  // A thread the hold suspended, and the handle it was suspended through (an
  // exiting thread leaves the hold before its handle is closed).
  TRearmHeldThread = record
    Tid:    DWORD;
    Handle: THandle;
  end;

  // What is taken up again when the symbols a step waits for have arrived, or
  // are known not to come.
  TSymbolWaitKind = (
    swkLanding,      // the judgement of a single step of a step into
    swkStepTarget,   // the report at a step's own target (a return address)
    swkCommand);     // a step into or over asked for at a stop in such a module

  // A step that waits for the line information of the module it stands in. Its
  // debug event is kept, exactly as at a reported stop.
  TSymbolWait = record
    Active:     Boolean;
    Kind:       TSymbolWaitKind;
    Event:      TDebugEvent;   // swkLanding
    Command:    TCommand;      // swkCommand
    VA:         UInt64;
    Tid:        DWORD;
    ModuleName: string;
    SinceTick:  UInt64;
  end;

  /// <summary>Test seams of the hold (TWinDebugger.RearmHoldSeamsForTests).</summary>
  TRearmHoldSeams = record
    /// <summary>The hold does not see that another party keeps an owner
    /// suspended.</summary>
    IgnoreSuspendCount:  Boolean;
    /// <summary>The pump of a call skips the end of a run past a <c>rep</c> as
    /// any planted breakpoint.</summary>
    LeaveRunEndsInCalls: Boolean;
  end;

  /// <summary>What the line record at a routine's entry is
  /// (TWinDebugger.EntryRecordKind).</summary>
  TEntryRecordKind = (
    /// <summary>The routine's <c>begin</c>: a preamble follows, and the body
    /// starts at the next line record.</summary>
    erkPreamble,
    /// <summary>The routine's first statement: no preamble was compiled.</summary>
    erkStatement,
    /// <summary>The entry's code could not be read.</summary>
    erkUnknown
  );

  // A module event the pump of a synthetic call saw (an evaluation that loads
  // or frees a library). The main loop is not running then; it does what such
  // an event means at its next turn, in the order the events came.
  TModuleEventSeenInCall = record
    IsLoad: Boolean;
    Base:   UInt64;
    // Of a load: taken from the event's file handle while it was valid.
    Name:   string;
    Path:   string;
    // Of a load: the call that made it returned normally, so the module's
    // entry point has run and its image is relocated.
    CallReturned: Boolean;
    // Which synthetic call saw it (TWinDebugger.FSyntheticCallSeq).
    CallSeq: Cardinal;
  end;

  /// <summary>One page of the target, read once for the duration of a stack
  /// walk (TWinDebugger.StackWalkRead), with the program's bytes where a
  /// breakpoint is planted or a probe is armed.</summary>
  TStackWalkPage = record
    /// <summary>Address of the page.</summary>
    Tag:    UInt64;
    /// <summary>Tag is meaningful.</summary>
    Loaded: Boolean;
    /// <summary>The page could be read.</summary>
    Valid:  Boolean;
    /// <summary>Its bytes.</summary>
    Data:   array[0..$FFF] of Byte;
  end;

  /// <summary>The debug event the engine has read and not continued yet: what
  /// lets the event loop continue it when its handler raises before doing so
  /// (TWinDebugger.ContinueEventAfterAFailedHandler).</summary>
  TEventInHand = record
    /// <summary>An event was read and has not been continued.</summary>
    Pending:   Boolean;
    /// <summary>Process and thread the event is continued under.</summary>
    ProcessId: DWORD;
    ThreadId:  DWORD;
    /// <summary>Its debug event code (EXCEPTION_DEBUG_EVENT, ...).</summary>
    EventCode: DWORD;
    /// <summary>Of an exception event: the exception code and address.</summary>
    ExceptionCode:    DWORD;
    ExceptionAddress: UInt64;
    /// <summary>Of an exit-process event: the exit code.</summary>
    ExitCode: DWORD;
    /// <summary>Of a create-thread event: the new thread's handle.</summary>
    NewThreadHandle: THandle;
    /// <summary>The event's thread was put back where the engine had it
    /// before a synthetic call (the call returned, faulted or was cut
    /// short): it is continued as it stands, with DBG_CONTINUE, whatever the
    /// event was.</summary>
    ContinueAsIs: Boolean;
  end;

  /// <summary>Test seam of the event loops: called with every debug event the
  /// main loop (<c>InSyntheticCall</c> False) or the pump of a synthetic call
  /// (True) reads, before the event's own handling. A test makes it raise to
  /// stand for a handler that fails before it continues its event.</summary>
  TDebugEventHookForTests = reference to procedure(const Ev: TDebugEvent; InSyntheticCall: Boolean);

  /// <summary>What is known of an address named after the nearest export
  /// before it: inside that routine, in another routine (not exported), or
  /// nobody can say.</summary>
  TExportExtent = (eeInside, eeOutside, eeUnknown);

  TWinDebugger = class(TInterfacedObject, IDebugTarget, IBreakpointPlacement, ICodePatchTarget,
    ICountingPatchTarget, IStackSampleTarget, IAttachStopTarget, IEventLoopStats, IBreakpointHoldTarget,
    ISamplingSupport, ITimingPatchTarget, ISymbolWaitTarget)
  private
    FProcess:      THandle;
    FProcessId:    DWORD;
    FThreads:      TDictionary<DWORD, THandle>; // id -> handle
    // Names threads announced about THEMSELVES via the MS_VC_EXCEPTION
    // ($406D1388) debugger protocol -- what TThread.NameThreadForDebugging
    // raises. Filled when the announcement arrives, which is usually long after
    // the thread was created, so GetThreadName must consult it per request and
    // never cache a name at CREATE_THREAD time.
    FThreadNames:  TDictionary<DWORD, string>;  // id -> announced name
    FStoppedTid:   DWORD;
    // Why the last synthetic call failed, in the debuggee's own words: the
    // exception class and message when it raised, or the fault. Set at the
    // abort site, where the exception record is in hand; read by the evaluator
    // so a failed watch says what went wrong instead of only that it did.
    FLastSyntheticCallError: string;
    FImageBase:    UInt64;
    FImageSize:    UInt64;   // SizeOfImage of the main image, read at CreateProcess
    FPreferredBase: UInt64;
    FDebugInfo:    TDebugInfoSet;
    FBreakpoints:  TList<TBreakpointRec>;
    // Addresses PlantInt3 refused because they are not the start of an
    // instruction. Kept only so the refusal is announced once per address and
    // per load of its module: a breakpoint record is planted again at every
    // repost and every ApplyAllBreakpoints.
    FRefusedPlantVAs: TList<UInt64>;
    // The two questions asked about a user's source breakpoint (see
    // IBreakpointPlacement). Nil until the session installs them.
    FOnJudgePlant:  TOnJudgePlant;
    FOnPlantCopies: TOnPlantCopies;
    FOnModuleRelocated: TOnModuleRelocated;
    // Entry points of modules that were NOT yet relocated at their load event
    // (a fixed-base image that had to move), each carrying a one-shot: entry
    // VA -> module base. The hit is the first moment the image can be analysed.
    FRelocationWatch: TDictionary<UInt64, UInt64>;
    // The session attached to a process that was already running: the modules
    // reported before its first breakpoint event were loaded long ago.
    FAttached: Boolean;
    // smInstr is instruction granularity (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment
    // 1) and is deliberately a MODE of its own rather than a flag on smInto /
    // smOver: those two terminate on a new SOURCE LINE, which is not a condition
    // that exists in the code instruction stepping is for.
    // smToHandler is the step taken at a FIRST-CHANCE EXCEPTION stop: no source
    // line is going to follow the faulting instruction, so the only meaningful
    // destination is the `except` / `finally` block that receives the exception.
    // It terminates on a one-shot breakpoint at a PROVEN handler block, never on
    // a line change and never on the trap flag (which does not survive exception
    // dispatch -- docs/EH_FORMAT_NOTES.md).
    FStepMode:     (smNone, smInto, smOver, smOut, smInstr, smToHandler);
    FStepOverVA:   UInt64;  // temp one-shot BP address for step-over/out
    // A step into that met sourceless code runs to the return address into its
    // caller (FStepOverVA): this is that address while it does, so that the
    // landing there is judged like a single step of the step into
    // (StepIntoReturnLanding). 0 otherwise.
    FStepIntoReturnVA: UInt64;
    // The adjustor stub of an interface method a step into is going through
    // (GoesThroughInterfaceStub): its first byte and the one behind its last.
    // 0 when it is not in one.
    FStepStubStartVA: UInt64;
    FStepStubEndVA:   UInt64;
    // Range-based step-over: single-step inside the current function's RVA
    // range; when a CALL leaves the function (or recurses into it) run
    // full-speed to the return address, then resume single-stepping. Membership
    // is decided by RvaToFunctionStart (stable across the prologue), and a CALL
    // vs a RET is told apart by the RSP delta across the single instruction that
    // crossed the function boundary -- never by absolute RSP magnitude, so
    // stepping from a function's `begin` (entry RSP, pre-prologue) works.
    FStepBpVAs:    TArray<UInt64>;  // transient one-shot step BPs (resume + raise-catch)
    FStepFuncStart: UInt64;         // RVA of the function being stepped over
    FStepResumeVA:  UInt64;         // VA of the pending run-to-return resume BP
    // RSP the stepped frame will have when the resume BP legitimately fires (the
    // post-CALL RSP plus the 8 bytes the matching RET pops). A RECURSIVE callee
    // returns to the SAME address, so without this the one-shot BP fired for a
    // DEEPER incarnation and the step "landed" on the right line but in the wrong
    // frame -- every local belonging to another recursion level. A hit at a
    // smaller RSP is deeper: re-arm and keep running.
    FStepResumeSP:  UInt64;
    FStepPrevSP:    UInt64;         // RSP at the previous single-step (for call/ret delta)
    FStepRaiseArmed: Boolean;       // in-function line BPs planted to catch an unwinding raise
    // Instruction-granularity stepping (smInstr). The resume address lives in
    // FStepOverVA and the recursion guard in FStepResumeSP, reusing the
    // step-over machinery rather than duplicating it; only what is genuinely
    // new is kept here.
    FInstrStepKind:     TInstructionStepKind;
    FInstrStepTid:      DWORD;      // the thread this instruction step belongs to
    FInstrStepTrapFlag: Boolean;    // True = one trap-flag step, False = run to FStepOverVA
    // Step-to-handler state (smToHandler). The planted one-shots live in
    // FStepBpVAs like every other transient step breakpoint, but the LANDING is
    // decided against this list instead: PlantStepBp leaves an address that
    // already carries a user breakpoint alone, and such an address would then
    // never appear in FStepBpVAs even though it is exactly where the step ends.
    FExcStepVAs:      TArray<UInt64>;
    FExcStepTid:      DWORD;   // thread whose exception this step is following
    FExcStepFromVA:   UInt64;  // ExceptionAddress of the stop the step started at
    FExcStepFromCode: DWORD;   // its exception code
    FExcStepDesc:     string;  // "finally in Level2Finally (Unit.pas:58)"
    // Set when a step abandoned itself rather than completing -- today only by
    // the re-fire guard. Surfaced with the stop so the same exception arriving
    // again reads as "the step made no progress" instead of as a fresh event,
    // which is what the field failure looked like: the same exception logged
    // forever with nothing saying the step was the cause.
    FLastStepNote:    string;
    // The decoder instruction stepping uses. Built lazily on first use (needs
    // the target's pointer width, which is only known once the process exists);
    // replaced wholesale by SetInstructionDisassembler. Symbolication is
    // deliberately NOT wired in -- stepping needs lengths and mnemonics, and a
    // symbol lookup per step would be paid for nothing.
    FInstrDisasm:       IDisassembler;
    // Per-thread stepping. While a step is in flight, every thread EXCEPT the
    // stepped one is explicitly SuspendThread'd so only it runs -- the Win32
    // debug API resumes ALL threads on ContinueDebugEvent, but an explicit
    // suspend survives the continue, so the others stay frozen until the next
    // reported stop thaws them. This is what makes stepping truly per-thread:
    // only the stepped thread's single-step / one-shot INT3 can fire (also makes
    // step-over/step-out more robust, since no other thread can race a step BP).
    //
    // The freeze holds for the WHOLE step, stepped-over calls included -- that
    // is what "one thread at a time" means -- and is given up only when the
    // stepped thread is found to be waiting for something a frozen thread has
    // to do (an Application.Initialize handing work to a worker, a critical
    // section another thread holds): first precisely, by Wait Chain Traversal
    // on the stepping thread (CheckStepIsolation); then, for waits with no
    // owner the OS can name (events, semaphores, I/O), by a timer that fires
    // once the thread has consumed no CPU for FStepIsolationReleaseMs. A
    // CPU-bound callee never releases. Thread scoping of the LANDING never
    // depended on the freeze: a step breakpoint hit by another thread is
    // stepped off and re-armed (StepTargetHitByOtherThread /
    // RearmStepBpAfterForeignHit), so a released step still lands on its
    // own thread.
    FStepTid:          DWORD;        // thread targeted by the in-flight step (0 = none)
    FStepFreezeActive: Boolean;      // True while other threads are frozen for a step
    FStepFrozenTids:   TList<DWORD>; // threads we explicitly suspended for the current step
    FStepIsolationReleaseMs: Integer; // SetStepIsolation; < 0 = never freeze
    FStepIsolationAutoRelease: Boolean; // the session-time switch (SetStepIsolationAutoRelease)
    FStepIsolationOverrideMs:  Integer; // a threshold the switch set; 0 = the configured one
    FStepIsoQuietSince: UInt64;      // when the stepping thread last consumed CPU
    FStepIsoCpuAtQuiet: UInt64;      // its CPU time at that moment (100 ns units)
    FStepIsoLastProbe:  UInt64;      // last CheckStepIsolation, to pace the probes
    // The Wait Chain Traversal probe runs on its own thread (TWctProbe): a
    // GetThreadWaitChain on a thread that is just waking from its wait was
    // measured to block for a minute, and the event pump cannot afford that.
    FWctProbe:          TObject;     // a TWctProbe (declared in the implementation)
    FWctProbeRef:       IInterface;  // keeps FWctProbe alive for as long as we use it
    FCachedFrames:    TArray<TStackFrame>; // this stop's call stack (ReportStopped clears it; keyed by TID+RIP+RSP)
    FCachedFramesTID: DWORD;               // thread the cached frames belong to (0 = none)
    FCachedFramesRIP: UInt64;              // RIP the cached frames belong to (0 = none)
    FCachedFramesRSP: UInt64;              // RSP too: same RIP at a different recursion depth
    FCachedFramesRev: UInt64;              // DebugInfoSet revision for the cached frames
    // After an INT3 hit, or a resume from an address that carries a planted
    // breakpoint: the address whose byte was put back for ONE thread, keyed by
    // that thread. Its single step re-arms the address; another thread's step
    // or hit never consumes it. See TPendingRearm, and the three ways an entry
    // ends: the thread's single step, an exception raised by the instruction
    // itself (CompletePendingRearm), the thread's exit.
    FPendingRearms: TDictionary<DWORD, TPendingRearm>;
    // Threads suspended while a thread that owes a re-arm runs the instruction
    // under a breakpoint whose byte is away: without the hold, any other thread
    // passed the breakpoint in that window (ApplyRearmHold), with the handle
    // each was suspended through. A list, not a dictionary: a pass of a
    // breakpoint that does not stop fills it from empty and empties it, which a
    // list does without a lookup (the old one searched itself once per thread,
    // quadratic), and a re-apply over held threads indexes it once.
    FRearmHeld: TList<TRearmHeldThread>;
    // Owners another party keeps suspended (the program's own SuspendThread, a
    // crash reporter's thread snapshot): they cannot run their instruction, so
    // nobody is held for them and their byte goes back meanwhile. Decided again
    // at every continue (SettleRearmOwners).
    FRearmSuspendedOwners: TDictionary<DWORD, Boolean>;
    // Owners the hold's watchdog gave up on (no debug event for
    // REARM_HOLD_WATCHDOG_MS while the others were held): nobody is held for
    // them until their next debug event.
    FRearmExemptOwners: TDictionary<DWORD, Boolean>;
    // The last continue: the hold's watchdog measures the silence from here.
    FLastContinueTick: UInt64;
    // The thread whose re-arm was armed while handling the event in hand: every
    // arm puts the thread on the address it owes first, so the continue need
    // not read where it stands (SettleRearmOwners). 0 = none.
    FRearmArmedInEventTid: DWORD;
    // The hold is on unless a launch or attach turned it off
    // (holdThreadsAtBreakpoints false).
    FRearmHoldEnabled: Boolean;
    // IBreakpointHoldStats.
    FRearmHoldWatchdogReleases: Integer;
    FStaleRearmOwnersCompleted: Integer;
    FRearmStepsFoundOnTheirWay: Integer;
    FRearmOwnersFoundSuspended: Integer;
    FRunPastsFinishedInCalls:   Integer;
    // Threads running past a `rep` string instruction to the instruction after
    // it: the rest of a breakpoint's re-arm, or a step that met one
    // (StartRunPast). Keyed by thread.
    FRunPasts: TDictionary<DWORD, TRunPast>;
    FPendingContinueStatus: DWORD; // DBG_CONTINUE or DBG_EXCEPTION_NOT_HANDLED for next resume
    FIsStopped:            Boolean; // True between ReportStopped and resume command
    FPauseRequested:       Boolean; // True after ckPause, until injected BP fires
    // The step that waits for symbols (BeginSymbolWait). While it is active
    // FIsStopped is True: the event is held, nothing runs, and everything that
    // has to let go of a held event (detach, terminate, a handler that fails)
    // does what it does at a stop. The session still says running: no stop has
    // been reported.
    FSymbolWait:           TSymbolWait;
    FOnLineSymbolsPending: TOnLineSymbolsPending;
    FOnSymbolWaitChanged:  TOnSymbolWaitChanged;
    // The module that kept PlanExceptionStep from judging a frame because its
    // symbols are still on their way; '' when there was none.
    FPlanMetPendingModule: string;
    FMainTid:              DWORD;   // the target's primary thread (from CREATE_PROCESS)
    // Thread whose pending debug event must be released to resume. Equals
    // FStoppedTid for a normal stop, but for a pause it is the transient thread
    // DebugBreakProcess injected -- distinct from FStoppedTid, which we retarget to
    // a real user thread so the pause reports a usable stack instead of the empty
    // injected-thread frame. 0 = use FStoppedTid.
    FStopEventTid:         DWORD;
    FFirstBreak:      Boolean; // OS startup breakpoint not yet seen
    FStopAtEntry:     Boolean;
    FKillOnDetach:    Boolean; // attach mode: true -> TerminateProcess on disconnect; false -> DebugActiveProcessStop (leave running)
    // Attach mode: the break that ends the attach is reported as a stop
    // (srAttach) instead of being consumed. Set before Attach (IAttachStopTarget).
    FStopAfterAttach: Boolean;
    FExceptionFilters: TExceptionFilters;
    FDelphiClassFilter: string;  // comma-separated class names; empty = match all Delphi raises
    FExceptionRules: TArray<TExceptionRule>; // per-exception rule table; empty = filters alone
    FRunning:         Boolean;
    FHasExited:       Boolean;
    FSymInitialized:  Boolean;
    // Step-into state: walk instructions until a new source line is reached
    FStepFromLoc:     TSourceLocation;
    FStepHasFromLoc:  Boolean;
    FStepSafetyCount: Integer;
    // Minimum RSP a single-step (smInto) stop must reach before it counts as a
    // stop. 0 = no constraint. Set only by the step-OUT fallback, which cannot
    // find its caller and single-steps instead: a step-out that has not yet left
    // the frame must not report success just because the instruction pointer
    // moved onto another source line a few bytes further into the SAME function.
    FStepMinSP:       UInt64;
    // VA of a single 0xCC byte used as the return trap when we synthesise
    // remote calls into the debuggee (e.g. to invoke @UStrAsg). Allocated
    // lazily and reused across calls.
    FRemoteCallTrap:  UInt64;
    // Synthetic-call cancellation (atomics, set/read across threads):
    //   FInRemoteCall   = 1 while a RunMethodCall pump is in flight.
    //   FAbortRemoteCall = 1 requests the in-flight call to abort. Set by the
    // stdin thread when a control command (step/continue/pause/disconnect)
    // arrives while a call runs, and by the pump's own watchdog timeout. The
    // pump forces the call thread to our INT3 trap so the call completes (as a
    // failure) instead of hanging the whole adapter on WaitForDebugEvent.
    FInRemoteCall:    Integer;
    FAbortRemoteCall: Integer;
    // Auto-call window (see IDebugTarget.BeginAutoCallWindow). Depth counts
    // nested opens so the OUTERMOST deadline survives; plain fields, not
    // atomics, because only the thread that pumps the calls ever touches them.
    FAutoCallDepth:    Integer;
    FAutoCallDeadline: UInt64;
    // VA of a reusable scratch page in the debuggee used to hold the
    // hidden var-out result slot for managed / Variant / record getters.
    // Allocated lazily; zeroed on each use. One page (4 KB) is enough for
    // every supported return type.
    FRemoteScratch:   UInt64;
    // Managed values synthetic calls returned, released just before the
    // debuggee next runs (ReleaseSyntheticCallLeftovers).
    FCallResults:     TList<TRetainedCallResult>;
    // The strings the debugger itself builds in the debuggee
    // (AllocateRemoteString: literal arguments, concatenations) are carved out
    // of these regions and freed at the same moment. One VirtualAllocEx per
    // string used to cost 64 KB of address space each, for the life of the
    // process.
    FStringArenas:    TList<UInt64>;
    FArenaCursor:     UInt64;
    FArenaEnd:        UInt64;
    // Finalizer VA per module base + routine, so a burst of releases resolves
    // each routine once.
    FFinalizerCache:  TDictionary<string, UInt64>;
    // Hardware watchpoints. FWatchSlots is the allocator's own state: which
    // slot holds which address, for whom -- thread-independent, because DR0..
    // DR3 must be replicated onto every thread to mean anything (see
    // SetDataWatchpoint / HandleCreateThread / Terminate).
    // FWatchArmedSlots is the cached bitmask (InUse per slot) so the hot path in
    // TakeDebugTrapCause stays a single comparison: while it is zero the event
    // pump never opens a debug-register context at all, so ordinary stepping
    // costs exactly what it did before this feature existed, and a slot never
    // armed cannot have set the B bit that names it.
    FWatchArmedSlots: Byte;
    FWatchSlots:      array[0..3] of TWatchSlotState;
    FWatchHitCount:   Integer;
    FLastWatchHit:    TWatchpointHit;
    FCommandQueue: TQueue<TCommand>;
    // Cheap synchronous request/reply for ckSetDataBreakpoints: the caller posts
    // one command and drains it right back (DrainDataBreakpointCommand), so
    // there is never more than one outcome to hold at a time.
    FLastDataBpSlot:   Integer;
    FLastDataBpOk:     Boolean;
    FLastDataBpReason: string;
    FQueueLock:    TRTLCriticalSection;
    FOnStopped:          TOnStopped;
    FOnExited:           TOnExited;
    FOnOutput:           TOnOutput;
    FOnNotice:           TOnOutput;
    FOnDllLoaded:        TOnDllLoaded;
    FOnDllUnloaded:      TOnDllUnloaded;
    // Read end of the pipe a launched console debuggee writes its stdout and
    // stderr into; 0 when the debuggee was attached to or is not a console
    // program. See LaunchWithCapturedStdio.
    FStdioRead:    THandle;
    // The bytes of a UTF-8 sequence the last read cut off, prepended to the next.
    FStdioPending: TBytes;
    // > 0 while a synthetic call runs: program output is collected in
    // FHeldProgramOutput and reported when the outermost call ends.
    FProgramOutputHoldDepth: Integer;
    FHeldProgramOutput:      TArray<string>;
    FOnBpHit:            TOnBpHit;
    FOnExceptionLogged:  TOnExceptionLogged;
    FLastExceptionDesc:    string;  // "Class: Message" (or class / AV summary) for the stop UI
    FLastExceptionClass:   string;  // raised class name alone (DAP exceptionInfo.exceptionId)
    FLastExceptionMessage: string;  // Exception.Message text alone
    FExceptionObjAddr:     UInt64;  // VA of the live Delphi exception object (0 = none / AV)
    // Was the last reported exception a Delphi `raise` ($0EEDFADE)? The class
    // name cannot answer it -- a hardware AV is named EAccessViolation too --
    // and consumers need the difference: everything above a Delphi raise is RTL
    // plumbing by construction, while a fault's top frame IS the answer.
    FLastExcIsDelphiRaise: Boolean;
    // Raw identity of the exception the current stop is on. Only the re-fire
    // guard needs these: a step to a handler that produces the SAME code at the
    // SAME address has made no progress, and saying so once beats logging the
    // same exception forever, which is exactly how the defect was reported.
    FLastExceptionAddr: UInt64;
    FLastExceptionCode: DWORD;
    FDllBases:     TDictionary<string, UInt64>; // lowercase filename -> actual load base
    FDllSizes:     TDictionary<string, UInt64>; // lowercase filename -> SizeOfImage
    // lcase identifier -> DebugInfo revision at which it was confirmed absent
    // by the global resolver. Lets a repeat watch/hover of a genuinely-missing
    // name skip the multi-second indexing-retry below. Invalidated implicitly:
    // a module load bumps Revision, so a stale entry no longer matches.
    FGlobalMissCache: TDictionary<string, UInt64>;
    // module base -> its exports, sorted by RVA. Built on first miss for that
    // module and kept: an export directory does not change while the module is
    // mapped. An empty entry is a valid answer (the module exports nothing) and
    // stops the walk from being repeated for every frame.
    FExportIndexes: TDictionary<UInt64, TExportSymbolIndex>;
    // Explicitly-selected call-stack frame (DAP frameId <> 0). When set,
    // GetLocalValues / the expression evaluator read THIS frame's locals
    // instead of the stopped top frame. 0 = top frame.
    FActiveFrameRBP:     UInt64;
    FActiveFrameEntryVA: UInt64;
    FActiveFrameName:    string;
    FActiveFramePC:      UInt64;  // selected frame's instruction pointer (VA),
                                  // for lexical-block scope filtering of locals
    // Everything written into the target's code that is not a breakpoint
    // (CodePatchMap.pas): the one-shot probes of a collection. Empty, and one
    // integer comparison per breakpoint event, until something arms a probe.
    FPatchMap:           TCodePatchMap;
    // The counting probes (CountingPatches.pas): sites, trampolines, counters.
    // Inactive, and one comparison per event that consults it, until a
    // counting probe is installed.
    FCounting:           TCountingPatchTable;
    // The timing runtime of the process (ITimingPatchTarget): loaded once,
    // never unloaded while the process lives.
    FTimingRuntime:      TTimingRuntimeState;
    // The arena as it was at the process's exit event, read before the event is
    // continued (the memory goes with it): the header and threads, and the nodes.
    FTimingKept:         Boolean;
    FTimingKeptHead:     TBytes;
    FTimingKeptNodes:    TBytes;
    FTimingKeptNodesAt:  UInt64;
    // Whether the call form may be used in this process: 0 not asked yet, 1
    // yes, 2 no (hardware shadow stacks are on).
    FCallFormAllowed:    Integer;
    // Modules loaded and unloaded while a synthetic call ran, in order: handled
    // in full (session included) at the next turn of the main loop.
    FModuleEventsSeenInCall: TList<TModuleEventSeenInCall>;
    // Counts the synthetic calls, to tell the events of one from another's.
    FSyntheticCallSeq:   Cardinal;
    // Addresses already named in the notice about a breakpoint instruction the
    // debugger did not plant (NoticeForeignBreakpointInstruction).
    FForeignInt3Noticed: TList<UInt64>;
    // Tombstones of breakpoint bytes: every address at which a breakpoint
    // record held a $CC in the target, for as long as its mapping lives. A
    // breakpoint trap that is read after its record has gone (a breakpoint
    // removed while other threads' traps on it were queued behind a stop, a
    // step's one-shot spent or cleared while another thread's trap on it was
    // queued) is recognised by it, and the thread is put back on its
    // instruction instead of being handed a breakpoint exception at an
    // address that holds none (LateTrapOfARemovedBreakpoint). The patch map
    // keeps the tombstones of the probes.
    FInt3Tombstones:     TDictionary<UInt64, Boolean>;
    // Every thread whose trap flag the engine set and from which no exception
    // event has been read since, with the program counter it was armed at
    // (SetTrapFlag; an exception event or the thread's exit removes it in
    // NoteEventInHand). Such a thread may still raise a single step: on its
    // way to it (the counter unchanged) or past its instruction with the trap
    // being raised (the counter moved). A clean detach asks this, for a step
    // that was running when it came as well as for a re-arm
    // (ThreadsBehindARestoredByte).
    FTrapArmedAt:        TDictionary<DWORD, UInt64>;
    // The sampler of a running sampling collection (ISamplingSupport), nil
    // otherwise: every hook below is one test of it. FSamplingBusy is what it
    // was last told.
    FSamplingListener:   ISamplingListener;
    FSamplingBusy:       Boolean;
    // While a listener is set: every address that holds a breakpoint byte of
    // ours, with the program's byte under it, kept by the three writes of
    // breakpoint bytes (WriteBreakpointByte) under FSampleBytesLock, which
    // ReadProgramBytesAnyThread takes round its raw read: a sampler thread
    // reads the program's code without touching FBreakpoints.
    FSampleBytes:        TDictionary<UInt64, Byte>;
    FSampleBytesLock:    TRTLCriticalSection;
    // Traps recognised that way (IEventLoopStats).
    FLateBreakpointTraps: Integer;
    // The debug event read and not continued yet, and how many the loop had
    // to continue itself because their handler raised first.
    FEventInHand:        TEventInHand;
    FEventsContinuedAfterAFailedHandler: Integer;
    // The failure the pump of a synthetic call last told the user of: one that
    // recurs on every event of a call is said once.
    FLastCallPumpFailure: string;
    // The pages a stack walk has read, direct-mapped by page number. Valid for
    // ONE walk: the target does not run during it, and nothing else is assumed.
    FWalkPages:          TArray<TStackWalkPage>;
    FWalkDepth:          Integer;

    // The byte in the target as it IS: a planted $CC reads as $CC. For the two
    // places that need exactly that (what a breakpoint saves when nothing else
    // holds the byte; whether a $CC is physically there). Code is read through
    // ReadCodeMemoryAt / ReadCodeExact.
    function  ReadByte(VA: UInt64; out B: Byte): Boolean;
    function  WriteByte(VA: UInt64; B: Byte): Boolean;
    // A breakpoint byte written ($CC) or taken back (the program's byte):
    // WriteByte, and while a sampler listens, the sampler's copy of the
    // program's byte kept in step under its lock (FSampleBytes).
    function  WriteBreakpointByte(VA: UInt64; Value, ProgramByte: Byte): Boolean;
    // Tells the sampler, if one listens, whether the engine makes the program
    // stand still now (ISamplingListener.EngineBusyChanged); FPendingRearms
    // counts as busy, since a continue with an owner in it holds the others.
    procedure SyncSamplingBusy;
    // A thread started or ended, for the sampler if one listens.
    procedure TellSamplerAboutThread(Tid: DWORD; Handle: THandle; Started: Boolean);
    // The three ways the patch map reaches the target.
    function  PatchMemoryAccess: TCodePatchMemory;
    // The addresses whose $CC a planted breakpoint record holds, with the
    // program's byte each saved: what the patch map must not write over.
    function  PlantedBreakpointBytes: TArray<TCodePatchForeignByte>;
    // In a buffer read raw from the target, puts the program's bytes where a
    // breakpoint is planted or a patch is armed.
    procedure OverlayProgramBytes(VA: UInt64; Buf: Pointer; Size: NativeUInt);
    // The counting spans' overlay for the data reader, which keeps planted
    // breakpoint bytes visible. A method of its own so that the reader, called
    // for every data read, does not build a closure frame while nothing is
    // armed.
    procedure OverlayCountingSpansKeepingBreakpoints(VA: UInt64; Buf: Pointer; Size: NativeUInt);
    // The ways the counting probes reach the target, and what the live process
    // says about the moment of a write (CountingPatches.pas).
    function  CountingMemoryAccess: TCountingMemory;
    function  CountingLiveState: TCountingLiveState;
    function  AllocNear(Pivot, Lo, Hi: UInt64; Size: NativeUInt; out Base: UInt64): Boolean;
    function  CallFormAllowed: Boolean;
    function  LoaderLockOwner(out Owner: Cardinal): Boolean;
    procedure KeepTimingArena;
    // Takes one counting site away, with the threads held when the process
    // runs; Why goes to the log.
    function  WithdrawCountingSite(SiteVA: UInt64; const Why: string): Boolean;
    // A first-chance fault in a trampoline: the site goes back and the thread
    // is put where the program expects it; True when the event was continued.
    function  RedirectTrampolineFault(const Ev: TDebugEvent): Boolean;
    // A single step that landed in a trampoline while a step owns the thread:
    // stepped on, nothing else; True when the event was continued.
    function  StepOnThroughTrampoline(const Ev: TDebugEvent): Boolean;
    // A breakpoint event: True when it was a probe's and has been dealt with
    // completely (recorded or recognised as late, thread rewound and resumed).
    function  ConsumeCodePatchTrap(const Ev: TDebugEvent): Boolean;
    // The same inside the pump of a synthetic call, where a hit of the calling
    // thread is the debugger's own doing.
    function  ConsumeCodePatchTrapInCall(const Ev: TDebugEvent): Boolean;
    // A breakpoint instruction nobody here planted was executed while probes
    // are armed: said once per address.
    procedure NoticeForeignBreakpointInstruction(VA: UInt64);
    // Clean detach, after every byte of ours is back: the threads that stand
    // one byte behind an address that held one (each has a breakpoint event on
    // its way, unless it ran a one-byte instruction there), and the threads
    // that owe a re-arm and are past its instruction (a single step on its
    // way).
    function  ThreadsBehindARestoredByte: TArray<DWORD>;
    // Clean detach: reads the debug events of those threads (and whatever else
    // is queued) and puts each thread that trapped on a byte of ours back on
    // its instruction.
    procedure DrainQueuedEventsBeforeDetach(const Trapped: TArray<DWORD>);
    // Whether the debugger ever put a byte at an address that it still knows
    // about: a breakpoint record (planted or not, refused ones excepted) or an
    // entry of the patch map (armed or a tombstone).
    function  HeldAByteOfOurs(VA: UInt64): Boolean;
    // The same for the addresses that held a $CC of ours only (a breakpoint
    // record, a one-shot probe): the bytes a trap can have come from.
    function  HeldAnInt3OfOurs(VA: UInt64): Boolean;
    // PlantInt3: a record holds the $CC at VA from now on.
    procedure RememberBreakpointByte(VA: UInt64);
    // The mapping at [Base, Base + Size) is going: its tombstones with it.
    procedure ForgetBreakpointBytesIn(Base, Size: UInt64);
    // A breakpoint trap at VA on Tid that no record and no probe answers for:
    // True when it is the trap of a breakpoint byte of ours that has gone back
    // since the thread executed it. See the implementation for the rule.
    function  LateTrapOfARemovedBreakpoint(Tid: DWORD; VA: UInt64): Boolean;
    // Puts the thread of such a trap back on its instruction and counts it.
    // The event itself is continued by the caller.
    procedure RewindLateBreakpointTrap(Tid: DWORD; VA: UInt64; const Where: string);
    // Every continue of a debug event goes through here, so that the event in
    // hand is known to be continued or not (FEventInHand).
    function  ContinueEvent(ProcessId, ThreadId, Status: DWORD): Boolean;
    // A debug event was read: it is in hand until ContinueEvent releases it.
    procedure NoteEventInHand(const Ev: TDebugEvent);
    // The handler of the event in hand raised (main loop). Continues the event
    // when it was neither continued nor deliberately held by a reported stop;
    // True when it did.
    function  ContinueEventAfterAFailedHandler(const Failure: string): Boolean;
    // Continues the event in hand, still outstanding, with the status that is
    // safe for its kind, after putting its thread where it can run; counts and
    // logs it. See the implementation for the status of each kind.
    function  ContinueTheEventInHandSafely(const Failure: string): Boolean;
    // The part of that for a breakpoint or single-step event.
    function  SafeStatusForAFailedTrapHandler(const InHand: TEventInHand): DWORD;
    // Inside the pump of a synthetic call: the handling of event Ev raised.
    // False when the call has to end here (an exception event of the calling
    // thread, held as the stop's event with the thread put back as it was);
    // True when the pump goes on.
    function  RecoverFromAFailedCallEvent(const Ev: TDebugEvent; TH: THandle; const SavedCtx: TContext;
      E: Exception): Boolean;
    // Tells the user, once per failure text, of a failure the pump of a
    // synthetic call recovered from (FOnNotice).
    procedure NoticeRecoveredFailure(const Text: string);
    // A memory write that covers addresses where a breakpoint is planted. The
    // bytes written there become the PROGRAM's bytes -- what every record at
    // the address restores -- and the $CC stays in the target, so the
    // breakpoint keeps firing. BufferKeepingPlantedInt3 returns what to write
    // (Buf itself when no breakpoint is in the span, else a copy in Patched
    // with $CC at each planted address); AdoptBytesWrittenUnderBreakpoints
    // then records the first Written bytes of the caller's buffer.
    function  BufferKeepingPlantedInt3(VA: UInt64; Buf: Pointer; Size: NativeUInt;
      var Patched: TBytes): Pointer;
    procedure AdoptBytesWrittenUnderBreakpoints(VA: UInt64; Buf: Pointer; Written: NativeUInt);
    // x64. The offsets of a routine's parameters and locals are relative to
    // its rbp -- when it has one. Two kinds of frame do not: a routine whose
    // prologue only allocates (`sub rsp`; its parameters are addressed
    // through rsp, and rbp is still the caller's), and a funclet (a finally
    // block run by the exception dispatch, which receives its routine's frame
    // in rdx). For those the frame's FrameRBP is replaced by the address the
    // same offsets work from. Frames[I] was built from Raws[I].
    procedure AdjustFrameBasesForLocals(var Frames: TArray<TStackFrame>;
      const Raws: TArray<TRawStackFrame>);
    // The routine at EntryVA does not set rbp: a leaf (RoutineIsLeaf), or a
    // routine that allocates its frame without it -- [push of non-volatile
    // registers other than rbp]* then `sub rsp, imm`.
    function  RoutineHasNoFramePointer(EntryVA: UInt64): Boolean;
    // x64. The routine at EntryVA is a leaf: its unwind data has no code at
    // all (no push, no allocation, no frame register), so rsp is the same at
    // every instruction of it as at its entry. dcc64 gives such a routine a
    // .pdata entry all the same.
    function  RoutineIsLeaf(EntryVA: UInt64): Boolean;
    // Pc lies in a finally funclet of the routine at RoutineEntryVA: a
    // function of its own in .pdata that the routine's scope table names.
    function  FuncletHolding(Pc, RoutineEntryVA: UInt64; out FuncletVA: UInt64): Boolean;
    // Where the funclet at FuncletVA has its routine's frame once its prologue
    // has run. KeptFrom: the first address at which that holds (the end of
    // the instruction that saves rdx, or of the prologue when nothing does).
    // Register >= 0: index into TRawStackFrame.NonVolatile. HasSlot: at
    // [funclet's rbp + SlotDisp]. Neither: still in rdx, as long as nothing
    // in the block changed it.
    function  DecodeFuncletFrameKeeping(FuncletVA: UInt64; out KeptFrom: UInt64;
      out Register: Integer; out HasSlot: Boolean; out SlotDisp: Integer): Boolean;
    // The address the locals of the stopped thread's top frame are relative
    // to: what the stack walk worked out for frame 0, else the thread's rbp.
    function  TopFrameLocalsBase(const Ctx: TContext): UInt64;
    // Suspends every thread of a running process and waits until each has
    // really stopped (SuspendThread only asks: the GetThreadContext that
    // follows returns once the thread is suspended). The handles of the
    // threads it suspended; ReleaseHeldThreads resumes them.
    function  HoldEveryThread: TArray<THandle>;
    procedure ReleaseHeldThreads(const Held: TArray<THandle>);
    // Stack walks read the target through a page cache that shows the
    // program's bytes (StackWalkRead). Begin / End bracket one walk.
    procedure BeginStackWalkReads;
    procedure EndStackWalkReads;
    function  StackWalkRead(VA: UInt64; Buf: Pointer; Size: DWORD; out Got: DWORD): Boolean;
  protected
    // The program counter the last SetThreadTrapFlag read from the thread's
    // context (each implementation sets it): where a trap flag was armed.
    FTrapFlagPc: UInt64;
    // Code of the target, with the program's own bytes where a breakpoint is
    // planted or a patch is armed; True only when every byte was read. What
    // every reader of CODE in the engine uses (never ReadProcessMemoryAt).
    function  ReadCodeExact(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    // Visible to a per-architecture descendant: the virtual seam below plus the
    // handful of helpers it needs. Everything else stays private.
    function  ThreadHandle(TID: DWORD): THandle;
    // Address of the one-byte INT3 page a synthetic call returns to. Allocated
    // lazily by RunMethodCall before it hands over to PrepareSyntheticCall, so
    // an override can rely on it being set.
    function  RemoteCallTrap: UInt64;
    // Greatest address strictly below VA that is known to start an instruction,
    // taken from the line table, and belonging to the same routine as VA. The
    // x86 walker decodes forward from here to prove whether an address follows
    // a call; x86 cannot be decoded backwards. Exposed as a narrow helper
    // rather than handing descendants the whole debug-info set.
    function  NearestInstructionBoundaryBefore(VA: UInt64;
                out BoundaryVA: UInt64): Boolean;
    // IDebugTarget.NearestExportedEntryBefore -- the PE-export fallback for a
    // module NearestInstructionBoundaryBefore cannot answer for at all (no
    // debug-info provider owns it). Declared here (not IDebugTarget-only)
    // so TWin32Debugger inherits the one implementation unchanged, same as
    // NearestInstructionBoundaryBefore itself.
    function  NearestExportedEntryBefore(VA: UInt64;
                out BoundaryVA: UInt64): Boolean;
    // Names an address from the export directory of whichever module contains
    // it, for modules no debug-info provider owns. Returns the exported routine
    // that starts at or before VA, plus the distance from its entry.
    function  ExportedSymbolAt(VA: UInt64; out Name: string;
                out Offset: UInt64; out EntryVA: UInt64): Boolean;
    function  ExportIndexOf(ModBase: UInt64): TExportSymbolIndex;
    procedure NameFromModuleExports(VA: UInt64; AtReturnAddress: Boolean;
                var Frame: TStackFrame);
    // Whether the address is inside the exported routine that starts at
    // EntryVA: known on x64 from `.pdata` (the routine the address is in, its
    // chained parts followed back to the primary), unknown on x86.
    function  ExportExtentHolds(Lookup, EntryVA, Offset: UInt64): TExportExtent;
    function  ModuleNameForBase(ModBase: UInt64): string;
    // True when VA lies in a module that has been mapped into the target.
    function  ModuleRangeFor(VA: UInt64; out Base, Size: UInt64): Boolean;
    // TEB lookup and the two offsets into it. Virtual as a group: a WOW64 target
    // needs a different TEB *and* different offsets, and splitting them would
    // let one be overridden without the other.
    function  TryGetThreadTeb(TID: DWORD; out TebVA: UInt64;
                out Reason: string): Boolean; virtual;
    function  LastErrorOffset: Cardinal; virtual;
    function  LastStatusOffset: Cardinal; virtual;
    // True for a module that belongs to the OTHER bitness: the 64-bit WOW64
    // layer seen from a 32-bit session. See the implementation for why the test
    // must not be made symmetric.
    function  IsForeignBitnessModule(Base: UInt64): Boolean;
    // Entry address of the routine containing VA, as a VA. Lets a descendant
    // ask "are these two addresses in the same routine" without reaching into
    // the debug-info set or doing its own RVA arithmetic.
    function  FunctionEntryOf(VA: UInt64; out EntryVA: UInt64): Boolean;
  private
    // The record that takes a hit at VA: a persistent one when the address has
    // one, else a one-shot. Refused records own no byte and are never returned.
    function  FindBreakpointByVA(VA: UInt64): Integer;
    function  FindOneShotByVA(VA: UInt64): Integer;
    // A record at VA whose $CC is in place, other than ExceptIndex; -1 if none.
    function  PlantedRecordAt(VA: UInt64; ExceptIndex: Integer = -1): Integer;
    // A user's (persistent) record at VA has its $CC in place.
    function  PersistentRecordIsPlantedAt(VA: UInt64): Boolean;
    // A user's source breakpoint on that file, line and address is registered.
    function  SourceRecordExists(const SourceFile: string; Line: Integer; VA: UInt64): Boolean;
    // The pending re-arm of a thread: armed (with the trap flag) when the byte
    // at VA was taken away for it, completed at once when its single step will
    // not come.
    procedure ArmPendingRearm(Tid: DWORD; VA: UInt64; StepOffOnly: Boolean);
    procedure CompletePendingRearm(Tid: DWORD; ThreadIsAlive: Boolean; const Why: string);
    // The hold (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Persistent breakpoint
    // re-arming", "The other threads are held"). A thread that owes a re-arm
    // RUNS when it can execute its instruction now, the byte being away for
    // it: it is not frozen by a step's isolation, whose owners have their byte
    // planted again (ParkFrozenRearmOwners).
    function  RearmOwnerRuns(Tid: DWORD): Boolean;
    // A thread that owes a re-arm runs, and none of them is about to execute a
    // system call (which may wait for a held thread).
    function  RearmHoldIsNeeded: Boolean;
    // Every owner judged where it stands, at a continue (the process is
    // frozen): one that has left its instruction completes its re-arm, one that
    // another party keeps suspended has its byte planted again.
    procedure SettleRearmOwners;
    // The owner is no longer on its way through its instruction: its program
    // counter is neither the address it owes nor, for a run past a `rep`, the
    // `rep` or the trap at the run's end, and for a plain owner an event of
    // its thread was read since it stood on the address. StepOnItsWay: past
    // the instruction with no such event, so its single step is still to come.
    function  RearmOwnerHasLeft(Tid: DWORD; const Pending: TPendingRearm; out Pc: UInt64;
      out StepOnItsWay: Boolean): Boolean;
    // Whether an event of the thread was read since the engine last had it on
    // the address it owes (TPendingRearm.EventSinceOnVA); no entry, no change.
    procedure SetRearmEventSinceOnVA(Tid: DWORD; Seen: Boolean);
    // A run past a `rep` whose end address has its byte away for another
    // thread's one instruction: the owner would pass it unseen, so it waits.
    function  RunPastEndIsAway(Tid: DWORD): Boolean;
    // The byte an owner that cannot run owes goes back meanwhile, unless
    // another owner that runs needs it away or a record holds it already.
    procedure ParkRearmOwner(Tid: DWORD; const Pending: TPendingRearm; const Why: string);
    // No debug event for REARM_HOLD_WATCHDOG_MS while threads are held: the
    // owners are given up on until their next event, and the hold released.
    procedure CheckRearmHoldWatchdog;
    // Every thread that does not owe a re-arm is suspended once, every owner
    // that runs is not; nothing while the process is stopped or a pause is
    // being asked for.
    procedure ApplyRearmHold;
    procedure ReleaseRearmHold(const Why: string);
    // A thread leaves the hold (resumed first when Resume): it became an
    // owner, or it is exiting and its handle is about to close.
    procedure DropFromRearmHold(Tid: DWORD; Resume: Boolean);
    // After a re-arm completed or was armed: the hold follows.
    procedure RearmOwnersChanged;
    // Owners a step's isolation froze cannot run their instruction: their byte
    // goes back meanwhile, and they take it away again when they trap on it.
    procedure ParkFrozenRearmOwners;
    // The instruction at VA as the program has it.
    function  ProgramBytesAt(VA: UInt64; out Bytes: TBytes): Integer;
    // Length of the `rep` string instruction at VA, or 0.
    function  RepStringLengthAt(VA: UInt64): Integer;
    // Starts a run past the `rep` instruction at FromVA to ToVA (TRunPast).
    procedure StartRunPast(Tid: DWORD; FromVA, ToVA: UInt64; OwesRearm: Boolean);
    // A breakpoint event at the end of a thread's run past a `rep`: the run is
    // over (the re-arm it owed completed). True when the event was dealt with
    // completely; False leaves it to the record that sits at the address, and
    // StepLandsOnRecord then says that the run's end is the landing of the
    // step in flight on the thread (judged at BpVA, not put to the host).
    function  FinishRunPastAt(const Ev: TDebugEvent; BpVA: UInt64; out StepLandsOnRecord: Boolean): Boolean;
    // The same inside the pump of a synthetic call: nothing is judged, the run
    // ends and its byte goes back. False when the thread's run does not end at
    // HitVA, or a record still planted there is the pump's to skip.
    function  FinishRunPastInCall(const Ev: TDebugEvent; HitVA: UInt64;
      PendingSkips: TDictionary<DWORD, UInt64>; CallerHadRun: Boolean): Boolean;
    // Every record at VA is the one-shot of a run past a `rep`.
    function  OnlyRunPastRecordsAt(VA: UInt64): Boolean;
    // A single step of Tid would decide the step in flight
    // (JudgeSingleStepLanding would do more than continue it).
    function  SingleStepDecidesStepOf(Tid: DWORD): Boolean;
    // The $CC-entered form of a counting probe: a trap on its site in the main
    // loop and in a synthetic call's pump, a trap from a site taken away while
    // it was queued, and the pass of a thread through the instruction.
    function  ConsumeEnteredTrap(const Ev: TDebugEvent): Boolean;
    function  ConsumeEnteredTrapInCall(const Ev: TDebugEvent; PendingSkips: TDictionary<DWORD, UInt64>): Boolean;
    function  EnteredLateTrap(const Ev: TDebugEvent; VA: UInt64): Boolean;
    procedure RunEnteredInstruction(Tid: DWORD; VA, Copy: UInt64; StepOffOnly: Boolean);
    // The step in flight targets BpVA itself (an instruction step's resume
    // address, a step over's or out's return address, an exception handler
    // block) and Tid is its thread: the step stops there. True when reported.
    function  StepTargetLandsAt(BpVA: UInt64; Tid: DWORD): Boolean;
    // The return of a step into from sourceless code, at FStepIntoReturnVA:
    // back on the line the step started from, the step into goes on
    // single-stepping (True); anywhere else it is the landing (False).
    function  StepIntoReturnLanding(BpVA: UInt64; Tid: DWORD): Boolean;
    procedure ResumeStepInto(VA: UInt64; Tid: DWORD);
    // The step in flight has reached its own target BpVA (a return address):
    // reported, taken up again (StepIntoReturnLanding), or held until the lines
    // of a module on their way are there.
    procedure LandOnStepTarget(BpVA: UInt64; Tid: DWORD);
    // True when VA has no line and its module's lines are still on their way.
    // The reader is asked first, so a landing with source never gets further.
    function  LinesArePendingAt(VA: UInt64; out ModuleName: string): Boolean;
    function  LineSymbolsPendingFor(VA: UInt64; out ModuleName: string): Boolean;
    procedure BeginSymbolWait(Kind: TSymbolWaitKind; VA: UInt64; Tid: DWORD; const ModuleName: string);
    // The three places a step begins to wait. True: it does, and the caller
    // must neither continue the event nor report a stop.
    function  LandingWaitsForSymbols(const Ev: TDebugEvent; VA: UInt64): Boolean;
    function  StepTargetWaitsForSymbols(VA: UInt64; Tid: DWORD): Boolean;
    function  CommandWaitsForSymbols(const Cmd: TCommand): Boolean;
    // Once per turn of the loop: are they there?
    procedure CheckSymbolWait;
    procedure EndSymbolWait(const Why: string);
    procedure PauseTheSymbolWait;
    procedure NotifySymbolWaitChanged;
    // The step did not run while it waited, and the isolation's measure of how
    // long its thread has been idle starts again.
    procedure RestartStepIsolationClock;
    // True when the instruction at VA jumps through a memory operand
    // (`jmp [mem]`, FF /4 with ModRM $25): an import thunk.
    function  IsJumpThroughMemoryAt(VA: UInt64): Boolean;
    // A landing of a step into that is on the way through the adjustor stub of
    // an interface method: the step goes on, and True. False when it is a
    // landing like any other, the method behind the stub included.
    function  GoesThroughInterfaceStub(Tid: DWORD; VA: UInt64): Boolean;
    // The stub that starts at VA, proven by the interface reference the thread
    // is about to adjust: its method table holds VA.
    function  FindInterfaceStub(Tid: DWORD; VA: UInt64; out StubEnd: UInt64): Boolean;
    function  MethodTableHolds(Table, MethodVA: UInt64): Boolean;
    function  IsInStepStub(VA: UInt64): Boolean;
    // A step into runs on to the return address of sourceless code.
    procedure RunStepIntoToReturn(ReturnVA: UInt64);
    // Drops a thread's run (its one-shot goes); the re-arm it owed is the
    // caller's to complete.
    procedure AbandonRunPast(Tid: DWORD);
    // Another thread's run ends at ToVA too: the one-shot there is its own now.
    // True when there was one.
    function  HandOverRunPastOneShot(ToVA: UInt64): Boolean;
    // Drops the runs that belong to a step (they owe no re-arm): the step is over.
    procedure AbandonStepRunPasts;
    // A step goes on: the trap flag, or a run past the `rep` instruction the
    // thread stands on.
    procedure KeepSingleStepping(Tid: DWORD; PcVA: UInt64);
    // The single step of the stepping thread, or what stands for one (the end
    // of a run past a `rep`), judged by the step mode in flight.
    procedure JudgeSingleStepLanding(const Ev: TDebugEvent; ExcAddr: UInt64);
    // A breakpoint that did not stop, at the resume address of a range step
    // over, hit by the stepping thread in the stepped frame: the step's resume
    // landing, which its one-shot could not be planted for.
    function  StepResumeLandsOnBreakpoint(BpVA: UInt64; Tid: DWORD): Boolean;
    // What the resume one-shot of a range step over does when it fires: stop on
    // a new line, or single-step on.
    procedure LandOnStepResume(const Ev: TDebugEvent; BpVA: UInt64);
    // The module at Base is mapped but not yet relocated: watch its entry point.
    // LoadedBefore: its load is over (its entry point has run), so it is
    // relocated by definition.
    procedure WatchModuleRelocation(const Name: string; Base: UInt64; LoadedBefore: Boolean);
    // A one-shot at a watched entry point fired: tell the host, and plant what
    // it re-posts before the module's first instruction runs.
    procedure ModuleReachedItsEntryPoint(EntryVA: UInt64);
    function  ReadMappedImageBaseAndEntry(Base: UInt64; out HeaderBase: UInt64;
                out EntryRva: Cardinal): Boolean;
    function  ReadFrameSize(EntryVA: UInt64): UInt32;
  protected
    // Recognised=False means "the prologue was not understood", which is NOT
    // the same as a zero-byte frame and must never be treated as one: every
    // address derived from the frame size would be silently wrong. Callers are
    // required to check it and refuse rather than guess.
    // ARCH: x86 has no .pdata at all, so its decoder is byte patterns only.
    function  ReadPrologInfo(EntryVA: UInt64; out ExtraPushBytes: UInt32;
                out Recognised: Boolean): UInt32; virtual;
    function  FunctionBodyStartVA(VA: UInt64): UInt64;
    // The Win64 answer: the static link arrives in RCX and is spilled to the
    // first home slot. VIRTUAL because that formula is ABI-specific and Win32
    // has no home slots at all -- the 32-bit override declines rather than
    // reading an arbitrary stack slot, and the caller then searches the stack.
    function  ReadParentFramePointer(ChildRBP: UInt64;
                ChildFrameSize, ChildExtraPushBytes: UInt32): UInt64; virtual;
    function  FindParentFrameOnStack(ParentEntryVA, ChildRBP: UInt64): UInt64;
    // V was read as a slot that holds a pointer: make it the value the pointer
    // leads to, or unavailable with the reason.
    procedure FollowToTheValue(var V: TLocalValue; SlotAddress: UInt64);
    // The frame locals are read from: the selected one, else the stopped one.
    function  LocalsFrame(out FrameRBP, FuncEntryVA, PC: UInt64): Boolean;
    // The routine stores the register parameter ParamIndex into its home slot,
    // and has done so by PC.
    function  StoresParamAtHome(FrameRBP, FuncEntryVA, PC, HomeAddr: UInt64; ParamIndex: Integer): Boolean;
    function  GetTypedLocalValues: TArray<TLocalValue>;
    function  CollectLocalsForFrame(FrameRBP: UInt64; FuncEntryVA: UInt64;
                const FuncName, NamePrefix: string;
                FramePcRva: UInt64): TArray<TLocalValue>;
    // The byte at an address belongs to the ADDRESS, not to one record: several
    // records can share it (two source lines on one instruction, a source and
    // an address breakpoint, a breakpoint and its copy). So there is no
    // "remove the $CC of this record". There are exactly three operations:
    //   PlantInt3            one record claims the byte (writes it, or adopts
    //                        the byte a sibling already wrote);
    //   SuspendInt3At        TRANSIENT: the original byte goes back for every
    //                        record at the address so the instruction can run
    //                        once; RearmInt3At puts the $CC back for all;
    //   DeleteBreakpointRecord  PERMANENT: the record goes, and the byte goes
    //                        back only when no other planted record needs it.
    procedure PlantInt3(var BP: TBreakpointRec);
    procedure SuspendInt3At(VA: UInt64);
    procedure RearmInt3At(VA: UInt64);
    procedure DeleteBreakpointRecord(Index: Integer);
    // True when BP is a user's source breakpoint that must not be written at
    // its address, with the reason. BP.OrigByte must already hold the program's
    // byte at BP.VA. One-shots and address breakpoints are never refused.
    function  SourcePlantIsRefused(const BP: TBreakpointRec; out Reason: string): Boolean;
    // Logs, and tells the user once per address, that BP was not planted.
    procedure AnnounceRefusedPlant(const BP: TBreakpointRec; const Reason: string);
    // The other places the line of a source breakpoint was emitted within the
    // same routine (asked of the session's analysis; empty without one).
    function  PlantCopiesOf(VA: UInt64): TArray<UInt64>;
    // Registers (and, once the process runs, plants) a record for each copy of
    // a user's source breakpoint that does not have one yet.
    procedure AddCopiesOfSourceBreakpoint(const Primary: TBreakpointRec);
    // Every persistent record at VA counts the hit; with AskHost each is put to
    // the host's condition / hit count / logpoint. True when the hit must stop.
    function  PersistentHitStops(VA: UInt64; AskHost: Boolean): Boolean;
    // Thread-context funnel: the single place that opens a thread context to
    // read or mutate a ROLE. A WOW64 target swaps these three implementations
    // rather than eleven scattered TContext sites. Callers that need the raw
    // CONTEXT (StackWalk64 seeding, RunMethodCall's marshalling) are genuinely
    // architecture-specific and stay outside.
    function  ReadThreadRegisters(TID: DWORD; out Regs: TRegisterSnapshot): Boolean; virtual;
    function  SetThreadPc(TID: DWORD; VA: UInt64): Boolean; virtual;
    // The program counter and the stack pointer together (a fault sent back
    // out of a trampoline).
    function  SetThreadPcAndSp(TID: DWORD; Pc, Sp: UInt64; SetFlags: Boolean = False; Flags: Cardinal = 0): Boolean;
      virtual;
    function  GuardPageArmedAgain(const Ev: TDebugEvent): Boolean;
    // A thread that stands in the trampoline of a counting probe: its program
    // counter and stack pointer as the program's, for a stack walk's seed
    // (CountingPatches.TCountingPatchTable.MapAddress). False and unchanged
    // anywhere else.
    function  MapOutOfTrampoline(var Pc, Sp: UInt64): Boolean;
    function  MapOutOfTimingRuntime(TH: THandle; var Buf: TContext): Boolean;
    // The timing runtime (TimingProfiler.pas) as the x86 walk needs it: whether
    // an address lies in its module, its return thunk (0: none, and always on
    // x64), and a reader of its arena that any thread may call.
    function  InTimingRuntime(VA: UInt64): Boolean;
    function  TimingReturnThunk: UInt64;
    function  TimingArenaReader: TTimingArenaRead;
    // x86: a step that reaches the timing runtime goes on through it.
    function  StepOnThroughTimingRuntime(const Ev: TDebugEvent): Boolean;
  protected
    // True: a step is judged inside the timing runtime, as it was before
    // StepOnThroughTimingRuntime (a negative control of the tests; never set
    // in production).
    FStepJudgedInTimingRuntime: Boolean;
    // The user's view of a thread that stands in a trampoline: program
    // counter, stack pointer and (inside a payload) flags as the program's.
    procedure ShowProgramState(var Regs: TRegisterSnapshot);
    // The program counter of a thread as the program has it.
    function  ProgramPc(TID: DWORD): UInt64;
    // True (and logged) for a write of the program counter, the stack pointer
    // or the flags of the stopped thread while it stands in a trampoline.
    function  ControlRegisterWriteRefused(const Name: string): Boolean;
    function  SetThreadTrapFlag(TID: DWORD; Enable: Boolean): Boolean; virtual;
    // The debug registers are a FOURTH role behind the same funnel, for the same
    // reason as the other three: a caller that wants "arm slot 2 for a 4-byte
    // write" must not have to know that a 32-bit target needs
    // Wow64Get/SetThreadContext and WOW64_CONTEXT_DEBUG_REGISTERS.
    function  ReadDebugRegisters(TID: DWORD; out Regs: TDebugRegisters): Boolean; virtual;
    function  WriteDebugRegisters(TID: DWORD; const Regs: TDebugRegisters): Boolean; virtual;
    // Machine type handed to StackWalk64. dbghelp already unwinds i386 as well
    // as amd64, so a 32-bit target changes this value rather than needing a
    // hand-rolled walker.
    function  StackWalkMachineType: DWORD; virtual;
    // Fills Buf with the raw context StackWalk64 expects for this architecture
    // and reports the seed registers. The walk itself never reads Buf's fields
    // again -- StackWalk64 mutates it opaquely as it unwinds -- so this is the
    // only place that needs to know the context's shape.
    //
    // Buf is typed TContext because it is the larger and correctly aligned of
    // the two; a WOW64 context is smaller and the x86 override writes it at the
    // start of the same storage.
    function  FillStackWalkContext(TH: THandle; var Buf: TContext;
                out SeedPc, SeedSp, SeedFp: UInt64): Boolean; virtual;
    // Produces the raw frames of a call stack (where each executes, its frame
    // pointer register, its stack pointer), before any symbolication. The base
    // drives StackWalk64; x86 overrides it because dbghelp's i386 unwind is
    // demonstrably wrong in modules it knows nothing about and there is no
    // unwind data to give it: there each frame is unwound from the code of its
    // callee (WinDebuggerX86).
    function  WalkRawFrames(TH: THandle; SeedPc, SeedSp, SeedFp: UInt64;
                MaxFrames: Integer): TArray<TRawStackFrame>; virtual;
    // The module mapped at Base was loaded, unloaded or relocated by the loader
    // after its load event: whatever a walker kept of the code at that address
    // is no longer the code that is there. The base keeps nothing; the x86 walk
    // keeps pages of code and what it worked out from them (WinDebuggerX86).
    procedure ModuleMapChanged(Base: UInt64); virtual;
    // Drops the frames cached for this stop, for a change that makes the same
    // registers walk differently (the rules of the x86 walk, in a test).
    procedure ForgetCachedFrames;
    // Bases that turn a debug-info frame-relative offset into a real one.
    // ARCH: x64 Delphi encodes a local relative to the TOP of the locals area,
    // so the (rounded) frame size has to be added back, and a parameter sits
    // above the saved frame pointer past the extra pushes. On x86 `mov ebp,esp`
    // runs BEFORE the allocation, so debug-info offsets are already relative to
    // the frame pointer and both bases are zero.
    function  LocalsOffsetBase(SubRspN, ExtraPushBytes: UInt32): Integer; virtual;
    function  ParamsOffsetBase(SubRspN, ExtraPushBytes: UInt32): Integer; virtual;
    // Is the instruction that ENDS at VA a call? The only exact way to tell a
    // return address from any other code address lying on the stack.
    //
    // The base declines for everything: amd64 needs a length decoder this
    // engine does not have on that architecture, and answering `csaNo` without
    // decoding would be a guess dressed as a proof. x86 overrides it.
    function  CallSiteVerdictAt(VA: UInt64): TCallSiteAnswer; virtual;
    // Decides where a step taken at a first-chance exception stop must land:
    // the block of the FIRST frame up the stack that can receive this
    // exception. Runs on the REQUESTING thread and mutates nothing the debuggee
    // can observe, so a refusal is synchronous (see TExceptionStepPlan).
    //
    // The base implementation is the x64 one and reads `.pdata` /
    // `UNWIND_INFO` / Delphi's scope table. x86 has no `.pdata` at all and
    // overrides it with the fs:[0] registration walk.
    //
    // Contract for both: return False with a reason that NAMES what is missing
    // whenever the block address cannot be proven. Never fall back to a
    // plausible-looking stop point.
    function  PlanExceptionStep(Tid: DWORD; out Plan: TExceptionStepPlan;
                out RefusalReason: string): Boolean; virtual;
    // The `except` block PC is standing IN, if any -- the question "am I inside
    // a handler right now", as opposed to PlanExceptionStep's "where will this
    // exception land". Reads the same x64 `.pdata` / `UNWIND_INFO` / Delphi
    // scope-table chain (docs/EH_FORMAT_NOTES.md) and answers False for everything
    // it cannot prove, a non-Delphi language handler included.
    //
    // x86 overrides it to a flat False: a 32-bit binary has no `.pdata`, and the
    // fs:[0] chain describes where an exception WOULD go, not which block the
    // thread is currently executing.
    function  TryGetExceptHandlerBlockAt(PC: UInt64;
                out Blk: TExcHandlerBlock): Boolean; virtual;
    // Why TryGetExceptHandlerBlockAt can never answer on this target, or '' when
    // it can in principle and simply did not this time. x86 overrides it.
    function  ExceptHandlerScopeUnavailableReason: string; virtual;
    // The exception alias of the `on <X>: <Class> do` clause PC is standing in,
    // when the compiler put X somewhere the ordinary locals path cannot see.
    //
    // In a procedure the alias is a plain stack local and every symbol reader
    // already lists it. In a PROGRAM MAIN BLOCK dcc allocates it as a
    // module-level static instead (measured: `_ZN7Debugme1EE`, an LDATA32 at a
    // fixed RVA, on BOTH bitnesses), so it is a global to every reader and never
    // a local of the block -- which is why `evaluate E` answered there while
    // Locals did not list it. This recovers it, for the extent of the clause
    // that owns it and no further.
    function  TryGetHandlerAliasLocal(PC: UInt64;
                out LV: TLocalValue): Boolean;
    // Shared by both architectures' planners: True when VA is an address in a
    // module with symbols that maps to a real source line, which is what
    // separates a user's own except/finally block from an RTL funclet or a
    // piece of table data. Where fills in "Routine (Unit.pas:58)".
    function  DescribeUserCodeAt(VA: UInt64; out Where: string): Boolean;
    // Name of the routine containing VA, or '' when no provider owns it. The
    // x86 planner classifies a Delphi SEH dispatch stub by the name its
    // `jmp rel32` lands on (@HandleOnException / @HandleFinally /
    // @HandleAnyException), which is the only thing that distinguishes them.
    function  FunctionNameAt(VA: UInt64): string;
  private
    // Reads DR6 for TID, clears it, and reports WHY this #DB arrived. Cheap
    // no-op (FiredSlots = 0, TrapFlagStep = True) while no slot is armed, so
    // the pump's fall-through behaviour is unchanged when the feature is unused.
    function  TakeDebugTrapCause(TID: DWORD): TDebugTrapCause;
    procedure RecordWatchpointHit(TID: DWORD; FiredSlots: Byte; Pc: UInt64);
    // Pure register-file primitives: touch ONE thread's DR0..DR7, no allocator
    // bookkeeping. Shared by the raw per-thread ArmHardwareWatchpoint (which
    // updates FWatchSlots itself, for direct single-thread callers) and the
    // process-wide allocator below (which updates FWatchSlots once, after every
    // live thread has been touched, so a partial failure never has to guess
    // which threads to unwind).
    function  ArmWatchRegistersOnThread(TID: DWORD; Slot: Integer; Address: UInt64;
                SizeBytes: Integer; WriteOnly: Boolean; out Reason: string): Boolean;
    function  DisarmWatchRegistersOnThread(TID: DWORD; Slot: Integer): Boolean;
    // Clears Slot on every thread this debugger currently knows about. Used by
    // ClearDataWatchpoint and by the clean-detach path in Terminate.
    procedure ClearWatchSlotOnAllThreads(Slot: Integer);
    procedure SetTrapFlag(TID: DWORD; Enable: Boolean);
    procedure SetRIP(TID: DWORD; NewRIP: UInt64);
    function  CurrentRIP(TID: DWORD): UInt64;
    function  CurrentRSP(TID: DWORD): UInt64;
    // Executes one ckSetDataBreakpoints spec: SetDataWatchpoint / ClearDataWatchpoint,
    // result stashed in FLastDataBp*.
    procedure DoDataBreakpointCommand(const Spec: TDataBpArmSpec);
    // Mirrors DrainBreakpointCommands: dequeues everything, executes the
    // (single) queued ckSetDataBreakpoints command immediately, re-enqueues
    // every other kind untouched. Called right after PostCommand so
    // ApplyDataBreakpointCommand can hand the caller a REAL outcome.
    function  DrainDataBreakpointCommand(out Slot: Integer;
                out RefusalReason: string): Boolean;
  protected
    // Where the current frame will return to. Drives step-over's run-to-return
    // and step-out, so a wrong answer plants a one-shot breakpoint at an address
    // that is never executed and the step simply never completes.
    //
    // The base implementation unwinds one frame with StackWalk64, which needs
    // dbghelp to know the module. A 32-bit target overrides it: there the code
    // from the program counter to the routine's `ret` names the slot, as for
    // the call stack, and no unwind information exists to ask for.
    function  CallerReturnAddress(TID: DWORD): UInt64; virtual;
    // True when VA lies inside a module dbghelp knows about and is executable --
    // i.e. it is plausibly a return address rather than a leaf-convention guess
    // read out of an uninitialised stack slot.
    function  IsPlausibleReturnAddress(VA: UInt64): Boolean;
    // One TARGET pointer at Addr. The width follows the DEBUGGEE, not the
    // adapter: reading 8 bytes on a 32-bit target splices the neighbouring
    // value into the high half and produces an address that points nowhere.
    // Protected because the x86 stack walk chains through target pointers.
    function  ReadTargetPointer(Addr: UInt64; out V: UInt64): Boolean;
  private
    procedure EnsureSymInitialized;
    procedure RegisterModuleWithDbgHelp(const Path: string; Base, ImageSize: UInt64);
    function  ReadImageSizeOf(Base: UInt64): UInt64;
    function  AddressInLoadedModule(VA: UInt64): Boolean;
    procedure PlantStepBp(VA: UInt64);
    // A transient step breakpoint fired for someone ELSE -- a deeper recursive
    // incarnation returning to the very same address, or another thread. It has
    // to stay armed, but the trapped thread is parked ON it with the original
    // byte already restored, so planting the INT3 straight back would trap on it
    // again the instant the thread resumes, forever. Same dance a persistent
    // breakpoint hit uses: leave it unplanted, single-step the thread off it,
    // re-plant on that trap and keep running.
    procedure RearmStepBpAfterForeignHit(BpVA: UInt64; Tid: DWORD);
    procedure ClearStepBps;
    procedure PlantInFuncStepBps;
    function  RvaInStepFunc(Rva: UInt64): Boolean;
    function  StepOverAtNewLine(Rva: UInt64): Boolean;
    procedure HandleSmOverStep(Tid: DWORD; PcVA: UInt64);
    // --- instruction granularity (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 1) ---
    // The decoder, built on first use. Nil only when the process does not exist
    // yet; an UNAVAILABLE backend is still a live instance whose Available is
    // False, so the refusal can quote its StatusText.
    function  InstructionDisassembler: IDisassembler;
    // Decides one instruction step without mutating anything the debuggee can
    // observe. Runs on the REQUESTING thread (see TInstrStepPlan).
    function  BuildInstructionStepPlan(Kind: TInstructionStepKind; Tid: DWORD;
                out Plan: TInstrStepPlan; out RefusalReason: string): Boolean;
    // Executes an already-decided plan. Runs on the Run thread.
    procedure DoStepInstruction(const Cmd: TCommand);
    // True when a stop at BpVA on Tid is THIS instruction step's landing rather
    // than a deeper recursive incarnation reaching the same address, or another
    // thread's business.
    function  InstrStepLandedAt(BpVA: UInt64; Tid: DWORD): Boolean;
    procedure EndInstructionStep;
    // --- step at a first-chance exception stop -------------------------------
    // Executes an already-decided plan. Runs on the Run thread, and is the ONE
    // place that releases the pending event with DBG_EXCEPTION_NOT_HANDLED for a
    // step -- delivering the exception is the whole mechanism.
    procedure DoStepToHandler(const Cmd: TCommand);
    // True when BpVA is one of the handler blocks the in-flight step is waiting
    // on, whichever thread reached it.
    function  ExcStepBlock(BpVA: UInt64): Boolean;
    // True when a hit at BpVA on Tid is THIS step's landing.
    function  ExcStepLandedAt(BpVA: UInt64; Tid: DWORD): Boolean;
    procedure EndExceptionStep;
    procedure ApplyAllBreakpoints;
    // Source breakpoints registered before the image could be read: their
    // address is decided again from their line record, now that the entry's
    // code says whether its record is a `begin` or a first statement.
    procedure RebindSourceBreakpointsOfTheStartup;
    // A source record of the same file and line at the same address, among
    // the records before Index.
    function  SourceRecordExistsBefore(Index: Integer; const BP: TBreakpointRec): Boolean;
    // Moves a breakpoint that landed on a routine's ENTRY (a `begin` line) to
    // the first address of its body, where the parameters are actually spilled.
    function  BreakpointBodyRva(Rva: UInt64): UInt64;
    // What the line record at a routine's entry is: the routine's `begin` (the
    // code there is a preamble), its first statement, or unknown (the code
    // cannot be read yet). FuncStartRva is the routine's entry.
    function  EntryRecordKind(FuncStartRva: UInt64): TEntryRecordKind;
    procedure ClearBreakpointsByFile(const SourceFile: string);
    procedure UnpatchBpAtRip(Tid: DWORD = 0; ContinueStatus: DWORD = DBG_CONTINUE);
    // Freeze every thread except StepTid for the duration of a step; thaw them
    // at the next reported stop. Idempotent-safe (never stacks two freezes).
    procedure FreezeThreadsForStep(StepTid: DWORD);
    // Resumes the frozen threads but keeps the step targeted at FStepTid: the
    // step is still in flight, only its isolation is given up.
    procedure ResumeStepFrozenThreads(const Why: string);
    // Run while a frozen step is quiet: releases the isolation when the
    // stepping thread is found waiting on a frozen thread (Wait Chain
    // Traversal) or has waited, CPU-idle, for FStepIsolationReleaseMs.
    procedure CheckStepIsolation;
    // Wait Chain Traversal on the stepping thread: True when its chain ends on
    // a thread this step froze, with a description of the lock and the thread.
    // Consumes the helper thread's last answer (True + Description when the
    // chain ended on a frozen thread) and, when it is idle, asks for the next one.
    function  StepThreadBlockedOnFrozenThread(out Description: string): Boolean;
    function  ThreadCpuTime100ns(Tid: DWORD): UInt64;
    procedure ReleaseStepIsolation(const Why: string);
    // A step breakpoint reached by a thread the step does not target.
    function  StepTargetHitByOtherThread(Tid: DWORD): Boolean;
    procedure ThawStepFrozenThreads;
    // The TTypeInfo of a class, from its VMT.
    function TryReadTypeInfoOfVmt(VmtAddr: UInt64; out TypeInfoAddr: UInt64): Boolean;
    function  ReadDelphiExceptionClass(ObjAddr: UInt64): string;
    function  ReadDelphiExceptionClassChain(ObjAddr: UInt64): TArray<string>;
    function  ReadDelphiExceptionMessage(ObjAddr: UInt64): string;
    function  ReadRemoteAnsiString(VA: UInt64; MaxLen: Integer): string;
    procedure CaptureAnnouncedThreadName(const Ev: TDebugEvent);
    function  RaiseSiteLocation(out UnitName: string; out Line: Integer): Boolean;
    function  FormatCallStackText: string;
    procedure ReportLoggedException(const Ev: TDebugEvent; Action: TExceptionAction;
      const ExcClass, ExcMessage: string; HasRaiseSite: Boolean;
      const RaiseUnit: string; RaiseLine: Integer);
    procedure ProcessCommandQueue;
    function  ExecuteCommand(const Cmd: TCommand): Boolean;
    // Synthetic-call leftovers: the managed results RetainCallResult recorded
    // and the strings AllocateRemoteString built, all released together just
    // before the debuggee runs again (ReleaseSyntheticCallLeftovers), or simply
    // forgotten when the process is gone (DiscardSyntheticCallLeftovers).
    function  ModuleBaseContaining(VA: UInt64): UInt64;
    function  TryResolveFinalizer(Kind: TCallResultKind; CalleeVA: UInt64;
                out FnVA: UInt64): Boolean;
    procedure FinalizeCallResult(const Item: TRetainedCallResult);
    function  AllocateFromStringArena(Size: NativeUInt): UInt64;
    procedure FreeStringArenas;
    procedure ReleaseSyntheticCallLeftovers;
    procedure DiscardSyntheticCallLeftovers;
    procedure DrainBreakpointCommands;
    procedure DoSetBreakpoints(const Spec: TBpSpec);
    // Address-breakpoint counterparts of ClearBreakpointsByFile/DoSetBreakpoints.
    // Identity is (Kind=bkAddress, ModuleName), not SourceFile -- see TAddrBpSpec.
    procedure ClearAddressBreakpointsByModule(const ModuleName: string);
    procedure DoSetAddressBreakpoints(const Spec: TAddrBpSpec);
    procedure HandleCreateProcess(const Ev: TDebugEvent);
    procedure WarnIfUnsupportedTargetArchitecture;
    procedure HandleCreateThread(const Ev: TDebugEvent);
    procedure HandleExitThread(const Ev: TDebugEvent);
    procedure HandleExitProcess(const Ev: TDebugEvent);
    procedure DrainUntilExit(TimeoutMs: Cardinal);
    procedure CloseTargetHandles;
    procedure LaunchWithCapturedStdio(const CommandLine, WorkingDir: string);
    procedure DrainDebuggeeStdio;
    procedure EmitDebuggeeStdio(const Bytes: TBytes; Final: Boolean);
    procedure FinishDebuggeeStdio;
    procedure ReleaseDebuggeeStdio;
    procedure ReportProgramOutput(const Text: string);
    procedure ReleaseHeldProgramOutput;
    function  ReadDebugStringText(const Ev: TDebugEvent): string;
    procedure HandleOutputDbgString(const Ev: TDebugEvent);
    procedure HandleException(const Ev: TDebugEvent; out ContinueStatus: DWORD);
    procedure HandleLoadDll(const Ev: TDebugEvent);
    procedure HandleUnloadDll(const Ev: TDebugEvent);
    // Name and path of the module of a load event, from the event's file
    // handle, which is closed here.
    procedure TakeLoadedModulePath(const Ev: TDebugEvent; out Name, Path: string);
    // Everything a load does, by base: HandleLoadDll, and the loads a
    // synthetic call's pump saw (LoadedBefore True for those whose call
    // returned: the module's entry point has run).
    procedure NoteLoadedModule(Base: UInt64; const Name, Path: string; LoadedBefore: Boolean);
    // Everything an unload does, by base: HandleUnloadDll, and the unloads a
    // synthetic call's pump saw.
    procedure ForgetUnloadedModule(Base: UInt64);
    // A load or unload event read by the pump of a synthetic call: queued.
    procedure NoteModuleEventSeenInCall(const Ev: TDebugEvent);
    // The queued events, in order, at the next turn of the main loop.
    procedure DeliverModuleEventsSeenInCalls;
    // One turn of the main loop: the queued commands, then at most one debug
    // event. ProcessOneEvent is this with the guard that continues an event
    // whose handling raised.
    procedure ProcessCommandsAndOneEvent;
    procedure ReportStopped(Reason: TStopReason; VA: UInt64);
    // Thread whose pending event must be released to resume (see FStopEventTid).
    function  ResumeTid: DWORD;
    // Pick a real user thread to REPORT for a pause instead of the injected one.
    function  PickPauseReportTid(EventThread: DWORD): DWORD;
    // Release the current stop's pending debug event (on ResumeTid) and clear the
    // pause override so the next stop reports normally.
    procedure ReleasePendingEvent(Status: DWORD);
  public
    constructor Create(ADebugInfo: TDebugInfoSet; PreferredBase: UInt64);
    destructor  Destroy; override;
    // Called from debug thread
    procedure Launch(const CommandLine, WorkingDir: string; StopAtEntry, CaptureStdio: Boolean);
    procedure Attach(ProcessId: Cardinal; KillOnDetach: Boolean);
    /// <summary>IAttachStopTarget: whether the break that ends an attach is
    /// reported as a stop. To be called before <c>Attach</c>.</summary>
    procedure SetStopAfterAttach(Value: Boolean);
    procedure SetExceptionFilters(Filters: TExceptionFilters);
    procedure SetStepIsolation(ReleaseMs: Integer);
    procedure SetStepIsolationAutoRelease(Enabled: Boolean; ReleaseMs: Integer = 0);
    function  GetStepIsolationState: TStepIsolationState;
    // The wait-state threshold in force right now: 0 when the detector is off.
    function  EffectiveStepReleaseMs: Integer;
    procedure SetDelphiClassFilter(const ClassNames: string);
    procedure ProcessOneEvent; // returns immediately if no event in 10ms
    /// <summary>IEventLoopStats: breakpoint traps that arrived after their
    /// breakpoint had been removed and were rewound.</summary>
    function  LateBreakpointTraps: Integer;
    /// <summary>IEventLoopStats: debug events the loop continued itself
    /// because their handler raised before continuing them.</summary>
    function  EventsContinuedAfterAFailedHandler: Integer;
    /// <summary>IBreakpointHoldTarget: turns the hold of the other threads on
    /// or off.</summary>
    procedure SetBreakpointThreadHold(Enabled: Boolean);
    /// <summary>IBreakpointHoldTarget: whether the hold is on.</summary>
    function  BreakpointThreadHold: Boolean;
    /// <summary>IBreakpointHoldTarget: releases by the hold's watchdog.</summary>
    function  HoldWatchdogReleases: Integer;
    /// <summary>IBreakpointHoldTarget: re-arms completed because their thread
    /// had left the instruction unseen.</summary>
    function  StaleRearmOwnersCompleted: Integer;
    /// <summary>IBreakpointHoldTarget: owners found past their instruction
    /// with the single step still to come, and kept.</summary>
    function  RearmStepsFoundOnTheirWay: Integer;
    /// <summary>IBreakpointHoldTarget: owners found suspended by another
    /// party.</summary>
    function  RearmOwnersFoundSuspended: Integer;
    /// <summary>IBreakpointHoldTarget: runs past a <c>rep</c> that ended inside
    /// a call the debugger made.</summary>
    function  RunPastsFinishedInCalls: Integer;
    /// <summary>Test seams, all False in production. Process-wide; a test sets
    /// one and clears it in a <c>finally</c>. <c>IgnoreSuspendCount</c>: the
    /// hold does not see that another party keeps an owner suspended (only its
    /// watchdog can help). <c>LeaveRunEndsInCalls</c>: the pump of a call skips
    /// the end of a run past a <c>rep</c> as any planted breakpoint, as it
    /// did before it finished such runs.</summary>
    class var RearmHoldSeamsForTests: TRearmHoldSeams;
    /// <summary>Test seam, False in production: no step waits for symbols, and
    /// a landing in a module whose symbols are on their way is judged with what
    /// is there, as it was before steps waited. Process-wide; a test sets it and
    /// clears it in a <c>finally</c>.</summary>
    class var SymbolWaitOffForTests: Boolean;
    /// <summary>Test seam, nil in production: called by <c>ProcessOneEvent</c>
    /// and by the pump of a synthetic call with every debug event they read,
    /// inside the guarded dispatch and before the event's handling.
    /// Process-wide; a test sets it, and clears it in a <c>finally</c>.</summary>
    class var DebugEventHookForTests: TDebugEventHookForTests;
    property  Running:   Boolean read FRunning;
    // Thread-safe: called from stdin reader thread
    procedure PostCommand(const Cmd: TCommand);
    // Instruction-granularity stepping (IDebugTarget; see its declaration for
    // the contract). Decides and refuses synchronously on the CALLING thread,
    // then posts the decided plan for the Run thread to execute.
    function  StepInstruction(Kind: TInstructionStepKind; ThreadId: DWORD;
                out RefusalReason: string): Boolean;
    // Stepping at a first-chance exception stop (IDebugTarget; see its
    // declaration for the contract). Same split as StepInstruction: decided and
    // refused synchronously here, executed on the Run thread.
    function  StoppedOnUndeliveredException: Boolean;
    function  StepToExceptionHandler(ThreadId: DWORD;
                out RefusalReason: string): Boolean;
    // Why the last step abandoned itself, or '' when the last step completed
    // normally. Read by the host so a stop that a step did not reach can say so.
    function  LastStepNote: string;
    procedure SetInstructionDisassembler(const Disasm: IDisassembler);
    // Thread enumeration (IDebugTarget).
    function  GetThreadIds: TArray<DWORD>;
    function  GetThreadName(TID: DWORD): string;
    function  GetStoppedThreadId: DWORD;
    // Called from debug thread after stop
    function  GetStackFrames: TArray<TStackFrame>; overload;
    function  GetStackFrames(TID: DWORD): TArray<TStackFrame>; overload;
    function  RawStackCandidates(TID: DWORD;
                MaxItems: Integer = 0): TArray<TRawStackCandidate>;
    function  GetRawStackFrames(TID: DWORD;
                MaxItems: Integer = 0): TArray<TStackFrame>;
    function  ResymbolicateFrames(
                const Frames: TArray<TStackFrame>): TArray<TStackFrame>;
    procedure SymbolicateAddress(VA: UInt64; AtReturnAddress: Boolean;
                var Frame: TStackFrame);
    function  GetSourceLocation(out SourceFile: string; out Line: Integer): Boolean;
    function  GetLocalValues: TArray<TLocalValue>;
    function  GetLocalValuesForFrame(FrameRBP, FuncEntryVA: UInt64;
                const FuncName: string;
                FramePcRva: UInt64 = 0): TArray<TLocalValue>;
    // Select / clear the active call-stack frame for locals + evaluate.
    procedure SetActiveFrame(FrameRBP, FuncEntryVA: UInt64; const FuncName: string;
                FramePC: UInt64 = 0);
    procedure ClearActiveFrame;
    // ARCH: this is a Win64-ABI question. x86 has NO analogue -- Delphi's
    // 32-bit register convention passes the first three parameters in
    // EAX/EDX/ECX with no stack home at all, spills them to NEGATIVE EBP
    // offsets, and orders stack parameters in reverse. Measured in Phase 0:
    // Self is provably not at EBP+8. The x86 implementation must answer from
    // debug-info symbol offsets or refuse, never from a positional formula.
    function  CurrentFrameParamHomeAddr(ParamIndex: Integer): UInt64; virtual;
    function  ReadParamAtHomeSlot(ParamIndex: Integer; const Param: TMethodParam; out Value: TLocalValue): Boolean;
    function  GetRegisters: TRegisterSnapshot;
    // Look up a symbol name (local or global) and return a TLocalValue for it.
    // Returns False if no such symbol is in scope.
    function  EvaluateName(const Name: string; out Value: TLocalValue): Boolean;
    // Local-only / global-only variants used by ExprEval to enforce the
    // local -> Self.<name> -> global resolution priority.
    function  EvaluateLocalName(const Name: string; out Value: TLocalValue): Boolean;
    function  EvaluateGlobalName(const Name: string; out Value: TLocalValue): Boolean;
    function  EvaluateUnitGlobal(const UnitName, Name: string; MayAbbreviate: Boolean; out Value: TLocalValue;
                out Refusal: string): Boolean;
    function  UnitGlobalsMatching(const UnitName, Name: string; MayAbbreviate: Boolean): TArray<TUnitGlobal>;
    function  ModuleFileAt(VA: UInt64): string;
    function  NarrowedToStoppedModule(const Globals: TArray<TUnitGlobal>): TArray<TUnitGlobal>;
    procedure ReadGlobalValue(Rva: UInt64; var Value: TLocalValue);
    function  ReadProcessMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    function  IsRangeReadable(VA, Size: UInt64): Boolean;
    function  ReadCodeMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): NativeUInt;
    function  WriteMemoryAt(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    function  WriteMemoryPartial(VA: UInt64; Buf: Pointer; Size: NativeUInt): NativeUInt;
    // Writes a named register by ROLE name (RIP/RSP/RBP/RAX..RDI/R8..R15/
    // EFlags -- the same vocabulary GetRegisters reports). VIRTUAL for the
    // same reason the thread-context funnel above is: a 32-bit target needs
    // Wow64Get/SetThreadContext and has no R8..R15 at all. This base
    // implementation is the native x64 answer; the WOW64 override lives in
    // WinDebuggerX86.pas.
    function  SetRegisterByName(const Name: string; Value: UInt64): Boolean; virtual;
    // Sets a Delphi string variable in the debuggee. Allocates a new
    // immortal-literal buffer (refcount = -1) for the new value, then
    // hijacks the stopped thread to call System.@UStrAsg / @LStrAsg so the
    // old string's refcount is properly decremented (and freed by the RTL
    // if it drops to zero). The new buffer survives until process exit,
    // which mirrors how Delphi treats string literals.
    function  SetStringVariable(VarAddr: UInt64; const Text, TypeHint: string): Boolean;
    // Enum/set type metadata from RSM TypeInfo records.
    function  LookupEnumInfo(const TypeName: string; out Info: TRsmEnumInfo): Boolean;
    // RVA (from MAP file) to actual virtual address in the running process.
    function  RvaToVA(Rva: UInt64): UInt64;
    function  VAToRva(VA: UInt64): UInt64;
    // Memory layout of the debuggee's address space. Fixed at 64-bit here; the
    // x86 implementation reports its own, and callers decoding target
    // structures must consult this rather than SizeOf(Pointer).
    function  TargetLayout: TTargetLayout; virtual;
    // Sets RIP of the currently stopped thread. Returns False if not stopped.
    function  SetInstructionPointer(VA: UInt64): Boolean;
    // Hardware watchpoints. See IDebugTarget for what this increment does and
    // does not cover.
    function  ArmHardwareWatchpoint(TID: DWORD; Slot: Integer; Address: UInt64;
                SizeBytes: Integer; WriteOnly: Boolean): Boolean;
    function  DisarmHardwareWatchpoint(TID: DWORD; Slot: Integer): Boolean;
    function  HardwareWatchpointHitCount: Integer;
    function  LastHardwareWatchpointHit: TWatchpointHit;
    // Process-wide allocator (increment 3): picks a free slot, arms it on every
    // thread live now, and keeps it armed on every thread that appears afterwards
    // (HandleCreateThread) until ClearDataWatchpoint or detach. Exhaustion is
    // refused explicitly, naming what already holds all four slots -- never
    // silently drops the fifth. This is what a real feature surface calls; the
    // raw per-thread pair above stays for direct single-thread control.
    function  SetDataWatchpoint(Address: UInt64; SizeBytes: Integer; WriteOnly: Boolean;
                const OwnerDescription: string; out Slot: Integer;
                out RefusalReason: string): Boolean;
    function  ClearDataWatchpoint(Slot: Integer): Boolean;
    function  ApplyDataBreakpointCommand(const Spec: TDataBpArmSpec;
                out Slot: Integer; out RefusalReason: string): Boolean;
    // Resolves a fully-qualified symbol name (e.g. `TWidget.GetScore`) to its
    // run-time VA via the loaded MAP/RSM data. Returns False when no match.
    function  TryResolveSymbolVA(const Name: string; out VA: UInt64): Boolean;
    function  AddressIsExecutable(VA: UInt64): Boolean;
    // True while a synthetic remote call (RunMethodCall) is pumping. Lets the
    // stdin thread decide whether an incoming control command should abort it.
    function  RemoteCallInFlight: Boolean;
    // Requests the in-flight synthetic call (if any) to abort at the next pump
    // iteration. Thread-safe; a no-op when no call is running.
    procedure RequestAbortRemoteCall;
    procedure BeginAutoCallWindow(TotalMs: Cardinal);
    procedure EndAutoCallWindow;
    function  AutoCallWindowExhausted: Boolean;
    function  TryResolveClassRef(const ClassName: string; out VA: UInt64): Boolean;
    function  CurrentScopeClassName: string;
    function  TryResolveConstValue(const Name: string;
                out Value: Int64; out TypeHint: string): Boolean;
    // Returns the VA of a reusable, zeroed scratch slot in the debuggee
    // suitable for holding the hidden var-out result of a managed getter.
    // Allocates the backing page on first use. Returns 0 on failure.
    function  GetRemoteScratchSlot(MinSize: NativeUInt): UInt64;
    // Allocates a real Delphi string in the debuggee (header + payload +
    // null terminator) and returns its char-buffer pointer. Used when
    // marshalling string literals as arguments to a method call.
    function  AllocateRemoteString(const Text, TypeHint: string;
                out Ptr: UInt64): Boolean;
    procedure RetainCallResult(CalleeVA: UInt64; Kind: TCallResultKind; SlotVA: UInt64);
    // Generic method-call invoker. Callers supply POSITIONAL arguments; this
    // x64 implementation dispatches them to RCX/RDX/R8/R9 (or XMM0..3 for
    // floats, by position) and to the stack for args 5+, then captures RAX and
    // the low qword of XMM0. Which registers those are is this implementation's
    // business, which is why the parameters are not named after them.
    function  RunMethodCall(FuncVA: UInt64;
                const ArgValues: array of UInt64;
                const ArgKinds:  array of TSyntheticArgKind;
                out IntResult, FloatResultLow: UInt64): Boolean;
    function  LastSyntheticCallError: string;
    // Invokes a function in the debuggee, capturing the return value (RAX).
    // Public surface for the expression evaluator's method-backed property
    // getters. Arguments are positional; trailing ones may be 0 for unary
    // callees (Self only).
    function  RunRemoteCallEx(FuncVA: UInt64;
                Arg0, Arg1, Arg2, Arg3: UInt64;
                out IntResult, FloatResultLow: UInt64): Boolean;
  private
    function  RunRemoteCall(FuncVA: UInt64; Arg0, Arg1: UInt64): Boolean;
  protected
    // The only calling-convention-aware halves of the synthetic-call
    // machinery. The event pump between them is architecture neutral and stays
    // shared; a 32-bit target replaces exactly these two.
    function  PrepareSyntheticCall(TH: THandle; FuncVA: UInt64;
                const ArgValues: array of UInt64;
                const ArgKinds:  array of TSyntheticArgKind;
                const SavedCtx: TContext): Boolean; virtual;
    function  ReadSyntheticCallResult(TH: THandle;
                out IntResult, FloatResultLow: UInt64): Boolean; virtual;
  public
    /// <summary>See IDebugTarget.SetKillOnDetach.</summary>
    procedure SetKillOnDetach(Kill: Boolean);
    procedure Terminate;
    // IDebugTarget event accessors. Method-style getter/setter pairs are
    // required by the interface; the field-backed property is kept for
    // intra-class readability.
    function  GetOnStopped:     TOnStopped;     procedure SetOnStopped(const V: TOnStopped);
    function  GetOnExited:      TOnExited;      procedure SetOnExited(const V: TOnExited);
    function  GetOnOutput:      TOnOutput;      procedure SetOnOutput(const V: TOnOutput);
    function  GetOnNotice:      TOnOutput;      procedure SetOnNotice(const V: TOnOutput);
    function  GetOnDllLoaded:   TOnDllLoaded;   procedure SetOnDllLoaded(const V: TOnDllLoaded);
    function  GetOnDllUnloaded: TOnDllUnloaded; procedure SetOnDllUnloaded(const V: TOnDllUnloaded);
    function  GetOnBpHit:       TOnBpHit;       procedure SetOnBpHit(const V: TOnBpHit);
    // IBreakpointPlacement.
    procedure SetSourcePlantAdvice(const Judge: TOnJudgePlant; const Copies: TOnPlantCopies;
                const Relocated: TOnModuleRelocated);
    function  SourceBreakpointAddresses(const SourceFile: string; Line: Integer): TArray<UInt64>;
    // ISymbolWaitTarget.
    procedure SetSymbolWaitAdvice(const Pending: TOnLineSymbolsPending; const Changed: TOnSymbolWaitChanged);
    function  SymbolWait: TSymbolWaitState;
    // ICodePatchTarget (CodePatchMap.pas; see the interface for the contracts).
    // All of it runs on the thread that pumps the debug events.
    /// <summary>ICodePatchTarget: writes a one-shot probe on each address of a
    /// request, in runs; refused as a whole without a process, without a
    /// module at the base, under another result key, and for an attach with
    /// killOnDetach false unless the request accepts the risk.</summary>
    function  ArmOneShotProbes(const Request: TCodePatchArmRequest;
                out Outcome: TCodePatchArmOutcome; out Refusal: string): Boolean;
    /// <summary>ICodePatchTarget: takes the armed probes of a module away (0:
    /// every module), comparing each byte first; bytes a breakpoint holds stay.</summary>
    function  DisarmProbes(ModuleBase: UInt64): TCodePatchDisarmOutcome;
    /// <summary>ICodePatchTarget: module-relative addresses recorded as hit
    /// under a result key, in this and earlier mappings.</summary>
    function  ProbeHits(const ResultKey: string): TArray<Cardinal>;
    /// <summary>ICodePatchTarget: module-relative addresses armed now.</summary>
    function  ArmedProbes(ModuleBase: UInt64): TArray<Cardinal>;
    /// <summary>ICodePatchTarget: whether the mapping at an address has been
    /// armed and is still there.</summary>
    function  ModuleIsArmed(ModuleBase: UInt64): Boolean;
    /// <summary>ICodePatchTarget: forgets every recorded hit.</summary>
    procedure ClearProbeHits;
    /// <summary>ICodePatchTarget: forgets every recorded hit and writes the
    /// probes that had fired back (threads held unless stopped).</summary>
    function  RearmFiredProbes: Integer;
    /// <summary>ICodePatchTarget: from now on a probe that is hit is taken
    /// away without being recorded.</summary>
    procedure PauseProbes;
    /// <summary>ICodePatchTarget: ends a pause; with <c>Rearm</c> the probes
    /// hit meanwhile are written back (threads held unless stopped).</summary>
    function  ResumeProbes(Rearm: Boolean): Integer;
    /// <summary>ICodePatchTarget: whether probe hits are being ignored.</summary>
    function  ProbesPaused: Boolean;
    /// <summary>ICodePatchTarget: module-relative addresses whose probe was
    /// hit during a pause and waits to be written back.</summary>
    function  ParkedProbes(ModuleBase: UInt64): TArray<Cardinal>;
    /// <summary>ICodePatchTarget: the map's counters.</summary>
    function  CodePatchStats: TCodePatchStats;
    // ICountingPatchTarget (CountingProbeForms.pas; see the interface for the
    // contracts).
    /// <summary>ICountingPatchTarget: installs a counting probe for each plan
    /// of a request.</summary>
    function  ArmCountingProbes(const Request: TCountingArmRequest; out Outcome: TCountingArmOutcome;
                out Refusal: string): Boolean;
    /// <summary>ICountingPatchTarget: takes the counting probes of a module
    /// away (0: every module).</summary>
    function  DisarmCountingProbes(ModuleBase: UInt64): TCountingDisarmOutcome;
    /// <summary>ICountingPatchTarget: the counts kept under a result key.</summary>
    function  CountingProbeCounts(const ResultKey: string): TArray<TCountingProbeCount>;
    /// <summary>ICountingPatchTarget: the counting sites of a module.</summary>
    function  CountingProbeSites(ModuleBase: UInt64): TArray<TCountingSiteInfo>;
    /// <summary>ICountingPatchTarget: a trampoline address, or one inside the
    /// bytes a patch wrote, as the program's address.</summary>
    function  MapPatchedAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer): Boolean;
    /// <summary>ICountingPatchTarget: counters.</summary>
    function  CountingPatchStats: TCountingPatchStats;
    // ITimingPatchTarget (TimingProbeForms.pas; see the interface for the
    // contracts).
    /// <summary>ITimingPatchTarget: loads the timing runtime and attaches it to
    /// an arena.</summary>
    function  LoadTimingRuntime(const DllPath: string; const Dims: TTimingArenaDims;
                out State: TTimingRuntimeState; out Refusal: string): Boolean;
    /// <summary>ITimingPatchTarget: the runtime of the process.</summary>
    function  TimingRuntimeState: TTimingRuntimeState;
    /// <summary>ITimingPatchTarget: installs timing sites in a module.</summary>
    function  ArmTimingSites(const Request: TTimingArmRequest; out Outcome: TCountingArmOutcome;
                out Refusal: string): Boolean;
    /// <summary>ITimingPatchTarget: takes timing sites away (0: every module).</summary>
    function  DisarmTimingSites(ModuleBase: UInt64): TCountingDisarmOutcome;
    /// <summary>ITimingPatchTarget: reads bytes of the arena.</summary>
    function  ReadTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>ITimingPatchTarget: writes bytes of the arena.</summary>
    function  WriteTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>ITimingPatchTarget: True for a 64-bit target.</summary>
    function  TimingTargetIs64Bit: Boolean;
    // IStackSampleTarget (SampleWalk.pas). All of it runs on the thread that
    // pumps the debug events; the handles it returns can be used elsewhere.
    /// <summary>IStackSampleTarget: the process handle, 0 without a live
    /// process.</summary>
    function  SampleProcessHandle: THandle;
    /// <summary>IStackSampleTarget: True for an x64 target.</summary>
    function  SampleTargetIs64Bit: Boolean;
    /// <summary>IStackSampleTarget: the modules mapped now, the main image
    /// first.</summary>
    function  SampleModules: TArray<TSampleModuleInfo>;
    /// <summary>IStackSampleTarget: the threads known now.</summary>
    function  SampleThreads: TArray<TSampleThreadRef>;
    /// <summary>IStackSampleTarget: the program's bytes at an address, without
    /// planted breakpoints and armed code patches.</summary>
    function  ReadProgramBytes(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>IStackSampleTarget: maps a sampled program counter and stack
    /// pointer out of a trampoline (MapOutOfTrampoline). Any thread.</summary>
    function  SamplePcMapper: TSamplePcMapper;
    /// <summary>IStackSampleTarget: x86, the timing runtime's return thunk and
    /// the mapper of a slot that holds it to the program's return address
    /// (TimingShadow.TimingReplacedReturn). 0 and nil without the
    /// runtime.</summary>
    function  SampleReturnThunk(out Mapper: TSampleReturnMapper): UInt64;
    /// <summary>IStackSampleTarget: the engine's own walk (WalkRawFrames) of a
    /// thread that is not running, as raw addresses with the origin of each
    /// frame: the oracle of the sampling walkers.</summary>
    function  ReferenceWalk(Thread: THandle; MaxFrames: Integer; out Origins: TArray<string>): TArray<UInt64>;
    /// <summary>ISamplingSupport: sets or removes the sampler that is told
    /// about the engine's busy state and the threads. Pump thread.</summary>
    procedure SetSamplingListener(const Listener: ISamplingListener);
    /// <summary>ISamplingSupport: the program's bytes, from any thread, while a
    /// listener is set.</summary>
    function  ReadProgramBytesAnyThread(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>ISamplingSupport: whether the engine makes the program stand
    /// still now. Pump thread.</summary>
    function  SamplingEngineBusy: Boolean;
    /// <summary>ISamplingSupport: the export at or below an address
    /// (ExportedSymbolAt). Pump thread.</summary>
    function  ExportedRoutineAt(VA: UInt64; out Name: string; out EntryVA: UInt64): Boolean;
    function  GetOnExceptionLogged: TOnExceptionLogged; procedure SetOnExceptionLogged(const V: TOnExceptionLogged);
    // Method-style accessors for the read-only properties -- needed for
    // IDebugTarget. Declared as functions; the field-backed property
    // declarations below let the rest of TWinDebugger keep using
    // `Self.ProcessHandle` etc.
    function  ProcessHandle:     THandle;
    function  ImageBase:         UInt64;
    function  HasExited:         Boolean;
    function  LastExceptionDesc: string;
    function  LastExceptionClass:   string;
    function  LastExceptionIsDelphiRaise: Boolean;
    function  LastExceptionMessage: string;
    function  CurrentExceptionObject: UInt64;
    function  TryGetThreadLastError(TID: DWORD; out LastError, LastStatus: DWORD;
                out Reason: string): Boolean;
    function  TryGetHandlerException(out Kind: TExcHandlerBlockKind;
                out ObjVA: UInt64; out Reason: string): Boolean;
    // The VA of a routine a module MAPPED IN THE DEBUGGEE exports by name.
    //
    // Needed because an application split into runtime packages keeps its RTL
    // in `rtl<version>.bpl`, which ships without debug information: no symbol
    // reader can name a single routine in it. The export directory can, and it
    // is read out of the mapped image, so relocation is already applied.
    // Delphi packages export every routine under its mangled name --
    // `_ZN6System12ExceptObjectEv` on x64, `@System@ExceptObject$qqrv` on x86.
    function  TryResolveExportedRoutine(ModBase: UInt64;
                const ExportName: AnsiString; out VA: UInt64): Boolean;
    procedure SetExceptionRules(const Rules: TArray<TExceptionRule>);
    property  OnStopped:      TOnStopped     read GetOnStopped     write SetOnStopped;
    property  OnExited:       TOnExited      read GetOnExited      write SetOnExited;
    property  OnOutput:       TOnOutput      read GetOnOutput      write SetOnOutput;
    property  OnNotice:       TOnOutput      read GetOnNotice      write SetOnNotice;
    property  OnDllLoaded:    TOnDllLoaded   read GetOnDllLoaded   write SetOnDllLoaded;
    property  OnDllUnloaded:  TOnDllUnloaded read GetOnDllUnloaded write SetOnDllUnloaded;
    property  OnBpHit:        TOnBpHit       read GetOnBpHit       write SetOnBpHit;
    property  OnExceptionLogged: TOnExceptionLogged read GetOnExceptionLogged write SetOnExceptionLogged;
  end;

// Removes locals that share a frame address with another local, because two
// distinct STACK locals in one frame cannot. Register-allocated locals are
// exempt. Exposed so the rule is testable without a live process.
function DropAddressCollisions(const Values: TArray<TLocalValue>;
  out Dropped: Integer): TArray<TLocalValue>;

type
  /// <summary>One store an x64 leaf routine makes of a register parameter into
  /// its home slot, among the first instructions of the routine
  /// (<c>mov [rsp+8], rcx</c>, <c>movsd [rsp+10h], xmm1</c>).</summary>
  TLeafHomeStore = record
    /// <summary>Displacement of the home slot from rsp at the entry: 8, 16, 24
    /// or 32. In debug-record terms the record offset is Slot + 8.</summary>
    Slot:    Integer;
    /// <summary>Address of the store instruction.</summary>
    StoreVA: UInt64;
    /// <summary>Address of the instruction after it: from here on the slot
    /// holds the parameter.</summary>
    NextVA:  UInt64;
    /// <summary>x64 number of the general register stored (1 rcx, 2 rdx,
    /// 8 r8, 9 r9); -1 when an xmm register is stored.</summary>
    GpRegister: Integer;
    /// <summary>Number of the xmm register stored (0..3); -1 for a general
    /// register.</summary>
    XmmRegister: Integer;
    /// <summary>Bytes stored: 1, 2, 4 or 8.</summary>
    Width:   Integer;
  end;

/// <summary>Decodes the stores of register parameters into their home slots
/// that an x64 leaf routine starts with (dcc64 without optimization), from the
/// routine's first bytes. The run ends at the first instruction that is not
/// such a store; only a store of the register the Win64 convention assigns to
/// that slot counts.</summary>
/// <param name="EntryVA">Address of the routine's first instruction, the one
/// at Code[0].</param>
/// <param name="Code">The routine's first bytes, as the program has them
/// (breakpoint bytes removed).</param>
/// <returns>The stores, in program order; empty when the routine starts with
/// anything else (an <c>asm</c> body, optimized code).</returns>
function DecodeLeafHomeStores(EntryVA: UInt64; const Code: TBytes): TArray<TLeafHomeStore>;

implementation

uses
  DelphiRtti,
  PeSymbolSupport,        // DelphiExportDisplayName, for frames named from exports
  System.StrUtils,        // ContainsText, for the language-handler name check
  System.Generics.Defaults,
  System.SyncObjs,        // TCriticalSection, for the wait-chain probe
  System.Math,            // Min, Max, for the search of memory near a module
  System.Diagnostics,     // TStopwatch, for the load of the timing runtime
  System.TypInfo,         // TTypeKind, for a leaf's parameter taken from its register
  DebugSessionTypes;      // DEFAULT_STEP_ISOLATION_RELEASE_MS

// ---- Wait Chain Traversal (advapi32, Vista+) --------------------------------
// Used to find out WHY a frozen step is not landing: the stepping thread's wait
// chain names the lock it is blocked on and the thread that owns it, and if
// that thread is one this step froze, the freeze is the deadlock.
const
  WCT_MAX_NODE_COUNT       = 16;
  WCT_OBJNAME_LENGTH       = 128;
  WCT_OUT_OF_PROC_FLAG     = $1;
  WCT_OUT_OF_PROC_CS_FLAG  = $4;
  // WCT_OBJECT_TYPE
  WctCriticalSectionType   = 1;
  WctSendMessageType       = 2;
  WctMutexType             = 3;
  WctAlpcType              = 4;
  WctComType               = 5;
  WctThreadWaitType        = 6;
  WctProcessWaitType       = 7;
  WctThreadType            = 8;
  WctComActivationType     = 9;
  WctUnknownType           = 10;
  WctSocketIoType          = 11;
  WctSmbIoType             = 12;
  // How often the stepping thread's wait chain is examined while a frozen
  // step is quiet. The call walks kernel objects and reads target memory, so
  // it is not free; four times a second is plenty to catch a deadlock early.
  STEP_ISOLATION_PROBE_MS  = 250;

type
  TWaitChainNodeInfo = record
    ObjectType:   DWORD;
    ObjectStatus: DWORD;
    case Integer of
      0: (ObjectName: array[0..WCT_OBJNAME_LENGTH - 1] of WideChar;
          Timeout:    Int64;
          Alertable:  BOOL);
      1: (ProcessId, ThreadId, WaitTime, ContextSwitches: DWORD);
  end;
  PWaitChainNodeInfo = ^TWaitChainNodeInfo;

{$IF SizeOf(TWaitChainNodeInfo) <> 280}
  {$MESSAGE ERROR 'TWaitChainNodeInfo must match WAITCHAIN_NODE_INFO (280 bytes)'}
{$IFEND}

function OpenThreadWaitChainSession(Flags: DWORD; Callback: Pointer): THandle; stdcall;
  external 'advapi32.dll' name 'OpenThreadWaitChainSession';
function GetThreadWaitChain(WctHandle: THandle; Context: NativeUInt; Flags: DWORD;
  ThreadId: DWORD; var NodeCount: DWORD; NodeInfoArray: PWaitChainNodeInfo;
  var IsCycle: BOOL): BOOL; stdcall; external 'advapi32.dll' name 'GetThreadWaitChain';
procedure CloseThreadWaitChainSession(WctHandle: THandle); stdcall;
  external 'advapi32.dll' name 'CloseThreadWaitChainSession';

type
  IWctProbeKeepAlive = interface
    ['{7E0B2C6A-8F1D-4B5E-9C3A-2D4F6E8A0B15}']
  end;

  TWctProbe = class(TInterfacedObject, IWctProbeKeepAlive)
  private
    FProcessId: DWORD;
    FLock:      TCriticalSection;
    FRequest:   THandle;
    FSession:   THandle;
    FStop:      Boolean;
    FFailed:    Boolean;
    FBusy:      Boolean;
    FTid:       DWORD;
    FFrozen:    TArray<DWORD>;
    FReady:     Boolean;
    FFound:     Boolean;
    FText:      string;
    procedure Examine;
  public
    constructor Create(AProcessId: DWORD);
    destructor Destroy; override;
    procedure StartThread(const Keep: IInterface);
    procedure Shutdown;
    // False when a probe is already in flight (or WCT is unavailable).
    function  Ask(Tid: DWORD; const Frozen: TArray<DWORD>): Boolean;
    // True once per answer; Found + Description say what the chain showed.
    function  TakeResult(out Found: Boolean; out Description: string): Boolean;
    function  Busy: Boolean;
  end;

function WctObjectTypeName(ObjectType: DWORD): string;
begin
  case ObjectType of
    WctCriticalSectionType: Result := 'a critical section';
    WctSendMessageType:     Result := 'a SendMessage';
    WctMutexType:           Result := 'a mutex';
    WctAlpcType:            Result := 'an ALPC port';
    WctComType,
    WctComActivationType:   Result := 'a COM call';
    WctThreadWaitType:      Result := 'a thread wait';
    WctProcessWaitType:     Result := 'a process wait';
    WctSocketIoType:        Result := 'socket I/O';
    WctSmbIoType:           Result := 'SMB I/O';
  else
    Result := 'an object';
  end;
end;


const
  // Shortest identifier that may be TAIL-MATCHED against unit-qualified global
  // names. Below this the match is a coincidence: a one- or two-character name
  // finds something in any large binary, and the found symbol is unrelated.
  // Three is the shortest length at which a Delphi global name carries enough
  // signal to be worth the risk; anything shorter must be written qualified.
  MIN_TAILMATCH_NAME_LEN = 3;

{ ntdll binding: the TEB address of a thread in another process }

type
  TThreadBasicInformation = record
    ExitStatus:     LongInt;
    TebBaseAddress: Pointer;
    ClientId: record
      UniqueProcess: THandle;
      UniqueThread:  THandle;
    end;
    AffinityMask:   ULONG_PTR;
    Priority:       LongInt;
    BasePriority:   LongInt;
  end;

const
  ThreadBasicInformation = 0;

function NtQueryInformationThread(ThreadHandle: THandle;
  ThreadInformationClass: DWORD; ThreadInformation: Pointer;
  ThreadInformationLength: ULONG; ReturnLength: PULONG): LongInt; stdcall;
  external 'ntdll.dll';

{ DbgHelp bindings for StackWalk64 }

type
  // Matches C ADDRESS64: Offset(8) + Segment(2) + 2-byte pad + Mode(4) = 16 bytes
  TDbgAddress64 = record
    Offset:  UInt64;
    Segment: Word;
    Mode:    DWORD;  // ADDRESS_MODE enum (AddrModeFlat = 3); Delphi inserts 2-byte pad before
  end;

  // One `.pdata` entry (IMAGE_RUNTIME_FUNCTION_ENTRY). Declared here rather
  // than beside its first user because two unrelated features decode it: the
  // prologue reader (frame size) and the exception-step planner (scope tables).
  PRuntimeFunctionEntry = ^TRuntimeFunctionEntry;
  TRuntimeFunctionEntry = packed record
    BeginAddress, EndAddress, UnwindInfoAddress: UInt32;
  end;

  // Matches C STACKFRAME64 (264 bytes on x64)
  TDbgStackFrame64 = record
    AddrPC:         TDbgAddress64;          // current instruction
    AddrReturn:     TDbgAddress64;          // return address
    AddrFrame:      TDbgAddress64;          // frame pointer
    AddrStack:      TDbgAddress64;          // stack pointer
    AddrBStore:     TDbgAddress64;          // backing store (IA-64 only)
    FuncTableEntry: Pointer;                // pointer to pdata/fpo or nil
    Params:         array[0..3] of UInt64;  // possible call arguments
    Far_:           BOOL;                   // WOW far call
    Virtual_:       BOOL;                   // virtual frame
    Reserved:       array[0..2] of UInt64;
    KdHelp:         array[0..111] of Byte;  // KDHELP64 (112 bytes)
  end;

const
  AddrModeFlat             = DWORD(3);
  IMAGE_FILE_MACHINE_AMD64 = DWORD($8664);
  IMAGE_FILE_MACHINE_UNKNOWN = USHORT($0000);
  IMAGE_FILE_MACHINE_I386    = USHORT($014C);
  EXCEPTION_ACCESS_VIOLATION: DWORD = $C0000005;

  // A 32-bit (WOW64) target's traps surface under the WOW64 layer's OWN status
  // codes, not the native ones: an INT3 arrives as $4000001F rather than
  // EXCEPTION_BREAKPOINT ($80000003). A debug loop that tests only the native
  // code misses every user breakpoint in a 32-bit target and leaves it spinning,
  // re-dispatching its own trap forever.
  //
  // Deliberately UNTYPED constants: a typed constant is not a compile-time
  // constant in Delphi and cannot appear as a `case` label.
  STATUS_WX86_BREAKPOINT  = $4000001F;
  STATUS_WX86_SINGLE_STEP = $4000001E;

function IsBreakpointExceptionCode(Code: DWORD): Boolean; inline;
begin
  Result := (Code = DWORD(EXCEPTION_BREAKPOINT)) or (Code = DWORD(STATUS_WX86_BREAKPOINT));
end;

// Measured, not assumed: setting EFLAGS.TF on a WOW64 thread and continuing
// yields $4000001E, not EXCEPTION_SINGLE_STEP. Stepping therefore needs the same
// treatment as breakpoints -- without it every step in a 32-bit target falls
// through to the generic exception path and the step never completes.
function IsSingleStepExceptionCode(Code: DWORD): Boolean; inline;
begin
  Result := (Code = DWORD(EXCEPTION_SINGLE_STEP)) or (Code = DWORD(STATUS_WX86_SINGLE_STEP));
end;

// IsWow64Process2 (Windows 10+) reports the target's image machine directly:
// a 32-bit (WOW64) process yields ProcessMachine = IMAGE_FILE_MACHINE_I386,
// a native x64 process yields IMAGE_FILE_MACHINE_UNKNOWN. Resolved dynamically
// so the adapter still loads on hosts without the export.
type
  TIsWow64Process2 = function(hProcess: THandle;
    out ProcessMachine: USHORT; out NativeMachine: USHORT): BOOL; stdcall;

function SymInitialize(hProcess: THandle; UserSearchPath: PAnsiChar;
  fInvadeProcess: BOOL): BOOL; stdcall; external 'dbghelp.dll';
function SymCleanup(hProcess: THandle): BOOL; stdcall; external 'dbghelp.dll';
function StackWalk64(MachineType: DWORD; hProcess, hThread: THandle;
  var StackFrame: TDbgStackFrame64; ContextRecord: Pointer;
  ReadMemoryRoutine, FunctionTableAccessRoutine,
  GetModuleBaseRoutine, TranslateAddressRoutine: Pointer): BOOL;
  stdcall; external 'dbghelp.dll';
function SymFunctionTableAccess64(hProcess: THandle; AddrBase: UInt64): Pointer;
  stdcall; external 'dbghelp.dll';
function SymGetModuleBase64(hProcess: THandle; qwAddr: UInt64): UInt64;
  stdcall; external 'dbghelp.dll';
// Module (de)registration. SymInitialize(fInvadeProcess=True) enumerates only the
// modules mapped at that instant, so a package/DLL loaded later is invisible to
// dbghelp unless it is registered explicitly -- see RegisterModuleWithDbgHelp.
// The wide variants avoid mangling a path with non-ASCII characters.
function SymLoadModuleExW(hProcess, hFile: THandle;
  ImageName, ModuleName: PWideChar; BaseOfDll: UInt64; DllSize: DWORD;
  Data: Pointer; Flags: DWORD): UInt64; stdcall; external 'dbghelp.dll';
function SymUnloadModule64(hProcess: THandle; BaseOfDll: UInt64): BOOL;
  stdcall; external 'dbghelp.dll';

threadvar
  // The engine whose target the stack walk in flight on this thread reads
  // (TWinDebugger.BeginStackWalkReads): dbghelp's read callback carries no
  // context argument.
  GStackWalkEngine: TWinDebugger;

// The read routine handed to StackWalk64 in place of nil. Two reasons, both
// measured (docs/PROFILER_COVERAGE_PLAN.md, increment 1; docs/TRAPS.md):
// dbghelp reads the code at every return address to test for an epilogue and
// must see the PROGRAM's bytes there, never a breakpoint or a code patch; and
// left to itself it reads the target about 43 times per frame, four or five
// bytes at a time, where a page cache needs a handful of reads per walk.
function StackWalkReadMemory(hProcess: THandle; lpBaseAddress: UInt64; lpBuffer: Pointer;
  nSize: DWORD; lpNumberOfBytesRead: PDWORD): BOOL; stdcall;
begin
  var Got: DWORD := 0;
  var Engine := GStackWalkEngine;
  if Engine <> nil then
    Result := Engine.StackWalkRead(lpBaseAddress, lpBuffer, nSize, Got)
  else begin
    // No walk of ours is in flight on this thread: what dbghelp does by itself.
    var Read: SIZE_T := 0;
    Result := ReadProcessMemory(hProcess, Pointer(lpBaseAddress), lpBuffer, nSize, Read);
    Got := DWORD(Read);
  end;
  if lpNumberOfBytesRead <> nil then
    lpNumberOfBytesRead^ := Got;
end;
function SymSetOptions(SymOptions: DWORD): DWORD; stdcall; external 'dbghelp.dll';
function SymGetOptions: DWORD; stdcall; external 'dbghelp.dll';

const
  // Suppress the OS error box dbghelp can raise while opening a module image.
  // TRAP, measured: do NOT add SYMOPT_DEFERRED_LOADS here. It looks free -- we
  // only ever ask dbghelp for module bases and .pdata function tables, never for
  // symbols -- but with it set the function-table callback does not reliably
  // materialise a deferred module, so StackWalk64 loses unwind info and reverts
  // to the leaf convention. It cost the whole Test_ClosureParam_* BPL set.
  SYMOPT_FAIL_CRITICAL_ERRORS = DWORD($00000200);

// Defined further down (locals section); used earlier by EvaluateGlobalName.

// ---- Standard handles of a launched console debuggee ------------------------
// See TWinDebugger.LaunchWithCapturedStdio for why they exist.
const
  PROC_THREAD_ATTRIBUTE_HANDLE_LIST = $00020002;
  DEBUGGEE_STDIO_PIPE_SIZE          = 64 * 1024;

type
  // STARTUPINFOEXW: Winapi.Windows declares the attribute-list functions but not
  // the record they go in.
  TStartupInfoExW = record
    StartupInfo:     TStartupInfo;
    lpAttributeList: PProcThreadAttributeList;
  end;

// CreateProcess for a debuggee: DEBUG_ONLY_THIS_PROCESS plus ExtraFlags. An empty
// WorkingDir gives it this process's own, as CreateProcess does by itself. The
// process and thread handles arrive again with CREATE_PROCESS_DEBUG_EVENT, so the
// ones returned here are closed.
procedure CreateDebuggeeProcess(const CommandLine, WorkingDir: string; InheritHandles: Boolean;
  ExtraFlags: DWORD; const [Ref] Startup: TStartupInfo);
begin
  // CreateProcessW may write into the command-line buffer.
  var Writable := CommandLine;
  UniqueString(Writable);
  var CurrentDirectory: PChar := nil;
  if WorkingDir <> '' then
    CurrentDirectory := PChar(WorkingDir);
  var ProcessInfo: TProcessInformation;
  if not CreateProcess(nil, PChar(Writable), nil, nil, InheritHandles,
       DEBUG_ONLY_THIS_PROCESS or ExtraFlags, nil, CurrentDirectory, Startup, ProcessInfo) then
    RaiseLastOSError;
  CloseHandle(ProcessInfo.hThread);
  CloseHandle(ProcessInfo.hProcess);
end;

// CreateProcess with STARTF_USESTDHANDLES (stderr shares StdOutput) and an
// attribute list that limits inheritance to exactly StdInput and StdOutput.
procedure CreateDebuggeeWithStdHandles(const CommandLine, WorkingDir: string; StdInput, StdOutput: THandle);
begin
  var ListSize: NativeUInt := 0;
  // Sizing call: fails by design and reports the size the list needs.
  InitializeProcThreadAttributeList(nil, 1, 0, ListSize);
  var ListBuffer: TBytes;
  SetLength(ListBuffer, ListSize);
  var List := PProcThreadAttributeList(@ListBuffer[0]);
  if not InitializeProcThreadAttributeList(List, 1, 0, ListSize) then
    RaiseLastOSError;
  try
    var InheritedHandles: array[0..1] of THandle;
    InheritedHandles[0] := StdInput;
    InheritedHandles[1] := StdOutput;
    // lpReturnSize is reserved and must be NULL; the RTL declares it as a var parameter.
    if not UpdateProcThreadAttribute(List, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
         @InheritedHandles[0], SizeOf(InheritedHandles), nil, PNativeUInt(nil)^) then
      RaiseLastOSError;
    var StartupEx := Default(TStartupInfoExW);
    StartupEx.StartupInfo.cb         := SizeOf(StartupEx);
    StartupEx.StartupInfo.dwFlags    := STARTF_USESTDHANDLES;
    StartupEx.StartupInfo.hStdInput  := StdInput;
    StartupEx.StartupInfo.hStdOutput := StdOutput;
    StartupEx.StartupInfo.hStdError  := StdOutput;
    StartupEx.lpAttributeList        := List;
    CreateDebuggeeProcess(CommandLine, WorkingDir, True, EXTENDED_STARTUPINFO_PRESENT, StartupEx.StartupInfo);
  finally
    DeleteProcThreadAttributeList(List);
  end;
end;

// Number of bytes in a UTF-8 sequence that starts with LeadByte; 0 for a
// continuation byte or a byte no sequence starts with.
function Utf8SequenceLength(LeadByte: Byte): Integer;
begin
  if LeadByte < $80 then
    Exit(1);
  if (LeadByte and $E0) = $C0 then
    Exit(2);
  if (LeadByte and $F0) = $E0 then
    Exit(3);
  if (LeadByte and $F8) = $F0 then
    Exit(4);
  Result := 0;
end;

// How many bytes at the end of Bytes belong to a UTF-8 sequence that is not
// finished yet; 0 when the last character is complete.
function IncompleteUtf8TailLength(const Bytes: TBytes): Integer;
begin
  var Lookback := Length(Bytes);
  if Lookback > 3 then
    Lookback := 3;
  for var Back := 1 to Lookback do begin
    var SequenceLength := Utf8SequenceLength(Bytes[Length(Bytes) - Back]);
    // A continuation byte: its lead byte is further back.
    if SequenceLength = 0 then
      Continue;
    if SequenceLength > Back then
      Exit(Back);
    Exit(0);
  end;
  Result := 0;
end;

// A debuggee's bytes as text: UTF-8 when they are valid UTF-8, otherwise the ANSI
// code page, which is what a Delphi program's Write produces when its output is
// not a console (System.TextOpen picks DefaultSystemCodePage for a pipe).
function DecodeDebuggeeText(const Bytes: TBytes): string;
begin
  var CharCount := MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
    PAnsiChar(@Bytes[0]), Length(Bytes), nil, 0);
  if CharCount = 0 then
    Exit(TEncoding.ANSI.GetString(Bytes));
  SetLength(Result, CharCount);
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
    PAnsiChar(@Bytes[0]), Length(Bytes), PChar(Result), CharCount);
end;

{ TWinDebugger }

constructor TWinDebugger.Create(ADebugInfo: TDebugInfoSet; PreferredBase: UInt64);
begin
  inherited Create;
  FDebugInfo     := ADebugInfo;
  FPreferredBase := PreferredBase;
  FThreads       := TDictionary<DWORD, THandle>.Create;
  FThreadNames   := TDictionary<DWORD, string>.Create;
  FStepFrozenTids := TList<DWORD>.Create;
  FBreakpoints   := TList<TBreakpointRec>.Create;
  FRefusedPlantVAs := TList<UInt64>.Create;
  FPendingRearms   := TDictionary<DWORD, TPendingRearm>.Create;
  FRearmHeld       := TList<TRearmHeldThread>.Create;
  FRearmSuspendedOwners := TDictionary<DWORD, Boolean>.Create;
  FRearmExemptOwners    := TDictionary<DWORD, Boolean>.Create;
  FRearmHoldEnabled     := True;
  FRunPasts        := TDictionary<DWORD, TRunPast>.Create;
  FRelocationWatch := TDictionary<UInt64, UInt64>.Create;
  FCommandQueue  := TQueue<TCommand>.Create;
  FDllBases      := TDictionary<string, UInt64>.Create;
  FDllSizes      := TDictionary<string, UInt64>.Create;
  FGlobalMissCache := TDictionary<string, UInt64>.Create;
  FExportIndexes := TDictionary<UInt64, TExportSymbolIndex>.Create;
  FCallResults   := TList<TRetainedCallResult>.Create;
  FStringArenas  := TList<UInt64>.Create;
  FFinalizerCache := TDictionary<string, UInt64>.Create;
  FPatchMap := TCodePatchMap.Create(PatchMemoryAccess);
  FCounting := TCountingPatchTable.Create(CountingMemoryAccess);
  FForeignInt3Noticed := TList<UInt64>.Create;
  FInt3Tombstones := TDictionary<UInt64, Boolean>.Create;
  FTrapArmedAt := TDictionary<DWORD, UInt64>.Create;
  FModuleEventsSeenInCall := TList<TModuleEventSeenInCall>.Create;
  InitializeCriticalSection(FQueueLock);
  InitializeCriticalSection(FSampleBytesLock);
  FFirstBreak             := False;
  FRunning                := False;
  FPendingContinueStatus  := DBG_CONTINUE;
  FIsStopped              := False;
  FExceptionFilters       := DEFAULT_EXCEPTION_FILTERS;
  FStepIsolationReleaseMs   := DEFAULT_STEP_ISOLATION_RELEASE_MS;
  FStepIsolationAutoRelease := True;
  FPauseRequested         := False;
  FWatchArmedSlots        := 0;
  FWatchHitCount          := 0;
  FLastWatchHit           := Default(TWatchpointHit);
  FLastWatchHit.Slot      := -1;   // "no hit yet" -- 0 is a real slot number
end;

destructor TWinDebugger.Destroy;
begin
  // Terminate already closes these when it ran; idempotent otherwise (e.g. the
  // engine was created but never launched, or a launch failed early).
  CloseTargetHandles;
  FThreads.Free;
  FThreadNames.Free;
  FStepFrozenTids.Free;
  if FWctProbe <> nil then
    TWctProbe(FWctProbe).Shutdown;   // the helper frees the probe when it is done with it
  FWctProbeRef := nil;
  FBreakpoints.Free;
  FRelocationWatch.Free;
  FPendingRearms.Free;
  FRearmHeld.Free;
  FRearmSuspendedOwners.Free;
  FRearmExemptOwners.Free;
  FRunPasts.Free;
  FRefusedPlantVAs.Free;
  FCommandQueue.Free;
  FDllBases.Free;
  FDllSizes.Free;
  FGlobalMissCache.Free;
  FExportIndexes.Free;
  FCallResults.Free;
  FStringArenas.Free;
  FFinalizerCache.Free;
  FForeignInt3Noticed.Free;
  FInt3Tombstones.Free;
  FTrapArmedAt.Free;
  FModuleEventsSeenInCall.Free;
  FCounting.Free;
  FPatchMap.Free;
  FSamplingListener := nil;
  FSampleBytes.Free;
  DeleteCriticalSection(FSampleBytesLock);
  DeleteCriticalSection(FQueueLock);
  inherited;
end;

function TWinDebugger.TryResolveSymbolVA(const Name: string; out VA: UInt64): Boolean;
var
  Rva: UInt64;
begin
  Result := False;
  VA := 0;
  if FDebugInfo = nil then Exit;
  // Scope to the active frame's source unit so a same-named symbol in an
  // unrelated unit is not picked. This applies to BOTH unqualified names (a
  // free proc / bare symbol) AND qualified `Class.Method` names: when a class
  // method collides across units (40 same-named classes in 40 units), the
  // frame's `uses` selects the in-scope copy (Delphi last-wins). NameToRvaScoped
  // falls back to flat first-hit when nothing in scope matches, so non-colliding
  // names are unaffected.
  var FrameVA := FActiveFramePC;
  if FrameVA = 0 then FrameVA := CurrentRIP(FStoppedTid);
  if (FrameVA <> 0) and FDebugInfo.NameToRvaScoped(Name, VAToRva(FrameVA), Rva) then begin
    VA := RvaToVA(Rva);
    Exit(True);
  end;
  if not FDebugInfo.NameToRva(Name, Rva) then Exit;
  VA := RvaToVA(Rva);
  Result := True;
end;

function TWinDebugger.AddressIsExecutable(VA: UInt64): Boolean;
begin
  Result := False;
  if (FProcess = 0) or (VA = 0) then
    Exit;
  var Mbi := Default(MEMORY_BASIC_INFORMATION);
  if VirtualQueryEx(FProcess, Pointer(VA), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
    Exit;
  if Mbi.State <> MEM_COMMIT then
    Exit;
  var Prot := Mbi.Protect and not (PAGE_GUARD or PAGE_NOCACHE);
  Result := (Prot = PAGE_EXECUTE) or
            (Prot = PAGE_EXECUTE_READ) or
            (Prot = PAGE_EXECUTE_READWRITE) or
            (Prot = PAGE_EXECUTE_WRITECOPY);
end;

function TWinDebugger.RemoteCallInFlight: Boolean;
begin
  Result := AtomicCmpExchange(FInRemoteCall, 0, 0) <> 0;
end;

procedure TWinDebugger.RequestAbortRemoteCall;
begin
  AtomicExchange(FAbortRemoteCall, 1);
end;

procedure TWinDebugger.BeginAutoCallWindow(TotalMs: Cardinal);
begin
  // Only the outermost open sets the deadline: a nested burst must not extend
  // the budget of the one that contains it.
  if FAutoCallDepth = 0 then
    FAutoCallDeadline := GetTickCount64 + TotalMs;
  Inc(FAutoCallDepth);
end;

procedure TWinDebugger.EndAutoCallWindow;
begin
  if FAutoCallDepth = 0 then
    Exit;
  Dec(FAutoCallDepth);
  if FAutoCallDepth = 0 then
    FAutoCallDeadline := 0;
end;

function TWinDebugger.AutoCallWindowExhausted: Boolean;
begin
  Result := (FAutoCallDepth > 0) and (GetTickCount64 >= FAutoCallDeadline);
end;

function TWinDebugger.TryResolveClassRef(const ClassName: string;
  out VA: UInt64): Boolean;
var
  Rva: UInt64;
begin
  Result := False;
  VA := 0;
  if FDebugInfo = nil then Exit;
  var FrameVA := FActiveFramePC;
  if FrameVA = 0 then FrameVA := CurrentRIP(FStoppedTid);
  if FrameVA = 0 then Exit;
  if FDebugInfo.TryResolveClassVmtScoped(ClassName, VAToRva(FrameVA), Rva) then begin
    VA := RvaToVA(Rva);
    Result := True;
  end;
end;

function TWinDebugger.LastSyntheticCallError: string;
begin
  Result := FLastSyntheticCallError;
end;

function TWinDebugger.CurrentScopeClassName: string;
begin
  Result := '';
  var FnName := FActiveFrameName;
  if FnName = '' then begin
    // No frame explicitly selected: the scope is the stopped location's.
    var PC := FActiveFramePC;
    if PC = 0 then
      PC := CurrentRIP(FStoppedTid);
    if (PC = 0) or (FDebugInfo = nil) then
      Exit;
    if not FDebugInfo.RvaToFunctionName(VAToRva(PC), FnName) then
      Exit;
  end;
  // 'TNestedHost.Describe' -> 'TNestedHost'; 'Unit.TClass.Method' -> 'TClass'.
  // A plain routine has no dot and yields '', which is correct: it is in no
  // class's scope.
  var Parts := FnName.Split(['.']);
  if Length(Parts) >= 2 then
    Result := Parts[High(Parts) - 1];
end;

function TWinDebugger.TryResolveConstValue(const Name: string;
  out Value: Int64; out TypeHint: string): Boolean;
begin
  Value := 0;
  TypeHint := '';
  Result := False;
  if FDebugInfo = nil then Exit;
  var FrameVA := FActiveFramePC;
  if FrameVA = 0 then FrameVA := CurrentRIP(FStoppedTid);
  Result := FDebugInfo.TryResolveConstScoped(Name, VAToRva(FrameVA), Value, TypeHint);
end;

function TWinDebugger.GetRemoteScratchSlot(MinSize: NativeUInt): UInt64;
const
  SCRATCH_PAGE_SIZE = 4096;
var
  Zero: array[0..255] of Byte;
  ToZero: NativeUInt;
begin
  Result := 0;
  if FProcess = 0 then Exit;
  if FRemoteScratch = 0 then begin
    var P := VirtualAllocEx(FProcess, nil, SCRATCH_PAGE_SIZE,
      MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
    if P = nil then Exit;
    FRemoteScratch := UInt64(P);
  end;
  // Zero the leading bytes the caller asked for (cap at 256 -- every Win64
  // ABI return value we care about fits).
  if MinSize > SizeOf(Zero) then ToZero := SizeOf(Zero) else ToZero := MinSize;
  if ToZero > 0 then begin
    FillChar(Zero, ToZero, 0);
    if not WriteMemoryAt(FRemoteScratch, @Zero, ToZero) then Exit;
  end;
  Result := FRemoteScratch;
end;

// The engine's RVA space is ONE space anchored at the main image, and it is
// taken modulo 2^64: a module's providers answer shifted by
// `Base - exeImageBase` (TModuleSymbolLoader.ModuleRvaRange), which for a
// module mapped BELOW the executable is a difference that wraps. Both
// conversions therefore wrap, on purpose and in every build: an address under
// the image base has an RVA like any other (a fixed-base DLL the loader had to
// move lands low on x64; so does any DLL without a dynamic base under an
// executable that has one).
//
// VAToRva used to answer 0 for such an address, so a stop there had no source
// line, a step did not know its line, and frames had no name; and RvaToVA
// raised EIntOverflow for it in a build with overflow checking (the adapter).
function TWinDebugger.RvaToVA(Rva: UInt64): UInt64;
begin
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Result := FImageBase + Rva;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
end;

function TWinDebugger.TargetLayout: TTargetLayout;
begin
  Result := TTargetLayout.For64Bit;
end;

function TWinDebugger.VAToRva(VA: UInt64): UInt64;
begin
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Result := VA - FImageBase;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
end;

function TWinDebugger.NearestInstructionBoundaryBefore(VA: UInt64;
  out BoundaryVA: UInt64): Boolean;
begin
  BoundaryVA := 0;
  if FDebugInfo = nil then
    Exit(False);
  // RVAs are one space anchored at the main image, and every module's provider
  // registers inside it -- which is what lets a BPL frame symbolicate at all.
  // So containment is decided by whether a provider OWNS the address, below,
  // and not by a range test here.
  //
  // Bounding this to the main image was tried and is wrong: it made code in a
  // runtime package permanently undecidable, and the user's own code mostly
  // LIVES in packages. An address no provider covers -- kernel32, ntdll --
  // still fails at RvaToFunctionStart and stays undecidable, which is what
  // preserves the OS tail; that was already true before the range test existed.
  // (The image base itself is a header, and has no byte before it in the
  // image. An address BELOW it is in a module mapped under the executable,
  // whose RVA wraps -- see RvaToVA.)
  var TargetRva := VAToRva(VA);
  if TargetRva = 0 then
    Exit(False);

  // A boundary is only usable if it belongs to the routine the instruction
  // ENDING at the target lives in: decoding forward from an unrelated address
  // could otherwise land on the target by coincidence and manufacture an answer
  // out of nothing. That routine is the one containing the byte BEFORE the
  // target, which is what makes the -1 here load-bearing rather than cosmetic.
  //
  // Anchoring on the routine containing the target ITSELF (what this did) has
  // no answer when the target IS a function entry: no boundary exists before it
  // inside its own routine, so every such address came back csaUndecidable and
  // was kept unproven. Measured on Hydra2: $45CCB0 is the entry of the main
  // block, and that is precisely the impossible frame the tail kept offering.
  // With this anchor the decode runs through the PRECEDING routine and lands on
  // the target, where the previous instruction is a `ret`.
  //
  // For an ordinary mid-routine return address nothing changes: the byte before
  // it belongs to the same routine.
  var FuncStart: UInt64;
  if not FDebugInfo.RvaToFunctionStart(TargetRva - 1, FuncStart) then
    Exit(False);

  // Prefer the closest line record: the shorter the span, the less chance of
  // meeting the exception table dcc32 emits inline in the code stream.
  var Rva: UInt64;
  if FDebugInfo.NearestLineRvaBefore(TargetRva, Rva) and (Rva > FuncStart) then begin
    var FuncOfBoundary: UInt64;
    if FDebugInfo.RvaToFunctionStart(Rva, FuncOfBoundary) and
       (FuncOfBoundary = FuncStart) then begin
      BoundaryVA := RvaToVA(Rva);
      Exit(True);
    end;
  end;

  // No line record inside the routine, which is normal for a module that has
  // symbols but no line table. The entry is still a guaranteed instruction
  // boundary, so the decode is longer but no less exact.
  BoundaryVA := RvaToVA(FuncStart);
  Result := True;
end;

// See DebugTarget.IDebugTarget.NearestExportedEntryBefore. Reads the PE
// headers and export directory straight out of the LIVE mapped image
// (ReadProcessMemoryAt), never from the file on disk: the loaded image is
// already relocated and is exactly what will be decoded, and RVA-within-the-
// image equals VA-within-the-image directly, with no section/raw-offset
// translation to get wrong.
//
// The search key is VA-1, not VA, for the same reason
// NearestInstructionBoundaryBefore anchors on TargetRva-1: if VA is itself
// an export's entry point, decoding "before" it must still be answerable by
// walking through whatever PRECEDES it in the module (the tail of the
// previous exported routine, or unexported code between two exports) -- the
// byte stream does not stop meaning anything at a routine boundary, and the
// caller verifies the result lands exactly on VA regardless of which
// routine the boundary came from.
function TWinDebugger.IsForeignBitnessModule(Base: UInt64): Boolean;
// A WOW64 process has BOTH loaders mapped: the 32-bit ntdll the target actually
// executes, and the 64-bit ntdll / wow64*.dll layer that translates its
// syscalls. The debug loop is 64-bit, so it receives LOAD_DLL for all of them.
//
// The 64-bit half is not something a 32-bit session can use: no application
// code runs there, it never appears in the 32-bit stack this debugger walks, and
// no breakpoint can be placed in it. It is not merely useless either -- both
// ntdlls arrive under the file name `ntdll.dll`, and the module registry is
// keyed by name, so whichever loaded second used to silently overwrite the
// first. Dropping the foreign half at the door removes the collision by
// construction rather than by convention.
//
// The test is ONE-DIRECTIONAL on purpose. Above 4 GB means 64-bit only because
// we already know we are looking at a WOW64 process, where a 32-bit module
// cannot be there. The converse is NOT true: a 64-bit process can legitimately
// map an image below 4 GB (a DLL with a low preferred base and no relocation),
// so a symmetric rule would discard a real module in a 64-bit session.
begin
  Result := (not TargetLayout.Is64Bit) and (Base > $FFFFFFFF);
end;

function TWinDebugger.ModuleRangeFor(VA: UInt64; out Base, Size: UInt64): Boolean;

  function InRange(TryBase, TrySize: UInt64): Boolean;
  begin
    Result := (TryBase <> 0) and (TrySize <> 0) and
      (VA >= TryBase) and (VA < TryBase + TrySize);
  end;

begin
  Base := 0;
  Size := 0;
  if InRange(FImageBase, FImageSize) then begin
    Base := FImageBase;
    Size := FImageSize;
    Exit(True);
  end;
  for var KV in FDllBases do begin
    var DllSize: UInt64 := 0;
    if FDllSizes.TryGetValue(KV.Key, DllSize) and InRange(KV.Value, DllSize) then begin
      Base := KV.Value;
      Size := DllSize;
      Exit(True);
    end;
  end;
  Result := False;
end;

function TWinDebugger.NearestExportedEntryBefore(VA: UInt64;
  out BoundaryVA: UInt64): Boolean;
const
  DIR_LEN = 40;         // sizeof(IMAGE_EXPORT_DIRECTORY)
  PE32_PLUS_MAGIC = $20B;

  function ReadDword(Addr: UInt64; out Value: DWORD): Boolean;
  begin
    Value := 0;
    Result := ReadProcessMemoryAt(Addr, @Value, 4);
  end;

  function ReadWord(Addr: UInt64; out Value: Word): Boolean;
  begin
    Value := 0;
    Result := ReadProcessMemoryAt(Addr, @Value, 2);
  end;

var
  ModBase, ModSize: UInt64;
begin
  BoundaryVA := 0;
  if not ModuleRangeFor(VA, ModBase, ModSize) then
    Exit(False);

  var ELfanew: DWORD;
  if not ReadDword(ModBase + $3C, ELfanew) then
    Exit(False);
  var PESig: DWORD;
  if not ReadDword(ModBase + ELfanew, PESig) or (PESig <> $00004550) then
    Exit(False);

  var OptBase := ModBase + ELfanew + 24;   // Signature(4) + IMAGE_FILE_HEADER(20)
  var OptMagic: Word;
  if not ReadWord(OptBase, OptMagic) then
    Exit(False);

  // DataDirectory[] sits right after the fixed optional-header fields: 96
  // bytes in for PE32 (Magic $10B), 112 bytes in for PE32+ (Magic $20B) --
  // same offsets DevTools\DisasmCoverage.dpr's TPEImage measures from a file.
  var DataDirBase: UInt64;
  if OptMagic = PE32_PLUS_MAGIC then
    DataDirBase := OptBase + 112
  else
    DataDirBase := OptBase + 96;

  var ExportRva, ExportSize: DWORD;
  if not ReadDword(DataDirBase, ExportRva) or not ReadDword(DataDirBase + 4, ExportSize) then
    Exit(False);
  if (ExportRva = 0) or (ExportSize = 0) then
    Exit(False);   // module has no export directory at all

  var NumFuncs, AddrFuncs: DWORD;
  if not ReadDword(ModBase + ExportRva + 20, NumFuncs) or
     not ReadDword(ModBase + ExportRva + 28, AddrFuncs) then
    Exit(False);

  if VA <= ModBase then
    Exit(False);
  var SearchRva := (VA - ModBase) - 1;   // see header comment: VA-1, not VA

  var BestRva: UInt64 := 0;
  var HaveBest := False;
  for var I := 0 to Integer(NumFuncs) - 1 do begin
    var FuncRva: DWORD;
    if not ReadDword(ModBase + UInt64(AddrFuncs) + UInt64(I) * 4, FuncRva) then
      Continue;
    if FuncRva = 0 then
      Continue;   // unused ordinal slot
    if (FuncRva >= ExportRva) and (FuncRva < ExportRva + ExportSize) then
      Continue;   // forwarder: RVA points at a string inside the export directory, not code
    if UInt64(FuncRva) > SearchRva then
      Continue;
    if (not HaveBest) or (UInt64(FuncRva) > BestRva) then begin
      BestRva := FuncRva;
      HaveBest := True;
    end;
  end;
  if not HaveBest then
    Exit(False);

  BoundaryVA := ModBase + BestRva;
  Result := True;
end;

function TWinDebugger.ExportIndexOf(ModBase: UInt64): TExportSymbolIndex;
// Reads one module's export directory out of the LIVE image and returns its
// named exports sorted by RVA. Built once per module and cached, including when
// it comes back empty: a module with no exports must not be re-walked for every
// frame that lands in it.
//
// The whole export data directory is read in ONE ReadProcessMemory call and
// parsed locally. Walking it with a read per field would mean thousands of
// round-trips into the debuggee for a module like ntdll, on a path that runs
// while the target is stopped and a human is waiting for a call stack.
const
  PE32_PLUS_MAGIC = $20B;
var
  Blob: TBytes;
  ExportRva, ExportSize: DWORD;

  function ReadDword(Addr: UInt64; out Value: DWORD): Boolean;
  begin
    Value := 0;
    Result := ReadProcessMemoryAt(Addr, @Value, 4);
  end;

  // Field access relative to the module, served from the one-shot read when the
  // RVA falls inside the export directory (which is where these arrays live in
  // every normal image) and from the target otherwise.
  function DwordAtRva(Rva: Cardinal; out Value: DWORD): Boolean;
  begin
    if (Rva >= ExportRva) and (Rva + 4 <= ExportRva + ExportSize) then begin
      Move(Blob[Rva - ExportRva], Value, 4);
      Exit(True);
    end;
    Result := ReadDword(ModBase + Rva, Value);
  end;

  function WordAtRva(Rva: Cardinal; out Value: Word): Boolean;
  begin
    if (Rva >= ExportRva) and (Rva + 2 <= ExportRva + ExportSize) then begin
      Move(Blob[Rva - ExportRva], Value, 2);
      Exit(True);
    end;
    Value := 0;
    Result := ReadProcessMemoryAt(ModBase + Rva, @Value, 2);
  end;

  function AnsiStringAtRva(Rva: Cardinal): string;
  begin
    Result := '';
    if (Rva < ExportRva) or (Rva >= ExportRva + ExportSize) then
      Exit;
    var Stop := Rva - ExportRva;
    while (Stop < Cardinal(Length(Blob))) and (Blob[Stop] <> 0) do
      Inc(Stop);
    var Len := Stop - (Rva - ExportRva);
    if Len = 0 then
      Exit;
    var Raw: AnsiString;
    SetString(Raw, PAnsiChar(@Blob[Rva - ExportRva]), Len);
    Result := string(Raw);
  end;

begin
  Result := nil;
  if FExportIndexes.TryGetValue(ModBase, Result) then
    Exit;

  try
    var ELfanew: DWORD;
    if not ReadDword(ModBase + $3C, ELfanew) then Exit;
    var PESig: DWORD;
    if not ReadDword(ModBase + ELfanew, PESig) or (PESig <> $00004550) then Exit;

    var OptBase := ModBase + ELfanew + 24;
    var OptMagic: Word := 0;
    if not ReadProcessMemoryAt(OptBase, @OptMagic, 2) then Exit;
    var DataDirBase: UInt64;
    if OptMagic = PE32_PLUS_MAGIC then
      DataDirBase := OptBase + 112
    else
      DataDirBase := OptBase + 96;

    if not ReadDword(DataDirBase, ExportRva) or
       not ReadDword(DataDirBase + 4, ExportSize) then Exit;
    if (ExportRva = 0) or (ExportSize = 0) then Exit;

    SetLength(Blob, ExportSize);
    if not ReadProcessMemoryAt(ModBase + ExportRva, @Blob[0], ExportSize) then Exit;

    var NumNames, AddrFuncs, AddrNames, AddrOrdinals: DWORD;
    if not DwordAtRva(ExportRva + 24, NumNames) or
       not DwordAtRva(ExportRva + 28, AddrFuncs) or
       not DwordAtRva(ExportRva + 32, AddrNames) or
       not DwordAtRva(ExportRva + 36, AddrOrdinals) then Exit;

    SetLength(Result, NumNames);
    var Kept := 0;
    for var I := 0 to Integer(NumNames) - 1 do begin
      var NameRva: DWORD;
      if not DwordAtRva(AddrNames + Cardinal(I) * 4, NameRva) then Continue;
      var Ordinal: Word;
      if not WordAtRva(AddrOrdinals + Cardinal(I) * 2, Ordinal) then Continue;
      var FuncRva: DWORD;
      if not DwordAtRva(AddrFuncs + Cardinal(Ordinal) * 4, FuncRva) then Continue;
      if FuncRva = 0 then Continue;
      // A forwarder's "address" is a string inside the export directory
      // (`ntdll.RtlAllocateHeap`), not code. Naming an address after one would
      // be a lie: the code it forwards to lives in another module entirely.
      if (FuncRva >= ExportRva) and (FuncRva < ExportRva + ExportSize) then Continue;
      var Name := AnsiStringAtRva(NameRva);
      if Name = '' then Continue;
      Result[Kept].Rva  := FuncRva;
      Result[Kept].Name := Name;
      Inc(Kept);
    end;
    SetLength(Result, Kept);

    TArray.Sort<TExportedSymbol>(Result, TComparer<TExportedSymbol>.Construct(
      function(const A, B: TExportedSymbol): Integer
      begin
        if A.Rva < B.Rva then
          Result := -1
        else if A.Rva > B.Rva then
          Result := 1
        else
          Result := 0;
      end));
  finally
    FExportIndexes.AddOrSetValue(ModBase, Result);
  end;
end;

function TWinDebugger.ModuleNameForBase(ModBase: UInt64): string;
// Lowercase file name of a loaded DLL, or '' when the base is the main image
// (whose path this class never receives -- it only ever sees its base address)
// or a module the loader never announced.
begin
  Result := '';
  for var KV in FDllBases do
    if KV.Value = ModBase then
      Exit(KV.Key);
end;

function TWinDebugger.ExportedSymbolAt(VA: UInt64; out Name: string;
  out Offset: UInt64; out EntryVA: UInt64): Boolean;
// Last-resort naming: the exported routine that starts at or before VA. This is
// what puts `BaseThreadInitThunk` and `RtlUserThreadStart` on the top frames of
// every thread stack instead of a bare address, and it names code in any DLL
// that ships without debug info -- which is the general case the two OS frames
// are only the most visible instance of.
begin
  Name    := '';
  Offset  := 0;
  EntryVA := 0;
  var ModBase, ModSize: UInt64;
  if not ModuleRangeFor(VA, ModBase, ModSize) then
    Exit(False);
  var Index := ExportIndexOf(ModBase);
  if Length(Index) = 0 then
    Exit(False);
  var TargetRva := VA - ModBase;
  if TargetRva > High(Cardinal) then
    Exit(False);

  // Rightmost entry with Rva <= TargetRva.
  var Lo := 0;
  var Hi := High(Index);
  var Best := -1;
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) div 2;
    if UInt64(Index[Mid].Rva) <= TargetRva then begin
      Best := Mid;
      Lo := Mid + 1;
    end
    else
      Hi := Mid - 1;
  end;
  if Best < 0 then
    Exit(False);

  Name    := Index[Best].Name;
  Offset  := TargetRva - Index[Best].Rva;
  EntryVA := ModBase + Index[Best].Rva;
  Result  := True;
end;

function TWinDebugger.FunctionEntryOf(VA: UInt64; out EntryVA: UInt64): Boolean;
begin
  EntryVA := 0;
  if (FDebugInfo = nil) or (VA = FImageBase) then
    Exit(False);
  var FuncRva: UInt64;
  if not FDebugInfo.RvaToFunctionStart(VAToRva(VA), FuncRva) then
    Exit(False);
  EntryVA := RvaToVA(FuncRva);
  Result := True;
end;

function TWinDebugger.ReadByte(VA: UInt64; out B: Byte): Boolean;
var
  Read: SIZE_T;
begin
  Result := ReadProcessMemory(FProcess, Pointer(VA), @B, 1, Read) and (Read = 1);
end;

function TWinDebugger.WriteByte(VA: UInt64; B: Byte): Boolean;
var
  Written: SIZE_T;
  OldProt, Dummy: DWORD;
begin
  VirtualProtectEx(FProcess, Pointer(VA), 1, PAGE_EXECUTE_READWRITE, OldProt);
  Result := WriteProcessMemory(FProcess, Pointer(VA), @B, 1, Written) and (Written = 1);
  VirtualProtectEx(FProcess, Pointer(VA), 1, OldProt, Dummy);
  FlushInstructionCache(FProcess, Pointer(VA), 1);
end;

// The sampler's copy is changed in the same critical section as the byte, and
// on the side that keeps a raw read of the target correct at every moment: a
// $CC is entered before it is written, a restored byte leaves after. A reader
// that overlays the copy on a raw read made under the same lock therefore never
// sees one of our $CC bytes without its program byte.
function TWinDebugger.WriteBreakpointByte(VA: UInt64; Value, ProgramByte: Byte): Boolean;
begin
  if FSampleBytes = nil then
    Exit(WriteByte(VA, Value));
  EnterCriticalSection(FSampleBytesLock);
  try
    if Value = $CC then
      FSampleBytes.AddOrSetValue(VA, ProgramByte);
    Result := WriteByte(VA, Value);
    if (Value <> $CC) or not Result then
      FSampleBytes.Remove(VA);
  finally
    LeaveCriticalSection(FSampleBytesLock);
  end;
end;

{ ISamplingSupport }

procedure TWinDebugger.SetSamplingListener(const Listener: ISamplingListener);
begin
  if Listener = nil then begin
    FSamplingListener := nil;
    FSamplingBusy := False;
    EnterCriticalSection(FSampleBytesLock);
    try
      FreeAndNil(FSampleBytes);
    finally
      LeaveCriticalSection(FSampleBytesLock);
    end;
    Exit;
  end;
  // The breakpoint bytes in the target now, before the first sample.
  EnterCriticalSection(FSampleBytesLock);
  try
    if FSampleBytes = nil then
      FSampleBytes := TDictionary<UInt64, Byte>.Create;
    FSampleBytes.Clear;
    for var I := 0 to FBreakpoints.Count - 1 do
      if FBreakpoints[I].IsPlanted then
        FSampleBytes.AddOrSetValue(FBreakpoints[I].VA, FBreakpoints[I].OrigByte);
  finally
    LeaveCriticalSection(FSampleBytesLock);
  end;
  FSamplingListener := Listener;
  for var KV in FThreads do
    if KV.Value <> 0 then
      Listener.ThreadStarted(KV.Key, KV.Value);
  FSamplingBusy := not SamplingEngineBusy;
  SyncSamplingBusy;
end;

function TWinDebugger.ExportedRoutineAt(VA: UInt64; out Name: string; out EntryVA: UInt64): Boolean;
begin
  var Offset: UInt64;
  Result := ExportedSymbolAt(VA, Name, Offset, EntryVA);
end;

function TWinDebugger.SamplingEngineBusy: Boolean;
begin
  Result := FIsStopped or (FStepTid <> 0) or (FInRemoteCall <> 0) or (FRearmHeld.Count > 0) or
    (FPendingRearms.Count > 0) or FPauseRequested;
end;

procedure TWinDebugger.SyncSamplingBusy;
begin
  if FSamplingListener = nil then
    Exit;
  var Busy := SamplingEngineBusy;
  if Busy = FSamplingBusy then
    Exit;
  FSamplingBusy := Busy;
  FSamplingListener.EngineBusyChanged(Busy);
end;

procedure TWinDebugger.TellSamplerAboutThread(Tid: DWORD; Handle: THandle; Started: Boolean);
begin
  if FSamplingListener = nil then
    Exit;
  if Started then begin
    if Handle <> 0 then
      FSamplingListener.ThreadStarted(Tid, Handle);
  end
  else
    FSamplingListener.ThreadEnded(Tid);
end;

function TWinDebugger.ReadProgramBytesAnyThread(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
var
  Got: SIZE_T;
begin
  if (FProcess = 0) or FHasExited or (Size = 0) then
    Exit(False);
  EnterCriticalSection(FSampleBytesLock);
  try
    Result := ReadProcessMemory(FProcess, Pointer(VA), Buf, Size, Got) and (Got = Size);
    if Result and (FSampleBytes <> nil) then
      for var KV in FSampleBytes do
        if (KV.Key >= VA) and (KV.Key - VA < Size) then
          PByte(NativeUInt(Buf) + NativeUInt(KV.Key - VA))^ := KV.Value;
  finally
    LeaveCriticalSection(FSampleBytesLock);
  end;
  // The counting spans last, as in OverlayProgramBytes; their table has a lock
  // of its own and is read from any thread.
  if Result and FCounting.Active then
    FCounting.Overlay(VA, Buf, Size);
end;

function TWinDebugger.PatchMemoryAccess: TCodePatchMemory;
// The patch map knows no process. A write covers a run of patches inside ONE
// protection region (the map never lets a run cross one), so one
// VirtualProtectEx before and one after is exact: the old protection it
// returns is that of every page of the span. Execute-read-write, as WriteByte
// uses: the code must stay executable for the threads that may be running
// through it.
begin
  Result.Read :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    var
      Got: SIZE_T;
    begin
      Result := (FProcess <> 0) and
        Winapi.Windows.ReadProcessMemory(FProcess, Pointer(VA), Buf, Size, Got) and (Got = Size);
    end;
  Result.Write :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    var
      Written: SIZE_T;
      OldProt, Dummy: DWORD;
    begin
      if FProcess = 0 then
        Exit(False);
      // Code pages of an image are execute-read: they are made writable for
      // the write (the first write makes each page private to the process),
      // and get their own protection back. A failed change of protection
      // leaves nothing to put back.
      var Unprotected := VirtualProtectEx(FProcess, Pointer(VA), Size, PAGE_EXECUTE_READWRITE, OldProt);
      Result := WriteProcessMemory(FProcess, Pointer(VA), Buf, Size, Written) and (Written = Size);
      if Unprotected then
        VirtualProtectEx(FProcess, Pointer(VA), Size, OldProt, Dummy);
      FlushInstructionCache(FProcess, Pointer(VA), Size);
    end;
  Result.Query :=
    function(VA: UInt64; out Region: TCodePatchRegion): Boolean
    begin
      Region := Default(TCodePatchRegion);
      var Mbi := Default(MEMORY_BASIC_INFORMATION);
      if (FProcess = 0) or
         (VirtualQueryEx(FProcess, Pointer(VA), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi)) then
        Exit(False);
      Region.Base := UInt64(Mbi.BaseAddress);
      Region.Size := Mbi.RegionSize;
      Region.Accessible := (Mbi.State = MEM_COMMIT) and
        (Mbi.Protect and (PAGE_NOACCESS or PAGE_GUARD) = 0);
      Result := True;
    end;
end;

function TWinDebugger.PlantedBreakpointBytes: TArray<TCodePatchForeignByte>;
begin
  Result := nil;
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if not FBreakpoints[I].IsPlanted then
      Continue;
    var Item: TCodePatchForeignByte;
    Item.VA          := FBreakpoints[I].VA;
    Item.ProgramByte := FBreakpoints[I].OrigByte;
    Result := Result + [Item];
  end;
end;

procedure TWinDebugger.OverlayProgramBytes(VA: UInt64; Buf: Pointer; Size: NativeUInt);
begin
  // The patch map first: it tells its own $CC from a byte the program wrote
  // over it by looking at the bytes AS READ, which the breakpoints' overlay
  // would already have changed where the two share an address.
  FPatchMap.Overlay(VA, Buf, Size);
  for var I := 0 to FBreakpoints.Count - 1 do begin
    var BP := FBreakpoints[I];
    if not BP.IsPlanted then
      Continue;
    if (BP.VA < VA) or (BP.VA >= VA + Size) then
      Continue;
    PByte(NativeUInt(Buf) + NativeUInt(BP.VA - VA))^ := BP.OrigByte;
  end;
  // The counting spans last: a breakpoint on a counting site saved the
  // patch's first byte, so only now is every span the patch as written, and
  // its bytes become the program's.
  if FCounting.Active then
    FCounting.Overlay(VA, Buf, Size);
end;

function TWinDebugger.ReadCodeExact(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
begin
  Result := ReadCodeMemoryAt(VA, Buf, Size) = Size;
end;

function TWinDebugger.ThreadHandle(TID: DWORD): THandle;
begin
  if not FThreads.TryGetValue(TID, Result) then
    Result := 0;
end;

function TWinDebugger.TryGetThreadTeb(TID: DWORD; out TebVA: UInt64;
  out Reason: string): Boolean;
// The TEB of a thread in the TARGET, as the target's own code sees it.
//
// `NtQueryInformationThread(ThreadBasicInformation)` answers in the debugger's
// own bitness: for a WOW64 thread it reports the 64-bit TEB, which is NOT where
// the 32-bit code stores its last error. TWin32Debugger overrides this to cross
// that gap, which is why the whole lookup is one virtual method rather than an
// offset table.
//
// The result is self-checked rather than trusted: NtTib.Self inside the TEB
// must point back at the TEB. A layout that has moved, or a thread that has
// exited underneath us, then produces False instead of a plausible number read
// out of the wrong place.
const
  TEB64_SELF_OFFSET = $30;
begin
  TebVA  := 0;
  Reason := '';
  var H := ThreadHandle(TID);
  if H = 0 then begin
    Reason := Format('thread %d is not known to this session', [TID]);
    Exit(False);
  end;
  var Info := Default(TThreadBasicInformation);
  var Returned: ULONG := 0;
  if NtQueryInformationThread(H, ThreadBasicInformation, @Info,
       SizeOf(Info), @Returned) < 0 then begin
    Reason := 'NtQueryInformationThread failed';
    Exit(False);
  end;
  var Candidate := UInt64(Info.TebBaseAddress);
  if Candidate = 0 then begin
    Reason := 'the thread reports no TEB';
    Exit(False);
  end;
  var SelfPtr: UInt64 := 0;
  if not ReadProcessMemoryAt(Candidate + TEB64_SELF_OFFSET, @SelfPtr, SizeOf(SelfPtr)) then begin
    Reason := 'the TEB could not be read';
    Exit(False);
  end;
  if SelfPtr <> Candidate then begin
    Reason := Format('TEB self-check failed at $%x (NtTib.Self = $%x)', [Candidate, SelfPtr]);
    Exit(False);
  end;
  TebVA  := Candidate;
  Result := True;
end;

function TWinDebugger.TryGetThreadLastError(TID: DWORD;
  out LastError, LastStatus: DWORD; out Reason: string): Boolean;
// LastErrorValue and LastStatusValue live at fixed offsets in the TEB. The
// offsets differ per bitness, so the pair travels with the TEB lookup that knows
// which TEB it just found (LastErrorOffset / LastStatusOffset, overridden by
// TWin32Debugger alongside TryGetThreadTeb).
begin
  LastError  := 0;
  LastStatus := 0;
  if TID = 0 then
    TID := GetStoppedThreadId;
  var TebVA: UInt64;
  if not TryGetThreadTeb(TID, TebVA, Reason) then
    Exit(False);
  if not ReadProcessMemoryAt(TebVA + LastErrorOffset, @LastError, SizeOf(LastError)) then begin
    Reason := 'the TEB was located but LastError could not be read';
    Exit(False);
  end;
  // A failure to read the status is not a failure of the call: the error is the
  // value callers ask for, and the two live far apart in the TEB.
  if not ReadProcessMemoryAt(TebVA + LastStatusOffset, @LastStatus, SizeOf(LastStatus)) then
    LastStatus := 0;
  Result := True;
end;

function TWinDebugger.LastErrorOffset: Cardinal;
begin
  Result := $68;    // TEB64.LastErrorValue
end;

function TWinDebugger.LastStatusOffset: Cardinal;
begin
  Result := $1250;  // TEB64.LastStatusValue
end;

function TWinDebugger.FindBreakpointByVA(VA: UInt64): Integer;
// With one record at an address -- every case but the ones below -- this is
// that record. Where a one-shot and a persistent record share an address (a
// user breakpoint set on a step's target while the step was in flight) the
// persistent one answers: its hit path already knows how to be a step's
// landing, which is the design PlantStepBp relies on when the user breakpoint
// was there first. A refused record was never written and takes no hit.
begin
  Result := -1;
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if (FBreakpoints[I].VA <> VA) or FBreakpoints[I].Refused then
      Continue;
    if not FBreakpoints[I].IsOneShot then
      Exit(I);
    if Result < 0 then
      Result := I;
  end;
end;

function TWinDebugger.FindOneShotByVA(VA: UInt64): Integer;
begin
  for var I := 0 to FBreakpoints.Count - 1 do
    if (FBreakpoints[I].VA = VA) and FBreakpoints[I].IsOneShot then
      Exit(I);
  Result := -1;
end;

function TWinDebugger.PlantedRecordAt(VA: UInt64; ExceptIndex: Integer): Integer;
begin
  for var I := 0 to FBreakpoints.Count - 1 do
    if (I <> ExceptIndex) and FBreakpoints[I].IsPlanted and (FBreakpoints[I].VA = VA) then
      Exit(I);
  Result := -1;
end;

function TWinDebugger.PersistentRecordIsPlantedAt(VA: UInt64): Boolean;
begin
  for var I := 0 to FBreakpoints.Count - 1 do
    if (FBreakpoints[I].VA = VA) and FBreakpoints[I].IsPlanted and
       not FBreakpoints[I].IsOneShot then
      Exit(True);
  Result := False;
end;

function TWinDebugger.SourceRecordExists(const SourceFile: string; Line: Integer;
  VA: UInt64): Boolean;
begin
  for var I := 0 to FBreakpoints.Count - 1 do begin
    var Other := FBreakpoints[I];
    if (Other.VA = VA) and (not Other.IsOneShot) and (Other.Kind = bkSource) and
       (Other.SourceLine = Line) and SameText(Other.SourceFile, SourceFile) then
      Exit(True);
  end;
  Result := False;
end;

procedure TWinDebugger.ArmPendingRearm(Tid: DWORD; VA: UInt64; StepOffOnly: Boolean);
begin
  // A thread executes one instruction between two of its traps, so it cannot
  // owe two addresses. Should an entry for another address ever be found, it
  // is completed rather than dropped: dropping it is how a breakpoint dies.
  var Old: TPendingRearm;
  if FPendingRearms.TryGetValue(Tid, Old) and (Old.VA <> VA) then
    RearmInt3At(Old.VA);
  var Pending := Default(TPendingRearm);
  Pending.VA          := VA;
  Pending.StepOffOnly := StepOffOnly;
  // Read once here, not at every continue the hold is decided at.
  var Bytes: TBytes;
  var Got := ProgramBytesAt(VA, Bytes);
  Pending.AtSystemCall := (Got > 0) and IsSystemCallInstruction(Bytes, Got);
  FPendingRearms.AddOrSetValue(Tid, Pending);
  FRearmArmedInEventTid := Tid;
  SetTrapFlag(Tid, True);
  // A thread a step's isolation keeps frozen (a hit queued behind the step's
  // start) cannot run its instruction until the step ends: the byte goes back
  // meanwhile, so that the stepping thread meets it.
  if FStepFrozenTids.Contains(Tid) then
    ParkFrozenRearmOwners;
end;

// The single step a pending re-arm waits for will not come: the instruction
// itself raised an exception (the dispatch discards the trap flag,
// docs/EH_FORMAT_NOTES.md), or the thread is gone. The address is planted
// again NOW. Left pending, it would stay without its $CC until the next
// repost -- with a hit on another thread in between it used to be forgotten
// altogether.
procedure TWinDebugger.CompletePendingRearm(Tid: DWORD; ThreadIsAlive: Boolean;
  const Why: string);
begin
  // A run past a `rep` the thread was making ends with it (an exception mid
  // way, the thread's exit): its one-shot goes too.
  AbandonRunPast(Tid);
  var Pending: TPendingRearm;
  if not FPendingRearms.TryGetValue(Tid, Pending) then
    Exit;
  FPendingRearms.Remove(Tid);
  if ThreadIsAlive then
    SetTrapFlag(Tid, False);
  RearmInt3At(Pending.VA);
  DapLog(Format('Pending re-arm of $%x on tid %d completed without its single step: %s',
    [Pending.VA, Tid, Why]));
end;

{ ---------------------------------------------------------------------------
  The other threads are held while a breakpoint's byte is away
  (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Persistent breakpoint re-arming").

  The byte of a breakpoint is taken away for ONE thread and ONE instruction.
  Every other thread used to run in that window, and with threads passing a
  breakpoint in a tight loop the byte was away for most of the time the
  process ran: a third thread passed a conditional breakpoint eight times out
  of eight without a stop. So while a thread that owes a re-arm runs its
  instruction, every other thread is suspended (once, whatever else suspended
  it), and released when no owner runs any more.

  Chosen over executing the instruction out of line (a displaced copy, the
  relocator): every instruction can be held for, a copy only of what the
  relocator can relocate, and a second mechanism would have been needed for
  the rest anyway. The cost is two calls per other thread and pass of a
  breakpoint that does not stop (measured: docs/DAP_DEBUGGER_ARCHITECTURE.md).

  What it must not do:
    - hold a thread that owes a re-arm itself: two threads at one breakpoint
      run their instructions side by side (each under its trap flag);
    - wait on an owner that cannot run: a step's isolation freezes threads,
      and an owner frozen so has its byte planted again
      (ParkFrozenRearmOwners) and takes it away when it traps on it; the same
      for an owner another party keeps suspended (SettleRearmOwners), and the
      watchdog for whatever a continue cannot see (CheckRearmHoldWatchdog);
    - wait on an owner that has left its instruction unseen: it is found at
      the next continue and its re-arm completed (RearmOwnerHasLeft);
    - hold across a system call (syscall / sysenter / int n): the one
      instruction can wait in the kernel for a held thread. No hold then;
    - outlive a stop (a synthetic call at the stop runs the program), a pause
      (the break-in thread must run), a detach or the process.
  --------------------------------------------------------------------------- }

const
  // Silence after which the hold's watchdog releases the held threads. One
  // instruction takes nanoseconds and a `rep` over megabytes milliseconds; a
  // quarter of a second is far past both and short enough not to be felt.
  REARM_HOLD_WATCHDOG_MS = 250;

// An owner RUNS when it can execute its instruction now: not frozen by a
// step's isolation, not kept suspended by another party, not given up on by
// the watchdog, and not running past a `rep` towards an address whose byte is
// away for another thread (RunPastEndIsAway).
function TWinDebugger.RearmOwnerRuns(Tid: DWORD): Boolean;
begin
  if not FPendingRearms.ContainsKey(Tid) then
    Exit(False);
  if FStepFrozenTids.Contains(Tid) then
    Exit(False);
  if FRearmSuspendedOwners.ContainsKey(Tid) or FRearmExemptOwners.ContainsKey(Tid) then
    Exit(False);
  Result := not RunPastEndIsAway(Tid);
end;

function TWinDebugger.RearmHoldIsNeeded: Boolean;
begin
  Result := False;
  for var Owing in FPendingRearms do begin
    if not RearmOwnerRuns(Owing.Key) then
      Continue;
    if Owing.Value.AtSystemCall then
      Exit(False);
    Result := True;
  end;
end;

// Two threads can run past the same `rep` to the same address. The first to
// arrive steps off the one-shot there with its byte away (the second one's run
// still needs the record), and a foreign thread that meets the one-shot does
// the same. In that one instruction the second owner, which runs because owners
// are never held, could finish its `rep` and pass the address unseen: its run
// never ended, its re-arm stayed owed, and every other thread was held at every
// continue from then on. It waits instead, until the byte is back.
function TWinDebugger.RunPastEndIsAway(Tid: DWORD): Boolean;
begin
  var Run: TRunPast;
  if (FRunPasts.Count = 0) or not FRunPasts.TryGetValue(Tid, Run) then
    Exit(False);
  if PlantedRecordAt(Run.ToVA) >= 0 then
    Exit(False);
  for var Other in FPendingRearms do
    if (Other.Key <> Tid) and (Other.Value.VA = Run.ToVA) then
      Exit(True);
  Result := False;
end;

// Read while the process is frozen (at a continue). A plain owner stands on
// the address it owes until it has executed the instruction (or one byte past
// it, trapped on that address planted again, see below). Anywhere else it has
// executed it under the trap flag the arm set, and its single step is on its
// way -- queued behind other events, or still being raised inside the kernel,
// where a thread can stay frozen across several events of other threads --
// unless an event of the thread has been read since it last stood on the
// address (EventSinceOnVA): then that single step was consumed elsewhere and
// will never complete the entry, and only then has the owner left.
// Completed while its single step was on its way, the entry stopped saying
// that the thread owed the engine an event: a detach at a stop that came
// first did not wait for it, and it reached the detached program as an
// unhandled single-step exception (docs/DAP_DEBUGGER_ARCHITECTURE.md, "The
// detach"). The program's own trap flag cannot tell the two apart: the
// context of a thread that has just taken its single step can still show it
// set. An owner running past a `rep` stands on the `rep`, on the run's
// end (about to trap there), or one byte past the end with the one-shot in
// place (trapped there, the event queued). A one-byte instruction at the end
// executed while its byte was away leaves the thread there too; that is why
// such an owner waits while the byte is away (RunPastEndIsAway).
function TWinDebugger.RearmOwnerHasLeft(Tid: DWORD; const Pending: TPendingRearm; out Pc: UInt64;
  out StepOnItsWay: Boolean): Boolean;
begin
  Pc := 0;
  StepOnItsWay := False;
  var Regs: TRegisterSnapshot;
  if (not ReadThreadRegisters(Tid, Regs)) or (Regs.Pc = 0) then
    Exit(False);
  Pc := Regs.Pc;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  // One byte past the address it owes: it trapped on that address, planted
  // again under it by someone else (another owner's completion, a probe, the
  // byte parked for it), and that trap is queued -- the path that takes the
  // byte away again needs the entry. Taken for gone, the entry was completed
  // and the queued trap counted as a new hit: a conditional breakpoint stopped
  // twice for one pass. (Or a one-byte instruction ran and its single step is
  // queued: kept, it completes as usual.)
  var OnItsTrap := Regs.Pc = Pending.VA + 1;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  if (Regs.Pc = Pending.VA) or OnItsTrap then
    Exit(False);
  var Run: TRunPast;
  if (FRunPasts.Count > 0) and FRunPasts.TryGetValue(Tid, Run) and (Run.FromVA = Pending.VA) then begin
    if Regs.Pc = Run.ToVA then
      Exit(False);
    // Trapped on the end's one-shot, the event queued. Its byte can be away
    // by now (another run that ends there arrived first and steps off it);
    // the record is still there for this run. Passing the end while the byte
    // was away is what RunPastEndIsAway prevents.
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    var TrappedAtTheEnd := Regs.Pc = Run.ToVA + 1;
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    Exit(not (TrappedAtTheEnd and (FindBreakpointByVA(Run.ToVA) >= 0)));
  end;
  if not Pending.EventSinceOnVA then begin
    StepOnItsWay := True;
    Exit(False);
  end;
  Result := True;
end;

procedure TWinDebugger.SetRearmEventSinceOnVA(Tid: DWORD; Seen: Boolean);
begin
  var Pending: TPendingRearm;
  if (not FPendingRearms.TryGetValue(Tid, Pending)) or (Pending.EventSinceOnVA = Seen) then
    Exit;
  Pending.EventSinceOnVA := Seen;
  FPendingRearms[Tid] := Pending;
end;

procedure TWinDebugger.ParkRearmOwner(Tid: DWORD; const Pending: TPendingRearm; const Why: string);
begin
  // Another owner of the same address runs: the byte stays away for it.
  for var Other in FPendingRearms do
    if (Other.Key <> Tid) and (Other.Value.VA = Pending.VA) and RearmOwnerRuns(Other.Key) then
      Exit;
  if PlantedRecordAt(Pending.VA) >= 0 then
    Exit;
  // A probe's $CC is there: the address traps already (the probe records the
  // hit and gives its byte back), and planting the breakpoint over it would
  // take the byte from the probe.
  var ProbeByte: Byte;
  if FPatchMap.Active and FPatchMap.HoldsInt3At(Pending.VA, ProbeByte) then
    Exit;
  RearmInt3At(Pending.VA);
  DapLog(Format('Re-arm of $%x owed by tid %d, %s: planted again until the thread runs',
    [Pending.VA, Tid, Why]));
end;

procedure TWinDebugger.SettleRearmOwners;
begin
  for var Owing in FPendingRearms.ToArray do begin
    var Tid := Owing.Key;
    if FStepFrozenTids.Contains(Tid) or FRearmExemptOwners.ContainsKey(Tid) then
      Continue;
    var TH := ThreadHandle(Tid);
    if TH = 0 then
      Continue;
    // Left its instruction unseen: the run's end skipped inside a call the
    // debugger made, an end passed while its byte was away. Held for, it
    // kept every other thread suspended while it ran free.
    // (Armed while handling this event: it stands on its address, put there
    // by the arm. Not read -- the commonest continue, a hit that does not stop.)
    // Past the instruction with its single step still to come, it is kept,
    // and runs as an owner until that step arrives. Found on the address, it
    // is released from it again by this continue.
    if Tid <> FRearmArmedInEventTid then begin
      var Pc: UInt64;
      var StepOnItsWay: Boolean;
      if RearmOwnerHasLeft(Tid, Owing.Value, Pc, StepOnItsWay) then begin
        Inc(FStaleRearmOwnersCompleted);
        CompletePendingRearm(Tid, True, Format('its thread had left the instruction: found at $%x at a continue', [Pc]));
        Continue;
      end;
      if StepOnItsWay then
        Inc(FRearmStepsFoundOnTheirWay)
      else if Pc = Owing.Value.VA then
        SetRearmEventSinceOnVA(Tid, False);
    end;
    // Waits for the byte at its run's end; the hold keeps it as it is.
    if RunPastEndIsAway(Tid) then
      Continue;
    // An owner held while it was not one is judged on its own now.
    DropFromRearmHold(Tid, True);
    // Kept suspended by another party (the program's SuspendThread, a crash
    // reporter's thread snapshot, a suspend that landed while the thread was
    // in the kernel delivering its trap): it cannot run its instruction, and
    // the thread that would resume it may be one the hold suspends. A
    // SuspendThread / ResumeThread pair reads the count without changing it.
    var Count := SuspendThread(TH);
    if Count = DWORD(-1) then
      Continue;
    ResumeThread(TH);
    if RearmHoldSeamsForTests.IgnoreSuspendCount then
      Count := 0;
    if Count = 0 then begin
      FRearmSuspendedOwners.Remove(Tid);
      Continue;
    end;
    if not FRearmSuspendedOwners.ContainsKey(Tid) then begin
      Inc(FRearmOwnersFoundSuspended);
      FRearmSuspendedOwners.Add(Tid, True);
      DapLog(Format('Tid %d owes the re-arm of $%x and is suspended by another party (count %d): ' +
        'nobody is held for it', [Tid, Owing.Value.VA, Count]));
    end;
    ParkRearmOwner(Tid, Owing.Value, 'suspended by another party');
  end;
end;

// Decided at every continue while a re-arm is owed or a thread is held
// (ContinueEvent), so that no event is released into a process where an
// owner runs and the others are not held -- and at no other moment: a hit's
// condition can call a function in the program, which must find the other
// threads running as it did before (FInRemoteCall).
procedure TWinDebugger.ApplyRearmHold;
begin
  if FIsStopped or FPauseRequested or (FInRemoteCall <> 0) or not FRearmHoldEnabled then begin
    ReleaseRearmHold('no hold now');
    Exit;
  end;
  SettleRearmOwners;
  if not RearmHoldIsNeeded then begin
    ReleaseRearmHold('no thread owes a re-arm that runs');
    Exit;
  end;
  // From an empty hold -- every pass of a breakpoint that does not stop --
  // nothing is looked up. Re-applied over held threads (an event of another
  // owner, a thread created meanwhile), they are indexed once.
  var HeldIndex: TDictionary<DWORD, Boolean> := nil;
  if FRearmHeld.Count > 0 then begin
    HeldIndex := TDictionary<DWORD, Boolean>.Create(FRearmHeld.Count);
    for var Held in FRearmHeld do
      HeldIndex.AddOrSetValue(Held.Tid, True);
  end;
  try
    for var KV in FThreads do begin
      if KV.Value = 0 then
        Continue;
      var Held := (HeldIndex <> nil) and HeldIndex.ContainsKey(KV.Key);
      if RearmOwnerRuns(KV.Key) then begin
        // It owes a re-arm itself now (a hit queued while others were held):
        // it runs its instruction like every other owner.
        if Held then
          DropFromRearmHold(KV.Key, True);
        Continue;
      end;
      if Held or (SuspendThread(KV.Value) = DWORD(-1)) then
        Continue;
      var Entry: TRearmHeldThread;
      Entry.Tid    := KV.Key;
      Entry.Handle := KV.Value;
      FRearmHeld.Add(Entry);
    end;
  finally
    HeldIndex.Free;
  end;
end;

procedure TWinDebugger.ReleaseRearmHold(const Why: string);
begin
  if FRearmHeld.Count = 0 then
    Exit;
  for var Held in FRearmHeld do
    ResumeThread(Held.Handle);
  // Emptied, not cleared: Clear frees the storage, and the next pass would
  // grow it again from nothing (with a TDictionary that cost 25 to 35 us more
  // per pass at 64 threads).
  FRearmHeld.Count := 0;
end;

procedure TWinDebugger.DropFromRearmHold(Tid: DWORD; Resume: Boolean);
begin
  for var I := FRearmHeld.Count - 1 downto 0 do begin
    if FRearmHeld[I].Tid <> Tid then
      Continue;
    if Resume then
      ResumeThread(FRearmHeld[I].Handle);
    FRearmHeld.Delete(I);
    Exit;
  end;
end;

// The hold waits for an owner's single step or run's end, and nothing else
// runs meanwhile. An owner that cannot run for a reason the continue could not
// see (suspended after it, blocked in the kernel) would keep every other
// thread suspended for ever. No debug event for REARM_HOLD_WATCHDOG_MS while
// threads are held: the owners are given up on until their next event, their
// byte goes back (an owner that runs later traps on it, and the trap takes it
// away again without counting a hit), and the hold is released.
procedure TWinDebugger.CheckRearmHoldWatchdog;
begin
  if FRearmHeld.Count = 0 then
    Exit;
  if GetTickCount64 - FLastContinueTick < REARM_HOLD_WATCHDOG_MS then
    Exit;
  var Owners := '';
  for var Owing in FPendingRearms.ToArray do begin
    if not RearmOwnerRuns(Owing.Key) then
      Continue;
    FRearmExemptOwners.AddOrSetValue(Owing.Key, True);
    ParkRearmOwner(Owing.Key, Owing.Value, 'given up on by the hold''s watchdog');
    Owners := Owners + Format(' %d ($%x)', [Owing.Key, Owing.Value.VA]);
  end;
  Inc(FRearmHoldWatchdogReleases);
  DapLog(Format('Hold watchdog: no debug event for %d ms while %d thread(s) were held for the re-arm of' +
    '%s; released', [REARM_HOLD_WATCHDOG_MS, FRearmHeld.Count, Owners]));
  ReleaseRearmHold('watchdog');
end;

procedure TWinDebugger.RearmOwnersChanged;
begin
  if FPendingRearms.Count = 0 then
    ReleaseRearmHold('every re-arm is complete')
  else
    ApplyRearmHold;
end;

procedure TWinDebugger.ParkFrozenRearmOwners;
begin
  for var Owing in FPendingRearms.ToArray do
    if FStepFrozenTids.Contains(Owing.Key) then
      ParkRearmOwner(Owing.Key, Owing.Value, 'frozen by a step');
end;

function TWinDebugger.ProgramBytesAt(VA: UInt64; out Bytes: TBytes): Integer;
begin
  SetLength(Bytes, 16);
  Result := Integer(ReadCodeMemoryAt(VA, @Bytes[0], Length(Bytes)));
  if Result < 0 then
    Result := 0;
end;

function TWinDebugger.RepStringLengthAt(VA: UInt64): Integer;
begin
  var Bytes: TBytes;
  var Got := ProgramBytesAt(VA, Bytes);
  if Got <= 0 then
    Exit(0);
  Result := RepStringInstructionLength(Bytes, Got, TargetLayout.PointerSize = 8);
end;

{ ---------------------------------------------------------------------------
  A run past a `rep` string instruction (docs/DAP_DEBUGGER_ARCHITECTURE.md,
  "Persistent breakpoint re-arming", "A breakpoint on a rep instruction").

  Under the trap flag such an instruction traps once per ITERATION, with the
  program counter still on it. Two things single-step it:

    - a breakpoint's re-arm: the single step retired one iteration, and the
      byte went back under a thread that had not finished the instruction, so
      the breakpoint stopped once per iteration (six continues, six stops at
      one `rep movsb`, both bitnesses);
    - a step into or over: one event per iteration, and a step into gave up
      after 10 000 of them, in the middle of the instruction.

  Both now run to the instruction after it on a one-shot, as an instruction
  step already did: the re-arm completes there (the other threads stay held
  meanwhile), and the landing is judged as the landing of the single step
  that would have completed the instruction. A record already at that address
  (a user breakpoint, an instruction step's own one-shot) ends the run with
  its hit instead.
  --------------------------------------------------------------------------- }

procedure TWinDebugger.StartRunPast(Tid: DWORD; FromVA, ToVA: UInt64; OwesRearm: Boolean);
begin
  AbandonRunPast(Tid);
  var Run: TRunPast;
  Run.FromVA     := FromVA;
  Run.ToVA       := ToVA;
  Run.OwesRearm  := OwesRearm;
  Run.OwnOneShot := FindBreakpointByVA(ToVA) < 0;
  if Run.OwnOneShot then begin
    var BP := Default(TBreakpointRec);
    BP.VA        := ToVA;
    BP.IsOneShot := True;
    BP.RunPast   := True;
    PlantInt3(BP);
    FBreakpoints.Add(BP);
  end;
  FRunPasts.AddOrSetValue(Tid, Run);
  DapLog(Format('Run past the rep instruction at $%x to $%x on tid %d (re-arm owed: %s, own one-shot: %s)',
    [FromVA, ToVA, Tid, BoolToStr(OwesRearm, True), BoolToStr(Run.OwnOneShot, True)]));
end;

procedure TWinDebugger.AbandonRunPast(Tid: DWORD);
begin
  var Run: TRunPast;
  if not FRunPasts.TryGetValue(Tid, Run) then
    Exit;
  FRunPasts.Remove(Tid);
  if not Run.OwnOneShot then
    Exit;
  // Another thread's run that ends at the same address found this record there
  // and planted none: the record stays, and is that run's now.
  if HandOverRunPastOneShot(Run.ToVA) then
    Exit;
  for var I := FBreakpoints.Count - 1 downto 0 do
    if FBreakpoints[I].RunPast and (FBreakpoints[I].VA = Run.ToVA) then
      DeleteBreakpointRecord(I);
end;

function TWinDebugger.HandOverRunPastOneShot(ToVA: UInt64): Boolean;
begin
  Result := False;
  for var Other in FRunPasts.ToArray do begin
    if Other.Value.ToVA <> ToVA then
      Continue;
    var Taken := Other.Value;
    Taken.OwnOneShot := True;
    FRunPasts[Other.Key] := Taken;
    Result := True;
  end;
end;

procedure TWinDebugger.AbandonStepRunPasts;
begin
  for var Run in FRunPasts.ToArray do
    if not Run.Value.OwesRearm then
      AbandonRunPast(Run.Key);
end;

function TWinDebugger.OnlyRunPastRecordsAt(VA: UInt64): Boolean;
begin
  for var I := 0 to FBreakpoints.Count - 1 do
    if (FBreakpoints[I].VA = VA) and (not FBreakpoints[I].Refused) and not FBreakpoints[I].RunPast then
      Exit(False);
  Result := True;
end;

function TWinDebugger.SingleStepDecidesStepOf(Tid: DWORD): Boolean;
begin
  if StepTargetHitByOtherThread(Tid) then
    Exit(False);
  case FStepMode of
    smInto:  Result := True;
    smInstr: Result := FInstrStepTrapFlag and (Tid = FInstrStepTid);
    smOver:  Result := (FStepOverVA = 0) and (FStepResumeVA = 0);
  else
    Result := False;
  end;
end;

function TWinDebugger.StepTargetLandsAt(BpVA: UInt64; Tid: DWORD): Boolean;
begin
  if InstrStepLandedAt(BpVA, Tid) then begin
    EndInstructionStep;
    ReportStopped(srStep, BpVA);
    Exit(True);
  end;
  if ExcStepLandedAt(BpVA, Tid) then begin
    EndExceptionStep;
    ReportStopped(srStep, BpVA);
    Exit(True);
  end;
  if (FStepMode in [smOver, smOut]) and (FStepOverVA <> 0) and (BpVA = FStepOverVA) and
     not StepTargetHitByOtherThread(Tid) then begin
    LandOnStepTarget(BpVA, Tid);
    Exit(True);
  end;
  Result := False;
end;

procedure TWinDebugger.LandOnStepTarget(BpVA: UInt64; Tid: DWORD);
begin
  if StepTargetWaitsForSymbols(BpVA, Tid) then
    Exit;
  if StepIntoReturnLanding(BpVA, Tid) then
    Exit;
  FStepOverVA := 0;
  ReportStopped(srStep, BpVA);
end;

{ ---------------------------------------------------------------------------
  A step in a module whose symbols are on their way
  (docs/DAP_DEBUGGER_ARCHITECTURE.md, "A step into a module whose symbols are
  on their way").

  "No line at this address" decides a step: a step into takes the callee for
  code without source and runs to its return address. While the module's
  symbols are still being read the answer is not "no" but "not yet". The engine
  then keeps the debug event of the landing. That is the state of a reported
  stop in all but the report: the kernel holds every thread of the program, the
  loop goes on turning (commands, the program's output, the front end's
  requests), and the session can register what the prefetcher has finished with
  nothing executing. Each turn asks again; once nothing is on its way any more
  the landing is judged as if it had just been read, with whatever is known
  then. A load that failed ends the wait like one that succeeded, and the
  landing is then one without source.
  --------------------------------------------------------------------------- }

procedure TWinDebugger.SetSymbolWaitAdvice(const Pending: TOnLineSymbolsPending;
  const Changed: TOnSymbolWaitChanged);
begin
  FOnLineSymbolsPending := Pending;
  FOnSymbolWaitChanged  := Changed;
end;

function TWinDebugger.SymbolWait: TSymbolWaitState;
begin
  Result := Default(TSymbolWaitState);
  if not FSymbolWait.Active then
    Exit;
  Result.Waiting    := True;
  Result.VA         := FSymbolWait.VA;
  Result.ModuleName := FSymbolWait.ModuleName;
  Result.ElapsedMs  := GetTickCount64 - FSymbolWait.SinceTick;
end;

function TWinDebugger.LineSymbolsPendingFor(VA: UInt64; out ModuleName: string): Boolean;
begin
  ModuleName := '';
  if SymbolWaitOffForTests or not Assigned(FOnLineSymbolsPending) then
    Exit(False);
  try
    Result := FOnLineSymbolsPending(VA, ModuleName);
  except
    on E: Exception do begin
      // Read as "nothing is coming": a step must not wait for an answer nobody
      // can give.
      DapLog(Format('Asking whether the symbols of $%x are on their way raised %s: %s', [VA, E.ClassName, E.Message]));
      Result := False;
    end;
  end;
end;

function TWinDebugger.LinesArePendingAt(VA: UInt64; out ModuleName: string): Boolean;
begin
  ModuleName := '';
  var Loc: TSourceLocation;
  if (VA = 0) or FDebugInfo.RvaToSourceLine(VAToRva(VA), Loc) then
    Exit(False);
  Result := LineSymbolsPendingFor(VA, ModuleName);
end;

procedure TWinDebugger.BeginSymbolWait(Kind: TSymbolWaitKind; VA: UInt64; Tid: DWORD; const ModuleName: string);
begin
  FSymbolWait            := Default(TSymbolWait);
  FSymbolWait.Active     := True;
  FSymbolWait.Kind       := Kind;
  FSymbolWait.VA         := VA;
  FSymbolWait.Tid        := Tid;
  FSymbolWait.ModuleName := ModuleName;
  FSymbolWait.SinceTick  := GetTickCount64;
  DapLog(Format('Step: $%x is in %s, whose symbols are still being read: waiting for them', [VA, ModuleName]));
  // A command waits at the stop it was given at, which holds its event already.
  if Kind <> swkCommand then begin
    FStoppedTid            := Tid;
    FStopEventTid          := 0;
    FIsStopped             := True;
    FPendingContinueStatus := DBG_CONTINUE;
    ForgetCachedFrames;
  end;
  if FSamplingListener <> nil then
    SyncSamplingBusy;
end;

function TWinDebugger.LandingWaitsForSymbols(const Ev: TDebugEvent; VA: UInt64): Boolean;
begin
  var ModuleName: string;
  Result := LineSymbolsPendingFor(VA, ModuleName);
  if not Result then
    Exit;
  BeginSymbolWait(swkLanding, VA, Ev.dwThreadId, ModuleName);
  FSymbolWait.Event := Ev;
  NotifySymbolWaitChanged;
end;

function TWinDebugger.StepTargetWaitsForSymbols(VA: UInt64; Tid: DWORD): Boolean;
begin
  var ModuleName: string;
  Result := LinesArePendingAt(VA, ModuleName);
  if not Result then
    Exit;
  BeginSymbolWait(swkStepTarget, VA, Tid, ModuleName);
  NotifySymbolWaitChanged;
end;

function TWinDebugger.CommandWaitsForSymbols(const Cmd: TCommand): Boolean;
begin
  var Tid := Cmd.ThreadId;
  if Tid = 0 then
    Tid := FStoppedTid;
  var VA := CurrentRIP(Tid);
  var ModuleName: string;
  Result := LinesArePendingAt(VA, ModuleName);
  if not Result then
    Exit;
  BeginSymbolWait(swkCommand, VA, Tid, ModuleName);
  FSymbolWait.Command := Cmd;
  NotifySymbolWaitChanged;
end;

procedure TWinDebugger.CheckSymbolWait;
begin
  if not FSymbolWait.Active then
    Exit;
  var ModuleName: string;
  if LineSymbolsPendingFor(FSymbolWait.VA, ModuleName) then
    Exit;
  var Wait := FSymbolWait;
  EndSymbolWait('nothing more is on its way');
  if Wait.Kind = swkCommand then begin
    ExecuteCommand(Wait.Command);
    Exit;
  end;
  FIsStopped := False;
  RestartStepIsolationClock;
  if Wait.Kind = swkLanding then
    JudgeSingleStepLanding(Wait.Event, Wait.VA)
  else
    LandOnStepTarget(Wait.VA, Wait.Tid);
end;

procedure TWinDebugger.EndSymbolWait(const Why: string);
begin
  if not FSymbolWait.Active then
    Exit;
  DapLog(Format('Step: the wait for the symbols of %s ends after %d ms: %s',
    [FSymbolWait.ModuleName, GetTickCount64 - FSymbolWait.SinceTick, Why]));
  FSymbolWait := Default(TSymbolWait);
  NotifySymbolWaitChanged;
end;

// The program stands still already, so there is no thread to break in with: the
// stop is where the step waits.
procedure TWinDebugger.PauseTheSymbolWait;
begin
  var VA := FSymbolWait.VA;
  EndSymbolWait('pause requested');
  FStepOverVA := 0;
  ReportStopped(srPause, VA);
end;

procedure TWinDebugger.NotifySymbolWaitChanged;
begin
  if not Assigned(FOnSymbolWaitChanged) then
    Exit;
  try
    FOnSymbolWaitChanged();
  except
    on E: Exception do
      DapLog(Format('Telling that a step waits for symbols raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

procedure TWinDebugger.RestartStepIsolationClock;
begin
  if not FStepFreezeActive then
    Exit;
  FStepIsoQuietSince := GetTickCount64;
  FStepIsoLastProbe  := FStepIsoQuietSince;
  FStepIsoCpuAtQuiet := ThreadCpuTime100ns(FStepTid);
end;

function TWinDebugger.StepIntoReturnLanding(BpVA: UInt64; Tid: DWORD): Boolean;
begin
  if (FStepIntoReturnVA = 0) or (BpVA <> FStepIntoReturnVA) or (FStepMode <> smOut) then
    Exit(False);
  FStepIntoReturnVA := 0;
  // The lookup of a dynamic method returned into the stub that called it.
  if IsInStepStub(BpVA) then begin
    ResumeStepInto(BpVA, Tid);
    Exit(True);
  end;
  if not FStepHasFromLoc then
    Exit(False);
  var Loc: TSourceLocation;
  if not FDebugInfo.RvaToSourceLine(VAToRva(BpVA), Loc) then
    Exit(False);
  if (not SameText(Loc.SourceFile, FStepFromLoc.SourceFile)) or (Loc.Line <> FStepFromLoc.Line) then
    Exit(False);
  // The callee returned into the middle of the line the step started from
  // (`if Callee then`): the plain single-step judgement goes on to a new line.
  DapLog(Format('Step into: back from sourceless code at $%x, still on line %d: stepping on', [BpVA, Loc.Line]));
  ResumeStepInto(BpVA, Tid);
  Result := True;
end;

procedure TWinDebugger.ResumeStepInto(VA: UInt64; Tid: DWORD);
begin
  FStepOverVA := 0;
  FStepMode   := smInto;
  if not FStepFreezeActive then
    FreezeThreadsForStep(Tid);
  KeepSingleStepping(Tid, VA);
end;

function TWinDebugger.IsInStepStub(VA: UInt64): Boolean;
begin
  Result := (FStepStubStartVA <> 0) and (VA >= FStepStubStartVA) and (VA < FStepStubEndVA);
end;

function TWinDebugger.MethodTableHolds(Table, MethodVA: UInt64): Boolean;
const
  // More methods than any interface has; the walk ends before, at the first
  // entry that is not code.
  MAX_METHODS = 4096;
begin
  for var Index := 0 to MAX_METHODS - 1 do begin
    var Entry: UInt64;
    if not ReadTargetPointer(Table + UInt64(Index * TargetLayout.PointerSize), Entry) then
      Exit(False);
    if Entry = MethodVA then
      Exit(True);
    if (Entry = 0) or not AddressIsExecutable(Entry) then
      Exit(False);
  end;
  Result := False;
end;

function TWinDebugger.FindInterfaceStub(Tid: DWORD; VA: UInt64; out StubEnd: UInt64): Boolean;
begin
  StubEnd := 0;
  var Code: TBytes;
  SetLength(Code, MAX_INTERFACE_STUB_BYTES);
  // Fewer at the end of a section: the decoder takes what there is.
  SetLength(Code, ReadCodeMemoryAt(VA, @Code[0], System.Length(Code)));
  var StubLength: Integer;
  var SelfAt := DecodeInterfaceStub(Code, TargetLayout.PointerSize = 8, StubLength);
  var Regs: TRegisterSnapshot;
  if (SelfAt = ssNone) or not ReadThreadRegisters(Tid, Regs) then
    Exit(False);
  var Reference: UInt64 := 0;
  case SelfAt of
    ssRcx: Reference := Regs.Rcx;
    ssEax: Reference := Regs.Rax and $FFFFFFFF;
    ssFirstStackArgument:
      if not ReadTargetPointer(Regs.StackPtr + UInt64(TargetLayout.PointerSize), Reference) then
        Exit(False);
  end;
  var Table: UInt64;
  Result := (Reference <> 0) and ReadTargetPointer(Reference, Table) and MethodTableHolds(Table, VA);
  if Result then
    StubEnd := VA + UInt64(StubLength);
end;

function TWinDebugger.GoesThroughInterfaceStub(Tid: DWORD; VA: UInt64): Boolean;
begin
  if IsInStepStub(VA) then begin
    KeepSingleStepping(Tid, VA);
    Exit(True);
  end;
  if FStepStubStartVA <> 0 then begin
    // Out of the stub: at the method, or in the RTL's lookup of a dynamic one,
    // which returns to the stub and is nothing to stop in, with source or without.
    var ReturnVA: UInt64;
    if ReadTargetPointer(CurrentRSP(Tid), ReturnVA) and IsInStepStub(ReturnVA) then begin
      RunStepIntoToReturn(ReturnVA);
      Exit(True);
    end;
    FStepStubStartVA := 0;
    FStepStubEndVA   := 0;
  end;
  var StubEnd: UInt64;
  if not FindInterfaceStub(Tid, VA, StubEnd) then
    Exit(False);
  FStepStubStartVA := VA;
  FStepStubEndVA   := StubEnd;
  KeepSingleStepping(Tid, VA);
  Result := True;
end;

procedure TWinDebugger.RunStepIntoToReturn(ReturnVA: UInt64);
begin
  FStepMode   := smOut;
  FStepOverVA := ReturnVA;
  FStepMinSP  := 0;
  // The landing there is judged as a single step of this step into
  // would be (StepIntoReturnLanding): back on the line the step started
  // from -- `if Callee then`, the call returning mid-line -- it goes on.
  FStepIntoReturnVA := ReturnVA;
  // If a persistent BP already exists at the return address, rely on
  // the BP hit handler to report srStep -- don't plant a duplicate.
  if FindBreakpointByVA(ReturnVA) >= 0 then
    Exit;
  var BP := Default(TBreakpointRec);
  BP.VA        := ReturnVA;
  BP.IsOneShot := True;
  PlantInt3(BP);
  FBreakpoints.Add(BP);
end;

function TWinDebugger.IsJumpThroughMemoryAt(VA: UInt64): Boolean;
begin
  var Bytes: array[0..2] of Byte;
  if ReadCodeMemoryAt(VA, @Bytes[0], Length(Bytes)) <> NativeUInt(Length(Bytes)) then
    Exit(False);
  var At := 0;
  // A REX.W prefix is allowed on x64 (`rex.w jmp [rip+disp32]`).
  if (TargetLayout.PointerSize = 8) and (Bytes[0] = $48) then
    At := 1;
  Result := (Bytes[At] = $FF) and (Bytes[At + 1] = $25);
end;

function TWinDebugger.FinishRunPastAt(const Ev: TDebugEvent; BpVA: UInt64; out StepLandsOnRecord: Boolean): Boolean;
begin
  Result := False;
  StepLandsOnRecord := False;
  var Tid := Ev.dwThreadId;
  var Run: TRunPast;
  if (not FRunPasts.TryGetValue(Tid, Run)) or (Run.ToVA <> BpVA) then
    Exit;
  FRunPasts.Remove(Tid);
  // The re-arm of the `rep` completes: the run's own (a breakpoint on the
  // `rep`), or a step-off of a one-shot whose instruction was itself a `rep`.
  var StepOffOnly := False;
  var Pending: TPendingRearm;
  if FPendingRearms.TryGetValue(Tid, Pending) and (Pending.VA = Run.FromVA) then begin
    if Run.OwesRearm then
      StepOffOnly := Pending.StepOffOnly;
    FPendingRearms.Remove(Tid);
    RearmInt3At(Pending.VA);
  end;
  DapLog(Format('Run past the rep instruction at $%x ended at $%x on tid %d', [Run.FromVA, BpVA, Tid]));
  // Another thread's run ends here too and relies on the run one-shot there:
  // it stays. Otherwise the run one-shots at the address go.
  var OthersRelyOnIt := HandOverRunPastOneShot(BpVA);
  if not OthersRelyOnIt then
    for var I := FBreakpoints.Count - 1 downto 0 do
      if FBreakpoints[I].RunPast and (FBreakpoints[I].VA = BpVA) then
        DeleteBreakpointRecord(I);
  // Somebody else's record sits at the address (a user breakpoint, a step's
  // one-shot, one added at a stop meanwhile): it takes the hit. When the run's
  // end is also the landing of the step in flight on this thread, the hit is
  // that landing (finding a breakpoint that does not stop there, the host was
  // asked, the hit continued, and the re-arm's single step was judged one
  // instruction late).
  if not OnlyRunPastRecordsAt(BpVA) then begin
    StepLandsOnRecord := (not StepOffOnly) and SingleStepDecidesStepOf(Tid);
    Exit;
  end;
  if OthersRelyOnIt then begin
    // This thread steps over the byte as over any breakpoint's (the byte goes
    // back after its next instruction); the other runs wait meanwhile
    // (RunPastEndIsAway).
    SuspendInt3At(BpVA);
    ArmPendingRearm(Tid, BpVA, False);
  end;
  SetRIP(Tid, BpVA);
  FStoppedTid := Tid;
  Result := True;
  if StepOffOnly then begin
    ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
    Exit;
  end;
  // A step whose own target is this address planted nothing there, the run's
  // one-shot being there first: the step lands here. Judged as a single step
  // instead, an instruction step (a one-shot plan) continued, and the program
  // ran on.
  if StepTargetLandsAt(BpVA, Tid) then
    Exit;
  // The landing of the single step that would have completed the instruction.
  var Landing := Ev;
  Landing.Exception.ExceptionRecord.ExceptionAddress := Pointer(BpVA);
  JudgeSingleStepLanding(Landing, BpVA);
end;

function TWinDebugger.FinishRunPastInCall(const Ev: TDebugEvent; HitVA: UInt64;
  PendingSkips: TDictionary<DWORD, UInt64>; CallerHadRun: Boolean): Boolean;
begin
  Result := False;
  var Tid := Ev.dwThreadId;
  var Run: TRunPast;
  if (FRunPasts.Count = 0) or (not FRunPasts.TryGetValue(Tid, Run)) or (Run.ToVA <> HitVA) then
    Exit;
  // The calling thread's run from before the call belongs to its context,
  // which comes back when the call ends.
  if (Tid = FStoppedTid) and CallerHadRun then
    Exit;
  if RearmHoldSeamsForTests.LeaveRunEndsInCalls then
    Exit;
  FRunPasts.Remove(Tid);
  var Pending: TPendingRearm;
  if FPendingRearms.TryGetValue(Tid, Pending) and (Pending.VA = Run.FromVA) then begin
    FPendingRearms.Remove(Tid);
    RearmInt3At(Pending.VA);
  end;
  var SkipVA: UInt64;
  if PendingSkips.TryGetValue(Tid, SkipVA) and (SkipVA = Run.FromVA) then begin
    PendingSkips.Remove(Tid);
    RearmInt3At(SkipVA);
  end;
  Inc(FRunPastsFinishedInCalls);
  DapLog(Format('RunMethodCall: run past the rep instruction at $%x ended at $%x on tid %d',
    [Run.FromVA, HitVA, Tid]));
  // The run one-shots at the address go, unless another run ends there too.
  if not HandOverRunPastOneShot(HitVA) then
    for var I := FBreakpoints.Count - 1 downto 0 do
      if FBreakpoints[I].RunPast and (FBreakpoints[I].VA = HitVA) then
        DeleteBreakpointRecord(I);
  // A record still planted there (a breakpoint, another run's one-shot) is the
  // pump's to skip, as any other.
  if PlantedRecordAt(HitVA) >= 0 then
    Exit;
  SetRIP(Tid, HitVA);
  ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
  Result := True;
end;

procedure TWinDebugger.KeepSingleStepping(Tid: DWORD; PcVA: UInt64);
begin
  var RepLength := RepStringLengthAt(PcVA);
  if RepLength > 0 then begin
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    StartRunPast(Tid, PcVA, PcVA + UInt64(RepLength), False);
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    ContinueEvent(FProcessId, Tid, DBG_CONTINUE);
    Exit;
  end;
  SetTrapFlag(Tid, True);
  ContinueEvent(FProcessId, Tid, DBG_CONTINUE);
end;

// Call before any step/continue command. If RIP has a planted persistent BP,
// restore the original byte so the real instruction executes (not INT3), and
// arm the thread's pending re-arm so that the byte goes back after that ONE
// instruction.
//
// It used to go back only at the next reported stop (FRearmAfterStopVA): a
// breakpoint on the line a thread was resumed from -- stepped onto, or set on
// the current line -- was dead until something else stopped the program. In a
// loop the next pass ran straight through it; a step-out whose return address
// is the current PC (recursion) planted no one-shot there, because a
// breakpoint already owns the address, and never landed.
//
// ContinueStatus is how the pending debug event will be continued. With
// DBG_EXCEPTION_NOT_HANDLED the thread does NOT execute the instruction at its
// PC next: the exception is delivered and the handler runs, and a trap flag
// does not survive that. Nothing is taken away then. The $CC stays where it
// is while the exception is dispatched, exactly as it does when a breakpoint
// sits on any other instruction of the faulting routine, and fires if the
// handler resumes at that address.
procedure TWinDebugger.UnpatchBpAtRip(Tid: DWORD = 0; ContinueStatus: DWORD = DBG_CONTINUE);
var
  RIP: UInt64;
begin
  if Tid = 0 then
    Tid := FStoppedTid;
  RIP := CurrentRIP(Tid);
  // ANY planted persistent record, not "the" record at the address: a
  // breakpoint added on the very address the thread is parked on is planted
  // while the one that stopped it is still suspended, and looking at that one
  // alone would resume the thread onto the new $CC.
  if not PersistentRecordIsPlantedAt(RIP) then
    Exit;
  if ContinueStatus = DBG_EXCEPTION_NOT_HANDLED then begin
    DapLog(Format('UnpatchBpAtRip: INT3 at $%x left in place, the exception is being delivered', [RIP]));
    Exit;
  end;
  SuspendInt3At(RIP);
  ArmPendingRearm(Tid, RIP, False);
  DapLog(Format('UnpatchBpAtRip: removed INT3 at $%x, re-armed after one instruction on tid %d',
    [RIP, Tid]));
end;

{ TWctProbe }

// Shared between the engine (which asks and reads) and one helper thread
// (which calls the API). Ref-counted through IInterface so that whichever of
// the two finishes last frees it: the engine may be destroyed while the helper
// is still inside a blocked GetThreadWaitChain.
constructor TWctProbe.Create(AProcessId: DWORD);
begin
  inherited Create;
  FProcessId := AProcessId;
  FLock      := TCriticalSection.Create;
  FRequest   := CreateEvent(nil, False, False, nil);
end;

destructor TWctProbe.Destroy;
begin
  if FSession <> 0 then
    CloseThreadWaitChainSession(FSession);
  CloseHandle(FRequest);
  FLock.Free;
  inherited;
end;

procedure TWctProbe.StartThread(const Keep: IInterface);
begin
  // The closure holds a reference for the helper's lifetime.
  TThread.CreateAnonymousThread(
    procedure
    var
      Ref: IInterface;
    begin
      Ref := Keep;
      while True do begin
        WaitForSingleObject(FRequest, INFINITE);
        if FStop then
          Break;
        Examine;
      end;
    end).Start;
end;

procedure TWctProbe.Shutdown;
begin
  FStop := True;
  SetEvent(FRequest);
end;

function TWctProbe.Ask(Tid: DWORD; const Frozen: TArray<DWORD>): Boolean;
begin
  FLock.Enter;
  try
    if FBusy or FFailed then
      Exit(False);
    FBusy   := True;
    FTid    := Tid;
    FFrozen := Copy(Frozen);
  finally
    FLock.Leave;
  end;
  SetEvent(FRequest);
  Result := True;
end;

function TWctProbe.TakeResult(out Found: Boolean; out Description: string): Boolean;
begin
  FLock.Enter;
  try
    Result := FReady;
    Found  := FFound;
    Description := FText;
    FReady := False;
  finally
    FLock.Leave;
  end;
end;

function TWctProbe.Busy: Boolean;
begin
  FLock.Enter;
  try
    Result := FBusy;
  finally
    FLock.Leave;
  end;
end;

// Runs on the helper thread. Nodes[0] is the examined thread itself; what
// follows alternates lock objects and their owning threads. The first owner
// that belongs to the target process and is on the frozen list is the deadlock.
procedure TWctProbe.Examine;
var
  Nodes: array[0..WCT_MAX_NODE_COUNT - 1] of TWaitChainNodeInfo;
begin
  var Found := False;
  var Text  := '';
  try
    if FSession = 0 then begin
      FSession := OpenThreadWaitChainSession(0, nil);
      if FSession = 0 then begin
        DapLog('Step isolation: Wait Chain Traversal unavailable (' +
          SysErrorMessage(GetLastError) + '); only the wait-state timer can release a step');
        FLock.Enter;
        FFailed := True;
        FLock.Leave;
        Exit;
      end;
    end;
    var Count: DWORD := WCT_MAX_NODE_COUNT;
    var IsCycle: BOOL := False;
    if not GetThreadWaitChain(FSession, 0, WCT_OUT_OF_PROC_FLAG or WCT_OUT_OF_PROC_CS_FLAG,
         FTid, Count, @Nodes[0], IsCycle) then begin
      // Transient failures happen (the thread is mid-transition); the next
      // probe tries again and the timer is unaffected.
      DapLog('Step isolation: GetThreadWaitChain failed: ' + SysErrorMessage(GetLastError));
      Exit;
    end;
    var Chain := '';
    for var I := 0 to Integer(Count) - 1 do
      if Nodes[I].ObjectType = WctThreadType then
        Chain := Chain + Format(' thread(%d,st=%d)', [Nodes[I].ThreadId, Nodes[I].ObjectStatus])
      else
        Chain := Chain + Format(' %s(st=%d)', [WctObjectTypeName(Nodes[I].ObjectType), Nodes[I].ObjectStatus]);
    DapLog(Format('Step isolation probe: tid=%d chain:%s', [FTid, Chain]));
    var LastLock := 'an object';
    for var I := 1 to Integer(Count) - 1 do begin
      var Node := Nodes[I];
      if Node.ObjectType = WctThreadType then begin
        if (Node.ProcessId = FProcessId) and TArray.Contains<DWORD>(FFrozen, Node.ThreadId) then begin
          Text  := Format('%s held by thread %d, which this step froze', [LastLock, Node.ThreadId]);
          Found := True;
          Break;
        end;
      end
      else
        LastLock := WctObjectTypeName(Node.ObjectType);
    end;
  finally
    FLock.Enter;
    FBusy  := False;
    FReady := True;
    FFound := Found;
    FText  := Text;
    FLock.Leave;
  end;
end;

procedure TWinDebugger.SetStepIsolation(ReleaseMs: Integer);
begin
  FStepIsolationReleaseMs   := ReleaseMs;
  FStepIsolationAutoRelease := ReleaseMs <> 0;   // 0 = strict: the switch starts OFF
  FStepIsolationOverrideMs  := 0;
  if ReleaseMs < 0 then
    DapLog('Step isolation: off (other threads run during a step)')
  else if ReleaseMs = 0 then
    DapLog('Step isolation: strict (other threads stay frozen for the whole step)')
  else
    DapLog(Format('Step isolation: release after %d ms of an unowned wait', [ReleaseMs]));
end;

procedure TWinDebugger.FreezeThreadsForStep(StepTid: DWORD);
begin
  // Never stack two freezes: a fresh step always starts from a thawed baseline.
  ThawStepFrozenThreads;
  FStepTid := StepTid;
  if FStepIsolationReleaseMs < 0 then
    Exit;   // isolation off: the landing is still thread-scoped through FStepTid
  for var KV in FThreads do begin
    if KV.Key = StepTid then
      Continue;
    // SuspendThread returns the previous suspend count (or $FFFFFFFF on failure).
    if (KV.Value <> 0) and (SuspendThread(KV.Value) <> DWORD(-1)) then
      FStepFrozenTids.Add(KV.Key);
  end;
  FStepFreezeActive  := True;
  FStepIsoQuietSince := GetTickCount64;
  FStepIsoLastProbe  := FStepIsoQuietSince;
  FStepIsoCpuAtQuiet := ThreadCpuTime100ns(StepTid);
  // A frozen thread that owes a re-arm cannot run its instruction for the
  // whole step: its byte goes back meanwhile, or the stepped thread would pass
  // that breakpoint unseen (and wait for an owner that cannot run).
  if FPendingRearms.Count > 0 then
    ParkFrozenRearmOwners;
  DapLog(Format('FreezeThreadsForStep: stepping tid=%d, froze %d other thread(s)',
    [StepTid, FStepFrozenTids.Count]));
end;

// What the switch turns ON to: a threshold it set itself, else the configured
// one, else the default (a configuration of 0 starts OFF and turns on to 3 s).
function TWinDebugger.EffectiveStepReleaseMs: Integer;
begin
  if not FStepIsolationAutoRelease then
    Exit(0);
  if FStepIsolationOverrideMs > 0 then
    Exit(FStepIsolationOverrideMs);
  if FStepIsolationReleaseMs > 0 then
    Exit(FStepIsolationReleaseMs);
  Result := DEFAULT_STEP_ISOLATION_RELEASE_MS;
end;

procedure TWinDebugger.SetStepIsolationAutoRelease(Enabled: Boolean; ReleaseMs: Integer);
begin
  FStepIsolationAutoRelease := Enabled;
  if ReleaseMs > 0 then
    FStepIsolationOverrideMs := ReleaseMs;
  if Enabled then
    DapLog(Format('Step isolation auto-release: ON (release after %d ms of an unowned wait)',
      [EffectiveStepReleaseMs]))
  else
    DapLog('Step isolation auto-release: OFF (other threads stay frozen for the whole step)');
end;

function TWinDebugger.GetStepIsolationState: TStepIsolationState;
begin
  Result.FrozenPerStep := FStepIsolationReleaseMs >= 0;
  Result.AutoRelease   := FStepIsolationAutoRelease;
  if FStepIsolationOverrideMs > 0 then
    Result.ReleaseMs := FStepIsolationOverrideMs
  else if FStepIsolationReleaseMs > 0 then
    Result.ReleaseMs := FStepIsolationReleaseMs
  else
    Result.ReleaseMs := DEFAULT_STEP_ISOLATION_RELEASE_MS;
end;

function TWinDebugger.ThreadCpuTime100ns(Tid: DWORD): UInt64;
var
  Creation, Exit_, Kernel, User: TFileTime;
begin
  Result := 0;
  var TH := ThreadHandle(Tid);
  if (TH = 0) or not GetThreadTimes(TH, Creation, Exit_, Kernel, User) then
    Exit;
  Result := (UInt64(Kernel.dwHighDateTime) shl 32 or Kernel.dwLowDateTime) +
            (UInt64(User.dwHighDateTime)   shl 32 or User.dwLowDateTime);
end;

function TWinDebugger.StepThreadBlockedOnFrozenThread(out Description: string): Boolean;
begin
  Result      := False;
  Description := '';
  if FWctProbe = nil then begin
    var Probe := TWctProbe.Create(FProcessId);
    FWctProbeRef := Probe;
    FWctProbe    := Probe;
    Probe.StartThread(FWctProbeRef);
  end;
  var Probe := TWctProbe(FWctProbe);
  var Found := False;
  var Text := '';
  if Probe.TakeResult(Found, Text) and Found then begin
    Description := Text;
    Exit(True);
  end;
  if not Probe.Busy then
    Probe.Ask(FStepTid, FStepFrozenTids.ToArray);
end;

procedure TWinDebugger.ReleaseStepIsolation(const Why: string);
begin
  var Waited := FormatFloat('0.0', (GetTickCount64 - FStepIsoQuietSince) / 1000, TFormatSettings.Invariant);
  var Msg := Format('Step isolation released after %s s: the stepped-over call is waiting on %s; ' +
    'other threads are running until the step lands', [Waited, Why]);
  ResumeStepFrozenThreads(Why);
  DapLog(Msg);
  if Assigned(FOnNotice) then
    FOnNotice(Msg);
end;

procedure TWinDebugger.CheckStepIsolation;
begin
  if not FStepFreezeActive or (FStepTid = 0) then
    Exit;
  // Strict isolation (configured 0, or the switch OFF): no detection at all.
  // The user who chose it is debugging the contention itself; Pause is the
  // way out, and a toggle to ON applies from the next probe.
  var ReleaseMs := EffectiveStepReleaseMs;
  if ReleaseMs = 0 then
    Exit;
  var Now := GetTickCount64;
  if Now - FStepIsoLastProbe < STEP_ISOLATION_PROBE_MS then
    Exit;
  FStepIsoLastProbe := Now;

  // Precise tier: the OS knows the owner of the object the thread waits on.
  var Blocker: string;
  if StepThreadBlockedOnFrozenThread(Blocker) then begin
    ReleaseStepIsolation(Blocker);
    Exit;
  end;

  // Heuristic tier: a thread that consumes no CPU is in a kernel wait. A
  // compute-bound callee keeps accruing time and never triggers this; a wait
  // on an event, a semaphore or I/O -- objects with no owner to name -- does,
  // once it has lasted FStepIsolationReleaseMs. 0 means never.
  var Cpu := ThreadCpuTime100ns(FStepTid);
  if Cpu <> FStepIsoCpuAtQuiet then begin
    FStepIsoCpuAtQuiet := Cpu;
    FStepIsoQuietSince := Now;
    Exit;
  end;
  if Now - FStepIsoQuietSince >= UInt64(ReleaseMs) then
    ReleaseStepIsolation('an object with no owner the debugger can name (an event, a semaphore, I/O)');
end;

procedure TWinDebugger.ResumeStepFrozenThreads(const Why: string);
begin
  if not FStepFreezeActive and (FStepFrozenTids.Count = 0) then
    Exit;
  if FStepFrozenTids.Count > 0 then
    DapLog(Format('ResumeStepFrozenThreads: %d thread(s), %s', [FStepFrozenTids.Count, Why]));
  for var Tid in FStepFrozenTids do begin
    // Re-resolve the handle: a thread that exited mid-step was removed from
    // FThreads (handle closed), so ThreadHandle() returns 0 and we skip it.
    var TH := ThreadHandle(Tid);
    if TH <> 0 then
      ResumeThread(TH);
  end;
  FStepFrozenTids.Clear;
  FStepFreezeActive := False;
end;

function TWinDebugger.StepTargetHitByOtherThread(Tid: DWORD): Boolean;
begin
  Result := (FStepTid <> 0) and (Tid <> FStepTid);
end;

procedure TWinDebugger.ThawStepFrozenThreads;
begin
  ResumeStepFrozenThreads('stop reported');
  FStepTid := 0;
end;

// For $0EEDFADE Delphi exceptions: ExcInfo0 = ExceptionInformation[0] =
// address of the exception-object variable on the raiser's stack.
// One dereference gives the TObject pointer; read VMT[-112] for ClassName.
function TWinDebugger.ReadTargetPointer(Addr: UInt64; out V: UInt64): Boolean;
begin
  V := 0;
  Result := ReadProcessMemoryAt(Addr, @V, TargetLayout.PointerSize);
end;

function TWinDebugger.TryReadTypeInfoOfVmt(VmtAddr: UInt64; out TypeInfoAddr: UInt64): Boolean;
begin
  var Rtti := TDelphiRtti.Create(FProcess, TargetLayout);
  try
    Result := Rtti.ReadVmtSlot(VmtAddr, TargetLayout.VmtTypeInfo, TypeInfoAddr) and (TypeInfoAddr <> 0);
  finally
    Rtti.Free;
  end;
end;

function TWinDebugger.ReadDelphiExceptionClass(ObjAddr: UInt64): string;
var
  VmtAddr, TypeInfoAddr: UInt64;
  Buf: array[0..255] of AnsiChar;
  Read: SIZE_T;
  Len: Byte;
begin
  Result := '';
  if ObjAddr = 0 then Exit;
  // Both the object's VMT pointer and the TypeInfo slot inside the VMT are one
  // TARGET pointer wide, and the slot's offset differs per bitness (-168 on
  // Win64, -72 on Win32 -- measured, see TargetLayout.pas). Reading 8 bytes at a
  // fixed -168 on a 32-bit target yields an address that points nowhere, the
  // read fails, and the stop degrades to a bare "Delphi exception at ..." with
  // no class, no message and no $exception pseudo-local.
  if not ReadTargetPointer(ObjAddr, VmtAddr) or (VmtAddr = 0) then Exit;
  if not TryReadTypeInfoOfVmt(VmtAddr, TypeInfoAddr) then Exit;
  // TypeInfo[0] = Kind (Byte), TypeInfo[1..] = ShortString class name.
  if not ReadProcessMemory(FProcess, Pointer(TypeInfoAddr + 1), @Buf, SizeOf(Buf), Read) or
     (Read < 1) then Exit;
  Len := Byte(Buf[0]);
  if (Len = 0) or (Len > 63) or (Read < UInt64(Len + 1)) then Exit;
  SetLength(Result, Len);
  for var I := 1 to Len do
    Result[I] := Char(Buf[I]);
end;

// Runtime class name plus all ancestors, for `classIs` (Delphi `is` semantics).
// Walks the RTTI chain: each tkClass TypeInfo is Kind(1) + ShortString name +
// TTypeData, whose ParentInfo (PPTypeInfo) sits at TypeData + sizeof(pointer);
// TypeData starts right after the name. TObject's ParentInfo is nil.
function TWinDebugger.ReadDelphiExceptionClassChain(ObjAddr: UInt64): TArray<string>;

  function ReadTypeName(TypeInfoAddr: UInt64; out NameLen: Byte): string;
  var
    Buf: array[0..255] of AnsiChar;
    Read: SIZE_T;
  begin
    Result  := '';
    NameLen := 0;
    if not ReadProcessMemory(FProcess, Pointer(TypeInfoAddr + 1), @Buf, SizeOf(Buf), Read) or
       (Read < 1) then Exit;
    var L := Byte(Buf[0]);
    if (L = 0) or (L > 63) or (Read < UInt64(L + 1)) then Exit;
    NameLen := L;
    SetLength(Result, L);
    for var I := 1 to L do
      Result[I] := Char(Buf[I]);
  end;

var
  VmtAddr, TypeInfoAddr: UInt64;
begin
  Result := nil;
  if ObjAddr = 0 then Exit;
  if not ReadTargetPointer(ObjAddr, VmtAddr) or (VmtAddr = 0) then Exit;
  if not TryReadTypeInfoOfVmt(VmtAddr, TypeInfoAddr) then Exit;
  var Depth := 0;
  while (TypeInfoAddr <> 0) and (Depth < 64) do begin
    var NameLen: Byte;
    var Nm := ReadTypeName(TypeInfoAddr, NameLen);
    if Nm = '' then Break;
    Result := Result + [Nm];
    // TTypeData for a class is ClassType(ptr) then ParentInfo(PPTypeInfo), so
    // ParentInfo sits one TARGET pointer in. TypeData = TypeInfoAddr + 2 + NameLen.
    var ParentInfoPtr: UInt64;
    if not ReadTargetPointer(
         TypeInfoAddr + 2 + UInt64(NameLen) + TargetLayout.PointerSize,
         ParentInfoPtr) or (ParentInfoPtr = 0) then Break;
    var ParentTypeInfo: UInt64;
    if not ReadTargetPointer(ParentInfoPtr, ParentTypeInfo) then Break;
    TypeInfoAddr := ParentTypeInfo;
    Inc(Depth);
  end;
end;

// System.SysUtils.Exception declares `FMessage: string` as its first field, so
// it sits immediately after the VMT pointer -- offset 8 on Win64, 4 on Win32.
// The field holds a UnicodeString: a pointer to the char data, with the element
// count at [data-4]. The string HEADER is bitness-neutral (Delphi fixed it that
// way), so only the field offset and the handle's width follow the target.
function TWinDebugger.ReadDelphiExceptionMessage(ObjAddr: UInt64): string;
var
  StrPtr: UInt64;
  Len: Integer;
  Read: SIZE_T;
begin
  Result := '';
  if ObjAddr = 0 then Exit;
  if not ReadTargetPointer(ObjAddr + TargetLayout.PointerSize, StrPtr) or
     (StrPtr = 0) then Exit;
  if not ReadProcessMemory(FProcess, Pointer(StrPtr - 4), @Len, 4, Read) or
     (Read <> 4) then Exit;
  if (Len <= 0) or (Len > 4096) then Exit;
  SetLength(Result, Len);
  if not ReadProcessMemory(FProcess, Pointer(StrPtr), @Result[1],
       NativeUInt(Len) * SizeOf(Char), Read) then
    Result := '';
end;

procedure TWinDebugger.PlantInt3(var BP: TBreakpointRec);
begin
  if BP.IsPlanted then
    Exit;
  // A breakpoint inside the span of a counting site (not on its first byte)
  // would never be executed: the thread jumps away at the site. The site goes
  // back first. On the site itself the breakpoint saves the patch's first
  // byte (ReadByte below), and its re-arm single step runs the patch.
  var SpanSite: UInt64;
  if FCounting.Active and FCounting.SiteWithInterior(BP.VA, SpanSite) then
    WithdrawCountingSite(SpanSite, Format('a breakpoint at $%x inside its span', [BP.VA]));
  // Two breakpoints can legitimately resolve to ONE address: two source lines
  // mapping to the same code, the same unit answering from two providers, a
  // source and an address breakpoint. Planting twice would read the $CC the
  // first one wrote and save THAT as the original byte, so unplanting would
  // restore a breakpoint instruction and leave the target trapping forever at
  // an address no breakpoint owns any more. The program's byte is the one the
  // first planter saved.
  var Sibling := PlantedRecordAt(BP.VA);
  // The same holds for a probe armed on the address (CodePatchMap.pas): its
  // $CC is in the target already, and the byte to save is the PROGRAM's,
  // which the patch map kept. Nothing is written then either: the byte is $CC
  // while a breakpoint is planted there OR a probe is armed there.
  var ProbeByte: Byte := 0;
  var UnderProbe := (Sibling < 0) and FPatchMap.HoldsInt3At(BP.VA, ProbeByte);
  if UnderProbe then begin
    // Only while the probe's $CC is really there. A program that patches its
    // own code (a hooking library writing a jump over a routine's entry, an
    // unpacker) replaces it without telling anyone: the byte is the program's
    // then, the probe is given up, and the breakpoint saves and writes as it
    // would anywhere else. Adopting the probe would leave a breakpoint that
    // shows verified and never fires.
    var Current: Byte := 0;
    if ReadByte(BP.VA, Current) and (Current <> $CC) then begin
      FPatchMap.Overwritten(BP.VA, 1);
      UnderProbe := False;
    end;
  end;
  // On a $CC-entered counting site the patch's first byte is its $CC, even
  // while a pass in place has the program's byte in the target.
  var EnteredCopy: UInt64;
  var EnteredAway: Boolean;
  if Sibling >= 0 then
    BP.OrigByte := FBreakpoints[Sibling].OrigByte
  else if UnderProbe then
    BP.OrigByte := ProbeByte
  else if FCounting.HasEntered and FCounting.EnteredSiteAt(BP.VA, EnteredCopy, EnteredAway) then
    BP.OrigByte := $CC
  else if not ReadByte(BP.VA, BP.OrigByte) then begin
    DapLog(Format('PlantInt3 FAIL ReadByte VA=$%x LastError=%d', [BP.VA, GetLastError]));
    Exit;
  end;
  // Asked even when a sibling already holds the byte: an address breakpoint
  // there was the user's own choice, a source line resolving there is not.
  var Reason: string;
  if SourcePlantIsRefused(BP, Reason) then begin
    BP.Refused := True;
    AnnounceRefusedPlant(BP, Reason);
    Exit;
  end;
  BP.Refused := False;
  if (Sibling >= 0) or UnderProbe then begin
    BP.IsPlanted := True;
    RememberBreakpointByte(BP.VA);
    Exit;
  end;
  if not WriteBreakpointByte(BP.VA, $CC, BP.OrigByte) then
    DapLog(Format('PlantInt3 FAIL WriteByte VA=$%x LastError=%d', [BP.VA, GetLastError]))
  else begin
    BP.IsPlanted := True;
    RememberBreakpointByte(BP.VA);
    DapLog(Format('PlantInt3 OK VA=$%x OrigByte=$%x', [BP.VA, BP.OrigByte]));
  end;
end;

{ ---------------------------------------------------------------------------
  Tombstones of breakpoint bytes (docs/DAP_DEBUGGER_ARCHITECTURE.md,
  "Breakpoints", "A trap that outlives its breakpoint").

  Several threads can execute one $CC within the same microseconds. Each gets
  a breakpoint event, and the debugger reads them one at a time: the first is
  reported as a stop, the others wait in the queue with their program counter
  one byte into the instruction. While the record exists the hit path knows
  such an event (a record whose byte is suspended). Once the record is GONE --
  the user removed the breakpoint at that stop, a step's one-shot was spent by
  the first thread or cleared when the step ended -- "no record at this
  address" used to mean "not ours": the event was handed to the program as a
  breakpoint exception at an address that holds no breakpoint, and a detach
  completed it the same way. x64 dies of it ($80000003, or $C0000005 after
  resuming one byte in).

  So every address a record ever held a $CC at is remembered for as long as
  its mapping lives, and a breakpoint trap there that nobody answers for is
  taken as that late trap when ALL of this holds:

    1. no breakpoint record is at the address (a record, planted or suspended,
       has its own path), and no probe answered for it;
    2. the byte there now is NOT a breakpoint instruction;
    3. the thread stands one byte past the address.

  The program's own `int 3` executed later at such an address fails 2: the
  byte IS $CC when its event is read, so it is the program's and goes to it.
  RaiseException(EXCEPTION_BREAKPOINT) fails 3: its thread stands at the
  exception address, not one byte past it. With 2 and 3 true the instruction
  the program has at that address cannot have raised the event, so the thread
  executed a byte that has gone since, and that byte was ours.

  What the rule cannot tell apart, and takes for a late trap: a two-byte
  `int 3` (CD 03) whose SECOND byte is a remembered address -- a breakpoint
  once planted inside that instruction -- and a program that writes a $CC
  there itself, runs it and takes it back before the event is read.

  A tombstone is never written, costs one dictionary entry, and goes when its
  module unloads and when the process ends. It is keyed by address, like
  everything else that is purged at an unload (docs/TRAPS.md).
  --------------------------------------------------------------------------- }

procedure TWinDebugger.RememberBreakpointByte(VA: UInt64);
begin
  FInt3Tombstones.AddOrSetValue(VA, True);
end;

procedure TWinDebugger.ForgetBreakpointBytesIn(Base, Size: UInt64);
begin
  if (Size = 0) or (FInt3Tombstones.Count = 0) then
    Exit;
  for var VA in FInt3Tombstones.Keys.ToArray do
    if (VA >= Base) and (VA - Base < Size) then
      FInt3Tombstones.Remove(VA);
end;

function TWinDebugger.LateTrapOfARemovedBreakpoint(Tid: DWORD; VA: UInt64): Boolean;
begin
  if not FInt3Tombstones.ContainsKey(VA) then
    Exit(False);
  if FindBreakpointByVA(VA) >= 0 then
    Exit(False);
  var Current: Byte := $CC;
  if (not ReadByte(VA, Current)) or (Current = $CC) then
    Exit(False);
  var Regs: TRegisterSnapshot;
  if not ReadThreadRegisters(Tid, Regs) then
    Exit(False);
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Result := Regs.Pc = VA + 1;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
end;

procedure TWinDebugger.RewindLateBreakpointTrap(Tid: DWORD; VA: UInt64; const Where: string);
begin
  SetRIP(Tid, VA);
  Inc(FLateBreakpointTraps);
  DapLog(Format('%s: tid %d trapped at $%x on a breakpoint byte that has been removed since: ' +
    'put back on the instruction', [Where, Tid, VA]));
end;

function TWinDebugger.LateBreakpointTraps: Integer;
begin
  Result := FLateBreakpointTraps;
end;

function TWinDebugger.EventsContinuedAfterAFailedHandler: Integer;
begin
  Result := FEventsContinuedAfterAFailedHandler;
end;

procedure TWinDebugger.SetBreakpointThreadHold(Enabled: Boolean);
begin
  FRearmHoldEnabled := Enabled;
  if Enabled then
    DapLog('Breakpoint thread hold: on (other threads wait while one steps over a breakpoint''s instruction)')
  else
    DapLog('Breakpoint thread hold: OFF (other threads run while one steps over a breakpoint''s instruction, ' +
      'and can pass that breakpoint unseen)');
end;

function TWinDebugger.BreakpointThreadHold: Boolean;
begin
  Result := FRearmHoldEnabled;
end;

function TWinDebugger.HoldWatchdogReleases: Integer;
begin
  Result := FRearmHoldWatchdogReleases;
end;

function TWinDebugger.StaleRearmOwnersCompleted: Integer;
begin
  Result := FStaleRearmOwnersCompleted;
end;

function TWinDebugger.RearmStepsFoundOnTheirWay: Integer;
begin
  Result := FRearmStepsFoundOnTheirWay;
end;

function TWinDebugger.RearmOwnersFoundSuspended: Integer;
begin
  Result := FRearmOwnersFoundSuspended;
end;

function TWinDebugger.RunPastsFinishedInCalls: Integer;
begin
  Result := FRunPastsFinishedInCalls;
end;

// Not every line record is code. On a 32-bit image the record of a unit's final
// `end.` points at a data byte after the unit's last routine, a few records of
// generic instantiations land on zero bytes on x64, and some records lie in the
// middle of an instruction or inside a table (docs/TD32_FORMAT_NOTES.md, "What
// a line record points at"). A $CC written there is never executed and never
// restored: it changes a constant or a table of the program, and the 32-bit
// fixture then loops on an access violation in the RTL.
//
// Who decides: the session's routine analysis, asked through FOnJudgePlant
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Breakpoints"). It refuses only an
// address it can SHOW to be something else than the start of an instruction.
// An address it merely could not confirm is planted: on x86 without a MAP the
// body of an anonymous method is exactly that, and breakpoints there work.
//
// When the analysis has nothing to say (no decoder, no code map for the module,
// a module not analysable yet) the test of 0.9.3 applies unchanged: the byte
// must not be $00 (`add r/m8, r8`), which no statement dcc32 or dcc64 compiles
// starts with.
//
// Only a user's source breakpoint is refused. A one-shot (a step, the entry
// stop) and an address breakpoint name an address the engine or the user chose
// on purpose.
function TWinDebugger.SourcePlantIsRefused(const BP: TBreakpointRec;
  out Reason: string): Boolean;
begin
  Reason := '';
  if BP.IsOneShot then
    Exit(False);
  if BP.Kind <> bkSource then
    Exit(False);
  var Verdict := pvNoAnalysis;
  if Assigned(FOnJudgePlant) then
    try
      Verdict := FOnJudgePlant(BP.VA, Reason);
    except
      // The question is asked inside the event loop: a defect in the analysis
      // must cost the analysis, never the session.
      on E: Exception do begin
        DapLog(Format('PlantInt3: the plant verdict for $%x raised %s: %s',
          [BP.VA, E.ClassName, E.Message]));
        Verdict := pvNoAnalysis;
      end;
    end;
  case Verdict of
    pvPlant:
      Exit(False);
    pvRefuse:
      Exit(True);
  end;
  Result := BP.OrigByte = 0;
  if Result then
    Reason := 'it holds data, not code (the byte there is $00; no routine analysis was available ' +
              'for a closer look; typically the final "end." of a unit)';
end;

procedure TWinDebugger.AnnounceRefusedPlant(const BP: TBreakpointRec; const Reason: string);
begin
  DapLog(Format('PlantInt3 REFUSED VA=$%x %s:%d: %s',
    [BP.VA, BP.SourceFile, BP.SourceLine, Reason]));
  if FRefusedPlantVAs.Contains(BP.VA) then
    Exit;
  FRefusedPlantVAs.Add(BP.VA);
  if not Assigned(FOnNotice) then
    Exit;
  FOnNotice(Format('Breakpoint at %s:%d was not set: its address $%x is not the start of an ' +
    'instruction: %s.', [BP.SourceFile, BP.SourceLine, BP.VA, Reason]));
end;

// TRANSIENT removal: the program's byte goes back so the instruction at VA can
// execute once, and RearmInt3At restores the breakpoint for everyone. Every
// record at the address is marked unplanted -- leaving a sibling flagged
// "planted" over a byte that is not there would make the re-arm adopt it and
// skip the write, and the breakpoint would never fire again.
//
// This one is NEVER suppressed because another record shares the address: the
// thread is parked on the byte and must run the real instruction next.
procedure TWinDebugger.SuspendInt3At(VA: UInt64);
begin
  var Holder := PlantedRecordAt(VA);
  if Holder < 0 then
    Exit;
  // A probe armed on the same address keeps the $CC: the thread about to run
  // the instruction traps on it once more, the probe records that hit and
  // gives the byte back itself (ConsumeCodePatchTrap). Writing the program's
  // byte here would let the line run unrecorded under a probe that still
  // believes its byte is in place.
  var ProbeByte: Byte;
  if not FPatchMap.HoldsInt3At(VA, ProbeByte) then
    WriteBreakpointByte(VA, FBreakpoints[Holder].OrigByte, FBreakpoints[Holder].OrigByte);
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if (FBreakpoints[I].VA <> VA) or not FBreakpoints[I].IsPlanted then
      Continue;
    var BP := FBreakpoints[I];
    BP.IsPlanted := False;
    FBreakpoints[I] := BP;
  end;
end;

// The counterpart: every record at VA claims the byte again. The first one
// writes, the others adopt; a refused record is asked again and stays refused.
procedure TWinDebugger.RearmInt3At(VA: UInt64);
begin
  // A $CC-entered counting site whose byte went away for a pass in place gets
  // it back first: the records below then plant over the site as over any.
  if FCounting.HasEntered then
    FCounting.PutEnteredByteBack(VA);
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if (FBreakpoints[I].VA <> VA) or FBreakpoints[I].IsPlanted then
      Continue;
    var BP := FBreakpoints[I];
    PlantInt3(BP);
    FBreakpoints[I] := BP;
  end;
end;

// PERMANENT removal of one record. The $CC stays while another planted record
// at the same address needs it: restoring the byte here used to silence that
// other breakpoint (a source breakpoint sharing its address with an address
// breakpoint stopped firing at the next repost of the address set).
procedure TWinDebugger.DeleteBreakpointRecord(Index: Integer);
begin
  var BP := FBreakpoints[Index];
  FBreakpoints.Delete(Index);
  if not BP.IsPlanted then
    Exit;
  if PlantedRecordAt(BP.VA) >= 0 then
    Exit;
  // Nor while a probe is armed there: the $CC is the probe's now.
  var ProbeByte: Byte;
  if FPatchMap.HoldsInt3At(BP.VA, ProbeByte) then
    Exit;
  WriteBreakpointByte(BP.VA, BP.OrigByte, BP.OrigByte);
end;

function TWinDebugger.PlantCopiesOf(VA: UInt64): TArray<UInt64>;
begin
  Result := nil;
  if not Assigned(FOnPlantCopies) then
    Exit;
  try
    Result := FOnPlantCopies(VA);
  except
    on E: Exception do begin
      DapLog(Format('PlantCopiesOf $%x raised %s: %s', [VA, E.ClassName, E.Message]));
      Result := nil;
    end;
  end;
end;

// On x64 dcc64 emits a `finally` block twice: inline, for a plain pass through
// try..finally, and as a funclet the exception dispatch calls. The line has a
// record in each, and a line-table provider answers with one of them, so a
// breakpoint used to stop on one path only. Which records are copies is the
// analysis's knowledge (it has the funclets from .pdata); this only registers
// them. A copy is a record of its own: same file, line, condition and log
// message, its own hit count.
procedure TWinDebugger.AddCopiesOfSourceBreakpoint(const Primary: TBreakpointRec);
begin
  if Primary.IsOneShot or (Primary.Kind <> bkSource) or Primary.IsCopy then
    Exit;
  for var CopyVA in PlantCopiesOf(Primary.VA) do begin
    if SourceRecordExists(Primary.SourceFile, Primary.SourceLine, CopyVA) then
      Continue;
    var BP := Primary;
    BP.VA        := CopyVA;
    // Same RVA space as the primary's, whatever module it is in.
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    BP.Rva       := Primary.Rva + (CopyVA - Primary.VA);
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    BP.OrigByte  := 0;
    BP.IsPlanted := False;
    BP.Refused   := False;
    BP.HitCount  := 0;
    BP.IsCopy    := True;
    PlantInt3(BP);
    FBreakpoints.Add(BP);
    DapLog(Format('Breakpoint %s:%d: copy of $%x registered at $%x (planted=%s)',
      [BP.SourceFile, BP.SourceLine, Primary.VA, CopyVA, BoolToStr(BP.IsPlanted, True)]));
  end;
end;

function TWinDebugger.PersistentHitStops(VA: UInt64; AskHost: Boolean): Boolean;
// Several persistent records can sit on one address, each with its own
// condition, hit count and log message. Every one of them was hit: each counts
// it, each is put to the host, and the hit stops when any of them says so.
// The list is walked by index and re-read each time, because the host's
// evaluation can run code in the debuggee and so come back into the engine.
//
// A SOURCE breakpoint counts its hits per line, not per record: the line's
// copies (the funclet of a `finally` block) and its other addresses are one
// breakpoint to the user, and a hit condition such as `>= 2` is about passes
// through the line. Every record of the line carries the same count.
  function CountHitOnTheLine(const Hit: TBreakpointRec): Integer;
  begin
    Result := Hit.HitCount;
    for var K := 0 to FBreakpoints.Count - 1 do begin
      var Other := FBreakpoints[K];
      if (not Other.IsOneShot) and (Other.Kind = bkSource) and (Other.SourceLine = Hit.SourceLine) and
         SameText(Other.SourceFile, Hit.SourceFile) and (Other.HitCount > Result) then
        Result := Other.HitCount;
    end;
    Inc(Result);
    for var K := 0 to FBreakpoints.Count - 1 do begin
      var Other := FBreakpoints[K];
      if Other.IsOneShot or (Other.Kind <> bkSource) or (Other.SourceLine <> Hit.SourceLine) or
         not SameText(Other.SourceFile, Hit.SourceFile) then
        Continue;
      Other.HitCount := Result;
      FBreakpoints[K] := Other;
    end;
  end;

begin
  Result := not AskHost;
  var I := 0;
  while I < FBreakpoints.Count do begin
    var BP := FBreakpoints[I];
    if (BP.VA = VA) and (not BP.IsOneShot) and (not BP.Refused) then begin
      if BP.Kind = bkSource then
        BP.HitCount := CountHitOnTheLine(BP)
      else begin
        Inc(BP.HitCount);
        FBreakpoints[I] := BP;
      end;
      if AskHost and FOnBpHit(BP) then
        Result := True;
    end;
    Inc(I);
  end;
end;

{ ---------------------------------------------------------------------------
  Thread-context funnel.

  Everything that reads or mutates a ROLE of the register file -- the program
  counter, the stack pointer, the trap flag -- goes through these three, rather
  than opening its own TContext. That is what makes a WOW64 variant one
  implementation instead of eleven: a 32-bit target needs Wow64GetThreadContext
  and a WOW64_CONTEXT whose fields have different names, and there is no reason
  for a caller that just wants "the program counter" to know that.

  Two categories deliberately stay outside the funnel because they are genuinely
  architecture-specific rather than role-based: seeding StackWalk64 (which wants
  the raw CONTEXT it will unwind) and RunMethodCall's argument marshalling
  (which is the calling convention itself).
  --------------------------------------------------------------------------- }

function TWinDebugger.ReadThreadRegisters(TID: DWORD;
  out Regs: TRegisterSnapshot): Boolean;
var
  Ctx: TContext;
  TH:  THandle;
begin
  Regs := Default(TRegisterSnapshot);
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_FULL;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  Regs.Rip    := Ctx.Rip;
  Regs.Rsp    := Ctx.Rsp;
  Regs.Rbp    := Ctx.Rbp;
  Regs.Rax    := Ctx.Rax;
  Regs.Rbx    := Ctx.Rbx;
  Regs.Rcx    := Ctx.Rcx;
  Regs.Rdx    := Ctx.Rdx;
  Regs.Rsi    := Ctx.Rsi;
  Regs.Rdi    := Ctx.Rdi;
  Regs.R8     := Ctx.R8;
  Regs.R9     := Ctx.R9;
  Regs.R10    := Ctx.R10;
  Regs.R11    := Ctx.R11;
  Regs.R12    := Ctx.R12;
  Regs.R13    := Ctx.R13;
  Regs.R14    := Ctx.R14;
  Regs.R15    := Ctx.R15;
  Regs.EFlags := Ctx.EFlags;
  Regs.Valid  := True;
  Result := True;
end;

function TWinDebugger.SetThreadPc(TID: DWORD; VA: UInt64): Boolean;
var
  Ctx: TContext;
  TH:  THandle;
begin
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_CONTROL;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  Ctx.Rip := VA;
  Result := SetThreadContext(TH, Ctx);
end;

function TWinDebugger.SetThreadPcAndSp(TID: DWORD; Pc, Sp: UInt64; SetFlags: Boolean; Flags: Cardinal): Boolean;
var
  Ctx: TContext;
  TH:  THandle;
begin
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_CONTROL;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  Ctx.Rip := Pc;
  Ctx.Rsp := Sp;
  if SetFlags then
    Ctx.EFlags := Flags;
  Result := SetThreadContext(TH, Ctx);
end;

// A guard page fault in a trampoline: the system has taken the page's guard
// away as it raised the fault. The guard goes back on the page, so that the
// program's own instruction raises the fault again at its own address.
function TWinDebugger.GuardPageArmedAgain(const Ev: TDebugEvent): Boolean;
begin
  Result := False;
  if (FProcess = 0) or (Ev.Exception.ExceptionRecord.NumberParameters < 2) then
    Exit;
  var Data := UInt64(Ev.Exception.ExceptionRecord.ExceptionInformation[1]);
  var Mbi := Default(MEMORY_BASIC_INFORMATION);
  if VirtualQueryEx(FProcess, Pointer(Data), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
    Exit;
  if (Mbi.State <> MEM_COMMIT) or (Mbi.Protect and PAGE_GUARD <> 0) then
    Exit(Mbi.Protect and PAGE_GUARD <> 0);
  var Old: DWORD;
  Result := VirtualProtectEx(FProcess, Pointer(Data), 1, Mbi.Protect or PAGE_GUARD, Old);
  DapLog(Format('Guard page at $%x armed again before its fault is sent back: %s', [Data, BoolToStr(Result, True)]));
end;

function TWinDebugger.ReadDebugRegisters(TID: DWORD;
  out Regs: TDebugRegisters): Boolean;
var
  Ctx: TContext;
  TH:  THandle;
begin
  Regs := Default(TDebugRegisters);
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_DEBUG_REGISTERS;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  Regs.Dr[0] := Ctx.Dr0;
  Regs.Dr[1] := Ctx.Dr1;
  Regs.Dr[2] := Ctx.Dr2;
  Regs.Dr[3] := Ctx.Dr3;
  Regs.Dr6   := Ctx.Dr6;
  Regs.Dr7   := Ctx.Dr7;
  Result := True;
end;

function TWinDebugger.WriteDebugRegisters(TID: DWORD;
  const Regs: TDebugRegisters): Boolean;
var
  Ctx: TContext;
  TH:  THandle;
begin
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_DEBUG_REGISTERS;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  Ctx.Dr0 := Regs.Dr[0];
  Ctx.Dr1 := Regs.Dr[1];
  Ctx.Dr2 := Regs.Dr[2];
  Ctx.Dr3 := Regs.Dr[3];
  Ctx.Dr6 := Regs.Dr6;
  Ctx.Dr7 := Regs.Dr7;
  Result := SetThreadContext(TH, Ctx);
end;

function TWinDebugger.StackWalkMachineType: DWORD;
begin
  Result := IMAGE_FILE_MACHINE_AMD64;
end;

function TWinDebugger.RemoteCallTrap: UInt64;
begin
  Result := FRemoteCallTrap;
end;

// The "round N down to a multiple of 16" rule reflects the 8-byte alignment
// padding Delphi inserts at the top of the locals area when (1 + ExtraPushCount)
// is even. Empirically validated on procs with EP = 0 / 8 / 16; the earlier
// "N - ExtraPushBytes" formula worked only by coincidence when EP = 8.
function TWinDebugger.LocalsOffsetBase(SubRspN, ExtraPushBytes: UInt32): Integer;
begin
  Result := Integer(SubRspN) - Integer(SubRspN mod 16);
end;

function TWinDebugger.ParamsOffsetBase(SubRspN, ExtraPushBytes: UInt32): Integer;
begin
  Result := Integer(SubRspN) + Integer(ExtraPushBytes);
end;

function TWinDebugger.FillStackWalkContext(TH: THandle; var Buf: TContext;
  out SeedPc, SeedSp, SeedFp: UInt64): Boolean;
begin
  SeedPc := 0;
  SeedSp := 0;
  SeedFp := 0;
  Buf := Default(TContext);
  Buf.ContextFlags := CONTEXT_FULL;
  Result := GetThreadContext(TH, Buf);
  if not Result then
    Exit;
  SeedPc := Buf.Rip;
  SeedSp := Buf.Rsp;
  SeedFp := Buf.Rbp;
  // A thread in a trampoline is walked from the program's address it stands
  // for: dbghelp reads the seed from the context as well.
  if MapOutOfTrampoline(SeedPc, SeedSp) then begin
    Buf.Rip := SeedPc;
    Buf.Rsp := SeedSp;
    Exit;
  end;
  // A thread inside the timing runtime is walked from the site it came from.
  if FTimingRuntime.Loaded and MapOutOfTimingRuntime(TH, Buf) then begin
    SeedPc := Buf.Rip;
    SeedSp := Buf.Rsp;
    SeedFp := Buf.Rbp;
  end;
end;

// x64: a thread stopped inside the timing runtime (ProfilerRuntime\), between
// the moment its event took the slot's guard and the moment it gave it back,
// stands for the program at the timing site it came from. The slot records the
// site's stack pointer S and the return address into the trampoline; the stub
// saved the program's rbp, flags, rax, rcx, rdx, r8-r11 and rbx below S
// (ProfRtStubs.pas). The context becomes the program's there: the return
// address mapped out of the trampoline, the stack pointer the program has at
// it, the saved registers. The runtime's own frames are not shown: the stubs
// have no unwind data a walker could cross. False, the context untouched,
// anywhere else -- outside the runtime, or inside it with the guard not taken
// (the few instructions before the event finds its slot, and after it ends).
function TWinDebugger.MapOutOfTimingRuntime(TH: THandle; var Buf: TContext): Boolean;
const
  // Below the site's stack pointer: rbx at -96 up to rbp at -24 (ProfRtStubs).
  SAVED_FROM = 96;
  SAVED_COUNT = 10;
  STOPPED_IN_SLOTS_MAX = 4096;
begin
  Result := False;
  if not TargetLayout.Is64Bit then
    Exit;
  var Base, Size: UInt64;
  if (not ModuleRangeFor(FTimingRuntime.ModuleBase, Base, Size)) or (Buf.Rip < Base) or (Buf.Rip - Base >= Size) then
    Exit;
  var Header: TTimingArenaHeader;
  if not ReadTimingArena(0, @Header, SizeOf(Header)) then
    Exit;
  var Count := Min(Min(Header.ThreadCount, Header.MaxThreads), STOPPED_IN_SLOTS_MAX);
  if Count = 0 then
    Exit;
  var Threads: TArray<TTimingThread>;
  SetLength(Threads, Count);
  if not ReadTimingArena(Header.ThreadsOffset, @Threads[0], NativeUInt(Count) * SizeOf(TTimingThread)) then
    Exit;
  var Tid := GetThreadId(TH);
  for var Slot in Threads do begin
    if (Slot.Tid <> Tid) or (Slot.State <> TIMING_THREAD_LIVE) or (Slot.InRuntime = 0) or
       (Slot.SiteSP <= Buf.Rsp) or (Slot.SiteSP < SAVED_FROM) then
      Continue;
    var Original: UInt64;
    var Adjust: Integer;
    if not FCounting.MapAddress(Slot.SiteReturn, Original, Adjust) then
      Continue;
    // rbx, r11, r10, r9, r8, rdx, rcx, rax, the flags, rbp.
    var Saved: array[0..SAVED_COUNT - 1] of UInt64;
    if not ReadProcessMemoryAt(Slot.SiteSP - SAVED_FROM, @Saved[0], SizeOf(Saved)) then
      Continue;
    Buf.Rbx := Saved[0];
    Buf.R11 := Saved[1];
    Buf.R10 := Saved[2];
    Buf.R9  := Saved[3];
    Buf.R8  := Saved[4];
    Buf.Rdx := Saved[5];
    Buf.Rcx := Saved[6];
    Buf.Rax := Saved[7];
    Buf.EFlags := Cardinal(Saved[8]);
    Buf.Rbp := Saved[9];
    Buf.Rip := Original;
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    Buf.Rsp := Slot.SiteSP + UInt64(Adjust);
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    Exit(True);
  end;
end;

function TWinDebugger.InTimingRuntime(VA: UInt64): Boolean;
begin
  Result := False;
  if not FTimingRuntime.Loaded then
    Exit;
  var Base, Size: UInt64;
  Result := ModuleRangeFor(FTimingRuntime.ModuleBase, Base, Size) and (VA >= Base) and (VA - Base < Size);
end;

function TWinDebugger.TimingReturnThunk: UInt64;
begin
  Result := 0;
  if FTimingRuntime.Loaded then
    Result := FTimingRuntime.ReturnThunk;
end;

function TWinDebugger.TimingArenaReader: TTimingArenaRead;
begin
  Result :=
    function(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := ReadTimingArena(Offset, Buf, Size);
    end;
end;

// x86: a step that reaches the timing runtime -- the return thunk, where the
// `ret` of a routine whose return address was replaced lands, or a stub a
// timing trampoline calls -- keeps stepping until it is back in the program.
// The thunk returns to the program's own return address, and the step is judged
// there, as it is without the runtime: decided inside the runtime, a step over
// a routine's last line stopped in the thunk, and the pivot of a step into
// sourceless code planted its breakpoint at the wrong caller (the thunk's own
// return slot holds nothing yet when it is entered). Only for the steps judged
// by single steps; x64, which has no thunk, keeps its behaviour.
function TWinDebugger.StepOnThroughTimingRuntime(const Ev: TDebugEvent): Boolean;
begin
  Result := False;
  if (TimingReturnThunk = 0) or FStepJudgedInTimingRuntime then
    Exit;
  var JudgedBySingleSteps := (FStepMode = smInto) or
    ((FStepMode = smOver) and (FStepOverVA = 0) and (FStepResumeVA = 0));
  if not JudgedBySingleSteps then
    Exit;
  if (FStepTid <> 0) and (Ev.dwThreadId <> FStepTid) then
    Exit;
  if not InTimingRuntime(UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress)) then
    Exit;
  SetTrapFlag(Ev.dwThreadId, True);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

function TWinDebugger.SetThreadTrapFlag(TID: DWORD; Enable: Boolean): Boolean;
const
  TRAP_FLAG = DWORD($100);
var
  Ctx: TContext;
  TH:  THandle;
begin
  Result := False;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_CONTROL;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  FTrapFlagPc := Ctx.Rip;
  if Enable then
    Ctx.EFlags := Ctx.EFlags or TRAP_FLAG
  else
    Ctx.EFlags := Ctx.EFlags and (not TRAP_FLAG);
  Result := SetThreadContext(TH, Ctx);
end;

procedure TWinDebugger.SetTrapFlag(TID: DWORD; Enable: Boolean);
begin
  FTrapFlagPc := 0;
  var Done := SetThreadTrapFlag(TID, Enable);
  // Cleared, or never set: nothing is owed by this thread any more. Set: it
  // owes a single step from the address it was armed at.
  if not Enable then
    FTrapArmedAt.Remove(TID)
  else if Done then
    FTrapArmedAt.AddOrSetValue(TID, FTrapFlagPc);
end;

procedure TWinDebugger.SetRIP(TID: DWORD; NewRIP: UInt64);
begin
  SetThreadPc(TID, NewRIP);
end;

{ ---------------------------------------------------------------------------
  Hardware watchpoints.

  DR7 lays every slot out the same way: a local-enable bit at 2*Slot, a 2-bit
  access type at 16 + 4*Slot, and a 2-bit length right above it. The bit maths
  is therefore architecture-neutral and lives here once; only the reading and
  writing of the register file differ per bitness, and that is already behind
  the thread-context funnel.
  --------------------------------------------------------------------------- }

// Pure register-file write for ONE thread. No allocator bookkeeping: callers
// decide separately what FWatchSlots should say once every thread they care
// about has been touched. Refusals, never roundings -- the hardware ignores
// the low bits of DRn, so a misaligned or odd-sized request would quietly
// watch a NEIGHBOURING cell and report success, the one failure mode a
// watchpoint must not have.
function TWinDebugger.ArmWatchRegistersOnThread(TID: DWORD; Slot: Integer;
  Address: UInt64; SizeBytes: Integer; WriteOnly: Boolean;
  out Reason: string): Boolean;

  function TryLengthEncoding(out Bits: UInt64): Boolean;
  begin
    Result := True;
    case SizeBytes of
      1: Bits := 0;
      2: Bits := 1;
      4: Bits := 3;
      8: Bits := 2;
    else
      Bits := 0;
      Result := False;
    end;
  end;

begin
  Reason := '';
  if (Slot < 0) or (Slot > 3) then begin
    Reason := 'slot must be 0..3 -- the hardware has exactly four';
    Exit(False);
  end;
  var LenBits: UInt64;
  if not TryLengthEncoding(LenBits) then begin
    Reason := 'size must be 1, 2, 4 or 8 bytes';
    Exit(False);
  end;
  if TargetLayout.PointerSize < 8 then begin
    if SizeBytes = 8 then begin
      Reason := 'an 8-byte watchpoint exists only in 64-bit mode';
      Exit(False);
    end;
    if Address > $FFFFFFFF then begin
      Reason := 'a 32-bit target has no such address';
      Exit(False);
    end;
  end;
  if (Address = 0) or ((Address mod UInt64(SizeBytes)) <> 0) then begin
    Reason := 'address must be non-zero and aligned to the watched size';
    Exit(False);
  end;

  var Regs: TDebugRegisters;
  if not ReadDebugRegisters(TID, Regs) then begin
    Reason := Format('the debug registers of thread %d are unreadable', [TID]);
    Exit(False);
  end;

  var RwBits: UInt64 := 1;    // 01 = break on write
  if not WriteOnly then
    RwBits := 3;              // 11 = break on read or write. There is no
                              // read-ONLY encoding on x86; saying so is the
                              // surface's job, not this one's.
  var FieldShift := 16 + 4 * Slot;
  Regs.Dr[Slot] := Address;
  Regs.Dr7 := Regs.Dr7 and not (UInt64($F) shl FieldShift);
  Regs.Dr7 := Regs.Dr7 or (RwBits shl FieldShift) or (LenBits shl (FieldShift + 2));
  Regs.Dr7 := Regs.Dr7 or (UInt64(1) shl (2 * Slot));
  Regs.Dr6 := 0;              // a stale B bit would name this slot at the very
                              // next trap, before the watchpoint ever fired

  if not WriteDebugRegisters(TID, Regs) then begin
    Reason := 'the thread context rejected the debug registers';
    Exit(False);
  end;

  var AccessName := 'read/write';
  if WriteOnly then
    AccessName := 'write';
  // Read back rather than trust the write: SetThreadContext can report success
  // and still leave a debug register untouched, and a watchpoint that was never
  // really armed looks exactly like a target that never wrote the cell.
  var Verify: TDebugRegisters;
  if ReadDebugRegisters(TID, Verify) then
    DapLog(Format('ArmWatchRegistersOnThread OK tid=%d slot=%d addr=$%x size=%d access=%s ' +
      '(readback DR%d=$%x DR7=$%x)',
      [TID, Slot, Address, SizeBytes, AccessName, Slot, Verify.Dr[Slot], Verify.Dr7]))
  else
    DapLog(Format('ArmWatchRegistersOnThread OK tid=%d slot=%d addr=$%x size=%d access=%s ' +
      '(readback unavailable)', [TID, Slot, Address, SizeBytes, AccessName]));
  Result := True;
end;

function TWinDebugger.DisarmWatchRegistersOnThread(TID: DWORD; Slot: Integer): Boolean;
begin
  Result := False;
  if (Slot < 0) or (Slot > 3) then
    Exit;
  var Regs: TDebugRegisters;
  if not ReadDebugRegisters(TID, Regs) then
    Exit;
  Regs.Dr[Slot] := 0;
  Regs.Dr7 := Regs.Dr7 and not (UInt64(3) shl (2 * Slot));        // local + global enable
  Regs.Dr7 := Regs.Dr7 and not (UInt64($F) shl (16 + 4 * Slot));  // access + length
  Regs.Dr6 := 0;
  Result := WriteDebugRegisters(TID, Regs);
  if Result then
    DapLog(Format('DisarmWatchRegistersOnThread OK tid=%d slot=%d', [TID, Slot]));
end;

procedure TWinDebugger.ClearWatchSlotOnAllThreads(Slot: Integer);
begin
  for var KV in FThreads do
    DisarmWatchRegistersOnThread(KV.Key, Slot);
end;

// Raw per-thread primitive: arms exactly the one thread named, and updates the
// allocator bookkeeping for that slot (Description is left whatever it already
// was -- '' the first time, so a bare probe/test call reads as "no owner").
// Direct single-thread control for probes and the increment-2 tests; a real
// watchpoint should go through SetDataWatchpoint instead, which replicates.
function TWinDebugger.ArmHardwareWatchpoint(TID: DWORD; Slot: Integer;
  Address: UInt64; SizeBytes: Integer; WriteOnly: Boolean): Boolean;
begin
  var Reason: string;
  Result := (Slot >= 0) and (Slot <= 3) and
    ArmWatchRegistersOnThread(TID, Slot, Address, SizeBytes, WriteOnly, Reason);
  if not Result then begin
    if Reason = '' then
      Reason := 'slot must be 0..3 -- the hardware has exactly four';
    DapLog(Format('ArmHardwareWatchpoint REFUSED tid=%d slot=%d addr=$%x size=%d: %s',
      [TID, Slot, Address, SizeBytes, Reason]));
    Exit;
  end;
  FWatchSlots[Slot].InUse     := True;
  FWatchSlots[Slot].Address   := Address;
  FWatchSlots[Slot].SizeBytes := SizeBytes;
  FWatchSlots[Slot].WriteOnly := WriteOnly;
  FWatchArmedSlots := FWatchArmedSlots or Byte(1 shl Slot);
end;

// Raw per-thread primitive: clears exactly the one thread named, and frees the
// slot's allocator bookkeeping. If the same slot is still physically armed on
// OTHER threads (only reachable by calling the raw primitives directly on
// several threads, never through the allocator) those registers are left as
// they are -- this is the single-thread primitive doing exactly what it says.
function TWinDebugger.DisarmHardwareWatchpoint(TID: DWORD; Slot: Integer): Boolean;
begin
  Result := (Slot >= 0) and (Slot <= 3) and DisarmWatchRegistersOnThread(TID, Slot);
  if not Result then
    Exit;
  FWatchSlots[Slot] := Default(TWatchSlotState);
  FWatchArmedSlots  := FWatchArmedSlots and not Byte(1 shl Slot);
end;

function TWinDebugger.HardwareWatchpointHitCount: Integer;
begin
  Result := FWatchHitCount;
end;

function TWinDebugger.LastHardwareWatchpointHit: TWatchpointHit;
begin
  Result := FLastWatchHit;
end;

// The allocator. Picks the first free slot, arms it on every live thread, and
// only THEN records it in FWatchSlots -- so a partial failure (one thread's
// registers refuse the write) is unwound on the threads already touched
// instead of leaving bookkeeping that claims success.
function TWinDebugger.SetDataWatchpoint(Address: UInt64; SizeBytes: Integer;
  WriteOnly: Boolean; const OwnerDescription: string; out Slot: Integer;
  out RefusalReason: string): Boolean;
begin
  Result := False;
  Slot   := -1;
  RefusalReason := '';

  var Free := -1;
  for var I := 0 to 3 do
    if not FWatchSlots[I].InUse then begin
      Free := I;
      Break;
    end;
  if Free < 0 then begin
    var Occupants := '';
    for var I := 0 to 3 do begin
      var Owner := FWatchSlots[I].Description;
      if Owner = '' then
        Owner := '(no description)';
      if Occupants <> '' then
        Occupants := Occupants + '; ';
      Occupants := Occupants + Format('slot %d: $%x %s', [I, FWatchSlots[I].Address, Owner]);
    end;
    RefusalReason := 'all four hardware data-breakpoint slots are in use -- ' + Occupants;
    Exit;
  end;

  var ArmedTids := TList<DWORD>.Create;
  try
    for var KV in FThreads do begin
      var Reason: string;
      if not ArmWatchRegistersOnThread(KV.Key, Free, Address, SizeBytes, WriteOnly, Reason) then begin
        for var Tid in ArmedTids do
          DisarmWatchRegistersOnThread(Tid, Free);
        RefusalReason := Format('thread %d refused the watchpoint: %s', [KV.Key, Reason]);
        Exit;
      end;
      ArmedTids.Add(KV.Key);
    end;
  finally
    ArmedTids.Free;
  end;

  FWatchSlots[Free].InUse       := True;
  FWatchSlots[Free].Address     := Address;
  FWatchSlots[Free].SizeBytes   := SizeBytes;
  FWatchSlots[Free].WriteOnly   := WriteOnly;
  FWatchSlots[Free].Description := OwnerDescription;
  FWatchSlots[Free].OldValue    := 0;
  ReadProcessMemoryAt(Address, @FWatchSlots[Free].OldValue, SizeBytes);
  FWatchArmedSlots := FWatchArmedSlots or Byte(1 shl Free);
  Slot   := Free;
  Result := True;
  DapLog(Format('SetDataWatchpoint OK slot=%d addr=$%x size=%d writeOnly=%s owner=%s ' +
    '(armed on %d thread(s))',
    [Free, Address, SizeBytes, BoolToStr(WriteOnly, True), OwnerDescription, FThreads.Count]));
end;

function TWinDebugger.ClearDataWatchpoint(Slot: Integer): Boolean;
begin
  Result := False;
  if (Slot < 0) or (Slot > 3) or (not FWatchSlots[Slot].InUse) then
    Exit;
  ClearWatchSlotOnAllThreads(Slot);
  FWatchSlots[Slot] := Default(TWatchSlotState);
  FWatchArmedSlots  := FWatchArmedSlots and not Byte(1 shl Slot);
  Result := True;
  DapLog(Format('ClearDataWatchpoint OK slot=%d', [Slot]));
end;

function TWinDebugger.TakeDebugTrapCause(TID: DWORD): TDebugTrapCause;
const
  DR6_SLOT_MASK = UInt64($F);      // B0..B3: which slot fired
  DR6_BS        = UInt64($4000);   // the trap flag caused this #DB
begin
  // Nothing armed: no slot of OURS can have fired, so leave the pump on exactly
  // the path it walked before watchpoints existed, and pay no context switch
  // for a feature that is not in use. Stepping is single-step-heavy.
  Result.FiredSlots   := 0;
  Result.TrapFlagStep := True;
  if FWatchArmedSlots = 0 then
    Exit;

  var Regs: TDebugRegisters;
  if not ReadDebugRegisters(TID, Regs) then
    Exit;

  // DR6 reads back with its reserved bits SET ($FFFF4FF0 for a step, $FFFF0FF1
  // for a slot-0 hit, measured on both bitnesses), so it must be masked field by
  // field -- never compared whole, never tested for "non-zero".
  Result.FiredSlots   := Byte(Regs.Dr6 and DR6_SLOT_MASK) and FWatchArmedSlots;
  Result.TrapFlagStep := (Regs.Dr6 and DR6_BS) <> 0;

  // Clearing is not optional. The CPU never clears DR6 by itself, so leaving it
  // would make the NEXT trap on this thread carry these bits, and every step
  // after this one would look like a watchpoint hit.
  Regs.Dr6 := 0;
  WriteDebugRegisters(TID, Regs);
end;

procedure TWinDebugger.RecordWatchpointHit(TID: DWORD; FiredSlots: Byte;
  Pc: UInt64);
begin
  var Lowest := 0;
  while (Lowest < 3) and ((FiredSlots and Byte(1 shl Lowest)) = 0) do
    Inc(Lowest);
  Inc(FWatchHitCount);
  FLastWatchHit.ThreadId    := TID;
  FLastWatchHit.Slot        := Lowest;
  FLastWatchHit.FiredSlots  := FiredSlots;
  FLastWatchHit.Address     := FWatchSlots[Lowest].Address;
  FLastWatchHit.Pc          := Pc;
  FLastWatchHit.SizeBytes   := FWatchSlots[Lowest].SizeBytes;
  FLastWatchHit.Description := FWatchSlots[Lowest].Description;
  // "old" is whatever "new" was at the previous hit (or at arm time, for the
  // first one); "new" is read now, AFTER the store the trap reports completed.
  FLastWatchHit.OldValue := FWatchSlots[Lowest].OldValue;
  var NewVal: UInt64 := 0;
  ReadProcessMemoryAt(FWatchSlots[Lowest].Address, @NewVal, FWatchSlots[Lowest].SizeBytes);
  FLastWatchHit.NewValue     := NewVal;
  FWatchSlots[Lowest].OldValue := NewVal;
  DapLog(Format('watchpoint HIT tid=%d slot=%d slots=$%x addr=$%x pc=$%x old=$%x new=$%x (hit %d)',
    [TID, Lowest, FiredSlots, FWatchSlots[Lowest].Address, Pc,
     FLastWatchHit.OldValue, FLastWatchHit.NewValue, FWatchHitCount]));
end;

function TWinDebugger.SetInstructionPointer(VA: UInt64): Boolean;
begin
  if ControlRegisterWriteRefused('rip') then
    Exit(False);
  Result := (FStoppedTid <> 0) and SetThreadPc(FStoppedTid, VA);
end;

function TWinDebugger.CurrentRIP(TID: DWORD): UInt64;
var
  Regs: TRegisterSnapshot;
begin
  if ReadThreadRegisters(TID, Regs) then
    Result := Regs.Pc
  else
    Result := 0;
end;

function TWinDebugger.CurrentRSP(TID: DWORD): UInt64;
var
  Regs: TRegisterSnapshot;
begin
  if ReadThreadRegisters(TID, Regs) then
    Result := Regs.StackPtr
  else
    Result := 0;
end;

// Plant a one-shot step BP at VA and track it in FStepBpVAs. Skips VAs already
// covered by an existing (e.g. user) breakpoint: that BP fires on its own and
// the smOver handler treats the hit as the step landing.
procedure TWinDebugger.PlantStepBp(VA: UInt64);
begin
  if (VA = 0) or (FindBreakpointByVA(VA) >= 0) then Exit;
  var BP := Default(TBreakpointRec);
  BP.VA        := VA;
  BP.IsOneShot := True;
  PlantInt3(BP);
  FBreakpoints.Add(BP);
  FStepBpVAs := FStepBpVAs + [VA];
end;

procedure TWinDebugger.RearmStepBpAfterForeignHit(BpVA: UInt64; Tid: DWORD);
begin
  // The hit handler already deleted the one-shot record and restored the byte.
  // Put the record back UNPLANTED and let the re-arm path plant it after one
  // trap step, exactly as a persistent breakpoint is re-armed -- planting it
  // here would re-trap immediately on the very instruction the thread is
  // parked on and never make progress.
  if FindBreakpointByVA(BpVA) < 0 then begin
    var BP := Default(TBreakpointRec);
    BP.VA        := BpVA;
    BP.IsOneShot := True;
    BP.IsPlanted := False;
    FBreakpoints.Add(BP);
  end;
  var AlreadyTracked := False;
  for var VA in FStepBpVAs do
    if VA = BpVA then begin
      AlreadyTracked := True;
      Break;
    end;
  if not AlreadyTracked then
    FStepBpVAs := FStepBpVAs + [BpVA];

  ArmPendingRearm(Tid, BpVA, True);
end;

// Remove every still-planted step BP. Called when a step-over completes or is
// interrupted by another stop, so the transient INT3s never leak.
procedure TWinDebugger.ClearStepBps;
begin
  for var VA in FStepBpVAs do begin
    // The ONE-SHOT at that address, never whatever record is found there: a
    // user breakpoint can share the address, and it is not this step's to take.
    var Idx := FindOneShotByVA(VA);
    if Idx < 0 then Continue;
    DeleteBreakpointRecord(Idx);
  end;
  SetLength(FStepBpVAs, 0);
end;

// True when Rva belongs to the function currently being stepped over. Uses the
// function's start RVA (looked up via .pdata/TD32 proc ranges) rather than a
// stored [start,end) so a recursive self-call -- which re-enters the same
// start -- is recognised as the same function and handled as a call.
function TWinDebugger.RvaInStepFunc(Rva: UInt64): Boolean;
begin
  var FuncStart: UInt64;
  Result := FDebugInfo.RvaToFunctionStart(Rva, FuncStart) and
            (FuncStart = FStepFuncStart);
end;

// True when Rva maps to a source line different from where the step-over began.
// Used both on each single-step and when a stepped-over call returns: if the
// call was the last instruction on its line, the return address is already the
// next line and we must stop THERE -- not single-step its first instruction,
// which may be another call we would then step over, skipping the line.
function TWinDebugger.StepOverAtNewLine(Rva: UInt64): Boolean;
var
  Loc: TSourceLocation;
begin
  Result := FDebugInfo.RvaToSourceLine(Rva, Loc) and
            (not FStepHasFromLoc or
             not SameText(Loc.SourceFile, FStepFromLoc.SourceFile) or
             (Loc.Line <> FStepFromLoc.Line));
end;

// Decide a single range-based step-over move from the instruction about to
// execute at PcVA. Either reports the landing, plants a run-to-return BP, or
// arms the trap flag for the next single-step. Called both on each single-step
// and right after a persistent-BP re-arm consumed the step that entered a
// callee -- evaluating AT the callee entry, where [RSP] is still the return
// address (a later step is past the prologue push and [RSP] is corrupted).
procedure TWinDebugger.HandleSmOverStep(Tid: DWORD; PcVA: UInt64);
begin
  Inc(FStepSafetyCount);
  var CurRva := VAToRva(PcVA);
  var CurSP  := CurrentRSP(Tid);

  // In-function progress, not the entry RVA (a re-entry at the entry means a
  // recursive self-call, handled as a call below). Stop on a new source line.
  if RvaInStepFunc(CurRva) and (CurRva <> FStepFuncStart) then begin
    if StepOverAtNewLine(CurRva) or (FStepSafetyCount >= 200000) then begin
      FStepMode := smNone;
      ReportStopped(srStep, PcVA);
      Exit;
    end;
    FStepPrevSP := CurSP;
    // A `rep` string instruction is stepped as one instruction: one event per
    // iteration otherwise.
    KeepSingleStepping(Tid, PcVA);
    Exit;
  end;

  // Left the function (or re-entered its entry). RSP dropped across the
  // crossing instruction => a CALL just pushed a return address that points
  // back into the function: run full-speed to it, then resume single-stepping.
  if CurSP < FStepPrevSP then begin
    // The pushed return address is ONE TARGET POINTER wide. Reading 8 bytes on a
    // 32-bit target splices the next stack word into the high half: observed in
    // the field as a run-to-return breakpoint planted at $5196C430B5AA25BC (low
    // half the real return address, high half an unrelated rtl290 address), which
    // failed to plant and let the step-over run free.
    var RetTop: UInt64 := 0;
    if ReadTargetPointer(CurSP, RetTop) and (RetTop <> 0) then begin
      FStepResumeVA := RetTop;
      // CurSP is the SP just after the CALL pushed the return address; the
      // matching RET pops exactly that pointer, so the stepped frame resumes at
      // CurSP + PointerSize. A hit below that is a deeper recursive incarnation
      // returning to the same site.
      {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
      FStepResumeSP := CurSP + UInt64(TargetLayout.PointerSize);
      {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
      PlantStepBp(RetTop);
      ContinueEvent(FProcessId, Tid, DBG_CONTINUE);
      Exit;
    end;
  end;

  // Returned to the caller (or no usable return address): stop here.
  FStepMode := smNone;
  LandOnStepTarget(PcVA, Tid);
end;

{ ---------------- instruction granularity (docs/ASSEMBLY_LEVEL_DEBUGGING.md #1) --- }

// The mnemonic Zydis's Intel formatter printed, lowercased. Classifying by the
// decoder's OWN text is the same discipline ZydisDisassembler already uses for
// direct-branch annotation: this unit never re-derives from raw bytes what the
// decoder was asked to produce. `syscall` / `sysenter` are single tokens and so
// cannot be mistaken for `call`.
function FirstMnemonicToken(const Text: string): string;
begin
  Result := LowerCase(Trim(Text));
  var SpaceAt := Pos(' ', Result);
  if SpaceAt > 0 then
    Result := Copy(Result, 1, SpaceAt - 1);
end;

// A `rep`-family prefix, which Zydis prints as its own leading token. THE new
// hazard of instruction stepping: such an instruction traps once per ITERATION,
// so a trap-flag step retires one iteration and leaves the PC exactly where it
// was. Stepped that way a `rep movsb` over a large block produces thousands of
// stops and reads as a hang, so it is completed as a whole -- one-shot at
// PC + length -- by BOTH step-into and step-over. A string move has no callee,
// so nothing is lost by not entering it.
function MnemonicIsRepPrefix(const Mnemonic: string): Boolean;
begin
  for var Prefix in ['rep', 'repe', 'repz', 'repne', 'repnz'] do
    if Mnemonic = Prefix then
      Exit(True);
  Result := False;
end;

function TWinDebugger.InstructionDisassembler: IDisassembler;
begin
  if FInstrDisasm = nil then begin
    var Mode: TDisasmMachineMode;
    if TargetLayout.PointerSize = 8 then
      Mode := dmmLong64
    else
      Mode := dmmLegacy32;
    // ReadCodeMemoryAt, never ReadProcessMemoryAt: it restores the debugger's
    // OWN planted INT3 bytes, so an instruction carrying a breakpoint decodes as
    // the user's opcode rather than as `int3`, and it truncates at the end of a
    // committed region instead of failing the whole read.
    var Reader: TDisasmByteReader :=
      function(VA: UInt64; Buf: Pointer; Size: Integer): Integer
      begin
        Result := Integer(ReadCodeMemoryAt(VA, Buf, NativeUInt(Size)));
      end;
    FInstrDisasm := TZydisDisassembler.Create(Mode, Reader, nil, 0,
      ResolveZydisDllPathForThisExe);
  end;
  Result := FInstrDisasm;
end;

procedure TWinDebugger.SetInstructionDisassembler(const Disasm: IDisassembler);
begin
  FInstrDisasm := Disasm;
end;

function TWinDebugger.BuildInstructionStepPlan(Kind: TInstructionStepKind;
  Tid: DWORD; out Plan: TInstrStepPlan; out RefusalReason: string): Boolean;

  function Refuse(const Reason: string): Boolean;
  begin
    RefusalReason := Reason;
    Result        := False;
  end;

begin
  Plan          := Default(TInstrStepPlan);
  Plan.Kind     := Kind;
  RefusalReason := '';

  var Regs: TRegisterSnapshot;
  if not ReadThreadRegisters(Tid, Regs) or not Regs.Valid then
    Exit(Refuse(Format('the register context of thread %d could not be read', [Tid])));

  // Every kind requires the backend, including step-out, which decodes nothing
  // itself: a surface where two of three kinds refuse and the third silently
  // works is a worse contract than one sentence. There is no fallback decoder
  // anywhere in this project and instruction lengths are never guessed.
  var Disasm := InstructionDisassembler;
  if (Disasm = nil) or not Disasm.Available then begin
    var Status := 'no disassembler backend is configured';
    if Disasm <> nil then
      Status := Disasm.StatusText;
    Exit(Refuse('instruction stepping needs the disassembler backend: ' + Status));
  end;

  if Kind = iskOut then begin
    // .pdata on x64, [EBP+4] on x86 -- CallerReturnAddress is already that seam.
    var Ret := CallerReturnAddress(Tid);
    if not IsPlausibleReturnAddress(Ret) then
      Exit(Refuse(Format('no return address can be proven for the frame at $%x ' +
        '(no unwind data and no usable frame pointer): instruction step-out ' +
        'refuses rather than running to a plausible-looking address', [Regs.Pc])));
    Plan.UseTrapFlag := False;
    Plan.ResumeVA    := Ret;
    // The matching RET pops at least one target pointer, so a hit at or below
    // the current stack pointer belongs to a deeper incarnation of a recursive
    // callee returning to the very same site.
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    Plan.MinResumeSP := Regs.StackPtr + UInt64(TargetLayout.PointerSize);
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    Exit(True);
  end;

  var Insns := Disasm.Disassemble(Regs.Pc, 1);
  if (Length(Insns) = 0) or (not Insns[0].Decoded) or (Insns[0].Length <= 0) then
    Exit(Refuse(Format('the bytes at $%x do not decode as an instruction, so its ' +
      'length is unknown; refusing to guess one', [Regs.Pc])));

  var Mnemonic := FirstMnemonicToken(Insns[0].Text);
  var MustRunPastIt := MnemonicIsRepPrefix(Mnemonic) or
                       ((Mnemonic = 'call') and (Kind = iskOver));
  if not MustRunPastIt then begin
    Plan.UseTrapFlag := True;
    Exit(True);
  end;

  // Exact, because the decoder just produced the length -- which makes this
  // MORE reliable than the source-level step-over's return-address arithmetic,
  // not less.
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Plan.ResumeVA := Regs.Pc + UInt64(Insns[0].Length);
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  if not AddressIsExecutable(Plan.ResumeVA) then
    Exit(Refuse(Format('the address after the instruction at $%x ($%x) is not ' +
      'executable memory; refusing to plant a breakpoint there',
      [Regs.Pc, Plan.ResumeVA])));
  Plan.UseTrapFlag := False;
  // A call+ret nets to no stack change, and a rep touches the stack not at all,
  // so the landing must be at the SAME stack pointer this step started from.
  Plan.MinResumeSP := Regs.StackPtr;
  Result := True;
end;

function TWinDebugger.StepInstruction(Kind: TInstructionStepKind;
  ThreadId: DWORD; out RefusalReason: string): Boolean;
begin
  RefusalReason := '';
  Result        := False;
  if (FProcess = 0) or FHasExited then begin
    RefusalReason := 'there is no live debuggee to step';
    Exit;
  end;
  if not FIsStopped then begin
    RefusalReason := 'the debuggee is running; instruction stepping needs a stop';
    Exit;
  end;
  var Tid := ThreadId;
  if Tid = 0 then
    Tid := FStoppedTid;
  if (Tid = 0) or not FThreads.ContainsKey(Tid) then begin
    RefusalReason := Format('thread %d is not a live thread of the debuggee', [Tid]);
    Exit;
  end;
  // An instruction step through a counting site would show the trampoline:
  // the instructions that run there are copies, at addresses the program
  // does not have. A source-line step passes them as one.
  if FCounting.InstalledCount > 0 then begin
    RefusalReason := Format('counting probes are installed (%d sites): the code at their sites runs in ' +
      'trampolines, so an instruction step cannot show the program''s own instructions there. Step by ' +
      'source line, or end the collection that installed them', [FCounting.InstalledCount]);
    Exit;
  end;

  // On x86 a stack walk does not survive a still-planted breakpoint (docs/TRAPS.md),
  // and step-out takes one. At a breakpoint stop the byte is already restored
  // and the PC already rewound by the hit handler; this covers the remaining
  // case -- a step that LANDED on an address carrying a persistent breakpoint --
  // and is the same call the step command itself makes on the Run thread.
  if PersistentRecordIsPlantedAt(CurrentRIP(Tid)) then
    UnpatchBpAtRip(Tid);

  var Plan: TInstrStepPlan;
  if not BuildInstructionStepPlan(Kind, Tid, Plan, RefusalReason) then begin
    DapLog('StepInstruction REFUSED: ' + RefusalReason);
    Exit;
  end;

  var Cmd := Default(TCommand);
  Cmd.Kind      := ckStepInstruction;
  Cmd.ThreadId  := Tid;
  Cmd.InstrStep := Plan;
  PostCommand(Cmd);
  Result := True;
end;

procedure TWinDebugger.DoStepInstruction(const Cmd: TCommand);
begin
  var Tid := Cmd.ThreadId;
  if Tid = 0 then
    Tid := FStoppedTid;
  FIsStopped             := False;
  FPendingContinueStatus := DBG_CONTINUE;
  UnpatchBpAtRip(Tid);
  FreezeThreadsForStep(Tid);
  ClearStepBps;

  FStepMode          := smInstr;
  FInstrStepKind     := Cmd.InstrStep.Kind;
  FInstrStepTid      := Tid;
  FInstrStepTrapFlag := Cmd.InstrStep.UseTrapFlag;
  FStepOverVA        := Cmd.InstrStep.ResumeVA;
  FStepResumeSP      := Cmd.InstrStep.MinResumeSP;
  FStepResumeVA      := 0;
  FStepRaiseArmed    := False;
  FStepSafetyCount   := 0;
  FStepMinSP         := 0;
  FStepHasFromLoc    := False;

  if FInstrStepTrapFlag then
    SetTrapFlag(Tid, True)
  else
    // Thread-scoped by construction: every other thread is frozen for the
    // duration, and InstrStepLandedAt re-checks both the thread and the stack
    // pointer, so a recursive callee reaching the same address one frame deeper
    // cannot end the step early.
    PlantStepBp(Cmd.InstrStep.ResumeVA);

  DapLog(Format('StepInstruction: kind=%d tid=%d trapFlag=%s resumeVA=$%x minSP=$%x',
    [Ord(FInstrStepKind), Tid, BoolToStr(FInstrStepTrapFlag, True),
     FStepOverVA, FStepResumeSP]));
  ReleasePendingEvent(DBG_CONTINUE);
end;

function TWinDebugger.InstrStepLandedAt(BpVA: UInt64; Tid: DWORD): Boolean;
begin
  Result := False;
  if (FStepMode <> smInstr) or FInstrStepTrapFlag then
    Exit;
  if (BpVA = 0) or (BpVA <> FStepOverVA) or (Tid <> FInstrStepTid) then
    Exit;
  // A deeper recursive incarnation returns to the SAME address at a LOWER stack
  // pointer. Reported there, the step lands on the right instruction in the
  // wrong frame and every local belongs to another recursion level.
  if (FStepResumeSP <> 0) and (CurrentRSP(Tid) < FStepResumeSP) then
    Exit;
  Result := True;
end;

procedure TWinDebugger.EndInstructionStep;
begin
  ClearStepBps;
  FStepMode          := smNone;
  FStepOverVA        := 0;
  FStepResumeSP      := 0;
  FInstrStepTid      := 0;
  FInstrStepTrapFlag := False;
end;

{ ---------------------------------------- stepping at an exception stop ---- }

function TWinDebugger.DescribeUserCodeAt(VA: UInt64; out Where: string): Boolean;
var
  Loc: TSourceLocation;
begin
  Where  := '';
  Result := False;
  if (VA = 0) or (FDebugInfo = nil) then
    Exit;
  var Rva := VAToRva(VA);
  if not FDebugInfo.RvaToSourceLine(Rva, Loc) then begin
    var ModuleName: string;
    if (FPlanMetPendingModule = '') and LineSymbolsPendingFor(VA, ModuleName) then
      FPlanMetPendingModule := ModuleName;
    Exit;
  end;
  if Loc.Line <= 0 then
    Exit;
  var FuncName := '';
  FDebugInfo.RvaToFunctionName(Rva, FuncName);
  if FuncName <> '' then
    Where := Format('%s (%s:%d)', [FuncName, ExtractFileName(Loc.SourceFile), Loc.Line])
  else
    Where := Format('%s:%d', [ExtractFileName(Loc.SourceFile), Loc.Line]);
  Result := True;
end;

function TWinDebugger.FunctionNameAt(VA: UInt64): string;
begin
  Result := '';
  if (VA = 0) or (FDebugInfo = nil) then
    Exit;
  if not FDebugInfo.RvaToFunctionName(VAToRva(VA), Result) then
    Result := '';
end;

// x64. The handler address is derivable EXACTLY here, and the layout is
// documented in docs/EH_FORMAT_NOTES.md: RUNTIME_FUNCTION (dbghelp's own .pdata
// lookup) -> UNWIND_INFO -> language handler -> Delphi's MSVC-shaped scope
// table -> per-entry finally funclet / bare except block / `on` clause table.
//
// Two rules from that document are load-bearing and are enforced below rather
// than assumed:
//   * the scope table is decoded ONLY when the language handler really is
//     Delphi's _DelphiExceptionHandler. Under MSVC's __C_specific_handler the
//     same field is a FILTER FUNCTION and the decode yields confident nonsense;
//   * a breakpoint is planted only on a decoded BLOCK address, never on a
//     scope entry's Handler field -- when that field is a clause-table RVA an
//     $CC written there overwrites the clause COUNT and derails dispatch.
function TWinDebugger.PlanExceptionStep(Tid: DWORD;
  out Plan: TExceptionStepPlan; out RefusalReason: string): Boolean;
const
  MAX_FRAMES          = 30;
  UNW_FLAG_EHANDLER   = $01;
  UNW_FLAG_UHANDLER   = $02;
  UNW_FLAG_CHAININFO  = $04;
  MAX_CHAIN_DEPTH     = 4;
  MAX_SCOPE_ENTRIES   = 256;
  MAX_CLAUSES         = 64;
type
  // What one frame turned out to be. `fvPassThrough` is the common case: the
  // routine declares no handler covering its PC, so the exception cannot stop
  // there and the walk continues. `fvOpaque` is a frame that CAN receive it but
  // whose landing we cannot prove -- the walk stops and the step refuses.
  TFrameVerdict = (fvPassThrough, fvHandles, fvOpaque);
var
  Blocks:   TArray<UInt64>;
  Describe: string;
  Why:      string;

  function ReadU32At(VA: UInt64; out Value: UInt32): Boolean;
  begin
    Value  := 0;
    Result := ReadProcessMemoryAt(VA, @Value, SizeOf(Value));
  end;

  procedure NoteBlock(VA: UInt64; const Kind, Where: string);
  begin
    for var Existing in Blocks do
      if Existing = VA then
        Exit;
    Blocks := Blocks + [VA];
    if Describe = '' then
      Describe := Format('%s in %s', [Kind, Where])
    else
      Describe := Describe + Format(', %s in %s', [Kind, Where]);
  end;

  // DWORD Count; Count x { DWORD ClassVmtRva; DWORD BlockRva }. Every clause's
  // block is planted, not just the matching one: only the matching clause ever
  // executes, so letting the first hit win is exact, while re-deriving Delphi's
  // class matching (ancestors, re-raise, interfaces) here would be a second
  // implementation of it -- and a wrong match plants in a block that never runs,
  // which reads as a step that hung.
  function DecodeClauseTable(ModBase: UInt64; TableRva: UInt32): Boolean;
  begin
    Result := False;
    var Count: UInt32;
    if not ReadU32At(ModBase + TableRva, Count) then
      Exit;
    if (Count = 0) or (Count > MAX_CLAUSES) then
      Exit;
    for var I := 0 to Integer(Count) - 1 do begin
      var Pair: array[0..1] of UInt32;
      if not ReadProcessMemoryAt(ModBase + TableRva + 4 + UInt64(I) * 8,
               @Pair[0], SizeOf(Pair)) then
        Exit;
      var Where: string;
      if not DescribeUserCodeAt(ModBase + Pair[1], Where) then
        Exit;
      NoteBlock(ModBase + Pair[1], 'except', Where);
      Result := True;
    end;
  end;

  // The entries of ONE function's scope table that cover FrameRva. More than one
  // covers it when the routine nests a try inside another try; every covering
  // entry's block is planted and the innermost simply gets there first, so no
  // assumption about the table's ordering is needed.
  function DecodeScopeTable(ModBase: UInt64; TableRva: UInt32;
    FuncBeginRva, FuncEndRva, FrameRva: UInt32): TFrameVerdict;
  begin
    var Count: UInt32;
    if not ReadU32At(ModBase + TableRva, Count) then
      Exit(fvOpaque);
    if (Count = 0) or (Count > MAX_SCOPE_ENTRIES) then begin
      Why := Format('its Delphi scope table at $%x declares an implausible entry ' +
        'count (%d)', [ModBase + TableRva, Count]);
      Exit(fvOpaque);
    end;
    Result := fvPassThrough;
    for var I := 0 to Integer(Count) - 1 do begin
      var E: array[0..3] of UInt32;    // Begin, End, Handler, Target
      if not ReadProcessMemoryAt(ModBase + TableRva + 4 + UInt64(I) * 16,
               @E[0], SizeOf(E)) then begin
        Why := Format('entry %d of its Delphi scope table at $%x could not be read',
          [I, ModBase + TableRva]);
        Exit(fvOpaque);
      end;
      // A protected range must lie inside the function the unwind info belongs
      // to. Anything else means this is not the table shape we think it is.
      if (E[0] >= E[1]) or (E[0] < FuncBeginRva) or (E[1] > FuncEndRva) then begin
        Why := Format('entry %d of its Delphi scope table at $%x is not a protected ' +
          'range inside the routine ($%x..$%x)',
          [I, ModBase + TableRva, E[0], E[1]]);
        Exit(fvOpaque);
      end;
      if (FrameRva < E[0]) or (FrameRva >= E[1]) then
        Continue;
      var Where: string;
      if E[2] = 0 then begin
        // try/finally: Target is the finally funclet.
        if not DescribeUserCodeAt(ModBase + E[3], Where) then begin
          Why := Format('the finally funclet its scope table names ($%x) does not map ' +
            'to a source line', [ModBase + E[3]]);
          Exit(fvOpaque);
        end;
        NoteBlock(ModBase + E[3], 'finally', Where);
        Result := fvHandles;
      end
      else if E[2] <= 2 then begin
        // A bare `except` with no `on` clause: Handler is a flag, not an RVA,
        // and Target is the block itself.
        if not DescribeUserCodeAt(ModBase + E[3], Where) then begin
          Why := Format('the except block its scope table names ($%x) does not map ' +
            'to a source line', [ModBase + E[3]]);
          Exit(fvOpaque);
        end;
        NoteBlock(ModBase + E[3], 'except', Where);
        Result := fvHandles;
      end
      else begin
        if not DecodeClauseTable(ModBase, E[2]) then begin
          Why := Format('the `on`-clause table its scope table names ($%x) does not ' +
            'decode into block addresses that map to source lines', [ModBase + E[2]]);
          Exit(fvOpaque);
        end;
        // Some entries carry BOTH a clause table and a Target block.
        if (E[3] <> 0) and DescribeUserCodeAt(ModBase + E[3], Where) then
          NoteBlock(ModBase + E[3], 'except', Where);
        Result := fvHandles;
      end;
    end;
  end;

  function DecodeUnwindInfo(ModBase: UInt64; UnwindRva, FuncBeginRva,
    FuncEndRva, FrameRva: UInt32; Depth: Integer): TFrameVerdict;
  begin
    if Depth > MAX_CHAIN_DEPTH then begin
      Why := 'its UNWIND_INFO chain is deeper than this debugger follows';
      Exit(fvOpaque);
    end;
    var Hdr: array[0..3] of Byte;
    if not ReadProcessMemoryAt(ModBase + UnwindRva, @Hdr[0], SizeOf(Hdr)) then begin
      Why := Format('its UNWIND_INFO at $%x could not be read', [ModBase + UnwindRva]);
      Exit(fvOpaque);
    end;
    var Version := Hdr[0] and 7;
    if (Version <> 1) and (Version <> 2) then begin
      Why := Format('its UNWIND_INFO at $%x declares version %d, which this debugger ' +
        'does not decode', [ModBase + UnwindRva, Version]);
      Exit(fvOpaque);
    end;
    var Flags := Hdr[0] shr 3;
    // The UNWIND_CODE array is padded to an EVEN number of 2-byte slots; the
    // handler RVA and its data follow it.
    var Slots   := (Integer(Hdr[2]) + 1) and not 1;
    var TailRva := UnwindRva + 4 + UInt32(Slots) * 2;

    if (Flags and (UNW_FLAG_EHANDLER or UNW_FLAG_UHANDLER)) <> 0 then begin
      var HandlerRva: UInt32;
      if not ReadU32At(ModBase + TailRva, HandlerRva) then begin
        Why := 'its language-handler RVA could not be read';
        Exit(fvOpaque);
      end;
      var HandlerName := '';
      if FDebugInfo <> nil then
        FDebugInfo.RvaToFunctionName(VAToRva(ModBase + HandlerRva), HandlerName);
      if not ContainsText(HandlerName, 'DelphiExceptionHandler') then begin
        var Named := HandlerName;
        if Named = '' then
          Named := 'an unnamed routine';
        Why := Format('its language handler at $%x is %s, not Delphi''s ' +
          '_DelphiExceptionHandler, so the data after it is not a Delphi scope ' +
          'table and decoding it would produce a confident wrong answer',
          [ModBase + HandlerRva, Named]);
        Exit(fvOpaque);
      end;
      Exit(DecodeScopeTable(ModBase, TailRva + 4, FuncBeginRva, FuncEndRva, FrameRva));
    end;

    if (Flags and UNW_FLAG_CHAININFO) <> 0 then begin
      var Chained: TRuntimeFunctionEntry;
      if not ReadProcessMemoryAt(ModBase + TailRva, @Chained, SizeOf(Chained)) then begin
        Why := 'its chained RUNTIME_FUNCTION could not be read';
        Exit(fvOpaque);
      end;
      Exit(DecodeUnwindInfo(ModBase, Chained.UnwindInfoAddress,
        Chained.BeginAddress, Chained.EndAddress, FrameRva, Depth + 1));
    end;

    // No handler and no chain: this routine cannot receive the exception.
    Result := fvPassThrough;
  end;

begin
  Plan          := Default(TExceptionStepPlan);
  Plan.ThreadId := Tid;
  RefusalReason := '';
  Blocks        := nil;
  Describe      := '';
  Why           := '';

  var TH := ThreadHandle(Tid);
  if TH = 0 then begin
    RefusalReason := Format('thread %d could not be opened, so its stack cannot be ' +
      'walked to find the handler this exception will reach', [Tid]);
    Exit(False);
  end;
  EnsureSymInitialized;
  var Ctx: TContext;
  var SeedPc, SeedSp, SeedFp: UInt64;
  if not FillStackWalkContext(TH, Ctx, SeedPc, SeedSp, SeedFp) then begin
    RefusalReason := Format('the register context of thread %d could not be read, ' +
      'so its stack cannot be walked to find the handler this exception will reach',
      [Tid]);
    Exit(False);
  end;

  var Walked := 0;
  for var Raw in WalkRawFrames(TH, SeedPc, SeedSp, SeedFp, MAX_FRAMES) do begin
    if Raw.PC = 0 then
      Break;
    Inc(Walked);
    // A frame with no source line is never a landing site: the step exists to
    // put the user in their own source, and an OS / RTL frame has none. Its own
    // handler (typically MSVC's __C_specific_handler in ntdll or kernelbase) is
    // therefore skipped rather than refused on -- refusing there would make the
    // whole feature unreachable, since a Delphi raise always passes through
    // kernelbase!RaiseException.
    var FrameWhere: string;
    if not DescribeUserCodeAt(Raw.PC, FrameWhere) then
      Continue;
    var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, Raw.PC);
    if RF = nil then
      Continue;
    var ModBase: UInt64 := SymGetModuleBase64(FProcess, Raw.PC);
    if ModBase = 0 then
      Continue;

    Why := '';
    // For frames above 0 the walker's PC is the RETURN address, which is the
    // address the protected range has to cover -- the call it is about to
    // return into is what sits inside the try.
    var Verdict := DecodeUnwindInfo(ModBase, RF.UnwindInfoAddress,
      RF.BeginAddress, RF.EndAddress, UInt32(Raw.PC - ModBase), 0);

    if Verdict = fvPassThrough then
      Continue;

    if Verdict = fvOpaque then begin
      if Why = '' then
        Why := 'its exception-handling data could not be decoded';
      RefusalReason := Format(
        'a step at an exception stop runs to the handler that receives it. The first ' +
        'frame that can receive this one -- %s at $%x -- cannot be decoded: %s. ' +
        'Refusing rather than delivering the exception and guessing where it lands.',
        [FrameWhere, Raw.PC, Why]);
      Exit(False);
    end;

    Plan.HandlerVAs  := Blocks;
    Plan.Description := Describe;
    Exit(True);
  end;

  if Walked = 0 then
    RefusalReason := Format('the stack of thread %d could not be walked, so the ' +
      'handler this exception will reach cannot be found', [Tid])
  else
    RefusalReason := Format('no frame on the stack of thread %d protects the code ' +
      'this exception came from, so there is no except or finally block to step to. ' +
      'Continue instead: the exception is unhandled and the program''s own default ' +
      'handling will run.', [Tid]);
  Result := False;
end;

function TWinDebugger.StoppedOnUndeliveredException: Boolean;
begin
  Result := FIsStopped and (FPendingContinueStatus = DWORD(DBG_EXCEPTION_NOT_HANDLED));
end;

function TWinDebugger.LastStepNote: string;
begin
  Result := FLastStepNote;
end;

function TWinDebugger.StepToExceptionHandler(ThreadId: DWORD;
  out RefusalReason: string): Boolean;
begin
  RefusalReason := '';
  Result        := False;
  if (FProcess = 0) or FHasExited then begin
    RefusalReason := 'there is no live debuggee to step';
    Exit;
  end;
  if not FIsStopped then begin
    RefusalReason := 'the debuggee is running; stepping needs a stop';
    Exit;
  end;
  if not StoppedOnUndeliveredException then begin
    RefusalReason := 'the debuggee is not stopped on an undelivered exception';
    Exit;
  end;
  var Tid := ThreadId;
  if Tid = 0 then
    Tid := FStoppedTid;
  // The exception belongs to the thread that raised it, and only that thread's
  // stack has a handler for it. Stepping "another thread" at an exception stop
  // is not a thing that exists, so honour the request only when it names the
  // faulting thread.
  if (Tid <> 0) and (Tid <> FStoppedTid) then begin
    RefusalReason := Format('the debuggee is stopped on an exception raised by thread ' +
      '%d; a step at an exception stop follows THAT exception to its handler and ' +
      'cannot be targeted at thread %d', [FStoppedTid, Tid]);
    Exit;
  end;
  Tid := FStoppedTid;

  var Plan: TExceptionStepPlan;
  FPlanMetPendingModule := '';
  var Planned := PlanExceptionStep(Tid, Plan, RefusalReason);
  // A frame without a line is passed over as code that is not the user's. One
  // whose lines are on their way may be, and may hold the handler: neither the
  // plan nor a refusal made without it can be trusted.
  if FPlanMetPendingModule <> '' then begin
    RefusalReason := Format('the symbols of %s are still being read, and the handler this exception reaches ' +
      'may be in it. Step again in a moment.', [FPlanMetPendingModule]);
    DapLog('StepToExceptionHandler REFUSED: ' + RefusalReason);
    Exit;
  end;
  if not Planned then begin
    DapLog('StepToExceptionHandler REFUSED: ' + RefusalReason);
    Exit;
  end;
  if Length(Plan.HandlerVAs) = 0 then begin
    RefusalReason := 'no handler block address could be proven for this exception';
    DapLog('StepToExceptionHandler REFUSED: ' + RefusalReason);
    Exit;
  end;

  var Cmd := Default(TCommand);
  Cmd.Kind     := ckStepToHandler;
  Cmd.ThreadId := Tid;
  Cmd.ExcStep  := Plan;
  PostCommand(Cmd);
  Result := True;
end;

procedure TWinDebugger.DoStepToHandler(const Cmd: TCommand);
begin
  var Tid := Cmd.ThreadId;
  if Tid = 0 then
    Tid := FStoppedTid;
  FIsStopped := False;
  // The exception is delivered: nothing at the faulting address runs next.
  UnpatchBpAtRip(Tid, DBG_EXCEPTION_NOT_HANDLED);
  ClearStepBps;

  FStepMode        := smToHandler;
  FExcStepVAs      := Cmd.ExcStep.HandlerVAs;
  FExcStepTid      := Tid;
  FExcStepFromVA   := FLastExceptionAddr;
  FExcStepFromCode := FLastExceptionCode;
  FExcStepDesc     := Cmd.ExcStep.Description;
  FStepOverVA      := 0;
  FStepResumeVA    := 0;
  FStepResumeSP    := 0;
  FStepRaiseArmed  := False;
  FStepSafetyCount := 0;
  FStepMinSP       := 0;
  FStepHasFromLoc  := False;
  FLastStepNote    := '';

  for var VA in Cmd.ExcStep.HandlerVAs do
    PlantStepBp(VA);

  // Deliberately NOT FreezeThreadsForStep. Everything else this engine steps is
  // a handful of instructions; this one runs the OS's exception dispatch and
  // Delphi's unwind, which take the memory manager's locks. Freezing a thread
  // that holds one turns a step into a process-wide deadlock. The landing is
  // kept thread-scoped by ExcStepLandedAt instead, which is the same guard the
  // recursion cases already use.
  DapLog(Format('StepToExceptionHandler: tid=%d blocks=%d landing=%s',
    [Tid, Length(Cmd.ExcStep.HandlerVAs), FExcStepDesc]));
  // The whole mechanism: the exception has to be DELIVERED for the handler to
  // run at all. Resuming with DBG_CONTINUE swallows it and re-executes the
  // faulting instruction, which is the defect this step exists to fix.
  FPendingContinueStatus := DBG_CONTINUE;
  ReleasePendingEvent(DBG_EXCEPTION_NOT_HANDLED);
end;

function TWinDebugger.ExcStepBlock(BpVA: UInt64): Boolean;
begin
  Result := False;
  if (FStepMode <> smToHandler) or (BpVA = 0) then
    Exit;
  for var VA in FExcStepVAs do
    if VA = BpVA then
      Exit(True);
end;

function TWinDebugger.ExcStepLandedAt(BpVA: UInt64; Tid: DWORD): Boolean;
begin
  Result := ExcStepBlock(BpVA) and (Tid = FExcStepTid);
end;

procedure TWinDebugger.EndExceptionStep;
begin
  ClearStepBps;
  FStepMode        := smNone;
  FExcStepVAs      := nil;
  FExcStepTid      := 0;
  FExcStepFromVA   := 0;
  FExcStepFromCode := 0;
  FExcStepDesc     := '';
end;

// Plant a one-shot BP at every source line of the function currently being
// stepped over. Used only when a raise unwinds during a step-over: control
// re-enters the function at its except/finally handler -- not at the call's
// return address -- so the run-to-return resume BP would never fire. Binary-
// searches the sorted line RVAs to the function's start, then scans forward
// within a generous window (no real function exceeds it), so the cost is the
// function's own line count, never the whole program's.
procedure TWinDebugger.PlantInFuncStepBps;
const
  FUNC_MAX_SPAN = $40000; // 256 KB of code; larger than any real function
begin
  var Rvas := FDebugInfo.SortedRvas;
  if Length(Rvas) = 0 then
    Exit;
  var Lo := 0;
  var Hi := Length(Rvas);
  while Lo < Hi do begin
    var Mid := (Lo + Hi) div 2;
    if Rvas[Mid] < FStepFuncStart then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  for var I := Lo to High(Rvas) do begin
    if Rvas[I] >= FStepFuncStart + FUNC_MAX_SPAN then
      Break;
    if RvaInStepFunc(Rvas[I]) then
      PlantStepBp(RvaToVA(Rvas[I]));
  end;
end;

// dbghelp is initialised once per process, on first use. fInvadeProcess=True
// enumerates every module mapped AT THAT MOMENT -- which includes the main exe,
// for which the debug loop never receives a LOAD_DLL event. Modules mapped later
// are registered one at a time (RegisterModuleWithDbgHelp).
procedure TWinDebugger.EnsureSymInitialized;
begin
  if FSymInitialized or (FProcess = 0) then
    Exit;
  SymSetOptions(SymGetOptions or SYMOPT_FAIL_CRITICAL_ERRORS);
  SymInitialize(FProcess, nil, True);
  FSymInitialized := True;
end;

// Tell dbghelp about a module that was mapped after it was initialised. Without
// this, SymFunctionTableAccess64 returns nil for every address inside the module,
// so StackWalk64 has no .pdata unwind info and silently falls back to the AMD64
// leaf convention (return address := [RSP]). Just past a Delphi prologue
// (push rbp; sub rsp,N; mov rbp,rsp) RSP equals RBP, so [RSP] is an uninitialised
// local: the walk then truncates the call stack to a single frame and step-out
// (which unwinds through the same code path) loses its caller.
procedure TWinDebugger.RegisterModuleWithDbgHelp(const Path: string;
  Base, ImageSize: UInt64);
begin
  if Base = 0 then
    Exit;
  // Only modules loaded AFTER initialisation need this: the fInvadeProcess sweep
  // that EnsureSymInitialized still performs covers everything mapped before it.
  if not FSymInitialized then
    Exit;
  var ImageName: PWideChar := nil;
  if Path <> '' then
    ImageName := PWideChar(Path);
  SetLastError(ERROR_SUCCESS);
  if (SymLoadModuleExW(FProcess, 0, ImageName, nil, Base, DWORD(ImageSize),
      nil, 0) = 0) and (GetLastError <> ERROR_SUCCESS) then
    DapLog(Format('SymLoadModuleEx failed for %s base=$%x err=%d',
      [Path, Base, GetLastError]));
end;

// SizeOfImage out of the PE header of an image already mapped in the debuggee.
// 0 when it cannot be read, which callers must treat as "extent unknown" rather
// than "empty".
function TWinDebugger.ReadMappedImageBaseAndEntry(Base: UInt64; out HeaderBase: UInt64;
  out EntryRva: Cardinal): Boolean;
// The ImageBase field and the entry point of a MAPPED image's header. An image
// mapped at the address its header names needs no relocation or was relocated
// when it was mapped (dynamic base). A header that names ANOTHER address is a
// fixed-base image that had to move: the loader relocates that one after its
// load event, and leaves the field as it was.
var
  Head: array[0..$3FF] of Byte;
  R: NativeUInt;
begin
  HeaderBase := 0;
  EntryRva   := 0;
  Result := False;
  if (FProcess = 0) or (Base = 0) then
    Exit;
  if not (ReadProcessMemory(FProcess, Pointer(Base), @Head[0], SizeOf(Head), R) and (R = SizeOf(Head))) then
    Exit;
  if (Head[0] <> Ord('M')) or (Head[1] <> Ord('Z')) then
    Exit;
  var PeOfs := PCardinal(@Head[$3C])^;
  if UInt64(PeOfs) + 24 + 32 > SizeOf(Head) then
    Exit;
  if PCardinal(@Head[PeOfs])^ <> $00004550 then
    Exit;
  var Optional := PeOfs + 24;
  EntryRva := PCardinal(@Head[Optional + 16])^;
  case PWord(@Head[Optional])^ of
    $010B: HeaderBase := PCardinal(@Head[Optional + 28])^;
    $020B: HeaderBase := PUInt64(@Head[Optional + 24])^;
  else
    Exit;
  end;
  Result := True;
end;

// A fixed-base image that had to move is relocated AFTER its load event and
// before its entry point. Until then nothing that reads absolute addresses out
// of its code can be trusted, so the session's routine analysis declines the
// module -- and with it the refusal of a breakpoint on a record that is not
// code, and the copies of a line. Both are worked out when a breakpoint is
// planted, which for such a module is its load event: without a second chance
// they would stay as the load event left them until some unrelated repost.
// The entry point is that second chance, and the first safe moment: the image
// is relocated and none of its code has run. A one-shot there costs one debug
// event per such module and load.
//
// It is also the ONLY sign there is. The header field that identifies such an
// image at its load event (ImageBase <> the address it is mapped at) is never
// rewritten by the loader, so reading the image later does not tell "not yet
// relocated" from "relocated".
procedure TWinDebugger.WatchModuleRelocation(const Name: string; Base: UInt64; LoadedBefore: Boolean);
begin
  var HeaderBase: UInt64;
  var EntryRva: Cardinal;
  if not ReadMappedImageBaseAndEntry(Base, HeaderBase, EntryRva) then
    Exit;
  if HeaderBase = Base then
    Exit;
  // A module that was already there when the session attached finished
  // loading long ago; so did one loaded by a synthetic call that has returned.
  if (FAttached and not FFirstBreak) or LoadedBefore then begin
    DapLog(Format('LoadDll: %s was moved off its base $%x before the debugger saw it: relocated', [Name, HeaderBase]));
    ModuleMapChanged(Base);
    if Assigned(FOnModuleRelocated) then
      try
        FOnModuleRelocated(Base);
      except
        on E: Exception do
          DapLog(Format('OnModuleRelocated host exception for %s: %s: %s', [Name, E.ClassName, E.Message]));
      end;
    Exit;
  end;
  if EntryRva = 0 then begin
    DapLog(Format('LoadDll: %s is not relocated yet and has no entry point to watch', [Name]));
    Exit;
  end;
  var EntryVA := Base + EntryRva;
  if FindOneShotByVA(EntryVA) < 0 then begin
    var BP := Default(TBreakpointRec);
    BP.VA        := EntryVA;
    BP.IsOneShot := True;
    PlantInt3(BP);
    FBreakpoints.Add(BP);
  end;
  FRelocationWatch.AddOrSetValue(EntryVA, Base);
  DapLog(Format('LoadDll: %s is not relocated yet (header base $%x): watching its entry point $%x',
    [Name, HeaderBase, EntryVA]));
end;

procedure TWinDebugger.ModuleReachedItsEntryPoint(EntryVA: UInt64);
begin
  var Base: UInt64;
  if not FRelocationWatch.TryGetValue(EntryVA, Base) then
    Exit;
  FRelocationWatch.Remove(EntryVA);
  DapLog(Format('Module at $%x reached its entry point $%x: relocated', [Base, EntryVA]));
  // Code read between the load event and now was read before the loader
  // rewrote its absolute addresses.
  ModuleMapChanged(Base);
  if not Assigned(FOnModuleRelocated) then
    Exit;
  try
    FOnModuleRelocated(Base);
  except
    on E: Exception do
      DapLog(Format('OnModuleRelocated host exception for $%x: %s: %s', [Base, E.ClassName, E.Message]));
  end;
  // What the host re-posted is planted before the module's first instruction
  // runs, as at a load event.
  DrainBreakpointCommands;
end;

function TWinDebugger.ReadImageSizeOf(Base: UInt64): UInt64;
var
  R: NativeUInt;
begin
  Result := 0;
  if (FProcess = 0) or (Base = 0) then
    Exit;
  var E_lfanew: DWORD := 0;
  if not (ReadProcessMemory(FProcess, Pointer(Base + $3C), @E_lfanew, 4, R) and (R = 4)) then
    Exit;
  var SizeOfImage: DWORD := 0;
  if ReadProcessMemory(FProcess, Pointer(Base + E_lfanew + $50), @SizeOfImage, 4, R) and (R = 4) then
    Result := SizeOfImage;
end;

// Does VA fall inside a module the OS actually told us about?
//
// This used to ask dbghelp (SymGetModuleBase64), and on a WOW64 target that is
// wrong: measured on Hydra2, the kernel32 return address $75925D49 -- a real
// frame, in a module the debugger itself had logged as loaded -- got module
// base 0 from dbghelp and was refused, which truncated the stack at the last
// Delphi frame. dbghelp's module list is whatever its invade sweep and our
// SymLoadModuleEx calls managed to register; OURS is built directly from the
// CREATE_PROCESS / LOAD_DLL debug events, so it is complete by construction.
//
// dbghelp is still consulted last, for the case where a module IS ours but its
// SizeOfImage could not be read, so nothing is lost relative to the old test.
function TWinDebugger.AddressInLoadedModule(VA: UInt64): Boolean;

  function InRange(Base, Size: UInt64): Boolean;
  begin
    Result := (Base <> 0) and (Size <> 0) and (VA >= Base) and (VA < Base + Size);
  end;

begin
  if VA = 0 then
    Exit(False);
  if InRange(FImageBase, FImageSize) then
    Exit(True);
  for var KV in FDllBases do begin
    var Size: UInt64 := 0;
    if FDllSizes.TryGetValue(KV.Key, Size) and InRange(KV.Value, Size) then
      Exit(True);
  end;
  EnsureSymInitialized;
  Result := SymGetModuleBase64(FProcess, VA) <> 0;
end;

function TWinDebugger.CallSiteVerdictAt(VA: UInt64): TCallSiteAnswer;
begin
  Result := csaUndecidable;
end;

// Fills the source/function/entry fields for a code address. Shared by the
// walked stack and the raw sweep so the two cannot drift into disagreeing about
// what an address is called.
//
// AtReturnAddress shifts the lookup back one byte. A RETURN address is the
// instruction AFTER the call, so looking it up directly reports the line
// FOLLOWING the call site -- an `Assert` call reads as the next statement. The
// live PC of frame 0 is not a return address and must not be shifted.
procedure TWinDebugger.SymbolicateAddress(VA: UInt64; AtReturnAddress: Boolean;
  var Frame: TStackFrame);
var
  Loc: TSourceLocation;
begin
  Frame.IP          := VA;
  Frame.SourceFile  := '';
  Frame.SourceLine  := 0;
  Frame.FunctionName := '';
  Frame.FuncEntryVA := 0;
  if FDebugInfo = nil then
    Exit;
  var LookupRva := VAToRva(VA);
  if AtReturnAddress and (LookupRva > 0) then
    Dec(LookupRva);
  if FDebugInfo.RvaToSourceLine(LookupRva, Loc) then begin
    Frame.SourceFile := Loc.SourceFile;
    Frame.SourceLine := Loc.Line;
  end;
  if not FDebugInfo.RvaToFunctionName(LookupRva, Frame.FunctionName) then
    Frame.FunctionName := '';
  var FuncRva: UInt64 := 0;
  if FDebugInfo.RvaToFunctionStart(LookupRva, FuncRva) then
    Frame.FuncEntryVA := RvaToVA(FuncRva);
  if Frame.FunctionName = '' then
    NameFromModuleExports(VA, AtReturnAddress, Frame);
end;

procedure TWinDebugger.NameFromModuleExports(VA: UInt64;
  AtReturnAddress: Boolean; var Frame: TStackFrame);
// No debug-info provider owns this address, which is the normal state of
// affairs for ntdll, kernel32 and any third-party DLL built without debug
// info. Its export directory still says where each exported routine starts, so
// the frame can be named `module!Routine+$offset` instead of being left blank
// for the UI to render as a bare address.
//
// The `!` is deliberate and is not cosmetic: it marks a name that came from an
// export table rather than from debug info. An export tells us where a routine
// STARTS, nothing more -- a static function between two exports is attributed
// to the export before it, so the offset can be large and the name can be the
// wrong routine. A reader has to be able to tell the two kinds of answer apart.
begin
  var Lookup := VA;
  if AtReturnAddress and (Lookup > 0) then
    Dec(Lookup);
  var Name: string;
  var Offset, EntryVA: UInt64;
  if not ExportedSymbolAt(Lookup, Name, Offset, EntryVA) then
    Exit;
  var ModuleName := '';
  var ModBase, ModSize: UInt64;
  if ModuleRangeFor(Lookup, ModBase, ModSize) then
    ModuleName := ModuleNameForBase(ModBase);
  // A Delphi package exports mangled names (`@Vcl@Controls@TControl@Click$qqrv`
  // from dcc32, `_ZN3Vcl8Controls8TControl5ClickEv` from dcc64): shown dotted,
  // as the routine is written.
  var Routine := DelphiExportDisplayName(Name);
  if Offset > 0 then
    Routine := Routine + Format('+$%x', [Offset]);
  var Prefix := '';
  if ModuleName <> '' then
    Prefix := ModuleName + '!';
  Frame.FuncEntryVA := EntryVA;
  case ExportExtentHolds(Lookup, EntryVA, Offset) of
    eeInside:
      Frame.FunctionName := Prefix + Routine;
    eeOutside: begin
      // The address is in a routine of its own that is not exported
      // (`System.Classes.StdWndProc` right behind the exported
      // `TDataModule.WriteHeight` in rtl290.bpl): the export is NOT its name.
      Frame.FuncEntryVA := 0;
      if ModuleName <> '' then
        Frame.FunctionName := Format('%s+$%x (not exported; after %s)', [ModuleName, VA - ModBase, Routine])
      else
        Frame.FunctionName := Format('$%x (not exported; after %s)', [VA, Routine]);
    end;
  else
    // Nothing says where the export ends (x86 has no .pdata): the name is the
    // nearest export before the address, which a routine that is not exported
    // also has. Said, rather than presented as certain.
    Frame.FunctionName := Prefix + Routine + ' (nearest export)';
  end;
end;

function TWinDebugger.ExportExtentHolds(Lookup, EntryVA, Offset: UInt64): TExportExtent;
begin
  if Offset = 0 then
    Exit(eeInside);
  if TargetLayout.PointerSize <> 8 then
    Exit(eeUnknown);
  EnsureSymInitialized;
  var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, Lookup);
  if RF = nil then
    Exit(eeUnknown);
  var ImageBase: UInt64 := SymGetModuleBase64(FProcess, Lookup);
  if ImageBase = 0 then
    Exit(eeUnknown);
  // A routine split in parts has one entry per part, each chained to the one
  // before; the primary starts the routine.
  const UNW_FLAG_CHAININFO = $04;
  const MAX_CHAIN = 8;
  var BeginRva := RF.BeginAddress;
  var UnwindRva := RF.UnwindInfoAddress;
  for var Depth := 1 to MAX_CHAIN do begin
    var Header: array[0..3] of Byte;
    if not ReadProcessMemoryAt(ImageBase + UnwindRva, @Header[0], SizeOf(Header)) then
      Exit(eeUnknown);
    if (Header[0] shr 3) and UNW_FLAG_CHAININFO = 0 then
      Break;
    // The chained entry follows the unwind codes, which are padded to an even count.
    var Chained: TRuntimeFunctionEntry;
    var CodesBytes := UInt64(((Header[2] + 1) and not 1) * 2);
    if not ReadProcessMemoryAt(ImageBase + UnwindRva + 4 + CodesBytes, @Chained, SizeOf(Chained)) then
      Exit(eeUnknown);
    BeginRva  := Chained.BeginAddress;
    UnwindRva := Chained.UnwindInfoAddress;
  end;
  if ImageBase + BeginRva = EntryVA then
    Exit(eeInside);
  Result := eeOutside;
end;

function TWinDebugger.ResymbolicateFrames(
  const Frames: TArray<TStackFrame>): TArray<TStackFrame>;
begin
  SetLength(Result, Length(Frames));
  for var I := 0 to High(Frames) do begin
    Result[I] := Frames[I];
    // Frame 0 of a WALKED stack is the live PC; every other frame, and every
    // raw hit including the first, is a return address. Origin says which.
    SymbolicateAddress(Frames[I].IP,
      {AtReturnAddress=}(I > 0) or (Frames[I].Origin in [foRawProven, foRawUnproven]),
      Result[I]);
  end;
end;

function TWinDebugger.GetRawStackFrames(TID: DWORD;
  MaxItems: Integer): TArray<TStackFrame>;
begin
  SetLength(Result, 0);
  EnsureSymInitialized;
  for var Cand in RawStackCandidates(TID, MaxItems) do begin
    var Frame := Default(TStackFrame);
    // Every candidate IS a return address by construction -- that is what the
    // sweep looked for -- so the call-site shift always applies here.
    SymbolicateAddress(Cand.PC, {AtReturnAddress=}True, Frame);
    // No frame pointer: these are addresses, not frames. Leaving it 0 is what
    // stops anything downstream from trying to read locals off them.
    Frame.FrameRBP := 0;
    if Cand.Proven then
      Frame.Origin := foRawProven
    else
      Frame.Origin := foRawUnproven;
    Result := Result + [Frame];
  end;
end;

// Brute-force sweep of a thread's stack for words that could be return
// addresses -- the "raw" mode a Delphi user knows from JCL / madExcept.
//
// WHY it exists, given that the walker is exact: the exact walk STOPS. On i386
// there is no unwind data, so when the chain runs into a routine built without
// a frame pointer there is nothing left to follow, and the frames BELOW that
// point -- which is where the user's own code usually is -- are simply not
// reported. Truncating is the right answer for a call stack. It is the wrong
// answer to the question "which of my routines is underneath this".
//
// WHAT is different from the JCL version: JCL accepts a word if it points at
// executable memory, which any function pointer, VMT slot or dead frame
// satisfies. Here every candidate is put to the DECODER: `Proven` means the
// instruction ending at that address was decoded and IS a call. For the user's
// own modules a line table supplies the boundary to decode from, so their code
// -- the part they care about -- gets proven answers rather than guesses.
// Foreign code with no line table stays undecidable and is reported as such
// rather than dropped, because dropping it loses the shape of the chain.
//
// WHAT REMAINS UNKNOWABLE: liveness. A return address left behind by a call
// that has already returned still sits in the frame that has been popped, and
// still decodes as call-adjacent. Nothing distinguishes it from a live one
// without the frame chain that is missing by assumption. So this reports where
// return addresses ARE, and callers must present that as a different kind of
// claim from a walked frame.
function TWinDebugger.RawStackCandidates(TID: DWORD;
  MaxItems: Integer): TArray<TRawStackCandidate>;
const
  // A thread stack is 1 MB by default and can be larger; beyond this the sweep
  // stops rather than spend unbounded time. Reported through DapLog when hit,
  // because a silently shortened sweep looks exactly like an exhaustive one.
  MAX_SCAN_BYTES = 4 * 1024 * 1024;
  CHUNK_BYTES    = 64 * 1024;
type
  TModuleRange = record Base, Limit: UInt64; end;
var
  // Module ranges, snapshotted once and kept SORTED. The per-word test runs
  // millions of times over a deep stack, so it must not walk a dictionary: the
  // binary search below is what keeps the sweep from being the slowest thing
  // the debugger does.
  Ranges: TArray<TModuleRange>;
  // Page protection costs a syscall per query, so remember the region that
  // last answered: code sections are large, and consecutive candidates land in
  // the same one almost every time.
  CacheBase, CacheLimit: UInt64;
  CacheExec: Boolean;

  // Insertion keeps Ranges ordered without pulling in a sorter; a process has
  // tens of modules, and this runs once per sweep.
  procedure AddRange(Base, Size: UInt64);
  begin
    if (Base = 0) or (Size = 0) then
      Exit;
    var R: TModuleRange;
    R.Base  := Base;
    R.Limit := Base + Size;
    var At := Length(Ranges);
    SetLength(Ranges, At + 1);
    while (At > 0) and (Ranges[At - 1].Base > R.Base) do begin
      Ranges[At] := Ranges[At - 1];
      Dec(At);
    end;
    Ranges[At] := R;
  end;

  function InAnyModule(VA: UInt64): Boolean;
  begin
    var Lo := 0;
    var Hi := High(Ranges);
    while Lo <= Hi do begin
      var Mid := (Lo + Hi) div 2;
      if VA < Ranges[Mid].Base then
        Hi := Mid - 1
      else if VA >= Ranges[Mid].Limit then
        Lo := Mid + 1
      else
        Exit(True);
    end;
    Result := False;
  end;

  function IsExecutable(VA: UInt64): Boolean;
  begin
    if (CacheLimit > CacheBase) and (VA >= CacheBase) and (VA < CacheLimit) then
      Exit(CacheExec);
    var M := Default(MEMORY_BASIC_INFORMATION);
    if VirtualQueryEx(FProcess, Pointer(VA), M, SizeOf(M)) <> SizeOf(M) then
      Exit(False);
    CacheBase  := UInt64(M.BaseAddress);
    CacheLimit := CacheBase + M.RegionSize;
    var Prot := M.Protect and not (PAGE_GUARD or PAGE_NOCACHE);
    CacheExec  := (M.State = MEM_COMMIT) and
                  ((Prot = PAGE_EXECUTE) or (Prot = PAGE_EXECUTE_READ) or
                   (Prot = PAGE_EXECUTE_READWRITE) or (Prot = PAGE_EXECUTE_WRITECOPY));
    Result := CacheExec;
  end;

  // The stack's extent, taken from the target's own memory map rather than
  // assumed: one reserved allocation, of which the committed part is the live
  // stack. Walking regions upward while the allocation base holds finds the top
  // exactly, and needs no TEB -- whose 32-bit copy is awkward to reach from a
  // 64-bit debugger.
  function StackExtent(SP, PtrSize: UInt64; out Lo, Hi: UInt64): Boolean;
  begin
    Lo := SP - (SP mod PtrSize);
    Hi := 0;
    var Mbi := Default(MEMORY_BASIC_INFORMATION);
    if VirtualQueryEx(FProcess, Pointer(Lo), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
      Exit(False);
    var StackAlloc := UInt64(Mbi.AllocationBase);
    Hi := UInt64(Mbi.BaseAddress) + Mbi.RegionSize;
    for var Step := 1 to 4096 do begin
      if VirtualQueryEx(FProcess, Pointer(Hi), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
        Break;
      if UInt64(Mbi.AllocationBase) <> StackAlloc then
        Break;
      Hi := UInt64(Mbi.BaseAddress) + Mbi.RegionSize;
    end;
    Result := Hi > Lo;
  end;

begin
  SetLength(Result, 0);
  SetLength(Ranges, 0);
  CacheBase  := 0;
  CacheLimit := 0;
  CacheExec  := False;
  if FProcess = 0 then
    Exit;
  var TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  var Ctx: TContext;
  var SeedPc, SeedSp, SeedFp: UInt64;
  if not FillStackWalkContext(TH, Ctx, SeedPc, SeedSp, SeedFp) then
    Exit;
  if SeedSp = 0 then
    Exit;

  var PtrSize := UInt64(TargetLayout.PointerSize);
  var ScanLo, ScanHi: UInt64;
  if not StackExtent(SeedSp, PtrSize, ScanLo, ScanHi) then
    Exit;
  if ScanHi - ScanLo > MAX_SCAN_BYTES then begin
    DapLog(Format('RawStackCandidates(TID=%d): stack $%x..$%x is %d bytes; ' +
      'sweeping the first %d only',
      [TID, ScanLo, ScanHi, ScanHi - ScanLo, MAX_SCAN_BYTES]));
    ScanHi := ScanLo + MAX_SCAN_BYTES;
  end;

  AddRange(FImageBase, FImageSize);
  for var KV in FDllBases do begin
    var Size: UInt64 := 0;
    if FDllSizes.TryGetValue(KV.Key, Size) then
      AddRange(KV.Value, Size);
  end;
  if Length(Ranges) = 0 then
    Exit;

  // A sweep reads megabytes and decodes thousands of candidates. Saying how
  // long it took and how much it looked at is what turns "the UI paused" into a
  // number, and this is the one operation in the engine whose cost scales with
  // the debuggee's stack rather than with anything the user did.
  var StartedAt := GetTickCount64;
  var Buf: TBytes;
  SetLength(Buf, CHUNK_BYTES);
  var At := ScanLo;
  while At < ScanHi do begin
    var Want := ScanHi - At;
    if Want > CHUNK_BYTES then
      Want := CHUNK_BYTES;
    // A read that fails is a hole in the committed stack, not the end of it:
    // skip the chunk and carry on rather than truncate the sweep.
    if not ReadProcessMemoryAt(At, @Buf[0], Want) then begin
      Inc(At, CHUNK_BYTES);
      Continue;
    end;
    var Slot: UInt64 := 0;
    while Slot + PtrSize <= Want do begin
      var VA: UInt64;
      if PtrSize = 4 then
        VA := PUInt32(@Buf[Slot])^
      else
        VA := PUInt64(@Buf[Slot])^;
      if (VA >= 65536) and InAnyModule(VA) and IsExecutable(VA) then begin
        var Verdict := CallSiteVerdictAt(VA);
        // csaNo is the only rejection. csaUndecidable is kept and reported as
        // unproven: dropping it would lose every frame in code with no line
        // table, which is most of the chain this mode exists to see through.
        if Verdict <> csaNo then begin
          var Cand: TRawStackCandidate;
          Cand.StackAddr := At + Slot;
          Cand.PC        := VA;
          Cand.Proven    := Verdict = csaYes;
          Result := Result + [Cand];
          if (MaxItems > 0) and (Length(Result) >= MaxItems) then begin
            DapLog(Format('RawStackCandidates(TID=%d): stopped at the %d-item ' +
              'cap after %d ms', [TID, MaxItems, GetTickCount64 - StartedAt]));
            Exit;
          end;
        end;
      end;
      Inc(Slot, PtrSize);
    end;
    Inc(At, Want);
  end;
  DapLog(Format('RawStackCandidates(TID=%d): swept $%x..$%x (%d KB), %d hit(s), %d ms',
    [TID, ScanLo, ScanHi, (ScanHi - ScanLo) div 1024, Length(Result),
     GetTickCount64 - StartedAt]));
end;

function TWinDebugger.IsPlausibleReturnAddress(VA: UInt64): Boolean;
begin
  if VA = 0 then
    Exit(False);
  if not AddressInLoadedModule(VA) then
    Exit(False);
  Result := AddressIsExecutable(VA);
end;

// Returns the RIP that the current frame will return to, by unwinding one
// frame with StackWalk64. This honours the function's prologue (saved
// registers, frame size from .pdata) and is correct anywhere inside the
// callee, unlike a naive read of [RSP] which only works at function entry
// before the prologue moves RSP.
function TWinDebugger.CallerReturnAddress(TID: DWORD): UInt64;
var
  TH:  THandle;
  Ctx: TContext;
  SF:  TDbgStackFrame64;
begin
  Result := 0;
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  var SeedPc, SeedSp, SeedFp: UInt64;
  if not FillStackWalkContext(TH, Ctx, SeedPc, SeedSp, SeedFp) then
    Exit;
  EnsureSymInitialized;

  SF := Default(TDbgStackFrame64);
  SF.AddrPC.Offset    := SeedPc;
  SF.AddrPC.Mode      := AddrModeFlat;
  SF.AddrFrame.Offset := SeedFp;
  SF.AddrFrame.Mode   := AddrModeFlat;
  SF.AddrStack.Offset := SeedSp;
  SF.AddrStack.Mode   := AddrModeFlat;

  BeginStackWalkReads;
  try
    // Consume the current frame.
    if not StackWalk64(StackWalkMachineType, FProcess, TH, SF, @Ctx,
        @StackWalkReadMemory, @SymFunctionTableAccess64, @SymGetModuleBase64, nil) then
      Exit;
    // Caller frame: AddrPC.Offset is the RIP we'll return to.
    if not StackWalk64(StackWalkMachineType, FProcess, TH, SF, @Ctx,
        @StackWalkReadMemory, @SymFunctionTableAccess64, @SymGetModuleBase64, nil) then
      Exit;
    Result := SF.AddrPC.Offset;
  finally
    EndStackWalkReads;
  end;
end;

procedure TWinDebugger.ApplyAllBreakpoints;
begin
  RebindSourceBreakpointsOfTheStartup;
  for var I := 0 to FBreakpoints.Count - 1 do begin
    if FBreakpoints[I].IsPlanted then
      Continue;
    var BP := FBreakpoints[I];
    // Recompute VA now that FImageBase is guaranteed to be set
    if BP.Rva > 0 then
      BP.VA := RvaToVA(BP.Rva);
    PlantInt3(BP);
    FBreakpoints[I] := BP;
  end;
  // The breakpoints registered before the process existed could not be given
  // their copies then: those come from the analysis of the live image.
  var Registered := FBreakpoints.Count;
  for var I := 0 to Registered - 1 do
    AddCopiesOfSourceBreakpoint(FBreakpoints[I]);
end;

procedure TWinDebugger.ClearBreakpointsByFile(const SourceFile: string);
var
  Upper: string;
  I: Integer;
begin
  Upper := UpperCase(ExtractFileName(SourceFile));
  I := 0;
  while I < FBreakpoints.Count do begin
    if UpperCase(ExtractFileName(FBreakpoints[I].SourceFile)) = Upper then
      DeleteBreakpointRecord(I)
    else
      Inc(I);
  end;
end;

// A breakpoint on a routine's `begin` line resolves to the routine's ENTRY
// address, where the prologue has not yet spilled Self or any by-register
// parameter. Every local read there returns the CALLER's frame bytes -- typed
// correctly, flagged as nothing. Reported from the field: a breakpoint on the
// `begin` of a constructor showed `Self` as an unrelated class and an
// uninitialised local as a plausible-looking number.
//
// Move such a breakpoint to the first address inside the routine whose line
// record differs from the entry's. That is the same boundary
// FunctionBodyStartVA derives for the step-into pivot, but taken from the line
// table alone: this runs before the image base is known and, on a 32-bit target,
// there is no `.pdata` for that function to consult at all.
//
// A routine whose body shares the entry's line record (one-liner, or a
// frameless `asm` body) has no such address. Then the entry IS the answer and
// the RVA is returned unchanged, rather than guessing past the prologue.
//
// Nor is there anything to move past when the record at the entry is the
// routine's FIRST STATEMENT. A routine without a preamble -- x86: no locals and
// no stack parameters; x64: a leaf without parameters -- has no record for its
// `begin` (the compiler gives that line one only for code compiled for it), and
// its first statement starts at the entry. Taken for the `begin`, a breakpoint
// on that statement stopped on the second one, and a step into the routine ran
// on past it (EntryRecordKind). When the code cannot be read yet (a breakpoint
// registered before the process has an image), the entry is taken for a
// `begin` as before, and RebindSourceBreakpointsOfTheStartup decides again.
function TWinDebugger.BreakpointBodyRva(Rva: UInt64): UInt64;
const
  PREAMBLE_SCAN_LIMIT = 4096;
var
  EntryLoc: TSourceLocation;
begin
  Result := Rva;
  var FuncStart: UInt64;
  if not FDebugInfo.RvaToFunctionStart(Rva, FuncStart) then
    Exit;
  // Already on a statement: the user picked a real line, leave it alone.
  if Rva <> FuncStart then
    Exit;
  if EntryRecordKind(FuncStart) = erkStatement then
    Exit;
  if not FDebugInfo.RvaToSourceLine(Rva, EntryLoc) then
    Exit;
  for var Scan := Rva + 1 to Rva + PREAMBLE_SCAN_LIMIT do begin
    var ScanFuncStart: UInt64;
    if not FDebugInfo.RvaToFunctionStart(Scan, ScanFuncStart) or
       (ScanFuncStart <> FuncStart) then
      Exit;   // ran out of the routine without finding a new line record
    var Loc: TSourceLocation;
    if not FDebugInfo.RvaToSourceLine(Scan, Loc) then
      Continue;
    if (Loc.Line <> EntryLoc.Line) or
       not SameText(Loc.SourceFile, EntryLoc.SourceFile) then
      Exit(Scan);
  end;
end;

// The line table alone cannot tell a `begin` record from a first statement:
// both start at the entry and are followed by the next line. The code can. A
// `begin` has a record only when code was compiled for it -- the frame, the
// saved registers, the spilled parameters, the initialised locals, the
// implicit try of managed locals -- and that code starts with a push, a stack
// adjustment, a home-slot spill (x64 leaf) or a constructor's flag test
// (X86Decode.StartsWithPreambleInstruction). Measured against the source of
// every routine of the fixtures and of a 500 MB application, both bitnesses
// (DevTools\RoutineEntryProbe; docs/DAP_DEBUGGER_ARCHITECTURE.md, "The record
// at a routine's entry"). Not from the routine's frame: an x64 leaf with
// parameters has no frame and a `begin` record (the spills), and a frameless
// routine whose body starts with a loop has a `begin` record holding the jump
// to the loop's test, which is no preamble and is reported as a statement --
// stopping there, at the entry, is what the old rule's run to the loop's body
// could miss.
//
// Read through the overlay: a breakpoint or a probe at the entry shows the
// program's byte.
function TWinDebugger.EntryRecordKind(FuncStartRva: UInt64): TEntryRecordKind;
begin
  if (FProcess = 0) or (FImageBase = 0) then
    Exit(erkUnknown);
  var Bytes: array[0..15] of Byte;
  FillChar(Bytes, SizeOf(Bytes), 0);
  var Got := Integer(ReadCodeMemoryAt(RvaToVA(FuncStartRva), @Bytes[0], SizeOf(Bytes)));
  if Got <= 0 then
    Exit(erkUnknown);
  if StartsWithPreambleInstruction(Bytes, Got, TargetLayout.PointerSize = 8) then
    Exit(erkPreamble);
  Result := erkStatement;
end;

// A source breakpoint registered before the startup break was bound with the
// entry rule blind (no image to read: the session posts its breakpoints before
// the process reports its image). Its address is decided again here, from its
// line record, before anything is planted; a record that now lands where
// another record of the same line already is goes, as DoSetBreakpoints would
// not have added it.
procedure TWinDebugger.RebindSourceBreakpointsOfTheStartup;
begin
  var I := 0;
  while I < FBreakpoints.Count do begin
    var BP := FBreakpoints[I];
    if (BP.LineRva = 0) or BP.IsPlanted or BP.IsOneShot or (BP.Kind <> bkSource) then begin
      Inc(I);
      Continue;
    end;
    BP.Rva     := BreakpointBodyRva(BP.LineRva);
    BP.VA      := RvaToVA(BP.Rva);
    BP.LineRva := 0;
    FBreakpoints[I] := BP;
    if SourceRecordExistsBefore(I, BP) then
      FBreakpoints.Delete(I)
    else
      Inc(I);
  end;
end;

function TWinDebugger.SourceRecordExistsBefore(Index: Integer; const BP: TBreakpointRec): Boolean;
begin
  for var J := 0 to Index - 1 do begin
    var Other := FBreakpoints[J];
    if (Other.VA = BP.VA) and (not Other.IsOneShot) and (Other.Kind = bkSource) and
       (Other.SourceLine = BP.SourceLine) and SameText(Other.SourceFile, BP.SourceFile) then
      Exit(True);
  end;
  Result := False;
end;

procedure TWinDebugger.DoSetBreakpoints(const Spec: TBpSpec);

  function NthOrEmpty(const Arr: TArray<string>; Idx: Integer): string;
  begin
    if (Idx >= 0) and (Idx < Length(Arr)) then Result := Arr[Idx] else Result := '';
  end;

begin
  ClearBreakpointsByFile(Spec.SourceFile);
  for var I := 0 to High(Spec.Lines) do begin
    var Line := Spec.Lines[I];
    // Plant at EVERY address this (file, line) resolves to, not just the first
    // provider's. Line keys are basename-based, so in a multi-module target two
    // files sharing a basename -- or one unit linked into both the host exe and a
    // package -- both answer; taking the first hit bound the breakpoint to the
    // WRONG module's copy while still reporting it verified, so it either never
    // fired or stopped in the other file while the UI highlighted the user's.
    for var Candidate in FDebugInfo.SourceLineToRvaCandidates(Spec.SourceFile, Line) do begin
      var Rva := BreakpointBodyRva(Candidate);
      // One line, one record per address: a second one would count every hit
      // twice and log every logpoint twice. The line can reach an address
      // twice in two ways. Two providers name different records that the move
      // above brings together; or a second provider names the very record
      // that was just registered as a COPY of the first one's (a MAP that
      // answers with the funclet where TD32 answers with the inline block).
      // The records of the file were cleared above, so one found here was
      // registered for this line a moment ago.
      if SourceRecordExists(ExtractFileName(Spec.SourceFile), Line, RvaToVA(Rva)) then
        Continue;
      var BP := Default(TBreakpointRec);
      BP.Rva          := Rva;
      BP.VA           := RvaToVA(Rva);  // may be wrong if FImageBase not yet known
      BP.OrigByte     := 0;
      BP.SourceFile   := ExtractFileName(Spec.SourceFile);
      BP.SourceLine   := Line;
      BP.IsOneShot    := False;
      BP.IsPlanted    := False;
      BP.Condition    := NthOrEmpty(Spec.Conditions,    I);
      BP.HitCondition := NthOrEmpty(Spec.HitConditions, I);
      BP.LogMessage   := NthOrEmpty(Spec.LogMessages,   I);
      BP.HitCount     := 0;
      BP.Kind         := bkSource;
      BP.ModuleName   := '';
      // Before the startup break, ApplyAllBreakpoints will plant it (after
      // FImageBase is set), so we just register the spec here -- and the
      // line's own address, from which the entry rule decides again then.
      if not FFirstBreak then
        BP.LineRva := Candidate;
      // After startup, FImageBase is known and VA is correct -- plant immediately.
      if FFirstBreak then
        PlantInt3(BP);
      FBreakpoints.Add(BP);
      // The line's code emitted a second time in the same routine (x64: the
      // funclet of a `finally`). Before the startup break the analysis has no
      // image to read; ApplyAllBreakpoints adds the copies then.
      if FFirstBreak then
        AddCopiesOfSourceBreakpoint(BP);
    end;
  end;
end;

function TWinDebugger.SourceBreakpointAddresses(const SourceFile: string;
  Line: Integer): TArray<UInt64>;

  procedure Add(VA: UInt64);
  begin
    for var Existing in Result do
      if Existing = VA then
        Exit;
    Result := Result + [VA];
  end;

begin
  Result := nil;
  if FImageBase = 0 then
    Exit;
  for var Candidate in FDebugInfo.SourceLineToRvaCandidates(SourceFile, Line) do begin
    var VA := RvaToVA(BreakpointBodyRva(Candidate));
    Add(VA);
    for var CopyVA in PlantCopiesOf(VA) do
      Add(CopyVA);
  end;
end;

procedure TWinDebugger.SetSourcePlantAdvice(const Judge: TOnJudgePlant;
  const Copies: TOnPlantCopies; const Relocated: TOnModuleRelocated);
begin
  FOnJudgePlant      := Judge;
  FOnPlantCopies     := Copies;
  FOnModuleRelocated := Relocated;
end;

procedure TWinDebugger.ClearAddressBreakpointsByModule(const ModuleName: string);
var
  I: Integer;
begin
  I := 0;
  while I < FBreakpoints.Count do begin
    if (FBreakpoints[I].Kind = bkAddress) and
       SameText(FBreakpoints[I].ModuleName, ModuleName) then
      DeleteBreakpointRecord(I)
    else
      Inc(I);
  end;
end;

// Counterpart of DoSetBreakpoints for address breakpoints. Identity is
// (ModuleName), not SourceFile -- a repost REPLACES every address breakpoint
// previously registered for this module, mirroring ClearBreakpointsByFile.
//
// Unlike a source breakpoint, an address breakpoint is NEVER registered
// unresolved: the caller (TDebugSession.SetAddressBreakpoint) only ever
// attributes an address to a module that is ALREADY loaded, so by the time a
// spec reaches here the module's live base is knowable NOW or the spec is
// stale (the module has since unloaded) -- either way there is no "wait for
// FImageBase" case like DoSetBreakpoints has for the pre-startup exe. A
// module that cannot be resolved (unloaded, or never loaded under this
// name) means the whole spec is dropped after the clear: nothing is
// planted, and no half-resolved placeholder is kept in FBreakpoints
// (docs/DISASSEMBLY_PLAN.md, "Address breakpoints" -- "do NOT plant").
procedure TWinDebugger.DoSetAddressBreakpoints(const Spec: TAddrBpSpec);

  function NthOrEmpty(const Arr: TArray<string>; Idx: Integer): string;
  begin
    if (Idx >= 0) and (Idx < Length(Arr)) then Result := Arr[Idx] else Result := '';
  end;

  function TryResolveModuleBase(out ModBase: UInt64): Boolean;
  begin
    if Spec.ModuleName = '' then begin
      ModBase := FImageBase;
      Result  := FImageBase <> 0;
    end else
      Result := FDllBases.TryGetValue(LowerCase(Spec.ModuleName), ModBase);
  end;

begin
  ClearAddressBreakpointsByModule(Spec.ModuleName);
  var ModBase: UInt64;
  if not TryResolveModuleBase(ModBase) then
    Exit;
  for var I := 0 to High(Spec.Rvas) do begin
    var BP := Default(TBreakpointRec);
    BP.Rva          := Spec.Rvas[I];
    BP.VA           := ModBase + Spec.Rvas[I];
    BP.OrigByte     := 0;
    BP.SourceFile   := '';
    BP.SourceLine   := 0;
    BP.IsOneShot    := False;
    BP.IsPlanted    := False;
    BP.Condition    := NthOrEmpty(Spec.Conditions,    I);
    BP.HitCondition := NthOrEmpty(Spec.HitConditions, I);
    BP.LogMessage   := NthOrEmpty(Spec.LogMessages,   I);
    BP.HitCount     := 0;
    BP.Kind         := bkAddress;
    BP.ModuleName   := Spec.ModuleName;
    PlantInt3(BP);
    FBreakpoints.Add(BP);
  end;
end;

procedure TWinDebugger.PostCommand(const Cmd: TCommand);
begin
  EnterCriticalSection(FQueueLock);
  try
    FCommandQueue.Enqueue(Cmd);
  finally
    LeaveCriticalSection(FQueueLock);
  end;
end;

procedure TWinDebugger.DrainBreakpointCommands;
// Processes ONLY ckSetBreakpoints commands currently queued, planting
// their int3 bytes synchronously. Other command kinds (continue / step)
// are preserved in order. Called from the LOAD_DLL handler so a
// breakpoint that resolves into a freshly-loaded module is physically
// planted BEFORE the debuggee resumes -- otherwise the module's
// initialization code (e.g. a BPL unit's `initialization` section) can
// run past the breakpoint location before the int3 is written, and the
// BP is silently missed. This race surfaced with a second runtime-loaded
// BPL whose init ran immediately on LoadPackage.
var
  Pending: TArray<TCommand>;
begin
  EnterCriticalSection(FQueueLock);
  try
    SetLength(Pending, 0);
    while FCommandQueue.Count > 0 do
      Pending := Pending + [FCommandQueue.Dequeue];
    // Plant breakpoints now; re-enqueue everything else in original order.
    for var C in Pending do
      if C.Kind = ckSetBreakpoints then
        DoSetBreakpoints(C.BpSpec)
      else if C.Kind = ckSetAddressBreakpoints then
        DoSetAddressBreakpoints(C.AddrBpSpec)
      else
        FCommandQueue.Enqueue(C);
  finally
    LeaveCriticalSection(FQueueLock);
  end;
end;

procedure TWinDebugger.DoDataBreakpointCommand(const Spec: TDataBpArmSpec);
begin
  if Spec.Clear then begin
    FLastDataBpOk     := ClearDataWatchpoint(Spec.Slot);
    FLastDataBpSlot    := Spec.Slot;
    FLastDataBpReason := '';
    if not FLastDataBpOk then
      FLastDataBpReason := Format('slot %d is not in use', [Spec.Slot]);
  end else
    FLastDataBpOk := SetDataWatchpoint(Spec.Address, Spec.SizeBytes, Spec.WriteOnly,
      Spec.OwnerDescription, FLastDataBpSlot, FLastDataBpReason);
end;

function TWinDebugger.DrainDataBreakpointCommand(out Slot: Integer;
  out RefusalReason: string): Boolean;
// Mirrors DrainBreakpointCommands: dequeue everything, execute the queued
// ckSetDataBreakpoints command(s) synchronously (there is only ever one --
// ApplyDataBreakpointCommand posts and drains in the same call), re-enqueue
// every other kind untouched and in order.
var
  Pending: TArray<TCommand>;
begin
  Result := False;
  Slot   := -1;
  RefusalReason := '';
  EnterCriticalSection(FQueueLock);
  try
    SetLength(Pending, 0);
    while FCommandQueue.Count > 0 do
      Pending := Pending + [FCommandQueue.Dequeue];
    for var C in Pending do
      if C.Kind = ckSetDataBreakpoints then begin
        DoDataBreakpointCommand(C.DataBpSpec);
        Slot          := FLastDataBpSlot;
        RefusalReason := FLastDataBpReason;
        Result        := FLastDataBpOk;
      end else
        FCommandQueue.Enqueue(C);
  finally
    LeaveCriticalSection(FQueueLock);
  end;
end;

function TWinDebugger.ApplyDataBreakpointCommand(const Spec: TDataBpArmSpec;
  out Slot: Integer; out RefusalReason: string): Boolean;
var
  Cmd: TCommand;
begin
  Cmd := Default(TCommand);
  Cmd.Kind       := ckSetDataBreakpoints;
  Cmd.DataBpSpec := Spec;
  PostCommand(Cmd);
  Result := DrainDataBreakpointCommand(Slot, RefusalReason);
end;

// One command of the queue. False: the turn ends here, and what is still queued
// is read on the next one.
function TWinDebugger.ExecuteCommand(const Cmd: TCommand): Boolean;
begin
  Result := True;
  case Cmd.Kind of
    ckSetBreakpoints:
      DoSetBreakpoints(Cmd.BpSpec);
    ckSetAddressBreakpoints:
      DoSetAddressBreakpoints(Cmd.AddrBpSpec);
    ckSetDataBreakpoints:
      // Reached only if a caller posts without draining immediately
      // (ApplyDataBreakpointCommand always drains in the same call); kept so
      // an un-drained command is still applied rather than silently dropped.
      DoDataBreakpointCommand(Cmd.DataBpSpec);
    ckContinue:
      if (FProcess <> 0) and FIsStopped then begin
        var ContStatus := FPendingContinueStatus;
        FIsStopped             := False;
        FPendingContinueStatus := DBG_CONTINUE;
        FLastStepNote          := '';
        UnpatchBpAtRip(0, ContStatus);
        ReleasePendingEvent(ContStatus);
      end;
    ckStepToHandler:
      if FIsStopped then
        DoStepToHandler(Cmd);
    ckStepInto: begin
      if (not FIsStopped) or CommandWaitsForSymbols(Cmd) then
        Exit(True);
      // Step the DAP-selected thread (0 = the currently-stopped one) and freeze
      // the rest so only it advances.
      var StepTid := Cmd.ThreadId;
      if StepTid = 0 then
        StepTid := FStoppedTid;
      // CONSUMED, not overwritten. A stop on an undelivered exception has this
      // set to DBG_EXCEPTION_NOT_HANDLED, and forcing DBG_CONTINUE here
      // SWALLOWS the exception and re-executes the faulting instruction, which
      // raises it again -- the reported "step at an exception stop loops
      // forever". Such a stop is routed to ckStepToHandler before it ever gets
      // here; this keeps the invariant true for any path that does not.
      var ContStatus := FPendingContinueStatus;
      FIsStopped             := False;
      FPendingContinueStatus := DBG_CONTINUE;
      FLastStepNote          := '';
      UnpatchBpAtRip(StepTid, ContStatus);
      FStepMode        := smInto;
      FStepSafetyCount := 0;
      FStepMinSP       := 0;
      var FromRva      := VAToRva(CurrentRIP(StepTid));
      FStepHasFromLoc  := FDebugInfo.RvaToSourceLine(FromRva, FStepFromLoc);
      SetTrapFlag(StepTid, True);
      FreezeThreadsForStep(StepTid);
      ReleasePendingEvent(ContStatus);
    end;
    ckStepOver: begin
      if (not FIsStopped) or CommandWaitsForSymbols(Cmd) then
        Exit(True);
      // Step the DAP-selected thread (0 = the currently-stopped one) and freeze
      // the rest so only it advances -- also makes the run-to-return / raise-arm
      // machinery below race-free (no other thread can trip a transient step BP).
      var StepTid := Cmd.ThreadId;
      if StepTid = 0 then
        StepTid := FStoppedTid;
      // Consumed, not overwritten -- see ckStepInto.
      var ContStatus := FPendingContinueStatus;
      FIsStopped             := False;
      FPendingContinueStatus := DBG_CONTINUE;
      FLastStepNote          := '';
      UnpatchBpAtRip(StepTid, ContStatus);
      FreezeThreadsForStep(StepTid);
      var RIP := CurrentRIP(StepTid);
      var Rva := VAToRva(RIP);
      var Loc: TSourceLocation;

      // Detect import thunk: FF 25 xx xx xx xx = JMP QWORD PTR [RIP+off].
      // Delphi emits this stub for every `external` declaration.
      // Stepping over it must use the caller's return address (like step-out),
      // not the "next line in same file" heuristic, which would plant the BP
      // at an unrelated function in the same unit.
      // Read as CODE: a breakpoint or a probe on the thunk's first byte must
      // not make it look like something else.
      var Thunk: array[0..1] of Byte;
      var IsImportThunk := ReadCodeExact(RIP, @Thunk[0], SizeOf(Thunk)) and
                           (Thunk[0] = $FF) and (Thunk[1] = $25);

      if not IsImportThunk and FDebugInfo.RvaToSourceLine(Rva, Loc) then begin
        // Range-based step-over: single-step within the current function's
        // RVA range. When a CALL leaves the function (or recurses into it),
        // run full-speed to the return address and resume single-stepping;
        // otherwise stop at the first source line different from this one, or
        // in the caller when the function returns. This follows whichever
        // branch is actually taken (so a not-taken `if X = nil then raise`
        // can no longer let execution run free) and -- unlike the old RSP
        // recursion guard -- works when stepping from a function's `begin`,
        // because membership is decided by RVA range, not RSP magnitude.
        var FuncStart: UInt64;
        if FDebugInfo.RvaToFunctionStart(Rva, FuncStart) then begin
          ClearStepBps;
          FStepMode        := smOver;
          FStepOverVA      := 0;
          FStepFuncStart   := FuncStart;
          FStepFromLoc     := Loc;
          FStepHasFromLoc  := True;
          FStepResumeVA    := 0;
          FStepResumeSP    := 0;
          FStepRaiseArmed  := False;
          FStepPrevSP      := CurrentRSP(StepTid);
          FStepSafetyCount := 0;
          FStepMinSP       := 0;
          SetTrapFlag(StepTid, True);
          ReleasePendingEvent(ContStatus);
          Exit(False);
        end;
      end;

      // Import thunk or no function range found: use return address (same as
      // step-out) -- and validate it the same way. A non-zero test is not
      // enough: an unwind that fails on a 32-bit host returns a wide or
      // stack-resident value, and patching an INT3 there corrupts an unrelated
      // byte and leaves the step with nothing to stop it.
      var RetAddr := CallerReturnAddress(StepTid);
      if IsPlausibleReturnAddress(RetAddr) then begin
        FStepMode   := smOver;
        FStepOverVA := RetAddr;
        FStepMinSP  := 0;
        if FindBreakpointByVA(RetAddr) < 0 then begin
          var BP := Default(TBreakpointRec);
          BP.VA        := RetAddr;
          BP.IsOneShot := True;
          PlantInt3(BP);
          FBreakpoints.Add(BP);
        end;
        ReleasePendingEvent(ContStatus);
        Exit(False);
      end;

      // Last resort: single-step
      FStepMode  := smInto;
      FStepMinSP := 0;
      SetTrapFlag(StepTid, True);
      ReleasePendingEvent(ContStatus);
    end;
    ckStepInstruction:
      // Already decided (and already refused, if it had to be) on the
      // requesting thread -- see TInstrStepPlan. Nothing here may decide
      // anything: the resume has to happen on THIS thread, and the refusal
      // had to happen on the other one.
      if FIsStopped then
        DoStepInstruction(Cmd);
    ckStepOut: begin
      // Find the caller's resume RIP via StackWalk64 (uses .pdata unwind
      // info), then plant a one-shot INT3 there. Reading [RSP] directly
      // only works at function entry, before the prologue moves RSP.
      if not FIsStopped then
        Exit(True);
      // Step the DAP-selected thread (0 = the currently-stopped one) and freeze
      // the rest so only it advances.
      var StepTid := Cmd.ThreadId;
      if StepTid = 0 then
        StepTid := FStoppedTid;
      // Consumed, not overwritten -- see ckStepInto.
      var ContStatus := FPendingContinueStatus;
      FIsStopped             := False;
      FPendingContinueStatus := DBG_CONTINUE;
      FLastStepNote          := '';
      UnpatchBpAtRip(StepTid, ContStatus);
      FreezeThreadsForStep(StepTid);
      var RetAddr := CallerReturnAddress(StepTid);
      // Without unwind info StackWalk64 falls back to the AMD64 leaf convention
      // and returns whatever [RSP] happened to hold -- an uninitialised local
      // just past a Delphi prologue. Planting an INT3 on that would overwrite a
      // byte of unrelated data, so only an address inside executable code of a
      // known module is accepted as a caller.
      if IsPlausibleReturnAddress(RetAddr) then begin
        FStepMode   := smOut;
        FStepOverVA := RetAddr;
        FStepMinSP  := 0;
        if FindBreakpointByVA(RetAddr) < 0 then begin
          var BP := Default(TBreakpointRec);
          BP.VA         := RetAddr;
          BP.OrigByte   := 0;
          BP.SourceFile := '';
          BP.SourceLine := 0;
          BP.IsOneShot  := True;
          BP.IsPlanted  := False;
          PlantInt3(BP);
          FBreakpoints.Add(BP);
        end;
        ReleasePendingEvent(ContStatus);
        Exit(False);
      end;
      // Fallback: single-step out of the frame. Better than nothing when unwind
      // info is missing (e.g. JITted or hand-written code), but it must not
      // masquerade as a completed step-out: seed the from-location (else the
      // very first trap already satisfies the new-line test a few bytes into the
      // SAME function) and require the stop to reach a strictly higher RSP,
      // i.e. the frame really was left.
      FStepMode        := smInto;
      FStepSafetyCount := 0;
      FStepMinSP       := CurrentRSP(StepTid);
      var FromRva      := VAToRva(CurrentRIP(StepTid));
      FStepHasFromLoc  := FDebugInfo.RvaToSourceLine(FromRva, FStepFromLoc);
      SetTrapFlag(StepTid, True);
      ReleasePendingEvent(ContStatus);
    end;
    ckPause:
      if FSymbolWait.Active then
        PauseTheSymbolWait
      else if (FProcess <> 0) and not FIsStopped then begin
        FPauseRequested := True;
        // A pause gives up the step's isolation: the break-in has to run, and
        // whatever the stepped thread is waiting for has to be allowed to
        // happen. DebugBreakProcess raises the break on a thread it creates
        // inside the target, which HandleCreateThread must not suspend either.
        if FStepFreezeActive then
          DapLog('ckPause: releasing the step isolation for the break-in');
        ResumeStepFrozenThreads('pause requested');
        // The same for a hold: the break-in runs, and an owner whose one
        // instruction waits on a held thread is released by it.
        ReleaseRearmHold('pause requested');
        DebugBreakProcess(FProcess);
        DapLog('ckPause: DebugBreakProcess called');
      end;
  end;
end;

procedure TWinDebugger.ProcessCommandQueue;
const
  // The commands that end a stop: the debuggee runs again after each.
  RESUMING_COMMANDS = [ckContinue, ckStepInto, ckStepOver, ckStepOut,
    ckStepInstruction, ckStepToHandler];
var
  Cmd: TCommand;
begin
  repeat
    EnterCriticalSection(FQueueLock);
    try
      if FCommandQueue.Count = 0 then
        Exit;
      Cmd := FCommandQueue.Dequeue;
    finally
      LeaveCriticalSection(FQueueLock);
    end;

    // A step that waits for symbols is a step in flight, and a resume asked for
    // during one is dropped, as it is while the program runs.
    if FSymbolWait.Active and (Cmd.Kind in RESUMING_COMMANDS) then begin
      DapLog('A resume command came while a step waits for symbols: ignored');
      Continue;
    end;

    // Released while the stop still holds, so the release calls can be made;
    // the values were displayed and expanded until now.
    if (Cmd.Kind in RESUMING_COMMANDS) and FIsStopped then
      ReleaseSyntheticCallLeftovers;

    if not ExecuteCommand(Cmd) then
      Exit;
  until False;
end;

function TWinDebugger.ResumeTid: DWORD;
begin
  if FStopEventTid <> 0 then
    Result := FStopEventTid
  else
    Result := FStoppedTid;
end;

procedure TWinDebugger.ReleasePendingEvent(Status: DWORD);
begin
  ContinueEvent(FProcessId, ResumeTid, Status);
  FStopEventTid := 0;
end;

{ ---------------------------------------------------------------------------
  The event in hand (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Main loop", "A
  handler that raises").

  Between WaitForDebugEvent and ContinueDebugEvent the whole debuggee is
  suspended. A handler that raised in between used to leave it so for ever:
  the front end's loop survives (TDebugSession.PumpGuarded) but nothing
  continued the event. Every continue of the engine goes through ContinueEvent,
  so the loop knows whether the event it read is still outstanding, and
  ProcessOneEvent continues it when its handler -- or the command that was
  resuming a stop -- raised first. The exception still reaches the caller.

  Not continued: an event that was continued already (the exception came
  later), and the event of a REPORTED stop (FIsStopped), which is held on
  purpose until a resume command releases it. The stop is still a stop when
  only its notification raised; an exception stop gets the "not handled" its
  handler sets after the notification. A resume command that raised after it
  had cleared FIsStopped and before it released the event leaves the event
  outstanding with nobody to release it: that one IS continued here.

  The status, by kind of event:

    create process / create thread / exit thread / exit process / load DLL /
    unload DLL / debug string / RIP
        DBG_CONTINUE (Windows ignores the status for these). A thread whose
        creation was not handled is still entered in the thread table: every
        later event on it needs its handle. The exit of the process is
        reported, which its handler does only after the continue.
    an exception that is neither a breakpoint nor a single step
        DBG_EXCEPTION_NOT_HANDLED: it is the program's, and its own handlers
        get it as they would have without a debugger. DBG_CONTINUE would
        dismiss it: a Delphi `raise` returns like a call and an access
        violation runs its instruction again, for ever. A re-arm the thread
        owed is completed (its single step will not come).
    a single step
        DBG_CONTINUE, with the trap flag cleared and the address the thread
        owed a re-arm planted again: every single step is the engine's own.
    a breakpoint
        SafeStatusForAFailedTrapHandler: the thread is first put where it can
        run, decided from the target as it is, then DBG_CONTINUE; a
        breakpoint instruction that is not the debugger's goes to the program
        (DBG_EXCEPTION_NOT_HANDLED), as it always did.
    any event whose thread a synthetic call put back (ContinueAsIs)
        DBG_CONTINUE and nothing else: the thread stands where the engine had
        it before the call.

  A step in flight whose thread is the event's is abandoned (its one-shots
  taken away, the threads it froze resumed): the event that would have
  completed it is the one whose handling failed.

  The pump of a synthetic call (RunMethodCall) has a guard of its own, since
  the call has to end coherently whatever happened to one of its events:
  RecoverFromAFailedCallEvent.
  --------------------------------------------------------------------------- }

procedure TWinDebugger.NoteEventInHand(const Ev: TDebugEvent);
begin
  // An event of a thread that owes a re-arm: found past its instruction from
  // now on, it is no longer on its way to its single step (RearmOwnerHasLeft).
  // Both pumps come through here, so a single step consumed inside a
  // synthetic call counts too.
  if FPendingRearms.Count > 0 then
    SetRearmEventSinceOnVA(Ev.dwThreadId, True);
  // An exception of a thread whose trap flag was set -- its single step, or a
  // fault or breakpoint its instruction raised instead -- is the event it
  // owed; so is its end. (Another event of the thread, a module load during a
  // system call, leaves the flag armed for the instruction after it.)
  if (FTrapArmedAt.Count > 0) and
     ((Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) or (Ev.dwDebugEventCode = EXIT_THREAD_DEBUG_EVENT)) then
    FTrapArmedAt.Remove(Ev.dwThreadId);
  FRearmArmedInEventTid := 0;
  // While a debug event is in the engine's hands the kernel holds every thread
  // of the program: a sample taken now would measure the debugger. The
  // continue tells the sampler again (ContinueEvent).
  if (FSamplingListener <> nil) and not FSamplingBusy then begin
    FSamplingBusy := True;
    FSamplingListener.EngineBusyChanged(True);
  end;
  FEventInHand := Default(TEventInHand);
  FEventInHand.Pending   := True;
  FEventInHand.ProcessId := Ev.dwProcessId;
  FEventInHand.ThreadId  := Ev.dwThreadId;
  FEventInHand.EventCode := Ev.dwDebugEventCode;
  case Ev.dwDebugEventCode of
    EXCEPTION_DEBUG_EVENT: begin
      FEventInHand.ExceptionCode    := Ev.Exception.ExceptionRecord.ExceptionCode;
      FEventInHand.ExceptionAddress := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
    end;
    EXIT_PROCESS_DEBUG_EVENT:
      FEventInHand.ExitCode := Ev.ExitProcess.dwExitCode;
    CREATE_THREAD_DEBUG_EVENT:
      FEventInHand.NewThreadHandle := Ev.CreateThread.hThread;
  end;
end;

function TWinDebugger.ContinueEvent(ProcessId, ThreadId, Status: DWORD): Boolean;
begin
  // Every continue: no event is released into a process where a thread that
  // owes a re-arm runs and the others are not held (ApplyRearmHold). A sampler
  // is busy from the event on (NoteEventInHand), so the hold never meets a
  // thread the sampler has suspended.
  if (FPendingRearms.Count > 0) or (FRearmHeld.Count > 0) then
    RearmOwnersChanged;
  // The hold's watchdog measures the silence from here.
  FLastContinueTick := GetTickCount64;
  Result := Winapi.Windows.ContinueDebugEvent(ProcessId, ThreadId, Status);
  // Only a continue Windows accepted releases the event: one made under
  // another thread's id fails and leaves it outstanding.
  if Result and (FEventInHand.ThreadId = ThreadId) and (FEventInHand.ProcessId = ProcessId) then
    FEventInHand.Pending := False;
  // Once the program runs again, the sampler learns whether the engine still
  // holds it (a stop, a step, a call, the re-arm hold).
  if FSamplingListener <> nil then
    SyncSamplingBusy;
end;

function TWinDebugger.SafeStatusForAFailedTrapHandler(const InHand: TEventInHand): DWORD;
// The handler may have failed at any point: before it looked at the event,
// with the byte taken away and the thread not yet rewound, or with everything
// done but the continue. What is decided here is decided from the target as
// it IS -- where the thread stands, what byte is at the address -- so it does
// not matter how far the handler got.

  // The address held, or holds, a breakpoint byte of the debugger's.
  function OursAt(VA: UInt64): Boolean;
  begin
    Result := HeldAByteOfOurs(VA) or FInt3Tombstones.ContainsKey(VA);
  end;

  // A record at VA is without its byte and nobody is going to put it back.
  procedure OweTheReArm(Tid: DWORD; VA: UInt64);
  begin
    if (FindBreakpointByVA(VA) < 0) or (PlantedRecordAt(VA) >= 0) then
      Exit;
    for var Pending in FPendingRearms.Values do
      if Pending.VA = VA then
        Exit;
    ArmPendingRearm(Tid, VA, False);
  end;

begin
  Result := DBG_CONTINUE;
  var Tid := InHand.ThreadId;
  if IsSingleStepExceptionCode(InHand.ExceptionCode) then begin
    // The thread has run its one instruction.
    SetTrapFlag(Tid, False);
    CompletePendingRearm(Tid, True, 'the handler of its single step failed');
    Exit;
  end;

  var VA := InHand.ExceptionAddress;
  var Regs: TRegisterSnapshot;
  if not ReadThreadRegisters(Tid, Regs) then
    Exit;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  var PastTheByte := Regs.Pc = VA + 1;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  if not PastTheByte then begin
    // Put back on the instruction already (ours), or never one byte past it:
    // RaiseException(EXCEPTION_BREAKPOINT), which is the program's.
    if (Regs.Pc = VA) and OursAt(VA) then begin
      OweTheReArm(Tid, VA);
      Exit;
    end;
    Exit(DBG_EXCEPTION_NOT_HANDLED);
  end;

  var Current: Byte := $CC;
  if not ReadByte(VA, Current) then
    Exit(DBG_EXCEPTION_NOT_HANDLED);
  if Current <> $CC then begin
    // The byte the thread executed has gone back: ours (a record suspended
    // by the handler before it failed, a late trap). Anything else there
    // cannot have raised a breakpoint trap one byte long.
    if not OursAt(VA) then
      Exit(DBG_EXCEPTION_NOT_HANDLED);
    SetRIP(Tid, VA);
    OweTheReArm(Tid, VA);
    Exit;
  end;
  // A $CC is there. A planted record: what the hit path does first, and no
  // more -- the byte away, the thread back on the instruction, the byte back
  // after that one instruction. No hit is counted and nothing is reported.
  if PlantedRecordAt(VA) >= 0 then begin
    SuspendInt3At(VA);
    SetRIP(Tid, VA);
    ArmPendingRearm(Tid, VA, False);
    Exit;
  end;
  // A probe: its hit, as the hook of the main loop takes it.
  if FPatchMap.Active and (FPatchMap.TrapAt(VA) = cptArmed) then begin
    FPatchMap.Fire(VA, True);
    SetRIP(Tid, VA);
    Exit;
  end;
  // Nobody's here: the program's own breakpoint instruction, or a break the
  // system raises for the debugger (the loader's, an attach, a pause), whose
  // code expects either answer.
  Result := DBG_EXCEPTION_NOT_HANDLED;
end;

function TWinDebugger.ContinueEventAfterAFailedHandler(const Failure: string): Boolean;
begin
  Result := False;
  if not FEventInHand.Pending then
    Exit;
  if FIsStopped then begin
    // Held on purpose: the stop was reported, or was being reported when its
    // notification raised. It is released by the next resume command -- with
    // the status its event needs, which the handler may not have got to set:
    // an exception stop sets "not handled" after its notification.
    var InHand := FEventInHand;
    var IsTrap := (InHand.EventCode = EXCEPTION_DEBUG_EVENT) and
      (IsBreakpointExceptionCode(InHand.ExceptionCode) or IsSingleStepExceptionCode(InHand.ExceptionCode));
    if (InHand.EventCode = EXCEPTION_DEBUG_EVENT) and (not IsTrap) and (not InHand.ContinueAsIs) then
      FPendingContinueStatus := DBG_EXCEPTION_NOT_HANDLED;
    Exit;
  end;
  Result := ContinueTheEventInHandSafely(Failure);
end;

function TWinDebugger.ContinueTheEventInHandSafely(const Failure: string): Boolean;

  // A step whose thread is the event's cannot complete any more.
  procedure AbandonTheStepOf(Tid: DWORD);
  begin
    if FStepMode = smNone then
      Exit;
    var Owner := FStepTid;
    if Owner = 0 then
      Owner := FExcStepTid;
    if Owner = 0 then
      Owner := FInstrStepTid;
    if (Owner <> 0) and (Owner <> Tid) then
      Exit;
    DapLog(Format('The step in flight on tid %d is abandoned: the handling of one of its events failed', [Tid]));
    ThawStepFrozenThreads;
    EndInstructionStep;
    EndExceptionStep;
    // A run past a `rep` the step was making ends with it: left behind, its
    // one-shot stayed planted, and the thread's next pass through the address
    // was judged as the landing of a step that no longer existed.
    AbandonStepRunPasts;
    FStepResumeVA   := 0;
    FStepResumeSP   := 0;
    FStepRaiseArmed := False;
    FStepMinSP      := 0;
    FLastStepNote   := 'the step was abandoned: the debugger failed while handling one of its events';
  end;

  // Puts the event's thread where it can run, and answers the status to
  // continue it with (the table at the top of this section).
  function SafeStatus(const InHand: TEventInHand): DWORD;
  begin
    Result := DBG_CONTINUE;
    if InHand.ContinueAsIs then
      Exit;
    AbandonTheStepOf(InHand.ThreadId);
    case InHand.EventCode of
      CREATE_THREAD_DEBUG_EVENT:
        if (InHand.NewThreadHandle <> 0) and not FThreads.ContainsKey(InHand.ThreadId) then begin
          FThreads.Add(InHand.ThreadId, InHand.NewThreadHandle);
          TellSamplerAboutThread(InHand.ThreadId, InHand.NewThreadHandle, True);
        end;
      EXIT_THREAD_DEBUG_EVENT:
        CompletePendingRearm(InHand.ThreadId, False, 'the handler of its exit failed');
      EXCEPTION_DEBUG_EVENT: begin
        if IsBreakpointExceptionCode(InHand.ExceptionCode) or IsSingleStepExceptionCode(InHand.ExceptionCode) then
          Exit(SafeStatusForAFailedTrapHandler(InHand));
        CompletePendingRearm(InHand.ThreadId, True, Format('exception $%x, whose handler failed',
          [InHand.ExceptionCode]));
        Result := DBG_EXCEPTION_NOT_HANDLED;
      end;
    end;
  end;

begin
  Result := False;
  if not FEventInHand.Pending then
    Exit;
  var InHand := FEventInHand;
  var IsTrap := (InHand.EventCode = EXCEPTION_DEBUG_EVENT) and
    (IsBreakpointExceptionCode(InHand.ExceptionCode) or IsSingleStepExceptionCode(InHand.ExceptionCode));
  // What the event gets should putting its thread right fail as well.
  var Status: DWORD := DBG_CONTINUE;
  if (InHand.EventCode = EXCEPTION_DEBUG_EVENT) and (not IsTrap) and (not InHand.ContinueAsIs) then
    Status := DBG_EXCEPTION_NOT_HANDLED;
  try
    Status := SafeStatus(InHand);
  except
    on E: Exception do
      DapLog(Format('Continuing a debug event after its handler failed: putting the thread right raised ' +
        '%s: %s', [E.ClassName, E.Message]));
  end;
  Result := ContinueEvent(InHand.ProcessId, InHand.ThreadId, Status);
  Inc(FEventsContinuedAfterAFailedHandler);
  var StatusName := 'DBG_CONTINUE';
  if Status = DWORD(DBG_EXCEPTION_NOT_HANDLED) then
    StatusName := 'DBG_EXCEPTION_NOT_HANDLED';
  DapLog(Format('The handling of debug event %d (tid %d, exception $%x at $%x) raised %s before the event ' +
    'was continued: continued with %s (accepted=%s)', [InHand.EventCode, InHand.ThreadId, InHand.ExceptionCode,
    InHand.ExceptionAddress, Failure, StatusName, BoolToStr(Result, True)]));
  if InHand.EventCode <> EXIT_PROCESS_DEBUG_EVENT then
    Exit;
  // The process is gone whatever the handler managed to do, and nobody has
  // been told (the handler reports the exit after it continues the event):
  // the session would wait for an exit that has already happened.
  FRunning   := False;
  FHasExited := True;
  if not Assigned(FOnExited) then
    Exit;
  try
    // An exit code is a DWORD; a crash ($C0000005, Halt(-1)) is above MaxInt
    // and would raise ERangeError in the range-checked builds.
    FOnExited(Integer(InHand.ExitCode));
  except
    on E: Exception do
      DapLog(Format('Reporting the exit after a failed exit handler raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

// The pump of a synthetic call reads the events of the whole process while the
// call runs on one thread, whose context it has rewritten. An exception that
// left the pump there would leave the event it was handling outstanding with
// the calling thread inside the call: continued later by anyone, the thread
// runs on to the call's return trap, which the main loop takes for a
// breakpoint nobody planted. So nothing leaves the pump:
//
//   * an event continued already: the pump goes on;
//   * an EXCEPTION event of the calling thread: the call ends here as it does
//     for a fault -- the thread is put back as it was before the call and the
//     event is held in place of the stop's (ContinueAsIs);
//   * any other event: continued with the status that is safe for its kind
//     (ContinueTheEventInHandSafely), and the pump goes on. A load or an unload
//     on the calling thread is one of these: cutting the call there would
//     leave the loader half-way, holding its lock.
//
// The failure is logged with its stack and told once (NoticeRecoveredFailure).
function TWinDebugger.RecoverFromAFailedCallEvent(const Ev: TDebugEvent; TH: THandle; const SavedCtx: TContext;
  E: Exception): Boolean;
begin
  Result := True;
  var Failure := E.ClassName + ': ' + E.Message;
  DapLog(Format('RunMethodCall: the handling of debug event %d (tid %d) raised %s',
    [Ev.dwDebugEventCode, Ev.dwThreadId, Failure]));
  if E.StackTrace <> '' then
    DapLog('  raised at:'#13#10 + E.StackTrace);
  NoticeRecoveredFailure(Failure);
  if not FEventInHand.Pending then
    Exit;
  if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and (Ev.dwThreadId = FStoppedTid) then begin
    SetThreadContext(TH, SavedCtx);
    FEventInHand.ContinueAsIs := True;
    FLastSyntheticCallError := 'internal error of the debugger while the call ran (' + Failure + ')';
    Exit(False);
  end;
  ContinueTheEventInHandSafely(Failure);
end;

procedure TWinDebugger.NoticeRecoveredFailure(const Text: string);
begin
  if Text = FLastCallPumpFailure then
    Exit;
  FLastCallPumpFailure := Text;
  if not Assigned(FOnNotice) then
    Exit;
  try
    FOnNotice(Format('Delphi debugger: internal error while a function of the program ran for the debugger ' +
      '(%s). The debug event was continued and the program runs on; that evaluation may have failed. The ' +
      'debugger log has the details.', [Text]));
  except
    on E: Exception do
      DapLog(Format('NoticeRecoveredFailure: the notice raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

function TWinDebugger.PickPauseReportTid(EventThread: DWORD): DWORD;
begin
  // The main application thread carries a real (message-loop / user-code) stack;
  // the DebugBreakProcess-injected thread has none. Prefer the main thread when it
  // is a distinct, still-live thread, else fall back to the event thread.
  if (FMainTid <> 0) and (FMainTid <> EventThread) and FThreads.ContainsKey(FMainTid) then
    Result := FMainTid
  else
    Result := EventThread;
end;

procedure TWinDebugger.ReportStopped(Reason: TStopReason; VA: UInt64);
  function ReasonStr: string;
  begin
    case Reason of
      srEntry:      Result := 'entry';
      srBreakpoint:     Result := 'breakpoint';
      srStep:           Result := 'step';
      srException:      Result := 'exception';
      srPause:          Result := 'pause';
      srDataBreakpoint: Result := 'data breakpoint';
      srAttach:         Result := 'attach';
    else                  Result := '?';
    end;
  end;
var
  Loc: TSourceLocation;
  SF: string;
  SL: Integer;
begin
  // A step just landed (or any stop was reached): un-freeze the threads we
  // suspended for per-thread stepping before handing control back. Single choke
  // point -- every stop path (breakpoint / step / exception / pause / entry)
  // funnels through here.
  ThawStepFrozenThreads;
  // Nothing runs while stopped, and an evaluation at the stop runs the program
  // as it was: the hold goes back on at the resume, if a re-arm is still owed.
  ReleaseRearmHold('stop reported');
  // A run past a `rep` that a step was making ends with the step; one that
  // completes a re-arm goes on after the resume.
  AbandonStepRunPasts;
  SF := '';
  SL := 0;
  if FDebugInfo.RvaToSourceLine(VAToRva(VA), Loc) then begin
    SF := Loc.SourceFile;
    SL := Loc.Line;
  end;
  DapLog(Format('ReportStopped: reason=%s VA=$%x file=%s line=%d',
    [ReasonStr, VA, SF, SL]));
  FStepMinSP             := 0;
  FStepMode              := smNone;
  FStepIntoReturnVA      := 0;
  FStepStubStartVA       := 0;
  FStepStubEndVA         := 0;
  FIsStopped             := True;
  FPendingContinueStatus := DBG_CONTINUE;
  // No sample is taken while the program is stopped.
  if FSamplingListener <> nil then
    SyncSamplingBusy;
  // A new stop, a new stack. The frames cache is keyed by TID+RIP+RSP, and two
  // stops can share all three: one routine called from two sites of the same
  // frame reaches its breakpoint at the same RIP and RSP, with a different
  // return address above it. The second stop served the first one's frames and
  // named the first call site as its caller.
  FCachedFrames    := nil;
  FCachedFramesTID := 0;
  if Assigned(FOnStopped) then
    FOnStopped(Reason, SF, SL);
end;

{ Debug event handlers }

procedure TWinDebugger.WarnIfUnsupportedTargetArchitecture;

  function TargetIsWow64: Boolean;
  var
    K32: HMODULE;
    IsWow64_2: TIsWow64Process2;
    ProcMachine, NativeMachine: USHORT;
    Wow64: BOOL;
  begin
    Result := False;
    K32 := GetModuleHandle('kernel32.dll');
    if K32 = 0 then
      Exit;
    @IsWow64_2 := GetProcAddress(K32, 'IsWow64Process2');
    if Assigned(IsWow64_2) then begin
      if IsWow64_2(FProcess, ProcMachine, NativeMachine) then
        Result := ProcMachine <> IMAGE_FILE_MACHINE_UNKNOWN;
      Exit;
    end;
    // Fallback for hosts without IsWow64Process2: IsWow64Process carries no
    // machine detail; TRUE means a 32-bit process on a 64-bit OS.
    if IsWow64Process(FProcess, Wow64) then
      Result := Wow64;
  end;

begin
  // The debugger class was chosen from the on-disk PE header before the process
  // existed, because IsWow64Process2 needs a live handle and cannot answer until
  // now -- far too late to pick a class. This is the other half of that bargain:
  // the first moment the live process CAN be asked, check that it agrees with
  // what was built. Agreement is the normal case and says nothing.
  var LiveIs32  := TargetIsWow64;
  var BuiltIs32 := not TargetLayout.Is64Bit;
  if LiveIs32 = BuiltIs32 then
    Exit;
  var Live:  string := '64-bit';
  if LiveIs32 then Live := '32-bit (WOW64)';
  var Built: string := '64-bit';
  if BuiltIs32 then Built := '32-bit';
  DapLog(Format('Architecture mismatch: the running process is %s but the ' +
    'debugger was built for a %s target.', [Live, Built]));
  if not Assigned(FOnOutput) then
    Exit;
  FOnOutput(Format('[FATAL] Architecture mismatch: the running process is %s, ' +
    'but this session was set up for a %s target.', [Live, Built]));
  FOnOutput('        Breakpoints, call stacks and variables will not resolve. The ' +
            'architecture is chosen from the executable''s PE header, so this ' +
            'means the launched image is not the one that was inspected.');
end;

procedure TWinDebugger.HandleCreateProcess(const Ev: TDebugEvent);
begin
  FProcess   := Ev.CreateProcessInfo.hProcess;
  FProcessId := Ev.dwProcessId;
  FMainTid   := Ev.dwThreadId;  // primary thread -- retargeted-to on pause (F1)
  FImageBase := UInt64(Ev.CreateProcessInfo.lpBaseOfImage);
  FImageSize := ReadImageSizeOf(FImageBase);
  FThreads.AddOrSetValue(Ev.dwThreadId, Ev.CreateProcessInfo.hThread);
  TellSamplerAboutThread(Ev.dwThreadId, Ev.CreateProcessInfo.hThread, True);
  FRunning := True;
  // Per the debug-event contract the receiver owns hFile and must close it
  // (hProcess/hThread stay system-managed).
  if Ev.CreateProcessInfo.hFile <> 0 then
    CloseHandle(Ev.CreateProcessInfo.hFile);
  DapLog(Format('CreateProcess: ImageBase=$%x PreferredBase=$%x',
    [FImageBase, FPreferredBase]));
  WarnIfUnsupportedTargetArchitecture;
  if FStopAtEntry then begin
    var EntryVA := UInt64(Ev.CreateProcessInfo.lpStartAddress);
    DapLog(Format('StopAtEntry: lpStartAddress=$%x', [EntryVA]));
    if EntryVA > 0 then begin
      // Default() zeroes Rva: ApplyAllBreakpoints recomputes VA for any
      // record with Rva > 0, so a garbage Rva here had it replant the
      // entry INT3 at a random address and the entry stop was lost.
      var BP := Default(TBreakpointRec);
      BP.VA        := EntryVA;
      BP.IsOneShot := True;
      FBreakpoints.Add(BP);
    end;
  end;
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
end;

procedure TWinDebugger.HandleCreateThread(const Ev: TDebugEvent);
begin
  FThreads.AddOrSetValue(Ev.dwThreadId, Ev.CreateThread.hThread);
  TellSamplerAboutThread(Ev.dwThreadId, Ev.CreateThread.hThread, True);
  // A thread born while a per-thread step is in flight must also be frozen, else
  // it would run free alongside the single stepped thread. It is thawed with the
  // rest at the next reported stop.
  if FStepFreezeActive and (not FPauseRequested) and (Ev.CreateThread.hThread <> 0) and
     (Ev.dwThreadId <> FStepTid) then
    if SuspendThread(Ev.CreateThread.hThread) <> DWORD(-1) then
      FStepFrozenTids.Add(Ev.dwThreadId);
  // A watchpoint set before this thread existed must cover it too, or a write
  // from exactly this thread is the one write the feature misses. Also covers
  // attach: DebugActiveProcess synthesises a CREATE_THREAD_DEBUG_EVENT for
  // every thread already running in the target, through this same path.
  if FWatchArmedSlots <> 0 then
    for var Slot := 0 to 3 do
      if FWatchSlots[Slot].InUse then begin
        var Reason: string;
        if not ArmWatchRegistersOnThread(Ev.dwThreadId, Slot, FWatchSlots[Slot].Address,
            FWatchSlots[Slot].SizeBytes, FWatchSlots[Slot].WriteOnly, Reason) then
          DapLog(Format('WATCHPOINT NOT ARMED on new tid=%d slot=%d addr=$%x (%s): a ' +
            'write from this thread will NOT be caught',
            [Ev.dwThreadId, Slot, FWatchSlots[Slot].Address, Reason]));
      end;
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
end;

procedure TWinDebugger.HandleExitThread(const Ev: TDebugEvent);
var
  TH: THandle;
begin
  // Drop the exiting thread from the freeze set BEFORE its handle is closed, so
  // ThawStepFrozenThreads never resumes a dead handle.
  for var I := FStepFrozenTids.Count - 1 downto 0 do
    if FStepFrozenTids[I] = Ev.dwThreadId then
      FStepFrozenTids.Delete(I);
  // And from the hold, for the same reason.
  DropFromRearmHold(Ev.dwThreadId, False);
  FRearmSuspendedOwners.Remove(Ev.dwThreadId);
  // If the thread being stepped exits mid-step, its single-step can never land;
  // thaw everyone so the process is not left with all other threads frozen and
  // nothing runnable (deadlock), and drop the now-orphaned step mode.
  if (FStepTid <> 0) and (Ev.dwThreadId = FStepTid) then begin
    ThawStepFrozenThreads;
    FStepMode := smNone;
  end;
  // The sampler keeps a handle of its own; it is told before the engine's goes.
  TellSamplerAboutThread(Ev.dwThreadId, 0, False);
  if FThreads.TryGetValue(Ev.dwThreadId, TH) then begin
    CloseHandle(TH);
    FThreads.Remove(Ev.dwThreadId);
  end;
  // Thread ids are recycled by the OS: a stale announced name would otherwise
  // be inherited by an unrelated future thread.
  FThreadNames.Remove(Ev.dwThreadId);
  // So would a pending re-arm, and the address it owes would stay unplanted.
  CompletePendingRearm(Ev.dwThreadId, False, 'the thread exited');
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
end;

procedure TWinDebugger.HandleExitProcess(const Ev: TDebugEvent);
begin
  FRunning   := False;
  FHasExited := True;
  // The process is gone: drop any step-freeze bookkeeping without touching the
  // (now invalid) thread handles.
  FStepFrozenTids.Clear;
  FStepFreezeActive := False;
  FStepTid          := 0;
  FRearmHeld.Clear;
  FRearmSuspendedOwners.Clear;
  FRearmExemptOwners.Clear;
  FPendingRearms.Clear;
  FRunPasts.Clear;
  DiscardSyntheticCallLeftovers;
  // Every patched mapping is gone; what the probes recorded stays readable.
  FPatchMap.ProcessGone;
  // The counters are read one last time (the memory may already be gone: then
  // the values last read stay) and the trampolines forgotten with the process.
  FCounting.ProcessGone;
  FCallFormAllowed := 0;
  // The timing arena too, while the memory is still there.
  if FTimingRuntime.Loaded then
    KeepTimingArena;
  FInt3Tombstones.Clear;
  FModuleEventsSeenInCall.Clear;
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  // The program's last output goes out before the exit is reported.
  DrainDebuggeeStdio;
  FinishDebuggeeStdio;
  // An NTSTATUS exit code (a crash: $C0000005) is above MaxInt: the cast keeps
  // the bits instead of raising ERangeError in a range-checked build, which
  // used to lose the exit of every program that died of an exception.
  if Assigned(FOnExited) then
    FOnExited(Integer(Ev.ExitProcess.dwExitCode));
end;

// The text an OUTPUT_DEBUG_STRING_EVENT carries; '' when there is none or it
// cannot be read.
function TWinDebugger.ReadDebugStringText(const Ev: TDebugEvent): string;
begin
  Result := '';
  var Len := Ev.DebugString.nDebugStringLength;
  if Len = 0 then
    Exit;
  // nDebugStringLength counts CHARACTERS (incl. terminating null): bytes are
  // Len for ANSI events, Len*2 for Unicode. Reading Len*2 unconditionally
  // decoded the ANSI tail as garbage (and could fail outright when the
  // over-read crossed an unmapped page).
  var ByteCount: NativeUInt := Len;
  if Ev.DebugString.fUnicode <> 0 then
    ByteCount := NativeUInt(Len) * 2;
  var Buf: TBytes;
  SetLength(Buf, ByteCount);
  var R: SIZE_T := 0;
  if not ReadProcessMemory(FProcess, Ev.DebugString.lpDebugStringData, @Buf[0], ByteCount, R) or (R = 0) then
    Exit;
  if Ev.DebugString.fUnicode <> 0 then
    Result := TEncoding.Unicode.GetString(Buf, 0, R)
  else
    Result := TEncoding.ANSI.GetString(Buf, 0, R);
  // Drop the terminating null(s) so the output event carries the exact text
  // the program passed to OutputDebugString.
  while (Result <> '') and (Result[Length(Result)] = #0) do
    SetLength(Result, Length(Result) - 1);
end;

procedure TWinDebugger.HandleOutputDbgString(const Ev: TDebugEvent);
begin
  ReportProgramOutput(ReadDebugStringText(Ev));
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
end;

procedure TWinDebugger.TakeLoadedModulePath(const Ev: TDebugEvent; out Name, Path: string);
var
  Buf: array[0..MAX_PATH - 1] of Char;
begin
  Name := '';
  Path := '';
  if Ev.LoadDll.hFile = 0 then
    Exit;
  var PathLen := GetFinalPathNameByHandle(Ev.LoadDll.hFile, Buf, MAX_PATH, 0);
  if PathLen > 0 then begin
    SetString(Path, PChar(@Buf[0]), PathLen);
    if Path.StartsWith('\\?\') then
      Path := Path.Substring(4);
    Name := LowerCase(ExtractFileName(Path));
  end;
  CloseHandle(Ev.LoadDll.hFile);
end;

procedure TWinDebugger.HandleLoadDll(const Ev: TDebugEvent);
begin
  var Name, Path: string;
  TakeLoadedModulePath(Ev, Name, Path);
  NoteLoadedModule(UInt64(Ev.LoadDll.lpBaseOfDll), Name, Path, False);
end;

procedure TWinDebugger.NoteLoadedModule(Base: UInt64; const Name, Path: string; LoadedBefore: Boolean);
var
  ImageSize: UInt64;
begin
  ImageSize := ReadImageSizeOf(Base);

  // dbghelp must learn about this module too, not just our own MAP/RSM/TD32
  // loader: StackWalk64 reads its unwind info through dbghelp's module list.
  // Registered for EVERY module, including the ones skipped below: it costs
  // nothing and the walk's requirements are not ours to second-guess.
  RegisterModuleWithDbgHelp(Path, Base, ImageSize);
  // A mapping at this address is new, whatever was there before.
  ModuleMapChanged(Base);

  if IsForeignBitnessModule(Base) then begin
    DapLog(Format('LoadDll: ignoring 64-bit %s base=$%x in a 32-bit session',
                  [Name, Base]));
    Exit;
  end;

  if Name <> '' then begin
    FDllBases.AddOrSetValue(Name, Base);
    FDllSizes.AddOrSetValue(Name, ImageSize);
    DapLog(Format('LoadDll: %s base=$%x size=$%x', [Name, Base, ImageSize]));
    WatchModuleRelocation(Name, Base, LoadedBefore);
    // Wrap callback so an exception in the host (e.g. exotic MAP/RSM in a
    // third-party BPL) doesn't tear down the whole debug loop. The host is
    // responsible for logging causes; the loop must keep dispatching events.
    if Assigned(FOnDllLoaded) then
      try
        FOnDllLoaded(Name, Path, Base, ImageSize);
      except
        on E: Exception do
          DapLog(Format('OnDllLoaded host exception for %s: %s: %s',
            [Name, E.ClassName, E.Message]));
      end;
  end;
end;

procedure TWinDebugger.HandleUnloadDll(const Ev: TDebugEvent);
begin
  ForgetUnloadedModule(UInt64(Ev.UnloadDll.lpBaseOfDll));
end;

// A module loaded or unloaded while a synthetic call ran (an evaluation that
// loads or frees a library, a getter that unloads a package). The call's pump
// only drops an unloaded mapping's code patches and queues the event;
// everything else it means -- the engine's module tables, dbghelp, the
// breakpoints in the range, the session's module record, its symbols, its
// analysis and line-probe requests -- happens here, at the next turn of the
// main loop and before its next event, in the order the events came.
//
// Without the unloads the session kept a record of a mapping that was gone: a
// reload at another address got a second record, and a lookup by name found
// the stale one (an arming attempt at an address nothing was mapped at,
// measured under parallel load). Without the loads the session never heard of
// the module at all: no symbols for it, a breakpoint in its source that stayed
// unbound although its code was running, frames in it without a name.
procedure TWinDebugger.DeliverModuleEventsSeenInCalls;
begin
  var Events := FModuleEventsSeenInCall.ToArray;
  FModuleEventsSeenInCall.Clear;
  for var Seen in Events do begin
    if not Seen.IsLoad then begin
      DapLog(Format('UnloadDll seen inside a synthetic call, handled now: base=$%x', [Seen.Base]));
      ForgetUnloadedModule(Seen.Base);
      Continue;
    end;
    DapLog(Format('LoadDll seen inside a synthetic call, handled now: %s base=$%x', [Seen.Name, Seen.Base]));
    NoteLoadedModule(Seen.Base, Seen.Name, Seen.Path, Seen.CallReturned);
    // What the host re-posted for the module is planted now, as at a load
    // event of the main loop.
    DrainBreakpointCommands;
  end;
end;

procedure TWinDebugger.NoteModuleEventSeenInCall(const Ev: TDebugEvent);
begin
  var Seen := Default(TModuleEventSeenInCall);
  if Ev.dwDebugEventCode = UNLOAD_DLL_DEBUG_EVENT then begin
    Seen.Base := UInt64(Ev.UnloadDll.lpBaseOfDll);
    // The patches of that mapping are bytes that are gone: dropped at once.
    FPatchMap.ModuleUnloaded(Seen.Base);
    FCounting.ModuleUnloaded(Seen.Base);
    ModuleMapChanged(Seen.Base);
    // A module this queue still holds the LOAD of was never told to anyone:
    // the two events cancel.
    for var I := FModuleEventsSeenInCall.Count - 1 downto 0 do begin
      if FModuleEventsSeenInCall[I].Base <> Seen.Base then
        Continue;
      if not FModuleEventsSeenInCall[I].IsLoad then
        Break;
      FModuleEventsSeenInCall.Delete(I);
      Exit;
    end;
    FModuleEventsSeenInCall.Add(Seen);
    Exit;
  end;
  Seen.IsLoad  := True;
  Seen.Base    := UInt64(Ev.LoadDll.lpBaseOfDll);
  Seen.CallSeq := FSyntheticCallSeq;
  TakeLoadedModulePath(Ev, Seen.Name, Seen.Path);
  FModuleEventsSeenInCall.Add(Seen);
end;

procedure TWinDebugger.ForgetUnloadedModule(Base: UInt64);
var
  Name: string;
  DllBase, DllEnd: UInt64;
begin
  // Drop the dbghelp registration even for a module we never tracked ourselves,
  // so a later module reusing this base cannot inherit stale unwind info.
  if FSymInitialized and (Base <> 0) then
    SymUnloadModule64(FProcess, Base);
  // The code patches of this mapping go WITHOUT a write: the memory is no
  // longer there. What they recorded stays, by (result key, RVA), and the
  // module is patched afresh if it comes back. Done for every unload, tracked
  // module or not: the loader maps an image, unmaps it and maps it again at the
  // same address, and a table that still held the first mapping's entries
  // would believe its bytes were in place.
  FPatchMap.ModuleUnloaded(Base);
  // The counting sites of the mapping too: their counts are kept, their
  // trampolines stay allocated (a thread may still pass through one).
  FCounting.ModuleUnloaded(Base);
  // The same for what a walker kept of the code, and for the same reason.
  ModuleMapChanged(Base);
  Name := '';
  // The notice about a foreign breakpoint instruction is given once per
  // address and per mapping, like everything else keyed by address.
  var UnloadedSize: UInt64 := 0;
  for var KV in FDllBases do
    if KV.Value = Base then
      FDllSizes.TryGetValue(KV.Key, UnloadedSize);
  for var N := FForeignInt3Noticed.Count - 1 downto 0 do
    if (FForeignInt3Noticed[N] >= Base) and (FForeignInt3Noticed[N] - Base < UnloadedSize) then
      FForeignInt3Noticed.Delete(N);
  // The tombstones of the breakpoint bytes of this mapping: whatever is
  // mapped there next never held one. For a module the engine did not track
  // by name the size is read from the image, while it is still mapped.
  var TombstoneSpan := UnloadedSize;
  if (TombstoneSpan = 0) and (FInt3Tombstones.Count > 0) then
    TombstoneSpan := ReadImageSizeOf(Base);
  ForgetBreakpointBytesIn(Base, TombstoneSpan);
  for var KV in FDllBases do
    if KV.Value = Base then begin
      Name := KV.Key;
      Break;
    end;
  if Name = '' then
    Exit;

  // Remove any breakpoints that fall inside this module's VA range. The RECORD
  // goes and nothing is written (not DeleteBreakpointRecord, which gives the
  // program's byte back): the mapping the byte was saved from is going or
  // gone. For an unload seen inside a synthetic call this runs after the call,
  // and the range can hold something else by then -- memory the same call
  // allocated there, another module -- into which the saved byte of every
  // breakpoint of the old mapping was written.
  DllBase := Base;
  var DllSize: UInt64 := 0;
  FDllSizes.TryGetValue(Name, DllSize);
  DllEnd := Base + DllSize;
  var I := FBreakpoints.Count - 1;
  while I >= 0 do begin
    var BP := FBreakpoints[I];
    if (BP.VA >= DllBase) and ((DllEnd = DllBase) or (BP.VA < DllEnd)) then
      FBreakpoints.Delete(I);
    Dec(I);
  end;
  // A refusal is announced once per address and per LOAD: the same module can
  // come back at the same base, and its breakpoints are judged afresh then.
  for var R := FRefusedPlantVAs.Count - 1 downto 0 do
    if (FRefusedPlantVAs[R] >= DllBase) and ((DllEnd = DllBase) or (FRefusedPlantVAs[R] < DllEnd)) then
      FRefusedPlantVAs.Delete(R);
  // The entry-point watch of this mapping, and whatever re-arm a thread owed
  // an address in it: keyed by address, gone with the module.
  for var Watched in FRelocationWatch.ToArray do
    if Watched.Value = Base then
      FRelocationWatch.Remove(Watched.Key);
  for var Owing in FPendingRearms.ToArray do
    if (Owing.Value.VA >= DllBase) and ((DllEnd = DllBase) or (Owing.Value.VA < DllEnd)) then begin
      FPendingRearms.Remove(Owing.Key);
      if FThreads.ContainsKey(Owing.Key) then
        SetTrapFlag(Owing.Key, False);
    end;

  FDllBases.Remove(Name);
  FDllSizes.Remove(Name);
  DapLog(Format('UnloadDll: %s base=$%x', [Name, Base]));
  if Assigned(FOnDllUnloaded) then
    FOnDllUnloaded(Name, Base);
end;

const
  // MS_VC_EXCEPTION. Not a program error: a thread raises it to TELL the
  // debugger its own name. Delphi's TThread.NameThreadForDebugging raises it
  // (only when IsDebuggerPresent), as does the classic MSVC SetThreadName.
  MS_VC_EXCEPTION = DWORD($406D1388);
  // THREADNAME_INFO.dwType -- the structure is only trusted when it matches.
  THREADNAME_INFO_TYPE = DWORD($1000);
  // Hard cap on an announced name. The buffer lives in the debuggee and is
  // fully untrusted, so nothing longer is read even if no NUL is ever found.
  MAX_ANNOUNCED_THREAD_NAME = 255;

// Reads a NUL-terminated ANSI string out of the debuggee.
//
// Every property of the buffer is untrusted: it may be unmapped, it may run to
// the end of a page, and it may never be terminated at all. So the read is done
// in small chunks that never cross a page boundary (ReadProcessMemory fails the
// WHOLE request if any byte of it is unmapped, which would otherwise lose a
// perfectly good name that merely sits near the end of a mapped page), the scan
// stops at the first control byte (NUL or garbage), and the total length is
// capped by the caller. An unreadable pointer simply yields ''.
function TWinDebugger.ReadRemoteAnsiString(VA: UInt64; MaxLen: Integer): string;
const
  ChunkSize = 32;
  PageSize  = 4096;
var
  Chunk: array[0..ChunkSize - 1] of AnsiChar;
begin
  Result := '';
  if (VA = 0) or (MaxLen <= 0) then
    Exit;
  var Raw: AnsiString := '';
  var Offset := 0;
  while Offset < MaxLen do begin
    var Addr := VA + UInt64(Offset);
    var Want := ChunkSize;
    var ToPageEnd := Integer(PageSize - (Addr and (PageSize - 1)));
    if ToPageEnd < Want then
      Want := ToPageEnd;
    if Offset + Want > MaxLen then
      Want := MaxLen - Offset;
    if not ReadProcessMemoryAt(Addr, @Chunk[0], Want) then
      Break;  // unreadable page: keep whatever was already collected
    for var I := 0 to Want - 1 do begin
      if Chunk[I] < #32 then
        Exit(string(Raw));  // terminator, or a byte no thread name contains
      Raw := Raw + Chunk[I];
    end;
    Inc(Offset, Want);
  end;
  Result := string(Raw);
end;

// Consumes a MS_VC_EXCEPTION thread-name announcement and records the name.
//
// RaiseException copies the raiser's THREADNAME_INFO verbatim into
// ExceptionInformation, so the ULONG_PTR words ARE the structure:
//   [0] dwType     -- must be $1000
//   [1] szName     -- PAnsiChar in the DEBUGGEE's address space
//   [2] dwThreadID -- low dword ($FFFFFFFF = "the calling thread")
// On Win64 dwFlags shares [2]'s high dword (struct padding puts szName at
// offset 8); a WOW64 raiser sends the same first three words zero-extended
// from its 4-byte-pointer structure, with dwFlags landing in [3] instead. Both
// bitnesses therefore decode identically here.
//
// Some producers pass a POINTER to the structure in [1] instead of the
// structure inline. That shape is detected naturally -- reading a string at the
// struct address hits dwType's leading zero byte and yields '' -- and handled
// by the fallback, which tries the 64-bit then the 32-bit struct layout.
procedure TWinDebugger.CaptureAnnouncedThreadName(const Ev: TDebugEvent);

  // Tries to read a THREADNAME_INFO at StructVA. Returns '' unless dwType
  // matches, which keeps a bogus pointer from producing a bogus name.
  function NameFromStructAt(StructVA: UInt64; NameOffset, TypeSize: Integer;
    out StructTid: DWORD): string;
  begin
    Result    := '';
    StructTid := 0;
    var DwType: DWORD := 0;
    if not ReadProcessMemoryAt(StructVA, @DwType, SizeOf(DwType)) then
      Exit;
    if DwType <> THREADNAME_INFO_TYPE then
      Exit;
    var NamePtr: UInt64 := 0;
    if not ReadProcessMemoryAt(StructVA + UInt64(NameOffset), @NamePtr, TypeSize) then
      Exit;
    if not ReadProcessMemoryAt(StructVA + UInt64(NameOffset + TypeSize), @StructTid,
             SizeOf(StructTid)) then
      StructTid := 0;
    Result := ReadRemoteAnsiString(NamePtr, MAX_ANNOUNCED_THREAD_NAME);
  end;

begin
  var Params := Ev.Exception.ExceptionRecord.NumberParameters;
  if Params < 2 then
    Exit;
  if DWORD(Ev.Exception.ExceptionRecord.ExceptionInformation[0]) <> THREADNAME_INFO_TYPE then
    Exit;

  var NameArg  := UInt64(Ev.Exception.ExceptionRecord.ExceptionInformation[1]);
  var StructTid: DWORD := 0;
  if Params >= 3 then
    StructTid := DWORD(Ev.Exception.ExceptionRecord.ExceptionInformation[2]);

  var Name := ReadRemoteAnsiString(NameArg, MAX_ANNOUNCED_THREAD_NAME);
  if Name = '' then begin
    // Fallback: [1] was a pointer to the structure, not to the name.
    var NestedTid: DWORD := 0;
    Name := NameFromStructAt(NameArg, 8, 8, NestedTid);   // Win64 layout
    if Name = '' then
      Name := NameFromStructAt(NameArg, 4, 4, NestedTid); // WOW64 layout
    if Name <> '' then
      StructTid := NestedTid;
  end;
  if Name = '' then begin
    DapLog(Format('ThreadName announcement on tid %d: name unreadable (arg=$%x)',
      [Ev.dwThreadId, NameArg]));
    Exit;
  end;

  // dwThreadID = -1 means "the calling thread". Any other value is honoured
  // only when it names a thread we actually know, so a stray word (or dwFlags
  // bleeding into the low dword) can never relabel an unrelated thread.
  var TargetTid := Ev.dwThreadId;
  if (StructTid <> 0) and (StructTid <> DWORD(-1)) and FThreads.ContainsKey(StructTid) then
    TargetTid := StructTid;

  FThreadNames.AddOrSetValue(TargetTid, Name);
  DapLog(Format('ThreadName announcement: tid %d is now "%s"', [TargetTid, Name]));
end;

{ ---------------------------------------------------------------------------
  Code patches in the event pump (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Code
  patches"; CodePatchMap.pas).

  A one-shot probe is a $CC that is not a breakpoint: its hit is recorded, the
  program's byte put back, the thread put back on the instruction and resumed.
  Nothing is reported and nothing is single-stepped, and no stepping state is
  touched -- not FStoppedTid, not FStepMode, not a pending re-arm -- so a step
  in flight on this thread or on another one continues exactly as it would
  have without the probe. The thread's trap flag survives the breakpoint trap
  (the processor saves EFLAGS before it clears TF for the handler), so a
  single-stepping thread that ran onto a probe gets its single step after the
  real instruction, one debug event later than without the probe.

  Where a breakpoint record is PLANTED on the same address the hit belongs to
  both: the probe is recorded here and the event is passed on, and the
  breakpoint path takes the byte away, rewinds and re-arms as it always does.
  --------------------------------------------------------------------------- }

function TWinDebugger.ConsumeCodePatchTrap(const Ev: TDebugEvent): Boolean;
begin
  var VA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  case FPatchMap.TrapAt(VA) of
    cptNone:
      Exit(False);
    cptArmed: begin
      var Shared := PlantedRecordAt(VA) >= 0;
      FPatchMap.Fire(VA, not Shared);
      if Shared then
        Exit(False);
    end;
  else
    // The map patched this address once and the byte is back in the program:
    // this thread executed the $CC before the restore (a second thread at a
    // one-shot, a probe taken away while its trap was queued) and its event
    // arrives now. Handed on as "not our breakpoint" it would reach the
    // program as an exception at an address that holds no breakpoint.
    //
    // A breakpoint record on the address, planted or suspended, takes it
    // instead: that path already knows a hit queued behind a stop. And a $CC
    // that IS there now and that nobody here owns is not ours to rewind.
    if FindBreakpointByVA(VA) >= 0 then
      Exit(False);
    var Current: Byte := CODE_PATCH_INT3;
    if (not ReadByte(VA, Current)) or (Current = CODE_PATCH_INT3) then
      Exit(False);
    FPatchMap.CountLateTrap;
  end;
  SetRIP(Ev.dwThreadId, VA);
  // A thread that owes a breakpoint its re-arm (it was resumed from an address
  // that carries both a breakpoint and this probe) still has to make its
  // single step: over the real instruction, now.
  if FPendingRearms.ContainsKey(Ev.dwThreadId) then
    SetTrapFlag(Ev.dwThreadId, True);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

// Inside the pump of a synthetic call. A probe hit by the CALLING thread is the
// debugger's own doing -- evaluating a getter is not the program executing
// that line -- so it is consumed without a record and the probe goes back when
// the call ends (RunMethodCall's finally). Another thread reaching a probe
// while the call runs is the program, and is recorded as in the main loop.
// False leaves the event to the pump's own breakpoint handling, which is what
// happens when a breakpoint record shares the address.
function TWinDebugger.ConsumeCodePatchTrapInCall(const Ev: TDebugEvent): Boolean;
begin
  var VA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  var ByTheCall := Ev.dwThreadId = FStoppedTid;
  case FPatchMap.TrapAt(VA) of
    cptNone:
      Exit(False);
    cptArmed: begin
      var Shared := PlantedRecordAt(VA) >= 0;
      if ByTheCall then
        FPatchMap.SuspendForCall(VA, not Shared)
      else
        FPatchMap.Fire(VA, not Shared);
      if Shared then
        Exit(False);
    end;
  else
    if FindBreakpointByVA(VA) >= 0 then
      Exit(False);
    var Current: Byte := CODE_PATCH_INT3;
    if (not ReadByte(VA, Current)) or (Current = CODE_PATCH_INT3) then
      Exit(False);
    // Suspended for this call and reached by a thread of the program: that
    // thread is about to run the line for real.
    if not ByTheCall then
      FPatchMap.RecordSuspendedHit(VA);
    FPatchMap.CountLateTrap;
  end;
  SetRIP(Ev.dwThreadId, VA);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

{ ---------------------------------------------------------------------------
  The $CC-entered form of a counting probe (docs/DAP_DEBUGGER_ARCHITECTURE.md,
  "Counting probes", "The $CC-entered form").

  The site is one $CC on a line record. A thread that executes it is counted
  and sent to the instruction: to a relocated copy that jumps back when there
  is one (one debug event per pass), otherwise the program's byte goes back
  for one single step through the pending re-arm machinery of breakpoints
  (two events; the hold keeps the other threads off the line meanwhile, so
  none passes uncounted).

  With a breakpoint on the same byte the breakpoint is on top, as on every
  counting site: it saved the patch's first byte ($CC), its hit is its own,
  and the thread is counted when it runs on -- the re-arm single step
  executes the site's $CC. Both owners get the pass, one debug event apart.

  A thread that was counted and runs the instruction in place, and traps on
  the address again before its single step (the byte planted again under it:
  another owner's re-arm, a breakpoint), is not a second pass: the byte goes
  away again, whatever else holds it, and the thread runs on.
  --------------------------------------------------------------------------- }

// The pass of a thread through the $CC-entered site at VA, after it trapped
// there: to the copy, or in place.
procedure TWinDebugger.RunEnteredInstruction(Tid: DWORD; VA, Copy: UInt64; StepOffOnly: Boolean);
begin
  if Copy <> 0 then begin
    // The trap flag survives the trap: a thread that owes a re-arm, or is
    // being stepped, makes its single step after the copied instruction, in
    // the copy, where the stepping code steps on through it.
    SetRIP(Tid, Copy);
    Exit;
  end;
  FCounting.TakeEnteredByteAway(VA);
  SetRIP(Tid, VA);
  var Owed: TPendingRearm;
  if not (FPendingRearms.TryGetValue(Tid, Owed) and (Owed.VA = VA)) then begin
    ArmPendingRearm(Tid, VA, StepOffOnly);
    Owed := FPendingRearms[Tid];
  end;
  Owed.EnteredCounted := True;
  FPendingRearms[Tid] := Owed;
  SetTrapFlag(Tid, True);
end;

function TWinDebugger.ConsumeEnteredTrap(const Ev: TDebugEvent): Boolean;
begin
  var VA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  var Tid := Ev.dwThreadId;
  var Copy: UInt64;
  var Away: Boolean;
  if not FCounting.EnteredSiteAt(VA, Copy, Away) then
    Exit(EnteredLateTrap(Ev, VA));
  var Owed: TPendingRearm;
  var OwesHere := FPendingRearms.TryGetValue(Tid, Owed) and (Owed.VA = VA);
  if OwesHere and Owed.EnteredCounted then begin
    SuspendInt3At(VA);
    RunEnteredInstruction(Tid, VA, 0, Owed.StepOffOnly);
    ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
    Exit(True);
  end;
  // The breakpoint is on top: its hit, and the pass is counted when the
  // thread runs on.
  if PlantedRecordAt(VA) >= 0 then
    Exit(False);
  FCounting.CountEntered(VA);
  RunEnteredInstruction(Tid, VA, Copy, not SingleStepDecidesStepOf(Tid));
  ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
  Result := True;
end;

// A trap from a $CC-entered site that is no longer installed (taken away while
// the trap was queued): the thread executed our byte, the program's byte is
// back. Counted -- it runs the line now -- and put back on the instruction.
function TWinDebugger.EnteredLateTrap(const Ev: TDebugEvent; VA: UInt64): Boolean;
begin
  if (not FCounting.EnteredHeldAnInt3(VA)) or (FindBreakpointByVA(VA) >= 0) then
    Exit(False);
  var Current: Byte := $CC;
  if (not ReadByte(VA, Current)) or (Current = $CC) then
    Exit(False);
  FCounting.CountEntered(VA);
  SetRIP(Ev.dwThreadId, VA);
  if FPendingRearms.ContainsKey(Ev.dwThreadId) then
    SetTrapFlag(Ev.dwThreadId, True);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

// Inside the pump of a synthetic call. The calling thread's pass is the
// debugger's own doing and is not counted; another thread's is. The calling
// thread runs an instruction in place through the call's own skips (its
// context goes back when the call ends), another thread through a pending
// re-arm, as breakpoints do in the pump.
function TWinDebugger.ConsumeEnteredTrapInCall(const Ev: TDebugEvent;
  PendingSkips: TDictionary<DWORD, UInt64>): Boolean;
begin
  var VA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  var Tid := Ev.dwThreadId;
  var ByTheCall := Tid = FStoppedTid;
  var Copy: UInt64;
  var Away: Boolean;
  if not FCounting.EnteredSiteAt(VA, Copy, Away) then
    Exit(EnteredLateTrap(Ev, VA));
  var Skip: UInt64;
  var SkippingHere := ByTheCall and PendingSkips.TryGetValue(Tid, Skip) and (Skip = VA);
  var Owed: TPendingRearm;
  var CountedHere := (not ByTheCall) and FPendingRearms.TryGetValue(Tid, Owed) and (Owed.VA = VA) and
    Owed.EnteredCounted;
  if (PlantedRecordAt(VA) >= 0) and not (SkippingHere or CountedHere) then
    Exit(False);
  if not (ByTheCall or CountedHere) then
    FCounting.CountEntered(VA);
  if (Copy <> 0) and not (SkippingHere or CountedHere) then begin
    SetRIP(Tid, Copy);
    ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
    Exit(True);
  end;
  SuspendInt3At(VA);
  if ByTheCall then begin
    FCounting.TakeEnteredByteAway(VA);
    SetRIP(Tid, VA);
    SetTrapFlag(Tid, True);
    PendingSkips.AddOrSetValue(Tid, VA);
  end else
    RunEnteredInstruction(Tid, VA, 0, True);
  ContinueEvent(Ev.dwProcessId, Tid, DBG_CONTINUE);
  Result := True;
end;

// A breakpoint instruction at an address the debugger did not plant is handed
// to the program, as it always was. While probes are armed it can also be one
// of OURS: a program that copies its own code (a hooking library relocating the
// first bytes of a routine) copies a probe's $CC with it, to an address no
// table knows, and dies there. The two places that can be are a module that
// carries probes and memory outside every module; a breakpoint instruction in
// a module nothing was armed in (ntdll's loader breakpoint, DebugBreak) says
// nothing about probes and is not announced.
procedure TWinDebugger.NoticeForeignBreakpointInstruction(VA: UInt64);
const
  MAX_NOTICES = 8;
begin
  if FForeignInt3Noticed.Contains(VA) or (FForeignInt3Noticed.Count >= MAX_NOTICES) then
    Exit;
  var Base, Size: UInt64;
  var InModule := ModuleRangeFor(VA, Base, Size);
  if InModule and (Length(FPatchMap.ArmedRvas(Base)) = 0) then
    Exit;
  if (not InModule) and AddressInLoadedModule(VA) then
    Exit;
  FForeignInt3Noticed.Add(VA);
  var Where := 'outside every loaded module';
  if InModule then begin
    var ModuleName := ModuleNameForBase(Base);
    if ModuleName = '' then
      ModuleName := 'the main executable';
    Where := 'in ' + ModuleName + ', which carries line probes';
  end;
  var Text := Format('A breakpoint instruction at $%x (%s) was executed and was not planted by the ' +
    'debugger; it is handed to the program as an exception. Line probes are armed: if the program ' +
    'copies its own code (a hooking library relocating the first bytes of a routine), it has copied ' +
    'one of the debugger''s probe bytes there. Exclude that routine from the collection.', [VA, Where]);
  DapLog(Text);
  if Assigned(FOnNotice) then
    FOnNotice(Text);
end;

procedure TWinDebugger.LandOnStepResume(const Ev: TDebugEvent; BpVA: UInt64);
begin
  FStepResumeSP   := 0;
  FStepResumeVA   := 0;
  FStepRaiseArmed := False;
  ClearStepBps;
  // If the call was the last instruction on its line, the return address is
  // already the NEXT source line -- stop here. Otherwise a line consisting of a
  // single parameterless call (`Foo;`) would be skipped: we would single-step
  // its call instruction, step over that call too, and chain through every
  // such line.
  if RvaInStepFunc(VAToRva(BpVA)) and StepOverAtNewLine(VAToRva(BpVA)) then begin
    FStepMode := smNone;
    ReportStopped(srStep, BpVA);
    Exit;
  end;
  // Same line (call returned mid-line): resume single-stepping. If the
  // isolation was released while the call ran, freeze again.
  FStepPrevSP := CurrentRSP(Ev.dwThreadId);
  if not FStepFreezeActive then
    FreezeThreadsForStep(Ev.dwThreadId);
  KeepSingleStepping(Ev.dwThreadId, BpVA);
end;

// The resume breakpoint of a range step over sits at the return address into
// the stepped routine. When a user's breakpoint already occupies that address,
// PlantStepBp plants nothing there and only the user's breakpoint is hit. If
// it stops, it ends the step as a breakpoint stop (as before). If it does not
// stop (a logpoint, a false condition), its hit by the stepping thread in the
// stepped frame or above (not a deeper recursion returning to the same site)
// is the step's resume landing: without this the step, which does not judge
// the single steps of its run to the resume address, ran free.
function TWinDebugger.StepResumeLandsOnBreakpoint(BpVA: UInt64; Tid: DWORD): Boolean;
begin
  if (FStepMode <> smOver) or (FStepResumeVA = 0) or (BpVA <> FStepResumeVA) then
    Exit(False);
  if StepTargetHitByOtherThread(Tid) then
    Exit(False);
  Result := (FStepResumeSP = 0) or (CurrentRSP(Tid) >= FStepResumeSP);
end;

// The judgement of a single step of the thread a step is in flight on: where
// it landed decides whether the step stops, goes on, or runs to a one-shot.
// Also the judgement of what stands for a single step: the end of a run past
// a `rep` string instruction (FinishRunPastAt), with ExcAddr the address after
// it.
procedure TWinDebugger.JudgeSingleStepLanding(const Ev: TDebugEvent; ExcAddr: UInt64);
begin
  // The step in flight belongs to ANOTHER thread, and nothing this thread
  // does decides it: the trap is the re-arm of a breakpoint this thread ran
  // through (a logpoint, a false condition) while the step's isolation was
  // off or released, or the trap flag of a step of its own that another
  // thread's breakpoint stop cut short, whose next single step arrives
  // during a later step of another thread. Driving the step machinery with
  // it compared this thread's position and stack pointer with the
  // stepper's: the step ended on the wrong thread, or planted its resume
  // breakpoint at whatever this thread's stack top held. The trap flag was
  // cleared above; the thread runs on.
  if StepTargetHitByOtherThread(Ev.dwThreadId) then begin
    ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
    Exit;
  end;

  // A step that landed in the trampoline of a counting probe goes on
  // through it: the step decides nothing on addresses the program does
  // not have. A breakpoint on a counting site saved the patch's first byte,
  // so its re-arm single step lands in there too, and the first address of
  // the program it reaches is judged like the plain engine's landing.
  if StepOnThroughTrampoline(Ev) then
    Exit;
  if StepOnThroughTimingRuntime(Ev) then
    Exit;

  // Instruction granularity. This trap IS the completed instruction --
  // there is no line-table condition to satisfy and nothing to run on to,
  // which is the whole point of the mode. Reached only for a trap-flag
  // plan; while a run-to-one-shot plan is in flight the trap flag is off,
  // so a single-step event here is not ours and the one-shot still owns
  // the thread. A watchpoint that fired during either was already dealt
  // with above, through DR6, and never arrives here as a step completion.
  if FStepMode = smInstr then begin
    if FInstrStepTrapFlag and (Ev.dwThreadId = FInstrStepTid) then begin
      EndInstructionStep;
      ReportStopped(srStep, ExcAddr);
      Exit;
    end;
    ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
    Exit;
  end;

  if FStepMode = smInto then begin
    // Walk instructions until we land on a source line different from
    // where the step started.
    Inc(FStepSafetyCount);
    var CurRva := VAToRva(ExcAddr);
    var CurLoc: TSourceLocation;
    var HasCurLoc := FDebugInfo.RvaToSourceLine(CurRva, CurLoc);
    // An import thunk (`jmp [IAT]`) is no landing: the compiler gives the
    // thunk of an `external` declaration the line of that declaration, and the
    // step stopped there. Stepped through, the next landing is the routine it
    // jumps to: its first statement when it has source, else the sourceless
    // pivot below. One without a line (a module's symbols are on their way, or
    // it has none) is no landing either, and the routine may have source.
    if IsJumpThroughMemoryAt(ExcAddr) then begin
      KeepSingleStepping(Ev.dwThreadId, ExcAddr);
      Exit;
    end;
    // Nor is the adjustor stub of an interface method, whose line, when it has
    // one, is that of the code the linker put before it.
    if GoesThroughInterfaceStub(Ev.dwThreadId, ExcAddr) then begin
      if FStepMode = smOut then
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
      Exit;
    end;
    // No line YET is not "no line": the pivot below would step over a routine
    // that has source.
    if (not HasCurLoc) and LandingWaitsForSymbols(Ev, ExcAddr) then
      Exit;
    var AtNewLine := HasCurLoc and
      (not FStepHasFromLoc or
       not SameText(CurLoc.SourceFile, FStepFromLoc.SourceFile) or
       (CurLoc.Line <> FStepFromLoc.Line));
    // A step-OUT that had to fall back to single-stepping has only succeeded
    // once the frame is gone -- a new source line inside the same frame is not
    // a step-out (see FStepMinSP).
    if AtNewLine and (FStepMinSP <> 0) then
      AtNewLine := CurrentRSP(Ev.dwThreadId) > FStepMinSP;
    // A callee's ENTRY address already maps to a source line, so the test above
    // is satisfied by the very FIRST instruction of the function we just
    // stepped into -- before its prologue established the frame and before the
    // register arguments were spilled to their home slots. Everything read
    // there (Self, every by-register parameter) is the CALLER's leftover frame,
    // typed correctly and flagged as nothing. Run on to the start of the
    // function body instead: the same address a breakpoint on the first
    // statement binds to, which is why breakpoints were never affected.
    //
    // A one-shot BP rather than more single-stepping, because a preamble may
    // CALL (managed-local initialisation, stack probes); single-stepping would
    // dive into sourceless RTL code and resurface in the middle of the
    // preamble. Reuses the run-to-VA-then-report-a-step path already used by
    // the sourceless pivot below.
    if AtNewLine then begin
      var BodyVA := FunctionBodyStartVA(ExcAddr);
      if (BodyVA > ExcAddr) and IsPlausibleReturnAddress(BodyVA) then begin
        FStepMode   := smOut;
        FStepOverVA := BodyVA;
        FStepMinSP  := 0;
        if FindBreakpointByVA(BodyVA) < 0 then begin
          var BP := Default(TBreakpointRec);
          BP.VA         := BodyVA;
          BP.OrigByte   := 0;
          BP.SourceFile := '';
          BP.SourceLine := 0;
          BP.IsOneShot  := True;
          BP.IsPlanted  := False;
          PlantInt3(BP);
          FBreakpoints.Add(BP);
        end;
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
        Exit;
      end;
    end;
    if AtNewLine then begin
      ReportStopped(srStep, ExcAddr);
      Exit;
    end;
    // Sourceless code (import thunk, system DLL, RTL internals): pivot to
    // step-out -- plant a one-shot BP at the caller's return address so we
    // resurface at the next Delphi source line without burning thousands of
    // single-steps through unknown territory.
    if not HasCurLoc then begin
      var RetAddr := CallerReturnAddress(FStoppedTid);
      // Same guard as ckStepOut: a leaf-convention guess must never be
      // patched with an INT3.
      if IsPlausibleReturnAddress(RetAddr) then begin
        RunStepIntoToReturn(RetAddr);
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
        Exit;
      end;
    end;
    // Safety net: stop after too many steps with no new source line.
    if FStepSafetyCount >= 10000 then begin
      ReportStopped(srStep, ExcAddr);
      Exit;
    end;
    // Keep stepping (a `rep` string instruction as one instruction).
    KeepSingleStepping(Ev.dwThreadId, ExcAddr);
    Exit;
  end;

  if FStepMode = smOver then begin
    // A step over by return address (an import thunk, a routine without a
    // function range) never single-steps: its landing is the one-shot at
    // FStepOverVA. A single step here is the re-arm of the breakpoint the
    // step started on, and judging it as a range step -- with the function
    // and stack pointer of an earlier step -- ended the step after one
    // instruction, or planted a resume breakpoint at whatever the stack
    // top held.
    if FStepOverVA <> 0 then begin
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
      Exit;
    end;
    // Nor does a range step that is running to its resume breakpoint: the
    // stepping thread runs free in the callee, and a single step of it is
    // the re-arm of a breakpoint it met there that did not stop (a logpoint,
    // a false condition). Judged as a range step from inside the callee,
    // [RSP] was taken for a return address and the step stopped in the
    // callee. When the breakpoint is AT the resume address (its one-shot
    // could not be planted there), its hit is the resume landing:
    // StepResumeLandsOnBreakpoint.
    if FStepResumeVA <> 0 then begin
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
      Exit;
    end;
    // A range step. The single step may have been the `call` that entered
    // a callee (the re-arm of a breakpoint on a line that starts with
    // one): judged NOW, at the callee entry, where [RSP] is still the
    // return address -- one more step would be past the prologue push.
    HandleSmOverStep(Ev.dwThreadId, ExcAddr);
    Exit;
  end;

  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
end;

procedure TWinDebugger.HandleException(const Ev: TDebugEvent;
  out ContinueStatus: DWORD);
var
  Code: DWORD;
  ExcAddr: UInt64;
  BpIdx: Integer;
begin
  ContinueStatus := DBG_CONTINUE;
  Code    := Ev.Exception.ExceptionRecord.ExceptionCode;
  ExcAddr := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  // A fault in a trampoline of a counting probe goes back to the program's own
  // address before anything reads it: no stop, no exception report, no rule
  // ever sees the trampoline. One comparison while no counting probe exists.
  if FCounting.Active and (not IsBreakpointExceptionCode(Code)) and (not IsSingleStepExceptionCode(Code)) and
     RedirectTrampolineFault(Ev) then
    Exit;
  // A thread that owes a re-arm runs ONE instruction and traps. Any other
  // exception from it first means that instruction raised it, and the single
  // step is not coming.
  if (not IsBreakpointExceptionCode(Code)) and (not IsSingleStepExceptionCode(Code)) then
    CompletePendingRearm(Ev.dwThreadId, True, Format('exception $%x at $%x', [Code, ExcAddr]));
  case Code of
    EXCEPTION_BREAKPOINT, STATUS_WX86_BREAKPOINT:
    begin
      // A code patch first, ahead of the breakpoint list and of the log line
      // below: a collection can put a probe on every line of a module, and a
      // first hit must cost a debug event and nothing else. One comparison
      // while no probe was ever armed.
      if FPatchMap.Active and ConsumeCodePatchTrap(Ev) then
        Exit;
      // A counting site entered by $CC: counted, and the thread sent on to
      // the instruction. One comparison while there is none.
      if FCounting.HasEntered and ConsumeEnteredTrap(Ev) then
        Exit;
      DapLog(Format('EXCEPTION_BREAKPOINT ($%x) at $%x FirstBreak=%s',
        [Code, ExcAddr, BoolToStr(FFirstBreak, True)]));
      if not FFirstBreak then begin
        FFirstBreak := True;
        ApplyAllBreakpoints;
        DapLog(Format('Startup break: planted %d breakpoints', [FBreakpoints.Count]));
        // The break that ends an attach. Windows raises it on a thread of its
        // own (DbgUiRemoteBreakin, as for DebugBreakProcess) once every thread
        // and module of the process has been reported, so everything the
        // session set up at those events -- breakpoints, the probes of a
        // collection armed with the attach -- is in, and no thread of the
        // program has run since the attach. Kept as a stop on request: the
        // event is held, and released under the break-in thread's id like a
        // pause's. The thread reported is the program's main thread: the
        // break-in thread has no stack of the program's.
        if FAttached and FStopAfterAttach then begin
          FStopEventTid := Ev.dwThreadId;
          FStoppedTid   := PickPauseReportTid(Ev.dwThreadId);
          DapLog(Format('Attach break at $%x eventTid=%d reportTid=%d: reported as a stop',
            [ExcAddr, Ev.dwThreadId, FStoppedTid]));
          ReportStopped(srAttach, ProgramPc(FStoppedTid));
          Exit;
        end;
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
        Exit;
      end;

      // ExceptionAddress IS the address of the INT3; RIP is already ExcAddr+1
      var BpVA := ExcAddr;

      var OwnPending: TPendingRearm;
      if FPendingRearms.TryGetValue(Ev.dwThreadId, OwnPending) and (OwnPending.VA = BpVA) then begin
        // The thread that owes this address a re-arm trapped ON it, before its
        // single step: it has not run the instruction yet. Gated on the owning
        // thread: a DIFFERENT thread hitting this VA is a genuine breakpoint.
        if PlantedRecordAt(BpVA) >= 0 then begin
          // The $CC it executed is OURS: something planted the address again
          // while the thread was parked on it (a breakpoint of that file
          // edited at the stop, a repost at a module load, a hit skipped
          // inside a synthetic call). Continuing as below would resume one
          // byte into the instruction. Take the byte away again, put the
          // thread back on the instruction, and let the same pending re-arm
          // finish the job: not a new hit, the thread reported this one.
          SuspendInt3At(BpVA);
          SetRIP(Ev.dwThreadId, BpVA);
          SetTrapFlag(Ev.dwThreadId, True);
          SetRearmEventSinceOnVA(Ev.dwThreadId, False);
          DapLog(Format('BP at $%x re-planted under tid %d before its re-arm step: stepped again',
            [BpVA, Ev.dwThreadId]));
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // No breakpoint planted, and the byte is not $CC any more: the $CC the
        // thread executed was ours and has gone since -- a line probe written
        // on the address while the thread was parked on it, given back by
        // another thread's hit (whose event came first) or by taking the
        // probes away while this trap was queued. The thread has not run the
        // instruction: back onto it, and the same pending re-arm finishes.
        // Taken for the program's own `int3`, it resumed one byte in.
        var Current: Byte := $CC;
        if ReadByte(BpVA, Current) and (Current <> $CC) then begin
          if FPatchMap.TrapAt(BpVA) <> cptNone then
            FPatchMap.CountLateTrap;
          SetRIP(Ev.dwThreadId, BpVA);
          SetTrapFlag(Ev.dwThreadId, True);
          SetRearmEventSinceOnVA(Ev.dwThreadId, False);
          DapLog(Format('BP at $%x: tid %d trapped on a byte of ours that went back before its re-arm step: ' +
            'stepped again', [BpVA, Ev.dwThreadId]));
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // Not ours: the program's own byte there is an `int3`, and it has just
        // executed. That was the one instruction; re-plant and go on.
        FPendingRearms.Remove(Ev.dwThreadId);
        RearmInt3At(BpVA);
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
        Exit;
      end;

      // The end of the thread's run past a `rep` instruction: the re-arm it
      // owed completes, and the landing is judged -- or, when a record already
      // sat at the address, that record takes the hit below.
      var RunStepLanded := False;
      if (FRunPasts.Count > 0) and FinishRunPastAt(Ev, BpVA, RunStepLanded) then
        Exit;

      BpIdx := FindBreakpointByVA(BpVA);
      DapLog(Format('BP hit at $%x BpIdx=%d', [BpVA, BpIdx]));

      // A trap that outlived its breakpoint: the thread executed a $CC of ours
      // whose record has gone since (removed at the stop this event was queued
      // behind, a one-shot another thread spent). Back onto the instruction;
      // handed on as "not our breakpoint" it killed the program. Ahead of the
      // pause test: a pause asked for while such a trap is queued must not
      // take it for the break-in, which is never rewound.
      if (BpIdx < 0) and LateTrapOfARemovedBreakpoint(Ev.dwThreadId, BpVA) then begin
        RewindLateBreakpointTrap(Ev.dwThreadId, BpVA, 'BP');
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
        Exit;
      end;

      // Pause-button breakpoint injected by DebugBreakProcess: no INT3 to restore.
      // RIP is already at BpVA+1 (past the injected INT3); do NOT rewind.
      if FPauseRequested and (BpIdx < 0) then begin
        FPauseRequested := False;
        // The INT3 is on the injected thread; that thread's event is what must be
        // released to resume, but it has no user stack. Report a real user thread
        // (the main thread) so the pause shows a usable location/stack/locals (F1).
        FStopEventTid := Ev.dwThreadId;
        FStoppedTid   := PickPauseReportTid(Ev.dwThreadId);
        DapLog(Format('Pause break at $%x eventTid=%d reportTid=%d',
          [BpVA, Ev.dwThreadId, FStoppedTid]));
        ReportStopped(srPause, BpVA);
        Exit;
      end;

      if BpIdx < 0 then begin
        // Not our BP -- let the process handle it. While probes are armed the
        // user is also told, once per address: it can be one of OUR bytes that
        // the program copied somewhere no table knows.
        if FPatchMap.ArmedCount > 0 then
          NoticeForeignBreakpointInstruction(BpVA);
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_EXCEPTION_NOT_HANDLED);
        Exit;
      end;

      var BP := FBreakpoints[BpIdx];
      // Restore the original byte and rewind RIP. The removal is transient and
      // covers every record at the address: the thread is parked on the byte
      // and runs the real instruction next, whoever else shares it.
      SuspendInt3At(BpVA);
      SetRIP(Ev.dwThreadId, BpVA);
      FStoppedTid := Ev.dwThreadId;

      if BP.IsOneShot then begin
        FBreakpoints.Delete(BpIdx);
        // The one-shot of another thread's run past a `rep` (its own thread's
        // hit ended the run above): stepped off, and planted again for it. The
        // single step decides nothing -- unless this thread is single-stepping
        // a step of its own, whose next instruction it is.
        if BP.RunPast then begin
          var Again := Default(TBreakpointRec);
          Again.VA        := BpVA;
          Again.IsOneShot := True;
          Again.RunPast   := True;
          FBreakpoints.Add(Again);
          ArmPendingRearm(Ev.dwThreadId, BpVA, not SingleStepDecidesStepOf(Ev.dwThreadId));
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // The entry point of a module that was not relocated at its load
        // event: it is now, and none of its code has run.
        if FRelocationWatch.ContainsKey(BpVA) then begin
          ModuleReachedItsEntryPoint(BpVA);
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // Instruction granularity: the one-shot planted past a `call` / a
        // `rep`-prefixed instruction, or at a step-out's return address.
        if (FStepMode = smInstr) and (BpVA = FStepOverVA) then begin
          if not InstrStepLandedAt(BpVA, Ev.dwThreadId) then begin
            // A deeper recursive incarnation reached the same address (or
            // another thread did): step off it, re-arm, and keep running.
            RearmStepBpAfterForeignHit(BpVA, Ev.dwThreadId);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Exit;
          end;
          EndInstructionStep;
          ReportStopped(srStep, BpVA);
          Exit;
        end;
        // Step at an exception stop: a one-shot planted on a PROVEN handler
        // block fired, which means the exception really did reach that block.
        // Nothing else can end this step -- it has no line condition and no
        // trap flag.
        if ExcStepBlock(BpVA) then begin
          if not ExcStepLandedAt(BpVA, Ev.dwThreadId) then begin
            // Another thread reached the same block with its own exception.
            // Threads are deliberately NOT frozen for this step (the unwind
            // takes the memory manager's locks), so this is reachable and must
            // leave the step armed for the thread that owns it.
            RearmStepBpAfterForeignHit(BpVA, Ev.dwThreadId);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Exit;
          end;
          EndExceptionStep;
          ReportStopped(srStep, BpVA);
          Exit;
        end;
        // Range-based step-over: a transient step BP fired.
        var IsStepBp := False;
        for var SV in FStepBpVAs do
          if SV = BpVA then begin IsStepBp := True; Break; end;
        if (FStepMode = smOver) and IsStepBp then begin
          // Another thread reached a transient step breakpoint: the threads are
          // no longer frozen while a callee runs, so this is reachable. Step it
          // off, re-arm, and leave the step to the thread that owns it.
          if StepTargetHitByOtherThread(Ev.dwThreadId) then begin
            RearmStepBpAfterForeignHit(BpVA, Ev.dwThreadId);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Exit;
          end;
          if BpVA = FStepResumeVA then begin
            // The run-to-return resume BP: we are back in the stepped function
            // just after a call (or returned from a recursive self-call).
            // RECURSION: a deeper incarnation returns to this SAME address. Its
            // RSP is below the stepped frame's, so treat that hit as not-ours --
            // re-arm the one-shot BP and keep running full speed. Without this
            // the step reported the correct next LINE while execution sat several
            // frames deeper, and every local came from the wrong incarnation.
            if (FStepResumeSP <> 0) and
               (CurrentRSP(Ev.dwThreadId) < FStepResumeSP) then begin
              // The thread is parked ON the breakpoint with its original byte
              // restored, so it must be stepped off before the INT3 goes back
              // (an immediate re-plant re-traps on the same instruction and
              // never progresses -- measured while building instruction
              // stepping, on the identical guard).
              RearmStepBpAfterForeignHit(BpVA, Ev.dwThreadId);
              ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
              Exit;
            end;
            LandOnStepResume(Ev, BpVA);
            Exit;
          end;
          // A raise-catch BP: a raise unwound into the function's handler.
          // That handler line is where the step-over lands.
          FStepResumeVA   := 0;
          FStepResumeSP   := 0;
          FStepRaiseArmed := False;
          ClearStepBps;
          FStepMode := smNone;
          ReportStopped(srStep, BpVA);
          Exit;
        end;
        // If this was a step-over/step-out target: report step -- for the
        // thread being stepped. Another thread returning through the same
        // address is stepped off it and the one-shot re-armed.
        if (FStepMode in [smOver, smOut]) and (BpVA = FStepOverVA) then begin
          if StepTargetHitByOtherThread(Ev.dwThreadId) then begin
            RearmStepBpAfterForeignHit(BpVA, Ev.dwThreadId);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Exit;
          end;
          LandOnStepTarget(BpVA, Ev.dwThreadId);
          Exit;
        end;
        if FStopAtEntry then begin
          FStopAtEntry := False;
          ReportStopped(srEntry, BpVA);
          Exit;
        end;
      end else begin
        ArmPendingRearm(Ev.dwThreadId, BpVA, False);
        // A one-shot that shares the address (a user breakpoint set on a
        // step's target while the step was in flight) is spent by this hit:
        // the persistent record decides the landing below, exactly as when it
        // was there first and PlantStepBp planted nothing.
        var Spent := FindOneShotByVA(BpVA);
        while Spent >= 0 do begin
          FBreakpoints.Delete(Spent);
          Spent := FindOneShotByVA(BpVA);
        end;
        // The same for the one-shot on a watched entry point, when a user
        // breakpoint sits on that very address.
        if FRelocationWatch.ContainsKey(BpVA) then
          ModuleReachedItsEntryPoint(BpVA);
        // The end of this thread's run past a `rep` for the step in flight
        // (FinishRunPastAt): the breakpoint sits on the instruction after the
        // `rep`, and the step lands here as its single step would have, before
        // the breakpoint's instruction runs. Not put to the host, like any
        // step that lands on a breakpoint. Asked, a logpoint or a false
        // condition continued the hit, and the re-arm's single step was judged
        // one instruction late.
        if RunStepLanded then begin
          var Landing := Ev;
          Landing.Exception.ExceptionRecord.ExceptionAddress := Pointer(BpVA);
          JudgeSingleStepLanding(Landing, BpVA);
          Exit;
        end;
        // A persistent breakpoint already occupied an instruction step's resume
        // address, so PlantStepBp left it alone and the hit arrives here instead
        // of on the one-shot path. Same landing, same guards.
        var InstrStepLanded := InstrStepLandedAt(BpVA, Ev.dwThreadId);
        // The same, for a step to an exception handler whose block already
        // carried a user breakpoint: PlantStepBp leaves an occupied address
        // alone, so the hit arrives here. The landing is the same one.
        var ExcStepLanded := ExcStepLandedAt(BpVA, Ev.dwThreadId);
        // A user breakpoint at the step's own target, hit by the stepped
        // thread, is the step landing; hit by another thread it is that
        // thread's breakpoint and goes through the ordinary path.
        var StepTargetLanded := (FStepMode in [smOver, smOut]) and (BpVA = FStepOverVA) and
          not StepTargetHitByOtherThread(Ev.dwThreadId);
        // Conditional / hit-count / log-point support: bump the hit counter of
        // every breakpoint at this address, then ask the host (DapServer)
        // whether this hit should actually surface as a user-visible stop. The
        // callback may emit an `output` event (log-points) and/or evaluate the
        // condition. When it returns False, we keep the trap-step / re-arm
        // machinery running but bypass ReportStopped so VS Code never sees the
        // stop. A step that landed here is never put to the host.
        var ShouldStop := PersistentHitStops(BpVA, Assigned(FOnBpHit) and
          not InstrStepLanded and not ExcStepLanded and not StepTargetLanded);
        if not ShouldStop then begin
          // A condition or log message that called a function left its result
          // behind exactly like an evaluation at a real stop, and this hit
          // resumes without passing through the command queue.
          ReleaseSyntheticCallLeftovers;
          // At the resume address of a range step over: the step's landing.
          if StepResumeLandsOnBreakpoint(BpVA, Ev.dwThreadId) then begin
            LandOnStepResume(Ev, BpVA);
            Exit;
          end;
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        if InstrStepLanded then begin
          EndInstructionStep;
          ReportStopped(srStep, BpVA);
        end else if ExcStepLanded then begin
          EndExceptionStep;
          ReportStopped(srStep, BpVA);
        end else if StepTargetLanded then
          LandOnStepTarget(BpVA, Ev.dwThreadId)
        else begin
          // A user breakpoint interrupted an in-flight step-over (e.g. a BP
          // inside a stepped-over callee): drop the transient resume BP so it
          // never leaks into later execution.
          if FStepMode = smOver then begin
            ClearStepBps;
            FStepResumeVA   := 0;
            FStepResumeSP   := 0;
            FStepRaiseArmed := False;
            FStepMode := smNone;
          end;
          // The same, for an instruction step: a breakpoint anywhere inside the
          // callee being stepped over pre-empts it, and its one-shot must not
          // survive into later execution.
          if FStepMode = smInstr then
            EndInstructionStep;
          ReportStopped(srBreakpoint, BpVA);
        end;
        Exit;
      end;

      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
    end;

    EXCEPTION_SINGLE_STEP, STATUS_WX86_SINGLE_STEP:
    begin
      FStoppedTid := Ev.dwThreadId;

      // A hardware watchpoint hit is delivered as a SINGLE-STEP exception -- the
      // very event everything below consumes -- and the exception code does not
      // distinguish the two. DR6 does, and nothing else can: B0..B3 name the
      // slot that fired, BS says the trap flag caused this trap. Reading it
      // also CLEARS it; leaving stale bits would make every later step look
      // like a watchpoint hit.
      var Trap := TakeDebugTrapCause(Ev.dwThreadId);
      if Trap.FiredSlots <> 0 then begin
        // The instruction that wrote can be a displaced one, run in a
        // trampoline: the report names the program's address.
        var ReportAddr := ExcAddr;
        var IgnoreSp: UInt64 := 0;
        MapOutOfTrampoline(ReportAddr, IgnoreSp);
        RecordWatchpointHit(Ev.dwThreadId, Trap.FiredSlots, ReportAddr);
        if not Trap.TrapFlagStep then begin
          // A watched cell was written while the target was running free: no
          // step of ours completed here.
          if FStepMode = smNone then begin
            // Nothing owns this thread right now (a plain Continue, not a
            // step) -- this is a genuine, user-visible stop. Increment 2/3
            // deliberately locked in the OTHER case below (a hit during an
            // in-flight step must not redirect it, see
            // RunWatchpointHitDuringStepIsNotAStepCompletion); this is that
            // rule's complement.
            FStoppedTid := Ev.dwThreadId;
            ReportStopped(srDataBreakpoint, ReportAddr);
            Exit;
          end;
          // A step (or its own resume/re-arm machinery) is in flight and
          // still owns this thread -- the honest thing is to resume and
          // leave it exactly as it was; its own resume breakpoint still owns
          // it. The hit is already recorded above.
          //
          // The trap flag is deliberately NOT touched on the way out: BS was
          // clear, so it was already off, and writing the thread context here
          // would be a needless round-trip on a thread that is running free.
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // BS as well: one instruction both completed our step and tripped the
        // watchpoint. Fall through so the step still finishes normally.
      end;
      SetTrapFlag(Ev.dwThreadId, False);

      var StepPending: TPendingRearm;
      if FPendingRearms.TryGetValue(Ev.dwThreadId, StepPending) then begin
        // A `rep` string instruction under the breakpoint: the single step
        // retired ONE iteration and the thread still stands on it. Planted
        // again now, the byte stopped the breakpoint once per iteration; the
        // thread runs on to the instruction after it instead, where the
        // re-arm completes and the landing is judged (StartRunPast,
        // FinishRunPastAt). The byte stays away meanwhile, and the other
        // threads held.
        var RepLength := 0;
        if ExcAddr = StepPending.VA then
          RepLength := RepStringLengthAt(ExcAddr);
        if RepLength > 0 then begin
          {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
          StartRunPast(Ev.dwThreadId, ExcAddr, ExcAddr + UInt64(RepLength), True);
          {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // Re-arm persistent BP (only the owning thread's trap-step re-arms; a
        // single-step from a different thread being stepped must fall through to
        // its own step handling and leave every other thread's pending re-arm
        // intact).
        FPendingRearms.Remove(Ev.dwThreadId);
        RearmInt3At(StepPending.VA);
        // The trap existed ONLY to move the thread off a transient step
        // breakpoint that fired for someone else; it decided nothing. Whatever
        // step is in flight still owns the thread through its own (now
        // re-planted) breakpoint, so resume without touching its state.
        if StepPending.StepOffOnly then begin
          ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
          Exit;
        end;
        // Otherwise this single step re-armed the breakpoint AND ran the first
        // instruction of what the thread is doing: a continue, or the step in
        // flight, which started on that address (or met a breakpoint that does
        // not stop on its way). Its landing is judged below exactly as the
        // landing of any other single step in that mode. It used to be passed
        // over -- a step into simply set the trap flag again -- so a step into
        // from a breakpoint on a line of one instruction skipped the next line,
        // and on x86 a step into from a line that starts with a call came out
        // one call level too deep (the callee's first instruction, a call in a
        // routine without locals, ran unjudged).
      end;
      JudgeSingleStepLanding(Ev, ExcAddr);
    end;

    MS_VC_EXCEPTION:
    begin
      // Debugger protocol traffic, not a program error: the thread is telling
      // us its name. Consume it, record the name and resume with DBG_CONTINUE
      // (which dismisses the exception, exactly as RaiseException's caller
      // expects). Deliberately handled BEFORE the filter/rule machinery: it
      // must never surface as a stop, not even with the `all` first-chance
      // filter on, and no user rule may turn it into one.
      CaptureAnnouncedThreadName(Ev);
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
      Exit;
    end;

  else
    // Any other exception: surface it (or not) according to the user's
    // exception-filter selection. Filter set is initialised to the
    // legacy hardcoded defaults (Delphi + AV + Unhandled), so behaviour
    // is unchanged unless the user toggles filters via the DAP
    // `setExceptionBreakpoints` request.
    begin
      FStoppedTid := Ev.dwThreadId;
      var IsSecondChance  := Ev.Exception.dwFirstChance = 0;
      var IsAV            := Code = EXCEPTION_ACCESS_VIOLATION;
      var IsDelphiRaise   := Code = $0EEDFADE;
      // Read the Delphi class name early so we can apply the per-class
      // refinement when both the `delphi` filter is on AND a non-empty
      // class list was configured.
      var DelphiClassName: string := '';
      // Athens 36 Win64 RTL packs 8 ULONG_PTRs into ExceptionInformation;
      // info[1] holds the exception OBJECT pointer (info[0] is a fixed
      // small offset whose meaning isn't decoded). Older Delphi RTL kept
      // the object at info[0]; we try [1] first and fall back to [0]
      // for compatibility with pre-Athens binaries.
      var DelphiMessage: string := '';
      FExceptionObjAddr := 0;
      if IsDelphiRaise then begin
        // The object pointer is at info[1] on Athens, info[0] on older RTL.
        // Whichever yields a class name is the real object; read its message too.
        var ObjAddr: UInt64 := 0;
        if Ev.Exception.ExceptionRecord.NumberParameters >= 2 then begin
          ObjAddr         := Ev.Exception.ExceptionRecord.ExceptionInformation[1];
          DelphiClassName := ReadDelphiExceptionClass(ObjAddr);
        end;
        if (DelphiClassName = '') and (Ev.Exception.ExceptionRecord.NumberParameters >= 1) then begin
          ObjAddr         := Ev.Exception.ExceptionRecord.ExceptionInformation[0];
          DelphiClassName := ReadDelphiExceptionClass(ObjAddr);
        end;
        if DelphiClassName <> '' then begin
          DelphiMessage     := ReadDelphiExceptionMessage(ObjAddr);
          FExceptionObjAddr := ObjAddr;  // expose as the $exception pseudo-local
        end;
      end;

      var DelphiClassMatches: Boolean := True;
      if IsDelphiRaise and (FDelphiClassFilter <> '') then begin
        DelphiClassMatches := False;
        for var Want in TArray<string>(FDelphiClassFilter.Split([',', ';'])) do
          if SameText(Trim(Want), DelphiClassName) then begin
            DelphiClassMatches := True;
            Break;
          end;
      end;

      // Decode the class/message/description unconditionally -- needed for rule
      // matching, console logging, and the stop UI alike.
      var ExcClass   := Format('Exception 0x%.8x', [Code]);
      var ExcMessage := DelphiMessage;
      if IsDelphiRaise then begin
        if DelphiClassName <> '' then
          ExcClass := DelphiClassName
        else
          ExcClass := Format('Delphi exception at $%x', [ExcAddr]);
      end else if IsAV then begin
        ExcClass := 'EAccessViolation';
        // AV info: [0] = 0 read / 1 write / 8 DEP, [1] = faulting address.
        if Ev.Exception.ExceptionRecord.NumberParameters >= 2 then begin
          var RW := Ev.Exception.ExceptionRecord.ExceptionInformation[0];
          var Verb := 'accessing';
          if      RW = 0 then Verb := 'reading'
          else if RW = 1 then Verb := 'writing';
          ExcMessage := Format('Access violation at $%x %s address $%x',
            [ExcAddr, Verb, Ev.Exception.ExceptionRecord.ExceptionInformation[1]]);
        end else
          ExcMessage := Format('Access violation at $%x', [ExcAddr]);
      end else if IsSecondChance then
        ExcClass := Format('Second-chance exception 0x%.8x', [Code]);
      FLastExceptionClass    := ExcClass;
      FLastExceptionMessage  := ExcMessage;
      FLastExcIsDelphiRaise  := IsDelphiRaise;
      // Combined summary for the stop UI: "Class: Message" when a message exists.
      var ExcDesc := ExcClass;
      if ExcMessage <> '' then
        ExcDesc := ExcClass + ': ' + ExcMessage;
      FLastExceptionDesc := ExcDesc;

      // Filter selection is the fallback when no rule matches.
      var FilterStop :=
        (IsSecondChance and (efUnhandled       in FExceptionFilters)) or
        ((not IsSecondChance) and (
          (IsDelphiRaise  and (efDelphi          in FExceptionFilters)
                          and DelphiClassMatches) or
          (IsAV           and (efAccessViolation in FExceptionFilters)) or
          (efAllFirstChance in FExceptionFilters)));

      // Rule engine: a matching rule's action overrides the filter decision.
      var EffAction: TExceptionAction;
      if FilterStop then EffAction := eaBreak else EffAction := eaIgnore;
      var RaiseUnit := '';
      var RaiseLine := 0;
      var HasRaiseSite := False;
      if Length(FExceptionRules) > 0 then begin
        if RulesNeedRaiseSite(FExceptionRules) then
          HasRaiseSite := RaiseSiteLocation(RaiseUnit, RaiseLine);
        // Runtime class + ancestors for `classIs`; a non-Delphi exception has no
        // object, so its chain is just the synthetic class name.
        var ClassChain: TArray<string>;
        if IsDelphiRaise and (FExceptionObjAddr <> 0) then
          ClassChain := ReadDelphiExceptionClassChain(FExceptionObjAddr);
        if Length(ClassChain) = 0 then
          ClassChain := [ExcClass];
        // The raw Win32 code is passed too: it is the only criterion that can
        // match a native exception (no Delphi object, so no class / message).
        var RuleAction: TExceptionAction;
        if MatchExceptionRules(FExceptionRules, ClassChain, ExcMessage,
             RaiseUnit, HasRaiseSite, RaiseLine, Code, RuleAction) then
          EffAction := RuleAction;
      end;

      DapLog(Format('Exception 0x%.8x at $%x (firstChance=%d) -> %s [%s]',
        [Code, ExcAddr, Ev.Exception.dwFirstChance, ExcDesc,
         ExceptionActionToStr(EffAction)]));

      if EffAction = eaBreak then begin
        if Assigned(FOnOutput) then
          FOnOutput(Format('[Exception] %s at $%x', [ExcDesc, ExcAddr]));
        // An exception surfaced while a step-over was in flight: abandon the
        // step and drop any transient resume BP so it cannot fire spuriously
        // after the stack unwinds past it.
        if FStepMode = smOver then begin
          ClearStepBps;
          FStepResumeVA   := 0;
          FStepResumeSP   := 0;
          FStepRaiseArmed := False;
          FStepMode := smNone;
        end;
        // Same for an instruction step: once the stack unwinds past the resume
        // address, its one-shot can only fire somewhere unrelated.
        if FStepMode = smInstr then
          EndInstructionStep;
        // A step to the handler was in flight and an exception arrived instead
        // of the handler block. Either way the step is over -- its one-shots
        // must not survive into later execution. When it is the SAME exception
        // at the SAME address, the step made NO progress, and saying so once is
        // the whole difference between this and the reported symptom, where the
        // same exception refired forever with nothing naming the cause.
        if FStepMode = smToHandler then begin
          if (Code = FExcStepFromCode) and (ExcAddr = FExcStepFromVA) then begin
            FLastStepNote := Format('the step to %s made no progress: %s re-fired at ' +
              'the same address ($%x). The step has been abandoned; the handler was ' +
              'not reached.', [FExcStepDesc, ExcClass, ExcAddr]);
            if Assigned(FOnOutput) then
              FOnOutput('[Step] ' + FLastStepNote);
            DapLog('StepToExceptionHandler ABANDONED: ' + FLastStepNote);
          end;
          EndExceptionStep;
        end;
        FLastExceptionAddr := ExcAddr;
        FLastExceptionCode := Code;
        ReportStopped(srException, ExcAddr);
        // Keep the exception pending so the program's own try/except handles it.
        // FPendingContinueStatus is also set here so ckContinue/step use the right status.
        FPendingContinueStatus := DBG_EXCEPTION_NOT_HANDLED;
        ContinueStatus         := DBG_EXCEPTION_NOT_HANDLED;
      end else begin
        // ignore / log / logStack: do not pause; resume after optional logging.
        if EffAction in [eaLog, eaLogStack] then
          ReportLoggedException(Ev, EffAction, ExcClass, ExcMessage, HasRaiseSite, RaiseUnit, RaiseLine);
        // If a step-over is running over a call (resume BP planted) and this is
        // a real unwinding exception, the raise will not return to the call's
        // return address -- it lands in this function's except/finally handler.
        // Arm one-shot BPs on every line of the stepped function so the step
        // lands on the handler instead of running free. Done once per step and
        // only for genuine unwinds (Delphi raise / access violation).
        if (FStepMode = smOver) and (FStepResumeVA <> 0) and
           (not FStepRaiseArmed) and (IsDelphiRaise or IsAV) then begin
          PlantInFuncStepBps;
          FStepRaiseArmed := True;
        end;
        // Pass through so the process's own handler runs. Without this, any such
        // event leaves the process permanently suspended.
        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_EXCEPTION_NOT_HANDLED);
      end;
    end;
  end;
end;

procedure TWinDebugger.Launch(const CommandLine, WorkingDir: string; StopAtEntry, CaptureStdio: Boolean);
begin
  FStopAtEntry  := StopAtEntry;
  FFirstBreak   := False;
  FKillOnDetach := True;  // launch mode: we own the process; kill on disconnect.
  // No window / console flags on either path: the adapter must not interfere
  // with the debuggee's UI in any way (an SW_HIDE once meant for a console hid
  // VCL main forms instead). GUI debuggees show their forms as usual; their own
  // subsystem decides whether a console is allocated.
  if CaptureStdio then begin
    LaunchWithCapturedStdio(CommandLine, WorkingDir);
    Exit;
  end;
  var Startup := Default(TStartupInfo);
  Startup.cb := SizeOf(Startup);
  CreateDebuggeeProcess(CommandLine, WorkingDir, False, 0, Startup);
end;

// A console debuggee shares this process's console, and when it is given no
// standard handles of its own Windows hands it DUPLICATES of this process's --
// even with bInheritHandles = False. Here those are the DAP / MCP protocol
// channel. Measured with DevTools\McpStdioProbe: a reply written after the
// debuggee's unterminated "DUnitX - [..." line reached the client glued to it, as
// one line it could not parse, so continue_and_wait never returned; and the
// debuggee's ReadFile on stdin took the first 64 bytes of the client's next
// request, which then never got a reply either. A GUI debuggee receives none of
// this process's standard handles, which is why the session asks for a capture
// only for console images.
//
// So the debuggee gets handles of its own. Stdin reads the NUL device: a read
// returns end-of-file at once instead of waiting for input nobody can type.
// Stdout and stderr share one pipe, whose read end DrainDebuggeeStdio forwards as
// program output. Only those two handles are inherited
// (PROC_THREAD_ATTRIBUTE_HANDLE_LIST): a plain bInheritHandles = True would also
// pass every other inheritable handle of this process, the protocol pipes
// included, and a debuggee holding a copy of our stdout would keep the client
// from ever seeing it close.
procedure TWinDebugger.LaunchWithCapturedStdio(const CommandLine, WorkingDir: string);
begin
  var Inheritable := Default(TSecurityAttributes);
  Inheritable.nLength        := SizeOf(Inheritable);
  Inheritable.bInheritHandle := True;
  var NulInput := CreateFile('NUL', GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE,
    @Inheritable, OPEN_EXISTING, 0, 0);
  if NulInput = INVALID_HANDLE_VALUE then
    RaiseLastOSError;
  try
    var PipeRead, PipeWrite: THandle;
    if not CreatePipe(PipeRead, PipeWrite, @Inheritable, DEBUGGEE_STDIO_PIPE_SIZE) then
      RaiseLastOSError;
    try
      SetHandleInformation(PipeRead, HANDLE_FLAG_INHERIT, 0);
      CreateDebuggeeWithStdHandles(CommandLine, WorkingDir, NulInput, PipeWrite);
    except
      CloseHandle(PipeRead);
      CloseHandle(PipeWrite);
      raise;
    end;
    // The debuggee has its own copy of the write end. Ours has to go, or the pipe
    // could never report that every writer is gone.
    CloseHandle(PipeWrite);
    FStdioRead := PipeRead;
  finally
    CloseHandle(NulInput);
  end;
end;

// Forwards what a captured debuggee wrote to stdout / stderr since the last call
// as program output, through OnOutput like OutputDebugString text. Never blocks:
// PeekNamedPipe says how much is waiting. ProcessOneEvent calls it before it
// dispatches each debug event, while the whole debuggee is suspended, so text
// written before a stop is reported ahead of the stop, in the order a console
// shows it.
procedure TWinDebugger.DrainDebuggeeStdio;
const
  // Bounds one call while the debuggee runs and keeps writing.
  MAX_BYTES_PER_DRAIN = 1024 * 1024;
begin
  var Drained: Int64 := 0;
  while (FStdioRead <> 0) and (Drained < MAX_BYTES_PER_DRAIN) do begin
    var Waiting: DWORD := 0;
    if not PeekNamedPipe(FStdioRead, nil, 0, nil, @Waiting, nil) then begin
      // Every writer is gone: the debuggee and any child that inherited its handles.
      FinishDebuggeeStdio;
      Exit;
    end;
    if Waiting = 0 then
      Exit;
    var Chunk: TBytes;
    SetLength(Chunk, Waiting);
    var BytesRead: DWORD := 0;
    if not ReadFile(FStdioRead, Chunk[0], Waiting, BytesRead, nil) then
      Exit;
    if BytesRead = 0 then
      Exit;
    SetLength(Chunk, BytesRead);
    Inc(Drained, BytesRead);
    EmitDebuggeeStdio(FStdioPending + Chunk, False);
  end;
end;

// Reports captured bytes as text. Unless Final, the bytes of a UTF-8 sequence the
// read cut off are held back and prepended to the next read.
procedure TWinDebugger.EmitDebuggeeStdio(const Bytes: TBytes; Final: Boolean);
begin
  var Complete := Length(Bytes);
  if not Final then
    Dec(Complete, IncompleteUtf8TailLength(Bytes));
  FStdioPending := Copy(Bytes, Complete, Length(Bytes) - Complete);
  if Complete = 0 then
    Exit;
  ReportProgramOutput(DecodeDebuggeeText(Copy(Bytes, 0, Complete)));
end;

// The one way out for what the program writes (OutputDebugString, captured
// stdout / stderr). While a synthetic call runs it is held, not reported: the
// call's pump has to keep reading it -- a console debuggee blocks in WriteFile
// once its pipe is full -- but the evaluation that made the call is still in
// progress, and its result must not be overtaken by the program's text.
procedure TWinDebugger.ReportProgramOutput(const Text: string);
begin
  if Text = '' then
    Exit;
  if FProgramOutputHoldDepth > 0 then begin
    FHeldProgramOutput := FHeldProgramOutput + [Text];
    Exit;
  end;
  if Assigned(FOnOutput) then
    FOnOutput(Text);
end;

// Reports what was held during a synthetic call, in the order it was produced.
procedure TWinDebugger.ReleaseHeldProgramOutput;
begin
  var Held := FHeldProgramOutput;
  FHeldProgramOutput := nil;
  for var Text in Held do
    ReportProgramOutput(Text);
end;

// The capture is over (every writer is gone, or the debuggee exited): reports the
// bytes still held back for an unfinished UTF-8 sequence, then releases the pipe.
procedure TWinDebugger.FinishDebuggeeStdio;
begin
  if FStdioRead = 0 then
    Exit;
  var Held := FStdioPending;
  ReleaseDebuggeeStdio;
  if Length(Held) > 0 then
    EmitDebuggeeStdio(Held, True);
end;

// Closes the pipe and drops held-back bytes WITHOUT reporting anything: this runs
// during teardown too, when the session behind OnOutput may already be gone.
procedure TWinDebugger.ReleaseDebuggeeStdio;
begin
  FStdioPending := nil;
  if FStdioRead = 0 then
    Exit;
  CloseHandle(FStdioRead);
  FStdioRead := 0;
end;

// Enable SeDebugPrivilege in the current process token so DebugActiveProcess
// can attach to processes the user owns (the default DACL grants access only
// when the caller's token has this privilege enabled). Best effort -- if the
// privilege isn't held by the user (standard user with no policy grant) the
// call succeeds silently and the subsequent DebugActiveProcess will fail
// with Access Denied as before.
procedure EnableDebugPrivilege;
const
  SE_DEBUG_NAME = 'SeDebugPrivilege';
var
  Tok: THandle;
  Luid: TLargeInteger;
  Tp:   TTokenPrivileges;
begin
  if not OpenProcessToken(GetCurrentProcess,
       TOKEN_ADJUST_PRIVILEGES or TOKEN_QUERY, Tok) then Exit;
  try
    if not LookupPrivilegeValue(nil, SE_DEBUG_NAME, Luid) then Exit;
    Tp.PrivilegeCount := 1;
    Tp.Privileges[0].Luid       := Luid;
    Tp.Privileges[0].Attributes := SE_PRIVILEGE_ENABLED;
    AdjustTokenPrivileges(Tok, False, Tp, 0, PTokenPrivileges(nil)^,
      PCardinal(nil)^);
  finally
    CloseHandle(Tok);
  end;
end;

procedure TWinDebugger.SetStopAfterAttach(Value: Boolean);
begin
  FStopAfterAttach := Value;
end;

procedure TWinDebugger.Attach(ProcessId: Cardinal; KillOnDetach: Boolean);
begin
  // StopAtEntry is meaningless for an existing process -- it's already past
  // entry. The kernel injects an initial INT3 right after attach completes;
  // the regular `not FFirstBreak` path treats it as a benign synchronous
  // breakpoint (ApplyAllBreakpoints + continue) and surfaces no stop for it,
  // unless FStopAfterAttach asks for one (srAttach).
  FStopAtEntry  := False;
  FFirstBreak   := False;
  FAttached     := True;
  FKillOnDetach := KillOnDetach;
  EnableDebugPrivilege;
  if not DebugActiveProcess(DWORD(ProcessId)) then
    RaiseLastOSError;
  // Default Windows behaviour kills the debuggee if the debugger exits
  // without an orderly detach (e.g. adapter crash). With KillOnDetach=False
  // the user wants the target to survive a disconnect, so flip the flag so
  // an abnormal adapter death does NOT take down the attached process.
  if not KillOnDetach then
    DebugSetProcessKillOnExit(False);
  // CREATE_PROCESS_DEBUG_EVENT arrives shortly with the process handle and
  // thread handles for every existing thread, followed by LOAD_DLL events
  // for every already-loaded module. Same code paths as launch handle them.
end;

procedure TWinDebugger.ProcessOneEvent;
begin
  try
    ProcessCommandsAndOneEvent;
  except
    on E: Exception do begin
      // Whatever raised -- the handler of the event just read, or the command
      // that was resuming a stop -- must not leave a debug event outstanding:
      // the debuggee stays suspended until it is continued. The exception
      // still goes to the caller, which reports it (TDebugSession.PumpGuarded).
      try
        ContinueEventAfterAFailedHandler(E.ClassName + ': ' + E.Message);
      except
        on Second: Exception do
          DapLog(Format('Continuing the debug event of a failed handler raised %s: %s',
            [Second.ClassName, Second.Message]));
      end;
      raise;
    end;
  end;
end;

procedure TWinDebugger.ProcessCommandsAndOneEvent;
var
  Ev: TDebugEvent;
  ContStatus: DWORD;
begin
  // Module events a synthetic call saw, before anything else: before the
  // commands (a repost they cause is planted below) and before the next event
  // (the module may be loaded again).
  if FModuleEventsSeenInCall.Count > 0 then
    DeliverModuleEventsSeenInCalls;
  ProcessCommandQueue;
  CheckSymbolWait;

  if not WaitForDebugEvent(Ev, 10) then begin
    // A running console debuggee blocks in WriteFile once its pipe is full.
    DrainDebuggeeStdio;
    // Nothing runs while a step waits for symbols: nobody can be blocked on a
    // thread the step froze, and no owner of a re-arm is late.
    if FSymbolWait.Active then
      Exit;
    CheckStepIsolation;
    CheckRearmHoldWatchdog;
    Exit;
  end;
  NoteEventInHand(Ev);
  // An owner the hold's watchdog gave up on is held for again from its next
  // event on.
  if FRearmExemptOwners.Count > 0 then
    FRearmExemptOwners.Remove(Ev.dwThreadId);
  // What the debuggee wrote before this event is reported ahead of it.
  DrainDebuggeeStdio;
  if Assigned(DebugEventHookForTests) then
    DebugEventHookForTests(Ev, False);

  ContStatus := DBG_CONTINUE;
  case Ev.dwDebugEventCode of
    CREATE_PROCESS_DEBUG_EVENT: HandleCreateProcess(Ev);
    CREATE_THREAD_DEBUG_EVENT:  HandleCreateThread(Ev);
    EXIT_THREAD_DEBUG_EVENT:    HandleExitThread(Ev);
    EXIT_PROCESS_DEBUG_EVENT:   HandleExitProcess(Ev);
    OUTPUT_DEBUG_STRING_EVENT:  HandleOutputDbgString(Ev);
    EXCEPTION_DEBUG_EVENT:      HandleException(Ev, ContStatus);
    LOAD_DLL_DEBUG_EVENT: begin
      HandleLoadDll(Ev);
      // HandleLoadDll -> OnDllLoaded may post ckSetBreakpoints for specs
      // that resolve into the just-loaded module. Plant them NOW, while
      // the debuggee is still suspended at this event, so the int3 is in
      // place before the module's init code can run past the BP.
      DrainBreakpointCommands;
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
    end;
    UNLOAD_DLL_DEBUG_EVENT: begin
      HandleUnloadDll(Ev);
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
    end;
  else
    ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, ContStatus);
  end;
end;

function TWinDebugger.GetStackFrames: TArray<TStackFrame>;
begin
  Result := GetStackFrames(FStoppedTid);
end;

procedure TWinDebugger.ModuleMapChanged(Base: UInt64);
begin
  // Nothing kept: the x64 walk reads unwind data through dbghelp, which is
  // told about every module event where the event is handled.
end;

procedure TWinDebugger.ForgetCachedFrames;
begin
  FCachedFramesTID := 0;
  FCachedFrames    := nil;
end;

// x64: dbghelp drives the unwind off .pdata, which is exact. It mutates its own
// context copy as it goes, so this owns a private one rather than borrowing the
// caller's.
function TWinDebugger.WalkRawFrames(TH: THandle; SeedPc, SeedSp, SeedFp: UInt64;
  MaxFrames: Integer): TArray<TRawStackFrame>;
var
  Ctx: TContext;
  SF:  TDbgStackFrame64;
begin
  SetLength(Result, 0);
  var IgnorePc, IgnoreSp, IgnoreFp: UInt64;
  if not FillStackWalkContext(TH, Ctx, IgnorePc, IgnoreSp, IgnoreFp) then
    Exit;

  SF := Default(TDbgStackFrame64);
  SF.AddrPC.Offset    := SeedPc;
  SF.AddrPC.Mode      := AddrModeFlat;
  SF.AddrFrame.Offset := SeedFp;
  SF.AddrFrame.Mode   := AddrModeFlat;
  SF.AddrStack.Offset := SeedSp;
  SF.AddrStack.Mode   := AddrModeFlat;

  BeginStackWalkReads;
  try
    while StackWalk64(StackWalkMachineType, FProcess, TH, SF, @Ctx,
        @StackWalkReadMemory, @SymFunctionTableAccess64, @SymGetModuleBase64, nil) do begin
      if SF.AddrPC.Offset = 0 then
        Break;
      var Raw := Default(TRawStackFrame);
      Raw.Origin := foDbgHelpWhole;
      Raw.PC := SF.AddrPC.Offset;
      // StackWalk64 updates Ctx to the unwound register state for THIS frame;
      // Ctx.Rbp is the frame's actual RBP, which the BPREL local / param offset
      // decode is relative to. SF.AddrFrame is unwind-defined and not a reliable
      // RBP for Delphi frames, so prefer Ctx.Rbp.
      if Ctx.Rbp <> 0 then
        Raw.FramePtr := Ctx.Rbp
      else
        Raw.FramePtr := SF.AddrFrame.Offset;
      // The same unwound state gives what a frame WITHOUT an rbp of its own
      // is addressed through (AdjustFrameBasesForLocals).
      Raw.StackPtr := Ctx.Rsp;
      Raw.Rdx      := Ctx.Rdx;
      Raw.NonVolatile[0] := Ctx.Rbx;
      Raw.NonVolatile[1] := Ctx.Rsi;
      Raw.NonVolatile[2] := Ctx.Rdi;
      Raw.NonVolatile[3] := Ctx.R12;
      Raw.NonVolatile[4] := Ctx.R13;
      Raw.NonVolatile[5] := Ctx.R14;
      Raw.NonVolatile[6] := Ctx.R15;
      Result := Result + [Raw];
      if Length(Result) >= MaxFrames then
        Break;
    end;
  finally
    EndStackWalkReads;
  end;
end;

procedure TWinDebugger.BeginStackWalkReads;
const
  WALK_PAGE_SLOTS = 64;
begin
  Inc(FWalkDepth);
  if FWalkDepth > 1 then
    Exit;
  if Length(FWalkPages) = 0 then
    SetLength(FWalkPages, WALK_PAGE_SLOTS);
  // A cache for ONE walk: between two walks the target may have run, and the
  // debugger may have written to it.
  for var I := 0 to High(FWalkPages) do
    FWalkPages[I].Loaded := False;
  GStackWalkEngine := Self;
end;

procedure TWinDebugger.EndStackWalkReads;
begin
  Dec(FWalkDepth);
  if FWalkDepth = 0 then
    GStackWalkEngine := nil;
end;

// What dbghelp reads during a stack walk: stack words, and the code at each
// return address. Served from whole pages read once per walk, with the
// program's bytes where a breakpoint is planted or a code patch is armed. A
// page that cannot be read fails the request at that page, with the bytes
// before it delivered -- what ReadProcessMemory itself does.
function TWinDebugger.StackWalkRead(VA: UInt64; Buf: Pointer; Size: DWORD;
  out Got: DWORD): Boolean;
const
  PAGE_SIZE = UInt64($1000);
begin
  Got := 0;
  if (FProcess = 0) or (Length(FWalkPages) = 0) then
    Exit(False);
  // dbghelp's i386 walker carries 32-bit addresses SIGN-extended to 64 bits
  // (a PC of $B5C34A23 came back as $FFFFFFFFB5C34A23, see GetStackFrames).
  // Read as it is, every address from $80000000 up of a large-address-aware
  // 32-bit target would fail. Only that exact pattern is folded back: any
  // other address above 4 GB is no address of a 32-bit process, and its read
  // fails as it should.
  if (TargetLayout.PointerSize = 4) and ((VA shr 32) = $FFFFFFFF) and (VA and $80000000 <> 0) then
    VA := VA and $FFFFFFFF;
  while Got < Size do begin
    {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
    var At := VA + Got;
    {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
    var PageVA := At and not (PAGE_SIZE - 1);
    var Slot := Integer((PageVA shr 12) and UInt64(High(FWalkPages)));
    if (not FWalkPages[Slot].Loaded) or (FWalkPages[Slot].Tag <> PageVA) then begin
      var Read: SIZE_T := 0;
      FWalkPages[Slot].Tag    := PageVA;
      FWalkPages[Slot].Loaded := True;
      FWalkPages[Slot].Valid  :=
        Winapi.Windows.ReadProcessMemory(FProcess, Pointer(PageVA), @FWalkPages[Slot].Data[0],
          PAGE_SIZE, Read) and (Read = PAGE_SIZE);
      if FWalkPages[Slot].Valid then
        OverlayProgramBytes(PageVA, @FWalkPages[Slot].Data[0], PAGE_SIZE);
    end;
    if not FWalkPages[Slot].Valid then
      Exit(False);
    var Ofs := Integer(At - PageVA);
    var Count := DWORD(PAGE_SIZE) - DWORD(Ofs);
    if Count > Size - Got then
      Count := Size - Got;
    Move(FWalkPages[Slot].Data[Ofs], PByte(NativeUInt(Buf) + Got)^, Count);
    Inc(Got, Count);
  end;
  Result := True;
end;

function TWinDebugger.RoutineIsLeaf(EntryVA: UInt64): Boolean;
const
  UNW_FLAG_CHAININFO = $04;
begin
  Result := False;
  if (EntryVA = 0) or not TargetLayout.Is64Bit then
    Exit;
  // dbghelp hands back a pointer into a buffer of its own: copy what is needed.
  var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, EntryVA);
  if RF = nil then
    Exit;
  var BeginRva := RF.BeginAddress;
  var UnwindRva := RF.UnwindInfoAddress;
  var ModBase: UInt64 := SymGetModuleBase64(FProcess, EntryVA);
  if (ModBase = 0) or (ModBase + BeginRva <> EntryVA) then
    Exit;
  // UNWIND_INFO: Version:3 Flags:5 | SizeOfProlog | CountOfCodes | FrameRegister:4 FrameOffset:4
  var Header: array[0..3] of Byte;
  if not ReadProcessMemoryAt(ModBase + UnwindRva, @Header[0], SizeOf(Header)) then
    Exit;
  var Version := Header[0] and 7;
  if (Version <> 1) and (Version <> 2) then
    Exit;
  if (Header[0] shr 3) and UNW_FLAG_CHAININFO <> 0 then
    Exit;
  Result := (Header[2] = 0) and (Header[3] and $0F = 0);
end;

function TWinDebugger.RoutineHasNoFramePointer(EntryVA: UInt64): Boolean;
var
  Code: array[0..23] of Byte;
begin
  // A leaf has no frame at all: the same offsets, from the rsp it was
  // entered with.
  if RoutineIsLeaf(EntryVA) then
    Exit(True);
  Result := False;
  // Read as code: a breakpoint or a probe on the entry must not hide it.
  var Got := Integer(ReadCodeMemoryAt(EntryVA, @Code[0], SizeOf(Code)));
  var At := 0;
  // Non-volatile registers other than rbp pushed first: rbx, rsi, rdi, r12..r15.
  while At + 8 <= Got do begin
    if Code[At] in [$53, $56, $57] then
      Inc(At)
    else if (Code[At] = $41) and (Code[At + 1] in [$54..$57]) then
      Inc(At, 2)
    else
      Break;
  end;
  if At + 8 > Got then
    Exit;
  // sub rsp, imm8 / sub rsp, imm32 -- with no `push rbp` before it.
  Result := (Code[At] = $48) and (Code[At + 1] in [$83, $81]) and (Code[At + 2] = $EC);
end;

function TWinDebugger.FuncletHolding(Pc, RoutineEntryVA: UInt64; out FuncletVA: UInt64): Boolean;
const
  UNW_FLAG_EHANDLER  = $01;
  UNW_FLAG_UHANDLER  = $02;
  UNW_FLAG_CHAININFO = $04;
  MAX_SCOPE_ENTRIES  = 256;
begin
  Result    := False;
  FuncletVA := 0;
  if (Pc = 0) or (RoutineEntryVA = 0) or (Pc <= RoutineEntryVA) then
    Exit;
  // dbghelp hands back a pointer into a buffer of its own that the next
  // lookup may reuse: what is needed is copied before the second call.
  var Holder: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, Pc);
  if Holder = nil then
    Exit;
  var HolderBegin := Holder.BeginAddress;
  var ModBase: UInt64 := SymGetModuleBase64(FProcess, Pc);
  if (ModBase = 0) or (RoutineEntryVA < ModBase) then
    Exit;
  // The routine's own function, or one that does not start inside it.
  if ModBase + HolderBegin <= RoutineEntryVA then
    Exit;
  var Root: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, RoutineEntryVA);
  if (Root = nil) or (ModBase + Root.BeginAddress <> RoutineEntryVA) then
    Exit;
  var UnwindVA := ModBase + Root.UnwindInfoAddress;
  var Header: array[0..3] of Byte;
  if not ReadProcessMemoryAt(UnwindVA, @Header[0], SizeOf(Header)) then
    Exit;
  var Version := Header[0] and 7;
  if (Version <> 1) and (Version <> 2) then
    Exit;
  var Flags := Header[0] shr 3;
  if (Flags and UNW_FLAG_CHAININFO <> 0) or (Flags and (UNW_FLAG_EHANDLER or UNW_FLAG_UHANDLER) = 0) then
    Exit;
  // The unwind codes are padded to an even number of 2-byte slots; then the
  // language handler's RVA, then its data: the scope table
  // (docs/EH_FORMAT_NOTES.md). Only its numbers are compared here, with the
  // start of a function .pdata lists inside this very routine.
  var Slots := (UInt64(Header[2]) + 1) and not UInt64(1);
  var TableVA := UnwindVA + 4 + Slots * 2 + 4;
  var Count: Cardinal := 0;
  if (not ReadProcessMemoryAt(TableVA, @Count, SizeOf(Count))) or (Count = 0) or (Count > MAX_SCOPE_ENTRIES) then
    Exit;
  for var I := 0 to Integer(Count) - 1 do begin
    var Entry: array[0..3] of Cardinal;   // Begin, End, Handler, Target
    if not ReadProcessMemoryAt(TableVA + 4 + UInt64(I) * 16, @Entry[0], SizeOf(Entry)) then
      Exit;
    // Handler 0: try..finally, Target its funclet.
    if (Entry[2] <> 0) or (Entry[3] <> HolderBegin) then
      Continue;
    FuncletVA := ModBase + HolderBegin;
    Exit(True);
  end;
end;

function TWinDebugger.DecodeFuncletFrameKeeping(FuncletVA: UInt64; out KeptFrom: UInt64;
  out Register: Integer; out HasSlot: Boolean; out SlotDisp: Integer): Boolean;
// The prologue dcc64 gives a finally funclet, and what follows it:
//
//     push rbp
//     [push rbx / rsi / rdi / r12..r15]*
//     [sub rsp, N]
//     mov  rbp, rsp                 ; the funclet's OWN frame
//     [mov rbx, rdx]                ; when the block makes a call: the
//     [mov [rbp+d], rdx]            ; routine's frame, kept where it survives
//
// With neither of the last two the block uses rdx itself throughout
// (`mov eax, [rdx+3Ch]`): nothing in it was expected to change rdx.
var
  Code: array[0..39] of Byte;
begin
  Result   := False;
  KeptFrom := 0;
  Register := -1;
  HasSlot  := False;
  SlotDisp := 0;
  var Got := Integer(ReadCodeMemoryAt(FuncletVA, @Code[0], SizeOf(Code)));
  // The longest shape decoded below is well inside this.
  if (Got < 32) or (Code[0] <> $55) then
    Exit;
  var At := 1;
  for var Push := 1 to 7 do begin
    if Code[At] in [$53, $56, $57] then
      Inc(At)
    else if (Code[At] = $41) and (Code[At + 1] in [$54..$57]) then
      Inc(At, 2)
    else
      Break;
  end;
  if (Code[At] = $48) and (Code[At + 1] = $83) and (Code[At + 2] = $EC) then
    Inc(At, 4)
  else if (Code[At] = $48) and (Code[At + 1] = $81) and (Code[At + 2] = $EC) then
    Inc(At, 7);
  // mov rbp, rsp, in either encoding.
  var SetsRbp := (Code[At] = $48) and
    (((Code[At + 1] = $8B) and (Code[At + 2] = $EC)) or ((Code[At + 1] = $89) and (Code[At + 2] = $E5)));
  if not SetsRbp then
    Exit;
  Inc(At, 3);
  Result   := True;
  KeptFrom := FuncletVA + UInt64(At);

  // mov [rbp+disp], rdx
  if (Code[At] = $48) and (Code[At + 1] = $89) and (Code[At + 2] = $55) then begin
    HasSlot  := True;
    SlotDisp := ShortInt(Code[At + 3]);
    KeptFrom := FuncletVA + UInt64(At) + 4;
    Exit;
  end;
  if (Code[At] = $48) and (Code[At + 1] = $89) and (Code[At + 2] = $95) then begin
    HasSlot  := True;
    SlotDisp := PInteger(@Code[At + 3])^;
    KeptFrom := FuncletVA + UInt64(At) + 7;
    Exit;
  end;
  // mov <non-volatile register>, rdx: `89 /r` with rdx as the source, or
  // `8B /r` with rdx as the r/m operand. Index as TRawStackFrame.NonVolatile.
  if (Code[At] = $48) and (Code[At + 1] = $89) then
    case Code[At + 2] of
      $D3: Register := 0;   // rbx
      $D6: Register := 1;   // rsi
      $D7: Register := 2;   // rdi
    end
  else if (Code[At] = $48) and (Code[At + 1] = $8B) then
    case Code[At + 2] of
      $DA: Register := 0;
      $F2: Register := 1;
      $FA: Register := 2;
    end
  else if (Code[At] = $49) and (Code[At + 1] = $89) and (Code[At + 2] in [$D4..$D7]) then
    Register := 3 + (Code[At + 2] - $D4)          // r12..r15
  else if (Code[At] = $4C) and (Code[At + 1] = $8B) then
    case Code[At + 2] of
      $E2: Register := 3;
      $EA: Register := 4;
      $F2: Register := 5;
      $FA: Register := 6;
    end;
  if Register >= 0 then
    KeptFrom := FuncletVA + UInt64(At) + 3;
end;

procedure TWinDebugger.AdjustFrameBasesForLocals(var Frames: TArray<TStackFrame>;
  const Raws: TArray<TRawStackFrame>);
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Local variable readout", "Frames whose
// locals are not at rbp".

  // The address inside the frame's code to look functions up with: frame 0 is
  // AT its pc; every other frame's pc is a return address, which can be the
  // first byte of whatever follows the call.
  function LookupPc(Index: Integer): UInt64;
  begin
    Result := Frames[Index].IP;
    if (Index > 0) and (Result > 0) then
      Dec(Result);
  end;

  // The frames further out that are activations of the same routine standing
  // in its BODY (not in one of its funclets): the candidates for "the frame
  // this funclet was called for".
  function BodyFramesOf(Index: Integer): TArray<Integer>;
  begin
    Result := nil;
    for var Outer := Index + 1 to High(Frames) do begin
      if Outer > High(Raws) then
        Break;
      if (Frames[Outer].FuncEntryVA <> Frames[Index].FuncEntryVA) or (Raws[Outer].FramePtr = 0) then
        Continue;
      var Ignored: UInt64;
      if FuncletHolding(LookupPc(Outer), Frames[Outer].FuncEntryVA, Ignored) then
        Continue;
      Result := Result + [Outer];
    end;
  end;

  // The routine's frame as seen from a funclet of it; 0 when it cannot be told.
  function RoutineFrameSeenFromFunclet(Index: Integer; FuncletVA: UInt64): UInt64;
  begin
    Result := 0;
    var KeptFrom: UInt64;
    var Register, SlotDisp: Integer;
    var HasSlot: Boolean;
    if not DecodeFuncletFrameKeeping(FuncletVA, KeptFrom, Register, HasSlot, SlotDisp) then
      Exit;
    var Raw := Raws[Index];
    var Candidate: UInt64 := 0;
    var Certain := False;
    if (Index = 0) and (Frames[0].IP < KeptFrom) then begin
      // Still in the prologue: nothing has touched rdx since the call.
      Candidate := Raw.Rdx;
      Certain   := True;
    end
    else if Register >= 0 then begin
      Candidate := Raw.NonVolatile[Register];
      Certain   := True;
    end
    else if HasSlot then begin
      // The funclet's own rbp is this frame's frame pointer by now.
      var SlotVA := Raw.FramePtr;
      {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
      SlotVA := SlotVA + UInt64(Int64(SlotDisp));
      {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
      Certain := ReadProcessMemoryAt(SlotVA, @Candidate, SizeOf(Candidate));
    end
    else if Index = 0 then begin
      // Kept in rdx by the block itself: right for as long as nothing in the
      // block changed it, which is checked below unless the block has not
      // started yet.
      Candidate := Raw.Rdx;
      Certain   := Frames[0].IP = KeptFrom;
    end;
    if Certain and (Candidate <> 0) then
      Exit(Candidate);
    // Not certain: accepted when it IS the frame of an activation of the
    // routine further out on this stack. Failing that, that activation itself
    // -- the nearest one, which is the right one unless the routine recurses
    // and an inner activation is still below the one being unwound.
    var Bodies := BodyFramesOf(Index);
    for var Body in Bodies do
      if (Candidate <> 0) and (Raws[Body].FramePtr = Candidate) then
        Exit(Candidate);
    if Length(Bodies) > 0 then
      Result := Raws[Bodies[0]].FramePtr;
  end;

begin
  if not TargetLayout.Is64Bit then
    Exit;
  for var I := 0 to High(Frames) do begin
    if (I > High(Raws)) or (Frames[I].FuncEntryVA = 0) then
      Continue;
    // No rbp of its own: the offsets are the same as in a routine that has
    // one, counted from where its `push rbp` WOULD have left the stack
    // pointer -- eight bytes under the frame's stack pointer.
    if RoutineHasNoFramePointer(Frames[I].FuncEntryVA) then begin
      if Raws[I].StackPtr > 8 then
        Frames[I].FrameRBP := Raws[I].StackPtr - 8;
      Continue;
    end;
    var FuncletVA: UInt64;
    if not FuncletHolding(LookupPc(I), Frames[I].FuncEntryVA, FuncletVA) then
      Continue;
    var RoutineFrame := RoutineFrameSeenFromFunclet(I, FuncletVA);
    if RoutineFrame = 0 then
      Continue;
    DapLog(Format('Frame %d at $%x is in a funclet ($%x) of the routine at $%x: locals from the ' +
      'routine''s frame $%x, not $%x', [I, Frames[I].IP, FuncletVA, Frames[I].FuncEntryVA, RoutineFrame,
      Frames[I].FrameRBP]));
    Frames[I].FrameRBP := RoutineFrame;
  end;
end;

function TWinDebugger.TopFrameLocalsBase(const Ctx: TContext): UInt64;
begin
  Result := Ctx.Rbp;
  if not TargetLayout.Is64Bit then
    Exit;
  var Frames := GetStackFrames(FStoppedTid);
  if (Length(Frames) > 0) and (Frames[0].IP = Ctx.Rip) and (Frames[0].FrameRBP <> 0) then
    Result := Frames[0].FrameRBP;
end;

// Walk the call stack of an arbitrary thread. While stopped at a debug event the
// whole process is frozen, so every thread's context is valid and can be walked
// read-only. Frame records carry RBP/IP, so the locals decode (which reads
// process memory at the frame's RBP) works for any thread without further work.
function TWinDebugger.GetStackFrames(TID: DWORD): TArray<TStackFrame>;
const
  MAX_FRAMES = 30;
var
  TH:    THandle;
  Ctx:   TContext;
  Frame: TStackFrame;
  Loc:   TSourceLocation;
begin
  SetLength(Result, 0);
  TH := ThreadHandle(TID);
  if TH = 0 then
    Exit;
  // StackWalk64 MUTATES Ctx into the unwound state of each frame it yields, so
  // the seed registers must be captured HERE -- reading them back off Ctx after
  // the loop stored the LAST frame's registers under a key that is compared
  // against the live seed, which no healthy walk could ever match.
  var SeedRip, SeedRsp, SeedRbp: UInt64;
  if not FillStackWalkContext(TH, Ctx, SeedRip, SeedRsp, SeedRbp) then begin
    DapLog(Format('GetStackFrames(TID=%d): thread context read FAILED LastErr=%d', [TID, GetLastError]));
    Exit;
  end;

  // Per-stop cache, keyed by RIP+RSP: VS Code issues stackTrace twice per stop
  // and scopes/evaluate also need the frames. Recomputing a deep stack
  // (StackWalk64 across every module) is the dominant post-stop cost on a real
  // app, so serve repeats from the cache. It lives for ONE stop: ReportStopped
  // clears it. The key alone does not change between stops -- a routine called
  // from two sites of one frame stops at the same RIP and RSP, and served the
  // previous stop's caller. RSP is in the key for a goto or register write
  // within a stop, and because a recursive function can stop at the same RIP
  // at different depths.
  // ...but a walk made while a provider is still building its index produces
  // names that are missing only because the answer was not ready YET. Caching
  // that outcome PINS it for the whole stop: every later stackTrace in the same
  // stop replays the same blank frames, and the caller has no way to retry short
  // of resuming. So while indexing is outstanding, neither serve nor store the
  // cache -- the walk repeats (bounded, non-blocking) until the indexes are ready
  // and the first complete result is the one that gets pinned.
  var IndexingPending := FDebugInfo.AnyBackgroundIndexingPending;
  // Snapshot the provider-set revision BEFORE the walk. Stamping the cache with
  // the revision read AFTER it would pin frames that were symbolicated WITHOUT a
  // provider that arrived mid-walk, under that provider's new revision -- i.e.
  // permanently nameless frames for a module whose symbols did land.
  var RevBefore := FDebugInfo.Revision;
  if (not IndexingPending) and
     (FCachedFramesTID = TID) and (FCachedFramesRIP = SeedRip) and
     (FCachedFramesRSP = SeedRsp) and
     (FCachedFramesRev = FDebugInfo.Revision) and
     (Length(FCachedFrames) > 0) then
    Exit(FCachedFrames);

  // Lazy init: enumerates every module mapped so far so StackWalk64 can read
  // .pdata unwind info for each one. Modules mapped later are registered from
  // HandleLoadDll -- this sweep sees only what exists right now.
  EnsureSymInitialized;

  // The raw frame each reported frame was built from, for the frame bases.
  var Raws: TArray<TRawStackFrame> := nil;
  for var Raw in WalkRawFrames(TH, SeedRip, SeedRsp, SeedRbp, MAX_FRAMES) do begin
    if Raw.PC = 0 then
      Break;
    Frame.IP := Raw.PC;
    // Frame 0's PC is not the walker's to decide: it is the thread's live PC,
    // which the caller already read and which the stop location was resolved
    // from. Observed on a 32-bit target whose top frame sat in a runtime package
    // dbghelp knew nothing about: StackWalk64 returned $FFFFFFFFB5C34A23 for a
    // PC of $B5C34A23 -- the address SIGN-extended to 64 bits. That belongs to
    // no module, so the frame rendered as "unknown module" with no source and
    // the editor would not open the line, even though ReportStopped had already
    // resolved the very same address to frmEnumsU.pas:235.
    if Length(Result) = 0 then
      Frame.IP := SeedRip;
    // A WOW64 process has no user address above 4 GB, so anything wider is the
    // walker having gone astray rather than a real frame. Stop rather than
    // emit frames that can only mis-resolve.
    if (not TargetLayout.Is64Bit) and (Frame.IP > $FFFFFFFF) then
      Break;
    Frame.FrameRBP := Raw.FramePtr;
    Frame.FrameRSP := Raw.StackPtr;
    Frame.Origin   := Raw.Origin;
    // Frame.IP, not the walker's raw PC: frame 0 was just re-anchored to the
    // thread's live PC above, and symbolication has to follow the corrected
    // address or it resolves the walker's bad one.
    SymbolicateAddress(Frame.IP, {AtReturnAddress=}Length(Result) > 0, Frame);
    Result := Result + [Frame];
    Raws   := Raws + [Raw];
    if Length(Result) >= MAX_FRAMES then
      Break;
  end;
  AdjustFrameBasesForLocals(Result, Raws);

  // Defensive (F15): StackWalk64 sometimes cannot unwind a real-world worker thread
  // at all -- Oracle/OCI, thread-pool, or COM threads whose TOP frame lacks usable
  // .pdata unwind info -- and returns nothing. GetThreadContext still gave a valid
  // RIP, so surface frame 0 from the raw seed context rather than an empty stack, so
  // a thread picked via get_threads at least shows its current location/module.
  if (Length(Result) = 0) and (SeedRip <> 0) then begin
    Frame := Default(TStackFrame);
    Frame.IP       := SeedRip;
    Frame.FrameRBP := SeedRbp;
    Frame.FrameRSP := SeedRsp;
    Frame.Origin   := foSynthesizedSeed;
    var Rva0 := VAToRva(SeedRip);
    if FDebugInfo.RvaToSourceLine(Rva0, Loc) then begin
      Frame.SourceFile := Loc.SourceFile;
      Frame.SourceLine := Loc.Line;
    end;
    FDebugInfo.RvaToFunctionName(Rva0, Frame.FunctionName);
    var FuncRva0: UInt64 := 0;
    if FDebugInfo.RvaToFunctionStart(Rva0, FuncRva0) then
      Frame.FuncEntryVA := RvaToVA(FuncRva0);
    Result := Result + [Frame];
    var SeedRaw := Default(TRawStackFrame);
    SeedRaw.PC       := SeedRip;
    SeedRaw.FramePtr := SeedRbp;
    SeedRaw.StackPtr := SeedRsp;
    SeedRaw.Rdx      := Ctx.Rdx;
    AdjustFrameBasesForLocals(Result, [SeedRaw]);
    DapLog(Format('GetStackFrames(TID=%d): StackWalk yielded 0 frames; synthesized frame0 RIP=$%x', [TID, SeedRip]));
  end;

  // Only a walk done against ready indexes may be pinned for the rest of the
  // stop (see the serve guard above). An incomplete one is returned to the
  // caller but deliberately not remembered, so the next request re-walks.
  // Indexing is re-sampled: a build that STARTED during the walk makes this
  // result just as incomplete as one that was already running when it began.
  if IndexingPending or FDebugInfo.AnyBackgroundIndexingPending then
    Exit;
  FCachedFrames    := Result;
  FCachedFramesTID := TID;
  FCachedFramesRIP := SeedRip;
  FCachedFramesRSP := SeedRsp;
  FCachedFramesRev := RevBefore;
end;

// What the user sees of the stopped thread. A thread standing in a trampoline
// of a counting probe (a stop that caught it in the payload or the copy) is
// shown where it stands for the program: the program's address, the stack
// pointer the program has there, and inside a payload the program's flags,
// which are on the stack. A trampoline address is never shown
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "What never shows a trampoline
// address"). The engine itself reads the machine (ReadThreadRegisters).
function TWinDebugger.GetRegisters: TRegisterSnapshot;
begin
  ReadThreadRegisters(FStoppedTid, Result);
  if Result.Valid and FCounting.Active then
    ShowProgramState(Result);
end;

procedure TWinDebugger.ShowProgramState(var Regs: TRegisterSnapshot);
begin
  var Mapping: TCountingMapping;
  if not FCounting.MapAddressFully(Regs.Rip, Mapping) then
    Exit;
  if Mapping.FlagsOnStack then begin
    var Flags: UInt64 := 0;
    if ReadProcessMemoryAt(Regs.Rsp, @Flags, TargetLayout.PointerSize) then
      Regs.EFlags := Cardinal(Flags);
  end;
  Regs.Rip := Mapping.OriginalVA;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Regs.Rsp := Regs.Rsp + UInt64(Mapping.StackAdjust);
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
end;

function TWinDebugger.ProgramPc(TID: DWORD): UInt64;
begin
  Result := CurrentRIP(TID);
  var Mapping: TCountingMapping;
  if FCounting.Active and FCounting.MapAddressFully(Result, Mapping) then
    Result := Mapping.OriginalVA;
end;

// A thread inside a trampoline shows the program's program counter, stack
// pointer and flags (GetRegisters), and is somewhere else on the machine: a
// write of one of those three would move a thread that has pushed the flags
// in a payload, or stands in a copy, to a state nobody can name. Refused,
// with the reason in the log; every other register is the program's and
// written as always.
function TWinDebugger.ControlRegisterWriteRefused(const Name: string): Boolean;
begin
  Result := False;
  if not FCounting.Active then
    Exit;
  var N := LowerCase(Name);
  var Control := False;
  for var Candidate in ['rip', 'eip', 'ip', 'rsp', 'esp', 'sp', 'eflags', 'rflags', 'flags'] do
    if N = Candidate then
      Control := True;
  if not Control then
    Exit;
  var Mapping: TCountingMapping;
  Result := FCounting.MapAddressFully(CurrentRIP(FStoppedTid), Mapping);
  if Result then
    DapLog(Format('Register write of %s refused: thread %d stands in the trampoline of a counting probe, where ' +
      'the machine''s program counter, stack pointer and flags are not the program''s (it is shown at $%x)',
      [Name, FStoppedTid, Mapping.OriginalVA]));
end;

function TWinDebugger.EvaluateLocalName(const Name: string;
  out Value: TLocalValue): Boolean;

  // For names that came back qualified (e.g. "Increment.d1"), also try
  // matching the unqualified suffix so a watch on "d1" resolves to the
  // parent's local. Own locals win over parent locals because they appear
  // first in the list returned by GetLocalValues.
  function ShortName(const FullName: string): string;
  begin
    var DotPos := FullName.LastIndexOf('.');
    if DotPos >= 0 then
      Result := FullName.Substring(DotPos + 1)
    else
      Result := FullName;
  end;

begin
  Result := False;
  var Locals := GetLocalValues;
  for var L in Locals do
    if SameText(L.Name, Name) or SameText(ShortName(L.Name), Name) then begin
      Value := L;
      Exit(True);
    end;
end;

procedure TWinDebugger.ReadGlobalValue(Rva: UInt64; var Value: TLocalValue);
begin
  var ReadCap := 0;
  if not FDebugInfo.MaxSymbolBytesAt(Rva, ReadCap) then
    ReadCap := 0;
  // A type that has a name and no known size is read as a pointer; where the next
  // symbol leaves less room it is something smaller.
  if (Value.TypeHint <> '') and (ReadCap >= TargetLayout.PointerSize) then
    ReadCap := 0;
  Value.ExtentBytes := ReadCap;
  Value.ValueValid := ReadValueSlotRaw(
    function(A: UInt64; Dest: Pointer; Size: Integer): Boolean
    begin
      Result := ReadProcessMemoryAt(A, Dest, Size);
    end,
    Value.Address, Value.TypeHint, TargetLayout.PointerSize, Value.RawValue, ReadCap);
end;

function TWinDebugger.UnitGlobalsMatching(const UnitName, Name: string; MayAbbreviate: Boolean): TArray<TUnitGlobal>;
begin
  Result := nil;
  var Abbreviated: TArray<TUnitGlobal> := nil;
  for var Global in FDebugInfo.GlobalsNamed(Name) do
    if SameText(Global.UnitName, UnitName) then
      Result := Result + [Global]
    else if Global.UnitName.EndsWith('.' + UnitName, True) then
      Abbreviated := Abbreviated + [Global];
  if (Result = nil) and MayAbbreviate then
    Result := Abbreviated;
end;

function TWinDebugger.ModuleFileAt(VA: UInt64): string;
begin
  Result := ModuleNameForBase(ModuleBaseContaining(VA));
  if Result = '' then
    Result := 'the main executable';
end;

function TWinDebugger.NarrowedToStoppedModule(const Globals: TArray<TUnitGlobal>): TArray<TUnitGlobal>;
// A unit linked into two modules of the process has its variables twice, and the
// code that is running uses those of its own module.
begin
  if Length(Globals) < 2 then
    Exit(Globals);
  Result := nil;
  var FrameModule := ModuleFileAt(CurrentRIP(FStoppedTid));
  for var Global in Globals do
    if SameText(ModuleFileAt(RvaToVA(Global.RVA)), FrameModule) then
      Result := Result + [Global];
  if Result = nil then
    Result := Globals;
end;

function TWinDebugger.EvaluateUnitGlobal(const UnitName, Name: string; MayAbbreviate: Boolean;
  out Value: TLocalValue; out Refusal: string): Boolean;
begin
  Value   := Default(TLocalValue);
  Refusal := '';
  if FDebugInfo = nil then
    Exit(False);
  var Found := NarrowedToStoppedModule(UnitGlobalsMatching(UnitName, Name, MayAbbreviate));
  if Found = nil then
    Exit(False);
  if Length(Found) > 1 then begin
    var Places: TArray<string> := nil;
    for var Global in Found do
      Places := Places + [Format('%s.%s in %s', [Global.UnitName, Global.Name, ModuleFileAt(RvaToVA(Global.RVA))])];
    Refusal := Format('%s.%s can be any of: %s', [UnitName, Name, string.Join(', ', Places)]);
    Exit(False);
  end;
  Value.Name     := UnitName + '.' + Name;
  Value.Kind     := lkLocal;
  Value.Address  := RvaToVA(Found[0].RVA);
  if TDebugInfoSet.TypesWithheldForTests = twNothing then
    Value.TypeHint := Found[0].TypeHint;
  Value.ParamStatus := spsLocal;
  var RecordedType: string;
  if (Value.TypeHint = '') and (TDebugInfoSet.TypesWithheldForTests = twNothing) and
     FDebugInfo.TryTypeOfGlobal(Name, Found[0].RVA, RecordedType) then
    Value.TypeHint := RecordedType;
  ReadGlobalValue(Found[0].RVA, Value);
  Result := True;
end;

function TWinDebugger.EvaluateGlobalName(const Name: string;
  out Value: TLocalValue): Boolean;
var
  Rva: UInt64;
  ScopeRva: UInt64;
  // Set when the name resolved to a CALLABLE (a function entry) rather than to
  // a variable. What the user wants then is the routine's ADDRESS, not the
  // machine code stored at it -- see the read below.
  AcceptedCodeEntry: Boolean;

  function TailName(const S: string): string;
  begin
    var P := LastDelimiter('.', S);
    if P > 0 then
      Result := Copy(S, P + 1, MaxInt)
    else
      Result := S;
  end;

  function TryResolveFromGlobalProviders(const Query: string;
    out Sym: TGlobalSymbol): Boolean;

    function LooksLikeCodeSymbol(const N: string): Boolean;
    begin
      // Filter out obvious code/proc names when doing tail matching over
      // globals from mixed providers (MAP/TD32/RSM).
      Result := N.EndsWith('@', True) or
                N.EndsWith('.initialization', True) or
                N.EndsWith('.finalization', True) or
                (Pos('.T', N) > 0);
    end;

  begin
    Result := False;
    Sym := Default(TGlobalSymbol);
    if FDebugInfo = nil then
      Exit;

    // Fast exact path first.
    if FDebugInfo.FindGlobalForRva(ScopeRva, Query, Sym) then begin
      if Sym.RVA <> 0 then
        Exit(True);
      DapLog(Format('EvaluateGlobalName "%s": exact global metadata hit without RVA (Name="%s" TypeHint="%s")',
        [Query, Sym.Name, Sym.TypeHint]));
    end;

    // Unqualified watch (`Globals`) -> try unit-qualified globals
    // (`Oracle.Globals`) by tail-name match.
    if Pos('.', Query) > 0 then
      Exit(False);

    // A SHORT name must not be tail-matched at all. The match is a guess whose
    // collision probability rises as the name shortens, and at one or two
    // characters it is certain to hit something in a large binary.
    //
    // Measured: stopped in the optimised RTL's `TStringList.Find`, whose body
    // locals are register-allocated and absent from the debug info, the local
    // `L` fell through to here and came back as an unrelated global typed
    // `TErrorCorrectionLevel` -- a barcode enum. The correct answer was "not
    // found": nothing can read a register-allocated local.
    //
    // The cost of refusing is that a genuinely short global must be written
    // qualified (`Unit.L`), which the exact path above already handles.
    if Length(Query) < MIN_TAILMATCH_NAME_LEN then begin
      DapLog(Format('EvaluateGlobalName "%s": too short to tail-match a qualified ' +
        'global (min %d) -- refusing rather than guessing',
        [Query, MIN_TAILMATCH_NAME_LEN]));
      Exit(False);
    end;

    var Globals := FDebugInfo.GetGlobalsForRva(ScopeRva);
    var BestIdx := -1;
    var Matches := 0;
    for var I := 0 to High(Globals) do begin
      if Globals[I].RVA = 0 then
        Continue;
      if not SameText(TailName(Globals[I].Name), Query) then
        Continue;
      if LooksLikeCodeSymbol(Globals[I].Name) then
        Continue;
      // Distinct ADDRESSES, not distinct names: the same global reported by
      // two providers is one symbol, and must not read as an ambiguity.
      if (BestIdx < 0) or (Globals[I].RVA <> Globals[BestIdx].RVA) then
        Inc(Matches);
      if (BestIdx < 0) or (Length(Globals[I].Name) < Length(Globals[BestIdx].Name)) then
        BestIdx := I;
    end;

    // Two different globals whose names end the same way: which one the user
    // meant is not knowable, and picking the shortest qualified name was a
    // tie-break dressed as an answer.
    if Matches > 1 then begin
      DapLog(Format('EvaluateGlobalName "%s": %d distinct globals tail-match -- ' +
        'ambiguous, refusing', [Query, Matches]));
      Exit(False);
    end;

    if BestIdx >= 0 then begin
      Sym := Globals[BestIdx];
      Exit(True);
    end;
  end;

  function LooksLikeDataAddress(const VA: UInt64): Boolean;
  begin
    Result := False;
    if (FProcess = 0) or (VA = 0) then
      Exit;

    var Mbi := Default(MEMORY_BASIC_INFORMATION);
    if VirtualQueryEx(FProcess, Pointer(VA), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
      Exit;

    if Mbi.State <> MEM_COMMIT then
      Exit;

    var Prot := Mbi.Protect and not (PAGE_GUARD or PAGE_NOCACHE);
    // Globals are expected in readable/writable data pages; executable-only
    // pages usually indicate we matched a function symbol tail by mistake.
    Result := (Prot = PAGE_READONLY) or
              (Prot = PAGE_READWRITE) or
              (Prot = PAGE_WRITECOPY) or
              (Prot = PAGE_EXECUTE_READWRITE) or
              (Prot = PAGE_EXECUTE_WRITECOPY);
  end;

begin
  Result := False;
  if FDebugInfo = nil then
    Exit;

  ScopeRva := VAToRva(CurrentRIP(FStoppedTid));

  Rva := 0;
  AcceptedCodeEntry := False;
  var GSym := Default(TGlobalSymbol);
  var HaveGSym := False;

  HaveGSym := TryResolveFromGlobalProviders(Name, GSym);
  if HaveGSym then begin
    Rva := GSym.RVA;
    if (Rva = 0) and (GSym.Name <> '') and (not SameText(GSym.Name, Name)) and
       FDebugInfo.NameToRva(GSym.Name, Rva) then begin
      DapLog(Format('EvaluateGlobalName "%s": resolved via canonical global name "%s" -> Rva=$%x',
        [Name, GSym.Name, Rva]));
    end;
  end
  else begin
    // A name confirmed absent at the current provider revision stays absent
    // until a module load changes the provider set (which bumps Revision).
    // VS Code re-evaluates every watch/hover on every stop, so without this the
    // retry window below was paid again for each unresolved watch on each step
    // -- the dominant step-over cost on large multi-module targets. The miss is
    // cached only AFTER the full retry window elapses (at the miss exit below),
    // so a symbol that resolves once background indexing finishes is never
    // cached as missing prematurely.
    var Rev := FDebugInfo.Revision;
    var CachedRev: UInt64;
    if FGlobalMissCache.TryGetValue(LowerCase(Name), CachedRev) and (CachedRev = Rev) then
      Exit; // known-missing at this revision -> immediate miss, skip retry + scan

    // MAP publics parse on a background thread right after a module warm-up, so
    // a name that WILL resolve once that finishes is briefly absent. Retry while
    // ANY provider is still indexing -- and stop the instant nothing is pending,
    // instead of blind-sleeping the whole window. For a genuinely absent name
    // with every index already built (the common case at a warm stop) this
    // returns immediately rather than costing ~5 s per unresolved watch/hover.
    // The 5 s cap is only a safety bound while a background parse is in flight.
    var Deadline := GetTickCount64 + 5000;
    while True do begin
      if FDebugInfo.NameToRva(Name, Rva) then
        Break;
      if not FDebugInfo.AnyBackgroundIndexingPending then
        Break;
      if GetTickCount64 > Deadline then
        Break;
      Sleep(25);
    end;

    if Rva = 0 then begin
      HaveGSym := TryResolveFromGlobalProviders(Name, GSym);
      if HaveGSym then
        Rva := GSym.RVA;
    end;

    // The data-address heuristic below only PREFERS data-resident matches
    // (to avoid mis-matching a function tail when looking for a data global
    // on large mixed-provider binaries). It must not permanently discard a
    // legitimately code-resident exact match -- a proc / method referenced
    // by name (`DoWork`, interface `Name`) lives in an executable page and
    // is the correct symbol. Remember the exact hit and restore it as a
    // last resort if no data candidate exists.
    var ExactRva := Rva;

    if (Rva <> 0) and (not HaveGSym) then begin
      var CandidateVA := RvaToVA(Rva);
      if not LooksLikeDataAddress(CandidateVA) then begin
        DapLog(Format('EvaluateGlobalName "%s": discard non-data candidate Rva=$%x VA=$%x',
          [Name, Rva, CandidateVA]));
        Rva := 0;
      end;
    end;

    if (Rva = 0) and (not HaveGSym) then begin
      for var CandidateRva in FDebugInfo.NameToRvaCandidates(Name) do begin
        var CandidateVA := RvaToVA(CandidateRva);
        if not LooksLikeDataAddress(CandidateVA) then
          Continue;
        Rva := CandidateRva;
        DapLog(Format('EvaluateGlobalName "%s": selected data candidate from multi-provider scan Rva=$%x VA=$%x',
          [Name, Rva, CandidateVA]));
        Break;
      end;
    end;

    // A code-resident exact match used to be restored here as a last resort,
    // and that is how a DATA read ended up serving a CODE address.
    //
    // Measured on `Application` in a bds.exe session: NameToRva answered
    // Rva=$1C38, RvaToVA made that $2D1C38, and the read came back $F8BAE850
    // with no type -- rendered in the UI as a bare pointer. The same watch later
    // in the same session answered `$4295900 (TApplication)` correctly, so the
    // wrong answer is a matter of WHEN it is asked, i.e. of which providers have
    // registered by then. WHICH provider produces $1C38 is not established: a
    // module MAP is shifted into exe-RVA space and range-scoped, so it cannot be
    // vcl290's. That is what the candidate dump below is for.
    //
    // An executability test cannot separate the two cases -- the bad address IS
    // executable, that is the whole problem. Neither can "is it in the main
    // image": $2D1C38 lands inside bds.exe just as a real main-image symbol
    // would. Refusing every code-resident match is wrong too, and measurably so:
    // it broke `Now`, `DoWork` and an interface method's `Name`, which are
    // genuinely code and genuinely what the user asked for.
    //
    // The discriminator that does hold: a callable symbol's address is a
    // FUNCTION ENTRY, and a data global's address never is. The providers answer
    // that directly. For the bogus `Application` the RVA lands in a module with
    // no symbols at all, so there is no function to find and the match is
    // refused; for `Now` it is the entry of a proc the providers know, so it is
    // kept.
    if (Rva = 0) and (ExactRva <> 0) then begin
      var FuncStart: UInt64 := 0;
      if FDebugInfo.RvaToFunctionStart(ExactRva, FuncStart) and
         (FuncStart = ExactRva) then begin
        Rva := ExactRva;
        AcceptedCodeEntry := True;
        DapLog(Format('EvaluateGlobalName "%s": accept code-resident exact match Rva=$%x ' +
          '(no data candidate; it is a function entry)', [Name, Rva]));
      end
      else begin
        DapLog(Format('EvaluateGlobalName "%s": REFUSED code-resident match Rva=$%x VA=$%x ' +
          '-- not a function entry, so it is neither a data global nor a callable symbol',
          [Name, ExactRva, RvaToVA(ExactRva)]));
        // Dump every candidate when the name could not be resolved to anything
        // usable. Knowing which RVAs were on offer -- and how each one classifies
        // -- is what turns "Application came back wrong" into a specific
        // provider, and it costs nothing on the path that already failed.
        for var Cand in FDebugInfo.NameToRvaCandidates(Name) do begin
          var CandVA := RvaToVA(Cand);
          var FS: UInt64 := 0;
          var IsEntry := FDebugInfo.RvaToFunctionStart(Cand, FS) and (FS = Cand);
          var FuncName := '';
          FDebugInfo.RvaToFunctionName(Cand, FuncName);
          DapLog(Format('  candidate Rva=$%x VA=$%x data=%s funcEntry=%s nearest="%s"',
            [Cand, CandVA, BoolToStr(LooksLikeDataAddress(CandVA), True),
             BoolToStr(IsEntry, True), FuncName]));
        end;
      end;
    end;

    if Rva = 0 then begin
      DapLog(Format('EvaluateGlobalName "%s": unresolved (NameToRva + global-provider fallback miss)', [Name]));
      FGlobalMissCache.AddOrSetValue(LowerCase(Name), Rev);
      Exit;
    end;
  end;

  Value := Default(TLocalValue);
  Value.Name      := Name;
  Value.Kind      := lkLocal;
  Value.Address   := RvaToVA(Rva);
  Value.RbpOffset := 0;
  Value.ParamStatus := spsLocal;   // not a parameter: never an open array

  // Pull the type hint from global metadata when available.
  if not HaveGSym then
    HaveGSym := FDebugInfo.FindGlobalForRva(ScopeRva, Name, GSym);
  if (not HaveGSym) and (Pos('.', Name) = 0) then
    HaveGSym := TryResolveFromGlobalProviders(Name, GSym);
  if HaveGSym and (TDebugInfoSet.TypesWithheldForTests = twNothing) then
    Value.TypeHint := GSym.TypeHint;
  // The .rsm records a unit-level variable by its address, not in the list the
  // lookups above search.
  var RecordedType: string;
  if (Value.TypeHint = '') and not AcceptedCodeEntry and (TDebugInfoSet.TypesWithheldForTests = twNothing) and
     FDebugInfo.TryTypeOfGlobal(TailName(Name), Rva, RecordedType) then
    Value.TypeHint := RecordedType;

  // Width-aware read (same rule as locals): narrow primitives leave the
  // upper RawValue bytes zeroed instead of folding in the neighbouring
  // global's bytes.
  //
  // With NO type there is no width either, and the fallback is a full pointer's
  // worth. That is how a release build -- a MAP with publics and no embedded
  // debug info, which is a shape real applications ship in -- turned a `Byte`
  // holding 5 into -1091589627: the three following globals were packed at +1,
  // +2 and +4 and got folded into the value, with nothing marking it as
  // unreliable. Bound the read by the distance to the next symbol, which is a
  // fact from the MAP rather than an assumption: two symbols cannot overlap, so
  // whatever lives here ends before the next one starts. On the measured
  // fixture that bound is exactly 1 byte and the answer becomes 5.
  // A CALLABLE is not a variable, so there is nothing at its address to read as
  // a value -- the bytes there are its machine code. Reading them anyway is how
  // a watch on `VCL` came back as 1796744703, which is `FF 25 18 6B`, the first
  // four bytes of an import thunk. Measured in a real 32-bit VCL application.
  //
  // The address IS the answer a debugger should give for a routine name, so
  // report that. Nothing is invented: this branch is only reached because the
  // resolver already established the symbol is a function ENTRY and no data
  // candidate existed.
  if AcceptedCodeEntry and (Value.TypeHint = '') then begin
    Value.TypeHint   := 'Pointer';
    Value.RawValue   := Value.Address;
    Value.ValueValid := True;
    DapLog(Format('EvaluateGlobalName "%s": callable at $%x -- reporting its ADDRESS, ' +
      'not the code stored there', [Name, Value.Address]));
    Exit(True);
  end;

  ReadGlobalValue(Rva, Value);

  DapLog(Format('EvaluateGlobalName "%s": Rva=$%x VA=$%x Raw=$%x ' +
    'rsmGlobal=%s TypeHint="%s"',
    [Name, Rva, Value.Address, Value.RawValue, BoolToStr(HaveGSym, True),
     Value.TypeHint]));

  Result := True;
end;

function TWinDebugger.EvaluateName(const Name: string;
  out Value: TLocalValue): Boolean;
begin
  // Resolution order: locals (incl. parent-frame short names) -> globals.
  // Callers that need Self.<name> resolution (the expression evaluator) go
  // through the split EvaluateLocalName / EvaluateGlobalName entry points
  // and slot Self.<name> between the two stages.
  Result := EvaluateLocalName(Name, Value) or EvaluateGlobalName(Name, Value);
end;

function TWinDebugger.ReadProcessMemoryAt(VA: UInt64; Buf: Pointer;
  Size: NativeUInt): Boolean;
var
  R: SIZE_T;
begin
  Result := (FProcess <> 0) and
    Winapi.Windows.ReadProcessMemory(FProcess, Pointer(VA), Buf, Size, R) and
    (R = Size);
  // No reader, of data or of code, is ever shown a code patch: a collection
  // can have a probe on every line of a module, and a memory view or a value
  // reader that met one would show a byte the program does not contain. One
  // integer comparison while nothing is armed. (A planted BREAKPOINT byte is
  // still visible here, as it always was; ReadCodeMemoryAt hides both.)
  if Result and (FPatchMap.ArmedCount > 0) then
    FPatchMap.Overlay(VA, Buf, Size);
  // The same for the counting spans; a breakpoint planted on a counting site
  // stays visible here as everywhere else in this reader.
  if Result and FCounting.Active then
    OverlayCountingSpansKeepingBreakpoints(VA, Buf, Size);
end;

procedure TWinDebugger.OverlayCountingSpansKeepingBreakpoints(VA: UInt64; Buf: Pointer; Size: NativeUInt);
begin
  FCounting.Overlay(VA, Buf, Size,
    function(At: UInt64): Boolean
    begin
      Result := PlantedRecordAt(At) >= 0;
    end);
end;

// Walks the regions VirtualQueryEx reports across [VA, VA + Size). Bounded: a
// range that spans more regions than MAX_REGIONS is not one allocation, which is
// all a caller of this ever asks about.
function TWinDebugger.IsRangeReadable(VA, Size: UInt64): Boolean;
const
  MAX_REGIONS = 256;

  function RegionIsReadable(const Mbi: MEMORY_BASIC_INFORMATION): Boolean;
  begin
    if Mbi.State <> MEM_COMMIT then
      Exit(False);
    if Mbi.Protect and (PAGE_NOACCESS or PAGE_GUARD) <> 0 then
      Exit(False);
    Result := True;
  end;

begin
  if Size = 0 then
    Exit(True);
  if (FProcess = 0) or (Size > High(UInt64) - VA) then
    Exit(False);
  var RangeEnd := VA + Size;
  var Cursor := VA;
  for var Region := 1 to MAX_REGIONS do begin
    var Mbi := Default(MEMORY_BASIC_INFORMATION);
    if VirtualQueryEx(FProcess, Pointer(Cursor), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
      Exit(False);
    if not RegionIsReadable(Mbi) then
      Exit(False);
    Cursor := UInt64(Mbi.BaseAddress) + Mbi.RegionSize;
    if Cursor >= RangeEnd then
      Exit(True);
  end;
  Result := False;
end;

// See DebugTarget.IDebugTarget.ReadCodeMemoryAt: restores the debugger's own
// planted INT3 bytes within the returned window (docs/DISASSEMBLY_PLAN.md trap 1)
// and truncates at the end of the committed region instead of failing the
// whole request (trap 2). Shared, unchanged, by TWin32Debugger: breakpoint
// planting and FProcess are inherited as-is (only the architecture seam --
// registers, stack walk, prologue decode -- is overridden for x86).
function TWinDebugger.ReadCodeMemoryAt(VA: UInt64; Buf: Pointer;
  Size: NativeUInt): NativeUInt;
var
  AvailInRegion: UInt64;
  ReadLen: NativeUInt;
  BytesRead: SIZE_T;
begin
  Result := 0;
  if (FProcess = 0) or (Size = 0) then
    Exit;
  var Mbi := Default(MEMORY_BASIC_INFORMATION);
  if VirtualQueryEx(FProcess, Pointer(VA), Mbi, SizeOf(Mbi)) <> SizeOf(Mbi) then
    Exit;
  if (Mbi.State <> MEM_COMMIT) or (Mbi.Protect = PAGE_NOACCESS) or
     (Mbi.Protect and PAGE_GUARD <> 0) then
    Exit;

  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  AvailInRegion := (UInt64(Mbi.BaseAddress) + Mbi.RegionSize) - VA;
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  ReadLen := Size;
  if UInt64(ReadLen) > AvailInRegion then
    ReadLen := AvailInRegion;   // truncate at the region boundary -- trap 2
  if ReadLen = 0 then
    Exit;

  if not Winapi.Windows.ReadProcessMemory(FProcess, Pointer(VA), Buf, ReadLen, BytesRead) then
    Exit;
  Result := BytesRead;

  // The program's bytes wherever something of OURS is written inside
  // [VA, VA+Result): planted breakpoints (trap 1) and armed code patches.
  OverlayProgramBytes(VA, Buf, Result);
end;

function TWinDebugger.WriteMemoryAt(VA: UInt64; Buf: Pointer;
  Size: NativeUInt): Boolean;
var
  W: SIZE_T;
  OldProt, Dummy: DWORD;
begin
  if FProcess = 0 then Exit(False);
  // A write over a counting site goes to the program's bytes: the site is
  // taken away first (a write into a displaced instruction would never run).
  for var Site in FCounting.SitesTouching(VA, Size) do
    WithdrawCountingSite(Site, 'a memory write over its span');
  // Where a breakpoint is planted its $CC is written, not the caller's byte.
  var Patched: TBytes := nil;
  var ToWrite := BufferKeepingPlantedInt3(VA, Buf, Size, Patched);
  // Make the page writable, even if it was read-only.
  VirtualProtectEx(FProcess, Pointer(VA), Size, PAGE_READWRITE, OldProt);
  W := 0;
  Result := WriteProcessMemory(FProcess, Pointer(VA), ToWrite, Size, W) and
    (W = Size);
  VirtualProtectEx(FProcess, Pointer(VA), Size, OldProt, Dummy);
  // The caller's bytes are the program's now, under the breakpoints as well.
  AdoptBytesWrittenUnderBreakpoints(VA, Buf, W);
  // A write over code that carries probes replaces their bytes: from now on
  // those bytes are the program's, and the patch map must not believe it
  // still holds them (a breakpoint planted there later would adopt a $CC that
  // is not in the target).
  if (W > 0) and (FPatchMap.ArmedCount > 0) then
    FPatchMap.Overwritten(VA, W);
end;

// A write over a planted breakpoint used to tell nobody: the record kept the
// byte it had saved and later restored it over what the user had written, and
// until then the breakpoint was gone from the target while its record said
// "planted". The $CC belongs to the address for as long as a record is planted
// there, so the write goes UNDER it: the target keeps the $CC and the records
// take the new byte as the program's.
function TWinDebugger.BufferKeepingPlantedInt3(VA: UInt64; Buf: Pointer; Size: NativeUInt;
  var Patched: TBytes): Pointer;
begin
  Result := Buf;
  if (Buf = nil) or (Size = 0) then
    Exit;
  for var I := 0 to FBreakpoints.Count - 1 do begin
    var BP := FBreakpoints[I];
    if (not BP.IsPlanted) or (BP.VA < VA) or (BP.VA - VA >= Size) then
      Continue;
    if Patched = nil then begin
      SetLength(Patched, Size);
      Move(Buf^, Patched[0], Size);
      Result := @Patched[0];
    end;
    Patched[BP.VA - VA] := $CC;
  end;
end;

procedure TWinDebugger.AdoptBytesWrittenUnderBreakpoints(VA: UInt64; Buf: Pointer;
  Written: NativeUInt);
begin
  if (Buf = nil) or (Written = 0) then
    Exit;
  for var I := 0 to FBreakpoints.Count - 1 do begin
    var BP := FBreakpoints[I];
    if (not BP.IsPlanted) or (BP.VA < VA) or (BP.VA - VA >= Written) then
      Continue;
    var NewByte := PByte(NativeUInt(Buf) + NativeUInt(BP.VA - VA))^;
    if BP.OrigByte = NewByte then
      Continue;
    DapLog(Format('Memory written under the breakpoint at $%x: its saved byte $%x -> $%x',
      [BP.VA, BP.OrigByte, NewByte]));
    BP.OrigByte := NewByte;
    FBreakpoints[I] := BP;
  end;
end;

// See IDebugTarget.WriteMemoryPartial: same mechanism as WriteMemoryAt (make
// the page(s) writable, attempt the write, restore protection), but reports
// the actual byte count WriteProcessMemory transferred instead of folding it
// into a Boolean. A separate body rather than WriteMemoryAt re-implemented in
// terms of this one -- WriteMemoryAt's FProcess=0 short-circuit returns False
// unconditionally regardless of Size, which a `Result = Size` wrapper around
// this function would get wrong for Size=0.
function TWinDebugger.WriteMemoryPartial(VA: UInt64; Buf: Pointer;
  Size: NativeUInt): NativeUInt;
var
  W: SIZE_T;
  OldProt, Dummy: DWORD;
begin
  Result := 0;
  if (FProcess = 0) or (Size = 0) then Exit;
  for var Site in FCounting.SitesTouching(VA, Size) do
    WithdrawCountingSite(Site, 'a memory write over its span');
  var Patched: TBytes := nil;
  var ToWrite := BufferKeepingPlantedInt3(VA, Buf, Size, Patched);
  VirtualProtectEx(FProcess, Pointer(VA), Size, PAGE_READWRITE, OldProt);
  W := 0;
  WriteProcessMemory(FProcess, Pointer(VA), ToWrite, Size, W);
  VirtualProtectEx(FProcess, Pointer(VA), Size, OldProt, Dummy);
  Result := NativeUInt(W);
  AdoptBytesWrittenUnderBreakpoints(VA, Buf, W);
  // As in WriteMemoryAt: the bytes written are the program's now.
  if (W > 0) and (FPatchMap.ArmedCount > 0) then
    FPatchMap.Overwritten(VA, W);
end;

// Build an immortal Delphi-style string buffer in the debuggee's memory and
// return a pointer to its character buffer (the address that goes into a
// string variable's slot). RefCnt = -1 marks the block as a literal so the
// RTL helpers (e.g. @UStrAsg, @UStrClr) leave it alone.
function TWinDebugger.AllocateRemoteString(const Text, TypeHint: string;
  out Ptr: UInt64): Boolean;
const
  HEADER_SIZE = 12;
var
  ElemSize:  Word;
  CodePage:  Word;
  Bytes:     TBytes;
  CharCount: Integer;
begin
  Result := False;
  Ptr    := 0;
  if FProcess = 0 then
    Exit;

  // A WideString is an OLE BSTR, not a Delphi string: the four bytes before the
  // data are a BYTE count, and there is no code page, element size or refcount
  // header at all. Building a TStrRec here and handing it over as a WideString
  // put the CHARACTER count where the byte count belongs, so reading the value
  // back gave half of it -- `changed-wide` came back as `change`.
  if TypeHint = 'WideString' then begin
    var WideBytes := Length(Text) * 2;
    var BstrSize: NativeUInt := 4 + NativeUInt(WideBytes) + 2;  // len + data + #0#0
    var BstrBase := AllocateFromStringArena(BstrSize);
    if BstrBase = 0 then
      Exit;
    var BstrBlock: TBytes;
    SetLength(BstrBlock, BstrSize);
    PInteger(@BstrBlock[0])^ := WideBytes;
    if WideBytes > 0 then
      Move(PChar(Text)^, BstrBlock[4], WideBytes);
    if not WriteMemoryAt(BstrBase, @BstrBlock[0], BstrSize) then
      Exit;
    Ptr := BstrBase + 4;
    Exit(True);
  end;

  if (TypeHint = 'AnsiString') or (TypeHint = 'RawByteString') or
     (TypeHint = 'UTF8String') then begin
    ElemSize := 1;
    if TypeHint = 'UTF8String' then
      CodePage := 65001
    else if TypeHint = 'RawByteString' then
      CodePage := 65535
    else
      CodePage := 1252;
    Bytes := TEncoding.GetEncoding(Integer(CodePage)).GetBytes(Text);
    CharCount := Length(Bytes);
  end else begin
    ElemSize  := 2;
    CodePage  := 1200;
    CharCount := Length(Text);
    SetLength(Bytes, CharCount * 2);
    if CharCount > 0 then
      Move(PChar(Text)^, Bytes[0], CharCount * 2);
  end;

  var AllocSize: NativeUInt := HEADER_SIZE + UInt64(CharCount + 1) * ElemSize;
  var Base := AllocateFromStringArena(AllocSize);
  if Base = 0 then
    Exit;

  var Block: TBytes;
  SetLength(Block, AllocSize);
  PWord(@Block[0])^    := CodePage;
  PWord(@Block[2])^    := ElemSize;
  PInteger(@Block[4])^ := -1;        // immortal literal
  PInteger(@Block[8])^ := CharCount;
  if CharCount > 0 then
    Move(Bytes[0], Block[HEADER_SIZE], Length(Bytes));

  if not WriteMemoryAt(Base, @Block[0], AllocSize) then
    Exit;
  Ptr    := Base + HEADER_SIZE;
  Result := True;
end;

// The strings AllocateRemoteString builds live until the debuggee next runs,
// not for the life of the process: their region is freed by
// ReleaseSyntheticCallLeftovers. That is what Delphi itself promises a callee
// about a string argument -- RefCnt -1 makes every assignment that keeps one
// (_UStrAsg, _LStrAsg, _WStrAsg) take a copy, and setVariable goes through
// exactly those helpers.
function TWinDebugger.AllocateFromStringArena(Size: NativeUInt): UInt64;
const
  // What one VirtualAllocEx reserves anyway: the allocation granularity.
  REGION_SIZE = 64 * 1024;
  ALIGNMENT   = 16;
begin
  Result := 0;
  if FProcess = 0 then
    Exit;
  var Aligned := (UInt64(Size) + ALIGNMENT - 1) and not UInt64(ALIGNMENT - 1);
  if (FArenaCursor = 0) or (FArenaCursor + Aligned > FArenaEnd) then begin
    var RegionSize := (Aligned + REGION_SIZE - 1) div REGION_SIZE * REGION_SIZE;
    var Region := VirtualAllocEx(FProcess, nil, RegionSize, MEM_COMMIT or MEM_RESERVE,
      PAGE_READWRITE);
    if Region = nil then
      Exit;
    FStringArenas.Add(UInt64(Region));
    FArenaCursor := UInt64(Region);
    FArenaEnd    := FArenaCursor + RegionSize;
  end;
  Result := FArenaCursor;
  Inc(FArenaCursor, Aligned);
end;

procedure TWinDebugger.FreeStringArenas;
begin
  for var Region in FStringArenas do
    VirtualFreeEx(FProcess, Pointer(Region), 0, MEM_RELEASE);
  FStringArenas.Clear;
  FArenaCursor := 0;
  FArenaEnd    := 0;
end;

procedure TWinDebugger.RetainCallResult(CalleeVA: UInt64; Kind: TCallResultKind;
  SlotVA: UInt64);

  // A nil string/interface, or an unassigned (varEmpty) Variant: nothing is
  // owed.
  function HoldsNothing(const Bytes: TBytes): Boolean;
  begin
    var Significant := Length(Bytes);
    if Kind = crkVariant then
      Significant := SizeOf(Word);   // VType
    for var I := 0 to Significant - 1 do
      if Bytes[I] <> 0 then
        Exit(False);
    Result := True;
  end;

begin
  var Item := Default(TRetainedCallResult);
  Item.Kind     := Kind;
  Item.CalleeVA := CalleeVA;
  // SizeOf(TVarData) in the TARGET: VType + 3 reserved words, then two
  // pointer-sized words (the VRecord/RecInfo pair is the widest member).
  var Size := TargetLayout.PointerSize;
  if Kind = crkVariant then
    Size := 8 + 2 * TargetLayout.PointerSize;
  SetLength(Item.Bytes, Size);
  if not ReadProcessMemoryAt(SlotVA, @Item.Bytes[0], Size) then
    Exit;
  if HoldsNothing(Item.Bytes) then
    Exit;
  FCallResults.Add(Item);
end;

// Base of the loaded module that contains VA, from the module list built out of
// the debug events (see AddressInLoadedModule for why not dbghelp first).
function TWinDebugger.ModuleBaseContaining(VA: UInt64): UInt64;
begin
  if (FImageBase <> 0) and (VA >= FImageBase) and (VA < FImageBase + FImageSize) then
    Exit(FImageBase);
  for var KV in FDllBases do begin
    var Size: UInt64 := 0;
    if FDllSizes.TryGetValue(KV.Key, Size) and (VA >= KV.Value) and (VA < KV.Value + Size) then
      Exit(KV.Value);
  end;
  EnsureSymInitialized;
  Result := SymGetModuleBase64(FProcess, VA);
end;

// The RTL routine that finalizes a value of Kind, in the copy of the RTL that
// ALLOCATED it: the one in the callee's module. A process can hold more than one
// RTL (a statically linked exe and rtl<ver>.bpl, or a DLL with its own), each
// with its own memory manager, and releasing through the wrong one frees a block
// into a heap that never owned it. Same search as System.ExceptObject in
// TryGetHandlerException: a symbol in the callee's module, else the export
// directory -- the callee's module first, then the others, which in a packaged
// application is where rtl<ver>.bpl (no debug information) exports it.
function TWinDebugger.TryResolveFinalizer(Kind: TCallResultKind; CalleeVA: UInt64;
  out FnVA: UInt64): Boolean;
const
  SYMBOLS: array[TCallResultKind] of string = (
    'System.@UStrClr', 'System.@LStrClr', 'System.@WStrClr', 'System.@IntfClear',
    'System.Variants.@VarClr');
  // Read from rtl290.bpl (tdump -ee -m), both bitnesses.
  EXPORTS_X64: array[TCallResultKind] of AnsiString = (
    '_ZN6System8_UStrClrEPv', '_ZN6System8_LStrClrEPv', '_ZN6System8_WStrClrEPv',
    '_ZN6System10_IntfClearERNS_15DelphiInterfaceINS_10IInterfaceEEE',
    '_ZN6System8Variants7_VarClrER8TVarData');
  EXPORTS_X86: array[TCallResultKind] of AnsiString = (
    '@System@@UStrClr$qqrpv', '@System@@LStrClr$qqrpv', '@System@@WStrClr$qqrpv',
    '@System@@IntfClear$qqrr44System@%DelphiInterface$17System@IInterface%',
    '@System@Variants@@VarClr$qqrr8TVarData');

  function TryCalleeModuleSymbol(ModBase: UInt64; out VA: UInt64): Boolean;
  begin
    VA := 0;
    if FDebugInfo = nil then
      Exit(False);
    for var Rva in FDebugInfo.NameToRvaCandidates(SYMBOLS[Kind]) do begin
      var Candidate := RvaToVA(Rva);
      if (ModBase <> 0) and (ModuleBaseContaining(Candidate) <> ModBase) then
        Continue;
      VA := Candidate;
      Exit(True);
    end;
    Result := False;
  end;

  function TryExport(ModBase: UInt64; out VA: UInt64): Boolean;
  begin
    var ExportName := EXPORTS_X86[Kind];
    if TargetLayout.PointerSize = 8 then
      ExportName := EXPORTS_X64[Kind];
    Result := TryResolveExportedRoutine(ModBase, ExportName, VA);
  end;

  function TryAnyOtherModuleExport(ModBase: UInt64; out VA: UInt64): Boolean;
  begin
    for var KV in FDllBases do
      if (KV.Value <> ModBase) and TryExport(KV.Value, VA) then
        Exit(True);
    Result := (FImageBase <> ModBase) and TryExport(FImageBase, VA);
  end;

begin
  var ModBase := ModuleBaseContaining(CalleeVA);
  var CacheKey := Format('%x:%d', [ModBase, Ord(Kind)]);
  if FFinalizerCache.TryGetValue(CacheKey, FnVA) then
    Exit(True);
  Result := TryCalleeModuleSymbol(ModBase, FnVA) or TryExport(ModBase, FnVA) or
            TryAnyOtherModuleExport(ModBase, FnVA);
  if Result then
    FFinalizerCache.AddOrSetValue(CacheKey, FnVA);
end;

// Hands the RTL a COPY of the value in the scratch slot -- the slot the call
// returned it in has been reused since -- and lets the finalizer clear it: a
// string's reference count drops (freeing it at zero), a BSTR is freed, an
// interface is released, a Variant is cleared.
procedure TWinDebugger.FinalizeCallResult(const Item: TRetainedCallResult);
const
  KIND_NAMES: array[TCallResultKind] of string = (
    'UnicodeString', 'AnsiString', 'WideString', 'interface', 'Variant');
begin
  var FnVA: UInt64;
  if not TryResolveFinalizer(Item.Kind, Item.CalleeVA, FnVA) then begin
    DapLog(Format('Call result not released: no RTL finalizer for a %s found for the ' +
      'module of 0x%x', [KIND_NAMES[Item.Kind], Item.CalleeVA]));
    Exit;
  end;
  var Cell := GetRemoteScratchSlot(Length(Item.Bytes));
  if (Cell = 0) or not WriteMemoryAt(Cell, @Item.Bytes[0], Length(Item.Bytes)) then
    Exit;
  var IntResult, FloatResult: UInt64;
  if not RunMethodCall(FnVA, [Cell], [sakOrdinal], IntResult, FloatResult) then
    DapLog(Format('Call result not released: finalizing a %s failed (%s)',
      [KIND_NAMES[Item.Kind], FLastSyntheticCallError]));
end;

// Runs just before the debuggee runs again. Deferred while stopped on a
// first-chance exception -- no synthetic call can be made there (see
// RunMethodCall) -- to the next resume that allows one; the string regions wait
// with the results, which may point into them.
procedure TWinDebugger.ReleaseSyntheticCallLeftovers;
begin
  if (FCallResults.Count = 0) and (FStringArenas.Count = 0) then
    Exit;
  if (FProcess = 0) or FHasExited then begin
    DiscardSyntheticCallLeftovers;
    Exit;
  end;
  if FPendingContinueStatus <> DBG_CONTINUE then
    Exit;
  var Pending := FCallResults.ToArray;
  FCallResults.Clear;
  for var Item in Pending do
    FinalizeCallResult(Item);
  FreeStringArenas;
end;

// The process is gone, and its memory with it.
procedure TWinDebugger.DiscardSyntheticCallLeftovers;
begin
  FCallResults.Clear;
  FStringArenas.Clear;
  FArenaCursor := 0;
  FArenaEnd    := 0;
  FFinalizerCache.Clear;
end;

{ ---------------------------------------------------------------------------
  Synthetic-call ABI. These two are the ONLY calling-convention-aware parts of
  the synthetic-call machinery; the event pump around them is architecture
  neutral and stays shared. A 32-bit target replaces exactly these two: Delphi's
  `register` convention puts the first three arguments in EAX/EDX/ECX with the
  rest pushed right-to-left, has no shadow space, and returns floats on the x87
  stack rather than in an SSE register.
  --------------------------------------------------------------------------- }

// Places a synthetic call frame for POSITIONAL arguments and points the thread
// at FuncVA, with the return address aimed at our INT3 trap page.
function TWinDebugger.PrepareSyntheticCall(TH: THandle; FuncVA: UInt64;
  const ArgValues: array of UInt64; const ArgKinds:  array of TSyntheticArgKind;
  const SavedCtx: TContext): Boolean;
var
  CallCtx: TContext;
  IntRegs: array[0..3] of UInt64;  // RCX, RDX, R8, R9 (after arg dispatch)
  XmmRegs: array[0..3] of UInt64;
  Stack:   array of UInt64;        // args 5+ in order
begin
  Result := False;
  // Win64 ABI: argument N (1-based) lands in either an integer register
  // (RCX/RDX/R8/R9) or a float register (XMM0/1/2/3) based on its kind,
  // BUT IN BOTH CASES by POSITION. Args 5+ go to the stack at
  // [RSP+32+(I-4)*8]. We don't overlap int and float regs because Delphi
  // does not use the "shadow" classification trick: each arg position
  // commits exactly one register.
  IntRegs[0] := 0; IntRegs[1] := 0; IntRegs[2] := 0; IntRegs[3] := 0;
  XmmRegs[0] := 0; XmmRegs[1] := 0; XmmRegs[2] := 0; XmmRegs[3] := 0;
  SetLength(Stack, 0);
  // On x64 the WIDTH never matters: every argument occupies one 8-byte slot by
  // position, and the kind only chooses the register file. A Single already
  // arrives as its 4-byte pattern in the low half of the value, which is exactly
  // what the callee reads out of XMM. Extended is a true alias of Double here.
  for var I := 0 to High(ArgValues) do begin
    if I < 4 then begin
      if ArgKinds[I] in [sakSingle, sakDouble, sakExtended] then
        XmmRegs[I] := ArgValues[I]
      else
        IntRegs[I] := ArgValues[I];
    end else
      Stack := Stack + [ArgValues[I]];
  end;

  CallCtx := SavedCtx;
  // RSP: 16-align down, then reserve 32 (shadow) + 8 (ret) + 8*Length(Stack)
  // for stacked args. After the (synthetic) call instruction the callee
  // sees RSP at 8 mod 16, so we mimic that.
  var StackBytes: NativeUInt := 32 + 8 + 8 * NativeUInt(Length(Stack));
  // Round StackBytes up to a multiple of 16 so the post-push RSP stays
  // 8 mod 16 -- strictly we need: (CallCtx.Rsp + 8) mod 16 = 0 after
  // pushing the return address. The align-down + -StackBytes math below
  // achieves that when StackBytes == 8 (mod 16).
  if (StackBytes mod 16) <> 8 then
    Inc(StackBytes, 16 - ((StackBytes - 8) mod 16));
  CallCtx.Rsp := (SavedCtx.Rsp and not UInt64(15)) - StackBytes;
  // Write return address at [RSP].
  if not WriteMemoryAt(CallCtx.Rsp, @FRemoteCallTrap, 8) then Exit;
  // Stacked args: with the return address at [RSP], the callee's 32-byte
  // shadow (home) space is [RSP+8 .. RSP+39], so the 5th argument lives at
  // [RSP+40], the 6th at [RSP+48], ... Writing them at [RSP+32] would land
  // the 5th arg in R9's home slot (clobbered by the callee's own spills)
  // while the callee reads garbage from the real +40 slot.
  for var I := 0 to High(Stack) do
    if not WriteMemoryAt(CallCtx.Rsp + 40 + UInt64(I) * 8, @Stack[I], 8) then Exit;
  CallCtx.Rip := FuncVA;
  CallCtx.Rcx := IntRegs[0]; CallCtx.Rdx := IntRegs[1];
  CallCtx.R8  := IntRegs[2]; CallCtx.R9  := IntRegs[3];
  PUInt64(@CallCtx.Xmm0)^ := XmmRegs[0];
  PUInt64(@CallCtx.Xmm1)^ := XmmRegs[1];
  PUInt64(@CallCtx.Xmm2)^ := XmmRegs[2];
  PUInt64(@CallCtx.Xmm3)^ := XmmRegs[3];
  CallCtx.EFlags := CallCtx.EFlags and (not DWORD($100)); // clear TF
  Result := SetThreadContext(TH, CallCtx);
end;

// Reads the return value out of the thread that has just hit the return trap.
function TWinDebugger.ReadSyntheticCallResult(TH: THandle;
  out IntResult, FloatResultLow: UInt64): Boolean;
var
  PostCtx: TContext;
begin
  IntResult      := 0;
  FloatResultLow := 0;
  PostCtx := Default(TContext);
  PostCtx.ContextFlags := CONTEXT_FULL or CONTEXT_FLOATING_POINT;
  Result := GetThreadContext(TH, PostCtx);
  if not Result then Exit;
  IntResult      := PostCtx.Rax;
  FloatResultLow := PUInt64(@PostCtx.Xmm0)^;
end;

// Hijacks the stopped thread to invoke an RTL helper such as @UStrAsg.
// Saves the thread's context, places a synthetic call (return address points
// to a 0xCC trap page we own), pumps WaitForDebugEvent until that trap fires,
// then restores the original context. While we wait, debug events for other
// threads or unrelated exceptions are passed through unchanged so the
// debuggee doesn't hang.
function TWinDebugger.RunMethodCall(FuncVA: UInt64;
  const ArgValues: array of UInt64; const ArgKinds:  array of TSyntheticArgKind;
  out IntResult, FloatResultLow: UInt64): Boolean;
var
  TH:       THandle;
  SavedCtx: TContext;
  Ev:       TDebugEvent;
begin
  Result    := False;
  IntResult      := 0;
  FloatResultLow := 0;
  // Cleared per call so a caller can never attribute an OLD failure's reason to
  // a new one -- a stale "EAccessViolation" on an unrelated expression would be
  // worse than no reason at all.
  FLastSyntheticCallError := '';
  if Length(ArgValues) <> Length(ArgKinds) then Exit;
  TH := ThreadHandle(FStoppedTid);
  if (TH = 0) or (FProcess = 0) or (FuncVA = 0) then Exit;
  // Stopped on a first-chance exception: the pending debug event must be
  // continued with DBG_EXCEPTION_NOT_HANDLED so the program's own handler
  // runs. A synthetic call would consume that event with DBG_CONTINUE,
  // swallowing the exception and desynchronising FPendingContinueStatus
  // from the trap event it later applies to. Refuse the call instead.
  if FPendingContinueStatus <> DBG_CONTINUE then begin
    DapLog('RunMethodCall: refused while stopped on an exception ' +
      '(pending continue status would be lost)');
    Exit;
  end;

  // Lazy-allocate the INT3 return-trap (same one used by RunRemoteCallEx).
  if FRemoteCallTrap = 0 then begin
    var Trap := VirtualAllocEx(FProcess, nil, 1, MEM_COMMIT or MEM_RESERVE,
      PAGE_EXECUTE_READWRITE);
    if Trap = nil then Exit;
    var Cc: Byte := $CC;
    if not WriteMemoryAt(UInt64(Trap), @Cc, 1) then Exit;
    FRemoteCallTrap := UInt64(Trap);
  end;

  SavedCtx := Default(TContext);
  // CONTEXT_FLOATING_POINT is load-bearing, not defensive. On a 32-bit target
  // the callee returns floats on the x87 stack and the capture stub leaves the
  // value there (popping it is the caller's job by the x87 ABI, and the stub is
  // not the caller). Restoring the FP state below is what discards it. Without
  // that flag every float-returning evaluation leaks one x87 slot and overflows
  // the debuggee's FPU on the eighth -- silently, because ST(0) still reads
  // correctly right up until it wraps.
  SavedCtx.ContextFlags := CONTEXT_FULL or CONTEXT_FLOATING_POINT;
  if not GetThreadContext(TH, SavedCtx) then Exit;

  if not PrepareSyntheticCall(TH, FuncVA, ArgValues, ArgKinds, SavedCtx) then
    Exit;

  // In a call before the stop's event is continued: that continue must find
  // the call in flight, or the hold (ApplyRearmHold) suspends every other
  // thread for as long as the call runs -- the calling thread owes a re-arm
  // when a condition calls a function at a breakpoint hit, and a function
  // waiting on another thread then waited until the watchdog below gave up.
  AtomicExchange(FAbortRemoteCall, 0);
  AtomicExchange(FInRemoteCall, 1);
  // The event the stop holds is the event thread's (ResumeTid): at a pause or
  // an attach stop that is the break-in thread, not the reported one. A
  // continue under the reported thread's id failed, the event stayed
  // outstanding, the whole process stayed frozen, and the call was abandoned by
  // its watchdog -- every call at a pause. From the call's trap on, the event
  // held is the calling thread's own (ContinueAsIs).
  ReleasePendingEvent(DBG_CONTINUE);
  // Planted breakpoints the CALLING thread is skipping inside the injected
  // call: tid -> BP VA whose INT3 is temporarily removed while its real
  // instruction single-steps. Another thread steps off a breakpoint through a
  // pending re-arm, as in the main loop (it may still be stepping when the
  // call ends).
  var PendingSkips := TDictionary<DWORD, UInt64>.Create;
  // The calling thread was running past a `rep` before the call (a stop in
  // the middle of it): that run is its context's, and the call leaves it alone.
  var CallerHadRun := FRunPasts.ContainsKey(FStoppedTid);
  // Cancellation + watchdog: the injected call may never return to our trap (a
  // getter that blocks on a wait, spins, or enters a message loop). Pump with a
  // short timeout instead of INFINITE; on a user abort request (a control
  // command arrived -- step/continue/pause/disconnect) or the watchdog
  // deadline, force the call thread's RIP to our INT3 trap so the very next
  // event completes the call as a FAILURE rather than hanging the adapter.
  const REMOTE_CALL_TIMEOUT_MS = 8000;
  // A call made INSIDE an auto-call window was not asked for individually, so
  // it gets a budget an order of magnitude smaller: the user is waiting on a
  // panel that renders many rows, not on this one getter. Both numbers live
  // here, together, so the policy is one place to read rather than
  // milliseconds scattered through the layers that request a call.
  const REMOTE_CALL_AUTO_TIMEOUT_MS = 400;
  var CallDeadline := GetTickCount64 + UInt64(REMOTE_CALL_TIMEOUT_MS);
  if FAutoCallDepth > 0 then begin
    // Whichever runs out first: this call's own reduced budget, or what is left
    // of the window shared by the whole burst.
    CallDeadline := GetTickCount64 + UInt64(REMOTE_CALL_AUTO_TIMEOUT_MS);
    if FAutoCallDeadline < CallDeadline then
      CallDeadline := FAutoCallDeadline;
  end;
  var Aborted := False;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Inc(FSyntheticCallSeq);   // wraps
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  Inc(FProgramOutputHoldDepth);
  try
    while True do begin
      // The callee may write to a captured stdout: keep the pipe from filling,
      // or the call blocks in WriteFile until the watchdog gives up on it.
      DrainDebuggeeStdio;
      if not WaitForDebugEvent(Ev, 100) then begin
        // No debug event this slice. Abort the call if a control command asked
        // us to, or the watchdog expired; if a forced abort already happened
        // and its trap never surfaced, restore and fail hard.
        var WatchdogHit := GetTickCount64 > CallDeadline;
        if (not Aborted) and
           ((AtomicCmpExchange(FAbortRemoteCall, 0, 1) = 1) or WatchdogHit) then begin
          DapLog(Format('RunMethodCall: aborting in-flight call (%s) -> forcing trap',
            [BoolToStr(WatchdogHit, True)]));
          if SuspendThread(TH) <> DWORD(-1) then begin
            var AbCtx := Default(TContext);
            AbCtx.ContextFlags := CONTEXT_CONTROL;
            if GetThreadContext(TH, AbCtx) then begin
              AbCtx.Rip := FRemoteCallTrap;
              SetThreadContext(TH, AbCtx);
            end;
            ResumeThread(TH);
          end;
          Aborted     := True;
          CallDeadline := GetTickCount64 + 2000; // bound the forced-trap window
        end
        else if Aborted and WatchdogHit then begin
          DapLog('RunMethodCall: forced trap did not surface -> hard restore');
          SetThreadContext(TH, SavedCtx);
          Result := False;
          Exit;
        end;
        Continue;
      end;
      // The event in hand is this one now (the stop's own was continued above).
      NoteEventInHand(Ev);
      if FRearmExemptOwners.Count > 0 then
        FRearmExemptOwners.Remove(Ev.dwThreadId);
      // Nothing leaves the handling of one event (RecoverFromAFailedCallEvent).
      try
        if Assigned(DebugEventHookForTests) then
          DebugEventHookForTests(Ev, True);
        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsBreakpointExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) and
           (UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress) = FRemoteCallTrap) and
           (Ev.dwThreadId = FStoppedTid) then begin
          ReadSyntheticCallResult(TH, IntResult, FloatResultLow);
          SetThreadContext(TH, SavedCtx);
          // Held in place of the stop's event, its thread as it was before the
          // call: whoever continues it continues it as it stands.
          FEventInHand.ContinueAsIs := True;
          // When the trap is the one WE forced to abort a hung call, the RAX/XMM0
          // just read are meaningless -- report failure so the caller surfaces
          // `<evaluation cancelled>` rather than a garbage value.
          if Aborted then
            DapLog('RunMethodCall: aborted call reached forced trap -> fail');
          Result := not Aborted;
          Exit;
        end;

        // A code patch, ahead of the breakpoint handling below as in the main
        // loop. A probe the CALL ran through is not a line the program
        // executed: it is consumed without a record and armed again when the
        // call ends (the finally below).
        if FPatchMap.Active and (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsBreakpointExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) and
           ConsumeCodePatchTrapInCall(Ev) then
          Continue;
        // A counting site entered by $CC: another thread's pass is counted,
        // the call's own is not; either thread runs the instruction.
        if FCounting.HasEntered and (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsBreakpointExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) and
           ConsumeEnteredTrapInCall(Ev, PendingSkips) then
          Continue;

        // A planted breakpoint (user BP or transient step BP) fired inside the
        // injected call. Plain DBG_CONTINUE would resume at VA+1 with the 0xCC
        // still in place: the patched-out instruction never executes and the
        // callee corrupts (typically an AV that aborts the watch). Skip the BP
        // transparently instead: restore the original byte, rewind RIP,
        // single-step the real instruction, re-plant, keep pumping. No stop is
        // surfaced (DAP has no nested-stop concept) and HitCount stays
        // untouched -- this is debugger-induced execution, not a program stop.
        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsBreakpointExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) then begin
          var HitVA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
          // The end of a thread's run past a `rep` (the rest of a breakpoint's
          // re-arm, released by the call). Skipped as a planted breakpoint, the
          // run never ended: its re-arm stayed owed, the `rep`'s byte stayed
          // away, and the hold then suspended every other thread at every
          // continue while that thread ran free.
          var RunEndsHere := (FRunPasts.Count > 0) and FRunPasts.ContainsKey(Ev.dwThreadId) and
            (FRunPasts[Ev.dwThreadId].ToVA = HitVA);
          if RunEndsHere and FinishRunPastInCall(Ev, HitVA, PendingSkips, CallerHadRun) then
            Continue;
          // "Ours" is not only an address whose $CC is in place now. Two threads
          // can execute the same $CC almost together: the first one's stop is
          // reported and the address suspended, and the second one's event is
          // still queued when a watch or a condition makes this call. Its PC is
          // one byte into the instruction. Treated as "not ours" it was
          // continued there; it must be put back on the instruction like any
          // other. The byte test keeps a program's own `int3` under a suspended
          // record out of this: that one really did execute.
          var CurrentByte: Byte := $CC;
          var StaleHit := (PlantedRecordAt(HitVA) < 0) and (FindBreakpointByVA(HitVA) >= 0) and
            ReadByte(HitVA, CurrentByte) and (CurrentByte <> $CC);
          if (PlantedRecordAt(HitVA) >= 0) or StaleHit then begin
            SuspendInt3At(HitVA);
            SetRIP(Ev.dwThreadId, HitVA);
            DapLog(Format('RunMethodCall: skipping planted BP at $%x (tid=%d)',
              [HitVA, Ev.dwThreadId]));
            // The old way for the calling thread, whose context goes back
            // when the call ends, and for a run's end the seam leaves alone.
            if (Ev.dwThreadId = FStoppedTid) or
               (RunEndsHere and RearmHoldSeamsForTests.LeaveRunEndsInCalls) then begin
              SetTrapFlag(Ev.dwThreadId, True);
              PendingSkips.AddOrSetValue(Ev.dwThreadId, HitVA);
              ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
              Continue;
            end;
            // Another thread steps off it through a pending re-arm, which
            // decides nothing and counts no hit, as in the main loop: its
            // single step may arrive here or after the call, and a `rep`
            // there is run past as one instruction. A re-arm it owed another
            // address is complete: a thread executes one instruction between
            // two traps, so it has left that instruction behind.
            var Owed: TPendingRearm;
            if FPendingRearms.TryGetValue(Ev.dwThreadId, Owed) and (Owed.VA <> HitVA) then
              CompletePendingRearm(Ev.dwThreadId, True, 'it trapped elsewhere inside a synthetic call');
            if FPendingRearms.ContainsKey(Ev.dwThreadId) then begin
              SetTrapFlag(Ev.dwThreadId, True);
              SetRearmEventSinceOnVA(Ev.dwThreadId, False);
            end else
              ArmPendingRearm(Ev.dwThreadId, HitVA, True);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Continue;
          end;
          // The same trap for a breakpoint whose record is GONE: removed at the
          // stop this call is made at, while another thread's trap on it was
          // queued. Falling through to the plain continue at the bottom resumed
          // that thread one byte into its instruction.
          if LateTrapOfARemovedBreakpoint(Ev.dwThreadId, HitVA) then begin
            RewindLateBreakpointTrap(Ev.dwThreadId, HitVA, 'RunMethodCall');
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Continue;
          end;
        end;

        // A hardware watchpoint fired while the synthetic call was running. DR6
        // must be sampled before anything else touches this thread's context --
        // docs/TRAPS.md, the ordering that made increment 2's WOW64 measurement
        // observable in the first place -- or the bits leak into the FIRST
        // ordinary step after the call returns, and that step is misread as a
        // watchpoint hit. Increment 4 decision: a watchpoint hit during a
        // synthetic call aborts the call exactly like a raise (the model this
        // whole function already follows) -- silently swallowing it would make
        // code invoked by evaluation behave differently from the same code
        // running normally, and the user's own watchpoint would go unreported.
        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsSingleStepExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) then begin
          var Trap := TakeDebugTrapCause(Ev.dwThreadId);
          if Trap.FiredSlots <> 0 then begin
            RecordWatchpointHit(Ev.dwThreadId, Trap.FiredSlots,
              UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress));
            DapLog(Format('RunMethodCall: watchpoint fired mid-call (tid=%d addr=$%x) ' +
              '-> aborting', [Ev.dwThreadId, FLastWatchHit.Address]));
            FLastSyntheticCallError := Format(
              'data breakpoint hit during evaluation (thread %d wrote %s)',
              [Ev.dwThreadId, FLastWatchHit.Description]);
            SetThreadContext(TH, SavedCtx);
            // A data breakpoint traps after the write: DBG_CONTINUE is its
            // status, whoever continues it.
            FEventInHand.ContinueAsIs := True;
            Result := False;
            Exit;
          end;
        end;

        // Completion of a BP skip: the real instruction executed, re-plant the
        // INT3 so the breakpoint keeps working for normal execution.
        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           IsSingleStepExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) then begin
          var StepVA := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
          var SkipVA: UInt64;
          if PendingSkips.TryGetValue(Ev.dwThreadId, SkipVA) then begin
            SetTrapFlag(Ev.dwThreadId, False);
            // A `rep` under the breakpoint: the single step retired one
            // iteration. The thread runs on to the instruction after it, the
            // byte still away (FinishRunPastInCall puts it back there).
            var RepLength := 0;
            if (StepVA = SkipVA) and not ((Ev.dwThreadId = FStoppedTid) and CallerHadRun) then
              RepLength := RepStringLengthAt(SkipVA);
            if RepLength > 0 then begin
              {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
              StartRunPast(Ev.dwThreadId, SkipVA, SkipVA + UInt64(RepLength), False);
              {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
              ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
              Continue;
            end;
            PendingSkips.Remove(Ev.dwThreadId);
            RearmInt3At(SkipVA);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Continue;
          end;
          // The single step of ANOTHER thread's pending re-arm (a logpoint it hit
          // just before the stop this call is made at, a breakpoint it met
          // during the call). The main loop is not running to see it, and
          // swallowing it here left that address without its $CC for good. The
          // calling thread's own entry is not touched: its trap flag is part of
          // the context saved above and comes back with it.
          if (Ev.dwThreadId <> FStoppedTid) and FPendingRearms.ContainsKey(Ev.dwThreadId) then begin
            var Other := FPendingRearms[Ev.dwThreadId];
            SetTrapFlag(Ev.dwThreadId, False);
            // A `rep` under the breakpoint, as in the main loop: planted again
            // here, the byte stopped the thread on every iteration, one event
            // each, for as long as the call ran.
            var RepLength := 0;
            if StepVA = Other.VA then
              RepLength := RepStringLengthAt(StepVA);
            if RepLength > 0 then begin
              {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
              StartRunPast(Ev.dwThreadId, StepVA, StepVA + UInt64(RepLength), True);
              {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
              ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
              Continue;
            end;
            FPendingRearms.Remove(Ev.dwThreadId);
            RearmInt3At(Other.VA);
            ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
            Continue;
          end;
        end;

        // The injected call raised (or faulted) instead of returning to the
        // trap. Letting it run would unwind PAST our synthetic frame -- the
        // trap is never reached, this loop spins/blocks forever (the watch
        // hangs the whole adapter), and the exception can resume the program
        // from a real up-stack handler, corrupting the stopped state. Abort
        // here while the thread is cleanly stopped at the exception event:
        // restore the pre-call context and report failure, exactly like the
        // success path leaves the debuggee frozen at the original stop.
        // Only genuine faults trigger the abort -- a Delphi raise, an access
        // violation, or any second-chance exception on the call's thread.
        // Benign first-chance noise (e.g. STATUS_GUARD_PAGE_VIOLATION on stack
        // growth) is passed through with DBG_CONTINUE so legitimate calls that
        // touch a guard page still complete.
        // A fault of another thread in the trampoline of a counting probe is
        // sent back to the program's address as in the main loop: continued
        // where it stands it would fault there again for as long as the call
        // runs. (The calling thread's fault ends the call below; its context
        // goes back to the stop, trampoline or not.)
        if FCounting.Active and (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           (Ev.dwThreadId <> FStoppedTid) and
           (not IsBreakpointExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode)) and
           (not IsSingleStepExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode)) and
           RedirectTrampolineFault(Ev) then
          Continue;

        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           (Ev.dwThreadId = FStoppedTid) then begin
          var FaultCode := Ev.Exception.ExceptionRecord.ExceptionCode;
          var SecondChance := Ev.Exception.dwFirstChance = 0;
          if (FaultCode = $0EEDFADE) or (FaultCode = EXCEPTION_ACCESS_VIOLATION) or
             SecondChance then begin
            DapLog(Format('RunMethodCall: ABORT fault=0x%.8x secondChance=%s -> fail',
              [FaultCode, BoolToStr(SecondChance, True)]));
            // WHY it failed, captured HERE because this is the only moment it is
            // knowable: the exception record is in hand and the debuggee is still
            // frozen at the fault. A caller that sees only False can say
            // "invocation failed", which tells the user nothing they did not
            // already see.
            FLastSyntheticCallError := '';
            if FaultCode = $0EEDFADE then begin
              var ObjAddr: UInt64 := 0;
              var ExcClass := '';
              if Ev.Exception.ExceptionRecord.NumberParameters >= 2 then begin
                ObjAddr  := Ev.Exception.ExceptionRecord.ExceptionInformation[1];
                ExcClass := ReadDelphiExceptionClass(ObjAddr);
              end;
              if (ExcClass = '') and (Ev.Exception.ExceptionRecord.NumberParameters >= 1) then begin
                ObjAddr  := Ev.Exception.ExceptionRecord.ExceptionInformation[0];
                ExcClass := ReadDelphiExceptionClass(ObjAddr);
              end;
              if ExcClass <> '' then begin
                FLastSyntheticCallError := ExcClass;
                var ExcMsg := ReadDelphiExceptionMessage(ObjAddr);
                if ExcMsg <> '' then
                  FLastSyntheticCallError := ExcClass + ': ' + ExcMsg;
              end
              else
                FLastSyntheticCallError := 'a Delphi exception was raised';
            end
            else if FaultCode = EXCEPTION_ACCESS_VIOLATION then
              FLastSyntheticCallError := 'access violation'
            else
              FLastSyntheticCallError :=
                Format('unhandled exception 0x%.8x', [FaultCode]);
            SetThreadContext(TH, SavedCtx);
            // The fault is the call's, and the thread no longer stands where it
            // raised it: continued as it stands, never handed on as unhandled.
            FEventInHand.ContinueAsIs := True;
            Result := False;
            Exit;
          end;
        end;

        // A thread naming itself while the injected call runs: the main dispatch
        // never sees this event, so consume the announcement here too. The event
        // then falls through to the plain DBG_CONTINUE at the bottom, which is
        // exactly the right disposition for it.
        if (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
           (Ev.Exception.ExceptionRecord.ExceptionCode = MS_VC_EXCEPTION) then
          CaptureAnnouncedThreadName(Ev);

        // OutputDebugString from inside the call: held like the stdio text, then
        // the plain DBG_CONTINUE at the bottom.
        if Ev.dwDebugEventCode = OUTPUT_DEBUG_STRING_EVENT then
          ReportProgramOutput(ReadDebugStringText(Ev));

        // Track threads born/dying while the call runs so a skip on a brand-new
        // thread can still resolve its handle through ThreadHandle().
        if Ev.dwDebugEventCode = CREATE_THREAD_DEBUG_EVENT then begin
          FThreads.AddOrSetValue(Ev.dwThreadId, Ev.CreateThread.hThread);
          TellSamplerAboutThread(Ev.dwThreadId, Ev.CreateThread.hThread, True);
        end
        else if Ev.dwDebugEventCode = EXIT_THREAD_DEBUG_EVENT then begin
          // Out of the hold's set before its handle is closed, and the re-arm
          // it owed (a breakpoint it stepped off during the call) completes.
          DropFromRearmHold(Ev.dwThreadId, False);
          FRearmExemptOwners.Remove(Ev.dwThreadId);
          if Ev.dwThreadId <> FStoppedTid then
            CompletePendingRearm(Ev.dwThreadId, False, 'the thread exited during a synthetic call');
          TellSamplerAboutThread(Ev.dwThreadId, 0, False);
          var DeadTH: THandle;
          if FThreads.TryGetValue(Ev.dwThreadId, DeadTH) then begin
            CloseHandle(DeadTH);
            FThreads.Remove(Ev.dwThreadId);
          end;
          FThreadNames.Remove(Ev.dwThreadId);
        end;

        // A module the call loaded or unloaded. The patches of an unloaded
        // mapping are bytes that are gone: dropped now. Everything else such an
        // event means -- the engine's tables, the session's module record, its
        // symbols and breakpoints -- is the main loop's, at its next turn
        // (DeliverModuleEventsSeenInCalls), in the order the events came. A
        // module unloaded and loaded again at the same address is a NEW mapping
        // (no byte of ours is in it): both events are delivered.
        if (Ev.dwDebugEventCode = UNLOAD_DLL_DEBUG_EVENT) or
           (Ev.dwDebugEventCode = LOAD_DLL_DEBUG_EVENT) then
          NoteModuleEventSeenInCall(Ev);

        // The injected call exited the whole process: nothing to restore.
        if Ev.dwDebugEventCode = EXIT_PROCESS_DEBUG_EVENT then begin
          Result := False;
          Exit;
        end;

        ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
      except
        on E: Exception do begin
          if not RecoverFromAFailedCallEvent(Ev, TH, SavedCtx, E) then begin
            Result := False;
            Exit;
          end;
          Continue;
        end;
      end;
    end;
  finally
    // Leaving with a skip still in flight (trap fired on the main thread
    // while another thread was mid-skip): re-plant now. The skipped thread's
    // RIP is still AT the BP, so the re-planted INT3 fires again on resume
    // and the regular BP machinery handles it -- the breakpoint is not lost.
    for var KV in PendingSkips do
      RearmInt3At(KV.Value);
    PendingSkips.Free;
    // A run past a `rep` the calling thread started inside the call ends with
    // it: its context goes back to the stop.
    if (not CallerHadRun) and FRunPasts.ContainsKey(FStoppedTid) then
      AbandonRunPast(FStoppedTid);
    // A module this call loaded has finished loading only if the call
    // returned: a call cut short can have left the loader half-way.
    for var I := 0 to FModuleEventsSeenInCall.Count - 1 do begin
      var Seen := FModuleEventsSeenInCall[I];
      if (not Seen.IsLoad) or (Seen.CallSeq <> FSyntheticCallSeq) then
        Continue;
      Seen.CallReturned := Result;
      FModuleEventsSeenInCall[I] := Seen;
    end;
    // The probes the call ran through go back, after the breakpoints: where a
    // breakpoint holds the byte again the probe takes the program's byte from
    // it and writes nothing.
    if FPatchMap.Active and (FProcess <> 0) and not FHasExited then
      FPatchMap.RearmSuspended(PlantedBreakpointBytes);
    AtomicExchange(FInRemoteCall, 0);
    // What the callee wrote last is in the pipe already, the debuggee frozen.
    DrainDebuggeeStdio;
    Dec(FProgramOutputHoldDepth);
    if FProgramOutputHoldDepth = 0 then
      ReleaseHeldProgramOutput;
  end;
end;

function TWinDebugger.RunRemoteCall(FuncVA: UInt64;
  Arg0, Arg1: UInt64): Boolean;
var
  IntDummy, FloatDummy: UInt64;
begin
  Result := RunRemoteCallEx(FuncVA, Arg0, Arg1, 0, 0, IntDummy, FloatDummy);
end;

function TWinDebugger.RunRemoteCallEx(FuncVA: UInt64;
  Arg0, Arg1, Arg2, Arg3: UInt64; out IntResult, FloatResultLow: UInt64): Boolean;
begin
  // Thin wrapper over RunMethodCall so there is exactly ONE synthetic-call
  // event pump. The historical separate implementation here lacked the
  // abort-on-raise / EXIT_PROCESS handling: a property getter that raised
  // (or exited the process) left WaitForDebugEvent(INFINITE) spinning and
  // hung the whole adapter.
  Result := RunMethodCall(FuncVA, [Arg0, Arg1, Arg2, Arg3],
    [sakOrdinal, sakOrdinal, sakOrdinal, sakOrdinal], IntResult, FloatResultLow);
end;

function TWinDebugger.SetStringVariable(VarAddr: UInt64; const Text, TypeHint: string): Boolean;
var
  HelperName: string;
  HelperRva:  UInt64;
  NewPtr:     UInt64;
begin
  Result := False;
  if (TypeHint = 'UnicodeString') or (TypeHint = 'string') then
    HelperName := '@UStrAsg'
  // A WideString needs its OWN helper. _UStrAsg treats the destination as a
  // refcounted Delphi string and touches a refcount field that a BSTR does not
  // have, writing over the four bytes that ARE its length. _WStrAsg copies the
  // source into a BSTR the RTL allocates itself, which also means the block
  // allocated above is never handed to SysFreeString.
  else if TypeHint = 'WideString' then
    HelperName := '@WStrAsg'
  else if (TypeHint = 'AnsiString') or (TypeHint = 'RawByteString') or
          (TypeHint = 'UTF8String') then
    HelperName := '@LStrAsg'
  else
    Exit; // unsupported string family

  if not FDebugInfo.NameToRva(HelperName, HelperRva) then
    Exit;

  if not AllocateRemoteString(Text, TypeHint, NewPtr) then
    Exit;

  // _UStrAsg(var Dest; const Source). Win64 ABI: RCX = Dest address,
  // RDX = source string handle (pointer to chars).
  Result := RunRemoteCall(RvaToVA(HelperRva), VarAddr, NewPtr);
end;

function TWinDebugger.SetRegisterByName(const Name: string;
  Value: UInt64): Boolean;
var
  Ctx: TContext;
  TH: THandle;
  N: string;
begin
  Result := False;
  if ControlRegisterWriteRefused(Name) then
    Exit;
  TH := ThreadHandle(FStoppedTid);
  if TH = 0 then Exit;
  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_FULL;
  if not GetThreadContext(TH, Ctx) then Exit;
  N := LowerCase(Name);
  // A 3-letter E-spelling on a 64-bit target names the LOW HALF of the
  // register, and a 32-bit write zero-extends into the full 64-bit register on
  // real hardware -- so narrow the value first and then write the whole thing.
  // ("EFlags" is 6 letters and is genuinely 32 bits wide; it is not affected.)
  if (Length(N) = 3) and (N[1] = 'e') then
    Value := DWORD(Value);
  Result := True;
  if      SameRegisterName(N, 'rip') then Ctx.Rip := Value
  else if SameRegisterName(N, 'rsp') then Ctx.Rsp := Value
  else if SameRegisterName(N, 'rbp') then Ctx.Rbp := Value
  else if SameRegisterName(N, 'rax') then Ctx.Rax := Value
  else if SameRegisterName(N, 'rbx') then Ctx.Rbx := Value
  else if SameRegisterName(N, 'rcx') then Ctx.Rcx := Value
  else if SameRegisterName(N, 'rdx') then Ctx.Rdx := Value
  else if SameRegisterName(N, 'rsi') then Ctx.Rsi := Value
  else if SameRegisterName(N, 'rdi') then Ctx.Rdi := Value
  else if N = 'r8'  then Ctx.R8  := Value
  else if N = 'r9'  then Ctx.R9  := Value
  else if N = 'r10' then Ctx.R10 := Value
  else if N = 'r11' then Ctx.R11 := Value
  else if N = 'r12' then Ctx.R12 := Value
  else if N = 'r13' then Ctx.R13 := Value
  else if N = 'r14' then Ctx.R14 := Value
  else if N = 'r15' then Ctx.R15 := Value
  else if N = 'eflags' then Ctx.EFlags := DWORD(Value)
  else
    Result := False;
  if Result then
    Result := SetThreadContext(TH, Ctx);
end;

function TWinDebugger.LookupEnumInfo(const TypeName: string;
  out Info: TRsmEnumInfo): Boolean;
begin
  Result := FDebugInfo.LookupEnumInfo(TypeName, Info);
end;

procedure TWinDebugger.SetExceptionFilters(Filters: TExceptionFilters);
begin
  FExceptionFilters := Filters;
end;

procedure TWinDebugger.SetDelphiClassFilter(const ClassNames: string);
begin
  FDelphiClassFilter := Trim(ClassNames);
end;

procedure TWinDebugger.SetExceptionRules(const Rules: TArray<TExceptionRule>);
begin
  FExceptionRules := Rules;
end;

// The raise site is the first stack frame that maps to a known source unit.
// For a Delphi `raise` the exception record's address points into the RTL, so
// frame 0 is sourceless; for an access violation it is the faulting user
// instruction (frame 0). Walking to the first sourced frame handles both.
function TWinDebugger.RaiseSiteLocation(out UnitName: string; out Line: Integer): Boolean;
begin
  UnitName := '';
  Line     := 0;
  for var F in GetStackFrames do
    if F.SourceFile <> '' then begin
      UnitName := F.SourceFile;
      Line     := F.SourceLine;
      Exit(True);
    end;
  Result := False;
end;

function TWinDebugger.FormatCallStackText: string;
begin
  var SB := TStringBuilder.Create;
  try
    for var F in GetStackFrames do begin
      var Where := F.FunctionName;
      if F.SourceFile <> '' then
        Where := Format('%s (%s:%d)', [F.FunctionName, ExtractFileName(F.SourceFile), F.SourceLine]);
      SB.Append('    ').AppendLine(Where);
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

// A `log` / `logStack` rule matched: report the exception without stopping. The
// structured report goes to OnExceptionLogged; a host that does not listen gets
// the same report as text through OnOutput. The raise site is the one the rule
// match already walked for, or -- for logStack -- the first frame with source.
procedure TWinDebugger.ReportLoggedException(const Ev: TDebugEvent; Action: TExceptionAction;
  const ExcClass, ExcMessage: string; HasRaiseSite: Boolean; const RaiseUnit: string; RaiseLine: Integer);
begin
  var Entry := Default(TLoggedException);
  Entry.ThreadId       := Ev.dwThreadId;
  Entry.Code           := Ev.Exception.ExceptionRecord.ExceptionCode;
  Entry.Address        := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  Entry.FirstChance    := Ev.Exception.dwFirstChance <> 0;
  Entry.ExceptionClass := ExcClass;
  Entry.Message        := ExcMessage;
  Entry.Action         := Action;
  if HasRaiseSite then begin
    Entry.RaiseFile := RaiseUnit;
    Entry.RaiseLine := RaiseLine;
  end;
  if Action = eaLogStack then begin
    Entry.Frames := GetStackFrames;
    if Entry.RaiseFile = '' then
      for var Frame in Entry.Frames do
        if Frame.SourceFile <> '' then begin
          Entry.RaiseFile := Frame.SourceFile;
          Entry.RaiseLine := Frame.SourceLine;
          Break;
        end;
  end;

  if Assigned(FOnExceptionLogged) then begin
    FOnExceptionLogged(Entry);
    Exit;
  end;
  if not Assigned(FOnOutput) then
    Exit;
  var Desc := ExcClass;
  if ExcMessage <> '' then
    Desc := ExcClass + ': ' + ExcMessage;
  FOnOutput(Format('[Exception] %s at $%x', [Desc, Entry.Address]));
  if Action = eaLogStack then
    FOnOutput(FormatCallStackText);
end;

// Pump the debug port until the target's EXIT_PROCESS event (or a timeout),
// releasing each intermediate event with DBG_CONTINUE. After a TerminateProcess
// the killed target still holds outstanding debug events; until we consume the
// terminal EXIT_PROCESS the debug object keeps the process alive as a zombie --
// its image section stays mapped and the .exe file stays locked until THIS
// process exits. WaitForDebugEvent is thread-affine: Terminate runs on the same
// thread as Launch/ProcessOneEvent, so this is safe.
procedure TWinDebugger.DrainUntilExit(TimeoutMs: Cardinal);
var
  Ev: TDebugEvent;
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (not FHasExited) and (GetTickCount64 < Deadline) do begin
    if not WaitForDebugEvent(Ev, 50) then
      Continue;
    if (Ev.dwDebugEventCode = EXIT_PROCESS_DEBUG_EVENT) and
       (Ev.dwProcessId = FProcessId) then begin
      FHasExited := True;
      FRunning   := False;
    end;
    ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  end;
end;

// Close the target's process/thread handles immediately (do not defer to
// Destroy) and clear them so nothing we hold keeps the terminated kernel object
// alive. Idempotent: safe to call again from Destroy.
procedure TWinDebugger.CloseTargetHandles;
begin
  ReleaseDebuggeeStdio;
  if FSymInitialized then begin
    SymCleanup(FProcess);
    FSymInitialized := False;
  end;
  for var KV in FThreads do
    CloseHandle(KV.Value);
  FThreads.Clear;
  FThreadNames.Clear;
  // Module events of a process that is no longer debugged are nobody's.
  FModuleEventsSeenInCall.Clear;
  if FProcess <> 0 then begin
    CloseHandle(FProcess);
    FProcess := 0;
  end;
end;

procedure TWinDebugger.SetKillOnDetach(Kill: Boolean);
begin
  FKillOnDetach := Kill;
  if Kill or (FProcess = 0) then
    Exit;
  // A launched process is killed by the system when the debug object that owns
  // it goes away (the debugger thread ends, the debugger crashes) unless this is
  // turned off. The detach that follows removes the process from the debug
  // object anyway; this covers a debugger that dies before it gets there.
  if not DebugSetProcessKillOnExit(False) then
    DapLog(Format('SetKillOnDetach: DebugSetProcessKillOnExit(False) failed, error %d', [GetLastError]));
end;

procedure TWinDebugger.Terminate;
begin
  if FProcess = 0 then Exit;
  // The event a waiting step holds is let go below as that of a stop.
  EndSymbolWait('the session ends');
  // A sampler still listening takes no sample from here on: nothing it
  // suspended may be raising an exception while the detach drains events.
  if FSamplingListener <> nil then begin
    FSamplingListener.EngineBusyChanged(True);
    SetSamplingListener(nil);
  end;
  // Attach mode + KillOnDetach=False: detach without killing the target.
  // DebugActiveProcessStop drops the debugger relationship; the target
  // resumes as a normal non-debugged process.
  if FKillOnDetach or (FProcessId = 0) then begin
    TerminateProcess(FProcess, 0);
    // If we are parked on an unacknowledged stop event (the common case: the
    // client disconnects while stopped at a breakpoint), the debug port will NOT
    // deliver any further event -- including the kill's EXIT_PROCESS -- until that
    // event is released. Continue it now so DrainUntilExit can actually observe the
    // exit promptly instead of spinning the whole timeout on every disconnect.
    FPendingRearms.Clear;
    if FIsStopped and (ResumeTid <> 0) then begin
      // The held event is the event thread's (ResumeTid): at a pause stop
      // that is the injected break-in thread, not the thread reported.
      SetTrapFlag(FStoppedTid, False);
      FIsStopped := False;
      ReleasePendingEvent(DBG_CONTINUE);
    end;
    // Consume the kill's debug events so the debug object reaps the process
    // instead of leaving a locked zombie behind (see DrainUntilExit).
    DrainUntilExit(3000);
    // Belt-and-braces: if EXIT_PROCESS never arrived within the timeout,
    // explicitly drop the debug relationship so the target can still be reaped.
    if not FHasExited then
      DebugActiveProcessStop(FProcessId);
    CloseTargetHandles;
    Exit;
  end
  else begin
    // Clean detach. Four things must happen BEFORE DebugActiveProcessStop or
    // the detached target is left in a state no debugger is listening for:
    //   1) Restore every planted INT3 to its original byte.
    //   2) If we are stopped on a held debug event (BP the client never
    //      resumed), release it with the status that stop asked for
    //      (FPendingContinueStatus: "not handled" at an exception stop).
    //   3) Clear every armed DR7 slot on every thread -- a detached target
    //      with a watchpoint still armed keeps trapping into a debugger that
    //      is no longer there to catch it.
    //   4) Resume whatever a per-thread step left suspended. Every stop path
    //      thaws through ReportStopped, but a disconnect can arrive with a step
    //      still in flight, and an explicit SuspendThread outlives the detach:
    //      those threads would stay parked forever in a process that carries on
    //      running. Only this branch needs it -- the kill branch above ends the
    //      process, which makes its suspend counts moot. Such a step leaves
    //      more armed than the freeze: its one-shots go back below with every
    //      other byte, and the trap flag of a thread it was single-stepping is
    //      cleared, and a single step already raised awaited, with the other
    //      trap flags the engine set (FTrapArmedAt, ThreadsBehindARestoredByte).
    // And before any of that, while the stop still holds: release what the
    // evaluations of this stop left in the process, which carries on running.
    if FIsStopped then
      ReleaseSyntheticCallLeftovers;
    ThawStepFrozenThreads;
    // A thread held while another owed a re-arm would stay suspended in the
    // detached program; a run past a `rep` ends (its one-shot goes back with
    // every other byte below).
    ReleaseRearmHold('detach');
    FRearmSuspendedOwners.Clear;
    FRearmExemptOwners.Clear;
    FRunPasts.Clear;
    if FWatchArmedSlots <> 0 then
      for var Slot := 0 to 3 do
        if FWatchSlots[Slot].InUse then
          ClearDataWatchpoint(Slot);
    // A running process is held while its code is rewritten.
    var Held: TArray<THandle> := nil;
    if not FIsStopped then
      Held := HoldEveryThread;
    try
      for var I := 0 to FBreakpoints.Count - 1 do
        if FBreakpoints[I].IsPlanted then
          SuspendInt3At(FBreakpoints[I].VA);
      // Every code patch goes back as well (the breakpoints no longer hold a
      // byte, so nothing is left to them). Each restore compares first.
      if FPatchMap.ArmedCount > 0 then begin
        var Restored := FPatchMap.Disarm(0, nil);
        DapLog(Format('Detach: %d code patch(es) restored in %d write(s), %d no longer ours',
          [Restored.Restored, Restored.WriteCalls, Restored.Lost]));
      end;
      // And every counting site. Its trampoline stays allocated: a thread
      // standing in one runs on to the program's own code.
      if FCounting.InstalledCount > 0 then begin
        var Back := FCounting.Withdraw(0, CountingLiveState);
        DapLog(Format('Detach: %d counting site(s) restored, %d no longer ours, %d thread(s) moved',
          [Back.Restored, Back.Lost, Back.ThreadsMoved]));
      end;
    finally
      ReleaseHeldThreads(Held);
    end;
    // Every byte of ours is back, so no thread can trap on one from here on.
    // A thread that executed one BEFORE that still has its breakpoint event to
    // deliver: queued already, or -- while it is inside the kernel raising the
    // exception -- about to be. The detach completes such an event as "not
    // handled", and the thread, one byte into an instruction whose first byte
    // is the program's again, takes a breakpoint exception nobody planted. The
    // same holds for the single step of a thread that owes a re-arm and has
    // run its instruction already. Those threads are found by where they
    // stand, and their events awaited.
    var Trapped := ThreadsBehindARestoredByte;
    // EVERY thread that owes a re-arm has the trap flag set, not only the one
    // the stop is on: a thread that hit a breakpoint and was then left parked
    // while another thread was stepped still carries it. Left set, it raises a
    // single-step exception in a process nobody is debugging any more.
    for var PendingTid in FPendingRearms.Keys do
      if FThreads.ContainsKey(PendingTid) then
        SetTrapFlag(PendingTid, False);
    FPendingRearms.Clear;
    if FIsStopped and (ResumeTid <> 0) then begin
      // Clear the trap flag BEFORE the final continue. After a BP hit
      // HandleException sets TF=1 (line ~1097) for the re-arm single-step.
      // Detaching with TF still set leaves the thread armed for a single-step
      // exception ($80000004) the moment it resumes -- with no debugger left to
      // catch it, the RTL surfaces it as External exception 80000004 in a modal
      // dialog and the process hangs (also blocks any later re-attach BPs).
      SetTrapFlag(FStoppedTid, False);
      FIsStopped := False;
      // The event held is the event thread's. At a pause stop that is the
      // injected break-in thread, not the one reported (FStoppedTid): a
      // ContinueDebugEvent for the reported thread fails, the event stays
      // outstanding, nothing more is delivered, the drain below reads nothing
      // and every trap queued behind the stop reaches the detached program.
      //
      // Released with the status the stop asked for, CONSUMED like every other
      // resume: at a first-chance exception stop that is "not handled", so the
      // exception goes on to the program's own handler. DBG_CONTINUE there
      // dismissed it -- a Delphi `raise` the program was about to handle
      // returned as if it had not been executed, and the program carried on
      // behind it.
      var ContStatus := FPendingContinueStatus;
      FPendingContinueStatus := DBG_CONTINUE;
      ReleasePendingEvent(ContStatus);
    end;
    DrainQueuedEventsBeforeDetach(Trapped);
    if not DebugActiveProcessStop(FProcessId) then
      // If detach fails (process already exited, etc.) fall back to terminate.
      TerminateProcess(FProcess, 0);
  end;
  CloseTargetHandles;
end;

// Called once every breakpoint byte and every code patch has been taken back.
// Two kinds of thread may still owe the debugger an event that is queued, or
// still being raised inside the kernel:
//
//   * a thread whose program counter is one past an address that held a byte
//     of ours, now the program's again: it executed the $CC -- or the
//     instruction there is one byte long (`push rbp`) and it ran it, which
//     its context cannot tell apart and which costs the drain's grace period;
//   * a thread that owes a breakpoint its re-arm and stands past that
//     instruction: its single step is on its way.
//
// "Held a byte of ours" is ANY such address, not only the bytes this detach
// takes away. A byte given back shortly before the stop the detach starts
// from (the breakpoint a thread was just continued over, a probe another
// thread fired) can have a trap in flight on a thread the stop froze
// half-way: measured, a detach at a pause stop with four threads round a
// logpoint crashed the program in one attempt of 24 with the narrower set.
//
// Every other thread is known not to owe an event, which is what lets a detach
// with nothing in flight cost no wait at all. The threads are NOT kept
// suspended: a thread suspended while it raises its exception would queue the
// event only when it is resumed -- after the detach, to nobody.
function TWinDebugger.ThreadsBehindARestoredByte: TArray<DWORD>;

  // The trap of a byte of ours that is back.
  function OwesABreakpointTrap(Pc: UInt64): Boolean;
  begin
    var Behind := Pc - 1;
    // A record or a probe that still exists, or a breakpoint whose record has
    // gone (removed at the stop the detach starts from, a spent one-shot).
    // Only a $CC raises a trap: a byte a counting patch wrote does not, and a
    // thread standing right after a span (at its continuation) owes nothing.
    if not (HeldAnInt3OfOurs(Behind) or FInt3Tombstones.ContainsKey(Behind)) then
      Exit(False);
    var Current: Byte := CODE_PATCH_INT3;
    Result := ReadByte(Behind, Current) and (Current <> CODE_PATCH_INT3);
  end;

  // The single step of a re-arm: the thread was continued with the trap flag
  // over the instruction of a breakpoint and is past it already. (Still on
  // it, it has not run it, and clearing the flag is enough.)
  function OwesAReArmStep(Tid: DWORD; Pc: UInt64): Boolean;
  begin
    var Pending: TPendingRearm;
    Result := FPendingRearms.TryGetValue(Tid, Pending) and (Pc <> Pending.VA);
  end;

  // Any single step the engine armed: a step that was running when the detach
  // came (a range step over single-stepping a long line, a step into), a
  // thread whose step another thread's stop cut short. Past the address it
  // was armed at, the instruction has run and the trap is on its way.
  function OwesAStepTrap(Tid: DWORD; Pc: UInt64): Boolean;
  begin
    var ArmedAt: UInt64;
    Result := FTrapArmedAt.TryGetValue(Tid, ArmedAt) and (Pc <> ArmedAt);
  end;

begin
  Result := nil;
  if (FBreakpoints.Count = 0) and (not FPatchMap.Active) and (FPendingRearms.Count = 0) and
     (FInt3Tombstones.Count = 0) and (FTrapArmedAt.Count = 0) then
    Exit;
  // The thread a stop is held on has its event in our hands already.
  var HeldTid: DWORD := 0;
  if FIsStopped then
    HeldTid := ResumeTid;
  for var KV in FThreads do begin
    if (KV.Value = 0) or (KV.Key = HeldTid) then
      Continue;
    // A context is only meaningful while the thread does not run.
    var Suspended := SuspendThread(KV.Value) <> DWORD(-1);
    try
      var Regs: TRegisterSnapshot;
      if (not ReadThreadRegisters(KV.Key, Regs)) or (Regs.Pc = 0) then
        Continue;
      if OwesABreakpointTrap(Regs.Pc) or OwesAReArmStep(KV.Key, Regs.Pc) or OwesAStepTrap(KV.Key, Regs.Pc) then
        Result := Result + [KV.Key];
      // Taken away while the thread cannot run: cleared after the resume, a
      // thread still on the address it was armed at could execute it first and
      // raise a single step nobody waits for. One past it, its trap is raised
      // already and the drain waits for it.
      var ArmedAt: UInt64;
      if FTrapArmedAt.TryGetValue(KV.Key, ArmedAt) then begin
        DapLog(Format('Detach: tid %d had its trap flag armed at $%x and stands at $%x: cleared%s',
          [KV.Key, ArmedAt, Regs.Pc, IfThen(Regs.Pc <> ArmedAt, ', its single step awaited', '')]));
        SetTrapFlag(KV.Key, False);
      end;
    finally
      if Suspended then
        ResumeThread(KV.Value);
    end;
  end;
end;

function TWinDebugger.HeldAByteOfOurs(VA: UInt64): Boolean;
begin
  // Every byte a counting site ever owned in this mapping, as well as every
  // address that held a $CC of ours.
  if FCounting.OwnedAByte(VA) then
    Exit(True);
  Result := HeldAnInt3OfOurs(VA);
end;

function TWinDebugger.HeldAnInt3OfOurs(VA: UInt64): Boolean;
begin
  if FPatchMap.Active and (FPatchMap.TrapAt(VA) <> cptNone) then
    Exit(True);
  if FCounting.HasEntered and FCounting.EnteredHeldAnInt3(VA) then
    Exit(True);
  for var I := 0 to FBreakpoints.Count - 1 do
    if (FBreakpoints[I].VA = VA) and not FBreakpoints[I].Refused then
      Exit(True);
  Result := False;
end;

function TWinDebugger.HoldEveryThread: TArray<THandle>;
begin
  Result := nil;
  for var KV in FThreads do begin
    if (KV.Value = 0) or (SuspendThread(KV.Value) = DWORD(-1)) then
      Continue;
    Result := Result + [KV.Value];
    // SuspendThread returns before the thread has stopped; reading its
    // context waits until it has.
    var Ctx := Default(TContext);
    Ctx.ContextFlags := CONTEXT_CONTROL;
    GetThreadContext(KV.Value, Ctx);
  end;
end;

procedure TWinDebugger.ReleaseHeldThreads(const Held: TArray<THandle>);
begin
  for var TH in Held do
    ResumeThread(TH);
end;

// Reads debug events until every thread in Trapped has delivered its
// breakpoint event and the queue is empty. A breakpoint trap at an address
// that held a byte of ours (HeldAByteOfOurs) and holds no breakpoint
// instruction any more is put back on its instruction, and so is a trap on a
// breakpoint byte whose record went before the detach (a breakpoint removed at
// the stop the detach starts from, the one-shot of a step that finished):
// LateTrapOfARemovedBreakpoint, the rule of the main loop. Every other
// exception read here is handed to the program.
//
// With nobody in Trapped this returns as soon as the queue is empty. A thread
// in Trapped that delivers nothing within the grace period had run a one-byte
// instruction; the detach then goes ahead.
procedure TWinDebugger.DrainQueuedEventsBeforeDetach(const Trapped: TArray<DWORD>);
const
  POLL_MS  = 15;
  GRACE_MS = 1500;
  LIMIT_MS = 4000;   // a program that raises without end must not hold the detach
var
  Ev: TDebugEvent;
begin
  var Waiting := TList<DWORD>.Create;
  try
    Waiting.AddRange(Trapped);
    var EventsRead := 0;
    var Started := GetTickCount64;
    while GetTickCount64 - Started < LIMIT_MS do begin
      var Timeout: DWORD := 0;
      if Waiting.Count > 0 then
        Timeout := POLL_MS;
      if not WaitForDebugEvent(Ev, Timeout) then begin
        if (Waiting.Count = 0) or (GetTickCount64 - Started >= GRACE_MS) then
          Break;
        Continue;
      end;
      var Status: DWORD := DBG_CONTINUE;
      case Ev.dwDebugEventCode of
        EXCEPTION_DEBUG_EVENT: begin
          var Code := Ev.Exception.ExceptionRecord.ExceptionCode;
          var Addr := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
          if IsBreakpointExceptionCode(Code) then begin
            Waiting.Remove(Ev.dwThreadId);
            // Rewound only at an address that held a byte of OURS which is no
            // longer there. Anything else is the program's: an `int 3` it
            // still contains, a two-byte `CD 03` (reported one byte in, on a
            // byte that is not $CC), or RaiseException(EXCEPTION_BREAKPOINT),
            // reported at an address inside RaiseException. Each of those is
            // the program's exception and goes to it.
            var Current: Byte := CODE_PATCH_INT3;
            if HeldAByteOfOurs(Addr) and ReadByte(Addr, Current) and (Current <> CODE_PATCH_INT3) then begin
              SetRIP(Ev.dwThreadId, Addr);
              DapLog(Format('Detach: tid %d had trapped at $%x before its byte went back: rewound',
                [Ev.dwThreadId, Addr]));
            end
            // The same for a breakpoint whose record went before the detach:
            // removed at the stop it starts from while this trap was queued.
            else if LateTrapOfARemovedBreakpoint(Ev.dwThreadId, Addr) then
              RewindLateBreakpointTrap(Ev.dwThreadId, Addr, 'Detach')
            else
              Status := DBG_EXCEPTION_NOT_HANDLED;
          end
          else if IsSingleStepExceptionCode(Code) then begin
            // A step of ours (a re-arm, a step in flight) that completed just
            // before the detach: consumed, and no trap flag left for a process
            // nobody will be debugging.
            Waiting.Remove(Ev.dwThreadId);
            SetTrapFlag(Ev.dwThreadId, False);
          end
          else
            Status := DBG_EXCEPTION_NOT_HANDLED;
        end;
        CREATE_THREAD_DEBUG_EVENT:
          FThreads.AddOrSetValue(Ev.dwThreadId, Ev.CreateThread.hThread);
        EXIT_THREAD_DEBUG_EVENT: begin
          Waiting.Remove(Ev.dwThreadId);
          FThreads.Remove(Ev.dwThreadId);
        end;
        LOAD_DLL_DEBUG_EVENT:
          if Ev.LoadDll.hFile <> 0 then
            CloseHandle(Ev.LoadDll.hFile);
        EXIT_PROCESS_DEBUG_EVENT: begin
          FHasExited := True;
          FRunning   := False;
        end;
      end;
      Inc(EventsRead);
      ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, Status);
      if FHasExited then
        Break;
    end;
    DapLog(Format('Detach: %d thread(s) owed an event, %d event(s) read before the detach, in %d ms',
      [Length(Trapped), EventsRead, GetTickCount64 - Started]));
    if Waiting.Count > 0 then
      DapLog(Format('Detach: %d thread(s) stood one byte behind a restored breakpoint byte and delivered ' +
        'no event in %d ms: taken to have run a one-byte instruction there', [Waiting.Count, GRACE_MS]));
  finally
    Waiting.Free;
  end;
end;

{ ICodePatchTarget }

function TWinDebugger.ArmOneShotProbes(const Request: TCodePatchArmRequest;
  out Outcome: TCodePatchArmOutcome; out Refusal: string): Boolean;
begin
  Outcome := Default(TCodePatchArmOutcome);
  Refusal := '';
  if (FProcess = 0) or FHasExited then begin
    Refusal := 'there is no live process';
    Exit(False);
  end;
  // A debugger that dies cannot take its $CC bytes back. A launched process
  // dies with it; so does an attached one unless the attach asked Windows to
  // let it live (killOnDetach false), and that one would then stop at its next
  // unexecuted line. Whoever asks has to say that this is acceptable.
  if FAttached and (not FKillOnDetach) and
     not Request.AcceptBreakpointBytesLeftBehindIfTheDebuggerDies then begin
    Refusal := 'this process was attached to with killOnDetach false, so Windows lets it live if the ' +
      'debugger dies, and a debugger that dies cannot take its probe bytes back: the process would ' +
      'then crash on a breakpoint instruction at its next unexecuted line. A clean detach restores ' +
      'every byte. Ask again accepting that risk explicitly ' +
      '(AcceptBreakpointBytesLeftBehindIfTheDebuggerDies), or attach with killOnDetach true';
    Exit(False);
  end;
  var Base, Size: UInt64;
  if (not ModuleRangeFor(Request.ModuleBase, Base, Size)) or (Base <> Request.ModuleBase) then begin
    Refusal := Format('no module is mapped at $%x', [Request.ModuleBase]);
    Exit(False);
  end;
  var HeldKey: string;
  if FPatchMap.ConflictsWith(Request.ResultKey, Base, Size, HeldKey) then begin
    Refusal := Format('the module at $%x carries probes under the result key "%s", not "%s": ' +
      'one module must keep one key', [Base, HeldKey, Request.ResultKey]);
    Exit(False);
  end;
  var Foreign := PlantedBreakpointBytes;
  // A one-shot never goes into the span of a counting probe: on the site it
  // would overwrite the patch's first byte, further in it would sit in bytes
  // that do not run while the patch is in. The one-request-per-module rule of
  // the callers keeps the two apart today; this is what holds when it does not.
  var Rvas := Request.Rvas;
  var InSpan := 0;
  if FCounting.InstalledCount > 0 then begin
    SetLength(Rvas, Length(Request.Rvas));
    var Kept := 0;
    for var Rva in Request.Rvas do begin
      if FCounting.SpanHolds(Base + Rva) then begin
        Inc(InSpan);
        Continue;
      end;
      Rvas[Kept] := Rva;
      Inc(Kept);
    end;
    SetLength(Rvas, Kept);
  end;
  // The writes cover runs of bytes: the probes and the program's own bytes
  // between them, read a moment earlier and written back unchanged. While the
  // target is frozen at a stop or at a debug event that is exact. While it
  // RUNS, a thread could change code in between (a hooking library, a loader
  // relocating another module never touches this one), so its threads are
  // held for the duration -- stopped for certain, not merely asked to stop.
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    FPatchMap.Arm(Request.ResultKey, Base, Size, Rvas, Foreign, Outcome);
  finally
    ReleaseHeldThreads(Held);
  end;
  Outcome.InsideCountingSpan := InSpan;
  DapLog(Format('ArmOneShotProbes %s at $%x: %d asked, %d armed (%d under a breakpoint), ' +
    '%d already there, %d already hit, %d own int3, %d unreadable, %d write failures, %d in a counting span; ' +
    '%d run(s), %d write(s), %d bytes, %.1f ms',
    [Request.ResultKey, Base, Outcome.Requested, Outcome.Armed, Outcome.SharedWithBreakpoint,
     Outcome.AlreadyPresent, Outcome.AlreadyHit, Outcome.OwnBreakpointInstruction,
     Outcome.Unreadable, Outcome.WriteFailed, InSpan, Outcome.Runs, Outcome.WriteCalls,
     Outcome.BytesWritten, Outcome.Milliseconds]));
  Result := True;
end;

function TWinDebugger.DisarmProbes(ModuleBase: UInt64): TCodePatchDisarmOutcome;
begin
  Result := Default(TCodePatchDisarmOutcome);
  if (FProcess = 0) or FHasExited or (FPatchMap.ArmedCount = 0) then
    Exit;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FPatchMap.Disarm(ModuleBase, PlantedBreakpointBytes);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('DisarmProbes $%x: %d restored in %d write(s), %d left to a breakpoint, %d no longer ours',
    [ModuleBase, Result.Restored, Result.WriteCalls, Result.LeftToBreakpoint, Result.Lost]));
end;

function TWinDebugger.ProbeHits(const ResultKey: string): TArray<Cardinal>;
begin
  Result := FPatchMap.Hits(ResultKey);
end;

function TWinDebugger.ArmedProbes(ModuleBase: UInt64): TArray<Cardinal>;
begin
  Result := FPatchMap.ArmedRvas(ModuleBase);
end;

function TWinDebugger.ModuleIsArmed(ModuleBase: UInt64): Boolean;
begin
  Result := FPatchMap.HoldsModule(ModuleBase) or FCounting.HoldsModule(ModuleBase);
end;

// The operations of a collection on its probes reach the counting probes as
// well: forgetting the hits takes every counter's value as its new zero, a
// pause holds the counts still, its end leaves out what they gained meanwhile.
procedure TWinDebugger.ClearProbeHits;
begin
  FPatchMap.ClearHits;
  if FCounting.Active then
    FCounting.ClearCounts;
end;

function TWinDebugger.RearmFiredProbes: Integer;
begin
  if FCounting.Active then
    FCounting.ClearCounts;
  if (FProcess = 0) or FHasExited then begin
    FPatchMap.ClearHits;
    Exit(0);
  end;
  // As for arming: while the program runs its threads are held for the writes.
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FPatchMap.RearmFired(PlantedBreakpointBytes);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('RearmFiredProbes: every hit forgotten, %d probe(s) written back', [Result]));
end;

procedure TWinDebugger.PauseProbes;
begin
  FPatchMap.Pause;
  FCounting.PauseCounts;
  DapLog('PauseProbes: probe hits are parked, not recorded, from now on; the counts stand still');
end;

function TWinDebugger.ResumeProbes(Rearm: Boolean): Integer;
begin
  FCounting.ResumeCounts;
  if (not Rearm) or (FProcess = 0) or FHasExited then begin
    Result := 0;
    var GivenUp := FPatchMap.EndPause;
    DapLog(Format('ResumeProbes: pause ended, %d parked probe(s) given up', [GivenUp]));
    Exit;
  end;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FPatchMap.Resume(PlantedBreakpointBytes);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('ResumeProbes: pause ended, %d parked probe(s) written back', [Result]));
end;

function TWinDebugger.ProbesPaused: Boolean;
begin
  Result := FPatchMap.Paused;
end;

function TWinDebugger.ParkedProbes(ModuleBase: UInt64): TArray<Cardinal>;
begin
  Result := FPatchMap.ParkedRvas(ModuleBase);
end;

function TWinDebugger.CodePatchStats: TCodePatchStats;
begin
  Result := FPatchMap.Stats;
end;

{ ---------------------------------------------------------------------------
  Counting probes (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting probes";
  CountingProbeForms.pas, CountingPatches.pas).

  A counting site leads to a trampoline near its module. What the engine adds
  to the table: memory near a module, the live state at the moment of a write
  (planted breakpoints, every thread's program counter, the tombstones), and
  the places in the event pump where a trampoline address would otherwise
  reach the user or the program -- a fault (sent back to the program's own
  address, the site taken away), a single step (stepped on until it leaves), a
  stack walk (seeded from the program's address), a data breakpoint report.
  --------------------------------------------------------------------------- }

type
  TGetProcessMitigationPolicy = function(hProcess: THandle; MitigationPolicy: Integer; lpBuffer: Pointer;
    dwLength: NativeUInt): BOOL; stdcall;

function TWinDebugger.CallFormAllowed: Boolean;
const
  PROCESS_USER_SHADOW_STACK_POLICY = 15;
begin
  // The call form returns to an address no call pushed: with hardware shadow
  // stacks that is a fault. Asked once per process; before Windows 8 the
  // export does not exist, and neither do shadow stacks.
  if FCallFormAllowed = 0 then begin
    FCallFormAllowed := 1;
    var Query: TGetProcessMitigationPolicy := GetProcAddress(GetModuleHandle(kernel32), 'GetProcessMitigationPolicy');
    var Flags: DWORD := 0;
    if TargetLayout.Is64Bit and Assigned(Query) and
       Query(FProcess, PROCESS_USER_SHADOW_STACK_POLICY, @Flags, SizeOf(Flags)) and (Flags and 1 <> 0) then
      FCallFormAllowed := 2;
  end;
  Result := FCallFormAllowed = 1;
end;

// Near a module on x64: the free region nearest to Pivot, below it first, then
// above, inside [Lo, Hi]. A 32-bit target has no reach to respect (a rel32
// wraps at 4 GB); the system chooses, below 4 GB.
function TWinDebugger.AllocNear(Pivot, Lo, Hi: UInt64; Size: NativeUInt; out Base: UInt64): Boolean;
const
  GRAN = UInt64($10000);
  MAX_REGIONS = 8192;

  function TryAt(Candidate: UInt64; Need: UInt64): Boolean;
  begin
    Result := VirtualAllocEx(FProcess, Pointer(Candidate), Need, MEM_RESERVE or MEM_COMMIT, PAGE_READWRITE) <> nil;
  end;

  function Query(VA: UInt64; out RB, RE: UInt64; out Free: Boolean): Boolean;
  begin
    var Mbi := Default(MEMORY_BASIC_INFORMATION);
    Result := VirtualQueryEx(FProcess, Pointer(VA), Mbi, SizeOf(Mbi)) = SizeOf(Mbi);
    RB := UInt64(Mbi.BaseAddress);
    RE := RB + Mbi.RegionSize;
    Free := Mbi.State = MEM_FREE;
  end;

begin
  Base := 0;
  if FProcess = 0 then
    Exit(False);
  var Need := (UInt64(Size) + GRAN - 1) and not (GRAN - 1);
  if not TargetLayout.Is64Bit then begin
    var P := VirtualAllocEx(FProcess, nil, Need, MEM_RESERVE or MEM_COMMIT, PAGE_READWRITE);
    if P = nil then
      Exit(False);
    Base := UInt64(P);
    if Base + Need <= $FFFFFFFF then
      Exit(True);
    VirtualFreeEx(FProcess, P, 0, MEM_RELEASE);
    Base := 0;
    Exit(False);
  end;
  // Below the pivot, region by region.
  var Cursor := Pivot;
  for var Step := 1 to MAX_REGIONS do begin
    if (Cursor <= Lo) or (Cursor < Need) then
      Break;
    var RB, RE: UInt64;
    var Free: Boolean;
    if not Query(Cursor - 1, RB, RE, Free) then
      Break;
    if Free then begin
      var Top := Min(RE, Cursor);
      if Top >= Need then begin
        var Candidate := (Top - Need) and not (GRAN - 1);
        if (Candidate >= RB) and (Candidate >= Lo) and TryAt(Candidate, Need) then begin
          Base := Candidate;
          Exit(True);
        end;
      end;
    end;
    if RB >= Cursor then
      Break;
    Cursor := RB;
  end;
  // Above it.
  Cursor := (Pivot + GRAN - 1) and not (GRAN - 1);
  for var Step := 1 to MAX_REGIONS do begin
    if Cursor + Need > Hi then
      Break;
    var RB, RE: UInt64;
    var Free: Boolean;
    if not Query(Cursor, RB, RE, Free) then
      Break;
    if Free then begin
      var Candidate := (Max(RB, Cursor) + GRAN - 1) and not (GRAN - 1);
      if (Candidate + Need <= Min(RE, Hi)) and TryAt(Candidate, Need) then begin
        Base := Candidate;
        Exit(True);
      end;
    end;
    if RE <= Cursor then
      Break;
    Cursor := RE;
  end;
  Result := False;
end;

function TWinDebugger.CountingMemoryAccess: TCountingMemory;
begin
  Result.Code := PatchMemoryAccess;
  Result.Alloc :=
    function(Pivot, Lo, Hi: UInt64; Size: NativeUInt; out Base: UInt64): Boolean
    begin
      Result := AllocNear(Pivot, Lo, Hi, Size, Base);
    end;
  Result.Protect :=
    function(VA: UInt64; Size: NativeUInt; Executable: Boolean): Boolean
    var
      Old: DWORD;
    begin
      var Prot: DWORD := PAGE_READWRITE;
      if Executable then
        Prot := PAGE_EXECUTE_READ;
      Result := (FProcess <> 0) and VirtualProtectEx(FProcess, Pointer(VA), Size, Prot, Old);
    end;
end;

function TWinDebugger.CountingLiveState: TCountingLiveState;
begin
  Result := Default(TCountingLiveState);
  Result.ProgramRead :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := ReadCodeMemoryAt(VA, Buf, Size) = Size;
    end;
  Result.Breakpoints := PlantedBreakpointBytes;
  for var KV in FThreads do begin
    if KV.Value = 0 then
      Continue;
    var Regs: TRegisterSnapshot;
    if not ReadThreadRegisters(KV.Key, Regs) then
      Continue;
    Result.ThreadIds := Result.ThreadIds + [KV.Key];
    Result.ThreadPcs := Result.ThreadPcs + [Regs.Pc];
  end;
  Result.HeldAByte :=
    function(VA: UInt64): Boolean
    begin
      Result := HeldAnInt3OfOurs(VA) or FInt3Tombstones.ContainsKey(VA);
    end;
  Result.SetBreakpointByte :=
    procedure(VA: UInt64; NewByte: Byte)
    begin
      for var I := 0 to FBreakpoints.Count - 1 do begin
        if (FBreakpoints[I].VA <> VA) or not FBreakpoints[I].IsPlanted then
          Continue;
        var BP := FBreakpoints[I];
        BP.OrigByte := NewByte;
        FBreakpoints[I] := BP;
      end;
    end;
  Result.SetThreadPc :=
    procedure(ThreadId: Cardinal; Pc: UInt64)
    begin
      SetRIP(ThreadId, Pc);
    end;
  Result.AllowCallForm := CallFormAllowed;
end;

function TWinDebugger.WithdrawCountingSite(SiteVA: UInt64; const Why: string): Boolean;
begin
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FCounting.WithdrawSite(SiteVA, CountingLiveState);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('Counting site at $%x taken away (%s): %s', [SiteVA, Why, BoolToStr(Result, True)]));
end;

function TWinDebugger.MapOutOfTrampoline(var Pc, Sp: UInt64): Boolean;
begin
  if not FCounting.Active then
    Exit(False);
  var Original: UInt64;
  var Adjust: Integer;
  Result := FCounting.MapAddress(Pc, Original, Adjust);
  if not Result then
    Exit;
  Pc := Original;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  Sp := Sp + UInt64(Adjust);
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
end;

// A fault raised by an instruction in a trampoline -- a displaced instruction
// that faults where it stood (a nil dereference on the line's first
// statement), or the payload -- is sent back: the site's own bytes are put
// back, and the thread is put at the program's address of the faulting
// instruction (the site, for the payload) with the stack pointer the program
// had there, then continued with DBG_CONTINUE. The instruction runs again
// there and faults where the program's exception tables, its error messages
// and its own stack traces expect it. Passed on as it stands, a fault in a
// trampoline reaches no handler on x64, or skips a `finally` (increment 1).
// The site stays taken away and is announced.
function TWinDebugger.RedirectTrampolineFault(const Ev: TDebugEvent): Boolean;
begin
  Result := False;
  if Ev.Exception.dwFirstChance = 0 then
    Exit;
  var Addr := UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress);
  var SiteVA: UInt64;
  if not FCounting.InTrampoline(Addr, SiteVA) then
    Exit;
  var Mapping: TCountingMapping;
  if not FCounting.MapAddressFully(Addr, Mapping) then
    Exit;
  var Original := Mapping.OriginalVA;
  var Adjust := Mapping.StackAdjust;
  // A guard page is a fault that happens ONCE: the system takes the guard
  // away as it raises it. Sent back as it stands, the program's instruction
  // would run without a fault at the program's address and the program would
  // never learn of its guard page. The guard goes back on first, so that the
  // instruction raises it again where the program's exception tables expect
  // it; when that cannot be done, the fault is not sent back at all.
  if (Ev.Exception.ExceptionRecord.ExceptionCode = STATUS_GUARD_PAGE_VIOLATION) and
     not GuardPageArmedAgain(Ev) then begin
    DapLog(Format('Guard page fault at $%x in the trampoline of the counting site at $%x: the guard could not ' +
      'be put back, the fault is passed on as it stands', [Addr, SiteVA]));
    Exit;
  end;
  // The program's bytes must be where the thread goes. A site taken away
  // before (another thread's fault in the same trampoline) is fine; one whose
  // bytes the program has changed since is not ours to send anyone to.
  WithdrawCountingSite(SiteVA, Format('a fault $%x at $%x in its trampoline',
    [Ev.Exception.ExceptionRecord.ExceptionCode, Addr]));
  var Info: TCountingSiteInfo;
  var Found := False;
  var Base, Size: UInt64;
  if ModuleRangeFor(SiteVA, Base, Size) then
    for var Site in FCounting.Sites(Base, True) do
      if Base + Site.SiteRva = SiteVA then begin
        Info := Site;
        Found := True;
        Break;
      end;
  if (not Found) or (Info.State <> cssWithdrawn) then begin
    DapLog(Format('Fault $%x at $%x in the trampoline of the counting site at $%x: the site is not ' +
      'the program''s again, the fault is passed on', [Ev.Exception.ExceptionRecord.ExceptionCode, Addr, SiteVA]));
    Exit;
  end;
  var Regs: TRegisterSnapshot;
  if not ReadThreadRegisters(Ev.dwThreadId, Regs) then
    Exit;
  {$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}
  var NewSp := Regs.StackPtr + UInt64(Adjust);
  {$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}
  // Inside the payload the program's flags are on the stack: the x86 `lock
  // add` has changed the flags register by the time the `lock adc` faults,
  // and the program's instruction must run with the program's flags.
  var Flags: UInt64 := 0;
  var RestoreFlags := Mapping.FlagsOnStack and ReadProcessMemoryAt(Regs.StackPtr, @Flags, TargetLayout.PointerSize);
  if not SetThreadPcAndSp(Ev.dwThreadId, Original, NewSp, RestoreFlags, Cardinal(Flags)) then
    Exit;
  FCounting.CountFaultRedirected;
  var Text := Format('A fault ($%x) in the trampoline of the counting probe at $%x was sent back to $%x, ' +
    'where the program''s own instruction raises it again; that probe has been taken away.',
    [Ev.Exception.ExceptionRecord.ExceptionCode, SiteVA, Original]);
  DapLog(Text);
  if Assigned(FOnNotice) then
    FOnNotice(Text);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

// A trap-flag step that lands in a trampoline: the instructions there are the
// patch's, not the program's, and no step decides anything on them. The thread
// is stepped on until it leaves (at the continuation, at a branch target of
// the copy, or at the callee of a retargeted call, with the original return
// address on its stack), and the step's own logic sees only the program's
// addresses.
//
// A breakpoint's re-arm single step lands here as well when the breakpoint is
// on a site (it saved the patch's first byte, so the step ran the patch). It
// needs no rule of its own: the step's landing is judged like any other, and
// stepping on through the copy is what judging it would do. A copied
// instruction past the site's stands for an address inside the span, and a
// span has no line start strictly inside it (CountingProbeForms.pas), so that
// address is on the site's line: a step into or a range step over keeps
// stepping there. The first address of the program the thread reaches is
// judged as the plain engine judges the landing of the same instruction (the
// callee of a retargeted call, the address after the span).
function TWinDebugger.StepOnThroughTrampoline(const Ev: TDebugEvent): Boolean;
begin
  Result := False;
  if (not FCounting.Active) or (FStepMode = smNone) then
    Exit;
  var Owner := FStepTid;
  if FStepMode = smInstr then
    Owner := FInstrStepTid;
  if (Owner <> 0) and (Ev.dwThreadId <> Owner) then
    Exit;
  var SiteVA: UInt64;
  if not FCounting.InTrampoline(UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress), SiteVA) then
    Exit;
  FCounting.CountStepThrough;
  SetTrapFlag(Ev.dwThreadId, True);
  ContinueEvent(Ev.dwProcessId, Ev.dwThreadId, DBG_CONTINUE);
  Result := True;
end;

function TWinDebugger.ArmCountingProbes(const Request: TCountingArmRequest; out Outcome: TCountingArmOutcome;
  out Refusal: string): Boolean;
begin
  Outcome := Default(TCountingArmOutcome);
  Refusal := '';
  if (FProcess = 0) or FHasExited then begin
    Refusal := 'there is no live process';
    Exit(False);
  end;
  if FAttached and (not FKillOnDetach) and not Request.AcceptBytesLeftBehindIfTheDebuggerDies then begin
    Refusal := 'this process was attached to with killOnDetach false, so Windows lets it live if the ' +
      'debugger dies, and a debugger that dies cannot take its patches back. A clean detach restores ' +
      'every byte. Ask again accepting that risk explicitly, or attach with killOnDetach true';
    Exit(False);
  end;
  var Base, Size: UInt64;
  if (not ModuleRangeFor(Request.ModuleBase, Base, Size)) or (Base <> Request.ModuleBase) then begin
    Refusal := Format('no module is mapped at $%x', [Request.ModuleBase]);
    Exit(False);
  end;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    if not FCounting.Install(Request.ResultKey, Base, Size, TargetLayout.Is64Bit, Request.Plans,
             CountingLiveState, Outcome) then begin
      Refusal := Format('the module at $%x carries counting probes under another result key', [Base]);
      Exit(False);
    end;
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('ArmCountingProbes %s at $%x: %d asked, %d installed (%d retargeted calls, %d jumps, ' +
    '%d call forms, %d entered by $CC; %d under a breakpoint), %d refused, %d trampoline bytes, %d site write(s), ' +
    '%.1f ms', [Request.ResultKey, Base, Outcome.Requested, Outcome.InstalledTotal,
     Outcome.Installed[cfRetargetedCall], Outcome.Installed[cfJump], Outcome.Installed[cfCallForm],
     Outcome.Installed[cfEntered], Outcome.UnderBreakpoint, Outcome.RefusedTotal, Outcome.TrampolineBytes,
     Outcome.SiteWriteCalls, Outcome.Milliseconds]));
  Result := True;
end;

function TWinDebugger.DisarmCountingProbes(ModuleBase: UInt64): TCountingDisarmOutcome;
begin
  Result := Default(TCountingDisarmOutcome);
  if (FProcess = 0) or FHasExited or (FCounting.InstalledCount = 0) then
    Exit;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FCounting.Withdraw(ModuleBase, CountingLiveState);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('DisarmCountingProbes $%x: %d restored (%d under a breakpoint), %d no longer ours, ' +
    '%d thread(s) moved out of a span', [ModuleBase, Result.Restored, Result.UnderBreakpoint, Result.Lost,
     Result.ThreadsMoved]));
end;

function TWinDebugger.CountingProbeCounts(const ResultKey: string): TArray<TCountingProbeCount>;
begin
  Result := FCounting.Counts(ResultKey);
end;

function TWinDebugger.CountingProbeSites(ModuleBase: UInt64): TArray<TCountingSiteInfo>;
begin
  Result := FCounting.Sites(ModuleBase);
end;

function TWinDebugger.MapPatchedAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer): Boolean;
begin
  Result := FCounting.MapAddress(VA, OriginalVA, StackAdjust);
end;

function TWinDebugger.CountingPatchStats: TCountingPatchStats;
begin
  Result := FCounting.Stats;
end;

{ ITimingPatchTarget }

// The thread that holds the loader lock of the program's own loader (the
// 32-bit one of a WOW64 process), 0 when nobody does. False when the lock
// cannot be read.
function TWinDebugger.LoaderLockOwner(out Owner: Cardinal): Boolean;
type
  TNtQueryInformationProcess = function(ProcessHandle: THandle; InformationClass: Cardinal;
    Information: Pointer; InformationLength: Cardinal; ReturnLength: PCardinal): Integer; stdcall;
const
  PROCESS_BASIC_INFORMATION_CLASS = 0;
  PROCESS_WOW64_INFORMATION_CLASS = 26;
begin
  Owner := 0;
  Result := False;
  var Query: TNtQueryInformationProcess := GetProcAddress(GetModuleHandle('ntdll.dll'), 'NtQueryInformationProcess');
  if not Assigned(Query) then
    Exit;
  if TargetLayout.Is64Bit then begin
    var Info: array[0..5] of UInt64;
    FillChar(Info, SizeOf(Info), 0);
    if Query(FProcess, PROCESS_BASIC_INFORMATION_CLASS, @Info[0], SizeOf(Info), nil) <> 0 then
      Exit;
    var Lock: UInt64 := 0;
    var Thread: UInt64 := 0;
    if (Info[1] = 0) or not ReadProcessMemoryAt(Info[1] + $110, @Lock, 8) or (Lock = 0) or
       not ReadProcessMemoryAt(Lock + $10, @Thread, 8) then
      Exit;
    Owner := Cardinal(Thread);
    Exit(True);
  end;
  var Peb32: NativeUInt := 0;
  if (Query(FProcess, PROCESS_WOW64_INFORMATION_CLASS, @Peb32, SizeOf(Peb32), nil) <> 0) or (Peb32 = 0) then
    Exit;
  var Lock32: Cardinal := 0;
  var Thread32: Cardinal := 0;
  if not ReadProcessMemoryAt(UInt64(Peb32) + $A0, @Lock32, 4) or (Lock32 = 0) or
     not ReadProcessMemoryAt(UInt64(Lock32) + $0C, @Thread32, 4) then
    Exit;
  Owner := Thread32;
  Result := True;
end;

function TWinDebugger.LoadTimingRuntime(const DllPath: string; const Dims: TTimingArenaDims;
  out State: TTimingRuntimeState; out Refusal: string): Boolean;
const
  DONT_RESOLVE_DLL_REFERENCES = 1;
begin
  State := FTimingRuntime;
  Refusal := '';
  if FTimingRuntime.Loaded then
    Exit(True);
  if (FProcess = 0) or FHasExited then
    Refusal := 'there is no live process'
  else if not FIsStopped then
    Refusal := 'the program is running: the timing runtime is loaded into it at a stop'
  else if FPendingContinueStatus <> DBG_CONTINUE then
    Refusal := 'the program is stopped on an exception: continue it to a breakpoint or a pause first'
  else if FInRemoteCall <> 0 then
    Refusal := 'a call made in the program is in flight'
  else if not FileExists(DllPath) then
    Refusal := 'the timing runtime is missing: ' + DllPath;
  if Refusal <> '' then
    Exit(False);
  var Owner: Cardinal;
  if LoaderLockOwner(Owner) and (Owner <> 0) then begin
    Refusal := Format('thread %d holds the loader lock (it is loading or unloading a module): stop the program ' +
      'elsewhere and ask again', [Owner]);
    Exit(False);
  end;
  var Clock := TStopwatch.StartNew;
  var LoadVA: UInt64 := 0;
  var Base: UInt64;
  for var Name in ['kernel32.dll', 'kernelbase.dll'] do
    if FDllBases.TryGetValue(Name, Base) and TryResolveExportedRoutine(Base, 'LoadLibraryExW', LoadVA) then
      Break;
  if LoadVA = 0 then begin
    Refusal := 'LoadLibraryExW was not found in the program''s kernel32.dll or kernelbase.dll';
    Exit(False);
  end;
  var PathBytes := TEncoding.Unicode.GetBytes(DllPath + #0);
  var PathVA := UInt64(VirtualAllocEx(FProcess, nil, Length(PathBytes), MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE));
  if (PathVA = 0) or not WriteMemoryAt(PathVA, @PathBytes[0], Length(PathBytes)) then begin
    Refusal := 'memory for the runtime''s path could not be had in the program';
    Exit(False);
  end;
  var IntResult, FloatResult: UInt64;
  var Called: Boolean;
  // LoadLibraryExW(path, 0, DONT_RESOLVE_DLL_REFERENCES): the loader maps and
  // relocates the runtime and runs nothing of it. On x86 the call is stdcall
  // and the synthetic call is Delphi's register convention: three empty
  // register arguments, then the three real ones, which that convention
  // pushes left to right -- so in reverse, to land in stdcall's order.
  if TargetLayout.Is64Bit then
    Called := RunMethodCall(LoadVA, [PathVA, 0, DONT_RESOLVE_DLL_REFERENCES],
      [sakOrdinal, sakOrdinal, sakOrdinal], IntResult, FloatResult)
  else
    Called := RunMethodCall(LoadVA, [0, 0, 0, DONT_RESOLVE_DLL_REFERENCES, 0, PathVA],
      [sakOrdinal, sakOrdinal, sakOrdinal, sakOrdinal, sakOrdinal, sakOrdinal], IntResult, FloatResult);
  VirtualFreeEx(FProcess, Pointer(PathVA), 0, MEM_RELEASE);
  if not TargetLayout.Is64Bit then
    IntResult := IntResult and $FFFFFFFF;
  if (not Called) or (IntResult = 0) then begin
    Refusal := 'LoadLibraryExW of the timing runtime failed in the program';
    if FLastSyntheticCallError <> '' then
      Refusal := Refusal + ': ' + FLastSyntheticCallError;
    Exit(False);
  end;
  var ModuleBase := IntResult;
  var AttachVA: UInt64;
  if not TryResolveExportedRoutine(ModuleBase, 'ProfRtAttach', AttachVA) then begin
    Refusal := 'the loaded runtime exports no ProfRtAttach: ' + DllPath;
    Exit(False);
  end;
  var HashSlots: Cardinal := 1;
  while HashSlots < Dims.NodeCapacity * 2 do
    HashSlots := HashSlots * 2;
  var ThreadSlots: Cardinal := 1;
  while ThreadSlots < Dims.MaxThreads * 4 do
    ThreadSlots := ThreadSlots * 2;
  var Size := TimingArenaSize(Dims.MaxThreads, Dims.ShadowDepth, Dims.NodeCapacity, HashSlots, ThreadSlots,
    Dims.RoutineCapacity, Dims.LineCapacity);
  var Arena := UInt64(VirtualAllocEx(FProcess, nil, NativeUInt(Size), MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE));
  if Arena = 0 then begin
    Refusal := Format('%d MB for the timing arena could not be had in the program', [Size div (1024 * 1024)]);
    Exit(False);
  end;
  var Header: TTimingArenaHeader;
  InitTimingArenaHeader(Header, Dims.MaxThreads, Dims.ShadowDepth, Dims.NodeCapacity, HashSlots, ThreadSlots,
    Dims.RoutineCapacity, Dims.LineCapacity);
  if not WriteMemoryAt(Arena, @Header, SizeOf(Header)) then begin
    Refusal := 'the timing arena could not be written';
    Exit(False);
  end;
  if (not RunMethodCall(AttachVA, [Arena], [sakOrdinal], IntResult, FloatResult)) or
     ((IntResult and $FFFFFFFF) <> 1) or not ReadProcessMemoryAt(Arena, @Header, SizeOf(Header)) or
     (Header.Attached <> 1) or (Header.EnterHandler = 0) or (Header.LeaveHandler = 0) or
     (Header.LineHandler = 0) then begin
    Refusal := 'the timing runtime did not attach to its arena';
    if FLastSyntheticCallError <> '' then
      Refusal := Refusal + ': ' + FLastSyntheticCallError;
    Exit(False);
  end;
  FTimingRuntime := Default(TTimingRuntimeState);
  FTimingRuntime.Loaded       := True;
  FTimingRuntime.DllPath      := DllPath;
  FTimingRuntime.ModuleBase   := ModuleBase;
  FTimingRuntime.Arena        := Arena;
  FTimingRuntime.ArenaSize    := Size;
  FTimingRuntime.Dims         := Dims;
  FTimingRuntime.EnterHandler := Header.EnterHandler;
  FTimingRuntime.LeaveHandler := Header.LeaveHandler;
  FTimingRuntime.LineHandler  := Header.LineHandler;
  FTimingRuntime.ReturnThunk  := Header.ReturnThunk;
  FTimingRuntime.LoadMilliseconds := Clock.Elapsed.TotalMilliseconds;
  TryResolveExportedRoutine(ModuleBase, 'ProfRtTicks', FTimingRuntime.TicksRoutine);
  State := FTimingRuntime;
  DapLog(Format('Timing runtime %s loaded at $%x, arena $%x (%d KB), enter $%x leave $%x thunk $%x, %.1f ms',
    [DllPath, ModuleBase, Arena, Size div 1024, Header.EnterHandler, Header.LeaveHandler, Header.ReturnThunk,
     FTimingRuntime.LoadMilliseconds]));
  Result := True;
end;

function TWinDebugger.TimingRuntimeState: TTimingRuntimeState;
begin
  Result := FTimingRuntime;
end;

function TWinDebugger.ArmTimingSites(const Request: TTimingArmRequest; out Outcome: TCountingArmOutcome;
  out Refusal: string): Boolean;
begin
  Outcome := Default(TCountingArmOutcome);
  Refusal := '';
  if (FProcess = 0) or FHasExited then begin
    Refusal := 'there is no live process';
    Exit(False);
  end;
  if not FTimingRuntime.Loaded then begin
    Refusal := 'the timing runtime is not loaded';
    Exit(False);
  end;
  if FAttached and (not FKillOnDetach) and not Request.AcceptBytesLeftBehindIfTheDebuggerDies then begin
    Refusal := 'this process was attached to with killOnDetach false, so Windows lets it live if the ' +
      'debugger dies, and a debugger that dies cannot take its patches back. A clean detach restores ' +
      'every byte. Ask again accepting that risk explicitly, or attach with killOnDetach true';
    Exit(False);
  end;
  var Base, Size: UInt64;
  if (not ModuleRangeFor(Request.ModuleBase, Base, Size)) or (Base <> Request.ModuleBase) then begin
    Refusal := Format('no module is mapped at $%x', [Request.ModuleBase]);
    Exit(False);
  end;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    var Handlers: TTimingHandlers;
    Handlers.Enter := FTimingRuntime.EnterHandler;
    Handlers.Leave := FTimingRuntime.LeaveHandler;
    Handlers.Line  := FTimingRuntime.LineHandler;
    if not FCounting.InstallTiming(Request.ResultKey, Base, Size, TargetLayout.Is64Bit, Request.Sites, Handlers,
             CountingLiveState, Outcome) then begin
      Refusal := Format('the module at $%x carries probes under another result key', [Base]);
      Exit(False);
    end;
  finally
    ReleaseHeldThreads(Held);
  end;
  var Why := '';
  for var Refusal_ := Low(TCountingSiteRefusal) to High(TCountingSiteRefusal) do
    if Outcome.Refused[Refusal_] > 0 then
      Why := Why + Format('; %d %s', [Outcome.Refused[Refusal_], CountingSiteRefusalText(Refusal_)]);
  DapLog(Format('ArmTimingSites %s at $%x: %d asked, %d installed (%d jumps, %d call forms, %d retargeted calls; ' +
    '%d under a breakpoint), %d refused%s, %d trampoline bytes, %.1f ms', [Request.ResultKey, Base,
     Outcome.Requested, Outcome.InstalledTotal, Outcome.Installed[cfJump], Outcome.Installed[cfCallForm],
     Outcome.Installed[cfRetargetedCall], Outcome.UnderBreakpoint, Outcome.RefusedTotal, Why,
     Outcome.TrampolineBytes, Outcome.Milliseconds]));
  Result := True;
end;

function TWinDebugger.DisarmTimingSites(ModuleBase: UInt64): TCountingDisarmOutcome;
begin
  Result := Default(TCountingDisarmOutcome);
  if (FProcess = 0) or FHasExited or (FCounting.TimingInstalledCount = 0) then
    Exit;
  var Held: TArray<THandle> := nil;
  if not FIsStopped then
    Held := HoldEveryThread;
  try
    Result := FCounting.Withdraw(ModuleBase, CountingLiveState, True);
  finally
    ReleaseHeldThreads(Held);
  end;
  DapLog(Format('DisarmTimingSites $%x: %d restored, %d no longer ours, %d thread(s) moved', [ModuleBase,
    Result.Restored, Result.Lost, Result.ThreadsMoved]));
end;

function TWinDebugger.ReadTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;

  function FromKept(const Kept: TBytes; At: UInt64): Boolean;
  begin
    Result := (Offset >= At) and (Offset + Size <= At + UInt64(Length(Kept)));
    if Result and (Size > 0) then
      Move(Kept[Offset - At], Buf^, Size);
  end;

begin
  // After the exit event, what was kept of it.
  if FHasExited and FTimingKept then
    Exit(FromKept(FTimingKeptHead, 0) or FromKept(FTimingKeptNodes, FTimingKeptNodesAt));
  Result := FTimingRuntime.Loaded and (FProcess <> 0) and (Offset + Size <= FTimingRuntime.ArenaSize) and
    ReadProcessMemoryAt(FTimingRuntime.Arena + Offset, Buf, Size);
end;

function TWinDebugger.WriteTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
begin
  Result := FTimingRuntime.Loaded and (FProcess <> 0) and (not FHasExited) and
    (Offset + Size <= FTimingRuntime.ArenaSize) and WriteMemoryAt(FTimingRuntime.Arena + Offset, Buf, Size);
end;

// At the exit event, before it is continued: the header and the threads, and
// the nodes in use, copied out so that the collection can write its results
// once the process memory is gone.
procedure TWinDebugger.KeepTimingArena;
begin
  FTimingKept := False;
  var Header: TTimingArenaHeader;
  if not ReadTimingArena(0, @Header, SizeOf(Header)) then
    Exit;
  var HeadBytes := NativeUInt(Header.ShadowOffset);
  var NodeBytes := NativeUInt(Min(Header.NodeCount, Header.NodeCapacity)) * SizeOf(TTimingNode);
  if (HeadBytes > FTimingRuntime.ArenaSize) or (UInt64(Header.NodesOffset) + NodeBytes > FTimingRuntime.ArenaSize) then
    Exit;
  SetLength(FTimingKeptHead, HeadBytes);
  SetLength(FTimingKeptNodes, NodeBytes);
  if (HeadBytes > 0) and not ReadTimingArena(0, @FTimingKeptHead[0], HeadBytes) then
    Exit;
  if (NodeBytes > 0) and not ReadTimingArena(Header.NodesOffset, @FTimingKeptNodes[0], NodeBytes) then
    Exit;
  FTimingKeptNodesAt := Header.NodesOffset;
  FTimingKept := True;
end;

function TWinDebugger.TimingTargetIs64Bit: Boolean;
begin
  Result := TargetLayout.Is64Bit;
end;

{ IStackSampleTarget }

function TWinDebugger.SampleProcessHandle: THandle;
begin
  Result := 0;
  if not FHasExited then
    Result := FProcess;
end;

function TWinDebugger.SampleTargetIs64Bit: Boolean;
begin
  Result := TargetLayout.Is64Bit;
end;

function TWinDebugger.SampleModules: TArray<TSampleModuleInfo>;
begin
  Result := nil;
  if (FProcess = 0) or FHasExited then
    Exit;
  var Main: TSampleModuleInfo;
  Main.Base := FImageBase;
  Main.Size := FImageSize;
  Main.Name := '';
  Result := [Main];
  for var KV in FDllBases do begin
    var Item: TSampleModuleInfo;
    Item.Base := KV.Value;
    Item.Size := 0;
    FDllSizes.TryGetValue(KV.Key, Item.Size);
    Item.Name := KV.Key;
    Result := Result + [Item];
  end;
end;

function TWinDebugger.SampleThreads: TArray<TSampleThreadRef>;
begin
  Result := nil;
  for var KV in FThreads do begin
    var Item: TSampleThreadRef;
    Item.ThreadId := KV.Key;
    Item.Handle   := KV.Value;
    Result := Result + [Item];
  end;
end;

function TWinDebugger.ReadProgramBytes(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
begin
  Result := (FProcess <> 0) and (not FHasExited) and ReadCodeExact(VA, Buf, Size);
end;

// The sampler walks on its own thread; the table's address map takes its lock.
function TWinDebugger.SamplePcMapper: TSamplePcMapper;
begin
  Result :=
    function(var Pc, Sp: UInt64): Boolean
    begin
      Result := MapOutOfTrampoline(Pc, Sp);
    end;
end;

// x86: called by the sampler on its own thread, under its table's lock; reads
// the arena from there (ReadProcessMemory) and never raises.
function TWinDebugger.SampleReturnThunk(out Mapper: TSampleReturnMapper): UInt64;
begin
  Mapper := nil;
  Result := TimingReturnThunk;
  if Result = 0 then
    Exit;
  var Read := TimingArenaReader;
  Mapper :=
    function(ThreadId: Cardinal; SlotVA: UInt64; var ReturnAddress: UInt64): Boolean
    begin
      try
        var Original: UInt64;
        Result := TimingReplacedReturn(Read, ThreadId, SlotVA, Original);
        if Result then
          ReturnAddress := Original;
      except
        Result := False;
      end;
    end;
end;

function TWinDebugger.ReferenceWalk(Thread: THandle; MaxFrames: Integer;
  out Origins: TArray<string>): TArray<UInt64>;
var
  // FillStackWalkContext wants a CONTEXT it can write; only the seeds are used.
  Ctx: TContext;
begin
  Result  := nil;
  Origins := nil;
  if (FProcess = 0) or FHasExited or (Thread = 0) then
    Exit;
  EnsureSymInitialized;
  var SeedPc, SeedSp, SeedFp: UInt64;
  if not FillStackWalkContext(Thread, Ctx, SeedPc, SeedSp, SeedFp) then
    Exit;
  var Raw := WalkRawFrames(Thread, SeedPc, SeedSp, SeedFp, MaxFrames);
  SetLength(Result, Length(Raw));
  SetLength(Origins, Length(Raw));
  for var I := 0 to High(Raw) do begin
    Result[I]  := Raw[I].PC;
    Origins[I] := FrameOriginName(Raw[I].Origin);
  end;
end;

{ IDebugTarget event accessors }

function  TWinDebugger.GetOnStopped:     TOnStopped;     begin Result := FOnStopped;     end;
procedure TWinDebugger.SetOnStopped(const V: TOnStopped); begin FOnStopped := V;         end;
function  TWinDebugger.GetOnExited:      TOnExited;      begin Result := FOnExited;      end;
procedure TWinDebugger.SetOnExited(const V: TOnExited);  begin FOnExited := V;           end;
function  TWinDebugger.GetOnOutput:      TOnOutput;      begin Result := FOnOutput;      end;
procedure TWinDebugger.SetOnOutput(const V: TOnOutput);  begin FOnOutput := V;           end;
function  TWinDebugger.GetOnNotice:      TOnOutput;      begin Result := FOnNotice;      end;
procedure TWinDebugger.SetOnNotice(const V: TOnOutput);  begin FOnNotice := V;           end;
function  TWinDebugger.GetOnDllLoaded:   TOnDllLoaded;   begin Result := FOnDllLoaded;   end;
procedure TWinDebugger.SetOnDllLoaded(const V: TOnDllLoaded);   begin FOnDllLoaded := V;   end;
function  TWinDebugger.GetOnDllUnloaded: TOnDllUnloaded; begin Result := FOnDllUnloaded; end;
procedure TWinDebugger.SetOnDllUnloaded(const V: TOnDllUnloaded); begin FOnDllUnloaded := V; end;
function  TWinDebugger.GetOnBpHit:       TOnBpHit;       begin Result := FOnBpHit;       end;
procedure TWinDebugger.SetOnBpHit(const V: TOnBpHit);    begin FOnBpHit := V;            end;
function  TWinDebugger.GetOnExceptionLogged: TOnExceptionLogged; begin Result := FOnExceptionLogged; end;
procedure TWinDebugger.SetOnExceptionLogged(const V: TOnExceptionLogged); begin FOnExceptionLogged := V; end;

function TWinDebugger.ProcessHandle:     THandle; begin Result := FProcess;            end;
function TWinDebugger.ImageBase:         UInt64;  begin Result := FImageBase;          end;
function TWinDebugger.GetStoppedThreadId: DWORD;  begin Result := FStoppedTid;         end;

function TWinDebugger.GetThreadIds: TArray<DWORD>;
begin
  SetLength(Result, FThreads.Count);
  var I := 0;
  for var KV in FThreads do begin
    Result[I] := KV.Key;
    Inc(I);
  end;
  TArray.Sort<DWORD>(Result);
end;

// GetThreadDescription is the Win10 1607+ API for SetThreadDescription
// names. Resolve dynamically so we still load on older Windows where the
// API is absent.
type
  TGetThreadDescription = function(hThread: THandle; out ppszThreadDescription: PWideChar): HRESULT; stdcall;

var
  GGetThreadDescription:  TGetThreadDescription;
  GGetThreadDescResolved: Boolean;

function TryGetThreadDescription(TH: THandle; out Name: string): Boolean;
var
  Buf: PWideChar;
begin
  Result := False;
  Name := '';
  if not GGetThreadDescResolved then begin
    GGetThreadDescResolved := True;
    var H := GetModuleHandleW('kernel32.dll');
    if H <> 0 then
      GGetThreadDescription := TGetThreadDescription(
        GetProcAddress(H, 'GetThreadDescription'));
  end;
  if not Assigned(GGetThreadDescription) then Exit;
  if Succeeded(GGetThreadDescription(TH, Buf)) and (Buf <> nil) then begin
    Name := string(Buf);
    LocalFree(HLOCAL(Buf));
    Result := Name <> '';
  end;
end;

function TWinDebugger.GetThreadName(TID: DWORD): string;
begin
  // A name the thread announced itself (MS_VC_EXCEPTION) wins: it is what the
  // program calls that thread, it is what Delphi code actually sets, and it is
  // available on Windows versions predating SetThreadDescription. Looked up per
  // call, so a name announced after the thread started is reflected by the next
  // threads request.
  if FThreadNames.TryGetValue(TID, Result) and (Result <> '') then
    Exit;
  var TH: THandle;
  if FThreads.TryGetValue(TID, TH) and (TH <> 0) then
    if TryGetThreadDescription(TH, Result) and (Result <> '') then
      Exit;
  if TID = FStoppedTid then
    Result := Format('Thread %d (stopped)', [TID])
  else
    Result := Format('Thread %d', [TID]);
end;
function TWinDebugger.HasExited:         Boolean; begin Result := FHasExited;          end;
function TWinDebugger.LastExceptionDesc: string;     begin Result := FLastExceptionDesc;     end;
function TWinDebugger.LastExceptionClass: string;    begin Result := FLastExceptionClass;    end;
function TWinDebugger.LastExceptionMessage: string;  begin Result := FLastExceptionMessage;  end;
function TWinDebugger.CurrentExceptionObject: UInt64; begin Result := FExceptionObjAddr;       end;

function TWinDebugger.TryResolveExportedRoutine(ModBase: UInt64;
  const ExportName: AnsiString; out VA: UInt64): Boolean;
const
  MAX_EXPORT_NAMES = 200000;   // rtl290.bpl carries ~50 000; well clear of it
var
  // Filled by the bulk read below, before NameAt is ever called.
  NamePtrs: TArray<UInt32>;

  function ReadU16(At: UInt64; out Value: Word): Boolean;
  begin
    Value  := 0;
    Result := ReadProcessMemoryAt(At, @Value, SizeOf(Value));
  end;

  function ReadU32(At: UInt64; out Value: UInt32): Boolean;
  begin
    Value  := 0;
    Result := ReadProcessMemoryAt(At, @Value, SizeOf(Value));
  end;

  function NameAt(Index: Integer): AnsiString;
  var
    Buf: array[0..511] of AnsiChar;
  begin
    Result := '';
    FillChar(Buf, SizeOf(Buf), 0);
    // A short read at the end of a section is normal; the buffer stays
    // zero-filled and the name simply ends where the bytes did.
    if not ReadProcessMemoryAt(ModBase + NamePtrs[Index], @Buf[0], SizeOf(Buf) - 1) then
      Exit;
    Result := AnsiString(PAnsiChar(@Buf[0]));
  end;

begin
  VA     := 0;
  Result := False;
  if ModBase = 0 then Exit;

  var MzSig: Word;
  if not ReadU16(ModBase, MzSig) or (MzSig <> $5A4D) then Exit;
  var NtOff: UInt32;
  if not ReadU32(ModBase + $3C, NtOff) or (NtOff = 0) or (NtOff > $10000) then Exit;
  var PeSig: UInt32;
  if not ReadU32(ModBase + NtOff, PeSig) or (PeSig <> $00004550) then Exit;
  var OptMagic: Word;
  if not ReadU16(ModBase + NtOff + 24, OptMagic) then Exit;
  // The data directories start at a different offset in the optional header
  // for PE32 and PE32+, and a WOW64 target's modules are PE32 while the
  // debugger is not. Read the magic rather than assuming either.
  var DirOff: UInt32;
  case OptMagic of
    $010B: DirOff := NtOff + 24 + 96;
    $020B: DirOff := NtOff + 24 + 112;
  else
    Exit;
  end;
  var ExpRva, ExpSize: UInt32;
  if not ReadU32(ModBase + DirOff, ExpRva) then Exit;
  if not ReadU32(ModBase + DirOff + 4, ExpSize) then Exit;
  if (ExpRva = 0) or (ExpSize = 0) then Exit;

  var NumNames, NamesRva, OrdinalsRva, FunctionsRva: UInt32;
  if not ReadU32(ModBase + ExpRva + 24, NumNames) then Exit;
  if not ReadU32(ModBase + ExpRva + 28, FunctionsRva) then Exit;
  if not ReadU32(ModBase + ExpRva + 32, NamesRva) then Exit;
  if not ReadU32(ModBase + ExpRva + 36, OrdinalsRva) then Exit;
  if (NumNames = 0) or (NumNames > MAX_EXPORT_NAMES) then Exit;

  // One bulk read of the name-pointer array, then a binary search over it: the
  // PE format requires the name table to be sorted, and a 50 000-entry linear
  // scan would be 50 000 cross-process reads.
  SetLength(NamePtrs, NumNames);
  if not ReadProcessMemoryAt(ModBase + NamesRva, @NamePtrs[0],
           NativeUInt(NumNames) * SizeOf(UInt32)) then Exit;

  var Lo := 0;
  var Hi := Integer(NumNames) - 1;
  var Found := -1;
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) div 2;
    var Cmp := CompareStr(string(NameAt(Mid)), string(ExportName));  // ordinal, as the table is sorted
    if Cmp = 0 then begin
      Found := Mid;
      Break;
    end;
    if Cmp < 0 then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  if Found < 0 then Exit;

  var Ordinal: Word;
  if not ReadU16(ModBase + OrdinalsRva + UInt64(Found) * 2, Ordinal) then Exit;
  var FuncRva: UInt32;
  if not ReadU32(ModBase + FunctionsRva + UInt64(Ordinal) * 4, FuncRva) then Exit;
  if FuncRva = 0 then Exit;
  // An RVA inside the export directory itself is a FORWARDER string, not code.
  if (FuncRva >= ExpRva) and (FuncRva < ExpRva + ExpSize) then Exit;
  VA     := ModBase + FuncRva;
  Result := True;
end;

function TWinDebugger.ExceptHandlerScopeUnavailableReason: string;
begin
  Result := '';
end;

function TWinDebugger.TryGetHandlerException(out Kind: TExcHandlerBlockKind;
  out ObjVA: UInt64; out Reason: string): Boolean;
const
  // System.ExceptObject returns RaiseListPtr^.ExceptObject for the CALLING
  // thread -- the RTL's own answer to "what is being handled here", pushed by
  // the handler prologue and popped by @DoneExcept. Confirmed against the
  // shipped RTL source (System.pas, TABLE_BASED_EXCEPTIONS branch) and present
  // as a public symbol in both a Win64 and a Win32 Delphi binary.
  //
  // It is read by CALLING it rather than by reading the threadvar, because
  // RaiseListPtr lives in Delphi's own TLS block at an offset the compiler
  // keeps to itself: no symbol carries it, so there is nothing to read.
  EXCEPT_OBJECT_SYMBOL = 'System.ExceptObject';

  // WHICH System.ExceptObject. There can be more than one in a process and
  // they do not share a raise list: an exe that statically links the RTL has
  // its own, and a package that `requires rtl` uses the one in rtl<ver>.bpl.
  // Calling the wrong copy reads an empty raise list and reports, with
  // complete confidence, that nothing is being handled.
  //
  // So: the copy in the MODULE THE HANDLER IS EXECUTING IN wins. When that
  // module has no copy of its own -- the packaged case, where the RTL lives in
  // rtl<ver>.bpl and that binary ships without debug information -- fall back
  // to the export directory, which is the only thing in a stripped package
  // that still names a routine.
  function TryResolveExceptObjectRoutine(PC: UInt64; out FnVA: UInt64;
    out Why: string): Boolean;
  begin
    FnVA   := 0;
    Why    := '';
    Result := False;
    var PcModBase := SymGetModuleBase64(FProcess, PC);

    var Candidates := FDebugInfo.NameToRvaCandidates(EXCEPT_OBJECT_SYMBOL);
    for var Rva in Candidates do begin
      var VA := RvaToVA(Rva);
      if (PcModBase <> 0) and (SymGetModuleBase64(FProcess, VA) <> PcModBase) then
        Continue;
      FnVA := VA;
      Exit(True);
    end;

    var ExportName: AnsiString;
    if TargetLayout.PointerSize = 8 then
      ExportName := '_ZN6System12ExceptObjectEv'
    else
      ExportName := '@System@ExceptObject$qqrv';
    // The handler's own module first, then every other mapped module. In a
    // packaged application exactly one binary exports it, so the order only
    // decides how quickly the search ends.
    if TryResolveExportedRoutine(PcModBase, ExportName, FnVA) then
      Exit(True);
    for var KV in FDllBases do
      if (KV.Value <> PcModBase) and
         TryResolveExportedRoutine(KV.Value, ExportName, FnVA) then
        Exit(True);
    if (FImageBase <> PcModBase) and
       TryResolveExportedRoutine(FImageBase, ExportName, FnVA) then
      Exit(True);

    Why := Format('%s could not be located in the module this handler runs in, ' +
      'nor exported by any module mapped in the target, so the RTL''s own record ' +
      'of the exception being handled cannot be read', [EXCEPT_OBJECT_SYMBOL]);
  end;

begin
  Kind   := ehbNone;
  ObjVA  := 0;
  Reason := '';
  Result := False;
  if FDebugInfo = nil then begin
    Reason := 'no debug information is loaded for this target';
    Exit;
  end;
  // At an exception stop the thread is at the RAISE, not inside a handler, and
  // hijacking it to run a synthetic call there is refused anyway. The exception
  // object of that stop is CurrentExceptionObject's job.
  if StoppedOnUndeliveredException then begin
    Reason := 'the target is stopped ON an exception, not inside a handler';
    Exit;
  end;

  var PC: UInt64 := FActiveFramePC;
  if PC = 0 then begin
    var TH := ThreadHandle(FStoppedTid);
    if TH = 0 then begin
      Reason := 'the stopped thread could not be opened';
      Exit;
    end;
    var Ctx := Default(TContext);
    Ctx.ContextFlags := CONTEXT_FULL;
    if not GetThreadContext(TH, Ctx) then begin
      Reason := 'the register context of the stopped thread could not be read';
      Exit;
    end;
    PC := Ctx.Rip;
  end;

  var Blk: TExcHandlerBlock;
  if not TryGetExceptHandlerBlockAt(PC, Blk) then begin
    Reason := ExceptHandlerScopeUnavailableReason;
    if Reason = '' then
      Reason := Format('$%x is not inside an `except` block this debugger can ' +
        'locate in the routine''s exception-dispatch data', [PC]);
    Exit;
  end;
  Kind := Blk.Kind;

  var FnVA: UInt64;
  if not TryResolveExceptObjectRoutine(PC, FnVA, Reason) then
    Exit;

  var IntResult, FloatResult: UInt64;
  if not RunRemoteCallEx(FnVA, 0, 0, 0, 0, IntResult, FloatResult) then begin
    Reason := Format('calling %s in the target failed: %s',
      [EXCEPT_OBJECT_SYMBOL, LastSyntheticCallError]);
    Exit;
  end;
  if IntResult = 0 then begin
    // Inside a handler block and yet no exception on the raise list: the only
    // way that happens is a PC that is genuinely elsewhere (an inlined body,
    // a mis-decoded block). Say so rather than showing a nil object.
    Reason := 'the RTL reports no exception being handled on this thread';
    Exit;
  end;
  ObjVA  := IntResult;
  Result := True;
end;
function TWinDebugger.LastExceptionIsDelphiRaise: Boolean; begin Result := FLastExcIsDelphiRaise; end;

function TWinDebugger.GetSourceLocation(out SourceFile: string;
  out Line: Integer): Boolean;
var
  RIP: UInt64;
  Loc: TSourceLocation;
begin
  SourceFile := '';
  Line       := 0;
  RIP        := CurrentRIP(FStoppedTid);
  Result     := FDebugInfo.RvaToSourceLine(VAToRva(RIP), Loc);
  if Result then begin
    SourceFile := Loc.SourceFile;
    Line       := Loc.Line;
  end;
end;

// Reads the first ~16 bytes of machine code at the given VA and returns the
// stack allocation done by the function prolog. Delphi Win64 uses one of:
//    55 48 83 EC NN                 push rbp; sub rsp, NN     (frame <128)
//    55 48 81 EC NN NN NN NN        push rbp; sub rsp, imm32  (larger frame)
// Returns 0 when the prolog cannot be recognised.
// Returns the value to use in the local-offset formula
//   actual_rbp_offset = (encoded_offset div 2) + ReadFrameSize
// Empirically that value is (N - ExtraPushBytes), where N is the operand of
// `sub rsp, N` in the prologue. When the prologue has no extra `push r64`
// instructions (ExtraPushBytes = 0) this collapses to N -- matching the
// historical behaviour for simple procs. For procs that save callee-preserved
// registers between `push rbp` and `sub rsp` (typical when there are managed
// locals like Variants), ExtraPushBytes > 0 and the subtraction is needed.
function TWinDebugger.ReadFrameSize(EntryVA: UInt64): UInt32;
var
  ExtraBytes: UInt32;
  Recognised: Boolean;
begin
  Result := ReadPrologInfo(EntryVA, ExtraBytes, Recognised);
  if not Recognised then
    Exit(0);
  if Result >= ExtraBytes then
    Dec(Result, ExtraBytes);
end;

const
  // UNWIND_OPCODE values (winnt.h).
  UWOP_PUSH_NONVOL     = 0;
  UWOP_ALLOC_LARGE     = 1;
  UWOP_ALLOC_SMALL     = 2;
  UWOP_SET_FPREG       = 3;
  UWOP_SAVE_NONVOL     = 4;
  UWOP_SAVE_NONVOL_FAR = 5;
  UWOP_SAVE_XMM128     = 8;
  UWOP_SAVE_XMM128_FAR = 9;
  UWOP_PUSH_MACHFRAME  = 10;

// Returns the prolog's stack-allocation size and the cumulative size of
// any non-volatile registers pushed BEFORE the main `sub rsp` (excluding
// rbp itself, which Delphi nested-frame walking handles separately).
//
// Two strategies, in priority order:
//   1. Win64 unwind data via DbgHelp.SymFunctionTableAccess64. Works for
//      any function that emits a `.pdata` entry (every Win64 function
//      by ABI) -- ASM-coded helpers, optimised release builds, non-Delphi
//      compiler output. We honour the UNWIND_INFO opcodes the same way
//      RtlVirtualUnwind would.
//   2. Hand-rolled byte pattern match for the standard Delphi prolog
//      shape (push rbp; [push rXX...]; sub rsp, NN; mov rbp, rsp).
//      Used as a fallback if no unwind data is available.
function TWinDebugger.ReadPrologInfo(EntryVA: UInt64;
  out ExtraPushBytes: UInt32; out Recognised: Boolean): UInt32;

  // Walk UNWIND_INFO + UNWIND_CODE array from debuggee memory at UnwindVA.
  function FromUnwindData(UnwindVA: UInt64; out FrameSize, ExtraPushes: UInt32): Boolean;
  var
    Header: array[0..3] of Byte;
    Codes:  array[0..63] of Word;
    CountOfCodes, I: Integer;
  begin
    Result := False;
    FrameSize := 0;
    ExtraPushes := 0;
    if not ReadProcessMemoryAt(UnwindVA, @Header, 4) then Exit;
    // Header[0] = (Version:3) | (Flags:5); Version must be 1 or 2.
    var Version := Header[0] and 7;
    if (Version <> 1) and (Version <> 2) then Exit;
    CountOfCodes := Header[2];
    if CountOfCodes = 0 then Exit(True);
    if CountOfCodes > 64 then CountOfCodes := 64;
    if not ReadProcessMemoryAt(UnwindVA + 4, @Codes[0], CountOfCodes * 2) then
      Exit;
    I := 0;
    while I < CountOfCodes do begin
      var Slot := Codes[I];
      var Op   := (Slot shr 8) and $0F;
      var Info := (Slot shr 12) and $0F;
      case Op of
        UWOP_PUSH_NONVOL: begin
          // Each push consumes 8 bytes. RBP itself (Info=5) is the
          // frame-pointer register; everything else is an extra push.
          if Info <> 5 then
            Inc(ExtraPushes, 8);
          Inc(I);
        end;
        UWOP_ALLOC_LARGE: begin
          if Info = 0 then begin
            Inc(FrameSize, UInt32(Codes[I + 1]) * 8);
            Inc(I, 2);
          end else begin
            // Info = 1: next two slots form a u32 byte count (no /8 scaling).
            Inc(FrameSize, UInt32(Codes[I + 1]) or
                           (UInt32(Codes[I + 2]) shl 16));
            Inc(I, 3);
          end;
        end;
        UWOP_ALLOC_SMALL: begin
          Inc(FrameSize, UInt32(Info) * 8 + 8);
          Inc(I);
        end;
        UWOP_SET_FPREG, UWOP_PUSH_MACHFRAME:
          Inc(I);
        UWOP_SAVE_NONVOL, UWOP_SAVE_XMM128:
          Inc(I, 2);
        UWOP_SAVE_NONVOL_FAR, UWOP_SAVE_XMM128_FAR:
          Inc(I, 3);
      else
        // Unknown opcode: bail out, fall back to byte-pattern matcher.
        Exit;
      end;
    end;
    Result := True;
  end;

var
  Bytes: array[0..31] of Byte;
  R: SIZE_T;
begin
  Result := 0;
  ExtraPushBytes := 0;
  Recognised := False;

  // Strategy 1: DbgHelp .pdata lookup. Returns nil if SymInitialize never
  // ran or the address is outside any loaded module's function table.
  var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, EntryVA);
  if RF <> nil then begin
    var ImageBase: UInt64 := SymGetModuleBase64(FProcess, EntryVA);
    if ImageBase <> 0 then begin
      var FS, EP: UInt32;
      if FromUnwindData(ImageBase + RF.UnwindInfoAddress, FS, EP) then begin
        Result := FS;
        ExtraPushBytes := EP;
        Recognised := True;
        Exit;
      end;
    end;
  end;

  // Strategy 2: byte-pattern matcher (Delphi-standard prolog shape). Read as
  // CODE: a routine's entry is the start of a line, and a breakpoint or a probe
  // there would otherwise turn `push rbp` into "prologue not recognised".
  R := ReadCodeMemoryAt(EntryVA, @Bytes, SizeOf(Bytes));
  if R < 5 then
    Exit;
  if Bytes[0] <> $55 then // push rbp
    Exit;
  // Skip REX-prefixed push r64 (41 5x: push r8..r15) and plain push r64 (50..57: push rax..rdi).
  var Off: Integer := 1;
  while Off < Integer(R) - 4 do begin
    if (Bytes[Off] >= $50) and (Bytes[Off] <= $57) then begin
      Inc(Off);
      Inc(ExtraPushBytes, 8);
    end else if (Bytes[Off] = $41) and (Bytes[Off + 1] >= $50) and (Bytes[Off + 1] <= $57) then begin
      Inc(Off, 2);
      Inc(ExtraPushBytes, 8);
    end else
      Break;
  end;

  // A frame larger than a page gets a stack-probe loop between the pushes and
  // the real allocation, so `sub rsp` is NOT the next instruction:
  //
  //   B8 <size:u32>        mov eax, <bytes to probe>
  //   48 2D 00 10 00 00    sub rax, 1000h
  //   88 04 04             mov [rsp+rax], al
  //   48 3D <limit:u32>    cmp rax, <limit>
  //   77 EF                ja   (back to the sub)
  //   48 81 EC <size:u32>  sub rsp, N        <- the allocation we actually want
  //
  // The loop is a fixed 22 bytes. Verify its signature at the expected offsets
  // rather than skipping blindly, then continue matching from the far side.
  // Without this the matcher stopped at the `B8` and reported frame size 0 --
  // measured against a routine whose real frame is 16464 bytes.
  if (Off + 22 < Integer(R)) and (Bytes[Off] = $B8) and
     (Bytes[Off + 5] = $48) and (Bytes[Off + 6] = $2D) and
     (Bytes[Off + 11] = $88) and (Bytes[Off + 12] = $04) and (Bytes[Off + 13] = $04) and
     (Bytes[Off + 14] = $48) and (Bytes[Off + 15] = $3D) and
     (Bytes[Off + 20] = $77) and (Bytes[Off + 21] = $EF) then
    Inc(Off, 22);

  if (Off + 3 < Integer(R)) and (Bytes[Off] = $48) and (Bytes[Off + 1] = $83) and (Bytes[Off + 2] = $EC) then begin
    Result := Bytes[Off + 3];
    Recognised := True;
  end else if (Off + 6 < Integer(R)) and (Bytes[Off] = $48) and (Bytes[Off + 1] = $81) and (Bytes[Off + 2] = $EC) then begin
    Result := PUInt32(@Bytes[Off + 3])^;
    Recognised := True;
  end else if (Off + 2 < Integer(R)) and (Bytes[Off] = $48) and (Bytes[Off + 1] = $8B) and (Bytes[Off + 2] = $EC) then begin
    // push rbp; [pushes]; mov rbp,rsp -- a genuine zero-byte local area.
    Result := 0;
    Recognised := True;
  end;
end;

// Returns the VA of the first instruction of the BODY of the function that
// contains VA, i.e. the first address at which the frame is fully established:
// past the UNWIND_INFO prologue AND past the register-argument spills and local
// initialisation the compiler emits before the first statement. Returns 0 when
// the answer cannot be established.
//
// Why this is needed at all: a function's ENTRY address already maps to a source
// line, so "we reached a new source line" is true from the very first instruction
// of a callee -- while RBP still belongs to the CALLER and none of the register
// arguments (RCX/RDX/R8/R9, XMM0..3) have been spilled to their home slots. Every
// [rbp+N] read there -- Self and each by-register parameter -- returns the
// caller's frame bytes, with a correct-looking type and no warning.
//
// The boundary is derived from the binary + the line table, never guessed:
//   * `.pdata`/UNWIND_INFO gives the function's exact extent (BeginAddress /
//     EndAddress) and SizeOfProlog, the compiler-emitted prologue length.
//   * The line table gives the real boundary. SizeOfProlog covers ONLY the
//     unwind-relevant frame setup (push rbp; push regs; sub rsp,N; mov rbp,rsp);
//     Delphi's `mov [rbp+home],rcx` argument spills come AFTER it and are
//     attributed to the routine's `begin` line. So the first address whose line
//     record differs from the ENTRY's line record is the first statement -- which
//     is exactly the address a breakpoint on that statement binds to, and why a
//     breakpoint there always reported correct values.
//
// Degenerate case: a routine written entirely on one line has a single line
// record, so no differing record exists inside it. Then the prologue end is the
// best available answer -- and for a leaf/frameless routine (SizeOfProlog = 0, as
// for a chained UNWIND_INFO) that is the entry itself, so such a routine is still
// reported at its very first instruction.
function TWinDebugger.FunctionBodyStartVA(VA: UInt64): UInt64;
const
  // A compiler-generated entry preamble is a few dozen bytes; the cap only stops
  // a pathological scan and is itself clamped to the function's real extent.
  PREAMBLE_SCAN_LIMIT = 4096;

  function SameLineRecord(const A, B: TSourceLocation): Boolean;
  begin
    if A.Line <> B.Line then
      Exit(False);
    Result := SameText(A.SourceFile, B.SourceFile);
  end;

begin
  Result := 0;
  if VA = 0 then
    Exit;
  EnsureSymInitialized;
  var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, VA);
  if RF = nil then begin
    // No `.pdata` for this address. On a 32-bit target there is none for ANY
    // address, so without this the step-into pivot never ran there at all and
    // a step into a routine parked on its ENTRY -- pre-prologue, where the
    // parameters are still the caller's frame bytes and the stack walk silently
    // drops the immediate caller. Measured on Win32 stepping into GetFortyTwo:
    // the stop was at funcStart+0 (`55 8B EC ...`, the push ebp itself) and the
    // call stack showed RunAllScenarios where RunEvalTests belonged.
    //
    // The line table alone answers the same question -- it is what
    // BreakpointBodyRva already uses for a breakpoint landing on a `begin`.
    var BodyRva := BreakpointBodyRva(VAToRva(VA));
    if BodyRva <> VAToRva(VA) then
      Result := RvaToVA(BodyRva);
    Exit;
  end;
  var ImageBase: UInt64 := SymGetModuleBase64(FProcess, VA);
  if ImageBase = 0 then
    Exit;
  var FuncStart := ImageBase + RF.BeginAddress;
  var FuncEnd   := ImageBase + RF.EndAddress;
  if (VA < FuncStart) or (VA >= FuncEnd) or (FuncEnd <= FuncStart) then
    Exit;
  // The record at the entry is the routine's first statement, not its
  // `begin`: no preamble to run past (BreakpointBodyRva, EntryRecordKind).
  if EntryRecordKind(VAToRva(FuncStart)) = erkStatement then
    Exit;

  var EntryLoc: TSourceLocation;
  if not FDebugInfo.RvaToSourceLine(VAToRva(FuncStart), EntryLoc) then
    Exit;

  var Limit := FuncEnd;
  if Limit > FuncStart + PREAMBLE_SCAN_LIMIT then
    Limit := FuncStart + PREAMBLE_SCAN_LIMIT;
  var Scan := FuncStart + 1;
  while Scan < Limit do begin
    var Loc: TSourceLocation;
    if FDebugInfo.RvaToSourceLine(VAToRva(Scan), Loc) and
       not SameLineRecord(Loc, EntryLoc) then
      Exit(Scan);
    Inc(Scan);
  end;

  // One line record covers the whole preamble: fall back to UNWIND_INFO's
  // authoritative prologue length.
  var Header: array[0..3] of Byte;
  if not ReadProcessMemoryAt(ImageBase + RF.UnwindInfoAddress, @Header, 4) then
    Exit;
  var Version := Header[0] and 7;
  if (Version <> 1) and (Version <> 2) then
    Exit;
  Result := FuncStart + Header[1];   // UNWIND_INFO.SizeOfProlog
end;

// Reads a Delphi nested procedure's saved parent-frame pointer. The hidden
// parameter is passed in RCX (Win64 ABI) and Delphi spills it to the home
// slot at RBP + FrameSize + 0x10. Returns 0 if the read fails or the proc
// has no recognisable parent frame pointer.
// Locates an enclosing routine's frame on the CURRENT call stack: the nearest
// frame above the child whose function entry is the parent's.
//
// This is the architecture-independent way to reach a nested procedure's static
// link, and it is why Win32 does not need the hidden-parameter offset measured
// in DevTools\Win32NestedLinkProbe.dpr. Computing that offset means computing
// the byte size of the child's declared stack parameters, and getting it wrong
// does not fail -- it produces a plausible WRONG frame, i.e. confident wrong
// values for every one of the parent's variables. Searching cannot do that: it
// either finds a frame the walker already vouched for, or nothing.
//
// "Above" is by stack address, since the stack grows down and a caller's frame
// is always at a higher address than its callee's. The NEAREST such frame is
// the right one when the parent recurses.
function TWinDebugger.FindParentFrameOnStack(ParentEntryVA, ChildRBP: UInt64): UInt64;
begin
  Result := 0;
  if (ParentEntryVA = 0) or (ChildRBP = 0) then
    Exit;
  for var Frame in GetStackFrames(FStoppedTid) do begin
    if Frame.FuncEntryVA <> ParentEntryVA then
      Continue;
    if (Frame.FrameRBP = 0) or (Frame.FrameRBP <= ChildRBP) then
      Continue;
    if (Result = 0) or (Frame.FrameRBP < Result) then
      Result := Frame.FrameRBP;
  end;
end;

function TWinDebugger.ReadParentFramePointer(
  ChildRBP: UInt64; ChildFrameSize, ChildExtraPushBytes: UInt32): UInt64;
var
  P: UInt64;
begin
  // Layout high -> low after Delphi prolog `push rbp; [push rX...]; sub rsp, N;
  // mov rbp, rsp`:
  //   RBP + N + EP       -> last extra-pushed register (EP = total extra-push bytes)
  //   RBP + N + EP + 8   -> saved RBP
  //   RBP + N + EP + 16  -> caller's RCX home slot (first shadow slot -- Delphi
  //                        stores the parent-frame pointer here for nested procs)
  // (The return address lives 8 bytes above RCX home; it's not what we need.)
  Result := 0;
  if ReadProcessMemoryAt(ChildRBP + ChildFrameSize + ChildExtraPushBytes + 16,
                         @P, 8) then
    Result := P;
end;

// Number of meaningful bytes to read from a local's slot. Narrow primitive
// types (Integer = 4, AnsiChar = 1, ...) leave the upper bytes of the
// destination UInt64 untouched; without this we'd fold stack garbage from
// the high half into Int64-cast displays. Falls back to 8 for any
// pointer-sized / unknown type so existing class/string/Int64 paths work
// unchanged.

// Builds TLocalValue records for one procedure's locals given:
//   FrameRBP    - the value of RBP for that procedure's frame
//   FuncEntryVA - VA of the procedure's first instruction (to read the prolog)
//   FuncName    - simple name used to look up locals in debug info
//   NamePrefix  - optional string prepended to each local's name (e.g. parent.)
// Two distinct STACK locals in one frame cannot share an address. When they do,
// the location data is not real and every one of them reads the same bytes --
// so the values are not merely imprecise, they are fabricated, and they arrive
// with plausible names and types and nothing marking them wrong.
//
// Measured on a 505 MB single-exe build of a real application: stopped in the
// program's MAIN BLOCK, TD32 had no entry for it and RSM's by-name lookup
// answered with 23 locals belonging to an unrelated JSON/RTTI routine, 22 of
// them carrying neither a frame offset nor a register. All 22 rendered the
// saved frame pointer as their value.
//
// Colliding entries are dropped rather than the whole set: an entry with a
// unique address may well be genuine -- the 23rd, at offset -4, was. Which
// member of a colliding group is the real one is not knowable, so none of them
// is kept. REGISTER-allocated locals are exempt: their value is not on the
// frame at all, so sharing a frame address says nothing about them.
//
// A free function so the rule can be tested on its own, without a live process.
function DropAddressCollisions(const Values: TArray<TLocalValue>;
  out Dropped: Integer): TArray<TLocalValue>;

  // Where the symbol itself is. Two const parameters may well be passed the same
  // record, and then share the address of their value.
  function SlotOf(const Value: TLocalValue): UInt64;
  begin
    if Value.SlotAddress <> 0 then
      Exit(Value.SlotAddress);
    Result := Value.Address;
  end;

begin
  Result  := nil;
  Dropped := 0;
  for var I := 0 to High(Values) do begin
    var Collides := False;
    // A local without an address (taken from a register, or unavailable at
    // this point) is not on the frame either.
    if (Values[I].RegId = 0) and (Values[I].Address <> 0) then
      for var J := 0 to High(Values) do
        if (J <> I) and (Values[J].RegId = 0) and
           (SlotOf(Values[J]) = SlotOf(Values[I])) then begin
          Collides := True;
          Break;
        end;
    if Collides then
      Inc(Dropped)
    else
      Result := Result + [Values[I]];
  end;
end;

// Measured on dcc64 -$O- (docs/TD32_FORMAT_NOTES.md, "Parameters of an x64
// leaf routine"): a routine that calls nothing and has no local starts with
// one store per register parameter, in parameter order --
//   48 89 4C 24 08        mov [rsp+8], rcx         (8 bytes)
//   89 54 24 10           mov [rsp+10h], edx       (4)
//   44 88 44 24 18        mov [rsp+18h], r8b       (1)
//   66 44 89 4C 24 20     mov [rsp+20h], r9w       (2)
//   F2 0F 11 44 24 08     movsd [rsp+8], xmm0      (8)
//   F3 0F 11 4C 24 10     movss [rsp+10h], xmm1    (4)
// and nothing else before the first of them.
function DecodeLeafHomeStores(EntryVA: UInt64; const Code: TBytes): TArray<TLeafHomeStore>;
const
  MAX_STORES = 4;   // four register parameters at most
  SIB_RSP    = $24; // base rsp, no index

  // The general register the Win64 convention passes the parameter of a home
  // slot in: rcx, rdx, r8, r9.
  function GpRegisterOfSlot(Slot: Integer): Integer;
  begin
    case Slot of
      8:  Result := 1;
      16: Result := 2;
      24: Result := 8;
      32: Result := 9;
    else
      Result := -1;
    end;
  end;

  // One store at Code[At]; False when the instruction is anything else.
  function DecodeOne(At: Integer; out Store: TLeafHomeStore): Boolean;
  begin
    Result := False;
    Store  := Default(TLeafHomeStore);
    var P := At;
    var OperandSize16 := False;
    var IsXmm := False;
    var XmmWidth := 0;
    if (P < Length(Code)) and (Code[P] = $66) then begin
      OperandSize16 := True;
      Inc(P);
    end
    else if (P < Length(Code)) and (Code[P] in [$F2, $F3]) then begin
      IsXmm := True;
      if Code[P] = $F2 then
        XmmWidth := 8
      else
        XmmWidth := 4;
      Inc(P);
    end;
    var Rex: Byte := 0;
    if (P < Length(Code)) and (Code[P] in [$40..$4F]) then begin
      Rex := Code[P];
      Inc(P);
    end;
    if P + 4 > Length(Code) then
      Exit;
    if IsXmm then begin
      if (Code[P] <> $0F) or (Code[P + 1] <> $11) then
        Exit;
      Inc(P, 2);
      Store.Width := XmmWidth;
    end
    else begin
      case Code[P] of
        $88: Store.Width := 1;
        $89:
          if Rex and $08 <> 0 then
            Store.Width := 8
          else if OperandSize16 then
            Store.Width := 2
          else
            Store.Width := 4;
      else
        Exit;
      end;
      Inc(P);
    end;
    // ModRM: [rsp + disp8] through a SIB byte, or [rsp + disp32].
    var ModRM := Code[P];
    var Mode := ModRM shr 6;
    if ((Mode <> 1) and (Mode <> 2)) or (ModRM and 7 <> 4) or (Code[P + 1] <> SIB_RSP) then
      Exit;
    var Reg := ((ModRM shr 3) and 7) or ((Rex and $04) shl 1);
    Inc(P, 2);
    if Mode = 1 then begin
      Store.Slot := ShortInt(Code[P]);
      Inc(P);
    end
    else begin
      if P + 4 > Length(Code) then
        Exit;
      Store.Slot := PInteger(@Code[P])^;
      Inc(P, 4);
    end;
    var Expected := GpRegisterOfSlot(Store.Slot);
    if Expected < 0 then
      Exit;
    if IsXmm then begin
      if Reg <> Store.Slot div 8 - 1 then
        Exit;
      Store.XmmRegister := Reg;
      Store.GpRegister  := -1;
    end
    else begin
      if Reg <> Expected then
        Exit;
      Store.GpRegister  := Reg;
      Store.XmmRegister := -1;
    end;
    Store.StoreVA := EntryVA + UInt64(At);
    Store.NextVA  := EntryVA + UInt64(P);
    Result := True;
  end;

begin
  Result := nil;
  var At := 0;
  while Length(Result) < MAX_STORES do begin
    var Store: TLeafHomeStore;
    if not DecodeOne(At, Store) then
      Break;
    Result := Result + [Store];
    At := Integer(Store.NextVA - EntryVA);
  end;
end;

procedure MarkUnavailable(var V: TLocalValue; const Reason: string);
begin
  V.Unavailable := Reason;
  V.SlotAddress := 0;
  V.Address     := 0;
  V.RawValue    := 0;
  V.ValueValid  := False;
end;

procedure TWinDebugger.FollowToTheValue(var V: TLocalValue; SlotAddress: UInt64);
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Parameters passed by reference": every
// consumer -- display, expansion, expressions, assignment, data breakpoints --
// then finds the value where it is, and none has to know how it was passed.
begin
  V.Kind := lkLocal;
  if V.Unavailable <> '' then
    Exit;
  if not V.ValueValid then begin
    MarkUnavailable(V, 'passed by reference: its slot cannot be read');
    Exit;
  end;
  var Target := V.RawValue;
  V.SlotAddress := SlotAddress;
  V.Address     := Target;
  V.RawValue    := 0;
  V.ValueValid  := (Target <> 0) and ReadValueSlotRaw(
    function(A: UInt64; Dest: Pointer; Size: Integer): Boolean
    begin
      Result := ReadProcessMemoryAt(A, Dest, Size);
    end,
    Target, V.TypeHint, TargetLayout.PointerSize, V.RawValue);
  if not V.ValueValid then
    MarkUnavailable(V, Format('passed by reference: nothing can be read at $%x', [Target]));
end;

function TWinDebugger.CollectLocalsForFrame(FrameRBP: UInt64;
  FuncEntryVA: UInt64; const FuncName, NamePrefix: string;
  FramePcRva: UInt64): TArray<TLocalValue>;
const
  // A leaf's first stack-passed parameter is at rsp + 28h: past the return
  // address and the four home slots.
  LEAF_FIRST_STACK_SLOT = 40;
var
  // x64 leaf only: the home-slot stores it starts with, and the frame's pc
  // (0 when the caller gave none).
  LeafStores: TArray<TLeafHomeStore>;
  FramePC:    UInt64;

  // Width of a local's lexical-block scope; 0/0 (function-wide) = widest.
  function BlockWidth(const S: TLocalSymbol): UInt64;
  begin
    if S.BlockEndRva = 0 then Exit(High(UInt64));
    Result := S.BlockEndRva - S.BlockStartRva;
  end;

  function IsVariantType(const TypeName: string): Boolean;
  begin
    Result := SameText(TypeName, 'Variant') or SameText(TypeName, 'OleVariant') or SameText(TypeName, 'TVarData');
  end;

  // Debug information that does not state the passing gives a var parameter the
  // type of its slot, `^T`: V is given T.
  procedure TakeTheTypeOfTheVariable(var V: TLocalValue);
  begin
    if not V.TypeHint.StartsWith('^') then
      Exit;
    V.TypeHint := V.TypeHint.Substring(1);
    V.TypeKind := FDebugInfo.LookupTypeKind(V.TypeHint);
    if V.TypeKind = 0 then
      V.TypeKind := V.PointeeKind;
    V.PointeeKind := 0;
  end;

  function FindLeafStore(Slot: Integer; out Store: TLeafHomeStore): Boolean;
  begin
    for var Candidate in LeafStores do
      if Candidate.Slot = Slot then begin
        Store := Candidate;
        Exit(True);
      end;
    Store  := Default(TLeafHomeStore);
    Result := False;
  end;

  function RegisterName(const Store: TLeafHomeStore): string;
  begin
    if Store.XmmRegister >= 0 then
      Exit(Format('xmm%d', [Store.XmmRegister]));
    case Store.GpRegister of
      1: Result := 'rcx';
      2: Result := 'rdx';
    else
      Result := Format('r%d', [Store.GpRegister]);
    end;
  end;

  // The register a parameter arrives in IS its value for these kinds (a
  // pointer for the reference ones); a record, a set or a float is not one
  // the value readers can take from a register.
  function ValueIsTheRegister(const V: TLocalValue): Boolean;
  begin
    if V.Kind = lkVarParam then
      Exit(True);
    // The kind of a predeclared type is often not resolved: named, then.
    for var Name in ['Integer', 'Cardinal', 'LongInt', 'LongWord', 'Int64', 'UInt64', 'NativeInt', 'NativeUInt',
                     'SmallInt', 'Word', 'ShortInt', 'Byte', 'Boolean', 'ByteBool', 'WordBool', 'LongBool',
                     'Char', 'WideChar', 'AnsiChar', 'Pointer'] do
      if SameText(V.TypeHint, Name) then
        Exit(True);
    var Kind := V.TypeKind;
    if Kind = 0 then
      Kind := FDebugInfo.LookupTypeKind(V.TypeHint);
    if (Kind = 0) or (Integer(Kind) > Ord(High(TTypeKind))) then
      Exit(False);
    Result := TTypeKind(Kind) in [tkInteger, tkChar, tkEnumeration, tkWChar, tkClass, tkPointer,
      tkClassRef, tkInterface, tkUString, tkLString, tkWString, tkDynArray, tkInt64, tkProcedure];
  end;

  // Before its store the parameter is still in the register it was passed in.
  function TakeFromRegister(var V: TLocalValue; const Store: TLeafHomeStore): Boolean;
  begin
    Result := False;
    if (Store.GpRegister < 0) or not ValueIsTheRegister(V) then
      Exit;
    var Regs := GetRegisters;
    if not Regs.Valid then
      Exit;
    var Full: UInt64;
    case Store.GpRegister of
      1: Full := Regs.Rcx;
      2: Full := Regs.Rdx;
      8: Full := Regs.R8;
      9: Full := Regs.R9;
    else
      Exit;
    end;
    if Store.Width < 8 then
      Full := Full and ((UInt64(1) shl (Store.Width * 8)) - 1);
    V.Address    := 0;
    V.RawValue   := Full;
    V.ValueValid := True;
    Result := True;
  end;

  // x64 leaf (RoutineIsLeaf): rsp is the one it was entered with and the
  // frame base is rsp - 8, so a record at offset D is at rsp + D - 8 at every
  // instruction. A stack-passed parameter is there from the call on; a
  // register parameter only once the routine has stored it into its home
  // slot. True when this settled V (from the register, or unavailable with
  // the reason); False when it is to be read from memory as usual.
  function SettledByLeafRule(var V: TLocalValue): Boolean;
  begin
    Result := True;
    var Slot := V.RbpOffset - 8;
    if Slot >= LEAF_FIRST_STACK_SLOT then
      Exit(False);
    if Slot < 8 then begin
      MarkUnavailable(V, 'not in memory: the routine has no frame');
      Exit;
    end;
    var Store: TLeafHomeStore;
    if not FindLeafStore(Slot, Store) then begin
      MarkUnavailable(V, 'kept in a register: the routine does not store it');
      Exit;
    end;
    if (FramePC = 0) or (FramePC >= Store.NextVA) then
      Exit(False);
    if not TakeFromRegister(V, Store) then
      MarkUnavailable(V, Format('in %s: not stored yet', [RegisterName(Store)]));
  end;

var
  Locals: TArray<TLocalSymbol>;
  Widths: TArray<UInt64>;     // parallel to Result: each kept local's scope width
  RoutineCode: TBytes;        // read when the first parameter needs it

  function RoutineBytes: TBytes;
  const
    MAX_ROUTINE_BYTES = 4096;
  begin
    if RoutineCode = nil then begin
      SetLength(RoutineCode, MAX_ROUTINE_BYTES);
      SetLength(RoutineCode, Integer(ReadCodeMemoryAt(FuncEntryVA, @RoutineCode[0], MAX_ROUTINE_BYTES)));
    end;
    Result := RoutineCode;
  end;

  function HasManagementOperators(const TypeName: string): Boolean;
  begin
    var Members: TArray<TClassMember>;
    if FDebugInfo.GetClassMembers(TypeName, Members) then
      for var M in Members do
        if (M.Kind = cmkMethod) and MatchText(M.Name, ['&op_Initialize', '&op_Finalize', '&op_Assign']) then
          Exit(True);
    Result := False;
  end;

  // The .rsm types the slot of `const R: TRec` as TRec whether the compiler
  // passed the record or its address, as TD32 does, and says nothing about it.
  // The compiler's own rule settles it (ParameterPassing.pas).
  procedure StateRecordPassing(var Sym: TLocalSymbol; FrameOffset: Integer);
  begin
    if (Sym.SlotContent <> spUnstated) or (Sym.DeclaredPassing = dpByReference) or (Sym.TypeHint = '') or
       not (TTypeKind(FDebugInfo.LookupTypeKind(Sym.TypeHint)) in [tkRecord, tkMRecord]) then
      Exit;
    var Size: Integer;
    if not FDebugInfo.GetTypeSize(Sym.TypeHint, Size) or (Size <= 0) then begin
      if Sym.RbpOffset > 0 then
        Sym.SlotContent := spUndecided;
      Exit;
    end;
    var Symbol := Default(TPassedSymbol);
    Symbol.Shape         := psRecord;
    Symbol.Size          := Size;
    Symbol.CustomManaged := HasManagementOperators(Sym.TypeHint);
    if TargetLayout.Is64Bit then begin
      Symbol.Offset   := Sym.RbpOffset;
      Sym.SlotContent := SlotContentX64(Symbol);
      Exit;
    end;
    Symbol.Offset := FrameOffset;
    if (Sym.ParamStatus = spsParameter) or (Sym.DeclaredForm <> dfUnstated) then
      Symbol.Status := spsParameter;
    var StoredAt: Integer;
    Sym.SlotContent := SlotContentX86(Symbol, RoutineBytes, StoredAt);
    // A const record that is not a value by its size alone is a pointer in every
    // convention: the routine has no copy of it.
    if (Sym.DeclaredForm = dfConst) and (Symbol.CustomManaged or (Size > TargetLayout.PointerSize)) then
      Sym.SlotContent := spPointer;
    // One by value on the stack is there itself.
    if (Sym.DeclaredForm = dfValue) and (FrameOffset > 0) and not Symbol.CustomManaged then
      Sym.SlotContent := spValue;
    if StoredAt > 0 then
      Sym.SlotStoredRva := VAToRva(FuncEntryVA) + UInt64(StoredAt);
  end;

begin
  SetLength(Result, 0);
  RoutineCode := nil;
  var FuncRva := VAToRva(FuncEntryVA);
  if not FDebugInfo.GetLocalsForFunctionByRva(FuncRva, FuncName, Locals) then
    Exit;
  // Decode RSM-encoded RBP offsets:
  //   actual_rbp_offset = SAR(encoded, 1) + base
  // where base depends on whether the symbol lives below RBP (locals) or
  // above (parameters in shadow space):
  //   locals  (encoded negative)  -> base = floor(N / 16) * 16
  //   params  (encoded positive)  -> base = N + ExtraPushBytes
  // N is the `sub rsp, N` operand; ExtraPushBytes is the total of extra
  // `push r64` instructions between `push rbp` and `sub rsp`.
  // The "round N down to a multiple of 16" rule for locals reflects the
  // 8-byte alignment padding Delphi inserts at the top of the locals area
  // when (1 + ExtraPushCount) is even (i.e. N mod 16 = 8). For odd push
  // counts the locals area is already 16-aligned and the base is just N.
  // Empirically validated on procs with EP = 0 / 8 / 16. The earlier
  // "N - ExtraPushBytes" formula only worked by coincidence when EP = 8;
  // procs with EP >= 16 (e.g. RunVariantTests once the test target grew
  // a third saved register) read locals 16 bytes too low and surfaced
  // Variants as `<nil VarArray>`.
  var ExtraPushBytes: UInt32;
  var PrologRecognised: Boolean;
  var SubRspN := ReadPrologInfo(FuncEntryVA, ExtraPushBytes, PrologRecognised);
  // Every local address below is anchored on the frame size. If the prologue
  // was not understood, reporting locals would mean reporting whatever happens
  // to sit at the guessed offsets -- report none instead.
  if not PrologRecognised then
    Exit(nil);
  var LocalsBase := LocalsOffsetBase(SubRspN, ExtraPushBytes);
  var ParamsBase := ParamsOffsetBase(SubRspN, ExtraPushBytes);
  // A leaf has no frame: its parameters are where SettledByLeafRule says.
  var IsLeaf := RoutineIsLeaf(FuncEntryVA);
  // Without a frame pointer FrameRBP is the stack pointer minus the eight bytes
  // of the `push rbp` the PARAMETERS are recorded with
  // (AdjustFrameBasesForLocals). What lies below the frame counts from the stack
  // pointer itself.
  if TargetLayout.Is64Bit and not IsLeaf and RoutineHasNoFramePointer(FuncEntryVA) then
    Inc(LocalsBase, 8);
  LeafStores := nil;
  FramePC    := 0;
  if IsLeaf then begin
    var Code: TBytes;
    SetLength(Code, 32);
    SetLength(Code, Integer(ReadCodeMemoryAt(FuncEntryVA, @Code[0], Length(Code))));
    LeafStores := DecodeLeafHomeStores(FuncEntryVA, Code);
    if FramePcRva <> 0 then
      FramePC := RvaToVA(FramePcRva);
  end;
  for var Recorded in Locals do begin
    var Sym := Recorded;
    // Lexical-block scoping: a block-local (BlockEndRva<>0) is live only when
    // the frame PC is inside its [start,end) range. This hides not-yet-declared
    // / out-of-scope inline vars and disambiguates same-named inline vars in
    // sibling blocks. FramePcRva=0 disables filtering (callers without a PC,
    // e.g. enclosing-proc frames in the nesting climb).
    if (FramePcRva <> 0) and (Sym.BlockEndRva <> 0) and
       not ((FramePcRva >= Sym.BlockStartRva) and (FramePcRva < Sym.BlockEndRva)) then
      Continue;
    var V: TLocalValue;
    V.Unavailable := '';
    V.SlotAddress := 0;
    V.Name       := NamePrefix + Sym.Name;
    V.TypeHint    := Sym.TypeHint;
    V.TypeKind    := Sym.TypeKind;
    V.PointeeKind := Sym.PointeeKind;
    V.ParamStatus := Sym.ParamStatus;
    V.Kind        := Sym.Kind;
    V.RawValue   := 0;
    V.ValueValid := False;
    V.RegId      := Sym.RegId;
    // A Variant passed by reference is still tagged lkLocal by RSM / TD32 --
    // promote it here so that it is followed. TD32 states what the slot holds. Without
    // it the Win64 ABI decides: every Variant parameter (positive offset) is
    // passed by reference, a 24-byte TVarData not fitting a register, and
    // in-body Variant locals are inline.
    if (Sym.Kind = lkLocal) and IsVariantType(Sym.TypeHint) and
       ((Sym.SlotContent = spPointer) or ((Sym.SlotContent = spUnstated) and (Sym.RbpOffset >= 0))) then
      V.Kind := lkVarParam;
    // TD32 emits `out`/`var` parameters as `^Primitive` (pointer to the
    // caller's slot), and a pointer or an open array passed by value alike.
    // Where nothing states which one it is (a nested routine has no mangled
    // name), a pointer to a primitive is taken for the first.
    if (Sym.Kind = lkLocal) and (Sym.RbpOffset >= 0) and
       (Sym.DeclaredPassing = dpUnstated) and (TTypeKind(Sym.TypeKind) <> tkDynArray) and
       (Length(Sym.TypeHint) >= 2) and (Sym.TypeHint[1] = '^') then begin
      var Tail := Copy(Sym.TypeHint, 2, MaxInt);
      if SameText(Tail, 'Integer')  or SameText(Tail, 'Cardinal') or
         SameText(Tail, 'LongInt')  or SameText(Tail, 'LongWord') or
         SameText(Tail, 'Int32')    or SameText(Tail, 'UInt32')   or
         SameText(Tail, 'SmallInt') or SameText(Tail, 'Word')     or
         SameText(Tail, 'Int16')    or SameText(Tail, 'UInt16')   or
         SameText(Tail, 'Byte')     or SameText(Tail, 'ShortInt') or
         SameText(Tail, 'Int64')    or SameText(Tail, 'UInt64')   or
         SameText(Tail, 'Single')   or SameText(Tail, 'Double')   or SameText(Tail, 'Variant')  or
         SameText(Tail, 'Boolean')  or SameText(Tail, 'Char')     or
         SameText(Tail, 'AnsiChar') or SameText(Tail, 'WideChar') then
        V.Kind := lkVarParam;
    end;
    // Register-allocated locals: the variable lives in a CPU register at
    // this program point, not at an RBP offset. Resolve the value from
    // the current thread's register snapshot. Borland Athens 36 emits
    // Microsoft CV register codes ($11..$18 for the 32-bit subregs,
    // $148..$157 for the 64-bit Win64 register file). Codes outside
    // those ranges are surfaced with Address=0 and ValueValid=False so
    // the formatter prints `<register $%x>` rather than a wrong value.
    if Sym.RegId > 0 then begin
      V.RbpOffset := 0;
      V.Address   := 0;
      var Regs := GetRegisters;
      if Regs.Valid then begin
        var Full: UInt64 := 0;
        var Hit := True;
        case Sym.RegId of
          // Win64 CV register codes ($148..$157 for RAX..R15)
          $148: Full := Regs.Rax;
          $149: Full := Regs.Rcx;
          $14A: Full := Regs.Rdx;
          $14B: Full := Regs.Rbx;
          $14C: Full := Regs.Rsp;
          $14D: Full := Regs.Rbp;
          $14E: Full := Regs.Rsi;
          $14F: Full := Regs.Rdi;
          $150: Full := Regs.R8;
          $151: Full := Regs.R9;
          $152: Full := Regs.R10;
          $153: Full := Regs.R11;
          $154: Full := Regs.R12;
          $155: Full := Regs.R13;
          $156: Full := Regs.R14;
          $157: Full := Regs.R15;
          // 32-bit subregs ($11..$18)
          $11: Full := Regs.Rax and $FFFFFFFF;
          $12: Full := Regs.Rcx and $FFFFFFFF;
          $13: Full := Regs.Rdx and $FFFFFFFF;
          $14: Full := Regs.Rbx and $FFFFFFFF;
          $15: Full := Regs.Rsp and $FFFFFFFF;
          $16: Full := Regs.Rbp and $FFFFFFFF;
          $17: Full := Regs.Rsi and $FFFFFFFF;
          $18: Full := Regs.Rdi and $FFFFFFFF;
        else
          Hit := False;
        end;
        if Hit then begin
          V.RawValue   := Full;
          V.ValueValid := True;
        end;
      end;
      if V.Kind = lkVarParam then begin
        V.Kind := lkLocal;
        MarkUnavailable(V, 'passed by reference, in a register');
      end;
      Result := Result + [V];
      Continue;
    end;
    // Sym.RbpOffset arrives already SAR-decoded by the RSM reader (see
    // Rsm_ReadSignedVle). It is the signed displacement RELATIVE TO a per-direction
    // base: locals (negative displacements) anchor to N - ExtraPushBytes;
    // parameters (positive displacements, addressed in the caller's shadow
    // space above the prologue saves) anchor to N + ExtraPushBytes.
    // TD32 (and TYPEREF_MARKER_MAIN RSM locals) bypass that encoding entirely:
    // the BPREL32 ($0200) offset is already the literal RBP-relative
    // displacement, so the per-direction base must NOT be added or every
    // local lands at the wrong address (observed inside class-method
    // nested procs in SampleApp -- e.g. Integer 1 surfacing as -116 because
    // SubRspN was being folded into a slot that did not need it).
    if Sym.UseDirectOffset then
      V.RbpOffset := Sym.RbpOffset
    else if Sym.RbpOffset >= 0 then
      V.RbpOffset := Sym.RbpOffset + ParamsBase
    else
      V.RbpOffset := Sym.RbpOffset + LocalsBase;
    // Add a signed offset to an unsigned base without tripping {$Q+}.
    // UInt64(Int64(negative)) raises EIntOverflow because the negative
    // value cannot be represented as a UInt64. Branch on the sign instead.
    if V.RbpOffset >= 0 then
      V.Address := FrameRBP + UInt64(V.RbpOffset)
    else
      V.Address := FrameRBP - UInt64(-V.RbpOffset);
    DapLog(Format('  CL "%s/%s" SymOff=%d N=%d EP=%d ParamsBase=%d LocalsBase=%d decoded=%d FrameRBP=$%x addr=$%x TypeId=$%x TypeHint="%s"',
      [FuncName, Sym.Name, Sym.RbpOffset, SubRspN, ExtraPushBytes, ParamsBase, LocalsBase, V.RbpOffset, FrameRBP, V.Address, Sym.TypeId, Sym.TypeHint]));
    // Size-aware read: narrow types (Integer = 4, Byte = 1, ...) leave the
    // upper bytes of V.RawValue at zero so the formatter doesn't fold
    // stack garbage into Int64-cast displays of declared 4-byte values.
    V.RawValue := 0;
    // A slot that holds a pointer is read as one, at the width of one.
    StateRecordPassing(Sym, V.RbpOffset);
    var SlotAddress := V.Address;
    var Follow      := (Sym.SlotContent = spPointer) or (V.Kind = lkVarParam);
    var SlotType    := V.TypeHint;
    if Follow then begin
      SlotType := 'Pointer';
      V.Kind   := lkVarParam;
      if Sym.SlotContent <> spPointer then
        TakeTheTypeOfTheVariable(V);
    end;
    var Settled := True;
    if Sym.SlotContent = spUndecided then
      MarkUnavailable(V, 'the debug information does not say whether it was passed by value or by reference')
    else if (Sym.SlotStoredRva <> 0) and (FramePcRva <> 0) and (FramePcRva < Sym.SlotStoredRva) then
      MarkUnavailable(V, 'in a register: not stored yet')
    else
      Settled := IsLeaf and SettledByLeafRule(V);
    if (not Settled) and ReadValueSlotRaw(
         function(A: UInt64; Dest: Pointer; Size: Integer): Boolean
         begin
           Result := ReadProcessMemoryAt(A, Dest, Size);
         end,
         V.Address, SlotType, TargetLayout.PointerSize, V.RawValue) then begin
      V.ValueValid := True;
    end;
    if Follow then
      FollowToTheValue(V, SlotAddress);
    // Innermost-wins dedup: with nested blocks both containing the PC, a
    // same-named inner declaration shadows the outer one. Keep the narrower
    // scope. (Sibling blocks are already disjoint, so only one survives the
    // PC filter above -- this only matters for true nesting.)
    var W := BlockWidth(Sym);
    var Replaced := False;
    for var K := 0 to High(Result) do
      if SameText(Result[K].Name, V.Name) then begin
        if W < Widths[K] then begin
          Result[K] := V;
          Widths[K] := W;
        end;
        Replaced := True;
        Break;
      end;
    if not Replaced then begin
      Result := Result + [V];
      Widths := Widths + [W];
    end;
  end;

  // Two distinct stack locals in ONE frame cannot share an address. When they
  // do, the location data is not real and every one of them reads the same
  // bytes -- so the values are not merely imprecise, they are fabricated.
  //
  // Measured on a 505 MB single-exe: stopped in the program's MAIN BLOCK, TD32
  // had no entry for it and RSM's by-name lookup returned 23 locals belonging
  // to an unrelated JSON/RTTI routine, 22 of them with neither a frame offset
  // nor a register. All 22 rendered the saved frame pointer as their value,
  // with plausible names and types and nothing marking them wrong.
  //
  // Colliding entries are dropped rather than the whole set: an entry with a
  // unique address may well be genuine (the 23rd, at offset -4, was). Which
  // member of a colliding group is the real one is not knowable, so none is
  // kept. Register-allocated locals are exempt -- their value is not on the
  // frame, so sharing offset 0 says nothing about them.
  var Dropped := 0;
  var Kept := DropAddressCollisions(Result, Dropped);
  if Dropped > 0 then begin
    DapLog(Format('CollectLocalsForFrame("%s"): dropped %d of %d local(s) sharing ' +
      'a frame address -- the debug info gave them no distinct location',
      [FuncName, Dropped, Length(Result)]));
    Result := Kept;
  end;
end;

function TWinDebugger.TryGetExceptHandlerBlockAt(PC: UInt64;
  out Blk: TExcHandlerBlock): Boolean;
const
  UNW_FLAG_EHANDLER  = $01;
  UNW_FLAG_UHANDLER  = $02;
  UNW_FLAG_CHAININFO = $04;
  MAX_CHAIN_DEPTH    = 4;
  MAX_SCOPE_ENTRIES  = 256;
  MAX_CLAUSES        = 64;
type
  // One { Begin, End, Handler, Target } row of Delphi's MSVC-shaped scope
  // table, kept as read so the block search below can consult all of them.
  TScopeRow = record
    BeginRva, EndRva, Handler, Target: UInt32;
  end;
  // A block address the table names, before it is known whether PC is in it.
  TCandidate = record
    Kind:        TExcHandlerBlockKind;
    StartRva:    UInt32;
    ClassVmtRva: UInt32;
  end;
var
  ModBase:    UInt64;
  Rows:       TArray<TScopeRow>;
  Candidates: TArray<TCandidate>;

  function ReadU32At(VA: UInt64; out Value: UInt32): Boolean;
  begin
    Value  := 0;
    Result := ReadProcessMemoryAt(VA, @Value, SizeOf(Value));
  end;

  procedure AddCandidate(Kind: TExcHandlerBlockKind; StartRva, ClassVmtRva: UInt32);
  begin
    if StartRva = 0 then Exit;
    for var Existing in Candidates do
      if Existing.StartRva = StartRva then Exit;
    var C: TCandidate;
    C.Kind        := Kind;
    C.StartRva    := StartRva;
    C.ClassVmtRva := ClassVmtRva;
    Candidates := Candidates + [C];
  end;

  // DWORD Count; Count x { DWORD ClassVmtRva; DWORD BlockRva } -- one entry per
  // `on <Class> do` clause of a single `except`.
  procedure LoadClauseTable(TableRva: UInt32);
  begin
    var Count: UInt32;
    if not ReadU32At(ModBase + TableRva, Count) then Exit;
    if (Count = 0) or (Count > MAX_CLAUSES) then Exit;
    for var I := 0 to Integer(Count) - 1 do begin
      var Pair: array[0..1] of UInt32;
      if not ReadProcessMemoryAt(ModBase + TableRva + 4 + UInt64(I) * 8,
               @Pair[0], SizeOf(Pair)) then Exit;
      AddCandidate(ehbOnClause, Pair[1], Pair[0]);
    end;
  end;

  function LoadScopeTable(TableRva, FuncBeginRva, FuncEndRva: UInt32): Boolean;
  begin
    Result := False;
    var Count: UInt32;
    if not ReadU32At(ModBase + TableRva, Count) then Exit;
    if (Count = 0) or (Count > MAX_SCOPE_ENTRIES) then Exit;
    for var I := 0 to Integer(Count) - 1 do begin
      var E: array[0..3] of UInt32;
      if not ReadProcessMemoryAt(ModBase + TableRva + 4 + UInt64(I) * 16,
               @E[0], SizeOf(E)) then Exit;
      // The same shape check PlanExceptionStep applies: a protected range that
      // is not inside the routine means this is not the table it looks like,
      // and decoding on would produce confident nonsense.
      if (E[0] >= E[1]) or (E[0] < FuncBeginRva) or (E[1] > FuncEndRva) then Exit;
      var Row: TScopeRow;
      Row.BeginRva := E[0];
      Row.EndRva   := E[1];
      Row.Handler  := E[2];
      Row.Target   := E[3];
      Rows := Rows + [Row];
      if E[2] = 0 then
        Continue                                 // try .. finally: not a handler
      else if E[2] <= 2 then
        AddCandidate(ehbBareExcept, E[3], 0)     // Handler is a flag, Target the block
      else begin
        LoadClauseTable(E[2]);
        // Some entries carry BOTH a clause table and a Target block.
        if E[3] <> 0 then
          AddCandidate(ehbBareExcept, E[3], 0);
      end;
    end;
    Result := True;
  end;

  function LoadFromUnwindInfo(UnwindRva, FuncBeginRva, FuncEndRva: UInt32;
    Depth: Integer): Boolean;
  begin
    Result := False;
    if Depth > MAX_CHAIN_DEPTH then Exit;
    var Hdr: array[0..3] of Byte;
    if not ReadProcessMemoryAt(ModBase + UnwindRva, @Hdr[0], SizeOf(Hdr)) then Exit;
    var Version := Hdr[0] and 7;
    if (Version <> 1) and (Version <> 2) then Exit;
    var Flags   := Hdr[0] shr 3;
    // The UNWIND_CODE array is padded to an EVEN number of 2-byte slots.
    var Slots   := (Integer(Hdr[2]) + 1) and not 1;
    var TailRva := UnwindRva + 4 + UInt32(Slots) * 2;

    if (Flags and (UNW_FLAG_EHANDLER or UNW_FLAG_UHANDLER)) <> 0 then begin
      var HandlerRva: UInt32;
      if not ReadU32At(ModBase + TailRva, HandlerRva) then Exit;
      // Under MSVC's __C_specific_handler the same field is a FILTER function,
      // not a Delphi scope table, and every ntdll / kernelbase frame is one.
      var HandlerName := '';
      if FDebugInfo <> nil then
        FDebugInfo.RvaToFunctionName(VAToRva(ModBase + HandlerRva), HandlerName);
      if not ContainsText(HandlerName, 'DelphiExceptionHandler') then Exit;
      Exit(LoadScopeTable(TailRva + 4, FuncBeginRva, FuncEndRva));
    end;

    if (Flags and UNW_FLAG_CHAININFO) <> 0 then begin
      var Chained: TRuntimeFunctionEntry;
      if not ReadProcessMemoryAt(ModBase + TailRva, @Chained, SizeOf(Chained)) then Exit;
      Exit(LoadFromUnwindInfo(Chained.UnwindInfoAddress,
        Chained.BeginAddress, Chained.EndAddress, Depth + 1));
    end;
    // No handler and no chain: this routine has no except block at all.
  end;

  // dcc wraps every handler BODY in a compiler-generated try .. finally -- it is
  // what calls System.@DoneExcept -- so the block's extent is the narrowest
  // protected range covering the byte AFTER the block starts. Measured on
  // Debugme's main block: the `on E:` block at $2FCCE is covered by
  // [$2FCCE, $2FD6F) and the bare block at $2FD90 by [$2FD91, $2FDF7).
  //
  // Taking the byte after the start is what makes the bare form work: its block
  // address is the PREVIOUS entry's exclusive End, so the block address itself
  // is not inside the wrapping range.
  function NarrowestRangeCovering(Rva: UInt32; out EndRva: UInt32): Boolean;
  begin
    Result := False;
    EndRva := 0;
    var BestWidth: UInt32 := 0;
    for var Row in Rows do begin
      if (Rva < Row.BeginRva) or (Rva >= Row.EndRva) then Continue;
      var Width := Row.EndRva - Row.BeginRva;
      if (not Result) or (Width < BestWidth) then begin
        Result    := True;
        BestWidth := Width;
        EndRva    := Row.EndRva;
      end;
    end;
  end;

begin
  Blk    := Default(TExcHandlerBlock);
  Result := False;
  if (PC = 0) or (FProcess = 0) then Exit;
  EnsureSymInitialized;
  var RF: PRuntimeFunctionEntry := SymFunctionTableAccess64(FProcess, PC);
  if RF = nil then Exit;
  ModBase := SymGetModuleBase64(FProcess, PC);
  if ModBase = 0 then Exit;
  Rows       := nil;
  Candidates := nil;
  if not LoadFromUnwindInfo(RF.UnwindInfoAddress, RF.BeginAddress,
           RF.EndAddress, 0) then Exit;

  var PcRva := UInt32(PC - ModBase);
  var BestWidth: UInt32 := 0;
  for var Cand in Candidates do begin
    if PcRva < Cand.StartRva then Continue;
    var EndRva: UInt32;
    // No wrapping range means the block's end is not derivable. Decline rather
    // than stretch it to the end of the routine: a handler alias that lingers
    // past its own block is exactly the confidently-wrong answer this exists
    // to avoid.
    if not NarrowestRangeCovering(Cand.StartRva + 1, EndRva) then Continue;
    if PcRva >= EndRva then Continue;
    var Width := EndRva - Cand.StartRva;
    if Result and (Width >= BestWidth) then Continue;   // keep the innermost
    Result    := True;
    BestWidth := Width;
    Blk.Kind    := Cand.Kind;
    Blk.StartVA := ModBase + Cand.StartRva;
    Blk.EndVA   := ModBase + EndRva;
    if Cand.ClassVmtRva <> 0 then
      Blk.ClassVmtVA := ModBase + Cand.ClassVmtRva
    else
      Blk.ClassVmtVA := 0;
  end;
end;

function TWinDebugger.TryGetHandlerAliasLocal(PC: UInt64;
  out LV: TLocalValue): Boolean;
const
  // `mov [rip+disp32], rax` -- the alias lives in a module-level static, which
  // is what dcc emits for a handler in the program main block. Measured on
  // Debugme.dpr:102 -> `48 89 05 F3 52 01 00`, storing into the LDATA32 `E`.
  // A `48 89 45 xx` / `48 89 85 xx xx xx xx` (`mov [rbp+disp], rax`) says the
  // alias is an ordinary stack local, which every symbol reader already lists,
  // so there is nothing to synthesise for it.
  MOV_RIPREL_RAX: array[0..2] of Byte = ($48, $89, $05);
  MOV_RIPREL_LEN = 7;
begin
  LV     := Default(TLocalValue);
  Result := False;
  if FDebugInfo = nil then Exit;
  var Blk: TExcHandlerBlock;
  if not TryGetExceptHandlerBlockAt(PC, Blk) then Exit;
  if Blk.Kind <> ehbOnClause then Exit;

  var Code: array[0 .. MOV_RIPREL_LEN - 1] of Byte;
  // Read as CODE: the block starts a source line, so its first byte is where a
  // breakpoint or a probe sits.
  if not ReadCodeExact(Blk.StartVA, @Code[0], SizeOf(Code)) then Exit;
  for var I := Low(MOV_RIPREL_RAX) to High(MOV_RIPREL_RAX) do
    if Code[I] <> MOV_RIPREL_RAX[I] then Exit;
  // Until that store has retired the slot still holds whatever the previous
  // handler left in it. Standing on the `on` line itself is therefore outside
  // the alias's real lifetime, not merely early in it.
  if PC < Blk.StartVA + MOV_RIPREL_LEN then Exit;

  var Disp   := PInteger(@Code[3])^;
  var SlotVA := UInt64(Int64(Blk.StartVA) + MOV_RIPREL_LEN + Disp);
  var Sym: TGlobalSymbol;
  if not FDebugInfo.TryGetGlobalAtRva(VAToRva(SlotVA), Sym) then Exit;
  if Sym.Name = '' then Exit;

  LV.Name        := Sym.Name;
  LV.TypeHint    := Sym.TypeHint;
  LV.Address     := SlotVA;
  LV.Kind        := lkLocal;
  LV.ParamStatus := spsLocal;
  LV.RawValue    := 0;
  if ReadProcessMemoryAt(SlotVA, @LV.RawValue, TargetLayout.PointerSize) then
    LV.ValueValid := True;
  DapLog(Format('exception alias "%s" (%s) at $%x, live for the `on` block $%x..$%x',
    [LV.Name, LV.TypeHint, SlotVA, Blk.StartVA, Blk.EndVA]));
  Result := True;
end;

function TWinDebugger.GetLocalValuesForFrame(FrameRBP, FuncEntryVA: UInt64;
  const FuncName: string; FramePcRva: UInt64): TArray<TLocalValue>;

  // True when Name is already among the locals collected for this frame.
  function AlreadyListed(const Values: TArray<TLocalValue>;
    const Name: string): Boolean;
  begin
    for var V in Values do
      if SameText(V.Name, Name) then Exit(True);
    Result := False;
  end;

begin
  SetLength(Result, 0);
  if (FrameRBP = 0) or (FuncEntryVA = 0) or (FuncName = '') then
    Exit;
  var FuncRva := VAToRva(FuncEntryVA);
  // Only the immediate frame is scope-filtered (FramePcRva is its PC). The
  // enclosing-proc frames in the nesting climb below pass 0 (no PC known),
  // so their locals are not block-filtered.
  Result := CollectLocalsForFrame(FrameRBP, FuncEntryVA, FuncName, '', FramePcRva);

  // Walk the lexical-scope chain up to all enclosing procedures. Each
  // nested level's hidden parent-frame pointer is at the standard RCX
  // home slot (RBP + frame_size + 0x10). Keep climbing until we run out
  // of enclosing procedures or hit the safety cap. Locals from each
  // parent are surfaced with a "<parent>." prefix.
  const MAX_NEST_DEPTH = 32;
  var CurName     := FuncName;
  var CurRBP      := FrameRBP;
  var CurEntry    := FuncEntryVA;
  var CurInnerRva := FuncRva;
  for var Depth := 1 to MAX_NEST_DEPTH do begin
    // Prefer RVA-keyed lookup -- name-keyed FInnerToParent collides when
    // two units each declare a nested proc with the same short name
    // (SampleApp: multiple CreateNodes across units).
    var ParentName: string;
    if not FDebugInfo.GetEnclosingProcedureByRva(CurInnerRva, ParentName) then
      if not FDebugInfo.GetEnclosingProcedure(CurName, ParentName) then
        Break;
    // Resolve the parent's body RVA. Prefer the RVA-keyed map (unique,
    // same-unit) over a name round-trip -- NameToRva on a bare parent
    // leaf (e.g. `Mid`) collides when two units each have one.
    //
    // Resolved BEFORE the frame pointer, because the fallback below needs to
    // know which routine it is looking for.
    var ParentRva: UInt64;
    if not FDebugInfo.GetEnclosingProcedureRvaByRva(CurInnerRva, ParentRva) then
      if not FDebugInfo.NameToRva(ParentName, ParentRva) then
        Break;
    var ParentEntry := RvaToVA(ParentRva);

    var ChildExtraPushes: UInt32;
    var ChildRecognised:  Boolean;
    var ChildFrameSize   := ReadPrologInfo(CurEntry, ChildExtraPushes, ChildRecognised);
    // Walking to the parent frame from an unrecognised prologue would follow a
    // pointer read from an arbitrary stack slot. Ask for the static link only
    // when the prologue was understood.
    var ParentRBP: UInt64 := 0;
    if ChildRecognised then
      ParentRBP := ReadParentFramePointer(CurRBP, ChildFrameSize, ChildExtraPushes);
    // No static link available -- which is the normal case on x86, where the
    // Win64 home-slot formula does not apply and the 32-bit override declines
    // rather than reading an arbitrary slot. The parent's frame is still on the
    // stack whenever the nested routine was entered from it, so LOOK for it
    // instead of computing an address: the nearest frame above the child whose
    // function entry is the parent's. That needs no ABI knowledge, is the same
    // answer on both bitnesses, and finds nothing (so the climb simply stops)
    // when the parent is genuinely not on the stack.
    if ParentRBP = 0 then
      ParentRBP := FindParentFrameOnStack(ParentEntry, CurRBP);
    if ParentRBP = 0 then
      Break;
    Result := Result + CollectLocalsForFrame(
      ParentRBP, ParentEntry, ParentName, ParentName + '.', {FramePcRva=}0);
    CurName     := ParentName;
    CurRBP      := ParentRBP;
    CurEntry    := ParentEntry;
    CurInnerRva := ParentRva;
  end;

  // Only the immediate frame carries a PC, and the alias means nothing outside
  // the block that PC is standing in -- an enclosing frame is somewhere else.
  if FramePcRva <> 0 then begin
    var Alias: TLocalValue;
    if TryGetHandlerAliasLocal(RvaToVA(FramePcRva), Alias) and
       not AlreadyListed(Result, Alias.Name) then
      Result := Result + [Alias];
  end;
end;

function TWinDebugger.GetLocalValues: TArray<TLocalValue>;
begin
  Result := GetTypedLocalValues;
  if TDebugInfoSet.TypesWithheldForTests = twNothing then
    Exit;
  for var I := 0 to High(Result) do begin
    Result[I].TypeHint := '';
    Result[I].TypeKind := 0;
  end;
end;

function TWinDebugger.GetTypedLocalValues: TArray<TLocalValue>;
var
  Ctx:    TContext;
  TH:     THandle;
  FuncNm: string;
begin
  SetLength(Result, 0);
  // An explicitly-selected (non-top) call-stack frame wins: the DAP
  // client set it via scopes/evaluate on a frameId other than 0.
  if (FActiveFrameRBP <> 0) and (FActiveFrameEntryVA <> 0) then
    Exit(GetLocalValuesForFrame(FActiveFrameRBP, FActiveFrameEntryVA, FActiveFrameName,
      VAToRva(FActiveFramePC)));

  TH := ThreadHandle(FStoppedTid);
  if TH = 0 then
    Exit;

  Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_FULL;
  if not GetThreadContext(TH, Ctx) then
    Exit;

  var Rva := VAToRva(Ctx.Rip);
  if not FDebugInfo.RvaToFunctionName(Rva, FuncNm) then
    Exit;

  var FuncRva: UInt64 := 0;
  FDebugInfo.RvaToFunctionStart(Rva, FuncRva);
  // Rva is the stopped PC -> drives lexical-block scope filtering of locals.
  // The frame base is rbp unless the frame has none of its own (a routine
  // without a frame pointer, a funclet): TopFrameLocalsBase.
  Result := GetLocalValuesForFrame(TopFrameLocalsBase(Ctx), RvaToVA(FuncRva), FuncNm, Rva);
end;

procedure TWinDebugger.SetActiveFrame(FrameRBP, FuncEntryVA: UInt64;
  const FuncName: string; FramePC: UInt64);
begin
  FActiveFrameRBP     := FrameRBP;
  FActiveFrameEntryVA := FuncEntryVA;
  FActiveFrameName    := FuncName;
  FActiveFramePC      := FramePC;
end;

procedure TWinDebugger.ClearActiveFrame;
begin
  FActiveFrameRBP     := 0;
  FActiveFrameEntryVA := 0;
  FActiveFrameName    := '';
  FActiveFramePC      := 0;
end;

function TWinDebugger.LocalsFrame(out FrameRBP, FuncEntryVA, PC: UInt64): Boolean;
begin
  FrameRBP    := FActiveFrameRBP;
  FuncEntryVA := FActiveFrameEntryVA;
  PC          := FActiveFramePC;
  // An explicitly-selected (non-top) frame wins, matching GetLocalValues.
  if (FrameRBP <> 0) and (FuncEntryVA <> 0) then
    Exit(True);
  Result := False;
  var TH := ThreadHandle(FStoppedTid);
  if TH = 0 then
    Exit;
  var Ctx := Default(TContext);
  Ctx.ContextFlags := CONTEXT_FULL;
  if not GetThreadContext(TH, Ctx) then
    Exit;
  var FuncRva: UInt64 := 0;
  FDebugInfo.RvaToFunctionStart(VAToRva(Ctx.Rip), FuncRva);
  FrameRBP    := TopFrameLocalsBase(Ctx);
  FuncEntryVA := RvaToVA(FuncRva);
  PC          := Ctx.Rip;
  Result      := True;
end;

function TWinDebugger.CurrentFrameParamHomeAddr(ParamIndex: Integer): UInt64;

  // Home-slot address of ABI param ParamIndex for a frame with the given RBP +
  // entry VA. The RCX home slot (param 0) is at RBP + N + extraPushBytes + 16
  // (same anchor ReadParentFramePointer uses); each later param home slot is 8
  // bytes higher (the Win64 shadow / stack-arg area is positional).
  function ParamAddr(FrameRBP, FuncEntryVA: UInt64): UInt64;
  begin
    if (FrameRBP = 0) or (FuncEntryVA = 0) then Exit(0);
    var ExtraPushBytes: UInt32;
    var Recognised: Boolean;
    var SubRspN := ReadPrologInfo(FuncEntryVA, ExtraPushBytes, Recognised);
    // An unrecognised prologue makes every offset below a guess. 0 is this
    // function's documented "unavailable", so refuse instead of returning an
    // address that looks valid and points at an unrelated stack slot.
    if not Recognised then Exit(0);
    Result := FrameRBP + UInt64(SubRspN) + UInt64(ExtraPushBytes) + 16 +
              UInt64(ParamIndex) * 8;
  end;

begin
  Result := 0;
  var FrameRBP, FuncEntryVA, PC: UInt64;
  if LocalsFrame(FrameRBP, FuncEntryVA, PC) then
    Result := ParamAddr(FrameRBP, FuncEntryVA);
end;

function TWinDebugger.StoresParamAtHome(FrameRBP, FuncEntryVA, PC, HomeAddr: UInt64; ParamIndex: Integer): Boolean;
// `mov [rbp+disp], reg` with exactly this parameter's register and slot, ahead of
// everything the routine does (docs/TD32_FORMAT_NOTES.md): six or seven known
// bytes, so finding them settles it.
const
  PREAMBLE_BYTES = 128;
  REX_W: array[0..3] of Byte = ($48, $48, $4C, $4C);       // rcx, rdx, r8, r9
  REG:   array[0..3] of Byte = (1, 2, 0, 1);
  MOV_STORE = $89;
begin
  Result := False;
  if (ParamIndex > High(REG)) or (HomeAddr <= FrameRBP) then
    Exit;
  var Code: TBytes;
  SetLength(Code, PREAMBLE_BYTES);
  SetLength(Code, Integer(ReadCodeMemoryAt(FuncEntryVA, @Code[0], Length(Code))));
  var Displacement := Integer(HomeAddr - FrameRBP);
  var Store: TBytes := [REX_W[ParamIndex], MOV_STORE];
  if Displacement <= High(ShortInt) then
    Store := Store + [$45 or (REG[ParamIndex] shl 3), Byte(Displacement)]
  else
    Store := Store + [$85 or (REG[ParamIndex] shl 3), Byte(Displacement), Byte(Displacement shr 8),
      Byte(Displacement shr 16), Byte(Displacement shr 24)];
  for var At := 0 to Length(Code) - Length(Store) do
    if CompareMem(@Code[At], @Store[0], Length(Store)) then
      Exit((PC = 0) or (PC >= FuncEntryVA + UInt64(At + Length(Store))));
end;

function TWinDebugger.ReadParamAtHomeSlot(ParamIndex: Integer; const Param: TMethodParam;
  out Value: TLocalValue): Boolean;
begin
  Value := Default(TLocalValue);
  Value.TypeHint    := Param.TypeName;
  Value.Kind        := lkLocal;
  Value.ParamStatus := spsParameter;
  Value.Address     := CurrentFrameParamHomeAddr(ParamIndex);
  Result := Value.Address <> 0;
  if not Result then
    Exit;
  var ReadSize := LocalReadSize(Value.TypeHint, TargetLayout.PointerSize);
  if Param.SlotContent in [spPointer, spUndecided] then
    ReadSize := TargetLayout.PointerSize;
  Value.ValueValid := ReadProcessMemoryAt(Value.Address, @Value.RawValue, ReadSize);
  if not (Param.SlotContent in [spPointer, spUndecided]) then
    Exit;
  // By const the routine stores the pointer it was passed. By value it copies
  // the record into a local of its own, uses that, and stores no pointer: what
  // the slot then holds is nobody's.
  var FrameRBP, FuncEntryVA, PC: UInt64;
  if (Param.SlotContent = spPointer) and LocalsFrame(FrameRBP, FuncEntryVA, PC) and
     StoresParamAtHome(FrameRBP, FuncEntryVA, PC, Value.Address, ParamIndex) then
    FollowToTheValue(Value, Value.Address)
  else
    MarkUnavailable(Value, 'the routine keeps it where no debug record says');
end;

end.
