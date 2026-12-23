program EvalScopeSample;

// Which declaration a name means (EvalScopeTests.pas):
//
//   - a field, a property and a method that hide the ancestor's of the same
//     name, seen from the class that hides them and from the ancestor;
//   - indexed properties: a default one behind a plain property, one of a base
//     class through a derived instance, those of a generic instantiation;
//   - a global qualified with its unit, in units that share its name, in one
//     with a dotted name and in a runtime package;
//   - what an operator applies to, and what an explicit call returns: one
//     routine for each way a result comes back.
//
// Built twice for each bitness: with everything, and (RsmOnly) as a program
// built from the command line without TD32: `-GD -VR`.
//
// GUI subsystem: no console window (docs/TRAPS.md).

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  EvalScopeUnitA in 'EvalScopeUnitA.pas',
  EvalScope.Dotted in 'EvalScope.Dotted.pas';

type
  TMarked = class(TComponent)
  private
    FMark: Integer;
    FNote: string;
    function GetTitle: string;
  public
    function Describe: Integer;
    procedure StopInAncestor;
    property Mark: Integer read FMark write FMark;
    property Title: string read GetTitle;
  end;

  // FTag hides the NativeInt of TComponent, FMark, Mark, Title and Describe
  // those of TMarked, each under another type or with another value.
  // A published field, as every form has, changes the layout of its field table.
  THiding = class(TMarked)
  published
    Partner: TComponent;
  private
    FTag: Integer;
    FMark: string;
    function GetTitle: string;
  public
    function Describe: Integer;
    procedure StopInDescendant;
    property Mark: string read FMark write FMark;
    property Title: string read GetTitle;
  end;

  TElement = class
  public
    Name: string;
    constructor Create(const AName: string);
  end;

  TSubElement = class(TElement)
  end;

  TSingleIndex = class
  private
    FItems: TArray<TElement>;
    function GetItem(Index: Integer): TElement;
  public
    procedure Add(Item: TElement);
    property Items[Index: Integer]: TElement read GetItem; default;
  end;

  TBaseIndex = class
  protected
    FEntries: TArray<TElement>;
    FCount: Integer;
    function GetEntry(Index: Integer): TElement;
  public
    procedure Add(Item: TElement);
    property Count: Integer read FCount;
    property Entries[Index: Integer]: TElement read GetEntry; default;
  end;

  TDerivedIndex = class(TBaseIndex)
  strict private
    function GetSlot(Index: Integer): TSubElement;
  public
    property Slots[Index: Integer]: TSubElement read GetSlot; default;
  end;

  TRoot = class
  private
    FTable: TDerivedIndex;
  public
    constructor Create;
    property Table: TDerivedIndex read FTable;
  end;

function TMarked.GetTitle: string;
begin
  Result := 'ancestor title';
end;

function TMarked.Describe: Integer;
begin
  Result := 1;
end;

procedure TMarked.StopInAncestor;
begin
  FNote := FNote + '.';                     // {BP:IN_ANCESTOR}
end;

function THiding.GetTitle: string;
begin
  Result := 'own title';
end;

function THiding.Describe: Integer;
begin
  Result := 2;
end;

procedure THiding.StopInDescendant;
begin
  Inc(FTag, 0);                             // {BP:IN_DESCENDANT}
end;

constructor TElement.Create(const AName: string);
begin
  Name := AName;
end;

function TSingleIndex.GetItem(Index: Integer): TElement;
begin
  Result := FItems[Index];
end;

procedure TSingleIndex.Add(Item: TElement);
begin
  FItems := FItems + [Item];
end;

function TBaseIndex.GetEntry(Index: Integer): TElement;
begin
  Result := FEntries[Index];
end;

procedure TBaseIndex.Add(Item: TElement);
begin
  FEntries := FEntries + [Item];
  Inc(FCount);
end;

function TDerivedIndex.GetSlot(Index: Integer): TSubElement;
begin
  Result := TSubElement(FEntries[Index]);
end;

constructor TRoot.Create;
begin
  FTable := TDerivedIndex.Create;
end;

var
  GHiding:  THiding;
  Root:     TRoot;
  Single:   TSingleIndex;
  Generic:  TList<TElement>;
  GPackage: HMODULE = 0;

type
  TLevel     = (lvLow, lvMiddle, lvHigh);
  TTwoWords  = record
    Low, High: Word;
  end;
  TThreeBytes = packed record
    First, Second, Third: Byte;
  end;
  TTwoIntegers = record
    Left, Right: Integer;
  end;
  // As long as a pointer, and never returned in a register: it holds a string.
  TNamed = record
    Name: string;
  end;
  TFourBytes = array[0..3] of Byte;

