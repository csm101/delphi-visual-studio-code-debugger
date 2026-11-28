unit InsnRelocatorTests;

// Tests for the instruction relocator (DebuggerCore\InsnRelocator.pas,
// docs/PROFILER_COVERAGE_PLAN.md increment 9).
//
// THE DECODER IS THE ORACLE. Every copy is decoded at its new address and
// compared with the original decoded at the old one, by
// InsnRelocatorCheck.CheckRelocationEverywhere: the same instruction with the
// same absolute operands and targets, at both ends of the range the relocator
// reports, at a near address and at ordinary ones; and one step outside the
// range the copy is refused and, forced there, fails the comparison. No test
// compares a copy against bytes or addresses written by hand. What IS written
// by hand is the input (the bytes of a run, chosen to exercise one rule) and
// which rule the relocator must apply to it, or which reason it must refuse it
// with.
//
// The differential over the fixtures relocates every proven instruction of
// every routine with a line record, and the run a jump patch would displace
// at every confirmed record; DevTools\RelocationSweep does the same over large
// real binaries. The negative controls break one re-encoding rule at a time
// (TRelocMutation) and require the same check to catch it.
//
// Static throughout: no process is started.

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Generics.Collections,
  Disassembler, ZydisApi, RoutineAnalysis, InsnRelocator, InsnRelocatorCheck;

type
  [TestFixture]
  TInsnRelocatorTests = class
  private
    FProblems: TList<string>;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    function  Prepared(Is64: Boolean; Address: UInt64; const HexBytes: string; Calls: TRelocCallPolicy = rcpRefuse;
      Mutations: TRelocMutations = []): TRelocation;
    procedure ExpectRelocated(Is64: Boolean; Address: UInt64; const HexBytes: string; const Hows: array of TRelocHow;
      Calls: TRelocCallPolicy = rcpRefuse);
    procedure ExpectRefused(Is64: Boolean; Address: UInt64; const HexBytes: string; Why: TRelocRefusal;
      Calls: TRelocCallPolicy = rcpRefuse);
    function  RunDifferential(const RelativePath: string; Mutations: TRelocMutations = []): TRelocTally;
    procedure CheckDifferential(Is64: Boolean);
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // --- the differential over the fixtures ---
    [Test] procedure Differential_X64Fixtures_EveryCopyIsTheOriginal;
    [Test] procedure Differential_X86Fixtures_EveryCopyIsTheOriginal;

    // --- each re-encoding ---
    [Test] procedure Verbatim_IsCopiedByteForByte;
    [Test] procedure RipRelative_X64_GetsANewDisplacementToTheSameAddress;
    [Test] procedure BranchRel32_GetsANewRel32ToTheSameTarget;
    [Test] procedure JmpRel8_IsWidenedToRel32;
    [Test] procedure JccRel8_IsWidenedToRel32_EveryCondition;
    [Test] procedure LoopAndJrcxz_AreExpandedOverTwoJumps;
    [Test] procedure Call_AskedForAsAJump_JumpsToTheSameDestination;
    [Test] procedure Continuation_IsAppendedExactlyWhenControlFallsThrough;
    [Test] procedure MixedRuns_EveryInstructionKeepsItsMeaning;

    // --- each refusal ---
    [Test] procedure Refused_DecoderUnavailable;
    [Test] procedure Refused_EmptyRun;
    [Test] procedure Refused_NotWholeInstructions;
    [Test] procedure Refused_Call;
    [Test] procedure Refused_CallNotConvertible;
    [Test] procedure Refused_Trap;
    [Test] procedure Refused_BranchIntoRun;
    [Test] procedure Refused_ReferenceIntoRun;
    [Test] procedure Refused_BranchOperandSize;
    [Test] procedure Refused_AddressSizeOverride;
    [Test] procedure Refused_UnsupportedRelative;
    [Test] procedure Refused_OutOfReach;

    // --- where a copy may stand ---
    [Test] procedure Range_IsExact_AndReachesThePatchSite;
    [Test] procedure Range_Arithmetic_ShiftedIntersectAndNegativeOffsets;

    // --- negative controls ---
    [Test] procedure NegativeControl_EveryReencodingRuleBroken_IsCaught;
  end;

implementation

uses
  System.IOUtils,
  RoutineAnalysisTests;

const
  // Where the synthetic runs stand: a 64-bit DLL address, the default image
  // base of dcc64 (the range is then cut at zero), a 32-bit image, and the top
  // of the 32-bit address space, where a rel32 wraps.
  A64   = UInt64($7FF612345000);
  LOW64 = UInt64($400000);
  A32   = UInt64($00401000);
  TOP32 = UInt64($FFFFFF00);
  MAX_PROBLEMS_SHOWN = 25;
  REL32_SPAN = UInt64($80000000);

function FixtureRoot: string;
begin
  // RunTests.exe lives in <repo>\DebuggerTests\Win64\Debug\
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\');
end;

