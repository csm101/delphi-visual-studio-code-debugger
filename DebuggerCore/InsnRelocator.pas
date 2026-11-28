unit InsnRelocator;

// Copies a run of whole instructions to another address so that the copy does
// exactly what the original did in place (docs/PROFILER_COVERAGE_PLAN.md,
// "Relocation", increment 9). It is what a jump patch needs for the
// instructions it displaces: they run in a trampoline instead.
//
// Two steps, because the SIZE of a copy never depends on where it goes:
//
//   PrepareRelocation   decodes the run, decides for every instruction how it
//                       is copied or why it cannot be, lays the copy out, and
//                       says which addresses the copy may stand at.
//   TRelocation.Emit    produces the bytes for one of those addresses.
//
// So a caller prepares, learns the size and the range, allocates, and emits.
//
// How an instruction is copied:
//
//   * unchanged, when nothing in it depends on where it stands;
//   * with a new 32-bit displacement to the same absolute address, for a
//     RIP-relative operand (64-bit code);
//   * `jmp rel32` and `jcc rel32` with a new rel32 to the same target;
//   * `jmp rel8` and `jcc rel8` ALWAYS in their rel32 form, whether or not the
//     short form would still reach -- a copy whose size depended on its address
//     could not be allocated before it was laid out;
//   * `loop`, `loope`, `loopne`, `jrcxz` / `jecxz`, which have no long form, as
//     the same instruction over two jumps:
//
//         <same instruction> +2      taken: to the long jump
//         jmp short +5               not taken: over it
//         jmp rel32 <target>
//
//     No register and no flag is touched that the original did not touch.
//   * a call is REFUSED unless the caller asks for it as a jump
//     (`rcpAsJump`): the plan never displaces a call, it retargets the call in
//     place and lets a trampoline JUMP on to the callee, so that the return
//     address stays the one the compiler emitted. The jump to the same
//     destination is what this unit builds for that trampoline, and then the
//     call must be the whole run. A copy that calls is never produced: its
//     return address would lie in the trampoline, where the x64 unwinder finds
//     no function.
//
// When control can run off the end of the run, the copy ends with a
// `jmp rel32` to the first address after it (the continuation), so that a copy
// is complete code: a caller puts whatever it wants IN FRONT of it (a payload)
// and nothing behind it.
//
// Absolute operands are left as they are. Everything else that cannot be
// copied exactly is refused with a reason (`TRelocRefusal`).
//
// The run is assumed to be DISPLACED: its original bytes are about to be
// overwritten. So a branch from the copy to an address strictly inside the run
// is refused, and so is an operand that names an address inside the run. A
// branch to the run's first byte is kept: that is the patch, and entering it
// again is entering the line again.
//
// No assembler is involved: bytes are copied and one field is rewritten at the
// offset the decoder reports. The unit allocates no memory in a target and
// patches nothing; it depends on ZydisApi and on the machine-mode type of
// Disassembler, on nothing else of the engine. It does not load Zydis: the
// caller does (ZydisTryLoad), and without the decoder every run is refused with
// `rrDecoderUnavailable`.
//
// InsnRelocatorCheck.pas holds the independent check of a copy, with the
// decoder as its only oracle.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils,
  Disassembler, ZydisApi;

const
  /// <summary>Length of the <c>jmp rel32</c> or <c>call rel32</c> a patch
  /// writes at a site to reach a trampoline.</summary>
  RELOC_PATCH_LENGTH = 5;

