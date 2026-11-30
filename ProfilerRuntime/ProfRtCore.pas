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
// (RtReturnThunk) closes the frame -- passing the routine's exit line first, at
// line level -- and gives the original address back. While it does, the
// thread's slot names that address (TIMING_IN_THUNK), so that a debugger that
// stops the thread there shows the program where it is about to return.
//
// An entry whose id carries TIMING_ID_ENTRY_ADJUSTED was reached from the
// routine's first call, retargeted (a routine without a frame that calls at
// once): the routine's own entry stack pointer is the site's plus the
// routine's EntryAdjust.
//
// Line-level time (increment 15). A LINE event (RtLine) is reached from a site
// in the line's first straight-line block. Each open frame keeps the line it is
// in and since when; a line event in the frame's routine closes that line and
// opens the new one, and the frame's exit (or an exception leave) closes its
// last line. A line's figures, per thread, in a line node: passes; self, the
// time from its event to the next event of the same frame less the time spent
// in timed callees meanwhile; total, the same with the callees, counted only
// for the outermost activation of the line on the thread (a line that recurses
// into its own routine is not counted twice). The record at a routine's first
// byte -- and the last other record before the end of its entry site -- has no
// site of its own: the entry opens it (TTimingRoutineInfo). A line event whose
// routine is not the thread's top frame (no frame was opened for it: deeper
// than the shadow stack, begun before the collection, a finally block run by
// the system unwinder) counts the pass and no time.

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
    /// <summary>A line's total adds every activation, the inner ones of a
    /// recursion too.</summary>
    LineTotalEveryActivation: Boolean;
    /// <summary>A line's self keeps the time of timed callees.</summary>
    LineSelfKeepsCallees: Boolean;
    /// <summary>A frame closes without closing its open line.</summary>
    NoLineCloseAtExit: Boolean;
    /// <summary>A line event counts against the top frame whatever its routine.</summary>
    LineIgnoresRoutine: Boolean;
    /// <summary>The thunk closes a frame without passing its routine's exit
    /// line.</summary>
    NoThunkExitLine: Boolean;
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

/// <summary>A line site was reached.</summary>
/// <param name="Id">The line, and TIMING_LINE_RETARGETED.</param>
/// <param name="SiteSP">The stack pointer at the site's payload.</param>
/// <param name="TrampRet">The return address into the trampoline.</param>
procedure RtLine(Id: Cardinal; SiteSP, TrampRet: NativeUInt);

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
  HASH_MULTIPLIER = TIMING_HASH_MULTIPLIER;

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

// The debugger's entry for a routine; nil when there is none.
function RoutineInfoAt(H: PTimingArenaHeader; Routine: Cardinal): PTimingRoutineInfo; inline;
begin
  Result := nil;
  if (H.RoutineInfoOffset <> 0) and (Routine < H.RoutineCapacity) then
    Result := PTimingRoutineInfo(PByte(H) + H.RoutineInfoOffset + NativeUInt(Routine) * SizeOf(TTimingRoutineInfo));
end;

// The routine a line belongs to; 0 when the table does not say.
function LineRoutineOf(H: PTimingArenaHeader; Line: Cardinal): Cardinal; inline;
begin
  Result := 0;
  if (H.LineRoutinesOffset <> 0) and (Line < H.LineCapacity) then
    Result := PCardinalArray(PByte(H) + H.LineRoutinesOffset)[Line];
end;

// What a node recorded belongs to an earlier clear: it starts again from zero.
// The open activations of a line node are not figures and stay.
procedure ResetIfStale(H: PTimingArenaHeader; N: PTimingNode); inline;
begin
  if N.Epoch = H.Epoch then
    Exit;
  N.Calls := 0;
  N.Total := 0;
  N.Self_ := 0;
  N.MinT := High(UInt64);
  N.MaxT := 0;
  N.ExceptionLeaves := 0;
  N.Epoch := H.Epoch;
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