function ZydisDll: string;
begin
  Result := ExpandFileName(FixtureRoot + '..\ThirdParty\Zydis\bin\x64\Zydis.dll');
end;

function Hex(const Text: string): TBytes;
begin
  var Parts := Text.Split([' '], TStringSplitOptions.ExcludeEmpty);
  SetLength(Result, Length(Parts));
  for var I := 0 to High(Parts) do
    Result[I] := StrToInt('$' + Parts[I]);
end;

function ModeOf(Is64: Boolean): TDisasmMachineMode;
begin
  if Is64 then
    Exit(dmmLong64);
  Result := dmmLegacy32;
end;

function Caption(Is64: Boolean; Address: UInt64; const HexBytes: string): string;
begin
  var Bitness := 'x86';
  if Is64 then
    Bitness := 'x64';
  Result := Format('%s $%x [%s]', [Bitness, Address, HexBytes]);
end;

{ plumbing }

procedure TInsnRelocatorTests.Setup;
begin
  // docs/TRAPS.md: other tests leave the Zydis load latch pointed at a missing DLL.
  ZydisResetForTests;
  Assert.IsTrue(ZydisTryLoad(ZydisDll), 'real Zydis.dll must load: ' + ZydisStatusText);
  FProblems := TList<string>.Create;
end;

procedure TInsnRelocatorTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TInsnRelocatorTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TInsnRelocatorTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  var Text := TStringBuilder.Create;
  try
    Text.AppendFormat('%d problem(s):', [FProblems.Count]);
    for var I := 0 to FProblems.Count - 1 do begin
      if I = MAX_PROBLEMS_SHOWN then begin
        Text.AppendLine.Append('  ...');
        Break;
      end;
      Text.AppendLine.Append('  ').Append(FProblems[I]);
    end;
    Assert.Fail(Text.ToString);
  finally
    Text.Free;
  end;
end;

function TInsnRelocatorTests.Prepared(Is64: Boolean; Address: UInt64; const HexBytes: string;
  Calls: TRelocCallPolicy; Mutations: TRelocMutations): TRelocation;
var
  Options: TRelocOptions;
begin
  Options.Calls := Calls;
  Options.Mutations := Mutations;
  var Bytes := Hex(HexBytes);
  Result := PrepareRelocation(ModeOf(Is64), Address, PByte(Bytes), Length(Bytes), Options);
end;

// The run is relocated, each instruction by the rule named, and every copy is
// the original at every address tried.
procedure TInsnRelocatorTests.ExpectRelocated(Is64: Boolean; Address: UInt64; const HexBytes: string;
  const Hows: array of TRelocHow; Calls: TRelocCallPolicy);
begin
  var Where := Caption(Is64, Address, HexBytes);
  var Relocation := Prepared(Is64, Address, HexBytes, Calls);
  if not Relocation.Ok then begin
    Check(False, Where + ': refused: ' + Relocation.RefusalText);
    Exit;
  end;
  if Length(Relocation.Instructions) <> Length(Hows) then begin
    Check(False, Format('%s: %d instructions, expected %d', [Where, Length(Relocation.Instructions), Length(Hows)]));
    Exit;
  end;
  for var I := 0 to High(Hows) do
    Check(Relocation.Instructions[I].How = Hows[I], Format('%s: instruction %d %s, expected %s', [Where, I,
      RelocHowText(Relocation.Instructions[I].How), RelocHowText(Hows[I])]));
  var Found := CheckRelocationEverywhere(Relocation);
  Check(Found.Copies >= 3, Format('%s: only %d copies checked', [Where, Found.Copies]));
  for var Problem in Found.Problems do
    Check(False, Problem);
end;

procedure TInsnRelocatorTests.ExpectRefused(Is64: Boolean; Address: UInt64; const HexBytes: string;
  Why: TRelocRefusal; Calls: TRelocCallPolicy);
begin
  var Where := Caption(Is64, Address, HexBytes);
  var Relocation := Prepared(Is64, Address, HexBytes, Calls);
  Check(Relocation.Refusal = Why, Format('%s: expected "%s", got "%s"', [Where, RelocRefusalText(Why),
    Relocation.RefusalText]));
  if Relocation.Ok then
    Exit;
  Check((Relocation.CopyLength = 0) and (Relocation.Template = nil) and (Relocation.Instructions = nil),
    Where + ': a refused relocation still holds a copy');
  Check(Relocation.RefusalText <> '', Where + ': a refusal without words');
  var Code: TBytes;
  var Reason: string;
  Check(not Relocation.Emit(Relocation.SourceAddress + $100, Code, Reason) and (Code = nil),
    Where + ': a refused relocation emits a copy');
end;

