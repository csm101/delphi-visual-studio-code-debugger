program CoverageAccumA;

// Fixture for a coverage session that holds SEVERAL executables
// (docs/PROFILER_COVERAGE_PLAN.md, increment 8). Three programs over four
// units stand for a project and its tests:
//
//   CoverageAccumApp   "the project under test": links all four units
//                      (CoverageAccumShared, CoverageAccumOnlyA,
//                      CoverageAccumOnlyB, CoverageAccumUnlinked). Never run by
//                      a test: it is read as a FILE, as the reference that
//                      fixes the total.
//   CoverageAccumA     a "test program": links CoverageAccumShared and
//                      CoverageAccumOnlyA, and calls SharedByBoth and
//                      SharedOnlyA.
//   CoverageAccumB     another: links CoverageAccumShared and
//                      CoverageAccumOnlyB, and calls SharedByBoth and
//                      SharedOnlyB.
//
// So one line (SharedByBoth) runs in both test programs, each has lines only
// it runs, each lacks the routine of the shared unit it does not call (the
// linker drops it), and one unit is in neither.
//
// Switches:
//   -sleep <ms>   wait that long in the middle; OnlyALate (OnlyBValue in B)
//                 runs after it. For a run that outlasts the call that
//                 started it.
//
// The program checks its own arithmetic and ends with exit code 3 when a line
// ran twice or not at all. GUI subsystem, silent.

{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows,
  CoverageAccumShared in 'CoverageAccumShared.pas',
  CoverageAccumOnlyA in 'CoverageAccumOnlyA.pas';

const
  // ((1 + 1) * 2 + 2) + 10 = 16, then 16 + 100.
  EXPECTED_SUM   = 116;
  EXIT_WRONG_SUM = 3;

function SleepMs: Cardinal;
begin
  Result := 0;
  for var I := 1 to ParamCount - 1 do
    if SameText(ParamStr(I), '-sleep') then
      Result := Cardinal(StrToIntDef(ParamStr(I + 1), 0));
end;

begin
  var Sum := SharedByBoth(1);                // {BP:CA_A_MAIN}
  Sum := SharedOnlyA(Sum) + Sum;
  Sum := OnlyAValue(Sum);
  if SleepMs > 0 then
    Sleep(SleepMs);
  Sum := OnlyALate(Sum);                     // {BP:CA_A_AFTER_SLEEP}
  if Sum <> EXPECTED_SUM then
    Halt(EXIT_WRONG_SUM);
end.
