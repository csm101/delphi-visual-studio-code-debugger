unit BreakpointByteTests;

// What happens to a breakpoint's byte while ONE thread runs the instruction
// under it (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Persistent breakpoint
// re-arming"; docs/TEST_CATALOG.md, section AR). Fixture
// DebuggerTests\TestTarget\BreakpointByteSample.dpr, both bitnesses.
//
//   1. THREADS through one conditional breakpoint: while the byte is away for
//      a thread whose condition is false, the other threads are held, and
//      every pass of the witness thread stops.
//   2. A REP instruction under a breakpoint stops once per execution, not
//      once per iteration; a step over, a step into and an instruction step
//      from it complete the instruction; a step into from the line of a rep
//      reached by a step completes it too.
//
// Protocol-free: every test drives TDebugSession directly, and collects its
// failures instead of asserting per binary (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections;

type
  /// <summary>A breakpoint's byte while one thread runs the instruction under
  /// it: the other threads, and a <c>rep</c> instruction.</summary>
  [TestFixture]
  TBreakpointByteTests = class
  private
    FProblems: TList<string>;
    procedure AssertNoProblems;
    procedure RunRepSteps(Is64: Boolean);
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
    /// <summary>Check a condition; collect the problem when it fails.</summary>
    procedure Check(Condition: Boolean; const Problem: string);
    /// <summary>Two threads pass a conditional breakpoint in a tight loop with
    /// a false condition; a third passes it eight times with a true one: it
    /// stops eight times.</summary>
    [Test] procedure ConditionalBreakpoint_PassedByThreadsInATightLoop_StopsEveryPassOfTheWitness;
    /// <summary>A breakpoint on a <c>rep movsb</c> over 64 KB stops once per
    /// execution of the instruction.</summary>
    [Test] procedure Breakpoint_OnARepInstruction_StopsOncePerExecution;
    /// <summary>From a breakpoint on a <c>rep</c> instruction, a step over, a
    /// step into, an instruction step into and an instruction step over each
    /// complete the instruction and land on the next one.</summary>
    [Test] procedure Steps_FromABreakpointOnARepInstruction_CompleteTheInstruction;
    /// <summary>A step into from the line of a <c>rep</c> instruction reached by
    /// a step completes the instruction and lands on the next line.</summary>
    [Test] procedure StepInto_FromTheLineOfARepInstruction_CompletesTheInstruction;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils,
  DebugTarget, DebugSessionTypes, DebugSession, X86Decode;

const
  SAMPLE_NAME     = 'BreakpointByteSample';
  SAMPLE_SOURCE   = 'BreakpointByteSample.dpr';
  STOP_TIMEOUT_MS = 30000;
  // The numbers BreakpointByteSample.dpr runs with.
  WITNESS_ID      = 3;
  WITNESS_PASSES  = 8;
  REP_CALLS       = 6;
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');
  BITNESS_SUFFIX: array[Boolean] of string = ('_32', '_64');

type
  TSampleBinary = record
    Caption:    string;
    Exe:        string;
    Map:        string;
    Rsm:        string;
    SourceRoot: string;
    Is64:       Boolean;
  end;

  TStop = record
    Valid:  Boolean;
    Reason: TStopReason;
    Line:   Integer;
    Tid:    Cardinal;
    IP:     UInt64;
    function Text: string;
  end;

  TSessionWatch = class
  public
    Exited: Boolean;
    Code:   Integer;
    procedure Reset;
    procedure HandleExit(ExitCode: Integer);
  end;

var
  GWatch: TSessionWatch;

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

