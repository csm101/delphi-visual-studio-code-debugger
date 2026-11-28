unit InsnRelocatorCheck;

// The independent check of a relocated copy (InsnRelocator.pas), and the
// differential that applies it to every instruction of an analysed module.
//
// THE DECODER IS THE ORACLE. A copy is right when, decoded at its new address,
// it is the same instruction with the same absolute operands and targets as
// the original decoded at the old one. Nothing is compared against bytes or
// numbers written by hand, and nothing the relocator says about HOW it copied
// an instruction is believed: the check decodes the run again by itself,
// decodes the copy from its first byte to its last, and compares
//
//   * the instruction's TEXT. Zydis prints a relative branch and a
//     RIP-relative operand as the absolute address they designate, computed by
//     its own formatter from the address the instruction is given -- not by
//     the arithmetic of ZydisApi the relocator used -- so equal text at two
//     addresses is the same mnemonic with the same operands going to the same
//     places. `jmp rel8` and `jmp rel32` print alike, and so do the two forms
//     of every `jcc`;
//   * the decoder's raw facts: branch target, memory target, kind;
//   * the bytes that have no reason to differ: all of them for an instruction
//     that depends on no address, all but the displacement field the DECODER
//     reports for a RIP-relative one, the prefixes of a branch.
//
// Three shapes are not "the same instruction", and are checked for what they
// are, each recognised from the ORIGINAL, never from the relocator's claim: a
// call asked for as a jump (the text must be the original's with `jmp` for
// `call`), an expanded `loop` / `jrcxz` (the same instruction to the long
// jump, a short jump over it, a long jump to the original target), and the
// continuation (a `jmp` to the first address after the run, present exactly
// when the run's last instruction lets control through).
//
// It also checks what the relocator reports beside the bytes -- the map from
// each instruction to its copy, the exits, the positions a fault is sent back
// to -- against what the decode of the run and of the copy say, and on 64-bit
// code that the address is in reach of the patch site.
//
// TRelocationDifferential walks the analysis of a routine
// (RoutineAnalysis.pas) and relocates every proven instruction, and every run
// a jump patch would displace at a confirmed line record, to several
// addresses: the two ends of the range the relocator allows, which on 64-bit
// code are 2 GB away from a target, a near one, and ordinary ones. It also
// asks for the addresses just outside the range: they must be refused, and a
// copy forced out there must fail the check -- the range is exact, not merely
// safe.
//
// The check is cheap enough to run on a trampoline before it is installed.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils,
  Disassembler, ZydisApi, RoutineAnalysis, InsnRelocator;

