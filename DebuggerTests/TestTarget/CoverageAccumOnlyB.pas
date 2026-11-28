unit CoverageAccumOnlyB;

// A unit of "the project under test" that only CoverageAccumB.dpr links.

{$O-}

interface

function OnlyBValue(Value: Integer): Integer;

implementation

function OnlyBValue(Value: Integer): Integer;
begin
  Result := Value + 20;                      // {BP:CA_ONLY_B}
  if Result = MaxInt then
    Result := 0;                             // {BP:CA_ONLY_B_NEVER}
end;

end.
