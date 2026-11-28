program RelocationSweep;

// The differential test of the instruction relocator
// (DebuggerCore\InsnRelocator.pas) over a whole binary, read as a file and
// never executed. Every routine that owns a line record is analysed
// (RoutineAnalysis.pas), and then
//
//   * every proven instruction is relocated as a run of one, and every call a
//     second time as the trampoline of a call retargeted in place;
//   * at every confirmed line record, the run a five-byte jump patch there
//     would displace is relocated;
//
// each to several addresses: both ends of the range the relocator allows (on
// x64 two gigabytes from a target of the run), a near one, ordinary ones. Each
// copy is decoded at its new address and compared with the original decoded at
// the old one (InsnRelocatorCheck.pas): the same instruction with the same
// absolute operands and targets, or the one re-encoding the original's shape
// calls for. The addresses one step outside the range must be refused, and a
// copy forced there must fail the same comparison.
//
// Printed: instructions relocated by re-encoding, refused by reason, runs
// relocated and refused, copies checked, failures (must be 0), time.
// Exit code 0 when nothing failed, 1 when something did.
//
// With -mutation the relocator is asked for one deliberately wrong re-encoding
// (TRelocMutation): the sweep must then FAIL, and the exit code is 0 only when
// it did -- a negative control on a real binary.
//
// Usage:
//   RelocationSweep.exe <exe-or-bpl> [-maxfail N] [-show N] [-mutation <name>]
//                       [-zydisdll <path>]
//
//   -maxfail N        stop after N failures (default 0: never)
//   -show N           print the first N failures (default 20)
//   -mutation <name>  verbatim, rip, rel32, jmp8, jcc8, expansion, callasjump,
//                     continuation, reach

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.Classes, System.IOUtils, System.Diagnostics,
  DebugInfoTypes    in '..\DebuggerCore\DebugInfoTypes.pas',
  TD32FileReader    in '..\DebuggerCore\TD32FileReader.pas',
  CodeMap           in '..\DebuggerCore\CodeMap.pas',
  Disassembler      in '..\DebuggerCore\Disassembler.pas',
  ZydisApi          in '..\DebuggerCore\ZydisApi.pas',
  PeImageFile       in '..\DebuggerCore\PeImageFile.pas',
  RoutineAnalysis   in '..\DebuggerCore\RoutineAnalysis.pas',
  InsnRelocator     in '..\DebuggerCore\InsnRelocator.pas',
  InsnRelocatorCheck in '..\DebuggerCore\InsnRelocatorCheck.pas';

type
  TOptions = record
    BinaryPath: string;
    ZydisDll:   string;
    MaxFail:    Integer;
    Show:       Integer;
    Mutations:  TRelocMutations;
  end;

const
  MUTATION_NAMES: array[TRelocMutation] of string = ('verbatim', 'rip', 'rel32', 'jmp8', 'jcc8', 'expansion',
    'callasjump', 'continuation', 'reach');

function Pct(Part, Whole: Int64): string;
begin
  if Whole = 0 then
    Exit('n/a');
  Result := Format('%.2f%%', [Part * 100.0 / Whole]);
end;

procedure PrintByHow(const Title: string; const Counts: array of Int64);
begin
  var Total: Int64 := 0;
  for var Count in Counts do
    Inc(Total, Count);
  Writeln(Format('    %s %d', [Title, Total]));
  for var How := Low(TRelocHow) to High(TRelocHow) do
    if Counts[Ord(How)] > 0 then
      Writeln(Format('      %-40s %11d', [RelocHowText(How), Counts[Ord(How)]]));
end;

procedure PrintRefused(const Title: string; const Counts: array of Int64);
begin
  var Total: Int64 := 0;
  for var Count in Counts do
    Inc(Total, Count);
  Writeln(Format('    %s %d', [Title, Total]));
  for var Why := Low(TRelocRefusal) to High(TRelocRefusal) do
    if Counts[Ord(Why)] > 0 then
      Writeln(Format('      %-82s %9d', [RelocRefusalText(Why), Counts[Ord(Why)]]));
end;

