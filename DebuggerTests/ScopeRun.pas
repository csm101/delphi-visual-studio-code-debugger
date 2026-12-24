unit ScopeRun;

// One session on one build of an evaluation fixture, for the tests that compare
// many expressions at one stop (EvalScopeTests, OldObjectTests, ...).

interface

uses
  DebugSessionTypes, DebugSession;

type
  /// <summary>With every kind of debug information; a .map and a .rsm alone; the
  /// executable of the first with its TD32 alone; that of the second with its .map.</summary>
  TBuild = (bFull, bRsmOnly, bTd32Only, bMapOnly);

  /// <summary>A session on one build of a fixture. Problems are collected, so that
  /// one run reports every wrong answer.</summary>
  TScopeRun = class
  private
    FCaption:  string;
    FBuild:    TBuild;
    FSession:  TDebugSession;
    FProblems: string;
    FOwnDir:   string;   // of a build that is copied
    procedure Pump;
  public
    constructor Create(const SampleName: string; Is64: Boolean; Build: TBuild; const Args: string = '');
    destructor Destroy; override;
    /// <summary>Runs to the line with <c>{BP:Marker}</c>; to the second of several
    /// with <c>Marker#2</c>.</summary>
    procedure RunTo(const SourceName, Marker: string);
    /// <summary>The value without the hexadecimal echo or the address, or the reason in angle brackets.</summary>
    function  Value(const Expr: string): string;
    /// <summary>Notes a problem when the value is another.</summary>
    procedure Expect(const Expr, Wanted: string);
    /// <summary>Notes a problem when there is a value, or another reason.</summary>
    procedure ExpectRefusal(const Expr, Fragment: string);
    /// <summary>Notes the problem when the condition is false.</summary>
    procedure Check(Condition: Boolean; const Problem: string);
    /// <summary>The row of a local, or one whose value says that there is none.</summary>
    function  Local(const Name: string): TSessionVariable;
    /// <summary>What an object's `fields` node holds.</summary>
    function  FieldRows(const Instance: TSessionVariable): TArray<TSessionVariable>;
    /// <summary>What was noted, one line each.</summary>
    property Problems: string read FProblems;
    /// <summary>The build it runs.</summary>
    property Build: TBuild read FBuild;
    /// <summary>The session itself.</summary>
    property Session: TDebugSession read FSession;
  end;

  /// <summary>What a test does with each build.</summary>
  TScopeCheck = reference to procedure(Run: TScopeRun);

const
  /// <summary>The platform folder of a fixture, by whether it is 64-bit.</summary>
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');

/// <summary>A value without the number behind an integer or the address behind a string.</summary>
function WithoutEcho(const Text: string): string;

/// <summary>Runs the test on both bitnesses of the given builds and fails with every problem noted.</summary>
procedure OnEveryBuild(const SampleName: string; const Builds: array of TBuild; const Args: string; const Test: TScopeCheck);

implementation

uses
  System.SysUtils, System.Classes, System.IOUtils, Winapi.Windows,
  DUnitX.TestFramework, DebugTarget, ExceptionRules, TestTempDirs;

const
  STOP_TIMEOUT_MS = 30000;
  BUILD_DIR: array[TBuild] of string = ('Debug', 'RsmOnly', 'Debug', 'RsmOnly');
  BUILD_NAME: array[TBuild] of string = ('Debug', 'RsmOnly', 'Td32Only', 'MapOnly');

function TargetDir: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\TestTarget\');
end;

constructor TScopeRun.Create(const SampleName: string; Is64: Boolean; Build: TBuild; const Args: string);
begin
  inherited Create;
  FBuild   := Build;
  FCaption := BITNESS_NAME[Is64] + ' ' + BUILD_NAME[Build];
  var Options := Default(TLaunchOptions);
  Options.ExePath             := TargetDir + BITNESS_NAME[Is64] + '\' + BUILD_DIR[Build] + '\' + SampleName + '.exe';
  Options.MapPath             := ChangeFileExt(Options.ExePath, '.map');
  Options.RsmPath             := ChangeFileExt(Options.ExePath, '.rsm');
  Options.SourceRoot          := TargetDir;
  Options.Args                := Args;
  Options.StopAtEntry         := True;
  Options.ExceptionFilters    := Default(TExceptionFilters);
  Options.ExceptionFiltersSet := True;
  Assert.IsTrue(FileExists(Options.ExePath), 'fixture missing at ' + Options.ExePath + ' -- run build_and_run.bat');
  if Build in [bTd32Only, bMapOnly] then begin
    FOwnDir := MakeTestScratchDir('onebuild_');
    var Copied := FOwnDir + '\' + SampleName + '.exe';
    TFile.Copy(Options.ExePath, Copied);
    Options.ExePath := Copied;
    Options.RsmPath := '';
    var Map := Options.MapPath;
    Options.MapPath := '';
    if Build = bMapOnly then begin
      Options.MapPath := ChangeFileExt(Copied, '.map');
      TFile.Copy(Map, Options.MapPath);
    end;
  end;
  FSession := TDebugSession.Create;
  FSession.Launch(Options);
  Pump;
