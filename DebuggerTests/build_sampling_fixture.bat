@echo off
rem Builds SamplingSample, the fixture of the sampling profiler
rem (DebuggerCore\SamplingProfiler.pas, SamplingTests.pas) and of a detach
rem during a step (StepDetachTests.pas), with SamplingPkg.bpl, the package it
rem loads and unloads, for both bitnesses.
rem
rem Called by build_target.bat, which is the one list of fixtures; callable
rem alone while working on this fixture. Full debug info (-V -VN -VR -GD): the
rem tests place source breakpoints in it and name the routines samples land in.
rem The package goes beside the executable (-LE/-LN in the same directory),
rem where LoadPackage looks.
cd /d %~dp0
call rsvars.bat
if not exist TestTarget\Win64\Debug md TestTarget\Win64\Debug
if not exist TestTarget\Win32\Debug md TestTarget\Win32\Debug
pushd TestTarget
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug -LE.\Win64\Debug -LN.\Win64\Debug SamplingPkg.dpk 2>&1
set SSPKG64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug -LE.\Win32\Debug -LN.\Win32\Debug SamplingPkg.dpk 2>&1
set SSPKG32_ERR=%errorlevel%
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug SamplingSample.dpr 2>&1
set SSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug SamplingSample.dpr 2>&1
set SSAMPLE32_ERR=%errorlevel%
popd
if not "%SSPKG64_ERR%"=="0" exit /b %SSPKG64_ERR%
if not "%SSPKG32_ERR%"=="0" exit /b %SSPKG32_ERR%
if not "%SSAMPLE64_ERR%"=="0" exit /b %SSAMPLE64_ERR%
exit /b %SSAMPLE32_ERR%
