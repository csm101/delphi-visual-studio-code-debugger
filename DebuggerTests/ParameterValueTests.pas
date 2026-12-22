unit ParameterValueTests;

// What a parameter shows when its slot holds a pointer to the value and the
// debug record types it as the value itself (DebuggerCore\ParameterPassing.pas;
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Parameters passed by reference under the
// type of the value"). The session tests run ParameterSample.dpr on both
// bitnesses; the others are pure and take byte sequences from real dcc output.

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TParameterValueTests = class
  public
    // Every routine of the first part of the fixture: records of 1 to 40 bytes,
    // with a string field and with custom management operators, const and by
    // value, in five conventions, in routines with a frame and in leaf ones.
    // The value, its fields, the frame's arguments and expressions.
    [Test]
    procedure RecordParameters_OfEverySizeAndConvention_ReadRight;

    // A field written through the debugger lands in the record the program
    // uses: its next statement computes with it. A const record is then the
    // caller's own; a value is a copy. Over the pointer, the program would not
    // survive its next use.
    [Test]
    procedure RecordParameters_AssigningAField_WritesTheRecordNotThePointer;

    // Arrays, sets, ShortString, Variant, Extended, var and [ref] const, record
    // result, stack parameters, optimized code, nested and anonymous routines.
    [Test]
    procedure RelatedShapes_ReadRight_OrSayWhyNot;

    // Before the routine has stored the pointer it is in a register: read from
    // there in an x64 leaf, unavailable with that reason on x86.
    [Test]
    procedure ConstRecord_BeforeThePointerIsStored_IsNeverTheSlotsOldBytes;

    // The rule itself, x64.
    [Test]
    procedure SlotContentX64_FollowsTheCompilersRule;

    // The rule itself, x86, above the frame pointer: by the stack the parameter
    // takes, and by the routine's mangled name.
    [Test]
    procedure SlotContentX86_AboveTheFrame_ByLayoutAndByName;

    // x86, below the frame pointer: a spilled pointer and a copied value.
    [Test]
    procedure X86SlotUse_TellsASpillFromACopy;

    // x64, optimized: the pointer below the frame.
    [Test]
    procedure X64PointerSpill_IsFoundInThePreambleOnly;

    // Mangled names of dcc32, every convention and a back reference.
    [Test]
    procedure MangledParametersX86_ReadsHowEachIsPassed;
  end;

implementation

uses
  System.SysUtils, System.StrUtils, System.Classes, Winapi.Windows,
  DebugInfoTypes, DebugTarget, ExceptionRules, DebugSessionTypes, DebugSession, ParameterPassing;

const
  SOURCE_NAME     = 'ParameterSample.dpr';
  STOP_TIMEOUT_MS = 30000;

type
  // A session on one build of the fixture, stopped at each marked line in turn.
  TSampleRun = class
  private
    FCaption: string;
    FSession: TDebugSession;
    procedure PumpUntilStoppedOrExited;
    function  Frame(Index: Integer): TSessionFrame;
  public
    constructor Create(Is64: Boolean; const Args: string);
    destructor Destroy; override;
    /// <summary>Runs to the next stop.</summary>
    /// <returns>False when the program ended.</returns>
    function NextStop: Boolean;
    procedure StepOver;
    /// <summary>The value of an expression, without the hexadecimal form shown
    /// behind an integer; the error text between angle brackets when there is
    /// none.</summary>
    function Value(const Expr: string; FrameIndex: Integer = 0): string;
    /// <summary>The local of that name as the Variables panel has it.</summary>
    function Local(const Name: string): TSessionVariable;
    /// <summary>The fields of a local, as `X=11 Z=13`.</summary>
    function Fields(const Name: string): string;
    function RoutineName: string;
    function Arguments: string;
    property Caption: string read FCaption;
    property Session: TDebugSession read FSession;
  end;

  TProblems = record
    Text: string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNone;
  end;

procedure TProblems.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    Text := Text + Problem + sLineBreak;
end;

procedure TProblems.AssertNone;
begin
  Assert.AreEqual('', Text);
end;

function TargetDir: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\TestTarget\');
end;

