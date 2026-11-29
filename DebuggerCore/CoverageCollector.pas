unit CoverageCollector;

// One coverage collection of one debug session, stage 1: which lines ran
// (docs/PROFILER_COVERAGE_PLAN.md, increment 7; mechanism in
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Coverage collector").
//
// The pieces already exist and know nothing of each other: the SCOPE decides
// which line records of a code map are measured (ProfileScope.pas), the LINE
// PROBES arm the ones the routine analysis confirms and record which fired
// (LineProbes.pas), the STORE turns (module, address) into (file, line,
// routine) and keeps the result (ProfileStore.pas). The collector is what
// drives them through the life of a process:
//
//   * a module is CONSIDERED at the first moment its code can be analysed --
//     at the start of the collection when it is loaded, at its load event, at
//     its entry point for an image the loader had to move, at a paced retry
//     when its debug information was not ready. Considering is: is it ruled
//     out before anything is parsed; its code map; the records in scope; a
//     request to the line probes for exactly those; and, once they are in,
//     the module's registration in the store with the records that carry a
//     probe (the denominator of every percentage);
//   * hits are WRITTEN at a snapshot (a front end reading a live collection)
//     and at the end: the process exits, the collection is stopped, the
//     debugger detaches or ends the process, the session goes away;
//   * a module unloaded and loaded again is armed again by its standing
//     request and keeps what it had recorded: results are kept by module name.
//
// Stage 2 (increment 11): every confirmed record in scope carries a COUNTING
// probe where one fits -- a retargeted call, a jump, the call form, and with
// exact counts the $CC-entered form -- and a one-shot otherwise. A count is
// exact; a one-shot reads "1+", as does a count that stopped before the end (a
// site taken away for a fault, a breakpoint inside its span, a write over it).
// Counts are written cumulative over the run, as the engine reports them
// (paused intervals and what came before a clear left out), and the store adds
// what is new since the run's last write.
//
// The unit knows neither the session class nor a front end: what it needs
// from the session comes in a TCollectorEnvironment, and nothing here speaks
// JSON. The command-line tools and the DAP front end are to drive this same
// class. Every method runs on the thread that pumps the debug events.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}
{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils, System.Generics.Collections,
  DebugSessionTypes, CodeMap, CodePatchMap, CountingProbeForms, LiveCodeAnalysis, LineProbes,
  ProfileScope, ProfileStore;

type
  /// <summary>Where a collection stands.</summary>
  TCollectionState = (
    /// <summary>Created, not started.</summary>
    Idle,
    /// <summary>Probes are armed and hits are recorded.</summary>
    Collecting,
    /// <summary>Probes are armed and hits are NOT recorded: a probe that is
    /// hit is taken away and written back when the collection is resumed.</summary>
    Paused,
    /// <summary>The last hits are being written.</summary>
    Finalizing,
    /// <summary>Ended; the results are in the store.</summary>
    Ready,
    /// <summary>Could not start, or could not write its results.</summary>
    Failed);

  /// <summary>How a collection ended.</summary>
  TCollectionEnd = (
    /// <summary>The program ended by itself.</summary>
    ProcessExited,
    /// <summary>The collection was stopped; the program goes on.</summary>
    Stopped,
    /// <summary>The debugger detached; the program goes on.</summary>
    Detached,
    /// <summary>The debugger ended the program.</summary>
    Terminated,
    /// <summary>The debug session went away.</summary>
    SessionEnded,
    /// <summary>The program could not be started.</summary>
    LaunchFailed,
    /// <summary>The duration given to an unattended run elapsed.</summary>
    DurationElapsed);

  /// <summary>Where one module stands in a collection.</summary>
  TCollectedModuleState = (
    /// <summary>Not loaded now.</summary>
    NotLoaded,
    /// <summary>Nothing of it is measured: the scope rules it out, or none of
    /// its line records is in scope.</summary>
    OutOfScope,
    /// <summary>Its debug information has no line records with routine
    /// ranges (only <c>.rsm</c> / <c>.dcp</c>, or none): it cannot be measured.</summary>
    NotMeasurable,
    /// <summary>It cannot be analysed yet (image not relocated, a provider
    /// still indexing); it is tried again.</summary>
    Waiting,
    /// <summary>Its probes are in, except those of routines only a second
    /// provider names, which is still indexing; they follow.</summary>
    Partial,
    /// <summary>Its probes are in.</summary>
    Armed,
    /// <summary>The engine refused to arm it.</summary>
    Refused);

  /// <summary>One module of a collection, for reports.</summary>
  TCollectedModule = record
    /// <summary>File name, lowercase.</summary>
    Name: string;
    /// <summary>Full path; empty when the system reported none.</summary>
    Path: string;
    /// <summary>The main executable.</summary>
    IsMain: Boolean;
    /// <summary>The debug-information formats loaded for it, joined with
    /// <c>+</c> (<c>td32+map</c>); empty when it has none, or when the scope
    /// ruled it out before anything was read.</summary>
    Formats: string;
    /// <summary>Where it stands.</summary>
    State: TCollectedModuleState;
    /// <summary>Why it waits, is not measured or was refused.</summary>
    Note: string;
    /// <summary>Line records of its code map the scope selects, those outside
    /// every routine range included.</summary>
    RecordsInScope: Integer;
    /// <summary>Of those, the records that carry or carried a probe: what the
    /// store counts. The others were not confirmed as instruction boundaries.</summary>
    Probes: Integer;
    /// <summary>Records recorded as executed so far.</summary>
    Hits: Integer;
    /// <summary>Counting sites in the program now, by form.</summary>
    Forms: array[TCountingForm] of Integer;
    /// <summary>Records that carry or carried a one-shot: no counting site
    /// took them, and their lines read "1+".</summary>
    OneShots: Integer;
    /// <summary>Mappings of the module that were armed.</summary>
    Loads: Integer;
    /// <summary>Time the last consideration took (code map, scope, analysis,
    /// arming, store), in milliseconds.</summary>
    Milliseconds: Double;
  end;

  /// <summary>A collection, for reports.</summary>
  TCollectionStatus = record
    /// <summary>Where it stands.</summary>
    State: TCollectionState;
    /// <summary>How it ended; meaningful once it is Ready or Failed.</summary>
    EndedBy: TCollectionEnd;
    /// <summary>Why it failed.</summary>
    Error: string;
    /// <summary>The rule that decides the scope, in words.</summary>
    ScopeBasis: string;
    /// <summary>Modules considered so far, the main executable first.</summary>
    Modules: TArray<TCollectedModule>;
    /// <summary>Modules that are waiting or armed in part.</summary>
    Pending: Integer;
    /// <summary>Records that carry or carried a probe, over every module.</summary>
    Probes: Int64;
    /// <summary>Records recorded as executed so far, over every module.</summary>
    Hits: Int64;
    /// <summary>Probes that are in the program's code right now: what a hit or
    /// the end of the collection still has to take away. 0 once the collection
    /// has ended, and without a process.</summary>
    ArmedNow: Integer;
    /// <summary>Stops the debugger reported while collecting.</summary>
    Stops: Integer;
    /// <summary>The run's row in the store.</summary>
    RunId: Int64;
    /// <summary>Totals of the session as last read from the store: at the
    /// end, and at every explicit snapshot or clear before it. Valid when
    /// <c>HasTotals</c>.</summary>
    Totals: TCoverageTotals;
    /// <summary><c>Totals</c> was read.</summary>
    HasTotals: Boolean;
    /// <summary>The program ended by itself with <c>ExitCode</c>.</summary>
    HasExitCode: Boolean;
    /// <summary>The program's exit code; valid when <c>HasExitCode</c>.</summary>
    ExitCode: Integer;
    /// <summary>Probes hit while paused that wait to be written back.</summary>
    Parked: Integer;
    /// <summary>The collection asked for exact counts on every line.</summary>
    ExactCounts: Boolean;
    /// <summary>Counting sites in the program now, by form, over every module.</summary>
    Forms: array[TCountingForm] of Integer;
    /// <summary>Records on one-shots, over every module.</summary>
    OneShots: Integer;
    /// <summary>Passes counted through $CC-entered sites (one debug event
    /// each).</summary>
    EnteredPasses: Int64;
  end;

  /// <summary>Describes a loaded module.</summary>
  /// <param name="ModuleName">File name, any case.</param>
  /// <param name="Base">The mapping meant, by its load address; 0 for the
  /// mapping of that name that was loaded last.</param>
  /// <param name="LoadSymbols">Load its debug information now, synchronously.
  /// False only describes it: nothing is parsed.</param>
  /// <param name="Module">The module.</param>
  /// <returns>False when no such module is loaded.</returns>
  TCollectorModuleLookup = reference to function(const ModuleName: string; Base: UInt64; LoadSymbols: Boolean;
    out Module: TSessionModule): Boolean;

  /// <summary>The modules loaded now, the main executable first; empty without
  /// a process.</summary>
  TCollectorModuleList = reference to function: TArray<TSessionModule>;

  /// <summary>One line of text for a person or a log.</summary>
  /// <param name="Text">The line.</param>
  TCollectorText = reference to procedure(const Text: string);

  /// <summary>What a collector needs from the debug session that hosts it.
  /// Nothing in it is owned by the collector.</summary>
  TCollectorEnvironment = record
    /// <summary>The session's line probes.</summary>
    LineProbes: TLineProbeHost;
    /// <summary>The session's code analysis: code maps of the loaded modules.</summary>
    Analysis: TLiveCodeAnalysis;
    /// <summary>The engine behind the probes; answers nil without a process.</summary>
    Engine: TLineProbeEngine;
    /// <summary>A loaded module by name.</summary>
    FindModule: TCollectorModuleLookup;
    /// <summary>Every loaded module.</summary>
    Modules: TCollectorModuleList;
    /// <summary>File name of the main executable, lowercase.</summary>
    MainModuleName: string;
    /// <summary>Diagnostic sink; may be nil.</summary>
    Log: TCollectorText;
  end;

  /// <summary>One coverage collection on one-shot probes.</summary>
  TCoverageCollector = class
  private type
    TModuleEntry = class
      Name:           string;
      Path:           string;
      IsMain:         Boolean;
      Formats:        string;
      State:          TCollectedModuleState;
      Note:           string;
      Base:           UInt64;            // the mapping the state is about; 0 = none
      Requested:      TArray<Cardinal>;  // what the line probes were asked for, ascending
      RecordsInScope: Integer;
      StoreModule:    TStoreModule;      // owned; nil until registered and once the collection ended
      ProbeCount:     Integer;           // records registered: they carry or carried a probe
      HitsWritten:    Integer;
      // What the last write passed: one-shot hits and the sum of the counts.
      // A snapshot with both unchanged writes nothing.
      CountsWritten:  UInt64;
      RanWritten:     Integer;
      Loads:          Integer;
      Milliseconds:   Double;
      destructor Destroy; override;
    end;
  private
    FEnv:      TCollectorEnvironment;
    FScope:    TProfileScope;       // owned
    FStore:    TProfileStore;       // owned; nil once the collection has ended
    FRun:      TStoreRunInfo;
    FRunId:    Int64;
    FAccept:   Boolean;
    FState:    TCollectionState;
    FEndedBy:  TCollectionEnd;
    FError:    string;
    FModules:  TObjectList<TModuleEntry>;
    FStops:    Integer;
    FLastTick: UInt64;
    FTotals:   TCoverageTotals;
    FHasTotals:   Boolean;
    FHasExitCode: Boolean;
    FExitCode:    Integer;
    FStartPaused: Boolean;
    FExactCounts: Boolean;
    procedure Log(const Text: string);
    function  Counting: ICountingPatchTarget;
    procedure CountForms(Entry: TModuleEntry; const CountingTarget: ICountingPatchTarget; var Module: TCollectedModule);
    procedure ReadResults(Entry: TModuleEntry; out Exact, Lower: TArray<TCountingProbeCount>; out Ran: Integer;
      out Sum: UInt64);
    function  Live: Boolean;
    function  OtherRunIsCollecting: Boolean;
    function  EntryFor(const ModuleName: string): TModuleEntry;
    function  FindEntry(const ModuleName: string): TModuleEntry;
    function  IsPending(Entry: TModuleEntry): Boolean;
    function  RuledOutUnparsed(const Module: TSessionModule): Boolean;
    procedure Consider(const ModuleName: string; Base: UInt64);
    procedure ConsiderLoaded(Entry: TModuleEntry; const Module: TSessionModule);
    procedure Register(Entry: TModuleEntry; Map: TModuleCodeMap; const Module: TSessionModule);
    function  WriteHits(const Kind, Note: string): Int64;
    procedure Fail(const Error: string);
    function  ScopeBasisText: string;
  public
    /// <summary>Creates a collection that has not started.</summary>
    /// <param name="Environment">What the session provides.</param>
    /// <param name="Scope">What to measure. The collector owns it.</param>
    /// <param name="Store">The session's store, open for writing. The
    /// collector owns it and closes it when the collection ends.</param>
    /// <param name="Run">The program and its arguments, for the run's row.</param>
    /// <param name="AcceptBreakpointBytesLeftBehind">Passed to the engine with
    /// every request (see <c>TProfileSpec</c>).</param>
    /// <param name="StartPaused">Start paused: the probes go in, and nothing
    /// is recorded until <c>Resume</c>.</param>
    /// <param name="ExactCounts">Exact counts on every line: the records no
    /// patch fits are entered by $CC instead of carrying a one-shot.</param>
    /// <exception cref="EArgumentNilException">An argument is missing.</exception>
    constructor Create(const Environment: TCollectorEnvironment; Scope: TProfileScope; Store: TProfileStore;
      const Run: TStoreRunInfo; AcceptBreakpointBytesLeftBehind: Boolean; StartPaused: Boolean = False;
      ExactCounts: Boolean = False);
    /// <summary>Ends the collection if it is still going, and releases it.</summary>
    destructor Destroy; override;
    /// <summary>Starts collecting: a run in the store, and every module
    /// loaded now considered. Before the process exists nothing is loaded and
    /// the modules are considered at their load events.</summary>
    /// <param name="Error">Why it could not start.</param>
    /// <returns>False when the store could not be written or the engine
    /// refused the first module as a whole; nothing stays armed then.</returns>
    function Start(out Error: string): Boolean;
    /// <summary>A module was mapped: it is considered, and so is the main
    /// executable when it has not been yet (it has no load event of its own).
    /// To be called before <c>TLineProbeHost.ModuleLoaded</c>.</summary>
    /// <param name="ModuleName">The module that loaded.</param>
    /// <param name="Base">Its load address.</param>
    procedure ModuleLoaded(const ModuleName: string; Base: UInt64);
    /// <summary>A module that was not relocated at its load event reached its
    /// entry point: what waited for that is considered again.</summary>
    procedure ModuleRelocated;
    /// <summary>A module was unmapped. Its hits are kept by name; its request
    /// stands for the next load. To be called once the session has dropped
    /// the mapping from its module list.</summary>
    /// <param name="ModuleName">The module.</param>
    /// <param name="Base">The address it was mapped at.</param>
    procedure ModuleUnloaded(const ModuleName: string; Base: UInt64);
    /// <summary>To be called from the session's pump: considers again, at most
    /// four times a second, what could not be analysed before.</summary>
    procedure Tick;
    /// <summary>The debugger reported a stop.</summary>
    procedure StopReported;
    /// <summary>Writes the hits recorded so far into the store, so that a
    /// front end reading the database sees them. Nothing is written when
    /// nothing is new.</summary>
    /// <param name="Requested">Asked for by name (a "get results"): a segment
    /// is recorded even when nothing is new, and the session's totals are
    /// read for <c>Status</c>.</param>
    /// <returns>Records that ran for the first time since the last write.</returns>
    function Snapshot(Requested: Boolean = False): Int64;
    /// <summary>Stops recording without taking a probe away. From now on a
    /// probe that is hit is restored and NOT recorded; it is written back at
    /// <c>Resume</c>. What was recorded so far is written to the store.</summary>
    /// <param name="Error">Why it could not pause.</param>
    function Pause(out Error: string): Boolean;
    /// <summary>Records again: the probes hit while paused are written back,
    /// so a line that ran only while paused reads as not run.</summary>
    /// <param name="Error">Why it could not resume.</param>
    function Resume(out Error: string): Boolean;
    /// <summary>Forgets what THIS run recorded so far, in the program and in
    /// the store, and writes the probes that had fired back: the collection
    /// measures from now on. The hits of earlier runs of the session stay.</summary>
    /// <param name="Error">Why it could not clear.</param>
    function Clear(out Error: string): Boolean;
    /// <summary>Ends the collection: the last hits are written, the run and
    /// the session are closed, the database is released. For <c>Stopped</c> the
    /// probes are taken away first. Does nothing when it has ended already.</summary>
    /// <param name="How">Why it ends.</param>
    /// <param name="ExitCode">The program's exit code, for <c>ProcessExited</c>.</param>
    /// <param name="Detail">For <c>LaunchFailed</c>: the reason.</param>
    procedure Finish(How: TCollectionEnd; ExitCode: Integer = 0; const Detail: string = '');
    /// <summary>Where the collection and its modules stand.</summary>
    function Status: TCollectionStatus;
    /// <summary>Where it stands.</summary>
    property State: TCollectionState read FState;
    /// <summary>Collecting or paused: it has not ended.</summary>
    function IsLive: Boolean;
    /// <summary>Text of a state, lowercase.</summary>
    class function StateName(State: TCollectionState): string; static;
    /// <summary>Text of a module state, lowercase.</summary>
    class function ModuleStateName(State: TCollectedModuleState): string; static;
    /// <summary>How a collection ended, in words.</summary>
    class function EndText(How: TCollectionEnd): string; static;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils, System.Diagnostics,
  PackageInfoReader;

const
  RETRY_EVERY_MS = 250;

// Ascending, without repeats: A and B must be.
function SortedUnion(const A, B: TArray<Cardinal>): TArray<Cardinal>;
begin
  SetLength(Result, Length(A) + Length(B));
  var I := 0;
  var J := 0;
  var N := 0;
  while (I < Length(A)) or (J < Length(B)) do begin
    var Take: Cardinal;
    if (J >= Length(B)) or ((I < Length(A)) and (A[I] <= B[J])) then begin
      Take := A[I];
      Inc(I);
    end else begin
      Take := B[J];
      Inc(J);
    end;
    if (N > 0) and (Result[N - 1] = Take) then
      Continue;
    Result[N] := Take;
    Inc(N);
  end;
  SetLength(Result, N);
end;

// What of Wanted is not in Have; both ascending without repeats.
function SortedMinus(const Wanted, Have: TArray<Cardinal>): TArray<Cardinal>;
begin
  SetLength(Result, Length(Wanted));
  var J := 0;
  var N := 0;
  for var Rva in Wanted do begin
    while (J < Length(Have)) and (Have[J] < Rva) do
      Inc(J);
    if (J < Length(Have)) and (Have[J] = Rva) then
      Continue;
    Result[N] := Rva;
    Inc(N);
  end;
  SetLength(Result, N);
end;

{ TCoverageCollector.TModuleEntry }

destructor TCoverageCollector.TModuleEntry.Destroy;
begin
  StoreModule.Free;
  inherited;
end;

{ TCoverageCollector }

constructor TCoverageCollector.Create(const Environment: TCollectorEnvironment; Scope: TProfileScope;
  Store: TProfileStore; const Run: TStoreRunInfo; AcceptBreakpointBytesLeftBehind: Boolean;
  StartPaused: Boolean; ExactCounts: Boolean);
begin
  inherited Create;
  if (Environment.LineProbes = nil) or (Environment.Analysis = nil) or (not Assigned(Environment.Engine)) or
     (not Assigned(Environment.FindModule)) or (not Assigned(Environment.Modules)) or (Scope = nil) or
     (Store = nil) then
    raise EArgumentNilException.Create('TCoverageCollector.Create: an argument is missing');
  FEnv     := Environment;
  FScope   := Scope;
  FStore   := Store;
  FRun     := Run;
  FAccept  := AcceptBreakpointBytesLeftBehind;
  FStartPaused := StartPaused;
  FExactCounts := ExactCounts;
  FState   := TCollectionState.Idle;
  FModules := TObjectList<TModuleEntry>.Create(True);
end;

destructor TCoverageCollector.Destroy;
begin
  // The store must not be left saying "Collecting" by a collector that is gone.
  if Live then
    Finish(TCollectionEnd.SessionEnded);
  FModules.Free;
  FStore.Free;
  FScope.Free;
  inherited;
end;

class function TCoverageCollector.StateName(State: TCollectionState): string;
const
  NAMES: array[TCollectionState] of string = ('idle', 'collecting', 'paused', 'finalizing', 'ready', 'failed');
begin
  Result := NAMES[State];
end;

class function TCoverageCollector.ModuleStateName(State: TCollectedModuleState): string;
const
  NAMES: array[TCollectedModuleState] of string = ('notLoaded', 'outOfScope', 'notMeasurable', 'waiting',
    'partial', 'armed', 'refused');
begin
  Result := NAMES[State];
end;

class function TCoverageCollector.EndText(How: TCollectionEnd): string;
const
  TEXTS: array[TCollectionEnd] of string = (
    'the program ended',
    'the collection was stopped while the program ran',
    'the debugger detached',
    'the debugger ended the program',
    'the debug session ended',
    'the program could not be started',
    'the duration of the run elapsed');
begin
  Result := TEXTS[How];
end;

function TCoverageCollector.IsLive: Boolean;
begin
  Result := Live;
end;

function TCoverageCollector.Live: Boolean;
begin
  Result := FState in [TCollectionState.Collecting, TCollectionState.Paused];
end;

// Another run of the session that is still being collected, by a server
// process that exists: the session is not ready while there is one.
function TCoverageCollector.OtherRunIsCollecting: Boolean;
begin
  for var Run in FStore.Runs do
    if (Run.Id <> FRunId) and SameText(Run.State, 'Collecting') and ProfileProcessIsAlive(Run.ServerPid) then
      Exit(True);
  Result := False;
end;

procedure TCoverageCollector.Log(const Text: string);
begin
  if Assigned(FEnv.Log) then
    FEnv.Log('coverage: ' + Text);
end;

function TCoverageCollector.FindEntry(const ModuleName: string): TModuleEntry;
begin
  var Key := LowerCase(ModuleName);
  for var Entry in FModules do
    if Entry.Name = Key then
      Exit(Entry);
  Result := nil;
end;

function TCoverageCollector.EntryFor(const ModuleName: string): TModuleEntry;
begin
  Result := FindEntry(ModuleName);
  if Result <> nil then
    Exit;
  Result := TModuleEntry.Create;
  Result.Name  := LowerCase(ModuleName);
  Result.State := TCollectedModuleState.NotLoaded;
  FModules.Add(Result);
end;

function TCoverageCollector.IsPending(Entry: TModuleEntry): Boolean;
begin
  Result := Entry.State in [TCollectedModuleState.Waiting, TCollectedModuleState.Partial];
end;

function TCoverageCollector.ScopeBasisText: string;
begin
  case FScope.Basis of
    TProfileScopeBasis.Patterns:
      Result := 'the include list';
    TProfileScopeBasis.ReferenceFiles:
      Result := 'the source files of the reference';
    TProfileScopeBasis.SourceRoot:
      Result := 'source files under ' + FScope.SourceRoot;
  else
    Result := 'the main module (no source root was given)';
  end;
  if Length(FScope.Exclude) > 0 then
    Result := Result + ', minus the exclude list';
end;

function TCoverageCollector.RuledOutUnparsed(const Module: TSessionModule): Boolean;
// The question asked BEFORE the module's debug information is read. A unit
// list can rule a module out only under an include list of module: and unit:
// entries (ProfileScope.pas), so PACKAGEINFO is read only then.
begin
  if not FScope.ModuleMayHoldScope(Module.Name, Module.IsMain, nil, False) then
    Exit(True);
  if (FScope.Basis <> TProfileScopeBasis.Patterns) and (Length(FScope.Exclude) = 0) then
    Exit(False);
  var Info: TPackageInfo;
  if (Module.Path = '') or not ReadPackageInfo(Module.Path, Info) then
    Exit(False);
  Result := not FScope.ModuleMayHoldScope(Module.Name, Module.IsMain, Info.ContainedUnits, True);
end;

procedure TCoverageCollector.Register(Entry: TModuleEntry; Map: TModuleCodeMap; const Module: TSessionModule);
// The records that carry a probe, or carried one that fired, are what the
// store counts for this module: a confirmed record the engine left out (the
// program's own breakpoint instruction) could never be seen to run.
begin
  var Target := FEnv.Engine();
  if Target = nil then
    Exit;
  // A probe hit during a pause is neither armed nor a hit at this moment, and
  // it is a probe of the module all the same: it goes back at the resume. A
  // counting site is one in whatever state, and so is a count kept from a
  // mapping that went.
  var Probes := SortedUnion(SortedUnion(Target.ArmedProbes(Module.Base), Target.ParkedProbes(Module.Base)),
    FEnv.LineProbes.Hits(Entry.Name));
  var Counted: TArray<Cardinal>;
  var Counts := FEnv.LineProbes.Counts(Entry.Name);
  SetLength(Counted, Length(Counts));
  for var I := 0 to High(Counts) do
    Counted[I] := Counts[I].Rva;
  Probes := SortedUnion(Probes, Counted);
  if (Entry.StoreModule <> nil) and (Length(Entry.StoreModule.Rvas) = Length(Probes)) then
    Exit;   // this build is registered with exactly these records
  if Length(Probes) = 0 then begin
    Entry.Note := 'none of its records in scope could take a probe';
    Exit;
  end;
  if Module.Path = '' then begin
    Entry.State := TCollectedModuleState.NotMeasurable;
    Entry.Note  := 'the system reported no path for the module, so its file cannot be identified';
    Exit;
  end;
  var Identity := TStoreModuleIdentity.FromFile(Module.Path, string.Join('+', Module.Formats));
  var Registered := FStore.RegisterModule(FRunId, Identity, Map, Probes);
  Entry.StoreModule.Free;
  Entry.StoreModule := Registered;
  Entry.ProbeCount  := Length(Registered.Rvas);
  // What was written under the earlier registration is in the store; the
  // write is idempotent within the run, so the next one may pass everything.
  Entry.HitsWritten   := 0;
  Entry.CountsWritten := 0;
  Entry.RanWritten    := 0;
end;

procedure TCoverageCollector.ConsiderLoaded(Entry: TModuleEntry; const Module: TSessionModule);
begin
  var Map: TModuleCodeMap;
  var WhyNot: string;
  var CanBecomeReady: Boolean;
  if not FEnv.Analysis.TryGetCodeMap(Module.Base, Map, WhyNot, CanBecomeReady) then begin
    Entry.Note := WhyNot;
    if CanBecomeReady then
      Entry.State := TCollectedModuleState.Waiting
    else
      Entry.State := TCollectedModuleState.NotMeasurable;
    Exit;
  end;

  var InScope := FScope.Evaluate(Map, Module.IsMain);
  // What the scope selects and no routine range holds is asked for as well:
  // the line probes arm a record only where the routine analysis CONFIRMS it,
  // and for these it confirms exactly the ones that are code -- on x64 the
  // bodies of anonymous methods, whose entries only .pdata knows. The others
  // (a unit's final `end.` pointing at data) get no probe and are no line of
  // the session.
  Entry.RecordsInScope := InScope.LineCount + InScope.SelectedOutsideRoutineCount;
  // x86: the bodies of anonymous methods get a routine only once the MAP that
  // names them is indexed; until then they are outside every routine, so out
  // of scope. The module is considered again when the index is ready.
  var SecondPending := FEnv.Analysis.SecondProviderPending(Module.Base);
  if Entry.RecordsInScope = 0 then begin
    Entry.Note := 'none of its line records is in scope';
    if SecondPending then
      Entry.State := TCollectedModuleState.Partial
    else
      Entry.State := TCollectedModuleState.OutOfScope;
    Exit;
  end;

  var Wanted: TArray<Cardinal>;
  SetLength(Wanted, Entry.RecordsInScope);
  var Count := 0;
  for var I := 0 to High(Map.Lines) do
    if InScope.Lines[I] or InScope.OutsideRoutines[I] then begin
      Wanted[Count] := Map.Lines[I].Rva;   // Map.Lines is sorted by address
      Inc(Count);
    end;
  var Fresh := SortedMinus(Wanted, Entry.Requested);

  var Report: TLineProbeReport;
  var ArmedHere := FEnv.LineProbes.TryGetReport(Entry.Name, Report) and (Report.State = lpsArmed) and
    (Report.ModuleBase = Module.Base) and not Report.Partial;
  if (Length(Fresh) > 0) or not ArmedHere then begin
    // Without new addresses this still asks the line probes to arm the
    // standing request in THIS mapping, now: a module that came back.
    // Counting probes where a form fits (with exact counts the $CC-entered
    // form takes the rest), a one-shot on every record no counting site took.
    var Request := Default(TLineProbeRequest);
    Request.ModuleName := Entry.Name;
    Request.Rvas       := Fresh;
    Request.AcceptBreakpointBytesLeftBehindIfTheDebuggerDies := FAccept;
    Request.Counting        := True;
    Request.CountingOptions := TCountingFormOptions.AllForms;
    Request.CountingOptions.AllowEntered := FExactCounts;
    Request.OneShotFallback := True;
    if not FEnv.LineProbes.Arm(Request, Report) then begin
      Entry.State := TCollectedModuleState.Refused;
      Entry.Note  := Report.Note;
      Exit;
    end;
    Entry.Requested := SortedUnion(Entry.Requested, Fresh);
  end;

  case Report.State of
    lpsArmed: begin
      Entry.Note := Report.Note;
      if Report.Partial or SecondPending then
        Entry.State := TCollectedModuleState.Partial
      else
        Entry.State := TCollectedModuleState.Armed;
      Register(Entry, Map, Module);
    end;
    lpsRefused: begin
      Entry.State := TCollectedModuleState.Refused;
      Entry.Note  := Report.Note;
    end;
  else
    Entry.State := TCollectedModuleState.Waiting;
    Entry.Note  := Report.Note;
  end;
end;

procedure TCoverageCollector.Consider(const ModuleName: string; Base: UInt64);
begin
  if not Live then
    Exit;
  var Entry := EntryFor(ModuleName);
  var Module: TSessionModule;
  // Results are kept by module NAME, so one mapping of a name is measured. A
  // mapping that is armed and still there keeps the name: the loader maps an
  // image a second time in passing (docs/TRAPS.md), and that second mapping
  // must not take the first one's place.
  if (Entry.Base <> 0) and (Entry.Base <> Base) and
     (Entry.State in [TCollectedModuleState.Armed, TCollectedModuleState.Partial]) and
     FEnv.FindModule(ModuleName, Entry.Base, False, Module) then
    Exit;
  if not FEnv.FindModule(ModuleName, Base, False, Module) then begin
    Entry.State := TCollectedModuleState.NotLoaded;
    Entry.Base  := 0;
    Exit;
  end;
  // Settled for this mapping: nothing more to find out.
  if (Entry.Base = Module.Base) and not IsPending(Entry) and (Entry.State <> TCollectedModuleState.NotLoaded) then
    Exit;
  var Clock := TStopwatch.StartNew;
  var NewMapping := Entry.Base <> Module.Base;
  Entry.Base   := Module.Base;
  Entry.Path   := Module.Path;
  Entry.IsMain := Module.IsMain;
  Entry.Note   := '';
  try
    if RuledOutUnparsed(Module) then begin
      Entry.State := TCollectedModuleState.OutOfScope;
      Entry.Note  := 'ruled out by the scope before its debug information was read';
      Exit;
    end;
    // From here on the module's debug information is loaded, synchronously:
    // its probes have to be in before its code runs.
    if not FEnv.FindModule(ModuleName, Module.Base, True, Module) then begin
      Entry.State := TCollectedModuleState.NotLoaded;
      Entry.Base  := 0;
      Exit;
    end;
    Entry.Formats := string.Join('+', Module.Formats);
    ConsiderLoaded(Entry, Module);
    if NewMapping and (Entry.State in [TCollectedModuleState.Armed, TCollectedModuleState.Partial]) then
      Inc(Entry.Loads);
  finally
    Entry.Milliseconds := Clock.Elapsed.TotalMilliseconds;
    if Entry.State in [TCollectedModuleState.Armed, TCollectedModuleState.Partial, TCollectedModuleState.Refused] then
      Log(Format('%s at $%x: %s; %d record(s) in scope, %d with a probe; %.1f ms%s',
        [Entry.Name, Entry.Base, ModuleStateName(Entry.State), Entry.RecordsInScope,
         Entry.ProbeCount, Entry.Milliseconds, IfThen(Entry.Note <> '', ' (' + Entry.Note + ')', '')]));
  end;
end;

procedure TCoverageCollector.Fail(const Error: string);
begin
  FError := Error;
  FState := TCollectionState.Failed;
  Log('failed: ' + Error);
  if FStore = nil then
    Exit;
  try
    if FRunId <> 0 then
      FStore.EndRun(FRunId, 0, 'Failed', FStops, 0, False);
    // A session that holds the results of other runs is not failed by one
    // that is: the run says what happened to it (and the note why), and the
    // session stays what its other runs make it.
    var OtherRuns := 0;
    for var Run in FStore.Runs do
      if Run.Id <> FRunId then
        Inc(OtherRuns);
    if OtherRuns = 0 then
      FStore.SetSessionState('Failed', Error)
    else begin
      if FRunId <> 0 then
        FStore.SetRunNote(FRunId, Error);
      if not OtherRunIsCollecting then
        FStore.SetSessionState('Ready');
    end;
  except
    on E: Exception do
      Log('the failure could not be recorded: ' + E.Message);
  end;
  for var Entry in FModules do
    FreeAndNil(Entry.StoreModule);
  FreeAndNil(FStore);
end;

function TCoverageCollector.Start(out Error: string): Boolean;
begin
  Error := '';
  if FState <> TCollectionState.Idle then begin
    Error := 'the collection was started before';
    Exit(False);
  end;
  try
    FRunId := FStore.BeginRun(FRun);
    FStore.SetSessionState('Collecting');
  except
    on E: Exception do begin
      Fail('the results store could not be written: ' + E.Message);
      Error := FError;
      Exit(False);
    end;
  end;
  // What an earlier collection of this process recorded is not this one's: its
  // hits go, and the probes that fired for it can be armed again. A pause it
  // ended in is not this one's either.
  var Target := FEnv.Engine();
  if Target <> nil then begin
    Target.ClearProbeHits;
    Target.ResumeProbes(False);
  end;
  FState := TCollectionState.Collecting;
  if FStartPaused then begin
    if Target = nil then begin
      Fail('a collection cannot start paused without a debug engine');
      Error := FError;
      Exit(False);
    end;
    // Before the first module is considered: every probe that goes in is
    // ignored from its first hit on.
    Target.PauseProbes;
    FState := TCollectionState.Paused;
  end;
  try
    for var Module in FEnv.Modules() do begin
      Consider(Module.Name, Module.Base);
      var Entry := FindEntry(Module.Name);
      if (Entry = nil) or (Entry.State <> TCollectedModuleState.Refused) then
        Continue;
      // A refusal of the engine is about the process, not the module: every
      // other module would be refused as well.
      Error := Entry.Note;
      Break;
    end;
  except
    on E: Exception do
      Error := E.ClassName + ': ' + E.Message;
  end;
  if Error = '' then
    Exit(True);
  FEnv.LineProbes.Disarm('');
  Fail(Error);
  Result := False;
end;

procedure TCoverageCollector.ModuleLoaded(const ModuleName: string; Base: UInt64);
begin
  if not Live then
    Exit;
  try
    // The main executable has no load event: the first module event of the
    // process is the first moment its code can be read, and none of it has run.
    // (A collection armed with the launch met it as "not loaded" at its start.)
    var Main := FindEntry(FEnv.MainModuleName);
    if (FEnv.MainModuleName <> '') and ((Main = nil) or (Main.State = TCollectedModuleState.NotLoaded)) then
      Consider(FEnv.MainModuleName, 0);
    Consider(ModuleName, Base);
    // A request the engine refuses as a whole is refused for every module.
    var Entry := FindEntry(ModuleName);
    if (Entry <> nil) and (Entry.State = TCollectedModuleState.Refused) then begin
      FEnv.LineProbes.Disarm('');
      Fail(Entry.Note);
    end;
  except
    on E: Exception do
      Log(Format('considering %s at its load event raised %s: %s', [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TCoverageCollector.ModuleRelocated;
begin
  if not Live then
    Exit;
  try
    for var I := 0 to FModules.Count - 1 do
      if FModules[I].State = TCollectedModuleState.Waiting then
        Consider(FModules[I].Name, FModules[I].Base);
  except
    on E: Exception do
      Log(Format('considering the modules that waited raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

procedure TCoverageCollector.ModuleUnloaded(const ModuleName: string; Base: UInt64);
begin
  var Entry := FindEntry(ModuleName);
  // Another mapping of the name than the one the entry is about: nothing of
  // what is measured went away.
  if (Entry = nil) or (Entry.Base <> Base) then
    Exit;
  Entry.Base := 0;
  if Entry.State in [TCollectedModuleState.Armed, TCollectedModuleState.Partial, TCollectedModuleState.Waiting] then
    Entry.Note := 'unloaded; armed again at its next load';
  Entry.State := TCollectedModuleState.NotLoaded;
  if not Live then
    Exit;
  // The name may have another mapping that is still there (the one the loader
  // mapped in passing took the entry over, or the program holds two): it is
  // considered now, since no load event will come for it.
  try
    var Other: TSessionModule;
    if FEnv.FindModule(ModuleName, 0, False, Other) and (Other.Base <> Base) then
      Consider(ModuleName, Other.Base);
  except
    on E: Exception do
      Log(Format('considering the other mapping of %s raised %s: %s', [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TCoverageCollector.Tick;
begin
  if not Live then
    Exit;
  var Now64 := GetTickCount64;
  if Now64 - FLastTick < RETRY_EVERY_MS then
    Exit;
  FLastTick := Now64;
  try
    for var I := 0 to FModules.Count - 1 do begin
      var Entry := FModules[I];
      if not IsPending(Entry) then
        Continue;
      // Armed in part: nothing to do until the provider it waits for is ready.
      if (Entry.State = TCollectedModuleState.Partial) and (Entry.Base <> 0) and
         FEnv.Analysis.SecondProviderPending(Entry.Base) then
        Continue;
      Consider(Entry.Name, Entry.Base);
    end;
  except
    on E: Exception do
      Log(Format('the retry raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

procedure TCoverageCollector.StopReported;
begin
  if Live then
    Inc(FStops);
end;

function TCoverageCollector.Counting: ICountingPatchTarget;
begin
  Result := nil;
  var Target := FEnv.Engine();
  if Target <> nil then
    Supports(Target, ICountingPatchTarget, Result);
end;

// The probes of a module in the program now: counting sites by form, and the
// records on one-shots (armed, parked during a pause, or hit).
procedure TCoverageCollector.CountForms(Entry: TModuleEntry; const CountingTarget: ICountingPatchTarget;
  var Module: TCollectedModule);
begin
  var Target := FEnv.Engine();
  if (Entry.Base = 0) or (Target = nil) then
    Exit;
  if CountingTarget <> nil then
    for var Site in CountingTarget.CountingProbeSites(Entry.Base) do
      if Site.State = cssInstalled then
        Inc(Module.Forms[Site.Form]);
  Module.OneShots := Length(SortedUnion(SortedUnion(Target.ArmedProbes(Entry.Base), Target.ParkedProbes(Entry.Base)),
    FEnv.LineProbes.Hits(Entry.Name)));
end;

// What a module has recorded, as the store takes it: exact counts, and lower
// bounds -- a count that stopped before the end, a one-shot (1), and a
// one-shot folded into the count of the same record (a later mapping where its
// counting site was refused). Ran is the records that ran; Sum the counts and
// one-shots together, which only grow within a run.
procedure TCoverageCollector.ReadResults(Entry: TModuleEntry; out Exact, Lower: TArray<TCountingProbeCount>;
  out Ran: Integer; out Sum: UInt64);
begin
  Exact := nil;
  Lower := nil;
  Ran := 0;
  Sum := 0;
  var Counts := FEnv.LineProbes.Counts(Entry.Name);
  var ByRva := TDictionary<Cardinal, TCountingProbeCount>.Create;
  try
    for var Count in Counts do
      if Count.Count > 0 then
        ByRva.AddOrSetValue(Count.Rva, Count);
    for var Rva in FEnv.LineProbes.Hits(Entry.Name) do begin
      var Count: TCountingProbeCount;
      if not ByRva.TryGetValue(Rva, Count) then begin
        Count := Default(TCountingProbeCount);
        Count.Rva := Rva;
      end;
      Inc(Count.Count);
      Count.Exact := False;
      ByRva.AddOrSetValue(Rva, Count);
    end;
    var Rvas := ByRva.Keys.ToArray;
    TArray.Sort<Cardinal>(Rvas);
    SetLength(Exact, Length(Rvas));
    SetLength(Lower, Length(Rvas));
    var ExactCount := 0;
    var LowerCount := 0;
    for var Rva in Rvas do begin
      var Count := ByRva[Rva];
      Inc(Sum, Count.Count);
      Inc(Ran);
      if Count.Exact then begin
        Exact[ExactCount] := Count;
        Inc(ExactCount);
      end else begin
        Lower[LowerCount] := Count;
        Inc(LowerCount);
      end;
    end;
    SetLength(Exact, ExactCount);
    SetLength(Lower, LowerCount);
  finally
    ByRva.Free;
  end;
end;

function TCoverageCollector.WriteHits(const Kind, Note: string): Int64;

  function Written(Module: TStoreModule; const Counts: TArray<TCountingProbeCount>; Exact: Boolean): Int64;
  begin
    if Length(Counts) = 0 then
      Exit(0);
    var Rvas: TArray<Cardinal>;
    var Values: TArray<Int64>;
    SetLength(Rvas, Length(Counts));
    SetLength(Values, Length(Counts));
    for var I := 0 to High(Counts) do begin
      Rvas[I] := Counts[I].Rva;
      Values[I] := Int64(Counts[I].Count);
    end;
    Result := FStore.AddHits(FRunId, Module, Rvas, Values, Exact).NewlyRan;
  end;

begin
  Result := 0;
  var Final := Kind <> 'snapshot';
  for var Entry in FModules do begin
    if Entry.StoreModule = nil then
      Continue;
    var Exact, Lower: TArray<TCountingProbeCount>;
    var Ran: Integer;
    var Sum: UInt64;
    ReadResults(Entry, Exact, Lower, Ran, Sum);
    // Counts only grow within a run (a clear starts the run's writes over): the
    // same sum and the same records are the same results.
    if (Sum = Entry.CountsWritten) and (Ran = Entry.RanWritten) and not Final then
      Continue;
    Inc(Result, Written(Entry.StoreModule, Exact, True));
    Inc(Result, Written(Entry.StoreModule, Lower, False));
    Entry.CountsWritten := Sum;
    Entry.RanWritten    := Ran;
  end;
  if Final or (Result > 0) then
    FStore.AddSegment(Kind, Result, Note);
end;

function TCoverageCollector.Snapshot(Requested: Boolean): Int64;
begin
  Result := 0;
  if (not Live) or (FStore = nil) then
    Exit;
  try
    Result := WriteHits('snapshot', '');
    if not Requested then
      Exit;
    // WriteHits records a segment only when something is new; a snapshot
    // somebody asked for is recorded either way.
    if Result = 0 then
      FStore.AddSegment('snapshot', 0, 'requested; nothing new');
    FTotals := FStore.Totals;
    FHasTotals := True;
  except
    on E: Exception do
      Log(Format('the snapshot raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

function TCoverageCollector.Pause(out Error: string): Boolean;
begin
  Error := '';
  if FState = TCollectionState.Paused then begin
    Error := 'The collection is already paused; profile_resume records again.';
    Exit(False);
  end;
  if FState <> TCollectionState.Collecting then begin
    Error := 'No collection is running.';
    Exit(False);
  end;
  var Target := FEnv.Engine();
  if Target = nil then begin
    Error := 'There is no live debuggee to pause the collection in.';
    Exit(False);
  end;
  Target.PauseProbes;
  FState := TCollectionState.Paused;
  // What was recorded up to here is in the store before anything else happens.
  Snapshot;
  Log('paused: probes stay armed, hits are not recorded');
  Result := True;
end;

function TCoverageCollector.Resume(out Error: string): Boolean;
begin
  Error := '';
  if FState <> TCollectionState.Paused then begin
    Error := 'The collection is not paused.';
    if FState <> TCollectionState.Collecting then
      Error := 'No collection is running.';
    Exit(False);
  end;
  var Target := FEnv.Engine();
  var Rearmed := 0;
  if Target <> nil then
    Rearmed := Target.ResumeProbes(True);
  FState := TCollectionState.Collecting;
  Log(Format('resumed: %d probe(s) hit while paused were written back', [Rearmed]));
  Result := True;
end;

function TCoverageCollector.Clear(out Error: string): Boolean;
begin
  Error := '';
  if (not Live) or (FStore = nil) then begin
    Error := 'No collection is running.';
    Exit(False);
  end;
  try
    var Target := FEnv.Engine();
    var Rearmed := 0;
    if Target <> nil then
      Rearmed := Target.RearmFiredProbes;
    var Registered: TArray<TStoreModule> := nil;
    for var Entry in FModules do begin
      if Entry.StoreModule <> nil then
        Registered := Registered + [Entry.StoreModule];
      Entry.HitsWritten   := 0;
      Entry.CountsWritten := 0;
      Entry.RanWritten    := 0;
    end;
    FStore.ClearRunHits(FRunId, Registered);
    FStore.AddSegment('clear', 0, Format('%d probe(s) written back', [Rearmed]));
    FTotals := FStore.Totals;
    FHasTotals := True;
    Log(Format('cleared: the hits of this run forgotten, %d probe(s) written back', [Rearmed]));
    Result := True;
  except
    on E: Exception do begin
      Error := 'the results could not be cleared: ' + E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

procedure TCoverageCollector.Finish(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
begin
  if not Live then
    Exit;
  FEndedBy := How;
  FHasExitCode := How = TCollectionEnd.ProcessExited;
  FExitCode    := ExitCode;
  // A collection that ends while it is paused gives its parked probes up:
  // their bytes are the program's already, and nothing is written for them.
  if FState = TCollectionState.Paused then begin
    var Target := FEnv.Engine();
    if Target <> nil then
      Target.ResumeProbes(False);
  end;
  if How = TCollectionEnd.LaunchFailed then begin
    Fail('the program could not be started: ' + Detail);
    Exit;
  end;
  FState := TCollectionState.Finalizing;
  try
    // Stopped: the probes go first (with the threads held), so that nothing
    // can fire between the last read of the hits and the end. When the
    // process is gone there is nothing to take away, and the engine has
    // already restored its bytes at a detach; the requests are only dropped
    // -- except at the program's own end, where the engine still stands for
    // a process that no longer exists and must not be asked to write.
    if How <> TCollectionEnd.ProcessExited then
      FEnv.LineProbes.Disarm('');
    WriteHits('final', EndText(How));
    FStore.SetRunNote(FRunId, EndText(How));
    FStore.EndRun(FRunId, ExitCode, 'Ready', FStops, 0, How = TCollectionEnd.ProcessExited);
    // Another server process may be appending a run of its own to this
    // session right now: the session is ready when the last of them ends.
    if not OtherRunIsCollecting then
      FStore.SetSessionState('Ready');
    FTotals := FStore.Totals;
    FHasTotals := True;
    FState := TCollectionState.Ready;
    Log(Format('ended (%s): %d of %d line(s) ran', [EndText(How), FTotals.LinesCovered, FTotals.Lines]));
  except
    on E: Exception do begin
      Fail('the results could not be written: ' + E.ClassName + ': ' + E.Message);
      Exit;
    end;
  end;
  // The database is the interchange format from here on: nothing keeps it open.
  for var Entry in FModules do begin
    var Exact, Lower: TArray<TCountingProbeCount>;
    var Sum: UInt64;
    ReadResults(Entry, Exact, Lower, Entry.HitsWritten, Sum);
    FreeAndNil(Entry.StoreModule);
  end;
  FreeAndNil(FStore);
end;

function TCoverageCollector.Status: TCollectionStatus;
begin
  Result := Default(TCollectionStatus);
  Result.State      := FState;
  Result.EndedBy    := FEndedBy;
  Result.Error      := FError;
  Result.ScopeBasis := ScopeBasisText;
  Result.Stops      := FStops;
  Result.ArmedNow   := FEnv.LineProbes.Stats.Armed;
  Result.RunId      := FRunId;
  Result.Totals     := FTotals;
  Result.HasTotals  := FHasTotals;
  Result.HasExitCode := FHasExitCode;
  Result.ExitCode   := FExitCode;
  Result.Parked     := FEnv.LineProbes.Stats.Parked;
  Result.ExactCounts := FExactCounts;
  var CountingTarget := Counting;
  if CountingTarget <> nil then begin
    var Stats := CountingTarget.CountingPatchStats;
    Inc(Result.ArmedNow, Stats.InstalledTotal);
    Result.EnteredPasses := Stats.EnteredPasses;
  end;
  SetLength(Result.Modules, FModules.Count);
  var Count := 0;
  // The main executable first, then in the order the modules were met.
  for var Pass := 0 to 1 do
    for var Entry in FModules do begin
      if Entry.IsMain <> (Pass = 0) then
        Continue;
      var Module := Default(TCollectedModule);
      Module.Name           := Entry.Name;
      Module.Path           := Entry.Path;
      Module.IsMain         := Entry.IsMain;
      Module.Formats        := Entry.Formats;
      Module.State          := Entry.State;
      Module.Note           := Entry.Note;
      Module.RecordsInScope := Entry.RecordsInScope;
      Module.Loads          := Entry.Loads;
      Module.Milliseconds   := Entry.Milliseconds;
      Module.Probes := Entry.ProbeCount;
      if Entry.StoreModule <> nil then begin
        var Exact, Lower: TArray<TCountingProbeCount>;
        var Sum: UInt64;
        ReadResults(Entry, Exact, Lower, Module.Hits, Sum);
      end
      else if Entry.ProbeCount > 0 then
        Module.Hits := Entry.HitsWritten;
      CountForms(Entry, CountingTarget, Module);
      if IsPending(Entry) then
        Inc(Result.Pending);
      Inc(Result.Probes, Module.Probes);
      Inc(Result.Hits, Module.Hits);
      for var Form := Low(TCountingForm) to High(TCountingForm) do
        Inc(Result.Forms[Form], Module.Forms[Form]);
      Inc(Result.OneShots, Module.OneShots);
      Result.Modules[Count] := Module;
      Inc(Count);
    end;
end;

end.