function TStop.Text: string;
begin
  if not Valid then
    Exit('(no stop)');
  Result := Format('%s stop on line %d at $%x, thread %d', [ReasonName(Reason), Line, IP, Tid]);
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
      if Lines[I].Contains('{BB:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail(Format('marker %s not found in %s', [Marker, SAMPLE_SOURCE]));
end;

procedure PumpUntilStoppedOrExited(Session: TDebugSession; TimeoutMs: Cardinal = STOP_TIMEOUT_MS);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

// Stopped at the entry point.
function Launch(const Binary: TSampleBinary; const Args: string): TDebugSession;
begin
  Assert.IsTrue(FileExists(Binary.Exe), Binary.Caption + ': fixture missing at ' + Binary.Exe +
    ' -- run build_and_run.bat');
  Result := TDebugSession.Create;
  try
    GWatch.Reset;
    Result.OnSessionExited := GWatch.HandleExit;
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := Binary.Exe;
    Opts.MapPath     := Binary.Map;
    Opts.RsmPath     := Binary.Rsm;
    Opts.SourceRoot  := Binary.SourceRoot;
    Opts.Args        := Args;
    Opts.StopAtEntry := True;
    Opts.ExceptionFiltersSet := True;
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

procedure SetBreakpoints(Session: TDebugSession; const Specs: array of TBpLineSpec);
begin
  var All: TArray<TBpLineSpec>;
  SetLength(All, Length(Specs));
  for var I := 0 to High(Specs) do
    All[I] := Specs[I];
  Session.SetBreakpoints(SAMPLE_SOURCE, All);
  Session.Pump;
end;

function OnLine(Line: Integer; const Condition: string = ''): TBpLineSpec;
begin
  Result := Default(TBpLineSpec);
  Result.Line      := Line;
  Result.Condition := Condition;
end;

function RunToNextStop(Session: TDebugSession): Boolean;
begin
  if Session.State = dsStopped then
    Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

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

function Here(Session: TDebugSession): TStop;
begin
  Result := Default(TStop);
  if Session.HasExited or (Session.State <> dsStopped) then
    Exit;
  Result.Valid  := True;
  Result.Reason := Session.StopReason;
  Result.Tid    := Session.GetStoppedThreadId;
  var Routine, FileName: string;
  Session.GetCurrentLocation(Routine, FileName, Result.Line);
  var Frames := Session.GetCallStack;
  if Length(Frames) > 0 then
    Result.IP := Frames[0].IP;
end;

// "3  (0x3)" -> "3".
function ValueIn(const Rendered: string): string;
begin
  Result := Rendered;
  var Cut := Pos('  ', Result);
  if Cut > 0 then
    Result := Copy(Result, 1, Cut - 1);
end;

// Length of the rep instruction at VA, read as the program has it.
function RepLengthAt(Session: TDebugSession; VA: UInt64; Is64: Boolean): Integer;
begin
  var Bytes: TBytes;
  SetLength(Bytes, 16);
  var Got := Integer(Session.Debugger.ReadCodeMemoryAt(VA, @Bytes[0], Length(Bytes)));
  Result := RepStringInstructionLength(Bytes, Got, Is64);
end;

{ TBreakpointByteTests }

procedure TBreakpointByteTests.Setup;
begin
  FProblems := TList<string>.Create;
end;

procedure TBreakpointByteTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TBreakpointByteTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TBreakpointByteTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(FProblems.Count.ToString + ' problem(s):' + sLineBreak + string.Join(sLineBreak, FProblems.ToArray));
end;

{ 1. threads }

procedure TBreakpointByteTests.ConditionalBreakpoint_PassedByThreadsInATightLoop_StopsEveryPassOfTheWitness;
// The noisy threads hit PASS_LINE all the time, each hit with a false
// condition: the byte is taken away for one thread and one instruction, over
// and over, and was away for most of the time the process ran. Every other
// thread ran in that window, and the witness passed the breakpoint unseen
// (measured: eight passes of eight). The other threads are held now while the
// byte is away, so each pass of the witness meets it.
begin
  var PassLine := MarkerLine('PASS_LINE');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '-threads');
    try
      SetBreakpoints(Session, [OnLine(PassLine, Format('Who = %d', [WITNESS_ID]))]);
      var Stops := 0;
      var Wrong := '';
      while RunToNextStop(Session) do begin
        var Stop := Here(Session);
        var Who := Session.Evaluate('Who');
        if (Stop.Reason = srBreakpoint) and (Stop.Line = PassLine) and Who.Success and
           (ValueIn(Who.Value) = IntToStr(WITNESS_ID)) then
          Inc(Stops)
        else
          Wrong := Wrong + Format(' [%s, Who = %s]', [Stop.Text, Who.Value]);
        if Stops > WITNESS_PASSES then
          Break;
      end;
      Check(Stops = WITNESS_PASSES, Format('%s: the witness stopped %d time(s) in %d passes', [Binary.Caption, Stops,
        WITNESS_PASSES]));
      Check(Wrong = '', Format('%s: stops that are not the witness on line %d:%s', [Binary.Caption, PassLine, Wrong]));
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 2. a rep instruction }

