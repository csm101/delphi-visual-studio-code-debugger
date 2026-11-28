unit McpProfilerTools;

// The profiler and coverage tools of the MCP server
// (docs/PROFILER_COVERAGE_PLAN.md, "MCP tool surface"; docs/MCP_SERVER.md,
// "Coverage").
//
// Argument parsing and transport, nothing else: what a collection is, how it
// runs, where its results live and what a report says are all in DebuggerCore
// (ProfilerHost, CoverageCollector, ProfileStore, CoverageReport). A front end
// that is not this server needs no code from here.
//
// Control tools (profile_start, profile_stop, profile_status) answer JSON like
// every other tool of the server. Query tools (profile_sessions,
// coverage_summary, coverage_uncovered, profile_annotate_source,
// profile_report) answer text tables. Every query reads the session's
// database, so it works with no debug session at all and after the program is
// gone.
//
// Nothing here reads a file of the user's VS Code configuration: what a
// collection measures comes through the tool's arguments.

interface

uses
  System.SysUtils, System.JSON,
  DebugSession, DebugSessionTypes;

const
  /// <summary>What the server tells a client about itself in `initialize`:
  /// the two workflows, in the order an agent runs them.</summary>
  SERVER_INSTRUCTIONS =
    'Delphi debugger and line coverage for Windows programs (64- and 32-bit; executables and ' +
    'runtime packages). ' +
    'Debugging: launch_project (or launch_debuggee / launch_from_config; attach_* for a running ' +
    'process) stops at entry -> set_breakpoint -> continue_and_wait -> get_locals / get_call_stack / ' +
    'evaluate_expression -> step_over / step_into / step_out -> terminate_debuggee. Every wait-class ' +
    'tool returns a snapshot of the new state. ' +
    'Coverage (which lines ran): pass profile: {"mode":"coverage"} to the launch tool to measure from ' +
    'the first instruction (it still stops at entry), or call profile_start on a live session to ' +
    'measure from now on -> run the program (continue_and_wait until state is exited, or profile_stop ' +
    'while it runs) -> coverage_summary -> coverage_uncovered -> profile_annotate_source; ' +
    'profile_report gives the overview. The scope defaults to the source files under sourceRoot ' +
    '(without one: the main module); narrow it with include / exclude. Results are kept in a ' +
    'database per session and stay readable after the debuggee is gone: profile_sessions lists ' +
    'them, and every query tool takes sessionId (default: the last session). Hits read "1+": the ' +
    'line ran, how often is not counted. The debugger stays usable while a collection runs.';

type
  /// <summary>What a profiler tool answers.</summary>
  TProfilerToolReply = record
    /// <summary>The call failed; <c>Text</c> says why.</summary>
    IsError: Boolean;
    /// <summary>A text table, or the error.</summary>
    Text: string;
    /// <summary>A JSON answer of a control tool; the caller owns it. Nil for
    /// a text answer.</summary>
    Json: TJSONValue;
  end;

/// <summary>Reads the `profile` argument of a launch or attach tool.</summary>
/// <param name="Args">The tool's arguments; may be nil.</param>
/// <param name="Spec">The collection asked for; <c>Spec.Requested</c> is False
/// when the call carries no `profile`.</param>
/// <param name="Error">Why the argument is refused.</param>
/// <returns>False for a malformed argument, a field this version does not
/// have, a mode that is not built or a scope entry that does not parse.</returns>
function TryParseProfileArg(Args: TJSONObject; out Spec: TProfileSpec; out Error: string): Boolean;

/// <summary>Whether a tool name is one this unit answers.</summary>
/// <param name="Name">The tool's name.</param>
function IsProfilerTool(const Name: string): Boolean;

/// <summary>Runs a profiler tool.</summary>
/// <param name="Session">The server's debug session; it owns the profiler.</param>
/// <param name="Name">The tool.</param>
/// <param name="Args">Its arguments; may be nil.</param>
/// <returns>The answer; never raises for a refused request.</returns>
function CallProfilerTool(Session: TDebugSession; const Name: string; Args: TJSONObject): TProfilerToolReply;

/// <summary>The collection of the debug session in three fields, for the
/// status and the snapshot: an agent that only debugs still learns that one is
/// running.</summary>
/// <param name="Session">The debug session.</param>
/// <returns><c>{sessionId, mode, state}</c>, owned by the caller; nil when no
/// collection was started in this debug session.</returns>
function CollectionToJson(Session: TDebugSession): TJSONObject;

implementation

uses
  ProfilerHost, CoverageCollector, CoverageReport, ProfileStore, ProfileSessions;

