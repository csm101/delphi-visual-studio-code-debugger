unit TimingArena;

// The memory the timing runtime and the debugger share
// (docs/PROFILER_COVERAGE_PLAN.md, "The runtime in the target", increment 14;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing").
//
// The DEBUGGER allocates the arena in the target (one reservation, committed,
// read-write) and fills its header; the RUNTIME (ProfilerRuntime\DelphiProfRt*.dll)
// is told its address once, at attach, and from then on writes into it only.
// It never allocates, locks or calls the operating system: a thread's context,
// a call-tree node and a hash slot are claimed with one atomic instruction
// each, and everything else a thread writes is its own.
//
// The layout is the same for a 32-bit and a 64-bit target: every field is a
// fixed-size integer, every record packed and naturally aligned, every place
// an offset from the arena's base. This unit is compiled into the runtime DLL
// (both bitnesses) and into the debugger; it uses nothing.
//
//   header         TTimingArenaHeader, at offset 0
//   threads        MaxThreads x TTimingThread        (ThreadsOffset)
//   shadow stacks  MaxThreads x ShadowDepth x TTimingFrame (ShadowOffset)
//   nodes          NodeCapacity x TTimingNode        (NodesOffset); node 0 unused
//   node hash      (NodeHashMask + 1) x UInt32       (NodeHashOffset): node index, 0 empty
//   thread hash    (ThreadHashMask + 1) x UInt32     (ThreadHashOffset): thread index + 1, 0 empty
//   routine info   RoutineCapacity x TTimingRoutineInfo (RoutineInfoOffset): written by the debugger
//   line routines  LineCapacity x UInt32             (LineRoutinesOffset): the routine of each line id
//
// A NODE is one call path of one thread: (parent node, routine). A thread's
// root node has routine TIMING_ROOT_ROUTINE. Line-level time (increment 15)
// keeps its figures in nodes too: a LINE NODE is (the thread's root node,
// TIMING_LINE_NODE or line id), one per line and thread, whatever the call
// path. Times are processor time stamp counter ticks (rdtsc); the debugger
// converts them with a frequency it measures over the collection.
//
// While a thread is inside the runtime its slot says where the program stands
// (InRuntime, SiteReturn, SiteSP), and the program's registers lie at fixed
// places below SiteSP, where the stubs saved them (ProfRtStubs.pas): the
// debugger reads them to show such a thread as the program (version 3: the x86
// stubs and the return thunk got their fixed layout).

interface

