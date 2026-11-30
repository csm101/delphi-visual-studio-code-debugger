unit CountingPatches;

// The counting half of the map of patched bytes (docs/PROFILER_COVERAGE_PLAN.md,
// "Line probes", increment 10; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting
// probes"). CodePatchMap.pas keeps the one-shot $CC probes; this unit keeps the
// probes that survive their own hit: a retargeted call, a jump and the call
// form (CountingProbeForms.pas chooses which, from the routine analysis).
//
// A SITE is the address a patch goes to; its SPAN the program's bytes the patch
// takes over there (the displaced run, or the call instruction). The patch
// writes at most five bytes, or the length of a call through memory, and leads
// to a TRAMPOLINE allocated near the module:
//
//   jump           T:  payload | displaced run, re-based | jmp S + n
//   call form      T:  mov [rsp], lo(T+16); mov [rsp+4], hi(T+16); ret
//                      payload | displaced run, re-based | jmp S + n
//   retargeted     T:  payload | jmp callee  (or jmp through the call's operand)
//   entered        $CC at the site; T: the instruction re-based | jmp S + n,
//                  or no trampoline at all (stepped in place). The debugger
//                  counts each pass (CountEntered) and sends the thread to T.
//
// The payload is an atomic increment of the site's counter with the flags
// saved around it: `pushf; lock inc qword [counter]; popf` on x64, a 64-bit
// `lock add` / `lock adc` pair on x86. It keeps nothing below the stack
// pointer, so a thread the debugger hijacks there (a synthetic call) resumes
// intact. The flags are always saved: nothing here proves them dead.
//
// What the table owns about every site:
//
//   * the program's bytes of the span, so that readers of code are shown the
//     program (Overlay) and the restore can put them back after comparing;
//   * the bytes it wrote, so that a restore compares before it writes, per
//     span: a span no longer wholly the patch's is left alone (lost);
//   * the trampoline and, for every instruction boundary in it, the program's
//     address it stands for and what a thread's stack pointer must be given
//     there (MapAddress): a fault, a stop, a single step or a stack walk in a
//     trampoline is shown, and sent back, as the program's own address;
//   * the counter, read in bulk per pool (Counts), kept by (result key, line
//     record) across unloads.
//
// Trampolines and counters are never freed while the process lives: a thread
// or a hooking library may still pass through one after its site was taken
// away. A pool is one reservation near the module: 192 KB of code, 64 KB of
// counters.
//
// The sites of routine and line timing (TimingProbeForms.pas) are sites of the
// same table (InstallTiming): their payload is `push id; call [slot]` into the
// timing runtime instead of a counter, through the pool's three slots (entry,
// exit, line). An entry or a line site may be a retargeted call.
//
// The unit knows no engine class and no process handle. Memory comes through
// callbacks; what only the live process knows at the moment of the write
// (rule 5 of the jump rule: breakpoints, thread positions, tombstones) comes in
// a TCountingLiveState. Every method runs on the thread that pumps the debug
// events, except MapAddress, which takes the table's lock and may be called
// from any thread.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils, System.Generics.Collections, System.Generics.Defaults, System.SyncObjs,
  Disassembler, InsnRelocator, CodePatchMap, CountingProbeForms, TimingProbeForms;

const
  /// <summary>Code bytes of one pool.</summary>
  COUNTING_POOL_CODE = $30000;
  /// <summary>Counter bytes of one pool: 8192 counters of eight bytes.</summary>
  COUNTING_POOL_DATA = $10000;
  /// <summary>One pool, as reserved.</summary>
  COUNTING_POOL_SIZE = COUNTING_POOL_CODE + COUNTING_POOL_DATA;

