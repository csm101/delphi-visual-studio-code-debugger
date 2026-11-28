unit X86CallStackTests;

// The stop-time call stack of a 32-bit target, where routines without a frame
// are on it (DebuggerCore\WinDebuggerX86.pas, WalkRawFrames and
// CallerReturnAddress; docs/DAP_DEBUGGER_ARCHITECTURE.md, "x86 stack walking").
//
// dcc32 gives a routine a frame only when it has something to address through
// EBP. Until 0.9.4 the walk followed the saved-EBP links, and the return
// address into the caller of a routine WITHOUT a frame is in no link: the call
// stack of a 32-bit program lost a frame for every such routine anywhere on
// it, a step-out from one ran past its caller, and the locals of the lost
// caller could not be shown at all. Every frame is now unwound from the code of
// its callee (SampleWalk.pas), which also gives the three registers of the
// caller.
//
// The fixture, DebuggerTests\TestTarget\FramelessStackSample.dpr, alternates
// routines with a frame and routines without one. What is required:
//
//   * at every stop the fixture's routines on the stack are the chain the
//     source says, and the same chain the 64-bit build of the fixture shows at
//     that stop -- where dbghelp unwinds from the unwind data;
//   * the registers reported for a frame are the registers the thread HAS when
//     it gets there by returning (checked by returning, one routine at a time);
//   * the locals of each frame, and an expression evaluated in it, are that
//     routine's own, and a write to one lands in that routine's slot;
//   * a step-out lands in the real caller;
//   * the same through the adapter (stackTrace, scopes, variables, evaluate,
//     setVariable, stepOut).
//
// Every test carries its negative control: the same scenario with the code
// path switched off (TWin32Debugger.StopWalkRules without swrCodePath in
// process, X86_CODE_WALK=0 through the adapter), which must NOT show the caller
// of the leaf.
//
// Tests that run on both bitnesses COLLECT their failures instead of asserting
// per binary (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections;

type
  [TestFixture]
  TX86CallStackTests = class
  private
    FProblems: TList<string>;
  public
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    [Test] procedure Stops_InAndUnderRoutinesWithoutAFrame_ShowTheSourceChain_OnBothBitnesses;
    [Test] procedure FrameRegisters_AreWhatTheThreadHasWhenItReturnsThere_OnBothBitnesses;
    [Test] procedure LocalsAndEvaluation_InEachFrame_AreThatRoutinesOwn_OnBothBitnesses;
    [Test] procedure SetVariable_InARecoveredFrame_WritesThatRoutinesLocal_OnBothBitnesses;
    [Test] procedure StepOut_FromRoutinesWithoutAFrame_LandsInTheRealCaller_OnBothBitnesses;
    [Test] procedure StepInto_ACallIntoTheSystem_ComesBackToTheLineBehindIt_OnBothBitnesses;
    [Test] procedure DataBreakpoint_OnALocalOfTheCaller_StaysArmedInACalleeWithoutAFrame_OnBothBitnesses;
    [Test] procedure Dap_StackLocalsEvaluateSetVariableAndStepOut_ReachTheRecoveredFrames;
  end;

implementation

uses
  Winapi.Windows, System.JSON,
  DebugTarget, DebugSessionTypes, DebugSession, WinDebuggerX86, SampleWalk, ZydisApi,
  DapClient;

const
  STOP_TIMEOUT_MS = 30000;
  SAMPLE_NAME     = 'FramelessStackSample';
  SAMPLE_SOURCE   = 'FramelessStackSample.dpr';
  MAIN_BLOCK      = 'main';
  // The routines of the fixture, as the tests name them.
  OWN_ROUTINES: array[0..9] of string = ('Leaf', 'Wide', 'KeeperOne', 'HopOne', 'KeeperTwo', 'HopThree', 'HopTwo',
    'KeeperThree', 'SystemHop', 'SystemKeeper');
  // The routines dcc32 gives no frame.
  WITHOUT_A_FRAME: array[0..4] of string = ('Leaf', 'HopOne', 'HopThree', 'HopTwo', 'SystemHop');
  UNDER_KEEPER_TWO = 'HopThree < HopTwo < KeeperThree < ' + MAIN_BLOCK;
  UNDER_KEEPER_ONE = 'HopOne < KeeperTwo < ' + UNDER_KEEPER_TWO;
  UNDER_THE_LEAF   = 'KeeperOne < ' + UNDER_KEEPER_ONE;
  ALL_RULES = [Low(TSampleWalkRule)..High(TSampleWalkRule)];
  BITNESS_DIR: array[Boolean] of string = ('Win32', 'Win64');
  MARKER_SUFFIX: array[Boolean] of string = ('_32', '_64');
  // Where a step landed when it did not land: the program ran to its end.
  NO_STOP = '(no stop: the program ran on)';

function RepoRoot: string;
begin
  // RunTests.exe lives in <repo>\DebuggerTests\Win64\Debug\
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function SamplePath: string;
begin
  Result := TargetDir + SAMPLE_SOURCE;
end;

function SampleBinary(Is64: Boolean; const Extension: string): string;
begin
  Result := TargetDir + BITNESS_DIR[Is64] + '\Debug\' + SAMPLE_NAME + Extension;
end;

function AdapterExe: string;
begin
  Result := RepoRoot + 'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe';
end;

// What the fixture's own routines on a stack must be at each marker.
function ExpectedChain(const Marker: string): string;
begin
  if (Marker = 'FS_MAIN_FIRST') or (Marker = 'FS_MAIN_LAST') then
    Exit(MAIN_BLOCK);
  if Marker = 'FS_LEAF' then
    Exit('Leaf < ' + UNDER_THE_LEAF);
  if Marker = 'FS_WIDE' then
    Exit('Wide < ' + UNDER_THE_LEAF);
  if (Marker = 'FS_KEEPER_ONE_CALL') or (Marker = 'FS_KEEPER_ONE') then
    Exit(UNDER_THE_LEAF);
  if Marker = 'FS_HOP_ONE' then
    Exit(UNDER_KEEPER_ONE);
  if Marker = 'FS_KEEPER_TWO' then
    Exit('KeeperTwo < ' + UNDER_KEEPER_TWO);
  if Marker = 'FS_HOP_THREE' then
    Exit(UNDER_KEEPER_TWO);
  if Marker = 'FS_HOP_TWO' then
    Exit('HopTwo < KeeperThree < ' + MAIN_BLOCK);
  if Marker = 'FS_KEEPER_THREE' then
    Exit('KeeperThree < ' + MAIN_BLOCK);
  if Marker = 'FS_SYSTEM_HOP' then
    Exit('SystemHop < ' + MAIN_BLOCK);
  if Marker = 'FS_SYSTEM_KEEPER' then
    Exit('SystemKeeper < ' + MAIN_BLOCK);
  Result := '';
end;

// The fixture routine a frame's name denotes; '' for a frame of the RTL or of
// the system. A name may come qualified with its unit and, from the adapter,
// followed by its arguments.
function OwnRoutine(const FrameName: string): string;
begin
  var Name := FrameName;
  var Paren := Name.IndexOf('(');
  if Paren >= 0 then
    Name := Name.Substring(0, Paren);
  Name := Name.Trim;
  var Dot := Name.LastIndexOf('.');
  if Dot >= 0 then
    Name := Name.Substring(Dot + 1);
  if SameText(Name, SAMPLE_NAME) then
    Exit(MAIN_BLOCK);
  for var Routine in OWN_ROUTINES do
    if SameText(Routine, Name) then
      Exit(Routine);
  Result := '';
