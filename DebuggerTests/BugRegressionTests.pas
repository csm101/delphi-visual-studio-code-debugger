unit BugRegressionTests;
// Regression tests for the bugs found in the 2026-06 code review.
// Each test reproduces one bug through the public DAP surface (or, for
// TDebugInfoSet, through the unit API). They are written test-first: every
// test fails on the pre-fix adapter and passes after the fix.

interface

uses
  DUnitX.TestFramework,
  DapClient;

type
  [TestFixture]
  TBugRegressionTests = class
  private
    FClient: TDapClient;
    FBpSourceFile: string;

    class function RepoRoot: string; static;
    class function AdapterExe: string; static;
    class function TargetDir: string; static;
    class function TargetExe: string; static;
    class function TargetMap: string; static;
    class function TargetRsm: string; static;
    class function TargetSrc: string; static;

    function  Bp(const Marker: string): Integer;
    // Full session up to the first stop at the given BP marker.
    procedure OpenSessionAt(const BpMarker: string; out FrameId, LocalsRef: Integer;
      const Args: TArray<string> = nil);
    function  EvalResult(const Expr: string; FrameId: Integer): string;
  public
    [TearDown]
    procedure TearDown;

    // Bug 1: RunRemoteCallEx (property-getter path) lacked the abort-on-raise
    // and EXIT_PROCESS handling of RunMethodCall. A published property whose
    // getter raises hung the adapter forever.
    [Test]
    procedure Test_Bug1_RaisingPropertyGetter_DoesNotHangAdapter;

    // Bug 2: RunMethodCall wrote stacked arguments (5th and later) at
    // [RSP+32+...], inside the callee's register home area, instead of
    // [RSP+40+...]. Sum5's D/E arrived clobbered/garbage.
    [Test]
    procedure Test_Bug2_MethodCall_StackArgs_FifthAndSixth;

    // Bug 3: the stopAtEntry breakpoint record left Rva uninitialized;
    // ApplyAllBreakpoints then recomputed VA from the garbage Rva and the
    // entry stop was lost (INT3 planted at a random address).
    [Test]
    procedure Test_Bug3_StopAtEntry_StopsAtEntry;

    // Bug 4: setVariable with a NUMERIC value on an enum-typed field fell
    // into the unknown-type fallback and wrote 8 bytes, clobbering the
    // neighbouring fields.
    [Test]
    procedure Test_Bug4_SetVariable_EnumNumeric_DoesNotClobberNeighbours;

    // Bug 5: launch responded success immediately and reported errors as a
    // SECOND response for the same request (or not at all when CreateProcess
    // raised), leaving VS Code with a zombie session.
    [Test]
    procedure Test_Bug5_Launch_MissingProgram_FailureResponse;
    [Test]
    procedure Test_Bug5_Launch_NonexistentExe_FailureResponse;

    // Bug 6: an exception inside a request handler was logged but the request
    // was never answered (setBreakpoints without `arguments` AVs in the
    // handler). The client must receive a failure response.
    [Test]
    procedure Test_Bug6_MalformedSetBreakpoints_GetsErrorResponse;

    // Bug 7: a watch that invokes a method while the debuggee is stopped on a
    // first-chance exception consumed the exception event with DBG_CONTINUE,
    // swallowing the raise and corrupting the continue status. After the
    // eval, Continue must still deliver the exception to the program's
    // except handler.
    [Test]
    procedure Test_Bug7_EvalMethodCall_AtExceptionStop_PreservesExceptionFlow;

    // Bug 8: OUTPUT_DEBUG_STRING ANSI events were read and decoded at twice
    // their byte length, producing an embedded #0 plus garbage tail.
    [Test]
    procedure Test_Bug8_OutputDebugStringA_TextArrivesClean;

    // Bug 9: gotoTargets resolved the line through the MAP reader only;
    // with no MAP on disk a TD32-resolvable line returned no targets.
    [Test]
    procedure Test_Bug9_GotoTargets_ResolvesWithoutMapFile;

    // Bug 10: the VarArray expansion's overflow row reported the number of
    // DIMENSIONS instead of the true element count.
    [Test]
    procedure Test_Bug10_VarArrayCapMessage_ShowsTrueTotal;

    // Bug 16: a planted user breakpoint inside the callee of a synthetic
    // (watch-invoked) call was continued with plain DBG_CONTINUE -- RIP at
    // VA+1 with the 0xCC still in place, so the patched-out instruction
    // never executed and the call corrupted. The pump must skip the BP
    // transparently (restore byte, rewind, single-step, re-plant) and the
    // BP must still fire later on the normal execution path.
    [Test]
    procedure Test_Bug16_UserBpInsideSyntheticCallee_SkippedAndRearmed;

    // Bug 17: setVariable with a NUMERIC bitmask on a SET-typed field fell
    // into the 8-byte unknown-type fallback (same family as Bug 4, which
    // only covered enums), clobbering the fields after the 1-byte set slot.
    [Test]
    procedure Test_Bug17_SetVariable_SetNumeric_DoesNotClobberNeighbours;

    // Bug 18: Set Next Statement (DAP goto). First coverage for the feature;
    // also pins that the jump actually moves execution (the skipped
    // assignment must not run) and that the post-goto frame state is fresh
    // (a local read right after the jump resolves against the new location).
    [Test]
    procedure Test_Bug18_Goto_MovesExecution_AndRefreshesFrame;

    // Bug 19: an empty dynamic-array local (nil) rendered as `0 (0x0)` /
    // nil instead of the Pascal empty-array literal `[]`. A populated one
    // should read back as an array, not a bare pointer.
    [Test]
    procedure Test_Bug19_EmptyDynArray_DisplaysAsBrackets;

    // An unknown DAP command used to be answered with an EMPTY SUCCESS
    // response, to avoid leaving the client waiting. The constraint is right
    // and the answer was not: a client that acts on that success sees a silent
    // no-op -- the user presses something and nothing happens, with no error
    // anywhere. An error response unblocks the client just as well and is true.
    [Test]
    procedure UnknownCommand_IsRefused_NotSilentlySucceeded;
    // ...with one deliberate exception: `cancel` really is a harmless no-op.
    [Test]
    procedure CancelCommand_IsToleratedAsANoOp;

    // A console debuggee gets standard handles of its own, not the adapter's
    // (StdioConsoleSample.dpr). RED before: Windows handed it the adapter's
    // stdin / stdout, which ARE the DAP channel, so its writes landed between DAP
    // messages and its stdin read waited on the client's bytes. Now its stdout
    // and stderr arrive as `output` events and its stdin reads as empty.
    [Test]
    procedure ConsoleDebuggee_StdioArrivesAsOutputEvents_ProtocolStaysClean;
  end;

  // Bug 11: TDebugInfoSet.SortedRvas concatenated each provider's sorted
  // array; with two providers (TD32 + MAP, always both loaded) the result was
  // not globally sorted, breaking the binary search in PlantInFuncStepBps.
  [TestFixture]
  TDebugInfoSetTests = class
  public
    [Test]
    procedure Test_Bug11_SortedRvas_GloballySortedAcrossProviders;
  end;

  // WinDebuggerBase.pas switches overflow checking off round the few
  // statements whose arithmetic wraps on purpose. Written as `{$Q-}` ...
  // `{$Q+}`, each pair switched it ON for the rest of the unit in a build that
  // compiles with it OFF (then the test runner and the MCP server, still the
  // DevTools): from the first pair down, the unit was a different unit from
  // the one the build asked for. The state is saved and restored instead.
  //
  // The rule is the same for every unit of the engine and of the two front
  // ends, and for range checking as for overflow checking: outside the unit
  // header (where a unit may state the mode it is written for), a switch is
  // only ever changed by a pair that saves the state and puts it back. The
  // runner, the adapter and the MCP server are all built with both checks on
  // (their .cfg files), so that a test runs the engine the way it ships.
  [TestFixture]
  TCompilerSwitchTests = class
  private
    class function RepoRoot: string; static;
    class function CheckSwitches(const Lines: TArray<string>; HasHeader: Boolean; out Pairs: Integer): string; static;
    class function CfgSwitchesOn(const RelativePath: string): string; static;
  public
    [Test]
    procedure WinDebuggerBase_RestoresOverflowCheckingToWhatItWas;
    [Test]
    procedure EngineAndFrontEnds_RestoreOverflowAndRangeCheckingToWhatTheyWere;
    [Test]
    procedure SwitchCheck_RefusesABarePairAndAnUnmatchedOne;
    [Test]
    procedure SwitchCheck_AcceptsAHeaderPinAndASavedPair;
    [Test]
    procedure RunnerAdapterAndMcpServer_AreBuiltWithRangeAndOverflowChecking;
  end;

