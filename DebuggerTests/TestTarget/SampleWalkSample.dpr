program SampleWalkSample;

// Fixture for the sampling stack walkers (DebuggerCore\SampleWalk.pas;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Sampling walkers";
// docs/PROFILER_COVERAGE_PLAN.md, increment 12).
//
// A sample can land on any instruction of a running thread, so the walkers
// have to be right where a debugger never stops: on the first byte of a
// routine, inside a prologue or an epilogue, in a routine without a frame.
// This program is the set of call chains the tests know by heart:
//
//   default run   deep recursion; leaves without a frame (one that pushes
//                 registers, one that uses EBP as a scratch register on x86);
//                 a `finally` block run plainly and by an exception (a funclet
//                 on x64), with a routine called from inside it; `except`
//                 blocks with and without `on`; a comparer the RTL calls back
//                 (TList.Sort) and an anonymous one (TArray.Sort); a callback
//                 from the operating system (EnumSystemLocales); two threads
//                 parked in the kernel (WaitForSingleObject, Sleep) while the
//                 main thread stops; and an area the tests single-step
//                 through, instruction by instruction, a call to System.Move
//                 included.
//
//   -spin <mode>  one thread that never stops running, for samples taken at
//                 random and for timing them: `leaf` (a loop round a leaf
//                 without a frame), `rtl` (Move, FillChar, IntToStr), `syscall`
//                 (SwitchToThread on every pass: on a 32-bit build the thread
//                 keeps crossing into its 64-bit half and back). The main
//                 thread waits for the debugger to end the process.
//
//   -depth <n>    the depth of the recursion of the default run (default 150)
//                 and how many frames of SpinOuter lie under the spinning loop
//                 (default 0).
//
// Separate target on purpose: adding scenarios to TestTarget shifts RSM
// per-unit import indices and perturbs first-hit marker ordering, which has
// broken unrelated tests before (docs/TRAPS.md, "Fixture design").
//
// GUI subsystem and deliberately silent: it is launched by the test runner and
// by DevTools\SampleWalkCost, which drive TDebugSession directly.

{$O-}

uses
  FixtureQuiet, System.SysUtils, System.Classes, System.Generics.Collections, System.Generics.Defaults,
  Winapi.Windows;

const
  DEFAULT_RECURSION = 150;
  SPIN_SAFETY_MS    = 120000;
  PARK_SETTLE_MS    = 150;

type
  TSpinMode = (smLeaf, smRtl, smSyscall);

var
  GSink:       Integer = 1;
  GQuit:       Boolean = False;
  GQuitEvent:  THandle = 0;
  GSpinReady:  Boolean = False;
  GSpinMode:   TSpinMode = smLeaf;
  GSpinDepth:  Integer = 0;

{ ------------------------------------------------------------- recursion -- }

function Bottom(Value: Integer): Integer;
begin
  Result := Value + GSink;                   // {BP:SW_RECURSE_BOTTOM}
end;

function Descend(Depth: Integer): Integer;
var
  Local: array[0..3] of Integer;
begin
  Local[Depth and 3] := Depth;
  if Depth <= 0 then
    Exit(Bottom(Local[0]));
  Result := Descend(Depth - 1) + Local[Depth and 3];
end;

{ ------------------------------------------------- leaves without a frame -- }

