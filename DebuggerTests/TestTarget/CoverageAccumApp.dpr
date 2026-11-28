program CoverageAccumApp;

// "The project under test" of the accumulation fixture: see CoverageAccumA.dpr.
// It links every unit of the project and calls every routine, so its line
// tables are the whole project. No test runs it: it is read as a file, as the
// reference of a coverage session. GUI subsystem, silent.

{$O-}

uses
  FixtureQuiet, System.SysUtils,
  CoverageAccumShared in 'CoverageAccumShared.pas',
  CoverageAccumOnlyA in 'CoverageAccumOnlyA.pas',
  CoverageAccumOnlyB in 'CoverageAccumOnlyB.pas',
  CoverageAccumUnlinked in 'CoverageAccumUnlinked.pas';

begin
  var Sum := SharedByBoth(1) + SharedOnlyA(2) + SharedOnlyB(3);
  Sum := Sum + OnlyAValue(Sum) + OnlyALate(Sum) + OnlyBValue(Sum);
  Sum := Sum + UnlinkedValue(Sum) + UnlinkedOther(Sum);
  if Sum = 0 then
    Halt(1);
end.
