unit TimingProbeForms;

// Where the routine-level timing of a routine is measured
// (docs/PROFILER_COVERAGE_PLAN.md, increment 14; mechanism in
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing").
//
// A timed routine carries an ENTRY site on its first instruction and, on x64,
// an EXIT site on every `ret` that leaves it. Both are patches of the kind the
// counting probes use (CountingPatches.pas): a five-byte `jmp`, or on x64 the
// call form where the system unwinder reads, leading to a trampoline whose
// payload calls the timing runtime in the target (ProfilerRuntime\).
//
//   entry   T:  push id | call [enter] | the displaced run, re-based | jmp S + n
//   exit    T:  the epilogue before the ret, re-based | push id | call [leave] | ret
//
// The entry site's span is the routine's first instructions: the stack pointer
// the payload records is the one the routine was entered with, the address of
// its return address. The exit site's span ENDS with the `ret`, so that the
// payload runs after the epilogue, with the same stack pointer: that equality
// is what tells an exit of the frame from a `ret` that is not one.
//
// What the spans may hold is what a counting span may hold (the jump rule of
// CountingProbeForms.pas), with two differences:
//
//   * a line start strictly inside a span is allowed: no line probe goes into
//     a timed routine, and a breakpoint planted there later takes the site
//     away first (the engine's rule for every span);
//   * an exit span holds only instructions that fall through (the epilogue),
//     then the `ret`; an entry span holds no `ret` and no call.
//
// On x86, where 45 % of the exits of a large image are too short for a patch
// (increment 0), a routine may be timed by its entry site alone: the runtime
// replaces the return address on entry with a thunk of its own, which records
// the exit and returns where the routine would have (ReplaceReturnAddress).
// Which routines take that is the caller's choice (TTimingSiteOptions).
//
// No engine, no process, no store: pure functions over an analysis.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils,
  Disassembler, RoutineAnalysis, InsnRelocator, CountingProbeForms;

