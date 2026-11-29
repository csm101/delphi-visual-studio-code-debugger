unit CountingProbeTests;

// The counting probes (docs/PROFILER_COVERAGE_PLAN.md, increment 10;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Counting probes"): a retargeted call, a
// jump to a trampoline, the call form. They rewrite the program's code with
// multi-byte patches, so what is pinned first is that the program still
// computes what it computes alone:
//
//   1. THE FORMS of the fixture as the routine analysis chooses them, every
//      one present where it should be, and rule 6 visible in the choice.
//   2. EQUIVALENCE. CountingSample with a counting probe on every line of the
//      executable and of the package it loads twice: the same digest, the same
//      in-process stack trace, the same counters, exit code 0; the probe count
//      of every `Tick(n)` line equal to the program's own counter; the counts
//      of the package kept across its unload.
//   3. RULE 6 IS LOAD-BEARING (x64): with jumps allowed where the system
//      unwinder reads, the exceptions of the fixture reach no handler.
//   4. THE FAULT REDIRECT: a displaced instruction that faults (part of 2), and
//      payloads that fault (their counters made inaccessible).
//   5. BREAKPOINTS on a site of each form, in both orders, hit and resumed; a
//      breakpoint inside a span takes the site away and stops.
//   6. STEPS across counting sites land where they land without them; an
//      instruction step is refused while they are installed.
//   7. A THREAD INSIDE A PAYLOAD is shown at its site, with the stack it has
//      there, and an evaluation on it works.
//   8. DETACH leaves a program that runs on and computes the same.
//   9. A MEMORY WRITE over a span takes the site away first.
//  10. WITHOUT a counting probe nothing is allocated and nothing is mapped.
//
// Protocol-free: every test drives TDebugSession directly. Tests that run on
// both bitnesses COLLECT their failures (docs/TRAPS.md).

interface

uses
  DUnitX.TestFramework,
  System.SysUtils, System.Classes, System.Generics.Collections;

type
  [TestFixture]
  TCountingProbeTests = class
  private
    FProblems: TList<string>;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
  public
    [Setup] procedure Setup;
    [TearDown] procedure TearDown;
    [Test] procedure Forms_OfTheFixture_EveryFormIsChosen_AndRule6ShowsInTheChoice;
    [Test] procedure Equivalence_ACountingProbeOnEveryLine_TheProgramComputesTheSame;
    [Test] procedure Rule6_JumpsWhereTheUnwinderReads_TheExceptionsReachNoHandler;
    [Test] procedure FaultRedirect_PayloadsThatFault_AreSentBackToTheirSites;
    [Test] procedure Breakpoint_OnASiteOfEachForm_InBothOrders_StopsAndTheProgramComputesTheSame;
    [Test] procedure Breakpoint_InsideASpan_TakesTheSiteAwayAndStops;
    [Test] procedure Steps_AcrossCountingSites_LandWhereTheyLandWithoutThem;
    [Test] procedure InstructionStep_WhileCountingSitesAreInstalled_IsRefusedWithTheReason;
    [Test] procedure ThreadInsideAPayload_IsShownAtItsSite_AndAnEvaluationThereWorks;
    [Test] procedure Detach_WithCountingSites_TheProgramRunsOnAndComputesTheSame;
    [Test] procedure MemoryWrite_OverASpan_TakesTheSiteAwayFirst;
    [Test] procedure WithoutCountingProbes_NothingIsAllocatedAndNothingMapped;
    // The review of increment 10, fixed at the start of increment 11.
    [Test] procedure GuardPageFault_InATrampoline_TheProgramSeesItAtItsOwnAddress;
    [Test] procedure PayloadFault_AfterThePayloadChangedTheFlags_TheProgramRunsOnWithItsOwn;
    [Test] procedure OneShots_AreNeverArmedInsideACountingSpan;
    [Test] procedure ThreadInsideAPayload_RegistersShowTheProgram_AndControlWritesAreRefused;
    [Test] procedure Sampler_WithTheEnginesPcMapper_WalksAThreadInAPayloadFromItsSite;
    // The $CC-entered form.
    [Test] procedure Entered_LinesNoPatchFits_AreCountedAsTheProgramCountsThem;
    [Test] procedure Entered_BreakpointOnASite_InBothOrders_BothOwnersGetEveryPass;
    [Test] procedure Entered_Steps_AcrossEnteredSites_LandWhereTheyLandWithoutThem;
    [Test] procedure Entered_Detach_TheProgramRunsOnAndComputesTheSame;
  end;

implementation

uses
  Winapi.Windows, System.StrUtils,
  DebugTarget, DebugInfoTypes, DebugSessionTypes, DebugSession,
  TD32FileReader, CodeMap, PeImageFile, ZydisApi, ZydisDisassembler,
  LiveCodeAnalysis, CodePatchMap, CountingProbeForms, LineProbes, SampleWalk, TestTempDirs;

const
  SAMPLE_NAME     = 'CountingSample';
  SAMPLE_SOURCE   = 'CountingSample.dpr';
  PACKAGE_NAME    = 'TestPackage.bpl';
  STOP_TIMEOUT_MS = 30000;
  RUN_TIMEOUT_MS  = 60000;
  SCRATCH_PREFIX  = 'counting';
  MAX_TICK        = 127;
  TRAP_FLAG       = $100;

function OpenThread(dwDesiredAccess: DWORD; bInheritHandle: BOOL; dwThreadId: DWORD): THandle;
  stdcall; external kernel32 name 'OpenThread';

type
  TSampleBinary = record
    Caption:    string;
    Exe:        string;
    Map:        string;
    Rsm:        string;
    SourceRoot: string;
    Is64:       Boolean;
  end;

  // What CountingSample wrote about itself.
  TSampleResults = record
    Valid:   Boolean;
    Text:    string;
    Digest:  string;
    Stack:   string;
    Frames:  string;
    ValidSites: string;
    Package: string;
    Ticks:   array[0..MAX_TICK] of Integer;
  end;

  TSessionWatch = class
  public
    Exited: Boolean;
    Code:   Integer;
    procedure Reset;
    procedure HandleExit(ExitCode: Integer);
  end;

  // The executable read as a FILE: where the records of each source line are.
  TSampleFile = class
  private
    FImage: TPeImageFile;
    FKeep:  IInterface;
    FMap:   TModuleCodeMap;
    FFiles: TArray<Integer>;
  public
    constructor Create(const ModulePath: string);
    destructor Destroy; override;
    function RvasOfLine(Line: Integer): TArray<Cardinal>;
    function LineOfRva(Rva: Cardinal): Integer;
    function ProgramBytes(Rva: Cardinal; Count: Integer): TBytes;
    property Image: TPeImageFile read FImage;
  end;

  // A site as one preparatory counting run saw it: where, which form, and how
  // often its line ran.
  TExecutedSite = record
    Info:  TCountingSiteInfo;
    Count: UInt64;
  end;

var
  GWatch: TSessionWatch;
  GReference: array[Boolean] of TSampleResults;
  GExecuted: array[Boolean] of TArray<TExecutedSite>;
  GExecutedDone: array[Boolean] of Boolean;

{ TSessionWatch }

procedure TSessionWatch.Reset;
begin
  Exited := False;
  Code   := 0;
end;

procedure TSessionWatch.HandleExit(ExitCode: Integer);
begin
  Exited := True;
  Code   := ExitCode;
end;

{ TSampleFile }

constructor TSampleFile.Create(const ModulePath: string);
begin
  inherited Create;
  Assert.IsTrue(FileExists(ModulePath), 'fixture missing at ' + ModulePath + ' -- run build_and_run.bat');
  FImage := TPeImageFile.Create(ModulePath);
  var Reader := TTD32FileReader.Create;
  FKeep := Reader;
  Reader.LoadFromFile(ModulePath);
  var LineProvider: ILineRecordProvider;
  var RoutineProvider: IRoutineRangeProvider;
  Assert.IsTrue(TModuleCodeMap.PickProviders([FKeep], LineProvider, RoutineProvider),
    ModulePath + ': no line records with routine ranges');
  FMap := TModuleCodeMap.Build(ExtractFileName(ModulePath), LineProvider, RoutineProvider, 0, FImage.SizeOfImage);
  FFiles := FMap.FindFiles(SAMPLE_SOURCE);
  Assert.IsTrue(Length(FFiles) > 0, ModulePath + ': no line records of ' + SAMPLE_SOURCE);
end;

destructor TSampleFile.Destroy;
begin
  FMap.Free;
  FKeep := nil;
  FImage.Free;
  inherited;
end;

function TSampleFile.RvasOfLine(Line: Integer): TArray<Cardinal>;
begin
  Result := nil;
  for var FileIndex in FFiles do
    for var Index in FMap.LinesAt(FileIndex, Line) do
      Result := Result + [FMap.Lines[Index].Rva];
end;

function TSampleFile.LineOfRva(Rva: Cardinal): Integer;
begin
  Result := 0;
  var Index := FMap.FindLine(Rva);
  if Index < 0 then
    Exit;
  for var FileIndex in FFiles do
    if FMap.Lines[Index].FileIndex = FileIndex then
      Exit(FMap.Lines[Index].Line);
end;

function TSampleFile.ProgramBytes(Rva: Cardinal; Count: Integer): TBytes;
begin
  SetLength(Result, Count);
  if FImage.Read(FImage.ImageBase + Rva, @Result[0], Count) <> Count then
    Result := nil;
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

function SampleBinary(Is64: Boolean): TSampleBinary;
begin
  Result := Default(TSampleBinary);
  var Dir := 'Win32';
  if Is64 then
    Dir := 'Win64';
  Result.Caption    := SAMPLE_NAME + ' ' + Dir;
  Result.Exe        := TargetDir + Dir + '\Debug\' + SAMPLE_NAME + '.exe';
  Result.Map        := ChangeFileExt(Result.Exe, '.map');
  Result.Rsm        := ChangeFileExt(Result.Exe, '.rsm');
  Result.SourceRoot := TargetDir;
  Result.Is64       := Is64;
end;

function ModuleKey(const Binary: TSampleBinary): string;
begin
  Result := LowerCase(ExtractFileName(Binary.Exe));
end;

// The 1-based line of every `Tick(n);` that stands alone on its line, by n.
function TickLines: TArray<Integer>;
begin
  SetLength(Result, MAX_TICK + 1);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do begin
      var Text := Lines[I].Trim;
      if not (Text.StartsWith('Tick(') and Text.EndsWith(');')) then
        Continue;
      var Index := StrToIntDef(Text.Substring(5, Text.Length - 7), -1);
      if (Index >= 0) and (Index <= MAX_TICK) then
        Result[Index] := I + 1;
    end;
  finally
    Lines.Free;
  end;
