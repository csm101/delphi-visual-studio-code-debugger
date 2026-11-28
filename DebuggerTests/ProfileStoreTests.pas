unit ProfileStoreTests;

// The results store and the session registry (docs/PROFILER_COVERAGE_PLAN.md,
// increment 6; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Results store").
//
//   1. THE BINDING: winsqlite3.dll through SqliteApi.pas, text, integers,
//      blobs, NULL, named parameters; a missing library is reported, not
//      raised at load.
//   2. THE SCHEMA: in memory and on disk; the tables shared with the reference
//      profiler compared column by column with its own DDL; its viewer's own
//      reading code opening a database this store wrote; a newer schema
//      refused.
//   3. SOURCE IDENTITY: two different files of one name kept apart, whether
//      they resolve to two paths, to one path, or to none; the same unit in two
//      binaries is one file; a rebuilt module is another module.
//   4. HITS: written twice in a run they count once; once per run; exact
//      counts are deltas; addresses that are no record are counted apart.
//   5. ACCUMULATION: two fixture binaries sharing units, one session; two
//      PROCESSES appending to one session at the same time.
//   6. THE REFERENCE: a unit no measured module contains is lines with zero
//      hits; a reference built from changed sources is reported.
//   7. THE REGISTRY: ids, names, the default session, archives, delete.
//   8. LIVE: probes armed through TDebugSession.LineProbes on a fixture, their
//      hits written through the store, agree with the program's own record.
//
// The second process of 5 is this runner, started hidden with
// --profile-store-writer (RunStoreWriterIfAsked, called first thing by
// RunTests.dpr). Every database on disk lives in a scratch directory under
// %TEMP% that the test deletes; the user's sessions root is never touched.

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections;

type
  [TestFixture]
  TProfileStoreTests = class
  private
    FProblems: TList<string>;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // --- 1. the binding ---
    [Test] procedure Sqlite_BindsTextIntegersBlobsAndNull_AndAMissingLibraryIsReported;

    // --- 2. the schema ---
    [Test] procedure InMemory_HasTheSharedAndNativeSchema_AndTheSessionRow;
    [Test] procedure OnDisk_WrittenClosedReopened_ReadsTheSame_AndUsesTheRollbackJournal;
    [Test] procedure SharedTables_MatchTheReferenceProfilersDdl_ColumnByColumn;
    [Test] procedure ReferenceViewer_ReadsAStoreDatabase_WithItsOwnCode;
    [Test] procedure NewerSchema_IsRefused_AndADatabaseOfTheReferenceProfilerToo;

    // --- 3. source identity ---
    [Test] procedure SameNameDifferentFiles_AreKeptApart_ByPathByLinesAndByName;
    [Test] procedure RebuiltModule_IsAnotherModule_AndMeetsTheOldBuildAtSourceLines;
    [Test] procedure SameUnitsCompiledForBothBitnesses_AreOneFileEach_TheRoutinesThatDifferReported;

    // --- 4. hits ---
    [Test] procedure Hits_CountOncePerRun_ExactCountsAreDeltas_StrayAddressesApart;

    // --- 5. accumulation ---
    [Test] procedure TwoFixtureBinariesSharingUnits_AccumulateIntoOneSession;
    [Test] procedure TwoProcessesAppendingToOneSession_LoseNothing;

    // --- 6. the reference ---
    [Test] procedure ReferenceUnitNoMeasuredModuleContains_IsLinesWithZeroHits;
    [Test] procedure ReferenceBuiltFromChangedSources_IsReported;

    // --- 7. the registry ---
    [Test] procedure Registry_IdsNamesDefaultSessionArchivesAndDelete;

    // --- 8. live ---
    [Test] procedure LiveProbes_HitsWrittenThroughTheStore_MatchTheProgramsOwnRecord;
  end;

/// <summary>The second process of the concurrency test. When the runner is
/// started as <c>RunTests.exe --profile-store-writer &lt;db&gt; &lt;binary&gt;
/// &lt;writer&gt; &lt;runs&gt;</c>, appends the runs and returns True; the
/// runner then exits with the code this sets. False for any other command line.</summary>
function RunStoreWriterIfAsked: Boolean;

implementation

uses
  Winapi.Windows, System.IOUtils, System.StrUtils,
  DebugInfoTypes, DebugTarget, DebugSessionTypes, DebugSession, CodeMap, TD32FileReader, CodePatchMap,
  LineProbes, ZydisApi, SqliteApi, ProfileStore, ProfileSessions, ProfileReference, ProfileScope,
  SourceResolver, TestTempDirs;

const
  SCRATCH_PREFIX   = 'profilestore';
  WRITER_SWITCH    = '--profile-store-writer';
  WRITER_RUNS      = 20;
  WRITER_TIMEOUT   = 180000;
  STOP_TIMEOUT_MS  = 30000;
  MAX_STOPS        = 64;
  MAX_MARK         = 127;
  REFERENCE_ONLY_TABLES: array[0..4] of string = ('type', 'alloc_by_type', 'alloc_by_site', 'heap_snapshot',
    'heap_by_type');
  SHARED_TABLES: array[0..9] of string = ('schema_info', 'session', 'segment', 'method', 'thread', 'sample_stat',
    'sample_tree', 'sample_edge', 'timing_stat', 'timing_tree');

  // The reference profiler's schema, version 4, as ResultSchema.cs holds it
  // (net-android-debugger-profiler, src\NetAndroidProfiler.Core\Store). Used
  // only when that repository is not checked out beside this one; when it is,
  // the test reads the file itself.
  REFERENCE_SCHEMA_V4_SNAPSHOT =
    'CREATE TABLE schema_info (version INTEGER NOT NULL, created_utc TEXT NOT NULL, tool_version TEXT NOT NULL);' +
    'CREATE TABLE session (id TEXT PRIMARY KEY, mode TEXT NOT NULL, state TEXT NOT NULL, package TEXT, ' +
    'device_serial TEXT, started_utc TEXT, duration_ms REAL, trace_file TEXT, total_samples INTEGER, ' +
    'samples_with_stack INTEGER, spec_json TEXT, error TEXT);' +
    'CREATE TABLE segment (id INTEGER PRIMARY KEY, taken_utc TEXT NOT NULL, kind TEXT NOT NULL, ' +
    'events BIGINT NOT NULL DEFAULT 0, note TEXT);' +
    'CREATE TABLE method (id INTEGER PRIMARY KEY, module TEXT NOT NULL, namespace TEXT NOT NULL, ' +
    'type_name TEXT NOT NULL, name TEXT NOT NULL, signature TEXT NOT NULL, full_name TEXT NOT NULL, ' +
    'runtime_method_id INTEGER NOT NULL, is_wait_frame INTEGER NOT NULL DEFAULT 0, ' +
    'token INTEGER NOT NULL DEFAULT 0, source_file TEXT, source_start_line INTEGER, source_end_line INTEGER);' +
    'CREATE INDEX ix_method_module_token ON method(module, token);' +
    'CREATE INDEX ix_method_full_name ON method(full_name);' +
    'CREATE TABLE thread (id INTEGER PRIMARY KEY, os_tid INTEGER NOT NULL, name TEXT, ' +
    'samples INTEGER NOT NULL DEFAULT 0, first_ms REAL, last_ms REAL);' +
    'CREATE TABLE type (id INTEGER PRIMARY KEY, name TEXT NOT NULL, vtable_id INTEGER NOT NULL DEFAULT 0, ' +
    'class_id INTEGER NOT NULL DEFAULT 0);' +
    'CREATE TABLE sample_stat (method_id INTEGER PRIMARY KEY REFERENCES method(id), inclusive INTEGER NOT NULL, ' +
    'exclusive INTEGER NOT NULL, inclusive_cpu INTEGER NOT NULL, exclusive_cpu INTEGER NOT NULL);' +
    'CREATE TABLE sample_tree (id INTEGER PRIMARY KEY, parent_id INTEGER, method_id INTEGER NOT NULL, ' +
    'thread_id INTEGER NOT NULL, depth INTEGER NOT NULL, inclusive INTEGER NOT NULL, exclusive INTEGER NOT NULL, ' +
    'inclusive_cpu INTEGER NOT NULL, exclusive_cpu INTEGER NOT NULL);' +
    'CREATE INDEX ix_sample_tree_parent ON sample_tree(parent_id);' +
    'CREATE INDEX ix_sample_tree_method ON sample_tree(method_id);' +
    'CREATE TABLE sample_edge (caller_method_id INTEGER NOT NULL, callee_method_id INTEGER NOT NULL, ' +
    'samples INTEGER NOT NULL, PRIMARY KEY (caller_method_id, callee_method_id));' +
    'CREATE INDEX ix_sample_edge_callee ON sample_edge(callee_method_id);' +
    'CREATE TABLE timing_stat (method_id INTEGER PRIMARY KEY REFERENCES method(id), calls BIGINT NOT NULL, ' +
    'total_ns BIGINT NOT NULL, self_ns BIGINT NOT NULL, min_ns BIGINT NOT NULL, max_ns BIGINT NOT NULL, ' +
    'exception_leaves INTEGER NOT NULL);' +
    'CREATE TABLE timing_tree (id INTEGER PRIMARY KEY, parent_id INTEGER, method_id INTEGER NOT NULL, ' +
    'thread_id INTEGER NOT NULL, depth INTEGER NOT NULL, calls BIGINT NOT NULL, total_ns BIGINT NOT NULL, ' +
    'self_ns BIGINT NOT NULL);' +
    'CREATE INDEX ix_timing_tree_parent ON timing_tree(parent_id);' +
    'CREATE INDEX ix_timing_tree_method ON timing_tree(method_id);' +
    'CREATE TABLE alloc_by_type (type_id INTEGER PRIMARY KEY REFERENCES type(id), count BIGINT NOT NULL, ' +
    'bytes BIGINT NOT NULL);' +
    'CREATE TABLE alloc_by_site (type_id INTEGER NOT NULL, method_id INTEGER NOT NULL, count BIGINT NOT NULL, ' +
    'bytes BIGINT NOT NULL, PRIMARY KEY (type_id, method_id));' +
    'CREATE TABLE heap_snapshot (id INTEGER PRIMARY KEY, taken_utc TEXT NOT NULL, total_objects BIGINT NOT NULL, ' +
    'total_bytes BIGINT NOT NULL, file TEXT);' +
    'CREATE TABLE heap_by_type (snapshot_id INTEGER NOT NULL REFERENCES heap_snapshot(id), ' +
    'type_id INTEGER NOT NULL REFERENCES type(id), count INTEGER NOT NULL, bytes INTEGER NOT NULL, ' +
    'PRIMARY KEY (snapshot_id, type_id));';