procedure TBreakpointByteTests.Breakpoint_OnARepInstruction_StopsOncePerExecution;
// The single step that puts the byte back retires ONE iteration of the rep and
// leaves the thread on it. Planted again at once, the byte stopped the thread
// again: six continues, six stops at the same address, in the first call. The
// thread runs on to the instruction after it, and the byte goes back there.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var RepLine := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var Session := Launch(Binary, '-rep');
    try
      SetBreakpoints(Session, [OnLine(RepLine)]);
      var Stops := 0;
      var Addresses := TList<UInt64>.Create;
      try
        while RunToNextStop(Session) do begin
          var Stop := Here(Session);
          Check((Stop.Reason = srBreakpoint) and (Stop.Line = RepLine), Format('%s: %s, expected the breakpoint ' +
            'on line %d', [Binary.Caption, Stop.Text, RepLine]));
          Inc(Stops);
          // While the process is there to read: the fixture still builds the case.
          if Stops = 1 then
            Check(RepLengthAt(Session, Stop.IP, Is64) > 0, Format('%s: the instruction at $%x is not a rep ' +
              'instruction: the fixture no longer builds the case', [Binary.Caption, Stop.IP]));
          if not Addresses.Contains(Stop.IP) then
            Addresses.Add(Stop.IP);
          if Stops > REP_CALLS + 4 then
            Break;
        end;
        Check(Stops = REP_CALLS, Format('%s: the breakpoint on the rep instruction stopped %d time(s) in %d ' +
          'executions', [Binary.Caption, Stops, REP_CALLS]));
        Check(Addresses.Count = 1, Format('%s: the stops are at %d addresses', [Binary.Caption, Addresses.Count]));
      finally
        Addresses.Free;
      end;
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

type
  TRepStep = (rsOver, rsInto, rsInstrInto, rsInstrOver);

const
  REP_STEP_NAME: array[TRepStep] of string = ('step over', 'step into', 'instruction step into',
    'instruction step over');

function DoRepStep(Session: TDebugSession; Step: TRepStep; out Refusal: string): Boolean;
begin
  Refusal := '';
  case Step of
    rsOver:      Session.StepOver;
    rsInto:      Session.StepInto;
    rsInstrInto: if not Session.StepInstruction(iskInto, 0, Refusal) then Exit(False);
    rsInstrOver: if not Session.StepInstruction(iskOver, 0, Refusal) then Exit(False);
  end;
  PumpUntilStoppedOrExited(Session);
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

procedure TBreakpointByteTests.RunRepSteps(Is64: Boolean);
begin
  var Binary   := SampleBinary(Is64);
  var RepLine  := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
  var NextLine := MarkerLine('REP_AFTER' + BITNESS_SUFFIX[Is64]);
  var Session  := Launch(Binary, '-rep');
  try
    SetBreakpoints(Session, [OnLine(RepLine)]);
    // One call per kind of step: the breakpoint stops each call once.
    for var Step := Low(TRepStep) to High(TRepStep) do begin
      var Caption := Format('%s, %s from the breakpoint on the rep', [Binary.Caption, REP_STEP_NAME[Step]]);
      var AtBp := Default(TStop);
      if RunToNextStop(Session) then
        AtBp := Here(Session);
      Check(AtBp.Valid and (AtBp.Reason = srBreakpoint) and (AtBp.Line = RepLine), Format('%s: %s, expected the ' +
        'breakpoint on line %d (%s)', [Caption, AtBp.Text, RepLine, HowItEnded]));
      if not AtBp.Valid then
        Exit;
      var Length_ := RepLengthAt(Session, AtBp.IP, Is64);
      var Refusal: string;
      var Landed := Default(TStop);
      if DoRepStep(Session, Step, Refusal) then
        Landed := Here(Session);
      {$IFOPT Q+}{$DEFINE BBT_RESTORE_Q}{$Q-}{$ENDIF}
      var Expected := AtBp.IP + UInt64(Length_);
      {$IFDEF BBT_RESTORE_Q}{$Q+}{$UNDEF BBT_RESTORE_Q}{$ENDIF}
      Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = NextLine) and (Landed.IP = Expected),
        Format('%s: %s, expected a step stop on line %d at $%x, after the instruction%s', [Caption, Landed.Text,
        NextLine, Expected, IfThen(Refusal <> '', ' (refused: ' + Refusal + ')', '')]));
      if not Landed.Valid then
        Exit;
    end;
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
  finally
    EndSession(Session);
  end;
