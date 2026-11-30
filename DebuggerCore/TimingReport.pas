unit TimingReport;

// The text a front end shows for a routine timing session
// (docs/PROFILER_COVERAGE_PLAN.md, "MCP tool surface"; the layouts are in
// docs/MCP_SERVER.md, "Routine timing"): fixed-width tables with a header,
// read from the session's database, in the layout of the reference profiler's
// profile_timings.
//
// What a number is. Times are elapsed time, measured with the processor's time
// stamp counter between a routine's entry and its exit, in the thread that ran
// it. total: from the routine's first instruction to its return, its callees
// included; an activation counts once, so a recursive routine's total is that
// of its outermost activations. self: total minus the time spent in timed
// callees (untimed code -- the RTL, the system -- stays in self). min / max:
// one activation's total. exc: activations an exception unwound past the
// routine's exit. The cost of the probes themselves is in the figures (no
// compensation): about the cost of two calls per timed call.
//
// The unit reads a TProfileStore and knows no session, no process and no front
// end. Numbers are formatted the same on every machine.

{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils,
  ProfileStore, ProfileSessions, CoverageReport;

type
  /// <summary>How profile_timings orders its rows.</summary>
  TTimingSort = (Total, Self_, Calls, Average, Max);

  /// <summary>What the table of routines shows.</summary>
  TTimingTableOptions = record
    /// <summary>Rows to show; 0 or less for all.</summary>
    Top: Integer;
    /// <summary>Only routines whose name matches (<c>NameMatches</c>).</summary>
    Filter: string;
    /// <summary>The order.</summary>
    Sort: TTimingSort;
  end;

/// <summary>Whether a session was collected by routine timing.</summary>
/// <param name="Store">The session's store.</param>
function IsTimingSession(Store: TProfileStore): Boolean;

/// <summary>Reads a sort name: total, self, calls, avg, max; empty is total.</summary>
/// <param name="Text">The name.</param>
/// <param name="Sort">The order.</param>
/// <returns>False for an unknown name.</returns>
function TryParseTimingSort(const Text: string; out Sort: TTimingSort): Boolean;

/// <summary>Calls, total, self, average, min, max and exception exits per
/// routine.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">Order, rows, filter.</param>
function TimingTableText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TTimingTableOptions): string;

/// <summary>The children of one node of the timed call tree, largest total
/// first; the thread roots for node 0.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="NodeId">The node to expand; 0 for the roots.</param>
/// <param name="Top">Rows; 0 or less for all.</param>
function TimingTreeText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  NodeId: Int64; Top: Integer): string;

/// <summary>The summary of a timing session and where its database is.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
function TimingReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;

implementation

uses
  System.Classes, SqliteApi;

const
  EOL = #13#10;
  REPORT_TOP_ROWS = 15;
  THREAD_ROOT_METHOD = -1;
  LEGEND = 'times are elapsed (rdtsc), probe cost included; total = routine and its callees, each activation ' +
    'once (recursion not counted twice); self = total minus timed callees; avg = total / calls; min / max = one ' +
    'activation; exc = activations left by an exception';

function Invariant: TFormatSettings;
begin
  Result := TFormatSettings.Invariant;
end;

function IsTimingSession(Store: TProfileStore): Boolean;
begin
  Result := SameText(Store.Session.Mode, PROFILE_MODE_INSTRUMENTING);
end;

function TryParseTimingSort(const Text: string; out Sort: TTimingSort): Boolean;
begin
  Result := True;
  var Name := Text.Trim.ToLower;
  if (Name = '') or (Name = 'total') then
    Sort := TTimingSort.Total
  else if Name = 'self' then
    Sort := TTimingSort.Self_
  else if Name = 'calls' then
    Sort := TTimingSort.Calls
  else if (Name = 'avg') or (Name = 'average') then
    Sort := TTimingSort.Average
  else if Name = 'max' then
    Sort := TTimingSort.Max
  else
    Result := False;
end;

function RowsWanted(Top: Integer): Integer;
begin
  Result := Top;
  if Result <= 0 then
    Result := MaxInt;
end;

