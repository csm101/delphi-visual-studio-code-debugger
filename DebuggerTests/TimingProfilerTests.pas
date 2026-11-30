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

    // Increment 15, level "line", x64, -lines with SpinWork out of the scope:
    // every named line's passes equal the program's own counts (the line after
    // the raising call none; the routine's begin and end each once a call);
    // the raising line and the call it was left from have time; the line that
    // recurses has a total within its routine's outermost total.
    [Test] procedure LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion;
    // The same run: the self of the line with three units of work stands 1 to
    // 3 against the line with one, within 30 %; every line's total is at least
    // its self; the line that calls a timed busy routine has a total over five
    // times its self.
    [Test] procedure LineLevel_SelfAndTotal_StandAsTheirWork;
    // A 32-bit program: level "line" is refused at the launch, with the
    // reason; routine level on the same program is not.
    [Test] procedure LineLevel_On32Bit_IsRefusedWithItsReason;
    // -lines at routine level: x64 times CallsAtOnce (a routine without a
    // frame that calls at once, entered through its call) and the anonymous
    // method's body (known from .pdata only), each with the program's count.
    // Control: x86, which has neither, leaves CallsAtOnce untimed.
    [Test] procedure FramelessRoutineThatCallsAtOnce_AndAnAnonymousMethod_AreTimed;
    // x64, -spin: stopped at the runtime's clock, the thread's machine
    // counter is inside the runtime, and its call stack is the program's:
    // TimingSample's frames, none in the runtime. Control: the counter alone
    // names the runtime.
    [Test] procedure AStopInsideTheRuntime_ShowsTheProgramsFrames;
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
  // -lines (TimingSample.dpr).
  LINE_ROUNDS = 100;
  LINE_LOOP = 7;
  LINE_CATCH_CALLS = 15;
  LINE_RECURSE_CALLS = 4;
  LINE_RECURSE_DEPTH = 6;
  CALLS_AT_ONCE = 12;
  ANON_CALLS = 9;

type
  TTiming = record
    Found: Boolean;
    Calls, TotalNs, SelfNs, Exc: Int64;
  end;

  TLineTiming = record
    Found: Boolean;
    Hits, SelfNs, TotalNs: Int64;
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

// The line of TimingSample.dpr that carries `// LINE:<Name>`; 0 when none.
function MarkerLine(const Name: string): Integer;
begin
  var Source := TStringList.Create;
  try
    Source.LoadFromFile(TargetDir + SAMPLE_NAME + '.dpr');
    for var I := 0 to Source.Count - 1 do
      if Source[I].TrimRight.EndsWith('// LINE:' + Name) then
        Exit(I + 1);
  finally
    Source.Free;
  end;
  Result := 0;
end;

// The line_stat figures of a line of TimingSample.dpr, every routine together.
function LineOf(Store: TProfileStore; Line: Integer): TLineTiming;
begin
  Result := Default(TLineTiming);
  var Query := Store.Database.Prepare('SELECT COUNT(*), COALESCE(SUM(ls.hits), 0), COALESCE(SUM(ls.self_ns), 0), ' +
    'COALESCE(SUM(ls.total_ns), 0) FROM line_stat ls JOIN source_file f ON f.id = ls.source_file_id WHERE ' +
    'f.name LIKE :file AND ls.line = :line');
  try
    Query.BindText(':file', SAMPLE_NAME + '.dpr');
    Query.BindInt64(':line', Line);
    if Query.Step then begin
      Result.Found   := Query.ColumnInt64(0) > 0;
      Result.Hits    := Query.ColumnInt64(1);
      Result.SelfNs  := Query.ColumnInt64(2);
      Result.TotalNs := Query.ColumnInt64(3);
    end;
  finally
    Query.Free;
  end;
end;

// Launches with a timing collection armed (the launch stops at the entry to
// load the runtime and goes on by itself), runs to the end, checks that both
// ended well, and gives the store (caller frees), or nil with the problem.
// Level and Exclude go into the collection.
function RunTimed(const Binary: TBinary; const Args: string; out Problem: string; const Level: string = '';
  const Exclude: TArray<string> = nil): TProfileStore;
