unit CountingProbeForms;

// The counting forms of a line probe (docs/PROFILER_COVERAGE_PLAN.md, "Line
// probes", increment 10; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting
// probes"): which form a confirmed line record gets, and the types through
// which a caller asks the engine for them.
//
// A counting probe survives its own hit, so whatever it overwrites has to run
// somewhere else. Four forms are built, in the order of their cost (the
// fourth, the $CC-entered form, only when exact counts are asked for: one
// debug event per pass, for the records none of the others fits):
//
//   retargeted call   the call that ends the line's first straight-line block
//                     keeps its address and its return address; only its
//                     target changes, to a trampoline that counts and JUMPS on
//                     to the real callee. A call through memory of five bytes
//                     or more is re-encoded as nops and a five-byte call.
//   jump              a five-byte `jmp` at a site of the line's first block,
//                     to a trampoline: payload, the displaced instructions
//                     re-based (InsnRelocator.pas), a jump back.
//   call form (x64)   the same with a five-byte `call`, whose trampoline first
//                     drops the address the call pushed. For a site the system
//                     unwinder may read (rule 6 of the jump rule).
//   entered by $CC    one $CC on the record; the debugger counts the pass and
//                     sends the thread to a copy of the instruction (which
//                     jumps back), or steps it in place when the relocator
//                     refuses it (a call).
//
// The choice is made here from the routine analysis alone (RoutineAnalysis.pas)
// and the program's bytes: it is the same for a file and for a live module, so
// a tool can measure the shares on a binary that is never run. What only a live
// process can answer (rule 5: a breakpoint inside the span, a thread standing
// inside it) is checked by the engine at the moment of the write.
//
// The jump rule, as checked here for a site S in the line's first block, with
// the span [S, S + n) the shortest run of whole instructions of at least five
// bytes:
//
//   1. the routine was analysed completely;
//   2. the span is proven instructions inside the routine;
//   3. no byte strictly inside the span can be reached other than by falling
//      through, or is named as an address, or starts another line, or is a
//      table;
//   4. every instruction of the span can be relocated, and none is a call;
//   6. on x64 no instruction of the span is in the window of a return address.
//
// A retargeted call writes only inside a call instruction the analysis proved
// and leaves it a call: it needs a confirmed record, not a complete routine.
//
// No engine, no process, no store: pure functions over an analysis.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils,
  Disassembler, RoutineAnalysis, InsnRelocator;

const
  /// <summary>Longest span a counting patch owns at its site: a run of whole
  /// instructions that starts within the first five bytes, so at most four
  /// bytes plus the longest instruction.</summary>
  COUNTING_MAX_SPAN = 4 + 15;

