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

    // Mangled names of dcc64: references, pointers, substitutions, templates
    // and a constructor.
    [Test]
    procedure MangledParametersX64_ReadsHowEachIsPassed;

    // A var, out or [ref] const parameter of every kind IS the caller's
    // variable: its value, its address, where its data is, its size and `@` are
    // those of the variable, and none of them is made of the variable's value.
    // The controls are the parameters recorded with the same types and passed by
    // value: each has a slot of its own.
    [Test]
    procedure ReferenceParameters_HaveTheAddressOfTheCallersVariable;

    // A reference to nothing, and to an address without memory: the reason, and
    // no address, no watch, no assignment.
    [Test]
    procedure ReferenceParameters_ToNothing_SayWhy;

    // An assignment to the parameter changes the variable and leaves the
    // reference alone.
    [Test]
    procedure ReferenceParameters_AssignmentWritesTheCallersVariable;

    // A data breakpoint on the parameter stops at the write inside the routine
    // and, once it STALE: , at the caller's; for a global, a field on the
    // heap, a local of the caller, one two routines up and the caller's own
    // parameter. It is gone with the frame that owns the variable.
    [Test]
    procedure ReferenceParameters_DataBreakpointFollowsTheVariable;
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
    constructor Create(Is64: Boolean; const Args: string; const Markers: string = 'PARAM');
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

function MarkedLines(const Markers: string): TArray<TBpLineSpec>;
begin
  Result := nil;
  var Source := TStringList.Create;
  try
    Source.LoadFromFile(TargetDir + SOURCE_NAME);
    for var I := 0 to Source.Count - 1 do begin
      if not Source[I].Contains('{BP:' + Markers) then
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

constructor TSampleRun.Create(Is64: Boolean; const Args, Markers: string);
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
  FSession.SetBreakpoints(SOURCE_NAME, MarkedLines(Markers));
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

// One letter for each parameter: value, pointer, reference.
function PassingLetters(const Parameters: TArray<TMangledPassing>): string;
const
  LETTERS: array[TMangledPassing] of Char = ('?', 'v', 'p', 'r');
begin
  Result := '';
  for var Passing in Parameters do
    Result := Result + LETTERS[Passing];
end;

procedure TParameterValueTests.MangledParametersX86_ReadsHowEachIsPassed;

  procedure Expect(const Wanted, Mangled: string);
  begin
    Assert.AreEqual(Wanted, PassingLetters(MangledParametersX86(Mangled)), Mangled);
  end;

begin
  Expect('rv',   '@Parametersample@Const_TR8$qqrrx19Parametersample@TR8i');
  Expect('vv',   '@Parametersample@Value_TR8$qqr19Parametersample@TR8i');
  Expect('vrv',  '@Unit1@Proc$qirx8Unit@TR8i');
  Expect('rrv',  '@Unit1@Proc$qqsrx8Unit@TR8t1i');
  Expect('p',    '@Unit1@Proc$qqrpv');
  Expect('',     '@Unit1@Proc');
end;

procedure TParameterValueTests.MangledParametersX64_ReadsHowEachIsPassed;

  procedure Expect(const Wanted, Mangled: string);
  begin
    Assert.AreEqual(Wanted, PassingLetters(MangledParametersX64(Mangled)), Mangled);
  end;

begin
  Expect('rrrrrrrrrrr', '_ZN15Parametersample10Var_SimpleERiRhRxRbRwRfRdRN6System8CurrencyES2_RNS_6TLevelERNS7_3SetISA_LSA_0ELSA_2EEE');
  Expect('pppppp', '_ZN15Parametersample8PointersEPiPhPN6System13UnicodeStringEPNS_3TR8EPPNS_9TReceiverEPKNS2_12DynamicArrayIiEE');
  Expect('vvpvpvpv', '_ZN15Parametersample9ConstantsEN6System13UnicodeStringENS0_11AnsiStringTILt0EEEPKiNS0_12DynamicArrayIiEE' +
    'PNS_9TReceiverENS0_15DelphiInterfaceINS0_10IInterfaceEEES5_x');
  Expect('ppr', '_ZN6System4Rtti14TRttiFloatTypeC3EPNS0_12TRttiPackageEPNS0_11TRttiObjectERPh');
  Expect('', '_ZN15Parametersample12RunEveryKindEv');
end;

{ parameters passed by reference }

type
  TRunCheck = reference to procedure(Run: TSampleRun; var Problems: TProblems);

