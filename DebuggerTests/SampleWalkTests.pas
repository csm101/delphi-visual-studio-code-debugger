unit SampleWalkTests;

// The sampling stack walkers (DebuggerCore\SampleWalk.pas;
// docs/PROFILER_COVERAGE_PLAN.md, increment 12).
//
// Two kinds of test.
//
// RULES, on a made-up image. A page of code, a function table and unwind
// information (x64) or plain code (x86) are laid out by hand, with a stack to
// match, and the walk must come out as the layout says. Each rule the walkers
// have is then taken away (TSampleModuleTable.Rules) and the same walk must come
// out DIFFERENT: the negative control is part of the test and runs every time.
//
// LIVE, on DebuggerTests\TestTarget\SampleWalkSample.dpr (and the package
// fixtures), both bitnesses, driving TDebugSession directly:
//
//   x64  the oracle is dbghelp's StackWalk64 as the engine runs it
//        (IStackSampleTarget.ReferenceWalk): frame for frame, at every stop of
//        the fixture, at every instruction of a single-stepped stretch, and at
//        thousands of random suspensions of a running thread.
//   x86  there is no such oracle. Until 0.9.4 the engine's own walk followed
//        the saved-EBP links and dropped the caller of every routine without
//        a frame; since then it is built on this very walker
//        (TWin32Debugger.WalkRawFrames), so agreeing with it proves that the
//        engine adds and loses nothing (its call-site proof, its fallbacks,
//        its dbghelp tail), not that the walker is right. That it is right
//        rests on two things: the fixture's own routines on the stack are
//        exactly the chain the source says, and that chain is, stop for stop,
//        the one the x64 run names -- which IS checked against dbghelp. The
//        saved-EBP chain alone (a table without swrCodePath) is walked over
//        the same stacks as the control: it must lose frames.
//
// Tests that run on both bitnesses COLLECT their failures instead of asserting
// per binary (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections,
  SampleWalk;

type
  [TestFixture]
  TSampleWalkTests = class
  private
    FProblems: TList<string>;
  public
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // --- 1. the x64 rules, on a made-up image ---
    [Test] procedure X64_InsideAPrologue_OnlyWhatHasRunIsUndone;
    [Test] procedure X64_InsideAnEpilogue_TheRestOfItIsRun;
    [Test] procedure X64_ChainedUnwindInformation_IsFollowed;
    [Test] procedure X64_FrameRegister_GivesTheStackPointer;
    [Test] procedure X64_SavedRegister_IsRestoredForTheCaller;
    [Test] procedure X64_MachineFrame_IsCrossed;
    [Test] procedure X64_NoFunctionEntry_IsALeaf_AndUnknownCodeTwiceEndsTheWalk;
    [Test] procedure StackBeyondTheCopy_EndsTheWalk_UnlessItMayBeRead;
    [Test] procedure Table_AWarmWalkReadsNothing_AndAnUnloadedModuleIsForgotten;

    // --- 2. the x86 rules, on a made-up image ---
    [Test] procedure X86_FramedRoutine_AtEveryPointOfItsLife_NamesItsCaller;
    [Test] procedure X86_RoutineWithoutAFrame_NamesItsCaller;
    [Test] procedure X86_RoutineWithoutAFrameBelowTheTop_KeepsItsCaller;
    [Test] procedure X86_CallThatRemovesItsArguments_IsCountedFromTheCalleesRet;
    [Test] procedure X86_SlotThatHoldsNoReturnAddress_IsNotBelieved;
    [Test] procedure X86_PathsThatDoNotGoStraightToARet;
    [Test] procedure X86_LinkOutsideEveryModule_BreaksTheChain;
    // A routine without a frame and its framed caller whose return addresses
    // the timing runtime replaced with its thunk: the walk asks the mapper for
    // the program's and is the program's chain. Controls: without the rule,
    // and for a stack whose thread is not known, it is not.
    [Test] procedure X86_AReturnAddressTheTimingThunkReplaced_IsWalkedToTheProgramsCaller;

    // --- 3. live: stops ---
    [Test] procedure Stops_EveryThreadAtEveryStop_X64AgreesWithStackWalk64_X86NamesTheSameChains;
    [Test] procedure Stops_ThreadsParkedInTheKernel_AreWalkedFromTheWaitToTheirStart;
    [Test] procedure Stops_InsideAPackage_AreWalkedIntoTheHost;
    [Test] procedure Stops_PackageLoadedUnloadedLoadedAgain_TheTableFollows;

    // --- 4. live: where a debugger never stops ---
    [Test] procedure SingleStepped_ThroughProloguesEpiloguesAndLeaves_EveryInstructionIsWalkedRight;
    [Test] procedure RandomSuspensions_OfARunningThread_AreWalkedRight;
    [Test] procedure Win32_PlainSuspendThread_GivesAContextAsGoodAsWow64SuspendThread;
    [Test] procedure Code_UnderABreakpoint_IsReadAsTheProgramsOwn;

    // --- 5. the capture ---
    [Test] procedure Capture_CopySmallerThanTheStack_EndsAtTheCopyWithACorrectPrefix;
    [Test] procedure Capture_StackPointerOutsideTheStack_IsDiscardedAndCounted;
  end;

implementation

uses
  Winapi.Windows,
  DebugTarget, DebugInfoTypes, DebugSessionTypes, DebugSession, ZydisApi;

const
  STOP_TIMEOUT_MS = 30000;
  MAX_FRAMES      = 512;
  SAMPLE_NAME     = 'SampleWalkSample';
  SAMPLE_SOURCE   = 'SampleWalkSample.dpr';
  MAIN_BLOCK      = 'Samplewalksample';
  // What the fixture is built with.
  RECURSION_DEPTH = 150;

{ ========================================================================== }
{ a made-up image                                                            }
{ ========================================================================== }

const
  IMG_TEXT  = $1000;
  IMG_PDATA = $3000;
  IMG_XDATA = $4000;
  IMG_SIZE  = $5000;
  IMG64_BASE = UInt64($7FF600000000);
  IMG32_BASE = UInt64($00400000);
  STACK64_BASE = UInt64($000000C000100000);
  STACK32_BASE = UInt64($0012F000);
  REG_SP = 4;
  REG_FP = 5;

type
  // A module that exists only as bytes: headers, one executable section full of
  // `nop`, a function table and room for unwind information. Reads are counted.
  TFakeImage = class
  public
    Base:      UInt64;
    Bytes:     TBytes;
    Reads:     Integer;
    Mapped:    Boolean;
    Is64:      Boolean;
    FuncCount: Integer;
    constructor Create(ABase: UInt64; AIs64: Boolean);
    procedure Put(Rva: Cardinal; const Data: array of Byte);
    procedure PutU32(Rva, Value: Cardinal);
    procedure Call(Rva, TargetRva: Cardinal);
    procedure Func(BeginRva, EndRva, UnwindRva: Cardinal);
    function VA(Rva: Cardinal): UInt64;
    function Reader: TSampleReadProc;
    function NewTable(Rules: TSampleWalkRules): TSampleModuleTable;
  end;

  // A stack that exists only as bytes, in words of the target's size.
  TFakeStack = class
  public
    Base:     UInt64;
    Data:     TBytes;
    WordSize: Integer;
    constructor Create(ABase: UInt64; Slots, AWordSize: Integer);
    procedure Put(Slot: Integer; Value: UInt64);
    function SlotVA(Slot: Integer): UInt64;
    function View(CopyBytes: Integer = -1): TSampleStack;
    function Reader: TSampleReadProc;
  end;

constructor TFakeImage.Create(ABase: UInt64; AIs64: Boolean);
const
  NT = $80;
  SECTION_BYTES = 40;
begin
  inherited Create;
  Base   := ABase;
  Is64   := AIs64;
  Mapped := True;
  SetLength(Bytes, IMG_SIZE);
  FillChar(Bytes[IMG_TEXT], IMG_PDATA - IMG_TEXT, $90);
  PWord(@Bytes[0])^ := $5A4D;
  PCardinal(@Bytes[$3C])^ := NT;
  PCardinal(@Bytes[NT])^ := $4550;
  var OptionalSize: Word := $E0;
  var Magic: Word := $10B;
  var Machine: Word := $14C;
  if Is64 then begin
    OptionalSize := $F0;
    Magic   := $20B;
    Machine := $8664;
  end;
  PWord(@Bytes[NT + 4])^  := Machine;
  PWord(@Bytes[NT + 6])^  := 3;
  PWord(@Bytes[NT + 20])^ := OptionalSize;
  var Optional := NT + 24;
  PWord(@Bytes[Optional])^ := Magic;
  if Is64 then
    PCardinal(@Bytes[Optional + 112 + 3 * 8])^ := IMG_PDATA;
  var Sections := Optional + OptionalSize;
  // .text
  PCardinal(@Bytes[Sections + 8])^  := IMG_PDATA - IMG_TEXT;
  PCardinal(@Bytes[Sections + 12])^ := IMG_TEXT;
  PCardinal(@Bytes[Sections + 36])^ := $60000020;
  // .pdata and .xdata: data
  PCardinal(@Bytes[Sections + SECTION_BYTES + 8])^  := IMG_XDATA - IMG_PDATA;
  PCardinal(@Bytes[Sections + SECTION_BYTES + 12])^ := IMG_PDATA;
  PCardinal(@Bytes[Sections + SECTION_BYTES + 36])^ := $40000040;
  PCardinal(@Bytes[Sections + 2 * SECTION_BYTES + 8])^  := IMG_SIZE - IMG_XDATA;
  PCardinal(@Bytes[Sections + 2 * SECTION_BYTES + 12])^ := IMG_XDATA;
  PCardinal(@Bytes[Sections + 2 * SECTION_BYTES + 36])^ := $40000040;
end;

procedure TFakeImage.Put(Rva: Cardinal; const Data: array of Byte);
begin
  Move(Data[0], Bytes[Rva], Length(Data));
end;

procedure TFakeImage.PutU32(Rva, Value: Cardinal);
begin
  PCardinal(@Bytes[Rva])^ := Value;
end;

// `call rel32` at Rva. The rel32 of a call backwards is negative, stored modulo
// 2^32: computed signed and cast, which the runner's overflow checking allows.
procedure TFakeImage.Call(Rva, TargetRva: Cardinal);
begin
  Bytes[Rva] := $E8;
  PCardinal(@Bytes[Rva + 1])^ := Cardinal(Int64(TargetRva) - Int64(Rva) - 5);
end;

// One function-table entry. Entries are added in address order.
procedure TFakeImage.Func(BeginRva, EndRva, UnwindRva: Cardinal);
const
  DIRECTORY_SIZE = $80 + 24 + 112 + 3 * 8 + 4;
begin
  var At := IMG_PDATA + 12 * FuncCount;
  PutU32(At, BeginRva);
  PutU32(At + 4, EndRva);
  PutU32(At + 8, UnwindRva);
  Inc(FuncCount);
  PutU32(DIRECTORY_SIZE, 12 * FuncCount);
end;

function TFakeImage.VA(Rva: Cardinal): UInt64;
begin
  Result := Base + Rva;
end;

