unit CoverageAccumShared;

// A unit of "the project under test", linked by BOTH test programs of the
// accumulation fixture (CoverageAccumA.dpr, CoverageAccumB.dpr) -- each of
// which calls one routine the other does not, so the linker keeps a different
// part of this unit in each executable. The whole of it is in CoverageAccumApp.

{$O-}

interface

function SharedByBoth(Value: Integer): Integer;
function SharedOnlyA(Value: Integer): Integer;
function SharedOnlyB(Value: Integer): Integer;

implementation

function SharedByBoth(Value: Integer): Integer;
begin
  Result := Value + 1;                       // {BP:CA_SHARED_BOTH}
end;

function SharedOnlyA(Value: Integer): Integer;
begin
  Result := Value * 2;                       // {BP:CA_SHARED_A}
  if Result < 0 then
    Result := 0;                             // {BP:CA_SHARED_A_NEVER}
end;

function SharedOnlyB(Value: Integer): Integer;
begin
  Result := Value * 3;                       // {BP:CA_SHARED_B}
  if Result < 0 then
    Result := 0;                             // {BP:CA_SHARED_B_NEVER}
end;

end.