function TInsnRelocatorTests.RunDifferential(const RelativePath: string; Mutations: TRelocMutations): TRelocTally;
begin
  var Binary := TAnalysedBinary.Create(RelativePath, FixtureRoot + RelativePath);
  try
    var Differential := TRelocationDifferential.Create(ModeOf(Binary.Is64), Binary.Image.Read,
      Binary.Image.ImageBase, Mutations);
    try
      for var I := 0 to High(Binary.Map.Routines) do
        if Binary.Map.Routines[I].LineCount > 0 then
          Differential.AddRoutine(Binary.Analyzer.Analyze(I));
      var Unmapped := Binary.Analyzer.UnmappedFunctions;
      for var I := 0 to High(Unmapped) do
        Differential.AddRoutine(Binary.Analyzer.AnalyzeUnmapped(I));
      Result := Differential.Tally;
    finally
      Differential.Free;
    end;
  finally
    Binary.Free;
  end;
end;

procedure TInsnRelocatorTests.CheckDifferential(Is64: Boolean);
begin
  var Bitness := 'Win32';
  if Is64 then
    Bitness := 'Win64';
  var Total := Default(TRelocTally);
  for var Name in ['AnalysisSample.exe', 'TestTarget.exe', 'TestPackage.bpl'] do begin
    var Path := Format('TestTarget\%s\Debug\%s', [Bitness, Name]);
    var Tally := RunDifferential(Path);
    Check(Tally.Failures = 0, Format('%s: %d failure(s)', [Path, Tally.Failures]));
    for var Text in Tally.FailureTexts do
      Check(False, Path + ': ' + Text);
    for var How := Low(TRelocHow) to High(TRelocHow) do
      Inc(Total.InsnByHow[How], Tally.InsnByHow[How]);
    Inc(Total.CallsAsJump, Tally.CallsAsJump);
    Inc(Total.RunsRelocated, Tally.RunsRelocated);
    Inc(Total.Copies, Tally.Copies);
    Inc(Total.OutOfRangeCaught, Tally.OutOfRangeCaught);
  end;
  // Not vacuous: every rule the compilers' code exercises was exercised.
  Check(Total.Copies > 50000, Format('%s: only %d copies checked', [Bitness, Total.Copies]));
  Check(Total.OutOfRangeCaught > 10000, Format('%s: only %d copies forced out of range', [Bitness,
    Total.OutOfRangeCaught]));
  Check(Total.RunsRelocated > 1000, Format('%s: only %d line runs relocated', [Bitness, Total.RunsRelocated]));
  Check(Total.CallsAsJump > 1000, Format('%s: only %d calls copied as jumps', [Bitness, Total.CallsAsJump]));
  var Rules: TArray<TRelocHow> := [rhVerbatim, rhBranchRel32, rhJumpWidened, rhJccWidened];
  if Is64 then
    Rules := Rules + [rhRipRelative];
  for var How in Rules do
    Check(Total.InsnByHow[How] > 0, Format('%s: no instruction was %s', [Bitness, RelocHowText(How)]));
  AssertNoProblems;
end;

{ the differential }

procedure TInsnRelocatorTests.Differential_X64Fixtures_EveryCopyIsTheOriginal;
begin
  CheckDifferential(True);
end;

procedure TInsnRelocatorTests.Differential_X86Fixtures_EveryCopyIsTheOriginal;
begin
  CheckDifferential(False);
end;

{ re-encodings }

procedure TInsnRelocatorTests.Verbatim_IsCopiedByteForByte;
begin
  for var Run in ['55', '48 89 E5', '48 83 EC 20', 'C3', 'C2 08 00', '48 8B 44 24 28', 'FF E0', 'F3 A4', '0F 0B',
    'F4', '48 B8 88 77 66 55 44 33 22 11', '0F 1F 44 00 00', 'FF 24 C5 00 20 40 00'] do begin
    ExpectRelocated(True, A64, Run, [rhVerbatim]);
    ExpectRelocated(True, LOW64, Run, [rhVerbatim]);
  end;
  for var Run in ['55', '89 E5', 'C3', 'FF 24 85 00 20 40 00', 'A1 00 20 40 00', '68 00 20 40 00', 'FF 25 00 20 40 00',
    '64 89 20', 'EA 00 20 40 00 23 00'] do begin
    ExpectRelocated(False, A32, Run, [rhVerbatim]);
    ExpectRelocated(False, TOP32, Run, [rhVerbatim]);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.RipRelative_X64_GetsANewDisplacementToTheSameAddress;
begin
  for var Run in ['48 8B 05 10 00 00 00', '48 8D 0D F0 FF FF FF', 'C7 05 10 00 00 00 78 56 34 12',
    '83 3D 10 00 00 00 05', 'FF 25 10 00 00 00', '66 0F 6F 05 10 00 00 00', 'C5 F8 28 05 10 00 00 00',
    'F0 FF 05 10 00 00 00', '80 3D 10 00 00 00 7F'] do begin
    ExpectRelocated(True, A64, Run, [rhRipRelative]);
    ExpectRelocated(True, LOW64, Run, [rhRipRelative]);
  end;
  // Targets at both ends of the displacement's reach. (At the low image base
  // the bottom end would wrap under zero: refused, see Refused_OutOfReach.)
  for var Run in ['48 8B 05 00 00 00 80', '48 8B 05 FF FF FF 7F'] do
    ExpectRelocated(True, A64, Run, [rhRipRelative]);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.BranchRel32_GetsANewRel32ToTheSameTarget;
