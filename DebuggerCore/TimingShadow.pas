unit TimingShadow;

// What the debugger reads of a thread's shadow stack in the timing arena
// (TimingArena.pas; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing").
//
// On x86 the runtime times some routines by replacing their return address
// with the address of its return thunk (ProfRtStubs.pas): the stack slot that
// held the program's return address holds the thunk's while the routine runs,
// and the original is in the routine's shadow frame (OriginalReturn, flag
// TIMING_FRAME_REPLACED). A walker that reads the slot reads the thunk. These
// functions give the program's address back, from the arena:
//
//   * TimingReplacedReturn: the frame whose entry stack pointer is the slot;
//   * TimingThunkReturn: for a thread standing at the thunk's first instruction
//     (the routine's ret has run), the frame the thunk is about to close -- the
//     same rule the runtime applies (RtReturnThunk).
//
// The arena is read through a callback, by offset, so the same code serves the
// engine on its pump thread, the sampler on its own thread and the tests over
// an arena in their own memory. Nothing here writes. A read that fails, a
// header this unit does not know, a thread with no live slot: False, and the
// caller keeps what it had.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  TimingArena;

type
  /// <summary>Reads <c>Size</c> bytes of the arena at <c>Offset</c> from its
  /// start; False unless all of them were read.</summary>
  TTimingArenaRead = reference to function(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean;

/// <summary>The live slot of a thread, found through the arena's thread
/// hash.</summary>
/// <param name="Read">Reads the arena.</param>
/// <param name="Header">The arena's header, as read.</param>
/// <param name="ThreadId">The thread.</param>
/// <param name="Index">Its slot's index.</param>
/// <param name="Thread">Its slot.</param>
/// <returns>False when the thread has no live slot or a read failed.</returns>
function FindTimingThread(const Read: TTimingArenaRead; const Header: TTimingArenaHeader; ThreadId: Cardinal;
  out Index: Cardinal; out Thread: TTimingThread): Boolean;

/// <summary>The program's return address of a frame whose return address the
/// runtime replaced with its thunk.</summary>
/// <param name="Read">Reads the arena.</param>
/// <param name="ThreadId">The thread whose stack holds the slot.</param>
/// <param name="SlotVA">The stack slot the thunk's address was read from: the
/// routine's stack pointer at entry.</param>
/// <param name="ReturnAddress">The address the runtime saved.</param>
/// <returns>False when no open frame of the thread has its return address
/// replaced at that slot.</returns>
function TimingReplacedReturn(const Read: TTimingArenaRead; ThreadId: Cardinal; SlotVA: UInt64;
  out ReturnAddress: UInt64): Boolean;

/// <summary>x86: where the thunk returns a thread that stands at its first
/// instruction: the original return address of the shallowest open frame whose
/// entry stack pointer is below the thread's stack pointer (deeper ones were
/// left by an exception), as the runtime itself finds it.</summary>
/// <param name="Read">Reads the arena.</param>
/// <param name="ThreadId">The thread.</param>
/// <param name="ThunkSP">The thread's stack pointer: what the routine's
/// <c>ret</c> left.</param>
/// <param name="ReturnAddress">The address the thunk will return to.</param>
/// <returns>False when that frame is not one whose return address was
/// replaced.</returns>
function TimingThunkReturn(const Read: TTimingArenaRead; ThreadId: Cardinal; ThunkSP: UInt64;
  out ReturnAddress: UInt64): Boolean;

implementation

const
  // A thread hash longer than this is not probed further: the arena's are a
  // few thousand slots.
  MAX_THREAD_PROBES = 65536;
  // More open frames than any arena the debugger allocates (512): a header the
  // program overwrote, not a stack to read.
  MAX_FRAMES_READ = 4096;

function ReadHeader(const Read: TTimingArenaRead; out Header: TTimingArenaHeader): Boolean;
begin
  Result := Read(0, @Header, SizeOf(Header)) and (Header.Magic = TIMING_ARENA_MAGIC) and
    (Header.Version = TIMING_ARENA_VERSION) and (Header.ShadowDepth > 0) and (Header.MaxThreads > 0);
end;

function FindTimingThread(const Read: TTimingArenaRead; const Header: TTimingArenaHeader; ThreadId: Cardinal;
  out Index: Cardinal; out Thread: TTimingThread): Boolean;
begin
  Index := 0;
  Thread := Default(TTimingThread);
  var Mask := Header.ThreadHashMask;
  {$IFOPT Q+}{$DEFINE TSH_RESTORE_Q}{$Q-}{$ENDIF}
  var Slot := ((ThreadId shr 2) * TIMING_HASH_MULTIPLIER) and Mask;
  {$IFDEF TSH_RESTORE_Q}{$Q+}{$UNDEF TSH_RESTORE_Q}{$ENDIF}
  var Probes: UInt64 := UInt64(Mask) + 1;
  if Probes > MAX_THREAD_PROBES then
    Probes := MAX_THREAD_PROBES;
  while Probes > 0 do begin
    Dec(Probes);
    var Value: Cardinal;
    if not Read(UInt64(Header.ThreadHashOffset) + UInt64(Slot) * SizeOf(Cardinal), @Value, SizeOf(Value)) then
      Exit(False);
    if Value = 0 then
      Exit(False);
    if Value <= Header.MaxThreads then begin
      var Candidate: TTimingThread;
      if not Read(UInt64(Header.ThreadsOffset) + UInt64(Value - 1) * SizeOf(TTimingThread), @Candidate,
           SizeOf(Candidate)) then
        Exit(False);
      if (Candidate.Tid = ThreadId) and (Candidate.State = TIMING_THREAD_LIVE) then begin
        Index := Value - 1;
        Thread := Candidate;
        Exit(True);
      end;
    end;
    Slot := Cardinal((UInt64(Slot) + 1) and Mask);
  end;
  Result := False;
end;

// The open frames of a thread, outermost first.
function ReadOpenFrames(const Read: TTimingArenaRead; ThreadId: Cardinal; out Frames: TArray<TTimingFrame>): Boolean;
begin
  Frames := nil;
  var Header: TTimingArenaHeader;
  if not ReadHeader(Read, Header) then
    Exit(False);
  var Index: Cardinal;
  var Thread: TTimingThread;
  if not FindTimingThread(Read, Header, ThreadId, Index, Thread) then
    Exit(False);
  var Depth := Thread.Depth;
  if Depth > Header.ShadowDepth then
    Depth := Header.ShadowDepth;
  if (Depth = 0) or (Depth > MAX_FRAMES_READ) then
    Exit(False);
  SetLength(Frames, Depth);
  var At := UInt64(Header.ShadowOffset) + UInt64(Index) * Header.ShadowDepth * SizeOf(TTimingFrame);
  Result := Read(At, @Frames[0], NativeUInt(Depth) * SizeOf(TTimingFrame));
  if not Result then
    Frames := nil;
end;

function IsReplaced(const Frame: TTimingFrame): Boolean;
begin
  Result := (Frame.Flags and TIMING_FRAME_REPLACED) <> 0;
end;

function TimingReplacedReturn(const Read: TTimingArenaRead; ThreadId: Cardinal; SlotVA: UInt64;
  out ReturnAddress: UInt64): Boolean;
begin
  ReturnAddress := 0;
  var Frames: TArray<TTimingFrame>;
  if not ReadOpenFrames(Read, ThreadId, Frames) then
    Exit(False);
  for var K := High(Frames) downto 0 do
    if (Frames[K].EntrySP = SlotVA) and IsReplaced(Frames[K]) then begin
      ReturnAddress := Frames[K].OriginalReturn;
      Exit(ReturnAddress <> 0);
    end;
  Result := False;
end;

function TimingThunkReturn(const Read: TTimingArenaRead; ThreadId: Cardinal; ThunkSP: UInt64;
  out ReturnAddress: UInt64): Boolean;
begin
  ReturnAddress := 0;
  var Frames: TArray<TTimingFrame>;
  if not ReadOpenFrames(Read, ThreadId, Frames) then
    Exit(False);
  var Found := -1;
  var K := High(Frames);
  while (K >= 0) and (Frames[K].EntrySP < ThunkSP) do begin
    Found := K;
    Dec(K);
  end;
  if (Found < 0) or not IsReplaced(Frames[Found]) then
    Exit(False);
  ReturnAddress := Frames[Found].OriginalReturn;
  Result := ReturnAddress <> 0;
end;

end.
