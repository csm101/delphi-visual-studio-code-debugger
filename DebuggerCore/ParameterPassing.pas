unit ParameterPassing;

// What a parameter's stack slot HOLDS: the value, or a pointer to it.
//
// TD32 types the slot of `const Pair: TPair` as TPair whether the compiler
// passed the record or its address, so the record alone cannot be read. What
// decides is the compiler's own passing rule, measured on dcc32 and dcc64 over
// every convention and parameter form (docs/TD32_FORMAT_NOTES.md, "Parameters
// passed by reference under the type of the value"; DevTools\ParamPassingProbe
// prints what each table says about a routine).
//
// Pure functions: no debuggee, no reader. TD32FileReader feeds them from its
// type records and from the image file.
//
// Design rule, as in X86Decode: exact or nothing. A slot no evidence settles is
// reported as such, and the value is then shown as unavailable; it is never
// chosen because its bytes look like a pointer.

interface

uses
  System.SysUtils,
  DebugInfoTypes;

type
  /// <summary>The types a slot can be ambiguous for. Everything else (ordinals,
  /// floats, strings, classes, pointers) is psOther: it is its own slot, or the
  /// debug record already says pointer.</summary>
  TPassedShape = (psOther, psRecord, psStaticArray, psSet, psShortString, psVariant, psMethodPointer);

  /// <summary>The conventions the passing rule distinguishes: <c>register</c> and
  /// <c>pascal</c> on one side, <c>cdecl</c>, <c>stdcall</c> and <c>safecall</c>
  /// on the other.</summary>
  TConventionFamily = (cfUnknown, cfPascal, cfC);

  /// <summary>How a mangled routine name states one parameter.</summary>
  TMangledPassing = (
    /// <summary>It cannot be read.</summary>
    mpUnknown,
    /// <summary>By value.</summary>
    mpByValue,
    /// <summary>By value, and it is a pointer: a typed pointer, an object, or an
    /// open array, which a dynamic array never is.</summary>
    mpPointer,
    /// <summary>By reference.</summary>
    mpByReference
  );

  /// <summary>Everything the debug information says about one recorded symbol
  /// that bears on what its slot holds.</summary>
  TPassedSymbol = record
    /// <summary>What kind of type it is.</summary>
    Shape: TPassedShape;
    /// <summary>The type's size in bytes.</summary>
    Size: Cardinal;
    /// <summary>The type is, or contains, a record with custom management
    /// operators (<c>Initialize</c>, <c>Finalize</c>, <c>Assign</c>).</summary>
    CustomManaged: Boolean;
    /// <summary>The routine's convention.</summary>
    Family: TConventionFamily;
    /// <summary>The recorded offset: positive above the frame.</summary>
    Offset: Integer;
    /// <summary>x86: the lowest recorded offset above this one, 0 when there is
    /// none.</summary>
    NextOffset: Integer;
    /// <summary>x86: the symbol at <c>NextOffset</c> is the parameter declared
    /// right after this one, or the hidden result pointer after the last one, so
    /// nothing unrecorded lies between the two.</summary>
    NextIsAdjacent: Boolean;
    /// <summary>x86: nothing is declared after this parameter.</summary>
    IsLastDeclared: Boolean;
    /// <summary>Whether the symbol is a parameter, as far as the routine's
    /// signature tells.</summary>
    Status: TSymbolParamStatus;
    /// <summary>x86: how the routine's mangled name states the
    /// parameter.</summary>
    Mangled: TMangledPassing;
  end;

  /// <summary>What an x86 routine's code does with the slot of a parameter below
  /// the frame pointer.</summary>
  TX86SlotUse = (
    /// <summary>Neither of the two below was found.</summary>
    suNone,
    /// <summary>A parameter register is stored in it: the slot is four bytes and
    /// holds the pointer.</summary>
    suPointer,
    /// <summary>The value is copied into it.</summary>
    suCopy,
    /// <summary>The code could not be followed far enough to tell.</summary>
    suUndecidable
  );

/// <summary>What the slot of a symbol of a 64-bit routine holds.</summary>
/// <param name="Symbol">The symbol.</param>
/// <returns>spValue, spPointer, or spUndecided when the convention is unknown and
/// decides; spUnstated for a type the rule does not concern.</returns>
function SlotContentX64(const Symbol: TPassedSymbol): TSlotContent;

