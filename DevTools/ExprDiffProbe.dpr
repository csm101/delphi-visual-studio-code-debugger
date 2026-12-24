program ExprDiffProbe;

{$APPTYPE CONSOLE}

// The same expressions, at the same stops, through several versions of the
// debugger: what did an older version answer right that a newer one refuses or
// answers differently? Run before every release
// (docs/HOW_TO_CREATE_A_NEW_RELEASE.md); docs/TEST_CATALOG.md says what the
// case files cover.
//
//   ExprDiffProbe <workDir> [options] <name>=<server.exe>[,<adapter.exe>] ...
//
//   workDir       copies of the programs go into workDir\ExprDiff, which is
//                 emptied first
//   name=...      a version; the LAST one is the version under examination, the
//                 others are what it is compared with. The adapter is needed for
//                 the sections with via=dap; without one it is looked for in
//                 mca-software.delphi-debugger beside the server, where a release
//                 has it.
//   -cases F      a case file; may be repeated (default: every *.cases of
//                 DevTools\ExprDiff)
//   -jobs N       sessions at a time (default: half the processors, 4 to 16)
//   -only TEXT    only the sections whose sample, marker or build contains TEXT
//   -table F      writes every answer of every version to F, tab-separated
//
// Every answer is judged against the value the case file states, which comes from
// the SOURCE of the program and never from an older version. Exit code: 0 nothing
// to look at, 1 something listed under REGRESSIONS or WRONG VALUES, 2 the sweep
// itself failed.
//
// A case file:
//
//   @sample OldObjectSample           a fixture: DebuggerTests\TestTarget\Win32
//                                     and Win64, \Debug and \RsmOnly
//   @sample DptHello folder=C:\some\folder   one folder, 32-bit, any program
//   @stop Source.dpr MARKER [builds=full,td32,rsm,map] [bits=32,64] [via=dap]
//         [args="..."] [condition="..."]   (one line; MARKER may be a line number,
//         and MARKER#3 is the third line that has it)
//   expression => value               `*` and `?` in the value are wildcards
//   expression => <refused>           there is no value: any answer is a wrong one
//   local Name => value               the row of get_locals
//   expand Expr / Child / Child => value   the rows below a value; the groups
//                                     `fields` and `properties` are looked through
//   assign Name / Child := New => value    writes a local or what is below it, then
//                                     evaluates it (via=dap)
//   stopped => yes                    with a condition: does it stop?
//   ! rsm,map64: reason               the line above is refused on purpose there
//
// Builds: full = TD32, .map and .rsm; td32 = the TD32 in the executable alone;
// rsm = .rsm and .map, no TD32; map = a .map alone. In a flat folder "full" and
// "td32map" (the executable and its .map) exist.

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.JSON, System.IOUtils, System.Diagnostics,
  System.Generics.Collections, System.SyncObjs, System.Masks, System.Math, System.StrUtils,
  TestTempDirs in '..\DebuggerTests\TestTempDirs.pas',
  DapClient in '..\DebuggerTests\DapClient.pas';

const
  CALL_TIMEOUT_MS = 60000;
  STOP_TIMEOUT_MS = 30000;
  WORK_FOLDER     = 'ExprDiff';
  REFUSED_WANTED  = '<refused>';
  ALL_BUILDS: array[0..3] of string = ('full', 'td32', 'rsm', 'map');

type
  TVerdict = (vdRight, vdRefused, vdWrong);
  TCaseKind = (ckEvaluate, ckLocal, ckExpand, ckAssign, ckStopped);

  TAccepted = record
    Builds: TArray<string>;
    Reason: string;
  end;

  TCase = record
    Kind:     TCaseKind;
    Text:     string;            // as written, for the report
    Path:     TArray<string>;
    NewValue: string;
    Wanted:   string;
    Accepted: TArray<TAccepted>;
  end;

  TSection = class
    Sample, Folder, Source, Marker, Args, Condition: string;
    Builds: TArray<string>;
    Bits:   TArray<string>;
    ViaDap: Boolean;
    Cases:  TArray<TCase>;
  end;

  TServer = record
    Name, Exe, Adapter: string;
  end;

  TAnswer = record
    Given:  Boolean;
    Text:   string;
    class function Value(const S: string): TAnswer; static;
    class function Refusal(const S: string): TAnswer; static;
  end;

  // One program in one build under one version: the sections run in turn on a
  // copy of its own.
  TJob = class
    Server:   Integer;
    Build:    string;
    Bits:     string;
    Sections: TArray<TSection>;
  end;

  /// <summary>What a section needs from a front end.</summary>
  TFrontEnd = class abstract
  public
    function StopAt(const Exe: string; Section: TSection; const SourceFile: string; Line: Integer): Boolean; virtual; abstract;
    // On to a later stop of the same run. False when it is not reached: the program
    // is then started again.
    function MoveOnTo(Section: TSection; const SourceFile: string; Line: Integer): Boolean; virtual;
    function Evaluate(const Expr: string): TAnswer; virtual; abstract;
    function Local(const Name: string): TAnswer; virtual; abstract;
    function Expand(const Path: TArray<string>): TAnswer; virtual; abstract;
    function Assign(const Path: TArray<string>; const NewValue: string): TAnswer; virtual; abstract;
  end;

  TMcpFrontEnd = class(TFrontEnd)
  private
    FProc: TProcessInformation;
    FInWrite, FOutRead: THandle;
    FPending: TBytes;
    FNextId: Integer;
    procedure Send(const Line: string);
    function  ReadLine: string;
    function  Call(const Method: string; Params: TJSONObject): TJSONObject;
    function  Tool(const Name: string; Args: TJSONObject): TJSONValue;
    function  ChildRow(const Handle, Name: string; Depth: Integer): TJSONObject;
    function  RowAnswer(Row: TJSONValue): TAnswer;
    function  RunToLine(Section: TSection; const SourceFile: string; Line: Integer): Boolean;
  public
    constructor Create(const Exe: string);
    destructor Destroy; override;
    function StopAt(const Exe: string; Section: TSection; const SourceFile: string; Line: Integer): Boolean; override;
    function MoveOnTo(Section: TSection; const SourceFile: string; Line: Integer): Boolean; override;
    function Evaluate(const Expr: string): TAnswer; override;
    function Local(const Name: string): TAnswer; override;
    function Expand(const Path: TArray<string>): TAnswer; override;
    function Assign(const Path: TArray<string>; const NewValue: string): TAnswer; override;
  end;

  TDapFrontEnd = class(TFrontEnd)
  private
    FClient: TDapClient;
    FFrame:  Integer;
    function ContainerOf(const Path: TArray<string>; Upto: Integer; First: Integer): Integer;
    function ChildReference(Container: Integer; const Name: string): Integer;
    function RowIn(Container: Integer; const Name: string; Depth: Integer; out Holder: Integer): TJSONObject;
  public
    constructor Create(const Adapter: string);
    destructor Destroy; override;
    function StopAt(const Exe: string; Section: TSection; const SourceFile: string; Line: Integer): Boolean; override;
    function Evaluate(const Expr: string): TAnswer; override;
    function Local(const Name: string): TAnswer; override;
    function Expand(const Path: TArray<string>): TAnswer; override;
    function Assign(const Path: TArray<string>; const NewValue: string): TAnswer; override;
  end;

