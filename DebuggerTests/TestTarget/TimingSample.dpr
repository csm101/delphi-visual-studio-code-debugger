program TimingSample;

// Fixture of routine-level timing (DebuggerCore\TimingProfiler.pas;
// docs/PROFILER_COVERAGE_PLAN.md, increment 14). Each scenario is a switch; the
// tests know what each one does from this list, and nothing else:
//
//   -calls          a fixed call graph: OUTER_CALLS calls of Outer, each with
//                   LEAF_IN_OUTER calls of Leaf, one of Middle (which calls Leaf
//                   LEAF_IN_MIDDLE times) and NESTED_IN_OUTER calls of its
//                   nested routine NestedAdd; RECURSE_CALLS calls of
//                   Recurse(RECURSE_DEPTH); FINALLY_CALLS calls of WithFinally
//                   (a string local, try..finally, an Exit inside the try on odd
//                   passes, Leaf once or twice); CATCH_CALLS calls of Catcher,
//                   which calls PassThrough, which calls Raiser, which raises:
//                   PassThrough and Raiser are left by the exception, Catcher
//                   handles it. The program counts every call itself and ends
//                   with exit code 3 when a count is not the constant below.
//   -busy <rounds>  <rounds> calls of BusyParent, each calling BusyOne once and
//                   BusyThree once: the same loop body, three times as many
//                   passes in BusyThree, no call inside either.
//   -thread         a thread starts, calls ThreadWork THREAD_CALLS times and
//                   ends; the main thread waits for it, then runs -calls.
//   -spin <ms>      Twice in a loop for <ms>, then Done; exit code 0.
//   -loop <n>       Twice <n> times: the cost of a timed call.
//   -lines <rounds> line-level time (increment 15). <rounds> calls of LineWork:
//                   its lines LW_ONE and LW_THREE call SpinWork with one and
//                   three units of work (the tests leave SpinWork out of the
//                   scope, so its time is the line's own), LW_LOOP_BODY runs
//                   LINE_LOOP times a call, LW_CALL calls LineCallee (a timed
//                   routine: the line's total holds it, its self does not).
//                   LINE_CATCH_CALLS calls of LineCatcher: its LC_CALL line
//                   calls LineRaiser, whose LR_RAISE line raises; LC_AFTER never
//                   runs, LC_HANDLER handles it. LINE_RECURSE_CALLS calls of
//                   LineRecurse(LINE_RECURSE_DEPTH), whose LR_SELF line calls
//                   itself. CALLS_AT_ONCE calls of CallsAtOnce, a routine
//                   without a frame whose first instruction is followed by a
//                   call. RunAnon calls an anonymous method ANON_CALLS times.
//                   A line the tests name carries a `// LINE:<name>` comment.
//   -lineloop <n>   a loop of <n> passes over two lines with no call: the
//                   cost of a timed line (three line events a pass).
//   -thunkloop <n>  ThunkTwice <n> times from RunThunkLoop: on x86 ThunkTwice
//                   is timed through the runtime's return thunk (the
//                   continuation of its finally block lies in its epilogue,
//                   where no exit site may go); against -loop, what the thunk
//                   costs.
//   -thunkspin <ms> ThunkSpin calls ThunkTwice for <ms>: on x86 both are
//                   timed through the return thunk, and ThunkSpin's frame
//                   stays replaced for as long as it spins.
//
// Separate target for the usual reason (docs/TRAPS.md, "Fixture design"); GUI
// subsystem and silent, with the quiet unit.

{$O-}

uses
  FixtureQuiet, System.SysUtils, System.Classes, Winapi.Windows;

const
  EXIT_WRONG = 3;
  OUTER_CALLS = 50;
  LEAF_IN_OUTER = 4;
  LEAF_IN_MIDDLE = 2;
  NESTED_IN_OUTER = 3;
  RECURSE_CALLS = 10;
  RECURSE_DEPTH = 5;
  FINALLY_CALLS = 20;
  CATCH_CALLS = 25;
  THREAD_CALLS = 40;
  BUSY_UNIT = 20000;
  LINE_UNIT = 20000;
  LINE_LOOP = 7;
  LINE_CATCH_CALLS = 15;
  LINE_RECURSE_CALLS = 4;
  LINE_RECURSE_DEPTH = 6;
  CALLS_AT_ONCE = 12;
  ANON_CALLS = 9;

type
  EFixture = class(Exception);

var
  GSink: Int64 = 0;
  GLeaf, GMiddle, GOuter, GNested, GRecurse, GFinally, GCatcher, GPass, GRaiser, GCaught, GThread: Integer;
  GLineWork, GLoopBody, GCallee, GLineRaised, GLineAfter, GLineCaught, GLineRecurse, GAtOnce, GAnon: Integer;
  GThunkSpinCalls: Int64;

procedure Leaf;
begin
  Inc(GLeaf);                         // LINE:LEAF_INC
  GSink := GSink + GLeaf;
end;

procedure Middle;
begin
  Inc(GMiddle);
  for var I := 1 to LEAF_IN_MIDDLE do
    Leaf;
end;

