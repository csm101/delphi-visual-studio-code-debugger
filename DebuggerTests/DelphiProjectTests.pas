unit DelphiProjectTests;

// Delphi projects as the MCP server reads, configures and builds them without
// the IDE (MCPDebugger\DelphiProject.pas, DelphiInstallations.pas,
// DebugBuildOptions.pas, ProjectBuild.pas).
//
// The projects are written into a scratch directory by the tests, so they can
// be broken in the ways that matter: options missing, options overridden for
// one platform, both platforms building into one directory. The builds are real
// MSBuild runs of a program of a few lines.

interface

uses
  DUnitX.TestFramework;

type
  /// <summary>Which installation a project belongs to, from made-up evidence.</summary>
  [TestFixture]
  TDelphiChoiceTests = class
  public
    [Test] procedure FindInstallation_ByEveryNameInUse;
    [Test] procedure RequestedVersion_WinsOverEverything;
    [Test] procedure RequestedVersion_NotInstalled_IsRefusedWithTheList;
    [Test] procedure OnlyOneInstalled_NeedsNoEvidence;
    [Test] procedure BuiltProgram_DecidesWhenTheProjectAgrees;
    [Test] procedure BuiltProgram_AgainstTheProject_IsUncertain;
    [Test] procedure ProjectVersion_OfTwoInstalled_IsUncertain;
    [Test] procedure NoEvidence_IsUncertain;
    [Test] procedure CompilerVersion_OfThisProgram_AndOfNoProgram;
  end;

  /// <summary>The text of a .dproj with the debug options written into it.</summary>
  [TestFixture]
  TDebugBuildOptionsTests = class
  public
    [Test] procedure MissingOption_IsAddedToTheConfiguration_AndNothingElseChanges;
    [Test] procedure WrongValue_IsReplaced;
    [Test] procedure PlatformOverride_IsCorrectedToo;
    [Test] procedure ConfigurationWithoutAGroup_GetsOne;
    [Test] procedure UnknownConfiguration_Raises;
  end;

  /// <summary>The messages of a build log.</summary>
  [TestFixture]
  TBuildMessageTests = class
  public
    [Test] procedure CompilerErrors_InTwoLanguages;
    [Test] procedure MessagesWithoutALine_AndOtherText;
  end;

  /// <summary>Projects on disk, read and built with MSBuild.</summary>
  [TestFixture]
  TDelphiProjectTests = class
  private
    FScratch: string;
    // Writes Sample.dproj and Sample.dpr; returns the path of the .dproj.
    function WriteSample(const OutputDir: string = '.\$(Platform)\$(Config)'; const ProgramBody: string = ''): string;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
    [Test] procedure Read_DefaultsAndPaths_InADirectoryWithOddCharacters;
    [Test] procedure Read_SavedDelphiVersion_NearestFileAndMask;
    [Test] procedure Read_UnknownPlatformOrConfiguration_NamesWhatThereIs;
    [Test] procedure Read_RunParametersAndHostApplication;
    [Test] procedure Target_NotBuilt_PointsAtBuildProject;
    [Test] procedure Target_PackageWithoutHost_AsksForOne;
    // The host application also starts a project that is a program, as the
    // IDE's Run does; the call can name the program itself.
    [Test] procedure Target_ProgramWithAHost_StartsTheHost;
    [Test] procedure DescribedByDdk_WhenInstalledAndNothingIsForced;
    // {$LIBSUFFIX}: AUTO and a literal, in the .dproj and only in the source.
    // The package is really built: the compiler says what the name is.
    [Test] procedure Package_WithALibSuffix_IsFoundUnderItsRealName;
    [Test] procedure Package_WithSeveralSuffixes_TheBuiltOneOrADoubt;
    [Test] procedure Configurations_OfTheProject_AreFound;
    [Test] procedure Configure_KeepsEncodingAndLineEnds_AndRefusesAReadOnlyFile;
    // A variable set in the IDE's options and used by a project: only where
    // this machine has one.
    [Test] procedure Read_VariablesOfTheIde_AreKnown;
    [Test] procedure ChildProcess_GetsTheVariables_BesideTheServersOwn;
    [Test] procedure Build_WithTheOptionsAdded_ThenRebuilt_IsDebuggable;
    [Test] procedure Build_BothPlatformsIntoOneDirectory_LaunchIsRefused;
    [Test] procedure Build_CompileError_NamesFileLineAndCode;
  end;

/// <summary>Writes a console project, <c>Sample</c>, that lacks the debug
/// options, for the tests here and those that go through the server.</summary>
/// <returns>The path of the .dproj.</returns>
function WriteSampleProject(const Directory, OutputDir, ProgramBody: string): string;

implementation

uses
  System.SysUtils, System.Classes, System.StrUtils, System.IOUtils, Winapi.Windows,
  ChildProcess, DelphiInstallations, DelphiProject, DebugBuildOptions, ProjectBuild, DdkTarget, LaunchConfig, TestTempDirs;

