unit TimingProfilerTests;

// Routine-level timing driven through TDebugSession alone, as a command-line
// tool or the MCP server drives it (docs/PROFILER_COVERAGE_PLAN.md, increment
// 14; mechanism in docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing"): the
// runtime DLL loaded into the fixture, entry and exit sites in its routines,
// the results read from the session's database. The runtime's logic alone, with
// the negative controls of its rules, is in TimingRuntimeTests.pas.
//
// Fixture: TimingSample (both bitnesses); each scenario is a switch of the
// program, described at the top of TimingSample.dpr.
//
// Counts are exact and compared with the program's own (the fixture ends with
// exit code 3 when its counters are not its constants). Times are compared as
// ratios and orderings with tolerances that survive eight suite workers, never
// as absolute values.
//
// Every test has a sessions root of its own (DELPHI_DEBUGGER_SESSIONS_ROOT).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TTimingProfilerTests = class
  private
    FScratch:   string;
    FSavedRoot: string;
    FProblems:  string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // -calls: the calls of every routine equal the program's own counts; the
    // routine an exception unwinds and the one that raised it have every exit
    // counted as an exception leave, the one that handles it none; a routine
    // with a string local, try..finally and an Exit inside the try is closed
    // once per call (its inner ret does not close it); nested routines are
    // timed.
    [Test] procedure CallCounts_EqualTheProgramsOwn_AndExceptionExitsAreCounted;
    // -calls: a recursive routine's total counts each activation once: it is
    // less than the sum of its call-tree nodes, which hold the inner levels
    // twice.
    [Test] procedure Recursion_TotalCountsEachActivationOnce;
    // -busy: BusyThree does three times the work of BusyOne: their self times
    // stand 1 to 3 within 30 %; neither calls anything, so self is total; the
    // parent's total holds both and its self is small.
    [Test] procedure BusyRoutines_TotalAndSelf_StandAsTheirWork;
    // -thread: a thread that starts and ends during the collection has its
    // calls under a root of its own.
    [Test] procedure AThreadThatComesAndGoes_IsTimed_UnderARootOfItsOwn;
    // -spin: stopped at the runtime's clock (a thread inside the runtime), an
    // evaluation that calls a timed routine answers right and records nothing
    // (the runtime counts the dropped re-entries); the program then ends well.
    [Test] procedure EvaluationOnAThreadStoppedInsideTheRuntime_RecordsNothing;
    // -spin, attached: the runtime loaded at the attach stop, the collection
    // runs, the debugger detaches: the program ends by itself with exit code 0
    // (on x86 with return addresses still replaced as it goes).
    [Test] procedure DetachWithTheRuntimeLoaded_TheProgramEndsNormally;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, System.Math,
  DebugSession, DebugSessionTypes, DebugTarget, ProfilerHost, ProfileStore, ProfileSessions, CoverageCollector,
  TimingProfiler, TestTempDirs;

const
  SAMPLE_NAME     = 'TimingSample';
  RUN_TIMEOUT_MS  = 90000;
  STOP_TIMEOUT_MS = 30000;
  // The fixture's constants (TimingSample.dpr).
  OUTER_CALLS = 50;
  LEAF_IN_OUTER = 4;
  LEAF_IN_MIDDLE = 2;
  NESTED_IN_OUTER = 3;
  RECURSE_CALLS = 10;
  RECURSE_DEPTH = 5;
  FINALLY_CALLS = 20;
  CATCH_CALLS = 25;
  THREAD_CALLS = 40;
  BUSY_ROUNDS = 200;
  // BusyThree against BusyOne: 1 to 3, within 30 %.
  RATIO_LOW  = 2.1;
  RATIO_HIGH = 3.9;

