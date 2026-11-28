unit ProfileSessions;

// Where session databases live, and what a session is called
// (docs/PROFILER_COVERAGE_PLAN.md, "Results store").
//
// A sessions root holds one directory per session, named by the session id:
//
//   <root>\<id>\session.db                 the store (ProfileStore.pas)
//   <root>\<id>\session.json               id, name, mode, package, created
//   <root>\<id>\archives\<name>.db         a consistent copy, taken at any time
//   <root>\<id>\archives\<name>.json       its name and when it was taken
//
// That is the layout of the reference profiler, so its viewer lists the
// sessions and archives of this root with its own code (ListSessions,
// ListArchives in gui\src\uSessionStore.pas).
//
// The root is %LOCALAPPDATA%\DelphiWin64Debugger\sessions unless the
// environment variable DELPHI_DEBUGGER_SESSIONS_ROOT names another, or the
// caller passes one. A session can also be created in, and opened from, an
// explicit directory of its own (TProfileSessionRegistry.CreateSessionAt):
// what the command-line tools will do.
//
// Ids are `yyyyMMdd-HHmmss-<name or program>-<mode>`; they sort by creation
// time and never change. A name can be changed; it lives in session.json.
// Creating the directory is the reservation: two processes that pick the same
// id in the same second get -2, -3 appended.
//
// The default session, for a query that names none: the one most recently
// created by this process under this root, then the newest on disk.
//
// Two processes appending to one session at the same time are serialised by
// the database itself (ProfileStore.pas); nothing here holds a lock.

interface

uses
  System.SysUtils, System.Generics.Collections,
  ProfileStore;

const
  /// <summary>Environment variable that overrides the default sessions root.</summary>
  PROFILE_SESSIONS_ROOT_VARIABLE = 'DELPHI_DEBUGGER_SESSIONS_ROOT';
  /// <summary>File name of a session's database.</summary>
  PROFILE_SESSION_DATABASE = 'session.db';
  /// <summary>File name of a session's description.</summary>
  PROFILE_SESSION_JSON = 'session.json';
  /// <summary>Folder of a session's archives.</summary>
  PROFILE_ARCHIVES_FOLDER = 'archives';

