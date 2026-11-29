program BreakpointByteSample;

// Fixture for what happens to a breakpoint's byte while ONE thread runs the
// instruction under it (DebuggerTests\BreakpointByteTests.pas;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Persistent breakpoint re-arming"):
//
//   -threads   NOISY_THREADS threads pass a line in a tight loop (a breakpoint
//              there has a condition that is false for them), and a witness
//              thread passes it WITNESS_PASSES times, a pause apart. While the
//              byte is away for a noisy thread, every other thread used to run
//              through the breakpoint: the witness passed it unseen.
//   -rep       a `rep movsb` on a line of its own, REP_CALLS times over a block
//              of REP_BLOCK bytes. A single step retires one iteration of it:
//              a breakpoint there stopped once per iteration.
//   -cost N K  the main thread passes a line N times while K other threads
//              (at most MAX_IDLE) wait: what a breakpoint that does not stop
//              costs per pass with K threads besides (DevTools\BreakpointHitCost).
//   -repcall L a worker runs the `rep movsb` of REP_LINE over BIG_BLOCK bytes,
//              REPCALL_ROUNDS times, each round started by the main thread,
//              which spins in user code; L further workers (0 or 1) run the rep
//              of LOOP_REP over LOOP_BLOCK bytes without pause (a routine of
//              their own: two runs never share an end). A pause catches the worker in the
//              middle of the instruction, and an evaluation of ProbeDelay on the
//              main thread lets it finish there, inside the debugger's call.
//   -suspend   a worker passes SUSPEND_LINE SUSPEND_PASSES times while the main
//              thread resumes it every few milliseconds: whoever suspends the
//              worker (a test, in the role of the program's own SuspendThread),
//              the program lets it go again.
//   -condcall  the main thread passes COND_LINE COND_PASSES times; a condition
//              there can call WaitForPartner, which needs the partner thread to
//              answer within two seconds.
//
// The program checks what it computed and exits with code 3 when a value is
// wrong. GUI subsystem and silent: launched by the test runner, never shows a
// window. Separate target on purpose (docs/TRAPS.md, "Fixture design").

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

const
  NOISY_THREADS  = 2;
  WITNESS_ID     = NOISY_THREADS + 1;
  WITNESS_PASSES = 8;
  REP_CALLS      = 6;
  REP_BLOCK      = 65536;
  MAX_IDLE       = 512;
  BIG_BLOCK      = 16 * 1024 * 1024;
  LOOP_BLOCK     = 1024 * 1024;
  REPCALL_ROUNDS = 200;
  SUSPEND_PASSES = 3;
  COND_PASSES    = 3;
  EXIT_WRONG     = 3;

var
  GStopNoisy: Boolean = False;
  GPasses:    array[1..WITNESS_ID] of Integer;
  GNoted:     array[1..WITNESS_ID] of Integer;
  GRepSrc:    array[0..REP_BLOCK - 1] of Byte;
  GRepDst:    array[0..REP_BLOCK - 1] of Byte;
  GRepSum:    Integer = 0;
  GCostSum:   Integer = 0;
  GBad:       Integer = 0;
  // -repcall
  GBigSrc, GBigDst:   TBytes;
  GLoopSrc, GLoopDst: TBytes;
  GTick:              THandle;
  GTickWanted:        Integer = 0;
  GHandshakeTid:      Cardinal = 0;
  GHandshakeRounds:   Integer = 0;
  GLooperPasses:      Integer = 0;
  GStopLoopers:       Boolean = False;
  // -suspend
  GSuspendPasses:     Integer = 0;
  GSuspendDone:       Boolean = False;
  // -condcall
  GPing, GPong:       THandle;
  GStopPartner:       Boolean = False;
  GCondPasses:        Integer = 0;

procedure CheckValue(Actual, Expected: Integer);
begin
  if Actual <> Expected then
    Inc(GBad);
end;

{ --------------------------------------- threads through one breakpoint -- }

procedure NoteWho(Who: Integer);
begin
  Inc(GNoted[Who]);
end;

// The line every thread passes. The call gives the routine a frame on both
// bitnesses, so that a condition can read Who.
procedure Pass(Who: Integer);
var
  Before: Integer;
begin
  Before := GPasses[Who];                    // {BB:PASS_FIRST}
  GPasses[Who] := Before + 1;                // {BB:PASS_LINE}
  NoteWho(Who);
end;

function Noisy(Param: Pointer): Integer;
begin
  var Who := Integer(NativeInt(Param));
  while not GStopNoisy do
    Pass(Who);
  Result := 0;
end;

function Witness(Param: Pointer): Integer;
begin
  for var Round := 1 to WITNESS_PASSES do begin
    Sleep(20);
    Pass(WITNESS_ID);
  end;
  Result := 0;
end;

procedure Threads;
var
  Handles: array[1..WITNESS_ID] of THandle;
