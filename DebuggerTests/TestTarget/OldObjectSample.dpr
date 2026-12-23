program OldObjectSample;

// What is a reference to an object and what is the object itself
// (OldObjectTests.pas):
//
//   - class variables, pointers to them, pointers to records and pointers to
//     old-style objects, dotted with and without the caret;
//   - `object` types wherever a value can be: globals, locals, fields, array
//     elements, parameters, Self; inherited ones, and ones with virtual
//     methods, whose VMT pointer follows the fields of the first type that
//     needs it.
//
// Built twice for each bitness: with everything, and (RsmOnly) as a program
// built from the command line without TD32: `-GD -VR`.
//
// GUI subsystem: no console window (docs/TRAPS.md).

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  System.SysUtils,
  System.Classes;

type
  TPoint2 = record
    X, Y: Integer;
  end;

  TPlainObj = object
    Valore: Integer;
    Nome: string;
    function GetDoubled: Integer;
    function GetScaled(Factor: Integer): Integer;
    function Sum(Added: Integer): Integer;
    procedure StopInside;
    property Doubled: Integer read GetDoubled;
    property Direct: Integer read Valore;
    property Scaled[Factor: Integer]: Integer read GetScaled;
  end;
  PPlainObj = ^TPlainObj;

  // Delphi does not let it hide a field of its ancestor.
  TChildObj = object(TPlainObj)
    Extra: Integer;
    procedure StopInChild;
  end;
  PChildObj = ^TChildObj;

  // Its VMT pointer comes after Number and Letters.
  TVirtualObj = object
    Number: Integer;
    Letters: string;
    constructor Init(ANumber: Integer);
    function Kind: Integer; virtual;
    procedure StopInVirtual; virtual;
    property KindSeen: Integer read Kind;
  end;
  PVirtualObj = ^TVirtualObj;

  TVirtualChild = object(TVirtualObj)
    Tail: Integer;
    function Kind: Integer; virtual;
  end;
  PVirtualChild = ^TVirtualChild;

  // As long as a pointer on Win32, like the type of an interface.
  TTinyObj = object
    Only: Integer;
  end;
  PTinyObj = ^TTinyObj;

  TBaseItem = class
  private
    FTag: Integer;
    FName: string;
    FPt: TPoint2;
    function GetTitle: string;
    function GetCell(Index: Integer): Integer;
  public
    function Echo(Value: Integer): Integer;
    property Title: string read GetTitle;
    property Cells[Index: Integer]: Integer read GetCell;
  end;

  // An object whose first bytes are a reference to a live instance, and one
  // whose first bytes are a VMT pointer without being an instance.
  THolderObj = object
    Item: TBaseItem;
    Count: Integer;
  end;
  PHolderObj = ^THolderObj;
  TMetaObj = object
    Meta: TClass;
    Count: Integer;
  end;
  PMetaObj = ^TMetaObj;

  TRec = record
    A: Integer;
    B: string;
    Inner: TPlainObj;
    function Twice: Integer;
    class function Made(Value: Integer): Integer; static;
  end;
  PRec = ^TRec;

  // Its VMT pointer is at offset 0, as in a class: nothing comes before it.
  TBareVirtual = object
    function Kind: Integer; virtual;
    constructor Init;
  end;
  TBareChild = object(TBareVirtual)
    Late: Integer;
  end;

  TOverloaded = object
    Value: Integer;
    function Plus(Added: Integer): Integer; overload;
    function Plus(const Added: string): Integer; overload;
  end;

  TGadget = class(TBaseItem)
  private
    FTag: string;              // hides the Integer of TBaseItem
    FObj: TPlainObj;
    FPtr: PPlainObj;
    FNext: TGadget;
    FObjs: array[0..1] of TPlainObj;
    procedure StopInItem;
  end;
  PGadget = ^TGadget;

function TPlainObj.GetDoubled: Integer;
begin
  Result := 2 * Valore;
end;

function TPlainObj.GetScaled(Factor: Integer): Integer;
begin
  Result := Factor * Valore;
end;

function TPlainObj.Sum(Added: Integer): Integer;
begin
  Result := Valore + Added;
end;

procedure TPlainObj.StopInside;
begin
  Inc(Valore, 0);                           // {BP:IN_OBJECT}
end;

procedure TChildObj.StopInChild;
begin
  Inc(Extra, 0);                            // {BP:IN_CHILD}
end;

constructor TVirtualObj.Init(ANumber: Integer);
begin
  Number := ANumber;
end;

function TVirtualObj.Kind: Integer;
begin
  Result := 1;
end;

procedure TVirtualObj.StopInVirtual;
begin
  Inc(Number, 0);                           // {BP:IN_VIRTUAL}
end;

function TVirtualChild.Kind: Integer;
begin
  Result := 2;
end;

function TRec.Twice: Integer;
begin
  Result := 2 * A;
end;

class function TRec.Made(Value: Integer): Integer;
begin
  Result := Value + 1;
end;

function TBareVirtual.Kind: Integer;
begin
  Result := 3;
end;

constructor TBareVirtual.Init;
begin
end;

function TOverloaded.Plus(Added: Integer): Integer;
begin
  Result := Value + Added;
end;

function TOverloaded.Plus(const Added: string): Integer;
begin
  Result := Value + Length(Added);
end;

function TBaseItem.GetTitle: string;
begin
  Result := 'title ' + FName;
end;

function TBaseItem.GetCell(Index: Integer): Integer;
begin
  Result := 10 * Index + FTag;
end;

function TBaseItem.Echo(Value: Integer): Integer;
begin
  Result := FTag + Value;