type
  /// <summary>One session on disk.</summary>
  TProfileSessionInfo = record
    /// <summary>The id; also the name of its directory under a root.</summary>
    Id: string;
    /// <summary>The name given at creation or by a rename; may be empty.</summary>
    Name: string;
    /// <summary><c>session.mode</c>: Coverage, Sampling, Instrumenting.</summary>
    Mode: string;
    /// <summary>What is measured: the program or project.</summary>
    Package: string;
    /// <summary>ISO 8601, UTC.</summary>
    CreatedUtc: string;
    /// <summary>The session's directory.</summary>
    Directory: string;
    /// <summary>Its database.</summary>
    DatabasePath: string;
  end;

  /// <summary>A copy of a session's database kept under a name.</summary>
  TProfileArchiveInfo = record
    /// <summary>The name it was archived under.</summary>
    Name: string;
    /// <summary>The copy; it opens like a session database.</summary>
    DatabasePath: string;
    /// <summary>ISO 8601, UTC.</summary>
    CreatedUtc: string;
  end;

  /// <summary>The sessions under one root.</summary>
  TProfileSessionRegistry = class
  private
    FRoot: string;
    function DirectoryOf(const Id: string): string;
    class function Slug(const Text: string): string; static;
    class procedure WriteJson(const Path, Text: string); static;
    class function ReadInfo(const Directory: string; out Info: TProfileSessionInfo): Boolean; static;
    class function WriteSession(const Directory, Id, Name, Mode, PackageName, SpecJson,
      ToolVersion: string): TProfileSessionInfo; static;
  public
    /// <summary>The root used when none is given:
    /// <c>DELPHI_DEBUGGER_SESSIONS_ROOT</c>, else
    /// <c>%LOCALAPPDATA%\DelphiWin64Debugger\sessions</c>.</summary>
    class function DefaultRoot: string; static;
    /// <summary>A registry over a root; the directory is created on demand.</summary>
    /// <param name="Root">The sessions root; empty for <c>DefaultRoot</c>.</param>
    constructor Create(const Root: string = '');
    /// <summary>Creates a session: its directory, database and description.</summary>
    /// <param name="Name">A name for people; may be empty.</param>
    /// <param name="ProgramPath">What is measured; its file name goes into the
    /// id when there is no name, and into <c>session.package</c>.</param>
    /// <param name="Mode">Coverage, Sampling, Instrumenting.</param>
    /// <param name="SpecJson">The collection's specification, kept in the
    /// session row.</param>
    /// <param name="ToolVersion">Written into the schema tables.</param>
    /// <returns>The new session. It becomes this process's default session
    /// under this root.</returns>
    function CreateSession(const Name, ProgramPath, Mode, SpecJson, ToolVersion: string): TProfileSessionInfo;
    /// <summary>Creates a session in a directory of its own, outside any root.</summary>
    /// <param name="Directory">Created when missing; must not hold a session.</param>
    /// <param name="Name">A name for people; may be empty.</param>
    /// <param name="ProgramPath">What is measured.</param>
    /// <param name="Mode">Coverage, Sampling, Instrumenting.</param>
    /// <param name="SpecJson">The collection's specification.</param>
    /// <param name="ToolVersion">Written into the schema tables.</param>
    class function CreateSessionAt(const Directory, Name, ProgramPath, Mode, SpecJson,
      ToolVersion: string): TProfileSessionInfo; static;
    /// <summary>Reads the session of a directory.</summary>
    /// <param name="Directory">A session directory.</param>
    /// <param name="Info">The session.</param>
    /// <returns>False when the directory holds no session database.</returns>
    class function SessionAt(const Directory: string; out Info: TProfileSessionInfo): Boolean; static;
    /// <summary>Every session under the root, newest first.</summary>
    function Sessions: TArray<TProfileSessionInfo>;
    /// <summary>Finds a session by id, or by a name only one session has.</summary>
    /// <param name="IdOrName">The id or the name.</param>
    /// <param name="Info">The session.</param>
    /// <returns>False when none, or more than one by that name.</returns>
    function Find(const IdOrName: string; out Info: TProfileSessionInfo): Boolean;
    /// <summary>The session a query that names none is about: the one this
    /// process created last under this root, else the newest on disk.</summary>
    /// <param name="Info">The session.</param>
    /// <returns>False when the root holds no session.</returns>
    function DefaultSession(out Info: TProfileSessionInfo): Boolean;
    /// <summary>Gives a session another name; the id stays.</summary>
    /// <param name="Id">The session.</param>
    /// <param name="NewName">The name.</param>
    procedure Rename(const Id, NewName: string);
    /// <summary>Deletes a session with its archives.</summary>
    /// <param name="Id">The session.</param>
    /// <exception cref="EProfileStoreError">It does not exist, or a process
    /// still has its database open.</exception>
    procedure Delete(const Id: string);
    /// <summary>Keeps a consistent copy of a session's database under a name.
    /// Safe while another process writes the session.</summary>
    /// <param name="Id">The session.</param>
    /// <param name="ArchiveName">The name; must not be taken.</param>
    /// <returns>The archive.</returns>
    function Archive(const Id, ArchiveName: string): TProfileArchiveInfo;
    /// <summary>The archives of a session, newest first.</summary>
    /// <param name="Id">The session.</param>
    function Archives(const Id: string): TArray<TProfileArchiveInfo>;
    /// <summary>Opens a session's store.</summary>
    /// <param name="Id">The session.</param>
    /// <param name="ReadOnly">For reading only.</param>
    /// <returns>The store; the caller frees it.</returns>
    function OpenStore(const Id: string; ReadOnly: Boolean = False): TProfileStore;
    /// <summary>The sessions root.</summary>
    property Root: string read FRoot;
  end;

implementation

uses
  Winapi.Windows, System.IOUtils, System.JSON, System.DateUtils, System.SyncObjs, System.Generics.Defaults;

var
  GLock: TCriticalSection;
  // Root (normalised) -> id of the session this process created last there.
  GLastCreated: TDictionary<string, string>;

function RootKey(const Root: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(Root)).ToLowerInvariant;
end;

// The JSON object in a file; nil when the file is missing, unreadable or not
// an object. The caller frees it.
function ReadJsonObject(const Path: string): TJSONObject;
begin
  Result := nil;
  if not FileExists(Path) then
    Exit;
  var Text := '';
  try
    Text := TFile.ReadAllText(Path, TEncoding.UTF8);
  except
    on EInOutError do
      Exit;
    on EEncodingError do
      Exit;
  end;
  var Value := TJSONObject.ParseJSONValue(Text);
  if Value is TJSONObject then
    Exit(TJSONObject(Value));
  Value.Free;
end;

{ TProfileSessionRegistry }