var
  GText:    string = 'some text';
  GAnsi:    AnsiString = 'ansi';
  GChar:    Char = 'c';
  GFlag:    Boolean = True;
  GLevel:   TLevel = lvMiddle;
  GReal:    Double = 1.5;
  GCount:   Integer = 41;
  GNumbers: array[0..2] of Integer = (100, 200, 300);
  GChars:   PChar;
  GBytes:   PByte;
  GInteger: PInteger;
  GNotes:   Integer = 0;

function ReturnTwoWords(Base: Integer): TTwoWords;
begin
  Result.Low  := Base;
  Result.High := Base + 1;
end;

function ReturnThreeBytes(Base: Integer): TThreeBytes;
begin
  Result.First  := Base;
  Result.Second := Base + 1;
  Result.Third  := Base + 2;
end;

function ReturnTwoIntegers(Base: Integer): TTwoIntegers;
begin
  Result.Left  := Base;
  Result.Right := Base + 1;
end;

function ReturnNamed(Base: Integer): TNamed;
begin
  Result.Name := 'named ' + IntToStr(Base);
end;

function ReturnFourBytes(Base: Integer): TFourBytes;
begin
  for var I := 0 to High(Result) do
    Result[I] := Base + I;
end;

function ReturnText(Base: Integer): string;
begin
  Result := 'text ' + IntToStr(Base);
end;

function ReturnPointer(Index: Integer): PInteger;
begin
  Result := @GNumbers[Index];
end;

procedure NoteAnother;
begin
  Inc(GNotes);
end;

procedure NoteMany(Number: Integer);
begin
  Inc(GNotes, Number);
end;

// The debug information has no name for the type of this result.
function ReturnRoutine(Index: Integer): TProcedure;
begin
  Result := nil;
  if Index = 1 then
    Result := NoteAnother;
end;

// Its body never mentions the result, so for a 64-bit target no symbol tells it
// from a procedure.
{$WARN NO_RETVAL OFF}
function ReturnNothingMuch: string;
begin
  Inc(GNotes);
end;

procedure UseEveryResult;
begin
  GChars   := PChar(GText);
  GBytes   := PByte(GText);
  GInteger := @GNumbers[0];
  if ReturnTwoWords(1).High + ReturnThreeBytes(1).Third + ReturnTwoIntegers(1).Right + ReturnFourBytes(1)[3] +
     ReturnPointer(0)^ + Length(ReturnNamed(1).Name + ReturnText(1) + ReturnNothingMuch + string(GAnsi) + GChar) = 0 then
    ExitCode := 4;
  if not Assigned(ReturnRoutine(1)) or not GFlag or (GLevel = lvHigh) or (GReal + GCount = 0) then
    ExitCode := 5;
  NoteAnother;
  NoteMany(2);
  GNotes := 0;
end;

// The getters are called, so that the linker keeps them.
procedure UseEverything;
begin
  if (Root.Table[0].Name = '') or (Root.Table.Slots[1].Name = '') or (Root.Table.Entries[0].Name = '') or
     (Single[0].Name = '') or (Generic[0].Name = '') or (GHiding.Title = '') or (TMarked(GHiding).Title = '') or
     (GHiding.Describe + TMarked(GHiding).Describe <> 3) or (GOnlyInDotted + EvalScope.Dotted.GShared = 0) then
    ExitCode := 3;
end;

procedure FillEverything;
begin
  GHiding := THiding.Create(nil);
  GHiding.Tag := 1003;
  GHiding.FTag := 3;
  TMarked(GHiding).FMark := 100;
  GHiding.FMark := 'own mark';
  Root := TRoot.Create;
  Root.Table.Add(TSubElement.Create('element-0'));
  Root.Table.Add(TSubElement.Create('element-1'));
  Single := TSingleIndex.Create;
  Single.Add(TElement.Create('single-0'));
  Generic := TList<TElement>.Create;
  Generic.Add(TElement.Create('generic-0'));
  UseEveryResult;
end;

begin
  FillEverything;
  if ParamStr(1) = '-package' then
    GPackage := LoadPackage(ExtractFilePath(ParamStr(0)) + 'EvalScopePkg.bpl');
  UseEverything;                            // {BP:MAIN}
  GHiding.StopInDescendant;
  GHiding.StopInAncestor;
  StopWithALocalNamedLikeAUnit(5);
  if GPackage <> 0 then
    UnloadPackage(GPackage);
end.