end;

procedure TBreakpointByteTests.Steps_FromABreakpointOnARepInstruction_CompleteTheInstruction;
// Each step starts with the breakpoint's re-arm, whose single step retires one
// iteration. The byte went back under the thread, which stopped on it again as
// a breakpoint. The re-arm now runs on to the instruction after the rep, and
// the landing there is judged by the step: the next line, and for an
// instruction step the next instruction -- the whole rep, as the instruction
// step already documents for a rep without a breakpoint.
begin
  for var Is64 in [False, True] do
    RunRepSteps(Is64);
  AssertNoProblems;
end;

procedure TBreakpointByteTests.StepInto_FromTheLineOfARepInstruction_CompletesTheInstruction;
// No breakpoint on the rep. From the line before it, a step into lands on it;
// a step into from there single-stepped every iteration and gave up after
// 10 000, on the same line in the middle of the instruction. A rep is now run
// past as one instruction. The step over from it is the control: it completed,
// one event per iteration.
begin
  for var Is64 in [False, True] do begin
    var Binary     := SampleBinary(Is64);
    var BeforeLine := MarkerLine('REP_BEFORE' + BITNESS_SUFFIX[Is64]);
    var RepLine    := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var NextLine   := MarkerLine('REP_AFTER' + BITNESS_SUFFIX[Is64]);
    var Session    := Launch(Binary, '-rep');
    try
      SetBreakpoints(Session, [OnLine(BeforeLine)]);
      for var Step in [rsInto, rsOver] do begin
        var Caption := Format('%s, %s from the line of the rep', [Binary.Caption, REP_STEP_NAME[Step]]);
        var AtBefore := Default(TStop);
        if RunToNextStop(Session) then
          AtBefore := Here(Session);
        Check(AtBefore.Valid and (AtBefore.Line = BeforeLine), Format('%s: %s, expected the breakpoint on line %d',
          [Caption, AtBefore.Text, BeforeLine]));
        if not AtBefore.Valid then
          Exit;
        var Refusal: string;
        var OnRep := Default(TStop);
        if DoRepStep(Session, rsInto, Refusal) then
          OnRep := Here(Session);
        Check(OnRep.Valid and (OnRep.Reason = srStep) and (OnRep.Line = RepLine), Format('%s: the step into from ' +
          'line %d: %s, expected line %d', [Caption, BeforeLine, OnRep.Text, RepLine]));
        if not OnRep.Valid then
          Exit;
        var Length_ := RepLengthAt(Session, OnRep.IP, Is64);
        Check(Length_ > 0, Format('%s: no rep instruction at $%x: the fixture no longer builds the case', [Caption,
          OnRep.IP]));
        var Landed := Default(TStop);
        if DoRepStep(Session, Step, Refusal) then
          Landed := Here(Session);
        {$IFOPT Q+}{$DEFINE BBT_RESTORE_Q}{$Q-}{$ENDIF}
        var Expected := OnRep.IP + UInt64(Length_);
        {$IFDEF BBT_RESTORE_Q}{$Q+}{$UNDEF BBT_RESTORE_Q}{$ENDIF}
        Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = NextLine) and (Landed.IP = Expected),
          Format('%s: %s, expected a step stop on line %d at $%x', [Caption, Landed.Text, NextLine, Expected]));
        if not Landed.Valid then
          Exit;
      end;
      Session.SetBreakpoints(SAMPLE_SOURCE, nil);
      Session.Pump;
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

initialization
  GWatch := TSessionWatch.Create;
  TDUnitX.RegisterTestFixture(TBreakpointByteTests);

finalization
  GWatch.Free;

end.
