unit MapReaderTests;

// Unit tests for TMapFile. Name resolution runs against the freshly-built
// TestTarget.map; the layout cases run against synthetic MAP files, because the
// shapes they need (a .text past 4 MB) cannot be built cheaply. Neither needs a
// live debug session.

interface

uses
  DUnitX.TestFramework,
  MapFileReader;

type
  [TestFixture]
  TMapReaderTests = class
  private
    FTempDir: string;
    FMapPath: string;
    procedure WriteSyntheticMap(const MapText: string);
    function  LoadSyntheticMap: TMapFile;
    procedure CheckTextLineBindsPastTheDetailedMap(Is64Bit: Boolean);
  public
    [TearDown]
    procedure TearDown;
    // Regression for the SampleApp getter-address miss: the MAP qualifies a
    // method with its unit but without the dotted namespace
    // (`Forms.TApplication.GetMainFormHandle`), so a `ClassName.Method` getter
    // lookup (`TApplication.GetMainFormHandle`) matched neither the exact full
    // name nor (safely) the bare last segment. NameToRva must resolve it via
    // the `Class.Method` (last-two-segments) index, ignoring the unit prefix.
    [Test]
    procedure NameToRva_ClassMethod_ResolvesIgnoringUnitPrefix;
    // GitHub issue #12. The detailed map of segments follows the segment table
    // and lists segment-RELATIVE offsets; once .text passes 4 MB they exceed
    // the preferred base, and the segment-table scan took the last one as
    // segment 1's base. Every .text breakpoint then bound to a bogus address
    // while still being reported verified. Both widths of the Start column.
    [Test]
    procedure SegmentTable_PE32_IgnoresDetailedMapOffsetsAboveThePreferredBase;
    [Test]
    procedure SegmentTable_PE32Plus_IgnoresDetailedMapOffsetsAboveThePreferredBase;
    // Delphi writes a second "Line numbers for" section for the same file for
    // its .itext code (initialization/finalization, a program's main block).
    // Only the first section was indexed, so a line there had no address and an
    // address there had no line.
    [Test]
    procedure LineNumbers_ItextSectionOfTheSameFile_IsIndexed;
    // The same, with the index read back from the .idx sidecar a previous load
    // wrote: the sidecar must keep every section, not one per file.
    [Test]
    procedure LineNumbers_ItextSectionOfTheSameFile_SurvivesTheSidecar;
    // A generic instantiated inside a unit gets its own section, and its code
    // sits between the unit's own lines. An address in the unit's code right
    // after the generic's was attributed to the generic: the lookup loaded only
    // the section starting closest before the address, then took the nearest
    // loaded record. Found on a real 139 MB MAP by DevTools\MapLineRvaProbe.
    [Test]
    procedure RvaToSourceLine_AfterAnInterleavedSection_ResolvesToItsOwnFile;
    // Two sections with a record at the same address, at a unit boundary: the
    // later section (the unit whose code starts there) must win whatever order
    // the files were loaded in. It used to be whichever was loaded first.
    [Test]
    procedure RvaToSourceLine_SharedAddressAtAUnitBoundary_GoesToTheLaterSection;
    // A Win32 unit's final `end.` record often lies a few bytes past the unit,
    // inside the next unit's first routine (1410 of 6594 units on a real MAP).
    // Taken at face value it made a step-into there stop and show the previous
    // unit's `end.`. The detailed map says whose code that is: the record must
    // be ignored, both for address -> line and for binding a breakpoint.
    [Test]
    procedure RvaToSourceLine_UnitEndRecordPastItsUnit_IsNotUsed;
    // Bytes at the start of a unit with no line of their own (an
    // initialization prologue) must have no line, not the previous unit's
    // last one, which is the nearest preceding record.
    [Test]
    procedure RvaToSourceLine_UnitPrologueBeforeItsFirstLine_HasNoLine;
    // A breakpoint is bound right after the MAP starts indexing. The lookup
    // gave up after 50 ms, recorded the file as loaded although the index was
    // not there yet, and never looked again: the breakpoint stayed unverified
    // for the whole session. Seen live on the MapOnlyBigText fixture whenever
    // its sidecar took longer than 50 ms to load.
    [Test]
    procedure SourceLineToRva_RightAfterLoad_WaitsForTheIndex;
    // "Indexing pending" means a worker is running that will publish the
    // index. A reader with nothing to index -- its file does not exist, or is
    // empty and cannot be mapped -- has no worker and never will be ready; it
    // reported "pending" for ever, and whoever polled for the index (the
    // routine analysis of a session) never looked at the module.
    [Test]
    procedure IndexingPending_WithNoFileToIndex_IsFalse;
    [Test]
    procedure IndexingPending_WhileTheIndexIsBuilt_ThenFalseOnceItIsReady;
    // The shift of a module mapped BELOW the main image is `Base -
    // exeImageBase` modulo 2^64, and every Delphi MAP has one public at a
    // negative offset (`SysInit.__ImageBase`). Their sum carries, on purpose.
    // In a build with overflow checking -- the adapter, and now this runner --
    // it raised EIntOverflow on the index thread, which ended before any
    // public was published: the MAP named no routine of that module.
    [Test]
    procedure Publics_OfAModuleMappedBelowTheMainImage_AreIndexed;
    // A MAP whose index thread raises: a detailed-map row whose offset wraps
    // its segment's address (EIntOverflow under the checks this runner, the
    // adapter and the MCP server are built with). The exception ended the
    // thread without a word: nothing logged, nothing said, and the reader went
    // on without line records or publics. It must say what happened (the file
    // and the exception), stop reporting its index as pending, and let nobody
    // wait for it: a name lookup waited 50 ms for publics that would never
    // come, every time. A sound MAP says nothing.
    [Test]
    procedure IndexThreadThatRaises_SaysSo_AndNobodyWaitsForTheIndex;
  end;

