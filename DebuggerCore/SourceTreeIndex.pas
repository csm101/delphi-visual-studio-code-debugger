unit SourceTreeIndex;

// Where the source files of a session are, answered for THOUSANDS of file
// names at once (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Coverage collector").
//
// TSourceResolver answers for one name at a time, and a name it does not find
// costs a walk of the whole source root. That is right for a stop, which names
// a handful of files; a code map names every file of a module (the RTL's
// included), and a collection has to know for each of them whether it lies
// under the source root -- on the thread that dispatches debug events, at the
// module's load event. So the directories are listed ONCE and every name is a
// dictionary lookup afterwards.
//
// The order is the resolver's own, so that a file is found where a stop would
// show it:
//
//   1. the source root, then its sub-directories one level down;
//   2. the directory of the executable, its parent and its grandparent;
//   3. each additional search path, with two levels below it;
//   4. the source root down to six levels (breadth first).
//
// The first directory that holds a name wins. In the deep walk of step 4,
// directories named `.git`, `__history` and `__recovery` are not entered, at
// any level, as in the resolver (whose steps 1 and 3 enter them, and so do
// these). Where two directories of the same depth hold the same name the
// resolver takes the one its depth-first walk meets first and this index the
// one its breadth-first walk meets first; both are "a file of that name under
// the root".
//
// The unit depends on nothing of the engine. An index is immutable once built
// and can be read from any thread.

interface

uses
  System.SysUtils, System.Generics.Collections;

type
  /// <summary>The source files under a session's roots, by file name.</summary>
  TSourceTreeIndex = class
  private
    FByName: TDictionary<string, string>;   // lowercase file name -> path
    FDirectories: Integer;
    FBuildMs: Double;
    procedure AddDirectory(const Directory: string; SubDirectories: TList<string>; SkipSpecial: Boolean);
    procedure AddLevels(const Root: string; FirstLevel, LastLevel: Integer; SkipSpecial: Boolean);
  public
    /// <summary>Lists the directories.</summary>
    /// <param name="SourceRoot">The session's source root; may be empty.</param>
    /// <param name="ExePath">The executable; may be empty.</param>
    /// <param name="ExtraSourcePaths">Additional search paths.</param>
    constructor Create(const SourceRoot, ExePath: string; const ExtraSourcePaths: TArray<string>);
    /// <summary>Releases the index.</summary>
    destructor Destroy; override;
    /// <summary>Where a source file is.</summary>
    /// <remarks>The signature of <c>TCodeMapPathResolver</c>.</remarks>
    /// <param name="FileName">File name without a directory.</param>
    /// <param name="RecordedPath">Path recorded at compile time; used when it
    /// is absolute and the file is there.</param>
    /// <returns>The full path, or an empty string when no listed directory
    /// holds a file of that name.</returns>
    function Resolve(const FileName, RecordedPath: string): string;
    /// <summary>File names known.</summary>
    function FileCount: Integer;
    /// <summary>Directories listed.</summary>
    property DirectoryCount: Integer read FDirectories;
    /// <summary>Time the listing took, in milliseconds.</summary>
    property BuildMs: Double read FBuildMs;
  end;

implementation

uses
  System.IOUtils, System.Diagnostics;

const
  ROOT_DEPTH  = 6;   // TSourceResolver: TryRecursive(FSourceRoot, ..., 6)
  EXTRA_DEPTH = 2;   // TSourceResolver: TryTwoLevels

function IsSkippedDirectory(const Name: string; SkipSpecial: Boolean): Boolean;
begin
  if (Name = '.') or (Name = '..') then
    Exit(True);
  if not SkipSpecial then
    Exit(False);
  for var Skipped in ['.git', '__history', '__recovery'] do
    if SameText(Name, Skipped) then
      Exit(True);
  Result := False;
end;

{ TSourceTreeIndex }