implementation

uses
  System.SysUtils, System.Classes, System.JSON,
  System.IOUtils, System.RegularExpressions, System.Generics.Collections, System.Generics.Defaults,
  DebugInfoTypes, DebugInfoSet;

{ Path helpers (mirror TDebuggerTests; RunTests.exe sits in
  <repo>\DebuggerTests\Win64\Debug\) }

class function TBugRegressionTests.RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

class function TBugRegressionTests.AdapterExe: string;
begin
  Result := RepoRoot + 'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe';
end;

class function TBugRegressionTests.TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

class function TBugRegressionTests.TargetExe: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.exe';
end;

class function TBugRegressionTests.TargetMap: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.map';
end;

class function TBugRegressionTests.TargetRsm: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.rsm';
end;

class function TBugRegressionTests.TargetSrc: string;
begin
  Result := TargetDir + 'TestTarget.dpr';
end;

function TBugRegressionTests.Bp(const Marker: string): Integer;
begin
  // The 3 MAIN_* markers live in TestTarget.dpr's program main block; every
  // other subject marker was relocated into the shared TestTargetCore unit.
  Result := FindBpLine(TargetSrc, Marker);
  FBpSourceFile := TargetSrc;
  if Result > 0 then Exit;
  var CoreSrc := TargetDir + 'TestTargetCore.pas';
  Result := FindBpLine(CoreSrc, Marker);
  if Result > 0 then begin
    FBpSourceFile := CoreSrc;
    Exit;
  end;
  Assert.IsTrue(Result > 0, 'BP marker not found: ' + Marker);
end;

procedure TBugRegressionTests.TearDown;
begin
  if Assigned(FClient) then begin
    try
      FClient.Disconnect;
    except
    end;
    FClient.Stop;
    FreeAndNil(FClient);
  end;
end;

procedure TBugRegressionTests.OpenSessionAt(const BpMarker: string;
  out FrameId, LocalsRef: Integer; const Args: TArray<string>);
var
  Stopped: TJSONObject;
begin
  var BpLine := Bp(BpMarker);
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized, 'adapter did not send initialized event');
  FClient.SetBreakpoints(FBpSourceFile, [BpLine]).Free;
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, False, Args).Free;
  FClient.ConfigDone.Free;
  Stopped := FClient.WaitForStopped;
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''),
      'stopped reason is not breakpoint');
  finally
    Stopped.Free;
  end;
  FrameId   := FClient.GetFrameId;
  LocalsRef := FClient.GetLocalsRef(FrameId);
  Assert.IsTrue(LocalsRef > 0, 'no Locals scope found');
end;

function TBugRegressionTests.EvalResult(const Expr: string; FrameId: Integer): string;
var
  Resp: TJSONObject;
begin
  Resp := FClient.Evaluate(Expr, FrameId);
  try
    Result := Resp.GetValue<string>('result', '');
  finally
    Resp.Free;
  end;
end;

// Strip display suffix like "  (0x2A)" from debugger-formatted values.
function DisplayValue(const S: string): string;
begin
  var P := Pos('  (', S);
  if P <= 0 then
    P := Pos(' (', S);
  if P > 0 then
    Result := Copy(S, 1, P - 1)
  else
    Result := S;
end;

{ TBugRegressionTests }

procedure TBugRegressionTests.Test_Bug1_RaisingPropertyGetter_DoesNotHangAdapter;
var
  FrameId, LocalsRef: Integer;
