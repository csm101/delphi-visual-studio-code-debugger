program ParameterSample;

// Fixture for what a parameter's stack slot HOLDS: the value, or a pointer to
// it (DebuggerCore\ParameterPassing.pas; docs/TD32_FORMAT_NOTES.md, "Parameters
// passed by reference under the type of the value"). ParameterValueTests runs it
// on both bitnesses.
//
// The first part is uniform, so that one test can check every routine the same
// way: a parameter V whose first field is X = 11 and whose last one is Z = 13
// (TR1 has only X), then Tail = 77, called from RunRecords with a local of its
// own. The routine's name says how V travels:
//
//   Const_<type>[_<convention>]   const, in a routine with a frame
//   Value_<type>[_<convention>]   by value, in a routine with a frame
//   Leaf_<type>                   const, in a routine that calls nothing (on x64
//                                 it has no frame)
//
// TR<n> is a record of n bytes, TRStr has a string field, TOwn<n> has custom
// management operators and THolder contains one that has.
//
// The second part has the related shapes, each with values of its own: static
// arrays, sets, ShortString, Variant, Extended, method pointers, var, out,
// [ref] const, a record result, a routine compiled with {$O+}, the parameters a
// nested routine and an anonymous method use.
//
// The third part (-var) has the variables themselves: parameters passed by
// reference of every kind, over global variables of the same values so that a
// test has an address to compare with, a reference to nothing, and a variable
// written while its routine runs and after it has returned. Its stops are marked
// {BP:VAR_...}, apart from those of the first two parts.
//
// GUI subsystem, like every fixture.

uses
  FixtureQuiet, System.SysUtils, System.Variants;

type
  TR1 = packed record
    X: Byte;
  end;

  TR2 = packed record
    X, Z: Byte;
  end;

  TR3 = packed record
    X: Byte;
    Z: Word;
  end;

  TR4 = packed record
    X, Z: Word;
  end;

  TR5 = packed record
    X: Byte;
    Z: Integer;
  end;

  TR6 = packed record
    X: Word;
    Z: Integer;
  end;

  TR7 = packed record
    X: Word;
    Filler: Byte;
    Z: Integer;
  end;

  TR8 = record
    X, Z: Integer;
  end;

  TR9 = packed record
    X: Integer;
    Filler: Byte;
    Z: Integer;
  end;

  TR12 = record
    X, Y, Z: Integer;
  end;

  TR16 = record
    X, Y, W, Z: Integer;
  end;

  TR40 = record
    X: Integer;
    Filler: array[0..7] of Integer;
    Z: Integer;
  end;

  TRStr = record
    X: Integer;
    Text: string;
    Z: Integer;
  end;

  TOwn4 = record
    X, Z: Word;
    class operator Initialize(out Dest: TOwn4);
  end;

  TOwn8 = record
    X, Z: Integer;
    class operator Initialize(out Dest: TOwn8);
    class operator Finalize(var Dest: TOwn8);
    class operator Assign(var Dest: TOwn8; const [ref] Source: TOwn8);
  end;

  THolder = record
    X: Integer;
    Inner: TOwn8;
    Z: Integer;
  end;

  TIntegers5 = array[0..4] of Integer;
  TBytes3    = array[0..2] of Byte;
  TWideItem  = (w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12, w13, w14, w15, w16, w17, w18, w19, w20, w21, w22, w23,
    w24, w25, w26, w27, w28, w29, w30, w31, w32, w33, w34, w35, w36, w37, w38, w39);
  TWideSet   = set of TWideItem;
  TShort7    = string[7];
  TNotify    = procedure(Value: Integer) of object;
  TTwice     = reference to function(const V: TR16; const Small: TR4; Copied: TR16; Tail: Integer): Integer;

  TLevel     = (lvLow, lvMiddle, lvHigh);
  TLevels    = set of TLevel;
  TNumbers   = TArray<Integer>;
  PCounter   = ^Integer;
  PText      = ^string;
  PNumbers   = ^TNumbers;
  PPair      = ^TR8;
  PReceiver  = ^TReceiver;

  TReceiver = class
    FLast: Integer;
    procedure Notify(Value: Integer);
    procedure Method(const V: TR16; Tail: Integer);
  end;