/// <summary>Whether an x64 routine stores the pointer it was passed in a register
/// into a slot BELOW its frame.</summary>
/// <remarks>Optimized code does, for a parameter it cannot keep in a register
/// (across a protected block, or for lack of registers), and the record is then
/// the one a copy of the value would have.</remarks>
/// <param name="Preamble">The routine's bytes from its entry to its first
/// statement: past that point an argument register holds anything.</param>
/// <param name="Offset">The recorded offset; negative.</param>
/// <param name="StoredAt">The offset in <c>Preamble</c> of the first instruction
/// after the store.</param>
/// <returns>True when the store is there.</returns>
function X64PointerSpill(const Preamble: TBytes; Offset: Integer; out StoredAt: Integer): Boolean;

/// <summary>What the slot of a symbol of a 32-bit routine holds.</summary>
/// <remarks>A slot below the frame pointer is settled by the routine's code: a
/// spilled pointer and a copied value have the same debug record
/// (<c>X86SlotUse</c>).</remarks>
/// <param name="Symbol">The symbol.</param>
/// <param name="Code">The routine's bytes, from its entry to its end.</param>
/// <param name="StoredAt">For a pointer that arrives in a register, the offset
/// in <c>Code</c> of the first instruction after its store; 0
/// otherwise.</param>
/// <returns>As <c>SlotContentX64</c>.</returns>
function SlotContentX86(const Symbol: TPassedSymbol; const Code: TBytes; out StoredAt: Integer): TSlotContent;

/// <summary>How the mangled name of a dcc32 routine states each of its declared
/// parameters (<c>@Unit@Proc$qirx8Unit@TPairi</c>: a value, a reference to a
/// const, a value).</summary>
/// <remarks>It states how the argument is PASSED, not how it was declared, with
/// one exception: a record with custom management operators passed by value reads
/// as a value and travels as a pointer.</remarks>
/// <param name="Mangled">The name as stored in the debug information.</param>
/// <returns>One entry per parameter the name could be read for, in declaration
/// order; reading stops at the first type code not known here.</returns>
function MangledParametersX86(const Mangled: string): TArray<TMangledPassing>;

/// <summary>How the mangled name of a dcc64 routine states each of its declared
/// parameters (<c>_ZN4Unit4ProcERiPi</c>: a reference to an Integer, a pointer to
/// one).</summary>
/// <remarks>The Itanium C++ ABI encoding, as far as dcc64 uses it. A repeated
/// type is a number in the list of the types met so far, so the whole name has to
/// be read. A nested routine has a bare name and states nothing.</remarks>
/// <param name="Mangled">The name as stored in the debug information.</param>
/// <returns>As <c>MangledParametersX86</c>.</returns>
function MangledParametersX64(const Mangled: string): TArray<TMangledPassing>;

/// <summary>The bytes of arguments an x86 routine removes from the stack when it
/// returns: the operand of its <c>ret n</c>.</summary>
/// <param name="Code">The routine's bytes, from its entry to its end.</param>
/// <returns>The number, or -1 when no such instruction was reached.</returns>
function X86CalleeCleanedBytes(const Code: TBytes): Integer;

/// <summary>Reads an x86 routine from its entry for what it does with one slot
/// below the frame pointer.</summary>
/// <remarks>A pointer is spilled with <c>mov [ebp+offset], eax/edx/ecx</c>. A
/// value is copied with <c>lea edi, [ebp+offset]</c> and a string move; one with
/// custom management operators has its pointer stored in the first bytes of the
/// copy and then <c>lea eax, [ebp+offset]</c> ahead of the operators.</remarks>
/// <param name="Code">The routine's bytes, from its entry.</param>
/// <param name="Offset">The slot's displacement from ebp; negative.</param>
/// <param name="CustomManaged">See <c>TPassedSymbol.CustomManaged</c>.</param>
/// <param name="SureParameter">False when the symbol may be a body local: the
/// store then counts only while the register still holds the argument.</param>
/// <param name="StoredAt">For suPointer, the offset in <c>Code</c> of the first
/// instruction after the store.</param>
/// <returns>What was found.</returns>
function X86SlotUse(const Code: TBytes; Offset: Integer; CustomManaged, SureParameter: Boolean;
  out StoredAt: Integer): TX86SlotUse;