begin
  OpenSessionAt('MAIN_GCOUNTER', FrameId, LocalsRef);
  // AsAvBoom is a published Integer property whose getter access-violates.
  // The TPropInfo getter path used to pass the AV through with DBG_CONTINUE:
  // the faulting instruction re-executed forever (event livelock) and the
  // evaluate never answered. The synthetic call must ABORT on the AV.
  var Seq := FClient.SendRequest('evaluate',
    Format('{"expression":"TheWidget.AsAvBoom","frameId":%d,"context":"watch"}',
      [FrameId]));
  var Resp := FClient.WaitRawResponse(Seq, 20000); // raises EDapError on timeout
  Resp.Free;
  // A Delphi-raise getter must come back too (covers the raise-abort branch).
  Seq := FClient.SendRequest('evaluate',
    Format('{"expression":"TheWidget.AsBoom","frameId":%d,"context":"watch"}',
      [FrameId]));
  Resp := FClient.WaitRawResponse(Seq, 20000);
  Resp.Free;
  // The adapter (and the stopped session) must still be usable afterwards.
  Assert.AreEqual('2', DisplayValue(EvalResult('1 + 1', FrameId)),
    'session must survive a faulting property getter');
end;

procedure TBugRegressionTests.Test_Bug2_MethodCall_StackArgs_FifthAndSixth;
var
  FrameId, LocalsRef: Integer;
begin
  OpenSessionAt('EVAL_BODY', FrameId, LocalsRef);
  // Self + 5 integer args = 6 slots: D and E travel on the stack. Positional
  // weights expose any stacked-argument misplacement.
  var Display := EvalResult('W.Sum5(1, 2, 3, 4, 5)', FrameId);
  Assert.AreEqual('12345', DisplayValue(Display),
    'Sum5(1,2,3,4,5) must be 12345; stacked args D/E corrupted, got: ' + Display);
end;

procedure TBugRegressionTests.Test_Bug3_StopAtEntry_StopsAtEntry;
var
  Stopped: TJSONObject;
begin
  var BpLine := Bp('MAIN_FIRST_LINE');
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  FClient.SetBreakpoints(FBpSourceFile, [BpLine]).Free;
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, {StopAtEntry=}True, nil).Free;
  FClient.ConfigDone.Free;

  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('entry', Stopped.GetValue<string>('reason', ''),
      'first stop must be the entry stop');
  finally
    Stopped.Free;
  end;

  // After the entry stop, normal execution resumes and the first-line BP fires.
  FClient.Continue_.Free;
  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''),
      'continue after entry stop must reach the first-line breakpoint');
  finally
    Stopped.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug4_SetVariable_EnumNumeric_DoesNotClobberNeighbours;
var
  FrameId, LocalsRef: Integer;
  EP: TJSONObject;
begin
  OpenSessionAt('ENUM_PACK_BODY', FrameId, LocalsRef);
  EP := FClient.FindVar(LocalsRef, 'EP');
  Assert.IsNotNull(EP, 'EP local not found');
  var EpRef: Integer;
  try
    EpRef := EP.GetValue<Integer>('variablesReference', 0);
  finally
    EP.Free;
  end;
  Assert.IsTrue(EpRef > 0, 'EP must be expandable');

  // Numeric assignment to the 1-byte enum field FGap (2 = wmPaused).
  FClient.SetVariable(EpRef, 'FGap', '2').Free;

  Assert.AreEqual('wmPaused', DisplayValue(FClient.VarValue(EpRef, 'FGap')),
    'FGap must read back wmPaused after numeric write');
  Assert.AreEqual('77', DisplayValue(FClient.VarValue(EpRef, 'FMark')),
    'FMark (adjacent byte) clobbered by the enum write');
  Assert.AreEqual('999', DisplayValue(FClient.VarValue(EpRef, 'FAfter')),
    'FAfter (next field) clobbered by the enum write');
end;

procedure TBugRegressionTests.Test_Bug5_Launch_MissingProgram_FailureResponse;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  var Seq := FClient.SendRequest('launch', '{"program":""}');
  var Resp := FClient.WaitRawResponse(Seq, 8000);
  try
    Assert.IsFalse(Resp.GetValue<Boolean>('success', True),
      'launch without program must FAIL (the first and only response)');
  finally
    Resp.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug5_Launch_NonexistentExe_FailureResponse;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  var Seq := FClient.SendRequest('launch',
    '{"program":"C:\\nonexistent_zzz_12345\\no_such_target.exe"}');
  var Resp := FClient.WaitRawResponse(Seq, 8000);
  try
    Assert.IsFalse(Resp.GetValue<Boolean>('success', True),
      'launch of a nonexistent exe must FAIL cleanly');
  finally
    Resp.Free;
  end;
  // The adapter must survive the failed launch.
  var Th := FClient.Threads;
  try
    Assert.IsNotNull(Th.GetValue('threads'), 'adapter died after failed launch');
  finally
    Th.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug6_MalformedSetBreakpoints_GetsErrorResponse;
const
  RawSeq = 990077;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  // No `arguments` member at all: the handler used to AV and the request was
  // never answered.
  FClient.SendRawJson(
    '{"seq":' + IntToStr(RawSeq) + ',"type":"request","command":"setBreakpoints"}');
  var Resp := FClient.WaitRawResponse(RawSeq, 5000); // raises EDapError on timeout
  try
    Assert.IsFalse(Resp.GetValue<Boolean>('success', True),
      'malformed setBreakpoints must produce a FAILURE response');
  finally
    Resp.Free;
  end;
  var Th := FClient.Threads;
  try
    Assert.IsNotNull(Th.GetValue('threads'), 'adapter died on malformed request');
  finally
    Th.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug7_EvalMethodCall_AtExceptionStop_PreservesExceptionFlow;
var
  Stopped: TJSONObject;
begin
  var HandlerLine := Bp('EXC_HANDLER');
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  FClient.SetBreakpoints(FBpSourceFile, [HandlerLine]).Free;
  FClient.SetExceptionBreakpoints(['delphi', 'unhandled']).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, False,
    ['--run-exception-handler']).Free;
  FClient.ConfigDone.Free;

  Stopped := FClient.WaitForStopped(30000);
  try
    Assert.AreEqual('exception', Stopped.GetValue<string>('reason', ''),
      'expected the first-chance exception stop');
  finally
    Stopped.Free;
  end;

  // Function call evaluated WHILE stopped on the exception. Whether it runs
  // or is refused, it must return a response and must NOT swallow the
  // pending exception.
  var FrameId := FClient.GetFrameId;
  var R := FClient.Evaluate('FreeAdd(40, 2)', FrameId);
  Assert.IsNotNull(R, 'evaluate at exception stop must answer');
  R.Free;

  // Continue: the exception must reach the program's except handler, where
  // our breakpoint fires.
  FClient.Continue_.Free;
  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''),
      'after eval-at-exception-stop, continue must land in the except handler');
  finally
    Stopped.Free;
  end;
  var Msg := EvalResult('E.Message', FClient.GetFrameId);
  Assert.IsTrue(Msg.Contains('exc-test-probe'),
    'handler must see the original exception, got: ' + Msg);