type
  /// <summary>Reserves and commits read-write memory in the target.</summary>
  /// <param name="Pivot">The address the memory should be as near to as
  /// possible (the module's base).</param>
  /// <param name="Lo">Lowest acceptable start.</param>
  /// <param name="Hi">Highest acceptable END (start + size).</param>
  /// <param name="Size">Bytes.</param>
  /// <param name="Base">The start.</param>
  /// <returns>False when nothing could be had in the range.</returns>
  TCountingAlloc = reference to function(Pivot, Lo, Hi: UInt64; Size: NativeUInt; out Base: UInt64): Boolean;

  /// <summary>Sets the protection of target memory: execute-read when
  /// <c>Executable</c>, read-write otherwise.</summary>
  TCountingProtect = reference to function(VA: UInt64; Size: NativeUInt; Executable: Boolean): Boolean;

  /// <summary>How the table reaches the target.</summary>
  TCountingMemory = record
    /// <summary>Raw read, code write (the protection made writable for the
    /// write and given back), region query.</summary>
    Code: TCodePatchMemory;
    /// <summary>Allocation near a module.</summary>
    Alloc: TCountingAlloc;
    /// <summary>Protection.</summary>
    Protect: TCountingProtect;
  end;

  /// <summary>Whether a byte of ours (a breakpoint, a probe) was ever at an
  /// address in this mapping.</summary>
  TCountingHeldAByte = reference to function(VA: UInt64): Boolean;
  /// <summary>Every breakpoint record planted at an address saves this byte
  /// as the program's from now on.</summary>
  TCountingSetBreakpointByte = reference to procedure(VA: UInt64; NewByte: Byte);
  /// <summary>Moves a thread's program counter.</summary>
  TCountingSetThreadPc = reference to procedure(ThreadId: Cardinal; Pc: UInt64);

  /// <summary>What the live process says at the moment of a write.</summary>
  TCountingLiveState = record
    /// <summary>The program's bytes: breakpoints and one-shot probes taken out.</summary>
    ProgramRead: TCodePatchRead;
    /// <summary>The planted breakpoint records: address, and the byte saved.</summary>
    Breakpoints: TArray<TCodePatchForeignByte>;
    /// <summary>Every thread, and its program counter (same index).</summary>
    ThreadIds: TArray<Cardinal>;
    /// <summary>See <c>ThreadIds</c>.</summary>
    ThreadPcs: TArray<UInt64>;
    /// <summary>Tombstones of the breakpoints and one-shot probes.</summary>
    HeldAByte: TCountingHeldAByte;
    /// <summary>Tells the breakpoint records of a site their new saved byte.</summary>
    SetBreakpointByte: TCountingSetBreakpointByte;
    /// <summary>Moves a thread out of a span whose bytes go back.</summary>
    SetThreadPc: TCountingSetThreadPc;
    /// <summary>False refuses the call form (a process with hardware shadow
    /// stacks: a return to an address no call pushed is a fault there).</summary>
    AllowCallForm: Boolean;
  end;

  /// <summary>Where a thread standing at an address of ours stands for the
  /// program (<c>TCountingPatchTable.MapAddressFully</c>).</summary>
  TCountingMapping = record
    /// <summary>The program's address.</summary>
    OriginalVA: UInt64;
    /// <summary>Bytes to add to the thread's stack pointer for the program's.</summary>
    StackAdjust: Integer;
    /// <summary>The first byte of a copied instruction: the program itself can
    /// stand there (not the head of a trampoline, not inside an expanded
    /// branch, not the continuation).</summary>
    AtInstructionStart: Boolean;
    /// <summary>Inside a payload, between its <c>pushf</c> and its
    /// <c>popf</c>: the program's flags are at the thread's stack pointer, and
    /// the flags register holds what the payload made of them.</summary>
    FlagsOnStack: Boolean;
  end;

  /// <summary>The counting probes of one debugged process.</summary>
  TCountingPatchTable = class
  private type
    TPos = packed record
      Offset: Word;
      Delta:  Integer;
      Adjust: Byte;
      // The first byte of a copied instruction: a thread here stands where the
      // program stands before that instruction. False in the head, inside an
      // expanded branch and at the continuation.
      AtStart: Boolean;
      // Between the payload's pushf and popf: the program's flags are on the
      // stack, at the thread's stack pointer.
      FlagsSaved: Boolean;
    end;

    TPool = class
      Base:      UInt64;
      Is64:      Boolean;
      CodeUsed:  Integer;
      DataUsed:  Integer;
      // Code appended since the last flush, which starts at FlushedTo.
      Pending:   TBytes;
      PendingLen: Integer;
      FlushedTo: Integer;
      // Timing: the three slots the payloads call through (the entry, the exit
      // and the line stub), in the data half; 0 until the first timing site of
      // the pool.
      TimingSlots: UInt64;
    end;

    TSite = class
      LineRva:    Cardinal;
      SiteRva:    Cardinal;
      Form:       TCountingForm;
      State:      TCountingSiteState;
      Span:       Byte;
      Written:    Byte;
      Saved:      array[0..COUNTING_MAX_SPAN - 1] of Byte;
      Patch:      array[0..COUNTING_MAX_SPAN - 1] of Byte;
      Trampoline: UInt64;
      TrampLen:   Word;
      CopyOffset: Word;
      Counter:    UInt64;
      // The counter's value as last read: what is reported once the process
      // memory is gone. For the $CC-entered form the debugger's own count.
      LastCount:  UInt64;
      // What a clear took as zero, and the value at the start of a pause:
      // the count reported is LastCount (PauseMark while paused) - Baseline.
      Baseline:   UInt64;
      PauseMark:  UInt64;
      // $CC-entered: the program's byte is in the target for a pass stepped
      // in place.
      Away:       Boolean;
      // Withdrawn with the collection (not for a fault, a breakpoint in the
      // span or a write over it): a later request may install it again.
      Reusable:   Boolean;
      // A timing site (an entry, an exit or a line of a timed routine): no
      // counter, its payload calls the timing runtime with TimingId.
      Timing:     Boolean;
      TimingKind: TTimingSiteKind;
      TimingId:   Cardinal;
      TimingPayloadAt: Word;      // offset of the payload in the trampoline
      Positions:  TArray<TPos>;
    end;

    TModule = class
      Key:    string;
      Base:   UInt64;
      Size:   UInt64;
      Is64:   Boolean;
      Sites:  TObjectList<TSite>;
      // Sorted by SiteRva.
      BySite: TArray<TSite>;
      constructor Create;
      destructor Destroy; override;
      function IndexAtOrBefore(Rva: Cardinal): Integer;
    end;

    TTrampRef = record
      Start:  UInt64;
      Len:    Word;
      Site:   TSite;
      Module: TModule;
    end;

    TPendingWrite = record
      Site:   TSite;
      Module: TModule;
      UnderBreakpoint: Boolean;
    end;
  private
    FMemory:   TCountingMemory;
    FLock:     TCriticalSection;
    FModules:  TObjectList<TModule>;
    FPools:    TObjectList<TPool>;
    FTramps:   TArray<TTrampRef>;
    FKept:     TObjectDictionary<string, TDictionary<Cardinal, UInt64>>;
    // Line records whose kept count is a lower bound (StoppedCounting).
    FKeptInexact: TObjectDictionary<string, TDictionary<Cardinal, Boolean>>;
    FInstalled: array[TCountingForm] of Integer;
    FWithdrawn: Integer;
    FLost:      Integer;
    FFaults:    Integer;
    FSteps:     Integer;
    FPoolBytes: UInt64;
    FTrampBytes: UInt64;
    FExamined:  Int64;
    // Sites of every form, and of the $CC-entered form, in mappings that are
    // still there: what Active and HasEntered answer.
    FSiteCount:    Integer;
    FEnteredCount: Integer;
    FEnteredPasses: Int64;
    FPaused:    Boolean;
    procedure MarkLost(Site: TSite);
    function  BuildEnteredSite(Module: TModule; const Plan: TCountingFormChoice; const Prog: TBytes): TSite;
    function  EnteredSite(VA: UInt64; out Module: TModule): TSite;
    function  Recorded(Site: TSite): UInt64;
    function  Reinstall(Module: TModule; Site: TSite; const Live: TCountingLiveState): TCountingSiteRefusal;
    function  ModuleAt(Base: UInt64): TModule;
    function  ModuleHolding(VA: UInt64): TModule;
    function  FindSite(Module: TModule; Rva: Cardinal): TSite;
    function  OverlapsASite(Module: TModule; Rva: Cardinal; Span: Integer): Boolean;
    function  NewPool(Module: TModule): TPool;
    function  PoolFor(Module: TModule; HeadLen, Total: Integer; const Relocation: TRelocation;
      SiteJumpEnd: UInt64): TPool;
    function  FitsAt(T: UInt64; Module: TModule; HeadLen, Total: Integer; const Relocation: TRelocation;
      SiteJumpEnd: UInt64): Boolean;
    function  FlushPools: Boolean;
    function  BuildSite(Module: TModule; const Plan: TCountingFormChoice; const Live: TCountingLiveState;
      out Refusal: TCountingSiteRefusal): TSite;
    function  TimingSlotsOf(Pool: TPool; const Handlers: TTimingHandlers): Boolean;
    function  BuildTimingSite(Module: TModule; const Request: TTimingSiteRequest; const Handlers: TTimingHandlers;
      const Live: TCountingLiveState; out Refusal: TCountingSiteRefusal): TSite;
    function  CheckLive(Module: TModule; const Plan: TCountingFormChoice; const Live: TCountingLiveState;
      const Prog: TBytes): TCountingSiteRefusal;
    procedure WriteSites(const Pending: TArray<TPendingWrite>; const Live: TCountingLiveState;
      var Outcome: TCountingArmOutcome);
    procedure RegisterSites(Module: TModule; const Fresh: TArray<TSite>);
    procedure RestoreSites(Module: TModule; const Sites: TArray<TSite>; const Live: TCountingLiveState;
      Reusable: Boolean; var Outcome: TCountingDisarmOutcome);
    procedure ReadCounters(Module: TModule);
    procedure KeepCounts(Module: TModule);
    procedure DropModule(Module: TModule);
    function  LookupTrampoline(VA: UInt64; out Ref: TTrampRef): Boolean;
    procedure OverlayLocked(VA: UInt64; Buf: Pointer; Size: NativeUInt; const BreakpointAt: TCountingHeldAByte);
    procedure OverlayEntered(Site: TSite; At: PByte; KeepFirst: Boolean);
    class function BreakpointAt(const Sorted: TArray<TCodePatchForeignByte>; VA: UInt64;
      out OrigByte: Byte): Boolean; static;
    class function AnyBreakpointIn(const Sorted: TArray<TCodePatchForeignByte>; Lo, Hi: UInt64): Boolean; static;
  public
    /// <summary>An empty table.</summary>
    /// <param name="Memory">How the target is reached.</param>
    /// <exception cref="EArgumentNilException">A callback is missing.</exception>
    constructor Create(const Memory: TCountingMemory);
    destructor Destroy; override;
    /// <summary>Whether any site was ever installed in a mapping that is still
    /// there: False costs a breakpoint event, a read or a step one comparison.</summary>
    function Active: Boolean;
    /// <summary>Sites installed now.</summary>
    function InstalledCount: Integer;
    /// <summary>Whether the table holds the module mapped at an address (its
    /// sites were installed in this mapping, whatever became of them).</summary>
    /// <param name="Base">Load address.</param>
    function HoldsModule(Base: UInt64): Boolean;
    /// <summary>Installs a counting probe for each plan with a form.</summary>
    /// <remarks>The process must be stopped or its threads held. Trampolines
    /// are written first, then the sites, in runs.</remarks>
    /// <param name="Key">Result key of the module.</param>
    /// <param name="Base">Load address.</param>
    /// <param name="Size">Size of its image.</param>
    /// <param name="Is64">True for 64-bit code.</param>
    /// <param name="Plans">The forms chosen by the routine analysis.</param>
    /// <param name="Live">The live state.</param>
    /// <param name="Outcome">What was done.</param>
    /// <returns>False when the module is held under another key or size with
    /// sites installed: nothing done.</returns>
    function Install(const Key: string; Base, Size: UInt64; Is64: Boolean; const Plans: TArray<TCountingFormChoice>;
      const Live: TCountingLiveState; out Outcome: TCountingArmOutcome): Boolean;
    /// <summary>Installs the entry and exit sites of timed routines
    /// (TimingProbeForms.pas): the same pools, checks, writes and address map
    /// as a counting site; the payload calls the timing runtime instead of
    /// counting.</summary>
    /// <remarks>The process must be stopped or its threads held. A site
    /// withdrawn with an earlier collection comes back in place when its bytes
    /// are still the program's.</remarks>
    /// <param name="Key">Result key of the module.</param>
    /// <param name="Base">Load address.</param>
    /// <param name="Size">Size of its image.</param>
    /// <param name="Is64">True for 64-bit code.</param>
    /// <param name="Requests">The sites.</param>
    /// <param name="Handlers">The runtime's stubs.</param>
    /// <param name="Live">The live state.</param>
    /// <param name="Outcome">What was done.</param>
    /// <returns>False when the module is held under another key or size with
    /// sites installed: nothing done.</returns>
    function InstallTiming(const Key: string; Base, Size: UInt64; Is64: Boolean;
      const Requests: TArray<TTimingSiteRequest>; const Handlers: TTimingHandlers;
      const Live: TCountingLiveState; out Outcome: TCountingArmOutcome): Boolean;
    /// <summary>Takes installed sites away, comparing every span before it is
    /// given back. Threads standing inside a span are moved to its site.</summary>
    /// <param name="Base">Load address of one module; 0 for all.</param>
    /// <param name="Live">The live state.</param>
    /// <returns>What was done.</returns>
    function Withdraw(Base: UInt64; const Live: TCountingLiveState): TCountingDisarmOutcome; overload;
    /// <summary>The same, for the sites of one kind: counting sites (False) or
    /// timing sites (True).</summary>
    function Withdraw(Base: UInt64; const Live: TCountingLiveState; TimingSites: Boolean): TCountingDisarmOutcome;
      overload;
    /// <summary>Timing sites installed now.</summary>
    function TimingInstalledCount: Integer;
    /// <summary>Takes ONE site away.</summary>
    /// <param name="SiteVA">The site.</param>
    /// <param name="Live">The live state.</param>
    /// <returns>True when its bytes went back.</returns>
    function WithdrawSite(SiteVA: UInt64; const Live: TCountingLiveState): Boolean;
    /// <summary>The installed site whose span holds an address strictly after
    /// its first byte.</summary>
    /// <param name="VA">The address.</param>
    /// <param name="SiteVA">The site.</param>
    /// <returns>False when there is none.</returns>
    function SiteWithInterior(VA: UInt64; out SiteVA: UInt64): Boolean;
    /// <summary>Whether a site of the table ever owned a byte at an address in
    /// a mapping that is still there.</summary>
    /// <param name="VA">The address.</param>
    function OwnedAByte(VA: UInt64): Boolean;
    /// <summary>Maps an address in a trampoline, or inside the bytes a patch
    /// wrote, to the program's address it stands for. Any thread.</summary>
    /// <param name="VA">The address.</param>
    /// <param name="OriginalVA">The program's address.</param>
    /// <param name="StackAdjust">What to add to the stack pointer.</param>
    /// <returns>False when the address is none of ours.</returns>
    function MapAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer): Boolean; overload;
    /// <summary>The same, and whether the address is the first byte of a
    /// copied instruction: a place the program itself can stand at (not the
    /// head of the trampoline, not inside an expanded branch, not the
    /// continuation).</summary>
    function MapAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer;
      out AtInstructionStart: Boolean): Boolean; overload;
    /// <summary>The same, with everything the table knows about the place:
    /// whether the program's flags are on the thread's stack there (inside a
    /// payload). Any thread.</summary>
    /// <param name="VA">The address.</param>
    /// <param name="Mapping">Where it stands for the program.</param>
    /// <returns>False when the address is none of ours.</returns>
    function MapAddressFully(VA: UInt64; out Mapping: TCountingMapping): Boolean;
    /// <summary>For tests: the lock <c>MapAddress</c>, <c>Overlay</c> and every
    /// change of a site's state hold.</summary>
    property Lock: TCriticalSection read FLock;
    /// <summary>Whether an address lies in a trampoline (not in a site).</summary>
    /// <param name="VA">The address.</param>
    /// <param name="SiteVA">The site the trampoline belongs to.</param>
    function InTrampoline(VA: UInt64; out SiteVA: UInt64): Boolean;
    /// <summary>Replaces, in a buffer read raw from the target with every
    /// planted breakpoint already replaced by its saved byte, the bytes of
    /// every installed span with the program's. A span whose bytes are not the
    /// patch's any more is the program's: shown as it is, and given up.</summary>
    /// <param name="VA">Address the buffer was read from.</param>
    /// <param name="Buf">The bytes.</param>
    /// <param name="Size">How many.</param>
    /// <param name="BreakpointAt">For a buffer in which planted breakpoints
    /// were NOT replaced (a reader of data shows them): whether one is planted
    /// at an address. Its $CC on a site's first byte is then left as it is.
    /// Nil when the breakpoints were replaced.</param>
    procedure Overlay(VA: UInt64; Buf: Pointer; Size: NativeUInt; const BreakpointAt: TCountingHeldAByte = nil);
    /// <summary>Whether an installed site owns a byte at an address: the span
    /// of every site in the target now. A one-shot $CC there would sit in a
    /// patch, or in bytes that never run while the patch is in.</summary>
    /// <param name="VA">The address.</param>
    function SpanHolds(VA: UInt64): Boolean;
    /// <summary>The installed sites whose spans a range of addresses touches:
    /// what has to be taken away before the debugger writes there for the
    /// user (a write into a displaced instruction would otherwise never run).</summary>
    /// <param name="VA">First address.</param>
    /// <param name="Size">Bytes.</param>
    /// <returns>The sites.</returns>
    function SitesTouching(VA: UInt64; Size: NativeUInt): TArray<UInt64>;
    /// <summary>The counts of a result key: live counters plus kept counts.</summary>
    /// <param name="Key">The key.</param>
    /// <returns>Ascending by line record.</returns>
    function Counts(const Key: string): TArray<TCountingProbeCount>;
    /// <summary>Reads every live counter now, so that the counts survive the
    /// process memory.</summary>
    procedure ReadAllCounters;
    /// <summary>The sites of a module.</summary>
    /// <param name="Base">Load address.</param>
    function Sites(Base: UInt64; IncludeTiming: Boolean = False): TArray<TCountingSiteInfo>;
    /// <summary>The module at an address is gone: its counts are kept, its
    /// sites dropped without writing. Its trampolines stay allocated.</summary>
    /// <param name="Base">Load address.</param>
    procedure ModuleUnloaded(Base: UInt64);
    /// <summary>The process is gone: everything is dropped, the counts kept.</summary>
    procedure ProcessGone;
    /// <summary>Whether a site of the <c>$CC</c>-entered form was installed in
    /// a mapping that is still there: False costs a breakpoint event one
    /// comparison.</summary>
    function HasEntered: Boolean; inline;
    /// <summary>The installed <c>$CC</c>-entered site at an address.</summary>
    /// <param name="VA">The address of the trap.</param>
    /// <param name="Copy">Where its copy of the instruction is; 0 when the
    /// instruction is stepped in place.</param>
    /// <param name="Away">The program's byte is in the target now (a pass in
    /// place is under way).</param>
    /// <returns>False when no such site is installed there.</returns>
    function EnteredSiteAt(VA: UInt64; out Copy: UInt64; out Away: Boolean): Boolean;
    /// <summary>Whether a <c>$CC</c>-entered site ever held its byte at an
    /// address in a mapping that is still there, whatever became of it: a
    /// trap from there was raised by a byte of ours.</summary>
    /// <param name="VA">The address.</param>
    function EnteredHeldAnInt3(VA: UInt64): Boolean;
    /// <summary>One pass through the <c>$CC</c>-entered site at an address.</summary>
    /// <param name="VA">The site.</param>
    procedure CountEntered(VA: UInt64);
    /// <summary>Puts the program's byte back at a <c>$CC</c>-entered site for
    /// one pass in place (compared first: a byte that is not our <c>$CC</c>
    /// is left alone). The process must be stopped or its threads held.</summary>
    /// <param name="VA">The site.</param>
    /// <returns>True when the program's byte is in the target now.</returns>
    function TakeEnteredByteAway(VA: UInt64): Boolean;
    /// <summary>Writes the <c>$CC</c> of an installed site back after a pass
    /// in place (compared first). Nothing for a site whose byte is not away.</summary>
    /// <param name="VA">The site.</param>
    procedure PutEnteredByteBack(VA: UInt64);
    /// <summary>Reads every counter and takes its value as the new zero; the
    /// counts of mappings that are gone are forgotten. A clear, and the start
    /// of a collection.</summary>
    procedure ClearCounts;
    /// <summary>From now on the counts stand still: what the counters gain
    /// until <c>ResumeCounts</c> is not reported.</summary>
    procedure PauseCounts;
    /// <summary>Ends a pause: what the counters gained during it is left out
    /// for good.</summary>
    procedure ResumeCounts;
    /// <summary>Whether the counts are paused.</summary>
    function CountsPaused: Boolean;
    /// <summary>Counts a fault sent back from a trampoline.</summary>
    procedure CountFaultRedirected;
    /// <summary>Counts a single step that landed in a trampoline.</summary>
    procedure CountStepThrough;
    /// <summary>Counters.</summary>
    function Stats: TCountingPatchStats;
  end;

implementation

uses
  System.Math, System.Diagnostics, InsnRelocatorCheck;

const
  INT3 = $CC;
  // x64: pushfq (1); lock inc qword ptr [rip+d32] (8: F0 48 FF 05 d32); popfq (1)
  PAYLOAD64_LEN = 10;
  // x86: pushfd; lock add dword ptr [c], 1; lock adc dword ptr [c+4], 0; popfd
  PAYLOAD32_LEN = 18;
  // x64 call form: mov dword ptr [rsp], lo; mov dword ptr [rsp+4], hi; ret
  CALLFORM_PROLOGUE_LEN = 16;
  MAX_GAP = $1000;
  MAX_RUN = $10000;
  // A pool must lie where every site of its module reaches it with a rel32,
  // and it every target in the module: within 2 GB of both ends, with room.
  REACH = UInt64($7FF00000);

