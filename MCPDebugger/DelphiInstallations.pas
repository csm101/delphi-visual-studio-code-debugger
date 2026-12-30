unit DelphiInstallations;

// The Delphi versions of this machine, and which of them a project belongs to.
//
// A project does not say which Delphi compiles it. What there is, from the
// strongest to the weakest:
//
//   1. the caller names one, or a `.delphi-debugger.json` beside the project or
//      above it does (a file of the repository, so the answer is the team's);
//   2. only one is installed;
//   3. the program already built says which compiler made it: every image of
//      dcc32 / dcc64 carries "Embarcadero Delphi for Win64 compiler version
//      36.0" in the first bytes of its `.rdata` section;
//   4. `ProjectVersion` in the .dproj: the IDE that saved the file last. Some
//      values are shared (20.3: Delphi 12.3 and 13.0), so it names a SET.
//
// Where 3 and 4 contradict each other, or nothing decides, the choice is
// uncertain: good enough to read a project, not to compile it.

interface

type
  /// <summary>One release of Delphi: the numbers it goes by.</summary>
  TDelphiRelease = record
    /// <summary>What people call it: "12", "10.4", "XE7".</summary>
    Product: string;
    /// <summary>Version of the IDE, and the name of its registry key: "23.0".</summary>
    Bds: string;
    /// <summary>Major number of the compiler version: 36.</summary>
    Compiler: Integer;
    /// <summary>The values of <c>ProjectVersion</c> it writes, `;`-separated.</summary>
    ProjectVersions: string;
    /// <summary>What <c>{$LIBSUFFIX AUTO}</c> stands for: "290" for Delphi 12.</summary>
    function PackageVersion: string;
    /// <summary>"Delphi 12 (BDS 23.0)".</summary>
    function DisplayName: string;
  end;

  /// <summary>A Delphi installed on this machine.</summary>
  TDelphiInstallation = record
    Release: TDelphiRelease;
    /// <summary>Its directory, without a trailing backslash.</summary>
    RootDir: string;
    /// <summary>The batch file that sets its build environment.</summary>
    function EnvironmentBatch: string;
    /// <summary>False for the empty record.</summary>
    function Exists: Boolean;
  end;

  /// <summary>What there is to decide which Delphi a project belongs to.</summary>
  TDelphiEvidence = record
    /// <summary>What the caller asked for; empty when it did not say.</summary>
    Requested: string;
    /// <summary>What <c>.delphi-debugger.json</c> says; empty without one.</summary>
    Saved: string;
    /// <summary>That file, for the messages.</summary>
    SavedIn: string;
    /// <summary>Compiler that made the program already built; 0 = unknown.</summary>
    BuiltWithCompiler: Integer;
    /// <summary><c>ProjectVersion</c> of the project file.</summary>
    ProjectVersion: string;
  end;

  /// <summary>The Delphi chosen for a project.</summary>
  TDelphiChoice = record
    Installation: TDelphiInstallation;
    /// <summary>What decided, in words.</summary>
    Reason: string;
    /// <summary>The evidence is missing or contradicts itself: do not compile
    /// with it without asking.</summary>
    Uncertain: Boolean;
  end;

/// <summary>The Delphi versions installed here that can compile from the
/// command line environment (they have an <c>rsvars.bat</c>), oldest first.</summary>
function InstalledDelphis: TArray<TDelphiInstallation>;

/// <summary>The environment variables set in the IDE's options (Tools >
/// Options > IDE > Environment Variables), as <c>NAME=value</c>.</summary>
/// <remarks>Projects use them in their paths, and only the IDE knows them: they
/// are in its registry key, neither in Windows' environment nor in the files
/// MSBuild imports. PATH is left out: it is the IDE's own, not a build's.
/// A <c>$(NAME)</c> inside a value is replaced, as the IDE does.</remarks>
function IdeEnvironment(const Installation: TDelphiInstallation): TArray<string>;

/// <summary>The installation a person means by "12", "Delphi 12", "23.0" or "XE7".</summary>
/// <returns>False when no installation goes by that name.</returns>
function TryFindInstallation(const Installed: TArray<TDelphiInstallation>; const Name: string;
  out Found: TDelphiInstallation): Boolean;

/// <summary>The installed versions, for a message.</summary>
function InstallationNames(const Installed: TArray<TDelphiInstallation>): string;

