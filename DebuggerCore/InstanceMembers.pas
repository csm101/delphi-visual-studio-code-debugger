unit InstanceMembers;

// The members of one live object, class by class.
//
// A class may declare a field, a property or a method that an ancestor already
// has: a form's own private `FTag` next to TComponent's. Every source lists
// them in its own order -- the type tables and the field RTTI from the root
// down, the property RTTI from the object's class up -- and looking a name up
// in one of those lists answers with whichever comes first. This unit puts the
// members where the language puts them, on the class that declares them, so a
// lookup can start at the class the source code sees and go up.

interface

uses
  System.SysUtils,
  DelphiRtti, DebugInfoTypes, DebugInfoSet;

type
  /// <summary>Which record a member was found in.</summary>
  TMemberSource = (msRttiProperty, msRttiField, msDebugInfo);

  /// <summary>A member of a live object, with the class that declares it.</summary>
  TInstanceMember = record
    /// <summary>Which of Prop, Field and Member is filled.</summary>
    Source:    TMemberSource;
    /// <summary>Position of the declaring class in the ancestry, 0 = the object's own.</summary>
    Level:     Integer;
    /// <summary>How far from the class the source code sees it was found: the position of
    /// Level in SearchOrder.</summary>
    Distance:  Integer;
    /// <summary>The declaring class.</summary>
    DeclClass: string;
    Prop:      TRttiPropInfo;
    Field:     TRttiFieldInfo;
    Member:    TClassMember;
  end;

  /// <summary>How the debug information's members of a class are asked for.</summary>
  /// <param name="ClassName">The class.</param>
  /// <param name="Members">Its members; a format that records the ancestors lists theirs first.</param>
  /// <param name="InstanceSize">The class's instance size, to tell two classes of one name apart.</param>
  /// <returns>True when the class is described.</returns>
  TClassMembersQuery = reference to function(const ClassName: string; out Members: TArray<TClassMember>;
    InstanceSize: Integer): Boolean;

  /// <summary>The members of one object, kept on the class that declares each of them. Read
  /// lazily, one class at a time; valid while the debuggee stays stopped.</summary>
  TInstanceMembers = class
  strict private
    type
      TLevelMembers = record
        HasRtti:  Boolean;
        Props:    TArray<TRttiPropInfo>;
        Fields:   TArray<TRttiFieldInfo>;
        Declared: TArray<TClassMember>;
      end;
  strict private
    FRtti:       TDelphiRtti;
    FDebugInfo:  TDebugInfoSet;
    FQuery:      TClassMembersQuery;
    FObjAddr:    UInt64;
    FImageBase:  UInt64;
    FLevels:     TArray<TRttiClassLevel>;
    FMembers:    TArray<TLevelMembers>;
    FDeclaredUpTo: Integer;                // levels whose Declared is filled
    // The debug-info list being consumed, root class first, and how much of it
    // is left: everything from FSourceLeft on has been handed to a level.
    FSource:     TArray<TClassMember>;
    FSourceLeft: Integer;
    procedure ReadRtti(Level: Integer);
    procedure ReadDeclared(Level: Integer);
    function  TakeRunOf(const ClassKey: string): TArray<TClassMember>;
    function  TryReadGeneric(Level: Integer; out Members: TArray<TClassMember>): Boolean;
    function  DescribesAnotherClass(Level: Integer; const Members: TArray<TClassMember>): Boolean;
    procedure DropImpossibleFields(Level: Integer; var Members: TArray<TClassMember>);
    function  FieldsOnlyInRtti(Level: Integer): TArray<TClassMember>;
    function  LevelOf(const StaticClass: string): Integer;
    function  TryFindAt(Level: Integer; const Name: string; out Found: TInstanceMember;
      out IsBareRedeclaration: Boolean): Boolean;
    function  HasNoAccessor(Level: Integer; const Prop: TClassMember): Boolean;
  public
    /// <summary>Reads the object's ancestry.</summary>
    /// <param name="Rtti">The debuggee's RTTI.</param>
    /// <param name="DebugInfo">The symbol providers; may be nil.</param>
    /// <param name="Query">How a class's members are asked for; nil asks DebugInfo.</param>
    /// <param name="ObjAddr">The object.</param>
    /// <param name="ImageBase">The base the providers' RVAs are relative to.</param>
    constructor Create(Rtti: TDelphiRtti; DebugInfo: TDebugInfoSet; const Query: TClassMembersQuery;
      ObjAddr, ImageBase: UInt64);

    /// <summary>The order in which the object's classes are asked for a name: from the class
    /// the source code sees up to the root, then the classes the object has below it, its own
    /// first. The second part goes beyond the language: a variable declared as an ancestor
    /// still shows what its object really has.</summary>
    /// <param name="StaticClass">The class the source code sees; empty or unknown stands for the
    /// object's own.</param>
    /// <returns>Indexes into Levels.</returns>
    function SearchOrder(const StaticClass: string): TArray<Integer>;
    /// <summary>Finds the member a name denotes on this object, seen as one of its classes: the
    /// declaration nearest to that class going up, and only when no class up there has one, the
    /// declaration of a class the object has below it.</summary>
    /// <param name="Name">The member's name.</param>
    /// <param name="StaticClass">The class the source code sees; empty or unknown stands for the
    /// object's own.</param>
    /// <param name="Found">The member.</param>
    /// <returns>True when some class of the object declares it.</returns>
    function TryFind(const Name, StaticClass: string; out Found: TInstanceMember): Boolean;
    /// <summary>Finds the default array property, by the same order.</summary>
    /// <param name="StaticClass">The class the source code sees.</param>
    /// <param name="Found">The property.</param>
    /// <returns>True when some class of the object declares one.</returns>
    function TryFindDefault(const StaticClass: string; out Found: TInstanceMember): Boolean;
    /// <summary>The field or method an accessor of a property names, searched from the class
    /// that declares the property up.</summary>
    /// <param name="FromLevel">The property's level.</param>
    /// <param name="Accepts">What identifies it.</param>
    /// <param name="Found">The member.</param>
    /// <returns>True when found.</returns>
    function TryFindDeclared(FromLevel: Integer; const Accepts: TFunc<TClassMember, Boolean>;
      out Found: TInstanceMember): Boolean;
    /// <summary>Every member the debug information gives and the fields only RTTI knows, root
    /// class first, each with its declaring class filled in.</summary>
    /// <returns>The members.</returns>
    function AllDeclared: TArray<TClassMember>;
    /// <summary>The object's ancestry, its own class first.</summary>
    property Levels: TArray<TRttiClassLevel> read FLevels;
  end;

