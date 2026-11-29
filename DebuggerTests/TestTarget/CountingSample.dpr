program CountingSample;

// Fixture for the counting probes (DebuggerCore\CountingProbeForms.pas,
// DebuggerCore\CountingPatches.pas; docs/PROFILER_COVERAGE_PLAN.md, increment
// 10). A counting probe rewrites the program's code with a multi-byte patch
// and runs what it displaced in a trampoline, so the question this program
// answers is the plain one: does it still compute exactly what it computes
// without the debugger?
//
// THE PROGRAM KEEPS ITS OWN COUNTERS. Every statement `Tick(n);` stands alone
// on its line and adds one to GTicks[n], so a test can compare the probe count
// of that line with the number of times the program says it ran it. Tick also
// folds n into GDigest, the number the program writes out: an instruction that
// a patch makes run twice, not at all, or with a wrong operand changes it.
//
// What runs, in order: loops of every kind, a `case` dense enough for a jump
// table on x86, a nested routine, recursion, exceptions raised below a call
// that is the last statement of a line and of a routine (on x64 the return
// address of such a call is where the system unwinder reads: rule 6 of the
// jump rule), `finally` blocks run plainly and by an exception, access
// violations raised by an instruction a jump patch displaces (the fault
// redirect), calls through a procedure variable (a retargeted call through
// memory), four threads, a package loaded, unloaded and loaded again, and an
// in-process stack trace (RtlCaptureStackBackTrace plus the call-site test a
// stack tracer such as JCL's applies to every return address).
//
// Switches:
//
//   -out <path>      write the results there: digest, stack digest, valid
//                    call sites, thread results, package result, and one
//                    `tick.<n>=<count>` line per counter;
//   -wait-debugger   first wait for a debugger to attach;
//   -wait-detach     in the middle, wait until no debugger is attached any
//                    more: the second half runs through lines whose patches a
//                    clean detach must have taken back;
//   -guard           also read a guard page the program set itself, three
//                    times, and write `guard=<faults seen>/<raised in the
//                    program's own code>`.
//
// Lines marked {COUNT:n} run exactly as often as counter n says: lines no
// patch form fits, for the $CC-entered form (one of them a call through a
// register, stepped in place).
//
// Exit codes: 0 when every check of the program's own passed; 3 when an
// exception was not caught where it had to be, or a sum is wrong; 4 when the
// package could not be loaded; 5 when the results could not be written.
//
// Separate target on purpose (docs/TRAPS.md, "Fixture design"). GUI subsystem
// and silent: launched by the test runner, never shows a window.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

const
  MAX_TICK        = 127;
  THREAD_COUNT    = 4;
  THREAD_ROUNDS   = 20000;
  EXIT_WRONG      = 3;
  EXIT_NO_PACKAGE = 4;
  EXIT_NO_OUTPUT  = 5;

type
  EFixture = class(Exception);
  TPkgMake = function: NativeUInt;
  TNoteProc = procedure(Value: Integer);

var
  GTicks:       array[0..MAX_TICK] of Integer;
  GDigest:      Cardinal = 17;
  GSink:        Integer = 0;
  GBad:         Integer = 0;
  GNothing:     PInteger = nil;
  GNote:        TNoteProc = nil;
  GStackDigest: Cardinal = 0;
  GValidSites:  Integer = 0;
  GFramesInExe: Integer = 0;
  GThreadSums:  array[0..THREAD_COUNT - 1] of Cardinal;
  GPkgResult:   Integer = 0;
  GImageBase:   NativeUInt = 0;
  GImageSize:   NativeUInt = 0;

function RtlCaptureStackBackTrace(FramesToSkip, FramesToCapture: ULONG; BackTrace: Pointer;
  BackTraceHash: PULONG): Word; stdcall; external kernel32 name 'RtlCaptureStackBackTrace';

// The main thread's counter: one more run of line n, folded into the digest.
procedure Tick(Index: Integer);
begin
  AtomicIncrement(GTicks[Index]);
  GDigest := GDigest * 31 + Cardinal(Index);
end;

// A worker's counter: atomic, and kept out of the digest (the threads
// interleave).
procedure TickThread(Index: Integer);
begin
  AtomicIncrement(GTicks[Index]);
end;

procedure Fold(Value: Cardinal);
begin
  GDigest := GDigest * 37 + Value;
end;

// Changes nothing: what a debugger may evaluate without changing what the
// program computes.
function Twice(Value: Integer): Integer;
begin
  Result := Value * 2;
end;

{ --------------------------------------------------------------- loops -- }

