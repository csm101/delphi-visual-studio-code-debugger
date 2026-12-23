unit OldObjectTests;

// Where the members of a value are: in the object a reference leads to, in what
// a pointer points at, or in the value itself (OldObjectSample.dpr, both
// bitnesses, with every kind of debug information and with a .rsm and a .map
// alone).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TOldObjectTests = class
  public
    /// <summary>`Item^.Member` is `Item.Member` for a class variable: fields, one
    /// that hides the ancestor's, properties, methods, ClassName, chains.</summary>
    [Test] procedure ClassVariable_ReadsTheSameWithTheCaret;
    /// <summary>`^` on a pointer to a class variable follows that pointer
    /// once.</summary>
    [Test] procedure PointerToAClassVariable_IsFollowedOnce;
    /// <summary>A pointer to a record or to an old-style object, dotted with and
    /// without the caret.</summary>
    [Test] procedure PointerToAValue_ReadsTheSameWithTheCaret;
    /// <summary>nil, a caret too many, a caret on what is no pointer: the
    /// reason.</summary>
    [Test] procedure WhatCannotBeFollowed_IsRefusedWithTheReason;

    /// <summary>An old-style object as a global, a field, an array element, with
    /// an ancestor, with virtual methods.</summary>
    [Test] procedure OldObject_FieldsReadRightWhereverItIs;
    /// <summary>One whose first field looks like the start of an instance is
    /// still not one.</summary>
    [Test] procedure OldObject_StartingWithAReference_IsNoInstance;
    /// <summary>As a local and as a parameter by value, <c>var</c> and
    /// <c>const</c>.</summary>
    [Test] procedure OldObject_LocalsAndParametersReadRight;
    /// <summary>Self and the bare names of its members inside its
    /// methods.</summary>
    [Test] procedure OldObject_SelfInsideItsMethods;
    /// <summary>Methods and properties, virtual methods through the object's own
    /// VMT.</summary>
    [Test] procedure OldObject_MethodsAreCalledOnTheObject;
    /// <summary>No constructor run, an overload, a constructor: no call.</summary>
    [Test] procedure OldObject_CallsThatAreNotCertainAreRefused;
    /// <summary>Its rows in the Variables view, each with an expression that reads
    /// the same.</summary>
    [Test] procedure OldObject_ExpandsToItsFields;
    /// <summary>An assignment writes the field and nothing else.</summary>
    [Test] procedure OldObject_AssignmentWritesTheField;
    /// <summary>`@X.Field` and the address of a data breakpoint are those of the
    /// field.</summary>
    [Test] procedure OldObject_AddressesAreTheFields;

    /// <summary>An array of references has the stride of a pointer.</summary>
    [Test] procedure ArrayOfClassReferences_ReadsEachElement;
    /// <summary>`Echo(3)` and `Cells[2]` in a method are the object's; elsewhere a
    /// method is not called without one.</summary>
    [Test] procedure BareMethodNames_AreCalledOnSelf;
    /// <summary>What the type tables call each type.</summary>
    [Test] procedure TypeKinds_TellAnObjectFromAClass;
  end;

implementation

uses
  System.SysUtils,
  DebugInfoTypes, DebugSessionTypes, DebugSession, ScopeRun;

const
  SAMPLE_NAME = 'OldObjectSample';
  SOURCE_NAME = 'OldObjectSample.dpr';

  // Why a build without TD32 has no answer.
  NO_TARGET    = 'does not say to what';
  NO_ANCESTORS = 'does not record the ancestors of an object';
  NO_VMT       = 'does not say where the object keeps its VMT';
  NO_TYPE      = 'its type is not in the loaded debug information';

type
  // An expression and its value. RsmReason is why there is none without TD32.
  TReading = record
    Expr:      string;
    Wanted:    string;
    RsmReason: string;
  end;

function Reads(const Expr, Wanted: string; const RsmReason: string = ''): TReading;
begin
  Result.Expr      := Expr;
  Result.Wanted    := Wanted;
  Result.RsmReason := RsmReason;
end;

procedure ExpectAll(Run: TScopeRun; const Readings: array of TReading);
begin
  for var Reading in Readings do
    if (Run.Build = bRsmOnly) and (Reading.RsmReason <> '') then
      Run.ExpectRefusal(Reading.Expr, Reading.RsmReason)
    else
      Run.Expect(Reading.Expr, Reading.Wanted);