begin
  Result := nil;
  var Caption := Binary.Caption + ' ' + Args;
  var Options := OptionsOf(Binary, Args);
  Options.Profile := TimingSpec(Caption);
  Options.Profile.Level := Level;
  Options.Profile.Exclude := Exclude;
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

// -lines at level "line" on the 64-bit fixture, SpinWork out of the scope.
function RunLineLevel(out Problem: string): TProfileStore;
begin
  Result := RunTimed(BinaryOf(True), Format('-lines %d', [LINE_ROUNDS]), Problem, PROFILE_LEVEL_LINE,
    ['routine:SpinWork']);
end;

procedure TTimingProfilerTests.LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion;
const
  C = 'TimingSample Win64 -lines';

  procedure ExpectHits(Store: TProfileStore; const Name: string; Line: Integer; Hits: Int64);
  begin
    var Figures := LineOf(Store, Line);
    Check(Line > 0, Format('%s: no line marked %s', [C, Name]));
    Check(Figures.Hits = Hits, Format('%s: line %d (%s) has %d hits, the program counted %d', [C, Line, Name,
      Figures.Hits, Hits]));
  end;

begin
  var Problem: string;
  var Store := RunLineLevel(Problem);
  try
    Check(Problem = '', Problem);
    if Store = nil then begin
      AssertNoProblems;
      Exit;
    end;
    ExpectHits(Store, 'LW_COUNT', MarkerLine('LW_COUNT'), LINE_ROUNDS);
    ExpectHits(Store, 'LW_ONE', MarkerLine('LW_ONE'), LINE_ROUNDS);
    ExpectHits(Store, 'LW_THREE', MarkerLine('LW_THREE'), LINE_ROUNDS);
    ExpectHits(Store, 'LW_LOOP_BODY', MarkerLine('LW_LOOP_BODY'), LINE_ROUNDS * LINE_LOOP);
    ExpectHits(Store, 'LW_CALL', MarkerLine('LW_CALL'), LINE_ROUNDS);
    // LineWork's begin (opened by the entry) and end (passed at the exit).
    ExpectHits(Store, 'begin of LineWork', MarkerLine('LW_COUNT') - 1, LINE_ROUNDS);
    ExpectHits(Store, 'end of LineWork', MarkerLine('LW_CALL') + 1, LINE_ROUNDS);
    ExpectHits(Store, 'LR_COUNT', MarkerLine('LR_COUNT'), LINE_CATCH_CALLS);
    ExpectHits(Store, 'LR_RAISE', MarkerLine('LR_RAISE'), LINE_CATCH_CALLS);
    ExpectHits(Store, 'LC_CALL', MarkerLine('LC_CALL'), LINE_CATCH_CALLS);
    ExpectHits(Store, 'LC_AFTER', MarkerLine('LC_AFTER'), 0);
    ExpectHits(Store, 'LC_HANDLER', MarkerLine('LC_HANDLER'), LINE_CATCH_CALLS);
    ExpectHits(Store, 'LR_SELF', MarkerLine('LR_SELF'), LINE_RECURSE_CALLS * LINE_RECURSE_DEPTH);
    ExpectHits(Store, 'ANON_BODY', MarkerLine('ANON_BODY'), ANON_CALLS);
    // The line an exception left is closed when the handler's line runs; the
    // call it was left from holds it.
    var Raised := LineOf(Store, MarkerLine('LR_RAISE'));
    var Call := LineOf(Store, MarkerLine('LC_CALL'));
    Check(Raised.TotalNs > 0, Format('%s: the raising line has no time (%d ns)', [C, Raised.TotalNs]));
    Check(Call.TotalNs >= Raised.TotalNs, Format('%s: the line the exception left from has %d ns, less than the ' +
      'raising line''s %d', [C, Call.TotalNs, Raised.TotalNs]));
    // The recursing line: its outermost activations only.
    var Recursing := LineOf(Store, MarkerLine('LR_SELF'));
    var Routine := TimingOf(Store, 'LineRecurse');
    Check(Routine.Found and (Recursing.TotalNs <= Routine.TotalNs) and (Recursing.TotalNs * 2 >= Routine.TotalNs),
      Format('%s: the recursing line''s total %d ns is not within its routine''s outermost total %d ns (and over ' +
      'half of it)', [C, Recursing.TotalNs, Routine.TotalNs]));
  finally
    Store.Free;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.LineLevel_SelfAndTotal_StandAsTheirWork;
