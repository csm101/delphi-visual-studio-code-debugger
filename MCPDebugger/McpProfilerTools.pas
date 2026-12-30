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
// Control tools (profile_start, profile_stop, profile_status, profile_pause,
// profile_resume, profile_clear, profile_snapshot, the session tools and
// coverage_reference) answer JSON like every other tool of the server. Query
// tools (profile_sessions, profile_archives, coverage_summary,
// coverage_uncovered, coverage_diff, profile_annotate_source, profile_report,
// and the sampling ones: profile_hotspots, profile_flat, profile_tree,
// profile_callers, profile_callees, profile_threads) answer text tables; a
// query tool asked about a session of the other kind says which tools read it. Every query reads the session's database, so it works
// with no debug session at all and after the program is gone.
//
// profile_run and profile_wait hold their answer for a bounded time, which
// needs the server's one deferred-reply slot: they are in McpServer.pas, and
// what they answer is built here (RunStateToJson).
//
// Nothing here reads a file of the user's VS Code configuration: what a
// collection measures comes through the tool's arguments.

interface

uses
  System.SysUtils, System.JSON,
  DebugSession, DebugSessionTypes;

const
  /// <summary>What the server tells a client about itself in `initialize`:
  /// the workflows, in the order an agent runs them.</summary>
  SERVER_INSTRUCTIONS =
    'Delphi debugger, line coverage and sampling profiler for Windows programs (64- and 32-bit, runtime ' +
    'packages included). ' +
    'A project is its .dproj: describe_project says what it builds and with which Delphi, ' +
    'configure_debug_build adds the debug options it lacks, build_project compiles it. ' +
    'Debugging: launch_project (or launch_debuggee / launch_from_config) stops at entry, attach_* ' +
    'stops the running process where it is -> set_breakpoint -> continue_and_wait -> get_locals / ' +
    'get_call_stack / evaluate_expression -> step_over / step_into / step_out -> terminate_debuggee. ' +
    'Every wait-class tool returns a snapshot of the new state; one waiting call at a time. ' +
    'Coverage (which lines ran): profile_run launches a program and collects until it ends; it answers ' +
    'within waitSeconds, and profile_wait waits again while run is "running". While debugging instead: ' +
    'pass profile: {"mode":"coverage"} to the launch tool, or call profile_start on a live session, ' +
    'then profile_stop. Read with coverage_summary -> coverage_uncovered -> profile_annotate_source; ' +
    'profile_report gives the overview. The scope defaults to the source files under sourceRoot ' +
    '(without one: the main module); narrow it with include / exclude. Several test programs, one ' +
    'result: give the later runs appendTo: <sessionId>. The percentage is of the lines the measured ' +
    'programs hold; coverage_reference reads the built binaries of the project under test, so that code ' +
    'no test links counts as not run. Results stay readable after the debuggee is ' +
    'gone: profile_sessions lists them, and every query tool takes sessionId (default: the last ' +
    'session). Hits are exact counts; "N+" (at least N) marks the few lines no cheap ' +
    'probe fits, which exactCounts: true counts too. It is line coverage, not ' +
    'branch coverage. Where the time goes: the same tools with mode "sampling" (one collection at a time), then ' +
    'profile_hotspots -> profile_tree / profile_callers -> profile_annotate_source; counts are samples, *_cpu ' +
    'only ticks in which the thread ran. Calls and time per routine: mode "timing" (it starts at a stop), then ' +
    'profile_timings -> profile_tree; per line too with level "line" (profile_annotate_source). The ' +
    'debugger stays usable while a collection runs.';

  /// <summary>Default of <c>waitSeconds</c>: how long profile_run and
  /// profile_wait hold their answer.</summary>
  DEFAULT_WAIT_SECONDS = 30;
  /// <summary>The longest wait one call may ask for. A client is entitled to
  /// give up on a silent request, and the server reports no progress.</summary>
  MAX_WAIT_SECONDS = 600;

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

/// <summary>Reads the collection of profile_run, whose fields are arguments of
/// the tool itself, beside the arguments of the launch.</summary>
/// <param name="Args">The tool's arguments; may be nil.</param>
/// <param name="Spec">The collection; always requested.</param>
/// <param name="Error">Why the arguments are refused, an argument the tool
/// does not have included.</param>
function TryParseRunSpec(Args: TJSONObject; out Spec: TProfileSpec; out Error: string): Boolean;

/// <summary>Reads <c>waitSeconds</c>.</summary>
/// <param name="Args">The tool's arguments; may be nil.</param>
/// <param name="Seconds">The wait; <c>DEFAULT_WAIT_SECONDS</c> when absent.</param>
/// <param name="Error">Why the value is refused.</param>
/// <returns>False for a value outside 0..<c>MAX_WAIT_SECONDS</c>.</returns>
function TryReadWaitSeconds(Args: TJSONObject; out Seconds: Integer; out Error: string): Boolean;

/// <summary>Whether a tool name is one this unit answers.</summary>
/// <param name="Name">The tool's name.</param>
function IsProfilerTool(const Name: string): Boolean;

/// <summary>Runs a profiler tool.</summary>
/// <param name="Session">The server's debug session; it owns the profiler.</param>
/// <param name="Name">The tool.</param>
/// <param name="Args">Its arguments; may be nil.</param>
/// <param name="DdkExe">Where ddk.exe is when it is on neither PATH nor
/// DDK_EXE; for coverage_reference with `project`.</param>
/// <returns>The answer; never raises for a refused request.</returns>
function CallProfilerTool(Session: TDebugSession; const Name: string; Args: TJSONObject;
  const DdkExe: string = ''): TProfilerToolReply;

