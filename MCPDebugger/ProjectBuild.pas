unit ProjectBuild;

// Compiles a .dproj or .groupproj with MSBuild and the right Delphi, in the
// background: a large application takes minutes, and the server goes on
// answering meanwhile.
//
// Always with DCC_UseMSBuildExternally, the IDE's option for an external
// MSBuild: the compiler's options go into a file. A library path of a couple of
// hundred directories, which the targets repeat four times, does not fit on a
// Windows command line otherwise, and the build fails before compiling
// anything.
//
// No other property is forced. A property given to one build only leaves units
// compiled with it, and units compiled without it, behind for the next one.

interface

uses
  System.SysUtils, DelphiInstallations, ChildProcess;

type
  /// <summary>What to build.</summary>
  TBuildRequest = record
    ProjectFile: string;
    Installation: TDelphiInstallation;
    /// <summary>Empty for the project's default.</summary>
    Platform: string;
    /// <summary>Empty for the project's default.</summary>
    Config: string;
    /// <summary>Compile every unit again instead of the changed ones.</summary>
    Rebuild: Boolean;
  end;

  /// <summary>One message of the compiler or of MSBuild.</summary>
  TBuildMessage = record
    SourceFile: string;
    /// <summary>0 when the message names no line.</summary>
    Line: Integer;
    /// <summary>Such as <c>E2003</c>, <c>F2613</c> or <c>MSB4057</c>.</summary>
    Code: string;
    Text: string;
  end;

  /// <summary>Where a build stands.</summary>
  TBuildState = (bsRunning, bsSucceeded, bsFailed, bsCancelled);

  /// <summary>A build, running or finished.</summary>
  TProjectBuild = class
  private
    FRequest: TBuildRequest;
    FChild: TChildProcess;
    FLogDir: string;
    FStarted: UInt64;
    FSeconds: Double;
    FState: TBuildState;
    FErrors: TArray<TBuildMessage>;
    FWarnings: TArray<TBuildMessage>;
    FConsoleText: string;
    procedure Finish(State: TBuildState);
    function MSBuildArguments: string;
    function GetSeconds: Double;
    function GetLogFile: string;
  public
    /// <summary>Starts the build.</summary>
    /// <exception cref="EOSError">MSBuild could not be started.</exception>
    constructor Create(const Request: TBuildRequest);
    /// <summary>Cancels the build if it still runs.</summary>
    destructor Destroy; override;
    /// <summary>Looks whether the build has ended, and reads its results then.</summary>
    /// <returns>True when it has ended.</returns>
    function Poll: Boolean;
    /// <summary>Ends the build, the compiler included.</summary>
    procedure Cancel;
    /// <summary>What the failure means when the messages do not say it.</summary>
    /// <returns>An advice, or an empty string.</returns>
    function Advice: string;
    property Request: TBuildRequest read FRequest;
    property State: TBuildState read FState;
    property Seconds: Double read GetSeconds;
    property Errors: TArray<TBuildMessage> read FErrors;
    property Warnings: TArray<TBuildMessage> read FWarnings;
    /// <summary>The complete log of MSBuild.</summary>
    property LogFile: string read GetLogFile;
  end;

/// <summary>Reads the messages out of an errors-only or warnings-only log.</summary>
/// <remarks>The word before the code is translated with Windows (<c>errore</c>,
/// <c>Fehler</c>), so it is the code that is looked for.</remarks>
function ParseBuildMessages(const Lines: TArray<string>): TArray<TBuildMessage>;

implementation

uses
  System.Classes, System.IOUtils, System.RegularExpressions, Winapi.Windows;

const
  FULL_LOG     = 'build.log';
  ERRORS_LOG   = 'errors.log';
  WARNINGS_LOG = 'warnings.log';

function ParseBuildMessages(const Lines: TArray<string>): TArray<TBuildMessage>;
begin
  Result := nil;
  for var Line in Lines do begin
    var Match := TRegEx.Match(Line,
      '^\s*(?:\d+>)?(?:(.+?)(?:\((\d+)(?:,\d+)?\))?\s*:\s+)?(?:[^\s:]+\s+){1,3}?([A-Z]{1,5}\d{3,5})\s*:\s*(.*?)(?:\s+\[[^\[\]]+proj\])?\s*$');
    if not Match.Success then
      Continue;
    var Entry: TBuildMessage;
    Entry.SourceFile := Match.Groups[1].Value;
    Entry.Line       := StrToIntDef(Match.Groups[2].Value, 0);
    Entry.Code       := Match.Groups[3].Value;
    Entry.Text       := Match.Groups[4].Value;
    Result := Result + [Entry];
  end;
end;

