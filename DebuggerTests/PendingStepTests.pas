unit PendingStepTests;

// A step that lands in a module whose symbols are still being read
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "A step into a module whose symbols are on
// their way"; docs/TEST_CATALOG.md, section BB). The step used to ask the
// registered readers whether the callee has source, got "no" while the
// background prefetcher was still at work, and stepped over it.
//
// Nothing here hopes to hit that moment: TSymbolPrefetcher.HookForTests keeps
// the worker in front of a named module until the test lets it go. The two
// end-to-end cases (this unit's DAP one, McpE2ETests' MCP one) drive the shipped
// executables, which have no such seam: there the module's .rsm is held by the
// file system (SymbolFileHold).
//
// Fixture: DebuggerTests\TestTarget\PendingStepSample.dpr, which loads
// PendingStepLib.dll at run time and calls it at once; that calls
// PendingStepInner.dll. Both bitnesses. Tests collect their failures instead of
// asserting per binary (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.SyncObjs, System.Generics.Collections;

type
  /// <summary>Keeps the symbol prefetcher's worker in front of named modules
  /// (TSymbolPrefetcher.HookForTests), from <c>Create</c> to <c>Release</c> or
  /// <c>Destroy</c>. One at a time. Free it after the session.</summary>
  TPrefetchHold = class
  private
    FLock:   TCriticalSection;
    FHeld:   TDictionary<string, Boolean>;   // module file name -> its parse fails
    function IsHeld(const ModuleName: string; out Fails: Boolean): Boolean;
    procedure BeforeAParse(const ModuleName: string; const Stopping: TFunc<Boolean>);
  public
    /// <param name="ModuleNames">File names, any case.</param>
    /// <param name="Failing">The parse of a released module fails.</param>
    constructor Create(const ModuleNames: array of string; Failing: Boolean = False);
    destructor Destroy; override;
    /// <summary>Lets the module's parse go on.</summary>
    procedure Release(const ModuleName: string);
    /// <summary>True until the module is released.</summary>
    function  Holds(const ModuleName: string): Boolean;
  end;

  [TestFixture]
  TPendingStepTests = class
  private
    FProblems: TList<string>;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    procedure EnterThePendingCallee(Is64: Boolean; const CallMarker, LandingMarker: string; FromBreakpoint: Boolean);
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
    /// <summary>A step into enters the callee once its module's symbols are
    /// there: by a procedure address and by a virtual method, from a breakpoint
    /// on the line (the re-arm path) and without one.</summary>
    [Test] procedure StepInto_AModuleStillBeingRead_EntersTheCalleeOnceItIsRead;
    /// <summary>A call through an interface goes by a stub the compiler gives no
    /// line: the step waits there, and lands where it lands with the symbols
    /// read beforehand.</summary>
    [Test] procedure StepInto_ThroughAnInterface_LandsAsWithTheSymbolsRead;
    /// <summary>The same through an import thunk of a module whose own symbols
    /// came late, into a second one that is still being read.</summary>
    [Test] procedure StepInto_ThroughAnImportThunkIntoASecondPendingModule_EntersIt;
    /// <summary>Negative control: with the wait turned off, the step lands on
    /// the line after the call, as it did in the field.</summary>
    [Test] procedure StepInto_WithTheWaitTurnedOff_StepsOverTheCallee;
    /// <summary>A load that fails releases the step, which behaves as for code
    /// without source.</summary>
    [Test] procedure StepInto_WhenTheLoadFails_LandsAfterTheCall;
    /// <summary>A module without line information does not hold the step, though
    /// the prefetcher has not finished with it.</summary>
    [Test] procedure StepInto_AModuleWithoutSymbols_DoesNotWait;
    /// <summary>A step into the call that loads the module lands on the next
    /// line without waiting: the step goes through the system's code.</summary>
    [Test] procedure StepInto_TheCallThatLoadsTheModule_DoesNotWait;
    /// <summary>With the prefetcher off the module is read when the step lands
    /// in it.</summary>
    [Test] procedure StepInto_WithThePrefetcherOff_EntersTheCallee;
    /// <summary>A pause during the wait stops at once, inside the callee; the
    /// session goes on normally from there.</summary>
    [Test] procedure Pause_DuringTheWait_StopsInTheCalleeAtOnce;
    /// <summary>Terminate during the wait, with the worker still busy.</summary>
    [Test] procedure Terminate_DuringTheWait_EndsTheProgramAtOnce;
    /// <summary>Detach during the wait: the program runs to its normal
    /// end.</summary>
    [Test] procedure Detach_DuringTheWait_TheProgramEndsNormally;
    /// <summary>A continue during the wait is ignored, as during any step; a
    /// breakpoint set in the module meanwhile is planted before the program
    /// runs on, and stops.</summary>
    [Test] procedure Commands_DuringTheWait_AreHandled;
    /// <summary>With other threads running the line of a breakpoint: the step
    /// lands on its own thread, they are let go afterwards, and also by a detach
    /// during the wait.</summary>
    [Test] procedure StepInto_BesideOtherThreads_LandsOnItsThreadAndLetsThemGo;
    /// <summary>A step out, and a step over of a routine's last line, that
    /// return into such a module stop with their line known.</summary>
    [Test] procedure StepOutAndOver_ReturningIntoAPendingModule_LandWithTheirLine;
    /// <summary>A step over and a step into asked for at a stop inside such a
    /// module wait for its lines; before, the step over ran out of the
    /// routine.</summary>
    [Test] procedure Steps_FromAStopInsideAPendingModule_GoToTheNextLine;
    /// <summary>At an exception stop, a step to the handler is refused by name
    /// while a frame on the way (x64) belongs to such a module.</summary>
    [Test] procedure StepAtAnException_WithAPendingModuleOnTheStack_IsRefusedWithItsName;
    /// <summary>The prefetcher by itself: where a request stands, and a queued
    /// one moved to the head.</summary>
    [Test] procedure Prefetcher_ReportsStagesAndMovesAQueuedRequestToTheHead;
    /// <summary>The probe that decides whether a module is worth waiting for
    /// agrees with the reader.</summary>
    [Test] procedure Td32DataPresent_AgreesWithTheReader;
    /// <summary>A load of TD32 ends early when it is told to.</summary>
    [Test] procedure Td32Load_Cancelled_RaisesAndReleasesTheFile;
    /// <summary>The shipped adapter: the step waits, says so in its progress
    /// title, and enters the callee.</summary>
    [Test] procedure Dap_StepIntoAModuleStillBeingRead_WaitsAndEntersIt;
    /// <summary>The shipped adapter: pause and disconnect during the
    /// wait.</summary>
    [Test] procedure Dap_PauseAndDisconnectDuringTheWait;
  end;

