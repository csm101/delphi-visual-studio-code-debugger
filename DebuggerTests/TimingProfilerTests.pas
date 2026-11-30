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

    // Increment 15 (x64) and the Win32 remainder (x86), level "line", -lines
    // with SpinWork out of the scope: every named line's passes equal the
    // program's own counts (the line after the raising call none; the
    // routine's begin and end each once a call -- on x86 the end passed by the
    // return thunk); the raising line and the call it was left from have
    // time; the line that recurses has a total within its routine's outermost
    // total; the program's own checks (exit code 0) show that the exceptions
    // reached their handlers through the timed frames.
    [Test] procedure LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion;
    // The same runs: the self of the line with three units of work stands 1 to
    // 3 against the line with one, within 30 %; every line's total is at least
    // its self; the line that calls a timed busy routine has a total over five
    // times its self.
    [Test] procedure LineLevel_SelfAndTotal_StandAsTheirWork;
    // -lines at routine level, both bitnesses: CallsAtOnce (a routine without
    // a frame that calls at once, entered through its call; on x86 timed
    // through the thunk as well) has the program's count. x64 times the
    // anonymous method's body (known from .pdata only); x86 leaves it untimed
    // (only a MAP names its entry: the control that MAP-only entries take no
    // multi-byte patch).
    [Test] procedure FramelessRoutineThatCallsAtOnce_AndAnAnonymousMethod_AreTimed;
    // x64, -spin: stopped at the runtime's clock, the thread's machine
    // counter is inside the runtime, and its call stack is the program's:
    // TimingSample's frames, none in the runtime. Control: the counter alone
    // names the runtime.
    [Test] procedure AStopInsideTheRuntime_ShowsTheProgramsFrames;

    // The Win32 remainder. x86, -calls, stopped in Leaf called from Outer,
    // whose return address the runtime replaced with its thunk: the call stack
    // is the program's, frame for frame (function and line) the same as the
    // same stop without a collection, with no frame in the runtime. Controls:
    // the thread's stack does hold the thunk; the walk without its rule
    // (swrReturnThunk) is not the program's chain.
    [Test] procedure X86_ACallStackThroughTheThunk_IsTheProgramsChain;
    // x86, -calls: a step out of Outer, and a step over its last line, land
    // where they land without a collection: in RunCalls, with the machine's
    // counter in the program. Controls: the step out without the walk's rule,
    // and the step over judged inside the runtime, do not.
    [Test] procedure X86_StepsOutOfARoutineTimedThroughTheThunk_LandInItsCaller;
    // x86, -calls, the same stop in Leaf: a sampler's walk of the thread (its
    // own table, the engine's mapper) has the program's frames of the engine's
    // walk and never the thunk. Control: its table without the rule has the
    // thunk or loses the program's frames.
    [Test] procedure X86_TheSamplersWalkThroughTheThunk_IsTheProgramsFrames;
    // x86, -thunkspin: a timing collection replaces ThunkSpin's return address
    // and ends while ThunkSpin still spins; a sampling collection that follows
    // samples ThunkSpin under the program's main block, with no frame in the
    // runtime. Control: the sampler without the mapper (SamplingSeamsForTests.
    // NoReturnMapper) does not.
    [Test] procedure X86_SamplingAfterATimingCollection_WalksThroughTheThunk;
    // x86, -thunkspin: stopped at the runtime's clock -- in an entry event and
    // in the return thunk -- and at the thunk's first instruction, the call
    // stack is the program's: ThunkTwice under ThunkSpin, or ThunkSpin itself,
    // no frame in the runtime. Control: the machine's counter is in the runtime.
    [Test] procedure X86_AStopInsideTheRuntime_ShowsTheProgramsFrames;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, System.Math,
  DebugSession, DebugSessionTypes, DebugTarget, ProfilerHost, ProfileStore, ProfileSessions, CoverageCollector,
  TimingProfiler, TestTempDirs, SampleWalk, SamplingProfiler, WinDebuggerX86;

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

// -lines at level "line", SpinWork out of the scope.
function RunLineLevel(Is64: Boolean; out Problem: string): TProfileStore;
begin
  Result := RunTimed(BinaryOf(Is64), Format('-lines %d', [LINE_ROUNDS]), Problem, PROFILE_LEVEL_LINE,
    ['routine:SpinWork']);
end;