const
  SCRATCH_PREFIX = 'dproj_';

  SAMPLE_PROJECT =
    '<Project xmlns="http://schemas.microsoft.com/developer/msbuild/2003">'#13#10 +
    '    <PropertyGroup>'#13#10 +
    '        <ProjectGuid>{5C6F1B52-7C36-4C0B-9C0E-6A2B7F0F9A11}</ProjectGuid>'#13#10 +
    '        <ProjectVersion>20.3</ProjectVersion>'#13#10 +
    '        <FrameworkType>None</FrameworkType>'#13#10 +
    '        <Base>True</Base>'#13#10 +
    '        <Config Condition="''$(Config)''==''''">Debug</Config>'#13#10 +
    '        <Platform Condition="''$(Platform)''==''''">Win64</Platform>'#13#10 +
    '        <TargetedPlatforms>3</TargetedPlatforms>'#13#10 +
    '        <AppType>Console</AppType>'#13#10 +
    '        <MainSource>Sample.dpr</MainSource>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <PropertyGroup Condition="''$(Config)''==''Base'' or ''$(Base)''!=''''">'#13#10 +
    '        <Base>true</Base>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <PropertyGroup Condition="''$(Config)''==''Debug'' or ''$(Cfg_1)''!=''''">'#13#10 +
    '        <Cfg_1>true</Cfg_1>'#13#10 +
    '        <CfgParent>Base</CfgParent>'#13#10 +
    '        <Base>true</Base>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <PropertyGroup Condition="''$(Config)''==''Release'' or ''$(Cfg_2)''!=''''">'#13#10 +
    '        <Cfg_2>true</Cfg_2>'#13#10 +
    '        <CfgParent>Base</CfgParent>'#13#10 +
    '        <Base>true</Base>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <PropertyGroup Condition="''$(Base)''!=''''">'#13#10 +
    '        <DCC_DcuOutput>.\$(Platform)\$(Config)\dcu</DCC_DcuOutput>'#13#10 +
    '        <DCC_ExeOutput>%OUTPUT%</DCC_ExeOutput>'#13#10 +
    '        <DCC_Namespace>System;Winapi;System.Win;$(DCC_Namespace)</DCC_Namespace>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <PropertyGroup Condition="''$(Cfg_1)''!=''''">'#13#10 +
    '        <DCC_Optimize>false</DCC_Optimize>'#13#10 +
    '    </PropertyGroup>'#13#10 +
    '    <ItemGroup>'#13#10 +
    '        <DelphiCompile Include="$(MainSource)">'#13#10 +
    '            <MainSource>MainSource</MainSource>'#13#10 +
    '        </DelphiCompile>'#13#10 +
    '        <BuildConfiguration Include="Base">'#13#10 +
    '            <Key>Base</Key>'#13#10 +
    '        </BuildConfiguration>'#13#10 +
    '        <BuildConfiguration Include="Debug">'#13#10 +
    '            <Key>Cfg_1</Key>'#13#10 +
    '            <CfgParent>Base</CfgParent>'#13#10 +
    '        </BuildConfiguration>'#13#10 +
    '        <BuildConfiguration Include="Release">'#13#10 +
    '            <Key>Cfg_2</Key>'#13#10 +
    '            <CfgParent>Base</CfgParent>'#13#10 +
    '        </BuildConfiguration>'#13#10 +
    '    </ItemGroup>'#13#10 +
    '    <ProjectExtensions>'#13#10 +
    '        <Borland.Personality>Delphi.Personality.12</Borland.Personality>'#13#10 +
    '        <Borland.ProjectType>Application</Borland.ProjectType>'#13#10 +
    '        <BorlandProject>'#13#10 +
    '            <Platforms>'#13#10 +
    '                <Platform value="Win32">True</Platform>'#13#10 +
    '                <Platform value="Win64">True</Platform>'#13#10 +
    '            </Platforms>'#13#10 +
    '        </BorlandProject>'#13#10 +
    '        <ProjectFileVersion>12</ProjectFileVersion>'#13#10 +
    '    </ProjectExtensions>'#13#10 +
    '    <Import Project="$(BDS)\Bin\CodeGear.Delphi.Targets" Condition="Exists(''$(BDS)\Bin\CodeGear.Delphi.Targets'')"/>'#13#10 +
    '</Project>'#13#10;

  SAMPLE_BODY =
    'begin'#13#10 +
    '  var Total := 0;'#13#10 +
    '  for var I := 1 to 10 do'#13#10 +
    '    Inc(Total, I);'#13#10 +
    '  ExitCode := Total;'#13#10 +
    'end.'#13#10;

function WriteSampleProject(const Directory, OutputDir, ProgramBody: string): string;
begin
  var Fixtures := ExpandFileName(TPath.Combine(ExtractFilePath(ParamStr(0)), '..\..\TestTarget\'));
  TDirectory.CreateDirectory(Directory);
  var Body := ProgramBody;
  if Body = '' then
    Body := SAMPLE_BODY;
  TFile.WriteAllText(TPath.Combine(Directory, 'Sample.dpr'),
    'program Sample;'#13#10#13#10 +
    '{$APPTYPE CONSOLE}'#13#10#13#10 +
    'uses'#13#10 +
    '  FixtureQuietNoSysUtils in ''' + Fixtures + 'FixtureQuietNoSysUtils.pas'';'#13#10#13#10 + Body, TEncoding.UTF8);
  Result := TPath.Combine(Directory, 'Sample.dproj');
  TFile.WriteAllText(Result, StringReplace(SAMPLE_PROJECT, '%OUTPUT%', OutputDir, []), TEncoding.UTF8);
end;

{ TDelphiChoiceTests }

function MadeUpInstallation(const Product, Bds, ProjectVersions: string; Compiler: Integer): TDelphiInstallation;
begin
  Result.Release.Product         := Product;
  Result.Release.Bds             := Bds;
  Result.Release.Compiler        := Compiler;
  Result.Release.ProjectVersions := ProjectVersions;
  Result.RootDir                 := 'C:\Studio\' + Bds;
end;

function ThreeInstalled: TArray<TDelphiInstallation>;
begin
  Result := [MadeUpInstallation('10.4', '21.0', '19.0;19.1;19.2', 34),
             MadeUpInstallation('12', '23.0', '20.1;20.2;20.3', 36),
             MadeUpInstallation('13', '37.0', '20.3;20.4', 37)];