type
  /// <summary>The form a counting probe takes at its site.</summary>
  TCountingForm = (
    /// <summary>No counting form fits.</summary>
    cfNone,
    /// <summary>A call already there, with its target changed to a trampoline
    /// that counts and jumps on to the callee.</summary>
    cfRetargetedCall,
    /// <summary>A five-byte <c>jmp</c> to a trampoline: payload, displaced
    /// instructions, jump back.</summary>
    cfJump,
    /// <summary>x64: a five-byte <c>call</c> to a trampoline that drops the
    /// address the call pushed, then counts and runs the displaced
    /// instructions. Where the system unwinder may read the site.</summary>
    cfCallForm,
    /// <summary>One <c>$CC</c> on the line record. The debugger counts each
    /// pass and runs the instruction: from a relocated copy that jumps back
    /// when the relocator takes it, otherwise stepped in place (the program's
    /// byte for one single step). One debug event per pass, two in place: for
    /// records no cheaper form fits, and only when exact counts are asked
    /// for.</summary>
    cfEntered
  );

  /// <summary>Why a record got the form it got, or none.</summary>
  TCountingFormReason = (
    /// <summary>A form was chosen.</summary>
    cfrChosen,
    /// <summary>The record is not confirmed as an instruction boundary.</summary>
    cfrNotConfirmed,
    /// <summary>The routine was not analysed completely, and the line's block
    /// ends with no call that could be retargeted.</summary>
    cfrRoutineIncomplete,
    /// <summary>No site of the block starts five bytes of proven instructions
    /// inside the routine.</summary>
    cfrTooShort,
    /// <summary>Every candidate span has a branch target, an address, a line
    /// start or a table strictly inside it.</summary>
    cfrBarrierInSpan,
    /// <summary>Every candidate span holds a call.</summary>
    cfrCallInSpan,
    /// <summary>x64: every candidate site is in the window of a return address
    /// and the call form is not allowed.</summary>
    cfrUnwinderWindow,
    /// <summary>Every candidate span holds an instruction the relocator
    /// refuses (<c>RelocRefusal</c> says which, for the first one).</summary>
    cfrNotRelocatable,
    /// <summary>The routine's bytes are not at hand.</summary>
    cfrUnreadable,
    /// <summary>The routine is known from a MAP only (x86: the body of an
    /// anonymous method): nothing in the binary proves its entry to be code,
    /// and a multi-byte patch is not written on a decode that may have started
    /// in data.</summary>
    cfrEntryUnproven
  );

  /// <summary>What the choice may use.</summary>
  TCountingFormOptions = record
    /// <summary>Retarget a direct call that ends the line's block.</summary>
    AllowRetarget: Boolean;
    /// <summary>Retarget a call through memory of five bytes or more, as nops
    /// and a five-byte call.</summary>
    AllowIndirectRetarget: Boolean;
    /// <summary>The jump form.</summary>
    AllowJump: Boolean;
    /// <summary>The call form (64-bit code only; on x86 nothing needs it: a
    /// site the call form could take, the jump takes too).</summary>
    AllowCallForm: Boolean;
    /// <summary>Tests only: ignore rule 6, so that a jump goes where the x64
    /// system unwinder reads it. The negative control of rule 6. Never set in
    /// production.</summary>
    IgnoreUnwinderWindows: Boolean;
    /// <summary>The <c>$CC</c>-entered form for a confirmed record no patch
    /// fits: exact, at a debug event per pass. Asked for by a collection with
    /// exact counts; without it such a record gets <c>cfNone</c>.</summary>
    AllowEntered: Boolean;
    /// <summary>Every patch form, rule 6 kept; not the <c>$CC</c>-entered
    /// form, which costs a debug event per pass and is asked for apart.</summary>
    class function AllForms: TCountingFormOptions; static;
  end;

  /// <summary>The counting form chosen for one line record.</summary>
  TCountingFormChoice = record
    /// <summary>The line record, module-relative: the key results are kept
    /// under.</summary>
    LineRva: Cardinal;
    /// <summary>The form; <c>cfNone</c> when none fits.</summary>
    Form: TCountingForm;
    /// <summary>Where the patch goes, module-relative. Inside the line's
    /// first straight-line block, so it runs once per entry into the line.</summary>
    SiteRva: Cardinal;
    /// <summary>Bytes of the program the patch takes over at the site: the
    /// displaced run for the jump and the call form, the call instruction for
    /// a retargeted call.</summary>
    SpanLength: Integer;
    /// <summary>Why.</summary>
    Reason: TCountingFormReason;
    /// <summary>For <c>cfrNotRelocatable</c>: the relocator's refusal.</summary>
    RelocRefusal: TRelocRefusal;
  end;

  /// <summary>One line record and its counter, as read from the engine.</summary>
  TCountingProbeCount = record
    /// <summary>The line record, module-relative.</summary>
    Rva: Cardinal;
    /// <summary>Times the line was entered while the probe was installed.</summary>
    Count: UInt64;
    /// <summary>False when the count is a lower bound: a site of the record
    /// stopped counting before the end (taken away for a fault, a breakpoint
    /// inside its span or a write over it, or its bytes were overwritten), so
    /// the line may have run more often.</summary>
    Exact: Boolean;
  end;

  /// <summary>What became of one counting site in the target.</summary>
  TCountingSiteState = (
    /// <summary>The patch is in the target.</summary>
    cssInstalled,
    /// <summary>Taken away, the program's bytes back; the counter stays.</summary>
    cssWithdrawn,
    /// <summary>The bytes were no longer the patch's when they were to be
    /// given back: something else wrote there. Left alone.</summary>
    cssLost
  );

  /// <summary>One counting site as the engine keeps it, for reports and
  /// tests.</summary>
  TCountingSiteInfo = record
    /// <summary>The line record, module-relative.</summary>
    LineRva: Cardinal;
    /// <summary>The site, module-relative.</summary>
    SiteRva: Cardinal;
    /// <summary>The form.</summary>
    Form: TCountingForm;
    /// <summary>Bytes of the program the site owns.</summary>
    SpanLength: Integer;
    /// <summary>Bytes the patch wrote at the site.</summary>
    WrittenLength: Integer;
    /// <summary>What became of it.</summary>
    State: TCountingSiteState;
    /// <summary>Address of the trampoline.</summary>
    Trampoline: UInt64;
    /// <summary>Its length.</summary>
    TrampolineLength: Integer;
    /// <summary>Offset in the trampoline of the relocated code (the copy, or
    /// the jump to the callee).</summary>
    CopyOffset: Integer;
    /// <summary>Address of the counter; 0 for the <c>$CC</c>-entered form,
    /// whose counter is kept by the debugger.</summary>
    Counter: UInt64;
    /// <summary><c>$CC</c>-entered form without a copy: the instruction is
    /// stepped in place at every pass.</summary>
    InPlace: Boolean;
  end;

  /// <summary>Why the engine did not install a site it was asked for.</summary>
  TCountingSiteRefusal = (
    /// <summary>Installed.</summary>
    csrNone,
    /// <summary>The plan has no form.</summary>
    csrNoForm,
    /// <summary>Outside the module, or a site already counted there.</summary>
    csrBadSite,
    /// <summary>The bytes could not be read.</summary>
    csrUnreadable,
    /// <summary>The bytes in the target are not the program's: a probe of
    /// another kind is there.</summary>
    csrNotTheProgramsBytes,
    /// <summary>Rule 5: a breakpoint is planted strictly inside the span.</summary>
    csrBreakpointInSpan,
    /// <summary>Rule 5: a thread stands strictly inside the span, or has a
    /// trap of a byte inside it on its way.</summary>
    csrThreadInSpan,
    /// <summary>The relocator refused the span now (it accepted it when the
    /// form was chosen: the bytes changed).</summary>
    csrNotRelocatable,
    /// <summary>No executable memory within reach.</summary>
    csrNoMemoryInReach,
    /// <summary>The independent check of the copy failed: a defect of the
    /// relocator, never installed.</summary>
    csrCheckFailed,
    /// <summary>The write failed.</summary>
    csrWriteFailed
  );

  /// <summary>One request to install counting probes in a loaded module.</summary>
  TCountingArmRequest = record
    /// <summary>Load address of the module.</summary>
    ModuleBase: UInt64;
    /// <summary>The name the counts are kept under; the same at every load.</summary>
    ResultKey: string;
    /// <summary>What the routine analysis chose for each record. A plan with
    /// <c>cfNone</c> is skipped.</summary>
    Plans: TArray<TCountingFormChoice>;
    /// <summary>As for one-shots: must be True for a process attached to with
    /// killOnDetach false.</summary>
    AcceptBytesLeftBehindIfTheDebuggerDies: Boolean;
  end;

  /// <summary>What one request did.</summary>
  TCountingArmOutcome = record
    /// <summary>Plans with a form.</summary>
    Requested: Integer;
    /// <summary>Installed, by form.</summary>
    Installed: array[TCountingForm] of Integer;
    /// <summary>Of those, installed under a breakpoint planted on the site.</summary>
    UnderBreakpoint: Integer;
    /// <summary>Not installed, by reason.</summary>
    Refused: array[TCountingSiteRefusal] of Integer;
    /// <summary>Trampoline bytes written.</summary>
    TrampolineBytes: Integer;
    /// <summary>Calls that wrote into the program's code.</summary>
    SiteWriteCalls: Integer;
    /// <summary>Time the call took, in milliseconds.</summary>
    Milliseconds: Double;
    /// <summary>The sites installed.</summary>
    function InstalledTotal: Integer;
    /// <summary>The sites refused.</summary>
    function RefusedTotal: Integer;
  end;

  /// <summary>What taking counting probes away did.</summary>
  TCountingDisarmOutcome = record
    /// <summary>Sites whose bytes went back to the program.</summary>
    Restored: Integer;
    /// <summary>Of those, under a breakpoint, which took the program's byte.</summary>
    UnderBreakpoint: Integer;
    /// <summary>Sites whose bytes were no longer the patch's: left alone.</summary>
    Lost: Integer;
    /// <summary>Threads moved out of a span before its bytes went back.</summary>
    ThreadsMoved: Integer;
  end;

  /// <summary>Counters of the counting probes, for reports and tests.</summary>
  TCountingPatchStats = record
    /// <summary>Sites installed now, by form.</summary>
    Installed: array[TCountingForm] of Integer;
    /// <summary>Sites withdrawn since the process started.</summary>
    Withdrawn: Integer;
    /// <summary>Sites lost (their bytes were no longer ours).</summary>
    Lost: Integer;
    /// <summary>Faults in a trampoline sent back to the program's own address.</summary>
    FaultsRedirected: Integer;
    /// <summary>Trampoline and counter memory reserved in the target, bytes.</summary>
    PoolBytes: UInt64;
    /// <summary>Trampoline bytes in use.</summary>
    TrampolineBytes: UInt64;
    /// <summary>Single steps that landed in a trampoline and were stepped on.</summary>
    StepsThroughTrampolines: Integer;
    /// <summary>Sites the range scans (the overlay for readers, the check
    /// before a memory write) have looked at since the process started: what
    /// the index of the sites saves.</summary>
    SitesExamined: Int64;
    /// <summary>Passes counted through a <c>$CC</c>-entered site: one debug
    /// event each (two for one stepped in place).</summary>
    EnteredPasses: Int64;
    /// <summary>Of the installed <c>$CC</c>-entered sites, those stepped in
    /// place (the relocator refused the instruction).</summary>
    EnteredInPlace: Integer;
    /// <summary>Every installed site.</summary>
    function InstalledTotal: Integer;
  end;

  /// <summary>The engine's entry points for counting probes: the counting
  /// half of the patch map (CodePatchMap.pas has the one-shot half). The
  /// engine class implements it; callers reach it with <c>Supports</c>. Every
  /// method runs on the thread that pumps the debug events, except
  /// <c>MapPatchedAddress</c>, which any thread may call.</summary>
  ICountingPatchTarget = interface
    ['{C9F2A1B0-4D3E-44F8-8A22-9F5D8E0C7315}']
    /// <summary>Installs a counting probe for each plan of a request.</summary>
    /// <remarks>Refused as a whole, with nothing written, when there is no
    /// live process, no module at <c>ModuleBase</c>, or for a process attached
    /// to with killOnDetach false without the acceptance. Threads are held for
    /// the writes unless the process is stopped. Each site is checked again
    /// against the live process (rule 5) and refused alone.</remarks>
    /// <param name="Request">Module, key, plans.</param>
    /// <param name="Outcome">What was installed.</param>
    /// <param name="Refusal">Why the request was refused as a whole.</param>
    /// <returns>False when refused as a whole.</returns>
    function ArmCountingProbes(const Request: TCountingArmRequest; out Outcome: TCountingArmOutcome;
      out Refusal: string): Boolean;
    /// <summary>Takes the counting probes of a module away; the counts stay
    /// and the trampolines stay allocated.</summary>
    /// <param name="ModuleBase">Load address; 0 for every module.</param>
    /// <returns>What was restored.</returns>
    function DisarmCountingProbes(ModuleBase: UInt64): TCountingDisarmOutcome;
    /// <summary>The counts kept under a result key: the live counters and the
    /// counts of mappings that are gone.</summary>
    /// <param name="ResultKey">The key the probes were installed with.</param>
    /// <returns>One entry per line record, ascending.</returns>
    function CountingProbeCounts(const ResultKey: string): TArray<TCountingProbeCount>;
    /// <summary>The counting sites of a module.</summary>
    /// <param name="ModuleBase">Load address.</param>
    /// <returns>By ascending site.</returns>
    function CountingProbeSites(ModuleBase: UInt64): TArray<TCountingSiteInfo>;
    /// <summary>Maps an address inside a trampoline, or inside the bytes a
    /// patch wrote, to the program's address it stands for.</summary>
    /// <param name="VA">Any address.</param>
    /// <param name="OriginalVA">The program's address.</param>
    /// <param name="StackAdjust">Bytes to add to the stack pointer of a thread
    /// standing at <c>VA</c> for the state at <c>OriginalVA</c>.</param>
    /// <returns>False when the address is none of ours.</returns>
    function MapPatchedAddress(VA: UInt64; out OriginalVA: UInt64; out StackAdjust: Integer): Boolean;
    /// <summary>Counters.</summary>
    function CountingPatchStats: TCountingPatchStats;
  end;