type
  /// <summary>One decoded instruction: where it is, the decoder's facts, and
  /// its text.</summary>
  TCheckedInsn = record
    /// <summary>Offset in the run or in the copy.</summary>
    Offset: Integer;
    /// <summary>The decoder's facts.</summary>
    Detail: TZydisInstructionDetail;
    /// <summary>Intel-syntax text, with absolute addresses.</summary>
    Text: string;
  end;

  /// <summary>Checks copies of one relocation against the original, with the
  /// decoder as the oracle.</summary>
  TRelocationChecker = record
  private
    FRelocation:   TRelocation;
    FMode:         TZydisMachineMode;
    FSource:       TArray<TCheckedInsn>;
    FProblem:      string;
    FCopy:         TArray<TCheckedInsn>;
    FCopyCount:    Integer;
    FTarget:       UInt64;
    FChunkStart:   TArray<Integer>;
    FContinuation: Integer;
    function IsCallAsJump(Index: Integer): Boolean;
    function IsShortOnlyBranch(Index: Integer): Boolean;
    function ExpectedContinuation: Boolean;
    function ExpectedSiteJumpEnd: UInt64;
    function DecodeCopy(const Code: TBytes; out Problem: string): Boolean;
    function SameBytesButDisplacement(const Original, Copy_: TCheckedInsn; const Code: TBytes): Boolean;
    function SameInstruction(const Original, Copy_: TCheckedInsn; const Code: TBytes;
      out Problem: string): Boolean;
    function IsCallTurnedJump(const Original, Copy_: TCheckedInsn; const Code: TBytes): Boolean;
    function CallAsJump(const Original, Copy_: TCheckedInsn; const Code: TBytes;
      out Problem: string): Boolean;
    function Expansion(Index, First: Integer; const Code: TBytes; out Problem: string): Boolean;
    function CheckInstruction(Index: Integer; var Cursor: Integer; const Code: TBytes;
      out Problem: string): Boolean;
    function CheckContinuation(var Cursor: Integer; out Problem: string): Boolean;
    function CheckNoCall(out Problem: string): Boolean;
    function CheckExits(out Problem: string): Boolean;
    function CheckPositions(out Problem: string): Boolean;
    function CheckReach(out Problem: string): Boolean;
  public
    /// <summary>Decodes the run again, apart from the relocator, and compares
    /// its boundaries with the relocation's map.</summary>
    /// <param name="Relocation">A relocation that is <c>Ok</c>.</param>
    /// <returns>The checker. A run that does not decode as the relocation
    /// claims makes every <c>Check</c> fail with that reason.</returns>
    class function Prepare(const Relocation: TRelocation): TRelocationChecker; static;
    /// <summary>Checks one copy.</summary>
    /// <param name="TargetAddress">Address the copy was emitted for.</param>
    /// <param name="Code">The copy.</param>
    /// <param name="Problem">Receives what is wrong when the result is False.</param>
    /// <returns>True when the address is inside the relocation's range, the
    /// copy is the original, instruction for instruction, followed by the
    /// continuation it needs, and the relocation's map, exits and positions
    /// hold.</returns>
    function Check(TargetAddress: UInt64; const Code: TBytes; out Problem: string): Boolean;
    /// <summary>The same check without consulting the range the relocation
    /// reports: a copy forced to an address outside it must still fail, which
    /// is what shows the range exact rather than merely safe.</summary>
    /// <param name="TargetAddress">Address the copy was emitted for.</param>
    /// <param name="Code">The copy.</param>
    /// <param name="Problem">Receives what is wrong when the result is False.</param>
    /// <returns>True when the copy does what the run does, at that address.</returns>
    function CheckWithoutRange(TargetAddress: UInt64; const Code: TBytes; out Problem: string): Boolean;
  end;

  /// <summary>The counts of a differential run.</summary>
  TRelocTally = record
    /// <summary>Single instructions tried, each as a run of one.</summary>
    Instructions: Int64;
    /// <summary>Of those, relocated: by how.</summary>
    InsnByHow: array[TRelocHow] of Int64;
    /// <summary>Of those, refused: by reason.</summary>
    InsnRefused: array[TRelocRefusal] of Int64;
    /// <summary>Calls tried a second time, asked for as a jump: copied.</summary>
    CallsAsJump: Int64;
    /// <summary>Calls asked for as a jump and refused: by reason.</summary>
    CallsAsJumpRefused: array[TRelocRefusal] of Int64;
    /// <summary>Confirmed line records met.</summary>
    LineRecords: Int64;
    /// <summary>Records with fewer than five bytes of proven instructions
    /// before the routine's end or an unproven byte: no run.</summary>
    RunsTooShort: Int64;
    /// <summary>Runs tried: the instructions a five-byte patch at a confirmed
    /// record would displace.</summary>
    Runs: Int64;
    /// <summary>Instructions in those runs.</summary>
    RunInstructions: Int64;
    /// <summary>Runs relocated.</summary>
    RunsRelocated: Int64;
    /// <summary>Instructions of the relocated runs: by how.</summary>
    RunInsnByHow: array[TRelocHow] of Int64;
    /// <summary>Runs refused: by reason.</summary>
    RunsRefused: array[TRelocRefusal] of Int64;
    /// <summary>Runs that points 1, 2, 3 and 6 of the jump rule admit and
    /// that hold no call: the ones a jump patch would really displace.</summary>
    AdmittedRuns: Int64;
    /// <summary>Admitted runs relocated.</summary>
    AdmittedRelocated: Int64;
    /// <summary>Admitted runs the relocator refused: by reason.</summary>
    AdmittedRefused: array[TRelocRefusal] of Int64;
    /// <summary>Copies emitted and checked.</summary>
    Copies: Int64;
    /// <summary>Addresses outside the range asked for and refused.</summary>
    OutOfRangeRefused: Int64;
    /// <summary>Copies forced to an address outside the range that failed the
    /// check, as they must.</summary>
    OutOfRangeCaught: Int64;
    /// <summary>Copies that failed the check, addresses outside the range that
    /// were not refused, and copies forced outside the range that passed.
    /// Must be 0.</summary>
    Failures: Int64;
    /// <summary>The first failures, in words.</summary>
    FailureTexts: TArray<string>;
    /// <summary>The first few refusals of each reason, single instructions,
    /// calls as jumps and runs alike: address and refusal text.</summary>
    RefusalExamples: array[TRelocRefusal] of TArray<string>;
    /// <summary>Total of <c>InsnByHow</c>.</summary>
    /// <returns>The number of single instructions relocated.</returns>
    function InsnRelocated: Int64;
  end;

  /// <summary>Relocates every instruction and every patch run of analysed
  /// routines and checks every copy.</summary>
  TRelocationDifferential = class
  private
    FMode:      TDisasmMachineMode;
    FReader:    TDisasmByteReader;
    FImageBase: UInt64;
    FMutations: TRelocMutations;
    FTally:     TRelocTally;
    FCode:      TBytes;
    FMaxFailures:     Integer;
    FMaxFailureTexts: Integer;
    procedure Fail(const Text: string);
    procedure NoteRefusal(const Relocation: TRelocation);
    function  ReadRoutine(const Analysis: TRoutineAnalysis): Boolean;
    procedure CheckEveryAddress(const Relocation: TRelocation);
    function  Relocate(Address: UInt64; Offset, Count: Integer; Calls: TRelocCallPolicy): TRelocation;
    procedure AddInstruction(const Analysis: TRoutineAnalysis; Offset: Integer);
    procedure AddRun(const Analysis: TRoutineAnalysis; const Line: TRoutineLine);
  public
    /// <summary>Prepares a differential over one module.</summary>
    /// <param name="Mode">Machine mode of the module's code.</param>
    /// <param name="Reader">Reads the module's bytes by virtual address.</param>
    /// <param name="ImageBase">Address of the module's first byte in the
    /// reader's address space.</param>
    /// <param name="Mutations">Tests only: wrong re-encodings to ask the
    /// relocator for, to see the check catch them.</param>
    constructor Create(Mode: TDisasmMachineMode; const Reader: TDisasmByteReader; ImageBase: UInt64;
      Mutations: TRelocMutations = []);
    /// <summary>Relocates and checks every proven instruction of a routine and
    /// the run at every confirmed line record.</summary>
    /// <param name="Analysis">The routine's analysis.</param>
    procedure AddRoutine(const Analysis: TRoutineAnalysis);
    /// <summary>True once <c>MaxFailures</c> failures were met: the caller may
    /// stop.</summary>
    /// <returns>Whether to stop.</returns>
    function Saturated: Boolean;
    /// <summary>The counts so far.</summary>
    property Tally: TRelocTally read FTally;
    /// <summary>Stop counting after this many failures; 0 for no limit.</summary>
    property MaxFailures: Integer read FMaxFailures write FMaxFailures;
    /// <summary>How many failures to keep in words (default 20).</summary>
    property MaxFailureTexts: Integer read FMaxFailureTexts write FMaxFailureTexts;
  end;

  /// <summary>What checking one relocation everywhere found.</summary>
  TRelocCheckResult = record
    /// <summary>Copies emitted inside the range and checked.</summary>
    Copies: Integer;
    /// <summary>Addresses one step outside the range that were refused.</summary>
    OutsideRefused: Integer;
    /// <summary>Copies forced one step outside the range that failed the
    /// check, as they must.</summary>
    OutsideCaught: Integer;
    /// <summary>Everything that went wrong, in words: a copy that failed the
    /// check, an address inside the range that was refused, one outside that
    /// was not, a copy forced outside that passed.</summary>
    Problems: TArray<string>;
  end;

/// <summary>The addresses the differential emits a copy for: both ends of its
/// range, a near address and ordinary ones, each inside the range.</summary>
/// <param name="Relocation">A relocation that is <c>Ok</c>.</param>
/// <returns>The addresses.</returns>
function RelocTestAddresses(const Relocation: TRelocation): TArray<UInt64>;