class function TProfileSessionRegistry.DefaultRoot: string;
begin
  Result := GetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE).Trim;
  if Result <> '' then
    Exit(ExpandFileName(Result));
  var LocalAppData := GetEnvironmentVariable('LOCALAPPDATA');
  if LocalAppData = '' then
    LocalAppData := TPath.GetHomePath;
  Result := TPath.Combine(LocalAppData, 'DelphiWin64Debugger\sessions');
end;

constructor TProfileSessionRegistry.Create(const Root: string);
begin
  inherited Create;
  FRoot := Root.Trim;
  if FRoot = '' then
    FRoot := DefaultRoot;
  FRoot := ExcludeTrailingPathDelimiter(ExpandFileName(FRoot));
end;

function TProfileSessionRegistry.DirectoryOf(const Id: string): string;
begin
  // An id is a directory name: nothing that would leave the root.
  if (Id = '') or (Id <> ExtractFileName(Id)) or (Id = '.') or (Id = '..') then
    raise EProfileStoreError.CreateFmt('not a session id: "%s"', [Id]);
  Result := TPath.Combine(FRoot, Id);
end;

class function TProfileSessionRegistry.Slug(const Text: string): string;
begin
  var Builder := TStringBuilder.Create;
  try
    for var C in Text.Trim do
      if CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '.', '_']) then
        Builder.Append(C)
      else
        Builder.Append('_');
    Result := Builder.ToString;
  finally
    Builder.Free;
  end;
  if Length(Result) > 40 then
    Result := Result.Substring(0, 40);
  if Result = '' then
    Result := 'session';
end;

class procedure TProfileSessionRegistry.WriteJson(const Path, Text: string);
begin
  // Written beside and moved over: a reader never sees half a file.
  var Temporary := Path + '.' + IntToStr(GetCurrentProcessId) + '.tmp';
  TFile.WriteAllText(Temporary, Text, TEncoding.UTF8);
  if not MoveFileEx(PChar(Temporary), PChar(Path), MOVEFILE_REPLACE_EXISTING or MOVEFILE_WRITE_THROUGH) then begin
    var Error := GetLastError;
    System.SysUtils.DeleteFile(Temporary);
    raise EProfileStoreError.CreateFmt('cannot write %s: %s', [Path, SysErrorMessage(Error)]);
  end;
end;

class function TProfileSessionRegistry.ReadInfo(const Directory: string; out Info: TProfileSessionInfo): Boolean;
begin
  Info := Default(TProfileSessionInfo);
  Info.Directory := Directory;
  Info.DatabasePath := TPath.Combine(Directory, PROFILE_SESSION_DATABASE);
  Info.Id := ExtractFileName(ExcludeTrailingPathDelimiter(Directory));
  if not FileExists(Info.DatabasePath) then
    Exit(False);
  Result := True;
  // A missing or damaged description costs the name, not the session: the
  // database is still there and still opens.
  var Json := ReadJsonObject(TPath.Combine(Directory, PROFILE_SESSION_JSON));
  if Json = nil then
    Exit;
  try
    Info.Id         := Json.GetValue<string>('Id', Info.Id);
    Info.Name       := Json.GetValue<string>('Name', '');
    Info.Mode       := Json.GetValue<string>('Mode', '');
    Info.Package    := Json.GetValue<string>('Package', '');
    Info.CreatedUtc := Json.GetValue<string>('CreatedUtc', '');
  finally
    Json.Free;
  end;
end;

function InfoJson(const Info: TProfileSessionInfo): string;
begin
  var Json := TJSONObject.Create;
  try
    // PascalCase, as the reference profiler writes it and its viewer reads it.
    Json.AddPair('Id', Info.Id);
    Json.AddPair('Name', Info.Name);
    Json.AddPair('Mode', Info.Mode);
    Json.AddPair('Package', Info.Package);
    Json.AddPair('CreatedUtc', Info.CreatedUtc);
    Json.AddPair('Product', 'DelphiWin64Debugger');
    Result := Json.Format(2);
  finally
    Json.Free;
  end;
end;

class function TProfileSessionRegistry.WriteSession(const Directory, Id, Name, Mode, PackageName, SpecJson,
  ToolVersion: string): TProfileSessionInfo;
