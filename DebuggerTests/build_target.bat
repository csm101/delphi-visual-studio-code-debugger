@echo off
cd /d %~dp0
call rsvars.bat
if not exist TestTarget\Win64\Debug md TestTarget\Win64\Debug
pushd TestTarget
dcc64 TestTarget.dpr 2>&1
set TT_ERR=%errorlevel%
rem Plain DLL built WITHOUT debug info (no -V/-VR/-VN, debug switches off) so
rem the adapter sees a module it has no symbols for. Output beside TestTarget.exe
rem so a relative LoadLibrary finds it.
dcc64 -$D- -$L- -$Y- -E.\Win64\Debug -NU.\Win64\Debug NoDebugLib.dpr 2>&1
set DLL_ERR=%errorlevel%
rem The same DLL for Win32: StepLandingSample imports it statically, on both
rem bitnesses, as a callee without line info.
if not exist Win32\Debug md Win32\Debug
dcc32 -$D- -$L- -$Y- -E.\Win32\Debug -NU.\Win32\Debug NoDebugLib.dpr 2>&1
set DLL32_ERR=%errorlevel%
rem No-debug EXE (no -V/-VR/-VN): a blind main module for the "no debug info" diagnostic.
dcc64 -$D- -$L- -$Y- -E.\Win64\Debug -NU.\Win64\Debug NoDebugExe.dpr 2>&1
set EXE_ERR=%errorlevel%
rem MAP-ONLY target: a detailed MAP (-GD) with publics and line numbers, and NO
rem embedded debug info (no -V, no -VR/-VN). That is the realistic release-build
rem shape, and the only one where the debugger has an ADDRESS for a global but no
rem TYPE -- which is where a fixed-width read folds the neighbouring variables
rem into the value. Built for both bitnesses because the defect is not
rem architecture specific.
dcc64 -$O- -GD -E.\Win64\Debug -NU.\Win64\Debug MapOnlyGlobals.dpr 2>&1
set MAPONLY64_ERR=%errorlevel%
if not exist Win32\Debug md Win32\Debug
dcc32 -$O- -GD -E.\Win32\Debug -NU.\Win32\Debug MapOnlyGlobals.dpr 2>&1
set MAPONLY32_ERR=%errorlevel%
rem MAP-only again, with more than 4 MB of .text in front of MapOnlyBigTextTarget
rem (GitHub issue #12: past the preferred base, the detailed map's unit offsets
rem used to corrupt the MAP segment table). The filler is include-generated, so
rem each build takes a few seconds.
dcc64 -$O- -GD -E.\Win64\Debug -NU.\Win64\Debug MapOnlyBigText.dpr 2>&1
set MAPBIG64_ERR=%errorlevel%
dcc32 -$O- -GD -E.\Win32\Debug -NU.\Win32\Debug MapOnlyBigText.dpr 2>&1
set MAPBIG32_ERR=%errorlevel%
rem Nested-enum fixture: embedded TD32 (-V) so the tests can read how the
rem compiler records a class-nested type versus a unit-level or routine-local
rem one. Separate target on purpose -- adding declarations to TestTarget shifts
rem the RSM per-unit import indices and has broken unrelated tests before.
dcc64 -$O- -V -VN -E.\Win64\Debug -NU.\Win64\Debug NestedEnumSample.dpr 2>&1
set NESTED64_ERR=%errorlevel%
dcc32 -$O- -V -VN -E.\Win32\Debug -NU.\Win32\Debug NestedEnumSample.dpr 2>&1
set NESTED32_ERR=%errorlevel%
rem No-source-stop fixture: faults inside the RTL (-rtl) or inside kernel32 (-os)
rem so a stop can be observed where the top frame has no source to open. Used to
rem settle, by measurement rather than assumption, whether VS Code opens the
rem Disassembly View by itself and whether our placeholder source suppresses it
rem (see docs/KNOWN_UNKNOWNS.md). Separate target for the usual reason: adding
rem scenarios to TestTarget shifts RSM import indices and marker ordering.
dcc64 -$O- -V -VN -E.\Win64\Debug -NU.\Win64\Debug NoSourceStop.dpr 2>&1
set NOSRC64_ERR=%errorlevel%
dcc32 -$O- -V -VN -E.\Win32\Debug -NU.\Win32\Debug NoSourceStop.dpr 2>&1
set NOSRC32_ERR=%errorlevel%
rem Instruction-stepping fixture: a multi-instruction line, a plain call, a
rem recursive call, a `rep movsb` over 64 KB and a watched write inside a call
rem (docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 1). Full debug info (-V -VN -VR -GD)
rem because the tests place source breakpoints in it and read stop locations.
rem Both bitnesses: instruction stepping is where x86 and x64 differ most.
rem Separate target for the usual reason -- adding scenarios to TestTarget
rem shifts RSM import indices and marker ordering.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug InstructionStepSample.dpr 2>&1
set INSTR64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug InstructionStepSample.dpr 2>&1
set INSTR32_ERR=%errorlevel%
rem Long-string fixture: every string kind the value readers decode, longer than
rem their default limit (MCP maxStringLength, read_memory beyond 4096 bytes).
rem Separate target for the usual reason -- adding scenarios to TestTarget
rem shifts RSM import indices and marker ordering.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug LongStringSample.dpr 2>&1
set LONGSTR64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug LongStringSample.dpr 2>&1
set LONGSTR32_ERR=%errorlevel%
rem Call-result fixture: functions returning a string, a Variant and an
rem interface that share a reference with a global, to prove the debugger
rem releases what its synthetic calls return. Separate target, same reason.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CallResultSample.dpr 2>&1
set CALLRES64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CallResultSample.dpr 2>&1
set CALLRES32_ERR=%errorlevel%
rem Parameter-passing fixture: records of many sizes, arrays, sets, short
rem strings, Variants by const and by value under every convention, to prove a
rem parameter passed by reference is read through its pointer. Separate target,
rem same reason.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug ParameterSample.dpr 2>&1
set PARAM64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug ParameterSample.dpr 2>&1
set PARAM32_ERR=%errorlevel%
rem Routine-analysis fixture: the shapes a control-flow decode has to get right
rem (both dcc32 `case` table forms, try..finally, try..except with and without
rem `on`, nested routines, an anonymous method, a routine that ends in a call, a
rem frameless leaf, hand-written asm with a table, a one-line loop). Read as a
rem file by the static tests and single-stepped by the dynamic one
rem (docs/PROFILER_COVERAGE_PLAN.md increment 4). Both bitnesses: the tables and
rem the exception data are different formats on each. Separate target, same
rem reason as above.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug AnalysisSample.dpr 2>&1
set ANALYSIS64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug AnalysisSample.dpr 2>&1
set ANALYSIS32_ERR=%errorlevel%
rem Breakpoint-placement fixture: the shapes where "one address per line" is the
rem wrong answer or where two breakpoint records share an address (a `finally`
rem block run plainly and by an exception, an implicit finally, a `for` line, a
rem loop inside a finally, `Exit` through a finally, nested finallys, an
rem anonymous method, `begin` plus the first statement). Both bitnesses: dcc64
rem emits a finally block twice and dcc32 once. Separate target, same reason as
rem above.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug BreakpointSample.dpr 2>&1
set BPSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug BreakpointSample.dpr 2>&1
set BPSAMPLE32_ERR=%errorlevel%
rem The DLL BreakpointSample loads with -lib: a FIXED image base and no dynamic
rem base (set in its source), so that reserving that address makes the loader
rem relocate it after its load event. Beside BreakpointSample.exe, which loads
rem it by name.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug BreakpointSampleLib.dpr 2>&1
set BPLIB64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug BreakpointSampleLib.dpr 2>&1
set BPLIB32_ERR=%errorlevel%
rem A host with a FIXED image base high in the address space (set in its
rem source), which loads the same DLL without taking its address first: the DLL
rem is then mapped BELOW the executable, on both bitnesses and in every run.
rem For what the debugger does with an address under the main image's base.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug LowModuleSample.dpr 2>&1
set LOWMOD64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug LowModuleSample.dpr 2>&1
set LOWMOD32_ERR=%errorlevel%
rem Line-probe fixture: a program that keeps its OWN record of which marked
rem lines ran, so that what the one-shot probes recorded can be compared with it
rem line for line; a long run of never-executed lines for two threads to meet
rem on; the program's own `int 3`; and the scenarios that load TestPackage.bpl
rem twice and BreakpointSampleLib.dll off its base (both are beside it: built by
rem build_package.bat and just above). Both bitnesses. Separate target, same
rem reason as above.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug ProfilerSample.dpr 2>&1
set PROFSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug ProfilerSample.dpr 2>&1
set PROFSAMPLE32_ERR=%errorlevel%
rem Counting-probe fixture: a program that keeps its OWN counters and a digest of
rem what it computed, through loops, a case, nested routines, recursion,
rem exceptions raised below a call that ends a line or a routine, faults in
rem displaced instructions, a procedure variable, threads, TestPackage.bpl
rem loaded twice and an in-process stack trace. With a counting probe on every
rem line it must compute the same. Both bitnesses; TestPackage.bpl is beside it.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CountingSample.dpr 2>&1
set COUNTSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CountingSample.dpr 2>&1
set COUNTSAMPLE32_ERR=%errorlevel%
rem Step-landing fixture: the shapes where the landing of a step that starts on
rem a breakpoint decides the line (lines of one instruction, a line that starts
rem with a call to a frameless routine, a first instruction that faults, a loop,
rem an import thunk, threads through one conditional breakpoint). Both
rem bitnesses; separate target for the usual reason.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug StepLandingSample.dpr 2>&1
set STEPLAND64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug StepLandingSample.dpr 2>&1
set STEPLAND32_ERR=%errorlevel%
rem Steps into a module whose symbols are still being read (PendingStepTests):
rem a program that loads a DLL at run time and calls it at once, by a procedure
rem address, an interface and a virtual method; the DLL calls a second one
rem through its import table. Both bitnesses: the thunks and the adjustor stubs
rem differ. Separate target, same reason as above.
set PENDSTEP_ERR=0
for %%P in (PendingStepInner PendingStepLib PendingStepSample) do (
  dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug %%P.dpr 2>&1 || set PENDSTEP_ERR=1
  dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug %%P.dpr 2>&1 || set PENDSTEP_ERR=1
)
rem Breakpoint-byte fixture: what happens to a breakpoint's byte while one thread
rem runs the instruction under it (threads through one conditional breakpoint,
rem a rep instruction, the cost of a pass with idle threads). Both bitnesses.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug BreakpointByteSample.dpr 2>&1
set BPBYTE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug BreakpointByteSample.dpr 2>&1
set BPBYTE32_ERR=%errorlevel%
rem Coverage start-up fixture: an executable built WITH RUNTIME PACKAGES that
rem statically requires CoverageStartPkg.bpl and statically imports
rem CoverageStartLib.dll, a DLL that is not a package. Each has code that runs
rem before the main block (unit initializations, the DLL's start-up), which is
rem what tells a collection armed with the launch from one started at the entry
rem stop (docs/PROFILER_COVERAGE_PLAN.md increment 7). Package first (the
rem executable links against its .dcp), then the DLL, then the executable; all
rem three beside each other, where the loader looks. Both bitnesses.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug -LE.\Win64\Debug -LN.\Win64\Debug CoverageStartPkg.dpk 2>&1
set COVPKG64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug -LE.\Win32\Debug -LN.\Win32\Debug CoverageStartPkg.dpk 2>&1
set COVPKG32_ERR=%errorlevel%
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CoverageStartLib.dpr 2>&1
set COVLIB64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CoverageStartLib.dpr 2>&1
set COVLIB32_ERR=%errorlevel%
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug -U.\Win64\Debug -LUrtl;CoverageStartPkg CoverageStartSample.dpr 2>&1
set COVSTART64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug -U.\Win32\Debug -LUrtl;CoverageStartPkg CoverageStartSample.dpr 2>&1
set COVSTART32_ERR=%errorlevel%
rem Accumulation fixture: three programs over four units that stand for a
rem project and its tests (CoverageAccumA.dpr says how). CoverageAccumA and
rem CoverageAccumB are "test programs" that share a unit and each link one the
rem other does not; CoverageAccumApp links all of them plus a unit neither test
rem program links, and is only ever read as a file: the reference of a coverage
rem session (docs/PROFILER_COVERAGE_PLAN.md increment 8). Both bitnesses.
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CoverageAccumA.dpr 2>&1
set COVACCA64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CoverageAccumA.dpr 2>&1
set COVACCA32_ERR=%errorlevel%
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CoverageAccumB.dpr 2>&1
set COVACCB64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CoverageAccumB.dpr 2>&1
set COVACCB32_ERR=%errorlevel%
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug CoverageAccumApp.dpr 2>&1
set COVACCAPP64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug CoverageAccumApp.dpr 2>&1
set COVACCAPP32_ERR=%errorlevel%
rem Stdio fixtures: a CONSOLE-subsystem debuggee and its GUI twin, both writing
rem through their standard handles (StdioSampleCore.pas). The console one is the
rem only console fixture, on purpose: a console child receives its parent's
rem standard handles, and the parent here is the DAP / MCP server, whose stdio is
rem the protocol channel (docs/TRAPS.md). Options in each fixture's own .cfg.
dcc64 StdioConsoleSample.dpr 2>&1
set STDIOCON_ERR=%errorlevel%
dcc64 StdioGuiSample.dpr 2>&1
set STDIOGUI_ERR=%errorlevel%
rem Quiet-failure fixtures (FixtureQuietTests): programs that fail on purpose --
rem an unhandled exception, a run-time error, a fault with no handler -- and are
rem run WITHOUT a debugger, to prove each failure is written and never shown in
rem a dialog. GUI and console, with and without System.SysUtils (FixtureQuiet and
rem FixtureQuietNoSysUtils), both bitnesses. No debug info: nothing debugs them.
dcc64 -$O- -E.\Win64\Debug -NU.\Win64\Debug QuietFailGui.dpr 2>&1
set QUIETGUI64_ERR=%errorlevel%
dcc32 -$O- -E.\Win32\Debug -NU.\Win32\Debug QuietFailGui.dpr 2>&1
set QUIETGUI32_ERR=%errorlevel%
dcc64 -$O- -E.\Win64\Debug -NU.\Win64\Debug QuietFailConsole.dpr 2>&1
set QUIETCON64_ERR=%errorlevel%
dcc32 -$O- -E.\Win32\Debug -NU.\Win32\Debug QuietFailConsole.dpr 2>&1
set QUIETCON32_ERR=%errorlevel%
dcc64 -$O- -E.\Win64\Debug -NU.\Win64\Debug QuietFailNoSysUtilsGui.dpr 2>&1
set QUIETNSGUI64_ERR=%errorlevel%
dcc32 -$O- -E.\Win32\Debug -NU.\Win32\Debug QuietFailNoSysUtilsGui.dpr 2>&1
set QUIETNSGUI32_ERR=%errorlevel%
dcc64 -$O- -E.\Win64\Debug -NU.\Win64\Debug QuietFailNoSysUtilsConsole.dpr 2>&1
set QUIETNSCON64_ERR=%errorlevel%
dcc32 -$O- -E.\Win32\Debug -NU.\Win32\Debug QuietFailNoSysUtilsConsole.dpr 2>&1
set QUIETNSCON32_ERR=%errorlevel%
rem External-TDS target (-VT): debug info in a standalone .tds, no embedded .debug.
dcc64 -$O- -VT -VN -E.\Win64\Debug -NU.\Win64\Debug TdsSample.dpr 2>&1
set TDS_ERR=%errorlevel%
rem 32-bit build of the SAME sources, for the Win32 target-support tests.
rem TestTarget.cfg hardcodes -E/-NU to Win64\Debug; dcc reads the .cfg first and
rem the command line second, and for -E/-NU the last occurrence wins, so these
rem overrides redirect the output without forking the .cfg -- a forked .cfg is
rem exactly the duplicate that goes stale unnoticed.
if not exist Win32\Debug md Win32\Debug
dcc32 -E.\Win32\Debug -NU.\Win32\Debug TestTarget.dpr 2>&1
set TT32_ERR=%errorlevel%
popd
rem Exception-step debuggee, both bitnesses. It lives in DevTools\Fixtures (see
rem build_and_run.bat) and is built by its own script because it needs full
rem debug info; built here too so `build_target.bat` alone leaves every test
rem debuggee present.
call "%~dp0..\DevTools\build_exc_fixture.bat"
set EXCFIX_ERR=%errorlevel%
rem Sampling-walker fixture: call chains the tests know by heart (recursion,
rem leaves without a frame, finally and except, callbacks from the RTL and the
rem OS, threads parked in the kernel, an area single-stepped through) and a
rem thread that never stops running. Both bitnesses, by its own script so that
rem it can be rebuilt alone; separate target for the usual reason.
call "%~dp0build_samplewalk_fixture.bat"
set SWSAMPLE_ERR=%errorlevel%
rem Call-stack fixture for a 32-bit target: a call chain that alternates
rem routines with a frame (same-named locals, different values) and routines
rem dcc32 gives none, so that a caller the saved-EBP links step over is a named
rem routine a test asks for. Both bitnesses (the 64-bit stack is what the
rem 32-bit one is compared with), by its own script so that it can be rebuilt
rem alone; separate target for the usual reason.
call "%~dp0build_frameless_fixture.bat"
set FRAMELESS_ERR=%errorlevel%
rem Sampling-profiler fixture: two busy routines in a known ratio, a spinning
rem thread, a blocked one and one the program suspends, a stop line, a thread
rem and a package that come and go, and a step a detach interrupts. Both
rem bitnesses, with its package, by its own script; separate target for the
rem usual reason.
call "%~dp0build_sampling_fixture.bat"
set SAMPLING_ERR=%errorlevel%
rem Routine-timing fixture and the timing runtime: build_timing_fixture.bat.
call "%~dp0build_timing_fixture.bat"
set TIMING_ERR=%errorlevel%
rem What a name means, steps through an interface, the working directory of a
rem launch: build_eval_fixtures.bat.
call "%~dp0build_eval_fixtures.bat"
set EVALFIX_ERR=%errorlevel%
if not "%TT_ERR%"=="0" exit /b %TT_ERR%
if not "%SAMPLING_ERR%"=="0" exit /b %SAMPLING_ERR%
if not "%TIMING_ERR%"=="0" exit /b %TIMING_ERR%
if not "%EVALFIX_ERR%"=="0" exit /b %EVALFIX_ERR%
if not "%EXCFIX_ERR%"=="0" exit /b %EXCFIX_ERR%
if not "%SWSAMPLE_ERR%"=="0" exit /b %SWSAMPLE_ERR%
if not "%FRAMELESS_ERR%"=="0" exit /b %FRAMELESS_ERR%
if not "%DLL_ERR%"=="0" exit /b %DLL_ERR%
if not "%DLL32_ERR%"=="0" exit /b %DLL32_ERR%
if not "%EXE_ERR%"=="0" exit /b %EXE_ERR%
if not "%TDS_ERR%"=="0" exit /b %TDS_ERR%
if not "%MAPONLY64_ERR%"=="0" exit /b %MAPONLY64_ERR%
if not "%MAPONLY32_ERR%"=="0" exit /b %MAPONLY32_ERR%
if not "%MAPBIG64_ERR%"=="0" exit /b %MAPBIG64_ERR%
if not "%MAPBIG32_ERR%"=="0" exit /b %MAPBIG32_ERR%
if not "%NESTED64_ERR%"=="0" exit /b %NESTED64_ERR%
if not "%NESTED32_ERR%"=="0" exit /b %NESTED32_ERR%
if not "%NOSRC64_ERR%"=="0" exit /b %NOSRC64_ERR%
if not "%NOSRC32_ERR%"=="0" exit /b %NOSRC32_ERR%
if not "%INSTR64_ERR%"=="0" exit /b %INSTR64_ERR%
if not "%INSTR32_ERR%"=="0" exit /b %INSTR32_ERR%
if not "%LONGSTR64_ERR%"=="0" exit /b %LONGSTR64_ERR%
if not "%LONGSTR32_ERR%"=="0" exit /b %LONGSTR32_ERR%
if not "%CALLRES64_ERR%"=="0" exit /b %CALLRES64_ERR%
if not "%CALLRES32_ERR%"=="0" exit /b %CALLRES32_ERR%
if not "%PARAM64_ERR%"=="0" exit /b %PARAM64_ERR%
if not "%PARAM32_ERR%"=="0" exit /b %PARAM32_ERR%
if not "%ANALYSIS64_ERR%"=="0" exit /b %ANALYSIS64_ERR%
if not "%ANALYSIS32_ERR%"=="0" exit /b %ANALYSIS32_ERR%
if not "%BPSAMPLE64_ERR%"=="0" exit /b %BPSAMPLE64_ERR%
if not "%BPSAMPLE32_ERR%"=="0" exit /b %BPSAMPLE32_ERR%
if not "%BPLIB64_ERR%"=="0" exit /b %BPLIB64_ERR%
if not "%BPLIB32_ERR%"=="0" exit /b %BPLIB32_ERR%
if not "%LOWMOD64_ERR%"=="0" exit /b %LOWMOD64_ERR%
if not "%LOWMOD32_ERR%"=="0" exit /b %LOWMOD32_ERR%
if not "%PROFSAMPLE64_ERR%"=="0" exit /b %PROFSAMPLE64_ERR%
if not "%PROFSAMPLE32_ERR%"=="0" exit /b %PROFSAMPLE32_ERR%
if not "%COUNTSAMPLE64_ERR%"=="0" exit /b %COUNTSAMPLE64_ERR%
if not "%COUNTSAMPLE32_ERR%"=="0" exit /b %COUNTSAMPLE32_ERR%
if not "%STEPLAND64_ERR%"=="0" exit /b %STEPLAND64_ERR%
if not "%STEPLAND32_ERR%"=="0" exit /b %STEPLAND32_ERR%
if not "%PENDSTEP_ERR%"=="0" exit /b %PENDSTEP_ERR%
if not "%BPBYTE64_ERR%"=="0" exit /b %BPBYTE64_ERR%
if not "%BPBYTE32_ERR%"=="0" exit /b %BPBYTE32_ERR%
if not "%COVPKG64_ERR%"=="0" exit /b %COVPKG64_ERR%
if not "%COVPKG32_ERR%"=="0" exit /b %COVPKG32_ERR%
if not "%COVLIB64_ERR%"=="0" exit /b %COVLIB64_ERR%
if not "%COVLIB32_ERR%"=="0" exit /b %COVLIB32_ERR%
if not "%COVSTART64_ERR%"=="0" exit /b %COVSTART64_ERR%
if not "%COVSTART32_ERR%"=="0" exit /b %COVSTART32_ERR%
if not "%COVACCA64_ERR%"=="0" exit /b %COVACCA64_ERR%
if not "%COVACCA32_ERR%"=="0" exit /b %COVACCA32_ERR%
if not "%COVACCB64_ERR%"=="0" exit /b %COVACCB64_ERR%
if not "%COVACCB32_ERR%"=="0" exit /b %COVACCB32_ERR%
if not "%COVACCAPP64_ERR%"=="0" exit /b %COVACCAPP64_ERR%
if not "%COVACCAPP32_ERR%"=="0" exit /b %COVACCAPP32_ERR%
if not "%STDIOCON_ERR%"=="0" exit /b %STDIOCON_ERR%
if not "%STDIOGUI_ERR%"=="0" exit /b %STDIOGUI_ERR%
if not "%QUIETGUI64_ERR%"=="0" exit /b %QUIETGUI64_ERR%
if not "%QUIETGUI32_ERR%"=="0" exit /b %QUIETGUI32_ERR%
if not "%QUIETCON64_ERR%"=="0" exit /b %QUIETCON64_ERR%
if not "%QUIETCON32_ERR%"=="0" exit /b %QUIETCON32_ERR%
if not "%QUIETNSGUI64_ERR%"=="0" exit /b %QUIETNSGUI64_ERR%
if not "%QUIETNSGUI32_ERR%"=="0" exit /b %QUIETNSGUI32_ERR%
if not "%QUIETNSCON64_ERR%"=="0" exit /b %QUIETNSCON64_ERR%
if not "%QUIETNSCON32_ERR%"=="0" exit /b %QUIETNSCON32_ERR%
exit /b %TT32_ERR%