procedure TTimingProfilerTests.LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion;
var
  C: string;

  procedure ExpectHits(Store: TProfileStore; const Name: string; Line: Integer; Hits: Int64);
  begin
    var Figures := LineOf(Store, Line);
    Check(Line > 0, Format('%s: no line marked %s', [C, Name]));
    Check(Figures.Hits = Hits, Format('%s: line %d (%s) has %d hits, the program counted %d', [C, Line, Name,
      Figures.Hits, Hits]));
  end;

begin
  for var Is64 in [False, True] do begin
    C := BinaryOf(Is64).Caption + ' -lines';
    var Problem: string;
    var Store := RunLineLevel(Is64, Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
      ExpectHits(Store, 'LW_COUNT', MarkerLine('LW_COUNT'), LINE_ROUNDS);
      ExpectHits(Store, 'LW_ONE', MarkerLine('LW_ONE'), LINE_ROUNDS);
      ExpectHits(Store, 'LW_THREE', MarkerLine('LW_THREE'), LINE_ROUNDS);
      ExpectHits(Store, 'LW_LOOP_BODY', MarkerLine('LW_LOOP_BODY'), LINE_ROUNDS * LINE_LOOP);
      ExpectHits(Store, 'LW_CALL', MarkerLine('LW_CALL'), LINE_ROUNDS);
      // LineWork's begin (opened by the entry) and end (passed at the exit; on
      // x86, where its exit takes no site, by the return thunk).
      ExpectHits(Store, 'begin of LineWork', MarkerLine('LW_COUNT') - 1, LINE_ROUNDS);
      ExpectHits(Store, 'end of LineWork', MarkerLine('LW_CALL') + 1, LINE_ROUNDS);
      ExpectHits(Store, 'LR_COUNT', MarkerLine('LR_COUNT'), LINE_CATCH_CALLS);
      ExpectHits(Store, 'LR_RAISE', MarkerLine('LR_RAISE'), LINE_CATCH_CALLS);
      ExpectHits(Store, 'LC_CALL', MarkerLine('LC_CALL'), LINE_CATCH_CALLS);
      ExpectHits(Store, 'LC_AFTER', MarkerLine('LC_AFTER'), 0);
      ExpectHits(Store, 'LC_HANDLER', MarkerLine('LC_HANDLER'), LINE_CATCH_CALLS);
      ExpectHits(Store, 'LR_SELF', MarkerLine('LR_SELF'), LINE_RECURSE_CALLS * LINE_RECURSE_DEPTH);
      // x86: the anonymous method's body is not timed (a MAP-only entry).
      if Is64 then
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
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.LineLevel_SelfAndTotal_StandAsTheirWork;
begin
  for var Is64 in [False, True] do begin
    var C := BinaryOf(Is64).Caption + ' -lines';
    var Problem: string;
    var Store := RunLineLevel(Is64, Problem);
    try
      Check(Problem = '', Problem);
      if Store = nil then
        Continue;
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
      if not Is64 then begin
        // Only a MAP names an x86 body's entry: no multi-byte patch goes there.
        Check(not Anonymous.Found, C + ': the anonymous method is timed on x86, whose entry only a MAP names');
        Continue;
      end;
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

{ The Win32 remainder: the return thunk in call stacks, steps and samples; a
  stop inside the x86 runtime. }

const
  RUNTIME_DLL_32 = 'DelphiProfRt32.dll';
  // Where a step landed when it did not land.
  NO_STOP = '(no stop)';

// Launches the 32-bit fixture with a breakpoint on a marked line, with a timing
// collection armed or not, and runs to the breakpoint's first stop. Rules: the
// x86 stop-time walk's rules, set before the stop.
function StopAtMarker(const Args, Marker: string; Timed: Boolean; Rules: TSampleWalkRules;
  JudgeStepsInRuntime: Boolean = False): TDebugSession;
begin
  var Binary := BinaryOf(False);
  var Options := OptionsOf(Binary, Args);
  if Timed then
    Options.Profile := TimingSpec(Binary.Caption + ' ' + Args);
  Result := TDebugSession.Create;
  Assert.IsTrue(Result.Launch(Options), Binary.Caption + ': Launch returned False');
  var Engine := (Result.Debugger as TObject) as TWin32Debugger;
  Engine.StopWalkRules := Rules;
  Engine.StepJudgedInTimingRuntime := JudgeStepsInRuntime;
  var Spec := Default(TBpLineSpec);
  Spec.Line := MarkerLine(Marker);
  Result.SetBreakpoints(SAMPLE_NAME + '.dpr', [Spec]);
  PumpUntilStopped(Result);
end;

// Whether an address lies in the runtime module of the session.
function InRuntimeModule(Session: TDebugSession; VA: UInt64): Boolean;
begin
  for var Module in Session.GetModules do
    if SameText(Module.Name, RUNTIME_DLL_32) and (VA >= Module.Base) and (VA < Module.Base + Module.Size) then
      Exit(True);
  Result := False;
end;

// The program's frames of the stopped thread, top first, as function:line;
// a frame in the runtime as <runtime>.
function ProgramChain(Session: TDebugSession): string;
begin
  Result := '';
  for var Frame in Session.GetCallStack do begin
    if SameText(Frame.ModuleName, RUNTIME_DLL_32) or InRuntimeModule(Session, Frame.IP) then
      Result := Result + ' <runtime>'
    else if SameText(Frame.ModuleName, SAMPLE_NAME + '.exe') then begin
      // The routine's own name: no unit, no arguments.
      var Name := Frame.FunctionName;
      var Paren := Name.IndexOf('(');
      if Paren >= 0 then
        Name := Name.Substring(0, Paren);
      Name := Name.Trim;
      var Dot := Name.LastIndexOf('.');
      if Dot >= 0 then
        Name := Name.Substring(Dot + 1);
      Result := Result + Format(' %s:%d', [Name, Frame.SourceLine]);
    end;
  end;
  Result := Result.Trim;
end;

// Whether the stopped thread's stack, from its stack pointer up, holds Value.
function StackHolds(Session: TDebugSession; Value: UInt64): Boolean;
const
  SCANNED = 16384;
begin
  Result := False;
  if Value = 0 then
    Exit;
  var Regs := Session.Debugger.GetRegisters;
  var Bytes: TBytes;
  var FailedAt: UInt64;
  var Got := ReadMemoryPrefix(Session.Debugger, Regs.StackPtr, SCANNED, Bytes, FailedAt);
  var At := 0;
  while At + 4 <= Got do begin
    if PCardinal(@Bytes[At])^ = Cardinal(Value) then
      Exit(True);
    Inc(At, 4);
  end;
end;

// Where the stopped thread stands, as function:line, with the machine's
// counter named when it lies in the runtime.
function Landing(Session: TDebugSession): string;
begin
  if Session.State <> dsStopped then
    Exit(NO_STOP);
  var FunctionName, SourceFile: string;
  var Line := 0;
  Session.GetCurrentLocation(FunctionName, SourceFile, Line);
  Result := Format('%s:%d', [FunctionName, Line]);
  if InRuntimeModule(Session, Session.Debugger.GetRegisters.Pc) then
    Result := Result + ' (the machine in the runtime)';
end;

const
  ALL_WALK_RULES = [Low(TSampleWalkRule)..High(TSampleWalkRule)];

procedure TTimingProfilerTests.X86_ACallStackThroughTheThunk_IsTheProgramsChain;
const
  C = 'TimingSample Win32 -calls, stopped in Leaf';
begin
  var Plain := StopAtMarker('-calls', 'LEAF_INC', False, ALL_WALK_RULES);
  var Expected := '';
  try
    Check(Plain.State = dsStopped, C + ' without a collection: no stop');
    Expected := ProgramChain(Plain);
  finally
    EndSession(Plain);
  end;
  Check(Expected.Contains('Outer') and Expected.Contains('RunCalls'), C + ' without a collection: the chain is ' +
    Expected);
  for var WithRule in [True, False] do begin
    var Rules: TSampleWalkRules := ALL_WALK_RULES;
    if not WithRule then
      Rules := ALL_WALK_RULES - [swrReturnThunk];
    var Session := StopAtMarker('-calls', 'LEAF_INC', True, Rules);
    try
      Check(Session.State = dsStopped, C + ': no stop');
      if Session.State <> dsStopped then
        Continue;
      var Thunk := Session.Profiler.Status.Timing.ReturnThunk;
      var Chain := ProgramChain(Session);
      if not WithRule then begin
        Check(Chain <> Expected, C + ': negative control: without its rule the walk is still the program''s: ' + Chain);
        Continue;
      end;
      Check(StackHolds(Session, Thunk), Format('%s: control: the stack holds no thunk ($%x): nothing was replaced',
        [C, Thunk]));
      Check(Chain = Expected, Format('%s: the call stack is "%s", without a collection "%s"', [C, Chain, Expected]));
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.X86_StepsOutOfARoutineTimedThroughTheThunk_LandInItsCaller;
const
  C = 'TimingSample Win32 -calls';

  // Where a step out of Outer (Over: a step over its last line) lands.
  function StepFrom(Timed, Over: Boolean; Rules: TSampleWalkRules; JudgeInRuntime: Boolean): string;
  begin
    var Marker := 'OUTER_INC';
    if Over then
      Marker := 'OUTER_END';
    var Session := StopAtMarker('-calls', Marker, Timed, Rules, JudgeInRuntime);
    try
      if Session.State <> dsStopped then
        Exit('no stop at ' + Marker);
      Session.SetBreakpoints(SAMPLE_NAME + '.dpr', nil);
      if Over then
        Session.StepOver
      else
        Session.StepOut;
      PumpUntilStopped(Session);
      Result := Landing(Session);
    finally
      EndSession(Session);
    end;
  end;

begin
  for var Over in [False, True] do begin
    var What := 'a step out of Outer';
    if Over then
      What := 'a step over Outer''s last line';
    var Expected := StepFrom(False, Over, ALL_WALK_RULES, False);
    Check(Expected.StartsWith('RunCalls:'), Format('%s: %s without a collection lands at %s', [C, What, Expected]));
    var Timed := StepFrom(True, Over, ALL_WALK_RULES, False);
    Check(Timed = Expected, Format('%s: %s lands at %s, without a collection at %s', [C, What, Timed, Expected]));
    // The controls: the step out without the walk's rule, the step over judged
    // inside the runtime.
    var Control: string;
    if Over then
      Control := StepFrom(True, Over, ALL_WALK_RULES, True)
    else
      Control := StepFrom(True, Over, ALL_WALK_RULES - [swrReturnThunk], False);
    Check(Control <> Expected, Format('%s: negative control: %s still lands at %s', [C, What, Control]));
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.X86_TheSamplersWalkThroughTheThunk_IsTheProgramsFrames;
const
  C = 'TimingSample Win32 -calls, stopped in Leaf, sampled';
  MAX_FRAMES = 64;
begin
  var Session := StopAtMarker('-calls', 'LEAF_INC', True, ALL_WALK_RULES);
  try
    Check(Session.State = dsStopped, C + ': no stop');
    if Session.State <> dsStopped then begin
      AssertNoProblems;
      Exit;
    end;
    var Target: IStackSampleTarget;
    Assert.IsTrue(Supports(Session.Debugger, IStackSampleTarget, Target), 'the engine has no IStackSampleTarget');
    var Tid := Session.GetStoppedThreadId;
    var Handle: THandle := 0;
    for var Thread in Target.SampleThreads do
      if Thread.ThreadId = Tid then
        Handle := Thread.Handle;
    Assert.IsTrue(Handle <> 0, 'the stopped thread has no handle');
    var Modules := Target.SampleModules;
    var MainBase := Modules[0].Base;
    var MainSize := Modules[0].Size;
    var InProgram :=
      function(VA: UInt64): Boolean
      begin
        Result := (VA >= MainBase) and (VA < MainBase + MainSize);
      end;
    // The engine's walk: the program's frames of the stop.
    var Origins: TArray<string>;
    var Expected := '';
    for var VA in Target.ReferenceWalk(Handle, MAX_FRAMES, Origins) do
      if InProgram(VA) then
        Expected := Expected + Format(' $%x', [VA]);
    var Mapper: TSampleReturnMapper;
    var Thunk := Target.SampleReturnThunk(Mapper);
    Check((Thunk <> 0) and Assigned(Mapper), C + ': the engine offers no return thunk and mapper');
    for var WithRule in [True, False] do begin
      var Table := TSampleModuleTable.Create(False,
        function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
        begin
          Result := Target.ReadProgramBytes(VA, Buf, Size);
        end);
      var Sampler := TStackSampler.Create(Target.SampleProcessHandle, False, Table, SAMPLE_DEFAULT_STACK_COPY);
      try
        if not WithRule then
          Table.Rules := ALL_WALK_RULES - [swrReturnThunk];
        Table.SyncModules(Modules);
        Table.ReturnThunk := Thunk;
        Table.ReturnMapper := Mapper;
        var Frames: array[0..MAX_FRAMES - 1] of UInt64;
        var Shot: TSampleShot;
        Check(Sampler.Sample(Sampler.DescribeThread(Tid, Handle), @Frames[0], MAX_FRAMES, Shot), C +
          ': the sample was not taken');
        var Sampled := '';
        var HasThunk := False;
        for var I := 0 to Shot.Walk.Count - 1 do begin
          HasThunk := HasThunk or (Frames[I] = Thunk);
          if InProgram(Frames[I]) then
            Sampled := Sampled + Format(' $%x', [Frames[I]]);
        end;
        if WithRule then begin
          Check((Sampled = Expected) and not HasThunk, Format('%s: the sampler''s program frames%s, the engine''s%s; ' +
            'the thunk among them: %s', [C, Sampled, Expected, BoolToStr(HasThunk, True)]));
          Check(Table.Stats.ThunksMapped > 0, C + ': the sampler''s walk mapped no thunk');
        end else
          Check(HasThunk or (Sampled <> Expected), C + ': negative control: without its rule the sampler''s walk is ' +
            'still the program''s:' + Sampled);
      finally
        Sampler.Free;
        Table.Free;
      end;
    end;
  finally
    EndSession(Session);
  end;
  AssertNoProblems;
end;

procedure TTimingProfilerTests.X86_SamplingAfterATimingCollection_WalksThroughTheThunk;
const
  C = 'TimingSample Win32 -thunkspin, sampled after timing';

  // ThunkSpin's samples and those of the runtime module, and whether every
  // node of ThunkSpin hangs under a node of the program's main block.
  function Sampled(WithMapper: Boolean; out ThunkSpin, InRuntime: Int64; out UnderMain: Boolean): string;
  begin
    Result := '';
    ThunkSpin := 0;
    InRuntime := 0;
    UnderMain := False;
    SamplingSeamsForTests.NoReturnMapper := not WithMapper;
    var Binary := BinaryOf(False);
    var Options := OptionsOf(Binary, '-thunkspin 8000');
    Options.Profile := TimingSpec(C);
    var Session := TDebugSession.Create;
    try
      Assert.IsTrue(Session.Launch(Options), C + ': Launch returned False');
      // ThunkSpin entered while the timing collection runs: its return address
      // replaced. The collection ends; ThunkSpin spins on.
      PumpFor(Session, 700);
      var Error: string;
      if not Session.StopProfile(Error) then
        Exit('the timing collection did not stop: ' + Error);
      var Spec := Default(TProfileSpec);
      Spec.Mode := PROFILE_SPEC_SAMPLING;
      Spec.Name := C;
      if not Session.StartProfile(Spec, Error) then
        Exit('the sampling collection did not start: ' + Error);
      PumpFor(Session, 1200);
      if not Session.StopProfile(Error) then
        Exit('the sampling collection did not stop: ' + Error);
      var Store := OpenStore(Session, C);
      try
        ThunkSpin := Store.Database.ScalarInt64('SELECT COALESCE(SUM(st.inclusive), 0) FROM sample_tree st JOIN ' +
          'method m ON m.id = st.method_id WHERE m.full_name LIKE ''%.ThunkSpin''');
        InRuntime := Store.Database.ScalarInt64('SELECT COALESCE(SUM(st.inclusive), 0) FROM sample_tree st JOIN ' +
          'method m ON m.id = st.method_id WHERE LOWER(m.module) LIKE ''delphiprofrt%''');
        var Orphans := Store.Database.ScalarInt64('SELECT COUNT(*) FROM sample_tree st JOIN method m ON m.id = ' +
          'st.method_id LEFT JOIN sample_tree p ON p.id = st.parent_id LEFT JOIN method pm ON pm.id = p.method_id ' +
          'WHERE m.full_name LIKE ''%.ThunkSpin'' AND (pm.full_name IS NULL OR pm.full_name NOT LIKE ''%' +
          SAMPLE_NAME + ''')');
        UnderMain := (ThunkSpin > 0) and (Orphans = 0);
      finally
        Store.Free;
      end;
    finally
      SamplingSeamsForTests.NoReturnMapper := False;
      EndSession(Session);
    end;
  end;

begin
  var ThunkSpin, InRuntime: Int64;
  var UnderMain: Boolean;
  var Problem := Sampled(True, ThunkSpin, InRuntime, UnderMain);
  Check(Problem = '', C + ': ' + Problem);
  Check((ThunkSpin > 0) and UnderMain and (InRuntime = 0), Format('%s: ThunkSpin %d sample(s), under the main ' +
    'block: %s; %d sample(s) in the runtime', [C, ThunkSpin, BoolToStr(UnderMain, True), InRuntime]));
  Problem := Sampled(False, ThunkSpin, InRuntime, UnderMain);
  Check(Problem = '', C + ' (control): ' + Problem);
  Check((InRuntime > 0) or not UnderMain, Format('%s: negative control: without the mapper ThunkSpin is still under ' +
    'the main block, %d sample(s) in the runtime', [C, InRuntime]));
  AssertNoProblems;
end;

procedure TTimingProfilerTests.X86_AStopInsideTheRuntime_ShowsTheProgramsFrames;
const
  C = 'TimingSample Win32 -thunkspin';
  ROUNDS = 80;
begin
  var Binary := BinaryOf(False);
  var Options := OptionsOf(Binary, '-thunkspin 4000');
  Options.Profile := TimingSpec(C);
  Options.StopAtEntry := True;
  var Session := TDebugSession.Create;
  try
    Assert.IsTrue(Session.Launch(Options), C + ': Launch returned False');
    PumpUntilStopped(Session);
    var Status := Session.Profiler.Status.Timing;
    Check(Status.RuntimeLoaded and (Status.TicksRoutine <> 0) and (Status.ReturnThunk <> 0), C + ': the runtime ' +
      'is not loaded at the entry stop, or has no thunk');
    if not (Status.RuntimeLoaded and (Status.TicksRoutine <> 0) and (Status.ReturnThunk <> 0)) then begin
      AssertNoProblems;
      Exit;
    end;
    PumpFor(Session, 300);
    // The clock: read in every event, and in the thunk.
    var Bp := Session.SetAddressBreakpoint(Status.TicksRoutine, '', '', '');
    var InEvent := False;
    var InThunk := False;
    // ThunkSpin as the caller of ThunkTwice (a caller's frame is named by its
    // call), and where ThunkTwice returns to: the call is the whole line, so
    // its return address is the first instruction of the next one.
    var Calling := Format('ThunkSpin:%d', [MarkerLine('THUNKSPIN_CALL')]);
    var Returned := Format('ThunkSpin:%d', [MarkerLine('THUNKSPIN_CALL') + 1]);
    for var Round := 1 to ROUNDS do begin
      Session.ContinueExecution;
      PumpUntilStopped(Session);
      if Session.State <> dsStopped then
        Break;
      var Pc := Session.Debugger.GetRegisters.Pc;
      Check(Pc = Status.TicksRoutine, Format('%s: control: the thread is at $%x, not at the runtime''s clock $%x', [C,
        Pc, Status.TicksRoutine]));
      var Chain := ProgramChain(Session);
      Check((not Chain.Contains('<runtime>')) and (Chain <> ''), C + ': stopped at the clock, the call stack is ' +
        Chain);
      // An entry of ThunkTwice: its entry site under ThunkSpin. In the thunk:
      // ThunkSpin itself, where ThunkTwice returns to.
      InEvent := InEvent or (Chain.StartsWith('ThunkTwice:') and Chain.Contains(Calling));
      InThunk := InThunk or Chain.StartsWith(Returned);
      if InEvent and InThunk then
        Break;
    end;
    Check(InEvent and InThunk, Format('%s: no stop at the clock showed ThunkTwice under ThunkSpin (%s) and ThunkSpin ' +
      'alone (%s)', [C, BoolToStr(InEvent, True), BoolToStr(InThunk, True)]));
    Session.RemoveAddressBreakpoint(Bp.Id);
    // The thunk's first instruction: the routine's ret has just run.
    Bp := Session.SetAddressBreakpoint(Status.ReturnThunk, '', '', '');
    Session.ContinueExecution;
    PumpUntilStopped(Session);
    Check(Session.State = dsStopped, C + ': the breakpoint at the thunk did not stop');
    if Session.State = dsStopped then begin
      Check(Session.Debugger.GetRegisters.Pc = Status.ReturnThunk, C + ': control: the thread is not at the thunk');
      var Chain := ProgramChain(Session);
      Check(Chain.StartsWith(Returned) and not Chain.Contains('<runtime>'), C + ': stopped at the thunk, the ' +
        'call stack is ' + Chain);
    end;
    Session.RemoveAddressBreakpoint(Bp.Id);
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