implementation

uses
  X86Decode;

const
  // The width of one parameter slot of a 32-bit routine.
  SLOT_BYTES_X86 = 4;

function SlotContentX64(const Symbol: TPassedSymbol): TSlotContent;
begin
  if (Symbol.Shape = psOther) or (Symbol.Offset = 0) then
    Exit(spUnstated);
  // Below the frame: a body local, or the callee's own copy of a value.
  if Symbol.Offset < 0 then
    Exit(spValue);
  if Symbol.CustomManaged then
    Exit(spPointer);
  case Symbol.Size of
    0, 1, 2, 4: Exit(spValue);
  end;
  // Eight bytes travel in the register itself for cdecl, stdcall and safecall,
  // const or not; records and static arrays only.
  if (Symbol.Size = 8) and (Symbol.Shape in [psRecord, psStaticArray]) then
    case Symbol.Family of
      cfC:       Exit(spValue);
      cfUnknown: Exit(spUndecided);
    end;
  Result := spPointer;
end;

function X64PointerSpill(const Preamble: TBytes; Offset: Integer; out StoredAt: Integer): Boolean;
var
  At: Integer;

  function Matches(const Bytes: array of Byte): Boolean;
  begin
    if At + Length(Bytes) > Length(Preamble) then
      Exit(False);
    for var I := 0 to High(Bytes) do
      if Preamble[At + I] <> Bytes[I] then
        Exit(False);
    Result := True;
  end;

  procedure SkipPushes;
  begin
    while At + 1 < Length(Preamble) do
      case Preamble[At] of
        $50..$57: Inc(At);
        $41:
          if Preamble[At + 1] in [$50..$57] then
            Inc(At, 2)
          else
            Exit;
      else
        Exit;
      end;
  end;

  // A frame larger than a page is probed first, by a loop of fixed length.
  procedure SkipStackProbe;
  const
    PROBE_BYTES = 22;   // mov eax, size / loop: sub, mov, cmp, ja
  begin
    if (At + PROBE_BYTES < Length(Preamble)) and (Preamble[At] = $B8) and (Preamble[At + 5] = $48) and
       (Preamble[At + 6] = $2D) and (Preamble[At + PROBE_BYTES - 2] = $77) then
      Inc(At, PROBE_BYTES);
  end;

  // `sub rsp, N`.
  function ReadFrameSize(out Size: Integer): Boolean;
  begin
    Size := 0;
    if Matches([$48, $83, $EC]) and (At + 4 <= Length(Preamble)) then
      Size := Preamble[At + 3]
    else if Matches([$48, $81, $EC]) and (At + 7 <= Length(Preamble)) then
      Size := PInteger(@Preamble[At + 3])^;
    Result := Size > 0;
  end;

  // `mov [rbp+disp], reg` or `mov [rsp+disp], reg`: both registers are the
  // bottom of the frame once it is set up.
  function StoresAt(Displacement: Integer; Rex, Reg: Byte; out ByteCount: Integer): Boolean;
  const
    MOV_STORE = $89;
    BASE_RBP  = 5;
    BASE_SIB  = 4;
    SIB_RSP   = $24;
  begin
    var RegField := Byte(Reg shl 3);
    var D: array[0..3] of Byte;
    PInteger(@D[0])^ := Displacement;
    if Displacement <= High(ShortInt) then begin
      ByteCount := 4;
      if Matches([Rex, MOV_STORE, $40 or RegField or BASE_RBP, D[0]]) then
        Exit(True);
      ByteCount := 5;
      Exit(Matches([Rex, MOV_STORE, $40 or RegField or BASE_SIB, SIB_RSP, D[0]]));
    end;
    ByteCount := 7;
    if Matches([Rex, MOV_STORE, $80 or RegField or BASE_RBP, D[0], D[1], D[2], D[3]]) then
      Exit(True);
    ByteCount := 8;
    Result := Matches([Rex, MOV_STORE, $80 or RegField or BASE_SIB, SIB_RSP, D[0], D[1], D[2], D[3]]);
  end;

