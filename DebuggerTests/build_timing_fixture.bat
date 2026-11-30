@echo off
rem Builds TimingSample, the fixture of routine-level timing
rem (DebuggerCore\TimingProfiler.pas, TimingProfilerTests.pas), for both
rem bitnesses, and the timing runtime it is measured with
rem (ProfilerRuntime\build.bat; the engine finds it from RunTests.exe by walking
rem up to the repository).
rem
rem Called by build_target.bat, which is the one list of fixtures; callable
rem alone while working on this fixture. Full debug info (-V -VN -VR -GD): the
rem tests name the routines the times belong to.
cd /d %~dp0
call rsvars.bat
call "%~dp0..\ProfilerRuntime\build.bat"
set PROFRT_ERR=%errorlevel%
if not exist TestTarget\Win64\Debug md TestTarget\Win64\Debug
if not exist TestTarget\Win32\Debug md TestTarget\Win32\Debug
pushd TestTarget
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug TimingSample.dpr 2>&1
set TSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug TimingSample.dpr 2>&1
set TSAMPLE32_ERR=%errorlevel%
popd
if not "%PROFRT_ERR%"=="0" exit /b %PROFRT_ERR%
if not "%TSAMPLE64_ERR%"=="0" exit /b %TSAMPLE64_ERR%
exit /b %TSAMPLE32_ERR%