procedure Loops;
begin
  for var I := 1 to 25 do
    Tick(1);
  var J := 0;
  while J < 17 do begin
    Tick(2);
    Inc(J);
  end;
  repeat
    Tick(3);
    Dec(J, 2);
  until J <= 0;
  for var I := 1 to 5 do Tick(4);
  for var I := 10 downto 1 do begin
    if I mod 3 = 0 then
      Continue;
    Tick(5);
    if I = 2 then
      Break;
  end;
end;

{ ------------------------------------------------- lines no patch fits -- }

// A statement too short for a jump, followed by a line of its own: no patch
// form fits it, so it is a line exact counts enter by $CC (from a copy of its
// instruction). The counter on the line below says how often it ran.
procedure ShortLines;
var
  K: Integer;
begin
  K := 0;
  while K < 9 do begin
    Inc(K);                                  // {COUNT:70}
    Tick(70);
  end;
end;

procedure IncTick71;
begin
  AtomicIncrement(GTicks[71]);
end;

// A call through a register as the first instruction of its line: no patch
// fits it, and the relocator copies no call (calls are never displaced), so
// the $CC-entered site there has no copy and is stepped in place.
procedure ThroughARegister; assembler;
asm
{$IFDEF CPUX64}
  .NOFRAME
  push rbx
  sub rsp, 32
  mov ebx, 7
@Again:
  mov rax, offset IncTick71
  call rax                                   // {COUNT:71}
  dec ebx
  jnz @Again
  add rsp, 32
  pop rbx
{$ELSE}
  push ebx
  mov ebx, 7
@Again:
  mov eax, offset IncTick71
  call eax                                   // {COUNT:71}
  dec ebx
  jnz @Again
  pop ebx
{$ENDIF}
end;

{ ---------------------------------------------------------------- case -- }

function Classify(N: Integer): Integer;
begin
  case N mod 12 of
    0:  Result := 3;
    1:  Result := 5;
    2:  Result := 7;
    3:  Result := 11;
    4:  Result := 13;
    5:  Result := 17;
    6:  Result := 19;
    7:  Result := 23;
    8:  Result := 29;
    9:  Result := 31;
    10: Result := 37;
  else
    Result := 41;
  end;
  Tick(10);
end;

procedure Cases;
begin
  for var I := 0 to 40 do
    Fold(Cardinal(Classify(I * 7 + 3)));
end;

{ -------------------------------------------------------------- nested -- }

function Nested(Base: Integer): Integer;
var
  Total: Integer;

  procedure Add(Value: Integer);
  begin
    Total := Total + Value * Base;
    Tick(12);
  end;

begin
  Total := 0;
  for var I := 1 to 10 do
    Add(I);
  Result := Total;
end;

{ ----------------------------------------------------------- recursion -- }

function Fib(N: Integer): Integer;
begin
  Tick(14);
  if N < 2 then
    Exit(N);
  Result := Fib(N - 1) + Fib(N - 2);
end;

function IsEven(N: Integer): Boolean; forward;

function IsOdd(N: Integer): Boolean;
begin
  Tick(15);
  if N = 0 then
    Exit(False);
  Result := IsEven(N - 1);
end;

function IsEven(N: Integer): Boolean;
begin
  Tick(16);
  if N = 0 then
    Exit(True);
  Result := IsOdd(N - 1);
end;

{ ---------------------------------------------------------- exceptions -- }

procedure RaiseWhen(N: Integer);
begin
  if N <> 0 then
    raise EFixture.CreateFmt('raised %d', [N]);
  Tick(20);
end;

// The call is the routine's LAST statement: on x64 its return address starts
// the epilogue, where the system unwinder looks when an exception passes.
procedure LastStatementCall(N: Integer);
begin
  Tick(21);
  RaiseWhen(N);
end;

// The call is the last statement of its LINE; another line follows. Its
// return address is that line's first instruction.
procedure LastOfLineCall(N: Integer);
var
  Doubled: Integer;
begin
  Doubled := N * 2; RaiseWhen(Doubled);
  Tick(22);
end;

// The second line's first two instructions load the pointer and read through
// it: a jump patch there displaces the read, and the access violation is
// raised in the trampoline.
procedure NilRead;
var
  P: PInteger;
begin
  P := GNothing;
  GSink := GSink + P^;
end;