function DecodedConsoleText(const Bytes: TBytes): string;
begin
  var Encoding := TEncoding.GetEncoding(GetOEMCP);
  try
    Result := Encoding.GetString(Bytes).Trim;
  finally
    Encoding.Free;
  end;
end;

{ TProjectBuild }

constructor TProjectBuild.Create(const Request: TBuildRequest);
begin
  inherited Create;
  FRequest := Request;
  FLogDir  := TPath.Combine(TPath.GetTempPath, Format('delphi-debugger-build-%d', [GetCurrentProcessId]));
  TDirectory.CreateDirectory(FLogDir);
  // The log of the previous build of this server; a file still open is left.
  for var OldLog in [FULL_LOG, ERRORS_LOG, WARNINGS_LOG] do
    System.SysUtils.DeleteFile(TPath.Combine(FLogDir, OldLog));
  FStarted := GetTickCount64;
  FChild := TChildProcess.Create(Format('cmd.exe /d /s /c "call "%s" >nul && msbuild.exe %s"',
    [Request.Installation.EnvironmentBatch, MSBuildArguments]), ExtractFileDir(Request.ProjectFile),
    IdeEnvironment(Request.Installation));
end;

destructor TProjectBuild.Destroy;
begin
  FChild.Free;
  inherited;
end;

function TProjectBuild.MSBuildArguments: string;

  function Logger(Index: Integer; const FileName, Options: string): string;
  begin
    Result := ' ' + QuotedArgument(Format('/flp%d:LogFile=%s;Encoding=UTF-8;%s', [Index, TPath.Combine(FLogDir, FileName),
      Options]));
  end;

begin
  var Target := 'Make';
  if FRequest.Rebuild then
    Target := 'Build';
  Result := QuotedArgument(FRequest.ProjectFile) + ' /nologo /nr:false /v:q /t:' + Target +
    ' /p:DCC_UseMSBuildExternally=true';
  if FRequest.Platform <> '' then
    Result := Result + ' ' + QuotedArgument('/p:Platform=' + FRequest.Platform);
  if FRequest.Config <> '' then
    Result := Result + ' ' + QuotedArgument('/p:Config=' + FRequest.Config);
  Result := Result + Logger(1, FULL_LOG, 'Verbosity=normal') + Logger(2, ERRORS_LOG, 'ErrorsOnly') +
    Logger(3, WARNINGS_LOG, 'WarningsOnly');
end;

function TProjectBuild.GetSeconds: Double;
begin
  if FState <> bsRunning then
    Exit(FSeconds);
  Result := (GetTickCount64 - FStarted) / 1000;
end;

function TProjectBuild.GetLogFile: string;
begin
  Result := TPath.Combine(FLogDir, FULL_LOG);
end;

procedure TProjectBuild.Finish(State: TBuildState);

  function MessagesIn(const FileName: string): TArray<TBuildMessage>;
  begin
    var Path := TPath.Combine(FLogDir, FileName);
    if not TFile.Exists(Path) then
      Exit(nil);
    Result := ParseBuildMessages(TFile.ReadAllLines(Path, TEncoding.UTF8));
  end;

begin
  FSeconds     := GetSeconds;
  FState       := State;
  FErrors      := MessagesIn(ERRORS_LOG);
  FWarnings    := MessagesIn(WARNINGS_LOG);
  FConsoleText := DecodedConsoleText(FChild.Output + FChild.Errors);
end;

function TProjectBuild.Poll: Boolean;
begin
  if FState <> bsRunning then
    Exit(True);
  Result := FChild.WaitFor(0);
  if not Result then
    Exit;
  if FChild.ExitCode = 0 then
    Finish(bsSucceeded)
  else
    Finish(bsFailed);
end;

procedure TProjectBuild.Cancel;
begin
  if Poll then
    Exit;
  FChild.Kill;
  Finish(bsCancelled);
end;

function TProjectBuild.Advice: string;

  function SaidAnywhere(const Text: string): Boolean;
  begin
    if FConsoleText.Contains(Text) then
      Exit(True);
    Result := TFile.Exists(LogFile) and TFile.ReadAllText(LogFile, TEncoding.UTF8).Contains(Text);
  end;

begin
  Result := '';
  if FState <> bsFailed then
    Exit;
  if SaidAnywhere('does not support command line compiling') then
    Exit('This edition of Delphi (Community) cannot compile outside the IDE: ask the user to build the project ' +
      'there, then launch it with launch_project.');
  for var Error in FErrors do begin
    if Error.Code = 'F2039' then
      Exit('The output file could not be written: the program is probably running. End it (terminate_debuggee when ' +
        'it is the one being debugged) and build again.');
    if Error.Code = 'F2051' then
      Exit('A compiled unit does not match the sources: build again with rebuild true.');
  end;
  if Length(FErrors) = 0 then
    Result := FConsoleText;
end;

end.
