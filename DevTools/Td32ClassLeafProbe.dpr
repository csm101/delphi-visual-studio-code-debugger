program Td32ClassLeafProbe;

// What tells an old-style `object` from a class and from an interface in TD32:
// all three are written with the class leaf ($0004).
//
//   Td32ClassLeafProbe.exe <pe-file> <type name> [<type name> ...]
//   Td32ClassLeafProbe.exe <pe-file> -census
//
// For each name: the fixed part of its record, its raw bytes and those of its
// field list, the method lists it names, and the chain of its ancestors.
// -census counts the class records of the whole file by property word and by
// what their ancestors lead to, and names some of each group.

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.Generics.Collections,
  DebugInfoTypes in '..\DebuggerCore\DebugInfoTypes.pas',
  TD32FileReader in '..\DebuggerCore\TD32FileReader.pas';

function RawBytes(Data: PByte; Len: Integer): string;
begin
  Result := '';
  for var I := 0 to Len - 1 do
    Result := Result + IntToHex(Data[I], 2) + ' ';
end;

// What the ancestors lead to: a chain that ends at TObject is a class.
function Ancestors(Reader: TTD32FileReader; Rec: TTD32TypeRecord): string;
begin
  Result := Rec.Name;
  for var Depth := 0 to 64 do begin
    if Rec.BaseClassId = 0 then
      Exit;
    if not Reader.GetTypeRecord(Rec.BaseClassId, Rec) then
      Exit(Result + ' < (no record)');
    Result := Result + ' < ' + Rec.Name;
  end;
end;

// LF_METHOD: leaf u16, count u16, method list u32, name u32.
procedure WriteMethodLists(Reader: TTD32FileReader; Fields: PByte; Len: Integer);
const
  LF_METHOD      = $0408;
  LF_METHOD_SIZE = 12;
begin
  var Pos := 0;
  while Pos + LF_METHOD_SIZE <= Len do begin
    if PWord(Fields + Pos)^ <> LF_METHOD then begin
      Inc(Pos, 2);
      Continue;
    end;
    var List: PByte;
    var ListLen: Integer;
    if Reader.GetTypeRecordPayload(PCardinal(Fields + Pos + 4)^, List, ListLen) then
      Writeln('    method ', Reader.DiagResolveName(PCardinal(Fields + Pos + 8)^), ': ', RawBytes(List, ListLen));
    Inc(Pos, LF_METHOD_SIZE);
  end;
end;

procedure Describe(Reader: TTD32FileReader; const Name: string);
begin
  var Rec: TTD32TypeRecord;
  if not Reader.FindTypeByName(Name, Rec) then begin
    Writeln(Name, ': not in the type table');
    Exit;
  end;
  Writeln(Format('%s: leaf=$%.4x size=%d members=%d property=$%.4x derived=$%x vshape=$%x reserved=$%x',
    [Name, Rec.LeafCode, Rec.Size, Length(Rec.Members), PWord(Rec.PayloadPtr + 6)^, PCardinal(Rec.PayloadPtr + 8)^,
     PCardinal(Rec.PayloadPtr + 12)^, PCardinal(Rec.PayloadPtr + 16)^]));
  Writeln('  ancestors: ', Ancestors(Reader, Rec));
  Writeln('  record:    ', RawBytes(Rec.PayloadPtr, Rec.PayloadLen));
  var Fields: PByte;
  var Len: Integer;
  if Reader.GetTypeRecordPayload(Rec.FieldListId, Fields, Len) then begin
    Writeln('  fields:    ', RawBytes(Fields, Len));
    WriteMethodLists(Reader, Fields, Len);
  end;
  for var Member in Rec.Members do
    Writeln(Format('    +%d %s: %s (type $%x, property=%s)',
      [Member.Offset, Member.Name, Member.TypeName, Member.TypeId, BoolToStr(Member.IsProperty, True)]));
end;

procedure Census(Reader: TTD32FileReader);
const
  FIRST_TYPE_ID = $1000;
  NAMED_EXAMPLES = 6;
begin
  var Counts := TDictionary<string, Integer>.Create;
  var Examples := TDictionary<string, string>.Create;
  try
    var TypeId: Cardinal := FIRST_TYPE_ID;
    var Rec: TTD32TypeRecord;
    while Reader.GetTypeRecord(TypeId, Rec) do begin
      Inc(TypeId);
      if (Rec.Kind <> tkClass) or (Rec.PayloadLen < 26) then
        Continue;
      var Chain := Ancestors(Reader, Rec);
      var Root := Chain.Substring(Chain.LastIndexOf(' ') + 1);
      if not Root.EndsWith('TObject') and not Root.EndsWith('IInterface') then
        Root := 'neither';
      var Key := Format('property=$%.4x vshape=%s own base=%s ancestors lead to %s',
        [PWord(Rec.PayloadPtr + 6)^, BoolToStr(PCardinal(Rec.PayloadPtr + 12)^ <> 0, True),
         BoolToStr(Rec.BaseClassId <> 0, True), Root]);
      var Count: Integer;
      if not Counts.TryGetValue(Key, Count) then
        Count := 0;
      Counts.AddOrSetValue(Key, Count + 1);
      if Count = 0 then
        Examples.Add(Key, Rec.Name)
      else if Count < NAMED_EXAMPLES then
        Examples[Key] := Examples[Key] + ', ' + Rec.Name;
    end;
    for var Key in Counts.Keys do
      Writeln(Format('%6d  %s: %s', [Counts[Key], Key, Examples[Key]]));
  finally
    Examples.Free;
    Counts.Free;
  end;
end;

begin
  if ParamCount < 2 then begin
    Writeln('usage: Td32ClassLeafProbe.exe <pe-file> <type name>... | -census');
    Halt(1);
  end;
  try
    var Reader := TTD32FileReader.Create;
    try
      Reader.LoadFromFile(ParamStr(1));
      if SameText(ParamStr(2), '-census') then
        Census(Reader)
      else
        for var I := 2 to ParamCount do
          Describe(Reader, ParamStr(I));
    finally
      Reader.Free;
    end;
  except
    on E: Exception do begin
      Writeln('ERROR ', E.ClassName, ': ', E.Message);
      Halt(2);
    end;
  end;
end.