/// <summary>Emits a relocation at every address of
/// <c>RelocTestAddresses</c> and checks each copy, then asks for the
/// addresses one step outside the range: they must be refused, and a copy
/// forced there must fail the check.</summary>
/// <param name="Relocation">A relocation that is <c>Ok</c>.</param>
/// <returns>The counts and the problems; no problem means the relocation is
/// right at every address tried and its range is exact.</returns>
function CheckRelocationEverywhere(const Relocation: TRelocation): TRelocCheckResult;

implementation

const
  ENDS_FLOW = [zikJumpDirect, zikJumpIndirect, zikJumpFar, zikReturn, zikHalt];
  CALLS     = [zikCallDirect, zikCallIndirect];
  REL32_MIN = Int64(Low(Integer));
  REL32_MAX = Int64(High(Integer));
  ADDRESS_SPACE_32 = UInt64($100000000);

function HexOf(const Bytes: TBytes; Start, Count: Integer): string;
begin
  Result := '';
  for var I := Start to Start + Count - 1 do
    if (I >= 0) and (I < Length(Bytes)) then
      Result := Result + IntToHex(Bytes[I], 2) + ' ';
  Result := Result.TrimRight;
end;

// The bytes in front of the opcode of a relative branch: its prefixes. The
// relative field directly follows the opcode, which is one byte, or two in
// the `0F` map.
function BranchPrefixLength(const Detail: TZydisInstructionDetail): Integer;
begin
  Result := Integer(Detail.Imm[0].Offset) - 1;
  if Detail.OpcodeMap = 1 then
    Dec(Result);
end;

function SameBytes(const A: TBytes; AStart: Integer; const B: TBytes; BStart, Count: Integer): Boolean;
begin
  if (Count < 0) or (AStart + Count > Length(A)) or (BStart + Count > Length(B)) then
    Exit(False);
  for var I := 0 to Count - 1 do
    if A[AStart + I] <> B[BStart + I] then
      Exit(False);
  Result := True;
end;

// Text of an instruction split at its last blank: what it is, and its last
// operand.
procedure SplitAtLastOperand(const Text: string; out Head, Operand: string);
begin
  var At := Text.LastIndexOf(' ');
  Head    := Text.Substring(0, At + 1);
  Operand := Text.Substring(At + 1);
end;

function IsPlainJumpRel32(const Insn: TCheckedInsn): Boolean;
begin
  Result := (Insn.Detail.Kind = zikJumpDirect) and (Insn.Detail.OpcodeMap = 0) and (Insn.Detail.Opcode = $E9) and
    (Insn.Detail.Length = 5);
end;

{ TRelocationChecker }

class function TRelocationChecker.Prepare(const Relocation: TRelocation): TRelocationChecker;
begin
  Result := Default(TRelocationChecker);
  Result.FRelocation := Relocation;
  Result.FMode := zmmLegacy32;
  if Relocation.Mode = dmmLong64 then
    Result.FMode := zmmLong64;
  if not Relocation.Ok then begin
    Result.FProblem := 'the relocation was refused: ' + Relocation.RefusalText;
    Exit;
  end;

  var Count := Length(Relocation.Source);
  var Offset := 0;
  SetLength(Result.FSource, Length(Relocation.Instructions));
  for var I := 0 to High(Relocation.Instructions) do begin
    var Claimed := Relocation.Instructions[I];
    var Insn: TCheckedInsn;
    Insn.Offset := Offset;
    if (Offset >= Count) or not ZydisDecodeDetail(Result.FMode, Relocation.SourceAddress + UInt64(Offset),
         Relocation.Source[Offset], Count - Offset, Insn.Detail, Insn.Text) then begin
      Result.FProblem := Format('the run does not decode at +%d', [Offset]);
      Exit;
    end;
    if (Claimed.SourceOffset <> Offset) or (Claimed.SourceLength <> Insn.Detail.Length) then begin
      Result.FProblem := Format('the map puts instruction %d at +%d for %d bytes; the decoder at +%d for %d',
        [I, Claimed.SourceOffset, Claimed.SourceLength, Offset, Insn.Detail.Length]);
      Exit;
    end;
    Result.FSource[I] := Insn;
    Inc(Offset, Insn.Detail.Length);
  end;
  if Offset <> Count then
    Result.FProblem := Format('the map covers %d of the run''s %d bytes', [Offset, Count]);
end;

function TRelocationChecker.IsCallAsJump(Index: Integer): Boolean;
begin
  Result := (FSource[Index].Detail.Kind in CALLS) and (FRelocation.Options.Calls = rcpAsJump);
end;

function TRelocationChecker.IsShortOnlyBranch(Index: Integer): Boolean;
begin
  var D := FSource[Index].Detail;
  Result := (D.OpcodeMap = 0) and (D.Opcode in [$E0..$E3]);
end;

// Whether control can run off the end of the run, read from the decode of the
// run alone.
function TRelocationChecker.ExpectedContinuation: Boolean;
begin
  var Last := High(FSource);
  if FSource[Last].Detail.Kind in ENDS_FLOW then
    Exit(False);
  Result := not IsCallAsJump(Last);
end;

function TRelocationChecker.ExpectedSiteJumpEnd: UInt64;
begin
  if (Length(FSource) = 1) and IsCallAsJump(0) then
    Exit(FRelocation.SourceAddress + UInt64(Length(FRelocation.Source)));
  Result := FRelocation.SourceAddress + RELOC_PATCH_LENGTH;
  if FMode <> zmmLong64 then
    Result := Result and (ADDRESS_SPACE_32 - 1);
end;

// The whole copy, decoded at the address it was emitted for.
function TRelocationChecker.DecodeCopy(const Code: TBytes; out Problem: string): Boolean;
begin
  Problem := '';
  FCopyCount := 0;
  if Length(FCopy) < Length(Code) then
    SetLength(FCopy, Length(Code));
  var Offset := 0;
  while Offset < Length(Code) do begin
    var Insn: TCheckedInsn;
    Insn.Offset := Offset;
    if not ZydisDecodeDetail(FMode, FTarget + UInt64(Offset), Code[Offset], Length(Code) - Offset,
         Insn.Detail, Insn.Text) then begin
      Problem := Format('the copy does not decode at +%d (%s)', [Offset, HexOf(Code, Offset, 8)]);
      Exit(False);
    end;
    FCopy[FCopyCount] := Insn;
    Inc(FCopyCount);
    Inc(Offset, Insn.Detail.Length);
  end;
  Result := True;
