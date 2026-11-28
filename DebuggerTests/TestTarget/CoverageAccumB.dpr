program CoverageAccumB;

// The second "test program" of the accumulation fixture: see CoverageAccumA.dpr.
// It links CoverageAccumShared and CoverageAccumOnlyB, and calls SharedByBoth
// and SharedOnlyB. GUI subsystem, silent.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows,
  CoverageAccumShared in 'CoverageAccumShared.pas',
  CoverageAccumOnlyB in 'CoverageAccumOnlyB.pas';

const
  // ((1 + 1) * 3 + 2) + 20 = 28.
  EXPECTED_SUM   = 28;
  EXIT_WRONG_SUM = 3;

function SleepMs: Cardinal;
begin
  Result := 0;
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-sleep') then
      Result := Cardinal(StrToIntDef(ParamStr(I + 1), 0));
end;

begin
  var Sum := SharedByBoth(1);                // {BP:CA_B_MAIN}
  Sum := SharedOnlyB(Sum) + Sum;
  if SleepMs > 0 then
    Sleep(SleepMs);
  Sum := OnlyBValue(Sum);                    // {BP:CA_B_AFTER_SLEEP}
  if Sum <> EXPECTED_SUM then
    Halt(EXIT_WRONG_SUM);
end.