{ TCountingPatchTable.TModule }

constructor TCountingPatchTable.TModule.Create;
begin
  inherited Create;
  Sites := TObjectList<TSite>.Create(True);
end;

destructor TCountingPatchTable.TModule.Destroy;
begin
  Sites.Free;
  inherited;
end;

function TCountingPatchTable.TModule.IndexAtOrBefore(Rva: Cardinal): Integer;
begin
  var Lo := 0;
  var Hi := Length(BySite);
  while Lo < Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if BySite[Mid].SiteRva <= Rva then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  Result := Lo - 1;
end;

{ helpers }

procedure PutU32(var Buf: TBytes; Offset: Integer; Value: Cardinal);
begin
  Move(Value, Buf[Offset], 4);
end;

// rel32 of an instruction ending at NextAddress to Target; False when it does
// not reach (64-bit code) -- 32-bit code wraps at 4 GB and always reaches.
function Rel32(Is64: Boolean; NextAddress, Target: UInt64; out Value: Cardinal): Boolean;
begin
  {$IFOPT Q+}{$DEFINE CP_RESTORE_Q}{$Q-}{$ENDIF}
  {$IFOPT R+}{$DEFINE CP_RESTORE_R}{$R-}{$ENDIF}
  var Delta := Int64(Target - NextAddress);
  Value := Cardinal(Delta);
  {$IFDEF CP_RESTORE_R}{$R+}{$UNDEF CP_RESTORE_R}{$ENDIF}
  {$IFDEF CP_RESTORE_Q}{$Q+}{$UNDEF CP_RESTORE_Q}{$ENDIF}
  if not Is64 then
    Exit(True);
  Result := (Delta >= Low(Integer)) and (Delta <= High(Integer));
end;

function PtrBytes(Is64: Boolean): Integer;
begin
  Result := 4;
  if Is64 then
    Result := 8;
end;

function PayloadLength(Is64: Boolean): Integer;
begin
  Result := PAYLOAD32_LEN;
  if Is64 then
    Result := PAYLOAD64_LEN;
end;

function HeadLength(Form: TCountingForm; Is64: Boolean): Integer;
begin
  Result := PayloadLength(Is64);
  if Form = cfCallForm then
    Inc(Result, CALLFORM_PROLOGUE_LEN);
end;

// A site stopped counting before its mapping went: taken away for a reason
// (a fault, a breakpoint inside its span, a write over it), or its bytes were
// overwritten. What it counted is a lower bound.
function StoppedCounting(State: TCountingSiteState; Reusable: Boolean): Boolean;
begin
  Result := (State = cssLost) or ((State = cssWithdrawn) and not Reusable);
end;

{ TCountingPatchTable }

constructor TCountingPatchTable.Create(const Memory: TCountingMemory);
begin
  inherited Create;
  if not (Assigned(Memory.Code.Read) and Assigned(Memory.Code.Write) and Assigned(Memory.Code.Query) and
          Assigned(Memory.Alloc) and Assigned(Memory.Protect)) then
    raise EArgumentNilException.Create('TCountingPatchTable.Create: a memory callback is missing');
  FMemory  := Memory;
  FLock    := TCriticalSection.Create;
  FModules := TObjectList<TModule>.Create(True);
  FPools   := TObjectList<TPool>.Create(True);
  FKept    := TObjectDictionary<string, TDictionary<Cardinal, UInt64>>.Create([doOwnsValues]);
  FKeptInexact := TObjectDictionary<string, TDictionary<Cardinal, Boolean>>.Create([doOwnsValues]);
end;

destructor TCountingPatchTable.Destroy;
begin
  FKeptInexact.Free;
  FKept.Free;
  FPools.Free;
  FModules.Free;
  FLock.Free;
  inherited;
end;

function TCountingPatchTable.Active: Boolean;
begin
  Result := FSiteCount > 0;
end;

function TCountingPatchTable.HasEntered: Boolean;
begin
  Result := FEnteredCount > 0;
end;

function TCountingPatchTable.InstalledCount: Integer;
begin
  Result := 0;
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Inc(Result, FInstalled[Form]);
end;

function TCountingPatchTable.HoldsModule(Base: UInt64): Boolean;
begin
  Result := ModuleAt(Base) <> nil;
end;

function TCountingPatchTable.ModuleAt(Base: UInt64): TModule;
begin
  for var Module in FModules do
    if Module.Base = Base then
      Exit(Module);
  Result := nil;
end;

function TCountingPatchTable.ModuleHolding(VA: UInt64): TModule;
begin
  for var Module in FModules do
    if (VA >= Module.Base) and (VA - Module.Base < Module.Size) then
      Exit(Module);
  Result := nil;
end;

function TCountingPatchTable.FindSite(Module: TModule; Rva: Cardinal): TSite;
begin
  var Index := Module.IndexAtOrBefore(Rva);
  if (Index < 0) or (Module.BySite[Index].SiteRva <> Rva) then
    Exit(nil);
  Result := Module.BySite[Index];
end;

// Any site of the mapping, whatever became of it, whose span meets [Rva, Rva + Span).
function TCountingPatchTable.OverlapsASite(Module: TModule; Rva: Cardinal; Span: Integer): Boolean;
begin
  if Span <= 0 then
    Exit(True);
  var Index := Module.IndexAtOrBefore(Rva + Cardinal(Span) - 1);
  if Index < 0 then
    Exit(False);
  var Site := Module.BySite[Index];
  Result := UInt64(Site.SiteRva) + Site.Span > Rva;
end;

class function TCountingPatchTable.BreakpointAt(const Sorted: TArray<TCodePatchForeignByte>; VA: UInt64;
  out OrigByte: Byte): Boolean;
begin
  OrigByte := 0;
  var Lo := 0;
  var Hi := Length(Sorted);
  while Lo < Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if Sorted[Mid].VA < VA then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  if (Lo >= Length(Sorted)) or (Sorted[Lo].VA <> VA) then
    Exit(False);
  OrigByte := Sorted[Lo].ProgramByte;
  Result := True;
end;

// Any breakpoint at an address in [Lo, Hi).
class function TCountingPatchTable.AnyBreakpointIn(const Sorted: TArray<TCodePatchForeignByte>;
  Lo, Hi: UInt64): Boolean;
begin
  var L := 0;
  var H := Length(Sorted);
  while L < H do begin
    var Mid := (L + H) shr 1;
    if Sorted[Mid].VA < Lo then
      L := Mid + 1
    else
      H := Mid;
  end;
  Result := (L < Length(Sorted)) and (Sorted[L].VA < Hi);
end;

{ pools }

function TCountingPatchTable.NewPool(Module: TModule): TPool;
begin
  Result := nil;
  var Lo: UInt64 := $10000;
  var Hi: UInt64 := $7FFF0000;
  if Module.Is64 then begin
    var ModuleEnd := Module.Base + Module.Size;
    if ModuleEnd > REACH + Lo then
      Lo := ModuleEnd - REACH;
    Hi := UInt64($7FFFFFFF0000);
    if Module.Base < Hi - REACH then
      Hi := Module.Base + REACH;
  end;
  var Base: UInt64;
  if not FMemory.Alloc(Module.Base, Lo, Hi, COUNTING_POOL_SIZE, Base) then
    Exit;
  // The code half is executable and read-only; the counters stay writable.
  if not FMemory.Protect(Base, COUNTING_POOL_CODE, True) then
    Exit;
  Result := TPool.Create;
  Result.Base := Base;
  Result.Is64 := Module.Is64;
  SetLength(Result.Pending, 4096);
  FPools.Add(Result);
  Inc(FPoolBytes, COUNTING_POOL_SIZE);
end;

// Whether a trampoline of Total bytes at T serves a site: the copy (at
// T + HeadLen) inside the relocation's range, the site's rel32 reaching T.
function TCountingPatchTable.FitsAt(T: UInt64; Module: TModule; HeadLen, Total: Integer;
  const Relocation: TRelocation; SiteJumpEnd: UInt64): Boolean;
begin
  if not Relocation.Range.Contains(T + UInt64(HeadLen)) then
    Exit(False);
  var Value: Cardinal;
  if not Rel32(Module.Is64, SiteJumpEnd, T, Value) then
    Exit(False);
  if not Module.Is64 then
    Result := T + UInt64(Total) <= $FFFFFFFF
  else
    Result := True;
end;

function TCountingPatchTable.PoolFor(Module: TModule; HeadLen, Total: Integer; const Relocation: TRelocation;
  SiteJumpEnd: UInt64): TPool;
begin
  for var Pool in FPools do begin
    if (Pool.Is64 <> Module.Is64) or (Pool.CodeUsed + Total > COUNTING_POOL_CODE) or
       (Pool.DataUsed + 8 > COUNTING_POOL_DATA) then
      Continue;
    if FitsAt(Pool.Base + UInt64(Pool.CodeUsed), Module, HeadLen, Total, Relocation, SiteJumpEnd) then
      Exit(Pool);
  end;
  Result := NewPool(Module);
  if Result = nil then
    Exit;
  if not FitsAt(Result.Base, Module, HeadLen, Total, Relocation, SiteJumpEnd) then
    Result := nil;
end;

function TCountingPatchTable.FlushPools: Boolean;
begin
  Result := True;
  for var Pool in FPools do begin
    if Pool.PendingLen = 0 then
      Continue;
    if not FMemory.Code.Write(Pool.Base + UInt64(Pool.FlushedTo), @Pool.Pending[0], Pool.PendingLen) then
      Result := False;
    Inc(Pool.FlushedTo, Pool.PendingLen);
    Pool.PendingLen := 0;
  end;
end;

{ building a site }

// Rule 5 of the jump rule, and "the bytes are the program's", checked against
// the process as it is now.
function TCountingPatchTable.CheckLive(Module: TModule; const Plan: TCountingFormChoice;
  const Live: TCountingLiveState; const Prog: TBytes): TCountingSiteRefusal;
begin
  var S := Module.Base + Plan.SiteRva;
  var N := Plan.SpanLength;
  var Raw: TBytes;
  SetLength(Raw, N);
  if not FMemory.Code.Read(S, @Raw[0], N) then
    Exit(csrUnreadable);
  // A breakpoint may hold the site's first byte; nothing of ours may be
  // anywhere else in the span.
  var Orig: Byte;
  var BreakpointAtSite := BreakpointAt(Live.Breakpoints, S, Orig);
  if AnyBreakpointIn(Live.Breakpoints, S + 1, S + UInt64(N)) then
    Exit(csrBreakpointInSpan);
  if (Raw[0] <> Prog[0]) and not (BreakpointAtSite and (Raw[0] = INT3) and (Orig = Prog[0])) then
    Exit(csrNotTheProgramsBytes);
  for var K := 1 to N - 1 do
    if Raw[K] <> Prog[K] then
      Exit(csrNotTheProgramsBytes);
  // No thread strictly inside the span; none one byte past a byte of ours in
  // it either: its trap is on its way and would rewind it into the patch.
  for var I := 0 to High(Live.ThreadPcs) do begin
    var Pc := Live.ThreadPcs[I];
    if (Pc > S) and (Pc < S + UInt64(N)) then
      Exit(csrThreadInSpan);
    if (Pc = S + UInt64(N)) and Assigned(Live.HeldAByte) and Live.HeldAByte(Pc - 1) then
      Exit(csrThreadInSpan);
  end;
  Result := csrNone;
end;

function TCountingPatchTable.BuildSite(Module: TModule; const Plan: TCountingFormChoice;
  const Live: TCountingLiveState; out Refusal: TCountingSiteRefusal): TSite;