end;

function LineContaining(const Fragment: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains(Fragment) then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
end;

function ReadResults(const Path: string): TSampleResults;
begin
  Result := Default(TSampleResults);
  if not FileExists(Path) then
    Exit;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    Result.Text := Lines.Text;
    for var Line in Lines do begin
      var Split := Line.IndexOf('=');
      if Split < 0 then
        Continue;
      var Name  := Line.Substring(0, Split);
      var Value := Line.Substring(Split + 1);
      if Name = 'digest' then begin
        Result.Digest := Value;
        Result.Valid  := True;
      end else if Name = 'stack' then
        Result.Stack := Value
      else if Name = 'frames' then
        Result.Frames := Value
      else if Name = 'valid' then
        Result.ValidSites := Value
      else if Name = 'package' then
        Result.Package := Value
      else if Name.StartsWith('tick.') then begin
        var Index := StrToIntDef(Name.Substring(5), -1);
        if (Index >= 0) and (Index <= MAX_TICK) then
          Result.Ticks[Index] := StrToIntDef(Value, -1);
      end;
    end;
  finally
    Lines.Free;
  end;
end;

function RunUndebugged(const Binary: TSampleBinary; const Args: string; out ExitCode: DWORD): Boolean;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
begin
  ExitCode := DWORD(-1);
  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  var CmdLine := '"' + Binary.Exe + '" ' + Args;
  UniqueString(CmdLine);
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, SI, PI) then
    Exit(False);
  CloseHandle(PI.hThread);
  try
    Result := WaitForSingleObject(PI.hProcess, RUN_TIMEOUT_MS) = WAIT_OBJECT_0;
    if Result then
      GetExitCodeProcess(PI.hProcess, ExitCode)
    else
      TerminateProcess(PI.hProcess, 9);
  finally
    CloseHandle(PI.hProcess);
  end;
end;

// What the program computes with nobody watching, once per bitness.
function Reference(Is64: Boolean): TSampleResults;
begin
  if GReference[Is64].Valid then
    Exit(GReference[Is64]);
  var Binary := SampleBinary(Is64);
  Assert.IsTrue(FileExists(Binary.Exe), Binary.Caption + ': fixture missing at ' + Binary.Exe);
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var ExitCode: DWORD;
    Assert.IsTrue(RunUndebugged(Binary, '-out "' + Dir + '\reference.txt"', ExitCode) and (ExitCode = 0),
      Format('%s: the undebugged run did not end normally (exit code %d)', [Binary.Caption, Integer(ExitCode)]));
    GReference[Is64] := ReadResults(Dir + '\reference.txt');
    Assert.IsTrue(GReference[Is64].Valid, Binary.Caption + ': the undebugged run wrote no results');
  finally
    DeleteTempDirWithRetry(Dir);
  end;
  Result := GReference[Is64];
end;

function Launch(const Binary: TSampleBinary; const Args: string): TDebugSession;
begin
  Assert.IsTrue(FileExists(Binary.Exe), Binary.Caption + ': fixture missing at ' + Binary.Exe);
  Result := TDebugSession.Create;
  try
    GWatch.Reset;
    Result.OnSessionExited := GWatch.HandleExit;
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := Binary.Exe;
    Opts.MapPath     := Binary.Map;
    Opts.RsmPath     := Binary.Rsm;
    Opts.SourceRoot  := Binary.SourceRoot;
    Opts.Args        := Args;
    Opts.StopAtEntry := True;
    Opts.ExceptionFilters    := Default(TExceptionFilters);
    Opts.ExceptionFiltersSet := True;
    Assert.IsTrue(Result.Launch(Opts), Binary.Caption + ': Launch returned False');
    var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
    while (Result.State <> dsStopped) and (not Result.HasExited) and (GetTickCount64 < Deadline) do
      Result.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Result.State), Binary.Caption + ': did not stop at entry');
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
    if not Session.HasExited then
      Session.Terminate;
  finally
    FreeAndNil(Session);
  end;
end;

procedure PumpUntilStoppedOrExited(Session: TDebugSession; TimeoutMs: Cardinal = STOP_TIMEOUT_MS);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
    Session.Pump;
end;

// Continues to the next stop; False when the program ended or nothing came.
function RunToNextStop(Session: TDebugSession): Boolean;
begin
  if Session.State = dsStopped then
    Session.ContinueExecution;
  PumpUntilStoppedOrExited(Session);
  Result := (not Session.HasExited) and (Session.State = dsStopped);
end;

// Runs to the end, continuing every stop; True when the program exited with
// code 0.
function RunToTheEnd(Session: TDebugSession): Boolean;
begin
  for var Round := 1 to 1000 do
    if not RunToNextStop(Session) then
      Break;
  Result := Session.HasExited and GWatch.Exited and (GWatch.Code = 0);
end;

function HowItEnded: string;
begin
  if not GWatch.Exited then
    Exit('it was still running');
  Result := Format('it exited with code %d ($%x)', [GWatch.Code, Cardinal(GWatch.Code)]);
end;

function Counting(Session: TDebugSession): ICountingPatchTarget;
begin
  Assert.IsTrue(Supports(Session.Debugger, ICountingPatchTarget, Result), 'the engine has no ICountingPatchTarget');
end;

// A standing request for counting probes on every line of a module; Entered
// adds the $CC-entered form for the records no patch fits.
function ArmCounting(Session: TDebugSession; const ModuleName: string; out Report: TLineProbeReport;
  IgnoreWindows: Boolean = False; Accept: Boolean = False; Entered: Boolean = False): Boolean;
begin
  var Deadline := GetTickCount64 + 15000;
  while Session.DebugInfo.AnyBackgroundIndexingPending and (GetTickCount64 < Deadline) do
    Sleep(5);
  var Request := Default(TLineProbeRequest);
  Request.ModuleName  := ModuleName;
  Request.WholeModule := True;
  Request.Counting    := True;
  Request.CountingOptions := TCountingFormOptions.AllForms;
  Request.CountingOptions.IgnoreUnwinderWindows := IgnoreWindows;
  Request.CountingOptions.AllowEntered := Entered;
  Request.AcceptBreakpointBytesLeftBehindIfTheDebuggerDies := Accept;
  Result := Session.LineProbes.Arm(Request, Report);
end;

// The lines marked {COUNT:n}, and n: each runs as often as counter n says.
function CountLines: TArray<TPair<Integer, Integer>>;
begin
  Result := nil;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do begin
      var At := Lines[I].IndexOf('{COUNT:');
      if At < 0 then
        Continue;
      var Close := Lines[I].IndexOf('}', At);
      var Index := StrToIntDef(Lines[I].Substring(At + 7, Close - At - 7), -1);
      if Index >= 0 then
        Result := Result + [TPair<Integer, Integer>.Create(I + 1, Index)];
    end;
  finally
    Lines.Free;
  end;
end;

// The installed site of a line record, by the record.
function SiteOfLine(const Sites: TArray<TCountingSiteInfo>; LineRva: Cardinal; out Site: TCountingSiteInfo): Boolean;
begin
  for var Candidate in Sites do
    if (Candidate.LineRva = LineRva) and (Candidate.State = cssInstalled) then begin
      Site := Candidate;
      Exit(True);
    end;
  Site := Default(TCountingSiteInfo);
  Result := False;
end;

function DescribeOutcome(const Report: TLineProbeReport): string;
begin
  Result := Format('state %d, %d confirmed, planned %d/%d/%d/%d (retarget/jump/call/none), installed %d/%d/%d, ' +
    'refused %d, note "%s"', [Ord(Report.State), Report.Tally.Confirmed, Report.Forms[cfRetargetedCall],
     Report.Forms[cfJump], Report.Forms[cfCallForm], Report.Forms[cfNone],
     Report.CountingOutcome.Installed[cfRetargetedCall], Report.CountingOutcome.Installed[cfJump],
     Report.CountingOutcome.Installed[cfCallForm], Report.CountingOutcome.RefusedTotal, Report.Note]);
end;

// Results of a run against the reference: the same digest, stack trace,
// package result and counters.
function SameResults(const A, B: TSampleResults; out Difference: string): Boolean;
begin
  Difference := '';
  if not B.Valid then
    Difference := 'no results written'
  else if A.Digest <> B.Digest then
    Difference := Format('digest %s, alone %s', [B.Digest, A.Digest])
  else if A.Stack <> B.Stack then
    Difference := Format('stack trace digest %s, alone %s', [B.Stack, A.Stack])
  else if (A.Frames <> B.Frames) or (A.ValidSites <> B.ValidSites) then
    Difference := Format('stack trace %s frames / %s call sites, alone %s / %s',
      [B.Frames, B.ValidSites, A.Frames, A.ValidSites])
  else if A.Package <> B.Package then
    Difference := Format('package result %s, alone %s', [B.Package, A.Package]);
  for var I := 0 to MAX_TICK do
    if (Difference = '') and (A.Ticks[I] <> B.Ticks[I]) then
      Difference := Format('counter %d is %d, alone %d', [I, B.Ticks[I], A.Ticks[I]]);
  Result := Difference = '';
end;

// The sum of the counts of a line's records.
function LineCount(const Counts: TArray<TCountingProbeCount>; const Rvas: TArray<Cardinal>): UInt64;
begin
  Result := 0;
  for var Count in Counts do
    for var Rva in Rvas do
      if Count.Rva = Rva then
        Inc(Result, Count.Count);
end;

function AllInstalled(const Sites: TArray<TCountingSiteInfo>; const Rvas: TArray<Cardinal>): Boolean;
begin
  if Length(Rvas) = 0 then
    Exit(False);
  for var Rva in Rvas do begin
    var Found := False;
    for var Site in Sites do
      if (Site.LineRva = Rva) and (Site.State = cssInstalled) then
        Found := True;
    if not Found then
      Exit(False);
  end;
  Result := True;
end;

// One counting run of the default scenario: the sites as installed at the
// entry stop, each with the count of its line at the end. Once per bitness.
function ExecutedSites(Is64: Boolean): TArray<TExecutedSite>;
begin
  if GExecutedDone[Is64] then
    Exit(GExecuted[Is64]);
  var Binary := SampleBinary(Is64);
  var Session := Launch(Binary, '');
  try
    var Report: TLineProbeReport;
    Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
    var Sites := Counting(Session).CountingProbeSites(Session.Debugger.ImageBase);
    Assert.IsTrue(RunToTheEnd(Session), Binary.Caption + ': the preparatory run did not end normally: ' + HowItEnded);
    var Counts := Session.LineProbes.Counts(ExtractFileName(Binary.Exe));
    SetLength(GExecuted[Is64], Length(Sites));
    for var I := 0 to High(Sites) do begin
      GExecuted[Is64][I].Info  := Sites[I];
      GExecuted[Is64][I].Count := LineCount(Counts, [Sites[I].LineRva]);
    end;
    GExecutedDone[Is64] := True;
  finally
    EndSession(Session);
  end;
  Result := GExecuted[Is64];
