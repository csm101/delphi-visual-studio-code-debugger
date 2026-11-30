unit ProfRtCore;

// The logic of the timing runtime (docs/PROFILER_COVERAGE_PLAN.md, "The runtime
// in the target", increment 14; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine
// timing"). Compiled into the runtime DLL (DelphiProfRt64.dll,
// DelphiProfRt32.dll, through ProfRtStubs.pas) and, unchanged, into the test
// runner, which exercises it in-process on an arena of its own.
//
// The DLL is loaded with LoadLibraryExW(DONT_RESOLVE_DLL_REFERENCES): the
// Windows loader maps and relocates it, and its entry point -- the Delphi RTL's
// start-up, which would set the loading thread's locale and floating-point
// control word -- never runs. So nothing here may need the RTL to have been
// initialised or an import to have been bound: no strings, no heap, no
// exceptions, no threadvar, no call into the operating system. Integer code and
// the compiler's own atomic intrinsics only.
//
// Per thread, a shadow stack of open frames (TimingArena.pas). An ENTRY
// (RtEnter) pushes one with the stack pointer the routine was entered with --
// the address of its return address -- and the time; an EXIT (RtLeave) closes
// the frame whose stack pointer is the same and adds what it took to the
// thread's node for that call path. A frame whose stack pointer is below the
// one of an event is gone: an exception unwound it past its exit site, and the
// event closes it as an exception leave. A thread already inside the runtime
// (the debugger evaluated something on a thread it stopped in here) records
// nothing: re-entry is dropped, not served.
//
// x86 only: an entry whose id carries TIMING_ID_REPLACE_RETURN replaces the
// routine's return address with the thunk (ProfRtStubs.pas), and the thunk
// (RtReturnThunk) closes the frame and gives the original address back.

{$RANGECHECKS OFF}
{$OVERFLOWCHECKS OFF}
{$OPTIMIZATION ON}
{$STACKFRAMES OFF}

interface

uses
  TimingArena;

type
  /// <summary>Test seams: each takes one rule away, for a negative control of
  /// the in-process tests (TimingRuntimeTests.pas). The DLL never sets them.</summary>
  TRtSeams = record
    /// <summary>An exit closes the top frame whatever its stack pointer.</summary>
    IgnoreStackPointer: Boolean;
    /// <summary>Frames an exception unwound are not closed by later events.</summary>
    NoUnwindReconcile: Boolean;
    /// <summary>A thread already inside the runtime records again.</summary>
    NoReentryGuard: Boolean;
  end;

var
  /// <summary>The arena the runtime writes into; nil until attached.</summary>
  GArena: PTimingArenaHeader;

  /// <summary>See <c>TRtSeams</c>.</summary>
  RtSeamsForTests: TRtSeams;

/// <summary>An entry site was reached.</summary>
/// <param name="Id">The routine, and TIMING_ID_REPLACE_RETURN.</param>
/// <param name="SiteSP">The program's stack pointer at the site: the address
/// of the routine's return address.</param>
/// <param name="TrampRet">The return address into the trampoline.</param>
procedure RtEnter(Id: Cardinal; SiteSP, TrampRet: NativeUInt);

/// <summary>An exit site was reached: the routine is about to execute its
/// <c>ret</c>.</summary>
/// <param name="Id">The routine.</param>
/// <param name="SiteSP">The program's stack pointer at the <c>ret</c>.</param>
/// <param name="TrampRet">The return address into the trampoline.</param>
procedure RtLeave(Id: Cardinal; SiteSP, TrampRet: NativeUInt);

/// <summary>A routine whose return address was replaced has returned into the
/// thunk.</summary>
/// <param name="ThunkSP">The stack pointer at the thunk's first instruction.</param>
/// <returns>The return address the routine was called with; 0 when no frame
/// holds one (never expected: the program cannot go on then).</returns>
function RtReturnThunk(ThunkSP: NativeUInt): NativeUInt;

/// <summary>Hands the runtime its arena.</summary>
/// <param name="Arena">The arena, its header filled by the debugger.</param>
/// <returns>False when the header is not one this runtime knows.</returns>
function RtAttach(Arena: PTimingArenaHeader): Boolean;

/// <summary>The processor's time stamp counter.</summary>
function RtTicks: UInt64;

implementation

const
  HASH_MULTIPLIER = Cardinal(2654435761);

type
  PCardinalArray = ^TCardinalArray;
  TCardinalArray = array[0..$0FFFFFFF] of Cardinal;

