unit DelphiProject;

// A Delphi project (.dproj) as the source of a launch, an attach or a build,
// read without the IDE, without VS Code and without delphi-devkit.
//
// What a project builds and where depends on properties that refer to each
// other, to the platform and configuration, to the IDE's own options
// (EnvOptions.proj) and to environment variables. Only MSBuild evaluates that
// as the build does, so MSBuild is asked: a small project in a temporary
// directory imports the .dproj and writes the evaluated properties to a file,
// which takes 0.15 to 0.3 s and compiles nothing.
//
// The importing project carries the NAME of the real one, because the targets
// derive the output name from it ($(MSBuildProjectName)). Its directory differs,
// so relative paths come back relative and are resolved here against the real
// project's directory.

interface

uses
  DelphiInstallations, DdkTarget;

type
  /// <summary>Which project, and how to look at it. Empty fields take the
  /// project's own default.</summary>
  TProjectRequest = record
    ProjectFile: string;
    /// <summary>The Delphi version asked for ("12", "Delphi 11", "23.0").</summary>
    Delphi: string;
    /// <summary><c>Win32</c> or <c>Win64</c>.</summary>
    Platform: string;
    /// <summary>Build configuration, such as <c>Debug</c>.</summary>
    Config: string;
  end;

  /// <summary>An option the debugger wants in a build configuration.</summary>
  TDebugOption = record
    /// <summary>The MSBuild property.</summary>
    PropertyName: string;
    /// <summary>The value to give it.</summary>
    Wanted: string;
    /// <summary>What it is for.</summary>
    Purpose: string;
    /// <summary>The value the project evaluates to; empty when not set.</summary>
    Current: string;
    /// <summary>The current value does what the debugger needs.</summary>
    Satisfied: Boolean;
  end;

  /// <summary>What a project is, for one platform and configuration.</summary>
  TProjectInfo = record
    ProjectFile: string;
    Name: string;
    /// <summary><c>program</c>, <c>package</c> or <c>library</c>.</summary>
    Kind: string;
    Platform: string;
    Config: string;
    /// <summary>The Windows platforms the project is set up for.</summary>
    Platforms: TArray<string>;
    /// <summary>Its build configurations.</summary>
    Configs: TArray<string>;
    Delphi: TDelphiChoice;
    /// <summary>What a build produces: the .exe, .bpl or .dll.</summary>
    Output: string;
    /// <summary>Compiled package information (.dcp) of a package.</summary>
    DcpPath: string;
    /// <summary>The program that loads a package or a library.</summary>
    HostApplication: string;
    /// <summary>Run parameters of the project, as one command line.</summary>
    RunParams: string;
    /// <summary>Working directory of the project's run parameters.</summary>
    WorkingDir: string;
    /// <summary>Why the name in <c>Output</c> may be wrong; usually empty.</summary>
    OutputDoubt: string;
    SourceRoot: string;
    SourceSearchPaths: TArray<string>;
    DebugOptions: TArray<TDebugOption>;
    /// <summary>32 or 64.</summary>
    function Bitness: Integer;
    /// <summary>The options the debugger misses.</summary>
    function MissingDebugOptions: TArray<TDebugOption>;
  end;

/// <summary>True for the path of a project file: .dproj, or the .dpr / .dpk
/// beside it.</summary>
/// <remarks>Anything else (a number, a bare name) is a delphi-devkit reference.</remarks>
function IsProjectFilePath(const Reference: string): Boolean;

/// <summary>Whether DDK describes the project of a launch, an attach or a
/// coverage reference, or the .dproj is read here.</summary>
/// <param name="HostApplication">The one the call names, or empty.</param>
/// <remarks>DDK, when it is installed, so that a path means what it means in
/// VS Code: the platform, configuration and host application set there. A call
/// that names one of these or the Delphi version is answered from the .dproj.
/// An id, a name, and a .dpr or .dpk without a .dproj are known to DDK only.</remarks>
function IsDescribedByDdk(const DdkExe: string; const Request: TProjectRequest; const HostApplication: string): Boolean;

/// <summary>True when DDK's answer was that it has no such command, and there
/// is a .dproj to read instead.</summary>
function CanReadInstead(const Request: TProjectRequest; const DdkError: string): Boolean;