begin
  for var Who := 1 to NOISY_THREADS do begin
    var Id: TThreadID;
    Handles[Who] := BeginThread(nil, 0, Noisy, Pointer(NativeInt(Who)), 0, Id);
  end;
  // The noisy threads are in their loop before the witness starts.
  Sleep(50);
  var WitnessId: TThreadID;
  Handles[WITNESS_ID] := BeginThread(nil, 0, Witness, nil, 0, WitnessId);
  WaitForSingleObject(Handles[WITNESS_ID], INFINITE);
  GStopNoisy := True;
  WaitForMultipleObjects(NOISY_THREADS, @Handles[1], True, INFINITE);
  for var Who := 1 to WITNESS_ID do begin
    CloseHandle(Handles[Who]);
    CheckValue(GNoted[Who], GPasses[Who]);
  end;
  CheckValue(GPasses[WITNESS_ID], WITNESS_PASSES);
end;

{ ------------------------------------------------------ a rep instruction -- }

// Win64: RCX = Src, RDX = Dst, R8 = Count. Win32: EAX, EDX, ECX.
procedure RepMove(Src, Dst: Pointer; Count: NativeUInt);
{$IFDEF CPUX64}
asm
  push rsi
  push rdi
  mov  rsi, rcx
  mov  rdi, rdx
  mov  rcx, r8
  cld                                        // {BB:REP_BEFORE_64}
  rep  movsb                                 // {BB:REP_LINE_64}
  pop  rdi                                   // {BB:REP_AFTER_64}
  pop  rsi
end;
{$ELSE}
asm
  push esi
  push edi
  mov  esi, eax
  mov  edi, edx
  cld                                        // {BB:REP_BEFORE_32}
  rep  movsb                                 // {BB:REP_LINE_32}
  pop  edi                                   // {BB:REP_AFTER_32}
  pop  esi
end;
{$ENDIF}

// The same for the free-running looper of -repcall: a rep of its own, so that
// its run past it never shares an end with the handshake worker's.
procedure LoopMove(Src, Dst: Pointer; Count: NativeUInt);
{$IFDEF CPUX64}
asm
  push rsi
  push rdi
  mov  rsi, rcx
  mov  rdi, rdx
  mov  rcx, r8
  cld
  rep  movsb                                 // {BB:LOOP_REP_64}
  pop  rdi
  pop  rsi
end;
{$ELSE}
asm
  push esi
  push edi
  mov  esi, eax
  mov  edi, edx
  cld
  rep  movsb                                 // {BB:LOOP_REP_32}
  pop  edi
  pop  esi
end;
{$ENDIF}

procedure Reps;
begin
  for var Call := 1 to REP_CALLS do begin
    FillChar(GRepSrc, SizeOf(GRepSrc), Byte(Call));
    RepMove(@GRepSrc[0], @GRepDst[0], REP_BLOCK);
    GRepSum := GRepSum + GRepDst[0] + GRepDst[REP_BLOCK - 1];
  end;
  // (1 + 2 + ... + 6) twice: the first and the last byte of every copy.
  CheckValue(GRepSum, 42);
end;

{ ------------------------------------------- the cost of a pass, K threads -- }

procedure CostLine(Value: Integer);
begin
  GCostSum := GCostSum + Value;              // {BB:COST_LINE}
end;

function Idle(Param: Pointer): Integer;
begin
  WaitForSingleObject(THandle(Param), INFINITE);
  Result := 0;
end;

procedure Cost(Passes, IdleCount: Integer);
var
  Handles: array[0..MAX_IDLE - 1] of THandle;
begin
  if IdleCount > MAX_IDLE then
    IdleCount := MAX_IDLE;
  var Release := CreateEvent(nil, True, False, nil);
  for var I := 0 to IdleCount - 1 do begin
    var Id: TThreadID;
    Handles[I] := BeginThread(nil, 0, Idle, Pointer(Release), 0, Id);
  end;
  for var Pass := 1 to Passes do
    CostLine(1);
  SetEvent(Release);
  // WaitForMultipleObjects takes at most MAXIMUM_WAIT_OBJECTS handles.
  var First := 0;
  while First < IdleCount do begin
    var Count := IdleCount - First;
    if Count > MAXIMUM_WAIT_OBJECTS then
      Count := MAXIMUM_WAIT_OBJECTS;
    WaitForMultipleObjects(Count, @Handles[First], True, INFINITE);
    Inc(First, Count);
  end;
  for var I := 0 to IdleCount - 1 do
    CloseHandle(Handles[I]);
  CloseHandle(Release);
  CheckValue(GCostSum, Passes);
end;