function MarkedLines: TArray<TBpLineSpec>;
begin
  Result := nil;
  var Source := TStringList.Create;
  try
    Source.LoadFromFile(TargetDir + SOURCE_NAME);
    for var I := 0 to Source.Count - 1 do begin
      if not Source[I].Contains('{BP:PARAM') then
        Continue;
      var Spec := Default(TBpLineSpec);
      Spec.Line := I + 1;
      Result := Result + [Spec];
    end;
  finally
    Source.Free;
  end;
end;

function WithoutHexEcho(const Text: string): string;
begin
  Result := Text;
  var Echo := Result.IndexOf('  (0x');
  if Echo > 0 then
    Result := Result.Substring(0, Echo);
end;

constructor TSampleRun.Create(Is64: Boolean; const Args: string);
begin
  inherited Create;
  var Bitness := 'Win32';
  if Is64 then
    Bitness := 'Win64';
  FCaption := Bitness;
  var Options := Default(TLaunchOptions);
  Options.ExePath             := TargetDir + Bitness + '\Debug\ParameterSample.exe';
  Options.MapPath             := ChangeFileExt(Options.ExePath, '.map');
  Options.RsmPath             := ChangeFileExt(Options.ExePath, '.rsm');
  Options.SourceRoot          := TargetDir;
  Options.Args                := Args;
  Options.StopAtEntry         := True;
  Options.ExceptionFilters    := Default(TExceptionFilters);
  Options.ExceptionFiltersSet := True;
  Assert.IsTrue(FileExists(Options.ExePath), 'fixture missing at ' + Options.ExePath + ' -- run build_and_run.bat');
  FSession := TDebugSession.Create;
  Assert.IsTrue(FSession.Launch(Options), Caption + ': Launch returned False');
  PumpUntilStoppedOrExited;
  Assert.AreEqual(Ord(dsStopped), Ord(FSession.State), Caption + ': did not stop at entry');
  FSession.SetBreakpoints(SOURCE_NAME, MarkedLines);
end;

destructor TSampleRun.Destroy;
begin
  if (FSession <> nil) and not FSession.HasExited then
    FSession.Terminate;
  FSession.Free;
  inherited;
end;

procedure TSampleRun.PumpUntilStoppedOrExited;
begin
  var Deadline := GetTickCount64 + STOP_TIMEOUT_MS;
  while (FSession.State <> dsStopped) and (not FSession.HasExited) and (GetTickCount64 < Deadline) do
    FSession.Pump;
end;

function TSampleRun.NextStop: Boolean;
begin
  FSession.ContinueExecution;
  PumpUntilStoppedOrExited;
  Assert.IsTrue((FSession.State = dsStopped) or FSession.HasExited, Caption + ': neither stopped nor ended');
  Result := not FSession.HasExited;
end;

procedure TSampleRun.StepOver;
begin
  FSession.StepOver;
  PumpUntilStoppedOrExited;
  Assert.AreEqual(Ord(dsStopped), Ord(FSession.State), Caption + ': the step did not stop');
end;

function TSampleRun.Frame(Index: Integer): TSessionFrame;
begin
  Result := Default(TSessionFrame);
  var Frames := FSession.GetCallStack;
  if Index < Length(Frames) then
    Result := Frames[Index];
end;

function TSampleRun.RoutineName: string;
begin
  Result := Frame(0).FunctionName;
end;

function TSampleRun.Arguments: string;
begin
  Result := Frame(0).Arguments;
end;

function TSampleRun.Value(const Expr: string; FrameIndex: Integer): string;
begin
  var Got := FSession.EvaluateForFrame(Expr, FrameIndex);
  if not Got.Success then
    Exit('<' + Got.ErrorText + '>');
  Result := WithoutHexEcho(Got.Value);
end;

function TSampleRun.Local(const Name: string): TSessionVariable;
begin
  for var Candidate in FSession.GetLocals do
    if SameText(Candidate.Name, Name) then
      Exit(Candidate);
  Result := Default(TSessionVariable);
  Result.Value := '<not among the locals>';
end;

function TSampleRun.Fields(const Name: string): string;
begin
  var Parts: TArray<string> := nil;
  for var Field in FSession.GetChildren(Local(Name).Handle) do
    Parts := Parts + [Field.Name + '=' + WithoutHexEcho(Field.Value)];
  Result := string.Join(' ', Parts);
