program StepLandingSample;

// Fixture for the landing of a step that starts on a breakpoint
// (DebuggerTests\StepLandingTests.pas; docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Persistent breakpoint re-arming"). The breakpoint's byte is taken away for
// ONE instruction, and the single step that puts it back also runs the first
// instruction of the step: where that lands has to be judged like any other
// landing of the step. The shapes where it matters, each on lines of its own:
//
//   - lines of ONE instruction in a row: the landing is already the next line;
//   - a line that STARTS with a call, to a routine without locals whose first
//     instruction is, on x86, a call itself: the landing is the callee's entry;
//   - a line of several instructions: the landing is still on the line;
//   - a line whose first instruction faults: no single step comes at all;
//   - a loop whose body starts with a line of one instruction;
//   - a call through an import thunk: a step over by return address;
//   - with -threads, three threads through the same lines in a tight loop.
//
// The program checks what it computed: an instruction that a breakpoint makes
// run twice, or not at all, changes a value, and the exit code is then 3.
//
// No line a test sets a breakpoint on stands at the entry of its routine: a
// routine without a frame has its first statement there, and the engine takes
// the record at a routine's entry for the preamble and moves a breakpoint on it
// to the next line (each such routine starts with `Inc(GEntry)` instead).
// Outer stays that way on purpose: the x86 case needs its first instruction to
// be a call.
//
// Separate target on purpose (docs/TRAPS.md, "Fixture design"). GUI subsystem
// and silent: launched by the test runner, never shows a window.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

const
  LOOP_PASSES   = 3;
  FAULT_PASSES  = 2;
  THREAD_COUNT  = 3;
  THREAD_PASSES = 200000;
  EXIT_WRONG    = 3;

var
  GA:          Integer = 0;
  GB:          Integer = 0;
  GC:          Integer = 0;
  GD:          Integer = 0;
  GInner:      Integer = 0;
  GOuter:      Integer = 0;
  GFaults:     Integer = 0;
  GLoopCount:  Integer = 0;
  GLoopSum:    Integer = 0;
  GThunkSeen:  Integer = 0;
  GMark:       Integer = 0;
  GSpin:       array[1..THREAD_COUNT] of Integer;
  GNoted:      array[1..THREAD_COUNT] of Integer;
  GEntry:      Integer = 0;
  GBad:        Integer = 0;

// A routine of the system called through the import thunk the compiler writes
// for every `external` declaration.
function CallingThreadId: DWORD; stdcall; external kernel32 name 'GetCurrentThreadId';

procedure CheckValue(Actual, Expected: Integer);
begin
  if Actual <> Expected then
    Inc(GBad);
end;

{ ------------------------------------------------ lines of one instruction -- }

procedure OneInstructionLines;
begin
  Inc(GEntry);
  GA := 1;                                   // {SL:ONE_A}
  GB := 2;                                   // {SL:ONE_B}
  GC := 3;                                   // {SL:ONE_C}
  GD := GA + GB + GC;                        // {SL:MANY}
  GA := GD - 5;                              // {SL:AFTER_MANY}
end;

{ ----------------------------------------- a line that starts with a call -- }

procedure Inner;
begin
  GInner := GInner + 1;                      // {SL:INNER_BODY}
end;

// No locals and no parameters: on x86 the routine has no frame, and its first
// instruction is the call of its first line.
procedure Outer;
begin                                        // {SL:OUTER_BEGIN}
  Inner;                                     // {SL:OUTER_FIRST}
  GOuter := GOuter + 1;                      // {SL:OUTER_SECOND}
end;

procedure CallLines;
begin
  Inc(GEntry);
  GB := GB + 1;                              // {SL:BEFORE_CALL}
  Outer;                                     // {SL:CALL_LINE}
  GC := GC + 1;                              // {SL:AFTER_CALL}
end;

{ ------------------------------- a line whose first instruction faults -- }