end;

procedure AtMarker(const Marker: string; const Builds: array of TBuild; const Test: TScopeCheck);
begin
  var Body := Test;
  OnEveryBuild(SAMPLE_NAME, Builds, '',
    procedure(Run: TScopeRun)
    begin
      Run.RunTo(SOURCE_NAME, Marker);
      Body(Run);
    end);
end;

procedure ExpectAllAt(const Marker: string; const Readings: TArray<TReading>);
begin
  AtMarker(Marker, [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      ExpectAll(Run, Readings);
    end);
end;

{ references and pointers }

procedure TOldObjectTests.ClassVariable_ReadsTheSameWithTheCaret;
begin
  ExpectAllAt('MAIN', [
    Reads('GItem.FName', '''item'''),
    Reads('GItem^.FName', '''item'''),
    Reads('GItem^.FPt.X', '7'),
    Reads('GItem^.FTag', '''own tag'''),
    Reads('TBaseItem(GItem)^.FTag', '5'),
    Reads('GItem^.ClassName', '''TGadget'''),
    Reads('GItem^.Title', '''title item'''),
    Reads('GItem^.Cells[2]', '25'),
    Reads('GItem^.Echo(3)', '8'),
    Reads('GItem^.FNext^.FName', '''next'''),
    Reads('GItem^.FNext^.Title', '''title next'''),
    Reads('GItem^.FNext^.Cells[2]', '20'),
    Reads('GItem^.FObj.Nome', '''in a class'''),
    Reads('GItem^.FPtr^.Valore', '22')]);
  ExpectAllAt('IN_ITEM', [
    Reads('Self^.FTag', '''own tag'''),
    Reads('Self.FTag', '''own tag'''),
    Reads('Self^.FNext^.Title', '''title next'''),
    Reads('Self^.ClassName', '''TGadget'''),
    Reads('TBaseItem(Self)^.FTag', '5')]);
end;

procedure TOldObjectTests.PointerToAClassVariable_IsFollowedOnce;
begin
  ExpectAllAt('MAIN', [
    Reads('GItemPtr^.FName', '''item''', NO_TARGET),
    Reads('GItemPtr.FName', '''item''', NO_TARGET),
    Reads('GItemPtr^^.FName', '''item''', NO_TARGET),
    Reads('GItemPtr^.FTag', '''own tag''', NO_TARGET),
    Reads('GItemPtr^.ClassName', '''TGadget''', NO_TARGET),
    Reads('GItemPtr^.Cells[1]', '15', NO_TARGET)]);
  AtMarker('MAIN', [bFull],
    procedure(Run: TScopeRun)
    begin
      Run.Check(Run.Value('GItemPtr^') = Run.Value('GItem'), 'GItemPtr^ reads ' + Run.Value('GItemPtr^'));
      Run.ExpectRefusal('GItemPtr^^^.FName', 'one ^ too many');
      Run.Check(Run.Value('GItemPtr') = Run.Value('@GItem'), Format('GItemPtr reads %s, @GItem %s',
        [Run.Value('GItemPtr'), Run.Value('@GItem')]));
    end);
  // A `var` parameter of a class.
  ExpectAllAt('BY_REFERENCE', [
    Reads('Item.FName', '''item'''),
    Reads('Item^.FName', '''item'''),
    Reads('Item^.FTag', '''own tag'''),
    Reads('Item.Cells[1]', '15')]);
end;

procedure TOldObjectTests.PointerToAValue_ReadsTheSameWithTheCaret;
begin
  ExpectAllAt('MAIN', [
    Reads('GRecPtr.A', '11', NO_TARGET),
    Reads('GRecPtr^.A', '11', NO_TARGET),
    Reads('GRecPtr^.Inner.Nome', '''in a record''', NO_TARGET),
    Reads('GRecPtr.Twice', '22', NO_TARGET),
    Reads('GPlainPtr.Valore', '22', NO_TARGET),
    Reads('GPlainPtr^.Valore', '22', NO_TARGET),
    Reads('GPlainPtr.Nome', '''plain''', NO_TARGET),
    Reads('GPlainPtr^.Nome', '''plain''', NO_TARGET),
    Reads('GPlainPtr^.Doubled', '44', NO_TARGET),
    Reads('GPlainPtr.Scaled[3]', '66', NO_TARGET),
    Reads('GChildPtr^.Nome', '''child''', NO_TARGET),
    Reads('GTinyPtr.Only', '51', NO_TARGET),
    Reads('GTinyPtr^.Only', '51', NO_TARGET),
    Reads('GHolderPtr.Count', '81', NO_TARGET),
    Reads('GHolderPtr^.Item^.FName', '''item''', NO_TARGET),
    Reads('GMetaPtr.Count', '82', NO_TARGET),
    Reads('GVirtPtr^.Letters', '''virtual child''', NO_TARGET)]);
  // RTTI names what a pointer field points to.
  ExpectAllAt('MAIN', [
    Reads('GItem.FPtr.Nome', '''plain'''),
    Reads('GItem.FPtr^.Doubled', '44')]);
end;

procedure TOldObjectTests.WhatCannotBeFollowed_IsRefusedWithTheReason;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.ExpectRefusal('GNilItem.FTag', 'nil');
      Run.ExpectRefusal('GNilItem^.FTag', 'nil');
      Run.ExpectRefusal('GNilItem.Echo(1)', 'nil');
      // A reference that leads to something else than an object.
      Run.ExpectRefusal('TGadget(@GPlain).FName', 'does not refer to an object');
      Run.ExpectRefusal('GItem^^.FName', 'one ^ too many');
      Run.ExpectRefusal('GPlain^', 'TPlainObj is not a pointer');
      Run.ExpectRefusal('GRec^.A', 'TRec is not a pointer');
      Run.ExpectRefusal('GItem.Nothing', 'has no member Nothing');
      Run.ExpectRefusal('GPlain.Nothing', 'has no member Nothing');
      if Run.Build <> bFull then
        Exit;
      Run.ExpectRefusal('GNilPlain.Valore', 'nil');
      Run.ExpectRefusal('GNilPlain^.Valore', 'nil');
      Run.ExpectRefusal('GNilPlain.Doubled', 'nil');
    end);
