unit InterfaceStepTypes;

// The interface InterfaceStepSample.dpr is stepped through, with one method for
// each kind of adjustor stub the compiler makes.

interface

type
  IStepShape = interface
    ['{5B0B5C5E-6E0B-4C6E-9B1B-0F2E6C1D7A41}']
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

/// <summary>Has source, and is reached only through a routine without.</summary>
/// <param name="Value">Any number.</param>
/// <returns>Value plus 100.</returns>
function GetLookalike(Value: NativeInt): NativeInt;

implementation

function GetLookalike(Value: NativeInt): NativeInt;
begin
  Result := Value + 100;                    // {IS:LOOKALIKE_TARGET}
end;

end.