/// <summary>Chooses the counting form for one line record.</summary>
/// <param name="Mode">Machine mode of the code.</param>
/// <param name="Analysis">The analysis of the routine that holds the record.</param>
/// <param name="Code">The routine's own bytes, from <c>Analysis.StartRva</c>
/// (the program's bytes: never a patch).</param>
/// <param name="CodeAddress">The address of <c>Analysis.StartRva</c> in the
/// address space the bytes come from.</param>
/// <param name="Line">The record.</param>
/// <param name="Options">What may be used.</param>
/// <returns>The form, the site and the span, or <c>cfNone</c> with the reason.</returns>
function ChooseCountingForm(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Line: TRoutineLine; const Options: TCountingFormOptions): TCountingFormChoice;

/// <summary>The <c>$CC</c>-entered form for a record no cheaper form fits: on
/// the record itself, its span the instruction there. It asks for nothing but
/// a confirmed boundary, as a one-shot does: a <c>$CC</c> displaces nothing,
/// and the copy of the instruction is decoded at the install from the
/// program's bytes, only ever run by a thread that trapped on the record.</summary>
/// <param name="Analysis">The analysis of the routine that holds the record.</param>
/// <param name="Line">The record.</param>
/// <param name="Choice">Left as it is unless the form applies; then the form,
/// the site and the span.</param>
/// <returns>True when the form applies.</returns>
function ChooseEnteredForm(const Analysis: TRoutineAnalysis; const Line: TRoutineLine;
  var Choice: TCountingFormChoice): Boolean;

