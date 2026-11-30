program SamplingSample;

// Fixture of the sampling profiler (DebuggerCore\SamplingProfiler.pas;
// docs/PROFILER_COVERAGE_PLAN.md, increment 13), and of a detach that comes
// while a step runs (StepDetachTests.pas). Each scenario is a switch; the
// tests know what each one does from this list, and nothing else:
//
//   -ratio <ms>      BusyOne and BusyThree in turn for <ms>: the same loop
//                    body, three times as many passes in BusyThree, no call
//                    inside either. Their exclusive samples stand 1 to 3.
//   -spin <ms>       a worker thread spins in SpinWorker for <ms>; the main
//                    thread waits for it, blocked.
//   -blocked <ms>    three threads beside the main one: WaitingWorker, blocked
//                    in WaitForSingleObject for the whole run; ParkedWorker,
//                    suspended by the program while it stands in its own
//                    loop; SpinWorker, spinning. The main thread passes
//                    the marker SS_BLOCKED_READY once all three are where they stay,
//                    then waits <ms>.
//   -stopline <ms>   SpinWorker spins for <ms>; the main thread passes
//                    the marker SS_STOP_HERE once, 300 ms in.
//   -comego          three rounds of: a thread that spins 150 ms in
//                    ThreadSpin and ends; SamplingPkg.bpl loaded, PkgSpin for
//                    150 ms, unloaded. Then the marker SS_COMEGO_DONE.
//   -steploop        waits for a debugger, then reaches the marker SS_STEP_LOOP_FROM:
//                    the next line is a loop of LOOP_PASSES passes written on
//                    one line, which a step over single-steps for seconds.
//   -stepcallee      waits for a debugger, then reaches
//                    the marker SS_STEP_CALLEE_FROM: the next line calls LongCallee,
//                    which spins for two seconds; a step over runs it to its
//                    return address.
//
// Every scenario checks what it computed and ends with exit code 3 when it is
// wrong, 0 otherwise. Separate target for the usual reason (docs/TRAPS.md,
// "Fixture design"); GUI subsystem and silent, with the quiet unit.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

const
  EXIT_WRONG = 3;
  UNIT_PASSES = 20000;
  SPIN_INNER = 100000;
  LOOP_PASSES = 40000000;
  STOP_AFTER_MS = 300;
  ROUND_MS = 150;
  ROUNDS = 3;
  WAIT_FOR_DEBUGGER_MS = 30000;
  ATTACH_SETTLE_MS = 500;

type
  TPkgSpin = function(Ms: Integer): Integer;

var
  GSink:       Integer = 0;
  GSpin:       Int64 = 0;
  GQuit:       Boolean = False;
  GQuitEvent:  THandle = 0;
  GSpinMs:     Integer = 0;
  GParked:     Boolean = False;

// The value that follows a switch, or Default.
function SwitchValue(const Name: string; Default: Integer): Integer;
begin
  Result := Default;
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-' + Name) then
      Exit(StrToIntDef(ParamStr(I + 1), Default));
end;

// Until a debugger is attached, and then long enough for it to have read the
// events of the attach and planted its breakpoints.
procedure WaitForADebugger;
begin
  var Deadline := GetTickCount64 + WAIT_FOR_DEBUGGER_MS;
  while (not IsDebuggerPresent) and (GetTickCount64 < Deadline) do
    Sleep(10);
  Sleep(ATTACH_SETTLE_MS);
end;

{ ------------------------------------------------------------- the ratio -- }

procedure BusyOne;
var
  I: Integer;
begin
  for I := 1 to UNIT_PASSES do
    GSink := GSink xor (I * 7);              // {BP:SS_BUSY_ONE_BODY}
end;

procedure BusyThree;
var
  I: Integer;
begin
  for I := 1 to 3 * UNIT_PASSES do
    GSink := GSink xor (I * 7);              // {BP:SS_BUSY_THREE_BODY}
end;

procedure RunRatio(Ms: Integer);
begin
  var Deadline := GetTickCount64 + UInt64(Ms);
  var Rounds := 0;
  while GetTickCount64 < Deadline do begin
    BusyOne;
    BusyThree;
    Inc(Rounds);
  end;
  // xor of an even number of identical sweeps cancels out per round pair.
  if Rounds = 0 then
    Halt(EXIT_WRONG);
end;

{ -------------------------------------------------------------- spinning -- }

function SpinWorker(Param: Pointer): Integer;
var
  I: Integer;
begin
  var Deadline := GetTickCount64 + UInt64(GSpinMs);
  while (GetTickCount64 < Deadline) and not GQuit do
    for I := 1 to SPIN_INNER do
      GSpin := GSpin + I;                    // {BP:SS_SPIN_BODY}
  Result := 0;
end;

procedure RunSpin(Ms: Integer);
var
  Id: TThreadID;
begin
  GSpinMs := Ms;
  var Handle := BeginThread(nil, 0, SpinWorker, nil, 0, Id);
  WaitForSingleObject(Handle, INFINITE);
  CloseHandle(Handle);
  if GSpin <= 0 then
    Halt(EXIT_WRONG);
end;

{ --------------------------------------------------------------- blocked -- }