end;

// The type a routine of the first part has in its name: Const_TR8_stdcall.
function RecordTypeOf(const RoutineName: string): string;
begin
  Result := RoutineName.Split(['_'])[1];
end;

{ session tests }

procedure TParameterValueTests.RecordParameters_OfEverySizeAndConvention_ReadRight;
const
  ROUTINES = 66;   // calls in RunRecords
begin
  var Problems := Default(TProblems);
  for var Is64 in [False, True] do begin
    var Run := TSampleRun.Create(Is64, '');
    try
      var Stops := 0;
      while Run.NextStop do begin
        Inc(Stops);
        var Where    := Run.Caption + ' ' + Run.RoutineName;
        var TypeName := RecordTypeOf(Run.RoutineName);
        var HasZ     := TypeName <> 'TR1';
        Problems.Check(Run.Value('V.X') = '11', Format('%s: V.X reads %s', [Where, Run.Value('V.X')]));
        Problems.Check((not HasZ) or (Run.Value('V.Z') = '13'), Format('%s: V.Z reads %s', [Where, Run.Value('V.Z')]));
        Problems.Check(Run.Value('Tail') = '77', Format('%s: Tail reads %s', [Where, Run.Value('Tail')]));
        var V := Run.Local('V');
        Problems.Check(V.Value.StartsWith('$') and V.Value.EndsWith(' (' + TypeName + ')'),
          Format('%s: the local V reads %s', [Where, V.Value]));
        var Fields := Run.Fields('V') + ' ';
        Problems.Check(Fields.StartsWith('X=11 ') and ((not HasZ) or Fields.EndsWith(' Z=13 ')),
          Format('%s: V expands to %s', [Where, Fields]));
        // The same text in the call stack, for V and for what follows it.
        Problems.Check(Run.Arguments = Format('V: %s, Tail: 77', [V.Value]),
          Format('%s: the frame''s arguments read %s', [Where, Run.Arguments]));
      end;
      Problems.Check(Stops = ROUTINES, Format('%s: %d stops instead of %d', [Run.Caption, Stops, ROUTINES]));
    finally
      Run.Free;
    end;
  end;
  Problems.AssertNone;
end;

procedure TParameterValueTests.RecordParameters_AssigningAField_WritesTheRecordNotThePointer;
begin
  var Problems := Default(TProblems);
  for var Is64 in [False, True] do begin
    var Run := TSampleRun.Create(Is64, '');
    try
      var Stops := 0;
      while Run.NextStop do begin
        Inc(Stops);
        var Where := Run.Caption + ' ' + Run.RoutineName;
        var TypeName := RecordTypeOf(Run.RoutineName);
        var Sum      := '111';                       // V.X + V.Z + Tail
        if TypeName = 'TR1' then
          Sum := '98';
        // Under the register convention a const of five bytes or more is the
        // variable RunRecords passed: VR8 for a TR8. stdcall and cdecl may hand
        // over a temporary, and up to four bytes travel in the register.
        var Passed   := 'V' + TypeName.Substring(1);
        var IsShared := Run.RoutineName.StartsWith('Const_TR', False) and (Length(Run.RoutineName.Split(['_'])) = 2) and
          not MatchText(TypeName, ['TR1', 'TR2', 'TR3', 'TR4']);
        var IsCopy   := Run.RoutineName.StartsWith('Value_', True);
        var NewValue, NewType: string;
        Problems.Check(Run.Session.SetFieldVariable(Run.Local('V').Handle, 'X', '21', NewValue, NewType),
          Format('%s: V.X := 21 refused: %s', [Where, NewValue]));
        Problems.Check(Run.Value('V.X') = '21', Format('%s: after V.X := 21, V.X reads %s', [Where, Run.Value('V.X')]));
        var InCaller := Run.Value(Passed + '.X', 1);
        Problems.Check((InCaller = '21') or not IsShared,
          Format('%s: after V.X := 21, %s.X of the caller reads %s', [Where, Passed, InCaller]));
        Problems.Check((InCaller = '11') or not IsCopy,
          Format('%s: V.X := 21 changed %s.X of the caller to %s', [Where, Passed, InCaller]));
        Run.StepOver;
        Problems.Check(Run.Value('GSum') = Sum,
          Format('%s: after V.X := 21 the program computed %s, expected %s', [Where, Run.Value('GSum'), Sum]));
        Run.Session.SetFieldVariable(Run.Local('V').Handle, 'X', '11', NewValue, NewType);
      end;
      Problems.Check(Stops > 0, Run.Caption + ': no stop');
    finally
      Run.Free;
    end;
  end;
  Problems.AssertNone;