end;

// The installed site of a form whose line ran at least twice, and the fewest
// times: a line that runs once can be the one the thread stands on at the
// entry stop, and a breakpoint on the address a thread resumes from does not
// stop that pass.
function SiteOfForm(Is64: Boolean; Form: TCountingForm; out Site: TExecutedSite): Boolean;
begin
  Result := False;
  for var Candidate in ExecutedSites(Is64) do begin
    if (Candidate.Info.Form <> Form) or (Candidate.Info.State <> cssInstalled) or (Candidate.Count < 2) then
      Continue;
    if (not Result) or (Candidate.Count < Site.Count) then begin
      Site := Candidate;
      Result := True;
    end;
  end;
end;

function SiteNow(Session: TDebugSession; SiteRva: Cardinal): TCountingSiteInfo;
begin
  Result := Default(TCountingSiteInfo);
  for var Site in Counting(Session).CountingProbeSites(Session.Debugger.ImageBase) do
    if Site.SiteRva = SiteRva then
      Exit(Site);
end;

function FramesText(const Frames: TArray<TSessionFrame>): string;
begin
  Result := '';
  for var Frame in Frames do
    Result := Result + Format('%s:%d ', [Frame.FunctionName, Frame.SourceLine]);
  Result := Result.Trim;
end;

{ TCountingProbeTests }

procedure TCountingProbeTests.Setup;
begin
  FProblems := TList<string>.Create;
  PurgeLeftoverTempDirs(SCRATCH_PREFIX);
end;

procedure TCountingProbeTests.TearDown;
begin
  FreeAndNil(FProblems);
end;

procedure TCountingProbeTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems.Add(Problem);
end;

procedure TCountingProbeTests.AssertNoProblems;
begin
  if FProblems.Count = 0 then
    Exit;
  Assert.Fail(FProblems.Count.ToString + ' problem(s):' + sLineBreak + string.Join(sLineBreak, FProblems.ToArray));
end;

{ 1. the forms }

procedure TCountingProbeTests.Forms_OfTheFixture_EveryFormIsChosen_AndRule6ShowsInTheChoice;
// Read as a file, nothing run. The choice is the session's own
// (TLiveCodeAnalysis.CountingProbePlans): every form where it belongs, the
// call form on x64 only. Rule 6 shows: with the windows ignored, the call form
// disappears and the jumps take its sites.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Sample := TSampleFile.Create(Binary.Exe);
    try
      var Base := Sample.Image.ImageBase;
      var Size: UInt64 := Sample.Image.SizeOfImage;
      var Keep := Sample.FKeep;
      var Analysis := TLiveCodeAnalysis.Create(Sample.Image.Read,
        function(VA: UInt64; out Info: TLiveModuleInfo): Boolean
        begin
          Info := Default(TLiveModuleInfo);
          Result := (VA >= Base) and (VA - Base < Size);
          if not Result then
            Exit;
          Info.Name      := ExtractFileName(Binary.Exe);
          Info.Base      := Base;
          Info.Size      := Size;
          Info.Providers := [Keep];
        end);
      try
        Analysis.ZydisDllPath := ResolveZydisDllPathForThisExe;
        var Counts: array[Boolean, TCountingForm] of Integer;
        FillChar(Counts, SizeOf(Counts), 0);
        for var Ignore in [False, True] do begin
          var Options := TCountingFormOptions.AllForms;
          Options.IgnoreUnwinderWindows := Ignore;
          var Plans: TArray<TCountingFormChoice>;
          var Tally: TConfirmedLineTally;
          var WhyNot: string;
          Assert.IsTrue(Analysis.CountingProbePlans(Base, nil, True, Options, Plans, Tally, WhyNot),
            Binary.Caption + ': no plans: ' + WhyNot);
          for var Plan in Plans do
            Inc(Counts[Ignore, Plan.Form]);
        end;
        Check(Counts[False, cfRetargetedCall] > 0, Binary.Caption + ': no retargeted call');
        Check(Counts[False, cfJump] > 0, Binary.Caption + ': no jump');
        if Is64 then begin
          Check(Counts[False, cfCallForm] > 0, Binary.Caption + ': no call form on x64');
          Check(Counts[True, cfCallForm] = 0, Binary.Caption + ': windows ignored, yet a call form was chosen');
          Check(Counts[True, cfJump] >= Counts[False, cfJump] + Counts[False, cfCallForm],
            Format('%s: windows ignored, the jumps (%d) did not take the call forms'' sites (%d + %d)',
              [Binary.Caption, Counts[True, cfJump], Counts[False, cfJump], Counts[False, cfCallForm]]));
        end else
          Check(Counts[False, cfCallForm] = 0, Binary.Caption + ': a call form on x86');
      finally
        Analysis.Free;
      end;
    finally
      Sample.Free;
    end;
  end;
  AssertNoProblems;
end;

{ 2. equivalence }

procedure TCountingProbeTests.Equivalence_ACountingProbeOnEveryLine_TheProgramComputesTheSame;
// Every confirmed line of the executable and of the package it loads (twice)
// carries a counting probe. The program must compute what it computes alone --
// digest, in-process stack trace and call-site test, counters, package result,
// exit code -- and the count of every `Tick(n)` line whose records all carry a
// probe must be the program's own counter n. The faulting read in NilRead is
// displaced by a jump: exactly one fault is sent back (the site then stays
// away). The package's counts are kept across its unload.
begin
  var Ticks := TickLines;
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Ref := Reference(Is64);
    var Sample := TSampleFile.Create(Binary.Exe);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\probed.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      Check(Report.State = lpsArmed, Binary.Caption + ': ' + DescribeOutcome(Report));
      Check(Report.CountingOutcome.Installed[cfRetargetedCall] > 0, Binary.Caption + ': no retargeted call installed: ' +
        DescribeOutcome(Report));
      Check(Report.CountingOutcome.Installed[cfJump] > 0, Binary.Caption + ': no jump installed: ' + DescribeOutcome(Report));
      if Is64 then
        Check(Report.CountingOutcome.Installed[cfCallForm] > 0, Binary.Caption + ': no call form installed: ' +
          DescribeOutcome(Report));
      Check(Report.CountingOutcome.RefusedTotal = 0, Binary.Caption + ': sites refused: ' + DescribeOutcome(Report));
      var PackageReport: TLineProbeReport;
      Check(ArmCounting(Session, PACKAGE_NAME, PackageReport) and (PackageReport.State = lpsNotLoaded),
        Binary.Caption + ': the package request does not stand: ' + DescribeOutcome(PackageReport));
      var Sites := Counting(Session).CountingProbeSites(Session.Debugger.ImageBase);

      Check(RunToTheEnd(Session), Binary.Caption + ': the probed program did not end normally: ' + HowItEnded);
      var Probed := ReadResults(Dir + '\probed.txt');
      var Difference: string;
      Check(SameResults(Ref, Probed, Difference), Binary.Caption + ': with counting probes ' + Difference);

      var Counts := Session.LineProbes.Counts(ExtractFileName(Binary.Exe));
      var Compared := 0;
      for var Index := 0 to MAX_TICK do begin
        if (Ticks[Index] = 0) or (Ref.Ticks[Index] = 0) then
          Continue;
        var Rvas := Sample.RvasOfLine(Ticks[Index]);
        if not AllInstalled(Sites, Rvas) then
          Continue;
        Inc(Compared);
        var Got := LineCount(Counts, Rvas);
        Check(Got = UInt64(Ref.Ticks[Index]), Format('%s: line %d (Tick(%d)) counted %d, the program ran it %d time(s)',
          [Binary.Caption, Ticks[Index], Index, Got, Ref.Ticks[Index]]));
      end;
      Check(Compared >= 20, Format('%s: only %d Tick lines carried a probe on every record', [Binary.Caption, Compared]));

      var Stats := Counting(Session).CountingPatchStats;
      Check(Stats.FaultsRedirected = 1, Format('%s: %d fault(s) sent back, expected one (NilRead)',
        [Binary.Caption, Stats.FaultsRedirected]));
      var PackageCounts := Session.LineProbes.Counts(PACKAGE_NAME);
      var Twice := 0;
      for var Count in PackageCounts do
        if Count.Count >= 2 then
          Inc(Twice);
      Check(Length(PackageCounts) > 0, Binary.Caption + ': the package was not counted');
      Check(Twice > 0, Binary.Caption + ': no line of the package counted in both mappings: the counts of the first ' +
        'mapping were not kept, or the second was not armed');
      var Final: TLineProbeReport;
      Session.LineProbes.TryGetReport(PACKAGE_NAME, Final);
      Check(Final.Loads = 2, Format('%s: the package was armed in %d mapping(s), expected 2', [Binary.Caption, Final.Loads]));
    finally
      EndSession(Session);
      Sample.Free;
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 3. rule 6 }

procedure TCountingProbeTests.Rule6_JumpsWhereTheUnwinderReads_TheExceptionsReachNoHandler;
// x64 only. The negative control of rule 6 as a test of its own: allowed
// where the system unwinder reads (a return address, an epilogue that starts
// at one), the jumps make the fixture's exceptions reach no handler, so the
// program does not end normally. With the rule kept, the equivalence test
// passes over the same sites (the call form takes them).
begin
  var Binary := SampleBinary(True);
  var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
  var Session := Launch(Binary, '-out "' + Dir + '\rule6.txt"');
  try
    var Report: TLineProbeReport;
    Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, True), Binary.Caption + ': ' + Report.Note);
    Assert.AreEqual(0, Report.CountingOutcome.Installed[cfCallForm], 'windows ignored, yet a call form was installed');
    var Ended := RunToTheEnd(Session);
    var Probed := ReadResults(Dir + '\rule6.txt');
    var Difference: string;
    var Same := Ended and SameResults(Reference(True), Probed, Difference);
    Assert.IsFalse(Same, 'jumps in the windows of return addresses left the program unchanged: rule 6 would not be ' +
      'needed, or the fixture raises through no such frame');
  finally
    EndSession(Session);
    DeleteTempDirWithRetry(Dir);
  end;
