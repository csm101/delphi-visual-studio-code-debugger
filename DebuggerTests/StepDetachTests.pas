unit StepDetachTests;

// A clean detach that comes while a step is running (docs/KNOWN_UNKNOWNS.md
// until 2026-11-29: "A clean detach while a step runs may leave the stepping
// thread's trap flag"; mechanism in docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Detaching").
//
// A range step over single-steps the instructions of its line: between two of
// its single steps the thread runs with the trap flag set. A detach then has to
// clear the flag while the thread cannot run, and to wait for a single step
// the thread has already raised; otherwise the single step reaches the
// detached program, which dies of an exception nobody handles ($80000004).
//
// Fixture: SamplingSample.exe -steploop / -stepcallee, attached to with
// killOnDetach false; the program ends by itself after the detach and checks
// what it computed (exit code 0).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TStepDetachTests = class
  public
    // A step over of a line that is a loop on one line single-steps for
    // seconds. The detach comes in the middle of it, with and without a
    // thread of the program that keeps the stepping thread suspended most of
    // the time (then its single step stays to come long after the detach
    // drained the queue). Both bitnesses; the program must end with code 0.
    [Test] procedure Detach_WhileAStepOverSingleStepsALongLine_TheProgramEndsNormally;
    // A step over of a line that calls a routine running two seconds: the step
    // waits at the return address with no trap flag set. The detach takes the
    // step's one-shot back; the program must end with code 0.
    [Test] procedure Detach_WhileAStepOverRunsThroughALongCallee_TheProgramEndsNormally;
  end;

implementation

uses
  System.SysUtils, System.Classes, System.IOUtils, Winapi.Windows,
  DebugTarget, DebugSessionTypes, DebugSession;

const
  SAMPLE_NAME   = 'SamplingSample';
  SAMPLE_SOURCE = 'SamplingSample.dpr';
  STOP_TIMEOUT_MS = 30000;
  STEP_RUNS_MS  = 400;
  END_TIMEOUT_MS = 30000;

type
  TBinary = record
    Caption: string;
    Exe:     string;
    Root:    string;
    Is64:    Boolean;
  end;

var
  GOutputs: Integer = 0;

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function BinaryOf(Is64: Boolean): TBinary;
begin
  Result := Default(TBinary);
  Result.Root := RepoRoot + 'DebuggerTests\TestTarget\';
  var Dir := 'Win32';
  if Is64 then
    Dir := 'Win64';
  Result.Exe := Result.Root + Dir + '\Debug\' + SAMPLE_NAME + '.exe';
  Result.Caption := SAMPLE_NAME + ' ' + Dir;
  Result.Is64 := Is64;
end;