/// <summary>Which installation a project belongs to.</summary>
/// <returns>False, with <c>Err</c>, when nothing is installed or the version
/// asked for is not.</returns>
function TryChooseDelphi(const Installed: TArray<TDelphiInstallation>; const Evidence: TDelphiEvidence;
  out Choice: TDelphiChoice; out Err: string): Boolean;

/// <summary>Major version of the compiler that made an image; 0 when it does
/// not say, or there is no such file.</summary>
/// <remarks>Reads two small pieces of the file, whatever its size.</remarks>
function CompilerVersionOfImage(const Path: string): Integer;

/// <summary>What the nearest <c>.delphi-debugger.json</c> at or above the
/// project says about it.</summary>
/// <remarks><c>{ "delphi": "12", "projects": { "*D28.dproj": "11" } }</c>: the
/// first mask that matches the project's file name wins over the general value.</remarks>
/// <param name="ProjectFile">Full path of the project.</param>
/// <param name="SettingsFile">The file that answered; empty when none did.</param>
/// <returns>The version, or an empty string.</returns>
function SavedDelphiVersion(const ProjectFile: string; out SettingsFile: string): string;

const
  /// <summary>Name of the settings file.</summary>
  SETTINGS_FILE_NAME = '.delphi-debugger.json';

implementation

uses
  System.SysUtils, System.Classes, System.StrUtils, System.IOUtils, System.JSON, System.Masks, System.Win.Registry,
  Winapi.Windows, LaunchConfig;

const
  // ProjectVersion: community knowledge, not documented by the vendor. 18.1 and
  // 20.3 are each written by two releases.
  RELEASES: array[0..18] of TDelphiRelease = (
    (Product: '2007';  Bds: '5.0';  Compiler: 18; ProjectVersions: ''),
    (Product: '2009';  Bds: '6.0';  Compiler: 20; ProjectVersions: ''),
    (Product: '2010';  Bds: '7.0';  Compiler: 21; ProjectVersions: '12.0'),
    (Product: 'XE';    Bds: '8.0';  Compiler: 22; ProjectVersions: '12.2;12.3'),
    (Product: 'XE2';   Bds: '9.0';  Compiler: 23; ProjectVersions: '13.4'),
    (Product: 'XE3';   Bds: '10.0'; Compiler: 24; ProjectVersions: '14.3;14.4'),
    (Product: 'XE4';   Bds: '11.0'; Compiler: 25; ProjectVersions: '14.6'),
    (Product: 'XE5';   Bds: '12.0'; Compiler: 26; ProjectVersions: '15.1;15.3'),
    (Product: 'XE6';   Bds: '14.0'; Compiler: 27; ProjectVersions: '15.4'),
    (Product: 'XE7';   Bds: '15.0'; Compiler: 28; ProjectVersions: '16.0;16.1'),
    (Product: 'XE8';   Bds: '16.0'; Compiler: 29; ProjectVersions: '17.0;17.1;17.2'),
    (Product: '10';    Bds: '17.0'; Compiler: 30; ProjectVersions: '18.0;18.1'),
    (Product: '10.1';  Bds: '18.0'; Compiler: 31; ProjectVersions: '18.1;18.2'),
    (Product: '10.2';  Bds: '19.0'; Compiler: 32; ProjectVersions: '18.3;18.4'),
    (Product: '10.3';  Bds: '20.0'; Compiler: 33; ProjectVersions: '18.5;18.6;18.7;18.8'),
    (Product: '10.4';  Bds: '21.0'; Compiler: 34; ProjectVersions: '19.0;19.1;19.2'),
    (Product: '11';    Bds: '22.0'; Compiler: 35; ProjectVersions: '19.3;19.4;19.5'),
    (Product: '12';    Bds: '23.0'; Compiler: 36; ProjectVersions: '20.1;20.2;20.3'),
    (Product: '13';    Bds: '37.0'; Compiler: 37; ProjectVersions: '20.3;20.4'));

{ TDelphiRelease }

function TDelphiRelease.DisplayName: string;
begin
  Result := Format('Delphi %s (BDS %s)', [Product, Bds]);
end;

function TDelphiRelease.PackageVersion: string;
begin
  // The compiler version less 7, times ten: 36 is 290. Delphi 13 took the
  // number of its compiler, 370; before XE the two did not run in step.
  case Compiler of
    18: Result := '100';
    20: Result := '120';
    21: Result := '140';
    37..MaxInt: Result := IntToStr(Compiler * 10);
  else
    Result := IntToStr((Compiler - 7) * 10);
  end;