begin
  for var Run in ['E9 00 01 00 00', '0F 84 00 01 00 00', '0F 8F 00 FF FF FF', 'E9 FF FF FF 7F', 'E9 00 00 00 80',
    '3E 0F 85 00 01 00 00'] do
    ExpectRelocated(True, A64, Run, [rhBranchRel32]);
  for var Run in ['E9 00 01 00 00', '0F 84 00 01 00 00', '0F 8F 00 FF FF FF', 'E9 00 00 00 80'] do begin
    ExpectRelocated(False, A32, Run, [rhBranchRel32]);
    // At the top of the 4 GB space the target wraps to low memory.
    ExpectRelocated(False, TOP32, Run, [rhBranchRel32]);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.JmpRel8_IsWidenedToRel32;
begin
  for var Run in ['EB 10', 'EB 80', 'EB 7F'] do begin
    ExpectRelocated(True, A64, Run, [rhJumpWidened]);
    ExpectRelocated(False, A32, Run, [rhJumpWidened]);
  end;
  ExpectRelocated(True, A64, '48 EB 10', [rhJumpWidened]);
  // The target of a short jump near the top of the 4 GB space wraps.
  ExpectRelocated(False, UInt64($FFFFFFF0), 'EB 7F', [rhJumpWidened]);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.JccRel8_IsWidenedToRel32_EveryCondition;
begin
  for var Condition := $70 to $7F do begin
    ExpectRelocated(True, A64, IntToHex(Condition, 2) + ' 10', [rhJccWidened]);
    ExpectRelocated(False, A32, IntToHex(Condition, 2) + ' F0', [rhJccWidened]);
  end;
  // Branch hints and the BND prefix stay in front of the long form.
  for var Run in ['2E 74 10', '3E 75 10', 'F2 74 10'] do begin
    ExpectRelocated(True, A64, Run, [rhJccWidened]);
    ExpectRelocated(False, A32, Run, [rhJccWidened]);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.LoopAndJrcxz_AreExpandedOverTwoJumps;
begin
  for var Run in ['E0 10', 'E1 10', 'E2 10', 'E3 10', 'E2 F0'] do begin
    ExpectRelocated(True, A64, Run, [rhBranchExpanded]);
    ExpectRelocated(False, A32, Run, [rhBranchExpanded]);
  end;
  ExpectRelocated(True, A64, '48 E2 10', [rhBranchExpanded]);
  // A thread inside the expansion is past the branch: the positions there are
  // not the branch's own address (the checker derives them from the decode;
  // this pins the flag that tells a fault redirect so).
  var Relocation := Prepared(True, A64, 'E2 10');
  Check(Length(Relocation.Positions) = 4, Format('loop: %d positions', [Length(Relocation.Positions)]));
  if Length(Relocation.Positions) = 4 then begin
    Check(Relocation.Positions[0].AtInstructionStart, 'loop: the first position is not the instruction start');
    Check(not Relocation.Positions[1].AtInstructionStart, 'loop: the not-taken position claims the start');
    Check(not Relocation.Positions[2].AtInstructionStart, 'loop: the taken position claims the start');
    Check(Relocation.Positions[3].InsnIndex = -1, 'loop: the last position is not the continuation');
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Call_AskedForAsAJump_JumpsToTheSameDestination;
begin
  for var Run in ['E8 00 01 00 00', 'E8 00 00 00 80', 'FF 15 10 00 00 00', 'FF D0', '41 FF D4', 'FF 50 08',
    '41 FF 54 24 08', 'FF 14 C5 00 20 40 00'] do
    ExpectRelocated(True, A64, Run, [rhCallAsJump], rcpAsJump);
  for var Run in ['E8 00 01 00 00', 'FF 15 00 20 40 00', 'FF D0', 'FF 14 85 00 20 40 00', 'FF 50 08'] do begin
    ExpectRelocated(False, A32, Run, [rhCallAsJump], rcpAsJump);
    ExpectRelocated(False, TOP32, Run, [rhCallAsJump], rcpAsJump);
  end;
  // The call retargeted in place stays at the site and has pushed its return
  // address: the patch jump is the call itself, and a thread sent back to the
  // call must have that address popped.
  for var Is64 in [True, False] do begin
    var Address := A32;
    var PointerSize := 4;
    if Is64 then begin
      Address := A64;
      PointerSize := 8;
    end;
    var Relocation := Prepared(Is64, Address, 'FF 15 00 20 40 00', rcpAsJump);
    Check(Relocation.Ok and not Relocation.HasContinuation, Caption(Is64, Address, 'FF 15') + ': a continuation');
    Check(Relocation.SiteJumpEnd = Address + 6, Caption(Is64, Address, 'FF 15') + ': the site jump is not the call');
    Check((Length(Relocation.Positions) = 1) and (Relocation.Positions[0].StackAdjust = PointerSize),
      Caption(Is64, Address, 'FF 15') + ': the position does not pop the pushed return address');
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Continuation_IsAppendedExactlyWhenControlFallsThrough;
type
  TCase = record
    Run: string;
    Continues: Boolean;
  end;