var
  Head: TBytes;

  procedure PutPayload(At: Integer; T, Counter: UInt64);
  begin
    if Module.Is64 then begin
      Head[At]     := $9C;                                    // pushfq
      Head[At + 1] := $F0;                                    // lock
      Head[At + 2] := $48;                                    // REX.W
      Head[At + 3] := $FF;                                    // inc qword ptr [rip+d32]
      Head[At + 4] := $05;
      var Disp: Cardinal;
      Rel32(True, T + UInt64(At) + 9, Counter, Disp);
      PutU32(Head, At + 5, Disp);
      Head[At + 9] := $9D;                                    // popfq
      Exit;
    end;
    Head[At]     := $9C;                                      // pushfd
    Head[At + 1] := $F0;                                      // lock add dword ptr [c], 1
    Head[At + 2] := $83;
    Head[At + 3] := $05;
    PutU32(Head, At + 4, Cardinal(Counter));
    Head[At + 8] := $01;
    Head[At + 9]  := $F0;                                     // lock adc dword ptr [c+4], 0
    Head[At + 10] := $83;
    Head[At + 11] := $15;
    PutU32(Head, At + 12, Cardinal(Counter + 4));
    Head[At + 16] := $00;
    Head[At + 17] := $9D;                                     // popfd
  end;

  procedure PutCallFormPrologue(T: UInt64);
  begin
    var Next := T + CALLFORM_PROLOGUE_LEN;
    Head[0] := $C7; Head[1] := $04; Head[2] := $24;          // mov dword ptr [rsp], lo
    PutU32(Head, 3, Cardinal(Next and $FFFFFFFF));
    Head[7] := $C7; Head[8] := $44; Head[9] := $24; Head[10] := $04;   // mov dword ptr [rsp+4], hi
    PutU32(Head, 11, Cardinal(Next shr 32));
    Head[15] := $C3;                                          // ret
  end;

  procedure AddPos(var List: TArray<TPos>; Offset, Delta, Adjust: Integer; AtStart: Boolean = False;
    FlagsSaved: Boolean = False);
  begin
    var P: TPos;
    P.Offset     := Word(Offset);
    P.Delta      := Delta;
    P.Adjust     := Byte(Adjust);
    P.AtStart    := AtStart;
    P.FlagsSaved := FlagsSaved;
    List := List + [P];
  end;

  // Where a thread standing at each boundary of the head is, for the program:
  // at the site, with what the head has pushed so far added back. Past the
  // payload's pushf and up to its popf the program's flags are on the stack:
  // on x86 the `lock add` changes the flags before the `lock adc` that can
  // still fault, so the flags register is not the program's there.
  function HeadPositions: TArray<TPos>;
  begin
    Result := nil;
    var Ptr := PtrBytes(Module.Is64);
    var Base := 0;
    var PayloadAt := 0;
    case Plan.Form of
      cfCallForm: begin
        AddPos(Result, 0, 0, Ptr);
        AddPos(Result, 7, 0, Ptr);
        AddPos(Result, 15, 0, Ptr);
        PayloadAt := CALLFORM_PROLOGUE_LEN;
      end;
      cfRetargetedCall:
        Base := Ptr;
    end;
    AddPos(Result, PayloadAt, 0, Base);
    if Module.Is64 then begin
      AddPos(Result, PayloadAt + 1, 0, Base + Ptr, False, True);
      AddPos(Result, PayloadAt + 9, 0, Base + Ptr, False, True);
      Exit;
    end;
    AddPos(Result, PayloadAt + 1, 0, Base + Ptr, False, True);
    AddPos(Result, PayloadAt + 9, 0, Base + Ptr, False, True);
    AddPos(Result, PayloadAt + 17, 0, Base + Ptr, False, True);
  end;

begin
  Result := nil;
  Refusal := csrNone;
  var S := Module.Base + Plan.SiteRva;
  var N := Plan.SpanLength;
  if (N <= 0) or (N > COUNTING_MAX_SPAN) or (UInt64(Plan.SiteRva) + UInt64(N) > Module.Size) then begin
    Refusal := csrBadSite;
    Exit;
  end;
  if (Plan.Form = cfCallForm) and ((not Module.Is64) or not Live.AllowCallForm) then begin
    Refusal := csrNoForm;
    Exit;
  end;
  var Prog: TBytes;
  SetLength(Prog, N);
  if not Live.ProgramRead(S, @Prog[0], N) then begin
    Refusal := csrUnreadable;
    Exit;
  end;
  Refusal := CheckLive(Module, Plan, Live, Prog);
  if Refusal <> csrNone then
    Exit;
  if Plan.Form = cfEntered then
    Exit(BuildEnteredSite(Module, Plan, Prog));

  var Mode := dmmLegacy32;
  if Module.Is64 then
    Mode := dmmLong64;
  var Options := Default(TRelocOptions);
  var Written := RELOC_PATCH_LENGTH;
  if Plan.Form = cfRetargetedCall then begin
    Options.Calls := rcpAsJump;
    Written := N;
  end;
  var Relocation := PrepareRelocation(Mode, S, @Prog[0], N, Options);
  if not Relocation.Ok then begin
    Refusal := csrNotRelocatable;
    Exit;
  end;
  var HeadLen := HeadLength(Plan.Form, Module.Is64);
  var Total := HeadLen + Relocation.CopyLength;
  var SiteJumpEnd := S + UInt64(Written);
  var Pool := PoolFor(Module, HeadLen, Total, Relocation, SiteJumpEnd);
  if Pool = nil then begin
    Refusal := csrNoMemoryInReach;
    Exit;
  end;
  var T := Pool.Base + UInt64(Pool.CodeUsed);
  var Counter := Pool.Base + COUNTING_POOL_CODE + UInt64(Pool.DataUsed);
  var Copy: TBytes;
  var Why: string;
  if not Relocation.Emit(T + UInt64(HeadLen), Copy, Why) then begin
    Refusal := csrNoMemoryInReach;
    Exit;
  end;
  // The decoder checks the copy before anything is written: a copy that does
  // not do what the run did would be a silent wrong program.
  var Checker := TRelocationChecker.Prepare(Relocation);
  var Problem: string;
  if not Checker.Check(T + UInt64(HeadLen), Copy, Problem) then begin
    Refusal := csrCheckFailed;
    Exit;
  end;
  SetLength(Head, HeadLen);
  if Plan.Form = cfCallForm then begin
    PutCallFormPrologue(T);
    PutPayload(CALLFORM_PROLOGUE_LEN, T, Counter);
  end else
    PutPayload(0, T, Counter);

  // Into the pool's pending bytes.
  var Needed := Pool.PendingLen + Total;
  if Needed > Length(Pool.Pending) then
    SetLength(Pool.Pending, Max(Needed, 2 * Length(Pool.Pending)));
  Move(Head[0], Pool.Pending[Pool.PendingLen], HeadLen);
  Move(Copy[0], Pool.Pending[Pool.PendingLen + HeadLen], Relocation.CopyLength);
  Inc(Pool.PendingLen, Total);
  Inc(Pool.CodeUsed, Total);
  Inc(Pool.DataUsed, 8);

  Result := TSite.Create;
  Result.LineRva    := Plan.LineRva;
  Result.SiteRva    := Plan.SiteRva;
  Result.Form       := Plan.Form;
  Result.State      := cssInstalled;
  Result.Span       := Byte(N);
  Result.Written    := Byte(Written);
  Move(Prog[0], Result.Saved[0], N);
  Result.Trampoline := T;
  Result.TrampLen   := Word(Total);
  Result.CopyOffset := Word(HeadLen);
  Result.Counter    := Counter;
  // The bytes written at the site: nops in front of a call through memory,
  // then the five-byte jump or call.
  var Lead := Written - RELOC_PATCH_LENGTH;
  for var K := 0 to Lead - 1 do
    Result.Patch[K] := $90;
  if Plan.Form = cfJump then
    Result.Patch[Lead] := $E9
  else
    Result.Patch[Lead] := $E8;
  var Disp: Cardinal;
  Rel32(Module.Is64, SiteJumpEnd, T, Disp);
  Move(Disp, Result.Patch[Lead + 1], 4);
  // Positions: the head's, then the copy's.
  Result.Positions := HeadPositions;
  for var P in Relocation.Positions do begin
    var Delta := Int64(P.Address) - Int64(S);
    if (Delta < Low(Integer)) or (Delta > High(Integer)) then
      Delta := 0;
    AddPos(Result.Positions, HeadLen + P.CopyOffset, Integer(Delta), P.StackAdjust, P.AtInstructionStart);
  end;
  Inc(FTrampBytes, Total);
end;

// The $CC-entered form: one byte written, the debugger counts. The copy of the
// instruction, when the relocator takes it, is what the thread is sent to at
// every pass: one debug event. A call is never copied (calls are never
// displaced: the return address must stay the compiler's), nor is anything
// else the relocator refuses: such a site has no copy and is stepped in place,
// the program's byte back for one single step, two debug events. A copy that
// fails the decoder's check is not used either: stepping in place is always
// right.
function TCountingPatchTable.BuildEnteredSite(Module: TModule; const Plan: TCountingFormChoice;
  const Prog: TBytes): TSite;
begin
  var S := Module.Base + Plan.SiteRva;
  var N := Plan.SpanLength;
  Result := TSite.Create;
  Result.LineRva  := Plan.LineRva;
  Result.SiteRva  := Plan.SiteRva;
  Result.Form     := cfEntered;
  Result.State    := cssInstalled;
  Result.Span     := Byte(N);
  Result.Written  := 1;
  Move(Prog[0], Result.Saved[0], N);
  Result.Patch[0] := INT3;
  var Mode := dmmLegacy32;
  if Module.Is64 then
    Mode := dmmLong64;
  var Relocation := PrepareRelocation(Mode, S, @Prog[0], N, Default(TRelocOptions));
  if not Relocation.Ok then
    Exit;
  var Pool := PoolFor(Module, 0, Relocation.CopyLength, Relocation, S + 1);
  if Pool = nil then
    Exit;
  var T := Pool.Base + UInt64(Pool.CodeUsed);
  var Copy: TBytes;
  var Why: string;
  if not Relocation.Emit(T, Copy, Why) then
    Exit;
  var Checker := TRelocationChecker.Prepare(Relocation);
  var Problem: string;
  if not Checker.Check(T, Copy, Problem) then
    Exit;
  var Needed := Pool.PendingLen + Relocation.CopyLength;
  if Needed > Length(Pool.Pending) then
    SetLength(Pool.Pending, Max(Needed, 2 * Length(Pool.Pending)));
  Move(Copy[0], Pool.Pending[Pool.PendingLen], Relocation.CopyLength);
  Inc(Pool.PendingLen, Relocation.CopyLength);
  Inc(Pool.CodeUsed, Relocation.CopyLength);
  Result.Trampoline := T;
  Result.TrampLen   := Word(Relocation.CopyLength);
  Result.CopyOffset := 0;
  for var P in Relocation.Positions do begin
    var Pos := Default(TPos);
    var Delta := Int64(P.Address) - Int64(S);
    if (Delta < Low(Integer)) or (Delta > High(Integer)) then
      Delta := 0;
    Pos.Offset  := Word(P.CopyOffset);
    Pos.Delta   := Integer(Delta);
    Pos.Adjust  := Byte(P.StackAdjust);
    Pos.AtStart := P.AtInstructionStart;
    Result.Positions := Result.Positions + [Pos];
  end;
  Inc(FTrampBytes, Relocation.CopyLength);
end;

{ timing sites }

const
  // push imm32; call [slot]: the payload of a timing site (11 bytes on both
  // bitnesses; on x64 the slot is RIP-relative, on x86 absolute).
  TIMING_PAYLOAD_LEN = 11;

const
  // The slots of a pool, eight bytes each: the entry, the exit and the line stub.
  TIMING_SLOT_ENTER = 0;
  TIMING_SLOT_LEAVE = 8;
  TIMING_SLOT_LINE  = 16;
  TIMING_SLOTS_SIZE = 24;

// The pool's three slots, the stubs' addresses, written once.
function TCountingPatchTable.TimingSlotsOf(Pool: TPool; const Handlers: TTimingHandlers): Boolean;
begin
  if Pool.TimingSlots <> 0 then
    Exit(True);
  if Pool.DataUsed + TIMING_SLOTS_SIZE > COUNTING_POOL_DATA then
    Exit(False);
  var Slots := Pool.Base + COUNTING_POOL_CODE + UInt64(Pool.DataUsed);
  var Bytes: array[0..TIMING_SLOTS_SIZE - 1] of Byte;
  FillChar(Bytes, SizeOf(Bytes), 0);
  var Each: array[0..2] of UInt64;
  Each[0] := Handlers.Enter;
  Each[1] := Handlers.Leave;
  Each[2] := Handlers.Line;
  var Width := PtrBytes(Pool.Is64);
  for var K := 0 to 2 do
    Move(Each[K], Bytes[K * 8], Width);
  if not FMemory.Code.Write(Slots, @Bytes[0], SizeOf(Bytes)) then
    Exit(False);
  Inc(Pool.DataUsed, TIMING_SLOTS_SIZE);
  Pool.TimingSlots := Slots;
  Result := True;
end;

// An entry or a line site: [call-form head] | push id; call [enter / line] |
// the displaced run re-based | jmp S + n. On a call (retargeted): push id;
// call [enter / line] | jmp callee, the call left in place with its target
// changed. An exit site: [call-form head] | the epilogue before the ret,
// re-based | push id; call [leave] | ret. The exit's payload runs with the
// stack pointer the ret will run with: the one the routine was entered with.
function TCountingPatchTable.BuildTimingSite(Module: TModule; const Request: TTimingSiteRequest;
  const Handlers: TTimingHandlers; const Live: TCountingLiveState; out Refusal: TCountingSiteRefusal): TSite;
var
  Body: TBytes;

  procedure AddPos(var List: TArray<TPos>; Offset, Delta, Adjust: Integer; AtStart: Boolean = False);
  begin
    var P := Default(TPos);
    P.Offset  := Word(Offset);
    P.Delta   := Delta;
    P.Adjust  := Byte(Adjust);
    P.AtStart := AtStart;
    List := List + [P];
  end;

  procedure PutPayload(At: Integer; T, Slot: UInt64; Id: Cardinal);
  begin
    Body[At] := $68;                                          // push imm32
    PutU32(Body, At + 1, Id);
    Body[At + 5] := $FF;                                      // call [slot]
    Body[At + 6] := $15;
    if Module.Is64 then begin
      var Disp: Cardinal;
      Rel32(True, T + UInt64(At) + TIMING_PAYLOAD_LEN, Slot, Disp);
      PutU32(Body, At + 7, Disp);
    end else
      PutU32(Body, At + 7, Cardinal(Slot));
  end;