/// <summary>Reads a project.</summary>
/// <returns>False, with <c>Err</c>, when it cannot be read, or does not have
/// the platform or configuration asked for.</returns>
function TryReadProject(const Request: TProjectRequest; out Info: TProjectInfo; out Err: string): Boolean;

/// <summary>The project as something to launch or to attach to.</summary>
/// <param name="HostApplication">The program to run instead of the project's
/// own choice; empty for that.</param>
/// <returns>False, with <c>Err</c>, when there is no program to run: not
/// built, no host application, built for another platform.</returns>
function TryDebugTargetOf(const Info: TProjectInfo; const HostApplication: string; out Target: TDdkDebugTarget;
  out Err: string): Boolean;

/// <summary>A project reference of a tool, whatever kind it is: a project file
/// is read here, anything else is asked of delphi-devkit.</summary>
function FetchProjectTarget(const DdkExe: string; const Request: TProjectRequest; const HostApplication: string;
  out Target: TDdkDebugTarget; out Err: string): Boolean;

/// <summary>32 or 64 for a Windows image; 0 when it is not one.</summary>
function BitnessOfImage(const Path: string): Integer;

implementation

uses
  System.SysUtils, System.Classes, System.StrUtils, System.IOUtils, System.RegularExpressions,
  System.Generics.Collections, Winapi.Windows, ChildProcess;

const
  EVALUATED_PROPERTIES: array[0..23] of string = (
    'DllSuffix',
    'Config', 'Platform', 'AppType', 'GenPackage', 'GenDll', 'FinalOutput', 'DCC_DcpOutput',
    'Debugger_HostApplication', 'Debugger_RunParams', 'Debugger_CWD', 'DCC_UnitSearchPath', 'DelphiLibraryPath',
    'DelphiBrowsingPath', 'DCC_Optimize', 'DCC_DebugInformation', 'DCC_LocalDebugSymbols', 'DCC_MapFile',
    'DCC_DebugInfoInExe', 'DCC_RemoteDebug', 'DCC_UseMSBuildExternally', 'BDS', 'BDSCOMMONDIR', 'MainSource');

  EVALUATION_TIMEOUT_MS = 60000;

type
  // Evaluated properties by name, and the project's source files.
  TEvaluation = TObjectDictionary<string, TStringList>;

{ TProjectInfo }

function TProjectInfo.Bitness: Integer;
begin
  if SameText(Platform, 'Win32') then
    Exit(32);
  Result := 64;
end;

function TProjectInfo.MissingDebugOptions: TArray<TDebugOption>;
begin
  Result := nil;
  for var Option in DebugOptions do
    if not Option.Satisfied then
      Result := Result + [Option];
end;

function IsProjectFilePath(const Reference: string): Boolean;
begin
  if not MatchText(ExtractFileExt(Reference), ['.dproj', '.dpr', '.dpk']) then
    Exit(False);
  Result := (ExtractFileDir(Reference) <> '') or TFile.Exists(Reference);
end;

// The .dproj a path means: itself, or the one beside a .dpr / .dpk.
function TryProjectFileOf(const Reference: string; out ProjectFile, Err: string): Boolean;
begin
  ProjectFile := ExpandFileName(ChangeFileExt(Reference, '.dproj'));
  Result := TFile.Exists(ProjectFile);
  if Result then
    Exit;
  Err := Format('Project file not found: %s.', [ProjectFile]);
  if TFile.Exists(Reference) and not SameText(ExtractFileExt(Reference), '.dproj') then
    Err := Err + Format(' %s alone does not say where its program is built: open it once in the IDE, which writes ' +
      'the .dproj, or start the program by path with launch_debuggee.', [ExtractFileName(Reference)]);
end;

function HasProjectFile(const Request: TProjectRequest): Boolean;
begin
  var ProjectFile, Err: string;
  Result := IsProjectFilePath(Request.ProjectFile) and TryProjectFileOf(Request.ProjectFile, ProjectFile, Err);
end;