type
  // One routine of a hand-built module: its records are 4 bytes apart, one
  // per line.
  TFakeRoutine = record
    Name: string;
    Start: Cardinal;
    Lines: TArray<Integer>;
  end;

  TFakeTables = class(TInterfacedObject, ILineRecordProvider, IRoutineRangeProvider)
  private
    FLines:    TLineRecordTable;
    FRoutines: TArray<TRoutineRange>;
  public
    constructor Create(const FileName, UnitName: string; const Routines: array of TFakeRoutine);
    function LineRecordTable(out Complete: Boolean): TLineRecordTable;
    function RoutineRanges(out Complete: Boolean): TArray<TRoutineRange>;
  end;

  // Exit code of the program under test, for the live test.
  TExitWatch = class
  public
    Exited: Boolean;
    Code:   Integer;
    procedure HandleExit(ExitCode: Integer);
  end;

{ TFakeTables }

constructor TFakeTables.Create(const FileName, UnitName: string; const Routines: array of TFakeRoutine);
begin
  inherited Create;
  FLines.Files := [Default(TLineRecordFile)];
  FLines.Files[0].Name := FileName;
  FLines.Units := [UnitName];
  for var Routine in Routines do begin
    var Range := Default(TRoutineRange);
    Range.StartRva := Routine.Start;
    Range.EndRva   := Routine.Start + Cardinal(4 * Length(Routine.Lines));
    Range.Name     := Routine.Name;
    Range.UnitName := UnitName;
    FRoutines := FRoutines + [Range];
    for var I := 0 to High(Routine.Lines) do begin
      var Rec := Default(TLineRecord);
      Rec.Rva       := Routine.Start + Cardinal(4 * I);
      Rec.FileIndex := 0;
      Rec.Line      := Routine.Lines[I];
      Rec.UnitIndex := 0;
      FLines.Records := FLines.Records + [Rec];
    end;
  end;
end;

function TFakeTables.LineRecordTable(out Complete: Boolean): TLineRecordTable;
begin
  Complete := True;
  Result := FLines;
end;

function TFakeTables.RoutineRanges(out Complete: Boolean): TArray<TRoutineRange>;
begin
  Complete := True;
  Result := FRoutines;
end;

{ TExitWatch }

procedure TExitWatch.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Code   := ExitCode;
end;

{ helpers }

function Routine(const Name: string; Start: Cardinal; const Lines: TArray<Integer>): TFakeRoutine;
begin
  Result.Name  := Name;
  Result.Start := Start;
  Result.Lines := Lines;
end;

function FakeMap(const ModuleName, FileName, UnitName: string; const Routines: array of TFakeRoutine;
  const ResolveTo: string): TModuleCodeMap;
begin
  var Tables: IInterface := TFakeTables.Create(FileName, UnitName, Routines);
  var Resolver: TCodeMapPathResolver := nil;
  var Target := ResolveTo;
  if Target <> '' then
    Resolver :=
      function(const Name, RecordedPath: string): string
      begin
        Result := Target;
      end;
  Result := TModuleCodeMap.Build(ModuleName, Tables as ILineRecordProvider, Tables as IRoutineRangeProvider, 0,
    $100000, Resolver);
end;

function FakeIdentity(const Name: string; Stamp: Cardinal): TStoreModuleIdentity;
begin
  Result := Default(TStoreModuleIdentity);
  Result.Name          := Name;
  Result.Path          := 'C:\nowhere\' + Name;
  Result.FileSize      := 4096;
  Result.ImageSize     := $100000;
  Result.TimeDateStamp := Stamp;
  Result.Is64          := True;
  Result.SymbolFormats := 'fake';
end;

function AllRecords(Map: TModuleCodeMap): TArray<Cardinal>;
begin
  SetLength(Result, Length(Map.Lines));
  for var I := 0 to High(Map.Lines) do
    Result[I] := Map.Lines[I].Rva;
end;

function RecordsInRoutines(Map: TModuleCodeMap): TArray<Cardinal>;
begin
  Result := nil;
  var List := TList<Cardinal>.Create;
  try
    for var Rec in Map.Lines do
      if Rec.InRoutine then
        List.Add(Rec.Rva);
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

function RvaOfLine(Map: TModuleCodeMap; Line: Integer): Cardinal;
begin
  for var Rec in Map.Lines do
    if Rec.Line = Line then
      Exit(Rec.Rva);
  Assert.Fail(Format('%s has no record on line %d', [Map.ModuleName, Line]));
  Result := 0;
end;

function NewSession(const Id: string = 'test'): TStoreSession;
begin
  Result := Default(TStoreSession);
  Result.Id         := Id;
  Result.Mode       := PROFILE_MODE_COVERAGE;
  Result.State      := 'Ready';
  Result.Package    := 'fixture';
  Result.StartedUtc := ProfileUtcNow;
  Result.SpecJson   := '{"mode":"coverage"}';
end;

function HitsOfLine(Store: TProfileStore; FileId: Int64; Line: Integer; out Found: Boolean): Int64;
begin
  Found := False;
  Result := 0;
  for var Row in Store.LinesOfFile(FileId) do
    if Row.Line = Line then begin
      Found := True;
      Exit(Row.Hits);
    end;
end;

function NoticesOfKind(Store: TProfileStore; const Kind: string): Integer;
begin
  Result := 0;
  for var Item in Store.Notices do
    if Item.Kind = Kind then
      Inc(Result);
end;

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

function TestTargetExe(Is64: Boolean): string;
begin
  Result := TargetDir + BitnessDir(Is64) + '\Debug\TestTarget.exe';
end;

function TestSubjectBpl(Is64: Boolean): string;
begin
  Result := RepoRoot + 'DebuggerTests\TestHost\' + BitnessDir(Is64) + '\Debug\TestSubject.bpl';
end;

function TestPackageBpl(Is64: Boolean): string;
begin
  Result := RepoRoot + 'DebuggerTests\TestPackage\' + BitnessDir(Is64) + '\Debug\TestPackage.bpl';
end;

function RequireFixture(const Path: string): string;
begin
  Assert.IsTrue(FileExists(Path), 'fixture missing at ' + Path + ' -- run build_and_run.bat');
  Result := Path;
end;

var
  // The source files of the fixtures by lowercase name, built at first use.
  GFixtureSources: TDictionary<string, string>;

