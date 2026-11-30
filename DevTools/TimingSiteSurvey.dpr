program TimingSiteSurvey;

// Where routine-level timing can be measured in a binary, read as a file and
// never executed (docs/PROFILER_COVERAGE_PLAN.md, increment 14). Every routine
// that owns a line record is analysed (RoutineAnalysis.pas) and given the
// sites TimingProbeForms.ChooseTimingSites would give it: an entry site on its
// first instruction, an exit site on every ret that leaves it.
//
// Printed, for the x86 decision the plan left open ("How does routine-level
// profiling catch the exit of a routine on x86?"):
//
//   * entry sites by form, and why the rest got none;
//   * exits by kind, exit sites by form, and why the rest got none;
//   * routines timed by sites alone (entry and every exit), routines whose entry
//     fits but one exit does not (what replacing the return address would add),
//     routines that cannot be timed at all;
//   * for the routines with an exit no site fits: how they are called -- direct
//     calls in the image (what timing at call sites could catch) against the
//     indirect calls of the whole image, which it never could.
//
// Usage:
//   TimingSiteSurvey.exe <exe-or-bpl> [-zydisdll <path>] [-examples N] [-routine <name>]

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.IOUtils, System.Diagnostics, System.Generics.Collections,
  DebugInfoTypes    in '..\DebuggerCore\DebugInfoTypes.pas',
  TD32FileReader    in '..\DebuggerCore\TD32FileReader.pas',
  CodeMap           in '..\DebuggerCore\CodeMap.pas',
  Disassembler      in '..\DebuggerCore\Disassembler.pas',
  ZydisApi          in '..\DebuggerCore\ZydisApi.pas',
  PeImageFile       in '..\DebuggerCore\PeImageFile.pas',
  RoutineAnalysis   in '..\DebuggerCore\RoutineAnalysis.pas',
  InsnRelocator     in '..\DebuggerCore\InsnRelocator.pas',
  CountingProbeForms in '..\DebuggerCore\CountingProbeForms.pas',
  TimingProbeForms  in '..\DebuggerCore\TimingProbeForms.pas';

type
  TTally = record
    Routines, Incomplete: Int64;
    EntryForm: array[TCountingForm] of Int64;
    EntryWhy: array[TTimingSiteReason] of Int64;
    ExitKinds: array[TRoutineExitKind] of Int64;
    ExitForm: array[TCountingForm] of Int64;
    ExitWhy: array[TTimingSiteReason] of Int64;
    TimedBySites, EntryOnlyFits, NotTimed, NoExit: Int64;
    // Routines with an exit no site fits, and the calls that reach them.
    UnfitRoutines: Int64;
    UnfitDirectCallers: Int64;
    UnfitWithNoDirectCaller: Int64;
    DirectCalls, IndirectCalls: Int64;
  end;

function Pct(Part, Whole: Int64): string;
begin
  if Whole = 0 then
    Exit('n/a');
  Result := Format('%.1f%%', [Part * 100.0 / Whole]);
end;

function FormName(Form: TCountingForm): string;
begin
  Result := CountingFormName(Form);
end;