procedure OnBothBitnesses(const Markers: string; const Check: TRunCheck);
begin
  var Problems := Default(TProblems);
  for var Is64 in [False, True] do begin
    var Run := TSampleRun.Create(Is64, '-var', Markers);
    try
      Check(Run, Problems);
    finally
      Run.Free;
    end;
  end;
  Problems.AssertNone;
end;

// dcc32 cuts a mangled name that is too long, and XVariant with it: a pointer
// then, as recorded. And for a [ref] const enumeration it passes the address of a
// copy.
function IsNotTheVariable(Run: TSampleRun; const Name: string): Boolean;
begin
  if Run.Caption <> 'Win32' then
    Exit(False);
  Result := (Name = 'XVariant') or ((Name = 'XLevel') and Run.RoutineName.StartsWith('Ref_'));
end;

function Compared(Run: TSampleRun; const Parameter: TSessionVariable; var Problems: TProblems): Boolean;
const
  NO_TYPE = 'its type is not in the loaded debug information';
begin
  if not Parameter.Name.StartsWith('X') or IsNotTheVariable(Run, Parameter.Name) then
    Exit(False);
  var Place    := Format('%s %s.%s', [Run.Caption, Run.RoutineName, Parameter.Name]);
  var Variable := 'G' + Parameter.Name.Substring(1);
  var OfVariable  := Run.Session.EvaluateForFrame(Variable, 0);
  var OfParameter := Run.Session.EvaluateForFrame(Parameter.Name, 0);
  Problems.Check(OfVariable.Success and (OfVariable.Address <> 0), Place + ': no variable to compare with');
  Problems.Check(Run.Value('@' + Parameter.Name) = Run.Value('@' + Variable), Format('%s: @ gives %s, not %s',
    [Place, Run.Value('@' + Parameter.Name), Run.Value('@' + Variable)]));
  Problems.Check(Parameter.Address = OfVariable.Address, Format('%s: listed at $%x, the variable is at $%x',
    [Place, Parameter.Address, OfVariable.Address]));
  // `var X: Currency` and an untyped `var X` are recorded alike.
  if Parameter.Value.Contains(NO_TYPE) then begin
    Problems.Check(Parameter.Name = 'XCurrency', Place + ' has no type');
    Exit(True);
  end;
  Problems.Check(OfParameter.Address = OfVariable.Address, Format('%s: evaluated at $%x, the variable is at $%x',
    [Place, OfParameter.Address, OfVariable.Address]));
  // A global that is a dynamic array reads as a pointer: compared by content.
  if Parameter.Name = 'XNumbers' then begin
    Problems.Check((Parameter.Value = '[7, 8, 9]') and (OfParameter.Value = '[7, 8, 9]') and
      (OfParameter.DataAddress = OfVariable.RawValue), Format('%s: %s at $%x', [Place, OfParameter.Value, OfParameter.DataAddress]));
    Exit(True);
  end;
  Problems.Check(OfParameter.DataAddress = OfVariable.DataAddress, Format('%s: data at $%x, the variable''s at $%x',
    [Place, OfParameter.DataAddress, OfVariable.DataAddress]));
  Problems.Check(OfParameter.ValueSize = OfVariable.ValueSize, Format('%s: %d bytes, the variable has %d',
    [Place, OfParameter.ValueSize, OfVariable.ValueSize]));
  // The list names the object behind an interface, an expression the interface.
  Problems.Check((Parameter.Value = OfVariable.Value) or (Parameter.Name = 'XIntf'), Format('%s: listed as %s, the variable is %s',
    [Place, Parameter.Value, OfVariable.Value]));
  Problems.Check(OfParameter.Value = OfVariable.Value, Format('%s: evaluated as %s, the variable is %s',
    [Place, OfParameter.Value + OfParameter.ErrorText, OfVariable.Value]));
  var Watch := Run.Session.GetDataBreakpointInfo(Parameter.Name, 0);
  if Watch.CanWatch then
    Problems.Check(Watch.Address = OfVariable.Address, Format('%s: watched at $%x, the variable is at $%x',
      [Place, Watch.Address, OfVariable.Address]));
  Result := True;
end;

procedure ByValue(Run: TSampleRun; const Parameter: TSessionVariable; var Problems: TProblems);
begin
  var Variable := Run.Session.EvaluateForFrame('G' + Parameter.Name.Substring(1), 0);
  var Place    := Format('%s %s.%s', [Run.Caption, Run.RoutineName, Parameter.Name]);
  Problems.Check((Parameter.Address <> 0) and (Parameter.Address <> Variable.Address),
    Format('%s: by value, and at the address $%x of the variable', [Place, Parameter.Address]));
  if Parameter.Name.StartsWith('Y') then
    Problems.Check(Run.Session.EvaluateForFrame(Parameter.Name, 0).RawValue = Variable.Address,
      Place + ': does not point at the variable');
