unit DebugBuildOptions;

// Writes the options the debugger needs into a build configuration of a
// .dproj, so that EVERY later build has them: the IDE's, a script's, ours.
//
// Passing them to one build is not enough. The compiler does not recompile a
// unit because an option changed: a Make with debug information turned on links
// a program with a .map and a .rsm in which the units compiled before have no
// line numbers (measured with Delphi 12). So the options belong to the project,
// and one full build must follow the change.
//
// The project file is edited as text, one element at a time. It is shared and
// versioned: reading and writing it as XML would rewrite its layout and drown
// the change in a diff nobody can review.

{$WARN SYMBOL_PLATFORM OFF}

interface

uses
  DelphiProject;

type
  /// <summary>One element of the project file that is added or changed.</summary>
  TOptionChange = record
    PropertyName: string;
    OldValue: string;
    NewValue: string;
    /// <summary>Where: the configuration, or the configuration on one platform.</summary>
    Scope: string;
  end;

/// <summary>The text of a project with the options set in one configuration.</summary>
/// <remarks>An option is written in the configuration's own group. Where the
/// same configuration has a group for one platform that sets it again, that
/// value is corrected too, or it would win.</remarks>
/// <param name="ProjectText">The .dproj.</param>
/// <param name="Config">Name of the configuration, such as <c>Debug</c>.</param>
/// <param name="Options">The options to set.</param>
/// <param name="Changes">Receives what changed; empty when nothing had to.</param>
/// <returns>The new text.</returns>
/// <exception cref="EInvalidOpException">The project has no such configuration.</exception>
function WithDebugOptions(const ProjectText, Config: string; const Options: TArray<TDebugOption>;
  out Changes: TArray<TOptionChange>): string;

/// <summary>Applies <c>WithDebugOptions</c> to a file, keeping its encoding.</summary>
/// <param name="Apply">False only computes the changes.</param>
/// <exception cref="EInOutError">The file is read-only.</exception>
function SetDebugOptions(const ProjectFile, Config: string; const Options: TArray<TDebugOption>; Apply: Boolean):
  TArray<TOptionChange>;

implementation

uses
  System.SysUtils, System.IOUtils, System.RegularExpressions, System.StrUtils;

type
  // The inside of a <PropertyGroup>, as positions in the project text.
  TGroupSpan = record
    First: Integer;   // first character after the opening tag
    Next: Integer;    // the opening character of the closing tag
    function Found: Boolean;
  end;

function TGroupSpan.Found: Boolean;
begin
  Result := First > 0;
end;

// The name MSBuild conditions use for a configuration: Cfg_2 for Debug, say.
function ConfigKey(const ProjectText, Config: string): string;
begin
  var Match := TRegEx.Match(ProjectText, '<BuildConfiguration Include="' + TRegEx.Escape(Config) +
    '">\s*<Key>\s*(\w+)\s*</Key>', [roIgnoreCase]);
  if not Match.Success then
    raise EInvalidOpException.CreateFmt('The project has no build configuration "%s".', [Config]);
  Result := Match.Groups[1].Value;
end;