function MarkerLine(const Binary: TBinary; const Marker: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Binary.Root + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{BP:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail(Format('marker %s not found in %s', [Marker, SAMPLE_SOURCE]));
end;

// The program runs undebugged, its standard output and error in a file: after
// the detach nobody receives its OutputDebugString.
function StartProgram(const Binary: TBinary; const Args: string; out Info: TProcessInformation;
  out OutputPath: string): Boolean;
begin
  OutputPath := TPath.Combine(TPath.GetTempPath, Format('StepDetach-%d-%d.txt',
    [GetCurrentProcessId, AtomicIncrement(GOutputs)]));
  var Inheritable := Default(TSecurityAttributes);
  Inheritable.nLength := SizeOf(Inheritable);
  Inheritable.bInheritHandle := True;
  var Output := CreateFile(PChar(OutputPath), GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_DELETE, @Inheritable,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Output = INVALID_HANDLE_VALUE then
    Exit(False);
  try
    var Startup := Default(TStartupInfo);
    Startup.cb := SizeOf(Startup);
    Startup.dwFlags := STARTF_USESTDHANDLES;
    Startup.hStdOutput := Output;
    Startup.hStdError := Output;
    var CmdLine := '"' + Binary.Exe + '" ' + Args;
    UniqueString(CmdLine);
    Result := CreateProcess(nil, PChar(CmdLine), nil, nil, True, 0, nil, nil, Startup, Info);
  finally
    CloseHandle(Output);
  end;
  if Result then
    CloseHandle(Info.hThread);
end;

function WhatItWrote(const OutputPath: string): string;
begin
  Result := '';
  try
    if FileExists(OutputPath) then
      Result := TFile.ReadAllText(OutputPath, TEncoding.ANSI).Trim;
  except
    on E: Exception do
      Result := '(unreadable: ' + E.Message + ')';
  end;
  if Result <> '' then
    Result := '; it wrote: ' + Copy(Result, 1, 400);
end;

procedure PumpUntilStopped(Session: TDebugSession);
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

procedure PumpFor(Session: TDebugSession; Milliseconds: Cardinal);
begin
  var Deadline := GetTickCount64 + Milliseconds;
  while (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

function CurrentLine(Session: TDebugSession): Integer;
begin
  var Fn, SrcFile: string;
  Result := 0;
  Session.GetCurrentLocation(Fn, SrcFile, Result);
end;

const
  THREAD_SUSPEND_RESUME = $0002;

function OpenThread(dwDesiredAccess: DWORD; bInheritHandle: BOOL; dwThreadId: DWORD): THandle;
  stdcall; external kernel32 name 'OpenThread';

// Attaches to the program, stops at From, steps onto the line after it, starts
// a step over of THAT line, lets it run, detaches, and waits for the program to
// end. '' when it ended with code 0; the problem otherwise.
//
// HoldTheThread: the test itself suspends the stepping thread before the step
// starts and resumes it only after the detach, as another party of the
// program would (a watchdog, a crash reporter taking a snapshot). The step
// arms the trap flag on a thread that cannot run its instruction: at the
// detach the flag is set and no single step has been raised. Without it the
// detach usually finds the single step raised already (in the queue, where the
// drain reads it) and only now and then the flag armed and the instruction
// not yet run (2 attempts of 8, measured in the engine log).
function DetachDuringAStep(const Binary: TBinary; const Args, From: string; HoldTheThread: Boolean): string;
begin
  Result := '';
  var Info: TProcessInformation;
  var OutputPath: string;
  var Caption := Binary.Caption + ' ' + Args;
  if HoldTheThread then
    Caption := Caption + ' (thread held by another party)';
  if not StartProgram(Binary, Args, Info, OutputPath) then
    Exit(Caption + ': CreateProcess failed');
  var Held: THandle := 0;
  try
    var Session := TDebugSession.Create;
    try
      var Opts := Default(TAttachOptions);
      Opts.ProgramPath := Binary.Exe;
      Opts.MapPath     := ChangeFileExt(Binary.Exe, '.map');
      Opts.RsmPath     := ChangeFileExt(Binary.Exe, '.rsm');
      Opts.SourceRoot  := Binary.Root;
      Opts.ExceptionFilters    := Default(TExceptionFilters);
      Opts.ExceptionFiltersSet := True;
      // Set before the attach: planted while the attach's events are read,
      // before the program (which waits for a debugger) goes on.
      var FromLine := MarkerLine(Binary, From);
      var Spec := Default(TBpLineSpec);
      Spec.Line := FromLine;
      Session.SetBreakpoints(SAMPLE_SOURCE, [Spec]);
      Session.Attach(Info.dwProcessId, False, Opts);
      PumpUntilStopped(Session);
      if (Session.State <> dsStopped) or (CurrentLine(Session) <> FromLine) then
        Exit(Format('%s: did not stop at line %d (state %d, line %d)', [Caption, FromLine, Ord(Session.State),
          CurrentLine(Session)]));
      Session.RemoveAllBreakpoints;
      Session.StepOver;
      PumpUntilStopped(Session);
      if (Session.State <> dsStopped) or (CurrentLine(Session) <> FromLine + 1) then
        Exit(Format('%s: the first step did not land on line %d (state %d, line %d)', [Caption, FromLine + 1,
          Ord(Session.State), CurrentLine(Session)]));
      if HoldTheThread then begin
        Held := OpenThread(THREAD_SUSPEND_RESUME, False, Session.GetStoppedThreadId);
        if (Held = 0) or (SuspendThread(Held) = DWORD(-1)) then
          Exit(Format('%s: the stopped thread could not be suspended (error %d)', [Caption, GetLastError]));
      end;
      Session.StepOver;
      PumpFor(Session, STEP_RUNS_MS);
      if Session.State <> dsRunning then
        Exit(Format('%s: the step over line %d was not running when the detach came (state %d, line %d): ' +
          'the test exercised nothing', [Caption, FromLine + 1, Ord(Session.State), CurrentLine(Session)]));
      Session.Detach;
    finally
      Session.Free;
    end;
    if Held <> 0 then
      ResumeThread(Held);
    if WaitForSingleObject(Info.hProcess, END_TIMEOUT_MS) <> WAIT_OBJECT_0 then
      Exit(Format('%s: the detached program did not end', [Caption]));
    var ExitCode: DWORD := 0;
    GetExitCodeProcess(Info.hProcess, ExitCode);
    if ExitCode <> 0 then
      Result := Format('%s: the program detached during a step ended with code %d ($%x)', [Caption,
        Integer(ExitCode), ExitCode]) + WhatItWrote(OutputPath);
  finally
    if Held <> 0 then
      CloseHandle(Held);
    if WaitForSingleObject(Info.hProcess, 0) <> WAIT_OBJECT_0 then begin
      TerminateProcess(Info.hProcess, 9);
      WaitForSingleObject(Info.hProcess, 5000);
    end;
    CloseHandle(Info.hProcess);
    System.SysUtils.DeleteFile(OutputPath);
  end;
end;

procedure CheckAll(const Problems: TArray<string>);
begin
  var Text := '';
  for var Problem in Problems do
    if Problem <> '' then
      Text := Text + Problem + sLineBreak;
  if Text <> '' then
    Assert.Fail(Text.Trim);
end;

{ TStepDetachTests }

procedure TStepDetachTests.Detach_WhileAStepOverSingleStepsALongLine_TheProgramEndsNormally;
// Negative control (the trap flag left alone at the detach, as before
// 2026-11-29): the held runs fail on both bitnesses, every time, with "External
// exception 80000004" and exit code 1; the plain runs pass (the single step is
// in the queue by the time the drain reads it).
begin
  var Problems: TArray<string> := nil;
  for var Is64 in [False, True] do
    for var Hold in [False, True] do
      Problems := Problems + [DetachDuringAStep(BinaryOf(Is64), '-steploop', 'SS_STEP_LOOP_FROM', Hold)];
  CheckAll(Problems);
end;

procedure TStepDetachTests.Detach_WhileAStepOverRunsThroughALongCallee_TheProgramEndsNormally;
// No trap flag is armed while the callee runs: this guards the one-shot of the
// step, which the detach takes back with every other byte; it passes with the
// trap-flag rule taken away as well.
begin
  var Problems: TArray<string> := nil;
  for var Is64 in [False, True] do
    Problems := Problems + [DetachDuringAStep(BinaryOf(Is64), '-stepcallee', 'SS_STEP_CALLEE_FROM', False)];
  CheckAll(Problems);
end;

initialization
  TDUnitX.RegisterTestFixture(TStepDetachTests);

end.