end;

// The fixture's own routines of a list of frame names, top first. The main
// block named once: its code and the program's entry are one routine to the
// symbols.
function ChainOf(const FrameNames: TArray<string>): string;
begin
  Result := '';
  var Last := '';
  for var FrameName in FrameNames do begin
    var Own := OwnRoutine(FrameName);
    if (Own = '') or ((Own = MAIN_BLOCK) and (Last = MAIN_BLOCK)) then
      Continue;
    Last := Own;
    if Result <> '' then
      Result := Result + ' < ';
    Result := Result + Own;
  end;
end;

// Line of every {BP:MARKER} comment of the fixture's source, by marker.
function MarkersOfTheSample: TDictionary<string, Integer>;
begin
  Result := TDictionary<string, Integer>.Create;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(SamplePath);
    for var I := 0 to Lines.Count - 1 do begin
      var Open := Lines[I].IndexOf('{BP:');
      if Open < 0 then
        Continue;
      var Close := Lines[I].IndexOf('}', Open);
      if Close > Open then
        Result.AddOrSetValue(Lines[I].Substring(Open + 4, Close - Open - 4), I + 1);
    end;
  finally
    Lines.Free;
  end;
end;

// A marker of the source without its bitness suffix.
function PlainMarker(const Marker: string): string;
begin
  Result := Marker;
  if Result.EndsWith('_64') or Result.EndsWith('_32') then
    Result := Result.Substring(0, Result.Length - 3);
end;

// An integer as a value is rendered: `1101  (0x44D)`.
function ShowsInteger(const Rendered: string; Expected: Integer): Boolean;
begin
  Result := (Rendered = IntToStr(Expected)) or Rendered.StartsWith(IntToStr(Expected) + ' ');
end;

type
  TRegistersAtAStop = record
    Pc, Sp, Fp: UInt64;
  end;

  // One run of the fixture under TDebugSession.
  TRig = class
  private
    FMarkers: TDictionary<string, Integer>;
    procedure HandleExit(ExitCode: Integer);
  public
    Is64:     Boolean;
    Caption:  string;
    Session:  TDebugSession;
    Exited:   Boolean;
    ExitCode: Integer;
    /// <summary>Launches the fixture with a breakpoint on each marker named
    /// (without bitness suffix; every marker when none is named).
    /// WithoutCodePath: the stop-time walk of a 32-bit target follows the
    /// saved-EBP links only -- the negative control.</summary>
    constructor Create(AIs64: Boolean; const Markers: array of string; WithoutCodePath: Boolean = False);
    destructor Destroy; override;
    function RunToNextStop: Boolean;
    procedure ClearBreakpoints;
    /// <summary>The marker of the line the session stopped on, without its
    /// bitness suffix; '' when the line has none.</summary>
    function StopMarker: string;
    function FrameNames: TArray<string>;
    function Chain: string;
    /// <summary>Index of the first frame of a fixture routine in the call
    /// stack, or -1.</summary>
    function IndexOf(const Routine: string): Integer;
    function TopRoutine: string;
    function Registers: TRegistersAtAStop;
    function Describe: string;
  end;

constructor TRig.Create(AIs64: Boolean; const Markers: array of string; WithoutCodePath: Boolean);
begin
  inherited Create;
  Is64    := AIs64;
  Caption := SAMPLE_NAME + ' ' + BITNESS_DIR[Is64];
  if WithoutCodePath then
    Caption := Caption + ' (saved-EBP links only)';
  FMarkers := MarkersOfTheSample;
  Assert.IsTrue(FileExists(SampleBinary(Is64, '.exe')),
    Caption + ': fixture missing at ' + SampleBinary(Is64, '.exe') + ' -- run build_and_run.bat');

  Session := TDebugSession.Create;
  Session.OnSessionExited := HandleExit;
  var Opts := Default(TLaunchOptions);
  Opts.ExePath    := SampleBinary(Is64, '.exe');
  Opts.MapPath    := SampleBinary(Is64, '.map');
  Opts.RsmPath    := SampleBinary(Is64, '.rsm');
  Opts.SourceRoot := TargetDir;
  Assert.IsTrue(Session.Launch(Opts), Caption + ': Launch returned False');
  if WithoutCodePath then begin
    Assert.IsFalse(Is64, 'the code path is a rule of the 32-bit walk');
    ((Session.Debugger as TObject) as TWin32Debugger).StopWalkRules := ALL_RULES - [swrCodePath];
  end;

  var Specs: TArray<TBpLineSpec> := nil;
  for var Pair in FMarkers do begin
    var ForOtherBitness := Pair.Key.EndsWith(MARKER_SUFFIX[not Is64]);
    var Wanted := Length(Markers) = 0;
    for var Marker in Markers do
      Wanted := Wanted or (Marker = PlainMarker(Pair.Key));
    if ForOtherBitness or not Wanted then
      Continue;
    var Spec := Default(TBpLineSpec);
    Spec.Line := Pair.Value;
    Specs := Specs + [Spec];
  end;
  Assert.IsTrue(Length(Specs) > 0, Caption + ': no marker of the source was asked for');
  Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
  if Session.State = dsStopped then
    Session.Pump;
end;

destructor TRig.Destroy;
begin
  if Session <> nil then begin
    if not Session.HasExited then
      Session.Terminate;
    Session.Free;
  end;
  FMarkers.Free;
  inherited;
end;

procedure TRig.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Self.ExitCode := ExitCode;
end;

