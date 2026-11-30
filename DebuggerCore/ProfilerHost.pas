unit ProfilerHost;

// The profiler of one debug session: what a front end talks to
// (docs/PROFILER_COVERAGE_PLAN.md, "Design"; mechanism in
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Coverage collector").
//
//   front ends     MCP tools            (later: command line, DAP requests)
//                      |
//   TDebugSession.Profiler : TProfilerHost    one collection at a time
//                      |
//   TCoverageCollector          (later: sampling, instrumenting)
//
// The host owns the collection of its session and the registry of stored
// sessions. It decides whether a collection may start (one at a time, a mode
// that exists, a scope that parses, a results store that can be used, an
// attached process whose owner accepted the risk), creates the stored session,
// and hands the collector the events of the process as the session reports
// them. A finished collection stays readable through it until the next one
// starts; its results are in the database either way, and every query opens
// the database, never the collector.
//
// With no collection running every hook is one test of a Boolean (Active):
// the engine and the session pay nothing else.
//
// Nothing here speaks JSON to a client or knows a front end. Every method runs
// on the thread that pumps the debug events.

{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils,
  DebugSessionTypes, ProfileScope, ProfileStore, ProfileSessions, ProfileReference, CoverageCollector,
  SamplingProfiler, TimingProfiler, SourceTreeIndex;

const
  /// <summary>The <c>mode</c> of a coverage collection, as a front end spells it.</summary>
  PROFILE_SPEC_COVERAGE = 'coverage';
  /// <summary>The <c>mode</c> of a sampling collection, as a front end spells it.</summary>
  PROFILE_SPEC_SAMPLING = 'sampling';
  /// <summary>The <c>mode</c> of a routine timing collection, as a front end spells it.</summary>
  PROFILE_SPEC_TIMING = 'timing';
  /// <summary>The <c>level</c> of a timing collection that times routines only
  /// (the default).</summary>
  PROFILE_LEVEL_ROUTINE = 'routine';
  /// <summary>The <c>level</c> of a timing collection that times every source
  /// line as well.</summary>
  PROFILE_LEVEL_LINE = 'line';
  /// <summary>Written into the schema tables of every session this build creates.</summary>
  PROFILER_TOOL_VERSION = 'DelphiWin64Debugger';

type
  /// <summary>What the host has to know about the process of its session.</summary>
  TProfilerSessionFacts = record
    /// <summary>The executable.</summary>
    ProgramPath: string;
    /// <summary>Its command line arguments.</summary>
    Arguments: string;
    /// <summary>The session's source root; may be empty.</summary>
    SourceRoot: string;
    /// <summary>Additional source search paths.</summary>
    ExtraSourcePaths: TArray<string>;
    /// <summary>The process was attached to, not launched.</summary>
    Attached: Boolean;
    /// <summary>For an attached process: it ends with the debug session.</summary>
    KillOnDetach: Boolean;
  end;

  /// <summary>The collection of a debug session, for reports.</summary>
  TProfilerStatus = record
    /// <summary>False when no collection was started in this debug session.</summary>
    HasCollection: Boolean;
    /// <summary>The stored session the collection writes.</summary>
    Session: TProfileSessionInfo;
    /// <summary>The mode asked for (<c>coverage</c>).</summary>
    Mode: string;
    /// <summary>Armed with the launch or attach, before the first instruction;
    /// False for a collection started on the live session.</summary>
    StartedAtLaunch: Boolean;
    /// <summary>Where the collection and its modules stand. For a sampling
    /// collection, the fields every collection has (state, how it ended, the
    /// error, stops, the run, the exit code).</summary>
    Collection: TCollectionStatus;
    /// <summary>A sampling collection: <c>Sampling</c> holds its counters.</summary>
    IsSampling: Boolean;
    /// <summary>The counters of a sampling collection.</summary>
    Sampling: TSamplingStatus;
    /// <summary>A timing collection: <c>Timing</c> holds its counters.</summary>
    IsTiming: Boolean;
    /// <summary>The counters of a timing collection.</summary>
    Timing: TTimingStatus;
  end;

  /// <summary>A reference to read into a stored session: the built binaries
  /// of the project under test.</summary>
  TReferenceRequest = record
    /// <summary>The session that takes it: an id, a name only one session
    /// has. Empty: the collection of this debug session, else the last
    /// session -- unless <c>NewSessionName</c> is given.</summary>
    SessionIdOrName: string;
    /// <summary>Creates a session of this name to hold the reference, for a
    /// reference that is to be in place before the first run.</summary>
    NewSessionName: string;
    /// <summary>Executables, DLLs or packages, by path.</summary>
    Binaries: TArray<string>;
    /// <summary>The reference's own scope: entries of the include list.</summary>
    Include: TArray<string>;
    /// <summary>Entries of the exclude list.</summary>
    Exclude: TArray<string>;
    /// <summary>The project's source root: without an include list, the
    /// files under it are the reference; it is also where sources are looked
    /// for. Empty: the units of each binary (see ProfileReference.pas).</summary>
    SourceRoot: string;
    /// <summary>Additional directories to look for sources in.</summary>
    ExtraSourcePaths: TArray<string>;
  end;

  /// <summary>What reading a reference did.</summary>
  TReferenceOutcome = record
    /// <summary>The session that holds it.</summary>
    Session: TProfileSessionInfo;
    /// <summary>The session was created for it.</summary>
    Created: Boolean;
    /// <summary>One report per binary, in order.</summary>
    Binaries: TArray<TReferenceBinaryReport>;
    /// <summary>The session's totals afterwards.</summary>
    Totals: TCoverageTotals;
    /// <summary>The whole call, in milliseconds.</summary>
    Milliseconds: Double;
  end;

  /// <summary>The profiler of one debug session.</summary>
  TProfilerHost = class
  private
    FEnv:        TCollectorEnvironment;
    FFacts:      TProfilerSessionFacts;
    FHasFacts:   Boolean;
    FActive:     Boolean;
    FCollector:  TCoverageCollector;
    FSampler:    TSamplingProfiler;
    FTimer:      TTimingProfiler;
    FSession:    TProfileSessionInfo;
    FMode:       string;
    FAtLaunch:   Boolean;
    FRegistry:   TProfileSessionRegistry;
    FSources:    TSourceTreeIndex;
    function  GetRegistry: TProfileSessionRegistry;
    function  ScopeOptions(const Spec: TProfileSpec; Store: TProfileStore): TProfileScopeOptions;
    function  SpecJson(const Spec: TProfileSpec; Scope: TProfileScope): string;
    procedure EndCollection(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
    function  OpenSessionOfTheRun(const Spec: TProfileSpec; out Store: TProfileStore; out Error: string): Boolean;
    function  StartSampling(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
    function  StartTiming(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
    function  HasFinished: Boolean;
    function  LiveState: TCollectionState;
    function  ReferenceIntoStore(Store: TProfileStore; const Binaries, Include, Exclude: TArray<string>;
      const SourceRoot: string; const Resolver: TSourceTreeIndex; out Reports: TArray<TReferenceBinaryReport>;
      out Error: string): Boolean;
    function  IsTheLiveSession(const Info: TProfileSessionInfo): Boolean;
    function  FindArchive(const DatabasePath: string; out Info: TProfileSessionInfo): Boolean;
  public
    /// <summary>Creates a host with no collection.</summary>
    /// <param name="Environment">What the session provides to a collector.</param>
    constructor Create(const Environment: TCollectorEnvironment);
    /// <summary>Ends a collection that is still going, and releases the host.</summary>
    destructor Destroy; override;

    /// <summary>The session is about to launch or attach: what a collection
    /// needs to know about the process.</summary>
    /// <param name="Facts">Program, arguments, source paths, how it is debugged.</param>
    procedure SessionStarting(const Facts: TProfilerSessionFacts);
    /// <summary>Whether a specification can be collected: a mode that is
    /// built, a scope that parses, a results store that can be used.</summary>
    /// <param name="Spec">The specification.</param>
    /// <param name="SourceRoot">The source root it would run under; may be empty.</param>
    /// <param name="Error">What is wrong, naming every malformed scope entry.</param>
    class function ValidateSpec(const Spec: TProfileSpec; const SourceRoot: string; out Error: string): Boolean; static;
    /// <summary>Why a collection is refused in a process attached to with
    /// killOnDetach false, when the specification does not accept the risk.</summary>
    /// <param name="Spec">The specification.</param>
    /// <param name="Attached">The process is attached to.</param>
    /// <param name="KillOnDetach">It ends with the debug session.</param>
    /// <returns>The refusal, naming the field to set; empty when there is none.</returns>
    class function AttachRefusal(const Spec: TProfileSpec; Attached, KillOnDetach: Boolean): string; static;
    /// <summary>Starts a collection: on the live session ("from now on"), or
    /// before the process exists, in which case every module is armed at its
    /// load event and the first instruction of the process is measured.</summary>
    /// <param name="Spec">What to collect.</param>
    /// <param name="AtLaunch">Called from the launch or attach itself.</param>
    /// <param name="Error">Why it did not start.</param>
    /// <returns>False when refused; nothing is armed then.</returns>
    function Start(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
    /// <summary>Stops the running collection: its probes are taken away, its
    /// results written. The debug session goes on.</summary>
    /// <param name="Error">Why there was nothing to stop.</param>
    function Stop(out Error: string): Boolean;
    /// <summary>The duration given to an unattended run elapsed: the
    /// collection ends as for <c>Stop</c>, and says why.</summary>
    procedure DurationElapsed;
    /// <summary>Stops recording without taking a probe away (see
    /// <c>TCoverageCollector.Pause</c>).</summary>
    /// <param name="Error">Why it could not pause.</param>
    function Pause(out Error: string): Boolean;
    /// <summary>Records again; the probes hit while paused are written back.</summary>
    /// <param name="Error">Why it could not resume.</param>
    function Resume(out Error: string): Boolean;
    /// <summary>Forgets what the running collection recorded so far and
    /// writes the probes that fired back: it measures from now on.</summary>
    /// <param name="Error">Why it could not clear.</param>
    function Clear(out Error: string): Boolean;
    /// <summary>Writes what the running collection recorded so far into its
    /// database and reads the session's totals for <c>Status</c>.</summary>
    /// <param name="NewlyRan">Records that ran for the first time since the
    /// last write.</param>
    /// <param name="Error">Why there was nothing to write.</param>
    function Snapshot(out NewlyRan: Int64; out Error: string): Boolean;
    /// <summary>The collection of this debug session: the one running, or the
    /// last one that ended.</summary>
    function Status: TProfilerStatus;

    /// <summary>A module was mapped. Before <c>TLineProbeHost.ModuleLoaded</c>.</summary>
    /// <param name="ModuleName">The module.</param>
    /// <param name="Base">Its load address.</param>
    procedure ModuleLoaded(const ModuleName: string; Base: UInt64);
    /// <summary>A module the loader had to move reached its entry point.</summary>
    procedure ModuleRelocated;
    /// <summary>A module is about to be unmapped; its debug information and
    /// code map are still there.</summary>
    /// <param name="ModuleName">The module.</param>
    /// <param name="Base">The address it is mapped at.</param>
    procedure ModuleUnloading(const ModuleName: string; Base: UInt64);
    /// <summary>The engine is about to detach or end the program, while it
    /// still answers: a sampler stops taking samples.</summary>
    procedure EngineGoing;
    /// <summary>A module was unmapped, and the session has dropped it from its
    /// module list.</summary>
    /// <param name="ModuleName">The module.</param>
    /// <param name="Base">The address it was mapped at.</param>
    procedure ModuleUnloaded(const ModuleName: string; Base: UInt64);
    /// <summary>One turn of the session's pump.</summary>
    procedure Pump;
    /// <summary>The debugger reported a stop.</summary>
    procedure StopReported;
    /// <summary>The program ended by itself: the collection ends with it.</summary>
    /// <param name="ExitCode">Its exit code.</param>
    procedure ProcessExited(ExitCode: Integer);
    /// <summary>The engine is gone: the debugger detached or ended the
    /// program. To be called once the line probes hold the results.</summary>
    /// <param name="Detached">True for a detach, False when the program was ended.</param>
    procedure EngineGone(Detached: Boolean);
    /// <summary>The program could not be started after a collection was armed
    /// for its launch.</summary>
    /// <param name="Reason">Why.</param>
    procedure LaunchFailed(const Reason: string);

    /// <summary>Finds a stored session.</summary>
    /// <param name="IdOrName">An id, a name only one session has, or the path
    /// of a result database (an archive; its id reads
    /// <c>session@archive</c>). Empty: the collection of this debug session,
    /// else the session this process created last, else the newest on disk.</param>
    /// <param name="Info">The session.</param>
    /// <param name="Error">Why none was found.</param>
    function FindSession(const IdOrName: string; out Info: TProfileSessionInfo; out Error: string): Boolean;
    /// <summary>Opens the results of a stored session for reading. When it is
    /// the session of the running collection, the hits recorded so far are
    /// written first.</summary>
    /// <param name="IdOrName">As for <c>FindSession</c>.</param>
    /// <param name="Info">The session.</param>
    /// <param name="Error">Why it could not be opened.</param>
    /// <returns>The store, which the caller frees; nil on failure.</returns>
    function OpenResults(const IdOrName: string; out Info: TProfileSessionInfo; out Error: string): TProfileStore;
    /// <summary>The state of a stored session: that of the running collection
    /// when it is its session, else what its database says.</summary>
    /// <param name="Info">The session.</param>
    /// <param name="Store">Its store, open.</param>
    function SessionState(const Info: TProfileSessionInfo; Store: TProfileStore): string;

    /// <summary>Reads the built binaries of the project under test into a
    /// stored session: their lines become lines of the session, covered or
    /// not. Nothing is run and no debug session is needed.</summary>
    /// <param name="Request">The session, the binaries, the reference's scope.</param>
    /// <param name="Outcome">What was read.</param>
    /// <param name="Error">Why nothing was read; the session is unchanged then,
    /// and a session that would have been created for it is not.</param>
    function AddReference(const Request: TReferenceRequest; out Outcome: TReferenceOutcome;
      out Error: string): Boolean;
    /// <summary>Keeps a consistent copy of a session's database under a name.
    /// For the session of the running collection, what it recorded so far is
    /// written first.</summary>
    /// <param name="IdOrName">As for <c>FindSession</c>; not an archive.</param>
    /// <param name="ArchiveName">The name; empty for a dated one.</param>
    /// <param name="Archive">The copy.</param>
    /// <param name="Error">Why it was not taken.</param>
    function ArchiveSession(const IdOrName, ArchiveName: string; out Archive: TProfileArchiveInfo;
      out Info: TProfileSessionInfo; out Error: string): Boolean;
    /// <summary>Gives a stored session another name; its id stays.</summary>
    /// <param name="IdOrName">The session; required.</param>
    /// <param name="NewName">The name; empty removes it.</param>
    /// <param name="Info">The session, renamed.</param>
    /// <param name="Error">Why it was not renamed.</param>
    function RenameSession(const IdOrName, NewName: string; out Info: TProfileSessionInfo;
      out Error: string): Boolean;
    /// <summary>Deletes a stored session with its archives. Refused for the
    /// session of the running collection and for one another process has
    /// open.</summary>
    /// <param name="IdOrName">The session; required.</param>
    /// <param name="Info">The session that was deleted.</param>
    /// <param name="Error">Why it was not deleted.</param>
    function DeleteSession(const IdOrName: string; out Info: TProfileSessionInfo; out Error: string): Boolean;

    /// <summary>True while a collection is running. The one test every hook
    /// of the session makes.</summary>
    property Active: Boolean read FActive;
    /// <summary>The stored sessions, under the default root.</summary>
    property Registry: TProfileSessionRegistry read GetRegistry;
  end;

implementation

uses
  System.JSON, System.IOUtils, System.Diagnostics, SqliteApi, CoverageReport;

{ TProfilerHost }

constructor TProfilerHost.Create(const Environment: TCollectorEnvironment);
begin
  inherited Create;
  FEnv := Environment;
end;

destructor TProfilerHost.Destroy;
begin
  FActive := False;
  FCollector.Free;   // ends a collection that is still going
  FSampler.Free;
  FTimer.Free;
  if (FSources <> nil) and (FEnv.Analysis <> nil) then
    FEnv.Analysis.PathResolver := nil;
  FSources.Free;
  FRegistry.Free;
  inherited;
end;

function TProfilerHost.GetRegistry: TProfileSessionRegistry;
begin
  if FRegistry = nil then
    FRegistry := TProfileSessionRegistry.Create;
  Result := FRegistry;
end;

procedure TProfilerHost.SessionStarting(const Facts: TProfilerSessionFacts);
begin
  FFacts    := Facts;
  FHasFacts := True;
  FEnv.MainModuleName := LowerCase(ExtractFileName(Facts.ProgramPath));
  if FFacts.SourceRoot <> '' then
    FFacts.SourceRoot := ExcludeTrailingPathDelimiter(ExpandFileName(FFacts.SourceRoot));
end;

function AbsoluteRoot(const SourceRoot: string): string;
begin
  Result := '';
  if SourceRoot.Trim <> '' then
    Result := ExcludeTrailingPathDelimiter(ExpandFileName(SourceRoot.Trim));
end;

function TProfilerHost.ScopeOptions(const Spec: TProfileSpec; Store: TProfileStore): TProfileScopeOptions;
begin
  Result := Default(TProfileScopeOptions);
  Result.Include    := Spec.Include;
  Result.Exclude    := Spec.Exclude;
  Result.SourceRoot := FFacts.SourceRoot;
  // A session with a reference measures the reference's source files: test
  // code, the RTL and third-party units stay out of the probes and of the
  // total. An include list still wins (TProfileScope).
  if (Store <> nil) and Store.HasReference then begin
    Result.HasReferenceFiles := True;
    Result.ReferenceFiles    := Store.ReferenceFiles;
    // A file that was not found is known by the name its debug information
    // recorded, and a MAP records relative paths: for the scope it is a bare
    // file name.
    for var I := 0 to High(Result.ReferenceFiles) do
      if not TPath.IsPathRooted(Result.ReferenceFiles[I]) then
        Result.ReferenceFiles[I] := ExtractFileName(Result.ReferenceFiles[I].Replace('/', '\'));
  end;
end;

class function TProfilerHost.ValidateSpec(const Spec: TProfileSpec; const SourceRoot: string;
  out Error: string): Boolean;
begin
  Error := '';
  var Mode := Spec.Mode.Trim.ToLower;
  if Mode = 'instrumenting' then begin
    Error := Format('profile mode "%s" is not available yet; this version collects "%s", "%s" and "%s" (time ' +
      'per routine, and per line with "level": "line").', [Mode, PROFILE_SPEC_COVERAGE, PROFILE_SPEC_SAMPLING,
      PROFILE_SPEC_TIMING]);
    Exit(False);
  end;
  if (Mode <> PROFILE_SPEC_COVERAGE) and (Mode <> PROFILE_SPEC_SAMPLING) and (Mode <> PROFILE_SPEC_TIMING) then begin
    Error := Format('unknown profile mode "%s"; use "%s", "%s" or "%s".', [Spec.Mode, PROFILE_SPEC_COVERAGE,
      PROFILE_SPEC_SAMPLING, PROFILE_SPEC_TIMING]);
    Exit(False);
  end;
  var Level := Spec.Level.Trim.ToLower;
  if (Level <> '') and (Level <> PROFILE_LEVEL_ROUTINE) and (Level <> PROFILE_LEVEL_LINE) then begin
    Error := Format('unknown level "%s"; a timing collection takes "%s" (the default) or "%s".', [Spec.Level,
      PROFILE_LEVEL_ROUTINE, PROFILE_LEVEL_LINE]);
    Exit(False);
  end;
  if (Level <> '') and (Mode <> PROFILE_SPEC_TIMING) then begin
    Error := 'level is a field of a timing collection ("mode": "timing").';
    Exit(False);
  end;
  if Mode = PROFILE_SPEC_TIMING then begin
    var Refused := '';
    if Spec.AppendTo.Trim <> '' then
      Refused := 'appendTo (a timing session holds one run)'
    else if Length(Spec.Reference) > 0 then
      Refused := 'reference (a coverage field)'
    else if Spec.ExactCounts then
      Refused := 'exactCounts (a coverage field)'
    else if Spec.IntervalMs <> 0 then
      Refused := 'intervalMs (a sampling field)';
    if Refused <> '' then begin
      Error := 'A timing collection does not take ' + Refused + '.';
      Exit(False);
    end;
    if not TTimingProfiler.TimeSourceUsable(Error) then begin
      Error := 'routine timing is refused on this machine: ' + Error;
      Exit(False);
    end;
  end;
  if Mode = PROFILE_SPEC_SAMPLING then begin
    // A sampling collection samples every thread of the process; what a
    // coverage collection is told about lines does not apply to it.
    var Refused := '';
    if Length(Spec.Include) + Length(Spec.Exclude) > 0 then
      Refused := 'include / exclude (sampling measures the whole process; the query tools take a filter)'
    else if Spec.AppendTo.Trim <> '' then
      Refused := 'appendTo (a sampling session holds one run)'
    else if Length(Spec.Reference) > 0 then
      Refused := 'reference (a coverage field)'
    else if Spec.ExactCounts then
      Refused := 'exactCounts (a coverage field)';
    if Refused <> '' then begin
      Error := 'A sampling collection does not take ' + Refused + '.';
      Exit(False);
    end;
    if (Spec.IntervalMs < 0) or (Spec.IntervalMs > SAMPLING_MAX_INTERVAL_MS) then begin
      Error := Format('intervalMs must be in 1..%d (0 or absent: %d ms).', [SAMPLING_MAX_INTERVAL_MS,
        SAMPLING_DEFAULT_INTERVAL_MS]);
      Exit(False);
    end;
  end
  else if (Spec.IntervalMs <> 0) and (Mode <> PROFILE_SPEC_TIMING) then begin
    Error := 'intervalMs is a field of a sampling collection ("mode": "sampling").';
    Exit(False);
  end;
  var Options := Default(TProfileScopeOptions);
  Options.Include    := Spec.Include;
  Options.Exclude    := Spec.Exclude;
  Options.SourceRoot := AbsoluteRoot(SourceRoot);
  var Scope: TProfileScope;
  if not TProfileScope.TryCreate(Options, Scope, Error) then
    Exit(False);
  Scope.Free;
  var Reason: string;
  if not SqliteAvailable(Reason) then begin
    Error := 'the results store is not available on this machine: ' + Reason;
    Exit(False);
  end;
  if (Spec.AppendTo.Trim <> '') and (Spec.Name.Trim <> '') then begin
    Error := 'name names a new session and appendTo an existing one, which keeps its name ' +
      '(profile_rename_session changes it): pass one of the two.';
    Exit(False);
  end;
  for var Binary in Spec.Reference do
    if not FileExists(Binary) then begin
      Error := Format('reference: no such file: %s', [Binary]);
      Exit(False);
    end;
  Result := True;
end;

class function TProfilerHost.AttachRefusal(const Spec: TProfileSpec; Attached, KillOnDetach: Boolean): string;
begin
  Result := '';
  // A sampler writes nothing into the program.
  if SameText(Spec.Mode.Trim, PROFILE_SPEC_SAMPLING) then
    Exit;
  if (not Attached) or KillOnDetach or Spec.AcceptBreakpointBytesLeftBehind then
    Exit;
  if SameText(Spec.Mode.Trim, PROFILE_SPEC_TIMING) then begin
    Result := 'Routine timing is refused in a process attached to with killOnDetach false: the collection ' +
      'patches the entry and the exits of every routine it times, Windows keeps that process alive if the ' +
      'debugger dies, and a debugger that died cannot take its patches back (they keep calling the timing ' +
      'runtime, which stays loaded). Pass acceptBreakpointBytesLeftBehind: true in the profile to collect anyway, ' +
      'or attach with killOnDetach: true.';
    Exit;
  end;
  Result := 'Coverage is refused in a process attached to with killOnDetach false: the collection writes a ' +
    'breakpoint byte on every line it measures, Windows keeps that process alive if the debugger dies, and a ' +
    'debugger that died cannot take its bytes back -- the program would then stop at its next unexecuted ' +
    'line. Pass acceptBreakpointBytesLeftBehind: true in the profile to collect anyway, or attach with ' +
    'killOnDetach: true.';
end;

function TProfilerHost.SpecJson(const Spec: TProfileSpec; Scope: TProfileScope): string;

  function TextArray(const Items: TArray<string>): TJSONArray;
  begin
    Result := TJSONArray.Create;
    for var Item in Items do
      Result.Add(Item);
  end;

begin
  var Json := TJSONObject.Create;
  try
    if SameText(Spec.Mode.Trim, PROFILE_SPEC_SAMPLING) then begin
      Json.AddPair('mode', PROFILE_SPEC_SAMPLING);
      var Interval := Spec.IntervalMs;
      if Interval <= 0 then
        Interval := SAMPLING_DEFAULT_INTERVAL_MS;
      Json.AddPair('intervalMs', TJSONNumber.Create(Interval));
      Json.AddPair('cycleThresholdUs', TJSONNumber.Create(SAMPLING_CYCLE_THRESHOLD_US));
    end else if SameText(Spec.Mode.Trim, PROFILE_SPEC_TIMING) then begin
      Json.AddPair('mode', PROFILE_SPEC_TIMING);
      if SameText(Spec.Level.Trim, PROFILE_LEVEL_LINE) then
        Json.AddPair('level', PROFILE_LEVEL_LINE)
      else
        Json.AddPair('level', PROFILE_LEVEL_ROUTINE);
      Json.AddPair('timeSource', 'rdtsc (invariant), converted with the rate measured over the collection');
      Json.AddPair('include', TextArray(Spec.Include));
      Json.AddPair('exclude', TextArray(Spec.Exclude));
    end else begin
      Json.AddPair('mode', PROFILE_SPEC_COVERAGE);
      Json.AddPair('stage', 'counting probes: how often each line ran; a one-shot ("1+") where no counting form ' +
        'fits');
      Json.AddPair('exactCounts', TJSONBool.Create(Spec.ExactCounts));
      Json.AddPair('include', TextArray(Spec.Include));
      Json.AddPair('exclude', TextArray(Spec.Exclude));
    end;
    Json.AddPair('sourceRoot', Scope.SourceRoot);
    Json.AddPair('name', Spec.Name);
    Json.AddPair('program', FFacts.ProgramPath);
    Json.AddPair('attached', TJSONBool.Create(FFacts.Attached));
    Json.AddPair('armedAtLaunch', TJSONBool.Create(FAtLaunch));
    Json.AddPair('reference', TextArray(Spec.Reference));
    Result := Json.ToJSON;
  finally
    Json.Free;
  end;
end;

function TProfilerHost.Start(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
begin
  Error := '';
  if not FHasFacts then begin
    Error := 'No active debuggee. Launch or attach first, or pass the collection as the profile of the launch.';
    Exit(False);
  end;
  if FActive then begin
    Error := Format('A %s collection is already running in this debug session (session %s). One collection ' +
      'at a time: stop it first.', [FMode, FSession.Id]);
    Exit(False);
  end;
  Error := AttachRefusal(Spec, FFacts.Attached, FFacts.KillOnDetach);
  if Error <> '' then
    Exit(False);
  if not ValidateSpec(Spec, FFacts.SourceRoot, Error) then
    Exit(False);

  // The code maps a collection reads carry resolved source paths: the scope
  // (which file lies under the source root) and the store (which file a line
  // belongs to) both need them. One listing of the directories serves every
  // module of the collection, and the reference when one is read.
  if FSources = nil then begin
    FSources := TSourceTreeIndex.Create(FFacts.SourceRoot, FFacts.ProgramPath, FFacts.ExtraSourcePaths);
    FEnv.Analysis.PathResolver := FSources.Resolve;
  end;

  if SameText(Spec.Mode.Trim, PROFILE_SPEC_SAMPLING) then
    Exit(StartSampling(Spec, AtLaunch, Error));
  if SameText(Spec.Mode.Trim, PROFILE_SPEC_TIMING) then
    Exit(StartTiming(Spec, AtLaunch, Error));

  // The session of the run -- created, or an existing one this run is added
  // to -- with the reference read into it when the request names one. The
  // finished collection of this debug session, if any, is replaced only once
  // that has worked: a refused request leaves it readable.
  var PreviousSession := FSession;
  var PreviousAtLaunch := FAtLaunch;
  FAtLaunch := AtLaunch;
  var Store: TProfileStore;
  if not OpenSessionOfTheRun(Spec, Store, Error) then begin
    FSession  := PreviousSession;
    FAtLaunch := PreviousAtLaunch;
    Exit(False);
  end;
  var Scope: TProfileScope;
  if not TProfileScope.TryCreate(ScopeOptions(Spec, Store), Scope, Error) then begin
    Store.Free;
    FSession  := PreviousSession;
    FAtLaunch := PreviousAtLaunch;
    Exit(False);
  end;
  FreeAndNil(FCollector);
  FreeAndNil(FSampler);
  FreeAndNil(FTimer);
  FMode := PROFILE_SPEC_COVERAGE;

  var Run := Default(TStoreRunInfo);
  Run.ProgramPath := FFacts.ProgramPath;
  Run.Arguments   := FFacts.Arguments;
  FCollector := TCoverageCollector.Create(FEnv, Scope, Store, Run, Spec.AcceptBreakpointBytesLeftBehind,
    Spec.StartPaused, Spec.ExactCounts);
  if not FCollector.Start(Error) then begin
    // The engine's own refusal for an attached process says the same as
    // AttachRefusal in the engine's words; a front end gets the field's name.
    if Error.Contains('AcceptBreakpointBytesLeftBehindIfTheDebuggerDies') then
      Error := AttachRefusal(Default(TProfileSpec), True, False);
    Exit(False);
  end;
  FActive := True;
  Result  := True;
end;

// A sampling collection: a session of its own (sampling sessions take no
// appendTo), the sampler, and the finished collection of this debug session
// replaced only once that has worked.
function TProfilerHost.StartSampling(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
begin
  var PreviousSession := FSession;
  var PreviousAtLaunch := FAtLaunch;
  FAtLaunch := AtLaunch;
  var Store: TProfileStore;
  if not OpenSessionOfTheRun(Spec, Store, Error) then begin
    FSession  := PreviousSession;
    FAtLaunch := PreviousAtLaunch;
    Exit(False);
  end;
  FreeAndNil(FCollector);
  FreeAndNil(FSampler);
  FreeAndNil(FTimer);
  FMode := PROFILE_SPEC_SAMPLING;
  var Run := Default(TStoreRunInfo);
  Run.ProgramPath := FFacts.ProgramPath;
  Run.Arguments   := FFacts.Arguments;
  FSampler := TSamplingProfiler.Create(FEnv, Store, Run, Spec.IntervalMs, Spec.StartPaused);
  if not FSampler.Start(Error) then
    Exit(False);
  FActive := True;
  Result := True;
end;

// A routine timing collection: a session of its own, the scope as for
// coverage, the collector, and the finished collection of this debug session
// replaced only once that has worked.
function TProfilerHost.StartTiming(const Spec: TProfileSpec; AtLaunch: Boolean; out Error: string): Boolean;
begin
  var PreviousSession := FSession;
  var PreviousAtLaunch := FAtLaunch;
  FAtLaunch := AtLaunch;
  var Store: TProfileStore;
  if not OpenSessionOfTheRun(Spec, Store, Error) then begin
    FSession  := PreviousSession;
    FAtLaunch := PreviousAtLaunch;
    Exit(False);
  end;
  var Scope: TProfileScope;
  if not TProfileScope.TryCreate(ScopeOptions(Spec, nil), Scope, Error) then begin
    Store.Free;
    FSession  := PreviousSession;
    FAtLaunch := PreviousAtLaunch;
    Exit(False);
  end;
  FreeAndNil(FCollector);
  FreeAndNil(FSampler);
  FreeAndNil(FTimer);
  FMode := PROFILE_SPEC_TIMING;
  var Run := Default(TStoreRunInfo);
  Run.ProgramPath := FFacts.ProgramPath;
  Run.Arguments   := FFacts.Arguments;
  FTimer := TTimingProfiler.Create(FEnv, Scope, Store, Run, Spec.AcceptBreakpointBytesLeftBehind,
    Spec.StartPaused, SameText(Spec.Level.Trim, PROFILE_LEVEL_LINE));
  if not FTimer.Start(AtLaunch, Error) then
    Exit(False);
  FActive := True;
  Result := True;
end;

function TProfilerHost.HasFinished: Boolean;
begin
  Result := (FCollector <> nil) or (FSampler <> nil) or (FTimer <> nil);
end;

function TProfilerHost.LiveState: TCollectionState;
begin
  if FSampler <> nil then
    Exit(FSampler.State);
  if FTimer <> nil then
    Exit(FTimer.State);
  Result := FCollector.State;
end;

function TProfilerHost.OpenSessionOfTheRun(const Spec: TProfileSpec; out Store: TProfileStore;
  out Error: string): Boolean;
begin
  Store := nil;
  Error := '';
  var Created := False;
  var StoreMode := PROFILE_MODE_COVERAGE;
  if SameText(Spec.Mode.Trim, PROFILE_SPEC_SAMPLING) then
    StoreMode := PROFILE_MODE_SAMPLING;
  if SameText(Spec.Mode.Trim, PROFILE_SPEC_TIMING) then
    StoreMode := PROFILE_MODE_INSTRUMENTING;
  try
    if Spec.AppendTo.Trim <> '' then begin
      var Existing: TProfileSessionInfo;
      if not Registry.Find(Spec.AppendTo.Trim, Existing) then begin
        Error := Format('appendTo: no stored session "%s" under %s (an id, or a name only one session has; ' +
          'profile_sessions lists them).', [Spec.AppendTo.Trim, Registry.Root]);
        Exit(False);
      end;
      Store := Registry.OpenStore(Existing.Id);
      if not SameText(Store.Session.Mode, PROFILE_MODE_COVERAGE) then begin
        Error := Format('appendTo: session %s holds a %s collection; a coverage run can only be added to a ' +
          'coverage session.', [Existing.Id, Store.Session.Mode]);
        FreeAndNil(Store);
        Exit(False);
      end;
      FSession := Existing;
    end else begin
      var Scope := TProfileScope.Create(ScopeOptions(Spec, nil));
      try
        FSession := Registry.CreateSession(Spec.Name.Trim, FFacts.ProgramPath, StoreMode,
          SpecJson(Spec, Scope), PROFILER_TOOL_VERSION);
      finally
        Scope.Free;
      end;
      Created := True;
      Store := Registry.OpenStore(FSession.Id);
    end;
    if Length(Spec.Reference) > 0 then begin
      var Reports: TArray<TReferenceBinaryReport>;
      if not ReferenceIntoStore(Store, Spec.Reference, Spec.Include, Spec.Exclude, FFacts.SourceRoot, FSources,
           Reports, Error) then begin
        FreeAndNil(Store);
        // Nothing of a refused request stays on disk.
        if Created then
          Registry.Delete(FSession.Id);
        Exit(False);
      end;
    end;
    Result := True;
  except
    on E: Exception do begin
      FreeAndNil(Store);
      Error := 'the results store could not be used: ' + E.Message;
      Result := False;
    end;
  end;
end;

// Reads binaries into a store as its reference. Refused as a whole, with
// nothing written, when a binary is missing or cannot be measured: a total
// that silently lacks one of the binaries it was asked to hold would be read
// as the project's.
function TProfilerHost.ReferenceIntoStore(Store: TProfileStore; const Binaries, Include, Exclude: TArray<string>;
  const SourceRoot: string; const Resolver: TSourceTreeIndex; out Reports: TArray<TReferenceBinaryReport>;
  out Error: string): Boolean;
begin
  Reports := nil;
  Error := '';
  for var Binary in Binaries do
    if not FileExists(Binary) then begin
      Error := Format('reference: no such file: %s', [Binary]);
      Exit(False);
    end;
  var Options := Default(TReferenceOptions);
  Options.Binaries := Binaries;
  Options.Scope.Include    := Include;
  Options.Scope.Exclude    := Exclude;
  Options.Scope.SourceRoot := AbsoluteRoot(SourceRoot);
  if Resolver <> nil then
    Options.Resolver := Resolver.Resolve;
  Options.AllOrNothing := True;
  try
    Reports := AddReferenceToStore(Store, Options);
  except
    on E: EProfileScopeError do begin
      Error := 'reference: ' + E.Message;
      Exit(False);
    end;
  end;
  for var Report in Reports do
    if Report.WhyNot <> '' then begin
      Error := Format('reference: %s cannot be measured: %s. A reference needs line records with routine ' +
        'ranges: TD32 (the linker''s debug information), a .map or JCL debug data. Nothing was added.',
        [Report.Path, Report.WhyNot]);
      Exit(False);
    end;
  Result := True;
end;

procedure TProfilerHost.EndCollection(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
begin
  if not FActive then
    Exit;
  FActive := False;
  if FSampler <> nil then
    FSampler.Finish(How, ExitCode, Detail)
  else if FTimer <> nil then
    FTimer.Finish(How, ExitCode, Detail)
  else
    FCollector.Finish(How, ExitCode, Detail);
end;

function TProfilerHost.Stop(out Error: string): Boolean;
begin
  Error := '';
  if not FActive then begin
    Error := 'No collection is running in this debug session.';
    if HasFinished then
      Error := Error + Format(' The last one (session %s) has ended: %s.',
        [FSession.Id, TCoverageCollector.EndText(Status.Collection.EndedBy)]);
    Exit(False);
  end;
  EndCollection(TCollectionEnd.Stopped, 0, '');
  Result := True;
end;

procedure TProfilerHost.DurationElapsed;
begin
  EndCollection(TCollectionEnd.DurationElapsed, 0, '');
end;

function TProfilerHost.Pause(out Error: string): Boolean;
begin
  Error := 'No collection is running in this debug session.';
  if not FActive then
    Exit(False);
  if FSampler <> nil then
    Exit(FSampler.Pause(Error));
  if FTimer <> nil then
    Exit(FTimer.Pause(Error));
  Result := FCollector.Pause(Error);
end;

function TProfilerHost.Resume(out Error: string): Boolean;
begin
  Error := 'No collection is running in this debug session.';
  if not FActive then
    Exit(False);
  if FSampler <> nil then
    Exit(FSampler.Resume(Error));
  if FTimer <> nil then
    Exit(FTimer.Resume(Error));
  Result := FCollector.Resume(Error);
end;

function TProfilerHost.Clear(out Error: string): Boolean;
begin
  Error := 'No collection is running in this debug session.';
  if not FActive then
    Exit(False);
  if FSampler <> nil then
    Exit(FSampler.Clear(Error));
  if FTimer <> nil then
    Exit(FTimer.Clear(Error));
  Result := FCollector.Clear(Error);
end;

function TProfilerHost.Snapshot(out NewlyRan: Int64; out Error: string): Boolean;
begin
  NewlyRan := 0;
  Error := 'No collection is running in this debug session; the results of a finished one are in its database ' +
    'already.';
  if not FActive then
    Exit(False);
  Error := '';
  if FSampler <> nil then
    NewlyRan := FSampler.Snapshot(True)
  else if FTimer <> nil then
    NewlyRan := FTimer.Snapshot(True)
  else
    NewlyRan := FCollector.Snapshot(True);
  Result := True;
end;

function TProfilerHost.Status: TProfilerStatus;
begin
  Result := Default(TProfilerStatus);
  Result.HasCollection := HasFinished;
  if not Result.HasCollection then
    Exit;
  Result.Session         := FSession;
  Result.Mode            := FMode;
  Result.StartedAtLaunch := FAtLaunch;
  if FSampler <> nil then begin
    Result.Collection := FSampler.Status;
    Result.IsSampling := True;
    Result.Sampling   := FSampler.SamplingStatus;
    Exit;
  end;
  if FTimer <> nil then begin
    Result.Collection := FTimer.Status;
    Result.IsTiming   := True;
    Result.Timing     := FTimer.TimingStatus;
    Exit;
  end;
  Result.Collection      := FCollector.Status;
end;

procedure TProfilerHost.ModuleLoaded(const ModuleName: string; Base: UInt64);
begin
  if not FActive then
    Exit;
  if FSampler <> nil then begin
    FSampler.ModuleLoaded(ModuleName, Base);
    Exit;
  end;
  if FTimer <> nil then begin
    FTimer.ModuleLoaded(ModuleName, Base);
    if not FTimer.IsLive then
      FActive := False;
    Exit;
  end;
  FCollector.ModuleLoaded(ModuleName, Base);
  // The engine refused the process as a whole: the collection has failed.
  if not FCollector.IsLive then
    FActive := False;
end;

procedure TProfilerHost.ModuleRelocated;
begin
  if FActive and (FCollector <> nil) then
    FCollector.ModuleRelocated;
end;

procedure TProfilerHost.ModuleUnloading(const ModuleName: string; Base: UInt64);
begin
  if FActive and (FSampler <> nil) then
    FSampler.ModuleUnloading(ModuleName, Base);
end;

procedure TProfilerHost.EngineGoing;
begin
  if FActive and (FSampler <> nil) then
    FSampler.EngineGoing;
  if FActive and (FTimer <> nil) then
    FTimer.EngineGoing;
end;

procedure TProfilerHost.ModuleUnloaded(const ModuleName: string; Base: UInt64);
begin
  if not FActive then
    Exit;
  if FSampler <> nil then
    FSampler.ModuleUnloaded(ModuleName, Base)
  else if FTimer <> nil then
    FTimer.ModuleUnloaded(ModuleName, Base)
  else
    FCollector.ModuleUnloaded(ModuleName, Base);
end;

procedure TProfilerHost.Pump;
begin
  if not FActive then
    Exit;
  if FSampler <> nil then
    FSampler.Tick
  else if FTimer <> nil then
    FTimer.Tick
  else
    FCollector.Tick;
end;

procedure TProfilerHost.StopReported;
begin
  if not FActive then
    Exit;
  if FSampler <> nil then
    FSampler.StopReported
  else if FTimer <> nil then begin
    FTimer.StopReported;
    if not FTimer.IsLive then
      FActive := False;
  end
  else
    FCollector.StopReported;
end;

procedure TProfilerHost.ProcessExited(ExitCode: Integer);
begin
  EndCollection(TCollectionEnd.ProcessExited, ExitCode, '');
end;

procedure TProfilerHost.EngineGone(Detached: Boolean);
begin
  if Detached then
    EndCollection(TCollectionEnd.Detached, 0, '')
  else
    EndCollection(TCollectionEnd.Terminated, 0, '');
end;

procedure TProfilerHost.LaunchFailed(const Reason: string);
begin
  EndCollection(TCollectionEnd.LaunchFailed, 0, Reason);
end;

function TProfilerHost.FindSession(const IdOrName: string; out Info: TProfileSessionInfo;
  out Error: string): Boolean;
begin
  Error := '';
  Info  := Default(TProfileSessionInfo);
  var Wanted := IdOrName.Trim;
  if Wanted = '' then begin
    if HasFinished then begin
      Info := FSession;
      Exit(True);
    end;
    if Registry.DefaultSession(Info) then
      Exit(True);
    Error := Format('No stored session under %s. Start a collection first.', [Registry.Root]);
    Exit(False);
  end;
  if Registry.Find(Wanted, Info) then
    Exit(True);
  if FindArchive(Wanted, Info) then
    Exit(True);
  Error := Format('No stored session "%s" under %s (an id, a name only one session has, or the path of an ' +
    'archived database).', [Wanted, Registry.Root]);
  Result := False;
end;

// A result database named by its path: an archive of a session (or any copy
// of one). It reads like a session; its id says which session it came from.
function TProfilerHost.FindArchive(const DatabasePath: string; out Info: TProfileSessionInfo): Boolean;
begin
  Info := Default(TProfileSessionInfo);
  if not (DatabasePath.Contains('\') or DatabasePath.Contains('/')) then
    Exit(False);
  var Path := ExpandFileName(DatabasePath);
  if not FileExists(Path) then
    Exit(False);
  var Store: TProfileStore;
  try
    Store := TProfileStore.Open(Path, True);
  except
    // Not a result database of this debugger.
    on Exception do
      Exit(False);
  end;
  try
    var Row := Store.Session;
    Info.Id           := Row.Id + '@' + TPath.GetFileNameWithoutExtension(Path);
    Info.Mode         := Row.Mode;
    Info.Package      := Row.Package;
    Info.CreatedUtc   := Row.StartedUtc;
    Info.Directory    := ExtractFileDir(Path);
    Info.DatabasePath := Path;
  finally
    Store.Free;
  end;
  Result := True;
end;

function TProfilerHost.IsTheLiveSession(const Info: TProfileSessionInfo): Boolean;
begin
  Result := FActive and SameText(Info.DatabasePath, FSession.DatabasePath);
end;

function TProfilerHost.OpenResults(const IdOrName: string; out Info: TProfileSessionInfo;
  out Error: string): TProfileStore;
begin
  Result := nil;
  if not FindSession(IdOrName, Info, Error) then
    Exit;
  // A front end reads the database, never the collector: what the running
  // collection has recorded goes into it first.
  if IsTheLiveSession(Info) then begin
    if FSampler <> nil then
      FSampler.Snapshot
    else if FTimer <> nil then
      FTimer.Snapshot
    else
      FCollector.Snapshot;
  end;
  try
    Result := TProfileStore.Open(Info.DatabasePath, True);
  except
    on E: Exception do
      Error := Format('Session %s could not be opened: %s', [Info.Id, E.Message]);
  end;
end;

function TProfilerHost.SessionState(const Info: TProfileSessionInfo; Store: TProfileStore): string;
begin
  // The running collection says where it stands; a finished one of this debug
  // session reads what its database says, like any other (another server
  // process may be appending a run to it).
  if IsTheLiveSession(Info) then
    Exit(TCoverageCollector.StateName(LiveState));
  Result := StoredSessionState(Store);
end;

function TProfilerHost.AddReference(const Request: TReferenceRequest; out Outcome: TReferenceOutcome;
  out Error: string): Boolean;
begin
  Outcome := Default(TReferenceOutcome);
  Error := '';
  var Clock := TStopwatch.StartNew;
  if Length(Request.Binaries) = 0 then begin
    Error := 'A reference needs binaries: the built executables, DLLs or packages of the project under test.';
    Exit(False);
  end;
  var Reason: string;
  if not SqliteAvailable(Reason) then begin
    Error := 'the results store is not available on this machine: ' + Reason;
    Exit(False);
  end;
  if (Request.NewSessionName.Trim <> '') and (Request.SessionIdOrName.Trim <> '') then begin
    Error := 'Pass sessionId (an existing session) or name (a new session that holds the reference), not both.';
    Exit(False);
  end;
  // The scope is checked before a session is created for it.
  var ScopeCheck := Default(TProfileScopeOptions);
  ScopeCheck.Include := Request.Include;
  ScopeCheck.Exclude := Request.Exclude;
  var Probe: TProfileScope;
  if not TProfileScope.TryCreate(ScopeCheck, Probe, Error) then
    Exit(False);
  Probe.Free;

  var Store: TProfileStore := nil;
  var Sources: TSourceTreeIndex := nil;
  try
    try
      if Request.NewSessionName.Trim <> '' then begin
        Outcome.Session := Registry.CreateSession(Request.NewSessionName.Trim, Request.Binaries[0],
          PROFILE_MODE_COVERAGE, '{"mode":"coverage","createdFor":"reference"}', PROFILER_TOOL_VERSION);
        Outcome.Created := True;
      end
      else if not FindSession(Request.SessionIdOrName, Outcome.Session, Error) then begin
        if Request.SessionIdOrName.Trim = '' then
          Error := Error + ' Or pass name to create a session that holds the reference, and add the runs to it ' +
            'with appendTo.';
        Exit(False);
      end;
      if Outcome.Session.Id.Contains('@') then begin
        Error := 'An archive is a copy that is only read; add the reference to the session itself.';
        Exit(False);
      end;
      Store := Registry.OpenStore(Outcome.Session.Id);
      // Where the sources are: the root the request names, else that of the
      // live debug session; without either, beside the binaries.
      var Root := Request.SourceRoot;
      var Extra := Request.ExtraSourcePaths;
      if (Root.Trim = '') and FHasFacts then begin
        // Search paths only: the scope of the reference stays the request's.
        if FFacts.SourceRoot <> '' then
          Extra := Extra + [FFacts.SourceRoot];
        Extra := Extra + FFacts.ExtraSourcePaths;
      end;
      Sources := TSourceTreeIndex.Create(AbsoluteRoot(Root), Request.Binaries[0], Extra);
      if not ReferenceIntoStore(Store, Request.Binaries, Request.Include, Request.Exclude, Root, Sources,
           Outcome.Binaries, Error) then begin
        FreeAndNil(Store);
        if Outcome.Created then
          Registry.Delete(Outcome.Session.Id);
        Exit(False);
      end;
      Outcome.Totals := Store.Totals;
      Result := True;
    except
      on E: Exception do begin
        Error := 'the reference could not be read: ' + E.Message;
        Result := False;
        FreeAndNil(Store);
        if Outcome.Created then
          Registry.Delete(Outcome.Session.Id);
      end;
    end;
  finally
    Sources.Free;
    Store.Free;
    Outcome.Milliseconds := Clock.Elapsed.TotalMilliseconds;
  end;
end;

function TProfilerHost.ArchiveSession(const IdOrName, ArchiveName: string; out Archive: TProfileArchiveInfo;
  out Info: TProfileSessionInfo; out Error: string): Boolean;
begin
  Archive := Default(TProfileArchiveInfo);
  if not FindSession(IdOrName, Info, Error) then
    Exit(False);
  if Info.Id.Contains('@') then begin
    Error := 'That is an archive already; name the session it was taken from.';
    Exit(False);
  end;
  var Name := ArchiveName.Trim;
  if Name = '' then
    Name := FormatDateTime('yyyymmdd"-"hhnnss', Now);
  // The copy holds what the running collection recorded up to now.
  if IsTheLiveSession(Info) then begin
    if FSampler <> nil then
      FSampler.Snapshot
    else if FTimer <> nil then
      FTimer.Snapshot
    else
      FCollector.Snapshot;
  end;
  try
    Archive := Registry.Archive(Info.Id, Name);
    Result := True;
  except
    on E: EProfileStoreError do begin
      Error := E.Message;
      Result := False;
    end;
  end;
end;

function TProfilerHost.RenameSession(const IdOrName, NewName: string; out Info: TProfileSessionInfo;
  out Error: string): Boolean;
begin
  Info := Default(TProfileSessionInfo);
  if IdOrName.Trim = '' then begin
    Error := 'sessionId is required: the session to rename (profile_sessions lists them).';
    Exit(False);
  end;
  if (not Registry.Find(IdOrName.Trim, Info)) then begin
    Error := Format('No stored session "%s" under %s (an id, or a name only one session has).',
      [IdOrName.Trim, Registry.Root]);
    Exit(False);
  end;
  try
    Registry.Rename(Info.Id, NewName.Trim);
    Info.Name := NewName.Trim;
    if SameText(Info.Id, FSession.Id) then
      FSession.Name := Info.Name;
    Result := True;
  except
    on E: Exception do begin
      Error := 'the session could not be renamed: ' + E.Message;
      Result := False;
    end;
  end;
end;

function TProfilerHost.DeleteSession(const IdOrName: string; out Info: TProfileSessionInfo;
  out Error: string): Boolean;
begin
  Info := Default(TProfileSessionInfo);
  if IdOrName.Trim = '' then begin
    Error := 'sessionId is required: the session to delete (profile_sessions lists them). There is no default: ' +
      'a deleted session cannot be brought back.';
    Exit(False);
  end;
  if not Registry.Find(IdOrName.Trim, Info) then begin
    Error := Format('No stored session "%s" under %s (an id, or a name only one session has).',
      [IdOrName.Trim, Registry.Root]);
    Exit(False);
  end;
  if IsTheLiveSession(Info) then begin
    Error := Format('Session %s is being collected by this debug session: profile_stop first.', [Info.Id]);
    Exit(False);
  end;
  try
    Registry.Delete(Info.Id);
    // The finished collection of this debug session described that session.
    if HasFinished and SameText(Info.Id, FSession.Id) then begin
      FreeAndNil(FCollector);
      FreeAndNil(FSampler);
      FreeAndNil(FTimer);
    end;
    Result := True;
  except
    on E: Exception do begin
      Error := E.Message;
      Result := False;
    end;
  end;
end;

end.
