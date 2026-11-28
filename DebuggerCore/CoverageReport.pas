unit CoverageReport;

// The text a front end shows for a coverage session: fixed-width tables with a
// header, read from the session's database (docs/PROFILER_COVERAGE_PLAN.md,
// "MCP tool surface"; the layouts are in docs/MCP_SERVER.md).
//
// Text, not JSON, because a table of forty rows costs a fraction of the same
// rows as objects, and the same text serves an agent, a terminal and a log.
// The layout follows the reference profiler's tables: numbers right-aligned in
// fixed columns, then two spaces and the name, under one header line.
//
// Every report that states a percentage starts with what the percentage is OF:
// without a reference the total is the lines the measured modules happen to
// contain, and a reader must not take it for the project.
//
// The unit reads a TProfileStore and knows no session, no process and no front
// end. Numbers are formatted the same on every machine (a point as the decimal
// separator).

{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils,
  ProfileStore, ProfileSessions;

type
  /// <summary>A report that cannot be produced as asked: a source file the
  /// session does not hold, a name several files share. The message is for
  /// the person or agent who asked.</summary>
  ECoverageReportError = class(Exception);

  /// <summary>How the rows of a summary are ordered.</summary>
  TCoverageSummarySort = (
    /// <summary>Most uncovered lines first.</summary>
    Uncovered,
    /// <summary>Lowest percentage first.</summary>
    Percent,
    /// <summary>Most run first: by calls for routines, by lines that ran otherwise.</summary>
    Hits,
    /// <summary>By name.</summary>
    Name);

  /// <summary>What a summary shows.</summary>
  TCoverageSummaryOptions = record
    /// <summary>What to group by.</summary>
    Kind: TCoverageSummaryKind;
    /// <summary>The order of the rows.</summary>
    Sort: TCoverageSummarySort;
    /// <summary>Rows to show; 0 or less for all.</summary>
    Top: Integer;
    /// <summary>Only rows whose name matches: a wildcard pattern (<c>*</c>,
    /// <c>?</c>), or a text the name contains.</summary>
    Filter: string;
  end;

  /// <summary>What a list of uncovered lines is narrowed to.</summary>
  TCoverageUncoveredOptions = record
    /// <summary>A source file, by name or path; empty for every file.</summary>
    SourceFile: string;
    /// <summary>A unit name, with wildcards; empty for every unit.</summary>
    UnitPattern: string;
    /// <summary>A routine name, with wildcards; empty for every routine.</summary>
    RoutinePattern: string;
    /// <summary>Routines to show; 0 or less for all.</summary>
    Top: Integer;
  end;

  /// <summary>What an annotated source shows.</summary>
  TCoverageAnnotateOptions = record
    /// <summary>The source file, by name or path.</summary>
    SourceFile: string;
    /// <summary>Only the routines whose name matches; empty for the whole file.</summary>
    RoutinePattern: string;
    /// <summary>Only the lines that did not run, with <c>Context</c> lines
    /// around each.</summary>
    OnlyUncovered: Boolean;
    /// <summary>Lines shown around what a narrowed listing selects.</summary>
    Context: Integer;
  end;

/// <summary>The kind a summary groups by, from its name.</summary>
/// <param name="Text">module, unit, file, class or routine; empty is unit.</param>
/// <param name="Kind">The kind.</param>
function TryParseSummaryKind(const Text: string; out Kind: TCoverageSummaryKind): Boolean;

/// <summary>The order of a summary, from its name.</summary>
/// <param name="Text">uncovered, percent, hits or name; empty is uncovered.</param>
/// <param name="Sort">The order.</param>
function TryParseSummarySort(const Text: string; out Sort: TCoverageSummarySort): Boolean;

/// <summary>The state a session's database says, lowercase -- except that a
/// session left "collecting" by a server process that no longer exists reads
/// <c>abandoned</c>: nothing will ever finish it, and what it holds is what was
/// written up to its last snapshot.</summary>
/// <param name="Store">The session's store.</param>
function StoredSessionState(Store: TProfileStore): string;

/// <summary>The first line of every report: which session, and where it stands.</summary>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Totals">Its totals.</param>
function CoverageSessionLine(const Info: TProfileSessionInfo; const State: string;
  const Totals: TCoverageTotals): string;

/// <summary>The line that says what the total of a session is the total OF.</summary>
/// <param name="Totals">The session's totals.</param>
function CoverageTotalLine(const Totals: TCoverageTotals): string;

/// <summary>Lines and lines covered by module, unit, file, class or routine.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">Grouping, order, rows, filter.</param>
function CoverageSummaryText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageSummaryOptions): string;

/// <summary>The lines that did not run, routine by routine: what a test still
/// has to reach.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">File, unit, routine, rows.</param>
/// <exception cref="ECoverageReportError">The file is not in the session, or
/// several files match.</exception>
function CoverageUncoveredText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageUncoveredOptions): string;

/// <summary>A source file with the hits of the session beside each line.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">File, routine, only uncovered, context.</param>
/// <exception cref="ECoverageReportError">The file is not in the session, or
/// several files match.</exception>
function CoverageAnnotateText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageAnnotateOptions): string;