end;

function Evidence(const Requested, Saved, ProjectVersion: string; Compiler: Integer): TDelphiEvidence;
begin
  Result.Requested         := Requested;
  Result.Saved             := Saved;
  Result.SavedIn           := 'C:\work\.delphi-debugger.json';
  Result.ProjectVersion    := ProjectVersion;
  Result.BuiltWithCompiler := Compiler;
end;

procedure AssertChoice(const Given: TDelphiEvidence; const Product: string; Uncertain: Boolean);
begin
  var Choice: TDelphiChoice;
  var Err: string;
  Assert.IsTrue(TryChooseDelphi(ThreeInstalled, Given, Choice, Err), Err);
  Assert.AreEqual(Product, Choice.Installation.Release.Product, Choice.Reason);
  Assert.AreEqual(Uncertain, Choice.Uncertain, Choice.Reason);
end;

procedure TDelphiChoiceTests.FindInstallation_ByEveryNameInUse;
begin
  for var Name in ['12', 'Delphi 12', 'delphi 12 Athens', '23.0', 'BDS 23.0', '12.3', 'RAD Studio 12'] do begin
    var Found: TDelphiInstallation;
    Assert.IsTrue(TryFindInstallation(ThreeInstalled, Name, Found), Name + ' was not found');
    Assert.AreEqual('23.0', Found.Release.Bds, Name);
  end;
  for var Name in ['', 'Delphi', '11', '10', '10.3'] do begin
    var Found: TDelphiInstallation;
    Assert.IsFalse(TryFindInstallation(ThreeInstalled, Name, Found), '"' + Name + '" found ' + Found.Release.Product);
  end;
end;

procedure TDelphiChoiceTests.RequestedVersion_WinsOverEverything;
begin
  AssertChoice(Evidence('10.4', '13', '20.2', 36), '10.4', False);
  AssertChoice(Evidence('', '13', '20.2', 36), '13', False);
end;

procedure TDelphiChoiceTests.RequestedVersion_NotInstalled_IsRefusedWithTheList;
begin
  var Choice: TDelphiChoice;
  var Err: string;
  Assert.IsFalse(TryChooseDelphi(ThreeInstalled, Evidence('11', '', '', 0), Choice, Err));
  Assert.Contains(Err, 'Delphi 12 (BDS 23.0)');
end;

procedure TDelphiChoiceTests.OnlyOneInstalled_NeedsNoEvidence;
begin
  var Choice: TDelphiChoice;
  var Err: string;
  Assert.IsTrue(TryChooseDelphi([ThreeInstalled[0]], Evidence('', '', '20.4', 0), Choice, Err), Err);
  Assert.AreEqual('10.4', Choice.Installation.Release.Product);
  Assert.IsFalse(Choice.Uncertain);
end;

procedure TDelphiChoiceTests.BuiltProgram_DecidesWhenTheProjectAgrees;
begin
  // 20.3 is written by 12 and by 13: the program says which.
  AssertChoice(Evidence('', '', '20.3', 37), '13', False);
  AssertChoice(Evidence('', '', '20.3', 36), '12', False);
end;

procedure TDelphiChoiceTests.BuiltProgram_AgainstTheProject_IsUncertain;
begin
  AssertChoice(Evidence('', '', '19.2', 36), '12', True);
end;

procedure TDelphiChoiceTests.ProjectVersion_OfTwoInstalled_IsUncertain;
begin
  AssertChoice(Evidence('', '', '20.3', 0), '13', True);
  AssertChoice(Evidence('', '', '20.2', 0), '12', False);
end;

procedure TDelphiChoiceTests.NoEvidence_IsUncertain;
begin
  AssertChoice(Evidence('', '', '', 0), '13', True);
  // Built by a Delphi that is not installed any more.
  AssertChoice(Evidence('', '', '', 30), '13', True);
end;

procedure TDelphiChoiceTests.CompilerVersion_OfThisProgram_AndOfNoProgram;
begin
  Assert.AreEqual(Trunc(CompilerVersion), CompilerVersionOfImage(ParamStr(0)));
  Assert.AreEqual(0, CompilerVersionOfImage(ChangeFileExt(ParamStr(0), '.map')), 'a text file');
  Assert.AreEqual(0, CompilerVersionOfImage('C:\no\such.exe'), 'no file');
end;

{ TDebugBuildOptionsTests }

function Option(const PropertyName, Wanted: string): TDebugOption;
begin
  Result := Default(TDebugOption);
  Result.PropertyName := PropertyName;
  Result.Wanted       := Wanted;
end;