function RtTicks: UInt64;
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

function CurrentTid: Cardinal;
asm
{$IFDEF CPUX64}
  .NOFRAME
  mov eax, gs:[$48]
{$ELSE}
  mov eax, fs:[$24]
{$ENDIF}
end;

function CurrentStackBase: NativeUInt;
asm
{$IFDEF CPUX64}
  .NOFRAME
  mov rax, gs:[$08]
{$ELSE}
  mov eax, fs:[$04]
{$ENDIF}
end;

function ThreadAt(H: PTimingArenaHeader; Index: Cardinal): PTimingThread; inline;
begin
  Result := PTimingThread(PByte(H) + H.ThreadsOffset + NativeUInt(Index) * SizeOf(TTimingThread));
end;

function FrameAt(H: PTimingArenaHeader; ThreadIndex, Depth: Cardinal): PTimingFrame; inline;
begin
  Result := PTimingFrame(PByte(H) + H.ShadowOffset +
    (NativeUInt(ThreadIndex) * H.ShadowDepth + Depth) * SizeOf(TTimingFrame));
end;

function NodeAt(H: PTimingArenaHeader; Index: Cardinal): PTimingNode; inline;
begin
  Result := PTimingNode(PByte(H) + H.NodesOffset + NativeUInt(Index) * SizeOf(TTimingNode));
end;

function ThreadIndexOf(H: PTimingArenaHeader; T: PTimingThread): Cardinal; inline;
begin
  Result := Cardinal((NativeUInt(T) - (NativeUInt(H) + H.ThreadsOffset)) div SizeOf(TTimingThread));
end;

// A node claimed and filled; 0 when the arena has none left.
function ClaimNode(H: PTimingArenaHeader; Parent, Routine, ThreadIndex, Depth: Cardinal): Cardinal;
begin
  var Index := Cardinal(AtomicIncrement(Integer(H.NodeCount))) - 1;
  if Index >= H.NodeCapacity then begin
    Inc(H.DroppedNoNode);
    Exit(0);
  end;
  var N := NodeAt(H, Index);
  N.Parent := Parent;
  N.Routine := Routine;
  N.Thread := ThreadIndex;
  N.Epoch := H.Epoch;
  N.Calls := 0;
  N.Total := 0;
  N.Self_ := 0;
  N.MinT := High(UInt64);
  N.MaxT := 0;
  N.ExceptionLeaves := 0;
  N.Depth := Depth;
  Result := Index;
end;

// The node of (Parent, Routine): found, or claimed and published in the hash.
// Two threads never look for the same key (a parent belongs to one thread), so
// a slot taken under us by another thread is another key: probing goes on.
function FindOrAddNode(H: PTimingArenaHeader; Parent, Routine, ThreadIndex: Cardinal): Cardinal;
begin
  var Slots := PCardinalArray(PByte(H) + H.NodeHashOffset);
  var Mask := H.NodeHashMask;
  var I := ((Parent * HASH_MULTIPLIER) xor (Routine * 40503)) and Mask;
  var Mine: Cardinal := 0;
  for var Probe := 0 to Mask do begin
    var V := Slots[I];
    if V = 0 then begin
      if Mine = 0 then begin
        Mine := ClaimNode(H, Parent, Routine, ThreadIndex, NodeAt(H, Parent).Depth + 1);
        if Mine = 0 then
          Exit(0);
      end;
      if Cardinal(AtomicCmpExchange(Integer(Slots[I]), Integer(Mine), 0)) = 0 then
        Exit(Mine);
      V := Slots[I];
    end;
    var N := NodeAt(H, V);
    if (N.Parent = Parent) and (N.Routine = Routine) then
      Exit(V);
    I := (I + 1) and Mask;
  end;
  Inc(H.DroppedNoNode);
  Result := 0;
end;

// A new slot for the calling thread, with its root node.
function ClaimThread(H: PTimingArenaHeader; Tid: Cardinal; StackBase: NativeUInt): PTimingThread;
begin
  var Index := Cardinal(AtomicIncrement(Integer(H.ThreadCount))) - 1;
  if Index >= H.MaxThreads then
    Exit(nil);
  Result := ThreadAt(H, Index);
  Result.Tid := Tid;
  Result.Depth := 0;
  Result.InRuntime := 0;
  Result.Epoch := H.Epoch;
  Result.StackBase := StackBase;
  Result.RootNode := ClaimNode(H, 0, TIMING_ROOT_ROUTINE, Index, 0);
  Result.State := TIMING_THREAD_LIVE;