type
  /// <summary>Why a timing site got no form.</summary>
  TTimingSiteReason = (
    /// <summary>A form was chosen.</summary>
    tsrChosen,
    /// <summary>The routine was not analysed completely: no multi-byte patch
    /// goes anywhere in it.</summary>
    tsrRoutineIncomplete,
    /// <summary>The routine's entry is named only by a MAP (x86 anonymous
    /// methods): nothing proves it to be code.</summary>
    tsrEntryUnproven,
    /// <summary>The instructions there do not make five bytes before a call,
    /// a branch, a <c>ret</c> or the end of the routine.</summary>
    tsrTooShort,
    /// <summary>A branch target, an address, a handler entry or a table lies
    /// strictly inside the only span that would do.</summary>
    tsrBarrierInSpan,
    /// <summary>x64: the span is where the system unwinder reads and the call
    /// form is not allowed.</summary>
    tsrUnwinderWindow,
    /// <summary>The relocator refuses an instruction of the span.</summary>
    tsrNotRelocatable,
    /// <summary>The routine's bytes are not at hand.</summary>
    tsrUnreadable,
    /// <summary>An exit that is not a <c>ret</c>: a jump out of the routine.</summary>
    tsrNotAReturn
  );

  /// <summary>One site of a timed routine.</summary>
  TTimingSitePlan = record
    /// <summary><c>cfJump</c>, <c>cfCallForm</c> (x64), or <c>cfNone</c>.</summary>
    Form: TCountingForm;
    /// <summary>Where the patch goes, module-relative.</summary>
    SiteRva: Cardinal;
    /// <summary>Bytes of the program the patch takes over at the site.</summary>
    SpanLength: Integer;
    /// <summary>Exit sites: the <c>ret</c>, module-relative (the last
    /// instruction of the span).</summary>
    ReturnRva: Cardinal;
    /// <summary>Why, when there is no form.</summary>
    Reason: TTimingSiteReason;
  end;

  /// <summary>What the choice may use.</summary>
  TTimingSiteOptions = record
    /// <summary>The call form, 64-bit code only.</summary>
    AllowCallForm: Boolean;
    /// <summary>x86: time a routine whose entry takes a site but one of whose
    /// exits does not by replacing its return address at entry. False leaves
    /// such a routine untimed.</summary>
    AllowReturnReplacement: Boolean;
    /// <summary>x86: replace the return address of EVERY timed routine and
    /// plant no exit site at all.</summary>
    ReturnReplacementOnly: Boolean;
    /// <summary>The default for a bitness.</summary>
    class function ForBitness(Is64: Boolean): TTimingSiteOptions; static;
  end;

  /// <summary>How a routine is timed.</summary>
  TTimingRoutinePlan = record
    /// <summary>The routine's first byte, module-relative: the key its results
    /// are kept under.</summary>
    RoutineRva: Cardinal;
    /// <summary>One past its last byte.</summary>
    EndRva: Cardinal;
    /// <summary>The entry site.</summary>
    Entry: TTimingSitePlan;
    /// <summary>One per exit of the routine (a <c>ret</c> that leaves it, or a
    /// jump out of it), whatever its form.</summary>
    Exits: TArray<TTimingSitePlan>;
    /// <summary>The routine is timed: its entry takes a site, and every exit
    /// does or the return address is replaced.</summary>
    Timed: Boolean;
    /// <summary>x86: the runtime replaces the return address at entry; the
    /// exit sites are not planted.</summary>
    ReplaceReturnAddress: Boolean;
    /// <summary>Why the routine is not timed, when it is not.</summary>
    Reason: TTimingSiteReason;
    /// <summary>Exits with a site.</summary>
    function ExitsWithASite: Integer;
  end;

  /// <summary>What a timing site does when it is reached.</summary>
  TTimingSiteKind = (
    /// <summary>The routine's first instruction: a frame opens.</summary>
    tskEntry,
    /// <summary>A <c>ret</c> of the routine: the frame closes.</summary>
    tskExit
  );

  /// <summary>One timing site to install.</summary>
  TTimingSiteRequest = record
    /// <summary>Entry or exit.</summary>
    Kind: TTimingSiteKind;
    /// <summary><c>cfJump</c> or <c>cfCallForm</c>.</summary>
    Form: TCountingForm;
    /// <summary>Where the patch goes, module-relative.</summary>
    SiteRva: Cardinal;
    /// <summary>Bytes of the program the patch takes over.</summary>
    SpanLength: Integer;
    /// <summary>What the payload pushes: the routine's id, with
    /// <c>TIMING_ID_REPLACE_RETURN</c> on an x86 entry whose routine has an exit
    /// no site fits.</summary>
    Id: Cardinal;
  end;

  /// <summary>One request to install the timing sites of a loaded module.</summary>
  TTimingArmRequest = record
    /// <summary>Load address of the module.</summary>
    ModuleBase: UInt64;
    /// <summary>The name the module's sites are kept under.</summary>
    ResultKey: string;
    /// <summary>The sites.</summary>
    Sites: TArray<TTimingSiteRequest>;
    /// <summary>As for counting probes: must be True for a process attached to
    /// with killOnDetach false.</summary>
    AcceptBytesLeftBehindIfTheDebuggerDies: Boolean;
  end;

  /// <summary>The dimensions of the arena the runtime writes into.</summary>
  TTimingArenaDims = record
    /// <summary>Threads that can be timed in the life of the process.</summary>
    MaxThreads: Cardinal;
    /// <summary>Open frames per thread; deeper entries are dropped and counted.</summary>
    ShadowDepth: Cardinal;
    /// <summary>Call-tree nodes, every thread together.</summary>
    NodeCapacity: Cardinal;
    /// <summary>The default for a bitness: about 60 MB of committed memory in a
    /// 64-bit target, 15 MB in a 32-bit one (pages the runtime never touches
    /// cost no physical memory).</summary>
    class function ForBitness(Is64: Boolean): TTimingArenaDims; static;
  end;

  /// <summary>The timing runtime of the debugged process.</summary>
  TTimingRuntimeState = record
    /// <summary>The runtime is loaded and attached to its arena.</summary>
    Loaded: Boolean;
    /// <summary>The DLL that was loaded.</summary>
    DllPath: string;
    /// <summary>Its load address in the target.</summary>
    ModuleBase: UInt64;
    /// <summary>Address of the arena in the target.</summary>
    Arena: UInt64;
    /// <summary>Its size in bytes.</summary>
    ArenaSize: UInt64;
    /// <summary>The dimensions it was allocated with.</summary>
    Dims: TTimingArenaDims;
    /// <summary>The entry stub.</summary>
    EnterHandler: UInt64;
    /// <summary>The exit stub.</summary>
    LeaveHandler: UInt64;
    /// <summary>x86: the thunk a replaced return address leads to; 0 on x64.</summary>
    ReturnThunk: UInt64;
    /// <summary>Time the load took, the two calls made in the target included.</summary>
    LoadMilliseconds: Double;
    /// <summary>Where the runtime reads the clock (its export ProfRtTicks): a
    /// place a thread reaches only inside the runtime with its guard taken.
    /// For tests and diagnostics.</summary>
    TicksRoutine: UInt64;
  end;

  /// <summary>The engine's entry points for routine timing: the runtime in
  /// the target, and the entry and exit sites, which are sites of the counting
  /// table (CountingPatches.pas) and share its overlay, address map, fault
  /// redirect and withdrawal. The engine class implements it; callers reach it
  /// with <c>Supports</c>. Every method runs on the thread that pumps the debug
  /// events.</summary>
  ITimingPatchTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7319}']
    /// <summary>Loads the runtime into the target and attaches it to an arena
    /// the engine allocates there. Once per process: a second call answers the
    /// state of the first.</summary>
    /// <remarks>Two calls are made in the target on the stopped thread:
    /// <c>LoadLibraryExW(path, 0, DONT_RESOLVE_DLL_REFERENCES)</c> and the
    /// runtime's <c>ProfRtAttach</c>. Refused while the process is not stopped,
    /// at a stop on an exception, inside another call, and while a thread holds
    /// the loader lock.</remarks>
    /// <param name="DllPath">The runtime of the target's bitness.</param>
    /// <param name="Dims">The arena's dimensions.</param>
    /// <param name="State">The runtime.</param>
    /// <param name="Refusal">Why it was not loaded.</param>
    function LoadTimingRuntime(const DllPath: string; const Dims: TTimingArenaDims; out State: TTimingRuntimeState;
      out Refusal: string): Boolean;
    /// <summary>The runtime of the process; <c>Loaded</c> False when none.</summary>
    function TimingRuntimeState: TTimingRuntimeState;
    /// <summary>Installs timing sites in a module, each checked against the
    /// live process as a counting site is.</summary>
    /// <param name="Request">Module, key, sites.</param>
    /// <param name="Outcome">What was installed.</param>
    /// <param name="Refusal">Why the request was refused as a whole.</param>
    /// <returns>False when refused as a whole (no runtime, no process, no
    /// module there, an attached process without the acceptance).</returns>
    function ArmTimingSites(const Request: TTimingArmRequest; out Outcome: TCountingArmOutcome;
      out Refusal: string): Boolean;
    /// <summary>Takes the timing sites of a module away; the runtime and its
    /// arena stay.</summary>
    /// <param name="ModuleBase">Load address; 0 for every module.</param>
    function DisarmTimingSites(ModuleBase: UInt64): TCountingDisarmOutcome;
    /// <summary>Reads bytes of the arena.</summary>
    /// <param name="Offset">From the arena's start.</param>
    /// <param name="Buf">Receives them.</param>
    /// <param name="Size">How many.</param>
    /// <returns>False without a runtime, outside the arena, or when the read fails.</returns>
    function ReadTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>Writes bytes of the arena (the header's debugger fields).</summary>
    /// <param name="Offset">From the arena's start.</param>
    /// <param name="Buf">The bytes.</param>
    /// <param name="Size">How many.</param>
    function WriteTimingArena(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;
    /// <summary>True for a 64-bit target.</summary>
    function TimingTargetIs64Bit: Boolean;
  end;

/// <summary>Chooses the sites that time one routine.</summary>
/// <param name="Mode">Machine mode of the code.</param>
/// <param name="Analysis">The routine's analysis.</param>
/// <param name="Code">The routine's own bytes, from <c>Analysis.StartRva</c>
/// (the program's bytes: never a patch).</param>
/// <param name="CodeAddress">The address of <c>Analysis.StartRva</c> in the
/// address space the bytes come from.</param>
/// <param name="EntryUnproven">The routine is known from a MAP only.</param>
/// <param name="Options">What may be used.</param>
/// <returns>The plan.</returns>
function ChooseTimingSites(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; EntryUnproven: Boolean; const Options: TTimingSiteOptions): TTimingRoutinePlan;

/// <summary>Text of a reason, for reports.</summary>
/// <param name="Reason">The reason.</param>
/// <returns>One clause of English.</returns>
function TimingSiteReasonText(Reason: TTimingSiteReason): string;

implementation

{ TTimingSiteOptions }

class function TTimingSiteOptions.ForBitness(Is64: Boolean): TTimingSiteOptions;
begin
  Result := Default(TTimingSiteOptions);
  Result.AllowCallForm := Is64;
  Result.AllowReturnReplacement := not Is64;
end;

{ TTimingArenaDims }

class function TTimingArenaDims.ForBitness(Is64: Boolean): TTimingArenaDims;
begin
  if Is64 then begin
    Result.MaxThreads   := 1024;
    Result.ShadowDepth  := 512;
    Result.NodeCapacity := 512 * 1024;
    Exit;
  end;
  Result.MaxThreads   := 256;
  Result.ShadowDepth  := 512;
  Result.NodeCapacity := 128 * 1024;
end;

{ TTimingRoutinePlan }

function TTimingRoutinePlan.ExitsWithASite: Integer;
begin
  Result := 0;
  for var Item in Exits do
    if Item.Form <> cfNone then
      Inc(Result);
end;

{ the choice }

function NoSite(Reason: TTimingSiteReason): TTimingSitePlan;
begin
  Result := Default(TTimingSitePlan);
  Result.Form   := cfNone;
  Result.Reason := Reason;
end;

function Relocatable(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; Site: Cardinal; Count: Integer; EndsWithReturn: Boolean): Boolean;
begin
  var Offset := Integer(Site - Analysis.StartRva);
  if (Offset < 0) or (Offset + Count > Length(Code)) then
    Exit(False);
  var Relocation := PrepareRelocation(Mode, CodeAddress + UInt64(Offset), @Code[Offset], Count,
    Default(TRelocOptions));
  if not Relocation.Ok then
    Exit(False);
  // An exit span ends with its ret: nothing runs off its end.
  Result := Relocation.HasContinuation <> EndsWithReturn;
end;

function InWindow(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; Site: Cardinal;
  Count: Integer): Boolean;
begin
  if Mode <> dmmLong64 then
    Exit(False);
  for var K := 0 to Count - 1 do
    if Analysis.FlagsAt(Site + Cardinal(K)) and rbfWindow <> 0 then
      Exit(True);
  Result := False;
end;

function BarrierStrictlyInside(const Analysis: TRoutineAnalysis; Site: Cardinal; Count: Integer): Boolean;
begin
  for var K := 1 to Count - 1 do
    if Analysis.FlagsAt(Site + Cardinal(K)) and (rbfBarrier or rbfData) <> 0 then
      Exit(True);
  Result := False;
end;

// The form of a span that passed every other point: a jump, or on x64 the call
// form where the unwinder reads.
function FormOf(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; Site: Cardinal; Count: Integer;
  const Options: TTimingSiteOptions): TTimingSitePlan;
begin
  Result := NoSite(tsrChosen);
  Result.SiteRva    := Site;
  Result.SpanLength := Count;
  if not InWindow(Mode, Analysis, Site, Count) then begin
    Result.Form := cfJump;
    Exit;
  end;
  if Options.AllowCallForm and (Mode = dmmLong64) then begin
    Result.Form := cfCallForm;
    Exit;
  end;
  Result := NoSite(tsrUnwinderWindow);
end;

// The routine's first instructions, five bytes or more of them, none a call, a
// branch out or a ret.
function ChooseEntry(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Options: TTimingSiteOptions): TTimingSitePlan;
begin
  var Site := Analysis.StartRva;
  var Count := 0;
  while Count < RELOC_PATCH_LENGTH do begin
    var Rva := Site + Cardinal(Count);
    var Step := Analysis.InstructionLength(Rva);
    if (Step <= 0) or (UInt64(Rva) + UInt64(Step) > UInt64(Analysis.EndRva)) then
      Exit(NoSite(tsrTooShort));
    if Analysis.KindAt(Rva) in [rikCall, rikCallIndirect, rikReturn, rikInt3, rikTrap, rikJumpIndirect,
      rikJumpTable, rikJumpSlot, rikJumpFar, rikJumpFinally] then
      Exit(NoSite(tsrTooShort));
    Inc(Count, Step);
  end;
  if BarrierStrictlyInside(Analysis, Site, Count) then
    Exit(NoSite(tsrBarrierInSpan));
  if not Relocatable(Mode, Analysis, Code, CodeAddress, Site, Count, False) then
    Exit(NoSite(tsrNotRelocatable));
  Result := FormOf(Mode, Analysis, Site, Count, Options);
end;

// The proven instruction that ends exactly at Rva, or -1.
function InstructionBefore(const Analysis: TRoutineAnalysis; Rva: Cardinal): Int64;
begin
  if Rva <= Analysis.StartRva then
    Exit(-1);
  var At := Rva - 1;
  while At >= Analysis.StartRva do begin
    var Flag := Analysis.FlagsAt(At);
    if Flag and rbfBoundary <> 0 then begin
      if UInt64(At) + UInt64(Analysis.InstructionLength(At)) = Rva then
        Exit(At);
      Exit(-1);
    end;
    if Flag and rbfInterior = 0 then
      Exit(-1);
    if At = Analysis.StartRva then
      Break;
    Dec(At);
  end;
  Result := -1;
end;

// The shortest run of whole instructions that ends with the ret at ReturnRva
// and makes five bytes: the epilogue in front of it, instructions that only
// fall through. The ret itself is never a place control may arrive at from
// elsewhere when anything comes before it in the span.
function ChooseExit(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Item: TRoutineExit; const Options: TTimingSiteOptions): TTimingSitePlan;
begin
  if Item.Kind <> rekReturn then
    Exit(NoSite(tsrNotAReturn));
  var RetLength := Analysis.InstructionLength(Item.Rva);
  if RetLength <= 0 then
    Exit(NoSite(tsrTooShort));
  var SpanEnd := Item.Rva + Cardinal(RetLength);
  var Site := Item.Rva;
  while SpanEnd - Site < RELOC_PATCH_LENGTH do begin
    // Site is about to be strictly inside the span.
    if Analysis.FlagsAt(Site) and (rbfBarrier or rbfData) <> 0 then
      Exit(NoSite(tsrBarrierInSpan));
    var Before := InstructionBefore(Analysis, Site);
    if Before < 0 then
      Exit(NoSite(tsrTooShort));
    if Analysis.KindAt(Cardinal(Before)) <> rikOther then
      Exit(NoSite(tsrTooShort));
    Site := Cardinal(Before);
  end;
  var Count := Integer(SpanEnd - Site);
  if BarrierStrictlyInside(Analysis, Site, Count) then
    Exit(NoSite(tsrBarrierInSpan));
  if not Relocatable(Mode, Analysis, Code, CodeAddress, Site, Count, True) then
    Exit(NoSite(tsrNotRelocatable));
  Result := FormOf(Mode, Analysis, Site, Count, Options);
  Result.ReturnRva := Item.Rva;
end;

function ChooseTimingSites(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; EntryUnproven: Boolean; const Options: TTimingSiteOptions): TTimingRoutinePlan;
begin
  Result := Default(TTimingRoutinePlan);
  Result.RoutineRva := Analysis.StartRva;
  Result.EndRva     := Analysis.EndRva;
  Result.Entry      := NoSite(tsrRoutineIncomplete);
  Result.Reason     := tsrRoutineIncomplete;
  if Length(Code) = 0 then begin
    Result.Entry  := NoSite(tsrUnreadable);
    Result.Reason := tsrUnreadable;
    Exit;
  end;
  if EntryUnproven then begin
    Result.Entry  := NoSite(tsrEntryUnproven);
    Result.Reason := tsrEntryUnproven;
    Exit;
  end;
  if not Analysis.Complete then
    Exit;
  Result.Entry := ChooseEntry(Mode, Analysis, Code, CodeAddress, Options);
  var EntryEnd := UInt64(Result.Entry.SiteRva) + UInt64(Result.Entry.SpanLength);
  var AllExits := True;
  var FirstFailure := tsrChosen;
  for var Item in Analysis.Exits do begin
    if Item.Role <> rerRoutineExit then
      Continue;
    var Site := ChooseExit(Mode, Analysis, Code, CodeAddress, Item, Options);
    Site.ReturnRva := Item.Rva;
    // A routine so short that an exit span would reach into the entry span.
    if (Site.Form <> cfNone) and (Result.Entry.Form <> cfNone) and (Site.SiteRva < EntryEnd) then begin
      Site.Form := cfNone;
      Site.Reason := tsrTooShort;
    end;
    Result.Exits := Result.Exits + [Site];
    if Site.Form = cfNone then begin
      AllExits := False;
      if FirstFailure = tsrChosen then
        FirstFailure := Site.Reason;
    end;
  end;
  if Result.Entry.Form = cfNone then begin
    Result.Reason := Result.Entry.Reason;
    Exit;
  end;
  var Replace := (Mode = dmmLegacy32) and
    (Options.ReturnReplacementOnly or ((not AllExits) and Options.AllowReturnReplacement));
  if Replace then begin
    Result.ReplaceReturnAddress := True;
    Result.Timed  := True;
    Result.Reason := tsrChosen;
    Exit;
  end;
  // A routine with no exit at all (it ends in a call that never returns) is
  // timed by its entry: its frame closes when the stack shows it gone.
  Result.Timed  := AllExits;
  Result.Reason := FirstFailure;
end;

function TimingSiteReasonText(Reason: TTimingSiteReason): string;
begin
  case Reason of
    tsrChosen:            Result := 'a form fits';
    tsrRoutineIncomplete: Result := 'the routine was not analysed completely';
    tsrEntryUnproven:     Result := 'the routine''s entry is named only by a MAP';
    tsrTooShort:          Result := 'the instructions there do not make five bytes before a call, a branch or a ret';
    tsrBarrierInSpan:     Result := 'a branch target, an address, a handler entry or a table lies inside the span';
    tsrUnwinderWindow:    Result := 'the span is where the x64 unwinder reads and the call form is not allowed';
    tsrNotRelocatable:    Result := 'an instruction of the span cannot be relocated';
    tsrUnreadable:        Result := 'the routine''s bytes are not at hand';
    tsrNotAReturn:        Result := 'the exit is a jump out of the routine, not a ret';
  else
    Result := '?';
  end;
end;

end.