const
  CFG_1_GROUP = '    <PropertyGroup Condition="''$(Cfg_1)''!=''''">'#13#10;

procedure TDebugBuildOptionsTests.MissingOption_IsAddedToTheConfiguration_AndNothingElseChanges;
begin
  var Changes: TArray<TOptionChange>;
  var Added := '        <DCC_MapFile>3</DCC_MapFile>'#13#10;
  var After := WithDebugOptions(SAMPLE_PROJECT, 'debug', [Option('DCC_MapFile', '3'), Option('DCC_Optimize', 'false')],
    Changes);
  Assert.AreEqual(1, Integer(Length(Changes)), 'DCC_Optimize already had its value');
  Assert.AreEqual('DCC_MapFile', Changes[0].PropertyName);
  Assert.AreEqual('', Changes[0].OldValue);
  Assert.AreEqual(1, Pos('<', After));
  Assert.IsTrue(After.Contains('<DCC_Optimize>false</DCC_Optimize>'#13#10 + Added + '    </PropertyGroup>'), After);
  Assert.AreEqual(SAMPLE_PROJECT, StringReplace(After, Added, '', []), 'something else changed');

  Assert.AreEqual(After, WithDebugOptions(After, 'Debug', [Option('DCC_MapFile', '3')], Changes));
  Assert.AreEqual(0, Integer(Length(Changes)), 'a second time');
end;

procedure TDebugBuildOptionsTests.WrongValue_IsReplaced;
begin
  var Changes: TArray<TOptionChange>;
  var After := WithDebugOptions(SAMPLE_PROJECT, 'Debug', [Option('DCC_Optimize', 'true')], Changes);
  Assert.AreEqual(1, Integer(Length(Changes)));
  Assert.AreEqual('false', Changes[0].OldValue);
  Assert.AreEqual(StringReplace(SAMPLE_PROJECT, '<DCC_Optimize>false<', '<DCC_Optimize>true<', []), After);
end;

procedure TDebugBuildOptionsTests.PlatformOverride_IsCorrectedToo;
begin
  var Override_ := '    <PropertyGroup Condition="''$(Cfg_1_Win32)''!=''''">'#13#10 +
    '        <DCC_MapFile>0</DCC_MapFile>'#13#10 +
    '    </PropertyGroup>'#13#10;
  var Changes: TArray<TOptionChange>;
  var After := WithDebugOptions(StringReplace(SAMPLE_PROJECT, '    <ItemGroup>', Override_ + '    <ItemGroup>', []),
    'Debug', [Option('DCC_MapFile', '3'), Option('DCC_RemoteDebug', 'true')], Changes);
  Assert.AreEqual(3, Integer(Length(Changes)), 'map in the configuration and for Win32, rsm in the configuration');
  Assert.AreEqual('Debug on Win32', Changes[1].Scope);
  Assert.IsFalse(After.Contains('<DCC_MapFile>0<'), After);
end;

procedure TDebugBuildOptionsTests.ConfigurationWithoutAGroup_GetsOne;
begin
  var Changes: TArray<TOptionChange>;
  var After := WithDebugOptions(SAMPLE_PROJECT, 'Release', [Option('DCC_MapFile', '3')], Changes);
  var Group := '    <PropertyGroup Condition="''$(Cfg_2)''!=''''">'#13#10 +
    '        <DCC_MapFile>3</DCC_MapFile>'#13#10 +
    '    </PropertyGroup>'#13#10;
  Assert.IsTrue(After.Contains(Group + '    <ItemGroup>'), After);
  Assert.AreEqual(SAMPLE_PROJECT, StringReplace(After, Group, '', []));
  Assert.IsTrue(After.Contains(CFG_1_GROUP));
end;

procedure TDebugBuildOptionsTests.UnknownConfiguration_Raises;
begin
  Assert.WillRaise(
    procedure
    begin
      var Changes: TArray<TOptionChange>;
      WithDebugOptions(SAMPLE_PROJECT, 'Beta', [Option('DCC_MapFile', '3')], Changes);
    end, EInvalidOpException);
end;

{ TBuildMessageTests }

procedure AssertMessage(const Line, SourceFile: string; LineNumber: Integer; const Code, Text: string);
begin
  var Parsed := ParseBuildMessages([Line]);
  Assert.AreEqual(1, Integer(Length(Parsed)), 'not recognized: ' + Line);
  Assert.AreEqual(SourceFile, Parsed[0].SourceFile, Line);
  Assert.AreEqual(LineNumber, Parsed[0].Line, Line);
  Assert.AreEqual(Code, Parsed[0].Code, Line);
  Assert.AreEqual(Text, Parsed[0].Text, Line);
end;

procedure TBuildMessageTests.CompilerErrors_InTwoLanguages;
begin
  AssertMessage('C:\My work\Main.pas(12): error E2003: Undeclared identifier: ''Foo'' [C:\My work\App.dproj]',
    'C:\My work\Main.pas', 12, 'E2003', 'Undeclared identifier: ''Foo''');
  AssertMessage('Main.pas(12): errore E2003: E2003 Undeclared identifier: ''Foo'' [C:\w\App.dproj]',
    'Main.pas', 12, 'E2003', 'E2003 Undeclared identifier: ''Foo''');
  AssertMessage('Main.pas(7,3): warning W1000: Symbol ''X'' is deprecated', 'Main.pas', 7, 'W1000',
    'Symbol ''X'' is deprecated');
end;

procedure TBuildMessageTests.MessagesWithoutALine_AndOtherText;
begin
  AssertMessage('MSBUILD : error MSB1009: Project file does not exist.', 'MSBUILD', 0, 'MSB1009',
    'Project file does not exist.');
  Assert.AreEqual(0, Integer(Length(ParseBuildMessages(['', 'Build FAILED.', '    0 Warning(s)']))));
end;

{ TDelphiProjectTests }

procedure TDelphiProjectTests.Setup;
begin
  FScratch := MakeTestScratchDir(SCRATCH_PREFIX);
end;

procedure TDelphiProjectTests.TearDown;
begin
  DeleteTempDirWithRetry(FScratch);
end;

function TDelphiProjectTests.WriteSample(const OutputDir, ProgramBody: string): string;
begin
  Result := WriteSampleProject(FScratch, OutputDir, ProgramBody);
end;

// This suite is compiled by the Delphi it asks for, so that one is installed.
function RequestFor(const ProjectFile: string; const Platform: string = ''; const Config: string = ''): TProjectRequest;
begin
  Result.ProjectFile := ProjectFile;
  Result.Delphi      := '';
  for var Installation in InstalledDelphis do
    if Installation.Release.Compiler = Trunc(CompilerVersion) then
      Result.Delphi := Installation.Release.Product;
  Result.Platform    := Platform;
  Result.Config      := Config;
