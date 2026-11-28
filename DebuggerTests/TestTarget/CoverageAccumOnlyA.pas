unit CoverageAccumOnlyA;

// A unit of "the project under test" that only CoverageAccumA.dpr links.
// OnlyALate runs after the program's optional sleep: a collection that was
// read before the program ended has not seen it.

{$O-}

interface

function OnlyAValue(Value: Integer): Integer;
function OnlyALate(Value: Integer): Integer;

implementation

function OnlyAValue(Value: Integer): Integer;
begin
  Result := Value + 10;                      // {BP:CA_ONLY_A}
end;

function OnlyALate(Value: Integer): Integer;
begin
  Result := Value + 100;                     // {BP:CA_ONLY_A_LATE}
end;

end.
