@echo off
rem Builds SampleWalkSample, the fixture of the sampling stack walkers
rem (DebuggerCore\SampleWalk.pas, SampleWalkTests.pas), for both bitnesses.
rem
rem Called by build_target.bat, which is the one list of fixtures; callable
rem alone while working on this fixture. Full debug info (-V -VN -VR -GD): the
rem tests place source breakpoints in it and name the frames they walk.
cd /d %~dp0
call rsvars.bat
if not exist TestTarget\Win64\Debug md TestTarget\Win64\Debug
if not exist TestTarget\Win32\Debug md TestTarget\Win32\Debug
pushd TestTarget
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug SampleWalkSample.dpr 2>&1
set SWSAMPLE64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug SampleWalkSample.dpr 2>&1
set SWSAMPLE32_ERR=%errorlevel%
popd
if not "%SWSAMPLE64_ERR%"=="0" exit /b %SWSAMPLE64_ERR%
exit /b %SWSAMPLE32_ERR%