end;

// The calling thread's slot, found by its id; claimed on its first event. A
// slot of the same id with another stack belonged to a thread that has gone
// (Windows reuses ids): it is marked so and a new slot is claimed.
function FindThread(H: PTimingArenaHeader): PTimingThread;
begin
  var Tid := CurrentTid;
  var StackBase := CurrentStackBase;
  var Slots := PCardinalArray(PByte(H) + H.ThreadHashOffset);
  var Mask := H.ThreadHashMask;
  var I := ((Tid shr 2) * HASH_MULTIPLIER) and Mask;
  var Mine: PTimingThread := nil;
  for var Probe := 0 to Mask do begin
    var V := Slots[I];
    if V = 0 then begin
      if Mine = nil then begin
        Mine := ClaimThread(H, Tid, StackBase);
        if Mine = nil then
          Break;
      end;
      if Cardinal(AtomicCmpExchange(Integer(Slots[I]), Integer(ThreadIndexOf(H, Mine) + 1), 0)) = 0 then
        Exit(Mine);
      V := Slots[I];
    end;
    var T := ThreadAt(H, V - 1);
    if (T.Tid = Tid) and (T.State = TIMING_THREAD_LIVE) then begin
      if T.StackBase = StackBase then
        Exit(T);
      T.State := TIMING_THREAD_GONE;
    end;
    I := (I + 1) and Mask;
  end;
  Inc(H.DroppedNoThread);
  Result := nil;
end;

// Closes the thread's top frame at Now. A frame opened while paused, or
// before the last clear, records nothing; every frame tells its parent how
// long it took.
procedure CloseTop(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex: Cardinal; Now: UInt64;
  Exceptional: Boolean);
begin
  Dec(T.Depth);
  var F := FrameAt(H, ThreadIndex, T.Depth);
  var Duration: UInt64 := 0;
  if Now > F.T0 then
    Duration := Now - F.T0;
  if T.Depth > 0 then begin
    var Parent := FrameAt(H, ThreadIndex, T.Depth - 1);
    Parent.Child := Parent.Child + Duration;
  end;
  if Exceptional then
    Inc(T.ExceptionLeaves)
  else
    Inc(T.Leaves);
  if (F.Node = 0) or (F.Flags and TIMING_FRAME_PAUSED <> 0) or (H.Paused <> 0) or (F.Epoch <> H.Epoch) then
    Exit;
  var N := NodeAt(H, F.Node);
  if N.Epoch <> H.Epoch then begin
    N.Calls := 0;
    N.Total := 0;
    N.Self_ := 0;
    N.MinT := High(UInt64);
    N.MaxT := 0;
    N.ExceptionLeaves := 0;
    N.Epoch := H.Epoch;
  end;
  var Own: UInt64 := 0;
  if Duration > F.Child then
    Own := Duration - F.Child;
  Inc(N.Calls);
  N.Total := N.Total + Duration;
  N.Self_ := N.Self_ + Own;
  if Duration < N.MinT then
    N.MinT := Duration;
  if Duration > N.MaxT then
    N.MaxT := Duration;
  if Exceptional then
    Inc(N.ExceptionLeaves);
end;

// The thread's slot for an event, with its guard taken; nil when the event
// records nothing (no arena, no slot, re-entry).
function BeginEvent(out H: PTimingArenaHeader; SiteSP, TrampRet: NativeUInt): PTimingThread;
begin
  Result := nil;
  H := GArena;
  if H = nil then
    Exit;
  var T := FindThread(H);
  if T = nil then
    Exit;
  if (T.InRuntime <> 0) and not RtSeamsForTests.NoReentryGuard then begin
    Inc(H.Reentries);
    Exit;
  end;
  T.InRuntime := 1;
  T.SiteReturn := TrampRet;
  T.SiteSP := SiteSP;
  Result := T;
end;

procedure RtEnter(Id: Cardinal; SiteSP, TrampRet: NativeUInt);
var
  H: PTimingArenaHeader;