{ ------------------------------ a rep finished inside the debugger's call -- }

// Called by the debugger on the main thread (an evaluation at a pause): long
// enough for a worker in the middle of a `rep` to finish it meanwhile.
function ProbeDelay(Ms: Integer): Integer;
begin
  if Ms > 0 then
    Sleep(Ms);
  Result := Ms;
end;

function HandshakeWorker(Param: Pointer): Integer;
begin
  for var Round := 1 to REPCALL_ROUNDS do begin
    InterlockedExchange(GTickWanted, 1);
    WaitForSingleObject(GTick, INFINITE);
    RepMove(@GBigSrc[0], @GBigDst[0], BIG_BLOCK);
    InterlockedIncrement(GHandshakeRounds);
  end;
  Result := 0;
end;

function FreeLooper(Param: Pointer): Integer;
begin
  while not GStopLoopers do begin
    LoopMove(@GLoopSrc[0], @GLoopDst[0], LOOP_BLOCK);
    InterlockedIncrement(GLooperPasses);
  end;
  Result := 0;
end;

procedure RepCall(Loopers: Integer);
var
  LooperHandles: array[0..0] of THandle;
begin
  CheckValue(ProbeDelay(0), 0);
  SetLength(GBigSrc, BIG_BLOCK);
  SetLength(GBigDst, BIG_BLOCK);
  FillChar(GBigSrc[0], BIG_BLOCK, 7);
  if Loopers > 1 then
    Loopers := 1;
  if Loopers > 0 then begin
    SetLength(GLoopSrc, LOOP_BLOCK);
    SetLength(GLoopDst, LOOP_BLOCK);
  end;
  GTick := CreateEvent(nil, False, False, nil);
  var Id: TThreadID;
  var Worker := BeginThread(nil, 0, HandshakeWorker, nil, 0, Id);
  GHandshakeTid := Id;
  for var I := 0 to Loopers - 1 do
    LooperHandles[I] := BeginThread(nil, 0, FreeLooper, nil, 0, Id);
  // In user code nearly all the time, so that a pause finds this thread where
  // a call can be made on it at once.
  while GHandshakeRounds < REPCALL_ROUNDS do
    if InterlockedExchange(GTickWanted, 0) = 1 then
      SetEvent(GTick);
  WaitForSingleObject(Worker, INFINITE);
  CloseHandle(Worker);
  GStopLoopers := True;
  for var I := 0 to Loopers - 1 do begin
    WaitForSingleObject(LooperHandles[I], INFINITE);
    CloseHandle(LooperHandles[I]);
  end;
  CloseHandle(GTick);
  CheckValue(GBigDst[0] + GBigDst[BIG_BLOCK - 1], 14);
end;

{ ------------------------------------- an owner the program keeps suspended -- }

procedure SuspendTarget;
begin
  Inc(GSuspendPasses);                       // {BB:SUSPEND_LINE}
end;

function SuspendWorker(Param: Pointer): Integer;
begin
  for var Round := 1 to SUSPEND_PASSES do begin
    Sleep(10);
    SuspendTarget;
  end;
  GSuspendDone := True;
  Result := 0;
end;

procedure SuspendCase;
begin
  var Id: TThreadID;
  var Worker := BeginThread(nil, 0, SuspendWorker, nil, 0, Id);
  // A program that suspends its worker (a snapshot, a profiler) resumes it.
  while not GSuspendDone do begin
    Sleep(5);
    ResumeThread(Worker);
  end;
  WaitForSingleObject(Worker, INFINITE);
  CloseHandle(Worker);
  CheckValue(GSuspendPasses, SUSPEND_PASSES);
end;

{ ------------------------------------- a condition that calls into the program -- }

// Called by a breakpoint condition: answers 1 when the partner thread answered.
function WaitForPartner: Integer;
begin
  SetEvent(GPing);
  if WaitForSingleObject(GPong, 2000) = WAIT_OBJECT_0 then
    Result := 1
  else
    Result := 0;
end;

function Partner(Param: Pointer): Integer;
begin
  while not GStopPartner do
    if WaitForSingleObject(GPing, 10) = WAIT_OBJECT_0 then
      SetEvent(GPong);
  Result := 0;
end;

procedure CondLine;
begin
  Inc(GCondPasses);                          // {BB:COND_LINE}
end;

procedure CondCall;
begin
  GPing := CreateEvent(nil, False, False, nil);
  GPong := CreateEvent(nil, False, False, nil);
  var Id: TThreadID;
  var PartnerThread := BeginThread(nil, 0, Partner, nil, 0, Id);
  CheckValue(WaitForPartner, 1);
  for var Pass := 1 to COND_PASSES do
    CondLine;
  GStopPartner := True;
  WaitForSingleObject(PartnerThread, INFINITE);
  CloseHandle(PartnerThread);
  CloseHandle(GPing);
  CloseHandle(GPong);
  CheckValue(GCondPasses, COND_PASSES);
end;

begin
  if FindCmdLineSwitch('threads') then
    Threads
  else if FindCmdLineSwitch('rep') then
    Reps
  else if FindCmdLineSwitch('cost') then
    Cost(StrToIntDef(ParamStr(2), 1000), StrToIntDef(ParamStr(3), 0))
  else if FindCmdLineSwitch('repcall') then
    RepCall(StrToIntDef(ParamStr(2), 0))
  else if FindCmdLineSwitch('suspend') then
    SuspendCase
  else if FindCmdLineSwitch('condcall') then
    CondCall;
  if GBad <> 0 then
    Halt(EXIT_WRONG);
end.