procedure Outer;

  procedure NestedAdd(Value: Integer);
  begin
    Inc(GNested);
    GSink := GSink + Value;
  end;

begin
  Inc(GOuter);                        // LINE:OUTER_INC
  for var I := 1 to LEAF_IN_OUTER do
    Leaf;
  Middle;
  for var I := 1 to NESTED_IN_OUTER do
    NestedAdd(I);
end;                                  // LINE:OUTER_END

function Recurse(Depth: Integer): Integer;
begin
  Inc(GRecurse);
  if Depth = 0 then
    Exit(1);
  Result := Recurse(Depth - 1) + 1;
end;

procedure WithFinally(Pass: Integer);
var
  Text: string;
begin
  Inc(GFinally);
  Text := IntToStr(Pass);
  try
    Leaf;
    if Odd(Pass) then
      Exit;
    Leaf;
  finally
    GSink := GSink + Length(Text);
  end;
end;

procedure Raiser;
begin
  Inc(GRaiser);
  raise EFixture.Create('raised on purpose');
end;

procedure PassThrough;
begin
  Inc(GPass);
  Raiser;
  GSink := GSink - 1;
end;

procedure Catcher;
begin
  Inc(GCatcher);
  try
    PassThrough;
  except
    on EFixture do
      Inc(GCaught);
  end;
end;

function Twice(Value: Integer): Integer;
begin
  Result := Value * 2;
end;

procedure BusyOne;
begin
  for var I := 1 to BUSY_UNIT do
    GSink := GSink xor (I * 7);
end;

procedure BusyThree;
begin
  for var I := 1 to 3 * BUSY_UNIT do
    GSink := GSink xor (I * 7);
end;

// A local, so that the routine has a frame and an entry site of the usual kind
// (CallsAtOnce is the one entered through its call).
procedure BusyParent;
var
  Rounds: Integer;
begin
  Rounds := 1;
  BusyOne;
  BusyThree;
  GSink := GSink + Rounds;
end;

procedure ThreadWork;
begin
  Inc(GThread);
  GSink := GSink + GThread;
end;

function ThreadBody(Parameter: Pointer): Integer;
begin
  for var I := 1 to THREAD_CALLS do
    ThreadWork;
  Result := 0;
end;

function RunCalls: Boolean;
begin
  for var I := 1 to OUTER_CALLS do
    Outer;                            // LINE:RUN_OUTER
  for var I := 1 to RECURSE_CALLS do
    GSink := GSink + Recurse(RECURSE_DEPTH);
  for var I := 1 to FINALLY_CALLS do
    WithFinally(I);
  for var I := 1 to CATCH_CALLS do
    Catcher;
  Result := (GOuter = OUTER_CALLS) and (GMiddle = OUTER_CALLS) and (GNested = OUTER_CALLS * NESTED_IN_OUTER) and
    (GLeaf = OUTER_CALLS * (LEAF_IN_OUTER + LEAF_IN_MIDDLE) + FINALLY_CALLS + FINALLY_CALLS div 2) and
    (GRecurse = RECURSE_CALLS * (RECURSE_DEPTH + 1)) and (GFinally = FINALLY_CALLS) and
    (GCatcher = CATCH_CALLS) and (GPass = CATCH_CALLS) and (GRaiser = CATCH_CALLS) and (GCaught = CATCH_CALLS);
end;

function RunThread: Boolean;
begin
  var ThreadId: TThreadID;
  var Handle := BeginThread(nil, 0, ThreadBody, nil, 0, ThreadId);
  if Handle = 0 then
    Exit(False);
  WaitForSingleObject(Handle, INFINITE);
  CloseHandle(Handle);
  Result := (GThread = THREAD_CALLS) and RunCalls;
end;

function RunLoop(Count: Integer): Boolean;
begin
  var Total: Int64 := 0;
  for var I := 1 to Count do
    Total := Total + Twice(1);
  Result := Total = 2 * Int64(Count);
end;

function RunLineLoop(Count: Integer): Boolean;
begin
  var Total: Int64 := 0;
  for var I := 1 to Count do begin
    Total := Total + I;
    Total := Total xor 3;
  end;
  Result := Total <> 0;
end;

// On x86 timed through the return thunk: the continuation of its finally block
// is its `pop ebp; ret`, which leaves no five bytes for an exit site.
procedure ThunkTwice;
begin
  try
    GSink := GSink + 2;
  finally
    GSink := GSink + 1;
  end;
end;

function RunThunkLoop(Count: Integer): Boolean;
begin
  var Before := GSink;
  for var I := 1 to Count do
    ThunkTwice;
  Result := GSink = Before + 3 * Int64(Count);
end;

// On x86 timed through the return thunk, like ThunkTwice, and long-lived: its
// return address stays replaced for as long as it spins, after the collection
// that replaced it has ended too.
procedure ThunkSpin(Milliseconds: Integer);
begin
  try
    var Deadline := GetTickCount64 + UInt64(Milliseconds);
    while GetTickCount64 < Deadline do begin
      ThunkTwice;                     // LINE:THUNKSPIN_CALL
      Inc(GThunkSpinCalls);
    end;
  finally
    GSink := GSink + 1;
  end;
