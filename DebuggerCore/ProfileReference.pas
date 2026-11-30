unit ProfileReference;

// The reference of a coverage session (docs/PROFILER_COVERAGE_PLAN.md,
// "Coverage: a hit count for every line"): the built binaries of the project
// under test -- a package, an executable, several -- read as FILES. Nothing is
// launched. Their line tables fix the total: a unit no test links, a routine
// the linker dropped from every test executable, become lines with zero hits
// instead of lines that do not exist.
//
// For each binary: its debug information is loaded the way a session loads a
// module's (embedded TD32, else a .tds beside it; a MAP beside it; JCL debug
// data linked in or in a .jdbg beside it; a sidecar older than the binary is
// ignored), its code map is built from the file (module-relative RVAs, the
// same numbers a live module's map has), and the routine analysis decides
// which line records a probe could take (TLiveCodeAnalysis.ConfirmedLineRecords,
// the very call a collector arms with). The records in the reference's scope
// are added to the store, which reports source files that changed since the
// binary was built.
//
// The reference's scope. An include list or a source root decides as it does
// for a collection (ProfileScope.pas). With neither, a record belongs to the
// reference when its file is the own source of its unit (file name = unit
// name) and, when the binary carries PACKAGEINFO, that unit is one the binary
// contains: the project's units, without the generics they instantiate from
// the RTL and without include files.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils,
  CodeMap, ProfileScope, ProfileStore, LiveCodeAnalysis;

type
  /// <summary>One binary of a reference, read from disk.</summary>
  TReferenceBinary = class
  private
    FPath:           string;
    FFormats:        string;
    FWhyNot:         string;
    FIdentity:       TStoreModuleIdentity;
    FMap:            TModuleCodeMap;
    FConfirmed:      TArray<Cardinal>;
    FTally:          TConfirmedLineTally;
    FContainedUnits: TArray<string>;
    FUnitsKnown:     Boolean;
    FLoadMs:         Double;
    FAnalysisMs:     Double;
    FMapMs:          Double;
  public
    /// <summary>Releases the code map.</summary>
    destructor Destroy; override;
    /// <summary>Reads a binary: debug information, code map, confirmed records.</summary>
    /// <param name="Path">An executable, DLL or package.</param>
    /// <param name="Resolver">Resolves the source files of the code map; may
    /// be nil, but then no source can be checked.</param>
    /// <param name="ZydisDllPath">The decoder; empty for the copy beside this
    /// program.</param>
    /// <returns>The binary; <c>Measurable</c> says whether it can be used.</returns>
    /// <exception cref="EOSError">The file cannot be read.</exception>
    class function Read(const Path: string; const Resolver: TCodeMapPathResolver;
      const ZydisDllPath: string = ''): TReferenceBinary; static;
    /// <summary>The confirmed records that are in the reference's scope.</summary>
    /// <param name="Scope">An include list or a source root; nil for the
    /// default (the binary's own units, see the unit header).</param>
    /// <returns>Module-relative addresses, ascending.</returns>
    function Select(Scope: TProfileScope): TArray<Cardinal>;
    /// <summary>The file.</summary>
    property Path: string read FPath;
    /// <summary>The binary's identity, as the store keys modules.</summary>
    property Identity: TStoreModuleIdentity read FIdentity;
    /// <summary>The debug-information formats loaded, e.g. <c>td32+map</c>.</summary>
    property Formats: string read FFormats;
    /// <summary>Whether the binary has line records with routine ranges and
    /// could be analysed.</summary>
    function Measurable: Boolean;
    /// <summary>Why it is not measurable.</summary>
    property WhyNot: string read FWhyNot;
    /// <summary>The code map; nil when not measurable.</summary>
    property Map: TModuleCodeMap read FMap;
    /// <summary>The records the routine analysis confirms.</summary>
    property Confirmed: TArray<Cardinal> read FConfirmed;
    /// <summary>The analysis' counts.</summary>
    property Tally: TConfirmedLineTally read FTally;
    /// <summary>Time to load the debug information, in milliseconds.</summary>
    property LoadMs: Double read FLoadMs;
    /// <summary>Time of the routine analysis of the whole module.</summary>
    property AnalysisMs: Double read FAnalysisMs;
    /// <summary>Time to build the code map with resolved source paths.</summary>
    property MapMs: Double read FMapMs;
  end;

  /// <summary>What to build a reference from.</summary>
  TReferenceOptions = record
    /// <summary>The binaries of the project under test.</summary>
    Binaries: TArray<string>;
    /// <summary>Include, exclude, source root; the reference set is ignored.
    /// With neither an include list nor a source root, the default of the
    /// unit header applies (exclusions still do).</summary>
    Scope: TProfileScopeOptions;
    /// <summary>Resolves source files; may be nil.</summary>
    Resolver: TCodeMapPathResolver;
    /// <summary>The decoder; empty for the copy beside this program.</summary>
    ZydisDllPath: string;
    /// <summary>Add every binary or none: when one of them cannot be
    /// measured nothing is written, and the reports say which and why. False
    /// adds the ones that can be and reports the others.</summary>
    AllOrNothing: Boolean;
  end;

  /// <summary>What happened to one binary of a reference.</summary>
  TReferenceBinaryReport = record
    /// <summary>The binary.</summary>
    Path: string;
    /// <summary>The debug-information formats loaded, e.g. <c>td32+map</c>.</summary>
    Formats: string;
    /// <summary>Empty when the binary was added.</summary>
    WhyNot: string;
    /// <summary>Records the analysis confirmed.</summary>
    Confirmed: Integer;
    /// <summary>Of those, in the reference's scope and added.</summary>
    Selected: Integer;
    /// <summary>What the store did with it.</summary>
    Stored: TStoreReferenceResult;
    /// <summary>Reading the binary (debug information, analysis, map), ms.</summary>
    ReadMs: Double;
    /// <summary>Writing it into the store, ms.</summary>
    StoreMs: Double;
  end;

