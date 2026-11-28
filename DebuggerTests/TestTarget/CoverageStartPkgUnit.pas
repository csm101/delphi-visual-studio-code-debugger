unit CoverageStartPkgUnit;

// The one unit of CoverageStartPkg.bpl, a runtime package CoverageStartSample.exe
// requires statically. Its initialization section runs from the executable's
// start-up, after the entry point (see CoverageStartSample.dpr).

{$O-}

interface

function PkgUnitValue: Integer;

implementation

var
  GPkgInit: Integer = 0;

function PkgUnitValue: Integer;
begin
  Result := GPkgInit;                         // {BP:CS_PKG_FUNC}
  if Result = MaxInt then
    Result := 0;                              // {BP:CS_PKG_NEVER}
end;

initialization
  GPkgInit := 22;                             // {BP:CS_PKG_INIT}

end.
