unit SamplingReport;

// The text a front end shows for a sampling session (docs/PROFILER_COVERAGE_PLAN.md,
// "MCP tool surface"; the layouts are in docs/MCP_SERVER.md, "Sampling"):
// fixed-width tables with a header, read from the session's database, in the
// layout of the reference profiler's sampling tables.
//
// What a number is: a sample is one thread at one tick of the sampler.
// Inclusive counts a sample once when the routine is anywhere on the thread's
// stack, exclusive when it is the leaf. The _cpu columns count only the samples
// of a thread that ran since its previous tick (its cycle counter moved) and
// whose leaf is not a wait frame. Every report says so in its header, with the
// interval the collection really got.
//
// The unit reads a TProfileStore and knows no session, no process and no front
// end. Numbers are formatted the same on every machine.

{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils,
  ProfileStore, ProfileSessions, CoverageReport;

type
  /// <summary>What a list of routines shows.</summary>
  TSamplingHotspotOptions = record
    /// <summary>Rows to show; 0 or less for all.</summary>
    Top: Integer;
    /// <summary>Only routines whose name matches (see <c>NameMatches</c>).</summary>
    Filter: string;
    /// <summary>Ordered by exclusive samples (True) or inclusive ones.</summary>
    ByExclusive: Boolean;
    /// <summary>Ordered by the _cpu column, wait frames and rows without CPU
    /// samples left out.</summary>
    CpuOnly: Boolean;
  end;

/// <summary>Whether a session was collected by sampling.</summary>
/// <param name="Store">The session's store.</param>
function IsSamplingSession(Store: TProfileStore): Boolean;

/// <summary>The routines with the most samples.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">Order, rows, filter.</param>
function SamplingHotspotsText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TSamplingHotspotOptions): string;

/// <summary>The children of one node of the call tree, largest first; the
/// thread roots for node 0.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="NodeId">The node to expand; 0 for the roots.</param>
/// <param name="Top">Rows; 0 or less for all.</param>
function SamplingTreeText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  NodeId: Int64; Top: Integer): string;

/// <summary>The callers (or callees) of one routine, with the samples of each
/// edge.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Routine">A method id, or a name or pattern that the routine's
/// full name matches; of several, the one with the most inclusive samples.</param>
/// <param name="Callers">Callers (True) or callees.</param>
/// <param name="Top">Rows; 0 or less for all.</param>
/// <exception cref="ECoverageReportError">No routine of the session matches.</exception>
function SamplingEdgesText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Routine: string; Callers: Boolean; Top: Integer): string;

/// <summary>Every thread sampled: its samples, its CPU samples, when it was
/// seen and the routine it spent most samples in.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
function SamplingThreadsText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;

/// <summary>A source file with the samples of each line beside it.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
/// <param name="Options">File, routine, context (OnlyUncovered is refused).</param>
/// <exception cref="ECoverageReportError">The file is not in the session, or
/// several files match.</exception>
function SamplingAnnotateText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageAnnotateOptions): string;

/// <summary>The summary of a sampling session and where its database is.</summary>
/// <param name="Store">The session's store.</param>
/// <param name="Info">The session.</param>
/// <param name="State">Its state, lowercase.</param>
function SamplingReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;

implementation

uses
  System.Classes, System.Math, System.Generics.Collections,
  SqliteApi;

const
  EOL = #13#10;
  REPORT_TOP_ROWS = 10;
  THREAD_ROOT_METHOD = -1;
  LEGEND = 'counts are samples (one thread at one tick); incl = routine on the stack, excl = routine on top; ' +
    'cpu, *_cpu = only ticks in which the thread ran and was not in a wait (how: ran = ran, waits included)';

type
  TSampleCounts = record
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  TSampleTotals = record
    Samples, CpuSamples: Int64;
    DurationMs: Double;
    Note: string;
  end;

function Invariant: TFormatSettings;
begin
  Result := TFormatSettings.Invariant;
end;

function IsSamplingSession(Store: TProfileStore): Boolean;
begin
  Result := SameText(Store.Session.Mode, PROFILE_MODE_SAMPLING);
end;