constructor TSourceTreeIndex.Create(const SourceRoot, ExePath: string;
  const ExtraSourcePaths: TArray<string>);
begin
  inherited Create;
  FByName := TDictionary<string, string>.Create;
  var Clock := TStopwatch.StartNew;
  if SourceRoot <> '' then
    AddLevels(SourceRoot, 0, 1, False);
  if ExePath <> '' then begin
    var Directory := ExtractFileDir(ExePath);
    for var Level := 0 to 2 do begin
      if Directory = '' then
        Break;
      AddDirectory(Directory, nil, False);
      var Parent := ExtractFileDir(Directory);
      if SameText(Parent, Directory) then
        Break;
      Directory := Parent;
    end;
  end;
  for var Extra in ExtraSourcePaths do
    if Extra <> '' then
      AddLevels(Extra, 0, EXTRA_DEPTH, False);
  if SourceRoot <> '' then
    AddLevels(SourceRoot, 2, ROOT_DEPTH, True);
  FBuildMs := Clock.Elapsed.TotalMilliseconds;
end;

destructor TSourceTreeIndex.Destroy;
begin
  FByName.Free;
  inherited;
end;

procedure TSourceTreeIndex.AddDirectory(const Directory: string; SubDirectories: TList<string>;
  SkipSpecial: Boolean);
var
  Found: TSearchRec;
begin
  var Folder := IncludeTrailingPathDelimiter(Directory);
  if FindFirst(Folder + '*', faAnyFile, Found) <> 0 then
    Exit;
  Inc(FDirectories);
  try
    repeat
      if Found.Attr and faDirectory <> 0 then begin
        if (SubDirectories <> nil) and not IsSkippedDirectory(Found.Name, SkipSpecial) then
          SubDirectories.Add(Folder + Found.Name);
        Continue;
      end;
      // The first directory that holds a name wins.
      FByName.TryAdd(LowerCase(Found.Name), Folder + Found.Name);
    until FindNext(Found) <> 0;
  finally
    System.SysUtils.FindClose(Found);
  end;
end;

procedure TSourceTreeIndex.AddLevels(const Root: string; FirstLevel, LastLevel: Integer; SkipSpecial: Boolean);
// Breadth first. Levels below FirstLevel are walked for their sub-directories
// only: their files were added by an earlier call.
begin
  var Current := TList<string>.Create;
  var Next := TList<string>.Create;
  try
    Current.Add(ExcludeTrailingPathDelimiter(Root));
    for var Level := 0 to LastLevel do begin
      Next.Clear;
      for var Directory in Current do begin
        if Level >= FirstLevel then begin
          AddDirectory(Directory, Next, SkipSpecial);
          Continue;
        end;
        // Listed before: only its sub-directories are wanted now.
        var Found: TSearchRec;
        if FindFirst(IncludeTrailingPathDelimiter(Directory) + '*', faDirectory, Found) <> 0 then
          Continue;
        try
          repeat
            if (Found.Attr and faDirectory <> 0) and not IsSkippedDirectory(Found.Name, SkipSpecial) then
              Next.Add(IncludeTrailingPathDelimiter(Directory) + Found.Name);
          until FindNext(Found) <> 0;
        finally
          System.SysUtils.FindClose(Found);
        end;
      end;
      Current.Clear;
      Current.AddRange(Next);
      if Current.Count = 0 then
        Break;
    end;
  finally
    Next.Free;
    Current.Free;
  end;
end;

function TSourceTreeIndex.Resolve(const FileName, RecordedPath: string): string;
begin
  if (RecordedPath <> '') and TPath.IsPathRooted(RecordedPath) and FileExists(RecordedPath) then
    Exit(ExpandFileName(RecordedPath));
  if not FByName.TryGetValue(LowerCase(ExtractFileName(FileName)), Result) then
    Result := '';
end;

function TSourceTreeIndex.FileCount: Integer;
begin
  Result := FByName.Count;
end;

end.