end;

// The same bytes, but for the displacement field the decoder reports for a
// RIP-relative operand.
function TRelocationChecker.SameBytesButDisplacement(const Original, Copy_: TCheckedInsn;
  const Code: TBytes): Boolean;
begin
  var O := Original.Detail;
  var C := Copy_.Detail;
  if C.Length <> O.Length then
    Exit(False);
  if not O.IsRipRelative then
    Exit(SameBytes(FRelocation.Source, Original.Offset, Code, Copy_.Offset, O.Length));
  if (C.DispOffset <> O.DispOffset) or (O.DispSize <> 32) or (C.DispSize <> 32) then
    Exit(False);
  var AfterField := O.DispOffset + 4;
  Result := SameBytes(FRelocation.Source, Original.Offset, Code, Copy_.Offset, O.DispOffset) and
    SameBytes(FRelocation.Source, Original.Offset + AfterField, Code, Copy_.Offset + AfterField,
      O.Length - AfterField);
end;

function TRelocationChecker.SameInstruction(const Original, Copy_: TCheckedInsn; const Code: TBytes;
  out Problem: string): Boolean;
begin
  Result := False;
  var O := Original.Detail;
  var C := Copy_.Detail;
  if (Copy_.Text <> Original.Text) or (C.Kind <> O.Kind) then begin
    Problem := Format('"%s" was copied as "%s"', [Original.Text, Copy_.Text]);
    Exit;
  end;
  if (C.HasBranchTarget <> O.HasBranchTarget) or (C.BranchTarget <> O.BranchTarget) then begin
    Problem := Format('"%s": branch target $%x became $%x', [Original.Text, O.BranchTarget, C.BranchTarget]);
    Exit;
  end;
  if (C.IsRipRelative <> O.IsRipRelative) or (C.MemoryTarget <> O.MemoryTarget) then begin
    Problem := Format('"%s": memory operand $%x became $%x', [Original.Text, O.MemoryTarget, C.MemoryTarget]);
    Exit;
  end;

  if O.HasBranchTarget then begin
    // A branch may change its form; its prefixes may not.
    var Prefixes := BranchPrefixLength(O);
    if (BranchPrefixLength(C) <> Prefixes) or
       not SameBytes(FRelocation.Source, Original.Offset, Code, Copy_.Offset, Prefixes) then begin
      Problem := Format('"%s": the prefixes of the branch differ', [Original.Text]);
      Exit;
    end;
    Exit(True);
  end;

  if not SameBytesButDisplacement(Original, Copy_, Code) then begin
    Problem := Format('"%s": bytes differ outside a RIP-relative displacement (%s -> %s)', [Original.Text,
      HexOf(FRelocation.Source, Original.Offset, O.Length), HexOf(Code, Copy_.Offset, C.Length)]);
    Exit;
  end;
  Result := True;
end;

// The copy of a call asked for as a jump, against the original: the same text
// with `jmp` for `call`, and the same bytes but for what makes it a jump.
function TRelocationChecker.IsCallTurnedJump(const Original, Copy_: TCheckedInsn; const Code: TBytes): Boolean;
const
  CALL_WORD = 'call ';
  JUMP_WORD = 'jmp ';
begin
  Result := False;
  var O := Original.Detail;
  var C := Copy_.Detail;
  var At := Original.Text.IndexOf(CALL_WORD);
  if (At < 0) or Original.Text.Contains('far') then
    Exit;
  var Expected := Original.Text.Substring(0, At) + JUMP_WORD + Original.Text.Substring(At + CALL_WORD.Length);
  if Copy_.Text <> Expected then
    Exit;

  if O.Kind = zikCallDirect then begin
    if (C.Kind <> zikJumpDirect) or (C.BranchTarget <> O.BranchTarget) then
      Exit;
    var Prefixes := BranchPrefixLength(O);
    Exit((BranchPrefixLength(C) = Prefixes) and
      SameBytes(FRelocation.Source, Original.Offset, Code, Copy_.Offset, Prefixes));
  end;

  if (C.Kind <> zikJumpIndirect) or (C.Length <> O.Length) or (C.IsRipRelative <> O.IsRipRelative) or
     (C.MemoryTarget <> O.MemoryTarget) or (C.ModRMOffset <> O.ModRMOffset) then
    Exit;
  // The same bytes, but for the operation in the ModRM byte and a RIP-relative
  // displacement.
  for var I := 0 to O.Length - 1 do begin
    var Was := FRelocation.Source[Original.Offset + I];
    var Now_ := Code[Copy_.Offset + I];
    if O.IsRipRelative and (I >= O.DispOffset) and (I < O.DispOffset + 4) then
      Continue;
    if I = O.ModRMOffset then begin
      if (Was xor Now_) and $C7 <> 0 then
        Exit;
      Continue;
    end;
    if Was <> Now_ then
      Exit;
  end;
  Result := True;
end;

function TRelocationChecker.CallAsJump(const Original, Copy_: TCheckedInsn; const Code: TBytes;
  out Problem: string): Boolean;
begin
  Result := IsCallTurnedJump(Original, Copy_, Code);
  if not Result then
    Problem := Format('"%s" asked for as a jump was copied as "%s"', [Original.Text, Copy_.Text]);
end;

// Copy instructions First .. First + 2: the original `loop` / `jrcxz` taken to
// the third, a short jump over the third, and a long jump to the original
// target.
function TRelocationChecker.Expansion(Index, First: Integer; const Code: TBytes; out Problem: string): Boolean;
var
  Head, Operand, FirstHead, FirstOperand, LongHead, LongOperand: string;
