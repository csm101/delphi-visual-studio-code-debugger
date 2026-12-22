unit StepLandingTests;

// The landing of a step that starts on a breakpoint
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Persistent breakpoint re-arming";
// docs/TEST_CATALOG.md, section AQ). The breakpoint's byte goes back on the
// thread's own single step, and that single step also runs the first
// instruction of the step: its landing is judged like the landing of any other
// single step in that mode. It used to be passed over -- a step into simply
// set the trap flag again -- so a step into from a breakpoint on a line of one
// instruction skipped the next line, or stopped in the middle of it, and on
// x86 a step into from a line that starts with a call came out one call level
// too deep.
//
//   1. STEP INTO from a breakpoint on a line of one instruction, on a line
//      that starts with a call (the same landing as a step into from that
//      line without a breakpoint), and on a line of several instructions.
//   2. STEP OVER from the same three lines, and from a breakpoint on an
//      import thunk (a step over by return address, which never
//      single-steps); STEP OUT from a breakpoint.
//   3. A FIRST INSTRUCTION THAT FAULTS: the step stops on the exception, and
//      the breakpoint stops the next pass.
//   4. A LOOP: on every pass, the step into lands on the next line.
//   5. THREADS running through the breakpoint while another one is stepped
//      from it: the landing is the stepped thread's.
//
// Every scenario runs twice, plain and with a counting probe on every line of
// the executable (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting probes",
// "Stepping"): the landings are the same.
//
// Every landing is checked at the START of its line, not only on its line: a
// step into from a line of one instruction followed by a longer line used to
// report the right line from an address in its middle.
//
// Protocol-free: every test drives TDebugSession directly. Fixture
// DebuggerTests\TestTarget\StepLandingSample.dpr, both bitnesses. Tests
// collect their failures instead of asserting per binary (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections,
  PendingStepTests;

type
  /// <summary>Where a step lands when it starts on a breakpoint: plain, and
  /// with a counting probe on every line.</summary>
  [TestFixture]
  TStepLandingTests = class
  private
    FProblems: TList<string>;
    FHold:     TPrefetchHold;
    procedure HandleSymbolWait(Sender: TObject);
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    procedure CheckLineShape(Is64: Boolean; const Marker: string; OneInstruction: Boolean);
    procedure RunFaultScenario(Is64, WithProbes: Boolean);
    procedure RunLoopScenario(Is64, WithProbes: Boolean);
    procedure RunThunkScenario(Is64, WithProbes: Boolean);
    procedure RunCallResultScenario(Is64, FromBreakpoints: Boolean);
    function  RunThreadScenario(Is64, WithProbes: Boolean; out Completed: Integer): Integer;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
    /// <summary>A breakpoint on a line of one instruction: a step into lands
    /// at the start of the next line, and the step after it on the line after
    /// that.</summary>
    [Test] procedure StepInto_FromABreakpointOnALineOfOneInstruction_LandsOnTheNextLine;
    /// <summary>A breakpoint on a line that starts with a call: a step into
    /// lands on the first line of the callee, exactly where a step into from
    /// the same line without a breakpoint lands.</summary>
    [Test] procedure StepInto_FromABreakpointOnALineThatStartsWithACall_LandsOnTheCalleesFirstLine;
    /// <summary>A breakpoint on a line of several instructions: a step into
    /// lands at the start of the next line.</summary>
    [Test] procedure StepInto_FromABreakpointOnALineOfSeveralInstructions_LandsOnTheNextLine;
    /// <summary>The same three lines, stepped over.</summary>
    [Test] procedure StepOver_FromABreakpointOnEachOfTheThreeLines_LandsOnTheNextLine;
    /// <summary>A breakpoint on an import thunk: a step over (by return
    /// address) lands in the caller, on the line after the call.</summary>
    [Test] procedure StepOver_FromABreakpointOnAnImportThunk_LandsInTheCaller;
    /// <summary>A step out from a breakpoint lands in the caller.</summary>
    [Test] procedure StepOut_FromABreakpoint_LandsInTheCaller;
    /// <summary>A breakpoint on a line whose first instruction faults: a step
    /// into or over stops on the exception, and the breakpoint stops the next
    /// pass.</summary>
    [Test] procedure Steps_FromABreakpointOnALineWhoseFirstInstructionFaults_StopOnTheFault;
    /// <summary>A breakpoint on the first line of a loop's body: on every pass
    /// a step into lands at the start of the next line.</summary>
    [Test] procedure StepInto_FromABreakpointInsideALoop_LandsOnTheNextLineOnEveryPass;
    /// <summary>Other threads run through the same breakpoint while one is
    /// stepped from it: every step lands on the stepped thread, at the start of
    /// the next line, or is cut short by another thread's breakpoint stop; the
    /// single steps of the other threads decide nothing.</summary>
    [Test] procedure StepInto_FromABreakpointOtherThreadsRunThrough_LandsOnTheSteppedThread;
    /// <summary>A breakpoint on the first statement of a routine without a
    /// preamble, which starts at the routine's entry, stops on that statement;
    /// a breakpoint on the <c>begin</c> of a routine with a preamble (a frame, an
    /// x64 leaf with a parameter, a managed local, nested routines) stops on its
    /// first statement.</summary>
    [Test] procedure Breakpoint_OnTheFirstStatementOfARoutineWithoutAPreamble_StopsOnIt;
    /// <summary>A step into a routine without a preamble lands on its first
    /// statement, at its entry; into a routine with one, on the first statement
    /// after it; into a routine whose <c>begin</c> holds only the jump to a
    /// loop's test, at its entry.</summary>
    [Test] procedure StepInto_ARoutineWithoutAPreamble_LandsOnItsFirstStatement;
    /// <summary>The same breakpoints set before the launch, when the process has
    /// no image to read yet: decided again at the startup break.</summary>
    [Test] procedure Breakpoint_SetBeforeTheLaunch_OnAFirstStatementAtTheEntry_StopsOnIt;
    /// <summary>A step over a call whose callee meets a breakpoint that does not
    /// stop (a logpoint, a false condition) lands at the start of the next
    /// line.</summary>
    [Test] procedure StepOver_ACallWhoseCalleeMeetsABreakpointThatDoesNotStop_LandsOnTheNextLine;
    /// <summary>A step over a call whose return address carries a breakpoint that
    /// does not stop lands there, at the start of the next line.</summary>
    [Test] procedure StepOver_ToAReturnAddressThatCarriesABreakpointThatDoesNotStop_LandsThere;
    /// <summary>Field test, Vega (docs/TEST_CATALOG.md, "AY"): a step into on
    /// a line like <c>if Callee(...) then</c>, the callee called through an
    /// import thunk. Into a DLL without line info or into the system: the step
    /// lands at the start of the next line, not back on the same line after
    /// the call. Into a DLL with line info: on the callee's first statement.
    /// Both bitnesses, from a step that reached the line (no breakpoint on it)
    /// and from a breakpoint on the line (the re-arm path).</summary>
    [Test] procedure StepInto_ALineThatTestsACallsResult_LandsOnTheNextLineOrInTheCallee;
    /// <summary>The same scenario with the symbols of the DLL held back until the
    /// step waits for them (docs/TEST_CATALOG.md, "BB"): the race this test lost
    /// once in the field, lost here on purpose.</summary>
    [Test] procedure StepInto_ALineThatTestsACallsResult_WithTheDllStillBeingRead_LandsTheSame;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils, System.IOUtils,
  DebugTarget, DebugInfoTypes, DebugSessionTypes, DebugSession,
  TD32FileReader, CodeMap, PeImageFile, ZydisApi, ZydisDisassembler,
  CountingProbeForms, LineProbes;