/// <summary>The summary of a session and where its database is.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
function ProfileReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;

/// <summary>The stored sessions, newest first.</summary>
/// <param name="Registry">The sessions root.</param>
/// <param name="MaxRows">Sessions to list; 0 or less for 20.</param>
/// <param name="LiveSessionId">The session of a running collection, or empty.</param>
/// <param name="LiveState">Its state, shown in place of what its database says.</param>
function ProfileSessionsText(Registry: TProfileSessionRegistry; MaxRows: Integer;
  const LiveSessionId, LiveState: string): string;

implementation

uses
  Winapi.Windows, System.Classes, System.Math, System.IOUtils, System.Hash,
  System.Generics.Collections, System.Generics.Defaults,
  ProfileScope;

const
  EOL = #13#10;
  DEFAULT_SESSION_ROWS = 20;
  REPORT_TOP_ROWS = 10;
  REPORT_NOTICES  = 10;
  KIND_NAMES: array[TCoverageSummaryKind] of string = ('module', 'unit', 'file', 'class', 'routine');
  SORT_TEXTS: array[TCoverageSummarySort] of string = ('most uncovered lines first', 'lowest percentage first',
    'most run first', 'by name');

function Invariant: TFormatSettings;
begin
  Result := TFormatSettings.Invariant;
end;

function PercentText(Covered, Lines: Int64): string;
begin
  if Lines <= 0 then
    Exit('-');
  Result := Format('%.1f%%', [100.0 * Covered / Lines], Invariant);
end;

// Stage 1 counts "ran in at least N runs"; an exact counter reads as a number.
function HitsText(Hits: Int64; Exact: Boolean): string;
begin
  Result := IntToStr(Hits);
  if (Hits > 0) and not Exact then
    Result := Result + '+';
end;

function ProcessIsAlive(Pid: Cardinal): Boolean;
begin
  if Pid = 0 then
    Exit(False);
  var Handle := OpenProcess(SYNCHRONIZE, False, Pid);
  // A process this one may not open exists.
  if Handle = 0 then
    Exit(GetLastError = ERROR_ACCESS_DENIED);
  try
    Result := WaitForSingleObject(Handle, 0) = WAIT_TIMEOUT;
  finally
    CloseHandle(Handle);
  end;
end;

function StoredSessionState(Store: TProfileStore): string;
begin
  Result := Store.Session.State.ToLower;
  if Result <> 'collecting' then
    Exit;
  var Runs := Store.Runs;
  if Length(Runs) = 0 then
    Exit;
  var Last := Runs[High(Runs)];
  if SameText(Last.State, 'Collecting') and not ProcessIsAlive(Last.ServerPid) then
    Result := 'abandoned';
end;

function TryParseSummaryKind(const Text: string; out Kind: TCoverageSummaryKind): Boolean;
begin
  Kind := TCoverageSummaryKind.cskUnit;
  if Text.Trim = '' then
    Exit(True);
  for var Candidate := Low(TCoverageSummaryKind) to High(TCoverageSummaryKind) do
    if SameText(Text.Trim, KIND_NAMES[Candidate]) then begin
      Kind := Candidate;
      Exit(True);
    end;
  Result := False;
end;

function TryParseSummarySort(const Text: string; out Sort: TCoverageSummarySort): Boolean;
const
  NAMES: array[TCoverageSummarySort] of string = ('uncovered', 'percent', 'hits', 'name');
begin
  Sort := TCoverageSummarySort.Uncovered;
  if Text.Trim = '' then
    Exit(True);
  for var Candidate := Low(TCoverageSummarySort) to High(TCoverageSummarySort) do
    if SameText(Text.Trim, NAMES[Candidate]) then begin
      Sort := Candidate;
      Exit(True);
    end;
  Result := False;
end;

function CoverageSessionLine(const Info: TProfileSessionInfo; const State: string;
  const Totals: TCoverageTotals): string;
begin
  Result := Format('session=%s mode=%s state=%s runs=%d', [Info.Id, Info.Mode, State, Totals.Runs]);
  if Info.Name <> '' then
    Result := Result + Format(' name="%s"', [Info.Name]);
end;

function CoverageTotalLine(const Totals: TCoverageTotals): string;
begin
  if Totals.HasReference then
    Exit('total = the lines of the reference binaries, plus lines of their source files found only in ' +
      'measured modules');
  Result := 'total = lines with code in scope found in the measured modules (no reference: code that no ' +
    'measured module links is not in the total)';
end;

function HitsLegend(const Totals: TCoverageTotals): string;
begin
  if Totals.AllHitsExact then
    Exit('line coverage, not branch coverage');
  Result := 'hits "N+" = ran, at least N times (one-shot probes do not count); line coverage, not branch coverage';
end;

function Header(const Info: TProfileSessionInfo; const State: string; const Totals: TCoverageTotals): string;
begin
  Result := CoverageSessionLine(Info, State, Totals) + EOL + CoverageTotalLine(Totals) + EOL +
    HitsLegend(Totals) + EOL;