const
  REX_W: array[0..3] of Byte = ($48, $48, $4C, $4C);   // rcx, rdx, r8, r9
  REG:   array[0..3] of Byte = (1, 2, 0, 1);
begin
  Result   := False;
  StoredAt := 0;
  At       := 0;
  SkipPushes;
  SkipStackProbe;
  var FrameSize: Integer;
  if not ReadFrameSize(FrameSize) then
    Exit;
  // Offsets below the frame count from its size rounded down to 16.
  var Displacement := FrameSize - FrameSize mod 16 + Offset;
  if (Offset >= 0) or (Displacement < 0) then
    Exit;
  while At < Length(Preamble) do begin
    for var I := 0 to High(REG) do begin
      var StoreLength: Integer;
      if StoresAt(Displacement, REX_W[I], REG[I], StoreLength) then begin
        StoredAt := At + StoreLength;
        Exit(True);
      end;
    end;
    Inc(At);
  end;
end;

function SlotContentX86(const Symbol: TPassedSymbol; const Code: TBytes; out StoredAt: Integer): TSlotContent;
const
  FIRST_STACK_PARAMETER = 8;   // above the saved ebp and the return address

  // The stack a value of this size takes.
  function ValueWidth: Int64;
  begin
    Result := (Int64(Symbol.Size) + SLOT_BYTES_X86 - 1) and not Int64(SLOT_BYTES_X86 - 1);
  end;

  // The parameter above starts before the value would end.
  function NoRoomForTheValue: Boolean;
  begin
    Result := (Symbol.NextOffset > Symbol.Offset) and (Symbol.NextOffset - Symbol.Offset < ValueWidth);
  end;

  // The stack this parameter takes, from where the next one starts or, for the
  // last, from what the routine removes on return; 0 when neither says.
  function WidthOnTheStack: Int64;
  begin
    if Symbol.NextIsAdjacent then
      Exit(Symbol.NextOffset - Symbol.Offset);
    if (Symbol.NextOffset > 0) or not Symbol.IsLastDeclared then
      Exit(0);
    var Cleaned := X86CalleeCleanedBytes(Code);
    if Cleaned < 0 then
      Exit(0);
    Result := FIRST_STACK_PARAMETER + Int64(Cleaned) - Symbol.Offset;
  end;

  function BelowTheFramePointer: TSlotContent;
  begin
    if Symbol.Status = spsLocal then
      Exit(spValue);
    var Sure := Symbol.Status = spsParameter;
    case X86SlotUse(Code, Symbol.Offset, Symbol.CustomManaged, Sure, StoredAt) of
      suPointer: Exit(spPointer);
      suCopy:    Exit(spValue);
      // Neither spilled nor copied: a body local, if it can be one.
      suNone:
        if not Sure then
          Exit(spValue);
    end;
    Result := spUndecided;
  end;

begin
  StoredAt := 0;
  if (Symbol.Shape = psOther) or (Symbol.Offset = 0) then
    Exit(spUnstated);
  // Two machine words on the stack in every convention, const or not.
  if Symbol.Shape = psMethodPointer then
    Exit(spValue);
  if (Symbol.Size <= SLOT_BYTES_X86) and not Symbol.CustomManaged then
    Exit(spValue);
  if Symbol.Offset < 0 then
    Exit(BelowTheFramePointer);
  if Symbol.CustomManaged or NoRoomForTheValue then
    Exit(spPointer);
  // register and pascal, or a type cdecl and stdcall pass by reference too: a
  // value would have been copied below the frame pointer.
  if (Symbol.Family = cfPascal) or not (Symbol.Shape in [psRecord, psVariant]) then
    Exit(spPointer);
  // cdecl, stdcall, safecall: a const record is a pointer, a value record is on
  // the stack itself. The layout says which, or the mangled name (a method that
  // implements an interface has no parameters in its name).
  var Width := WidthOnTheStack;
  if Width = ValueWidth then
    Exit(spValue);
  if Width = SLOT_BYTES_X86 then
    Exit(spPointer);
  case Symbol.Mangled of
    mpByReference: Result := spPointer;
    mpByValue, mpPointer: Result := spValue;
  else
    Result := spUndecided;
  end;
end;