const
  SAMPLE_NAME     = 'StepLandingSample';
  SAMPLE_SOURCE   = 'StepLandingSample.dpr';
  STOP_TIMEOUT_MS = 30000;
  // The numbers StepLandingSample.dpr runs with.
  LOOP_PASSES     = 3;
  FAULT_MARKER: array[Boolean] of string = ('FAULT_LINE_32', 'FAULT_LINE_64');
  // Rounds of the thread scenario, per binary and per probes setting.
  THREAD_ROUNDS   = 12;
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');
  PROBES_NAME: array[Boolean] of string = ('plain', 'with counting probes');

type
  TSampleBinary = record
    Caption:    string;
    Exe:        string;
    Map:        string;
    Rsm:        string;
    SourceRoot: string;
    Is64:       Boolean;
  end;

  TStepKind = (skInto, skOver, skOut);

  // Where a session stands at a stop.
  TPlace = record
    Valid:       Boolean;
    Reason:      TStopReason;
    Line:        Integer;
    Routine:     string;
    Tid:         Cardinal;
    IP:          UInt64;
    // IP less the executable's base; 0 outside it or below it.
    Rva:         UInt64;
    AtLineStart: Boolean;
    function Text: string;
  end;

  TSessionWatch = class
  public
    Exited: Boolean;
    Code:   Integer;
    // Given to every session Launch makes.
    OnSymbolWait: TNotifyEvent;
    procedure Reset;
    procedure HandleExit(ExitCode: Integer);
  end;

  // The executable read as a FILE: the line records of the fixture's source
  // and the instructions under them.
  TSampleFile = class
  private
    FImage: TPeImageFile;
    FKeep:  IInterface;
    FMap:   TModuleCodeMap;
    FFiles: TArray<Integer>;
    FMode:  TZydisMachineMode;
    function FirstRecordOfLine(Line: Integer): Integer;
    function Decode(Rva: Cardinal; out Detail: TZydisInstructionDetail): Boolean;
  public
    constructor Create(const ModulePath: string; Is64: Boolean);
    destructor Destroy; override;
    function RvasOfLine(Line: Integer): TArray<Cardinal>;
    function InstructionsOfLine(Line: Integer): TArray<TZydisInstructionDetail>;
    function FirstInstructionOfRoutineAtLine(Line: Integer; out Detail: TZydisInstructionDetail): Boolean;
    // The entry of the routine that holds the line's first record; 0 if none.
    function RoutineEntryOfLine(Line: Integer): Cardinal;
  end;

var
  GWatch:  TSessionWatch;
  GSample: array[Boolean] of TSampleFile;

{ TSessionWatch }

procedure TSessionWatch.Reset;
begin
  Exited := False;
  Code   := 0;
end;

procedure TSessionWatch.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Code   := ExitCode;
end;

{ TPlace }

function ReasonName(Reason: TStopReason): string;
begin
  case Reason of
    srBreakpoint: Result := 'breakpoint';
    srStep:       Result := 'step';
    srException:  Result := 'exception';
    srEntry:      Result := 'entry';
  else
    Result := Format('reason %d', [Ord(Reason)]);
  end;
end;

function TPlace.Text: string;
begin
  if not Valid then
    Exit('(no stop)');
  Result := Format('%s stop on line %d in %s at $%x, thread %d', [ReasonName(Reason), Line, Routine, IP, Tid]);
  if not AtLineStart then
    Result := Result + ' (not at the start of a record of that line)';
end;

function Describe(const Places: TArray<TPlace>): string;
begin
  Result := '';
  for var Place in Places do begin
    if not Place.Valid then begin
      Result := Result + '(no stop) ';
      Continue;
    end;
    Result := Result + Place.Line.ToString;
    if not Place.AtLineStart then
      Result := Result + '+';
    Result := Result + ' ';
  end;
  Result := Result.Trim;
end;