// The second line reads through a nil pointer: the FIRST instruction of the
// line is the one that faults, which no Pascal statement guarantees.
procedure FaultOnItsSecondLine;
{$IFDEF CPUX64}
asm
        .NOFRAME
        XOR     EAX, EAX
        MOV     EAX, DWORD PTR [RAX]         // {SL:FAULT_LINE_64}
        RET
end;
{$ELSE}
asm
        XOR     EAX, EAX
        MOV     EAX, DWORD PTR [EAX]         // {SL:FAULT_LINE_32}
        RET
end;
{$ENDIF}

procedure Faults;
begin
  for var I := 1 to FAULT_PASSES do
    try
      FaultOnItsSecondLine;
    except
      on E: EAccessViolation do
        Inc(GFaults);
    end;
end;

{ ------------------------------------------------------------------- loop -- }

procedure Loop;
begin
  for var I := 1 to LOOP_PASSES do begin
    Inc(GLoopCount);                         // {SL:LOOP_ONE}
    GLoopSum := GLoopSum + I;                // {SL:LOOP_NEXT}
  end;
end;

{ ------------------------------------------------- a call through a thunk -- }

procedure CallThroughAThunk;
begin
  Inc(GEntry);
  CallingThreadId;                           // {SL:THUNK_CALL}
  Inc(GThunkSeen);                           // {SL:THUNK_AFTER}
end;

{ ---------------------------------------------------------------- threads -- }

procedure NoteWho(Who: Integer);
begin
  Inc(GNoted[Who]);
end;

// Every thread runs through these lines in a tight loop, each with its own
// counters. The call gives the routine a frame on x64: the first line is not
// at its entry.
procedure SpinPass(Who: Integer);
begin
  GMark := 7;                                // {SL:SPIN_ONE}
  GSpin[Who] := GSpin[Who] + 1;              // {SL:SPIN_NEXT}
  NoteWho(Who);                              // {SL:SPIN_CALL}
end;

function Spinner(Param: Pointer): Integer;
begin
  var Who := Integer(NativeInt(Param));
  for var I := 1 to THREAD_PASSES do
    SpinPass(Who);
  Result := 0;
end;

// THREAD_COUNT threads through one breakpoint: when one stops on it, another
// has often executed the same `int3` within the same microseconds, and its
// hit is queued behind the stop. Many passes, so that no thread runs out of
// them while the breakpoint's byte is away for another thread's instruction.
procedure Threads;
var
  Handles: array[1..THREAD_COUNT] of THandle;
begin
  for var Who := 1 to THREAD_COUNT do begin
    var Id: TThreadID;
    Handles[Who] := BeginThread(nil, 0, Spinner, Pointer(NativeInt(Who)), 0, Id);
  end;
  WaitForMultipleObjects(THREAD_COUNT, @Handles[1], True, INFINITE);
  for var Who := 1 to THREAD_COUNT do begin
    CloseHandle(Handles[Who]);
    CheckValue(GSpin[Who], THREAD_PASSES);
    CheckValue(GNoted[Who], THREAD_PASSES);
  end;
end;

{ ------------------------------------------------------------- the frame -- }

procedure Scenarios;
begin
  OneInstructionLines;
  CallLines;                                 // {SL:SCENARIO_CALL_LINES}
  Faults;
  Loop;
  CallThroughAThunk;
  CheckValue(GA, 1);
  CheckValue(GB, 3);
  CheckValue(GC, 4);
  CheckValue(GD, 6);
  CheckValue(GInner, 1);
  CheckValue(GOuter, 1);
  CheckValue(GFaults, FAULT_PASSES);
  CheckValue(GLoopCount, LOOP_PASSES);
  CheckValue(GLoopSum, 6);
  CheckValue(GThunkSeen, 1);
  CheckValue(GEntry, 3);
end;

begin
  if FindCmdLineSwitch('threads') then
    Threads
  else
    Scenarios;
  if GBad <> 0 then                          // {SL:MAIN_LAST}
    Halt(EXIT_WRONG);
end.