const
  DEFAULT_SUMMARY_ROWS   = 40;
  DEFAULT_UNCOVERED_ROWS = 50;
  DEFAULT_CONTEXT_LINES  = 2;
  // The fields of a collection this version reads, and the ones the plan
  // names for later: asking for one of those is refused by name rather than
  // ignored, so that nobody believes a reference or a pause is in force.
  KNOWN_FIELDS: array[0..4] of string = ('mode', 'include', 'exclude', 'name', 'acceptBreakpointBytesLeftBehind');
  LATER_FIELDS: array[0..5] of string = ('level', 'reference', 'exactCounts', 'intervalMs', 'appendTo',
    'startPaused');

function IsOneOf(const Text: string; const Items: array of string): Boolean;
begin
  for var Item in Items do
    if SameText(Text, Item) then
      Exit(True);
  Result := False;
end;

// A JSON string, and not a number: System.JSON derives TJSONNumber from
// TJSONString, so `is TJSONString` alone takes 7 for a text.
function IsJsonText(Value: TJSONValue): Boolean;
begin
  Result := (Value is TJSONString) and not (Value is TJSONNumber);
end;

// A list given as an array of strings, or as one string.
function TryReadList(Value: TJSONValue; const FieldName: string; out Items: TArray<string>;
  out Error: string): Boolean;
begin
  Items := nil;
  Error := '';
  if (Value = nil) or (Value is TJSONNull) then
    Exit(True);
  if IsJsonText(Value) then begin
    Items := [Value.Value];
    Exit(True);
  end;
  if not (Value is TJSONArray) then begin
    Error := Format('%s must be an array of strings such as ["unit:MyUnit*", "file:*.inc"].', [FieldName]);
    Exit(False);
  end;
  for var Item in TJSONArray(Value) do begin
    if not IsJsonText(Item) then begin
      Error := Format('%s must hold strings only (got %s).', [FieldName, Item.ToJSON]);
      Exit(False);
    end;
    Items := Items + [Item.Value];
  end;
  Result := True;
end;

// The fields of a collection, read from Source: the `profile` object of a
// launch tool, or the arguments of profile_start themselves. Where names the
// object in a message ("profile." or "").
function TryReadSpec(Source: TJSONObject; const Where: string; out Spec: TProfileSpec;
  out Error: string): Boolean;
begin
  Spec  := Default(TProfileSpec);
  Error := '';
  Spec.Mode := PROFILE_SPEC_COVERAGE;
  if Source = nil then
    Exit(TProfilerHost.ValidateSpec(Spec, '', Error));
  for var Pair in Source do begin
    var Key := Pair.JsonString.Value;
    if IsOneOf(Key, LATER_FIELDS) then begin
      Error := Format('%s%s is not available in this version: a collection takes mode, include, exclude ' +
        'and name.', [Where, Key]);
      Exit(False);
    end;
    if not IsOneOf(Key, KNOWN_FIELDS) then begin
      Error := Format('Unknown field %s%s; a collection takes mode, include, exclude and name.', [Where, Key]);
      Exit(False);
    end;
  end;
  Spec.Mode := Source.GetValue<string>('mode', PROFILE_SPEC_COVERAGE);
  if Spec.Mode.Trim = '' then
    Spec.Mode := PROFILE_SPEC_COVERAGE;
  Spec.Name := Source.GetValue<string>('name', '');
  Spec.AcceptBreakpointBytesLeftBehind := Source.GetValue<Boolean>('acceptBreakpointBytesLeftBehind', False);
  if not TryReadList(Source.FindValue('include'), Where + 'include', Spec.Include, Error) then
    Exit(False);
  if not TryReadList(Source.FindValue('exclude'), Where + 'exclude', Spec.Exclude, Error) then
    Exit(False);
  Result := TProfilerHost.ValidateSpec(Spec, '', Error);
end;

function TryParseProfileArg(Args: TJSONObject; out Spec: TProfileSpec; out Error: string): Boolean;
begin
  Spec  := Default(TProfileSpec);
  Error := '';
  if Args = nil then
    Exit(True);
  var Value := Args.FindValue('profile');
  if (Value = nil) or (Value is TJSONNull) then
    Exit(True);
  if not (Value is TJSONObject) then begin
    Error := 'profile must be an object such as {"mode":"coverage"}.';
    Exit(False);
  end;
  Result := TryReadSpec(TJSONObject(Value), 'profile.', Spec, Error);
  if not Result then
    Spec := Default(TProfileSpec);
end;

function IsProfilerTool(const Name: string): Boolean;
begin
  Result := Name.StartsWith('profile_') or Name.StartsWith('coverage_');
end;

