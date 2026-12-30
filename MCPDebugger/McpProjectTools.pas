unit McpProjectTools;

// The answers of the project tools (describe_project, configure_debug_build,
// build_project, build_wait) as JSON, and the few steps they have besides
// reading a project. McpServer.pas owns the build that runs and the waiting.

interface

uses
  System.JSON, DdkTarget, DelphiProject, ProjectBuild;

/// <summary>The project arguments of a tool: project, delphi (or its older name
/// compiler), platform, config.</summary>
function ProjectRequestFrom(Args: TJSONObject): TProjectRequest;

/// <summary>describe_project.</summary>
/// <param name="Args">project: a project file, a directory, or nothing for the
/// current directory.</param>
/// <param name="DdkExe">Where ddk.exe is, as for DdkTarget.LocateDdkExe.</param>
/// <returns>False, with <c>Err</c>, when the project cannot be read.</returns>
function TryDescribeProject(Args: TJSONObject; const DdkExe: string; out Reply: TJSONObject; out Err: string): Boolean;

/// <summary>configure_debug_build.</summary>
function TryConfigureDebugBuild(Args: TJSONObject; out Reply: TJSONObject; out Err: string): Boolean;

/// <summary>What build_project has to build, from its arguments.</summary>
/// <returns>False, with <c>Err</c>, when the project cannot be read or it is
/// not certain which Delphi compiles it.</returns>
function TryBuildRequest(Args: TJSONObject; out Request: TBuildRequest; out Err: string): Boolean;

/// <summary>Where a build stands: the answer of build_project and build_wait.</summary>
function BuildToJson(Build: TProjectBuild): TJSONObject;

/// <summary>What a launch or attach by project tells beside the snapshot.</summary>
function TargetFactsToJson(const Target: TDdkDebugTarget): TJSONObject;

implementation

uses
  System.SysUtils, System.Classes, System.StrUtils, System.IOUtils, System.Types, DelphiInstallations, DebugBuildOptions,
  LaunchConfig, McpJson;

const
  MAX_LISTED_PROJECTS = 200;
  MAX_LISTED_ERRORS   = 50;
  MAX_LISTED_WARNINGS = 20;
  // How deep describe_project looks for projects under a directory.
  PROJECT_SEARCH_DEPTH = 3;

function ArgText(Args: TJSONObject; const Key: string): string;
begin
  Result := '';
  if Args <> nil then
    Result := Args.GetValue<string>(Key, '').Trim;
end;

function ArgFlag(Args: TJSONObject; const Key: string): Boolean;
begin
  Result := (Args <> nil) and Args.GetValue<Boolean>(Key, False);
end;

function ProjectRequestFrom(Args: TJSONObject): TProjectRequest;
begin
  Result.ProjectFile := ArgText(Args, 'project');
  Result.Delphi      := ArgText(Args, 'delphi');
  if Result.Delphi = '' then
    Result.Delphi := ArgText(Args, 'compiler');
  Result.Platform    := ArgText(Args, 'platform');
  Result.Config      := ArgText(Args, 'config');
end;

function InstallationsToJson: TJSONArray;
begin
  Result := TJSONArray.Create;
  for var Installation in InstalledDelphis do begin
    var Item := TJSONObject.Create;
    Item.AddPair('delphi', Installation.Release.Product);
    Item.AddPair('bds', Installation.Release.Bds);
    Item.AddPair('directory', Installation.RootDir);
    Result.Add(Item);
  end;
end;

function HowToSettle(const ProjectFile: string): string;
begin
  Result := Format('Ask the user which Delphi compiles it, then pass delphi, or save the answer for everyone in %s ' +
    'beside the project or in a directory above it: { "delphi": "12" }, or per project ' +
    '{ "projects": { "%s": "12" } } (masks allowed).', [SETTINGS_FILE_NAME, ExtractFileName(ProjectFile)]);
end;

function ChoiceToJson(const Info: TProjectInfo): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('version', Info.Delphi.Installation.Release.DisplayName);
  Result.AddPair('because', Info.Delphi.Reason);
  if Info.Delphi.Uncertain then
    Result.AddPair('uncertain', HowToSettle(Info.ProjectFile));
