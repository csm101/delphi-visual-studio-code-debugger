unit SamplingProfiler;

// One sampling collection of one debug session (docs/PROFILER_COVERAGE_PLAN.md,
// "Sampling" and increment 13; mechanism in docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Sampling profiler").
//
// A thread of its own -- never the thread that pumps the debug events, where a
// slow tool handler would open gaps in the samples -- wakes at a fixed interval
// and looks at every thread of the program:
//
//   * its cycle counter (QueryThreadCycleTime): a thread whose counter moved
//     by less than SAMPLING_CYCLE_THRESHOLD_US worth since its previous tick
//     did not run in between. It is NOT suspended: the sample is counted on
//     the stack captured last time (a wall sample, not a CPU sample). The
//     threshold exists because suspending and resuming a thread costs it a
//     few microseconds of its own counter;
//   * otherwise it is suspended, its registers read, its stack copied with one
//     read and the thread resumed (TStackSampler, SampleWalk.pas); the copy is
//     walked into raw return addresses after the resume, and the path is added
//     to a raw call tree keyed by (module mapping, RVA). Naming is not part of
//     a sample.
//
// No sample is taken while the engine makes the program stand still -- a
// reported stop, a step in flight, a call the debugger makes into the
// program, threads held while one runs a breakpoint's instruction: the engine
// says so through ISamplingListener (SamplingSupport.pas), and going busy
// waits for a capture in flight. The modules come from the session's module
// events, the threads from the engine's (ISamplingListener.ThreadStarted /
// ThreadEnded, with a handle of the sampler's own); the code a walk reads is
// the program's (ISamplingSupport.ReadProgramBytesAnyThread).
//
// On the pump thread, at a snapshot (every query) and at the end, the raw tree
// is named -- each distinct (mapping, RVA) once, through the module's code map
// (routine, source file and line, registered in the store like coverage's
// routines), else its export table, else as the module -- and aggregated into
// the shared tables (method, thread, sample_stat, sample_tree, sample_edge)
// and the native sample_line. Frames of a module that unloads are named just
// before it goes (ModuleUnloading).
//
// What a number means: a sample is one thread at one tick. "Wall" counts every
// sample; "cpu" only those of a thread that ran since its previous tick and
// whose leaf frame is not a wait frame (a kernel wait or message-wait stub).
// Exclusive: the routine is the leaf; inclusive: it is anywhere on the stack,
// counted once per sample.
//
// The unit knows neither the session class nor a front end; nothing here
// speaks JSON. Every public method runs on the pump thread.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}
{$SCOPEDENUMS ON}

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections, Winapi.Windows,
  DebugSessionTypes, CodeMap, ProfileStore, SampleWalk, SamplingSupport, CoverageCollector;

const
  /// <summary>Interval between ticks when the collection names none.</summary>
  SAMPLING_DEFAULT_INTERVAL_MS = 1;
  /// <summary>The longest interval a collection may ask for.</summary>
  SAMPLING_MAX_INTERVAL_MS = 1000;
  /// <summary>A thread whose cycle counter moved by less than this much time
  /// (at the processor's nominal rate) since its previous tick did not run.
  /// Measured (DevTools\SamplingCost -cycles): a suspend and resume costs a
  /// blocked thread 2 to 9 us of its own counter, a thread that runs for a
  /// tick of 1 ms gains at least 0.4 ms.</summary>
  SAMPLING_CYCLE_THRESHOLD_US = 50;
  /// <summary>Frames a sample keeps at most.</summary>
  SAMPLING_MAX_FRAMES = 128;
  /// <summary>The routine every frame in code of no module is counted under.</summary>
  SAMPLING_UNKNOWN_CODE = '(code in no module)';
  /// <summary>The routine a frame of a module without names is counted under.</summary>
  SAMPLING_NO_SYMBOLS = '(no symbols)';

type
  /// <summary>A sampling collection's own counters, for reports.</summary>
  TSamplingStatus = record
    /// <summary>The interval asked for, in milliseconds.</summary>
    IntervalMs: Integer;
    /// <summary>How the interval is timed: a high-resolution waitable timer,
    /// or a waitable timer with the system timer resolution raised.</summary>
    TimerKind: string;
    /// <summary>Ticks taken.</summary>
    Ticks: Int64;
    /// <summary>Ticks not taken: the engine made the program stand still, or
    /// the collection was paused.</summary>
    TicksSkipped: Int64;
    /// <summary>Mean time between two ticks taken one after the other, in
    /// microseconds: the interval really got.</summary>
    MeanIntervalUs: Double;
    /// <summary>Samples: one thread at one tick.</summary>
    Samples: Int64;
    /// <summary>Samples of a thread that ran since its previous tick (before
    /// the wait-frame rule).</summary>
    RanSamples: Int64;
    /// <summary>Samples that suspended their thread and walked its stack.</summary>
    Captures: Int64;
    /// <summary>Captures that failed (the thread ended, its context could not
    /// be read) or were discarded (a stack pointer outside its stack).</summary>
    CapturesLost: Int64;
    /// <summary>Mean cost of one capture (suspend to the path in the raw
    /// tree), in microseconds.</summary>
    MeanCaptureUs: Double;
    /// <summary>CPU time the sampler thread used, in milliseconds.</summary>
    SamplerCpuMs: Double;
    /// <summary>Time since the collection started, in milliseconds.</summary>
    ElapsedMs: Double;
    /// <summary>Threads being sampled now.</summary>
    Threads: Integer;
    /// <summary>Threads sampled since the start.</summary>
    ThreadsSeen: Integer;
    /// <summary>Frames found in code of no module.</summary>
    UnknownFrames: Int64;
    /// <summary>WOW64 threads are suspended with Wow64SuspendThread.</summary>
    Wow64Suspend: Boolean;
    /// <summary>The cycle threshold in cycles.</summary>
    ThresholdCycles: UInt64;
    /// <summary>How far the cycle counter of a thread moved between two of
    /// its ticks, in microseconds at the nominal rate: entry 0 counts moves
    /// under 1 us, entry k moves of 2^(k-1) to 2^k us. The evidence for the
    /// threshold (<c>SAMPLING_CYCLE_THRESHOLD_US</c>).</summary>
    CycleDeltaBuckets: TArray<Int64>;
    /// <summary>The process is being sampled (it exists and the sampler thread
    /// runs).</summary>
    Sampling: Boolean;
  end;

  /// <summary>Test seams: each takes one rule away, for a negative control.
  /// Production never sets them.</summary>
  TSamplingSeams = record
    /// <summary>The cycle test says every thread waited.</summary>
    TreatEveryThreadAsWaiting: Boolean;
    /// <summary>The cycle test says every thread ran.</summary>
    TreatEveryThreadAsRunning: Boolean;
    /// <summary>The engine's busy state is ignored.</summary>
    IgnoreEngineBusy: Boolean;
    /// <summary>Frames are named only at the end, and only from the session:
    /// neither before a module unloads, nor periodically while it is mapped,
    /// nor from its file once it is gone.</summary>
    NoNamesOfGoneModules: Boolean;
    /// <summary>A program counter in a trampoline is walked as it is.</summary>
    NoPcMapper: Boolean;
    /// <summary>x86: a return address the timing runtime's thunk replaced is
    /// walked as it is.</summary>
    NoReturnMapper: Boolean;
  end;

  /// <summary>One sampling collection.</summary>
  TSamplingProfiler = class
  private
    FEnv:        TCollectorEnvironment;
    FStore:      TProfileStore;          // owned; nil once ended
    FRun:        TStoreRunInfo;
    FRunId:      Int64;
    FState:      TCollectionState;
    FEndedBy:    TCollectionEnd;
    FError:      string;
    FStops:      Integer;
    FHasExitCode: Boolean;
    FExitCode:   Integer;
    FIntervalMs: Integer;
    FStartPaused: Boolean;
    FCore:       TObject;                 // TSamplerCore
    FThread:     TObject;                 // TSamplerThread
    FListener:   ISamplingListener;       // the core's gate, as the engine holds it
    FListening:  Boolean;
    FMappings:   TObject;                 // TMappingBook
    FNames:      TObject;                 // TFrameNames
    FFileMaps:   TObject;                 // TFileMaps
    FLastWrite:  Int64;
    FStartQpc:   Int64;
    FSamplerCpuMs: Double;
    FLastNaming: UInt64;
    procedure Log(const Text: string);
    function  Live: Boolean;
    function  Support: ISamplingSupport;
    function  Target: IStackSampleTarget;
    procedure Listen;
    procedure StopListening;
    procedure EnsureSampling;
    procedure AddMapping(const Module: TSessionModule);
    procedure NameMapping(MappingId: Cardinal; const Keys: TArray<UInt64>; Final, Gone: Boolean);
    procedure NameWhatIsNew(Final: Boolean);
    function  FileCodeMap(const Path: string; out Formats, WhyNot: string): TModuleCodeMap;
    function  WriteResults(const Kind, Note: string): Int64;
    function  MeasurementNote: string;
    procedure Fail(const Error: string);
    procedure StopSampler;
  public
    /// <summary>A collection that has not started.</summary>
    /// <param name="Environment">What the session provides.</param>
    /// <param name="Store">The session's store, open for writing; owned.</param>
    /// <param name="Run">The program and its arguments.</param>
    /// <param name="IntervalMs">Interval between ticks; 0 for the default.</param>
    /// <param name="StartPaused">Take no sample until Resume.</param>
    constructor Create(const Environment: TCollectorEnvironment; Store: TProfileStore; const Run: TStoreRunInfo;
      IntervalMs: Integer; StartPaused: Boolean);
    /// <summary>Ends the collection if it is still going.</summary>
    destructor Destroy; override;
    /// <summary>Starts: a run in the store, the sampler set as the engine's
    /// listener, and the sampler thread once the process exists.</summary>
    /// <param name="Error">Why it could not start.</param>
    function Start(out Error: string): Boolean;
    /// <summary>A module was mapped.</summary>
    procedure ModuleLoaded(const ModuleName: string; Base: UInt64);
    /// <summary>A module is about to be unmapped, its code map still there:
    /// its frames are named now.</summary>
    procedure ModuleUnloading(const ModuleName: string; Base: UInt64);
    /// <summary>A module was unmapped.</summary>
    procedure ModuleUnloaded(const ModuleName: string; Base: UInt64);
    /// <summary>One turn of the session's pump.</summary>
    procedure Tick;
    /// <summary>The debugger reported a stop.</summary>
    procedure StopReported;
    /// <summary>Names and writes what was sampled so far.</summary>
    /// <param name="Requested">Asked for by name: a segment is recorded
    /// even when nothing is new.</param>
    /// <returns>Samples written.</returns>
    function Snapshot(Requested: Boolean = False): Int64;
    /// <summary>No sample from now until Resume.</summary>
    function Pause(out Error: string): Boolean;
    /// <summary>Samples again.</summary>
    function Resume(out Error: string): Boolean;
    /// <summary>Forgets what was sampled so far.</summary>
    function Clear(out Error: string): Boolean;
    /// <summary>The engine is about to detach or end the program: the
    /// sampler thread stops, and the frames of every module are named while
    /// their code maps are there.</summary>
    procedure EngineGoing;
    /// <summary>Ends the collection: the last samples named and written, the
    /// run and the session closed, the database released.</summary>
    procedure Finish(How: TCollectionEnd; ExitCode: Integer = 0; const Detail: string = '');
    /// <summary>The collection in the fields every collection has.</summary>
    function Status: TCollectionStatus;
    /// <summary>The sampling counters.</summary>
    function SamplingStatus: TSamplingStatus;
    /// <summary>Collecting or paused: it has not ended.</summary>
    function IsLive: Boolean;
    /// <summary>Where it stands.</summary>
    property State: TCollectionState read FState;
  end;