const
  /// <summary>'DPRT' as a little-endian UInt32.</summary>
  TIMING_ARENA_MAGIC = $54525044;
  /// <summary>Version of the layout below, and of the stubs' register layout
  /// the debugger reads (ProfRtStubs.pas).</summary>
  TIMING_ARENA_VERSION = 3;
  /// <summary>The multiplier of the arena's hashes. A thread's first slot in
  /// the thread hash is <c>((Tid shr 2) * TIMING_HASH_MULTIPLIER) and
  /// ThreadHashMask</c>; the next ones follow it.</summary>
  TIMING_HASH_MULTIPLIER = Cardinal(2654435761);
  /// <summary><c>TTimingThread.InRuntime</c>: the thread is inside an event
  /// (entry, exit, line). <c>SiteReturn</c> is the return address into the
  /// trampoline, <c>SiteSP</c> the program's stack pointer at the site.</summary>
  TIMING_IN_EVENT = 1;
  /// <summary><c>TTimingThread.InRuntime</c>, x86: the thread is inside the
  /// return thunk. <c>SiteReturn</c> is the program's own return address, where
  /// the thunk returns to, <c>SiteSP</c> the stack pointer the routine's
  /// <c>ret</c> left.</summary>
  TIMING_IN_THUNK = 2;
  /// <summary>The routine of a thread's root node.</summary>
  TIMING_ROOT_ROUTINE = $FFFFFFFF;
  /// <summary>The bits of a pushed id that are the routine.</summary>
  TIMING_ID_MASK = $3FFFFFFF;
  /// <summary>x86: set in the id an entry site pushes when the runtime is to
  /// replace the routine's return address with its thunk (the routine has an
  /// exit no site fits).</summary>
  TIMING_ID_REPLACE_RETURN = $40000000;
  /// <summary>Set in the id an entry site pushes when the site is the
  /// routine's first call, retargeted (a routine without a frame that calls at
  /// once): the routine's own stack pointer at entry is the site's plus the
  /// routine's <c>EntryAdjust</c> (TTimingRoutineInfo).</summary>
  TIMING_ID_ENTRY_ADJUSTED = $80000000;

  /// <summary>The bits of a line event's id that are the line.</summary>
  TIMING_LINE_ID_MASK = $3FFFFFFF;
  /// <summary>Set in the id a line site pushes when the site is a retargeted
  /// call: the call has pushed its return address, so the program's stack
  /// pointer at the line is the site's plus one pointer.</summary>
  TIMING_LINE_RETARGETED = $40000000;
  /// <summary>Set in the id an exit site pushes when a line record lies inside
  /// its span (the routine's <c>end</c>): the low bits are that line, whose pass
  /// the exit records before it closes the frame. Without it the id is the
  /// routine's, which the exit does not use.</summary>
  TIMING_EXIT_LINE = $80000000;
  /// <summary>The routine of a line node: TIMING_LINE_NODE or the line id.</summary>
  TIMING_LINE_NODE = $80000000;

  /// <summary>A shadow frame was entered while the collection was paused: its
  /// exit records nothing.</summary>
  TIMING_FRAME_PAUSED = 1;
  /// <summary>The routine's return address was replaced by the thunk;
  /// <c>OriginalReturn</c> holds it.</summary>
  TIMING_FRAME_REPLACED = 2;
  /// <summary>The frame's open line was opened while the collection was
  /// paused: its close records nothing.</summary>
  TIMING_FRAME_LINE_PAUSED = 4;

  /// <summary>A thread slot that is in use.</summary>
  TIMING_THREAD_LIVE = 1;
  /// <summary>A thread slot whose thread has gone: its id was met again with
  /// another stack, so a new slot was claimed for the new thread.</summary>
  TIMING_THREAD_GONE = 2;

