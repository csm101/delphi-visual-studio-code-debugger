unit EvalScopeTests;

// Which declaration a name means, and what is said when its type is not known
// (EvalScopeSample.dpr, both bitnesses, with every kind of debug information and
// with a .rsm and a .map alone).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TEvalScopeTests = class
  public
    /// <summary>A field, a property and a method that hide the ancestor's: the
    /// most derived one from outside and from the class, the ancestor's own from
    /// a method of the ancestor and through a cast.</summary>
    [Test] procedure HiddenMembers_TheMostDerivedDeclarationWins;
    /// <summary>Both fields are among the children, each with its own value and
    /// an expression that reads it.</summary>
    [Test] procedure HiddenMembers_ExpansionShowsBoth;
    /// <summary>An assignment writes the field it names and no other.</summary>
    [Test] procedure HiddenMembers_AssignmentWritesTheRightOne;

    /// <summary>GitHub issue #11: the type of a variable is not known, for good
    /// or not yet. No value, no class name: the reason.</summary>
    [Test] procedure UnknownType_IsRefusedWithTheReason;

    /// <summary>GitHub issue #15: indexed properties behind a property, of a base
    /// class, of a generic instantiation.</summary>
    [Test] procedure IndexedProperties_ReadRight;

    /// <summary>GitHub issue #14: a global qualified with its unit.</summary>
    [Test] procedure UnitQualifiedGlobals_ReadTheVariableOfThatUnit;
    /// <summary>A name the unit does not have, a unit the program does not
    /// have.</summary>
    [Test] procedure UnitQualifiedGlobals_AreRefusedNotGuessed;
    /// <summary>A local of the name of a unit hides the unit.</summary>
    [Test] procedure ALocalNamedLikeAUnit_KeepsItsPlace;

    /// <summary>`Text + 1` and the others Delphi does not compile: refused, with
    /// the operation and both types.</summary>
    [Test] procedure Operators_RefuseTheOperandsDelphiRefuses;
    /// <summary>Numbers, texts of every kind, sets, Booleans and pointers
    /// compute as before.</summary>
    [Test] procedure Operators_KeepWhatDelphiAccepts;

    /// <summary>A result in a register, one behind a hidden pointer and each size
    /// of record: with an argument, which the hidden pointer moves.</summary>
    [Test] procedure Calls_EveryResultComesBackRight;
    /// <summary>A procedure has no value; a constructor is not called.</summary>
    [Test] procedure Calls_OfAProcedureOrAConstructor_ShowNoValue;
    /// <summary>What is returned is not recorded: the raw register, labelled, and
    /// with arguments no call at all.</summary>
    [Test] procedure Calls_WithAnUnknownResult_AreNeverShownTyped;
  end;

implementation

uses
  System.SysUtils, System.Classes, Winapi.Windows,
  DebugTarget, ExceptionRules, DebugInfoTypes, DebugInfoSet, DebugSessionTypes, DebugSession, ScopeRun;

const
  SAMPLE_NAME = 'EvalScopeSample';

procedure OnEveryBuild(const Builds: array of TBuild; const Args: string; const Test: TScopeCheck);
begin
  ScopeRun.OnEveryBuild(SAMPLE_NAME, Builds, Args, Test);
end;

{ hidden members }

procedure TEvalScopeTests.HiddenMembers_TheMostDerivedDeclarationWins;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('GHiding.FTag', '3');
      Run.Expect('GHiding.Tag', '1003');
      Run.Expect('GHiding.FMark', '''own mark''');
      Run.Expect('GHiding.Mark', '''own mark''');
      Run.Expect('GHiding.Title', '''own title''');
      Run.Expect('GHiding.Describe()', '2');
      Run.Expect('TMarked(GHiding).FMark', '100');
      Run.Expect('TMarked(GHiding).Mark', '100');
      Run.RunTo('EvalScopeSample.dpr', 'IN_DESCENDANT');
      Run.Expect('FTag', '3');
      Run.Expect('Self.FTag', '3');
      Run.Expect('FMark', '''own mark''');
      Run.Expect('Mark', '''own mark''');
      Run.Expect('Title', '''own title''');
      Run.RunTo('EvalScopeSample.dpr', 'IN_ANCESTOR');
      Run.Expect('FMark', '100');
      Run.Expect('Self.FMark', '100');
      Run.Expect('Mark', '100');
      Run.Expect('Title', '''ancestor title''');
      Run.Expect('FTag', '1003');
    end);
end;