var
  /// <summary>Test seams; see TSamplingSeams.</summary>
  SamplingSeamsForTests: TSamplingSeams;

/// <summary>Whether an exported routine of a system library is one a blocked
/// thread waits in (a kernel wait or a message wait).</summary>
/// <param name="ModuleName">The library's file name.</param>
/// <param name="RoutineName">The export.</param>
function IsWaitRoutine(const ModuleName, RoutineName: string): Boolean;

implementation

uses
  System.Math, System.Generics.Defaults, LiveCodeAnalysis, ProfileReference, PeSymbolSupport;

const
  CREATE_WAITABLE_TIMER_HIGH_RESOLUTION = $00000002;
  TIMER_ALL_ACCESS_ = $001F0003;
  UNKNOWN_MAPPING   = Cardinal($FFFFFFFF);
  NO_NODE           = -1;
  CALIBRATION_MS    = 20;
  // How often the pump names the frame keys sampled since: a process that
  // exits takes its export tables with it, unannounced.
  SAMPLING_NAMING_PERIOD_MS = 500;
  SAMPLING_DELTA_BUCKETS = 24;

function QueryThreadCycleTime(ThreadHandle: THandle; CycleTime: PUInt64): BOOL; stdcall;
  external kernel32 name 'QueryThreadCycleTime';
function CreateWaitableTimerExW(lpTimerAttributes: PSecurityAttributes; lpTimerName: PWideChar;
  dwFlags, dwDesiredAccess: DWORD): THandle; stdcall; external kernel32 name 'CreateWaitableTimerExW';
function timeBeginPeriod(uPeriod: Cardinal): Cardinal; stdcall; external 'winmm.dll' name 'timeBeginPeriod';
function timeEndPeriod(uPeriod: Cardinal): Cardinal; stdcall; external 'winmm.dll' name 'timeEndPeriod';

function IsWaitRoutine(const ModuleName, RoutineName: string): Boolean;
const
  // The system calls a thread blocks in, without their Nt / Zw prefix.
  WAITS: array[0..8] of string = ('Wait', 'DelayExecution', 'RemoveIoCompletion', 'ReplyWaitReceivePort',
    'UserGetMessage', 'UserMsgWaitForMultipleObjects', 'UserWaitMessage', 'UserRealWaitMessage',
    'SignalAndWaitForSingleObject');
begin
  var Module := ModuleName.ToLower;
  if (Module <> 'ntdll.dll') and (Module <> 'win32u.dll') then
    Exit(False);
  var Name := RoutineName;
  if Name.StartsWith('Nt') or Name.StartsWith('Zw') then
    Name := Name.Substring(2)
  else
    Exit(False);
  for var Wait in WAITS do
    if Name.StartsWith(Wait) then
      Exit(True);
  Result := False;
end;

type
  // A thread event or a module event, from the pump to the sampler thread.
  TInboxKind = (ThreadStarted, ThreadEnded, ModuleAdded, ModuleRemoved);
  TInboxItem = record
    Kind:      TInboxKind;
    ThreadId:  Cardinal;
    Handle:    THandle;     // the sampler's own duplicate, owned by the item
    MappingId: Cardinal;
    Base:      UInt64;
    Size:      UInt64;
  end;

  // The engine's listener: told on the pump thread, read on the sampler
  // thread. Its lock is what makes "going busy" wait for a capture in flight.
  TSamplerGate = class(TInterfacedObject, ISamplingListener)
  private
    FCaptureLock: TRTLCriticalSection;
    FInboxLock:   TRTLCriticalSection;
    FInbox:       TList<TInboxItem>;
    FBusy:        Integer;
    FBusyChanges: Int64;
  public
    constructor Create;
    destructor Destroy; override;
    procedure EngineBusyChanged(Busy: Boolean);
    procedure ThreadStarted(ThreadId: Cardinal; Handle: THandle);
    procedure ThreadEnded(ThreadId: Cardinal);
    procedure Post(const Item: TInboxItem);
    function  TakeInbox: TArray<TInboxItem>;
    function  TryEnterCapture: Boolean;
    procedure LeaveCapture;
    function  Busy: Boolean;
  end;

  // A node of the raw tree: a frame key under its parent; Wall and Ran count
  // the samples whose stack ended here.
  TRawNode = record
    Parent: Integer;
    Key:    UInt64;
    Slot:   Integer;
    Wall:   Int64;
    Ran:    Int64;
  end;

  // 16 bytes, no padding: the dictionary's default comparer compares bytes.
  TRawChildKey = record
    Parent: Int64;
    Key:    UInt64;
  end;

  // A thread as the results know it: one per thread that was sampled.
  TRawSlot = record
    ThreadId: Cardinal;
    Root:     Integer;
    Wall:     Int64;
    Ran:      Int64;
    FirstMs:  Double;
    LastMs:   Double;
  end;

  // A thread as the sampler thread works with it.
  TLiveThread = record
    ThreadId:   Cardinal;
    Handle:     THandle;
    Info:       TSampleThread;
    Described:  Boolean;
    LastCycles: UInt64;
    HasCycles:  Boolean;
    LastLeaf:   Integer;
    Slot:       Integer;
    Generation: Integer;
    Dead:       Boolean;
  end;

  TLiveMapping = record
    Base, Limit: UInt64;
    Id: Cardinal;
  end;

  // Everything the sampler thread touches. The raw tree and the counters are
  // read by the pump thread under FRawLock.
  TSamplerCore = class
  private
    FGate:       TSamplerGate;
    FSampler:    TStackSampler;
    FTable:      TSampleModuleTable;
    FIntervalMs: Integer;
    FThreshold:  UInt64;
    FPaused:     Integer;
    FGeneration: Integer;
    FRawLock:    TRTLCriticalSection;
    FNodes:      TList<TRawNode>;
    FChildren:   TDictionary<TRawChildKey, Integer>;
    FSlots:      TList<TRawSlot>;
    FThreads:    TList<TLiveThread>;
    FMappings:   TArray<TLiveMapping>;
    FFrames:     array[0..SAMPLING_MAX_FRAMES - 1] of UInt64;
    FKeys:       array[0..SAMPLING_MAX_FRAMES - 1] of UInt64;
    FQpcFrequency: Int64;
    FCyclesPerUs: Double;
    FStartQpc:   Int64;
    FLastTickQpc: Int64;
    // counters, under FRawLock
    FTicks, FTicksSkipped, FSamples, FRanSamples, FCaptures, FCapturesLost, FUnknownFrames: Int64;
    FDeltaBuckets: array[0..SAMPLING_DELTA_BUCKETS - 1] of Int64;
    FIntervalQpc, FIntervals, FCaptureQpc: Int64;
    FTimerKind:  string;
    function  NowMs: Double;
    procedure ApplyInbox;
    procedure ApplyThreadStarted(const Item: TInboxItem);
    procedure ApplyThreadEnded(const Item: TInboxItem);
    procedure ApplyModule(const Item: TInboxItem);
    function  MappingOf(VA: UInt64; out Id: Cardinal; out Base: UInt64): Boolean;
    function  NewSlotLocked(ThreadId: Cardinal): Integer;
    function  ChildLocked(Parent: Integer; Key: UInt64): Integer;
    function  SampleThread(var Thread: TLiveThread): Boolean;
    procedure AddSampleLocked(var Thread: TLiveThread; Leaf: Integer; Ran: Boolean);
    procedure NoteCycleDelta(Delta: UInt64);
  public
    constructor Create(Gate: TSamplerGate; IntervalMs: Integer);
    destructor Destroy; override;
    procedure Bind(Process: THandle; Is64: Boolean; const Read: TSampleReadProc; const PcMapper: TSamplePcMapper;
      ReturnThunk: UInt64; const ReturnMapper: TSampleReturnMapper);
    procedure TickOnce;
    procedure ClearResults;
    procedure CloseThreadHandles;
    function  CyclesToMs(Thread: THandle): Double;
    property Table: TSampleModuleTable read FTable;
    property Sampler: TStackSampler read FSampler;
  end;

  TSamplerThread = class(TThread)
  private
    FCore:      TSamplerCore;
    FStopEvent: THandle;
    FCpuMs:     Double;
  protected
    procedure Execute; override;
  public
    constructor Create(Core: TSamplerCore);
    destructor Destroy; override;
    procedure RequestStop;
    property CpuMs: Double read FCpuMs;
  end;

  // A module mapping as the pump thread knows it, for naming.
  TMappingRecord = record
    Id:    Cardinal;
    Name:  string;
    Path:  string;
    Base:  UInt64;
    Size:  UInt64;
    Alive: Boolean;
  end;

  TMappingBook = class
    Items: TList<TMappingRecord>;
    constructor Create;
    destructor Destroy; override;
    function IndexOfId(Id: Cardinal): Integer;
    function IndexOfLive(Base: UInt64): Integer;
  end;

  // What a frame key is named: a routine row, and its source line when known.
  TFrameName = record
    MethodId: Int64;
    FileId:   Int64;
    Line:     Integer;
    IsWait:   Boolean;
    Unknown:  Boolean;
  end;

  TFrameNames = class
    Names:   TDictionary<UInt64, TFrameName>;
    Unknown: Int64;   // the method of code in no module; 0 until made
    constructor Create;
    destructor Destroy; override;
  end;

  // Code maps built from module files, by lowercase path; nil where a file
  // has none. Owns the maps.
  TFileMaps = class
    Maps:    TDictionary<string, TModuleCodeMap>;
    Formats: TDictionary<string, string>;
    constructor Create;
    destructor Destroy; override;
  end;

  // A node of the named tree.
  TNamedNode = record
    ParentId: Int64;
    MethodId: Int64;
    ThreadId: Int64;
    Depth:    Integer;
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  TNamedChildKey = record
    Parent: Int64;
    Method: Int64;
  end;

  TLineKey = record
    FileId: Int64;
    Line:   Int64;
    Method: Int64;
  end;

  TCounts = record
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  TEdgeKey = record
    Caller: Int64;
    Callee: Int64;
  end;

