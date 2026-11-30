unit CoverageCollectorTests;

// The coverage collector and what stands beside it, without a front end
// (docs/PROFILER_COVERAGE_PLAN.md, increment 7; mechanism in
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Coverage collector"):
//
//   * TCoverageCollector / TProfilerHost driven through TDebugSession alone --
//     the way the command-line tool and the DAP front end will drive them. The
//     end-to-end path through the MCP server is in McpE2ETests.pas
//     (TMcpCoverageTests);
//   * TSourceTreeIndex against TSourceResolver, whose answers it must give;
//   * the report text (CoverageReport.pas) over a store filled from a binary
//     on disk, with no process.
//
// Every test has a sessions root of its own (DELPHI_DEBUGGER_SESSIONS_ROOT).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TCoverageCollectorTests = class
  private
    FScratch:   string;
    FSavedRoot: string;
    FProblems:  string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    procedure PackageLoadedTwice(Is64: Boolean);
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // A package the program loads, unloads and loads again is armed at each
    // load, stays ONE module of the session, and a routine that only the
    // second load runs is recorded. The source file of the package is found
    // through an additional search path. Both bitnesses.
    [Test] procedure Package_LoadedUnloadedLoadedAgain_IsOneMeasuredModule_ArmedAtEachLoad;
    // A profile that cannot be collected refuses the launch, or the attach,
    // before anything exists: no process, no stored session.
    [Test] procedure Session_RefusesAProfileItCannotCollect_BeforeAnythingStarts;
    // Without a collection nothing of the profiler happens: no stored session,
    // no resolver on the code maps.
    [Test] procedure Session_WithoutACollection_StoresNothing;
    // The index answers every name as the session's resolver does, in the
    // resolver's order of directories.
    [Test] procedure SourceTreeIndex_FindsEachFileWhereTheResolverFindsIt;
    // coverage_uncovered: two uncovered lines are one range unless a line that
    // RAN lies between them -- comments and labels do not break a range.
    [Test] procedure UncoveredRanges_BreakAtCodeThatRan_NotAtLinesWithoutCode;
    // coverage_summary: order, row limit and filter.
    [Test] procedure Summary_OrdersLimitsAndFilters;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, System.Generics.Collections,
  DebugSession, DebugSessionTypes, DebugTarget, ProfilerHost, CoverageCollector, CoverageReport,
  ProfileStore, ProfileSessions, ProfileReference, ProfileScope, SourceTreeIndex, SourceResolver, CodeMap,
  TestTempDirs;

const
  SAMPLE_SOURCE = 'ProfilerSample.dpr';
  RUN_TIMEOUT_MS = 30000;

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function BitnessDir(Is64: Boolean): string;
begin
  Result := 'Win32';
  if Is64 then
    Result := 'Win64';
end;

function SampleExe(Is64: Boolean): string;
begin
  Result := TargetDir + BitnessDir(Is64) + '\Debug\ProfilerSample.exe';
  Assert.IsTrue(FileExists(Result), 'fixture missing at ' + Result + ' -- run build_and_run.bat');
end;

// 1-based number of the first line of the sample's source that contains Fragment.
function SampleLine(const Fragment: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains(Fragment) then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail('no line of ' + SAMPLE_SOURCE + ' contains ' + Fragment);
end;

function SampleOptions(Is64: Boolean; const Args: string): TLaunchOptions;
begin
  Result := Default(TLaunchOptions);
  Result.ExePath    := SampleExe(Is64);
  Result.MapPath    := ChangeFileExt(Result.ExePath, '.map');
  Result.RsmPath    := ChangeFileExt(Result.ExePath, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Args       := Args;
  // The scenarios raise on purpose.
  Result.ExceptionFilters    := Default(TExceptionFilters);
  Result.ExceptionFiltersSet := True;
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

{ TCoverageCollectorTests }

procedure TCoverageCollectorTests.Setup;
begin
  FProblems := '';
  FScratch := MakeTestScratchDir('CoverageCollector_');
  FSavedRoot := GetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE);
  SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(TPath.Combine(FScratch, 'sessions')));