procedure Exceptions;
begin
  for var I := 0 to 7 do begin
    try
      LastStatementCall(I and 1);
      Tick(23);
    except
      on E: EFixture do
        Tick(24);
    end;
    try
      LastOfLineCall(I mod 3);
      Tick(25);
    except
      on E: EFixture do
        Tick(26);
    end;
  end;
  for var I := 0 to 3 do
    try
      try
        if I = 2 then
          RaiseWhen(I);
        Tick(27);
      finally
        Tick(28);
      end;
    except
      on E: EFixture do
        Tick(29);
    end;
  for var I := 0 to 2 do
    try
      NilRead;
      Tick(30);
    except
      on E: EAccessViolation do
        Tick(31);
    end;
  if GTicks[24] + GTicks[26] + GTicks[29] + GTicks[31] <> 4 + 5 + 1 + 3 then
    Inc(GBad);
end;

{ ---------------------------------------------------------- guard pages -- }

// -guard: a guard page the program sets itself, read on a line whose first two
// instructions load the pointer and read through it (as in NilRead): a jump
// patch there displaces the read, and the guard page fault is raised in the
// trampoline. A guard page faults ONCE -- the system takes the guard away as
// it raises the fault -- so the program sees it only if the debugger sends it
// back with the guard on again. A vectored handler counts the faults and
// whether they came from the program's own code.

function AddVectoredExceptionHandler(First: ULONG; Handler: Pointer): Pointer; stdcall;
  external kernel32 name 'AddVectoredExceptionHandler';
function RemoveVectoredExceptionHandler(Handle: Pointer): ULONG; stdcall;
  external kernel32 name 'RemoveVectoredExceptionHandler';

var
  GGuarded:      PInteger = nil;
  GGuardSeen:    Integer = 0;
  GGuardInImage: Integer = 0;

function GuardHandler(Info: PExceptionPointers): Integer; stdcall;
const
  CONTINUE_SEARCH    = 0;
  CONTINUE_EXECUTION = -1;
begin
  if Info.ExceptionRecord.ExceptionCode <> STATUS_GUARD_PAGE_VIOLATION then
    Exit(CONTINUE_SEARCH);
  Inc(GGuardSeen);
  var At := NativeUInt(Info.ExceptionRecord.ExceptionAddress);
  if (At >= GImageBase) and (At < GImageBase + GImageSize) then
    Inc(GGuardInImage);
  Result := CONTINUE_EXECUTION;
end;

procedure GuardRead;
var
  P: PInteger;
begin
  P := GGuarded;
  GSink := GSink + P^;
end;