type
  /// <summary>Why a run cannot be relocated, or why a copy cannot be emitted
  /// for an address.</summary>
  TRelocRefusal = (
    /// <summary>Not refused.</summary>
    rrNone,
    /// <summary>Zydis is not loaded: nothing can be decoded.</summary>
    rrDecoderUnavailable,
    /// <summary>The run has no bytes.</summary>
    rrEmptyRun,
    /// <summary>The bytes at some offset are not a whole instruction: they do
    /// not decode, or the instruction is cut by the end of the run.</summary>
    rrNotWholeInstructions,
    /// <summary>A call, and calls were not asked for. A call pushes the address
    /// that follows it; a copy would push an address of the trampoline.</summary>
    rrCall,
    /// <summary>A call asked for as a jump that cannot be one: it is not the
    /// whole run, it is a far call, or its operand is read through the stack
    /// pointer, which the call retargeted in place has already moved.</summary>
    rrCallNotConvertible,
    /// <summary><c>int3</c>, <c>int n</c>, <c>into</c>, <c>int1</c>: it raises
    /// an exception that names its own address, on every execution.</summary>
    rrTrap,
    /// <summary>A relative branch to an address strictly inside the run, whose
    /// bytes the patch overwrites.</summary>
    rrBranchIntoRun,
    /// <summary>An operand names an address inside the run: a RIP-relative or
    /// absolute memory operand anywhere in it, or an address-sized immediate
    /// strictly inside it. The original would read, or later jump to, bytes the
    /// patch overwrites.</summary>
    rrReferenceIntoRun,
    /// <summary>A relative branch or a call with an operand-size prefix: the
    /// target is truncated to 16 bits in 32-bit code, and in 64-bit code the
    /// two processor vendors disagree on what the prefix does.</summary>
    rrBranchOperandSize,
    /// <summary>An address-size prefix on a RIP-relative operand (the address
    /// is then formed in 32 bits, which the decoder's target does not model) or
    /// on a relative branch.</summary>
    rrAddressSizeOverride,
    /// <summary>An instruction with an operand relative to its own address
    /// that this unit has no re-encoding for (<c>xbegin</c>, a relative branch
    /// of a shape it does not know).</summary>
    rrUnsupportedRelative,
    /// <summary>The address asked for is outside the range the copy can stand
    /// in, or no address reaches every target of the run.</summary>
    rrOutOfReach
  );

  /// <summary>How one instruction of the run was copied.</summary>
  TRelocHow = (
    /// <summary>Byte for byte.</summary>
    rhVerbatim,
    /// <summary>Byte for byte, with the 32-bit displacement of its RIP-relative
    /// operand rewritten.</summary>
    rhRipRelative,
    /// <summary><c>jmp rel32</c> or <c>jcc rel32</c> with a new rel32.</summary>
    rhBranchRel32,
    /// <summary><c>jmp rel8</c> as <c>jmp rel32</c>.</summary>
    rhJumpWidened,
    /// <summary><c>jcc rel8</c> as <c>jcc rel32</c>.</summary>
    rhJccWidened,
    /// <summary><c>loop</c>, <c>loope</c>, <c>loopne</c>, <c>jrcxz</c> /
    /// <c>jecxz</c> as the same instruction over two jumps.</summary>
    rhBranchExpanded,
    /// <summary>A call as a jump to the same destination.</summary>
    rhCallAsJump
  );

  /// <summary>What to do with a call in the run.</summary>
  TRelocCallPolicy = (
    /// <summary>Refuse the run (<c>rrCall</c>). The default: a jump patch never
    /// displaces a call.</summary>
    rcpRefuse,
    /// <summary>Copy the call as a jump to the same destination. For the
    /// trampoline of a call retargeted in place: the call instruction stays at
    /// its address and pushes the original return address, the trampoline
    /// jumps on. The call must then be the whole run.</summary>
    rcpAsJump
  );

  /// <summary>Deliberately wrong re-encodings, one per rule. A test names one
  /// to show that the check of a copy catches it; production code names none.</summary>
  TRelocMutation = (
    /// <summary>An unchanged instruction is copied with its last byte altered.</summary>
    rmVerbatimCopy,
    /// <summary>A RIP-relative displacement is computed from the start of the
    /// instruction instead of its end.</summary>
    rmRipDisplacement,
    /// <summary>The rel32 of a <c>jmp rel32</c> / <c>jcc rel32</c> is computed
    /// from the start of the instruction.</summary>
    rmBranchRel32,
    /// <summary>The rel32 of a widened <c>jmp</c> is computed for the length of
    /// the short form.</summary>
    rmWidenedJump,
    /// <summary>A widened <c>jcc</c> gets the opposite condition.</summary>
    rmWidenedJcc,
    /// <summary>The first branch of an expanded <c>loop</c> / <c>jrcxz</c>
    /// lands on the skip instead of on the long jump.</summary>
    rmExpansion,
    /// <summary>A call asked for as a jump stays a call (direct) or becomes a
    /// far jump (indirect).</summary>
    rmCallAsJump,
    /// <summary>The continuation jumps to the last byte of the run instead of
    /// the first byte after it.</summary>
    rmContinuation,
    /// <summary><c>Emit</c> accepts an address outside the range and truncates
    /// the field.</summary>
    rmReach
  );
  TRelocMutations = set of TRelocMutation;

  /// <summary>What a relocation is asked for.</summary>
  TRelocOptions = record
    /// <summary>What to do with a call.</summary>
    Calls: TRelocCallPolicy;
    /// <summary>Tests only. Empty in production.</summary>
    Mutations: TRelocMutations;
  end;

  /// <summary>A set of addresses a piece of code may be placed at: one
  /// interval, both ends included. It is what a caller narrows while it lays a
  /// trampoline out, and then picks an address from.</summary>
  TRelocAddressRange = record
    /// <summary>Lowest address.</summary>
    Lo: UInt64;
    /// <summary>Highest address. Lower than <c>Lo</c> when the range is empty.</summary>
    Hi: UInt64;
    /// <summary>True for 64-bit code, where a rel32 reaches 2 GB either way.
    /// In 32-bit code a rel32 wraps at 4 GB and reaches everything, so the two
    /// <c>Require...</c> reach methods change nothing there.</summary>
    Is64: Boolean;
    /// <summary>Every address of the mode's address space.</summary>
    /// <param name="Mode">Machine mode of the code.</param>
    /// <returns>The whole range.</returns>
    class function Everything(Mode: TDisasmMachineMode): TRelocAddressRange; static;
    /// <summary>Whether no address is left.</summary>
    /// <returns>True for an empty range.</returns>
    function IsEmpty: Boolean;
    /// <summary>Whether an address is in the range.</summary>
    /// <param name="Address">The address.</param>
    /// <returns>True when it is.</returns>
    function Contains(Address: UInt64): Boolean;
    /// <summary>Keeps the bases from which a rel32 field reaches a target: the
    /// field belongs to an instruction that ends <c>NextOffset</c> bytes after
    /// the base.</summary>
    /// <param name="NextOffset">Offset, from the base, of the first byte after
    /// the instruction that holds the field. Negative for code in front of the
    /// base (a payload in front of a copy).</param>
    /// <param name="Target">Absolute address the field must reach.</param>
    procedure RequireReach(NextOffset: Int64; Target: UInt64);
    /// <summary>Keeps the bases that a rel32 field standing somewhere else
    /// reaches: the jump written into the patch site.</summary>
    /// <param name="NextAddress">Absolute address of the first byte after the
    /// instruction that holds the field.</param>
    /// <param name="EntryOffset">Offset, from the base, of the address the
    /// field must reach.</param>
    procedure RequireReachedFrom(NextAddress: UInt64; EntryOffset: Int64);
    /// <summary>Keeps the addresses that are also in another range.</summary>
    /// <param name="Other">The other range.</param>
    procedure Intersect(const Other: TRelocAddressRange);
    /// <summary>Keeps the bases at which a piece of code of a given size ends
    /// inside the address space.</summary>
    /// <param name="Size">Size of the code in bytes.</param>
    procedure RequireRoom(Size: Integer);
    /// <summary>The same range for a base that lies <c>Delta</c> bytes after
    /// this one: every address moved by <c>Delta</c>, cut at the ends of the
    /// address space. For a payload of N bytes in front of a copy the range of
    /// the trampoline's start is <c>Shifted(-N)</c> of the copy's.</summary>
    /// <param name="Delta">Distance; negative for a base in front.</param>
    /// <returns>The moved range.</returns>
    function Shifted(Delta: Int64): TRelocAddressRange;
  end;

  /// <summary>One instruction of the run and its copy.</summary>
  TRelocatedInsn = record
    /// <summary>Offset of the instruction in the run.</summary>
    SourceOffset: Integer;
    /// <summary>Its length.</summary>
    SourceLength: Integer;
    /// <summary>Offset of its copy in the relocated code.</summary>
    CopyOffset: Integer;
    /// <summary>Length of its copy: more than <c>SourceLength</c> for a
    /// widened or expanded branch.</summary>
    CopyLength: Integer;
    /// <summary>How it was copied.</summary>
    How: TRelocHow;
    /// <summary>What the ORIGINAL does to control flow.</summary>
    Kind: TZydisInstructionKind;
  end;

  /// <summary>One 32-bit field of the copy that depends on where the copy
  /// stands.</summary>
  TRelocFixup = record
    /// <summary>Offset of the field in the copy.</summary>
    FieldOffset: Integer;
    /// <summary>Offset in the copy of the first byte after the instruction
    /// that holds the field: what the field is relative to.</summary>
    NextOffset: Integer;
    /// <summary>Absolute address the field designates.</summary>
    Target: UInt64;
    /// <summary>Index into <c>TRelocation.Instructions</c>; -1 for the
    /// continuation.</summary>
    InsnIndex: Integer;
  end;

  /// <summary>How control leaves the copy.</summary>
  TRelocExitKind = (
    /// <summary>The continuation the relocator appended: a <c>jmp rel32</c> to
    /// <c>Target</c>, the first address after the run.</summary>
    rxkContinuation,
    /// <summary>A direct unconditional jump.</summary>
    rxkJump,
    /// <summary>The taken side of a conditional jump, a <c>loop</c> or a
    /// <c>jrcxz</c>.</summary>
    rxkConditional,
    /// <summary>A jump through a register or memory, or a far jump.</summary>
    rxkIndirectJump,
    /// <summary><c>ret</c>, <c>retf</c>, <c>iret</c>.</summary>
    rxkReturn,
    /// <summary><c>hlt</c> or <c>ud2</c>: execution does not continue.</summary>
    rxkHalt,
    /// <summary>A call copied as a jump: to <c>Target</c> when the call was
    /// direct, through its operand otherwise.</summary>
    rxkCallAsJump
  );

  /// <summary>One way out of the copy.</summary>
  TRelocExit = record
    /// <summary>What kind of transfer.</summary>
    Kind: TRelocExitKind;
    /// <summary>Index into <c>TRelocation.Instructions</c>; -1 for the
    /// continuation.</summary>
    InsnIndex: Integer;
    /// <summary>Offset in the copy of the instruction that transfers
    /// control.</summary>
    CopyOffset: Integer;
    /// <summary><c>Target</c> is valid.</summary>
    HasTarget: Boolean;
    /// <summary>Absolute address control goes to.</summary>
    Target: UInt64;
  end;

  /// <summary>One instruction boundary of the copy and the state of the
  /// program it stands for.</summary>
  TRelocPosition = record
    /// <summary>Offset in the copy.</summary>
    CopyOffset: Integer;
    /// <summary>Index into <c>TRelocation.Instructions</c>; -1 for the
    /// continuation.</summary>
    InsnIndex: Integer;
    /// <summary>Address of the program equivalent to this place: a thread
    /// standing here, moved there (with <c>StackAdjust</c> added to its stack
    /// pointer), continues exactly as it would have.</summary>
    Address: UInt64;
    /// <summary>True when this is the first byte of an instruction's copy, so
    /// that <c>Address</c> is that instruction's own address. False inside an
    /// expanded branch, where the branch itself has already run and
    /// <c>Address</c> is where it went, and at the continuation.</summary>
    AtInstructionStart: Boolean;
    /// <summary>Bytes to add to the thread's stack pointer when it is moved to
    /// <c>Address</c>. Nonzero only for a call copied as a jump: the call
    /// retargeted in place has already pushed its return address, which the
    /// original call at <c>Address</c> pushes again.</summary>
    StackAdjust: Integer;
  end;

  /// <summary>A run of instructions laid out for another address.</summary>
  TRelocation = record
    /// <summary>Machine mode of the code.</summary>
    Mode: TDisasmMachineMode;
    /// <summary>Address the run was compiled at.</summary>
    SourceAddress: UInt64;
    /// <summary>The run's own bytes.</summary>
    Source: TBytes;
    /// <summary>What was asked for.</summary>
    Options: TRelocOptions;
    /// <summary>Why the run cannot be relocated; <c>rrNone</c> when it can.</summary>
    Refusal: TRelocRefusal;
    /// <summary>The refusal in words, with the instruction it is about.</summary>
    RefusalText: string;
    /// <summary>Offset in the run of the instruction that was refused; -1 when
    /// none was.</summary>
    RefusedAtOffset: Integer;
    /// <summary>Length of the copy, continuation included. The same at every
    /// address.</summary>
    CopyLength: Integer;
    /// <summary>The copy with every address-dependent field still zero.</summary>
    Template: TBytes;
    /// <summary>The instructions, in order.</summary>
    Instructions: TArray<TRelocatedInsn>;
    /// <summary>The fields <c>Emit</c> fills in.</summary>
    Fixups: TArray<TRelocFixup>;
    /// <summary>Every way out of the copy, in the order of the copy; the
    /// continuation, when there is one, last.</summary>
    Exits: TArray<TRelocExit>;
    /// <summary>Every instruction boundary of the copy, ascending, the
    /// continuation included.</summary>
    Positions: TArray<TRelocPosition>;
    /// <summary>True when control can run off the end of the run: the copy
    /// then ends with the continuation, a <c>jmp rel32</c> to
    /// <c>ContinuationAddress</c> at <c>ContinuationOffset</c>.</summary>
    HasContinuation: Boolean;
    /// <summary>Offset of the continuation in the copy; equal to
    /// <c>CopyLength</c> when there is none.</summary>
    ContinuationOffset: Integer;
    /// <summary>The addresses the copy's first byte may stand at. On 64-bit
    /// code: within rel32 reach of every target of the run and of the
    /// continuation, and reached by a rel32 field that ends at
    /// <c>SiteJumpEnd</c> (the patch jump at the site). It says nothing about
    /// whatever the caller puts in front of the copy; narrow a copy of it for
    /// that (<c>RequireReach</c> with a negative offset,
    /// <c>RequireReachedFrom</c> with a negative entry offset).</summary>
    Range: TRelocAddressRange;
    /// <summary>Whether the run can be relocated.</summary>
    /// <returns>True when <c>Refusal</c> is <c>rrNone</c>.</returns>
    function Ok: Boolean;
    /// <summary>First address after the run: where the continuation goes.</summary>
    /// <returns>The address.</returns>
    function ContinuationAddress: UInt64;
    /// <summary>End of the rel32 instruction at the site that leads to the
    /// trampoline: the run's address plus <c>RELOC_PATCH_LENGTH</c> for a
    /// displaced run, the end of the call for a call copied as a jump (the
    /// call retargeted in place ends where it always ended).</summary>
    /// <returns>The address.</returns>
    function SiteJumpEnd: UInt64;
    /// <summary>Produces the copy for one address.</summary>
    /// <param name="TargetAddress">Address of the copy's first byte.</param>
    /// <param name="Code">Receives <c>CopyLength</c> bytes; empty on refusal.</param>
    /// <param name="Why">Receives the reason when the result is False.</param>
    /// <returns>False when the run was refused, or when the address is outside
    /// <c>Range</c>.</returns>
    function Emit(TargetAddress: UInt64; out Code: TBytes; out Why: string): Boolean;
    /// <summary>Index of the instruction whose copy holds an offset.</summary>
    /// <param name="CopyOffset">Any offset in the copy.</param>
    /// <returns>Index into <c>Instructions</c>; -1 for the continuation and
    /// outside the copy.</returns>
    function InstructionAt(CopyOffset: Integer): Integer;
    /// <summary>The state of the program equivalent to an instruction boundary
    /// of the copy: where a fault in the copy is sent back to, and what a stop
    /// inside it is shown as.</summary>
    /// <param name="CopyOffset">Offset in the copy.</param>
    /// <param name="Position">Receives the position.</param>
    /// <returns>False when the offset is not an instruction boundary of the
    /// copy.</returns>
    function PositionAt(CopyOffset: Integer; out Position: TRelocPosition): Boolean;
  end;