end;

procedure TParameterValueTests.RelatedShapes_ReadRight_OrSayWhyNot;
type
  TExpected = record
    Expr, X64, X86: string;
  end;
  TExpectedStop = record
    Routine: string;
    Values:  TArray<TExpected>;
  end;

  function Same(const Expr, Value: string): TExpected;
  begin
    Result.Expr := Expr;
    Result.X64  := Value;
    Result.X86  := Value;
  end;

  function Each(const Expr, OnX64, OnX86: string): TExpected;
  begin
    Result.Expr := Expr;
    Result.X64  := OnX64;
    Result.X86  := OnX86;
  end;

  function At(const Routine: string; const Values: TArray<TExpected>): TExpectedStop;
  begin
    Result.Routine := Routine;
    Result.Values  := Values;
  end;

  // `@Wide` stands for the text of the local Wide in the Variables panel.
  function Read(Run: TSampleRun; const Expr: string): string;
  begin
    if Expr.StartsWith('@') then
      Exit(WithoutHexEcho(Run.Local(Expr.Substring(1)).Value));
    Result := Run.Value(Expr);
  end;

const
  UNRECORDED = '<TR16: the routine keeps it where no debug record says>';
begin
  var Shapes: TArray<TExpected> := [Same('Numbers[0]', '10'), Same('Numbers[4]', '50'), Same('Small[2]', '7'),
    Same('@Wide', '[w3, w39]'), Same('@Text', '''short'''), Same('@Any', 'varWord: 1234'), Same('@Precise', '2.5'),
    Same('Tail', '77')];
  var ShapesStdCall: TArray<TExpected> := [Same('Numbers[4]', '50'), Same('@Wide', '[w3, w39]'),
    Same('@Any', 'varWord: 1234'), Same('Tail', '77')];
  var Expected: TArray<TExpectedStop> := [
    At('ConstShapes', Shapes),
    At('ValueShapes', Shapes),
    At('ConstShapesStdCall', ShapesStdCall),
    At('ValueShapesStdCall', ShapesStdCall),
    At('References', [Same('Changed.X', '11'), Same('Changed.Z', '13'), Same('Filled.X', '11'), Same('Filled.Z', '13'),
      Same('Seen.X', '31'), Same('Numbers[4]', '50'), Same('Tail', '77')]),
    At('RecordResult', [Same('Result.X', '71'), Same('Result.Z', '73')]),
    At('OnTheStack', [Same('V.X', '21'), Same('V.Z', '24'), Same('Copied.X', '21'), Same('Copied.Z', '24'),
      Same('D', '4'), Same('Tail', '77')]),
    // x86 keeps V in a register that no record names.
    At('Optimized', [Each('V.X', '21', '<<V: not found>>'), Each('V.Z', '24', '<<V: not found>>'), Same('Tail', '77')]),
    At('OptimizedSpill', [Each('V.X', '21', '<<V: not found>>'), Each('V.Z', '24', '<<V: not found>>')]),
    At('SameRecord', [Same('First.X', '21'), Same('First.Z', '24'), Same('Second.X', '21'), Same('Second.Z', '24')]),
    At('TReceiver.Method', [Same('V.X', '21'), Same('V.Z', '24'), Same('Self.FLast', '77'), Same('Tail', '77')]),
    At('Inner', [Same('Mine.X', '41'), Same('Mine.Z', '43'), Same('V.X', '21'), Same('V.Z', '24'),
      Same('Copied.Z', '24')]),
    // An anonymous method's own parameters have no record: on x64 they are found
    // at their home slots, and one by value is copied to a place nothing names.
    At('Body', [Same('@Copied', '$'), Same('@Tail', '77'), Each('@arg1', '$', '<not among the locals>'),
      Each('@arg3', UNRECORDED, '<not among the locals>')]),
    // x64 has no record of a parameter the routine never reads.
    At('NilReference', [Each('@V', '<not among the locals>', '<TR16: passed by reference: nothing can be read at $0>'),
      Same('Tail', '77')])];

  var Problems := Default(TProblems);
  for var Is64 in [False, True] do begin
    var Run := TSampleRun.Create(Is64, '-shapes');
    try
      for var Stop in Expected do begin
        Assert.IsTrue(Run.NextStop, Run.Caption + ': ended before ' + Stop.Routine);
        var Where := Run.Caption + ' ' + Stop.Routine;
        Problems.Check(Run.RoutineName.EndsWith(Stop.Routine), Where + ': stopped in ' + Run.RoutineName);
        for var Item in Stop.Values do begin
          var Wanted := Item.X86;
          if Is64 then
            Wanted := Item.X64;
          var Got := Read(Run, Item.Expr);
          // `$` alone: an address, whatever it is.
          Problems.Check((Got = Wanted) or ((Wanted = '$') and Got.StartsWith('$')),
            Format('%s: %s reads %s, expected %s', [Where, Item.Expr, Got, Wanted]));
        end;
        if SameText(Stop.Routine, 'Body') and Is64 then
          Problems.Check(Run.Fields('arg1') = 'X=51 Y=22 W=23 Z=24', Where + ': arg1 expands to ' + Run.Fields('arg1'));
        if SameText(Stop.Routine, 'References') then
          Problems.Check(Run.Fields('Changed') = 'X=11 Z=13', Where + ': Changed expands to ' + Run.Fields('Changed'));
      end;
      Problems.Check(not Run.NextStop, Run.Caption + ': stopped again after the last expected stop');
    finally
      Run.Free;
    end;
  end;
  Problems.AssertNone;
