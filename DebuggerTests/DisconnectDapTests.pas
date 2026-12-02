unit DisconnectDapTests;

// DAP `disconnect` and its `terminateDebuggee` argument (docs/TEST_CATALOG.md,
// "AY"). The adapter declares supportTerminateDebuggee and honours the
// argument: true ends the process, an attached one too; false leaves it
// running, a launched one too; absent, the DAP convention decides (a launched
// process ends, an attached one is left running). Before the field test the
// argument was ignored and only the convention applied.
//
// ProfilerSample with -wait-detach: in the middle of its run the program waits
// until no debugger is attached any more, then runs to its last line, writes
// its record (-out) and exits with 0. A process that was ended has no record
// -- TerminateProcess leaves exit code 0 too, so the record is the proof.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TDisconnectDapTests = class
  private
    FScratch: string;
    procedure LaunchedThenDisconnected(Is64: Boolean; const TerminateDebuggee: string);
    procedure AttachedThenDisconnected(Is64: Boolean; const TerminateDebuggee: string);
  public
    [Setup] procedure Setup;
    [TearDown] procedure TearDown;
    // The capability is declared: without it VS Code strips the argument.
    [Test] procedure Initialize_DeclaresSupportTerminateDebuggee;
    // Launched, no argument: the convention -- the process ends.
    [Test] procedure Launched_DisconnectWithoutTheArgument_EndsTheProcess;
    // Launched, terminateDebuggee: false -- the process is let go and runs to
    // its end by itself. Before: ended.
    [Test] procedure Launched_DisconnectTerminateDebuggeeFalse_LeavesItRunning;
    // Attached (killOnDetach false), terminateDebuggee: true -- the process
    // ends. Before: left running.
    [Test] procedure Attached_DisconnectTerminateDebuggeeTrue_EndsTheProcess;
    // Attached (killOnDetach false), no argument: the convention -- left running.
    [Test] procedure Attached_DisconnectWithoutTheArgument_LeavesItRunning;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.IOUtils, System.JSON,
  DapClient, TestTempDirs;

const
  SAMPLE_SOURCE = 'ProfilerSample.dpr';
  MARKER        = 'PS_MAIN_FIRST';
  // No argument at all in the disconnect request.
  ABSENT = '';
  END_TIMEOUT_MS = 30000;

function RepoRoot: string;
begin
  // RunTests.exe lives in <repo>\DebuggerTests\Win64\Debug\
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function Bits(Is64: Boolean): string;
begin
  Result := 'Win32';
  if Is64 then
    Result := 'Win64';
end;

function SampleFile(Is64: Boolean; const Extension: string): string;
begin
  Result := TargetDir + Bits(Is64) + '\Debug\ProfilerSample' + Extension;
end;

function AdapterExe: string;
begin
  Result := RepoRoot + 'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe';
end;

function Disconnect(Client: TDapClient; const TerminateDebuggee: string): TJSONObject;
begin
  if TerminateDebuggee = ABSENT then
    Result := Client.Disconnect
  else
    Result := Client.DisconnectWith(SameText(TerminateDebuggee, 'true'));
end;

// Waits for the process to end. True when it ended normally AND ran to its
// last line (its record exists); False when it was ended (no record) or is
// still running after the time.
function RanToItsEnd(Process: THandle; const Record_: string; out Detail: string): Boolean;
begin
  var Ended := WaitForSingleObject(Process, END_TIMEOUT_MS) = WAIT_OBJECT_0;
  var ExitCode: DWORD := DWORD(-1);
  if Ended then
    GetExitCodeProcess(Process, ExitCode);
  Detail := Format('ended=%s exitCode=%d record=%s', [BoolToStr(Ended, True), Integer(ExitCode),
    BoolToStr(FileExists(Record_), True)]);
  Result := Ended and (ExitCode = 0) and FileExists(Record_);
end;

// True when the process ended within a few seconds without its record.
function WasEnded(Process: THandle; const Record_: string; out Detail: string): Boolean;
begin
  var Ended := WaitForSingleObject(Process, 10000) = WAIT_OBJECT_0;
  Detail := Format('ended=%s record=%s', [BoolToStr(Ended, True), BoolToStr(FileExists(Record_), True)]);
  Result := Ended and not FileExists(Record_);
end;

procedure StopAtTheMarker(Client: TDapClient; const Caption: string);
begin
  var Stopped := Client.WaitForStopped(30000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''), Caption + ': no stop at ' + MARKER);
  finally
    Stopped.Free;
  end;
end;

procedure EndAndClose(var Process: THandle);
begin
  if Process = 0 then
    Exit;
  if WaitForSingleObject(Process, 0) <> WAIT_OBJECT_0 then begin
    TerminateProcess(Process, 9);
    WaitForSingleObject(Process, 5000);
  end;
  CloseHandle(Process);
  Process := 0;
end;

{ TDisconnectDapTests }

procedure TDisconnectDapTests.Setup;
begin
  FScratch := MakeTestScratchDir('disconnect');
end;

procedure TDisconnectDapTests.TearDown;
begin
  DeleteTempDirWithRetry(FScratch);
end;