begin
  Result := Default(TProfileSessionInfo);
  Result.Id           := Id;
  Result.Name         := Name;
  Result.Mode         := Mode;
  Result.Package      := PackageName;
  Result.CreatedUtc   := ProfileUtcNow;
  Result.Directory    := Directory;
  Result.DatabasePath := TPath.Combine(Directory, PROFILE_SESSION_DATABASE);
  var Row := Default(TStoreSession);
  Row.Id         := Id;
  Row.Mode       := Mode;
  Row.State      := 'Ready';
  Row.Package    := PackageName;
  Row.StartedUtc := Result.CreatedUtc;
  Row.SpecJson   := SpecJson;
  TProfileStore.CreateNew(Result.DatabasePath, Row, ToolVersion).Free;
  WriteJson(TPath.Combine(Directory, PROFILE_SESSION_JSON), InfoJson(Result));
end;

function TProfileSessionRegistry.CreateSession(const Name, ProgramPath, Mode, SpecJson,
  ToolVersion: string): TProfileSessionInfo;
begin
  TDirectory.CreateDirectory(FRoot);
  var What := Name;
  if What = '' then
    What := ChangeFileExt(ExtractFileName(ProgramPath), '');
  var Stem := FormatDateTime('yyyymmdd"-"hhnnss', Now) + '-' + Slug(What) + '-' + Slug(Mode).ToLowerInvariant;
  var Id := Stem;
  var Suffix := 1;
  // CreateDirectory fails on a directory that exists: whoever creates it
  // first owns the id.
  while not CreateDirectory(PChar(TPath.Combine(FRoot, Id)), nil) do begin
    if GetLastError <> ERROR_ALREADY_EXISTS then
      RaiseLastOSError;
    Inc(Suffix);
    Id := Stem + '-' + IntToStr(Suffix);
  end;
  Result := WriteSession(TPath.Combine(FRoot, Id), Id, Name, Mode, ExtractFileName(ProgramPath), SpecJson,
    ToolVersion);
  GLock.Enter;
  try
    GLastCreated.AddOrSetValue(RootKey(FRoot), Id);
  finally
    GLock.Leave;
  end;
end;

class function TProfileSessionRegistry.CreateSessionAt(const Directory, Name, ProgramPath, Mode, SpecJson,
  ToolVersion: string): TProfileSessionInfo;
begin
  var Folder := ExcludeTrailingPathDelimiter(ExpandFileName(Directory));
  if FileExists(TPath.Combine(Folder, PROFILE_SESSION_DATABASE)) then
    raise EProfileStoreError.CreateFmt('%s already holds a session', [Folder]);
  TDirectory.CreateDirectory(Folder);
  Result := WriteSession(Folder, ExtractFileName(Folder), Name, Mode, ExtractFileName(ProgramPath), SpecJson,
    ToolVersion);
end;

class function TProfileSessionRegistry.SessionAt(const Directory: string; out Info: TProfileSessionInfo): Boolean;
begin
  Result := ReadInfo(ExcludeTrailingPathDelimiter(ExpandFileName(Directory)), Info);
end;

function TProfileSessionRegistry.Sessions: TArray<TProfileSessionInfo>;
begin
  if not TDirectory.Exists(FRoot) then
    Exit(nil);
  var Directories := TDirectory.GetDirectories(FRoot);
  TArray.Sort<string>(Directories, TStringComparer.Ordinal);
  var List := TList<TProfileSessionInfo>.Create;
  try
    // Ids start with the creation time: by name descending is newest first.
    for var I := High(Directories) downto Low(Directories) do begin
      var Info: TProfileSessionInfo;
      if ReadInfo(Directories[I], Info) then
        List.Add(Info);
    end;
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

function TProfileSessionRegistry.Find(const IdOrName: string; out Info: TProfileSessionInfo): Boolean;
begin
  Info := Default(TProfileSessionInfo);
  if (IdOrName <> '') and (IdOrName = ExtractFileName(IdOrName)) and
     ReadInfo(TPath.Combine(FRoot, IdOrName), Info) then
    Exit(True);
  var Found := 0;
  for var Candidate in Sessions do
    if (Candidate.Name <> '') and SameText(Candidate.Name, IdOrName) then begin
      Info := Candidate;
      Inc(Found);
    end;
  Result := Found = 1;
  if not Result then
    Info := Default(TProfileSessionInfo);
end;

function TProfileSessionRegistry.DefaultSession(out Info: TProfileSessionInfo): Boolean;
begin
  var Last := '';
  GLock.Enter;
  try
    GLastCreated.TryGetValue(RootKey(FRoot), Last);
  finally
    GLock.Leave;
  end;
  if (Last <> '') and ReadInfo(TPath.Combine(FRoot, Last), Info) then
    Exit(True);
  var All := Sessions;
  Result := Length(All) > 0;
  if Result then
    Info := All[0]
  else
    Info := Default(TProfileSessionInfo);