var
  GServers:  TArray<TServer>;
  GSections: TObjectList<TSection>;
  GAnswers:  TDictionary<string, TAnswer>;   // "server|build|bits|section|case"
  GFailures: TStringList;
  GLock:     TCriticalSection;
  // Children inherit every inheritable handle of the moment, the pipes of a
  // neighbour included: one start at a time.
  GStartLock: TCriticalSection;
  GRepoRoot: string;

class function TAnswer.Value(const S: string): TAnswer;
begin
  Result.Given := True;
  Result.Text  := S;
end;

class function TAnswer.Refusal(const S: string): TAnswer;
begin
  Result.Given := False;
  Result.Text  := S;
end;

{ TFrontEnd }

function TFrontEnd.MoveOnTo(Section: TSection; const SourceFile: string; Line: Integer): Boolean;
begin
  Result := False;
end;

{ TMcpFrontEnd }

constructor TMcpFrontEnd.Create(const Exe: string);
begin
  inherited Create;
  FNextId := 1;
  GStartLock.Acquire;
  try
    var Sec := Default(TSecurityAttributes);
    Sec.nLength := SizeOf(Sec);
    Sec.bInheritHandle := True;
    var ChildIn, ChildOut: THandle;
    if not CreatePipe(ChildIn, FInWrite, @Sec, 0) or not CreatePipe(FOutRead, ChildOut, @Sec, 0) then
      RaiseLastOSError;
    SetHandleInformation(FInWrite, HANDLE_FLAG_INHERIT, 0);
    SetHandleInformation(FOutRead, HANDLE_FLAG_INHERIT, 0);
    var Startup := Default(TStartupInfo);
    Startup.cb := SizeOf(Startup);
    Startup.dwFlags := STARTF_USESTDHANDLES;
    Startup.hStdInput  := ChildIn;
    Startup.hStdOutput := ChildOut;
    var CommandLine := '"' + Exe + '"';
    UniqueString(CommandLine);
    var Started := CreateProcess(nil, PChar(CommandLine), nil, nil, True, CREATE_NO_WINDOW, nil,
      PChar(ExtractFileDir(Exe)), Startup, FProc);
    CloseHandle(ChildIn);
    CloseHandle(ChildOut);
    if not Started then
      RaiseLastOSError;
  finally
    GStartLock.Release;
  end;
  Call('initialize', TJSONObject.Create).Free;
end;

destructor TMcpFrontEnd.Destroy;
begin
  try
    if FProc.hProcess <> 0 then
      Tool('terminate_debuggee', nil).Free;
  except
    // The server is gone; the handles still have to be closed.
  end;
  if FInWrite <> 0 then
    CloseHandle(FInWrite);
  if FProc.hProcess <> 0 then begin
    if WaitForSingleObject(FProc.hProcess, 5000) <> WAIT_OBJECT_0 then
      TerminateProcess(FProc.hProcess, 1);
    WaitForSingleObject(FProc.hProcess, 5000);
    CloseHandle(FProc.hThread);
    CloseHandle(FProc.hProcess);
  end;
  if FOutRead <> 0 then
    CloseHandle(FOutRead);
  inherited;
end;