/// <summary>Name of a form, for reports.</summary>
/// <param name="Form">The form.</param>
/// <returns>One word.</returns>
function CountingFormName(Form: TCountingForm): string;

/// <summary>Text of a reason, for reports.</summary>
/// <param name="Reason">The reason.</param>
/// <returns>One clause of English.</returns>
function CountingFormReasonText(Reason: TCountingFormReason): string;

/// <summary>Text of a refusal of the engine, for reports.</summary>
/// <param name="Refusal">The refusal.</param>
/// <returns>One clause of English.</returns>
function CountingSiteRefusalText(Refusal: TCountingSiteRefusal): string;

implementation

{ TCountingFormOptions }

class function TCountingFormOptions.AllForms: TCountingFormOptions;
begin
  Result := Default(TCountingFormOptions);
  Result.AllowRetarget         := True;
  Result.AllowIndirectRetarget := True;
  Result.AllowJump             := True;
  Result.AllowCallForm         := True;
end;

{ TCountingArmOutcome }

function TCountingArmOutcome.InstalledTotal: Integer;
begin
  Result := 0;
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Inc(Result, Installed[Form]);
end;

function TCountingArmOutcome.RefusedTotal: Integer;
begin
  Result := 0;
  for var Refusal := Low(TCountingSiteRefusal) to High(TCountingSiteRefusal) do
    Inc(Result, Refused[Refusal]);