begin
  Result := False;
  var Original := FSource[Index];
  var O := Original.Detail;
  if First + 2 >= FCopyCount then begin
    Problem := Format('"%s" was not expanded into itself over two jumps', [Original.Text]);
    Exit;
  end;
  var Taken := FCopy[First];
  var Skip  := FCopy[First + 1];
  var Long  := FCopy[First + 2];
  var LongAddress := FTarget + UInt64(Long.Offset);
  var EndAddress  := LongAddress + Long.Detail.Length;

  // The same instruction, prefixes and all, taken to the long jump.
  SplitAtLastOperand(Original.Text, Head, Operand);
  SplitAtLastOperand(Taken.Text, FirstHead, FirstOperand);
  if (FirstHead <> Head) or (Taken.Detail.Opcode <> O.Opcode) or (Taken.Detail.OpcodeMap <> O.OpcodeMap) or
     (Taken.Detail.Length <> O.Length) or (Taken.Detail.BranchTarget <> LongAddress) or
     not SameBytes(FRelocation.Source, Original.Offset, Code, Taken.Offset, O.Length - 1) then begin
    Problem := Format('"%s" expanded: the first instruction "%s" is not the original taken to the long jump',
      [Original.Text, Taken.Text]);
    Exit;
  end;
  // Not taken: over the long jump, to whatever follows.
  if (Skip.Detail.Kind <> zikJumpDirect) or (Skip.Detail.BranchTarget <> EndAddress) then begin
    Problem := Format('"%s" expanded: the not-taken path "%s" does not go past the long jump', [Original.Text, Skip.Text]);
    Exit;
  end;
  // Taken: to the original target.
  SplitAtLastOperand(Long.Text, LongHead, LongOperand);
  if (not IsPlainJumpRel32(Long)) or (Long.Detail.BranchTarget <> O.BranchTarget) or (LongHead <> 'jmp ') or
     (LongOperand <> Operand) then begin
    Problem := Format('"%s" expanded: the taken path "%s" does not go to the original target', [Original.Text, Long.Text]);
    Exit;
  end;
  Result := True;
end;

// One instruction of the run against the copy instructions from Cursor on;
// Cursor moves past the ones that belong to it.
function TRelocationChecker.CheckInstruction(Index: Integer; var Cursor: Integer; const Code: TBytes;
  out Problem: string): Boolean;
begin
  Result := False;
  var Claimed := FRelocation.Instructions[Index];
  var Original := FSource[Index];
  if (Cursor >= FCopyCount) or (FCopy[Cursor].Offset <> Claimed.CopyOffset) then begin
    Problem := Format('the map puts the copy of "%s" at +%d, which is not where the decode of the copy has an ' +
      'instruction', [Original.Text, Claimed.CopyOffset]);
    Exit;
  end;
  FChunkStart[Index] := Cursor;

  var Used := 1;
  if IsCallAsJump(Index) then
    Result := CallAsJump(Original, FCopy[Cursor], Code, Problem)
  else if IsShortOnlyBranch(Index) then begin
    Result := Expansion(Index, Cursor, Code, Problem);
    Used := 3;
  end else
    Result := SameInstruction(Original, FCopy[Cursor], Code, Problem);
  if not Result then
    Exit;

  var Last := FCopy[Cursor + Used - 1];
  var Size := Last.Offset + Last.Detail.Length - Claimed.CopyOffset;
  if Size <> Claimed.CopyLength then begin
    Problem := Format('the map gives the copy of "%s" %d bytes; it decodes to %d', [Original.Text,
      Claimed.CopyLength, Size]);
    Exit(False);
  end;
  Inc(Cursor, Used);
end;

function TRelocationChecker.CheckContinuation(var Cursor: Integer; out Problem: string): Boolean;
begin
  Result := False;
  FContinuation := -1;
  var Expected := ExpectedContinuation;
  if FRelocation.HasContinuation <> Expected then begin
    Problem := Format('the relocation says the copy continues: %s; the run says %s',
      [BoolToStr(FRelocation.HasContinuation, True), BoolToStr(Expected, True)]);
    Exit;
  end;
  if not Expected then begin
    if Cursor <> FCopyCount then begin
      Problem := Format('the copy holds "%s" after the copy of the last instruction', [FCopy[Cursor].Text]);
      Exit;
    end;
    if FRelocation.ContinuationOffset <> Length(FRelocation.Template) then begin
      Problem := 'the relocation puts a continuation offset inside a copy that has none';
      Exit;
    end;
    Exit(True);
  end;
  if (Cursor <> FCopyCount - 1) or not IsPlainJumpRel32(FCopy[Cursor]) or
     (FCopy[Cursor].Detail.BranchTarget <> FRelocation.ContinuationAddress) or
     (FRelocation.SourceAddress + UInt64(Length(FRelocation.Source)) <> FRelocation.ContinuationAddress) then begin
    Problem := Format('the copy does not end with exactly one jmp to the first address after the run ($%x)',
      [FRelocation.SourceAddress + UInt64(Length(FRelocation.Source))]);
    if Cursor < FCopyCount then
      Problem := Problem + Format(': "%s"', [FCopy[Cursor].Text]);
    Exit;
  end;
  if FCopy[Cursor].Offset <> FRelocation.ContinuationOffset then begin
    Problem := Format('the relocation puts the continuation at +%d; it decodes at +%d',
      [FRelocation.ContinuationOffset, FCopy[Cursor].Offset]);
    Exit;
  end;
  FContinuation := Cursor;
  Inc(Cursor);
  Result := True;
end;

function TRelocationChecker.CheckNoCall(out Problem: string): Boolean;
begin
  for var I := 0 to FCopyCount - 1 do
    if FCopy[I].Detail.Kind in CALLS then begin
      Problem := Format('the copy holds a call: "%s"', [FCopy[I].Text]);
      Exit(False);
    end;
  Result := True;
end;

// The exits the relocation reports against the ones the run itself has, read
// from the independent decode of the run.
function TRelocationChecker.CheckExits(out Problem: string): Boolean;
var
  Expected: TArray<TRelocExit>;

  procedure Expect(Kind: TRelocExitKind; Index, CopyOffset: Integer; HasTarget: Boolean; Target: UInt64);
  var
    Leaving: TRelocExit;
  begin
    Leaving.Kind       := Kind;
    Leaving.InsnIndex  := Index;
    Leaving.CopyOffset := CopyOffset;
    Leaving.HasTarget  := HasTarget;
    Leaving.Target     := Target;
    Expected := Expected + [Leaving];
  end;