procedure TMcpFrontEnd.Send(const Line: string);
begin
  var Bytes := TEncoding.UTF8.GetBytes(Line + #10);
  var Written: DWORD;
  if not WriteFile(FInWrite, Bytes[0], Length(Bytes), Written, nil) then
    raise Exception.Create('the server does not read any more');
end;

function TMcpFrontEnd.ReadLine: string;
begin
  var Deadline := GetTickCount64 + CALL_TIMEOUT_MS;
  while True do begin
    for var I := 0 to High(FPending) do
      if FPending[I] = 10 then begin
        Result := TEncoding.UTF8.GetString(FPending, 0, I);
        Delete(FPending, 0, I + 1);
        Exit;
      end;
    var Waiting: DWORD := 0;
    if not PeekNamedPipe(FOutRead, nil, 0, nil, @Waiting, nil) then
      raise Exception.Create('the server has ended');
    if Waiting = 0 then begin
      if GetTickCount64 > Deadline then
        raise Exception.Create('no answer');
      Sleep(1);
      Continue;
    end;
    var Had := Length(FPending);
    SetLength(FPending, Had + Integer(Waiting));
    var Got: DWORD;
    if not ReadFile(FOutRead, FPending[Had], Waiting, Got, nil) then
      raise Exception.Create('the server has ended');
    SetLength(FPending, Had + Integer(Got));
  end;
end;

function TMcpFrontEnd.Call(const Method: string; Params: TJSONObject): TJSONObject;
begin
  var Id := FNextId;
  Inc(FNextId);
  var Request := TJSONObject.Create;
  try
    Request.AddPair('jsonrpc', '2.0');
    Request.AddPair('id', TJSONNumber.Create(Id));
    Request.AddPair('method', Method);
    Request.AddPair('params', Params);
    Send(Request.ToJSON);
  finally
    Request.Free;
  end;
  while True do begin
    var Parsed := TJSONObject.ParseJSONValue(ReadLine);
    if (Parsed is TJSONObject) and (TJSONObject(Parsed).GetValue<Integer>('id', -1) = Id) then
      Exit(TJSONObject(Parsed));
    Parsed.Free;
  end;
end;

function TMcpFrontEnd.Tool(const Name: string; Args: TJSONObject): TJSONValue;
begin
  if Args = nil then
    Args := TJSONObject.Create;
  var Params := TJSONObject.Create;
  Params.AddPair('name', Name);
  Params.AddPair('arguments', Args);
  var Reply := Call('tools/call', Params);
  try
    var Text: string;
    if not Reply.TryGetValue<string>('result.content[0].text', Text) then
      raise Exception.Create(Name + ': ' + Reply.ToJSON);
    Result := TJSONObject.ParseJSONValue(Text);
    if Result = nil then
      Result := TJSONString.Create(Text);
  finally
    Reply.Free;
  end;
end;

function TMcpFrontEnd.StopAt(const Exe: string; Section: TSection; const SourceFile: string; Line: Integer): Boolean;
begin
  var Launch := TJSONObject.Create;
  Launch.AddPair('program', Exe);
  Launch.AddPair('sourceRoot', ExtractFileDir(SourceFile));
  Launch.AddPair('stopAtEntry', TJSONBool.Create(True));
  if Section.Args <> '' then
    Launch.AddPair('args', Section.Args);
  Tool('launch_debuggee', Launch).Free;
  Result := RunToLine(Section, SourceFile, Line);
end;

function TMcpFrontEnd.MoveOnTo(Section: TSection; const SourceFile: string; Line: Integer): Boolean;
begin
  Tool('remove_all_breakpoints', nil).Free;
  Result := RunToLine(Section, SourceFile, Line);
end;

function TMcpFrontEnd.RunToLine(Section: TSection; const SourceFile: string; Line: Integer): Boolean;
begin
  var Breakpoint := TJSONObject.Create;
  Breakpoint.AddPair('sourceFile', SourceFile);
  Breakpoint.AddPair('line', TJSONNumber.Create(Line));
  if Section.Condition <> '' then
    Breakpoint.AddPair('condition', Section.Condition);
  Tool('set_breakpoint', Breakpoint).Free;
  var Wait := TJSONObject.Create;
  Wait.AddPair('timeoutMs', TJSONNumber.Create(STOP_TIMEOUT_MS));
  var State := Tool('continue_and_wait', Wait);
  try
    Result := (State.GetValue<string>('state', '') = 'stopped') and
      (State.GetValue<Integer>('location.line', 0) = Line) and
      (State.GetValue<string>('conditionError', '') = '');
  finally
    State.Free;
  end;
end;

function TMcpFrontEnd.RowAnswer(Row: TJSONValue): TAnswer;
begin
  if Row = nil then
    Exit(TAnswer.Refusal('<no such row>'));
  Result := TAnswer.Value(Row.GetValue<string>('value', ''));
end;

function TMcpFrontEnd.Evaluate(const Expr: string): TAnswer;
begin
  var Args := TJSONObject.Create;
  Args.AddPair('expression', Expr);
  var Reply := Tool('evaluate_expression', Args);
  try
    if Reply.GetValue<Boolean>('success', False) then
      Exit(TAnswer.Value(Reply.GetValue<string>('value', '')));
    Result := TAnswer.Refusal(Reply.GetValue<string>('error', Reply.ToJSON));
  finally
    Reply.Free;
  end;
end;

function TMcpFrontEnd.Local(const Name: string): TAnswer;
begin
  Result := RowAnswer(nil);
  var Rows := Tool('get_locals', nil);
  try
    if Rows is TJSONArray then
      for var Row in TJSONArray(Rows) do
        if SameText(Row.GetValue<string>('name', ''), Name) then
          Exit(RowAnswer(Row));
  finally
    Rows.Free;
  end;
end;

function TMcpFrontEnd.ChildRow(const Handle, Name: string; Depth: Integer): TJSONObject;
const
  GROUPS_DEEP = 2;
begin
  Result := nil;
  if (Handle = '') or (Depth > GROUPS_DEEP) then
    Exit;
  var Args := TJSONObject.Create;
  Args.AddPair('handle', Handle);
  var Rows := Tool('expand_variable', Args);
  try
    if not (Rows is TJSONArray) then
      Exit;
    for var Row in TJSONArray(Rows) do
      if SameText(Row.GetValue<string>('name', ''), Name) then
        Exit(TJSONObject(Row.Clone));
    for var Row in TJSONArray(Rows) do
      if Row.GetValue<Boolean>('group', False) and (Row.GetValue<string>('name', '') <> 'properties') then begin
        Result := ChildRow(Row.GetValue<string>('handle', ''), Name, Depth + 1);
        if Result <> nil then
          Exit;
      end;
    for var Row in TJSONArray(Rows) do
      if Row.GetValue<string>('name', '') = 'properties' then
        Exit(ChildRow(Row.GetValue<string>('handle', ''), Name, Depth + 1));
  finally
    Rows.Free;
  end;
end;

function TMcpFrontEnd.Expand(const Path: TArray<string>): TAnswer;
begin
  var Args := TJSONObject.Create;
  Args.AddPair('expression', Path[0]);
  var Row := Tool('evaluate_expression', Args) as TJSONObject;
  try
    if not Row.GetValue<Boolean>('success', False) then
      Exit(TAnswer.Refusal(Row.GetValue<string>('error', '')));
    for var I := 1 to High(Path) do begin
      var Child := ChildRow(Row.GetValue<string>('handle', ''), Path[I], 0);
      Row.Free;
      Row := Child;
      if Row = nil then
        Exit(TAnswer.Refusal('<no row ' + Path[I] + '>'));
    end;
    Result := RowAnswer(Row);
  finally
    Row.Free;
  end;
end;

function TMcpFrontEnd.Assign(const Path: TArray<string>; const NewValue: string): TAnswer;
begin
  raise Exception.Create('assign needs via=dap');
end;

{ TDapFrontEnd }

constructor TDapFrontEnd.Create(const Adapter: string);
begin
  inherited Create;
  FClient := TDapClient.Create;
  GStartLock.Acquire;
  try
    FClient.Start(Adapter);
  finally
    GStartLock.Release;
  end;
  FClient.Initialize.Free;
end;

destructor TDapFrontEnd.Destroy;
begin
  try
    FClient.DisconnectWith(True).Free;
  except
    // Ended already.
  end;
  FClient.Free;
  inherited;
end;

function TDapFrontEnd.StopAt(const Exe: string; Section: TSection; const SourceFile: string; Line: Integer): Boolean;

  function IfThere(const Ext: string): string;
  begin
    Result := ChangeFileExt(Exe, Ext);
    if not FileExists(Result) then
      Result := '';
  end;

begin
  var Args: TArray<string> := nil;
  if Section.Args <> '' then
    Args := [Section.Args];
  // Held at its entry: the adapter does not keep the program from running, and a
  // small one is over before the breakpoint is set.
  FClient.Launch(Exe, IfThere('.map'), IfThere('.rsm'), ExtractFileDir(SourceFile), True, Args).Free;
  FClient.WaitForInitialized;
  FClient.SetBreakpoints(SourceFile, [Line], [Section.Condition], [''], ['']).Free;
  FClient.ConfigDone.Free;
  FClient.WaitForStopped(STOP_TIMEOUT_MS).Free;
  FClient.Continue_.Free;
  try
    FClient.WaitForStopped(STOP_TIMEOUT_MS).Free;
  except
    on E: EDapError do
      Exit(False);
  end;
  FFrame := FClient.GetFrameId;
  Result := True;
end;

function TDapFrontEnd.Evaluate(const Expr: string): TAnswer;
begin
  try
    var Body := FClient.Evaluate(Expr, FFrame);
    try
      Result := TAnswer.Value(Body.GetValue<string>('result', ''));
    finally
      Body.Free;
    end;
  except
    on E: EDapError do
      Result := TAnswer.Refusal(E.Message);
  end;
end;

function TDapFrontEnd.RowIn(Container: Integer; const Name: string; Depth: Integer; out Holder: Integer): TJSONObject;
begin
  Result := nil;
  Holder := Container;
  if (Container <= 0) or (Depth > 1) then
    Exit;
  var Body := FClient.Variables(Container);
  try
    var Rows := Body.GetValue('variables') as TJSONArray;
    for var Row in Rows do
      if SameText(Row.GetValue<string>('name', ''), Name) then
        Exit(TJSONObject(Row.Clone));
    for var Group in ['fields', 'properties'] do
      for var Row in Rows do
        if SameText(Row.GetValue<string>('name', ''), Group) then begin
          Result := RowIn(Row.GetValue<Integer>('variablesReference', 0), Name, Depth + 1, Holder);
          if Result <> nil then
            Exit;
        end;
  finally
    Body.Free;
  end;
end;

function TDapFrontEnd.ChildReference(Container: Integer; const Name: string): Integer;
begin
  var Holder: Integer;
  var Row := RowIn(Container, Name, 0, Holder);
  if Row = nil then
    Exit(0);
  Result := Row.GetValue<Integer>('variablesReference', 0);
  Row.Free;
end;

function TDapFrontEnd.ContainerOf(const Path: TArray<string>; Upto, First: Integer): Integer;
begin
  Result := First;
  for var I := 0 to Upto do
    Result := ChildReference(Result, Path[I]);
end;

function TDapFrontEnd.Local(const Name: string): TAnswer;
begin
  Result := Expand([Name]);
end;

function TDapFrontEnd.Expand(const Path: TArray<string>): TAnswer;
begin
  var Holder: Integer;
  var Row := RowIn(ContainerOf(Path, High(Path) - 1, FClient.GetLocalsRef(FFrame)), Path[High(Path)], 0, Holder);
  if Row = nil then
    Exit(TAnswer.Refusal('<no such row>'));
  Result := TAnswer.Value(Row.GetValue<string>('value', ''));
  Row.Free;
end;

function TDapFrontEnd.Assign(const Path: TArray<string>; const NewValue: string): TAnswer;
begin
  var Holder: Integer;
  var Name := Path[High(Path)];
  var Row := RowIn(ContainerOf(Path, High(Path) - 1, FClient.GetLocalsRef(FFrame)), Name, 0, Holder);
  if Row = nil then
    Exit(TAnswer.Refusal('<no such row>'));
  Row.Free;
  var Reply := FClient.SetVariableRaw(Holder, Name, NewValue);
  try
    if not Reply.GetValue<Boolean>('success', False) then
      Exit(TAnswer.Refusal(Reply.GetValue<string>('message', Reply.ToJSON)));
  finally
    Reply.Free;
  end;
  Result := Evaluate(string.Join('.', Path));
end;

{ the case files }

// `name=value` and `name="value with spaces"` among words.
function OptionIn(const Line, Name, Default: string): string;
begin
  var At := (' ' + Line).IndexOf(' ' + Name + '=');
  if At < 0 then
    Exit(Default);
  Result := Line.Substring(At + Name.Length + 1);
  if Result.StartsWith('"') then
    Exit(Result.Substring(1, Result.IndexOf('"', 1) - 1));
  var Blank := Result.IndexOf(' ');
  if Blank >= 0 then
    Result := Result.Substring(0, Blank);
end;

function Trimmed(const Parts: TArray<string>): TArray<string>;
begin
  Result := Parts;
  for var I := 0 to High(Result) do
    Result[I] := Result[I].Trim;
end;

function ParsedCase(const Line, Place: string): TCase;
begin
  Result := Default(TCase);
  var Arrow := Line.LastIndexOf(' => ');
  if Arrow < 0 then
    raise Exception.Create(Place + ': no "=>"');
  Result.Text   := Line.Substring(0, Arrow).Trim;
  Result.Wanted := Line.Substring(Arrow + 4).Trim;
  if Result.Text = 'stopped' then
    Result.Kind := ckStopped
  else if Result.Text.StartsWith('local ') then begin
    Result.Kind := ckLocal;
    Result.Path := [Result.Text.Substring(6).Trim];
  end
  else if Result.Text.StartsWith('expand ') then begin
    Result.Kind := ckExpand;
    Result.Path := Trimmed(Result.Text.Substring(7).Split([' / ']));
  end
  else if Result.Text.StartsWith('assign ') then begin
    Result.Kind := ckAssign;
    var Sides := Result.Text.Substring(7).Split([' := ']);
    Result.Path     := Trimmed(Sides[0].Split([' / ']));
    Result.NewValue := Sides[1].Trim;
  end
  else begin
    Result.Kind := ckEvaluate;
    Result.Path := [Result.Text];
  end;
end;

function ParsedStop(const Line, Sample, Folder: string): TSection;
begin
  Result := TSection.Create;
  Result.Sample := Sample;
  Result.Folder := Folder;
  var Words := Line.Split([' '], TStringSplitOptions.ExcludeEmpty);
  Result.Source := Words[1];
  Result.Marker := Words[2];
  Result.Args      := OptionIn(Line, 'args', '');
  Result.Condition := OptionIn(Line, 'condition', '');
  Result.ViaDap    := OptionIn(Line, 'via', 'mcp') = 'dap';
  if Folder <> '' then begin
    Result.Builds := OptionIn(Line, 'builds', 'full,td32map').Split([',']);
    Result.Bits   := ['32'];
    Exit;
  end;
  Result.Builds := OptionIn(Line, 'builds', string.Join(',', ALL_BUILDS)).Split([',']);
  Result.Bits   := OptionIn(Line, 'bits', '32,64').Split([',']);
end;

procedure AddAccepted(Section: TSection; const Line, Place: string);
begin
  if (Section = nil) or (Section.Cases = nil) or (Line.IndexOf(':') < 0) then
    raise Exception.Create(Place + ': an exception without a case, or without a reason');
  var Accepted: TAccepted;
  Accepted.Builds := Trimmed(Line.Substring(1, Line.IndexOf(':') - 1).Split([',']));
  Accepted.Reason := Line.Substring(Line.IndexOf(':') + 1).Trim;
  var Last := High(Section.Cases);
  Section.Cases[Last].Accepted := Section.Cases[Last].Accepted + [Accepted];
end;

procedure LoadCases(const FileName: string);
begin
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(FileName, TEncoding.UTF8);
    var Sample, Folder: string;
    var Section: TSection := nil;
    for var I := 0 to Lines.Count - 1 do begin
      var Line  := Lines[I].Trim;
      var Place := Format('%s(%d)', [ExtractFileName(FileName), I + 1]);
      if (Line = '') or Line.StartsWith('#') then
        Continue;
      if Line.StartsWith('@sample ') then begin
        Sample := Line.Split([' '], TStringSplitOptions.ExcludeEmpty)[1];
        Folder := OptionIn(Line, 'folder', '');
      end
      else if Line.StartsWith('@stop ') then begin
        Section := ParsedStop(Line, Sample, Folder);
        GSections.Add(Section);
      end
      else if Line.StartsWith('!') then
        AddAccepted(Section, Line, Place)
      else if Section = nil then
        raise Exception.Create(Place + ': a case before the first @stop')
      else
        Section.Cases := Section.Cases + [ParsedCase(Line, Place)];
    end;
  finally
    Lines.Free;
  end;
end;

{ running }

function SourceDir(Section: TSection): string;
begin
  if Section.Folder <> '' then
    Exit(IncludeTrailingPathDelimiter(Section.Folder));
  Result := GRepoRoot + 'DebuggerTests\TestTarget\';
end;

// The Nth line with the marker; 0 when there are fewer.
function NthMarkedLine(const FileName, Marker: string; Wanted: Integer): Integer;
begin
  var Lines := TFile.ReadAllLines(FileName);
  for var I := 0 to High(Lines) do begin
    if Lines[I].Contains('{BP:' + Marker + '}') then
      Dec(Wanted);
    if Wanted = 0 then
      Exit(I + 1);
  end;
  Result := 0;
end;

function LineOf(Section: TSection): Integer;
begin
  if TryStrToInt(Section.Marker, Result) then
    Exit;
  var Parts := Section.Marker.Split(['#']);
  if Length(Parts) = 2 then
    Result := NthMarkedLine(SourceDir(Section) + Section.Source, Parts[0], StrToInt(Parts[1]))
  else
    Result := FindBpLine(SourceDir(Section) + Section.Source, Section.Marker);
  if Result <= 0 then
    raise Exception.CreateFmt('no {BP:%s} in %s', [Section.Marker, Section.Source]);
end;

// The program and the debug files its build has, in a folder of this job alone:
// two versions do not share an index file, nor do two sessions.
function CopyProgram(Job: TJob; const WorkDir: string): string;
begin
  var First := Job.Sections[0];
  var From := SourceDir(First);
  if First.Folder = '' then
    From := From + 'Win' + Job.Bits + '\' + IfThen(MatchText(Job.Build, ['rsm', 'map']), 'RsmOnly', 'Debug') + '\';
  var Into := Format('%s%s\%s_%s_%s\', [WorkDir, GServers[Job.Server].Name, First.Sample, Job.Bits, Job.Build]);
  GStartLock.Acquire;
  try
    ForceDirectories(Into);   // two at once can each fail on the common parent
  finally
    GStartLock.Release;
  end;
  var Extensions: TArray<string> := ['.exe'];
  if Job.Build <> 'td32' then
    Extensions := Extensions + ['.map'];
  if MatchText(Job.Build, ['full', 'rsm']) then
    Extensions := Extensions + ['.rsm'];
  for var Ext in Extensions do
    TFile.Copy(From + First.Sample + Ext, Into + First.Sample + Ext, True);
  Result := Into + First.Sample + '.exe';
end;

procedure Note(Job: TJob; Section: TSection; CaseIndex: Integer; const Answer: TAnswer);
begin
  GLock.Acquire;
  try
    GAnswers.AddOrSetValue(Format('%d|%s|%s|%d|%d', [Job.Server, Job.Build, Job.Bits, GSections.IndexOf(Section), CaseIndex]),
      Answer);
  finally
    GLock.Release;
  end;
end;

function AnswerTo(FrontEnd: TFrontEnd; const Item: TCase; Stopped: Boolean): TAnswer;
begin
  if Item.Kind = ckStopped then
    Exit(TAnswer.Value(IfThen(Stopped, 'yes', 'no')));
  if not Stopped then
    Exit(TAnswer.Refusal('<the stop was not reached>'));
  case Item.Kind of
    ckLocal:  Result := FrontEnd.Local(Item.Path[0]);
    ckExpand: Result := FrontEnd.Expand(Item.Path);
    ckAssign: Result := FrontEnd.Assign(Item.Path, Item.NewValue);
  else
    Result := FrontEnd.Evaluate(Item.Path[0]);
  end;
end;

// A program is not started again for a stop that comes later in the same run:
// most of the time of a sweep was spent starting programs.
function CanFollow(Section, Before: TSection): Boolean;
begin
  Result := (Before <> nil) and not Section.ViaDap and not Before.ViaDap and (Section.Args = Before.Args) and
    (Section.Condition = '') and (Before.Condition = '');
end;

// FrontEnd is the session of the section before, or nil.
procedure RunSection(Job: TJob; Section, Before: TSection; const Exe: string; var FrontEnd: TFrontEnd);
begin
  var Source  := SourceDir(Section) + Section.Source;
  var Line    := LineOf(Section);
  var Stopped := (FrontEnd <> nil) and CanFollow(Section, Before) and FrontEnd.MoveOnTo(Section, Source, Line);
  if not Stopped then begin
    FreeAndNil(FrontEnd);
    if Section.ViaDap then
      FrontEnd := TDapFrontEnd.Create(GServers[Job.Server].Adapter)
    else
      FrontEnd := TMcpFrontEnd.Create(GServers[Job.Server].Exe);
    Stopped := FrontEnd.StopAt(Exe, Section, Source, Line);
  end;
  for var I := 0 to High(Section.Cases) do
    Note(Job, Section, I, AnswerTo(FrontEnd, Section.Cases[I], Stopped));
end;

procedure RunJob(Job: TJob; const WorkDir: string);
begin
  var Place := '';
  var FrontEnd: TFrontEnd := nil;
  var Before: TSection := nil;
  try
    var Exe := CopyProgram(Job, WorkDir);
    for var Section in Job.Sections do begin
      Place := Format('%s %s %s %s %s', [GServers[Job.Server].Name, Section.Sample, Section.Marker, Job.Build, Job.Bits]);
      RunSection(Job, Section, Before, Exe, FrontEnd);
      Before := Section;
    end;
  except
    on E: Exception do begin
      GLock.Acquire;
      try
        GFailures.Add(Format('%s: %s: %s', [Place, E.ClassName, E.Message]));
      finally
        GLock.Release;
      end;
    end;
  end;
  try
    FrontEnd.Free;
  except
    // A server that has already ended is among the failures above.
  end;
end;

function PlannedJobs(const Only: string): TObjectList<TJob>;

  function JobFor(Jobs: TObjectList<TJob>; Server: Integer; const Build, Bits: string; Section: TSection): TJob;
  begin
    for var Known in Jobs do
      if (Known.Server = Server) and (Known.Build = Build) and (Known.Bits = Bits) and
         (Known.Sections[0].Sample = Section.Sample) and (Known.Sections[0].Folder = Section.Folder) then
        Exit(Known);
    Result := TJob.Create;
    Result.Server := Server;
    Result.Build  := Build;
    Result.Bits   := Bits;
    Jobs.Add(Result);
  end;

begin
  Result := TObjectList<TJob>.Create;
  for var Section in GSections do
    for var Build in Section.Builds do
      for var Bits in Section.Bits do begin
        if (Only <> '') and not ContainsText(Format('%s %s %s%s', [Section.Sample, Section.Marker, Build, Bits]), Only) then
          Continue;
        for var Server := 0 to High(GServers) do begin
          var Job := JobFor(Result, Server, Build, Bits, Section);
          Job.Sections := Job.Sections + [Section];
        end;
      end;
end;

procedure RunAll(Jobs: TObjectList<TJob>; const WorkDir: string; Workers: Integer);
begin
  var Next := -1;
  var Threads: TArray<TThread> := nil;
  for var I := 1 to Workers do begin
    var Worker := TThread.CreateAnonymousThread(
      procedure
      begin
        while True do begin
          var Mine := AtomicIncrement(Next);
          if Mine >= Jobs.Count then
            Exit;
          RunJob(Jobs[Mine], WorkDir);
        end;
      end);
    Worker.FreeOnTerminate := False;
    Threads := Threads + [Worker];
    Worker.Start;
  end;
  for var Worker in Threads do begin
    Worker.WaitFor;
    Worker.Free;
  end;
end;

{ judging }

// A value without the number behind an integer or a character, the bytes behind an
// ANSI string or the address behind any string.
function WithoutEcho(const Text: string): string;
begin
  Result := Text;
  for var Echo in [' (0x', ' (@0x', '''  ['] do
    if Result.Contains(Echo) then
      Result := Result.Substring(0, Result.IndexOf(Echo) + Ord(Echo.StartsWith('''')));
  Result := Result.Trim;
end;

// `[` opens a set of characters in a mask; here it is a character.
function Matches(const Text, Wanted: string): Boolean;
begin
  if Wanted.IndexOfAny(['*', '?']) < 0 then
    Exit(Text = Wanted);
  Result := MatchesMask(Text, StringReplace(Wanted, '[', '[[]', [rfReplaceAll]));
end;

function VerdictOn(const Answer: TAnswer; const Wanted: string): TVerdict;
begin
  var Refused := not Answer.Given or Answer.Text.Trim.StartsWith('<');
  if Refused and (Wanted <> REFUSED_WANTED) then
    Exit(vdRefused);
  if Refused or Matches(WithoutEcho(Answer.Text), Wanted) then
    Exit(vdRight);
  Result := vdWrong;
end;

function AcceptedReason(const Item: TCase; const Build, Bits: string): string;
begin
  for var Accepted in Item.Accepted do
    if MatchText(Build, Accepted.Builds) or MatchText(Build + Bits, Accepted.Builds) or MatchText('all', Accepted.Builds) then
      Exit(Accepted.Reason);
  Result := '';
end;

type
  TReport = class
  private
    FRegressions, FWrong, FAccepted, FStale, FNeverRight, FTable: TStringList;
    FCount: Integer;
    FTotals: array of array[TVerdict] of Integer;
    procedure Judge(SectionIndex, CaseIndex: Integer; const Build, Bits: string);
  public
    constructor Create;
    destructor Destroy; override;
    procedure JudgeAll;
    function  Print(const TableFile: string): Boolean;
  end;

constructor TReport.Create;
begin
  inherited;
  FRegressions := TStringList.Create;
  FWrong       := TStringList.Create;
  FAccepted    := TStringList.Create;
  FStale       := TStringList.Create;
  FNeverRight  := TStringList.Create;
  FTable       := TStringList.Create;
  SetLength(FTotals, Length(GServers));
end;

destructor TReport.Destroy;
begin
  FRegressions.Free;
  FWrong.Free;
  FAccepted.Free;
  FStale.Free;
  FNeverRight.Free;
  FTable.Free;
  inherited;
end;

procedure TReport.Judge(SectionIndex, CaseIndex: Integer; const Build, Bits: string);
const
  VERDICT_NAME: array[TVerdict] of string = ('right', 'refused', 'WRONG');
begin
  var Section := GSections[SectionIndex];
  var Item    := Section.Cases[CaseIndex];
  var Seen    := '';
  var OlderRight := False;
  var Newest: TVerdict := vdRight;
  var Place := Format('%s %s %s%s%s', [Section.Sample, Section.Marker, Build, Bits, IfThen(Section.ViaDap, ' dap', '')]);
  if Section.Condition <> '' then
    Place := Place + ' if ' + Section.Condition;
  for var Server := 0 to High(GServers) do begin
    var Answer: TAnswer;
    if not GAnswers.TryGetValue(Format('%d|%s|%s|%d|%d', [Server, Build, Bits, SectionIndex, CaseIndex]), Answer) then
      if Server = High(GServers) then
        Exit
      else
        Continue;
    var Verdict := VerdictOn(Answer, Item.Wanted);
    Inc(FTotals[Server][Verdict]);
    if Server = High(GServers) then
      Newest := Verdict
    else if Verdict = vdRight then
      OlderRight := True;
    Seen := Seen + Format('      %-10s %-8s %s'#13#10, [GServers[Server].Name, VERDICT_NAME[Verdict], Answer.Text]);
    FTable.Add(string.Join(#9, [Place, Item.Text, Item.Wanted, GServers[Server].Name, VERDICT_NAME[Verdict], Answer.Text]));
  end;
  Inc(FCount);
  var Reason := AcceptedReason(Item, Build, Bits);
  var Entry  := Format('%s: %s   expected %s'#13#10'%s', [Place, Item.Text, Item.Wanted, Seen]);
  if Newest = vdWrong then
    FWrong.Add(Entry)
  else if (Newest = vdRight) and (Reason <> '') then
    FStale.Add(Format('%s: %s', [Place, Item.Text]))
  else if Newest = vdRight then
    Exit
  else if Reason <> '' then
    FAccepted.Add(Format('%s: %s -- %s', [Place, Item.Text, Reason]))
  else if OlderRight then
    FRegressions.Add(Entry)
  else
    FNeverRight.Add(Entry);
end;

procedure TReport.JudgeAll;
begin
  for var S := 0 to GSections.Count - 1 do
    for var C := 0 to High(GSections[S].Cases) do
      for var Build in GSections[S].Builds do
        for var Bits in GSections[S].Bits do
          Judge(S, C, Build, Bits);
end;

function TReport.Print(const TableFile: string): Boolean;

  procedure List(const Title: string; Entries: TStringList);
  begin
    Writeln;
    Writeln(Format('%s: %d', [Title, Entries.Count]));
    for var Entry in Entries do
      Writeln('  ' + Entry);
  end;

begin
  if TableFile <> '' then
    FTable.SaveToFile(TableFile, TEncoding.UTF8);
  List('REGRESSIONS (an older version is right, the newest refuses)', FRegressions);
  List('WRONG VALUES of the newest version', FWrong);
  List('Refused by every version, not listed as deliberate', FNeverRight);
  List('Deliberate refusals', FAccepted);
  List('Listed as deliberate refusals, and answered right', FStale);
  if GFailures.Count > 0 then
    List('SESSIONS THAT FAILED', GFailures);
  Writeln;
  Writeln(Format('%d cases', [FCount]));
  for var Server := 0 to High(GServers) do
    Writeln(Format('  %-10s right %d, refused %d, wrong %d', [GServers[Server].Name, FTotals[Server][vdRight],
      FTotals[Server][vdRefused], FTotals[Server][vdWrong]]));
  Result := (FRegressions.Count = 0) and (FWrong.Count = 0);
end;

{ the command line }

function ParsedServer(const Arg: string): TServer;
begin
  var Equals := Arg.IndexOf('=');
  Result.Name := Arg.Substring(0, Equals);
  var Files := Arg.Substring(Equals + 1).Split([',']);
  Result.Exe := ExpandFileName(Files[0]);
  if Length(Files) > 1 then
    Result.Adapter := ExpandFileName(Files[1])
  else
    Result.Adapter := ExtractFilePath(Result.Exe) + 'mca-software.delphi-debugger\VisualStudioCodeDelphiDebugger.exe';
  for var Needed in [Result.Exe, Result.Adapter] do
    if not FileExists(Needed) then
      raise Exception.Create('not found: ' + Needed);
end;

procedure EmptyWorkFolder(const Folder: string);
begin
  if DirectoryExists(Folder) then
    TDirectory.Delete(Folder, True);
  ForceDirectories(Folder);
end;

procedure Main;
begin
  if ParamCount < 2 then begin
    Writeln('ExprDiffProbe <workDir> [-cases F] [-jobs N] [-only TEXT] [-table F] <name>=<server.exe>[,<adapter.exe>] ...');
    ExitCode := 2;
    Exit;
  end;
  GRepoRoot := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
  var WorkDir := IncludeTrailingPathDelimiter(ExpandFileName(ParamStr(1))) + WORK_FOLDER + '\';
  var CaseFiles: TArray<string> := nil;
  var Workers := Max(4, Min(16, CPUCount div 2));
  var Only, TableFile: string;
  var I := 2;
  while I <= ParamCount do begin
    var Arg := ParamStr(I);
    if Arg.StartsWith('-') then begin
      Inc(I);
      case IndexText(Arg, ['-cases', '-jobs', '-only', '-table']) of
        0: CaseFiles := CaseFiles + [ExpandFileName(ParamStr(I))];
        1: Workers := StrToInt(ParamStr(I));
        2: Only := ParamStr(I);
        3: TableFile := ExpandFileName(ParamStr(I));
      else
        raise Exception.Create('unknown option ' + Arg);
      end;
    end
    else
      GServers := GServers + [ParsedServer(Arg)];
    Inc(I);
  end;
  if CaseFiles = nil then
    CaseFiles := TDirectory.GetFiles(GRepoRoot + 'DevTools\ExprDiff', '*.cases');
  for var CaseFile in CaseFiles do
    LoadCases(CaseFile);
  EmptyWorkFolder(WorkDir);
  var Watch := TStopwatch.StartNew;
  var Jobs := PlannedJobs(Only);
  try
    RunAll(Jobs, WorkDir, Workers);
    var Report := TReport.Create;
    try
      Report.JudgeAll;
      if not Report.Print(TableFile) then
        ExitCode := 1;
    finally
      Report.Free;
    end;
    Writeln(Format('%d programs in %.1f s, %d at a time', [Jobs.Count, Watch.Elapsed.TotalSeconds, Workers]));
  finally
    Jobs.Free;
  end;
  if GFailures.Count > 0 then
    ExitCode := 2;
end;

begin
  // Inherited by every program this one starts: no error dialog
  // (docs/TRAPS.md).
  SetErrorMode(GetErrorMode or SEM_FAILCRITICALERRORS or SEM_NOGPFAULTERRORBOX or SEM_NOOPENFILEERRORBOX);
  // The adapter would log every request of every session.
  GSections  := TObjectList<TSection>.Create;
  GAnswers   := TDictionary<string, TAnswer>.Create;
  GFailures  := TStringList.Create;
  GLock      := TCriticalSection.Create;
  GStartLock := TCriticalSection.Create;
  try
    try
      Main;
    except
      on E: Exception do begin
        Writeln(ErrOutput, E.ClassName + ': ' + E.Message);
        ExitCode := 2;
      end;
    end;
  finally
    GStartLock.Free;
    GLock.Free;
    GFailures.Free;
    GAnswers.Free;
    GSections.Free;
  end;
end.