end;

{ TDelphiInstallation }

function TDelphiInstallation.EnvironmentBatch: string;
begin
  Result := RootDir + '\bin\rsvars.bat';
end;

function TDelphiInstallation.Exists: Boolean;
begin
  Result := RootDir <> '';
end;

function RootDirInRegistry(const Bds: string): string;

  function ReadRootDir(Root: HKEY; const Key: string): string;
  begin
    Result := '';
    var Registry := TRegistry.Create(KEY_READ or KEY_WOW64_32KEY);
    try
      Registry.RootKey := Root;
      if Registry.OpenKeyReadOnly(Key) and Registry.ValueExists('RootDir') then
        Result := ExcludeTrailingPathDelimiter(Registry.ReadString('RootDir'));
    finally
      Registry.Free;
    end;
  end;

begin
  for var Vendor in ['Embarcadero', 'CodeGear', 'Borland'] do
    for var Root in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] do begin
      Result := ReadRootDir(Root, Format('Software\%s\BDS\%s', [Vendor, Bds]));
      if (Result <> '') and TFile.Exists(Result + '\bin\rsvars.bat') then
        Exit;
    end;
  Result := '';
end;

function InstalledDelphis: TArray<TDelphiInstallation>;
begin
  Result := nil;
  for var Release in RELEASES do begin
    var Installation := Default(TDelphiInstallation);
    Installation.Release := Release;
    Installation.RootDir := RootDirInRegistry(Release.Bds);
    // A key without the files is what an uninstalled version leaves behind.
    if Installation.Exists then
      Result := Result + [Installation];
  end;
end;

// The values of the first key found: the IDE keeps them per user.
procedure ReadIdeVariables(const Bds: string; Variables: TStrings);
begin
  var Registry := TRegistry.Create(KEY_READ or KEY_WOW64_32KEY);
  try
    Registry.RootKey := HKEY_CURRENT_USER;
    for var Vendor in ['Embarcadero', 'CodeGear', 'Borland'] do begin
      if not Registry.OpenKeyReadOnly(Format('Software\%s\BDS\%s\Environment Variables', [Vendor, Bds])) then
        Continue;
      var Names := TStringList.Create;
      try
        Registry.GetValueNames(Names);
        for var Name in Names do
          if (Name <> '') and (Registry.GetDataType(Name) in [rdString, rdExpandString]) then
            Variables.AddPair(Name, Registry.ReadString(Name));
      finally
        Names.Free;
      end;
      Exit;
    end;
  finally
    Registry.Free;
  end;
end;

function ExpandedIdeValue(const Value: string; Variables: TStrings; const RootDir: string): string;
const
  // Values refer to each other a level or two deep; the limit ends a circle.
  MAX_REPLACEMENTS = 50;
begin
  Result := Value;
  for var I := 1 to MAX_REPLACEMENTS do begin
    var First := Pos('$(', Result);
    var Last := Pos(')', Result, First + 1);
    if (First = 0) or (Last = 0) then
      Exit;
    var Name := Copy(Result, First + 2, Last - First - 2);
    var Replacement := System.SysUtils.GetEnvironmentVariable(Name);
    if SameText(Name, 'BDS') then
      Replacement := RootDir
    else if Variables.IndexOfName(Name) >= 0 then
      Replacement := Variables.Values[Name];
    Result := Copy(Result, 1, First - 1) + Replacement + Copy(Result, Last + 1, MaxInt);
  end;
end;

function IdeEnvironment(const Installation: TDelphiInstallation): TArray<string>;
begin
  Result := nil;
  var Variables := TStringList.Create;
  try
    ReadIdeVariables(Installation.Release.Bds, Variables);
    for var I := 0 to Variables.Count - 1 do
      if not SameText(Variables.Names[I], 'PATH') then
        Result := Result + [Variables.Names[I] + '=' +
          ExpandedIdeValue(Variables.ValueFromIndex[I], Variables, Installation.RootDir)];
  finally
    Variables.Free;
  end;
end;

function InstallationNames(const Installed: TArray<TDelphiInstallation>): string;
begin
  Result := '';
  for var Installation in Installed do begin
    if Result <> '' then
      Result := Result + ', ';
    Result := Result + Installation.Release.DisplayName;
  end;
end;