var
  GSum:     Integer;
  GTouched: Integer;

  // What the -var part passes by reference.
  GInteger:  Integer;
  GByte:     Byte;
  GInt64:    Int64;
  GBoolean:  Boolean;
  GChar:     Char;
  GSingle:   Single;
  GDouble:   Double;
  GCurrency: Currency;
  GNative:   NativeInt;
  GLevel:    TLevel;
  GLevels:   TLevels;
  GText:     string;
  GAnsi:     AnsiString;
  GPointer:  PCounter;
  GPair:     TR8;
  GFive:     TIntegers5;
  GNumbers:  TNumbers;
  GObject:   TReceiver;
  GIntf:     IInterface;
  GVariant:  Variant;

class operator TOwn4.Initialize(out Dest: TOwn4);
begin
  Dest.X := 1;
  Dest.Z := 1;
end;

class operator TOwn8.Initialize(out Dest: TOwn8);
begin
  Dest.X := 1;
  Dest.Z := 1;
end;

class operator TOwn8.Finalize(var Dest: TOwn8);
begin
  Dest.X := 0;
end;

class operator TOwn8.Assign(var Dest: TOwn8; const [ref] Source: TOwn8);
begin
  Dest.X := Source.X;
  Dest.Z := Source.Z;
end;

// A call, so that the caller has a frame.
procedure Touch(Value: Integer);
begin
  GTouched := GTouched + Value;
end;

procedure TReceiver.Notify(Value: Integer);
begin
  FLast := Value;
end;