begin
  Expected := [];
  for var I := 0 to High(FSource) do begin
    var D := FSource[I].Detail;
    var At := FCopy[FChunkStart[I]].Offset;
    if IsCallAsJump(I) then begin
      Expect(rxkCallAsJump, I, At, D.Kind = zikCallDirect, D.BranchTarget);
      Continue;
    end;
    case D.Kind of
      zikJumpDirect:      Expect(rxkJump, I, At, True, D.BranchTarget);
      zikJumpConditional: Expect(rxkConditional, I, At, True, D.BranchTarget);
      zikJumpIndirect,
      zikJumpFar:         Expect(rxkIndirectJump, I, At, False, 0);
      zikReturn:          Expect(rxkReturn, I, At, False, 0);
      zikHalt:            Expect(rxkHalt, I, At, False, 0);
    end;
  end;
  if FContinuation >= 0 then
    Expect(rxkContinuation, -1, FCopy[FContinuation].Offset, True, FCopy[FContinuation].Detail.BranchTarget);

  if Length(FRelocation.Exits) <> Length(Expected) then begin
    Problem := Format('the relocation reports %d exit(s); the run and the copy have %d',
      [Length(FRelocation.Exits), Length(Expected)]);
    Exit(False);
  end;
  for var I := 0 to High(Expected) do begin
    var Got := FRelocation.Exits[I];
    var Want := Expected[I];
    if (Got.Kind <> Want.Kind) or (Got.InsnIndex <> Want.InsnIndex) or (Got.CopyOffset <> Want.CopyOffset) or
       (Got.HasTarget <> Want.HasTarget) or (Got.HasTarget and (Got.Target <> Want.Target)) then begin
      Problem := Format('exit %d is not what the run does (kind %d at +%d to $%x; expected kind %d at +%d to $%x)',
        [I, Ord(Got.Kind), Got.CopyOffset, Got.Target, Ord(Want.Kind), Want.CopyOffset, Want.Target]);
      Exit(False);
    end;
  end;
  Result := True;
end;

// Every boundary of the decoded copy stands for the state of the program the
// run and the copy say it does, and no other offset is a position.
function TRelocationChecker.CheckPositions(out Problem: string): Boolean;
var
  Expected: TArray<TRelocPosition>;

  procedure Expect(CopyOffset, Index: Integer; Address: UInt64; AtStart: Boolean; StackAdjust: Integer);
  var
    Position: TRelocPosition;
  begin
    Position.CopyOffset := CopyOffset;
    Position.InsnIndex := Index;
    Position.Address := Address;
    Position.AtInstructionStart := AtStart;
    Position.StackAdjust := StackAdjust;
    Expected := Expected + [Position];
  end;

begin
  Result := False;
  Expected := [];
  var PointerSize := 4;
  if FMode = zmmLong64 then
    PointerSize := 8;
  for var I := 0 to High(FSource) do begin
    var First := FChunkStart[I];
    var Own := FRelocation.SourceAddress + UInt64(FSource[I].Offset);
    var Adjust := 0;
    if IsCallAsJump(I) then
      Adjust := PointerSize;
    Expect(FCopy[First].Offset, I, Own, True, Adjust);
    if IsShortOnlyBranch(I) then begin
      // Behind the branch: not taken, the original is at its next
      // instruction; taken, at its target.
      Expect(FCopy[First + 1].Offset, I, Own + FSource[I].Detail.Length, False, 0);
      Expect(FCopy[First + 2].Offset, I, FSource[I].Detail.BranchTarget, False, 0);
    end;
  end;
  if FContinuation >= 0 then
    Expect(FCopy[FContinuation].Offset, -1, FRelocation.ContinuationAddress, False, 0);

  if Length(FRelocation.Positions) <> Length(Expected) then begin
    Problem := Format('the relocation reports %d position(s); the copy has %d boundaries that stand for the program',
      [Length(FRelocation.Positions), Length(Expected)]);
    Exit;
  end;
  for var I := 0 to High(Expected) do begin
    var Got := FRelocation.Positions[I];
    var Want := Expected[I];
    if (Got.CopyOffset <> Want.CopyOffset) or (Got.InsnIndex <> Want.InsnIndex) or (Got.Address <> Want.Address) or
       (Got.AtInstructionStart <> Want.AtInstructionStart) or (Got.StackAdjust <> Want.StackAdjust) then begin
      Problem := Format('position %d: +%d stands for $%x (stack +%d); the copy says +%d for $%x (stack +%d)',
        [I, Got.CopyOffset, Got.Address, Got.StackAdjust, Want.CopyOffset, Want.Address, Want.StackAdjust]);
      Exit;
    end;
    var Found: TRelocPosition;
    if (not FRelocation.PositionAt(Want.CopyOffset, Found)) or (Found.Address <> Want.Address) then begin
      Problem := Format('PositionAt(+%d) does not answer the position', [Want.CopyOffset]);
      Exit;
    end;
  end;

  // Every byte of an instruction's copy belongs to it, and nothing else does.
  for var I := 0 to FCopyCount - 1 do begin
    var Want := -1;
    for var K := 0 to High(FRelocation.Instructions) do
      if (FCopy[I].Offset >= FCopy[FChunkStart[K]].Offset) and
         (FCopy[I].Offset < FCopy[FChunkStart[K]].Offset + FRelocation.Instructions[K].CopyLength) then
        Want := K;
    var Last := FCopy[I].Offset + FCopy[I].Detail.Length - 1;
    if (FRelocation.InstructionAt(FCopy[I].Offset) <> Want) or (FRelocation.InstructionAt(Last) <> Want) then begin
      Problem := Format('InstructionAt says +%d belongs to %d; the copy says %d', [FCopy[I].Offset,
        FRelocation.InstructionAt(FCopy[I].Offset), Want]);
      Exit;
    end;
  end;
  if (FRelocation.InstructionAt(-1) <> -1) or (FRelocation.InstructionAt(Length(FRelocation.Template)) <> -1) then begin
    Problem := 'the map answers for an offset outside the copy';
    Exit;
  end;
  Result := True;
end;

