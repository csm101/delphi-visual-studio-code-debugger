program SampleWalkCost;

// What one stack sample costs with the sampling walkers, and whether they are
// right (DebuggerCore\SampleWalk.pas; docs/PROFILER_COVERAGE_PLAN.md,
// increment 12). The target runs under TDebugSession, as it will when it is
// profiled; the walkers themselves use only handles.
//
//   -compare   runs the target from stop to stop and, at each, walks every
//              thread twice: with the sampling walker (suspend, context, one
//              read of the stack, walk) and with the engine's own stop-time
//              walk (dbghelp's StackWalk64 on x64; the frame chain, its
//              recovery passes and dbghelp on x86). Frame by frame.
//   -cost      lets the target run and samples its busiest thread: where the
//              time of a sample goes (suspend, context, copy, resume, walk),
//              how the walks end, how much stack was in use and how much of
//              it the walk needed. With -verify each sample is also compared
//              with the engine's walk of the same suspended thread.
//   -frames    at one stop: the cost of a walk against the depth of the stack,
//              beside the engine's walk of the same stack.
//   -survey    at one stop: what the unwind information of each loaded module
//              uses (x64).
//   -paths     no process at all: a 32-bit image is read as a file, and for
//              the address after each direct call in it the code is followed
//              to a `ret` the way the x86 walker does. How often that works
//              is how often a frame is unwound from its code rather than from
//              its saved-EBP link.
//
// Usage:
//   SampleWalkCost -compare [-maxframes <n>] [-stops <n>] [-show <n>] [-stopped]
//                  <exe> <source file> <MARKER[,MARKER...]|all> [args...]
//   SampleWalkCost -cost [-n <samples>] [-copy <bytes>] [-maxframes <n>] [-nativesuspend] [-verify] [-show <n>]
//                  [-expect <name part>] <exe> <source file> <MARKER> [args...]
//   SampleWalkCost -frames [-n <walks>] [-rounds <r>] [-maxframes <n>] <exe> <source file> <MARKER> [args...]
//   SampleWalkCost -survey <exe> <source file> <MARKER> [args...]
//   SampleWalkCost -paths [-limit <n>] <32-bit exe or bpl>
//
// A marker is the text of a {BP:MARKER} comment in the source file; `all` means
// every marker in it. -stopped walks only the thread that stopped; -show
// prints that many disagreements (or samples) in full; -expect counts the
// samples whose stack names a routine containing the text.
//
// Examples (fixture built by DebuggerTests\build_samplewalk_fixture.bat):
//   SampleWalkCost -compare ..\..\..\DebuggerTests\TestTarget\Win64\Debug\SampleWalkSample.exe
//       ..\..\..\DebuggerTests\TestTarget\SampleWalkSample.dpr all
//   SampleWalkCost -cost -n 20000 <exe> <source> SW_SPIN_READY -spin leaf -depth 30
//
// 64-bit tool; the target may be 32-bit or 64-bit.

{$APPTYPE CONSOLE}

uses
  Winapi.Windows,
  System.SysUtils,
  System.Classes,
  System.Math,
  System.Generics.Collections,
  DebugInfoTypes,
  DebugTarget,
  DebugSessionTypes,
  DebugSession,
  PeImageFile,
  SampleWalk;

const
  STOP_TIMEOUT_MS = 60000;

var
  GQpcFrequency: Int64;

function TicksToUs(Ticks: Int64): Double; inline;
begin
  Result := Ticks * 1e6 / GQpcFrequency;
end;

function QpcNow: Int64; inline;
begin
  QueryPerformanceCounter(Result);
end;

function MedianOf(Values: TArray<Double>): Double;
begin
  if Length(Values) = 0 then
    Exit(0);
  TArray.Sort<Double>(Values);
  Result := Values[High(Values) div 2];
end;

function PercentileOf(Values: TArray<Double>; Percent: Integer): Double;
begin
  if Length(Values) = 0 then
    Exit(0);
  TArray.Sort<Double>(Values);
  Result := Values[(High(Values) * Percent) div 100];
end;

{ ------------------------------------------------------------- arguments -- }

type
  TArguments = class
  private
    FOptions:    TDictionary<string, string>;
    FPositional: TList<string>;
  public
    constructor Create(const WithValue, Flags: array of string);
    destructor Destroy; override;
    function Has(const Name: string): Boolean;
    function IntOf(const Name: string; Default: Integer): Integer;
    function TextOf(const Name: string): string;
    function Positional(Index: Integer): string;
    function Rest(FromIndex: Integer): string;
    function PositionalCount: Integer;
  end;

function IsOneOf(const Value: string; const List: array of string): Boolean;
begin
  for var Item in List do
    if SameText(Item, Value) then
      Exit(True);
  Result := False;
end;

// Options are read up to the first argument that is not one; everything from
// there on is positional, so that the target's own switches are left alone.
constructor TArguments.Create(const WithValue, Flags: array of string);
begin
  inherited Create;
  FOptions    := TDictionary<string, string>.Create;
  FPositional := TList<string>.Create;
  var Index := 2;
  while Index <= ParamCount do begin
    var Name := ParamStr(Index);
    if IsOneOf(Name, Flags) then
      FOptions.AddOrSetValue(LowerCase(Name), '1')
    else if IsOneOf(Name, WithValue) and (Index < ParamCount) then begin
      Inc(Index);
      FOptions.AddOrSetValue(LowerCase(Name), ParamStr(Index));
    end
    else
      Break;
    Inc(Index);
  end;
  for var I := Index to ParamCount do
    FPositional.Add(ParamStr(I));
end;

