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
  DebugSessionTypes, ProfileScope, ProfileStore, ProfileSessions, CoverageCollector, SourceTreeIndex;

const
  /// <summary>The <c>mode</c> of a coverage collection, as a front end spells it.</summary>
  PROFILE_SPEC_COVERAGE = 'coverage';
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
    /// <summary>Where the collection and its modules stand.</summary>
    Collection: TCollectionStatus;
  end;

  /// <summary>The profiler of one debug session.</summary>
  TProfilerHost = class
  private
    FEnv:        TCollectorEnvironment;
    FFacts:      TProfilerSessionFacts;
    FHasFacts:   Boolean;
    FActive:     Boolean;
    FCollector:  TCoverageCollector;
    FSession:    TProfileSessionInfo;
    FMode:       string;
    FAtLaunch:   Boolean;
    FRegistry:   TProfileSessionRegistry;
    FSources:    TSourceTreeIndex;
    function  GetRegistry: TProfileSessionRegistry;
    function  ScopeOptions(const Spec: TProfileSpec): TProfileScopeOptions;
    function  SpecJson(const Spec: TProfileSpec; Scope: TProfileScope): string;
    procedure EndCollection(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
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
    /// <summary>The collection of this debug session: the one running, or the
    /// last one that ended.</summary>
    function Status: TProfilerStatus;

    /// <summary>A module was mapped. Before <c>TLineProbeHost.ModuleLoaded</c>.</summary>
    /// <param name="ModuleName">The module.</param>
    /// <param name="Base">Its load address.</param>
    procedure ModuleLoaded(const ModuleName: string; Base: UInt64);
    /// <summary>A module the loader had to move reached its entry point.</summary>
    procedure ModuleRelocated;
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
    /// <param name="IdOrName">An id, or a name only one session has. Empty:
    /// the collection of this debug session, else the session this process
    /// created last, else the newest on disk.</param>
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

    /// <summary>True while a collection is running. The one test every hook
    /// of the session makes.</summary>
    property Active: Boolean read FActive;
    /// <summary>The stored sessions, under the default root.</summary>
    property Registry: TProfileSessionRegistry read GetRegistry;
  end;

implementation

uses
  System.JSON, System.IOUtils, SqliteApi, CoverageReport;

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

function TProfilerHost.ScopeOptions(const Spec: TProfileSpec): TProfileScopeOptions;
begin
  Result := Default(TProfileScopeOptions);
  Result.Include    := Spec.Include;
  Result.Exclude    := Spec.Exclude;
  Result.SourceRoot := FFacts.SourceRoot;
end;

class function TProfilerHost.ValidateSpec(const Spec: TProfileSpec; const SourceRoot: string;
  out Error: string): Boolean;
begin
  Error := '';
  var Mode := Spec.Mode.Trim.ToLower;
  if (Mode = 'sampling') or (Mode = 'instrumenting') then begin
    Error := Format('profile mode "%s" is not available yet; the one mode this version collects is "%s".',
      [Mode, PROFILE_SPEC_COVERAGE]);
    Exit(False);
  end;
  if Mode <> PROFILE_SPEC_COVERAGE then begin
    Error := Format('unknown profile mode "%s"; use "%s".', [Spec.Mode, PROFILE_SPEC_COVERAGE]);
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
  Result := True;
end;

class function TProfilerHost.AttachRefusal(const Spec: TProfileSpec; Attached, KillOnDetach: Boolean): string;
begin
  Result := '';
  if (not Attached) or KillOnDetach or Spec.AcceptBreakpointBytesLeftBehind then
    Exit;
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
    Json.AddPair('mode', PROFILE_SPEC_COVERAGE);
    Json.AddPair('stage', 'one-shot probes: which lines ran, not how often');
    Json.AddPair('include', TextArray(Spec.Include));
    Json.AddPair('exclude', TextArray(Spec.Exclude));
    Json.AddPair('sourceRoot', Scope.SourceRoot);
    Json.AddPair('name', Spec.Name);
    Json.AddPair('program', FFacts.ProgramPath);
    Json.AddPair('attached', TJSONBool.Create(FFacts.Attached));
    Json.AddPair('armedAtLaunch', TJSONBool.Create(FAtLaunch));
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

  // The finished collection of this debug session, if any, is replaced: its
  // results are in its own database.
  FreeAndNil(FCollector);
  FAtLaunch := AtLaunch;
  FMode     := PROFILE_SPEC_COVERAGE;
  var Scope := TProfileScope.Create(ScopeOptions(Spec));
  var Store: TProfileStore := nil;
  try
    FSession := Registry.CreateSession(Spec.Name.Trim, FFacts.ProgramPath, PROFILE_MODE_COVERAGE,
      SpecJson(Spec, Scope), PROFILER_TOOL_VERSION);
    Store := Registry.OpenStore(FSession.Id);
  except
    on E: Exception do begin
      Scope.Free;
      Store.Free;
      Error := 'the results store could not be created: ' + E.Message;
      Exit(False);
    end;
  end;

  // The code maps a collection reads carry resolved source paths: the scope
  // (which file lies under the source root) and the store (which file a line
  // belongs to) both need them. One listing of the directories serves every
  // module of the collection.
  if FSources = nil then begin
    FSources := TSourceTreeIndex.Create(FFacts.SourceRoot, FFacts.ProgramPath, FFacts.ExtraSourcePaths);
    FEnv.Analysis.PathResolver := FSources.Resolve;
  end;

  var Run := Default(TStoreRunInfo);
  Run.ProgramPath := FFacts.ProgramPath;
  Run.Arguments   := FFacts.Arguments;
  FCollector := TCoverageCollector.Create(FEnv, Scope, Store, Run, Spec.AcceptBreakpointBytesLeftBehind);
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

procedure TProfilerHost.EndCollection(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
begin
  if not FActive then
    Exit;
  FActive := False;
  FCollector.Finish(How, ExitCode, Detail);
end;

function TProfilerHost.Stop(out Error: string): Boolean;
begin
  Error := '';
  if not FActive then begin
    Error := 'No collection is running in this debug session.';
    if FCollector <> nil then
      Error := Error + Format(' The last one (session %s) has ended: %s.',
        [FSession.Id, TCoverageCollector.EndText(FCollector.Status.EndedBy)]);
    Exit(False);
  end;
  EndCollection(TCollectionEnd.Stopped, 0, '');
  Result := True;
end;

function TProfilerHost.Status: TProfilerStatus;
begin
  Result := Default(TProfilerStatus);
  Result.HasCollection := FCollector <> nil;
  if not Result.HasCollection then
    Exit;
  Result.Session         := FSession;
  Result.Mode            := FMode;
  Result.StartedAtLaunch := FAtLaunch;
  Result.Collection      := FCollector.Status;
end;

procedure TProfilerHost.ModuleLoaded(const ModuleName: string; Base: UInt64);
begin
  if not FActive then
    Exit;
  FCollector.ModuleLoaded(ModuleName, Base);
  // The engine refused the process as a whole: the collection has failed.
  if FCollector.State <> TCollectionState.Collecting then
    FActive := False;
end;

procedure TProfilerHost.ModuleRelocated;
begin
  if FActive then
    FCollector.ModuleRelocated;
end;

procedure TProfilerHost.ModuleUnloaded(const ModuleName: string; Base: UInt64);
begin
  if FActive then
    FCollector.ModuleUnloaded(ModuleName, Base);
end;

procedure TProfilerHost.Pump;
begin
  if FActive then
    FCollector.Tick;
end;

procedure TProfilerHost.StopReported;
begin
  if FActive then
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
    if FCollector <> nil then begin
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
  Error := Format('No stored session "%s" under %s (an id, or a name only one session has).',
    [Wanted, Registry.Root]);
  Result := False;
end;

function TProfilerHost.OpenResults(const IdOrName: string; out Info: TProfileSessionInfo;
  out Error: string): TProfileStore;
begin
  Result := nil;
  if not FindSession(IdOrName, Info, Error) then
    Exit;
  // A front end reads the database, never the collector: what the running
  // collection has recorded goes into it first.
  if FActive and SameText(Info.Id, FSession.Id) then
    FCollector.Snapshot;
  try
    Result := Registry.OpenStore(Info.Id, True);
  except
    on E: Exception do
      Error := Format('Session %s could not be opened: %s', [Info.Id, E.Message]);
  end;
end;

function TProfilerHost.SessionState(const Info: TProfileSessionInfo; Store: TProfileStore): string;
begin
  if (FCollector <> nil) and SameText(Info.Id, FSession.Id) then
    Exit(TCoverageCollector.StateName(FCollector.State));
  Result := StoredSessionState(Store);
end;

end.
