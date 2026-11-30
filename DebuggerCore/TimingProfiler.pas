unit TimingProfiler;

// One routine timing collection of one debug session
// (docs/PROFILER_COVERAGE_PLAN.md, "The runtime in the target" and increment
// 14; mechanism in docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing").
//
// The collection needs the timing runtime in the program
// (ProfilerRuntime\DelphiProfRt*.dll): the engine loads it at a STOP, with a
// call it makes on the stopped thread (ITimingPatchTarget.LoadTimingRuntime),
// and allocates the arena the runtime writes into. So:
//
//   * started on a live session: the program must be stopped; the runtime is
//     loaded and every loaded module considered at once;
//   * armed with a launch or an attach: the collection waits for the first stop
//     (the entry stop of a launch, the attach stop) and does the same there.
//     A run nobody attends (TDebugSession.RunProfile) stops at the entry for
//     that and goes on by itself;
//   * a module loaded later is considered at its load event.
//
// Considering a module: its code map, the routines the scope selects (a routine
// is in scope when one of its line records is), the sites the routine analysis
// gives each (TimingProbeForms.ChooseTimingSites), the routines registered in
// the store as sampling registers its frames, an id per routine, and the sites
// installed (ITimingPatchTarget.ArmTimingSites).
//
// The results stay in the program until they are read: at a snapshot (every
// query), at a pause and a clear, and at the end. A read copies the arena's
// threads and nodes, converts ticks to nanoseconds with the frequency measured
// over the collection, and writes timing_stat and timing_tree (the shared
// schema) and the threads, replacing what the last read wrote.
//
// Line level (`level: "line"`, increment 15, both bitnesses): every timed
// routine's lines get line sites too (TimingProbeForms.ChooseTimingSites), an
// id per (routine, file, line), and the runtime's tables are written: each
// routine's entry lines, entry adjustment and (x86, return replaced) the line
// the thunk passes, each line's routine. A read adds line_stat (hits, self,
// total per file, line and routine). x64 functions only .pdata knows
// (anonymous-method bodies) are timed as routines of their own, named after
// their first line, at either level.
//
// The unit knows neither the session class nor a front end; nothing here
// speaks JSON. Every public method runs on the thread that pumps the events.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}
{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils, System.Generics.Collections,
  DebugSessionTypes, CodeMap, CodePatchMap, CountingProbeForms, TimingProbeForms, TimingArena, ProfileScope,
  ProfileStore, CoverageCollector;

type
  /// <summary>A timing collection's own counters, for reports.</summary>
  TTimingStatus = record
    /// <summary>Why nothing is measured yet (the runtime waits for a stop), or
    /// empty.</summary>
    Waiting: string;
    /// <summary>The runtime is in the program.</summary>
    RuntimeLoaded: Boolean;
    /// <summary>The DLL.</summary>
    RuntimePath: string;
    /// <summary>The arena, in bytes.</summary>
    ArenaBytes: UInt64;
    /// <summary>Time the load took, in milliseconds.</summary>
    LoadMs: Double;
    /// <summary>The runtime's load address and its clock routine (see
    /// <c>TTimingRuntimeState.TicksRoutine</c>).</summary>
    RuntimeBase, TicksRoutine: UInt64;
    /// <summary>x86: the thunk a replaced return address leads to; 0 on
    /// x64.</summary>
    ReturnThunk: UInt64;
    /// <summary>Routines timed, every module together.</summary>
    RoutinesTimed: Integer;
    /// <summary>Routines in scope not timed (no entry site, an exit no site
    /// fits on x64, the engine refused a site).</summary>
    RoutinesNotTimed: Integer;
    /// <summary>x86: routines timed by replacing their return address.</summary>
    ReturnReplaced: Integer;
    /// <summary>Sites installed now, by form.</summary>
    Forms: array[TCountingForm] of Integer;
    /// <summary>Sites the engine refused.</summary>
    SitesRefused: Integer;
    /// <summary>Threads that reached a timed routine.</summary>
    Threads: Integer;
    /// <summary>Call-tree nodes used, and available.</summary>
    Nodes, NodeCapacity: Cardinal;
    /// <summary>Entries and exits recorded, exits by exception among them.</summary>
    Enters, Leaves, ExceptionLeaves: UInt64;
    /// <summary>Events the runtime could not record, by reason.</summary>
    DroppedNoThread, DroppedNoNode, DroppedDepth, Reentries, UnmatchedLeaves, LostReturns: UInt64;
    /// <summary>Time stamp counter ticks per microsecond, as measured.</summary>
    TicksPerUs: Double;
    /// <summary><c>routine</c> or <c>line</c>.</summary>
    Level: string;
    /// <summary>Line-level time was asked for.</summary>
    LineLevel: Boolean;
    /// <summary>Line records with a site of their own, opened by an entry, and
    /// passed at an exit (the routine's <c>end</c>).</summary>
    LinesWithSite, LinesAtEntry, LinesAtExit: Integer;
    /// <summary>Confirmed records of timed routines with no event: their time
    /// goes to the line before them.</summary>
    LinesWithoutSite: Integer;
    /// <summary>Passes of lines recorded, every thread together.</summary>
    LinePasses: UInt64;
    /// <summary>Line events whose routine was not the thread's top frame: the
    /// pass counted, no time (a finally block the system unwinder ran, a
    /// routine begun before the collection).</summary>
    LinesOutsideFrame: UInt64;
    /// <summary>x64: anonymous-method bodies (functions only .pdata knows)
    /// timed.</summary>
    AnonymousTimed: Integer;
  end;

  /// <summary>One timing collection.</summary>
  TTimingProfiler = class
  private type
    TRoutineInfo = record
      MethodId: Int64;
      Module: string;
      Rva: Cardinal;
    end;
    TLineInfo = record
      MethodId: Int64;
      FileId: Int64;
      Line: Integer;
      Routine: Cardinal;
    end;
    // A routine of a module about to be armed: its plan, and what the store
    // knows it by.
    TArmedRoutine = record
      Plan: TTimingRoutinePlan;
      FirstRecord: Cardinal;     // its first line record, module-relative
      Unmapped: Boolean;         // x64: a function only .pdata knows
      Id: Cardinal;
      MethodId: Int64;
    end;
    TModuleEntry = class
      Name: string;
      Path: string;
      IsMain: Boolean;
      Base: UInt64;
      State: TCollectedModuleState;
      Note: string;
      Routines: Integer;
      Timed: Integer;
      Milliseconds: Double;
    end;
    TArenaCopy = record
      Header: TTimingArenaHeader;
      Threads: TArray<TTimingThread>;
      Nodes: TArray<TTimingNode>;
    end;
  private
    FEnv:       TCollectorEnvironment;
    FScope:     TProfileScope;      // owned
    FStore:     TProfileStore;      // owned; nil once ended
    FRun:       TStoreRunInfo;
    FRunId:     Int64;
    FState:     TCollectionState;
    FEndedBy:   TCollectionEnd;
    FError:     string;
    FStops:     Integer;
    FHasExitCode: Boolean;
    FExitCode:  Integer;
    FStartPaused: Boolean;
    FAccept:    Boolean;
    FRuntime:   TTimingRuntimeState;
    FWaiting:   string;
    FModules:   TObjectList<TModuleEntry>;
    FRoutines:  TList<TRoutineInfo>;
    FRoutineIds: TDictionary<string, Cardinal>;   // module + '|' + rva -> id
    FNotTimed:  Integer;
    FReplaced:  Integer;
    FRefused:   Integer;
    FForms:     array[TCountingForm] of Integer;
    FTsc0, FQpc0: Int64;
    FTicksPerNs: Double;
    FLast:      TArenaCopy;
    FHasLast:   Boolean;
    FLastEvents: UInt64;
    FLineLevel: Boolean;
    FLines:     TList<TLineInfo>;                  // line id - 1
    FLineIds:   TDictionary<string, Cardinal>;     // routine + '|' + file + '|' + line -> id
    FRoutineInfos: TList<TTimingRoutineInfo>;      // routine id; entry 0 unused
    FTables:    TTimingArenaHeader;                // the offsets and capacities of the runtime's tables
    FLinesWithSite, FLinesAtEntry, FLinesAtExit, FLinesWithoutSite: Integer;
    FAnonymous: Integer;
    FLinePasses: UInt64;
    procedure Log(const Text: string);
    function  Live: Boolean;
    function  Target: ITimingPatchTarget;
    procedure Fail(const Error: string);
    function  RuntimePath(Is64: Boolean): string;
    function  TryLoadRuntime(out Error: string): Boolean;
    procedure ConsiderAll;
    procedure Consider(const Module: TSessionModule);
    function  PlanModule(Base: UInt64; IsMain: Boolean; Map: TModuleCodeMap; out Routines: TArray<TArmedRoutine>;
      out WhyNot: string): Boolean;
    procedure ArmModule(Entry: TModuleEntry; const Loaded: TSessionModule; Map: TModuleCodeMap;
      var Routines: TArray<TArmedRoutine>);
    function  RecordsToRegister(const Routines: TArray<TArmedRoutine>): TArray<Cardinal>;
    procedure IdentifyRoutines(const ModuleName: string; Map: TModuleCodeMap; Registered: TStoreModule;
      var Routines: TArray<TArmedRoutine>);
    function  AnonymousMethodId(const ModuleName: string; Map: TModuleCodeMap; const Item: TArmedRoutine): Int64;
    function  LineIdOf(Routine: Cardinal; Registered: TStoreModule; Rva: Cardinal; MethodId: Int64): Cardinal;
    function  RequestsOf(const Routines: TArray<TArmedRoutine>; Registered: TStoreModule): TArray<TTimingSiteRequest>;
    procedure WriteTables(const Routines: TArray<TArmedRoutine>; FirstNewLine: Cardinal);
    function  EntryFor(const Name: string; Base: UInt64): TModuleEntry;
    function  ReadArena(out Copy: TArenaCopy): Boolean;
    function  MeasureFrequency: Double;
    function  WriteResults(const Kind, Note: string): UInt64;
    procedure WriteHeaderField(Offset: Integer; Value: Cardinal);
  public
    /// <summary>A collection that has not started.</summary>
    /// <param name="Environment">What the session provides.</param>
    /// <param name="Scope">Which routines are timed; owned from now on.</param>
    /// <param name="Store">The session's store, open for writing; owned from now on.</param>
    /// <param name="Run">The program, for the store's run row.</param>
    /// <param name="AcceptBytesLeftBehind">The owner accepted patches in a
    /// process attached to with killOnDetach false.</param>
    /// <param name="StartPaused">Nothing is recorded until resumed.</param>
    /// <param name="LineLevel">Time every source line as well.</param>
    constructor Create(const Environment: TCollectorEnvironment; Scope: TProfileScope; Store: TProfileStore;
      const Run: TStoreRunInfo; AcceptBytesLeftBehind, StartPaused: Boolean; LineLevel: Boolean = False);
    destructor Destroy; override;
    /// <summary>Whether the machine's time stamp counter can time a
    /// collection: invariant (CPUID 80000007h, EDX bit 8), so that it runs at
    /// one rate on every core and in every power state.</summary>
    /// <param name="Why">Why not.</param>
    class function TimeSourceUsable(out Why: string): Boolean; static;
    /// <summary>Starts: at a stop, the runtime is loaded and every module
    /// considered; otherwise both wait for the first stop.</summary>
    /// <param name="AtLaunch">Armed with the launch or the attach: there is
    /// no process yet.</param>
    /// <param name="Error">Why it did not start.</param>
    function Start(AtLaunch: Boolean; out Error: string): Boolean;
    /// <summary>A module was mapped.</summary>
    procedure ModuleLoaded(const ModuleName: string; Base: UInt64);
    /// <summary>A module was unmapped.</summary>
    procedure ModuleUnloaded(const ModuleName: string; Base: UInt64);
    /// <summary>One turn of the session's pump.</summary>
    procedure Tick;
    /// <summary>The debugger reported a stop: the moment the runtime is loaded
    /// when it is not yet.</summary>
    procedure StopReported;
    /// <summary>Writes what was recorded so far.</summary>
    /// <param name="Requested">Write even when nothing changed.</param>
    /// <returns>Exits recorded so far.</returns>
    function Snapshot(Requested: Boolean = False): Int64;
    /// <summary>Records nothing from now on; the sites stay.</summary>
    function Pause(out Error: string): Boolean;
    /// <summary>Records again.</summary>
    function Resume(out Error: string): Boolean;
    /// <summary>Forgets what was recorded: activations that began before are
    /// not recorded either.</summary>
    function Clear(out Error: string): Boolean;
    /// <summary>The engine is about to detach or end the program: the arena is
    /// read while the program still answers.</summary>
    procedure EngineGoing;
    /// <summary>Ends the collection: the sites are taken away when the program
    /// goes on, the results written.</summary>
    procedure Finish(How: TCollectionEnd; ExitCode: Integer = 0; const Detail: string = '');
    /// <summary>For reports.</summary>
    function Status: TCollectionStatus;
    /// <summary>The collection's own counters.</summary>
    function TimingStatus: TTimingStatus;
    /// <summary>True while it collects or is paused.</summary>
    function IsLive: Boolean;
    /// <summary>Where it stands.</summary>
    property State: TCollectionState read FState;
  end;

implementation

uses
  System.IOUtils, System.Math, Winapi.Windows, Disassembler, MapFileReader;

const
  RUNTIME_DLL_64 = 'DelphiProfRt64.dll';
  RUNTIME_DLL_32 = 'DelphiProfRt32.dll';
  ARENA_READ_CHUNK = 4 * 1024 * 1024;
  // Offsets of the two header fields the debugger changes while the runtime runs.
  HEADER_PAUSED = 8;
  HEADER_EPOCH = 12;

function ReadTsc: Int64;
asm
{$IFDEF CPUX64}
  .NOFRAME
  rdtsc
  shl rdx, 32
  or rax, rdx
{$ELSE}
  rdtsc
{$ENDIF}
end;

function CpuHasInvariantTsc: Boolean;
asm
{$IFDEF CPUX64}
  .PUSHNV RBX
  mov eax, $80000000
  xor ecx, ecx
  cpuid
  cmp eax, $80000007
  jb @No
  mov eax, $80000007
  xor ecx, ecx
  cpuid
  bt edx, 8
  setc al
  jmp @Done
@No:
  xor eax, eax
@Done:
{$ELSE}
  push ebx
  mov eax, $80000000
  xor ecx, ecx
  cpuid
  cmp eax, $80000007
  jb @No
  mov eax, $80000007
  xor ecx, ecx
  cpuid
  bt edx, 8
  setc al
  jmp @Done
@No:
  xor eax, eax
@Done:
  pop ebx
{$ENDIF}
end;

{ TTimingProfiler }

constructor TTimingProfiler.Create(const Environment: TCollectorEnvironment; Scope: TProfileScope;
  Store: TProfileStore; const Run: TStoreRunInfo; AcceptBytesLeftBehind, StartPaused, LineLevel: Boolean);
begin
  inherited Create;
  FEnv := Environment;
  FScope := Scope;
  FStore := Store;
  FRun := Run;
  FAccept := AcceptBytesLeftBehind;
  FStartPaused := StartPaused;
  FLineLevel := LineLevel;
  FModules := TObjectList<TModuleEntry>.Create(True);
  FRoutines := TList<TRoutineInfo>.Create;
  FRoutineIds := TDictionary<string, Cardinal>.Create;
  FLines := TList<TLineInfo>.Create;
  FLineIds := TDictionary<string, Cardinal>.Create;
  FRoutineInfos := TList<TTimingRoutineInfo>.Create;
  FRoutineInfos.Add(Default(TTimingRoutineInfo));
end;

destructor TTimingProfiler.Destroy;
begin
  if Live then
    Finish(TCollectionEnd.SessionEnded);
  FRoutineInfos.Free;
  FLineIds.Free;
  FLines.Free;
  FRoutineIds.Free;
  FRoutines.Free;
  FModules.Free;
  FScope.Free;
  FStore.Free;
  inherited;
end;

procedure TTimingProfiler.Log(const Text: string);
begin
  if Assigned(FEnv.Log) then
    FEnv.Log('timing: ' + Text);
end;

function TTimingProfiler.Live: Boolean;
begin
  Result := FState in [TCollectionState.Collecting, TCollectionState.Paused];
end;

function TTimingProfiler.IsLive: Boolean;
begin
  Result := Live;
end;

function TTimingProfiler.Target: ITimingPatchTarget;
begin
  Result := nil;
  if not Assigned(FEnv.Engine) then
    Exit;
  var Engine := FEnv.Engine();
  if Engine <> nil then
    Supports(Engine, ITimingPatchTarget, Result);
end;

procedure TTimingProfiler.Fail(const Error: string);
begin
  FError := Error;
  FState := TCollectionState.Failed;
  Log('failed: ' + Error);
  if FStore = nil then
    Exit;
  try
    FStore.SetRunNote(FRunId, Error);
    FStore.EndRun(FRunId, 0, 'Failed', FStops, 0, False);
    FStore.SetSessionState('Failed');
  except
    on E: Exception do
      Log('the store could not record the failure: ' + E.Message);
  end;
  FreeAndNil(FStore);
end;

class function TTimingProfiler.TimeSourceUsable(out Why: string): Boolean;
begin
  Why := '';
  Result := CpuHasInvariantTsc;
  if not Result then
    Why := 'this processor''s time stamp counter is not invariant (CPUID 80000007h, EDX bit 8): it may run at ' +
      'another rate on another core or in another power state, so routine times would not be comparable';
end;

// The runtime of the target's bitness: beside the program that hosts the
// engine (the MCP server, the test runner, a probe), else in the directory
// DELPHI_PROFRT_DIR names, else where ProfilerRuntime\build.bat puts it in a
// checkout of the repository the host was built in.
function TTimingProfiler.RuntimePath(Is64: Boolean): string;
begin
  var Name := RUNTIME_DLL_32;
  var Platform := 'Win32';
  if Is64 then begin
    Name := RUNTIME_DLL_64;
    Platform := 'Win64';
  end;
  var Dir := ExtractFileDir(ParamStr(0));
  Result := TPath.Combine(Dir, Name);
  if FileExists(Result) then
    Exit;
  var FromEnv := GetEnvironmentVariable('DELPHI_PROFRT_DIR');
  if (FromEnv <> '') and FileExists(TPath.Combine(FromEnv, Name)) then
    Exit(TPath.Combine(FromEnv, Name));
  for var Up := 0 to 4 do begin
    var Candidate := TPath.Combine(Dir, 'ProfilerRuntime\' + Platform + '\Debug\' + Name);
    if FileExists(Candidate) then
      Exit(Candidate);
    Dir := ExtractFileDir(Dir);
  end;
end;

function TTimingProfiler.TryLoadRuntime(out Error: string): Boolean;
begin
  Error := '';
  var T := Target;
  if T = nil then begin
    Error := 'the debug engine offers no routine timing (ITimingPatchTarget)';
    Exit(False);
  end;
  var Is64 := T.TimingTargetIs64Bit;
  var Path := RuntimePath(Is64);
  Result := T.LoadTimingRuntime(Path, TTimingArenaDims.ForBitness(Is64), FRuntime, Error);
  if not Result then
    Exit;
  // The collection's own beginning: a clear of whatever an earlier collection
  // in this process left, and the pause it starts in.
  var Header: TTimingArenaHeader;
  FTables := Default(TTimingArenaHeader);
  if T.ReadTimingArena(0, @Header, SizeOf(Header)) then begin
    FTables := Header;
    WriteHeaderField(HEADER_EPOCH, Header.Epoch + 1);
  end;
  WriteHeaderField(HEADER_PAUSED, Ord(FStartPaused));
  QueryPerformanceCounter(FQpc0);
  FTsc0 := ReadTsc;
  FWaiting := '';
  Log(Format('runtime %s loaded in %.1f ms; arena %d KB', [FRuntime.DllPath, FRuntime.LoadMilliseconds,
    FRuntime.ArenaSize div 1024]));
end;

procedure TTimingProfiler.WriteHeaderField(Offset: Integer; Value: Cardinal);
begin
  var T := Target;
  if T <> nil then
    T.WriteTimingArena(UInt64(Offset), @Value, SizeOf(Value));
end;

function TTimingProfiler.Start(AtLaunch: Boolean; out Error: string): Boolean;
begin
  Error := '';
  if FState <> TCollectionState.Idle then begin
    Error := 'the collection was started before';
    Exit(False);
  end;
  if not TimeSourceUsable(Error) then
    Exit(False);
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
  FState := TCollectionState.Collecting;
  if FStartPaused then
    FState := TCollectionState.Paused;
  if AtLaunch then begin
    FWaiting := 'the timing runtime is loaded at the first stop (the entry stop of a launch, the attach stop)';
    Exit(True);
  end;
  if not TryLoadRuntime(Error) then begin
    Error := 'routine timing could not start: ' + Error;
    Fail(Error);
    Exit(False);
  end;
  ConsiderAll;
  Result := True;
end;

procedure TTimingProfiler.ConsiderAll;
begin
  if not Assigned(FEnv.Modules) then
    Exit;
  for var Module in FEnv.Modules() do
    Consider(Module);
end;

function TTimingProfiler.EntryFor(const Name: string; Base: UInt64): TModuleEntry;
begin
  for var Entry in FModules do
    if SameText(Entry.Name, Name) then
      Exit(Entry);
  Result := TModuleEntry.Create;
  Result.Name := LowerCase(Name);
  Result.Base := Base;
  FModules.Add(Result);
end;

procedure TTimingProfiler.Consider(const Module: TSessionModule);
begin
  var Name := LowerCase(Module.Name);
  // The runtime is never timed: an entry site in it would recurse.
  if SameText(Name, LowerCase(RUNTIME_DLL_64)) or SameText(Name, LowerCase(RUNTIME_DLL_32)) then
    Exit;
  var Entry := EntryFor(Name, Module.Base);
  if (Entry.Base = Module.Base) and (Entry.State = TCollectedModuleState.Armed) then
    Exit;
  Entry.Base := Module.Base;
  Entry.IsMain := Module.IsMain;
  Entry.Path := Module.Path;
  var Clock := GetTickCount64;
  try
    if not FScope.ModuleMayHoldScope(Name, Module.IsMain, nil, False) then begin
      Entry.State := TCollectedModuleState.OutOfScope;
      Exit;
    end;
    var Loaded: TSessionModule;
    if not FEnv.FindModule(Name, Module.Base, True, Loaded) then begin
      Entry.State := TCollectedModuleState.NotLoaded;
      Exit;
    end;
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
    var Routines: TArray<TArmedRoutine>;
    if not PlanModule(Module.Base, Module.IsMain, Map, Routines, WhyNot) then begin
      Entry.Note := WhyNot;
      Entry.State := TCollectedModuleState.Waiting;
      Exit;
    end;
    Entry.Routines := Length(Routines);
    if Length(Routines) = 0 then begin
      Entry.State := TCollectedModuleState.OutOfScope;
      Exit;
    end;
    ArmModule(Entry, Loaded, Map, Routines);
  finally
    Entry.Milliseconds := GetTickCount64 - Clock;
  end;
end;

// Whether one of some line records of a code map is in scope.
function AnyInScope(const MapLines: TArray<Integer>; const InScope: TArray<Boolean>): Boolean;
begin
  for var L in MapLines do
    if (L >= 0) and (L <= High(InScope)) and InScope[L] then
      Exit(True);
  Result := False;
end;

// The routines of a module the scope selects, with their plans: a routine of
// the code map one of whose line records is in scope, and on x64 a function
// only .pdata knows (an anonymous-method body) one of whose records is.
function TTimingProfiler.PlanModule(Base: UInt64; IsMain: Boolean; Map: TModuleCodeMap;
  out Routines: TArray<TArmedRoutine>; out WhyNot: string): Boolean;
begin
  Routines := nil;
  WhyNot := '';
  var InScope := FScope.Evaluate(Map, IsMain);
  var Selected: TArray<Integer> := nil;
  for var R := 0 to High(Map.Routines) do begin
    var Routine := Map.Routines[R];
    if Routine.LineCount = 0 then
      Continue;
    for var L := Routine.FirstLine to Routine.FirstLine + Routine.LineCount - 1 do
      if (L <= High(InScope.Lines)) and InScope.Lines[L] then begin
        Selected := Selected + [R];
        Break;
      end;
  end;
  var Options := TTimingSiteOptions.ForBitness(Target.TimingTargetIs64Bit);
  Options.LineSites := FLineLevel;
  var Plans: TArray<TTimingRoutinePlan>;
  var Unmapped: TArray<TTimingRoutinePlan>;
  // Read before the plans: after them the map in hand may be gone.
  var Serial := Map.Serial;
  if not FEnv.Analysis.TimingPlans(Base, Selected, Options, Plans, WhyNot) then
    Exit(False);
  if not FEnv.Analysis.UnmappedTimingPlans(Base, Options, Unmapped, WhyNot) then
    Exit(False);
  // The plans make sure of the whole map, which rebuilds it when better debug
  // information has arrived since: the map in hand is then gone, and the
  // indexes the selection holds are another map's. The module is planned
  // again at a later turn. The rebuilt map can sit at the freed one's address
  // (the memory manager reuses it): compared by reference it passed for the
  // same map, and its first read raised ERangeError, intermittently, in a
  // range-checked build. Compared by serial.
  var Current: TModuleCodeMap;
  var CanBecomeReady: Boolean;
  if (not FEnv.Analysis.TryGetCodeMap(Base, Current, WhyNot, CanBecomeReady)) or (Current.Serial <> Serial) or
     (Length(Plans) <> Length(Selected)) then begin
    WhyNot := 'its code map was rebuilt while its routines were planned';
    Exit(False);
  end;
  for var I := 0 to High(Plans) do begin
    var Item := Default(TArmedRoutine);
    Item.Plan := Plans[I];
    Item.FirstRecord := Map.Lines[Map.Routines[Selected[I]].FirstLine].Rva;
    Routines := Routines + [Item];
  end;
  // The scope marks the records no routine holds apart (OutsideRoutines).
  for var Plan in Unmapped do begin
    if (Length(Plan.MapLines) = 0) or not AnyInScope(Plan.MapLines, InScope.OutsideRoutines) then
      Continue;
    var Item := Default(TArmedRoutine);
    Item.Plan := Plan;
    Item.FirstRecord := Map.Lines[Plan.MapLines[0]].Rva;
    Item.Unmapped := True;
    Routines := Routines + [Item];
  end;
  Result := True;
end;

// The line records the store must know: each timed routine's first, and at
// line level every record that has an event.
function TTimingProfiler.RecordsToRegister(const Routines: TArray<TArmedRoutine>): TArray<Cardinal>;
begin
  Result := nil;
  for var Item in Routines do begin
    if not Item.Plan.Timed then
      Continue;
    Result := Result + [Item.FirstRecord];
    if not FLineLevel then
      Continue;
    if Item.Plan.HasEntryLine then
      Result := Result + [Item.Plan.EntryLineRva];
    if Item.Plan.HasSpanLine then
      Result := Result + [Item.Plan.SpanLineRva];
    for var ExitPlan in Item.Plan.Exits do
      if ExitPlan.HasLine then
        Result := Result + [ExitPlan.LineRva];
    if Item.Plan.HasThunkExitLine then
      Result := Result + [Item.Plan.ThunkExitLineRva];
    for var Line in Item.Plan.Lines do
      Result := Result + [Line.LineRva];
  end;
end;

// The method row of an anonymous-method body: the store names records outside
// every routine after their unit and file only, which would merge every body
// of a file into one routine. Each body gets a row of its own, named after its
// first line.
function TTimingProfiler.AnonymousMethodId(const ModuleName: string; Map: TModuleCodeMap;
  const Item: TArmedRoutine): Int64;
begin
  var Rec := Map.Lines[Item.Plan.MapLines[0]];
  var UnitName := Map.UnitName(Rec.UnitIndex);
  var RoutineName := Format('anonymous method at line %d', [Rec.Line]);
  var FullName := RoutineName;
  if UnitName <> '' then
    FullName := UnitName + '.' + RoutineName;
  Result := FStore.EnsureMethod(ModuleName, UnitName, RoutineName, FullName, Item.Plan.RoutineRva, False);
end;

// The method row and the collection's id of every timed routine; a routine
// keeps its id across loads of its module. A routine whose entry is on a call
// and whose id the runtime's table cannot hold is left untimed: the runtime
// could not tell its stack pointer at entry.
procedure TTimingProfiler.IdentifyRoutines(const ModuleName: string; Map: TModuleCodeMap; Registered: TStoreModule;
  var Routines: TArray<TArmedRoutine>);
begin
  for var I := 0 to High(Routines) do begin
    var Item := Routines[I];
    var Index := Registered.IndexOf(Item.FirstRecord);
    if (not Item.Plan.Timed) or (Index < 0) then
      Continue;
    Item.MethodId := Registered.MethodIdAt(Index);
    if Item.Unmapped then
      Item.MethodId := AnonymousMethodId(ModuleName, Map, Item);
    var Key := ModuleName + '|' + IntToStr(Item.Plan.RoutineRva);
    var Id: Cardinal;
    if not FRoutineIds.TryGetValue(Key, Id) then begin
      var Info: TRoutineInfo;
      Info.MethodId := Item.MethodId;
      Info.Module := ModuleName;
      Info.Rva := Item.Plan.RoutineRva;
      FRoutines.Add(Info);
      FRoutineInfos.Add(Default(TTimingRoutineInfo));
      Id := Cardinal(FRoutines.Count);
      FRoutineIds.Add(Key, Id);
    end;
    if (Item.Plan.Entry.Form = cfRetargetedCall) and (Id >= FTables.RoutineCapacity) then
      Continue;
    Item.Id := Id;
    Routines[I] := Item;
  end;
end;

// The collection's id of a line of a routine: one per (routine, file, line),
// so that the records of one line share it. 0 when the record is not
// registered or the runtime's table is full.
function TTimingProfiler.LineIdOf(Routine: Cardinal; Registered: TStoreModule; Rva: Cardinal;
  MethodId: Int64): Cardinal;
begin
  Result := 0;
  var Index := Registered.IndexOf(Rva);
  if Index < 0 then
    Exit;
  var Key := Format('%d|%d|%d', [Routine, Registered.FileIdAt(Index), Registered.LineAt(Index)]);
  if FLineIds.TryGetValue(Key, Result) then
    Exit;
  if Cardinal(FLines.Count) + 1 >= FTables.LineCapacity then
    Exit(0);
  var Info: TLineInfo;
  Info.MethodId := MethodId;
  Info.FileId := Registered.FileIdAt(Index);
  Info.Line := Registered.LineAt(Index);
  Info.Routine := Routine;
  FLines.Add(Info);
  Result := Cardinal(FLines.Count);
  FLineIds.Add(Key, Result);
end;

// The sites of the timed routines, with what each payload pushes, and each
// routine's entry in the runtime's table (FRoutineInfos).
function TTimingProfiler.RequestsOf(const Routines: TArray<TArmedRoutine>;
  Registered: TStoreModule): TArray<TTimingSiteRequest>;

  procedure Add(Kind: TTimingSiteKind; Form: TCountingForm; Site: Cardinal; Span: Integer; Id: Cardinal);
  begin
    var Request := Default(TTimingSiteRequest);
    Request.Kind := Kind;
    Request.Form := Form;
    Request.SiteRva := Site;
    Request.SpanLength := Span;
    Request.Id := Id;
    Result := Result + [Request];
  end;

  function LineOf(const Item: TArmedRoutine; Rva: Cardinal): Cardinal;
  begin
    Result := LineIdOf(Item.Id, Registered, Rva, Item.MethodId);
  end;

  // What an exit pushes: the routine's id, or at line level the line of its
  // epilogue.
  function ExitIdOf(const Item: TArmedRoutine; const ExitPlan: TTimingSitePlan): Cardinal;
  begin
    Result := Item.Id;
    if not (FLineLevel and ExitPlan.HasLine) then
      Exit;
    Inc(FLinesAtExit);
    var Line := LineOf(Item, ExitPlan.LineRva);
    if Line <> 0 then
      Result := TIMING_EXIT_LINE or Line;
  end;

begin
  Result := nil;
  for var Item in Routines do begin
    if Item.Id = 0 then
      Continue;
    var Plan := Item.Plan;
    var Info := Default(TTimingRoutineInfo);
    var EntryId := Item.Id;
    if Plan.Entry.Form = cfRetargetedCall then begin
      EntryId := EntryId or TIMING_ID_ENTRY_ADJUSTED;
      Info.EntryAdjust := Plan.Entry.EntryAdjust;
    end;
    if Plan.ReplaceReturnAddress then
      EntryId := EntryId or TIMING_ID_REPLACE_RETURN;
    if FLineLevel and Plan.HasEntryLine then begin
      Info.EntryLine := LineOf(Item, Plan.EntryLineRva);
      Inc(FLinesAtEntry);
    end;
    if FLineLevel and Plan.HasSpanLine then begin
      Info.SpanLine := LineOf(Item, Plan.SpanLineRva);
      Inc(FLinesAtEntry);
    end;
    // x86, the return address replaced: the line the thunk passes.
    if FLineLevel and Plan.HasThunkExitLine then begin
      Info.ExitLine := LineOf(Item, Plan.ThunkExitLineRva);
      Inc(FLinesAtExit);
    end;
    FRoutineInfos[Integer(Item.Id)] := Info;
    Add(tskEntry, Plan.Entry.Form, Plan.Entry.SiteRva, Plan.Entry.SpanLength, EntryId);
    // A routine whose return address is replaced has no exit site: the thunk
    // closes its frame.
    if not Plan.ReplaceReturnAddress then
      for var ExitPlan in Plan.Exits do
        Add(tskExit, ExitPlan.Form, ExitPlan.SiteRva, ExitPlan.SpanLength, ExitIdOf(Item, ExitPlan));
    if not FLineLevel then
      Continue;
    Inc(FLinesWithoutSite, Plan.LinesWithoutSite);
    for var LinePlan in Plan.Lines do begin
      var Line := LineOf(Item, LinePlan.LineRva);
      if Line = 0 then begin
        Inc(FLinesWithoutSite);
        Continue;
      end;
      if LinePlan.Form = cfRetargetedCall then
        Line := Line or TIMING_LINE_RETARGETED;
      Add(tskLine, LinePlan.Form, LinePlan.SiteRva, LinePlan.SpanLength, Line);
      Inc(FLinesWithSite);
    end;
  end;
end;

// The runtime's tables for what this module added, written before any of its
// sites: the entries of its routines (each routine's entry lines and entry
// adjustment), and the routine of each line id given since FirstNewLine.
procedure TTimingProfiler.WriteTables(const Routines: TArray<TArmedRoutine>; FirstNewLine: Cardinal);
begin
  var T := Target;
  if T = nil then
    Exit;
  var FirstId: Cardinal := High(Cardinal);
  var LastId: Cardinal := 0;
  for var Item in Routines do
    if Item.Id <> 0 then begin
      FirstId := Min(FirstId, Item.Id);
      LastId := Max(LastId, Item.Id);
    end;
  if FTables.RoutineCapacity > 0 then
    LastId := Min(LastId, FTables.RoutineCapacity - 1);
  if (FTables.RoutineInfoOffset <> 0) and (FTables.RoutineCapacity > 0) and (FirstId <= LastId) then begin
    var Infos := Copy(FRoutineInfos.ToArray, Integer(FirstId), Integer(LastId - FirstId + 1));
    T.WriteTimingArena(UInt64(FTables.RoutineInfoOffset) + UInt64(FirstId) * SizeOf(TTimingRoutineInfo),
      @Infos[0], NativeUInt(Length(Infos)) * SizeOf(TTimingRoutineInfo));
  end;
  var LastLine := Cardinal(FLines.Count);
  if (FTables.LineRoutinesOffset = 0) or (FirstNewLine > LastLine) then
    Exit;
  var Owners: TArray<Cardinal>;
  SetLength(Owners, LastLine - FirstNewLine + 1);
  for var Line := FirstNewLine to LastLine do
    Owners[Line - FirstNewLine] := FLines[Integer(Line) - 1].Routine;
  T.WriteTimingArena(UInt64(FTables.LineRoutinesOffset) + UInt64(FirstNewLine) * SizeOf(Cardinal), @Owners[0],
    NativeUInt(Length(Owners)) * SizeOf(Cardinal));
end;

// Registers the routines in the store, gives them their ids, writes the
// runtime's tables, then installs the sites.
procedure TTimingProfiler.ArmModule(Entry: TModuleEntry; const Loaded: TSessionModule; Map: TModuleCodeMap;
  var Routines: TArray<TArmedRoutine>);
begin
  var Identity := TStoreModuleIdentity.FromFile(Loaded.Path, string.Join('+', Loaded.Formats));
  var Registered := FStore.RegisterSampledModule(FRunId, Identity, Map, RecordsToRegister(Routines));
  var Request := Default(TTimingArmRequest);
  var FirstNewLine := Cardinal(FLines.Count) + 1;
  try
    IdentifyRoutines(Entry.Name, Map, Registered, Routines);
    Request.Sites := RequestsOf(Routines, Registered);
  finally
    Registered.Free;
  end;
  WriteTables(Routines, FirstNewLine);
  Request.ModuleBase := Entry.Base;
  Request.ResultKey := Entry.Name;
  Request.AcceptBytesLeftBehindIfTheDebuggerDies := FAccept;
  var Told := 0;
  for var Item in Routines do begin
    if Item.Id = 0 then begin
      Inc(FNotTimed);
      // The first few, for the log: why a routine in scope is not timed.
      if Told < 20 then
        Log(Format('%s: routine at rva $%x not timed: %s', [Entry.Name, Item.Plan.RoutineRva,
          TimingSiteReasonText(Item.Plan.Reason)]));
      Inc(Told);
      Continue;
    end;
    Inc(Entry.Timed);
    if Item.Plan.ReplaceReturnAddress then
      Inc(FReplaced);
    if Item.Unmapped then
      Inc(FAnonymous);
  end;
  var Outcome: TCountingArmOutcome;
  var Refusal: string;
  if not Target.ArmTimingSites(Request, Outcome, Refusal) then begin
    Entry.State := TCollectedModuleState.Refused;
    Entry.Note := Refusal;
    Exit;
  end;
  Inc(FRefused, Outcome.RefusedTotal);
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Inc(FForms[Form], Outcome.Installed[Form]);
  Entry.State := TCollectedModuleState.Armed;
  Log(Format('%s: %d routine(s) in scope, %d timed, %d site(s) installed, %d refused', [Entry.Name, Entry.Routines,
    Entry.Timed, Outcome.InstalledTotal, Outcome.RefusedTotal]));
end;

procedure TTimingProfiler.ModuleLoaded(const ModuleName: string; Base: UInt64);
begin
  if (not Live) or (not FRuntime.Loaded) then
    Exit;
  try
    var Module: TSessionModule;
    if FEnv.FindModule(ModuleName, Base, False, Module) then
      Consider(Module);
  except
    on E: Exception do
      Log(Format('considering %s raised %s: %s', [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TTimingProfiler.ModuleUnloaded(const ModuleName: string; Base: UInt64);
begin
  for var Entry in FModules do
    if SameText(Entry.Name, ModuleName) and (Entry.Base = Base) then begin
      Entry.State := TCollectedModuleState.NotLoaded;
      Entry.Base := 0;
    end;
end;

procedure TTimingProfiler.Tick;
begin
  if (not Live) or (not FRuntime.Loaded) then
    Exit;
  // A module whose debug information was still indexing.
  for var Entry in FModules do
    if Entry.State = TCollectedModuleState.Waiting then begin
      var Module: TSessionModule;
      if FEnv.FindModule(Entry.Name, Entry.Base, False, Module) then
        Consider(Module);
    end;
end;

procedure TTimingProfiler.StopReported;
begin
  if not Live then
    Exit;
  Inc(FStops);
  if FRuntime.Loaded then
    Exit;
  var Error: string;
  if not TryLoadRuntime(Error) then begin
    Fail('the timing runtime could not be loaded at the first stop: ' + Error);
    Exit;
  end;
  ConsiderAll;
end;

function TTimingProfiler.ReadArena(out Copy: TArenaCopy): Boolean;
begin
  Copy := Default(TArenaCopy);
  var T := Target;
  if (T = nil) or not FRuntime.Loaded then
    Exit(False);
  if not T.ReadTimingArena(0, @Copy.Header, SizeOf(Copy.Header)) then
    Exit(False);
  var H := Copy.Header;
  var ThreadCount := Min(H.ThreadCount, H.MaxThreads);
  SetLength(Copy.Threads, ThreadCount);
  if (ThreadCount > 0) and
     not T.ReadTimingArena(H.ThreadsOffset, @Copy.Threads[0], NativeUInt(ThreadCount) * SizeOf(TTimingThread)) then
    Exit(False);
  var NodeCount := Min(H.NodeCount, H.NodeCapacity);
  SetLength(Copy.Nodes, NodeCount);
  var Done: NativeUInt := 0;
  var Total := NativeUInt(NodeCount) * SizeOf(TTimingNode);
  while Done < Total do begin
    var Size := Min(Total - Done, NativeUInt(ARENA_READ_CHUNK));
    if not T.ReadTimingArena(UInt64(H.NodesOffset) + Done, PByte(@Copy.Nodes[0]) + Done, Size) then
      Exit(False);
    Inc(Done, Size);
  end;
  Result := True;
end;

// Ticks per nanosecond: over the collection when it has run long enough for
// the two clocks' readings to agree to a few parts in a million, else over a
// short spin now.
function TTimingProfiler.MeasureFrequency: Double;
begin
  var Qpc1, Freq: Int64;
  QueryPerformanceFrequency(Freq);
  QueryPerformanceCounter(Qpc1);
  var Tsc1 := ReadTsc;
  var Seconds := (Qpc1 - FQpc0) / Freq;
  if (FQpc0 <> 0) and (Seconds > 0.2) then
    Exit((Tsc1 - FTsc0) / (Seconds * 1e9));
  var QpcA, QpcB: Int64;
  QueryPerformanceCounter(QpcA);
  var TscA := ReadTsc;
  repeat
    QueryPerformanceCounter(QpcB);
  until (QpcB - QpcA) / Freq >= 0.02;
  var TscB := ReadTsc;
  Result := (TscB - TscA) / ((QpcB - QpcA) / Freq * 1e9);
end;

function TTimingProfiler.WriteResults(const Kind, Note: string): UInt64;
type
  TAgg = record
    Calls, Total, Self_, ExceptionLeaves: UInt64;
    MinT, MaxT: UInt64;
  end;
  // Three Int64: no padding, so the dictionary's default comparer, which
  // compares the record's bytes, sees only the fields.
  TLineKey = record
    FileId, Line, MethodId: Int64;
  end;
var
  Copy: TArenaCopy;
  Epoch: Cardinal;
  PerNs: Double;
  LineStats: TDictionary<TLineKey, TAgg>;

  // A node a clear left behind counts nothing.
  function Current(const N: TTimingNode): Boolean;
  begin
    Result := N.Epoch = Epoch;
  end;

  function Ns(Ticks: UInt64): Int64;
  begin
    Result := Round(Ticks / PerNs);
  end;

  function IsLineNode(const N: TTimingNode): Boolean;
  begin
    Result := (N.Routine <> TIMING_ROOT_ROUTINE) and (N.Routine and TIMING_LINE_NODE <> 0);
  end;

  // A line node of a thread, added to its line: every thread together, and
  // the records of a line in two routines' ids kept apart by routine.
  procedure AddLine(const N: TTimingNode);
  begin
    var Line := N.Routine and TIMING_LINE_ID_MASK;
    if (not Current(N)) or (Line = 0) or (Line > Cardinal(FLines.Count)) then
      Exit;
    var Info := FLines[Integer(Line) - 1];
    var Key: TLineKey;
    Key.FileId := Info.FileId;
    Key.Line := Info.Line;
    Key.MethodId := Info.MethodId;
    var Agg: TAgg;
    if not LineStats.TryGetValue(Key, Agg) then
      Agg := Default(TAgg);
    Inc(Agg.Calls, N.Calls);
    Inc(Agg.Self_, N.Self_);
    Inc(Agg.Total, N.Total);
    LineStats.AddOrSetValue(Key, Agg);
    Inc(FLinePasses, N.Calls);
  end;

begin
  Result := 0;
  if FStore = nil then
    Exit;
  if ReadArena(Copy) then begin
    FLast := Copy;
    FHasLast := True;
  end else if FHasLast then
    Copy := FLast
  else
    Exit;
  FTicksPerNs := MeasureFrequency;
  PerNs := FTicksPerNs;
  if PerNs <= 0 then
    PerNs := 1;
  Epoch := Copy.Header.Epoch;
  var Count := Length(Copy.Nodes);
  var Stats := TDictionary<Int64, TAgg>.Create;
  var Tree := TList<TStoreTimingTreeNode>.Create;
  LineStats := TDictionary<TLineKey, TAgg>.Create;
  FLinePasses := 0;
  try
    // Roots add up their children; a node a clear left behind counts nothing.
    var RootTotal: TArray<UInt64>;
    SetLength(RootTotal, Count);
    for var I := 1 to Count - 1 do begin
      var N := Copy.Nodes[I];
      if (N.Routine = TIMING_ROOT_ROUTINE) or IsLineNode(N) or not Current(N) then
        Continue;
      if (N.Parent > 0) and (N.Parent < Cardinal(Count)) and
         (Copy.Nodes[N.Parent].Routine = TIMING_ROOT_ROUTINE) then
        RootTotal[N.Parent] := RootTotal[N.Parent] + N.Total;
    end;
    for var I := 1 to Count - 1 do begin
      var N := Copy.Nodes[I];
      var Row := Default(TStoreTimingTreeNode);
      Row.Id := I;
      Row.ThreadId := Int64(N.Thread) + 1;
      Row.Depth := Integer(N.Depth);
      if N.Routine = TIMING_ROOT_ROUTINE then begin
        Row.MethodId := -1;
        Row.TotalNs := Ns(RootTotal[I]);
        Tree.Add(Row);
        Continue;
      end;
      if IsLineNode(N) then begin
        AddLine(N);
        Continue;
      end;
      if (N.Routine = 0) or (N.Routine > Cardinal(FRoutines.Count)) then
        Continue;
      Row.ParentId := N.Parent;
      Row.MethodId := FRoutines[Integer(N.Routine) - 1].MethodId;
      if Current(N) then begin
        Row.Calls := Int64(N.Calls);
        Row.TotalNs := Ns(N.Total);
        Row.SelfNs := Ns(N.Self_);
      end;
      Tree.Add(Row);
      if (not Current(N)) or (N.Calls = 0) then
        Continue;
      Inc(Result, N.Calls);
      // A routine's total counts each of its activations once: the time of a
      // node under another node of the same routine (recursion) is in that
      // node's already.
      var Outermost := True;
      var Up := N.Parent;
      var Guard := 0;
      while (Up > 0) and (Up < Cardinal(Count)) and (Guard < 4096) do begin
        if Copy.Nodes[Up].Routine = N.Routine then begin
          Outermost := False;
          Break;
        end;
        Up := Copy.Nodes[Up].Parent;
        Inc(Guard);
      end;
      var Agg: TAgg;
      if not Stats.TryGetValue(Row.MethodId, Agg) then begin
        Agg := Default(TAgg);
        Agg.MinT := High(UInt64);
      end;
      Inc(Agg.Calls, N.Calls);
      Inc(Agg.Self_, N.Self_);
      Inc(Agg.ExceptionLeaves, N.ExceptionLeaves);
      if Outermost then
        Inc(Agg.Total, N.Total);
      if N.MinT < Agg.MinT then
        Agg.MinT := N.MinT;
      if N.MaxT > Agg.MaxT then
        Agg.MaxT := N.MaxT;
      Stats.AddOrSetValue(Row.MethodId, Agg);
    end;
    var Results := Default(TStoreTimingResult);
    for var I := 0 to High(Copy.Threads) do begin
      var Thread := Copy.Threads[I];
      var Row := Default(TStoreThreadRow);
      Row.Id := I + 1;
      Row.OsTid := Thread.Tid;
      Row.Samples := Int64(Thread.Enters);
      Results.Threads := Results.Threads + [Row];
    end;
    for var Pair in Stats do begin
      var Row: TStoreTimingStat;
      Row.MethodId := Pair.Key;
      Row.Calls := Int64(Pair.Value.Calls);
      Row.TotalNs := Ns(Pair.Value.Total);
      Row.SelfNs := Ns(Pair.Value.Self_);
      Row.MinNs := Ns(Pair.Value.MinT);
      Row.MaxNs := Ns(Pair.Value.MaxT);
      Row.ExceptionLeaves := Int64(Pair.Value.ExceptionLeaves);
      Results.Stats := Results.Stats + [Row];
    end;
    Results.Tree := Tree.ToArray;
    for var Pair in LineStats do begin
      var Row: TStoreLineStat;
      Row.SourceFileId := Pair.Key.FileId;
      Row.Line := Integer(Pair.Key.Line);
      Row.MethodId := Pair.Key.MethodId;
      Row.Hits := Int64(Pair.Value.Calls);
      Row.SelfNs := Ns(Pair.Value.Self_);
      Row.TotalNs := Ns(Pair.Value.Total);
      Results.Lines := Results.Lines + [Row];
    end;
    var Qpc, Freq: Int64;
    QueryPerformanceCounter(Qpc);
    QueryPerformanceFrequency(Freq);
    if FQpc0 <> 0 then
      Results.DurationMs := (Qpc - FQpc0) * 1000.0 / Freq;
    FStore.WriteTimingResult(Results);
    var H := Copy.Header;
    var SegmentNote := Format('%.3f ticks per ns; threads %d, nodes %d of %d; dropped: no thread %d, no node %d, ' +
      'too deep %d, re-entries %d, exits without a frame %d, lost returns %d', [PerNs, H.ThreadCount, H.NodeCount,
      H.NodeCapacity, H.DroppedNoThread, H.DroppedNoNode, H.DroppedDepth, H.Reentries, H.UnmatchedLeaves,
      H.LostReturns], TFormatSettings.Invariant);
    if FLineLevel then
      SegmentNote := SegmentNote + Format('; level line: %d line pass(es), %d without their frame', [FLinePasses,
        H.LinesOutsideFrame], TFormatSettings.Invariant);
    if Note <> '' then
      SegmentNote := Note + '; ' + SegmentNote;
    FStore.AddSegment(Kind, Int64(Result), SegmentNote);
    FLastEvents := Result;
  finally
    LineStats.Free;
    Tree.Free;
    Stats.Free;
  end;
end;

function TTimingProfiler.Snapshot(Requested: Boolean): Int64;
begin
  Result := 0;
  if (not Live) or (FStore = nil) or not FRuntime.Loaded then
    Exit;
  try
    Result := Int64(WriteResults('snapshot', ''));
  except
    on E: Exception do
      Log(Format('the snapshot raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

function TTimingProfiler.Pause(out Error: string): Boolean;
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
  WriteHeaderField(HEADER_PAUSED, 1);
  FState := TCollectionState.Paused;
  Snapshot;
  Result := True;
end;

function TTimingProfiler.Resume(out Error: string): Boolean;
begin
  Error := '';
  if FState <> TCollectionState.Paused then begin
    Error := 'The collection is not paused.';
    if FState <> TCollectionState.Collecting then
      Error := 'No collection is running.';
    Exit(False);
  end;
  WriteHeaderField(HEADER_PAUSED, 0);
  FState := TCollectionState.Collecting;
  Result := True;
end;

function TTimingProfiler.Clear(out Error: string): Boolean;
begin
  Error := '';
  if (not Live) or (FStore = nil) then begin
    Error := 'No collection is running.';
    Exit(False);
  end;
  var Copy: TArenaCopy;
  if FRuntime.Loaded and ReadArena(Copy) then
    WriteHeaderField(HEADER_EPOCH, Copy.Header.Epoch + 1);
  try
    WriteResults('clear', 'what was recorded so far forgotten');
    Result := True;
  except
    on E: Exception do begin
      Error := 'the results could not be cleared: ' + E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

procedure TTimingProfiler.EngineGoing;
begin
  if (not Live) or not FRuntime.Loaded then
    Exit;
  var Copy: TArenaCopy;
  if ReadArena(Copy) then begin
    FLast := Copy;
    FHasLast := True;
  end;
end;

procedure TTimingProfiler.Finish(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
begin
  if not Live then
    Exit;
  FEndedBy := How;
  FHasExitCode := How = TCollectionEnd.ProcessExited;
  FExitCode := ExitCode;
  if How = TCollectionEnd.LaunchFailed then begin
    Fail('the program could not be started: ' + Detail);
    Exit;
  end;
  FState := TCollectionState.Finalizing;
  try
    // The program goes on: the sites go first, then the last read.
    if How in [TCollectionEnd.Stopped, TCollectionEnd.DurationElapsed] then begin
      var T := Target;
      if T <> nil then
        T.DisarmTimingSites(0);
    end;
    var Calls: UInt64 := 0;
    if FRuntime.Loaded or FHasLast then
      Calls := WriteResults('final', TCoverageCollector.EndText(How));
    FStore.SetRunNote(FRunId, TCoverageCollector.EndText(How));
    FStore.EndRun(FRunId, ExitCode, 'Ready', FStops, 0, FHasExitCode);
    FStore.SetSessionState('Ready');
    FState := TCollectionState.Ready;
    Log(Format('ended (%s): %d call(s) recorded', [TCoverageCollector.EndText(How), Calls]));
  except
    on E: Exception do begin
      Fail('the results could not be written: ' + E.ClassName + ': ' + E.Message);
      Exit;
    end;
  end;
  FreeAndNil(FStore);
end;

function TTimingProfiler.Status: TCollectionStatus;
begin
  Result := Default(TCollectionStatus);
  Result.State := FState;
  Result.EndedBy := FEndedBy;
  Result.Error := FError;
  case FScope.Basis of
    TProfileScopeBasis.Patterns:
      Result.ScopeBasis := 'the include list';
    TProfileScopeBasis.ReferenceFiles:
      Result.ScopeBasis := 'the source files of the reference';
    TProfileScopeBasis.SourceRoot:
      Result.ScopeBasis := 'routines in source files under ' + FScope.SourceRoot;
  else
    Result.ScopeBasis := 'the main module (no source root was given)';
  end;
  Result.Stops := FStops;
  Result.RunId := FRunId;
  Result.HasExitCode := FHasExitCode;
  Result.ExitCode := FExitCode;
  for var Entry in FModules do begin
    var Row := Default(TCollectedModule);
    Row.Name := Entry.Name;
    Row.Path := Entry.Path;
    Row.IsMain := Entry.IsMain;
    Row.State := Entry.State;
    Row.Note := Entry.Note;
    Row.RecordsInScope := Entry.Routines;
    Row.Probes := Entry.Timed;
    Row.Milliseconds := Entry.Milliseconds;
    Result.Modules := Result.Modules + [Row];
    Inc(Result.Probes, Entry.Timed);
    if Entry.State = TCollectedModuleState.Waiting then
      Inc(Result.Pending);
  end;
end;

function TTimingProfiler.TimingStatus: TTimingStatus;
begin
  Result := Default(TTimingStatus);
  Result.Waiting := FWaiting;
  Result.RuntimeLoaded := FRuntime.Loaded;
  Result.RuntimePath := FRuntime.DllPath;
  Result.ArenaBytes := FRuntime.ArenaSize;
  Result.LoadMs := FRuntime.LoadMilliseconds;
  Result.RuntimeBase := FRuntime.ModuleBase;
  Result.TicksRoutine := FRuntime.TicksRoutine;
  Result.ReturnThunk := FRuntime.ReturnThunk;
  Result.ReturnReplaced := FReplaced;
  Result.RoutinesNotTimed := FNotTimed;
  Result.SitesRefused := FRefused;
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Result.Forms[Form] := FForms[Form];
  for var Entry in FModules do
    Inc(Result.RoutinesTimed, Entry.Timed);
  Result.TicksPerUs := FTicksPerNs * 1000;
  Result.LineLevel := FLineLevel;
  Result.Level := 'routine';
  if FLineLevel then
    Result.Level := 'line';
  Result.LinesWithSite := FLinesWithSite;
  Result.LinesAtEntry := FLinesAtEntry;
  Result.LinesAtExit := FLinesAtExit;
  Result.LinesWithoutSite := FLinesWithoutSite;
  Result.LinePasses := FLinePasses;
  Result.AnonymousTimed := FAnonymous;
  var Copy := FLast;
  if Live and FRuntime.Loaded and ReadArena(Copy) then
    FLast := Copy;
  var H := Copy.Header;
  Result.LinesOutsideFrame := H.LinesOutsideFrame;
  Result.Threads := Length(Copy.Threads);
  Result.Nodes := H.NodeCount;
  Result.NodeCapacity := H.NodeCapacity;
  Result.DroppedNoThread := H.DroppedNoThread;
  Result.DroppedNoNode := H.DroppedNoNode;
  Result.DroppedDepth := H.DroppedDepth;
  Result.Reentries := H.Reentries;
  Result.UnmatchedLeaves := H.UnmatchedLeaves;
  Result.LostReturns := H.LostReturns;
  for var Thread in Copy.Threads do begin
    Inc(Result.Enters, Thread.Enters);
    Inc(Result.Leaves, Thread.Leaves);
    Inc(Result.ExceptionLeaves, Thread.ExceptionLeaves);
  end;
end;

end.
