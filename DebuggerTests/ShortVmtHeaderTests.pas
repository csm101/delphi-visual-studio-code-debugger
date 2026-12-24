unit ShortVmtHeaderTests;

// The header of a class whose TObject has no Equals, GetHashCode and ToString:
// every slot is three pointers closer to the VMT address. No compiler here writes
// one, so it is built in the memory of this process, below 4 GB, and read with the
// layout of a 32-bit target. What the sample does not cover is a whole program of
// that compiler, whose symbol files are another matter.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TShortVmtHeaderTests = class
  public
    /// <summary>Either header is recognised by its self pointer, and the name, the
    /// size and the ancestors are read from the right slots.</summary>
    [Test] procedure EitherHeader_IsReadFromItsOwnSlots;
    /// <summary>After the published fields such a class has no table of all its
    /// fields: what is there is not read as one.</summary>
    [Test] procedure ShortHeader_HasNoExtendedFields;
    /// <summary>`string` and its aliases are ANSI when their RTTI says so.</summary>
    [Test] procedure AnsiStringNamedString_IsReportedAsAnsi;
    /// <summary>Control: without a self pointer in either place it is no
    /// VMT.</summary>
    [Test] procedure NoSelfPointer_IsNoInstance;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.TypInfo,
  DelphiRtti, TargetLayout;

const
  IMAGE_BYTES   = $10000;
  LOWEST_WANTED = $10000000;
  SHORTER_BY    = 12;
  VMT_AT        = $400;
  OBJECT_AT     = $800;
  TYPE_AT       = $900;
  FIELDS_AT     = $A00;
  CLASS_NAME    = 'TImaged';
  INSTANCE_SIZE = 24;

type
  // One class and one instance of it, as a 32-bit program has them in memory.
  TImage = class
  private
    FBase: PByte;
    FRtti: TDelphiRtti;
    procedure Put(Offset: Integer; Value: Cardinal);
    function  PutTypeInfo(Offset: Integer; Kind: TTypeKind; const Name: string): Integer;
  public
    constructor Create(SlotShift: Integer; WithSelfPointer: Boolean = True);
    destructor Destroy; override;
    function  AddressOf(Offset: Integer): UInt64;
    property Rtti: TDelphiRtti read FRtti;
  end;