/// <summary>Lays a run of whole instructions out for another address.</summary>
/// <param name="Mode">Machine mode of the code.</param>
/// <param name="SourceAddress">Address the run stands at.</param>
/// <param name="Bytes">The run's bytes.</param>
/// <param name="Count">Number of bytes: whole instructions exactly.</param>
/// <param name="Options">Call policy.</param>
/// <returns>The relocation; <c>Ok</c> says whether the run can be relocated.</returns>
/// <exception cref="EArgumentOutOfRangeException">32-bit code at an address
/// that is not below 4 GB, or a run that crosses the end of the address
/// space.</exception>
function PrepareRelocation(Mode: TDisasmMachineMode; SourceAddress: UInt64; Bytes: PByte;
  Count: Integer; const Options: TRelocOptions): TRelocation; overload;

/// <summary>Lays a run of whole instructions out for another address, with the
/// default options: a call is refused.</summary>
/// <param name="Mode">Machine mode of the code.</param>
/// <param name="SourceAddress">Address the run stands at.</param>
/// <param name="Bytes">The run's bytes: whole instructions exactly.</param>
/// <returns>The relocation; <c>Ok</c> says whether the run can be relocated.</returns>
function PrepareRelocation(Mode: TDisasmMachineMode; SourceAddress: UInt64;
  const Bytes: TBytes): TRelocation; overload;

