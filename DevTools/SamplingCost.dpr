program SamplingCost;

// What the sampling profiler costs, and the evidence for its cycle-counter
// threshold (DebuggerCore\SamplingProfiler.pas; docs/PROFILER_COVERAGE_PLAN.md,
// increment 13). The target runs under TDebugSession with a sampling
// collection, as the MCP server runs it.
//
//   -cycles    one run with every thread captured at every tick (the rule
//              "did not run, not suspended" taken away), and the histogram of
//              how far each thread's cycle counter moved between two of its
//              ticks. A blocked thread's moves are the cost of being suspended
//              and resumed; a running thread's are its CPU time in a tick. The
//              threshold has to lie between the two clusters.
//   -run       the program's wall time undebugged, debugged without a
//              collection, and debugged with a sampling collection (median of
//              -n runs each), and the sampler's own figures from the last
//              sampled run: ticks, interval got, captures, cost of a capture,
//              CPU of the sampler thread.
//
// Usage:
//   SamplingCost -cycles [-interval <ms>] <exe> [args...]
//   SamplingCost -run [-n <runs>] [-interval <ms>] <exe> [args...]
//
// Examples:
//   SamplingCost -cycles ..\..\..\DebuggerTests\TestTarget\Win64\Debug\SamplingSample.exe -blocked 1500
//   SamplingCost -run -n 3 PrebuildIdx.exe <dir> -verify -j 1
//
// Sets the error mode first, so a target that crashes produces no window
// (CLAUDE.md, "A test never opens a dialog"). Set DAP_LOG=0 before measuring.
// Writes its sessions under %TEMP%\SamplingCost-sessions.

{$APPTYPE CONSOLE}

uses
  Winapi.Windows,
  System.SysUtils,
  System.Classes,
  System.Math,
  System.IOUtils,
  System.Diagnostics,
  System.Generics.Collections,
  DebugTarget,
  DebugSessionTypes,
  DebugSession,
  ProfilerHost,
  ProfileStore,
  ProfileSessions,
  SamplingProfiler;

const
  RUN_TIMEOUT_MS = 600000;

var
  GInterval: Integer = 0;
  GRuns: Integer = 3;

function Invariant: TFormatSettings;
begin
  Result := TFormatSettings.Invariant;
end;

function OptionsOf(const Exe, Args: string): TLaunchOptions;
begin
  Result := Default(TLaunchOptions);
  Result.ExePath    := Exe;
  Result.MapPath    := ChangeFileExt(Exe, '.map');
  Result.RsmPath    := ChangeFileExt(Exe, '.rsm');
  Result.SourceRoot := ExtractFilePath(Exe);
  Result.Args       := Args;
  Result.ExceptionFilters    := Default(TExceptionFilters);
  Result.ExceptionFiltersSet := True;
end;

// Runs the program under the debugger to its end; the wall time in ms, and the
// sampler's figures when Sampled.
function RunDebugged(const Exe, Args: string; Sampled: Boolean; out Status: TSamplingStatus): Double;
begin
  Status := Default(TSamplingStatus);
  var Options := OptionsOf(Exe, Args);
  if Sampled then begin
    Options.Profile.Mode := PROFILE_SPEC_SAMPLING;
    Options.Profile.IntervalMs := GInterval;
    Options.Profile.Name := 'SamplingCost';
  end;
  var Session := TDebugSession.Create;
  try
    var Clock := TStopwatch.StartNew;
    if not Session.Launch(Options) then
      raise Exception.Create('the launch failed');
    var Deadline := GetTickCount64 + RUN_TIMEOUT_MS;
    while (not Session.HasExited) and (GetTickCount64 < Deadline) do begin
      if Session.State = dsStopped then
        Session.ContinueExecution;
      Session.Pump;
    end;
    Result := Clock.Elapsed.TotalMilliseconds;
    if not Session.HasExited then
      raise Exception.Create('the program did not end');
    if Sampled then
      Status := Session.Profiler.Status.Sampling;
  finally
    if not Session.HasExited then
      Session.Terminate;
    Session.Free;
  end;
end;

function RunUndebugged(const Exe, Args: string): Double;
begin
  var Startup := Default(TStartupInfo);
  Startup.cb := SizeOf(Startup);
  var Info: TProcessInformation;
  var CmdLine := '"' + Exe + '" ' + Args;
  UniqueString(CmdLine);
  var Clock := TStopwatch.StartNew;
  if not CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, PChar(ExtractFilePath(Exe)), Startup, Info) then
    RaiseLastOSError;
  try
    WaitForSingleObject(Info.hProcess, RUN_TIMEOUT_MS);
    Result := Clock.Elapsed.TotalMilliseconds;
  finally
    CloseHandle(Info.hThread);
    CloseHandle(Info.hProcess);
  end;