function LeafPlain(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        MOV     RAX, RCX
        ADD     RAX, 7                       // {BP:SW_LEAF_PLAIN_64}
        RET
end;
{$ELSE}
asm
        MOV     EDX, EAX
        ADD     EAX, 7                       // {BP:SW_LEAF_PLAIN_32}
        RET
end;
{$ENDIF}

// Registers pushed in front of the return address: on x86 nothing but the code
// says how far above ESP it is.
function LeafPushing(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        .PUSHNV RBX
        .PUSHNV RSI
        MOV     RBX, RCX
        LEA     RAX, [RBX + 3]               // {BP:SW_LEAF_PUSHING_64}
end;
{$ELSE}
asm
        PUSH    EBX
        PUSH    ESI
        MOV     EBX, EAX
        LEA     EAX, [EBX + 3]               // {BP:SW_LEAF_PUSHING_32}
        POP     ESI
        POP     EBX
        RET
end;
{$ENDIF}

// x86: EBP saved and then used for something else. Inside, EBP is no frame
// pointer at all, and the frame chain starts from garbage.
function LeafScratch(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        MOV     RAX, RCX
        ADD     RAX, 1                       // {BP:SW_LEAF_SCRATCH_64}
        RET
end;
{$ELSE}
asm
        PUSH    EBP
        MOV     EBP, $11223344
        ADD     EAX, 1                       // {BP:SW_LEAF_SCRATCH_32}
        POP     EBP
        RET
end;
{$ENDIF}

function CallLeaves(Value: Integer): Integer;
var
  Kept: array[0..3] of NativeInt;
begin
  Kept[0] := LeafPlain(Value);
  Kept[1] := LeafPushing(Value);
  Kept[2] := LeafScratch(Value);
  Result := Integer(Kept[0] + Kept[1] + Kept[2]);
end;

procedure RunLeaves;
begin
  GSink := GSink + CallLeaves(GSink and 15);
end;

{ ------------------------------------------------- finally and except -- }

procedure FinallyCallee(Tag: Integer);
begin
  GSink := GSink * 3 + Tag;                  // {BP:SW_FINALLY_CALLEE}
end;

procedure FinallyBlock(Fail: Boolean);
begin
  try
    GSink := GSink + 1;                      // {BP:SW_TRY_BODY}
    if Fail then
      raise EAbort.Create('through');
  finally
    FinallyCallee(5);                        // {BP:SW_FINALLY}
  end;
end;

procedure RunFinally;
begin
  FinallyBlock(False);
  try
    FinallyBlock(True);
  except
    on E: EAbort do
      GSink := GSink + 2;                    // {BP:SW_EXCEPT_ON}
  end;
  try
    FinallyBlock(True);
  except
    GSink := GSink + 3;                      // {BP:SW_EXCEPT_BARE}
  end;
end;

{ ---------------------------------------------------------- callbacks -- }

function CompareItems(A, B: Pointer): Integer;
begin
  Result := Integer(NativeInt(A) - NativeInt(B));   // {BP:SW_SORT_COMPARE}
end;

procedure RunSort;
var
  List: TList;
  I: Integer;
begin
  List := TList.Create;
  try
    for I := 1 to 8 do
      List.Add(Pointer(NativeInt((I * 7919) mod 31)));
    List.Sort(CompareItems);
    GSink := GSink + Integer(NativeInt(List[0]));
  finally
    List.Free;
  end;
end;

// The comparer is an anonymous method: called through an interface, from the
// instantiated generic sort.
procedure RunGenericSort;
var
  Items: TArray<Integer>;
  I: Integer;
begin
  SetLength(Items, 6);
  for I := 0 to High(Items) do
    Items[I] := (I * 7919) mod 31;
  TArray.Sort<Integer>(Items, TComparer<Integer>.Construct(
    function(const Left, Right: Integer): Integer
    begin
      Result := Left - Right;                // {BP:SW_ANON_COMPARE}
    end));
  GSink := GSink + Items[0];
end;

function LocaleSeen(Name: PWideChar): BOOL; stdcall;
begin
  Inc(GSink);                                // {BP:SW_OS_CALLBACK}
  Result := False;
end;

procedure RunOsCallback;
begin
  EnumSystemLocalesW(@LocaleSeen, LCID_INSTALLED);
end;

{ --------------------------------------------- threads parked in the kernel -- }

procedure WaitInKernel;
begin
  WaitForSingleObject(GQuitEvent, INFINITE);
end;

function WaiterThread(Parameter: Pointer): Integer;
begin
  WaitInKernel;
  Result := 0;
end;

procedure SleepInKernel;
begin
  while not GQuit do
    Sleep(40);
end;

function SleeperThread(Parameter: Pointer): Integer;
begin
  SleepInKernel;
  Result := 0;
end;

procedure RunParkedThreads;
var
  Handles: array[0..1] of THandle;
  ThreadId: TThreadID;
begin
  Handles[0] := BeginThread(nil, 0, WaiterThread, nil, 0, ThreadId);
  Handles[1] := BeginThread(nil, 0, SleeperThread, nil, 0, ThreadId);
  Sleep(PARK_SETTLE_MS);
  GSink := GSink + 1;                        // {BP:SW_THREADS_PARKED}
  GQuit := True;
  SetEvent(GQuitEvent);
  WaitForMultipleObjects(2, @Handles[0], True, 5000);
  CloseHandle(Handles[0]);
  CloseHandle(Handles[1]);
end;

{ ------------------------------------ the area the tests single-step through -- }

function StepLeaf(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        .PUSHNV RBX
        MOV     RBX, RCX
        LEA     RAX, [RBX + 2]
end;
{$ELSE}
asm
        PUSH    EBX
        MOV     EBX, EAX
        LEA     EAX, [EBX + 2]
        POP     EBX
        RET
end;
{$ENDIF}

function StepInner(Value: Integer): Integer;
var
  Buffer: array[0..7] of Integer;
begin
  Buffer[Value and 3] := Value;
  try
    Move(Buffer[0], Buffer[4], 4 * SizeOf(Integer));
    Result := Integer(StepLeaf(Buffer[(Value and 3) + 4])) + 1;
  finally
    Inc(GSink);
  end;
end;

function StepOuter(Value: Integer): Integer;
begin
  Result := StepInner(Value) + StepInner(Value + 1);
end;

procedure RunStepArea;
begin
  // Not the first statement: a breakpoint there is moved past the entry code,
  // differently on each bitness (docs/TRAPS.md, "Fixture design").
  Inc(GSink);
  GSink := GSink + 1;                        // {BP:SW_STEP_START}
  GSink := GSink + StepOuter(3);
  GSink := GSink + 1;                        // {BP:SW_STEP_END}
end;

{ ------------------------------------------------- a thread that never rests -- }

function SpinLeaf(Value: NativeInt): NativeInt;
{$IFDEF CPUX64}
asm
        .NOFRAME
        MOV     RAX, RCX
        MOV     EDX, 40
@Again:
        ADD     RAX, RDX
        DEC     EDX
        JNZ     @Again
        RET
end;
{$ELSE}
asm
        MOV     EDX, 40
@Again:
        ADD     EAX, EDX
        DEC     EDX
        JNZ     @Again
        RET
end;
{$ENDIF}

function SpinRtl(Round: Integer): NativeInt;
var
  Buffer: array[0..63] of Byte;
  Text: string;
begin
  FillChar(Buffer, SizeOf(Buffer), Round);
  Move(Buffer[0], Buffer[32], 32);
  Text := IntToStr(Round);
  Result := Length(Text) + Buffer[40];
end;

function SpinMiddle(Rounds: Integer): NativeInt;
var
  I: Integer;
begin
  Result := 0;
  for I := 1 to Rounds do begin
    if GSpinMode = smRtl then
      Result := Result + SpinRtl(I)
    else
      Result := Result + SpinLeaf(I);
    if GSpinMode = smSyscall then
      SwitchToThread;
  end;
end;

function SpinOuter(Depth: Integer): NativeInt;
begin
  if Depth > 0 then
    Exit(SpinOuter(Depth - 1) + 1);
  Result := 0;
  GSpinReady := True;
  while not GQuit do
    Result := Result + SpinMiddle(1000);
end;

function SpinThread(Parameter: Pointer): Integer;
begin
  Result := Integer(SpinOuter(GSpinDepth) and 1);
end;

// The value that follows a switch, or ''.
function SwitchValue(const Name: string): string;
begin
  Result := '';
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-' + Name) then
      Exit(ParamStr(I + 1));
end;

procedure RunSpin;
var
  ThreadId: TThreadID;
begin
  var Mode := SwitchValue('spin');
  if SameText(Mode, 'rtl') then
    GSpinMode := smRtl
  else if SameText(Mode, 'syscall') then
    GSpinMode := smSyscall;
  var Handle := BeginThread(nil, 0, SpinThread, nil, 0, ThreadId);
  while not GSpinReady do
    Sleep(1);
  GSink := GSink + 1;                        // {BP:SW_SPIN_READY}
  // Whoever runs this ends the process; the timeout only keeps a forgotten
  // one from spinning for ever.
  WaitForSingleObject(GQuitEvent, SPIN_SAFETY_MS);
  GQuit := True;
  WaitForSingleObject(Handle, 5000);
  CloseHandle(Handle);
end;

var
  Depth: Integer;

begin
  GQuitEvent := CreateEvent(nil, True, False, nil);
  Depth := StrToIntDef(SwitchValue('depth'), -1);
  if FindCmdLineSwitch('spin') then begin
    if Depth > 0 then
      GSpinDepth := Depth;
    RunSpin;
    Exit;
  end;
  if Depth < 0 then
    Depth := DEFAULT_RECURSION;
  GSink := GSink + 1;                        // {BP:SW_MAIN_FIRST}
  GSink := GSink + Descend(Depth);
  RunLeaves;
  RunFinally;
  RunSort;
  RunGenericSort;
  RunOsCallback;
  RunParkedThreads;
  RunStepArea;
  GSink := GSink + 1;                        // {BP:SW_MAIN_LAST}
end.