type
  /// <summary>The header, at offset 0. Fields marked (debugger) are written by
  /// the debugger, (runtime) by the runtime.</summary>
  TTimingArenaHeader = packed record
    Magic: UInt32;                // (debugger) TIMING_ARENA_MAGIC
    Version: UInt32;              // (debugger) TIMING_ARENA_VERSION
    Paused: UInt32;               // (debugger) non-zero: exits record nothing
    Epoch: UInt32;                // (debugger) a clear increments it
    MaxThreads: UInt32;           // (debugger)
    ShadowDepth: UInt32;          // (debugger) frames per thread
    NodeCapacity: UInt32;         // (debugger)
    NodeHashMask: UInt32;         // (debugger) slots - 1, a power of two minus one
    ThreadHashMask: UInt32;       // (debugger)
    ThreadCount: UInt32;          // (runtime) slots claimed
    NodeCount: UInt32;            // (runtime) nodes claimed, node 0 included
    ThreadsOffset: UInt32;        // (debugger)
    ShadowOffset: UInt32;         // (debugger)
    NodesOffset: UInt32;          // (debugger)
    NodeHashOffset: UInt32;       // (debugger)
    ThreadHashOffset: UInt32;     // (debugger)
    DroppedNoThread: UInt64;      // (runtime) events of threads that found no free slot
    DroppedNoNode: UInt64;        // (runtime) entries that found no free node
    DroppedDepth: UInt64;         // (runtime) entries past ShadowDepth
    Reentries: UInt64;            // (runtime) events of a thread already inside the runtime
    UnmatchedLeaves: UInt64;      // (runtime) exits with no open frame of their own
    EnterHandler: UInt64;         // (runtime) at attach: the entry stub
    LeaveHandler: UInt64;         // (runtime) at attach: the exit stub
    ReturnThunk: UInt64;          // (runtime) at attach: where a replaced return address leads
    RuntimeVersion: UInt32;       // (runtime) at attach
    Attached: UInt32;             // (runtime) 1 once attached
    LostReturns: UInt64;          // (runtime) thunk calls that found no frame (never expected)
    LineHandler: UInt64;          // (runtime) at attach: the line stub
    RoutineInfoOffset: UInt32;    // (debugger) 0: no routine table
    RoutineCapacity: UInt32;      // (debugger) routine ids below it have an entry
    LineRoutinesOffset: UInt32;   // (debugger) 0: no line table
    LineCapacity: UInt32;         // (debugger) line ids below it have an entry
    LinesOutsideFrame: UInt64;    // (runtime) line events whose routine was not the thread's top frame: a pass, no time
    Reserved: array[0..11] of UInt64;
  end;
  PTimingArenaHeader = ^TTimingArenaHeader;

  /// <summary>One thread's context.</summary>
  TTimingThread = packed record
    Tid: UInt32;
    State: UInt32;                // TIMING_THREAD_LIVE / _GONE
    Depth: UInt32;                // shadow frames in use
    InRuntime: UInt32;            // non-zero while the thread is inside the runtime: TIMING_IN_EVENT / TIMING_IN_THUNK
    RootNode: UInt32;
    Epoch: UInt32;
    StackBase: UInt64;            // the TEB's stack base when the slot was claimed
    SiteReturn: UInt64;           // while InRuntime: the return address into the trampoline (in the thunk: the program's return address)
    SiteSP: UInt64;               // while InRuntime: the program's stack pointer at the site (in the thunk: after the ret)
    Enters: UInt64;
    Leaves: UInt64;
    ExceptionLeaves: UInt64;
    Dropped: UInt64;
    Reserved: array[0..5] of UInt64;
  end;
  PTimingThread = ^TTimingThread;

  /// <summary>One open frame of a thread's shadow stack.</summary>
  TTimingFrame = packed record
    EntrySP: UInt64;              // the stack pointer at entry: the address of the return address
    T0: UInt64;                   // when the routine's own code started
    Child: UInt64;                // ticks spent in timed callees
    OriginalReturn: UInt64;       // TIMING_FRAME_REPLACED: the return address the thunk restores
    LineT0: UInt64;               // when the open line started
    LineChild: UInt64;            // ticks spent in timed callees since then
    Node: UInt32;
    Flags: UInt32;
    Routine: UInt32;
    Epoch: UInt32;                // the header's Epoch when the frame opened: a clear records no activation begun before it
    LineNode: UInt32;             // the line node of the open line; 0 when none is open
    LineEpoch: UInt32;            // the header's Epoch when that line opened
  end;
  PTimingFrame = ^TTimingFrame;

  /// <summary>One call path of one thread; or, with TIMING_LINE_NODE in
  /// <c>Routine</c>, one line of one thread (<c>Calls</c> its passes,
  /// <c>Depth</c> its activations open on the thread, MinT and MaxT unused).</summary>
  TTimingNode = packed record
    Parent: UInt32;
    Routine: UInt32;
    Thread: UInt32;               // index of the thread's slot
    Epoch: UInt32;                // the clear the figures below belong to
    Calls: UInt64;
    Total: UInt64;                // ticks
    Self_: UInt64;                // ticks
    MinT: UInt64;
    MaxT: UInt64;
    ExceptionLeaves: UInt32;
    Depth: UInt32;                // 0 for a thread's root; a line node: activations open now
  end;
  PTimingNode = ^TTimingNode;

  /// <summary>What the runtime needs to know about a routine beyond its id;
  /// written by the debugger for every id of the collection.</summary>
  TTimingRoutineInfo = packed record
    EntryLine: UInt32;            // the line opened at entry (the record at the routine's first byte); 0 none
    SpanLine: UInt32;             // the last other line record before the entry site's end, opened after EntryLine; 0 none
    EntryAdjust: UInt32;          // TIMING_ID_ENTRY_ADJUSTED: bytes from the site's stack pointer to the routine's
    ExitLine: UInt32;             // x86, return replaced: the line the thunk passes before it closes the frame (the routine's `end` when it has no site); 0 none
  end;
  PTimingRoutineInfo = ^TTimingRoutineInfo;