/// <summary>Copies PendingStepSample and its DLLs, with their symbol files, into
/// a directory of the caller's.</summary>
procedure CopyPendingStepSample(Is64: Boolean; const Dir: string);

/// <summary>The 1-based line of a <c>{PS:...}</c> marker in one of the fixture's
/// sources.</summary>
function PendingStepLine(const SourceName, Marker: string): Integer;

implementation

uses
  Winapi.Windows, System.StrUtils, System.IOUtils, System.JSON,
  DebugTarget, DebugInfoTypes, DebugSessionTypes, DebugSession, WinDebuggerBase,
  ModuleSymbolLoader, TD32FileReader, DapClient, TestTempDirs, SymbolFileHold;

const
  SAMPLE_NAME     = 'PendingStepSample';
  SAMPLE_SOURCE   = 'PendingStepSample.dpr';
  LIB_NAME        = 'PendingStepLib';
  LIB_SOURCE      = 'PendingStepLib.dpr';
  INNER_NAME      = 'PendingStepInner';
  INNER_SOURCE    = 'PendingStepInner.dpr';
  STOP_TIMEOUT_MS = 30000;
  // Long enough for a step that does not wait to have landed, many times over.
  WAIT_WATCH_MS   = 300;
  // What "at once" may take on a machine running eight workers.
  AT_ONCE_MS      = 3000;
  BITNESS_NAME: array[Boolean] of string = ('Win32', 'Win64');

type

  // A module's sources by its name, as the adapter knows them from the .map: the
  // session's own answer takes any module with a .map or .rsm for the owner of
  // any breakpoint, and reads it while it loads.
  TModuleWithKnownSource = class(TModuleSymbols)
  public
    function ContainsSourceFile(const FileName: string): Boolean; override;
  end;

  TPlace = record
    Valid:   Boolean;
    Reason:  TStopReason;
    Line:    Integer;
    Source:  string;
    Routine: string;
    function Text: string;
    function IsAt(const ASource: string; ALine: Integer): Boolean;
  end;

  TWatch = class
  public
    Exited:      Boolean;
    Code:        Integer;
    WaitChanges: Integer;
    procedure HandleExit(ExitCode: Integer);
    procedure HandleWait(Sender: TObject);
  end;

{ TPrefetchHold }

constructor TPrefetchHold.Create(const ModuleNames: array of string; Failing: Boolean);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FHeld := TDictionary<string, Boolean>.Create;
  for var Name in ModuleNames do
    FHeld.Add(LowerCase(Name), Failing);
  TSymbolPrefetcher.HookForTests := BeforeAParse;
end;

destructor TPrefetchHold.Destroy;
begin
  TSymbolPrefetcher.HookForTests := nil;
  FHeld.Free;
  FLock.Free;
  inherited;
end;

function TPrefetchHold.IsHeld(const ModuleName: string; out Fails: Boolean): Boolean;
begin
  FLock.Enter;
  try
    Result := FHeld.TryGetValue(LowerCase(ModuleName), Fails);
  finally
    FLock.Leave;
  end;
end;

procedure TPrefetchHold.BeforeAParse(const ModuleName: string; const Stopping: TFunc<Boolean>);
begin
  var Fails := False;
  var Ignored: Boolean;
  if not IsHeld(ModuleName, Fails) then
    Exit;
  while IsHeld(ModuleName, Ignored) and not Stopping() do
    Sleep(1);
  if Fails then
    raise Exception.Create('the parse fails for the test');
end;

function TPrefetchHold.Holds(const ModuleName: string): Boolean;
begin
  var Ignored: Boolean;
  Result := IsHeld(ModuleName, Ignored);
end;

procedure TPrefetchHold.Release(const ModuleName: string);
begin
  FLock.Enter;
  try
    FHeld.Remove(LowerCase(ModuleName));
  finally
    FLock.Leave;
  end;
end;

{ TModuleWithKnownSource }

function TModuleWithKnownSource.ContainsSourceFile(const FileName: string): Boolean;
begin
  Result := SameText(ChangeFileExt(ExtractFileName(FileName), ''), ChangeFileExt(Name, ''));
end;

{ TPlace }

function TPlace.Text: string;
begin
  if not Valid then
    Exit('(no stop)');
  Result := Format('a stop (reason %d) on %s:%d in %s', [Ord(Reason), Source, Line, Routine]);
end;

function TPlace.IsAt(const ASource: string; ALine: Integer): Boolean;
begin
  Result := Valid and SameText(Source, ASource) and (Line = ALine);
end;

{ TWatch }

procedure TWatch.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Code   := ExitCode;
end;

procedure TWatch.HandleWait(Sender: TObject);
begin
  Inc(WaitChanges);
end;

{ helpers }

function RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function BuiltFile(Is64: Boolean; const FileName: string): string;
begin
  Result := TargetDir + BITNESS_NAME[Is64] + '\Debug\' + FileName;
end;

function PendingStepLine(const SourceName, Marker: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SourceName);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{PS:' + Marker + '}') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
  Assert.Fail(Format('marker %s not found in %s', [Marker, SourceName]));
end;

procedure CopyPendingStepSample(Is64: Boolean; const Dir: string);
begin
  for var Name in [SAMPLE_NAME + '.exe', LIB_NAME + '.dll', INNER_NAME + '.dll'] do
    for var Extension in [ExtractFileExt(Name), '.map', '.rsm'] do begin
      var Source := BuiltFile(Is64, ChangeFileExt(Name, Extension));
      TFile.Copy(Source, TPath.Combine(Dir, ExtractFileName(Source)), True);
    end;
