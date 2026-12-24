unit GlobalTypesUnit;

// Unit-level variables of every kind of type, in a unit SMALL enough for its own
// types to have one-byte ids in the `.rsm` (GlobalTypesTests.pas). Adding a uses
// clause or many types here moves the ids past 63 and the tests lose their
// subject: GlobalTypesTests checks the ids.

interface

type
  TShade  = (shLight, shMiddle, shDark);
  TShades = set of TShade;
  TPair = record
    Left: Integer;
    Right: string;
  end;
  PPair = ^TPair;
  TOldPair = object
    First: Integer;
    Second: string;
  end;
  POldPair = ^TOldPair;
  INamed = interface
    ['{5F0B7D1C-0F5B-4B0E-9A53-6E2C4C3C7A11}']
    function GetLabel: string;
  end;
  TThing = class(TInterfacedObject, INamed)
  private
    FCount: Integer;
    FLabel: string;
    function GetLabel: string;
  public
    property Count: Integer read FCount;
    property Caption: string read GetLabel;
  end;
  TThingClass = class of TThing;
  TNumbers = array of Integer;
  TTriple  = array[1..3] of Integer;
  TMeters  = type Integer;
  TPercent = 0..100;
  TSmall   = -5..5;
  TLevel   = 0..200;
  TSpread  = -300..300;
  TSparse  = (spNegative = -2, spLarge = 40000);
  TFar     = record
    Filler: array[0..39999] of Byte;
    Last:   Integer;
  end;
  TCallback = procedure(Value: Integer);
  TNotify   = procedure(Value: Integer) of object;

var
  GThing:      TThing;
  GNilThing:   TThing;
  GAsObject:   TObject;
  GNamed:      INamed;
  GPair:       TPair;
  GPairPtr:    PPair;
  GOldPair:    TOldPair;
  GOldPairPtr: POldPair;
  GShade:      TShade;
  GShades:     TShades;
  GNumbers:    TNumbers;
  GTriple:     TTriple;
  GMeters:     TMeters;
  GPercent:    TPercent;
  GSmall:      TSmall;
  GLevel:      TLevel;
  GSpread:     TSpread;
  GSparse:     TSparse;
  GFar:        TFar;
  GMeta:       TThingClass;
  GCallback:   TCallback;
  GNotify:     TNotify;
  GInteger:    Integer;
  GText:       string;
  GReal:       Double;
  GMoney:      Currency;
  GWhen:       TDateTime;
  GAny:        Variant;
  GRaw:        Pointer;
  GDisguised:  NativeUInt;
  // Types without a name.
  GOpenPair:   ^TPair;
  GOpenThing:  ^TThing;
  GOpenInts:   array of Integer;
  GOpenTexts:  array of string;
  GOpenPairs:  array[0..1] of TPair;
  GOpenThings: array of TThing;
  GOpenGrid:   array[0..1, 1..2] of Integer;
  GOpenByEnum: array[TShade] of Integer;
  GOpenSet:    set of TShade;
  GOpenEnum:   (opFirst, opSecond, opThird);
  GOpenRange:  10..20;
  GOpenShort:  string[20];
  GOpenRec:    record
    Alpha: Integer;
    Beta: string;
  end;
  GStarted:    TShade = shDark;

threadvar
  GPerThread: TThing;

procedure FillGlobals;
procedure StopInUnit;
procedure StopWithLocals(AShade: TShade; const APair: TPair; var AMeters: TMeters; out AText: string);
procedure StopInLargeFrame;

implementation

function TThing.GetLabel: string;
begin
  Result := FLabel;
end;

procedure Called(Value: Integer);
begin
  GInteger := Value;
end;