end;

{ old-style objects }

procedure TOldObjectTests.OldObject_FieldsReadRightWhereverItIs;
begin
  ExpectAllAt('MAIN', [
    Reads('GPlain.Valore', '22'),
    Reads('GPlain.Nome', '''plain'''),
    Reads('GTiny.Only', '51'),
    Reads('GChild.Extra', '32'),
    Reads('GChild.Valore', '31', NO_ANCESTORS),
    Reads('GChild.Nome', '''child''', NO_ANCESTORS),
    Reads('GVirtual.Number', '41'),
    Reads('GVirtual.Letters', '''virtual'''),
    Reads('GVirtChild.Tail', '43'),
    Reads('GVirtChild.Letters', '''virtual child''', NO_ANCESTORS),
    Reads('GBare.Late', '53'),
    Reads('GRec.Inner.Valore', '12'),
    Reads('GRec.Inner.Nome', '''in a record'''),
    Reads('GItem.FObj.Valore', '61'),
    Reads('GItem.FObj.Nome', '''in a class'''),
    Reads('GItem.FObjs[1].Nome', '''field element 1''', 'not found'),
    Reads('GStatic[1].Valore', '91', NO_TYPE),
    Reads('GStatic[2].Nome', '''static 2''', NO_TYPE),
    Reads('GDynamic[0].Valore', '95'),
    Reads('GDynamic[1].Nome', '''dynamic 1'''),
    Reads('GDynamic[1].Doubled', '192'),
    Reads('SizeOf(GTiny)', '4')]);
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.Expect('SizeOf(GPlain) - 2 * SizeOf(GItem)', '0');
    end);
end;

procedure TOldObjectTests.OldObject_StartingWithAReference_IsNoInstance;
begin
  ExpectAllAt('MAIN', [
    Reads('GHolder.Count', '81'),
    Reads('GHolder.Item.FName', '''item'''),
    Reads('GHolder.Item^.FPt.Y', '8'),
    Reads('GMeta.Count', '82')]);
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.ExpectRefusal('GHolder.ClassName', 'has no member ClassName');
      Run.ExpectRefusal('GHolder.FName', 'has no member FName');
      for var Name in ['GHolder', 'GMeta'] do
        Run.Check(Run.Value(Name).EndsWith('Obj)'), Format('%s reads %s', [Name, Run.Value(Name)]));
    end);
end;