end;

procedure TCoverageCollectorTests.TearDown;
begin
  if FSavedRoot <> '' then
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(FSavedRoot))
  else
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, nil);
  DeleteTempDirWithRetry(FScratch);
end;

procedure TCoverageCollectorTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + sLineBreak + '  - ' + Problem;
end;

procedure TCoverageCollectorTests.AssertNoProblems;
begin
  Assert.IsTrue(FProblems = '', 'problems:' + FProblems);
end;

procedure TCoverageCollectorTests.PackageLoadedTwice(Is64: Boolean);
// `-pkg`: LoadPackage, UnloadPackage, LoadPackage, then one routine of the
// package that its initialization does not run.
begin
  var Caption := 'ProfilerSample -pkg ' + BitnessDir(Is64);
  var PackageSources := RepoRoot + 'DebuggerTests\TestPackage';
  var Options := SampleOptions(Is64, '-pkg');
  Options.ExtraSourcePaths := [PackageSources];
  Options.Profile.Mode    := PROFILE_SPEC_COVERAGE;
  Options.Profile.Include := ['module:TestPackage.bpl'];
  Options.Profile.Name    := 'package twice ' + BitnessDir(Is64);
  var Session := TDebugSession.Create;
  try
    Assert.IsTrue(Session.Launch(Options), Caption + ': Launch returned False');
    Check(Session.Profiler.Active, Caption + ': the collection of the launch is not running');
    PumpToTheEnd(Session);
    Assert.IsTrue(Session.HasExited, Caption + ': the program did not end');

    var Status := Session.Profiler.Status;
    Check(Status.HasCollection and (Status.Collection.State = TCollectionState.Ready), Caption +
      ': the collection did not end with the program: ' + TCoverageCollector.StateName(Status.Collection.State) +
      ' ' + Status.Collection.Error);
    Check(Status.Collection.EndedBy = TCollectionEnd.ProcessExited, Caption + ': ended by ' +
      TCoverageCollector.EndText(Status.Collection.EndedBy));
    Check(not Session.Profiler.Active, Caption + ': the host still says a collection is running');
    var Seen := False;
    for var Module in Status.Collection.Modules do begin
      // The include list names one module: nothing else is measured, the
      // executable least of all.
      if Module.Name <> 'testpackage.bpl' then begin
        Check(Module.Probes = 0, Format('%s: %s has %d probes and is not in the include list',
          [Caption, Module.Name, Module.Probes]));
        Continue;
      end;
      Seen := True;
      Check(Module.Loads = 2, Format('%s: the package was armed at %d load(s), expected 2', [Caption, Module.Loads]));
      Check((Module.Probes > 10) and (Module.Hits > 3) and (Module.Hits < Module.Probes), Format(
        '%s: the package has %d probes and %d hits', [Caption, Module.Probes, Module.Hits]));
    end;
    Check(Seen, Caption + ': the package is not among the modules of the collection');

    var Info: TProfileSessionInfo;
    var Error: string;
    var Store := Session.Profiler.OpenResults('', Info, Error);
    Assert.IsNotNull(Store, Caption + ': the results cannot be opened: ' + Error);
    try
      // Two mappings, one module of the session.
      var Modules := Store.Summary(cskModule);
      Check((Length(Modules) = 1) and SameText(Modules[0].Name, 'TestPackage.bpl'), Format(
        '%s: the session has %d measured module(s)', [Caption, Length(Modules)]));
      var Files := Store.FindSourceFiles('TestPkgUnit.pas');
      Assert.AreEqual(1, Integer(Length(Files)), Caption + ': the package''s unit is not one file of the session');
      // Found through the additional search path, not under the source root.
      Check(SameText(Files[0].ResolvedPath, PackageSources + '\TestPkgUnit.pas'), Caption +
        ': the unit was resolved to "' + Files[0].ResolvedPath + '"');
      var SecondLoadOnly := 0;
      var Initialization_ := 0;
      for var Row in Store.RoutineLines(Files[0].Id) do begin
        if not Row.LineCovered then
          Continue;
        if Row.RoutineName = 'PkgMakePersistentWidget' then
          Inc(SecondLoadOnly);
        if Row.RoutineName = 'PkgAdd' then
          Inc(Initialization_);
      end;
      // Run by the program after the SECOND load only: its probes were armed
      // again in the second mapping.
      Check(SecondLoadOnly > 0, Caption + ': the routine only the second load runs is not recorded');
      Check(Initialization_ > 0, Caption + ': the routine the package''s initialization runs is not recorded');
      var Runs := Store.Runs;
      Check((Length(Runs) = 1) and Runs[0].HasExitCode and (Runs[0].ExitCode = 0) and (Runs[0].State = 'Ready'),
        Caption + ': the run was not recorded as ended with exit code 0');
      Check(Store.Session.State = 'Ready', Caption + ': the stored session is ' + Store.Session.State);
    finally
      Store.Free;
    end;
  finally
    EndSession(Session);
  end;