end;

procedure TBugRegressionTests.Test_Bug8_OutputDebugStringA_TextArrivesClean;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, False,
    ['--run-ods']).Free;
  FClient.ConfigDone.Free;

  var S := FClient.WaitForOutputContaining('ods-ansi', 15000);
  Assert.AreEqual('ods-ansi-clean', S,
    'ANSI OutputDebugString text must arrive verbatim, got: ' + S.Replace(#0, '<NUL>'));
  Assert.IsTrue(FClient.WaitForTerminated(30000), 'target did not terminate');
end;

procedure TBugRegressionTests.Test_Bug9_GotoTargets_ResolvesWithoutMapFile;
var
  Stopped: TJSONObject;
begin
  var BpLine := Bp('MAIN_GCOUNTER');
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  FClient.SetBreakpoints(FBpSourceFile, [BpLine]).Free;
  FClient.SetExceptionBreakpoints([]).Free;
  // Deliberately missing MAP: line resolution must work via TD32 alone.
  FClient.Launch(TargetExe, TargetDir + 'Win64\Debug\no_such_file.map',
    TargetRsm, TargetDir, False, nil).Free;
  FClient.ConfigDone.Free;

  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''),
      'breakpoint must resolve via TD32 without a MAP');
  finally
    Stopped.Free;
  end;

  var Resp := FClient.GotoTargets(TargetSrc, Bp('MAIN_AFTER_NESTED'));
  try
    var Targets := Resp.GetValue('targets') as TJSONArray;
    Assert.IsNotNull(Targets, 'gotoTargets returned no body');
    Assert.IsTrue(Targets.Count > 0,
      'gotoTargets must resolve a TD32-known line even with no MAP file');
  finally
    Resp.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug10_VarArrayCapMessage_ShowsTrueTotal;
var
  FrameId, LocalsRef: Integer;
  BigVar: TJSONObject;
begin
  OpenSessionAt('BIG_VARARRAY_BODY', FrameId, LocalsRef);
  BigVar := FClient.FindVar(LocalsRef, 'Big');
  Assert.IsNotNull(BigVar, 'Big local not found');
  var Ref: Integer;
  try
    Ref := BigVar.GetValue<Integer>('variablesReference', 0);
  finally
    BigVar.Free;
  end;
  Assert.IsTrue(Ref > 0, 'Big (1500-element VarArray) must be expandable');

  var Resp := FClient.Variables(Ref);
  try
    var Arr := Resp.GetValue('variables') as TJSONArray;
    Assert.IsNotNull(Arr, 'no variables in VarArray expansion');
    var CapRow := '';
    for var I := 0 to Arr.Count - 1 do begin
      var V := Arr[I] as TJSONObject;
      if V.GetValue<string>('name', '') = '...' then
        CapRow := V.GetValue<string>('value', '');
    end;
    Assert.IsTrue(CapRow <> '', 'expected a "..." overflow row');
    Assert.IsTrue(CapRow.Contains('1500'),
      'overflow row must report the true element count (1500), got: ' + CapRow);
  finally
    Resp.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug17_SetVariable_SetNumeric_DoesNotClobberNeighbours;
var
  FrameId, LocalsRef: Integer;
  EP: TJSONObject;
begin
  OpenSessionAt('ENUM_PACK_BODY', FrameId, LocalsRef);
  EP := FClient.FindVar(LocalsRef, 'EP');
  Assert.IsNotNull(EP, 'EP local not found');
  var EpRef: Integer;
  try
    EpRef := EP.GetValue<Integer>('variablesReference', 0);
  finally
    EP.Free;
  end;
  Assert.IsTrue(EpRef > 0, 'EP must be expandable');

  // Numeric bitmask on the 1-byte set field FModes:
  // 6 = bit1 or bit2 = [wmRunning, wmPaused].
  FClient.SetVariable(EpRef, 'FModes', '6').Free;

  var Modes := FClient.VarValue(EpRef, 'FModes');
  Assert.IsTrue(Modes.Contains('wmRunning') and Modes.Contains('wmPaused'),
    'FModes must read back [wmRunning, wmPaused], got: ' + Modes);
  Assert.AreEqual('88', DisplayValue(FClient.VarValue(EpRef, 'FMark2')),
    'FMark2 (adjacent byte) clobbered by the set write');
  Assert.AreEqual('777', DisplayValue(FClient.VarValue(EpRef, 'FAfter2')),
    'FAfter2 (next field) clobbered by the set write');
end;

procedure TBugRegressionTests.Test_Bug16_UserBpInsideSyntheticCallee_SkippedAndRearmed;
var
  Stopped: TJSONObject;
