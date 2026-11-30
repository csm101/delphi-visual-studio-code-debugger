program TimingCost;

// What routine-level timing costs and what it reports
// (DebuggerCore\TimingProfiler.pas; docs/PROFILER_COVERAGE_PLAN.md, increment
// 14). The target runs under TDebugSession with a timing collection, as the MCP
// server runs it.
//
//   -show      one timed run to the end: the exit code, the collection's
//              counters and the profile_timings table.
//   -run       the program's wall time undebugged, debugged without a
//              collection, and debugged with a timing collection (median of
//              -n runs each), the exit codes, and the counters of the last
//              timed run. With -calls <N>: what one timed call costs, from the
//              difference between the debugged and the timed run over the
//              <N> calls the program makes (enters + exits recorded).
//   -clock     what one read of rdtsc and of QueryPerformanceCounter costs
//              in this process (the runtime's time source and the other
//              candidate).
//   -line      (with -show or -run) line-level time ("level": "line",
//              increment 15): -show runs at that level; -run adds a series at
//              that level and what one line pass costs, from the difference
//              between the line-level and the routine-level run over the line
//              passes recorded.
//
// Usage:
//   TimingCost -clock
//   TimingCost -show [-line] [-src <dir>] [-include <entry>] <exe> [args...]
//   TimingCost -run [-line] [-n <runs>] [-src <dir>] [-include <entry>] <exe> [args...]
//
// Examples:
//   TimingCost -show ..\..\..\DebuggerTests\TestTarget\Win64\Debug\TimingSample.exe -calls
//   TimingCost -run -n 3 ..\..\..\DebuggerTests\TestTarget\Win64\Debug\TimingSample.exe -spin 2000
//   TimingCost -run -n 3 -src ..\.. -include unit:* PrebuildIdx.exe <dir> -verify -j 1
//
// Sets the error mode first, so a target that crashes produces no window
// (CLAUDE.md, "A test never opens a dialog"). Set DAP_LOG=0 before measuring.
// Writes its sessions under %TEMP%\TimingCost-sessions.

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
  TimingProfiler,
  TimingReport,
  CountingProbeForms;

const
  RUN_TIMEOUT_MS = 600000;

var
  GRuns: Integer = 3;
  GSourceRoot: string = '';
  GInclude: TArray<string>;
  GLine: Boolean = False;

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
  Result.SourceRoot := GSourceRoot;
  if Result.SourceRoot = '' then
    Result.SourceRoot := ExtractFilePath(Exe);
  Result.Args       := Args;
  Result.ExceptionFilters    := Default(TExceptionFilters);
  Result.ExceptionFiltersSet := True;
end;

type
  TTimedRun = record
    Ms: Double;
    ExitCode: Integer;
    Status: TTimingStatus;
    Error: string;
    Table: string;
  end;

// Runs the program under the debugger to its end; with Timed, under a timing
// collection (per line too with Line), whose counters and table come back.
function RunDebugged(const Exe, Args: string; Timed: Boolean; Line: Boolean = False): TTimedRun;
begin
  Result := Default(TTimedRun);
  var Options := OptionsOf(Exe, Args);
  if Timed then begin
    Options.Profile.Mode := PROFILE_SPEC_TIMING;
    Options.Profile.Name := 'TimingCost';
    Options.Profile.Include := GInclude;
    if Line then
      Options.Profile.Level := PROFILE_LEVEL_LINE;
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
    Result.Ms := Clock.Elapsed.TotalMilliseconds;
    if not Session.HasExited then
      raise Exception.Create('the program did not end');
    var Status := Session.Profiler.Status;
    Result.ExitCode := Status.Collection.ExitCode;
    if not Timed then
      Exit;
    Result.Status := Status.Timing;
    Result.Error := Status.Collection.Error;
    var Info: TProfileSessionInfo;
    var Error: string;
    var Store := Session.Profiler.OpenResults('', Info, Error);
    if Store = nil then begin
      Result.Error := Result.Error + ' ' + Error;
      Exit;
    end;
    try
      var TableOptions := Default(TTimingTableOptions);
      TableOptions.Top := 25;
      Result.Table := TimingTableText(Store, Info, Session.Profiler.SessionState(Info, Store), TableOptions);
    finally
      Store.Free;
    end;
  finally
    if not Session.HasExited then
      Session.Terminate;
    Session.Free;
  end;
