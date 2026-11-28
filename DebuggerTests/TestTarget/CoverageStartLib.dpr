library CoverageStartLib;

// A DLL that is NOT a package, imported statically by CoverageStartSample.exe:
// the loader runs its start-up -- the initialization of its units, then the
// block at the end of this file -- before the executable's entry point. A
// coverage collection sees those lines only when it was armed with the launch
// (see CoverageStartSample.dpr).
//
// It links its own run-time library and no System.SysUtils: nothing here can
// fail, and a library cannot carry the quiet unit anyway (its host does).

{$O-}

uses
  CoverageStartLibUnit in 'CoverageStartLibUnit.pas';

var
  GLibStart: Integer = 0;

function LibAnswer: Integer;
begin
  Result := GLibStart + LibUnitValue;         // {BP:CS_LIB_FUNC}
end;

exports
  LibAnswer;

begin
  GLibStart := 33;                            // {BP:CS_LIB_START}
end.
