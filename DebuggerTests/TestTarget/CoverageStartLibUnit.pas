unit CoverageStartLibUnit;

// A unit of CoverageStartLib.dll with an initialization section: it runs when
// the loader starts the DLL, before the entry point of the executable that
// imports it (see CoverageStartSample.dpr).

{$O-}

interface

function LibUnitValue: Integer;

implementation

var
  GLibUnitInit: Integer = 0;

function LibUnitValue: Integer;
begin
  Result := GLibUnitInit;                     // {BP:CS_LIB_UNIT_FUNC}
end;

initialization
  GLibUnitInit := 44;                         // {BP:CS_LIB_UNIT_INIT}

end.
