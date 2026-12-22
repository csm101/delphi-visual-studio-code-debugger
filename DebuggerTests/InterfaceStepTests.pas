unit InterfaceStepTests;

// A step into a call through an interface (InterfaceStepSample.dpr, both
// bitnesses). The interface's method table holds adjustor stubs, code without a
// line that corrects Self and goes on to the method: the step goes through them
// (DebuggerCore\InterfaceStubs.pas).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TInterfaceStepTests = class
  public
    /// <summary>Every convention, a virtual, a dynamic and an inherited method,
    /// near and far from the start of the object: into the method, then out again
    /// to the call's own line.</summary>
    [Test] procedure StepInto_ThroughAnInterface_EntersTheMethod;
    /// <summary>The class has no line information: the step ends on the next
    /// line, as before.</summary>
    [Test] procedure StepInto_AMethodWithoutSource_EndsOnTheNextLine;
    /// <summary>A routine with the instructions of a stub, called directly: it
    /// is sourceless code like any other, and is not gone through.</summary>
    [Test] procedure StepInto_CodeThatLooksLikeAStub_EndsOnTheNextLine;
    /// <summary>The stubs of dcc64 and dcc32, and what only resembles
    /// them.</summary>
    [Test] procedure Decoder_KnowsTheStubsAndNothingElse;
  end;

implementation

uses
  System.SysUtils, System.Classes, Winapi.Windows,
  DebugTarget, ExceptionRules, DebugSessionTypes, DebugSession, InterfaceStubs;

const
  SAMPLE_NAME     = 'InterfaceStepSample';
  SAMPLE_SOURCE   = 'InterfaceStepSample.dpr';
  STOP_TIMEOUT_MS = 30000;
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');
  METHODS: array[0..10] of string = ('RegAdd', 'StdAdd', 'CAdd', 'PasAdd', 'SafeAdd', 'VirtAdd', 'VirtStdAdd',
    'DynAdd', 'DynStdAdd', 'Inherited_', 'TextOf');

function TargetDir: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\TestTarget\');
end;

