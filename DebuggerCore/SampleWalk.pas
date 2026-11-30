unit SampleWalk;

// Stack walkers for the sampling profiler (docs/PROFILER_COVERAGE_PLAN.md,
// increment 12; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Sampling walkers").
//
// A sample is: suspend a thread, read its registers, copy the top of its stack
// with ONE read, resume it, and turn the copy into return addresses locally.
// Nothing here calls dbghelp or a symbol provider, and nothing here belongs to
// the thread that pumps the debug events: the walkers need a process handle, a
// thread handle and a table of the modules mapped in the target.
//
//   x64  The frame is unwound the way the system does it (RtlVirtualUnwind):
//        from the module's function table (.pdata) and UNWIND_INFO, with the
//        epilogue test on the code at the frame's address, chained unwind
//        information, a frame register, a machine frame, and "no function
//        entry means a leaf". The function table of a module is read once, in
//        one read; unwind information and code are read a page at a time and
//        kept. A warm walk reads nothing from the target.
//
//   x86  There is no unwind information, and the saved-EBP chain alone is not
//        enough: a routine that has not set its frame up yet, has already
//        taken it down, or never has one (System.Move, and every Delphi
//        routine without locals) leaves EBP pointing at an ancestor's frame,
//        and the chain then skips that routine's caller. So a frame is
//        unwound from its CODE: the instructions are followed forward from the
//        frame's address to the routine's `ret`, counting what they do to ESP
//        and EBP on the way. That says where the return address is, how many
//        bytes of arguments the `ret` removes, and what EBP holds after the
//        return -- the three things that give the caller's frame. The answer
//        depends on the code alone, so it is kept per address. What it names
//        is checked before it is believed (the slot must hold the address
//        after a call, in executable code of a module); when the path cannot
//        be followed or the check fails, the frame falls back on its
//        saved-EBP link, validated the same way.
//
// Return addresses come back as raw virtual addresses. Naming them is not part
// of a sample.
//
// Overflow and range checking are off in this unit on purpose: unwinding is
// modular arithmetic on values the target supplies (docs/TRAPS.md: the adapter
// builds with $Q+ $R+, the test runner does not).

{$Q-}
{$R-}
{$POINTERMATH ON}

interface

uses
  System.SysUtils, System.Generics.Collections, Winapi.Windows,
  X86Decode;

const
  /// <summary>Bytes of stack copied per sample unless the sampler is told
  /// otherwise. A thread with more stack in use than this loses the frames
  /// beyond the copy, and the walk says so (sweStackCopyEnd).</summary>
  SAMPLE_DEFAULT_STACK_COPY = 64 * 1024;
  /// <summary>Frames a walk returns at most when the caller's buffer is sized
  /// with this constant.</summary>
  SAMPLE_DEFAULT_MAX_FRAMES = 192;