destructor TArguments.Destroy;
begin
  FOptions.Free;
  FPositional.Free;
  inherited;
end;

function TArguments.Has(const Name: string): Boolean;
begin
  Result := FOptions.ContainsKey(LowerCase(Name));
end;

function TArguments.IntOf(const Name: string; Default: Integer): Integer;
begin
  Result := StrToIntDef(TextOf(Name), Default);
end;

function TArguments.TextOf(const Name: string): string;
begin
  if not FOptions.TryGetValue(LowerCase(Name), Result) then
    Result := '';
end;

function TArguments.Positional(Index: Integer): string;
begin
  Result := '';
  if Index < FPositional.Count then
    Result := FPositional[Index];
end;

function TArguments.PositionalCount: Integer;
begin
  Result := FPositional.Count;
end;

function TArguments.Rest(FromIndex: Integer): string;
begin
  Result := '';
  for var I := FromIndex to FPositional.Count - 1 do begin
    var Item := FPositional[I];
    if Item.Contains(' ') then
      Item := '"' + Item + '"';
    Result := Result + Item + ' ';
  end;
  Result := Result.Trim;
end;

{ ------------------------------------------------------------ the target -- }

type
  // The target under a debug session, and the sampling side beside it.
  TProbe = class
  private
    FSession: TDebugSession;
    FTarget:  IStackSampleTarget;
    FTable:   TSampleModuleTable;
    FSampler: TStackSampler;
    FSource:  string;
    function MarkerLines(const Markers: string): TArray<Integer>;
  public
    constructor Create(const Exe, Source, Markers, Args: string);
    destructor Destroy; override;
    function RunToNextStop: Boolean;
    procedure PumpFor(Milliseconds: Cardinal);
    procedure SyncModules;
    function NameOf(VA: UInt64): string;
    function BusiestThread(WindowMs: Cardinal): TSampleThreadRef;
    property Session: TDebugSession read FSession;
    property Target: IStackSampleTarget read FTarget;
    property Table: TSampleModuleTable read FTable;
    property Sampler: TStackSampler read FSampler;
  end;

function TProbe.MarkerLines(const Markers: string): TArray<Integer>;
begin
  Result := nil;
  var Wanted := Markers.Split([',']);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(FSource);
    for var I := 0 to Lines.Count - 1 do begin
      var Open := Lines[I].IndexOf('{BP:');
      if Open < 0 then
        Continue;
      var Close := Lines[I].IndexOf('}', Open);
      if Close < 0 then
        Continue;
      var Marker := Lines[I].Substring(Open + 4, Close - Open - 4);
      if SameText(Markers, 'all') or IsOneOf(Marker, Wanted) then
        Result := Result + [I + 1];
    end;
  finally
    Lines.Free;
  end;
  if Length(Result) = 0 then
    raise Exception.CreateFmt('no {BP:...} marker of "%s" found in %s', [Markers, FSource]);
end;

constructor TProbe.Create(const Exe, Source, Markers, Args: string);
begin
  inherited Create;
  FSource  := ExpandFileName(Source);
  FSession := TDebugSession.Create;
  var Launch := Default(TLaunchOptions);
  Launch.ExePath    := ExpandFileName(Exe);
  Launch.SourceRoot := ExtractFileDir(FSource);
  Launch.Args       := Args;
  // The fixtures raise on purpose; nothing here wants to stop on that.
  Launch.ExceptionFilters    := Default(TExceptionFilters);
  Launch.ExceptionFiltersSet := True;
  if FileExists(ChangeFileExt(Launch.ExePath, '.map')) then
    Launch.MapPath := ChangeFileExt(Launch.ExePath, '.map');
  if FileExists(ChangeFileExt(Launch.ExePath, '.rsm')) then
    Launch.RsmPath := ChangeFileExt(Launch.ExePath, '.rsm');
  if not FSession.Launch(Launch) then
    raise Exception.Create('launch failed: ' + Launch.ExePath);

  var Specs: TArray<TBpLineSpec> := nil;
  for var Line in MarkerLines(Markers) do begin
    var Spec := Default(TBpLineSpec);
    Spec.Line := Line;
    Specs := Specs + [Spec];
  end;
  FSession.SetBreakpoints(ExtractFileName(FSource), Specs);

  if not Supports(FSession.Debugger, IStackSampleTarget, FTarget) then
    raise Exception.Create('the engine does not implement IStackSampleTarget');
end;

destructor TProbe.Destroy;
begin
  FSampler.Free;
  FTable.Free;
  FTarget := nil;
  if (FSession <> nil) and not FSession.HasExited then
    FSession.Terminate;
  FSession.Free;
  inherited;
end;

function TProbe.RunToNextStop: Boolean;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  if FSession.State = dsStopped then begin
    FSession.ContinueExecution;
    // The state may still read dsStopped until the pump has run once.
    while (FSession.State = dsStopped) and (not FSession.HasExited) and (GetTickCount64 < Deadline) do
      FSession.Pump;
  end;
  while (FSession.State <> dsStopped) and (not FSession.HasExited) and (GetTickCount64 < Deadline) do
    FSession.Pump;
  Result := (not FSession.HasExited) and (FSession.State = dsStopped);
end;

procedure TProbe.PumpFor(Milliseconds: Cardinal);
begin
  var Deadline := GetTickCount64 + Milliseconds;
  while (not FSession.HasExited) and (GetTickCount64 < Deadline) do
    FSession.Pump;
end;