/// <summary>Bytes an arena of these dimensions takes.</summary>
function TimingArenaSize(MaxThreads, ShadowDepth, NodeCapacity, NodeHashSlots, ThreadHashSlots: UInt32;
  RoutineCapacity: UInt32 = 0; LineCapacity: UInt32 = 0): UInt64;

/// <summary>Fills a header for an arena of these dimensions; the counters are
/// zero. A capacity of 0 leaves that table out.</summary>
procedure InitTimingArenaHeader(var Header: TTimingArenaHeader; MaxThreads, ShadowDepth, NodeCapacity,
  NodeHashSlots, ThreadHashSlots: UInt32; RoutineCapacity: UInt32 = 0; LineCapacity: UInt32 = 0);

implementation

function AlignUp(Value: UInt64): UInt64;
begin
  Result := (Value + 63) and not UInt64(63);
end;

function TimingArenaSize(MaxThreads, ShadowDepth, NodeCapacity, NodeHashSlots, ThreadHashSlots: UInt32;
  RoutineCapacity, LineCapacity: UInt32): UInt64;
begin
  Result := AlignUp(SizeOf(TTimingArenaHeader));
  Result := AlignUp(Result + UInt64(MaxThreads) * SizeOf(TTimingThread));
  Result := AlignUp(Result + UInt64(MaxThreads) * ShadowDepth * SizeOf(TTimingFrame));
  Result := AlignUp(Result + UInt64(NodeCapacity) * SizeOf(TTimingNode));
  Result := AlignUp(Result + UInt64(NodeHashSlots) * SizeOf(UInt32));
  Result := AlignUp(Result + UInt64(ThreadHashSlots) * SizeOf(UInt32));
  Result := AlignUp(Result + UInt64(RoutineCapacity) * SizeOf(TTimingRoutineInfo));
  Result := AlignUp(Result + UInt64(LineCapacity) * SizeOf(UInt32));
end;

procedure InitTimingArenaHeader(var Header: TTimingArenaHeader; MaxThreads, ShadowDepth, NodeCapacity,
  NodeHashSlots, ThreadHashSlots: UInt32; RoutineCapacity, LineCapacity: UInt32);
begin
  FillChar(Header, SizeOf(Header), 0);
  Header.Magic          := TIMING_ARENA_MAGIC;
  Header.Version        := TIMING_ARENA_VERSION;
  Header.MaxThreads     := MaxThreads;
  Header.ShadowDepth    := ShadowDepth;
  Header.NodeCapacity   := NodeCapacity;
  Header.NodeHashMask   := NodeHashSlots - 1;
  Header.ThreadHashMask := ThreadHashSlots - 1;
  Header.NodeCount      := 1;
  var At := AlignUp(SizeOf(TTimingArenaHeader));
  Header.ThreadsOffset := UInt32(At);
  At := AlignUp(At + UInt64(MaxThreads) * SizeOf(TTimingThread));
  Header.ShadowOffset := UInt32(At);
  At := AlignUp(At + UInt64(MaxThreads) * ShadowDepth * SizeOf(TTimingFrame));
  Header.NodesOffset := UInt32(At);
  At := AlignUp(At + UInt64(NodeCapacity) * SizeOf(TTimingNode));
  Header.NodeHashOffset := UInt32(At);
  At := AlignUp(At + UInt64(NodeHashSlots) * SizeOf(UInt32));
  Header.ThreadHashOffset := UInt32(At);
  At := AlignUp(At + UInt64(ThreadHashSlots) * SizeOf(UInt32));
  if RoutineCapacity > 0 then begin
    Header.RoutineInfoOffset := UInt32(At);
    Header.RoutineCapacity := RoutineCapacity;
  end;
  At := AlignUp(At + UInt64(RoutineCapacity) * SizeOf(TTimingRoutineInfo));
  if LineCapacity > 0 then begin
    Header.LineRoutinesOffset := UInt32(At);
    Header.LineCapacity := LineCapacity;
  end;
end;

end.