// The node of (Parent, Routine): found, or claimed with Depth and published in
// the hash. Two threads never look for the same key (a parent belongs to one
// thread), so a slot taken under us by another thread is another key: probing
// goes on.
function FindOrAddNode(H: PTimingArenaHeader; Parent, Routine, ThreadIndex, Depth: Cardinal): Cardinal;
begin
  var Slots := PCardinalArray(PByte(H) + H.NodeHashOffset);
  var Mask := H.NodeHashMask;
  var I := ((Parent * HASH_MULTIPLIER) xor (Routine * 40503)) and Mask;
  var Mine: Cardinal := 0;
  for var Probe := 0 to Mask do begin
    var V := Slots[I];
    if V = 0 then begin
      if Mine = 0 then begin
        Mine := ClaimNode(H, Parent, Routine, ThreadIndex, Depth);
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

// A pass of a line on the thread: the line's node, found or claimed, with the
// pass counted unless the collection is paused; 0 when there is no node.
function LinePass(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex, Line: Cardinal): Cardinal;
begin
  Result := 0;
  if (Line = 0) or (T.RootNode = 0) then
    Exit;
  Result := FindOrAddNode(H, T.RootNode, TIMING_LINE_NODE or Line, ThreadIndex, 0);
  if (Result = 0) or (H.Paused <> 0) then
    Exit;
  var N := NodeAt(H, Result);
  ResetIfStale(H, N);
  Inc(N.Calls);
end;

// Opens a line in a frame at Now: a pass, and the line's activation begins.
procedure OpenLine(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex: Cardinal; F: PTimingFrame;
  Line: Cardinal; Now: UInt64);
begin
  F.LineNode := LinePass(H, T, ThreadIndex, Line);
  if F.LineNode = 0 then
    Exit;
  Inc(NodeAt(H, F.LineNode).Depth);
  F.LineT0 := Now;
  F.LineChild := 0;
  F.LineEpoch := H.Epoch;
  F.Flags := F.Flags and not Cardinal(TIMING_FRAME_LINE_PAUSED);
  if H.Paused <> 0 then
    F.Flags := F.Flags or TIMING_FRAME_LINE_PAUSED;
end;

// Closes the frame's open line at Now: its self (less the time of timed
// callees) and, for the outermost activation of the line on the thread, its
// total. A line opened while paused, or before the last clear, records
// nothing.
procedure CloseLine(H: PTimingArenaHeader; F: PTimingFrame; Now: UInt64; Exceptional: Boolean);
begin
  var Index := F.LineNode;
  if Index = 0 then
    Exit;
  F.LineNode := 0;
  var N := NodeAt(H, Index);
  if N.Depth > 0 then
    Dec(N.Depth);
  if (F.Flags and TIMING_FRAME_LINE_PAUSED <> 0) or (H.Paused <> 0) or (F.LineEpoch <> H.Epoch) then
    Exit;
  ResetIfStale(H, N);
  var Duration: UInt64 := 0;
  if Now > F.LineT0 then
    Duration := Now - F.LineT0;
  var Own := Duration;
  if not RtSeamsForTests.LineSelfKeepsCallees then begin
    Own := 0;
    if Duration > F.LineChild then
      Own := Duration - F.LineChild;
  end;
  N.Self_ := N.Self_ + Own;
  if (N.Depth = 0) or RtSeamsForTests.LineTotalEveryActivation then
    N.Total := N.Total + Duration;
  if Exceptional then
    Inc(N.ExceptionLeaves);
end;

// Closes the thread's top frame at Now, and its open line. A frame opened
// while paused, or before the last clear, records nothing; every frame tells
// its parent, and the parent's open line, how long it took.
procedure CloseTop(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex: Cardinal; Now: UInt64;
  Exceptional: Boolean);
