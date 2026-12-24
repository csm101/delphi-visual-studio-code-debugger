unit GlobalTypesTests;

// The declared type of a unit-level variable, a local and a parameter, with TD32
// and with a .rsm and a .map alone (GlobalTypesSample.dpr, both bitnesses). The
// unit under test is small, so that its own types have one-byte ids.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TGlobalTypesTests = class
  public
    /// <summary>The program of the report: a form variable, bare, dotted and
    /// qualified with its unit, one that is nil, and Self in a method.</summary>
    [Test] procedure FormVariable_ReadsByItsDeclaredType;
    /// <summary>One global of every kind of named type.</summary>
    [Test] procedure GlobalsOfEveryNamedType_ReadRight;
    /// <summary>A pointer, an array, a type without a name: the .rsm alone does
    /// not say what they hold, and the answer is the reason.</summary>
    [Test] procedure WhatTheRsmDoesNotSay_IsRefusedWithTheReason;
    /// <summary>Locals and parameters of the same types, `const`, `var` and
    /// `out` included.</summary>
    [Test] procedure LocalsAndParameters_ReadRight;
    /// <summary>Offsets of three bytes, of a local and of a field.</summary>
    [Test] procedure LargeOffsets_AreReadWhole;
    /// <summary>An enumeration or a subrange has the width it is stored in: the
    /// next variable is no part of it.</summary>
    [Test] procedure NarrowTypes_ReadTheirOwnBytesOnly;
    /// <summary>Control: an integer that holds the address of an object has the
    /// value of an integer, and without its type no value at all.</summary>
    [Test] procedure AnIntegerHoldingAnObject_IsNotAnObject;
    /// <summary>Control: the types of the unit do have the ids these tests are
    /// about.</summary>
    [Test] procedure Fixture_HasOneByteTypeIds;
    /// <summary>A symbol file of another format is not waited for.</summary>
    [Test] procedure ForeignRsm_IsRefusedAtOnce;
  end;

implementation

uses
  System.SysUtils, System.IOUtils, System.Diagnostics,
  DebugInfoTypes, DebugInfoSet, RsmFileReader, ScopeRun;

const
  SAMPLE_NAME = 'GlobalTypesSample';
  UNIT_SOURCE = 'GlobalTypesUnit.pas';
  FORM_SOURCE = 'GlobalTypesForm.pas';
  NO_TARGET   = 'does not say to what';
  NO_TYPE     = 'its type is not in the loaded debug information';

procedure AtMarker(const Source, Marker: string; const Builds: array of TBuild; const Test: TScopeCheck);
begin
  var Body := Test;
  OnEveryBuild(SAMPLE_NAME, Builds, '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo(Source, Marker);
      Body(Run);
    end);
end;

procedure TGlobalTypesTests.FormVariable_ReadsByItsDeclaredType;
begin
  AtMarker(FORM_SOURCE, 'IN_FORM', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Check(Run.Value('FrmTypes').EndsWith('(TFrmTypes)'), 'FrmTypes reads ' + Run.Value('FrmTypes'));
      Run.Check(Run.Value('Self') = Run.Value('FrmTypes'), 'Self reads ' + Run.Value('Self'));
      Run.Expect('FrmTypes.FCount', '5');
      Run.Expect('GlobalTypesForm.FrmTypes.FCount', '5');
      Run.Expect('Self.FCount', '5');
      Run.Expect('FCount', '5');
      Run.Expect('FrmTypes.lblVersion.Caption', '''v1.2''');
      Run.Expect('FrmNever', 'nil (TFrmTypes)');
      Run.ExpectRefusal('FrmNever.FCount', 'nil');
      Run.Check(Run.Local('Self').Value.EndsWith('(TFrmTypes)'), 'the row of Self reads ' + Run.Local('Self').Value);
    end);
end;

procedure TGlobalTypesTests.GlobalsOfEveryNamedType_ReadRight;
begin
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('GThing.FCount', '5');
      Run.Expect('GThing.Caption', '''thing''');
      Run.Expect('GNilThing', 'nil (TThing)');
      Run.Expect('TThing(GAsObject).FCount', '5');
      Run.Check(Run.Value('GNamed').EndsWith('(INamed)'), 'GNamed reads ' + Run.Value('GNamed'));
      Run.Expect('GPair.Left', '11');
      Run.Expect('GPair.Right', '''right''');
      Run.Expect('GOldPair.First', '21');
      Run.Expect('GOldPair.Second', '''second''');
      Run.Expect('GShade', 'shMiddle');
      Run.Expect('GStarted', 'shDark');
      Run.Expect('GShades', '[shLight, shDark]');
      Run.Expect('GMeters + 1', '52');
      Run.Expect('GInteger', '61');
      Run.Expect('GText', '''text''');
      Run.Expect('GLamp', 'laBroken');
    end);
end;

procedure TGlobalTypesTests.WhatTheRsmDoesNotSay_IsRefusedWithTheReason;
begin
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.ExpectRefusal('GPairPtr.Left', NO_TARGET);
      Run.ExpectRefusal('PPair(GPairPtr)^.Left', NO_TARGET);
      Run.ExpectRefusal('GOldPairPtr^.First', NO_TARGET);
      Run.ExpectRefusal('GNumbers[1]', 'cannot index type "TNumbers"');
      Run.ExpectRefusal('GTriple', NO_TYPE);
      Run.ExpectRefusal('GMeta', NO_TYPE);
      Run.ExpectRefusal('GOpenRec', NO_TYPE);
      Run.ExpectRefusal('GOpenEnum', NO_TYPE);
      Run.ExpectRefusal('GSparse', NO_TYPE);
    end);
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bFull],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('GPairPtr.Left', '11');
      Run.Expect('GOldPairPtr^.First', '21');
      Run.Expect('GNumbers[1]', '32');
      Run.Expect('Length(GNumbers)', '3');
      Run.Expect('GTriple[2]', '42');
      Run.Expect('GSparse', 'spLarge');
    end);