end;

procedure TParameterValueTests.ReferenceParameters_HaveTheAddressOfTheCallersVariable;
const
  // 3 routines with 11 and 3 with 9; for Win32 without the 4 of IsNotTheVariable.
  WANTED: array[Boolean] of Integer = (56, 60);
begin
  OnBothBitnesses('VAR_',
    procedure(Run: TSampleRun; var Problems: TProblems)
    begin
      var References := 0;
      var Values     := 0;
      while Run.NextStop and not Run.RoutineName.Contains('NoVariable') do
        for var Parameter in Run.Session.GetLocals do begin
          if Compared(Run, Parameter, Problems) then
            Inc(References);
          if CharInSet(Parameter.Name[1], ['Y', 'Z']) and (Parameter.Name <> 'ZOpen') then begin
            ByValue(Run, Parameter, Problems);
            Inc(Values);
          end;
        end;
      Problems.Check(References = WANTED[Run.Caption = 'Win64'], Format('%s: %d parameters compared', [Run.Caption, References]));
      Problems.Check(Values = 12, Format('%s: %d controls compared', [Run.Caption, Values]));
    end);
end;

procedure TParameterValueTests.ReferenceParameters_ToNothing_SayWhy;
const
  REASON = 'passed by reference: nothing can be read at $';
begin
  OnBothBitnesses('VAR_NOTHING',
    procedure(Run: TSampleRun; var Problems: TProblems)
    begin
      Run.NextStop;
      for var Name in ['Counter', 'Text', 'Numbers'] do begin
        var Wanted := REASON + IfThen(Name = 'Numbers', '10', '0');
        var Place  := Run.Caption + ' ' + Name;
        var Listed := Run.Local(Name);
        Problems.Check(Listed.Value.Contains(Wanted), Place + ' is listed as ' + Listed.Value);
        Problems.Check((Listed.Address = 0) and (Listed.DataAddress = 0) and not Listed.Expandable,
          Format('%s has the address $%x', [Place, Listed.Address]));
        Problems.Check(Run.Value(Name).StartsWith('<') and Run.Value(Name).Contains(Wanted), Place + ' reads ' + Run.Value(Name));
        var Watch := Run.Session.GetDataBreakpointInfo(Name, 0);
        Problems.Check(not Watch.CanWatch and Watch.Reason.Contains(Wanted), Place + ' can be watched, or not because: ' + Watch.Reason);
        var NewValue, NewType: string;
        Problems.Check(not Run.Session.SetLocalVariable(Name, '1', NewValue, NewType) and NewValue.Contains(Wanted),
          Place + ' was assigned: ' + NewValue);
      end;
    end);
end;

procedure Assign(Run: TSampleRun; const Name, Text, Shown: string; var Problems: TProblems);
begin
  var Place    := Format('%s %s.%s', [Run.Caption, Run.RoutineName, Name]);
  var Variable := 'G' + Name.Substring(1);
  var Before   := Run.Value('@' + Name);
  var NewValue, NewType: string;
  if not Run.Session.SetLocalVariable(Name, Text, NewValue, NewType) then
    Problems.Check(False, Format('%s := %s refused: %s', [Place, Text, NewValue]));
  Problems.Check(Run.Value(Variable).StartsWith(Shown), Format('%s := %s: the variable is %s', [Place, Text, Run.Value(Variable)]));
  Problems.Check(Run.Value(Name).StartsWith(Shown), Format('%s := %s: it reads %s', [Place, Text, Run.Value(Name)]));
  Problems.Check(Run.Value('@' + Name) = Before, Place + ': the reference has moved');
end;

procedure TParameterValueTests.ReferenceParameters_AssignmentWritesTheCallersVariable;
begin
  OnBothBitnesses('VAR_SIMPLE',
    procedure(Run: TSampleRun; var Problems: TProblems)
    begin
      var Routines := 0;
      while Run.NextStop do begin
        Inc(Routines);
        Assign(Run, 'XInteger', IntToStr(70 + Routines), IntToStr(70 + Routines), Problems);
        Assign(Run, 'XByte', IntToStr(90 + Routines), IntToStr(90 + Routines), Problems);
        Assign(Run, 'XInt64', IntToStr(7000 + Routines), IntToStr(7000 + Routines), Problems);
        Assign(Run, 'XDouble', '8.5', '8.5', Problems);
        Problems.Check(Run.Value('GInteger') = IntToStr(70 + Routines), Run.Caption + ': a neighbour was written');
      end;
      Problems.Check(Routines = 3, Format('%s: %d routines', [Run.Caption, Routines]));
    end);