begin
  Dec(T.Depth);
  var F := FrameAt(H, ThreadIndex, T.Depth);
  if not RtSeamsForTests.NoLineCloseAtExit then
    CloseLine(H, F, Now, Exceptional);
  var Duration: UInt64 := 0;
  if Now > F.T0 then
    Duration := Now - F.T0;
  if T.Depth > 0 then begin
    var Parent := FrameAt(H, ThreadIndex, T.Depth - 1);
    Parent.Child := Parent.Child + Duration;
    Parent.LineChild := Parent.LineChild + Duration;
  end;
  if Exceptional then
    Inc(T.ExceptionLeaves)
  else
    Inc(T.Leaves);
  if (F.Node = 0) or (F.Flags and TIMING_FRAME_PAUSED <> 0) or (H.Paused <> 0) or (F.Epoch <> H.Epoch) then
    Exit;
  var N := NodeAt(H, F.Node);
  ResetIfStale(H, N);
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
  // Where the program stands, written before the guard says it can be read.
  T.SiteReturn := TrampRet;
  T.SiteSP := SiteSP;
  T.InRuntime := TIMING_IN_EVENT;
  Result := T;
end;

// The lines the entry opens: the record at the routine's first byte, then the
// last other record before the end of the entry site (each a pass; the first
// closed at once).
procedure OpenEntryLines(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex: Cardinal; F: PTimingFrame;
  Info: PTimingRoutineInfo);
begin
  if (Info = nil) or (Info.EntryLine = 0) then
    Exit;
  OpenLine(H, T, ThreadIndex, F, Info.EntryLine, 0);
  if Info.SpanLine = 0 then
    Exit;
  CloseLine(H, F, 0, False);
  OpenLine(H, T, ThreadIndex, F, Info.SpanLine, 0);
end;

procedure RtEnter(Id: Cardinal; SiteSP, TrampRet: NativeUInt);
var
  H: PTimingArenaHeader;
begin
  var T := BeginEvent(H, SiteSP, TrampRet);
  if T = nil then
    Exit;
  var ThreadIndex := ThreadIndexOf(H, T);
  var Routine := Id and TIMING_ID_MASK;
  var Info := RoutineInfoAt(H, Routine);
  // The routine's stack pointer at entry: the address of its return address.
  var EntrySP := SiteSP;
  if (Id and TIMING_ID_ENTRY_ADJUSTED <> 0) and (Info <> nil) then
    EntrySP := SiteSP + Info.EntryAdjust;
  // Frames at or above this stack pointer are gone: an exception unwound them.
  if (T.Depth > 0) and not RtSeamsForTests.NoUnwindReconcile then begin
    var Now := RtTicks;
    while (T.Depth > 0) and (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP <= EntrySP) do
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
  var Node: Cardinal := 0;
  if Parent <> 0 then
    Node := FindOrAddNode(H, Parent, Routine, ThreadIndex, NodeAt(H, Parent).Depth + 1);
  var F := FrameAt(H, ThreadIndex, T.Depth);
  F.EntrySP := EntrySP;
  F.Child := 0;
  F.Node := Node;
  F.Routine := Routine;
  F.Epoch := H.Epoch;
  F.Flags := 0;
  F.OriginalReturn := 0;
  F.LineNode := 0;
  if H.Paused <> 0 then
    F.Flags := TIMING_FRAME_PAUSED;
  if (Id and TIMING_ID_REPLACE_RETURN <> 0) and (H.ReturnThunk <> 0) then begin
    F.OriginalReturn := PNativeUInt(EntrySP)^;
    PNativeUInt(EntrySP)^ := NativeUInt(H.ReturnThunk);
    F.Flags := F.Flags or TIMING_FRAME_REPLACED;
  end;
  OpenEntryLines(H, T, ThreadIndex, F, Info);
  Inc(T.Depth);
  Inc(T.Enters);
  // The routine's own time, and its first line's, start after the bookkeeping.
  F.T0 := RtTicks;
  F.LineT0 := F.T0;
  T.InRuntime := 0;
end;

// The frame a line event belongs to: the thread's top frame, when it is a
// frame of the line's routine; nil otherwise.
function LineFrame(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex, Line: Cardinal): PTimingFrame;
begin
  Result := nil;
  if T.Depth = 0 then
    Exit;
  var Top := FrameAt(H, ThreadIndex, T.Depth - 1);
  if RtSeamsForTests.LineIgnoresRoutine or (LineRoutineOf(H, Line) = Top.Routine) then
    Result := Top;