implementation

const
  // Enough to reach a method a generic class overrides or introduces; the slots
  // are only looked at to recognise the instantiation.
  MAX_VMT_METHODS = 64;

constructor TInstanceMembers.Create(Rtti: TDelphiRtti; DebugInfo: TDebugInfoSet; const Query: TClassMembersQuery;
  ObjAddr, ImageBase: UInt64);
begin
  inherited Create;
  FRtti      := Rtti;
  FDebugInfo := DebugInfo;
  FQuery     := Query;
  FObjAddr   := ObjAddr;
  FImageBase := ImageBase;
  if not Assigned(FQuery) and (DebugInfo <> nil) then
    FQuery :=
      function(const ClassName: string; out Members: TArray<TClassMember>; InstanceSize: Integer): Boolean
      begin
        Result := DebugInfo.GetClassMembers(ClassName, Members, InstanceSize);
      end;
  if Rtti <> nil then
    FLevels := Rtti.GetClassLevels(ObjAddr);
  SetLength(FMembers, Length(FLevels));
end;

procedure TInstanceMembers.ReadRtti(Level: Integer);
begin
  if FMembers[Level].HasRtti then
    Exit;
  FMembers[Level].HasRtti := True;
  FMembers[Level].Props   := FRtti.GetLevelProperties(FLevels[Level]);
  FMembers[Level].Fields  := FRtti.GetLevelFields(FLevels[Level], FObjAddr);
end;

