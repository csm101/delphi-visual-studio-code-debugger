unit SamplingTests;

// The sampling profiler driven through TDebugSession alone, as a command-line
// tool or the DAP front end would drive it (docs/PROFILER_COVERAGE_PLAN.md,
// increment 13; mechanism in docs/DAP_DEBUGGER_ARCHITECTURE.md, "Sampling
// profiler"). The path through the MCP server is in McpE2ETests.pas
// (TMcpSamplingTests).
//
// Fixture: SamplingSample (both bitnesses) and SamplingPkg.bpl; each scenario
// is a switch of the program, described at the top of SamplingSample.dpr.
//
// Every figure checked is a ratio or a bound that survives a loaded machine
// (the suite runs eight workers), never an absolute count. Every rule a test
// pins has its negative control inside the test: the same run with the rule
// taken away through a seam (SamplingSeamsForTests) must fail the check.
//
// Every test has a sessions root of its own (DELPHI_DEBUGGER_SESSIONS_ROOT).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TSamplingTests = class
  private
    FScratch:   string;
    FSavedRoot: string;
    FProblems:  string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // BusyOne and BusyThree in turn, the second doing three times the work of
    // the first: their exclusive samples stand 1 to 3 within 30 %.
    [Test] procedure TwoBusyRoutines_TheirExclusiveSamples_StandAsTheirWork;
    // A thread that spins has CPU samples for at least 75 % of its samples;
    // the main thread, blocked on it, for at most 5 %. Control: with every
    // thread taken as waiting, the spinner has none.
    [Test] procedure SpinningThread_HasCpuSamples_ForNearlyAllItsSamples;
    // Collected from a stop: a thread blocked in a kernel wait and a thread the
    // program keeps suspended have wall samples and (almost) no CPU samples; a
    // spinning one beside them has CPU samples. The blocked one's samples stand
    // in a wait frame. Control: with every thread taken as running, the
    // suspended one has CPU samples.
    [Test] procedure BlockedAndSuspendedThreads_HaveWallSamples_AndNoCpuSamples;
    // While the program is stopped at a breakpoint no sample is taken.
    // Control: with the engine's busy state ignored, samples pile up.
    [Test] procedure NoSamples_WhileTheProgramIsStopped;
    // A thread that starts and ends three times is sampled each time; a package
    // loaded and unloaded three times has its routine named in the results.
    // Control: with no frame named before its module goes, the routine is lost.
    [Test] procedure ThreadsAndAPackage_ThatComeAndGo_AreSampled_AndThePackageFrameIsNamed;
    // Counting probes on every line of the executable: samples taken inside
    // their trampolines are mapped back to the program's code. Control: without
    // the engine's mapper they land in code of no module.
    [Test] procedure SamplesInCountingProbeTrampolines_AreMappedBackToTheirSites;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils,
  DebugSession, DebugSessionTypes, DebugTarget, ProfilerHost, ProfileStore, ProfileSessions, SamplingProfiler, CoverageCollector,
  LineProbes, CountingProbeForms, SqliteApi, TestTempDirs;

const
  SAMPLE_NAME     = 'SamplingSample';
  SAMPLE_SOURCE   = 'SamplingSample.dpr';
  RUN_TIMEOUT_MS  = 60000;
  STOP_TIMEOUT_MS = 30000;
  // The ratio test: 1 to 3, within 30 %.
  RATIO_LOW  = 2.1;
  RATIO_HIGH = 3.9;
  // A thread that runs all the time: at least this share of its samples are
  // CPU samples, on a machine eight suite workers share.
  SPINNING_CPU_SHARE = 0.75;
  // A thread that never runs: at most this share (a tick in flight when it
  // blocked, the first capture of a thread).
  BLOCKED_CPU_SHARE = 0.05;
  // Samples a stop may still see: one tick in flight over the threads.
  STOP_SLACK = 8;
  STOP_HOLD_MS = 600;