var
  GSessionThreadNames: Integer = 0;

function KeyOf(MappingId: Cardinal; Rva: Cardinal): UInt64; inline;
begin
  Result := (UInt64(MappingId) shl 32) or Rva;
end;

function MappingIdOf(Key: UInt64): Cardinal; inline;
begin
  Result := Cardinal(Key shr 32);
end;

function RvaOf(Key: UInt64): Cardinal; inline;
begin
  Result := Cardinal(Key and $FFFFFFFF);
end;

{ TSamplerGate }

constructor TSamplerGate.Create;
begin
  inherited Create;
  InitializeCriticalSection(FCaptureLock);
  InitializeCriticalSection(FInboxLock);
  FInbox := TList<TInboxItem>.Create;
end;

destructor TSamplerGate.Destroy;
begin
  for var Item in FInbox do
    if Item.Handle <> 0 then
      CloseHandle(Item.Handle);
  FInbox.Free;
  DeleteCriticalSection(FInboxLock);
  DeleteCriticalSection(FCaptureLock);
  inherited;
end;

procedure TSamplerGate.EngineBusyChanged(Busy: Boolean);
begin
  if SamplingSeamsForTests.IgnoreEngineBusy then
    Exit;
  if not Busy then begin
    AtomicExchange(FBusy, 0);
    Exit;
  end;
  // Taking the lock waits for a capture in flight: once this returns, no
  // thread of the program is suspended by the sampler.
  EnterCriticalSection(FCaptureLock);
  try
    AtomicExchange(FBusy, 1);
    Inc(FBusyChanges);
  finally
    LeaveCriticalSection(FCaptureLock);
  end;
end;

procedure TSamplerGate.ThreadStarted(ThreadId: Cardinal; Handle: THandle);
begin
  var Item := Default(TInboxItem);
  Item.Kind := TInboxKind.ThreadStarted;
  Item.ThreadId := ThreadId;
  // The engine closes its handle at the thread's end; this one is ours.
  if not DuplicateHandle(GetCurrentProcess, Handle, GetCurrentProcess, @Item.Handle, 0, False,
       DUPLICATE_SAME_ACCESS) then
    Exit;
  Post(Item);
end;

procedure TSamplerGate.ThreadEnded(ThreadId: Cardinal);
begin
  var Item := Default(TInboxItem);
  Item.Kind := TInboxKind.ThreadEnded;
  Item.ThreadId := ThreadId;
  Post(Item);
end;

procedure TSamplerGate.Post(const Item: TInboxItem);
begin
  EnterCriticalSection(FInboxLock);
  try
    FInbox.Add(Item);
  finally
    LeaveCriticalSection(FInboxLock);
  end;
end;

function TSamplerGate.TakeInbox: TArray<TInboxItem>;
begin
  EnterCriticalSection(FInboxLock);
  try
    Result := FInbox.ToArray;
    FInbox.Count := 0;
  finally
    LeaveCriticalSection(FInboxLock);
  end;
end;

function TSamplerGate.TryEnterCapture: Boolean;
begin
  if FBusy <> 0 then
    Exit(False);
  EnterCriticalSection(FCaptureLock);
  if FBusy <> 0 then begin
    LeaveCriticalSection(FCaptureLock);
    Exit(False);
  end;
  Result := True;
end;

procedure TSamplerGate.LeaveCapture;
begin
  LeaveCriticalSection(FCaptureLock);
end;

function TSamplerGate.Busy: Boolean;
begin
  Result := FBusy <> 0;
end;

{ TSamplerCore }

constructor TSamplerCore.Create(Gate: TSamplerGate; IntervalMs: Integer);
begin
  inherited Create;
  FGate := Gate;
  FIntervalMs := IntervalMs;
  InitializeCriticalSection(FRawLock);
  FNodes    := TList<TRawNode>.Create;
  FChildren := TDictionary<TRawChildKey, Integer>.Create;
  FSlots    := TList<TRawSlot>.Create;
  FThreads  := TList<TLiveThread>.Create;
  QueryPerformanceFrequency(FQpcFrequency);
  QueryPerformanceCounter(FStartQpc);
end;

destructor TSamplerCore.Destroy;
begin
  CloseThreadHandles;
  FSampler.Free;
  FTable.Free;
  FThreads.Free;
  FSlots.Free;
  FChildren.Free;
  FNodes.Free;
  DeleteCriticalSection(FRawLock);
  inherited;
end;

// The processor's cycle counter rate, in cycles per microsecond, from a busy
// wait of this thread timed by the performance counter.
function MeasureCyclesPerUs: Double;
var
  Q0, Q1, Freq: Int64;
  C0, C1: UInt64;
begin
  QueryPerformanceFrequency(Freq);
  QueryThreadCycleTime(GetCurrentThread, @C0);
  QueryPerformanceCounter(Q0);
  repeat
    QueryPerformanceCounter(Q1);
  until (Q1 - Q0) * 1000 >= Freq * CALIBRATION_MS;
  QueryThreadCycleTime(GetCurrentThread, @C1);
  var Us := (Q1 - Q0) * 1e6 / Freq;
  Result := 3000;
  if (Us > 0) and (C1 > C0) then
    Result := (C1 - C0) / Us;
end;

procedure TSamplerCore.Bind(Process: THandle; Is64: Boolean; const Read: TSampleReadProc;
  const PcMapper: TSamplePcMapper; ReturnThunk: UInt64; const ReturnMapper: TSampleReturnMapper);
begin
  FTable := TSampleModuleTable.Create(Is64, Read);
  // x86: frames a timing collection replaced the return address of (it may
  // have ended while they were still on a stack) are walked to the program's
  // caller, not into the runtime.
  if not SamplingSeamsForTests.NoReturnMapper then begin
    FTable.ReturnThunk := ReturnThunk;
    FTable.ReturnMapper := ReturnMapper;
  end;
  FSampler := TStackSampler.Create(Process, Is64, FTable);
  if not SamplingSeamsForTests.NoPcMapper then
    FSampler.PcMapper := PcMapper;
  FCyclesPerUs := MeasureCyclesPerUs;
  FThreshold := UInt64(Round(FCyclesPerUs * SAMPLING_CYCLE_THRESHOLD_US));
end;

function TSamplerCore.NowMs: Double;
var
  Now: Int64;
begin
  QueryPerformanceCounter(Now);
  Result := (Now - FStartQpc) * 1000.0 / FQpcFrequency;
end;

// CPU time a thread has used, from its cycle counter.
function TSamplerCore.CyclesToMs(Thread: THandle): Double;
var
  Cycles: UInt64;
begin
  Result := 0;
  if (FCyclesPerUs > 0) and QueryThreadCycleTime(Thread, @Cycles) then
    Result := Cycles / FCyclesPerUs / 1000;
end;

procedure TSamplerCore.CloseThreadHandles;
begin
  for var Thread in FThreads do
    if Thread.Handle <> 0 then
      CloseHandle(Thread.Handle);
  FThreads.Clear;
end;

function TSamplerCore.NewSlotLocked(ThreadId: Cardinal): Integer;
begin
  var Root := Default(TRawNode);
  Root.Parent := NO_NODE;
  Root.Slot := FSlots.Count;
  FNodes.Add(Root);
  var Slot := Default(TRawSlot);
  Slot.ThreadId := ThreadId;
  Slot.Root := FNodes.Count - 1;
  Slot.FirstMs := -1;
  FSlots.Add(Slot);
  Result := FSlots.Count - 1;
end;

procedure TSamplerCore.ApplyThreadStarted(const Item: TInboxItem);
begin
  var Thread := Default(TLiveThread);
  Thread.ThreadId := Item.ThreadId;
  Thread.Handle := Item.Handle;
  Thread.LastLeaf := NO_NODE;
  EnterCriticalSection(FRawLock);
  try
    Thread.Slot := NewSlotLocked(Item.ThreadId);
    Thread.Generation := FGeneration;
  finally
    LeaveCriticalSection(FRawLock);
  end;
  FThreads.Add(Thread);
end;

procedure TSamplerCore.ApplyThreadEnded(const Item: TInboxItem);
begin
  for var I := FThreads.Count - 1 downto 0 do begin
    if FThreads[I].ThreadId <> Item.ThreadId then
      Continue;
    CloseHandle(FThreads[I].Handle);
    FThreads.Delete(I);
  end;
end;

