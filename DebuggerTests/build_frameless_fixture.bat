@echo off
rem Builds FramelessStackSample, the fixture of the stop-time call stack of a
rem 32-bit target (DebuggerCore\WinDebuggerX86.pas, X86CallStackTests.pas), for
rem both bitnesses.
rem
rem Called by build_target.bat, which is the one list of fixtures; callable
rem alone while working on this fixture. Full debug info (-V -VN -VR -GD): the
rem tests place source breakpoints in it, name the frames of its stack and read
rem the locals of each.
cd /d %~dp0
call rsvars.bat
if not exist TestTarget\Win64\Debug md TestTarget\Win64\Debug
if not exist TestTarget\Win32\Debug md TestTarget\Win32\Debug
pushd TestTarget
dcc64 -$O- -V -VN -VR -GD -E.\Win64\Debug -NU.\Win64\Debug FramelessStackSample.dpr 2>&1
set FRAMELESS64_ERR=%errorlevel%
dcc32 -$O- -V -VN -VR -GD -E.\Win32\Debug -NU.\Win32\Debug FramelessStackSample.dpr 2>&1
set FRAMELESS32_ERR=%errorlevel%
popd
if not "%FRAMELESS64_ERR%"=="0" exit /b %FRAMELESS64_ERR%
exit /b %FRAMELESS32_ERR%