{ helpers }

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function SampleBinary(Is64: Boolean): TSampleBinary;
begin
  Result := Default(TSampleBinary);
  Result.Caption    := SAMPLE_NAME + ' ' + BITNESS_NAME[Is64];
  Result.Exe        := TargetDir + BITNESS_NAME[Is64] + '\Debug\' + SAMPLE_NAME + '.exe';
  Result.Map        := ChangeFileExt(Result.Exe, '.map');
  Result.Rsm        := ChangeFileExt(Result.Exe, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Is64       := Is64;
end;

function MarkerLine(const Marker: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{SL:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail(Format('marker %s not found in %s', [Marker, SAMPLE_SOURCE]));
end;

{ TSampleFile }

constructor TSampleFile.Create(const ModulePath: string; Is64: Boolean);
begin
  inherited Create;
  Assert.IsTrue(FileExists(ModulePath), 'fixture missing at ' + ModulePath + ' -- run build_and_run.bat');
  Assert.IsTrue(ZydisTryLoad(ResolveZydisDllPathForThisExe), 'Zydis is not available');
  FMode := zmmLegacy32;
  if Is64 then
    FMode := zmmLong64;
  FImage := TPeImageFile.Create(ModulePath);
  var Reader := TTD32FileReader.Create;
  FKeep := Reader;
  Reader.LoadFromFile(ModulePath);
  var LineProvider: ILineRecordProvider;
  var RoutineProvider: IRoutineRangeProvider;
  Assert.IsTrue(TModuleCodeMap.PickProviders([FKeep], LineProvider, RoutineProvider),
    ModulePath + ': no line records with routine ranges');
  FMap := TModuleCodeMap.Build(ExtractFileName(ModulePath), LineProvider, RoutineProvider, 0, FImage.SizeOfImage);
  FFiles := FMap.FindFiles(SAMPLE_SOURCE);
  Assert.IsTrue(Length(FFiles) > 0, ModulePath + ': no line records of ' + SAMPLE_SOURCE);
end;

destructor TSampleFile.Destroy;
begin
  FMap.Free;
  FKeep := nil;
  FImage.Free;
  inherited;
end;

function TSampleFile.RvasOfLine(Line: Integer): TArray<Cardinal>;
begin
  Result := nil;
  for var FileIndex in FFiles do
    for var Index in FMap.LinesAt(FileIndex, Line) do
      Result := Result + [FMap.Lines[Index].Rva];
end;

function TSampleFile.FirstRecordOfLine(Line: Integer): Integer;
begin
  Result := -1;
  for var FileIndex in FFiles do
    for var Index in FMap.LinesAt(FileIndex, Line) do
      if (Result < 0) or (FMap.Lines[Index].Rva < FMap.Lines[Result].Rva) then
        Result := Index;
end;

function TSampleFile.Decode(Rva: Cardinal; out Detail: TZydisInstructionDetail): Boolean;
begin
  var Bytes: array[0..15] of Byte;
  var VA := FImage.ImageBase + Rva;
  var Got := FImage.Read(VA, @Bytes[0], Length(Bytes));
  Result := (Got > 0) and ZydisDecodeDetail(FMode, VA, Bytes[0], Got, Detail);
end;

// The instructions of the line's first record, in order.
function TSampleFile.InstructionsOfLine(Line: Integer): TArray<TZydisInstructionDetail>;
begin
  Result := nil;
  var Index := FirstRecordOfLine(Line);
  if Index < 0 then
    Exit;
  var Rva := FMap.Lines[Index].Rva;
  var Stop := Rva + FMap.Lines[Index].CodeLength;
  while Rva < Stop do begin
    var Detail: TZydisInstructionDetail;
    if (not Decode(Rva, Detail)) or (Detail.Length = 0) then
      Exit(nil);
    Result := Result + [Detail];
    Inc(Rva, Detail.Length);
  end;
end;

function TSampleFile.FirstInstructionOfRoutineAtLine(Line: Integer; out Detail: TZydisInstructionDetail): Boolean;
begin
  Detail := Default(TZydisInstructionDetail);
  var Index := FirstRecordOfLine(Line);
  if Index < 0 then
    Exit(False);
  var Routine := FMap.FindRoutine(FMap.Lines[Index].Rva);
  if Routine < 0 then
    Exit(False);
  Result := Decode(FMap.Routines[Routine].StartRva, Detail);
end;

function TSampleFile.RoutineEntryOfLine(Line: Integer): Cardinal;
begin
  Result := 0;
  var Index := FirstRecordOfLine(Line);
  if Index < 0 then
    Exit;
  var Routine := FMap.FindRoutine(FMap.Lines[Index].Rva);
  if Routine >= 0 then
    Result := FMap.Routines[Routine].StartRva;
end;

function Sample(Is64: Boolean): TSampleFile;
begin
  if GSample[Is64] = nil then
    GSample[Is64] := TSampleFile.Create(SampleBinary(Is64).Exe, Is64);
  Result := GSample[Is64];
end;

{ sessions }

procedure PumpUntilStoppedOrExited(Session: TDebugSession; TimeoutMs: Cardinal = STOP_TIMEOUT_MS);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

// Stopped at the entry point. Filters are the exception filters (none unless
// a scenario raises on purpose and wants to see it); IsolationOff lets every
// other thread run during a step.
function Launch(const Binary: TSampleBinary; const Args: string; Filters: TExceptionFilters;
  IsolationOff: Boolean): TDebugSession;
begin
  Assert.IsTrue(FileExists(Binary.Exe), Binary.Caption + ': fixture missing at ' + Binary.Exe);
  Result := TDebugSession.Create;
  try
    GWatch.Reset;
    Result.OnSessionExited := GWatch.HandleExit;
    Result.OnSymbolWaitChanged := GWatch.OnSymbolWait;
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := Binary.Exe;
    Opts.MapPath     := Binary.Map;
    Opts.RsmPath     := Binary.Rsm;
    Opts.SourceRoot  := Binary.SourceRoot;
    Opts.Args        := Args;
    Opts.StopAtEntry := True;
    Opts.ExceptionFilters    := Filters;
    Opts.ExceptionFiltersSet := True;
    if IsolationOff then begin
      Opts.StepIsolationSet       := True;
      Opts.StepIsolationReleaseMs := -1;
    end;
    Assert.IsTrue(Result.Launch(Opts), Binary.Caption + ': Launch returned False');
    PumpUntilStoppedOrExited(Result);
    Assert.AreEqual(Ord(dsStopped), Ord(Result.State), Binary.Caption + ': did not stop at entry');
  except
    Result.Free;
    raise;
  end;
end;

procedure EndSession(var Session: TDebugSession);
begin
  if Session = nil then
    Exit;
  try
    if not Session.HasExited then
      Session.Terminate;
  finally
    FreeAndNil(Session);
  end;
end;

// A counting probe on every line of the executable.
procedure ArmCountingOnEveryLine(Session: TDebugSession; const Binary: TSampleBinary);
begin
  var Deadline := GetTickCount64 + 15000;
  while Session.DebugInfo.AnyBackgroundIndexingPending and (GetTickCount64 < Deadline) do
    Sleep(5);
  var Request := Default(TLineProbeRequest);
  Request.ModuleName      := ExtractFileName(Binary.Exe);
  Request.WholeModule     := True;
  Request.Counting        := True;
  Request.CountingOptions := TCountingFormOptions.AllForms;
  var Report: TLineProbeReport;
  Assert.IsTrue(Session.LineProbes.Arm(Request, Report), Binary.Caption + ': counting probes refused: ' + Report.Note);
  Assert.IsTrue((Report.State = lpsArmed) and (Report.CountingOutcome.InstalledTotal > 0),
    Format('%s: counting probes not installed (state %d, %d installed): %s',
      [Binary.Caption, Ord(Report.State), Report.CountingOutcome.InstalledTotal, Report.Note]));
end;

procedure SetLineBreakpoints(Session: TDebugSession; const Lines: array of Integer);
begin
  var Specs: TArray<TBpLineSpec>;
  SetLength(Specs, Length(Lines));
  for var I := 0 to High(Lines) do begin
    Specs[I] := Default(TBpLineSpec);
    Specs[I].Line := Lines[I];
  end;
  Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
  Session.Pump;
end;

// Continues to the next stop; False when the program ended or nothing came.
function RunToNextStop(Session: TDebugSession): Boolean;
begin
  if Session.State = dsStopped then
    Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

// Runs to the end, continuing every stop; True when the program exited with
// code 0 (it checks what it computed, and exits with 3 when a value is wrong).
function RunToTheEnd(Session: TDebugSession): Boolean;
begin
  for var Round := 1 to 100 do
    if not RunToNextStop(Session) then
      Break;
  Result := Session.HasExited and GWatch.Exited and (GWatch.Code = 0);
end;

function HowItEnded: string;
begin
  if not GWatch.Exited then
    Exit('it was still running');
  Result := Format('it exited with code %d ($%x)', [GWatch.Code, Cardinal(GWatch.Code)]);
end;

function StepAndWait(Session: TDebugSession; Kind: TStepKind): Boolean;
begin
  case Kind of
    skInto: Session.StepInto;
    skOver: Session.StepOver;
    skOut:  Session.StepOut;
  end;
  PumpUntilStoppedOrExited(Session);
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

function Here(Session: TDebugSession; Is64: Boolean): TPlace;
begin
  Result := Default(TPlace);
  if Session.HasExited or (Session.State <> dsStopped) then
    Exit;
  Result.Valid  := True;
  Result.Reason := Session.StopReason;
  Result.Tid    := Session.GetStoppedThreadId;
  var FileName: string;
  Session.GetCurrentLocation(Result.Routine, FileName, Result.Line);
  var Frames := Session.GetCallStack;
  if Length(Frames) > 0 then
    Result.IP := Frames[0].IP;
  var Base := Session.Debugger.ImageBase;
  if Result.IP < Base then
    Exit;
  Result.Rva := Result.IP - Base;
  for var Rva in Sample(Is64).RvasOfLine(Result.Line) do
    if Result.Rva = Rva then
      Result.AtLineStart := True;
end;

// From a breakpoint on BpLine, Steps steps of one kind. Element 0 is the
// breakpoint stop, element N where step N landed. The breakpoint stays set:
// a user who stops on one and steps does not remove it first.
function StepsFromABreakpoint(const Binary: TSampleBinary; BpLine: Integer; Kind: TStepKind; Steps: Integer;
  WithProbes: Boolean): TArray<TPlace>;
begin
  Result := nil;
  var Session := Launch(Binary, '', [], False);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    SetLineBreakpoints(Session, [BpLine]);
    if not RunToNextStop(Session) then
      Exit;
    Result := [Here(Session, Binary.Is64)];
    for var Step := 1 to Steps do begin
      if not StepAndWait(Session, Kind) then
        Exit(Result + [Default(TPlace)]);
      Result := Result + [Here(Session, Binary.Is64)];
    end;
  finally
    EndSession(Session);
  end;
end;

function CaptionOf(Is64, WithProbes: Boolean; const What: string): string;
begin
  Result := Format('%s %s, %s', [SAMPLE_NAME, BITNESS_NAME[Is64], PROBES_NAME[WithProbes]]);
  if What <> '' then
    Result := Result + ', ' + What;
end;

{ TStepLandingTests }

procedure TStepLandingTests.Setup;
begin
  FProblems := TList<string>.Create;
end;

procedure TStepLandingTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TStepLandingTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TStepLandingTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(FProblems.Count.ToString + ' problem(s):' + sLineBreak + string.Join(sLineBreak, FProblems.ToArray));
end;

// Places[0] is the breakpoint stop on BpLine; Places[N] must be a step stop at
// the start of Lines[N - 1]. A free routine: TPlace is not visible to the
// class declaration.
procedure CheckPlaces(Test: TStepLandingTests; const Caption: string; const Places: TArray<TPlace>;
  BpLine: Integer; const Lines: array of Integer);
begin
  if Length(Places) = 0 then begin
    Test.Check(False, Caption + ': the breakpoint did not stop: ' + HowItEnded);
    Exit;
  end;
  Test.Check((Places[0].Reason = srBreakpoint) and (Places[0].Line = BpLine),
    Format('%s: the first stop is a %s, expected the breakpoint on line %d', [Caption, Places[0].Text, BpLine]));
  for var I := 0 to High(Lines) do begin
    var Landed := Default(TPlace);
    if I + 1 <= High(Places) then
      Landed := Places[I + 1];
    Test.Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = Lines[I]) and Landed.AtLineStart,
      Format('%s: step %d: %s, expected a step stop at the start of line %d (lines: %s)',
        [Caption, I + 1, Landed.Text, Lines[I], Describe(Places)]));
  end;
end;

// The fixture still builds the case: a line of exactly one instruction, or of
// more than one.
procedure TStepLandingTests.CheckLineShape(Is64: Boolean; const Marker: string; OneInstruction: Boolean);
begin
  var Count := Length(Sample(Is64).InstructionsOfLine(MarkerLine(Marker)));
  if OneInstruction then
    Check(Count = 1, Format('%s %s: line %s has %d instruction(s), not one: the fixture no longer builds the case',
      [SAMPLE_NAME, BITNESS_NAME[Is64], Marker, Count]))
  else
    Check(Count > 1, Format('%s %s: line %s has %d instruction(s), not several: the fixture no longer builds the case',
      [SAMPLE_NAME, BITNESS_NAME[Is64], Marker, Count]));
end;

{ 1. step into }

procedure TStepLandingTests.StepInto_FromABreakpointOnALineOfOneInstruction_LandsOnTheNextLine;
// From ONE_A (one instruction) the re-arm single step lands on ONE_B. Passed
// over, the step ran ONE_B as well and stopped on ONE_C.
begin
  var OneA := MarkerLine('ONE_A');
  var OneB := MarkerLine('ONE_B');
  var OneC := MarkerLine('ONE_C');
  for var Is64 in [False, True] do begin
    CheckLineShape(Is64, 'ONE_A', True);
    CheckLineShape(Is64, 'ONE_B', True);
    for var WithProbes in [False, True] do
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step into from ONE_A'),
        StepsFromABreakpoint(SampleBinary(Is64), OneA, skInto, 2, WithProbes), OneA, [OneB, OneC]);
  end;
  AssertNoProblems;