type
  TCounts = record
    Incl, Excl, InclCpu, ExclCpu: Int64;
  end;

  TBinary = record
    Caption: string;
    Exe:     string;
    Is64:    Boolean;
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
  Result := Default(TBinary);
  var Dir := 'Win32';
  if Is64 then
    Dir := 'Win64';
  Result.Exe := TargetDir + Dir + '\Debug\' + SAMPLE_NAME + '.exe';
  Result.Caption := SAMPLE_NAME + ' ' + Dir;
  Result.Is64 := Is64;
  Assert.IsTrue(FileExists(Result.Exe), 'fixture missing at ' + Result.Exe + ' -- run build_and_run.bat');
end;

function MarkerLine(const Marker: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{BP:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail('marker ' + Marker + ' not found in ' + SAMPLE_SOURCE);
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

function SamplingSpec(const Name: string): TProfileSpec;
begin
  Result := Default(TProfileSpec);
  Result.Mode := PROFILE_SPEC_SAMPLING;
  Result.Name := Name;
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
  if not (Status.HasCollection and Status.IsSampling) then
    Exit(Caption + ': there is no sampling collection');
  if Status.Collection.State <> TCollectionState.Ready then
    Exit(Format('%s: the collection is %d, not ready: %s', [Caption, Ord(Status.Collection.State),
      Status.Collection.Error]));
  if (not Status.Collection.HasExitCode) or (Status.Collection.ExitCode <> 0) then
    Result := Format('%s: the program ended with code %d', [Caption, Status.Collection.ExitCode]);
end;

function OpenStore(Session: TDebugSession; const Caption: string): TProfileStore;
begin
  var Info: TProfileSessionInfo;
  var Error: string;
  Result := Session.Profiler.OpenResults('', Info, Error);
  Assert.IsNotNull(Result, Caption + ': the results cannot be opened: ' + Error);
end;

// The samples of the routines whose full name ends with "." + Routine (or is
// Routine), summed.
function RoutineCounts(Store: TProfileStore; const Routine: string): TCounts;
begin
  Result := Default(TCounts);
  var Query := Store.Database.Prepare('SELECT COALESCE(SUM(s.inclusive), 0), COALESCE(SUM(s.exclusive), 0), ' +
    'COALESCE(SUM(s.inclusive_cpu), 0), COALESCE(SUM(s.exclusive_cpu), 0) FROM sample_stat s JOIN method m ON ' +
    'm.id = s.method_id WHERE m.full_name = :name OR m.full_name LIKE :suffix');
  try
    Query.BindText(':name', Routine);
    Query.BindText(':suffix', '%.' + Routine);
    if Query.Step then begin
      Result.Incl    := Query.ColumnInt64(0);
      Result.Excl    := Query.ColumnInt64(1);
      Result.InclCpu := Query.ColumnInt64(2);
      Result.ExclCpu := Query.ColumnInt64(3);
    end;
  finally
    Query.Free;
  end;
end;

// The samples and CPU samples of the thread that has Routine on its stack
// (the one with most samples, if several).
function ThreadCounts(Store: TProfileStore; const Routine: string): TCounts;
begin
  Result := Default(TCounts);
  var Query := Store.Database.Prepare('SELECT r.inclusive, r.inclusive_cpu FROM sample_tree r WHERE ' +
    'r.parent_id IS NULL AND r.thread_id IN (SELECT st.thread_id FROM sample_tree st JOIN method m ON ' +
    'm.id = st.method_id WHERE m.full_name LIKE :suffix) ORDER BY r.inclusive DESC LIMIT 1');
  try
    Query.BindText(':suffix', '%.' + Routine);
    if Query.Step then begin
      Result.Incl    := Query.ColumnInt64(0);
      Result.InclCpu := Query.ColumnInt64(1);
    end;
  finally
    Query.Free;
  end;
end;

// The routines with the most exclusive samples, for a failure message.
function TopRoutines(Store: TProfileStore): string;
begin
  Result := '';
  var Query := Store.Database.Prepare('SELECT m.module, m.full_name, s.exclusive FROM sample_stat s JOIN method m ' +
    'ON m.id = s.method_id ORDER BY s.exclusive DESC LIMIT 8');
  try
    while Query.Step do
      Result := Result + Format('; %s %s %d', [Query.ColumnText(0), Query.ColumnText(1), Query.ColumnInt64(2)]);
  finally
    Query.Free;
  end;
end;

// How many threads had Routine on their stack.
function ThreadsWith(Store: TProfileStore; const Routine: string): Int64;
begin
  Result := Store.Database.ScalarInt64(Format('SELECT COUNT(DISTINCT st.thread_id) FROM sample_tree st JOIN ' +
    'method m ON m.id = st.method_id WHERE m.full_name LIKE ''%%.%s''', [Routine]));
end;

function Share(Part, Whole: Int64): Double;
begin
  Result := 0;
  if Whole > 0 then
    Result := Part / Whole;
end;

function TotalSamples(Store: TProfileStore): Int64;
begin
  Result := Store.Database.ScalarInt64('SELECT COALESCE(SUM(inclusive), 0) FROM sample_tree WHERE ' +
    'parent_id IS NULL');
end;

// Launches with a sampling collection armed, runs to the end, checks that both
// ended well, and gives the store (caller frees), or nil with the problem.
function RunSampled(const Binary: TBinary; const Args: string; out Problem: string): TProfileStore;
begin
  Result := nil;
  var Caption := Binary.Caption + ' ' + Args;
  var Options := OptionsOf(Binary, Args);
  Options.Profile := SamplingSpec(Caption);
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

procedure ResetSeams;
begin
  SamplingSeamsForTests := Default(TSamplingSeams);
end;

{ TSamplingTests }

procedure TSamplingTests.Setup;
begin
  FProblems := '';
  ResetSeams;
  FScratch := MakeTestScratchDir('Sampling_');
  FSavedRoot := GetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE);
  SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(TPath.Combine(FScratch, 'sessions')));