end;

function RunUndebugged(const Exe, Args: string; out ExitCode: Cardinal): Double;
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
    GetExitCodeProcess(Info.hProcess, ExitCode);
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

procedure PrintStatus(const S: TTimingStatus);
begin
  Writeln(Format('  runtime %s, loaded in %.1f ms, arena %d KB', [S.RuntimePath, S.LoadMs, S.ArenaBytes div 1024],
    Invariant));
  Writeln(Format('  routines timed %d, not timed %d, return address replaced %d; sites refused %d', [S.RoutinesTimed,
    S.RoutinesNotTimed, S.ReturnReplaced, S.SitesRefused]));
  Writeln(Format('  threads %d, nodes %d of %d; enters %d, exits %d, by exception %d', [S.Threads, S.Nodes,
    S.NodeCapacity, S.Enters, S.Leaves, S.ExceptionLeaves]));
  Writeln(Format('  not recorded: no thread slot %d, no node %d, too deep %d, re-entries %d, exits without a frame ' +
    '%d, lost returns %d; %.1f ticks per us', [S.DroppedNoThread, S.DroppedNoNode, S.DroppedDepth, S.Reentries,
    S.UnmatchedLeaves, S.LostReturns, S.TicksPerUs], Invariant));
  Writeln(Format('  anonymous-method bodies timed %d; forms: %d jump, %d call form, %d retargeted call',
    [S.AnonymousTimed, S.Forms[cfJump], S.Forms[cfCallForm], S.Forms[cfRetargetedCall]]));
  if S.LineLevel then
    Writeln(Format('  lines: %d with a site, %d opened by an entry, %d passed at an exit, %d without an event; ' +
      '%d pass(es), %d outside their frame', [S.LinesWithSite, S.LinesAtEntry, S.LinesAtExit, S.LinesWithoutSite,
      S.LinePasses, S.LinesOutsideFrame]));
end;

function ReadTsc: Int64;
asm
  .NOFRAME
  rdtsc
  shl rdx, 32
  or rax, rdx
end;

// What one read of each clock costs in this process: the time source the
// runtime uses (rdtsc) against the one it was chosen over (the performance
// counter, a call into ntdll). Median of seven rounds of ten million reads.
procedure Clocks;
const
  READS = 10000000;
  ROUNDS = 7;
begin
  var Tsc, Qpc: TArray<Double>;
  for var Round := 1 to ROUNDS do begin
    var Clock := TStopwatch.StartNew;
    var Sum: Int64 := 0;
    for var I := 1 to READS do
      Sum := Sum + ReadTsc;
    Tsc := Tsc + [Clock.Elapsed.TotalMilliseconds * 1e6 / READS];
    Clock := TStopwatch.StartNew;
    for var I := 1 to READS do begin
      var Value: Int64;
      QueryPerformanceCounter(Value);
      Sum := Sum + Value;
    end;
    Qpc := Qpc + [Clock.Elapsed.TotalMilliseconds * 1e6 / READS];
    if Sum = 0 then
      Writeln('');
  end;
  TArray.Sort<Double>(Tsc);
  TArray.Sort<Double>(Qpc);
  Writeln(Format('one read, median of %d rounds of %d: rdtsc %.1f ns, QueryPerformanceCounter %.1f ns', [ROUNDS, READS,
    Tsc[ROUNDS div 2], Qpc[ROUNDS div 2]], Invariant));
end;

procedure Show(const Exe, Args: string);
begin
  var Run := RunDebugged(Exe, Args, True, GLine);
  Writeln(Format('%s %s: %.0f ms, exit code %d', [ExtractFileName(Exe), Args, Run.Ms, Run.ExitCode], Invariant));
  if Run.Error.Trim <> '' then
    Writeln('  error: ', Run.Error);
  PrintStatus(Run.Status);
  Writeln(Run.Table);