end;

// A step into from CALL_LINE reached by a step over, with no breakpoint on
// CALL_LINE: the landing the same step from a breakpoint must reproduce.
function ReferenceStepIntoFromTheCallLine(const Binary: TSampleBinary; out Reference: TPlace): Boolean;
begin
  Reference := Default(TPlace);
  var Session := Launch(Binary, '', [], False);
  try
    SetLineBreakpoints(Session, [MarkerLine('BEFORE_CALL')]);
    Result := RunToNextStop(Session);
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    Result := Result and StepAndWait(Session, skOver) and (Here(Session, Binary.Is64).Line = MarkerLine('CALL_LINE')) and
      StepAndWait(Session, skInto);
    if Result then
      Reference := Here(Session, Binary.Is64);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.StepInto_FromABreakpointOnALineThatStartsWithACall_LandsOnTheCalleesFirstLine;
// CALL_LINE starts with `call Outer`. Outer has no locals; on x86 it has no
// frame either, and its first instruction is `call Inner`. The re-arm single
// step lands on Outer's entry, which is judged like any landing in a callee.
// Passed over, the step ran `call Inner` too and came out in Inner on x86, one
// call level too deep.
//
// The reference is the same step into from CALL_LINE without a breakpoint on
// it: OUTER_FIRST on both bitnesses. On x86 Outer has no frame and its first
// statement starts at its entry; the step into used to take that record for
// the `begin` and run on to OUTER_SECOND, breakpoint or not (the entry rule,
// StepInto_ARoutineWithoutAPreamble_LandsOnItsFirstStatement).
begin
  var CallLine   := MarkerLine('CALL_LINE');
  var OuterFirst := MarkerLine('OUTER_FIRST');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Shape := Sample(Is64).InstructionsOfLine(CallLine);
    Check((Length(Shape) > 0) and (Shape[0].Kind = zikCallDirect),
      Binary.Caption + ': CALL_LINE does not start with a direct call: the fixture no longer builds the case');
    var First: TZydisInstructionDetail;
    Check(Is64 or (Sample(Is64).FirstInstructionOfRoutineAtLine(OuterFirst, First) and (First.Kind = zikCallDirect)),
      Binary.Caption + ': Outer does not start with a call: the fixture no longer builds the x86 case');
    var Reference: TPlace;
    var Reached := ReferenceStepIntoFromTheCallLine(Binary, Reference);
    Check(Reached and Reference.Routine.Contains('Outer') and Reference.AtLineStart and
      (Reference.Line = OuterFirst), Format('%s: the reference step into from CALL_LINE without a ' +
      'breakpoint: %s, expected the start of line %d of Outer', [Binary.Caption, Reference.Text, OuterFirst]));
    for var WithProbes in [False, True] do begin
      var Caption := CaptionOf(Is64, WithProbes, 'step into from CALL_LINE');
      var Places := StepsFromABreakpoint(Binary, CallLine, skInto, 1, WithProbes);
      CheckPlaces(Self, Caption, Places, CallLine, [Reference.Line]);
      var Landed := Default(TPlace);
      if Length(Places) > 1 then
        Landed := Places[1];
      Check(Landed.Valid and Landed.Routine.Contains('Outer') and (Landed.Rva = Reference.Rva),
        Format('%s: the step landed %s, the same step without a breakpoint %s', [Caption, Landed.Text,
        Reference.Text]));
    end;
  end;
  AssertNoProblems;
end;

procedure TStepLandingTests.StepInto_FromABreakpointOnALineOfSeveralInstructions_LandsOnTheNextLine;
// The re-arm single step lands inside MANY: still the same line, the step goes
// on to AFTER_MANY. A control: it landed there before the fix as well.
begin
  var Many      := MarkerLine('MANY');
  var AfterMany := MarkerLine('AFTER_MANY');
  for var Is64 in [False, True] do begin
    CheckLineShape(Is64, 'MANY', False);
    for var WithProbes in [False, True] do
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step into from MANY'),
        StepsFromABreakpoint(SampleBinary(Is64), Many, skInto, 1, WithProbes), Many, [AfterMany]);
  end;
  AssertNoProblems;
end;

{ 2. step over, step out }

procedure TStepLandingTests.StepOver_FromABreakpointOnEachOfTheThreeLines_LandsOnTheNextLine;
// A step over judged the re-arm single step already (HandleSmOverStep): the
// controls of the three step-into tests.
begin
  var OneA      := MarkerLine('ONE_A');
  var OneB      := MarkerLine('ONE_B');
  var OneC      := MarkerLine('ONE_C');
  var CallLine  := MarkerLine('CALL_LINE');
  var AfterCall := MarkerLine('AFTER_CALL');
  var Many      := MarkerLine('MANY');
  var AfterMany := MarkerLine('AFTER_MANY');
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Binary := SampleBinary(Is64);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over from ONE_A'),
        StepsFromABreakpoint(Binary, OneA, skOver, 2, WithProbes), OneA, [OneB, OneC]);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over from CALL_LINE'),
        StepsFromABreakpoint(Binary, CallLine, skOver, 1, WithProbes), CallLine, [AfterCall]);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over from MANY'),
        StepsFromABreakpoint(Binary, Many, skOver, 1, WithProbes), Many, [AfterMany]);
    end;
  AssertNoProblems;
end;

