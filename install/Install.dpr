program Install;

// Interactive installer for the Delphi Debugger (Win32/Win64) VS Code extension.
// Resolves the repository root from its own location, ensures the DAP adapter
// executable is built, stages it next to the extension manifest, then installs
// the extension into every detected VS Code-family editor (VS Code, Insiders,
// Cursor, Windsurf, VSCodium, Trae) through that editor's CLI
// (<cli> --install-extension). The .vsix installed is the one vsce packaged
// (scripts\build_vsix.bat, bundled next to this exe in the setup zip) - the
// same file that goes to the Marketplace - and only when none is bundled does
// the installer package the folder itself. Recent builds (1.96+) no longer load
// extensions merely copied into the extensions directory, so a real VSIX install
// is preferred; a folder copy is used only when an editor is present but its CLI
// is not on PATH. When no editor is detected the installer prints download links
// and the manual install command instead of blocking on a prompt.
//
// The extension used to be sideloaded under the id `local.delphi-win64-debug`;
// it is now `mca-software.delphi-debugger`. Two installs contributing the same
// debug types make every session start ask which one to use, so the old id is
// uninstalled through the editor's CLI and any leftover folder deleted before
// the new one goes in.

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  System.Classes,
  System.Math,
  System.RegularExpressions,
  System.Zip,
  System.Generics.Collections,
  System.JSON,
  Winapi.Windows;

type
  TVsixInfo = record
    Name: string;
    Publisher: string;
    Version: string;
    DisplayName: string;
    Description: string;
    Engine: string;
  end;

  // One VS Code-family editor the VSIX can be installed into. All of these
  // accept the same VSIX format via "<Cli> --install-extension". ExtSubdir is
  // the per-editor profile directory under %USERPROFILE% (best-effort, used
  // only for detection and the legacy folder-copy fallback).
  TEditorTarget = record
    DisplayName: string;
    Cli: string;
    ExtSubdir: string;
    DownloadUrl: string;
  end;

  // What an editor's own extensions.json records about this extension.
  // Source 'gallery' is a Marketplace install, which the editor keeps updated;
  // 'vsix' is this installer's copy or a hand-installed .vsix, which the
  // editor pins and never updates.
  TInstalledCopy = record
    Found: Boolean;
    Version: string;
    Source: string;
  end;

const
  EXTENSION_FOLDER = 'mca-software.delphi-debugger';
  EXTENSION_ID     = 'mca-software.delphi-debugger';
  OLD_EXTENSION_ID = 'local.delphi-win64-debug';
  // Aligned with the extension's own command and with register-mcp.ps1.
  MCP_SERVER_NAME  = 'delphi-debugger';

  FamilyEditors: array[0..5] of TEditorTarget = (
    (DisplayName: 'Visual Studio Code'; Cli: 'code';          ExtSubdir: '.vscode';          DownloadUrl: 'https://code.visualstudio.com/'),
    (DisplayName: 'VS Code Insiders';   Cli: 'code-insiders';  ExtSubdir: '.vscode-insiders'; DownloadUrl: 'https://code.visualstudio.com/insiders/'),
    (DisplayName: 'Cursor';             Cli: 'cursor';         ExtSubdir: '.cursor';          DownloadUrl: 'https://cursor.com/'),
    (DisplayName: 'Windsurf';           Cli: 'windsurf';       ExtSubdir: '.windsurf';        DownloadUrl: 'https://windsurf.com/'),
    (DisplayName: 'VSCodium';           Cli: 'codium';         ExtSubdir: '.vscode-oss';      DownloadUrl: 'https://vscodium.com/'),
    (DisplayName: 'Trae';               Cli: 'trae';           ExtSubdir: '.trae';            DownloadUrl: 'https://www.trae.ai/')
  );

function ExeDir: string;
begin
  Result := TPath.GetDirectoryName(ParamStr(0));
end;

function RepoRoot: string;
begin
  Result := TPath.GetFullPath(TPath.Combine(ExeDir, '..'));
end;

function StageDir: string;
begin
  Result := TPath.Combine(ExeDir, EXTENSION_FOLDER);
end;

// The .vsix vsce packaged, when the setup zip bundles one next to this exe.
// Empty when none: the installer then packages the staged folder itself.
function BundledVsixPath: string;
begin
  Result := '';
  var Candidates := TDirectory.GetFiles(ExeDir, EXTENSION_ID + '-*.vsix');
  if Length(Candidates) = 0 then
    Exit;
  TArray.Sort<string>(Candidates);
  Result := Candidates[High(Candidates)];
end;

function AdapterExePath: string;
begin
  Result := TPath.Combine(RepoRoot,
    'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe');
end;

function AdapterSourcePath: string;
begin
  Result := TPath.Combine(RepoRoot,
    'VisualStudioCodeDelphiDebugger\VisualStudioCodeDelphiDebugger.dpr');
end;