procedure Run(const Path, ZydisDll: string; Examples: Integer; const Wanted: string);
begin
  var Clock := TStopwatch.StartNew;
  var Image := TPeImageFile.Create(Path);
  try
    var Mode := dmmLegacy32;
    if Image.Is64 then
      Mode := dmmLong64;
    var Reader := TTD32FileReader.Create;
    var Holder: IInterface := Reader;
    Reader.LoadFromFile(Path);
    if not Reader.Loaded then
      raise Exception.Create('no TD32 debug information in ' + Path);
    var Map := TModuleCodeMap.Build(ExtractFileName(Path), Reader, Reader, 0, Image.SizeOfImage);
    Holder := nil;
    try
      var Input := Default(TRoutineAnalysisInput);
      Input.Mode         := Mode;
      Input.Reader       := Image.Read;
      Input.ImageBase    := Image.ImageBase;
      Input.CodeMap      := Map;
      Input.ZydisDllPath := ZydisDll;
      var Analyzer := TRoutineAnalyzer.Create(Input);
      try
        if not Analyzer.Available then
          raise Exception.Create('the decoder is unavailable: ' + Analyzer.StatusText);
        var T := Default(TTally);
        var Options := TTimingSiteOptions.ForBitness(Image.Is64);
        Options.AllowReturnReplacement := False;
        // Direct call targets of the whole image, and how often each is called.
        var CallersOf := TDictionary<Cardinal, Integer>.Create;
        var Unfit := TList<Cardinal>.Create;
        var Shown := 0;
        try
          for var I := 0 to High(Map.Routines) do begin
            if Map.Routines[I].LineCount = 0 then
              Continue;
            var Analysis := Analyzer.Analyze(I);
            Inc(T.Routines);
            if not Analysis.Complete then
              Inc(T.Incomplete);
            for var Call in Analysis.CallSites do begin
              if Call.Indirect then begin
                Inc(T.IndirectCalls);
                Continue;
              end;
              Inc(T.DirectCalls);
              if (Call.TargetRva < 0) or (Call.TargetRva > High(Cardinal)) then
                Continue;
              var Count := 0;
              CallersOf.TryGetValue(Cardinal(Call.TargetRva), Count);
              CallersOf.AddOrSetValue(Cardinal(Call.TargetRva), Count + 1);
            end;
            var Code: TBytes;
            SetLength(Code, Analysis.EndRva - Analysis.StartRva);
            if (Length(Code) > 0) and
               (Image.Read(Image.ImageBase + Analysis.StartRva, @Code[0], Length(Code)) <> Length(Code)) then
              Code := nil;
            var Plan := ChooseTimingSites(Mode, Analysis, Code, Image.ImageBase + Analysis.StartRva, False, Options);
            if (Wanted <> '') and Map.Routines[I].Name.Contains(Wanted) then begin
              Writeln(Format('%s at $%x..$%x complete=%s timed=%s replace=%s entry=%s (%s) span %d', [Map.Routines[I].Name,
                Analysis.StartRva, Analysis.EndRva, BoolToStr(Analysis.Complete, True), BoolToStr(Plan.Timed, True),
                BoolToStr(Plan.ReplaceReturnAddress, True), FormName(Plan.Entry.Form),
                TimingSiteReasonText(Plan.Entry.Reason), Plan.Entry.SpanLength]));
              for var Site in Plan.Exits do
                Writeln(Format('  exit ret at $%x: %s site $%x span %d (%s)', [Site.ReturnRva, FormName(Site.Form),
                  Site.SiteRva, Site.SpanLength, TimingSiteReasonText(Site.Reason)]));
            end;
            Inc(T.EntryForm[Plan.Entry.Form]);
            if Plan.Entry.Form = cfNone then
              Inc(T.EntryWhy[Plan.Entry.Reason]);
            for var Item in Analysis.Exits do
              if Item.Role = rerRoutineExit then
                Inc(T.ExitKinds[Item.Kind]);
            var AllExits := True;
            for var Site in Plan.Exits do begin
              Inc(T.ExitForm[Site.Form]);
              if Site.Form = cfNone then begin
                Inc(T.ExitWhy[Site.Reason]);
                AllExits := False;
              end;
            end;
            if Length(Plan.Exits) = 0 then
              Inc(T.NoExit);
            if Plan.Entry.Form = cfNone then
              Inc(T.NotTimed)
            else if AllExits then
              Inc(T.TimedBySites)
            else begin
              Inc(T.EntryOnlyFits);
              Unfit.Add(Analysis.StartRva);
              if Shown < Examples then begin
                Inc(Shown);
                for var Site in Plan.Exits do
                  if Site.Form = cfNone then begin
                    Writeln(Format('  example: %s exit at +$%x: %s', [Map.Routines[I].Name,
                      Site.ReturnRva - Analysis.StartRva, TimingSiteReasonText(Site.Reason)]));
                    Break;
                  end;
              end;
            end;
          end;
          for var Rva in Unfit do begin
            Inc(T.UnfitRoutines);
            var Count := 0;
            if CallersOf.TryGetValue(Rva, Count) then
              Inc(T.UnfitDirectCallers, Count)
            else
              Inc(T.UnfitWithNoDirectCaller);
          end;
        finally
          Unfit.Free;
          CallersOf.Free;
        end;

        var Bitness := 'x86';
        if Image.Is64 then
          Bitness := 'x64';
        Writeln(Format('=== TimingSiteSurvey: %s (%s) ===', [Path, Bitness]));
        Writeln(Format('routines with line records %d, analysed completely %d', [T.Routines,
          T.Routines - T.Incomplete]));
        Writeln('entry sites:');
        for var Form := Low(TCountingForm) to High(TCountingForm) do
          if T.EntryForm[Form] > 0 then
            Writeln(Format('  %-16s %9d  %s', [FormName(Form), T.EntryForm[Form], Pct(T.EntryForm[Form], T.Routines)]));
        for var Why := Low(TTimingSiteReason) to High(TTimingSiteReason) do
          if T.EntryWhy[Why] > 0 then
            Writeln(Format('    none: %-90s %8d', [TimingSiteReasonText(Why), T.EntryWhy[Why]]));
        var Exits: Int64 := 0;
        for var Form := Low(TCountingForm) to High(TCountingForm) do
          Inc(Exits, T.ExitForm[Form]);
        Writeln(Format('exits of the routines (rets and jumps that leave): %d', [Exits]));
        for var Kind := Low(TRoutineExitKind) to High(TRoutineExitKind) do
          if T.ExitKinds[Kind] > 0 then
            Writeln(Format('  kind %d: %d', [Ord(Kind), T.ExitKinds[Kind]]));
        for var Form := Low(TCountingForm) to High(TCountingForm) do
          if T.ExitForm[Form] > 0 then
            Writeln(Format('  %-16s %9d  %s', [FormName(Form), T.ExitForm[Form], Pct(T.ExitForm[Form], Exits)]));
        for var Why := Low(TTimingSiteReason) to High(TTimingSiteReason) do
          if T.ExitWhy[Why] > 0 then
            Writeln(Format('    none: %-90s %8d', [TimingSiteReasonText(Why), T.ExitWhy[Why]]));
        Writeln('routines:');
        Writeln(Format('  timed by sites alone (entry and every exit) %9d  %s', [T.TimedBySites,
          Pct(T.TimedBySites, T.Routines)]));
        Writeln(Format('  entry fits, an exit does not               %9d  %s', [T.EntryOnlyFits,
          Pct(T.EntryOnlyFits, T.Routines)]));
        Writeln(Format('  no entry site                              %9d  %s', [T.NotTimed,
          Pct(T.NotTimed, T.Routines)]));
        Writeln(Format('  (with no exit at all: %d)', [T.NoExit]));
        Writeln(Format('  timed with the return address replaced where an exit does not fit: %s',
          [Pct(T.TimedBySites + T.EntryOnlyFits, T.Routines)]));
        Writeln('calls:');
        Writeln(Format('  direct %d, indirect %d (%s of all calls: never seen by timing at call sites)',
          [T.DirectCalls, T.IndirectCalls, Pct(T.IndirectCalls, T.DirectCalls + T.IndirectCalls)]));
        Writeln(Format('  routines with an exit no site fits: %d; direct calls to them %d; of them never called ' +
          'directly %d (%s)', [T.UnfitRoutines, T.UnfitDirectCallers, T.UnfitWithNoDirectCaller,
          Pct(T.UnfitWithNoDirectCaller, T.UnfitRoutines)]));
        Writeln(Format('time %.1f s', [Clock.Elapsed.TotalSeconds]));
      finally
        Analyzer.Free;
      end;
    finally
      Map.Free;
    end;
  finally
    Image.Free;
  end;
end;

function DefaultZydisDll: string;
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
  FormatSettings.DecimalSeparator := '.';
  try
    var Path := '';
    var Zydis := '';
    var Examples := 0;
    var Wanted := '';
    var I := 1;
    while I <= ParamCount do begin
      if SameText(ParamStr(I), '-zydisdll') and (I < ParamCount) then begin
        Zydis := ParamStr(I + 1);
        Inc(I);
      end else if SameText(ParamStr(I), '-routine') and (I < ParamCount) then begin
        Wanted := ParamStr(I + 1);
        Inc(I);
      end else if SameText(ParamStr(I), '-examples') and (I < ParamCount) then begin
        Examples := StrToIntDef(ParamStr(I + 1), 0);
        Inc(I);
      end else
        Path := ExpandFileName(ParamStr(I));
      Inc(I);
    end;
    if (Path = '') or not FileExists(Path) then begin
      Writeln('Usage: TimingSiteSurvey.exe <exe-or-bpl> [-zydisdll <path>] [-examples N] [-routine <name>]');
      Halt(2);
    end;
    if Zydis = '' then
      Zydis := DefaultZydisDll;
    Run(Path, Zydis, Examples, Wanted);
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      Halt(3);
    end;
  end;
end.