// The address is one the copy may stand at: inside the address space and, on
// 64-bit code, reached by the patch jump at the site. The fields of the copy
// are checked by its decode.
function TRelocationChecker.CheckReach(out Problem: string): Boolean;
begin
  Result := False;
  var Last := High(UInt64);
  if FMode <> zmmLong64 then
    Last := ADDRESS_SPACE_32 - 1;
  var Size := UInt64(Length(FRelocation.Template));
  if (FTarget > Last) or (Size = 0) or (Last - FTarget < Size - 1) then begin
    Problem := Format('a copy of %d bytes at $%x does not fit in the address space', [Size, FTarget]);
    Exit;
  end;
  var SiteEnd := ExpectedSiteJumpEnd;
  if FRelocation.SiteJumpEnd <> SiteEnd then begin
    Problem := Format('the relocation puts the end of the site jump at $%x; the run at $%x',
      [FRelocation.SiteJumpEnd, SiteEnd]);
    Exit;
  end;
  if FMode <> zmmLong64 then
    Exit(True);
  var Reached: Boolean;
  if FTarget >= SiteEnd then
    Reached := FTarget - SiteEnd <= UInt64(REL32_MAX)
  else
    Reached := SiteEnd - FTarget <= UInt64(-REL32_MIN);
  if not Reached then begin
    Problem := Format('the patch jump ending at $%x does not reach $%x', [SiteEnd, FTarget]);
    Exit;
  end;
  Result := True;
end;

function TRelocationChecker.Check(TargetAddress: UInt64; const Code: TBytes; out Problem: string): Boolean;
begin
  if (FProblem = '') and not FRelocation.Range.Contains(TargetAddress) then begin
    Problem := Format('$%x is outside the range the relocation reports ($%x..$%x)', [TargetAddress,
      FRelocation.Range.Lo, FRelocation.Range.Hi]);
    Exit(False);
  end;
  Result := CheckWithoutRange(TargetAddress, Code, Problem);
end;

function TRelocationChecker.CheckWithoutRange(TargetAddress: UInt64; const Code: TBytes;
  out Problem: string): Boolean;
begin
  Problem := FProblem;
  if FProblem <> '' then
    Exit(False);
  FTarget := TargetAddress;
  if Length(Code) <> FRelocation.CopyLength then begin
    Problem := Format('the copy is %d bytes, the relocation says %d', [Length(Code), FRelocation.CopyLength]);
    Exit(False);
  end;
  if not CheckReach(Problem) then
    Exit(False);
  if not DecodeCopy(Code, Problem) then
    Exit(False);
  SetLength(FChunkStart, Length(FSource));
  var Cursor := 0;
  for var I := 0 to High(FSource) do
    if not CheckInstruction(I, Cursor, Code, Problem) then
      Exit(False);
  Result := CheckContinuation(Cursor, Problem) and CheckNoCall(Problem) and CheckExits(Problem) and
    CheckPositions(Problem);
  if Result then
    Problem := '';
end;

{ TRelocTally }

function TRelocTally.InsnRelocated: Int64;
begin
  Result := 0;
  for var How := Low(TRelocHow) to High(TRelocHow) do
    Inc(Result, InsnByHow[How]);
end;

{ free functions }

function RelocTestAddresses(const Relocation: TRelocation): TArray<UInt64>;
const
  NEAR_STEP  = $20;
  SMALL_STEP = $10000;
  HALF_32    = UInt64($80000000);
begin
  var Range := Relocation.Range;
  var A := Relocation.SourceAddress;
  Result := [Range.Lo, Range.Hi];
  var Candidates: TArray<UInt64>;
  if Range.Is64 then begin
    Candidates := [A + NEAR_STEP, A + SMALL_STEP, Range.Lo + (Range.Hi - Range.Lo) div 2];
    if A > SMALL_STEP then
      Candidates := Candidates + [A - SMALL_STEP];
  end else
    // In 32-bit code a rel32 wraps: half the address space away is the worst
    // case, and low memory is a case of its own.
    Candidates := [A + NEAR_STEP, A xor HALF_32, SMALL_STEP];
  for var Candidate in Candidates do
    if Range.Contains(Candidate) then
      Result := Result + [Candidate];
end;

// The run in words, for a failure.
function WhereOf(const Relocation: TRelocation): string;
begin
  Result := Format('$%x %s', [Relocation.SourceAddress, HexOf(Relocation.Source, 0, Length(Relocation.Source))]);
end;

// One step outside the range the copy must be refused; forced there all the
// same, it must fail the check.
procedure CheckOutside(const Relocation: TRelocation; var Checker: TRelocationChecker;
  var Found: TRelocCheckResult);
var
  Code: TBytes;
  Why, Problem: string;
begin
  var Last := High(UInt64);
  if not Relocation.Range.Is64 then
    Last := ADDRESS_SPACE_32 - 1;
  var Outside: TArray<UInt64> := [];
  if Relocation.Range.Lo > 0 then
    Outside := Outside + [Relocation.Range.Lo - 1];
  if Relocation.Range.Hi < Last then
    Outside := Outside + [Relocation.Range.Hi + 1];
  var Forced := Relocation;
  Include(Forced.Options.Mutations, rmReach);
  for var Address in Outside do begin
    if Relocation.Emit(Address, Code, Why) then begin
      Found.Problems := Found.Problems + [Format('%s -> $%x: emitted outside the range $%x..$%x',
        [WhereOf(Relocation), Address, Relocation.Range.Lo, Relocation.Range.Hi])];
      Continue;
    end;
    Inc(Found.OutsideRefused);
    if not Forced.Emit(Address, Code, Why) then
      Continue;
    if not Checker.CheckWithoutRange(Address, Code, Problem) then begin
      Inc(Found.OutsideCaught);
      Continue;
    end;
    Found.Problems := Found.Problems + [Format('%s -> $%x: the range is not exact, a copy just outside it ' +
      'passes the check', [WhereOf(Relocation), Address])];
  end;
end;

function CheckRelocationEverywhere(const Relocation: TRelocation): TRelocCheckResult;
var
  Code: TBytes;
  Why, Problem: string;
begin
  Result := Default(TRelocCheckResult);
  var Checker := TRelocationChecker.Prepare(Relocation);
  for var Address in RelocTestAddresses(Relocation) do begin
    if not Relocation.Emit(Address, Code, Why) then begin
      Result.Problems := Result.Problems + [Format('%s -> $%x: not emitted inside its own range: %s',
        [WhereOf(Relocation), Address, Why])];
      Continue;
    end;
    Inc(Result.Copies);
    if Checker.Check(Address, Code, Problem) then
      Continue;
    Result.Problems := Result.Problems + [Format('%s -> $%x (%s): %s', [WhereOf(Relocation), Address,
      HexOf(Code, 0, Length(Code)), Problem])];
  end;
  CheckOutside(Relocation, Checker, Result);
end;

{ TRelocationDifferential }