begin
  Result := nil;
  Refusal := csrNone;
  var S := Module.Base + Request.SiteRva;
  var N := Request.SpanLength;
  var OnACall := Request.Form = cfRetargetedCall;
  var IsExit := Request.Kind = tskExit;
  if (N < RELOC_PATCH_LENGTH) or (N > COUNTING_MAX_SPAN) or
     (UInt64(Request.SiteRva) + UInt64(N) > Module.Size) or not (Request.Form in [cfJump, cfCallForm, cfRetargetedCall]) or
     (OnACall and IsExit) then begin
    Refusal := csrBadSite;
    Exit;
  end;
  if (Request.Form = cfCallForm) and ((not Module.Is64) or not Live.AllowCallForm) then begin
    Refusal := csrNoForm;
    Exit;
  end;
  var Prog: TBytes;
  SetLength(Prog, N);
  if not Live.ProgramRead(S, @Prog[0], N) then begin
    Refusal := csrUnreadable;
    Exit;
  end;
  var Plan := Default(TCountingFormChoice);
  Plan.LineRva    := Request.SiteRva;
  Plan.SiteRva    := Request.SiteRva;
  Plan.Form       := Request.Form;
  Plan.SpanLength := N;
  Refusal := CheckLive(Module, Plan, Live, Prog);
  if Refusal <> csrNone then
    Exit;
  var Mode := dmmLegacy32;
  if Module.Is64 then
    Mode := dmmLong64;
  var RelocOptions := Default(TRelocOptions);
  // A call stays where it is; the trampoline jumps on to its callee.
  var Written := RELOC_PATCH_LENGTH;
  if OnACall then begin
    RelocOptions.Calls := rcpAsJump;
    Written := N;
  end;
  var Relocation := PrepareRelocation(Mode, S, @Prog[0], N, RelocOptions);
  // An exit span ends with its ret (C3, or C2 iw): nothing runs off its end.
  // An entry or a line span runs on to the routine, through the jump back or
  // through a jump of its own that ends it (`xor eax, eax; jmp L`).
  var Shape := Relocation.Ok and (Length(Relocation.Instructions) > 0) and
    ((not IsExit) or not Relocation.HasContinuation);
  var RetAt := 0;
  if Shape and IsExit then begin
    var Last := Relocation.Instructions[High(Relocation.Instructions)];
    Shape := (Last.SourceOffset + Last.SourceLength = N) and (Prog[Last.SourceOffset] in [$C3, $C2]) and
      (Last.CopyLength = Last.SourceLength);
    RetAt := Last.CopyOffset;
  end;
  if not Shape then begin
    Refusal := csrNotRelocatable;
    Exit;
  end;
  var HeadLen := 0;
  if Request.Form = cfCallForm then
    HeadLen := CALLFORM_PROLOGUE_LEN;
  // Where the copy starts in the trampoline: an entry's payload is in front of it.
  var CopyAt := HeadLen;
  if not IsExit then
    Inc(CopyAt, TIMING_PAYLOAD_LEN);
  var Total := HeadLen + TIMING_PAYLOAD_LEN + Relocation.CopyLength;
  var SiteJumpEnd := S + UInt64(Written);
  var Pool := PoolFor(Module, CopyAt, Total, Relocation, SiteJumpEnd);
  if (Pool = nil) or not TimingSlotsOf(Pool, Handlers) then begin
    Refusal := csrNoMemoryInReach;
    Exit;
  end;
  var T := Pool.Base + UInt64(Pool.CodeUsed);
  var Copy: TBytes;
  var Why: string;
  if not Relocation.Emit(T + UInt64(CopyAt), Copy, Why) then begin
    Refusal := csrNoMemoryInReach;
    Exit;
  end;
  var Checker := TRelocationChecker.Prepare(Relocation);
  var Problem: string;
  if not Checker.Check(T + UInt64(CopyAt), Copy, Problem) then begin
    Refusal := csrCheckFailed;
    Exit;
  end;
  SetLength(Body, Total);
  var Positions: TArray<TPos> := nil;
  var Ptr := PtrBytes(Module.Is64);
  if Request.Form = cfCallForm then begin
    var Next := T + CALLFORM_PROLOGUE_LEN;
    Body[0] := $C7; Body[1] := $04; Body[2] := $24;          // mov dword ptr [rsp], lo
    PutU32(Body, 3, Cardinal(Next and $FFFFFFFF));
    Body[7] := $C7; Body[8] := $44; Body[9] := $24; Body[10] := $04;   // mov dword ptr [rsp+4], hi
    PutU32(Body, 11, Cardinal(Next shr 32));
    Body[15] := $C3;                                          // ret
    AddPos(Positions, 0, 0, Ptr);
    AddPos(Positions, 7, 0, Ptr);
    AddPos(Positions, 15, 0, Ptr);
  end;
  var Slot := Pool.TimingSlots;
  var PayloadOffset := 0;
  if IsExit then begin
    // The epilogue before the ret, the payload, the ret.
    Move(Copy[0], Body[HeadLen], RetAt);
    var PayloadAt := HeadLen + RetAt;
    PutPayload(PayloadAt, T, Slot + TIMING_SLOT_LEAVE, Request.Id);
    PayloadOffset := PayloadAt;
    Move(Copy[RetAt], Body[PayloadAt + TIMING_PAYLOAD_LEN], Relocation.CopyLength - RetAt);
    var RetDelta := Integer(Relocation.Instructions[High(Relocation.Instructions)].SourceOffset);
    for var P in Relocation.Positions do
      if P.CopyOffset < RetAt then begin
        var Delta := Int64(P.Address) - Int64(S);
        AddPos(Positions, HeadLen + P.CopyOffset, Integer(Delta), P.StackAdjust, P.AtInstructionStart);
      end;
    AddPos(Positions, PayloadAt, RetDelta, 0);
    AddPos(Positions, PayloadAt + 5, RetDelta, Ptr);
    AddPos(Positions, PayloadAt + TIMING_PAYLOAD_LEN, RetDelta, 0, True);
  end else begin
    var SlotAt := Slot + TIMING_SLOT_ENTER;
    if Request.Kind = tskLine then
      SlotAt := Slot + TIMING_SLOT_LINE;
    PutPayload(HeadLen, T, SlotAt, Request.Id);
    PayloadOffset := HeadLen;
    Move(Copy[0], Body[CopyAt], Relocation.CopyLength);
    // In front of a retargeted call's payload the call has pushed its return
    // address already: the program stands at the call, one pointer higher.
    var Pushed := 0;
    if OnACall then
      Pushed := Ptr;
    AddPos(Positions, HeadLen, 0, Pushed);
    AddPos(Positions, HeadLen + 5, 0, Pushed + Ptr);
    for var P in Relocation.Positions do begin
      var Delta := Int64(P.Address) - Int64(S);
      if (Delta < Low(Integer)) or (Delta > High(Integer)) then
        Delta := 0;
      AddPos(Positions, CopyAt + P.CopyOffset, Integer(Delta), P.StackAdjust, P.AtInstructionStart);
    end;
  end;

  var Needed := Pool.PendingLen + Total;
  if Needed > Length(Pool.Pending) then
    SetLength(Pool.Pending, Max(Needed, 2 * Length(Pool.Pending)));
  Move(Body[0], Pool.Pending[Pool.PendingLen], Total);
  Inc(Pool.PendingLen, Total);
  Inc(Pool.CodeUsed, Total);

  Result := TSite.Create;
  Result.LineRva    := Request.SiteRva;
  Result.SiteRva    := Request.SiteRva;
  Result.Form       := Request.Form;
  Result.State      := cssInstalled;
  Result.Span       := Byte(N);
  Result.Written    := Byte(Written);
  Move(Prog[0], Result.Saved[0], N);
  Result.Trampoline := T;
  Result.TrampLen   := Word(Total);
  Result.CopyOffset := Word(CopyAt);
  Result.Counter    := 0;
  Result.Timing     := True;
  Result.TimingKind := Request.Kind;
  Result.TimingId   := Request.Id;
  Result.TimingPayloadAt := Word(PayloadOffset);
  // The bytes written at the site: nops in front of a call through memory,
  // then the five-byte jump or call.
  var Lead := Written - RELOC_PATCH_LENGTH;
  for var K := 0 to Lead - 1 do
    Result.Patch[K] := $90;
  if Request.Form = cfJump then
    Result.Patch[Lead] := $E9
  else
    Result.Patch[Lead] := $E8;
  var Disp: Cardinal;
  Rel32(Module.Is64, SiteJumpEnd, T, Disp);
  Move(Disp, Result.Patch[Lead + 1], 4);
  Result.Positions := Positions;
  Inc(FTrampBytes, Total);
end;

function TCountingPatchTable.InstallTiming(const Key: string; Base, Size: UInt64; Is64: Boolean;
  const Requests: TArray<TTimingSiteRequest>; const Handlers: TTimingHandlers;
  const Live: TCountingLiveState; out Outcome: TCountingArmOutcome): Boolean;
begin
  Outcome := Default(TCountingArmOutcome);
  var Clock := TStopwatch.StartNew;
  var Module := ModuleAt(Base);
  if (Module <> nil) and ((Module.Key <> Key) or (Module.Size <> Size)) then begin
    for var Site in Module.Sites do
      if Site.State = cssInstalled then
        Exit(False);
    DropModule(Module);
    Module := nil;
  end;
  if Module = nil then begin
    Module := TModule.Create;
    Module.Key  := Key;
    Module.Base := Base;
    Module.Size := Size;
    Module.Is64 := Is64;
    FLock.Enter;
    try
      FModules.Add(Module);
    finally
      FLock.Leave;
    end;
  end;
  var LiveSorted := Live;
  LiveSorted.Breakpoints := Copy(Live.Breakpoints);
  TArray.Sort<TCodePatchForeignByte>(LiveSorted.Breakpoints, TComparer<TCodePatchForeignByte>.Construct(
    function(const A, B: TCodePatchForeignByte): Integer
    begin
      if A.VA < B.VA then
        Exit(-1);
      if A.VA > B.VA then
        Exit(1);
      Result := 0;
    end));
  var Sorted := Copy(Requests);
  TArray.Sort<TTimingSiteRequest>(Sorted, TComparer<TTimingSiteRequest>.Construct(
    function(const A, B: TTimingSiteRequest): Integer
    begin
      Result := CompareValue(Int64(A.SiteRva), Int64(B.SiteRva));
    end));
  var Pending: TArray<TPendingWrite> := nil;
  var Fresh: TArray<TSite> := nil;
  var LastSiteEnd: UInt64 := 0;
  for var Request in Sorted do begin
    if Request.Form = cfNone then
      Continue;
    Inc(Outcome.Requested);
    var Orig: Byte;
    var Existing := FindSite(Module, Request.SiteRva);
    if (Existing <> nil) and Existing.Timing and Existing.Reusable and (Existing.State = cssWithdrawn) and
       (Existing.Form = Request.Form) and (Existing.Span = Request.SpanLength) and
       (Existing.TimingKind = Request.Kind) and (UInt64(Request.SiteRva) >= LastSiteEnd) then begin
      // The routine may have another id in this collection: the payload says it.
      if Existing.TimingId <> Request.Id then begin
        var NewId := Request.Id;
        if not FMemory.Code.Write(Existing.Trampoline + Existing.TimingPayloadAt + 1, @NewId, 4) then begin
          Inc(Outcome.Refused[csrWriteFailed]);
          Continue;
        end;
        Existing.TimingId := NewId;
      end;
      var Again := Reinstall(Module, Existing, LiveSorted);
      if Again <> csrNone then begin
        Inc(Outcome.Refused[Again]);
        Continue;
      end;
      LastSiteEnd := UInt64(Request.SiteRva) + Existing.Span;
      var Item: TPendingWrite;
      Item.Site   := Existing;
      Item.Module := Module;
      Item.UnderBreakpoint := BreakpointAt(LiveSorted.Breakpoints, Base + Request.SiteRva, Orig);
      Pending := Pending + [Item];
      Continue;
    end;
    if (UInt64(Request.SiteRva) < LastSiteEnd) or OverlapsASite(Module, Request.SiteRva, Request.SpanLength) then begin
      Inc(Outcome.Refused[csrBadSite]);
      Continue;
    end;
    var Refusal: TCountingSiteRefusal;
    var Site := BuildTimingSite(Module, Request, Handlers, LiveSorted, Refusal);
    if Site = nil then begin
      Inc(Outcome.Refused[Refusal]);
      Continue;
    end;
    LastSiteEnd := UInt64(Request.SiteRva) + Site.Span;
    var Item: TPendingWrite;
    Item.Site   := Site;
    Item.Module := Module;
    Item.UnderBreakpoint := BreakpointAt(LiveSorted.Breakpoints, Base + Request.SiteRva, Orig);
    Pending := Pending + [Item];
    Fresh := Fresh + [Site];
  end;
  for var Pool in FPools do
    Inc(Outcome.TrampolineBytes, Pool.PendingLen);
  if not FlushPools then begin
    for var Site in Fresh do
      Site.Free;
    Inc(Outcome.Refused[csrWriteFailed], Length(Pending));
    Outcome.Milliseconds := Clock.Elapsed.TotalMilliseconds;
    Exit(True);
  end;
  WriteSites(Pending, LiveSorted, Outcome);
  RegisterSites(Module, Fresh);
  Outcome.Milliseconds := Clock.Elapsed.TotalMilliseconds;
  Result := True;