// Resolves the source files of the fixtures: TestTarget and TestPackage.
function FixtureResolver: TCodeMapPathResolver;
begin
  if GFixtureSources = nil then begin
    GFixtureSources := TDictionary<string, string>.Create;
    for var Dir in [TargetDir, RepoRoot + 'DebuggerTests\TestPackage\'] do
      for var Path in TDirectory.GetFiles(Dir, '*.*', TSearchOption.soTopDirectoryOnly) do
        if MatchText(ExtractFileExt(Path), ['.pas', '.dpr', '.dpk', '.inc']) then
          GFixtureSources.TryAdd(ExtractFileName(Path).ToLowerInvariant, Path);
  end;
  Result :=
    function(const FileName, RecordedPath: string): string
    begin
      if not GFixtureSources.TryGetValue(FileName.ToLowerInvariant, Result) then
        Result := '';
    end;
end;

// The message of the EProfileStoreError an action raises; empty when it
// raises none.
function StoreErrorOf(const Action: TProc): string;
begin
  Result := '';
  try
    Action;
  except
    on E: EProfileStoreError do
      Result := E.Message;
  end;
end;

// The source of the reference profiler, when it is checked out beside this
// repository (or where NAP_PROFILER_ROOT says).
function ReferenceProfilerRoot: string;
begin
  Result := GetEnvironmentVariable('NAP_PROFILER_ROOT').Trim;
  if Result = '' then
    Result := ExpandFileName(RepoRoot + '..\net-android-debugger-profiler');
  Result := IncludeTrailingPathDelimiter(Result);
  if not FileExists(Result + 'src\NetAndroidProfiler.Core\Store\ResultSchema.cs') then
    Result := '';
end;

// Runs a program with no window and its standard output in a file; the text
// written, and False when it did not end in time.
function RunHidden(const CommandLine, OutputFile: string; TimeoutMs: Cardinal; out ExitCode: DWORD): Boolean;
var
  Security: TSecurityAttributes;
  Startup:  TStartupInfo;
  Process:  TProcessInformation;
begin
  ExitCode := DWORD(-1);
  Security := Default(TSecurityAttributes);
  Security.nLength := SizeOf(Security);
  Security.bInheritHandle := True;
  var Output := CreateFile(PChar(OutputFile), GENERIC_WRITE, FILE_SHARE_READ, @Security, CREATE_ALWAYS,
    FILE_ATTRIBUTE_NORMAL, 0);
  Assert.IsTrue(Output <> INVALID_HANDLE_VALUE, 'cannot create ' + OutputFile);
  try
    Startup := Default(TStartupInfo);
    Startup.cb := SizeOf(Startup);
    Startup.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
    Startup.wShowWindow := SW_HIDE;
    Startup.hStdOutput := Output;
    Startup.hStdError := Output;
    Startup.hStdInput := 0;
    var Line := CommandLine;
    UniqueString(Line);
    Assert.IsTrue(CreateProcess(nil, PChar(Line), nil, nil, True, CREATE_NO_WINDOW, nil, nil, Startup, Process),
      'cannot start ' + CommandLine + ': ' + SysErrorMessage(GetLastError));
  finally
    CloseHandle(Output);
  end;
  CloseHandle(Process.hThread);
  try
    Result := WaitForSingleObject(Process.hProcess, TimeoutMs) = WAIT_OBJECT_0;
    if Result then
      GetExitCodeProcess(Process.hProcess, ExitCode)
    else begin
      TerminateProcess(Process.hProcess, 9);
      WaitForSingleObject(Process.hProcess, 5000);
    end;
  finally
    CloseHandle(Process.hProcess);
  end;
end;

// A fixture's code map from its TD32 alone, no resolver: what the two writers
// of the concurrency test build identically.
function Td32Map(const Path: string): TModuleCodeMap;
begin
  var Reader := TTD32FileReader.Create;
  var Keep: IInterface := Reader;
  Reader.LoadFromFile(Path);
  var LineProvider: ILineRecordProvider;
  var RoutineProvider: IRoutineRangeProvider;
  if not TModuleCodeMap.PickProviders([Keep], LineProvider, RoutineProvider) then
    raise Exception.Create(Path + ': no line records with routine ranges');
  Result := TModuleCodeMap.Build(ExtractFileName(Path), LineProvider, RoutineProvider, 0, 0);
end;

// Which records writer W hits in run R of the concurrency test: two thirds of
// them, the same ones for both writers in a run (so that the two update the
// same rows: what an unlocked read-modify-write would lose), plus a few of
// each writer's own.
function WriterHits(Index, Writer, Run: Integer): Boolean;
begin
  Result := ((Index + Run) mod 3 <> 0) or (Index mod 7 = Writer);
end;

// Both writers start appending only once both are ready (a process start and
// a TD32 load take longer than all the runs): each says so with a file beside
// the database and waits for the other's.
procedure WaitForTheOtherWriter(const DbPath: string; Writer: Integer);
begin
  TFile.WriteAllText(Format('%s.ready%d', [DbPath, Writer]), 'ready');
  var Other := Format('%s.ready%d', [DbPath, 1 - Writer]);
  var Deadline := GetTickCount64 + 60000;
  while not FileExists(Other) do begin
    if GetTickCount64 > Deadline then
      raise Exception.Create('the other writer never got ready');
    Sleep(1);
  end;
end;

procedure AppendWriterRuns(const DbPath, BinaryPath: string; Writer, Runs: Integer);
begin
  var Map := Td32Map(BinaryPath);
  try
    var Selected := RecordsInRoutines(Map);
    var Identity := TStoreModuleIdentity.FromFile(BinaryPath, 'td32');
    var Store := TProfileStore.Open(DbPath);
    try
      WaitForTheOtherWriter(DbPath, Writer);
      for var Run := 0 to Runs - 1 do begin
        var Info := Default(TStoreRunInfo);
        Info.ProgramPath := BinaryPath;
        Info.Note := Format('writer %d run %d', [Writer, Run]);
        var RunId := Store.BeginRun(Info);
        var Module := Store.RegisterModule(RunId, Identity, Map, Selected);
        try
          var Hits := TList<Cardinal>.Create;
          try
            for var I := 0 to High(Module.Rvas) do
              if WriterHits(I, Writer, Run) then
                Hits.Add(Module.Rvas[I]);
            Store.AddHits(RunId, Module, Hits.ToArray);
          finally
            Hits.Free;
          end;
          Store.EndRun(RunId, 0, 'Ready');
        finally
          Module.Free;
        end;
        // A run of a real program takes far longer than its writes: without
        // the pause the writer that holds the lock takes it again before the
        // other one's busy handler wakes up, and the two take turns in long
        // stretches instead of run by run.
        Sleep(10);
      end;
    finally
      Store.Free;
    end;
  finally
    Map.Free;
  end;
end;

function RunStoreWriterIfAsked: Boolean;
begin
  Result := (ParamCount = 5) and SameText(ParamStr(1), WRITER_SWITCH);
  if not Result then
    Exit;
  try
    AppendWriterRuns(ParamStr(2), ParamStr(3), StrToInt(ParamStr(4)), StrToInt(ParamStr(5)));
    Writeln('writer done');
    ExitCode := 0;
  except
    on E: Exception do begin
      Writeln('writer failed: ', E.ClassName, ': ', E.Message);
      ExitCode := 3;
    end;
  end;
end;

// A store on disk inside a scratch directory, with the session row.
function NewDiskStore(const Dir: string): TProfileStore;
begin
  Result := TProfileStore.CreateNew(TPath.Combine(Dir, 'session.db'), NewSession('disk'), 'ProfileStoreTests');
end;

// Columns of a table as PRAGMA table_info gives them, one text per column.
function TableColumns(Db: TSqliteDatabase; const Table: string): TArray<string>;
begin
  Result := nil;
  var Query := Db.Prepare('SELECT name, type, "notnull", COALESCE(dflt_value, ''<none>''), pk ' +
    'FROM pragma_table_info(:table) ORDER BY cid');
  try
    Query.BindText(':table', Table);
    while Query.Step do
      Result := Result + [Format('%s %s notnull=%d default=%s pk=%d', [Query.ColumnText(0),
        Query.ColumnText(1).ToUpperInvariant, Query.ColumnInt64(2), Query.ColumnText(3), Query.ColumnInt64(4)])];
  finally
    Query.Free;
  end;
end;

function TableIndexes(Db: TSqliteDatabase; const Table: string): TArray<string>;
begin
  Result := nil;
  var Query := Db.Prepare('SELECT name, sql FROM sqlite_master WHERE type = ''index'' AND tbl_name = :table ' +
    'AND sql IS NOT NULL ORDER BY name');
  try
    Query.BindText(':table', Table);
    while Query.Step do
      Result := Result + [Query.ColumnText(0) + ': ' + Query.ColumnText(1).Replace(' ', '')];
  finally
    Query.Free;
  end;
end;

function TablesOf(Db: TSqliteDatabase): TArray<string>;
begin
  Result := nil;
  var Query := Db.Prepare('SELECT name FROM sqlite_master WHERE type = ''table'' ORDER BY name');
  try
    while Query.Step do
      Result := Result + [Query.ColumnText(0)];
  finally
    Query.Free;
  end;
end;

// The reference's DDL as ResultSchema.cs holds it, and its version.
function ReadReferenceSchema(const Root: string; out Version: Integer): string;
begin
  var Lines := TFile.ReadAllLines(Root + 'src\NetAndroidProfiler.Core\Store\ResultSchema.cs');
  Version := -1;
  var Inside := False;
  var Builder := TStringBuilder.Create;
  try
    for var Line in Lines do begin
      var Text := Line.Trim;
      if Text.StartsWith('public const int Version') then
        Version := StrToIntDef(Text.Substring(Text.IndexOf('=') + 1).Replace(';', '').Trim, -1);
      if not Inside then begin
        Inside := Text.EndsWith('"""') and Text.Contains('CreateScript');
        Continue;
      end;
      if Text.StartsWith('"""') then
        Break;
      Builder.AppendLine(Line);
    end;
    Result := Builder.ToString;
  finally
    Builder.Free;
  end;
end;

{ TProfileStoreTests }

procedure TProfileStoreTests.Setup;
begin
  // docs/TRAPS.md: another test may leave the decoder's load latch pointed at
  // a missing DLL; the reference needs the analysis.
  ZydisResetForTests;
  FProblems := TList<string>.Create;
  PurgeLeftoverTempDirs(SCRATCH_PREFIX);
end;

procedure TProfileStoreTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TProfileStoreTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TProfileStoreTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(Format('%d problem(s): ', [FProblems.Count]) + string.Join(' | ', FProblems.ToArray));
end;

{ 1. the binding }

procedure TProfileStoreTests.Sqlite_BindsTextIntegersBlobsAndNull_AndAMissingLibraryIsReported;
// The runner is a 64-bit program, so this binds the System32 copy only. The
// x86 convention (stdcall) was measured on the SysWOW64 copy and is recorded
// in SqliteApi.pas; no 32-bit consumer of the store exists.
const
  ACCENTED = 'àèéìòù € ✓ 日本';
begin
  var Reason: string;
  Assert.IsTrue(SqliteAvailable(Reason), 'winsqlite3.dll is not usable: ' + Reason);
  Check(SqliteVersion <> '', 'no version reported');
  var Db := TSqliteDatabase.Create(':memory:');
  try
    Db.Execute('CREATE TABLE t (i INTEGER, s TEXT, b BLOB, n TEXT)');
    var Expected: TArray<Int64> := [Low(Int64), -1, 0, Int64(1) shl 40, High(Int64)];
    var Insert := Db.Prepare('INSERT INTO t (i, s, b, n) VALUES (:i, :s, :b, :n)');
    try
      for var Value in Expected do begin
        Insert.BindInt64(':i', Value);
        Insert.BindText(':s', ACCENTED + IntToStr(Value));
        Insert.BindBlob(':b', TBytes.Create(0, 1, 254, 255));
        Insert.BindNull(':n');
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
    var Query := Db.Prepare('SELECT i, s, b, n, length(b) FROM t ORDER BY i');
    try
      var Row := 0;
      while Query.Step do begin
        Check(Query.ColumnInt64(0) = Expected[Row], Format('row %d: %d read back', [Row, Query.ColumnInt64(0)]));
        Check(Query.ColumnText(1) = ACCENTED + IntToStr(Expected[Row]), 'text did not round-trip: ' + Query.ColumnText(1));
        Check(Query.ColumnType(2) = SQLITE_BLOB, 'blob column has another type');
        Check(Query.ColumnInt64(4) = 4, 'blob length');
        Check(Query.ColumnIsNull(3), 'NULL read as a value');
        Inc(Row);
      end;
      Check(Row = 5, Format('%d rows read back', [Row]));
    finally
      Query.Free;
    end;
    // A statement re-bound after a step is reset first.
    var Again := Db.Prepare('SELECT COUNT(*) FROM t WHERE i > :min');
    try
      Again.BindInt64(':min', 0);
      Check(Again.Step and (Again.ColumnInt64(0) = 2), 'count above 0');
      Again.BindInt64(':min', -2);
      Check(Again.Step and (Again.ColumnInt64(0) = 4), 'count above -2 after re-binding');
    finally
      Again.Free;
    end;
    try
      Db.Execute('SELECT * FROM no_such_table');
      Check(False, 'an error was not raised');
    except
      on E: ESqliteError do
        Check(E.Message.Contains('no_such_table'), 'the error does not name the problem: ' + E.Message);
    end;
  finally
    Db.Free;
  end;
  // The "library missing" path, without touching the process-wide binding.
  Check(not SqliteProbeLibrary('no-such-sqlite-library.dll', Reason) and Reason.Contains('no-such-sqlite-library.dll'),
    'a missing library: ' + Reason);
  Check(not SqliteProbeLibrary('kernel32.dll', Reason) and Reason.Contains('does not export'),
    'a library without the functions: ' + Reason);
  Check(SqliteAvailable(Reason), 'probing other libraries changed the binding: ' + Reason);
  AssertNoProblems;
end;

{ 2. the schema }

procedure TProfileStoreTests.InMemory_HasTheSharedAndNativeSchema_AndTheSessionRow;
begin
  var Store := TProfileStore.CreateInMemory(NewSession('mem-1'), 'ProfileStoreTests');
  try
    Check(Store.SharedVersion = PROFILE_SHARED_SCHEMA_VERSION, 'shared version');
    Check(Store.NativeVersion = PROFILE_NATIVE_SCHEMA_VERSION, 'native version');
    Check(Store.Database.ScalarInt64('SELECT version FROM schema_info') = 4, 'schema_info.version is not 4');
    for var Table in SHARED_TABLES do
      Check(Store.Database.TableExists(Table), 'missing shared table ' + Table);
    for var Table in ['native_schema_info', 'run', 'module', 'run_module', 'source_file', 'routine_lines',
      'method_identity', 'module_line', 'coverage_hit', 'coverage_line', 'coverage_method', 'coverage_file',
      'reference', 'notice', 'sample_line', 'line_stat'] do
      Check(Store.Database.TableExists(Table), 'missing native table ' + Table);
    var Row := Store.Session;
    Check((Row.Id = 'mem-1') and (Row.Mode = PROFILE_MODE_COVERAGE) and (Row.State = 'Ready'),
      Format('session row read back as %s/%s/%s', [Row.Id, Row.Mode, Row.State]));
    Store.SetSessionState('Failed', 'because');
    Row := Store.Session;
    Check((Row.State = 'Failed') and (Row.Error = 'because'), 'state change not kept');
    Check(Store.Totals.Lines = 0, 'an empty store has lines');
  finally
    Store.Free;
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.OnDisk_WrittenClosedReopened_ReadsTheSame_AndUsesTheRollbackJournal;
begin
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var Map := FakeMap('a.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [30, 31, 32])], '');
    try
      var Store := NewDiskStore(Dir);
      try
        var RunId := Store.BeginRun(Default(TStoreRunInfo));
        var Module := Store.RegisterModule(RunId, FakeIdentity('a.exe', 1), Map, AllRecords(Map));
        try
          Store.AddHits(RunId, Module, [RvaOfLine(Map, 31)]);
        finally
          Module.Free;
        end;
        Store.EndRun(RunId, 7, 'Ready', 2, 1);
        Store.AddSegment('final', 1, 'run 1');
      finally
        Store.Free;
      end;
      // The journal mode is in the file: rollback, so that a reader that
      // cannot share memory with the writer (the reference viewer) opens it.
      var Header := TFile.ReadAllBytes(TPath.Combine(Dir, 'session.db'));
      Check((Length(Header) > 19) and (Header[18] = 1) and (Header[19] = 1),
        Format('file format bytes %d/%d: not the rollback journal', [Header[18], Header[19]]));
      Check(not FileExists(TPath.Combine(Dir, 'session.db-wal')), 'a WAL file was left behind');

      var Again := TProfileStore.Open(TPath.Combine(Dir, 'session.db'), True);
      try
        var Totals := Again.Totals;
        Check((Totals.Lines = 3) and (Totals.LinesCovered = 1) and (Totals.Runs = 1),
          Format('totals after reopening: %d lines, %d covered, %d runs', [Totals.Lines, Totals.LinesCovered, Totals.Runs]));
        var Runs := Again.Runs;
        Check((Length(Runs) = 1) and Runs[0].HasExitCode and (Runs[0].ExitCode = 7) and (Runs[0].Stops = 2) and
          (Runs[0].SyntheticCalls = 1) and (Runs[0].ServerPid = GetCurrentProcessId), 'the run was not kept');
        Check(Again.CountOf('segment') = 1, 'the segment was not kept');
        Check(Again.ReadOnly, 'opened read-only, the store says otherwise');
        var Refusal := StoreErrorOf(
          procedure
          begin
            Again.SetSessionState('Ready');
          end);
        Check(Refusal.Contains('reading only'), 'a read-only store accepted a write: ' + Refusal);
      finally
        Again.Free;
      end;
    finally
      Map.Free;
    end;
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.SharedTables_MatchTheReferenceProfilersDdl_ColumnByColumn;
// Shared means: the same table names, the same column names, declared types,
// NOT NULL, defaults and primary keys, the same indexes, the same version
// number. The reference's tables this store does not create are named, so
// that a table the reference adds is a decision, not an accident.
begin
  var Root := ReferenceProfilerRoot;
  var Ddl := REFERENCE_SCHEMA_V4_SNAPSHOT;
  var Version := 4;
  var Source := 'the snapshot of version 4 in this test (the reference repository is not checked out)';
  if Root <> '' then begin
    Ddl := ReadReferenceSchema(Root, Version);
    Source := Root + 'src\NetAndroidProfiler.Core\Store\ResultSchema.cs';
  end;
  Check(Version = PROFILE_SHARED_SCHEMA_VERSION, Format('the reference is at schema version %d, this store ' +
    'shares version %d (%s)', [Version, PROFILE_SHARED_SCHEMA_VERSION, Source]));
  var Reference := TSqliteDatabase.Create(':memory:');
  var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
  try
    Reference.Execute(Ddl);
    for var Table in TablesOf(Reference) do begin
      if MatchText(Table, REFERENCE_ONLY_TABLES) then
        Continue;
      if not Store.Database.TableExists(Table) then begin
        Check(False, Format('the reference has table %s and this store does not (%s)', [Table, Source]));
        Continue;
      end;
      var Theirs := string.Join('; ', TableColumns(Reference, Table));
      var Ours := string.Join('; ', TableColumns(Store.Database, Table));
      Check(Theirs = Ours, Format('table %s differs: reference [%s], store [%s]', [Table, Theirs, Ours]));
      var TheirIndexes := string.Join('; ', TableIndexes(Reference, Table));
      var OurIndexes := string.Join('; ', TableIndexes(Store.Database, Table));
      Check(TheirIndexes = OurIndexes, Format('indexes of %s differ: reference [%s], store [%s]',
        [Table, TheirIndexes, OurIndexes]));
    end;
    for var Table in SHARED_TABLES do
      Check(Reference.TableExists(Table), Format('%s is shared here and the reference has no such table', [Table]));
    for var Table in REFERENCE_ONLY_TABLES do
      Check(Reference.TableExists(Table) and not Store.Database.TableExists(Table),
        Format('%s was expected in the reference only', [Table]));
  finally
    Store.Free;
    Reference.Free;
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.ReferenceViewer_ReadsAStoreDatabase_WithItsOwnCode;
// DebuggerTests\ViewerCheck\ViewerCheck.dpr compiles the reference viewer's
// data layer (gui\src\uSessionStore.pas of the reference repository, read in
// place, nothing written there) and reads a database through it.
begin
  var Root := ReferenceProfilerRoot;
  var Checker := RepoRoot + 'DebuggerTests\ViewerCheck\Win64\Debug\ViewerCheck.exe';
  if Root = '' then begin
    Assert.Pass('the reference profiler is not checked out beside this repository (or at NAP_PROFILER_ROOT): ' +
      'its viewer could not be compiled. SharedTables_MatchTheReferenceProfilersDdl_ColumnByColumn still ran.');
    Exit;
  end;
  Assert.IsTrue(FileExists(Checker), 'the reference profiler is at ' + Root + ' but ' + Checker +
    ' was not built: run DebuggerTests\build_viewer_check.bat');
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var Registry := TProfileSessionRegistry.Create(TPath.Combine(Dir, 'sessions'));
    try
      var Info := Registry.CreateSession('viewer', 'TestTarget.exe', PROFILE_MODE_COVERAGE, '{}', 'ProfileStoreTests');
      var Store := Registry.OpenStore(Info.Id);
      try
        var Map := FakeMap('a.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [30, 31, 32])],
          TPath.Combine(Dir, 'Unit1.pas'));
        try
          var RunId := Store.BeginRun(Default(TStoreRunInfo));
          var Module := Store.RegisterModule(RunId, FakeIdentity('a.exe', 1), Map, AllRecords(Map));
          try
            Store.AddHits(RunId, Module, [RvaOfLine(Map, 31)]);
          finally
            Module.Free;
          end;
          Store.AddSegment('final', 1, '');
        finally
          Map.Free;
        end;
      finally
        Store.Free;
      end;
      var OutputFile := TPath.Combine(Dir, 'viewer.txt');
      var ExitCode: DWORD;
      Assert.IsTrue(RunHidden(Format('"%s" "%s" "%s"', [Checker, Info.DatabasePath, Registry.Root]), OutputFile,
        60000, ExitCode), 'the viewer check did not end');
      var Output := TFile.ReadAllText(OutputFile);
      Check(ExitCode = 0, Format('the viewer''s code failed (exit code %d): %s', [ExitCode, Output]));
      for var Expected in ['schema=4', 'state=Ready', 'package=TestTarget.exe', 'segments=1', 'methods=1',
        'method1=Unit1.TForm1.FormCreate', 'found=TRUE', 'anysource=TRUE',
        'session=' + Info.Id + '|Coverage|viewer|TestTarget.exe', 'archives=0'] do
        Check(Output.Contains(Expected), Format('the viewer did not read "%s": %s', [Expected, Output]));
      // What the viewer cannot do yet, pinned so that a change on either side
      // is seen: it knows no Coverage mode, so it has no report to open.
      Check(Output.Contains('mode=Unknown') and Output.Contains('This session has no results to report'),
        'the viewer now reads coverage sessions: update this test and docs/DAP_DEBUGGER_ARCHITECTURE.md: ' + Output);
    finally
      Registry.Free;
    end;
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.NewerSchema_IsRefused_AndADatabaseOfTheReferenceProfilerToo;
begin
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var Path := TPath.Combine(Dir, 'session.db');
    NewDiskStore(Dir).Free;
    for var Table in ['schema_info', 'native_schema_info'] do begin
      var Db := TSqliteDatabase.Create(Path);
      try
        Db.Execute('UPDATE ' + Table + ' SET version = version + 1');
      finally
        Db.Free;
      end;
      for var ReadOnly in [False, True] do begin
        var AsReadOnly := ReadOnly;
        var Refusal := StoreErrorOf(
          procedure
          begin
            TProfileStore.Open(Path, AsReadOnly).Free;
          end);
        Check(Refusal.Contains('Open it with a newer debugger') and Refusal.Contains('version'),
          Format('a newer %s (read-only: %s): "%s"', [Table, BoolToStr(ReadOnly, True), Refusal]));
      end;
      Db := TSqliteDatabase.Create(Path);
      try
        Db.Execute('UPDATE ' + Table + ' SET version = version - 1');
      finally
        Db.Free;
      end;
      TProfileStore.Open(Path).Free;
    end;

    // A database of the reference profiler: the shared tables and nothing else.
    var Foreign := TPath.Combine(Dir, 'foreign.db');
    var Db := TSqliteDatabase.Create(Foreign);
    try
      Db.Execute(REFERENCE_SCHEMA_V4_SNAPSHOT);
      Db.Execute('INSERT INTO schema_info VALUES (4, ''2026-01-01'', ''net-android 1.0'')');
    finally
      Db.Free;
    end;
    var Refusal := StoreErrorOf(
      procedure
      begin
        TProfileStore.Open(Foreign, True).Free;
      end);
    Check(Refusal.Contains('not written by this debugger') and Refusal.Contains('net-android 1.0'),
      'a database of the reference profiler: "' + Refusal + '"');
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

{ 3. source identity }

procedure TProfileStoreTests.SameNameDifferentFiles_AreKeptApart_ByPathByLinesAndByName;
// Module A and module B each have a Unit1.pas of unit Unit1 with a routine
// TForm1.FormCreate, on different lines: two different files. Module C has
// A's Unit1.pas again (the same unit in another binary). Module D's Unit1.pas
// shares no routine with A's.
type
  TCase = (ByTwoPaths, ByOnePath, ByName);
const
  CASE_NAMES: array[TCase] of string = ('resolved to two paths', 'resolved to ONE path', 'not resolved');
begin
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var PathA := TPath.Combine(Dir, 'a\Unit1.pas');
    var PathB := TPath.Combine(Dir, 'b\Unit1.pas');
    for var Path in [PathA, PathB] do begin
      TDirectory.CreateDirectory(ExtractFileDir(Path));
      var Text := TStringBuilder.Create;
      try
        for var I := 1 to 60 do
          Text.AppendLine(Format('// %s line %d', [Path, I]));
        TFile.WriteAllText(Path, Text.ToString);
      finally
        Text.Free;
      end;
    end;
    for var Kind := Low(TCase) to High(TCase) do begin
      var Shown := CASE_NAMES[Kind];
      var ForA := '';
      var ForB := '';
      if Kind <> ByName then
        ForA := PathA;
      if Kind = ByTwoPaths then
        ForB := PathB
      else if Kind = ByOnePath then
        ForB := PathA;
      var MapA := FakeMap('a.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [30, 31, 32, 34]),
        Routine('Foo', $1100, [40, 41, 42])], ForA);
      var MapB := FakeMap('b.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $2000, [28, 29, 31]),
        Routine('Bar', $2100, [50, 51])], ForB);
      var MapC := FakeMap('c.bpl', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $3000, [30, 31, 32, 34]),
        Routine('Foo', $3100, [40, 41, 42])], ForA);
      var MapD := FakeMap('d.exe', 'Unit1.pas', 'Unit1', [Routine('Baz', $4000, [10, 11])], '');
      var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
      try
        var RunId := Store.BeginRun(Default(TStoreRunInfo));
        var A := Store.RegisterModule(RunId, FakeIdentity('a.exe', 1), MapA, AllRecords(MapA));
        var B := Store.RegisterModule(RunId, FakeIdentity('b.exe', 2), MapB, AllRecords(MapB));
        var C := Store.RegisterModule(RunId, FakeIdentity('c.bpl', 3), MapC, AllRecords(MapC));
        try
          // Line 30 runs in A only; line 31 runs in B only.
          Store.AddHits(RunId, A, [RvaOfLine(MapA, 30)]);
          Store.AddHits(RunId, B, [RvaOfLine(MapB, 31)]);
          var Files := Store.FindSourceFiles('Unit1.pas');
          Check(Length(Files) = 2, Format('%s: %d source files named Unit1.pas, expected 2', [Shown, Length(Files)]));
          if Length(Files) = 2 then begin
            var Found: Boolean;
            Check(HitsOfLine(Store, Files[0].Id, 30, Found) = 1, Shown + ': line 30 of A''s file did not run');
            Check(HitsOfLine(Store, Files[0].Id, 31, Found) = 0, Shown + ': B''s hit on line 31 reached A''s file');
            Check(HitsOfLine(Store, Files[1].Id, 31, Found) = 1, Shown + ': line 31 of B''s file did not run');
            Check((HitsOfLine(Store, Files[1].Id, 30, Found) = 0) and not Found,
              Shown + ': B''s file has a line 30 or A''s hit reached it');
            // C is A's file in another binary: merged, never a third row.
            Check(HitsOfLine(Store, Files[0].Id, 40, Found) = 0, Shown + ': line 40');
          end;
          var Conflicts := NoticesOfKind(Store, NOTICE_IDENTITY_CONFLICT);
          if Kind = ByTwoPaths then
            Check(Conflicts = 0, Format('%s: %d conflicts noticed where the paths tell the files apart',
              [Shown, Conflicts]))
          else
            Check(Conflicts = 1, Format('%s: %d conflicts noticed, expected the one of B', [Shown, Conflicts]));
          // D: known by name only, and no routine in common with any of them.
          Store.RegisterModule(RunId, FakeIdentity('d.exe', 4), MapD, AllRecords(MapD)).Free;
          var Count := Length(Store.FindSourceFiles('Unit1.pas'));
          Check(Count = 3, Format('%s: D''s Unit1.pas, which shares nothing with the others, was merged (%d files)',
            [Shown, Count]));
        finally
          C.Free;
          B.Free;
          A.Free;
        end;
      finally
        Store.Free;
        MapD.Free;
        MapC.Free;
        MapB.Free;
        MapA.Free;
      end;
    end;
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.RebuiltModule_IsAnotherModule_AndMeetsTheOldBuildAtSourceLines;
// The same program built three times between runs: twice from the same
// source (another time stamp each), then from a source with a line inserted
// above FormCreate.
begin
  var MapV1 := FakeMap('p.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [30, 31, 32])], '');
  var MapV2 := FakeMap('p.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1800, [30, 31, 32])], '');
  var MapV3 := FakeMap('p.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [31, 32, 33])], '');
  var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
  try
    var Run1 := Store.BeginRun(Default(TStoreRunInfo));
    var V1 := Store.RegisterModule(Run1, FakeIdentity('p.exe', 100), MapV1, AllRecords(MapV1));
    Store.AddHits(Run1, V1, [RvaOfLine(MapV1, 30)]);
    var Run2 := Store.BeginRun(Default(TStoreRunInfo));
    var V2 := Store.RegisterModule(Run2, FakeIdentity('p.exe', 200), MapV2, AllRecords(MapV2));
    Store.AddHits(Run2, V2, [RvaOfLine(MapV2, 30), RvaOfLine(MapV2, 31)]);
    var Run3 := Store.BeginRun(Default(TStoreRunInfo));
    var V3 := Store.RegisterModule(Run3, FakeIdentity('p.exe', 300), MapV3, AllRecords(MapV3));
    Store.AddHits(Run3, V3, [RvaOfLine(MapV3, 33)]);
    try
      Check(Store.CountOf('module') = 3, Format('%d module rows for three builds', [Store.CountOf('module')]));
      Check(V1.ModuleId <> V2.ModuleId, 'two builds share a module row');
      Check(Store.Database.ScalarInt64('SELECT COUNT(*) FROM coverage_hit') = 4, 'hits by (module, RVA)');
      var Files := Store.FindSourceFiles('Unit1.pas');
      Check(Length(Files) = 2, Format('%d files: the two builds of one source are one file, the edited source ' +
        'another', [Length(Files)]));
      if Length(Files) = 2 then begin
        var Found: Boolean;
        Check(HitsOfLine(Store, Files[0].Id, 30, Found) = 2, 'line 30 ran in both builds: 2 runs');
        Check(HitsOfLine(Store, Files[0].Id, 31, Found) = 1, 'line 31 ran in the second build');
        Check((HitsOfLine(Store, Files[0].Id, 33, Found) = 0) and not Found, 'the edited build''s line 33 ' +
          'reached the old file');
        Check(HitsOfLine(Store, Files[1].Id, 33, Found) = 1, 'line 33 of the edited source');
        Check(Files[1].ConflictOf = Files[0].Id, 'the edited source does not say what it was kept apart from');
      end;
      Check(NoticesOfKind(Store, NOTICE_IDENTITY_CONFLICT) = 1, 'the edited source was not noticed');
      Check(Length(Store.Summary(cskModule)) = 3, 'a summary by module does not list the three builds');
    finally
      V3.Free;
      V2.Free;
      V1.Free;
    end;
  finally
    Store.Free;
    MapV3.Free;
    MapV2.Free;
    MapV1.Free;
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.SameUnitsCompiledForBothBitnesses_AreOneFileEach_TheRoutinesThatDifferReported;
// TestSubject.bpl for x64 and for x86, one session: the same fourteen units
// from the same files. The two compilers give a routine or two other line
// records (measured: a record on the first line of a routine, one more inside
// a nested try); the other routines agree. One file per unit, and the routines
// that differ named, not a file split in two.
begin
  var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
  try
    var Options := Default(TReferenceOptions);
    Options.Binaries := [RequireFixture(TestSubjectBpl(True)), RequireFixture(TestSubjectBpl(False))];
    Options.Resolver := FixtureResolver();
    var ScopeOptions := Default(TProfileScopeOptions);
    ScopeOptions.SourceRoot := TargetDir;
    Options.Scope := ScopeOptions;
    for var Report in AddReferenceToStore(Store, Options) do
      Check(Report.Selected > 0, ExtractFileName(Report.Path) + ': nothing selected: ' + Report.WhyNot);
    Check(NoticesOfKind(Store, NOTICE_IDENTITY_CONFLICT) = 0, 'a unit of the two bitnesses was split in two');
    var Names := TDictionary<string, Integer>.Create;
    try
      for var SourceFile in Store.SourceFiles do begin
        var Count := 0;
        Names.TryGetValue(SourceFile.Name.ToLowerInvariant, Count);
        Names.AddOrSetValue(SourceFile.Name.ToLowerInvariant, Count + 1);
      end;
      for var Pair in Names do
        Check(Pair.Value = 1, Format('%s is %d files of the session', [Pair.Key, Pair.Value]));
      Check(Names.ContainsKey('testtargetcore.pas'), 'TestTargetCore.pas is not in the session');
    finally
      Names.Free;
    end;
    for var Item in Store.Notices do
      if Item.Kind = NOTICE_LINES_DIFFER then
        Check(Item.Detail.Contains('has lines') and Item.Detail.Contains('in the session'),
          'a notice of routines that differ does not name them: ' + Item.Detail);
  finally
    Store.Free;
  end;
  AssertNoProblems;
end;

{ 4. hits }

procedure TProfileStoreTests.Hits_CountOncePerRun_ExactCountsAreDeltas_StrayAddressesApart;
begin
  var Map := FakeMap('a.exe', 'Unit1.pas', 'Unit1', [Routine('TForm1.FormCreate', $1000, [30, 31, 31, 32])], '');
  var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
  try
    var Run1 := Store.BeginRun(Default(TStoreRunInfo));
    var Module := Store.RegisterModule(Run1, FakeIdentity('a.exe', 1), Map, AllRecords(Map));
    try
      var FileId := Store.FindSourceFiles('Unit1.pas')[0].Id;
      var Line30 := RvaOfLine(Map, 30);
      // Line 31 has two records, at $1004 and $1008.
      // One-shots: a snapshot and the final write of one run pass the same set.
      var First := Store.AddHits(Run1, Module, [Line30, $1004]);
      var Second := Store.AddHits(Run1, Module, [Line30, $1004, $1008]);
      Check((First.NewlyRan = 2) and (Second.NewlyRan = 1) and (Second.Accepted = 3),
        Format('newly ran: %d then %d', [First.NewlyRan, Second.NewlyRan]));
      var Found: Boolean;
      Check(HitsOfLine(Store, FileId, 30, Found) = 1, 'a one-shot written twice in a run counted twice');
      var Rows := Store.LinesOfFile(FileId);
      for var Row in Rows do
        if Row.Line = 31 then
          Check((Row.Records = 2) and (Row.RecordsRan = 2) and (Row.Hits = 2) and not Row.HitsExact,
            Format('line 31: %d records, %d ran, %d hits, exact %s', [Row.Records, Row.RecordsRan, Row.Hits,
            BoolToStr(Row.HitsExact, True)]));
      var Run2 := Store.BeginRun(Default(TStoreRunInfo));
      Store.AddHits(Run2, Module, [Line30]);
      Check(HitsOfLine(Store, FileId, 30, Found) = 2, 'a second run did not add its one-shot');
      Check(not Store.Totals.AllHitsExact, 'one-shot hits reported as exact');

      // Exact counts are cumulative over a run; what is written is the delta.
      Store.ClearHits;
      Check(Store.Totals.LinesCovered = 0, 'a clear left lines covered');
      var Run3 := Store.BeginRun(Default(TStoreRunInfo));
      Store.AddHits(Run3, Module, [Line30], [3]);
      Store.AddHits(Run3, Module, [Line30], [5]);
      Check(HitsOfLine(Store, FileId, 30, Found) = 5, 'exact counts were added, not taken as cumulative');
      var Run4 := Store.BeginRun(Default(TStoreRunInfo));
      Store.AddHits(Run4, Module, [Line30], [2]);
      Check(HitsOfLine(Store, FileId, 30, Found) = 7, 'a second run''s count was not added');
      Check(Store.Totals.AllHitsExact, 'exact counts reported as "at least"');
      var Calls := Store.Summary(cskRoutine);
      Check((Length(Calls) = 1) and (Calls[0].Calls = 7) and Calls[0].CallsExact,
        'the entry line''s count is not the routine''s calls');

      // An address that is no registered record: counted apart, never a line.
      var Stray := Store.AddHits(Run4, Module, [$1002, $9000]);
      Check((Stray.Unmatched = 2) and (Stray.Accepted = 0), Format('%d unmatched', [Stray.Unmatched]));
      Check(Store.Database.ScalarInt64('SELECT unmatched_hits FROM module') = 2, 'not counted on the module');
      Check(NoticesOfKind(Store, NOTICE_UNMATCHED_HITS) = 1, 'not noticed');
    finally
      Module.Free;
    end;
  finally
    Store.Free;
    Map.Free;
  end;
  AssertNoProblems;
end;

{ 5. accumulation }

procedure TProfileStoreTests.TwoFixtureBinariesSharingUnits_AccumulateIntoOneSession;
// TestTarget.exe links the subject units; TestSubject.bpl contains the same
// units, compiled from the same files. Run 1 executes the first half of the
// routines of TestTargetCore.pas in the executable, run 2 the second half in
// the package. One session: one TestTargetCore.pas, lines covered = the union.
begin
  for var Is64 in [False, True] do begin
    var Caption := BitnessDir(Is64);
    var Resolver := FixtureResolver();
    var Exe := TReferenceBinary.Read(RequireFixture(TestTargetExe(Is64)), Resolver);
    var Bpl := TReferenceBinary.Read(RequireFixture(TestSubjectBpl(Is64)), Resolver);
    var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
    try
      Assert.IsTrue(Exe.Measurable and Bpl.Measurable, Caption + ': ' + Exe.WhyNot + Bpl.WhyNot);
      // What a collector with the source root as its scope would arm.
      var ScopeOptions := Default(TProfileScopeOptions);
      ScopeOptions.SourceRoot := TargetDir;
      var Scope := TProfileScope.Create(ScopeOptions);
      try
        var Expected := TDictionary<Integer, Boolean>.Create;
        try
          var Hit := 0;
          for var Pass := 0 to 1 do begin
            var Binary := Exe;
            if Pass = 1 then
              Binary := Bpl;
            var Selected := Binary.Select(Scope);
            var Info := Default(TStoreRunInfo);
            Info.ProgramPath := Binary.Path;
            var RunId := Store.BeginRun(Info);
            var Module := Store.RegisterModule(RunId, Binary.Identity, Binary.Map, Selected);
            try
              // Half of the routines of TestTargetCore.pas, by position in the
              // map: the first half in the executable, the second in the package.
              var Hits := TList<Cardinal>.Create;
              try
                var Core := Binary.Map.FindFiles('TestTargetCore.pas');
                var Routines := TList<Integer>.Create;
                try
                  for var I := 0 to High(Binary.Map.Routines) do
                    if (Binary.Map.Routines[I].LineCount > 0) and
                       MatchText(Binary.Map.Files[Binary.Map.Lines[Binary.Map.Routines[I].FirstLine].FileIndex].Name,
                         ['TestTargetCore.pas']) then
                      Routines.Add(I);
                  var Half := Routines.Count div 2;
                  for var K := 0 to Routines.Count - 1 do begin
                    if (K < Half) <> (Pass = 0) then
                      Continue;
                    var R := Binary.Map.Routines[Routines[K]];
                    for var L := R.FirstLine to R.FirstLine + R.LineCount - 1 do
                      if Module.IndexOf(Binary.Map.Lines[L].Rva) >= 0 then begin
                        Hits.Add(Binary.Map.Lines[L].Rva);
                        if Length(Core) > 0 then
                          for var F in Core do
                            if Binary.Map.Lines[L].FileIndex = F then
                              Expected.AddOrSetValue(Binary.Map.Lines[L].Line, True);
                      end;
                  end;
                finally
                  Routines.Free;
                end;
                Inc(Hit, Hits.Count);
                Store.AddHits(RunId, Module, Hits.ToArray);
              finally
                Hits.Free;
              end;
              Store.EndRun(RunId, 0, 'Ready');
            finally
              Module.Free;
            end;
          end;
          Check(Hit > 100, Format('%s: only %d records hit', [Caption, Hit]));
          var Files := Store.FindSourceFiles('TestTargetCore.pas');
          Check(Length(Files) = 1, Format('%s: %d files named TestTargetCore.pas: the unit of two binaries was ' +
            'not merged', [Caption, Length(Files)]));
          Check(NoticesOfKind(Store, NOTICE_IDENTITY_CONFLICT) = 0, Caption + ': the two binaries disagree on the ' +
            'lines of a routine (assumption 18)');
          if Length(Files) = 1 then begin
            var Covered := 0;
            for var Row in Store.LinesOfFile(Files[0].Id) do
              if Row.Hits > 0 then begin
                Inc(Covered);
                Check(Expected.ContainsKey(Row.Line), Format('%s: line %d covered and run by no binary', [Caption, Row.Line]));
              end;
            Check(Covered = Expected.Count, Format('%s: %d lines covered, expected the union of both runs: %d',
              [Caption, Covered, Expected.Count]));
          end;
          var Totals := Store.Totals;
          Check(Totals.Runs = 2, Caption + ': runs');
          Check(Length(Store.Summary(cskModule)) = 2, Caption + ': modules');
          Check(Totals.MeasuredOnlyLines = Totals.Lines, Caption + ': without a reference every line is measured');
        finally
          Expected.Free;
        end;
      finally
        Scope.Free;
      end;
    finally
      Store.Free;
      Bpl.Free;
      Exe.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.TwoProcessesAppendingToOneSession_LoseNothing;
// This process and a second one (this runner, hidden) each append WRITER_RUNS
// runs to one session database at the same time: the same module registered
// in every run, overlapping sets of hits. Every hit of every run must be in
// the database at the end, and the database must be intact.
begin
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var Binary := RequireFixture(TestTargetExe(True));
    var DbPath := TPath.Combine(Dir, 'session.db');
    NewDiskStore(Dir).Free;
    var OutputFile := TPath.Combine(Dir, 'writer.txt');
    var Security := Default(TSecurityAttributes);
    Security.nLength := SizeOf(Security);
    Security.bInheritHandle := True;
    var Output := CreateFile(PChar(OutputFile), GENERIC_WRITE, FILE_SHARE_READ, @Security, CREATE_ALWAYS,
      FILE_ATTRIBUTE_NORMAL, 0);
    Assert.IsTrue(Output <> INVALID_HANDLE_VALUE, 'cannot create ' + OutputFile);
    var Startup := Default(TStartupInfo);
    Startup.cb := SizeOf(Startup);
    Startup.dwFlags := STARTF_USESTDHANDLES or STARTF_USESHOWWINDOW;
    Startup.wShowWindow := SW_HIDE;
    Startup.hStdOutput := Output;
    Startup.hStdError := Output;
    var Line := Format('"%s" %s "%s" "%s" 1 %d', [ParamStr(0), WRITER_SWITCH, DbPath, Binary, WRITER_RUNS]);
    UniqueString(Line);
    var Process: TProcessInformation;
    var Started := CreateProcess(nil, PChar(Line), nil, nil, True, CREATE_NO_WINDOW, nil, nil, Startup, Process);
    CloseHandle(Output);
    Assert.IsTrue(Started, 'the second writer did not start: ' + SysErrorMessage(GetLastError));
    CloseHandle(Process.hThread);
    try
      // This process is writer 0, at the same time.
      AppendWriterRuns(DbPath, Binary, 0, WRITER_RUNS);
      Assert.IsTrue(WaitForSingleObject(Process.hProcess, WRITER_TIMEOUT) = WAIT_OBJECT_0,
        'the second writer did not end');
      var ExitCode: DWORD;
      GetExitCodeProcess(Process.hProcess, ExitCode);
      Check(ExitCode = 0, Format('the second writer failed (exit code %d): %s', [ExitCode,
        TFile.ReadAllText(OutputFile)]));
    finally
      CloseHandle(Process.hProcess);
    end;

    var Map := Td32Map(Binary);
    var Store := TProfileStore.Open(DbPath, True);
    try
      var Selected := RecordsInRoutines(Map);
      Check(Store.Database.ScalarText('PRAGMA integrity_check') = 'ok', 'the database is damaged');
      Check(Store.CountOf('run') = 2 * WRITER_RUNS, Format('%d runs, expected %d', [Store.CountOf('run'),
        2 * WRITER_RUNS]));
      Check(Store.CountOf('module') = 1, Format('%d module rows for one binary', [Store.CountOf('module')]));
      Check(Store.CountOf('run_module') = 2 * WRITER_RUNS, 'a run lost its module');
      var Pids := Store.Database.ScalarInt64('SELECT COUNT(DISTINCT server_pid) FROM run');
      Check(Pids = 2, Format('the runs were written by %d processes', [Pids]));
      // The two really wrote at the same time: in the order the runs were
      // started, the process changes more than once (one after the other
      // would change it exactly once, and prove nothing about the lock).
      var Switches := 0;
      var Last: Cardinal := 0;
      for var Run in Store.Runs do begin
        if (Last <> 0) and (Run.ServerPid <> Last) then
          Inc(Switches);
        Last := Run.ServerPid;
      end;
      Check(Switches >= 3, Format('the two writers interleaved only %d times: they did not run concurrently',
        [Switches]));
      // Expected hits per record, and their sum.
      var ExpectedSum: Int64 := 0;
      var Wrong := 0;
      var Query := Store.Database.Prepare('SELECT hits FROM coverage_hit WHERE rva = :rva');
      try
        for var I := 0 to High(Selected) do begin
          var Expected := 0;
          for var Writer := 0 to 1 do
            for var Run := 0 to WRITER_RUNS - 1 do
              if WriterHits(I, Writer, Run) then
                Inc(Expected);
          Inc(ExpectedSum, Expected);
          Query.BindInt64(':rva', Selected[I]);
          var Actual: Int64 := 0;
          if Query.Step then
            Actual := Query.ColumnInt64(0);
          if Actual <> Expected then
            Inc(Wrong);
        end;
      finally
        Query.Free;
      end;
      Check(Wrong = 0, Format('%d records of %d have a wrong hit count: an update was lost', [Wrong, Length(Selected)]));
      var Stored := Store.Database.ScalarInt64('SELECT SUM(hits) FROM coverage_hit');
      Check(Stored = ExpectedSum, Format('%d hits stored, %d written', [Stored, ExpectedSum]));
      var Lines := Store.Database.ScalarInt64('SELECT SUM(hits) FROM coverage_line');
      Check(Lines = ExpectedSum, Format('the lines hold %d hits, the records %d', [Lines, ExpectedSum]));
    finally
      Store.Free;
      Map.Free;
    end;
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

{ 6. the reference }

procedure TProfileStoreTests.ReferenceUnitNoMeasuredModuleContains_IsLinesWithZeroHits;
// The reference: TestSubject.bpl and TestPackage.bpl. The measured module:
// TestTarget.exe, every line it has run. TestPkgUnit.pas is in no measured
// module: all its lines are in the total, with zero hits. So are the lines of
// the subject units the executable's linker dropped.
begin
  for var Is64 in [False, True] do begin
    var Caption := BitnessDir(Is64);
    var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
    try
      var Options := Default(TReferenceOptions);
      Options.Binaries := [RequireFixture(TestSubjectBpl(Is64)), RequireFixture(TestPackageBpl(Is64))];
      Options.Resolver := FixtureResolver();
      var Reports := AddReferenceToStore(Store, Options);
      for var Report in Reports do
        Check((Report.WhyNot = '') and (Report.Selected > 0), Format('%s: %s was not added: %s',
          [Caption, ExtractFileName(Report.Path), Report.WhyNot]));
      Check(Store.HasReference, Caption + ': no reference recorded');
      var Before := Store.Totals;
      Check(Before.Lines = Before.ReferenceLines, Caption + ': lines that do not come from the reference');

      // The measured executable, scoped by the reference's files.
      var Exe := TReferenceBinary.Read(TestTargetExe(Is64), Options.Resolver);
      try
        var ScopeOptions := Default(TProfileScopeOptions);
        ScopeOptions.HasReferenceFiles := True;
        ScopeOptions.ReferenceFiles := Store.ReferenceFiles;
        var Scope := TProfileScope.Create(ScopeOptions);
        try
          var Selected := Exe.Select(Scope);
          var RunId := Store.BeginRun(Default(TStoreRunInfo));
          var Module := Store.RegisterModule(RunId, Exe.Identity, Exe.Map, Selected);
          try
            Store.AddHits(RunId, Module, Module.Rvas);
          finally
            Module.Free;
          end;
        finally
          Scope.Free;
        end;
      finally
        Exe.Free;
      end;

      var Totals := Store.Totals;
      Check(Totals.Lines = Before.Lines, Format('%s: the executable changed the total (%d -> %d): it has lines ' +
        'in the reference''s files that the reference has not', [Caption, Before.Lines, Totals.Lines]));
      Check((Totals.LinesCovered > 0) and (Totals.LinesCovered < Totals.Lines), Format('%s: %d of %d covered',
        [Caption, Totals.LinesCovered, Totals.Lines]));
      var Package := Store.FindSourceFiles('TestPkgUnit.pas');
      Check(Length(Package) = 1, Caption + ': TestPkgUnit.pas is not a file of the session');
      if Length(Package) = 1 then begin
        var Rows := Store.LinesOfFile(Package[0].Id);
        Check(Length(Rows) > 0, Caption + ': TestPkgUnit.pas has no lines');
        for var Row in Rows do
          Check((Row.Hits = 0) and Row.FromReference and not Row.FromMeasured,
            Format('%s: TestPkgUnit.pas line %d: %d hits, reference %s, measured %s', [Caption, Row.Line, Row.Hits,
            BoolToStr(Row.FromReference, True), BoolToStr(Row.FromMeasured, True)]));
        var Found := False;
        for var Row in Store.Summary(cskFile) do
          if Row.Name.EndsWith('TestPkgUnit.pas', True) then begin
            Found := True;
            Check((Row.LinesCovered = 0) and (Row.Lines = Length(Rows)), Caption + ': the file summary');
          end;
        Check(Found, Caption + ': the file summary does not list TestPkgUnit.pas');
      end;
      // Lines of the subject units that only the package has: the routines
      // the executable's linker dropped.
      var Dropped := Store.Database.ScalarInt64('SELECT COUNT(*) FROM (SELECT source_file_id, line FROM ' +
        'coverage_line GROUP BY source_file_id, line HAVING MAX(from_measured) = 0)');
      var Uncovered := Totals.Lines - Totals.LinesCovered;
      Check(Uncovered = Dropped, Format('%s: %d lines uncovered, %d lines no measured module has: every line of ' +
        'the executable ran, so they must be the same', [Caption, Uncovered, Dropped]));

      // Tests that load the project as a runtime package measure the
      // reference binary itself: the same module identity, registered again
      // as measured. No new module, and its lines become measured lines.
      var PackageBinary := TReferenceBinary.Read(TestSubjectBpl(Is64), Options.Resolver);
      try
        var ScopeOptions := Default(TProfileScopeOptions);
        ScopeOptions.HasReferenceFiles := True;
        ScopeOptions.ReferenceFiles := Store.ReferenceFiles;
        var Scope := TProfileScope.Create(ScopeOptions);
        try
          var Modules := Store.CountOf('module');
          var RunId := Store.BeginRun(Default(TStoreRunInfo));
          Store.RegisterModule(RunId, PackageBinary.Identity, PackageBinary.Map, PackageBinary.Select(Scope)).Free;
          Check(Store.CountOf('module') = Modules, Caption + ': the measured package is a new module row');
        finally
          Scope.Free;
        end;
      finally
        PackageBinary.Free;
      end;
      // Lines of TestSubject.bpl (TestPackage.bpl, the other reference
      // binary, is still measured by nobody).
      var OnlyReference := Store.Database.ScalarText('SELECT group_concat(name || '':'' || line, '' '') FROM ' +
        '(SELECT sf.name, cl.line FROM coverage_line cl JOIN source_file sf ON sf.id = cl.source_file_id ' +
        'WHERE EXISTS (SELECT 1 FROM module_line ml JOIN module md ON md.id = ml.module_id WHERE ' +
        'md.name = ''TestSubject.bpl'' AND ml.source_file_id = cl.source_file_id AND ml.line = cl.line) ' +
        'GROUP BY cl.source_file_id, cl.line HAVING MAX(cl.from_measured) = 0)');
      Check(OnlyReference = '', Format('%s: lines of the package are still the reference''s only after the ' +
        'package itself was measured: %s', [Caption, OnlyReference]));
    finally
      Store.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TProfileStoreTests.ReferenceBuiltFromChangedSources_IsReported;
// TestPackage.bpl with a copy of its source beside it: older than the binary
// (nothing to report), newer than the binary, and cut short so that line
// records of the unit lie past its end.
type
  TState = (Unchanged, Newer, CutShort);
const
  STATE_NAMES: array[TState] of string = ('unchanged', 'newer than the binary', 'cut short');
  EXPECTED_STALENESS: array[TState] of string = ('0/0/0', '1/1/0', '1/0/1');
begin
  var Binary := RequireFixture(TestPackageBpl(True));
  var Original := RepoRoot + 'DebuggerTests\TestPackage\TestPkgUnit.pas';
  RequireFixture(Original);
  for var State := Low(TState) to High(TState) do begin
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    try
      var Source := TPath.Combine(Dir, 'TestPkgUnit.pas');
      TFile.Copy(Original, Source);
      var Built := TFile.GetLastWriteTimeUtc(Binary);
      case State of
        Unchanged: TFile.SetLastWriteTimeUtc(Source, Built - 1 / 24);
        Newer:     TFile.SetLastWriteTimeUtc(Source, Built + 1 / 24);
        CutShort: begin
          var Lines := TFile.ReadAllLines(Source);
          TFile.WriteAllLines(Source, Copy(Lines, 0, 5));
          TFile.SetLastWriteTimeUtc(Source, Built - 1 / 24);
        end;
      end;
      var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
      try
        var Options := Default(TReferenceOptions);
        Options.Binaries := [Binary];
        Options.Resolver :=
          function(const FileName, RecordedPath: string): string
          begin
            Result := '';
            if SameText(FileName, 'TestPkgUnit.pas') then
              Result := Source;
          end;
        var Reports := AddReferenceToStore(Store, Options);
        Assert.IsTrue(Length(Reports) = 1, 'one report per binary');
        var Stored := Reports[0].Stored;
        var Shown := STATE_NAMES[State];
        // stale files, "newer" notices, "past the end" notices
        var Actual := Format('%d/%d/%d', [Stored.StaleFiles, NoticesOfKind(Store, NOTICE_SOURCE_NEWER),
          NoticesOfKind(Store, NOTICE_LINE_BEYOND_END)]);
        Check(Actual = EXPECTED_STALENESS[State], Format('%s: stale/newer/beyond is %s, expected %s',
          [Shown, Actual, EXPECTED_STALENESS[State]]));
        Check(Store.Database.ScalarInt64('SELECT stale_files FROM reference') = Stored.StaleFiles,
          Shown + ': the reference row does not record it');
        // Reported, not refused: the lines are there either way.
        Check(Store.Totals.Lines > 0, Shown + ': the reference was not used');
      finally
        Store.Free;
      end;
    finally
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 7. the registry }

procedure TProfileStoreTests.Registry_IdsNamesDefaultSessionArchivesAndDelete;
begin
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  var Saved := GetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE);
  try
    // The default root follows the environment variable.
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(TPath.Combine(Dir, 'from-env')));
    Check(SameText(TProfileSessionRegistry.DefaultRoot, TPath.Combine(Dir, 'from-env')),
      'the root does not follow ' + PROFILE_SESSIONS_ROOT_VARIABLE + ': ' + TProfileSessionRegistry.DefaultRoot);
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, nil);
    Check(TProfileSessionRegistry.DefaultRoot.EndsWith('\DelphiWin64Debugger\sessions', True),
      'default root: ' + TProfileSessionRegistry.DefaultRoot);

    var Root := TPath.Combine(Dir, 'sessions');
    var Registry := TProfileSessionRegistry.Create(Root);
    try
      var First := Registry.CreateSession('nightly tests', 'C:\x\Tests.exe', PROFILE_MODE_COVERAGE, '{}', 't');
      var Second := Registry.CreateSession('nightly tests', 'C:\x\Tests.exe', PROFILE_MODE_COVERAGE, '{}', 't');
      var Third := Registry.CreateSession('', 'C:\x\Other.exe', PROFILE_MODE_COVERAGE, '{}', 't');
      Check(First.Id.EndsWith('-nightly_tests-coverage') and (First.Id[9] = '-') and (Length(First.Id) > 16),
        'id format: ' + First.Id);
      Check(First.Id <> Second.Id, 'two sessions got one id');
      Check(Third.Id.Contains('-Other-coverage'), 'an unnamed session is not named after its program: ' + Third.Id);
      Check(Length(Registry.Sessions) = 3, 'sessions listed');

      // The default: the one this process created last, also for another
      // registry object on the same root.
      var Info: TProfileSessionInfo;
      var Other := TProfileSessionRegistry.Create(Root);
      try
        Check(Other.DefaultSession(Info) and (Info.Id = Third.Id), 'default session: ' + Info.Id);
      finally
        Other.Free;
      end;

      // By id, and by a name only one session has.
      Check(Registry.Find(First.Id, Info) and (Info.Name = 'nightly tests'), 'find by id');
      Check(not Registry.Find('nightly tests', Info), 'a name two sessions have was taken for one');
      Registry.Rename(Second.Id, 'renamed');
      Check(Registry.Find('renamed', Info) and (Info.Id = Second.Id), 'a renamed session is not found by its name');
      Check(Registry.Find('nightly tests', Info) and (Info.Id = First.Id), 'find by a unique name');

      // An archive is a copy that opens like a session.
      var Store := Registry.OpenStore(First.Id);
      try
        var Map := FakeMap('a.exe', 'Unit1.pas', 'Unit1', [Routine('F', $1000, [10, 11])], '');
        try
          var RunId := Store.BeginRun(Default(TStoreRunInfo));
          var Module := Store.RegisterModule(RunId, FakeIdentity('a.exe', 1), Map, AllRecords(Map));
          try
            Store.AddHits(RunId, Module, [RvaOfLine(Map, 10)]);
          finally
            Module.Free;
          end;
        finally
          Map.Free;
        end;
        // Archived while the session is open for writing in this process.
        var Archive := Registry.Archive(First.Id, 'before the fix');
        Check(FileExists(Archive.DatabasePath), 'no archive file');
        var Archived := TProfileStore.Open(Archive.DatabasePath, True);
        try
          Check(Archived.Totals.LinesCovered = 1, 'the archive does not hold the results');
          Check(Archived.Session.Id = First.Id, 'the archive is not of that session');
        finally
          Archived.Free;
        end;
        var Listed := Registry.Archives(First.Id);
        Check((Length(Listed) = 1) and (Listed[0].Name = 'before the fix'), 'archives listed');
        var Twice := StoreErrorOf(
          procedure
          begin
            Registry.Archive(First.Id, 'before the fix');
          end);
        Check(Twice.Contains('already has an archive'), 'an archive name was taken twice: ' + Twice);

        // Deleting a session a process has open is refused, and leaves it whole.
        var InUse := StoreErrorOf(
          procedure
          begin
            Registry.Delete(First.Id);
          end);
        Check(InUse.Contains('in use'), 'a session in use: "' + InUse + '"');
        Check(Registry.Find(First.Id, Info), 'a refused delete removed the session');
      finally
        Store.Free;
      end;
      Registry.Delete(First.Id);
      Check(not Registry.Find(First.Id, Info) and not TDirectory.Exists(First.Directory), 'the session is still there');

      // A session in a directory of its own, as a command-line tool makes it.
      var Own := TProfileSessionRegistry.CreateSessionAt(TPath.Combine(Dir, 'ci-run'), 'ci', 'C:\x\Tests.exe',
        PROFILE_MODE_COVERAGE, '{}', 't');
      Check(TProfileSessionRegistry.SessionAt(TPath.Combine(Dir, 'ci-run'), Info) and (Info.Name = 'ci') and
        FileExists(Own.DatabasePath), 'a session in its own directory');
    finally
      Registry.Free;
    end;
  finally
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(Saved));
    if Saved = '' then
      SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, nil);
    DeleteTempDirWithRetry(Dir);
  end;
  AssertNoProblems;