end;

procedure TParameterValueTests.ConstRecord_BeforeThePointerIsStored_IsNeverTheSlotsOldBytes;
const
  // `push ebp; mov ebp, esp`: the frame is there, the store is not.
  X86_FRAME_SET_UP = 3;

  // The entry of a routine whose first call has been stopped in; the main block
  // runs it once, so the program is started again to stop there.
  function EntryOf(Is64: Boolean; const Routine: string): UInt64;
  begin
    Result := 0;
    var Run := TSampleRun.Create(Is64, '');
    try
      while Run.NextStop do
        if SameText(Run.RoutineName, Routine) then
          Exit(Run.Frame(0).FuncEntryVA);
    finally
      Run.Free;
    end;
  end;

begin
  var Problems := Default(TProblems);
  for var Is64 in [False, True] do begin
    var Routine := 'Const_TR8';
    var Offset  := X86_FRAME_SET_UP;
    var Wanted  := '<<TR8: in a register: not stored yet>>';
    if Is64 then begin
      Routine := 'Leaf_TR8';
      Offset  := 0;
      Wanted  := '11';
    end;
    var Entry := EntryOf(Is64, Routine);
    Assert.IsTrue(Entry <> 0, Routine + ' not reached');
    var Run := TSampleRun.Create(Is64, '');
    try
      Assert.IsTrue(Run.Session.SetAddressBreakpoint(Entry + UInt64(Offset), '', '', '').Verified,
        Run.Caption + ': the address breakpoint did not resolve');
      while Run.NextStop do
        if Run.Frame(0).IP = Entry + UInt64(Offset) then
          Break;
      Assert.IsFalse(Run.Session.HasExited, Run.Caption + ': the address was not reached');
      Problems.Check(Run.Value('V.X') = Wanted, Format('%s: V.X reads %s, expected %s', [Run.Caption, Run.Value('V.X'),
        Wanted]));
    finally
      Run.Free;
    end;
  end;
  Problems.AssertNone;
end;

{ pure tests }

function Symbol(Shape: TPassedShape; Size: Cardinal; Family: TConventionFamily; Offset: Integer;
  CustomManaged: Boolean = False): TPassedSymbol;
begin
  Result := Default(TPassedSymbol);
  Result.Shape         := Shape;
  Result.Size          := Size;
  Result.Family        := Family;
  Result.Offset        := Offset;
  Result.CustomManaged := CustomManaged;
end;