// A name that ends inside the type of a parameter still says how it is passed:
// that comes first. Only the length of a cut one is unknown.
function ParametersInX86Name(const Mangled: string; IsCut: Boolean): TArray<TMangledPassing>;
var
  At: Integer;   // 0-based position in Mangled
  Parameters: TArray<TMangledPassing>;

  function Current: Char;
  begin
    if At < Mangled.Length then
      Exit(Mangled.Chars[At]);
    Result := #0;
  end;

  // Past `$q` (`$Q` for pascal) and the convention that may follow it (`qr`
  // register, `qs` stdcall, none for cdecl). A `%...%` run is the argument list
  // of a generic and has `$` signs of its own.
  function SkipToParameters: Boolean;
  begin
    var InGeneric := False;
    while At + 1 < Mangled.Length do begin
      if Current = '%' then
        InGeneric := not InGeneric;
      if (Current = '$') and (not InGeneric) and CharInSet(Mangled.Chars[At + 1], ['q', 'Q']) then begin
        Inc(At, 2);
        if CharInSet(Current, ['q', 'Q']) then
          Inc(At, 2);
        Exit(True);
      end;
      Inc(At);
    end;
    Result := False;
  end;

  // `t2`: the same type as the second parameter.
  function ReadBackReference(var Passing: TMangledPassing): Boolean;
  begin
    Inc(At);
    var Index := 0;
    case Current of
      '1'..'9': Index := Ord(Current) - Ord('0');
      'a'..'z': Index := Ord(Current) - Ord('a') + 10;
    end;
    Inc(At);
    Result := (Index >= 1) and (Index <= Length(Parameters));
    if Result and (Passing = mpByValue) then
      Passing := Parameters[Index - 1];
  end;

  // `8Unit@TPair`: a length and that many characters.
  function SkipNamedType: Boolean;
  begin
    var NameLength := 0;
    while CharInSet(Current, ['0'..'9']) and (NameLength < Mangled.Length) do begin
      NameLength := NameLength * 10 + Ord(Current) - Ord('0');
      Inc(At);
    end;
    Inc(At, NameLength);
    Result := (NameLength > 0) and (At <= Mangled.Length);
  end;

  function ReadParameter(out Passing: TMangledPassing): Boolean;
  begin
    Passing := mpByValue;
    // x const, w volatile, r reference, p pointer. A pointer is a value,
    // whatever it points to.
    while CharInSet(Current, ['x', 'w', 'r', 'p']) do begin
      if Current = 'r' then
        Passing := mpByReference
      else if (Current = 'p') and (Passing = mpByValue) then
        Passing := mpPointer;
      Inc(At);
    end;
    case Current of
      '0'..'9': Exit(SkipNamedType);
      't':      Exit(ReadBackReference(Passing));
      'u', 'z': Inc(At, 2);                                            // unsigned / signed char
      'b', 'c', 'd', 'e', 'f', 'g', 'i', 'j', 'l', 'o', 's', 'v': Inc(At);
    else
      Exit(False);
    end;
    Result := At <= Mangled.Length;
  end;

begin
  At := 0;
  Parameters := nil;
  if not SkipToParameters then
    Exit(nil);
  // `$` starts the result type of a generic routine.
  while (At < Mangled.Length) and (Current <> '$') do begin
    var Passing: TMangledPassing;
    if not ReadParameter(Passing) then begin
      if IsCut and (At >= Mangled.Length) and (Passing = mpByReference) then
        Parameters := Parameters + [Passing];
      Break;
    end;
    Parameters := Parameters + [Passing];
  end;
  Result := Parameters;
end;

function MangledParametersX86(const Mangled: string): TArray<TMangledPassing>;
const
  // A longer name is cut there, and its last characters are a hash of the whole.
  LONGEST_NAME = 253;
  HASH_LENGTH  = 22;
begin
  if Mangled.Length < LONGEST_NAME then
    Exit(ParametersInX86Name(Mangled, False));
  Result := ParametersInX86Name(Mangled.Substring(0, Mangled.Length - HASH_LENGTH), True);
end;

