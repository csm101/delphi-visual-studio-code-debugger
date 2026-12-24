unit EvalComparisonTests;

// What the comparison of the released versions found (DevTools\ExprDiffProbe):
// answers that were wrong, or that an older version had and a newer one had not.
// The values are those the source of the fixture gives.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TEvalComparisonTests = class
  public
    /// <summary>A 32-bit type with no sign keeps its four bytes, and ShortInt has a
    /// name in TD32 too.</summary>
    [Test] procedure IntegerTypes_HaveTheirWidthAndSign;
    /// <summary>A property whose getter is abstract where it is declared is read by the
    /// getter of the object's class.</summary>
    [Test] procedure AbstractGetter_RunsTheOverride;
    /// <summary>A Real48 or an 80-bit Extended is a number to every operator.</summary>
    [Test] procedure OldFloats_Compute;
    /// <summary>A class reference that leads to no object shows what it holds, not
    /// the address of the variable, and has no fields.</summary>
    [Test] procedure ReferenceToNoObject_ShowsWhatItHolds;
    /// <summary>The header of a Variant array has the target's pointer in it.</summary>
    [Test] procedure VariantArrays_ReadOnBothBitnesses;
    /// <summary>`in` looks at the whole set, also past the width of a register.</summary>
    [Test] procedure WideSet_HasEveryElement;
    /// <summary>With TD32 alone a `var` parameter of a routine another unit can call
    /// is the caller's variable, not its address.</summary>
    [Test] procedure VarParameters_WithTd32Alone;
    /// <summary>A number is passed as the declared parameter stores it.</summary>
    [Test] procedure LiteralArguments_TakeTheDeclaredType;
    /// <summary>Control: the end of a mangled name cut at its longest is a hash, and
    /// says nothing about a parameter.</summary>
    [Test] procedure HashOfALongName_IsNoParameter;
  end;

implementation

uses
  System.SysUtils,
  ParameterPassing, ScopeRun;

const
  TARGET_NAME   = 'TestTarget';
  TARGET_SOURCE = 'TestTargetCore.pas';
  PARAM_NAME    = 'ParameterSample';
  PARAM_SOURCE  = 'ParameterSample.dpr';

procedure AtMarker(const Sample, Source, Marker, Args: string; const Builds: array of TBuild; const Test: TScopeCheck);
begin
  var StopSource := Source;
  var StopMarker := Marker;
  var Body := Test;
  OnEveryBuild(Sample, Builds, Args,
    procedure(Run: TScopeRun)
    begin
      Run.RunTo(StopSource, StopMarker);
      Body(Run);
    end);
end;

procedure TEvalComparisonTests.IntegerTypes_HaveTheirWidthAndSign;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'PRIMITIVE_DISPLAY', '', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('VCardinal', '4000000000');
      Run.Expect('VLongWord', '3221225472');
      Run.Expect('VShortInt', '-77');
      Run.Expect('Word(VShortInt)', '65459');
    end);
end;

procedure TEvalComparisonTests.AbstractGetter_RunsTheOverride;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'REAL_SCENARIO', '--run-real-scenario', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('SL.Strings[0]', '''HELLO_VAROUT''');
      Run.Expect('SL[0]', '''HELLO_VAROUT''');
      // Another abstract method of the same class was not run in its place.
      Run.Expect('SL.Count', '1');
    end);
end;

procedure TEvalComparisonTests.OldFloats_Compute;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'NESTED_INC', '', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('R48', '3.5');
      Run.Expect('Ext1 + R48', '6.25');
      Run.Expect('R48 > Ext1', 'True');
    end);
end;