// The table and the sampler exist from the first stop on: the process handle
// and the bitness are known then.
procedure TProbe.SyncModules;
begin
  if FTable = nil then begin
    var Reader: TSampleReadProc :=
      function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
      begin
        Result := FTarget.ReadProgramBytes(VA, Buf, Size);
      end;
    FTable   := TSampleModuleTable.Create(FTarget.SampleTargetIs64Bit, Reader);
    FSampler := TStackSampler.Create(FTarget.SampleProcessHandle, FTarget.SampleTargetIs64Bit, FTable);
    FSampler.PcMapper := FTarget.SamplePcMapper;
  end;
  FTable.SyncModules(FTarget.SampleModules);
end;

function TProbe.NameOf(VA: UInt64): string;
begin
  var Info: TSampleModuleInfo;
  var Module: string := '?';
  if FTable.TryGetModule(VA, Info) then begin
    Module := Info.Name;
    if Module = '' then
      Module := 'exe';
  end;
  var Name: string;
  if FSession.DebugInfo.RvaToFunctionName(FSession.Debugger.VAToRva(VA), Name) and (Name <> '') then
    Exit(Format('%s!%s (rva $%x)', [Module, Name, VA - Info.Base]));
  Result := Format('%s+$%x', [Module, VA - Info.Base]);
end;

function TProbe.BusiestThread(WindowMs: Cardinal): TSampleThreadRef;
begin
  Result := Default(TSampleThreadRef);
  var Before := TDictionary<Cardinal, UInt64>.Create;
  try
    var Threads := FTarget.SampleThreads;
    for var Thread in Threads do begin
      var Cycles: UInt64 := 0;
      if QueryThreadCycleTime(Thread.Handle, Cycles) then
        Before.AddOrSetValue(Thread.ThreadId, Cycles);
    end;
    PumpFor(WindowMs);
    var Best: UInt64 := 0;
    for var Thread in Threads do begin
      var Cycles: UInt64 := 0;
      var Earlier: UInt64;
      if (not QueryThreadCycleTime(Thread.Handle, Cycles)) or not Before.TryGetValue(Thread.ThreadId, Earlier) then
        Continue;
      if Cycles - Earlier > Best then begin
        Best := Cycles - Earlier;
        Result := Thread;
      end;
    end;
  finally
    Before.Free;
  end;
  if Result.Handle = 0 then
    raise Exception.Create('no thread of the target consumed any processor time');
end;

function OpenProbe(Arguments: TArguments): TProbe;
begin
  if Arguments.PositionalCount < 3 then
    raise Exception.Create('expected <exe> <source file> <MARKER[,MARKER...]> [args...]');
  Result := TProbe.Create(Arguments.Positional(0), Arguments.Positional(1), Arguments.Positional(2),
    Arguments.Rest(3));
  Writeln('target  : ', ExpandFileName(Arguments.Positional(0)));
  Writeln('args    : ', Arguments.Rest(3));
end;

function BitnessOf(Probe: TProbe): string;
begin
  Result := 'x86 (WOW64)';
  if Probe.Target.SampleTargetIs64Bit then
    Result := 'x64';
end;

procedure PrintStack(Probe: TProbe; const Caption: string; const Frames: TArray<UInt64>;
  const Origins: TArray<string>; MarkFrom: Integer);
begin
  Writeln('    ', Caption, ' (', Length(Frames), ' frames)');
  for var I := 0 to High(Frames) do begin
    var Mark: string := ' ';
    if I >= MarkFrom then
      Mark := '*';
    var Origin: string := '';
    if I < Length(Origins) then
      Origin := '  [' + Origins[I] + ']';
    Writeln(Format('     %s#%-3d %s  %s%s', [Mark, I, IntToHex(Frames[I], 12), Probe.NameOf(Frames[I]), Origin]));
  end;
end;

function CommonPrefix(const A, B: TArray<UInt64>): Integer;
begin
  Result := 0;
  while (Result < Length(A)) and (Result < Length(B)) and (A[Result] = B[Result]) do
    Inc(Result);
end;

{ -------------------------------------------------------------- -compare -- }

// -toponly: the code path only for the top frame; -barechain: not at all. What
// the x86 walk loses without each.
procedure ApplyRuleSwitches(Probe: TProbe; Arguments: TArguments);
begin
  var Rules := Probe.Table.Rules;
  if Arguments.Has('-toponly') then
    Exclude(Rules, swrCodePathBelowTop);
  if Arguments.Has('-barechain') then
    Exclude(Rules, swrCodePath);
  Probe.Table.Rules := Rules;
end;

type
  TCompareTotals = record
    Stops, Walks, Identical, NewShorter, NewLonger, Differ, Failed: Integer;
    FramesNew, FramesReference, FramesAgreed: Int64;
    Endings: array[TSampleWalkEnd] of Integer;
    TopRules: array[TSampleTopRule] of Integer;
    MaxStackInUse, MaxStackNeeded: UInt64;
    FramesByCode, FramesByChain: Int64;
  end;

procedure CompareThread(Probe: TProbe; const Ref: TSampleThreadRef; MaxFrames: Integer; var Shown: Integer;
  ShowLimit: Integer; var Totals: TCompareTotals);