function IsDescribedByDdk(const DdkExe: string; const Request: TProjectRequest; const HostApplication: string): Boolean;
begin
  if not IsProjectFilePath(Request.ProjectFile) then
    Exit(True);
  if HasProjectFile(Request) and (Request.Platform + Request.Config + Request.Delphi + HostApplication <> '') then
    Exit(False);
  // A misspelt path is not a question for DDK.
  Result := TFile.Exists(Request.ProjectFile) and (LocateDdkExe(DdkExe) <> '');
end;

function CanReadInstead(const Request: TProjectRequest; const DdkError: string): Boolean;
begin
  Result := DdkLacksDebugTarget(DdkError) and HasProjectFile(Request);
end;

// ------------------------------------------------------ the project's text --

function MatchesOf(const Text, Pattern: string): TArray<string>;
begin
  Result := nil;
  for var Match in TRegEx.Matches(Text, Pattern, [roIgnoreCase]) do
    Result := Result + [Match.Groups[1].Value];
end;

function PlatformsOf(const ProjectText: string): TArray<string>;
begin
  Result := nil;
  for var Name in MatchesOf(ProjectText, '<Platform value="(Win32|Win64)">\s*True\s*</Platform>') do
    Result := Result + [Name];
end;

function ConfigsOf(const ProjectText: string): TArray<string>;
begin
  Result := nil;
  for var Name in MatchesOf(ProjectText, '<BuildConfiguration Include="([^"]+)"') do
    if not SameText(Name, 'Base') then
      Result := Result + [Name];
end;

function ProjectVersionOf(const ProjectText: string): string;
begin
  Result := '';
  for var Version in MatchesOf(ProjectText, '<ProjectVersion>\s*([^<\s]+)\s*</ProjectVersion>') do
    Exit(Version);
end;

function TryPickFrom(const Offered: TArray<string>; const Wanted, What, ProjectFile: string; out Picked,
  Err: string): Boolean;
begin
  Picked := Wanted;
  // An old project may not list them; MSBuild has the last word then.
  if (Wanted = '') or (Length(Offered) = 0) then
    Exit(True);
  for var Name in Offered do
    if SameText(Name, Wanted) then begin
      Picked := Name;
      Exit(True);
    end;
  Err := Format('%s has no %s "%s"; it has: %s.', [ExtractFileName(ProjectFile), What, Wanted,
    string.Join(', ', Offered)]);
  Result := False;
end;

// ------------------------------------------------------ MSBuild evaluation --