end;

function Median(Values: TArray<Double>): Double;
begin
  TArray.Sort<Double>(Values);
  Result := Values[Length(Values) div 2];
end;

procedure PrintStatus(const S: TSamplingStatus);
begin
  Writeln(Format('  interval asked %d ms, mean got %.3f ms (%s)', [S.IntervalMs, S.MeanIntervalUs / 1000, S.TimerKind],
    Invariant));
  Writeln(Format('  ticks %d, skipped %d; samples %d, cpu %d; captures %d, lost %d', [S.Ticks, S.TicksSkipped,
    S.Samples, S.RanSamples, S.Captures, S.CapturesLost]));
  Writeln(Format('  one capture (suspend to the path in the tree): %.1f us; frames in no module %d',
    [S.MeanCaptureUs, S.UnknownFrames], Invariant));
  var Share := 0.0;
  if S.ElapsedMs > 0 then
    Share := 100 * S.SamplerCpuMs / S.ElapsedMs;
  Writeln(Format('  sampler thread cpu %.1f ms in %.0f ms (%.1f %% of one core); threshold %d cycles; wow64 suspend %s',
    [S.SamplerCpuMs, S.ElapsedMs, Share, S.ThresholdCycles, BoolToStr(S.Wow64Suspend, True)], Invariant));
end;

procedure Cycles(const Exe, Args: string);
begin
  SamplingSeamsForTests.TreatEveryThreadAsRunning := True;
  var Status: TSamplingStatus;
  var Ms := RunDebugged(Exe, Args, True, Status);
  Writeln(Format('%s %s: %.0f ms, every thread captured at every tick', [ExtractFileName(Exe), Args, Ms], Invariant));
  PrintStatus(Status);
  Writeln('  cycle counter moves between two ticks of a thread (us at the nominal rate):');
  for var K := 0 to High(Status.CycleDeltaBuckets) do begin
    if Status.CycleDeltaBuckets[K] = 0 then
      Continue;
    var Low := 0.0;
    if K > 0 then
      Low := Power(2, K - 1);
    Writeln(Format('    %9.0f .. %9.0f us: %d', [Low, Power(2, K), Status.CycleDeltaBuckets[K]], Invariant));
  end;
end;

procedure Run(const Exe, Args: string);
begin
  var Plain, Debugged, Sampled: TArray<Double>;
  var Status: TSamplingStatus;
  for var I := 1 to GRuns do begin
    Plain := Plain + [RunUndebugged(Exe, Args)];
    Debugged := Debugged + [RunDebugged(Exe, Args, False, Status)];
    Sampled := Sampled + [RunDebugged(Exe, Args, True, Status)];
  end;
  var M0 := Median(Plain);
  var M1 := Median(Debugged);
  var M2 := Median(Sampled);
  Writeln(Format('%s %s, median of %d:', [ExtractFileName(Exe), Args, GRuns]));
  Writeln(Format('  undebugged %.0f ms; debugged %.0f ms; debugged and sampled %.0f ms (%.1f %% over debugged)',
    [M0, M1, M2, 100 * (M2 - M1) / M1], Invariant));
  Writeln('  the last sampled run:');
  PrintStatus(Status);
end;

begin
  SetErrorMode(SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or SEM_NOOPENFILEERRORBOX);
  try
    var Sessions := TPath.Combine(TPath.GetTempPath, 'SamplingCost-sessions');
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(Sessions));
    var Mode := ParamStr(1);
    var I := 2;
    while (I <= ParamCount) and ParamStr(I).StartsWith('-') do begin
      if SameText(ParamStr(I), '-interval') then begin
        GInterval := StrToInt(ParamStr(I + 1));
        Inc(I, 2);
      end
      else if SameText(ParamStr(I), '-n') then begin
        GRuns := Max(1, StrToInt(ParamStr(I + 1)));
        Inc(I, 2);
      end
      else
        Break;
    end;
    if I > ParamCount then begin
      Writeln('Usage: SamplingCost -cycles|-run [-n <runs>] [-interval <ms>] <exe> [args...]');
      Halt(2);
    end;
    var Exe := ExpandFileName(ParamStr(I));
    var Args := '';
    for var K := I + 1 to ParamCount do
      Args := Args + ' ' + ParamStr(K);
    Args := Args.Trim;
    if SameText(Mode, '-cycles') then
      Cycles(Exe, Args)
    else if SameText(Mode, '-run') then
      Run(Exe, Args)
    else begin
      Writeln('Unknown mode ', Mode);
      Halt(2);
    end;
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      Halt(1);
    end;
  end;
end.