end;

// A pattern with a wildcard must match the whole text; one without is looked
// for inside it. Empty matches everything.
function NameMatches(const Pattern, Text: string): Boolean;
begin
  var Wanted := Pattern.Trim;
  if Wanted = '' then
    Exit(True);
  if Wanted.Contains('*') or Wanted.Contains('?') then
    Exit(TProfileScope.Matches(Wanted, Text));
  Result := Text.ToLower.Contains(Wanted.ToLower);
end;

// A routine is named by its whole name (TWidget.Create), by its routine part
// alone (Create) or with its unit (Core.TWidget.Create).
function RoutineMatches(const Pattern, UnitName, RoutineName: string): Boolean;
begin
  var Wanted := Pattern.Trim;
  if Wanted = '' then
    Exit(True);
  var ClassPart, RoutinePart: string;
  TProfileScope.SplitRoutineName(RoutineName, ClassPart, RoutinePart);
  for var Candidate in [RoutineName, RoutinePart, UnitName + '.' + RoutineName] do
    if TProfileScope.Matches(Wanted, Candidate) then
      Exit(True);
  Result := False;
end;

function CoverageSummaryText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageSummaryOptions): string;
begin
  var Totals := Store.Totals;
  var Rows := TList<TCoverageSummaryRow>.Create;
  var Text := TStringBuilder.Create;
  try
    for var Row in Store.Summary(Options.Kind) do   // most uncovered lines first, then by name
      if NameMatches(Options.Filter, Row.Name) then
        Rows.Add(Row);
    var ByRoutine := Options.Kind = TCoverageSummaryKind.cskRoutine;
    case Options.Sort of
      TCoverageSummarySort.Percent:
        Rows.Sort(TComparer<TCoverageSummaryRow>.Construct(
          function(const A, B: TCoverageSummaryRow): Integer
          begin
            // Covered / Lines, compared without a division.
            Result := CompareValue(A.LinesCovered * B.Lines, B.LinesCovered * A.Lines);
            if Result = 0 then
              Result := CompareValue(B.Lines, A.Lines);
            if Result = 0 then
              Result := CompareText(A.Name, B.Name);
          end));
      TCoverageSummarySort.Hits:
        Rows.Sort(TComparer<TCoverageSummaryRow>.Construct(
          function(const A, B: TCoverageSummaryRow): Integer
          begin
            Result := 0;
            if ByRoutine then
              Result := CompareValue(B.Calls, A.Calls);
            if Result = 0 then
              Result := CompareValue(B.LinesCovered, A.LinesCovered);
            if Result = 0 then
              Result := CompareText(A.Name, B.Name);
          end));
      TCoverageSummarySort.Name:
        Rows.Sort(TComparer<TCoverageSummaryRow>.Construct(
          function(const A, B: TCoverageSummaryRow): Integer
          begin
            Result := CompareText(A.Name, B.Name);
          end));
    end;

    Text.Append(Header(Info, State, Totals));
    var Shown := Rows.Count;
    if (Options.Top > 0) and (Options.Top < Shown) then
      Shown := Options.Top;
    var Note := Format('by %s, %s', [KIND_NAMES[Options.Kind], SORT_TEXTS[Options.Sort]]);
    if Options.Filter.Trim <> '' then
      Note := Note + Format('; filter "%s"', [Options.Filter.Trim]);
    if Shown < Rows.Count then
      Note := Note + Format('; %d of %d rows', [Shown, Rows.Count]);
    if ByRoutine then
      Text.AppendFormat('%8s %8s %7s %8s  %s  (%s)', ['lines', 'covered', '%', 'calls', 'routine', Note])
    else
      Text.AppendFormat('%8s %8s %7s  %s  (%s)', ['lines', 'covered', '%', KIND_NAMES[Options.Kind], Note]);
    Text.Append(EOL);
    for var I := 0 to Shown - 1 do begin
      var Row := Rows[I];
      if ByRoutine then
        Text.AppendFormat('%8d %8d %7s %8s  %s', [Row.Lines, Row.LinesCovered,
          PercentText(Row.LinesCovered, Row.Lines), HitsText(Row.Calls, Row.CallsExact), Row.Name])
      else
        Text.AppendFormat('%8d %8d %7s  %s', [Row.Lines, Row.LinesCovered,
          PercentText(Row.LinesCovered, Row.Lines), Row.Name]);
      Text.Append(EOL);
    end;
    if Rows.Count = 0 then
      Text.Append('(no rows)').Append(EOL);
    // The session's own total, not the sum of the rows shown: a line belongs
    // to every unit or class one of its instantiations is in.
    if ByRoutine then
      Text.AppendFormat('%8d %8d %7s %8s  %s', [Totals.Lines, Totals.LinesCovered,
        PercentText(Totals.LinesCovered, Totals.Lines), '', 'TOTAL (session)'])
    else
      Text.AppendFormat('%8d %8d %7s  %s', [Totals.Lines, Totals.LinesCovered,
        PercentText(Totals.LinesCovered, Totals.Lines), 'TOTAL (session)']);
    Result := Text.ToString;
  finally
    Text.Free;
    Rows.Free;
  end;