function TRig.RunToNextStop: Boolean;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  if Session.State = dsStopped then begin
    Session.ContinueExecution;
    // The state may still read dsStopped until the pump has run once.
    while (Session.State = dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
      Session.Pump;
  end;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

procedure TRig.ClearBreakpoints;
begin
  Session.SetBreakpoints(SAMPLE_SOURCE, nil);
  if Session.State = dsStopped then
    Session.Pump;
end;

function TRig.StopMarker: string;
begin
  Result := '';
  var FunctionName, SourceFile: string;
  var Line := 0;
  if not Session.GetCurrentLocation(FunctionName, SourceFile, Line) then
    Exit;
  for var Pair in FMarkers do
    if (Pair.Value = Line) and not Pair.Key.EndsWith(MARKER_SUFFIX[not Is64]) then
      Result := PlainMarker(Pair.Key);
end;

function TRig.FrameNames: TArray<string>;
begin
  Result := nil;
  for var Frame in Session.GetCallStack do
    Result := Result + [Frame.FunctionName];
end;

function TRig.Chain: string;
begin
  Result := ChainOf(FrameNames);
end;

function TRig.IndexOf(const Routine: string): Integer;
begin
  var Frames := Session.GetCallStack;
  for var I := 0 to High(Frames) do
    if OwnRoutine(Frames[I].FunctionName) = Routine then
      Exit(I);
  Result := -1;
end;

function TRig.TopRoutine: string;
begin
  Result := '';
  var Frames := Session.GetCallStack;
  if Length(Frames) > 0 then
    Result := OwnRoutine(Frames[0].FunctionName);
end;

function TRig.Registers: TRegistersAtAStop;
begin
  var Regs := Session.Debugger.GetRegisters;
  Result.Pc := Regs.Pc;
  Result.Sp := Regs.StackPtr;
  Result.Fp := Regs.FramePtr;
end;

function TRig.Describe: string;
begin
  Result := '';
  for var Frame in Session.Debugger.GetStackFrames(Session.GetStoppedThreadId) do begin
    var Name := Frame.FunctionName;
    if Name = '' then
      Name := '$' + IntToHex(Frame.IP, 1);
    Result := Result + Format('%s[%s] < ', [Name, FrameOriginName(Frame.Origin)]);
  end;
  Result := Result + '(end)';
end;

// What a run of the fixture measured, in the worker's console log
// (DebuggerTests\Win64\Debug\RunTests_*.log): the numbers behind a green run.
procedure Note(const Text: string);
begin
  Writeln('[X86CallStack] ', Text);
end;

{ TX86CallStackTests }

procedure TX86CallStackTests.Setup;
begin
  FProblems := TList<string>.Create;
  // The instruction steps of this unit need the disassembler, and its load
  // latch is process-wide (docs/TRAPS.md).
  ZydisResetForTests;
end;

procedure TX86CallStackTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TX86CallStackTests.Check(Condition: Boolean; const Problem: string);
const
  KEPT = 12;
begin
  if Condition then
    Exit;
  if FProblems.Count < KEPT then
    FProblems.Add(Problem)
  else if FProblems.Count = KEPT then
    FProblems.Add('(more problems of the same run not listed)');
end;

procedure TX86CallStackTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(Format('%d problem(s): ', [FProblems.Count]) + string.Join(' | ', FProblems.ToArray));
end;

{ 1. the chain at every stop }

type
  TStopSeen = record
    Marker: string;
    Chain:  string;
  end;

  TStopCounts = record
    Stops, WrongChains, FramesByCode, FramesByLink: Integer;
  end;

// The premise of the fixture, read from the code of the 32-bit build: a routine
// with a frame begins with `push ebp`, and the ones the tests call "without a
// frame" do not. A compiler that gave them one would leave every test of this
// unit green for the wrong reason.
procedure CheckWhichRoutinesHaveAFrame(Fixture: TX86CallStackTests; Rig: TRig);
const
  PUSH_EBP = $55;
  SAYS: array[Boolean] of string = ('no frame', 'a frame');
begin
  var Judged := 0;
  for var Frame in Rig.Session.Debugger.GetStackFrames(Rig.Session.GetStoppedThreadId) do begin
    var Routine := OwnRoutine(Frame.FunctionName);
    if (Routine = '') or (Routine = MAIN_BLOCK) or (Frame.FuncEntryVA = 0) then
      Continue;
    var First: Byte := 0;
    if not Rig.Session.Debugger.ReadProcessMemoryAt(Frame.FuncEntryVA, @First, SizeOf(First)) then begin
      Fixture.Check(False, Format('%s: the first byte of %s could not be read', [Rig.Caption, Routine]));
      Continue;
    end;
    var Expected := True;
    for var Name in WITHOUT_A_FRAME do
      if Name = Routine then
        Expected := False;
    Inc(Judged);
    Fixture.Check((First = PUSH_EBP) = Expected, Format('%s: %s begins with $%x, and the fixture needs it to have %s',
      [Rig.Caption, Routine, First, SAYS[Expected]]));
  end;
  Fixture.Check(Judged = 7, Format('%s: %d routines of the fixture under the leaf, not 7', [Rig.Caption, Judged]));
end;

// Runs the fixture from stop to stop and says what the stack showed at each.
// Problems are recorded only when the chains are expected to be right.
function StopsOfARun(Fixture: TX86CallStackTests; Is64, WithoutCodePath: Boolean;
  out Counts: TStopCounts): TArray<TStopSeen>;
const
  MAX_STOPS = 40;
begin
  Result := nil;
  Counts := Default(TStopCounts);
  var Rig := TRig.Create(Is64, [], WithoutCodePath);
  try
    while (Counts.Stops < MAX_STOPS) and Rig.RunToNextStop do begin
      Inc(Counts.Stops);
      var Seen: TStopSeen;
      Seen.Marker := Rig.StopMarker;
      Seen.Chain  := Rig.Chain;
      Result := Result + [Seen];
      for var Frame in Rig.Session.Debugger.GetStackFrames(Rig.Session.GetStoppedThreadId) do begin
        if Frame.Origin = foCodePath then
          Inc(Counts.FramesByCode);
        if Frame.Origin = foEbpChain then
          Inc(Counts.FramesByLink);
      end;
      var Expected := ExpectedChain(Seen.Marker);
      if Seen.Chain <> Expected then
        Inc(Counts.WrongChains);
      if WithoutCodePath then
        Continue;
      if (not Is64) and (Seen.Marker = 'FS_LEAF') then
        CheckWhichRoutinesHaveAFrame(Fixture, Rig);
      Fixture.Check(Expected <> '', Format('%s, stop %d: a stop on a line without a marker (%s)', [Rig.Caption,
        Counts.Stops, Rig.Describe]));
      Fixture.Check(Seen.Chain = Expected, Format('%s, stop %d (%s): the fixture''s routines on the stack are ' +
        '"%s", the source says "%s": %s', [Rig.Caption, Counts.Stops, Seen.Marker, Seen.Chain, Expected,
        Rig.Describe]));
    end;
    Fixture.Check(Rig.Session.HasExited and Rig.Exited and (Rig.ExitCode = 0),
      Format('%s: the program did not run to its end after %d stops', [Rig.Caption, Counts.Stops]));
  finally
    Rig.Free;
  end;
end;

procedure TX86CallStackTests.Stops_InAndUnderRoutinesWithoutAFrame_ShowTheSourceChain_OnBothBitnesses;
// Stops in a leaf without a frame, in routines without a frame further down
// the stack, in routines with a frame that have routines without one under
// them, and in a routine that removes its stack arguments.
const
  MARKERS: array[0..12] of string = ('FS_MAIN_FIRST', 'FS_KEEPER_ONE_CALL', 'FS_LEAF', 'FS_WIDE', 'FS_KEEPER_ONE',
    'FS_HOP_ONE', 'FS_KEEPER_TWO', 'FS_HOP_THREE', 'FS_HOP_TWO', 'FS_KEEPER_THREE', 'FS_SYSTEM_HOP',
    'FS_SYSTEM_KEEPER', 'FS_MAIN_LAST');
begin
  var Counts64, Counts32, CountsBare: TStopCounts;
  var Seen64 := StopsOfARun(Self, True, False, Counts64);
  var Seen32 := StopsOfARun(Self, False, False, Counts32);

  // Every marker was stopped at, in the order of the source, on both builds.
  for var Is64 in [True, False] do begin
    var Seen := Seen32;
    if Is64 then
      Seen := Seen64;
    Check(Length(Seen) = Length(MARKERS), Format('%s: %d stops, not the %d markers of the source',
      [BITNESS_DIR[Is64], Length(Seen), Length(MARKERS)]));
    for var I := 0 to High(MARKERS) do
      Check((I <= High(Seen)) and (Seen[I].Marker = MARKERS[I]), Format('%s: stop %d is not at %s',
        [BITNESS_DIR[Is64], I + 1, MARKERS[I]]));
  end;

  // Stop for stop the 32-bit stack names the chain the 64-bit one names, where
  // dbghelp unwinds from the unwind data.
  for var I := 0 to High(Seen64) do begin
    if I > High(Seen32) then
      Break;
    Check((Seen64[I].Marker = Seen32[I].Marker) and (Seen64[I].Chain = Seen32[I].Chain),
      Format('stop %d: x64 at %s shows "%s", x86 at %s shows "%s"', [I + 1, Seen64[I].Marker, Seen64[I].Chain,
        Seen32[I].Marker, Seen32[I].Chain]));
  end;
  Check(Counts32.FramesByCode > 0, 'x86: no frame of any stack was unwound from the code of its callee');

  // Negative control: the saved-EBP links alone, with the prologue probe and
  // the recovery pass. The caller of the leaf is in no link.
  var SeenBare := StopsOfARun(Self, False, True, CountsBare);
  Check(CountsBare.WrongChains > 0, 'negative control: with the saved-EBP links alone every stop still shows ' +
    'the chain the source says');
  Check(CountsBare.FramesByCode = 0, Format('negative control: %d frames were still unwound from code',
    [CountsBare.FramesByCode]));
  for var Seen in SeenBare do
    if Seen.Marker = 'FS_LEAF' then
      Check(not Seen.Chain.Contains('KeeperOne'), 'negative control: with the saved-EBP links alone the stop in ' +
        'Leaf still shows KeeperOne: "' + Seen.Chain + '"');

  Note(Format('stops: x64 %d, x86 %d (%d frames by code, %d by a link); with the links alone %d of %d stops ' +
    'show a wrong chain', [Counts64.Stops, Counts32.Stops, Counts32.FramesByCode, Counts32.FramesByLink,
    CountsBare.WrongChains, CountsBare.Stops]));
  for var Seen in SeenBare do
    if Seen.Chain <> ExpectedChain(Seen.Marker) then
      Note(Format('  links alone, %s: "%s"', [Seen.Marker, Seen.Chain]));
  AssertNoProblems;
end;

{ 2. the registers of each frame }

type
  TFramePrediction = record
    Routine: string;
    Pc, Sp, Fp: UInt64;
  end;

// The registers the walk reports for every frame of the stopped thread that
// is one of the fixture's routines, top first.
function PredictionsOf(Rig: TRig): TArray<TFramePrediction>;
begin
  Result := nil;
  for var Frame in Rig.Session.Debugger.GetStackFrames(Rig.Session.GetStoppedThreadId) do begin
    var Item: TFramePrediction;
    Item.Routine := OwnRoutine(Frame.FunctionName);
    if Item.Routine = '' then
      Break;
    Item.Pc := Frame.IP;
    Item.Sp := Frame.FrameRSP;
    Item.Fp := Frame.FrameRBP;
    Result := Result + [Item];
  end;
end;

// Returns from the routine the thread is in with one instruction-level
// step-out, which stops ON the return address. False (with a problem recorded)
// when the step was refused or produced no stop.
function ReturnOnce(Fixture: TX86CallStackTests; Rig: TRig; const Where: string): Boolean;
begin
  var Reason: string;
  if not Rig.Session.StepInstruction(iskOut, 0, Reason) then begin
    Fixture.Check(False, Format('%s: the instruction step-out was refused: %s', [Where, Reason]));
    Exit(False);
  end;
  Result := Rig.RunToNextStop;
  Fixture.Check(Result, Where + ': the instruction step-out produced no stop');
end;

procedure TX86CallStackTests.FrameRegisters_AreWhatTheThreadHasWhenItReturnsThere_OnBothBitnesses;
// From a stop the walk says, for each frame, where it executes and what its
// stack pointer and (x86) its EBP are. Returning from routine after routine
// puts the thread there for real: its registers must be the ones predicted,
// all the way to the main block. The routines returned from are a leaf
// without a frame, one that removes its stack arguments, routines with a
// frame, and two routines without a frame one under the other.
begin
  for var Is64 in [True, False] do
    for var Start in ['FS_LEAF', 'FS_WIDE'] do begin
      var Rig := TRig.Create(Is64, [Start]);
      try
        var Where := Rig.Caption + ' from ' + Start;
        if not Rig.RunToNextStop then begin
          Check(False, Where + ': did not stop');
          Continue;
        end;
        Rig.ClearBreakpoints;
        var Predicted := PredictionsOf(Rig);
        Check(ChainOf(Rig.FrameNames) = ExpectedChain(Start), Format('%s: the stack is "%s": %s', [Where, Rig.Chain,
          Rig.Describe]));
        if Length(Predicted) < 8 then begin
          Check(False, Format('%s: only %d frames of the fixture on the stack: %s', [Where, Length(Predicted),
            Rig.Describe]));
          Continue;
        end;

        var Returned := 0;
        for var Level := 1 to High(Predicted) do begin
          var Step := Format('%s, return %d (into %s)', [Where, Level, Predicted[Level].Routine]);
          if not ReturnOnce(Self, Rig, Step) then
            Break;
          Inc(Returned);
          var Now := Rig.Registers;
          Check(Now.Pc = Predicted[Level].Pc, Format('%s: the thread is at $%x, the frame said $%x', [Step, Now.Pc,
            Predicted[Level].Pc]));
          Check(Now.Sp = Predicted[Level].Sp, Format('%s: the stack pointer is $%x, the frame said $%x', [Step,
            Now.Sp, Predicted[Level].Sp]));
          // On x64 the frame pointer a frame reports is what its locals are
          // relative to, which is not always rbp.
          if not Is64 then
            Check(Now.Fp = Predicted[Level].Fp, Format('%s: EBP is $%x, the frame said $%x', [Step, Now.Fp,
              Predicted[Level].Fp]));
          Check(Rig.TopRoutine = Predicted[Level].Routine, Format('%s: landed in "%s": %s', [Step, Rig.TopRoutine,
            Rig.Describe]));
          // What the walk says from here is what it said from the leaf.
          var Again := PredictionsOf(Rig);
          for var I := 1 to High(Again) do
            if Level + I <= High(Predicted) then
              Check((Again[I].Pc = Predicted[Level + I].Pc) and (Again[I].Sp = Predicted[Level + I].Sp) and
                (Is64 or (Again[I].Fp = Predicted[Level + I].Fp)),
                Format('%s: frame %d is now ($%x, $%x, $%x); from %s it was ($%x, $%x, $%x)', [Step, I, Again[I].Pc,
                  Again[I].Sp, Again[I].Fp, Start, Predicted[Level + I].Pc, Predicted[Level + I].Sp,
                  Predicted[Level + I].Fp]));
        end;
        Check(Returned = High(Predicted), Format('%s: returned %d times, not the %d the stack is deep', [Where,
          Returned, High(Predicted)]));
        Note(Format('%s: %d returns, each to the registers its frame reported', [Where, Returned]));
      finally
        Rig.Free;
      end;
    end;

  // Negative control: with the saved-EBP links alone the return address of
  // the leaf is read at [EBP+4], which is where KeeperOne returns to.
  var Bare := TRig.Create(False, ['FS_LEAF'], True);
  try
    if Bare.RunToNextStop then begin
      Bare.ClearBreakpoints;
      if ReturnOnce(Self, Bare, Bare.Caption) then
        Check(Bare.TopRoutine <> 'KeeperOne', 'negative control: with the saved-EBP links alone the step-out of ' +
          'Leaf still lands in KeeperOne');
    end
    else
      Check(False, Bare.Caption + ': did not stop in Leaf');
  finally
    Bare.Free;
  end;
  AssertNoProblems;
end;

{ 3. locals and evaluation }

type
  TExpectedLocal = record
    Name:  string;
    Shown: string;     // an integer, or a text the value must contain
    IsInteger: Boolean;
  end;

function IntegerLocal(const Name: string; Value: Integer): TExpectedLocal;
begin
  Result.Name      := Name;
  Result.Shown     := IntToStr(Value);
  Result.IsInteger := True;
end;

function TextLocal(const Name, Contains: string): TExpectedLocal;
begin
  Result.Name      := Name;
  Result.Shown     := Contains;
  Result.IsInteger := False;
end;

function ShowsExpected(const Rendered: string; const Expected: TExpectedLocal): Boolean;
begin
  if Expected.IsInteger then
    Exit(ShowsInteger(Rendered, StrToInt(Expected.Shown)));
  Result := Rendered.Contains(Expected.Shown);
end;

// The locals a frame shows and what the same names evaluate to in it.
procedure CheckFrameShows(Fixture: TX86CallStackTests; Rig: TRig; const Routine: string;
  const Expected: array of TExpectedLocal);
begin
  var Index := Rig.IndexOf(Routine);
  var Where := Format('%s, frame of %s', [Rig.Caption, Routine]);
  if Index < 0 then begin
    Fixture.Check(False, Format('%s: not on the stack: %s', [Where, Rig.Describe]));
    Exit;
  end;
  Rig.Session.SelectFrame(Index);
  var Locals := Rig.Session.GetLocals;
  Rig.Session.ClearFrame;
  for var Item in Expected do begin
    var Found := False;
    for var Local in Locals do begin
      if not SameText(Local.Name, Item.Name) then
        Continue;
      Found := True;
      Fixture.Check(ShowsExpected(Local.Value, Item), Format('%s: local %s shows "%s", not %s', [Where, Item.Name,
        Local.Value, Item.Shown]));
    end;
    Fixture.Check(Found, Format('%s: local %s is not listed', [Where, Item.Name]));
    var Evaluated := Rig.Session.EvaluateForFrame(Item.Name, Index);
    Fixture.Check(Evaluated.Success and ShowsExpected(Evaluated.Value, Item), Format('%s: %s evaluates to "%s" ' +
      '(%s), not %s', [Where, Item.Name, Evaluated.Value, Evaluated.ErrorText, Item.Shown]));
  end;
end;

procedure TX86CallStackTests.LocalsAndEvaluation_InEachFrame_AreThatRoutinesOwn_OnBothBitnesses;
// Stopped in the leaf, with every other routine of the fixture under it. The
// three Keepers hold a local of the same name and different values: KeeperOne
// is the caller of a routine without a frame on top of the stack, KeeperTwo
// and KeeperThree the callers of routines without a frame further down.
begin
  for var Is64 in [True, False] do begin
    var Rig := TRig.Create(Is64, ['FS_LEAF']);
    try
      if not Rig.RunToNextStop then begin
        Check(False, Rig.Caption + ': did not stop in Leaf');
        Continue;
      end;
      CheckFrameShows(Self, Rig, 'KeeperOne', [IntegerLocal('Token', 1101), IntegerLocal('Seed', 2)]);
      CheckFrameShows(Self, Rig, 'KeeperTwo', [IntegerLocal('Token', 2202), IntegerLocal('Depth', 9),
        TextLocal('Name', 'two/9')]);
      CheckFrameShows(Self, Rig, 'KeeperThree', [IntegerLocal('Token', 3303), IntegerLocal('Seed', 40),
        TextLocal('Ratio', '2.5')]);

      // An expression, not only a name, in a frame only the code path finds.
      var KeeperOne := Rig.IndexOf('KeeperOne');
      var Sum := Rig.Session.EvaluateForFrame('Token + Seed', KeeperOne);
      Check(Sum.Success and ShowsInteger(Sum.Value, 1103), Format('%s: Token + Seed in KeeperOne evaluates to "%s" (%s)',
        [Rig.Caption, Sum.Value, Sum.ErrorText]));

      // A routine without a frame has no locals, and must not show those of
      // the routine whose frame EBP still points at.
      for var Routine in ['HopOne', 'HopThree', 'HopTwo'] do begin
        var Index := Rig.IndexOf(Routine);
        var Where := Format('%s, frame of %s', [Rig.Caption, Routine]);
        if Index < 0 then begin
          Check(False, Format('%s: not on the stack: %s', [Where, Rig.Describe]));
          Continue;
        end;
        Rig.Session.SelectFrame(Index);
        var Locals := Rig.Session.GetLocals;
        Rig.Session.ClearFrame;
        for var Local in Locals do
          Check(not SameText(Local.Name, 'Token'), Format('%s: lists a local Token (%s) the routine does not have',
            [Where, Local.Value]));
        var Borrowed := Rig.Session.EvaluateForFrame('Token', Index);
        Check(not Borrowed.Success, Format('%s: Token evaluates to "%s" in a routine that has no such local', [Where,
          Borrowed.Value]));
        var Global := Rig.Session.EvaluateForFrame('GSink', Index);
        Check(Global.Success and ShowsInteger(Global.Value, 2), Format('%s: the global GSink evaluates to "%s" (%s)',
          [Where, Global.Value, Global.ErrorText]));
      end;
    finally
      Rig.Free;
    end;
  end;

  // Negative control: with the saved-EBP links alone the caller of the leaf
  // is not on the stack, so there is no frame to show its locals in.
  var Bare := TRig.Create(False, ['FS_LEAF'], True);
  try
    if Bare.RunToNextStop then
      Check(Bare.IndexOf('KeeperOne') < 0, 'negative control: with the saved-EBP links alone KeeperOne is still ' +
        'on the stack under Leaf: ' + Bare.Describe)
    else
      Check(False, Bare.Caption + ': did not stop in Leaf');
  finally
    Bare.Free;
  end;
  AssertNoProblems;
end;

{ 4. a write in a recovered frame }

procedure TX86CallStackTests.SetVariable_InARecoveredFrame_WritesThatRoutinesLocal_OnBothBitnesses;
// Stopped in the leaf, Token of KeeperTwo is written. The other two Tokens
// keep their values, and KeeperTwo itself reads the new one when the program
// gets back to it.
const
  WRITTEN = 7777;
begin
  for var Is64 in [True, False] do begin
    var Rig := TRig.Create(Is64, ['FS_LEAF', 'FS_KEEPER_TWO']);
    try
      if not (Rig.RunToNextStop and (Rig.StopMarker = 'FS_LEAF')) then begin
        Check(False, Rig.Caption + ': did not stop in Leaf');
        Continue;
      end;
      var KeeperTwo := Rig.IndexOf('KeeperTwo');
      if KeeperTwo < 0 then begin
        Check(False, Format('%s: KeeperTwo is not on the stack: %s', [Rig.Caption, Rig.Describe]));
        Continue;
      end;
      Rig.Session.SelectFrame(KeeperTwo);
      var NewValue, NewType: string;
      var Accepted := Rig.Session.SetLocalVariable('Token', IntToStr(WRITTEN), NewValue, NewType);
      Rig.Session.ClearFrame;
      Check(Accepted and ShowsInteger(NewValue, WRITTEN), Format('%s: the write to Token of KeeperTwo answered "%s"',
        [Rig.Caption, NewValue]));
      CheckFrameShows(Self, Rig, 'KeeperTwo', [IntegerLocal('Token', WRITTEN), IntegerLocal('Depth', 9)]);
      CheckFrameShows(Self, Rig, 'KeeperOne', [IntegerLocal('Token', 1101)]);
      CheckFrameShows(Self, Rig, 'KeeperThree', [IntegerLocal('Token', 3303)]);

      if not (Rig.RunToNextStop and (Rig.StopMarker = 'FS_KEEPER_TWO')) then begin
        Check(False, Format('%s: did not get back to KeeperTwo (stopped at "%s")', [Rig.Caption, Rig.StopMarker]));
        Continue;
      end;
      var Seen := Rig.Session.Evaluate('Token');
      Check(Seen.Success and ShowsInteger(Seen.Value, WRITTEN), Format('%s: back in KeeperTwo its Token is "%s" (%s)',
        [Rig.Caption, Seen.Value, Seen.ErrorText]));
    finally
      Rig.Free;
    end;
  end;

  // Negative control: with the saved-EBP links alone HopTwo is lost and the
  // callers of the leaf with it, so the frame the write is meant for is
  // either missing or another routine's.
  var Bare := TRig.Create(False, ['FS_LEAF'], True);
  try
    if Bare.RunToNextStop then
      Check(Bare.Chain <> ExpectedChain('FS_LEAF'), 'negative control: with the saved-EBP links alone the stack ' +
        'under Leaf is still whole')
    else
      Check(False, Bare.Caption + ': did not stop in Leaf');
  finally
    Bare.Free;
  end;
  AssertNoProblems;
end;

{ 5. step-out }

procedure TX86CallStackTests.StepOut_FromRoutinesWithoutAFrame_LandsInTheRealCaller_OnBothBitnesses;
// A source-level step-out from the leaf, then again from wherever it landed,
// to the main block: from a leaf without a frame, from routines with a frame,
// from a routine without a frame, and from one whose caller has none either.
const
  LADDER: array[0..6] of string = ('KeeperOne', 'HopOne', 'KeeperTwo', 'HopThree', 'HopTwo', 'KeeperThree',
    MAIN_BLOCK);
begin
  for var Is64 in [True, False] do begin
    var Rig := TRig.Create(Is64, ['FS_LEAF']);
    try
      if not Rig.RunToNextStop then begin
        Check(False, Rig.Caption + ': did not stop in Leaf');
        Continue;
      end;
      Rig.ClearBreakpoints;
      for var Level := 0 to High(LADDER) do begin
        var Where := Format('%s, step-out %d', [Rig.Caption, Level + 1]);
        Rig.Session.StepOut;
        if not Rig.RunToNextStop then begin
          Check(False, Where + ': produced no stop');
          Break;
        end;
        Check(Rig.TopRoutine = LADDER[Level], Format('%s: landed in "%s", the caller is %s: %s', [Where,
          Rig.TopRoutine, LADDER[Level], Rig.Describe]));
        if Rig.TopRoutine <> LADDER[Level] then
          Break;
      end;
    finally
      Rig.Free;
    end;
  end;

  // Negative control: [EBP+4] in the leaf is KeeperOne's return address.
  var Bare := TRig.Create(False, ['FS_LEAF'], True);
  try
    if Bare.RunToNextStop then begin
      Bare.ClearBreakpoints;
      Bare.Session.StepOut;
      if Bare.RunToNextStop then
        Check(Bare.TopRoutine <> 'KeeperOne', 'negative control: with the saved-EBP links alone the step-out of ' +
          'Leaf still lands in KeeperOne')
      else
        Check(False, Bare.Caption + ': the step-out produced no stop');
    end
    else
      Check(False, Bare.Caption + ': did not stop in Leaf');
  finally
    Bare.Free;
  end;
  AssertNoProblems;
end;

// The line the session is stopped on.
function StopLine(Rig: TRig): Integer;
begin
  var FunctionName, SourceFile: string;
  Result := 0;
  Rig.Session.GetCurrentLocation(FunctionName, SourceFile, Result);
end;

// A step into the marked line, which calls a routine of the system. Says in
// which routine and on which line (relative to the marked one) it stopped;
// NO_STOP for the routine when the program ran on to its end instead. False
// only when the marked line was not reached.
function StepIntoTheSystemCall(Fixture: TX86CallStackTests; Rig: TRig; const Marker: string; out Routine: string;
  out LinesFurther: Integer): Boolean;
begin
  Routine := '';
  LinesFurther := 0;
  if not (Rig.RunToNextStop and (Rig.StopMarker = Marker)) then begin
    Fixture.Check(False, Format('%s: did not stop at %s (stopped at "%s")', [Rig.Caption, Marker, Rig.StopMarker]));
    Exit(False);
  end;
  var From := StopLine(Rig);
  Rig.ClearBreakpoints;
  Rig.Session.StepInto;
  // No stop is an outcome, not a failure of the set-up: the caller judges it.
  if not Rig.RunToNextStop then begin
    Routine := NO_STOP;
    Exit(True);
  end;
  Routine := Rig.TopRoutine;
  LinesFurther := StopLine(Rig) - From;
  Result := True;
end;

procedure TX86CallStackTests.StepInto_ACallIntoTheSystem_ComesBackToTheLineBehindIt_OnBothBitnesses;
// A step into a line that calls the system lands in code without source (the
// import thunk), and the step then runs to the return address of that call:
// it stops behind the call, on the line it started from (the same on x64). That
// return address is the caller's of the thunk: read at [EBP+4] it is the
// return address of the routine the line is in (when that routine has a
// frame) or of one further out (when it has none), and the step came back one
// or more routines too late -- F7 on a line with a Windows call left the
// routine.
begin
  for var Marker in ['FS_SYSTEM_HOP', 'FS_SYSTEM_KEEPER'] do begin
    var Own := ExpectedChain(Marker).Split([' < '])[0];
    var Landed: array[Boolean] of string;
    for var Is64 in [True, False] do begin
      Landed[Is64] := '(no stop)';
      var Rig := TRig.Create(Is64, [Marker]);
      try
        var Routine: string;
        var LinesFurther: Integer;
        if not StepIntoTheSystemCall(Self, Rig, Marker, Routine, LinesFurther) then
          Continue;
        Landed[Is64] := Format('%s, %d line(s) further', [Routine, LinesFurther]);
        Check((Routine = Own) and (LinesFurther >= 0) and (LinesFurther <= 1), Format('%s, step into the line of ' +
          '%s: stopped in "%s", %d line(s) further: %s', [Rig.Caption, Marker, Routine, LinesFurther, Rig.Describe]));
        Check(Rig.Chain = ExpectedChain(Marker), Format('%s, after the step into the line of %s the stack is "%s"',
          [Rig.Caption, Marker, Rig.Chain]));
      finally
        Rig.Free;
      end;
    end;
    Check(Landed[True] = Landed[False], Format('step into the line of %s: x64 stopped in %s, x86 in %s', [Marker,
      Landed[True], Landed[False]]));
  end;

  // Negative control: [EBP+4] in the thunk.
  var Late := 0;
  for var Marker in ['FS_SYSTEM_HOP', 'FS_SYSTEM_KEEPER'] do begin
    var Bare := TRig.Create(False, [Marker], True);
    try
      var Routine: string;
      var LinesFurther: Integer;
      if not StepIntoTheSystemCall(Self, Bare, Marker, Routine, LinesFurther) then
        Continue;
      if Routine <> ExpectedChain(Marker).Split([' < '])[0] then
        Inc(Late);
      Note(Format('links alone, step into the line of %s: stopped in "%s", %d line(s) further', [Marker, Routine,
        LinesFurther]));
    finally
      Bare.Free;
    end;
  end;
  Check(Late > 0, 'negative control: with the saved-EBP links alone both steps still come back to the line ' +
    'behind the call');
  AssertNoProblems;
end;

{ 6. a watchpoint that lives as long as its frame }

type
  TRemovalSink = class
  public
    Count:      Integer;
    LastReason: string;
    procedure Removed(const Bp: TSessionDataBreakpoint; const Reason: string);
  end;

procedure TRemovalSink.Removed(const Bp: TSessionDataBreakpoint; const Reason: string);
begin
  Inc(Count);
  LastReason := Reason;
end;

// Arms a write watchpoint on Token of KeeperOne, with the thread stopped in
// KeeperOne, and runs to the stop inside Leaf. Says how many watchpoints the
// session still holds there; -1 when the scenario could not be set up.
function WatchesLeftInTheLeaf(Fixture: TX86CallStackTests; Rig: TRig; Sink: TRemovalSink): Integer;
begin
  Result := -1;
  if not (Rig.RunToNextStop and (Rig.StopMarker = 'FS_KEEPER_ONE_CALL')) then begin
    Fixture.Check(False, Rig.Caption + ': did not stop in KeeperOne in front of the call of Leaf');
    Exit;
  end;
  Rig.Session.OnDataBreakpointRemoved := Sink.Removed;
  var Info := Rig.Session.GetDataBreakpointInfo('Token', 0);
  if not (Info.CanWatch and Info.Frame.Scoped and (Info.Frame.FrameBase <> 0)) then begin
    Fixture.Check(False, Format('%s: Token of KeeperOne cannot be watched: %s', [Rig.Caption, Info.Reason]));
    Exit;
  end;
  var Spec := Default(TDataBpSpec);
  Spec.Expression  := Format('$%x', [Info.Address]);
  Spec.SizeBytes   := Info.SizeBytes;
  Spec.WriteOnly   := True;
  Spec.DisplayName := Info.DisplayName;
  Spec.Frame       := Info.Frame;
  var Armed := Rig.Session.SetDataBreakpoints([Spec]);
  if not ((Length(Armed) = 1) and Armed[0].Verified) then begin
    Fixture.Check(False, Rig.Caption + ': the watchpoint on Token of KeeperOne was not armed');
    Exit;
  end;
  if not (Rig.RunToNextStop and (Rig.StopMarker = 'FS_LEAF')) then begin
    Fixture.Check(False, Format('%s: did not stop in Leaf (stopped at "%s")', [Rig.Caption, Rig.StopMarker]));
    Exit;
  end;
  Result := Length(Rig.Session.ListDataBreakpoints);
end;

procedure TX86CallStackTests.DataBreakpoint_OnALocalOfTheCaller_StaysArmedInACalleeWithoutAFrame_OnBothBitnesses;
// A watchpoint on a local is retired when the local's frame is no longer on
// the stack, and "on the stack" is what the walk says at each stop. Stopped in
// a callee without a frame, the saved-EBP links do not lead to the caller: the
// watchpoint on a local of a routine that was still running was retired with
// "its frame is gone".
begin
  for var Is64 in [True, False] do begin
    var Sink := TRemovalSink.Create;
    var Rig := TRig.Create(Is64, ['FS_KEEPER_ONE_CALL', 'FS_LEAF', 'FS_WIDE', 'FS_KEEPER_ONE', 'FS_HOP_ONE']);
    try
      var Left := WatchesLeftInTheLeaf(Self, Rig, Sink);
      if Left < 0 then
        Continue;
      Check((Left = 1) and (Sink.Count = 0), Format('%s: stopped in Leaf, %d watchpoints are left and %d were ' +
        'retired (%s): the frame of KeeperOne is still on the stack', [Rig.Caption, Left, Sink.Count,
        Sink.LastReason]));
      // Still there in a callee with a frame and back in the routine itself.
      for var Marker in ['FS_WIDE', 'FS_KEEPER_ONE'] do begin
        if not (Rig.RunToNextStop and (Rig.StopMarker = Marker)) then begin
          Check(False, Format('%s: did not stop at %s (stopped at "%s")', [Rig.Caption, Marker, Rig.StopMarker]));
          Break;
        end;
        Check((Length(Rig.Session.ListDataBreakpoints) = 1) and (Sink.Count = 0), Format('%s: at %s %d ' +
          'watchpoints are left and %d were retired (%s)', [Rig.Caption, Marker,
          Length(Rig.Session.ListDataBreakpoints), Sink.Count, Sink.LastReason]));
      end;
      // And retired once KeeperOne has returned.
      if Rig.RunToNextStop and (Rig.StopMarker = 'FS_HOP_ONE') then
        Check((Length(Rig.Session.ListDataBreakpoints) = 0) and (Sink.Count = 1), Format('%s: KeeperOne has ' +
          'returned, and %d watchpoints are left, %d were retired', [Rig.Caption,
          Length(Rig.Session.ListDataBreakpoints), Sink.Count]))
      else
        Check(False, Format('%s: did not stop in HopOne (stopped at "%s")', [Rig.Caption, Rig.StopMarker]));
    finally
      Rig.Free;
      Sink.Free;
    end;
  end;

  // Negative control: with the saved-EBP links alone KeeperOne is not on the
  // stack walked from inside Leaf, and its watchpoint is retired there.
  var BareSink := TRemovalSink.Create;
  var Bare := TRig.Create(False, ['FS_KEEPER_ONE_CALL', 'FS_LEAF'], True);
  try
    var Left := WatchesLeftInTheLeaf(Self, Bare, BareSink);
    if Left >= 0 then
      Check((Left = 0) and (BareSink.Count = 1), Format('negative control: with the saved-EBP links alone the ' +
        'watchpoint survives the stop in Leaf (%d left, %d retired)', [Left, BareSink.Count]));
  finally
    Bare.Free;
    BareSink.Free;
  end;
  AssertNoProblems;
end;

{ 7. through the adapter }

type
  // One adapter session stopped in the leaf of the fixture.
  TDapRig = class
  public
    Client:  TDapClient;
    Caption: string;
    constructor Create(Is64: Boolean; const ACaption: string);
    destructor Destroy; override;
    function FrameNames: TArray<string>;
    /// <summary>The frameId of the first frame of a fixture routine, -1 when
    /// it is not on the stack.</summary>
    function FrameIdOf(const Routine: string): Integer;
    function Evaluated(const Expression: string; FrameId: Integer): string;
  end;

constructor TDapRig.Create(Is64: Boolean; const ACaption: string);
begin
  inherited Create;
  Caption := ACaption;
  var Line := FindBpLine(SamplePath, 'FS_LEAF' + MARKER_SUFFIX[Is64]);
  Assert.IsTrue(Line > 0, 'marker FS_LEAF' + MARKER_SUFFIX[Is64] + ' not found in ' + SAMPLE_SOURCE);
  Client := TDapClient.Create;
  Client.Start(AdapterExe);
  Client.Initialize.Free;
  Assert.IsTrue(Client.WaitForInitialized, Caption + ': the adapter did not send the initialized event');
  Client.SetBreakpoints(SamplePath, [Line]).Free;
  Client.SetExceptionBreakpoints([]).Free;
  Client.Launch(SampleBinary(Is64, '.exe'), SampleBinary(Is64, '.map'), SampleBinary(Is64, '.rsm'), TargetDir).Free;
  Client.ConfigDone.Free;
  var Stopped := Client.WaitForStopped;
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''), Caption + ': did not stop in Leaf');
  finally
    Stopped.Free;
  end;