// The import thunk the call at CallVA goes to: `call rel32` there, `jmp
// [memory]` (FF 25) at the target. Read as the program's code: a counting
// probe that retargeted the call does not show.
function ThunkCalledAt(Session: TDebugSession; CallVA: UInt64; out Thunk: UInt64): Boolean;
begin
  Thunk := 0;
  var Call: array[0..4] of Byte;
  if Session.Debugger.ReadCodeMemoryAt(CallVA, @Call[0], Length(Call)) <> Length(Call) then
    Exit(False);
  if Call[0] <> $E8 then
    Exit(False);
  var Rel: Int32;
  Move(Call[1], Rel, SizeOf(Rel));
  Thunk := UInt64(Int64(CallVA) + Length(Call) + Rel);
  var Jump: array[0..1] of Byte;
  if Session.Debugger.ReadCodeMemoryAt(Thunk, @Jump[0], Length(Jump)) <> Length(Jump) then
    Exit(False);
  Result := (Jump[0] = $FF) and (Jump[1] = $25);
end;

procedure TStepLandingTests.RunThunkScenario(Is64, WithProbes: Boolean);
begin
  var ThunkCall  := MarkerLine('THUNK_CALL');
  var ThunkAfter := MarkerLine('THUNK_AFTER');
  var Binary  := SampleBinary(Is64);
  var Caption := CaptionOf(Is64, WithProbes, 'step over from the import thunk');
  var Session := Launch(Binary, '', [], False);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    SetLineBreakpoints(Session, [ThunkCall]);
    if not RunToNextStop(Session) then begin
      Check(False, Caption + ': the breakpoint on THUNK_CALL did not stop: ' + HowItEnded);
      Exit;
    end;
    var Thunk: UInt64;
    if not ThunkCalledAt(Session, Here(Session, Is64).IP, Thunk) then begin
      Check(False, Caption + ': THUNK_CALL does not start with a call of an import thunk: the fixture no longer ' +
        'builds the case');
      Exit;
    end;
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    var Bp := Session.SetAddressBreakpoint(Thunk, '', '', '');
    Session.Pump;
    var AtThunk := Default(TPlace);
    if RunToNextStop(Session) then
      AtThunk := Here(Session, Is64);
    Check(AtThunk.Valid and (AtThunk.Reason = srBreakpoint) and (AtThunk.IP = Thunk),
      Format('%s: %s, expected the breakpoint on the thunk at $%x', [Caption, AtThunk.Text, Thunk]));
    if not AtThunk.Valid then
      Exit;
    var Landed := Default(TPlace);
    if StepAndWait(Session, skOver) then
      Landed := Here(Session, Is64);
    Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = ThunkAfter) and Landed.AtLineStart and
      Landed.Routine.Contains('CallThroughAThunk'), Format('%s: %s, expected a step stop at the start of line %d ' +
      'in CallThroughAThunk', [Caption, Landed.Text, ThunkAfter]));
    Session.RemoveAddressBreakpoint(Bp.Id);
    Session.Pump;
    Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.StepOver_FromABreakpointOnAnImportThunk_LandsInTheCaller;
// A step over on an import thunk runs to the caller's return address: it
// never single-steps. The re-arm single step of the breakpoint on the thunk
// was judged as a range step with the function and stack pointer of no step
// at all, and the step stopped one instruction later, in the system DLL.
begin
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do
      RunThunkScenario(Is64, WithProbes);
  AssertNoProblems;
end;

procedure TStepLandingTests.StepOut_FromABreakpoint_LandsInTheCaller;
// A step out lands on its one-shot at the return address; the re-arm single
// step decides nothing. A control.
begin
  var OneA       := MarkerLine('ONE_A');
  var CallsLines := MarkerLine('SCENARIO_CALL_LINES');
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Caption := CaptionOf(Is64, WithProbes, 'step out from ONE_A');
      var Places := StepsFromABreakpoint(SampleBinary(Is64), OneA, skOut, 1, WithProbes);
      CheckPlaces(Self, Caption, Places, OneA, [CallsLines]);
      Check((Length(Places) > 1) and Places[1].Routine.Contains('Scenarios'),
        Format('%s: the step out did not land in Scenarios (%s)', [Caption, Describe(Places)]));
    end;
  AssertNoProblems;
end;

{ 3. a first instruction that faults }

procedure TStepLandingTests.RunFaultScenario(Is64, WithProbes: Boolean);
begin
  var FaultLine := MarkerLine(FAULT_MARKER[Is64]);
  var Binary    := SampleBinary(Is64);
  var Caption   := CaptionOf(Is64, WithProbes, 'from the faulting line');
  var Session   := Launch(Binary, '', [efAccessViolation], False);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    SetLineBreakpoints(Session, [FaultLine]);
    // Two passes: a step into from the first, a step over from the second.
    for var Kind in [skInto, skOver] do begin
      var AtBp := Default(TPlace);
      if RunToNextStop(Session) then
        AtBp := Here(Session, Is64);
      Check(AtBp.Valid and (AtBp.Reason = srBreakpoint) and (AtBp.Line = FaultLine),
        Format('%s: %s, expected the breakpoint on line %d', [Caption, AtBp.Text, FaultLine]));
      if not AtBp.Valid then
        Exit;
      var Landed := Default(TPlace);
      if StepAndWait(Session, Kind) then
        Landed := Here(Session, Is64);
      Check(Landed.Valid and (Landed.Reason = srException) and (Landed.IP = AtBp.IP),
        Format('%s: step %d: %s, expected the access violation at $%x', [Caption, Ord(Kind), Landed.Text, AtBp.IP]));
    end;
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.Steps_FromABreakpointOnALineWhoseFirstInstructionFaults_StopOnTheFault;
// The instruction under the breakpoint raises: the dispatch discards the trap
// flag, the single step never comes, and the re-arm is completed at the
// exception. With access violations shown, the step stops on it; the program's
// handler runs on the continue, and the breakpoint, planted again, stops the
// second pass.
begin
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do
      RunFaultScenario(Is64, WithProbes);
  AssertNoProblems;
end;

{ 4. a loop }

procedure TStepLandingTests.RunLoopScenario(Is64, WithProbes: Boolean);
begin
  var LoopOne  := MarkerLine('LOOP_ONE');
  var LoopNext := MarkerLine('LOOP_NEXT');
  var Binary   := SampleBinary(Is64);
  var Caption  := CaptionOf(Is64, WithProbes, 'step into in the loop');
  var Session  := Launch(Binary, '', [], False);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    SetLineBreakpoints(Session, [LoopOne]);
    for var Pass := 1 to LOOP_PASSES do begin
      var Places: TArray<TPlace> := nil;
      if RunToNextStop(Session) then
        Places := [Here(Session, Is64)];
      if (Length(Places) > 0) and StepAndWait(Session, skInto) then
        Places := Places + [Here(Session, Is64)];
      CheckPlaces(Self, Format('%s, pass %d', [Caption, Pass]), Places, LoopOne, [LoopNext]);
      if Length(Places) < 2 then
        Exit;
    end;
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.StepInto_FromABreakpointInsideALoop_LandsOnTheNextLineOnEveryPass;
// LOOP_ONE is one instruction and LOOP_NEXT several. Passed over, the re-arm
// landing at the start of LOOP_NEXT was not judged, and the step stopped one
// instruction into LOOP_NEXT: the right line, from the middle of it. Every pass
// stops again, so the byte went back after each judged landing.
begin
  for var Is64 in [False, True] do begin
    CheckLineShape(Is64, 'LOOP_ONE', True);
    for var WithProbes in [False, True] do
      RunLoopScenario(Is64, WithProbes);
  end;
  AssertNoProblems;
end;

{ 5. threads }

type
  TThreadStepOutcome = (tsoLanded, tsoCutShort, tsoWrong);