end;

{ 8. live }

// Source line of every `Ran(n)` / `RanByAThread(n)` statement of
// ProfilerSample.dpr, by n; 0 where there is none.
function MarkLines: TArray<Integer>;
begin
  SetLength(Result, MAX_MARK + 1);
  var Lines := TFile.ReadAllLines(TargetDir + 'ProfilerSample.dpr');
  for var I := 0 to High(Lines) do begin
    var Text := Lines[I].Trim;
    var Rest := '';
    if Text.StartsWith('Ran(') then
      Rest := Text.Substring(4)
    else if Text.StartsWith('RanByAThread(') then
      Rest := Text.Substring(13)
    else
      Continue;
    var Mark := StrToIntDef(Rest.Substring(0, Rest.IndexOf(')')), -1);
    if (Mark >= 0) and (Mark <= MAX_MARK) then
      Result[Mark] := I + 1;
  end;
end;

// What ProfilerSample wrote about itself: mark -> ran. Valid when it wrote a
// sink line.
function ReadProgramRecord(const Path: string; out Valid: Boolean): TArray<Boolean>;
begin
  SetLength(Result, MAX_MARK + 1);
  Valid := False;
  if not FileExists(Path) then
    Exit;
  for var Line in TFile.ReadAllLines(Path) do begin
    var Split := Line.IndexOf('=');
    if Split < 0 then
      Continue;
    var Name := Line.Substring(0, Split);
    if Name = 'sink' then begin
      Valid := True;
      Continue;
    end;
    var Mark := StrToIntDef(Name, -1);
    if (Mark >= 0) and (Mark <= MAX_MARK) then
      Result[Mark] := Line.Substring(Split + 1) = '1';
  end;
