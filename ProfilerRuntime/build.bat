@echo off
rem Builds the timing runtime for both bitnesses (docs\DAP_DEBUGGER_ARCHITECTURE.md,
rem "Routine timing"):
rem   Win64\Debug\DelphiProfRt64.dll   (dcc64)
rem   Win32\Debug\DelphiProfRt32.dll   (dcc32)
rem and, for every directory named on the command line, copies both there:
rem the engine looks for them beside the program that hosts it (the MCP server,
rem the test runner, a DevTools probe).
rem
rem Usage: build.bat [dir ...]
rem
rem Optimised, no debug information, no range or overflow checks: the code runs
rem on every timed call of the program being measured and must not raise.

setlocal
cd /d %~dp0
call rsvars.bat
if not exist Win64\Debug md Win64\Debug
if not exist Win32\Debug md Win32\Debug
set FLAGS=-$O+ -$R- -$Q- -$D- -$L- -$Y- -$C- -$W- -NSSystem;Winapi
dcc64 DelphiProfRt64.dpr -E.\Win64\Debug -NU.\Win64\Debug %FLAGS% 2>&1
if errorlevel 1 exit /b 1
dcc32 DelphiProfRt32.dpr -E.\Win32\Debug -NU.\Win32\Debug %FLAGS% 2>&1
if errorlevel 1 exit /b 1
:copy
if "%~1"=="" exit /b 0
if not exist "%~1" md "%~1"
copy /y Win64\Debug\DelphiProfRt64.dll "%~1\" >nul
if errorlevel 1 exit /b 1
copy /y Win32\Debug\DelphiProfRt32.dll "%~1\" >nul
if errorlevel 1 exit /b 1
shift
goto copy