end;

function RunSpin(Milliseconds: Integer): Boolean;
begin
  var Deadline := GetTickCount64 + UInt64(Milliseconds);
  var Total: Int64 := 0;
  while GetTickCount64 < Deadline do
    Total := Total + Twice(1);
  Result := Total > 0;
end;

// Busy for Units: no call; the tests leave it out of the scope, so that its
// time is the time of the line that calls it.
procedure SpinWork(Units: Integer);
begin
  for var I := 1 to Units do
    GSink := GSink xor (I * 7);
end;

procedure LineCallee;
begin
  Inc(GCallee);
  SpinWork(2 * LINE_UNIT);
end;

procedure LineWork;
begin
  Inc(GLineWork);                     // LINE:LW_COUNT
  SpinWork(LINE_UNIT);                // LINE:LW_ONE
  SpinWork(3 * LINE_UNIT);            // LINE:LW_THREE
  for var I := 1 to LINE_LOOP do      // LINE:LW_LOOP
    Inc(GLoopBody);                   // LINE:LW_LOOP_BODY
  LineCallee;                         // LINE:LW_CALL
end;

procedure LineRaiser;
begin
  Inc(GLineRaised);                               // LINE:LR_COUNT
  raise EFixture.Create('raised on purpose');     // LINE:LR_RAISE
end;

procedure LineCatcher;
begin
  try
    LineRaiser;                       // LINE:LC_CALL
    Inc(GLineAfter);                  // LINE:LC_AFTER
  except
    on EFixture do
      Inc(GLineCaught);               // LINE:LC_HANDLER
  end;
end;

function LineRecurse(Depth: Integer): Integer;
begin
  Inc(GLineRecurse);
  if Depth = 0 then begin
    SpinWork(LINE_UNIT);
    Exit(1);
  end;
  Result := LineRecurse(Depth - 1) + 1;           // LINE:LR_SELF
end;

procedure CountAtOnce;
begin
  Inc(GAtOnce);
end;

// No local and no frame: its first instruction (x64 `sub rsp, N`; on x86 the
// call itself) is followed by a call at once, so its entry site goes on that
// call, retargeted. On x86 its `ret` is too short for an exit site: it is timed
// through the return thunk as well.
procedure CallsAtOnce;
begin
  CountAtOnce;
end;

// An anonymous method in a routine of its own (a closure moves the frame of
// the routine that holds it). Two statements: a body of one `Inc` is too
// short for an entry and an exit site that do not overlap.
procedure RunAnon;
begin
  var Work: TProc :=
    procedure
    begin
      Inc(GAnon);                     // LINE:ANON_BODY
      GSink := GSink + GAnon;
    end;
  for var I := 1 to ANON_CALLS do
    Work();
end;

function RunLines(Rounds: Integer): Boolean;
begin
  for var I := 1 to Rounds do
    LineWork;
  for var I := 1 to LINE_CATCH_CALLS do
    LineCatcher;
  for var I := 1 to LINE_RECURSE_CALLS do
    GSink := GSink + LineRecurse(LINE_RECURSE_DEPTH);
  for var I := 1 to CALLS_AT_ONCE do
    CallsAtOnce;
  RunAnon;
  Result := (GLineWork = Rounds) and (GLoopBody = Rounds * LINE_LOOP) and (GCallee = Rounds) and
    (GLineRaised = LINE_CATCH_CALLS) and (GLineAfter = 0) and (GLineCaught = LINE_CATCH_CALLS) and
    (GLineRecurse = LINE_RECURSE_CALLS * (LINE_RECURSE_DEPTH + 1)) and (GAtOnce = CALLS_AT_ONCE) and
    (GAnon = ANON_CALLS);
end;

// The value that follows a switch, or Default.
function SwitchValue(const Name: string; Default: Integer): Integer;
begin
  Result := Default;
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-' + Name) then
      Exit(StrToIntDef(ParamStr(I + 1), Default));
end;

function HasSwitch(const Name: string): Boolean;
begin
  Result := FindCmdLineSwitch(Name, ['-'], True);
end;

begin
  var Right := True;
  if HasSwitch('calls') then
    Right := RunCalls
  else if HasSwitch('thread') then
    Right := RunThread
  else if HasSwitch('busy') then begin
    for var I := 1 to SwitchValue('busy', 100) do
      BusyParent;
  end else if HasSwitch('spin') then
    Right := RunSpin(SwitchValue('spin', 1000))
  else if HasSwitch('loop') then
    Right := RunLoop(SwitchValue('loop', 1000000))
  else if HasSwitch('lines') then
    Right := RunLines(SwitchValue('lines', 50))
  else if HasSwitch('lineloop') then
    Right := RunLineLoop(SwitchValue('lineloop', 1000000))
  else if HasSwitch('thunkloop') then
    Right := RunThunkLoop(SwitchValue('thunkloop', 1000000))
  else if HasSwitch('thunkspin') then begin
    ThunkSpin(SwitchValue('thunkspin', 1000));
    Right := GThunkSpinCalls > 0;
  end;
  if not Right then
    ExitCode := EXIT_WRONG;
end.