type
  // Reads `_Z<name><type>*`. Every Read function leaves FAt after what it read,
  // or returns False at the first thing it does not know.
  TItaniumNameReader = record
  private
    FText: string;
    FAt:   Integer;            // 0-based
    // The substitution candidates in the order the ABI numbers them, and of each
    // the one thing wanted.
    FSeen: TArray<TMangledPassing>;
    function  Current: Char;
    procedure Remember(Passing: TMangledPassing);
    function  ReadSourceName: Boolean;
    function  ReadSubstitution(out Passing: TMangledPassing): Boolean;
    function  ReadTemplateArguments: Boolean;
    function  ReadLiteral: Boolean;
    function  ReadNestedName(NamesAType: Boolean; out EndsInArguments: Boolean): Boolean;
    function  ReadNamedType(out Passing: TMangledPassing): Boolean;
    function  ReadFunctionType: Boolean;
    function  ReadRoutineName(out EndsInArguments: Boolean): Boolean;
    function  ReadType(out Passing: TMangledPassing): Boolean;
  public
    function ReadParameters(const Mangled: string): TArray<TMangledPassing>;
  end;

function TItaniumNameReader.Current: Char;
begin
  if FAt < FText.Length then
    Exit(FText.Chars[FAt]);
  Result := #0;
end;

procedure TItaniumNameReader.Remember(Passing: TMangledPassing);
begin
  FSeen := FSeen + [Passing];
end;

// `8TReceiver`: a length and that many characters.
function TItaniumNameReader.ReadSourceName: Boolean;
begin
  var NameLength := 0;
  while CharInSet(Current, ['0'..'9']) and (NameLength < FText.Length) do begin
    NameLength := NameLength * 10 + Ord(Current) - Ord('0');
    Inc(FAt);
  end;
  Inc(FAt, NameLength);
  Result := (NameLength > 0) and (FAt <= FText.Length);
end;

// `S_`, `S0_`, `S1_` .. `SA_`: candidate 0, 1, 2 .. 11. The abbreviations of the
// C++ library (`St`, `Ss`) do not occur in Delphi names.
function TItaniumNameReader.ReadSubstitution(out Passing: TMangledPassing): Boolean;
const
  DIGITS = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';
begin
  Passing := mpByValue;
  Inc(FAt);
  var Index := 0;
  if Current <> '_' then begin
    while (DIGITS.IndexOf(Current) >= 0) and (Index <= Length(FSeen)) do begin
      Index := Index * DIGITS.Length + DIGITS.IndexOf(Current);
      Inc(FAt);
    end;
    Inc(Index);
  end;
  if (Current <> '_') or (Index > High(FSeen)) then
    Exit(False);
  Inc(FAt);
  Passing := FSeen[Index];
  Result := True;
end;

// `Li5E`, `LSA_0E`: a type and a number.
function TItaniumNameReader.ReadLiteral: Boolean;
begin
  Inc(FAt);
  var Unused: TMangledPassing;
  if not ReadType(Unused) then
    Exit(False);
  while CharInSet(Current, ['0'..'9', 'n']) do
    Inc(FAt);
  Result := Current = 'E';
  Inc(FAt);
end;

function TItaniumNameReader.ReadTemplateArguments: Boolean;
begin
  Inc(FAt);
  while Current <> 'E' do begin
    var Unused: TMangledPassing;
    var Done: Boolean;
    if Current = 'L' then
      Done := ReadLiteral
    else
      Done := ReadType(Unused);
    if not Done then
      Exit(False);
  end;
  Inc(FAt);
  Result := True;
end;

// `N6System8CurrencyE`. Every prefix is a candidate; the whole is one when it is
// a type, not when it is the routine's own name.
function TItaniumNameReader.ReadNestedName(NamesAType: Boolean; out EndsInArguments: Boolean): Boolean;

  function ReadComponent(out IsNew: Boolean): Boolean;
  begin
    IsNew := True;
    case Current of
      '0'..'9': Exit(ReadSourceName);
      'I':      Exit(ReadTemplateArguments);
      'S':
        begin
          var Unused: TMangledPassing;
          IsNew := False;
          Exit(ReadSubstitution(Unused));
        end;
      'C', 'D':            // constructor, destructor, and which one
        begin
          Inc(FAt);
          Result := CharInSet(Current, ['0'..'9']);
          Inc(FAt);
        end;
    else
      Result := False;
    end;
  end;