/// <summary>Lays a run out and produces its copy for one address in one call.</summary>
/// <param name="Mode">Machine mode of the code.</param>
/// <param name="SourceAddress">Address the run stands at.</param>
/// <param name="Bytes">The run's bytes: whole instructions exactly.</param>
/// <param name="TargetAddress">Address of the copy's first byte.</param>
/// <param name="Options">Call policy.</param>
/// <param name="Relocation">Receives the relocation; on refusal its
/// <c>Refusal</c> and <c>RefusalText</c> say why.</param>
/// <param name="Code">Receives the copy; empty on refusal.</param>
/// <returns>False when the run cannot be relocated to that address.</returns>
function RelocateInstructions(Mode: TDisasmMachineMode; SourceAddress: UInt64; const Bytes: TBytes;
  TargetAddress: UInt64; const Options: TRelocOptions; out Relocation: TRelocation;
  out Code: TBytes): Boolean;

/// <summary>Display text of a refusal.</summary>
/// <param name="Refusal">The refusal.</param>
/// <returns>One line of English.</returns>
function RelocRefusalText(Refusal: TRelocRefusal): string;

/// <summary>Display text of a re-encoding.</summary>
/// <param name="How">The re-encoding.</param>
/// <returns>A few words of English.</returns>
function RelocHowText(How: TRelocHow): string;

implementation

const
  REL32_MIN = Int64(Low(Integer));
  REL32_MAX = Int64(High(Integer));
  ADDRESS_SPACE_32 = UInt64($100000000);

  OPCODE_ESCAPE     = $0F;
  OPCODE_JMP_REL32  = $E9;
  OPCODE_JMP_REL8   = $EB;
  OPCODE_CALL_REL32 = $E8;
  OPCODE_GROUP5     = $FF;
  OPCODE_JCC_REL32  = $80;   // second byte, plus the condition
  PREFIX_OPERAND_SIZE = $66;
  PREFIX_ADDRESS_SIZE = $67;
  MODRM_REG_MASK    = $38;
  MODRM_REG_CALL    = 2;          // FF /2
  MODRM_REG_JMP     = 4 shl 3;    // FF /4
  MODRM_REG_JMP_FAR = 5 shl 3;    // FF /5
  REG_STACK_POINTER = 4;
  EXPANSION_TAKEN   = 2;   // over `jmp short`
  EXPANSION_SKIP    = 5;   // over `jmp rel32`
  // Enough for any run: the instruction that grows most is a two-byte
  // rel8-only branch, which becomes nine bytes; the continuation adds five.
  MAX_GROWTH_FACTOR = 5;
  CONTINUATION_ROOM = RELOC_PATCH_LENGTH;

{ ------------------------------------------------------- address arithmetic -- }

// Addresses wrap by definition; the engine is compiled with overflow and range
// checks on.
{$IFOPT Q+}{$DEFINE RELOC_RESTORE_Q}{$Q-}{$ENDIF}
{$IFOPT R+}{$DEFINE RELOC_RESTORE_R}{$R-}{$ENDIF}
function WrapDistance(Target, From: UInt64): Int64;
begin
  Result := Int64(Target - From);
end;

function WrapAdd(Address: UInt64; Offset: Int64): UInt64;
begin
  Result := Address + UInt64(Offset);
end;
{$IFDEF RELOC_RESTORE_Q}{$Q+}{$UNDEF RELOC_RESTORE_Q}{$ENDIF}
{$IFDEF RELOC_RESTORE_R}{$R+}{$UNDEF RELOC_RESTORE_R}{$ENDIF}

// Value + Delta without wrapping. Returns -1 when the sum is below zero, 1 when
// it is above the largest address, 0 when Sum holds it.
function OffsetAddress(Value: UInt64; Delta: Int64; out Sum: UInt64): Integer;
begin
  Sum := 0;
  if Delta >= 0 then begin
    if UInt64(Delta) > High(UInt64) - Value then
      Exit(1);
    Sum := Value + UInt64(Delta);
    Exit(0);
  end;
  var Magnitude := UInt64(-(Delta + 1)) + 1;
  if Magnitude > Value then
    Exit(-1);
  Sum := Value - Magnitude;
  Result := 0;
end;

function LastAddress(Is64: Boolean): UInt64;
begin
  if Is64 then
    Exit(High(UInt64));
  Result := ADDRESS_SPACE_32 - 1;
end;

{ TRelocAddressRange }

class function TRelocAddressRange.Everything(Mode: TDisasmMachineMode): TRelocAddressRange;
begin
  Result.Is64 := Mode = dmmLong64;
  Result.Lo   := 0;
  Result.Hi   := LastAddress(Result.Is64);
end;

function TRelocAddressRange.IsEmpty: Boolean;
begin
  Result := Lo > Hi;
end;

function TRelocAddressRange.Contains(Address: UInt64): Boolean;
begin
  Result := (Address >= Lo) and (Address <= Hi);
end;

procedure TRelocAddressRange.Intersect(const Other: TRelocAddressRange);
begin
  if Other.Lo > Lo then
    Lo := Other.Lo;
  if Other.Hi < Hi then
    Hi := Other.Hi;
end;

// Keeps the addresses in [Center + LoDelta, Center + HiDelta].
procedure NarrowAround(var Range: TRelocAddressRange; Center: UInt64; LoDelta, HiDelta: Int64);
var
  NewLo, NewHi: UInt64;
begin
  var LoState := OffsetAddress(Center, LoDelta, NewLo);
  var HiState := OffsetAddress(Center, HiDelta, NewHi);
  if (LoState > 0) or (HiState < 0) then begin
    // Nothing of the interval is an address.
    Range.Lo := 1;
    Range.Hi := 0;
    Exit;
  end;
  if LoState < 0 then
    NewLo := 0;
  if HiState > 0 then
    NewHi := High(UInt64);
  if NewLo > Range.Lo then
    Range.Lo := NewLo;
  if NewHi < Range.Hi then
    Range.Hi := NewHi;
end;

procedure TRelocAddressRange.RequireReach(NextOffset: Int64; Target: UInt64);
begin
  if not Is64 then
    Exit;
  // Base + NextOffset + rel32 = Target.
  NarrowAround(Self, Target, -NextOffset - REL32_MAX, -NextOffset - REL32_MIN);
end;

procedure TRelocAddressRange.RequireReachedFrom(NextAddress: UInt64; EntryOffset: Int64);
begin
  if not Is64 then
    Exit;
  // NextAddress + rel32 = Base + EntryOffset.
  NarrowAround(Self, NextAddress, REL32_MIN - EntryOffset, REL32_MAX - EntryOffset);
end;

procedure TRelocAddressRange.RequireRoom(Size: Integer);
begin
  if Size <= 0 then
    Exit;
  var Limit := LastAddress(Is64) - UInt64(Size) + 1;
  if Limit < Hi then
    Hi := Limit;
end;

function TRelocAddressRange.Shifted(Delta: Int64): TRelocAddressRange;
var
  NewLo, NewHi: UInt64;
begin
  Result := Self;
  if IsEmpty then
    Exit;
  var Last := LastAddress(Is64);
  var LoState := OffsetAddress(Lo, Delta, NewLo);
  var HiState := OffsetAddress(Hi, Delta, NewHi);
  if (LoState > 0) or (HiState < 0) or ((LoState = 0) and (NewLo > Last)) then begin
    Result.Lo := 1;
    Result.Hi := 0;
    Exit;
  end;
  if LoState < 0 then
    NewLo := 0;
  if (HiState > 0) or (NewHi > Last) then
    NewHi := Last;
  Result.Lo := NewLo;
  Result.Hi := NewHi;
end;

{ ------------------------------------------------------------------- texts -- }