function TInstanceMembers.TakeRunOf(const ClassKey: string): TArray<TClassMember>;
// The members at the end of what is left of the list, as long as they belong to
// this class. A member with no declaring class comes from a format that lists a
// class without its ancestors, so it belongs to the class asked for.
begin
  var First := FSourceLeft;
  var LastSeen := '';
  while First > 0 do begin
    var DeclClass := FSource[First - 1].DeclClass;
    if (DeclClass <> '') and (DeclClass <> LastSeen) and (ClassNameKey(DeclClass) <> ClassKey) then
      Break;
    LastSeen := DeclClass;
    Dec(First);
  end;
  Result := Copy(FSource, First, FSourceLeft - First);
  FSourceLeft := First;
end;

function TInstanceMembers.TryReadGeneric(Level: Integer; out Members: TArray<TClassMember>): Boolean;
begin
  Members := nil;
  if (FDebugInfo = nil) or not IsGenericClassName(FLevels[Level].Name) then
    Exit(False);
  var MethodRvas: TArray<UInt64> := nil;
  // A package may lie below the main image: its RVAs wrap, in the providers too.
  {$IFOPT Q+}{$DEFINE INSTMEM_RESTORE_Q}{$Q-}{$ENDIF}
  for var MethodVA in FRtti.GetVmtMethods(FLevels[Level], MAX_VMT_METHODS) do
    MethodRvas := MethodRvas + [MethodVA - FImageBase];
  {$IFDEF INSTMEM_RESTORE_Q}{$Q+}{$UNDEF INSTMEM_RESTORE_Q}{$ENDIF}
  Result := FDebugInfo.GetGenericClassMembers(FLevels[Level].Name, MethodRvas, FLevels[Level].InstanceSize, Members);
end;

function TInstanceMembers.DescribesAnotherClass(Level: Integer; const Members: TArray<TClassMember>): Boolean;
// Two classes may share both name and size, and the type tables do not say
// which unit theirs is from. The object's own RTTI settles it: a record that
// has fields, and none of those the RTTI lists, is the other class's.
begin
  ReadRtti(Level);
  if FMembers[Level].Fields = nil then
    Exit(False);
  var HasFields := False;
  for var M in Members do begin
    if M.Kind <> cmkField then
      Continue;
    HasFields := True;
    for var F in FMembers[Level].Fields do
      if SameText(F.Name, M.Name) then
        Exit(False);
  end;
  Result := HasFields;
end;

procedure TInstanceMembers.DropImpossibleFields(Level: Integer; var Members: TArray<TClassMember>);
// The .rsm ties a member to its class by a 16-bit number, and another type's
// may be the same: TInitContext of System came out among the fields of
// TComponent. A field that would lie on the VMT pointer or on a field RTTI
// knows under another name is not this class's.

  function StorageSize(const F: TRttiFieldInfo): Integer;
  begin
    if F.TypeKind = TK_METHOD then
      Exit(2 * FRtti.PointerSize);
    if F.TypeKind in [TK_CLASS, TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY, TK_INTERFACE] then
      Exit(FRtti.PointerSize);
    Result := 1;
  end;

  function IsPossible(const M: TClassMember): Boolean;
  begin
    if M.Kind <> cmkField then
      Exit(True);
    if M.FieldOffset < FRtti.PointerSize then
      Exit(False);
    for var F in FMembers[Level].Fields do
      if (M.FieldOffset >= Integer(F.FieldOffset)) and (M.FieldOffset < Integer(F.FieldOffset) + StorageSize(F)) and
         not SameText(M.Name, F.Name) then
        Exit(False);
    Result := True;
  end;

begin
  ReadRtti(Level);
  if FMembers[Level].Fields = nil then
    Exit;
  var Kept: TArray<TClassMember> := nil;
  for var M in Members do
    if IsPossible(M) then
      Kept := Kept + [M];
  Members := Kept;
end;

function TInstanceMembers.FieldsOnlyInRtti(Level: Integer): TArray<TClassMember>;

  function IsDeclared(const Name: string): Boolean;
  begin
    for var M in FMembers[Level].Declared do
      if (M.Kind = cmkField) and SameText(M.Name, Name) then
        Exit(True);
    Result := False;
  end;

  // The members of two such classes are in the list of one, see ReadDeclared.
  function SharesItsNameWithANeighbour: Boolean;
  begin
    Result := ((Level > 0) and SameText(FLevels[Level].Name, FLevels[Level - 1].Name)) or
      ((Level < High(FLevels)) and SameText(FLevels[Level].Name, FLevels[Level + 1].Name));
  end;