procedure TReceiver.Method(const V: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail + FLast; // {BP:PARAM_METHOD}
end;

procedure Const_TR1(const V: TR1; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + Tail; // {BP:PARAM}
end;

procedure Value_TR1(V: TR1; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + Tail; // {BP:PARAM}
end;

procedure Const_TR2(const V: TR2; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR2(V: TR2; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR3(const V: TR3; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR3(V: TR3; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR4(const V: TR4; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR4(V: TR4; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR5(const V: TR5; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR5(V: TR5; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR6(const V: TR6; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR6(V: TR6; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR7(const V: TR7; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR7(V: TR7; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR8(const V: TR8; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR8(V: TR8; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR9(const V: TR9; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR9(V: TR9; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR12(const V: TR12; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR12(V: TR12; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR16(const V: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR16(V: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR40(const V: TR40; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR40(V: TR40; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TRStr(const V: TRStr; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TRStr(V: TRStr; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Leaf_TR3(const V: TR3; Tail: Integer);
begin
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Leaf_TR4(const V: TR4; Tail: Integer);
begin
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Leaf_TR8(const V: TR8; Tail: Integer);
begin
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Leaf_TR16(const V: TR16; Tail: Integer);
begin
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR5_stdcall(const V: TR5; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR5_stdcall(V: TR5; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR8_stdcall(const V: TR8; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR8_stdcall(V: TR8; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR16_stdcall(const V: TR16; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR16_stdcall(V: TR16; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR5_cdecl(const V: TR5; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR5_cdecl(V: TR5; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR8_cdecl(const V: TR8; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR8_cdecl(V: TR8; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR16_cdecl(const V: TR16; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR16_cdecl(V: TR16; Tail: Integer); cdecl;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR5_safecall(const V: TR5; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR5_safecall(V: TR5; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR8_safecall(const V: TR8; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR8_safecall(V: TR8; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR16_safecall(const V: TR16; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR16_safecall(V: TR16; Tail: Integer); safecall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR5_pascal(const V: TR5; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR5_pascal(V: TR5; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR8_pascal(const V: TR8; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR8_pascal(V: TR8; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TR16_pascal(const V: TR16; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TR16_pascal(V: TR16; Tail: Integer); pascal;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TOwn4(const V: TOwn4; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TOwn4(V: TOwn4; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TOwn8(const V: TOwn8; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TOwn8(V: TOwn8; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_THolder(const V: THolder; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_THolder(V: THolder; Tail: Integer);
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TOwn4_stdcall(const V: TOwn4; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TOwn4_stdcall(V: TOwn4; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_TOwn8_stdcall(const V: TOwn8; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_TOwn8_stdcall(V: TOwn8; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Const_THolder_stdcall(const V: THolder; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure Value_THolder_stdcall(V: THolder; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := V.X + V.Z + Tail; // {BP:PARAM}
end;

procedure RunRecords;
var
  VR1: TR1;
  VR2: TR2;
  VR3: TR3;
  VR4: TR4;
  VR5: TR5;
  VR6: TR6;
  VR7: TR7;
  VR8: TR8;
  VR9: TR9;
  VR12: TR12;
  VR16: TR16;
  VR40: TR40;
  VRStr: TRStr;
  VOwn4: TOwn4;
  VOwn8: TOwn8;
  VHolder: THolder;
begin
  VR1.X := 11;
  VR2.X := 11;
  VR2.Z := 13;
  VR3.X := 11;
  VR3.Z := 13;
  VR4.X := 11;
  VR4.Z := 13;
  VR5.X := 11;
  VR5.Z := 13;
  VR6.X := 11;
  VR6.Z := 13;
  VR7.X := 11;
  VR7.Z := 13;
  VR8.X := 11;
  VR8.Z := 13;
  VR9.X := 11;
  VR9.Z := 13;
  VR12.X := 11;
  VR12.Z := 13;
  VR16.X := 11;
  VR16.Z := 13;
  VR40.X := 11;
  VR40.Z := 13;
  VRStr.X := 11;
  VRStr.Z := 13;
  VOwn4.X := 11;
  VOwn4.Z := 13;
  VOwn8.X := 11;
  VOwn8.Z := 13;
  VHolder.X := 11;
  VHolder.Z := 13;
  Const_TR1(VR1, 77);
  Value_TR1(VR1, 77);
  Const_TR2(VR2, 77);
  Value_TR2(VR2, 77);
  Const_TR3(VR3, 77);
  Value_TR3(VR3, 77);
  Const_TR4(VR4, 77);
  Value_TR4(VR4, 77);
  Const_TR5(VR5, 77);
  Value_TR5(VR5, 77);
  Const_TR6(VR6, 77);
  Value_TR6(VR6, 77);
  Const_TR7(VR7, 77);
  Value_TR7(VR7, 77);
  Const_TR8(VR8, 77);
  Value_TR8(VR8, 77);
  Const_TR9(VR9, 77);
  Value_TR9(VR9, 77);
  Const_TR12(VR12, 77);
  Value_TR12(VR12, 77);
  Const_TR16(VR16, 77);
  Value_TR16(VR16, 77);
  Const_TR40(VR40, 77);
  Value_TR40(VR40, 77);
  Const_TRStr(VRStr, 77);
  Value_TRStr(VRStr, 77);
  Leaf_TR3(VR3, 77);
  Leaf_TR4(VR4, 77);
  Leaf_TR8(VR8, 77);
  Leaf_TR16(VR16, 77);
  Const_TR5_stdcall(VR5, 77);
  Value_TR5_stdcall(VR5, 77);
  Const_TR8_stdcall(VR8, 77);
  Value_TR8_stdcall(VR8, 77);
  Const_TR16_stdcall(VR16, 77);
  Value_TR16_stdcall(VR16, 77);
  Const_TR5_cdecl(VR5, 77);
  Value_TR5_cdecl(VR5, 77);
  Const_TR8_cdecl(VR8, 77);
  Value_TR8_cdecl(VR8, 77);
  Const_TR16_cdecl(VR16, 77);
  Value_TR16_cdecl(VR16, 77);
  Const_TR5_safecall(VR5, 77);
  Value_TR5_safecall(VR5, 77);
  Const_TR8_safecall(VR8, 77);
  Value_TR8_safecall(VR8, 77);
  Const_TR16_safecall(VR16, 77);
  Value_TR16_safecall(VR16, 77);
  Const_TR5_pascal(VR5, 77);
  Value_TR5_pascal(VR5, 77);
  Const_TR8_pascal(VR8, 77);
  Value_TR8_pascal(VR8, 77);
  Const_TR16_pascal(VR16, 77);
  Value_TR16_pascal(VR16, 77);
  Const_TOwn4(VOwn4, 77);
  Value_TOwn4(VOwn4, 77);
  Const_TOwn8(VOwn8, 77);
  Value_TOwn8(VOwn8, 77);
  Const_THolder(VHolder, 77);
  Value_THolder(VHolder, 77);
  Const_TOwn4_stdcall(VOwn4, 77);
  Value_TOwn4_stdcall(VOwn4, 77);
  Const_TOwn8_stdcall(VOwn8, 77);
  Value_TOwn8_stdcall(VOwn8, 77);
  Const_THolder_stdcall(VHolder, 77);
  Value_THolder_stdcall(VHolder, 77);
end;

procedure ConstShapes(const Numbers: TIntegers5; const Small: TBytes3; const Wide: TWideSet; const Text: ShortString;
  const Short: TShort7; const Any: Variant; const Handler: TNotify; Precise: Extended; Tail: Integer);
begin
  Touch(Tail);
  GSum := Numbers[4] + Small[2] + Ord(w39 in Wide) + Length(Text) + Length(Short) + Integer(Any) + Trunc(Precise); // {BP:PARAM_CONST_SHAPES}
  Handler(Tail);
end;

procedure ValueShapes(Numbers: TIntegers5; Small: TBytes3; Wide: TWideSet; Text: ShortString; Short: TShort7;
  Any: Variant; Handler: TNotify; Precise: Extended; Tail: Integer);
begin
  Touch(Tail);
  GSum := Numbers[4] + Small[2] + Ord(w39 in Wide) + Length(Text) + Length(Short) + Integer(Any) + Trunc(Precise); // {BP:PARAM_VALUE_SHAPES}
  Handler(Tail);
end;

procedure ConstShapesStdCall(const Numbers: TIntegers5; const Wide: TWideSet; const Any: Variant; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := Numbers[4] + Ord(w39 in Wide) + Integer(Any) + Tail; // {BP:PARAM_CONST_SHAPES_STDCALL}
end;

procedure ValueShapesStdCall(Numbers: TIntegers5; Wide: TWideSet; Any: Variant; Tail: Integer); stdcall;
begin
  Touch(Tail);
  GSum := Numbers[4] + Ord(w39 in Wide) + Integer(Any) + Tail; // {BP:PARAM_VALUE_SHAPES_STDCALL}
end;

procedure References(var Changed: TR8; out Filled: TR16; const [ref] Seen: TR4; var Numbers: TIntegers5;
  var Wide: TWideSet; var Text: ShortString; Tail: Integer);
begin
  Filled.X := Changed.X;
  Filled.Z := Changed.Z;
  Touch(Tail);
  GSum := Changed.X + Filled.Z + Seen.X + Numbers[4] + Ord(w39 in Wide) + Length(Text) + Tail; // {BP:PARAM_REFERENCES}
end;

function RecordResult(Seed: Integer): TR16;
begin
  Result := Default(TR16);
  Result.X := Seed;
  Result.Z := Seed + 2;
  Touch(Seed); // {BP:PARAM_RESULT}
end;

// The fifth and sixth parameters: on the stack on both bitnesses.
procedure OnTheStack(A, B, C, D: Integer; const V: TR16; Copied: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := A + B + C + D + V.X + Copied.Z + Tail; // {BP:PARAM_STACK}
end;

{$O+}
procedure Optimized(A, B, C, D: Integer; const V: TR16; Tail: Integer);
begin
  Touch(A + B + C + D);
  GSum := V.X + V.Z + Tail; // {BP:PARAM_OPTIMIZED}
  Touch(V.Z);
end;

// More values alive across the calls than x64 has registers for: the pointer is
// stored below the frame, where the copy of a value would be.
procedure OptimizedSpill(const V: TR16; Tail: Integer);
begin
  var First := 1;
  var Second := 2;
  var Third := 3;
  for var I := 0 to 1 do begin
    Touch(I + First);
    First  := First * Second + Third;
    Second := Second xor First;
    Third  := Third + Second;
    Touch(V.X + Third);
  end;
  GSum := V.Z + First + Second + Third + Tail; // {BP:PARAM_OPTIMIZED_SPILL}
end;
{$O-}

// Two parameters, one record.
procedure SameRecord(const First, Second: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := First.X + Second.Z + Tail; // {BP:PARAM_SAME}
end;

procedure WithNested(const V: TR16; Copied: TR16; Tail: Integer);

  procedure Inner(const Mine: TR8);
  begin
    Touch(Tail);
    GSum := V.X + Copied.Z + Mine.X + Tail; // {BP:PARAM_NESTED}
  end;

var
  Local: TR8;
begin
  Local.X := 41;
  Local.Z := 43;
  Inner(Local);
end;

procedure WithCapture(const Text: string; Copied: TR16; Tail: Integer);
begin
  var Twice: TTwice :=
    function(const V: TR16; const Small: TR4; Copied2: TR16; Tail2: Integer): Integer
    begin
      Touch(Tail2);
      Result := V.X + Small.X + Copied.Z + Copied2.X + Tail + Length(Text); // {BP:PARAM_ANONYMOUS}
    end;
  var Big := Copied;
  Big.X := 51;
  var Small: TR4;
  Small.X := 61;
  Small.Z := 63;
  GSum := Twice(Big, Small, Copied, Tail);
end;

// A reference to nothing.
procedure NilReference(const V: TR16; Tail: Integer);
begin
  Touch(Tail);
  GSum := Tail; // {BP:PARAM_NIL}
end;

procedure RunShapes;
var
  Numbers:  TIntegers5;
  Small:    TBytes3;
  Pair:     TR8;
  Quad:     TR16;
  Filled:   TR16;
  Seen:     TR4;
  Nothing:  ^TR16;
  Wide:     TWideSet;
  Text:     ShortString;
  Precise:  Extended;
begin
  for var I := 0 to 4 do
    Numbers[I] := 10 * (I + 1);
  for var I := 0 to 2 do
    Small[I] := I + 5;
  Pair.X := 11;
  Pair.Z := 13;
  Quad := Default(TR16);
  Quad.X := 21;
  Quad.Y := 22;
  Quad.W := 23;
  Quad.Z := 24;
  Seen.X := 31;
  Seen.Z := 33;
  Precise := 2.5;
  Nothing := nil;
  Wide := [w3, w39];
  Text := 'short';
  var Receiver := TReceiver.Create;
  try
    ConstShapes(Numbers, Small, [w3, w39], 'short', 'seven', 1234, Receiver.Notify, Precise, 77);
    ValueShapes(Numbers, Small, [w3, w39], 'short', 'seven', 1234, Receiver.Notify, Precise, 77);
    ConstShapesStdCall(Numbers, [w3, w39], 1234, 77);
    ValueShapesStdCall(Numbers, [w3, w39], 1234, 77);
    References(Pair, Filled, Seen, Numbers, Wide, Text, 77);
    Filled := RecordResult(71);
    OnTheStack(1, 2, 3, 4, Quad, Quad, 77);
    Optimized(1, 2, 3, 4, Quad, 77);
    OptimizedSpill(Quad, 77);
    SameRecord(Quad, Quad, 77);
    Receiver.Method(Quad, 77);
    WithNested(Quad, Quad, 77);
    WithCapture('abc', Quad, 77);
    NilReference(Nothing^, 77);
  finally
    Receiver.Free;
  end;
end;

{ The variables themselves }

procedure FillManaged(out Text: string; out Ansi: AnsiString; out Numbers: TNumbers; out Intf: IInterface; out Any: Variant);
begin
  Text    := 'caller';
  UniqueString(Text);
  Ansi    := 'ansi';
  UniqueString(Ansi);
  Numbers := [7, 8, 9];
  Intf    := TInterfacedObject.Create;
  Any     := 1234;
end;

procedure Var_Simple(var XInteger: Integer; var XByte: Byte; var XInt64: Int64; var XBoolean: Boolean;
  var XChar: Char; var XSingle: Single; var XDouble: Double; var XCurrency: Currency; var XNative: NativeInt;
  var XLevel: TLevel; var XLevels: TLevels);
begin
  Touch(XByte);
  GSum := XInteger + XByte + XInt64 + Ord(XBoolean) + Ord(XChar) + Trunc(XSingle + XDouble + XCurrency) + XNative +
    Ord(XLevel) + Ord(lvHigh in XLevels);
  Touch(1); // {BP:VAR_SIMPLE}
end;

procedure Var_Larger(var XText: string; var XAnsi: AnsiString; var XPointer: PCounter; var XPair: TR8;
  var XFive: TIntegers5; var XNumbers: TNumbers; var XObject: TReceiver; var XIntf: IInterface; var XVariant: Variant);
begin
  Touch(1);
  GSum := Length(XText) + Length(XAnsi) + XPointer^ + XPair.Z + XFive[4] + XNumbers[0] + XObject.FLast +
    Ord(XIntf <> nil) + Integer(XVariant);
  Touch(1); // {BP:VAR_LARGER}
end;

procedure Out_Simple(out XInteger: Integer; out XByte: Byte; out XInt64: Int64; out XBoolean: Boolean;
  out XChar: Char; out XSingle: Single; out XDouble: Double; out XCurrency: Currency; out XNative: NativeInt;
  out XLevel: TLevel; out XLevels: TLevels);
begin
  Touch(XByte);
  GSum := XInteger + XByte + XInt64 + Ord(XBoolean) + Ord(XChar) + Trunc(XSingle + XDouble + XCurrency) + XNative +
    Ord(XLevel) + Ord(lvHigh in XLevels);
  Touch(1); // {BP:VAR_SIMPLE}
end;

procedure Out_Larger(out XText: string; out XAnsi: AnsiString; out XPointer: PCounter; out XPair: TR8;
  out XFive: TIntegers5; out XNumbers: TNumbers; out XObject: TReceiver; out XIntf: IInterface; out XVariant: Variant);
begin
  FillManaged(XText, XAnsi, XNumbers, XIntf, XVariant);
  GSum := Length(XText) + Length(XAnsi) + XPointer^ + XPair.Z + XFive[4] + XNumbers[0] + XObject.FLast +
    Ord(XIntf <> nil) + Integer(XVariant);
  Touch(1); // {BP:VAR_LARGER}
end;

procedure Ref_Simple(const [ref] XInteger: Integer; const [ref] XByte: Byte; const [ref] XInt64: Int64; const [ref] XBoolean: Boolean;
  const [ref] XChar: Char; const [ref] XSingle: Single; const [ref] XDouble: Double; const [ref] XCurrency: Currency; const [ref] XNative: NativeInt;
  const [ref] XLevel: TLevel; const [ref] XLevels: TLevels);
begin
  Touch(XByte);
  GSum := XInteger + XByte + XInt64 + Ord(XBoolean) + Ord(XChar) + Trunc(XSingle + XDouble + XCurrency) + XNative +
    Ord(XLevel) + Ord(lvHigh in XLevels);
  Touch(1); // {BP:VAR_SIMPLE}
end;

procedure Ref_Larger(const [ref] XText: string; const [ref] XAnsi: AnsiString; const [ref] XPointer: PCounter; const [ref] XPair: TR8;
  const [ref] XFive: TIntegers5; const [ref] XNumbers: TNumbers; const [ref] XObject: TReceiver; const [ref] XIntf: IInterface; const [ref] XVariant: Variant);
begin
  Touch(1);
  GSum := Length(XText) + Length(XAnsi) + XPointer^ + XPair.Z + XFive[4] + XNumbers[0] + XObject.FLast +
    Ord(XIntf <> nil) + Integer(XVariant);
  Touch(1); // {BP:VAR_LARGER}
end;

// const without [ref]: the slot is the parameter itself.
procedure Constants(const ZText: string; const ZAnsi: AnsiString; const ZPointer: PCounter; const ZNumbers: TNumbers;
  const ZObject: TReceiver; const ZIntf: IInterface; const ZOpen: array of Integer);
begin
  Touch(1);
  GSum := Length(ZText) + Length(ZAnsi) + ZPointer^ + ZNumbers[0] + ZObject.FLast + Ord(ZIntf <> nil) + ZOpen[1]; // {BP:VAR_CONSTANTS}
end;

// Pointers by value: recorded with the types the parameters above are recorded
// with, and each is its own variable.
procedure Pointers(YInteger: PCounter; YByte: PByte; YText: PText; YPair: PPair; YObject: PReceiver; const YNumbers: PNumbers);
begin
  Touch(1);
  GSum := YInteger^ + YByte^ + Length(YText^) + YPair.Z + YObject^.FLast + YNumbers^[0]; // {BP:VAR_POINTERS}
end;

procedure RunEveryKind;
begin
  GInteger  := 41;
  GByte     := 42;
  GInt64    := 43;
  GBoolean  := True;
  GChar     := 'k';
  GSingle   := 1.5;
  GDouble   := 2.5;
  GCurrency := 3.5;
  GNative   := 44;
  GLevel    := lvMiddle;
  GLevels   := [lvLow, lvHigh];
  GPointer  := @GInteger;
  GPair.X   := 11;
  GPair.Z   := 13;
  for var I := 0 to 4 do
    GFive[I] := 10 * (I + 1);
  GObject := TReceiver.Create;
  try
    GObject.FLast := 45;
    FillManaged(GText, GAnsi, GNumbers, GIntf, GVariant);
    Var_Simple(GInteger, GByte, GInt64, GBoolean, GChar, GSingle, GDouble, GCurrency, GNative, GLevel, GLevels);
    Var_Larger(GText, GAnsi, GPointer, GPair, GFive, GNumbers, GObject, GIntf, GVariant);
    Out_Simple(GInteger, GByte, GInt64, GBoolean, GChar, GSingle, GDouble, GCurrency, GNative, GLevel, GLevels);
    Out_Larger(GText, GAnsi, GPointer, GPair, GFive, GNumbers, GObject, GIntf, GVariant);
    Ref_Simple(GInteger, GByte, GInt64, GBoolean, GChar, GSingle, GDouble, GCurrency, GNative, GLevel, GLevels);
    Ref_Larger(GText, GAnsi, GPointer, GPair, GFive, GNumbers, GObject, GIntf, GVariant);
    Pointers(@GInteger, @GByte, @GText, @GPair, @GObject, @GNumbers);
    Constants(GText, GAnsi, GPointer, GNumbers, GObject, GIntf, [21, 22, 23]);
  finally
    GObject.Free;
  end;
end;

// A var parameter over nothing, and over an address no memory is at.
procedure NoVariable(var Counter: Integer; var Text: string; var Numbers: TNumbers);
begin
  if @Counter <> nil then
    Touch(1);
  if @Text <> nil then
    Touch(1);
  if @Numbers <> nil then
    Touch(1);
  GSum := 0; // {BP:VAR_NOTHING}
end;

// Counter is written here, and by the caller once this has returned.
procedure Bump(var Counter: Integer; const [ref] Pair: TR8);
begin
  Touch(1); // {BP:VAR_ARM}
  Counter := Counter + 1;
  Touch(Pair.X);
end;

// The variable is two routines up.
procedure BumpThrough(var Counter: Integer; const [ref] Pair: TR8);
begin
  Bump(Counter, Pair);
  Touch(1);
end;

// The variable is this routine's own parameter: it ends with this routine.
procedure BumpACopy(Counter: Integer);
begin
  Bump(Counter, GPair);
  Counter := Counter + 10;
  Touch(Counter);
end;

procedure BumpACallersVariable;
var
  Mine: Integer;
begin
  Mine := 100;
  Bump(Mine, GPair);
  Mine := 200;
  Touch(Mine);
  BumpThrough(Mine, GPair);
  Mine := 300;
  Touch(Mine);
end;

// Writes the stack the routines before it used.
procedure ReuseTheStack;
var
  Filler: array[0..255] of Integer;
begin
  for var I := 0 to 255 do
    Filler[I] := I;
  Touch(Filler[7]); // {BP:VAR_GONE}
end;

procedure RunLifetimes;
begin
  GInteger := 41;
  Bump(GInteger, GPair);
  GInteger := 50;
  GObject  := TReceiver.Create;
  try
    GObject.FLast := 60;
    Bump(GObject.FLast, GPair);
    GObject.FLast := 70;
    BumpACallersVariable;
    ReuseTheStack;
    BumpACopy(80);
    ReuseTheStack;
  finally
    GObject.Free;
  end;
end;

begin
  if ParamStr(1) = '-shapes' then
    RunShapes
  else if ParamStr(1) = '-var' then begin
    RunEveryKind;
    NoVariable(PCounter(nil)^, PText(nil)^, PNumbers(16)^);
    RunLifetimes;
  end
  else
    RunRecords;
end.