function RelocRefusalText(Refusal: TRelocRefusal): string;
const
  TEXTS: array[TRelocRefusal] of string = (
    'not refused',
    'the decoder (Zydis) is not available',
    'the run is empty',
    'the bytes are not whole instructions',
    'a call pushes its own address; calls are retargeted in place, never displaced',
    'this call cannot be copied as a jump',
    'an instruction that raises an exception naming its own address',
    'a relative branch into the displaced run',
    'an operand names an address inside the displaced run',
    'a relative branch or call with an operand-size prefix',
    'an address-size prefix on an operand or branch relative to the instruction',
    'an operand relative to the instruction, with no re-encoding',
    'out of rel32 reach'
  );
begin
  Result := TEXTS[Refusal];
end;

function RelocHowText(How: TRelocHow): string;
const
  TEXTS: array[TRelocHow] of string = (
    'copied unchanged',
    'RIP-relative displacement rewritten',
    'rel32 branch re-encoded',
    'jmp rel8 widened to rel32',
    'jcc rel8 widened to rel32',
    'loop / jrcxz expanded',
    'call copied as a jump'
  );
begin
  Result := TEXTS[How];
end;

{ ---------------------------------------------------------------- builder -- }

// True when one of the legacy prefixes in front of an instruction is Prefix.
// They are the leading bytes, ahead of REX, VEX and the opcode.
function HasLegacyPrefix(Code: PByte; Length: Integer; Prefix: Byte): Boolean;
begin
  for var I := 0 to Length - 1 do begin
    if not (Code[I] in [$26, $2E, $36, $3E, $64, $65, $66, $67, $F0, $F2, $F3]) then
      Exit(False);
    if Code[I] = Prefix then
      Exit(True);
  end;
  Result := False;
end;

function HexOf(Code: PByte; Length: Integer): string;
begin
  Result := '';
  for var I := 0 to Length - 1 do
    Result := Result + IntToHex(Code[I], 2) + ' ';
  Result := Result.TrimRight;
end;

type
  // The state of one PrepareRelocation: the relocation being built and the
  // instruction at hand.
  TRelocBuilder = record
    R:      TRelocation;
    Is64:   Boolean;
    RunEnd: UInt64;
    Count:  Integer;
    Used:   Integer;                    // bytes of the template in use
    Ofs:    Integer;                    // offset in the run of the instruction at hand
    Code:   PByte;                      // its bytes
    Detail: TZydisInstructionDetail;    // what the decoder says about it
    CopyAt: Integer;                    // where its copy starts
    procedure Refuse(Why: TRelocRefusal; const Extra: string);
    procedure Put(Value: Byte);
    procedure PutSource(Start, Length_: Integer);
    procedure PutField(Target: UInt64; NextOffset, InsnIndex: Integer);
    procedure AddPosition(CopyOffset, InsnIndex: Integer; Address: UInt64; AtStart: Boolean;
      StackAdjust: Integer);
    procedure AddExit(Kind: TRelocExitKind; InsnIndex, CopyOffset: Integer; HasTarget: Boolean;
      Target: UInt64);
    procedure Done(How: TRelocHow);
    function  InsnIndex: Integer;
    function  InRun(Address: UInt64): Boolean;
    function  StrictlyInRun(Address: UInt64): Boolean;
    function  AsAddress(Value: UInt64): UInt64;
    procedure NoteExitOfCopiedInsn;
    function  NamesTheRun: Boolean;
    procedure CopyVerbatim;
    function  CopyRipRelative: Boolean;
    procedure RelocateRipRelative;
    function  BranchPrefixLength(OpcodeLength, ImmBits: Integer): Integer;
    procedure RelocateRel32(OpcodeLength: Integer; ExitKind: TRelocExitKind);
    procedure WidenJump;
    procedure WidenJcc;
    procedure ExpandShortOnlyBranch;
    procedure RelocateBranch;
    function  OperandUsesStackPointer: Boolean;
    procedure CallAsDirectJump;
    procedure CallAsIndirectJump;
    procedure RelocateCall;
    procedure RelocateOne;
    procedure AppendContinuation;
    procedure ComputeRange;
    procedure DropEverything;
    procedure Run(Bytes: PByte);
  end;

procedure TRelocBuilder.Refuse(Why: TRelocRefusal; const Extra: string);
begin
  if R.Refusal <> rrNone then
    Exit;
  R.Refusal := Why;
  R.RefusedAtOffset := Ofs;
  R.RefusalText := RelocRefusalText(Why);
  if Extra <> '' then
    R.RefusalText := R.RefusalText + ': ' + Extra;
  if (Why <> rrNotWholeInstructions) and (Ofs >= 0) and (Detail.Length > 0) then
    R.RefusalText := R.RefusalText + Format(' (%s at +%d)', [HexOf(Code, Detail.Length), Ofs])
  else if Ofs >= 0 then
    R.RefusalText := R.RefusalText + Format(' (at +%d)', [Ofs]);
end;

procedure TRelocBuilder.Put(Value: Byte);
begin
  R.Template[Used] := Value;
  Inc(Used);
end;

procedure TRelocBuilder.PutSource(Start, Length_: Integer);
begin
  if Length_ <= 0 then
    Exit;
  Move(Code[Start], R.Template[Used], Length_);
  Inc(Used, Length_);
end;

// A 32-bit field at the end of the bytes put so far, zero until Emit.
procedure TRelocBuilder.PutField(Target: UInt64; NextOffset, InsnIndex: Integer);
var
  Fixup: TRelocFixup;
begin
  Fixup.FieldOffset := Used;
  Fixup.NextOffset  := NextOffset;
  Fixup.Target      := Target;
  Fixup.InsnIndex   := InsnIndex;
  R.Fixups := R.Fixups + [Fixup];
  for var I := 1 to 4 do
    Put(0);
end;

procedure TRelocBuilder.AddPosition(CopyOffset, InsnIndex: Integer; Address: UInt64; AtStart: Boolean;
  StackAdjust: Integer);
var
  Position: TRelocPosition;
begin
  Position.CopyOffset := CopyOffset;
  Position.InsnIndex  := InsnIndex;
  Position.Address    := Address;
  Position.AtInstructionStart := AtStart;
  Position.StackAdjust := StackAdjust;
  R.Positions := R.Positions + [Position];
end;

procedure TRelocBuilder.AddExit(Kind: TRelocExitKind; InsnIndex, CopyOffset: Integer; HasTarget: Boolean;
  Target: UInt64);
var
  Leaving: TRelocExit;
begin
  Leaving.Kind       := Kind;
  Leaving.InsnIndex  := InsnIndex;
  Leaving.CopyOffset := CopyOffset;
  Leaving.HasTarget  := HasTarget;
  Leaving.Target     := Target;
  R.Exits := R.Exits + [Leaving];
end;

// Closes the instruction at hand: its copy is the template from CopyAt on.
procedure TRelocBuilder.Done(How: TRelocHow);
var
  Insn: TRelocatedInsn;
begin
  Insn.SourceOffset := Ofs;
  Insn.SourceLength := Detail.Length;
  Insn.CopyOffset   := CopyAt;
  Insn.CopyLength   := Used - CopyAt;
  Insn.How          := How;
  Insn.Kind         := Detail.Kind;
  R.Instructions := R.Instructions + [Insn];
end;

// Index the instruction at hand gets in R.Instructions.
function TRelocBuilder.InsnIndex: Integer;
begin
  Result := Length(R.Instructions);
end;