procedure GuardPages;
begin
  GGuarded := VirtualAlloc(nil, 4096, MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  var Handler := AddVectoredExceptionHandler(1, @GuardHandler);
  for var Round := 1 to 3 do begin
    var Old: DWORD;
    VirtualProtect(GGuarded, 4096, PAGE_READWRITE or PAGE_GUARD, Old);
    GuardRead;
  end;
  RemoveVectoredExceptionHandler(Handler);
end;

{ ------------------------------------------------- a procedure variable -- }

procedure Note(Value: Integer);
begin
  Tick(35);
  Fold(Cardinal(Value));
end;

procedure ThroughAVariable;
begin
  GNote := Note;
  for var I := 1 to 6 do
    GNote(I * 11);
end;

{ ------------------------------------------------------------- threads -- }

function ThreadWork(Param: Pointer): Integer;
begin
  var Index := Integer(NativeInt(Param));
  var Sum: Cardinal := Cardinal(Index) + 1;
  for var I := 1 to THREAD_ROUNDS do begin
    Sum := Sum * 7 + Cardinal(I xor Index);
    TickThread(40 + Index);
  end;
  GThreadSums[Index] := Sum;
  Result := 0;
end;

procedure Threads;
var
  Handles: array[0..THREAD_COUNT - 1] of THandle;
begin
  for var I := 0 to THREAD_COUNT - 1 do begin
    var Id: TThreadID;
    Handles[I] := BeginThread(nil, 0, ThreadWork, Pointer(NativeInt(I)), 0, Id);
  end;
  WaitForMultipleObjects(THREAD_COUNT, @Handles[0], True, INFINITE);
  for var I := 0 to THREAD_COUNT - 1 do begin
    CloseHandle(Handles[I]);
    Fold(GThreadSums[I]);
    if GTicks[40 + I] <> THREAD_ROUNDS then
      Inc(GBad);
  end;
end;

{ ------------------------------------------------------------- package -- }

procedure Package;
begin
  var Path := ExtractFilePath(ParamStr(0)) + 'TestPackage.bpl';
  for var Round := 1 to 2 do begin
    var Handle := LoadPackage(Path);
    if Handle = 0 then
      Halt(EXIT_NO_PACKAGE);
    var Make: TPkgMake;
    @Make := GetProcAddress(Handle, 'PkgMakePersistentWidget');
    if not Assigned(Make) then
      Halt(EXIT_NO_PACKAGE);
    if Make() <> 0 then
      Inc(GPkgResult);
    UnloadPackage(Handle);
    Tick(50);
  end;
end;

{ --------------------------------------------- an in-process stack trace -- }

// The test a stack tracer applies to a stack word before it takes it for a
// return address (JCL's ValidCallSite): the bytes in front of it are a call.
function IsCallSite(Address: NativeUInt): Boolean;
begin
  if PByte(Address - 5)^ = $E8 then
    Exit(True);
  for var Back in [2, 3, 6, 7] do
    if (PByte(Address - NativeUInt(Back))^ = $FF) and
       (PByte(Address - NativeUInt(Back) + 1)^ and $38 = $10) then
      Exit(True);
  Result := False;
end;

procedure CaptureStack;
var
  Frames: array[0..31] of Pointer;
begin
  var Count := RtlCaptureStackBackTrace(0, 32, @Frames[0], nil);
  var Digest: Cardinal := 0;
  for var I := 0 to Count - 1 do begin
    var Address := NativeUInt(Frames[I]);
    if (Address < GImageBase) or (Address >= GImageBase + GImageSize) then
      Continue;
    Digest := Digest * 31 + Cardinal(Address - GImageBase);
    Inc(GFramesInExe);
    if IsCallSite(Address) then
      Inc(GValidSites);
  end;
  GStackDigest := Digest;
end;

procedure Deep3;
begin
  CaptureStack;
  Tick(60);
end;

procedure Deep2;
begin
  Deep3;
  Tick(61);
end;

procedure Deep1;
begin
  Deep2;
  Tick(62);
end;

{ ---------------------------------------------------------- the frame -- }

procedure WaitForADebugger;
begin
  for var Round := 1 to 2000 do begin
    if IsDebuggerPresent then
      Break;
    Sleep(10);
  end;
  Sleep(500);
end;

procedure WaitUntilNoDebuggerIsAttached;
begin
  for var Round := 1 to 3000 do begin
    if not IsDebuggerPresent then
      Break;
    Sleep(10);
  end;
end;

function SwitchValue(const Name: string): string;
begin
  Result := '';
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-' + Name) then
      Exit(ParamStr(I + 1));
end;

procedure WriteResults;
begin
  var Path := SwitchValue('out');
  if Path = '' then
    Exit;
  var Text := Format('digest=%u'#13#10'stack=%u'#13#10'frames=%d'#13#10'valid=%d'#13#10'package=%d'#13#10'sink=%d'#13#10,
    [GDigest, GStackDigest, GFramesInExe, GValidSites, GPkgResult, GSink]);
  if GGuarded <> nil then
    Text := Text + Format('guard=%d/%d'#13#10, [GGuardSeen, GGuardInImage]);
  for var I := 0 to MAX_TICK do
    if GTicks[I] <> 0 then
      Text := Text + Format('tick.%d=%d'#13#10, [I, GTicks[I]]);
  var Bytes := TEncoding.ASCII.GetBytes(Text);
  var Handle := CreateFile(PChar(Path), GENERIC_WRITE, 0, nil, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then
    Halt(EXIT_NO_OUTPUT);
  var Written: DWORD := 0;
  WriteFile(Handle, Bytes[0], Length(Bytes), Written, nil);
  CloseHandle(Handle);
  if Written <> DWORD(Length(Bytes)) then
    Halt(EXIT_NO_OUTPUT);
end;

procedure FirstHalf;
begin
  Fold(Cardinal(Twice(21)));
  Loops;
  ShortLines;
  ThroughARegister;
  if FindCmdLineSwitch('guard') then
    GuardPages;
  Cases;
  Fold(Cardinal(Nested(3)));
  Fold(Cardinal(Fib(15)));
  if not IsEven(24) then
    Inc(GBad);
  Exceptions;
end;

procedure SecondHalf;
begin
  ThroughAVariable;
  Threads;
  Package;
  Deep1;
end;

begin
  GImageBase := HInstance;
  GImageSize := PImageNtHeaders(GImageBase + NativeUInt(PImageDosHeader(GImageBase)._lfanew)).OptionalHeader.SizeOfImage;
  if FindCmdLineSwitch('wait-debugger') then
    WaitForADebugger;
  FirstHalf;
  if FindCmdLineSwitch('wait-detach') then begin
    Tick(90);                                // {BP:CS_BEFORE_DETACH}
    WaitUntilNoDebuggerIsAttached;
  end;
  SecondHalf;
  WriteResults;                              // {BP:CS_LAST}
  if GBad <> 0 then
    Halt(EXIT_WRONG);
end.