end;

function TCountingPatchTable.TimingInstalledCount: Integer;
begin
  Result := 0;
  for var Module in FModules do
    for var Site in Module.Sites do
      if Site.Timing and (Site.State = cssInstalled) then
        Inc(Result);
end;

// The site bytes, in runs of nearby sites inside one region: one read and one
// write each. Every span is compared again just before it is written.
procedure TCountingPatchTable.WriteSites(const Pending: TArray<TPendingWrite>; const Live: TCountingLiveState;
  var Outcome: TCountingArmOutcome);

  procedure Settle(const Item: TPendingWrite; Installed: Boolean);
  begin
    if Installed then begin
      Inc(Outcome.Installed[Item.Site.Form]);
      Inc(FInstalled[Item.Site.Form]);
      if Item.UnderBreakpoint then begin
        Inc(Outcome.UnderBreakpoint);
        Live.SetBreakpointByte(Item.Module.Base + Item.Site.SiteRva, Item.Site.Patch[0]);
      end;
      Exit;
    end;
    Item.Site.State := cssLost;
    Inc(Outcome.Refused[csrWriteFailed]);
  end;

  // After a failed write: what the target holds decides, site by site. A span
  // that is neither the patch nor the program's is put back (a half-written
  // jump is never left in the program).
  procedure Reconcile(const Item: TPendingWrite);
  begin
    var S := Item.Module.Base + Item.Site.SiteRva;
    var W := Item.Site.Written;
    var Now: array[0..COUNTING_MAX_SPAN - 1] of Byte;
    if not FMemory.Code.Read(S, @Now[0], W) then begin
      Settle(Item, False);
      Exit;
    end;
    var First := 0;
    if Item.UnderBreakpoint then
      First := 1;
    if CompareMem(@Now[First], @Item.Site.Patch[First], W - First) then begin
      Settle(Item, True);
      Exit;
    end;
    if not CompareMem(@Now[First], @Item.Site.Saved[First], W - First) then
      FMemory.Code.Write(S + UInt64(First), @Item.Site.Saved[First], W - First);
    Settle(Item, False);
  end;

begin
  var I := 0;
  while I < Length(Pending) do begin
    var Module := Pending[I].Module;
    var FirstVA := Module.Base + Pending[I].Site.SiteRva;
    var Region: TCodePatchRegion;
    if not (FMemory.Code.Query(FirstVA, Region) and Region.Accessible) then begin
      Settle(Pending[I], False);
      Inc(I);
      Continue;
    end;
    var J := I;
    while (J + 1 < Length(Pending)) and (Pending[J + 1].Module = Module) and
          (Pending[J + 1].Site.SiteRva - Pending[J].Site.SiteRva < MAX_GAP) and
          (Module.Base + Pending[J + 1].Site.SiteRva + Pending[J + 1].Site.Written <= Region.Base + Region.Size) and
          (Pending[J + 1].Site.SiteRva - Pending[I].Site.SiteRva < MAX_RUN) do
      Inc(J);
    var RunEnd := Module.Base + Pending[J].Site.SiteRva + Pending[J].Site.Written;
    var RunLen := NativeUInt(RunEnd - FirstVA);
    var Buf: TBytes;
    SetLength(Buf, RunLen);
    var Readable := FMemory.Code.Read(FirstVA, @Buf[0], RunLen);
    for var K := I to J do begin
      if not Readable then
        Break;
      var Ofs := NativeInt(Module.Base + Pending[K].Site.SiteRva - FirstVA);
      var First := 0;
      if Pending[K].UnderBreakpoint then
        First := 1;
      Move(Pending[K].Site.Patch[First], Buf[Ofs + First], Pending[K].Site.Written - First);
    end;
    var Written := Readable and FMemory.Code.Write(FirstVA, @Buf[0], RunLen);
    Inc(Outcome.SiteWriteCalls);
    for var K := I to J do
      if Written then
        Settle(Pending[K], True)
      else
        Reconcile(Pending[K]);
    I := J + 1;
  end;
end;

procedure TCountingPatchTable.RegisterSites(Module: TModule; const Fresh: TArray<TSite>);
begin
  if Length(Fresh) = 0 then
    Exit;
  // A $CC-entered site stepped in place has no trampoline.
  var Refs: TArray<TTrampRef> := nil;
  for var Site in Fresh do begin
    if Site.Trampoline = 0 then
      Continue;
    var Ref: TTrampRef;
    Ref.Start  := Site.Trampoline;
    Ref.Len    := Site.TrampLen;
    Ref.Site   := Site;
    Ref.Module := Module;
    Refs := Refs + [Ref];
  end;
  FLock.Enter;
  try
    for var Site in Fresh do begin
      Module.Sites.Add(Site);
      Inc(FSiteCount);
      if Site.Form = cfEntered then
        Inc(FEnteredCount);
    end;
    Module.BySite := Module.BySite + Fresh;
    TArray.Sort<TSite>(Module.BySite, TComparer<TSite>.Construct(
      function(const A, B: TSite): Integer
      begin
        Result := CompareValue(Int64(A.SiteRva), Int64(B.SiteRva));
      end));
    FTramps := FTramps + Refs;
    TArray.Sort<TTrampRef>(FTramps, TComparer<TTrampRef>.Construct(
      function(const A, B: TTrampRef): Integer
      begin
        if A.Start < B.Start then
          Exit(-1);
        if A.Start > B.Start then
          Exit(1);
        Result := 0;
      end));
  finally
    FLock.Leave;
  end;
end;

function TCountingPatchTable.Install(const Key: string; Base, Size: UInt64; Is64: Boolean;
  const Plans: TArray<TCountingFormChoice>; const Live: TCountingLiveState;
  out Outcome: TCountingArmOutcome): Boolean;
begin
  Outcome := Default(TCountingArmOutcome);
  var Clock := TStopwatch.StartNew;
  var Module := ModuleAt(Base);
  if (Module <> nil) and ((Module.Key <> Key) or (Module.Size <> Size)) then begin
    for var Site in Module.Sites do
      if Site.State = cssInstalled then
        Exit(False);
    DropModule(Module);
    Module := nil;
  end;
  if Module = nil then begin
    Module := TModule.Create;
    Module.Key  := Key;
    Module.Base := Base;
    Module.Size := Size;
    Module.Is64 := Is64;
    // Readers off the pump thread (MapAddress, Overlay) walk the modules.
    FLock.Enter;
    try
      FModules.Add(Module);
    finally
      FLock.Leave;
    end;
  end;
  var LiveSorted := Live;
  LiveSorted.Breakpoints := Copy(Live.Breakpoints);
  TArray.Sort<TCodePatchForeignByte>(LiveSorted.Breakpoints, TComparer<TCodePatchForeignByte>.Construct(
    function(const A, B: TCodePatchForeignByte): Integer
    begin
      if A.VA < B.VA then
        Exit(-1);
      if A.VA > B.VA then
        Exit(1);
      Result := 0;
    end));

  var Sorted := Copy(Plans);
  TArray.Sort<TCountingFormChoice>(Sorted, TComparer<TCountingFormChoice>.Construct(
    function(const A, B: TCountingFormChoice): Integer
    begin
      Result := CompareValue(Int64(A.SiteRva), Int64(B.SiteRva));
    end));
  var Pending: TArray<TPendingWrite> := nil;
  var Fresh: TArray<TSite> := nil;
  var LastSiteEnd: UInt64 := 0;
  // A site installed again during a pause starts its pause from its counter
  // as it is.
  if FPaused then
    ReadCounters(Module);
  for var Plan in Sorted do begin
    if Plan.Form = cfNone then
      Continue;
    Inc(Outcome.Requested);
    // A site taken away with an earlier collection comes back in place, with
    // its own trampoline and counter, when the program's bytes there are
    // still the ones it saved.
    var Existing := FindSite(Module, Plan.SiteRva);
    // A timing site withdrawn with its collection is not a counting site: its
    // trampoline calls the timing runtime.
    if (Existing <> nil) and (not Existing.Timing) and Existing.Reusable and (Existing.State = cssWithdrawn) and
       (Existing.Form = Plan.Form) and (Existing.Span = Plan.SpanLength) and (UInt64(Plan.SiteRva) >= LastSiteEnd) then begin
      var Again := Reinstall(Module, Existing, LiveSorted);
      if Again <> csrNone then begin
        Inc(Outcome.Refused[Again]);
        Continue;
      end;
      LastSiteEnd := UInt64(Plan.SiteRva) + Existing.Span;
      var Item: TPendingWrite;
      Item.Site   := Existing;
      Item.Module := Module;
      var Orig: Byte;
      Item.UnderBreakpoint := BreakpointAt(LiveSorted.Breakpoints, Base + Plan.SiteRva, Orig);
      Pending := Pending + [Item];
      Continue;
    end;
    // Two spans never overlap, and a site is counted once per mapping.
    if (UInt64(Plan.SiteRva) < LastSiteEnd) or OverlapsASite(Module, Plan.SiteRva, Plan.SpanLength) then begin
      Inc(Outcome.Refused[csrBadSite]);
      Continue;
    end;
    var Refusal: TCountingSiteRefusal;
    var Site := BuildSite(Module, Plan, LiveSorted, Refusal);
    if Site = nil then begin
      Inc(Outcome.Refused[Refusal]);
      Continue;
    end;
    LastSiteEnd := UInt64(Plan.SiteRva) + Site.Span;
    var Item: TPendingWrite;
    Item.Site   := Site;
    Item.Module := Module;
    var Orig: Byte;
    Item.UnderBreakpoint := BreakpointAt(LiveSorted.Breakpoints, Base + Plan.SiteRva, Orig);
    Pending := Pending + [Item];
    Fresh := Fresh + [Site];
  end;
  // The trampolines before any site that leads to them.
  for var Pool in FPools do
    Inc(Outcome.TrampolineBytes, Pool.PendingLen);
  if not FlushPools then begin
    for var Site in Fresh do
      Site.Free;
    Inc(Outcome.Refused[csrWriteFailed], Length(Pending));
    Outcome.Milliseconds := Clock.Elapsed.TotalMilliseconds;
    Exit(True);
  end;
  WriteSites(Pending, LiveSorted, Outcome);
  // A site whose write failed keeps its trampoline (never freed) and is kept
  // as a lost tombstone: its counter stays at zero.
  RegisterSites(Module, Fresh);
  Outcome.Milliseconds := Clock.Elapsed.TotalMilliseconds;
  Result := True;
end;

function TCountingPatchTable.Reinstall(Module: TModule; Site: TSite; const Live: TCountingLiveState): TCountingSiteRefusal;
begin
  var S := Module.Base + Site.SiteRva;
  var Prog: TBytes;
  SetLength(Prog, Site.Span);
  if not Live.ProgramRead(S, @Prog[0], Site.Span) then
    Exit(csrUnreadable);
  if not CompareMem(@Prog[0], @Site.Saved[0], Site.Span) then
    Exit(csrNotTheProgramsBytes);
  var Plan := Default(TCountingFormChoice);
  Plan.LineRva    := Site.LineRva;
  Plan.SiteRva    := Site.SiteRva;
  Plan.Form       := Site.Form;
  Plan.SpanLength := Site.Span;
  Result := CheckLive(Module, Plan, Live, Prog);
  if Result <> csrNone then
    Exit;
  FLock.Enter;
  try
    Site.State    := cssInstalled;
    Site.Reusable := False;
    Site.Away     := False;
    if FPaused then
      Site.PauseMark := Site.LastCount;
  finally
    FLock.Leave;
  end;
end;

{ taking sites away }

procedure TCountingPatchTable.MarkLost(Site: TSite);
begin
  FLock.Enter;
  try
    if Site.State = cssInstalled then
      Dec(FInstalled[Site.Form]);
    Site.State := cssLost;
    Inc(FLost);
  finally
    FLock.Leave;
  end;
end;

procedure TCountingPatchTable.RestoreSites(Module: TModule; const Sites: TArray<TSite>;
  const Live: TCountingLiveState; Reusable: Boolean; var Outcome: TCountingDisarmOutcome);

  procedure Withdrawn(Site: TSite);
  begin
    FLock.Enter;
    try
      Site.State := cssWithdrawn;
      Site.Reusable := Reusable;
      Dec(FInstalled[Site.Form]);
      Inc(FWithdrawn);
    finally
      FLock.Leave;
    end;
    Inc(Outcome.Restored);
  end;

  // A thread standing inside the written bytes (after the nops in front of a
  // retargeted call through memory) goes back to the site: the nops did
  // nothing, and the instruction it would resume in the middle of is about to
  // be the program's again. Only for a span that is still ours: bytes the
  // program wrote there are its own, and so is a thread inside them.
  procedure MoveThreadsToTheSite(S: UInt64; W: Integer);
  begin
    if not Assigned(Live.SetThreadPc) then
      Exit;
    for var T := 0 to High(Live.ThreadPcs) do begin
      var Pc := Live.ThreadPcs[T];
      if (Pc > S) and (Pc < S + UInt64(W)) then begin
        Live.SetThreadPc(Live.ThreadIds[T], S);
        Inc(Outcome.ThreadsMoved);
      end;
    end;
  end;