function TRelocBuilder.InRun(Address: UInt64): Boolean;
begin
  Result := (Address >= R.SourceAddress) and (Address < RunEnd);
end;

function TRelocBuilder.StrictlyInRun(Address: UInt64): Boolean;
begin
  Result := (Address > R.SourceAddress) and (Address < RunEnd);
end;

// A raw operand value as an address of the mode.
function TRelocBuilder.AsAddress(Value: UInt64): UInt64;
begin
  Result := Value;
  if not Is64 then
    Result := Value and (ADDRESS_SPACE_32 - 1);
end;

// The exit an instruction copied without a branch field stands for, if any.
procedure TRelocBuilder.NoteExitOfCopiedInsn;
begin
  case Detail.Kind of
    zikJumpIndirect, zikJumpFar:
      AddExit(rxkIndirectJump, InsnIndex, CopyAt, False, 0);
    zikReturn:
      AddExit(rxkReturn, InsnIndex, CopyAt, False, 0);
    zikHalt:
      AddExit(rxkHalt, InsnIndex, CopyAt, False, 0);
  end;
end;

// An address-sized displacement or immediate that names the run itself.
function TRelocBuilder.NamesTheRun: Boolean;
begin
  if (Detail.DispSize >= 32) and InRun(AsAddress(UInt64(Detail.DispValue))) then
    Exit(True);
  for var I := 0 to 1 do begin
    if (Detail.Imm[I].Size < 32) or Detail.Imm[I].IsRelative then
      Continue;
    if StrictlyInRun(AsAddress(Detail.Imm[I].Value)) then
      Exit(True);
  end;
  Result := False;
end;

procedure TRelocBuilder.CopyVerbatim;
begin
  if NamesTheRun then begin
    Refuse(rrReferenceIntoRun, '');
    Exit;
  end;
  NoteExitOfCopiedInsn;
  PutSource(0, Detail.Length);
  if rmVerbatimCopy in R.Options.Mutations then
    R.Template[Used - 1] := R.Template[Used - 1] xor 1;
  Done(rhVerbatim);
end;

// The instruction copied whole, with the displacement of its RIP-relative
// operand as a field. Returns False after a refusal.
function TRelocBuilder.CopyRipRelative: Boolean;
begin
  Result := False;
  if HasLegacyPrefix(Code, Detail.Length, PREFIX_ADDRESS_SIZE) then begin
    Refuse(rrAddressSizeOverride, 'the operand is formed in 32 bits');
    Exit;
  end;
  if (Detail.DispSize <> 32) or (Detail.DispOffset + 4 > Detail.Length) then begin
    Refuse(rrUnsupportedRelative, 'a RIP-relative operand without a 32-bit displacement');
    Exit;
  end;
  if InRun(Detail.MemoryTarget) then begin
    Refuse(rrReferenceIntoRun, Format('RIP-relative operand at $%x', [Detail.MemoryTarget]));
    Exit;
  end;
  // The other operands are absolute and stay as they are; one of them may
  // still name the run.
  for var I := 0 to 1 do
    if (Detail.Imm[I].Size >= 32) and (not Detail.Imm[I].IsRelative) and
       StrictlyInRun(AsAddress(Detail.Imm[I].Value)) then begin
      Refuse(rrReferenceIntoRun, '');
      Exit;
    end;
  var NextOffset := CopyAt + Detail.Length;
  if rmRipDisplacement in R.Options.Mutations then
    NextOffset := CopyAt;
  PutSource(0, Detail.DispOffset);
  PutField(Detail.MemoryTarget, NextOffset, InsnIndex);
  PutSource(Detail.DispOffset + 4, Detail.Length - Detail.DispOffset - 4);
  Result := True;
end;

procedure TRelocBuilder.RelocateRipRelative;
begin
  if not CopyRipRelative then
    Exit;
  NoteExitOfCopiedInsn;
  Done(rhRipRelative);
end;

// What every relative branch and direct call must satisfy. OpcodeLength is
// 1, or 2 for the `0F 8x` forms. Returns the number of bytes in front of the
// opcode, -1 after a refusal.
function TRelocBuilder.BranchPrefixLength(OpcodeLength, ImmBits: Integer): Integer;
begin
  Result := -1;
  var Imm := Detail.Imm[0];
  if HasLegacyPrefix(Code, Detail.Length, PREFIX_OPERAND_SIZE) then begin
    Refuse(rrBranchOperandSize, '');
    Exit;
  end;
  if HasLegacyPrefix(Code, Detail.Length, PREFIX_ADDRESS_SIZE) then begin
    Refuse(rrAddressSizeOverride, 'a relative branch');
    Exit;
  end;
  var OpcodeAt := Integer(Imm.Offset) - OpcodeLength;
  // The relative field must be the last thing in the instruction, directly
  // behind the opcode this unit believes it is re-encoding.
  if (Imm.Size <> ImmBits) or (OpcodeAt < 0) or (Imm.Offset + ImmBits div 8 <> Detail.Length) or
     (Code[Imm.Offset - 1] <> Detail.Opcode) or
     ((OpcodeLength = 2) and (Code[OpcodeAt] <> OPCODE_ESCAPE)) then begin
    Refuse(rrUnsupportedRelative, 'a relative branch of an unexpected shape');
    Exit;
  end;
  if StrictlyInRun(Detail.BranchTarget) then begin
    Refuse(rrBranchIntoRun, Format('to $%x', [Detail.BranchTarget]));
    Exit;
  end;
  Result := OpcodeAt;
end;

// `jmp rel32`, `jcc rel32`: the same bytes with a new rel32.
procedure TRelocBuilder.RelocateRel32(OpcodeLength: Integer; ExitKind: TRelocExitKind);
begin
  var PrefixLength := BranchPrefixLength(OpcodeLength, 32);
  if PrefixLength < 0 then
    Exit;
  AddExit(ExitKind, InsnIndex, CopyAt, True, Detail.BranchTarget);
  PutSource(0, PrefixLength + OpcodeLength);
  var NextOffset := Used + 4;
  if rmBranchRel32 in R.Options.Mutations then
    NextOffset := CopyAt;
  PutField(Detail.BranchTarget, NextOffset, InsnIndex);
  Done(rhBranchRel32);
end;

// `jmp rel8` as `jmp rel32`.
procedure TRelocBuilder.WidenJump;
begin
  var PrefixLength := BranchPrefixLength(1, 8);
  if PrefixLength < 0 then
    Exit;
  AddExit(rxkJump, InsnIndex, CopyAt, True, Detail.BranchTarget);
  PutSource(0, PrefixLength);
  Put(OPCODE_JMP_REL32);
  var NextOffset := Used + 4;
  if rmWidenedJump in R.Options.Mutations then
    NextOffset := CopyAt + Detail.Length;
  PutField(Detail.BranchTarget, NextOffset, InsnIndex);
  Done(rhJumpWidened);
end;

// `jcc rel8` (70+cc) as `jcc rel32` (0F 80+cc).
procedure TRelocBuilder.WidenJcc;
begin
  var PrefixLength := BranchPrefixLength(1, 8);
  if PrefixLength < 0 then
    Exit;
  AddExit(rxkConditional, InsnIndex, CopyAt, True, Detail.BranchTarget);
  var Condition := Detail.Opcode and $0F;
  if rmWidenedJcc in R.Options.Mutations then
    Condition := Condition xor 1;
  PutSource(0, PrefixLength);
  Put(OPCODE_ESCAPE);
  Put(OPCODE_JCC_REL32 + Condition);
  PutField(Detail.BranchTarget, Used + 4, InsnIndex);
  Done(rhJccWidened);