end;

{ TCountingPatchStats }

function TCountingPatchStats.InstalledTotal: Integer;
begin
  Result := 0;
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Inc(Result, Installed[Form]);
end;

{ the choice }

type
  // What one candidate site gave.
  TSpanCheck = record
    Ok:       Boolean;
    Length:   Integer;
    InWindow: Boolean;
    Reason:   TCountingFormReason;
    Refusal:  TRelocRefusal;
  end;

// The span a five-byte patch at Site would displace, checked against points
// 2, 3, 4 and 6 of the jump rule (point 1 is the caller's; point 5 is the
// engine's, at the write).
function CheckSpan(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; Site: Cardinal): TSpanCheck;

  function Fail(Reason: TCountingFormReason): TSpanCheck;
  begin
    Result := Default(TSpanCheck);
    Result.Reason := Reason;
  end;

  function BarrierStrictlyInside(Count: Integer): Boolean;
  begin
    for var K := 1 to Count - 1 do
      if Analysis.FlagsAt(Site + Cardinal(K)) and (rbfBarrier or rbfLine or rbfData) <> 0 then
        Exit(True);
    Result := False;
  end;

begin
  var Count := 0;
  var InWindow := False;
  while Count < RELOC_PATCH_LENGTH do begin
    var Rva := Site + Cardinal(Count);
    var Step := Analysis.InstructionLength(Rva);
    if Step <= 0 then
      Exit(Fail(cfrTooShort));
    if UInt64(Rva) + UInt64(Step) > UInt64(Analysis.EndRva) then
      Exit(Fail(cfrTooShort));
    if Analysis.KindAt(Rva) in [rikCall, rikCallIndirect] then
      Exit(Fail(cfrCallInSpan));
    if (Mode = dmmLong64) and (Analysis.FlagsAt(Rva) and rbfWindow <> 0) then
      InWindow := True;
    Inc(Count, Step);
  end;
  if BarrierStrictlyInside(Count) then
    Exit(Fail(cfrBarrierInSpan));
  var Offset := Integer(Site - Analysis.StartRva);
  if Offset + Count > Length(Code) then
    Exit(Fail(cfrUnreadable));
  var Options := Default(TRelocOptions);
  var Relocation := PrepareRelocation(Mode, CodeAddress + UInt64(Offset), @Code[Offset], Count, Options);
  if not Relocation.Ok then begin
    Result := Fail(cfrNotRelocatable);
    Result.Refusal := Relocation.Refusal;
    Exit;
  end;
  Result := Default(TSpanCheck);
  Result.Ok       := True;
  Result.Length   := Count;
  Result.InWindow := InWindow;
  Result.Reason   := cfrChosen;
