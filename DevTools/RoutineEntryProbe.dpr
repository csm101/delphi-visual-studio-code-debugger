program RoutineEntryProbe;

// Is the line record at a routine's entry its `begin` (the preamble), or its
// first statement? Checks the engine's rule (X86Decode.
// StartsWithPreambleInstruction: the entry starts with a prologue instruction)
// against the source text of every routine of a binary, as a FILE -- nothing is
// launched.
//
// dcc32 and dcc64 give the `begin` line a record only when they compile code
// for it (frame, saved registers, spills, initialised locals, implicit try). A
// routine without that code -- x86: no locals and no stack parameters; x64: a
// leaf -- has its first statement at its entry. The engine used to take the
// entry's record for the `begin` always, moving a breakpoint on the first
// statement to the second and running a step into on past it.
//
// Usage:
//   RoutineEntryProbe.exe <exe-or-bpl> -src <dir>[;<dir>...] [-list N] [-class pn|sp] [-all]
//
//   -src <dirs>  directories searched (recursively) for the source files the
//                line records name; the oracle is the text of the entry's line
//   -list N      list at most N disagreements (default 40)
//   -class pn|sp list only one kind of disagreement: pn = a preamble line by the
//                source where the rule sees no prologue; sp = a statement line
//                where the rule sees one
//   -all         list every routine, not only the disagreements
//
// The oracle: the entry's line, comments removed, starts with `begin` or `asm`
// (a preamble line), or with anything else (a statement). Routines whose source
// was not found, or whose first record is not at their entry, are counted and
// skipped.
//
// Output: per class (preamble / statement by the source; prologue / none by the
// rule) the count, the first-instruction shapes seen in each class, and the
// disagreements with the routine, the line, its text and the instruction.

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.StrUtils,
  System.Generics.Collections,
  System.Generics.Defaults,
  Winapi.Windows,
  DebugInfoTypes  in '..\DebuggerCore\DebugInfoTypes.pas',
  TD32FileReader  in '..\DebuggerCore\TD32FileReader.pas',
  PeSymbolSupport in '..\DebuggerCore\PeSymbolSupport.pas',
  PeImageFile     in '..\DebuggerCore\PeImageFile.pas',
  CodeMap         in '..\DebuggerCore\CodeMap.pas',
  ZydisApi        in '..\DebuggerCore\ZydisApi.pas',
  ZydisDisassembler in '..\DebuggerCore\ZydisDisassembler.pas',
  X86Decode       in '..\DebuggerCore\X86Decode.pas';

type
  TOracle = (orNoSource, orPreamble, orStatement);

var
  // -class pn: list only "source preamble, rule none"; sp: only "source
  // statement, rule prologue". Empty: both.
  GClass:   string;
  GSources: TDictionary<string, string>;
  GTexts:   TObjectDictionary<string, TStringList>;

procedure IndexSources(const Roots: string);
begin
  for var Root in Roots.Split([';']) do begin
    if (Root = '') or not TDirectory.Exists(Root) then
      Continue;
    for var Ext in ['*.pas', '*.dpr', '*.inc', '*.dpk'] do
      for var Path in TDirectory.GetFiles(Root, Ext, TSearchOption.soAllDirectories) do
        GSources.TryAdd(LowerCase(ExtractFileName(Path)), Path);
  end;
end;

function SourceLine(const FileName: string; Line: Integer; out Text: string): Boolean;
begin
  Text := '';
  var Key := LowerCase(ExtractFileName(FileName));
  var Lines: TStringList;
  if not GTexts.TryGetValue(Key, Lines) then begin
    Lines := nil;
    var Path: string;
    if GSources.TryGetValue(Key, Path) then begin
      Lines := TStringList.Create;
      try
        Lines.LoadFromFile(Path);
      except
        FreeAndNil(Lines);
      end;
    end;
    GTexts.Add(Key, Lines);
  end;
  if (Lines = nil) or (Line < 1) or (Line > Lines.Count) then
    Exit(False);
  Text := Lines[Line - 1];
  Result := True;
end;

// The line without comments, lower case, trimmed.
function Bare(const Text: string): string;
begin
  Result := Text;
  var Cut := Pos('//', Result);
  if Cut > 0 then
    Result := Copy(Result, 1, Cut - 1);
  while True do begin
    var Open := Pos('{', Result);
    if Open = 0 then
      Break;
    var Close := PosEx('}', Result, Open);
    if Close = 0 then
      Close := Length(Result);
    Delete(Result, Open, Close - Open + 1);
  end;
  Result := LowerCase(Trim(Result));
end;