function ReadCounts(Query: TSqliteStatement; First: Integer): TSampleCounts;
begin
  Result.Inclusive    := Query.ColumnInt64(First);
  Result.Exclusive    := Query.ColumnInt64(First + 1);
  Result.InclusiveCpu := Query.ColumnInt64(First + 2);
  Result.ExclusiveCpu := Query.ColumnInt64(First + 3);
end;

// Every sample is under one thread root, so the roots add up to the totals.
function Totals(Store: TProfileStore): TSampleTotals;
begin
  Result := Default(TSampleTotals);
  var Db := Store.Database;
  var Query := Db.Prepare('SELECT COALESCE(SUM(inclusive), 0), COALESCE(SUM(inclusive_cpu), 0) FROM sample_tree ' +
    'WHERE parent_id IS NULL');
  try
    if Query.Step then begin
      Result.Samples    := Query.ColumnInt64(0);
      Result.CpuSamples := Query.ColumnInt64(1);
    end;
  finally
    Query.Free;
  end;
  Query := Db.Prepare('SELECT COALESCE(duration_ms, 0) FROM session LIMIT 1');
  try
    if Query.Step then
      Result.DurationMs := Query.ColumnDouble(0);
  finally
    Query.Free;
  end;
  Query := Db.Prepare('SELECT COALESCE(note, '''') FROM segment ORDER BY id DESC LIMIT 1');
  try
    if Query.Step then
      Result.Note := Query.ColumnText(0);
  finally
    Query.Free;
  end;
end;

function PercentOf(Value, Total: Int64): string;
begin
  if Total <= 0 then
    Exit('-');
  Result := Format('%.1f%%', [100.0 * Value / Total], Invariant);
end;

function Header(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Totals: TSampleTotals): string;
begin
  // cpu here is the *_cpu of the legend, wait frames left out; the `how:`
  // line's `ran` counts them in.
  Result := Format('session=%s mode=%s state=%s samples=%d cpu=%d duration=%.1f s', [Info.Id, Info.Mode, State,
    Totals.Samples, Totals.CpuSamples, Totals.DurationMs / 1000], Invariant);
  if Info.Name <> '' then
    Result := Result + Format(' name="%s"', [Info.Name]);
  Result := Result + EOL + LEGEND + EOL;
  if Totals.Note <> '' then
    Result := Result + 'how: ' + Totals.Note + EOL;
end;

function WaitMark(IsWait: Boolean): string;
begin
  Result := '';
  if IsWait then
    Result := '  [wait]';
end;

function RowsWanted(Top: Integer): Integer;
begin
  Result := Top;
  if Result <= 0 then
    Result := MaxInt;
end;

function SamplingHotspotsText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TSamplingHotspotOptions): string;
const
  COLUMNS: array[Boolean, Boolean] of string = (('s.inclusive', 's.inclusive_cpu'), ('s.exclusive',
    's.exclusive_cpu'));
begin
  var Sums := Totals(Store);
  var OrderColumn := COLUMNS[Options.ByExclusive, Options.CpuOnly];
  var Total := Sums.Samples;
  var Of_ := 'samples';
  if Options.CpuOnly then begin
    Total := Sums.CpuSamples;
    Of_ := 'cpu samples';
  end;
  var Text := TStringBuilder.Create;
  var Query := Store.Database.Prepare('SELECT s.method_id, m.full_name, m.is_wait_frame, s.inclusive, s.exclusive, ' +
    's.inclusive_cpu, s.exclusive_cpu FROM sample_stat s JOIN method m ON m.id = s.method_id ORDER BY ' +
    OrderColumn + ' DESC, s.inclusive DESC, m.full_name');
  try
    Text.Append(Header(Store, Info, State, Sums));
    var Order := 'inclusive';
    if Options.ByExclusive then
      Order := 'exclusive';
    if Options.CpuOnly then
      Order := Order + '_cpu, wait frames left out';
    Text.AppendFormat('%5s %8s %8s %8s %8s %7s  %s', ['id', 'incl', 'excl', 'incl_cpu', 'excl_cpu', '%',
      Format('routine   (ordered by %s; %% of %d %s)', [Order, Total, Of_])]).Append(EOL);
    var Shown := 0;
    var Wanted := RowsWanted(Options.Top);
    while (Shown < Wanted) and Query.Step do begin
      var Name := Query.ColumnText(1);
      var IsWait := Query.ColumnInt64(2) <> 0;
      var Counts := ReadCounts(Query, 3);
      var Value := Counts.Inclusive;
      if Options.ByExclusive then
        Value := Counts.Exclusive;
      if Options.CpuOnly then begin
        Value := Counts.InclusiveCpu;
        if Options.ByExclusive then
          Value := Counts.ExclusiveCpu;
        if IsWait or (Value = 0) then
          Continue;
      end;
      if not NameMatches(Options.Filter, Name) then
        Continue;
      Text.AppendFormat('%5d %8d %8d %8d %8d %7s  %s%s', [Query.ColumnInt64(0), Counts.Inclusive, Counts.Exclusive,
        Counts.InclusiveCpu, Counts.ExclusiveCpu, PercentOf(Value, Total), Name, WaitMark(IsWait)]).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(no routine to show: no samples, or nothing matches)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Query.Free;
    Text.Free;
  end;
end;

function SamplingTreeText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  NodeId: Int64; Top: Integer): string;
begin
  var Sums := Totals(Store);
  var Where := 'st.parent_id IS NULL';
  if NodeId > 0 then
    Where := 'st.parent_id = :node';
  var Text := TStringBuilder.Create;
  var Query := Store.Database.Prepare('SELECT st.id, st.depth, st.inclusive, st.exclusive, st.inclusive_cpu, ' +
    'st.exclusive_cpu, st.method_id, COALESCE(m.full_name, ''''), COALESCE(m.is_wait_frame, 0), ' +
    'COALESCE(t.os_tid, 0), EXISTS (SELECT 1 FROM sample_tree c WHERE c.parent_id = st.id) FROM sample_tree st ' +
    'LEFT JOIN method m ON m.id = st.method_id LEFT JOIN thread t ON t.id = st.thread_id WHERE ' + Where +
    ' ORDER BY st.inclusive DESC, st.id');
  try
    if NodeId > 0 then
      Query.BindInt64(':node', NodeId);
    Text.Append(Header(Store, Info, State, Sums));
    if NodeId > 0 then
      Text.AppendFormat('children of node %d', [NodeId]).Append(EOL)
    else
      Text.Append('thread roots').Append(EOL);
    Text.AppendFormat('%6s %5s %8s %8s %8s %8s  %s', ['node', 'depth', 'incl', 'excl', 'incl_cpu', 'excl_cpu',
      'routine']).Append(EOL);
    var Shown := 0;
    var Wanted := RowsWanted(Top);
    while (Shown < Wanted) and Query.Step do begin
      var Counts := ReadCounts(Query, 2);
      var Name := Query.ColumnText(7);
      if Query.ColumnInt64(6) = THREAD_ROOT_METHOD then
        Name := Format('thread %d', [Query.ColumnInt64(9)]);
      var More := '';
      if Query.ColumnInt64(10) <> 0 then
        More := ' +';
      Text.AppendFormat('%6d %5d %8d %8d %8d %8d  %s%s%s', [Query.ColumnInt64(0), Query.ColumnInt64(1),
        Counts.Inclusive, Counts.Exclusive, Counts.InclusiveCpu, Counts.ExclusiveCpu, Name,
        WaitMark(Query.ColumnInt64(8) <> 0), More]).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(no children)').Append(EOL)
    else
      Text.Append('(+ = has children: pass its node to profile_tree to expand; node ids hold until the next ' +
        'snapshot of a running collection)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Query.Free;
    Text.Free;
  end;
end;

// The method a routine argument names: its id, else the routine with the most
// inclusive samples among those whose name matches.
function ResolveRoutine(Store: TProfileStore; const Routine: string; out Name: string): Int64;
begin
  Result := 0;
  Name := '';
  var Wanted := Routine.Trim;
  if Wanted = '' then
    raise ECoverageReportError.Create('routine is required: a method id (the id column of profile_hotspots) or ' +
      'a name such as TWidget.Paint.');
  var Id: Int64;
  var Query := Store.Database.Prepare('SELECT s.method_id, m.full_name FROM sample_stat s JOIN method m ON ' +
    'm.id = s.method_id ORDER BY s.inclusive DESC');
  try
    var IsId := TryStrToInt64(Wanted, Id);
    var Matching := 0;
    while Query.Step do begin
      var Candidate := Query.ColumnText(1);
      var Hit := (IsId and (Query.ColumnInt64(0) = Id)) or ((not IsId) and NameMatches(Wanted, Candidate));
      if not Hit then
        Continue;
      Inc(Matching);
      if Result = 0 then begin
        Result := Query.ColumnInt64(0);
        Name := Candidate;
      end;
    end;
    if Result = 0 then
      raise ECoverageReportError.CreateFmt('No sampled routine of the session matches "%s" (profile_hotspots lists ' +
        'them with their ids).', [Wanted]);
    if Matching > 1 then
      Name := Name + Format('  (the one with the most samples of %d that match "%s")', [Matching, Wanted]);
  finally
    Query.Free;
  end;
end;

function SamplingEdgesText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Routine: string; Callers: Boolean; Top: Integer): string;
begin
  var Name: string;
  var Id := ResolveRoutine(Store, Routine, Name);
  var Sums := Totals(Store);
  var Sql := 'SELECT e.caller_method_id, m.full_name, m.is_wait_frame, e.samples FROM sample_edge e JOIN method m ' +
    'ON m.id = e.caller_method_id WHERE e.callee_method_id = :id ORDER BY e.samples DESC, m.full_name';
  var Title := 'callers of #%d %s';
  if not Callers then begin
    Sql := 'SELECT e.callee_method_id, m.full_name, m.is_wait_frame, e.samples FROM sample_edge e JOIN method m ' +
      'ON m.id = e.callee_method_id WHERE e.caller_method_id = :id ORDER BY e.samples DESC, m.full_name';
    Title := 'callees of #%d %s';
  end;
  var Text := TStringBuilder.Create;
  var Query := Store.Database.Prepare(Sql);
  try
    Query.BindInt64(':id', Id);
    Text.Append(Header(Store, Info, State, Sums));
    Text.AppendFormat(Title, [Id, Name]).Append(EOL);
    Text.AppendFormat('%5s %8s  %s', ['id', 'samples', 'routine   (samples in which the two stood next to ' +
      'each other on a stack)']).Append(EOL);
    var Shown := 0;
    var Wanted := RowsWanted(Top);
    while (Shown < Wanted) and Query.Step do begin
      Text.AppendFormat('%5d %8d  %s%s', [Query.ColumnInt64(0), Query.ColumnInt64(3), Query.ColumnText(1),
        WaitMark(Query.ColumnInt64(2) <> 0)]).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(none)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Query.Free;
    Text.Free;
  end;