begin
  if GetEnvironmentVariable('NO_RSM') = '1' then
    Assert.Pass('SKIP[no-rsm]: anchored on the .dpr program-main-block (TheStuff via MAIN_GCOUNTER); program-main-block locals are RSM-format-only and absent from TD32');
  // Two BPs in DIFFERENT files now: the stop anchor (MAIN_GCOUNTER, in the
  // program main block of TestTarget.dpr) and a line INSIDE TStuff.PubBump --
  // the method the watch below invokes -- which lives in the relocated
  // TestTargetCore unit. Each BP is set against its own source file.
  var AnchorLine := Bp('MAIN_GCOUNTER');
  var AnchorSrc  := FBpSourceFile;
  var CalleeLine := Bp('STUFF_PUBBUMP');
  var CalleeSrc  := FBpSourceFile;

  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized, 'adapter did not send initialized event');
  FClient.SetBreakpoints(AnchorSrc, [AnchorLine]).Free;
  FClient.SetBreakpoints(CalleeSrc, [CalleeLine]).Free;
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, False, nil).Free;
  FClient.ConfigDone.Free;

  Stopped := FClient.WaitForStopped;
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''));
  finally
    Stopped.Free;
  end;
  var FrameId := FClient.GetFrameId;

  // PubBump is pure (Result := FCount + 1, FCount = 7). The planted BP on
  // its body line must be skipped: correct value, no nested stop, twice in
  // a row (proves the INT3 is re-planted after each skip).
  Assert.AreEqual('8', DisplayValue(EvalResult('TheStuff.PubBump()', FrameId)),
    'watch through a BP-carrying callee must return the real value');
  Assert.AreEqual('8', DisplayValue(EvalResult('TheStuff.PubBump()', FrameId)),
    'second invocation must work too (INT3 re-planted after the skip)');

  // The breakpoint must still fire on the NORMAL execution path: main calls
  // TheStuff.PubBump after the anchor line.
  FClient.Continue_.Free;
  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''),
      'user BP inside the callee must still fire on normal execution');
    Assert.AreEqual(CalleeLine, Stopped.GetValue<Integer>('line', 0),
      'stop must be on the PubBump body line');
  finally
    Stopped.Free;
  end;
end;

procedure TBugRegressionTests.Test_Bug18_Goto_MovesExecution_AndRefreshesFrame;
var
  Stopped: TJSONObject;
begin
  var StartLine := Bp('GOTO_START');
  var LandLine  := Bp('GOTO_LAND');

  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized, 'adapter did not send initialized event');
  FClient.SetBreakpoints(FBpSourceFile, [StartLine]).Free;
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(TargetExe, TargetMap, TargetRsm, TargetDir, False, ['--run-goto']).Free;
  FClient.ConfigDone.Free;

  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('breakpoint', Stopped.GetValue<string>('reason', ''));
  finally
    Stopped.Free;
  end;

  // Populate the frame cache (the stale-cache path the fix guards).
  FClient.GetFrameId;

  // Resolve and jump to GOTO_LAND, skipping the `A := 2` assignment.
  var Targets := FClient.GotoTargets(FBpSourceFile, LandLine);
  var TargetId: Int64;
  try
    var Arr := Targets.GetValue('targets') as TJSONArray;
    Assert.IsNotNull(Arr, 'gotoTargets returned no targets');
    Assert.IsTrue(Arr.Count > 0, 'gotoTargets must resolve GOTO_LAND');
    TargetId := (Arr[0] as TJSONObject).GetValue<Int64>('id', 0);
  finally
    Targets.Free;
  end;
  Assert.IsTrue(TargetId <> 0, 'goto target id is zero');

  FClient.Goto_(1, TargetId).Free;

  // The goto produces its own stopped event at the landing line.
  Stopped := FClient.WaitForStopped(15000);
  try
    Assert.AreEqual('goto', Stopped.GetValue<string>('reason', ''),
      'goto must emit a stopped event with reason goto');
  finally
    Stopped.Free;
  end;

  // Fresh frame state: a local read right after the jump must resolve against
  // the new top frame. A reads back 1 -- the skipped `A := 2` never ran.
  var FrameId := FClient.GetFrameId;
  Assert.AreEqual('1', DisplayValue(EvalResult('A', FrameId)),
    'execution must have jumped over A := 2 (A stays 1)');
end;

procedure TBugRegressionTests.Test_Bug19_EmptyDynArray_DisplaysAsBrackets;
var
  FrameId, LocalsRef: Integer;
begin
  OpenSessionAt('DYNARR_DISPLAY_BODY', FrameId, LocalsRef);

  // Empty (nil) dynamic array must show the Pascal empty-array literal.
  var EmptyVal := FClient.VarValue(LocalsRef, 'EmptyDyn');
  Assert.AreEqual('[]', EmptyVal,
    'empty dynamic array must display as [], got: ' + EmptyVal);

  // A populated dynamic array must NOT render as a bare pointer/integer.
  var FullVal := FClient.VarValue(LocalsRef, 'FullDyn');
  Assert.IsFalse(FullVal.StartsWith('0x') or (FullVal = '0  (0x0)'),
    'populated dynamic array must not render as a bare pointer, got: ' + FullVal);
  Assert.IsTrue(FullVal.Contains('['),
    'populated dynamic array should render with array notation, got: ' + FullVal);
end;

{ TDebugInfoSetTests }

type
  TFakeLineProvider = class(TInterfacedObject, ISourceLineProvider)
  private
    FRvas: TArray<UInt64>;
  public
    constructor Create(const Rvas: TArray<UInt64>);
    function RvaToSourceLine(Rva: UInt64; out Loc: TSourceLocation): Boolean;
    function SourceLineToRva(const FileName: string; Line: Integer;
      out Rva: UInt64): Boolean;
    function SortedRvas: TArray<UInt64>;
  end;

constructor TFakeLineProvider.Create(const Rvas: TArray<UInt64>);
begin
  inherited Create;
  FRvas := Rvas;
end;

function TFakeLineProvider.RvaToSourceLine(Rva: UInt64;
  out Loc: TSourceLocation): Boolean;
begin
  Result := False;
end;

function TFakeLineProvider.SourceLineToRva(const FileName: string;
  Line: Integer; out Rva: UInt64): Boolean;
begin
  Rva    := 0;
  Result := False;
end;

function TFakeLineProvider.SortedRvas: TArray<UInt64>;
begin
  Result := FRvas;
end;

procedure TDebugInfoSetTests.Test_Bug11_SortedRvas_GloballySortedAcrossProviders;
var
  InfoSet: TDebugInfoSet;
begin
  InfoSet := TDebugInfoSet.Create;
  try
    // Two providers with interleaved (each individually sorted) RVA ranges --
    // the TD32 + MAP shape every real session has.
    InfoSet.AddProvider(TFakeLineProvider.Create([100, 200, 300]));
    InfoSet.AddProvider(TFakeLineProvider.Create([150, 250]));
    var Rvas := InfoSet.SortedRvas;
    Assert.AreEqual<Integer>(5, Length(Rvas), 'all RVAs must be present');
    for var I := 1 to High(Rvas) do
      Assert.IsTrue(Rvas[I - 1] <= Rvas[I],
        Format('SortedRvas not sorted at index %d: %d > %d',
          [I, Rvas[I - 1], Rvas[I]]));
  finally
    InfoSet.Free;
  end;