/// <summary>The collection of the debug session in three fields, for the
/// status and the snapshot: an agent that only debugs still learns that one is
/// running.</summary>
/// <param name="Session">The debug session.</param>
/// <returns><c>{sessionId, mode, state}</c>, owned by the caller; nil when no
/// collection was started in this debug session.</returns>
function CollectionToJson(Session: TDebugSession): TJSONObject;

/// <summary>Where a run stands, for profile_run and profile_wait: `run`
/// (<c>ended</c>, <c>running</c>, <c>stopped</c>, <c>none</c>), the debuggee's
/// state, the collection in a few fields, and what to call next.</summary>
/// <param name="Session">The debug session.</param>
/// <param name="StopSnapshot">The snapshot of the stop the debuggee is at;
/// taken over, and added only when the run is <c>stopped</c>. May be nil.</param>
/// <returns>The answer, owned by the caller.</returns>
function RunStateToJson(Session: TDebugSession; StopSnapshot: TJSONObject): TJSONObject;

implementation

uses
  ProfilerHost, CoverageCollector, CoverageReport, SamplingReport, TimingReport, TimingProfiler, ProfileStore,
  ProfileSessions, ProfileReference, CountingProbeForms, McpJson, DdkTarget, DelphiProject,
  McpProjectTools;

{$SCOPEDENUMS ON}
type
  // The kind of session a query tool reads.
  TQueryWants = (Any, Coverage, Sampling, Timing, Tree);
{$SCOPEDENUMS OFF}