end;

{ 4. the fault redirect }

procedure TCountingProbeTests.FaultRedirect_PayloadsThatFault_AreSentBackToTheirSites;
// The counters of the executable's sites are made inaccessible: every payload
// faults at its first execution. Each fault is sent back to the site with the
// stack pointer the payload found there, the site goes away, and the program
// computes what it computes alone.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\faults.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var Sites := Counting(Session).CountingProbeSites(Session.Debugger.ImageBase);
      Assert.IsTrue(Length(Sites) > 0, Binary.Caption + ': no site');
      var Lo := Sites[0].Counter;
      var Hi := Sites[0].Counter;
      for var Site in Sites do begin
        if Site.Counter < Lo then
          Lo := Site.Counter;
        if Site.Counter > Hi then
          Hi := Site.Counter;
      end;
      var Old: DWORD;
      Assert.IsTrue(VirtualProtectEx(Session.Debugger.ProcessHandle, Pointer(Lo), Hi + 8 - Lo, PAGE_NOACCESS, Old),
        Binary.Caption + ': the counters could not be made inaccessible');
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Reference(Is64), ReadResults(Dir + '\faults.txt'), Difference),
        Binary.Caption + ': with faulting payloads ' + Difference);
      var Stats := Counting(Session).CountingPatchStats;
      Check(Stats.FaultsRedirected > 100, Format('%s: %d fault(s) sent back: the payloads did not fault',
        [Binary.Caption, Stats.FaultsRedirected]));
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 5. breakpoints }

procedure TCountingProbeTests.Breakpoint_OnASiteOfEachForm_InBothOrders_StopsAndTheProgramComputesTheSame;
// A breakpoint on a site saves the patch's first byte: its hit stops at the
// site, and its re-arm single step runs the patch. Per form, planted after the
// site (A) and before it (B, the site is installed under the breakpoint). The
// line's count stays the program's, and so does what the program computes.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Forms: TArray<TCountingForm> := [cfRetargetedCall, cfJump];
    if Is64 then
      Forms := Forms + [cfCallForm];
    for var Form in Forms do
      for var BreakpointFirst in [False, True] do begin
        var Site: TExecutedSite;
        if not SiteOfForm(Is64, Form, Site) then begin
          Check(False, Format('%s: no executed site of the form %s', [Binary.Caption, CountingFormName(Form)]));
          Continue;
        end;
        var Caption := Format('%s, %s at RVA $%x, breakpoint %s', [Binary.Caption, CountingFormName(Form),
          Site.Info.SiteRva, IfThen(BreakpointFirst, 'first', 'second')]);
        var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
        var Session := Launch(Binary, '-out "' + Dir + '\bp.txt"');
        try
          var SiteVA := Session.Debugger.ImageBase + Site.Info.SiteRva;
          var Bp := Default(TSessionBreakpoint);
          if BreakpointFirst then begin
            Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
            Session.Pump;
          end;
          var Report: TLineProbeReport;
          Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Caption + ': ' + Report.Note);
          if BreakpointFirst then
            Check(Report.CountingOutcome.UnderBreakpoint >= 1, Caption + ': the site was not installed under the breakpoint')
          else begin
            Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
            Session.Pump;
          end;
          Check(SiteNow(Session, Site.Info.SiteRva).State = cssInstalled, Caption + ': the site is not installed');
          var Stopped := RunToNextStop(Session);
          Check(Stopped, Caption + ': the breakpoint did not stop: ' + HowItEnded);
          if Stopped then begin
            var Frames := Session.GetCallStack;
            Check((Length(Frames) > 0) and (Frames[0].IP = SiteVA), Format('%s: stopped at $%x, not at the site $%x',
              [Caption, Frames[0].IP, SiteVA]));
            Session.RemoveAddressBreakpoint(Bp.Id);
            Session.Pump;
          end;
          Check(RunToTheEnd(Session), Caption + ': the program did not end normally: ' + HowItEnded);
          var Difference: string;
          Check(SameResults(Reference(Is64), ReadResults(Dir + '\bp.txt'), Difference), Caption + ': ' + Difference);
          var Got := LineCount(Session.LineProbes.Counts(ExtractFileName(Binary.Exe)), [Site.Info.LineRva]);
          Check(Got = Site.Count, Format('%s: the line counted %d, %d without the breakpoint', [Caption, Got, Site.Count]));
        finally
          EndSession(Session);
          DeleteTempDirWithRetry(Dir);
        end;
      end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.Breakpoint_InsideASpan_TakesTheSiteAwayAndStops;
// A breakpoint on the second instruction a jump displaces would never be
// executed: the thread leaves at the site. The site is taken away first, and
// the breakpoint stops when the line runs.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Sample := TSampleFile.Create(Binary.Exe);
    try
      var Mode := zmmLegacy32;
      if Is64 then
        Mode := zmmLong64;
      Assert.IsTrue(ZydisTryLoad(ResolveZydisDllPathForThisExe), 'Zydis is not available');
      var Chosen := Default(TExecutedSite);
      var Second: Cardinal := 0;
      for var Candidate in ExecutedSites(Is64) do begin
        if (Candidate.Info.Form <> cfJump) or (Candidate.Count = 0) then
          Continue;
        var Bytes := Sample.ProgramBytes(Candidate.Info.SiteRva, Candidate.Info.SpanLength);
        var Detail: TZydisInstructionDetail;
        if (Length(Bytes) = 0) or not ZydisDecodeDetail(Mode, 0, Bytes[0], Length(Bytes), Detail) then
          Continue;
        if Detail.Length >= Candidate.Info.SpanLength then
          Continue;
        Chosen := Candidate;
        Second := Candidate.Info.SiteRva + Detail.Length;
        Break;
      end;
      Assert.IsTrue(Second <> 0, Binary.Caption + ': no executed jump site displaces two instructions');
      var Session := Launch(Binary, '');
      try
        var Report: TLineProbeReport;
        Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
        var Bp := Session.SetAddressBreakpoint(Session.Debugger.ImageBase + Second, '', '', '');
        Session.Pump;
        Check(SiteNow(Session, Chosen.Info.SiteRva).State = cssWithdrawn,
          Binary.Caption + ': a breakpoint inside the span left the site installed');
        var Stopped := RunToNextStop(Session);
        Check(Stopped, Binary.Caption + ': the breakpoint inside the former span did not stop: ' + HowItEnded);
        if Stopped then begin
          var Frames := Session.GetCallStack;
          Check((Length(Frames) > 0) and (Frames[0].IP = Session.Debugger.ImageBase + Second),
            Binary.Caption + ': stopped somewhere else than the breakpoint');
          Session.RemoveAddressBreakpoint(Bp.Id);
          Session.Pump;
        end;
        Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      finally
        EndSession(Session);
      end;
    finally
      Sample.Free;
    end;
  end;
  AssertNoProblems;
end;

{ 6. steps }

// The lines a sequence of steps lands on, from a breakpoint on Line.
function StepLines(const Binary: TSampleBinary; Line: Integer; WithProbes, Into: Boolean; Steps: Integer): string;
begin
  Result := '';
  var Session := Launch(Binary, '');
  try
    if WithProbes then begin
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
    end;
    var Specs: TArray<TBpLineSpec>;
    SetLength(Specs, 1);
    Specs[0] := Default(TBpLineSpec);
    Specs[0].Line := Line;
    Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
    Session.Pump;
    if not RunToNextStop(Session) then
      Exit('(the breakpoint did not stop)');
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    for var Step := 1 to Steps do begin
      var FnName, SrcFile: string;
      var Current := 0;
      Session.GetCurrentLocation(FnName, SrcFile, Current);
      Result := Result + Current.ToString + ' ';
      if Into then
        Session.StepInto
      else
        Session.StepOver;
      PumpUntilStoppedOrExited(Session);
      if Session.State <> dsStopped then
        Exit(Result + '(no stop)');
    end;
  finally
    EndSession(Session);
  end;
end;

procedure TCountingProbeTests.Steps_AcrossCountingSites_LandWhereTheyLandWithoutThem;
// A single step that lands in a trampoline is stepped on until it leaves:
// step over and step into from the first statement of Nested -- jumps on its
// plain lines, retargeted calls on the calls of its nested routine and of
// Tick -- land on the same lines as without probes. The first step starts on
// the breakpoint, a jump site: its re-arm single step runs the patch, and its
// landing is judged like the plain engine's. The other shapes a step from a
// breakpoint takes (a line of one instruction, a line that starts with a
// call, a loop, threads), with and without probes: StepLandingTests.pas.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    for var Into in [False, True] do begin
      var Line := LineContaining('Total := 0;');
      var Plain := StepLines(Binary, Line, False, Into, 12);
      var Probed := StepLines(Binary, Line, True, Into, 12);
      Check(Plain = Probed, Format('%s: step %s from line %d: without probes %s, with %s',
        [Binary.Caption, IfThen(Into, 'into', 'over'), Line, Plain, Probed]));
      Check(not Plain.Contains('('), Format('%s: the plain sequence is not a sequence: %s', [Binary.Caption, Plain]));
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.InstructionStep_WhileCountingSitesAreInstalled_IsRefusedWithTheReason;
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '');
    try
      var Reason: string;
      var Before := Session.StepInstruction(iskInto, 0, Reason);
      Check(Before, Binary.Caption + ': an instruction step without counting probes was refused: ' + Reason);
      PumpUntilStoppedOrExited(Session);
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var After := Session.StepInstruction(iskInto, 0, Reason);
      Check(not After, Binary.Caption + ': an instruction step was accepted with counting probes installed');
      Check(Reason.Contains('counting probes'), Binary.Caption + ': the refusal does not say why: "' + Reason + '"');
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 7. a thread inside a payload }

// Puts a thread stopped on a site where the patch's jump would have taken it,
// one instruction into the payload: past `pushf`, the flags on its stack.
function MoveIntoPayload(Session: TDebugSession; Tid: Cardinal; Trampoline: UInt64; Is64: Boolean): Boolean;
const
  THREAD_GET_SET_CONTEXT = $0018;