implementation

uses
  System.SysUtils, System.IOUtils,
  Winapi.Windows,
  DebugInfoTypes;

const
  SYNTHETIC_PREFERRED_BASE = $400000;
  BIG_UNIT_SOURCE          = 'C:\src\BigUnit.pas';
  // .text base RVA $1000 + BigUnit's .text offset $063EF864.
  BIG_UNIT_TEXT_LINE       = 10;
  BIG_UNIT_TEXT_RVA        = $63F0864;
  // .itext base RVA $6501000 + offset $10.
  BIG_UNIT_ITEXT_LINE      = 40;
  BIG_UNIT_ITEXT_RVA       = $6501010;

// A MAP of an image whose .text is ~100 MB, reduced to the lines the reader
// looks at. BigUnit starts past the 4 MB preferred base inside .text, and its
// offset appears in the detailed map and in the publics -- both of which the
// segment-table scan used to read as segment rows.
function BigImageMapText(Is64Bit: Boolean): string;
begin
  var SegmentRows: TArray<string>;
  if Is64Bit then
    SegmentRows := [
      ' Start                 Length     Name                   Class',
      ' 0001:0000000000401000 06500000H .text                   CODE',
      ' 0002:0000000006901000 00001000H .itext                  ICODE',
      ' 0003:0000000006902000 00001000H .data                   DATA',
      ' 0004:0000000006903000 00001000H .bss                    BSS',
      ' 0005:0000000000400000 00000024H .tls                    TLS']
  else
    SegmentRows := [
      ' Start         Length     Name                   Class',
      ' 0001:00401000 06500000H .text                   CODE',
      ' 0002:06901000 00001000H .itext                  ICODE',
      ' 0003:06902000 00001000H .data                   DATA',
      ' 0004:06903000 00001000H .bss                    BSS',
      ' 0005:00000000 00000024H .tls                    TLS'];
  var Lines: TArray<string> := [''] + SegmentRows + [
    '',
    '',
    'Detailed map of segments',
    '',
    ' 0001:00000000 063EF864 C=CODE     S=.text    G=(none)   M=System   ACBP=A9',
    ' 0001:063EF864 000587E8 C=CODE     S=.text    G=(none)   M=BigUnit  ACBP=A9',
    ' 0002:00000000 00000100 C=ICODE    S=.itext   G=(none)   M=BigUnit  ACBP=A9',
    '',
    '',
    '  Address             Publics by Name',
    '',
    ' 0001:063EF864       BigUnit.DoWork',
    '',
    '',
    '  Address             Publics by Value',
    '',
    ' 0001:063EF864       BigUnit.DoWork',
    '',
    '',
    'Line numbers for BigUnit(' + BIG_UNIT_SOURCE + ') segment .text',
    '',
    '    10 0001:063EF864    11 0001:063EF870',
    '',
    'Line numbers for BigUnit(' + BIG_UNIT_SOURCE + ') segment .itext',
    '',
    '    40 0002:00000010    41 0002:00000018',
    '',
    'Bound resource files',
    '',
    'Program entry point at 0002:00000010',
    ''];
  Result := string.Join(#13#10, Lines);
end;

// A small PE32 image (.text at RVA $1000) whose MAP has the given detailed-map
// rows and "Line numbers for" sections (each a header plus one data line).
function SmallImageMapTextWithUnits(const UnitRows, Sections: array of string): string;
begin
  var Lines: TArray<string> := [
    '',
    ' Start         Length     Name                   Class',
    ' 0001:00401000 00010000H .text                   CODE',
    ' 0002:00411000 00001000H .data                   DATA',
    '',
    '',
    'Detailed map of segments',
    ''];
  for var UnitRow in UnitRows do
    Lines := Lines + [UnitRow];
  Lines := Lines + [
    '',
    '',
    '  Address             Publics by Value',
    '',
    ' 0001:00001000       UnitU.Run',
    ''];
  var Index := 0;
  while Index + 1 <= High(Sections) do begin
    Lines := Lines + ['', Sections[Index], '', Sections[Index + 1]];
    Inc(Index, 2);
  end;
  Lines := Lines + ['', 'Bound resource files', ''];
  Result := string.Join(#13#10, Lines);
end;

// The same, with one System unit covering the whole .text: the sections'
// units are not in the detailed map, so no record can be checked against it.
function SmallImageMapText(const Sections: array of string): string;
begin
  Result := SmallImageMapTextWithUnits(
    [' 0001:00000000 00010000 C=CODE     S=.text    G=(none)   M=System   ACBP=A9'], Sections);
end;

// Three units back to back in .text, shaped like a real Win32 MAP: UnitA's
// final `end.` record lies 4 bytes INTO UnitB (offset $1104), and UnitC's code
// starts with a prologue that has no line -- its first record is at +$C.
// RVA = $1000 (.text base) + offset.
function UnitRangesMapText: string;
begin
  Result := SmallImageMapTextWithUnits([
    ' 0001:00001000 00000100 C=CODE     S=.text    G=(none)   M=UnitA    ACBP=A9',
    ' 0001:00001100 00000100 C=CODE     S=.text    G=(none)   M=UnitB    ACBP=A9',
    ' 0001:00001200 00000100 C=CODE     S=.text    G=(none)   M=UnitC    ACBP=A9'], [
    'Line numbers for UnitA(C:\src\UnitA.pas) segment .text',
    '    10 0001:00001000    20 0001:000010F0    30 0001:00001104',
    'Line numbers for UnitB(C:\src\UnitB.pas) segment .text',
    '     5 0001:00001100     6 0001:00001108     7 0001:000011F0',
    'Line numbers for UnitC(C:\src\UnitC.pas) segment .text',
    '    40 0001:0000120C    41 0001:00001210']);
end;

// UnitU's own lines at .text offsets $1000 / $1100 / $1300, with a generic from
// Gen.pas instantiated in between at $1200; UnitV instantiates the same generic
// elsewhere. RVA = $1000 (.text base) + offset.
function InterleavedMapText: string;
begin
  Result := SmallImageMapText([
    'Line numbers for UnitU(C:\src\UnitU.pas) segment .text',
    '    10 0001:00001000    11 0001:00001100    30 0001:00001300',
    'Line numbers for UnitU(C:\src\Gen.pas) segment .text',
    '   500 0001:00001200',
    'Line numbers for UnitV(C:\src\Gen.pas) segment .text',
    '   600 0001:00005000']);
end;

// As seen on a real MAP at a unit boundary: UnitA's generic section ends with a
// record at UnitA's end address, $2000, where UnitB's code and its first
// record begin.
function UnitBoundaryMapText: string;
begin
  Result := SmallImageMapText([
    'Line numbers for UnitA(C:\src\Gen.pas) segment .text',
    '   900 0001:00002000',
    'Line numbers for UnitB(C:\src\UnitB.pas) segment .text',
    '    20 0001:00002000    21 0001:00002010']);
end;

// A small PE32 image as a real MAP lists it: `SysInit.__ImageBase` -- the
// image's own base seen from .data, hence the negative offset ($11000 +
// $FFFEF000 is 0 modulo 2^32) -- ahead of an ordinary routine.
function ImageBasePublicMapText: string;
begin
  var Lines: TArray<string> := [
    '',
    ' Start         Length     Name                   Class',
    ' 0001:00401000 00010000H .text                   CODE',
    ' 0002:00411000 00001000H .data                   DATA',
    '',
    '',
    'Detailed map of segments',
    '',
    ' 0001:00000000 00010000 C=CODE     S=.text    G=(none)   M=UnitU    ACBP=A9',
    '',
    '',
    '  Address             Publics by Value',
    '',
    ' 0002:FFFEF000       SysInit.__ImageBase',
    ' 0001:00001000       UnitU.Run',
    '',
    '',
    'Line numbers for UnitU(C:\src\UnitU.pas) segment .text',
    '',
    '    10 0001:00001000    11 0001:00001010',
    '',
    'Bound resource files',
    ''];
  Result := string.Join(#13#10, Lines);
end;

// UnitRangesMapText with one more row in its detailed map: segment 1 at offset
// $FFFFFFFFFFFFFFF0. Added to the segment's address the offset carries, which
// a build with overflow checking turns into EIntOverflow on the index thread,
// before anything is published.
function CorruptDetailedMapText: string;
begin
  Result := UnitRangesMapText.Replace(
    ' 0001:00001000 00000100 C=CODE     S=.text    G=(none)   M=UnitA    ACBP=A9',
    ' 0001:FFFFFFFFFFFFFFF0 00000010 C=CODE     S=.text    G=(none)   M=Corrupt  ACBP=A9'#13#10 +
    ' 0001:00001000 00000100 C=CODE     S=.text    G=(none)   M=UnitA    ACBP=A9');
end;

// The background indexer publishes the unit sections first and the publics
// last, so "publics done" means everything a line lookup reads is in place.
procedure WaitUntilIndexed(Map: TMapFile);
const
  INDEX_DEADLINE_MS = 10000;
begin
  var Deadline := GetTickCount64 + INDEX_DEADLINE_MS;
  while Map.BackgroundIndexingPending do begin
    if GetTickCount64 > Deadline then
      Assert.Fail('synthetic MAP not indexed within 10 s');
    Sleep(5);
  end;
end;

procedure TMapReaderTests.WriteSyntheticMap(const MapText: string);
begin
  FTempDir := TPath.Combine(TPath.GetTempPath, 'MapReaderTests-' + TGUID.NewGuid.ToString);
  TDirectory.CreateDirectory(FTempDir);
  FMapPath := TPath.Combine(FTempDir, 'BigImage.map');
  TFile.WriteAllText(FMapPath, MapText, TEncoding.ASCII);
end;

function TMapReaderTests.LoadSyntheticMap: TMapFile;
begin
  Result := TMapFile.Create;
  Result.LoadFromFile(FMapPath, SYNTHETIC_PREFERRED_BASE);
  WaitUntilIndexed(Result);
end;

procedure TMapReaderTests.Publics_OfAModuleMappedBelowTheMainImage_AreIndexed;
begin
  WriteSyntheticMap(ImageBasePublicMapText);
  var ModuleBase: Int64 := $3A000000;
  var MainBase: Int64 := $60000000;
  var RunRva: Int64 := $2000;   // .text at RVA $1000 + offset $1000
  // Both as the session has them, modulo 2^64: signed here, then cast.
  var Shift := UInt64(ModuleBase - MainBase);
  var ExpectedRva := UInt64(RunRva + ModuleBase - MainBase);
  var Map := TMapFile.Create;
  try
    Map.LoadFromFile(FMapPath, SYNTHETIC_PREFERRED_BASE, Shift);
    WaitUntilIndexed(Map);
    var Rva: UInt64;
    Assert.IsTrue(Map.NameToRva('UnitU.Run', Rva),
      'the public after SysInit.__ImageBase is not indexed: the index thread ended on the sum that wraps');
    Assert.AreEqual(ExpectedRva, Rva, 'UnitU.Run is at the wrong address in the main image''s RVA space');
    var Name: string;
    Assert.IsTrue(Map.RvaToFunctionName(Rva, Name), 'the address of UnitU.Run has no routine name');
    Assert.IsTrue(Name.EndsWith('Run'), 'wrong routine name: ' + Name);
    var Loc: TSourceLocation;
    Assert.IsTrue(Map.RvaToSourceLine(Rva, Loc), 'the address of UnitU.Run has no line');
    Assert.AreEqual(10, Loc.Line);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.TearDown;
begin
  if (FTempDir <> '') and TDirectory.Exists(FTempDir) then
    TDirectory.Delete(FTempDir, True);
  FTempDir := '';
end;

procedure TMapReaderTests.NameToRva_ClassMethod_ResolvesIgnoringUnitPrefix;
var
  Map:     TMapFile;
  Rva:     UInt64;
  MapPath: string;
begin
  MapPath := ExtractFilePath(ParamStr(0)) +
    '..\..\TestTarget\Win64\Debug\TestTarget.map';
  if not FileExists(MapPath) then
    Assert.Fail('TestTarget.map not found at ' + MapPath +
                ' -- run build_target.bat first');
  Map := TMapFile.Create;
  try
    Map.LoadFromFile(MapPath);
    // TWidget.Mult is a public method; the MAP stores it unit-qualified
    // (e.g. TestTarget.TWidget.Mult). The Class.Method lookup must find it.
    Assert.IsTrue(Map.NameToRva('TWidget.Mult', Rva) and (Rva > 0),
      'TWidget.Mult must resolve by Class.Method, ignoring the unit prefix');
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.SegmentTable_PE32_IgnoresDetailedMapOffsetsAboveThePreferredBase;
begin
  CheckTextLineBindsPastTheDetailedMap(False);
end;

procedure TMapReaderTests.SegmentTable_PE32Plus_IgnoresDetailedMapOffsetsAboveThePreferredBase;
begin
  CheckTextLineBindsPastTheDetailedMap(True);
end;

procedure TMapReaderTests.CheckTextLineBindsPastTheDetailedMap(Is64Bit: Boolean);
begin
  WriteSyntheticMap(BigImageMapText(Is64Bit));
  var Map := LoadSyntheticMap;
  try
    var Rva: UInt64;
    Assert.IsTrue(Map.SourceLineToRva(BIG_UNIT_SOURCE, BIG_UNIT_TEXT_LINE, Rva),
      'a .text line of BigUnit must have an address');
    Assert.AreEqual<UInt64>(BIG_UNIT_TEXT_RVA, Rva,
      Format('.text line bound to RVA $%x; segment 1 base must be $1000', [Rva]));
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.LineNumbers_ItextSectionOfTheSameFile_IsIndexed;
begin
  WriteSyntheticMap(BigImageMapText(False));
  var Map := LoadSyntheticMap;
  try
    var Rva: UInt64;
    Assert.IsTrue(Map.SourceLineToRva(BIG_UNIT_SOURCE, BIG_UNIT_ITEXT_LINE, Rva),
      'a line in the .itext section must have an address');
    Assert.AreEqual<UInt64>(BIG_UNIT_ITEXT_RVA, Rva);
    var Loc: TSourceLocation;
    Assert.IsTrue(Map.RvaToSourceLine(BIG_UNIT_ITEXT_RVA, Loc),
      'an address in the .itext section must have a line');
    Assert.AreEqual(BIG_UNIT_ITEXT_LINE, Loc.Line);
    Assert.AreEqual(BIG_UNIT_SOURCE, Loc.SourceFile);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.LineNumbers_ItextSectionOfTheSameFile_SurvivesTheSidecar;
begin
  WriteSyntheticMap(BigImageMapText(False));
  // The first load scans the MAP and writes the sidecar; the second reads it.
  LoadSyntheticMap.Free;
  Assert.IsTrue(TFile.Exists(FMapPath + '.idx'), 'the first load must write the .idx sidecar');
  var Map := LoadSyntheticMap;
  try
    var Rva: UInt64;
    Assert.IsTrue(Map.SourceLineToRva(BIG_UNIT_SOURCE, BIG_UNIT_ITEXT_LINE, Rva),
      'a line in the .itext section must have an address after a sidecar load');
    Assert.AreEqual<UInt64>(BIG_UNIT_ITEXT_RVA, Rva);
    Assert.IsTrue(Map.SourceLineToRva(BIG_UNIT_SOURCE, BIG_UNIT_TEXT_LINE, Rva),
      'the .text section must still be there after a sidecar load');
    Assert.AreEqual<UInt64>(BIG_UNIT_TEXT_RVA, Rva);
  finally
    Map.Free;
  end;
end;

procedure CheckLine(Map: TMapFile; Rva: UInt64; const ExpectedFile: string; ExpectedLine: Integer);
begin
  var Loc: TSourceLocation;
  Assert.IsTrue(Map.RvaToSourceLine(Rva, Loc), Format('RVA $%x must have a line', [Rva]));
  Assert.AreEqual(ExpectedFile + ':' + IntToStr(ExpectedLine),
    ExtractFileName(Loc.SourceFile) + ':' + IntToStr(Loc.Line), Format('line of RVA $%x', [Rva]));
end;

procedure TMapReaderTests.RvaToSourceLine_SharedAddressAtAUnitBoundary_GoesToTheLaterSection;
begin
  WriteSyntheticMap(UnitBoundaryMapText);
  var Map := LoadSyntheticMap;
  try
    // Load Gen.pas first, the order that used to keep its record.
    var Rva: UInt64;
    Assert.IsTrue(Map.SourceLineToRva('C:\src\Gen.pas', 900, Rva), 'Gen.pas:900 must have an address');
    CheckLine(Map, $3000, 'UnitB.pas', 20);
    CheckLine(Map, $3008, 'UnitB.pas', 20);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.RvaToSourceLine_UnitEndRecordPastItsUnit_IsNotUsed;
begin
  WriteSyntheticMap(UnitRangesMapText);
  var Map := LoadSyntheticMap;
  try
    // UnitB+4: the previous unit's `end.` record sits exactly here.
    CheckLine(Map, $2104, 'UnitB.pas', 5);
    CheckLine(Map, $2108, 'UnitB.pas', 6);
    var Rva: UInt64;
    Assert.IsFalse(Map.SourceLineToRva('C:\src\UnitA.pas', 30, Rva),
      Format('UnitA.pas:30 has no code of its own, yet bound to RVA $%x', [Rva]));
    CheckLine(Map, $20F0, 'UnitA.pas', 20);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.RvaToSourceLine_UnitPrologueBeforeItsFirstLine_HasNoLine;
begin
  WriteSyntheticMap(UnitRangesMapText);
  var Map := LoadSyntheticMap;
  try
    // UnitC starts at $2200; its first record is at $220C. UnitB.pas:7 at
    // $21F0 is the nearest preceding record, within the 512-byte span.
    var Loc: TSourceLocation;
    Assert.IsFalse(Map.RvaToSourceLine($2204, Loc),
      Format('UnitC''s prologue resolved to %s:%d', [ExtractFileName(Loc.SourceFile), Loc.Line]));
    CheckLine(Map, $220C, 'UnitC.pas', 40);
    CheckLine(Map, $21F8, 'UnitB.pas', 7);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.SourceLineToRva_RightAfterLoad_WaitsForTheIndex;
const
  FIXTURE_DIR = '..\..\TestTarget\';
  SOURCE      = 'MapOnlyBigText.dpr';
  MARKER      = 'MAPBIG_MAIN';
begin
  var FixtureDir := ExpandFileName(ExtractFilePath(ParamStr(0)) + FIXTURE_DIR);
  var MapPath := FixtureDir + 'Win32\Debug\MapOnlyBigText.map';
  Assert.IsTrue(FileExists(MapPath), MapPath + ' not found -- run build_target.bat');
  var MarkerLine := 0;
  var SourceLines := TFile.ReadAllLines(FixtureDir + SOURCE);
  for var Index := 0 to High(SourceLines) do
    if SourceLines[Index].Contains(MARKER) then
      MarkerLine := Index + 1;
  Assert.IsTrue(MarkerLine > 0, MARKER + ' not found in ' + SOURCE);

  var Map := TMapFile.Create;
  try
    // Deliberately NOT waiting for the index: this is what a breakpoint
    // request right after launch does.
    Map.LoadFromFile(MapPath, SYNTHETIC_PREFERRED_BASE);
    var Rva: UInt64;
    Assert.IsTrue(Map.SourceLineToRva(SOURCE, MarkerLine, Rva),
      Format('%s:%d must bind even when asked before the index is ready', [SOURCE, MarkerLine]));
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.RvaToSourceLine_AfterAnInterleavedSection_ResolvesToItsOwnFile;
begin
  WriteSyntheticMap(InterleavedMapText);
  var Map := LoadSyntheticMap;
  try
    // First lookup, nothing loaded: UnitU.pas:30 follows Gen.pas:500 by $100.
    CheckLine(Map, $2300, 'UnitU.pas', 30);
    // Inside the generic's code, and back in UnitU's after it with both loaded.
    CheckLine(Map, $2210, 'Gen.pas', 500);
    CheckLine(Map, $2310, 'UnitU.pas', 30);
    CheckLine(Map, $6000, 'Gen.pas', 600);
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.IndexingPending_WithNoFileToIndex_IsFalse;

  procedure CheckNothingIsPending(const Caption, Path: string);
  begin
    var Map := TMapFile.Create;
    try
      Map.LoadFromFile(Path, SYNTHETIC_PREFERRED_BASE);
      Assert.IsFalse(Map.BackgroundIndexingPending,
        Caption + ': reported as still indexing, with nothing to index and no worker running');
      // And it does not claim tables it does not have.
      var Complete := True;
      Assert.AreEqual(0, Integer(Length(Map.RoutineRanges(Complete))), Caption + ': routine ranges out of nothing');
      Assert.IsFalse(Complete, Caption + ': its empty routine table is reported complete');
      Complete := True;
      Assert.AreEqual(0, Integer(Length(Map.LineRecordTable(Complete).Records)), Caption + ': line records out of nothing');
      Assert.IsFalse(Complete, Caption + ': its empty line table is reported complete');
    finally
      Map.Free;
    end;
  end;

begin
  // Never loaded at all.
  var Fresh := TMapFile.Create;
  try
    Assert.IsFalse(Fresh.BackgroundIndexingPending, 'a reader nothing was loaded into reports indexing');
  finally
    Fresh.Free;
  end;
  WriteSyntheticMap('');
  CheckNothingIsPending('a file that does not exist', TPath.Combine(FTempDir, 'no-such.map'));
  // Empty: it exists, and a mapping of zero bytes cannot be created.
  CheckNothingIsPending('an empty file', FMapPath);
end;

procedure TMapReaderTests.IndexingPending_WhileTheIndexIsBuilt_ThenFalseOnceItIsReady;
// The other half: the answer is still "not pending" only once the index is
// there. A reader that said so too early would have its tables read while they
// are being built.
begin
  var MapPath := ExtractFilePath(ParamStr(0)) + '..\..\TestTarget\Win64\Debug\TestTarget.map';
  Assert.IsTrue(FileExists(MapPath), 'fixture missing: ' + MapPath);
  var Map := TMapFile.Create;
  try
    Map.LoadFromFile(MapPath, SYNTHETIC_PREFERRED_BASE);
    var Deadline := GetTickCount64 + 30000;
    while Map.BackgroundIndexingPending and (GetTickCount64 < Deadline) do
      Sleep(1);
    Assert.IsFalse(Map.BackgroundIndexingPending, 'the index of TestTarget.map was not ready in 30 s');
    var Complete := False;
    var Ranges := Map.RoutineRanges(Complete);
    Assert.IsTrue(Complete and (Length(Ranges) > 0),
      'not pending any more, and the routine table is not there: "not pending" was said before the index was ready');
  finally
    Map.Free;
  end;
end;

procedure TMapReaderTests.IndexThreadThatRaises_SaysSo_AndNobodyWaitsForTheIndex;
const
  FAILURE_DEADLINE_MS = 10000;
  LOOKUPS             = 20;
  // Twenty lookups that each waited out the 50 ms budget took a second.
  LOOKUPS_BUDGET_MS   = 250;
begin
  // The control: the same MAP without the row says nothing.
  WriteSyntheticMap(UnitRangesMapText);
  var Sound := LoadSyntheticMap;
  try
    Assert.AreEqual('', Sound.BackgroundIndexFailure, 'a sound MAP reports an index failure');
  finally
    Sound.Free;
  end;

  var CorruptPath := TPath.Combine(FTempDir, 'Corrupt.map');
  TFile.WriteAllText(CorruptPath, CorruptDetailedMapText, TEncoding.ASCII);
  var Map := TMapFile.Create;
  try
    Map.LoadFromFile(CorruptPath, SYNTHETIC_PREFERRED_BASE);
    var Deadline := GetTickCount64 + FAILURE_DEADLINE_MS;
    while (Map.BackgroundIndexFailure = '') and (GetTickCount64 < Deadline) do
      Sleep(5);
    var Failure := Map.BackgroundIndexFailure;
    Assert.IsTrue(Failure.Contains('Corrupt.map') and Failure.Contains('EIntOverflow'),
      'the index thread of a MAP that makes it raise ended, and the reader does not say so: "' + Failure + '"');
    Assert.IsFalse(Map.BackgroundIndexingPending, 'a reader whose index thread failed reports its index as pending');

    var Started := GetTickCount64;
    var Rva: UInt64;
    for var Lookup := 1 to LOOKUPS do
      Map.NameToRva('UnitU.Run', Rva);
    var Took := GetTickCount64 - Started;
    Assert.IsTrue(Took < LOOKUPS_BUDGET_MS, Format('%d name lookups on a MAP whose index failed took %d ms: each ' +
      'one waited for publics that will never come', [LOOKUPS, Took]));
    Started := GetTickCount64;
    var Complete := True;
    Map.LineRecordTable(Complete);
    Took := GetTickCount64 - Started;
    Assert.IsFalse(Complete, 'a MAP whose index failed calls its line records complete');
    Assert.IsTrue(Took < LOOKUPS_BUDGET_MS, Format('the line records of a MAP whose index failed took %d ms to ' +
      'answer: the enumeration waited for an index that will never come', [Took]));
  finally
    Map.Free;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TMapReaderTests);

end.
