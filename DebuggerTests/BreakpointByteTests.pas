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
//   3. The hold's OWNERS (section AS): a run past a rep that ends inside a call
//      the debugger makes, an owner left behind, an owner suspended by the
//      program, the watchdog, an owner whose single step is still on its way.
//   4. A rep whose next instruction carries a breakpoint that does not stop,
//      an instruction step from the middle of a run.
//   5. A condition whose call needs another thread.
//   6. A step abandoned at the end of its run.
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
    /// <summary>A pause catches a thread in the middle of a <c>rep</c> under a
    /// breakpoint that does not stop; an evaluation on another thread lets it
    /// finish there, inside the debugger's call: the run ends in the call, no
    /// owner is left behind, and the program runs to its end.</summary>
    [Test] procedure Evaluation_WhileAThreadRunsPastARepBreakpoint_EndsTheRunInTheCall;
    /// <summary>The same with the pump made to skip the run's end as before:
    /// the owner left behind is found at the next continue and its re-arm
    /// completed, instead of every other thread being held while it runs
    /// free.</summary>
    [Test] procedure Continue_AfterARunEndSkippedInACall_CompletesTheOwnerLeftBehind;
    /// <summary>A thread that owes a breakpoint its re-arm is kept suspended by
    /// another party: nobody is held for it, the thread that resumes it runs,
    /// and the program runs to its end without the watchdog.</summary>
    [Test] procedure Continue_WithTheOwnerSuspendedByTheProgram_HoldsNobodyForIt;
    /// <summary>The same with the suspend count hidden from the hold: the
    /// watchdog releases the held threads, and the program runs to its
    /// end.</summary>
    [Test] procedure Continue_WithASuspendedOwnerTheHoldCannotSee_IsReleasedByTheWatchdog;
    /// <summary>Threads pass a breakpoint that never stops in a tight loop: an
    /// owner found past its instruction before its single step arrives keeps
    /// its re-arm, and no re-arm is completed early.</summary>
    [Test] procedure Continue_WithAnOwnersSingleStepStillOnItsWay_KeepsItsReArm;
    /// <summary>A step from the line of a <c>rep</c> whose next instruction
    /// carries a breakpoint that does not stop lands on that instruction, not
    /// one instruction later; from a breakpoint on the <c>rep</c> too.</summary>
    [Test] procedure Steps_FromARepToABreakpointThatDoesNotStop_LandAfterTheInstruction;
    /// <summary>A data breakpoint stops a thread in the middle of a <c>rep</c>
    /// under a breakpoint that does not stop; an instruction step from there
    /// lands on the instruction after the <c>rep</c>.</summary>
    [Test] procedure InstructionStep_FromTheMiddleOfARepRunPast_Lands;
    /// <summary>A condition that calls a function needing another thread: the
    /// other threads run during the call, so the condition holds and every
    /// pass stops.</summary>
    [Test] procedure ConditionCall_NeedingAnotherThread_IsNotHeld;
    /// <summary>The handler of the hit that ends a step's run past a
    /// <c>rep</c> raises: the step is abandoned with its run, and the run's
    /// one-shot does not stay behind.</summary>
    [Test] procedure StepHandlerThatRaises_AtTheEndOfARunPast_LeavesNoOneShot;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils,
  DebugTarget, DebugSessionTypes, DebugSession, X86Decode, WinDebuggerBase;

const
  THREAD_SUSPEND_RESUME = $0002;

function OpenThread(dwDesiredAccess: DWORD; bInheritHandle: BOOL; dwThreadId: DWORD): THandle;
  stdcall; external kernel32 name 'OpenThread';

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