begin
  var TH := OpenThread(THREAD_GET_SET_CONTEXT, False, Tid);
  if TH = 0 then
    Exit(False);
  try
    var Process := Session.Debugger.ProcessHandle;
    var Written: SIZE_T;
    if Is64 then begin
      var Ctx := Default(TContext);
      Ctx.ContextFlags := CONTEXT_CONTROL;
      if not GetThreadContext(TH, Ctx) then
        Exit(False);
      var Flags: UInt64 := Ctx.EFlags and not TRAP_FLAG;
      Ctx.Rsp := Ctx.Rsp - 8;
      if not WriteProcessMemory(Process, Pointer(Ctx.Rsp), @Flags, 8, Written) then
        Exit(False);
      Ctx.Rip := Trampoline + 1;
      Exit(SetThreadContext(TH, Ctx));
    end;
    var Ctx32 := Default(TWow64Context);
    Ctx32.ContextFlags := WOW64_CONTEXT_CONTROL;
    if not Wow64GetThreadContext(TH, Ctx32) then
      Exit(False);
    var Flags32: Cardinal := Ctx32.EFlags and not TRAP_FLAG;
    Ctx32.Esp := Ctx32.Esp - 4;
    if not WriteProcessMemory(Process, Pointer(Ctx32.Esp), @Flags32, 4, Written) then
      Exit(False);
    Ctx32.Eip := Cardinal(Trampoline + 1);
    Result := Wow64SetThreadContext(TH, Ctx32);
  finally
    CloseHandle(TH);
  end;
end;

procedure TCountingProbeTests.ThreadInsideAPayload_IsShownAtItsSite_AndAnEvaluationThereWorks;
// Stopped on a jump site, the thread is put where the patch would have taken
// it, one instruction into the payload (the flags pushed). Its stack is the
// stack at the site -- frame 0 the site, the same frames above -- the
// trampoline address maps back with the payload's push added, an evaluation
// that calls a routine of the program runs on that thread and comes back, and
// the program then computes what it computes alone.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Site: TExecutedSite;
    if not SiteOfForm(Is64, cfJump, Site) then begin
      Check(False, Binary.Caption + ': no executed jump site');
      Continue;
    end;
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\payload.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var SiteVA := Session.Debugger.ImageBase + Site.Info.SiteRva;
      var Trampoline := SiteNow(Session, Site.Info.SiteRva).Trampoline;
      var Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
      Session.Pump;
      Assert.IsTrue(RunToNextStop(Session), Binary.Caption + ': the breakpoint on the site did not stop');
      var Tid := Session.GetStoppedThreadId;
      var Before := FramesText(Session.GetCallStack(Tid));
      Session.RemoveAddressBreakpoint(Bp.Id);
      Session.Pump;
      Assert.IsTrue(MoveIntoPayload(Session, Tid, Trampoline, Is64), Binary.Caption + ': the thread could not be moved');

      var Original: UInt64;
      var Adjust: Integer;
      Check(Counting(Session).MapPatchedAddress(Trampoline + 1, Original, Adjust) and (Original = SiteVA),
        Format('%s: the payload address $%x maps to $%x, not to the site $%x', [Binary.Caption, Trampoline + 1, Original, SiteVA]));
      var PtrSize := 4;
      if Is64 then
        PtrSize := 8;
      Check(Adjust = PtrSize, Format('%s: the payload''s push is %d bytes, mapped as %d', [Binary.Caption, PtrSize, Adjust]));
      var Inside := Session.GetCallStack(Tid);
      Check((Length(Inside) > 0) and (Inside[0].IP = SiteVA), Format('%s: frame 0 is $%x, not the site $%x',
        [Binary.Caption, Inside[0].IP, SiteVA]));
      Check(FramesText(Inside) = Before, Format('%s: the stack inside the payload is %s, at the site %s',
        [Binary.Caption, FramesText(Inside), Before]));
      var Value := Session.Evaluate('Twice(21)');
      Check(Value.Success and Value.Value.StartsWith('42 '), Format('%s: Twice(21) evaluated to "%s" (%s) on a ' +
        'thread inside a payload', [Binary.Caption, Value.Value, Value.ErrorText]));
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Reference(Is64), ReadResults(Dir + '\payload.txt'), Difference), Binary.Caption + ': ' + Difference);
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 8. detach }

type
  TWaitingProcess = record
    Info: TProcessInformation;
    function Start(const Binary: TSampleBinary; const Args: string): Boolean;
    function WaitForTheEnd(out ExitCode: DWORD): Boolean;
    procedure Close;
  end;

function TWaitingProcess.Start(const Binary: TSampleBinary; const Args: string): Boolean;
var
  SI: TStartupInfo;
begin
  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  var CmdLine := '"' + Binary.Exe + '" -wait-debugger ' + Args;
  UniqueString(CmdLine);
  Result := CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, SI, Info);
  if Result then
    CloseHandle(Info.hThread);
end;

function TWaitingProcess.WaitForTheEnd(out ExitCode: DWORD): Boolean;
begin
  ExitCode := DWORD(-1);
  Result := WaitForSingleObject(Info.hProcess, RUN_TIMEOUT_MS) = WAIT_OBJECT_0;
  if Result then
    GetExitCodeProcess(Info.hProcess, ExitCode);
end;

procedure TWaitingProcess.Close;
begin
  if WaitForSingleObject(Info.hProcess, 0) <> WAIT_OBJECT_0 then begin
    TerminateProcess(Info.hProcess, 9);
    WaitForSingleObject(Info.hProcess, 5000);
  end;
  CloseHandle(Info.hProcess);
end;

procedure TCountingProbeTests.Detach_WithCountingSites_TheProgramRunsOnAndComputesTheSame;
// Attached with killOnDetach false: refused without the acceptance. Accepted:
// the first half runs under counting probes, the program stops before its
// wait, and the detach takes every site back (the trampolines stay). The
// second half runs through lines that carried sites, with nobody attached,
// and the program computes what it computes alone.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var RefExit: DWORD;
    Assert.IsTrue(RunUndebugged(Binary, '-wait-detach -out "' + Dir + '\ref.txt"', RefExit) and (RefExit = 0),
      Binary.Caption + ': the undebugged run with -wait-detach did not end normally');
    var Ref := ReadResults(Dir + '\ref.txt');
    var Process: TWaitingProcess;
    Assert.IsTrue(Process.Start(Binary, '-wait-detach -out "' + Dir + '\detached.txt"'), Binary.Caption + ': CreateProcess failed');
    var JumpVA: UInt64 := 0;
    var ProgramBytes: array[0..7] of Byte;
    try
      var Session := TDebugSession.Create;
      try
        GWatch.Reset;
        Session.OnSessionExited := GWatch.HandleExit;
        var Opts := Default(TAttachOptions);
        Opts.ProgramPath := Binary.Exe;
        Opts.MapPath     := Binary.Map;
        Opts.RsmPath     := Binary.Rsm;
        Opts.SourceRoot  := Binary.SourceRoot;
        Opts.ExceptionFilters    := Default(TExceptionFilters);
        Opts.ExceptionFiltersSet := True;
        Session.Attach(Process.Info.dwProcessId, False, Opts);
        var Deadline := GetTickCount64 + 150;
        while GetTickCount64 < Deadline do
          Session.Pump;
        var Report: TLineProbeReport;
        Check(not ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, False),
          Binary.Caption + ': counting probes accepted on a process that would survive a dead debugger');
        Check(Report.Note.Contains('killOnDetach'), Binary.Caption + ': the refusal does not say why: "' + Report.Note + '"');
        Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, True),
          Binary.Caption + ': refused although accepted: ' + Report.Note);
        var Specs: TArray<TBpLineSpec>;
        SetLength(Specs, 1);
        Specs[0] := Default(TBpLineSpec);
        Specs[0].Line := LineContaining('{BP:CS_BEFORE_DETACH}');
        Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
        PumpUntilStoppedOrExited(Session);
        Check(Session.State = dsStopped, Binary.Caption + ': did not stop before the wait: ' + HowItEnded);
        var Second := Counting(Session).CountingProbeSites(Session.Debugger.ImageBase);
        var Installed := 0;
        for var Site in Second do
          if Site.State = cssInstalled then begin
            Inc(Installed);
            if JumpVA = 0 then begin
              JumpVA := Session.Debugger.ImageBase + Site.SiteRva;
              Session.Debugger.ReadCodeMemoryAt(JumpVA, @ProgramBytes[0], Length(ProgramBytes));
            end;
          end;
        Check(Installed > 50, Format('%s: only %d site(s) installed at the detach', [Binary.Caption, Installed]));
        Session.SetBreakpoints(SAMPLE_SOURCE, nil);
        Session.Pump;
        Session.Detach;
      finally
        Session.Free;
      end;
      // Not only does the program run on (a trampoline left behind is
      // complete code): its own bytes are back.
      var After: array[0..7] of Byte;
      var Got: SIZE_T;
      Check((JumpVA <> 0) and ReadProcessMemory(Process.Info.hProcess, Pointer(JumpVA), @After[0], 8, Got) and
        CompareMem(@After[0], @ProgramBytes[0], 8), Format('%s: the site at $%x does not hold the program''s bytes ' +
        'after the detach', [Binary.Caption, JumpVA]));
      var ExitCode: DWORD;
      var Ended := Process.WaitForTheEnd(ExitCode);
      Check(Ended and (ExitCode = 0), Format('%s: the detached program ended %s with code %d',
        [Binary.Caption, IfThen(Ended, 'normally', 'not at all'), Integer(ExitCode)]));
      var Difference: string;
      Check(SameResults(Ref, ReadResults(Dir + '\detached.txt'), Difference), Binary.Caption + ': ' + Difference);
    finally
      Process.Close;
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 9. memory writes }

procedure TCountingProbeTests.MemoryWrite_OverASpan_TakesTheSiteAwayFirst;
// The user writes the program's own bytes over the second byte of a jump site
// (a memory editor that writes what it shows). The site goes away first: the
// target holds the program's bytes, and the program computes the same.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Site: TExecutedSite;
    if not SiteOfForm(Is64, cfJump, Site) then begin
      Check(False, Binary.Caption + ': no executed jump site');
      Continue;
    end;
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\write.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var SiteVA := Session.Debugger.ImageBase + Site.Info.SiteRva;
      var Shown: array[0..7] of Byte;
      Assert.IsTrue(Session.Debugger.ReadCodeMemoryAt(SiteVA, @Shown[0], 8) = 8, 'the site could not be read');
      // Readers are shown the program, never the patch.
      var Sample := TSampleFile.Create(Binary.Exe);
      try
        var FromFile := Sample.ProgramBytes(Site.Info.SiteRva, 8);
        Check((Length(FromFile) = 8) and CompareMem(@FromFile[0], @Shown[0], 8),
          Binary.Caption + ': ReadCodeMemoryAt shows other bytes than the file at the site');
        var Data: array[0..7] of Byte;
        Check(Session.Debugger.ReadProcessMemoryAt(SiteVA, @Data[0], 8) and CompareMem(@FromFile[0], @Data[0], 8),
          Binary.Caption + ': ReadProcessMemoryAt shows other bytes than the file at the site');
      finally
        Sample.Free;
      end;
      var Patch: array[0..7] of Byte;
      var PatchRead: SIZE_T;
      Check(ReadProcessMemory(Session.Debugger.ProcessHandle, Pointer(SiteVA), @Patch[0], 8, PatchRead) and
        (Patch[0] = $E9), Binary.Caption + ': the site does not hold the jump: the test exercises nothing');
      Check(Session.Debugger.WriteMemoryAt(SiteVA + 1, @Shown[1], 1), Binary.Caption + ': the write failed');
      Check(SiteNow(Session, Site.Info.SiteRva).State = cssWithdrawn, Binary.Caption + ': the site stayed installed');
      var Raw: array[0..7] of Byte;
      var Got: SIZE_T;
      Check(ReadProcessMemory(Session.Debugger.ProcessHandle, Pointer(SiteVA), @Raw[0], 8, Got) and
        CompareMem(@Raw[0], @Shown[0], 8), Binary.Caption + ': the target does not hold the program''s bytes');
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Reference(Is64), ReadResults(Dir + '\write.txt'), Difference), Binary.Caption + ': ' + Difference);
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

