program ProfileStoreProbe;

{$APPTYPE CONSOLE}

// Measures the results store (DebuggerCore\ProfileStore.pas) on real binaries,
// read as files: nothing is launched.
//
//   * the reference: for each binary, the debug information, the routine
//     analysis of the whole module, the code map with resolved sources, the
//     records in scope, and the write into the store -- each timed;
//   * the rows that leaves in each table, and the size of the database file;
//   * with -hits: the first binary registered as a MEASURED module of a run,
//     and hits on every one of its records written in one call, then a second
//     run on every other record: the write throughput a collector will see.
//
// Usage:
//   ProfileStoreProbe.exe <binary>... [-src <dir>]... [-db <file>] [-hits] [-zydis <Zydis.dll>]
//
//   -src <dir>   a source tree, searched recursively (repeatable). A file
//                name of the debug information resolves to the first file of
//                that name found. The first -src is also the reference's
//                source root (its scope); without -src the scope is the
//                binaries' own units
//   -db <file>   write the database there (must not exist); default: memory
//   -hits        also measure writing hits
//   -zydis <f>   the decoder (default: beside this tool, else the repository's)

uses
  System.SysUtils,
  System.Classes,
  System.Diagnostics,
  System.Generics.Collections,
  System.IOUtils,
  Winapi.Windows,
  CodeMap          in '..\DebuggerCore\CodeMap.pas',
  ProfileScope     in '..\DebuggerCore\ProfileScope.pas',
  SqliteApi        in '..\DebuggerCore\SqliteApi.pas',
  ProfileStore     in '..\DebuggerCore\ProfileStore.pas',
  ProfileReference in '..\DebuggerCore\ProfileReference.pas',
  ZydisDisassembler in '..\DebuggerCore\ZydisDisassembler.pas';

type
  TOptions = record
    Binaries:   TArray<string>;
    SourceDirs: TArray<string>;
    DbPath:     string;
    Hits:       Boolean;
    ZydisDll:   string;
  end;

function ParseOptions(out Options: TOptions): Boolean;
begin
  Options := Default(TOptions);
  var I := 1;
  while I <= ParamCount do begin
    var Arg := ParamStr(I);
    var HasValue := I < ParamCount;
    if SameText(Arg, '-src') and HasValue then begin
      Options.SourceDirs := Options.SourceDirs + [ExpandFileName(ParamStr(I + 1))];
      Inc(I);
    end else if SameText(Arg, '-db') and HasValue then begin
      Options.DbPath := ExpandFileName(ParamStr(I + 1));
      Inc(I);
    end else if SameText(Arg, '-zydis') and HasValue then begin
      Options.ZydisDll := ExpandFileName(ParamStr(I + 1));
      Inc(I);
    end else if SameText(Arg, '-hits') then
      Options.Hits := True
    else if Arg.StartsWith('-') then
      Exit(False)
    else
      Options.Binaries := Options.Binaries + [ExpandFileName(Arg)];
    Inc(I);
  end;
  if Options.ZydisDll = '' then
    Options.ZydisDll := ResolveZydisDllPathForThisExe;
  Result := Length(Options.Binaries) > 0;
end;

// Every source file under the trees, by lowercase name; the first found wins.
function IndexSources(const Dirs: TArray<string>): TDictionary<string, string>;
begin
  Result := TDictionary<string, string>.Create;
  for var Dir in Dirs do begin
    if not TDirectory.Exists(Dir) then begin
      Writeln('-src: no such directory: ', Dir);
      Continue;
    end;
    for var Path in TDirectory.GetFiles(Dir, '*.*', TSearchOption.soAllDirectories) do begin
      var Ext := LowerCase(ExtractFileExt(Path));
      if (Ext = '.pas') or (Ext = '.dpr') or (Ext = '.dpk') or (Ext = '.inc') then
        Result.TryAdd(LowerCase(ExtractFileName(Path)), Path);
    end;
  end;