end;

procedure TCoverageCollectorTests.Package_LoadedUnloadedLoadedAgain_IsOneMeasuredModule_ArmedAtEachLoad;
begin
  for var Is64 in [True, False] do
    PackageLoadedTwice(Is64);
  AssertNoProblems;
end;

procedure TCoverageCollectorTests.Session_RefusesAProfileItCannotCollect_BeforeAnythingStarts;

  function LaunchRefusal(const Profile: TProfileSpec): string;
  begin
    Result := '';
    var Options := SampleOptions(True, '');
    Options.Profile := Profile;
    var Session := TDebugSession.Create;
    try
      try
        Session.Launch(Options);
      except
        on E: Exception do
          Result := E.Message;
      end;
      Check(Session.State = dsNone, 'the refused launch left the session in state ' + IntToStr(Ord(Session.State)));
      Check(Session.DebuggeeProcessId = 0, 'the refused launch started a process');
    finally
      EndSession(Session);
    end;
  end;

begin
  var Profile := Default(TProfileSpec);
  Profile.Mode    := PROFILE_SPEC_COVERAGE;
  Profile.Include := ['unit:Good*', 'nokind:zzz', 'class:'];
  var Refusal := LaunchRefusal(Profile);
  // Every malformed entry is named, at once.
  Check(Refusal.Contains('nokind:zzz') and Refusal.Contains('class:'), 'a malformed scope was refused with: ' + Refusal);

  Profile := Default(TProfileSpec);
  Profile.Mode := 'instrumenting';
  Refusal := LaunchRefusal(Profile);
  Check(Refusal.Contains('not available yet') and Refusal.Contains('coverage'), 'a mode that is not built was ' +
    'refused with: ' + Refusal);

  // Attach with killOnDetach false: refused unless the profile accepts it.
  Profile := Default(TProfileSpec);
  Profile.Mode := PROFILE_SPEC_COVERAGE;
  var Attach := Default(TAttachOptions);
  Attach.ProgramPath := SampleExe(True);
  Attach.Profile     := Profile;
  var Session := TDebugSession.Create;
  try
    Refusal := '';
    try
      Session.Attach(GetCurrentProcessId, False, Attach);
    except
      on E: Exception do
        Refusal := E.Message;
    end;
    Check(Refusal.Contains('acceptBreakpointBytesLeftBehind') and Refusal.Contains('killOnDetach'),
      'an attach with killOnDetach false was refused with: ' + Refusal);
    Check(Session.State = dsNone, 'the refused attach left the session in state ' + IntToStr(Ord(Session.State)));
  finally
    EndSession(Session);
  end;
  // The rule itself, both ways.
  Check(TProfilerHost.AttachRefusal(Profile, True, True) = '', 'killOnDetach true needs no acceptance');
  Check(TProfilerHost.AttachRefusal(Profile, False, False) = '', 'a launched process needs no acceptance');
  Profile.AcceptBreakpointBytesLeftBehind := True;
  Check(TProfilerHost.AttachRefusal(Profile, True, False) = '', 'the acceptance is not honoured');

  // Nothing was stored by any of it.
  var Registry := TProfileSessionRegistry.Create;
  try
    Check(Length(Registry.Sessions) = 0, 'a refused profile stored a session');
  finally
    Registry.Free;
  end;
  AssertNoProblems;
