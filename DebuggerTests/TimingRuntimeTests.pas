unit TimingRuntimeTests;

// The logic of the timing runtime (ProfilerRuntime\ProfRtCore.pas) exercised
// in-process: the same unit the runtime DLL is built from, on an arena of the
// test's own, called with stack pointers the test makes up
// (docs/PROFILER_COVERAGE_PLAN.md, "The runtime in the target", increment 14;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Routine timing").
//
// Every rule a test pins has its negative control inside the test: the same
// sequence with the rule taken away through RtSeamsForTests must fail the
// check. The live runs, with the DLL in a program, are in TimingProfilerTests.pas.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TTimingRuntimeTests = class
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
    // A routine called twice from another: one node under the caller's, two
    // calls; the caller one call, its total holding the callee's.
    [Test] procedure NestedCalls_MakeOneNodePerCallPath;
    // A ret whose stack pointer is not the one the frame was entered with (an
    // x64 funclet's, an x86 finally block's) does not close the frame.
    // Control: closing the top frame at any exit closes it there.
    [Test] procedure ARetWithAnotherStackPointer_DoesNotCloseTheFrame;
    // Frames an exception unwound past their exits are closed as exception
    // leaves by the next exit, or the next entry, of the thread. Control:
    // without that reconciliation they stay open and nothing is counted.
    [Test] procedure FramesAnExceptionUnwound_AreClosedAsExceptionLeaves;
    // Recursion: each level a node of its own under the one before.
    [Test] procedure Recursion_EachLevelIsANodeUnderThePrevious;
    // A thread already inside the runtime records nothing. Control: without
    // the guard, the event is recorded over the half-made state.
    [Test] procedure ReentryFromInsideTheRuntime_IsDropped;
    // x86: an entry that replaces the return address leaves the thunk's
    // address in the slot; the thunk gets the original back, after a `ret N`
    // too, and closes the frame (and a deeper one an exception left).
    [Test] procedure ReplacedReturnAddress_ComesBackThroughTheThunk;
    // Two threads: two slots, two roots, no node shared.
    [Test] procedure TwoThreads_HaveASlotAndARootEach;
    // Paused: exits record nothing. A clear (a new epoch): what was recorded
    // before reads as nothing, and an activation begun before it is not
    // recorded when it ends.
    [Test] procedure PauseAndClear_RecordNothingOfWhatTheyExclude;

    // Line-level time (increment 15). A line that calls a timed routine: its
    // total holds the callee's time, its self does not. Control: self that
    // keeps the callees' time equals the total.
    [Test] procedure LineSelf_LeavesOutTimedCallees_TotalKeepsThem;
    // A line that recurses into its own routine: three passes, and a total
    // that counts the outermost activation only, so it is not above the
    // routine's own outermost total. Control: a total of every activation is.
    [Test] procedure ALineThatRecurses_CountsItsOutermostActivationOnce;
    // A frame's open line is closed with the frame: at its exit, and at an
    // exception leave (closed by the next event of an outer frame). Control:
    // frames closed without their line leave both lines with no time.
    [Test] procedure TheLastLine_ClosesAtTheExit_AndAtAnExceptionLeave;
    // A line event of a routine that is not the thread's top frame (a finally
    // block the system unwinder runs, a routine begun before the collection)
    // counts its pass and no time, and leaves the top frame's line open.
    // Control: taken against the top frame, it cuts that line short.
    [Test] procedure ALineOfAnotherRoutine_CountsAPassAndNoTime;
    // The entry opens the routine's first line and the last other one inside
    // its span; an entry on a call (x64, a routine without a frame that calls
    // at once) finds the routine's stack pointer through its EntryAdjust; an
    // exit with a line records that line's pass. Control: without the
    // adjustment the exit finds no frame of its own.
    [Test] procedure EntryLines_TheEntryOnACall_AndTheExitLine;

    // The Win32 remainder. x86, line level: a routine whose return address is
    // replaced passes its exit line (its `end`, which has no site) as the thunk
    // closes it -- one pass, inside the frame -- and the thread's slot is left
    // as it was. Control: a thunk that does not pass it.
    [Test] procedure TheThunk_PassesTheExitLine;
    // x86: an entry on a call (a routine without a frame that calls at once)
    // whose return address is replaced: the routine's own slot, the site's
    // stack pointer plus EntryAdjust, holds the thunk, the call's return
    // address is untouched, and the thunk gives the routine's back. Control:
    // EntryAdjust 0 replaces the call's return address instead.
    [Test] procedure AnEntryOnACall_WithItsReturnReplaced_ReplacesTheRoutinesOwnSlot;
    // What the debugger reads of the arena (TimingShadow.pas): the program's
    // return address of a replaced frame, by its slot and by the stack pointer
    // the routine's ret leaves; nothing for a frame not replaced, another slot
    // or another thread (the controls).
    [Test] procedure TheDebuggersReader_GivesTheReplacedReturnAddressBack;
  end;