{ 3. the hold's owners: left behind, suspended, released by the watchdog }

const
  NEVER           = '>= 2000000000';
  CALL_DELAY_MS   = 300;
  PAUSE_ATTEMPTS  = 25;
  SUSPEND_PASSES  = 3;
  COND_PASSES     = 3;
  // A rep of a megabyte stepped once per iteration would take this many
  // single steps inside the call; a run past it takes a handful.
  MANY_CALL_STEPS = 1000;

type
  THoldCounts = record
    Watchdog:    Integer;
    Stale:       Integer;
    OnTheirWay:  Integer;
    Suspended:   Integer;
    RunsInCalls: Integer;
    function Since(const Before: THoldCounts): THoldCounts;
    function Text: string;
  end;

function THoldCounts.Since(const Before: THoldCounts): THoldCounts;
begin
  Result.Watchdog    := Watchdog - Before.Watchdog;
  Result.Stale       := Stale - Before.Stale;
  Result.OnTheirWay  := OnTheirWay - Before.OnTheirWay;
  Result.Suspended   := Suspended - Before.Suspended;
  Result.RunsInCalls := RunsInCalls - Before.RunsInCalls;
end;

function THoldCounts.Text: string;
begin
  Result := Format('watchdog releases %d, owners left behind and completed %d, owners kept with their single ' +
    'step on its way %d, owners found suspended %d, runs ended in calls %d',
    [Watchdog, Stale, OnTheirWay, Suspended, RunsInCalls]);
end;

function HoldCounts(Session: TDebugSession): THoldCounts;
begin
  var Hold: IBreakpointHoldTarget;
  Assert.IsTrue(Supports(Session.Debugger, IBreakpointHoldTarget, Hold),
    'the engine does not implement IBreakpointHoldTarget');
  Result.Watchdog    := Hold.HoldWatchdogReleases;
  Result.Stale       := Hold.StaleRearmOwnersCompleted;
  Result.OnTheirWay  := Hold.RearmStepsFoundOnTheirWay;
  Result.Suspended   := Hold.RearmOwnersFoundSuspended;
  Result.RunsInCalls := Hold.RunPastsFinishedInCalls;
end;

function OnLineNever(Line: Integer): TBpLineSpec;
begin
  Result := Default(TBpLineSpec);
  Result.Line         := Line;
  Result.HitCondition := NEVER;
end;

procedure RunFor(Session: TDebugSession; Ms: Cardinal);
begin
  var Deadline := GetTickCount64 + Ms;
  while (GetTickCount64 < Deadline) and (not Session.HasExited) and (Session.State <> dsStopped) do
    Session.Pump;
end;

function IntValueOf(Session: TDebugSession; const Expr: string): Int64;
begin
  var Value := Session.Evaluate(Expr);
  if not Value.Success then
    Exit(-1);
  Result := StrToInt64Def(ValueIn(Value.Value), -1);
end;

// Pauses the program until the handshake worker stands on the rep line (in the
// middle of the instruction, or about to run it) and the reported thread, the
// main one, in the program's own code, where a call runs at once.
function PauseWithTheWorkerOnTheRep(Session: TDebugSession; RepLine: Integer; out Tries: Integer): Boolean;
begin
  Result := False;
  Tries := 0;
  while Tries < PAUSE_ATTEMPTS do begin
    Inc(Tries);
    if Session.State = dsStopped then
      Session.ContinueExecution;
    RunFor(Session, 40);
    if Session.HasExited then
      Exit;
    Session.Pause;
    PumpUntilStoppedOrExited(Session, 10000);
    if Session.HasExited or (Session.State <> dsStopped) then
      Exit;
    var Tid := IntValueOf(Session, 'GHandshakeTid');
    if Tid <= 0 then
      Continue;
    var Worker := Session.GetCallStack(Cardinal(Tid));
    if (Length(Worker) = 0) or (Worker[0].SourceLine <> RepLine) then
      Continue;
    var Main := Session.GetCallStack;
    if (Length(Main) > 0) and SameText(ExtractFileName(Main[0].SourceFile), SAMPLE_SOURCE) then
      Exit(True);
  end;
end;

// A single step of a native thread, or of a 32-bit one (STATUS_WX86_SINGLE_STEP).
function IsSingleStepExceptionCode(Code: DWORD): Boolean;
begin
  Result := (Code = DWORD(EXCEPTION_SINGLE_STEP)) or (Code = $4000001E);
end;

// An evaluation of ProbeDelay on the paused main thread; the single steps the
// call's pump met are counted.
function EvaluateProbeDelay(Session: TDebugSession; out CallSingleSteps: Integer): TSessionEvalResult;
begin
  var Steps := 0;
  TWinDebugger.DebugEventHookForTests :=
    procedure(const Ev: TDebugEvent; InSyntheticCall: Boolean)
    begin
      if InSyntheticCall and (Ev.dwDebugEventCode = EXCEPTION_DEBUG_EVENT) and
         IsSingleStepExceptionCode(Ev.Exception.ExceptionRecord.ExceptionCode) then
        Inc(Steps);
    end;
  try
    Result := Session.Evaluate(Format('ProbeDelay(%d)', [CALL_DELAY_MS]));
  finally
    TWinDebugger.DebugEventHookForTests := nil;
  end;
  CallSingleSteps := Steps;
end;

procedure TBreakpointByteTests.Evaluation_WhileAThreadRunsPastARepBreakpoint_EndsTheRunInTheCall;
// The worker owes the rep's re-arm and runs past it to a one-shot at the next
// instruction, the other threads held. A pause releases the hold, and the call
// the evaluation makes lets the worker run: it reached the one-shot inside the
// call's pump, which skipped it as a planted breakpoint. The run never ended,
// the re-arm stayed owed and the rep's byte away, and from the next continue on
// every other thread was held while the worker ran free -- here the main thread,
// which the worker waits for: the program hung. The free-running looper meets
// the rep's breakpoint inside the call too, where its re-arm was planted again
// mid-instruction: one single step per iteration of a megabyte.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var RepLine := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var LoopLine := MarkerLine('LOOP_REP' + BITNESS_SUFFIX[Is64]);
    var Session := Launch(Binary, '-repcall 1');
    try
      // The looper's rep is a routine of its own: a shared end would let one
      // run pass it while the other steps off it inside the call, where nothing
      // is held -- an owner then left behind and completed at the continue,
      // which the next test builds on purpose.
      SetBreakpoints(Session, [OnLineNever(RepLine), OnLineNever(LoopLine)]);
      var Before := HoldCounts(Session);
      var Tries: Integer;
      var Built := PauseWithTheWorkerOnTheRep(Session, RepLine, Tries);
      Check(Built, Format('%s: no pause found the worker on the rep in %d tries (%s)', [Binary.Caption, Tries,
        HowItEnded]));
      if not Built then
        Continue;
      var Steps: Integer;
      var PassesBefore := IntValueOf(Session, 'GLooperPasses');
      var Value := EvaluateProbeDelay(Session, Steps);
      var Passes := IntValueOf(Session, 'GLooperPasses') - PassesBefore;
      var InCall := HoldCounts(Session).Since(Before);
      Check(Value.Success and (ValueIn(Value.Value) = IntToStr(CALL_DELAY_MS)), Format('%s: ProbeDelay(%d) = %s ' +
        '(success %s)', [Binary.Caption, CALL_DELAY_MS, Value.Value, BoolToStr(Value.Success, True)]));
      Check(InCall.RunsInCalls >= 1, Format('%s: no run past the rep ended inside the call: the case was not ' +
        'built (%s)', [Binary.Caption, InCall.Text]));
      // One single step per pass of the looper (its re-arm's first iteration);
      // stepped once per iteration, a megabyte took the whole call and more.
      Check((Passes >= 1) and (Steps <= 2 * Passes + MANY_CALL_STEPS div 100), Format('%s: %d single steps ' +
        'inside the call for %d pass(es) of the looper through the rep', [Binary.Caption, Steps, Passes]));
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Counts := HoldCounts(Session).Since(Before);
      Check((Counts.Stale = 0) and (Counts.Watchdog = 0), Format('%s: an owner was left behind by the call (%s)',
        [Binary.Caption, Counts.Text]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TBreakpointByteTests.Continue_AfterARunEndSkippedInACall_CompletesTheOwnerLeftBehind;
// The defence behind the pump's fix: an owner that has left its instruction
// unseen is found where it stands at the next continue, and its re-arm is
// completed. Before, the hold took it for running and suspended every other
// thread -- the main thread the worker waits for -- until something else
// happened; nothing did.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var RepLine := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var Session := Launch(Binary, '-repcall 0');
    try
      SetBreakpoints(Session, [OnLineNever(RepLine)]);
      var Before := HoldCounts(Session);
      var Tries: Integer;
      var Built := PauseWithTheWorkerOnTheRep(Session, RepLine, Tries);
      Check(Built, Format('%s: no pause found the worker on the rep in %d tries (%s)', [Binary.Caption, Tries,
        HowItEnded]));
      if not Built then
        Continue;
      var Steps: Integer;
      var Value: TSessionEvalResult;
      TWinDebugger.RearmHoldSeamsForTests.LeaveRunEndsInCalls := True;
      try
        Value := EvaluateProbeDelay(Session, Steps);
      finally
        TWinDebugger.RearmHoldSeamsForTests.LeaveRunEndsInCalls := False;
      end;
      Check(Value.Success, Format('%s: ProbeDelay failed: %s', [Binary.Caption, Value.Value]));
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Counts := HoldCounts(Session).Since(Before);
      Check(Counts.Stale >= 1, Format('%s: the owner left behind by the call was not completed at a continue ' +
        '(%s)', [Binary.Caption, Counts.Text]));
      Check(Counts.Watchdog = 0, Format('%s: the watchdog had to release the hold (%s)', [Binary.Caption,
        Counts.Text]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

// Stops at SUSPEND_LINE, suspends the worker there through a handle of the
// test's own -- what the program's SuspendThread, a profiler's or a crash
// reporter's snapshot does to it -- and runs to the end, counting the stops.
procedure RunWithTheWorkerSuspendedAtTheFirstStop(Session: TDebugSession; SuspendLine: Integer;
  out Stops: Integer; out Wrong: string);
begin
  Stops := 0;
  Wrong := '';
  while RunToNextStop(Session) do begin
    var Stop := Here(Session);
    if (Stop.Reason <> srBreakpoint) or (Stop.Line <> SuspendLine) then begin
      Wrong := Wrong + ' [' + Stop.Text + ']';
      Continue;
    end;
    Inc(Stops);
    if Stops = 1 then begin
      var Worker := OpenThread(THREAD_SUSPEND_RESUME, False, Stop.Tid);
      if Worker <> 0 then begin
        SuspendThread(Worker);
        CloseHandle(Worker);
      end else
        Wrong := Wrong + ' [the worker could not be opened]';
    end;
    if Stops > SUSPEND_PASSES then
      Break;
  end;
end;

procedure TBreakpointByteTests.Continue_WithTheOwnerSuspendedByTheProgram_HoldsNobodyForIt;
// The worker resumes from the breakpoint owing its re-arm and is suspended by
// someone else: it cannot run its instruction. The hold took it for running
// and suspended every other thread, the main thread that would resume it
// among them: the program hung for ever. Its suspend count is read at the
// continue now; nobody is held for it, its byte goes back, and when the main
// thread resumes it, it traps on its own byte and steps off as usual.
begin
  var SuspendLine := MarkerLine('SUSPEND_LINE');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '-suspend');
    try
      SetBreakpoints(Session, [OnLine(SuspendLine)]);
      var Before := HoldCounts(Session);
      var Stops: Integer;
      var Wrong: string;
      RunWithTheWorkerSuspendedAtTheFirstStop(Session, SuspendLine, Stops, Wrong);
      var Counts := HoldCounts(Session).Since(Before);
      Check(Stops = SUSPEND_PASSES, Format('%s: %d stop(s) on line %d in %d passes (%s)', [Binary.Caption, Stops,
        SuspendLine, SUSPEND_PASSES, HowItEnded]));
      Check(Wrong = '', Format('%s: unexpected:%s', [Binary.Caption, Wrong]));
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      Check((Counts.Suspended >= 1) and (Counts.Watchdog = 0), Format('%s: the suspended owner was not seen at ' +
        'the continue (%s)', [Binary.Caption, Counts.Text]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TBreakpointByteTests.Continue_WithASuspendedOwnerTheHoldCannotSee_IsReleasedByTheWatchdog;
// Whatever a continue cannot see (a suspension that lands after it, a thread
// blocked in the kernel): with no debug event while threads are held, the
// watchdog gives the owner up until its next event and releases them.
begin
  var SuspendLine := MarkerLine('SUSPEND_LINE');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '-suspend');
    try
      SetBreakpoints(Session, [OnLine(SuspendLine)]);
      var Before := HoldCounts(Session);
      var Stops: Integer;
      var Wrong: string;
      TWinDebugger.RearmHoldSeamsForTests.IgnoreSuspendCount := True;
      try
        RunWithTheWorkerSuspendedAtTheFirstStop(Session, SuspendLine, Stops, Wrong);
      finally
        TWinDebugger.RearmHoldSeamsForTests.IgnoreSuspendCount := False;
      end;
      var Counts := HoldCounts(Session).Since(Before);
      Check(Stops = SUSPEND_PASSES, Format('%s: %d stop(s) on line %d in %d passes (%s)', [Binary.Caption, Stops,
        SuspendLine, SUSPEND_PASSES, HowItEnded]));
      Check(Wrong = '', Format('%s: unexpected:%s', [Binary.Caption, Wrong]));
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      Check(Counts.Watchdog >= 1, Format('%s: the watchdog never released the hold (%s)', [Binary.Caption,
        Counts.Text]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TBreakpointByteTests.Continue_WithAnOwnersSingleStepStillOnItsWay_KeepsItsReArm;
// The noisy threads pass a breakpoint that never stops, so that at most
// continues one of them has run its instruction and its single step is still
// on its way: queued behind the event being continued, or still inside the
// kernel. Found past its instruction, such an owner was taken for one that had
// left it unseen and its re-arm completed: from then on nothing said that the
// thread owed the engine an event, and a detach at a stop that came before it
// let the single step reach the program (Detach_AtAPauseStop_... in
// CodePatchTests: 7 attempts of 660). Kept now until its single step arrives.
// No path in this program consumes an owner's single step elsewhere, so not
// one re-arm may be completed early. Measured: an owner found on its way and
// kept 1 215 to 3 365 times per bitness and run; with the old verdict 852 to
// 2 755 re-arms completed early, and the test failed 5 runs of 5.
begin
  var PassLine := MarkerLine('PASS_LINE');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '-threads');
    try
      SetBreakpoints(Session, [OnLineNever(PassLine)]);
      var Before := HoldCounts(Session);
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Counts := HoldCounts(Session).Since(Before);
      // Not vacuous: owners were found with their single step on its way.
      Check(Counts.OnTheirWay > 0, Format('%s: no owner was found past its instruction before its single step ' +
        'arrived, and the test exercised nothing (%s)', [Binary.Caption, Counts.Text]));
      Check(Counts.Stale = 0, Format('%s: re-arms completed while their single step was still on its way (%s)',
        [Binary.Caption, Counts.Text]));
      Check(Counts.Watchdog = 0, Format('%s: the watchdog had to release the hold (%s)', [Binary.Caption,
        Counts.Text]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 4. a rep whose next instruction carries a breakpoint, and a stop in a rep }

procedure TBreakpointByteTests.Steps_FromARepToABreakpointThatDoesNotStop_LandAfterTheInstruction;
// The run past the rep ends on the breakpoint at the next instruction, whose
// hit belongs to that breakpoint. The host was asked, the hit did not stop, and
// the breakpoint's re-arm single step was judged as the step's landing: one
// instruction late, on the line after. The run's end is the step's landing now,
// judged before the breakpoint's instruction runs.

  procedure RunOnOneBitness(Is64: Boolean);
  begin
    var Binary     := SampleBinary(Is64);
    var BeforeLine := MarkerLine('REP_BEFORE' + BITNESS_SUFFIX[Is64]);
    var RepLine    := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var NextLine   := MarkerLine('REP_AFTER' + BITNESS_SUFFIX[Is64]);
    var Session    := Launch(Binary, '-rep');
    try
      // From the line of the rep, reached by a step: the step's own run.
      SetBreakpoints(Session, [OnLine(BeforeLine), OnLineNever(NextLine)]);
      for var Step in [rsInto, rsOver] do begin
        var Caption := Format('%s, %s from the line of the rep', [Binary.Caption, REP_STEP_NAME[Step]]);
        var Refusal: string;
        var OnRep := Default(TStop);
        if RunToNextStop(Session) and DoRepStep(Session, rsInto, Refusal) then
          OnRep := Here(Session);
        Check(OnRep.Valid and (OnRep.Line = RepLine), Format('%s: %s, expected line %d', [Caption, OnRep.Text,
          RepLine]));
        if not OnRep.Valid then
          Exit;
        var Length_ := RepLengthAt(Session, OnRep.IP, Is64);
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
      // From a breakpoint on the rep: the run of the breakpoint's re-arm.
      SetBreakpoints(Session, [OnLine(RepLine), OnLineNever(NextLine)]);
      for var Step in [rsOver, rsInto] do begin
        var Caption := Format('%s, %s from the breakpoint on the rep', [Binary.Caption, REP_STEP_NAME[Step]]);
        var AtBp := Default(TStop);
        if RunToNextStop(Session) then
          AtBp := Here(Session);
        Check(AtBp.Valid and (AtBp.Reason = srBreakpoint) and (AtBp.Line = RepLine), Format('%s: %s, expected the ' +
          'breakpoint on line %d', [Caption, AtBp.Text, RepLine]));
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

begin
  for var Is64 in [False, True] do
    RunOnOneBitness(Is64);
  AssertNoProblems;
end;

procedure TBreakpointByteTests.InstructionStep_FromTheMiddleOfARepRunPast_Lands;
// The breakpoint on the rep does not stop, so its re-arm runs past the rep to a
// one-shot at the next instruction; a data breakpoint on the destination stops
// the thread half way. An instruction step's target is that same address, where
// the run's one-shot already was, so it planted nothing; the run's end was then
// judged as a single step, which an instruction step by one-shot does not take,
// and the program ran on. The run's end is the instruction step's landing now.
const
  // Half way through the copy: the destination's address plus the offset, as
  // a literal (the debug info types the array as one Byte, so an index of it
  // does not evaluate).
  WATCHED = '@GRepDst';
  WATCHED_OFFSET = 32768;

  // The first hexadecimal number of a rendered value ("$1F2E3C", "0x1f2e3c").
  function HexNumberIn(const Text: string; out Value: UInt64): Boolean;
  begin
    var Start := Pos('$', Text);
    var Skip := 1;
    if Start = 0 then begin
      Start := Pos('0x', LowerCase(Text));
      Skip := 2;
    end;
    if Start = 0 then
      Exit(False);
    var Digits := '';
    var I := Start + Skip;
    while (I <= Length(Text)) and CharInSet(Text[I], ['0'..'9', 'a'..'f', 'A'..'F']) do begin
      Digits := Digits + Text[I];
      Inc(I);
    end;
    Result := (Digits <> '') and TryStrToUInt64('$' + Digits, Value);
  end;

  procedure RunOnOneBitness(Is64: Boolean);
  begin
    var Binary   := SampleBinary(Is64);
    var RepLine  := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var NextLine := MarkerLine('REP_AFTER' + BITNESS_SUFFIX[Is64]);
    var Session  := Launch(Binary, '-rep');
    try
      SetBreakpoints(Session, [OnLineNever(RepLine)]);
      var WatchedExpr: string := WATCHED;
      var Watched := Session.Evaluate(WatchedExpr);
      var Base: UInt64 := 0;
      var Readable := Watched.Success and HexNumberIn(Watched.Value, Base);
      Check(Readable, Format('%s: %s could not be evaluated: %s', [Binary.Caption, WatchedExpr, Watched.Value]));
      if not Readable then
        Exit;
      var WatchedAddress := Format('$%x', [Base + WATCHED_OFFSET]);
      for var Step in [rsInstrInto, rsInstrOver] do begin
        var Caption := Format('%s, %s from the middle of the rep', [Binary.Caption, REP_STEP_NAME[Step]]);
        var Spec := Default(TDataBpSpec);
        Spec.Expression := WatchedAddress;
        Spec.SizeBytes  := 1;
        Spec.WriteOnly  := True;
        var Armed := Session.SetDataBreakpoints([Spec]);
        Check((Length(Armed) = 1) and Armed[0].Verified, Format('%s: the data breakpoint on %s (%s) was refused',
          [Caption, WatchedExpr, Spec.Expression]));
        var Mid := Default(TStop);
        if RunToNextStop(Session) then
          Mid := Here(Session);
        Session.SetDataBreakpoints(nil);
        Check(Mid.Valid and (Mid.Reason = srDataBreakpoint) and (Mid.Line = RepLine), Format('%s: %s, expected a ' +
          'data breakpoint stop on line %d', [Caption, Mid.Text, RepLine]));
        if not Mid.Valid then
          Exit;
        var Length_ := RepLengthAt(Session, Mid.IP, Is64);
        var Refusal: string;
        var Landed := Default(TStop);
        if DoRepStep(Session, Step, Refusal) then
          Landed := Here(Session);
        {$IFOPT Q+}{$DEFINE BBT_RESTORE_Q}{$Q-}{$ENDIF}
        var Expected := Mid.IP + UInt64(Length_);
        {$IFDEF BBT_RESTORE_Q}{$Q+}{$UNDEF BBT_RESTORE_Q}{$ENDIF}
        Check(Landed.Valid and (Landed.Reason = srStep) and (Landed.Line = NextLine) and (Landed.IP = Expected),
          Format('%s: %s, expected a step stop on line %d at $%x%s (%s)', [Caption, Landed.Text, NextLine, Expected,
          IfThen(Refusal <> '', ' (refused: ' + Refusal + ')', ''), HowItEnded]));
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

begin
  for var Is64 in [False, True] do
    RunOnOneBitness(Is64);
  AssertNoProblems;
end;

{ 5. a condition's call }

procedure TBreakpointByteTests.ConditionCall_NeedingAnotherThread_IsNotHeld;
// The condition is evaluated at the hit, with the hit thread owing the
// breakpoint's re-arm. The call's first continue was made before the call
// counted as in flight, so the hold suspended every other thread for as long
// as the call ran: WaitForPartner waited its two seconds for a partner that
// could not answer, returned 0, and no pass stopped.
begin
  var CondLine := MarkerLine('COND_LINE');
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '-condcall');
    try
      SetBreakpoints(Session, [OnLine(CondLine, 'WaitForPartner() = 1')]);
      var Stops := 0;
      var Wrong := '';
      while RunToNextStop(Session) do begin
        var Stop := Here(Session);
        if (Stop.Reason = srBreakpoint) and (Stop.Line = CondLine) then
          Inc(Stops)
        else
          Wrong := Wrong + ' [' + Stop.Text + ']';
        if Stops > COND_PASSES then
          Break;
      end;
      Check(Stops = COND_PASSES, Format('%s: %d stop(s) in %d passes whose condition holds', [Binary.Caption, Stops,
        COND_PASSES]));
      Check(Wrong = '', Format('%s: unexpected:%s', [Binary.Caption, Wrong]));
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 6. a step abandoned at the end of its run }

procedure TBreakpointByteTests.StepHandlerThatRaises_AtTheEndOfARunPast_LeavesNoOneShot;
// A step into from the line of the rep runs past it on a one-shot at the next
// instruction, and the handler of that one-shot's hit raises: the step is
// abandoned. Its run was not: the one-shot stayed, went back after the thread
// stepped off it, and the thread trapped on it again at the next call of the
// routine, where the run's end was judged as the landing of a step that no
// longer existed.
const
  HANDLER_FAILURE = 'test: the handler of the run''s end fails';
begin
  for var Is64 in [False, True] do begin
    var Binary     := SampleBinary(Is64);
    var BeforeLine := MarkerLine('REP_BEFORE' + BITNESS_SUFFIX[Is64]);
    var RepLine    := MarkerLine('REP_LINE' + BITNESS_SUFFIX[Is64]);
    var Session    := Launch(Binary, '-rep');
    try
      SetBreakpoints(Session, [OnLine(BeforeLine)]);
      var Refusal: string;
      var OnRep := Default(TStop);
      if RunToNextStop(Session) and DoRepStep(Session, rsInto, Refusal) then
        OnRep := Here(Session);
      Check(OnRep.Valid and (OnRep.Line = RepLine), Format('%s: %s, expected the step into to land on line %d',
        [Binary.Caption, OnRep.Text, RepLine]));
      if not OnRep.Valid then
        Continue;
      {$IFOPT Q+}{$DEFINE BBT_RESTORE_Q}{$Q-}{$ENDIF}
      var RunEnd := OnRep.IP + UInt64(RepLengthAt(Session, OnRep.IP, Is64));
      {$IFDEF BBT_RESTORE_Q}{$Q+}{$UNDEF BBT_RESTORE_Q}{$ENDIF}
      Session.SetBreakpoints(SAMPLE_SOURCE, nil);
      Session.Pump;
      var Traps := 0;
      var Failed := False;
      TWinDebugger.DebugEventHookForTests :=
        procedure(const Ev: TDebugEvent; InSyntheticCall: Boolean)
        begin
          if InSyntheticCall or (Ev.dwDebugEventCode <> EXCEPTION_DEBUG_EVENT) then
            Exit;
          var Code := Ev.Exception.ExceptionRecord.ExceptionCode;
          if (Code <> DWORD(EXCEPTION_BREAKPOINT)) and (Code <> $4000001F) then
            Exit;
          if UInt64(Ev.Exception.ExceptionRecord.ExceptionAddress) <> RunEnd then
            Exit;
          Inc(Traps);
          if Failed then
            Exit;
          Failed := True;
          raise EIntOverflow.Create(HANDLER_FAILURE);
        end;
      try
        Session.StepInto;
        var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
        while (not Session.HasExited) and (GetTickCount64 < Deadline) do begin
          Session.PumpGuarded;
          if Session.State = dsStopped then
            Session.ContinueExecution;
        end;
      finally
        TWinDebugger.DebugEventHookForTests := nil;
      end;
      Check(Failed, Format('%s: the run past the rep never ended at $%x: the case was not built', [Binary.Caption,
        RunEnd]));
      Check(Traps = 1, Format('%s: %d trap(s) at the end of the abandoned run ($%x): its one-shot stayed behind',
        [Binary.Caption, Traps, RunEnd]));
      Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0),
        Binary.Caption + ': the program did not end normally: ' + HowItEnded);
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