function CollectionToJson(Session: TDebugSession): TJSONObject;
begin
  Result := nil;
  var Status := Session.Profiler.Status;
  if not Status.HasCollection then
    Exit;
  Result := TJSONObject.Create;
  Result.AddPair('sessionId', Status.Session.Id);
  Result.AddPair('mode', Status.Mode);
  Result.AddPair('state', TCoverageCollector.StateName(Status.Collection.State));
end;

function Rounded(Value: Double): TJSONNumber;
begin
  Result := TJSONNumber.Create(Round(Value * 10) / 10);
end;

function StatusToJson(Session: TDebugSession): TJSONObject;
begin
  Result := TJSONObject.Create;
  var Status := Session.Profiler.Status;
  if not Status.HasCollection then begin
    Result.AddPair('state', 'idle');
    var Last: TProfileSessionInfo;
    var Ignored: string;
    if Session.Profiler.FindSession('', Last, Ignored) then
      Result.AddPair('lastStoredSession', Last.Id);
    Exit;
  end;
  var Collection := Status.Collection;
  Result.AddPair('state', TCoverageCollector.StateName(Collection.State));
  Result.AddPair('sessionId', Status.Session.Id);
  Result.AddPair('mode', Status.Mode);
  Result.AddPair('armedAtLaunch', TJSONBool.Create(Status.StartedAtLaunch));
  Result.AddPair('scope', Collection.ScopeBasis);
  Result.AddPair('database', Status.Session.DatabasePath);
  if Collection.Error <> '' then
    Result.AddPair('error', Collection.Error);
  Result.AddPair('probes', TJSONNumber.Create(Collection.Probes));
  Result.AddPair('hits', TJSONNumber.Create(Collection.Hits));
  Result.AddPair('armed', TJSONNumber.Create(Collection.ArmedNow));
  Result.AddPair('pending', TJSONNumber.Create(Collection.Pending));
  Result.AddPair('stops', TJSONNumber.Create(Collection.Stops));
  if Collection.State = TCollectionState.Ready then begin
    Result.AddPair('endedBy', TCoverageCollector.EndText(Collection.EndedBy));
    Result.AddPair('lines', TJSONNumber.Create(Collection.Totals.Lines));
    Result.AddPair('linesCovered', TJSONNumber.Create(Collection.Totals.LinesCovered));
    if Collection.Totals.Lines > 0 then
      Result.AddPair('percent', Rounded(100.0 * Collection.Totals.LinesCovered / Collection.Totals.Lines));
  end;

  // Only what is measured or still to be decided: a process maps dozens of
  // system libraries, none of which has anything to say here.
  var Modules := TJSONArray.Create;
  var NotMeasurable := TJSONArray.Create;
  var Others := 0;
  for var Module in Collection.Modules do begin
    if (Module.State = TCollectedModuleState.NotMeasurable) and (Module.Formats <> '') then begin
      // It has debug information of ours, of a kind that holds no line table.
      NotMeasurable.Add(Format('%s (%s)', [Module.Name, Module.Formats]));
      Continue;
    end;
    if (Module.Probes = 0) and not (Module.State in [TCollectedModuleState.Waiting,
         TCollectedModuleState.Partial, TCollectedModuleState.Refused]) then begin
      Inc(Others);
      Continue;
    end;
    var Item := TJSONObject.Create;
    Item.AddPair('name', Module.Name);
    Item.AddPair('state', TCoverageCollector.ModuleStateName(Module.State));
    Item.AddPair('recordsInScope', TJSONNumber.Create(Module.RecordsInScope));
    Item.AddPair('probes', TJSONNumber.Create(Module.Probes));
    Item.AddPair('hits', TJSONNumber.Create(Module.Hits));
    Item.AddPair('loads', TJSONNumber.Create(Module.Loads));
    Item.AddPair('ms', Rounded(Module.Milliseconds));
    if Module.Note <> '' then
      Item.AddPair('note', Module.Note);
    Modules.Add(Item);
  end;
  Result.AddPair('modules', Modules);
  if NotMeasurable.Count > 0 then
    Result.AddPair('notMeasurable', NotMeasurable)
  else
    NotMeasurable.Free;
  Result.AddPair('modulesWithNothingInScope', TJSONNumber.Create(Others));
end;

function ErrorReply(const Text: string): TProfilerToolReply;
begin
  Result := Default(TProfilerToolReply);
  Result.IsError := True;
  Result.Text    := Text;
end;

function JsonReply(Value: TJSONValue): TProfilerToolReply;
begin
  Result := Default(TProfilerToolReply);
  Result.Json := Value;
end;