function StartsWithWord(const Text, Word: string): Boolean;
begin
  if not Text.StartsWith(Word) then
    Exit(False);
  if Length(Text) = Length(Word) then
    Exit(True);
  Result := not CharInSet(Text[Length(Word) + 1], ['a'..'z', '0'..'9', '_']);
end;

function ContainsWord(const Text, Word: string): Boolean;
begin
  var At := Pos(Word, Text);
  while At > 0 do begin
    var Before := (At = 1) or not CharInSet(Text[At - 1], ['a'..'z', '0'..'9', '_']);
    if Before and StartsWithWord(Copy(Text, At, MaxInt), Word) then
      Exit(True);
    At := PosEx(Word, Text, At + 1);
  end;
  Result := False;
end;

// A line whose code is a routine's preamble: its `begin` (alone, or a routine
// written on one line), `asm`, a unit's `initialization` / `finalization`.
function OracleOf(const Text: string): TOracle;
begin
  var B := Bare(Text);
  for var Word in ['asm', 'initialization', 'finalization'] do
    if StartsWithWord(B, Word) then
      Exit(orPreamble);
  if ContainsWord(B, 'begin') then
    Exit(orPreamble);
  Result := orStatement;
end;

function HexBytes(const Bytes: array of Byte; Count: Integer): string;
begin
  Result := '';
  for var I := 0 to Count - 1 do
    Result := Result + IntToHex(Bytes[I], 2) + ' ';
  Result := Result.Trim;
end;

procedure Run(const BinaryPath: string; ListMax: Integer; ListAll: Boolean);
begin
  var Image := TPeImageFile.Create(BinaryPath);
  var Reader := TTD32FileReader.Create;
  var Keep: IInterface := Reader;
  try
    Reader.LoadFromFile(BinaryPath);
    var LineProvider: ILineRecordProvider;
    var RoutineProvider: IRoutineRangeProvider;
    if not TModuleCodeMap.PickProviders([Keep], LineProvider, RoutineProvider) then begin
      Writeln('no line records with routine ranges in ', BinaryPath);
      Exit;
    end;
    var Map := TModuleCodeMap.Build(ExtractFileName(BinaryPath), LineProvider, RoutineProvider, 0, Image.SizeOfImage);
    try
      var Mode := zmmLegacy32;
      if Image.Is64 then
        Mode := zmmLong64;
      var Counts: array[TOracle, Boolean] of Integer;
      FillChar(Counts, SizeOf(Counts), 0);
      var Shapes := TDictionary<string, Integer>.Create;
      var NotAtEntry := 0;
      var Listed := 0;
      var JumpEnds := 0;
      var JumpListed := 0;
      try
        for var R in Map.Routines do begin
          if (R.FirstLine < 0) or (R.LineCount = 0) then
            Continue;
          var Entry := Map.Lines[R.FirstLine];
          if Entry.Rva <> R.StartRva then begin
            Inc(NotAtEntry);
            Continue;
          end;
          var FileName := Map.Files[Entry.FileIndex].Name;
          var Text: string;
          var Oracle := orNoSource;
          if SourceLine(FileName, Entry.Line, Text) then
            Oracle := OracleOf(Text);
          var Bytes: array[0..15] of Byte;
          FillChar(Bytes, SizeOf(Bytes), 0);
          var Got := Image.Read(Image.ImageBase + R.StartRva, @Bytes[0], Length(Bytes));
          var Prologue := StartsWithPreambleInstruction(Bytes, Got, Image.Is64);
          Inc(Counts[Oracle, Prologue]);
          var Insn: TZydisInstruction;
          var InsnText: string := '?';
          if ZydisDecodeOne(Mode, Image.ImageBase + R.StartRva, Bytes[0], Got, Insn) then
            InsnText := Insn.Text;
          var Mnemonic := InsnText;
          var Space := Pos(' ', Mnemonic);
          if Space > 0 then
            Mnemonic := Copy(Mnemonic, 1, Space - 1);
          var ShapeKey := Format('%-9s %-5s %s', [IfThen(Oracle = orPreamble, 'preamble', IfThen(Oracle =
            orStatement, 'statement', 'nosource')), IfThen(Prologue, 'prol', 'none'), Mnemonic]);
          var N := 0;
          Shapes.TryGetValue(ShapeKey, N);
          Shapes.AddOrSetValue(ShapeKey, N + 1);
          // A preamble record that ends with an unconditional jump: the body
          // does not start at the next record's address.
          if Prologue and (R.LineCount > 1) and (Entry.CodeLength > 0) and (Entry.CodeLength <= 512) then begin
            var Code: TBytes;
            SetLength(Code, Entry.CodeLength + 16);
            var Have := Image.Read(Image.ImageBase + R.StartRva, @Code[0], Length(Code));
            var Ofs := 0;
            var LastKind := zikOther;
            while (Ofs < Integer(Entry.CodeLength)) and (Ofs < Have) do begin
              var Detail: TZydisInstructionDetail;
              if not ZydisDecodeDetail(Mode, Image.ImageBase + R.StartRva + UInt64(Ofs), Code[Ofs], Have - Ofs, Detail) then
                Break;
              LastKind := Detail.Kind;
              Inc(Ofs, Detail.Length);
            end;
            if (Ofs = Integer(Entry.CodeLength)) and (LastKind = zikJumpDirect) then begin
              Inc(JumpEnds);
              if JumpListed < 10 then begin
                Inc(JumpListed);
                Writeln(Format('JEND %s  %s:%d  |  %s', [R.Name, FileName, Entry.Line, Trim(Text)]));
              end;
            end;
          end;
          var Disagrees := (Oracle <> orNoSource) and ((Oracle = orPreamble) <> Prologue);
          if Disagrees and SameText(GClass, 'pn') then
            Disagrees := Oracle = orPreamble
          else if Disagrees and SameText(GClass, 'sp') then
            Disagrees := Oracle = orStatement;
          if (Disagrees or ListAll) and (Listed < ListMax) then begin
            Inc(Listed);
            Writeln(Format('%s %s  %s:%d  [%s]  %s  |  %s', [IfThen(Disagrees, 'DIFF', '    '), R.Name, FileName,
              Entry.Line, HexBytes(Bytes, Insn.Length), InsnText, Trim(Text)]));
            if Disagrees then begin
              var Records := '';
              for var K := R.FirstLine to R.FirstLine + R.LineCount - 1 do begin
                if K - R.FirstLine >= 5 then
                  Break;
                Records := Records + Format(' %d@+%d(%d)', [Map.Lines[K].Line, Map.Lines[K].Rva - R.StartRva,
                  Map.Lines[K].CodeLength]);
              end;
              Writeln('       records:' + Records);
            end;
          end;
        end;
        Writeln;
        Writeln(BinaryPath);
        Writeln(Format('  routines with the first record at the entry: %d (first record elsewhere: %d)',
          [Counts[orNoSource, False] + Counts[orNoSource, True] + Counts[orPreamble, False] + Counts[orPreamble, True] +
          Counts[orStatement, False] + Counts[orStatement, True], NotAtEntry]));
        Writeln(Format('  source preamble  : rule prologue %6d   rule none %6d', [Counts[orPreamble, True],
          Counts[orPreamble, False]]));
        Writeln(Format('  source statement : rule prologue %6d   rule none %6d', [Counts[orStatement, True],
          Counts[orStatement, False]]));
        Writeln(Format('  no source        : rule prologue %6d   rule none %6d', [Counts[orNoSource, True],
          Counts[orNoSource, False]]));
        Writeln(Format('  prologue records that end with a jmp: %d', [JumpEnds]));
        Writeln('  shapes (source class, rule, first mnemonic):');
        var Keys := Shapes.Keys.ToArray;
        TArray.Sort<string>(Keys);
        for var Key in Keys do
          Writeln(Format('    %-40s %6d', [Key, Shapes[Key]]));
      finally
        Shapes.Free;
      end;
    finally
      Map.Free;
    end;
  finally
    Keep := nil;
    Image.Free;
  end;