end;

type
  TRemovals = class
  public
    Names: string;
    procedure Removed(const Bp: TSessionDataBreakpoint; const Reason: string);
  end;

procedure TRemovals.Removed(const Bp: TSessionDataBreakpoint; const Reason: string);
begin
  Names := Names + Bp.DisplayName + ' ';
end;

// Arms the parameter as the Variables panel does (its name) or as a request
// that names an expression does.
function Arm(Run: TSampleRun; ByName: Boolean; var Problems: TProblems): Boolean;
begin
  var Address := Run.Session.EvaluateForFrame('@Counter', 0).RawValue;
  var Info := Run.Session.GetDataBreakpointInfo('Counter', 0);
  Problems.Check(Info.CanWatch and (Info.Address = Address) and (Info.SizeBytes = 4), Format(
    '%s: to be watched at $%x, %d bytes (%s); the variable is at $%x', [Run.Caption, Info.Address, Info.SizeBytes, Info.Reason, Address]));
  var Spec := Run.Session.DataBreakpointSpecFor('@Counter', 4, True);
  if ByName then begin
    Spec := Default(TDataBpSpec);
    Spec.Expression  := Format('$%x', [Info.Address]);
    Spec.SizeBytes   := Info.SizeBytes;
    Spec.WriteOnly   := True;
    Spec.DisplayName := Info.DisplayName;
    Spec.Frame       := Info.Frame;
  end;
  var Armed := Run.Session.SetDataBreakpoints([Spec]);
  Result := (Length(Armed) = 1) and Armed[0].Verified;
  if not Result then
    Problems.Check(False, Run.Caption + ': not armed: ' + Armed[0].Message);
end;

// Every stop until the next marked line: `42 in Bump, 50 in RunLifetimes`.
// The first write to a stack slot whose frame has ended stops too, and says so.
function WritesUntilTheNextMark(Run: TSampleRun; Removals: TRemovals): string;
begin
  Result := '';
  while Run.NextStop and (Run.Session.Snapshot.StopReason = srDataBreakpoint) do begin
    if (Removals.Names <> '') and Run.Session.Snapshot.DataBreakpointDescription.Contains('STALE: ') then
      Continue;
    if Result <> '' then
      Result := Result + ', ';
    // `Counter: $29 -> $2A ...`
    var Written := Run.Session.Snapshot.DataBreakpointDescription.Split(['-> '])[1].Split([' ', ',', ')'])[0];
    Result := Result + Format('%d in %s', [StrToInt(Written), Run.RoutineName]);
  end;
end;

procedure TParameterValueTests.ReferenceParameters_DataBreakpointFollowsTheVariable;
const
  // The writes seen for each arming, and whether its owner ends before the next.
  WRITES: array[0..4] of string = (
    '42 in Bump, 50 in RunLifetimes',
    '61 in Bump, 70 in RunLifetimes',
    '101 in Bump, 200 in BumpACallersVariable',
    '201 in Bump, 300 in BumpACallersVariable',
    '81 in Bump, 91 in BumpACopy');
begin
  for var ByName in [True, False] do
    OnBothBitnesses('VAR_',
      procedure(Run: TSampleRun; var Problems: TProblems)
      begin
        while Run.NextStop and not Run.RoutineName.EndsWith('NoVariable') do ;
        var Removals := TRemovals.Create;
        try
          Run.Session.OnDataBreakpointRemoved := Removals.Removed;
          Run.NextStop;
          for var I := 0 to High(WRITES) do begin
            Problems.Check(Run.RoutineName = 'Bump', Format('%s, %d: in %s', [Run.Caption, I, Run.RoutineName]));
            if not Arm(Run, ByName, Problems) then
              Exit;
            Removals.Names := '';
            var Seen := WritesUntilTheNextMark(Run, Removals);
            Problems.Check(Seen = WRITES[I], Format('%s, %d: %s, expected %s', [Run.Caption, I, Seen, WRITES[I]]));
            var OwnerHasEnded := I >= 3;
            Problems.Check((Removals.Names <> '') = OwnerHasEnded, Format('%s, %d: removed "%s"', [Run.Caption, I, Removals.Names]));
            Run.Session.SetDataBreakpoints([]);
            if OwnerHasEnded and (I < High(WRITES)) then
              Run.NextStop;
          end;
          Run.Session.OnDataBreakpointRemoved := nil;
        finally
          Removals.Free;
        end;
      end);
end;

initialization
  TDUnitX.RegisterTestFixture(TParameterValueTests);

end.