end;

procedure TCoverageCollectorTests.Session_WithoutACollection_StoresNothing;
begin
  var Session := TDebugSession.Create;
  try
    Assert.IsTrue(Session.Launch(SampleOptions(True, '')), 'Launch returned False');
    Check(not Session.Profiler.Active, 'a collection is running that nobody asked for');
    PumpToTheEnd(Session);
    Assert.IsTrue(Session.HasExited, 'the program did not end');
    Check(not Session.Profiler.Status.HasCollection, 'the session has a collection that nobody asked for');
    // The code maps of the breakpoint path carry no resolved paths: nothing
    // listed the source directories.
    var Resolver: TCodeMapPathResolver := Session.CodeAnalysis.PathResolver;
    Check(not Assigned(Resolver), 'the code analysis has a path resolver without a collection');
    Check(not Session.LineProbes.HasRequests, 'line probes were asked for without a collection');
    Check(not TDirectory.Exists(TPath.Combine(FScratch, 'sessions')), 'a sessions root was created without a collection');
    var Error: string;
    Check((not Session.StartProfile(Default(TProfileSpec), Error)) and Error.Contains('No live debuggee'),
      'a collection can be started on a program that has ended: ' + Error);
  finally
    EndSession(Session);
  end;
  AssertNoProblems;
end;

procedure TCoverageCollectorTests.SourceTreeIndex_FindsEachFileWhereTheResolverFindsIt;

  procedure Put(const RelativePath: string);
  begin
    var Path := TPath.Combine(FScratch, RelativePath);
    TDirectory.CreateDirectory(ExtractFileDir(Path));
    TFile.WriteAllText(Path, '// ' + RelativePath);
  end;

const
  NAMES: array[0..13] of string = ('AtRoot.pas', 'OneDown.pas', 'Deep.pas', 'TooDeep.pas', 'InGit.pas',
    'InGitDeep.pas', 'InHistory.pas', 'InExtra.pas', 'ExtraTwoDown.pas', 'ExtraThreeDown.pas',
    'RootOneDownOrExtra.pas', 'ExtraOrRootDeep.pas', 'BesideTheExe.pas', 'Nowhere.pas');