begin
  EndsInArguments := False;
  Inc(FAt);
  while CharInSet(Current, ['r', 'V', 'K']) do
    Inc(FAt);
  var Pending := False;
  while Current <> 'E' do begin
    if Pending then
      Remember(mpByValue);
    EndsInArguments := Current = 'I';
    if not ReadComponent(Pending) then
      Exit(False);
  end;
  if Pending and NamesAType then
    Remember(mpByValue);
  Inc(FAt);
  Result := True;
end;

// `7Integer`, `S1_`, each possibly with arguments.
function TItaniumNameReader.ReadNamedType(out Passing: TMangledPassing): Boolean;
begin
  Passing := mpByValue;
  if Current = 'S' then
    Result := ReadSubstitution(Passing)
  else begin
    Result := ReadSourceName;
    Remember(mpByValue);
  end;
  if not Result or (Current <> 'I') then
    Exit;
  Passing := mpByValue;
  Result := ReadTemplateArguments;
  Remember(mpByValue);
end;

// `FviE`: the result and the parameters.
function TItaniumNameReader.ReadFunctionType: Boolean;
begin
  Inc(FAt);
  while Current <> 'E' do begin
    var Unused: TMangledPassing;
    if not ReadType(Unused) then
      Exit(False);
  end;
  Inc(FAt);
  Remember(mpByValue);
  Result := True;
end;

function TItaniumNameReader.ReadType(out Passing: TMangledPassing): Boolean;
begin
  Passing := mpByValue;
  case Current of
    'r', 'V', 'K':
      begin
        while CharInSet(Current, ['r', 'V', 'K']) do
          Inc(FAt);
        Result := ReadType(Passing);
        Remember(Passing);
      end;
    'P', 'R', 'O':
      begin
        var Points := Current = 'P';
        var Unused: TMangledPassing;
        Inc(FAt);
        Result := ReadType(Unused);
        if Points then
          Passing := mpPointer
        else
          Passing := mpByReference;
        Remember(Passing);
      end;
    'N':
      begin
        var EndsInArguments: Boolean;
        Result := ReadNestedName(True, EndsInArguments);
      end;
    'S', '0'..'9': Result := ReadNamedType(Passing);
    'F':           Result := ReadFunctionType;
    'v', 'w', 'b', 'c', 'a', 'h', 's', 't', 'i', 'j', 'l', 'm', 'x', 'y', 'n', 'o', 'f', 'd', 'e', 'g', 'z':
      begin
        Inc(FAt);
        Result := True;
      end;
  else
    Result := False;
  end;
end;

function TItaniumNameReader.ReadRoutineName(out EndsInArguments: Boolean): Boolean;
begin
  EndsInArguments := False;
  if Current = 'N' then
    Exit(ReadNestedName(False, EndsInArguments));
  Result := ReadSourceName;
  if not Result or (Current <> 'I') then
    Exit;
  Remember(mpByValue);
  EndsInArguments := True;
  Result := ReadTemplateArguments;
end;

function TItaniumNameReader.ReadParameters(const Mangled: string): TArray<TMangledPassing>;
const
  PREFIX  = '_Z';
  NOTHING = 'v';           // the parameter list of a routine without parameters
begin
  Result := nil;
  FText  := Mangled;
  FAt    := PREFIX.Length;
  FSeen  := nil;
  var ResultTypeFirst: Boolean;
  var Passing: TMangledPassing;
  if not Mangled.StartsWith(PREFIX) or not ReadRoutineName(ResultTypeFirst) then
    Exit;
  // Only the name of a generic routine has its result type.
  if ResultTypeFirst and not ReadType(Passing) then
    Exit;
  if Current = NOTHING then
    Exit;
  while (FAt < FText.Length) and ReadType(Passing) and (FAt <= FText.Length) do
    Result := Result + [Passing];
end;

function MangledParametersX64(const Mangled: string): TArray<TMangledPassing>;
begin
  var Reader := Default(TItaniumNameReader);
  Result := Reader.ReadParameters(Mangled);
end;

// The instruction at At; Length 0 when it cannot be decoded or does not end
// inside Code.
function InstructionAt(const Code: TBytes; At: Integer): TX86Insn;
begin
  var Avail := Length(Code) - At;
  Result := DecodeX86Insn32(Slice(PByteArray(@Code[At])^, Avail), Avail, 0);
  if Result.Length > Avail then
    Result := Default(TX86Insn);
