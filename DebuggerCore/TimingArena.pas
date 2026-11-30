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
//
// A NODE is one call path of one thread: (parent node, routine). A thread's
// root node has routine TIMING_ROOT_ROUTINE. Times are processor time stamp
// counter ticks (rdtsc); the debugger converts them with a frequency it
// measures over the collection.

interface

const
  /// <summary>'DPRT' as a little-endian UInt32.</summary>
  TIMING_ARENA_MAGIC = $54525044;
  /// <summary>Version of the layout below.</summary>
  TIMING_ARENA_VERSION = 1;
  /// <summary>The routine of a thread's root node.</summary>
  TIMING_ROOT_ROUTINE = $FFFFFFFF;
  /// <summary>The bits of a pushed id that are the routine.</summary>
  TIMING_ID_MASK = $3FFFFFFF;
  /// <summary>x86: set in the id an entry site pushes when the runtime is to
  /// replace the routine's return address with its thunk (the routine has an
  /// exit no site fits).</summary>
  TIMING_ID_REPLACE_RETURN = $40000000;

  /// <summary>A shadow frame was entered while the collection was paused: its
  /// exit records nothing.</summary>
  TIMING_FRAME_PAUSED = 1;
  /// <summary>The routine's return address was replaced by the thunk;
  /// <c>OriginalReturn</c> holds it.</summary>
  TIMING_FRAME_REPLACED = 2;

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
    Reserved: array[0..15] of UInt64;
  end;
  PTimingArenaHeader = ^TTimingArenaHeader;

  /// <summary>One thread's context.</summary>
  TTimingThread = packed record
    Tid: UInt32;
    State: UInt32;                // TIMING_THREAD_LIVE / _GONE
    Depth: UInt32;                // shadow frames in use
    InRuntime: UInt32;            // non-zero while the thread is inside the runtime
    RootNode: UInt32;
    Epoch: UInt32;
    StackBase: UInt64;            // the TEB's stack base when the slot was claimed
    SiteReturn: UInt64;           // while InRuntime: the return address into the trampoline
    SiteSP: UInt64;               // while InRuntime: the program's stack pointer at the site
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
    Node: UInt32;
    Flags: UInt32;
    Routine: UInt32;
    Epoch: UInt32;                // the header's Epoch when the frame opened: a clear records no activation begun before it
  end;
  PTimingFrame = ^TTimingFrame;

  /// <summary>One call path of one thread.</summary>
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
    Depth: UInt32;                // 0 for a thread's root
  end;
  PTimingNode = ^TTimingNode;

/// <summary>Bytes an arena of these dimensions takes.</summary>
function TimingArenaSize(MaxThreads, ShadowDepth, NodeCapacity, NodeHashSlots, ThreadHashSlots: UInt32): UInt64;

/// <summary>Fills a header for an arena of these dimensions; the counters are
/// zero.</summary>
procedure InitTimingArenaHeader(var Header: TTimingArenaHeader; MaxThreads, ShadowDepth, NodeCapacity,
  NodeHashSlots, ThreadHashSlots: UInt32);

implementation

function AlignUp(Value: UInt64): UInt64;
begin
  Result := (Value + 63) and not UInt64(63);
end;

function TimingArenaSize(MaxThreads, ShadowDepth, NodeCapacity, NodeHashSlots, ThreadHashSlots: UInt32): UInt64;
begin
  Result := AlignUp(SizeOf(TTimingArenaHeader));
  Result := AlignUp(Result + UInt64(MaxThreads) * SizeOf(TTimingThread));
  Result := AlignUp(Result + UInt64(MaxThreads) * ShadowDepth * SizeOf(TTimingFrame));
  Result := AlignUp(Result + UInt64(NodeCapacity) * SizeOf(TTimingNode));
  Result := AlignUp(Result + UInt64(NodeHashSlots) * SizeOf(UInt32));
  Result := AlignUp(Result + UInt64(ThreadHashSlots) * SizeOf(UInt32));
end;

procedure InitTimingArenaHeader(var Header: TTimingArenaHeader; MaxThreads, ShadowDepth, NodeCapacity,
  NodeHashSlots, ThreadHashSlots: UInt32);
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
end;

end.