begin
  Put('root\AtRoot.pas');
  Put('root\a\OneDown.pas');
  Put('root\a\b\c\Deep.pas');
  Put('root\1\2\3\4\5\6\7\TooDeep.pas');          // below the six levels the resolver walks
  Put('root\.git\InGit.pas');                     // one level down: found, as by the resolver
  Put('root\.git\objects\InGitDeep.pas');         // the deep walk does not enter .git
  Put('root\a\__history\InHistory.pas');          // nor __history
  Put('extra\InExtra.pas');
  Put('extra\x\y\ExtraTwoDown.pas');
  Put('extra\x\y\z\ExtraThreeDown.pas');          // below the two levels of a search path
  Put('root\a\RootOneDownOrExtra.pas');           // the root, one level down, comes first
  Put('extra\RootOneDownOrExtra.pas');
  Put('extra\ExtraOrRootDeep.pas');               // a search path comes before the deep root
  Put('root\a\b\ExtraOrRootDeep.pas');
  Put('bin\out\BesideTheExe.pas');
  var Root  := TPath.Combine(FScratch, 'root');
  var Extra := TPath.Combine(FScratch, 'extra');
  var Exe   := TPath.Combine(FScratch, 'bin\out\Program.exe');

  var Resolver := TSourceResolver.Create;
  var Index := TSourceTreeIndex.Create(Root, Exe, [Extra]);
  try
    Resolver.Configure(Root, Exe, [Extra]);
    for var Name in NAMES do begin
      var Expected := Resolver.Resolve(Name);
      var Found := Index.Resolve(Name, '');
      Check(SameText(Found, Expected), Format('%s: the index answers "%s", the resolver "%s"', [Name, Found, Expected]));
    end;
    // The answers themselves, so that two wrong halves cannot agree.
    Check(SameText(Index.Resolve('RootOneDownOrExtra.pas', ''), Root + '\a\RootOneDownOrExtra.pas'),
      'the root one level down does not come before a search path');
    Check(SameText(Index.Resolve('ExtraOrRootDeep.pas', ''), Extra + '\ExtraOrRootDeep.pas'),
      'a search path does not come before the deep root');
    Check(SameText(Index.Resolve('Deep.pas', ''), Root + '\a\b\c\Deep.pas'), 'a file deep under the root is not found');
    for var Missing in ['TooDeep.pas', 'InGitDeep.pas', 'InHistory.pas', 'ExtraThreeDown.pas', 'Nowhere.pas'] do
      Check(Index.Resolve(Missing, '') = '', Missing + ' was found at "' + Index.Resolve(Missing, '') + '"');
    // A recorded path that exists is the file, wherever the name is found.
    Check(SameText(Index.Resolve('AtRoot.pas', Extra + '\InExtra.pas'), Extra + '\InExtra.pas'),
      'a recorded absolute path that exists is not taken');
    Check(SameText(Index.Resolve('AtRoot.pas', 'C:\no\such\dir\AtRoot.pas'), Root + '\AtRoot.pas'),
      'a recorded path that does not exist was not replaced by the name');
  finally
    Index.Free;
    Resolver.Free;
  end;
  AssertNoProblems;
end;

type
  // A coverage session filled from ProfilerSample.exe on disk: every confirmed
  // record registered as measured, and hits written for whatever a test names.
  TFileSession = class
  private
    FBinary: TReferenceBinary;
    FStore:  TProfileStore;
    FRun:    Int64;
    FModule: TStoreModule;
    FInfo:   TProfileSessionInfo;
  public
    constructor Create;
    destructor Destroy; override;
    // The records of the given source lines ran.
    procedure Hit(const Lines: array of Integer);
    property Store: TProfileStore read FStore;
    property Info: TProfileSessionInfo read FInfo;
  end;

constructor TFileSession.Create;
begin
  inherited Create;
  FBinary := TReferenceBinary.Read(SampleExe(True),
    function(const FileName, RecordedPath: string): string
    begin
      Result := '';
      if FileExists(TargetDir + FileName) then
        Result := TargetDir + FileName;
    end);
  Assert.IsTrue(FBinary.Measurable, 'the fixture cannot be read as a file: ' + FBinary.WhyNot);
  var Row := Default(TStoreSession);
  Row.Id      := 'file-session';
  Row.Mode    := PROFILE_MODE_COVERAGE;
  Row.State   := 'Ready';
  Row.Package := 'ProfilerSample.exe';
  FStore := TProfileStore.CreateInMemory(Row, 'CoverageCollectorTests');
  FInfo.Id   := Row.Id;
  FInfo.Mode := Row.Mode;
  FRun := FStore.BeginRun(Default(TStoreRunInfo));
  // Only the program's own file: what a source root would select.
  var Options := Default(TProfileScopeOptions);
  Options.Include := ['file:' + SAMPLE_SOURCE];
  var Scope := TProfileScope.Create(Options);
  try
    FModule := FStore.RegisterModule(FRun, FBinary.Identity, FBinary.Map, FBinary.Select(Scope));
  finally
    Scope.Free;
  end;