begin
  var T := BeginEvent(H, SiteSP, TrampRet);
  if T = nil then
    Exit;
  var ThreadIndex := ThreadIndexOf(H, T);
  // Frames at or above this stack pointer are gone: an exception unwound them.
  if (T.Depth > 0) and not RtSeamsForTests.NoUnwindReconcile then begin
    var Now := RtTicks;
    while (T.Depth > 0) and (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP <= SiteSP) do
      CloseTop(H, T, ThreadIndex, Now, True);
  end;
  if T.Depth >= H.ShadowDepth then begin
    Inc(T.Dropped);
    Inc(H.DroppedDepth);
    T.InRuntime := 0;
    Exit;
  end;
  var Parent := T.RootNode;
  if T.Depth > 0 then
    Parent := FrameAt(H, ThreadIndex, T.Depth - 1).Node;
  var Routine := Id and TIMING_ID_MASK;
  var Node: Cardinal := 0;
  if Parent <> 0 then
    Node := FindOrAddNode(H, Parent, Routine, ThreadIndex);
  var F := FrameAt(H, ThreadIndex, T.Depth);
  F.EntrySP := SiteSP;
  F.Child := 0;
  F.Node := Node;
  F.Routine := Routine;
  F.Epoch := H.Epoch;
  F.Flags := 0;
  F.OriginalReturn := 0;
  if H.Paused <> 0 then
    F.Flags := TIMING_FRAME_PAUSED;
  if (Id and TIMING_ID_REPLACE_RETURN <> 0) and (H.ReturnThunk <> 0) then begin
    F.OriginalReturn := PNativeUInt(SiteSP)^;
    PNativeUInt(SiteSP)^ := NativeUInt(H.ReturnThunk);
    F.Flags := F.Flags or TIMING_FRAME_REPLACED;
  end;
  Inc(T.Depth);
  Inc(T.Enters);
  // The routine's own time starts after the bookkeeping.
  F.T0 := RtTicks;
  T.InRuntime := 0;
end;

procedure RtLeave(Id: Cardinal; SiteSP, TrampRet: NativeUInt);
var
  H: PTimingArenaHeader;
begin
  // The clock is read with the guard taken, as everywhere in the runtime: a
  // thread the debugger stops at the clock is a thread whose events drop.
  var T := BeginEvent(H, SiteSP, TrampRet);
  if T = nil then
    Exit;
  var Now := RtTicks;
  var ThreadIndex := ThreadIndexOf(H, T);
  if RtSeamsForTests.IgnoreStackPointer then begin
    if T.Depth > 0 then
      CloseTop(H, T, ThreadIndex, Now, False);
    T.InRuntime := 0;
    Exit;
  end;
  // Deeper frames still open were unwound by an exception.
  while (not RtSeamsForTests.NoUnwindReconcile) and (T.Depth > 0) and
        (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP < SiteSP) do
    CloseTop(H, T, ThreadIndex, Now, True);
  if (T.Depth > 0) and (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP = SiteSP) then
    CloseTop(H, T, ThreadIndex, Now, False)
  else
    Inc(H.UnmatchedLeaves);
  T.InRuntime := 0;
end;

function RtReturnThunk(ThunkSP: NativeUInt): NativeUInt;
begin
  Result := 0;
  var H := GArena;
  if H = nil then
    Exit;
  var T := FindThread(H);
  if T = nil then begin
    Inc(H.LostReturns);
    Exit;
  end;
  // Not guarded by InRuntime: the program cannot go on without the address.
  var ThreadIndex := ThreadIndexOf(H, T);
  // The returning frame is the shallowest of those below ThunkSP (a `ret N`
  // left the stack pointer N bytes above its slot); the deeper ones were
  // unwound by an exception.
  var Found: Integer := -1;
  var K := Integer(T.Depth) - 1;
  while (K >= 0) and (FrameAt(H, ThreadIndex, Cardinal(K)).EntrySP < ThunkSP) do begin
    Found := K;
    Dec(K);
  end;
  if (Found < 0) or (FrameAt(H, ThreadIndex, Cardinal(Found)).Flags and TIMING_FRAME_REPLACED = 0) then begin
    Inc(H.LostReturns);
    Exit;
  end;
  Result := NativeUInt(FrameAt(H, ThreadIndex, Cardinal(Found)).OriginalReturn);
  var Guarded := T.InRuntime;
  T.InRuntime := 1;
  var Now := RtTicks;
  while Integer(T.Depth) - 1 > Found do
    CloseTop(H, T, ThreadIndex, Now, True);
  CloseTop(H, T, ThreadIndex, Now, False);
  T.InRuntime := Guarded;
end;

function RtAttach(Arena: PTimingArenaHeader): Boolean;
begin
  Result := (Arena <> nil) and (Arena.Magic = TIMING_ARENA_MAGIC) and (Arena.Version = TIMING_ARENA_VERSION);
  if Result then
    GArena := Arena;
end;

end.