// One step into on the stopped thread: it lands on that thread at the start of
// Line, or another thread's hit on the breakpoint (on SpinOne) comes in first
// and is that thread's breakpoint stop. Anything else is a problem.
function StepIntoAmongThreads(Test: TStepLandingTests; Session: TDebugSession; Is64: Boolean;
  const Caption: string; SpinOne, Line: Integer): TThreadStepOutcome;
begin
  var From := Here(Session, Is64);
  var Landed := Default(TPlace);
  if StepAndWait(Session, skInto) then
    Landed := Here(Session, Is64);
  if (Landed.Reason = srBreakpoint) and (Landed.Tid <> From.Tid) and (Landed.Line = SpinOne) then
    Exit(tsoCutShort);
  if Landed.Valid and (Landed.Reason = srStep) and (Landed.Tid = From.Tid) and (Landed.Line = Line) and
     Landed.AtLineStart then
    Exit(tsoLanded);
  Test.Check(False, Format('%s: from line %d on thread %d: %s, expected a step stop at the start of line %d on ' +
    'that thread', [Caption, From.Line, From.Tid, Landed.Text, Line]));
  Result := tsoWrong;
end;

// THREAD_ROUNDS rounds, each from a breakpoint stop on SPIN_ONE of whichever
// thread stopped: a step into from the breakpoint, which lands at the start of
// SPIN_NEXT, then a step into from there, several instructions long, which
// lands at the start of SPIN_CALL. Either step can be cut short by another
// thread's hit on the breakpoint (queued behind the stop, or made while the
// threads run during the step), which stops on that thread instead; the next
// round steps that thread, while the first still owes its re-arm or carries
// the trap flag of its step. Returns the rounds cut short; Completed counts the
// rounds whose two steps landed.
function TStepLandingTests.RunThreadScenario(Is64, WithProbes: Boolean; out Completed: Integer): Integer;
begin
  Result    := 0;
  Completed := 0;
  var SpinOne  := MarkerLine('SPIN_ONE');
  var SpinNext := MarkerLine('SPIN_NEXT');
  var SpinCall := MarkerLine('SPIN_CALL');
  var Binary   := SampleBinary(Is64);
  var Caption  := CaptionOf(Is64, WithProbes, 'steps with other threads running');
  var Session  := Launch(Binary, '-threads', [], True);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    SetLineBreakpoints(Session, [SpinOne]);
    var Stopped := RunToNextStop(Session);
    for var Round := 1 to THREAD_ROUNDS do begin
      var AtBp := Here(Session, Is64);
      var RoundCaption := Format('%s, round %d', [Caption, Round]);
      Check(Stopped and (AtBp.Reason = srBreakpoint) and (AtBp.Line = SpinOne), Format('%s: %s, expected the ' +
        'breakpoint on line %d (%s)', [RoundCaption, AtBp.Text, SpinOne, HowItEnded]));
      if not AtBp.Valid then
        Exit;
      var Outcome := StepIntoAmongThreads(Self, Session, Is64, RoundCaption, SpinOne, SpinNext);
      if Outcome = tsoLanded then
        Outcome := StepIntoAmongThreads(Self, Session, Is64, RoundCaption, SpinOne, SpinCall);
      case Outcome of
        tsoCutShort: Inc(Result);
        tsoWrong:    Exit;
      else
        Inc(Completed);
        Stopped := RunToNextStop(Session);
      end;
    end;
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.StepInto_FromABreakpointOtherThreadsRunThrough_LandsOnTheSteppedThread;
// Three threads in a tight loop through one breakpoint, step isolation off, so
// that every thread runs during every step. A step into from the breakpoint,
// and the step after it, land on the thread that was stepped, at the start of
// the next line; another thread's hit that comes in first is that thread's
// breakpoint stop. When the next round steps that thread, the first one still
// owes the breakpoint its re-arm, or carries the trap flag of the step that was
// cut short, and its single step arrives while the new step is in flight: it
// decides nothing (StepTargetHitByOtherThread, for every single step). Judged
// as the step's landing, it stopped on the wrong thread. The program checks
// that every thread ran each line once per pass.
//
// Honest about its nature: a hit that comes in during a step is a race. With
// three threads in a loop of a few instructions it cut short most rounds of
// every run measured; the test asks for at least one round cut short and one
// whose two steps landed.
begin
  var CutShort  := 0;
  var Completed := 0;
  for var Is64 in [False, True] do begin
    CheckLineShape(Is64, 'SPIN_ONE', True);
    CheckLineShape(Is64, 'SPIN_NEXT', False);
    for var WithProbes in [False, True] do begin
      var Landed: Integer;
      Inc(CutShort, RunThreadScenario(Is64, WithProbes, Landed));
      Inc(Completed, Landed);
    end;
  end;
  Check(CutShort > 0, 'no hit of another thread came in during a step in any round: the test exercised nothing');
  Check(Completed > 0, 'every round was cut short by another thread''s hit: no landing was checked');
  AssertNoProblems;
end;