end;

procedure TGlobalTypesTests.LocalsAndParameters_ReadRight;
begin
  AtMarker(UNIT_SOURCE, 'IN_LOCALS', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('AShade', 'shDark');
      Run.Expect('APair.Left', '11');
      Run.Expect('APair.Right', '''right''');
      Run.Expect('AMeters', '51');
      Run.Expect('AText', '''out''');
      Run.Expect('Pair.Left', '11');
      Run.Expect('Pair.Right', '''right''');
      Run.Expect('OldPair.First', '21');
      Run.Expect('Shades', '[shLight, shDark]');
      Run.Expect('Thing.FCount', '5');
      Run.Expect('Small + Level', '196');
      for var Name in ['AShade', 'APair', 'AMeters', 'AText', 'Shade', 'Spread', 'Named'] do
        Run.Check(not Run.Local(Name).Value.StartsWith('<'), Name + ' is listed as ' + Run.Local(Name).Value);
    end);
end;

procedure TGlobalTypesTests.LargeOffsets_AreReadWhole;
begin
  AtMarker(UNIT_SOURCE, 'IN_LARGE_FRAME', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('Nearest', '57');
      Run.Expect('Farther', '58');
      Run.Expect('Text', '''far''');
    end);
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bFull],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('GFar.Last', '53');
    end);
end;

procedure TGlobalTypesTests.NarrowTypes_ReadTheirOwnBytesOnly;
begin
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('Integer(GShade)', '1');
      Run.Expect('Ord(GShade)', '1');
      Run.Expect('GShade = shMiddle', 'True');
      Run.Expect('GPercent', '52');
      Run.Expect('GSmall', '-3');
      Run.Expect('Integer(GSmall)', '-3');
      Run.Expect('GLevel', '199');
      Run.Expect('GSpread', '-299');
      Run.Expect('GSpread - 1', '-300');
      Run.Expect('GSmall + GLevel', '196');
    end);
end;

procedure TGlobalTypesTests.AnIntegerHoldingAnObject_IsNotAnObject;
begin
  AtMarker(UNIT_SOURCE, 'IN_UNIT', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      var Shown := Run.Value('GDisguised');
      Run.Check(StrToInt64Def(Shown, 0) > 65536, 'GDisguised reads ' + Shown);
      Run.Expect('TThing(GDisguised).FCount', '5');
      TDebugInfoSet.TypesWithheldForTests := twMissing;
      try
        // The object is named, and neither variable is read as one.
        for var Name in ['GDisguised', 'GThing'] do begin
          Run.ExpectRefusal(Name, NO_TYPE);
          Run.ExpectRefusal(Name, Format('the address of a TThing object: TThing(%s) reads it as one', [Name]));
          Run.ExpectRefusal(Name + '.FCount', NO_TYPE);
        end;
        var Listed := Run.Value('GInteger');
        Run.Check(Listed.Contains(NO_TYPE) and not Listed.Contains('object'), 'GInteger reads ' + Listed);
      finally
        TDebugInfoSet.TypesWithheldForTests := twNothing;
      end;
    end);
end;

function RsmOf(const Folder: string): string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\TestTarget\') + Folder + '\RsmOnly\' + SAMPLE_NAME + '.rsm';
end;

procedure TGlobalTypesTests.Fixture_HasOneByteTypeIds;
const
  // `$2A len Name`, three flag bytes, a hash of four, and an id whose lowest bit
  // is clear is one byte long.
  BYTES_AFTER_THE_NAME = 7;
begin
  for var Folder in ['Win32', 'Win64'] do begin
    var Bytes := TFile.ReadAllBytes(RsmOf(Folder));
    var Declaration := TEncoding.ANSI.GetBytes('*'#6'TThing');
    var Found := False;
    for var I := 0 to High(Bytes) - Length(Declaration) - BYTES_AFTER_THE_NAME do begin
      Found := CompareMem(@Bytes[I], @Declaration[0], Length(Declaration)) and
        (Bytes[I + Length(Declaration) + BYTES_AFTER_THE_NAME] and 1 = 0);
      if Found then
        Break;
    end;
    Assert.IsTrue(Found, Folder + ': TThing has a longer id, the unit has grown');
  end;
end;

procedure TGlobalTypesTests.ForeignRsm_IsRefusedAtOnce;
const
  AT_ONCE_MS = 2000;   // a wait for the index of a file lasts 5 seconds and more
begin
  var Path := TPath.GetTempFileName;
  try
    // The header of a .rsm of Delphi 2007.
    TFile.WriteAllBytes(Path, TEncoding.ANSI.GetBytes('CSH6'#1#0#0#0#8#0#0#0'and more'));
    var Reader := TRsmFile.Create;
    var Kept: IInterface := Reader;
    var Clock := TStopwatch.StartNew;
    Reader.LoadFromFile(Path);
    var Global: TGlobalSymbol;
    Assert.IsFalse(Reader.Loaded, 'it was accepted');
    Assert.IsFalse(Reader.IsStillReading, 'it is still being read');
    Assert.IsFalse(Reader.FindGlobal('Anything', Global), 'it has a global');
    Assert.AreEqual(0, Integer(Reader.LookupTypeKind('TForm')));
    Assert.IsTrue(Clock.ElapsedMilliseconds < AT_ONCE_MS, Format('it took %d ms', [Clock.ElapsedMilliseconds]));
    Kept := nil;
  finally
    TFile.Delete(Path);
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TGlobalTypesTests);

end.