function TryFindInstallation(const Installed: TArray<TDelphiInstallation>; const Name: string;
  out Found: TDelphiInstallation): Boolean;

  function FindBy(const Wanted: string; ByBds: Boolean): Boolean;
  begin
    for var Installation in Installed do begin
      var Known := Installation.Release.Product;
      if ByBds then
        Known := Installation.Release.Bds;
      if SameText(Known, Wanted) then begin
        Found := Installation;
        Exit(True);
      end;
    end;
    Result := False;
  end;

begin
  Found := Default(TDelphiInstallation);
  var Wanted := Name.Trim;
  for var Prefix in ['RAD Studio', 'Delphi', 'BDS'] do
    if StartsText(Prefix, Wanted) then
      Wanted := Copy(Wanted, Length(Prefix) + 1, MaxInt).Trim;
  // "12 Athens": the code name says nothing the number does not.
  var Space := Pos(' ', Wanted);
  if Space > 0 then
    Wanted := Copy(Wanted, 1, Space - 1);
  if Wanted = '' then
    Exit(False);
  if FindBy(Wanted, False) or FindBy(Wanted, True) then
    Exit(True);
  // "12.3" is an update of 12; "10.4" was matched whole above.
  var Dot := Pos('.', Wanted);
  Result := (Dot > 0) and FindBy(Copy(Wanted, 1, Dot - 1), False);
end;

// Installations whose IDE writes this ProjectVersion.
function InstallationsOfProjectVersion(const Installed: TArray<TDelphiInstallation>;
  const ProjectVersion: string): TArray<TDelphiInstallation>;
begin
  Result := nil;
  if ProjectVersion = '' then
    Exit;
  for var Installation in Installed do
    if MatchText(ProjectVersion, SplitString(Installation.Release.ProjectVersions, ';')) then
      Result := Result + [Installation];
end;

function TryInstallationOfCompiler(const Installed: TArray<TDelphiInstallation>; Compiler: Integer;
  out Found: TDelphiInstallation): Boolean;
begin
  Found := Default(TDelphiInstallation);
  if Compiler = 0 then
    Exit(False);
  for var Installation in Installed do
    if Installation.Release.Compiler = Compiler then begin
      Found := Installation;
      Exit(True);
    end;
  Result := False;
end;

function TryChooseDelphi(const Installed: TArray<TDelphiInstallation>; const Evidence: TDelphiEvidence;
  out Choice: TDelphiChoice; out Err: string): Boolean;

  function Choose(const Installation: TDelphiInstallation; const Reason: string; Uncertain: Boolean = False): Boolean;
  begin
    Choice.Installation := Installation;
    Choice.Reason       := Reason;
    Choice.Uncertain    := Uncertain;
    Result := True;
  end;

  function ChooseNamed(const Name, Reason: string): Boolean;
  begin
    var Named: TDelphiInstallation;
    if TryFindInstallation(Installed, Name, Named) then
      Exit(Choose(Named, Reason));
    Err := Format('Delphi "%s" (%s) is not installed on this machine. Installed: %s.', [Name, Reason,
      InstallationNames(Installed)]);
    Result := False;
  end;

  function ProgramAgreesWithProject(const Builder: TDelphiInstallation;
    const Savers: TArray<TDelphiInstallation>): Boolean;
  begin
    if Length(Savers) = 0 then
      Exit(True);
    for var Saver in Savers do
      if Saver.Release.Compiler = Builder.Release.Compiler then
        Exit(True);
    Result := False;
  end;

begin
  Choice := Default(TDelphiChoice);
  Err := '';
  if Length(Installed) = 0 then begin
    Err := 'No Delphi installation with a command line environment (bin\rsvars.bat) was found on this machine.';
    Exit(False);
  end;
  if Evidence.Requested <> '' then
    Exit(ChooseNamed(Evidence.Requested, 'asked for by the call'));
  if Evidence.Saved <> '' then
    Exit(ChooseNamed(Evidence.Saved, 'named in ' + Evidence.SavedIn));
  if Length(Installed) = 1 then
    Exit(Choose(Installed[0], 'the only one installed'));

  var Savers := InstallationsOfProjectVersion(Installed, Evidence.ProjectVersion);
  var Builder: TDelphiInstallation;
  if TryInstallationOfCompiler(Installed, Evidence.BuiltWithCompiler, Builder) then begin
    if ProgramAgreesWithProject(Builder, Savers) then
      Exit(Choose(Builder, 'it compiled the program already built'));
    Exit(Choose(Builder, Format('it compiled the program already built, but ProjectVersion %s was last written by %s',
      [Evidence.ProjectVersion, InstallationNames(Savers)]), True));
  end;
  if Length(Savers) = 1 then
    Exit(Choose(Savers[0], Format('ProjectVersion %s: it saved the project last', [Evidence.ProjectVersion])));
  if Length(Savers) > 1 then
    Exit(Choose(Savers[High(Savers)], Format('ProjectVersion %s is written by %s', [Evidence.ProjectVersion,
      InstallationNames(Savers)]), True));
  Result := Choose(Installed[High(Installed)], Format('nothing says which one: the project was never built, and ' +
    'ProjectVersion "%s" matches no installed version', [Evidence.ProjectVersion]), True);