// Portable (distributed zip) layout: the adapter is bundled next to the
// installer and there is no repository to build from. Repository layout: the
// adapter is copied from the build output on every run.
//
// The test is the adapter's SOURCE, never the staged executable. Staging writes
// that executable into the repository, so a repository that had been installed
// from once looked portable from then on, and every later install shipped the
// executable staged by the FIRST one - silently, since nothing else about the
// install differs. That is how an adapter predating `--list-processes` reached
// an extension whose process picker needs it: the picker ran it, the old binary
// saw an argument it did not know, fell through to its stdio DAP loop, and hung
// until the picker's timeout.
function IsPortable: Boolean;
begin
  Result := not TFile.Exists(AdapterSourcePath)
        and TFile.Exists(TPath.Combine(StageDir, 'VisualStudioCodeDelphiDebugger.exe'))
        and TFile.Exists(TPath.Combine(StageDir, 'package.json'));
end;

function UserProfile: string;
begin
  Result := GetEnvironmentVariable('USERPROFILE');
end;

function AskYesNo(const Prompt: string; DefaultYes: Boolean): Boolean;
begin
  var Hint := 'y/N';
  if DefaultYes then
    Hint := 'Y/n';
  Write(Prompt + ' [' + Hint + '] ');
  var Line := '';
  Readln(Line);
  Line := Line.Trim.ToLower;
  if Line = '' then
    Exit(DefaultYes);
  Result := (Line = 'y') or (Line = 'yes');
end;

function RunAndWait(const CommandLine: string): Cardinal;
begin
  var Si: TStartupInfo;
  FillChar(Si, SizeOf(Si), 0);
  Si.cb := SizeOf(Si);
  var Pi: TProcessInformation;
  var Cmd := CommandLine;
  UniqueString(Cmd); // CreateProcess may write to the command-line buffer
  if not CreateProcess(nil, PChar(Cmd), nil, nil, True, 0, nil, nil, Si, Pi) then
    RaiseLastOSError;
  try
    WaitForSingleObject(Pi.hProcess, INFINITE);
    GetExitCodeProcess(Pi.hProcess, Result);
  finally
    CloseHandle(Pi.hProcess);
    CloseHandle(Pi.hThread);
  end;
end;

procedure EnsureAdapterBuilt;
begin
  if TFile.Exists(AdapterExePath) then
    Exit;
  Writeln('Adapter executable not found:');
  Writeln('  ' + AdapterExePath);
  if not AskYesNo('Build it now (runs scripts/build_dap.bat)?', True) then
    raise Exception.Create('Adapter executable is required. Build it and re-run.');
  var ExitCode := RunAndWait('cmd.exe /c "' + TPath.Combine(RepoRoot, 'scripts\build_dap.bat') + '"');
  if (ExitCode <> 0) or not TFile.Exists(AdapterExePath) then
    raise Exception.Create('Build failed; adapter executable still missing.');
end;

procedure StageFiles;
begin
  if not TFile.Exists(TPath.Combine(StageDir, 'package.json')) then
    raise Exception.Create('Missing package.json in ' + StageDir);
  TFile.Copy(AdapterExePath,
    TPath.Combine(StageDir, 'VisualStudioCodeDelphiDebugger.exe'), True);
  Writeln('Staged adapter into ' + StageDir);
end;

// ------------------------------- Zydis DLL -----------------------------------
// Optional disassembly backend (docs/DISASSEMBLY_PLAN.md increment 7). Both the
// adapter and the MCP server already look for it NEXT TO THEIR OWN exe first
// (DapServer.pas / McpServer.pas ResolveZydisDllPath), so staging only needs
// to place the DLL (and its MIT licence text, "ships alongside" per the plan)
// beside each installed executable. A missing DLL here is NOT an install
// failure -- ZydisTryLoad fails closed and the feature reports UNAVAILABLE,
// exactly like a missing DLL does inside the build tree.
function ZydisDllSourcePath: string;
begin
  Result := TPath.Combine(ExeDir, 'Zydis.dll');   // bundled (portable zip: next to Setup.exe)
  if TFile.Exists(Result) then
    Exit;
  Result := TPath.Combine(RepoRoot, 'ThirdParty\Zydis\bin\x64\Zydis.dll'); // repository
end;

function ZydisLicenseSourcePath: string;
begin
  Result := TPath.Combine(ExeDir, 'Zydis-LICENSE.txt');
  if TFile.Exists(Result) then
    Exit;
  Result := TPath.Combine(RepoRoot, 'ThirdParty\Zydis\LICENSE');
end;

procedure CopyZydisIfAvailable(const DestDir: string);
begin
  var Dll := ZydisDllSourcePath;
  if not TFile.Exists(Dll) then begin
    Writeln('NOTE: Zydis.dll not found; disassembly will report UNAVAILABLE in this install (' + DestDir + ').');
    Exit;
  end;
  TFile.Copy(Dll, TPath.Combine(DestDir, 'Zydis.dll'), True);
  var Lic := ZydisLicenseSourcePath;
  if TFile.Exists(Lic) then
    TFile.Copy(Lic, TPath.Combine(DestDir, 'Zydis-LICENSE.txt'), True);
