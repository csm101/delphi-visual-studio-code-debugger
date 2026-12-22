program InterfaceStepSample;

// Calls through an interface, for a step into them (InterfaceStepTests.pas): one
// for each calling convention, a virtual, a dynamic and an inherited method, on
// an object whose interface sits near its start and on one where it sits beyond
// what a one-byte adjustment reaches; the same on a class without source; and a
// direct call to a routine that only looks like an adjustor stub. Exit code 0
// when what it computed is right, 3 otherwise.
//
// GUI subsystem: no console window (docs/TRAPS.md).

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  System.SysUtils,
  InterfaceStepTypes in 'InterfaceStepTypes.pas',
  InterfaceStepNoSource in 'InterfaceStepNoSource.pas';

const
  EXIT_WRONG = 3;

type
  TShapeBase = class(TInterfacedObject)
  public
    function Inherited_(Value: Integer): Integer;
  end;

  TShape = class(TShapeBase, IStepShape)
  public
    function RegAdd(Value: Integer): Integer;
    function StdAdd(Value: Integer): Integer; stdcall;
    function CAdd(Value: Integer): Integer; cdecl;
    function PasAdd(Value: Integer): Integer; pascal;
    function SafeAdd(Value: Integer): Integer; safecall;
    function VirtAdd(Value: Integer): Integer; virtual;
    function VirtStdAdd(Value: Integer): Integer; virtual; stdcall;
    function DynAdd(Value: Integer): Integer; dynamic;
    function DynStdAdd(Value: Integer): Integer; dynamic; stdcall;
    function TextOf(Value: Integer): string;
  end;

  TFarBase = class(TShapeBase)
  public
    Filler: array[0..99] of NativeInt;
  end;

  TFarShape = class(TFarBase, IStepShape)
  public
    function RegAdd(Value: Integer): Integer;
    function StdAdd(Value: Integer): Integer; stdcall;
    function CAdd(Value: Integer): Integer; cdecl;
    function PasAdd(Value: Integer): Integer; pascal;
    function SafeAdd(Value: Integer): Integer; safecall;
    function VirtAdd(Value: Integer): Integer; virtual;
    function VirtStdAdd(Value: Integer): Integer; virtual; stdcall;
    function DynAdd(Value: Integer): Integer; dynamic;
    function DynStdAdd(Value: Integer): Integer; dynamic; stdcall;
    function TextOf(Value: Integer): string;
  end;

var
  GSum:  Integer = 0;
  GText: string;

function TShapeBase.Inherited_(Value: Integer): Integer;
begin
  Result := Value + 9;                      // {IS:Inherited_}
end;

function TShape.RegAdd(Value: Integer): Integer;
begin
  Result := Value + 1;                      // {IS:NearRegAdd}
end;

function TShape.StdAdd(Value: Integer): Integer;
begin
  Result := Value + 2;                      // {IS:NearStdAdd}
end;

function TShape.CAdd(Value: Integer): Integer;
begin
  Result := Value + 3;                      // {IS:NearCAdd}
end;

function TShape.PasAdd(Value: Integer): Integer;
begin
  Result := Value + 4;                      // {IS:NearPasAdd}
end;

function TShape.SafeAdd(Value: Integer): Integer;
begin
  Result := Value + 5;                      // {IS:NearSafeAdd}
end;

function TShape.VirtAdd(Value: Integer): Integer;
begin
  Result := Value + 6;                      // {IS:NearVirtAdd}
end;

function TShape.VirtStdAdd(Value: Integer): Integer;
begin
  Result := Value + 7;                      // {IS:NearVirtStdAdd}
end;

function TShape.DynAdd(Value: Integer): Integer;
begin
  Result := Value + 8;                      // {IS:NearDynAdd}
end;

function TShape.DynStdAdd(Value: Integer): Integer;
begin
  Result := Value + 10;                      // {IS:NearDynStdAdd}
end;

function TShape.TextOf(Value: Integer): string;
begin
  Result := Copy('text', 1, Value);         // {IS:NearTextOf}
end;

function TFarShape.RegAdd(Value: Integer): Integer;
begin
  Result := Value + 1;                      // {IS:FarRegAdd}
end;

function TFarShape.StdAdd(Value: Integer): Integer;
begin
  Result := Value + 2;                      // {IS:FarStdAdd}
end;

function TFarShape.CAdd(Value: Integer): Integer;
begin
  Result := Value + 3;                      // {IS:FarCAdd}
end;

function TFarShape.PasAdd(Value: Integer): Integer;
begin
  Result := Value + 4;                      // {IS:FarPasAdd}
end;

function TFarShape.SafeAdd(Value: Integer): Integer;
begin
  Result := Value + 5;                      // {IS:FarSafeAdd}
end;

function TFarShape.VirtAdd(Value: Integer): Integer;
begin
  Result := Value + 6;                      // {IS:FarVirtAdd}
end;

function TFarShape.VirtStdAdd(Value: Integer): Integer;
begin
  Result := Value + 7;                      // {IS:FarVirtStdAdd}
end;

function TFarShape.DynAdd(Value: Integer): Integer;
begin
  Result := Value + 8;                      // {IS:FarDynAdd}
end;

function TFarShape.DynStdAdd(Value: Integer): Integer;
begin
  Result := Value + 10;                      // {IS:FarDynStdAdd}
end;

function TFarShape.TextOf(Value: Integer): string;
begin
  Result := Copy('text', 1, Value);         // {IS:FarTextOf}
end;

procedure Use(const Shape: IStepShape);
begin
  GSum := 0;                                // {IS:USE_FIRST}
  Inc(GSum, Shape.RegAdd(10));              // {IS:CALL_RegAdd}
  Inc(GSum, Shape.StdAdd(10));              // {IS:CALL_StdAdd}
  Inc(GSum, Shape.CAdd(10));                // {IS:CALL_CAdd}
  Inc(GSum, Shape.PasAdd(10));              // {IS:CALL_PasAdd}
  Inc(GSum, Shape.SafeAdd(10));             // {IS:CALL_SafeAdd}
  Inc(GSum, Shape.VirtAdd(10));             // {IS:CALL_VirtAdd}
  Inc(GSum, Shape.VirtStdAdd(10));          // {IS:CALL_VirtStdAdd}
  Inc(GSum, Shape.DynAdd(10));              // {IS:CALL_DynAdd}
  Inc(GSum, Shape.DynStdAdd(10));   // {IS:CALL_DynStdAdd}
  Inc(GSum, Shape.Inherited_(10));          // {IS:CALL_Inherited_}
  GText := Shape.TextOf(10);                // {IS:CALL_TextOf}
  if (GSum <> 155) or (GText <> 'text') then   // {IS:USE_LAST}
    ExitCode := EXIT_WRONG;
end;

begin
  Use(TShape.Create);                       // {IS:NEAR}
  Use(TFarShape.Create);                    // {IS:FAR}
  Use(TSourceless.Create);                  // {IS:SOURCELESS}
  GSum := LooksLikeAStub(10);               // {IS:CALL_LOOKALIKE}
  if GSum <> 106 then                       // {IS:AFTER_LOOKALIKE}
    ExitCode := EXIT_WRONG;
end.
