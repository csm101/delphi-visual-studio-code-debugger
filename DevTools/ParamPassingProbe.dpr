program ParamPassingProbe;

// How is each parameter of a routine recorded, in every place that says
// anything about it? For questions such as "is this `const` record parameter a
// pointer or the record itself", where one table alone does not answer.
//
//   ParamPassingProbe.exe <exe-or-bpl> <text in the routine's name> [-tally]
//
// For every routine whose name contains the text it prints
//   * the routine's own type record: the calling convention byte and the
//     declared parameter types (TD32 LF_ARGLIST), with the leaf code of each;
//   * its mangled name, which states how each parameter is passed;
//   * each local symbol: offset, type, leaf code, size, parameter status, and
//     what the reader makes of its slot: the value or a pointer to it (and the
//     address from which the pointer is there, when it arrives in a register);
//   * the same symbol as the .rsm tags it, when a .rsm lies beside the binary:
//     the kind ($22 is a by-reference parameter) and the offset.
//
// The routine's RVA is what Disasm.exe takes to show its code. With -tally only
// the number of slots of each kind is printed, and every slot nothing settles:
// the check that the rule holds on a large real binary.
//
// Reads files only; runs nothing.

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.StrUtils, System.Generics.Collections,
  TD32FileReader in '..\DebuggerCore\TD32FileReader.pas',
  RsmFileReader in '..\DebuggerCore\RsmFileReader.pas',
  DebugInfoTypes in '..\DebuggerCore\DebugInfoTypes.pas';

function TypeText(Td: TTD32FileReader; TypeId: Cardinal): string;
begin
  var Rec: TTD32TypeRecord;
  if not Td.GetTypeRecord(TypeId, Rec) then
    Exit(Format('%s ($%x)', [Td.GetTypeName(TypeId), TypeId]));
  Result := Format('%s ($%x leaf $%.4x size %d)', [Td.GetTypeName(TypeId), TypeId, Rec.LeafCode, Rec.Size]);
end;

function StatusText(Status: TSymbolParamStatus): string;
begin
  case Status of
    spsLocal:     Result := 'local';
    spsParameter: Result := 'PARAM';
  else
    Result := 'unknown';
  end;
end;

function SlotText(const L: TLocalSymbol): string;
begin
  case L.SlotContent of
    spValue:     Result := 'value';
    spPointer:   Result := 'pointer';
    spUndecided: Result := 'undecided';
  else
    Result := '-';
  end;
  if L.SlotStoredRva <> 0 then
    Result := Result + Format(' (from $%x)', [L.SlotStoredRva]);
end;

procedure ReportSignature(Td: TTD32FileReader; const Routine: TRoutineRange);
begin
  var Params: TArray<TMethodParam>;
  var HasSelf: Boolean;
  if not Td.TryGetProcSignatureByRva(Routine.StartRva, Params, HasSelf) then begin
    Writeln('  signature: none');
    Exit;
  end;
  var CallConv: Byte;
  var Mangled: string;
  if Td.DiagSignature(Routine.StartRva, CallConv, Mangled) then
    Writeln(Format('  convention $%.2x  %s', [CallConv, Mangled]));
  Writeln(Format('  signature: %d parameter(s)%s', [Length(Params), IfThen(HasSelf, ' and Self', '')]));
  for var Param in Params do
    Writeln('    declared ', TypeText(Td, Param.TypeId));
end;

procedure ReportSymbols(Td: TTD32FileReader; const Routine: TRoutineRange);
begin
  var Locals: TArray<TLocalSymbol>;
  if not Td.GetLocalsForFunctionByRva(Routine.StartRva, Locals) then
    Exit;
  for var L in Locals do
    Writeln(Format('    td32 %-14s off=%-5d reg=$%-4x %-7s slot=%-12s %s',
      [L.Name, L.RbpOffset, L.RegId, StatusText(L.ParamStatus), SlotText(L), TypeText(Td, Cardinal(L.TypeId))]));
end;

procedure ReportRsm(Rsm: TRsmFile; const Routine: TRoutineRange);
begin
  var Locals: TArray<TLocalSymbol>;
  if (Rsm = nil) or not Rsm.GetLocalsForFunction(Routine.Name, Locals) then
    Exit;
  for var L in Locals do
    Writeln(Format('    rsm  %-14s off=%-5d %-9s %-7s direct=%d %s',
      [L.Name, L.RbpOffset, IfThen(L.Kind = lkVarParam, 'BY-REF', 'by-value'), StatusText(L.ParamStatus),
       Ord(L.UseDirectOffset), L.TypeHint]));
end;

procedure ReportTally(Td: TTD32FileReader; const Routines: TArray<TRoutineRange>);
begin
  var Counts := TDictionary<string, Integer>.Create;
  try
    for var Routine in Routines do begin
      var Locals: TArray<TLocalSymbol>;
      if not Td.GetLocalsForFunctionByRva(Routine.StartRva, Locals) then
        Continue;
      for var L in Locals do begin
        var Text := SlotText(L);
        if L.SlotContent = spPointer then
          Text := 'pointer';
        var Count := 0;
        Counts.TryGetValue(Text, Count);
        Counts.AddOrSetValue(Text, Count + 1);
        if L.SlotContent = spUndecided then
          Writeln(Format('  %s  rva $%x  %s off=%d  %s',
            [Routine.Name, Routine.StartRva, L.Name, L.RbpOffset, TypeText(Td, Cardinal(L.TypeId))]));
      end;
    end;
    for var Entry in Counts do
      Writeln(Format('%8d  %s', [Entry.Value, Entry.Key]));
  finally
    Counts.Free;
  end;
end;

begin
  if ParamCount < 2 then begin
    Writeln('usage: ParamPassingProbe.exe <exe-or-bpl> <text in the routine''s name> [-tally]');
    Halt(1);
  end;
  var Td := TTD32FileReader.Create;
  var Rsm: TRsmFile := nil;
  try
    Td.LoadFromFile(ParamStr(1));
    Td.ExposeLocals := True;
    if SameText(ParamStr(3), '-tally') then begin
      ReportTally(Td, Td.RoutinesNamedLike(ParamStr(2)));
      Exit;
    end;
    var RsmPath := ChangeFileExt(ParamStr(1), '.rsm');
    if FileExists(RsmPath) then begin
      Rsm := TRsmFile.Create;
      Rsm.LoadFromFile(RsmPath);
      Rsm.WaitForIndex;
    end;
    for var Routine in Td.RoutinesNamedLike(ParamStr(2)) do begin
      Writeln(Format('%s  rva $%x', [Routine.Name, Routine.StartRva]));
      ReportSignature(Td, Routine);
      ReportSymbols(Td, Routine);
      ReportRsm(Rsm, Routine);
    end;
  finally
    Rsm.Free;
    Td.Free;
  end;
end.