procedure TSamplerCore.ApplyModule(const Item: TInboxItem);
begin
  var List := TList<TLiveMapping>.Create;
  try
    for var Mapping in FMappings do
      if Mapping.Base <> Item.Base then
        List.Add(Mapping);
    if Item.Kind = TInboxKind.ModuleAdded then begin
      var Mapping: TLiveMapping;
      Mapping.Base  := Item.Base;
      Mapping.Limit := Item.Base + Item.Size;
      Mapping.Id    := Item.MappingId;
      List.Add(Mapping);
    end;
    List.Sort(TComparer<TLiveMapping>.Construct(
      function(const A, B: TLiveMapping): Integer
      begin
        Result := CompareValue(A.Base, B.Base);
      end));
    FMappings := List.ToArray;
  finally
    List.Free;
  end;
end;

procedure TSamplerCore.ApplyInbox;
begin
  for var Item in FGate.TakeInbox do
    case Item.Kind of
      TInboxKind.ThreadStarted: ApplyThreadStarted(Item);
      TInboxKind.ThreadEnded:   ApplyThreadEnded(Item);
    else
      ApplyModule(Item);
    end;
end;

function TSamplerCore.MappingOf(VA: UInt64; out Id: Cardinal; out Base: UInt64): Boolean;
begin
  var Lo := 0;
  var Hi := High(FMappings);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) div 2;
    if VA < FMappings[Mid].Base then
      Hi := Mid - 1
    else if VA >= FMappings[Mid].Limit then
      Lo := Mid + 1
    else begin
      Id := FMappings[Mid].Id;
      Base := FMappings[Mid].Base;
      Exit(True);
    end;
  end;
  Id := UNKNOWN_MAPPING;
  Base := 0;
  Result := False;
end;

function TSamplerCore.ChildLocked(Parent: Integer; Key: UInt64): Integer;
begin
  var ChildKey: TRawChildKey;
  ChildKey.Parent := Parent;
  ChildKey.Key := Key;
  if FChildren.TryGetValue(ChildKey, Result) then
    Exit;
  var Node := Default(TRawNode);
  Node.Parent := Parent;
  Node.Key := Key;
  Node.Slot := FNodes[Parent].Slot;
  FNodes.Add(Node);
  Result := FNodes.Count - 1;
  FChildren.Add(ChildKey, Result);
end;

procedure TSamplerCore.AddSampleLocked(var Thread: TLiveThread; Leaf: Integer; Ran: Boolean);
begin
  var Node := FNodes[Leaf];
  Inc(Node.Wall);
  if Ran then
    Inc(Node.Ran);
  FNodes[Leaf] := Node;
  var Slot := FSlots[Thread.Slot];
  Inc(Slot.Wall);
  if Ran then
    Inc(Slot.Ran);
  var Ms := NowMs;
  if Slot.FirstMs < 0 then
    Slot.FirstMs := Ms;
  Slot.LastMs := Ms;
  FSlots[Thread.Slot] := Slot;
  Inc(FSamples);
  if Ran then
    Inc(FRanSamples);
end;

procedure TSamplerCore.NoteCycleDelta(Delta: UInt64);
begin
  if FCyclesPerUs <= 0 then
    Exit;
  var Us := Delta / FCyclesPerUs;
  var Bucket := 0;
  while (Us >= 1) and (Bucket < SAMPLING_DELTA_BUCKETS - 1) do begin
    Us := Us / 2;
    Inc(Bucket);
  end;
  EnterCriticalSection(FRawLock);
  Inc(FDeltaBuckets[Bucket]);
  LeaveCriticalSection(FRawLock);
end;

// One thread at one tick. False when the engine went busy: the tick ends.
function TSamplerCore.SampleThread(var Thread: TLiveThread): Boolean;
var
  Cycles: UInt64;
  Shot: TSampleShot;
  T0, T1: Int64;
begin
  Result := True;
  if Thread.Dead then
    Exit;
  if Thread.Generation <> FGeneration then begin
    Thread.LastLeaf := NO_NODE;
    Thread.Generation := FGeneration;
  end;
  if not QueryThreadCycleTime(Thread.Handle, @Cycles) then begin
    Thread.Dead := True;
    Exit;
  end;
  var Ran := Thread.HasCycles and (Cycles >= Thread.LastCycles) and (Cycles - Thread.LastCycles >= FThreshold);
  if Thread.HasCycles and (Cycles >= Thread.LastCycles) then
    NoteCycleDelta(Cycles - Thread.LastCycles);
  Thread.LastCycles := Cycles;
  Thread.HasCycles := True;
  if SamplingSeamsForTests.TreatEveryThreadAsWaiting then
    Ran := False;
  if SamplingSeamsForTests.TreatEveryThreadAsRunning then
    Ran := True;
  // It did not run: its stack is the one captured last, and it is not
  // suspended for a sample.
  if (not Ran) and (Thread.LastLeaf <> NO_NODE) and not SamplingSeamsForTests.TreatEveryThreadAsRunning then begin
    EnterCriticalSection(FRawLock);
    try
      if Thread.Generation = FGeneration then
        AddSampleLocked(Thread, Thread.LastLeaf, False);
    finally
      LeaveCriticalSection(FRawLock);
    end;
    Exit;
  end;
  if not Thread.Described then begin
    Thread.Info := FSampler.DescribeThread(Thread.ThreadId, Thread.Handle);
    Thread.Described := True;
  end;
  if not FGate.TryEnterCapture then
    Exit(False);
  QueryPerformanceCounter(T0);
  var Captured: Boolean;
  try
    Captured := FSampler.Capture(Thread.Info, Shot);
  finally
    FGate.LeaveCapture;
  end;
  if not Captured then begin
    EnterCriticalSection(FRawLock);
    Inc(FCapturesLost);
    LeaveCriticalSection(FRawLock);
    if Shot.Outcome = smoSuspendFailed then
      Thread.Dead := True;
    Exit;
  end;
  var Walk := FSampler.WalkCaptured(Shot, @FFrames[0], SAMPLING_MAX_FRAMES);
  var Unknown := 0;
  for var I := 0 to Walk.Count - 1 do begin
    var VA := FFrames[I];
    // A return address stands for the call before it.
    if (I > 0) and (VA > 0) then
      VA := VA - 1;
    var Id: Cardinal;
    var Base: UInt64;
    if MappingOf(VA, Id, Base) then
      FKeys[I] := KeyOf(Id, Cardinal(VA - Base))
    else begin
      FKeys[I] := KeyOf(UNKNOWN_MAPPING, 0);
      Inc(Unknown);
    end;
  end;
  EnterCriticalSection(FRawLock);
  try
    if Thread.Generation <> FGeneration then
      Exit;
    var Node := FSlots[Thread.Slot].Root;
    for var I := Walk.Count - 1 downto 0 do
      Node := ChildLocked(Node, FKeys[I]);
    AddSampleLocked(Thread, Node, Ran);
    Thread.LastLeaf := Node;
    Inc(FCaptures);
    Inc(FUnknownFrames, Unknown);
    QueryPerformanceCounter(T1);
    Inc(FCaptureQpc, T1 - T0);
  finally
    LeaveCriticalSection(FRawLock);
  end;
end;

procedure TSamplerCore.TickOnce;
var
  Now: Int64;
begin
  ApplyInbox;
  if (FPaused <> 0) or FGate.Busy then begin
    EnterCriticalSection(FRawLock);
    Inc(FTicksSkipped);
    LeaveCriticalSection(FRawLock);
    FLastTickQpc := 0;
    Exit;
  end;
  QueryPerformanceCounter(Now);
  EnterCriticalSection(FRawLock);
  try
    Inc(FTicks);
    if FLastTickQpc <> 0 then begin
      Inc(FIntervalQpc, Now - FLastTickQpc);
      Inc(FIntervals);
    end;
  finally
    LeaveCriticalSection(FRawLock);
  end;
  FLastTickQpc := Now;
  for var I := 0 to FThreads.Count - 1 do begin
    var Thread := FThreads[I];
    var Go := SampleThread(Thread);
    FThreads[I] := Thread;
    if not Go then begin
      FLastTickQpc := 0;
      Break;
    end;
  end;
end;

procedure TSamplerCore.ClearResults;
begin
  EnterCriticalSection(FRawLock);
  try
    Inc(FGeneration);
    FNodes.Clear;
    FChildren.Clear;
    // Each slot keeps its thread and starts again from a fresh root.
    for var I := 0 to FSlots.Count - 1 do begin
      var Root := Default(TRawNode);
      Root.Parent := NO_NODE;
      Root.Slot := I;
      FNodes.Add(Root);
      var Slot := FSlots[I];
      Slot.Root := FNodes.Count - 1;
      Slot.Wall := 0;
      Slot.Ran := 0;
      Slot.FirstMs := -1;
      Slot.LastMs := 0;
      FSlots[I] := Slot;
    end;
    FSamples := 0;
    FRanSamples := 0;
    FCaptures := 0;
    FCapturesLost := 0;
    FUnknownFrames := 0;
    FCaptureQpc := 0;
  finally
    LeaveCriticalSection(FRawLock);
  end;
end;

{ TSamplerThread }

constructor TSamplerThread.Create(Core: TSamplerCore);
begin
  FCore := Core;
  FStopEvent := CreateEvent(nil, True, False, nil);
  inherited Create(False);
end;

destructor TSamplerThread.Destroy;
begin
  RequestStop;
  inherited;   // waits for Execute
  CloseHandle(FStopEvent);
end;

procedure TSamplerThread.RequestStop;
begin
  Terminate;
  SetEvent(FStopEvent);
end;

procedure TSamplerThread.Execute;
var
  Due: Int64;
  Handles: array[0..1] of THandle;