const
  CASES: array[0..8] of TCase = ((Run: '55'; Continues: True), (Run: 'C3'; Continues: False),
    (Run: 'C2 04 00'; Continues: False), (Run: 'EB 10'; Continues: False), (Run: '74 10'; Continues: True),
    (Run: 'FF E0'; Continues: False), (Run: '0F 0B'; Continues: False), (Run: 'F4'; Continues: False),
    (Run: 'E2 10'; Continues: True));
begin
  for var Is64 in [True, False] do
    for var Item in CASES do begin
      var Address := A32;
      if Is64 then
        Address := A64;
      var Where := Caption(Is64, Address, Item.Run);
      var Relocation := Prepared(Is64, Address, Item.Run);
      Check(Relocation.Ok, Where + ': refused: ' + Relocation.RefusalText);
      Check(Relocation.HasContinuation = Item.Continues, Format('%s: continuation %s, expected %s', [Where,
        BoolToStr(Relocation.HasContinuation, True), BoolToStr(Item.Continues, True)]));
      Check(Relocation.ContinuationAddress = Address + UInt64(Length(Hex(Item.Run))),
        Where + ': the continuation does not go to the first address after the run');
      for var Problem in CheckRelocationEverywhere(Relocation).Problems do
        Check(False, Problem);
    end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.MixedRuns_EveryInstructionKeepsItsMeaning;
begin
  ExpectRelocated(True, A64, '55 48 89 E5 48 8B 05 10 00 00 00 74 10 EB 20',
    [rhVerbatim, rhVerbatim, rhRipRelative, rhJccWidened, rhJumpWidened]);
  ExpectRelocated(True, A64, '48 83 EC 28 E3 10 0F 84 00 01 00 00 48 8D 05 00 01 00 00',
    [rhVerbatim, rhBranchExpanded, rhBranchRel32, rhRipRelative]);
  ExpectRelocated(False, A32, '55 89 E5 A1 00 20 40 00 74 10 E9 00 01 00 00',
    [rhVerbatim, rhVerbatim, rhVerbatim, rhJccWidened, rhBranchRel32]);
  // A branch back to the first byte of the run is kept: that is the patch,
  // and entering it again is entering the line again.
  ExpectRelocated(True, A64, '48 FF C9 75 FB', [rhVerbatim, rhJccWidened]);
  ExpectRelocated(False, A32, '49 75 FD', [rhVerbatim, rhJccWidened]);
  AssertNoProblems;
end;

{ refusals }

procedure TInsnRelocatorTests.Refused_DecoderUnavailable;
begin
  ZydisResetForTests;
  try
    Assert.IsFalse(ZydisTryLoad(FixtureRoot + 'does-not-exist\InsnRelocatorTests\Zydis.dll'),
      'the decoder loaded from a path that does not exist');
    ExpectRefused(True, A64, '55', rrDecoderUnavailable);
    ExpectRefused(False, A32, '55', rrDecoderUnavailable);
  finally
    ZydisResetForTests;
    ZydisTryLoad(ZydisDll);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_EmptyRun;
begin
  ExpectRefused(True, A64, '', rrEmptyRun);
  ExpectRefused(False, A32, '', rrEmptyRun);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_NotWholeInstructions;
begin
  // Cut by the end of the run, or no instruction at all.
  for var Run in ['E9 00 01 00', '90 48 8B', '48 8B 05 10 00', '06'] do
    ExpectRefused(True, A64, Run, rrNotWholeInstructions);
  for var Run in ['E9 00 01 00', '90 8B', '0F'] do
    ExpectRefused(False, A32, Run, rrNotWholeInstructions);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_Call;
begin
  for var Run in ['E8 00 01 00 00', 'FF 15 10 00 00 00', 'FF D0', '55 E8 00 01 00 00'] do begin
    ExpectRefused(True, A64, Run, rrCall);
    ExpectRefused(False, A32, Run, rrCall);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_CallNotConvertible;
begin
  // Not the whole run: the instructions in front of it would be displaced
  // while the call itself stays where it is.
  ExpectRefused(True, A64, '90 E8 00 01 00 00', rrCallNotConvertible, rcpAsJump);
  ExpectRefused(True, A64, 'E8 00 01 00 00 90', rrCallNotConvertible, rcpAsJump);
  // A far call.
  ExpectRefused(True, A64, 'FF 1D 10 00 00 00', rrCallNotConvertible, rcpAsJump);
  ExpectRefused(False, A32, '9A 00 20 40 00 23 00', rrCallNotConvertible, rcpAsJump);
  ExpectRefused(False, A32, 'FF 1D 00 20 40 00', rrCallNotConvertible, rcpAsJump);
  // An operand read through the stack pointer, which the retargeted call has
  // already moved.
  for var Run in ['FF 54 24 08', 'FF 14 24', 'FF D4'] do begin
    ExpectRefused(True, A64, Run, rrCallNotConvertible, rcpAsJump);
    ExpectRefused(False, A32, Run, rrCallNotConvertible, rcpAsJump);
  end;
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_Trap;
begin
  for var Run in ['CC', 'CD 03', 'CD 2D', 'CD 29', 'F1', '90 CC'] do begin
    ExpectRefused(True, A64, Run, rrTrap);
    ExpectRefused(False, A32, Run, rrTrap);
  end;
  ExpectRefused(False, A32, 'CE', rrTrap);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_BranchIntoRun;