/// <summary>The code map of a binary on disk, without the routine analysis:
/// what names an address of a module that is no longer mapped, or whose
/// session code map is not ready.</summary>
/// <param name="Path">An executable, DLL or package.</param>
/// <param name="Resolver">Resolves its source files; may be nil.</param>
/// <param name="Formats">The debug-information formats loaded, e.g. <c>td32+map</c>.</param>
/// <param name="WhyNot">Why there is no map.</param>
/// <returns>The map (the caller owns it), or nil.</returns>
function CodeMapOfFile(const Path: string; const Resolver: TCodeMapPathResolver; out Formats: string;
  out WhyNot: string): TModuleCodeMap;

/// <summary>Reads every binary of a reference and adds what is in its scope
/// to a store.</summary>
/// <param name="Store">The session's store, open for writing.</param>
/// <param name="Options">The binaries and the scope.</param>
/// <returns>One report per binary, in order.</returns>
/// <exception cref="EProfileScopeError">The scope is malformed.</exception>
function AddReferenceToStore(Store: TProfileStore; const Options: TReferenceOptions): TArray<TReferenceBinaryReport>;

implementation

uses
  System.Diagnostics, System.Generics.Collections,
  DebugInfoTypes, TD32FileReader, MapFileReader, JclDebugReader, PeSymbolSupport, PeImageFile,
  PackageInfoReader, ZydisDisassembler;

const
  MAP_INDEX_WAIT_MS = 120000;

{ TReferenceBinary }

destructor TReferenceBinary.Destroy;
begin
  FMap.Free;
  inherited;
end;

function TReferenceBinary.Measurable: Boolean;
begin
  Result := (FMap <> nil) and (FWhyNot = '');
end;

// The debug information of a binary on disk, most trusted first, as a session
// loads a module's.
function LoadProviders(const Path: string; ImageSize: UInt64; out Formats: string): TArray<IInterface>;
var
  Loaded: TArray<IInterface>;

  procedure Take(const Provider: IInterface; const Format: string);
  begin
    Loaded := Loaded + [Provider];
    if Formats <> '' then
      Formats := Formats + '+';
    Formats := Formats + Format;
  end;

  function TryTd32: Boolean;
  begin
    var Reader := TTD32FileReader.Create;
    var Keep: IInterface := Reader;
    try
      Reader.LoadFromFile(Path);
      Take(Keep, 'td32');
      Exit(True);
    except
      on Exception do
        Keep := nil;
    end;
    var TdsPath := ChangeFileExt(Path, '.tds');
    if not FileExists(TdsPath) or SymbolFileIsStale(TdsPath, Path) then
      Exit(False);
    var Tds := TTD32FileReader.Create;
    Keep := Tds;
    try
      Tds.LoadFromTdsFile(TdsPath, Path);
      Take(Keep, 'tds');
      Result := True;
    except
      on Exception do
        Result := False;
    end;
  end;

  procedure TryMap;
  begin
    var MapPath := ChangeFileExt(Path, '.map');
    if not FileExists(MapPath) or SymbolFileIsStale(MapPath, Path) then
      Exit;
    var Reader := TMapFile.Create;
    var Keep: IInterface := Reader;
    Reader.LoadFromFile(MapPath, ReadPEPreferredBase(Path));
    // The publics are indexed on a background thread; a code map built while
    // they are not ready leaves the MAP's routines out.
    var Clock := TStopwatch.StartNew;
    while Reader.BackgroundIndexingPending and (Clock.ElapsedMilliseconds < MAP_INDEX_WAIT_MS) do
      Sleep(5);
    Take(Keep, 'map');
  end;

  procedure TryJcl;
  begin
    var Linked: Boolean;
    var JdbgPath: string;
    if not JclDebugDataPresent(Path, Linked, JdbgPath) then
      Exit;
    if not Linked and SymbolFileIsStale(JdbgPath, Path) then
      Exit;
    var Provider: IInterface;
    if CreateJclDebugProvider(Path, 0, ImageSize, Provider) then
      Take(Provider, 'jdbg');
  end;