begin
  Result := nil;
  if SharesItsNameWithANeighbour then
    Exit;
  ReadRtti(Level);
  for var F in FMembers[Level].Fields do begin
    if IsDeclared(F.Name) then
      Continue;
    var M := Default(TClassMember);
    M.Kind         := cmkField;
    M.Name         := F.Name;
    M.TypeName     := F.TypeName;
    M.TypeKind     := F.TypeKind;
    M.FieldOffset  := F.FieldOffset;
    M.DeclClass    := FLevels[Level].Name;
    M.TypeInfoAddr := F.TypeInfoAddr;
    Result := Result + [M];
  end;
end;

procedure TInstanceMembers.ReadDeclared(Level: Integer);

  procedure ReadNext(Next: Integer);
  begin
    // A class derived from one of the same name (the `TButton = class(StdCtrls.
    // TButton)` idiom): the lists do not say where one ends, so the run went to
    // the first of the two. Its members are in declaration order, which keeps
    // the derived one last.
    if (Next > 0) and SameText(FLevels[Next].Name, FLevels[Next - 1].Name) then
      Exit;
    var ClassKey := ClassNameKey(FLevels[Next].Name);
    var Own := TakeRunOf(ClassKey);
    var Generic: TArray<TClassMember>;
    if TryReadGeneric(Next, Generic) then
      Own := Generic
    else if (Own = nil) and Assigned(FQuery) then begin
      var Fetched: TArray<TClassMember>;
      if FQuery(FLevels[Next].Name, Fetched, FLevels[Next].InstanceSize) then begin
        FSource     := Fetched;
        FSourceLeft := Length(Fetched);
        Own := TakeRunOf(ClassKey);
      end;
    end;
    if DescribesAnotherClass(Next, Own) then begin
      Own         := nil;
      FSource     := nil;   // and so are the ancestors it lists
      FSourceLeft := 0;
    end;
    for var I := 0 to High(Own) do
      if (Own[I].DeclClass = '') or IsGenericClassName(Own[I].DeclClass) then
        Own[I].DeclClass := FLevels[Next].Name;
    DropImpossibleFields(Next, Own);
    FMembers[Next].Declared := Own;
  end;

begin
  while FDeclaredUpTo <= Level do begin
    ReadNext(FDeclaredUpTo);
    Inc(FDeclaredUpTo);
  end;
end;

function TInstanceMembers.LevelOf(const StaticClass: string): Integer;
begin
  if StaticClass = '' then
    Exit(0);
  for var I := 0 to High(FLevels) do
    if SameText(FLevels[I].Name, StaticClass) then
      Exit(I);
  var Key := ClassNameKey(StaticClass);
  for var I := 0 to High(FLevels) do
    if ClassNameKey(FLevels[I].Name) = Key then
      Exit(I);
  Result := 0;
end;

function TInstanceMembers.SearchOrder(const StaticClass: string): TArray<Integer>;
begin
  Result := nil;
  var Start := LevelOf(StaticClass);
  for var Level := Start to High(FLevels) do
    Result := Result + [Level];
  for var Level := 0 to Start - 1 do
    Result := Result + [Level];
end;

function TInstanceMembers.HasNoAccessor(Level: Integer; const Prop: TClassMember): Boolean;
begin
  if (Prop.GetterName <> '') or (Prop.GetterHash <> 0) or (Prop.FieldOffset <> 0) or Prop.ReadsField then
    Exit(False);
  for var M in FMembers[Level].Declared do
    if (M.Kind = cmkField) and SameText(M.Name, 'F' + Prop.Name) then
      Exit(False);
  Result := True;
end;

function TInstanceMembers.TryFindAt(Level: Integer; const Name: string; out Found: TInstanceMember;
  out IsBareRedeclaration: Boolean): Boolean;