begin
  var Thread := Probe.Sampler.DescribeThread(Ref.ThreadId, Ref.Handle);
  var Frames: TArray<UInt64>;
  SetLength(Frames, MaxFrames);
  var Shot: TSampleShot;
  Inc(Totals.Walks);
  if not Probe.Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot) then begin
    Inc(Totals.Failed);
    Exit;
  end;
  SetLength(Frames, Shot.Walk.Count);
  var Origins: TArray<string>;
  var Reference := Probe.Target.ReferenceWalk(Ref.Handle, MaxFrames, Origins);

  Inc(Totals.Endings[Shot.Walk.Ending]);
  Inc(Totals.TopRules[Shot.Walk.TopRule]);
  Inc(Totals.FramesNew, Length(Frames));
  Inc(Totals.FramesReference, Length(Reference));
  Inc(Totals.FramesByCode, Shot.Walk.FramesByCode);
  Inc(Totals.FramesByChain, Shot.Walk.FramesByChain);
  Totals.MaxStackInUse  := Max(Totals.MaxStackInUse, Shot.StackInUse);
  Totals.MaxStackNeeded := Max(Totals.MaxStackNeeded, Shot.Walk.StackBytesNeeded);
  var Same := CommonPrefix(Frames, Reference);
  Inc(Totals.FramesAgreed, Same);

  var Verdict: string;
  if (Same = Length(Frames)) and (Same = Length(Reference)) then begin
    Inc(Totals.Identical);
    Exit;
  end
  else if Same = Length(Frames) then begin
    Inc(Totals.NewShorter);
    Verdict := 'the sampling walk stops earlier';
  end
  else if Same = Length(Reference) then begin
    Inc(Totals.NewLonger);
    Verdict := 'the sampling walk goes further';
  end
  else begin
    Inc(Totals.Differ);
    Verdict := Format('the two differ from frame %d', [Same]);
  end;
  if Shown >= ShowLimit then
    Exit;
  Inc(Shown);
  Writeln(Format('  stop %d, thread %d: %s (ending %s, top rule %s)', [Totals.Stops, Ref.ThreadId, Verdict,
    SampleWalkEndName(Shot.Walk.Ending), SampleTopRuleName(Shot.Walk.TopRule)]));
  PrintStack(Probe, 'sampling walker', Frames, nil, Same);
  PrintStack(Probe, 'engine walk', Reference, Origins, Same);
end;

// -dump: what the sampling walker sees at a stop, once per source line.
procedure DumpStoppedThread(Probe: TProbe; const Ref: TSampleThreadRef; MaxFrames: Integer; Dumped: TList<Integer>);
begin
  var FunctionName, SourceFile: string;
  var Line := 0;
  Probe.Session.GetCurrentLocation(FunctionName, SourceFile, Line);
  if Dumped.Contains(Line) then
    Exit;
  Dumped.Add(Line);
  var Thread := Probe.Sampler.DescribeThread(Ref.ThreadId, Ref.Handle);
  var Frames: TArray<UInt64>;
  SetLength(Frames, MaxFrames);
  var Shot: TSampleShot;
  if not Probe.Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot) then
    Exit;
  SetLength(Frames, Shot.Walk.Count);
  PrintStack(Probe, Format('stopped at %s:%d in %s (ending %s, top rule %s)', [ExtractFileName(SourceFile), Line,
    FunctionName, SampleWalkEndName(Shot.Walk.Ending), SampleTopRuleName(Shot.Walk.TopRule)]), Frames, nil, MaxInt);
end;

procedure RunCompare;
begin
  var Arguments := TArguments.Create(['-maxframes', '-stops', '-show'], ['-stopped', '-toponly', '-barechain', '-dump']);
  try
    Writeln('SampleWalkCost -compare');
    var Probe := OpenProbe(Arguments);
    try
      var MaxFrames := Arguments.IntOf('-maxframes', 512);
      var MaxStops  := Arguments.IntOf('-stops', 200);
      var ShowLimit := Arguments.IntOf('-show', 10);
      var Totals := Default(TCompareTotals);
      var Shown := 0;
      var Dumped := TList<Integer>.Create;
      while (Totals.Stops < MaxStops) and Probe.RunToNextStop do begin
        Inc(Totals.Stops);
        Probe.SyncModules;
        ApplyRuleSwitches(Probe, Arguments);
        var StoppedId := Probe.Session.GetStoppedThreadId;
        for var Ref in Probe.Target.SampleThreads do begin
          if (not Arguments.Has('-stopped')) or (Ref.ThreadId = StoppedId) then
            CompareThread(Probe, Ref, MaxFrames, Shown, ShowLimit, Totals);
          if Arguments.Has('-dump') and (Ref.ThreadId = StoppedId) then
            DumpStoppedThread(Probe, Ref, MaxFrames, Dumped);
        end;
      end;
      Dumped.Free;
      Writeln('bitness : ', BitnessOf(Probe));
      Writeln(Format('stops %d, walks %d (%d could not be captured)', [Totals.Stops, Totals.Walks, Totals.Failed]));
      Writeln(Format('frames: sampling walker %d, engine walk %d, the same up to the first difference %d',
        [Totals.FramesNew, Totals.FramesReference, Totals.FramesAgreed]));
      Writeln(Format('walks : identical %d, sampling stops earlier %d, sampling goes further %d, differ %d',
        [Totals.Identical, Totals.NewShorter, Totals.NewLonger, Totals.Differ]));
      Write('endings:');
      for var Ending := Low(TSampleWalkEnd) to High(TSampleWalkEnd) do
        if Totals.Endings[Ending] > 0 then
          Write(Format(' %s=%d', [SampleWalkEndName(Ending), Totals.Endings[Ending]]));
      Writeln;
      if not Probe.Target.SampleTargetIs64Bit then begin
        Write('top rule:');
        for var Rule := Low(TSampleTopRule) to High(TSampleTopRule) do
          if Totals.TopRules[Rule] > 0 then
            Write(Format(' %s=%d', [SampleTopRuleName(Rule), Totals.TopRules[Rule]]));
        Writeln;
      end;
      Writeln(Format('stack : at most %d bytes in use, at most %d of them needed by a walk',
        [Totals.MaxStackInUse, Totals.MaxStackNeeded]));
      var Stats := Probe.Table.Stats;
      Writeln(Format('reads : %d image pages, %d function tables, %d stack words beyond the copy',
        [Stats.PageReads, Stats.FunctionTableReads, Stats.BeyondCopyReads]));
      Writeln(Format('x64   : frames unwound by an epilogue %d, as a leaf %d, through chained information %d, through a ' +
        'machine frame %d, with version 2 information %d', [Stats.EpilogueUnwinds, Stats.LeafUnwinds,
        Stats.ChainedUnwinds, Stats.MachineFrames, Stats.Version2Unwinds]));
      Writeln(Format('x86   : %d code paths followed, %d of them to no ret', [Stats.CodePathsFollowed,
        Stats.CodePathsUndecided]));
      Writeln(Format('x86   : %d frames found by the code of their callee, %d by a saved-EBP link',
        [Totals.FramesByCode, Totals.FramesByChain]));
    finally
      Probe.Free;
    end;
  finally
    Arguments.Free;
  end;