end;

procedure PrintTables(Store: TProfileStore);
begin
  Writeln('rows');
  for var Table in ['module', 'source_file', 'routine_lines', 'method', 'method_identity', 'module_line',
    'coverage_line', 'coverage_method', 'coverage_file', 'coverage_hit', 'notice', 'reference', 'run'] do
    Writeln(Format('  %-16s %10d', [Table, Store.CountOf(Table)]));
end;

procedure MeasureHits(Store: TProfileStore; Binary: TReferenceBinary; const Selected: TArray<Cardinal>);
begin
  Writeln;
  Writeln('hits, the first binary as a measured module');
  var Clock := TStopwatch.StartNew;
  var RunId := Store.BeginRun(Default(TStoreRunInfo));
  var Module := Store.RegisterModule(RunId, Binary.Identity, Binary.Map, Selected);
  try
    Writeln(Format('  register, first time as measured           %8.0f ms, %d records', [Clock.Elapsed.TotalMilliseconds,
      Length(Module.Rvas)]));
    Writeln('    ', Store.LastTimings);
    var Written := Store.AddHits(RunId, Module, Module.Rvas);
    Writeln(Format('  every record ran, one write                %8.0f ms, %d records, %.0f records/s',
      [Written.Milliseconds, Written.Accepted, Written.Accepted / (Written.Milliseconds / 1000)]));
    Writeln('    ', Store.LastTimings);
    Written := Store.AddHits(RunId, Module, Module.Rvas);
    Writeln(Format('  the same write again in the same run       %8.0f ms (nothing new: %d newly ran)',
      [Written.Milliseconds, Written.NewlyRan]));
    Store.EndRun(RunId, 0, 'Ready');
  finally
    Module.Free;
  end;
  // The next run of the same build: the module is registered again.
  Clock := TStopwatch.StartNew;
  var Second := Store.BeginRun(Default(TStoreRunInfo));
  Module := Store.RegisterModule(Second, Binary.Identity, Binary.Map, Selected);
  try
    Writeln(Format('  register again, the next run               %8.0f ms', [Clock.Elapsed.TotalMilliseconds]));
    Writeln('    ', Store.LastTimings);
    var Half := TList<Cardinal>.Create;
    try
      for var I := 0 to High(Module.Rvas) do
        if I mod 2 = 0 then
          Half.Add(Module.Rvas[I]);
      var Written := Store.AddHits(Second, Module, Half.ToArray);
      Writeln(Format('  that run, every other record               %8.0f ms, %d records, %.0f records/s',
        [Written.Milliseconds, Written.Accepted, Written.Accepted / (Written.Milliseconds / 1000)]));
      Writeln('    ', Store.LastTimings);
    finally
      Half.Free;
    end;
    Store.EndRun(Second, 0, 'Ready');
  finally
    Module.Free;
  end;
end;