{ 10. inert }

procedure TCountingProbeTests.WithoutCountingProbes_NothingIsAllocatedAndNothingMapped;
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '');
    try
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Stats := Counting(Session).CountingPatchStats;
      Check((Stats.PoolBytes = 0) and (Stats.InstalledTotal = 0) and (Stats.FaultsRedirected = 0) and
        (Stats.StepsThroughTrampolines = 0), Binary.Caption + ': the counting table did something without a request');
      var Original: UInt64;
      var Adjust: Integer;
      Check(not Counting(Session).MapPatchedAddress(Session.Debugger.ImageBase + $1000, Original, Adjust),
        Binary.Caption + ': an address was mapped without a counting probe');
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 11. the review of increment 10 }

const
  // CF, PF, AF, ZF, SF, OF: what an instruction of the program can read.
  ARITHMETIC_FLAGS = $8D5;

// The stopped thread put at an address of a payload, as if it had executed
// the payload up to there: the program's flags (Pushed) on its stack, the
// flags register as the payload has made it (Register).
function PutIntoPayload(Session: TDebugSession; Tid: Cardinal; Address: UInt64; Is64: Boolean;
  out Pushed: Cardinal; RegisterXor: Cardinal; PushedXor: Cardinal = 0): Boolean;
const
  THREAD_GET_SET_CONTEXT = $0018;
begin
  Pushed := 0;
  var TH := OpenThread(THREAD_GET_SET_CONTEXT, False, Tid);
  if TH = 0 then
    Exit(False);
  try
    var Process := Session.Debugger.ProcessHandle;
    var Written: SIZE_T;
    if Is64 then begin
      var Ctx := Default(TContext);
      Ctx.ContextFlags := CONTEXT_CONTROL;
      if not GetThreadContext(TH, Ctx) then
        Exit(False);
      var Current := Ctx.EFlags and not TRAP_FLAG;
      Pushed := Current xor PushedXor;
      var Saved: UInt64 := Pushed;
      Ctx.Rsp := Ctx.Rsp - 8;
      if not WriteProcessMemory(Process, Pointer(Ctx.Rsp), @Saved, 8, Written) then
        Exit(False);
      Ctx.EFlags := Current xor RegisterXor;
      Ctx.Rip := Address;
      Exit(SetThreadContext(TH, Ctx));
    end;
    var Ctx32 := Default(TWow64Context);
    Ctx32.ContextFlags := WOW64_CONTEXT_CONTROL;
    if not Wow64GetThreadContext(TH, Ctx32) then
      Exit(False);
    var Current32 := Ctx32.EFlags and not TRAP_FLAG;
    Pushed := Current32 xor PushedXor;
    Ctx32.Esp := Ctx32.Esp - 4;
    if not WriteProcessMemory(Process, Pointer(Ctx32.Esp), @Pushed, 4, Written) then
      Exit(False);
    Ctx32.EFlags := Current32 xor RegisterXor;
    Ctx32.Eip := Cardinal(Address);
    Result := Wow64SetThreadContext(TH, Ctx32);
  finally
    CloseHandle(TH);
  end;
end;

// Stops the program on an executed jump site and gives back the site, its
// trampoline and the stopped thread; the breakpoint is gone again.
function StopOnAJumpSite(Session: TDebugSession; Is64: Boolean; out Site: TExecutedSite; out SiteVA,
  Trampoline: UInt64; out Tid: Cardinal): Boolean;
begin
  Result := False;
  SiteVA := 0;
  Trampoline := 0;
  Tid := 0;
  if not SiteOfForm(Is64, cfJump, Site) then
    Exit;
  var Report: TLineProbeReport;
  if not ArmCounting(Session, ExtractFileName(SampleBinary(Is64).Exe), Report) then
    Exit;
  SiteVA := Session.Debugger.ImageBase + Site.Info.SiteRva;
  Trampoline := SiteNow(Session, Site.Info.SiteRva).Trampoline;
  var Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
  Session.Pump;
  if not RunToNextStop(Session) then
    Exit;
  Tid := Session.GetStoppedThreadId;
  Session.RemoveAddressBreakpoint(Bp.Id);
  Session.Pump;
  Result := Trampoline <> 0;
end;