end;

function ReadOf(const Request: TProjectRequest): TProjectInfo;
begin
  var Err: string;
  Assert.IsTrue(TryReadProject(Request, Result, Err), Err);
end;

procedure TDelphiProjectTests.Read_DefaultsAndPaths_InADirectoryWithOddCharacters;
begin
  // Characters that mean something to cmd, to XML or to MSBuild, and an accent.
  var Directory := TPath.Combine(FScratch, 'Più & (50%) $(x);''a''');
  var Info := ReadOf(RequestFor(WriteSampleProject(Directory, '.\$(Platform)\$(Config)', '')));
  Assert.AreEqual('Win64', Info.Platform);
  Assert.AreEqual('Debug', Info.Config);
  Assert.AreEqual('program', Info.Kind);
  Assert.AreEqual(TPath.Combine(Directory, 'Win64\Debug\Sample.exe'), Info.Output);
  Assert.AreEqual('Win32,Win64', string.Join(',', Info.Platforms));
  Assert.AreEqual('Debug,Release', string.Join(',', Info.Configs));
  Assert.AreEqual(Directory, Info.SourceRoot);
  Assert.IsTrue(MatchText(Info.Delphi.Installation.RootDir + '\source', Info.SourceSearchPaths), 'the Delphi sources');

  var Release := ReadOf(RequestFor(Info.ProjectFile, 'win32', 'release'));
  Assert.AreEqual(TPath.Combine(Directory, 'Win32\Release\Sample.exe'), Release.Output);
  Assert.AreEqual(32, Release.Bitness);
end;

