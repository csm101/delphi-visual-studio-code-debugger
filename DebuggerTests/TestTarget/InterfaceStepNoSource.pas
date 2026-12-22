unit InterfaceStepNoSource;

// The part of InterfaceStepSample.dpr that has no line information: a class
// that implements the interface, and a routine that begins with the very
// instructions of an interface method's adjustor stub and is not one.

{$D-,L-}

interface

uses
  InterfaceStepTypes;

type
  TSourceless = class(TInterfacedObject, IStepShape)
  public
    function RegAdd(Value: Integer): Integer;
    function StdAdd(Value: Integer): Integer; stdcall;
    function CAdd(Value: Integer): Integer; cdecl;
    function PasAdd(Value: Integer): Integer; pascal;
    function SafeAdd(Value: Integer): Integer; safecall;
    function VirtAdd(Value: Integer): Integer;
    function VirtStdAdd(Value: Integer): Integer; stdcall;
    function DynAdd(Value: Integer): Integer;
    function DynStdAdd(Value: Integer): Integer; stdcall;
    function Inherited_(Value: Integer): Integer;
    function TextOf(Value: Integer): string;
  end;

/// <summary>Adjusts its first argument and jumps to a routine that has source,
/// like an adjustor stub, but is called directly.</summary>
/// <param name="Value">Four too many.</param>
/// <returns>What GetLookalike answers.</returns>
function LooksLikeAStub(Value: NativeInt): NativeInt;

implementation

function TSourceless.RegAdd(Value: Integer): Integer;
begin
  Result := Value + 1;
end;

function TSourceless.StdAdd(Value: Integer): Integer;
begin
  Result := Value + 2;
end;

function TSourceless.CAdd(Value: Integer): Integer;
begin
  Result := Value + 3;
end;

function TSourceless.PasAdd(Value: Integer): Integer;
begin
  Result := Value + 4;
end;

function TSourceless.SafeAdd(Value: Integer): Integer;
begin
  Result := Value + 5;
end;

function TSourceless.VirtAdd(Value: Integer): Integer;
begin
  Result := Value + 6;
end;

function TSourceless.VirtStdAdd(Value: Integer): Integer;
begin
  Result := Value + 7;
end;

function TSourceless.DynAdd(Value: Integer): Integer;
begin
  Result := Value + 8;
end;

function TSourceless.DynStdAdd(Value: Integer): Integer;
begin
  Result := Value + 10;
end;

function TSourceless.Inherited_(Value: Integer): Integer;
begin
  Result := Value + 9;
end;

function TSourceless.TextOf(Value: Integer): string;
begin
  Result := 'text';
end;

function LooksLikeAStub(Value: NativeInt): NativeInt;
asm
{$IFDEF CPUX64}
  .NOFRAME
  add rcx, -4
  jmp GetLookalike
{$ELSE}
  add eax, -4
  jmp GetLookalike
{$ENDIF}
end;

end.