end;

// `loop`, `loope`, `loopne`, `jrcxz` / `jecxz`: rel8 only. The instruction
// itself decides, over two jumps that touch nothing.
procedure TRelocBuilder.ExpandShortOnlyBranch;
begin
  var PrefixLength := BranchPrefixLength(1, 8);
  if PrefixLength < 0 then
    Exit;
  var Index := InsnIndex;
  AddExit(rxkConditional, Index, CopyAt, True, Detail.BranchTarget);
  PutSource(0, PrefixLength + 1);
  if rmExpansion in R.Options.Mutations then
    Put(0)
  else
    Put(EXPANSION_TAKEN);
  // Not taken: the original went on to its next instruction.
  AddPosition(Used, Index, R.SourceAddress + UInt64(Ofs) + Detail.Length, False, 0);
  Put(OPCODE_JMP_REL8);
  Put(EXPANSION_SKIP);
  // Taken: the original is at its target.
  AddPosition(Used, Index, Detail.BranchTarget, False, 0);
  Put(OPCODE_JMP_REL32);
  PutField(Detail.BranchTarget, Used + 4, Index);
  Done(rhBranchExpanded);
end;

procedure TRelocBuilder.RelocateBranch;
begin
  if Detail.OpcodeMap = 1 then begin
    if Detail.Opcode in [$80..$8F] then
      RelocateRel32(2, rxkConditional)
    else
      Refuse(rrUnsupportedRelative, '');
    Exit;
  end;
  if Detail.OpcodeMap <> 0 then begin
    Refuse(rrUnsupportedRelative, '');
    Exit;
  end;
  case Detail.Opcode of
    OPCODE_JMP_REL8:  WidenJump;
    OPCODE_JMP_REL32: RelocateRel32(1, rxkJump);
    $70..$7F:         WidenJcc;
    $E0..$E3:         ExpandShortOnlyBranch;
  else
    Refuse(rrUnsupportedRelative, '');
  end;
end;

// An indirect call whose operand is read through the stack pointer. The call
// retargeted in place has pushed its return address before the trampoline
// reads the operand, so the same operand would name another slot.
function TRelocBuilder.OperandUsesStackPointer: Boolean;
begin
  // REX.B turns register 4 into r12. REX is the byte in front of the FF.
  var RexAt := Integer(Detail.ModRMOffset) - 2;
  var RexB := Is64 and (RexAt >= 0) and (Code[RexAt] and $F0 = $40) and (Code[RexAt] and 1 <> 0);
  if RexB then
    Exit(False);
  if Detail.ModRMMod = 3 then
    Exit(Detail.ModRMRm = REG_STACK_POINTER);
  Result := Detail.HasSib and (Detail.SibBase = REG_STACK_POINTER);
end;

procedure TRelocBuilder.CallAsDirectJump;
begin
  var PrefixLength := BranchPrefixLength(1, 32);
  if PrefixLength < 0 then
    Exit;
  AddExit(rxkCallAsJump, InsnIndex, CopyAt, True, Detail.BranchTarget);
  PutSource(0, PrefixLength);
  if rmCallAsJump in R.Options.Mutations then
    Put(OPCODE_CALL_REL32)
  else
    Put(OPCODE_JMP_REL32);
  PutField(Detail.BranchTarget, Used + 4, InsnIndex);
  Done(rhCallAsJump);
end;

// `FF /2` as `FF /4` with the same operand, re-based when it is RIP-relative.
procedure TRelocBuilder.CallAsIndirectJump;
begin
  if (Detail.Opcode <> OPCODE_GROUP5) or (not Detail.HasModRM) or (Detail.ModRMReg <> MODRM_REG_CALL) or
     (Detail.OpcodeMap <> 0) then begin
    Refuse(rrCallNotConvertible, 'a far call');
    Exit;
  end;
  if HasLegacyPrefix(Code, Detail.Length, PREFIX_OPERAND_SIZE) then begin
    Refuse(rrBranchOperandSize, '');
    Exit;
  end;
  if OperandUsesStackPointer then begin
    Refuse(rrCallNotConvertible, 'the operand is read through the stack pointer');
    Exit;
  end;
  if Detail.IsRipRelative then begin
    if not CopyRipRelative then
      Exit;
  end else begin
    if NamesTheRun then begin
      Refuse(rrReferenceIntoRun, '');
      Exit;
    end;
    PutSource(0, Detail.Length);
  end;
  var ModRM := CopyAt + Detail.ModRMOffset;
  var Reg: Byte := MODRM_REG_JMP;
  if rmCallAsJump in R.Options.Mutations then
    Reg := MODRM_REG_JMP_FAR;
  R.Template[ModRM] := (R.Template[ModRM] and not MODRM_REG_MASK) or Reg;
  AddExit(rxkCallAsJump, InsnIndex, CopyAt, False, 0);
  Done(rhCallAsJump);
end;

procedure TRelocBuilder.RelocateCall;
begin
  if R.Options.Calls = rcpRefuse then begin
    Refuse(rrCall, '');
    Exit;
  end;
  if (Ofs <> 0) or (Detail.Length <> Count) then begin
    Refuse(rrCallNotConvertible, 'a call copied as a jump must be the whole run');
    Exit;
  end;
  // The call retargeted in place has pushed its return address: a thread sent
  // back to the call must have it popped.
  var PointerSize := 4;
  if Is64 then
    PointerSize := 8;
  R.Positions[High(R.Positions)].StackAdjust := PointerSize;
  if Detail.Kind = zikCallDirect then
    CallAsDirectJump
  else
    CallAsIndirectJump;
end;

procedure TRelocBuilder.RelocateOne;
begin
  if Detail.Kind in [zikInt3, zikInterrupt] then begin
    Refuse(rrTrap, '');
    Exit;
  end;
  if Detail.Kind in [zikCallDirect, zikCallIndirect] then begin
    RelocateCall;
    Exit;
  end;
  if Detail.Imm[0].IsRelative or Detail.Imm[1].IsRelative then begin
    if Detail.HasBranchTarget and (Detail.Kind in [zikJumpDirect, zikJumpConditional]) and
       Detail.Imm[0].IsRelative and not Detail.Imm[1].IsRelative then
      RelocateBranch
    else
      Refuse(rrUnsupportedRelative, '');
    Exit;
  end;
  if Detail.IsRipRelative then
    RelocateRipRelative
  else
    CopyVerbatim;
end;

// The `jmp rel32` to the first address after the run, when control can get
// there.
procedure TRelocBuilder.AppendContinuation;
begin
  var Last := R.Instructions[High(R.Instructions)];
  R.HasContinuation := not (Last.Kind in [zikJumpDirect, zikJumpIndirect, zikJumpFar, zikReturn, zikHalt]) and
    (Last.How <> rhCallAsJump);
  R.ContinuationOffset := Used;
  if not R.HasContinuation then
    Exit;
  var Target := RunEnd;
  if rmContinuation in R.Options.Mutations then
    Target := RunEnd - 1;
  AddExit(rxkContinuation, -1, Used, True, Target);
  AddPosition(Used, -1, RunEnd, False, 0);
  Put(OPCODE_JMP_REL32);
  PutField(Target, Used + 4, -1);
end;