end;

{ ----------------------------------------------------------------- -cost -- }

procedure RunCost;
begin
  var Arguments := TArguments.Create(['-n', '-copy', '-maxframes', '-show', '-expect'],
    ['-nativesuspend', '-verify', '-toponly', '-barechain']);
  try
    Writeln('SampleWalkCost -cost');
    var Probe := OpenProbe(Arguments);
    try
      if not Probe.RunToNextStop then
        raise Exception.Create('the target did not stop at the marker');
      Probe.SyncModules;
      ApplyRuleSwitches(Probe, Arguments);
      Probe.Session.SetBreakpoints(ExtractFileName(ExpandFileName(Arguments.Positional(1))), nil);
      Probe.Session.ContinueExecution;
      var Busiest := Probe.BusiestThread(200);
      var Thread := Probe.Sampler.DescribeThread(Busiest.ThreadId, Busiest.Handle);
      Probe.Sampler.StackCopyBytes  := NativeUInt(Arguments.IntOf('-copy', SAMPLE_DEFAULT_STACK_COPY));
      Probe.Sampler.UseWow64Suspend := not Arguments.Has('-nativesuspend');

      var Count     := Arguments.IntOf('-n', 10000);
      var MaxFrames := Arguments.IntOf('-maxframes', 512);
      var ShowLimit := Arguments.IntOf('-show', 0);
      var Expect    := Arguments.TextOf('-expect');
      var Verify    := Arguments.Has('-verify');
      var Frames: TArray<UInt64>;
      SetLength(Frames, MaxFrames);
      var Suspend, Context, Copy, Resume, Walk, Total, Depth, InUse, Needed: TArray<Double>;
      var Endings: array[TSampleWalkEnd] of Integer;
      var TopRules: array[TSampleTopRule] of Integer;
      FillChar(Endings, SizeOf(Endings), 0);
      FillChar(TopRules, SizeOf(TopRules), 0);
      var Taken := 0;
      var Failed := 0;
      var Expected := 0;
      var Identical := 0;
      var Verified := 0;
      var Shown := 0;
      var Unnamed := TDictionary<string, Integer>.Create;
      var ReadsBefore := Probe.Table.Stats.PageReads;
      for var I := 1 to Count do begin
        if (I and 63) = 0 then
          Probe.Session.Pump;
        if Probe.Session.HasExited then
          Break;
        // With -verify the thread stays suspended across both walks.
        if Verify then
          SuspendThread(Busiest.Handle);
        var Shot: TSampleShot;
        var Timing: TSampleTiming;
        var Sampled := Probe.Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot, @Timing);
        var Reference: TArray<UInt64> := nil;
        var Origins: TArray<string> := nil;
        if Verify and Sampled then
          Reference := Probe.Target.ReferenceWalk(Busiest.Handle, MaxFrames, Origins);
        if Verify then
          ResumeThread(Busiest.Handle);
        if not Sampled then begin
          Inc(Failed);
          Continue;
        end;
        Inc(Taken);
        Suspend := Suspend + [TicksToUs(Timing.Suspend)];
        Context := Context + [TicksToUs(Timing.Context)];
        Copy    := Copy + [TicksToUs(Timing.Copy)];
        Resume  := Resume + [TicksToUs(Timing.Resume)];
        Walk    := Walk + [TicksToUs(Timing.Walk)];
        Total   := Total + [TicksToUs(Timing.Suspend + Timing.Context + Timing.Copy + Timing.Resume + Timing.Walk)];
        Depth   := Depth + [Shot.Walk.Count];
        InUse   := InUse + [Shot.StackInUse];
        Needed  := Needed + [Shot.Walk.StackBytesNeeded];
        Inc(Endings[Shot.Walk.Ending]);
        Inc(TopRules[Shot.Walk.TopRule]);
        var Walked := System.Copy(Frames, 0, Shot.Walk.Count);
        var Caption := Format('sample %d (ending %s, top rule %s, pc %x sp %x fp %x)', [I,
          SampleWalkEndName(Shot.Walk.Ending), SampleTopRuleName(Shot.Walk.TopRule), Shot.Regs.Pc, Shot.Regs.Sp,
          Shot.Regs.Fp]);
        var Named := False;
        for var Frame in Walked do
          Named := Named or ((Expect <> '') and Probe.NameOf(Frame).Contains(Expect));
        if Named then
          Inc(Expected);
        // What -show prints: with -expect the samples that lack the name, with
        // -verify the ones that differ from the engine walk, else the first ones.
        var Show := (Expect = '') and not Verify;
        if (Expect <> '') and not Named then begin
          Show := True;
          var Top := Probe.NameOf(Walked[0]);
          var Seen := 0;
          Unnamed.TryGetValue(Top, Seen);
          Unnamed.AddOrSetValue(Top, Seen + 1);
        end;
        var Same := MaxInt;
        if Verify then begin
          Inc(Verified);
          Same := CommonPrefix(Walked, Reference);
          if (Same = Length(Walked)) and (Same = Length(Reference)) then
            Inc(Identical)
          else if Expect = '' then
            Show := True;
        end;
        if (not Show) or (Shown >= ShowLimit) then
          Continue;
        Inc(Shown);
        PrintStack(Probe, Caption, Walked, nil, Same);
        if Verify then
          PrintStack(Probe, 'engine walk', Reference, Origins, Same);
      end;

      Writeln('bitness : ', BitnessOf(Probe));
      var SuspendKind := 'default suspend';
      if not (Probe.Sampler.UseWow64Suspend or Probe.Target.SampleTargetIs64Bit) then
        SuspendKind := 'SuspendThread on a WOW64 thread';
      Writeln(Format('thread  : %d, stack copy up to %d bytes, %s', [Busiest.ThreadId, Probe.Sampler.StackCopyBytes,
        SuspendKind]));
      Writeln(Format('samples : %d taken, %d failed, %d discarded (stack pointer outside the stack)',
        [Taken, Failed, Probe.Sampler.Discarded]));
      Writeln('microseconds per sample, median (10th .. 90th percentile):');
      Writeln(Format('  suspend %7.2f (%.2f .. %.2f)', [MedianOf(Suspend), PercentileOf(Suspend, 10), PercentileOf(Suspend, 90)]));
      Writeln(Format('  context %7.2f (%.2f .. %.2f)', [MedianOf(Context), PercentileOf(Context, 10), PercentileOf(Context, 90)]));
      Writeln(Format('  copy    %7.2f (%.2f .. %.2f)', [MedianOf(Copy), PercentileOf(Copy, 10), PercentileOf(Copy, 90)]));
      Writeln(Format('  resume  %7.2f (%.2f .. %.2f)', [MedianOf(Resume), PercentileOf(Resume, 10), PercentileOf(Resume, 90)]));
      Writeln(Format('  walk    %7.2f (%.2f .. %.2f)', [MedianOf(Walk), PercentileOf(Walk, 10), PercentileOf(Walk, 90)]));
      Writeln(Format('  total   %7.2f (%.2f .. %.2f)', [MedianOf(Total), PercentileOf(Total, 10), PercentileOf(Total, 90)]));
      Writeln(Format('frames per sample: median %.0f (%.0f .. %.0f);  walk per frame: %.3f us',
        [MedianOf(Depth), PercentileOf(Depth, 0), PercentileOf(Depth, 100), MedianOf(Walk) / Max(1, MedianOf(Depth))]));
      Writeln(Format('stack in use: median %.0f bytes (%.0f .. %.0f);  needed by the walk: median %.0f (max %.0f)',
        [MedianOf(InUse), PercentileOf(InUse, 0), PercentileOf(InUse, 100), MedianOf(Needed), PercentileOf(Needed, 100)]));
      Write('endings :');
      for var Ending := Low(TSampleWalkEnd) to High(TSampleWalkEnd) do
        if Endings[Ending] > 0 then
          Write(Format(' %s=%d', [SampleWalkEndName(Ending), Endings[Ending]]));
      Writeln;
      if not Probe.Target.SampleTargetIs64Bit then begin
        Write('top rule:');
        for var Rule := Low(TSampleTopRule) to High(TSampleTopRule) do
          if TopRules[Rule] > 0 then
            Write(Format(' %s=%d', [SampleTopRuleName(Rule), TopRules[Rule]]));
        Writeln;
      end;
      if Expect <> '' then
        Writeln(Format('expected: %d of %d samples name a routine containing "%s"', [Expected, Taken, Expect]));
      for var Pair in Unnamed do
        Writeln(Format('          %6d without it have their top frame in %s', [Pair.Value, Pair.Key]));
      Unnamed.Free;
      if Verify then
        Writeln(Format('verified: %d of %d samples identical to the engine walk of the same suspended thread',
          [Identical, Verified]));
      Writeln(Format('image pages read while sampling: %d', [Probe.Table.Stats.PageReads - ReadsBefore]));
    finally
      Probe.Free;
    end;
  finally
    Arguments.Free;
  end;