begin
  Loaded := nil;
  Formats := '';
  // The order of TModuleSymbolLoader.CodeMapProviders: TD32 or .tds, MAP, JDBG.
  TryTd32;
  TryMap;
  TryJcl;
  Result := Loaded;
end;

class function TReferenceBinary.Read(const Path: string; const Resolver: TCodeMapPathResolver;
  const ZydisDllPath: string): TReferenceBinary;
begin
  Result := TReferenceBinary.Create;
  try
    Result.FPath := ExpandFileName(Path);
    var Image := TPeImageFile.Create(Result.FPath);
    try
      var Clock := TStopwatch.StartNew;
      var Formats: string;
      var Providers := LoadProviders(Result.FPath, Image.SizeOfImage, Formats);
      Result.FFormats := Formats;
      Result.FLoadMs := Clock.Elapsed.TotalMilliseconds;
      Result.FIdentity := TStoreModuleIdentity.FromFile(Result.FPath, Formats);
      var Info: TPackageInfo;
      Result.FUnitsKnown := ReadPackageInfo(Result.FPath, Info);
      if Result.FUnitsKnown then
        Result.FContainedUnits := Info.ContainedUnits;

      var LineProvider: ILineRecordProvider;
      var RoutineProvider: IRoutineRangeProvider;
      if not TModuleCodeMap.PickProviders(Providers, LineProvider, RoutineProvider) then begin
        Result.FWhyNot := 'its debug information (' + Formats + ') has no line records with routine ranges';
        if Formats = '' then
          Result.FWhyNot := 'it has no debug information (no TD32, .tds, MAP or JCL debug data)';
        Exit;
      end;

      // What a collector would arm: the routine analysis over the file, as
      // if the image were loaded at its preferred base.
      var Name := ExtractFileName(Result.FPath);
      var ImageBase := Image.ImageBase;
      var ImageSize: UInt64 := Image.SizeOfImage;
      var Analysis := TLiveCodeAnalysis.Create(Image.Read,
        function(VA: UInt64; out Module: TLiveModuleInfo): Boolean
        begin
          Module := Default(TLiveModuleInfo);
          Result := (VA >= ImageBase) and (VA - ImageBase < ImageSize);
          if not Result then
            Exit;
          Module.Name      := Name;
          Module.Base      := ImageBase;
          Module.Size      := ImageSize;
          Module.Providers := Providers;
        end);
      try
        Analysis.ZydisDllPath := ZydisDllPath;
        if ZydisDllPath = '' then
          Analysis.ZydisDllPath := ResolveZydisDllPathForThisExe;
        Clock := TStopwatch.StartNew;
        var WhyNot: string;
        if not Analysis.ConfirmedLineRecords(ImageBase, nil, True, Result.FConfirmed, Result.FTally, WhyNot) then
          Result.FWhyNot := 'the routine analysis cannot run on it: ' + WhyNot;
        Result.FAnalysisMs := Clock.Elapsed.TotalMilliseconds;
      finally
        Analysis.Free;
      end;

      // The map the store resolves records through: the same providers and
      // rules as the analysis' own, plus the source paths.
      var Second: IRoutineRangeProvider := nil;
      if not Image.Is64 then
        Second := TModuleCodeMap.PickSecondRoutineProvider(Providers, RoutineProvider);
      Clock := TStopwatch.StartNew;
      Result.FMap := TModuleCodeMap.Build(Name, LineProvider, RoutineProvider, 0, ImageSize, Resolver, Second);
      Result.FMapMs := Clock.Elapsed.TotalMilliseconds;
    finally
      Image.Free;
    end;
  except
    Result.Free;
    raise;
  end;
end;

function CodeMapOfFile(const Path: string; const Resolver: TCodeMapPathResolver; out Formats: string;
  out WhyNot: string): TModuleCodeMap;