procedure TCountingProbeTests.GuardPageFault_InATrampoline_TheProgramSeesItAtItsOwnAddress;
// CountingSample -guard reads a guard page it set itself, three times, on a
// line a jump displaces. A guard page faults once: the system takes the guard
// away as it raises the fault. Sent back as it stood, the first read would
// have run without a fault at the program's address and the program would
// have seen two guard faults instead of three. The debugger puts the guard
// back first, and the program sees all three, raised in its own code.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session: TDebugSession := nil;
    try
      var RefExit: DWORD;
      Assert.IsTrue(RunUndebugged(Binary, '-guard -out "' + Dir + '\ref.txt"', RefExit) and (RefExit = 0),
        Binary.Caption + ': the undebugged run with -guard did not end normally');
      var Ref := ReadResults(Dir + '\ref.txt');
      Check(Ref.Text.Contains('guard=3/3'), Binary.Caption + ': alone the program did not see its three guard faults: ' +
        Ref.Text);
      Session := Launch(Binary, '-guard -out "' + Dir + '\guard.txt"');
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Probed := ReadResults(Dir + '\guard.txt');
      Check(Probed.Text.Contains('guard=3/3'), Binary.Caption + ': with counting probes the program saw ' +
        Probed.Text.Substring(Probed.Text.IndexOf('guard=')).Split([#13])[0] + ', alone guard=3/3');
      var Difference: string;
      Check(SameResults(Ref, Probed, Difference), Binary.Caption + ': ' + Difference);
      Check(Counting(Session).CountingPatchStats.FaultsRedirected >= 2, Binary.Caption +
        ': the guard page fault was not raised in a trampoline: the test exercises nothing');
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.PayloadFault_AfterThePayloadChangedTheFlags_TheProgramRunsOnWithItsOwn;
// On x86 the payload's `lock add` changes the flags before the `lock adc`
// that can still fault. The thread is put on the last locked instruction of a
// payload with the program's flags on its stack and other flags in the
// register, and the counter is made inaccessible: the fault is sent back to
// the site, which must run with the program's flags. A breakpoint on the site
// stops the thread there to read them. The thread comes from the entry stop:
// a breakpoint planted where the stopped thread was reported does not stop
// its next pass, so the stop must be somewhere else; the program is ended
// once the flags are read (the thread runs a line out of its routine). Both
// halves of a counter share a page, so a real program needs its protection
// changed between the two instructions; the test makes the state directly.
// x64: the same at `lock inc`.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '');
    try
      var Site: TExecutedSite;
      Assert.IsTrue(SiteOfForm(Is64, cfJump, Site), Binary.Caption + ': no executed jump site');
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var SiteVA := Session.Debugger.ImageBase + Site.Info.SiteRva;
      var Trampoline := SiteNow(Session, Site.Info.SiteRva).Trampoline;
      var Tid := Session.GetStoppedThreadId;
      var LockedAt: UInt64 := 1;
      if not Is64 then
        LockedAt := 9;
      // The flags on the stack are what the program has at the site; the
      // register holds others. Neither the register nor the thread's flags
      // before the move can pass for the stack's.
      var Pushed: Cardinal;
      Assert.IsTrue(PutIntoPayload(Session, Tid, Trampoline + LockedAt, Is64, Pushed, 0, ARITHMETIC_FLAGS),
        Binary.Caption + ': the thread could not be moved');
      var Counter := SiteNow(Session, Site.Info.SiteRva).Counter;
      var Old: DWORD;
      Assert.IsTrue(VirtualProtectEx(Session.Debugger.ProcessHandle, Pointer(Counter), 8, PAGE_NOACCESS, Old),
        Binary.Caption + ': the counter could not be made inaccessible');
      var Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
      Session.Pump;
      var FaultsBefore := Counting(Session).CountingPatchStats.FaultsRedirected;
      var Stopped := RunToNextStop(Session);
      Check(Stopped and (Session.GetStoppedThreadId = Tid), Binary.Caption + ': the redirected thread did not stop ' +
        'on the site: ' + HowItEnded);
      Check(Counting(Session).CountingPatchStats.FaultsRedirected > FaultsBefore, Binary.Caption + ': no fault was ' +
        'sent back: the thread did not fault in the payload, and the test exercises nothing');
      if Stopped then begin
        var Regs := Session.Debugger.GetRegisters;
        Check(Regs.Pc = SiteVA, Format('%s: stopped at $%x, not at the site $%x', [Binary.Caption, Regs.Pc, SiteVA]));
        Check(Regs.EFlags and ARITHMETIC_FLAGS = Pushed and ARITHMETIC_FLAGS, Format('%s: the site runs with flags ' +
          '$%x; the program''s are $%x, the payload''s $%x', [Binary.Caption, Regs.EFlags and ARITHMETIC_FLAGS,
          Pushed and ARITHMETIC_FLAGS, (Pushed xor ARITHMETIC_FLAGS) and ARITHMETIC_FLAGS]));
        Session.RemoveAddressBreakpoint(Bp.Id);
        Session.Pump;
      end;
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.OneShots_AreNeverArmedInsideACountingSpan;
// A one-shot asked for on the first byte of a counting site, or on a byte
// further in its span, is refused: on the site it would overwrite the patch's
// first byte, further in it would sit in bytes that do not run while the
// patch is in. Every other address asked for is armed, and the program
// computes the same.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\oneshots.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report), Binary.Caption + ': ' + Report.Note);
      var Base := Session.Debugger.ImageBase;
      var Sites := Counting(Session).CountingProbeSites(Base);
      var Wanted := TDictionary<Cardinal, Boolean>.Create;
      try
        for var Site in Sites do
          if Site.State = cssInstalled then begin
            Wanted.AddOrSetValue(Site.SiteRva, True);
            Wanted.AddOrSetValue(Site.SiteRva + 1, True);
          end;
        var Expected := Wanted.Count;
        // Line records no counting site took: a one-shot goes there.
        for var Site in ExecutedSites(Is64) do
          if not Wanted.ContainsKey(Site.Info.LineRva) and (Site.Info.State <> cssInstalled) then
            Wanted.AddOrSetValue(Site.Info.LineRva, True);
        var Patches: ICodePatchTarget;
        Assert.IsTrue(Supports(Session.Debugger, ICodePatchTarget, Patches), 'the engine has no ICodePatchTarget');
        var Request := Default(TCodePatchArmRequest);
        Request.ModuleBase := Base;
        Request.ResultKey  := ModuleKey(Binary);
        Request.Rvas       := Wanted.Keys.ToArray;
        var Outcome: TCodePatchArmOutcome;
        var Refusal: string;
        Assert.IsTrue(Patches.ArmOneShotProbes(Request, Outcome, Refusal), Binary.Caption + ': ' + Refusal);
        Check(Outcome.InsideCountingSpan = Expected, Format('%s: %d one-shot(s) refused inside a counting span, %d asked ' +
          'for there', [Binary.Caption, Outcome.InsideCountingSpan, Expected]));
        var InSpan := 0;
        for var Rva in Patches.ArmedProbes(Base) do
          for var Site in Sites do
            if (Site.State = cssInstalled) and (Rva >= Site.SiteRva) and (Rva < Site.SiteRva + Cardinal(Site.SpanLength)) then
              Inc(InSpan);
        Check(InSpan = 0, Format('%s: %d one-shot(s) armed inside a counting span', [Binary.Caption, InSpan]));
      finally
        Wanted.Free;
      end;
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Reference(Is64), ReadResults(Dir + '\oneshots.txt'), Difference), Binary.Caption + ': ' + Difference);
      Check(Counting(Session).CountingPatchStats.Lost = 0, Binary.Caption + ': counting sites were lost');
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.ThreadInsideAPayload_RegistersShowTheProgram_AndControlWritesAreRefused;
// A stop that leaves a thread inside a payload (past the pushf, with flags in
// the register that are not the program's) shows it where it stands for the
// program everywhere a user looks: frame 0 (pinned elsewhere), the register
// view -- program counter, stack pointer, flags from the stack -- and the
// session's register rows. A write of the program counter, the stack pointer
// or the flags there is refused; another register is written as always.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\regs.txt"');
    try
      var Site: TExecutedSite;
      var SiteVA, Trampoline: UInt64;
      var Tid: Cardinal;
      Assert.IsTrue(StopOnAJumpSite(Session, Is64, Site, SiteVA, Trampoline, Tid), Binary.Caption +
        ': did not stop on a jump site');
      var AtSite := Session.Debugger.GetRegisters;
      var Pushed: Cardinal;
      Assert.IsTrue(PutIntoPayload(Session, Tid, Trampoline + 1, Is64, Pushed, ARITHMETIC_FLAGS),
        Binary.Caption + ': the thread could not be moved');
      var Shown := Session.Debugger.GetRegisters;
      Check(Shown.Pc = SiteVA, Format('%s: the register view shows $%x, not the site $%x', [Binary.Caption, Shown.Pc,
        SiteVA]));
      Check(Shown.StackPtr = AtSite.StackPtr, Format('%s: the register view shows the stack pointer $%x, $%x at the ' +
        'site', [Binary.Caption, Shown.StackPtr, AtSite.StackPtr]));
      Check(Shown.EFlags and ARITHMETIC_FLAGS = Pushed and ARITHMETIC_FLAGS, Format('%s: the register view shows the ' +
        'flags $%x, the program''s are $%x', [Binary.Caption, Shown.EFlags and ARITHMETIC_FLAGS,
        Pushed and ARITHMETIC_FLAGS]));
      var PcName := 'eip';
      var GprName := 'eax';
      if Is64 then begin
        PcName := 'rip';
        GprName := 'rax';
      end;
      var RowPc: UInt64 := 0;
      var RowGpr: UInt64 := 0;
      for var Row in Session.GetRegisters do begin
        if SameText(Row.Name, PcName) then
          RowPc := Row.Value;
        if SameText(Row.Name, GprName) then
          RowGpr := Row.Value;
      end;
      Check(RowPc = SiteVA, Format('%s: the session''s %s row reads $%x, not the site $%x', [Binary.Caption, PcName,
        RowPc, SiteVA]));
      Check(not Session.SetRegister(PcName, SiteVA), Binary.Caption + ': a write of the program counter was accepted ' +
        'on a thread inside a payload');
      Check(not Session.SetInstructionPointer(SiteVA), Binary.Caption + ': a jump to a line was accepted on a thread ' +
        'inside a payload');
      Check(Session.SetRegister(GprName, RowGpr), Binary.Caption + ': a write of ' + GprName + ' was refused');
      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Reference(Is64), ReadResults(Dir + '\regs.txt'), Difference), Binary.Caption + ': ' + Difference);
    finally
      EndSession(Session);
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.Sampler_WithTheEnginesPcMapper_WalksAThreadInAPayloadFromItsSite;
// The sampler of increment 13 will be created from the engine's
// IStackSampleTarget; what it is to assign to its PcMapper is the engine's
// SamplePcMapper. With it, a sample of a thread inside a payload starts at the
// site; without it, at the trampoline address.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Session := Launch(Binary, '');
    try
      var Site: TExecutedSite;
      var SiteVA, Trampoline: UInt64;
      var Tid: Cardinal;
      Assert.IsTrue(StopOnAJumpSite(Session, Is64, Site, SiteVA, Trampoline, Tid), Binary.Caption +
        ': did not stop on a jump site');
      var Pushed: Cardinal;
      Assert.IsTrue(PutIntoPayload(Session, Tid, Trampoline + 1, Is64, Pushed, 0), Binary.Caption +
        ': the thread could not be moved');
      var Target: IStackSampleTarget;
      Assert.IsTrue(Supports(Session.Debugger, IStackSampleTarget, Target), 'the engine has no IStackSampleTarget');
      var Handle: THandle := 0;
      for var Ref in Target.SampleThreads do
        if Ref.ThreadId = Tid then
          Handle := Ref.Handle;
      var Reader: TSampleReadProc :=
        function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
        begin
          Result := Target.ReadProgramBytes(VA, Buf, Size);
        end;
      for var Mapped in [True, False] do begin
        var Table := TSampleModuleTable.Create(Target.SampleTargetIs64Bit, Reader);
        var Sampler := TStackSampler.Create(Target.SampleProcessHandle, Target.SampleTargetIs64Bit, Table);
        try
          Table.SyncModules(Target.SampleModules);
          if Mapped then
            Sampler.PcMapper := Target.SamplePcMapper;
          var Frames: array[0..63] of UInt64;
          var Shot: TSampleShot;
          var Sampled := Sampler.Sample(Sampler.DescribeThread(Tid, Handle), @Frames[0], 64, Shot);
          Check(Sampled and (Shot.Walk.Count > 0), Binary.Caption + ': no sample');
          if not (Sampled and (Shot.Walk.Count > 0)) then
            Continue;
          if Mapped then
            Check(Frames[0] = SiteVA, Format('%s: with the engine''s mapper frame 0 is $%x, not the site $%x',
              [Binary.Caption, Frames[0], SiteVA]))
          else
            Check(Frames[0] = Trampoline + 1, Format('%s: without a mapper frame 0 is $%x, not the payload address $%x: ' +
              'the mapper is not what makes the difference', [Binary.Caption, Frames[0], Trampoline + 1]));
        finally
          Sampler.Free;
          Table.Free;
        end;
      end;
    finally
      EndSession(Session);
    end;
  end;
  AssertNoProblems;
end;

{ 12. the $CC-entered form }