procedure TOldObjectTests.OldObject_LocalsAndParametersReadRight;
begin
  ExpectAllAt('LOCALS', [
    Reads('Mine.Valore', '71'),
    Reads('Mine.Nome', '''local'''),
    Reads('Mine.Doubled', '142'),
    Reads('MyTiny.Only', '72'),
    Reads('MyVirtual.Tail', '74'),
    Reads('MyVirtual.Letters', '''virtual local''', NO_ANCESTORS),
    Reads('MyVirtual.Kind', '2', NO_VMT),
    Reads('Pointed.Valore', '71', NO_TARGET),
    Reads('Pointed^.Nome', '''local''', NO_TARGET),
    Reads('MyItem^.FName', '''item''')]);
  ExpectAllAt('BY_VALUE', [
    Reads('Given.Valore', '22'),
    Reads('Given.Nome', '''plain'''),
    Reads('Given.Doubled', '44'),
    Reads('GivenTiny.Only', '51')]);
  ExpectAllAt('BY_REFERENCE', [
    Reads('Shared.Valore', '22'),
    Reads('Shared.Nome', '''plain'''),
    Reads('Shared.Sum(1)', '23'),
    Reads('Fixed.Valore', '91'),
    Reads('Fixed.Nome', '''static 1'''),
    Reads('Fixed.Sum(1)', '92')]);
end;

procedure TOldObjectTests.OldObject_SelfInsideItsMethods;
begin
  ExpectAllAt('IN_OBJECT', [
    Reads('Self.Valore', '22'),
    Reads('Self.Nome', '''plain'''),
    Reads('Valore', '22'),
    Reads('Nome', '''plain'''),
    Reads('Doubled', '44'),
    Reads('Self.Sum(3)', '25'),
    Reads('Sum(3)', '25'),
    Reads('Scaled[2]', '44')]);
  ExpectAllAt('IN_CHILD', [
    Reads('Extra', '32'),
    Reads('Self.Extra', '32'),
    Reads('Self.Valore', '31', NO_ANCESTORS),
    Reads('Valore', '31', 'not found'),
    Reads('Doubled', '62', 'not found'),
    Reads('inherited Sum(1)', '32', 'unknown')]);
  ExpectAllAt('IN_VIRTUAL', [
    Reads('Number', '42'),
    Reads('Letters', '''virtual child'''),
    Reads('Self.Kind', '2', NO_VMT),
    Reads('Kind', '2', NO_VMT)]);
end;

procedure TOldObjectTests.OldObject_MethodsAreCalledOnTheObject;
begin
  ExpectAllAt('MAIN', [
    Reads('GPlain.GetDoubled', '44'),
    Reads('GPlain.Doubled', '44'),
    Reads('GPlain.Direct', '22'),
    Reads('GPlain.Scaled[3]', '66'),
    Reads('GPlain.Sum(1)', '23'),
    Reads('GPlainPtr^.Sum(2)', '24', NO_TARGET),
    Reads('GChild.Doubled', '62', NO_ANCESTORS),
    Reads('GVirtual.Kind', '1', NO_VMT),
    Reads('GVirtChild.Kind', '2', NO_VMT),
    // The override, though the pointer is to the ancestor.
    Reads('GVirtPtr^.Kind', '2', NO_TARGET),
    Reads('GVirtPtr.Kind', '2', NO_TARGET),
    Reads('GVirtual.KindSeen', '1', 'does not say how this property is read'),
    Reads('GVirtPtr^.KindSeen', '2', NO_TARGET),
    Reads('GBare.Kind', '3', NO_ANCESTORS),
    Reads('GRec.Twice', '22'),
    Reads('TRec.Made(4)', '5')]);
end;

procedure TOldObjectTests.OldObject_CallsThatAreNotCertainAreRefused;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.ExpectRefusal('GOver.Plus(1)', 'it is overloaded');
      Run.Expect('GOver.Value', '54');
      Run.ExpectRefusal('GPlain.Sum', 'argument');
      Run.ExpectRefusal('GPlain.Scaled', 'INDEXED');
      if Run.Build <> bFull then
        Exit;
      Run.ExpectRefusal('GNeverInit.Kind', 'its constructor has not run');
      Run.ExpectRefusal('GVirtual.Init(3)', 'it is a constructor');
      Run.ExpectRefusal('GPlain.Sum(1, 2)', 'requires 1 argument(s)');
    end);
end;