// The group that holds the values of a key: Condition="'$(Cfg_2)'!=''". The one
// that DEFINES the key also names the configuration, so it does not match.
function FindGroup(const ProjectText, Key: string): TGroupSpan;
begin
  Result := Default(TGroupSpan);
  var Match := TRegEx.Match(ProjectText, '<PropertyGroup Condition="''\$\(' + Key + '\)''!=''''">', [roIgnoreCase]);
  if not Match.Success then
    Exit;
  Result.First := Match.Index + Match.Length;
  Result.Next  := PosEx('</PropertyGroup>', ProjectText, Result.First);
  if Result.Next = 0 then
    Result.First := 0;
end;

function LineBreakOf(const Text: string): string;
begin
  if Text.Contains(#13#10) then
    Exit(#13#10);
  Result := #10;
end;

// The white space before the group's first element, or one level more than the
// group's closing tag has.
function IndentOf(const ProjectText: string; const Group: TGroupSpan): string;
begin
  var Match := TRegEx.Match(Copy(ProjectText, Group.First, Group.Next - Group.First), '\n([ \t]*)<');
  if Match.Success then
    Exit(Match.Groups[1].Value);
  Result := '        ';
end;

function StartOfLine(const Text: string; Position: Integer): Integer;
begin
  Result := Position;
  while (Result > 1) and CharInSet(Text[Result - 1], [' ', #9]) do
    Dec(Result);
end;

function ElementPattern(const PropertyName: string): string;
begin
  Result := '(<' + PropertyName + '>)([^<]*)(</' + PropertyName + '>)|<' + PropertyName + '\s*/>';
end;

function SetInGroup(const ProjectText, Key: string; const Option: TDebugOption; AddWhenAbsent: Boolean;
  var Change: TOptionChange; out Changed: Boolean): string;
begin
  Changed := False;
  Result  := ProjectText;
  var Group := FindGroup(ProjectText, Key);
  if not Group.Found then
    Exit;
  var Body := Copy(ProjectText, Group.First, Group.Next - Group.First);
  var Element := Format('<%s>%s</%s>', [Option.PropertyName, Option.Wanted, Option.PropertyName]);
  Change.PropertyName := Option.PropertyName;
  Change.NewValue     := Option.Wanted;
  Change.OldValue     := '';
  var Match := TRegEx.Match(Body, ElementPattern(Option.PropertyName));
  if Match.Success then begin
    if Match.Groups.Count > 2 then
      Change.OldValue := Match.Groups[2].Value;
    if SameText(Change.OldValue, Option.Wanted) then
      Exit;
    Changed := True;
    var At := Group.First + Match.Index - 1;
    Exit(Copy(ProjectText, 1, At - 1) + Element + Copy(ProjectText, At + Match.Length, MaxInt));
  end;
  if not AddWhenAbsent then
    Exit;
  Changed := True;
  var InsertAt := StartOfLine(ProjectText, Group.Next);
  Result := Copy(ProjectText, 1, InsertAt - 1) + IndentOf(ProjectText, Group) + Element + LineBreakOf(ProjectText) +
    Copy(ProjectText, InsertAt, MaxInt);
end;

// A configuration without values of its own has no group. It goes before the
// first <ItemGroup>, after every other group of the project.
function WithGroup(const ProjectText, Key: string): string;
begin
  if FindGroup(ProjectText, Key).Found then
    Exit(ProjectText);
  var ItemGroup := Pos('<ItemGroup', ProjectText);
  if ItemGroup = 0 then
    raise EInvalidOpException.Create('The project file has no <ItemGroup>: its layout is not the one Delphi writes.');
  var InsertAt := StartOfLine(ProjectText, ItemGroup);
  var Indent := Copy(ProjectText, InsertAt, ItemGroup - InsertAt);
  var Break_ := LineBreakOf(ProjectText);
  Result := Copy(ProjectText, 1, InsertAt - 1) +
    Indent + '<PropertyGroup Condition="''$(' + Key + ')''!=''''">' + Break_ +
    Indent + '</PropertyGroup>' + Break_ + Copy(ProjectText, InsertAt, MaxInt);
end;

function WithDebugOptions(const ProjectText, Config: string; const Options: TArray<TDebugOption>;
  out Changes: TArray<TOptionChange>): string;
begin
  Changes := nil;
  Result  := ProjectText;
  if Length(Options) = 0 then
    Exit;
  var Key := ConfigKey(ProjectText, Config);
  Result := WithGroup(Result, Key);
  for var Option in Options do begin
    var Change: TOptionChange;
    var Changed: Boolean;
    Result := SetInGroup(Result, Key, Option, True, Change, Changed);
    if Changed then begin
      Change.Scope := Config;
      Changes := Changes + [Change];
    end;
    for var Platform in ['Win32', 'Win64'] do begin
      Result := SetInGroup(Result, Key + '_' + Platform, Option, False, Change, Changed);
      if Changed then begin
        Change.Scope := Config + ' on ' + Platform;
        Changes := Changes + [Change];
      end;
    end;
  end;
end;

function DetectEncoding(const Bytes: TBytes; out PreambleSize: Integer): TEncoding;
begin
  Result := nil;
  PreambleSize := TEncoding.GetBufferEncoding(Bytes, Result, TEncoding.ANSI);
  if PreambleSize > 0 then
    Exit;
  // XML without a preamble is UTF-8 by definition; an ANSI file with accents,
  // which is not valid UTF-8, is written back as it was.
  if TEncoding.UTF8.IsBufferValid(Bytes) then
    Result := TEncoding.UTF8;
end;

function SetDebugOptions(const ProjectFile, Config: string; const Options: TArray<TDebugOption>; Apply: Boolean):
  TArray<TOptionChange>;
begin
  var Bytes := TFile.ReadAllBytes(ProjectFile);
  var PreambleSize: Integer;
  var Encoding := DetectEncoding(Bytes, PreambleSize);
  var OldText := Encoding.GetString(Bytes, PreambleSize, Length(Bytes) - PreambleSize);
  var NewText := WithDebugOptions(OldText, Config, Options, Result);
  if not Apply or (Length(Result) = 0) then
    Exit;
  if TFileAttribute.faReadOnly in TFile.GetAttributes(ProjectFile) then
    raise EInOutError.CreateFmt('%s is read-only (not checked out for editing?): nothing was changed.', [ProjectFile]);
  TFile.WriteAllBytes(ProjectFile, Copy(Bytes, 0, PreambleSize) + Encoding.GetBytes(NewText));
end;

end.
