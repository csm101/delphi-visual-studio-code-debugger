@echo off
rem Builds the MCP stdio server exe from MCPDebugger\, resolving the shared engine
rem units from DebuggerCore\. DCUs + exe land in MCPDebugger\Win64\Debug\.
call rsvars.bat
call "%~dp0setpaths.bat" jcl
if errorlevel 1 exit /b 1
pushd "%~dp0..\MCPDebugger"
if not exist Win64\Debug md Win64\Debug
rem The compiler options are in MCPDebugger\DelphiDebuggerMcp.cfg, which dcc64
rem reads because it sits beside the .dpr:
rem   -$R+ -$Q+  range and overflow checking, the same as the DAP adapter
rem              (VisualStudioCodeDelphiDebugger.cfg) and the test runner
rem              (RunTests.cfg): the two shipped front ends and the suite run
rem              the engine compiled one way (docs/TRAPS.md).
rem   -GD        a detailed .map so a crash/hang dump of this exe can be
rem              symbolicated (needed to name functions in a hang like F14; see
rem              MCP_LIVE_FINDINGS_TODO.md).
dcc64 %JCL_FLAGS% DelphiDebuggerMcp.dpr
set RESULT=%ERRORLEVEL%
popd
if not "%RESULT%"=="0" exit /b %RESULT%
rem The timing runtime goes beside the server: the engine looks for it there
rem first (DebuggerCore\TimingProfiler.pas), and the release takes it from there.
call "%~dp0..\ProfilerRuntime\build.bat" "%~dp0..\MCPDebugger\Win64\Debug"
set RESULT=%ERRORLEVEL%
exit /b %RESULT%