end;

procedure PumpUntilStoppedOrExited(Session: TDebugSession; TimeoutMs: Cardinal = STOP_TIMEOUT_MS);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

procedure PumpFor(Session: TDebugSession; Milliseconds: Cardinal);
begin
  var Deadline := GetTickCount64 + Milliseconds;
  while GetTickCount64 < Deadline do
    Session.Pump;
end;

// Pumps until a step waits for symbols, or something else came of it.
function PumpUntilItWaits(Session: TDebugSession): Boolean;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (not Session.SymbolWait.Waiting) and (Session.State <> dsStopped) and (not Session.HasExited) and
        (GetTickCount64 < Deadline) do
    Session.Pump;
  Result := Session.SymbolWait.Waiting;
end;

function Launch(Is64: Boolean; const Args: string; Watch: TWatch): TDebugSession;
begin
  Result := TDebugSession.Create;
  try
    Result.OnSessionExited     := Watch.HandleExit;
    Result.OnSymbolWaitChanged := Watch.HandleWait;
    Result.Loader.ModuleClass  := TModuleWithKnownSource;
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := BuiltFile(Is64, SAMPLE_NAME + '.exe');
    Opts.MapPath     := ChangeFileExt(Opts.ExePath, '.map');
    Opts.RsmPath     := ChangeFileExt(Opts.ExePath, '.rsm');
    Opts.SourceRoot  := TargetDir;
    Opts.Args        := Args;
    Opts.StopAtEntry := True;
    Opts.ExceptionFiltersSet := True;
    if ContainsText(Args, 'raise') then
      Opts.ExceptionFilters := [efDelphi];
    Assert.IsTrue(Result.Launch(Opts), 'Launch returned False');
    PumpUntilStoppedOrExited(Result);
    Assert.AreEqual(Ord(dsStopped), Ord(Result.State), 'did not stop at entry');
  except
    Result.Free;
    raise;
  end;
end;

procedure EndSession(var Session: TDebugSession);
begin
  if Session = nil then
    Exit;
  try
    if Session.State in [dsRunning, dsStopped] then
      Session.Terminate;
  finally
    FreeAndNil(Session);
  end;
end;

procedure BreakAt(Session: TDebugSession; const SourceName: string; Line: Integer);
begin
  var Spec := Default(TBpLineSpec);
  Spec.Line := Line;
  Session.SetBreakpoints(SourceName, [Spec]);
end;

function Here(Session: TDebugSession): TPlace;
begin
  Result := Default(TPlace);
  if Session.HasExited or (Session.State <> dsStopped) then
    Exit;
  Result.Valid  := True;
  Result.Reason := Session.StopReason;
  Session.GetCurrentLocation(Result.Routine, Result.Source, Result.Line);
  Result.Source := ExtractFileName(Result.Source);
end;

function RunToAStop(Session: TDebugSession): TPlace;
begin
  Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Result := Here(Session);
end;

// From the entry stop to a marker of the sample.
function RunToMarker(Session: TDebugSession; const Marker: string): TPlace;
begin
  BreakAt(Session, SAMPLE_SOURCE, PendingStepLine(SAMPLE_SOURCE, Marker));
  Session.Pump;
  Result := RunToAStop(Session);
end;

function RunsToItsEnd(Session: TDebugSession; Watch: TWatch): Boolean;
begin
  Session.RemoveAllBreakpoints;
  Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Result := Watch.Exited and (Watch.Code = 0);
end;

{ TPendingStepTests }

procedure TPendingStepTests.Setup;
begin
  FProblems := TList<string>.Create;
end;