end;

// The call that ends the line's first block, or -1.
function BlockCall(const Analysis: TRoutineAnalysis; const Line: TRoutineLine): Int64;
begin
  if not (Line.BlockEnd in [lbeCall, lbeCallIndirect]) then
    Exit(-1);
  var Rva := Line.Rva;
  while Rva < Line.BlockEndRva do begin
    var Step := Analysis.InstructionLength(Rva);
    if Step <= 0 then
      Exit(-1);
    if UInt64(Rva) + UInt64(Step) = UInt64(Line.BlockEndRva) then
      Exit(Rva);
    Inc(Rva, Step);
  end;
  Result := -1;
end;

// A call that can be retargeted in place: a plain `E8 rel32`, or a call through
// memory of five bytes or more that the relocator can turn into the jump of its
// trampoline (it refuses a far call and an operand read through the stack
// pointer). A call through a register is shorter than five bytes.
function RetargetableCall(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; CallRva: Cardinal; const Options: TCountingFormOptions; out Length_: Integer): Boolean;
begin
  Length_ := Analysis.InstructionLength(CallRva);
  var Offset := Integer(CallRva - Analysis.StartRva);
  if (Length_ <= 0) or (Offset + Length_ > Length(Code)) then
    Exit(False);
  if Analysis.KindAt(CallRva) = rikCall then
    Exit(Options.AllowRetarget and (Length_ = RELOC_PATCH_LENGTH) and (Code[Offset] = $E8));
  if not Options.AllowIndirectRetarget then
    Exit(False);
  if (Analysis.KindAt(CallRva) <> rikCallIndirect) or (Length_ < RELOC_PATCH_LENGTH) then
    Exit(False);
  var RelocOptions := Default(TRelocOptions);
  RelocOptions.Calls := rcpAsJump;
  var Relocation := PrepareRelocation(Mode, CodeAddress + UInt64(Offset), @Code[Offset], Length_, RelocOptions);
  Result := Relocation.Ok;