begin
  for var Site in Sites do begin
    if Site.State <> cssInstalled then
      Continue;
    // A pass in place has the program's byte in the target already.
    if Site.Away then begin
      Site.Away := False;
      Withdrawn(Site);
      Continue;
    end;
    var S := Module.Base + Site.SiteRva;
    var W := Site.Written;
    var Now: array[0..COUNTING_MAX_SPAN - 1] of Byte;
    var Orig: Byte;
    var UnderBreakpoint := BreakpointAt(Live.Breakpoints, S, Orig);
    var First := 0;
    if UnderBreakpoint then
      First := 1;
    var Ours := FMemory.Code.Read(S, @Now[0], W) and
      CompareMem(@Now[First], @Site.Patch[First], W - First) and
      ((First = 0) or (Now[0] = INT3));
    if not Ours then begin
      MarkLost(Site);
      Inc(Outcome.Lost);
      Continue;
    end;
    MoveThreadsToTheSite(S, W);
    if (W > First) and not FMemory.Code.Write(S + UInt64(First), @Site.Saved[First], W - First) then begin
      MarkLost(Site);
      Inc(Outcome.Lost);
      Continue;
    end;
    if UnderBreakpoint then begin
      Live.SetBreakpointByte(S, Site.Saved[0]);
      Inc(Outcome.UnderBreakpoint);
    end;
    Withdrawn(Site);
  end;
end;

function TCountingPatchTable.Withdraw(Base: UInt64; const Live: TCountingLiveState; TimingSites: Boolean):
  TCountingDisarmOutcome;
begin
  Result := Default(TCountingDisarmOutcome);
  var LiveSorted := Live;
  LiveSorted.Breakpoints := Copy(Live.Breakpoints);
  TArray.Sort<TCodePatchForeignByte>(LiveSorted.Breakpoints, TComparer<TCodePatchForeignByte>.Construct(
    function(const A, B: TCodePatchForeignByte): Integer
    begin
      if A.VA < B.VA then
        Exit(-1);
      if A.VA > B.VA then
        Exit(1);
      Result := 0;
    end));
  for var Module in FModules do begin
    if (Base <> 0) and (Module.Base <> Base) then
      Continue;
    var Which: TArray<TSite> := nil;
    for var Site in Module.BySite do
      if Site.Timing = TimingSites then
        Which := Which + [Site];
    RestoreSites(Module, Which, LiveSorted, True, Result);
  end;
end;

function TCountingPatchTable.Withdraw(Base: UInt64; const Live: TCountingLiveState): TCountingDisarmOutcome;
begin
  Result := Default(TCountingDisarmOutcome);
  var LiveSorted := Live;
  LiveSorted.Breakpoints := Copy(Live.Breakpoints);
  TArray.Sort<TCodePatchForeignByte>(LiveSorted.Breakpoints, TComparer<TCodePatchForeignByte>.Construct(
    function(const A, B: TCodePatchForeignByte): Integer
    begin
      if A.VA < B.VA then
        Exit(-1);
      if A.VA > B.VA then
        Exit(1);
      Result := 0;
    end));
  // Taken away with the collection: a later request may install them again.
  for var Module in FModules do
    if (Base = 0) or (Module.Base = Base) then
      RestoreSites(Module, Module.BySite, LiveSorted, True, Result);
end;

function TCountingPatchTable.WithdrawSite(SiteVA: UInt64; const Live: TCountingLiveState): Boolean;
begin
  var Module := ModuleHolding(SiteVA);
  if Module = nil then
    Exit(False);
  var Site := FindSite(Module, Cardinal(SiteVA - Module.Base));
  if (Site = nil) or (Site.State <> cssInstalled) then
    Exit(False);
  var Outcome := Default(TCountingDisarmOutcome);
  var LiveSorted := Live;
  LiveSorted.Breakpoints := Copy(Live.Breakpoints);
  TArray.Sort<TCodePatchForeignByte>(LiveSorted.Breakpoints, TComparer<TCodePatchForeignByte>.Construct(
    function(const A, B: TCodePatchForeignByte): Integer
    begin
      if A.VA < B.VA then
        Exit(-1);
      if A.VA > B.VA then
        Exit(1);
      Result := 0;
    end));
  // Taken away for a reason (a fault, a breakpoint in the span, a write over
  // it): the site does not come back in this mapping.
  RestoreSites(Module, [Site], LiveSorted, False, Outcome);
  Result := Outcome.Restored = 1;
end;

function TCountingPatchTable.SiteWithInterior(VA: UInt64; out SiteVA: UInt64): Boolean;
begin
  SiteVA := 0;
  var Module := ModuleHolding(VA);
  if Module = nil then
    Exit(False);
  var Rva := Cardinal(VA - Module.Base);
  var Index := Module.IndexAtOrBefore(Rva);
  if Index < 0 then
    Exit(False);
  var Site := Module.BySite[Index];
  if (Site.State <> cssInstalled) or (Rva = Site.SiteRva) or (Rva >= Site.SiteRva + Site.Span) then
    Exit(False);
  SiteVA := Module.Base + Site.SiteRva;
  Result := True;
end;

function TCountingPatchTable.SpanHolds(VA: UInt64): Boolean;
begin
  if InstalledCount = 0 then
    Exit(False);
  var Module := ModuleHolding(VA);
  if Module = nil then
    Exit(False);
  var Rva := Cardinal(VA - Module.Base);
  var Index := Module.IndexAtOrBefore(Rva);
  if Index < 0 then
    Exit(False);
  var Site := Module.BySite[Index];
  Result := (Site.State = cssInstalled) and (Rva < Site.SiteRva + Site.Span);
end;

function TCountingPatchTable.OwnedAByte(VA: UInt64): Boolean;
begin
  var Module := ModuleHolding(VA);
  if Module = nil then
    Exit(False);
  var Rva := Cardinal(VA - Module.Base);
  var Index := Module.IndexAtOrBefore(Rva);
  if Index < 0 then
    Exit(False);
  Result := Rva < Module.BySite[Index].SiteRva + Module.BySite[Index].Span;
end;

{ mapping }

function TCountingPatchTable.LookupTrampoline(VA: UInt64; out Ref: TTrampRef): Boolean;
begin
  var Lo := 0;
  var Hi := Length(FTramps);
  while Lo < Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FTramps[Mid].Start <= VA then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  if Lo = 0 then
    Exit(False);
  Ref := FTramps[Lo - 1];
  Result := VA - Ref.Start < Ref.Len;
end;

function TCountingPatchTable.MapAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer): Boolean;
begin
  var AtStart: Boolean;
  Result := MapAddress(VA, OriginalVA, StackAdjust, AtStart);
end;

function TCountingPatchTable.MapAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer;
  out AtInstructionStart: Boolean): Boolean;
begin
  var Mapping: TCountingMapping;
  Result := MapAddressFully(VA, Mapping);
  OriginalVA := Mapping.OriginalVA;
  StackAdjust := Mapping.StackAdjust;
  AtInstructionStart := Mapping.AtInstructionStart;
end;

function TCountingPatchTable.MapAddressFully(VA: UInt64; out Mapping: TCountingMapping): Boolean;
begin
  Mapping := Default(TCountingMapping);
  Mapping.OriginalVA := VA;
  if Length(FTramps) = 0 then
    Exit(False);
  FLock.Enter;
  try
    var Ref: TTrampRef;
    if LookupTrampoline(VA, Ref) then begin
      var Offset := Integer(VA - Ref.Start);
      var Best := -1;
      for var I := 0 to High(Ref.Site.Positions) do
        if Ref.Site.Positions[I].Offset <= Offset then
          Best := I;
      var S := Ref.Module.Base + Ref.Site.SiteRva;
      if Best < 0 then begin
        Mapping.OriginalVA := S;
        Exit(True);
      end;
      var Pos := Ref.Site.Positions[Best];
      {$IFOPT Q+}{$DEFINE CP_RESTORE_Q}{$Q-}{$ENDIF}
      Mapping.OriginalVA := UInt64(Int64(S) + Pos.Delta);
      {$IFDEF CP_RESTORE_Q}{$Q+}{$UNDEF CP_RESTORE_Q}{$ENDIF}
      Mapping.StackAdjust := Pos.Adjust;
      Mapping.AtInstructionStart := Pos.AtStart and (Pos.Offset = Offset);
      Mapping.FlagsOnStack := Pos.FlagsSaved;
      Exit(True);
    end;
    // Inside the bytes a patch wrote: only after the nops in front of a
    // retargeted call through memory can a thread stand there. The nops did
    // nothing: it is at the site.
    var Module := ModuleHolding(VA);
    if Module = nil then
      Exit(False);
    var Rva := Cardinal(VA - Module.Base);
    var Index := Module.IndexAtOrBefore(Rva);
    if Index < 0 then
      Exit(False);
    var Site := Module.BySite[Index];
    if (Site.State <> cssInstalled) or (Rva = Site.SiteRva) or (Rva >= Site.SiteRva + Site.Written) then
      Exit(False);
    Mapping.OriginalVA := Module.Base + Site.SiteRva;
    Result := True;
  finally
    FLock.Leave;
  end;
end;

function TCountingPatchTable.InTrampoline(VA: UInt64; out SiteVA: UInt64): Boolean;
begin
  SiteVA := 0;
  if Length(FTramps) = 0 then
    Exit(False);
  FLock.Enter;
  try
    var Ref: TTrampRef;
    Result := LookupTrampoline(VA, Ref);
    if Result then
      SiteVA := Ref.Module.Base + Ref.Site.SiteRva;
  finally
    FLock.Leave;
  end;
end;

{ readers and writers }

procedure TCountingPatchTable.Overlay(VA: UInt64; Buf: Pointer; Size: NativeUInt;
  const BreakpointAt: TCountingHeldAByte);
begin
  if (Size = 0) or (InstalledCount = 0) then
    Exit;
  // Any thread may read code (a front end's disassembly, a stack walk): the
  // modules and the state of the sites change under the same lock.
  FLock.Enter;
  try
    OverlayLocked(VA, Buf, Size, BreakpointAt);
  finally
    FLock.Leave;
  end;
end;

procedure TCountingPatchTable.OverlayLocked(VA: UInt64; Buf: Pointer; Size: NativeUInt;
  const BreakpointAt: TCountingHeldAByte);
begin
  var WindowEnd := VA + Size;
  for var Module in FModules do begin
    if (WindowEnd <= Module.Base) or (VA >= Module.Base + Module.Size) then
      Continue;
    var FromRva: Cardinal := 0;
    if VA > Module.Base + COUNTING_MAX_SPAN then
      FromRva := Cardinal(VA - Module.Base - COUNTING_MAX_SPAN);
    var Index := Max(0, Module.IndexAtOrBefore(FromRva));
    while Index < Length(Module.BySite) do begin
      var Site := Module.BySite[Index];
      Inc(Index);
      Inc(FExamined);
      var S := Module.Base + Site.SiteRva;
      if S >= WindowEnd then
        Break;
      if (Site.State <> cssInstalled) or (S + Site.Written <= VA) then
        Continue;
      // The bytes in the window, compared with the patch first: what the
      // program wrote over a patch is the program's. A breakpoint's $CC on
      // the site, in a buffer that shows breakpoints, stays visible.
      var KeepFirst := (S >= VA) and Assigned(BreakpointAt) and
        (PByte(NativeUInt(Buf) + NativeUInt(S - VA))^ = INT3) and BreakpointAt(S);
      if Site.Form = cfEntered then begin
        OverlayEntered(Site, PByte(NativeUInt(Buf) + NativeUInt(S - VA)), KeepFirst);
        Continue;
      end;
      var Ours := True;
      for var K := 0 to Site.Written - 1 do begin
        var At := S + UInt64(K);
        if (At < VA) or (At >= WindowEnd) or ((K = 0) and KeepFirst) then
          Continue;
        if PByte(NativeUInt(Buf) + NativeUInt(At - VA))^ <> Site.Patch[K] then begin
          Ours := False;
          Break;
        end;
      end;
      if not Ours then begin
        MarkLost(Site);
        Continue;
      end;
      for var K := 0 to Site.Written - 1 do begin
        var At := S + UInt64(K);
        if (At >= VA) and (At < WindowEnd) and not ((K = 0) and KeepFirst) then
          PByte(NativeUInt(Buf) + NativeUInt(At - VA))^ := Site.Saved[K];
      end;
    end;
  end;
end;