end;

{ --------------------------------------------------------------- -frames -- }

procedure RunFrames;
begin
  var Arguments := TArguments.Create(['-n', '-maxframes', '-rounds'], []);
  try
    Writeln('SampleWalkCost -frames');
    var Probe := OpenProbe(Arguments);
    try
      if not Probe.RunToNextStop then
        raise Exception.Create('the target did not stop at the marker');
      Probe.SyncModules;
      var Walks     := Arguments.IntOf('-n', 2000);
      var MaxFrames := Arguments.IntOf('-maxframes', 512);
      var StoppedId := Probe.Session.GetStoppedThreadId;
      var Ref := Default(TSampleThreadRef);
      for var Item in Probe.Target.SampleThreads do
        if Item.ThreadId = StoppedId then
          Ref := Item;
      var Thread := Probe.Sampler.DescribeThread(Ref.ThreadId, Ref.Handle);
      var Frames: TArray<UInt64>;
      SetLength(Frames, MaxFrames);
      var Shot: TSampleShot;
      if not Probe.Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot) then
        raise Exception.Create('the stopped thread could not be sampled');
      var Origins: TArray<string>;
      var Reference := Probe.Target.ReferenceWalk(Ref.Handle, MaxFrames, Origins);
      var Same := CommonPrefix(System.Copy(Frames, 0, Shot.Walk.Count), Reference);

      Writeln('bitness : ', BitnessOf(Probe));
      Writeln(Format('stack   : %d frames by the sampling walker (ending %s), %d by the engine walk, %d the same',
        [Shot.Walk.Count, SampleWalkEndName(Shot.Walk.Ending), Length(Reference), Same]));
      Writeln(Format('          %d bytes in use, %d needed by the walk', [Shot.StackInUse, Shot.Walk.StackBytesNeeded]));

      // Each figure is the median of several rounds: the machine is rarely
      // idle, and one preempted round would otherwise carry the result.
      var Rounds := Arguments.IntOf('-rounds', 7);
      var WalkOnly, WholeSample, EngineWalk: TArray<Double>;
      var ReferenceWalks := Max(20, Walks div 20);
      for var Round := 1 to Rounds do begin
        var Started := QpcNow;
        for var I := 1 to Walks do
          Probe.Sampler.WalkCaptured(Shot, @Frames[0], MaxFrames);
        WalkOnly := WalkOnly + [TicksToUs(QpcNow - Started) / Walks];
        Started := QpcNow;
        for var I := 1 to Walks do
          Probe.Sampler.Sample(Thread, @Frames[0], MaxFrames, Shot);
        WholeSample := WholeSample + [TicksToUs(QpcNow - Started) / Walks];
        Started := QpcNow;
        for var I := 1 to ReferenceWalks do
          Probe.Target.ReferenceWalk(Ref.Handle, MaxFrames, Origins);
        EngineWalk := EngineWalk + [TicksToUs(QpcNow - Started) / ReferenceWalks];
      end;

      Writeln(Format('microseconds, median of %d rounds of %d (lowest .. highest round):', [Rounds, Walks]));
      Writeln(Format('  walk over the copy            %9.3f (%.3f .. %.3f)   %.3f per frame', [MedianOf(WalkOnly),
        PercentileOf(WalkOnly, 0), PercentileOf(WalkOnly, 100), MedianOf(WalkOnly) / Max(1, Shot.Walk.Count)]));
      Writeln(Format('  whole sample, stopped thread  %9.3f (%.3f .. %.3f)   suspend, context, copy, resume, walk',
        [MedianOf(WholeSample), PercentileOf(WholeSample, 0), PercentileOf(WholeSample, 100)]));
      Writeln(Format('  engine walk                   %9.3f (%.3f .. %.3f)   %.3f per frame', [MedianOf(EngineWalk),
        PercentileOf(EngineWalk, 0), PercentileOf(EngineWalk, 100), MedianOf(EngineWalk) / Max(1, Length(Reference))]));
    finally
      Probe.Free;
    end;
  finally
    Arguments.Free;
  end;