end;

destructor TScopeRun.Destroy;
begin
  if (FSession <> nil) and not FSession.HasExited then
    FSession.Terminate;
  FSession.Free;
  if FOwnDir <> '' then
    DeleteTempDirWithRetry(FOwnDir);
  inherited;
end;

procedure TScopeRun.Pump;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (FSession.State <> dsStopped) and (not FSession.HasExited) and (GetTickCount64 < Deadline) do
    FSession.Pump;
end;

procedure TScopeRun.RunTo(const SourceName, Marker: string);
begin
  var Name   := Marker;
  var Wanted := 1;
  if Marker.Contains('#') then begin
    Name   := Marker.Substring(0, Marker.IndexOf('#'));
    Wanted := StrToInt(Marker.Substring(Marker.IndexOf('#') + 1));
  end;
  var Spec := Default(TBpLineSpec);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SourceName);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{BP:' + Name + '}') then begin
        Dec(Wanted);
        if Wanted = 0 then
          Spec.Line := I + 1;
      end;
  finally
    Lines.Free;
  end;
  Assert.IsTrue(Spec.Line > 0, 'marker not found: ' + Marker);
  FSession.SetBreakpoints(SourceName, [Spec]);
  FSession.ContinueExecution;
  Pump;
  Assert.AreEqual(Ord(dsStopped), Ord(FSession.State), FCaption + ': did not reach ' + Marker);
  // What is said meanwhile is UnknownType_IsRefusedWithTheReason's subject.
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while FSession.DebugInfo.AreSymbolsStillLoading and (GetTickCount64 < Deadline) do
    Sleep(1);
end;

// A value without the number behind an integer or the address behind a string.
function WithoutEcho(const Text: string): string;
begin
  Result := Text;
  for var Echo in ['  (0x', ' (@0x'] do
    if Result.Contains(Echo) then
      Result := Result.Substring(0, Result.IndexOf(Echo));
  Result := Result.TrimRight;
end;

function TScopeRun.Value(const Expr: string): string;
begin
  var Got := FSession.EvaluateForFrame(Expr, 0);
  if not Got.Success then
    Exit('<' + Got.ErrorText + '>');
  Result := WithoutEcho(Got.Value);
end;

procedure TScopeRun.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + FCaption + ': ' + Problem + #10;
end;

procedure TScopeRun.Expect(const Expr, Wanted: string);
begin
  var Got := Value(Expr);
  Check(Got = Wanted, Format('%s reads %s, expected %s', [Expr, Got, Wanted]));
end;

procedure TScopeRun.ExpectRefusal(const Expr, Fragment: string);
begin
  var Got := FSession.EvaluateForFrame(Expr, 0);
  Check(not Got.Success, Format('%s has the value %s', [Expr, Got.Value]));
  Check(Got.ErrorText.Contains(Fragment), Format('%s is refused with "%s", expected "%s"', [Expr, Got.ErrorText, Fragment]));
end;

function TScopeRun.Local(const Name: string): TSessionVariable;
begin
  for var Candidate in FSession.GetLocals do
    if SameText(Candidate.Name, Name) then
      Exit(Candidate);
  Result := Default(TSessionVariable);
  Result.Value := '<not among the locals>';
end;

function TScopeRun.FieldRows(const Instance: TSessionVariable): TArray<TSessionVariable>;
begin
  for var Group in FSession.GetChildren(Instance.Handle) do
    if SameText(Group.Name, 'fields') then
      Exit(FSession.GetChildren(Group.Handle));
  Check(False, Format('no fields in %s: %s (type "%s", kind %d)', [Instance.Name, Instance.Value, Instance.TypeName,
    Ord(Instance.Kind)]));
  Result := nil;
end;

procedure OnEveryBuild(const SampleName: string; const Builds: array of TBuild; const Args: string; const Test: TScopeCheck);
begin
  var Problems := '';
  for var Is64 in [False, True] do
    for var Build in Builds do begin
      var Run := TScopeRun.Create(SampleName, Is64, Build, Args);
      try
        Test(Run);
        Problems := Problems + Run.Problems;
      finally
        Run.Free;
      end;
    end;
  Assert.AreEqual('', Problems);
end;

end.
