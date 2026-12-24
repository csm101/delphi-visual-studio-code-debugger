@echo off
rem Builds, for both bitnesses:
rem   InterfaceStepSample  steps into calls through an interface
rem                        (InterfaceStepTests.pas)
rem   EvalScopeSample      which declaration a name means (EvalScopeTests.pas),
rem                        with EvalScopePkg.bpl, the package it loads
rem   LaunchDirSample      the working directory of a launch (LaunchDirTests.pas)
rem   OldObjectSample      references, pointers and old-style objects
rem                        (OldObjectTests.pas)
rem   GlobalTypesSample    variables of every kind of declared type
rem                        (GlobalTypesTests.pas)
rem
rem EvalScopeSample, OldObjectSample and GlobalTypesSample are built a second time into RsmOnly as a program built with
rem `dcc -GD -VR` is: a .map and a .rsm, no TD32. Its DCUs go there too.
rem
rem Called by build_target.bat, which is the one list of fixtures; callable
rem alone while working on these.
cd /d %~dp0
call rsvars.bat
pushd TestTarget
set EVALFIX_ERR=0
set VCLNS=-NSSystem;Winapi;System.Win;Vcl;Vcl.Imaging;Data
for %%B in (32 64) do (
  if not exist Win%%B\Debug md Win%%B\Debug
  if not exist Win%%B\RsmOnly md Win%%B\RsmOnly
  dcc%%B -$O- -V -VN -VR -GD -E.\Win%%B\Debug -NU.\Win%%B\Debug InterfaceStepSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -$O- -V -VN -VR -GD -E.\Win%%B\Debug -NU.\Win%%B\Debug LaunchDirSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -$O- -V -VN -VR -GD -E.\Win%%B\Debug -NU.\Win%%B\Debug -LE.\Win%%B\Debug -LN.\Win%%B\Debug EvalScopePkg.dpk 2>&1 || set EVALFIX_ERR=1
  dcc%%B -$O- -V -VN -VR -GD -E.\Win%%B\Debug -NU.\Win%%B\Debug EvalScopeSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -B -$O- -VR -GD -E.\Win%%B\RsmOnly -NU.\Win%%B\RsmOnly EvalScopeSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -$O- -V -VN -VR -GD -E.\Win%%B\Debug -NU.\Win%%B\Debug OldObjectSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -B -$O- -VR -GD -E.\Win%%B\RsmOnly -NU.\Win%%B\RsmOnly OldObjectSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -$O- -V -VN -VR -GD "%VCLNS%" -E.\Win%%B\Debug -NU.\Win%%B\Debug GlobalTypesSample.dpr 2>&1 || set EVALFIX_ERR=1
  dcc%%B -B -$O- -VR -GD "%VCLNS%" -E.\Win%%B\RsmOnly -NU.\Win%%B\RsmOnly GlobalTypesSample.dpr 2>&1 || set EVALFIX_ERR=1
)
popd
exit /b %EVALFIX_ERR%