function LineOf(const Marker: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{IS:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail('marker not found: ' + Marker);
end;

procedure PumpUntilStoppedOrExited(Session: TDebugSession);
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

function Launched(Is64: Boolean): TDebugSession;
begin
  var Options := Default(TLaunchOptions);
  Options.ExePath             := TargetDir + BITNESS_NAME[Is64] + '\Debug\' + SAMPLE_NAME + '.exe';
  Options.MapPath             := ChangeFileExt(Options.ExePath, '.map');
  Options.RsmPath             := ChangeFileExt(Options.ExePath, '.rsm');
  Options.SourceRoot          := TargetDir;
  Options.StopAtEntry         := True;
  Options.ExceptionFilters    := Default(TExceptionFilters);
  Options.ExceptionFiltersSet := True;
  Assert.IsTrue(FileExists(Options.ExePath), 'fixture missing at ' + Options.ExePath + ' -- run build_and_run.bat');
  Result := TDebugSession.Create;
  Result.Launch(Options);
  PumpUntilStoppedOrExited(Result);
end;

procedure RunTo(Session: TDebugSession; const Marker: string);
begin
  var Spec := Default(TBpLineSpec);
  Spec.Line := LineOf(Marker);
  Session.SetBreakpoints(SAMPLE_SOURCE, [Spec]);
  Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Session.SetBreakpoints(SAMPLE_SOURCE, []);
  Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not reach ' + Marker);
end;

function ImplementationLine(const Which, Method: string): Integer;
begin
  // The one method both classes take from their ancestor.
  if Method = 'Inherited_' then
    Exit(LineOf(Method));
  Result := LineOf(Which + Method);
end;

function LineHere(Session: TDebugSession): Integer;
begin
  if Session.State <> dsStopped then
    Exit(-1);
  var Frames := Session.GetCallStack;
  if System.Length(Frames) = 0 then
    Exit(0);
  if not SameText(ExtractFileName(Frames[0].SourceFile), SAMPLE_SOURCE) then
    Assert.Fail(Format('stopped at %s:%d in %s ($%x)', [Frames[0].SourceFile, Frames[0].SourceLine, Frames[0].FunctionName,
      Frames[0].IP]));
  Result := Frames[0].SourceLine;
end;

procedure EndSession(Session: TDebugSession);
begin
  if not Session.HasExited then
    Session.Terminate;
  Session.Free;
end;

procedure TInterfaceStepTests.StepInto_ThroughAnInterface_EntersTheMethod;
begin
  var Problems := '';
  for var Is64 in [False, True] do begin
    var Session := Launched(Is64);
    try
      for var Which in ['Near', 'Far'] do begin
        // A step that went elsewhere may have left the routine for good.
        if Problems.Contains(BITNESS_NAME[Is64]) then
          Break;
        RunTo(Session, 'USE_FIRST');
        Session.StepOver;
        PumpUntilStoppedOrExited(Session);
        for var Method in METHODS do begin
          var CallLine := LineOf('CALL_' + Method);
          if LineHere(Session) <> CallLine then begin
            Problems := Problems + Format('%s %s %s: not on the call but on line %d'#10,
              [BITNESS_NAME[Is64], Which, Method, LineHere(Session)]);
            Break;
          end;
          var Expected := ImplementationLine(Which, Method);
          Session.StepInto;
          PumpUntilStoppedOrExited(Session);
          if LineHere(Session) <> Expected then
            Problems := Problems + Format('%s %s %s: on line %d, expected %d'#10,
              [BITNESS_NAME[Is64], Which, Method, LineHere(Session), Expected]);
          // Self has been corrected: the parameter and the object read right.
          if (LineHere(Session) = Expected) and
             not Session.EvaluateForFrame('Value', 0).Value.StartsWith('10') then
            Problems := Problems + Format('%s %s %s: Value reads %s'#10,
              [BITNESS_NAME[Is64], Which, Method, Session.EvaluateForFrame('Value', 0).Value]);
          while (Session.State = dsStopped) and (LineHere(Session) <> CallLine + 1) and
                (LineHere(Session) >= 0) do begin
            Session.StepOver;
            PumpUntilStoppedOrExited(Session);
          end;
        end;
      end;
    finally
      EndSession(Session);
    end;
  end;
  Assert.AreEqual('', Problems);
end;

procedure TInterfaceStepTests.StepInto_AMethodWithoutSource_EndsOnTheNextLine;
begin
  var Problems := '';
  for var Is64 in [False, True] do begin
    var Session := Launched(Is64);
    try
      RunTo(Session, 'SOURCELESS');
      RunTo(Session, 'CALL_RegAdd');
      for var Method in METHODS do begin
        var CallLine := LineOf('CALL_' + Method);
        Session.StepInto;
        PumpUntilStoppedOrExited(Session);
        if LineHere(Session) <> CallLine + 1 then begin
          Problems := Problems + Format('%s %s: on line %d, expected %d'#10,
            [BITNESS_NAME[Is64], Method, LineHere(Session), CallLine + 1]);
          Break;
        end;
      end;
    finally
      EndSession(Session);
    end;
  end;
  Assert.AreEqual('', Problems);
end;

procedure TInterfaceStepTests.StepInto_CodeThatLooksLikeAStub_EndsOnTheNextLine;
begin
  for var Is64 in [False, True] do begin
    var Session := Launched(Is64);
    try
      RunTo(Session, 'CALL_LOOKALIKE');
      Session.StepInto;
      PumpUntilStoppedOrExited(Session);
      Assert.AreEqual(LineOf('AFTER_LOOKALIKE'), LineHere(Session), BITNESS_NAME[Is64]);
    finally
      EndSession(Session);
    end;
  end;
end;

procedure TInterfaceStepTests.Decoder_KnowsTheStubsAndNothingElse;
type
  TCase = record
    Is64:   Boolean;
    Code:   string;
    SelfAt: TStubSelf;
    Length: Integer;
  end;
const
  // Real stubs, each followed by a byte that is not part of it.
  CASES: array[0..19] of TCase = (
    (Is64: True;  Code: '4883C1E8E994050000CC';                   SelfAt: ssRcx; Length: 9),
    (Is64: True;  Code: '4881C1C8FCFFFFE9BB070000CC';             SelfAt: ssRcx; Length: 12),
    (Is64: True;  Code: '488D49E8E994050000CC';                   SelfAt: ssRcx; Length: 9),
    (Is64: True;  Code: '4883C1E8488B01FF20CC';                   SelfAt: ssRcx; Length: 9),
    (Is64: True;  Code: '4881C1C8FCFFFF488B01FF6008CC';           SelfAt: ssRcx; Length: 13),
    (Is64: True;  Code: '48895424104C894424184C894C24204883EC284883C1E848894C243066BAFFFFE832B0FDFF488B4C24304883C428' +
                        '488B5424104C8B4424184C8B4C2420FFE0CC';   SelfAt: ssRcx; Length: 63),
    (Is64: False; Code: '83C0F4E9BF030000CC';                     SelfAt: ssEax; Length: 8),
    (Is64: False; Code: '0564FEFFFFE9FD040000CC';                 SelfAt: ssEax; Length: 10),
    (Is64: False; Code: '83442404F4E9D1030000CC';                 SelfAt: ssFirstStackArgument; Length: 10),
    (Is64: False; Code: '8144240464FEFFFFE90C050000CC';           SelfAt: ssFirstStackArgument; Length: 13),
    (Is64: False; Code: '83C0F4508B008B00870424C3CC';             SelfAt: ssEax; Length: 12),
    (Is64: False; Code: '83442404F48B4424048B00FF6004CC';         SelfAt: ssFirstStackArgument; Length: 14),
    (Is64: False; Code: '83C0F450525166BAFFFFE86A6AFEFF595A870424C3CC';     SelfAt: ssEax; Length: 21),
    (Is64: False; Code: '83442404F48B44240466BAFEFFE8526AFEFFFFE0CC';       SelfAt: ssFirstStackArgument; Length: 20),
    // An addition and something else, a jump alone, a stub cut short, and each
    // bitness's stub read as the other's.
    (Is64: True;  Code: '4883C1E84889C8C3CCCCCCCC';               SelfAt: ssNone; Length: 0),
    (Is64: True;  Code: 'E994050000CCCCCCCCCC';                   SelfAt: ssNone; Length: 0),
    (Is64: True;  Code: '4883C1E8E99405';                         SelfAt: ssNone; Length: 0),
    (Is64: True;  Code: '83C0F4E9BF030000CC';                     SelfAt: ssNone; Length: 0),
    (Is64: False; Code: '4883C1E8E994050000CC';                   SelfAt: ssNone; Length: 0),
    (Is64: False; Code: '83C0F48B00C3CCCCCCCC';                   SelfAt: ssNone; Length: 0));
begin
  for var Item in CASES do begin
    var Code: TBytes;
    SetLength(Code, Item.Code.Length div 2);
    HexToBin(PChar(Item.Code), 0, Code, 0, System.Length(Code));
    var Length: Integer;
    Assert.AreEqual(Ord(Item.SelfAt), Ord(DecodeInterfaceStub(Code, Item.Is64, Length)), Item.Code);
    Assert.AreEqual(Item.Length, Length, Item.Code);
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TInterfaceStepTests);

end.