end;

destructor TFileSession.Destroy;
begin
  FModule.Free;
  FStore.Free;
  FBinary.Free;
  inherited;
end;

procedure TFileSession.Hit(const Lines: array of Integer);
begin
  var Files := FBinary.Map.FindFiles(SAMPLE_SOURCE);
  Assert.AreEqual(1, Integer(Length(Files)), 'the fixture''s source is not one file of its code map');
  var Rvas: TArray<Cardinal> := nil;
  for var Line in Lines do begin
    var Records := FBinary.Map.LinesAt(Files[0], Line);
    Assert.IsTrue(Length(Records) > 0, Format('line %d of the fixture has no code', [Line]));
    for var Index in Records do
      Rvas := Rvas + [FBinary.Map.Lines[Index].Rva];
  end;
  TArray.Sort<Cardinal>(Rvas);
  FStore.AddHits(FRun, FModule, Rvas, nil);
end;

procedure TCoverageCollectorTests.UncoveredRanges_BreakAtCodeThatRan_NotAtLinesWithoutCode;
// Branches: its `case` has the statements Ran(4) .. Ran(7), each behind a
// label on a line of its own, and labels have no code.
begin
  var Begin_ := SampleLine('procedure Branches(X: Integer);') + 1;
  var Case_ := SampleLine('case X of');
  var Ran4 := SampleLine('Ran(4);');
  var Ran5 := SampleLine('Ran(5);');
  var Ran6 := SampleLine('Ran(6);');
  var Ran7 := SampleLine('Ran(7);');
  Assert.IsTrue((Case_ > Begin_) and (Ran4 = Case_ + 2) and (Ran5 = Ran4 + 2) and (Ran6 = Ran5 + 2) and
    (Ran7 = Ran6 + 2), 'the fixture''s case statement changed');
  var Options := Default(TCoverageUncoveredOptions);
  Options.SourceFile     := SAMPLE_SOURCE;
  Options.RoutinePattern := 'Branches';

  var Session := TFileSession.Create;
  try
    // The `case` line ran and none of its statements: 4, 5, 6 and 7 are one
    // range, the labels between them notwithstanding, and it starts behind
    // the line that ran and ends before the routine's `end`, which ran too.
    Session.Hit([Begin_, Begin_ + 1, Case_, Ran7 + 2]);
    var Text := CoverageUncoveredText(Session.Store, Session.Info, 'ready', Options);
    Check(Text.Contains(Format('%d-%d', [Ran4, Ran7])) and not Text.Contains(Format('%d,', [Ran5])),
      'four uncovered statements with only labels between them are not one range: ' + Text);
    // One of them ran: the range breaks there, and only there.
    Session.Hit([Ran5]);
    Text := CoverageUncoveredText(Session.Store, Session.Info, 'ready', Options);
    Check(Text.Contains(Format(', %d, %d-%d', [Ran4, Ran6, Ran7])) or Text.Contains(Format(' %d, %d-%d', [Ran4, Ran6, Ran7])),
      'a statement that ran does not break the range around it: ' + Text);
    Check(not Text.Contains(Format('%d-%d', [Ran4, Ran7])), 'the range still spans the statement that ran: ' + Text);
    // Narrowed to one routine: one row, and the counts are that routine's.
    Check(Text.Contains(' routine(s), of 1 routine(s) with ') and Text.Contains('routine=Branches'),
      'the routine filter did not narrow the list: ' + Text);
    // A file the session does not hold is said, not answered with nothing.
    Options.SourceFile := 'NoSuchUnit.pas';
    var Refusal := '';
    try
      CoverageUncoveredText(Session.Store, Session.Info, 'ready', Options);
    except
      on E: ECoverageReportError do
        Refusal := E.Message;
    end;
    Check(Refusal.Contains('holds no source file "NoSuchUnit.pas"'), 'an unknown file: ' + Refusal);
  finally
    Session.Free;
  end;
  AssertNoProblems;