procedure TParameterValueTests.SlotContentX64_FollowsTheCompilersRule;

  procedure Expect(Wanted: TSlotContent; const Passed: TPassedSymbol; const What: string);
  begin
    Assert.AreEqual(Ord(Wanted), Ord(SlotContentX64(Passed)), What);
  end;

begin
  for var Size in [1, 2, 4] do
    Expect(spValue, Symbol(psRecord, Size, cfPascal, 16), Format('%d bytes', [Size]));
  for var Size in [3, 5, 6, 7, 8, 9, 16, 40] do
    Expect(spPointer, Symbol(psRecord, Size, cfPascal, 16), Format('%d bytes', [Size]));
  Expect(spValue,     Symbol(psRecord, 8, cfC, 16),              'eight bytes under stdcall travel in the register');
  Expect(spValue,     Symbol(psStaticArray, 8, cfC, 16),         'so does an array of eight');
  Expect(spPointer,   Symbol(psSet, 8, cfC, 16),                 'but not a set');
  Expect(spPointer,   Symbol(psRecord, 5, cfC, 16),              'nor five bytes');
  Expect(spUndecided, Symbol(psRecord, 8, cfUnknown, 16),        'eight bytes, convention unknown');
  Expect(spPointer,   Symbol(psRecord, 4, cfPascal, 16, True),   'custom management operators: any size');
  Expect(spPointer,   Symbol(psRecord, 8, cfC, 16, True),        'and any convention');
  Expect(spValue,     Symbol(psRecord, 16, cfPascal, -16),       'below the frame: the copy of a value');
  Expect(spUnstated,  Symbol(psOther, 8, cfPascal, 16),          'a type the rule does not concern');
end;

procedure TParameterValueTests.SlotContentX86_AboveTheFrame_ByLayoutAndByName;

  function ContentOf(Passed: TPassedSymbol; NextOffset: Integer; Mangled: TMangledPassing;
    const Code: TBytes = nil; IsLast: Boolean = False): TSlotContent;
  begin
    Passed.NextOffset     := NextOffset;
    Passed.NextIsAdjacent := NextOffset <> 0;
    Passed.IsLastDeclared := IsLast;
    Passed.Mangled        := Mangled;
    var StoredAt: Integer;
    Result := SlotContentX86(Passed, Code, StoredAt);
  end;

  procedure Expect(Wanted, Got: TSlotContent; const What: string);
  begin
    Assert.AreEqual(Ord(Wanted), Ord(Got), What);
  end;

begin
  var InC := Symbol(psRecord, 16, cfC, 8);
  Expect(spPointer,   ContentOf(InC, 12, mpUnknown), 'the next parameter four bytes above');
  Expect(spValue,     ContentOf(InC, 24, mpUnknown), 'the next parameter where the value ends');
  Expect(spPointer,   ContentOf(InC, 0, mpByReference), 'the name says reference');
  Expect(spValue,     ContentOf(InC, 0, mpByValue), 'the name says value');
  Expect(spUndecided, ContentOf(InC, 0, mpUnknown), 'nothing says');
  // The last parameter: pop ebp; ret 4 against pop ebp; ret 10h.
  Expect(spPointer,   ContentOf(InC, 0, mpUnknown, [$5D, $C2, $04, $00], True), 'the routine removes four bytes');
  Expect(spValue,     ContentOf(InC, 0, mpUnknown, [$5D, $C2, $10, $00], True), 'the routine removes sixteen bytes');
  Expect(spPointer,   ContentOf(Symbol(psRecord, 16, cfPascal, 8), 0, mpUnknown), 'register: a value would be a copy');
  Expect(spPointer,   ContentOf(Symbol(psRecord, 8, cfC, 8, True), 0, mpByValue),
    'custom management operators: a pointer although the name says value');
  Expect(spValue,     ContentOf(Symbol(psRecord, 3, cfPascal, 8), 0, mpUnknown), 'three bytes fit the slot');
end;

procedure TParameterValueTests.X86SlotUse_TellsASpillFromACopy;

  procedure Expect(Wanted: TX86SlotUse; WantedStore: Integer; const Code: TBytes; Offset: Integer;
    CustomManaged, Sure: Boolean; const What: string);
  begin
    var StoredAt: Integer;
    Assert.AreEqual(Ord(Wanted), Ord(X86SlotUse(Code, Offset, CustomManaged, Sure, StoredAt)), What);
    Assert.AreEqual(WantedStore, StoredAt, What + ': where the pointer is stored');
  end;