procedure TRelocBuilder.ComputeRange;
begin
  R.Range := TRelocAddressRange.Everything(R.Mode);
  R.Range.RequireRoom(R.CopyLength);
  for var Fixup in R.Fixups do
    R.Range.RequireReach(Fixup.NextOffset, Fixup.Target);
  R.Range.RequireReachedFrom(R.SiteJumpEnd, 0);
  if not R.Range.IsEmpty then
    Exit;
  Ofs := -1;
  Detail := Default(TZydisInstructionDetail);
  Refuse(rrOutOfReach, 'no address is within rel32 reach of every target of the run and of the site');
end;

procedure TRelocBuilder.DropEverything;
begin
  R.Template     := nil;
  R.Instructions := nil;
  R.Fixups       := nil;
  R.Exits        := nil;
  R.Positions    := nil;
  R.CopyLength   := 0;
  R.HasContinuation := False;
  R.ContinuationOffset := 0;
end;

procedure TRelocBuilder.Run(Bytes: PByte);
begin
  if not ZydisAvailable then begin
    Refuse(rrDecoderUnavailable, ZydisStatusText);
    Exit;
  end;
  var ZMode := zmmLegacy32;
  if Is64 then
    ZMode := zmmLong64;

  SetLength(R.Template, Count * MAX_GROWTH_FACTOR + CONTINUATION_ROOM);
  Ofs := 0;
  while (Ofs < Count) and (R.Refusal = rrNone) do begin
    Code := Bytes + Ofs;
    if not ZydisDecodeDetail(ZMode, R.SourceAddress + UInt64(Ofs), Code^, Count - Ofs, Detail) then begin
      Detail := Default(TZydisInstructionDetail);
      Refuse(rrNotWholeInstructions, '');
      Break;
    end;
    CopyAt := Used;
    AddPosition(CopyAt, InsnIndex, R.SourceAddress + UInt64(Ofs), True, 0);
    RelocateOne;
    Inc(Ofs, Detail.Length);
  end;
  if R.Refusal <> rrNone then begin
    DropEverything;
    Exit;
  end;

  AppendContinuation;
  SetLength(R.Template, Used);
  R.CopyLength := Used;
  ComputeRange;
  if R.Refusal <> rrNone then
    DropEverything;
end;

{ ---------------------------------------------------------------- prepare -- }

function PrepareRelocation(Mode: TDisasmMachineMode; SourceAddress: UInt64; Bytes: PByte;
  Count: Integer; const Options: TRelocOptions): TRelocation;
var
  Builder: TRelocBuilder;
begin
  Builder := Default(TRelocBuilder);
  Builder.R.Mode            := Mode;
  Builder.R.SourceAddress   := SourceAddress;
  Builder.R.Options         := Options;
  Builder.R.RefusedAtOffset := -1;
  Builder.R.Range           := TRelocAddressRange.Everything(Mode);
  Builder.Is64   := Mode = dmmLong64;
  Builder.Ofs    := -1;
  Builder.Count  := Count;
  Builder.RunEnd := SourceAddress;

  if (Count <= 0) or (Bytes = nil) then begin
    Builder.Refuse(rrEmptyRun, '');
    Exit(Builder.R);
  end;
  var Space := Builder.R.Range;
  Space.RequireRoom(Count);
  if not Space.Contains(SourceAddress) then
    raise EArgumentOutOfRangeException.CreateFmt(
      'InsnRelocator: a run of %d bytes at $%x is not inside the address space of its mode',
      [Count, SourceAddress]);
  Builder.RunEnd := SourceAddress + UInt64(Count);
  SetLength(Builder.R.Source, Count);
  Move(Bytes^, Builder.R.Source[0], Count);
  Builder.Run(Bytes);
  Result := Builder.R;
end;

function PrepareRelocation(Mode: TDisasmMachineMode; SourceAddress: UInt64;
  const Bytes: TBytes): TRelocation;
begin
  Result := PrepareRelocation(Mode, SourceAddress, PByte(Bytes), Length(Bytes), Default(TRelocOptions));
end;

function RelocateInstructions(Mode: TDisasmMachineMode; SourceAddress: UInt64; const Bytes: TBytes;
  TargetAddress: UInt64; const Options: TRelocOptions; out Relocation: TRelocation;
  out Code: TBytes): Boolean;
begin
  Code := nil;
  Relocation := PrepareRelocation(Mode, SourceAddress, PByte(Bytes), Length(Bytes), Options);
  if not Relocation.Ok then
    Exit(False);
  var Why: string;
  Result := Relocation.Emit(TargetAddress, Code, Why);
  if Result then
    Exit;
  Relocation.Refusal := rrOutOfReach;
  Relocation.RefusalText := Why;
end;

{ TRelocation }

function TRelocation.Ok: Boolean;
begin
  Result := Refusal = rrNone;
end;

function TRelocation.ContinuationAddress: UInt64;
begin
  Result := SourceAddress + UInt64(Length(Source));
end;

function TRelocation.SiteJumpEnd: UInt64;
begin
  if (Length(Instructions) = 1) and (Instructions[0].How = rhCallAsJump) then
    Exit(ContinuationAddress);
  // A run shorter than the patch exists only in a test; at the very top of the
  // address space its patch could not be written anyway.
  Result := WrapAdd(SourceAddress, RELOC_PATCH_LENGTH);
  if Mode <> dmmLong64 then
    Result := Result and (ADDRESS_SPACE_32 - 1);
end;

function TRelocation.Emit(TargetAddress: UInt64; out Code: TBytes; out Why: string): Boolean;
begin
  Code := nil;
  Why := '';
  if not Ok then begin
    Why := RefusalText;
    Exit(False);
  end;
  var Unchecked := rmReach in Options.Mutations;
  if (not Unchecked) and (not Range.Contains(TargetAddress)) then begin
    Why := Format('%s: $%x is outside $%x..$%x', [RelocRefusalText(rrOutOfReach), TargetAddress, Range.Lo, Range.Hi]);
    Exit(False);
  end;
  Code := Copy(Template);
  for var Fixup in Fixups do begin
    var Distance := WrapDistance(Fixup.Target, WrapAdd(TargetAddress, Fixup.NextOffset));
    // The range was computed so that every field fits. One that does not is a
    // defect of this unit, and a truncated field would be a silent wrong jump.
    if Range.Is64 and (not Unchecked) and ((Distance < REL32_MIN) or (Distance > REL32_MAX)) then
      raise EInvalidOpException.CreateFmt(
        'InsnRelocator: the field at +%d does not reach $%x from $%x although the address is in range',
        [Fixup.FieldOffset, Fixup.Target, TargetAddress]);
    PCardinal(@Code[Fixup.FieldOffset])^ := Cardinal(UInt64(Distance) and $FFFFFFFF);
  end;
  Result := True;
end;

function TRelocation.InstructionAt(CopyOffset: Integer): Integer;
begin
  for var I := 0 to High(Instructions) do
    if (CopyOffset >= Instructions[I].CopyOffset) and
       (CopyOffset < Instructions[I].CopyOffset + Instructions[I].CopyLength) then
      Exit(I);
  Result := -1;
end;

function TRelocation.PositionAt(CopyOffset: Integer; out Position: TRelocPosition): Boolean;
begin
  Position := Default(TRelocPosition);
  for var Candidate in Positions do
    if Candidate.CopyOffset = CopyOffset then begin
      Position := Candidate;
      Exit(True);
    end;
  Result := False;
end;

end.