end;

{ ------------------------------------------------- protocol robustness ---- }

procedure TBugRegressionTests.UnknownCommand_IsRefused_NotSilentlySucceeded;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  // `setExpression` is real DAP, and one of the optional requests this adapter
  // does not implement. It is also exactly the shape that used to be dangerous:
  // an empty success would have told the client the assignment was made.
  var Seq  := FClient.SendRequest('setExpression',
    '{"expression":"X","value":"1"}');
  var Resp := FClient.WaitRawResponse(Seq, 8000);
  try
    Assert.IsFalse(Resp.GetValue<Boolean>('success', True),
      'an unimplemented command must be REFUSED, not answered with an empty ' +
      'success a client would act on: ' + Resp.ToJSON);
    // The reason travels in `body.error.format`, where SendErrorResponse puts
    // every refusal. It has to NAME the command: "something failed" is only
    // marginally better than the empty success it replaced.
    Assert.IsTrue(Resp.ToJSON.Contains('setExpression'),
      'the refusal must name the command: ' + Resp.ToJSON);
    Assert.IsTrue(Resp.ToJSON.Contains('not implemented'),
      'the refusal must say what went wrong: ' + Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

procedure TBugRegressionTests.CancelCommand_IsToleratedAsANoOp;
begin
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  // The client is abandoning a request; answering "done" is honest whether or
  // not anything was still running, and refusing would turn a client's cleanup
  // into a visible error.
  var Seq  := FClient.SendRequest('cancel', '{"requestId":1}');
  var Resp := FClient.WaitRawResponse(Seq, 8000);
  try
    Assert.IsTrue(Resp.GetValue<Boolean>('success', False),
      'cancel must be tolerated as a no-op: ' + Resp.ToJSON);
  finally
    Resp.Free;
  end;
end;

procedure TBugRegressionTests.ConsoleDebuggee_StdioArrivesAsOutputEvents_ProtocolStaysClean;
begin
  var Exe := TargetDir + 'Win64\Debug\StdioConsoleSample.exe';
  FClient := TDapClient.Create;
  FClient.Start(AdapterExe);
  FClient.Initialize.Free;
  Assert.IsTrue(FClient.WaitForInitialized);
  // No exception breakpoints: the marker exception is handled, so the run does not stop.
  FClient.SetExceptionBreakpoints([]).Free;
  FClient.Launch(Exe, ChangeFileExt(Exe, '.map'), ChangeFileExt(Exe, '.rsm'), TargetDir, False).Free;
  FClient.ConfigDone.Free;

  // The program's text may arrive split over any number of `output` events.
  var Output := '';
  while not Output.Contains('STDIO_SAMPLE_DONE') do
    Output := Output + FClient.WaitForOutputContaining('', 15000);
  // STDIN_BYTES=0: stdin is the NUL device, not the adapter's own input.
  for var Expected in ['STDIO_SAMPLE_STDERR', 'STDIO_SAMPLE_PARTIAL', 'STDIN_BYTES=0'] do
    Assert.IsTrue(Output.Contains(Expected), Format('"%s" is missing from the program output: %s', [Expected, Output]));
  Assert.IsTrue(FClient.WaitForTerminated(30000), 'target did not terminate');
end;

{ TCompilerSwitchTests }

procedure TCompilerSwitchTests.WinDebuggerBase_RestoresOverflowCheckingToWhatItWas;
// Read from the source: a compiled unit does not say which switches each of
// its statements was compiled with. Every line that switches overflow checking
// must be one of the two forms that save the state and put it back.
const
  SWITCH_OFF = '{$IFOPT Q+}{$DEFINE WDB_RESTORE_Q}{$Q-}{$ENDIF}';
  PUT_BACK   = '{$IFDEF WDB_RESTORE_Q}{$Q+}{$UNDEF WDB_RESTORE_Q}{$ENDIF}';
begin
  var Path := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\DebuggerCore\WinDebuggerBase.pas');
  Assert.IsTrue(FileExists(Path), 'source not found: ' + Path);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    var Problems := '';
    var Open := False;
    var Pairs := 0;
    for var I := 0 to Lines.Count - 1 do begin
      var Text := Lines[I].Trim;
      // A comment that mentions a directive is not one.
      if Text.StartsWith('//') then
        Continue;
      var Switches := Text.Contains('{$Q') or Text.ToUpper.Contains('{$OVERFLOWCHECKS');
      if not Switches then
        Continue;
      if (Text = SWITCH_OFF) and not Open then
        Open := True
      else if (Text = PUT_BACK) and Open then begin
        Open := False;
        Inc(Pairs);
      end else
        Problems := Problems + Format('line %d: "%s"; ', [I + 1, Text]);
    end;
    Assert.AreEqual('', Problems, 'WinDebuggerBase.pas switches overflow checking without saving and restoring ' +
      'the state, or the pairs do not match: ' + Problems);
    Assert.IsFalse(Open, 'the last switch-off in WinDebuggerBase.pas is never put back');
    // Not vacuous: the unit does have such statements.
    Assert.IsTrue(Pairs > 0, 'no overflow-checking pair found in WinDebuggerBase.pas: the test reads nothing');
  finally
    Lines.Free;
  end;
end;

type
  // One save or restore of a checking switch found on a source line.
  TSwitchToken = record
    Position: Integer;
    Text: string;
    Name: string;
    Letter: string;
    IsSave: Boolean;
  end;

class function TCompilerSwitchTests.RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

class function TCompilerSwitchTests.CheckSwitches(const Lines: TArray<string>; HasHeader: Boolean;
  out Pairs: Integer): string;
// Returns what is wrong with the overflow- and range-checking switches of one
// source, '' when nothing is. Accepted outside the header:
//   {$IFOPT Q+}{$DEFINE NAME}{$Q-}{$ENDIF}  ...  {$IFDEF NAME}{$Q+}{$UNDEF NAME}{$ENDIF}
// (R likewise; the long names OVERFLOWCHECKS / RANGECHECKS too), each save put
// back before the same name is saved again and before the source ends. A pair
// inside a pair of the same name is refused for a reason: the inner restore
// would find the outer name defined and switch checking on in the middle of
// the outer region.
const
  SAVE_FORM    = '\{\$IFOPT %0:s\+\}\{\$DEFINE (\w+)\}\{\$(?:%0:s-|%1:s OFF)\}\{\$ENDIF\}';
  RESTORE_FORM = '\{\$IFDEF (\w+)\}\{\$(?:%0:s\+|%1:s ON)\}\{\$UNDEF \1\}\{\$ENDIF\}';
  BARE_SWITCH  = '\{\$(?:[A-Z][+-],)*[QR][+-](?:,[A-Z][+-])*\}|\{\$(?:OVERFLOWCHECKS|RANGECHECKS)\s+(?:ON|OFF)\s*\}';
  LETTERS:    array[0..1] of string = ('Q', 'R');
  LONG_NAMES: array[0..1] of string = ('OVERFLOWCHECKS', 'RANGECHECKS');
begin
  Pairs := 0;
  var Problems := '';
  var OpenNames := TDictionary<string, string>.Create;
  try
    var InHeader := HasHeader;
    for var I := 0 to High(Lines) do begin
      var Code := Lines[I];
      if InHeader then begin
        var Trimmed := Code.Trim.ToLower;
        if (Trimmed = 'interface') or Trimmed.StartsWith('uses') then
          InHeader := False;
        Continue;
      end;
      // What follows `//` is a comment: a directive named there is not one.
      var CommentAt := Code.IndexOf('//');
      if CommentAt >= 0 then
        Code := Code.Substring(0, CommentAt);
      if not Code.Contains('{$') then
        Continue;

      var Tokens: TArray<TSwitchToken> := [];
      for var Switch := Low(LETTERS) to High(LETTERS) do
        for var IsSave in [True, False] do begin
          var Pattern := SAVE_FORM;
          if not IsSave then
            Pattern := RESTORE_FORM;
          for var Match in TRegEx.Matches(Code, Format(Pattern, [LETTERS[Switch], LONG_NAMES[Switch]]), [roIgnoreCase]) do begin
            var Token: TSwitchToken;
            Token.Position := Match.Index;
            Token.Text := Match.Value;
            Token.Name := Match.Groups[1].Value.ToUpper;
            Token.Letter := LETTERS[Switch];
            Token.IsSave := IsSave;
            Tokens := Tokens + [Token];
          end;
        end;
      TArray.Sort<TSwitchToken>(Tokens, TComparer<TSwitchToken>.Construct(
        function(const A, B: TSwitchToken): Integer
        begin
          Result := A.Position - B.Position;
        end));

      for var Token in Tokens do begin
        Code := Code.Replace(Token.Text, '');
        var OpenLetter: string;
        var IsOpen := OpenNames.TryGetValue(Token.Name, OpenLetter);
        if Token.IsSave and IsOpen then
          Problems := Problems + Format('line %d: %s is saved again before it was put back; ', [I + 1, Token.Name])
        else if Token.IsSave then
          OpenNames.Add(Token.Name, Token.Letter)
        else if not IsOpen then
          Problems := Problems + Format('line %d: %s is put back but was never saved; ', [I + 1, Token.Name])
        else if OpenLetter <> Token.Letter then
          Problems := Problems + Format('line %d: %s saved $%s and puts back $%s; ', [I + 1, Token.Name, OpenLetter, Token.Letter])
        else begin
          OpenNames.Remove(Token.Name);
          Inc(Pairs);
        end;
      end;

      if TRegEx.IsMatch(Code, BARE_SWITCH, [roIgnoreCase]) then
        Problems := Problems + Format('line %d: bare switch "%s"; ', [I + 1, Lines[I].Trim]);
    end;
    for var Name in OpenNames.Keys do
      Problems := Problems + Format('%s is saved and never put back; ', [Name]);
  finally
    OpenNames.Free;
  end;
  Result := Problems;
end;

procedure TCompilerSwitchTests.EngineAndFrontEnds_RestoreOverflowAndRangeCheckingToWhatTheyWere;
// Read from the sources, as above, for every unit the two shipped front ends
// are made of.
begin
  var Problems := '';
  var Sources := 0;
  var TotalPairs := 0;
  for var Folder in ['DebuggerCore', 'MCPDebugger', 'VisualStudioCodeDelphiDebugger'] do begin
    var Root := RepoRoot + Folder;
    Assert.IsTrue(TDirectory.Exists(Root), 'folder not found: ' + Root);
    for var Path in TDirectory.GetFiles(Root, '*.*', TSearchOption.soAllDirectories) do begin
      var Ext := ExtractFileExt(Path).ToLower;
      if (Ext <> '.pas') and (Ext <> '.dpr') and (Ext <> '.inc') and (Ext <> '.dpk') then
        Continue;
      Inc(Sources);
      var Pairs: Integer;
      // An include file has no header of its own: it lands wherever it is included.
      var Found := CheckSwitches(TFile.ReadAllLines(Path), Ext <> '.inc', Pairs);
      Inc(TotalPairs, Pairs);
      if Found <> '' then
        Problems := Problems + sLineBreak + Path.Substring(RepoRoot.Length) + ': ' + Found;
    end;
  end;
  Assert.AreEqual('', Problems, 'overflow or range checking is switched without saving and restoring the state ' +
    '(docs/TRAPS.md has the two forms):' + Problems);
  // Not vacuous: the folders hold the sources, and the sources do have pairs.
  Assert.IsTrue(Sources > 50, Format('only %d source(s) read', [Sources]));
  Assert.IsTrue(TotalPairs > 40, Format('only %d pair(s) found: the test reads nothing', [TotalPairs]));
end;

procedure TCompilerSwitchTests.SwitchCheck_RefusesABarePairAndAnUnmatchedOne;
// The negative control of the test above: every shape it exists to refuse.
const
  SAVE_Q    = '  {$IFOPT Q+}{$DEFINE T_RESTORE_Q}{$Q-}{$ENDIF}';
  RESTORE_Q = '  {$IFDEF T_RESTORE_Q}{$Q+}{$UNDEF T_RESTORE_Q}{$ENDIF}';
  RESTORE_R = '  {$IFDEF T_RESTORE_Q}{$R+}{$UNDEF T_RESTORE_Q}{$ENDIF}';
  BARE_SWITCHES: array[0..10] of string = ('{$Q-}', '{$Q+}', '{$R-}', '{$R+}', '{$Q-,R-}', '{$R+,Q+}',
    '{$OVERFLOWCHECKS OFF}', '{$RANGECHECKS ON}', '{$overflowchecks on}', '  {$Q-}{$R-}', 'X := A + B; {$Q+}');
begin
  var Pairs: Integer;
  for var Bare in BARE_SWITCHES do
    Assert.IsTrue(CheckSwitches(['interface', Bare], True, Pairs).Contains('bare switch'),
      'a bare switch must be refused: ' + Bare);
  Assert.IsTrue(CheckSwitches([SAVE_Q, 'X := A + B;'], False, Pairs).Contains('never put back'),
    'a save that is never put back must be refused');
  Assert.IsTrue(CheckSwitches([RESTORE_Q], False, Pairs).Contains('never saved'),
    'a restore without its save must be refused');
  Assert.IsTrue(CheckSwitches([SAVE_Q, SAVE_Q, RESTORE_Q], False, Pairs).Contains('saved again'),
    'a pair inside a pair of the same name must be refused');
  Assert.IsTrue(CheckSwitches([SAVE_Q, RESTORE_R], False, Pairs).Contains('puts back $R'),
    'a pair that saves one switch and restores the other must be refused');
  Assert.IsTrue(CheckSwitches([SAVE_Q + '{$R-}', RESTORE_Q], False, Pairs).Contains('bare switch'),
    'a bare switch beside a saved one must be refused');
  // Without a header nothing is exempt.
  Assert.IsTrue(CheckSwitches(['{$Q+}', 'interface'], False, Pairs).Contains('bare switch'),
    'an include file has no header');
end;

procedure TCompilerSwitchTests.SwitchCheck_AcceptsAHeaderPinAndASavedPair;
begin
  var Pairs: Integer;
  var Problems := CheckSwitches([
    'unit Sample;',
    '{$RANGECHECKS ON}',
    '{$Q-}',
    'interface',
    'implementation',
    '// a comment naming {$Q+} is not a directive',
    '  {$IFOPT Q+}{$DEFINE S_RESTORE_Q}{$Q-}{$ENDIF}{$IFOPT R+}{$DEFINE S_RESTORE_R}{$RANGECHECKS OFF}{$ENDIF}',
    '  X := A + B; // {$R+}',
    '  {$IFDEF S_RESTORE_Q}{$Q+}{$UNDEF S_RESTORE_Q}{$ENDIF}{$IFDEF S_RESTORE_R}{$RANGECHECKS ON}{$UNDEF S_RESTORE_R}{$ENDIF}',
    '  {$R *.res}',
    '  {$REGION ''x''}',
    '  {$IFOPT Q+}{$DEFINE S_RESTORE_Q}{$OVERFLOWCHECKS OFF}{$ENDIF}',
    '  {$IFDEF S_RESTORE_Q}{$OVERFLOWCHECKS ON}{$UNDEF S_RESTORE_Q}{$ENDIF}',
    'end.'], True, Pairs);
  Assert.AreEqual('', Problems);
  Assert.AreEqual(3, Pairs);
end;

class function TCompilerSwitchTests.CfgSwitchesOn(const RelativePath: string): string;
// '' when the .cfg asks for both checks, else what is missing.
begin
  var Path := RepoRoot + RelativePath;
  if not FileExists(Path) then
    Exit(RelativePath + ' not found; ');
  Result := '';
  var Options := TFile.ReadAllLines(Path);
  for var Wanted in ['-$R+', '-$Q+'] do begin
    var Present := False;
    for var Option in Options do
      Present := Present or SameText(Option.Trim, Wanted);
    if not Present then
      Result := Result + Format('%s has no %s; ', [RelativePath, Wanted]);
  end;
end;

procedure TCompilerSwitchTests.RunnerAdapterAndMcpServer_AreBuiltWithRangeAndOverflowChecking;
// The engine runs inside this process for most of the suite. Compiled without
// the checks the adapter has, a computation that wraps passes here and raises
// EIntOverflow / ERangeError in a user's session (RvaToVA for a module mapped
// below the main image did exactly that). The three builds therefore ask for
// the same two switches, and this unit -- which states none of its own -- says
// what the runner was really compiled with.
const
  CFG_FILES: array[0..2] of string = ('DebuggerTests\RunTests.cfg',
    'VisualStudioCodeDelphiDebugger\VisualStudioCodeDelphiDebugger.cfg', 'MCPDebugger\DelphiDebuggerMcp.cfg');
begin
  var Missing := '';
  for var Cfg in CFG_FILES do
    Missing := Missing + CfgSwitchesOn(Cfg);
  Assert.AreEqual('', Missing, 'a build of the engine does not ask for range and overflow checking: ' + Missing);

  var RunnerChecksOverflow := False;
  var RunnerChecksRange := False;
  {$IFOPT Q+} RunnerChecksOverflow := True; {$ENDIF}
  {$IFOPT R+} RunnerChecksRange := True; {$ENDIF}
  Assert.IsTrue(RunnerChecksOverflow, 'RunTests.exe was compiled without overflow checking');
  Assert.IsTrue(RunnerChecksRange, 'RunTests.exe was compiled without range checking');

  // The adapter's project file must agree with its .cfg: the IDE builds from it.
  var Dproj := TFile.ReadAllText(RepoRoot + 'VisualStudioCodeDelphiDebugger\VisualStudioCodeDelphiDebugger.dproj');
  Assert.IsTrue(Dproj.Contains('<DCC_RangeChecking>true</DCC_RangeChecking>'), 'the adapter .dproj does not ask for range checking');
  Assert.IsTrue(Dproj.Contains('<DCC_IntegerOverflowCheck>true</DCC_IntegerOverflowCheck>'),
    'the adapter .dproj does not ask for overflow checking');
end;

initialization
  TDUnitX.RegisterTestFixture(TBugRegressionTests);
  TDUnitX.RegisterTestFixture(TDebugInfoSetTests);
  TDUnitX.RegisterTestFixture(TCompilerSwitchTests);

end.