procedure TPendingStepTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TPendingStepTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TPendingStepTests.AssertNoProblems;
begin
  Assert.IsTrue(FProblems.Count = 0, Format('%d problem(s):'#13#10'%s',
    [FProblems.Count, string.Join(#13#10, FProblems.ToArray)]));
end;

procedure TPendingStepTests.EnterThePendingCallee(Is64: Boolean; const CallMarker, LandingMarker: string;
  FromBreakpoint: Boolean);
begin
  var Caption := Format('%s, %s, %s', [BITNESS_NAME[Is64], CallMarker,
    IfThen(FromBreakpoint, 'from a breakpoint on the call line', 'without a breakpoint')]);
  var CallLine := PendingStepLine(SAMPLE_SOURCE, CallMarker);
  var Watch := TWatch.Create;
  var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
  var Session := Launch(Is64, '', Watch);
  try
    var OnCall := RunToMarker(Session, CallMarker);
    if not FromBreakpoint then
      Session.RemoveAllBreakpoints;
    if not OnCall.IsAt(SAMPLE_SOURCE, CallLine) then begin
      Check(False, Format('%s: %s, expected line %d', [Caption, OnCall.Text, CallLine]));
      Exit;
    end;
    PumpFor(Session, 30);
    Session.StepInto;
    if not PumpUntilItWaits(Session) then begin
      Check(False, Format('%s: the step did not wait for the module held: %s', [Caption, Here(Session).Text]));
      Exit;
    end;
    // It goes on waiting, and says for what.
    PumpFor(Session, WAIT_WATCH_MS);
    var Wait := Session.SymbolWait;
    Check(Wait.Waiting and SameText(Wait.ModuleName, LIB_NAME) and (Wait.ElapsedMs >= WAIT_WATCH_MS - 50),
      Format('%s: the wait reads waiting=%s module=%s elapsed=%d', [Caption, BoolToStr(Wait.Waiting, True),
      Wait.ModuleName, Wait.ElapsedMs]));
    Check(Session.State = dsRunning, Caption + ': the session does not say running while the step waits');
    Hold.Release(LIB_NAME + '.dll');
    PumpUntilStoppedOrExited(Session);
    var Landed := Here(Session);
    var Expected := PendingStepLine(LIB_SOURCE, LandingMarker);
    Check(Landed.IsAt(LIB_SOURCE, Expected) and (Landed.Reason = srStep),
      Format('%s: %s, expected a step stop on %s:%d', [Caption, Landed.Text, LIB_SOURCE, Expected]));
    Check((not Session.SymbolWait.Waiting) and (Watch.WaitChanges = 2),
      Format('%s: %d changes of the wait told, expected its beginning and its end', [Caption, Watch.WaitChanges]));
    Check(RunsToItsEnd(Session, Watch), Format('%s: the program did not end normally (exited=%s code=%d)',
      [Caption, BoolToStr(Watch.Exited, True), Watch.Code]));
  finally
    EndSession(Session);
    Hold.Free;
    Watch.Free;
  end;
end;

procedure TPendingStepTests.StepInto_AModuleStillBeingRead_EntersTheCalleeOnceItIsRead;
begin
  for var Is64 in [True, False] do
    for var FromBreakpoint in [True, False] do begin
      EnterThePendingCallee(Is64, 'CALL_ADD', 'LIB_ADD_FIRST', FromBreakpoint);
      EnterThePendingCallee(Is64, 'CALL_VIRTUAL', 'LIB_VIRTUAL_FIRST', FromBreakpoint);
    end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_ThroughAnInterface_LandsAsWithTheSymbolsRead;
begin
  for var Is64 in [True, False] do begin
    var Landed: array[Boolean] of TPlace;
    for var Held in [False, True] do begin
      var Watch := TWatch.Create;
      var Hold: TPrefetchHold := nil;
      if Held then
        Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
      var Session := Launch(Is64, '', Watch);
      try
        RunToMarker(Session, 'CALL_INTERFACE');
        Session.StepInto;
        if Held then begin
          Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': the step did not wait');
          Hold.Release(LIB_NAME + '.dll');
        end;
        PumpUntilStoppedOrExited(Session);
        Landed[Held] := Here(Session);
        Check(Landed[Held].Valid and (Landed[Held].Reason = srStep), BITNESS_NAME[Is64] + ': ' + Landed[Held].Text);
      finally
        EndSession(Session);
        Hold.Free;
        Watch.Free;
      end;
    end;
    // In the method itself: neither the adjustor stub nor the line after the call.
    Check(Landed[False].IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_INTERFACE_FIRST')),
      Format('%s: read beforehand, %s, expected the method in %s', [BITNESS_NAME[Is64], Landed[False].Text, LIB_SOURCE]));
    Check(Landed[True].IsAt(Landed[False].Source, Landed[False].Line), Format('%s: held %s, read beforehand %s',
      [BITNESS_NAME[Is64], Landed[True].Text, Landed[False].Text]));
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_ThroughAnImportThunkIntoASecondPendingModule_EntersIt;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll', INNER_NAME + '.dll']);
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'CALL_INNER');
      var Landed: TPlace;
      Session.StepInto;
      Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': no wait for the first module');
      Hold.Release(LIB_NAME + '.dll');
      PumpUntilStoppedOrExited(Session);
      Landed := Here(Session);
      Check(Landed.IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_INNER_CALL')),
        Format('%s: %s, expected the call in %s', [BITNESS_NAME[Is64], Landed.Text, LIB_SOURCE]));
      if not Landed.Valid then
        Continue;
      Session.StepInto;
      Check(PumpUntilItWaits(Session) and SameText(Session.SymbolWait.ModuleName, INNER_NAME),
        Format('%s: no wait for the second module: %s', [BITNESS_NAME[Is64], Here(Session).Text]));
      Hold.Release(INNER_NAME + '.dll');
      PumpUntilStoppedOrExited(Session);
      Landed := Here(Session);
      Check(Landed.IsAt(INNER_SOURCE, PendingStepLine(INNER_SOURCE, 'INNER_FIRST')) and (Landed.Reason = srStep),
        Format('%s: %s, expected the first statement of %s', [BITNESS_NAME[Is64], Landed.Text, INNER_SOURCE]));
      if Landed.Valid then
        Check(RunsToItsEnd(Session, Watch), BITNESS_NAME[Is64] + ': the program did not end normally');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_WithTheWaitTurnedOff_StepsOverTheCallee;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
    TWinDebugger.SymbolWaitOffForTests := True;
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'CALL_ADD');
      Session.StepInto;
      PumpUntilStoppedOrExited(Session);
      var Landed := Here(Session);
      Check(Landed.IsAt(SAMPLE_SOURCE, PendingStepLine(SAMPLE_SOURCE, 'CALL_INTERFACE')),
        Format('%s: %s, expected the line after the call', [BITNESS_NAME[Is64], Landed.Text]));
    finally
      TWinDebugger.SymbolWaitOffForTests := False;
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_WhenTheLoadFails_LandsAfterTheCall;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll'], True);
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'CALL_ADD');
      Session.StepInto;
      Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': the step did not wait');
      Hold.Release(LIB_NAME + '.dll');
      PumpUntilStoppedOrExited(Session);
      var Landed := Here(Session);
      Check(Landed.IsAt(SAMPLE_SOURCE, PendingStepLine(SAMPLE_SOURCE, 'CALL_INTERFACE')) and (Landed.Reason = srStep),
        Format('%s: %s, expected a step stop on the line after the call', [BITNESS_NAME[Is64], Landed.Text]));
      if Landed.Valid then
        Check(RunsToItsEnd(Session, Watch), BITNESS_NAME[Is64] + ': the program did not end normally');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_AModuleWithoutSymbols_DoesNotWait;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create(['NoDebugLib.dll']);
    var Session := Launch(Is64, '-nodebug', Watch);
    try
      RunToMarker(Session, 'CALL_NODEBUG');
      Session.StepInto;
      PumpUntilStoppedOrExited(Session, AT_ONCE_MS);
      var Landed := Here(Session);
      Check(Landed.IsAt(SAMPLE_SOURCE, PendingStepLine(SAMPLE_SOURCE, 'NODEBUG_AFTER')),
        Format('%s: %s, expected the line after the call', [BITNESS_NAME[Is64], Landed.Text]));
      Check(Watch.WaitChanges = 0, BITNESS_NAME[Is64] + ': the step waited for a module without symbols');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_TheCallThatLoadsTheModule_DoesNotWait;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll', INNER_NAME + '.dll']);
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'LIB_LOAD');
      // Into PathOf, back out, and then into LoadLibrary.
      var Landed := Here(Session);
      var LoadedLine := PendingStepLine(SAMPLE_SOURCE, 'LIB_LOADED');
      for var Step := 1 to 6 do begin
        if Landed.IsAt(SAMPLE_SOURCE, LoadedLine) or not Landed.Valid then
          Break;
        Session.StepInto;
        PumpUntilStoppedOrExited(Session, STOP_TIMEOUT_MS);
        Landed := Here(Session);
      end;
      Check(Landed.IsAt(SAMPLE_SOURCE, LoadedLine), Format('%s: %s, expected the line after LoadLibrary',
        [BITNESS_NAME[Is64], Landed.Text]));
      Check(Watch.WaitChanges = 0, BITNESS_NAME[Is64] + ': the step into LoadLibrary waited for symbols');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_WithThePrefetcherOff_EntersTheCallee;