end;

// The source files a name, a path or a path suffix ("Services\Sync.pas") names.
function MatchingSourceFiles(Store: TProfileStore; const NameOrPath: string): TArray<TStoreSourceFile>;
begin
  Result := Store.FindSourceFiles(NameOrPath);
  if (Length(Result) > 0) or not (NameOrPath.Contains('\') or NameOrPath.Contains('/')) then
    Exit;
  var Suffix := '\' + NameOrPath.Trim.Replace('/', '\').TrimLeft(['\']).ToLower;
  for var Candidate in Store.SourceFiles do
    if ('\' + Candidate.DisplayPath.ToLower).EndsWith(Suffix) then
      Result := Result + [Candidate];
end;

// Up to ten files of the session whose name resembles the one asked for, one
// per line; every file when none resembles it.
function SimilarFilesText(Store: TProfileStore; const NameOrPath: string): string;
const
  MAX_LISTED = 10;
begin
  Result := '';
  var Wanted := ChangeFileExt(ExtractFileName(NameOrPath.Trim), '').ToLower;
  var Listed := 0;
  for var Candidate in Store.SourceFiles do begin
    if (Wanted <> '') and not Candidate.Name.ToLower.Contains(Wanted) then
      Continue;
    if Listed = MAX_LISTED then
      Break;
    Result := Result + EOL + '  ' + Candidate.DisplayPath;
    Inc(Listed);
  end;
  if Result <> '' then
    Result := ' Similar files of the session:' + Result;
end;

// The one source file a name or path stands for.
function TheSourceFile(Store: TProfileStore; const NameOrPath: string): TStoreSourceFile;
begin
  var Found := MatchingSourceFiles(Store, NameOrPath);
  if Length(Found) = 1 then
    Exit(Found[0]);
  if Length(Found) = 0 then
    raise ECoverageReportError.CreateFmt('The session holds no source file "%s". coverage_summary by file ' +
      'lists them.%s', [NameOrPath.Trim, SimilarFilesText(Store, NameOrPath)]);
  var Paths := '';
  for var Candidate in Found do
    Paths := Paths + EOL + '  ' + Candidate.DisplayPath + Format('  (id %d)', [Candidate.Id]);
  raise ECoverageReportError.CreateFmt('"%s" names %d source files of the session; pass the full path of one:%s',
    [NameOrPath.Trim, Length(Found), Paths]);
end;

// "211-213, 240": two uncovered lines are one range when no line that RAN
// lies between them -- comments and blank lines do not break a range, code
// that ran does. RanLines is the file's, ascending.
function RangesText(Uncovered: TList<Integer>; const RanLines: TArray<Integer>): string;

  function RanBetween(Low, High: Integer): Boolean;
  begin
    var Index: NativeInt;
    TArray.BinarySearch<Integer>(RanLines, Low, Index);
    Result := (Index < Length(RanLines)) and (RanLines[Index] < High);
  end;

begin
  Result := '';
  var I := 0;
  while I < Uncovered.Count do begin
    var First := Uncovered[I];
    var Last := First;
    while (I + 1 < Uncovered.Count) and not RanBetween(Last, Uncovered[I + 1]) do begin
      Inc(I);
      Last := Uncovered[I];
    end;
    if Result <> '' then
      Result := Result + ', ';
    if Last > First then
      Result := Result + Format('%d-%d', [First, Last])
    else
      Result := Result + IntToStr(First);
    Inc(I);
  end;
end;

type
  // One routine of a list of uncovered lines.
  TRoutineGroup = class
    FileId:    Int64;
    UnitName:  string;
    Name:      string;
    FirstLine: Integer;
    Lines:     Integer;
    Uncovered: TList<Integer>;
    constructor Create;
    destructor Destroy; override;
  end;

  // The lines of a session, or of the part a request narrows it to, routine
  // by routine, with what ran in each file.
  TUncoveredList = class
  private
    FGroups:   TObjectList<TRoutineGroup>;
    FByMethod: TDictionary<string, TRoutineGroup>;
    FRan:      TObjectDictionary<Int64, TList<Integer>>;
    FPaths:    TDictionary<Int64, string>;
    procedure NoteRan(const Row: TCoverageRoutineLineRow);
    function  GroupOf(const Row: TCoverageRoutineLineRow): TRoutineGroup;
    function  RanLinesOf(FileId: Int64): TArray<Integer>;
    function  ShownName(Group: TRoutineGroup; const Path: string): string;
  public
    constructor Create(Store: TProfileStore; FileId: Int64; const Options: TCoverageUncoveredOptions);
    destructor Destroy; override;
    // Routines with an uncovered line, their uncovered lines, and the lines
    // with code of every routine listed.
    procedure Count(out Routines, UncoveredLines, LinesSeen: Integer);
    // The table: the path of each file, then one row per routine.
    procedure AppendRows(Text: TStringBuilder; Top, Routines: Integer);
    property Groups: TObjectList<TRoutineGroup> read FGroups;
  end;

constructor TRoutineGroup.Create;
begin
  inherited Create;
  Uncovered := TList<Integer>.Create;
end;

destructor TRoutineGroup.Destroy;
begin
  Uncovered.Free;
  inherited;
end;

constructor TUncoveredList.Create(Store: TProfileStore; FileId: Int64; const Options: TCoverageUncoveredOptions);
begin
  inherited Create;
  FGroups   := TObjectList<TRoutineGroup>.Create(True);
  FByMethod := TDictionary<string, TRoutineGroup>.Create;
  FRan      := TObjectDictionary<Int64, TList<Integer>>.Create([doOwnsValues]);
  FPaths    := TDictionary<Int64, string>.Create;
  for var SourceFile in Store.SourceFiles do
    FPaths.AddOrSetValue(SourceFile.Id, SourceFile.DisplayPath);
  // Ordered by file, routine start, routine, line. Every row of the file
  // says what ran there, whatever the request narrows the list to.
  for var Row in Store.RoutineLines(FileId, False) do begin
    NoteRan(Row);
    if not NameMatches(Options.UnitPattern, Row.UnitName) then
      Continue;
    if not RoutineMatches(Options.RoutinePattern, Row.UnitName, Row.RoutineName) then
      Continue;
    var Group := GroupOf(Row);
    Inc(Group.Lines);
    if not Row.LineCovered then
      Group.Uncovered.Add(Row.Line);
  end;
end;

destructor TUncoveredList.Destroy;
begin
  FPaths.Free;
  FRan.Free;
  FByMethod.Free;
  FGroups.Free;
  inherited;
end;

procedure TUncoveredList.NoteRan(const Row: TCoverageRoutineLineRow);
begin
  if not Row.LineCovered then
    Exit;
  var RanLines: TList<Integer>;
  if not FRan.TryGetValue(Row.SourceFileId, RanLines) then begin
    RanLines := TList<Integer>.Create;
    FRan.Add(Row.SourceFileId, RanLines);
  end;
  RanLines.Add(Row.Line);
end;

function TUncoveredList.GroupOf(const Row: TCoverageRoutineLineRow): TRoutineGroup;
begin
  var Key := Format('%d/%d', [Row.SourceFileId, Row.MethodId]);
  if FByMethod.TryGetValue(Key, Result) then
    Exit;
  Result := TRoutineGroup.Create;
  Result.FileId    := Row.SourceFileId;
  Result.UnitName  := Row.UnitName;
  Result.Name      := Row.RoutineName;
  Result.FirstLine := Row.Line;
  FGroups.Add(Result);
  FByMethod.Add(Key, Result);
end;

function TUncoveredList.RanLinesOf(FileId: Int64): TArray<Integer>;
begin
  Result := nil;
  var RanLines: TList<Integer>;
  if not FRan.TryGetValue(FileId, RanLines) then
    Exit;
  Result := RanLines.ToArray;
  TArray.Sort<Integer>(Result);
end;

// A routine is named with its unit only when the file is not the unit's own
// (a generic instantiated elsewhere, an include file).
function TUncoveredList.ShownName(Group: TRoutineGroup; const Path: string): string;
begin
  Result := Group.Name;
  if (Group.UnitName <> '') and not SameText(Group.UnitName, ChangeFileExt(ExtractFileName(Path), '')) then
    Result := Group.UnitName + '.' + Result;
end;

procedure TUncoveredList.Count(out Routines, UncoveredLines, LinesSeen: Integer);
begin
  Routines := 0;
  UncoveredLines := 0;
  LinesSeen := 0;
  for var Group in FGroups do begin
    Inc(LinesSeen, Group.Lines);
    if Group.Uncovered.Count = 0 then
      Continue;
    Inc(Routines);
    Inc(UncoveredLines, Group.Uncovered.Count);
  end;
end;

procedure TUncoveredList.AppendRows(Text: TStringBuilder; Top, Routines: Integer);
begin
  Text.AppendFormat('%6s %6s %6s  %s', ['uncov', 'lines', 'first', 'routine: lines that did not run']).Append(EOL);
  var Shown := 0;
  var LastFile: Int64 := -1;
  var Path := '';
  var Ran: TArray<Integer> := nil;
  for var Group in FGroups do begin
    if Group.Uncovered.Count = 0 then
      Continue;
    if (Top > 0) and (Shown = Top) then begin
      Text.AppendFormat('(%d of %d routines shown; raise top or narrow by file, unit or routine)',
        [Shown, Routines]).Append(EOL);
      Exit;
    end;
    if Group.FileId <> LastFile then begin
      LastFile := Group.FileId;
      if not FPaths.TryGetValue(Group.FileId, Path) then
        Path := '';
      Ran := RanLinesOf(Group.FileId);
      Text.Append(Path).Append(EOL);
    end;
    Text.AppendFormat('%6d %6d %6d  %s: %s', [Group.Uncovered.Count, Group.Lines, Group.FirstLine,
      ShownName(Group, Path), RangesText(Group.Uncovered, Ran)]).Append(EOL);
    Inc(Shown);
  end;
end;

function CoverageUncoveredText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageUncoveredOptions): string;
begin
  var Totals := Store.Totals;
  var FileId: Int64 := 0;
  if Options.SourceFile.Trim <> '' then
    FileId := TheSourceFile(Store, Options.SourceFile).Id;
  var Narrowed := '';
  if Options.SourceFile.Trim <> '' then
    Narrowed := Narrowed + ' file=' + Options.SourceFile.Trim;
  if Options.UnitPattern.Trim <> '' then
    Narrowed := Narrowed + ' unit=' + Options.UnitPattern.Trim;
  if Options.RoutinePattern.Trim <> '' then
    Narrowed := Narrowed + ' routine=' + Options.RoutinePattern.Trim;
  if Narrowed = '' then
    Narrowed := ' the whole session';

  var List := TUncoveredList.Create(Store, FileId, Options);
  var Text := TStringBuilder.Create;
  try
    var Routines, UncoveredLines, LinesSeen: Integer;
    List.Count(Routines, UncoveredLines, LinesSeen);
    Text.Append(Header(Info, State, Totals));
    Text.AppendFormat('uncovered: %d line(s) in %d routine(s), of %d routine(s) with %d line(s) of code in%s',
      [UncoveredLines, Routines, List.Groups.Count, LinesSeen, Narrowed]).Append(EOL);
    if List.Groups.Count = 0 then
      Text.Append('(nothing of the session matches)')
    else if Routines = 0 then
      Text.Append('(every line ran)')
    else
      List.AppendRows(Text, Options.Top, Routines);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
    List.Free;
  end;
end;

function Sha256OfFile(const Path: string): string;
begin
  var Sha := THashSHA2.Create(THashSHA2.TSHA2Version.SHA256);
  Sha.Update(TFile.ReadAllBytes(Path));
  Result := Sha.HashAsString;
end;

// Reads the source text of a file of the session; the note says what a reader
// of the listing has to know about it, or is empty.
function LoadSourceText(const SourceFile: TStoreSourceFile; Source: TStrings): string;
begin
  if (SourceFile.ResolvedPath = '') or not FileExists(SourceFile.ResolvedPath) then
    Exit('note: the source text is not on this machine; only the lines with code are listed');
  Source.LoadFromFile(SourceFile.ResolvedPath);
  if (SourceFile.ContentHash = '') or SameText(Sha256OfFile(SourceFile.ResolvedPath), SourceFile.ContentHash) then
    Exit('');
  Result := 'note: the file changed on disk since the session recorded it; the hits may sit beside other ' +
    'lines than the ones that ran';
end;

// The lines of the routines a pattern names: the lines with code, and the
// routine's own extent when it lies in this file (a routine keeps its extent
// in its own file, and the rows of a generic are in another), so that its
// header and its `end` are listed with it. Returns the routines matched.
function LinesOfRoutines(Store: TProfileStore; SourceFileId: Int64; const RoutinePattern: string;
  Lines: TDictionary<Integer, Boolean>): Integer;
begin
  var Matched := TDictionary<Int64, Boolean>.Create;
  try
    for var Row in Store.RoutineLines(SourceFileId, False) do begin
      if not RoutineMatches(RoutinePattern, Row.UnitName, Row.RoutineName) then
        Continue;
      Lines.AddOrSetValue(Row.Line, True);
      var IsNew := not Matched.ContainsKey(Row.MethodId);
      Matched.AddOrSetValue(Row.MethodId, True);
      var ExtentIsHere := (Row.Line >= Row.RoutineFirstLine) and (Row.Line <= Row.RoutineLastLine);
      if (RoutinePattern.Trim = '') or (not IsNew) or not ExtentIsHere then
        Continue;
      for var L := Max(1, Row.RoutineFirstLine) to Row.RoutineLastLine do
        Lines.AddOrSetValue(L, True);
    end;
    Result := Matched.Count;
  finally
    Matched.Free;
  end;
end;

// Which lines a narrowed listing shows: the lines of the routines asked for
// (every routine when none is), only the uncovered ones when asked, each with
// its context.
function WantedLines(Store: TProfileStore; SourceFileId: Int64; const Options: TCoverageAnnotateOptions;
  ByLine: TDictionary<Integer, TCoverageLineRow>; Wanted: TDictionary<Integer, Boolean>): Integer;
begin
  var Context := Max(0, Options.Context);
  var Candidates := TDictionary<Integer, Boolean>.Create;
  try
    Result := LinesOfRoutines(Store, SourceFileId, Options.RoutinePattern, Candidates);
    for var L in Candidates.Keys do begin
      var Row: TCoverageLineRow;
      var DidNotRun := ByLine.TryGetValue(L, Row) and (Row.Hits = 0);
      if Options.OnlyUncovered and not DidNotRun then
        Continue;
      for var Near := Max(1, L - Context) to L + Context do
        Wanted.AddOrSetValue(Near, True);
    end;
  finally
    Candidates.Free;
  end;
end;

// The table of an annotated source: line, hits, text. Wanted = nil lists the
// whole file. Returns the lines printed.
function AppendAnnotatedLines(Text: TStringBuilder; Source: TStrings; ByLine: TDictionary<Integer, TCoverageLineRow>;
  Wanted: TDictionary<Integer, Boolean>; LastLine: Integer): Integer;
begin
  Result := 0;
  var Previous := 0;
  for var L := 1 to LastLine do begin
    var Row: TCoverageLineRow;
    var HasCode := ByLine.TryGetValue(L, Row);
    if (Wanted <> nil) and not Wanted.ContainsKey(L) then
      Continue;
    // Without the source text there is nothing to show for a line without code.
    if (Source.Count = 0) and not HasCode then
      Continue;
    if (Previous <> 0) and (L <> Previous + 1) and (Source.Count > 0) then
      Text.Append('   ...').Append(EOL);
    Previous := L;
    var Hits := '';
    if HasCode then
      Hits := HitsText(Row.Hits, Row.HitsExact);
    var Code := '';
    if L <= Source.Count then
      Code := Source[L - 1];
    Text.Append(Format('%6d %6s  %s', [L, Hits, Code]).TrimRight).Append(EOL);
    Inc(Result);
  end;
end;

function CoverageAnnotateText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageAnnotateOptions): string;
begin
  if Options.SourceFile.Trim = '' then
    raise ECoverageReportError.Create('sourceFile is required: a file name or path of the session ' +
      '(coverage_summary by file lists them).');
  var SourceFile := TheSourceFile(Store, Options.SourceFile);
  var Totals := Store.Totals;
  var Lines := Store.LinesOfFile(SourceFile.Id);
  var ByLine := TDictionary<Integer, TCoverageLineRow>.Create;
  var Wanted: TDictionary<Integer, Boolean> := nil;
  var Source := TStringList.Create;
  var Text := TStringBuilder.Create;
  try
    var Ran := 0;
    var LastCodeLine := 0;
    for var Line in Lines do begin
      ByLine.AddOrSetValue(Line.Line, Line);
      LastCodeLine := Max(LastCodeLine, Line.Line);
      if Line.Hits > 0 then
        Inc(Ran);
    end;
    var SourceNote := LoadSourceText(SourceFile, Source);
    var RoutinesMatched := 0;
    if Options.OnlyUncovered or (Options.RoutinePattern.Trim <> '') then begin
      Wanted := TDictionary<Integer, Boolean>.Create;
      RoutinesMatched := WantedLines(Store, SourceFile.Id, Options, ByLine, Wanted);
    end;

    Text.AppendFormat('%s  session=%s state=%s', [SourceFile.DisplayPath, Info.Id, State]).Append(EOL);
    var Legend := 'hits: 0 = has code and did not run; blank = no code';
    if not Totals.AllHitsExact then
      Legend := 'hits: "N+" = ran, at least N times (not counted); 0 = has code and did not run; blank = no code';
    Text.AppendFormat('%s. %d of %d line(s) with code ran (%s)', [Legend, Ran, Length(Lines),
      PercentText(Ran, Length(Lines))]).Append(EOL);
    if SourceNote <> '' then
      Text.Append(SourceNote).Append(EOL);
    if Options.RoutinePattern.Trim <> '' then
      Text.AppendFormat('routine "%s": %d routine(s) of this file match', [Options.RoutinePattern.Trim,
        RoutinesMatched]).Append(EOL);
    Text.AppendFormat('%6s %6s  %s', ['line', 'hits', 'source']).Append(EOL);
    if AppendAnnotatedLines(Text, Source, ByLine, Wanted, Max(Source.Count, LastCodeLine)) = 0 then
      Text.Append('(no line to show: nothing matches)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
    Source.Free;
    Wanted.Free;
    ByLine.Free;
  end;
end;

procedure AppendRuns(Text: TStringBuilder; Store: TProfileStore);
begin
  Text.Append(EOL).Append('runs:').Append(EOL);
  for var Run in Store.Runs do begin
    var Line := Format('  #%d %s', [Run.Id, ExtractFileName(Run.ProgramPath)]);
    if Run.Arguments <> '' then
      Line := Line + Format(' args="%s"', [Run.Arguments]);
    Line := Line + Format(' state=%s', [Run.State.ToLower]);
    if Run.HasExitCode then
      Line := Line + Format(' exit=%d', [Run.ExitCode]);
    Line := Line + Format(' stops=%d started=%s', [Run.Stops, Run.StartedUtc]);
    if Run.EndedUtc <> '' then
      Line := Line + ' ended=' + Run.EndedUtc;
    if Run.Note <> '' then
      Line := Line + Format(' (%s)', [Run.Note]);
    Text.Append(Line).Append(EOL);
  end;
end;

// A table of a summary without its own header: the first Top rows.
procedure AppendSummaryRows(Text: TStringBuilder; const Rows: TArray<TCoverageSummaryRow>; Top: Integer;
  const NameColumn: string);
begin
  Text.AppendFormat('%8s %8s %7s  %s', ['lines', 'covered', '%', NameColumn]).Append(EOL);
  for var I := 0 to Min(Top, Length(Rows)) - 1 do
    Text.AppendFormat('%8d %8d %7s  %s', [Rows[I].Lines, Rows[I].LinesCovered,
      PercentText(Rows[I].LinesCovered, Rows[I].Lines), Rows[I].Name]).Append(EOL);
end;

procedure AppendNotices(Text: TStringBuilder; Store: TProfileStore);
begin
  var Notices := Store.Notices;
  if Length(Notices) = 0 then
    Exit;
  Text.Append(EOL).AppendFormat('notices (%d of %d):', [Min(REPORT_NOTICES, Length(Notices)),
    Length(Notices)]).Append(EOL);
  for var I := 0 to Min(REPORT_NOTICES, Length(Notices)) - 1 do begin
    var Where := Notices[I].Module;
    if Notices[I].SourceFile <> '' then
      Where := (Where + ' ' + ExtractFileName(Notices[I].SourceFile)).Trim;
    Text.AppendFormat('  %s [%s] %s', [Notices[I].Kind, Where, Notices[I].Detail]).Append(EOL);
  end;
end;

function ProfileReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;
begin
  var Totals := Store.Totals;
  var Text := TStringBuilder.Create;
  try
    Text.Append(CoverageSessionLine(Info, State, Totals)).Append(EOL);
    Text.AppendFormat('package=%s created=%s', [Info.Package, Info.CreatedUtc]).Append(EOL);
    Text.AppendFormat('database=%s', [Info.DatabasePath]).Append(EOL);
    var Row := Store.Session;
    if Row.Error <> '' then
      Text.AppendFormat('error: %s', [Row.Error]).Append(EOL);
    Text.Append(CoverageTotalLine(Totals)).Append(EOL);
    Text.Append(HitsLegend(Totals)).Append(EOL);
    Text.AppendFormat('lines=%d covered=%d (%s)  routines=%d covered=%d  files=%d covered=%d',
      [Totals.Lines, Totals.LinesCovered, PercentText(Totals.LinesCovered, Totals.Lines), Totals.Methods,
       Totals.MethodsCovered, Totals.Files, Totals.FilesCovered]).Append(EOL);
    AppendRuns(Text, Store);
    Text.Append(EOL).Append('modules:').Append(EOL);
    AppendSummaryRows(Text, Store.Summary(TCoverageSummaryKind.cskModule), MaxInt, 'module');
    var Units := Store.Summary(TCoverageSummaryKind.cskUnit);
    Text.Append(EOL).AppendFormat('units, most uncovered lines first (%d of %d):',
      [Min(REPORT_TOP_ROWS, Length(Units)), Length(Units)]).Append(EOL);
    AppendSummaryRows(Text, Units, REPORT_TOP_ROWS, 'unit');
    AppendNotices(Text, Store);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
  end;
end;

// One row of the list of sessions; the store is opened for it and closed.
function SessionRow(Registry: TProfileSessionRegistry; const Info: TProfileSessionInfo;
  const LiveSessionId, LiveState: string): string;
begin
  var State := 'unreadable';
  var Lines: Int64 := 0;
  var Covered: Int64 := 0;
  try
    var Store := Registry.OpenStore(Info.Id, True);
    try
      State := StoredSessionState(Store);
      var Totals := Store.Totals;
      Lines   := Totals.Lines;
      Covered := Totals.LinesCovered;
    finally
      Store.Free;
    end;
  except
    // A database this build cannot read is a row that says so, not the end
    // of the list.
    on E: Exception do
      State := 'unreadable';
  end;
  if (LiveSessionId <> '') and SameText(Info.Id, LiveSessionId) then
    State := LiveState;
  Result := Format('%-10s %8d %8d %7s  %s  mode=%s package=%s', [State, Lines, Covered,
    PercentText(Covered, Lines), Info.Id, Info.Mode, Info.Package]);
  if Info.Name <> '' then
    Result := Result + Format(' name="%s"', [Info.Name]);
end;

function ProfileSessionsText(Registry: TProfileSessionRegistry; MaxRows: Integer;
  const LiveSessionId, LiveState: string): string;
begin
  var Limit := MaxRows;
  if Limit <= 0 then
    Limit := DEFAULT_SESSION_ROWS;
  var All := Registry.Sessions;
  if Length(All) = 0 then
    Exit(Format('No sessions under %s.', [Registry.Root]));
  var Text := TStringBuilder.Create;
  try
    Text.AppendFormat('sessions root: %s  (%d of %d, newest first)', [Registry.Root, Min(Limit, Length(All)),
      Length(All)]).Append(EOL);
    Text.AppendFormat('%-10s %8s %8s %7s  %s', ['state', 'lines', 'covered', '%', 'session']).Append(EOL);
    for var I := 0 to Min(Limit, Length(All)) - 1 do
      Text.Append(SessionRow(Registry, All[I], LiveSessionId, LiveState)).Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
  end;
end;

end.