begin
  // A branch to a byte the patch overwrites, strictly inside the run.
  for var Run in ['EB 01 90 90', '74 00 90', 'E9 00 00 00 00 90', '0F 84 01 00 00 00 90 90', 'E2 00 90'] do begin
    ExpectRefused(True, A64, Run, rrBranchIntoRun);
    ExpectRefused(False, A32, Run, rrBranchIntoRun);
  end;
  // Into its own bytes.
  ExpectRefused(True, A64, 'EB FF', rrBranchIntoRun);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_ReferenceIntoRun;
begin
  // A RIP-relative operand on the run itself (its first byte included: the
  // patch is read, not the instruction).
  ExpectRefused(True, A64, '48 8D 05 F9 FF FF FF', rrReferenceIntoRun);
  ExpectRefused(True, A64, '90 8B 05 F9 FF FF FF', rrReferenceIntoRun);
  ExpectRefused(True, A64, 'FF 25 FA FF FF FF', rrReferenceIntoRun);
  // An absolute memory operand on the run, an address-sized immediate
  // strictly inside it.
  ExpectRefused(False, A32, 'A1 00 10 40 00', rrReferenceIntoRun);
  ExpectRefused(False, A32, '68 01 10 40 00', rrReferenceIntoRun);
  ExpectRefused(False, A32, 'C7 05 00 20 40 00 05 10 40 00', rrReferenceIntoRun);
  ExpectRefused(True, A64, '48 B8 01 50 34 12 F6 7F 00 00', rrReferenceIntoRun);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_BranchOperandSize;
begin
  // 32-bit code truncates the target to 16 bits; in 64-bit code the vendors
  // disagree on what the prefix does.
  ExpectRefused(False, A32, '66 E9 10 00', rrBranchOperandSize);
  ExpectRefused(False, A32, '66 74 10', rrBranchOperandSize);
  ExpectRefused(False, A32, '66 EB 10', rrBranchOperandSize);
  ExpectRefused(True, A64, '66 EB 10', rrBranchOperandSize);
  ExpectRefused(True, A64, '66 74 10', rrBranchOperandSize);
  ExpectRefused(False, A32, '66 FF 15 00 20 40 00', rrBranchOperandSize, rcpAsJump);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_AddressSizeOverride;
begin
  ExpectRefused(True, A64, '67 48 8B 05 10 00 00 00', rrAddressSizeOverride);
  ExpectRefused(True, A64, '67 E3 10', rrAddressSizeOverride);
  ExpectRefused(True, A64, '67 EB 10', rrAddressSizeOverride);
  ExpectRefused(False, A32, '67 E3 10', rrAddressSizeOverride);
  ExpectRefused(False, A32, '67 74 10', rrAddressSizeOverride);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_UnsupportedRelative;
begin
  // xbegin: relative to the instruction, and no re-encoding for it.
  ExpectRefused(True, A64, 'C7 F8 00 01 00 00', rrUnsupportedRelative);
  ExpectRefused(False, A32, 'C7 F8 00 01 00 00', rrUnsupportedRelative);
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Refused_OutOfReach;
begin
  // A long jump to the top of its reach, a short one that grows by four bytes
  // in the copy, and an operand at the bottom of its reach: no address keeps
  // both far fields in reach once the gap between them has shrunk.
  ExpectRefused(True, A64, '0F 84 FF FF FF 7F 75 10 48 8B 05 00 00 00 80', rrOutOfReach);
  // An operand that only reaches its address by wrapping under zero, which
  // the range does not model (no compiled code does it).
  ExpectRefused(True, LOW64, '48 8B 05 00 00 00 80', rrOutOfReach);

  // An address outside the range is refused by Emit and by the one-call form.
  for var Is64 in [True, False] do begin
    var Address := A32;
    if Is64 then
      Address := A64;
    var Relocation := Prepared(Is64, Address, '55');
    Assert.IsTrue(Relocation.Ok, Relocation.RefusalText);
    var Code: TBytes;
    var Why: string;
    var Outside := Relocation.Range.Hi + 1;
    Check(not Relocation.Emit(Outside, Code, Why) and (Code = nil) and Why.Contains(RelocRefusalText(rrOutOfReach)),
      Caption(Is64, Address, '55') + ': Emit accepted an address outside the range');
    var Options := Default(TRelocOptions);
    var Again: TRelocation;
    Check(not RelocateInstructions(ModeOf(Is64), Address, Hex('55'), Outside, Options, Again, Code) and
      (Again.Refusal = rrOutOfReach), Caption(Is64, Address, '55') + ': RelocateInstructions accepted it');
  end;
  // 64-bit: far from the patch site.
  var Code: TBytes;
  var Why: string;
  var Near := Prepared(True, A64, '55');
  Check(not Near.Emit(A64 + 4 * REL32_SPAN, Code, Why),
    'an address 8 GB from the patch site was accepted');
  AssertNoProblems;
