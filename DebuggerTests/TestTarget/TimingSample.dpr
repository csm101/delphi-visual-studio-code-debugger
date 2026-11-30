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

type
  EFixture = class(Exception);

var
  GSink: Int64 = 0;
  GLeaf, GMiddle, GOuter, GNested, GRecurse, GFinally, GCatcher, GPass, GRaiser, GCaught, GThread: Integer;

procedure Leaf;
begin
  Inc(GLeaf);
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
  Inc(GOuter);
  for var I := 1 to LEAF_IN_OUTER do
    Leaf;
  Middle;
  for var I := 1 to NESTED_IN_OUTER do
    NestedAdd(I);
end;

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

// A local, so that the routine has a frame: a routine without one whose first
// instruction is followed by a call takes no entry site (it would displace
// the call).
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
    Outer;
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

function RunSpin(Milliseconds: Integer): Boolean;
begin
  var Deadline := GetTickCount64 + UInt64(Milliseconds);
  var Total: Int64 := 0;
  while GetTickCount64 < Deadline do
    Total := Total + Twice(1);
  Result := Total > 0;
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
    Right := RunLoop(SwitchValue('loop', 1000000));
  if not Right then
    ExitCode := EXIT_WRONG;
end.