end;

{ --------------------------------------------------------------- -survey -- }

procedure RunSurvey;
begin
  var Arguments := TArguments.Create([], []);
  try
    Writeln('SampleWalkCost -survey');
    var Probe := OpenProbe(Arguments);
    try
      if not Probe.RunToNextStop then
        raise Exception.Create('the target did not stop at the marker');
      Probe.SyncModules;
      if not Probe.Target.SampleTargetIs64Bit then
        raise Exception.Create('a 32-bit target has no unwind information');
      Writeln(Format('%-28s %8s %8s %6s %6s %8s %8s %6s %6s %6s', ['module', 'entries', 'v1', 'v2', 'other', 'chained',
        'framereg', 'mach', 'save', 'indir']));
      var Sum := Default(TSampleUnwindSurvey);
      for var Module in Probe.Target.SampleModules do begin
        var Survey: TSampleUnwindSurvey;
        if not Probe.Table.SurveyUnwindData(Module.Base, Survey) then
          Continue;
        var Name := Module.Name;
        if Name = '' then
          Name := '(main image)';
        Writeln(Format('%-28s %8d %8d %6d %6d %8d %8d %6d %6d %6d', [Name, Survey.Functions, Survey.Version1,
          Survey.Version2, Survey.Other, Survey.Chained, Survey.FrameRegister, Survey.MachineFrame,
          Survey.SaveNonvol, Survey.Indirect]));
        Inc(Sum.Functions, Survey.Functions);
        Inc(Sum.Version1, Survey.Version1);
        Inc(Sum.Version2, Survey.Version2);
        Inc(Sum.Other, Survey.Other);
        Inc(Sum.Chained, Survey.Chained);
        Inc(Sum.FrameRegister, Survey.FrameRegister);
        Inc(Sum.MachineFrame, Survey.MachineFrame);
        Inc(Sum.SaveNonvol, Survey.SaveNonvol);
        Inc(Sum.Indirect, Survey.Indirect);
      end;
      Writeln(Format('%-28s %8d %8d %6d %6d %8d %8d %6d %6d %6d', ['total', Sum.Functions, Sum.Version1, Sum.Version2,
        Sum.Other, Sum.Chained, Sum.FrameRegister, Sum.MachineFrame, Sum.SaveNonvol, Sum.Indirect]));
    finally
      Probe.Free;
    end;
  finally
    Arguments.Free;
  end;
end;

{ ---------------------------------------------------------------- -paths -- }