type
  /// <summary>Reads Size bytes of the target at VA into Buf; False unless all
  /// of them were read. For code it must deliver the PROGRAM's bytes, not a
  /// breakpoint or a code patch written over them.</summary>
  TSampleReadProc = reference to function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;

  /// <summary>Maps a program counter that stands in code the debugger wrote
  /// (the trampoline of a counting probe) to the program's address it stands
  /// for, adding to the stack pointer what that code has pushed. False, and
  /// both unchanged, anywhere else. Called off the pump thread: it must be
  /// thread safe (ICountingPatchTarget.MapPatchedAddress is).</summary>
  TSamplePcMapper = reference to function(var Pc, Sp: UInt64): Boolean;

  /// <summary>x86: maps a return address an x86 walk read from a stack slot
  /// when it is the timing runtime's return thunk
  /// (TSampleModuleTable.ReturnThunk): the program's own return address, which
  /// the runtime saved in the thread's shadow stack (TimingShadow.pas). False,
  /// and ReturnAddress unchanged, when it does not know one. Called under the
  /// table's lock, on the walking thread; it must not call the table and must
  /// not raise.</summary>
  TSampleReturnMapper = reference to function(ThreadId: Cardinal; SlotVA: UInt64;
    var ReturnAddress: UInt64): Boolean;

  /// <summary>One module mapped in the target.</summary>
  TSampleModuleInfo = record
    /// <summary>Address the image is mapped at.</summary>
    Base: UInt64;
    /// <summary>SizeOfImage.</summary>
    Size: UInt64;
    /// <summary>File name, for diagnostics only.</summary>
    Name: string;
  end;

  /// <summary>One thread of the target.</summary>
  TSampleThreadRef = record
    /// <summary>Thread id.</summary>
    ThreadId: Cardinal;
    /// <summary>A handle with THREAD_SUSPEND_RESUME, THREAD_GET_CONTEXT and
    /// THREAD_QUERY_INFORMATION; owned by whoever handed it out.</summary>
    Handle: THandle;
  end;

  /// <summary>What a sampler needs from the engine. TWinDebugger implements
  /// it; callers reach it with Supports. Every method runs on the thread that
  /// pumps the debug events: they read tables that thread owns. The handles
  /// they return can then be used from any thread.</summary>
  IStackSampleTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7314}']
    /// <summary>The process handle, 0 without a live process.</summary>
    function SampleProcessHandle: THandle;
    /// <summary>True for an x64 target, False for a 32-bit (WOW64) one.</summary>
    function SampleTargetIs64Bit: Boolean;
    /// <summary>The modules mapped now, the main image first. On a 32-bit
    /// target the 64-bit system modules are not listed.</summary>
    function SampleModules: TArray<TSampleModuleInfo>;
    /// <summary>The threads known now.</summary>
    function SampleThreads: TArray<TSampleThreadRef>;
    /// <summary>The program's bytes at an address: what the code is without
    /// the breakpoints and code patches the debugger wrote over it.</summary>
    function ReadProgramBytes(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>What a sampler created for this target assigns to its
    /// <c>PcMapper</c>: a thread sampled in the trampoline of a counting probe
    /// is walked from the program's address (CountingPatches.pas). Callable
    /// from any thread.</summary>
    function SamplePcMapper: TSamplePcMapper;
    /// <summary>x86: the address of the timing runtime's return thunk, 0 when
    /// the runtime is not in the program (and always on x64), and what a
    /// sampler created for this target assigns to its table's
    /// <c>ReturnMapper</c>: a frame whose return address the runtime replaced
    /// is walked to the program's caller. The mapper is callable from any
    /// thread.</summary>
    function SampleReturnThunk(out Mapper: TSampleReturnMapper): UInt64;
    /// <summary>The engine's own walk of a thread that is not running (the
    /// process stopped, or the thread suspended by the caller), as raw
    /// addresses. Origins names, frame by frame, the mechanism that produced
    /// it. Bound to the pump thread, never part of a sample. On x64 it is
    /// dbghelp's StackWalk64: the oracle the sampling walker is compared
    /// with. On x86 it is the debugger's stop-time walk, which is built on the
    /// x86 walker of this unit (plus the call-site proof, the fallbacks and
    /// the dbghelp tail): agreeing with it shows that the engine adds and
    /// loses nothing, not that the walker is right.</summary>
    function ReferenceWalk(Thread: THandle; MaxFrames: Integer; out Origins: TArray<string>): TArray<UInt64>;
  end;

  /// <summary>The registers a walk starts from. Gpr is indexed by register
  /// number (0 RAX, 1 RCX, 2 RDX, 3 RBX, 4 RSP, 5 RBP, 6 RSI, 7 RDI, 8..15
  /// R8..R15). An x86 walk reads Pc, Gpr[4] (ESP) and Gpr[5] (EBP) only.</summary>
  TSampleRegisters = record
    /// <summary>Program counter.</summary>
    Pc: UInt64;
    /// <summary>General registers by number.</summary>
    Gpr: array[0..15] of UInt64;
    /// <summary>Stack pointer.</summary>
    function Sp: UInt64; inline;
    /// <summary>Frame pointer register (RBP / EBP).</summary>
    function Fp: UInt64; inline;
  end;

  /// <summary>A copy of the top of a thread's stack.</summary>
  TSampleStack = record
    /// <summary>Address of the first copied byte: the stack pointer.</summary>
    BaseVA: UInt64;
    /// <summary>The copy.</summary>
    Data: PByte;
    /// <summary>Bytes in the copy.</summary>
    Size: NativeUInt;
    /// <summary>The thread's stack base (its highest address, exclusive);
    /// 0 when not known.</summary>
    LimitVA: UInt64;
    /// <summary>The thread whose stack it is; 0 when not known (the table's
    /// ReturnMapper is then never asked).</summary>
    ThreadId: Cardinal;
  end;

  /// <summary>Why a walk ended.</summary>
  TSampleWalkEnd = (
    /// <summary>The call chain ended: a return address of 0 (x64), or a saved
    /// frame pointer or return address of 0 (x86).</summary>
    sweBottom,
    /// <summary>The caller's buffer is full.</summary>
    sweMaxFrames,
    /// <summary>The next frame lies in the thread's stack beyond the copy.</summary>
    sweStackCopyEnd,
    /// <summary>The next frame lies outside the thread's stack.</summary>
    sweStackRange,
    /// <summary>Code outside every known module, twice in a row (x64).</summary>
    sweUnknownCode,
    /// <summary>The unwind information could not be read or made no sense
    /// (x64).</summary>
    sweBadUnwindData,
    /// <summary>A link of the frame chain did not hold up (x86).</summary>
    sweBrokenChain);

  /// <summary>How the caller of the top frame was found (x86).</summary>
  TSampleTopRule = (
    /// <summary>Not an x86 walk.</summary>
    strNone,
    /// <summary>The code path to the routine's `ret` restores EBP from its own
    /// frame: the return address is at [EBP+4].</summary>
    strFrame,
    /// <summary>The code path says the return address is at a fixed distance
    /// from ESP: a routine without a frame, or one that has not set it up
    /// yet or has already taken it down.</summary>
    strEspSlot,
    /// <summary>The code path could not be followed, or what it pointed at is
    /// not a return address: the saved-EBP link was taken as it is.</summary>
    strUnproven);

  /// <summary>How a walk found a frame.</summary>
  TSampleFrameSource = (
    /// <summary>Frame 0: the registers the walk started from.</summary>
    sfsSeed,
    /// <summary>Unwound from its callee: by the unwind information (x64), or
    /// by following the callee's code to its `ret` (x86).</summary>
    sfsUnwound,
    /// <summary>x86: taken from its callee's saved-EBP link.</summary>
    sfsLink);

  /// <summary>One frame of a walk with the registers the walk worked out for
  /// it: what TSampleModuleTable.WalkFrames returns. The stop-time call stack
  /// of a 32-bit target is built from these (TWin32Debugger.WalkRawFrames).</summary>
  TSampleFrame = record
    /// <summary>Where the frame executes: the program counter for frame 0, a
    /// return address for the others.</summary>
    Pc: UInt64;
    /// <summary>The stack pointer of the frame: for a caller, what it is once
    /// its callee has returned (past the return address and the arguments the
    /// callee's `ret` removes).</summary>
    Sp: UInt64;
    /// <summary>The frame pointer register (RBP / EBP) as the frame has it.
    /// For the caller of an x86 routine without a frame that is the caller's
    /// own EBP, which the callee never changed. Meaningful when FpKnown.</summary>
    Fp: UInt64;
    /// <summary>False when the code of an x86 callee writes EBP in a way the
    /// walk does not follow: the caller's EBP is then not known.</summary>
    FpKnown: Boolean;
    /// <summary>How the frame was found.</summary>
    Source: TSampleFrameSource;
  end;
  PSampleFrame = ^TSampleFrame;

  /// <summary>An extra test of a return address an x86 code path named, on top
  /// of the walker's own (TSampleModuleTable.ReturnAddressCheck). False: the
  /// slot is not believed. Called under the table's lock, on the walking
  /// thread; it must not call the table.</summary>
  TSampleReturnCheck = reference to function(ReturnAddress: UInt64): Boolean;

  /// <summary>The outcome of one walk.</summary>
  TSampleWalk = record
    /// <summary>Frames written; frame 0 is the program counter.</summary>
    Count: Integer;
    /// <summary>Why it ended there.</summary>
    Ending: TSampleWalkEnd;
    /// <summary>How frame 1 was found (x86).</summary>
    TopRule: TSampleTopRule;
    /// <summary>x86: frames found by following the code of their callee.</summary>
    FramesByCode: Integer;
    /// <summary>x86: frames found through a saved-EBP link, because the code
    /// path could not be followed or was not believed.</summary>
    FramesByChain: Integer;
    /// <summary>Bytes of the copy the walk read, counted from the stack
    /// pointer: a copy this long would have given the same walk.</summary>
    StackBytesNeeded: NativeUInt;
  end;

  /// <summary>The rules of the walkers. All on, always, in production; a test
  /// takes one out to prove that a comparison notices. Set them before the
  /// first walk: what a table has worked out about code is kept.</summary>
  TSampleWalkRule = (
    /// <summary>x64: a frame whose address stands in an epilogue is unwound by
    /// running the rest of the epilogue, not from the unwind codes.</summary>
    swrEpilogue,
    /// <summary>x64: inside a prologue only the unwind codes of instructions
    /// already executed are undone.</summary>
    swrPrologueOffset,
    /// <summary>x64: chained unwind information is followed.</summary>
    swrChainedInfo,
    /// <summary>x64: UWOP_SET_FPREG takes the stack pointer from the frame
    /// register.</summary>
    swrFrameRegister,
    /// <summary>x64: an address without a function entry is a leaf, its
    /// return address at [RSP].</summary>
    swrLeaf,
    /// <summary>x64: UWOP_SAVE_NONVOL restores the register from where the
    /// prologue stored it.</summary>
    swrSavedRegisters,
    /// <summary>x64: UWOP_PUSH_MACHFRAME takes the return address and the
    /// stack pointer from a machine frame.</summary>
    swrMachineFrame,
    /// <summary>x86: a frame is unwound by following its code to the
    /// routine's `ret`. Off, the walk is the bare saved-EBP chain.</summary>
    swrCodePath,
    /// <summary>x86: the code path is followed for every frame. Off (with
    /// swrCodePath on), only for the top frame, and the saved-EBP chain
    /// carries the rest: a routine without a frame further down then hides
    /// its caller.</summary>
    swrCodePathBelowTop,
    /// <summary>x86: what a code path names is believed only when the slot
    /// holds the address after a call, in executable code of a module.</summary>
    swrSlotValidation,
    /// <summary>x86: a call on a code path moves ESP by what the `ret` of its
    /// callee removes.</summary>
    swrCalleePop,
    /// <summary>x86: a return address taken from a saved-EBP link must be
    /// executable code of a known module.</summary>
    swrLinkValidation,
    /// <summary>x86: a return address that is the timing runtime's return
    /// thunk is mapped to the program's (ReturnThunk, ReturnMapper).</summary>
    swrReturnThunk);

  TSampleWalkRules = set of TSampleWalkRule;

  /// <summary>Counters of a module table since it was created.</summary>
  TSampleWalkStats = record
    /// <summary>Walks made.</summary>
    Walks: Int64;
    /// <summary>Frames returned.</summary>
    Frames: Int64;
    /// <summary>Pages of module images read from the target.</summary>
    PageReads: Int64;
    /// <summary>Function tables read from the target (one per module).</summary>
    FunctionTableReads: Int64;
    /// <summary>Stack words read from the target because they lay beyond the
    /// copy (only with ReadBeyondCopy set).</summary>
    BeyondCopyReads: Int64;
    /// <summary>x64 frames unwound by running an epilogue.</summary>
    EpilogueUnwinds: Int64;
    /// <summary>x64 frames unwound as a leaf.</summary>
    LeafUnwinds: Int64;
    /// <summary>x64 frames whose unwind information was chained.</summary>
    ChainedUnwinds: Int64;
    /// <summary>x64 machine frames crossed.</summary>
    MachineFrames: Int64;
    /// <summary>x64 frames whose UNWIND_INFO is version 2.</summary>
    Version2Unwinds: Int64;
    /// <summary>x86 code paths followed (once per address).</summary>
    CodePathsFollowed: Int64;
    /// <summary>x86 code paths that could not be followed to a `ret`.</summary>
    CodePathsUndecided: Int64;
    /// <summary>x86 return addresses read as the timing runtime's thunk and
    /// mapped to the program's (ReturnMapper).</summary>
    ThunksMapped: Int64;
  end;

  /// <summary>What the unwind information of a module looks like; see
  /// TSampleModuleTable.SurveyUnwindData.</summary>
  TSampleUnwindSurvey = record
    /// <summary>Entries in the function table.</summary>
    Functions: Integer;
    /// <summary>Entries whose UNWIND_INFO is version 1 / version 2.</summary>
    Version1, Version2: Integer;
    /// <summary>Entries with another version, or unreadable.</summary>
    Other: Integer;
    /// <summary>Entries with UNW_FLAG_CHAININFO.</summary>
    Chained: Integer;
    /// <summary>Entries that use a frame register.</summary>
    FrameRegister: Integer;
    /// <summary>Entries with UWOP_PUSH_MACHFRAME.</summary>
    MachineFrame: Integer;
    /// <summary>Entries with UWOP_SAVE_NONVOL or UWOP_SAVE_NONVOL_FAR.</summary>
    SaveNonvol: Integer;
    /// <summary>Entries whose UnwindData points at another function entry
    /// (RUNTIME_FUNCTION_INDIRECT).</summary>
    Indirect: Integer;
  end;

  /// <summary>What following the code from an x86 address gave.</summary>
  TSampleCodePathQuality = (
    /// <summary>No `ret` could be reached: such a frame is unwound by its
    /// saved-EBP link.</summary>
    cpqUndecided,
    /// <summary>A `ret` was reached, on a way that passed a call whose effect
    /// on ESP is not known (through a register or an object).</summary>
    cpqUncertain,
    /// <summary>A `ret` was reached and every call on the way is accounted
    /// for.</summary>
    cpqCertain);

  TSampleModuleTable = class;

  /// <summary>One module of the table: its range, and what was read of it.</summary>
  TSampleModule = class
  private type
    TRuntimeFunction = packed record
      BeginRva, EndRva, UnwindRva: Cardinal;
    end;
    PRuntimeFunction = ^TRuntimeFunction;
    TExecRange = record
      First, Limit: Cardinal;
    end;
    TEbpKind = (ekRegister, ekSlot, ekAddress, ekUnknown);
    TX86Base = (xbEsp, xbEbp);
    // Where a frame's return address is and what EBP is after the return, as
    // one code path from an address to a `ret` says.
    TPlanSlot = record
      RetBase:   TX86Base;
      RetOffset: Integer;
      FpKind:    TEbpKind;
      FpBase:    TX86Base;
      FpOffset:  Integer;
    end;
    // What the code from one address on says about its frame: up to three
    // candidate slots (the first CertainCount of them from paths on which
    // every call's effect on ESP was known), and how many bytes of arguments
    // the routine's `ret` removes.
    TReturnPlan = record
      Count:        Integer;
      CertainCount: Integer;
      Slots:        array[0..2] of TPlanSlot;
      RetFound:     Boolean;
      RetPop:       Word;
    end;
  private
    FOwner:    TSampleModuleTable;
    FBase:     UInt64;
    FSize:     UInt64;
    FName:     string;
    FLoaded:   Boolean;
    FPages:    TArray<PByte>;
    FFuncs:    TArray<TRuntimeFunction>;
    FExec:     TArray<TExecRange>;
    FPlans:    TDictionary<Cardinal, TReturnPlan>;
    FRetPops:  TDictionary<Cardinal, Integer>;
    function LoadPage(Index: Cardinal): PByte;
    function Page(Index: Cardinal): PByte;
    function View(Rva: Cardinal; Count: Integer; Temp: PByte; Exact: Boolean): PByte;
    function ReadRva(Rva: Cardinal; var Buf; Count: Integer): Boolean;
    procedure Load;
    procedure LoadFunctionTable(DirRva, DirSize: Cardinal);
    function FindFunction(Rva: Cardinal; out Fn: TRuntimeFunction): Boolean;
    function IsExecutableRva(Rva: Cardinal): Boolean;
  public
    /// <summary>A module of Owner's table mapped at ABase.</summary>
    constructor Create(AOwner: TSampleModuleTable; ABase, ASize: UInt64; const AName: string);
    destructor Destroy; override;
    /// <summary>Address the image is mapped at.</summary>
    property Base: UInt64 read FBase;
    /// <summary>SizeOfImage.</summary>
    property Size: UInt64 read FSize;
    /// <summary>File name, as given.</summary>
    property Name: string read FName;
  end;

  /// <summary>The modules of one target and everything the walkers keep about
  /// them. AddModule, RemoveModule, SyncModules and the walks may be called
  /// from different threads: each takes the table's lock. The read procedure
  /// is called under that lock, from whichever thread walks.</summary>
  TSampleModuleTable = class
  private type
    TUnwindStep = (usOk, usStackCopyEnd, usStackRange, usBadData);
    TUnwindInfo = record
      P:             PByte;
      Version:       Byte;
      Flags:         Byte;
      SizeOfProlog:  Byte;
      CountOfCodes:  Byte;
      FrameRegister: Byte;
      FrameOffset:   Byte;
    end;
    // An x86 frame being unwound: where it executes, its stack pointer, and
    // its EBP when that is known.
    TX86Frame = record
      Pc:       Cardinal;
      Esp:      Cardinal;
      Ebp:      Cardinal;
      EbpKnown: Boolean;
    end;
  private
    FIs64:       Boolean;
    FRead:       TSampleReadProc;
    FReadBeyond: TSampleReadProc;
    FLock:       TRTLCriticalSection;
    FModules:    TArray<TSampleModule>;
    FLast:       TSampleModule;
    FRules:      TSampleWalkRules;
    FStats:      TSampleWalkStats;
    FDeepest:    NativeUInt;
    FReturnCheck: TSampleReturnCheck;
    FReturnThunk: UInt64;
    FReturnMapper: TSampleReturnMapper;
    // Where the walk in progress writes its frames with their registers; nil
    // for a walk that only wants addresses. Set and cleared under the lock.
    FDetail:     PSampleFrame;
    procedure NoteFrame(Index: Integer; Pc, Sp, Fp: UInt64; FpKnown: Boolean; Source: TSampleFrameSource); inline;
    function WalkLocked(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
      MaxFrames: Integer): TSampleWalk;
    function FindModule(VA: UInt64): TSampleModule;
    function IndexOfBase(Base: UInt64): Integer;
    procedure InsertModule(Module: TSampleModule);
    // stack access
    function StackFailure(const Stack: TSampleStack; VA: UInt64): TUnwindStep;
    function ReadStack64(const Stack: TSampleStack; VA: UInt64; out Value: UInt64): Boolean;
    function ReadStack32(const Stack: TSampleStack; VA: UInt64; out Value: Cardinal): Boolean;
    // x64
    function LoadUnwindInfo(Module: TSampleModule; UnwindRva: Cardinal; Temp: PByte;
      out Info: TUnwindInfo): Boolean;
    function ResolveIndirect(Module: TSampleModule; var Fn: TSampleModule.TRuntimeFunction): Boolean;
    function RootBeginRva(Module: TSampleModule; Fn: TSampleModule.TRuntimeFunction): Cardinal;
    function BranchLeavesFunction(Module: TSampleModule; const Fn: TSampleModule.TRuntimeFunction;
      const Info: TUnwindInfo; TargetRva: Cardinal): Boolean;
    function EpilogueLength(Module: TSampleModule; const Fn: TSampleModule.TRuntimeFunction;
      const Info: TUnwindInfo; Rva: Cardinal; Code: PByte; out AdjustLength: Integer): Boolean;
    function UnwindEpilogue(Code: PByte; AdjustLength: Integer; var Ctx: TSampleRegisters;
      const Stack: TSampleStack): TUnwindStep;
    function FrameBaseOf(const Info: TUnwindInfo; PrologOffset: Cardinal;
      const Ctx: TSampleRegisters): UInt64;
    function ApplyUnwindCodes(const Info: TUnwindInfo; PrologOffset: Cardinal; FrameBase: UInt64;
      var Ctx: TSampleRegisters; const Stack: TSampleStack; var MachineFrame: Boolean): TUnwindStep;
    function UnwindPrologue(Module: TSampleModule; Fn: TSampleModule.TRuntimeFunction;
      Info: TUnwindInfo; Rva: Cardinal; FrameBase: UInt64; var Ctx: TSampleRegisters;
      const Stack: TSampleStack; Temp: PByte; out MachineFrame: Boolean): TUnwindStep;
    function UnwindLeaf(var Ctx: TSampleRegisters; const Stack: TSampleStack): TUnwindStep;
    function UnwindFrame(Module: TSampleModule; var Ctx: TSampleRegisters; const Stack: TSampleStack;
      out MachineFrame: Boolean): TUnwindStep;
    function Walk64(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
      MaxFrames: Integer): TSampleWalk;
    // x86
    function IsExecutableLocked(VA: UInt64): Boolean;
    function CallEndsAt(VA: UInt64): Boolean;
    function DerivePlan(Pc: Cardinal; ResolveCalls: Boolean): TSampleModule.TReturnPlan;
    function RetPopOf(Target: Cardinal): Integer;
    function PlanFor(Pc: Cardinal): TSampleModule.TReturnPlan;
    function StepByCode(const Plan: TSampleModule.TReturnPlan; var Frame: TX86Frame;
      const Stack: TSampleStack; out FrameForm: Boolean): Boolean;
    function StepByChain(var Frame: TX86Frame; const Stack: TSampleStack; out Ending: TSampleWalkEnd): Boolean;
    procedure MapThunkSlot(const Stack: TSampleStack; SlotVA: Cardinal; var ReturnAddress: Cardinal);
    function Walk32(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
      MaxFrames: Integer): TSampleWalk;
  public
    /// <summary>A table for one target. ReadProgramBytes reads the target's
    /// memory and must give the program's bytes for code (see
    /// TSampleReadProc).</summary>
    constructor Create(TargetIs64Bit: Boolean; const ReadProgramBytes: TSampleReadProc);
    destructor Destroy; override;
    /// <summary>A module was mapped. One already at that address is replaced:
    /// what was read of the old mapping is dropped.</summary>
    procedure AddModule(Base, Size: UInt64; const Name: string = '');
    /// <summary>A module was unmapped: everything kept about it goes.</summary>
    procedure RemoveModule(Base: UInt64);
    /// <summary>Makes the table equal to a list: modules not in it are
    /// removed, new ones added, the ones mapped at the same address with the
    /// same size keep what was read of them.</summary>
    procedure SyncModules(const Modules: TArray<TSampleModuleInfo>);
    /// <summary>Forgets every module.</summary>
    procedure Clear;
    /// <summary>Modules in the table.</summary>
    function ModuleCount: Integer;
    /// <summary>The module an address lies in, as (base, size, name); False
    /// when it lies in none.</summary>
    function TryGetModule(VA: UInt64; out Info: TSampleModuleInfo): Boolean;
    /// <summary>Whether an address lies in an executable section of a known
    /// module.</summary>
    function IsExecutable(VA: UInt64): Boolean;
    /// <summary>Walks a stack from a set of registers over a copy of the
    /// stack. Frames receives up to MaxFrames addresses, the program counter
    /// first. Never raises; reads nothing from the target once the modules
    /// the stack passes through have been seen.</summary>
    function Walk(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
      MaxFrames: Integer): TSampleWalk;
    /// <summary>Walk into a new array, for tests and tools.</summary>
    function WalkToArray(const Regs: TSampleRegisters; const Stack: TSampleStack;
      out Outcome: TSampleWalk; MaxFrames: Integer = SAMPLE_DEFAULT_MAX_FRAMES): TArray<UInt64>;
    /// <summary>The same walk as Walk, each frame with the registers the walk
    /// worked out for it: its stack pointer, its frame pointer register and
    /// how it was found. Frames receives up to MaxFrames records, frame 0
    /// (the registers given) first. For a caller that needs more of a frame
    /// than its address -- a debugger that reads the locals of a selected
    /// frame; a sampler has no use for it.</summary>
    function WalkFrames(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PSampleFrame;
      MaxFrames: Integer): TSampleWalk;
    /// <summary>Reads the whole function table of the module at Base and
    /// counts what its unwind information uses. x64 only; False when there is
    /// no such module or it has no function table.</summary>
    function SurveyUnwindData(Base: UInt64; out Survey: TSampleUnwindSurvey): Boolean;
    /// <summary>x86: how well the code from an address can be followed to a
    /// `ret`.</summary>
    function CodePathQuality(VA: UInt64): TSampleCodePathQuality;
    /// <summary>True for an x64 target.</summary>
    property TargetIs64Bit: Boolean read FIs64;
    /// <summary>When set, a stack word beyond the copy is read through it
    /// instead of ending the walk. Only sound while the thread is still
    /// suspended, or the process stopped.</summary>
    property ReadBeyondCopy: TSampleReadProc read FReadBeyond write FReadBeyond;
    /// <summary>x86: when set, a return address a code path named is believed
    /// only if this agrees as well (after the walker's own test of the slot).
    /// The stop-time walk of the debugger sets it to its call-site proof,
    /// which decodes forward from the line table; a sampler leaves it unset.
    /// A refusal sends the frame to its next candidate slot, then to its
    /// saved-EBP link.</summary>
    property ReturnAddressCheck: TSampleReturnCheck read FReturnCheck write FReturnCheck;
    /// <summary>x86: the address of the timing runtime's return thunk; 0 (the
    /// default) when the runtime is not in the target. A return address an
    /// x86 walk reads from a slot or a saved-EBP link that equals it is mapped
    /// through ReturnMapper before anything else judges it.</summary>
    property ReturnThunk: UInt64 read FReturnThunk write FReturnThunk;
    /// <summary>x86: see TSampleReturnMapper and ReturnThunk.</summary>
    property ReturnMapper: TSampleReturnMapper read FReturnMapper write FReturnMapper;
    /// <summary>The rules in force; every rule by default.</summary>
    property Rules: TSampleWalkRules read FRules write FRules;
    /// <summary>Counters since creation.</summary>
    property Stats: TSampleWalkStats read FStats;
  end;

  /// <summary>What a sampler keeps about a thread: the handle and the bounds
  /// of its stack, read once.</summary>
  TSampleThread = record
    /// <summary>Thread id.</summary>
    ThreadId: Cardinal;
    /// <summary>The thread handle.</summary>
    Handle: THandle;
    /// <summary>The stack's highest address, exclusive (TEB StackBase); 0
    /// when it could not be read.</summary>
    StackBase: UInt64;
    /// <summary>The stack's lowest address (TEB DeallocationStack); 0 when it
    /// could not be read.</summary>
    StackFloor: UInt64;
  end;

  /// <summary>How one sample ended.</summary>
  TSampleOutcome = (
    /// <summary>Registers and stack were captured.</summary>
    smoCaptured,
    /// <summary>The thread could not be suspended (it has ended).</summary>
    smoSuspendFailed,
    /// <summary>Its context could not be read.</summary>
    smoContextFailed,
    /// <summary>Its stack pointer lies outside its own stack: discarded. A
    /// WOW64 thread between its 32-bit and 64-bit halves can report one.</summary>
    smoSpOutsideStack,
    /// <summary>The stack could not be read.</summary>
    smoStackReadFailed);

  /// <summary>Where the time of one sample went, in QueryPerformanceCounter
  /// ticks.</summary>
  TSampleTiming = record
    /// <summary>SuspendThread / Wow64SuspendThread.</summary>
    Suspend: Int64;
    /// <summary>GetThreadContext / Wow64GetThreadContext.</summary>
    Context: Int64;
    /// <summary>The one read of the stack.</summary>
    Copy: Int64;
    /// <summary>ResumeThread.</summary>
    Resume: Int64;
    /// <summary>The walk over the copy.</summary>
    Walk: Int64;
  end;
  PSampleTiming = ^TSampleTiming;

  /// <summary>One sample.</summary>
  TSampleShot = record
    /// <summary>How the capture ended.</summary>
    Outcome: TSampleOutcome;
    /// <summary>The thread's registers.</summary>
    Regs: TSampleRegisters;
    /// <summary>The copied stack. Its Data points into the sampler's own
    /// buffer and is valid until the sampler's next capture.</summary>
    Stack: TSampleStack;
    /// <summary>Bytes between the stack pointer and the stack base: what a
    /// copy of the whole stack in use would take.</summary>
    StackInUse: UInt64;
    /// <summary>The walk, when one was made.</summary>
    Walk: TSampleWalk;
  end;

  /// <summary>Captures samples of the threads of one target. One instance
  /// belongs to one thread at a time: it owns the buffers a capture fills.
  /// Needs no debugger: a process handle, thread handles and a module table.</summary>
  TStackSampler = class
  private
    FProcess:   THandle;
    FIs64:      Boolean;
    FModules:   TSampleModuleTable;
    FBuffer:    PByte;
    FCapacity:  NativeUInt;
    FCopyBytes: NativeUInt;
    FContext:   Pointer;
    FWow64Suspend: Boolean;
    FDiscarded: Int64;
    FPcMapper:  TSamplePcMapper;
    function ReadTargetPointer(VA: UInt64; out Value: UInt64): Boolean;
    function ReadRegisters(Thread: THandle; out Regs: TSampleRegisters): Boolean;
    function SuspendTarget(Thread: THandle): Boolean;
    procedure SetCopyBytes(Value: NativeUInt);
  public
    /// <summary>A sampler for the process behind Process. Modules is used by
    /// Sample and WalkCaptured and is not owned.</summary>
    constructor Create(Process: THandle; TargetIs64Bit: Boolean; Modules: TSampleModuleTable;
      StackCopyBytes: NativeUInt = SAMPLE_DEFAULT_STACK_COPY);
    destructor Destroy; override;
    /// <summary>Reads the bounds of a thread's stack from its TEB (the 32-bit
    /// TEB for a WOW64 thread). The record is still returned, with zero
    /// bounds, when they cannot be read: samples of it are then taken
    /// without the range check. Call once per thread.</summary>
    function DescribeThread(ThreadId: Cardinal; Handle: THandle): TSampleThread;
    /// <summary>Suspends the thread, reads its registers, copies the top of
    /// its stack with one read and resumes it. Works on a thread of a stopped
    /// process as well.</summary>
    function Capture(const Thread: TSampleThread; out Shot: TSampleShot; Timing: PSampleTiming = nil): Boolean;
    /// <summary>Walks the stack of the last capture.</summary>
    function WalkCaptured(var Shot: TSampleShot; Frames: PUInt64; MaxFrames: Integer;
      Timing: PSampleTiming = nil): TSampleWalk;
    /// <summary>Capture, then WalkCaptured: one sample. False when the
    /// capture failed or was discarded (Shot.Outcome says which).</summary>
    function Sample(const Thread: TSampleThread; Frames: PUInt64; MaxFrames: Integer; out Shot: TSampleShot;
      Timing: PSampleTiming = nil): Boolean;
    /// <summary>Bytes of stack copied per sample.</summary>
    property StackCopyBytes: NativeUInt read FCopyBytes write SetCopyBytes;
    /// <summary>On a 32-bit target: suspend with Wow64SuspendThread (the
    /// default) or with SuspendThread.</summary>
    property UseWow64Suspend: Boolean read FWow64Suspend write FWow64Suspend;
    /// <summary>Samples discarded because the stack pointer lay outside the
    /// thread's stack.</summary>
    property Discarded: Int64 read FDiscarded;
    /// <summary>Optional: a thread sampled in the trampoline of a counting
    /// probe is walked, and its first frame named, from the program's address
    /// (docs/PROFILER_COVERAGE_PLAN.md, "A trampoline address is never
    /// shown"). Applied to the registers of a capture before its walk; the
    /// stack copy already holds what the trampoline pushed.</summary>
    property PcMapper: TSamplePcMapper read FPcMapper write FPcMapper;
  end;

/// <summary>Text for a walk's ending, for messages and tools.</summary>
function SampleWalkEndName(Ending: TSampleWalkEnd): string;
/// <summary>Text for a top rule, for messages and tools.</summary>
function SampleTopRuleName(Rule: TSampleTopRule): string;

implementation

const
  PAGE_BYTES = $1000;
  REG_RSP = 4;
  REG_RBP = 5;

  UNW_FLAG_CHAININFO = $04;

  UWOP_PUSH_NONVOL     = 0;
  UWOP_ALLOC_LARGE     = 1;
  UWOP_ALLOC_SMALL     = 2;
  UWOP_SET_FPREG       = 3;
  UWOP_SAVE_NONVOL     = 4;
  UWOP_SAVE_NONVOL_FAR = 5;
  UWOP_EPILOG          = 6;    // version 2; UWOP_SAVE_XMM in version 1
  UWOP_SPARE_CODE      = 7;    // version 2; UWOP_SAVE_XMM_FAR in version 1
  UWOP_SAVE_XMM128     = 8;
  UWOP_SAVE_XMM128_FAR = 9;
  UWOP_PUSH_MACHFRAME  = 10;

  // Largest UNWIND_INFO: header, 255 codes rounded to 256, a chained entry.
  UNWIND_INFO_MAX = 4 + 256 * 2 + 12;
  // Code looked at for an epilogue: a stack adjustment (7), pops, a prefix and
  // the final transfer (7). The pops of a real epilogue are at most sixteen.
  EPILOGUE_WINDOW = 64;
  EPILOGUE_MAX_POPS = 24;

  MAX_CHAIN_HOPS = 32;
  // x86: a caller's frame is above its callee's, 4-byte aligned, and no
  // further away than any real frame.
  MAX_FRAME_SPAN = $100000;
  // x86: how far a code path is followed for the top frame.
  CODE_PATH_MAX_STEPS = 4096;
  CODE_PATH_MAX_BRANCHES = 48;
  PLAN_CACHE_LIMIT = 65536;

var
  // A page that could not be read: remembered, so it is asked for once.
  GBadPage: Byte;

function NtQueryInformationThread(ThreadHandle: THandle; InfoClass: Cardinal; Info: Pointer;
  InfoLength: Cardinal; ReturnLength: PCardinal): Integer; stdcall; external 'ntdll.dll';

function SampleWalkEndName(Ending: TSampleWalkEnd): string;
const
  NAMES: array[TSampleWalkEnd] of string = ('bottom', 'max-frames', 'stack-copy-end', 'stack-range',
    'unknown-code', 'bad-unwind-data', 'broken-chain');
begin
  Result := NAMES[Ending];
end;

function SampleTopRuleName(Rule: TSampleTopRule): string;
const
  NAMES: array[TSampleTopRule] of string = ('none', 'frame', 'esp-slot', 'unproven');
begin
  Result := NAMES[Rule];
end;

{ TSampleRegisters }

function TSampleRegisters.Sp: UInt64;
begin
  Result := Gpr[REG_RSP];
end;

function TSampleRegisters.Fp: UInt64;
begin
  Result := Gpr[REG_RBP];
end;

{ TSampleModule }

constructor TSampleModule.Create(AOwner: TSampleModuleTable; ABase, ASize: UInt64; const AName: string);
begin
  inherited Create;
  FOwner := AOwner;
  FBase  := ABase;
  FSize  := ASize;
  FName  := AName;
end;

destructor TSampleModule.Destroy;
begin
  for var P in FPages do
    if (P <> nil) and (P <> @GBadPage) then
      FreeMem(P);
  FPlans.Free;
  FRetPops.Free;
  inherited;
end;

function TSampleModule.LoadPage(Index: Cardinal): PByte;
begin
  GetMem(Result, PAGE_BYTES);
  Inc(FOwner.FStats.PageReads);
  if not FOwner.FRead(FBase + UInt64(Index) * PAGE_BYTES, Result, PAGE_BYTES) then begin
    FreeMem(Result);
    Result := @GBadPage;
  end;
  FPages[Index] := Result;
end;

// The cached page, read on first use; nil when it cannot be read.
function TSampleModule.Page(Index: Cardinal): PByte;
begin
  if Index >= Cardinal(Length(FPages)) then
    Exit(nil);
  Result := FPages[Index];
  if Result = nil then
    Result := LoadPage(Index);
  if Result = @GBadPage then
    Result := nil;
end;

// A pointer to Count bytes of the image at Rva: into the cached page when they
// lie within one, else gathered in Temp. Exact: nil unless every byte could be
// read. Not exact: what could not be read (the end of the image, a page that
// is not there) reads as zero, and nil only when nothing at Rva could be read.
function TSampleModule.View(Rva: Cardinal; Count: Integer; Temp: PByte; Exact: Boolean): PByte;
begin
  var Offset := Rva and (PAGE_BYTES - 1);
  if Offset + Cardinal(Count) <= PAGE_BYTES then begin
    Result := Page(Rva shr 12);
    if Result <> nil then
      Inc(Result, Offset);
    Exit;
  end;
  FillChar(Temp^, Count, 0);
  var Done := 0;
  while Done < Count do begin
    var At := Rva + Cardinal(Done);
    var Source := Page(At shr 12);
    if Source = nil then
      Break;
    var Chunk := Integer(PAGE_BYTES - (At and (PAGE_BYTES - 1)));
    if Chunk > Count - Done then
      Chunk := Count - Done;
    Move(Source[At and (PAGE_BYTES - 1)], Temp[Done], Chunk);
    Inc(Done, Chunk);
  end;
  if (Done = 0) or (Exact and (Done < Count)) then
    Exit(nil);
  Result := Temp;
end;

function TSampleModule.ReadRva(Rva: Cardinal; var Buf; Count: Integer): Boolean;
begin
  var Target := PByte(@Buf);
  var Source := View(Rva, Count, Target, True);
  if Source = nil then
    Exit(False);
  if Source <> Target then
    Move(Source^, Target^, Count);
  Result := True;
end;

// Headers, executable sections and, for an x64 image, the function table.
procedure TSampleModule.Load;
const
  DOS_MAGIC = $5A4D;
  NT_MAGIC  = $4550;
  PE32PLUS  = $20B;
  SECTION_BYTES = 40;
  SCN_MEM_EXECUTE = $20000000;
  DIR_EXCEPTION = 3;
var
  Dos:     array[0..63] of Byte;
  FileHdr: array[0..23] of Byte;
  Section: array[0..SECTION_BYTES - 1] of Byte;
  Dir:     array[0..1] of Cardinal;
begin
  FLoaded := True;
  SetLength(FPages, (FSize + PAGE_BYTES - 1) shr 12);
  if (not ReadRva(0, Dos, SizeOf(Dos))) or (PWord(@Dos[0])^ <> DOS_MAGIC) then
    Exit;
  var Nt := PCardinal(@Dos[$3C])^;
  if (not ReadRva(Nt, FileHdr, SizeOf(FileHdr))) or (PCardinal(@FileHdr[0])^ <> NT_MAGIC) then
    Exit;
  var SectionCount := PWord(@FileHdr[6])^;
  var OptionalSize := PWord(@FileHdr[20])^;
  var Optional := Nt + 24;
  var Magic: Word := 0;
  if not ReadRva(Optional, Magic, SizeOf(Magic)) then
    Exit;

  for var I := 0 to Integer(SectionCount) - 1 do begin
    if not ReadRva(Optional + OptionalSize + Cardinal(I) * SECTION_BYTES, Section, SECTION_BYTES) then
      Break;
    if (PCardinal(@Section[36])^ and SCN_MEM_EXECUTE) = 0 then
      Continue;
    var Range: TExecRange;
    Range.First := PCardinal(@Section[12])^;
    Range.Limit := Range.First + PCardinal(@Section[8])^;
    FExec := FExec + [Range];
  end;

  if (not FOwner.FIs64) or (Magic <> PE32PLUS) then
    Exit;
  if ReadRva(Optional + 112 + DIR_EXCEPTION * 8, Dir, SizeOf(Dir)) then
    LoadFunctionTable(Dir[0], Dir[1]);
end;

// The whole table in one read: it is searched for every frame, and one page
// at a time would be thousands of reads for a large image.
procedure TSampleModule.LoadFunctionTable(DirRva, DirSize: Cardinal);
begin
  var Count := DirSize div SizeOf(TRuntimeFunction);
  if (Count = 0) or (UInt64(DirRva) + DirSize > FSize) then
    Exit;
  SetLength(FFuncs, Count);
  Inc(FOwner.FStats.FunctionTableReads);
  if not FOwner.FRead(FBase + DirRva, @FFuncs[0], Count * SizeOf(TRuntimeFunction)) then begin
    FFuncs := nil;
    Exit;
  end;
  // Zero entries at the end are padding, and would break the search.
  while (Count > 0) and (FFuncs[Count - 1].BeginRva = 0) do
    Dec(Count);
  SetLength(FFuncs, Count);
end;

function TSampleModule.FindFunction(Rva: Cardinal; out Fn: TRuntimeFunction): Boolean;
begin
  var Lo := 0;
  var Hi := High(FFuncs);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    var Item := PRuntimeFunction(@FFuncs[Mid]);
    if Rva < Item.BeginRva then
      Hi := Mid - 1
    else if Rva >= Item.EndRva then
      Lo := Mid + 1
    else begin
      Fn := Item^;
      Exit(True);
    end;
  end;
  Result := False;
end;

function TSampleModule.IsExecutableRva(Rva: Cardinal): Boolean;
begin
  for var I := 0 to High(FExec) do
    if (Rva >= FExec[I].First) and (Rva < FExec[I].Limit) then
      Exit(True);
  Result := False;
end;

{ TSampleModuleTable }

constructor TSampleModuleTable.Create(TargetIs64Bit: Boolean; const ReadProgramBytes: TSampleReadProc);
begin
  inherited Create;
  FIs64  := TargetIs64Bit;
  FRead  := ReadProgramBytes;
  FRules := [Low(TSampleWalkRule)..High(TSampleWalkRule)];
  InitializeCriticalSection(FLock);
end;

destructor TSampleModuleTable.Destroy;
begin
  Clear;
  DeleteCriticalSection(FLock);
  inherited;
end;

function TSampleModuleTable.FindModule(VA: UInt64): TSampleModule;
begin
  Result := FLast;
  if (Result <> nil) and (VA - Result.FBase < Result.FSize) then
    Exit;
  var Lo := 0;
  var Hi := High(FModules);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    Result := FModules[Mid];
    if VA < Result.FBase then
      Hi := Mid - 1
    else if VA - Result.FBase >= Result.FSize then
      Lo := Mid + 1
    else begin
      if not Result.FLoaded then
        Result.Load;
      FLast := Result;
      Exit;
    end;
  end;
  Result := nil;
end;

function TSampleModuleTable.IndexOfBase(Base: UInt64): Integer;
begin
  for var I := 0 to High(FModules) do
    if FModules[I].FBase = Base then
      Exit(I);
  Result := -1;
end;

procedure TSampleModuleTable.InsertModule(Module: TSampleModule);
begin
  var At := 0;
  while (At < Length(FModules)) and (FModules[At].FBase < Module.FBase) do
    Inc(At);
  Insert(Module, FModules, At);
end;

procedure TSampleModuleTable.AddModule(Base, Size: UInt64; const Name: string);
begin
  if Size = 0 then
    Exit;
  EnterCriticalSection(FLock);
  try
    var Old := IndexOfBase(Base);
    if Old >= 0 then begin
      FModules[Old].Free;
      Delete(FModules, Old, 1);
    end;
    FLast := nil;
    InsertModule(TSampleModule.Create(Self, Base, Size, Name));
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TSampleModuleTable.RemoveModule(Base: UInt64);
begin
  EnterCriticalSection(FLock);
  try
    var Old := IndexOfBase(Base);
    if Old < 0 then
      Exit;
    FLast := nil;
    FModules[Old].Free;
    Delete(FModules, Old, 1);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TSampleModuleTable.SyncModules(const Modules: TArray<TSampleModuleInfo>);

  function Listed(Module: TSampleModule): Boolean;
  begin
    for var Item in Modules do
      if (Item.Base = Module.FBase) and (Item.Size = Module.FSize) then
        Exit(True);
    Result := False;
  end;

begin
  EnterCriticalSection(FLock);
  try
    FLast := nil;
    for var I := High(FModules) downto 0 do
      if not Listed(FModules[I]) then begin
        FModules[I].Free;
        Delete(FModules, I, 1);
      end;
    for var Item in Modules do
      if (Item.Size <> 0) and (IndexOfBase(Item.Base) < 0) then
        InsertModule(TSampleModule.Create(Self, Item.Base, Item.Size, Item.Name));
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TSampleModuleTable.Clear;
begin
  EnterCriticalSection(FLock);
  try
    FLast := nil;
    for var Module in FModules do
      Module.Free;
    FModules := nil;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TSampleModuleTable.ModuleCount: Integer;
begin
  Result := Length(FModules);
end;

function TSampleModuleTable.TryGetModule(VA: UInt64; out Info: TSampleModuleInfo): Boolean;
begin
  Info := Default(TSampleModuleInfo);
  EnterCriticalSection(FLock);
  try
    var Module := FindModule(VA);
    Result := Module <> nil;
    if not Result then
      Exit;
    Info.Base := Module.FBase;
    Info.Size := Module.FSize;
    Info.Name := Module.FName;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TSampleModuleTable.IsExecutableLocked(VA: UInt64): Boolean;
begin
  var Module := FindModule(VA);
  Result := (Module <> nil) and Module.IsExecutableRva(Cardinal(VA - Module.FBase));
end;

function TSampleModuleTable.IsExecutable(VA: UInt64): Boolean;
begin
  EnterCriticalSection(FLock);
  try
    Result := IsExecutableLocked(VA);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

{ stack access }

function TSampleModuleTable.StackFailure(const Stack: TSampleStack; VA: UInt64): TUnwindStep;
begin
  if (VA >= Stack.BaseVA) and ((Stack.LimitVA = 0) or (VA < Stack.LimitVA)) then
    Exit(usStackCopyEnd);
  Result := usStackRange;
end;

function TSampleModuleTable.ReadStack64(const Stack: TSampleStack; VA: UInt64; out Value: UInt64): Boolean;
begin
  var Offset := VA - Stack.BaseVA;
  if (Offset < Stack.Size) and (Stack.Size - Offset >= SizeOf(UInt64)) then begin
    if Offset + SizeOf(UInt64) > FDeepest then
      FDeepest := Offset + SizeOf(UInt64);
    Value := PUInt64(Stack.Data + Offset)^;
    Exit(True);
  end;
  Value := 0;
  if (not Assigned(FReadBeyond)) or (StackFailure(Stack, VA) <> usStackCopyEnd) then
    Exit(False);
  Inc(FStats.BeyondCopyReads);
  Result := FReadBeyond(VA, @Value, SizeOf(Value));
end;

function TSampleModuleTable.ReadStack32(const Stack: TSampleStack; VA: UInt64; out Value: Cardinal): Boolean;
begin
  var Offset := VA - Stack.BaseVA;
  if (Offset < Stack.Size) and (Stack.Size - Offset >= SizeOf(Cardinal)) then begin
    if Offset + SizeOf(Cardinal) > FDeepest then
      FDeepest := Offset + SizeOf(Cardinal);
    Value := PCardinal(Stack.Data + Offset)^;
    Exit(True);
  end;
  Value := 0;
  if (not Assigned(FReadBeyond)) or (StackFailure(Stack, VA) <> usStackCopyEnd) then
    Exit(False);
  Inc(FStats.BeyondCopyReads);
  Result := FReadBeyond(VA, @Value, SizeOf(Value));
end;

// A frame of the walk in progress, for a caller that asked for the registers
// (WalkFrames). Nothing for a walk that only wants addresses.
procedure TSampleModuleTable.NoteFrame(Index: Integer; Pc, Sp, Fp: UInt64; FpKnown: Boolean;
  Source: TSampleFrameSource);
begin
  if FDetail = nil then
    Exit;
  var Item := PSampleFrame(PByte(FDetail) + NativeUInt(Index) * SizeOf(TSampleFrame));
  Item.Pc      := Pc;
  Item.Sp      := Sp;
  Item.Fp      := Fp;
  Item.FpKnown := FpKnown;
  Item.Source  := Source;
end;

{ x64 }

function UnwindInfoBytes(CountOfCodes, Flags: Byte): Integer; inline;
begin
  Result := 4 + ((Integer(CountOfCodes) + 1) and not 1) * 2;
  if (Flags and UNW_FLAG_CHAININFO) <> 0 then
    Inc(Result, 12);
end;

function TSampleModuleTable.LoadUnwindInfo(Module: TSampleModule; UnwindRva: Cardinal; Temp: PByte;
  out Info: TUnwindInfo): Boolean;
begin
  var Header := Module.View(UnwindRva, 4, Temp, True);
  if Header = nil then
    Exit(False);
  Info.Version       := Header[0] and 7;
  Info.Flags         := Header[0] shr 3;
  Info.SizeOfProlog  := Header[1];
  Info.CountOfCodes  := Header[2];
  Info.FrameRegister := Header[3] and 15;
  Info.FrameOffset   := Header[3] shr 4;
  if (Info.Version <> 1) and (Info.Version <> 2) then
    Exit(False);
  Info.P := Module.View(UnwindRva, UnwindInfoBytes(Info.CountOfCodes, Info.Flags), Temp, True);
  Result := Info.P <> nil;
end;

// RUNTIME_FUNCTION_INDIRECT: bit 0 of UnwindData set means the field is the
// address of the function entry that really describes this range.
function TSampleModuleTable.ResolveIndirect(Module: TSampleModule;
  var Fn: TSampleModule.TRuntimeFunction): Boolean;
begin
  for var Hop := 1 to MAX_CHAIN_HOPS do begin
    if (Fn.UnwindRva and 1) = 0 then
      Exit(True);
    if not Module.ReadRva(Fn.UnwindRva and not Cardinal(1), Fn, SizeOf(Fn)) then
      Exit(False);
  end;
  Result := False;
end;

// The function a fragment belongs to, named by the start of its primary entry:
// chained unwind information leads there.
function TSampleModuleTable.RootBeginRva(Module: TSampleModule; Fn: TSampleModule.TRuntimeFunction): Cardinal;
var
  Temp: array[0..UNWIND_INFO_MAX - 1] of Byte;
  Info: TUnwindInfo;
begin
  for var Hop := 1 to MAX_CHAIN_HOPS do begin
    if (not ResolveIndirect(Module, Fn)) or (not LoadUnwindInfo(Module, Fn.UnwindRva, @Temp, Info)) then
      Break;
    if (Info.Flags and UNW_FLAG_CHAININFO) = 0 then
      Break;
    Move(Info.P[4 + ((Integer(Info.CountOfCodes) + 1) and not 1) * 2], Fn, SizeOf(Fn));
  end;
  Result := Fn.BeginRva;
end;

// What the system unwinder asks about a `jmp` that ends a candidate epilogue:
// does it leave the function (a tail call), or does it only go to another part
// of the same one?
function TSampleModuleTable.BranchLeavesFunction(Module: TSampleModule;
  const Fn: TSampleModule.TRuntimeFunction; const Info: TUnwindInfo; TargetRva: Cardinal): Boolean;
begin
  if (TargetRva >= Fn.BeginRva) and (TargetRva < Fn.EndRva) then
    // A jump to the function's own first instruction is a recursive tail call.
    Exit((TargetRva = Fn.BeginRva) and ((Info.Flags and UNW_FLAG_CHAININFO) = 0));
  var TargetFn: TSampleModule.TRuntimeFunction;
  if not Module.FindFunction(TargetRva, TargetFn) then
    Exit(True);
  var Root := RootBeginRva(Module, Fn);
  if RootBeginRva(Module, TargetFn) <> Root then
    Exit(True);
  Result := TargetRva = Root;
end;

// The epilogue test of RtlVirtualUnwind, on the code at a frame's address: an
// optional `add rsp, imm` or `lea rsp, [frame register + disp]`, any number of
// `pop`, then a `ret` or a jump that leaves the function. True when the frame
// stands in an epilogue; AdjustLength is the length of the stack adjustment (0
// when there is none).
function TSampleModuleTable.EpilogueLength(Module: TSampleModule; const Fn: TSampleModule.TRuntimeFunction;
  const Info: TUnwindInfo; Rva: Cardinal; Code: PByte; out AdjustLength: Integer): Boolean;
begin
  AdjustLength := 0;
  if (Code[0] = $48) and (Code[1] = $83) and (Code[2] = $C4) then
    AdjustLength := 4
  else if (Code[0] = $48) and (Code[1] = $81) and (Code[2] = $C4) then
    AdjustLength := 7
  else if ((Code[0] and $FE) = $48) and (Code[1] = $8D) then begin
    var FrameRegister := ((Code[0] and 1) shl 3) or (Code[2] and 7);
    if (FrameRegister <> 0) and (FrameRegister = Info.FrameRegister) then begin
      if (Code[2] and $F8) = $60 then
        AdjustLength := 4
      else if (Code[2] and $F8) = $A0 then
        AdjustLength := 7;
    end;
  end;

  var At := AdjustLength;
  for var Pop := 1 to EPILOGUE_MAX_POPS do begin
    if (Code[At] and $F8) = $58 then
      Inc(At)
    else if ((Code[At] and $F0) = $40) and ((Code[At + 1] and $F8) = $58) then
      Inc(At, 2)
    else
      Break;
  end;
  if Code[At] = $F2 then
    Inc(At);

  case Code[At] of
    $C3, $C2:
      Exit(True);
    $F3:
      Exit(Code[At + 1] = $C3);
    $EB:
      Exit(BranchLeavesFunction(Module, Fn, Info, Rva + Cardinal(At) + 2 + Cardinal(ShortInt(Code[At + 1]))));
    $E9:
      Exit(BranchLeavesFunction(Module, Fn, Info, Rva + Cardinal(At) + 5 + PCardinal(@Code[At + 1])^));
    $FF:
      Exit(Code[At + 1] = $25);
  end;
  // `jmp` through a register or memory with REX.W: an indirect tail call.
  Result := ((Code[At] and $F8) = $48) and (Code[At + 1] = $FF) and ((Code[At + 2] and $38) = $20);
end;

// Runs the rest of an epilogue: the stack adjustment, the pops, the return.
function TSampleModuleTable.UnwindEpilogue(Code: PByte; AdjustLength: Integer; var Ctx: TSampleRegisters;
  const Stack: TSampleStack): TUnwindStep;
begin
  if AdjustLength > 0 then begin
    var Displacement: Int64 := ShortInt(Code[3]);
    if AdjustLength = 7 then
      Displacement := PInteger(@Code[3])^;
    if Code[1] = $8D then
      Ctx.Gpr[REG_RSP] := Ctx.Gpr[((Code[0] and 1) shl 3) or (Code[2] and 7)] + UInt64(Displacement)
    else
      Ctx.Gpr[REG_RSP] := Ctx.Gpr[REG_RSP] + UInt64(Displacement);
  end;

  var At := AdjustLength;
  for var Pop := 1 to EPILOGUE_MAX_POPS do begin
    var Reg: Integer;
    if (Code[At] and $F8) = $58 then begin
      Reg := Code[At] and 7;
      Inc(At);
    end
    else if ((Code[At] and $F0) = $40) and ((Code[At + 1] and $F8) = $58) then begin
      Reg := ((Code[At] and 1) shl 3) or (Code[At + 1] and 7);
      Inc(At, 2);
    end
    else
      Break;
    if not ReadStack64(Stack, Ctx.Gpr[REG_RSP], Ctx.Gpr[Reg]) then
      Exit(StackFailure(Stack, Ctx.Gpr[REG_RSP]));
    Inc(Ctx.Gpr[REG_RSP], 8);
  end;
  // A `jmp` ends the epilogue of a tail call: the return address is on top of
  // the stack there as well.
  Result := UnwindLeaf(Ctx, Stack);
end;

function UnwindCodeSlots(Version, Op, OpInfo: Byte): Integer; inline;
begin
  case Op of
    UWOP_ALLOC_LARGE:
      if OpInfo = 0 then
        Result := 2
      else
        Result := 3;
    UWOP_SAVE_NONVOL, UWOP_SAVE_XMM128:
      Result := 2;
    UWOP_SAVE_NONVOL_FAR, UWOP_SAVE_XMM128_FAR:
      Result := 3;
    UWOP_EPILOG:
      // Version 2: one slot per epilogue descriptor. Version 1: UWOP_SAVE_XMM.
      if Version >= 2 then
        Result := 1
      else
        Result := 2;
    UWOP_SPARE_CODE:
      if Version >= 2 then
        Result := 2
      else
        Result := 3;
  else
    Result := 1;
  end;
end;

// The address the offsets of UWOP_SAVE_NONVOL are relative to: the stack
// pointer after the prologue's fixed allocation, taken from the frame register
// when the function has one and has set it.
function TSampleModuleTable.FrameBaseOf(const Info: TUnwindInfo; PrologOffset: Cardinal;
  const Ctx: TSampleRegisters): UInt64;
begin
  if Info.FrameRegister = 0 then
    Exit(Ctx.Gpr[REG_RSP]);
  var Established := Ctx.Gpr[Info.FrameRegister] - UInt64(Info.FrameOffset) * 16;
  if (PrologOffset >= Info.SizeOfProlog) or ((Info.Flags and UNW_FLAG_CHAININFO) <> 0) then
    Exit(Established);
  // Inside the prologue: established only once the instruction that sets the
  // frame register has run.
  var Codes := Info.P + 4;
  var Index := 0;
  while Index < Info.CountOfCodes do begin
    var Op := Codes[Index * 2 + 1] and 15;
    if Op = UWOP_SET_FPREG then begin
      if PrologOffset >= Codes[Index * 2] then
        Exit(Established);
      Break;
    end;
    Inc(Index, UnwindCodeSlots(Info.Version, Op, Codes[Index * 2 + 1] shr 4));
  end;
  Result := Ctx.Gpr[REG_RSP];
end;

// Undoes the prologue instructions one UNWIND_INFO describes, newest first.
function TSampleModuleTable.ApplyUnwindCodes(const Info: TUnwindInfo; PrologOffset: Cardinal;
  FrameBase: UInt64; var Ctx: TSampleRegisters; const Stack: TSampleStack;
  var MachineFrame: Boolean): TUnwindStep;
begin
  var Codes := Info.P + 4;
  var Index := 0;
  while Index < Info.CountOfCodes do begin
    var CodeOffset := Codes[Index * 2];
    var Op := Codes[Index * 2 + 1] and 15;
    var OpInfo := Codes[Index * 2 + 1] shr 4;
    var Slots := UnwindCodeSlots(Info.Version, Op, OpInfo);
    var Next := PWord(@Codes[(Index + 1) * 2]);
    Inc(Index, Slots);
    if Index > Info.CountOfCodes then
      Exit(usBadData);
    // Epilogue descriptors of version 2 describe no prologue instruction.
    if (Info.Version >= 2) and ((Op = UWOP_EPILOG) or (Op = UWOP_SPARE_CODE)) then
      Continue;
    if (swrPrologueOffset in FRules) and (PrologOffset < CodeOffset) then
      Continue;

    var At: UInt64;
    case Op of
      UWOP_PUSH_NONVOL: begin
        At := Ctx.Gpr[REG_RSP];
        if not ReadStack64(Stack, At, Ctx.Gpr[OpInfo]) then
          Exit(StackFailure(Stack, At));
        Inc(Ctx.Gpr[REG_RSP], 8);
      end;
      UWOP_ALLOC_LARGE:
        if OpInfo = 0 then
          Inc(Ctx.Gpr[REG_RSP], UInt64(Next^) * 8)
        else
          Inc(Ctx.Gpr[REG_RSP], PCardinal(Next)^);
      UWOP_ALLOC_SMALL:
        Inc(Ctx.Gpr[REG_RSP], UInt64(OpInfo) * 8 + 8);
      UWOP_SET_FPREG:
        if swrFrameRegister in FRules then
          Ctx.Gpr[REG_RSP] := Ctx.Gpr[Info.FrameRegister] - UInt64(Info.FrameOffset) * 16;
      UWOP_SAVE_NONVOL, UWOP_SAVE_NONVOL_FAR: begin
        if not (swrSavedRegisters in FRules) then
          Continue;
        if Op = UWOP_SAVE_NONVOL then
          At := FrameBase + UInt64(Next^) * 8
        else
          At := FrameBase + PCardinal(Next)^;
        if not ReadStack64(Stack, At, Ctx.Gpr[OpInfo]) then
          Exit(StackFailure(Stack, At));
      end;
      UWOP_PUSH_MACHFRAME: begin
        if not (swrMachineFrame in FRules) then
          Continue;
        // A frame the processor (or the kernel, in its image) pushed: return
        // address, CS, flags, old stack pointer, SS -- above an error code
        // when OpInfo is 1.
        At := Ctx.Gpr[REG_RSP] + UInt64(OpInfo) * 8;
        var NewSp: UInt64;
        if (not ReadStack64(Stack, At, Ctx.Pc)) or (not ReadStack64(Stack, At + 24, NewSp)) then
          Exit(StackFailure(Stack, At));
        Ctx.Gpr[REG_RSP] := NewSp;
        MachineFrame := True;
        Inc(FStats.MachineFrames);
      end;
    end;
  end;
  Result := usOk;
end;

function TSampleModuleTable.UnwindPrologue(Module: TSampleModule; Fn: TSampleModule.TRuntimeFunction;
  Info: TUnwindInfo; Rva: Cardinal; FrameBase: UInt64; var Ctx: TSampleRegisters;
  const Stack: TSampleStack; Temp: PByte; out MachineFrame: Boolean): TUnwindStep;
begin
  MachineFrame := False;
  for var Hop := 1 to MAX_CHAIN_HOPS do begin
    // Relative to the entry being applied: for a chained (parent) entry the
    // difference is large or wraps, and every one of its codes applies.
    Result := ApplyUnwindCodes(Info, Rva - Fn.BeginRva, FrameBase, Ctx, Stack, MachineFrame);
    if Result <> usOk then
      Exit;
    if ((Info.Flags and UNW_FLAG_CHAININFO) = 0) or not (swrChainedInfo in FRules) then
      Break;
    Inc(FStats.ChainedUnwinds);
    Move(Info.P[4 + ((Integer(Info.CountOfCodes) + 1) and not 1) * 2], Fn, SizeOf(Fn));
    if (not ResolveIndirect(Module, Fn)) or (not LoadUnwindInfo(Module, Fn.UnwindRva, Temp, Info)) then
      Exit(usBadData);
  end;
  if MachineFrame then
    Exit(usOk);
  Result := UnwindLeaf(Ctx, Stack);
end;

// The return address is on top of the stack: a leaf, the end of an epilogue,
// or a frame whose prologue has been undone.
function TSampleModuleTable.UnwindLeaf(var Ctx: TSampleRegisters; const Stack: TSampleStack): TUnwindStep;
begin
  var At := Ctx.Gpr[REG_RSP];
  if not ReadStack64(Stack, At, Ctx.Pc) then
    Exit(StackFailure(Stack, At));
  Inc(Ctx.Gpr[REG_RSP], 8);
  Result := usOk;
end;

function TSampleModuleTable.UnwindFrame(Module: TSampleModule; var Ctx: TSampleRegisters;
  const Stack: TSampleStack; out MachineFrame: Boolean): TUnwindStep;
var
  InfoTemp: array[0..UNWIND_INFO_MAX - 1] of Byte;
  CodeTemp: array[0..EPILOGUE_WINDOW - 1] of Byte;
  Fn:       TSampleModule.TRuntimeFunction;
  Info:     TUnwindInfo;
begin
  MachineFrame := False;
  var Rva := Cardinal(Ctx.Pc - Module.FBase);
  if not Module.FindFunction(Rva, Fn) then begin
    if not (swrLeaf in FRules) then
      Exit(usBadData);
    Inc(FStats.LeafUnwinds);
    Exit(UnwindLeaf(Ctx, Stack));
  end;
  if (not ResolveIndirect(Module, Fn)) or (not LoadUnwindInfo(Module, Fn.UnwindRva, @InfoTemp, Info)) then
    Exit(usBadData);
  if Info.Version >= 2 then
    Inc(FStats.Version2Unwinds);

  var FrameBase := FrameBaseOf(Info, Rva - Fn.BeginRva, Ctx);
  if swrEpilogue in FRules then begin
    var Code := Module.View(Rva, EPILOGUE_WINDOW, @CodeTemp, False);
    var AdjustLength: Integer;
    if (Code <> nil) and EpilogueLength(Module, Fn, Info, Rva, Code, AdjustLength) then begin
      Inc(FStats.EpilogueUnwinds);
      Exit(UnwindEpilogue(Code, AdjustLength, Ctx, Stack));
    end;
  end;
  Result := UnwindPrologue(Module, Fn, Info, Rva, FrameBase, Ctx, Stack, @InfoTemp, MachineFrame);
end;

function TSampleModuleTable.Walk64(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
  MaxFrames: Integer): TSampleWalk;
var
  Ctx: TSampleRegisters;

  function EndingOf(Step: TUnwindStep): TSampleWalkEnd;
  begin
    case Step of
      usStackCopyEnd: Result := sweStackCopyEnd;
      usStackRange:   Result := sweStackRange;
    else
      Result := sweBadUnwindData;
    end;
  end;

begin
  Result.Count   := 0;
  Result.TopRule := strNone;
  Ctx := Regs;
  var UnknownInARow := 0;
  while True do begin
    Frames[Result.Count] := Ctx.Pc;
    if Result.Count = 0 then
      NoteFrame(0, Ctx.Pc, Ctx.Gpr[REG_RSP], Ctx.Gpr[REG_RBP], True, sfsSeed)
    else
      NoteFrame(Result.Count, Ctx.Pc, Ctx.Gpr[REG_RSP], Ctx.Gpr[REG_RBP], True, sfsUnwound);
    Inc(Result.Count);
    if Result.Count >= MaxFrames then begin
      Result.Ending := sweMaxFrames;
      Exit;
    end;

    var PreviousSp := Ctx.Gpr[REG_RSP];
    var MachineFrame := False;
    var Step: TUnwindStep;
    var Module := FindModule(Ctx.Pc);
    if Module <> nil then begin
      UnknownInARow := 0;
      Step := UnwindFrame(Module, Ctx, Stack, MachineFrame);
    end
    else begin
      // Code the table does not know (a thunk built at run time): the system
      // treats it as a leaf. Once is believed; twice in a row is a stack that
      // has been lost.
      Inc(UnknownInARow);
      if (UnknownInARow > 1) or not (swrLeaf in FRules) then begin
        Result.Ending := sweUnknownCode;
        Exit;
      end;
      Step := UnwindLeaf(Ctx, Stack);
    end;

    if Step <> usOk then begin
      Result.Ending := EndingOf(Step);
      Exit;
    end;
    if Ctx.Pc = 0 then begin
      Result.Ending := sweBottom;
      Exit;
    end;
    // A caller's frame is above its callee's. Only a machine frame may lead
    // anywhere else (another stack).
    if (Ctx.Gpr[REG_RSP] <= PreviousSp) and not MachineFrame then begin
      Result.Ending := sweBadUnwindData;
      Exit;
    end;
  end;
end;

function TSampleModuleTable.SurveyUnwindData(Base: UInt64; out Survey: TSampleUnwindSurvey): Boolean;
var
  Temp: array[0..UNWIND_INFO_MAX - 1] of Byte;
  Info: TUnwindInfo;

  procedure CountCodes;
  begin
    var Codes := Info.P + 4;
    var Index := 0;
    var HasMachineFrame := False;
    var HasSave := False;
    while Index < Info.CountOfCodes do begin
      var Op := Codes[Index * 2 + 1] and 15;
      HasMachineFrame := HasMachineFrame or (Op = UWOP_PUSH_MACHFRAME);
      HasSave := HasSave or (Op = UWOP_SAVE_NONVOL) or (Op = UWOP_SAVE_NONVOL_FAR);
      Inc(Index, UnwindCodeSlots(Info.Version, Op, Codes[Index * 2 + 1] shr 4));
    end;
    if HasMachineFrame then
      Inc(Survey.MachineFrame);
    if HasSave then
      Inc(Survey.SaveNonvol);
  end;

begin
  Survey := Default(TSampleUnwindSurvey);
  EnterCriticalSection(FLock);
  try
    var Module := FindModule(Base);
    if (Module = nil) or (Length(Module.FFuncs) = 0) then
      Exit(False);
    Survey.Functions := Length(Module.FFuncs);
    for var Item in Module.FFuncs do begin
      var Fn := Item;
      if (Fn.UnwindRva and 1) <> 0 then
        Inc(Survey.Indirect);
      if (not ResolveIndirect(Module, Fn)) or (not LoadUnwindInfo(Module, Fn.UnwindRva, @Temp, Info)) then begin
        Inc(Survey.Other);
        Continue;
      end;
      if Info.Version = 1 then
        Inc(Survey.Version1)
      else
        Inc(Survey.Version2);
      if (Info.Flags and UNW_FLAG_CHAININFO) <> 0 then
        Inc(Survey.Chained);
      if Info.FrameRegister <> 0 then
        Inc(Survey.FrameRegister);
      CountCodes;
    end;
    Result := True;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

{ x86 }

// Whether the bytes in front of an address are a near call that ends there.
// Read backwards, so it is a filter and not a proof (docs/
// DAP_DEBUGGER_ARCHITECTURE.md, "Proving a stack word is a return address"):
// it is applied to ONE stack slot that the code path already named, never to
// search a stack for return addresses.
function TSampleModuleTable.CallEndsAt(VA: UInt64): Boolean;
var
  Temp: array[0..7] of Byte;
begin
  var Module := FindModule(VA - 7);
  if (Module = nil) or (VA - Module.FBase > Module.FSize) or (VA - Module.FBase < 7) then
    Exit(False);
  var B := Module.View(Cardinal(VA - Module.FBase) - 7, 7, @Temp, True);
  if B = nil then
    Exit(False);
  // B[7 - n] is the first byte of a candidate n bytes long.
  if (B[2] = $E8) and IsExecutableLocked((VA + PCardinal(@B[3])^) and $FFFFFFFF) then
    Exit(True);                                                  // call rel32
  if (B[5] = $FF) and (((B[6] and $F8) = $D0) or                 // call reg
     (((B[6] and $F8) = $10) and ((B[6] and 7) <> 4) and ((B[6] and 7) <> 5))) then
    Exit(True);                                                  // call [reg]
  if (B[4] = $FF) and ((((B[5] and $F8) = $50) and ((B[5] and 7) <> 4)) or
     ((B[5] = $14) and ((B[6] and 7) <> 5))) then
    Exit(True);                                                  // call [reg+d8], call [sib]
  if (B[3] = $FF) and (B[4] = $54) then
    Exit(True);                                                  // call [sib+d8]
  if (B[1] = $FF) and ((B[2] = $15) or (((B[2] and $F8) = $90) and ((B[2] and 7) <> 4))) then
    Exit(True);                                                  // call [d32], call [reg+d32]
  Result := (B[0] = $FF) and ((B[1] = $94) or ((B[1] = $14) and ((B[2] and 7) = 5)));   // call [sib+d32]
end;

type
  // What one instruction on the path does to ESP and EBP.
  TX86Effect = (
    xeNone,          // nothing the walk cares about
    xePush,          // ESP down by Amount
    xePop,           // ESP up by Amount
    xePushEbp,
    xePopEbp,
    xePopAll,        // popad: EBP from [ESP+8], ESP up by 32
    xeAdjustEsp,     // ESP up by Amount (signed)
    xeEspFromEbp,    // ESP := EBP + Amount
    xeLeave,         // ESP := EBP, then pop EBP
    xeEbpFromEsp,    // EBP := ESP + Amount
    xeEspLost,       // ESP written in a way not followed
    xeEbpLost,       // EBP written in a way not followed
    xeReturn,
    xeCall,          // direct, to Target
    xeCallThroughSlot, // call [Target]: through an import slot
    xeCallUnknown,   // through a register or memory: the callee is not known
    xeBranch,        // conditional, to Target or straight on
    xeJump,          // unconditional, to Target
    xeJumpThroughSlot, // jmp [Target]: an import thunk
    xeFinallyExit,   // dcc32 leaving a `finally` block: pop, then on at Target
    xeStop);         // the path cannot be followed past this

  TX86Step = record
    Effect: TX86Effect;
    Amount: Integer;
    Target: Cardinal;
  end;

// The register a ModRM instruction writes, when it is ESP (4) or EBP (5) and
// the instruction is not one of the forms ClassifyX86 follows; -1 otherwise.
function LostRegisterOf(Op, ModRM: Byte): Integer;
begin
  var Reg := (ModRM shr 3) and 7;
  var Rm := ModRM and 7;
  var Direct := (ModRM shr 6) = 3;
  Result := -1;
  case Op of
    $03, $0B, $13, $1B, $23, $2B, $33, $8B, $8D:
      if Reg in [4, 5] then
        Result := Reg;
    $01, $09, $11, $19, $21, $29, $31, $89, $81, $83, $C1, $D1, $D3, $8F:
      if Direct and (Rm in [4, 5]) then
        Result := Rm;
    $87:
      if Reg in [4, 5] then
        Result := Reg
      else if Direct and (Rm in [4, 5]) then
        Result := Rm;
  end;
end;

function LostEffect(Reg: Integer): TX86Effect; inline;
begin
  case Reg of
    4: Result := xeEspLost;
    5: Result := xeEbpLost;
  else
    Result := xeNone;
  end;
end;

// The instruction at P (Length bytes long, at address VA), reduced to what it
// does to ESP and EBP. P has at least 16 readable bytes.
function ClassifyX86(P: PByte; Length: Integer; VA: Cardinal): TX86Step;
begin
  Result := Default(TX86Step);
  var K := 0;
  while (K < Length) and (P[K] in [$66, $67, $F0, $F2, $F3, $26, $2E, $36, $3E, $64, $65]) do
    Inc(K);
  var Op := P[K];
  var ModRM := P[K + 1];
  var Next := VA + Cardinal(Length);

  case Op of
    $C3:
      Result.Effect := xeReturn;
    $C2: begin
      Result.Effect := xeReturn;
      Result.Amount := PWord(@P[K + 1])^;
    end;
    $55: begin
      Result.Effect := xePushEbp;
      Result.Amount := 4;
    end;
    $5D: begin
      Result.Effect := xePopEbp;
      Result.Amount := 4;
    end;
    $50..$54, $56, $57, $68, $6A, $9C, $06, $0E, $16, $1E: begin
      Result.Effect := xePush;
      Result.Amount := 4;
    end;
    $58..$5B, $5E, $5F, $9D, $07, $17, $1F: begin
      Result.Effect := xePop;
      Result.Amount := 4;
      // dcc32 leaves a `finally` block with `pop eax; jmp eax`: the address
      // popped is the continuation the `try` pushed, and the continuation is
      // the code behind the two jumps of the handler stub that follow
      // (docs/EH_FORMAT_NOTES.md, "The code around an x86 try..finally").
      // During an unwind the same two instructions return to the RTL instead;
      // the path taken here is the routine's own way out, which is what gives
      // its caller.
      if (Op = $58) and (P[K + 1] = $FF) and (P[K + 2] = $E0) and (P[K + 3] = $E9) and
         (P[K + 8] in [$EB, $E9]) then begin
        Result.Effect := xeFinallyExit;
        Result.Target := VA + Cardinal(K) + 8 + 2;
        if P[K + 8] = $E9 then
          Inc(Result.Target, 3);
      end;
    end;
    $60: begin
      Result.Effect := xePush;
      Result.Amount := 32;
    end;
    $61:
      Result.Effect := xePopAll;
    $C9:
      Result.Effect := xeLeave;
    $EB: begin
      Result.Effect := xeJump;
      Result.Target := Next + Cardinal(ShortInt(P[K + 1]));
    end;
    $70..$7F, $E0..$E3: begin
      Result.Effect := xeBranch;
      Result.Target := Next + Cardinal(ShortInt(P[K + 1]));
    end;
    $0F:
      if (ModRM and $F0) = $80 then begin    // jcc rel32
        Result.Effect := xeBranch;
        Result.Target := Next + PCardinal(@P[K + 2])^;
      end;
    $E9: begin
      Result.Effect := xeJump;
      Result.Target := Next + PCardinal(@P[K + 1])^;
    end;
    $E8: begin
      Result.Effect := xeCall;
      Result.Target := Next + PCardinal(@P[K + 1])^;
    end;
    // pop esp, far transfers, int 3, hlt, iret, enter, xchg eax with esp/ebp,
    // mov ebp/esp with an immediate: not followed.
    $5C, $CB, $CA, $CF, $CC, $F4, $EA, $9A, $C8, $94:
      Result.Effect := xeStop;
    $95, $BD:
      Result.Effect := xeEbpLost;
    $BC:
      Result.Effect := xeEspLost;
    $83, $81:
      if ModRM = $C4 then begin               // add esp, imm
        Result.Effect := xeAdjustEsp;
        if Op = $83 then
          Result.Amount := ShortInt(P[K + 2])
        else
          Result.Amount := PInteger(@P[K + 2])^;
      end
      else if ModRM = $EC then begin          // sub esp, imm
        Result.Effect := xeAdjustEsp;
        if Op = $83 then
          Result.Amount := -ShortInt(P[K + 2])
        else
          Result.Amount := -PInteger(@P[K + 2])^;
      end
      else
        Result.Effect := LostEffect(LostRegisterOf(Op, ModRM));
    $8B:
      if ModRM = $E5 then                     // mov esp, ebp
        Result.Effect := xeEspFromEbp
      else if ModRM = $EC then                // mov ebp, esp
        Result.Effect := xeEbpFromEsp
      else
        Result.Effect := LostEffect(LostRegisterOf(Op, ModRM));
    $89:
      if ModRM = $EC then                     // mov esp, ebp
        Result.Effect := xeEspFromEbp
      else if ModRM = $E5 then                // mov ebp, esp
        Result.Effect := xeEbpFromEsp
      else
        Result.Effect := LostEffect(LostRegisterOf(Op, ModRM));
    $8D:
      if (ModRM = $64) and (P[K + 2] = $24) then begin          // lea esp, [esp+d8]
        Result.Effect := xeAdjustEsp;
        Result.Amount := ShortInt(P[K + 3]);
      end
      else if (ModRM = $A4) and (P[K + 2] = $24) then begin     // lea esp, [esp+d32]
        Result.Effect := xeAdjustEsp;
        Result.Amount := PInteger(@P[K + 3])^;
      end
      else if ModRM = $65 then begin                            // lea esp, [ebp+d8]
        Result.Effect := xeEspFromEbp;
        Result.Amount := ShortInt(P[K + 2]);
      end
      else if ModRM = $A5 then begin                            // lea esp, [ebp+d32]
        Result.Effect := xeEspFromEbp;
        Result.Amount := PInteger(@P[K + 2])^;
      end
      else if (ModRM = $6C) and (P[K + 2] = $24) then begin     // lea ebp, [esp+d8]
        Result.Effect := xeEbpFromEsp;
        Result.Amount := ShortInt(P[K + 3]);
      end
      else
        Result.Effect := LostEffect(LostRegisterOf(Op, ModRM));
    $8F:
      if ModRM = $C5 then begin               // pop ebp, long form
        Result.Effect := xePopEbp;
        Result.Amount := 4;
      end
      else if ModRM = $C4 then
        Result.Effect := xeStop
      else begin
        Result.Effect := xePop;
        Result.Amount := 4;
      end;
    $FF:
      case (ModRM shr 3) and 7 of
        2:
          if ModRM = $15 then begin           // call [abs32]
            Result.Effect := xeCallThroughSlot;
            Result.Target := PCardinal(@P[K + 2])^;
          end
          else
            Result.Effect := xeCallUnknown;
        6: begin
          Result.Effect := xePush;
          Result.Amount := 4;
        end;
        4:
          if ModRM = $25 then begin           // jmp [abs32]
            Result.Effect := xeJumpThroughSlot;
            Result.Target := PCardinal(@P[K + 2])^;
          end
          else
            Result.Effect := xeStop;
        3, 5:
          Result.Effect := xeStop;
      end;
  else
    Result.Effect := LostEffect(LostRegisterOf(Op, ModRM));
  end;
end;

type
  // A saved EBP the path itself pushed, and what EBP was then.
  TPushedEbp = record
    Base:   TSampleModule.TX86Base;
    Offset: Integer;
    Kind:   TSampleModule.TEbpKind;
    KBase:  TSampleModule.TX86Base;
    KOfs:   Integer;
  end;

  // Where a code path stands: the next instruction, ESP relative to its value
  // at the start (or to EBP at the start, once the code has loaded ESP from
  // it), and what EBP holds.
  TPathState = record
    VA:        Cardinal;
    EspBase:   TSampleModule.TX86Base;
    EspDelta:  Integer;
    EspKnown:  Boolean;
    // A call passed on the way may have moved ESP by an amount not known.
    Uncertain: Boolean;
    EbpKind:   TSampleModule.TEbpKind;
    EbpBase:   TSampleModule.TX86Base;
    EbpOfs:    Integer;
    Pushed:    array[0..3] of TPushedEbp;
    PushCount: Integer;
    procedure Start(Pc: Cardinal);
    procedure RememberPushedEbp;
    procedure PopIntoEbp(SlotDelta: Integer);
    procedure LoadEspFromEbp(Amount: Integer);
    procedure LoadEbpFromEsp(Amount: Integer);
    function Slot: TSampleModule.TPlanSlot;
  end;

procedure TPathState.Start(Pc: Cardinal);
begin
  Self := Default(TPathState);
  VA       := Pc;
  EspBase  := xbEsp;
  EspKnown := True;
  EbpKind  := ekRegister;
end;

procedure TPathState.RememberPushedEbp;
begin
  if (not EspKnown) or (PushCount > High(Pushed)) then
    Exit;
  Pushed[PushCount].Base   := EspBase;
  Pushed[PushCount].Offset := EspDelta;
  Pushed[PushCount].Kind   := EbpKind;
  Pushed[PushCount].KBase  := EbpBase;
  Pushed[PushCount].KOfs   := EbpOfs;
  Inc(PushCount);
end;

// EBP := the dword at ESP + SlotDelta.
procedure TPathState.PopIntoEbp(SlotDelta: Integer);
begin
  if not EspKnown then begin
    EbpKind := ekUnknown;
    Exit;
  end;
  // A value this path pushed itself is not in the copied stack: it is whatever
  // EBP was then.
  for var I := PushCount - 1 downto 0 do
    if (Pushed[I].Base = EspBase) and (Pushed[I].Offset = SlotDelta) then begin
      EbpKind := Pushed[I].Kind;
      EbpBase := Pushed[I].KBase;
      EbpOfs  := Pushed[I].KOfs;
      Exit;
    end;
  EbpKind := ekSlot;
  EbpBase := EspBase;
  EbpOfs  := SlotDelta;
end;

// ESP := EBP + Amount. Whatever calls did to ESP before no longer matters.
procedure TPathState.LoadEspFromEbp(Amount: Integer);
begin
  case EbpKind of
    ekRegister: begin
      EspBase   := xbEbp;
      EspDelta  := Amount;
      EspKnown  := True;
      Uncertain := False;
    end;
    ekAddress: begin
      EspBase  := EbpBase;
      EspDelta := EbpOfs + Amount;
      EspKnown := True;
    end;
  else
    EspKnown := False;
  end;
end;

// EBP := ESP + Amount.
procedure TPathState.LoadEbpFromEsp(Amount: Integer);
begin
  EbpKind := ekUnknown;
  if not EspKnown then
    Exit;
  EbpKind := ekAddress;
  EbpBase := EspBase;
  EbpOfs  := EspDelta + Amount;
end;

// Where the return address is when the path stands at its `ret`: on top of
// the stack as it stands now.
function TPathState.Slot: TSampleModule.TPlanSlot;
begin
  Result.RetBase   := EspBase;
  Result.RetOffset := EspDelta;
  Result.FpKind    := EbpKind;
  Result.FpBase    := EbpBase;
  Result.FpOffset  := EbpOfs;
end;

function SameSlot(const A, B: TSampleModule.TPlanSlot): Boolean;
begin
  Result := (A.RetBase = B.RetBase) and (A.RetOffset = B.RetOffset) and (A.FpKind = B.FpKind) and
    (A.FpBase = B.FpBase) and (A.FpOffset = B.FpOffset);
end;

// Follows the code from Pc to a `ret` that ends the routine, keeping track of
// where ESP stands and of what EBP holds. Straight on past calls and
// conditional jumps, through unconditional ones; when that way ends without a
// `ret` (a loop, an indirect jump, an instruction not followed), the taken side
// of the conditional jumps met so far is tried, last one first. No instruction
// is followed twice.
//
// A call moves ESP by what its callee removes: for a direct call, and for one
// through an import slot, that is read off the callee's own `ret` (RetPopOf).
// For a call through a register or an object it is not known and taken to be
// nothing; a path that passed such a call is "uncertain", and the other ways
// to a `ret` are then followed too, so that the plan holds up to three
// candidate slots, the certain ones first. Which one is right is decided on a
// stack (StepByCode): the slot must hold a return address.
//
// ResolveCalls False: only the `ret` is looked for (what it removes).
function TSampleModuleTable.DerivePlan(Pc: Cardinal; ResolveCalls: Boolean): TSampleModule.TReturnPlan;
var
  Temp:      array[0..15] of Byte;
  Pending:   array[0..CODE_PATH_MAX_BRANCHES - 1] of TPathState;
  PendingCount: Integer;
  State:     TPathState;
  Seen:      TDictionary<Cardinal, Boolean>;
  AtEntry:   Boolean;
  Found:     TSampleModule.TReturnPlan;

  // A candidate slot; a certain one goes in front of the uncertain ones.
  procedure AddSlot(const Slot: TSampleModule.TPlanSlot; Certain: Boolean);
  begin
    for var I := 0 to Found.Count - 1 do
      if SameSlot(Found.Slots[I], Slot) then
        Exit;
    if Found.Count > High(Found.Slots) then
      Exit;
    var At := Found.Count;
    if Certain then
      At := Found.CertainCount;
    for var I := Found.Count downto At + 1 do
      Found.Slots[I] := Found.Slots[I - 1];
    Found.Slots[At] := Slot;
    Inc(Found.Count);
    if Certain then
      Inc(Found.CertainCount);
  end;

  // What a call does to ESP beyond pushing and popping its return address.
  procedure PassCall(const Effect: TX86Step);
  begin
    var Target := Effect.Target;
    var Known := ResolveCalls and (Effect.Effect <> xeCallUnknown) and (swrCalleePop in FRules);
    if Known and (Effect.Effect = xeCallThroughSlot) then begin
      var SlotModule := FindModule(Target);
      Known := (SlotModule <> nil) and
        SlotModule.ReadRva(Cardinal(Target - SlotModule.FBase), Target, SizeOf(Target));
    end;
    var Removed := -1;
    if Known then
      Removed := RetPopOf(Target);
    if Removed < 0 then
      State.Uncertain := True
    else
      Inc(State.EspDelta, Removed);
  end;

  // The path stands at a `ret`. True when nothing more needs following.
  function AtReturn(RetPop: Integer): Boolean;
  begin
    if not Found.RetFound then begin
      Found.RetFound := True;
      Found.RetPop   := Word(RetPop);
    end;
    // A path that began in front of the frame set-up already has its slot and
    // went on only for what the `ret` removes.
    if AtEntry or not ResolveCalls then
      Exit(True);
    if State.EspKnown then
      AddSlot(State.Slot, not State.Uncertain);
    Result := (Found.CertainCount > 0) or (Found.Count > High(Found.Slots));
  end;

  // One instruction of State. False when the path ends here; Finished when
  // nothing more needs following either.
  function Advance(out Finished: Boolean): Boolean;
  begin
    Finished := False;
    if Seen.ContainsKey(State.VA) then
      Exit(False);
    Seen.Add(State.VA, True);
    var Module := FindModule(State.VA);
    if Module = nil then
      Exit(False);
    var Code := Module.View(Cardinal(State.VA - Module.FBase), SizeOf(Temp), @Temp, False);
    if Code = nil then
      Exit(False);
    var Insn := DecodeX86Insn32(Slice(PByteArray(Code)^, SizeOf(Temp)), SizeOf(Temp), State.VA);
    if Insn.Length <= 0 then
      Exit(False);
    var Effect := ClassifyX86(Code, Insn.Length, State.VA);
    State.VA := State.VA + Cardinal(Insn.Length);
    Result := True;

    case Effect.Effect of
      xeReturn: begin
        Finished := AtReturn(Effect.Amount);
        Result := False;
      end;
      xeStop:
        Result := False;
      xePush:
        Dec(State.EspDelta, Effect.Amount);
      xePop:
        Inc(State.EspDelta, Effect.Amount);
      xePushEbp: begin
        // `push ebp; mov ebp, esp` ahead: the routine has not set its frame up
        // yet, and the return address is on top of the stack as it stands.
        var SetsFrameUp := ((Code[Insn.Length] = $8B) and (Code[Insn.Length + 1] = $EC)) or
          ((Code[Insn.Length] = $89) and (Code[Insn.Length + 1] = $E5));
        if SetsFrameUp and (not AtEntry) and State.EspKnown and ResolveCalls then begin
          AddSlot(State.Slot, not State.Uncertain);
          AtEntry := True;
        end;
        Dec(State.EspDelta, 4);
        State.RememberPushedEbp;
      end;
      xePopEbp: begin
        State.PopIntoEbp(State.EspDelta);
        Inc(State.EspDelta, 4);
      end;
      xePopAll: begin
        State.PopIntoEbp(State.EspDelta + 8);
        Inc(State.EspDelta, 32);
      end;
      xeAdjustEsp:
        Inc(State.EspDelta, Effect.Amount);
      xeEspFromEbp:
        State.LoadEspFromEbp(Effect.Amount);
      xeLeave: begin
        State.LoadEspFromEbp(0);
        State.PopIntoEbp(State.EspDelta);
        Inc(State.EspDelta, 4);
      end;
      xeEbpFromEsp:
        State.LoadEbpFromEsp(Effect.Amount);
      xeEspLost:
        State.EspKnown := False;
      xeEbpLost:
        State.EbpKind := ekUnknown;
      xeCall, xeCallThroughSlot, xeCallUnknown:
        PassCall(Effect);
      xeBranch:
        if PendingCount <= High(Pending) then begin
          Pending[PendingCount] := State;
          Pending[PendingCount].VA := Effect.Target;
          Inc(PendingCount);
        end;
      xeJump:
        State.VA := Effect.Target;
      xeFinallyExit: begin
        Inc(State.EspDelta, Effect.Amount);
        State.VA := Effect.Target;
      end;
      xeJumpThroughSlot: begin
        var SlotModule := FindModule(Effect.Target);
        Result := (SlotModule <> nil) and
          SlotModule.ReadRva(Cardinal(Effect.Target - SlotModule.FBase), State.VA, SizeOf(State.VA));
      end;
    end;
  end;

begin
  Found := Default(TSampleModule.TReturnPlan);
  PendingCount := 0;
  AtEntry := False;
  State.Start(Pc);
  Seen := TDictionary<Cardinal, Boolean>.Create;
  try
    for var Step := 1 to CODE_PATH_MAX_STEPS do begin
      var Finished: Boolean;
      if Advance(Finished) then
        Continue;
      if Finished or (PendingCount = 0) then
        Break;
      Dec(PendingCount);
      State := Pending[PendingCount];
    end;
  finally
    Seen.Free;
  end;
  Result := Found;
end;

// How many bytes of arguments the routine at an address removes when it
// returns (the operand of its `ret`); -1 when no `ret` could be reached. Kept
// per address.
function TSampleModuleTable.CodePathQuality(VA: UInt64): TSampleCodePathQuality;
begin
  EnterCriticalSection(FLock);
  try
    var Plan := PlanFor(Cardinal(VA));
    if Plan.Count = 0 then
      Exit(cpqUndecided);
    if Plan.CertainCount = 0 then
      Exit(cpqUncertain);
    Result := cpqCertain;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TSampleModuleTable.RetPopOf(Target: Cardinal): Integer;
begin
  var Module := FindModule(Target);
  if Module = nil then
    Exit(-1);
  if Module.FRetPops = nil then
    Module.FRetPops := TDictionary<Cardinal, Integer>.Create;
  var Rva := Cardinal(Target - Module.FBase);
  if Module.FRetPops.TryGetValue(Rva, Result) then
    Exit;
  var Plan := DerivePlan(Target, False);
  Result := -1;
  if Plan.RetFound then
    Result := Plan.RetPop;
  // DerivePlan may have looked other modules up; this one is still there.
  Module.FRetPops.AddOrSetValue(Rva, Result);
end;

function TSampleModuleTable.PlanFor(Pc: Cardinal): TSampleModule.TReturnPlan;
begin
  var Module := FindModule(Pc);
  if Module = nil then
    Exit(Default(TSampleModule.TReturnPlan));
  if Module.FPlans = nil then
    Module.FPlans := TDictionary<Cardinal, TSampleModule.TReturnPlan>.Create;
  var Rva := Cardinal(Pc - Module.FBase);
  if Module.FPlans.TryGetValue(Rva, Result) then
    Exit;
  Result := DerivePlan(Pc, True);
  Inc(FStats.CodePathsFollowed);
  if Result.Count = 0 then
    Inc(FStats.CodePathsUndecided);
  if Module.FPlans.Count >= PLAN_CACHE_LIMIT then
    Module.FPlans.Clear;
  Module.FPlans.AddOrSetValue(Rva, Result);
end;

// Unwinds one frame the way its code path says. A slot the path names must
// lie in the frame -- not below its stack pointer -- and hold the address that
// follows a call, in executable code of a module; the first candidate that
// does is taken. When none does the path is not believed and the caller falls
// back on the frame chain. FrameForm: the slot taken is [EBP+4].
function TSampleModuleTable.StepByCode(const Plan: TSampleModule.TReturnPlan; var Frame: TX86Frame;
  const Stack: TSampleStack; out FrameForm: Boolean): Boolean;

  function AddressOf(Base: TSampleModule.TX86Base; Offset: Integer; out VA: Cardinal): Boolean;
  begin
    if Base = xbEbp then begin
      VA := Frame.Ebp + Cardinal(Offset);
      Exit(Frame.EbpKnown);
    end;
    VA := Frame.Esp + Cardinal(Offset);
    Result := True;
  end;

  function TrySlot(const Slot: TSampleModule.TPlanSlot): Boolean;
  begin
    var SlotVA: Cardinal;
    if (not AddressOf(Slot.RetBase, Slot.RetOffset, SlotVA)) or (SlotVA < Frame.Esp) then
      Exit(False);
    var ReturnAddress: Cardinal;
    if (not ReadStack32(Stack, SlotVA, ReturnAddress)) or (ReturnAddress = 0) then
      Exit(False);
    if (FReturnThunk <> 0) and (ReturnAddress = FReturnThunk) then
      MapThunkSlot(Stack, SlotVA, ReturnAddress);
    if (swrSlotValidation in FRules) and
       not (IsExecutableLocked(ReturnAddress) and CallEndsAt(ReturnAddress)) then
      Exit(False);
    if Assigned(FReturnCheck) and not FReturnCheck(ReturnAddress) then
      Exit(False);

    var CallerEbp := Frame.Ebp;
    var Known := Frame.EbpKnown;
    var At: Cardinal;
    case Slot.FpKind of
      ekAddress:
        Known := AddressOf(Slot.FpBase, Slot.FpOffset, CallerEbp);
      ekSlot:
        Known := AddressOf(Slot.FpBase, Slot.FpOffset, At) and ReadStack32(Stack, At, CallerEbp);
      ekUnknown:
        Known := False;
    end;
    Frame.Pc  := ReturnAddress;
    Frame.Esp := SlotVA + 4 + Plan.RetPop;
    Frame.Ebp := CallerEbp;
    Frame.EbpKnown := Known;
    Result := True;
  end;

begin
  FrameForm := False;
  for var I := 0 to Plan.Count - 1 do
    if TrySlot(Plan.Slots[I]) then begin
      FrameForm := (Plan.Slots[I].RetBase = xbEbp) and (Plan.Slots[I].RetOffset = 4);
      Exit(True);
    end;
  Result := False;
end;

// Unwinds one frame by its saved-EBP link: [EBP] is the caller's frame pointer
// and [EBP+4] the return address. False when there is no such link; Ending
// then says whether the chain ended or broke.
function TSampleModuleTable.StepByChain(var Frame: TX86Frame; const Stack: TSampleStack;
  out Ending: TSampleWalkEnd): Boolean;
begin
  Ending := sweBrokenChain;
  var Fp := Frame.Ebp;
  if not Frame.EbpKnown then
    Exit(False);
  if Fp = 0 then begin
    Ending := sweBottom;
    Exit(False);
  end;
  // A frame pointer lies in the frame it belongs to: at or above the stack
  // pointer, 4-byte aligned, and not further away than any real frame.
  if ((Fp and 3) <> 0) or (Fp < Frame.Esp) or (Fp - Frame.Esp > MAX_FRAME_SPAN) then
    Exit(False);
  var ReturnAddress, NextFp: Cardinal;
  if (not ReadStack32(Stack, Fp, NextFp)) or (not ReadStack32(Stack, UInt64(Fp) + 4, ReturnAddress)) then begin
    if StackFailure(Stack, Fp) = usStackCopyEnd then
      Ending := sweStackCopyEnd;
    Exit(False);
  end;
  if ReturnAddress = 0 then begin
    Ending := sweBottom;
    Exit(False);
  end;
  if (FReturnThunk <> 0) and (ReturnAddress = FReturnThunk) then
    MapThunkSlot(Stack, Fp + 4, ReturnAddress);
  if (swrLinkValidation in FRules) and not IsExecutableLocked(ReturnAddress) then
    Exit(False);
  Frame.Pc  := ReturnAddress;
  // Exact unless the routine removes stack arguments when it returns; the
  // check in StepByCode is what a wrong value here runs into.
  Frame.Esp := Fp + 8;
  Frame.Ebp := NextFp;
  Frame.EbpKnown := True;
  Result := True;
end;

// x86: a slot that holds the timing runtime's return thunk stands for the
// program's return address, which the runtime saved when it replaced it: the
// walk goes on to the program's caller, never into the runtime. A slot the
// mapper knows nothing of keeps the thunk, and the checks that follow judge
// it as they judge any address.
procedure TSampleModuleTable.MapThunkSlot(const Stack: TSampleStack; SlotVA: Cardinal; var ReturnAddress: Cardinal);
begin
  if (not (swrReturnThunk in FRules)) or (not Assigned(FReturnMapper)) or (Stack.ThreadId = 0) then
    Exit;
  var Mapped: UInt64 := ReturnAddress;
  if (not FReturnMapper(Stack.ThreadId, SlotVA, Mapped)) or (Mapped = 0) or (Mapped > $FFFFFFFF) then
    Exit;
  ReturnAddress := Cardinal(Mapped);
  Inc(FStats.ThunksMapped);
end;

function TSampleModuleTable.Walk32(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
  MaxFrames: Integer): TSampleWalk;
var
  Frame: TX86Frame;
begin
  Result := Default(TSampleWalk);
  Result.TopRule := strUnproven;
  Frame.Pc  := Cardinal(Regs.Pc);
  Frame.Esp := Cardinal(Regs.Gpr[REG_RSP]);
  Frame.Ebp := Cardinal(Regs.Gpr[REG_RBP]);
  Frame.EbpKnown := True;
  Frames[0] := Frame.Pc;
  NoteFrame(0, Frame.Pc, Frame.Esp, Frame.Ebp, True, sfsSeed);
  Result.Count := 1;
  while True do begin
    if Result.Count >= MaxFrames then begin
      Result.Ending := sweMaxFrames;
      Exit;
    end;
    var ByCode := False;
    var FrameForm := False;
    if (swrCodePath in FRules) and ((Result.Count = 1) or (swrCodePathBelowTop in FRules)) then begin
      ByCode := StepByCode(PlanFor(Frame.Pc), Frame, Stack, FrameForm);
    end;
    if not ByCode then begin
      var Ending: TSampleWalkEnd;
      if not StepByChain(Frame, Stack, Ending) then begin
        // An EBP of zero ends a chain. In the top frame it only says that the
        // routine uses EBP for something else.
        if (Ending = sweBottom) and (Result.Count = 1) then
          Ending := sweBrokenChain;
        Result.Ending := Ending;
        Exit;
      end;
      Inc(Result.FramesByChain);
    end
    else
      Inc(Result.FramesByCode);
    if Result.Count = 1 then begin
      if not ByCode then
        Result.TopRule := strUnproven
      else if FrameForm then
        Result.TopRule := strFrame
      else
        Result.TopRule := strEspSlot;
    end;
    Frames[Result.Count] := Frame.Pc;
    if ByCode then
      NoteFrame(Result.Count, Frame.Pc, Frame.Esp, Frame.Ebp, Frame.EbpKnown, sfsUnwound)
    else
      NoteFrame(Result.Count, Frame.Pc, Frame.Esp, Frame.Ebp, Frame.EbpKnown, sfsLink);
    Inc(Result.Count);
  end;
end;

// One walk; the caller holds the lock.
function TSampleModuleTable.WalkLocked(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
  MaxFrames: Integer): TSampleWalk;
begin
  FDeepest := 0;
  if FIs64 then
    Result := Walk64(Regs, Stack, Frames, MaxFrames)
  else
    Result := Walk32(Regs, Stack, Frames, MaxFrames);
  Result.StackBytesNeeded := FDeepest;
  Inc(FStats.Walks);
  Inc(FStats.Frames, Result.Count);
end;

function TSampleModuleTable.Walk(const Regs: TSampleRegisters; const Stack: TSampleStack; Frames: PUInt64;
  MaxFrames: Integer): TSampleWalk;
begin
  Result := Default(TSampleWalk);
  if MaxFrames <= 0 then begin
    Result.Ending := sweMaxFrames;
    Exit;
  end;
  EnterCriticalSection(FLock);
  try
    Result := WalkLocked(Regs, Stack, Frames, MaxFrames);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TSampleModuleTable.WalkFrames(const Regs: TSampleRegisters; const Stack: TSampleStack;
  Frames: PSampleFrame; MaxFrames: Integer): TSampleWalk;
begin
  Result := Default(TSampleWalk);
  if MaxFrames <= 0 then begin
    Result.Ending := sweMaxFrames;
    Exit;
  end;
  // The walkers write their addresses somewhere; the records are filled
  // beside them, frame by frame.
  var Addresses: TArray<UInt64>;
  SetLength(Addresses, MaxFrames);
  EnterCriticalSection(FLock);
  try
    FDetail := Frames;
    try
      Result := WalkLocked(Regs, Stack, @Addresses[0], MaxFrames);
    finally
      FDetail := nil;
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

function TSampleModuleTable.WalkToArray(const Regs: TSampleRegisters; const Stack: TSampleStack;
  out Outcome: TSampleWalk; MaxFrames: Integer): TArray<UInt64>;
begin
  SetLength(Result, MaxFrames);
  if MaxFrames > 0 then
    Outcome := Walk(Regs, Stack, @Result[0], MaxFrames)
  else
    Outcome := Walk(Regs, Stack, nil, 0);
  SetLength(Result, Outcome.Count);
end;

{ TStackSampler }

constructor TStackSampler.Create(Process: THandle; TargetIs64Bit: Boolean; Modules: TSampleModuleTable;
  StackCopyBytes: NativeUInt);
begin
  inherited Create;
  FProcess := Process;
  FIs64    := TargetIs64Bit;
  FModules := Modules;
  FWow64Suspend := True;
  // A page of its own: GetThreadContext refuses a CONTEXT that is not 16-byte
  // aligned, and the heap promises nothing of the kind.
  FContext := VirtualAlloc(nil, PAGE_BYTES, MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  SetCopyBytes(StackCopyBytes);
end;

destructor TStackSampler.Destroy;
begin
  if FContext <> nil then
    VirtualFree(FContext, 0, MEM_RELEASE);
  if FBuffer <> nil then
    FreeMem(FBuffer);
  inherited;
end;

procedure TStackSampler.SetCopyBytes(Value: NativeUInt);
begin
  if Value < 256 then
    Value := 256;
  FCopyBytes := Value;
  if Value <= FCapacity then
    Exit;
  ReallocMem(FBuffer, Value);
  FCapacity := Value;
end;

function TStackSampler.ReadTargetPointer(VA: UInt64; out Value: UInt64): Boolean;
var
  Got: NativeUInt;
begin
  Value := 0;
  var Width: NativeUInt := 4;
  if FIs64 then
    Width := 8;
  Result := ReadProcessMemory(FProcess, Pointer(VA), @Value, Width, Got) and (Got = Width);
end;

function TStackSampler.DescribeThread(ThreadId: Cardinal; Handle: THandle): TSampleThread;
const
  THREAD_BASIC_INFORMATION_CLASS = 0;
  // ExitStatus + pad 8, TebBaseAddress 8, ClientId 16, AffinityMask 8,
  // Priority + BasePriority 8: any other length is refused.
  THREAD_BASIC_INFORMATION_BYTES = 48;
  TEB32_FROM_TEB64 = $2000;
  TEB_STACK_BASE: array[Boolean] of Cardinal = ($4, $8);
  TEB_SELF: array[Boolean] of Cardinal = ($18, $30);
  TEB_DEALLOCATION_STACK: array[Boolean] of Cardinal = ($E0C, $1478);
var
  Basic: array[0..THREAD_BASIC_INFORMATION_BYTES - 1] of Byte;
begin
  Result := Default(TSampleThread);
  Result.ThreadId := ThreadId;
  Result.Handle   := Handle;
  if NtQueryInformationThread(Handle, THREAD_BASIC_INFORMATION_CLASS, @Basic, SizeOf(Basic), nil) < 0 then
    Exit;
  var Teb := PUInt64(@Basic[8])^;
  if Teb = 0 then
    Exit;
  if not FIs64 then
    Teb := Teb + TEB32_FROM_TEB64;
  // The TEB points at itself; a layout that has moved fails here instead of
  // yielding two plausible numbers.
  var Self_: UInt64;
  if (not ReadTargetPointer(Teb + TEB_SELF[FIs64], Self_)) or (Self_ <> Teb) then
    Exit;
  if not ReadTargetPointer(Teb + TEB_STACK_BASE[FIs64], Result.StackBase) then
    Exit;
  ReadTargetPointer(Teb + TEB_DEALLOCATION_STACK[FIs64], Result.StackFloor);
end;

function TStackSampler.ReadRegisters(Thread: THandle; out Regs: TSampleRegisters): Boolean;
begin
  Regs := Default(TSampleRegisters);
  if FIs64 then begin
    var Context := PContext(FContext);
    Context.ContextFlags := CONTEXT_CONTROL or CONTEXT_INTEGER;
    Result := GetThreadContext(Thread, Context^);
    if not Result then
      Exit;
    Regs.Pc := Context.Rip;
    // Rax, Rcx, Rdx, Rbx, Rsp, Rbp, Rsi, Rdi, R8..R15 follow one another in
    // CONTEXT, in register-number order.
    Move(Context.Rax, Regs.Gpr[0], SizeOf(Regs.Gpr));
    Exit;
  end;
  var Context32 := PWow64Context(FContext);
  Context32.ContextFlags := WOW64_CONTEXT_CONTROL;
  Result := Wow64GetThreadContext(Thread, Context32^);
  if not Result then
    Exit;
  Regs.Pc := Context32.Eip;
  Regs.Gpr[REG_RSP] := Context32.Esp;
  Regs.Gpr[REG_RBP] := Context32.Ebp;
end;

function TStackSampler.SuspendTarget(Thread: THandle): Boolean;
begin
  if (not FIs64) and FWow64Suspend then
    Exit(Wow64SuspendThread(Thread) <> DWORD(-1));
  Result := SuspendThread(Thread) <> DWORD(-1);
end;

function TStackSampler.Capture(const Thread: TSampleThread; out Shot: TSampleShot; Timing: PSampleTiming): Boolean;
var
  T0, T1, T2, T3, T4: Int64;
  Got: NativeUInt;
begin
  Shot := Default(TSampleShot);
  T0 := 0;
  T1 := 0;
  T2 := 0;
  T3 := 0;
  T4 := 0;
  if Timing <> nil then
    QueryPerformanceCounter(T0);
  if not SuspendTarget(Thread.Handle) then begin
    Shot.Outcome := smoSuspendFailed;
    Exit(False);
  end;
  try
    if Timing <> nil then
      QueryPerformanceCounter(T1);
    // Reading the context is also what waits for the suspension to take hold.
    if not ReadRegisters(Thread.Handle, Shot.Regs) then begin
      Shot.Outcome := smoContextFailed;
      Exit(False);
    end;
    if Timing <> nil then
      QueryPerformanceCounter(T2);

    var Sp := Shot.Regs.Sp;
    var Wanted := FCopyBytes;
    if Thread.StackBase <> 0 then begin
      if (Sp >= Thread.StackBase) or (Sp < Thread.StackFloor) then begin
        Shot.Outcome := smoSpOutsideStack;
        Inc(FDiscarded);
        Exit(False);
      end;
      Shot.StackInUse := Thread.StackBase - Sp;
      if Shot.StackInUse < Wanted then
        Wanted := Shot.StackInUse;
    end;
    Got := 0;
    // A short read is still a stack: without known bounds the copy may run
    // into the end of the committed region.
    if (not ReadProcessMemory(FProcess, Pointer(Sp), FBuffer, Wanted, Got)) and (Got = 0) then begin
      Shot.Outcome := smoStackReadFailed;
      Exit(False);
    end;
    Shot.Stack.BaseVA  := Sp;
    Shot.Stack.Data    := FBuffer;
    Shot.Stack.Size    := Got;
    Shot.Stack.LimitVA := Thread.StackBase;
    Shot.Stack.ThreadId := Thread.ThreadId;
    Shot.Outcome := smoCaptured;
    Result := True;
  finally
    if Timing <> nil then
      QueryPerformanceCounter(T3);
    ResumeThread(Thread.Handle);
    if Timing <> nil then begin
      QueryPerformanceCounter(T4);
      Timing.Suspend := T1 - T0;
      Timing.Context := T2 - T1;
      Timing.Copy    := T3 - T2;
      Timing.Resume  := T4 - T3;
      Timing.Walk    := 0;
    end;
  end;
end;

function TStackSampler.WalkCaptured(var Shot: TSampleShot; Frames: PUInt64; MaxFrames: Integer;
  Timing: PSampleTiming): TSampleWalk;
var
  T0, T1: Int64;
begin
  if Timing <> nil then
    QueryPerformanceCounter(T0);
  if Assigned(FPcMapper) then
    FPcMapper(Shot.Regs.Pc, Shot.Regs.Gpr[4]);
  Result := FModules.Walk(Shot.Regs, Shot.Stack, Frames, MaxFrames);
  Shot.Walk := Result;
  if Timing = nil then
    Exit;
  QueryPerformanceCounter(T1);
  Timing.Walk := T1 - T0;
end;

function TStackSampler.Sample(const Thread: TSampleThread; Frames: PUInt64; MaxFrames: Integer;
  out Shot: TSampleShot; Timing: PSampleTiming): Boolean;
begin
  Result := Capture(Thread, Shot, Timing);
  if Result then
    WalkCaptured(Shot, Frames, MaxFrames, Timing);
end;

end.
