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
  end;

  /// <summary>One timing collection.</summary>
  TTimingProfiler = class
  private type
    TRoutineInfo = record
      MethodId: Int64;
      Module: string;
      Rva: Cardinal;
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
    procedure Log(const Text: string);
    function  Live: Boolean;
    function  Target: ITimingPatchTarget;
    procedure Fail(const Error: string);
    function  RuntimePath(Is64: Boolean): string;
    function  TryLoadRuntime(out Error: string): Boolean;
    procedure ConsiderAll;
    procedure Consider(const Module: TSessionModule);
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
    constructor Create(const Environment: TCollectorEnvironment; Scope: TProfileScope; Store: TProfileStore;
      const Run: TStoreRunInfo; AcceptBytesLeftBehind, StartPaused: Boolean);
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
  System.IOUtils, System.Math, Winapi.Windows, Disassembler;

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
  Store: TProfileStore; const Run: TStoreRunInfo; AcceptBytesLeftBehind, StartPaused: Boolean);
begin
  inherited Create;
  FEnv := Environment;
  FScope := Scope;
  FStore := Store;
  FRun := Run;
  FAccept := AcceptBytesLeftBehind;
  FStartPaused := StartPaused;
  FModules := TObjectList<TModuleEntry>.Create(True);
  FRoutines := TList<TRoutineInfo>.Create;
  FRoutineIds := TDictionary<string, Cardinal>.Create;
end;

destructor TTimingProfiler.Destroy;
begin
  if Live then
    Finish(TCollectionEnd.SessionEnded);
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
  if T.ReadTimingArena(0, @Header, SizeOf(Header)) then
    WriteHeaderField(HEADER_EPOCH, Header.Epoch + 1);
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
    var InScope := FScope.Evaluate(Map, Module.IsMain);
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
    Entry.Routines := Length(Selected);
    if Length(Selected) = 0 then begin
      Entry.State := TCollectedModuleState.OutOfScope;
      Exit;
    end;
    var T := Target;
    var Plans: TArray<TTimingRoutinePlan>;
    var Options := TTimingSiteOptions.ForBitness(T.TimingTargetIs64Bit);
    if not FEnv.Analysis.TimingPlans(Module.Base, Selected, Options, Plans, WhyNot) then begin
      Entry.Note := WhyNot;
      Entry.State := TCollectedModuleState.Waiting;
      Exit;
    end;
    // The routines in the store: each through its first line record, as a
    // sampled frame is registered.
    var Firsts: TArray<Cardinal> := nil;
    for var I := 0 to High(Plans) do
      if Plans[I].Timed then
        Firsts := Firsts + [Map.Lines[Map.Routines[Selected[I]].FirstLine].Rva];
    var Identity := TStoreModuleIdentity.FromFile(Loaded.Path, string.Join('+', Loaded.Formats));
    var Registered := FStore.RegisterSampledModule(FRunId, Identity, Map, Firsts);
    var Request := Default(TTimingArmRequest);
    try
      Request.ModuleBase := Module.Base;
      Request.ResultKey := Name;
      Request.AcceptBytesLeftBehindIfTheDebuggerDies := FAccept;
      for var I := 0 to High(Plans) do begin
        var Plan := Plans[I];
        if not Plan.Timed then begin
          Inc(FNotTimed);
          Continue;
        end;
        var First := Map.Lines[Map.Routines[Selected[I]].FirstLine].Rva;
        var Index := Registered.IndexOf(First);
        if Index < 0 then begin
          Inc(FNotTimed);
          Continue;
        end;
        var Key := Name + '|' + IntToStr(Plan.RoutineRva);
        var Id: Cardinal;
        if not FRoutineIds.TryGetValue(Key, Id) then begin
          var Info: TRoutineInfo;
          Info.MethodId := Registered.MethodIdAt(Index);
          Info.Module := Name;
          Info.Rva := Plan.RoutineRva;
          FRoutines.Add(Info);
          Id := Cardinal(FRoutines.Count);
          FRoutineIds.Add(Key, Id);
        end;
        var Site := Default(TTimingSiteRequest);
        Site.Kind := tskEntry;
        Site.Form := Plan.Entry.Form;
        Site.SiteRva := Plan.Entry.SiteRva;
        Site.SpanLength := Plan.Entry.SpanLength;
        Site.Id := Id;
        if Plan.ReplaceReturnAddress then begin
          Site.Id := Id or TIMING_ID_REPLACE_RETURN;
          Inc(FReplaced);
        end;
        Request.Sites := Request.Sites + [Site];
        Inc(Entry.Timed);
        if Plan.ReplaceReturnAddress then
          Continue;
        for var ExitPlan in Plan.Exits do begin
          Site := Default(TTimingSiteRequest);
          Site.Kind := tskExit;
          Site.Form := ExitPlan.Form;
          Site.SiteRva := ExitPlan.SiteRva;
          Site.SpanLength := ExitPlan.SpanLength;
          Site.Id := Id;
          Request.Sites := Request.Sites + [Site];
        end;
      end;
    finally
      Registered.Free;
    end;
    var Outcome: TCountingArmOutcome;
    var Refusal: string;
    if not T.ArmTimingSites(Request, Outcome, Refusal) then begin
      Entry.State := TCollectedModuleState.Refused;
      Entry.Note := Refusal;
      Exit;
    end;
    Inc(FRefused, Outcome.RefusedTotal);
    for var Form := Low(TCountingForm) to High(TCountingForm) do
      Inc(FForms[Form], Outcome.Installed[Form]);
    Entry.State := TCollectedModuleState.Armed;
    Log(Format('%s: %d routine(s) in scope, %d timed, %d site(s) installed, %d refused', [Name, Entry.Routines,
      Entry.Timed, Outcome.InstalledTotal, Outcome.RefusedTotal]));
  finally
    Entry.Milliseconds := GetTickCount64 - Clock;
  end;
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
var
  Copy: TArenaCopy;
  Epoch: Cardinal;
  PerNs: Double;

  // A node a clear left behind counts nothing.
  function Current(const N: TTimingNode): Boolean;
  begin
    Result := N.Epoch = Epoch;
  end;

  function Ns(Ticks: UInt64): Int64;
  begin
    Result := Round(Ticks / PerNs);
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
  try
    // Roots add up their children; a node a clear left behind counts nothing.
    var RootTotal: TArray<UInt64>;
    SetLength(RootTotal, Count);
    for var I := 1 to Count - 1 do begin
      var N := Copy.Nodes[I];
      if (N.Routine = TIMING_ROOT_ROUTINE) or not Current(N) then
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
    if Note <> '' then
      SegmentNote := Note + '; ' + SegmentNote;
    FStore.AddSegment(Kind, Int64(Result), SegmentNote);
    FLastEvents := Result;
  finally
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
  Result.ReturnReplaced := FReplaced;
  Result.RoutinesNotTimed := FNotTimed;
  Result.SitesRefused := FRefused;
  for var Form := Low(TCountingForm) to High(TCountingForm) do
    Result.Forms[Form] := FForms[Form];
  for var Entry in FModules do
    Inc(Result.RoutinesTimed, Entry.Timed);
  Result.TicksPerUs := FTicksPerNs * 1000;
  var Copy := FLast;
  if Live and FRuntime.Loaded and ReadArena(Copy) then
    FLast := Copy;
  var H := Copy.Header;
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