const
  OFFSET_V = -4;
begin
  // Const_TR8: push ebp; mov ebp,esp; add esp,-8; mov [ebp-8],edx;
  // mov [ebp-4],eax; mov eax,[ebp-8]; ret
  Expect(suPointer, 12, [$55, $8B, $EC, $83, $C4, $F8, $89, $55, $F8, $89, $45, $FC, $8B, $45, $F8, $C3],
    OFFSET_V, False, True, 'const');
  // A value of 8 bytes: ... push esi; push edi; mov esi,eax; lea edi,[ebp-8];
  // movsd; movsd; ret
  Expect(suCopy, 0, [$55, $8B, $EC, $83, $C4, $F4, $56, $57, $8B, $F0, $8D, $7D, $F8, $A5, $A5, $C3],
    -8, False, True, 'by value');
  // Custom management operators, by value: the pointer goes into the first
  // bytes of the copy, whose address is then taken.
  Expect(suCopy, 0, [$55, $8B, $EC, $83, $C4, $F8, $89, $45, $F8, $8D, $45, $F8, $C3],
    -8, True, True, 'custom management operators, by value');
  // A body local written from eax after eax has been reloaded.
  Expect(suNone, 0, [$55, $8B, $EC, $51, $33, $C0, $33, $D2, $33, $C9, $89, $45, $FC, $C3],
    OFFSET_V, False, False, 'a local that is no parameter');
end;

procedure TParameterValueTests.X64PointerSpill_IsFoundInThePreambleOnly;
begin
  // OptimizedSpill: push r14/r13/rdi/rsi/rbx; sub rsp,30h; mov [rsp+28h],rcx
  var Preamble: TBytes := [$41, $56, $41, $55, $57, $56, $53, $48, $83, $EC, $30, $48, $89, $4C, $24, $28];
  var StoredAt: Integer;
  Assert.IsTrue(X64PointerSpill(Preamble, -8, StoredAt), 'through rsp');
  Assert.AreEqual(16, StoredAt);
  Assert.IsFalse(X64PointerSpill(Preamble, -16, StoredAt), 'another slot');
  // Const_TR5_safecall, optimized: push rbp; sub rsp,40h; mov rbp,rsp;
  // mov [rbp+28h],rcx
  Preamble := [$55, $48, $83, $EC, $40, $48, $8B, $EC, $48, $89, $4D, $28];
  Assert.IsTrue(X64PointerSpill(Preamble, -24, StoredAt), 'through rbp');
  Assert.AreEqual(12, StoredAt);
  // The copy of an 8-byte value: mov rax,[rcx]; mov [rbp+38h],rax
  Preamble := [$55, $48, $83, $EC, $40, $48, $8B, $EC, $48, $8B, $01, $48, $89, $45, $38];
  Assert.IsFalse(X64PointerSpill(Preamble, -8, StoredAt), 'the copy of a value');
end;

procedure TParameterValueTests.MangledParametersX86_ReadsHowEachIsPassed;

  procedure Expect(const Wanted, Mangled: string);
  begin
    var Got := '';
    for var Passing in MangledParametersX86(Mangled) do
      case Passing of
        mpByValue:     Got := Got + 'v';
        mpByReference: Got := Got + 'r';
      else
        Got := Got + '?';
      end;
    Assert.AreEqual(Wanted, Got, Mangled);
  end;

begin
  Expect('rv',   '@Parametersample@Const_TR8$qqrrx19Parametersample@TR8i');
  Expect('vv',   '@Parametersample@Value_TR8$qqr19Parametersample@TR8i');
  Expect('vrv',  '@Unit1@Proc$qirx8Unit@TR8i');
  Expect('rrv',  '@Unit1@Proc$qqsrx8Unit@TR8t1i');
  Expect('v',    '@Unit1@Proc$qqrpv');
  Expect('',     '@Unit1@Proc');
end;

initialization
  TDUnitX.RegisterTestFixture(TParameterValueTests);

end.