function TFakeImage.Reader: TSampleReadProc;
begin
  Result :=
    function(At: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      if (not Mapped) or (At < Base) or (At - Base + Size > UInt64(Length(Bytes))) then
        Exit(False);
      Inc(Reads);
      Move(Bytes[At - Base], Buf^, Size);
      Result := True;
    end;
end;

function TFakeImage.NewTable(Rules: TSampleWalkRules): TSampleModuleTable;
begin
  Result := TSampleModuleTable.Create(Is64, Reader());
  Result.Rules := Rules;
  Result.AddModule(Base, Length(Bytes), 'made-up');
end;

constructor TFakeStack.Create(ABase: UInt64; Slots, AWordSize: Integer);
begin
  inherited Create;
  Base     := ABase;
  WordSize := AWordSize;
  SetLength(Data, Slots * AWordSize);
  // Nothing on a real stack is conveniently zero.
  for var I := 0 to Slots - 1 do
    Put(I, $5A5A0000 + Cardinal(I));
end;

procedure TFakeStack.Put(Slot: Integer; Value: UInt64);
begin
  Move(Value, Data[Slot * WordSize], WordSize);
end;

function TFakeStack.SlotVA(Slot: Integer): UInt64;
begin
  Result := Base + UInt64(Slot * WordSize);
end;

function TFakeStack.View(CopyBytes: Integer): TSampleStack;
begin
  Result.BaseVA  := Base;
  Result.Data    := @Data[0];
  Result.Size    := Length(Data);
  Result.LimitVA := Base + UInt64(Length(Data));
  Result.ThreadId := 0;
  if CopyBytes >= 0 then
    Result.Size := CopyBytes;
end;

function TFakeStack.Reader: TSampleReadProc;
begin
  Result :=
    function(At: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      if (At < Base) or (At - Base + Size > UInt64(Length(Data))) then
        Exit(False);
      Move(Data[At - Base], Buf^, Size);
      Result := True;
    end;
end;

function FramesText(const Frames: array of UInt64): string;
begin
  Result := '';
  for var Frame in Frames do
    Result := Result + '$' + IntToHex(Frame, 1) + ' ';
  Result := Result.Trim;
  if Result = '' then
    Result := '(none)';
end;

function SameFrames(const A: TArray<UInt64>; const B: array of UInt64): Boolean;
begin
  if Length(A) <> Length(B) then
    Exit(False);
  for var I := 0 to High(A) do
    if A[I] <> B[I] then
      Exit(False);
  Result := True;
end;

function RegistersAt(Pc, Sp, Fp: UInt64): TSampleRegisters;
begin
  Result := Default(TSampleRegisters);
  Result.Pc := Pc;
  Result.Gpr[REG_SP] := Sp;
  Result.Gpr[REG_FP] := Fp;
end;

const
  ALL_RULES = [Low(TSampleWalkRule)..High(TSampleWalkRule)];

// One walk on a made-up image with every rule; then, for each rule in Without,
// the same walk on a table that lacks it, which must NOT give the expected
// frames. Returns the outcome of the walk with every rule.
function ExpectWalk(Fixture: TSampleWalkTests; const Caption: string; Image: TFakeImage; Stack: TFakeStack;
  const Regs: TSampleRegisters; const Expected: array of UInt64; ExpectedEnding: TSampleWalkEnd;
  Without: TSampleWalkRules = []): TSampleWalk;
begin
  var Table := Image.NewTable(ALL_RULES);
  try
    var Frames := Table.WalkToArray(Regs, Stack.View, Result, 32);
    Fixture.Check(SameFrames(Frames, Expected) and (Result.Ending = ExpectedEnding),
      Format('%s: walked %s ending %s, expected %s ending %s', [Caption, FramesText(Frames),
        SampleWalkEndName(Result.Ending), FramesText(Expected), SampleWalkEndName(ExpectedEnding)]));
  finally
    Table.Free;
  end;
  for var Rule := Low(TSampleWalkRule) to High(TSampleWalkRule) do begin
    if not (Rule in Without) then
      Continue;
    var Control := Image.NewTable(ALL_RULES - [Rule]);
    try
      var Outcome: TSampleWalk;
      var Frames := Control.WalkToArray(Regs, Stack.View, Outcome, 32);
      Fixture.Check(not SameFrames(Frames, Expected),
        Format('%s: negative control: without rule %d the walk is still %s', [Caption, Ord(Rule), FramesText(Frames)]));
    finally
      Control.Free;
    end;
  end;
end;

const
  // The x64 image: where its functions are.
  X_F      = $1000;   // push rbp; sub rsp,20h; nop x3; add rsp,20h; pop rbp; ret
  X_G      = $1100;   // the caller of all of them: no prologue
  X_G_RET  = $1110;
  X_T      = $1200;   // sub rsp,28h; ...; add rsp,28h; jmp F (a tail call)
  X_J      = $1300;   // sub rsp,28h; jmp inside itself
  X_C      = $1400;   // sub rsp,38h: the primary entry of a function in two parts
  X_C2     = $1500;   // its second part, with chained unwind information
  X_R      = $1600;   // push rbp; sub rsp,30h; lea rbp,[rsp+20h]: a frame register
  X_R_RET  = $1620;
  X_M      = $1700;   // entered through a machine frame
  X_V      = $1800;   // sub rsp,28h; mov [rsp+20h],rbp: a register saved by a store
  X_LEAF   = $1900;   // code with no function entry

function MakeX64Image: TFakeImage;
begin
  Result := TFakeImage.Create(IMG64_BASE, True);
  Result.Put(X_F, [$55, $48, $83, $EC, $20, $90, $90, $90, $48, $83, $C4, $20, $5D, $C3]);
  Result.Put(X_T, [$48, $83, $EC, $28]);
  Result.Put(X_T + $10, [$48, $83, $C4, $28, $E9]);
  Result.PutU32(X_T + $15, Cardinal(X_F - (X_T + $19)));
  Result.Put(X_J, [$48, $83, $EC, $28, $EB, $02]);
  Result.Put(X_C, [$48, $83, $EC, $38]);
  Result.Put(X_R, [$55, $48, $83, $EC, $30, $48, $8D, $6C, $24, $20]);
  Result.Put(X_V, [$48, $83, $EC, $28, $48, $89, $6C, $24, $20]);

  // UNWIND_INFO: version and flags, size of prologue, count of codes, frame
  // register and offset; then (offset in prologue, operation) pairs.
  Result.Put(IMG_XDATA + $00, [$01, $05, $02, $00,  $05, $32,  $01, $50]);            // F
  Result.Put(IMG_XDATA + $10, [$01, $00, $00, $00]);                                  // G
  Result.Put(IMG_XDATA + $20, [$01, $04, $01, $00,  $04, $42,  $00, $00]);            // T and J
  Result.Put(IMG_XDATA + $40, [$01, $04, $01, $00,  $04, $62,  $00, $00]);            // C
  Result.Put(IMG_XDATA + $50, [$21, $00, $00, $00]);                                  // C2: chained...
  Result.PutU32(IMG_XDATA + $54, X_C);                                                // ...to C's entry
  Result.PutU32(IMG_XDATA + $58, X_C + $10);
  Result.PutU32(IMG_XDATA + $5C, IMG_XDATA + $40);
  Result.Put(IMG_XDATA + $70, [$01, $0A, $03, $25,  $0A, $03,  $05, $52,  $01, $50,  $00, $00]);   // R
  Result.Put(IMG_XDATA + $90, [$01, $00, $01, $00,  $00, $0A,  $00, $00]);            // M
  Result.Put(IMG_XDATA + $A0, [$01, $09, $03, $00,  $09, $54, $04, $00,  $04, $42,  $00, $00]);    // V

  Result.Func(X_F, X_F + $0E, IMG_XDATA + $00);
  Result.Func(X_G, X_G + $20, IMG_XDATA + $10);
  Result.Func(X_T, X_T + $20, IMG_XDATA + $20);
  Result.Func(X_J, X_J + $20, IMG_XDATA + $20);
  Result.Func(X_C, X_C + $10, IMG_XDATA + $40);
  Result.Func(X_C2, X_C2 + $10, IMG_XDATA + $50);
  Result.Func(X_R, X_R + $30, IMG_XDATA + $70);
  Result.Func(X_M, X_M + $10, IMG_XDATA + $90);
  Result.Func(X_V, X_V + $20, IMG_XDATA + $A0);
end;

const
  // The x86 image.
  E_MAIN    = $1000;   // push ebp; mov ebp,esp; call A; mov esp,ebp; pop ebp; ret
  E_MAIN_R  = $1008;
  E_A       = $1100;   // framed; one call after another
  E_A_B     = $110B;   // ...the return addresses of those calls
  E_A_FL    = $1110;
  E_A_SCR   = $1115;
  E_A_OUT   = $111A;
  E_A_STD   = $111F;
  E_A_IND   = $1124;
  E_A_COND  = $1129;
  E_A_FIN   = $112E;
  E_B       = $1200;   // push ebp; mov ebp,esp; nop; mov esp,ebp; pop ebp; ret
  E_FL      = $1300;   // push ebx; push esi; nop; pop esi; pop ebx; ret
  E_SCR     = $1400;   // push ebp; mov ebp,imm32; nop; pop ebp; ret
  E_MID     = $1500;   // push ebx; call C; pop ebx; ret 8
  E_MID_R   = $1506;
  E_C       = $1600;   // framed, like B
  E_STD     = $1700;   // push ebx; push 1; call SC; pop ebx; ret
  E_SC      = $1780;   // ret 4
  E_IND     = $1800;   // push ebp; mov ebp,esp; nop; jmp eax
  E_COND    = $1900;   // push ebx; a loop left only by a conditional jump; pop ebx; ret
  E_FIN     = $1A00;   // framed; a `finally` block left the dcc32 way
  E_OUT     = $1B00;   // push ebx; call MID; pop ebx; ret
  E_OUT_R   = $1B06;

function MakeX86Image: TFakeImage;
begin
  Result := TFakeImage.Create(IMG32_BASE, False);
  Result.Put(E_MAIN, [$55, $8B, $EC]);
  Result.Call(E_MAIN + 3, E_A);
  Result.Put(E_MAIN_R, [$8B, $E5, $5D, $C3]);

  Result.Put(E_A, [$55, $8B, $EC, $83, $EC, $08]);
  Result.Call(E_A + $06, E_B);
  Result.Call(E_A + $0B, E_FL);
  Result.Call(E_A + $10, E_SCR);
  Result.Call(E_A + $15, E_OUT);
  Result.Call(E_A + $1A, E_STD);
  Result.Call(E_A + $1F, E_IND);
  Result.Call(E_A + $24, E_COND);
  Result.Call(E_A + $29, E_FIN);
  Result.Put(E_A + $2E, [$8B, $E5, $5D, $C3]);

  Result.Put(E_B, [$55, $8B, $EC, $90, $8B, $E5, $5D, $C3]);
  Result.Put(E_FL, [$53, $56, $90, $5E, $5B, $C3]);
  Result.Put(E_SCR, [$55, $BD, $44, $33, $22, $11, $90, $5D, $C3]);
  Result.Put(E_MID, [$53]);
  Result.Call(E_MID + 1, E_C);
  Result.Put(E_MID_R, [$5B, $C2, $08, $00]);
  Result.Put(E_C, [$55, $8B, $EC, $90, $8B, $E5, $5D, $C3]);
  Result.Put(E_STD, [$53, $6A, $01]);
  Result.Call(E_STD + 3, E_SC);
  Result.Put(E_STD + 8, [$5B, $C3]);
  Result.Put(E_SC, [$C2, $04, $00]);
  Result.Put(E_IND, [$55, $8B, $EC, $90, $FF, $E0]);
  Result.Put(E_COND, [$53, $90, $74, $02, $EB, $FB, $5B, $C3]);
  // push <continuation>; nop; pop eax; jmp eax; jmp <handler>; jmp <block>;
  // and the continuation.
  Result.Put(E_FIN, [$55, $8B, $EC, $68]);
  Result.PutU32(E_FIN + 4, Cardinal(IMG32_BASE) + E_FIN + $13);
  Result.Put(E_FIN + 8, [$90, $58, $FF, $E0, $E9, $00, $00, $00, $00, $EB, $F5, $8B, $E5, $5D, $C3]);
  Result.Put(E_OUT, [$53]);
  Result.Call(E_OUT + 1, E_MID);
  Result.Put(E_OUT_R, [$5B, $C3]);
end;

const
  // The x86 stack every test builds on: A's frame and Main's above whatever
  // the test puts on top.
  S_A_FRAME    = 20;
  S_MAIN_FRAME = 24;
  S_SLOTS      = 32;

function MakeX86Stack(Image: TFakeImage): TFakeStack;
begin
  Result := TFakeStack.Create(STACK32_BASE, S_SLOTS, 4);
  Result.Put(S_A_FRAME, Result.SlotVA(S_MAIN_FRAME));
  Result.Put(S_A_FRAME + 1, Image.VA(E_MAIN_R));
  Result.Put(S_MAIN_FRAME, 0);
  Result.Put(S_MAIN_FRAME + 1, 0);
end;

{ ========================================================================== }
{ a live target                                                              }
{ ========================================================================== }

type
  TTargetBinary = record
    Caption:    string;
    Exe:        string;
    Map:        string;
    Rsm:        string;
    SourceRoot: string;
    Is64:       Boolean;
  end;

  // A debug session on a fixture, and the sampling side beside it.
  TRig = class
  private
    FFrames: TArray<UInt64>;
    procedure HandleExit(ExitCode: Integer);
  public
    Binary:   TTargetBinary;
    Session:  TDebugSession;
    Target:   IStackSampleTarget;
    Table:    TSampleModuleTable;
    // x86: the same modules walked by the saved-EBP links alone, the walk the
    // engine made before 0.9.4. The control of every comparison.
    BareChain: TSampleModuleTable;
    Sampler:  TStackSampler;
    Exited:   Boolean;
    ExitCode: Integer;
    constructor Create(const ABinary: TTargetBinary; const Args: string);
    destructor Destroy; override;
    procedure SetLines(const SourceName: string; const Lines: TArray<Integer>);
    function RunToNextStop: Boolean;
    procedure PumpFor(Milliseconds: Cardinal);
    procedure Attach;
    function NewTable(Rules: TSampleWalkRules): TSampleModuleTable;
    function Walk(const Ref: TSampleThreadRef; out Shot: TSampleShot): TArray<UInt64>;
    function WalkAgain(ATable: TSampleModuleTable; const Shot: TSampleShot): TArray<UInt64>;
    function Reference(const Ref: TSampleThreadRef): TArray<UInt64>;
    function StoppedRef: TSampleThreadRef;
    function CurrentLine: Integer;
    function RoutineOf(VA: UInt64): string;
    function ModuleOf(VA: UInt64): string;
    function InMainImage(VA: UInt64): Boolean;
    function Describe(const Frames: TArray<UInt64>): string;
    function OwnChain(const Frames: TArray<UInt64>): string;
  end;

const
  // The routines of SampleWalkSample.dpr. What a stack shows of them, in
  // order, is the chain the source says.
  OWN_ROUTINES: array[0..30] of string = ('Bottom', 'Descend', 'LeafPlain', 'LeafPushing', 'LeafScratch',
    'CallLeaves', 'RunLeaves', 'FinallyCallee', 'FinallyBlock', 'RunFinally', 'CompareItems', 'RunSort',
    'RunGenericSort', 'LocaleSeen', 'RunOsCallback', 'WaitInKernel', 'WaiterThread', 'SleepInKernel',
    'SleeperThread', 'RunParkedThreads', 'StepLeaf', 'StepInner', 'StepOuter', 'RunStepArea', 'SpinLeaf',
    'SpinRtl', 'SpinMiddle', 'SpinOuter', 'SpinThread', 'RunSpin', MAIN_BLOCK);
  ANONYMOUS_BODY = 'RunGenericSort$Body';

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function BitnessDir(Is64: Boolean): string;
begin
  Result := 'Win32';
  if Is64 then
    Result := 'Win64';
end;

function FixtureBinary(const Name: string; Is64: Boolean): TTargetBinary;
begin
  Result := Default(TTargetBinary);
  Result.Caption    := Name + ' ' + BitnessDir(Is64);
  Result.Exe        := TargetDir + BitnessDir(Is64) + '\Debug\' + Name + '.exe';
  Result.Map        := ChangeFileExt(Result.Exe, '.map');
  Result.Rsm        := ChangeFileExt(Result.Exe, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Is64       := Is64;
end;

// TestHost.exe loads TestSubject.bpl, which holds the units of TestTarget.
function HostBinary(Is64: Boolean): TTargetBinary;
begin
  Result := Default(TTargetBinary);
  Result.Caption    := 'package host ' + BitnessDir(Is64);
  Result.Exe        := RepoRoot + 'DebuggerTests\TestHost\' + BitnessDir(Is64) + '\Debug\TestHost.exe';
  Result.Map        := ChangeFileExt(Result.Exe, '.map');
  Result.Rsm        := ChangeFileExt(Result.Exe, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Is64       := Is64;
end;

// Line of every {BP:MARKER} comment of a source file, by marker.
function MarkersOf(const SourcePath: string): TDictionary<string, Integer>;
begin
  Result := TDictionary<string, Integer>.Create;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(SourcePath);
    for var I := 0 to Lines.Count - 1 do begin
      var Open := Lines[I].IndexOf('{BP:');
      if Open < 0 then
        Continue;
      var Close := Lines[I].IndexOf('}', Open);
      if Close > Open then
        Result.AddOrSetValue(Lines[I].Substring(Open + 4, Close - Open - 4), I + 1);
    end;
  finally
    Lines.Free;
  end;
end;

function MarkerLine(const SourcePath, Marker: string): Integer;
begin
  var Markers := MarkersOf(SourcePath);
  try
    Assert.IsTrue(Markers.TryGetValue(Marker, Result), Format('marker %s not found in %s', [Marker, SourcePath]));
  finally
    Markers.Free;
  end;
end;

// The marker on a line of a source file, without the bitness suffix; '' when
// there is none.
function MarkerAt(Markers: TDictionary<string, Integer>; Line: Integer): string;
begin
  Result := '';
  for var Pair in Markers do
    if Pair.Value = Line then
      Result := Pair.Key;
  if Result.EndsWith('_64') or Result.EndsWith('_32') then
    Result := Result.Substring(0, Result.Length - 3);
end;

// What a live test measured, in the worker's console log
// (DebuggerTests\Win64\Debug\RunTests_*.log): the numbers behind a green run.
procedure Note(const Text: string);
begin
  Writeln('[SampleWalk] ', Text);
end;

function FramesEqual(const A, B: TArray<UInt64>): Boolean;
begin
  if Length(A) <> Length(B) then
    Exit(False);
  for var I := 0 to High(A) do
    if A[I] <> B[I] then
      Exit(False);
  Result := True;
end;

function IsPrefixOf(const Prefix, Whole: TArray<UInt64>): Boolean;
begin
  if Length(Prefix) > Length(Whole) then
    Exit(False);
  for var I := 0 to High(Prefix) do
    if Prefix[I] <> Whole[I] then
      Exit(False);
  Result := True;
end;

{ TRig }

constructor TRig.Create(const ABinary: TTargetBinary; const Args: string);
begin
  inherited Create;
  Binary := ABinary;
  Assert.IsTrue(FileExists(Binary.Exe),
    Binary.Caption + ': fixture missing at ' + Binary.Exe + ' -- run build_and_run.bat');
  SetLength(FFrames, MAX_FRAMES);
  Session := TDebugSession.Create;
  Session.OnSessionExited := HandleExit;
  var Opts := Default(TLaunchOptions);
  Opts.ExePath    := Binary.Exe;
  Opts.MapPath    := Binary.Map;
  Opts.RsmPath    := Binary.Rsm;
  Opts.SourceRoot := Binary.SourceRoot;
  Opts.Args       := Args;
  // The fixtures raise on purpose.
  Opts.ExceptionFilters    := Default(TExceptionFilters);
  Opts.ExceptionFiltersSet := True;
  Assert.IsTrue(Session.Launch(Opts), Binary.Caption + ': Launch returned False');
  Assert.IsTrue(Supports(Session.Debugger, IStackSampleTarget, Target),
    'the engine does not implement IStackSampleTarget');
end;

destructor TRig.Destroy;
begin
  Sampler.Free;
  Table.Free;
  BareChain.Free;
  Target := nil;
  if Session <> nil then begin
    if not Session.HasExited then
      Session.Terminate;
    Session.Free;
  end;
  inherited;
end;

procedure TRig.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Self.ExitCode := ExitCode;
end;

procedure TRig.SetLines(const SourceName: string; const Lines: TArray<Integer>);
begin
  var Specs: TArray<TBpLineSpec> := nil;
  for var Line in Lines do begin
    var Spec := Default(TBpLineSpec);
    Spec.Line := Line;
    Specs := Specs + [Spec];
  end;
  Session.SetBreakpoints(SourceName, Specs);
  if Session.State = dsStopped then
    Session.Pump;
end;

function TRig.RunToNextStop: Boolean;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  if Session.State = dsStopped then begin
    Session.ContinueExecution;
    // The state may still read dsStopped until the pump has run once.
    while (Session.State = dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
      Session.Pump;
  end;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

procedure TRig.PumpFor(Milliseconds: Cardinal);
begin
  var Deadline := GetTickCount64 + Milliseconds;
  while (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

function TRig.NewTable(Rules: TSampleWalkRules): TSampleModuleTable;
begin
  var Reader: TSampleReadProc :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      Result := Target.ReadProgramBytes(VA, Buf, Size);
    end;
  Result := TSampleModuleTable.Create(Target.SampleTargetIs64Bit, Reader);
  Result.Rules := Rules;
  Result.SyncModules(Target.SampleModules);
end;

// The table and the sampler exist from the first stop on: the process handle
// and the bitness are known then. Called at every stop, it keeps the table in
// step with the modules of the process.
procedure TRig.Attach;
begin
  if Table = nil then begin
    Table   := NewTable(ALL_RULES);
    Sampler := TStackSampler.Create(Target.SampleProcessHandle, Target.SampleTargetIs64Bit, Table);
    Sampler.PcMapper := Target.SamplePcMapper;
    if not Target.SampleTargetIs64Bit then
      BareChain := NewTable(ALL_RULES - [swrCodePath]);
  end;
  Table.SyncModules(Target.SampleModules);
  if BareChain <> nil then
    BareChain.SyncModules(Target.SampleModules);
end;

function TRig.Walk(const Ref: TSampleThreadRef; out Shot: TSampleShot): TArray<UInt64>;
begin
  var Thread := Sampler.DescribeThread(Ref.ThreadId, Ref.Handle);
  Result := nil;
  if Sampler.Sample(Thread, @FFrames[0], MAX_FRAMES, Shot) then
    Result := Copy(FFrames, 0, Shot.Walk.Count);
end;

// The stack captured for Shot, walked by another table.
function TRig.WalkAgain(ATable: TSampleModuleTable; const Shot: TSampleShot): TArray<UInt64>;
begin
  var Outcome: TSampleWalk;
  Result := ATable.WalkToArray(Shot.Regs, Shot.Stack, Outcome, MAX_FRAMES);
end;

function TRig.Reference(const Ref: TSampleThreadRef): TArray<UInt64>;
begin
  var Origins: TArray<string>;
  Result := Target.ReferenceWalk(Ref.Handle, MAX_FRAMES, Origins);
end;

function TRig.StoppedRef: TSampleThreadRef;
begin
  Result := Default(TSampleThreadRef);
  var StoppedId := Session.GetStoppedThreadId;
  for var Ref in Target.SampleThreads do
    if Ref.ThreadId = StoppedId then
      Result := Ref;
end;

function TRig.CurrentLine: Integer;
begin
  var FunctionName, SourceFile: string;
  Result := 0;
  Session.GetCurrentLocation(FunctionName, SourceFile, Result);
end;

// The name of the routine an address lies in, generic arguments and the
// compiler's marks for them removed (the two bitnesses spell them
// differently); '' when it has none.
function TRig.RoutineOf(VA: UInt64): string;
begin
  if (not Session.DebugInfo.RvaToFunctionName(Session.Debugger.VAToRva(VA), Result)) then
    Exit('');
  Result := Result.Replace('%', '');
  var Open := Result.IndexOf('<');
  var Close := Result.LastIndexOf('>');
  if (Open >= 0) and (Close > Open) then
    Result := Result.Remove(Open, Close - Open + 1);
end;

// The file name of the module an address lies in: '' for the main image, '?'
// for no module at all.
function TRig.ModuleOf(VA: UInt64): string;
begin
  var Info: TSampleModuleInfo;
  if not Table.TryGetModule(VA, Info) then
    Exit('?');
  Result := Info.Name;
end;

function TRig.InMainImage(VA: UInt64): Boolean;
begin
  Result := ModuleOf(VA) = '';
end;

function TRig.Describe(const Frames: TArray<UInt64>): string;
begin
  Result := '';
  for var Frame in Frames do begin
    var Name := RoutineOf(Frame);
    var Module := ModuleOf(Frame);
    if Module = '' then
      Module := 'exe';
    if Name = '' then
      Name := '$' + IntToHex(Frame, 1);
    Result := Result + Module + '!' + Name + ' < ';
  end;
  Result := Result + '(end)';
end;

// The fixture's own routines on a stack, top first, a routine that appears
// several times in a row named once.
function TRig.OwnChain(const Frames: TArray<UInt64>): string;
begin
  Result := '';
  var Last := '';
  for var Frame in Frames do begin
    if not InMainImage(Frame) then
      Continue;
    var Name := RoutineOf(Frame);
    var Own := '';
    if Name.StartsWith('RunGenericSort$') then
      Own := ANONYMOUS_BODY
    else
      for var Routine in OWN_ROUTINES do
        if SameText(Routine, Name) then
          Own := Routine;
    if (Own = '') or (Own = Last) then
      Continue;
    Last := Own;
    if Result <> '' then
      Result := Result + ' < ';
    Result := Result + Own;
  end;
end;

{ TSampleWalkTests }

procedure TSampleWalkTests.Setup;
begin
  FProblems := TList<string>.Create;
  // The instruction steps of this unit need the disassembler, and its load
  // latch is process-wide (docs/TRAPS.md).
  ZydisResetForTests;
end;

procedure TSampleWalkTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TSampleWalkTests.Check(Condition: Boolean; const Problem: string);
const
  KEPT = 12;
begin
  if Condition then
    Exit;
  // A defect in a walker shows at hundreds of stops; the first few say it all.
  if FProblems.Count < KEPT then
    FProblems.Add(Problem)
  else if FProblems.Count = KEPT then
    FProblems.Add('(more problems of the same run not listed)');
end;

procedure TSampleWalkTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(Format('%d problem(s): ', [FProblems.Count]) + string.Join(' | ', FProblems.ToArray));
end;

{ 1. the x64 rules }

procedure TSampleWalkTests.X64_InsideAPrologue_OnlyWhatHasRunIsUndone;
// F is `push rbp; sub rsp,20h; ...`. A sample can land before the push, between
// the two instructions, or in the body, and the return address is in a
// different place each time.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  try
    var Caller := Image.VA(X_G_RET);
    // In the body: 20h bytes of locals, the saved rbp, the return address.
    Stack.Put(5, Caller);
    Stack.Put(6, 0);
    ExpectWalk(Self, 'in the body', Image, Stack, RegistersAt(Image.VA(X_F + 5), Stack.Base, 0),
      [Image.VA(X_F + 5), Caller], sweBottom);

    // On the first instruction: nothing has run, the return address is on top.
    Stack.Put(0, Caller);
    Stack.Put(1, 0);
    Stack.Put(5, $1111);
    ExpectWalk(Self, 'before the push', Image, Stack, RegistersAt(Image.VA(X_F), Stack.Base, 0),
      [Image.VA(X_F), Caller], sweBottom, [swrPrologueOffset]);

    // After the push, before the allocation.
    Stack.Put(0, $2222);
    Stack.Put(1, Caller);
    Stack.Put(2, 0);
    ExpectWalk(Self, 'after the push', Image, Stack, RegistersAt(Image.VA(X_F + 1), Stack.Base, 0),
      [Image.VA(X_F + 1), Caller], sweBottom, [swrPrologueOffset]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_InsideAnEpilogue_TheRestOfItIsRun;
// F ends `add rsp,20h; pop rbp; ret`. Once the `add` has run the unwind codes
// describe a frame that is no longer there: the code decides.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  try
    var Caller := Image.VA(X_G_RET);
    // On `pop rbp`: the saved rbp, then the return address.
    Stack.Put(0, $2222);
    Stack.Put(1, Caller);
    Stack.Put(2, 0);
    ExpectWalk(Self, 'on the pop', Image, Stack, RegistersAt(Image.VA(X_F + 12), Stack.Base, 0),
      [Image.VA(X_F + 12), Caller], sweBottom, [swrEpilogue]);

    // On `ret`.
    Stack.Put(0, Caller);
    Stack.Put(1, 0);
    ExpectWalk(Self, 'on the ret', Image, Stack, RegistersAt(Image.VA(X_F + 13), Stack.Base, 0),
      [Image.VA(X_F + 13), Caller], sweBottom, [swrEpilogue]);

    // T has taken its frame down and stands on a `jmp` to another function: a
    // tail call, which the system reads as an epilogue too.
    ExpectWalk(Self, 'on the jmp of a tail call', Image, Stack, RegistersAt(Image.VA(X_T + $14), Stack.Base, 0),
      [Image.VA(X_T + $14), Caller], sweBottom, [swrEpilogue]);

    // J stands on a `jmp` that stays inside J: not an epilogue, the frame is
    // whole and the unwind codes describe it.
    Stack.Put(0, $3333);
    Stack.Put(5, Caller);
    Stack.Put(6, 0);
    ExpectWalk(Self, 'on a jmp inside the function', Image, Stack, RegistersAt(Image.VA(X_J + 4), Stack.Base, 0),
      [Image.VA(X_J + 4), Caller], sweBottom);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_ChainedUnwindInformation_IsFollowed;
// The second part of C has no unwind codes of its own: its UNWIND_INFO points
// at the entry of the first part, whose prologue allocated 38h bytes.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  try
    var Caller := Image.VA(X_G_RET);
    Stack.Put(0, $1111);
    Stack.Put(7, Caller);
    Stack.Put(8, 0);
    var Walk := ExpectWalk(Self, 'in the second part', Image, Stack, RegistersAt(Image.VA(X_C2 + 4), Stack.Base, 0),
      [Image.VA(X_C2 + 4), Caller], sweBottom, [swrChainedInfo]);
    Check(Walk.Count = 2, 'the chained walk has no second frame');
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_FrameRegister_GivesTheStackPointer;
// R keeps rbp 20h above the stack pointer its prologue left, and has since
// moved rsp (an alloca): only rbp says where the frame is.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 64, 8);
  try
    var Caller := Image.VA(X_G_RET);
    const FRAME = 32;                                  // the slot rsp was at after the prologue
    Stack.Put(6, $4444);
    Stack.Put(7, 0);
    Stack.Put(FRAME + 6, $2222);                       // saved rbp
    Stack.Put(FRAME + 7, Caller);
    Stack.Put(FRAME + 8, 0);
    ExpectWalk(Self, 'after an alloca', Image, Stack,
      RegistersAt(Image.VA(X_R + $10), Stack.Base, Stack.SlotVA(FRAME) + $20),
      [Image.VA(X_R + $10), Caller], sweBottom, [swrFrameRegister]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_SavedRegister_IsRestoredForTheCaller;
// V stored rbp in its frame and uses the register for something else. Its
// caller R finds its own frame through rbp: without the stored value the walk
// is lost one frame up.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 64, 8);
  try
    var Caller := Image.VA(X_G_RET);
    const R_FRAME = 14;
    Stack.Put(4, Stack.SlotVA(R_FRAME) + $20);         // rbp as V found it
    Stack.Put(5, Image.VA(X_R_RET));
    Stack.Put(R_FRAME + 6, $2222);
    Stack.Put(R_FRAME + 7, Caller);
    Stack.Put(R_FRAME + 8, 0);
    ExpectWalk(Self, 'through a stored rbp', Image, Stack,
      RegistersAt(Image.VA(X_V + $10), Stack.Base, UInt64($DEAD0000)),
      [Image.VA(X_V + $10), Image.VA(X_R_RET), Caller], sweBottom, [swrSavedRegisters]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_MachineFrame_IsCrossed;
// M is entered the way KiUserExceptionDispatcher is: the frame on the stack
// was not pushed by a call. It holds the interrupted address and the stack
// pointer of the interrupted code, which need not be next to it.
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  try
    var Interrupted := Image.VA(X_G_RET);
    Stack.Put(0, Interrupted);
    Stack.Put(1, $33);
    Stack.Put(2, $246);
    Stack.Put(3, Stack.SlotVA(8));
    Stack.Put(4, $2B);
    Stack.Put(8, 0);
    ExpectWalk(Self, 'through a machine frame', Image, Stack, RegistersAt(Image.VA(X_M + 4), Stack.Base, 0),
      [Image.VA(X_M + 4), Interrupted], sweBottom, [swrMachineFrame]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X64_NoFunctionEntry_IsALeaf_AndUnknownCodeTwiceEndsTheWalk;
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  try
    var Caller := Image.VA(X_G_RET);
    const ELSEWHERE = UInt64($0000000050000000);
    Stack.Put(0, Caller);
    Stack.Put(1, 0);
    // Code of a module that has no entry for it: a leaf.
    ExpectWalk(Self, 'no function entry', Image, Stack, RegistersAt(Image.VA(X_LEAF + 2), Stack.Base, 0),
      [Image.VA(X_LEAF + 2), Caller], sweBottom, [swrLeaf]);
    // Code of no module (a thunk built at run time): a leaf as well, once.
    ExpectWalk(Self, 'code of no module', Image, Stack, RegistersAt(ELSEWHERE, Stack.Base, 0),
      [ELSEWHERE, Caller], sweBottom, [swrLeaf]);
    // Twice in a row is a stack that has been lost.
    Stack.Put(0, ELSEWHERE + $100);
    ExpectWalk(Self, 'code of no module, twice', Image, Stack, RegistersAt(ELSEWHERE, Stack.Base, 0),
      [ELSEWHERE, ELSEWHERE + $100], sweUnknownCode);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.StackBeyondTheCopy_EndsTheWalk_UnlessItMayBeRead;
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  var Table := Image.NewTable(ALL_RULES);
  try
    var Caller := Image.VA(X_G_RET);
    var Regs := RegistersAt(Image.VA(X_F + 5), Stack.Base, 0);
    Stack.Put(5, Caller);
    Stack.Put(6, 0);
    var Outcome: TSampleWalk;

    // Four words copied; the frame needs the sixth.
    var Frames := Table.WalkToArray(Regs, Stack.View(32), Outcome, 32);
    Check(SameFrames(Frames, [Image.VA(X_F + 5)]) and (Outcome.Ending = sweStackCopyEnd),
      Format('short copy: walked %s ending %s', [FramesText(Frames), SampleWalkEndName(Outcome.Ending)]));

    // The same, when the thread's stack itself ends there.
    var Short := Stack.View(32);
    Short.LimitVA := Short.BaseVA + 32;
    Frames := Table.WalkToArray(Regs, Short, Outcome, 32);
    Check(Outcome.Ending = sweStackRange,
      Format('copy up to the stack base: ending %s', [SampleWalkEndName(Outcome.Ending)]));

    // Allowed to read on.
    Table.ReadBeyondCopy := Stack.Reader();
    Frames := Table.WalkToArray(Regs, Stack.View(32), Outcome, 32);
    Check(SameFrames(Frames, [Image.VA(X_F + 5), Caller]) and (Outcome.Ending = sweBottom),
      Format('reading beyond the copy: walked %s ending %s', [FramesText(Frames), SampleWalkEndName(Outcome.Ending)]));
    Check(Table.Stats.BeyondCopyReads > 0, 'reading beyond the copy was not counted');

    // And how much of a whole copy a walk needs.
    Table.ReadBeyondCopy := nil;
    Frames := Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    Check(Outcome.StackBytesNeeded = 7 * 8,
      Format('the walk says it needed %d bytes of stack, not 56', [Outcome.StackBytesNeeded]));

    // A full buffer is an ending of its own.
    Frames := Table.WalkToArray(Regs, Stack.View, Outcome, 1);
    Check((Length(Frames) = 1) and (Outcome.Ending = sweMaxFrames), 'a buffer of one frame did not end the walk');
  finally
    Table.Free;
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Table_AWarmWalkReadsNothing_AndAnUnloadedModuleIsForgotten;
begin
  var Image := MakeX64Image;
  var Stack := TFakeStack.Create(STACK64_BASE, 16, 8);
  var Table := Image.NewTable(ALL_RULES);
  try
    var Caller := Image.VA(X_G_RET);
    var Regs := RegistersAt(Image.VA(X_F + 5), Stack.Base, 0);
    Stack.Put(5, Caller);
    Stack.Put(6, 0);
    var Outcome: TSampleWalk;

    Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    var Cold := Image.Reads;
    Check(Cold > 0, 'the first walk read nothing of the image');
    Check(Table.Stats.FunctionTableReads = 1, 'the function table was not read exactly once');
    for var I := 1 to 100 do
      Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    Check(Image.Reads = Cold, Format('a warm walk read the image: %d reads after %d', [Image.Reads, Cold]));

    // The same list again changes nothing.
    var Listed: TSampleModuleInfo;
    Listed.Base := Image.Base;
    Listed.Size := Length(Image.Bytes);
    Listed.Name := 'made-up';
    Table.SyncModules([Listed]);
    Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    Check(Image.Reads = Cold, 'a module listed again was read again');

    // Unloaded: its code is code of no module.
    Table.RemoveModule(Image.Base);
    Check(Table.ModuleCount = 0, 'the module is still in the table after RemoveModule');
    Check(not Table.IsExecutable(Image.VA(X_F)), 'an address of an unloaded module is still executable');
    var Frames := Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    Check(not SameFrames(Frames, [Image.VA(X_F + 5), Caller]),
      'the walk through an unloaded module still used its unwind information');

    // Loaded again at the same address: read afresh, never from what was kept.
    Table.AddModule(Image.Base, Length(Image.Bytes), 'made-up');
    Frames := Table.WalkToArray(Regs, Stack.View, Outcome, 32);
    Check(SameFrames(Frames, [Image.VA(X_F + 5), Caller]), 'the walk is wrong after the module came back');
    Check(Image.Reads > Cold, 'a module mapped again was not read again');

    // A list without it removes it; a list with another size replaces it.
    Table.SyncModules(nil);
    Check(Table.ModuleCount = 0, 'SyncModules(nil) left a module');
    Listed.Size := Listed.Size - $1000;
    Table.SyncModules([Listed]);
    var Found: TSampleModuleInfo;
    Check(Table.TryGetModule(Image.Base, Found) and (Found.Size = Listed.Size), 'SyncModules did not add the listed module');
  finally
    Table.Free;
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

{ 2. the x86 rules }

procedure TSampleWalkTests.X86_FramedRoutine_AtEveryPointOfItsLife_NamesItsCaller;
// B is `push ebp; mov ebp,esp; nop; mov esp,ebp; pop ebp; ret`, called from A,
// called from Main. The frame chain alone is right only in the body.
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    var FrameA := Stack.SlotVA(S_A_FRAME);
    var Expected: TArray<UInt64> := [0, Image.VA(E_A_B), Image.VA(E_MAIN_R)];

    // In the body: B's frame at slot 10.
    Stack.Put(10, FrameA);
    Stack.Put(11, Image.VA(E_A_B));
    Expected[0] := Image.VA(E_B + 3);
    var Walk := ExpectWalk(Self, 'in the body', Image, Stack, RegistersAt(Expected[0], Stack.Base, Stack.SlotVA(10)),
      Expected, sweBottom);
    Check(Walk.TopRule = strFrame, 'in the body: top rule ' + SampleTopRuleName(Walk.TopRule));

    // On `push ebp`: the return address is on top, EBP is still A's.
    Stack.Put(0, Image.VA(E_A_B));
    Expected[0] := Image.VA(E_B);
    Walk := ExpectWalk(Self, 'on the push', Image, Stack, RegistersAt(Expected[0], Stack.Base, FrameA),
      Expected, sweBottom, [swrCodePath]);
    Check(Walk.TopRule = strEspSlot, 'on the push: top rule ' + SampleTopRuleName(Walk.TopRule));

    // On `mov ebp, esp`: one word further up.
    Stack.Put(0, FrameA);
    Stack.Put(1, Image.VA(E_A_B));
    Expected[0] := Image.VA(E_B + 1);
    ExpectWalk(Self, 'after the push', Image, Stack, RegistersAt(Expected[0], Stack.Base, FrameA),
      Expected, sweBottom, [swrCodePath]);

    // On `pop ebp`, ESP back at the frame.
    Expected[0] := Image.VA(E_B + 6);
    ExpectWalk(Self, 'on the pop', Image, Stack, RegistersAt(Expected[0], Stack.Base, Stack.Base),
      Expected, sweBottom);

    // On `ret`: EBP is A's again.
    Stack.Put(0, Image.VA(E_A_B));
    Expected[0] := Image.VA(E_B + 7);
    ExpectWalk(Self, 'on the ret', Image, Stack, RegistersAt(Expected[0], Stack.Base, FrameA),
      Expected, sweBottom, [swrCodePath]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_RoutineWithoutAFrame_NamesItsCaller;
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    var FrameA := Stack.SlotVA(S_A_FRAME);
    // FL has pushed two registers: the return address is the third word, and
    // EBP is A's frame -- whose return address is Main's, not A's.
    Stack.Put(0, $11111111);
    Stack.Put(1, $22222222);
    Stack.Put(2, Image.VA(E_A_FL));
    var Walk := ExpectWalk(Self, 'two registers pushed', Image, Stack,
      RegistersAt(Image.VA(E_FL + 2), Stack.Base, FrameA),
      [Image.VA(E_FL + 2), Image.VA(E_A_FL), Image.VA(E_MAIN_R)], sweBottom, [swrCodePath]);
    Check(Walk.TopRule = strEspSlot, 'two registers pushed: top rule ' + SampleTopRuleName(Walk.TopRule));
    Check(Walk.FramesByCode >= 1, 'two registers pushed: no frame was found by the code');

    // SCR saved EBP and uses it for something else: the register is no frame
    // pointer at all, and the caller's is in the slot the code will pop.
    Stack.Put(0, FrameA);
    Stack.Put(1, Image.VA(E_A_SCR));
    ExpectWalk(Self, 'EBP used as a scratch register', Image, Stack,
      RegistersAt(Image.VA(E_SCR + 6), Stack.Base, $11223344),
      [Image.VA(E_SCR + 6), Image.VA(E_A_SCR), Image.VA(E_MAIN_R)], sweBottom, [swrCodePath]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_RoutineWithoutAFrameBelowTheTop_KeepsItsCaller;
// A calls OUT, OUT calls MID, MID calls C; OUT and MID have no frame, and MID
// returns with `ret 8`. The frame chain goes from C to MID (C's return
// address) and then straight to Main: OUT's and A's addresses are in no link.
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    var FrameA := Stack.SlotVA(S_A_FRAME);
    Stack.Put(4, FrameA);                    // C's frame: saved EBP...
    Stack.Put(5, Image.VA(E_MID_R));         // ...and its return address, in MID
    Stack.Put(6, $11111111);                 // MID: its pushed ebx
    Stack.Put(7, Image.VA(E_OUT_R));         // MID's return address, in OUT
    Stack.Put(8, 7);                         // MID's two stack arguments, which
    Stack.Put(9, 9);                         // its `ret 8` removes
    Stack.Put(10, $22222222);                // OUT: its pushed ebx
    Stack.Put(11, Image.VA(E_A_OUT));        // OUT's return address, in A
    var Walk := ExpectWalk(Self, 'two routines without a frame in the middle', Image, Stack,
      RegistersAt(Image.VA(E_C + 3), Stack.Base, Stack.SlotVA(4)),
      [Image.VA(E_C + 3), Image.VA(E_MID_R), Image.VA(E_OUT_R), Image.VA(E_A_OUT), Image.VA(E_MAIN_R)],
      sweBottom, [swrCodePath, swrCodePathBelowTop]);
    Check(Walk.FramesByCode >= 3, Format('only %d frames were found by the code', [Walk.FramesByCode]));
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_CallThatRemovesItsArguments_IsCountedFromTheCalleesRet;
// STD is `push ebx; push 1; call SC; pop ebx; ret` and SC returns with `ret 4`.
// Sampled before the `push 1`, the way to STD's `ret` passes a call that takes
// four bytes off the stack: counted, the return address is the second word;
// not counted, the first.
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    Stack.Put(0, $11111111);
    Stack.Put(1, Image.VA(E_A_STD));
    ExpectWalk(Self, 'a callee that removes its argument', Image, Stack,
      RegistersAt(Image.VA(E_STD + 1), Stack.Base, Stack.SlotVA(S_A_FRAME)),
      [Image.VA(E_STD + 1), Image.VA(E_A_STD), Image.VA(E_MAIN_R)], sweBottom, [swrCalleePop]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_SlotThatHoldsNoReturnAddress_IsNotBelieved;
// The code says "third word"; the third word holds the address of a routine's
// first instruction, which no call returns to. The walk falls back on the
// frame chain instead of reporting it.
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    Stack.Put(0, $11111111);
    Stack.Put(1, $22222222);
    Stack.Put(2, Image.VA(E_B));
    var Walk := ExpectWalk(Self, 'a slot that holds a routine entry', Image, Stack,
      RegistersAt(Image.VA(E_FL + 2), Stack.Base, Stack.SlotVA(S_A_FRAME)),
      [Image.VA(E_FL + 2), Image.VA(E_MAIN_R)], sweBottom, [swrSlotValidation]);
    Check(Walk.TopRule = strUnproven, 'top rule ' + SampleTopRuleName(Walk.TopRule));
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_PathsThatDoNotGoStraightToARet;
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    var FrameA := Stack.SlotVA(S_A_FRAME);

    // An indirect jump: the path cannot be followed, the frame's own link is
    // taken as it is.
    Stack.Put(2, FrameA);
    Stack.Put(3, Image.VA(E_A_IND));
    var Walk := ExpectWalk(Self, 'an indirect jump', Image, Stack,
      RegistersAt(Image.VA(E_IND + 3), Stack.Base, Stack.SlotVA(2)),
      [Image.VA(E_IND + 3), Image.VA(E_A_IND), Image.VA(E_MAIN_R)], sweBottom);
    Check(Walk.TopRule = strUnproven, 'an indirect jump: top rule ' + SampleTopRuleName(Walk.TopRule));
    Check(Walk.FramesByChain >= 1, 'an indirect jump: no frame came from a link');

    // A loop that only a conditional jump leaves: straight on never reaches a
    // `ret`, the taken side does.
    Stack.Put(0, $11111111);
    Stack.Put(1, Image.VA(E_A_COND));
    ExpectWalk(Self, 'a loop left by a conditional jump', Image, Stack,
      RegistersAt(Image.VA(E_COND + 1), Stack.Base, FrameA),
      [Image.VA(E_COND + 1), Image.VA(E_A_COND), Image.VA(E_MAIN_R)], sweBottom, [swrCodePath]);

    // Inside a `finally` block: `pop eax; jmp eax` leads to the continuation
    // behind the handler stub, and from there to the `ret`.
    Stack.Put(0, Image.VA(E_FIN + $13));
    Stack.Put(3, FrameA);
    Stack.Put(4, Image.VA(E_A_FIN));
    Walk := ExpectWalk(Self, 'the way out of a finally block', Image, Stack,
      RegistersAt(Image.VA(E_FIN + 8), Stack.Base, Stack.SlotVA(3)),
      [Image.VA(E_FIN + 8), Image.VA(E_A_FIN), Image.VA(E_MAIN_R)], sweBottom);
    Check(Walk.TopRule = strFrame, 'the way out of a finally block: top rule ' + SampleTopRuleName(Walk.TopRule));
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_LinkOutsideEveryModule_BreaksTheChain;
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    Stack.Put(2, Stack.SlotVA(S_A_FRAME));
    Stack.Put(3, $70000000);
    ExpectWalk(Self, 'a return address in no module', Image, Stack,
      RegistersAt(Image.VA(E_IND + 3), Stack.Base, Stack.SlotVA(2)),
      [Image.VA(E_IND + 3)], sweBrokenChain, [swrLinkValidation]);
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.X86_AReturnAddressTheTimingThunkReplaced_IsWalkedToTheProgramsCaller;
// FL (no frame) is stopped on its nop; its return address, and A's, are the
// thunk's: an address in the image that follows no call. The runtime saved the
// program's (the mapper stands for TimingShadow.TimingReplacedReturn).
const
  THUNK_RVA = $2F00;
  WALKING_THREAD = 77;
begin
  var Image := MakeX86Image;
  var Stack := MakeX86Stack(Image);
  try
    var Thunk := Image.VA(THUNK_RVA);
    Stack.Put(0, $11111111);
    Stack.Put(1, $22222222);
    Stack.Put(2, Thunk);
    Stack.Put(S_A_FRAME + 1, Thunk);
    var FlSlot := Stack.SlotVA(2);
    var ASlot := Stack.SlotVA(S_A_FRAME + 1);
    var FlReturn := Image.VA(E_A_FL);
    var AReturn := Image.VA(E_MAIN_R);
    var Mapper: TSampleReturnMapper :=
      function(ThreadId: Cardinal; SlotVA: UInt64; var ReturnAddress: UInt64): Boolean
      begin
        Result := ThreadId = WALKING_THREAD;
        if not Result then
          Exit;
        if SlotVA = FlSlot then
          ReturnAddress := FlReturn
        else if SlotVA = ASlot then
          ReturnAddress := AReturn
        else
          Result := False;
      end;
    var Regs := RegistersAt(Image.VA(E_FL + 2), Stack.Base, Stack.SlotVA(S_A_FRAME));
    var Expected: TArray<UInt64> := [Image.VA(E_FL + 2), FlReturn, AReturn];

    // Rules, and the thread the stack is said to belong to.
    var Walk :=
      function(Rules: TSampleWalkRules; ThreadId: Cardinal; out Mapped: Int64): TArray<UInt64>
      begin
        var Table := Image.NewTable(Rules);
        try
          Table.ReturnThunk := Thunk;
          Table.ReturnMapper := Mapper;
          var View := Stack.View;
          View.ThreadId := ThreadId;
          var Outcome: TSampleWalk;
          Result := Table.WalkToArray(Regs, View, Outcome, 32);
          Mapped := Table.Stats.ThunksMapped;
        finally
          Table.Free;
        end;
      end;

    var Mapped: Int64;
    var Frames := Walk(ALL_RULES, WALKING_THREAD, Mapped);
    Check(SameFrames(Frames, Expected), Format('walked %s, expected %s', [FramesText(Frames), FramesText(Expected)]));
    Check(Mapped = 2, Format('%d slot(s) mapped, expected FL''s and A''s', [Mapped]));
    Frames := Walk(ALL_RULES - [swrReturnThunk], WALKING_THREAD, Mapped);
    Check(not SameFrames(Frames, Expected), 'negative control: without the rule the walk is still ' +
      FramesText(Frames));
    Frames := Walk(ALL_RULES, 0, Mapped);
    Check((not SameFrames(Frames, Expected)) and (Mapped = 0), 'control: a stack of no known thread was mapped: ' +
      FramesText(Frames));
  finally
    Stack.Free;
    Image.Free;
  end;
  AssertNoProblems;
end;

{ 3. live: stops }

type
  TStopSeen = record
    Marker: string;
    Own:    string;
  end;

  TStopTotals = record
    Stops, Walks, Frames, ReferenceFrames, Identical, Richer: Integer;
  end;

// What the fixture's own routines on the stopped thread's stack must be at
// each marker; '' for a marker with no expectation.
function ExpectedOwnChain(const Marker: string): string;
const
  TAIL = ' < ' + MAIN_BLOCK;
begin
  if (Marker = 'SW_MAIN_FIRST') or (Marker = 'SW_MAIN_LAST') then
    Exit(MAIN_BLOCK);
  if Marker = 'SW_RECURSE_BOTTOM' then
    Exit('Bottom < Descend' + TAIL);
  if Marker = 'SW_LEAF_PLAIN' then
    Exit('LeafPlain < CallLeaves < RunLeaves' + TAIL);
  if Marker = 'SW_LEAF_PUSHING' then
    Exit('LeafPushing < CallLeaves < RunLeaves' + TAIL);
  if Marker = 'SW_LEAF_SCRATCH' then
    Exit('LeafScratch < CallLeaves < RunLeaves' + TAIL);
  if (Marker = 'SW_TRY_BODY') or (Marker = 'SW_FINALLY') then
    Exit('FinallyBlock < RunFinally' + TAIL);
  if Marker = 'SW_FINALLY_CALLEE' then
    Exit('FinallyCallee < FinallyBlock < RunFinally' + TAIL);
  if (Marker = 'SW_EXCEPT_ON') or (Marker = 'SW_EXCEPT_BARE') then
    Exit('RunFinally' + TAIL);
  if Marker = 'SW_SORT_COMPARE' then
    Exit('CompareItems < RunSort' + TAIL);
  if Marker = 'SW_ANON_COMPARE' then
    Exit(ANONYMOUS_BODY + ' < RunGenericSort' + TAIL);
  if Marker = 'SW_OS_CALLBACK' then
    Exit('LocaleSeen < RunOsCallback' + TAIL);
  if Marker = 'SW_THREADS_PARKED' then
    Exit('RunParkedThreads' + TAIL);
  if (Marker = 'SW_STEP_START') or (Marker = 'SW_STEP_END') then
    Exit('RunStepArea' + TAIL);
  Result := '';
end;

function CountNamed(Rig: TRig; const Frames: TArray<UInt64>; const Name: string): Integer;
begin
  Result := 0;
  for var Frame in Frames do
    if SameText(Rig.RoutineOf(Frame), Name) then
      Inc(Result);
end;

// One thread at one stop, against the engine's walk.
procedure CompareWithTheEngine(Fixture: TSampleWalkTests; Rig: TRig; const Ref: TSampleThreadRef;
  const Where: string; var Totals: TStopTotals; out Frames: TArray<UInt64>);
begin
  var Shot: TSampleShot;
  Frames := Rig.Walk(Ref, Shot);
  Inc(Totals.Walks);
  if Shot.Outcome <> smoCaptured then begin
    Fixture.Check(False, Format('%s: the thread could not be captured (outcome %d)', [Where, Ord(Shot.Outcome)]));
    Exit;
  end;
  var Reference := Rig.Reference(Ref);
  Inc(Totals.Frames, Length(Frames));
  Inc(Totals.ReferenceFrames, Length(Reference));
  Fixture.Check(Shot.Walk.Ending = sweBottom,
    Format('%s: the walk ended with %s: %s', [Where, SampleWalkEndName(Shot.Walk.Ending), Rig.Describe(Frames)]));
  // x86: what the saved-EBP links alone make of the same stack. Where a routine
  // without a frame is on it they lose its caller, which is what the engine's
  // walk did until 0.9.4.
  if (Rig.BareChain <> nil) and not FramesEqual(Rig.WalkAgain(Rig.BareChain, Shot), Frames) then
    Inc(Totals.Richer);
  if FramesEqual(Frames, Reference) then begin
    Inc(Totals.Identical);
    Exit;
  end;
  // x64: dbghelp is the oracle, and any difference is a defect of the sampling
  // walk. x86: the engine's walk is built on the sampling walker, so a
  // difference is a defect of what the engine does around it.
  if Rig.Binary.Is64 then
    Fixture.Check(False, Format('%s: sampling walk %s, StackWalk64 %s', [Where, Rig.Describe(Frames),
      Rig.Describe(Reference)]))
  else
    Fixture.Check(False, Format('%s: sampling walk %s, the engine''s stop-time walk %s', [Where,
      Rig.Describe(Frames), Rig.Describe(Reference)]));
end;

// What only the shape of the stack can say at some markers.
procedure CheckShapeAt(Fixture: TSampleWalkTests; Rig: TRig; const Marker, Where: string; Hit: Integer;
  const Frames: TArray<UInt64>);
begin
  if Marker = 'SW_RECURSE_BOTTOM' then
    Fixture.Check(CountNamed(Rig, Frames, 'Descend') = RECURSION_DEPTH + 1,
      Format('%s: %d frames of Descend, not %d', [Where, CountNamed(Rig, Frames, 'Descend'), RECURSION_DEPTH + 1]));
  // The direct caller of a leaf is the frame right under it.
  if Marker.StartsWith('SW_LEAF_') then
    Fixture.Check((Length(Frames) > 1) and SameText(Rig.RoutineOf(Frames[1]), 'CallLeaves'),
      Where + ': the frame under the leaf is not CallLeaves: ' + Rig.Describe(Frames));
  if Marker = 'SW_FINALLY_CALLEE' then
    Fixture.Check((Length(Frames) > 1) and SameText(Rig.RoutineOf(Frames[1]), 'FinallyBlock'),
      Where + ': the frame under FinallyCallee is not FinallyBlock: ' + Rig.Describe(Frames));
  // On x64 the block runs as a funclet when an exception passes: FinallyBlock
  // is on the stack twice, with the dispatch between the two.
  if Rig.Binary.Is64 and (Marker = 'SW_FINALLY') and (Hit > 1) then
    Fixture.Check(CountNamed(Rig, Frames, 'FinallyBlock') = 2,
      Format('%s (hit %d): FinallyBlock is on the stack %d times, not as funclet and as routine: %s',
        [Where, Hit, CountNamed(Rig, Frames, 'FinallyBlock'), Rig.Describe(Frames)]));
  // The operating system stands between the callback and whoever asked for it.
  if (Marker = 'SW_OS_CALLBACK') and (Length(Frames) > 2) then
    Fixture.Check(SameText(Rig.RoutineOf(Frames[0]), 'LocaleSeen') and not Rig.InMainImage(Frames[1]),
      Where + ': the frame under the callback is not the system''s: ' + Rig.Describe(Frames));
end;

function RunTheFixtureFromStopToStop(Fixture: TSampleWalkTests; Is64: Boolean; out Totals: TStopTotals;
  out MachineFrames: Int64): TArray<TStopSeen>;
const
  MAX_STOPS = 200;
begin
  Result := nil;
  Totals := Default(TStopTotals);
  MachineFrames := 0;
  var Binary := FixtureBinary(SAMPLE_NAME, Is64);
  var Markers := MarkersOf(TargetDir + SAMPLE_SOURCE);
  var Hits := TDictionary<string, Integer>.Create;
  var Rig := TRig.Create(Binary, '');
  try
    var Lines: TArray<Integer> := nil;
    for var Pair in Markers do
      if not Pair.Key.StartsWith('SW_SPIN') then
        Lines := Lines + [Pair.Value];
    Rig.SetLines(SAMPLE_SOURCE, Lines);

    while (Totals.Stops < MAX_STOPS) and Rig.RunToNextStop do begin
      Inc(Totals.Stops);
      Rig.Attach;
      var Marker := MarkerAt(Markers, Rig.CurrentLine);
      var Hit := 0;
      Hits.TryGetValue(Marker, Hit);
      Inc(Hit);
      Hits.AddOrSetValue(Marker, Hit);
      var StoppedId := Rig.Session.GetStoppedThreadId;
      for var Ref in Rig.Target.SampleThreads do begin
        var Where := Format('%s, stop %d (%s), thread %d', [Binary.Caption, Totals.Stops, Marker, Ref.ThreadId]);
        var Frames: TArray<UInt64>;
        CompareWithTheEngine(Fixture, Rig, Ref, Where, Totals, Frames);
        if Ref.ThreadId <> StoppedId then
          Continue;
        var Seen: TStopSeen;
        Seen.Marker := Marker;
        Seen.Own    := Rig.OwnChain(Frames);
        Result := Result + [Seen];
        var Expected := ExpectedOwnChain(Marker);
        Fixture.Check((Expected = '') or (Seen.Own = Expected), Format('%s: the fixture''s routines on the stack are ' +
          '"%s", the source says "%s": %s', [Where, Seen.Own, Expected, Rig.Describe(Frames)]));
        CheckShapeAt(Fixture, Rig, Marker, Where, Hit, Frames);
      end;
    end;
    Fixture.Check(Rig.Session.HasExited and Rig.Exited and (Rig.ExitCode = 0),
      Format('%s: the program did not run to its end after %d stops', [Binary.Caption, Totals.Stops]));
    if Rig.Table <> nil then
      MachineFrames := Rig.Table.Stats.MachineFrames;
    // Every marker of the default run was reached.
    for var Pair in Markers do begin
      var Marker := Pair.Key;
      var ForOtherBitness := (Is64 and Marker.EndsWith('_32')) or ((not Is64) and Marker.EndsWith('_64'));
      if Marker.StartsWith('SW_SPIN') or ForOtherBitness then
        Continue;
      Fixture.Check(Hits.ContainsKey(MarkerAt(Markers, Pair.Value)),
        Format('%s: marker %s was never stopped at', [Binary.Caption, Marker]));
    end;
  finally
    Rig.Free;
    Hits.Free;
    Markers.Free;
  end;
end;

procedure TSampleWalkTests.Stops_EveryThreadAtEveryStop_X64AgreesWithStackWalk64_X86NamesTheSameChains;
begin
  var Totals64, Totals32: TStopTotals;
  var Machine64, Machine32: Int64;
  var Seen64 := RunTheFixtureFromStopToStop(Self, True, Totals64, Machine64);
  var Seen32 := RunTheFixtureFromStopToStop(Self, False, Totals32, Machine32);

  Check(Totals64.Stops >= 30, Format('x64: only %d stops', [Totals64.Stops]));
  Check(Totals64.Identical = Totals64.Walks,
    Format('x64: %d of %d walks identical to StackWalk64', [Totals64.Identical, Totals64.Walks]));
  // The stops inside a funclet have the exception dispatch under them, and
  // KiUserExceptionDispatcher is entered through a machine frame.
  Check(Machine64 > 0, 'x64: no walk crossed a machine frame, so none passed an exception dispatch');

  // The two builds stop at the same markers in the same order and show the
  // same chain of the fixture's routines at each: the x86 walk has no dbghelp
  // to be compared with, the x64 one has.
  Check(Length(Seen64) = Length(Seen32),
    Format('the x64 run stopped %d times, the x86 run %d times', [Length(Seen64), Length(Seen32)]));
  for var I := 0 to High(Seen64) do begin
    if I > High(Seen32) then
      Break;
    Check((Seen64[I].Marker = Seen32[I].Marker) and (Seen64[I].Own = Seen32[I].Own),
      Format('stop %d: x64 at %s shows "%s", x86 at %s shows "%s"', [I + 1, Seen64[I].Marker, Seen64[I].Own,
        Seen32[I].Marker, Seen32[I].Own]));
  end;
  // The engine's stop-time walk is built on this walker: it adds and loses
  // nothing at any stop.
  Check(Totals32.Identical = Totals32.Walks,
    Format('x86: %d of %d walks identical to the engine''s stop-time walk', [Totals32.Identical, Totals32.Walks]));
  // The control: the saved-EBP links alone lose frames at these stops (the
  // leaves without a frame, every thread waiting in a stub of the system).
  Check(Totals32.Richer > 0, 'x86: the saved-EBP chain alone gives the same walk at every stop, so no routine ' +
    'without a frame was on a stack');
  Note(Format('stops x64: %d stops, %d walks, %d frames; %d walks identical to StackWalk64; %d machine frames crossed',
    [Totals64.Stops, Totals64.Walks, Totals64.Frames, Totals64.Identical, Machine64]));
  Note(Format('stops x86: %d stops, %d walks, %d frames against %d of the engine walk; %d walks identical, ' +
    '%d with frames the saved-EBP chain alone lacks', [Totals32.Stops, Totals32.Walks, Totals32.Frames,
    Totals32.ReferenceFrames, Totals32.Identical, Totals32.Richer]));
  AssertNoProblems;
end;

// The position of the first frame named Name, or -1.
function IndexOfRoutine(Rig: TRig; const Frames: TArray<UInt64>; const Name: string): Integer;
begin
  for var I := 0 to High(Frames) do
    if SameText(Rig.RoutineOf(Frames[I]), Name) then
      Exit(I);
  Result := -1;
end;

procedure TSampleWalkTests.Stops_ThreadsParkedInTheKernel_AreWalkedFromTheWaitToTheirStart;
// While the main thread stops, one thread is inside WaitForSingleObject and
// one inside Sleep: their program counters are in the system, several calls
// away from the fixture's code.
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, Is64);
    var Rig := TRig.Create(Binary, '');
    try
      Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_THREADS_PARKED')]);
      if not Rig.RunToNextStop then begin
        Check(False, Binary.Caption + ': did not stop with the threads parked');
        Continue;
      end;
      Rig.Attach;
      var StoppedId := Rig.Session.GetStoppedThreadId;
      var Totals := Default(TStopTotals);
      for var Parked in ['WaitInKernel', 'SleepInKernel'] do begin
        var Found := False;
        for var Ref in Rig.Target.SampleThreads do begin
          if Ref.ThreadId = StoppedId then
            Continue;
          var Frames: TArray<UInt64>;
          var Where := Format('%s, thread %d', [Binary.Caption, Ref.ThreadId]);
          CompareWithTheEngine(Self, Rig, Ref, Where, Totals, Frames);
          var At := IndexOfRoutine(Rig, Frames, Parked);
          if At < 0 then
            Continue;
          Found := True;
          // Above the fixture's routine there is only the system...
          Check(At >= 1, Format('%s: %s is the top frame, the thread is not in a wait', [Where, Parked]));
          for var I := 0 to At - 1 do
            Check(not Rig.InMainImage(Frames[I]),
              Format('%s: frame %d above %s is not the system''s: %s', [Where, I, Parked, Rig.Describe(Frames)]));
          // ...and under it the thread's own start, to the end of the stack.
          var Starter := Parked.Replace('InKernel', 'erThread');
          Check((At + 1 < Length(Frames)) and SameText(Rig.RoutineOf(Frames[At + 1]), Starter),
            Format('%s: the frame under %s is not %s: %s', [Where, Parked, Starter, Rig.Describe(Frames)]));
          Check(Length(Frames) >= At + 4,
            Format('%s: the walk does not reach the start of the thread: %s', [Where, Rig.Describe(Frames)]));
        end;
        Check(Found, Format('%s: no thread has %s on its stack', [Binary.Caption, Parked]));
      end;
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Stops_InsideAPackage_AreWalkedIntoTheHost;
// TestHost.exe loads TestSubject.bpl and calls into it: the top of the stack is
// in the package, the bottom in the executable, and the package's unwind data
// (x64) and code (x86) are read from a module that was not there at start.
const
  PACKAGE_SOURCE = 'TestTargetCore.pas';
  PACKAGE_NAME   = 'testsubject.bpl';
  MAX_STOPS      = 16;
begin
  for var Is64 in [True, False] do begin
    var Binary := HostBinary(Is64);
    var Markers := MarkersOf(TargetDir + PACKAGE_SOURCE);
    var Rig := TRig.Create(Binary, '');
    try
      var Lines: TArray<Integer> := nil;
      for var Marker in ['CTOR_BODY', 'COMPUTE_BODY', 'INNER_BODY', 'CLOSURE_BODY', 'DEEP_NESTED_BODY'] do
        Lines := Lines + [Markers[Marker]];
      Rig.SetLines(PACKAGE_SOURCE, Lines);
      var Totals := Default(TStopTotals);
      var InPackage := 0;
      while (Totals.Stops < MAX_STOPS) and Rig.RunToNextStop do begin
        Inc(Totals.Stops);
        Rig.Attach;
        var StoppedId := Rig.Session.GetStoppedThreadId;
        for var Ref in Rig.Target.SampleThreads do begin
          var Where := Format('%s, stop %d (line %d), thread %d', [Binary.Caption, Totals.Stops, Rig.CurrentLine,
            Ref.ThreadId]);
          var Frames: TArray<UInt64>;
          CompareWithTheEngine(Self, Rig, Ref, Where, Totals, Frames);
          if (Ref.ThreadId <> StoppedId) or (Length(Frames) = 0) then
            Continue;
          Check(Rig.ModuleOf(Frames[0]) = PACKAGE_NAME,
            Format('%s: the top frame is in "%s", not in the package', [Where, Rig.ModuleOf(Frames[0])]));
          var ReachedTheHost := False;
          for var Frame in Frames do
            ReachedTheHost := ReachedTheHost or Rig.InMainImage(Frame);
          Check(ReachedTheHost, Where + ': no frame of the host executable: ' + Rig.Describe(Frames));
          Inc(InPackage);
        end;
      end;
      Check(InPackage >= 4, Format('%s: only %d stops inside the package', [Binary.Caption, InPackage]));
      Note(Format('%s: %d stops (%d in the package), %d walks, %d frames against %d of the engine walk, %d identical',
        [Binary.Caption, Totals.Stops, InPackage, Totals.Walks, Totals.Frames, Totals.ReferenceFrames,
         Totals.Identical]));
      // StackWalk64 on x64; on x86 the engine's stop-time walk, built on this walker.
      Check(Totals.Identical = Totals.Walks,
        Format('%s: %d of %d walks identical to the engine''s walk', [Binary.Caption, Totals.Identical, Totals.Walks]));
    finally
      Rig.Free;
      Markers.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Stops_PackageLoadedUnloadedLoadedAgain_TheTableFollows;
// ProfilerSample -pkg loads TestPackage.bpl, unloads it and loads it again;
// the package's initialization stops inside each load, with the loader of the
// operating system on the stack.
const
  HOST_NAME      = 'ProfilerSample';
  HOST_SOURCE    = 'ProfilerSample.dpr';
  PACKAGE_SOURCE = 'TestPkgUnit.pas';
  PACKAGE_NAME   = 'testpackage.bpl';
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(HOST_NAME, Is64);
    var Rig := TRig.Create(Binary, '-pkg');
    try
      var HostMarkers := MarkersOf(TargetDir + HOST_SOURCE);
      try
        Rig.SetLines(HOST_SOURCE, [HostMarkers['PS_PKG_LOADED'], HostMarkers['PS_PKG_UNLOADED'],
          HostMarkers['PS_PKG_RELOADED']]);
      finally
        HostMarkers.Free;
      end;
      Rig.SetLines(PACKAGE_SOURCE, [MarkerLine(RepoRoot + 'DebuggerTests\TestPackage\' + PACKAGE_SOURCE, 'PKG_BP')]);

      var Totals := Default(TStopTotals);
      var InPackage := 0;
      var LastPackageAddress: UInt64 := 0;
      var Sequence := '';
      while (Totals.Stops < 8) and Rig.RunToNextStop do begin
        Inc(Totals.Stops);
        Rig.Attach;
        var Listed := False;
        for var Module in Rig.Target.SampleModules do
          Listed := Listed or (Module.Name = PACKAGE_NAME);
        Check(Rig.Table.ModuleCount = Length(Rig.Target.SampleModules),
          Format('%s, stop %d: the table holds %d modules, the process %d', [Binary.Caption, Totals.Stops,
            Rig.Table.ModuleCount, Length(Rig.Target.SampleModules)]));

        var Ref := Rig.StoppedRef;
        var Where := Format('%s, stop %d (line %d)', [Binary.Caption, Totals.Stops, Rig.CurrentLine]);
        var Frames: TArray<UInt64>;
        CompareWithTheEngine(Self, Rig, Ref, Where, Totals, Frames);
        if Length(Frames) = 0 then
          Continue;
        if Rig.ModuleOf(Frames[0]) = PACKAGE_NAME then begin
          Inc(InPackage);
          Sequence := Sequence + 'P';
          LastPackageAddress := Frames[0];
          var ReachedTheHost := False;
          for var Frame in Frames do
            ReachedTheHost := ReachedTheHost or Rig.InMainImage(Frame);
          Check(ReachedTheHost, Where + ': no frame of the executable under the package''s initialization: ' +
            Rig.Describe(Frames));
          Check(Length(Frames) >= 8, Where + ': the stack is implausibly short: ' + Rig.Describe(Frames));
        end
        else if Listed then
          Sequence := Sequence + 'L'
        else begin
          Sequence := Sequence + 'U';
          // Unloaded: what the table knew of the mapping is gone with it.
          Check((LastPackageAddress <> 0) and not Rig.Table.IsExecutable(LastPackageAddress),
            Where + ': an address of the unloaded package is still executable for the table');
        end;
      end;
      // Initialization, loaded, unloaded, initialization again, loaded again.
      Check(Sequence = 'PLUPL', Format('%s: the stops came as "%s", not as "PLUPL"', [Binary.Caption, Sequence]));
      Check(InPackage = 2, Format('%s: %d stops inside the package, not 2', [Binary.Caption, InPackage]));
      Note(Format('%s -pkg: stops "%s", %d walks, %d frames against %d of the engine walk, %d identical',
        [Binary.Caption, Sequence, Totals.Walks, Totals.Frames, Totals.ReferenceFrames, Totals.Identical]));
      // StackWalk64 on x64; on x86 the engine's stop-time walk, built on this walker.
      Check(Totals.Identical = Totals.Walks,
        Format('%s: %d of %d walks identical to the engine''s walk', [Binary.Caption, Totals.Identical, Totals.Walks]));
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

{ 4. live: where a debugger never stops }

// The chain of the fixture's routines a stack must show inside the area the
// test steps through, given its top frame.
function ExpectedStepChain(const Own: string): string;
const
  CHAINS: array[0..4] of string = (
    'StepLeaf < StepInner < StepOuter < RunStepArea < ' + MAIN_BLOCK,
    'StepInner < StepOuter < RunStepArea < ' + MAIN_BLOCK,
    'StepOuter < RunStepArea < ' + MAIN_BLOCK,
    'RunStepArea < ' + MAIN_BLOCK,
    MAIN_BLOCK);
begin
  for var Chain in CHAINS do
    if Own = Chain then
      Exit(Chain);
  Result := '';
end;

procedure TSampleWalkTests.SingleStepped_ThroughProloguesEpiloguesAndLeaves_EveryInstructionIsWalkedRight;
// From SW_STEP_START to SW_STEP_END one instruction at a time, into every
// call: the first byte of each routine, each instruction of its prologue and
// epilogue, a leaf that pushes a register, and System.Move.
const
  MAX_STEPS = 4000;
  CONTROLS: array[Boolean] of TSampleWalkRules = (
    [swrCodePath, swrCodePathBelowTop],            // x86
    [swrEpilogue, swrPrologueOffset]);             // x64
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, Is64);
    var Rig := TRig.Create(Binary, '');
    var ControlTables := TObjectDictionary<TSampleWalkRule, TSampleModuleTable>.Create([doOwnsValues]);
    var ControlMisses := TDictionary<TSampleWalkRule, Integer>.Create;
    try
      var EndLine := MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_STEP_END');
      Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_STEP_START')]);
      if not Rig.RunToNextStop then begin
        Check(False, Binary.Caption + ': did not stop at SW_STEP_START');
        Continue;
      end;
      Rig.Attach;
      Rig.SetLines(SAMPLE_SOURCE, nil);
      for var Rule in CONTROLS[Is64] do begin
        ControlTables.Add(Rule, Rig.NewTable(ALL_RULES - [Rule]));
        ControlMisses.Add(Rule, 0);
      end;

      var Totals := Default(TStopTotals);
      var Steps := 0;
      var Reached := False;
      var OutsideOwnCode := 0;
      while Steps < MAX_STEPS do begin
        var Ref := Rig.StoppedRef;
        var Where := Format('%s, step %d', [Binary.Caption, Steps]);
        var Frames: TArray<UInt64>;
        CompareWithTheEngine(Self, Rig, Ref, Where, Totals, Frames);
        if Length(Frames) = 0 then
          Break;
        // The chain the source says. With the top frame in the RTL (Move) the
        // fixture's routines start at StepInner, which called it.
        var Own := Rig.OwnChain(Frames);
        var Expected := ExpectedStepChain(Own);
        var TopIsOwn := Own.StartsWith(Rig.RoutineOf(Frames[0])) and (Rig.RoutineOf(Frames[0]) <> '');
        if not TopIsOwn then begin
          Inc(OutsideOwnCode);
          Expected := 'StepInner < StepOuter < RunStepArea < ' + MAIN_BLOCK;
        end;
        Check((Expected <> '') and (Own = Expected), Format('%s: the fixture''s routines on the stack are "%s": %s',
          [Where, Own, Rig.Describe(Frames)]));

        // The same stack without one rule: somewhere on the way it must show.
        var Shot: TSampleShot;
        Rig.Walk(Ref, Shot);
        for var Rule in CONTROLS[Is64] do
          if not FramesEqual(Rig.WalkAgain(ControlTables[Rule], Shot), Frames) then
            ControlMisses[Rule] := ControlMisses[Rule] + 1;

        if (Steps > 0) and (Rig.CurrentLine = EndLine) then begin
          Reached := True;
          Break;
        end;
        var Reason: string;
        if not Rig.Session.StepInstruction(iskInto, 0, Reason) then begin
          Check(False, Format('%s: the instruction step was refused: %s', [Where, Reason]));
          Break;
        end;
        if not Rig.RunToNextStop then begin
          Check(False, Where + ': the instruction step produced no stop');
          Break;
        end;
        Inc(Steps);
      end;
      Check(Reached, Format('%s: SW_STEP_END was not reached in %d steps', [Binary.Caption, Steps]));
      Check(Steps >= 100, Format('%s: only %d instructions between the two markers', [Binary.Caption, Steps]));
      Check(OutsideOwnCode >= 10, Format('%s: only %d instructions were outside the fixture''s own code (Move)',
        [Binary.Caption, OutsideOwnCode]));
      // StackWalk64 on x64; on x86 the engine's stop-time walk, built on this
      // walker: at every instruction, inside prologues and epilogues too.
      Check(Totals.Identical = Totals.Walks,
        Format('%s: %d of %d walks identical to the engine''s walk', [Binary.Caption, Totals.Identical, Totals.Walks]));
      for var Rule in CONTROLS[Is64] do begin
        Check(ControlMisses[Rule] > 0, Format('%s: negative control: without rule %d every one of the %d walks ' +
          'was the same', [Binary.Caption, Ord(Rule), Totals.Walks]));
        Note(Format('%s single-stepped: without rule %d, %d of %d walks differ', [Binary.Caption, Ord(Rule),
          ControlMisses[Rule], Totals.Walks]));
      end;
      Note(Format('%s single-stepped: %d instructions (%d outside the fixture''s own code), %d frames against %d ' +
        'of the engine walk, %d walks identical, %d with frames the saved-EBP chain alone lacks', [Binary.Caption,
        Steps, OutsideOwnCode, Totals.Frames, Totals.ReferenceFrames, Totals.Identical, Totals.Richer]));
    finally
      ControlMisses.Free;
      ControlTables.Free;
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

type
  TSuspensionTotals = record
    Samples, Identical, RightChain, Discarded, NotCaptured: Integer;
    TopInSystem, TopInRtl: Integer;
  end;

// Whether a stack of the spinning thread shows the chain the source says. The
// loop is SpinThread > SpinOuter > SpinMiddle > SpinLeaf, or > SpinRtl > the
// RTL, or (mode `syscall`) > SwitchToThread in the system.
function IsASpinChain(Rig: TRig; const Mode: string; const Frames: TArray<UInt64>): Boolean;
begin
  var Own := Rig.OwnChain(Frames);
  var TopName := Rig.RoutineOf(Frames[0]);
  var TopIsOwn := Rig.InMainImage(Frames[0]) and (TopName <> '') and Own.StartsWith(TopName);
  if TopIsOwn then
    Exit((Own = 'SpinLeaf < SpinMiddle < SpinOuter < SpinThread') or
      (Own = 'SpinRtl < SpinMiddle < SpinOuter < SpinThread') or
      (Own = 'SpinMiddle < SpinOuter < SpinThread') or (Own = 'SpinOuter < SpinThread') or (Own = 'SpinThread'));
  // The top frame is the RTL's (called by SpinRtl) or the system's (called by
  // SpinMiddle, or by the RTL on behalf of SpinRtl).
  if Mode = 'rtl' then
    Exit(Own = 'SpinRtl < SpinMiddle < SpinOuter < SpinThread');
  Result := Own = 'SpinMiddle < SpinOuter < SpinThread';
end;

// Starts the fixture with `-spin <Mode>`, finds its spinning thread and lets
// the program run. False (with a problem recorded) when that fails.
function StartSpinning(Fixture: TSampleWalkTests; Rig: TRig; out Spinner: TSampleThreadRef): Boolean;
begin
  Spinner := Default(TSampleThreadRef);
  Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_SPIN_READY')]);
  if not Rig.RunToNextStop then begin
    Fixture.Check(False, Rig.Binary.Caption + ': did not stop at SW_SPIN_READY');
    Exit(False);
  end;
  Rig.Attach;
  var StoppedId := Rig.Session.GetStoppedThreadId;
  for var Ref in Rig.Target.SampleThreads do begin
    if Ref.ThreadId = StoppedId then
      Continue;
    var Shot: TSampleShot;
    if IndexOfRoutine(Rig, Rig.Walk(Ref, Shot), 'SpinOuter') >= 0 then
      Spinner := Ref;
  end;
  Fixture.Check(Spinner.Handle <> 0, Rig.Binary.Caption + ': no thread has SpinOuter on its stack');
  if Spinner.Handle = 0 then
    Exit(False);
  Rig.SetLines(SAMPLE_SOURCE, nil);
  Rig.Session.ContinueExecution;
  Rig.PumpFor(50);
  Result := not Rig.Session.HasExited;
end;

procedure TSampleWalkTests.RandomSuspensions_OfARunningThread_AreWalkedRight;
// A thread that never stops is suspended wherever it happens to be: mostly in
// a leaf without a frame, on its first instruction or on its `ret`, in the RTL
// (Move, FillChar, IntToStr and what they call), in the system.
const
  SAMPLES = 1500;
  // Without the code path at all the direct caller of a leaf is lost in every
  // mode. Without it below the top frame, only where a routine without a frame
  // lies further down: the RTL under SpinRtl.
  CONTROLS_X86: array[Boolean] of TSampleWalkRules = ([swrCodePath], [swrCodePath, swrCodePathBelowTop]);
begin
  for var Is64 in [True, False] do
    for var Mode in ['leaf', 'rtl', 'syscall'] do begin
      var Binary := FixtureBinary(SAMPLE_NAME, Is64);
      Binary.Caption := Binary.Caption + ' -spin ' + Mode;
      var Rig := TRig.Create(Binary, '-spin ' + Mode);
      var ControlTables := TObjectDictionary<TSampleWalkRule, TSampleModuleTable>.Create([doOwnsValues]);
      var ControlMisses := TDictionary<TSampleWalkRule, Integer>.Create;
      var ControlChainLost := TDictionary<TSampleWalkRule, Integer>.Create;
      try
        var Spinner: TSampleThreadRef;
        if not StartSpinning(Self, Rig, Spinner) then
          Continue;
        if not Is64 then
          for var Rule in CONTROLS_X86[Mode = 'rtl'] do begin
            ControlTables.Add(Rule, Rig.NewTable(ALL_RULES - [Rule]));
            ControlMisses.Add(Rule, 0);
            ControlChainLost.Add(Rule, 0);
          end;

        var Totals := Default(TSuspensionTotals);
        var Distinct := TDictionary<UInt64, Boolean>.Create;
        try
          for var I := 1 to SAMPLES do begin
            if (I and 31) = 0 then
              Rig.Session.Pump;
            if Rig.Session.HasExited then
              Break;
            // Held across both walks, so that the oracle sees the same stack.
            SuspendThread(Spinner.Handle);
            try
              var Shot: TSampleShot;
              var Frames := Rig.Walk(Spinner, Shot);
              if Length(Frames) = 0 then begin
                Inc(Totals.NotCaptured);
                Continue;
              end;
              Inc(Totals.Samples);
              Distinct.AddOrSetValue(Frames[0], True);
              var Where := Format('%s, sample %d', [Binary.Caption, I]);
              Check(Shot.Walk.Ending = sweBottom, Format('%s: the walk ended with %s: %s', [Where,
                SampleWalkEndName(Shot.Walk.Ending), Rig.Describe(Frames)]));
              // StackWalk64 on x64, the oracle. On x86 the engine's own walk
              // of the held thread, which is built on this walker and must
              // add and lose nothing wherever the thread happens to be.
              var Reference := Rig.Reference(Spinner);
              if FramesEqual(Frames, Reference) then
                Inc(Totals.Identical)
              else
                Check(False, Format('%s: sampling walk %s, the engine''s walk %s', [Where, Rig.Describe(Frames),
                  Rig.Describe(Reference)]));
              if IsASpinChain(Rig, Mode, Frames) then
                Inc(Totals.RightChain)
              else
                Check(False, Format('%s: not the chain the source says: %s', [Where, Rig.Describe(Frames)]));
              if not Rig.InMainImage(Frames[0]) then
                Inc(Totals.TopInSystem)
              else if not Rig.OwnChain(Frames).StartsWith(Rig.RoutineOf(Frames[0])) then
                Inc(Totals.TopInRtl);
              // The same stack without one rule. A walk that comes out different
              // is what the control counts: with the thread in a stub of the
              // system (mode `syscall`, nearly every sample on a busy machine)
              // the frame the rule finds is the system's, and the fixture's own
              // chain reads the same without it -- counting only walks that
              // lose the chain made this control fail on a loaded machine,
              // where no sample of 1 500 happened to land in SpinLeaf.
              for var Rule in ControlTables.Keys do begin
                var Without := Rig.WalkAgain(ControlTables[Rule], Shot);
                if not FramesEqual(Without, Frames) then
                  ControlMisses[Rule] := ControlMisses[Rule] + 1;
                if not IsASpinChain(Rig, Mode, Without) then
                  ControlChainLost[Rule] := ControlChainLost[Rule] + 1;
              end;
            finally
              ResumeThread(Spinner.Handle);
            end;
          end;
          Check(Totals.Samples >= SAMPLES - 10, Format('%s: only %d of %d samples were captured', [Binary.Caption,
            Totals.Samples, SAMPLES]));
          Check(Totals.RightChain = Totals.Samples, Format('%s: %d of %d samples show the chain the source says',
            [Binary.Caption, Totals.RightChain, Totals.Samples]));
          Check(Totals.Identical = Totals.Samples, Format('%s: %d of %d samples identical to the engine''s walk',
            [Binary.Caption, Totals.Identical, Totals.Samples]));
          // A thread that was never running would give one address 1 500 times.
          Check(Distinct.Count >= 2, Format('%s: the samples landed on only %d addresses', [Binary.Caption,
            Distinct.Count]));
          // The samples must have landed where the test claims they do.
          if Mode = 'rtl' then
            Check(Totals.TopInRtl > SAMPLES div 10, Format('%s: only %d samples had their top frame in the RTL',
              [Binary.Caption, Totals.TopInRtl]));
          if Mode = 'syscall' then
            Check(Totals.TopInSystem > SAMPLES div 10, Format('%s: only %d samples had their top frame in the system',
              [Binary.Caption, Totals.TopInSystem]));
          for var Rule in ControlTables.Keys do begin
            Check(ControlMisses[Rule] > 0, Format('%s: negative control: without rule %d every sample is walked ' +
              'the same', [Binary.Caption, Ord(Rule)]));
            Note(Format('%s: without rule %d, %d of %d samples are walked differently and %d do not show the chain',
              [Binary.Caption, Ord(Rule), ControlMisses[Rule], Totals.Samples, ControlChainLost[Rule]]));
          end;
          Note(Format('%s: %d samples on %d addresses (%d with the top frame in the RTL, %d in the system); ' +
            '%d show the chain the source says, %d identical to the engine''s walk', [Binary.Caption, Totals.Samples,
            Distinct.Count, Totals.TopInRtl, Totals.TopInSystem, Totals.RightChain, Totals.Identical]));
        finally
          Distinct.Free;
        end;
      finally
        ControlChainLost.Free;
        ControlMisses.Free;
        ControlTables.Free;
        Rig.Free;
      end;
    end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Win32_PlainSuspendThread_GivesAContextAsGoodAsWow64SuspendThread;
// Wow64SuspendThread costs more than SuspendThread on a 32-bit thread. The
// thread under test crosses into its 64-bit half on every pass of its loop
// (SwitchToThread), which is where a 32-bit context read after a plain
// SuspendThread could be stale: every sample must still show the chain.
const
  SAMPLES = 3000;
begin
  for var UseWow64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, False);
    Binary.Caption := Binary.Caption + ' -spin syscall';
    if UseWow64 then
      Binary.Caption := Binary.Caption + ', Wow64SuspendThread'
    else
      Binary.Caption := Binary.Caption + ', SuspendThread';
    var Rig := TRig.Create(Binary, '-spin syscall');
    try
      var Spinner: TSampleThreadRef;
      if not StartSpinning(Self, Rig, Spinner) then
        Continue;
      Rig.Sampler.UseWow64Suspend := UseWow64;
      var Right := 0;
      var Taken := 0;
      var InSystem := 0;
      for var I := 1 to SAMPLES do begin
        if (I and 31) = 0 then
          Rig.Session.Pump;
        var Shot: TSampleShot;
        var Frames := Rig.Walk(Spinner, Shot);
        if Length(Frames) = 0 then
          Continue;
        Inc(Taken);
        if not Rig.InMainImage(Frames[0]) then
          Inc(InSystem);
        if IsASpinChain(Rig, 'syscall', Frames) and (Shot.Walk.Ending = sweBottom) then
          Inc(Right)
        else
          Check(False, Format('%s, sample %d: %s (ending %s)', [Binary.Caption, I, Rig.Describe(Frames),
            SampleWalkEndName(Shot.Walk.Ending)]));
      end;
      Check(Taken + Rig.Sampler.Discarded = SAMPLES, Format('%s: %d samples taken and %d discarded of %d',
        [Binary.Caption, Taken, Rig.Sampler.Discarded, SAMPLES]));
      Check(Right = Taken, Format('%s: %d of %d samples show the chain the source says', [Binary.Caption, Right, Taken]));
      Check(InSystem > SAMPLES div 10, Format('%s: only %d samples had their top frame in the system',
        [Binary.Caption, InSystem]));
      Note(Format('%s: %d samples, %d discarded, %d with the top frame in the system, %d show the chain',
        [Binary.Caption, Taken, Rig.Sampler.Discarded, InSystem, Right]));
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Code_UnderABreakpoint_IsReadAsTheProgramsOwn;
// Both walkers read code: the x64 one to see whether a frame stands in an
// epilogue, the x86 one to follow a routine to its `ret`. A breakpoint byte on
// that code must not be what they read. The thread is taken to the last `pop`
// of LeafPushing's epilogue and a breakpoint is planted on the `ret` behind
// it: read as the program's bytes the stack is whole; read raw, with the $CC,
// it is not -- which is the negative control.
const
  POP_FIRST = $58;
  POP_LAST  = $5F;
  RET       = $C3;
  INT3      = $CC;
  CHAIN     = 'LeafPushing < CallLeaves < RunLeaves < ' + MAIN_BLOCK;
  SUFFIX: array[Boolean] of string = ('_32', '_64');
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, Is64);
    var Rig := TRig.Create(Binary, '');
    try
      Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_LEAF_PUSHING' + SUFFIX[Is64])]);
      if not Rig.RunToNextStop then begin
        Check(False, Binary.Caption + ': did not stop inside LeafPushing');
        Continue;
      end;
      Rig.Attach;
      Rig.SetLines(SAMPLE_SOURCE, nil);
      var Ref := Rig.StoppedRef;
      var Process := Rig.Target.SampleProcessHandle;

      // Instruction by instruction to the `pop` that has the `ret` behind it.
      var Shot: TSampleShot;
      var OnTheLastPop := False;
      for var Step := 0 to 8 do begin
        Rig.Walk(Ref, Shot);
        var Code: array[0..1] of Byte;
        if not Rig.Target.ReadProgramBytes(Shot.Regs.Pc, @Code, SizeOf(Code)) then
          Break;
        OnTheLastPop := (Code[0] >= POP_FIRST) and (Code[0] <= POP_LAST) and (Code[1] = RET);
        if OnTheLastPop then
          Break;
        var Reason: string;
        if not (Rig.Session.StepInstruction(iskInto, 0, Reason) and Rig.RunToNextStop) then
          Break;
      end;
      if not OnTheLastPop then begin
        Check(False, Binary.Caption + ': the last pop of LeafPushing''s epilogue was not reached');
        Continue;
      end;

      var RetVA := Shot.Regs.Pc + 1;
      Check(Rig.Session.SetAddressBreakpoint(RetVA, '', '', '').Verified,
        Binary.Caption + ': the breakpoint on the ret was not accepted');
      Rig.Session.Pump;
      var Planted: Byte := 0;
      var Got: NativeUInt;
      ReadProcessMemory(Process, Pointer(RetVA), @Planted, 1, Got);
      Check(Planted = INT3, Format('%s: the byte at the ret is $%x, no breakpoint is planted there', [Binary.Caption,
        Planted]));

      // Tables that have read nothing yet: one through the engine, one raw.
      var Whole := Rig.NewTable(ALL_RULES);
      var Raw := TSampleModuleTable.Create(Is64,
        function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
        var
          Done: NativeUInt;
        begin
          Result := ReadProcessMemory(Process, Pointer(VA), Buf, Size, Done) and (Done = Size);
        end);
      try
        Raw.SyncModules(Rig.Target.SampleModules);
        Rig.Walk(Ref, Shot);
        var Frames := Rig.WalkAgain(Whole, Shot);
        Check(Rig.OwnChain(Frames) = CHAIN, Format('%s: read as the program''s code the stack shows "%s": %s',
          [Binary.Caption, Rig.OwnChain(Frames), Rig.Describe(Frames)]));
        if Is64 then
          Check(FramesEqual(Frames, Rig.Reference(Ref)), Binary.Caption + ': the walk differs from StackWalk64');
        var RawFrames := Rig.WalkAgain(Raw, Shot);
        Check(Rig.OwnChain(RawFrames) <> CHAIN, Format('%s: negative control: read with the breakpoint byte the ' +
          'stack is still whole: %s', [Binary.Caption, Rig.Describe(RawFrames)]));
      finally
        Raw.Free;
        Whole.Free;
      end;
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

{ 5. the capture }

procedure TSampleWalkTests.Capture_CopySmallerThanTheStack_EndsAtTheCopyWithACorrectPrefix;
// At the bottom of the recursion the stack in use is several kilobytes. A copy
// of 512 bytes gives the frames it covers, says that it ended at the copy, and
// gives all of them again once the walk may read on.
const
  SMALL_COPY = 512;
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, Is64);
    var Rig := TRig.Create(Binary, '');
    try
      Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_RECURSE_BOTTOM')]);
      if not Rig.RunToNextStop then begin
        Check(False, Binary.Caption + ': did not stop at the bottom of the recursion');
        Continue;
      end;
      Rig.Attach;
      var Ref := Rig.StoppedRef;
      var Shot: TSampleShot;
      var Whole := Rig.Walk(Ref, Shot);
      Check(Shot.StackInUse > 4 * SMALL_COPY, Format('%s: only %d bytes of stack in use', [Binary.Caption,
        Shot.StackInUse]));
      Check((Shot.Walk.StackBytesNeeded > SMALL_COPY) and (Shot.Walk.StackBytesNeeded <= Shot.StackInUse),
        Format('%s: the walk says it needed %d of %d bytes', [Binary.Caption, Shot.Walk.StackBytesNeeded,
          Shot.StackInUse]));

      Rig.Sampler.StackCopyBytes := SMALL_COPY;
      var Part := Rig.Walk(Ref, Shot);
      Check(Shot.Stack.Size = SMALL_COPY, Format('%s: %d bytes were copied', [Binary.Caption, Shot.Stack.Size]));
      Check(Shot.Walk.Ending = sweStackCopyEnd, Format('%s: the short walk ended with %s', [Binary.Caption,
        SampleWalkEndName(Shot.Walk.Ending)]));
      Check((Length(Part) >= 2) and (Length(Part) < Length(Whole)),
        Format('%s: the short walk has %d frames, the whole one %d', [Binary.Caption, Length(Part), Length(Whole)]));
      Check(IsPrefixOf(Part, Whole), Binary.Caption + ': the short walk is not the beginning of the whole one');

      var Process := Rig.Target.SampleProcessHandle;
      Rig.Table.ReadBeyondCopy :=
        function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
        var
          Got: NativeUInt;
        begin
          Result := ReadProcessMemory(Process, Pointer(VA), Buf, Size, Got) and (Got = Size);
        end;
      var Again := Rig.Walk(Ref, Shot);
      Check(FramesEqual(Again, Whole), Format('%s: reading beyond the copy gave %d frames, not the %d of the whole walk',
        [Binary.Caption, Length(Again), Length(Whole)]));
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TSampleWalkTests.Capture_StackPointerOutsideTheStack_IsDiscardedAndCounted;
begin
  for var Is64 in [True, False] do begin
    var Binary := FixtureBinary(SAMPLE_NAME, Is64);
    var Rig := TRig.Create(Binary, '');
    try
      Rig.SetLines(SAMPLE_SOURCE, [MarkerLine(TargetDir + SAMPLE_SOURCE, 'SW_MAIN_FIRST')]);
      if not Rig.RunToNextStop then begin
        Check(False, Binary.Caption + ': did not stop at SW_MAIN_FIRST');
        Continue;
      end;
      Rig.Attach;
      var Ref := Rig.StoppedRef;
      var Thread := Rig.Sampler.DescribeThread(Ref.ThreadId, Ref.Handle);
      Check((Thread.StackBase <> 0) and (Thread.StackFloor <> 0) and (Thread.StackFloor < Thread.StackBase),
        Format('%s: the bounds of the stack were not read: floor $%x, base $%x', [Binary.Caption, Thread.StackFloor,
          Thread.StackBase]));
      var Shot: TSampleShot;
      Check(Rig.Sampler.Capture(Thread, Shot) and (Shot.Outcome = smoCaptured), Binary.Caption + ': the capture failed');
      Check((Shot.Regs.Sp >= Thread.StackFloor) and (Shot.Regs.Sp < Thread.StackBase),
        Format('%s: the stack pointer $%x is outside the bounds read', [Binary.Caption, Shot.Regs.Sp]));
      Check(Shot.Stack.Size = Shot.StackInUse, Format('%s: %d bytes copied of %d in use', [Binary.Caption,
        Shot.Stack.Size, Shot.StackInUse]));

      // The same thread, described as if its stack ended below where it is.
      var Elsewhere := Thread;
      Elsewhere.StackBase  := Shot.Regs.Sp - $1000;
      Elsewhere.StackFloor := Shot.Regs.Sp - $100000;
      Check((not Rig.Sampler.Capture(Elsewhere, Shot)) and (Shot.Outcome = smoSpOutsideStack),
        Format('%s: a stack pointer outside the stack gave outcome %d', [Binary.Caption, Ord(Shot.Outcome)]));
      Check(Rig.Sampler.Discarded = 1, Format('%s: %d samples counted as discarded', [Binary.Caption,
        Rig.Sampler.Discarded]));
    finally
      Rig.Free;
    end;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TSampleWalkTests);

end.