function RowsOf(Run: TScopeRun; const Handle: TVarHandle): string;
begin
  Result := ' ';
  for var Child in Run.Session.GetChildren(Handle) do begin
    // A type with properties has its rows in two groups.
    if (Child.Name = 'fields') or (Child.Name = 'properties') then begin
      Result := Result + RowsOf(Run, Child.Handle);
      Continue;
    end;
    Result := Result + Child.Name + '=' + WithoutEcho(Child.Value) + ' ';
    // A property read by a function is called when its row is opened.
    if Child.Name = 'Doubled' then
      Result := Result + 'Opened:' + RowsOf(Run, Child.Handle);
    var HasNoValue := Child.Value = '(indexed property)';
    if (Child.EvaluateName <> '') and not Child.Expandable and not HasNoValue then
      Run.Check(Run.Value(Child.EvaluateName) = WithoutEcho(Child.Value), Format('%s shows %s, its expression %s reads %s',
        [Child.Name, WithoutEcho(Child.Value), Child.EvaluateName, Run.Value(Child.EvaluateName)]));
  end;
end;

procedure ExpectRows(Run: TScopeRun; const What: string; Handle: TVarHandle; const Rows: array of string);
begin
  var Shown := RowsOf(Run, Handle);
  for var Row in Rows do
    Run.Check(Shown.Contains(' ' + Row + ' '), Format('%s has no row "%s": %s', [What, Row, Shown]));
end;

procedure ExpectRowsOfExpression(Run: TScopeRun; const Expr: string; const Rows: array of string);
begin
  var Got := Run.Session.EvaluateForFrame(Expr, 0);
  Run.Check(Got.Expandable, Expr + ' cannot be expanded: ' + Got.Value + Got.ErrorText);
  if Got.Expandable then
    ExpectRows(Run, Expr, Got.Handle, Rows);
end;

procedure TOldObjectTests.OldObject_ExpandsToItsFields;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      ExpectRowsOfExpression(Run, 'GPlain', ['Valore=22', 'Nome=''plain''', 'Direct=22', '(value)=44']);
      ExpectRowsOfExpression(Run, 'GTiny', ['Only=51']);
      ExpectRowsOfExpression(Run, 'GRec.Inner', ['Valore=12', 'Nome=''in a record''']);
      ExpectRowsOfExpression(Run, 'GHolder', ['Count=81']);
      if Run.Build <> bFull then
        Exit;
      ExpectRowsOfExpression(Run, 'GPlainPtr^', ['Valore=22', 'Nome=''plain''']);
      ExpectRowsOfExpression(Run, 'GChild', ['Valore=31', 'Nome=''child''', 'Extra=32']);
      ExpectRowsOfExpression(Run, 'GVirtChild', ['Number=42', 'Letters=''virtual child''', 'Tail=43']);
      ExpectRowsOfExpression(Run, 'GStatic[1]', ['Valore=91', 'Nome=''static 1''']);
    end);
  AtMarker('LOCALS', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      ExpectRows(Run, 'Mine', Run.Local('Mine').Handle, ['Valore=71', 'Nome=''local''']);
      ExpectRows(Run, 'MyTiny', Run.Local('MyTiny').Handle, ['Only=72']);
    end);
  AtMarker('BY_REFERENCE', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      ExpectRows(Run, 'Shared', Run.Local('Shared').Handle, ['Valore=22', 'Nome=''plain''']);
      ExpectRows(Run, 'Fixed', Run.Local('Fixed').Handle, ['Valore=91', 'Nome=''static 1''']);
    end);
  AtMarker('IN_OBJECT', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      ExpectRows(Run, 'Self', Run.Local('Self').Handle, ['Valore=22', 'Nome=''plain''']);
    end);
end;

procedure Assign(Run: TScopeRun; Handle: TVarHandle; const Field, NewText: string);
begin
  var NewValue, NewType: string;
  Run.Check(Run.Session.SetFieldVariable(Handle, Field, NewText, NewValue, NewType),
    Format('%s := %s refused: %s', [Field, NewText, NewValue]));
end;