end;

destructor TDapRig.Destroy;
begin
  if Client <> nil then begin
    try
      Client.Disconnect.Free;
    except
      // The adapter may be gone already; Stop below ends it either way.
    end;
    Client.Stop;
    Client.Free;
  end;
  inherited;
end;

function TDapRig.FrameNames: TArray<string>;
begin
  Result := nil;
  var Trace := Client.StackTrace(1);
  try
    var Frames := Trace.GetValue('stackFrames') as TJSONArray;
    if Frames = nil then
      Exit;
    for var I := 0 to Frames.Count - 1 do
      Result := Result + [(Frames.Items[I] as TJSONObject).GetValue<string>('name', '')];
  finally
    Trace.Free;
  end;
end;

function TDapRig.FrameIdOf(const Routine: string): Integer;
begin
  Result := -1;
  var Trace := Client.StackTrace(1);
  try
    var Frames := Trace.GetValue('stackFrames') as TJSONArray;
    if Frames = nil then
      Exit;
    for var I := 0 to Frames.Count - 1 do begin
      var Frame := Frames.Items[I] as TJSONObject;
      if OwnRoutine(Frame.GetValue<string>('name', '')) = Routine then
        Exit(Frame.GetValue<Integer>('id', -1));
    end;
  finally
    Trace.Free;
  end;