type
  TTiming = record
    Found: Boolean;
    Calls, TotalNs, SelfNs, Exc: Int64;
  end;

  TBinary = record
    Caption: string;
    Exe:     string;
  end;

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function BinaryOf(Is64: Boolean): TBinary;
begin
  var Dir := 'Win32';
  if Is64 then
    Dir := 'Win64';
  Result.Exe := TargetDir + Dir + '\Debug\' + SAMPLE_NAME + '.exe';
  Result.Caption := SAMPLE_NAME + ' ' + Dir;
  Assert.IsTrue(FileExists(Result.Exe), 'fixture missing at ' + Result.Exe + ' -- run build_and_run.bat');
end;

function TimingSpec(const Name: string): TProfileSpec;
begin
  Result := Default(TProfileSpec);
  Result.Mode := PROFILE_SPEC_TIMING;
  Result.Name := Name;
end;

function OptionsOf(const Binary: TBinary; const Args: string): TLaunchOptions;
begin
  Result := Default(TLaunchOptions);
  Result.ExePath    := Binary.Exe;
  Result.MapPath    := ChangeFileExt(Binary.Exe, '.map');
  Result.RsmPath    := ChangeFileExt(Binary.Exe, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Args       := Args;
  Result.ExceptionFilters    := Default(TExceptionFilters);
  Result.ExceptionFiltersSet := True;
end;

procedure PumpUntilStopped(Session: TDebugSession);
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

procedure PumpFor(Session: TDebugSession; Milliseconds: Cardinal);
begin
  var Deadline := GetTickCount64 + Milliseconds;
  while (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

procedure PumpToTheEnd(Session: TDebugSession);
begin
  var Deadline := GetTickCount64 + RUN_TIMEOUT_MS;
  while (not Session.HasExited) and (GetTickCount64 < Deadline) do begin
    if Session.State = dsStopped then
      Session.ContinueExecution;
    Session.Pump;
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

// '' when the collection ended with the program, which ended with code 0.
function EndedWell(Session: TDebugSession; const Caption: string): string;
begin
  Result := '';
  if not Session.HasExited then
    Exit(Caption + ': the program did not end');
  var Status := Session.Profiler.Status;
  if not (Status.HasCollection and Status.IsTiming) then
    Exit(Caption + ': there is no timing collection');
  if Status.Collection.State <> TCollectionState.Ready then
    Exit(Format('%s: the collection is %d, not ready: %s', [Caption, Ord(Status.Collection.State),
      Status.Collection.Error]));
  if (not Status.Collection.HasExitCode) or (Status.Collection.ExitCode <> 0) then
    Result := Format('%s: the program ended with code %d (3: its own counts were wrong)', [Caption,
      Status.Collection.ExitCode]);
end;

function OpenStore(Session: TDebugSession; const Caption: string): TProfileStore;
begin
  var Info: TProfileSessionInfo;
  var Error: string;
  Result := Session.Profiler.OpenResults('', Info, Error);
  Assert.IsNotNull(Result, Caption + ': the results cannot be opened: ' + Error);
end;

// The timing_stat row of the routine whose full name ends with "." + Routine.
function TimingOf(Store: TProfileStore; const Routine: string): TTiming;
begin
  Result := Default(TTiming);
  var Query := Store.Database.Prepare('SELECT t.calls, t.total_ns, t.self_ns, t.exception_leaves FROM timing_stat t ' +
    'JOIN method m ON m.id = t.method_id WHERE m.full_name LIKE :suffix');
  try
    Query.BindText(':suffix', '%.' + Routine);
    if Query.Step then begin
      Result.Found   := True;
      Result.Calls   := Query.ColumnInt64(0);
      Result.TotalNs := Query.ColumnInt64(1);
      Result.SelfNs  := Query.ColumnInt64(2);
      Result.Exc     := Query.ColumnInt64(3);
    end;
  finally
    Query.Free;
  end;
end;

// Launches with a timing collection armed (the launch stops at the entry to
// load the runtime and goes on by itself), runs to the end, checks that both
// ended well, and gives the store (caller frees), or nil with the problem.
function RunTimed(const Binary: TBinary; const Args: string; out Problem: string): TProfileStore;
begin
  Result := nil;
  var Caption := Binary.Caption + ' ' + Args;
  var Options := OptionsOf(Binary, Args);
  Options.Profile := TimingSpec(Caption);
  var Session := TDebugSession.Create;
  try
    Assert.IsTrue(Session.Launch(Options), Caption + ': Launch returned False');
    PumpToTheEnd(Session);
    Problem := EndedWell(Session, Caption);
    if Problem = '' then
      Result := OpenStore(Session, Caption);
  finally
    EndSession(Session);
  end;
end;

{ TTimingProfilerTests }

procedure TTimingProfilerTests.Setup;
begin
  FProblems := '';
  FScratch := MakeTestScratchDir('Timing_');
  FSavedRoot := GetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE);
  SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(TPath.Combine(FScratch, 'sessions')));