end;

// ---------------------------- Timing runtime ---------------------------------
// The DLLs the MCP server loads into a program it times by routine
// (DebuggerCoreTimingProfiler.pas looks for them beside its own exe first):
// beside the server they go, from beside the installer (portable zip) or from
// the build output. Missing is a note, not a failure: timing then reports
// the runtime missing, everything else works.
procedure CopyTimingRuntime(const DestDir: string);
begin
  for var Name in ['DelphiProfRt64.dll', 'DelphiProfRt32.dll'] do begin
    var Source := TPath.Combine(ExeDir, Name);
    if not TFile.Exists(Source) then
      Source := TPath.Combine(RepoRoot, 'MCPDebuggerWin64Debug' + Name);
    if not TFile.Exists(Source) then begin
      Writeln('NOTE: ' + Name + ' not found; routine timing will report its runtime missing in this install.');
      Continue;
    end;
    TFile.Copy(Source, TPath.Combine(DestDir, Name), True);
  end;
end;

// ------------------------------- MCP server ---------------------------------
// The MCP server is a standalone stdio exe. Claude Code gets it as a plugin
// (register-mcp.ps1 -Plugin: the same one the extension installs, with its
// skills), which also replaces the registration earlier installers made. The
// exe is still copied to a stable per-user location, surviving deletion of the
// installer/zip, for agents that are configured on it by hand.

// Portable (zip): bundled next to the installer. Repository: the build output.
function McpSourceExe: string;
begin
  Result := TPath.Combine(ExeDir, 'DelphiDebuggerMcp.exe');
  if TFile.Exists(Result) then
    Exit;
  Result := TPath.Combine(RepoRoot, 'MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe');
end;

function McpInstallDir: string;
begin
  Result := TPath.Combine(GetEnvironmentVariable('LOCALAPPDATA'), 'DelphiWin64Debugger');
end;

// Portable (zip): next to the installer, where scripts\build_setup_zip.bat puts
// it. Repository: scripts\. The two differ on purpose; when the repository
// script moved into scripts\, the portable path was moved with it, and every
// installer from 0.7.0 to 0.7.2 skipped the registration it was run for.
function RegisterScriptPath: string;
begin
  Result := TPath.Combine(ExeDir, 'register-mcp.ps1');            // bundled (portable)
  if TFile.Exists(Result) then
    Exit;
  Result := TPath.Combine(RepoRoot, 'scripts\register-mcp.ps1'); // repository
end;

procedure EnsureMcpBuilt;
begin
  if TFile.Exists(McpSourceExe) then
    Exit;
  Writeln('MCP server executable not found:');
  Writeln('  ' + McpSourceExe);
  if not AskYesNo('Build it now (runs scripts/build_mcp.bat)?', True) then
    raise Exception.Create('MCP server executable is required. Build it and re-run.');
  var ExitCode := RunAndWait('cmd.exe /c "' + TPath.Combine(RepoRoot, 'scripts\build_mcp.bat') + '"');
  if (ExitCode <> 0) or not TFile.Exists(McpSourceExe) then
    raise Exception.Create('Build failed; MCP server executable still missing.');
end;

// Copies through the Win32 CopyFile, which opens the source with the sharing a
// RUNNING executable already has. TFile.Copy asks to deny writers and is
// refused, so installing while the MCP server is connected to Claude Code or
// VS Code failed with "the file is used by another process" - naming the source,
// which is the confusing half: nobody expects reading a running exe to be the
// problem.
//
// A locked DESTINATION is a different matter and still fails: that is the
// server itself, and it has to be stopped.
procedure CopyOverExecutable(const Source, Dest: string);
begin
  if CopyFile(PChar(Source), PChar(Dest), False) then
    Exit;
  var Error := GetLastError;
  if Error = ERROR_SHARING_VIOLATION then
    raise Exception.CreateFmt(
      '%s is running and holds %s. Disconnect it (in Claude Code: /mcp, then reconnect ' +
      'after this finishes) and re-run the installer.',
      [TPath.GetFileName(Dest), Dest]);
  raise Exception.CreateFmt('Cannot copy %s to %s: %s', [Source, Dest, SysErrorMessage(Error)]);
end;

procedure RegisterMcp;
begin
  EnsureMcpBuilt;
  TDirectory.CreateDirectory(McpInstallDir);
  var Dest := TPath.Combine(McpInstallDir, 'DelphiDebuggerMcp.exe');
  CopyOverExecutable(McpSourceExe, Dest);
  Writeln('Installed MCP server: ' + Dest);
  CopyZydisIfAvailable(McpInstallDir);
  CopyTimingRuntime(McpInstallDir);

  var Script := RegisterScriptPath;
  if not TFile.Exists(Script) then begin
    Writeln('register-mcp.ps1 not found (' + Script + '); the Claude Code plugin is not installed.');
    Writeln('In Claude Code:  /plugin marketplace add csm101/claude-plugins');
    Writeln('                 /plugin install delphi-debugger-profiler@mca-software');
    Exit;
  end;
  RunAndWait(Format('cmd.exe /c powershell -NoProfile -ExecutionPolicy Bypass -File "%s" "%s" -Plugin',
    [Script, Dest]));