end;

begin
  try
    if ParamCount < 1 then begin
      Writeln('Usage: RoutineEntryProbe.exe <exe-or-bpl> -src <dir>[;<dir>...] [-list N] [-class pn|sp] [-all]');
      ExitCode := 2;
      Exit;
    end;
    GSources := TDictionary<string, string>.Create;
    GTexts := TObjectDictionary<string, TStringList>.Create([doOwnsValues]);
    try
      var Roots := '';
      var ListMax := 40;
      var ListAll := False;
      var I := 2;
      while I <= ParamCount do begin
        if SameText(ParamStr(I), '-src') and (I < ParamCount) then begin
          Inc(I);
          Roots := ParamStr(I);
        end else if SameText(ParamStr(I), '-list') and (I < ParamCount) then begin
          Inc(I);
          ListMax := StrToIntDef(ParamStr(I), ListMax);
        end else if SameText(ParamStr(I), '-class') and (I < ParamCount) then begin
          Inc(I);
          GClass := ParamStr(I);
        end else if SameText(ParamStr(I), '-all') then begin
          ListAll := True;
          ListMax := MaxInt;
        end;
        Inc(I);
      end;
      ZydisTryLoad(ResolveZydisDllPathForThisExe);
      IndexSources(Roots);
      Run(ParamStr(1), ListMax, ListAll);
    finally
      GTexts.Free;
      GSources.Free;
    end;
  except
    on E: Exception do begin
      Writeln(E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