end;

procedure RtLine(Id: Cardinal; SiteSP, TrampRet: NativeUInt);
var
  H: PTimingArenaHeader;
begin
  var T := BeginEvent(H, SiteSP, TrampRet);
  if T = nil then
    Exit;
  var Now := RtTicks;
  var ThreadIndex := ThreadIndexOf(H, T);
  // A retargeted call has pushed its return address.
  var ProgramSP := SiteSP;
  if Id and TIMING_LINE_RETARGETED <> 0 then
    ProgramSP := SiteSP + SizeOf(NativeUInt);
  var Line := Id and TIMING_LINE_ID_MASK;
  // Callees an exception unwound past their exits.
  while (not RtSeamsForTests.NoUnwindReconcile) and (T.Depth > 0) and
        (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP < ProgramSP) do
    CloseTop(H, T, ThreadIndex, Now, True);
  var F := LineFrame(H, T, ThreadIndex, Line);
  if F = nil then begin
    Inc(H.LinesOutsideFrame);
    LinePass(H, T, ThreadIndex, Line);
    T.InRuntime := 0;
    Exit;
  end;
  CloseLine(H, F, Now, False);
  OpenLine(H, T, ThreadIndex, F, Line, 0);
  // The line's own time starts after the bookkeeping.
  F.LineT0 := RtTicks;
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
  if (T.Depth = 0) or (FrameAt(H, ThreadIndex, T.Depth - 1).EntrySP <> SiteSP) then begin
    Inc(H.UnmatchedLeaves);
    T.InRuntime := 0;
    Exit;
  end;
  // The line of the epilogue (the routine's `end`): a pass, closed with the frame.
  if Id and TIMING_EXIT_LINE <> 0 then begin
    var F := FrameAt(H, ThreadIndex, T.Depth - 1);
    CloseLine(H, F, Now, False);
    OpenLine(H, T, ThreadIndex, F, Id and TIMING_LINE_ID_MASK, Now);
  end;
  CloseTop(H, T, ThreadIndex, Now, False);
  T.InRuntime := 0;
end;

// The line a routine whose return address was replaced passes as it returns
// (its `end`, which has no site of its own): a pass, closed with the frame at
// once, as an exit site's line is.
procedure PassThunkExitLine(H: PTimingArenaHeader; T: PTimingThread; ThreadIndex: Cardinal; F: PTimingFrame;
  Now: UInt64);
begin
  if RtSeamsForTests.NoThunkExitLine then
    Exit;
  var Info := RoutineInfoAt(H, F.Routine);
  if (Info = nil) or (Info.ExitLine = 0) then
    Exit;
  CloseLine(H, F, Now, False);
  OpenLine(H, T, ThreadIndex, F, Info.ExitLine, Now);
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
  var F := FrameAt(H, ThreadIndex, Cardinal(Found));
  Result := NativeUInt(F.OriginalReturn);
  // While the frames close, the slot says where the program stands: at its
  // own return address, with the stack pointer the routine's ret left. A thread
  // the debugger stops in here is shown there (TIMING_IN_THUNK).
  var Guarded := T.InRuntime;
  var GuardedReturn := T.SiteReturn;
  var GuardedSP := T.SiteSP;
  T.SiteReturn := Result;
  T.SiteSP := ThunkSP;
  T.InRuntime := TIMING_IN_THUNK;
  var Now := RtTicks;
  while Integer(T.Depth) - 1 > Found do
    CloseTop(H, T, ThreadIndex, Now, True);
  PassThunkExitLine(H, T, ThreadIndex, F, Now);
  CloseTop(H, T, ThreadIndex, Now, False);
  T.InRuntime := Guarded;
  T.SiteReturn := GuardedReturn;
  T.SiteSP := GuardedSP;
end;

function RtAttach(Arena: PTimingArenaHeader): Boolean;
begin
  Result := (Arena <> nil) and (Arena.Magic = TIMING_ARENA_MAGIC) and (Arena.Version = TIMING_ARENA_VERSION);
  if Result then
    GArena := Arena;
end;

end.