function Run(const Options: TOptions): Integer;
begin
  var Total := TStopwatch.StartNew;
  var Image := TPeImageFile.Create(Options.BinaryPath);
  try
    var Mode := dmmLegacy32;
    if Image.Is64 then
      Mode := dmmLong64;

    var Clock := TStopwatch.StartNew;
    var Reader := TTD32FileReader.Create;
    var Holder: IInterface := Reader;
    Reader.LoadFromFile(Options.BinaryPath);
    if not Reader.Loaded then
      raise Exception.Create('no TD32 debug information in ' + Options.BinaryPath);
    var Map := TModuleCodeMap.Build(ExtractFileName(Options.BinaryPath), Reader, Reader, 0, Image.SizeOfImage);
    Holder := nil;
    var LoadMs := Clock.Elapsed.TotalMilliseconds;
    try
      var Input := Default(TRoutineAnalysisInput);
      Input.Mode         := Mode;
      Input.Reader       := Image.Read;
      Input.ImageBase    := Image.ImageBase;
      Input.CodeMap      := Map;
      Input.ZydisDllPath := Options.ZydisDll;
      var Analyzer := TRoutineAnalyzer.Create(Input);
      var Differential := TRelocationDifferential.Create(Mode, Image.Read, Image.ImageBase, Options.Mutations);
      try
        Writeln('=== RelocationSweep: ', Options.BinaryPath, ' ===');
        var Bitness := 'x86';
        if Image.Is64 then
          Bitness := 'x64';
        Writeln(Format('%s, image base $%x, image size $%x', [Bitness, Image.ImageBase, Image.SizeOfImage]));
        Writeln(Analyzer.StatusText);
        if not Analyzer.Available then begin
          Writeln('The decoder is unavailable: nothing can be relocated.');
          Exit(2);
        end;
        if Options.Mutations <> [] then
          Writeln('*** MUTATION: the relocator is asked for a wrong re-encoding; the sweep must fail ***');
        Differential.MaxFailures := Options.MaxFail;
        Differential.MaxFailureTexts := Options.Show;

        var AnalysisTicks: Int64 := 0;
        var RelocTicks: Int64 := 0;
        var Routines := 0;
        var Incomplete := 0;

        var Process: TProc<TRoutineAnalysis> :=
          procedure(Analysis: TRoutineAnalysis)
          begin
            Inc(Routines);
            if not Analysis.Complete then
              Inc(Incomplete);
            var Step := TStopwatch.StartNew;
            Differential.AddRoutine(Analysis);
            Inc(RelocTicks, Step.ElapsedTicks);
          end;

        for var I := 0 to High(Map.Routines) do begin
          if Differential.Saturated then
            Break;
          if Map.Routines[I].LineCount = 0 then
            Continue;
          var Step := TStopwatch.StartNew;
          var Analysis := Analyzer.Analyze(I);
          Inc(AnalysisTicks, Step.ElapsedTicks);
          Process(Analysis);
        end;
        var Unmapped := Analyzer.UnmappedFunctions;
        for var I := 0 to High(Unmapped) do begin
          if Differential.Saturated then
            Break;
          var Step := TStopwatch.StartNew;
          var Analysis := Analyzer.AnalyzeUnmapped(I);
          Inc(AnalysisTicks, Step.ElapsedTicks);
          Process(Analysis);
        end;

        var T := Differential.Tally;
        Writeln(Format('routines analysed %d (not complete %d)', [Routines, Incomplete]));
        Writeln;
        Writeln(Format('  single instructions tried %d', [T.Instructions]));
        PrintByHow('relocated', T.InsnByHow);
        PrintRefused('refused', T.InsnRefused);
        Writeln(Format('  calls asked for as a jump (the trampoline of a retargeted call): copied %d', [T.CallsAsJump]));
        PrintRefused('refused', T.CallsAsJumpRefused);
        Writeln;
        Writeln(Format('  confirmed line records %d: runs a five-byte patch would displace %d (%d instructions), ' +
          'too short before the routine end or an unproven byte %d', [T.LineRecords, T.Runs, T.RunInstructions,
          T.RunsTooShort]));
        Writeln(Format('    runs relocated %d (%s)', [T.RunsRelocated, Pct(T.RunsRelocated, T.Runs)]));
        PrintByHow('instructions in them', T.RunInsnByHow);
        PrintRefused('runs refused', T.RunsRefused);
        Writeln(Format('    runs points 1, 2, 3, 6 of the jump rule admit, holding no call: %d; relocated %d (%s)',
          [T.AdmittedRuns, T.AdmittedRelocated, Pct(T.AdmittedRelocated, T.AdmittedRuns)]));
        PrintRefused('admitted runs refused', T.AdmittedRefused);
        Writeln;
        Writeln(Format('  copies emitted and checked %d; addresses one step outside the range refused %d, ' +
          'copies forced there that fail the check %d', [T.Copies, T.OutOfRangeRefused, T.OutOfRangeCaught]));
        Writeln(Format('  FAILURES %d', [T.Failures]));
        for var Text in T.FailureTexts do
          Writeln('    ', Text);
        Writeln;
        Writeln('  examples of refusals (single instructions, calls as jumps, runs):');
        for var Why := Low(TRelocRefusal) to High(TRelocRefusal) do
          for var Text in T.RefusalExamples[Why] do
            Writeln('    ', Text);

        var Frequency: Double := TStopwatch.Frequency;
        Writeln;
        Writeln(Format('time: TD32 load and code map %.0f ms, analysis %.0f ms, relocation and checks %.0f ms ' +
          '(%.0f ns per copy), total %.1f s', [LoadMs, AnalysisTicks * 1000.0 / Frequency,
          RelocTicks * 1000.0 / Frequency, RelocTicks * 1.0e9 / Frequency / (T.Copies + 1),
          Total.Elapsed.TotalSeconds]));

        if Options.Mutations <> [] then begin
          if T.Failures > 0 then begin
            Writeln('the mutation was caught -- OK');
            Exit(0);
          end;
          Writeln('THE MUTATION WAS NOT CAUGHT');
          Exit(1);
        end;
        if T.Failures = 0 then
          Exit(0);
        Result := 1;
      finally
        Differential.Free;
        Analyzer.Free;
      end;
    finally
      Map.Free;
    end;
  finally
    Image.Free;
  end;