constructor TRelocationDifferential.Create(Mode: TDisasmMachineMode; const Reader: TDisasmByteReader;
  ImageBase: UInt64; Mutations: TRelocMutations);
begin
  inherited Create;
  FMode      := Mode;
  FReader    := Reader;
  FImageBase := ImageBase;
  FMutations := Mutations;
  FMaxFailureTexts := 20;
end;

function TRelocationDifferential.Saturated: Boolean;
begin
  Result := (FMaxFailures > 0) and (FTally.Failures >= FMaxFailures);
end;

procedure TRelocationDifferential.Fail(const Text: string);
begin
  Inc(FTally.Failures);
  if Length(FTally.FailureTexts) < FMaxFailureTexts then
    FTally.FailureTexts := FTally.FailureTexts + [Text];
end;

function TRelocationDifferential.ReadRoutine(const Analysis: TRoutineAnalysis): Boolean;
begin
  var Count := Length(Analysis.Flags);
  SetLength(FCode, Count);
  var Done := 0;
  while Done < Count do begin
    var Got := FReader(FImageBase + Analysis.StartRva + UInt64(Done), @FCode[Done], Count - Done);
    if Got <= 0 then
      Exit(False);
    Inc(Done, Got);
  end;
  Result := Count > 0;
end;

procedure TRelocationDifferential.NoteRefusal(const Relocation: TRelocation);
const
  EXAMPLES_PER_REASON = 5;
begin
  if Length(FTally.RefusalExamples[Relocation.Refusal]) >= EXAMPLES_PER_REASON then
    Exit;
  FTally.RefusalExamples[Relocation.Refusal] := FTally.RefusalExamples[Relocation.Refusal] +
    [Format('$%x: %s', [Relocation.SourceAddress, Relocation.RefusalText])];
end;

procedure TRelocationDifferential.CheckEveryAddress(const Relocation: TRelocation);
begin
  var Found := CheckRelocationEverywhere(Relocation);
  Inc(FTally.Copies, Found.Copies);
  Inc(FTally.OutOfRangeRefused, Found.OutsideRefused);
  Inc(FTally.OutOfRangeCaught, Found.OutsideCaught);
  for var Problem in Found.Problems do
    Fail(Problem);
end;

function TRelocationDifferential.Relocate(Address: UInt64; Offset, Count: Integer;
  Calls: TRelocCallPolicy): TRelocation;
var
  Options: TRelocOptions;
begin
  Options.Calls     := Calls;
  Options.Mutations := FMutations;
  Result := PrepareRelocation(FMode, Address, @FCode[Offset], Count, Options);
end;

procedure TRelocationDifferential.AddInstruction(const Analysis: TRoutineAnalysis; Offset: Integer);
begin
  var Rva := Analysis.StartRva + Cardinal(Offset);
  var Count := Analysis.InstructionLength(Rva);
  if (Count <= 0) or (Offset + Count > Length(FCode)) then
    Exit;
  var Address := FImageBase + Rva;
  Inc(FTally.Instructions);
  var Relocation := Relocate(Address, Offset, Count, rcpRefuse);
  if Relocation.Ok then begin
    Inc(FTally.InsnByHow[Relocation.Instructions[0].How]);
    CheckEveryAddress(Relocation);
  end else begin
    Inc(FTally.InsnRefused[Relocation.Refusal]);
    NoteRefusal(Relocation);
  end;

  // A call is refused above. Asked for as a jump it is the trampoline of a
  // retargeted call.
  if not (Analysis.KindAt(Rva) in [rikCall, rikCallIndirect]) then
    Exit;
  Relocation := Relocate(Address, Offset, Count, rcpAsJump);
  if not Relocation.Ok then begin
    Inc(FTally.CallsAsJumpRefused[Relocation.Refusal]);
    NoteRefusal(Relocation);
    Exit;
  end;
  Inc(FTally.CallsAsJump);
  CheckEveryAddress(Relocation);
end;

procedure TRelocationDifferential.AddRun(const Analysis: TRoutineAnalysis; const Line: TRoutineLine);
begin
  Inc(FTally.LineRecords);
  var Start := Integer(Line.Rva - Analysis.StartRva);
  var Count := 0;
  var Instructions := 0;
  // Points 1, 2, 3 and 6 of the jump rule, and "no call" of point 4.
  var Admitted := Analysis.Complete and (Analysis.Flags[Start] and rbfWindow = 0);
  while Count < RELOC_PATCH_LENGTH do begin
    var Rva := Line.Rva + Cardinal(Count);
    var Step := Analysis.InstructionLength(Rva);
    if (Step <= 0) or (Start + Count + Step > Length(FCode)) then begin
      Inc(FTally.RunsTooShort);
      Exit;
    end;
    if (Count > 0) and (Analysis.Flags[Start + Count] and (rbfBarrier or rbfLine) <> 0) then
      Admitted := False;
    if Analysis.KindAt(Rva) in [rikCall, rikCallIndirect] then
      Admitted := False;
    Inc(Count, Step);
    Inc(Instructions);
  end;

  Inc(FTally.Runs);
  Inc(FTally.RunInstructions, Instructions);
  if Admitted then
    Inc(FTally.AdmittedRuns);
  var Relocation := Relocate(FImageBase + Line.Rva, Start, Count, rcpRefuse);
  if not Relocation.Ok then begin
    Inc(FTally.RunsRefused[Relocation.Refusal]);
    NoteRefusal(Relocation);
    if Admitted then
      Inc(FTally.AdmittedRefused[Relocation.Refusal]);
    Exit;
  end;
  Inc(FTally.RunsRelocated);
  for var Insn in Relocation.Instructions do
    Inc(FTally.RunInsnByHow[Insn.How]);
  if Admitted then
    Inc(FTally.AdmittedRelocated);
  CheckEveryAddress(Relocation);
end;

procedure TRelocationDifferential.AddRoutine(const Analysis: TRoutineAnalysis);
begin
  if not ReadRoutine(Analysis) then
    Exit;
  for var Offset := 0 to High(Analysis.Flags) do begin
    if Saturated then
      Exit;
    if Analysis.Flags[Offset] and rbfBoundary <> 0 then
      AddInstruction(Analysis, Offset);
  end;
  for var Line in Analysis.Lines do begin
    if Saturated then
      Exit;
    if Line.Verdict = lvConfirmed then
      AddRun(Analysis, Line);
  end;
end;

end.