// A value inside an MSBuild attribute: the characters MSBuild gives a meaning
// to, then those XML does.
function EscapedForMsBuild(const Value: string): string;
begin
  Result := Value;
  for var C in ['%', '$', '@', ';', ''''] do
    Result := StringReplace(Result, C, '%' + IntToHex(Ord(C), 2), [rfReplaceAll]);
  Result := StringReplace(Result, '&', '&amp;', [rfReplaceAll]);
  Result := StringReplace(Result, '<', '&lt;', [rfReplaceAll]);
end;

// WriteLinesToFile writes UTF-8; the MSBuild of .NET Framework 4 has no parameter
// to say so.
// $(Auto) is how a .dproj writes {$LIBSUFFIX AUTO}. Delphi's targets do not
// define it (in a build the compiler names the file), so it is defined here.
function EvaluationProject(const ProjectFile, ReportFile, PackageVersion: string): string;
begin
  var Lines := '';
  for var Name in EVALUATED_PROPERTIES do
    Lines := Lines + Format('[%s];$(%s);', [Name, Name]);
  Lines := Lines + '[DCCReference];@(DCCReference)';
  Result :=
    '<Project ToolsVersion="4.0" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">' + sLineBreak +
    '  <PropertyGroup><Auto>' + PackageVersion + '</Auto></PropertyGroup>' + sLineBreak +
    '  <Import Project="' + EscapedForMsBuild(ProjectFile) + '"/>' + sLineBreak +
    '  <Target Name="ReportForDebugger">' + sLineBreak +
    '    <WriteLinesToFile File="' + EscapedForMsBuild(ReportFile) + '" Overwrite="true" Lines="' +
         Lines + '"/>' + sLineBreak +
    '  </Target>' + sLineBreak +
    '</Project>' + sLineBreak;
end;

function ParseEvaluation(const Lines: TArray<string>): TEvaluation;
begin
  Result := TEvaluation.Create([doOwnsValues]);
  var Current: TStringList := nil;
  for var Raw in Lines do begin
    var Line := Raw.Trim;
    if Line = '' then
      Continue;
    if (Line[1] = '[') and (Line[High(Line)] = ']') then begin
      Current := TStringList.Create;
      Result.AddOrSetValue(Copy(Line, 2, Length(Line) - 2), Current);
    end
    else if Current <> nil then
      Current.Add(Line);
  end;
end;

function DecodedOutput(const Bytes: TBytes): string;
begin
  var Encoding := TEncoding.GetEncoding(GetOEMCP);
  try
    Result := Encoding.GetString(Bytes).Trim;
  finally
    Encoding.Free;
  end;
end;

function TryEvaluate(const ProjectFile, Platform, Config: string; const Installation: TDelphiInstallation;
  out Evaluation: TEvaluation; out Err: string): Boolean;
begin
  Result := False;
  Evaluation := nil;
  var WorkDir := TPath.Combine(TPath.GetTempPath, 'delphi-debugger-' + TGUID.NewGuid.ToString.Trim(['{', '}']));
  TDirectory.CreateDirectory(WorkDir);
  try
    var Importer := TPath.Combine(WorkDir, ExtractFileName(ProjectFile));
    var ReportFile := TPath.Combine(WorkDir, 'report.txt');
    TFile.WriteAllText(Importer, EvaluationProject(ProjectFile, ReportFile,
      Installation.Release.PackageVersion), TEncoding.UTF8);
    var Command := Format('msbuild.exe %s /nologo /nr:false /v:q /t:ReportForDebugger', [QuotedArgument(Importer)]);
    if Platform <> '' then
      Command := Command + ' ' + QuotedArgument('/p:Platform=' + Platform);
    if Config <> '' then
      Command := Command + ' ' + QuotedArgument('/p:Config=' + Config);
    var Child := TChildProcess.Create(Format('cmd.exe /d /s /c "call "%s" >nul && %s"',
      [Installation.EnvironmentBatch, Command]), WorkDir, IdeEnvironment(Installation));
    try
      if not Child.WaitFor(EVALUATION_TIMEOUT_MS) then begin
        Err := Format('MSBuild did not read %s within %d s.', [ProjectFile, EVALUATION_TIMEOUT_MS div 1000]);
        Exit;
      end;
      if (Child.ExitCode <> 0) or not TFile.Exists(ReportFile) then begin
        Err := Format('MSBuild of %s could not read %s: %s', [Installation.Release.DisplayName, ProjectFile,
          DecodedOutput(Child.Output + Child.Errors)]);
        Exit;
      end;
    finally
      Child.Free;
    end;
    Evaluation := ParseEvaluation(TFile.ReadAllLines(ReportFile, TEncoding.UTF8));
    Result := True;
  finally
    try
      TDirectory.Delete(WorkDir, True);
    except
      // A scanner may hold a file for a moment; it is a temporary directory.
      on EInOutError do ;
    end;
  end;
end;

function ValuesOf(Evaluation: TEvaluation; const Name: string): TArray<string>;
begin
  Result := nil;
  var Values: TStringList;
  if Evaluation.TryGetValue(Name, Values) then
    Result := Values.ToStringArray;
end;

function ValueOf(Evaluation: TEvaluation; const Name: string): string;
begin
  // A value that held a `;` was split into lines by MSBuild.
  Result := string.Join(';', ValuesOf(Evaluation, Name));
end;

// -------------------------------------------------- from properties to facts --

function FullPathIn(const Directory, Path: string): string;
begin
  if Path = '' then
    Exit('');
  Result := ExpandFileName(TPath.Combine(Directory, Path));
end;

function DebugOptionsOf(Evaluation: TEvaluation): TArray<TDebugOption>;
var
  Options: TArray<TDebugOption>;

  // Accepted: the values that serve as well as the wanted one, '' among them
  // where the compiler's own default does.
  procedure Add(const PropertyName, Wanted, Purpose: string; const Accepted: TArray<string>);
  begin
    var Option: TDebugOption;
    Option.PropertyName := PropertyName;
    Option.Wanted       := Wanted;
    Option.Purpose      := Purpose;
    Option.Current      := ValueOf(Evaluation, PropertyName);
    Option.Satisfied    := MatchText(Option.Current, Accepted);
    Options := Options + [Option];
  end;

begin
  Options := nil;
  Add('DCC_Optimize', 'false', 'variables keep their values while the program is stopped', ['false']);
  Add('DCC_DebugInformation', '2', 'line numbers and symbols in the compiled units', ['', '2', 'true']);
  Add('DCC_LocalDebugSymbols', 'true', 'local variables', ['', 'true']);
  Add('DCC_MapFile', '3', 'detailed .map file', ['3']);
  Add('DCC_DebugInfoInExe', 'true', 'types and variables in the executable (TD32)', ['true']);
  Add('DCC_RemoteDebug', 'true', '.rsm symbol file', ['true']);
  Add('DCC_UseMSBuildExternally', 'true', 'compiler options passed in a file, not on the command line', ['true']);
  Result := Options;
end;

function ExistingDirectories(const Directory: string; const Paths: TArray<string>): TArray<string>;
begin
  Result := nil;
  var Seen := TStringList.Create(dupIgnore, True, False);
  try
    for var Path in Paths do begin
      var Full := ExcludeTrailingPathDelimiter(FullPathIn(Directory, Path));
      if (Full = '') or (Seen.IndexOf(Full) >= 0) or not TDirectory.Exists(Full) then
        Continue;
      Seen.Add(Full);
      Result := Result + [Full];
    end;
  finally
    Seen.Free;
  end;
end;

// Where the sources are, nearest first: the project's own units, its search
// path, the IDE's library and browsing paths, the Delphi sources.
function SearchPathsOf(Evaluation: TEvaluation; const ProjectDir: string): TArray<string>;
begin
  var Paths: TArray<string> := nil;
  for var Unit_ in ValuesOf(Evaluation, 'DCCReference') do
    if SameText(ExtractFileExt(Unit_), '.pas') then
      Paths := Paths + [ExtractFileDir(FullPathIn(ProjectDir, Unit_))];
  Paths := Paths + ValuesOf(Evaluation, 'DCC_UnitSearchPath') + ValuesOf(Evaluation, 'DelphiLibraryPath') +
    ValuesOf(Evaluation, 'DelphiBrowsingPath') + [ValueOf(Evaluation, 'BDS') + '\source'];
  Result := ExistingDirectories(ProjectDir, Paths);
end;

function KindOf(Evaluation: TEvaluation): string;
begin
  if SameText(ValueOf(Evaluation, 'GenPackage'), 'true') then
    Exit('package');
  if SameText(ValueOf(Evaluation, 'GenDll'), 'true') or SameText(ValueOf(Evaluation, 'AppType'), 'Library') then
    Exit('library');
  Result := 'program';
end;

// The suffixes a main source declares with {$LIBSUFFIX ...}, each once.
function DeclaredSuffixes(const MainSource, PackageVersion: string): TArray<string>;
begin
  Result := nil;
  if not TFile.Exists(MainSource) then
    Exit;
  for var Declared in MatchesOf(TFile.ReadAllText(MainSource),
    '(?:\{|\(\*)\$LIBSUFFIX\s+(''[^'']*''|AUTO)\s*(?:\}|\*\))') do begin
    var Suffix := Declared.DeQuotedString;
    if SameText(Declared, 'AUTO') then
      Suffix := PackageVersion;
    if not MatchText(Suffix, Result) then
      Result := Result + [Suffix];
  end;
end;

// A suffix that is only in the source: the compiler appends it, MSBuild does
// not know it. Several of them stand under conditions, one per Delphi version:
// the module already built says which one holds.
procedure ApplyDeclaredSuffix(const MainSource: string; var Info: TProjectInfo);

  function WithSuffix(const Suffix: string): string;
  begin
    Result := ChangeFileExt(Info.Output, '') + Suffix + ExtractFileExt(Info.Output);
  end;

begin
  var Suffixes := DeclaredSuffixes(MainSource, Info.Delphi.Installation.Release.PackageVersion);
  if Length(Suffixes) = 0 then
    Exit;
  if Length(Suffixes) = 1 then begin
    Info.Output := WithSuffix(Suffixes[0]);
    Exit;
  end;
  var Built: TArray<string> := nil;
  for var Suffix in Suffixes do
    if TFile.Exists(WithSuffix(Suffix)) then
      Built := Built + [WithSuffix(Suffix)];
  if Length(Built) = 1 then
    Info.Output := Built[0]
  else
    Info.OutputDoubt := Format('%s declares several {$LIBSUFFIX} values (%s) and it is not known which one applies: ' +
      'the module may have another name than %s.', [ExtractFileName(MainSource), string.Join(', ', Suffixes),
      ExtractFileName(Info.Output)]);
end;

procedure FillFrom(Evaluation: TEvaluation; var Info: TProjectInfo);
begin
  var ProjectDir := ExtractFileDir(Info.ProjectFile);
  Info.Platform          := ValueOf(Evaluation, 'Platform');
  Info.Config            := ValueOf(Evaluation, 'Config');
  Info.Kind              := KindOf(Evaluation);
  Info.Output            := FullPathIn(ProjectDir, ValueOf(Evaluation, 'FinalOutput'));
  Info.OutputDoubt       := '';
  if (Info.Kind <> 'program') and (ValueOf(Evaluation, 'DllSuffix') = '') then
    ApplyDeclaredSuffix(FullPathIn(ProjectDir, ValueOf(Evaluation, 'MainSource')), Info);
  Info.HostApplication   := FullPathIn(ProjectDir, ValueOf(Evaluation, 'Debugger_HostApplication'));
  Info.RunParams         := ValueOf(Evaluation, 'Debugger_RunParams');
  Info.WorkingDir        := FullPathIn(ProjectDir, ValueOf(Evaluation, 'Debugger_CWD'));
  Info.SourceRoot        := ProjectDir;
  Info.SourceSearchPaths := SearchPathsOf(Evaluation, ProjectDir);
  Info.DebugOptions      := DebugOptionsOf(Evaluation);
  if (Info.Kind = 'package') and (ValueOf(Evaluation, 'DCC_DcpOutput') <> '') then
    Info.DcpPath := TPath.Combine(FullPathIn(ProjectDir, ValueOf(Evaluation, 'DCC_DcpOutput')), Info.Name + '.dcp');
end;

function TryReadProject(const Request: TProjectRequest; out Info: TProjectInfo; out Err: string): Boolean;

  function TryEvaluateWith(const Platform, Config: string): Boolean;
  begin
    var Evaluation: TEvaluation;
    Result := TryEvaluate(Info.ProjectFile, Platform, Config, Info.Delphi.Installation, Evaluation, Err);
    if not Result then
      Exit;
    try
      FillFrom(Evaluation, Info);
    finally
      Evaluation.Free;
    end;
  end;

begin
  Info := Default(TProjectInfo);
  Err := '';
  if not TryProjectFileOf(Request.ProjectFile, Info.ProjectFile, Err) then
    Exit(False);
  Info.Name := ChangeFileExt(ExtractFileName(Info.ProjectFile), '');
  var ProjectText := TFile.ReadAllText(Info.ProjectFile);
  Info.Platforms := PlatformsOf(ProjectText);
  Info.Configs   := ConfigsOf(ProjectText);
  var Platform, Config: string;
  if not TryPickFrom(Info.Platforms, Request.Platform, 'Windows platform', Info.ProjectFile, Platform, Err) or
     not TryPickFrom(Info.Configs, Request.Config, 'build configuration', Info.ProjectFile, Config, Err) then
    Exit(False);

  // The program already built is part of the evidence, and where it is takes
  // an evaluation: the first choice is made without it, and made again if the
  // program says otherwise.
  var Installed := InstalledDelphis;
  var Evidence := Default(TDelphiEvidence);
  Evidence.Requested      := Request.Delphi.Trim;
  Evidence.Saved          := SavedDelphiVersion(Info.ProjectFile, Evidence.SavedIn);
  Evidence.ProjectVersion := ProjectVersionOf(ProjectText);
  if not TryChooseDelphi(Installed, Evidence, Info.Delphi, Err) or not TryEvaluateWith(Platform, Config) then
    Exit(False);
  var FirstChoice := Info.Delphi.Installation.RootDir;
  Evidence.BuiltWithCompiler := CompilerVersionOfImage(Info.Output);
  if not TryChooseDelphi(Installed, Evidence, Info.Delphi, Err) then
    Exit(False);
  if not SameText(FirstChoice, Info.Delphi.Installation.RootDir) and not TryEvaluateWith(Platform, Config) then
    Exit(False);
  if not MatchText(Info.Platform, ['Win32', 'Win64']) then begin
    Err := Format('%s builds for %s by default; this debugger runs Win32 and Win64 programs. Pass platform.',
      [ExtractFileName(Info.ProjectFile), Info.Platform]);
    Exit(False);
  end;
  Result := True;
end;

// ------------------------------------------------------- the debug target --

function BitnessOfImage(const Path: string): Integer;
begin
  Result := 0;
  try
    var Image := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      var PeOffset: Cardinal := 0;
      var Signature: Cardinal := 0;
      var Machine: Word := 0;
      Image.Position := $3C;
      Image.ReadBuffer(PeOffset, SizeOf(PeOffset));
      Image.Position := PeOffset;
      Image.ReadBuffer(Signature, SizeOf(Signature));
      Image.ReadBuffer(Machine, SizeOf(Machine));
      if Signature <> IMAGE_NT_SIGNATURE then
        Exit;
      case Machine of
        IMAGE_FILE_MACHINE_I386:  Result := 32;
        IMAGE_FILE_MACHINE_AMD64: Result := 64;
      end;
    finally
      Image.Free;
    end;
  except
    on EStreamError do
      Result := 0;
  end;
end;

function TryCheckProgram(const Info: TProjectInfo; const Executable: string; out Err: string): Boolean;
begin
  Result := False;
  var IsOwnOutput := SameText(Executable, Info.Output);
  if not TFile.Exists(Executable) then begin
    if IsOwnOutput then
      Err := Format('%s is not built for %s %s: %s does not exist. Build it with build_project.', [Info.Name,
        Info.Platform, Info.Config, Executable])
    else
      Err := Format('The host application of %s does not exist: %s. Pass hostApplication, or correct it in the ' +
        'project (Run > Parameters). A $(NAME) in that path is empty when no such environment variable is set, in ' +
        'Windows or in the IDE''s options.',
        [Info.Name, Executable]);
    if not IsOwnOutput and (Info.Kind = 'program') then
      Err := Err + Format(' To run %s itself pass hostApplication: %s', [Info.Name, Info.Output]);
    Exit;
  end;
  var Actual := BitnessOfImage(Executable);
  if (Actual = Info.Bitness) or (not IsOwnOutput and (Info.Kind = 'program')) then
    Exit(True);
  if IsOwnOutput then
    Err := Format('%s is a %d-bit program, not the %s one: the project does not keep the output of its platforms ' +
      'apart. Set its output directories to .\$(Platform)\$(Config) and build it again.', [Executable, Actual,
      Info.Platform])
  else
    Err := Format('The host application %s is a %d-bit program and cannot load the %s build of %s.', [Executable,
      Actual, Info.Platform, Info.Name]);
end;

function WarningsOf(const Info: TProjectInfo): TArray<string>;
begin
  Result := nil;
  if Info.OutputDoubt <> '' then
    Result := [Info.OutputDoubt];
  var Missing := '';
  for var Option in Info.MissingDebugOptions do begin
    if Missing <> '' then
      Missing := Missing + '; ';
    Missing := Missing + Option.PropertyName + ' (' + Option.Purpose + ')';
  end;
  if Missing <> '' then
    Result := Result + [Format('The %s configuration lacks debug options: %s. configure_debug_build adds them; a ' +
      'full build (rebuild) is needed once afterwards.', [Info.Config, Missing])];
  for var Extension in ['.map', '.rsm'] do begin
    var Symbols := ChangeFileExt(Info.Output, Extension);
    if TFile.Exists(Info.Output) and not TFile.Exists(Symbols) then
      Result := Result + ['No ' + Extension + ' file: ' + Symbols];
  end;
end;

// The project's own module, which is not the program that is started.
procedure AddOwnModule(const Info: TProjectInfo; var Target: TDdkDebugTarget);
begin
  if not TFile.Exists(Info.Output) then begin
    Target.Warnings := Target.Warnings + [Format('%s is not built: %s does not exist. Build it with build_project.',
      [Info.Name, Info.Output])];
    Exit;
  end;
  var Actual := BitnessOfImage(Info.Output);
  if Actual <> Info.Bitness then
    Target.Warnings := Target.Warnings + [Format('%s is a %d-bit module, not the %s one: the project does not keep ' +
      'the output of its platforms apart.', [Info.Output, Actual, Info.Platform])];
  var Module := Default(TDdkModule);
  Module.Name    := ExtractFileName(Info.Output);
  Module.Binary  := Info.Output;
  Module.MapPath := ChangeFileExt(Info.Output, '.map');
  Module.RsmPath := ChangeFileExt(Info.Output, '.rsm');
  Module.DcpPath := Info.DcpPath;
  Target.Modules := [Module];
end;

function TryDebugTargetOf(const Info: TProjectInfo; const HostApplication: string; out Target: TDdkDebugTarget;
  out Err: string): Boolean;
begin
  Target := Default(TDdkDebugTarget);
  Target.FromProjectFile   := True;
  Target.ProjectId         := -1;
  Target.Project           := Info.Name;
  Target.ProjectFile       := Info.ProjectFile;
  Target.Kind              := Info.Kind;
  Target.Compiler          := Info.Delphi.Installation.Release.DisplayName;
  Target.Config            := Info.Config;
  Target.Platform          := Info.Platform;
  Target.Bitness           := Info.Bitness;
  Target.SourceRoot        := Info.SourceRoot;
  Target.SourceSearchPaths := Info.SourceSearchPaths;
  Target.RunParams         := Info.RunParams;
  Target.WorkingDir        := Info.WorkingDir;
  Target.Warnings          := WarningsOf(Info);
  Target.HostApplication   := Info.HostApplication;
  if HostApplication <> '' then
    Target.HostApplication := FullPathIn(Info.SourceRoot, HostApplication);

  // As the IDE's Run: the host application, also when the project is a program.
  Target.Executable := Target.HostApplication;
  if (Info.Kind = 'program') and (Target.Executable = '') then
    Target.Executable := Info.Output;
  if Target.Executable = '' then begin
    Err := Format('%s is a %s and the project names no host application: pass hostApplication, the program that ' +
      'loads it.', [Info.Name, Info.Kind]);
    Exit(False);
  end;

  if not SameText(Target.Executable, Info.Output) then
    AddOwnModule(Info, Target);
  if (Info.Kind = 'program') and not SameText(Target.Executable, Info.Output) then
    Target.Warnings := Target.Warnings + [Format('%s is started through its host application, %s, and only that ' +
      'process is debugged. To debug %s itself pass hostApplication: %s', [Info.Name, Target.Executable, Info.Name,
      Info.Output])];
  Result := TryCheckProgram(Info, Target.Executable, Err);
end;

// Another program instead of the one DDK names, whose symbols are not its own.
procedure ReplaceExecutable(var Target: TDdkDebugTarget; const Executable: string);
begin
  if SameText(Target.Executable, Executable) then
    Exit;
  Target.Executable := Executable;
  Target.MapPath    := '';
  Target.RsmPath    := '';
end;

function FetchProjectTarget(const DdkExe: string; const Request: TProjectRequest; const HostApplication: string;
  out Target: TDdkDebugTarget; out Err: string): Boolean;
begin
  Target := Default(TDdkDebugTarget);
  if IsDescribedByDdk(DdkExe, Request, HostApplication) then begin
    if (Request.Platform <> '') or (Request.Config <> '') then begin
      Err := 'platform and config apply to a project file (.dproj); delphi-devkit launches a project in its active ' +
        'configuration. Pass the path of the .dproj instead of "' + Request.ProjectFile + '".';
      Exit(False);
    end;
    Result := DdkTarget.FetchDebugTarget(DdkExe, Request.ProjectFile, Request.Delphi, Target, Err);
    if Result and (HostApplication <> '') then
      ReplaceExecutable(Target, ExpandFileName(HostApplication));
    if Result or not CanReadInstead(Request, Err) then
      Exit;
  end;
  var Info: TProjectInfo;
  if not TryReadProject(Request, Info, Err) then
    Exit(False);
  Result := TryDebugTargetOf(Info, HostApplication, Target, Err);
end;

end.