function TextReply(const Text: string): TProfilerToolReply;
begin
  Result := Default(TProfilerToolReply);
  Result.Text := Text;
end;

function CallProfilerTool(Session: TDebugSession; const Name: string; Args: TJSONObject): TProfilerToolReply;

  function ArgStr(const Key: string): string;
  begin
    Result := '';
    if Args <> nil then
      Result := Args.GetValue<string>(Key, '');
  end;

  function ArgInt(const Key: string; Default: Integer): Integer;
  begin
    Result := Default;
    if Args <> nil then
      Result := Args.GetValue<Integer>(Key, Default);
  end;

  function ArgBool(const Key: string): Boolean;
  begin
    Result := (Args <> nil) and Args.GetValue<Boolean>(Key, False);
  end;

  // A query tool: the session's database, opened for the length of the call.
  function Query(const Render: TFunc<TProfileStore, TProfileSessionInfo, string, string>): TProfilerToolReply;
  begin
    var Info: TProfileSessionInfo;
    var Error: string;
    var Store := Session.Profiler.OpenResults(ArgStr('sessionId'), Info, Error);
    if Store = nil then
      Exit(ErrorReply(Error));
    try
      Result := TextReply(Render(Store, Info, Session.Profiler.SessionState(Info, Store)));
    finally
      Store.Free;
    end;
  end;

begin
  try
    if Name = 'profile_start' then begin
      var Spec: TProfileSpec;
      var Error: string;
      if not TryReadSpec(Args, '', Spec, Error) then
        Exit(ErrorReply(Error));
      if not Session.StartProfile(Spec, Error) then
        Exit(ErrorReply(Error));
      Exit(JsonReply(StatusToJson(Session)));
    end;

    if Name = 'profile_stop' then begin
      var Error: string;
      if not Session.StopProfile(Error) then
        Exit(ErrorReply(Error));
      Exit(JsonReply(StatusToJson(Session)));
    end;

    if Name = 'profile_status' then
      Exit(JsonReply(StatusToJson(Session)));

    if Name = 'profile_sessions' then begin
      var Status := Session.Profiler.Status;
      var LiveId := '';
      var LiveState := '';
      if Status.HasCollection then begin
        LiveId    := Status.Session.Id;
        LiveState := TCoverageCollector.StateName(Status.Collection.State);
      end;
      Exit(TextReply(ProfileSessionsText(Session.Profiler.Registry, ArgInt('max', 0), LiveId, LiveState)));
    end;

    if Name = 'coverage_summary' then begin
      var Options := Default(TCoverageSummaryOptions);
      if not TryParseSummaryKind(ArgStr('by'), Options.Kind) then
        Exit(ErrorReply(Format('by must be module, unit, file, class or routine (got "%s").', [ArgStr('by')])));
      if not TryParseSummarySort(ArgStr('sort'), Options.Sort) then
        Exit(ErrorReply(Format('sort must be uncovered, percent, hits or name (got "%s").', [ArgStr('sort')])));
      Options.Top    := ArgInt('top', DEFAULT_SUMMARY_ROWS);
      Options.Filter := ArgStr('filter');
      Exit(Query(
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := CoverageSummaryText(Store, Info, State, Options);
        end));
    end;

    if Name = 'coverage_uncovered' then begin
      var Options := Default(TCoverageUncoveredOptions);
      Options.SourceFile     := ArgStr('file');
      Options.UnitPattern    := ArgStr('unit');
      Options.RoutinePattern := ArgStr('routine');
      Options.Top            := ArgInt('top', DEFAULT_UNCOVERED_ROWS);
      Exit(Query(
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := CoverageUncoveredText(Store, Info, State, Options);
        end));
    end;

    if Name = 'profile_annotate_source' then begin
      var Options := Default(TCoverageAnnotateOptions);
      Options.SourceFile     := ArgStr('sourceFile');
      Options.RoutinePattern := ArgStr('routine');
      Options.OnlyUncovered  := ArgBool('onlyUncovered');
      Options.Context        := ArgInt('context', DEFAULT_CONTEXT_LINES);
      Exit(Query(
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := CoverageAnnotateText(Store, Info, State, Options);
        end));
    end;

    if Name = 'profile_report' then
      Exit(Query(
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := ProfileReportText(Store, Info, State);
        end));

    Result := ErrorReply('Unknown tool: ' + Name);
  except
    // What the person asked for cannot be answered: said in the report's own
    // words, without a class name in front.
    on E: ECoverageReportError do
      Result := ErrorReply(E.Message);
    on E: Exception do
      Result := ErrorReply(E.ClassName + ': ' + E.Message);
  end;
end;

end.