end;

procedure TGadget.StopInItem;
begin
  FPt.X := FPt.X + 0;                       // {BP:IN_ITEM}
end;

var
  GPlain:    TPlainObj;
  GPlainPtr: PPlainObj;
  GChild:    TChildObj;
  GChildPtr: PChildObj;
  GVirtual:  TVirtualObj;
  GVirtChild: TVirtualChild;
  GVirtPtr:  PVirtualObj;
  GTiny:     TTinyObj;
  GTinyPtr:  PTinyObj;
  GHolder:   THolderObj;
  GHolderPtr: PHolderObj;
  GMeta:     TMetaObj;
  GMetaPtr:  PMetaObj;
  GRec:      TRec;
  GRecPtr:   PRec;
  GItem:     TGadget;
  GItemPtr:  PGadget;
  GNilItem:  TGadget;
  GNilPlain: PPlainObj;
  GStatic:   array[0..2] of TPlainObj;
  GDynamic:  TArray<TPlainObj>;
  GItems:    array[0..1] of TGadget;
  GItemList: TArray<TGadget>;
  GNeverInit: TVirtualObj;
  GBare:     TBareChild;
  GOver:     TOverloaded;

procedure Fill(var Target: TPlainObj; Value: Integer; const Name: string);
begin
  Target.Valore := Value;
  Target.Nome   := Name;
end;

procedure TakeByValue(Given: TPlainObj; GivenTiny: TTinyObj);
begin
  Inc(Given.Valore, GivenTiny.Only - GivenTiny.Only);    // {BP:BY_VALUE}
end;

procedure TakeByReference(var Shared: TPlainObj; const Fixed: TPlainObj; var Item: TGadget);
begin
  Inc(Shared.Valore, Fixed.Valore - Fixed.Valore + Item.FPt.X - Item.FPt.X);    // {BP:BY_REFERENCE}
end;

procedure HaveLocals;
var
  Mine: TPlainObj;
  MyTiny: TTinyObj;
  MyVirtual: TVirtualChild;
  Pointed: PPlainObj;
  MyItem: TGadget;
begin
  Fill(Mine, 71, 'local');
  MyTiny.Only := 72;
  MyVirtual.Init(73);
  MyVirtual.Letters := 'virtual local';
  MyVirtual.Tail := 74;
  Pointed := @Mine;
  MyItem := GItem;
  Inc(Pointed.Valore, MyTiny.Only - 72 + MyVirtual.Kind - 2 + MyItem.FPt.X - 7);    // {BP:LOCALS}
end;

// Everything is called once, so that the linker keeps it.
procedure UseEverything;
begin
  if GPlain.Doubled + GPlain.Direct + GPlain.Scaled[3] + GPlain.Sum(1) + GVirtPtr.KindSeen + GVirtual.Kind +
     Length(GItem.Title) + GItem.Cells[1] + GItem.Echo(1) + GItemPtr^.FPt.Y +
     GRec.Twice + TRec.Made(1) + GBare.Kind + GOver.Plus(1) + GOver.Plus('one') + GNeverInit.Number = 0 then
    ExitCode := 3;
end;

procedure FillEverything;
begin
  Fill(GPlain, 22, 'plain');
  GPlainPtr := @GPlain;
  Fill(TPlainObj(GChild), 31, 'child');
  GChild.Extra := 32;
  GChildPtr := @GChild;
  GVirtual.Init(41);
  GVirtual.Letters := 'virtual';
  GVirtChild.Init(42);
  GVirtChild.Letters := 'virtual child';
  GVirtChild.Tail := 43;
  GVirtPtr := @GVirtChild;
  GTiny.Only := 51;
  GTinyPtr := @GTiny;
  GItem := TGadget.Create;
  TBaseItem(GItem).FTag := 5;
  GItem.FTag  := 'own tag';
  GItem.FName := 'item';
  GItem.FPt.X := 7;
  GItem.FPt.Y := 8;
  Fill(GItem.FObj, 61, 'in a class');
  Fill(GItem.FObjs[0], 62, 'field element 0');
  Fill(GItem.FObjs[1], 63, 'field element 1');
  GItem.FPtr  := @GPlain;
  GItem.FNext := TGadget.Create;
  GItem.FNext.FName := 'next';
  GItemPtr := @GItem;
  GHolder.Item  := GItem;
  GHolder.Count := 81;
  GHolderPtr := @GHolder;
  GMeta.Meta  := TGadget;
  GMeta.Count := 82;
  GMetaPtr := @GMeta;
  GRec.A := 11;
  GRec.B := 'rec';
  Fill(GRec.Inner, 12, 'in a record');
  GRecPtr := @GRec;
  GItems[0] := GItem;
  GItems[1] := GItem.FNext;
  GItemList := [GItem, GItem.FNext];
  GBare.Init;
  GBare.Late  := 53;
  GOver.Value := 54;
  SetLength(GDynamic, 2);
  for var I := 0 to 2 do
    Fill(GStatic[I], 90 + I, 'static ' + IntToStr(I));
  for var I := 0 to 1 do
    Fill(GDynamic[I], 95 + I, 'dynamic ' + IntToStr(I));
end;

begin
  FillEverything;
  UseEverything;                            // {BP:MAIN}
  HaveLocals;
  TakeByValue(GPlain, GTiny);
  TakeByReference(GPlain, GStatic[1], GItem);
  GPlain.StopInside;
  GChild.StopInChild;
  GVirtChild.StopInVirtual;
  GItem.StopInItem;
  if (GNilItem <> nil) or (GNilPlain <> nil) then
    ExitCode := 4;
end.