end;

procedure TTimingProfilerTests.TearDown;
begin
  if FSavedRoot <> '' then
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(FSavedRoot))
  else
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, nil);
  DeleteTempDirWithRetry(FScratch);
end;

procedure TTimingProfilerTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + sLineBreak + '  ' + Problem;
end;

procedure TTimingProfilerTests.AssertNoProblems;
begin
  if FProblems <> '' then
    Assert.Fail('Problems:' + FProblems);
end;

procedure TTimingProfilerTests.CallCounts_EqualTheProgramsOwn_AndExceptionExitsAreCounted;

  procedure Expect(Store: TProfileStore; const Caption, Routine: string; Calls, Exc: Int64);
  begin
    var T := TimingOf(Store, Routine);
    Check(T.Found, Format('%s: %s was not timed', [Caption, Routine]));
    if not T.Found then
      Exit;
    Check(T.Calls = Calls, Format('%s: %s has %d calls, the program counted %d', [Caption, Routine, T.Calls, Calls]));
    Check(T.Exc = Exc, Format('%s: %s has %d exception leaves, expected %d', [Caption, Routine, T.Exc, Exc]));
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunTimed(Binary, '-calls', Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      var C := Binary.Caption;
      Expect(Store, C, 'Outer', OUTER_CALLS, 0);
      Expect(Store, C, 'Middle', OUTER_CALLS, 0);
      Expect(Store, C, 'NestedAdd', OUTER_CALLS * NESTED_IN_OUTER, 0);
      Expect(Store, C, 'Leaf', OUTER_CALLS * (LEAF_IN_OUTER + LEAF_IN_MIDDLE) + FINALLY_CALLS + FINALLY_CALLS div 2, 0);
      Expect(Store, C, 'Recurse', RECURSE_CALLS * (RECURSE_DEPTH + 1), 0);
      Expect(Store, C, 'WithFinally', FINALLY_CALLS, 0);
      Expect(Store, C, 'Catcher', CATCH_CALLS, 0);
      Expect(Store, C, 'PassThrough', CATCH_CALLS, CATCH_CALLS);
      Expect(Store, C, 'Raiser', CATCH_CALLS, CATCH_CALLS);
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.Recursion_TotalCountsEachActivationOnce;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunTimed(Binary, '-calls', Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      var T := TimingOf(Store, 'Recurse');
      var NodeSum := Store.Database.ScalarInt64('SELECT COALESCE(SUM(tt.total_ns), 0) FROM timing_tree tt JOIN ' +
        'method m ON m.id = tt.method_id WHERE m.full_name LIKE ''%.Recurse''');
      var Levels := Store.Database.ScalarInt64('SELECT COUNT(*) FROM timing_tree tt JOIN method m ON m.id = ' +
        'tt.method_id WHERE m.full_name LIKE ''%.Recurse''');
      Check(Levels = RECURSE_DEPTH + 1, Format('%s: %d call-tree nodes of Recurse, expected one per level (%d)',
        [Binary.Caption, Levels, RECURSE_DEPTH + 1]));
      Check((T.TotalNs > 0) and (T.TotalNs < NodeSum), Format('%s: Recurse total %d ns, its nodes sum %d ns: the ' +
        'total must count the outer activations only', [Binary.Caption, T.TotalNs, NodeSum]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.BusyRoutines_TotalAndSelf_StandAsTheirWork;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunTimed(Binary, Format('-busy %d', [BUSY_ROUNDS]), Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      var C := Binary.Caption;
      var One := TimingOf(Store, 'BusyOne');
      var Three := TimingOf(Store, 'BusyThree');
      var Parent := TimingOf(Store, 'BusyParent');
      Check(One.Found and Three.Found and Parent.Found, C + ': a busy routine was not timed');
      if not (One.Found and Three.Found and Parent.Found) then
        Continue;
      Check((One.Calls = BUSY_ROUNDS) and (Three.Calls = BUSY_ROUNDS) and (Parent.Calls = BUSY_ROUNDS),
        Format('%s: calls %d / %d / %d, expected %d each', [C, One.Calls, Three.Calls, Parent.Calls, BUSY_ROUNDS]));
      var Ratio := 0.0;
      if One.SelfNs > 0 then
        Ratio := Three.SelfNs / One.SelfNs;
      Check((Ratio >= RATIO_LOW) and (Ratio <= RATIO_HIGH), Format('%s: self time of BusyThree / BusyOne = %.2f, ' +
        'expected 3 within 30 %%', [C, Ratio]));
      Check(One.SelfNs >= One.TotalNs * 0.95, Format('%s: BusyOne calls nothing, yet its self (%d) is not its ' +
        'total (%d)', [C, One.SelfNs, One.TotalNs]));
      Check(Parent.TotalNs >= One.TotalNs + Three.TotalNs, Format('%s: BusyParent total %d < its callees'' %d + %d',
        [C, Parent.TotalNs, One.TotalNs, Three.TotalNs]));
      Check(Parent.SelfNs < Parent.TotalNs div 4, Format('%s: BusyParent self %d of total %d: its callees'' time ' +
        'is not taken out', [C, Parent.SelfNs, Parent.TotalNs]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.AThreadThatComesAndGoes_IsTimed_UnderARootOfItsOwn;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunTimed(Binary, '-thread', Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      var C := Binary.Caption;
      var Work := TimingOf(Store, 'ThreadWork');
      Check(Work.Found and (Work.Calls = THREAD_CALLS), Format('%s: ThreadWork %d calls, expected %d', [C, Work.Calls,
        THREAD_CALLS]));
      var Threads := Store.Database.ScalarInt64('SELECT COUNT(*) FROM thread');
      Check(Threads >= 2, Format('%s: %d thread(s) timed, expected the main one and the worker', [C, Threads]));
      var WorkThread := Store.Database.ScalarInt64('SELECT MIN(tt.thread_id) FROM timing_tree tt JOIN method m ON ' +
        'm.id = tt.method_id WHERE m.full_name LIKE ''%.ThreadWork''');
      var MainThread := Store.Database.ScalarInt64('SELECT MIN(tt.thread_id) FROM timing_tree tt JOIN method m ON ' +
        'm.id = tt.method_id WHERE m.full_name LIKE ''%.Outer''');
      Check((WorkThread <> 0) and (WorkThread <> MainThread), Format('%s: ThreadWork is under thread %d, Outer under ' +
        '%d: the worker has no root of its own', [C, WorkThread, MainThread]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.EvaluationOnAThreadStoppedInsideTheRuntime_RecordsNothing;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var C := Binary.Caption;
    var Options := OptionsOf(Binary, '-spin 3000');
    Options.Profile := TimingSpec(C);
    Options.StopAtEntry := True;
    var Session := TDebugSession.Create;
    try
      Assert.IsTrue(Session.Launch(Options), C + ': Launch returned False');
      PumpUntilStopped(Session);
      Check(Session.State = dsStopped, C + ': no entry stop');
      var Status := Session.Profiler.Status.Timing;
      Check(Status.RuntimeLoaded and (Status.TicksRoutine <> 0), C + ': the runtime is not loaded at the entry stop');
      if not (Status.RuntimeLoaded and (Status.TicksRoutine <> 0)) then
        Continue;
      // The runtime's load event was seen inside the call that loaded it: the
      // session takes the module at the next turns of its loop.
      PumpFor(Session, 300);
      var Bp := Session.SetAddressBreakpoint(Status.TicksRoutine, '', '', '');
      Check(Bp.Verified, Format('%s: the breakpoint at the runtime''s clock was refused: %s', [C, Bp.Message]));
      Session.ContinueExecution;
      PumpUntilStopped(Session);
      Check(Session.State = dsStopped, C + ': the breakpoint inside the runtime did not stop');
      if Session.State = dsStopped then begin
        var Value := Session.Evaluate('Twice(21)');
        Check(Value.Value.StartsWith('42'), Format('%s: Twice(21) evaluated inside the runtime gave "%s" (%s)', [C,
          Value.Value, Value.ErrorText]));
        Session.RemoveAddressBreakpoint(Bp.Id);
        var Reentries := Session.Profiler.Status.Timing.Reentries;
        Check(Reentries > 0, C + ': the evaluation''s calls were not dropped as re-entries');
      end;
      PumpToTheEnd(Session);
      Check(EndedWell(Session, C) = '', EndedWell(Session, C));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.DetachWithTheRuntimeLoaded_TheProgramEndsNormally;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var C := Binary.Caption;
    SI := Default(TStartupInfo);
    SI.cb := SizeOf(SI);
    var CmdLine := '"' + Binary.Exe + '" -spin 2500';
    UniqueString(CmdLine);
    Assert.IsTrue(CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, SI, PI), C + ': CreateProcess failed');
    CloseHandle(PI.hThread);
    try
      // Let the program reach its loop.
      Sleep(300);
      var Session := TDebugSession.Create;
      try
        var Opts := Default(TAttachOptions);
        Opts.ProgramPath := Binary.Exe;
        Opts.MapPath     := ChangeFileExt(Binary.Exe, '.map');
        Opts.RsmPath     := ChangeFileExt(Binary.Exe, '.rsm');
        Opts.SourceRoot  := TargetDir;
        Opts.ExceptionFilters    := Default(TExceptionFilters);
        Opts.ExceptionFiltersSet := True;
        Opts.StopAfterAttach := True;
        Opts.Profile := TimingSpec(C + ' attached');
        Opts.Profile.AcceptBreakpointBytesLeftBehind := True;
        Session.Attach(PI.dwProcessId, False, Opts);
        PumpUntilStopped(Session);
        Check(Session.State = dsStopped, C + ': no attach stop');
        var Status := Session.Profiler.Status;
        Check(Status.Timing.RuntimeLoaded, C + ': the runtime was not loaded at the attach stop: ' +
          Status.Collection.Error);
        Session.ContinueExecution;
        PumpFor(Session, 400);
        var Calls := Session.Profiler.Status.Timing.Enters;
        Check(Calls > 0, C + ': nothing was timed while attached');
        Session.Detach;
      finally
        Session.Free;
      end;
      var Waited := WaitForSingleObject(PI.hProcess, 15000);
      var ExitCode: DWORD := 0;
      GetExitCodeProcess(PI.hProcess, ExitCode);
      Check(Waited = WAIT_OBJECT_0, C + ': the detached program did not end');
      if Waited = WAIT_OBJECT_0 then
        Check(ExitCode = 0, Format('%s: the detached program ended with code %d ($%x)', [C, Integer(ExitCode),
          ExitCode]));
    finally
      if WaitForSingleObject(PI.hProcess, 0) <> WAIT_OBJECT_0 then begin
        TerminateProcess(PI.hProcess, 9);
        WaitForSingleObject(PI.hProcess, 5000);
      end;
      CloseHandle(PI.hProcess);
    end;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TTimingProfilerTests);

end.
