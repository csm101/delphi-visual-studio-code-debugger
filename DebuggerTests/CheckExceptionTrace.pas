unit CheckExceptionTrace;

// Says WHERE the runner raised EIntOverflow / ERangeError, including the ones
// the engine caught.
//
// The runner is compiled with range and overflow checking, like the two
// shipped front ends (RunTests.cfg). A check exception that reaches a test
// fails it with "Integer overflow" and no address; one that a `try..except` of
// the engine swallows does not fail anything and still changes the answer (a
// symbol "not found", a value "unreadable"). This unit records both: with
// RUNTESTS_TRACE_CHECKS=1 in the environment a vectored exception handler notes
// every raise of the two classes with its call stack, and the runner writes the
// distinct sites, resolved through RunTests.map, to
// `CheckExceptions_<pid>.txt` beside the executable when it ends. Without the
// variable nothing is installed.

interface

/// <summary>Starts recording every EIntOverflow and ERangeError raised in this
/// process, caught or not, when RUNTESTS_TRACE_CHECKS is set to 1. Does
/// nothing otherwise.</summary>
procedure StartCheckExceptionTraceIfAsked;

/// <summary>Stops recording and writes the distinct raise sites, with their
/// call stacks resolved to source lines through the runner's .map, to
/// CheckExceptions_&lt;pid&gt;.txt beside the executable. Writes nothing when
/// the trace was not started or nothing was raised.</summary>
procedure WriteCheckExceptionReport;

implementation

uses
  Winapi.Windows,
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.SyncObjs,
  DebugInfoTypes,
  MapFileReader;

const
  DELPHI_EXCEPTION_CODE = $0EEDFADE;
  MAX_CAPTURED_FRAMES   = 62;
  MAX_REPORTED_FRAMES   = 24;

type
  TRecordedRaise = record
    ExceptionClass: string;
    // Addresses inside this executable, innermost first, as RVAs. The first is
    // the address the exception was raised AT (the checked statement).
    Rvas: TArray<UInt64>;
  end;

var
  GHandler:   Pointer;
  GLock:      TCriticalSection;
  GRaises:    TList<TRecordedRaise>;
  GImageBase: UInt64;
  GImageSize: UInt64;

function RtlCaptureStackBackTrace(FramesToSkip, FramesToCapture: DWORD; BackTrace: Pointer;
  BackTraceHash: PDWORD): Word; stdcall; external kernel32 name 'RtlCaptureStackBackTrace';

function AddVectoredExceptionHandler(First: ULONG; Handler: Pointer): Pointer; stdcall;
  external kernel32 name 'AddVectoredExceptionHandler';

function RemoveVectoredExceptionHandler(Handle: Pointer): ULONG; stdcall;
  external kernel32 name 'RemoveVectoredExceptionHandler';

function IsInThisImage(Address: UInt64): Boolean;
begin
  if Address < GImageBase then
    Exit(False);
  Result := Address - GImageBase < GImageSize;
end;

function CheckExceptionHandler(Info: PExceptionPointers): Longint; stdcall;
begin
  Result := 0; // EXCEPTION_CONTINUE_SEARCH: this handler only observes
  var Rec := Info.ExceptionRecord;
  if (Rec.ExceptionCode <> DELPHI_EXCEPTION_CODE) or (Rec.NumberParameters < 2) then
    Exit;
  var Raised := TObject(Rec.ExceptionInformation[1]);
  if not ((Raised is EIntOverflow) or (Raised is ERangeError)) then
    Exit;

  var Captured: array[0..MAX_CAPTURED_FRAMES - 1] of Pointer;
  var CapturedCount := RtlCaptureStackBackTrace(1, MAX_CAPTURED_FRAMES, @Captured[0], nil);

  var Entry: TRecordedRaise;
  Entry.ExceptionClass := Raised.ClassName;
  Entry.Rvas := [];
  var RaisedAt := UInt64(Rec.ExceptionInformation[0]);
  if IsInThisImage(RaisedAt) then
    Entry.Rvas := [RaisedAt - GImageBase];
  for var I := 0 to Integer(CapturedCount) - 1 do begin
    var Frame := UInt64(NativeUInt(Captured[I]));
    if IsInThisImage(Frame) and (Frame <> RaisedAt) then
      Entry.Rvas := Entry.Rvas + [Frame - GImageBase];
  end;

  GLock.Enter;
  try
    GRaises.Add(Entry);
  finally
    GLock.Leave;
  end;
