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
//              wait: what a breakpoint that does not stop costs per pass with K
//              threads besides (DevTools\BreakpointHitCost).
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
  MAX_IDLE       = 64;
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
  if IdleCount > 0 then
    WaitForMultipleObjects(IdleCount, @Handles[0], True, INFINITE);
  for var I := 0 to IdleCount - 1 do
    CloseHandle(Handles[I]);
  CloseHandle(Release);
  CheckValue(GCostSum, Passes);
end;

begin
  if FindCmdLineSwitch('threads') then
    Threads
  else if FindCmdLineSwitch('rep') then
    Reps
  else if FindCmdLineSwitch('cost') then
    Cost(StrToIntDef(ParamStr(2), 1000), StrToIntDef(ParamStr(3), 0));
  if GBad <> 0 then
    Halt(EXIT_WRONG);
end.