end;

// The routine a thread spent most samples in, as a leaf.
function BusiestLeaf(Store: TProfileStore; ThreadRow: Int64): string;
begin
  Result := '';
  var Query := Store.Database.Prepare('SELECT m.full_name, m.is_wait_frame FROM sample_tree st JOIN method m ON ' +
    'm.id = st.method_id WHERE st.thread_id = :t AND st.exclusive > 0 GROUP BY st.method_id ORDER BY ' +
    'SUM(st.exclusive) DESC LIMIT 1');
  try
    Query.BindInt64(':t', ThreadRow);
    if Query.Step then
      Result := Query.ColumnText(0) + WaitMark(Query.ColumnInt64(1) <> 0);
  finally
    Query.Free;
  end;
end;

procedure AppendThreads(Text: TStringBuilder; Store: TProfileStore);
begin
  var Query := Store.Database.Prepare('SELECT t.id, t.os_tid, COALESCE(t.name, ''''), t.samples, ' +
    'COALESCE(r.inclusive_cpu, 0), COALESCE(t.first_ms, 0), COALESCE(t.last_ms, 0) FROM thread t LEFT JOIN ' +
    'sample_tree r ON r.parent_id IS NULL AND r.thread_id = t.id ORDER BY t.samples DESC, t.id');
  try
    Text.AppendFormat('%7s %8s %8s %6s %9s %9s  %s', ['tid', 'samples', 'cpu', '%cpu', 'first_ms', 'last_ms',
      'most samples in (as the leaf)']).Append(EOL);
    var Shown := 0;
    while Query.Step do begin
      var Samples := Query.ColumnInt64(3);
      var Cpu := Query.ColumnInt64(4);
      var Name := Query.ColumnText(2);
      var Leaf := BusiestLeaf(Store, Query.ColumnInt64(0));
      if Name <> '' then
        Leaf := Format('"%s" %s', [Name, Leaf]);
      Text.Append(Format('%7d %8d %8d %6s %9.0f %9.0f  %s', [Query.ColumnInt64(1), Samples, Cpu,
        PercentOf(Cpu, Samples), Query.ColumnDouble(5), Query.ColumnDouble(6), Leaf], Invariant)).Append(EOL);
      Inc(Shown);
    end;
    if Shown = 0 then
      Text.Append('(no thread was sampled)').Append(EOL);
  finally
    Query.Free;
  end;
end;

function SamplingThreadsText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;
begin
  var Text := TStringBuilder.Create;
  try
    Text.Append(Header(Store, Info, State, Totals(Store)));
    Text.Append('%cpu = the thread''s cpu samples of its samples').Append(EOL);
    AppendThreads(Text, Store);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
  end;
end;

// The samples of a file's lines, summed over the routines that hold each line.
function LineCounts(Store: TProfileStore; FileId: Int64; const RoutinePattern: string;
  Lines: TDictionary<Integer, TSampleCounts>; Wanted: TDictionary<Integer, Boolean>): Integer;
begin
  Result := 0;
  var Matched := TDictionary<Int64, Boolean>.Create;
  var Query := Store.Database.Prepare('SELECT sl.line, sl.inclusive, sl.exclusive, sl.inclusive_cpu, ' +
    'sl.exclusive_cpu, sl.method_id, m.full_name, COALESCE(m.source_start_line, 0), COALESCE(m.source_end_line, 0) ' +
    'FROM sample_line sl JOIN method m ON m.id = sl.method_id WHERE sl.source_file_id = :f');
  try
    Query.BindInt64(':f', FileId);
    while Query.Step do begin
      var Line := Integer(Query.ColumnInt64(0));
      var Here := ReadCounts(Query, 1);
      var Sum: TSampleCounts;
      if not Lines.TryGetValue(Line, Sum) then
        Sum := Default(TSampleCounts);
      Inc(Sum.Inclusive, Here.Inclusive);
      Inc(Sum.Exclusive, Here.Exclusive);
      Inc(Sum.InclusiveCpu, Here.InclusiveCpu);
      Inc(Sum.ExclusiveCpu, Here.ExclusiveCpu);
      Lines.AddOrSetValue(Line, Sum);
      if (Wanted = nil) or not NameMatches(RoutinePattern, Query.ColumnText(6)) then
        Continue;
      Wanted.AddOrSetValue(Line, True);
      if Matched.ContainsKey(Query.ColumnInt64(5)) then
        Continue;
      Matched.Add(Query.ColumnInt64(5), True);
      // The routine's extent, header and `end` included, when it is known.
      for var L := Integer(Query.ColumnInt64(7)) to Integer(Query.ColumnInt64(8)) do
        Wanted.AddOrSetValue(L, True);
    end;
    Result := Matched.Count;
  finally
    Query.Free;
    Matched.Free;
  end;
end;

function SamplingAnnotateText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string;
  const Options: TCoverageAnnotateOptions): string;
begin
  if Options.SourceFile.Trim = '' then
    raise ECoverageReportError.Create('sourceFile is required: a file name or path of the session.');
  if Options.OnlyUncovered then
    raise ECoverageReportError.Create('onlyUncovered is for coverage sessions; this is a sampling session.');
  var SourceFile := TheSourceFile(Store, Options.SourceFile);
  var Lines := TDictionary<Integer, TSampleCounts>.Create;
  var Wanted: TDictionary<Integer, Boolean> := nil;
  var Source := TStringList.Create;
  var Text := TStringBuilder.Create;
  try
    if Options.RoutinePattern.Trim <> '' then
      Wanted := TDictionary<Integer, Boolean>.Create;
    var Matched := LineCounts(Store, SourceFile.Id, Options.RoutinePattern, Lines, Wanted);
    var SourceNote := LoadSourceText(SourceFile, Source);
    var LastLine := Source.Count;
    var FileTotal := Default(TSampleCounts);
    for var Pair in Lines do begin
      LastLine := Max(LastLine, Pair.Key);
      Inc(FileTotal.Exclusive, Pair.Value.Exclusive);
      Inc(FileTotal.ExclusiveCpu, Pair.Value.ExclusiveCpu);
    end;
    // The context around the lines a routine filter selects.
    if Wanted <> nil then
      for var L in Wanted.Keys.ToArray do
        for var Near := Max(1, L - Max(0, Options.Context)) to L + Max(0, Options.Context) do
          Wanted.AddOrSetValue(Near, True);
    Text.AppendFormat('%s  session=%s state=%s', [SourceFile.DisplayPath, Info.Id, State]).Append(EOL);
    Text.Append('samples per line: excl = the program counter was on the line; incl = the line was on the stack ' +
      '(a call site, or the line itself); *_cpu = only ticks in which the thread ran; blank = no sample').Append(EOL);
    Text.AppendFormat('%d sample(s) on top in this file, %d of them cpu', [FileTotal.Exclusive,
      FileTotal.ExclusiveCpu]).Append(EOL);
    if SourceNote <> '' then
      Text.Append(SourceNote).Append(EOL);
    if Wanted <> nil then
      Text.AppendFormat('routine "%s": %d sampled routine(s) of this file match', [Options.RoutinePattern.Trim,
        Matched]).Append(EOL);
    Text.AppendFormat('%6s %7s %7s %8s %8s  %s', ['line', 'incl', 'excl', 'incl_cpu', 'excl_cpu', 'source']).Append(EOL);
    var Printed := 0;
    var Previous := 0;
    for var L := 1 to LastLine do begin
      var Counts: TSampleCounts;
      var HasSamples := Lines.TryGetValue(L, Counts);
      if (Wanted <> nil) and not Wanted.ContainsKey(L) then
        Continue;
      if (Source.Count = 0) and not HasSamples then
        Continue;
      if (Previous <> 0) and (L <> Previous + 1) and (Source.Count > 0) then
        Text.Append('   ...').Append(EOL);
      Previous := L;
      var Code := '';
      if L <= Source.Count then
        Code := Source[L - 1];
      if HasSamples then
        Text.Append(Format('%6d %7d %7d %8d %8d  %s', [L, Counts.Inclusive, Counts.Exclusive, Counts.InclusiveCpu,
          Counts.ExclusiveCpu, Code]).TrimRight).Append(EOL)
      else
        Text.Append(Format('%6d %7s %7s %8s %8s  %s', [L, '', '', '', '', Code]).TrimRight).Append(EOL);
      Inc(Printed);
    end;
    if Printed = 0 then
      Text.Append('(no line to show: nothing matches)').Append(EOL);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
    Source.Free;
    Wanted.Free;
    Lines.Free;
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

function SamplingReportText(Store: TProfileStore; const Info: TProfileSessionInfo; const State: string): string;
begin
  var Text := TStringBuilder.Create;
  try
    var Options := Default(TSamplingHotspotOptions);
    Options.Top := REPORT_TOP_ROWS;
    Options.ByExclusive := True;
    Options.CpuOnly := True;
    // The hotspots table carries the header.
    Text.Append(SamplingHotspotsText(Store, Info, State, Options)).Append(EOL);
    Text.AppendFormat('package=%s created=%s', [Info.Package, Info.CreatedUtc]).Append(EOL);
    Text.AppendFormat('database=%s', [Info.DatabasePath]).Append(EOL);
    var Row := Store.Session;
    if Row.Error <> '' then
      Text.AppendFormat('error: %s', [Row.Error]).Append(EOL);
    AppendRuns(Text, Store);
    Text.Append(EOL).Append('threads:').Append(EOL);
    AppendThreads(Text, Store);
    Result := Text.ToString.TrimRight;
  finally
    Text.Free;
  end;
end;

end.