end;

function ParseOptions(out Options: TOptions): Boolean;
begin
  Options := Default(TOptions);
  Options.Show := 20;
  var I := 1;
  while I <= ParamCount do begin
    var Arg := ParamStr(I);
    var HasValue := I < ParamCount;
    if SameText(Arg, '-maxfail') and HasValue then begin
      Options.MaxFail := StrToIntDef(ParamStr(I + 1), 0);
      Inc(I);
    end else if SameText(Arg, '-show') and HasValue then begin
      Options.Show := StrToIntDef(ParamStr(I + 1), Options.Show);
      Inc(I);
    end else if SameText(Arg, '-zydisdll') and HasValue then begin
      Options.ZydisDll := ParamStr(I + 1);
      Inc(I);
    end else if SameText(Arg, '-mutation') and HasValue then begin
      var Found := False;
      for var Mutation := Low(TRelocMutation) to High(TRelocMutation) do
        if SameText(ParamStr(I + 1), MUTATION_NAMES[Mutation]) then begin
          Include(Options.Mutations, Mutation);
          Found := True;
        end;
      if not Found then
        Exit(False);
      Inc(I);
    end else if Arg.StartsWith('-') then
      Exit(False)
    else if Options.BinaryPath = '' then
      Options.BinaryPath := ExpandFileName(Arg)
    else
      Exit(False);
    Inc(I);
  end;
  Result := Options.BinaryPath <> '';
end;

function DefaultZydisDll: string;
// Next to this executable, else the committed copy in the repository (every
// DevTools binary sits three directories below its root).
begin
  var ExeDir := ExtractFileDir(ParamStr(0));
  Result := TPath.Combine(ExeDir, 'Zydis.dll');
  if FileExists(Result) then
    Exit;
  Result := TPath.GetFullPath(TPath.Combine(ExeDir, '..\..\..\ThirdParty\Zydis\bin\x64\Zydis.dll'));
  if not FileExists(Result) then
    Result := '';
end;

begin
  // The numbers are quoted in documents: one spelling on every machine.
  FormatSettings.DecimalSeparator := '.';
  try
    var Options: TOptions;
    if not ParseOptions(Options) then begin
      Writeln('Usage: RelocationSweep.exe <exe-or-bpl> [-maxfail N] [-show N] [-mutation <name>]');
      Writeln('                           [-zydisdll <path>]');
      Writeln('  mutations: verbatim, rip, rel32, jmp8, jcc8, expansion, callasjump, continuation, reach');
      Halt(2);
    end;
    if not FileExists(Options.BinaryPath) then begin
      Writeln('File not found: ', Options.BinaryPath);
      Halt(2);
    end;
    if Options.ZydisDll = '' then
      Options.ZydisDll := DefaultZydisDll;
    ExitCode := Run(Options);
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      Halt(3);
    end;
  end;
end.