procedure TEvalComparisonTests.ReferenceToNoObject_ShowsWhatItHolds;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'EVAL_BODY', '', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('TWidget(4660)', '$1234 (TWidget)');
      // An address with something other than an object there.
      var Held := Run.Session.EvaluateForFrame('Cardinal(@IntStore)', 0);
      var NoObject := Run.Session.EvaluateForFrame('TWidget(@IntStore)', 0);
      Run.Check(NoObject.Value.StartsWith(Format('$%x (', [NoObject.RawValue])), 'TWidget(@IntStore) reads ' + NoObject.Value);
      Run.Check(Cardinal(NoObject.RawValue) = Cardinal(Held.RawValue), 'TWidget(@IntStore) holds ' + NoObject.Value);
      Run.Check(NoObject.Handle = 0, 'TWidget(@IntStore) has fields');
      // Control: the object itself.
      Run.Check(Run.Session.EvaluateForFrame('TWidget(W)', 0).Handle <> 0, 'TWidget(W) has no fields');
    end);
end;

procedure TEvalComparisonTests.VariantArrays_ReadOnBothBitnesses;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'VARIANT_BODY', '', [bFull],
    procedure(Run: TScopeRun)
    begin
      Run.Check(Run.Value('Arr1D[1]').Contains('20'), 'Arr1D[1] reads ' + Run.Value('Arr1D[1]'));
      Run.Check(Run.Value('Mat[2, 3]').Contains('7'), 'Mat[2, 3] reads ' + Run.Value('Mat[2, 3]'));
      Run.Check(Run.Value('Arr1D').StartsWith('VarArray['), 'Arr1D reads ' + Run.Value('Arr1D'));
      Run.ExpectRefusal('Arr1D[1000]', 'out of bounds');
    end);
end;

procedure TEvalComparisonTests.WideSet_HasEveryElement;
begin
  AtMarker(PARAM_NAME, PARAM_SOURCE, 'PARAM_CONST_SHAPES', '-shapes', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('Wide', '[w3, w39]');
      Run.Expect('w39 in Wide', 'True');
      Run.Expect('w3 in Wide', 'True');
      Run.Expect('w4 in Wide', 'False');
      Run.Expect('w38 in Wide', 'False');
    end);
end;

procedure TEvalComparisonTests.VarParameters_WithTd32Alone;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'COMPUTE_BODY', '', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('AResult', '0');
      Run.Expect('Factor', '84');
      Run.Check(WithoutEcho(Run.Local('AResult').Value) = '0', 'the row of AResult reads ' + Run.Local('AResult').Value);
    end);
  AtMarker(PARAM_NAME, PARAM_SOURCE, 'VAR_LARGER#1', '-var', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Check(Run.Value('XVariant').Contains('1234'), 'XVariant reads ' + Run.Value('XVariant'));
      Run.Expect('XText', '''caller''');
      // The last whose passing the cut name still says.
      Run.Expect('XIntf <> nil', 'True');
      Run.Expect('@XIntf = @GIntf', 'True');
    end);
end;

procedure TEvalComparisonTests.LiteralArguments_TakeTheDeclaredType;
begin
  AtMarker(TARGET_NAME, TARGET_SOURCE, 'EVAL_BODY', '', [bFull, bTd32Only],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('W.SumArgs(1, W.ArgD, 2, W.ArgS, W.ArgE, W.ArgI64, W.ArgCur)', '127');
      Run.Expect('W.SumArgs(1, 0.5, 3, 0.25, 0.125, 4, 2.0)', '129');
    end);
end;

procedure TEvalComparisonTests.HashOfALongName_IsNoParameter;
const
  LONGEST_NAME = 253;
begin
  var Name := '@Parametersample@Var_Larger$qqrr20System@UnicodeStringr27System@%AnsiStringT$us$i0$%rpi' +
    'r19Parametersample@TR8r27System@%StaticArray$ii$i5$%r23System@%DynamicArray$i%rp25Parametersample@TReceiver' +
    'r44System@%DelphiInterface$17System@IDdN8wg6zdml7/z+wY7kZeA';
  Assert.AreEqual(LONGEST_NAME, Name.Length, 'the name');
  var Stated := MangledParametersX86(Name);
  // The eighth, an interface, is cut inside its type; the ninth is in the hash.
  Assert.AreEqual<Integer>(8, Length(Stated));
  for var Passing in Stated do
    Assert.AreEqual(Ord(mpByReference), Ord(Passing));
end;

initialization
  TDUnitX.RegisterTestFixture(TEvalComparisonTests);

end.
