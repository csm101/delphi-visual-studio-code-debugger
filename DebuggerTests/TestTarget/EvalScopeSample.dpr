program EvalScopeSample;

// Which declaration a name means (EvalScopeTests.pas):
//
//   - a field, a property and a method that hide the ancestor's of the same
//     name, seen from the class that hides them and from the ancestor;
//   - indexed properties: a default one behind a plain property, one of a base
//     class through a derived instance, those of a generic instantiation;
//   - a global qualified with its unit, in units that share its name, in one
//     with a dotted name and in a runtime package.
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