procedure TEvalScopeTests.HiddenMembers_ExpansionShowsBoth;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'IN_DESCENDANT');
      var Seen := '';
      var Children := Run.FieldRows(Run.Local('Self'));
      for var Child in Children do begin
        if not (Child.Name.EndsWith('FTag') or Child.Name.EndsWith('FMark')) then
          Continue;
        var Shown := WithoutEcho(Child.Value);
        Seen := Seen + Child.Name + '=' + Shown + ' ';
        Run.Check(Run.Value(Child.EvaluateName) = Shown, Format('%s shows %s, its expression %s reads %s',
          [Child.Name, Shown, Child.EvaluateName, Run.Value(Child.EvaluateName)]));
      end;
      for var Row in ['TComponent.FTag=1003 ', ' FTag=3 ', 'TMarked.FMark=100 ', ' FMark=''own mark'' '] do
        Run.Check((' ' + Seen).Contains(Row), Format('no row "%s" in: %s', [Row, Seen]));
    end);
end;

procedure TEvalScopeTests.HiddenMembers_AssignmentWritesTheRightOne;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'IN_DESCENDANT');
      var NewValue, NewType: string;
      var Handle := Run.Local('Self').Handle;
      Run.Check(Run.Session.SetFieldVariable(Handle, 'FTag', '4', NewValue, NewType), 'FTag := 4 refused: ' + NewValue);
      Run.Expect('GHiding.FTag', '4');
      Run.Expect('GHiding.Tag', '1003');
      Run.Check(Run.Session.SetFieldVariable(Handle, 'TComponent.FTag', '1004', NewValue, NewType),
        'TComponent.FTag := 1004 refused: ' + NewValue);
      Run.Expect('GHiding.FTag', '4');
      Run.Expect('GHiding.Tag', '1004');
      Run.Check(Run.Session.SetFieldVariable(Handle, 'TMarked.FMark', '101', NewValue, NewType),
        'TMarked.FMark := 101 refused: ' + NewValue);
      Run.Expect('GHiding.FMark', '''own mark''');
      Run.Expect('TMarked(GHiding).FMark', '101');
    end);
end;

{ unknown types }

procedure TEvalScopeTests.UnknownType_IsRefusedWithTheReason;
const
  REASON: array[twMissing..twStillLoading] of string = (
    'its type is not in the loaded debug information',
    'its type is not known yet, the symbols are still loading');
begin
  OnEveryBuild([bFull], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeUnitA.pas', 'LOCAL_NAMED_LIKE_UNIT');
      var Shown := Run.Value('GHiding');
      for var Withheld in [twMissing, twStillLoading] do begin
        TDebugInfoSet.TypesWithheldForTests := Withheld;
        try
          // An object, a string, an integer: as globals and as a local.
          for var Name in ['GHiding', 'GOnlyInA', 'GShared', 'EvalScopeUnitA', 'Added'] do
            Run.ExpectRefusal(Name, REASON[Withheld]);
          var Arguments := Run.Session.GetCallStack[0].Arguments;
          Run.Check(Arguments.StartsWith('Added: <its type is not'), 'the frame''s arguments read ' + Arguments);
          var Listed := Run.Local('EvalScopeUnitA');
          Run.Check(Listed.Value.Contains(REASON[Withheld]), 'the local is listed as ' + Listed.Value);
          Run.Check(not Listed.Expandable, 'the local can be expanded');
        finally
          TDebugInfoSet.TypesWithheldForTests := twNothing;
        end;
      end;
      Run.Check(Run.Value('GHiding') = Shown, 'GHiding is not back: ' + Run.Value('GHiding'));
    end);
end;

{ indexed properties }

procedure TEvalScopeTests.IndexedProperties_ReadRight;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('Root.Table[1].Name', '''element-1''');
      Run.Expect('Root.Table.Slots[0].Name', '''element-0''');
      Run.Expect('Root.Table.Entries[1].Name', '''element-1''');
      Run.Expect('Root.Table.Count', '2');
      Run.Expect('Single[0].Name', '''single-0''');
      Run.Expect('Single.Items[0].Name', '''single-0''');
      Run.Expect('Generic[0].Name', '''generic-0''');
      Run.Expect('Generic.Items[0].Name', '''generic-0''');
      Run.Expect('Generic.Count', '1');
      Run.Check(Run.Value('Root.Table[0]').EndsWith('(TSubElement)'), 'Root.Table[0] reads ' + Run.Value('Root.Table[0]'));
      Run.Check(Run.Value('Generic[0]').EndsWith('(TElement)'), 'Generic[0] reads ' + Run.Value('Generic[0]'));
    end);