begin
  NameThreadForDebugging('DelphiDebugger sampler');
  SetThreadPriority(GetCurrentThread, THREAD_PRIORITY_HIGHEST);
  var RaisedPeriod := False;
  var Timer := CreateWaitableTimerExW(nil, nil, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS_);
  // The system timer resolution is NOT raised beside it: measured, 1 ms asked
  // gives a mean of 1.40 to 1.43 ms with timeBeginPeriod(1) and without it.
  if Timer <> 0 then
    FCore.FTimerKind := 'high-resolution waitable timer'
  else begin
    // Before Windows 10 1803: the system timer resolution, raised for the
    // length of the collection.
    RaisedPeriod := timeBeginPeriod(1) = 0;
    Timer := CreateWaitableTimer(nil, False, nil);
    FCore.FTimerKind := 'waitable timer, timer resolution raised to 1 ms';
  end;
  try
    Handles[0] := Timer;
    Handles[1] := FStopEvent;
    // Periodic, not re-armed after each tick: a relative due time set again
    // at every tick adds the tick's own length and the timer's slack to the
    // interval (measured: 1.55 ms for 1 ms asked). An auto-reset timer that
    // fires while a tick runs is signalled already when the tick ends.
    Due := -Int64(FCore.FIntervalMs) * 10000;
    SetWaitableTimer(Timer, Due, FCore.FIntervalMs, nil, nil, False);
    while not Terminated do begin
      if WaitForMultipleObjects(2, @Handles[0], False, INFINITE) <> WAIT_OBJECT_0 then
        Break;
      FCore.TickOnce;
    end;
  finally
    CancelWaitableTimer(Timer);
    CloseHandle(Timer);
    if RaisedPeriod then
      timeEndPeriod(1);
    // The cycle counter, not GetThreadTimes: that one moves in 15.6 ms steps.
    FCpuMs := FCore.CyclesToMs(GetCurrentThread);
  end;
end;

{ TMappingBook }

constructor TMappingBook.Create;
begin
  inherited Create;
  Items := TList<TMappingRecord>.Create;
end;

destructor TMappingBook.Destroy;
begin
  Items.Free;
  inherited;
end;

function TMappingBook.IndexOfId(Id: Cardinal): Integer;
begin
  // Ids are given in order, from 1: the record of Id is at Id - 1.
  Result := Integer(Id) - 1;
  if (Result < 0) or (Result >= Items.Count) or (Items[Result].Id <> Id) then
    Result := -1;
end;

function TMappingBook.IndexOfLive(Base: UInt64): Integer;
begin
  for var I := Items.Count - 1 downto 0 do
    if Items[I].Alive and (Items[I].Base = Base) then
      Exit(I);
  Result := -1;
end;

{ TFrameNames }

constructor TFrameNames.Create;
begin
  inherited Create;
  Names := TDictionary<UInt64, TFrameName>.Create;
end;

destructor TFrameNames.Destroy;
begin
  Names.Free;
  inherited;
end;

{ TFileMaps }

constructor TFileMaps.Create;
begin
  inherited Create;
  Maps := TDictionary<string, TModuleCodeMap>.Create;
  Formats := TDictionary<string, string>.Create;
end;

destructor TFileMaps.Destroy;
begin
  for var Map in Maps.Values do
    Map.Free;
  Maps.Free;
  Formats.Free;
  inherited;
end;

type
  // The raw tree as the pump thread copies it.
  TRawCopy = record
    Nodes: TArray<TRawNode>;
    Slots: TArray<TRawSlot>;
    Samples: Int64;
  end;

function CopyRaw(Core: TSamplerCore): TRawCopy;
begin
  Result := Default(TRawCopy);
  if Core = nil then
    Exit;
  EnterCriticalSection(Core.FRawLock);
  try
    Result.Nodes := Core.FNodes.ToArray;
    Result.Slots := Core.FSlots.ToArray;
    Result.Samples := Core.FSamples;
  finally
    LeaveCriticalSection(Core.FRawLock);
  end;
end;

// The frame keys no name is known for yet, by mapping. Keys of code in no
// module are named here at once.
function UnnamedKeys(const Copy: TRawCopy; Names: TFrameNames): TObjectDictionary<Cardinal, TList<UInt64>>;
begin
  Result := TObjectDictionary<Cardinal, TList<UInt64>>.Create([doOwnsValues]);
  var Seen := TDictionary<UInt64, Boolean>.Create;
  try
    for var Node in Copy.Nodes do begin
      if (Node.Parent = NO_NODE) or Seen.ContainsKey(Node.Key) or Names.Names.ContainsKey(Node.Key) then
        Continue;
      Seen.Add(Node.Key, True);
      var Id := MappingIdOf(Node.Key);
      if Id = UNKNOWN_MAPPING then
        Continue;
      var List: TList<UInt64>;
      if not Result.TryGetValue(Id, List) then begin
        List := TList<UInt64>.Create;
        Result.Add(Id, List);
      end;
      List.Add(Node.Key);
    end;
  finally
    Seen.Free;
  end;
end;

{ TSamplingProfiler }

constructor TSamplingProfiler.Create(const Environment: TCollectorEnvironment; Store: TProfileStore;
  const Run: TStoreRunInfo; IntervalMs: Integer; StartPaused: Boolean);
begin
  inherited Create;
  if (Store = nil) or (not Assigned(Environment.Engine)) or (not Assigned(Environment.FindModule)) or
     (not Assigned(Environment.Modules)) then
    raise EArgumentNilException.Create('TSamplingProfiler.Create: an argument is missing');
  FEnv := Environment;
  FStore := Store;
  FRun := Run;
  FIntervalMs := IntervalMs;
  if FIntervalMs <= 0 then
    FIntervalMs := SAMPLING_DEFAULT_INTERVAL_MS;
  FStartPaused := StartPaused;
  FState := TCollectionState.Idle;
  FMappings := TMappingBook.Create;
  FNames := TFrameNames.Create;
  FFileMaps := TFileMaps.Create;
end;

destructor TSamplingProfiler.Destroy;
begin
  if Live then
    Finish(TCollectionEnd.SessionEnded);
  StopSampler;
  StopListening;
  FCore.Free;
  FFileMaps.Free;
  FNames.Free;
  FMappings.Free;
  FStore.Free;
  inherited;
end;

procedure TSamplingProfiler.Log(const Text: string);
begin
  if Assigned(FEnv.Log) then
    FEnv.Log('sampling: ' + Text);
end;

function TSamplingProfiler.Live: Boolean;
begin
  Result := FState in [TCollectionState.Collecting, TCollectionState.Paused];
end;

function TSamplingProfiler.IsLive: Boolean;
begin
  Result := Live;
end;

function TSamplingProfiler.Support: ISamplingSupport;
begin
  Result := nil;
  var Engine := FEnv.Engine();
  if Engine <> nil then
    Supports(Engine, ISamplingSupport, Result);
end;

function TSamplingProfiler.Target: IStackSampleTarget;
begin
  Result := nil;
  var Engine := FEnv.Engine();
  if Engine <> nil then
    Supports(Engine, IStackSampleTarget, Result);
end;

// The core and its gate, and the gate set as the engine's listener: from
// here on the engine reports every thread and its busy state.
procedure TSamplingProfiler.Listen;
begin
  if FListening then
    Exit;
  var Engine := Support;
  if Engine = nil then
    Exit;
  if FCore = nil then begin
    var Gate := TSamplerGate.Create;
    FListener := Gate;
    FCore := TSamplerCore.Create(Gate, FIntervalMs);
    if FStartPaused then
      TSamplerCore(FCore).FPaused := 1;
  end;
  Engine.SetSamplingListener(FListener);
  FListening := True;
end;

procedure TSamplingProfiler.StopListening;
begin
  if not FListening then
    Exit;
  FListening := False;
  var Engine := Support;
  if Engine <> nil then
    Engine.SetSamplingListener(nil);
end;

procedure TSamplingProfiler.AddMapping(const Module: TSessionModule);
begin
  var Book := TMappingBook(FMappings);
  if (Module.Base = 0) or (Module.Size = 0) or (Book.IndexOfLive(Module.Base) >= 0) then
    Exit;
  var Mapping := Default(TMappingRecord);
  Mapping.Id    := Cardinal(Book.Items.Count + 1);
  Mapping.Name  := LowerCase(Module.Name);
  Mapping.Path  := Module.Path;
  Mapping.Base  := Module.Base;
  Mapping.Size  := Module.Size;
  Mapping.Alive := True;
  Book.Items.Add(Mapping);
  var Core := TSamplerCore(FCore);
  if (Core <> nil) and (Core.Table <> nil) then
    Core.Table.AddModule(Module.Base, Module.Size, Mapping.Name);
  var Item := Default(TInboxItem);
  Item.Kind := TInboxKind.ModuleAdded;
  Item.MappingId := Mapping.Id;
  Item.Base := Module.Base;
  Item.Size := Module.Size;
  TSamplerGate(FListener).Post(Item);
end;

// The process exists: the walkers are bound to it, the modules mapped now are
// entered, and the sampler thread starts.
procedure TSamplingProfiler.EnsureSampling;
begin
  if (not Live) or (FCore = nil) then
    Exit;
  var Core := TSamplerCore(FCore);
  if Core.Sampler <> nil then
    Exit;
  var Walks := Target;
  var Engine := Support;
  if (Walks = nil) or (Engine = nil) or (Walks.SampleProcessHandle = 0) then
    Exit;
  var Read: TSampleReadProc :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := Engine.ReadProgramBytesAnyThread(VA, Buf, Size);
    end;
  var ReturnMapper: TSampleReturnMapper;
  var ReturnThunk := Walks.SampleReturnThunk(ReturnMapper);
  Core.Bind(Walks.SampleProcessHandle, Walks.SampleTargetIs64Bit, Read, Walks.SamplePcMapper, ReturnThunk,
    ReturnMapper);
  for var Module in FEnv.Modules() do
    AddMapping(Module);
  FThread := TSamplerThread.Create(Core);
  Log(Format('sampler thread started: interval %d ms, threshold %d cycles (%d us)', [FIntervalMs,
    Core.FThreshold, SAMPLING_CYCLE_THRESHOLD_US]));
end;

procedure TSamplingProfiler.StopSampler;
begin
  if FThread = nil then
    Exit;
  var Thread := TSamplerThread(FThread);
  Thread.RequestStop;
  Thread.WaitFor;
  FSamplerCpuMs := FSamplerCpuMs + Thread.CpuMs;
  FreeAndNil(FThread);
end;

procedure TSamplingProfiler.Fail(const Error: string);
begin
  FError := Error;
  FState := TCollectionState.Failed;
  Log('failed: ' + Error);
  StopSampler;
  StopListening;
  if FStore = nil then
    Exit;
  try
    if FRunId <> 0 then
      FStore.EndRun(FRunId, 0, 'Failed', FStops, 0, False);
    FStore.SetSessionState('Failed', Error);
  except
    on E: Exception do
      Log('the failure could not be recorded: ' + E.Message);
  end;
  FreeAndNil(FStore);