end;

procedure Measure(const Exe, Args: string);
begin
  var Plain, Debugged, Timed: TArray<Double>;
  var Last: TTimedRun;
  var PlainExit: Cardinal := 0;
  var DebugExit := 0;
  for var I := 1 to GRuns do begin
    Plain := Plain + [RunUndebugged(Exe, Args, PlainExit)];
    var Run := RunDebugged(Exe, Args, False);
    DebugExit := Run.ExitCode;
    Debugged := Debugged + [Run.Ms];
    Last := RunDebugged(Exe, Args, True);
    Timed := Timed + [Last.Ms];
  end;
  var M0 := Median(Plain);
  var M1 := Median(Debugged);
  var M2 := Median(Timed);
  Writeln(Format('%s %s, median of %d:', [ExtractFileName(Exe), Args, GRuns]));
  Writeln(Format('  undebugged %.0f ms (exit %d); debugged %.0f ms (exit %d); debugged and timed %.0f ms (exit %d, ' +
    '%.1fx debugged)', [M0, PlainExit, M1, DebugExit, M2, Last.ExitCode, M2 / Max(M1, 1)], Invariant));
  var Calls := Last.Status.Leaves;
  if Calls > 0 then
    Writeln(Format('  %d timed calls: %.1f ns per call (entry and exit) over the debugged run', [Calls,
      (M2 - M1) * 1e6 / Calls], Invariant));
  Writeln('  the last timed run:');
  PrintStatus(Last.Status);
  if not GLine then
    Exit;
  var Lined: TArray<Double>;
  var LastLined: TTimedRun;
  for var I := 1 to GRuns do begin
    LastLined := RunDebugged(Exe, Args, True, True);
    Lined := Lined + [LastLined.Ms];
  end;
  var M3 := Median(Lined);
  Writeln(Format('  timed per line %.0f ms (exit %d, %.1fx debugged, %.2fx timed per routine)', [M3,
    LastLined.ExitCode, M3 / Max(M1, 1), M3 / Max(M2, 1)], Invariant));
  var Passes := LastLined.Status.LinePasses;
  if Passes > 0 then
    Writeln(Format('  %d line passes: %.1f ns per pass over the run timed per routine', [Passes,
      (M3 - M2) * 1e6 / Passes], Invariant));
  Writeln('  the last run timed per line:');
  PrintStatus(LastLined.Status);
end;

begin
  SetErrorMode(SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or SEM_NOOPENFILEERRORBOX);
  FormatSettings.DecimalSeparator := '.';
  try
    var Sessions := TPath.Combine(TPath.GetTempPath, 'TimingCost-sessions');
    SetEnvironmentVariable(PROFILE_SESSIONS_ROOT_VARIABLE, PChar(Sessions));
    var Mode := ParamStr(1);
    if SameText(Mode, '-clock') then begin
      Clocks;
      Exit;
    end;
    var I := 2;
    while (I <= ParamCount) and ParamStr(I).StartsWith('-') do begin
      if SameText(ParamStr(I), '-n') then
        GRuns := Max(1, StrToInt(ParamStr(I + 1)))
      else if SameText(ParamStr(I), '-src') then
        GSourceRoot := ExpandFileName(ParamStr(I + 1))
      else if SameText(ParamStr(I), '-include') then
        GInclude := GInclude + [ParamStr(I + 1)]
      else if SameText(ParamStr(I), '-line') then begin
        GLine := True;
        Inc(I);
        Continue;
      end else
        Break;
      Inc(I, 2);
    end;
    if I > ParamCount then begin
      Writeln('Usage: TimingCost -show|-run [-line] [-n <runs>] [-src <dir>] [-include <entry>] <exe> [args...]');
      Halt(2);
    end;
    var Exe := ExpandFileName(ParamStr(I));
    var Args := '';
    for var K := I + 1 to ParamCount do
      Args := Args + ' ' + ParamStr(K);
    Args := Args.Trim;
    if SameText(Mode, '-show') then
      Show(Exe, Args)
    else if SameText(Mode, '-run') then
      Measure(Exe, Args)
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