end;

{ unit-qualified globals }

procedure TEvalScopeTests.UnitQualifiedGlobals_ReadTheVariableOfThatUnit;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('EvalScopeUnitA.GShared', '11');
      Run.Expect('EvalScope.Dotted.GShared', '22');
      Run.Expect('evalscope.dotted.gshared', '22');
      Run.Expect('EvalScope.Dotted.GOnlyInDotted + 1', '2201');
      Run.Expect('EvalScopeUnitA.GOnlyInA', '''only A''');
      Run.Expect('EvalScopeSample.Root.Table.Count', '2');
    end);
  OnEveryBuild([bFull], '-package',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('EvalScopePkgUnit.GShared', '33');
      Run.Expect('EvalScopePkgUnit.GOnlyInPackage', '3300');
      Run.Expect('EvalScopeUnitA.GShared', '11');
      Run.Expect('EvalScope.Dotted.GShared', '22');
    end);
end;

procedure TEvalScopeTests.UnitQualifiedGlobals_AreRefusedNotGuessed;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.ExpectRefusal('EvalScopeUnitA.GOnlyInDotted', 'has no variable GOnlyInDotted of unit EvalScopeUnitA');
      Run.ExpectRefusal('EvalScope.Dotted.GOnlyInA', 'has no variable GOnlyInA of unit EvalScope.Dotted');
      Run.ExpectRefusal('NoSuchUnit.GShared', 'not found');
      Run.ExpectRefusal('EvalScopePkgUnit.GShared', 'not found');
    end);
  // A class the .rsm does not describe has a symbol all the same, its VMT: not
  // a routine to call.
  OnEveryBuild([bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      var Undescribed := 0;
      for var ClassName in ['TRegGroups', 'TPersistent'] do begin
        var Members: TArray<TClassMember>;
        if Run.Session.DebugInfo.GetClassMembers(ClassName, Members) then
          Continue;
        Inc(Undescribed);
        Run.ExpectRefusal(ClassName + '(5)', 'is a class, not a procedure');
      end;
      Run.Check(Undescribed > 0, 'every class is described, nothing was tried');
    end);
end;

procedure TEvalScopeTests.ALocalNamedLikeAUnit_KeepsItsPlace;
begin
  OnEveryBuild([bFull], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeUnitA.pas', 'LOCAL_NAMED_LIKE_UNIT');
      Run.Expect('EvalScopeUnitA.GShared', '77');
      Run.Expect('GShared', '11');
      Run.Expect('EvalScope.Dotted.GShared', '22');
    end);
end;

{ operators }

procedure TEvalScopeTests.Operators_RefuseTheOperandsDelphiRefuses;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      for var Expr in ['GText + 1', '1 + GText', 'GText - 1', 'GText * 2', 'GText + 1.5', 'GAnsi + 1', 'GText + GCount',
                       'GText and True', 'GText div 2', 'GText shl 1', 'GHiding + 1', 'GFlag + 1', 'GReal and 1', 'GReal div 2',
                       'GChars * 2', 'GChars + GChars', 'GText + GReal'] do
        Run.ExpectRefusal(Expr, 'cannot be applied to "');
      for var Expr in ['-GText', 'not GText', '-GFlag', 'not GReal', '-GHiding'] do
        Run.ExpectRefusal(Expr, 'cannot be applied to "');
      var Refusal := Run.Value('GText + GCount');
      Run.Check((Refusal = '<<operator "+" cannot be applied to "string" and "Integer">>') or
        (Refusal = '<<operator "+" cannot be applied to "UnicodeString" and "Integer">>'), 'the refusal reads ' + Refusal);
    end);
end;

procedure TEvalScopeTests.Operators_KeepWhatDelphiAccepts;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('GText + ''!''', '''some text!''');
      Run.Expect('GText + GChar', '''some textc''');
      Run.Expect('GAnsi + GText', '''ansisome text''');
      Run.Expect('GCount + 1', '42');
      Run.Expect('GCount - 1.5', '39.5');
      Run.Expect('GReal * 2', '3');
      Run.Expect('-GCount', '-41');
      Run.Expect('not GFlag', 'False');
      Run.Expect('GFlag and (GCount = 41)', 'True');
      Run.Expect('(GCount shl 1) or 1', '83');
      Run.Expect('(GBytes + 2) - GBytes', '2');
      Run.Expect('(GChars + 2) - GChars', '2');
      Run.Expect('(4 + GInteger) - GInteger', '4');
    end);
