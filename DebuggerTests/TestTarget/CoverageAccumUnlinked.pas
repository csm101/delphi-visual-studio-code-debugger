unit CoverageAccumUnlinked;

// A unit of "the project under test" that NEITHER test program links: only
// CoverageAccumApp does. Without a reference its lines do not exist for a
// session that measured the two test programs; with CoverageAccumApp.exe as
// the reference they are lines that did not run.

{$O-}

interface

function UnlinkedValue(Value: Integer): Integer;
function UnlinkedOther(Value: Integer): Integer;

implementation

function UnlinkedValue(Value: Integer): Integer;
begin
  Result := Value + 1000;                    // {BP:CA_UNLINKED}
end;

function UnlinkedOther(Value: Integer): Integer;
begin
  Result := Value - 1;
  if Result < 0 then
    Result := 0;
end;

end.