end;

function TSamplingProfiler.Start(out Error: string): Boolean;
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
  QueryPerformanceCounter(FStartQpc);
  FState := TCollectionState.Collecting;
  if FStartPaused then
    FState := TCollectionState.Paused;
  Listen;
  if not FListening then begin
    Fail('the debug engine offers no sampling (ISamplingSupport)');
    Error := FError;
    Exit(False);
  end;
  // On a live session the process exists; armed with the launch it does at
  // the first module event.
  EnsureSampling;
  Result := True;
end;

procedure TSamplingProfiler.ModuleLoaded(const ModuleName: string; Base: UInt64);
begin
  if not Live then
    Exit;
  try
    EnsureSampling;
    if TSamplerCore(FCore).Sampler = nil then
      Exit;
    var Module: TSessionModule;
    if FEnv.FindModule(ModuleName, Base, False, Module) then
      AddMapping(Module);
  except
    on E: Exception do
      Log(Format('entering %s raised %s: %s', [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TSamplingProfiler.ModuleUnloading(const ModuleName: string; Base: UInt64);
begin
  if (not Live) or SamplingSeamsForTests.NoNamesOfGoneModules then
    Exit;
  var Book := TMappingBook(FMappings);
  var Index := Book.IndexOfLive(Base);
  if Index < 0 then
    Exit;
  try
    var Id := Book.Items[Index].Id;
    var ByMapping := UnnamedKeys(CopyRaw(TSamplerCore(FCore)), TFrameNames(FNames));
    try
      var Keys: TList<UInt64>;
      if ByMapping.TryGetValue(Id, Keys) then
        NameMapping(Id, Keys.ToArray, True, True);
    finally
      ByMapping.Free;
    end;
  except
    on E: Exception do
      Log(Format('naming the frames of %s raised %s: %s', [ModuleName, E.ClassName, E.Message]));
  end;
end;

procedure TSamplingProfiler.ModuleUnloaded(const ModuleName: string; Base: UInt64);
begin
  var Book := TMappingBook(FMappings);
  var Index := Book.IndexOfLive(Base);
  if Index < 0 then
    Exit;
  var Mapping := Book.Items[Index];
  Mapping.Alive := False;
  Book.Items[Index] := Mapping;
  var Core := TSamplerCore(FCore);
  if (Core = nil) or (Core.Table = nil) then
    Exit;
  Core.Table.RemoveModule(Base);
  var Item := Default(TInboxItem);
  Item.Kind := TInboxKind.ModuleRemoved;
  Item.Base := Base;
  TSamplerGate(FListener).Post(Item);
end;

procedure TSamplingProfiler.StopReported;
begin
  if Live then
    Inc(FStops);
end;

// The code map of a module's file, built once per file (nil cached too: a
// system library without debug information is asked once).
function TSamplingProfiler.FileCodeMap(const Path: string; out Formats, WhyNot: string): TModuleCodeMap;
begin
  Formats := '';
  WhyNot := '';
  var Cache := TFileMaps(FFileMaps);
  var Key := Path.ToLower;
  if Cache.Maps.TryGetValue(Key, Result) then begin
    Cache.Formats.TryGetValue(Key, Formats);
    Exit;
  end;
  var Resolver: TCodeMapPathResolver := nil;
  if FEnv.Analysis <> nil then
    Resolver := FEnv.Analysis.PathResolver;
  Result := nil;
  if Path <> '' then
    Result := CodeMapOfFile(Path, Resolver, Formats, WhyNot);
  Cache.Maps.Add(Key, Result);
  Cache.Formats.Add(Key, Formats);
end;

// Names the frame keys of one mapping that are not named yet: the routine and
// line of the module's code map (registered in the store as coverage's
// routines are), else its export, else the module. The session's code map
// while the module is mapped and its index is ready; one built from the file
// otherwise (a module that went, or one the session cannot map). Not Final:
// keys whose session map is still being indexed wait for a later round. Gone:
// the module is being unmapped (its unload event): the session's map and the
// export table are no longer readable.
procedure TSamplingProfiler.NameMapping(MappingId: Cardinal; const Keys: TArray<UInt64>; Final, Gone: Boolean);
var
  Pending: TDictionary<UInt64, Cardinal>;   // key -> line record RVA
  NoLine: TDictionary<UInt64, Boolean>;      // keys named by their routine only
  Names: TFrameNames;
  Mapping: TMappingRecord;
  Map: TModuleCodeMap;
  Module: TSessionModule;

  procedure Name(Key: UInt64; MethodId, FileId: Int64; Line: Integer; IsWait: Boolean);
  begin
    var Frame := Default(TFrameName);
    Frame.MethodId := MethodId;
    Frame.FileId := FileId;
    Frame.Line := Line;
    Frame.IsWait := IsWait;
    Names.Names.AddOrSetValue(Key, Frame);
  end;

  function NoSymbols: Int64;
  begin
    Result := FStore.EnsureMethod(Mapping.Name, '', SAMPLING_NO_SYMBOLS, Mapping.Name + '!' + SAMPLING_NO_SYMBOLS,
      0, False);
  end;

  // By the export at or below the address, else the module.
  procedure NameByExport(Key: UInt64);
  begin
    var Engine := Support;
    var ExportName: string;
    var Entry: UInt64;
    if Mapping.Alive and (Engine <> nil) and
       Engine.ExportedRoutineAt(Mapping.Base + RvaOf(Key), ExportName, Entry) and (Entry >= Mapping.Base) then begin
      var IsWait := IsWaitRoutine(Mapping.Name, ExportName);
      // A package's export is mangled; it is shown as the routine is written.
      var Shown := DelphiExportDisplayName(ExportName);
      Name(Key, FStore.EnsureMethod(Mapping.Name, '', Shown, Mapping.Name + '!' + Shown,
        Cardinal(Entry - Mapping.Base), IsWait), 0, 0, IsWait);
      Exit;
    end;
    Name(Key, NoSymbols, 0, 0, False);
  end;

  procedure NameByMap(Key: UInt64);
  begin
    var Rva := RvaOf(Key);
    var LineIndex := Map.FindLineCovering(Rva);
    if LineIndex >= 0 then begin
      Pending.Add(Key, Map.Lines[LineIndex].Rva);
      Exit;
    end;
    var RoutineIndex := Map.FindRoutine(Rva);
    if RoutineIndex < 0 then begin
      NameByExport(Key);
      Exit;
    end;
    var Routine := Map.Routines[RoutineIndex];
    // An address of the routine no line record covers (its prologue before the
    // first one): the routine's own row, through its first record, without a
    // line -- a row of its own would split the routine's samples in two.
    if Routine.LineCount > 0 then begin
      Pending.Add(Key, Map.Lines[Routine.FirstLine].Rva);
      NoLine.AddOrSetValue(Key, True);
      Exit;
    end;
    var UnitName := Map.UnitName(Routine.UnitIndex);
    var FullName := Routine.Name;
    if UnitName <> '' then
      FullName := UnitName + '.' + Routine.Name;
    Name(Key, FStore.EnsureMethod(Mapping.Name, UnitName, Routine.Name, FullName, Routine.StartRva, False), 0, 0,
      False);
  end;

  // The line records under the sampled addresses, in one registration.
  procedure RegisterPending;
  begin
    if Pending.Count = 0 then
      Exit;
    var Records := TDictionary<Cardinal, Boolean>.Create;
    try
      for var Rva in Pending.Values do
        Records.AddOrSetValue(Rva, True);
      var Identity := TStoreModuleIdentity.FromFile(Module.Path, string.Join('+', Module.Formats));
      var Registered := FStore.RegisterSampledModule(FRunId, Identity, Map, Records.Keys.ToArray);
      try
        for var Pair in Pending do begin
          var Index := Registered.IndexOf(Pair.Value);
          if Index < 0 then
            NameByExport(Pair.Key)
          else if NoLine.ContainsKey(Pair.Key) then
            Name(Pair.Key, Registered.MethodIdAt(Index), 0, 0, False)
          else
            Name(Pair.Key, Registered.MethodIdAt(Index), Registered.FileIdAt(Index), Registered.LineAt(Index), False);
        end;
      finally
        Registered.Free;
      end;
    finally
      Records.Free;
    end;
  end;

begin
  if (FStore = nil) or (Length(Keys) = 0) then
    Exit;
  Names := TFrameNames(FNames);
  var Book := TMappingBook(FMappings);
  var Index := Book.IndexOfId(MappingId);
  if Index < 0 then
    Exit;
  Mapping := Book.Items[Index];
  if Gone then
    Mapping.Alive := False;
  Pending := TDictionary<UInt64, Cardinal>.Create;
  NoLine := TDictionary<UInt64, Boolean>.Create;
  try
    Map := nil;
    Module := Default(TSessionModule);
    var WhyNot: string;
    var CanBecomeReady := False;
    if Mapping.Alive and (FEnv.Analysis <> nil) and FEnv.FindModule(Mapping.Name, Mapping.Base, True, Module) then
      if not FEnv.Analysis.TryGetCodeMap(Mapping.Base, Map, WhyNot, CanBecomeReady) then
        Map := nil;
    // Still being indexed: named at a later round, while it is mapped.
    if (Map = nil) and CanBecomeReady and not Final then
      Exit;
    // Gone, or the session cannot map it: the file on disk can.
    if (Map = nil) and not SamplingSeamsForTests.NoNamesOfGoneModules then begin
      var Formats: string;
      Map := FileCodeMap(Mapping.Path, Formats, WhyNot);
      if Map <> nil then begin
        Module.Path := Mapping.Path;
        Module.Formats := Formats.Split(['+']);
      end;
    end;
    if (Map = nil) and (WhyNot <> '') then
      Log(Format('%d frame(s) of %s named without a code map: %s', [Length(Keys), Mapping.Name, WhyNot]));
    for var Key in Keys do
      if Map <> nil then
        NameByMap(Key)
      else
        NameByExport(Key);
    RegisterPending;
  finally
    NoLine.Free;
    Pending.Free;
  end;
end;

procedure TSamplingProfiler.NameWhatIsNew(Final: Boolean);
begin
  if (FStore = nil) or (FCore = nil) then
    Exit;
  var Names := TFrameNames(FNames);
  var Copy := CopyRaw(TSamplerCore(FCore));
  var ByMapping := UnnamedKeys(Copy, Names);
  try
    for var Pair in ByMapping do
      NameMapping(Pair.Key, Pair.Value.ToArray, Final, False);
  finally
    ByMapping.Free;
  end;
  // Code in no module: one routine for all of it.
  if Names.Unknown = 0 then
    Names.Unknown := FStore.EnsureMethod('', '', SAMPLING_UNKNOWN_CODE, SAMPLING_UNKNOWN_CODE, 0, False);
  var Unknown := Default(TFrameName);
  Unknown.MethodId := Names.Unknown;
  Unknown.Unknown := True;
  Names.Names.AddOrSetValue(KeyOf(UNKNOWN_MAPPING, 0), Unknown);
end;

function TSamplingProfiler.WriteResults(const Kind, Note: string): Int64;
var
  Copy: TRawCopy;
  Names: TFrameNames;
  NamedOf: TArray<Integer>;          // raw node -> named node
  NamedParent: TList<Integer>;
  Named: TList<TNamedNode>;
  NamedIndex: TDictionary<TNamedChildKey, Integer>;
  Stats: TDictionary<Int64, TCounts>;
  Lines: TDictionary<TLineKey, TCounts>;
  Edges: TDictionary<TEdgeKey, Int64>;
  MethodStamp: TDictionary<Int64, Integer>;
  LineStamp: TDictionary<TLineKey, Integer>;
  Path: TList<Integer>;

  function NameOf(Key: UInt64): TFrameName;
  begin
    if not Names.Names.TryGetValue(Key, Result) then begin
      // Not named (a module gone before its frames were): code of no module.
      Result := Default(TFrameName);
      Result.MethodId := Names.Unknown;
      Result.Unknown := True;
    end;
  end;

  procedure BuildNamedTree;
  begin
    SetLength(NamedOf, Length(Copy.Nodes));
    for var I := 0 to High(Copy.Nodes) do begin
      var Raw := Copy.Nodes[I];
      if Raw.Parent = NO_NODE then begin
        var Root := Default(TNamedNode);
        Root.MethodId := -1;
        Root.ThreadId := Raw.Slot + 1;
        Named.Add(Root);
        NamedParent.Add(-1);
        NamedOf[I] := Named.Count - 1;
        Continue;
      end;
      var Parent := NamedOf[Raw.Parent];
      var ChildKey: TNamedChildKey;
      ChildKey.Parent := Parent;
      ChildKey.Method := NameOf(Raw.Key).MethodId;
      var Child: Integer;
      if not NamedIndex.TryGetValue(ChildKey, Child) then begin
        var Node := Default(TNamedNode);
        Node.MethodId := ChildKey.Method;
        Node.ThreadId := Named[Parent].ThreadId;
        Node.Depth := Named[Parent].Depth + 1;
        Named.Add(Node);
        NamedParent.Add(Parent);
        Child := Named.Count - 1;
        NamedIndex.Add(ChildKey, Child);
      end;
      NamedOf[I] := Child;
    end;
  end;

  procedure AddCounts(Target: TDictionary<Int64, TCounts>; Key: Int64; Wall, Cpu: Int64; Exclusive: Boolean);
  begin
    var Counts: TCounts;
    if not Target.TryGetValue(Key, Counts) then
      Counts := Default(TCounts);
    if Exclusive then begin
      Inc(Counts.Exclusive, Wall);
      Inc(Counts.ExclusiveCpu, Cpu);
    end else begin
      Inc(Counts.Inclusive, Wall);
      Inc(Counts.InclusiveCpu, Cpu);
    end;
    Target.AddOrSetValue(Key, Counts);
  end;

  procedure AddLineCounts(const Key: TLineKey; Wall, Cpu: Int64; Exclusive: Boolean);
  begin
    var Counts: TCounts;
    if not Lines.TryGetValue(Key, Counts) then
      Counts := Default(TCounts);
    if Exclusive then begin
      Inc(Counts.Exclusive, Wall);
      Inc(Counts.ExclusiveCpu, Cpu);
    end else begin
      Inc(Counts.Inclusive, Wall);
      Inc(Counts.InclusiveCpu, Cpu);
    end;
    Lines.AddOrSetValue(Key, Counts);
  end;

  function LineKeyOf(const Frame: TFrameName): TLineKey;
  begin
    Result.FileId := Frame.FileId;
    Result.Line := Frame.Line;
    Result.Method := Frame.MethodId;
  end;

  // The leaf, past frames in code of no module (the 32-bit half of a system
  // call on WOW64): a wait frame makes the sample a wall sample only.
  function LeafWaits: Boolean;
  begin
    for var Index in Path do begin
      var Frame := NameOf(Copy.Nodes[Index].Key);
      if not Frame.Unknown then
        Exit(Frame.IsWait);
    end;
    Result := False;
  end;

  // One raw node with samples ending on it: its path, leaf first.
  procedure CountPath(Leaf, PathNo: Integer);
  begin
    var Raw := Copy.Nodes[Leaf];
    Path.Count := 0;
    var Walker := Leaf;
    while Copy.Nodes[Walker].Parent <> NO_NODE do begin
      Path.Add(Walker);
      Walker := Copy.Nodes[Walker].Parent;
    end;
    var Wall := Raw.Wall;
    var Cpu := Raw.Ran;
    if LeafWaits then
      Cpu := 0;
    // The tree: every node from the leaf to the thread's root.
    var NamedNode := NamedOf[Leaf];
    var Node := Named[NamedNode];
    Inc(Node.Exclusive, Wall);
    Inc(Node.ExclusiveCpu, Cpu);
    Named[NamedNode] := Node;
    while NamedNode >= 0 do begin
      Node := Named[NamedNode];
      Inc(Node.Inclusive, Wall);
      Inc(Node.InclusiveCpu, Cpu);
      Named[NamedNode] := Node;
      NamedNode := NamedParent[NamedNode];
    end;
    if Path.Count = 0 then
      Exit;
    var LeafFrame := NameOf(Copy.Nodes[Path[0]].Key);
    AddCounts(Stats, LeafFrame.MethodId, Wall, Cpu, True);
    if LeafFrame.Line > 0 then
      AddLineCounts(LineKeyOf(LeafFrame), Wall, Cpu, True);
    for var K := 0 to Path.Count - 1 do begin
      var Frame := NameOf(Copy.Nodes[Path[K]].Key);
      var Stamp: Integer;
      if not (MethodStamp.TryGetValue(Frame.MethodId, Stamp) and (Stamp = PathNo)) then begin
        MethodStamp.AddOrSetValue(Frame.MethodId, PathNo);
        AddCounts(Stats, Frame.MethodId, Wall, Cpu, False);
      end;
      if Frame.Line > 0 then begin
        var LineKey := LineKeyOf(Frame);
        if not (LineStamp.TryGetValue(LineKey, Stamp) and (Stamp = PathNo)) then begin
          LineStamp.AddOrSetValue(LineKey, PathNo);
          AddLineCounts(LineKey, Wall, Cpu, False);
        end;
      end;
      if K = Path.Count - 1 then
        Continue;
      var Edge: TEdgeKey;
      Edge.Caller := NameOf(Copy.Nodes[Path[K + 1]].Key).MethodId;
      Edge.Callee := Frame.MethodId;
      var Samples: Int64 := 0;
      Edges.TryGetValue(Edge, Samples);
      Edges.AddOrSetValue(Edge, Samples + Wall);
    end;
  end;

  function ResultsToWrite: TStoreSamplingResult;
  begin
    Result := Default(TStoreSamplingResult);
    Result.TotalSamples := Copy.Samples;
    Result.SamplesWithStack := Copy.Samples;
    var Now: Int64;
    var Frequency: Int64;
    QueryPerformanceCounter(Now);
    QueryPerformanceFrequency(Frequency);
    Result.DurationMs := (Now - FStartQpc) * 1000.0 / Frequency;
    for var I := 0 to High(Copy.Slots) do begin
      if Copy.Slots[I].Wall = 0 then
        Continue;
      var Row := Default(TStoreThreadRow);
      Row.Id := I + 1;
      Row.OsTid := Copy.Slots[I].ThreadId;
      Row.Samples := Copy.Slots[I].Wall;
      Row.FirstMs := Copy.Slots[I].FirstMs;
      Row.LastMs := Copy.Slots[I].LastMs;
      Result.Threads := Result.Threads + [Row];
    end;
    for var Pair in Stats do begin
      var Row: TStoreSampleStat;
      Row.MethodId := Pair.Key;
      Row.Inclusive := Pair.Value.Inclusive;
      Row.Exclusive := Pair.Value.Exclusive;
      Row.InclusiveCpu := Pair.Value.InclusiveCpu;
      Row.ExclusiveCpu := Pair.Value.ExclusiveCpu;
      Result.Stats := Result.Stats + [Row];
    end;
    var Tree := TList<TStoreSampleTreeNode>.Create;
    try
      for var I := 0 to Named.Count - 1 do begin
        if Named[I].Inclusive = 0 then
          Continue;
        var Row: TStoreSampleTreeNode;
        Row.Id := I + 1;
        Row.ParentId := NamedParent[I] + 1;
        Row.MethodId := Named[I].MethodId;
        Row.ThreadId := Named[I].ThreadId;
        Row.Depth := Named[I].Depth;
        Row.Inclusive := Named[I].Inclusive;
        Row.Exclusive := Named[I].Exclusive;
        Row.InclusiveCpu := Named[I].InclusiveCpu;
        Row.ExclusiveCpu := Named[I].ExclusiveCpu;
        Tree.Add(Row);
      end;
      Result.Tree := Tree.ToArray;
    finally
      Tree.Free;
    end;
    for var Pair in Edges do begin
      var Row: TStoreSampleEdge;
      Row.CallerMethodId := Pair.Key.Caller;
      Row.CalleeMethodId := Pair.Key.Callee;
      Row.Samples := Pair.Value;
      Result.Edges := Result.Edges + [Row];
    end;
    for var Pair in Lines do begin
      var Row: TStoreSampleLine;
      Row.SourceFileId := Pair.Key.FileId;
      Row.Line := Integer(Pair.Key.Line);
      Row.MethodId := Pair.Key.Method;
      Row.Inclusive := Pair.Value.Inclusive;
      Row.Exclusive := Pair.Value.Exclusive;
      Row.InclusiveCpu := Pair.Value.InclusiveCpu;
      Row.ExclusiveCpu := Pair.Value.ExclusiveCpu;
      Result.Lines := Result.Lines + [Row];
    end;
  end;

begin
  Result := 0;
  if FStore = nil then
    Exit;
  NameWhatIsNew(Kind = 'final');
  Names := TFrameNames(FNames);
  Copy := CopyRaw(TSamplerCore(FCore));
  NamedParent := TList<Integer>.Create;
  Named := TList<TNamedNode>.Create;
  NamedIndex := TDictionary<TNamedChildKey, Integer>.Create;
  Stats := TDictionary<Int64, TCounts>.Create;
  Lines := TDictionary<TLineKey, TCounts>.Create;
  Edges := TDictionary<TEdgeKey, Int64>.Create;
  MethodStamp := TDictionary<Int64, Integer>.Create;
  LineStamp := TDictionary<TLineKey, Integer>.Create;
  Path := TList<Integer>.Create;
  try
    BuildNamedTree;
    var PathNo := 0;
    for var I := 0 to High(Copy.Nodes) do
      if Copy.Nodes[I].Wall > 0 then begin
        Inc(PathNo);
        CountPath(I, PathNo);
      end;
    FStore.WriteSamplingResult(ResultsToWrite);
    var SegmentNote := MeasurementNote;
    if Note <> '' then
      SegmentNote := Note + '; ' + SegmentNote;
    FStore.AddSegment(Kind, Copy.Samples, SegmentNote);
    FLastWrite := Copy.Samples;
    Result := Copy.Samples;
  finally
    Path.Free;
    LineStamp.Free;
    MethodStamp.Free;
    Edges.Free;
    Lines.Free;
    Stats.Free;
    NamedIndex.Free;
    Named.Free;
    NamedParent.Free;
  end;
end;

// What a reader of the results needs to know about how they were taken, in one
// line: the segment's note, which the reports print.
function TSamplingProfiler.MeasurementNote: string;
begin
  var S := SamplingStatus;
  // `ran` is NOT the header's cpu: it counts the samples of a thread that ran
  // since its previous tick before the wait-frame rule takes out those whose
  // leaf is a wait, which the cpu counts of every report do. Both used to be
  // called cpu, and read as two answers to one question.
  Result := Format('interval %d ms asked, %.3f ms got (%s); ticks %d, skipped %d (debugger holding the ' +
    'program or paused); samples %d, ran %d (wait frames included); captures %d, lost %d, %.1f us each; ' +
    'frames in no module %d; sampler ' +
    'cpu %.0f ms in %.0f ms', [S.IntervalMs, S.MeanIntervalUs / 1000, S.TimerKind, S.Ticks, S.TicksSkipped,
    S.Samples, S.RanSamples, S.Captures, S.CapturesLost, S.MeanCaptureUs, S.UnknownFrames, S.SamplerCpuMs,
    S.ElapsedMs], TFormatSettings.Invariant);
end;

function TSamplingProfiler.Snapshot(Requested: Boolean): Int64;
begin
  Result := 0;
  if (not Live) or (FStore = nil) then
    Exit;
  try
    var Samples := CopyRaw(TSamplerCore(FCore)).Samples;
    if (Samples = FLastWrite) and not Requested then
      Exit;
    Result := WriteResults('snapshot', '');
  except
    on E: Exception do
      Log(Format('the snapshot raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

function TSamplingProfiler.Pause(out Error: string): Boolean;
begin
  Error := '';
  if FState = TCollectionState.Paused then begin
    Error := 'The collection is already paused; profile_resume samples again.';
    Exit(False);
  end;
  if FState <> TCollectionState.Collecting then begin
    Error := 'No collection is running.';
    Exit(False);
  end;
  if FCore <> nil then
    AtomicExchange(TSamplerCore(FCore).FPaused, 1);
  FState := TCollectionState.Paused;
  Snapshot;
  Log('paused: no sample is taken');
  Result := True;
end;

function TSamplingProfiler.Resume(out Error: string): Boolean;
begin
  Error := '';
  if FState <> TCollectionState.Paused then begin
    Error := 'The collection is not paused.';
    if FState <> TCollectionState.Collecting then
      Error := 'No collection is running.';
    Exit(False);
  end;
  if FCore <> nil then
    AtomicExchange(TSamplerCore(FCore).FPaused, 0);
  FState := TCollectionState.Collecting;
  Log('resumed');
  Result := True;
end;

function TSamplingProfiler.Clear(out Error: string): Boolean;
begin
  Error := '';
  if (not Live) or (FStore = nil) then begin
    Error := 'No collection is running.';
    Exit(False);
  end;
  try
    if FCore <> nil then
      TSamplerCore(FCore).ClearResults;
    WriteResults('clear', 'the samples so far forgotten');
    Log('cleared');
    Result := True;
  except
    on E: Exception do begin
      Error := 'the results could not be cleared: ' + E.ClassName + ': ' + E.Message;
      Result := False;
    end;
  end;
end;

procedure TSamplingProfiler.EngineGoing;
begin
  if not Live then
    Exit;
  StopSampler;
  try
    NameWhatIsNew(True);
  except
    on E: Exception do
      Log(Format('naming the frames raised %s: %s', [E.ClassName, E.Message]));
  end;
  StopListening;
end;

procedure TSamplingProfiler.Finish(How: TCollectionEnd; ExitCode: Integer; const Detail: string);
begin
  if not Live then
    Exit;
  FEndedBy := How;
  FHasExitCode := How = TCollectionEnd.ProcessExited;
  FExitCode := ExitCode;
  StopSampler;
  if How = TCollectionEnd.LaunchFailed then begin
    Fail('the program could not be started: ' + Detail);
    Exit;
  end;
  FState := TCollectionState.Finalizing;
  try
    var Samples := WriteResults('final', TCoverageCollector.EndText(How));
    FStore.SetRunNote(FRunId, TCoverageCollector.EndText(How));
    FStore.EndRun(FRunId, ExitCode, 'Ready', FStops, 0, FHasExitCode);
    FStore.SetSessionState('Ready');
    FState := TCollectionState.Ready;
    Log(Format('ended (%s): %d sample(s)', [TCoverageCollector.EndText(How), Samples]));
  except
    on E: Exception do begin
      Fail('the results could not be written: ' + E.ClassName + ': ' + E.Message);
      Exit;
    end;
  end;
  StopListening;
  FreeAndNil(FStore);
end;

procedure TSamplingProfiler.Tick;
begin
  if not Live then
    Exit;
  if (FCore <> nil) and (TSamplerCore(FCore).Sampler = nil) then
    EnsureSampling;
  // Frames are named in batches while their modules are mapped, so that an
  // end that comes without unload events (the process exits) finds little to
  // name.
  if SamplingSeamsForTests.NoNamesOfGoneModules then
    Exit;
  var Now64 := GetTickCount64;
  if Now64 - FLastNaming < SAMPLING_NAMING_PERIOD_MS then
    Exit;
  FLastNaming := Now64;
  try
    NameWhatIsNew(False);
  except
    on E: Exception do
      Log(Format('naming the frames raised %s: %s', [E.ClassName, E.Message]));
  end;
end;

function TSamplingProfiler.Status: TCollectionStatus;
begin
  Result := Default(TCollectionStatus);
  Result.State := FState;
  Result.EndedBy := FEndedBy;
  Result.Error := FError;
  Result.ScopeBasis := 'every thread of the process';
  Result.Stops := FStops;
  Result.RunId := FRunId;
  Result.HasExitCode := FHasExitCode;
  Result.ExitCode := FExitCode;
end;

function TSamplingProfiler.SamplingStatus: TSamplingStatus;
begin
  Result := Default(TSamplingStatus);
  Result.IntervalMs := FIntervalMs;
  Result.SamplerCpuMs := FSamplerCpuMs;
  var Core := TSamplerCore(FCore);
  if Core = nil then
    Exit;
  Result.Sampling := FThread <> nil;
  if FThread <> nil then
    Result.SamplerCpuMs := FSamplerCpuMs + Core.CyclesToMs(TSamplerThread(FThread).Handle);
  EnterCriticalSection(Core.FRawLock);
  try
    Result.TimerKind := Core.FTimerKind;
    Result.Ticks := Core.FTicks;
    Result.TicksSkipped := Core.FTicksSkipped;
    if Core.FIntervals > 0 then
      Result.MeanIntervalUs := Core.FIntervalQpc * 1e6 / Core.FIntervals / Core.FQpcFrequency;
    Result.Samples := Core.FSamples;
    Result.RanSamples := Core.FRanSamples;
    Result.Captures := Core.FCaptures;
    Result.CapturesLost := Core.FCapturesLost;
    if Core.FCaptures > 0 then
      Result.MeanCaptureUs := Core.FCaptureQpc * 1e6 / Core.FCaptures / Core.FQpcFrequency;
    Result.UnknownFrames := Core.FUnknownFrames;
    Result.ThreadsSeen := Core.FSlots.Count;
    Result.Threads := Core.FThreads.Count;
    Result.ThresholdCycles := Core.FThreshold;
    SetLength(Result.CycleDeltaBuckets, Length(Core.FDeltaBuckets));
    for var K := 0 to High(Core.FDeltaBuckets) do
      Result.CycleDeltaBuckets[K] := Core.FDeltaBuckets[K];
    Result.ElapsedMs := Core.NowMs;
  finally
    LeaveCriticalSection(Core.FRawLock);
  end;
  if Core.Sampler <> nil then
    Result.Wow64Suspend := Core.Sampler.UseWow64Suspend and not Core.Table.TargetIs64Bit;
end;

end.