end;

procedure TSamplingTests.TearDown;
begin
  ResetSeams;
  if FSavedRoot <> '' then
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(FSavedRoot))
  else
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, nil);
  DeleteTempDirWithRetry(FScratch);
end;

procedure TSamplingTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + sLineBreak + '  - ' + Problem;
end;

procedure TSamplingTests.AssertNoProblems;
begin
  Assert.IsTrue(FProblems = '', 'problems:' + FProblems);
end;

procedure TSamplingTests.TwoBusyRoutines_TheirExclusiveSamples_StandAsTheirWork;
// No seam takes the rule away (the leaf is the routine of the program
// counter); the bounds are checked both ways, and a run in which one routine
// had no sample fails them.
begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Problem: string;
    var Store := RunSampled(Binary, '-ratio 1500', Problem);
    if Store = nil then begin
      Check(False, Problem);
      Continue;
    end;
    try
      var One := RoutineCounts(Store, 'BusyOne');
      var Three := RoutineCounts(Store, 'BusyThree');
      var Ratio := Share(Three.Excl, One.Excl);
      Check((One.Excl >= 50) and (Ratio >= RATIO_LOW) and (Ratio <= RATIO_HIGH), Format('%s: BusyOne %d and ' +
        'BusyThree %d exclusive samples, ratio %.2f, expected 3 within 30 %% (%.1f..%.1f)', [Binary.Caption, One.Excl,
        Three.Excl, Ratio, RATIO_LOW, RATIO_HIGH], TFormatSettings.Invariant));
      // Inclusive in their caller: RunRatio holds both.
      var Caller := RoutineCounts(Store, 'RunRatio');
      Check(Caller.Incl >= One.Excl + Three.Excl, Format('%s: RunRatio has %d inclusive samples, its callees %d',
        [Binary.Caption, Caller.Incl, One.Excl + Three.Excl]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TSamplingTests.SpinningThread_HasCpuSamples_ForNearlyAllItsSamples;

  function SpinnerShare(const Binary: TBinary; out Samples: Int64; out MainShare: Double): Double;
  begin
    Result := -1;
    Samples := 0;
    MainShare := -1;
    var Problem: string;
    var Store := RunSampled(Binary, '-spin 1500', Problem);
    if Store = nil then begin
      Check(False, Problem);
      Exit;
    end;
    try
      var Spin := RoutineCounts(Store, 'SpinWorker');
      Samples := Spin.Excl;
      Result := Share(Spin.ExclCpu, Spin.Excl);
      var Main := ThreadCounts(Store, 'RunSpin');
      MainShare := Share(Main.InclCpu, Main.Incl);
    finally
      Store.Free;
    end;
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Samples: Int64;
    var MainShare: Double;
    var CpuShare := SpinnerShare(Binary, Samples, MainShare);
    Check((Samples >= 200) and (CpuShare >= SPINNING_CPU_SHARE), Format('%s: SpinWorker has %d exclusive samples, ' +
      '%.0f %% of them cpu; expected at least %.0f %%', [Binary.Caption, Samples, CpuShare * 100,
      SPINNING_CPU_SHARE * 100], TFormatSettings.Invariant));
    Check((MainShare >= 0) and (MainShare <= BLOCKED_CPU_SHARE), Format('%s: the main thread, blocked on the ' +
      'spinner, has %.1f %% cpu samples', [Binary.Caption, MainShare * 100], TFormatSettings.Invariant));
    // Control: the cycle-counter rule taken away (every thread "did not run").
    SamplingSeamsForTests.TreatEveryThreadAsWaiting := True;
    try
      CpuShare := SpinnerShare(Binary, Samples, MainShare);
      Check(CpuShare < SPINNING_CPU_SHARE, Format('%s: negative control: with every thread taken as waiting the ' +
        'spinner still has %.0f %% cpu samples', [Binary.Caption, CpuShare * 100], TFormatSettings.Invariant));
    finally
      ResetSeams;
    end;
  end;
  AssertNoProblems;
end;

procedure TSamplingTests.BlockedAndSuspendedThreads_HaveWallSamples_AndNoCpuSamples;

  // -blocked: collected from the stop at SS_BLOCKED_READY on, when the three
  // threads stand where they stay.
  function Collect(const Binary: TBinary): TProfileStore;
  begin
    Result := nil;
    var Caption := Binary.Caption + ' -blocked';
    var Session := TDebugSession.Create;
    try
      var Spec := Default(TBpLineSpec);
      Spec.Line := MarkerLine('SS_BLOCKED_READY');
      Session.SetBreakpoints(SAMPLE_SOURCE, [Spec]);
      Assert.IsTrue(Session.Launch(OptionsOf(Binary, '-blocked 1500')), Caption + ': Launch returned False');
      PumpUntilStopped(Session);
      if Session.State <> dsStopped then begin
        Check(False, Caption + ': did not stop at SS_BLOCKED_READY');
        Exit;
      end;
      var Error: string;
      if not Session.StartProfile(SamplingSpec(Caption), Error) then begin
        Check(False, Caption + ': profile_start was refused: ' + Error);
        Exit;
      end;
      Session.RemoveAllBreakpoints;
      PumpToTheEnd(Session);
      var Problem := EndedWell(Session, Caption);
      Check(Problem = '', Problem);
      if Problem = '' then
        Result := OpenStore(Session, Caption);
    finally
      EndSession(Session);
    end;
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Store := Collect(Binary);
    if Store = nil then
      Continue;
    try
      for var Routine in ['WaitingWorker', 'ParkedWorker'] do begin
        var Thread := ThreadCounts(Store, Routine);
        Check((Thread.Incl >= 200) and (Share(Thread.InclCpu, Thread.Incl) <= BLOCKED_CPU_SHARE), Format('%s: the ' +
          'thread in %s has %d samples, %d of them cpu; expected wall samples and at most %.0f %% cpu',
          [Binary.Caption, Routine, Thread.Incl, Thread.InclCpu, BLOCKED_CPU_SHARE * 100], TFormatSettings.Invariant));
      end;
      var Spinner := ThreadCounts(Store, 'SpinWorker');
      Check(Share(Spinner.InclCpu, Spinner.Incl) >= SPINNING_CPU_SHARE, Format('%s: the spinning thread beside them ' +
        'has %d samples, %d of them cpu', [Binary.Caption, Spinner.Incl, Spinner.InclCpu]));
      // The waiting thread's samples stand in a wait frame of the system.
      var Waiting := ThreadCounts(Store, 'WaitingWorker');
      var InWaits := Store.Database.ScalarInt64('SELECT COALESCE(SUM(s.exclusive), 0) FROM sample_stat s JOIN ' +
        'method m ON m.id = s.method_id WHERE m.is_wait_frame <> 0');
      Check(InWaits >= Waiting.Incl * 9 div 10, Format('%s: %d samples stand in wait frames, the waiting thread ' +
        'alone has %d', [Binary.Caption, InWaits, Waiting.Incl]));
    finally
      Store.Free;
    end;
    // Control: the cycle-counter rule taken away the other way (every thread
    // "ran"): the thread the program keeps suspended, in its own loop, gets
    // cpu samples.
    SamplingSeamsForTests.TreatEveryThreadAsRunning := True;
    try
      Store := Collect(Binary);
      if Store <> nil then
        try
          var Parked := ThreadCounts(Store, 'ParkedWorker');
          Check(Share(Parked.InclCpu, Parked.Incl) > BLOCKED_CPU_SHARE, Format('%s: negative control: with every ' +
            'thread taken as running the suspended thread still has %d cpu samples of %d', [Binary.Caption,
            Parked.InclCpu, Parked.Incl]));
        finally
          Store.Free;
        end;
    finally
      ResetSeams;
    end;
  end;
  AssertNoProblems;
end;

procedure TSamplingTests.NoSamples_WhileTheProgramIsStopped;

  // Samples taken while the program stood at SS_STOP_HERE for STOP_HOLD_MS;
  // -1 when the stop was not reached.
  function SamplesDuringAStop(const Binary: TBinary): Int64;
  begin
    Result := -1;
    var Caption := Binary.Caption + ' -stopline';
    var Session := TDebugSession.Create;
    try
      var Spec := Default(TBpLineSpec);
      Spec.Line := MarkerLine('SS_STOP_HERE');
      Session.SetBreakpoints(SAMPLE_SOURCE, [Spec]);
      var Options := OptionsOf(Binary, '-stopline 1500');
      Options.Profile := SamplingSpec(Caption);
      Assert.IsTrue(Session.Launch(Options), Caption + ': Launch returned False');
      PumpUntilStopped(Session);
      if Session.State <> dsStopped then begin
        Check(False, Caption + ': did not stop at SS_STOP_HERE');
        Exit;
      end;
      var Before := Session.Profiler.Status.Sampling;
      PumpFor(Session, STOP_HOLD_MS);
      var After := Session.Profiler.Status.Sampling;
      Result := After.Samples - Before.Samples;
      Check(Before.Samples > 0, Caption + ': nothing was sampled before the stop');
      Session.RemoveAllBreakpoints;
      PumpToTheEnd(Session);
      var Problem := EndedWell(Session, Caption);
      Check(Problem = '', Problem);
    finally
      EndSession(Session);
    end;
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var During := SamplesDuringAStop(Binary);
    Check((During >= 0) and (During <= STOP_SLACK), Format('%s: %d samples were taken during a stop of %d ms',
      [Binary.Caption, During, STOP_HOLD_MS]));
    // Control: the engine's busy state ignored.
    SamplingSeamsForTests.IgnoreEngineBusy := True;
    try
      During := SamplesDuringAStop(Binary);
      Check(During > STOP_SLACK * 4, Format('%s: negative control: with the engine''s busy state ignored only %d ' +
        'samples were taken during the stop', [Binary.Caption, During]));
    finally
      ResetSeams;
    end;
  end;
  AssertNoProblems;
end;

procedure TSamplingTests.ThreadsAndAPackage_ThatComeAndGo_AreSampled_AndThePackageFrameIsNamed;

  function PackageSamples(const Binary: TBinary; out ThreadsWithTheRoutine: Int64): Int64;
  begin
    Result := -1;
    ThreadsWithTheRoutine := 0;
    var Problem: string;
    var Store := RunSampled(Binary, '-comego', Problem);
    if Store = nil then begin
      Check(False, Problem);
      Exit;
    end;
    try
      Result := RoutineCounts(Store, 'PkgSpin').Excl;
      ThreadsWithTheRoutine := ThreadsWith(Store, 'ThreadSpin');
      var Named := Store.Database.ScalarInt64('SELECT COUNT(*) FROM method WHERE full_name = ' +
        '''SamplingPkgUnit.PkgSpin''');
      Check((Result = 0) or (Named = 1), Format('%s: PkgSpin is %d routine row(s), not one', [Binary.Caption,
        Named]));
      if (Result < 50) and not SamplingSeamsForTests.NoNamesOfGoneModules then
        Check(False, Binary.Caption + ': the routines with most samples' + TopRoutines(Store));
    finally
      Store.Free;
    end;
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Threads: Int64;
    var InPackage := PackageSamples(Binary, Threads);
    Check(InPackage >= 50, Format('%s: SamplingPkgUnit.PkgSpin has %d exclusive samples over three loads of the ' +
      'package', [Binary.Caption, InPackage]));
    Check(Threads >= 2, Format('%s: %d of the three threads that came and went were sampled in ThreadSpin',
      [Binary.Caption, Threads]));
    // Control: no frame named while its module is mapped.
    SamplingSeamsForTests.NoNamesOfGoneModules := True;
    try
      InPackage := PackageSamples(Binary, Threads);
      Check(InPackage = 0, Format('%s: negative control: with no frame named before its module goes, PkgSpin still ' +
        'has %d samples', [Binary.Caption, InPackage]));
    finally
      ResetSeams;
    end;
  end;
  AssertNoProblems;
end;

procedure TSamplingTests.SamplesInCountingProbeTrampolines_AreMappedBackToTheirSites;

  // -ratio with a counting probe on every line of the executable, sampled
  // from the entry stop; the share of exclusive samples in code of no module.
  function ShareInNoModule(const Binary: TBinary; out ThreeSamples: Int64): Double;
  begin
    Result := -1;
    ThreeSamples := 0;
    var Caption := Binary.Caption + ' -ratio, counting probes';
    var Options := OptionsOf(Binary, '-ratio 1500');
    Options.StopAtEntry := True;
    var Session := TDebugSession.Create;
    try
      Assert.IsTrue(Session.Launch(Options), Caption + ': Launch returned False');
      PumpUntilStopped(Session);
      if Session.State <> dsStopped then begin
        Check(False, Caption + ': did not stop at entry');
        Exit;
      end;
      var Deadline := GetTickCount64 + 15000;
      while Session.DebugInfo.AnyBackgroundIndexingPending and (GetTickCount64 < Deadline) do
        Sleep(5);
      var Request := Default(TLineProbeRequest);
      Request.ModuleName  := LowerCase(ExtractFileName(Binary.Exe));
      Request.WholeModule := True;
      Request.Counting    := True;
      Request.CountingOptions := TCountingFormOptions.AllForms;
      var Report: TLineProbeReport;
      if not Session.LineProbes.Arm(Request, Report) then begin
        Check(False, Caption + ': the counting probes were refused');
        Exit;
      end;
      var Error: string;
      if not Session.StartProfile(SamplingSpec(Caption), Error) then begin
        Check(False, Caption + ': profile_start was refused: ' + Error);
        Exit;
      end;
      PumpToTheEnd(Session);
      var Problem := EndedWell(Session, Caption);
      Check(Problem = '', Problem);
      if Problem <> '' then
        Exit;
      var Store := OpenStore(Session, Caption);
      try
        ThreeSamples := RoutineCounts(Store, 'BusyThree').Excl;
        Result := Share(RoutineCounts(Store, SAMPLING_UNKNOWN_CODE).Excl, TotalSamples(Store));
      finally
        Store.Free;
      end;
    finally
      EndSession(Session);
    end;
  end;

begin
  for var Is64 in [False, True] do begin
    var Binary := BinaryOf(Is64);
    var Three: Int64;
    var Lost := ShareInNoModule(Binary, Three);
    Check((Lost >= 0) and (Lost <= 0.02) and (Three >= 50), Format('%s: %.1f %% of the samples are in code of no ' +
      'module, BusyThree has %d', [Binary.Caption, Lost * 100, Three], TFormatSettings.Invariant));
    // Control: the engine's mapper taken away.
    SamplingSeamsForTests.NoPcMapper := True;
    try
      Lost := ShareInNoModule(Binary, Three);
      Check(Lost >= 0.05, Format('%s: negative control: without the mapper only %.1f %% of the samples are in code ' +
        'of no module', [Binary.Caption, Lost * 100], TFormatSettings.Invariant));
    finally
      ResetSeams;
    end;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TSamplingTests);

end.
