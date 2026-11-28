program CoverageStartSample;

// Fixture for WHEN a coverage collection starts (docs/PROFILER_COVERAGE_PLAN.md,
// increment 7; docs/DAP_DEBUGGER_ARCHITECTURE.md, "Coverage collector").
//
// A process runs code before its executable's entry point, and code of its own
// before the first statement of its main block. Which of it a collection sees
// depends on when the collection was armed, and this program has one piece of
// each kind, each on a line of its own:
//
//   CS_LIB_START      the start-up block of CoverageStartLib.dll, a DLL that
//   CS_LIB_UNIT_INIT  is NOT a package and is imported statically: the loader
//                     runs it, and the initialization of its units, before
//                     this executable's entry point. Seen only by a collection
//                     armed WITH the launch.
//   CS_PKG_INIT       the initialization of a unit of CoverageStartPkg.bpl, a
//                     runtime package this executable requires statically. The
//                     loader maps the package before the entry point, but its
//                     units are initialized from this executable's start-up:
//                     seen by a collection started at the entry stop as well.
//   CS_EXE_INIT       the initialization of a unit of the executable: the same.
//   CS_MAIN           the main block.
//
// Each piece stores a number, and the main block checks their sum (exit code 3
// when it is wrong): a probe that made one of those lines run twice, or not at
// all, changes the result of the program and not only what is recorded.
//
// Built with runtime packages (rtl and CoverageStartPkg), which is what makes
// the package a STATIC requirement; the suite's other host, TestHost.exe,
// loads its package at run time. Separate target, as every scenario that is
// not TestTarget's (docs/TRAPS.md, "Fixture design"). GUI subsystem, silent.

{$O-}

uses
  FixtureQuiet, System.SysUtils,
  CoverageStartUnit in 'CoverageStartUnit.pas',
  CoverageStartPkgUnit;

const
  EXPECTED_SUM   = 11 + 22 + 33 + 44;
  EXIT_WRONG_SUM = 3;

// Imported by name: the loader maps the DLL and runs its start-up before the
// first instruction of this program.
function LibAnswer: Integer; external 'CoverageStartLib.dll';

begin
  var Sum := ExeUnitValue + PkgUnitValue + LibAnswer;   // {BP:CS_MAIN}
  if Sum <> EXPECTED_SUM then
    Halt(EXIT_WRONG_SUM);                               // {BP:CS_MAIN_WRONG}
end.