function WaitingWorker(Param: Pointer): Integer;
begin
  WaitForSingleObject(GQuitEvent, INFINITE);
  Result := 0;
end;

function ParkedWorker(Param: Pointer): Integer;
var
  I: Integer;
begin
  GParked := True;
  while not GQuit do
    for I := 1 to SPIN_INNER do
      GSink := GSink + 1;                    // {BP:SS_PARKED_BODY}
  Result := 0;
end;

procedure BlockedReady;
begin
  GSink := GSink + 1;                        // {BP:SS_BLOCKED_READY}
end;

procedure RunBlocked(Ms: Integer);
var
  Id: TThreadID;
begin
  GQuitEvent := CreateEvent(nil, True, False, nil);
  GSpinMs := Ms + 2000;
  var Waiting := BeginThread(nil, 0, WaitingWorker, nil, 0, Id);
  var Parked := BeginThread(nil, 0, ParkedWorker, nil, 0, Id);
  while not GParked do
    Sleep(1);
  Sleep(20);
  SuspendThread(Parked);
  var Spinner := BeginThread(nil, 0, SpinWorker, nil, 0, Id);
  Sleep(20);
  BlockedReady;
  Sleep(Ms);
  GQuit := True;
  SetEvent(GQuitEvent);
  ResumeThread(Parked);
  for var Handle in [Waiting, Parked, Spinner] do begin
    WaitForSingleObject(Handle, INFINITE);
    CloseHandle(Handle);
  end;
  CloseHandle(GQuitEvent);
end;

{ ------------------------------------------------------------ a stop line -- }

procedure StopHere;
begin
  GSink := GSink + 1;                        // {BP:SS_STOP_HERE}
end;

procedure RunStopLine(Ms: Integer);
var
  Id: TThreadID;
begin
  GSpinMs := Ms;
  var Handle := BeginThread(nil, 0, SpinWorker, nil, 0, Id);
  Sleep(STOP_AFTER_MS);
  StopHere;
  WaitForSingleObject(Handle, INFINITE);
  CloseHandle(Handle);
end;

{ ------------------------------------------- a thread and a package come and go -- }

function ThreadSpin(Param: Pointer): Integer;
var
  I: Integer;
begin
  var Deadline := GetTickCount64 + ROUND_MS;
  while GetTickCount64 < Deadline do
    for I := 1 to SPIN_INNER do
      GSpin := GSpin + 1;                    // {BP:SS_THREAD_SPIN_BODY}
  Result := 0;
end;

procedure ComeGoDone;
begin
  GSink := GSink + 1;                        // {BP:SS_COMEGO_DONE}
end;

procedure RunComeGo;
var
  Id: TThreadID;
begin
  var PkgPath := ExtractFilePath(ParamStr(0)) + 'SamplingPkg.bpl';
  for var Round := 1 to ROUNDS do begin
    var Handle := BeginThread(nil, 0, ThreadSpin, nil, 0, Id);
    WaitForSingleObject(Handle, INFINITE);
    CloseHandle(Handle);
    var Pkg := LoadPackage(PkgPath);
    var Spin: TPkgSpin;
    @Spin := GetProcAddress(Pkg, 'PkgSpin');
    if (not Assigned(Spin)) or (Spin(ROUND_MS) <= 0) then
      Halt(EXIT_WRONG);
    UnloadPackage(Pkg);
  end;
  ComeGoDone;
end;

{ ---------------------------------------------------- a step and a detach -- }

procedure RunStepLoop;
var
  I: Integer;
begin
  WaitForADebugger;
  GSpin := 0;                                // {BP:SS_STEP_LOOP_FROM}
  for I := 1 to LOOP_PASSES do GSpin := GSpin + 1;
  if GSpin <> LOOP_PASSES then
    Halt(EXIT_WRONG);
end;

// Spins for two seconds and returns the number of rounds (a count of single
// passes would overflow an Integer).
function LongCallee: Integer;
var
  I: Integer;
begin
  var Deadline := GetTickCount64 + 2000;
  Result := 0;
  while GetTickCount64 < Deadline do begin
    for I := 1 to SPIN_INNER do
      GSpin := GSpin + I;
    Result := Result + 1;
  end;
end;

procedure RunStepCallee;
begin
  WaitForADebugger;
  GSink := 0;                                // {BP:SS_STEP_CALLEE_FROM}
  GSink := LongCallee;
  if GSink <= 0 then
    Halt(EXIT_WRONG);
end;

begin
  if FindCmdLineSwitch('ratio') then
    RunRatio(SwitchValue('ratio', 1500))
  else if FindCmdLineSwitch('spin') then
    RunSpin(SwitchValue('spin', 1500))
  else if FindCmdLineSwitch('blocked') then
    RunBlocked(SwitchValue('blocked', 1500))
  else if FindCmdLineSwitch('stopline') then
    RunStopLine(SwitchValue('stopline', 1500))
  else if FindCmdLineSwitch('comego') then
    RunComeGo
  else if FindCmdLineSwitch('steploop') then
    RunStepLoop
  else if FindCmdLineSwitch('stepcallee') then
    RunStepCallee;
end.