implementation

uses
  System.SysUtils, System.Classes, Winapi.Windows,
  TimingArena, ProfRtCore, TimingShadow;

const
  MAX_THREADS = 8;
  SHADOW_DEPTH = 64;
  NODE_CAPACITY = 1024;
  HASH_SLOTS = 2048;
  THREAD_SLOTS = 32;
  ROUTINE_CAPACITY = 64;
  LINE_CAPACITY = 64;
  ID_A = 1;
  ID_B = 2;
  ID_C = 3;
  FAKE_THUNK = $5A5A;

var
  GArenaMemory: Pointer;

function Arena: PTimingArenaHeader;
begin
  Result := PTimingArenaHeader(GArenaMemory);
end;

procedure NewArena;
begin
  if GArenaMemory <> nil then
    VirtualFree(GArenaMemory, 0, MEM_RELEASE);
  var Size := TimingArenaSize(MAX_THREADS, SHADOW_DEPTH, NODE_CAPACITY, HASH_SLOTS, THREAD_SLOTS, ROUTINE_CAPACITY,
    LINE_CAPACITY);
  GArenaMemory := VirtualAlloc(nil, NativeUInt(Size), MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  Assert.IsNotNull(GArenaMemory, 'no memory for the arena');
  InitTimingArenaHeader(Arena^, MAX_THREADS, SHADOW_DEPTH, NODE_CAPACITY, HASH_SLOTS, THREAD_SLOTS, ROUTINE_CAPACITY,
    LINE_CAPACITY);
  Arena.ReturnThunk := FAKE_THUNK;
  Assert.IsTrue(RtAttach(Arena), 'the runtime refused the arena');
end;

// The debugger's tables: the routine a line belongs to, a routine's entry.
procedure SetLineRoutine(Line, Routine: Cardinal);
begin
  PCardinal(PByte(Arena) + Arena.LineRoutinesOffset + NativeUInt(Line) * SizeOf(Cardinal))^ := Routine;
end;

function RoutineInfo(Routine: Cardinal): PTimingRoutineInfo;
begin
  Result := PTimingRoutineInfo(PByte(Arena) + Arena.RoutineInfoOffset + NativeUInt(Routine) *
    SizeOf(TTimingRoutineInfo));
end;

function NodeAt(Index: Cardinal): PTimingNode;
begin
  Result := PTimingNode(PByte(Arena) + Arena.NodesOffset + NativeUInt(Index) * SizeOf(TTimingNode));
end;

function ThreadAt(Index: Cardinal): PTimingThread;
begin
  Result := PTimingThread(PByte(Arena) + Arena.ThreadsOffset + NativeUInt(Index) * SizeOf(TTimingThread));
end;

// The node of a routine under a parent (0: under any parent); 0 when none.
function NodeOf(Routine: Cardinal; Parent: Cardinal = 0): Cardinal;
begin
  for var I := 1 to Arena.NodeCount - 1 do begin
    var N := NodeAt(I);
    if (N.Routine = Routine) and ((Parent = 0) or (N.Parent = Parent)) then
      Exit(I);
  end;
  Result := 0;
end;

function CallsOf(Node: Cardinal): UInt64;
begin
  Result := 0;
  if Node <> 0 then
    Result := NodeAt(Node).Calls;
end;

function ExceptionLeavesOf(Node: Cardinal): Cardinal;
begin
  Result := 0;
  if Node <> 0 then
    Result := NodeAt(Node).ExceptionLeaves;
end;

function MyThread: PTimingThread;
begin
  for var I := 0 to Integer(Arena.ThreadCount) - 1 do
    if ThreadAt(I).Tid = GetCurrentThreadId then
      Exit(ThreadAt(I));
  Result := nil;
end;

// The figures of a line on this thread; zeros when it has no node.
function LineFigures(Line: Cardinal): TTimingNode;
begin
  Result := Default(TTimingNode);
  var Index := NodeOf(TIMING_LINE_NODE or Line);
  if Index <> 0 then
    Result := NodeAt(Index)^;
end;

procedure Spin;
begin
  var Until_ := RtTicks + 2000;
  while RtTicks < Until_ do
    ;
end;

{ TTimingRuntimeTests }

procedure TTimingRuntimeTests.Setup;
begin
  RtSeamsForTests := Default(TRtSeams);
  NewArena;
end;

procedure TTimingRuntimeTests.TearDown;
begin
  RtSeamsForTests := Default(TRtSeams);
  GArena := nil;
  if GArenaMemory <> nil then
    VirtualFree(GArenaMemory, 0, MEM_RELEASE);
  GArenaMemory := nil;
end;

procedure TTimingRuntimeTests.NestedCalls_MakeOneNodePerCallPath;
begin
  RtEnter(ID_A, 10000, 0);
  RtEnter(ID_B, 9000, 0);
  Spin;
  RtLeave(ID_B, 9000, 0);
  RtEnter(ID_B, 9000, 0);
  Spin;
  RtLeave(ID_B, 9000, 0);
  RtLeave(ID_A, 10000, 0);
  var A := NodeOf(ID_A);
  var B := NodeOf(ID_B, A);
  Assert.AreEqual<UInt64>(1, CallsOf(A), 'calls of A');
  Assert.AreEqual<UInt64>(2, CallsOf(B), 'calls of B under A');
  Assert.IsTrue(NodeAt(A).Total >= NodeAt(B).Total, 'A''s total holds B''s');
  Assert.IsTrue(NodeAt(A).Self_ < NodeAt(A).Total, 'A''s self leaves B''s time out');
  Assert.AreEqual<UInt32>(0, MyThread.Depth, 'every frame closed');
end;

procedure TTimingRuntimeTests.ARetWithAnotherStackPointer_DoesNotCloseTheFrame;

  // A enters at 10000; a ret at 9960 (a finally block's, a funclet's) is
  // reached; then A's own exit. A must be closed once, by its own exit.
  function Run: string;
  begin
    NewArena;
    RtEnter(ID_A, 10000, 0);
    RtLeave(ID_A, 9960, 0);
    var Open := MyThread.Depth;
    RtLeave(ID_A, 10000, 0);
    Result := '';
    if Open <> 1 then
      Result := Format('the frame was closed by the inner ret (depth %d after it)', [Open]);
    if Arena.UnmatchedLeaves <> 1 then
      Result := Result + Format('; %d exits without a frame, expected 1', [Arena.UnmatchedLeaves]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.IgnoreStackPointer := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: closing the top frame at any exit must fail the check');
end;

procedure TTimingRuntimeTests.FramesAnExceptionUnwound_AreClosedAsExceptionLeaves;

  // A -> B -> C, an exception unwinds B and C, A exits. Then A -> B, an
  // exception unwinds B, and A calls C at B's depth.
  function Run: string;
  begin
    NewArena;
    RtEnter(ID_A, 10000, 0);
    RtEnter(ID_B, 9000, 0);
    RtEnter(ID_C, 8000, 0);
    RtLeave(ID_A, 10000, 0);
    var A := NodeOf(ID_A);
    var B := NodeOf(ID_B, A);
    var C := NodeOf(ID_C, B);
    Result := '';
    if (CallsOf(A) <> 1) or (ExceptionLeavesOf(A) <> 0) then
      Result := Result + 'A not closed by its own exit; ';
    if (CallsOf(B) <> 1) or (ExceptionLeavesOf(B) <> 1) then
      Result := Result + 'B not closed as an exception leave by A''s exit; ';
    if (CallsOf(C) <> 1) or (ExceptionLeavesOf(C) <> 1) then
      Result := Result + 'C not closed as an exception leave by A''s exit; ';
    RtEnter(ID_A, 10000, 0);
    RtEnter(ID_B, 9000, 0);
    RtEnter(ID_C, 9000, 0);
    if ExceptionLeavesOf(B) <> 2 then
      Result := Result + 'B not closed by the entry of a routine at its own depth; ';
    if NodeOf(ID_C, A) = 0 then
      Result := Result + 'C entered after the unwind is not a callee of A; ';
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.NoUnwindReconcile := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: without the reconciliation the check must fail');
end;

procedure TTimingRuntimeTests.Recursion_EachLevelIsANodeUnderThePrevious;
begin
  RtEnter(ID_A, 10000, 0);
  RtEnter(ID_A, 9000, 0);
  RtEnter(ID_A, 8000, 0);
  RtLeave(ID_A, 8000, 0);
  RtLeave(ID_A, 9000, 0);
  RtLeave(ID_A, 10000, 0);
  var Level1 := NodeOf(ID_A, MyThread.RootNode);
  var Level2 := NodeOf(ID_A, Level1);
  var Level3 := NodeOf(ID_A, Level2);
  Assert.IsTrue((Level1 <> 0) and (Level2 <> 0) and (Level3 <> 0), 'three levels, each under the previous');
  Assert.AreEqual<UInt64>(1, CallsOf(Level3), 'the innermost level once');
  Assert.AreEqual<UInt32>(3, NodeAt(Level3).Depth, 'its depth');
  Assert.IsTrue(NodeAt(Level1).Total >= NodeAt(Level2).Total, 'an outer activation holds the inner ones');
end;

procedure TTimingRuntimeTests.ReentryFromInsideTheRuntime_IsDropped;

  function Run: string;
  begin
    NewArena;
    RtEnter(ID_A, 10000, 0);
    // A thread the debugger stopped inside the runtime, made to run code.
    MyThread.InRuntime := 1;
    RtEnter(ID_B, 9000, 0);
    RtLeave(ID_B, 9000, 0);
    MyThread.InRuntime := 0;
    RtLeave(ID_A, 10000, 0);
    Result := '';
    if NodeOf(ID_B) <> 0 then
      Result := 'the call made inside the runtime was recorded; ';
    if Arena.Reentries <> 2 then
      Result := Result + Format('%d re-entries counted, expected 2', [Arena.Reentries]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the guard');
  RtSeamsForTests.NoReentryGuard := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: without the guard the check must fail');
end;

procedure TTimingRuntimeTests.ReplacedReturnAddress_ComesBackThroughTheThunk;
const
  ORIGINAL = $12345678;
  ARGUMENT_BYTES = 8;
var
  Stack: array[0..15] of NativeUInt;
begin
  FillChar(Stack, SizeOf(Stack), 0);
  var Slot := NativeUInt(@Stack[8]);
  Stack[8] := ORIGINAL;
  RtEnter(ID_A or TIMING_ID_REPLACE_RETURN, Slot, 0);
  Assert.AreEqual<NativeUInt>(FAKE_THUNK, Stack[8], 'the return address is the thunk''s');
  // A deeper frame an exception left open.
  RtEnter(ID_B, Slot - 64, 0);
  // `ret 8`: the stack pointer is above the slot and the arguments.
  var Back := RtReturnThunk(Slot + SizeOf(NativeUInt) + ARGUMENT_BYTES);
  Assert.AreEqual<NativeUInt>(ORIGINAL, Back, 'the thunk gives the original return address back');
  var A := NodeOf(ID_A);
  Assert.AreEqual<UInt64>(1, CallsOf(A), 'A closed');
  Assert.AreEqual<Cardinal>(0, ExceptionLeavesOf(A), 'A left normally');
  Assert.AreEqual<Cardinal>(1, ExceptionLeavesOf(NodeOf(ID_B, A)), 'B left by the exception');
  Assert.AreEqual<UInt64>(0, Arena.LostReturns, 'no return lost');
  Assert.AreEqual<UInt32>(0, MyThread.Depth, 'every frame closed');
end;

procedure TTimingRuntimeTests.TwoThreads_HaveASlotAndARootEach;
begin
  RtEnter(ID_A, 10000, 0);
  RtLeave(ID_A, 10000, 0);
  var Other := TThread.CreateAnonymousThread(
    procedure
    begin
      RtEnter(ID_A, 20000, 0);
      RtLeave(ID_A, 20000, 0);
    end);
  Other.FreeOnTerminate := False;
  Other.Start;
  Other.WaitFor;
  Other.Free;
  Assert.AreEqual<UInt32>(2, Arena.ThreadCount, 'two thread slots');
  var Roots := 0;
  var NodesOfA := 0;
  for var I := 1 to Arena.NodeCount - 1 do begin
    if NodeAt(I).Routine = TIMING_ROOT_ROUTINE then
      Inc(Roots);
    if NodeAt(I).Routine = ID_A then
      Inc(NodesOfA);
  end;
  Assert.AreEqual(2, Roots, 'a root per thread');
  Assert.AreEqual(2, NodesOfA, 'a node of A per thread');
end;

procedure TTimingRuntimeTests.PauseAndClear_RecordNothingOfWhatTheyExclude;
begin
  Arena.Paused := 1;
  RtEnter(ID_A, 10000, 0);
  RtLeave(ID_A, 10000, 0);
  Assert.AreEqual<UInt64>(0, CallsOf(NodeOf(ID_A)), 'nothing recorded while paused');
  Arena.Paused := 0;
  RtEnter(ID_A, 10000, 0);
  RtLeave(ID_A, 10000, 0);
  Assert.AreEqual<UInt64>(1, CallsOf(NodeOf(ID_A)), 'recorded once resumed');
  // An activation of B begins, the collection is cleared, B ends.
  RtEnter(ID_B, 10000, 0);
  Inc(Arena.Epoch);
  RtLeave(ID_B, 10000, 0);
  Assert.AreEqual<UInt64>(0, CallsOf(NodeOf(ID_B)), 'an activation begun before the clear is not recorded');
  Assert.IsTrue(Arena.Epoch <> NodeAt(NodeOf(ID_A)).Epoch, 'what A recorded belongs to the epoch before');
  RtEnter(ID_A, 10000, 0);
  RtLeave(ID_A, 10000, 0);
  Assert.AreEqual<UInt64>(1, CallsOf(NodeOf(ID_A)), 'after the clear A counts from zero');
end;

const
  LINE_1 = 1;
  LINE_2 = 2;
  LINE_3 = 3;
  LINE_OF_C = 5;

procedure TTimingRuntimeTests.LineSelf_LeavesOutTimedCallees_TotalKeepsThem;

  // A's line 1 spins, then calls B, which spins three times; then line 2.
  function Run: string;
  begin
    NewArena;
    SetLineRoutine(LINE_1, ID_A);
    SetLineRoutine(LINE_2, ID_A);
    RtEnter(ID_A, 10000, 0);
    RtLine(LINE_1, 9900, 0);
    Spin;
    RtEnter(ID_B, 9800, 0);
    Spin;
    Spin;
    Spin;
    RtLeave(ID_B, 9800, 0);
    RtLine(LINE_2, 9900, 0);
    RtLeave(ID_A, 10000, 0);
    var Line1 := LineFigures(LINE_1);
    var Callee := NodeAt(NodeOf(ID_B))^;
    Result := '';
    if (Line1.Calls <> 1) or (LineFigures(LINE_2).Calls <> 1) then
      Result := Format('passes %d and %d, expected 1 each; ', [Line1.Calls, LineFigures(LINE_2).Calls]);
    if Line1.Total < Callee.Total then
      Result := Result + Format('line 1''s total %d does not hold its callee''s %d; ', [Line1.Total, Callee.Total]);
    if Line1.Self_ * 2 >= Line1.Total then
      Result := Result + Format('line 1''s self %d is not its total %d less the callee''s', [Line1.Self_, Line1.Total]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.LineSelfKeepsCallees := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: a self that keeps the callee''s time must fail the check');
end;

procedure TTimingRuntimeTests.ALineThatRecurses_CountsItsOutermostActivationOnce;

  // A's line 1 calls A, three levels deep; the innermost spins.
  function Run: string;
  begin
    NewArena;
    SetLineRoutine(LINE_1, ID_A);
    RtEnter(ID_A, 10000, 0);
    RtLine(LINE_1, 9900, 0);
    RtEnter(ID_A, 9000, 0);
    RtLine(LINE_1, 8900, 0);
    RtEnter(ID_A, 8000, 0);
    RtLine(LINE_1, 7900, 0);
    Spin;
    RtLeave(ID_A, 8000, 0);
    RtLeave(ID_A, 9000, 0);
    RtLeave(ID_A, 10000, 0);
    var Line1 := LineFigures(LINE_1);
    var Outer := NodeAt(NodeOf(ID_A, MyThread.RootNode))^;
    Result := '';
    if Line1.Calls <> 3 then
      Result := Format('%d passes, expected 3; ', [Line1.Calls]);
    if (Line1.Total = 0) or (Line1.Total > Outer.Total) then
      Result := Result + Format('the line''s total %d is not within the outermost activation''s %d', [Line1.Total,
        Outer.Total]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.LineTotalEveryActivation := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: a total of every activation must fail the check');
end;

procedure TTimingRuntimeTests.TheLastLine_ClosesAtTheExit_AndAtAnExceptionLeave;

  // A's line 1 calls B; B's line 2 raises; A's handler line 3 runs, A exits.
  function Run: string;
  begin
    NewArena;
    SetLineRoutine(LINE_1, ID_A);
    SetLineRoutine(LINE_2, ID_B);
    SetLineRoutine(LINE_3, ID_A);
    RtEnter(ID_A, 10000, 0);
    RtLine(LINE_1, 9900, 0);
    RtEnter(ID_B, 9800, 0);
    RtLine(LINE_2, 9700, 0);
    Spin;
    RtLine(LINE_3, 9900, 0);
    Spin;
    RtLeave(ID_A, 10000, 0);
    var Raised := LineFigures(LINE_2);
    var Last := LineFigures(LINE_3);
    Result := '';
    if (Raised.Total = 0) or (Raised.ExceptionLeaves <> 1) then
      Result := Format('the line the exception left: total %d, %d exception leave(s), expected time and 1; ',
        [Raised.Total, Raised.ExceptionLeaves]);
    if Last.Total = 0 then
      Result := Result + 'the routine''s last line has no time at its exit';
    if MyThread.Depth <> 0 then
      Result := Result + Format('; %d frame(s) left open', [MyThread.Depth]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.NoLineCloseAtExit := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: frames closed without their line must fail the check');
end;

procedure TTimingRuntimeTests.ALineOfAnotherRoutine_CountsAPassAndNoTime;

  // A's line 1 spins across a line event of C, whose frame was never opened.
  function Run: string;
  begin
    NewArena;
    SetLineRoutine(LINE_1, ID_A);
    SetLineRoutine(LINE_OF_C, ID_C);
    RtEnter(ID_A, 10000, 0);
    RtLine(LINE_1, 9900, 0);
    Spin;
    RtLine(LINE_OF_C, 9000, 0);
    Spin;
    RtLeave(ID_A, 10000, 0);
    var OfC := LineFigures(LINE_OF_C);
    var Line1 := LineFigures(LINE_1);
    Result := '';
    if (OfC.Calls <> 1) or (OfC.Total <> 0) or (Arena.LinesOutsideFrame <> 1) then
      Result := Format('C''s line: %d pass(es), total %d, %d outside a frame; expected 1, 0, 1; ', [OfC.Calls,
        OfC.Total, Arena.LinesOutsideFrame]);
    // Two spins of 2000 ticks: the line was not cut short.
    if Line1.Total < 4000 then
      Result := Result + Format('A''s line 1 holds %d ticks, less than its two spins', [Line1.Total]);
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.LineIgnoresRoutine := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: a line event taken against the top frame must fail the check');
end;

procedure TTimingRuntimeTests.EntryLines_TheEntryOnACall_AndTheExitLine;
const
  // `sub rsp, 28h` and the return address the call pushes.
  CALL_ADJUST = $28 + 8;

  // Told: the adjustment written into the routine's entry.
  function Run(Told: Cardinal): string;
  begin
    NewArena;
    for var Line in [LINE_1, LINE_2, LINE_3] do
      SetLineRoutine(Line, ID_A);
    RoutineInfo(ID_A).EntryLine := LINE_1;
    RoutineInfo(ID_A).SpanLine := LINE_2;
    RoutineInfo(ID_A).EntryAdjust := Told;
    RtEnter(ID_A or TIMING_ID_ENTRY_ADJUSTED, 10000 - CALL_ADJUST, 0);
    Spin;
    RtLeave(TIMING_EXIT_LINE or LINE_3, 10000, 0);
    Result := '';
    if (CallsOf(NodeOf(ID_A)) <> 1) or (Arena.UnmatchedLeaves <> 0) then
      Result := Format('the exit did not close the frame: %d call(s), %d exit(s) without a frame; ',
        [CallsOf(NodeOf(ID_A)), Arena.UnmatchedLeaves]);
    for var Line in [LINE_1, LINE_2, LINE_3] do
      if LineFigures(Line).Calls <> 1 then
        Result := Result + Format('line %d: %d pass(es), expected 1; ', [Line, LineFigures(Line).Calls]);
    if LineFigures(LINE_2).Total < 2000 then
      Result := Result + 'the span line was not open across the routine''s spin';
  end;

begin
  var Problem := Run(CALL_ADJUST);
  Assert.AreEqual('', Problem, 'with the adjustment');
  Problem := Run(0);
  Assert.AreNotEqual('', Problem, 'negative control: without the adjustment the check must fail');
end;

procedure TTimingRuntimeTests.TheThunk_PassesTheExitLine;
const
  ORIGINAL = $12345678;
var
  Stack: array[0..15] of NativeUInt;

  function Run: string;
  begin
    NewArena;
    for var Line in [LINE_1, LINE_3] do
      SetLineRoutine(Line, ID_A);
    RoutineInfo(ID_A).EntryLine := LINE_1;
    RoutineInfo(ID_A).ExitLine := LINE_3;
    FillChar(Stack, SizeOf(Stack), 0);
    var Slot := NativeUInt(@Stack[8]);
    Stack[8] := ORIGINAL;
    RtEnter(ID_A or TIMING_ID_REPLACE_RETURN, Slot, 0);
    Spin;
    var Back := RtReturnThunk(Slot + SizeOf(NativeUInt));
    Result := '';
    if Back <> ORIGINAL then
      Result := Format('the thunk gave $%x back, not $%x; ', [Back, ORIGINAL]);
    if CallsOf(NodeOf(ID_A)) <> 1 then
      Result := Result + 'the frame was not closed; ';
    if LineFigures(LINE_3).Calls <> 1 then
      Result := Result + Format('the exit line has %d pass(es), expected 1; ', [LineFigures(LINE_3).Calls]);
    if LineFigures(LINE_1).Total < 2000 then
      Result := Result + 'the first line did not keep the routine''s spin; ';
    if MyThread.InRuntime <> 0 then
      Result := Result + 'the thread is left inside the runtime';
  end;

begin
  var Problem := Run;
  Assert.AreEqual('', Problem, 'with the rule');
  RtSeamsForTests.NoThunkExitLine := True;
  Problem := Run;
  Assert.AreNotEqual('', Problem, 'negative control: a thunk that does not pass the exit line must fail the check');
end;

procedure TTimingRuntimeTests.AnEntryOnACall_WithItsReturnReplaced_ReplacesTheRoutinesOwnSlot;
const
  ROUTINES_RETURN = $12345678;
  CALLS_RETURN = $0BADF00D;
var
  Stack: array[0..15] of NativeUInt;

  // `call` at once: the call pushed its return address one pointer below the
  // routine's own (EntryAdjust: the pointer). Told: what the routine's entry
  // says.
  function Run(Told: Cardinal): string;
  begin
    NewArena;
    RoutineInfo(ID_A).EntryAdjust := Told;
    FillChar(Stack, SizeOf(Stack), 0);
    Stack[8] := ROUTINES_RETURN;
    Stack[7] := CALLS_RETURN;
    var CallSP := NativeUInt(@Stack[7]);
    RtEnter(ID_A or TIMING_ID_ENTRY_ADJUSTED or TIMING_ID_REPLACE_RETURN, CallSP, 0);
    Result := '';
    if (Stack[8] <> FAKE_THUNK) or (Stack[7] <> CALLS_RETURN) then
      Result := Format('slots $%x / $%x: the routine''s own is not the thunk''s, or the call''s was touched; ',
        [Stack[8], Stack[7]]);
    // The callee returns (the call's address popped), then the routine's ret.
    var Back := RtReturnThunk(NativeUInt(@Stack[8]) + SizeOf(NativeUInt));
    if Back <> ROUTINES_RETURN then
      Result := Result + Format('the thunk gave $%x back; ', [Back]);
    if CallsOf(NodeOf(ID_A)) <> 1 then
      Result := Result + 'the frame was not closed';
  end;

begin
  var Problem := Run(SizeOf(NativeUInt));
  Assert.AreEqual('', Problem, 'with the adjustment');
  Problem := Run(0);
  Assert.AreNotEqual('', Problem, 'negative control: without the adjustment the check must fail');
end;

procedure TTimingRuntimeTests.TheDebuggersReader_GivesTheReplacedReturnAddressBack;
const
  ORIGINAL_A = $12345678;
  ORIGINAL_B = $0BADF00D;
var
  Stack: array[0..31] of NativeUInt;
begin
  FillChar(Stack, SizeOf(Stack), 0);
  var SlotA := NativeUInt(@Stack[24]);
  var SlotB := NativeUInt(@Stack[16]);
  var SlotC := NativeUInt(@Stack[8]);
  Stack[24] := ORIGINAL_A;
  Stack[16] := ORIGINAL_B;
  Stack[8] := ORIGINAL_B;
  // A replaced, B not, C replaced (a frame an exception left, below B).
  RtEnter(ID_A or TIMING_ID_REPLACE_RETURN, SlotA, 0);
  RtEnter(ID_B, SlotB, 0);
  RtEnter(ID_C or TIMING_ID_REPLACE_RETURN, SlotC, 0);
  var Read: TTimingArenaRead :=
    function(Offset: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Move((PByte(Arena) + Offset)^, Buf^, Size);
      Result := True;
    end;
  var Tid := GetCurrentThreadId;
  var Original: UInt64;
  Assert.IsTrue(TimingReplacedReturn(Read, Tid, SlotA, Original) and (Original = ORIGINAL_A),
    'A''s slot gives A''s return address');
  Assert.IsTrue(TimingReplacedReturn(Read, Tid, SlotC, Original) and (Original = ORIGINAL_B),
    'C''s slot gives C''s return address');
  Assert.IsFalse(TimingReplacedReturn(Read, Tid, SlotB, Original), 'control: B''s return address was not replaced');
  Assert.IsFalse(TimingReplacedReturn(Read, Tid, SlotA + SizeOf(NativeUInt), Original),
    'control: no frame was entered at that slot');
  Assert.IsFalse(TimingReplacedReturn(Read, Tid + 4, SlotA, Original), 'control: another thread has no frames');
  // A's ret: the stack pointer above its slot; B and C, deeper, were left by an
  // exception. The thunk closes A.
  Assert.IsTrue(TimingThunkReturn(Read, Tid, SlotA + SizeOf(NativeUInt), Original) and (Original = ORIGINAL_A),
    'at the thunk after A''s ret: A''s return address');
  // C's ret: C is the frame that closes.
  Assert.IsTrue(TimingThunkReturn(Read, Tid, SlotC + SizeOf(NativeUInt), Original) and (Original = ORIGINAL_B),
    'at the thunk after C''s ret: C''s return address');
  // B's ret: B was not replaced; no thunk returns from it.
  Assert.IsFalse(TimingThunkReturn(Read, Tid, SlotB + SizeOf(NativeUInt), Original),
    'control: B did not return through the thunk');
end;

initialization
  TDUnitX.RegisterTestFixture(TTimingRuntimeTests);

end.