end;

function TDapRig.Evaluated(const Expression: string; FrameId: Integer): string;
begin
  var Answer := Client.Evaluate(Expression, FrameId);
  try
    Result := Answer.GetValue<string>('result', '');
  finally
    Answer.Free;
  end;
end;

procedure TX86CallStackTests.Dap_StackLocalsEvaluateSetVariableAndStepOut_ReachTheRecoveredFrames;
// What a user of the editor sees, stopped in the leaf: the call stack, the
// locals of a selected frame, a watch evaluated in a frame, a value changed
// in the Variables pane, a step-out.
const
  WRITTEN = 4404;
begin
  for var Is64 in [True, False] do begin
    var Rig := TDapRig.Create(Is64, 'adapter, ' + SAMPLE_NAME + ' ' + BITNESS_DIR[Is64]);
    try
      var Chain := ChainOf(Rig.FrameNames);
      Check(Chain = ExpectedChain('FS_LEAF'), Format('%s: stackTrace shows "%s", the source says "%s"',
        [Rig.Caption, Chain, ExpectedChain('FS_LEAF')]));

      var KeeperOne := Rig.FrameIdOf('KeeperOne');
      var KeeperTwo := Rig.FrameIdOf('KeeperTwo');
      var KeeperThree := Rig.FrameIdOf('KeeperThree');
      if (KeeperOne < 0) or (KeeperTwo < 0) or (KeeperThree < 0) then begin
        Check(False, Rig.Caption + ': a Keeper is not on the stack');
        Continue;
      end;
      // scopes selects the frame the Variables pane then lists.
      var Shown := Rig.Client.VarValue(Rig.Client.GetLocalsRef(KeeperOne), 'Token');
      Check(ShowsInteger(Shown, 1101), Format('%s: the locals of KeeperOne show Token = "%s"', [Rig.Caption, Shown]));
      Shown := Rig.Client.VarValue(Rig.Client.GetLocalsRef(KeeperTwo), 'Token');
      Check(ShowsInteger(Shown, 2202), Format('%s: the locals of KeeperTwo show Token = "%s"', [Rig.Caption, Shown]));

      var Watched := Rig.Evaluated('Token + Seed', KeeperThree);
      Check(ShowsInteger(Watched, 3343), Format('%s: Token + Seed evaluates to "%s" in KeeperThree', [Rig.Caption,
        Watched]));
      Watched := Rig.Evaluated('Token', KeeperOne);
      Check(ShowsInteger(Watched, 1101), Format('%s: Token evaluates to "%s" in KeeperOne', [Rig.Caption, Watched]));

      var LocalsOfThree := Rig.Client.GetLocalsRef(KeeperThree);
      Rig.Client.SetVariable(LocalsOfThree, 'Token', IntToStr(WRITTEN)).Free;
      Watched := Rig.Evaluated('Token', KeeperThree);
      Check(ShowsInteger(Watched, WRITTEN), Format('%s: after setVariable Token of KeeperThree is "%s"',
        [Rig.Caption, Watched]));
      Watched := Rig.Evaluated('Token', KeeperTwo);
      Check(ShowsInteger(Watched, 2202), Format('%s: after the write in KeeperThree, Token of KeeperTwo is "%s"',
        [Rig.Caption, Watched]));

      Rig.Client.SetBreakpoints(SamplePath, []).Free;
      Rig.Client.StepOut(1).Free;
      Rig.Client.WaitForStopped.Free;
      var After := Rig.FrameNames;
      Check((Length(After) > 0) and (OwnRoutine(After[0]) = 'KeeperOne'), Format('%s: the step-out of Leaf landed ' +
        'in "%s"', [Rig.Caption, ChainOf(After)]));
      Check(ChainOf(After) = UNDER_THE_LEAF, Format('%s: after the step-out stackTrace shows "%s"', [Rig.Caption,
        ChainOf(After)]));
    finally
      Rig.Free;
    end;
  end;

  // Negative control: the adapter started with X86_CODE_WALK=0, which leaves
  // the saved-EBP links. The variable is this process's, inherited by the
  // adapter, and put back before anything else starts an engine.
  SetEnvironmentVariable('X86_CODE_WALK', '0');
  try
    var Bare := TDapRig.Create(False, 'adapter with X86_CODE_WALK=0');
    try
      var Chain := ChainOf(Bare.FrameNames);
      Check(not Chain.Contains('KeeperOne'), 'negative control: with X86_CODE_WALK=0 stackTrace still shows ' +
        'KeeperOne under Leaf: "' + Chain + '"');
      Note('adapter with X86_CODE_WALK=0, stopped in Leaf: "' + Chain + '"');
    finally
      Bare.Free;
    end;
  finally
    SetEnvironmentVariable('X86_CODE_WALK', nil);
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TX86CallStackTests);

end.