const
  C = 'TimingSample Win64 -lines';
begin
  var Problem: string;
  var Store := RunLineLevel(Problem);
  try
    Check(Problem = '', Problem);
    if Store = nil then begin
      AssertNoProblems;
      Exit;
    end;
    var One := LineOf(Store, MarkerLine('LW_ONE'));
    var Three := LineOf(Store, MarkerLine('LW_THREE'));
    var Ratio := 0.0;
    if One.SelfNs > 0 then
      Ratio := Three.SelfNs / One.SelfNs;
    Check((Ratio >= RATIO_LOW) and (Ratio <= RATIO_HIGH), Format('%s: self of the three-unit line / the one-unit ' +
      'line = %.2f (%d / %d ns), expected 3 within 30 %%', [C, Ratio, Three.SelfNs, One.SelfNs]));
    var Below := Store.Database.ScalarInt64('SELECT COUNT(*) FROM line_stat WHERE total_ns < self_ns');
    Check(Below = 0, Format('%s: %d line(s) with a total below their self', [C, Below]));
    var Call := LineOf(Store, MarkerLine('LW_CALL'));
    Check(Call.TotalNs > 5 * Call.SelfNs, Format('%s: the line that calls a timed busy routine has total %d ns, ' +
      'self %d ns: the callee is not left out of its self', [C, Call.TotalNs, Call.SelfNs]));
    var Callee := TimingOf(Store, 'LineCallee');
    Check(Callee.Found and (Call.TotalNs >= Callee.TotalNs), Format('%s: the calling line''s total %d ns does not ' +
      'hold its callee''s %d ns', [C, Call.TotalNs, Callee.TotalNs]));
  finally
    Store.Free;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.LineLevel_On32Bit_IsRefusedWithItsReason;