procedure TOldObjectTests.OldObject_AssignmentWritesTheField;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Assign(Run, Run.Session.EvaluateForFrame('GPlain', 0).Handle, 'Valore', '23');
      Run.Expect('GPlain.Valore', '23');
      Run.Expect('GPlain.Nome', '''plain''');
      Run.Expect('GPlain.Doubled', '46');
      Assign(Run, Run.Session.EvaluateForFrame('GVirtChild', 0).Handle, 'Tail', '44');
      Run.Expect('GVirtChild.Tail', '44');
      if Run.Build = bFull then
        Run.Expect('GVirtChild.Kind', '2');
    end);
  AtMarker('IN_OBJECT', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Assign(Run, Run.Local('Self').Handle, 'Valore', '24');
      Run.Expect('GPlain.Valore', '24');
      Run.Expect('Valore', '24');
    end);
end;

procedure TOldObjectTests.OldObject_AddressesAreTheFields;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      var Start := Run.Session.EvaluateForFrame('@GPlain', 0).RawValue;
      var OfNome := Run.Session.EvaluateForFrame('@GPlain.Nome', 0).RawValue;
      var PointerSize := UInt64(Run.Session.EvaluateForFrame('SizeOf(GItem)', 0).RawValue);
      Run.Check((Start <> 0) and (OfNome = Start + PointerSize), Format('@GPlain $%x, @GPlain.Nome $%x', [Start, OfNome]));
      var Watched := Run.Session.GetDataBreakpointInfo('GPlain.Valore', 0);
      Run.Check(Watched.CanWatch and (Watched.Address = Start) and (Watched.SizeBytes = 4),
        Format('GPlain.Valore is watched at $%x for %d bytes: %s', [Watched.Address, Watched.SizeBytes, Watched.Reason]));
      Watched := Run.Session.GetDataBreakpointInfo('GItem^.FPt.X', 0);
      var OfX := Run.Session.EvaluateForFrame('@GItem.FPt.X', 0).RawValue;
      Run.Check(Watched.CanWatch and (Watched.Address = OfX) and (OfX <> 0),
        Format('GItem^.FPt.X is watched at $%x, @GItem.FPt.X is $%x: %s', [Watched.Address, OfX, Watched.Reason]));
      // The object is held in the variable; `^` is not the variable.
      Run.Check(Run.Session.EvaluateForFrame('@GItem^', 0).RawValue = Run.Session.EvaluateForFrame('GItem', 0).RawValue,
        '@GItem^ is not the address of the object');
    end);
end;

{ what the same code decides }

procedure TOldObjectTests.ArrayOfClassReferences_ReadsEachElement;
begin
  ExpectAllAt('MAIN', [
    Reads('GItems[0].FName', '''item''', NO_TYPE),
    Reads('GItems[1].FName', '''next''', NO_TYPE),
    Reads('GItems[1]^.Title', '''title next''', NO_TYPE),
    Reads('GItemList[0].FName', '''item'''),
    Reads('GItemList[1].FName', '''next'''),
    Reads('GItemList[1]^.Title', '''title next''')]);
end;

procedure TOldObjectTests.BareMethodNames_AreCalledOnSelf;
begin
  ExpectAllAt('IN_ITEM', [
    Reads('Echo(3)', '8'),
    Reads('Cells[2]', '25'),
    Reads('Title', '''title item''')]);
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      Run.ExpectRefusal('Echo(3)', 'there is no object to call it on');
      Run.ExpectRefusal('GetScaled(3)', 'there is no object to call it on');
    end);
end;

procedure TOldObjectTests.TypeKinds_TellAnObjectFromAClass;
const
  KIND_CLASS  = 7;
  KIND_RECORD = 14;
begin
  AtMarker('MAIN', [bFull, bRsmOnly],
    procedure(Run: TScopeRun)
    begin
      for var Name in ['TPlainObj', 'TChildObj', 'TVirtualObj', 'TVirtualChild', 'TTinyObj', 'THolderObj', 'TMetaObj', 'TBareVirtual',
                       'TBareChild'] do begin
        var Kind := Run.Session.DebugInfo.LookupTypeKind(Name);
        // The .rsm has the kind of what RTTI was made for.
        Run.Check((Kind = KIND_RECORD) or ((Run.Build = bRsmOnly) and (Kind = 0)), Format('%s has the kind %d', [Name, Kind]));
      end;
      for var Name in ['TGadget', 'TBaseItem', 'TObject'] do
        Run.Check(Run.Session.DebugInfo.LookupTypeKind(Name) = KIND_CLASS,
          Format('%s has the kind %d', [Name, Run.Session.DebugInfo.LookupTypeKind(Name)]));
    end);
end;

initialization
  TDUnitX.RegisterTestFixture(TOldObjectTests);

end.