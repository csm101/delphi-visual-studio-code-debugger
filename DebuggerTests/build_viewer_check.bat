@echo off
rem Builds ViewerCheck.exe: the reference profiler viewer's own data layer
rem (net-android-debugger-profiler\gui\src\uSessionStore.pas) compiled against
rem a session database of this debugger. See ViewerCheck\ViewerCheck.dpr.
rem
rem The reference repository is looked for in NAP_PROFILER_ROOT, else beside
rem this one. When it is not there, nothing is built and this exits 0: the
rem test that needs it says so and passes on the schema comparison alone.
rem Its sources are only READ: DCUs and the executable go to
rem ViewerCheck\Win64\Debug.

cd /d %~dp0
call rsvars.bat

set NAP_ROOT=%NAP_PROFILER_ROOT%
if "%NAP_ROOT%"=="" set NAP_ROOT=%~dp0..\..\net-android-debugger-profiler
if not exist "%NAP_ROOT%\gui\src\uSessionStore.pas" (
  echo ViewerCheck skipped: no reference profiler at %NAP_ROOT%
  exit /b 0
)

if not exist ViewerCheck\Win64\Debug md ViewerCheck\Win64\Debug
pushd ViewerCheck
dcc64 -NSSystem;Winapi;System.Win;Data;FireDAC -E.\Win64\Debug -NU.\Win64\Debug -U"%NAP_ROOT%\gui\src" ViewerCheck.dpr 2>&1
set RESULT=%errorlevel%
popd
exit /b %RESULT%