begin
  var WasOn := SymbolPrefetchEnabled;
  SetSymbolPrefetchEnabled(False);
  try
    for var Is64 in [True, False] do begin
      var Watch := TWatch.Create;
      var Session := Launch(Is64, '', Watch);
      try
        RunToMarker(Session, 'CALL_ADD');
        Session.StepInto;
        PumpUntilStoppedOrExited(Session);
        var Landed := Here(Session);
        Check(Landed.IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')),
          Format('%s: %s, expected the callee', [BITNESS_NAME[Is64], Landed.Text]));
      finally
        EndSession(Session);
        Watch.Free;
      end;
    end;
  finally
    SetSymbolPrefetchEnabled(WasOn);
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.Pause_DuringTheWait_StopsInTheCalleeAtOnce;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'CALL_ADD');
      Session.StepInto;
      Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': the step did not wait');
      var VA := Session.SymbolWait.VA;
      Session.Pause;
      PumpUntilStoppedOrExited(Session, AT_ONCE_MS);
      var Paused := Here(Session);
      Check(Paused.Valid and (Paused.Reason = srPause), BITNESS_NAME[Is64] + ': the pause did not stop: ' + Paused.Text);
      if not Paused.Valid then
        Continue;
      var Frames := Session.GetCallStack;
      Check((Length(Frames) > 0) and (Frames[0].IP = VA), BITNESS_NAME[Is64] + ': the stop is not where the step waited');
      Check(not Session.SymbolWait.Waiting, BITNESS_NAME[Is64] + ': the step still waits after the pause');
      // The symbols arrive at the stop, and name it.
      Hold.Release(LIB_NAME + '.dll');
      var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
      while (Here(Session).Line = 0) and (GetTickCount64 < Deadline) do
        Session.Pump;
      Check(SameText(Here(Session).Source, LIB_SOURCE), BITNESS_NAME[Is64] + ': the paused place was not named: ' +
        Here(Session).Text);
      Check(RunsToItsEnd(Session, Watch), Format('%s: the program did not end normally after the pause (exited=%s ' +
        'code=%d, %s)', [BITNESS_NAME[Is64], BoolToStr(Watch.Exited, True), Watch.Code, Here(Session).Text]));
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

function OpenTheProgram(Session: TDebugSession): THandle;
begin
  Result := OpenProcess(SYNCHRONIZE or PROCESS_QUERY_INFORMATION or PROCESS_TERMINATE, False,
    GetProcessId(Session.Debugger.ProcessHandle));
end;

procedure TPendingStepTests.Terminate_DuringTheWait_EndsTheProgramAtOnce;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
    var Session := Launch(Is64, '', Watch);
    var Process := OpenTheProgram(Session);
    try
      RunToMarker(Session, 'CALL_ADD');
      Session.StepInto;
      Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': the step did not wait');
      var Start := GetTickCount64;
      Session.Terminate;
      var Took := GetTickCount64 - Start;
      Check(Took < AT_ONCE_MS, Format('%s: the terminate took %d ms', [BITNESS_NAME[Is64], Took]));
      Check(WaitForSingleObject(Process, 1000) = WAIT_OBJECT_0, BITNESS_NAME[Is64] + ': the program is still there');
      Check(not Session.SymbolWait.Waiting, BITNESS_NAME[Is64] + ': an ended session still says that a step waits');
    finally
      EndSession(Session);
      CloseHandle(Process);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.Detach_DuringTheWait_TheProgramEndsNormally;
begin
  for var Is64 in [True, False] do
    for var FromBreakpoint in [True, False] do begin
      var Caption := BITNESS_NAME[Is64] + IfThen(FromBreakpoint, ', a breakpoint on the call line', '');
      var Watch := TWatch.Create;
      var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
      var Session := Launch(Is64, '', Watch);
      var Process := OpenTheProgram(Session);
      try
        RunToMarker(Session, 'CALL_ADD');
        if not FromBreakpoint then
          Session.RemoveAllBreakpoints;
        Session.StepInto;
        Check(PumpUntilItWaits(Session), Caption + ': the step did not wait');
        var Start := GetTickCount64;
        Session.Detach;
        var Took := GetTickCount64 - Start;
        Check(Took < AT_ONCE_MS, Format('%s: the detach took %d ms', [Caption, Took]));
        var Ended := WaitForSingleObject(Process, STOP_TIMEOUT_MS) = WAIT_OBJECT_0;
        var Code: DWORD := DWORD(-1);
        GetExitCodeProcess(Process, Code);
        Check(Ended and (Code = 0), Format('%s: the detached program ended=%s, code $%x',
          [Caption, BoolToStr(Ended, True), Code]));
        if not Ended then
          TerminateProcess(Process, 9);
      finally
        EndSession(Session);
        CloseHandle(Process);
        Hold.Free;
        Watch.Free;
      end;
    end;
  AssertNoProblems;
end;