constructor TImage.Create(SlotShift: Integer; WithSelfPointer: Boolean);
begin
  inherited Create;
  var Wanted := UInt64(LOWEST_WANTED);
  while (FBase = nil) and (Wanted < $70000000) do begin
    FBase := VirtualAlloc(Pointer(Wanted), IMAGE_BYTES, MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
    Inc(Wanted, $1000000);
  end;
  Assert.IsNotNull(FBase, 'no memory below 2 GB');
  var Layout := TTargetLayout.For32Bit;
  FRtti := TDelphiRtti.Create(GetCurrentProcess, Layout);
  Put(OBJECT_AT, Cardinal(AddressOf(VMT_AT)));
  if WithSelfPointer then
    Put(VMT_AT + SlotShift + Layout.VmtSelfPtr, Cardinal(AddressOf(VMT_AT)));
  Put(VMT_AT + SlotShift + Layout.VmtTypeInfo, Cardinal(AddressOf(TYPE_AT)));
  Put(VMT_AT + SlotShift + Layout.VmtTypeInfo + Layout.VmtInstanceSizeFromTypeInfo, INSTANCE_SIZE);
  Put(VMT_AT + SlotShift + Layout.VmtFieldTable, Cardinal(AddressOf(FIELDS_AT)));
  // ClassType, no ancestor, no properties, an empty unit name.
  var Data := PutTypeInfo(TYPE_AT, tkClass, CLASS_NAME);
  Put(Data, Cardinal(AddressOf(VMT_AT)));
  // No published field, and where the other header has the count of the extended
  // table: one entry, `Stray`, an integer at offset 4.
  FBase[FIELDS_AT + 6] := 1;
  Put(FIELDS_AT + 6 + 2 + 1 + 4, 4);
  FBase[FIELDS_AT + 6 + 2 + 1 + 4 + 4] := Length('Stray');
  Move(PAnsiChar(AnsiString('Stray'))^, FBase[FIELDS_AT + 6 + 2 + 1 + 4 + 5], Length('Stray'));
  FBase[FIELDS_AT + 6 + 2 + 1 + 4 + 5 + Length('Stray')] := 2;
end;

destructor TImage.Destroy;
begin
  FRtti.Free;
  if FBase <> nil then
    VirtualFree(FBase, 0, MEM_RELEASE);
  inherited;
end;

function TImage.AddressOf(Offset: Integer): UInt64;
begin
  Result := UInt64(FBase) + UInt64(Offset);
end;

procedure TImage.Put(Offset: Integer; Value: Cardinal);
begin
  PCardinal(FBase + Offset)^ := Value;
end;

// Returns where the data after the name starts.
function TImage.PutTypeInfo(Offset: Integer; Kind: TTypeKind; const Name: string): Integer;
begin
  FBase[Offset]     := Ord(Kind);
  FBase[Offset + 1] := Length(Name);
  Move(PAnsiChar(AnsiString(Name))^, FBase[Offset + 2], Length(Name));
  Result := Offset + 2 + Length(Name);
end;

procedure TShortVmtHeaderTests.EitherHeader_IsReadFromItsOwnSlots;
begin
  for var Shift in [0, SHORTER_BY] do begin
    var Image := TImage.Create(Shift);
    try
      var Instance := Image.AddressOf(OBJECT_AT);
      Assert.AreEqual<Boolean>(Shift <> 0, Image.Rtti.HasShortHeader(Image.AddressOf(VMT_AT)), 'the header');
      Assert.IsTrue(Image.Rtti.IsClassInstance(Instance), 'no instance');
      Assert.AreEqual<string>(CLASS_NAME, Image.Rtti.GetInstanceClassName(Instance));
      Assert.AreEqual<Integer>(INSTANCE_SIZE, Image.Rtti.GetInstanceSize(Instance));
      var Levels := Image.Rtti.GetClassLevels(Instance);
      Assert.AreEqual<Integer>(1, Integer(Length(Levels)), 'levels');
      Assert.AreEqual<string>(CLASS_NAME, Levels[0].Name);
    finally
      Image.Free;
    end;
  end;
end;

procedure TShortVmtHeaderTests.ShortHeader_HasNoExtendedFields;
begin
  for var Shift in [0, SHORTER_BY] do begin
    var Image := TImage.Create(Shift);
    try
      var Instance := Image.AddressOf(OBJECT_AT);
      var Fields := Image.Rtti.GetLevelFields(Image.Rtti.GetClassLevels(Instance)[0], Instance);
      Assert.AreEqual<Integer>(Ord(Shift = 0), Integer(Length(Fields)), Format('fields with a shift of %d', [Shift]));
    finally
      Image.Free;
    end;
  end;
end;

procedure TShortVmtHeaderTests.AnsiStringNamedString_IsReportedAsAnsi;
const
  POINTER_AT = $B00;
  TARGET_AT  = $B40;
  STRING_AT  = $B80;

  function PointeeName(Kind: TTypeKind; const Name: string): string;
  begin
    var Image := TImage.Create(SHORTER_BY);
    try
      Image.PutTypeInfo(STRING_AT, Kind, Name);
      Image.Put(TARGET_AT, Cardinal(Image.AddressOf(STRING_AT)));
      Image.Put(Image.PutTypeInfo(POINTER_AT, tkPointer, 'PIt'), Cardinal(Image.AddressOf(TARGET_AT)));
      Assert.IsTrue(Image.Rtti.TryGetPointeeName(Image.AddressOf(POINTER_AT), Result), Name + ' was not read');
    finally
      Image.Free;
    end;
  end;

begin
  Assert.AreEqual<string>('AnsiString', PointeeName(tkLString, 'string'));
  Assert.AreEqual<string>('AnsiString', PointeeName(tkLString, 'TCaption'));
  Assert.AreEqual<string>('TOwnText', PointeeName(tkLString, 'TOwnText'));
  Assert.AreEqual<string>('string', PointeeName(tkUString, 'string'));
  Assert.AreEqual<string>('TCaption', PointeeName(tkUString, 'TCaption'));
end;

procedure TShortVmtHeaderTests.NoSelfPointer_IsNoInstance;
begin
  for var Shift in [0, SHORTER_BY] do begin
    var Image := TImage.Create(Shift, False);
    try
      Assert.IsFalse(Image.Rtti.HasShortHeader(Image.AddressOf(VMT_AT)), 'a header');
      Assert.IsFalse(Image.Rtti.IsClassInstance(Image.AddressOf(OBJECT_AT)), 'an instance');
    finally
      Image.Free;
    end;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TShortVmtHeaderTests);

end.