// One byte, $CC while the site is in, the program's during a pass stepped in
// place. Anything else under a site that is not away was written by the
// program: its byte, and the site given up.
procedure TCountingPatchTable.OverlayEntered(Site: TSite; At: PByte; KeepFirst: Boolean);
begin
  if KeepFirst then
    Exit;
  if At^ = INT3 then begin
    At^ := Site.Saved[0];
    Exit;
  end;
  if not Site.Away then
    MarkLost(Site);
end;

// Through the index, as the overlay: the first site that can reach into the
// window starts at most COUNTING_MAX_SPAN below it.
function TCountingPatchTable.SitesTouching(VA: UInt64; Size: NativeUInt): TArray<UInt64>;
begin
  Result := nil;
  if (Size = 0) or (InstalledCount = 0) then
    Exit;
  var WindowEnd := VA + Size;
  for var Module in FModules do begin
    if (WindowEnd <= Module.Base) or (VA >= Module.Base + Module.Size) then
      Continue;
    var FromRva: Cardinal := 0;
    if VA > Module.Base + COUNTING_MAX_SPAN then
      FromRva := Cardinal(VA - Module.Base - COUNTING_MAX_SPAN);
    var Index := Max(0, Module.IndexAtOrBefore(FromRva));
    while Index < Length(Module.BySite) do begin
      var Site := Module.BySite[Index];
      Inc(Index);
      Inc(FExamined);
      var S := Module.Base + Site.SiteRva;
      if S >= WindowEnd then
        Break;
      if (Site.State = cssInstalled) and (S + Site.Span > VA) then
        Result := Result + [S];
    end;
  end;
end;

{ counts }

procedure TCountingPatchTable.ReadCounters(Module: TModule);
begin
  // One read per pool: the counters of a pool are contiguous.
  var Cache := TDictionary<UInt64, TBytes>.Create;
  try
    for var Site in Module.Sites do begin
      var Pool: TPool := nil;
      for var Candidate in FPools do
        if (Site.Counter >= Candidate.Base + COUNTING_POOL_CODE) and
           (Site.Counter < Candidate.Base + COUNTING_POOL_SIZE) then begin
          Pool := Candidate;
          Break;
        end;
      if Pool = nil then
        Continue;
      var Data: TBytes;
      if not Cache.TryGetValue(Pool.Base, Data) then begin
        SetLength(Data, Pool.DataUsed);
        if (Pool.DataUsed = 0) or
           not FMemory.Code.Read(Pool.Base + COUNTING_POOL_CODE, @Data[0], Pool.DataUsed) then
          Data := nil;
        Cache.Add(Pool.Base, Data);
      end;
      var Ofs := Integer(Site.Counter - Pool.Base - COUNTING_POOL_CODE);
      if Ofs + 8 <= Length(Data) then
        Move(Data[Ofs], Site.LastCount, 8);
    end;
  finally
    Cache.Free;
  end;
end;

procedure TCountingPatchTable.ReadAllCounters;
begin
  for var Module in FModules do
    ReadCounters(Module);
end;

procedure TCountingPatchTable.KeepCounts(Module: TModule);
begin
  var Kept: TDictionary<Cardinal, UInt64>;
  if not FKept.TryGetValue(Module.Key, Kept) then begin
    Kept := TDictionary<Cardinal, UInt64>.Create;
    FKept.Add(Module.Key, Kept);
  end;
  var Inexact: TDictionary<Cardinal, Boolean>;
  if not FKeptInexact.TryGetValue(Module.Key, Inexact) then begin
    Inexact := TDictionary<Cardinal, Boolean>.Create;
    FKeptInexact.Add(Module.Key, Inexact);
  end;
  for var Site in Module.Sites do begin
    if Site.Timing then
      Continue;
    var Count := Recorded(Site);
    if Count = 0 then
      Continue;
    var Old: UInt64 := 0;
    Kept.TryGetValue(Site.LineRva, Old);
    Kept.AddOrSetValue(Site.LineRva, Old + Count);
    if StoppedCounting(Site.State, Site.Reusable) then
      Inexact.AddOrSetValue(Site.LineRva, True);
  end;
end;

// What a site has recorded: the counter as last read (as it stood at the start
// of a pause, while paused) minus what the last clear took as zero.
function TCountingPatchTable.Recorded(Site: TSite): UInt64;
begin
  var Raw := Site.LastCount;
  if FPaused then
    Raw := Site.PauseMark;
  if Raw <= Site.Baseline then
    Exit(0);
  Result := Raw - Site.Baseline;
end;

procedure TCountingPatchTable.ClearCounts;
begin
  ReadAllCounters;
  for var Module in FModules do
    for var Site in Module.Sites do begin
      Site.Baseline  := Site.LastCount;
      Site.PauseMark := Site.LastCount;
    end;
  FKept.Clear;
  FKeptInexact.Clear;
end;

procedure TCountingPatchTable.PauseCounts;
begin
  if FPaused then
    Exit;
  ReadAllCounters;
  for var Module in FModules do
    for var Site in Module.Sites do
      Site.PauseMark := Site.LastCount;
  FPaused := True;
end;

procedure TCountingPatchTable.ResumeCounts;
begin
  if not FPaused then
    Exit;
  ReadAllCounters;
  for var Module in FModules do
    for var Site in Module.Sites do
      if Site.LastCount > Site.PauseMark then
        Site.Baseline := Site.Baseline + (Site.LastCount - Site.PauseMark);
  FPaused := False;
end;

function TCountingPatchTable.CountsPaused: Boolean;
begin
  Result := FPaused;
end;

{ the $CC-entered form }

function TCountingPatchTable.EnteredSite(VA: UInt64; out Module: TModule): TSite;
begin
  Result := nil;
  Module := ModuleHolding(VA);
  if Module = nil then
    Exit;
  var Site := FindSite(Module, Cardinal(VA - Module.Base));
  if (Site <> nil) and (Site.Form = cfEntered) then
    Result := Site;
end;

function TCountingPatchTable.EnteredSiteAt(VA: UInt64; out Copy: UInt64; out Away: Boolean): Boolean;
begin
  Copy := 0;
  Away := False;
  var Module: TModule;
  var Site := EnteredSite(VA, Module);
  if (Site = nil) or (Site.State <> cssInstalled) then
    Exit(False);
  Copy := Site.Trampoline;
  Away := Site.Away;
  Result := True;
end;

function TCountingPatchTable.EnteredHeldAnInt3(VA: UInt64): Boolean;
begin
  var Module: TModule;
  Result := EnteredSite(VA, Module) <> nil;
end;

procedure TCountingPatchTable.CountEntered(VA: UInt64);
begin
  var Module: TModule;
  var Site := EnteredSite(VA, Module);
  if Site = nil then
    Exit;
  Inc(Site.LastCount);
  Inc(FEnteredPasses);
end;

function TCountingPatchTable.TakeEnteredByteAway(VA: UInt64): Boolean;
begin
  var Module: TModule;
  var Site := EnteredSite(VA, Module);
  if (Site = nil) or (Site.State <> cssInstalled) then
    Exit(False);
  if Site.Away then
    Exit(True);
  var Now: Byte := 0;
  if not FMemory.Code.Read(VA, @Now, 1) then
    Exit(False);
  if Now <> INT3 then begin
    // The program wrote there: its byte, and the site given up.
    MarkLost(Site);
    Exit(False);
  end;
  if not FMemory.Code.Write(VA, @Site.Saved[0], 1) then
    Exit(False);
  Site.Away := True;
  Result := True;
end;

procedure TCountingPatchTable.PutEnteredByteBack(VA: UInt64);
begin
  var Module: TModule;
  var Site := EnteredSite(VA, Module);
  if (Site = nil) or not Site.Away then
    Exit;
  Site.Away := False;
  if Site.State <> cssInstalled then
    Exit;
  var Now: Byte := 0;
  if not FMemory.Code.Read(VA, @Now, 1) then
    Exit;
  // A breakpoint planted meanwhile wrote the $CC itself.
  if Now = INT3 then
    Exit;
  if (Now <> Site.Saved[0]) or not FMemory.Code.Write(VA, @Site.Patch[0], 1) then
    MarkLost(Site);
end;

function TCountingPatchTable.Counts(const Key: string): TArray<TCountingProbeCount>;
begin
  var Sum := TDictionary<Cardinal, UInt64>.Create;
  var Inexact := TDictionary<Cardinal, Boolean>.Create;
  try
    var Kept: TDictionary<Cardinal, UInt64>;
    if FKept.TryGetValue(Key, Kept) then
      for var Pair in Kept do
        Sum.AddOrSetValue(Pair.Key, Pair.Value);
    var KeptInexact: TDictionary<Cardinal, Boolean>;
    if FKeptInexact.TryGetValue(Key, KeptInexact) then
      for var Rva in KeptInexact.Keys do
        Inexact.AddOrSetValue(Rva, True);
    for var Module in FModules do begin
      if Module.Key <> Key then
        Continue;
      ReadCounters(Module);
      for var Site in Module.Sites do begin
        if Site.Timing then
          Continue;
        var Old: UInt64 := 0;
        Sum.TryGetValue(Site.LineRva, Old);
        Sum.AddOrSetValue(Site.LineRva, Old + Recorded(Site));
        if StoppedCounting(Site.State, Site.Reusable) then
          Inexact.AddOrSetValue(Site.LineRva, True);
      end;
    end;
    var Keys := Sum.Keys.ToArray;
    TArray.Sort<Cardinal>(Keys);
    SetLength(Result, Length(Keys));
    for var I := 0 to High(Keys) do begin
      Result[I].Rva   := Keys[I];
      Result[I].Count := Sum[Keys[I]];
      Result[I].Exact := not Inexact.ContainsKey(Keys[I]);
    end;
  finally
    Inexact.Free;
    Sum.Free;
  end;
end;

function TCountingPatchTable.Sites(Base: UInt64; IncludeTiming: Boolean): TArray<TCountingSiteInfo>;
begin
  Result := nil;
  var Module := ModuleAt(Base);
  if Module = nil then
    Exit;
  SetLength(Result, Length(Module.BySite));
  var I := 0;
  for var Site in Module.BySite do begin
    // Timing sites are no line's probe.
    if Site.Timing and not IncludeTiming then
      Continue;
    Result[I] := Default(TCountingSiteInfo);
    Result[I].LineRva := Site.LineRva;
    Result[I].SiteRva := Site.SiteRva;
    Result[I].Form := Site.Form;
    Result[I].SpanLength := Site.Span;
    Result[I].WrittenLength := Site.Written;
    Result[I].State := Site.State;
    Result[I].Trampoline := Site.Trampoline;
    Result[I].TrampolineLength := Site.TrampLen;
    Result[I].CopyOffset := Site.CopyOffset;
    Result[I].Counter := Site.Counter;
    Result[I].InPlace := (Site.Form = cfEntered) and (Site.Trampoline = 0);
    Inc(I);
  end;
  SetLength(Result, I);
end;

{ mappings that go }

procedure TCountingPatchTable.DropModule(Module: TModule);
begin
  ReadCounters(Module);
  KeepCounts(Module);
  FLock.Enter;
  try
    var Kept: TArray<TTrampRef> := nil;
    SetLength(Kept, Length(FTramps));
    var N := 0;
    for var Ref in FTramps do
      if Ref.Module <> Module then begin
        Kept[N] := Ref;
        Inc(N);
      end;
    SetLength(Kept, N);
    FTramps := Kept;
    for var Site in Module.Sites do begin
      if Site.State = cssInstalled then
        Dec(FInstalled[Site.Form]);
      Dec(FSiteCount);
      if Site.Form = cfEntered then
        Dec(FEnteredCount);
    end;
    FModules.Remove(Module);
  finally
    FLock.Leave;
  end;
end;

procedure TCountingPatchTable.ModuleUnloaded(Base: UInt64);
begin
  var Module := ModuleAt(Base);
  if Module <> nil then
    DropModule(Module);
end;

procedure TCountingPatchTable.ProcessGone;
begin
  while FModules.Count > 0 do
    DropModule(FModules[FModules.Count - 1]);
  FPools.Clear;
  FTramps := nil;
  FSiteCount := 0;
  FEnteredCount := 0;
end;

procedure TCountingPatchTable.CountFaultRedirected;
begin
  Inc(FFaults);
end;

procedure TCountingPatchTable.CountStepThrough;
begin
  Inc(FSteps);
end;

function TCountingPatchTable.Stats: TCountingPatchStats;
begin
  Result := Default(TCountingPatchStats);
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Result.Installed[Form] := FInstalled[Form];
  Result.Withdrawn := FWithdrawn;
  Result.Lost := FLost;
  Result.FaultsRedirected := FFaults;
  Result.PoolBytes := FPoolBytes;
  Result.TrampolineBytes := FTrampBytes;
  Result.StepsThroughTrampolines := FSteps;
  Result.SitesExamined := FExamined;
  Result.EnteredPasses := FEnteredPasses;
  for var Module in FModules do
    for var Site in Module.Sites do
      if (Site.Form = cfEntered) and (Site.State = cssInstalled) and (Site.Trampoline = 0) then
        Inc(Result.EnteredInPlace);
end;

end.