procedure TPendingStepTests.Commands_DuringTheWait_AreHandled;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
    var Session := Launch(Is64, '', Watch);
    try
      RunToMarker(Session, 'CALL_ADD');
      Session.StepInto;
      Check(PumpUntilItWaits(Session), BITNESS_NAME[Is64] + ': the step did not wait');
      Session.ContinueExecution;
      PumpFor(Session, 100);
      Check(Session.SymbolWait.Waiting, BITNESS_NAME[Is64] + ': a continue during the wait ended it');
      // The module's lines are unknown now; the breakpoint is planted when they
      // are published, before the step is judged.
      var SecondLine := PendingStepLine(LIB_SOURCE, 'LIB_ADD_SECOND');
      BreakAt(Session, LIB_SOURCE, SecondLine);
      PumpFor(Session, 50);
      Hold.Release(LIB_NAME + '.dll');
      PumpUntilStoppedOrExited(Session);
      var Landed := Here(Session);
      Check(Landed.IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')) and (Landed.Reason = srStep),
        BITNESS_NAME[Is64] + ': ' + Landed.Text + ', expected the callee');
      if not Landed.Valid then
        Continue;
      var Hit := RunToAStop(Session);
      Check(Hit.IsAt(LIB_SOURCE, SecondLine) and (Hit.Reason = srBreakpoint),
        BITNESS_NAME[Is64] + ': ' + Hit.Text + ', expected the breakpoint set during the wait');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepInto_BesideOtherThreads_LandsOnItsThreadAndLetsThemGo;
begin
  for var Is64 in [True, False] do
    for var ByDetach in [False, True] do begin
      var Caption := BITNESS_NAME[Is64] + IfThen(ByDetach, ', detached', '');
      var Watch := TWatch.Create;
      var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
      var Session := Launch(Is64, '-busy', Watch);
      var Process := OpenTheProgram(Session);
      try
        RunToMarker(Session, 'CALL_ADD');
        var Stepper := Session.GetStoppedThreadId;
        Session.RemoveAllBreakpoints;
        var BusyLine := PendingStepLine(SAMPLE_SOURCE, 'BUSY');
        BreakAt(Session, SAMPLE_SOURCE, BusyLine);
        Session.StepInto;
        Check(PumpUntilItWaits(Session), Caption + ': the step did not wait: ' + Here(Session).Text);
        PumpFor(Session, WAIT_WATCH_MS);
        if ByDetach then begin
          Session.Detach;
          var Ended := WaitForSingleObject(Process, STOP_TIMEOUT_MS) = WAIT_OBJECT_0;
          var Code: DWORD := DWORD(-1);
          GetExitCodeProcess(Process, Code);
          Check(Ended and (Code = 0), Format('%s: ended=%s, code $%x', [Caption, BoolToStr(Ended, True), Code]));
          if not Ended then
            TerminateProcess(Process, 9);
          Continue;
        end;
        Hold.Release(LIB_NAME + '.dll');
        PumpUntilStoppedOrExited(Session);
        var Landed := Here(Session);
        Check(Landed.IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')) and (Landed.Reason = srStep) and
          (Session.GetStoppedThreadId = Stepper), Caption + ': ' + Landed.Text + ', expected the callee on its own thread');
        var Hit := RunToAStop(Session);
        Check(Hit.IsAt(SAMPLE_SOURCE, BusyLine) and (Session.GetStoppedThreadId <> Stepper),
          Caption + ': ' + Hit.Text + ', expected another thread at its breakpoint');
        Check(RunsToItsEnd(Session, Watch), Caption + ': the program did not end normally');
      finally
        EndSession(Session);
        CloseHandle(Process);
        Hold.Free;
        Watch.Free;
      end;
    end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepOutAndOver_ReturningIntoAPendingModule_LandWithTheirLine;
begin
  for var Is64 in [True, False] do
    for var ByStepOut in [True, False] do begin
      var Caption := BITNESS_NAME[Is64] + IfThen(ByStepOut, ', step out', ', step over');
      var Watch := TWatch.Create;
      var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
      var Session := Launch(Is64, '', Watch);
      try
        RunToMarker(Session, 'CALLED_BACK');
        Session.RemoveAllBreakpoints;
        if not ByStepOut then begin
          // Onto `end`, whose step returns into the caller.
          Session.StepOver;
          PumpUntilStoppedOrExited(Session);
          Session.StepOver;
        end
        else
          Session.StepOut;
        Check(PumpUntilItWaits(Session), Caption + ': the step did not wait: ' + Here(Session).Text);
        Hold.Release(LIB_NAME + '.dll');
        PumpUntilStoppedOrExited(Session);
        var Landed := Here(Session);
        var CallLine := PendingStepLine(LIB_SOURCE, 'LIB_CALLBACK_CALL');
        Check(Landed.Valid and (Landed.Reason = srStep) and SameText(Landed.Source, LIB_SOURCE) and
          (Landed.Line >= CallLine) and (Landed.Line <= CallLine + 1),
          Format('%s: %s, expected the caller in %s', [Caption, Landed.Text, LIB_SOURCE]));
        if Landed.Valid then
          Check(RunsToItsEnd(Session, Watch), Caption + ': the program did not end normally');
      finally
        EndSession(Session);
        Hold.Free;
        Watch.Free;
      end;
    end;
  AssertNoProblems;
end;