end;

{ range }

procedure TInsnRelocatorTests.Range_IsExact_AndReachesThePatchSite;
begin
  for var Run in ['55', '48 8B 05 00 00 00 80', '48 8B 05 FF FF FF 7F', 'E9 00 00 00 80', '0F 84 FF FF FF 7F'] do begin
    var Relocation := Prepared(True, A64, Run);
    var Where := Caption(True, A64, Run);
    if not Relocation.Ok then begin
      Check(False, Where + ': refused: ' + Relocation.RefusalText);
      Continue;
    end;
    // Within reach of the patch jump at the site, both ways.
    var SiteEnd := Relocation.SiteJumpEnd;
    Check(SiteEnd = A64 + RELOC_PATCH_LENGTH, Where + ': the site jump does not end five bytes after the site');
    Check((Relocation.Range.Lo >= SiteEnd - REL32_SPAN) and (Relocation.Range.Hi <= SiteEnd + REL32_SPAN - 1),
      Format('%s: the range $%x..$%x is not within reach of the site', [Where, Relocation.Range.Lo,
      Relocation.Range.Hi]));
    // Exact: both ends work, one step beyond either is refused and, forced
    // there, wrong.
    var Found := CheckRelocationEverywhere(Relocation);
    Check(Found.OutsideRefused = 2, Format('%s: %d addresses outside refused', [Where, Found.OutsideRefused]));
    Check(Found.OutsideCaught = 2, Format('%s: %d copies forced outside caught', [Where, Found.OutsideCaught]));
    for var Problem in Found.Problems do
      Check(False, Problem);
  end;
  // Without any target but the continuation, the patch site is what bounds
  // the range from below.
  var Plain := Prepared(True, A64, '55');
  Check(Plain.Range.Lo = A64 + RELOC_PATCH_LENGTH - REL32_SPAN, Format('push rbp: the range starts at $%x',
    [Plain.Range.Lo]));
  // At the default dcc64 image base the range is cut at zero, and zero works.
  var Low := Prepared(True, LOW64, '48 8B 05 10 00 00 00');
  Check(Low.Ok and (Low.Range.Lo = 0), 'mov at $400000: the range does not start at zero');
  // 32-bit: everything, but the copy must end inside 4 GB.
  var Wide := Prepared(False, A32, '74 10');
  Check(Wide.Ok and (Wide.Range.Lo = 0) and (Wide.Range.Hi = UInt64($100000000) - UInt64(Wide.CopyLength)),
    Format('jz on x86: range $%x..$%x for %d bytes', [Wide.Range.Lo, Wide.Range.Hi, Wide.CopyLength]));
  AssertNoProblems;
end;

procedure TInsnRelocatorTests.Range_Arithmetic_ShiftedIntersectAndNegativeOffsets;
begin
  var Range := TRelocAddressRange.Everything(dmmLong64);
  Range.RequireReach(-16, A64);
  // Base - 16 + rel32 = A64: the base may stand up to 16 bytes further on.
  Check((Range.Lo = A64 + 16 - (REL32_SPAN - 1)) and (Range.Hi = A64 + 16 + REL32_SPAN),
    Format('RequireReach(-16): $%x..$%x', [Range.Lo, Range.Hi]));
  var Shifted := Range.Shifted(-16);
  Check((Shifted.Lo = Range.Lo - 16) and (Shifted.Hi = Range.Hi - 16), 'Shifted(-16) did not move both ends');
  var Other := TRelocAddressRange.Everything(dmmLong64);
  Other.Lo := A64;
  Other.Hi := A64 + 100;
  Range.Intersect(Other);
  Check((Range.Lo = A64) and (Range.Hi = A64 + 100), 'Intersect did not keep the common part');
  var Cut := Range.Shifted(-Int64(A64) - 50);
  Check((Cut.Lo = 0) and (Cut.Hi = 50), Format('Shifted partly below zero: $%x..$%x', [Cut.Lo, Cut.Hi]));
  Check(Range.Shifted(-Int64(A64) - 1000).IsEmpty, 'a range moved wholly below zero is not empty');
  var Top := TRelocAddressRange.Everything(dmmLegacy32);
  Check(Top.Shifted(16).Hi = UInt64($FFFFFFFF), 'Shifted past 4 GB was not cut at the end of the 32-bit space');
  Check(Top.Shifted(Int64(UInt64($100000000))).IsEmpty, 'a range moved wholly past 4 GB is not empty');
  var Reached := TRelocAddressRange.Everything(dmmLegacy32);
  Reached.RequireReach(5, A32);
  Reached.RequireReachedFrom(A32, 0);
  Check((Reached.Lo = 0) and (Reached.Hi = UInt64($FFFFFFFF)), 'a 32-bit rel32 does not reach everything');
  AssertNoProblems;