end;

{ results of explicit calls }

procedure TEvalScopeTests.Calls_EveryResultComesBackRight;
begin
  OnEveryBuild([bFull, bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('ReturnTwoWords(7).Low', '7');
      Run.Expect('ReturnTwoWords(7).High', '8');
      Run.Expect('ReturnThreeBytes(7).Third', '9');
      Run.Expect('ReturnTwoIntegers(7).Right', '8');
      Run.Expect('ReturnText(7)', '''text 7''');
      Run.Expect('Single.GetItem(0).Name', '''single-0''');
      Run.Expect('ReturnPointer(1) - GInteger', '4');
      Run.ExpectRefusal('ReturnRoutine(1)', 'its type is not in the loaded debug information');
    end);
  OnEveryBuild([bFull], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      Run.Expect('ReturnNamed(7).Name', '''named 7''');
      Run.Expect('ReturnFourBytes(7)', '[7, 8, 9, 10]');
      Run.Expect('ReturnFourBytes(7)[2]', '9');
      Run.Expect('ReturnPointer(1)^', '200');
      // Its body never mentions the result: only the signature tells.
      Run.Expect('ReturnNothingMuch()', '''''');
      Run.Expect('IntToStr(5)', '''5''');
      // The first result that is not in a symbol of the routine: the issue's.
      var List := Run.Session.EvaluateForFrame('Generic.GetPList()', 0);
      Run.Check(List.TypeName = '^^TElement', Format('Generic.GetPList() is of the type %s: %s', [List.TypeName, List.Value]));
      Run.Expect('Generic.GetPList()^^.Name', '''generic-0''');
    end);
end;

procedure TEvalScopeTests.Calls_OfAProcedureOrAConstructor_ShowNoValue;
const
  NO_VALUE = 'called, it is a procedure and returns nothing';
begin
  OnEveryBuild([bFull], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      for var Expr in ['NoteAnother()', 'NoteMany(5)'] do begin
        var Got := Run.Session.EvaluateForFrame(Expr, 0);
        Run.Check(Got.Success and (Got.TypeName = '') and (Got.Value = '<' + NO_VALUE + '>'),
          Format('%s: "%s" of the type "%s" %s', [Expr, Got.Value, Got.TypeName, Got.ErrorText]));
      end;
      Run.Expect('GNotes', '6');
      Run.ExpectRefusal('Integer(NoteAnother())', NO_VALUE);
      Run.ExpectRefusal('NoteAnother() + 1', NO_VALUE);
      Run.ExpectRefusal('TElement.Create(GText)', 'TElement.Create: not called, it is a constructor');
    end);
end;

procedure TEvalScopeTests.Calls_WithAnUnknownResult_AreNeverShownTyped;
const
  LABELLED: array[Boolean] of string = ('raw register value: EAX = $', 'raw register value: RAX = $');
begin
  OnEveryBuild([bRsmOnly], '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo('EvalScopeSample.dpr', 'MAIN');
      var Is64 := Run.Session.EvaluateForFrame('SizeOf(Pointer)', 0).RawValue = 8;
      var List := Run.Session.EvaluateForFrame('Generic.GetPList()', 0);
      Run.Check(List.Success and (List.TypeName = '') and List.Value.StartsWith('<') and List.Value.Contains(LABELLED[Is64]),
        Format('Generic.GetPList(): "%s" of the type "%s" %s', [List.Value, List.TypeName, List.ErrorText]));
      Run.ExpectRefusal('Generic.GetPList() + 1', 'is not in the loaded debug information');
      // Made, with an argument it ignores.
      var Noted := Run.Session.EvaluateForFrame('NoteAnother()', 0);
      Run.Check(Noted.Success and (Noted.TypeName = '') and Noted.Value.StartsWith('<called, '),
        Format('NoteAnother(): "%s" of the type "%s" %s', [Noted.Value, Noted.TypeName, Noted.ErrorText]));
      Run.Expect('GNotes', '1');
      // Not made: a hidden result pointer would have moved the argument.
      Run.ExpectRefusal('NoteMany(5)', 'NoteMany: not called, the loaded debug information does not say what it returns');
      Run.ExpectRefusal('IntToStr(5)', 'IntToStr: not called');
      Run.Expect('GNotes', '1');
    end);
end;

initialization
  TDUnitX.RegisterTestFixture(TEvalScopeTests);

end.