begin
  Found := Default(TInstanceMember);
  Found.Level     := Level;
  Found.DeclClass := FLevels[Level].Name;
  IsBareRedeclaration := False;
  ReadRtti(Level);
  for var P in FMembers[Level].Props do
    if SameText(P.Name, Name) then begin
      Found.Source := msRttiProperty;
      Found.Prop   := P;
      Exit(True);
    end;
  var HasUntypedField := False;
  for var F in FMembers[Level].Fields do
    if SameText(F.Name, Name) then begin
      Found.Source := msRttiField;
      Found.Field  := F;
      // RTTI has only a made-up name for the type of a static array.
      if (F.TypeName <> '') and (F.TypeKind <> TK_ARRAY) then
        Exit(True);
      HasUntypedField := True;   // the type tables may know what RTTI does not
      Break;
    end;
  ReadDeclared(Level);
  // The last of two is the derived one, see ReadDeclared.
  var Declared := FMembers[Level].Declared;
  for var I := High(Declared) downto 0 do
    if SameText(Declared[I].Name, Name) and (Declared[I].Kind <> cmkMethod) then begin
      if HasUntypedField and (Declared[I].TypeName = '') then
        Break;
      Found.Source := msDebugInfo;
      Found.Member := Declared[I];
      IsBareRedeclaration := (Declared[I].Kind = cmkProperty) and HasNoAccessor(Level, Declared[I]);
      Exit(True);
    end;
  Result := HasUntypedField;
end;

function TInstanceMembers.TryFind(const Name, StaticClass: string; out Found: TInstanceMember): Boolean;
begin
  // `property Caption;` in a descendant only changes the visibility, and its
  // record names no accessor: the declaration it repeats is further up. It is
  // kept for the case where nothing else turns up.
  var Bare: TInstanceMember;
  var HasBare := False;
  var Order := SearchOrder(StaticClass);
  for var Distance := 0 to High(Order) do begin
    var IsBareRedeclaration: Boolean;
    if not TryFindAt(Order[Distance], Name, Found, IsBareRedeclaration) then
      Continue;
    Found.Distance := Distance;
    if not IsBareRedeclaration then
      Exit(True);
    if not HasBare then
      Bare := Found;
    HasBare := True;
  end;
  if HasBare then
    Found := Bare;
  Result := HasBare;
end;

function TInstanceMembers.TryFindDefault(const StaticClass: string; out Found: TInstanceMember): Boolean;
begin
  var Order := SearchOrder(StaticClass);
  for var Distance := 0 to High(Order) do begin
    var Level := Order[Distance];
    ReadDeclared(Level);
    for var M in FMembers[Level].Declared do
      if (M.Kind = cmkProperty) and M.IsDefaultProperty and (M.Name <> '') then begin
        Found := Default(TInstanceMember);
        Found.Source    := msDebugInfo;
        Found.Distance  := Distance;
        Found.Level     := Level;
        Found.DeclClass := FLevels[Level].Name;
        Found.Member    := M;
        Exit(True);
      end;
  end;
  Result := False;
end;

function TInstanceMembers.TryFindDeclared(FromLevel: Integer; const Accepts: TFunc<TClassMember, Boolean>;
  out Found: TInstanceMember): Boolean;
begin
  for var Level := FromLevel to High(FLevels) do begin
    ReadDeclared(Level);
    var Declared := FMembers[Level].Declared;
    for var I := High(Declared) downto 0 do begin
      if not Accepts(Declared[I]) then
        Continue;
      Found := Default(TInstanceMember);
      Found.Source    := msDebugInfo;
      Found.Level     := Level;
      Found.DeclClass := FLevels[Level].Name;
      Found.Member    := Declared[I];
      Exit(True);
    end;
  end;
  Result := False;
end;

function TInstanceMembers.AllDeclared: TArray<TClassMember>;
begin
  Result := nil;
  if FLevels = nil then
    Exit;
  ReadDeclared(High(FLevels));
  for var Level := High(FLevels) downto 0 do
    Result := Result + FMembers[Level].Declared + FieldsOnlyInRtti(Level);
end;

end.