begin
  var Binary := BinaryOf(False);
  var Options := OptionsOf(Binary, '-spin 100');
  Options.Profile := TimingSpec(Binary.Caption + ' line');
  Options.Profile.Level := PROFILE_LEVEL_LINE;
  var Refusal := '';
  var Session := TDebugSession.Create;
  try
    try
      Session.Launch(Options);
    except
      on E: Exception do
        Refusal := E.Message;
    end;
  finally
    EndSession(Session);
  end;
  Check(Refusal.Contains('64-bit') and Refusal.Contains('32-bit'), 'a line-level collection on a 32-bit program: ' +
    'refused with "' + Refusal + '", expected the reason');
  // Routine level on the same program: timed to its end. (Run to the end, not
  // terminated at once: a process ended before its first event leaves its
  // events to the next session on this thread.)
  var Problem: string;
  var Store := RunTimed(Binary, '-spin 100', Problem, PROFILE_LEVEL_ROUTINE);
  try
    Check(Problem = '', 'the same program at routine level: ' + Problem);
  finally
    Store.Free;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.FramelessRoutineThatCallsAtOnce_AndAnAnonymousMethod_AreTimed;
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunTimed(Binary, '-lines 5', Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      var C := Binary.Caption;
      var AtOnce := TimingOf(Store, 'CallsAtOnce');
      var Anonymous := Default(TTiming);
      var Query := Store.Database.Prepare('SELECT t.calls FROM timing_stat t JOIN method m ON m.id = t.method_id ' +
        'WHERE m.full_name LIKE ''%anonymous method at line%''');
      try
        if Query.Step then begin
          Anonymous.Found := True;
          Anonymous.Calls := Query.ColumnInt64(0);
        end;
      finally
        Query.Free;
      end;
      if not Is64 then begin
        // The control: x86 enters no routine through a call.
        Check(not AtOnce.Found, C + ': CallsAtOnce is timed on x86, which has no entry on a call');
        Continue;
      end;
      var Timed := '';
      var Listing := Store.Database.Prepare('SELECT m.full_name, t.calls FROM timing_stat t JOIN method m ON m.id = ' +
        't.method_id ORDER BY m.full_name');
      try
        while Listing.Step do
          Timed := Timed + Format(' %s=%d', [Listing.ColumnText(0), Listing.ColumnInt64(1)]);
      finally
        Listing.Free;
      end;
      Check(AtOnce.Found and (AtOnce.Calls = CALLS_AT_ONCE), Format('%s: CallsAtOnce %d calls, expected %d; timed:%s',
        [C, AtOnce.Calls, CALLS_AT_ONCE, Timed]));
      Check(Anonymous.Found and (Anonymous.Calls = ANON_CALLS), Format('%s: the anonymous method %d calls, expected ' +
        '%d', [C, Anonymous.Calls, ANON_CALLS]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.AStopInsideTheRuntime_ShowsTheProgramsFrames;
const
  C = 'TimingSample Win64 -spin';
begin
  var Binary := BinaryOf(True);
  var Options := OptionsOf(Binary, '-spin 3000');
  Options.Profile := TimingSpec(C);
  Options.StopAtEntry := True;
  var Session := TDebugSession.Create;
  try
    Assert.IsTrue(Session.Launch(Options), C + ': Launch returned False');
    PumpUntilStopped(Session);
    var Status := Session.Profiler.Status.Timing;
    Check(Status.RuntimeLoaded and (Status.TicksRoutine <> 0), C + ': the runtime is not loaded at the entry stop');
    if not (Status.RuntimeLoaded and (Status.TicksRoutine <> 0)) then begin
      AssertNoProblems;
      Exit;
    end;
    PumpFor(Session, 300);
    var Bp := Session.SetAddressBreakpoint(Status.TicksRoutine, '', '', '');
    Session.ContinueExecution;
    PumpUntilStopped(Session);
    Check(Session.State = dsStopped, C + ': the breakpoint inside the runtime did not stop');
    if Session.State = dsStopped then begin
      // The control: the machine stands inside the runtime.
      var Rip: UInt64 := 0;
      for var Reg in Session.GetRegisters do
        if SameText(Reg.Name, 'rip') then
          Rip := Reg.Value;
      Check(Rip = Status.TicksRoutine, Format('%s: the thread is at $%x, not at the runtime''s clock $%x', [C, Rip,
        Status.TicksRoutine]));
      // The first event after the entry stop is the program's own entry: the
      // main block's entry site. Frame 0 is that site, in the program.
      var Frames := Session.GetCallStack;
      var Shown := '';
      var InRuntime := 0;
      for var Frame in Frames do begin
        Shown := Shown + Format(' [%s %s $%x]', [Frame.ModuleName, Frame.FunctionName, Frame.IP]);
        if SameText(Frame.ModuleName, 'DelphiProfRt64.dll') or ((Frame.IP >= Status.RuntimeBase) and
           (Frame.IP < Status.RuntimeBase + $100000)) then
          Inc(InRuntime);
      end;
      Check((Length(Frames) > 0) and (InRuntime = 0), Format('%s: the call stack of a thread stopped inside the ' +
        'runtime is not the program''s:%s', [C, Shown]));
      if Length(Frames) > 0 then
        Check(SameText(Frames[0].ModuleName, 'timingsample.exe') and (Frames[0].FunctionName <> '') and
          (Frames[0].SourceLine > 0), Format('%s: frame 0 is not a line of the program (%s)', [C, Shown]));
      // A later event: Twice's, reached from RunSpin. Its frames name both.
      Session.ContinueExecution;
      PumpUntilStopped(Session);
      var Names := '';
      for var Round := 1 to 60 do begin
        if Session.State <> dsStopped then
          Break;
        Names := '';
        for var Frame in Session.GetCallStack do
          if not SameText(Frame.ModuleName, 'DelphiProfRt64.dll') then
            Names := Names + ' ' + Frame.FunctionName
          else
            Names := Names + ' <runtime>';
        if Names.Contains('Twice') then
          Break;
        Session.ContinueExecution;
        PumpUntilStopped(Session);
      end;
      Check(Names.Contains('Twice') and Names.Contains('RunSpin') and not Names.Contains('<runtime>'), Format('%s: ' +
        'no stop inside the runtime showed Twice under RunSpin:%s', [C, Names]));
      Session.RemoveAddressBreakpoint(Bp.Id);
    end;
    PumpToTheEnd(Session);
    Check(EndedWell(Session, C) = '', EndedWell(Session, C));
  finally
    EndSession(Session);
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TTimingProfilerTests);

end.