end;

// ------------------------------------------------- the compiler's signature --

type
  TPeSectionHeader = packed record
    Name: array[0..7] of AnsiChar;
    VirtualSize, VirtualAddress, RawSize, RawOffset: Cardinal;
    Unused: array[0..15] of Byte;
  end;

function ReadSignatureSection(Image: TStream): RawByteString;
const
  // The text is within the first 100 bytes of the section.
  SIGNATURE_AREA = 512;
begin
  Result := '';
  var PeOffset: Cardinal := 0;
  Image.Position := $3C;
  Image.ReadBuffer(PeOffset, SizeOf(PeOffset));
  var SectionCount: Word := 0;
  var OptionalSize: Word := 0;
  Image.Position := PeOffset + 6;
  Image.ReadBuffer(SectionCount, SizeOf(SectionCount));
  Image.Position := PeOffset + 20;
  Image.ReadBuffer(OptionalSize, SizeOf(OptionalSize));
  Image.Position := Int64(PeOffset) + 24 + OptionalSize;
  for var I := 1 to SectionCount do begin
    var Section: TPeSectionHeader;
    Image.ReadBuffer(Section, SizeOf(Section));
    if Section.Name <> '.rdata' then
      Continue;
    var Size := SIGNATURE_AREA;
    if Section.RawSize < SIGNATURE_AREA then
      Size := Section.RawSize;
    SetLength(Result, Size);
    Image.Position := Section.RawOffset;
    SetLength(Result, Image.Read(Result[1], Size));
    Exit;
  end;
end;

function CompilerVersionOfImage(const Path: string): Integer;
const
  MARKER = 'compiler version ';
begin
  Result := 0;
  if not TFile.Exists(Path) then
    Exit;
  try
    var Image := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      var Text := string(ReadSignatureSection(Image));
      var P := Pos(MARKER, Text);
      if P = 0 then
        Exit;
      Inc(P, Length(MARKER));
      while (P <= Length(Text)) and CharInSet(Text[P], ['0'..'9']) do begin
        Result := Result * 10 + Ord(Text[P]) - Ord('0');
        Inc(P);
      end;
    finally
      Image.Free;
    end;
  except
    // Not an image, or one being written: it says nothing.
    on EStreamError do
      Result := 0;
  end;
end;

// ------------------------------------------------------- the saved version --

function VersionInSettings(const SettingsFile, ProjectName: string): string;
begin
  Result := '';
  var Root := TJSONObject.ParseJSONValue(StripJsonc(TFile.ReadAllText(SettingsFile)));
  try
    if not (Root is TJSONObject) then
      raise EInvalidOpException.CreateFmt('%s is not a JSON object.', [SettingsFile]);
    var Projects := TJSONObject(Root).GetValue('projects');
    if Projects is TJSONObject then
      for var Pair in TJSONObject(Projects) do
        if MatchesMask(ProjectName, Pair.JsonString.Value) then
          Exit(Pair.JsonValue.Value);
    Result := TJSONObject(Root).GetValue<string>('delphi', '');
  finally
    Root.Free;
  end;
end;

function SavedDelphiVersion(const ProjectFile: string; out SettingsFile: string): string;
begin
  Result := '';
  var Directory := ExtractFileDir(ProjectFile);
  while Directory <> '' do begin
    SettingsFile := TPath.Combine(Directory, SETTINGS_FILE_NAME);
    if TFile.Exists(SettingsFile) then begin
      Result := VersionInSettings(SettingsFile, ExtractFileName(ProjectFile));
      if Result <> '' then
        Exit;
    end;
    var Parent := ExtractFileDir(Directory);
    if SameText(Parent, Directory) then
      Break;
    Directory := Parent;
  end;
  SettingsFile := '';
end;

end.