end;

procedure TCoverageCollectorTests.Summary_OrdersLimitsAndFilters;

  // The names of the rows of a summary, in order, without the total.
  function RowNames(const Text: string): TArray<string>;
  begin
    Result := nil;
    var Lines := Text.Split([#13#10]);
    for var I := 4 to High(Lines) - 1 do
      Result := Result + [Lines[I].Substring(Lines[I].LastIndexOf('  ') + 2)];
  end;

begin
  var Session := TFileSession.Create;
  try
    var Begin_ := SampleLine('procedure Branches(X: Integer);') + 1;
    Session.Hit([Begin_, Begin_ + 1, SampleLine('Ran(60);')]);
    var Options := Default(TCoverageSummaryOptions);
    Options.Kind := cskRoutine;

    // By name, three rows.
    Options.Sort := TCoverageSummarySort.Name;
    Options.Top  := 3;
    var Text := CoverageSummaryText(Session.Store, Session.Info, 'ready', Options);
    var Names := RowNames(Text);
    Check((Length(Names) = 3) and (CompareText(Names[0], Names[1]) < 0) and (CompareText(Names[1], Names[2]) < 0),
      'three rows in the order of their names were expected: ' + Text);
    Check(Text.Contains('; 3 of '), 'the header does not say the rows were cut: ' + Text);

    // Most run first: the two routines that ran come before every other.
    Options.Sort := TCoverageSummarySort.Hits;
    Options.Top  := 2;
    Names := RowNames(CoverageSummaryText(Session.Store, Session.Info, 'ready', Options));
    Check((Length(Names) = 2) and (Names[0] + Names[1]).Contains('Branches') and
      (Names[0] + Names[1]).ToLower.Contains('profilersample.profilersample'),
      'the routines that ran are not first: ' + string.Join(' | ', Names));

    // Lowest percentage first: a routine nothing of which ran.
    Options.Sort := TCoverageSummarySort.Percent;
    Options.Top  := 1;
    Text := CoverageSummaryText(Session.Store, Session.Info, 'ready', Options);
    Check(Text.Contains('    0.0%        0  '), 'the least covered routine is not at 0 %: ' + Text);

    // The default: most uncovered lines first, so the first row has at least
    // as many uncovered lines as the second.
    Options.Sort := TCoverageSummarySort.Uncovered;
    Options.Top  := 0;
    Text := CoverageSummaryText(Session.Store, Session.Info, 'ready', Options);
    Check(Length(RowNames(Text)) > 20, 'top 0 does not list every routine: ' + Text);
    Check(not Text.Contains(' rows)'), 'nothing was cut and the header says so: ' + Text);

    // A filter: with a wildcard the whole name, without one a part of it.
    Options.Filter := '*.Branches';
    Names := RowNames(CoverageSummaryText(Session.Store, Session.Info, 'ready', Options));
    Check((Length(Names) = 1) and Names[0].EndsWith('.Branches'), 'filter "*.Branches": ' + string.Join(' | ', Names));
    Options.Filter := 'ranch';
    Names := RowNames(CoverageSummaryText(Session.Store, Session.Info, 'ready', Options));
    Check((Length(Names) = 1) and Names[0].EndsWith('.Branches'), 'filter "ranch": ' + string.Join(' | ', Names));
    Options.Filter := 'Branches';
    Options.Kind   := cskUnit;
    Text := CoverageSummaryText(Session.Store, Session.Info, 'ready', Options);
    Check(Text.Contains('(no rows)') and Text.Contains('TOTAL (session)'), 'a filter that matches no unit: ' + Text);
  finally
    Session.Free;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TCoverageCollectorTests);

end.