const
  DEFAULT_SUMMARY_ROWS   = 40;
  DEFAULT_UNCOVERED_ROWS = 50;
  DEFAULT_CONTEXT_LINES  = 2;
  DEFAULT_DIFF_FILES     = 20;
  // The fields of a collection this version reads: any other is refused by
  // name rather than ignored, so that nobody believes it is in force.
  KNOWN_FIELDS: array[0..10] of string = ('mode', 'include', 'exclude', 'name', 'acceptBreakpointBytesLeftBehind',
    'appendTo', 'reference', 'startPaused', 'exactCounts', 'intervalMs', 'level');
  FIELDS_TEXT = 'a collection takes mode, include, exclude, name, appendTo, reference, startPaused, exactCounts, ' +
    'intervalMs and level';
  DEFAULT_HOTSPOT_ROWS = 30;
  DEFAULT_FLAT_ROWS    = 50;
  DEFAULT_TREE_ROWS    = 30;
  DEFAULT_EDGE_ROWS    = 30;
  DEFAULT_TIMING_ROWS  = 30;
  // What profile_run takes beside the fields of the collection.
  RUN_ARGUMENTS: array[0..24] of string = ('program', 'args', 'cwd', 'mapFile', 'rsmFile', 'sourceRoot',
    'sourceSearchPaths', 'workspaceFolder', 'project', 'platform', 'config', 'delphi', 'compiler', 'hostApplication',
    'configFile', 'configName', 'exceptionFilters',
    'delphiExceptionClasses', 'exceptionRules', 'exceptionRulesFile', 'stepIsolation', 'stepIsolationReleaseMs',
    'holdThreadsAtBreakpoints', 'waitSeconds', 'durationSeconds');
  RUN_ARGUMENT_KEEP = 'keepRunning';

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
function TryReadList(Value: TJSONValue; const FieldName, Example: string; out Items: TArray<string>;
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
    Error := Format('%s must be an array of strings such as %s.', [FieldName, Example]);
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

const
  SCOPE_EXAMPLE  = '["unit:MyUnit*", "file:*.inc"]';
  BINARY_EXAMPLE = '["C:\\proj\\Win64\\Debug\\MyLib.bpl"]';

// The binaries of a reference, as full paths.
function TryReadBinaries(Value: TJSONValue; const FieldName: string; out Paths: TArray<string>;
  out Error: string): Boolean;
begin
  var Items: TArray<string>;
  Paths := nil;
  if not TryReadList(Value, FieldName, BINARY_EXAMPLE, Items, Error) then
    Exit(False);
  for var Item in Items do
    if Item.Trim <> '' then
      Paths := Paths + [ExpandFileName(Item.Trim)];
  Result := True;
end;

// The fields of a collection, read from Source: the `profile` object of a
// launch tool, or the arguments of profile_start / profile_run themselves.
// Where names the object in a message ("profile." or ""). OtherArguments are
// names the tool takes beside the collection's fields.
function TryReadSpec(Source: TJSONObject; const Where: string; const OtherArguments: array of string;
  out Spec: TProfileSpec; out Error: string): Boolean;
begin
  Spec  := Default(TProfileSpec);
  Error := '';
  Spec.Mode := PROFILE_SPEC_COVERAGE;
  if Source = nil then
    Exit(TProfilerHost.ValidateSpec(Spec, '', Error));
  for var Pair in Source do begin
    var Key := Pair.JsonString.Value;
    if not (IsOneOf(Key, KNOWN_FIELDS) or IsOneOf(Key, OtherArguments)) then begin
      Error := Format('Unknown field %s%s; %s.', [Where, Key, FIELDS_TEXT]);
      Exit(False);
    end;
  end;
  Spec.Mode := Source.GetValue<string>('mode', PROFILE_SPEC_COVERAGE);
  if Spec.Mode.Trim = '' then
    Spec.Mode := PROFILE_SPEC_COVERAGE;
  Spec.Name := Source.GetValue<string>('name', '');
  Spec.Level := Source.GetValue<string>('level', '');
  Spec.AppendTo := Source.GetValue<string>('appendTo', '');
  Spec.StartPaused := Source.GetValue<Boolean>('startPaused', False);
  Spec.ExactCounts := Source.GetValue<Boolean>('exactCounts', False);
  Spec.AcceptBreakpointBytesLeftBehind := Source.GetValue<Boolean>('acceptBreakpointBytesLeftBehind', False);
  var Interval := Source.FindValue('intervalMs');
  if (Interval <> nil) and not (Interval is TJSONNull) then begin
    var Given: Int64;
    if (not (Interval is TJSONNumber)) or (not TryStrToInt64(Interval.Value, Given)) or (Given < 0) or
       (Given > MaxInt) then begin
      Error := Format('%sintervalMs must be an integer number of milliseconds (got %s).', [Where, Interval.ToJSON]);
      Exit(False);
    end;
    Spec.IntervalMs := Integer(Given);
  end;
  if not TryReadList(Source.FindValue('include'), Where + 'include', SCOPE_EXAMPLE, Spec.Include, Error) then
    Exit(False);
  if not TryReadList(Source.FindValue('exclude'), Where + 'exclude', SCOPE_EXAMPLE, Spec.Exclude, Error) then
    Exit(False);
  if not TryReadBinaries(Source.FindValue('reference'), Where + 'reference', Spec.Reference, Error) then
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
  Result := TryReadSpec(TJSONObject(Value), 'profile.', [], Spec, Error);
  if not Result then
    Spec := Default(TProfileSpec);
end;

function TryParseRunSpec(Args: TJSONObject; out Spec: TProfileSpec; out Error: string): Boolean;
const
  RUN_TAKES = 'profile_run takes program / project / configFile, the launch arguments of launch_debuggee, the ' +
    'fields of a collection (mode, include, exclude, name, appendTo, reference, startPaused, exactCounts, ' +
    'intervalMs, level), waitSeconds, ' +
    'durationSeconds and keepRunning';
begin
  Spec := Default(TProfileSpec);
  // The fields of the collection are arguments of the tool itself here.
  if (Args <> nil) and (Args.FindValue('profile') <> nil) then begin
    Error := 'profile is the option of the launch and attach tools. ' + RUN_TAKES + ': pass the fields of the ' +
      'collection as arguments.';
    Exit(False);
  end;
  var Others: TArray<string> := [RUN_ARGUMENT_KEEP];
  for var Name in RUN_ARGUMENTS do
    Others := Others + [Name];
  Result := TryReadSpec(Args, '', Others, Spec, Error);
  if (not Result) and Error.StartsWith('Unknown field ') then
    Error := Format('Unknown argument %s. %s.', [Error.Substring(14, Error.IndexOf(';') - 14), RUN_TAKES]);
end;

function TryReadWaitSeconds(Args: TJSONObject; out Seconds: Integer; out Error: string): Boolean;
begin
  Seconds := DEFAULT_WAIT_SECONDS;
  Error := '';
  var Value: TJSONValue := nil;
  if Args <> nil then
    Value := Args.FindValue('waitSeconds');
  if (Value = nil) or (Value is TJSONNull) then
    Exit(True);
  var Given: Int64;
  if (not (Value is TJSONNumber)) or (not TryStrToInt64(Value.Value, Given)) or (Given < 0) or
     (Given > MAX_WAIT_SECONDS) then begin
    Error := Format('waitSeconds must be an integer in 0..%d (got %s): a call answers within that time and ' +
      'profile_wait waits again.', [MAX_WAIT_SECONDS, Value.ToJSON]);
    Exit(False);
  end;
  Seconds := Integer(Given);
  Result := True;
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

procedure AddTotals(Json: TJSONObject; const Totals: TCoverageTotals);
begin
  Json.AddPair('lines', TJSONNumber.Create(Totals.Lines));
  Json.AddPair('linesCovered', TJSONNumber.Create(Totals.LinesCovered));
  if Totals.Lines > 0 then
    Json.AddPair('percent', Rounded(100.0 * Totals.LinesCovered / Totals.Lines));
end;

// What every answer about the collection of this debug session starts with:
// where it stands, how it ended, and the totals once they were read.
procedure AddCollectionFacts(Json: TJSONObject; Session: TDebugSession; const Status: TProfilerStatus);
begin
  var Collection := Status.Collection;
  Json.AddPair('state', TCoverageCollector.StateName(Collection.State));
  Json.AddPair('sessionId', Status.Session.Id);
  if Collection.Error <> '' then
    Json.AddPair('error', Collection.Error);
  if Collection.State in [TCollectionState.Ready, TCollectionState.Failed] then
    Json.AddPair('endedBy', TCoverageCollector.EndText(Collection.EndedBy));
  if Collection.HasExitCode then
    Json.AddPair('exitCode', TJSONNumber.Create(Collection.ExitCode));
  var SecondsLeft := Session.ProfileRunSecondsLeft;
  if SecondsLeft >= 0 then
    Json.AddPair('runEndsInSeconds', TJSONNumber.Create(SecondsLeft));
  if Status.IsSampling then begin
    Json.AddPair('samples', TJSONNumber.Create(Status.Sampling.Samples));
    // The samples of a thread that ran, waits included: the `how:` line's
    // `ran`, not the reports' cpu (which leaves wait frames out, and is known
    // only once the frames are named).
    Json.AddPair('ranSamples', TJSONNumber.Create(Status.Sampling.RanSamples));
    Exit;
  end;
  if Status.IsTiming then begin
    Json.AddPair('routinesTimed', TJSONNumber.Create(Status.Timing.RoutinesTimed));
    Json.AddPair('calls', TJSONNumber.Create(Status.Timing.Leaves));
    if Status.Timing.Waiting <> '' then
      Json.AddPair('waiting', Status.Timing.Waiting);
    Exit;
  end;
  Json.AddPair('probes', TJSONNumber.Create(Collection.Probes));
  Json.AddPair('hits', TJSONNumber.Create(Collection.Hits));
  if Collection.HasTotals then
    AddTotals(Json, Collection.Totals);
end;

// The counters of a sampling collection: how it samples and what it costs.
procedure AddSamplingFacts(Json: TJSONObject; const Status: TProfilerStatus);
begin
  var S := Status.Sampling;
  Json.AddPair('scope', Status.Collection.ScopeBasis);
  Json.AddPair('database', Status.Session.DatabasePath);
  Json.AddPair('intervalMs', TJSONNumber.Create(S.IntervalMs));
  Json.AddPair('meanIntervalMs', TJSONNumber.Create(Round(S.MeanIntervalUs) / 1000));
  Json.AddPair('timer', S.TimerKind);
  Json.AddPair('ticks', TJSONNumber.Create(S.Ticks));
  Json.AddPair('ticksSkipped', TJSONNumber.Create(S.TicksSkipped));
  Json.AddPair('captures', TJSONNumber.Create(S.Captures));
  Json.AddPair('capturesLost', TJSONNumber.Create(S.CapturesLost));
  Json.AddPair('meanCaptureUs', Rounded(S.MeanCaptureUs));
  Json.AddPair('threads', TJSONNumber.Create(S.Threads));
  Json.AddPair('threadsSeen', TJSONNumber.Create(S.ThreadsSeen));
  Json.AddPair('framesInNoModule', TJSONNumber.Create(S.UnknownFrames));
  Json.AddPair('samplerCpuMs', Rounded(S.SamplerCpuMs));
  Json.AddPair('elapsedMs', Rounded(S.ElapsedMs));
  Json.AddPair('cycleThreshold', TJSONNumber.Create(S.ThresholdCycles));
  Json.AddPair('wow64Suspend', TJSONBool.Create(S.Wow64Suspend));
  Json.AddPair('stops', TJSONNumber.Create(Status.Collection.Stops));
end;

// The counters of a timing collection: the runtime, the sites, what the runtime
// could not record.
procedure AddTimingFacts(Json: TJSONObject; const Status: TProfilerStatus);
begin
  var T := Status.Timing;
  Json.AddPair('scope', Status.Collection.ScopeBasis);
  Json.AddPair('database', Status.Session.DatabasePath);
  Json.AddPair('runtimeLoaded', TJSONBool.Create(T.RuntimeLoaded));
  if T.RuntimeLoaded then begin
    Json.AddPair('runtime', T.RuntimePath);
    Json.AddPair('arenaKB', TJSONNumber.Create(T.ArenaBytes div 1024));
    Json.AddPair('loadMs', Rounded(T.LoadMs));
  end;
  Json.AddPair('routinesNotTimed', TJSONNumber.Create(T.RoutinesNotTimed));
  if T.ReturnReplaced > 0 then
    Json.AddPair('returnAddressReplaced', TJSONNumber.Create(T.ReturnReplaced));
  var Forms := TJSONObject.Create;
  Forms.AddPair('jump', TJSONNumber.Create(T.Forms[cfJump]));
  Forms.AddPair('callForm', TJSONNumber.Create(T.Forms[cfCallForm]));
  Forms.AddPair('retargetedCall', TJSONNumber.Create(T.Forms[cfRetargetedCall]));
  Forms.AddPair('refused', TJSONNumber.Create(T.SitesRefused));
  Json.AddPair('sites', Forms);
  Json.AddPair('level', T.Level);
  if T.LineLevel then begin
    var Lines := TJSONObject.Create;
    Lines.AddPair('withSite', TJSONNumber.Create(T.LinesWithSite));
    Lines.AddPair('openedByEntry', TJSONNumber.Create(T.LinesAtEntry));
    Lines.AddPair('passedAtExit', TJSONNumber.Create(T.LinesAtExit));
    Lines.AddPair('withoutEvent', TJSONNumber.Create(T.LinesWithoutSite));
    Lines.AddPair('passes', TJSONNumber.Create(T.LinePasses));
    Lines.AddPair('passesOutsideFrame', TJSONNumber.Create(T.LinesOutsideFrame));
    Json.AddPair('lines', Lines);
  end;
  Json.AddPair('threads', TJSONNumber.Create(T.Threads));
  Json.AddPair('enters', TJSONNumber.Create(T.Enters));
  Json.AddPair('exceptionLeaves', TJSONNumber.Create(T.ExceptionLeaves));
  Json.AddPair('nodes', TJSONNumber.Create(T.Nodes));
  var Dropped := TJSONObject.Create;
  Dropped.AddPair('noThreadSlot', TJSONNumber.Create(T.DroppedNoThread));
  Dropped.AddPair('noNode', TJSONNumber.Create(T.DroppedNoNode));
  Dropped.AddPair('tooDeep', TJSONNumber.Create(T.DroppedDepth));
  Dropped.AddPair('reentries', TJSONNumber.Create(T.Reentries));
  Dropped.AddPair('exitsWithoutFrame', TJSONNumber.Create(T.UnmatchedLeaves));
  Json.AddPair('notRecorded', Dropped);
  if T.TicksPerUs > 0 then
    Json.AddPair('ticksPerUs', Rounded(T.TicksPerUs));
  Json.AddPair('stops', TJSONNumber.Create(Status.Collection.Stops));
  var Modules := TJSONArray.Create;
  for var Module in Status.Collection.Modules do begin
    if (Module.Probes = 0) and not (Module.State in [TCollectedModuleState.Waiting,
         TCollectedModuleState.Refused]) then
      Continue;
    var Item := TJSONObject.Create;
    Item.AddPair('name', Module.Name);
    Item.AddPair('state', TCoverageCollector.ModuleStateName(Module.State));
    Item.AddPair('routinesInScope', TJSONNumber.Create(Module.RecordsInScope));
    Item.AddPair('routinesTimed', TJSONNumber.Create(Module.Probes));
    Item.AddPair('ms', Rounded(Module.Milliseconds));
    if Module.Note <> '' then
      Item.AddPair('note', Module.Note);
    Modules.Add(Item);
  end;
  Json.AddPair('modules', Modules);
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
  AddCollectionFacts(Result, Session, Status);
  Result.AddPair('mode', Status.Mode);
  Result.AddPair('armedAtLaunch', TJSONBool.Create(Status.StartedAtLaunch));
  if Status.IsSampling then begin
    AddSamplingFacts(Result, Status);
    Exit;
  end;
  if Status.IsTiming then begin
    AddTimingFacts(Result, Status);
    Exit;
  end;
  Result.AddPair('exactCounts', TJSONBool.Create(Collection.ExactCounts));
  Result.AddPair('scope', Collection.ScopeBasis);
  Result.AddPair('database', Status.Session.DatabasePath);
  Result.AddPair('armed', TJSONNumber.Create(Collection.ArmedNow));
  // The probes in the program now: counting sites by form, and the records on
  // one-shots, whose lines read "1+".
  var Forms := TJSONObject.Create;
  Forms.AddPair('retargetedCall', TJSONNumber.Create(Collection.Forms[cfRetargetedCall]));
  Forms.AddPair('jump', TJSONNumber.Create(Collection.Forms[cfJump]));
  Forms.AddPair('callForm', TJSONNumber.Create(Collection.Forms[cfCallForm]));
  Forms.AddPair('entered', TJSONNumber.Create(Collection.Forms[cfEntered]));
  Forms.AddPair('oneShot', TJSONNumber.Create(Collection.OneShots));
  Result.AddPair('probeForms', Forms);
  if Collection.EnteredPasses > 0 then
    Result.AddPair('enteredPasses', TJSONNumber.Create(Collection.EnteredPasses));
  if (Collection.State = TCollectionState.Paused) or (Collection.Parked > 0) then
    Result.AddPair('parked', TJSONNumber.Create(Collection.Parked));
  Result.AddPair('pending', TJSONNumber.Create(Collection.Pending));
  Result.AddPair('stops', TJSONNumber.Create(Collection.Stops));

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

function RunStateToJson(Session: TDebugSession; StopSnapshot: TJSONObject): TJSONObject;
begin
  Result := TJSONObject.Create;
  var Status := Session.Profiler.Status;
  var Run := 'none';
  var Next := 'no collection was started in this debug session: profile_run starts one';
  if Status.HasCollection and Session.Profiler.Active then begin
    Run := 'running';
    Next := 'profile_wait waits again; profile_stop ends the collection now';
    if Session.State = dsStopped then begin
      Run := 'stopped';
      Next := 'the debuggee is stopped (see stop): continue_and_wait resumes it, then profile_wait';
    end;
  end
  else if Status.HasCollection then begin
    Run := 'ended';
    Next := 'coverage_summary, coverage_uncovered and profile_report read the results';
    if Status.IsSampling then
      Next := 'profile_hotspots, profile_tree and profile_report read the results';
    if Status.IsTiming then
      Next := 'profile_timings, profile_tree and profile_report read the results';
  end;
  Result.AddPair('run', Run);
  Result.AddPair('debuggee', McpJson.StateName(Session.State));
  if Status.HasCollection then begin
    AddCollectionFacts(Result, Session, Status);
    if not (Status.IsSampling or Status.IsTiming) then
      Result.AddPair('pending', TJSONNumber.Create(Status.Collection.Pending));
  end;
  if (Run = 'stopped') and (StopSnapshot <> nil) then
    Result.AddPair('stop', StopSnapshot)
  else
    StopSnapshot.Free;
  Result.AddPair('next', Next);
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

// What a project file builds, as the reference. Its host application, if it has
// one, is no part of it.
function TryReferenceOfProjectFile(const Asked: TProjectRequest; var Request: TReferenceRequest;
  out Error: string): Boolean;
begin
  var Info: TProjectInfo;
  if not TryReadProject(Asked, Info, Error) then
    Exit(False);
  if not FileExists(Info.Output) then begin
    Error := Format('%s is not built (%s): build it first, with build_project.', [Info.Name, Info.Output]);
    Exit(False);
  end;
  Request.Binaries := Request.Binaries + [Info.Output];
  if Request.SourceRoot.Trim = '' then
    Request.SourceRoot := Info.SourceRoot;
  if Length(Request.ExtraSourcePaths) = 0 then
    Request.ExtraSourcePaths := Info.SourceSearchPaths;
  Result := True;
end;

// The binaries of a project, and where its sources are: the program, or the
// modules of the project that are built.
// DescribedBy tells which of the two answered, as in the reply of a launch.
function TryReferenceOfProject(const DdkExe: string; const Asked: TProjectRequest; var Request: TReferenceRequest;
  out DescribedBy, Error: string): Boolean;
begin
  DescribedBy := 'dproj';
  if not IsDescribedByDdk(DdkExe, Asked, '') then
    Exit(TryReferenceOfProjectFile(Asked, Request, Error));
  var Target: TDdkDebugTarget;
  if not DdkTarget.FetchDebugTarget(DdkExe, Asked.ProjectFile, Asked.Delphi, Target, Error) then
    Exit(CanReadInstead(Asked, Error) and TryReferenceOfProjectFile(Asked, Request, Error));
  DescribedBy := 'ddk';
  for var Module in Target.Modules do
    if Module.Binary <> '' then
      Request.Binaries := Request.Binaries + [Module.Binary];
  if SameText(Target.Kind, 'program') and (Target.Executable <> '') then begin
    var Listed := False;
    for var Binary in Request.Binaries do
      Listed := Listed or SameText(Binary, Target.Executable);
    if not Listed then
      Request.Binaries := Request.Binaries + [Target.Executable];
  end;
  if Length(Request.Binaries) = 0 then begin
    Error := Format('DDK reports no built binary for project %s: build it first.', [Target.Project]);
    Exit(False);
  end;
  if Request.SourceRoot.Trim = '' then
    Request.SourceRoot := Target.SourceRoot;
  if Length(Request.ExtraSourcePaths) = 0 then
    Request.ExtraSourcePaths := Target.SourceSearchPaths;
  Result := True;
end;

function ReferenceOutcomeToJson(const Outcome: TReferenceOutcome): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('sessionId', Outcome.Session.Id);
  Result.AddPair('created', TJSONBool.Create(Outcome.Created));
  var Binaries := TJSONArray.Create;
  for var Report in Outcome.Binaries do begin
    var Item := TJSONObject.Create;
    Item.AddPair('path', Report.Path);
    Item.AddPair('formats', Report.Formats);
    // Line records a probe could take, and how many of them the scope keeps.
    Item.AddPair('records', TJSONNumber.Create(Report.Confirmed));
    Item.AddPair('recordsInScope', TJSONNumber.Create(Report.Selected));
    Item.AddPair('lines', TJSONNumber.Create(Report.Stored.Lines));
    Item.AddPair('staleFiles', TJSONNumber.Create(Report.Stored.StaleFiles));
    Item.AddPair('ms', Rounded(Report.ReadMs + Report.StoreMs));
    Binaries.Add(Item);
  end;
  Result.AddPair('binaries', Binaries);
  AddTotals(Result, Outcome.Totals);
  Result.AddPair('referenceLines', TJSONNumber.Create(Outcome.Totals.ReferenceLines));
  Result.AddPair('measuredOnlyLines', TJSONNumber.Create(Outcome.Totals.MeasuredOnlyLines));
  Result.AddPair('ms', Rounded(Outcome.Milliseconds));
  if Outcome.Created then
    Result.AddPair('next', 'run the tests into this session: profile_run (or a launch profile) with appendTo')
  else
    Result.AddPair('next', 'coverage_summary now states its percentage of the reference; profile_report ' +
      'lists stale source files under notices');
end;

function CallProfilerTool(Session: TDebugSession; const Name: string; Args: TJSONObject;
  const DdkExe: string): TProfilerToolReply;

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

  function ArgValue(const Key: string): TJSONValue;
  begin
    Result := nil;
    if Args <> nil then
      Result := Args.FindValue(Key);
  end;

  // A query tool: the session's database, opened for the length of the call.
  // Wants: the kind of session the tool reads (coverage or sampling), or any.
  function Query(Wants: TQueryWants; const Render: TFunc<TProfileStore, TProfileSessionInfo, string, string>):
    TProfilerToolReply;
  begin
    var Info: TProfileSessionInfo;
    var Error: string;
    var Store := Session.Profiler.OpenResults(ArgStr('sessionId'), Info, Error);
    if Store = nil then
      Exit(ErrorReply(Error));
    try
      var Sampled := IsSamplingSession(Store);
      var Timed := IsTimingSession(Store);
      if (Wants = TQueryWants.Coverage) and Sampled then
        Exit(ErrorReply(Format('Session %s is a sampling session: profile_hotspots, profile_tree, profile_threads ' +
          'and profile_report read it.', [Info.Id])));
      if (Wants in [TQueryWants.Coverage, TQueryWants.Sampling]) and Timed then
        Exit(ErrorReply(Format('Session %s is a timing session: profile_timings, profile_tree and profile_report ' +
          'read it.', [Info.Id])));
      if (Wants = TQueryWants.Sampling) and not Sampled then
        Exit(ErrorReply(Format('Session %s is a %s session, not a sampling one (profile_run with mode "sampling" ' +
          'makes one): coverage_summary and profile_report read it.', [Info.Id, Info.Mode])));
      if (Wants = TQueryWants.Timing) and not Timed then
        Exit(ErrorReply(Format('Session %s is a %s session, not a timing one (profile_run with mode "timing" ' +
          'makes one).', [Info.Id, Info.Mode])));
      if (Wants = TQueryWants.Tree) and not (Sampled or Timed) then
        Exit(ErrorReply(Format('Session %s is a %s session: profile_tree reads sampling and timing sessions.',
          [Info.Id, Info.Mode])));
      Result := TextReply(Render(Store, Info, Session.Profiler.SessionState(Info, Store)));
    finally
      Store.Free;
    end;
  end;

  function Hotspots(ByExclusive: Boolean; DefaultRows: Integer): TProfilerToolReply;
  begin
    var Options := Default(TSamplingHotspotOptions);
    Options.Top := ArgInt('top', DefaultRows);
    Options.Filter := ArgStr('filter');
    Options.ByExclusive := ByExclusive;
    Options.CpuOnly := (Args = nil) or Args.GetValue<Boolean>('cpuOnly', True);
    Result := Query(TQueryWants.Sampling,
      function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
      begin
        Result := SamplingHotspotsText(Store, Info, State, Options);
      end);
  end;

  function Edges(Callers: Boolean): TProfilerToolReply;
  begin
    var Routine := ArgStr('routine');
    var Top := ArgInt('top', DEFAULT_EDGE_ROWS);
    Result := Query(TQueryWants.Sampling,
      function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
      begin
        Result := SamplingEdgesText(Store, Info, State, Routine, Callers, Top);
      end);
  end;

  // A control tool of the running collection: done, then the status.
  function Control(Done: Boolean; const Error: string): TProfilerToolReply;
  begin
    if not Done then
      Exit(ErrorReply(Error));
    Result := JsonReply(StatusToJson(Session));
  end;

  function Diff: TProfilerToolReply;
  begin
    var Options := Default(TCoverageDiffOptions);
    Options.Top    := ArgInt('top', DEFAULT_DIFF_FILES);
    Options.Filter := ArgStr('filter');
    if ArgStr('other').Trim = '' then
      Exit(ErrorReply('other is required: the session to compare with (an id, a name, or the database path of ' +
        'an archive). sessionId names the first one and defaults to the last session.'));
    var InfoA, InfoB: TProfileSessionInfo;
    var Error: string;
    var StoreA := Session.Profiler.OpenResults(ArgStr('sessionId'), InfoA, Error);
    if StoreA = nil then
      Exit(ErrorReply(Error));
    try
      var StoreB := Session.Profiler.OpenResults(ArgStr('other'), InfoB, Error);
      if StoreB = nil then
        Exit(ErrorReply(Error));
      try
        if SameText(InfoA.DatabasePath, InfoB.DatabasePath) then
          Exit(ErrorReply(Format('sessionId and other both name session %s: nothing to compare.', [InfoA.Id])));
        if IsSamplingSession(StoreA) or IsSamplingSession(StoreB) then
          Exit(ErrorReply('coverage_diff compares coverage sessions; one of the two is a sampling session.'));
        Result := TextReply(CoverageDiffText(StoreA, InfoA, Session.Profiler.SessionState(InfoA, StoreA), StoreB,
          InfoB, Session.Profiler.SessionState(InfoB, StoreB), Options));
      finally
        StoreB.Free;
      end;
    finally
      StoreA.Free;
    end;
  end;

  function Reference: TProfilerToolReply;
  begin
    var Request := Default(TReferenceRequest);
    var Error: string;
    Request.SessionIdOrName := ArgStr('sessionId');
    Request.NewSessionName  := ArgStr('name');
    Request.SourceRoot      := ArgStr('sourceRoot');
    if not TryReadBinaries(ArgValue('binaries'), 'binaries', Request.Binaries, Error) then
      Exit(ErrorReply(Error));
    if not TryReadList(ArgValue('include'), 'include', SCOPE_EXAMPLE, Request.Include, Error) then
      Exit(ErrorReply(Error));
    if not TryReadList(ArgValue('exclude'), 'exclude', SCOPE_EXAMPLE, Request.Exclude, Error) then
      Exit(ErrorReply(Error));
    if not TryReadList(ArgValue('sourceSearchPaths'), 'sourceSearchPaths', '["C:\\proj\\lib"]',
         Request.ExtraSourcePaths, Error) then
      Exit(ErrorReply(Error));
    var ProjectRef := ArgStr('project');
    if (ProjectRef.Trim <> '') and (Length(Request.Binaries) > 0) then
      Exit(ErrorReply('Pass binaries (paths) or project (a .dproj), not both.'));
    if (ProjectRef.Trim = '') and (Length(Request.Binaries) = 0) then
      Exit(ErrorReply('Pass binaries (the built executables, DLLs or packages of the project under test, by ' +
        'path) or project (the path of a .dproj, or a DDK project id or name).'));
    var DescribedBy := '';
    if (ProjectRef.Trim <> '') and
       not TryReferenceOfProject(DdkExe, McpProjectTools.ProjectRequestFrom(Args), Request, DescribedBy, Error) then
      Exit(ErrorReply(Error));
    var Outcome: TReferenceOutcome;
    if not Session.Profiler.AddReference(Request, Outcome, Error) then
      Exit(ErrorReply(Error));
    var Reply := ReferenceOutcomeToJson(Outcome);
    if DescribedBy <> '' then
      Reply.AddPair('describedBy', DescribedBy);
    Result := JsonReply(Reply);
  end;

begin
  try
    if Name = 'profile_start' then begin
      var Spec: TProfileSpec;
      var Error: string;
      if not TryReadSpec(Args, '', [], Spec, Error) then
        Exit(ErrorReply(Error));
      if not Session.StartProfile(Spec, Error) then
        Exit(ErrorReply(Error));
      Exit(JsonReply(StatusToJson(Session)));
    end;

    if Name = 'profile_stop' then begin
      var Error: string;
      Exit(Control(Session.StopProfile(Error), Error));
    end;

    if Name = 'profile_status' then
      Exit(JsonReply(StatusToJson(Session)));

    if Name = 'profile_pause' then begin
      var Error: string;
      Exit(Control(Session.Profiler.Pause(Error), Error));
    end;

    if Name = 'profile_resume' then begin
      var Error: string;
      Exit(Control(Session.Profiler.Resume(Error), Error));
    end;

    if Name = 'profile_clear' then begin
      var Error: string;
      Exit(Control(Session.Profiler.Clear(Error), Error));
    end;

    if Name = 'profile_snapshot' then begin
      var Error: string;
      var NewlyRan: Int64;
      if not Session.Profiler.Snapshot(NewlyRan, Error) then
        Exit(ErrorReply(Error));
      var Json := StatusToJson(Session);
      Json.AddPair('newlyRan', TJSONNumber.Create(NewlyRan));
      Exit(JsonReply(Json));
    end;

    if Name = 'profile_sessions' then begin
      var Status := Session.Profiler.Status;
      var LiveId := '';
      var LiveState := '';
      if Status.HasCollection and Session.Profiler.Active then begin
        LiveId    := Status.Session.Id;
        LiveState := TCoverageCollector.StateName(Status.Collection.State);
      end;
      Exit(TextReply(ProfileSessionsText(Session.Profiler.Registry, ArgInt('max', 0), LiveId, LiveState)));
    end;

    if Name = 'profile_archive' then begin
      var Archive: TProfileArchiveInfo;
      var Info: TProfileSessionInfo;
      var Error: string;
      if not Session.Profiler.ArchiveSession(ArgStr('sessionId'), ArgStr('name'), Archive, Info, Error) then
        Exit(ErrorReply(Error));
      var Json := TJSONObject.Create;
      Json.AddPair('sessionId', Info.Id);
      Json.AddPair('archive', Archive.Name);
      Json.AddPair('database', Archive.DatabasePath);
      Json.AddPair('createdUtc', Archive.CreatedUtc);
      Exit(JsonReply(Json));
    end;

    if Name = 'profile_archives' then begin
      var Info: TProfileSessionInfo;
      var Error: string;
      if not Session.Profiler.FindSession(ArgStr('sessionId'), Info, Error) then
        Exit(ErrorReply(Error));
      if Info.Id.Contains('@') then
        Exit(ErrorReply('That is an archive; name the session it was taken from.'));
      Exit(TextReply(ProfileArchivesText(Info, Session.Profiler.Registry.Archives(Info.Id))));
    end;

    if Name = 'profile_rename_session' then begin
      var Info: TProfileSessionInfo;
      var Error: string;
      if not Session.Profiler.RenameSession(ArgStr('sessionId'), ArgStr('name'), Info, Error) then
        Exit(ErrorReply(Error));
      var Json := TJSONObject.Create;
      Json.AddPair('sessionId', Info.Id);
      Json.AddPair('name', Info.Name);
      Exit(JsonReply(Json));
    end;

    if Name = 'profile_delete_session' then begin
      var Info: TProfileSessionInfo;
      var Error: string;
      if not Session.Profiler.DeleteSession(ArgStr('sessionId'), Info, Error) then
        Exit(ErrorReply(Error));
      var Json := TJSONObject.Create;
      Json.AddPair('deleted', Info.Id);
      Exit(JsonReply(Json));
    end;

    if Name = 'coverage_reference' then
      Exit(Reference);

    if Name = 'coverage_diff' then
      Exit(Diff);

    if Name = 'coverage_summary' then begin
      var Options := Default(TCoverageSummaryOptions);
      if not TryParseSummaryKind(ArgStr('by'), Options.Kind) then
        Exit(ErrorReply(Format('by must be module, unit, file, class or routine (got "%s").', [ArgStr('by')])));
      if not TryParseSummarySort(ArgStr('sort'), Options.Sort) then
        Exit(ErrorReply(Format('sort must be uncovered, percent, hits or name (got "%s").', [ArgStr('sort')])));
      Options.Top    := ArgInt('top', DEFAULT_SUMMARY_ROWS);
      Options.Filter := ArgStr('filter');
      Exit(Query(TQueryWants.Coverage,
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
      Exit(Query(TQueryWants.Coverage,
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
      Exit(Query(TQueryWants.Any,
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          if IsTimingSession(Store) then
            Result := TimingAnnotateText(Store, Info, State, Options)
          else if IsSamplingSession(Store) then
            Result := SamplingAnnotateText(Store, Info, State, Options)
          else
            Result := CoverageAnnotateText(Store, Info, State, Options);
        end));
    end;

    if Name = 'profile_report' then
      Exit(Query(TQueryWants.Any,
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          if IsSamplingSession(Store) then
            Result := SamplingReportText(Store, Info, State)
          else if IsTimingSession(Store) then
            Result := TimingReportText(Store, Info, State)
          else
            Result := ProfileReportText(Store, Info, State);
        end));

    if Name = 'profile_timings' then begin
      var Options := Default(TTimingTableOptions);
      if not TryParseTimingSort(ArgStr('sort'), Options.Sort) then
        Exit(ErrorReply(Format('sort must be total, self, calls, avg or max (got "%s").', [ArgStr('sort')])));
      if ArgBool('bySelf') then
        Options.Sort := TTimingSort.Self_;
      Options.Top    := ArgInt('top', DEFAULT_TIMING_ROWS);
      Options.Filter := ArgStr('filter');
      Exit(Query(TQueryWants.Timing,
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := TimingTableText(Store, Info, State, Options);
        end));
    end;

    if Name = 'profile_hotspots' then
      Exit(Hotspots((Args = nil) or Args.GetValue<Boolean>('exclusive', True), DEFAULT_HOTSPOT_ROWS));

    if Name = 'profile_flat' then
      Exit(Hotspots(False, DEFAULT_FLAT_ROWS));

    if Name = 'profile_callers' then
      Exit(Edges(True));

    if Name = 'profile_callees' then
      Exit(Edges(False));

    if Name = 'profile_tree' then begin
      var NodeId: Int64 := ArgInt('nodeId', 0);
      var Top := ArgInt('top', DEFAULT_TREE_ROWS);
      Exit(Query(TQueryWants.Tree,
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          if IsTimingSession(Store) then
            Result := TimingTreeText(Store, Info, State, NodeId, Top)
          else
            Result := SamplingTreeText(Store, Info, State, NodeId, Top);
        end));
    end;

    if Name = 'profile_threads' then
      Exit(Query(TQueryWants.Sampling,
        function(Store: TProfileStore; Info: TProfileSessionInfo; State: string): string
        begin
          Result := SamplingThreadsText(Store, Info, State);
        end));

    Result := ErrorReply('Unknown tool: ' + Name);
  except
    // What the person asked for cannot be answered: said in the report's own
    // words, without a class name in front.
    on E: ECoverageReportError do
      Result := ErrorReply(E.Message);
    on E: EProfileStoreError do
      Result := ErrorReply(E.Message);
    on E: Exception do
      Result := ErrorReply(E.ClassName + ': ' + E.Message);
  end;
end;

end.