end;

function ChooseEnteredForm(const Analysis: TRoutineAnalysis; const Line: TRoutineLine;
  var Choice: TCountingFormChoice): Boolean;
begin
  if Line.Verdict <> lvConfirmed then
    Exit(False);
  var Length_ := Analysis.InstructionLength(Line.Rva);
  if (Length_ <= 0) or (Length_ > COUNTING_MAX_SPAN) then
    Exit(False);
  Choice.LineRva      := Line.Rva;
  Choice.Form         := cfEntered;
  Choice.SiteRva      := Line.Rva;
  Choice.SpanLength   := Length_;
  Choice.Reason       := cfrChosen;
  Choice.RelocRefusal := rrNone;
  Result := True;
end;

function ChooseCheapForm(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Line: TRoutineLine; const Options: TCountingFormOptions): TCountingFormChoice; forward;

function ChooseCountingForm(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Line: TRoutineLine; const Options: TCountingFormOptions): TCountingFormChoice;
begin
  Result := ChooseCheapForm(Mode, Analysis, Code, CodeAddress, Line, Options);
  if (Result.Form = cfNone) and Options.AllowEntered then
    ChooseEnteredForm(Analysis, Line, Result);
end;

function ChooseCheapForm(Mode: TDisasmMachineMode; const Analysis: TRoutineAnalysis; const Code: TBytes;
  CodeAddress: UInt64; const Line: TRoutineLine; const Options: TCountingFormOptions): TCountingFormChoice;
var
  Choice: TCountingFormChoice;

  function Chosen(Form: TCountingForm; Site: Cardinal; Span: Integer): TCountingFormChoice;
  begin
    Choice.Form       := Form;
    Choice.SiteRva    := Site;
    Choice.SpanLength := Span;
    Choice.Reason     := cfrChosen;
    Choice.RelocRefusal := rrNone;
    Result := Choice;
  end;

  // The first failure decides the reason reported, except that a site barred
  // only by rule 6 says so (the call form is what it was waiting for).
  procedure NoteFailure(const Check: TSpanCheck);
  begin
    if Choice.Reason <> cfrTooShort then
      Exit;
    Choice.Reason := Check.Reason;
    Choice.RelocRefusal := Check.Refusal;
  end;

