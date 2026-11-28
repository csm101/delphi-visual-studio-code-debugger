unit CoverageStartUnit;

// A unit of CoverageStartSample.exe with an initialization section: code of
// the executable that runs before its main block (see CoverageStartSample.dpr).

{$O-}

interface

function ExeUnitValue: Integer;

implementation

var
  GExeInit: Integer = 0;

// Never called with a value that reaches the second statement: a line that has
// code and does not run.
function ExeUnitValue: Integer;
begin
  Result := GExeInit;                         // {BP:CS_EXE_FUNC}
  if Result = MaxInt then
    Result := 0;                              // {BP:CS_EXE_NEVER}
end;

initialization
  GExeInit := 11;                             // {BP:CS_EXE_INIT}

end.