end;

function DebugOptionsToJson(const Info: TProjectInfo): TJSONObject;
begin
  Result := TJSONObject.Create;
  var Missing := Info.MissingDebugOptions;
  Result.AddPair('complete', TJSONBool.Create(Length(Missing) = 0));
  if Length(Missing) = 0 then
    Exit;
  var List := TJSONArray.Create;
  for var Option in Missing do begin
    var Item := TJSONObject.Create;
    Item.AddPair('property', Option.PropertyName);
    Item.AddPair('current', Option.Current);
    Item.AddPair('wanted', Option.Wanted);
    Item.AddPair('for', Option.Purpose);
    List.Add(Item);
  end;
  Result.AddPair('missing', List);
  Result.AddPair('next', 'configure_debug_build writes them into the project; then build_project with rebuild true, once');
end;

function OutputToJson(const Info: TProjectInfo): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('path', Info.Output);
  var IsBuilt := TFile.Exists(Info.Output);
  Result.AddPair('exists', TJSONBool.Create(IsBuilt));
  if Info.OutputDoubt <> '' then
    Result.AddPair('doubt', Info.OutputDoubt);
  if not IsBuilt then
    Exit;
  Result.AddPair('bitness', TJSONNumber.Create(BitnessOfImage(Info.Output)));
  Result.AddPair('map', TJSONBool.Create(TFile.Exists(ChangeFileExt(Info.Output, '.map'))));
  Result.AddPair('rsm', TJSONBool.Create(TFile.Exists(ChangeFileExt(Info.Output, '.rsm'))));
end;

// The VS Code configurations that concern the project, so that the agent can
// offer them. Nothing is taken from them.
function ConfigurationsToJson(const Info: TProjectInfo): TJSONArray;
begin
  Result := TJSONArray.Create;
  for var Found in LaunchConfig.ConfigurationsOfProject(Info.ProjectFile, Info.Output) do begin
    var Item := TJSONObject.Create;
    Item.AddPair('name', Found.Name);
    Item.AddPair('request', Found.Request);
    Item.AddPair('configFile', Found.ConfigFile);
    if Found.ProjectFile <> '' then
      Item.AddPair('projectFile', Found.ProjectFile);
    Result.Add(Item);
  end;
end;

function ProjectToJson(const Info: TProjectInfo): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('project', Info.Name);
  Result.AddPair('projectFile', Info.ProjectFile);
  Result.AddPair('kind', Info.Kind);
  Result.AddPair('platform', Info.Platform);
  Result.AddPair('config', Info.Config);
  Result.AddPair('platforms', McpJson.StringListToJson(Info.Platforms));
  Result.AddPair('configs', McpJson.StringListToJson(Info.Configs));
  Result.AddPair('delphi', ChoiceToJson(Info));
  Result.AddPair('output', OutputToJson(Info));
  if Info.HostApplication <> '' then begin
    Result.AddPair('hostApplication', Info.HostApplication);
    Result.AddPair('hostApplicationExists', TJSONBool.Create(TFile.Exists(Info.HostApplication)));
  end;
  if Info.RunParams <> '' then
    Result.AddPair('args', Info.RunParams);
  if Info.WorkingDir <> '' then
    Result.AddPair('cwd', Info.WorkingDir);
  Result.AddPair('debugOptions', DebugOptionsToJson(Info));
  var Configurations := ConfigurationsToJson(Info);
  if Configurations.Count > 0 then
    Result.AddPair('launchConfigurations', Configurations)
  else
    Configurations.Free;
end;

procedure CollectProjects(const Directory: string; Depth: Integer; Found: TStringList);
begin
  for var Mask in TArray<string>.Create('*.groupproj', '*.dproj') do
    for var Path in TDirectory.GetFiles(Directory, Mask) do
      Found.Add(Path);
  if Depth = 0 then
    Exit;
  for var SubDirectory in TDirectory.GetDirectories(Directory) do begin
    var Name := ExtractFileName(SubDirectory);
    if StartsText('.', Name) or StartsText('__', Name) then
      Continue;
    if Found.Count > MAX_LISTED_PROJECTS then
      Exit;
    CollectProjects(SubDirectory, Depth - 1, Found);
  end;