{ 6. the record at a routine's entry }

function LineSpecs(const Lines: array of Integer): TArray<TBpLineSpec>;
begin
  SetLength(Result, Length(Lines));
  for var I := 0 to High(Lines) do begin
    Result[I] := Default(TBpLineSpec);
    Result[I].Line := Lines[I];
  end;
end;

// Where the stop is against what was expected: a stop of that reason at the
// start of Line, and, when AtEntry, at the entry of the routine Line is in.
procedure CheckStopAt(Test: TStepLandingTests; Is64: Boolean; const Caption: string; const Place: TPlace;
  Reason: TStopReason; Line: Integer; AtEntry: Boolean);
begin
  var Entry := Sample(Is64).RoutineEntryOfLine(Line);
  Test.Check(Place.Valid and (Place.Reason = Reason) and (Place.Line = Line) and Place.AtLineStart and
    ((not AtEntry) or (Place.Rva = Entry)), Format('%s: %s, expected a %s stop at the start of line %d%s', [Caption,
    Place.Text, ReasonName(Reason), Line, IfThen(AtEntry, Format(', the routine''s entry (RVA $%x)', [Entry]), '')]));
end;

// The routines EntryRecords calls, in order: the line a breakpoint is set on
// (its first statement, or its `begin`), and the line it must stop on.
const
  ENTRY_BREAKPOINTS: array[0..5] of array[0..1] of string = (
    ('ENTRY_FL_FIRST', 'ENTRY_FL_FIRST'),
    ('ENTRY_FR_BEGIN', 'ENTRY_FR_FIRST'),
    ('ENTRY_LP_BEGIN', 'ENTRY_LP_FIRST'),
    ('ENTRY_MG_BEGIN', 'ENTRY_MG_FIRST'),
    ('ENTRY_NP_BEGIN', 'ENTRY_NP_FIRST'),
    ('ENTRY_NU_BEGIN', 'ENTRY_NU_FIRST'));

// From a session at its entry stop with the ENTRY_BREAKPOINTS set: every stop
// in order, then the run to the end.
procedure CheckTheEntryBreakpoints(Test: TStepLandingTests; Session: TDebugSession; Is64: Boolean;
  const Caption: string);
begin
  for var I := 0 to High(ENTRY_BREAKPOINTS) do begin
    var BpMarker   := ENTRY_BREAKPOINTS[I][0];
    var StopMarker := ENTRY_BREAKPOINTS[I][1];
    var Place := Default(TPlace);
    if RunToNextStop(Session) then
      Place := Here(Session, Is64);
    // Only EntryFrameless is without a preamble: its first statement is at its
    // entry. Each other stop is on the first statement after a preamble.
    CheckStopAt(Test, Is64, Format('%s, breakpoint on %s', [Caption, BpMarker]), Place, srBreakpoint,
      MarkerLine(StopMarker), BpMarker = 'ENTRY_FL_FIRST');
    if not Place.Valid then
      Exit;
  end;
  Session.SetBreakpoints(SAMPLE_SOURCE, nil);
  Session.Pump;
  Test.Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
end;

function EntryBreakpointLines: TArray<Integer>;
begin
  Result := nil;
  for var I := 0 to High(ENTRY_BREAKPOINTS) do
    Result := Result + [MarkerLine(ENTRY_BREAKPOINTS[I][0])];
end;

procedure TStepLandingTests.Breakpoint_OnTheFirstStatementOfARoutineWithoutAPreamble_StopsOnIt;
// EntryFrameless has no preamble on either bitness, and its first statement
// starts at its entry. The engine took the record at every entry for the
// `begin` and moved the breakpoint to the second statement. The other routines
// have a preamble -- a frame, the home-slot spill of an x64 leaf, the implicit
// try of a managed local, the frame of a nested routine -- and a breakpoint on
// their `begin` still stops on their first statement.
begin
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Binary := SampleBinary(Is64);
      var Caption := CaptionOf(Is64, WithProbes, 'breakpoints at routine entries');
      var Session := Launch(Binary, '', [], False);
      try
        if WithProbes then
          ArmCountingOnEveryLine(Session, Binary);
        SetLineBreakpoints(Session, EntryBreakpointLines);
        CheckTheEntryBreakpoints(Self, Session, Is64, Caption);
      finally
        EndSession(Session);
      end;
    end;
  AssertNoProblems;
end;

procedure TStepLandingTests.Breakpoint_SetBeforeTheLaunch_OnAFirstStatementAtTheEntry_StopsOnIt;
// The session posts the breakpoints set before the launch before the process
// reports its image: the entry rule cannot read the routine's code then, and
// takes the entry for a `begin` as before. Each such breakpoint is decided
// again at the startup break, from its line record.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Caption := CaptionOf(Is64, False, 'breakpoints set before the launch');
    var Session := TDebugSession.Create;
    try
      GWatch.Reset;
      Session.OnSessionExited := GWatch.HandleExit;
      Session.SetBreakpoints(SAMPLE_SOURCE, LineSpecs(EntryBreakpointLines));
      var Opts := Default(TLaunchOptions);
      Opts.ExePath     := Binary.Exe;
      Opts.MapPath     := Binary.Map;
      Opts.RsmPath     := Binary.Rsm;
      Opts.SourceRoot  := Binary.SourceRoot;
      Opts.StopAtEntry := True;
      Opts.ExceptionFiltersSet := True;
      Assert.IsTrue(Session.Launch(Opts), Caption + ': Launch returned False');
      PumpUntilStoppedOrExited(Session);
      Check(Session.State = dsStopped, Caption + ': did not stop at entry');
      if Session.State = dsStopped then
        CheckTheEntryBreakpoints(Self, Session, Is64, Caption);
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TStepLandingTests.StepInto_ARoutineWithoutAPreamble_LandsOnItsFirstStatement;
// From a breakpoint on each call of EntryRecords, a step into. EntryFrameless:
// its first statement, at its entry (the step ran on to the second statement).
// The routines with a preamble: their first statement after it (controls).
// EntryLoopFirst has no frame and its body starts with a loop whose test is
// false at once: on x86 its `begin` record holds only the jump to the test, on
// x64 the jump belongs to the `while` line. The step lands at its entry; it
// used to run on to the loop's BODY, which never runs, and ran free.
const
  STEPS: array[0..6] of array[0..1] of string = (
    ('ENTRY_CALL_FL', 'ENTRY_FL_FIRST'),
    ('ENTRY_CALL_FR', 'ENTRY_FR_FIRST'),
    ('ENTRY_CALL_LP', 'ENTRY_LP_FIRST'),
    ('ENTRY_CALL_MG', 'ENTRY_MG_FIRST'),
    ('ENTRY_CALL_NP', 'ENTRY_NP_FIRST'),
    ('ENTRY_CALL_NU', 'ENTRY_NU_FIRST'),
    ('ENTRY_CALL_LF', ''));
begin
  var CallLines: TArray<Integer> := nil;
  for var I := 0 to High(STEPS) do
    CallLines := CallLines + [MarkerLine(STEPS[I][0])];
  var LoopAfter := MarkerLine('ENTRY_LF_AFTER');
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Binary := SampleBinary(Is64);
      var Session := Launch(Binary, '', [], False);
      try
        if WithProbes then
          ArmCountingOnEveryLine(Session, Binary);
        SetLineBreakpoints(Session, CallLines);
        for var I := 0 to High(STEPS) do begin
          var Step := STEPS[I];
          var Caption := CaptionOf(Is64, WithProbes, 'step into from ' + Step[0]);
          var AtCall := Default(TPlace);
          if RunToNextStop(Session) then
            AtCall := Here(Session, Is64);
          if not (AtCall.Valid and (AtCall.Line = MarkerLine(Step[0]))) then begin
            Check(False, Format('%s: %s, expected the breakpoint on line %d (%s)', [Caption, AtCall.Text,
              MarkerLine(Step[0]), HowItEnded]));
            Break;
          end;
          var Landed := Default(TPlace);
          if StepAndWait(Session, skInto) then
            Landed := Here(Session, Is64);
          if Step[1] <> '' then begin
            CheckStopAt(Self, Is64, Caption, Landed, srStep, MarkerLine(Step[1]), Step[0] = 'ENTRY_CALL_FL');
            Continue;
          end;
          // At the entry of EntryLoopFirst, on the line of its entry record.
          var Entry := Sample(Is64).RoutineEntryOfLine(LoopAfter);
          Check(Landed.Valid and (Landed.Reason = srStep) and Landed.AtLineStart and (Landed.Rva = Entry),
            Format('%s: %s, expected a step stop at the entry of EntryLoopFirst (RVA $%x)', [Caption, Landed.Text,
            Entry]));
        end;
        Session.SetBreakpoints(SAMPLE_SOURCE, nil);
        Session.Pump;
        Check(RunToTheEnd(Session), CaptionOf(Is64, WithProbes, 'steps into') + ': the program did not end ' +
          'normally: ' + HowItEnded);
      finally
        EndSession(Session);
      end;
    end;
  AssertNoProblems;
end;

{ 7. a step over and the breakpoints that do not stop }

// From the breakpoint on CALL_LINE with the extra breakpoints set as well, one
// step over: element 0 the breakpoint stop, element 1 the landing.
function StepOverWith(const Binary: TSampleBinary; const Extra: array of TBpLineSpec; WithProbes: Boolean): TArray<TPlace>;
begin
  Result := nil;
  var Session := Launch(Binary, '', [], False);
  try
    if WithProbes then
      ArmCountingOnEveryLine(Session, Binary);
    var Specs := LineSpecs([MarkerLine('CALL_LINE')]);
    for var Spec in Extra do
      Specs := Specs + [Spec];
    Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
    Session.Pump;
    if not RunToNextStop(Session) then
      Exit;
    Result := [Here(Session, Binary.Is64)];
    if StepAndWait(Session, skOver) then
      Result := Result + [Here(Session, Binary.Is64)]
    else
      Result := Result + [Default(TPlace)];
  finally
    EndSession(Session);
  end;
end;

function Logpoint(const Marker: string): TBpLineSpec;
begin
  Result := Default(TBpLineSpec);
  Result.Line       := MarkerLine(Marker);
  Result.LogMessage := 'passed ' + Marker;
end;

function FalseCondition(const Marker, Condition: string): TBpLineSpec;
begin
  Result := Default(TBpLineSpec);
  Result.Line      := MarkerLine(Marker);
  Result.Condition := Condition;
end;

procedure TStepLandingTests.StepOver_ACallWhoseCalleeMeetsABreakpointThatDoesNotStop_LandsOnTheNextLine;
// The step over CALL_LINE runs to its resume breakpoint while Outer and Inner
// run. A breakpoint in Inner that does not stop gives the stepping thread a
// re-arm single step there, and it was judged as a range step from inside the
// callee: [RSP] taken for a return address, and the step stopped inside Outer
// (x64). The single steps of a run to the resume breakpoint decide nothing.
begin
  var CallLine  := MarkerLine('CALL_LINE');
  var AfterCall := MarkerLine('AFTER_CALL');
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Binary := SampleBinary(Is64);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over CALL_LINE, a logpoint in Inner'),
        StepOverWith(Binary, [Logpoint('INNER_BODY')], WithProbes), CallLine, [AfterCall]);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over CALL_LINE, a false condition in Inner'),
        StepOverWith(Binary, [FalseCondition('INNER_BODY', 'GInner < 0')], WithProbes), CallLine, [AfterCall]);
    end;
  AssertNoProblems;