end;

procedure TProfileStoreTests.LiveProbes_HitsWrittenThroughTheStore_MatchTheProgramsOwnRecord;
// ProfilerSample keeps its own record of which marked lines ran. Every line
// record of the executable is armed at the entry stop; the session runs the
// program to its end; the store gets the armed records and the hits, by
// (module, RVA), and must say for every marked line what the program says.
begin
  for var Is64 in [False, True] do begin
    var Caption := 'ProfilerSample ' + BitnessDir(Is64);
    var Exe := RequireFixture(TargetDir + BitnessDir(Is64) + '\Debug\ProfilerSample.exe');
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Watch := TExitWatch.Create;
    var Session := TDebugSession.Create;
    try
      Session.OnSessionExited := Watch.HandleExit;
      var Opts := Default(TLaunchOptions);
      Opts.ExePath    := Exe;
      Opts.MapPath    := ChangeFileExt(Exe, '.map');
      Opts.RsmPath    := ChangeFileExt(Exe, '.rsm');
      Opts.SourceRoot := TargetDir;
      Opts.Args       := '-out "' + Dir + '\record.txt"';
      Opts.StopAtEntry := True;
      Opts.ExceptionFilters := Default(TExceptionFilters);
      Opts.ExceptionFiltersSet := True;
      Assert.IsTrue(Session.Launch(Opts), Caption + ': Launch returned False');
      var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
      while (Session.State <> dsStopped) and not Session.HasExited and (GetTickCount64 < Deadline) do
        Session.Pump;
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State), Caption + ': did not stop at entry');
      Deadline := GetTickCount64 + 15000;
      while Session.DebugInfo.AnyBackgroundIndexingPending and (GetTickCount64 < Deadline) do
        Sleep(5);
      var Request := Default(TLineProbeRequest);
      Request.ModuleName  := ExtractFileName(Exe);
      Request.WholeModule := True;
      var Report: TLineProbeReport;
      Assert.IsTrue(Session.LineProbes.Arm(Request, Report), Caption + ': refused: ' + Report.Note);
      var Target: ICodePatchTarget;
      Assert.IsTrue(Supports(Session.Debugger, ICodePatchTarget, Target), 'no ICodePatchTarget');
      var Armed := Target.ArmedProbes(Session.Debugger.ImageBase);
      Target := nil;
      Check(Length(Armed) > 100, Format('%s: %d probes armed', [Caption, Length(Armed)]));
      for var Round := 0 to MAX_STOPS do begin
        if Session.HasExited then
          Break;
        if Session.State = dsStopped then
          Session.ContinueExecution;
        Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
        while (Session.State <> dsStopped) and not Session.HasExited and (GetTickCount64 < Deadline) do
          Session.Pump;
      end;
      Check(Session.HasExited and Watch.Exited and (Watch.Code = 0), Format('%s: the program did not end normally ' +
        '(exited %s, code %d)', [Caption, BoolToStr(Watch.Exited, True), Watch.Code]));
      var Hits := Session.LineProbes.Hits(Request.ModuleName);

      // Through the store: registered with the map of the FILE, hits by RVA.
      var Binary := TReferenceBinary.Read(Exe, FixtureResolver());
      var Store := TProfileStore.CreateInMemory(NewSession, 'ProfileStoreTests');
      try
        var Info := Default(TStoreRunInfo);
        Info.ProgramPath := Exe;
        var RunId := Store.BeginRun(Info);
        var Module := Store.RegisterModule(RunId, Binary.Identity, Binary.Map, Armed + Hits);
        try
          Check(Module.NotRecords = 0, Format('%s: %d armed addresses are no line record of the file''s map',
            [Caption, Module.NotRecords]));
          var Written := Store.AddHits(RunId, Module, Hits);
          Check((Written.Unmatched = 0) and (Written.Accepted = Length(Hits)), Format('%s: %d of %d hits matched',
            [Caption, Written.Accepted, Length(Hits)]));
        finally
          Module.Free;
        end;
        Store.EndRun(RunId, Watch.Code, 'Ready');
        Check(not Store.Totals.AllHitsExact, Caption + ': one-shot hits are not exact counts');

        var Valid: Boolean;
        var Ran := ReadProgramRecord(Dir + '\record.txt', Valid);
        Check(Valid, Caption + ': the program wrote no record');
        var Files := Store.FindSourceFiles('ProfilerSample.dpr');
        Check(Length(Files) = 1, Caption + ': ProfilerSample.dpr is not one file of the session');
        if Valid and (Length(Files) = 1) then begin
          var Marks := MarkLines;
          var Agreed := 0;
          for var Mark := 0 to MAX_MARK do begin
            if Marks[Mark] = 0 then
              Continue;
            var Found: Boolean;
            var LineHits := HitsOfLine(Store, Files[0].Id, Marks[Mark], Found);
            if not Found then
              Continue;
            if Ran[Mark] <> (LineHits > 0) then
              Check(False, Format('%s: mark %d (line %d): the program says ran=%s, the store has %d hits',
                [Caption, Mark, Marks[Mark], BoolToStr(Ran[Mark], True), LineHits]))
            else
              Inc(Agreed);
          end;
          Check(Agreed > 20, Format('%s: only %d marked lines compared', [Caption, Agreed]));
        end;
      finally
        Store.Free;
        Binary.Free;
      end;
    finally
      if not Session.HasExited then
        Session.Terminate;
      Session.Free;
      Watch.Free;
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TProfileStoreTests);

finalization
  FreeAndNil(GFixtureSources);

end.