end;

function DirectoryToJson(const Directory: string): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('directory', Directory);
  Result.AddPair('installed', InstallationsToJson);
  var Found := TStringList.Create;
  try
    CollectProjects(Directory, PROJECT_SEARCH_DEPTH, Found);
    if Found.Count > MAX_LISTED_PROJECTS then begin
      while Found.Count > MAX_LISTED_PROJECTS do
        Found.Delete(Found.Count - 1);
      Result.AddPair('truncated', Format('only the first %d are listed: name a sub-directory', [MAX_LISTED_PROJECTS]));
    end;
    Result.AddPair('projects', McpJson.StringListToJson(Found.ToStringArray));
  finally
    Found.Free;
  end;
  Result.AddPair('next', 'describe_project with the path of one of them');
end;

function TryRequireProjectFile(const Request: TProjectRequest; out Err: string): Boolean;
begin
  Result := IsProjectFilePath(Request.ProjectFile);
  if not Result then
    Err := '"project" must be the path of a .dproj (describe_project with a directory lists the projects in it).';
end;

function TryDescribeProject(Args: TJSONObject; const DdkExe: string; out Reply: TJSONObject; out Err: string): Boolean;
begin
  Reply := nil;
  var Request := ProjectRequestFrom(Args);
  if Request.ProjectFile = '' then
    Request.ProjectFile := TDirectory.GetCurrentDirectory;
  if TDirectory.Exists(Request.ProjectFile) then begin
    Reply := DirectoryToJson(ExcludeTrailingPathDelimiter(ExpandFileName(Request.ProjectFile)));
    Exit(True);
  end;
  var Info: TProjectInfo;
  if not TryRequireProjectFile(Request, Err) or not TryReadProject(Request, Info, Err) then
    Exit(False);
  Reply := ProjectToJson(Info);
  // This answer is the .dproj's own; a launch may see the project otherwise.
  Request.Platform := '';
  Request.Config   := '';
  Request.Delphi   := '';
  if IsDescribedByDdk(DdkExe, Request, '') then
    Reply.AddPair('ddk', 'delphi-devkit is installed: launch_project with the path alone may use the platform, ' +
      'configuration and host application active there (describedBy: ddk in its answer). Pass platform and config ' +
      'to launch what is described here.');
  Result := True;
end;

// The configuration on every platform it is built for, or on the one asked for.
// They differ: Delphi's targets turn .rsm files on by themselves for Win64 and
// not for Win32, so a look at one platform misses what the other lacks.
function TryReadPlatforms(const Request: TProjectRequest; out Infos: TArray<TProjectInfo>; out Err: string): Boolean;
begin
  var First: TProjectInfo;
  if not TryReadProject(Request, First, Err) then
    Exit(False);
  Infos := [First];
  if Request.Platform <> '' then
    Exit(True);
  for var Platform in First.Platforms do begin
    if SameText(Platform, First.Platform) then
      Continue;
    var OnPlatform := Request;
    OnPlatform.Platform := Platform;
    var Info: TProjectInfo;
    if not TryReadProject(OnPlatform, Info, Err) then
      Exit(False);
    Infos := Infos + [Info];
  end;
  Result := True;
end;

function MissingOnAnyOf(const Infos: TArray<TProjectInfo>): TArray<TDebugOption>;

  function Contains(const Options: TArray<TDebugOption>; const PropertyName: string): Boolean;
  begin
    for var Option in Options do
      if Option.PropertyName = PropertyName then
        Exit(True);
    Result := False;
  end;

begin
  Result := nil;
  for var Info in Infos do
    for var Option in Info.MissingDebugOptions do
      if not Contains(Result, Option.PropertyName) then
        Result := Result + [Option];
end;

function StillMissingNote(const Infos: TArray<TProjectInfo>): string;
begin
  Result := '';
  for var Info in Infos do
    for var Option in Info.MissingDebugOptions do
      Result := Result + Format('%s is still "%s" on %s; ', [Option.PropertyName, Option.Current, Info.Platform]);
