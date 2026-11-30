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
  end;

implementation

uses
  System.SysUtils, System.Classes, Winapi.Windows,
  TimingArena, ProfRtCore;

const
  MAX_THREADS = 8;
  SHADOW_DEPTH = 64;
  NODE_CAPACITY = 1024;
  HASH_SLOTS = 2048;
  THREAD_SLOTS = 32;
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
  var Size := TimingArenaSize(MAX_THREADS, SHADOW_DEPTH, NODE_CAPACITY, HASH_SLOTS, THREAD_SLOTS);
  GArenaMemory := VirtualAlloc(nil, NativeUInt(Size), MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  Assert.IsNotNull(GArenaMemory, 'no memory for the arena');
  InitTimingArenaHeader(Arena^, MAX_THREADS, SHADOW_DEPTH, NODE_CAPACITY, HASH_SLOTS, THREAD_SLOTS);
  Arena.ReturnThunk := FAKE_THUNK;
  Assert.IsTrue(RtAttach(Arena), 'the runtime refused the arena');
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

initialization
  TDUnitX.RegisterTestFixture(TTimingRuntimeTests);

end.