end;

procedure TProfileSessionRegistry.Rename(const Id, NewName: string);
begin
  var Info: TProfileSessionInfo;
  if not ReadInfo(DirectoryOf(Id), Info) then
    raise EProfileStoreError.CreateFmt('no session "%s" under %s', [Id, FRoot]);
  Info.Name := NewName;
  WriteJson(TPath.Combine(Info.Directory, PROFILE_SESSION_JSON), InfoJson(Info));
end;

procedure TProfileSessionRegistry.Delete(const Id: string);
begin
  var Directory := DirectoryOf(Id);
  if not TDirectory.Exists(Directory) then
    raise EProfileStoreError.CreateFmt('no session "%s" under %s', [Id, FRoot]);
  // The database first, alone: while any process has it open Windows refuses
  // the delete, and the session is left whole instead of half gone.
  var Database := TPath.Combine(Directory, PROFILE_SESSION_DATABASE);
  if FileExists(Database) and not System.SysUtils.DeleteFile(Database) then
    raise EProfileStoreError.CreateFmt('session "%s" is in use and was not deleted: %s',
      [Id, SysErrorMessage(GetLastError)]);
  TDirectory.Delete(Directory, True);
end;

function TProfileSessionRegistry.Archive(const Id, ArchiveName: string): TProfileArchiveInfo;
begin
  var Info: TProfileSessionInfo;
  if not ReadInfo(DirectoryOf(Id), Info) then
    raise EProfileStoreError.CreateFmt('no session "%s" under %s', [Id, FRoot]);
  var Folder := TPath.Combine(Info.Directory, PROFILE_ARCHIVES_FOLDER);
  TDirectory.CreateDirectory(Folder);
  Result.Name := ArchiveName;
  Result.DatabasePath := TPath.Combine(Folder, Slug(ArchiveName) + '.db');
  Result.CreatedUtc := ProfileUtcNow;
  if FileExists(Result.DatabasePath) then
    raise EProfileStoreError.CreateFmt('session "%s" already has an archive "%s"', [Id, ArchiveName]);
  var Store := TProfileStore.Open(Info.DatabasePath, True);
  try
    Store.BackupTo(Result.DatabasePath);
  finally
    Store.Free;
  end;
  var Json := TJSONObject.Create;
  try
    Json.AddPair('Name', ArchiveName);
    Json.AddPair('CreatedUtc', Result.CreatedUtc);
    Json.AddPair('SessionId', Id);
    WriteJson(ChangeFileExt(Result.DatabasePath, '.json'), Json.Format(2));
  finally
    Json.Free;
  end;
end;

function TProfileSessionRegistry.Archives(const Id: string): TArray<TProfileArchiveInfo>;
begin
  var Folder := TPath.Combine(DirectoryOf(Id), PROFILE_ARCHIVES_FOLDER);
  if not TDirectory.Exists(Folder) then
    Exit(nil);
  var List := TList<TProfileArchiveInfo>.Create;
  try
    for var Path in TDirectory.GetFiles(Folder, '*.db') do begin
      var Item: TProfileArchiveInfo;
      Item.DatabasePath := Path;
      // The file name stands in for a missing or damaged description.
      Item.Name := TPath.GetFileNameWithoutExtension(Path);
      Item.CreatedUtc := '';
      var Json := ReadJsonObject(ChangeFileExt(Path, '.json'));
      if Json <> nil then
        try
          Item.Name := Json.GetValue<string>('Name', Item.Name);
          Item.CreatedUtc := Json.GetValue<string>('CreatedUtc', '');
        finally
          Json.Free;
        end;
      List.Add(Item);
    end;
    List.Sort(TComparer<TProfileArchiveInfo>.Construct(
      function(const A, B: TProfileArchiveInfo): Integer
      begin
        Result := CompareStr(B.CreatedUtc, A.CreatedUtc);
        if Result = 0 then
          Result := CompareText(A.Name, B.Name);
      end));
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

function TProfileSessionRegistry.OpenStore(const Id: string; ReadOnly: Boolean): TProfileStore;
begin
  var Info: TProfileSessionInfo;
  if not ReadInfo(DirectoryOf(Id), Info) then
    raise EProfileStoreError.CreateFmt('no session "%s" under %s', [Id, FRoot]);
  Result := TProfileStore.Open(Info.DatabasePath, ReadOnly);
end;

initialization
  GLock := TCriticalSection.Create;
  GLastCreated := TDictionary<string, string>.Create;

finalization
  GLastCreated.Free;
  GLock.Free;

end.