begin
  Result := nil;
  Formats := '';
  WhyNot := '';
  if not FileExists(Path) then begin
    WhyNot := 'the file is not there';
    Exit;
  end;
  try
    var Image := TPeImageFile.Create(Path);
    try
      var Providers := LoadProviders(Path, Image.SizeOfImage, Formats);
      var LineProvider: ILineRecordProvider;
      var RoutineProvider: IRoutineRangeProvider;
      if not TModuleCodeMap.PickProviders(Providers, LineProvider, RoutineProvider) then begin
        WhyNot := 'its debug information has no line records with routine ranges';
        Exit;
      end;
      var Second: IRoutineRangeProvider := nil;
      if not Image.Is64 then
        Second := TModuleCodeMap.PickSecondRoutineProvider(Providers, RoutineProvider);
      Result := TModuleCodeMap.Build(ExtractFileName(Path), LineProvider, RoutineProvider, 0, Image.SizeOfImage,
        Resolver, Second);
    finally
      Image.Free;
    end;
  except
    on E: Exception do begin
      FreeAndNil(Result);
      WhyNot := E.ClassName + ': ' + E.Message;
    end;
  end;
end;

function TReferenceBinary.Select(Scope: TProfileScope): TArray<Cardinal>;
begin
  Result := nil;
  if not Measurable then
    Exit;
  var InScope: TArray<Boolean> := nil;
  if Scope <> nil then begin
    // As a collector asks (TCoverageCollector.ConsiderLoaded): the records the
    // scope selects inside a routine range AND the ones it selects outside
    // every range. Of those only the ones the routine analysis confirmed are
    // in FConfirmed -- on x64 the bodies of anonymous methods, whose entries
    // only .pdata knows. Left out, the lines a collector measures there were
    // lines "found only in measured modules" of a session with this reference.
    var Evaluated := Scope.Evaluate(FMap, True);
    InScope := Copy(Evaluated.Lines);
    for var I := 0 to High(InScope) do
      InScope[I] := InScope[I] or Evaluated.OutsideRoutines[I];
  end;
  var Contained := TDictionary<string, Boolean>.Create;
  try
    for var UnitName in FContainedUnits do
      Contained.AddOrSetValue(UnitName.ToLowerInvariant, True);
    var OwnUnitsOnly := (Scope = nil) or (Scope.Basis = TProfileScopeBasis.MainModule);
    var List := TList<Cardinal>.Create;
    try
      for var Rva in FConfirmed do begin
        var Index := FMap.FindLine(Rva);
        if Index < 0 then
          Continue;
        if (InScope <> nil) and not InScope[Index] then
          Continue;
        if OwnUnitsOnly then begin
          var Rec := FMap.Lines[Index];
          var UnitName := FMap.UnitName(Rec.UnitIndex);
          if (UnitName = '') or not SameText(ChangeFileExt(FMap.Files[Rec.FileIndex].Name, ''), UnitName) then
            Continue;
          if FUnitsKnown and (Contained.Count > 0) and not Contained.ContainsKey(UnitName.ToLowerInvariant) then
            Continue;
        end;
        List.Add(Rva);
      end;
      Result := List.ToArray;
    finally
      List.Free;
    end;
  finally
    Contained.Free;
  end;
end;

function AddReferenceToStore(Store: TProfileStore; const Options: TReferenceOptions): TArray<TReferenceBinaryReport>;
begin
  Result := nil;
  var ScopeOptions := Options.Scope;
  // The reference DEFINES the reference set; it cannot be given one.
  ScopeOptions.HasReferenceFiles := False;
  ScopeOptions.ReferenceFiles := nil;
  var Scope := TProfileScope.Create(ScopeOptions);
  // Read first, written afterwards: reading changes nothing, so a binary that
  // cannot be measured is known before the store is touched.
  var Items := TObjectList<TReferenceBinary>.Create(True);
  try
    var Usable := True;
    for var Binary in Options.Binaries do begin
      var Report := Default(TReferenceBinaryReport);
      Report.Path := Binary;
      var Clock := TStopwatch.StartNew;
      var Item := TReferenceBinary.Read(Binary, Options.Resolver, Options.ZydisDllPath);
      Items.Add(Item);
      Report.ReadMs := Clock.Elapsed.TotalMilliseconds;
      Report.Formats := Item.Formats;
      Report.WhyNot := Item.WhyNot;
      if (Report.WhyNot = '') and not Item.Measurable then
        Report.WhyNot := 'it has no line records a probe could take';
      Report.Confirmed := Length(Item.Confirmed);
      Usable := Usable and Item.Measurable;
      Result := Result + [Report];
    end;
    if Options.AllOrNothing and not Usable then
      Exit;
    for var I := 0 to Items.Count - 1 do begin
      if not Items[I].Measurable then
        Continue;
      var Selected := Items[I].Select(Scope);
      Result[I].Selected := Length(Selected);
      var Clock := TStopwatch.StartNew;
      Result[I].Stored := Store.AddReference(Items[I].Identity, Items[I].Map, Selected);
      Result[I].StoreMs := Clock.Elapsed.TotalMilliseconds;
    end;
  finally
    Items.Free;
    Scope.Free;
  end;
end;

end.