end;

function TryConfigureDebugBuild(Args: TJSONObject; out Reply: TJSONObject; out Err: string): Boolean;
begin
  Reply := nil;
  var Request := ProjectRequestFrom(Args);
  if Request.Config = '' then
    Request.Config := 'Debug';
  var Infos: TArray<TProjectInfo>;
  if not TryRequireProjectFile(Request, Err) or not TryReadPlatforms(Request, Infos, Err) then
    Exit(False);
  var Info := Infos[0];
  var Apply := ArgFlag(Args, 'apply');
  var Changes := DebugBuildOptions.SetDebugOptions(Info.ProjectFile, Info.Config, MissingOnAnyOf(Infos), Apply);

  Reply := TJSONObject.Create;
  Reply.AddPair('projectFile', Info.ProjectFile);
  Reply.AddPair('config', Info.Config);
  Reply.AddPair('applied', TJSONBool.Create(Apply and (Length(Changes) > 0)));
  var List := TJSONArray.Create;
  for var Change in Changes do begin
    var Item := TJSONObject.Create;
    Item.AddPair('property', Change.PropertyName);
    Item.AddPair('from', Change.OldValue);
    Item.AddPair('to', Change.NewValue);
    Item.AddPair('in', Change.Scope);
    List.Add(Item);
  end;
  Reply.AddPair('changes', List);
  Result := True;
  if Length(Changes) = 0 then begin
    if StillMissingNote(Infos) = '' then
      Reply.AddPair('next', 'nothing to change: the configuration has every option the debugger needs')
    else
      Reply.AddPair('warning', StillMissingNote(Infos) + 'the project sets it, and something it imports sets it again');
    Exit;
  end;
  if not Apply then begin
    Reply.AddPair('next', 'nothing was written. The project file is shared: show the user these changes, and call ' +
      'again with apply true when they agree');
    Exit;
  end;
  // Read again as the build will: a value set elsewhere, for one platform or
  // in an imported option set, may still win.
  var After: TArray<TProjectInfo>;
  if TryReadPlatforms(Request, After, Err) and (StillMissingNote(After) <> '') then
    Reply.AddPair('warning', StillMissingNote(After) + 'something the project imports sets it again');
  Err := '';
  Reply.AddPair('next', 'build_project with rebuild true, once: a Make does not recompile units because an option ' +
    'changed. If the project is open in the IDE, it will ask to reload it');
end;

function TryGroupBuildRequest(const Asked: TProjectRequest; out Request: TBuildRequest; out Err: string): Boolean;
begin
  Request.ProjectFile := ExpandFileName(Asked.ProjectFile);
  if not TFile.Exists(Request.ProjectFile) then begin
    Err := 'Project group not found: ' + Request.ProjectFile;
    Exit(False);
  end;
  // A group has no output and no ProjectVersion of its own.
  var Evidence := Default(TDelphiEvidence);
  Evidence.Requested := Asked.Delphi;
  Evidence.Saved     := SavedDelphiVersion(Request.ProjectFile, Evidence.SavedIn);
  var Choice: TDelphiChoice;
  if not TryChooseDelphi(InstalledDelphis, Evidence, Choice, Err) then
    Exit(False);
  if Choice.Uncertain then begin
    Err := 'A project group does not say which Delphi compiles it. Installed: ' +
      InstallationNames(InstalledDelphis) + '. ' + HowToSettle(Request.ProjectFile);
    Exit(False);
  end;
  Request.Installation := Choice.Installation;
  Request.Platform     := Asked.Platform;
  Request.Config       := Asked.Config;
  Result := True;
end;

