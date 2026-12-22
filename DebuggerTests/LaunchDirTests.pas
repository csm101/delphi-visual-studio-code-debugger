unit LaunchDirTests;

// The working directory of a launch: the session, the launch configuration and
// the shipped adapter (LaunchDirSample.dpr says where it was started). The MCP
// tools are in McpE2ETests.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TLaunchDirTests = class
  public
    /// <summary>The program starts where it was asked to, on both
    /// bitnesses.</summary>
    [Test] procedure Session_StartsTheProgramInTheDirectory;
    /// <summary>Without one it starts where the debugger is, as it always
    /// did.</summary>
    [Test] procedure Session_WithoutOne_StartsItWhereTheDebuggerIs;
    /// <summary>A directory that does not exist is an error that names it, and
    /// leaves the session ready for another launch.</summary>
    [Test] procedure Session_AMissingDirectory_IsAnErrorThatNamesIt;
    /// <summary>`cwd` of a launch.json, with its variables.</summary>
    [Test] procedure LaunchConfig_Cwd_IsReadAndResolved;
    /// <summary>`cwd` in the launch request of the adapter.</summary>
    [Test] procedure Dap_Cwd_IsHonoured;
  end;

implementation

uses
  System.SysUtils, System.IOUtils, System.JSON, Winapi.Windows,
  DebugTarget, DebugSessionTypes, DebugSession, LaunchConfig, DapClient, TestTempDirs;

const
  STOP_TIMEOUT_MS = 30000;
  SCRATCH_PREFIX  = 'launch_dir_';
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');

type
  TOutputLog = class
  public
    Text: string;
    procedure Add(Kind: TOutputKind; const Part: string);
  end;

procedure TOutputLog.Add(Kind: TOutputKind; const Part: string);
begin
  Text := Text + Part;
end;

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function SampleExe(Is64: Boolean): string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\' + BITNESS_NAME[Is64] + '\Debug\LaunchDirSample.exe';
end;

// What the program said, run to its end.
function OutputOf(Is64: Boolean; const WorkingDir: string): string;
begin
  var Options := Default(TLaunchOptions);
  Options.ExePath    := SampleExe(Is64);
  Options.WorkingDir := WorkingDir;
  var Log := TOutputLog.Create;
  var Session := TDebugSession.Create;
  try
    Session.OnSessionOutput := Log.Add;
    Session.Launch(Options);
    var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
    while (not Session.HasExited) and (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.IsTrue(Session.HasExited, 'the program did not end');
    Result := Log.Text;
  finally
    Session.Free;
    Log.Free;
  end;
end;

procedure TLaunchDirTests.Session_StartsTheProgramInTheDirectory;
begin
  var Dir := RepoRoot + 'DebuggerTests\TestTarget';
  for var Is64 in [False, True] do
    Assert.Contains(OutputOf(Is64, Dir), 'cwd=' + Dir, BITNESS_NAME[Is64]);
end;

procedure TLaunchDirTests.Session_WithoutOne_StartsItWhereTheDebuggerIs;
begin
  for var Is64 in [False, True] do
    Assert.Contains(OutputOf(Is64, ''), 'cwd=' + GetCurrentDir, BITNESS_NAME[Is64]);
end;

procedure TLaunchDirTests.Session_AMissingDirectory_IsAnErrorThatNamesIt;
begin
  var Missing := RepoRoot + 'DebuggerTests\no such directory';
  var Options := Default(TLaunchOptions);
  Options.ExePath    := SampleExe(True);
  Options.WorkingDir := Missing;
  var Session := TDebugSession.Create;
  try
    var Message := '';
    try
      Session.Launch(Options);
    except
      on E: Exception do
        Message := E.Message;
    end;
    Assert.Contains(Message, Missing);
    Assert.AreEqual(Ord(dsNone), Ord(Session.State));
  finally
    Session.Free;
  end;
end;

procedure TLaunchDirTests.LaunchConfig_Cwd_IsReadAndResolved;
begin
  PurgeLeftoverTempDirs(SCRATCH_PREFIX);
  var Scratch := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var ConfigFile := TPath.Combine(Scratch, 'launch.json');
    TFile.WriteAllText(ConfigFile, '{ "configurations": [' +
      '{ "type": "delphi", "name": "with", "program": "a.exe", "cwd": "${workspaceFolder}/data" },' +
      '{ "type": "delphi", "name": "without", "program": "a.exe" } ] }');
    var Options: TLaunchOptions;
    var Problem: string;
    Assert.IsTrue(LoadLaunchConfig(ConfigFile, 'with', 'C:\Work', Options, Problem), Problem);
    Assert.AreEqual('C:\Work\data', StringReplace(Options.WorkingDir, '/', '\', [rfReplaceAll]));
    Assert.IsTrue(LoadLaunchConfig(ConfigFile, 'without', 'C:\Work', Options, Problem), Problem);
    Assert.AreEqual('', Options.WorkingDir);
  finally
    DeleteTempDirWithRetry(Scratch);
  end;
end;

procedure TLaunchDirTests.Dap_Cwd_IsHonoured;
begin
  var Dir := RepoRoot + 'DebuggerTests\TestTarget';
  var Missing := RepoRoot + 'DebuggerTests\no such directory';
  for var Asked in [Dir, Missing] do begin
    var Client := TDapClient.Create;
    try
      Client.Start(RepoRoot + 'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe');
      Client.Initialize.Free;
      Assert.IsTrue(Client.WaitForInitialized, 'the adapter did not initialize');
      Client.WorkingDir := Asked;
      var Exe := SampleExe(True);
      var Refusal := '';
      try
        Client.Launch(Exe, ChangeFileExt(Exe, '.map'), '', Dir, False, []).Free;
      except
        on E: EDapError do
          Refusal := E.Message;
      end;
      if Asked = Missing then begin
        Assert.Contains(Refusal, Missing);
        Continue;
      end;
      Assert.AreEqual('', Refusal);
      Client.ConfigDone.Free;
      Assert.Contains(Client.WaitForOutputContaining('cwd=', STOP_TIMEOUT_MS), 'cwd=' + Dir);
    finally
      Client.Free;
    end;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TLaunchDirTests);

end.