procedure Run(const Options: TOptions);
begin
  var Sources := IndexSources(Options.SourceDirs);
  try
    if Length(Options.SourceDirs) > 0 then
      Writeln(Format('%d source files indexed', [Sources.Count]));
    var Resolver: TCodeMapPathResolver :=
      function(const FileName, RecordedPath: string): string
      begin
        if not Sources.TryGetValue(LowerCase(FileName), Result) then
          Result := '';
      end;
    var ScopeOptions := Default(TProfileScopeOptions);
    if Length(Options.SourceDirs) > 0 then
      ScopeOptions.SourceRoot := Options.SourceDirs[0];
    var Scope: TProfileScope := nil;
    if ScopeOptions.SourceRoot <> '' then
      Scope := TProfileScope.Create(ScopeOptions);
    var Session := Default(TStoreSession);
    Session.Id := 'ProfileStoreProbe';
    Session.Mode := PROFILE_MODE_COVERAGE;
    Session.State := 'Ready';
    Session.StartedUtc := ProfileUtcNow;
    var Store: TProfileStore;
    if Options.DbPath <> '' then
      Store := TProfileStore.CreateNew(Options.DbPath, Session, 'ProfileStoreProbe')
    else
      Store := TProfileStore.CreateInMemory(Session, 'ProfileStoreProbe');
    try
      Writeln('SQLite ', SqliteVersion, ', database ', Store.Path);
      var Total := TStopwatch.StartNew;
      for var Path in Options.Binaries do begin
        Writeln;
        Writeln(Path);
        var Clock := TStopwatch.StartNew;
        var Binary := TReferenceBinary.Read(Path, Resolver, Options.ZydisDll);
        try
          Writeln(Format('  read                       %8.0f ms  (%s)', [Clock.Elapsed.TotalMilliseconds, Binary.Formats]));
          Writeln(Format('    debug information        %8.0f ms', [Binary.LoadMs]));
          Writeln(Format('    routine analysis         %8.0f ms  (%d confirmed, %d not code, %d unconfirmed)',
            [Binary.AnalysisMs, Binary.Tally.Confirmed, Binary.Tally.NotCode, Binary.Tally.Unconfirmed]));
          Writeln(Format('    code map, sources        %8.0f ms  (%d line records, %d routines, %d files)',
            [Binary.MapMs, Length(Binary.Map.Lines), Length(Binary.Map.Routines), Length(Binary.Map.Files)]));
          if not Binary.Measurable then begin
            Writeln('  not measurable: ', Binary.WhyNot);
            Continue;
          end;
          Clock := TStopwatch.StartNew;
          var Selected := Binary.Select(Scope);
          Writeln(Format('  scope                      %8.0f ms  (%d records in scope)', [Clock.Elapsed.TotalMilliseconds,
            Length(Selected)]));
          Clock := TStopwatch.StartNew;
          var Stored := Store.AddReference(Binary.Identity, Binary.Map, Selected);
          Writeln(Format('  into the store             %8.0f ms  (%d lines, %d stale files, %d notices)',
            [Clock.Elapsed.TotalMilliseconds, Stored.Lines, Stored.StaleFiles, Length(Stored.Notices)]));
          Writeln('    ', Store.LastTimings);
          if Options.Hits and (Path = Options.Binaries[0]) then
            MeasureHits(Store, Binary, Selected);
        finally
          Binary.Free;
        end;
      end;
      Writeln;
      Writeln(Format('total %.1f s', [Total.Elapsed.TotalSeconds]));
      var Totals := Store.Totals;
      Writeln(Format('lines %d (covered %d), routines %d, files %d', [Totals.Lines, Totals.LinesCovered,
        Totals.Methods, Totals.Files]));
      PrintTables(Store);
      var Kinds := TDictionary<string, Integer>.Create;
      try
        for var Item in Store.Notices do begin
          var Count := 0;
          Kinds.TryGetValue(Item.Kind, Count);
          Kinds.AddOrSetValue(Item.Kind, Count + 1);
        end;
        for var Pair in Kinds do
          Writeln(Format('  notices %-26s %d', [Pair.Key, Pair.Value]));
        // The identity conflicts one by one: each is a source file split in two.
        for var Item in Store.Notices do
          if Item.Kind = NOTICE_IDENTITY_CONFLICT then
            Writeln('    ', Item.Detail);
      finally
        Kinds.Free;
      end;
    finally
      Store.Free;
      Scope.Free;
    end;
    if Options.DbPath <> '' then
      Writeln(Format('database file %.1f MB', [TFile.GetSize(Options.DbPath) / (1024 * 1024)]));
  finally
    Sources.Free;
  end;
end;

begin
  try
    var Options: TOptions;
    if not ParseOptions(Options) then begin
      Writeln('Usage: ProfileStoreProbe.exe <binary>... [-src <dir>]... [-db <file>] [-hits] [-zydis <Zydis.dll>]');
      Halt(2);
    end;
    Run(Options);
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