function Header(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;
begin
  var Db := Store.Database;
  var Calls: Int64 := 0;
  var Routines: Int64 := 0;
  var Query := Db.Prepare('SELECT COALESCE(SUM(calls), 0), COUNT(*) FROM timing_stat');
  try
    if Query.Step then begin
      Calls := Query.ColumnInt64(0);
      Routines := Query.ColumnInt64(1);
    end;
  finally
    Query.Free;
  end;
  var DurationMs: Double := 0;
  Query := Db.Prepare('SELECT COALESCE(duration_ms, 0) FROM session LIMIT 1');
  try
    if Query.Step then
      DurationMs := Query.ColumnDouble(0);
  finally
    Query.Free;
  end;
  var Note := '';
  Query := Db.Prepare('SELECT COALESCE(note, '''') FROM segment ORDER BY id DESC LIMIT 1');
  try
    if Query.Step then
      Note := Query.ColumnText(0);
  finally
    Query.Free;
  end;
  Result := Format('session=%s mode=%s state=%s routines=%d calls=%d duration=%.1f s', [Info.Id, Info.Mode, State,
    Routines, Calls, DurationMs / 1000], Invariant);
  if Info.Name <> '' then
    Result := Result + Format(' name="%s"', [Info.Name]);
  Result := Result + EOL + LEGEND + EOL;
  if Note <> '' then
    Result := Result + 'how: ' + Note + EOL;
end;

function TimingTableText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TTimingTableOptions): string;
const
  ORDER: array[TTimingSort] of string = ('t.total_ns', 't.self_ns', 't.calls',
    'CAST(t.total_ns AS REAL) / MAX(t.calls, 1)', 't.max_ns');
  ORDER_NAME: array[TTimingSort] of string = ('total', 'self', 'calls', 'avg', 'max');
begin
  var Text := TStringBuilder.Create;
  var Query := Store.Database.Prepare('SELECT t.method_id, m.full_name, t.calls, t.total_ns, t.self_ns, t.min_ns, ' +
    't.max_ns, t.exception_leaves FROM timing_stat t JOIN method m ON m.id = t.method_id ORDER BY ' +
    ORDER[Options.Sort] + ' DESC, m.full_name');
  try
    Text.Append(Header(Store, Info, State));
    Text.AppendFormat('%5s %9s %11s %11s %9s %9s %9s %5s  %s', ['id', 'calls', 'total_ms', 'self_ms', 'avg_us',
      'min_us', 'max_us', 'exc', Format('routine   (ordered by %s)', [ORDER_NAME[Options.Sort]])]).Append(EOL);
    var Shown := 0;
    var Wanted := RowsWanted(Options.Top);
    while (Shown < Wanted) and Query.Step do begin
      var Name := Query.ColumnText(1);
      if not NameMatches(Options.Filter, Name) then
        Continue;
      var Calls := Query.ColumnInt64(2);
      var TotalNs := Query.ColumnInt64(3);
      var Average: Double := 0;
      if Calls > 0 then
        Average := TotalNs / 1e3 / Calls;
      Text.Append(Format('%5d %9d %11.3f %11.3f %9.1f %9.1f %9.1f %5d  %s', [Query.ColumnInt64(0), Calls,
        TotalNs / 1e6, Query.ColumnInt64(4) / 1e6, Average, Query.ColumnInt64(5) / 1e3, Query.ColumnInt64(6) / 1e3,
        Query.ColumnInt64(7), Name], Invariant)).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(no routine to show: nothing timed ran yet, or nothing matches)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Query.Free;
    Text.Free;
  end;
end;

function TimingTreeText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  NodeId: Int64; Top: Integer): string;
begin
  var Where := 'tt.parent_id IS NULL';
  if NodeId > 0 then
    Where := 'tt.parent_id = :node';
  var Text := TStringBuilder.Create;
  var Query := Store.Database.Prepare('SELECT tt.id, tt.depth, tt.calls, tt.total_ns, tt.self_ns, tt.method_id, ' +
    'COALESCE(m.full_name, ''''), COALESCE(t.os_tid, 0), EXISTS (SELECT 1 FROM timing_tree c WHERE c.parent_id = ' +
    'tt.id) FROM timing_tree tt LEFT JOIN method m ON m.id = tt.method_id LEFT JOIN thread t ON t.id = ' +
    'tt.thread_id WHERE ' + Where + ' ORDER BY tt.total_ns DESC, tt.id');
  try
    if NodeId > 0 then
      Query.BindInt64(':node', NodeId);
    Text.Append(Header(Store, Info, State));
    if NodeId > 0 then
      Text.AppendFormat('children of node %d', [NodeId]).Append(EOL)
    else
      Text.Append('thread roots (a root''s total is the sum of its children''s)').Append(EOL);
    Text.AppendFormat('%7s %5s %9s %11s %11s  %s', ['node', 'depth', 'calls', 'total_ms', 'self_ms', 'routine']).
      Append(EOL);
    var Shown := 0;
    var Wanted := RowsWanted(Top);
    while (Shown < Wanted) and Query.Step do begin
      var Name := Query.ColumnText(6);
      if Query.ColumnInt64(5) = THREAD_ROOT_METHOD then
        Name := Format('thread %d', [Query.ColumnInt64(7)]);
      var More := '';
      if Query.ColumnInt64(8) <> 0 then
        More := ' +';
      Text.Append(Format('%7d %5d %9d %11.3f %11.3f  %s%s', [Query.ColumnInt64(0), Query.ColumnInt64(1),
        Query.ColumnInt64(2), Query.ColumnInt64(3) / 1e6, Query.ColumnInt64(4) / 1e6, Name, More],
        Invariant)).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(no children)').Append(EOL)
    else
      Text.Append('(+ = has children: pass its node to profile_tree to expand)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Query.Free;
    Text.Free;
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

function TimingReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;
begin
  var Text := TStringBuilder.Create;
  try
    var Options := Default(TTimingTableOptions);
    Options.Top := REPORT_TOP_ROWS;
    Options.Sort := TTimingSort.Self_;
    // The table carries the header.
    Text.Append(TimingTableText(Store, Info, State, Options)).Append(EOL);
    Text.AppendFormat('package=%s created=%s', [Info.Package, Info.CreatedUtc]).Append(EOL);
    Text.AppendFormat('database=%s', [Info.DatabasePath]).Append(EOL);
    var Row := Store.Session;
    if Row.Error <> '' then
      Text.AppendFormat('error: %s', [Row.Error]).Append(EOL);
    AppendRuns(Text, Store);
    Text.Append(EOL).Append('threads:').Append(EOL);
    var Query := Store.Database.Prepare('SELECT id, os_tid, samples FROM thread ORDER BY samples DESC, id');
    try
      while Query.Step do
        Text.AppendFormat('  thread %d (os %d): %d timed calls', [Query.ColumnInt64(0), Query.ColumnInt64(1),
          Query.ColumnInt64(2)]).Append(EOL);
    finally
      Query.Free;
    end;
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
  end;
end;

end.