procedure TPendingStepTests.Steps_FromAStopInsideAPendingModule_GoToTheNextLine;
begin
  for var Is64 in [True, False] do
    for var StepsInto in [True, False] do begin
      var Caption := BITNESS_NAME[Is64] + IfThen(StepsInto, ', step into', ', step over');
      var Watch := TWatch.Create;
      var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
      var Session := Launch(Is64, '', Watch);
      try
        RunToMarker(Session, 'CALL_ADD');
        Session.StepInto;
        PumpUntilItWaits(Session);
        Session.Pause;
        PumpUntilStoppedOrExited(Session, AT_ONCE_MS);
        // Stopped at the callee's entry, and its lines are still not there.
        if StepsInto then
          Session.StepInto
        else
          Session.StepOver;
        Check(PumpUntilItWaits(Session), Caption + ': the step did not wait: ' + Here(Session).Text);
        PumpFor(Session, 50);
        Hold.Release(LIB_NAME + '.dll');
        PumpUntilStoppedOrExited(Session);
        var Landed := Here(Session);
        Check(Landed.IsAt(LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')) and (Landed.Reason = srStep),
          Format('%s: %s, expected the first statement of the routine', [Caption, Landed.Text]));
        if Landed.Valid then
          Check(RunsToItsEnd(Session, Watch), Caption + ': the program did not end normally');
      finally
        EndSession(Session);
        Hold.Free;
        Watch.Free;
      end;
    end;
  AssertNoProblems;
end;

procedure TPendingStepTests.StepAtAnException_WithAPendingModuleOnTheStack_IsRefusedWithItsName;
begin
  for var Is64 in [True, False] do begin
    var Watch := TWatch.Create;
    var Hold := TPrefetchHold.Create([LIB_NAME + '.dll']);
    var Session := Launch(Is64, '-raise', Watch);
    try
      Session.Pump;
      var Stop := RunToAStop(Session);
      Check(Stop.Valid and (Stop.Reason = srException), BITNESS_NAME[Is64] + ': no exception stop: ' + Stop.Text);
      if not Stop.Valid then
        Continue;
      var Refusal := '';
      var Accepted := Session.StepOver(0, Refusal);
      // x86 finds the handlers in the fs:[0] chain, where the DLL's frame, which
      // has none, does not appear.
      if Is64 then
        Check((not Accepted) and ContainsText(Refusal, LIB_NAME), Format('Win64: accepted=%s, "%s"',
          [BoolToStr(Accepted, True), Refusal]));
      if not Accepted then begin
        Hold.Release(LIB_NAME + '.dll');
        var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
        while (not Accepted) and (GetTickCount64 < Deadline) do begin
          Session.Pump;
          Accepted := Session.StepOver(0, Refusal);
        end;
      end;
      Check(Accepted, BITNESS_NAME[Is64] + ': the step is refused with the symbols there: ' + Refusal);
      PumpUntilStoppedOrExited(Session);
      var Landed := Here(Session);
      // The handler begins on its `on ... do` line, the one before.
      Check(Landed.IsAt(SAMPLE_SOURCE, PendingStepLine(SAMPLE_SOURCE, 'CAUGHT') - 1),
        BITNESS_NAME[Is64] + ': ' + Landed.Text + ', expected the handler');
    finally
      EndSession(Session);
      Hold.Free;
      Watch.Free;
    end;
  end;
  AssertNoProblems;
end;

function RequestOf(const Name: string; Base: UInt64): TPrefetchRequest;
begin
  // A file that does not exist: parsed at once, with nothing found.
  Result := Default(TPrefetchRequest);
  Result.Name     := Name;
  Result.FullPath := 'Z:\nowhere\' + Name;
  Result.Base     := Base;
end;

procedure TPendingStepTests.Prefetcher_ReportsStagesAndMovesAQueuedRequestToTheHead;
begin
  var Hold := TPrefetchHold.Create(['one.bpl']);
  var Prefetcher := TSymbolPrefetcher.Create;
  try
    Prefetcher.Start;
    Prefetcher.Push(RequestOf('one.bpl', $10000), False);
    var Deadline := GetTickCount64 + 5000;
    while (Prefetcher.StageOf('one.bpl', $10000) <> psParsing) and (GetTickCount64 < Deadline) do
      Sleep(1);
    Prefetcher.Push(RequestOf('two.bpl', $20000), False);
    Prefetcher.Push(RequestOf('three.bpl', $30000), False);
    Assert.AreEqual(Ord(psParsing), Ord(Prefetcher.StageOf('one.bpl', $10000)));
    Assert.AreEqual(Ord(psQueued), Ord(Prefetcher.StageOf('three.bpl', $30000)));
    Assert.AreEqual(Ord(psUnknown), Ord(Prefetcher.StageOf('three.bpl', $40000)), 'another load of the same file');
    Prefetcher.Prioritize('three.bpl', $30000);
    Hold.Release('one.bpl');
    Deadline := GetTickCount64 + 5000;
    while (Prefetcher.StageOf('two.bpl', $20000) <> psDone) and (GetTickCount64 < Deadline) do
      Sleep(1);
    var Order := '';
    var Outcome: TPrefetchOutcome;
    while Prefetcher.Pop(Outcome) do begin
      Order := Order + Outcome.Req.Name + ' ';
      Outcome.FreeUnregistered;
    end;
    Assert.AreEqual('one.bpl three.bpl two.bpl ', Order);
  finally
    Prefetcher.Free;
    Hold.Free;
  end;
end;

procedure TPendingStepTests.Td32DataPresent_AgreesWithTheReader;
begin
  for var Is64 in [True, False] do
    for var Name in [SAMPLE_NAME + '.exe', LIB_NAME + '.dll', 'NoDebugLib.dll', 'TdsSample.exe', 'MapOnlyGlobals.exe'] do begin
      var Path := BuiltFile(Is64, Name);
      if not FileExists(Path) then
        Continue;   // built for one bitness only
      var Reader := TTD32FileReader.Create;
      try
        try
          Reader.LoadFromFile(Path);
        except
          // No TD32 in it: the case the probe has to answer False for.
        end;
        Check(Td32DataPresent(Path) = Reader.Loaded, Format('%s: the probe says %s, the reader %s',
          [Path, BoolToStr(Td32DataPresent(Path), True), BoolToStr(Reader.Loaded, True)]));
      finally
        Reader.Free;
      end;
    end;
  Check(not Td32DataPresent(TargetDir + SAMPLE_SOURCE), 'a text file has TD32');
  Check(not Td32DataPresent(TargetDir + 'does-not-exist.exe'), 'a missing file has TD32');
  AssertNoProblems;
end;

procedure TPendingStepTests.Td32Load_Cancelled_RaisesAndReleasesTheFile;
begin
  var Dir := MakeTestScratchDir('td32cancel');
  try
    var Copied := TPath.Combine(Dir, SAMPLE_NAME + '.exe');
    TFile.Copy(BuiltFile(True, SAMPLE_NAME + '.exe'), Copied);
    var Asked := 0;
    var Reader := TTD32FileReader.Create;
    try
      Reader.CancelRequested :=
        function: Boolean
        begin
          Inc(Asked);
          Result := Asked > 5;
        end;
      Assert.WillRaise(
        procedure
        begin
          Reader.LoadFromFile(Copied);
        end, ETD32LoadCancelled);
      Assert.IsFalse(Reader.Loaded, 'a cancelled load says it is loaded');
      Assert.IsTrue(System.SysUtils.DeleteFile(Copied), 'the file is still held');
    finally
      Reader.Free;
    end;
  finally
    DeleteTempDirWithRetry(Dir);
  end;
end;

{ the shipped adapter }

function AdapterExe: string;
begin
  Result := RepoRoot + 'VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe';
end;

// Launches the copied sample and stops on a line of it.
procedure StopTheCopyAt(Client: TDapClient; const Dir, Marker: string);
begin
  Client.Start(AdapterExe);
  Client.Initialize.Free;
  Assert.IsTrue(Client.WaitForInitialized, 'the adapter did not initialize');
  Client.SetBreakpoints(TargetDir + SAMPLE_SOURCE, [PendingStepLine(SAMPLE_SOURCE, Marker)]).Free;
  Client.SetExceptionBreakpoints([]).Free;
  var Exe := TPath.Combine(Dir, SAMPLE_NAME + '.exe');
  Client.Launch(Exe, ChangeFileExt(Exe, '.map'), ChangeFileExt(Exe, '.rsm'), TargetDir, False, []).Free;
  Client.ConfigDone.Free;
  Client.WaitForStopped(STOP_TIMEOUT_MS).Free;
end;

function TopFrameText(Client: TDapClient): string;
begin
  Result := '(no frame)';
  var Response := Client.StackTrace(1);
  try
    var Frames := Response.GetValue('stackFrames') as TJSONArray;
    if (Frames = nil) or (Frames.Count = 0) then
      Exit;
    Result := Format('%s:%d', [Frames[0].GetValue<string>('source.name', ''), Frames[0].GetValue<Integer>('line', 0)]);
  finally
    Response.Free;
  end;
end;

// True when a progress event whose text names the module came.
function TheTitleNamesTheModule(Client: TDapClient): Boolean;
begin
  Result := False;
  var Deadline := GetTickCount64 + 10000;
  while (not Result) and (GetTickCount64 < Deadline) do begin
    var Body: TJSONObject;
    if not Client.TryWaitForEvent('delphiProgress', 1000, Body) then
      Continue;
    try
      Result := Body.ToJSON.Contains('waits for the symbols of ' + LIB_NAME);
    finally
      Body.Free;
    end;
  end;
end;

procedure TPendingStepTests.Dap_StepIntoAModuleStillBeingRead_WaitsAndEntersIt;
begin
  for var Is64 in [True, False] do begin
    var Dir := MakeTestScratchDir('pendingstep');
    try
      CopyPendingStepSample(Is64, Dir);
      var Hold := TSymbolFileHold.Create(TPath.Combine(Dir, LIB_NAME + '.rsm'));
      var Client := TDapClient.Create;
      try
        StopTheCopyAt(Client, Dir, 'CALL_ADD');
        Assert.IsTrue(Hold.SomebodyWaits(10000), BITNESS_NAME[Is64] + ': nobody opened the DLL''s .rsm');
        Client.StepIn.Free;
        Check(TheTitleNamesTheModule(Client), BITNESS_NAME[Is64] + ': no progress title names the module');
        Hold.Release;
        var Stopped := Client.WaitForStopped(STOP_TIMEOUT_MS);
        try
          Check(Stopped.GetValue<string>('reason', '') = 'step', BITNESS_NAME[Is64] + ': ' + Stopped.ToJSON);
        finally
          Stopped.Free;
        end;
        var Expected := Format('%s:%d', [LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')]);
        var Top := TopFrameText(Client);
        Check(SameText(Top, Expected), Format('%s: stopped on %s, expected %s', [BITNESS_NAME[Is64], Top, Expected]));
        Client.Disconnect.Free;
      finally
        Hold.Free;
        Client.Stop;
        Client.Free;
      end;
    finally
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

procedure TPendingStepTests.Dap_PauseAndDisconnectDuringTheWait;
begin
  for var Is64 in [True, False] do begin
    var Dir := MakeTestScratchDir('pendingstep');
    try
      CopyPendingStepSample(Is64, Dir);
      var Hold := TSymbolFileHold.Create(TPath.Combine(Dir, LIB_NAME + '.rsm'));
      var Client := TDapClient.Create;
      try
        StopTheCopyAt(Client, Dir, 'CALL_ADD');
        Assert.IsTrue(Hold.SomebodyWaits(10000), BITNESS_NAME[Is64] + ': nobody opened the DLL''s .rsm');
        Client.StepIn.Free;
        Check(TheTitleNamesTheModule(Client), BITNESS_NAME[Is64] + ': no progress title names the module');
        Client.WaitRawResponse(Client.SendRequest('pause', '{"threadId":1}')).Free;
        var Stopped := Client.WaitForStopped(AT_ONCE_MS);
        try
          Check(Stopped.GetValue<string>('reason', '') = 'pause', BITNESS_NAME[Is64] + ': ' + Stopped.ToJSON);
        finally
          Stopped.Free;
        end;
        // Waiting again, and disconnected: the program ends. (The worker stands
        // inside the open of the held file, which only the release ends; the
        // disconnect joins it.)
        Client.StepIn.Free;
        Check(TheTitleNamesTheModule(Client), BITNESS_NAME[Is64] + ': the second step does not wait');
        var Pid := ChildProcessIdOf(Client.AdapterProcessId, SAMPLE_NAME + '.exe');
        var Process := OpenProcess(SYNCHRONIZE, False, Pid);
        try
          var Request := Client.SendRequest('disconnect', '{}');
          Check(WaitForSingleObject(Process, AT_ONCE_MS) = WAIT_OBJECT_0,
            BITNESS_NAME[Is64] + ': the program outlived the disconnect');
          Hold.Release;
          Client.WaitRawResponse(Request).Free;
        finally
          CloseHandle(Process);
        end;
      finally
        Hold.Free;
        Client.Stop;
        Client.Free;
      end;
    finally
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TPendingStepTests);

end.