procedure TDelphiProjectTests.Read_SavedDelphiVersion_NearestFileAndMask;
begin
  var Project := WriteSampleProject(TPath.Combine(FScratch, 'Src'), '.', '');
  var Settings := TPath.Combine(FScratch, SETTINGS_FILE_NAME);
  TFile.WriteAllText(Settings, '{ "delphi": "11", /* the old ones */ "projects": { "Sam*.dproj": "10.4" } }');
  var FoundIn: string;
  Assert.AreEqual('10.4', SavedDelphiVersion(Project, FoundIn));
  Assert.AreEqual(Settings, FoundIn);
  Assert.AreEqual('11', SavedDelphiVersion(TPath.Combine(FScratch, 'Src\Other.dproj'), FoundIn));
  TFile.WriteAllText(TPath.Combine(FScratch, 'Src\' + SETTINGS_FILE_NAME), '{ "delphi": "12" }');
  Assert.AreEqual('12', SavedDelphiVersion(Project, FoundIn), 'the nearest file wins');
end;

procedure TDelphiProjectTests.Read_UnknownPlatformOrConfiguration_NamesWhatThereIs;
begin
  var Project := WriteSample;
  var Info: TProjectInfo;
  var Err: string;
  Assert.IsFalse(TryReadProject(RequestFor(Project, 'Android64'), Info, Err));
  Assert.Contains(Err, 'Win32, Win64');
  Assert.IsFalse(TryReadProject(RequestFor(Project, '', 'Beta'), Info, Err));
  Assert.Contains(Err, 'Debug, Release');
  Assert.IsFalse(TryReadProject(RequestFor(TPath.Combine(FScratch, 'Absent.dproj')), Info, Err));
  Assert.Contains(Err, 'Absent.dproj');
end;

procedure TDelphiProjectTests.Read_RunParametersAndHostApplication;
begin
  var Project := WriteSample;
  TFile.WriteAllText(Project, StringReplace(TFile.ReadAllText(Project), '<DCC_Optimize>',
    '<Debugger_RunParams>-a "b c";d</Debugger_RunParams>'#13#10'<Debugger_CWD>.\data</Debugger_CWD>'#13#10 +
    '<Debugger_HostApplication>..\Host.exe</Debugger_HostApplication>'#13#10'<DCC_Optimize>', []), TEncoding.UTF8);
  var Info := ReadOf(RequestFor(Project));
  Assert.AreEqual('-a "b c";d', Info.RunParams);
  Assert.AreEqual(TPath.Combine(FScratch, 'data'), Info.WorkingDir);
  Assert.AreEqual(TPath.Combine(ExtractFileDir(FScratch), 'Host.exe'), Info.HostApplication);
end;

procedure TDelphiProjectTests.Target_NotBuilt_PointsAtBuildProject;
begin
  var Target: TDdkDebugTarget;
  var Err: string;
  Assert.IsFalse(FetchProjectTarget('', RequestFor(WriteSample), '', Target, Err));
  Assert.Contains(Err, 'build_project');
end;

procedure TDelphiProjectTests.Target_PackageWithoutHost_AsksForOne;
begin
  var Project := WriteSample;
  TFile.WriteAllText(Project, StringReplace(TFile.ReadAllText(Project), '<DCC_Optimize>',
    '<GenPackage>true</GenPackage>'#13#10'<DCC_Optimize>', []), TEncoding.UTF8);
  var Target: TDdkDebugTarget;
  var Err: string;
  Assert.IsFalse(FetchProjectTarget('', RequestFor(Project), '', Target, Err));
  Assert.Contains(Err, 'hostApplication');

  // This program stands for the one that loads it.
  Assert.IsTrue(FetchProjectTarget('', RequestFor(Project), ParamStr(0), Target, Err), Err);
  Assert.AreEqual(ParamStr(0), Target.Executable);
  Assert.AreEqual(0, Integer(Length(Target.Modules)));
  Assert.Contains(string.Join(' ', Target.Warnings), 'is not built');
end;

procedure TDelphiProjectTests.Configurations_OfTheProject_AreFound;
begin
  var Project := WriteSampleProject(TPath.Combine(FScratch, 'Src'), '.', '');
  TDirectory.CreateDirectory(TPath.Combine(FScratch, '.vscode'));
  TFile.WriteAllText(TPath.Combine(FScratch, '.vscode\launch.json'),
    '{ "configurations": [' +
    '{ "name": "by project", "type": "delphi", "request": "launch", "program": "${workspaceFolder}/Src/Host.exe",' +
    '  "delphiProjectFile": "${workspaceFolder}/Src/Sample.dproj" },' +
    '{ "name": "by source", "type": "delphi", "request": "launch", "program": "${workspaceFolder}/Src/Host.exe",' +
    '  "delphiProjectFile": "${workspaceFolder}/Src/Sample.dpr" },' +
    '{ "name": "no program", "type": "delphi", "request": "launch", "delphiProjectFile": "${workspaceFolder}/Src/Sample.dproj" },' +
    '{ "name": "of a package", "type": "delphi", "request": "launch", "program": "${workspaceFolder}/Src/Sample.exe",' +
    '  "delphiProjectFile": "${workspaceFolder}/Src/Pkg.dproj" },' +
    '{ "name": "attach", "type": "delphi", "request": "attach", "processName": "Sample.exe",' +
    '  "delphiProjectFile": "${workspaceFolder}/Src/Sample.dproj" },' +
    '{ "name": "picker", "type": "delphi", "request": "attach", "processId": "${command:delphi-win64.pickProcess}",' +
    '  "delphiProjectFile": "${workspaceFolder}/Src/Sample.dproj" },' +
    '{ "name": "by program", "type": "delphi-win64", "request": "launch", "program": "${workspaceFolder}\\Src\\Sample.exe" },' +
    '{ "name": "another program", "type": "delphi", "request": "launch", "program": "${workspaceFolder}\\Src\\Other.exe" },' +
    '{ "name": "not Delphi", "type": "node", "request": "launch", "program": "${workspaceFolder}\\Src\\Sample.exe" } ] }');
  // A file that is not JSON is passed over.
  TFile.WriteAllText(TPath.Combine(FScratch, 'broken.code-workspace'), '{ "launch": ');
  var Names := '';
  for var Found in ConfigurationsOfProject(Project, TPath.Combine(FScratch, 'Src\Sample.exe')) do
    Names := Names + Found.Name + '=' + ExtractFileName(Found.ProjectFile) + ';';
  Assert.AreEqual('by project=Sample.dproj;by source=Sample.dproj;of a package=Pkg.dproj;attach=Sample.dproj;by program=;',
    Names);
end;

procedure TDelphiProjectTests.Configure_KeepsEncodingAndLineEnds_AndRefusesAReadOnlyFile;
begin
  var Project := WriteSample;
  var Before := TFile.ReadAllBytes(Project);
  var Missing := ReadOf(RequestFor(Project)).MissingDebugOptions;
  Assert.IsTrue(Length(Missing) > 0, 'the sample lacks options');

  Assert.AreEqual(Integer(Length(Missing)), Integer(Length(SetDebugOptions(Project, 'Debug', Missing, False))));
  Assert.AreEqual(TEncoding.ANSI.GetString(Before), TEncoding.ANSI.GetString(TFile.ReadAllBytes(Project)),
    'the preview wrote');

  FileSetReadOnly(Project, True);
  try
    Assert.WillRaise(
      procedure
      begin
        SetDebugOptions(Project, 'Debug', Missing, True);
      end, EInOutError);
  finally
    FileSetReadOnly(Project, False);
  end;

  SetDebugOptions(Project, 'Debug', Missing, True);
  var After := TFile.ReadAllBytes(Project);
  Assert.AreEqual($EF, Integer(After[0]), 'the byte order mark is gone');
  var Text := TEncoding.UTF8.GetString(After);
  Assert.IsFalse(StringReplace(Text, #13#10, '', [rfReplaceAll]).Contains(#10), 'a bare line feed');
  Assert.AreEqual(0, Integer(Length(ReadOf(RequestFor(Project)).MissingDebugOptions)), 'MSBuild still misses some');
  Assert.IsTrue(Length(ReadOf(RequestFor(Project, '', 'Release')).MissingDebugOptions) > 0, 'Release was touched');
end;

procedure TDelphiProjectTests.Read_VariablesOfTheIde_AreKnown;
begin
  var Project := WriteSample('.\$(VariableOfTheIde)');
  var Installation := ReadOf(RequestFor(Project)).Delphi.Installation;
  var Variables := IdeEnvironment(Installation);
  if Length(Variables) = 0 then begin
    Assert.Pass('the IDE of this machine has no variables of its own');
    Exit;
  end;
  for var Variable in Variables do begin
    Assert.IsFalse(Variable.Contains('$('), 'not expanded: ' + Variable);
    var Name := Copy(Variable, 1, Pos('=', Variable) - 1);
    var Value := Copy(Variable, Pos('=', Variable) + 1, MaxInt);
    if not TDirectory.Exists(Value) then
      Continue;
    WriteSample('$(' + Name + ')');
    Assert.AreEqual(TPath.Combine(ExcludeTrailingPathDelimiter(Value), 'Sample.exe').ToLower,
      ReadOf(RequestFor(Project)).Output.ToLower, Name);
    Exit;
  end;
end;

procedure TDelphiProjectTests.ChildProcess_GetsTheVariables_BesideTheServersOwn;
begin
  var Child := TChildProcess.Create('cmd.exe /d /c echo %DELPHI_PROJECT_TEST%,%os%', '',
    ['DELPHI_PROJECT_TEST=given', 'OS=replaced']);
  try
    Assert.IsTrue(Child.WaitFor(10000));
    Assert.AreEqual('given,replaced', TEncoding.ANSI.GetString(Child.Output).Trim);
  finally
    Child.Free;
  end;
end;

// Builds, waits, and fails the test unless it ends as expected.
function BuildOf(const Info: TProjectInfo; Rebuild: Boolean; Expected: TBuildState): TProjectBuild;
const
  LIMIT_MS = 60000;
begin
  var Request := Default(TBuildRequest);
  Request.ProjectFile  := Info.ProjectFile;
  Request.Installation := Info.Delphi.Installation;
  Request.Platform     := Info.Platform;
  Request.Config       := Info.Config;
  Request.Rebuild      := Rebuild;
  Result := TProjectBuild.Create(Request);
  try
    var Started := GetTickCount64;
    while not Result.Poll and (GetTickCount64 - Started < LIMIT_MS) do
      Sleep(20);
    var Log := '';
    if TFile.Exists(Result.LogFile) then
      Log := TFile.ReadAllText(Result.LogFile, TEncoding.UTF8);
    Assert.AreEqual(Ord(Expected), Ord(Result.State), Result.Advice + sLineBreak + Log);
  except
    Result.Free;
    raise;
  end;
end;

procedure TDelphiProjectTests.Target_ProgramWithAHost_StartsTheHost;
begin
  var Project := WriteSample('.');
  var Own := TPath.Combine(FScratch, 'Sample.exe');
  TFile.Copy(ParamStr(0), Own);
  var Plain := TFile.ReadAllText(Project);
  TFile.WriteAllText(Project, StringReplace(Plain, '<DCC_Optimize>',
    '<Debugger_HostApplication>' + ParamStr(0) + '</Debugger_HostApplication>'#13#10'<DCC_Optimize>', []), TEncoding.UTF8);
  var Target: TDdkDebugTarget;
  var Err: string;
  Assert.IsTrue(FetchProjectTarget('', RequestFor(Project), '', Target, Err), Err);
  Assert.AreEqual(ParamStr(0), Target.Executable);
  Assert.AreEqual(1, Integer(Length(Target.Modules)));
  Assert.AreEqual(Own, Target.Modules[0].Binary);
  Assert.Contains(string.Join(' ', Target.Warnings), 'host application');

  Assert.IsTrue(FetchProjectTarget('', RequestFor(Project), Own, Target, Err), Err);
  Assert.AreEqual(Own, Target.Executable);
  Assert.AreEqual(0, Integer(Length(Target.Modules)));

  TFile.WriteAllText(Project, StringReplace(Plain, '<DCC_Optimize>',
    '<Debugger_HostApplication>.\Gone.exe</Debugger_HostApplication>'#13#10'<DCC_Optimize>', []), TEncoding.UTF8);
  Assert.IsFalse(FetchProjectTarget('', RequestFor(Project), '', Target, Err));
  Assert.Contains(Err, 'Gone.exe');
  Assert.Contains(Err, 'hostApplication: ' + Own);
end;

procedure TDelphiProjectTests.DescribedByDdk_WhenInstalledAndNothingIsForced;

  function Asked(const Reference: string): TProjectRequest;
  begin
    Result := Default(TProjectRequest);
    Result.ProjectFile := Reference;
  end;

begin
  var Project := WriteSample;
  // Any file that exists stands for ddk.exe: nothing is started here.
  var Ddk := ParamStr(0);
  Assert.IsTrue(IsDescribedByDdk(Ddk, Asked(Project), ''), 'a path');
  Assert.IsTrue(IsDescribedByDdk(Ddk, Asked('SomeName'), ''), 'a name');
  Assert.IsTrue(IsDescribedByDdk(Ddk, Asked('7'), 'C:\Host.exe'), 'an id with a host');
  Assert.IsFalse(IsDescribedByDdk(Ddk, Asked(TPath.Combine(FScratch, 'Absent.dproj')), ''), 'a path that is not there');

  var Forced := Asked(Project);
  Forced.Platform := 'Win32';
  Assert.IsFalse(IsDescribedByDdk(Ddk, Forced, ''), 'a platform');
  Forced := Asked(Project);
  Forced.Config := 'Release';
  Assert.IsFalse(IsDescribedByDdk(Ddk, Forced, ''), 'a configuration');
  Assert.IsFalse(IsDescribedByDdk(Ddk, Asked(Project), 'C:\Host.exe'), 'a host application');

  // An older DDK does not have the command: the .dproj is read, if there is one.
  const UNKNOWN_COMMAND = 'error: unrecognized subcommand ''debug-target''';
  Assert.IsTrue(CanReadInstead(Asked(Project), UNKNOWN_COMMAND));
  Assert.IsFalse(CanReadInstead(Asked(Project), 'Error: it has no executable'), 'an answer of DDK stands');
  TFile.Delete(Project);
  var Bare := TPath.Combine(FScratch, 'Sample.dpr');
  Assert.IsTrue(IsDescribedByDdk(Ddk, Asked(Bare), ''), 'a .dpr alone');
  Assert.IsFalse(CanReadInstead(Asked(Bare), UNKNOWN_COMMAND));
end;

// A package project made of the sample; Directives go into the .dpk.
function WritePackage(const Directory, Properties, Directives: string): string;
begin
  Result := WriteSampleProject(Directory, '.\out', '');
  TFile.WriteAllText(TPath.Combine(Directory, 'Sample.dpk'),
    'package Sample;'#13#10 + Directives + #13#10'{$RUNONLY}'#13#10'requires rtl;'#13#10'end.'#13#10, TEncoding.UTF8);
  var Text := TFile.ReadAllText(Result);
  Text := StringReplace(Text, '>Console<', '>Package<', []);
  Text := StringReplace(Text, 'Sample.dpr', 'Sample.dpk', []);
  Text := StringReplace(Text, '<DCC_Namespace>', '<GenPackage>true</GenPackage>'#13#10'<GenDll>true</GenDll>'#13#10 +
    '<DCC_BplOutput>.\out</DCC_BplOutput>'#13#10'<DCC_DcpOutput>.\out</DCC_DcpOutput>'#13#10 + Properties +
    '<DCC_Namespace>', []);
  TFile.WriteAllText(Result, Text, TEncoding.UTF8);
end;

procedure TDelphiProjectTests.Package_WithALibSuffix_IsFoundUnderItsRealName;
const
  CASES: array[0..3, 0..1] of string = (
    ('', '{$LIBSUFFIX AUTO}'),
    ('<DllSuffix>$(Auto)</DllSuffix>', '{$LIBSUFFIX AUTO}'),
    ('', '{$LIBSUFFIX ''_x''}'),
    ('', ''));
begin
  for var I := Low(CASES) to High(CASES) do begin
    var Directory := TPath.Combine(FScratch, 'case' + I.ToString);
    var Info := ReadOf(RequestFor(WritePackage(Directory, CASES[I, 0], CASES[I, 1])));
    Assert.AreEqual('package', Info.Kind);
    BuildOf(Info, False, bsSucceeded).Free;
    var Built := TDirectory.GetFiles(TPath.Combine(Directory, 'out'), '*.bpl');
    Assert.AreEqual(1, Integer(Length(Built)), 'packages built, case ' + I.ToString);
    Assert.AreEqual(Built[0], Info.Output, 'case ' + I.ToString);
  end;
end;

procedure TDelphiProjectTests.Package_WithSeveralSuffixes_TheBuiltOneOrADoubt;
begin
  var Request := RequestFor(WritePackage(FScratch, '',
    '{$IFDEF VER360}{$LIBSUFFIX ''A''}{$ELSE}{$LIBSUFFIX ''B''}{$ENDIF}'));
  Assert.Contains(ReadOf(Request).OutputDoubt, 'A, B');
  TDirectory.CreateDirectory(TPath.Combine(FScratch, 'out'));
  TFile.WriteAllText(TPath.Combine(FScratch, 'out\SampleB.bpl'), '');
  var Info := ReadOf(Request);
  Assert.AreEqual('SampleB.bpl', ExtractFileName(Info.Output));
  Assert.AreEqual('', Info.OutputDoubt);
end;

procedure TDelphiProjectTests.Build_WithTheOptionsAdded_ThenRebuilt_IsDebuggable;
begin
  var Project := WriteSample;
  var Info := ReadOf(RequestFor(Project));
  SetDebugOptions(Project, 'Debug', Info.MissingDebugOptions, True);
  BuildOf(Info, True, bsSucceeded).Free;
  Assert.IsTrue(TFile.Exists(ChangeFileExt(Info.Output, '.map')), 'no .map');
  Assert.IsTrue(TFile.Exists(ChangeFileExt(Info.Output, '.rsm')), 'no .rsm');

  var Target: TDdkDebugTarget;
  var Err: string;
  Assert.IsTrue(FetchProjectTarget('', RequestFor(Project), '', Target, Err), Err);
  Assert.AreEqual(Info.Output, Target.Executable);
  Assert.AreEqual('', string.Join(' ', Target.Warnings));

  // Without being told which Delphi: the program just built says it.
  var Request := RequestFor(Project);
  Request.Delphi := '';
  Assert.AreEqual(Trunc(CompilerVersion), ReadOf(Request).Delphi.Installation.Release.Compiler);
end;

procedure TDelphiProjectTests.Build_BothPlatformsIntoOneDirectory_LaunchIsRefused;
begin
  var Project := WriteSample('.\Win64\$(Config)');
  BuildOf(ReadOf(RequestFor(Project, 'Win32')), False, bsSucceeded).Free;
  var Target: TDdkDebugTarget;
  var Err: string;
  Assert.IsTrue(FetchProjectTarget('', RequestFor(Project, 'Win32'), '', Target, Err), Err);
  Assert.IsFalse(FetchProjectTarget('', RequestFor(Project, 'Win64'), '', Target, Err));
  Assert.Contains(Err, '32-bit');
  Assert.Contains(Err, '.\$(Platform)\$(Config)');
end;

procedure TDelphiProjectTests.Build_CompileError_NamesFileLineAndCode;
begin
  var Project := WriteSample('.\$(Platform)\$(Config)', 'begin'#13#10'  ExitCode := Missing;'#13#10'end.'#13#10);
  var Build := BuildOf(ReadOf(RequestFor(Project)), False, bsFailed);
  try
    Assert.IsTrue(Length(Build.Errors) > 0, 'no error was read from the log');
    Assert.AreEqual('E2003', Build.Errors[0].Code);
    Assert.AreEqual('Sample.dpr', ExtractFileName(Build.Errors[0].SourceFile));
    Assert.AreEqual(9, Build.Errors[0].Line);
  finally
    Build.Free;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TDelphiChoiceTests);
  TDUnitX.RegisterTestFixture(TDebugBuildOptionsTests);
  TDUnitX.RegisterTestFixture(TBuildMessageTests);
  TDUnitX.RegisterTestFixture(TDelphiProjectTests);

end.