procedure TCountingProbeTests.Entered_LinesNoPatchFits_AreCountedAsTheProgramCountsThem;
// With the $CC-entered form allowed, every confirmed record has a counting
// form. The lines marked {COUNT:n} -- a statement too short for a jump, and a
// call through a register that is stepped in place -- count exactly what the
// program's own counter says, and so does every Tick line; the program
// computes what it computes alone.
begin
  var Ticks := TickLines;
  var Marked := CountLines;
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Ref := Reference(Is64);
    var Sample := TSampleFile.Create(Binary.Exe);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var Session := Launch(Binary, '-out "' + Dir + '\entered.txt"');
    try
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, False, True),
        Binary.Caption + ': ' + Report.Note);
      Check(Report.Forms[cfNone] = 0, Format('%s: %d confirmed record(s) without a form although the $CC-entered ' +
        'form is allowed', [Binary.Caption, Report.Forms[cfNone]]));
      Check(Report.CountingOutcome.Installed[cfEntered] > 0, Binary.Caption + ': no $CC-entered site installed: ' +
        DescribeOutcome(Report));
      var Sites := Counting(Session).CountingProbeSites(Session.Debugger.ImageBase);
      var InPlace := 0;
      var Copied := 0;
      for var Mark in Marked do
        for var Rva in Sample.RvasOfLine(Mark.Key) do begin
          var Site: TCountingSiteInfo;
          if not SiteOfLine(Sites, Rva, Site) then begin
            Check(False, Format('%s: line %d has no counting site', [Binary.Caption, Mark.Key]));
            Continue;
          end;
          Check(Site.Form = cfEntered, Format('%s: line %d got the form %s, not the $CC-entered one: the fixture does ' +
            'not exercise it', [Binary.Caption, Mark.Key, CountingFormName(Site.Form)]));
          if Site.InPlace then
            Inc(InPlace)
          else
            Inc(Copied);
        end;
      Check((InPlace > 0) and (Copied > 0), Format('%s: %d marked site(s) stepped in place, %d copied: both kinds ' +
        'must be exercised', [Binary.Caption, InPlace, Copied]));

      Check(RunToTheEnd(Session), Binary.Caption + ': the program did not end normally: ' + HowItEnded);
      var Difference: string;
      Check(SameResults(Ref, ReadResults(Dir + '\entered.txt'), Difference), Binary.Caption + ': ' + Difference);
      var Counts := Session.LineProbes.Counts(ExtractFileName(Binary.Exe));
      for var Mark in Marked do begin
        var Rvas := Sample.RvasOfLine(Mark.Key);
        if Length(Rvas) = 0 then
          Continue;
        var Got := LineCount(Counts, Rvas);
        Check(Got = UInt64(Ref.Ticks[Mark.Value]), Format('%s: line %d counted %d, the program ran it %d time(s)',
          [Binary.Caption, Mark.Key, Got, Ref.Ticks[Mark.Value]]));
      end;
      var Compared := 0;
      for var Index := 0 to MAX_TICK do begin
        if (Ticks[Index] = 0) or (Ref.Ticks[Index] = 0) then
          Continue;
        var Rvas := Sample.RvasOfLine(Ticks[Index]);
        if not AllInstalled(Sites, Rvas) then
          Continue;
        Inc(Compared);
        var Got := LineCount(Counts, Rvas);
        Check(Got = UInt64(Ref.Ticks[Index]), Format('%s: line %d (Tick(%d)) counted %d, the program ran it %d time(s)',
          [Binary.Caption, Ticks[Index], Index, Got, Ref.Ticks[Index]]));
      end;
      Check(Compared >= 20, Format('%s: only %d Tick lines carried a probe on every record', [Binary.Caption, Compared]));
      var Stats := Counting(Session).CountingPatchStats;
      Check(Stats.EnteredPasses > 0, Binary.Caption + ': no pass through a $CC-entered site was counted');
    finally
      EndSession(Session);
      Sample.Free;
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.Entered_BreakpointOnASite_InBothOrders_BothOwnersGetEveryPass;
// A breakpoint on a $CC-entered site is on top of it: its hit is its own, and
// the thread is counted when it runs on (its re-arm single step executes the
// site's $CC). On the copied site and on the one stepped in place, the
// breakpoint planted after the site and before it: it stops at every pass, the
// line counts every pass, and the program computes the same.
begin
  var Marked := CountLines;
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Ref := Reference(Is64);
    var Sample := TSampleFile.Create(Binary.Exe);
    try
      for var Mark in Marked do
        for var BreakpointFirst in [False, True] do begin
          var Rvas := Sample.RvasOfLine(Mark.Key);
          if Length(Rvas) <> 1 then
            Continue;
          var Caption := Format('%s, line %d, breakpoint %s', [Binary.Caption, Mark.Key,
            IfThen(BreakpointFirst, 'first', 'second')]);
          var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
          var Session := Launch(Binary, '-out "' + Dir + '\bp.txt"');
          try
            var SiteVA := Session.Debugger.ImageBase + Rvas[0];
            var Bp := Default(TSessionBreakpoint);
            if BreakpointFirst then begin
              Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
              Session.Pump;
            end;
            var Report: TLineProbeReport;
            Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, False, True),
              Caption + ': ' + Report.Note);
            if not BreakpointFirst then begin
              Bp := Session.SetAddressBreakpoint(SiteVA, '', '', '');
              Session.Pump;
            end;
            var Site: TCountingSiteInfo;
            Check(SiteOfLine(Counting(Session).CountingProbeSites(Session.Debugger.ImageBase), Rvas[0], Site) and
              (Site.Form = cfEntered), Caption + ': no $CC-entered site under the breakpoint');
            var Stops := 0;
            while RunToNextStop(Session) do begin
              var Frames := Session.GetCallStack;
              if (Length(Frames) > 0) and (Frames[0].IP = SiteVA) then
                Inc(Stops);
              if Stops > 1000 then
                Break;
            end;
            Check(Session.HasExited and GWatch.Exited and (GWatch.Code = 0), Caption + ': the program did not end ' +
              'normally: ' + HowItEnded);
            Check(Stops = Ref.Ticks[Mark.Value], Format('%s: %d stop(s) on the site, the line ran %d time(s)', [Caption,
              Stops, Ref.Ticks[Mark.Value]]));
            var Got := LineCount(Session.LineProbes.Counts(ExtractFileName(Binary.Exe)), Rvas);
            Check(Got = UInt64(Ref.Ticks[Mark.Value]), Format('%s: the line counted %d, it ran %d time(s)', [Caption, Got,
              Ref.Ticks[Mark.Value]]));
            var Difference: string;
            Check(SameResults(Ref, ReadResults(Dir + '\bp.txt'), Difference), Caption + ': ' + Difference);
          finally
            EndSession(Session);
            DeleteTempDirWithRetry(Dir);
          end;
        end;
    finally
      Sample.Free;
    end;
  end;
  AssertNoProblems;
end;

// The lines a sequence of steps lands on from a breakpoint on Line, with
// counting probes that include the $CC-entered form, or with none.
function StepLinesEntered(const Binary: TSampleBinary; Line: Integer; WithProbes, Into: Boolean; Steps: Integer): string;
begin
  Result := '';
  var Session := Launch(Binary, '');
  try
    if WithProbes then begin
      var Report: TLineProbeReport;
      Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, False, True),
        Binary.Caption + ': ' + Report.Note);
    end;
    var Specs: TArray<TBpLineSpec>;
    SetLength(Specs, 1);
    Specs[0] := Default(TBpLineSpec);
    Specs[0].Line := Line;
    Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
    Session.Pump;
    if not RunToNextStop(Session) then
      Exit('(the breakpoint did not stop)');
    Session.SetBreakpoints(SAMPLE_SOURCE, nil);
    Session.Pump;
    for var Step := 1 to Steps do begin
      var FnName, SrcFile: string;
      var Current := 0;
      Session.GetCurrentLocation(FnName, SrcFile, Current);
      Result := Result + Current.ToString + ' ';
      if Into then
        Session.StepInto
      else
        Session.StepOver;
      PumpUntilStoppedOrExited(Session);
      if Session.State <> dsStopped then
        Exit(Result + '(no stop)');
    end;
  finally
    EndSession(Session);
  end;
end;

procedure TCountingProbeTests.Entered_Steps_AcrossEnteredSites_LandWhereTheyLandWithoutThem;
// From the call of ShortLines in the first half: step into goes through the
// short lines (copied $CC-entered sites) and, after them, into the routine
// whose call through a register is stepped in place; step over passes both
// calls. The landings are the plain engine's.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Line := LineContaining('  ShortLines;');
    for var Into in [False, True] do begin
      // Step over leaves the first half after a dozen steps and the program
      // ends soon after: eight of them stay inside it.
      var Steps := 8;
      if Into then
        Steps := 16;
      var Plain := StepLinesEntered(Binary, Line, False, Into, Steps);
      var Probed := StepLinesEntered(Binary, Line, True, Into, Steps);
      Check(Plain = Probed, Format('%s: step %s from line %d: without probes %s, with %s',
        [Binary.Caption, IfThen(Into, 'into', 'over'), Line, Plain, Probed]));
      Check(not Plain.Contains('('), Format('%s: the plain sequence is not a sequence: %s', [Binary.Caption, Plain]));
    end;
  end;
  AssertNoProblems;
end;

procedure TCountingProbeTests.Entered_Detach_TheProgramRunsOnAndComputesTheSame;
// Attached and armed with the $CC-entered form; the program stops before its
// wait, the detach takes every site back -- the $CC bytes included -- and the
// second half runs with nobody attached, through lines that carried them.
begin
  for var Is64 in [False, True] do begin
    var Binary := SampleBinary(Is64);
    var Dir := MakeTestScratchDir(SCRATCH_PREFIX);
    var RefExit: DWORD;
    Assert.IsTrue(RunUndebugged(Binary, '-wait-detach -out "' + Dir + '\ref.txt"', RefExit) and (RefExit = 0),
      Binary.Caption + ': the undebugged run with -wait-detach did not end normally');
    var Ref := ReadResults(Dir + '\ref.txt');
    var Process: TWaitingProcess;
    Assert.IsTrue(Process.Start(Binary, '-wait-detach -out "' + Dir + '\detached.txt"'), Binary.Caption +
      ': CreateProcess failed');
    try
      var Session := TDebugSession.Create;
      try
        GWatch.Reset;
        Session.OnSessionExited := GWatch.HandleExit;
        var Opts := Default(TAttachOptions);
        Opts.ProgramPath := Binary.Exe;
        Opts.MapPath     := Binary.Map;
        Opts.RsmPath     := Binary.Rsm;
        Opts.SourceRoot  := Binary.SourceRoot;
        Opts.ExceptionFilters    := Default(TExceptionFilters);
        Opts.ExceptionFiltersSet := True;
        Session.Attach(Process.Info.dwProcessId, False, Opts);
        var Deadline := GetTickCount64 + 150;
        while GetTickCount64 < Deadline do
          Session.Pump;
        var Report: TLineProbeReport;
        Assert.IsTrue(ArmCounting(Session, ExtractFileName(Binary.Exe), Report, False, True, True),
          Binary.Caption + ': ' + Report.Note);
        Check(Report.CountingOutcome.Installed[cfEntered] > 0, Binary.Caption + ': no $CC-entered site installed');
        var Specs: TArray<TBpLineSpec>;
        SetLength(Specs, 1);
        Specs[0] := Default(TBpLineSpec);
        Specs[0].Line := LineContaining('{BP:CS_BEFORE_DETACH}');
        Session.SetBreakpoints(SAMPLE_SOURCE, Specs);
        PumpUntilStoppedOrExited(Session);
        Check(Session.State = dsStopped, Binary.Caption + ': did not stop before the wait: ' + HowItEnded);
        Check(Counting(Session).CountingPatchStats.EnteredPasses > 0, Binary.Caption +
          ': no $CC-entered site was passed before the detach');
        Session.SetBreakpoints(SAMPLE_SOURCE, nil);
        Session.Pump;
        Session.Detach;
      finally
        Session.Free;
      end;
      var ExitCode: DWORD;
      var Ended := Process.WaitForTheEnd(ExitCode);
      Check(Ended and (ExitCode = 0), Format('%s: the detached program ended %s with code %d',
        [Binary.Caption, IfThen(Ended, 'normally', 'not at all'), Integer(ExitCode)]));
      var Difference: string;
      Check(SameResults(Ref, ReadResults(Dir + '\detached.txt'), Difference), Binary.Caption + ': ' + Difference);
    finally
      Process.Close;
      DeleteTempDirWithRetry(Dir);
    end;
  end;
  AssertNoProblems;
end;

initialization
  GWatch := TSessionWatch.Create;
  TDUnitX.RegisterTestFixture(TCountingProbeTests);

finalization
  GWatch.Free;

end.