end;

function X86CalleeCleanedBytes(const Code: TBytes): Integer;
const
  OP_RET_N     = $C2;
  OP_GROUP5    = $FF;
  JMP_INDIRECT = 4;   // the reg field of OP_GROUP5
begin
  Result := -1;
  var At := 0;
  while At < Length(Code) do begin
    var Insn := InstructionAt(Code, At);
    if Insn.Length = 0 then
      Exit;
    if (Code[At] = OP_RET_N) and (Insn.Length = 3) then
      Exit(PWord(@Code[At + 1])^);
    // `jmp [table+eax*4]`: the table may follow, and data must not be decoded
    // as code. `jmp eax`, which ends a finally block, has no table.
    if (Code[At] = OP_GROUP5) and ((Code[At + 1] shr 3) and 7 = JMP_INDIRECT) and (Code[At + 1] shr 6 <> 3) then
      Exit;
    Inc(At, Insn.Length);
  end;
end;

function X86SlotUse(const Code: TBytes; Offset: Integer; CustomManaged, SureParameter: Boolean;
  out StoredAt: Integer): TX86SlotUse;
const
  OP_MOV_STORE = $89;   // mov r/m32, r32
  OP_LEA       = $8D;
  REG_ESP      = 4;
  RM_EBP       = 5;
var
  At: Integer;
  // The registers that still hold what the caller passed: eax, ecx, edx.
  Arguments: set of 0..7;

  // The instruction at At is <Opcode> with [ebp+Offset] as its memory operand.
  function AddressesTheSlot(Opcode: Byte; out Reg: Integer): Boolean;
  begin
    Reg := -1;
    if (Code[At] <> Opcode) or (At + 3 > Length(Code)) or (Code[At + 1] and 7 <> RM_EBP) then
      Exit(False);
    Reg := (Code[At + 1] shr 3) and 7;
    case Code[At + 1] shr 6 of
      1: Result := ShortInt(Code[At + 2]) = Offset;
      2: Result := (At + 6 <= Length(Code)) and (PInteger(@Code[At + 2])^ = Offset);
    else
      Result := False;
    end;
  end;

  // What a preamble is made of leaves the argument registers alone or names the
  // one it writes. Anything else ends what is known about them.
  procedure NoteRegisterWrites;
  begin
    var ModRM: Byte := 0;
    if At + 1 < Length(Code) then
      ModRM := Code[At + 1];
    var IsRegisterForm := ModRM shr 6 = 3;
    case Code[At] of
      $50..$57, $A4, $A5: ;                                   // push, movsb, movsd
      $B8..$BF: Exclude(Arguments, Code[At] - $B8);           // mov r32, imm32
      $8B, OP_LEA: Exclude(Arguments, (ModRM shr 3) and 7);
      OP_MOV_STORE:
        if IsRegisterForm then
          Exclude(Arguments, ModRM and 7);
      $81, $83:                                               // add/sub esp, imm
        if not (IsRegisterForm and (ModRM and 7 = REG_ESP)) then
          Arguments := [];
    else
      Arguments := [];
    end;
  end;

  function EndsTheWalk: Boolean;
  begin
    Result := Code[At] in [$C2, $C3, $E9, $EB];   // ret, jmp
  end;

begin
  Result    := suNone;
  StoredAt  := 0;
  At        := 0;
  Arguments := [0, 1, 2];
  while At < Length(Code) do begin
    var Insn := InstructionAt(Code, At);
    if Insn.Length = 0 then
      Break;
    if EndsTheWalk then
      Exit;
    var Reg: Integer;
    if AddressesTheSlot(OP_LEA, Reg) then begin
      StoredAt := 0;
      Exit(suCopy);
    end;
    if (Result = suNone) and AddressesTheSlot(OP_MOV_STORE, Reg) and (Reg in [0, 1, 2]) and
       (SureParameter or (Reg in Arguments)) then begin
      Result   := suPointer;
      StoredAt := At + Insn.Length;
      if not CustomManaged then
        Exit;
    end;
    NoteRegisterWrites;
    if (Result = suNone) and (not SureParameter) and (Arguments = []) then
      Exit;
    Inc(At, Insn.Length);
  end;
  Result := suUndecidable;
end;

end.