begin
  Choice := Default(TCountingFormChoice);
  Choice.LineRva := Line.Rva;
  Choice.Form    := cfNone;
  Choice.Reason  := cfrNotConfirmed;
  if Line.Verdict <> lvConfirmed then
    Exit(Choice);
  if Length(Code) = 0 then begin
    Choice.Reason := cfrUnreadable;
    Exit(Choice);
  end;

  // The cheapest form: the call the block ends with. Nothing is displaced.
  var CallRva := BlockCall(Analysis, Line);
  if CallRva >= 0 then begin
    var CallLength: Integer;
    if RetargetableCall(Mode, Analysis, Code, CodeAddress, Cardinal(CallRva), Options, CallLength) then
      Exit(Chosen(cfRetargetedCall, Cardinal(CallRva), CallLength));
  end;

  if not Analysis.Complete then begin
    Choice.Reason := cfrRoutineIncomplete;
    Exit(Choice);
  end;

  // Every site of the block counts the same: try them in order, the line start
  // first. A site in a window is remembered for the call form.
  Choice.Reason := cfrTooShort;
  var CallFormSite: Int64 := -1;
  var CallFormSpan := 0;
  var Site := Line.Rva;
  while Site < Line.BlockEndRva do begin
    var Check := CheckSpan(Mode, Analysis, Code, CodeAddress, Site);
    if not Check.Ok then
      NoteFailure(Check)
    else if Options.AllowJump and ((not Check.InWindow) or Options.IgnoreUnwinderWindows) then
      Exit(Chosen(cfJump, Site, Check.Length))
    else if CallFormSite < 0 then begin
      CallFormSite := Site;
      CallFormSpan := Check.Length;
    end;
    var Step := Analysis.InstructionLength(Site);
    if Step <= 0 then
      Break;
    Inc(Site, Step);
  end;

  if CallFormSite >= 0 then begin
    if Options.AllowCallForm and (Mode = dmmLong64) then
      Exit(Chosen(cfCallForm, Cardinal(CallFormSite), CallFormSpan));
    Choice.Reason := cfrUnwinderWindow;
    Choice.RelocRefusal := rrNone;
  end;
  Result := Choice;
end;

function CountingFormName(Form: TCountingForm): string;
begin
  case Form of
    cfRetargetedCall: Result := 'retargeted call';
    cfJump:           Result := 'jump';
    cfCallForm:       Result := 'call form';
    cfEntered:        Result := 'entered by $CC';
  else
    Result := 'none';
  end;
end;

function CountingFormReasonText(Reason: TCountingFormReason): string;
begin
  case Reason of
    cfrChosen:            Result := 'a form fits';
    cfrNotConfirmed:      Result := 'the record is not confirmed as an instruction boundary';
    cfrRoutineIncomplete: Result := 'the routine was not analysed completely and the line''s block ends with no call to retarget';
    cfrTooShort:          Result := 'no site of the line''s block starts five bytes of proven instructions inside the routine';
    cfrBarrierInSpan:     Result := 'every candidate span has a branch target, an address, a line start or a table inside it';
    cfrCallInSpan:        Result := 'every candidate span holds a call';
    cfrUnwinderWindow:    Result := 'every candidate site is where the x64 unwinder reads, and the call form is not allowed';
    cfrNotRelocatable:    Result := 'every candidate span holds an instruction that cannot be relocated';
    cfrUnreadable:        Result := 'the routine''s bytes are not at hand';
    cfrEntryUnproven:     Result := 'the routine''s entry is named only by a MAP';
  else
    Result := '?';
  end;
end;

function CountingSiteRefusalText(Refusal: TCountingSiteRefusal): string;
begin
  case Refusal of
    csrNone:                Result := 'installed';
    csrNoForm:              Result := 'no form';
    csrBadSite:             Result := 'outside the module, or already counted';
    csrUnreadable:          Result := 'the bytes could not be read';
    csrNotTheProgramsBytes: Result := 'the bytes there are not the program''s (another probe)';
    csrBreakpointInSpan:    Result := 'a breakpoint is planted inside the span';
    csrThreadInSpan:        Result := 'a thread stands inside the span';
    csrNotRelocatable:      Result := 'the span cannot be relocated';
    csrNoMemoryInReach:     Result := 'no executable memory within reach';
    csrCheckFailed:         Result := 'the check of the relocated copy failed';
    csrWriteFailed:         Result := 'the write failed';
  else
    Result := '?';
  end;
end;

end.