end;

{ negative controls }

procedure TInsnRelocatorTests.NegativeControl_EveryReencodingRuleBroken_IsCaught;
type
  TCase = record
    Is64: Boolean;
    Address: UInt64;
    Run: string;
    Calls: TRelocCallPolicy;
  end;

  function Make(Is64: Boolean; const Run: string; Calls: TRelocCallPolicy = rcpRefuse): TCase;
  begin
    Result.Is64 := Is64;
    Result.Address := A32;
    if Is64 then
      Result.Address := A64;
    Result.Run := Run;
    Result.Calls := Calls;
  end;

  function CasesOf(Mutation: TRelocMutation): TArray<TCase>;
  begin
    case Mutation of
      rmVerbatimCopy:    Result := [Make(True, '48 89 E5'), Make(False, '89 E5')];
      rmRipDisplacement: Result := [Make(True, '48 8B 05 10 00 00 00')];
      rmBranchRel32:     Result := [Make(True, 'E9 00 01 00 00'), Make(False, '0F 84 00 01 00 00')];
      rmWidenedJump:     Result := [Make(True, 'EB 10'), Make(False, 'EB 10')];
      rmWidenedJcc:      Result := [Make(True, '74 10'), Make(False, '7C 10')];
      rmExpansion:       Result := [Make(True, 'E2 10'), Make(False, 'E3 10')];
      rmCallAsJump:      Result := [Make(True, 'E8 00 01 00 00', rcpAsJump), Make(True, 'FF 15 10 00 00 00', rcpAsJump),
                           Make(False, 'FF 15 00 20 40 00', rcpAsJump)];
      rmContinuation:    Result := [Make(True, '55'), Make(False, '74 10')];
      rmReach:           Result := [Make(True, '48 8B 05 10 00 00 00'), Make(False, '55')];
    end;
  end;

  // Problems the check finds in the cases of a mutation, the relocator asked
  // for it or not.
  function ProblemsIn(Mutation: TRelocMutation; Mutations: TRelocMutations): Integer;
  begin
    Result := 0;
    for var Item in CasesOf(Mutation) do begin
      var Relocation := Prepared(Item.Is64, Item.Address, Item.Run, Item.Calls, Mutations);
      Check(Relocation.Ok, Caption(Item.Is64, Item.Address, Item.Run) + ': refused: ' + Relocation.RefusalText);
      Inc(Result, Length(CheckRelocationEverywhere(Relocation).Problems));
    end;
  end;

  // Whether the clean differential of a fixture exercises the rule a mutation
  // breaks.
  function Exercised(const Clean: TRelocTally; Mutation: TRelocMutation): Boolean;
  const
    RULE: array[TRelocMutation] of TRelocHow = (rhVerbatim, rhRipRelative, rhBranchRel32, rhJumpWidened,
      rhJccWidened, rhBranchExpanded, rhCallAsJump, rhVerbatim, rhVerbatim);
  begin
    if Mutation = rmCallAsJump then
      Exit(Clean.CallsAsJump > 0);
    Result := Clean.InsnByHow[RULE[Mutation]] > 0;
  end;

begin
  for var Mutation := Low(TRelocMutation) to High(TRelocMutation) do begin
    var Name := Format('mutation %d', [Ord(Mutation)]);
    // Broken: the synthetic runs of the rule fail the check...
    Check(ProblemsIn(Mutation, [Mutation]) > 0, Name + ': the check did not catch it on the synthetic runs');
    // ...restored: they pass.
    Check(ProblemsIn(Mutation, []) = 0, Name + ': the synthetic runs fail without it');
  end;

  // And the differential over the sample of each bitness catches every rule
  // the compiler's code exercises there.
  for var Bitness in ['Win64', 'Win32'] do begin
    var Path := Format('TestTarget\%s\Debug\AnalysisSample.exe', [Bitness]);
    var Clean := RunDifferential(Path);
    Check(Clean.Failures = 0, Format('%s: %d failures without a mutation', [Path, Clean.Failures]));
    var Caught := 0;
    for var Mutation := Low(TRelocMutation) to High(TRelocMutation) do begin
      if not Exercised(Clean, Mutation) then
        Continue;
      var Broken := RunDifferential(Path, [Mutation]);
      Check(Broken.Failures > 0, Format('%s: mutation %d was not caught by the differential', [Path, Ord(Mutation)]));
      Inc(Caught);
    end;
    Check(Caught >= 7, Format('%s: only %d mutations exercised by the sample', [Path, Caught]));
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TInsnRelocatorTests);

end.