function TryBuildRequest(Args: TJSONObject; out Request: TBuildRequest; out Err: string): Boolean;
begin
  Request := Default(TBuildRequest);
  Request.Rebuild := ArgFlag(Args, 'rebuild');
  var Asked := ProjectRequestFrom(Args);
  if SameText(ExtractFileExt(Asked.ProjectFile), '.groupproj') then
    Exit(TryGroupBuildRequest(Asked, Request, Err));
  var Info: TProjectInfo;
  if not TryRequireProjectFile(Asked, Err) or not TryReadProject(Asked, Info, Err) then
    Exit(False);
  if Info.Delphi.Uncertain then begin
    Err := Format('Not built: it is not certain which Delphi compiles %s (%s). %s', [Info.Name, Info.Delphi.Reason,
      HowToSettle(Info.ProjectFile)]);
    Exit(False);
  end;
  Request.ProjectFile  := Info.ProjectFile;
  Request.Installation := Info.Delphi.Installation;
  Request.Platform     := Info.Platform;
  Request.Config       := Info.Config;
  Result := True;
end;

function MessagesToJson(const Messages: TArray<TBuildMessage>; Limit: Integer): TJSONArray;
begin
  Result := TJSONArray.Create;
  for var Entry in Messages do begin
    if Result.Count = Limit then
      Exit;
    var Item := TJSONObject.Create;
    if Entry.SourceFile <> '' then
      Item.AddPair('file', Entry.SourceFile);
    if Entry.Line > 0 then
      Item.AddPair('line', TJSONNumber.Create(Entry.Line));
    Item.AddPair('code', Entry.Code);
    Item.AddPair('message', Entry.Text);
    Result.Add(Item);
  end;
end;

function BuildToJson(Build: TProjectBuild): TJSONObject;
const
  STATE_NAMES: array[TBuildState] of string = ('running', 'succeeded', 'failed', 'cancelled');
begin
  Result := TJSONObject.Create;
  Result.AddPair('build', STATE_NAMES[Build.State]);
  Result.AddPair('projectFile', Build.Request.ProjectFile);
  Result.AddPair('target', IfThen(Build.Request.Rebuild, 'Build', 'Make'));
  if Build.Request.Platform <> '' then
    Result.AddPair('platform', Build.Request.Platform);
  if Build.Request.Config <> '' then
    Result.AddPair('config', Build.Request.Config);
  Result.AddPair('delphi', Build.Request.Installation.Release.DisplayName);
  Result.AddPair('seconds', TJSONNumber.Create(Round(Build.Seconds * 10) / 10));
  if Build.State = bsRunning then begin
    Result.AddPair('next', 'build_wait waits again (cancel true ends the build)');
    Exit;
  end;
  if Length(Build.Errors) > 0 then begin
    Result.AddPair('errorCount', TJSONNumber.Create(Length(Build.Errors)));
    Result.AddPair('errors', MessagesToJson(Build.Errors, MAX_LISTED_ERRORS));
  end;
  Result.AddPair('warningCount', TJSONNumber.Create(Length(Build.Warnings)));
  if Length(Build.Warnings) > 0 then
    Result.AddPair('warnings', MessagesToJson(Build.Warnings, MAX_LISTED_WARNINGS));
  if Build.Advice <> '' then
    Result.AddPair('advice', Build.Advice);
  Result.AddPair('logFile', Build.LogFile);
end;

function TargetFactsToJson(const Target: TDdkDebugTarget): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('describedBy', IfThen(Target.FromProjectFile, 'dproj', 'ddk'));
  if not Target.FromProjectFile then begin
    Result.AddPair('platform', Target.Platform);
    Result.AddPair('config', Target.Config);
    Result.AddPair('ddkProject', Target.Project);
    Result.AddPair('ddkProjectFile', Target.ProjectFile);
    Result.AddPair('ddkKind', Target.Kind);
    Result.AddPair('ddkWarnings', McpJson.StringListToJson(Target.Warnings));
    Exit;
  end;
  Result.AddPair('project', Target.Project);
  Result.AddPair('projectFile', Target.ProjectFile);
  Result.AddPair('projectKind', Target.Kind);
  Result.AddPair('platform', Target.Platform);
  Result.AddPair('config', Target.Config);
  Result.AddPair('delphi', Target.Compiler);
  if Length(Target.Warnings) > 0 then
    Result.AddPair('warnings', McpJson.StringListToJson(Target.Warnings));
end;

end.