procedure TDisconnectDapTests.Initialize_DeclaresSupportTerminateDebuggee;
begin
  var Client := TDapClient.Create;
  try
    Client.Start(AdapterExe);
    var Caps := Client.Initialize;
    try
      Assert.IsTrue(Caps.GetValue<Boolean>('supportTerminateDebuggee', False),
        'initialize does not declare supportTerminateDebuggee: ' + Caps.ToJSON);
    finally
      Caps.Free;
    end;
  finally
    Client.Stop;
    Client.Free;
  end;
end;

procedure TDisconnectDapTests.LaunchedThenDisconnected(Is64: Boolean; const TerminateDebuggee: string);
begin
  var Caption := Format('%s launched, terminateDebuggee=%s', [Bits(Is64), TerminateDebuggee]);
  var Record_ := TPath.Combine(FScratch, 'launched_' + Bits(Is64) + '.txt');
  var Process: THandle := 0;
  var Client := TDapClient.Create;
  try
    try
      Client.Start(AdapterExe);
      Client.Initialize.Free;
      Assert.IsTrue(Client.WaitForInitialized, Caption + ': the adapter did not initialize');
      Client.SetBreakpoints(TargetDir + SAMPLE_SOURCE, [FindBpLine(TargetDir + SAMPLE_SOURCE, MARKER)]).Free;
      Client.SetExceptionBreakpoints([]).Free;
      Client.Launch(SampleFile(Is64, '.exe'), SampleFile(Is64, '.map'), SampleFile(Is64, '.rsm'), TargetDir, False,
        ['-wait-detach', '-out', Record_]).Free;
      Client.ConfigDone.Free;
      StopAtTheMarker(Client, Caption);
      var Pid := ChildProcessIdOf(Client.AdapterProcessId, 'ProfilerSample.exe');
      Process := OpenProcess(SYNCHRONIZE or PROCESS_QUERY_INFORMATION or PROCESS_TERMINATE, False, Pid);
      Assert.IsTrue(Process <> 0, Format('%s: the launched process (pid %d) cannot be opened', [Caption, Pid]));
      Disconnect(Client, TerminateDebuggee).Free;
    finally
      Client.Stop;
      Client.Free;
    end;
    var Detail: string;
    if TerminateDebuggee = 'false' then
      Assert.IsTrue(RanToItsEnd(Process, Record_, Detail), Caption + ': the program was not let go: ' + Detail)
    else
      Assert.IsTrue(WasEnded(Process, Record_, Detail), Caption + ': the program was not ended: ' + Detail);
  finally
    EndAndClose(Process);
  end;
end;

procedure TDisconnectDapTests.AttachedThenDisconnected(Is64: Boolean; const TerminateDebuggee: string);
begin
  var Caption := Format('%s attached, terminateDebuggee=%s', [Bits(Is64), TerminateDebuggee]);
  var Record_ := TPath.Combine(FScratch, 'attached_' + Bits(Is64) + '.txt');
  var SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  var PI := Default(TProcessInformation);
  var CmdLine := Format('"%s" -wait-debugger -wait-detach -out "%s"', [SampleFile(Is64, '.exe'), Record_]);
  UniqueString(CmdLine);
  Assert.IsTrue(CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, SI, PI),
    Caption + ': the fixture did not start');
  CloseHandle(PI.hThread);
  var Process := PI.hProcess;
  try
    var Client := TDapClient.Create;
    try
      Client.Start(AdapterExe);
      Client.Initialize.Free;
      Assert.IsTrue(Client.WaitForInitialized, Caption + ': the adapter did not initialize');
      Client.SetBreakpoints(TargetDir + SAMPLE_SOURCE, [FindBpLine(TargetDir + SAMPLE_SOURCE, MARKER)]).Free;
      Client.SetExceptionBreakpoints([]).Free;
      Client.Attach(PI.dwProcessId, SampleFile(Is64, '.exe'), SampleFile(Is64, '.map'), SampleFile(Is64, '.rsm'),
        TargetDir, False).Free;
      Client.ConfigDone.Free;
      StopAtTheMarker(Client, Caption);
      Disconnect(Client, TerminateDebuggee).Free;
    finally
      Client.Stop;
      Client.Free;
    end;
    var Detail: string;
    if TerminateDebuggee = 'true' then
      Assert.IsTrue(WasEnded(Process, Record_, Detail), Caption + ': the program was not ended: ' + Detail)
    else
      Assert.IsTrue(RanToItsEnd(Process, Record_, Detail), Caption + ': the program was not let go: ' + Detail);
  finally
    EndAndClose(Process);
  end;
end;

procedure TDisconnectDapTests.Launched_DisconnectWithoutTheArgument_EndsTheProcess;
begin
  for var Is64 in [True, False] do
    LaunchedThenDisconnected(Is64, ABSENT);
end;

procedure TDisconnectDapTests.Launched_DisconnectTerminateDebuggeeFalse_LeavesItRunning;
begin
  for var Is64 in [True, False] do
    LaunchedThenDisconnected(Is64, 'false');
end;

procedure TDisconnectDapTests.Attached_DisconnectTerminateDebuggeeTrue_EndsTheProcess;
begin
  for var Is64 in [True, False] do
    AttachedThenDisconnected(Is64, 'true');
end;

procedure TDisconnectDapTests.Attached_DisconnectWithoutTheArgument_LeavesItRunning;
begin
  for var Is64 in [True, False] do
    AttachedThenDisconnected(Is64, ABSENT);
end;

initialization
  TDUnitX.RegisterTestFixture(TDisconnectDapTests);

end.