end;

function ReadVsixInfo: TVsixInfo;
begin
  var ManifestPath := TPath.Combine(StageDir, 'package.json');
  if not TFile.Exists(ManifestPath) then
    raise Exception.Create('Missing package.json in ' + StageDir);

  var Json := TJSONObject.ParseJSONValue(TFile.ReadAllText(ManifestPath, TEncoding.UTF8)) as TJSONObject;
  if Json = nil then
    raise Exception.Create('Invalid package.json in ' + StageDir);
  try
    Result.Name := Json.GetValue<string>('name', '');
    Result.Publisher := Json.GetValue<string>('publisher', '');
    Result.Version := Json.GetValue<string>('version', '');
    Result.DisplayName := Json.GetValue<string>('displayName', Result.Name);
    Result.Description := Json.GetValue<string>('description', Result.DisplayName);
    Result.Engine := '^1.80.0';
    var Engines := Json.GetValue('engines') as TJSONObject;
    if Engines <> nil then
      Result.Engine := Engines.GetValue<string>('vscode', Result.Engine);
  finally
    Json.Free;
  end;

  if (Result.Name = '') or (Result.Publisher = '') or (Result.Version = '') then
    raise Exception.Create('package.json is missing name, publisher or version.');
end;

function XmlEscape(const S: string): string;
begin
  Result := S;
  Result := StringReplace(Result, '&', '&amp;', [rfReplaceAll]);
  Result := StringReplace(Result, '<', '&lt;', [rfReplaceAll]);
  Result := StringReplace(Result, '>', '&gt;', [rfReplaceAll]);
  Result := StringReplace(Result, '"', '&quot;', [rfReplaceAll]);
end;

// Every part of an OPC package must have a declared content type, so a file
// whose extension is missing here is dropped or makes the .vsix invalid. The
// list is therefore DERIVED from what is actually staged rather than written by
// hand: a hand-kept list silently stops covering the package the first time
// someone adds a file type to it, and the failure surfaces only at install time
// on the user's machine.
function BuildContentTypesXml: string;

  function ContentTypeFor(const Ext: string): string;
  begin
    if Ext = 'json' then Exit('application/json');
    if Ext = 'js'   then Exit('text/javascript');
    if Ext = 'css'  then Exit('text/css');
    if Ext = 'html' then Exit('text/html');
    if Ext = 'md'   then Exit('text/markdown');
    if Ext = 'txt'  then Exit('text/plain');
    if Ext = 'svg'  then Exit('image/svg+xml');
    if Ext = 'png'  then Exit('image/png');
    Result := 'application/octet-stream';
  end;

begin
  var Seen := TStringList.Create;
  try
    Seen.Sorted     := True;
    Seen.Duplicates := dupIgnore;
    Seen.CaseSensitive := False;
    Seen.Add('vsixmanifest');
    for var FilePath in TDirectory.GetFiles(StageDir, '*', TSearchOption.soAllDirectories) do begin
      var Ext := TPath.GetExtension(FilePath).TrimLeft(['.']).ToLower;
      if Ext <> '' then
        Seen.Add(Ext);
    end;

    Result :=
      '<?xml version="1.0" encoding="utf-8"?>'#13#10 +
      '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'#13#10;
    for var Ext in Seen do
      Result := Result + Format('  <Default Extension="%s" ContentType="%s" />'#13#10,
        [XmlEscape(Ext), ContentTypeFor(Ext)]);
    Result := Result + '</Types>'#13#10;
  finally
    Seen.Free;
  end;
end;