end;

procedure TStepLandingTests.StepOver_ToAReturnAddressThatCarriesABreakpointThatDoesNotStop_LandsThere;
// CALL_LINE is one call, so the step's resume address is the start of
// AFTER_CALL. A breakpoint there takes the address, and the resume one-shot is
// not planted. When it does not stop, its hit by the stepping thread is the
// resume landing; before, the step went on single-stepping and stopped one
// instruction into AFTER_CALL (the right line from the wrong address), and with
// the run to the resume address no longer judging single steps it would run
// free.
begin
  var CallLine  := MarkerLine('CALL_LINE');
  var AfterCall := MarkerLine('AFTER_CALL');
  for var Is64 in [False, True] do
    for var WithProbes in [False, True] do begin
      var Binary := SampleBinary(Is64);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over CALL_LINE, a logpoint on AFTER_CALL'),
        StepOverWith(Binary, [Logpoint('AFTER_CALL')], WithProbes), CallLine, [AfterCall]);
      CheckPlaces(Self, CaptionOf(Is64, WithProbes, 'step over CALL_LINE, a false condition on AFTER_CALL'),
        StepOverWith(Binary, [FalseCondition('AFTER_CALL', 'GC < 0')], WithProbes), CallLine, [AfterCall]);
    end;
  AssertNoProblems;
end;

// The 1-based line of a source file that holds Tag; fails the test when none.
function FindLineOf(const SourcePath, Tag: string): Integer;
begin
  var Lines := TFile.ReadAllLines(SourcePath);
  for var I := 0 to High(Lines) do
    if Lines[I].Contains(Tag) then
      Exit(I + 1);
  Assert.Fail(Format('%s not found in %s', [Tag, SourcePath]));
  Result := 0;
end;

// Where the session stands, with the file: a landing in the DLL is on a line of
// another source.
function CallResultPlace(Session: TDebugSession; Is64: Boolean; out FileName: string): TPlace;
begin
  Result := Here(Session, Is64);
  FileName := '';
  if not Result.Valid then
    Exit;
  var Routine: string;
  var Line: Integer;
  Session.GetCurrentLocation(Routine, FileName, Line);
  FileName := ExtractFileName(FileName);
end;

procedure TStepLandingTests.RunCallResultScenario(Is64, FromBreakpoints: Boolean);
const
  LIB_SOURCE = 'BreakpointSampleLib.dpr';
begin
  var Binary := SampleBinary(Is64);
  var Caption := Format('%s %s, %s', [SAMPLE_NAME, BITNESS_NAME[Is64],
    IfThen(FromBreakpoints, 'from a breakpoint on each call line', 'stepped onto each call line')]);
  var LibFirst := FindLineOf(TargetDir + LIB_SOURCE, '{BP:BSL_RUN_FIRST}');
  // The step into each call line, and where it must land: the start of a line
  // of the sample, or a line of the DLL.
  var CallLines: TArray<string> := ['CR_NODEBUG', 'CR_SYSTEM', 'CR_SOURCE'];
  var Expected: TArray<string> := ['CR_NODEBUG_THEN', 'CR_SYSTEM_THEN', ''];
  var Session := Launch(Binary, '-callresult', [], False);
  try
    if FromBreakpoints then
      SetLineBreakpoints(Session, [MarkerLine('CR_NODEBUG'), MarkerLine('CR_SYSTEM'), MarkerLine('CR_SOURCE')])
    else
      SetLineBreakpoints(Session, [MarkerLine('CR_BEFORE')]);
    if not RunToNextStop(Session) then begin
      Check(False, Caption + ': the first breakpoint did not stop: ' + HowItEnded);
      Exit;
    end;
    for var I := 0 to High(CallLines) do begin
      var CallLine := MarkerLine(CallLines[I]);
      // Onto the call line: by a breakpoint there, or by one step into from
      // the line before it.
      if FromBreakpoints then begin
        if (I > 0) and not RunToNextStop(Session) then begin
          Check(False, Format('%s: the breakpoint on line %d did not stop: %s', [Caption, CallLine, HowItEnded]));
          Exit;
        end;
      end
      else if not StepAndWait(Session, skInto) then begin
        Check(False, Format('%s: the step onto line %d did not stop: %s', [Caption, CallLine, HowItEnded]));
        Exit;
      end;
      var FileName: string;
      var OnCall := CallResultPlace(Session, Is64, FileName);
      if not (OnCall.Valid and (OnCall.Line = CallLine) and OnCall.AtLineStart) then begin
        Check(False, Format('%s: %s, expected a stop at the start of line %d', [Caption, OnCall.Text, CallLine]));
        Exit;
      end;
      if not StepAndWait(Session, skInto) then begin
        Check(False, Format('%s: the step into from line %d did not stop: %s', [Caption, CallLine, HowItEnded]));
        Exit;
      end;
      var Landed := CallResultPlace(Session, Is64, FileName);
      if Expected[I] <> '' then begin
        var Next := MarkerLine(Expected[I]);
        Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = Next) and Landed.AtLineStart,
          Format('%s: step into from line %d (%s): %s, expected a step stop at the start of line %d',
          [Caption, CallLine, CallLines[I], Landed.Text, Next]));
        Continue;
      end;
      Check(Landed.Valid and (Landed.Reason = srStep) and SameText(FileName, LIB_SOURCE) and (Landed.Line = LibFirst) and
        Landed.Routine.Contains('LibRun'), Format('%s: step into from line %d (%s): %s in %s, expected a step stop ' +
        'on line %d of %s, in LibRun', [Caption, CallLine, CallLines[I], Landed.Text, FileName, LibFirst, LIB_SOURCE]));
    end;
    Session.RemoveAllBreakpoints;
    Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TStepLandingTests.StepInto_ALineThatTestsACallsResult_LandsOnTheNextLineOrInTheCallee;
begin
  for var Is64 in [False, True] do
    for var FromBreakpoints in [False, True] do
      RunCallResultScenario(Is64, FromBreakpoints);
  AssertNoProblems;
end;

procedure TStepLandingTests.HandleSymbolWait(Sender: TObject);
begin
  FHold.Release('BreakpointSampleLib.dll');
end;

procedure TStepLandingTests.StepInto_ALineThatTestsACallsResult_WithTheDllStillBeingRead_LandsTheSame;
begin
  GWatch.OnSymbolWait := HandleSymbolWait;
  try
    for var Is64 in [False, True] do
      for var FromBreakpoints in [False, True] do begin
        FHold := TPrefetchHold.Create(['BreakpointSampleLib.dll']);
        try
          RunCallResultScenario(Is64, FromBreakpoints);
          Check(not FHold.Holds('BreakpointSampleLib.dll'), 'no step waited for the DLL');
        finally
          FreeAndNil(FHold);
        end;
      end;
  finally
    GWatch.OnSymbolWait := nil;
  end;
  AssertNoProblems;
end;

initialization
  GWatch := TSessionWatch.Create;
  TDUnitX.RegisterTestFixture(TStepLandingTests);

finalization
  GSample[False].Free;
  GSample[True].Free;
  GWatch.Free;

end.