end;

procedure StartCheckExceptionTraceIfAsked;
begin
  if GetEnvironmentVariable('RUNTESTS_TRACE_CHECKS') <> '1' then
    Exit;
  if GHandler <> nil then
    Exit;
  GImageBase := HInstance;
  var Dos := PImageDosHeader(HInstance);
  var Nt := PImageNtHeaders(NativeUInt(HInstance) + NativeUInt(Dos._lfanew));
  GImageSize := Nt.OptionalHeader.SizeOfImage;
  GLock := TCriticalSection.Create;
  GRaises := TList<TRecordedRaise>.Create;
  GHandler := AddVectoredExceptionHandler(1, @CheckExceptionHandler);
end;

function SiteKey(const Entry: TRecordedRaise): string;
begin
  Result := Entry.ExceptionClass;
  for var I := 0 to High(Entry.Rvas) do begin
    if I >= MAX_REPORTED_FRAMES then
      Break;
    Result := Result + ':' + IntToHex(Entry.Rvas[I], 8);
  end;
end;

function DescribeFrame(Map: TMapFile; Rva: UInt64; IsRaiseAddress: Boolean; out Text: string): Boolean;
// A return address belongs to the statement BEFORE it; the raise address is
// already the checked statement's own.
begin
  var Lookup := Rva;
  if not IsRaiseAddress then
    Dec(Lookup);
  var Loc: TSourceLocation;
  if not Map.RvaToSourceLine(Lookup, Loc) then
    Exit(False);
  var Routine: string := '?';
  Map.RvaToFunctionName(Lookup, Routine);
  Text := Format('%s:%d  %s', [Loc.SourceFile, Loc.Line, Routine]);
  Result := True;
end;

procedure WriteCheckExceptionReport;
begin
  if GHandler = nil then
    Exit;
  // Stop first: resolving the addresses must not record its own exceptions.
  RemoveVectoredExceptionHandler(GHandler);
  GHandler := nil;
  if GRaises.Count = 0 then
    Exit;

  var Counts := TDictionary<string, Integer>.Create;
  var Order := TList<TRecordedRaise>.Create;
  var Report := TStringList.Create;
  var Map := TMapFile.Create;
  try
    for var Entry in GRaises do begin
      var Key := SiteKey(Entry);
      var Seen := 0;
      if not Counts.TryGetValue(Key, Seen) then
        Order.Add(Entry);
      Counts.AddOrSetValue(Key, Seen + 1);
    end;

    var MapPath := ChangeFileExt(ParamStr(0), '.map');
    var HaveMap := FileExists(MapPath);
    if HaveMap then begin
      Map.LoadFromFile(MapPath, ReadPEPreferredBase(ParamStr(0)));
      Map.WaitForIndex;
    end;
    Report.Add(Format('%d check exception(s) raised, %d distinct site(s). Filter: "%s"',
      [GRaises.Count, Order.Count, GetEnvironmentVariable('RUNTESTS_ONLY')]));
    if not HaveMap then
      Report.Add('No ' + MapPath + ': addresses are not resolved (RunTests.cfg asks for it with -GD).');
    for var Entry in Order do begin
      Report.Add('');
      Report.Add(Format('%d x %s', [Counts[SiteKey(Entry)], Entry.ExceptionClass]));
      if Length(Entry.Rvas) = 0 then begin
        Report.Add('    (raised outside this executable)');
        Continue;
      end;
      var Shown := 0;
      for var I := 0 to High(Entry.Rvas) do begin
        if Shown >= MAX_REPORTED_FRAMES then
          Break;
        var Text: string;
        if not HaveMap then
          Break;
        if not DescribeFrame(Map, Entry.Rvas[I], I = 0, Text) then
          Continue;
        if Text.StartsWith('DUnitX.', True) then
          Break;
        if Shown = 0 then
          Report.Add('    at ' + Text)
        else
          Report.Add('    <- ' + Text);
        Inc(Shown);
      end;
      if Shown = 0 then
        Report.Add(Format('    (no line information; raised at RVA $%x)', [Entry.Rvas[0]]));
    end;
    Report.SaveToFile(Format('%sCheckExceptions_%d.txt', [ExtractFilePath(ParamStr(0)), GetCurrentProcessId]));
  finally
    Map.Free;
    Report.Free;
    Order.Free;
    Counts.Free;
  end;
end;

end.