// The image as the loader would map it at its preferred base, a page at a
// time; what the file does not back reads as zero.
function FileReader(Image: TPeImageFile): TSampleReadProc;
begin
  Result :=
    function(VA: UInt64; Buf: Pointer; Size: NativeUInt): Boolean
    begin
      FillChar(Buf^, Size, 0);
      var Done: NativeUInt := 0;
      while Done < Size do begin
        var Got := Image.Read(VA + Done, PByte(Buf) + Done, Integer(Size - Done));
        if Got <= 0 then
          // A gap between two sections: on to the next page boundary.
          Got := Integer($1000 - ((VA + Done) and $FFF));
        Inc(Done, NativeUInt(Got));
      end;
      Result := True;
    end;
end;

procedure RunPaths;
const
  SCN_MEM_EXECUTE = $20000000;
begin
  var Arguments := TArguments.Create(['-limit'], []);
  try
    Writeln('SampleWalkCost -paths');
    if Arguments.PositionalCount < 1 then
      raise Exception.Create('expected <32-bit exe or bpl>');
    var Image := TPeImageFile.Create(ExpandFileName(Arguments.Positional(0)));
    try
      Writeln('image   : ', Image.Path);
      if Image.Is64 then
        raise Exception.Create('a 64-bit image is unwound from its unwind information, not from its code');
      var Table := TSampleModuleTable.Create(False, FileReader(Image));
      try
        Table.AddModule(Image.ImageBase, Image.SizeOfImage, ExtractFileName(Image.Path));
        // The address after every `call rel32` whose target is code of the
        // image. Found by its bytes, so a few are not calls at all.
        var Sites := TList<Cardinal>.Create;
        try
          for var Section in Image.Sections do begin
            if (Section.Characteristics and SCN_MEM_EXECUTE) = 0 then
              Continue;
            var Bytes: TBytes;
            SetLength(Bytes, Section.VirtualSize);
            var Got := Image.Read(Image.ImageBase + Section.Rva, @Bytes[0], Length(Bytes));
            for var I := 0 to Got - 6 do begin
              if Bytes[I] <> $E8 then
                Continue;
              var Target := Section.Rva + Cardinal(I) + 5 + PCardinal(@Bytes[I + 1])^;
              if (Target >= Section.Rva) and (Target - Section.Rva < Section.VirtualSize) then
                Sites.Add(Cardinal(Image.ImageBase) + Section.Rva + Cardinal(I) + 5);
            end;
          end;
          var Limit := Arguments.IntOf('-limit', 200000);
          var Stride := Max(1, Sites.Count div Max(1, Limit));
          var Counts: array[TSampleCodePathQuality] of Integer;
          FillChar(Counts, SizeOf(Counts), 0);
          var Asked := 0;
          var Started := QpcNow;
          var Index := 0;
          while Index < Sites.Count do begin
            Inc(Counts[Table.CodePathQuality(Sites[Index])]);
            Inc(Asked);
            Inc(Index, Stride);
          end;
          var Elapsed := TicksToUs(QpcNow - Started);
          Writeln(Format('direct calls found: %d; code followed from the address after %d of them (every %d.)',
            [Sites.Count, Asked, Stride]));
          Writeln(Format('  to a ret, every call on the way accounted for : %7d  %5.1f %%',
            [Counts[cpqCertain], 100 * Counts[cpqCertain] / Max(1, Asked)]));
          Writeln(Format('  to a ret, past a call of unknown effect on ESP: %7d  %5.1f %%',
            [Counts[cpqUncertain], 100 * Counts[cpqUncertain] / Max(1, Asked)]));
          Writeln(Format('  to no ret (the saved-EBP link is used)        : %7d  %5.1f %%',
            [Counts[cpqUndecided], 100 * Counts[cpqUndecided] / Max(1, Asked)]));
          Writeln(Format('%.1f us per address the first time (kept afterwards); %d image pages read',
            [Elapsed / Max(1, Asked), Table.Stats.PageReads]));
        finally
          Sites.Free;
        end;
      finally
        Table.Free;
      end;
    finally
      Image.Free;
    end;
  finally
    Arguments.Free;
  end;
end;

procedure RunProbe;
begin
  QueryPerformanceFrequency(GQpcFrequency);
  var Mode := LowerCase(ParamStr(1));
  if Mode = '-compare' then
    RunCompare
  else if Mode = '-cost' then
    RunCost
  else if Mode = '-frames' then
    RunFrames
  else if Mode = '-survey' then
    RunSurvey
  else if Mode = '-paths' then
    RunPaths
  else begin
    Writeln('usage:');
    Writeln('  SampleWalkCost -compare [-maxframes <n>] [-stops <n>] [-show <n>] [-stopped]');
    Writeln('                 <exe> <source file> <MARKER[,MARKER...]|all> [args...]');
    Writeln('  SampleWalkCost -cost [-n <samples>] [-copy <bytes>] [-maxframes <n>] [-nativesuspend] [-verify] [-show <n>]');
    Writeln('                 [-expect <name part>] <exe> <source file> <MARKER> [args...]');
    Writeln('  SampleWalkCost -frames [-n <walks>] [-rounds <r>] [-maxframes <n>] <exe> <source file> <MARKER> [args...]');
    Writeln('  SampleWalkCost -survey <exe> <source file> <MARKER> [args...]');
    Writeln('  SampleWalkCost -paths [-limit <n>] <32-bit exe or bpl>');
    ExitCode := 2;
  end;
end;

begin
  // Inherited by every target this probe starts: no Windows error box and no
  // Error Reporting dialog from a fixture (docs/TRAPS.md).
  SetErrorMode(GetErrorMode or SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or SEM_NOOPENFILEERRORBOX);
  try
    RunProbe;
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      ExitCode := 9;
    end;
  end;
end.