function BuildVsixManifestXml(const Info: TVsixInfo): string;
begin
  Result :=
    '<?xml version="1.0" encoding="utf-8"?>'#13#10 +
    '<PackageManifest Version="2.0.0" ' +
      'xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" ' +
      'xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">'#13#10 +
    '  <Metadata>'#13#10 +
    Format('    <Identity Language="en-US" Id="%s" Version="%s" Publisher="%s" />'#13#10,
      [XmlEscape(Info.Name), XmlEscape(Info.Version), XmlEscape(Info.Publisher)]) +
    Format('    <DisplayName>%s</DisplayName>'#13#10, [XmlEscape(Info.DisplayName)]) +
    Format('    <Description xml:space="preserve">%s</Description>'#13#10, [XmlEscape(Info.Description)]) +
    '    <Tags>delphi,pascal,debugger,mcp</Tags>'#13#10 +
    '    <Categories>Debuggers</Categories>'#13#10 +
    '    <License>extension/LICENSE</License>'#13#10 +
    '    <Icon>extension/icon.png</Icon>'#13#10 +
    '    <Properties>'#13#10 +
    Format('      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="%s" />'#13#10,
      [XmlEscape(Info.Engine)]) +
    '    </Properties>'#13#10 +
    '  </Metadata>'#13#10 +
    '  <Installation>'#13#10 +
    '    <InstallationTarget Id="Microsoft.VisualStudio.Code" />'#13#10 +
    '  </Installation>'#13#10 +
    '  <Dependencies/>'#13#10 +
    '  <Assets>'#13#10 +
    '    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true" />'#13#10 +
    '  </Assets>'#13#10 +
    '</PackageManifest>'#13#10;
end;

// Packages the staged extension folder into an OPC/VSIX zip:
//   [Content_Types].xml          (root)
//   extension.vsixmanifest       (root)
//   extension/<staged files>     (whatever is in StageDir, recursively:
//                                 manifest, adapter exe, extension scripts,
//                                 webview assets)
// Returns the path to the generated .vsix in the temp directory.
function BuildVsix(const Info: TVsixInfo): string;
begin
  var VsixPath := TPath.Combine(TPath.GetTempPath,
    Format('%s.%s-%s.vsix', [Info.Publisher, Info.Name, Info.Version]));
  if TFile.Exists(VsixPath) then
    TFile.Delete(VsixPath);

  var Zip := TZipFile.Create;
  try
    Zip.Open(VsixPath, zmWrite);
    Zip.Add(TEncoding.UTF8.GetBytes(BuildContentTypesXml), '[Content_Types].xml');
    Zip.Add(TEncoding.UTF8.GetBytes(BuildVsixManifestXml(Info)), 'extension.vsixmanifest');
    for var FilePath in TDirectory.GetFiles(StageDir, '*', TSearchOption.soAllDirectories) do begin
      var Rel := FilePath.Substring(StageDir.Length).TrimLeft(['\', '/']);
      Rel := StringReplace(Rel, '\', '/', [rfReplaceAll]);
      Zip.Add(FilePath, 'extension/' + Rel);
    end;
    Zip.Close;
  finally
    Zip.Free;
  end;
  Result := VsixPath;
end;

// True if ACommand resolves on PATH (used to detect an editor's CLI launcher).
function CommandOnPath(const ACommand: string): Boolean;
begin
  Result := RunAndWait(Format('cmd.exe /c where %s >nul 2>nul', [ACommand])) = 0;
end;

function EditorParentDir(const Target: TEditorTarget): string;
begin
  Result := TPath.Combine(UserProfile, Target.ExtSubdir);
end;

function EditorExtensionsDir(const Target: TEditorTarget): string;
begin
  Result := TPath.Combine(EditorParentDir(Target), 'extensions');
end;

// The editor's record of this extension: extensions.json beside the extension
// folders. The editor drops an entry there at uninstall time, while the folder
// stays until it restarts, so the entry is what says "installed". A file that
// cannot be read or parsed counts as "not found".
function InstalledCopyIn(const AExtensionsDir: string): TInstalledCopy;
begin
  Result := Default(TInstalledCopy);
  var ListPath := TPath.Combine(AExtensionsDir, 'extensions.json');
  if not TFile.Exists(ListPath) then
    Exit;
  var Text: string;
  try
    Text := TFile.ReadAllText(ListPath, TEncoding.UTF8);
  except
    Exit;   // being rewritten by the editor this very moment
  end;
  var Json := TJSONObject.ParseJSONValue(Text);   // nil when not JSON
  try
    if not (Json is TJSONArray) then
      Exit;
    for var Item in TJSONArray(Json) do begin
      var Id := '';
      if not Item.TryGetValue<string>('identifier.id', Id) or not SameText(Id, EXTENSION_ID) then
        Continue;
      Result.Found := True;
      Item.TryGetValue<string>('version', Result.Version);
      Item.TryGetValue<string>('metadata.source', Result.Source);
      Exit;
    end;
  finally
    Json.Free;
  end;
end;

// >0 when A is newer, <0 when B is, 0 when equal. Dotted numbers; a part that
// is not a number counts as 0 (the rule of the extension's updateCheck.js).
function CompareVersions(const A, B: string): Integer;

  function PartOf(const Parts: TArray<string>; Index: Integer): Integer;
  begin
    if Index >= Length(Parts) then
      Exit(0);
    Result := StrToIntDef(Parts[Index].Trim, 0);
  end;

begin
  var Left := A.Split(['.']);
  var Right := B.Split(['.']);
  for var I := 0 to Max(Length(Left), Length(Right)) - 1 do begin
    Result := CompareValue(PartOf(Left, I), PartOf(Right, I));
    if Result <> 0 then
      Exit;
  end;
  Result := 0;
end;

// Whether this installer may put its copy into an editor that already has the
// extension. A Marketplace copy is the editor's to update, and installing this
// .vsix over it would pin it there for good: the rule is to uninstall one
// before installing the other. A newer copy is never downgraded.
function MayInstallOver(const Target: TEditorTarget; const Existing: TInstalledCopy;
  const BundledVersion: string): Boolean;
begin
  if not Existing.Found then
    Exit(True);
  if SameText(Existing.Source, 'gallery') then begin
    Writeln(Format('%s has Delphi Debugger %s from the Marketplace, which keeps it updated: left as it is.',
      [Target.DisplayName, Existing.Version]));
    Writeln('  To use this installer''s copy instead, uninstall it in the Extensions view, then run Setup again.');
    Exit(False);
  end;
  if CompareVersions(Existing.Version, BundledVersion) > 0 then begin
    Writeln(Format('%s has Delphi Debugger %s, newer than this installer''s %s: not downgraded.',
      [Target.DisplayName, Existing.Version, BundledVersion]));
    Writeln('  To go back to this version, uninstall it in the Extensions view first.');
    Exit(False);
  end;
  Result := True;
end;

// An editor counts as present if its CLI is on PATH or its profile directory
// exists (the CLI is not always added to PATH by the editor's own installer).
function EditorDetected(const Target: TEditorTarget): Boolean;
begin
  Result := CommandOnPath(Target.Cli) or TDirectory.Exists(EditorParentDir(Target));
end;

function DetectedEditors: TArray<TEditorTarget>;
begin
  Result := [];
  for var Target in FamilyEditors do
    if EditorDetected(Target) then
      Result := Result + [Target];
end;

// Installs the VSIX through one editor's command-line launcher
// (<Cli> --install-extension). Returns True on success.
function InstallViaCli(const ACli, AVsixPath: string): Boolean;
begin
  Writeln(Format('Installing via %s --install-extension ...', [ACli]));
  Result := RunAndWait(Format('cmd.exe /c %s --install-extension "%s" --force', [ACli, AVsixPath])) = 0;
  if Result then
    Writeln(Format('Installed via %s CLI.', [ACli]));
end;

// The Hex Editor extension USED to be installed here, because VS Code's own
// "View Binary Data" pane comes from it rather than from the editor. The
// extension now ships its own memory view -- which reads through the same
// adapter requests and does what the built-in pane cannot (scroll before the
// value, mark its extent, highlight what changed) -- and the built-in pane is
// switched off by default, so installing a marketplace extension nobody is
// going to use is worse than doing nothing. Anyone who turns
// `delphi-win64.stockMemoryView` back on can install it themselves; the setting
// says so.

// Deletes every folder under one editor's extensions dir that belongs to the
// old sideloaded id (`local.delphi-win64-debug`, versioned or not) or is an
// un-versioned folder copy of the new one. A real VSIX install creates a
// version-suffixed folder, and anything else left there would contribute the
// same debug types twice.
procedure RemoveLeftoverFolders(const AExtensionsDir: string);
begin
  if not TDirectory.Exists(AExtensionsDir) then
    Exit;
  var Leftovers := TDirectory.GetDirectories(AExtensionsDir, OLD_EXTENSION_ID + '*');
  var Unversioned := TPath.Combine(AExtensionsDir, EXTENSION_FOLDER);
  if TDirectory.Exists(Unversioned) then
    Leftovers := Leftovers + [Unversioned];
  for var Folder in Leftovers do begin
    try
      TDirectory.Delete(Folder, True);
      Writeln('Removed leftover extension folder: ' + Folder);
    except
      on E: Exception do
        Writeln('Could not remove ' + Folder + ' (' + E.Message + '); close the editor and delete it by hand.');
    end;
  end;
end;

// The old sideloaded id, uninstalled through the editor's own CLI so its
// registry (extensions.json) forgets it too. The command fails harmlessly when
// nothing is installed under that id.
procedure UninstallOldSideloadedCopy(const ACli: string);
begin
  if RunAndWait(Format('cmd.exe /c %s --uninstall-extension %s >nul 2>nul', [ACli, OLD_EXTENSION_ID])) = 0 then
    Writeln('Uninstalled the old sideloaded extension (' + OLD_EXTENSION_ID + ').');
end;

// Printed when no VS Code-family editor is found: list download links and the
// manual install command instead of blocking on a folder prompt.
procedure PrintNoEditorInstructions(const AVsixPath: string);
begin
  Writeln('No VS Code-family editor was detected on this system.');
  Writeln('');
  Writeln('The extension package has been built here:');
  Writeln('  ' + AVsixPath);
  Writeln('');
  Writeln('Install one of these editors, then re-run this installer:');
  for var Target in FamilyEditors do
    Writeln(Format('  %-20s %s', [Target.DisplayName, Target.DownloadUrl]));
  Writeln('');
  Writeln('Or install the VSIX manually once an editor CLI is on PATH, e.g.:');
  Writeln(Format('  code --install-extension "%s" --force', [AVsixPath]));
end;

function ChooseEditors(const Detected: TArray<TEditorTarget>): TArray<TEditorTarget>;
begin
  if Length(Detected) = 1 then begin
    Writeln('Target editor: ' + Detected[0].DisplayName);
    Exit(Detected);
  end;
  Writeln('Detected editors:');
  for var I := 0 to High(Detected) do
    Writeln(Format('  %d) %s', [I + 1, Detected[I].DisplayName]));
  Writeln('  a) all');
  Write('Choose [a]: ');
  var Sel := '';
  Readln(Sel);
  Sel := Sel.Trim.ToLower;
  if (Sel = '') or (Sel = 'a') then
    Exit(Detected);
  var Idx := StrToIntDef(Sel, 0);
  if (Idx < 1) or (Idx > Length(Detected)) then
    raise Exception.Create('Invalid selection.');
  Result := [Detected[Idx - 1]];
end;

procedure InstallInto(const ExtensionsDir: string);
begin
  TDirectory.CreateDirectory(ExtensionsDir);
  var Target := TPath.Combine(ExtensionsDir, EXTENSION_FOLDER);
  var Updating := TDirectory.Exists(Target);
  if Updating then begin
    if not AskYesNo('Update existing installation at ' + Target + '?', True) then begin
      Writeln('Skipped ' + Target);
      Exit;
    end;
    TDirectory.Delete(Target, True);
  end;
  TDirectory.Copy(StageDir, Target);
  if Updating then
    Writeln('Updated: ' + Target)
  else
    Writeln('Installed: ' + Target);
end;

// Installs the extension into one detected editor. Prefers the editor's CLI
// (works on current builds); falls back to a folder copy only when the CLI is
// not on PATH. Returns False when the editor keeps a copy this installer must
// not replace (see MayInstallOver).
function InstallForEditor(const Target: TEditorTarget; const AVsixPath, ABundledVersion: string): Boolean;
begin
  Writeln('--- ' + Target.DisplayName + ' ---');
  Result := MayInstallOver(Target, InstalledCopyIn(EditorExtensionsDir(Target)), ABundledVersion);
  if not Result then
    Exit;
  if CommandOnPath(Target.Cli) then begin
    UninstallOldSideloadedCopy(Target.Cli);
    RemoveLeftoverFolders(EditorExtensionsDir(Target));
    if not InstallViaCli(Target.Cli, AVsixPath) then
      Writeln('CLI install failed for ' + Target.DisplayName + '.');
    Exit;
  end;

  Writeln(Format('%s CLI not on PATH; falling back to folder copy.', [Target.Cli]));
  Writeln('Recent builds may ignore folder-copied extensions. If the debug type');
  Writeln('"delphi" is still reported as unsupported, put the editor CLI on');
  Writeln('PATH and run:');
  Writeln(Format('  %s --install-extension "%s" --force', [Target.Cli, AVsixPath]));
  RemoveLeftoverFolders(EditorExtensionsDir(Target));
  InstallInto(EditorExtensionsDir(Target));
end;

procedure InstallMcpServer;
begin
  Writeln('');
  Writeln('--- MCP debug server (Claude Code) ---');
  // Its own failure domain: the extension is installed by this point, and
  // reporting the whole install as failed - skipping the "reload the editor"
  // instruction with it - is worse than reporting the part that did fail.
  if not AskYesNo('Also install the MCP debug server and its Claude Code plugin?', True) then
    Exit;
  try
    RegisterMcp;
  except
    on E: Exception do begin
      Writeln('MCP server NOT installed: ' + E.Message);
      Writeln('The VS Code extension is installed and usable; re-run the installer for the MCP server.');
    end;
  end;
end;

procedure InstallEverything;
begin
  if IsPortable then begin
    Writeln('Mode: portable (bundled adapter)');
  end
  else begin
    Writeln('Mode: repository (' + RepoRoot + ')');
    EnsureAdapterBuilt;
    StageFiles;
  end;
  // Idempotent either way: portable mode's StageDir already carries
  // Zydis.dll from the zip (scripts/build_setup_zip.bat stages it into
  // the extension folder before zipping); repository mode needs it copied
  // here since StageFiles above only staged the adapter exe.
  CopyZydisIfAvailable(StageDir);
  Writeln('');

  var Info := ReadVsixInfo;
  var VsixPath := BundledVsixPath;
  if VsixPath <> '' then
    Writeln('Using the packaged VSIX: ' + VsixPath)
  else begin
    VsixPath := BuildVsix(Info);
    Writeln('Built VSIX: ' + VsixPath);
  end;
  Writeln('');

  // An editor that keeps its own copy (from the Marketplace, or newer than
  // this one) also keeps the MCP server: that copy refreshes the stable folder
  // and the Claude Code registration itself, and this installer's older server
  // would only be swapped back at the editor's next start.
  var KeptBy := '';
  var Detected := DetectedEditors;
  if Length(Detected) = 0 then
    PrintNoEditorInstructions(VsixPath)
  else
    for var Target in ChooseEditors(Detected) do
      if not InstallForEditor(Target, VsixPath, Info.Version) then
        KeptBy := Target.DisplayName;

  if KeptBy = '' then
    InstallMcpServer
  else begin
    Writeln('');
    Writeln('MCP debug server: left to the extension already installed in ' + KeptBy +
      ', which keeps it and the Claude Code plugin up to date.');
  end;

  Writeln('');
  Writeln('Done. Reload the editor (Ctrl+Shift+P -> Developer: Reload Window).');
end;

// The files this installer and the extension put in the stable MCP folder:
// the server, its companions, and copies a refresh parked as *.oldN.
function IsMcpInstallFile(const FileName: string): Boolean;
begin
  for var Name in ['DelphiDebuggerMcp.exe', 'Zydis.dll', 'Zydis-LICENSE.txt', 'DelphiProfRt64.dll',
                   'DelphiProfRt32.dll'] do
    if SameText(FileName, Name) then
      Exit(True);
  Result := TRegEx.IsMatch(FileName, '\.old\d+$', [roIgnoreCase]);
end;

procedure RemoveMcpInstallDir;
begin
  var Dir := McpInstallDir;
  if not TDirectory.Exists(Dir) then
    Exit;
  for var FilePath in TDirectory.GetFiles(Dir) do begin
    if not IsMcpInstallFile(TPath.GetFileName(FilePath)) then
      Continue;
    if DeleteFile(PChar(FilePath)) then
      Writeln('Deleted ' + FilePath)
    else
      Writeln('Could not delete ' + FilePath + ' (in use: close Claude Code, then delete it by hand).');
  end;
  if RemoveDirectory(PChar(Dir)) then
    Writeln('Removed ' + Dir);
end;

// Uninstalls the extension from one editor, if this installer may. Returns
// False when the editor keeps a copy: one from the Marketplace (the editor's
// own), or one that cannot be removed without the editor's CLI.
function UninstallFromEditor(const Target: TEditorTarget): Boolean;
begin
  var Existing := InstalledCopyIn(EditorExtensionsDir(Target));
  if not Existing.Found then
    Exit(True);
  if SameText(Existing.Source, 'gallery') then begin
    Writeln(Format('%s: Delphi Debugger %s comes from the Marketplace - uninstall it in the Extensions view.',
      [Target.DisplayName, Existing.Version]));
    Exit(False);
  end;
  if not CommandOnPath(Target.Cli) then begin
    Writeln(Format('%s: %s CLI not on PATH - uninstall Delphi Debugger in the Extensions view.',
      [Target.DisplayName, Target.Cli]));
    Exit(False);
  end;
  Result := RunAndWait(Format('cmd.exe /c %s --uninstall-extension %s', [Target.Cli, EXTENSION_ID])) = 0;
  if Result then
    Writeln(Format('%s: Delphi Debugger %s uninstalled.', [Target.DisplayName, Existing.Version]))
  else
    Writeln(Format('%s: %s --uninstall-extension failed.', [Target.DisplayName, Target.Cli]));
end;

// Setup.exe --uninstall: the way back for what this installer put on the
// machine. The extension leaves every editor where this installer's copy is;
// then the MCP server leaves Claude Code and its stable folder - unless an
// editor still has the extension, since that copy uses them. Uninstalling the
// extension in an editor does the same through its own uninstall hook, at the
// editor's next restart; this is also for a machine where no editor is
// involved and the server was installed only for Claude Code.
procedure UninstallEverything;
begin
  Writeln('Mode: uninstall');
  var KeptBy := '';
  for var Target in DetectedEditors do
    if not UninstallFromEditor(Target) then
      KeptBy := Target.DisplayName;
  Writeln('');
  Writeln('--- MCP debug server (Claude Code) ---');
  if KeptBy <> '' then begin
    Writeln('Kept: Delphi Debugger is still installed in ' + KeptBy + ', which uses it.');
    Exit;
  end;
  var Script := RegisterScriptPath;
  var StableExe := TPath.Combine(McpInstallDir, 'DelphiDebuggerMcp.exe');
  if TFile.Exists(Script) then
    RunAndWait(Format('cmd.exe /c powershell -NoProfile -ExecutionPolicy Bypass -File "%s" -Unregister "%s" -Plugin',
      [Script, StableExe]))
  else
    Writeln('register-mcp.ps1 not found (' + Script + '); run by hand:  claude mcp remove ' + MCP_SERVER_NAME + ' -s user');
  RemoveMcpInstallDir;
  Writeln('');
  Writeln('Done.');
end;

function UninstallRequested: Boolean;
begin
  for var I := 1 to ParamCount do
    for var Switch in ['--uninstall', '-uninstall', '/uninstall'] do
      if SameText(ParamStr(I), Switch) then
        Exit(True);
  Result := False;
end;

begin
  try
    Writeln('Delphi Debugger (Win32/Win64) - installer');
    if UninstallRequested then
      UninstallEverything
    else
      InstallEverything;
  except
    on E: Exception do begin
      Writeln('ERROR: ' + E.Message);
      ExitCode := 1;
    end;
  end;
  Writeln('');
  Write('Press Enter to exit...');
  Readln;
end.