procedure FillGlobals;
begin
  GThing := TThing.Create;
  GThing.FCount := 5;
  GThing.FLabel := 'thing';
  GAsObject := GThing;
  GNamed := GThing;
  GPair.Left  := 11;
  GPair.Right := 'right';
  GPairPtr := @GPair;
  GOldPair.First  := 21;
  GOldPair.Second := 'second';
  GOldPairPtr := @GOldPair;
  GShade  := shMiddle;
  GShades := [shLight, shDark];
  GNumbers := [31, 32, 33];
  GTriple[1] := 41;
  GTriple[2] := 42;
  GTriple[3] := 43;
  GMeters  := 51;
  GPercent := 52;
  GSmall   := -3;
  GLevel   := 199;
  GSpread  := -299;
  GSparse  := spLarge;
  GFar.Last := 53;
  GMeta := TThing;
  GCallback := Called;
  GInteger := 61;
  GText  := 'text';
  GReal  := 1.5;
  GMoney := 12.34;
  GWhen  := 36526;
  GAny   := 71;
  GRaw   := @GInteger;
  GDisguised := NativeUInt(Pointer(GThing));
  GOpenPair  := @GPair;
  GOpenThing := @GThing;
  GOpenInts  := [81, 82];
  GOpenTexts := ['a', 'b'];
  GOpenPairs[0] := GPair;
  GOpenPairs[1].Left := 92;
  GOpenPairs[1].Right := 'ninety-two';
  GOpenThings := [GThing];
  GOpenGrid[0, 1] := 1;
  GOpenGrid[0, 2] := 2;
  GOpenGrid[1, 1] := 11;
  GOpenGrid[1, 2] := 12;
  GOpenByEnum[shLight]  := 101;
  GOpenByEnum[shMiddle] := 102;
  GOpenByEnum[shDark]   := 103;
  GOpenSet   := [shMiddle];
  GOpenEnum  := opSecond;
  GOpenRange := 15;
  GOpenShort := 'short';
  GOpenRec.Alpha := 111;
  GOpenRec.Beta  := 'beta';
  GPerThread := GThing;
end;

procedure StopInUnit;
begin
  Inc(GInteger, 0);                         // {BP:IN_UNIT}
  if (GNilThing <> nil) or Assigned(GNotify) or (GThing.Caption + GThing.GetLabel = '') or
     (GPairPtr.Left + GOldPairPtr.First + GOpenPair.Left + GOpenThing.Count + GTriple[1] + GMeters + GPercent +
      Ord(GStarted) + Length(GText) + GAny + Length(GOpenShort) + GOpenRec.Alpha = 0) then
    ExitCode := 3;
end;

procedure StopWithLocals(AShade: TShade; const APair: TPair; var AMeters: TMeters; out AText: string);
var
  Shade:   TShade;
  Before:  Byte;
  Percent: TPercent;
  After:   Byte;
  Small:   TSmall;
  Level:   TLevel;
  Spread:  TSpread;
  Shades:  TShades;
  Pair:    TPair;
  PairPtr: PPair;
  OldPair: TOldPair;
  Numbers: TNumbers;
  Triple:  TTriple;
  Thing:   TThing;
  Named:   INamed;
begin
  AText   := 'out';
  Shade   := shMiddle;
  Before  := 7;
  Percent := 52;
  After   := 9;
  Small   := -3;
  Level   := 199;
  Spread  := -299;
  Shades  := GShades;
  Pair    := APair;
  PairPtr := @Pair;
  OldPair := GOldPair;
  Numbers := GNumbers;
  Triple  := GTriple;
  Thing   := GThing;
  Named   := GNamed;
  Inc(AMeters, 0);                          // {BP:IN_LOCALS}
  if Ord(Shade) + Before + Percent + After + Small + Level + Spread + PairPtr.Left + OldPair.First + Numbers[0] +
     Triple[1] + Thing.Count + Ord(AShade) + Ord(shDark in Shades) + Length(Named.GetLabel) + AMeters = 0 then
    ExitCode := 4;
end;

procedure StopInLargeFrame;
var
  Nearest: Integer;
  Buffer:  array[0..19999] of Byte;
  Text:    string;
  Farther: Integer;
begin
  Nearest := 57;
  Text    := 'far';
  Farther := 58;
  Buffer[High(Buffer)] := 59;
  Inc(Buffer[0], 0);                        // {BP:IN_LARGE_FRAME}
  if Nearest + Farther + Length(Text) + Buffer[High(Buffer)] = 0 then
    ExitCode := 5;
end;

end.
