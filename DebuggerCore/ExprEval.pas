unit ExprEval;
// Recursive-descent expression evaluator for the Delphi debugger frontends
// (DAP watch / hover / Debug Console, MCP evaluate, breakpoint conditions and
// logpoints). The language it accepts is Pascal, with Pascal's own operator
// precedence: the per-level grammar is documented on the ParseXxx declarations
// in the private section below.

interface

uses
  System.SysUtils, System.Math,
  DebugInfoTypes, DebugInfoSet, DebugTarget, DelphiRtti, InstanceMembers, DapProtocol;

const
  // Parser nesting a single expression may reach. Far past anything a person
  // writes -- `Obj.List[I].Owner.Items[J].Name` is depth 2 -- and far short of
  // what would exhaust the stack. It exists because the expression text is user
  // input, and `(((((((...` is all it takes to recurse without one.
  MAX_EXPR_NESTING = 64;
  // Calls into the debuggee one expression may make. A getter chain such as
  // `A.B.C.D` is a handful; anything approaching this is a runaway, and each
  // call runs real code in the process being debugged.
  MAX_EXPR_CALLS = 32;

type
  TExprValue = record
    TypeHint:     string;   // Delphi type name, or error message when IsValid=False
    ValueKind:    Byte;     // The kind of the VALUE this expression yields
                            // (TK_DYNARRAY, ...; 0 = unknown), resolved by the
                            // provider that owns the type table. The NAME cannot
                            // answer this: TD32 spells a dynamic array and a
                            // pointer to its element identically. A local
                            // supplies it from its own type, a var-out return
                            // from what its hidden Result points at.
    ParamStatus: TSymbolParamStatus;
                            // Parameter, body local, or unstated. An open array
                            // and a dynamic array have identical type records,
                            // and an open array only ever occurs as a parameter,
                            // so this is what separates "has a length header"
                            // from "its bound is passed separately and is not in
                            // the debug info at all".
    IsSymbolRef:  Boolean;  // The value IS a declared symbol (a local or a
                            // parameter), as opposed to one derived by indexing,
                            // field access or a call. Only a symbol can be an
                            // open array, so ParamStatus only means anything
                            // here -- for a derived value the open-array
                            // question does not arise at all.
    TypeInfoAddr: UInt64;   // PTypeInfo in debuggee; 0 when unknown
    Address:      UInt64;   // lvalue address in debuggee; 0 for rvalues
    RawValue:     UInt64;   // up to 8 bytes of value data
    Size:         Integer;  // logical byte size (1, 2, 4, 8)
    IsValid:      Boolean;
    IsSet:        Boolean;  // True for a Pascal set value (RawValue is a bitmask);
                            // drives set-aware +, -, * in ApplyArith.
    IsTypeRef:    Boolean;  // True when this is a bare TYPE reference (a class /
                            // type name used as a value), not an instance. Drives
                            // class-reference member access: `TFoo.ClassMethod`.
    IsObjectItself: Boolean;// `Foo^` on a class reference: the object, still held in
                            // RawValue, and not the variable that refers to it.
                            // Address stays 0, so nothing is written over it.
    UntypedBytes: string;   // For a value with no known type, a note on its bytes.
    IsPointerSum: Boolean;  // Arithmetic on a pointer: shown as a number, and a
                            // pointer still for the next operator.
    NoValue:      string;   // Set for a call that was made and has no value to
                            // show, saying why. Size is 0 when there is nothing
                            // to cast either.
    Origin:       string;   // The symbol or member the value was read from, for
                            // saying which one has no known type.
    IsIntLiteral: Boolean;  // True for an integer literal written in the
                            // expression. Such a literal is typed Int64 for
                            // storage, but that says nothing about the parameter
                            // it is being passed to -- and on a 32-bit target an
                            // Int64 argument occupies 8 stack bytes and no
                            // register slot, while an ordinal takes a register.
                            // Without the callee's declared parameter types, the
                            // literal's own magnitude is the only signal there is.
  end;

  // See TExprEvaluator.OperandClassOf.
  TOperandClass = (ocUnknown, ocInteger, ocFloat, ocBoolean, ocChar, ocString, ocPointer, ocSet, ocOther);

  TExprEvaluator = class
  private
    FDebugger:  IDebugTarget;
    FRtti:      TDelphiRtti;     // optional -- when nil, runtime VMT introspection disabled
    FDebugInfo: TDebugInfoSet;   // optional -- when present, RSM-driven member resolution
    // False forbids RUNNING anything in the debuggee: no method calls, no
    // property getters, no speculative parameterless invocation. Set for a
    // HOVER, where the user only rested the mouse and never asked for an
    // effect. Reads of memory are unaffected -- a field, a local, a global and
    // a field-backed property all still resolve.
    FAllowCalls: Boolean;
    // Optional veto over a specific method call, by the method's SYMBOL name.
    // Set by the session so a getter the user DENIED in the safelist is refused
    // even in a watch or Debug Console -- the one deliberate exception to
    // "you typed it, so you consented". Returns True to forbid; nil = allow all
    // (the historical behaviour). ExprEval knows nothing of archives; the
    // session that owns the policy answers this.
    FCallVetoed: TFunc<string, Boolean>;
    FExpr:      string;
    FPos:       Integer;
    // Guards the interface-to-object fallback in ApplyDot against re-entering
    // itself: the retry runs against a real class, and if that also misses the
    // answer is "no such member", not another recovery attempt.
    FRecoveringInterfaceSelf: Boolean;
    // Parser nesting depth and the number of debuggee calls this ONE expression
    // has made. An expression is user input like any other and both were
    // unbounded: `((((((...` recursed until the stack gave out, and a chain of
    // getter calls could run the debuggee arbitrarily many times. Everything
    // else in this codebase is bounded; these are now too.
    FDepth:     Integer;
    FCallCount: Integer;
    FMembers:     TInstanceMembers;
    FMembersAddr: UInt64;   // the object FMembers describes
    // The last ApplyDot found the member it was asked for, even if its value
    // could not be had: the name is taken, and nothing else may answer for it.
    FMemberMatched: Boolean;

    // Tokenizer
    procedure SkipWS;
    function  CurChar: Char;
    function  MatchChar(C: Char): Boolean;
    function  ScanIdent: string;
    function  ScanIntLiteral(out V: Int64): Boolean;

    // Recursive descent, with DELPHI's precedence (low -> high):
    //   ParseCmp := ParseAdd  ( cmpOp ParseAdd )?
    //   ParseAdd := ParseMul  ( ('+' | '-' | 'or' | 'xor')  ParseMul  )*
    //   ParseMul := ParseUnary( ('*' | '/' | 'div' | 'mod' | 'and' | 'shl' |
    //                            'shr')                     ParseUnary )*
    //   ParseUnary  := '@' ParsePrimary
    //                | '[' ParseExpr ']'
    //                | '-' ParseUnary
    //                | 'not' ParseUnary
    //                | ParsePrimary Suffix*
    //   ParsePrimary := IntLit | FloatLit | StrLit | True | False | nil
    //                 | '(' ParseExpr ')' | Ident
    //
    // `and` sits with the multiplicative operators and `or` / `xor` with the
    // additive ones, both binding TIGHTER than any comparison -- which is
    // exactly why Delphi makes you write `(a > 1) and (b < 2)`. The evaluator
    // used to bind them the other way round (C-like), so `Flags and MASK = 0`,
    // pasted out of the user's own source, silently meant
    // `Flags and (MASK = 0)`.
    function  ParseExpr: TExprValue;
    function  ParseCmp:  TExprValue;
    function  ParseAdd:  TExprValue;
    function  ParseMul:  TExprValue;
    function  ParseUnary: TExprValue;
    // The body of ParseUnary. Split out only so ParseUnary itself can be the
    // depth guard for the `-` / `not` self-recursion.
    function  ParseUnaryInner: TExprValue;
    function  IsLocalOrMember(const Name: string): Boolean;
    // The object of the method the frame is in, when it has a member of that
    // name and no local hides it. With MethodsOnly, a member that can be called.
    function  TrySelfWithMember(const Name: string; MethodsOnly: Boolean; out SelfValue: TExprValue): Boolean;
    // Whether the object's class, or an ancestor, has a method of that name.
    function  HasMethod(const Instance: TExprValue; const Name: string): Boolean;
    // What follows the `(` or the `[` of a call, up to and with Closing.
    function  TryParseArguments(Closing: Char; out Args: TArray<TExprValue>; out Failure: TExprValue): Boolean;
    function  IsDataGlobal(const Name: string): Boolean;
    function  TryUnitQualified(const First: string; out Value: TExprValue): Boolean;
    function  ParsePrimary: TExprValue;
    function  MatchKeyword(const KW: string): Boolean;
    // What Delphi takes an operand for when it decides whether an operator
    // applies to it.
    function  OperandClassOf(const V: TExprValue): TOperandClass;
    function  OperatorApplies(const L, R: TExprValue; const Op: string): Boolean;
    function  RefusedOperands(const L, R: TExprValue; const Op: string): TExprValue;
    function  ShownType(const V: TExprValue): string;
    function  ApplyArith(const L, R: TExprValue; const Op: string): TExprValue;
    function  ApplyBoolean(const L, R: TExprValue; const Op: string): TExprValue;
    function  ApplyCompare(const L, R: TExprValue; const Op: string): TExprValue;
    // True when the value IS a Delphi string (any family, including a
    // ShortString), as opposed to a character. Only a string forces the text
    // path: two characters compare perfectly well as ordinals.
    function  IsStringValue(const V: TExprValue): Boolean;
    // Reads the CHARACTERS behind a text-valued operand -- the three long-string
    // families differ in where and how their length is stored, and a character
    // has no length at all. Reason names why on a miss.
    function  TryReadTextOperand(const V: TExprValue; out S: string;
                out Reason: string): Boolean;
    // Relational operator between two text operands, comparing characters.
    function  CompareAsText(const L, R: TExprValue; const Op: string): TExprValue;
    function  ConcatStrings(const L, R: TExprValue): TExprValue;
    function  MaskByType(V: UInt64; const T: string): Int64;
    function  IsFloatHint(const H: string): Boolean;
    function  AsDouble(const V: TExprValue): Double;
    function  AsInt64(const V: TExprValue): Int64;
    function  MakeBool(B: Boolean): TExprValue;
    function  MakeInt64(V: Int64): TExprValue;
    function  MakeDouble(V: Double): TExprValue;
    function  MakePointer(V: UInt64): TExprValue;
    function  TryResolveEnumLiteral(const Name: string;
                out Ordinal: Integer; out EnumTypeName: string): Boolean;
    function  LooksLikeSetLiteral: Boolean;
    function  ParseSetLiteral: TExprValue;
    function  IsMember(Element: UInt64; const SetValue: TExprValue): TExprValue;
    function  IsKnownTypeName(const Name: string): Boolean;
    function  ApplyCast(const TypeName: string; const V: TExprValue): TExprValue;
    function  IsBuiltinIntrinsic(const Name: string): Boolean;
    function  ApplyIntrinsic(const Name: string;
                const Args: TArray<TExprValue>): TExprValue;
    // A Delphi intrinsic this evaluator does NOT implement. Compiler magic has
    // no callable symbol in the binary, so without this the name falls through
    // to symbol resolution and comes back as "not found" -- which reads as
    // "your variable is wrong" rather than "this is not available here".
    function  TryUnsupportedIntrinsicAdvice(const Name: string;
                out Advice: string): Boolean;
    function  ParseStringLiteral(out S: string): Boolean;
    function  ApplySuffixes(const Base: TExprValue): TExprValue;
    function  ApplyIndex(const Base: TExprValue; Idx: Int64): TExprValue;
    // Distinguishes a real dynamic array from a bare pointer-to-element by
    // looking for a live dyn-array header below the data pointer, which is the
    // only reliable signal: TD32 renders both as `^Element`.
    // True when the DECLARED type is a dynamic array. Answered from the type
    // graph: a NAME cannot tell `TArray<Integer>` from `^Integer`, and the
    // bytes in memory are not evidence about what a value IS.
    function  IsDeclaredDynArray(const V: TExprValue): Boolean;
    // True when a dyn-array header may be read at this value's data pointer,
    // i.e. when it cannot be an open-array parameter. Weaker than
    // IsDeclaredDynArray, which also demands a positive identification.
    function  MayReadDynArrayHeader(const V: TExprValue): Boolean;
    // Stride of one array element. A record / set / static array element is
    // stored by value and is as wide as itself; everything else PrimTypeSize
    // does not recognise really is a pointer-sized handle.
    function  ElementStride(const ElemType: string): Integer;
    function  IsPointerSizedFallback(const TypeName: string): Boolean;
    // Record / set / static array: stored by value, so it is addressed rather
    // than lifted into an 8-byte RawValue.
    function  IsByValueAggregate(const TypeName: string): Boolean;
    // True when the bytes at V.Address ARE the value: a record or an old-style
    // object. A value of a class is a reference to one, held in RawValue. Where a
    // member is looked for depends on this and on nothing else.
    function  IsStoredInPlace(const V: TExprValue): Boolean;
    // True when V is a reference to an object, live or not.
    function  IsObjectReference(const V: TExprValue): Boolean;
    // What a pointer to a record, to an old-style object or to a class variable
    // points at. False for any other value; when true, Target may still be an
    // invalid value that carries the reason.
    function  TryFollowPointer(const V: TExprValue; out Target: TExprValue): Boolean;
    // `Foo^` on a class reference, which Delphi does not compile.
    function  ObjectItself(const V: TExprValue): TExprValue;
    // The value whose members `V.` names: `P.Field` is `P^.Field`.
    function  ReceiverOf(const V: TExprValue): TExprValue;
    // A method of a value stored in place, its address in the VMT already looked
    // up. False with the refusal when it cannot be called for certain.
    function  TryBindInPlaceMethod(const Base: TExprValue; const DeclType, MethodName: string; ArgCount: Integer;
                NonVirtual: Boolean; out FullName: string; out FuncVA: UInt64; out PassesSelf: Boolean;
                out Refusal: string): Boolean;
    // From the declared method to the one the object runs. False when the method is
    // abstract and nothing names its implementation: FuncVA would only raise.
    function  TryBindOverride(ObjAddr: UInt64; const DeclClass, MethodName: string; var FuncVA: UInt64): Boolean;
    // A number as the parameter it is passed to stores it: `2.0` for a Currency
    // is not the bits of a Double. Anything else comes back unchanged.
    function  AsParameter(const Arg: TExprValue; const DeclaredType: string): TExprValue;
    // The routine that reads a property the debug information binds by hash.
    function  GetterNameOf(const Prop: TClassMember; const Members: TArray<TClassMember>): string;
    function  TryFindInPlaceProperty(const Base: TExprValue; const Name: string; out Prop: TInstanceMember): Boolean;
    // V with the name of a pointer type replaced by what it points to, when the
    // value came with its RTTI: `PFoo` becomes `^TFoo`.
    function  WithPointeeSpelledOut(const V: TExprValue): TExprValue;
    function  WithoutUnitName(const TypeName: string): string;
    // Why a value has no method that could be called on it.
    function  NoReceiver(const V: TExprValue; const MethodName: string): TExprValue;
    // False for a class method declared `static`, and for every one of a record.
    function  TakesSelf(const TypeName, MethodName: string; ByDefault: Boolean; out ParamCount: Integer): Boolean;
    function  IsMethodWithSelf(FuncVA: UInt64): Boolean;
    // A pointer type a .rsm has by its name only (`PFoo`).
    function  IsPointerWithoutATarget(const V: TExprValue): Boolean;
    // An interface reference points at a field INSIDE the implementing object.
    // Recovers that object so members can be resolved against its class, which
    // is the only place they are described.
    function  TryObjectBehindInterface(IntfPtr: UInt64; out Obj: UInt64;
                out ClassName: string): Boolean;
    // Target-width pointer read that yields 0 rather than failing, for the
    // "try this address too" probes where an unreadable address is just a miss.
    function  ReadPointerOrZero(Addr: UInt64): UInt64;
    // The object Base denotes, for member lookup. False for anything that is not
    // a reference to a live instance -- a record included, even when its first
    // field happens to hold one.
    function  IsInstance(const Base: TExprValue): Boolean;
    // The members of a live object, class by class. Owned by the evaluator and
    // kept for the last object asked about: a chain asks several times.
    function  MembersOf(const Base: TExprValue): TInstanceMembers;
    function  IsClassOf(const ClassName: string; const Base: TExprValue): Boolean;
    // `Obj[X]` on a class instance: finds the class's `default` array property,
    // from the declared class up (TStringList's default is TStrings.Strings).
    // False when the receiver is not an instance or no class declares one.
    function  TryFindDefaultProperty(const Base: TExprValue; out Prop: TInstanceMember): Boolean;
    // True when `PropName` is a known INDEXED property of Base's class (or an
    // ancestor). Lets `obj.Prop[i]` skip the speculative zero-argument getter
    // call: if the member is indexed, `[i]` is its argument, full stop.
    function  IsKnownIndexedProperty(const Base: TExprValue; const PropName: string;
                out Prop: TInstanceMember): Boolean;
    // Calls the getter of an array property with its indices.
    function  ApplyIndexedProperty(const Base: TExprValue; const Prop: TInstanceMember;
                const Indices: TArray<TExprValue>): TExprValue;
    // The address of a getter whose class is a generic instantiation, where only
    // its link name says which one; 0 for every other getter.
    function  GetterAddressByLinkName(const Prop: TClassMember): UInt64;
    function  ApplyVarArrayIndex(const Base: TExprValue; const Indices: TArray<Int64>): TExprValue;
    // Static Pascal array `array[lo..hi, ...] of T` (possibly multi-dim).
    function  IsStaticArrayHint(const H: string): Boolean;
    function  ParseStaticArrayDims(const H: string;
                out Los, His: TArray<Integer>; out ElemType: string): Boolean;
    function  ApplyStaticArrayIndex(const Base: TExprValue;
                const Indices: TArray<Int64>): TExprValue;
    function  ApplyDot(const Base: TExprValue; const Field: string): TExprValue;
    function  ApplyMethodCall(const Base: TExprValue; const MethodName: string;
                const Args: TArray<TExprValue>;
                const ExplicitClass: string = '';
                const ReturnTypeHint: string = '';
                ClassRefSelf: UInt64 = 0;
                ForceClassMethod: Boolean = False;
                Speculative: Boolean = False;
                // Deterministic return-type kind/size, resolved by the debug-info
                // provider from the member's EXACT type id. When non-zero they are
                // authoritative over ReturnTypeHint (a name, first-wins-ambiguous):
                // ReturnKindHint drives the RAX/XMM0/var-out ABI choice and
                // ReturnSizeHint sizes the var-out slot for a record/set return.
                ReturnKindHint: Byte = 0;
                ReturnSizeHint: Integer = 0;
                // The routine itself, when the caller has already resolved it.
                KnownVA: UInt64 = 0;
                // `inherited M`: call the method named, not its override.
                NonVirtual: Boolean = False): TExprValue;
    // `TClassName.Member[(args)]` on a bare class reference (Base.IsTypeRef).
    // Invokes a class method / class function with Self = the class VMT.
    function  ApplyClassRefMember(const ClassName, Member: string;
                const Args: TArray<TExprValue>): TExprValue;

    // Memory helpers
    function  ReadU8 (Addr: UInt64; out V: Byte):    Boolean;
    function  ReadU16(Addr: UInt64; out V: Word):    Boolean;
    function  ReadU32(Addr: UInt64; out V: Cardinal): Boolean;
    function  ReadU64(Addr: UInt64; out V: UInt64):  Boolean;
    function  ReadDynArrayLength(DataPtr: UInt64; out Len: UInt64): Boolean;

    // Value construction
    function  InvalidValue(const Msg: string): TExprValue;
    function  IsUntyped(const V: TExprValue): Boolean;
    function  UntypedValue(const V: TExprValue): TExprValue;
    function  LocalToExpr(const L: TLocalValue): TExprValue;
    function  ResolveIdent(const Name: string): TExprValue;
    // `$exception` -- the exception in scope right now, as an ordinary
    // class-typed operand, so `$exception.Message` and
    // `$exception is EMyError` are expressions like any other.
    function  ResolveCurrentException: TExprValue;
    function  ResolveThreadLastError(WantStatus: Boolean): TExprValue;
    function  TryGetRegister(const Regs: TRegisterSnapshot; const Name: string;
                out Val: UInt64): Boolean;

    // Type helpers
    function  IsStringTypeHint(const H: string): Boolean;
    function  IsWideStringHint(const H: string): Boolean;
    function  PrimTypeSize(const TypeName: string): Integer;
    function  TryArrayElemInfo(const TypeHint: string;
                out ElemType: string; out ElemSize: Integer): Boolean;

    // Maps a Delphi type name (resolved through the RSM type tables) to
    // the runtime TypeKind used by the Win64 ABI return-class dispatch
    // (`InvokeGetter` / `ApplyMethodCall` need this to pick RAX vs XMM0
    // vs hidden var-out result slot). Names are matched case-insensitively
    // against the System unit's primitive set; anything else returns
    // TK_UNKNOWN and the caller picks a safe default.
    function  TypeNameToKind(const TypeName: string): Byte;
    // True when a value of this type is passed/returned in an XMM register
    // (Single/Double/Extended/TDateTime/float aliases; NOT Currency). Resolves
    // the kind so aliases are not missed. Used for both argument marshalling and
    // the return-class heuristic so the two cannot drift.
    function  IsFloatValueHint(const TypeHint: string): Boolean;
    // Classifies one synthetic-call argument for the target's calling
    // convention. Resolves through the same TypeNameToKind as IsFloatValueHint,
    // so the two cannot disagree about what counts as a float.
    function  SyntheticArgKindOf(const V: TExprValue): TSyntheticArgKind;
    // Reads a value into the 8-byte RawValue every formatter decodes from,
    // routing the float types that do not fit that slot through the shared
    // reader. FallbackSize comes from the CALLER because SizeForKind and
    // PrimTypeSize know record and set widths that LocalReadSize does not.
    function  ReadValueAt(Addr: UInt64; const TypeName: string;
                FallbackSize: Integer; out Raw: UInt64): Boolean;
    // Converts a float-class return from the TARGET's wire encoding into the
    // raw encoding the value formatters expect (see AsDouble). Called from
    // every site that lifts a float result so the two cannot drift.
    function  NormaliseFloatReturn(FloatBits: UInt64; const TypeName: string): UInt64;
    // True when this target returns Currency alongside the floats rather than
    // as a scaled Int64 in an integer register.
    function  CurrencyReturnsWithFloats: Boolean;

  public
    constructor Create(const Debugger: IDebugTarget; Rtti: TDelphiRtti = nil;
                       DebugInfo: TDebugInfoSet = nil;
                       AllowCalls: Boolean = True);
    destructor Destroy; override;
    function Evaluate(const Expr: string; out Val: TExprValue): Boolean;
    // Set after Create when a denied-method veto applies (a watch / Debug
    // Console evaluation, where calls are allowed but a safelist deny still
    // wins). Left nil for a hover, which forbids all calls anyway.
    property CallVetoed: TFunc<string, Boolean> read FCallVetoed write FCallVetoed;
  end;

implementation

uses
  System.Generics.Collections, System.StrUtils,
  DelphiValueReaders;   // WideFloatByteSize / ReadValueSlotRaw for the float
                        // types that do not fit the 8-byte value slot

const
  ABSTRACT_REFUSAL = '<%s: not called, it is abstract and its implementation has no symbol in the loaded debug information>';

// The RTL finalizer family of a value a call returned through its hidden result
// slot (IDebugTarget.RetainCallResult), or False when the engine does not
// release that kind: a dynamic array or a record with managed fields needs its
// TypeInfo to be finalized, and the call site does not have it.
function TryCallResultKind(TypeKind: Byte; out ResultKind: TCallResultKind): Boolean;
begin
  Result := True;
  case TypeKind of
    TK_USTRING:   ResultKind := crkUnicodeString;
    TK_LSTRING:   ResultKind := crkAnsiString;
    TK_WSTRING:   ResultKind := crkWideString;
    TK_INTERFACE: ResultKind := crkInterface;
    TK_VARIANT:   ResultKind := crkVariant;
  else
    ResultKind := crkUnicodeString;
    Result     := False;
  end;
end;

{ TExprEvaluator }

constructor TExprEvaluator.Create(const Debugger: IDebugTarget; Rtti: TDelphiRtti;
  DebugInfo: TDebugInfoSet; AllowCalls: Boolean);
begin
  inherited Create;
  FDebugger   := Debugger;
  FRtti       := Rtti;
  FDebugInfo  := DebugInfo;
  FAllowCalls := AllowCalls;
end;

{ Tokenizer }

destructor TExprEvaluator.Destroy;
begin
  FMembers.Free;
  inherited Destroy;
end;

procedure TExprEvaluator.SkipWS;
begin
  while (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], [' ', #9]) do
    Inc(FPos);
end;

function TExprEvaluator.CurChar: Char;
begin
  SkipWS;
  if FPos <= Length(FExpr) then
    Result := FExpr[FPos]
  else
    Result := #0;
end;

function TExprEvaluator.MatchChar(C: Char): Boolean;
begin
  Result := CurChar = C;
  if Result then Inc(FPos);
end;

// Scans a single identifier. Dots are NOT consumed -- they are picked up by
// `ApplySuffixes` as the `.` field-access operator. Stops before any other
// non-identifier character (whitespace, brackets, operators, dots).
function TExprEvaluator.ScanIdent: string;
var
  Start: Integer;
begin
  SkipWS;
  Start := FPos;
  while (FPos <= Length(FExpr)) and
        CharInSet(FExpr[FPos], ['A'..'Z', 'a'..'z', '0'..'9', '_']) do
    Inc(FPos);
  Result := Copy(FExpr, Start, FPos - Start);
end;

function TExprEvaluator.ScanIntLiteral(out V: Int64): Boolean;
var
  Start: Integer;
  S:     string;
  Code:  Integer;
begin
  SkipWS;
  Start := FPos;
  // $HEX
  if CurChar = '$' then begin
    Inc(FPos);
    while (FPos <= Length(FExpr)) and
          CharInSet(FExpr[FPos], ['0'..'9', 'A'..'F', 'a'..'f']) do
      Inc(FPos);
    S := Copy(FExpr, Start, FPos - Start);
  end
  // 0xHEX
  else if (CurChar = '0') and (FPos + 1 <= Length(FExpr)) and
          CharInSet(FExpr[FPos + 1], ['x', 'X']) then begin
    Inc(FPos, 2);
    while (FPos <= Length(FExpr)) and
          CharInSet(FExpr[FPos], ['0'..'9', 'A'..'F', 'a'..'f']) do
      Inc(FPos);
    S := '$' + Copy(FExpr, Start + 2, FPos - Start - 2);
  end
  // Decimal
  else if CharInSet(CurChar, ['0'..'9']) then begin
    while (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], ['0'..'9']) do
      Inc(FPos);
    S := Copy(FExpr, Start, FPos - Start);
  end else begin
    Result := False;
    Exit;
  end;
  Val(S, V, Code);
  Result := (Code = 0) and (FPos > Start);
end;

{ Memory helpers }

function TExprEvaluator.ReadU8(Addr: UInt64; out V: Byte): Boolean;
begin
  Result := FDebugger.ReadProcessMemoryAt(Addr, @V, 1);
end;

function TExprEvaluator.ReadU16(Addr: UInt64; out V: Word): Boolean;
begin
  Result := FDebugger.ReadProcessMemoryAt(Addr, @V, 2);
end;

function TExprEvaluator.ReadU32(Addr: UInt64; out V: Cardinal): Boolean;
begin
  Result := FDebugger.ReadProcessMemoryAt(Addr, @V, 4);
end;

function TExprEvaluator.ReadU64(Addr: UInt64; out V: UInt64): Boolean;
begin
  Result := FDebugger.ReadProcessMemoryAt(Addr, @V, 8);
end;

// Reads a dynamic array's element count from the header below its data
// pointer. Both the offset and the width are bitness-dependent, so this cannot
// go through ReadU64: on a 32-bit target the length is a 4-byte NativeInt at
// data-4, and reading 8 bytes at data-8 would splice the refcount into it.
function TExprEvaluator.ReadDynArrayLength(DataPtr: UInt64; out Len: UInt64): Boolean;
begin
  Len := 0;
  var Layout := FDebugger.TargetLayout;
  Result := FDebugger.ReadProcessMemoryAt(Layout.DynArrayLengthAddr(DataPtr),
              @Len, Layout.DynArrayLengthSize);
end;

// True when the DECLARED type of this value is a dynamic array, decided from
// the type graph rather than from the shape of memory.
//
// The distinction matters and the NAME cannot make it: TD32 has no dynamic-array
// encoding, so `TArray<Integer>` and a genuine `^Integer` are both spelled
// `^Integer`. The graph does separate them -- a dynamic array is a pointer to an
// array descriptor -- which is what PointeeKindById reports.
//
// An earlier version of this probed memory for a "plausible" header instead:
// length under some bound, refcount either -1 or a small positive. That answers
// a different question -- "do these bytes look like a header" -- and would call
// an open-array parameter a dynamic array whenever the unrelated words in front
// of it happened to fit. A debugger's answers should not depend on what the
// neighbouring memory looks like.
// True when reading a dynamic-array header at this value's data pointer is
// sound -- i.e. when the value cannot be an open-array parameter.
//
// The open-array hazard applies to SYMBOLS only: `array of T` as a parameter
// type compiles to the same type record as a dynamic array but has no header,
// its bound travelling as a hidden argument that no debug-info format records.
// A value produced by indexing, field access or a call is never an open array,
// so for those the question does not arise.
function TExprEvaluator.MayReadDynArrayHeader(const V: TExprValue): Boolean;
begin
  if not V.IsSymbolRef then
    Exit(True);
  Result := V.ParamStatus = spsLocal;
end;

function TExprEvaluator.IsDeclaredDynArray(const V: TExprValue): Boolean;
begin
  if V.ValueKind <> TK_DYNARRAY then
    Exit(False);
  // An OPEN ARRAY parameter compiles to the same type record as a dynamic array
  // -- `^Element` pointing at an array descriptor, in both TD32 and RSM -- but
  // it has no length header: Delphi passes its bound as a separate hidden
  // argument that neither format records. The one thing that separates them is
  // that an open array can only ever BE a parameter, so a value known to be a
  // body local and of this shape is a dynamic array and nothing else.
  //
  // For a SYMBOL, anything other than a known body local answers False,
  // INCLUDING the unknown state. Treating "no provider said" as "it is a local"
  // would be the guess this is here to avoid: it is how `Length(A)` on an open
  // array came to report 50013, read from the unrelated words that happened to
  // precede the data.
  Result := MayReadDynArrayHeader(V);
end;

{ Value construction }

function TExprEvaluator.InvalidValue(const Msg: string): TExprValue;
begin
  Result          := Default(TExprValue);
  Result.TypeHint := Msg;
  Result.IsValid  := False;
end;

function TExprEvaluator.ResolveCurrentException: TExprValue;
const
  TK_CLASS = 7;
begin
  if FDebugger = nil then
    Exit(InvalidValue('<no exception in scope: no debug session>'));

  // Two sources, the same two the Locals row uses: the stop itself when it is
  // an exception stop, otherwise the `except` block the PC is standing in.
  var ObjVA := FDebugger.CurrentExceptionObject;
  var Reason := '';
  if not FDebugger.StoppedOnUndeliveredException then begin
    var Kind: TExcHandlerBlockKind;
    if not FDebugger.TryGetHandlerException(Kind, ObjVA, Reason) then
      ObjVA := 0;
  end;
  if ObjVA = 0 then begin
    if Reason = '' then
      Reason := 'no Delphi exception object';
    Exit(InvalidValue('<no exception in scope: ' + Reason + '>'));
  end;

  var LV := Default(TLocalValue);
  LV.Name       := '$exception';
  LV.Address    := 0;         // a pseudo-variable: the object has an address, the NAME has no slot
  LV.RawValue   := ObjVA;
  LV.ValueValid := True;
  LV.Kind       := lkLocal;
  LV.TypeKind   := TK_CLASS;
  if FRtti <> nil then
    LV.TypeHint := FRtti.GetInstanceClassName(ObjVA);
  if LV.TypeHint = '' then
    LV.TypeHint := 'Exception';
  Result := LocalToExpr(LV);
end;

function TExprEvaluator.ResolveThreadLastError(WantStatus: Boolean): TExprValue;
// `$lasterror` / `$laststatus`: the stopped thread's TEB values, as a Cardinal.
//
// Exposed through the evaluator rather than as a panel because that is the
// cheapest place that reaches everything at once -- Watch, hover, breakpoint
// conditions and the MCP evaluate tool all go through here, with no UI to add.
begin
  var LastError, LastStatus: Cardinal;
  var Reason: string;
  if not FDebugger.TryGetThreadLastError(0, LastError, LastStatus, Reason) then begin
    if Reason = '' then
      Reason := 'unavailable';
    Exit(InvalidValue('<' + Reason + '>'));
  end;
  Result          := Default(TExprValue);
  Result.IsValid  := True;
  Result.Size     := 4;
  Result.TypeHint := 'Cardinal';
  if WantStatus then
    Result.RawValue := LastStatus
  else
    Result.RawValue := LastError;
end;

function TExprEvaluator.IsUntyped(const V: TExprValue): Boolean;
begin
  Result := V.IsValid and (V.TypeHint = '') and (V.ValueKind = 0);
end;

function TExprEvaluator.UntypedValue(const V: TExprValue): TExprValue;
// The bytes are there and what they mean is not known. Only a cast or `@` can
// use such a value; everything else would be computing with a guess.

  // The address of an object says what is there and not what the variable is: an
  // integer can hold one. The way to read it is offered, never taken.
  function ObjectFoundThere(const Name: string): string;
  begin
    if (V.UntypedBytes = '') or (FRtti = nil) or not FRtti.IsClassInstance(V.RawValue) then
      Exit('');
    var ClassFound := FRtti.GetInstanceClassName(V.RawValue);
    if ClassFound = '' then
      Exit('');
    Result := Format(', the address of a %s object: %0:s(%s) reads it as one', [ClassFound, Name]);
  end;

begin
  var Name := V.Origin;
  if Name = '' then
    Name := FExpr;
  if V.NoValue <> '' then
    Exit(InvalidValue(Format('<%s: %s>', [Name, V.NoValue])));
  var Reason := 'its type is not in the loaded debug information';
  if FDebugInfo <> nil then
    Reason := FDebugInfo.WhyTypeIsUnknown;
  Result := InvalidValue(Format('<%s: %s%s%s>', [Name, Reason, V.UntypedBytes, ObjectFoundThere(Name)]));
end;

function TExprEvaluator.LocalToExpr(const L: TLocalValue): TExprValue;
begin
  // A local the debugger knows it cannot read here: the reason is the error.
  if L.Unavailable <> '' then
    Exit(InvalidValue(Format('<%s: %s>', [L.TypeHint, L.Unavailable])));
  Result          := Default(TExprValue);
  Result.TypeHint    := L.TypeHint;
  Result.Origin      := L.Name;
  Result.UntypedBytes := UntypedBytesNote(L);
  Result.ValueKind     := L.TypeKind;
  Result.ParamStatus   := L.ParamStatus;
  Result.IsSymbolRef   := True;
  Result.Size        := 8;
  Result.Address     := L.Address;
  Result.RawValue    := L.RawValue;
  Result.IsValid     := L.ValueValid;
  // What `Self` is does not depend on the debug information: a method's own
  // object. In a class method it is a class reference, which this does not match.
  if IsUntyped(Result) and SameText(L.Name, 'Self') and (FRtti <> nil) and FRtti.IsClassInstance(Result.RawValue) then
    Result.TypeHint := FRtti.GetInstanceClassName(Result.RawValue);
end;

function TExprEvaluator.TryGetRegister(const Regs: TRegisterSnapshot;
  const Name: string; out Val: UInt64): Boolean;
begin
  Result := True;
  if      SameText(Name, 'rip') then Val := Regs.Rip
  else if SameText(Name, 'rsp') then Val := Regs.Rsp
  else if SameText(Name, 'rbp') then Val := Regs.Rbp
  else if SameText(Name, 'rax') then Val := Regs.Rax
  else if SameText(Name, 'rbx') then Val := Regs.Rbx
  else if SameText(Name, 'rcx') then Val := Regs.Rcx
  else if SameText(Name, 'rdx') then Val := Regs.Rdx
  else if SameText(Name, 'rsi') then Val := Regs.Rsi
  else if SameText(Name, 'rdi') then Val := Regs.Rdi
  else if SameText(Name, 'r8')  then Val := Regs.R8
  else if SameText(Name, 'r9')  then Val := Regs.R9
  else if SameText(Name, 'r10') then Val := Regs.R10
  else if SameText(Name, 'r11') then Val := Regs.R11
  else if SameText(Name, 'r12') then Val := Regs.R12
  else if SameText(Name, 'r13') then Val := Regs.R13
  else if SameText(Name, 'r14') then Val := Regs.R14
  else if SameText(Name, 'r15') then Val := Regs.R15
  else Result := False;
end;

function TExprEvaluator.ResolveIdent(const Name: string): TExprValue;
var
  LV:     TLocalValue;
  SelfLV: TLocalValue;
  Regs:   TRegisterSnapshot;
  RegVal: UInt64;
begin
  // Registers (case-insensitive)
  Regs := FDebugger.GetRegisters;
  if Regs.Valid and TryGetRegister(Regs, Name, RegVal) then begin
    Result          := Default(TExprValue);
    Result.TypeHint := 'UInt64';
    Result.RawValue := RegVal;
    Result.Size     := 8;
    Result.IsValid  := True;
    Exit;
  end;

  // Resolution order, per Delphi scoping rules:
  //   1) locals (incl. parent-frame short names)
  //   2) Self.<Name> when inside a method
  //   3) globals / public symbols
  // Without step (2), hovering on a form's component (e.g. `chkInvMagH24`
  // inside `TfrmTabStores.Create`) returns "not found" even though
  // the field exists; with it, bare field references inside a method
  // resolve through the implicit Self the same way the Delphi compiler does.
  if FDebugger.EvaluateLocalName(Name, LV) then
    Exit(LocalToExpr(LV));

  if not SameText(Name, 'Self') and FDebugger.EvaluateLocalName('Self', SelfLV) then begin
    FMemberMatched := False;
    Result := ApplyDot(LocalToExpr(SelfLV), Name);
    if Result.IsValid or FMemberMatched then
      Exit;
  end;

  // A bare free FUNCTION that declares parameters cannot be auto-called: Delphi
  // would require the arguments. Refuse it here, up front -- before the
  // speculative zero-arg call (which would read garbage argument registers) AND
  // before the global fallback (which would return the function's code address
  // read as raw prologue bytes). The declared arity comes from the LF_PROCEDURE
  // signature; a parameterless function (count 0) is unaffected, so `Now` still
  // calls. Unknown arity falls through unchanged.
  if FDebugInfo <> nil then begin
    var DeclaredParamCount: Integer;
    if FDebugInfo.TryGetFreeFunctionParamCount(Name, DeclaredParamCount) and
       (DeclaredParamCount > 0) then
      Exit(InvalidValue(Format('<%s requires %d argument(s)>',
        [Name, DeclaredParamCount])));
  end;

  // 3) Parameterless free-function call BEFORE the global lookup. In Delphi a
  // bare function name IS a call (`Now` = `Now()`), so it must be invoked, not
  // resolved to the function's code address (which EvaluateGlobalName's
  // code-resident fallback would otherwise return, read as raw bytes). A
  // non-function name fails here cheaply and falls through to the global.
  var EmptyArgs: TArray<TExprValue>;
  SetLength(EmptyArgs, 0);
  Result := ApplyMethodCall(Default(TExprValue), Name, EmptyArgs,
    '', '', 0, False, {Speculative=}True);
  if Result.IsValid then Exit;

  // 4) Data global / public symbol.
  if FDebugger.EvaluateGlobalName(Name, LV) then
    Exit(LocalToExpr(LV));

  // 5) Named constant (inlined `const X = 1` -- no storage; value from the RSM
  // `$25` records, scoped to the frame's uses).
  var ConstVal: Int64;
  var ConstType: string;
  if FDebugger.TryResolveConstValue(Name, ConstVal, ConstType) then begin
    Result := Default(TExprValue);
    Result.TypeHint := ConstType;
    Result.RawValue := UInt64(ConstVal);
    Result.Size     := PrimTypeSize(ConstType);
    if Result.Size = 0 then Result.Size := 4;
    Result.IsValid  := True;
    Exit;
  end;

  // A THREADVAR reaches here: it is in the debug info, but it has no address in
  // the image, so every address-based lookup above declines. Reporting it as
  // "not found" would send the user hunting for a typo in a name that is
  // plainly there in the source, so say what is actually true.
  if (FDebugInfo <> nil) and FDebugInfo.NameIsThreadLocal(Name) then
    Exit(InvalidValue(Format(
      '<%s: threadvar -- per-thread storage is not resolved yet>', [Name])));

  if (FDebugInfo <> nil) and FDebugInfo.AreSymbolsStillLoading then
    Exit(InvalidValue(Format('<%s: not found; the symbols are still loading>', [Name])));
  Result := InvalidValue(Format('<%s: not found>', [Name]));
end;

{ Type helpers }

function TExprEvaluator.IsStringTypeHint(const H: string): Boolean;
begin
  for var T in ['string', 'UnicodeString', 'WideString',
                'AnsiString', 'UTF8String', 'RawByteString'] do
    if SameText(H, T) then
      Exit(True);
  // `type string` aliases (TCaption, TFileName, ...) and any name the type
  // system reports as a string kind. Without this a getter/field typed as such
  // an alias is not deref'd as a string (shown as a raw pointer integer).
  if FDebugInfo <> nil then
    case FDebugInfo.LookupTypeKind(H) of
      TK_USTRING, TK_WSTRING, TK_LSTRING: Exit(True);
    end;
  Result := False;
end;

function TExprEvaluator.IsWideStringHint(const H: string): Boolean;
begin
  if SameText(H, 'string') or SameText(H, 'UnicodeString') or SameText(H, 'WideString') then
    Exit(True);
  // A string alias (TCaption, TFileName, TComponentName, ...) is 2-byte
  // UnicodeString, not narrow AnsiChar. Resolve the KIND so indexing reads a
  // WideChar: only TK_LSTRING (AnsiString family) is 1 byte. IsStringTypeHint,
  // which gates the caller, already follows these aliases.
  case TypeNameToKind(H) of
    TK_USTRING, TK_WSTRING: Result := True;
  else
    Result := False;
  end;
end;

// Stride of one ELEMENT of an array of TypeName. Differs from PrimTypeSize for
// exactly one family: a record, set or static array is stored BY VALUE, so its
// stride is its own width, while a string / class / interface / dynamic array
// element is a handle and really is pointer-sized.
//
// PrimTypeSize alone returned pointer size for every name it did not recognise,
// records included. Indexing a `TArray<TPackedRec>` (a 7-byte packed record)
// therefore walked in 8-byte steps on x64 and 4-byte steps on x86: element 0
// read correctly and every later element was skewed, silently, into the middle
// of its neighbour.
function TExprEvaluator.ReadPointerOrZero(Addr: UInt64): UInt64;
begin
  Result := 0;
  if Addr < 65536 then
    Exit;
  if not FDebugger.ReadProcessMemoryAt(Addr, @Result,
           FDebugger.TargetLayout.PointerSize) then
    Result := 0;
end;

// Recovers the OBJECT that an interface reference points into.
//
// Delphi implements an interface with a hidden field inside the object holding
// a pointer to that interface's method table, so an interface reference is the
// ADDRESS OF THAT FIELD -- somewhere in the middle of the object, not the
// object itself. Debug information does not help here: an interface type is
// emitted with no member list at all (ICounter appears nowhere in TD32's class
// table, in the RSM type table, or among the function names), so a method
// cannot be resolved against the interface. It can be resolved against the
// implementing CLASS, which is why finding the object is the whole problem.
//
// Walk backwards a pointer at a time; accept a candidate only when its CLASS
// declares an implemented interface at exactly this offset.
//
// The acceptance test is the whole point. Delphi records, per implemented
// interface, the byte offset of the hidden field holding its method-table
// pointer, so a reference at Candidate+Offset belongs to Candidate if and only
// if the class says an interface lives there -- an exact structural match, not
// an opinion about what the memory looks like. An earlier version accepted any
// candidate with a valid VMT whose instance size merely REACHED the pointer,
// which is a much weaker claim.
//
// The backward walk remains because the class is only reachable through the
// object, so there is nothing to look the answer up in until a candidate
// exists. The walk is bounded by the candidate's own declared instance size:
// an interface field cannot lie outside the object that contains it.
function TExprEvaluator.TryObjectBehindInterface(IntfPtr: UInt64;
  out Obj: UInt64; out ClassName: string): Boolean;
begin
  Obj       := 0;
  ClassName := '';
  Result    := (FRtti <> nil) and
               FRtti.TryRecoverObjectFromInterface(IntfPtr, Obj, ClassName);
end;

// True when a value of this type is stored BY VALUE rather than as a
// pointer-sized handle: a record, a set, or a static array. The families that
// need an Address rather than a RawValue.
function TExprEvaluator.IsByValueAggregate(const TypeName: string): Boolean;
begin
  Result := False;
  if (TypeName = '') or (FDebugInfo = nil) then
    Exit;
  if not IsPointerSizedFallback(TypeName) then
    Exit;   // a recognised primitive is never an aggregate
  Result := FDebugInfo.LookupTypeKind(TypeName) in
              [TK_RECORD, TK_MRECORD, TK_SET, TK_ARRAY];
end;

function TExprEvaluator.IsStoredInPlace(const V: TExprValue): Boolean;
begin
  Result := V.IsValid and not V.IsTypeRef and (V.Address >= 65536) and (V.TypeHint <> '') and (FDebugInfo <> nil) and
            (FDebugInfo.LookupTypeKind(V.TypeHint) in [TK_RECORD, TK_MRECORD]);
end;

function TExprEvaluator.IsObjectReference(const V: TExprValue): Boolean;
begin
  if not V.IsValid or V.IsTypeRef or V.TypeHint.StartsWith('^') then
    Exit(False);
  var Kind := TypeNameToKind(V.TypeHint);
  Result := (Kind = TK_CLASS) or ((Kind = TK_UNKNOWN) and IsInstance(V));
end;

function TExprEvaluator.TryFollowPointer(const V: TExprValue; out Target: TExprValue): Boolean;

  // The variable at Slot, of a class type.
  function ReferenceAt(Slot: UInt64; const ClassName: string): TExprValue;
  begin
    Result := Default(TExprValue);
    Result.TypeHint  := ClassName;
    Result.ValueKind := TK_CLASS;
    Result.Address   := Slot;
    Result.Size      := FDebugger.TargetLayout.PointerSize;
    Result.IsValid   := FDebugger.ReadProcessMemoryAt(Slot, @Result.RawValue, Result.Size);
    if not Result.IsValid then
      Result := InvalidValue(Format('<read failed @ 0x%x>', [Slot]));
  end;

begin
  Target := Default(TExprValue);
  if not V.IsValid or V.IsTypeRef or V.IsObjectItself or (FDebugInfo = nil) then
    Exit(False);
  var SpelledOut := WithPointeeSpelledOut(V);
  if SpelledOut.TypeHint <> V.TypeHint then
    Exit(TryFollowPointer(SpelledOut, Target));
  // A dynamic array is spelled as a pointer to its element.
  if not V.TypeHint.StartsWith('^') or (V.ValueKind = TK_DYNARRAY) then
    Exit(False);
  var Pointee := V.TypeHint.Substring(1);
  var IsClass := FDebugInfo.LookupTypeKind(Pointee) = TK_CLASS;
  if not IsClass and not IsByValueAggregate(Pointee) then
    Exit(False);
  if V.RawValue < 65536 then
    Target := InvalidValue(Format('<deref of nil %s>', [V.TypeHint]))
  else if not IsClass then begin
    Target.TypeHint := Pointee;
    Target.Address  := V.RawValue;
    Target.Size     := ElementStride(Pointee);
    Target.IsValid  := True;
  end
  else if (FRtti <> nil) and FRtti.IsClassInstance(V.RawValue) then begin
    // The value is the reference already: a compiler may record a class
    // variable as a pointer to the class.
    Target := V;
    Target.TypeHint := Pointee;
  end
  else
    Target := ReferenceAt(V.RawValue, Pointee);
  Result := True;
end;

function TExprEvaluator.ObjectItself(const V: TExprValue): TExprValue;
begin
  if V.IsObjectItself then
    Exit(InvalidValue(Format('<%s is an object, not a pointer: it has one ^ too many>', [V.TypeHint])));
  if V.RawValue < 65536 then
    Exit(InvalidValue(Format('<deref of nil %s>', [V.TypeHint])));
  Result := V;
  Result.Address        := 0;
  Result.IsSymbolRef    := False;
  Result.IsObjectItself := True;
end;

function TExprEvaluator.IsPointerWithoutATarget(const V: TExprValue): Boolean;
begin
  Result := (FDebugInfo <> nil) and (V.TypeHint <> '') and not V.TypeHint.StartsWith('^') and
            not SameText(V.TypeHint, 'Pointer') and (FDebugInfo.LookupTypeKind(V.TypeHint) = TK_POINTER);
end;

function TExprEvaluator.WithPointeeSpelledOut(const V: TExprValue): TExprValue;
begin
  Result := V;
  var Pointee: string;
  if (FRtti <> nil) and IsPointerWithoutATarget(V) and FRtti.TryGetPointeeName(V.TypeInfoAddr, Pointee) then
    Result.TypeHint := '^' + Pointee;
end;

// RTTI names the element of an array with its unit. The type tables that do not
// know the full name have the type under the short one.
function TExprEvaluator.WithoutUnitName(const TypeName: string): string;
begin
  Result := TypeName;
  var Dot := TypeName.LastIndexOf('.');
  if (Dot <= 0) or (FDebugInfo = nil) or TypeName.Contains('<') or (FDebugInfo.LookupTypeKind(TypeName) <> TK_UNKNOWN) then
    Exit;
  var ShortName := TypeName.Substring(Dot + 1);
  if FDebugInfo.LookupTypeKind(ShortName) <> TK_UNKNOWN then
    Result := ShortName;
end;

function TExprEvaluator.NoReceiver(const V: TExprValue; const MethodName: string): TExprValue;
begin
  if IsPointerWithoutATarget(V) then
    Exit(InvalidValue(Format('<%s is a pointer and the loaded debug information does not say to what>', [V.TypeHint])));
  if (V.RawValue = 0) and (TypeNameToKind(V.TypeHint) in [TK_CLASS, TK_INTERFACE]) then
    Exit(InvalidValue(Format('<%s: not called, the %s is nil>', [MethodName, V.TypeHint])));
  Result := InvalidValue(Format('<%s: not called, what it is called on is not an object that can be recognized: %s>',
    [MethodName, V.TypeHint]));
end;

function TExprEvaluator.TakesSelf(const TypeName, MethodName: string; ByDefault: Boolean; out ParamCount: Integer): Boolean;
begin
  ParamCount := -1;
  if FDebugInfo = nil then
    Exit(ByDefault);
  var Declared: TArray<TMethodParam>;
  var HasSelf: Boolean;
  if FDebugInfo.TryGetMethodParams(TypeName, MethodName, Declared, HasSelf) then begin
    ParamCount := Length(Declared);
    Exit(HasSelf);
  end;
  var Locals: TArray<TLocalSymbol>;
  if not FDebugInfo.GetLocalsForFunction(TypeName + '.' + MethodName, Locals) or (Locals = nil) then
    Exit(ByDefault);
  for var L in Locals do
    if SameText(L.Name, 'Self') then
      Exit(True);
  Result := False;
end;

function TExprEvaluator.IsMethodWithSelf(FuncVA: UInt64): Boolean;
begin
  var Routine: string;
  if (FDebugInfo = nil) or not FDebugInfo.RvaToFunctionName(FDebugger.VAToRva(FuncVA), Routine) then
    Exit(False);
  var Dot := Routine.LastIndexOf('.');
  if Dot <= 0 then
    Exit(False);
  var IgnoredCount: Integer;
  Result := TakesSelf(Routine.Substring(0, Dot), Routine.Substring(Dot + 1), False, IgnoredCount);
end;

function TExprEvaluator.ReceiverOf(const V: TExprValue): TExprValue;
begin
  if not TryFollowPointer(V, Result) then
    Result := V;
end;

function TExprEvaluator.GetterNameOf(const Prop: TClassMember; const Members: TArray<TClassMember>): string;
begin
  Result := Prop.GetterName;
  if (Result <> '') or (Prop.GetterHash = 0) then
    Exit;
  for var M in Members do
    if (M.Kind = cmkMethod) and (M.Hash = Prop.GetterHash) then
      Exit(M.Name);
end;

function TExprEvaluator.TryFindInPlaceProperty(const Base: TExprValue; const Name: string; out Prop: TInstanceMember): Boolean;
// Name '' asks for the default property.
begin
  Prop := Default(TInstanceMember);
  var Members: TArray<TClassMember>;
  if not IsStoredInPlace(Base) or not FDebugInfo.GetClassMembers(Base.TypeHint, Members) then
    Exit(False);
  for var I := High(Members) downto 0 do begin
    if (Name <> '') and not SameText(Members[I].Name, Name) then
      Continue;
    if (Name = '') and not ((Members[I].Kind = cmkProperty) and Members[I].IsDefaultProperty) then
      Continue;
    if Members[I].Kind <> cmkProperty then
      Exit(False);
    Prop.Source    := msDebugInfo;
    Prop.Member    := Members[I];
    Prop.DeclClass := Members[I].DeclClass;
    if Prop.DeclClass = '' then
      Prop.DeclClass := Base.TypeHint;
    Prop.Member.GetterName := GetterNameOf(Members[I], Members);
    Exit(True);
  end;
  Result := False;
end;

function TExprEvaluator.TryBindInPlaceMethod(const Base: TExprValue; const DeclType, MethodName: string; ArgCount: Integer;
  NonVirtual: Boolean; out FullName: string; out FuncVA: UInt64; out PassesSelf: Boolean;
  out Refusal: string): Boolean;

  procedure Refuse(const Why: string);
  begin
    Refusal := Format('<%s: not called, %s>', [FullName, Why]);
  end;

  function RoutineNameAt(VA: UInt64): string;
  begin
    if not FDebugInfo.RvaToFunctionName(FDebugger.VAToRva(VA), Result) then
      Result := '';
  end;

  // The routine that the object's own VMT has in the slot of the method.
  function TryOverride(const Info: TInPlaceMethod): Boolean;
  begin
    Result := False;
    if (Info.VmtOffset < 0) or (Info.VmtSlot < 0) then begin
      Refuse('it is virtual and the loaded debug information does not say where the object keeps its VMT');
      Exit;
    end;
    var Vmt := ReadPointerOrZero(Base.Address + UInt64(Info.VmtOffset));
    if Vmt < 65536 then begin
      Refuse('it is virtual and the object has no VMT: its constructor has not run');
      Exit;
    end;
    var Target := ReadPointerOrZero(Vmt + UInt64(Info.VmtSlot) * UInt64(FDebugger.TargetLayout.PointerSize));
    var Routine := '';
    if (Target >= 65536) and FDebugger.AddressIsExecutable(Target) then
      Routine := RoutineNameAt(Target);
    if not Routine.EndsWith('.' + MethodName, True) then begin
      Refuse('it is virtual and what the object has as its VMT does not lead to it: its constructor may not have run');
      Exit;
    end;
    FuncVA   := Target;
    FullName := Routine;
    Result   := True;
  end;

begin
  Result   := False;
  FuncVA   := 0;
  Refusal  := '';
  PassesSelf := True;
  FullName := DeclType + '.' + MethodName;
  var Info: TInPlaceMethod;
  if not FDebugInfo.TryGetInPlaceMethod(DeclType, MethodName, Info) then begin
    Refusal := Format('<%s has no member %s that the loaded debug information describes>', [DeclType, MethodName]);
    Exit;
  end;
  FullName := Info.DeclType + '.' + MethodName;
  if Info.IsOverloaded then begin
    Refuse('it is overloaded and the debugger does not choose between the overloads');
    Exit;
  end;
  if not FDebugger.TryResolveSymbolVA(FullName, FuncVA) then begin
    Refuse('it has no symbol in the loaded debug information');
    Exit;
  end;
  var Compiled: TRoutineResult;
  if FDebugInfo.TryGetRoutineResult(FDebugger.VAToRva(FuncVA), Compiled) and Compiled.IsConstructor then begin
    Refuse('it is a constructor');
    Exit;
  end;
  var ParamCount: Integer;
  PassesSelf := TakesSelf(Info.DeclType, MethodName, True, ParamCount);
  if (ParamCount < 0) and (Info.TakesArguments <> (ArgCount > 0)) and not Info.IsVirtual then begin
    if Info.TakesArguments then
      Refusal := Format('<%s requires arguments>', [FullName])
    else
      Refusal := Format('<%s takes no arguments>', [FullName]);
    Exit;
  end;
  if (ParamCount >= 0) and (ParamCount <> ArgCount) then begin
    Refusal := Format('<%s requires %d argument(s)>', [FullName, ParamCount]);
    Exit;
  end;
  if Info.IsVirtual and not NonVirtual then
    Exit(TryOverride(Info));
  Result := True;
end;

function TExprEvaluator.ElementStride(const ElemType: string): Integer;
begin
  Result := PrimTypeSize(ElemType);
  if not IsPointerSizedFallback(ElemType) then
    Exit;
  if FDebugInfo = nil then
    Exit;
  var Kind := FDebugInfo.LookupTypeKind(ElemType);
  if not (Kind in [TK_RECORD, TK_MRECORD, TK_SET, TK_ARRAY]) then
    Exit;
  var Sz: Integer;
  if FDebugInfo.GetTypeSize(ElemType, Sz) and (Sz > 0) then
    Result := Sz;
end;

// True when PrimTypeSize did not RECOGNISE the name and fell through to its
// pointer-sized default, as opposed to a type that is genuinely pointer-sized.
function TExprEvaluator.IsPointerSizedFallback(const TypeName: string): Boolean;
begin
  for var Known in ['Byte', 'ShortInt', 'Boolean', 'AnsiChar', 'ByteBool',
                    'Word', 'SmallInt', 'Char', 'WideChar', 'WordBool',
                    'Integer', 'LongInt', 'Cardinal', 'LongWord', 'Single',
                    'LongBool', 'Int64', 'UInt64', 'QWord', 'Double',
                    'Currency', 'Comp', 'Extended', 'Real', 'TDateTime',
                    'TDate', 'TTime'] do
    if SameText(TypeName, Known) then
      Exit(False);
  Result := True;
end;

function TExprEvaluator.PrimTypeSize(const TypeName: string): Integer;
begin
  if SameText(TypeName, 'Byte')     or SameText(TypeName, 'ShortInt')  or
     SameText(TypeName, 'Boolean')  or SameText(TypeName, 'AnsiChar')  or
     SameText(TypeName, 'ByteBool') then
    Exit(1);
  if SameText(TypeName, 'Word')     or SameText(TypeName, 'SmallInt')  or
     SameText(TypeName, 'Char')     or SameText(TypeName, 'WideChar')  or
     SameText(TypeName, 'WordBool') then
    Exit(2);
  if SameText(TypeName, 'Integer')  or SameText(TypeName, 'LongInt')   or
     SameText(TypeName, 'Cardinal') or SameText(TypeName, 'LongWord')  or
     SameText(TypeName, 'Single')   or SameText(TypeName, 'LongBool')  then
    Exit(4);
  // Genuinely 8 bytes on both architectures.
  if SameText(TypeName, 'Int64')  or SameText(TypeName, 'UInt64')   or
     SameText(TypeName, 'QWord')  or SameText(TypeName, 'Double')   or
     SameText(TypeName, 'Currency') or SameText(TypeName, 'Comp')   or
     SameText(TypeName, 'Extended') or SameText(TypeName, 'Real')   or
     SameText(TypeName, 'TDateTime') or SameText(TypeName, 'TDate') or
     SameText(TypeName, 'TTime') then
    Exit(8);
  // Everything else reaching here is a pointer-sized handle -- a string, class,
  // interface, dynamic array or plain pointer -- or a type we could not
  // identify. That is 4 bytes on a 32-bit target, where reading 8 folds the
  // neighbouring slot into the high half and turns a valid string handle into
  // an address outside the process.
  Result := FDebugger.TargetLayout.PointerSize;
end;

// Recognises "array of X" and "TArray<X>" (with optional "System." prefix).
// ElemSize defaults to 8 for unknown element types (safe: read as raw pointer).
function TExprEvaluator.TryArrayElemInfo(const TypeHint: string;
  out ElemType: string; out ElemSize: Integer): Boolean;
var
  Inner: string;
begin
  if TypeHint.StartsWith('array of ', True) then begin
    Inner    := Trim(TypeHint.Substring(9));
    ElemType := Inner;
    ElemSize := ElementStride(Inner);
    Exit(True);
  end;
  if TypeHint.StartsWith('TArray<', True) and TypeHint.EndsWith('>') then begin
    Inner := TypeHint.Substring(7, TypeHint.Length - 8);
    if Inner.StartsWith('System.', True) then
      Inner := Inner.Substring(7);
    Inner    := WithoutUnitName(Inner);
    ElemType := Inner;
    ElemSize := ElementStride(Inner);
    Exit(True);
  end;
  // TD32 emits dynamic arrays as `^Element` (pointer-to-element) when no
  // explicit type name is registered. Treat `^Primitive` as a dynarray
  // when the user applies `[...]` -- the genuine pointer-to-primitive
  // case is reachable via the `^` deref operator instead.
  if (Length(TypeHint) >= 2) and (TypeHint[1] = '^') then begin
    Inner := Copy(TypeHint, 2, MaxInt);
    var Sz := ElementStride(Inner);
    if Sz > 0 then begin
      ElemType := Inner;
      ElemSize := Sz;
      Exit(True);
    end;
  end;
  Result   := False;
  ElemType := '';
  ElemSize := 0;
end;

{ TypeName -> TypeKind (System primitives only) }

function TExprEvaluator.IsFloatValueHint(const TypeHint: string): Boolean;
begin
  // A floating-point value goes into an XMM register on the Win64 ABI. Decided
  // by the resolved KIND, not a fixed name list: TypeNameToKind knows TDateTime,
  // TDate, TTime and follows a `type TRate = type Double` alias, all of which
  // the old SameText('Single'/'Double'/'Extended') missed - sending the bits to
  // an integer register and leaving XMM 0. Currency is TK_FLOAT but ABI-wise a
  // scaled Int64 in an integer register, so it is excluded.
  if SameText(TypeHint, 'Currency') then
    Exit(False);
  Result := TypeNameToKind(TypeHint) = TK_FLOAT;
end;

// Classifies one synthetic-call argument for the target's calling convention.
// Sits next to IsFloatValueHint and resolves through the same TypeNameToKind, so
// the two cannot disagree about what counts as a float.
//
// Currency is deliberately sakInt64 rather than a float kind: as an ARGUMENT it
// is just its scaled Int64, on both architectures. (As a RESULT it does travel
// with the floats on x86 -- see CurrencyReturnsWithFloats. The two directions
// genuinely differ.)
// Reading the low 8 of an Extended's 10 bytes keeps the MANTISSA and drops the
// EXPONENT. For 0.125 the mantissa is $8000000000000000, which reads back as
// -0.0 and displays as a perfectly innocent "0" -- no error, no clue.
function TExprEvaluator.ReadValueAt(Addr: UInt64; const TypeName: string;
  FallbackSize: Integer; out Raw: UInt64): Boolean;
begin
  Raw := 0;
  var PtrSize := FDebugger.TargetLayout.PointerSize;
  if WideFloatByteSize(TypeName, PtrSize) <> 0 then
    Exit(ReadValueSlotRaw(
      function(A: UInt64; Dest: Pointer; Sz: Integer): Boolean
      begin
        Result := FDebugger.ReadProcessMemoryAt(A, Dest, Sz);
      end,
      Addr, TypeName, PtrSize, Raw));
  Result := FDebugger.ReadProcessMemoryAt(Addr, @Raw, Min(FallbackSize, 8));
end;

function TExprEvaluator.SyntheticArgKindOf(const V: TExprValue): TSyntheticArgKind;
begin
  if SameText(V.TypeHint, 'Single') then
    Exit(sakSingle);
  if SameText(V.TypeHint, 'Extended') or SameText(V.TypeHint, 'Extended80') then
    Exit(sakExtended);
  for var Name in ['Int64', 'UInt64', 'QWord', 'Currency', 'Comp'] do
    if SameText(V.TypeHint, Name) then begin
      // An integer LITERAL is typed Int64 for storage, which says nothing about
      // the parameter it is passed to -- and the two differ sharply on x86,
      // where an Int64 takes 8 stack bytes and no register slot while an
      // ordinal takes a register. `Foo(3)` almost always means an ordinal
      // parameter, so a literal that fits 32 bits is passed as one; one that
      // does not could only be an Int64. A literal genuinely meant for an
      // Int64 parameter but small enough to fit 32 bits is the case this gets
      // wrong, and it is exactly the case the code got wrong before too -- the
      // real fix is the callee's declared parameter types, which the debug info
      // does not currently surface.
      if V.IsIntLiteral and (Int64(V.RawValue) >= Low(Integer)) and
         (Int64(V.RawValue) <= High(Integer)) then
        Exit(sakOrdinal);
      Exit(sakInt64);
    end;
  if IsFloatValueHint(V.TypeHint) then
    Exit(sakDouble);        // Double, Real, TDateTime, TDate, TTime, aliases
  Result := sakOrdinal;
end;

function TExprEvaluator.CurrencyReturnsWithFloats: Boolean;
begin
  // An x87 target returns every float-family type on the FPU stack, Currency
  // included; an SSE target keeps Currency in an integer register.
  Result := FDebugger.TargetLayout.FloatResultsUseX87;
end;

// The formatters in AsDouble read three different raw encodings depending on the
// declared type:
//
//   Single   -> the 4-byte Single bit pattern
//   Currency -> the scaled Int64 it then divides by 10000
//   others   -> the 8-byte Double bit pattern
//
// On an SSE target XMM0 already holds exactly those, so this is the identity.
// An x87 target returns EVERYTHING in ST(0) and the debugger converts the
// 80-bit register to Double bits on the way out, so both special cases have to
// be undone here -- otherwise a Single reads as 0 (the low half of a Double is
// all zeroes for a value that narrows exactly) and a Currency reads as a
// nonsense trillions figure.
//
// MEASURED, not assumed: DevTools\Win32FloatAbiProbe reports Currency arriving
// in ST(0) already SCALED (19.95 -> 199500), which is why rounding that value
// is the whole conversion and no further scaling is applied.
function TExprEvaluator.NormaliseFloatReturn(FloatBits: UInt64;
  const TypeName: string): UInt64;
begin
  Result := FloatBits;
  if not FDebugger.TargetLayout.FloatResultsUseX87 then
    Exit;
  var Value: Double := 0;
  PUInt64(@Value)^ := FloatBits;
  if SameText(TypeName, 'Single') then begin
    var Narrowed: Single := Value;
    Result := PCardinal(@Narrowed)^;
  end
  else if SameText(TypeName, 'Currency') then
    Result := UInt64(Round(Value));
end;

function TExprEvaluator.TypeNameToKind(const TypeName: string): Byte;
begin
  // Integers / cardinals
  if SameText(TypeName, 'Integer')   or SameText(TypeName, 'Cardinal')  or
     SameText(TypeName, 'LongInt')   or SameText(TypeName, 'LongWord')  or
     SameText(TypeName, 'SmallInt')  or SameText(TypeName, 'Word')      or
     SameText(TypeName, 'ShortInt')  or SameText(TypeName, 'Byte')      then
    Exit(TK_INTEGER);
  if SameText(TypeName, 'Int64')     or SameText(TypeName, 'UInt64')    or
     SameText(TypeName, 'NativeInt') or SameText(TypeName, 'NativeUInt') then
    Exit(TK_INT64);
  if SameText(TypeName, 'Boolean')   or SameText(TypeName, 'ByteBool')  or
     SameText(TypeName, 'WordBool')  or SameText(TypeName, 'LongBool')  then
    Exit(TK_ENUM);
  // Floats -- TDateTime is a Double alias on the wire
  if SameText(TypeName, 'Single')    or SameText(TypeName, 'Double')    or
     SameText(TypeName, 'Extended')  or SameText(TypeName, 'TDateTime') then
    Exit(TK_FLOAT);
  if SameText(TypeName, 'Currency') then
    Exit(TK_FLOAT);    // ABI: scaled Int64 -> caller treats as RAX, not XMM0
  // Characters
  if SameText(TypeName, 'AnsiChar') then
    Exit(TK_CHAR);
  if SameText(TypeName, 'WideChar')  or SameText(TypeName, 'Char') then
    Exit(TK_WCHAR);
  // Strings
  if SameText(TypeName, 'string')    or SameText(TypeName, 'UnicodeString') then
    Exit(TK_USTRING);
  if SameText(TypeName, 'WideString') then
    Exit(TK_WSTRING);
  if SameText(TypeName, 'AnsiString')   or SameText(TypeName, 'UTF8String') or
     SameText(TypeName, 'RawByteString') then
    Exit(TK_LSTRING);
  // Other managed
  if SameText(TypeName, 'Variant')   or SameText(TypeName, 'OleVariant') then
    Exit(TK_VARIANT);
  if SameText(TypeName, 'Pointer') then
    Exit(TK_POINTER);
  // TArray<...>: dynamic array
  if TypeName.StartsWith('TArray<', True) or TypeName.StartsWith('array of ', True) then
    Exit(TK_DYNARRAY);
  // Unknown by name: consult the aggregated type system. TD32 collapses a
  // `type string` alias to a string kind; DebugInfoSet maps the well-known RTL
  // string aliases (TCaption, ...). This lets getter-ABI dispatch route e.g. a
  // `Caption: TCaption read GetText` getter through the managed var-out path
  // instead of mis-reading the result as an integer in RAX.
  if FDebugInfo <> nil then
    Exit(FDebugInfo.LookupTypeKind(TypeName));
  Result := TK_UNKNOWN;
end;

{ Indexing }

function TExprEvaluator.IsInstance(const Base: TExprValue): Boolean;
begin
  if (FRtti = nil) or not Base.IsValid or Base.IsTypeRef or (Base.RawValue < 65536) then
    Exit(False);
  if IsByValueAggregate(Base.TypeHint) then
    Exit(False);
  // Nor is a pointer to one: its first field may be a reference to an object.
  if Base.TypeHint.StartsWith('^') and (Base.ValueKind <> TK_DYNARRAY) and IsByValueAggregate(Base.TypeHint.Substring(1)) then
    Exit(False);
  Result := FRtti.IsClassInstance(Base.RawValue);
end;

function TExprEvaluator.MembersOf(const Base: TExprValue): TInstanceMembers;
begin
  if (FMembers = nil) or (FMembersAddr <> Base.RawValue) then begin
    FreeAndNil(FMembers);
    FMembers     := TInstanceMembers.Create(FRtti, FDebugInfo, nil, Base.RawValue, FDebugger.ImageBase);
    FMembersAddr := Base.RawValue;
  end;
  Result := FMembers;
end;

function TExprEvaluator.IsClassOf(const ClassName: string; const Base: TExprValue): Boolean;
// The object's class or an ancestor, by its own RTTI: the debug information may
// not describe a class whose unit has none.
begin
  if not IsInstance(Base) then
    Exit(False);
  for var Level in MembersOf(Base).Levels do
    if SameText(Level.Name, ClassName) then
      Exit(True);
  Result := False;
end;

function TExprEvaluator.TryFindDefaultProperty(const Base: TExprValue; out Prop: TInstanceMember): Boolean;
begin
  if TryFindInPlaceProperty(Base, '', Prop) then
    Exit(True);
  Result := (FDebugInfo <> nil) and IsInstance(Base) and
            MembersOf(Base).TryFindDefault(Base.TypeHint, Prop);
end;

function TExprEvaluator.IsKnownIndexedProperty(const Base: TExprValue; const PropName: string;
  out Prop: TInstanceMember): Boolean;
begin
  if TryFindInPlaceProperty(Base, PropName, Prop) then
    Exit(Prop.Member.IsIndexed);
  if (FDebugInfo = nil) or not IsInstance(Base) then
    Exit(False);
  if not MembersOf(Base).TryFind(PropName, Base.TypeHint, Prop) then
    Exit(False);
  if (Prop.Source <> msDebugInfo) or (Prop.Member.Kind <> cmkProperty) then
    Exit(False);
  if Prop.Member.IsIndexed then
    Exit(True);
  // IsIndexed can be lost when the class FIELDLIST is empty (RSM fallback /
  // a BPL type). A getter that TAKES parameters is an indexed property just
  // the same: `[...]` are its arguments, not a post-index of its result.
  if Prop.Member.GetterName = '' then
    Exit(False);
  var GetterParams: TArray<TMethodParam>;
  var HasSelf: Boolean;
  Result := FDebugInfo.TryGetMethodParams(Prop.DeclClass, Prop.Member.GetterName, GetterParams, HasSelf) and
            (Length(GetterParams) > 0);
end;

function TExprEvaluator.TryBindOverride(ObjAddr: UInt64; const DeclClass, MethodName: string; var FuncVA: UInt64): Boolean;
begin
  var Implementations: TArray<UInt64>;
  if not FRtti.IsAbstractMethod(ObjAddr, DeclClass, FuncVA, Implementations) then begin
    FuncVA := FRtti.ResolveOverride(ObjAddr, DeclClass, FuncVA);
    Exit(True);
  end;
  for var Level in FRtti.GetClassLevels(ObjAddr) do begin
    if SameText(Level.Name, DeclClass) then
      Break;
    var Candidate: UInt64;
    if FDebugger.TryResolveSymbolVA(Level.Name + '.' + MethodName, Candidate) and
       TArray.Contains<UInt64>(Implementations, Candidate) then begin
      FuncVA := Candidate;
      Exit(True);
    end;
  end;
  Result := False;
end;

function TExprEvaluator.AsParameter(const Arg: TExprValue; const DeclaredType: string): TExprValue;
begin
  Result := Arg;
  if SameText(Arg.TypeHint, DeclaredType) and not Arg.IsIntLiteral then
    Exit;
  var IsNumber := Arg.IsIntLiteral or IsFloatHint(Arg.TypeHint) or
    MatchText(Arg.TypeHint, ['Integer', 'Cardinal', 'Int64', 'UInt64', 'SmallInt', 'Word', 'ShortInt', 'Byte']);
  if not IsNumber then
    Exit;
  Result.IsIntLiteral := False;
  Result.TypeHint     := DeclaredType;
  if SameText(DeclaredType, 'Single') then begin
    var Narrow: Single := AsDouble(Arg);
    Result.RawValue := PCardinal(@Narrow)^;
  end
  else if SameText(DeclaredType, 'Currency') then begin
    var Scaled: Currency := AsDouble(Arg);
    Result.RawValue := PUInt64(@Scaled)^;
  end
  else if MatchText(DeclaredType, ['Double', 'Extended', 'Real', 'TDateTime']) then begin
    var Wide: Double := AsDouble(Arg);
    Result.RawValue := PUInt64(@Wide)^;
  end
  else if not (MatchText(DeclaredType, ['Int64', 'UInt64']) and not IsFloatHint(Arg.TypeHint)) then
    Result := Arg;
end;

function TExprEvaluator.GetterAddressByLinkName(const Prop: TClassMember): UInt64;
begin
  Result := 0;
  var Rva: UInt64;
  if (Prop.GetterSymbol <> '') and FDebugInfo.FindRoutineByLinkName(Prop.GetterSymbol, Rva) then
    Result := FDebugger.RvaToVA(Rva);
end;

function TExprEvaluator.ApplyIndexedProperty(const Base: TExprValue; const Prop: TInstanceMember;
  const Indices: TArray<TExprValue>): TExprValue;
begin
  var Member := Prop.Member;
  var Routine := Member.Name;   // the property's own name: ApplyMethodCall binds it to its getter
  var GetterVA := GetterAddressByLinkName(Member);
  if (GetterVA <> 0) or (IsStoredInPlace(Base) and (Member.GetterName <> '')) then
    Routine := Member.GetterName;
  Result := ApplyMethodCall(Base, Routine, Indices, Prop.DeclClass, Member.TypeName, 0, False, False,
              Member.TypeKind, Member.TypeSize, GetterVA);
end;

function TExprEvaluator.ApplyIndex(const Base: TExprValue; Idx: Int64): TExprValue;
var
  DataPtr:  UInt64;
  ElemType: string;
  ElemSize: Integer;
  ElemAddr: UInt64;
  ElemRaw:  UInt64;
  IsWide:   Boolean;
  LenVal:   Cardinal;
  ArrLen:   UInt64;
begin
  if not Base.IsValid then
    Exit(Base);

  DataPtr := Base.RawValue;
  if DataPtr = 0 then
    Exit(InvalidValue('<nil pointer>'));

  // String: 1-based Delphi indexing; length at DataPtr[-4] (Longint, in chars)
  if IsStringTypeHint(Base.TypeHint) then begin
    IsWide := IsWideStringHint(Base.TypeHint);
    if not ReadU32(DataPtr - 4, LenVal) then
      Exit(InvalidValue('<cannot read string length>'));
    if (Idx < 1) or (Idx > Int64(LenVal)) then
      Exit(InvalidValue(Format('<index %d out of bounds [1..%d]>', [Idx, LenVal])));

    ElemAddr := DataPtr + UInt64((Idx - 1) * IfThen(IsWide, 2, 1));
    Result   := Default(TExprValue);
    Result.Address := ElemAddr;
    Result.IsValid := True;
    if IsWide then begin
      var Ch: Word;
      if not ReadU16(ElemAddr, Ch) then
        Exit(InvalidValue('<char read failed>'));
      Result.TypeHint := 'Char';
      Result.RawValue := Ch;
      Result.Size     := 2;
    end else begin
      var Ch: Byte;
      if not ReadU8(ElemAddr, Ch) then
        Exit(InvalidValue('<char read failed>'));
      Result.TypeHint := 'AnsiChar';
      Result.RawValue := Ch;
      Result.Size     := 1;
    end;
    Exit;
  end;

  // Dynamic array: 0-based; length at DataPtr[-8] (NativeInt = Int64 on Win64).
  if TryArrayElemInfo(Base.TypeHint, ElemType, ElemSize) then begin
    // Every array form indexed here is 0-based, so a negative index is wrong
    // whatever the base turns out to be. Rejecting it up front matters because
    // the bytes BELOW the data pointer are the array's own header: `A[-1]`
    // returned the length field as if it were an element.
    if Idx < 0 then
      Exit(InvalidValue(Format('<index %d out of bounds (arrays are 0-based)>', [Idx])));

    // Pointer-to-element (`^X`) covers open-array parameters, which Delphi
    // passes as a bare (ptr, high) pair with NO dyn-array length header at
    // ptr-8, so their bounds genuinely are not in scope here.
    //
    // But a real DYNAMIC array reaches this branch too: TD32 has no dyn-array
    // encoding and renders `TArray<Integer>` as `^Integer`, indistinguishable
    // BY NAME from a pointer. Skipping the check for both meant `Scores[3]` on
    // a 3-element array returned a plausible integer from past the end and
    // `Scores[-1]` returned the length -- silently wrong values, not errors.
    //
    // The TYPE GRAPH separates them, so ask it. When it says dynamic array the
    // header is there by construction and its bounds apply; when it does not --
    // including when the id is unknown -- nothing is claimed and the read is
    // left unchecked, as before.
    var IsPtrToElem := (Base.TypeHint <> '') and (Base.TypeHint[1] = '^');
    if IsPtrToElem then begin
      if IsDeclaredDynArray(Base) then begin
        if not ReadDynArrayLength(DataPtr, ArrLen) then
          Exit(InvalidValue('<cannot read array length>'));
        if Idx >= Int64(ArrLen) then
          Exit(InvalidValue(Format('<index %d out of bounds [0..%d]>',
            [Idx, Int64(ArrLen) - 1])));
      end;
    end else begin
      if not ReadDynArrayLength(DataPtr, ArrLen) then
        Exit(InvalidValue('<cannot read array length>'));
      var Count := Int64(ArrLen);
      if Idx >= Count then
        Exit(InvalidValue(Format('<index %d out of bounds [0..%d]>', [Idx, Count - 1])));
    end;

    ElemAddr := DataPtr + UInt64(Idx * ElemSize);
    ElemRaw  := 0;
    if not FDebugger.ReadProcessMemoryAt(ElemAddr, @ElemRaw, Min(ElemSize, 8)) then
      Exit(InvalidValue('<element read failed>'));

    Result          := Default(TExprValue);
    Result.TypeHint := ElemType;
    Result.Address  := ElemAddr;
    Result.RawValue := ElemRaw;
    Result.Size     := ElemSize;
    Result.IsValid  := True;
    Exit;
  end;

  // Variant array element access (single-dimension call)
  if SameText(Base.TypeHint, 'Variant') or SameText(Base.TypeHint, 'TVarData') then
    Exit(ApplyVarArrayIndex(Base, [Idx]));

  // A class instance that reaches here declares no `default` array property
  // anywhere in its chain (or its debug information does not carry one). Say so,
  // and say what to write instead: a named property still works.
  if (FRtti <> nil) and Base.IsValid and FRtti.IsClassInstance(Base.RawValue) then
    Exit(InvalidValue(Format(
      '<"%s" has no default array property; name the property, e.g. Obj.Items[%d]>',
      [Base.TypeHint, Idx])));

  Result := InvalidValue(Format('<cannot index type "%s">', [Base.TypeHint]));
end;

// Accesses an element of a Delphi VarArray Variant.
// Indices must match the array's DimCount exactly.
// The TVarArray layout is in TTargetLayout; each TVarArrayBound is 2 x Integer.
function TExprEvaluator.IsStaticArrayHint(const H: string): Boolean;
begin
  // `array[` => static array (with bounds). `array of` => dynamic (handled
  // by TryArrayElemInfo / ApplyIndex).
  Result := H.StartsWith('array[', True);
end;

function TExprEvaluator.ParseStaticArrayDims(const H: string;
  out Los, His: TArray<Integer>; out ElemType: string): Boolean;
begin
  Los := nil;
  His := nil;
  ElemType := '';
  if not H.StartsWith('array[', True) then
    Exit(False);
  var CloseB := H.IndexOf(']');
  if CloseB < 0 then
    Exit(False);
  var Inner := H.Substring(6, CloseB - 6);          // between '[' and ']'
  var Rest  := H.Substring(CloseB + 1).Trim;        // 'of <Elem>'
  if Rest.StartsWith('of ', True) then
    ElemType := Rest.Substring(3).Trim
  else
    Exit(False);
  if ElemType = '' then
    Exit(False);
  for var Part in Inner.Split([',']) do begin
    var P := Part.Trim;
    var DotDot := P.IndexOf('..');
    if DotDot < 0 then
      Exit(False);
    var LoV, HiV: Integer;
    if not TryStrToInt(P.Substring(0, DotDot).Trim, LoV) or
       not TryStrToInt(P.Substring(DotDot + 2).Trim, HiV) then
      Exit(False);
    Los := Los + [LoV];
    His := His + [HiV];
  end;
  Result := Length(Los) > 0;
end;

// Static array element access. Supports multi-dim `A[i,j,...]` and partial
// indexing (`A[i]` of a 2-D array returns the i-th sub-array). Memory layout is
// row-major (last index varies fastest), matching Delphi's static-array storage.
function TExprEvaluator.ApplyStaticArrayIndex(const Base: TExprValue;
  const Indices: TArray<Int64>): TExprValue;
var
  Los, His: TArray<Integer>;
  ElemType: string;
begin
  if not Base.IsValid then
    Exit(Base);
  if not ParseStaticArrayDims(Base.TypeHint, Los, His, ElemType) then
    Exit(InvalidValue(Format('<cannot parse static array "%s">', [Base.TypeHint])));
  if Base.Address = 0 then
    Exit(InvalidValue('<static array has no address>'));
  var DimCount := Length(Los);
  if Length(Indices) > DimCount then
    Exit(InvalidValue(Format('<%d indices for a %d-dimensional array>',
      [Length(Indices), DimCount])));

  // An element of a class is a reference: the size of its type is the object's.
  var ElemSize := 0;
  var HoldsReferences := (FDebugInfo <> nil) and (FDebugInfo.LookupTypeKind(ElemType) = TK_CLASS);
  if HoldsReferences or not ((FDebugInfo <> nil) and FDebugInfo.GetTypeSize(ElemType, ElemSize) and (ElemSize > 0)) then
    ElemSize := PrimTypeSize(ElemType);

  // Row-major flat index over the provided leading dimensions.
  var Flat: Int64 := 0;
  for var K := 0 to High(Indices) do begin
    if (Indices[K] < Los[K]) or (Indices[K] > His[K]) then
      Exit(InvalidValue(Format('<index %d out of bounds [%d..%d]>',
        [Indices[K], Los[K], His[K]])));
    Flat := Flat * (His[K] - Los[K] + 1) + (Indices[K] - Los[K]);
  end;

  // Element stride of the dimensions left un-indexed.
  var RemStride: Int64 := 1;
  for var K := Length(Indices) to DimCount - 1 do
    RemStride := RemStride * (His[K] - Los[K] + 1);

  var ElemAddr := Base.Address + UInt64(Flat * RemStride * ElemSize);

  Result := Default(TExprValue);
  Result.Address := ElemAddr;
  Result.IsValid := True;

  if Length(Indices) = DimCount then begin
    var Raw: UInt64 := 0;
    if not FDebugger.ReadProcessMemoryAt(ElemAddr, @Raw, Min(ElemSize, 8)) then
      Exit(InvalidValue('<element read failed>'));
    Result.TypeHint := ElemType;
    Result.RawValue := Raw;
    Result.Size     := ElemSize;
  end
  else begin
    var Dims := '';
    for var K := Length(Indices) to DimCount - 1 do begin
      if Dims <> '' then
        Dims := Dims + ', ';
      Dims := Dims + Format('%d..%d', [Los[K], His[K]]);
    end;
    Result.TypeHint := Format('array[%s] of %s', [Dims, ElemType]);
    Result.Size     := 8;
    var Raw: UInt64 := 0;
    FDebugger.ReadProcessMemoryAt(ElemAddr, @Raw, 8);
    Result.RawValue := Raw;
  end;
end;

function TExprEvaluator.ApplyVarArrayIndex(const Base: TExprValue;
  const Indices: TArray<Int64>): TExprValue;
const
  varArray = $2000;
var
  VTypeWord:  Word;
  DataField:  UInt64;
  VarArrPtr:  UInt64;
  DimWord:    Word;
  DimCount:   Integer;
  ElemSzCard: Cardinal;
  ElemSize:   Integer;
  DataPtr:    UInt64;
  BoundsBase: UInt64;
  LinearOff:  Int64;
  ElemAddr:   UInt64;
  RawVal:     UInt64;
begin
  if Base.Address = 0 then
    Exit(InvalidValue('<Variant address not known>'));

  if not ReadU16(Base.Address, VTypeWord) then
    Exit(InvalidValue('<cannot read Variant VType>'));

  if (VTypeWord and varArray) = 0 then
    Exit(InvalidValue('<Variant is not an array>'));

  var BaseElemType := VTypeWord and $0FFF;

  // TVarData.Data (offset +8) holds the PVarArray pointer
  DataField := 0;
  if not FDebugger.ReadProcessMemoryAt(Base.Address + 8, @DataField, FDebugger.TargetLayout.PointerSize) then
    Exit(InvalidValue('<cannot read VarArray pointer>'));
  VarArrPtr := DataField;
  if VarArrPtr = 0 then
    Exit(InvalidValue('<nil VarArray>'));

  if not ReadU16(VarArrPtr, DimWord) then
    Exit(InvalidValue('<cannot read VarArray DimCount>'));
  DimCount := Integer(DimWord);

  if Length(Indices) <> DimCount then
    Exit(InvalidValue(Format('<VarArray has %d dimension(s), got %d index/indices>',
      [DimCount, Length(Indices)])));

  if not ReadU32(VarArrPtr + 4, ElemSzCard) then
    Exit(InvalidValue('<cannot read VarArray ElementSize>'));
  ElemSize := Integer(ElemSzCard);
  if ElemSize <= 0 then
    Exit(InvalidValue('<VarArray: invalid ElementSize>'));

  DataPtr := 0;
  if not FDebugger.ReadProcessMemoryAt(VarArrPtr + UInt64(FDebugger.TargetLayout.VarArrayDataOffset), @DataPtr,
           FDebugger.TargetLayout.PointerSize) then
    Exit(InvalidValue('<cannot read VarArray Data>'));
  if DataPtr = 0 then
    Exit(InvalidValue('<VarArray data is nil (locked?)>'));

  // Delphi VarArray stores bounds in REVERSE declaration order:
  //   `VarArrayCreate([loA,hiA, loB,hiB], ...)` produces storage with
  //   Bounds[0] = (B's EC, B's LB), Bounds[1] = (A's EC, A's LB).
  // Addressing is column-major in declaration order: the FIRST user index
  // varies fastest, the LAST varies slowest. Equivalently, in storage order
  // (where Bound[0] is the outermost dim), addressing is row-major.
  //
  // Concretely, for Mat declared [1..3, 1..4], `Mat[i,j]` is stored at:
  //   linear = (i - LB_i)  +  (j - LB_j) * EC_i
  BoundsBase := VarArrPtr + UInt64(FDebugger.TargetLayout.VarArrayBoundsOffset);
  LinearOff  := 0;
  var Stride: Int64 := 1;
  for var I := 0 to DimCount - 1 do begin
    // User dim I -> storage Bound[DimCount-1-I]
    var StorageK := DimCount - 1 - I;
    var ElemCountU: Cardinal;
    var LowBoundU:  Cardinal;
    if not ReadU32(BoundsBase + UInt64(StorageK * 8),     ElemCountU) or
       not ReadU32(BoundsBase + UInt64(StorageK * 8 + 4), LowBoundU)  then
      Exit(InvalidValue('<cannot read VarArray bound>'));
    var LB  := Int32(LowBoundU);
    var EC  := Int32(ElemCountU);
    var Idx := Indices[I];
    if (Idx < LB) or (Idx > LB + EC - 1) then
      Exit(InvalidValue(Format('<index %d out of bounds [%d..%d] (dim %d)>',
        [Idx, LB, LB + EC - 1, I])));
    LinearOff := LinearOff + (Idx - LB) * Stride;
    Stride    := Stride * Int64(EC);
  end;

  ElemAddr := DataPtr + UInt64(LinearOff * ElemSize);
  RawVal   := 0;

  // varVariant elements are full 16-byte TVarData structs -- recurse-able
  if BaseElemType = $000C then begin
    if not ReadU64(ElemAddr, RawVal) then
      Exit(InvalidValue('<cannot read Variant element>'));
    Result          := Default(TExprValue);
    Result.TypeHint := 'Variant';
    Result.Address  := ElemAddr;
    Result.RawValue := RawVal;
    Result.Size     := 16;
    Result.IsValid  := True;
    Exit;
  end;

  // All other element types: raw value at ElemAddr
  var ResultHint: string;
  case BaseElemType of
    $0002: ResultHint := 'SmallInt';
    $0003: ResultHint := 'Integer';
    $0004: ResultHint := 'Single';
    $0005: ResultHint := 'Double';
    $0006: ResultHint := 'Currency';
    $0007: ResultHint := 'TDateTime';
    $000B: ResultHint := 'Boolean';
    $0010: ResultHint := 'ShortInt';
    $0011: ResultHint := 'Byte';
    $0012: ResultHint := 'Word';
    $0013: ResultHint := 'Cardinal';
    $0014: ResultHint := 'Int64';
    $0015: ResultHint := 'UInt64';
    $0100: ResultHint := 'AnsiString';
    $0102: ResultHint := 'string';
    $0008: ResultHint := 'WideString';
  else
    ResultHint := Format('vartype=$%.4x', [BaseElemType]);
  end;

  FDebugger.ReadProcessMemoryAt(ElemAddr, @RawVal, Min(ElemSize, 8));
  Result          := Default(TExprValue);
  Result.TypeHint := ResultHint;
  Result.Address  := ElemAddr;
  Result.RawValue := RawVal;
  Result.Size     := ElemSize;
  Result.IsValid  := True;
end;

// Generic instance-method invoker: `Obj.Method(args)`. Resolves the method
// to a VA via the loaded MAP/RSM (using the instance's runtime class
// name), marshalls the args according to the Win64 ABI, and dispatches
// the return value on its declared type.
//
// Args marshalling:
//   * Integer / pointer-like -> packed into the position's RCX/RDX/R8/R9.
//   * Float (Single/Double)  -> packed into XMM0..3 at the same position.
//   * String literal         -> already allocated in the debuggee by
//                              ParsePrimary; its RawValue is the
//                              string-buffer pointer.
//
// The result's type and how it comes back are looked up, never guessed: the
// declared type of the property, the routine's signature record, or its own
// `Result` symbol. Without any of them:
//   * no arguments         -> called with a hidden result pointer the routine
//                            ignores if it does not want one; the register is
//                            shown as a raw value, not as a typed one.
//   * arguments            -> refused: a hidden result pointer moves them.
function TExprEvaluator.ApplyMethodCall(const Base: TExprValue;
  const MethodName: string; const Args: TArray<TExprValue>;
  const ExplicitClass: string; const ReturnTypeHint: string;
  ClassRefSelf: UInt64; ForceClassMethod: Boolean;
  Speculative: Boolean; ReturnKindHint: Byte; ReturnSizeHint: Integer;
  KnownVA: UInt64; NonVirtual: Boolean): TExprValue;

  // Authoritative return-type lookup: every Delphi function records its
  // `Result` slot as a local in the procedure's $28 RSM record. Var-out
  // functions (string, Variant, dyn-array, big record) tag it $23 instead
  // of $20 -- the parser accepts both, and the tag says how the result comes
  // back. Procedures (no return) have no `Result` local, and neither has a
  // function whose body never mentions it.
  function TryGetReturnTypeFromResultLocal(const FullProcName: string;
    out RetTypeName: string; out RetKind: Byte; out RetPointeeKind: Byte; out Passing: TResultPassing): Boolean;
  var
    Locals: TArray<TLocalSymbol>;
  begin
    Result    := False;
    RetPointeeKind := 0;
    Passing   := rpUnknown;
    if FDebugInfo = nil then Exit;
    if not FDebugInfo.GetLocalsForFunction(FullProcName, Locals) then Exit;
    for var L in Locals do
      if SameText(L.Name, 'Result') and (L.TypeHint <> '') then begin
        RetTypeName := L.TypeHint;
        // A body local otherwise: a format that calls it a parameter saw the pointer.
        if L.ParamStatus = spsParameter then
          Passing := rpHiddenPointer
        else if L.DeclaredPassing = dpByValue then
          Passing := rpRegister;
        // Carried out so the returned value keeps the resolved answer its NAME
        // cannot give -- a returned dynamic array is spelled `^Element` exactly
        // like a returned pointer.
        RetPointeeKind := L.PointeeKind;
        RetKind     := TypeNameToKind(RetTypeName);
        // TD32 renders the Result of a VAR-OUT function as a POINTER to the
        // real return type -- `^Variant`, `^TPoint3D`, `^string` -- because the
        // hidden slot is what the routine actually writes through. The caret is
        // the ABI, not the type, and leaving it on means the kind never
        // resolves: `W.DoCalcVariant()` returned 3 (the VType word) and
        // `W.DoCalcBigRec()` the record's first field as an integer, while
        // `W.DoCalcUStr()` worked only because the string path strips it
        // separately further down.
        //
        // Strip it ONLY when the stripped name is a type that is genuinely
        // returned through the var-out slot. A function returning a pointer BY
        // VALUE (RAX) also has a caret in its Result hint, and stripping that
        // one would read the pointee instead of the pointer.
        if RetTypeName.StartsWith('^') then begin
          var Pointee     := RetTypeName.Substring(1);
          var PointeeKind := TypeNameToKind(Pointee);
          // A NAME cannot separate a dynamic array from a plain pointer -- TD32
          // renders both as `^Element`, so `W.DoCalcDynArr()` (Result typed
          // `^^Integer`) looked like a pointer-to-pointer and kept its
          // indirection, decoding the array with a pointer-sized stride:
          // [85899345930, 30, []], where 85899345930 is 0x14_0000000A, the
          // elements 20 and 10 read as ONE 8-byte element. The TYPE GRAPH does
          // separate them -- a dynamic array is a pointer to an array
          // descriptor -- so ask by id when the name came back unhelpful.
          if (PointeeKind = 0) or (PointeeKind = TK_POINTER) then begin
            var ByIdKind := FDebugInfo.PointeeKindById(Cardinal(L.TypeId));
            if ByIdKind <> 0 then
              PointeeKind := ByIdKind;
          end;
          // Same set as IsManagedReturnKind below, plus records; spelled out
          // because that helper is declared after this one.
          if PointeeKind in [TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY,
                             TK_INTERFACE, TK_VARIANT, TK_RECORD, TK_MRECORD] then begin
            RetTypeName := Pointee;
            RetKind     := PointeeKind;
          end;
        end;
        Exit(True);
      end;
  end;

  // The managed/variant return families (string, dyn-array, interface, Variant)
  // travel through the hidden var-out slot and are decoded specially. A CV type-id
  // kind cannot separate them from a by-value record, so when the declared NAME
  // already resolves to one of these it must win over the id-resolved kind hint.
  function IsManagedReturnKind(K: Byte): Boolean;
  begin
    Result := K in [TK_LSTRING, TK_USTRING, TK_WSTRING,
                    TK_DYNARRAY, TK_INTERFACE, TK_VARIANT];
  end;

  // TD32 names a returned interface `^IFoo`, and the kind behind that name
  // resolves like a class, so the name alone cannot say "interface". The value
  // can: a callee wrote a pointer through the hidden slot, and that pointer
  // decodes through an IMT adjustor thunk to an object only if it IS an
  // interface reference.
  function SlotHoldsInterfaceReference(SlotVA: UInt64): Boolean;
  begin
    if FRtti = nil then
      Exit(False);
    var Ref: UInt64 := 0;
    if not FDebugger.ReadProcessMemoryAt(SlotVA, @Ref, FDebugger.TargetLayout.PointerSize) then
      Exit(False);
    Result := (Ref <> 0) and (FRtti.ObjectFromInterfaceThunk(Ref) <> 0);
  end;

var
  ClassName, FullName: string;
  FuncVA: UInt64;
  IsInPlace: Boolean;             // the receiver is a record or an old-style object
  PassesSelf: Boolean;            // the routine has a Self, instance or class
  BindsByName: Boolean;           // FuncVA comes from TryBindInPlaceMethod
  ClassesToAsk: TArray<string>;   // the receiver's classes, in lookup order
  Rax, Xmm0: UInt64;
  Slot: UInt64;
  WantsFloatReturn, WantsStringReturn: Boolean;
  // A Variant return also uses the var-out slot, but the slot holds a TVarData
  // BY VALUE, not a data pointer. Tracked apart from WantsStringReturn so the
  // result is decoded as a Variant rather than read as an 8-byte pointer - the
  // old lumping showed 258 (the varUString VType word) for `dataset['X']`.
  WantsVariantReturn: Boolean;
  // A record larger than 8 bytes is written into the var-out slot BY VALUE too.
  // Its Address must point at the slot so field access reads the fields; reading
  // 8 bytes as a pointer (the string path) would use the first two fields as an
  // address. RetRecSize is its declared size, used to size the slot.
  WantsRecordReturn: Boolean;
  RetRecSize:        Integer;
  // A set wider than 8 bytes is returned through the var-out slot by value, like
  // a record. A <= 8-byte set comes back in RAX and is decoded from RawValue.
  WantsSetReturn:    Boolean;
  RetSetSize:        Integer;
  // A record or a static array small enough is returned PACKED IN THE REGISTER,
  // not through a hidden var-out slot. Tracked separately so the slot argument is
  // NOT inserted for such a call (inserting it also shifted the user args into
  // the wrong registers) and the result is taken from the register.
  AggregateInRegister: Boolean;
  // The result's type is known neither from the caller nor from the routine.
  UnknownResult: Boolean;
  Vals: TArray<UInt64>;
  Kinds: TArray<TSyntheticArgKind>;
  RetTypeName: string;
  RetKind:     Byte;
  HaveBoundReturn: Boolean;
var
  IsFreeProc: Boolean;
  Declared: TRoutineResult;   // what the routine itself says it returns
  RetPointeeKind: Byte;
  Passing: TResultPassing;

  // The signature record names the type where the caller could not, and names it
  // better than a hidden `Result` symbol, whose type is a pointer to it.
  procedure TakeTheDeclaredResult;
  begin
    if (Declared.TypeName = '') or (Declared.Passing in [rpUnknown, rpNone]) then
      Exit;
    // A class reference has the name of its class, and is not an object of it.
    if Declared.Kind = TK_CLASSREF then begin
      RetTypeName     := 'Pointer';
      RetKind         := TK_POINTER;
      HaveBoundReturn := True;
      Exit;
    end;
    var IsPointerToTheResult := HaveBoundReturn and (Declared.Passing = rpHiddenPointer) and
                                RetTypeName.StartsWith('^') and not IsManagedReturnKind(RetKind);
    if HaveBoundReturn and not IsPointerToTheResult then begin
      if RetKind = TK_UNKNOWN then
        RetKind := Declared.Kind;
      Exit;
    end;
    RetTypeName     := Declared.TypeName;
    RetKind         := Declared.Kind;
    RetPointeeKind  := Declared.Kind;
    HaveBoundReturn := True;
  end;

  // How a value of the bound type comes back, for a routine without a signature
  // record. A record that would fit the register is not settled by its size: one
  // that holds a string never goes there.
  function PassingOfTheBoundType: TResultPassing;
  begin
    if IsManagedReturnKind(RetKind) or (RetKind in [TK_MRECORD, TK_STRING, TK_METHOD]) then
      Exit(rpHiddenPointer);
    if (RetKind = TK_POINTER) and RetTypeName.StartsWith('^') and (ReturnKindHint = TK_UNKNOWN) then
      Exit(rpUnknown);
    if RetKind = TK_UNKNOWN then
      Exit(rpUnknown);
    if not (RetKind in [TK_SET, TK_RECORD, TK_ARRAY]) then
      Exit(rpRegister);
    var Size := ReturnSizeHint;
    if (Size <= 0) and not FDebugInfo.GetTypeSize(RetTypeName, Size) then
      Exit(rpUnknown);
    if not FitsAResultRegister(Size, FDebugger.TargetLayout.PointerSize = 8) then
      Exit(rpHiddenPointer);
    if RetKind = TK_SET then
      Exit(rpRegister);
    Result := rpUnknown;
  end;

  function WhatIsNotSaid: string;
  begin
    if HaveBoundReturn then
      Exit(Format('how it returns its result, %s', [RetTypeName]));
    Result := 'what it returns, and a result such as a string or a record changes how the arguments are passed';
  end;

  // The call was made and what it returned cannot be given a type.
  function ResultWithoutAType(ReturnRegister, HiddenResult: UInt64): TExprValue;
  begin
    Result := Default(TExprValue);
    Result.IsValid := True;
    Result.Origin  := FullName;
    if Passing = rpNone then begin
      Result.NoValue := 'called, it is a procedure and returns nothing';
      Exit;
    end;
    var RegisterName := 'RAX';
    if FDebugger.TargetLayout.PointerSize = 4 then begin
      RegisterName   := 'EAX';
      ReturnRegister := ReturnRegister and $FFFFFFFF;
    end;
    var Written: UInt64 := 0;
    if HiddenResult <> 0 then
      FDebugger.ReadProcessMemoryAt(HiddenResult, @Written, FDebugger.TargetLayout.PointerSize);
    if Written <> 0 then begin
      Result.NoValue := 'called, it returned a value in memory and its type is not in the loaded debug information';
      Exit;
    end;
    // The register still has the pointer handed over: nothing of the routine's.
    if (HiddenResult <> 0) and (ReturnRegister = HiddenResult) then begin
      Result.NoValue := 'called, it left no value and the loaded debug information does not say whether it returns one';
      Exit;
    end;
    Result.RawValue := ReturnRegister;
    Result.Size     := FDebugger.TargetLayout.PointerSize;
    Result.NoValue  := Format('called, the type of its result is not in the loaded debug information; raw register value: %s = $%x',
      [RegisterName, ReturnRegister]);
  end;

begin
  Result := Default(TExprValue);
  // THE choke point for running debuggee code: every method, class method,
  // free routine and property getter reaches the target through here. One
  // refusal covers them all.
  //
  // A HOVER is not a request to execute anything -- the user rested the mouse.
  // Until this existed, hovering an identifier could fire a getter that opens a
  // connection, writes a log or raises, and a synthetic call carries the crash
  // risk of any call. Speculative invocation is silent about it: a bare
  // identifier is TRIED as a parameterless call before the global lookup, so
  // the mouse alone was enough.
  //
  // Reads are untouched: fields, locals, globals and field-backed properties
  // all still resolve, which is the great majority of what a hover wants.
  if not FAllowCalls then begin
    if Speculative then
      // The caller is probing whether this name happens to be a routine; it
      // has a non-call path to fall through to, so stay quiet.
      Exit(InvalidValue(''))
    else
      Exit(InvalidValue(Format(
        '<%s: evaluating this would CALL it; hover does not run code -- use the ' +
        'Debug Console or a watch>', [MethodName])));
  end;
  // ...and, being that choke point, also where ONE expression's total number of
  // debuggee calls is bounded. Each call runs real code in the process being
  // debugged, so an expression that keeps producing them is not something to let
  // run to completion just because each individual call looked reasonable.
  Inc(FCallCount);
  if FCallCount > MAX_EXPR_CALLS then
    Exit(InvalidValue(Format('<this expression has already called into the ' +
      'debuggee %d times; refusing to make more>', [MAX_EXPR_CALLS])));
  // Three call modes: instance method (Base is a class instance), class method
  // (ForceClassMethod -- Self is the class VMT in ClassRefSelf, not an instance),
  // and free procedure (Base is the synthetic "no-receiver" sentinel passed by
  // ParsePrimary). Discriminator is whether Base looks like an object. A record
  // and an old-style object have methods too, and are passed by their address.
  IsInPlace  := (not ForceClassMethod) and IsStoredInPlace(Base);
  IsFreeProc := (not ForceClassMethod) and (not IsInPlace) and
                ((not Base.IsValid) or (Base.RawValue < 65536) or
                 (FRtti = nil) or
                 (not FRtti.IsClassInstance(Base.RawValue)));
  BindsByName := False;
  PassesSelf  := not IsFreeProc;
  // `X.Method` with an X that has no methods is not a call to a routine that
  // happens to have the name of the method.
  if IsFreeProc and Base.IsValid then begin
    var Implementor := Base;
    var ImplClass: string;
    if not TryObjectBehindInterface(Base.RawValue, Implementor.RawValue, ImplClass) then
      Exit(NoReceiver(Base, MethodName));
    Implementor.Address  := 0;
    Implementor.TypeHint := ImplClass;
    Exit(ApplyMethodCall(Implementor, MethodName, Args));
  end;
  if IsFreeProc then begin
    ClassName := '';
    FullName  := MethodName;
  end
  else if IsInPlace then begin
    ClassName := ExplicitClass;
    if ClassName = '' then
      ClassName := Base.TypeHint;
    FullName := ClassName + '.' + MethodName;
    var Refusal: string;
    // The address of a getter is that of the declared routine, not of its
    // override; it is needed only where names do not lead to the routine.
    BindsByName := (KnownVA = 0) or not IsGenericClassName(Base.TypeHint);
    if BindsByName and
       not TryBindInPlaceMethod(Base, ClassName, MethodName, Length(Args), NonVirtual, FullName, FuncVA, PassesSelf, Refusal) then
      Exit(InvalidValue(Refusal));
  end else begin
    // ExplicitClass (the member's DECLARING class) wins over the runtime leaf
    // class: an inherited getter's symbol lives under the class that declares it
    // (e.g. TComponent.GetComponentCount, not TApplication.GetComponentCount).
    if ExplicitClass <> '' then
      ClassName := ExplicitClass
    else
      ClassName := FRtti.GetInstanceClassName(Base.RawValue);
    // Which class of the object the lookup starts from: the one the source code
    // sees, whose method wins over a descendant's that merely has its name.
    var SeenAs := ExplicitClass;
    if (SeenAs = '') and not ForceClassMethod then
      SeenAs := Base.TypeHint;
    if not ForceClassMethod then begin
      var Levels := MembersOf(Base).Levels;
      for var Level in MembersOf(Base).SearchOrder(SeenAs) do
        ClassesToAsk := ClassesToAsk + [Levels[Level].Name];
      if (ExplicitClass = '') and (ClassesToAsk <> nil) then
        ClassName := ClassesToAsk[0];
    end;
    if ClassName = '' then
      Exit(InvalidValue('<receiver has no class name>'));
    FullName := ClassName + '.' + MethodName;
  end;
  if not BindsByName then
    FuncVA := KnownVA;
  if (FuncVA = 0) and not FDebugger.TryResolveSymbolVA(FullName, FuncVA) then begin
    // Inherited method: the symbol lives under the class that DECLARES it, not
    // under the receiver's runtime class. `dataset.FieldByName('X')` on a
    // TAppDataSet must resolve TDataSet.FieldByName; looking only under the
    // runtime class made every inherited method uncallable.
    //
    // Walked over the RUNTIME chain rather than a debug-info one so it works
    // for classes whose declaring module has no symbols of its own.
    for var Ancestor in ClassesToAsk do begin
      if SameText(Ancestor, ClassName) then
        Continue;
      var Inherited_ := Ancestor + '.' + MethodName;
      if FDebugger.TryResolveSymbolVA(Inherited_, FuncVA) then begin
        DapLog(Format('  inherited method HIT "%s" (receiver class "%s")',
          [Inherited_, ClassName]));
        FullName  := Inherited_;
        ClassName := Ancestor;
        Break;
      end;
    end;
  end;

  if FuncVA = 0 then begin
    // Indexed-property fallback: `Cache.Level[0]` parses to a `Level`
    // method call with [0] as arg. If `Level` is actually a read-only
    // property whose getter is a different method name (e.g. GetLevel),
    // redirect through the class-member table: look up the property by
    // the requested member name, then dispatch on its GetterName.
    var Getter := '';
    if (not IsFreeProc) and (FDebugInfo <> nil) then begin
      var Members: TArray<TClassMember>;
      var GotMembers := FDebugInfo.GetClassMembers(ClassName, Members);
      DapLog(Format('IdxPropFB class="%s" method="%s" gotMembers=%s memberCount=%d',
        [ClassName, MethodName, BoolToStr(GotMembers, True), Length(Members)]));
      if GotMembers then begin
        // NB: do not log every member here. On real VCL classes the table
        // has hundreds of members and DapLog flushes per line, so the dump
        // alone cost seconds per hover/watch. Member-level detail can be
        // re-added behind a dedicated ultra-verbose switch if needed.
        for var I := 0 to High(Members) do
          if SameText(Members[I].Name, MethodName) and
             (Members[I].Kind = cmkProperty) then begin
            // Path A: TD32-derived demangled getter name (already populated).
            if Members[I].GetterName <> '' then begin
              Getter   := Members[I].GetterName;
              FullName := ClassName + '.' + Getter;
              if FDebugger.TryResolveSymbolVA(FullName, FuncVA) then begin
                DapLog(Format('  IdxPropFB pathA HIT FullName="%s"', [FullName]));
                Break;
              end;
              FullName := ClassName + '.' + MethodName;
            end else begin
              // Path A': TD32 sometimes loses an indexed property's getter name
              // (e.g. `property Level[i] read GetLevel` arrives with no getter).
              // Try the `Get<Name>` convention.
              FullName := ClassName + '.Get' + MethodName;
              if FDebugger.TryResolveSymbolVA(FullName, FuncVA) then begin
                DapLog(Format('  IdxPropFB pathA'' HIT FullName="%s"', [FullName]));
                Break;
              end;
              FullName := ClassName + '.' + MethodName;
            end;
            // Path B: RSM-style hash binding -- the property's GetterHash
            // matches another member's Hash. When that other member is a
            // method, dispatch through its Name (works for indexed
            // properties whose getter takes the index arguments).
            for var J := 0 to High(Members) do
              if (Members[J].Hash = Members[I].GetterHash) and
                 (Members[J].Kind = cmkMethod) and (Members[J].Name <> '') then begin
                Getter   := Members[J].Name;
                FullName := ClassName + '.' + Getter;
                if FDebugger.TryResolveSymbolVA(FullName, FuncVA) then begin
                  DapLog(Format('  IdxPropFB pathB HIT FullName="%s"', [FullName]));
                  Break;
                end;
                FullName := ClassName + '.' + MethodName;
              end;
            if FuncVA <> 0 then Break;
          end;
      end;
    end;
    // The getter of a property may itself be inherited, or abstract where the
    // property is declared and only implemented further down.
    if FuncVA = 0 then
      for var Candidate in ClassesToAsk do
        if (Getter <> '') and FDebugger.TryResolveSymbolVA(Candidate + '.' + Getter, FuncVA) then begin
          ClassName := Candidate;
          FullName  := Candidate + '.' + Getter;
          Break;
        end;
    if (FuncVA = 0) and (Getter <> '') then
      Exit(InvalidValue(Format('<%s.%s: its getter %s has no symbol in the loaded debug information>',
        [ClassName, MethodName, Getter])));
    if (FuncVA = 0) and not FDebugger.TryResolveSymbolVA(FullName, FuncVA) then
      Exit(InvalidValue(Format('<%s not found>', [FullName])));
  end;
  // The symbol tables find a method by its short name too. Without an object to
  // call it on, its Self would be whatever the first argument is.
  if IsFreeProc and IsMethodWithSelf(FuncVA) then
    Exit(InvalidValue(Format('<%s: not called, it is a method and there is no object to call it on>', [MethodName])));
  // A virtual or dynamic method runs its override, as the call in the source does.
  if (not IsFreeProc) and (not IsInPlace) and (not ForceClassMethod) and (not NonVirtual) then
    if not TryBindOverride(Base.RawValue, ClassName, FullName.Substring(FullName.LastIndexOf('.') + 1), FuncVA) then
      Exit(InvalidValue(Format(ABSTRACT_REFUSAL, [FullName])));

  // A bare name that is actually a DATA global (a unit `var`, e.g. SampleApp's
  // cross-binary `Globals` in libSharedFormsD29.bpl) must be READ, not invoked.
  // ResolveIdent tries the parameterless free-function call BEFORE the data
  // global lookup (so `Now` is invoked as `Now()`), but for a variable that is
  // wrong: TryResolveSymbolVA can resolve a same-named CODE symbol (a getter /
  // a tail match) whose address IS executable, so `AddressIsExecutable` alone
  // does not catch it -- the call then runs unrelated code and returns garbage
  // in RAX (a different value, hence a different runtime-VMT-guessed type, on
  // every step). Refuse the free-proc call when the name is a known data global
  // OR when the resolved target is not on an executable page; resolution then
  // falls through to EvaluateGlobalName, which reads the variable.
  if IsFreeProc and (FDebugInfo <> nil) then begin
    var GSymVar: TGlobalSymbol;
    if FDebugInfo.FindGlobal(MethodName, GSymVar) and (GSymVar.RVA <> 0) then
      Exit(InvalidValue(Format('<%s is a data global, not a procedure>', [MethodName])));
  end;
  if IsFreeProc and (not FDebugger.AddressIsExecutable(FuncVA)) then
    Exit(InvalidValue(Format('<%s is not a callable procedure>', [FullName])));
  if IsFreeProc and (FRtti <> nil) and FRtti.IsClassSymbol(FuncVA) then
    Exit(InvalidValue(Format('<%s is a class, not a procedure>', [FullName])));

  Declared := Default(TRoutineResult);
  if FDebugInfo <> nil then
    FDebugInfo.TryGetRoutineResult(FDebugger.VAToRva(FuncVA), Declared);
  if Declared.IsConstructor then
    Exit(InvalidValue(Format('<%s: not called, it is a constructor>', [FullName])));
  HaveBoundReturn   := TryGetReturnTypeFromResultLocal(FullName,
                        RetTypeName, RetKind, RetPointeeKind, Passing);
  // VCL/RTL getters (e.g. TApplication.GetExeName) have no locals in our debug
  // info, so the Result-local probe above misses and the return ABI would
  // default to RAX. A managed return (string/interface/...) is passed via a
  // hidden var-out slot; calling it without that slot makes the callee write
  // its Result to RDX=0 -> access violation -> the call aborts. When the caller
  // already knows the declared property type, use it: classify by name, then
  // fall back to the authoritative TD32 type kind for non-primitive names.
  // The DECLARED return type, when the caller provides it, is authoritative over
  // the Result-local probe. The property/method's declared type is ground truth
  // for the return ABI (RAX vs a hidden var-out slot vs XMM0), and the local
  // probe misses entirely for RTL/VCL getters with no debug info and can, in the
  // BPL scenario, classify a var-out Result local as the wrong kind.
  //
  // The kind is RESOLVED, never matched by name: TypeNameToKind consults the
  // debug-info type system for any name it does not know built-in, so it follows
  // `type NullableInteger = type variant` to TK_VARIANT, `TCaption = type string`
  // to a string kind, and a class or record name to TK_CLASS / TK_RECORD. Keying
  // on the literal name "Variant" would have missed every distinct alias.
  //
  // ReturnKindHint is the same member's kind resolved from its EXACT type id, so
  // it is immune to the first-wins ambiguity of two same-named types. It arbitrates
  // the class-vs-record-vs-set-vs-enum-vs-pointer question the name can get wrong.
  // But the id path CANNOT represent the managed families -- a Variant (TVarData),
  // a string, a dyn-array and an interface all look like a struct/pointer record by
  // CV kind -- so a managed name must WIN over the id hint, or a `: Variant` getter
  // would be dispatched as a by-value record (the old 258/TVarData-as-record bug).
  // Hence: name first for managed/variant kinds; the id hint arbitrates the rest
  // and fills in when the name cannot be classified.
  if ReturnTypeHint <> '' then begin
    var HintKind := TypeNameToKind(ReturnTypeHint);
    if not IsManagedReturnKind(HintKind) and (ReturnKindHint <> TK_UNKNOWN) then
      HintKind := ReturnKindHint;
    // A class the type tables do not describe still has a VMT with a symbol.
    var ClassVmt: UInt64;
    if (HintKind = TK_UNKNOWN) and FDebugger.TryResolveClassRef(ReturnTypeHint, ClassVmt) then
      HintKind := TK_CLASS;
    if HintKind <> TK_UNKNOWN then begin
      RetTypeName     := ReturnTypeHint;
      RetKind         := HintKind;
      HaveBoundReturn := True;
    end else if not HaveBoundReturn then
      // How a value comes back depends on what it is: called as if it were a
      // plain number, a function that returns a string or a record writes its
      // result through an argument nobody passed.
      Exit(InvalidValue(Format('<%s: not called, the loaded debug information does not describe the type it returns, %s>',
        [FullName, ReturnTypeHint])));
  end else if ReturnKindHint <> TK_UNKNOWN then begin
    // No declared name, but the member carried an id-resolved kind.
    RetKind         := ReturnKindHint;
    HaveBoundReturn := True;
  end;
  // Speculative bare-identifier free "call" (ResolveIdent's `Foo` = `Foo()`
  // convenience): only invoke when a return type could be BOUND, i.e. the symbol
  // is a genuine value-returning function. A bare unit name
  // (`frmSelezioneCompanyU`), a type, or a procedure also resolves to an
  // executable address, but synthetically invoking it runs code that may never
  // return to our INT3 trap -- the event pump then waits forever and FREEZES the
  // whole adapter (every later request, step-over included, queues behind the
  // single-threaded dispatch). Refuse it here; an explicit `Name(...)` call
  // (Speculative=False) is never gated, and a bare data global was already
  // handled above.
  if IsFreeProc and Speculative and (not HaveBoundReturn) then
    Exit(InvalidValue(Format('<%s is not a value-returning function>', [FullName])));
  // A free function that TAKES parameters must not be invoked with fewer
  // arguments than it declares: the synthetic call would read whatever garbage
  // is in the unset argument registers and return a plausible-but-wrong value.
  // The declared count comes from the function's LF_PROCEDURE signature, so we
  // refuse WITHOUT ever attempting the call (the bare `Foo` speculative form and
  // an explicit `Foo()` with too few args are both caught). A genuinely
  // parameterless function (count 0) is unaffected, so `Now` etc. still auto-call.
  // When the arity is unknown the call proceeds as before -- a strict improvement.
  if IsFreeProc and (FDebugInfo <> nil) then begin
    var DeclaredParamCount: Integer;
    if FDebugInfo.TryGetFreeFunctionParamCount(FullName, DeclaredParamCount) and
       (DeclaredParamCount > Length(Args)) then
      Exit(InvalidValue(Format('<%s requires %d argument(s)>',
        [FullName, DeclaredParamCount])));
  end;
  TakeTheDeclaredResult;
  if Declared.Passing <> rpUnknown then
    Passing := Declared.Passing
  else if HaveBoundReturn and (Passing = rpUnknown) then
    Passing := PassingOfTheBoundType;
  UnknownResult := not HaveBoundReturn;
  // A hidden result pointer goes before the arguments or after them, never where
  // an argument is: a routine that wants one and does not get it writes its
  // result through an argument.
  if (Passing = rpUnknown) and (HaveBoundReturn or (Args <> nil)) then
    Exit(InvalidValue(Format('<%s: not called, the loaded debug information does not say %s>',
      [FullName, WhatIsNotSaid])));
  if UnknownResult and (Passing = rpHiddenPointer) then
    Exit(InvalidValue(Format('<%s: not called, the loaded debug information does not describe the type it returns>',
      [FullName])));
  WantsFloatReturn   := False;
  WantsStringReturn  := False;
  WantsVariantReturn := False;
  WantsRecordReturn  := False;
  RetRecSize         := 0;
  WantsSetReturn     := False;
  RetSetSize         := 0;
  AggregateInRegister := False;
  if HaveBoundReturn then begin
    case RetKind of
      TK_FLOAT:
        WantsFloatReturn := CurrencyReturnsWithFloats or
                            not SameText(RetTypeName, 'Currency');
      TK_SET: begin
        // In the register it is an ordinal, decoded from RawValue; else the slot
        // has it by value. Size from the exact id when available, else by name.
        RetSetSize := ReturnSizeHint;
        if RetSetSize <= 0 then
          FDebugInfo.GetTypeSize(RetTypeName, RetSetSize);
        WantsSetReturn := Passing = rpHiddenPointer;
      end;
      TK_VARIANT:
        // Returned through the var-out slot like a string, but the slot holds a
        // 16/24-byte TVarData by value, decoded below - not a data pointer.
        WantsVariantReturn := True;
      TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY, TK_INTERFACE:
        // Interfaces and dynamic arrays are managed: a function returning one
        // uses the hidden var-out slot (RDX for methods), and the slot holds a
        // data/reference POINTER, read as 8 bytes like a string return.
        WantsStringReturn := True;
      TK_RECORD, TK_MRECORD, TK_ARRAY: begin
        // In the slot BY VALUE, or packed in the register: either way Address is
        // pointed at the slot so its fields can be read. Size from the exact id
        // (ReturnSizeHint) when available; the name table otherwise.
        RetRecSize := ReturnSizeHint;
        if RetRecSize <= 0 then
          FDebugInfo.GetTypeSize(RetTypeName, RetRecSize);
        WantsRecordReturn   := Passing = rpHiddenPointer;
        AggregateInRegister := not WantsRecordReturn;
      end;
      TK_STRING, TK_METHOD, TK_UNKNOWN:
        // A short string and a method pointer are written to the slot by value,
        // and what a type without a kind is can be said of its bytes only.
        WantsRecordReturn := Passing = rpHiddenPointer;
    else
      // A type only the pointer spelling is known of: TD32 types a managed
      // dynamic-array Result as `^Element`. One that comes back in the register
      // is a real pointer.
      WantsStringReturn := Passing = rpHiddenPointer;
    end;
  end;

  // Build the call frame. Self is the first argument in RCX for methods;
  // free procedures skip it. For a class method, Self is the class reference
  // (VMT) rather than an instance pointer.
  SetLength(Vals, 0);
  SetLength(Kinds, 0);
  if ForceClassMethod then begin
    var IgnoredCount: Integer;
    PassesSelf := TakesSelf(ClassName, MethodName, True, IgnoredCount);
  end;
  if PassesSelf then begin
    if ForceClassMethod then
      Vals := Vals + [ClassRefSelf]
    else if IsInPlace then
      Vals := Vals + [Base.Address]
    else
      Vals := Vals + [Base.RawValue];
    Kinds := Kinds + [sakOrdinal];   // Self / class reference: a pointer
  end;

  // For a var-out return the callee is handed a hidden pointer to write its
  // result through. A Variant needs the whole 24-byte TVarData zeroed, not just
  // 8 bytes, so a field the getter leaves untouched cannot read as stale
  // VType/data.
  Slot := 0;
  if WantsStringReturn or WantsVariantReturn or WantsRecordReturn or WantsSetReturn or
     (UnknownResult and (Passing = rpUnknown)) then begin
    if UnknownResult then
      Slot := FDebugger.GetRemoteScratchSlot(256)
    else if WantsVariantReturn then
      Slot := FDebugger.GetRemoteScratchSlot(24)
    else if WantsRecordReturn then
      Slot := FDebugger.GetRemoteScratchSlot(NativeUInt(Max(RetRecSize, 16)))
    else if WantsSetReturn then
      Slot := FDebugger.GetRemoteScratchSlot(NativeUInt(Max(RetSetSize, 16)))
    else
      Slot := FDebugger.GetRemoteScratchSlot(8);
    if Slot = 0 then
      Exit(InvalidValue('<method scratch alloc failed>'));
  end;

  // WHERE that hidden pointer goes is the ABI's business, and the two targets
  // disagree: on Win64 it follows Self (RDX for a method, RCX for a free proc),
  // on Win32 it is the LAST parameter, after every declared argument. Placing
  // it second unconditionally was right only by accident for a function taking
  // NO arguments -- Self, @Result lands in EAX, EDX either way. With one
  // argument it put @Result in EDX and the argument in ECX, so `W.Greet(x)`
  // made the callee write its result string through the address of the
  // argument's character data and the call aborted, on Win32 only.
  var SlotGoesLast := FDebugger.TargetLayout.HiddenResultParamIsLast;
  if (Slot <> 0) and not SlotGoesLast then begin
    Vals  := Vals  + [Slot];
    Kinds := Kinds + [sakOrdinal];   // hidden var-out slot: a pointer
  end;

  // Marshall user args. The KIND, not merely "is it a float", because the two
  // architectures need different things from it: x64 uses it only to choose the
  // register file, x86 to decide whether the argument competes for a register
  // slot at all and how many stack bytes it occupies.
  var Declaration: TArray<TMethodParam>;
  var DeclaresSelf: Boolean;
  if (Args = nil) or IsFreeProc or
     not FDebugInfo.TryGetMethodParams(ClassName, MethodName, Declaration, DeclaresSelf) or
     (Length(Declaration) <> Length(Args)) then
    Declaration := nil;
  for var I := 0 to High(Args) do begin
    var Arg := Args[I];
    if Declaration <> nil then
      Arg := AsParameter(Arg, Declaration[I].TypeName);
    Vals  := Vals  + [Arg.RawValue];
    Kinds := Kinds + [SyntheticArgKindOf(Arg)];
  end;

  if (Slot <> 0) and SlotGoesLast then begin
    Vals  := Vals  + [Slot];
    Kinds := Kinds + [sakOrdinal];
  end;

  if not FDebugger.RunMethodCall(FuncVA, Vals, Kinds, Rax, Xmm0) then begin
    // Name the exception when the debuggee raised one. `<method invocation
    // failed>` on its own tells the user only what they can already see -- that
    // the watch went red -- while the interesting part (an EAccessViolation, a
    // "Cannot open database" from a getter) was known at the abort site and
    // thrown away.
    var Why := FDebugger.LastSyntheticCallError;
    if Why <> '' then
      Exit(InvalidValue(Format('<%s raised %s>', [MethodName, Why])));
    Exit(InvalidValue('<method invocation failed>'));
  end;

  // The call handed the debuggee's RTL a reference it now owes a release for.
  // Only for a return type known for certain (HaveBoundReturn): finalizing a
  // value with the wrong routine corrupts the debuggee's heap.
  if UnknownResult then
    Exit(ResultWithoutAType(Rax, Slot));
  var ResultKind: TCallResultKind;
  if HaveBoundReturn and (WantsStringReturn or WantsVariantReturn) and
     TryCallResultKind(RetKind, ResultKind) then
    FDebugger.RetainCallResult(FuncVA, ResultKind, Slot)
  else if HaveBoundReturn and WantsStringReturn and RetTypeName.StartsWith('^') and
          (RetPointeeKind <> TK_DYNARRAY) and SlotHoldsInterfaceReference(Slot) then
    FDebugger.RetainCallResult(FuncVA, crkInterface, Slot);

  if WantsFloatReturn then begin
    Result.TypeHint := RetTypeName;
    Result.RawValue := NormaliseFloatReturn(Xmm0, Result.TypeHint);
    Result.Size     := 8;
  end else if WantsVariantReturn then begin
    // The slot IS the TVarData (by value). Point Address at it and leave
    // RawValue 0; the value formatter's FormatVariantAt decodes VType + data.
    // Reading 8 bytes as a pointer here is the bug that surfaced 258 (the
    // varUString VType word) for a Variant-returning default property.
    Result.TypeHint := 'Variant';
    Result.Address  := Slot;
    Result.RawValue := 0;
    Result.Size     := 24;
  end else if WantsRecordReturn then begin
    // The slot IS the record (by value). Address at the slot lets the record
    // field resolver read fields at slot + offset; RawValue stays 0 so nothing
    // reinterprets the first bytes as a pointer.
    Result.TypeHint := RetTypeName;
    Result.Address  := Slot;
    Result.RawValue := 0;
    Result.Size     := RetRecSize;
  end else if WantsSetReturn then begin
    // The slot holds the set by value; Address lets DecodeSetMembers read the
    // full declared width.
    Result.TypeHint := RetTypeName;
    Result.Address  := Slot;
    Result.RawValue := 0;
    Result.Size     := RetSetSize;
  end else if WantsStringReturn then begin
    Result.TypeHint := RetTypeName;
    // TD32 types a var-out string Result as `^string` / `^AnsiString` / ... The
    // slot holds the string DATA pointer, so present it as the string type (not
    // a `^` pointer) so the value formatter reads characters, not an address.
    // (A var-out dyn-array stays `^Element` -- handled by the array logic.)
    if Result.TypeHint.StartsWith('^', True) and
       IsStringTypeHint(Copy(Result.TypeHint, 2, MaxInt)) then
      Result.TypeHint := Copy(Result.TypeHint, 2, MaxInt);
    Result.Size     := 8;
    // Keep the declared id: this branch also carries a returned DYNAMIC ARRAY,
    // and indexing it must be bound-checked from the type, not from whatever
    // precedes the data pointer.
    Result.ValueKind   := RetPointeeKind;
    // The slot holds a POINTER -- to string data, to a dynamic array, to an
    // interface -- so read exactly one pointer. Reading eight bytes folds the
    // next scratch word into the high half on a 32-bit target; that has been
    // harmless only because the scratch happens to be zeroed there.
    Result.RawValue := 0;
    if not FDebugger.ReadProcessMemoryAt(Slot, @Result.RawValue,
             FDebugger.TargetLayout.PointerSize) then
      Exit(InvalidValue('<string result deref failed>'));
  end else begin
    Result.TypeHint := RetTypeName;
    Result.RawValue := Rax;
    Result.Size     := 8;
    // On x86 the result is EDX:EAX, and EDX is part of it for a 64-bit type
    // only: else it is whatever the routine left there.
    if (FDebugger.TargetLayout.PointerSize = 4) and (RetKind <> TK_INT64) then
      Result.RawValue := Rax and $FFFFFFFF;
    // The packed bytes get a home in memory, so that the fields can be read. A
    // type without a kind may be a record or not: it has both, as a local has.
    if AggregateInRegister or ((RetKind = TK_UNKNOWN) and not ((FRtti <> nil) and FRtti.IsClassInstance(Rax))) then begin
      Slot := FDebugger.GetRemoteScratchSlot(16);
      if (Slot = 0) or not FDebugger.WriteMemoryAt(Slot, @Rax, FDebugger.TargetLayout.PointerSize) then
        Exit(InvalidValue('<method scratch alloc failed>'));
      Result.Address := Slot;
      Result.Size    := RetRecSize;
      if AggregateInRegister then
        Result.RawValue := 0;
    end;
  end;
  Result.IsValid := True;
end;

// `TClassName.Member[(args)]` on a bare class reference. Resolves the member
// against the in-scope class (the qualified `ClassName.Member` symbol is scoped
// to the frame's `uses` by TryResolveSymbolVA, so a same-named class in another
// unit is not picked). Currently supports class methods / class functions; the
// class const / class var forms fall through to "not found" for now.
//
// Self for the call is the class reference (TClass = the VMT), resolved scoped
// to the frame's uses. A class function that does not dereference Self works
// even when the VMT is unresolved (Self=0). One that touches Self/class vars
// without a resolvable VMT fails gracefully via the synthetic-call abort.
function TExprEvaluator.ApplyClassRefMember(const ClassName, Member: string;
  const Args: TArray<TExprValue>): TExprValue;
var
  SelfVmt: UInt64;
begin
  SelfVmt := 0;
  FDebugger.TryResolveClassRef(ClassName, SelfVmt);
  Result := ApplyMethodCall(Default(TExprValue), Member, Args, ClassName, '',
              SelfVmt, True);
end;

// Dot-field access on a class instance. Resolution order:
//   1. Class property whose name matches Field (via TPropInfo RTTI). The
//      property's GetProc encoding tells us how to resolve the value:
//        akField   -> read at instance + offset.
//        akStatic  -> invoke the function at GetValue (a direct VA).
//        akVirtual -> resolve the function via instance's VMT slot at offset.
//   2. Direct field name (e.g. `TheWidget.FName`) via extended RTTI field
//      table.
//   3. Qualified-name lookup (e.g. `ComputeNested.X`) for nested-proc
//      parent locals -- handled by `EvaluateName`.
function TExprEvaluator.ApplyDot(const Base: TExprValue; const Field: string): TExprValue;
type
  TAccessorLookup = reference to function(const Accepts: TFunc<TClassMember, Boolean>;
    out Accessor: TClassMember): Boolean;

  // Returns the storage size for a primitive Delphi type identified by its
  // TypeKind plus optional TypeName. Strings, classes and dynamic arrays are
  // pointer-sized handles, so their width follows the TARGET, not the host.
  function SizeForKind(K: Byte; const Name: string): Integer;
  begin
    case K of
      TK_SET: begin
        // A set is 1..32 bytes. Resolve the declared width so a >8-byte set
        // (e.g. `set of AnsiChar`) is not read as a single byte, dropping every
        // member past bit 7. GetTypeSize is authoritative; fall back to 1.
        var SetSz: Integer;
        if (FDebugInfo <> nil) and FDebugInfo.GetTypeSize(Name, SetSz) and (SetSz > 0) then
          Exit(SetSz);
        Exit(1);
      end;
      TK_CHAR, TK_ENUM, TK_WCHAR:
        // Enum size depends on declaration; default to 1 byte (most common).
        if SameText(Name, 'WideChar') then Exit(2) else Exit(1);
      TK_INTEGER, TK_FLOAT:
        if SameText(Name, 'Single') then Exit(4)
        else if SameText(Name, 'Double') or SameText(Name, 'Extended') then Exit(8)
        else Exit(4);   // SmallInt/Word also 2; conservative -- caller knows
      TK_INT64: Exit(8);
      TK_STRING: Exit(1);   // ShortString first byte = length (caller-specific)
      TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY, TK_CLASS,
      TK_INTERFACE, TK_POINTER, TK_PROCEDURE, TK_VARIANT:
        Exit(FDebugger.TargetLayout.PointerSize);
    else
      Exit(PrimTypeSize(Name));
    end;
  end;

  function ReadFieldValue(const F: TRttiFieldInfo): TExprValue;
  var
    Raw:  UInt64;
    Size: Integer;
  begin
    Result := Default(TExprValue);
    Result.TypeHint     := F.TypeName;
    Result.Origin       := F.Name;
    Result.Address      := F.FieldAddr;
    Result.TypeInfoAddr := F.TypeInfoAddr;
    Size := PrimTypeSize(F.TypeName);
    Result.Size    := Size;
    Raw := 0;
    if FDebugger.ReadProcessMemoryAt(F.FieldAddr, @Raw, Min(Size, 8)) then begin
      Result.RawValue := Raw;
      Result.IsValid  := True;
    end else
      Result := InvalidValue(Format('<read failed @ 0x%x>', [F.FieldAddr]));
  end;

  // Reads the value of a field-backed property given its byte offset within
  // the instance.
  function ReadFieldBackedProp(ObjAddr: UInt64; FieldOffset: UInt64;
    const P: TRttiPropInfo): TExprValue;
  var
    Raw:  UInt64;
    Size: Integer;
  begin
    Result := Default(TExprValue);
    Result.TypeHint     := P.PropTypeName;
    Result.Address      := ObjAddr + FieldOffset;
    Result.TypeInfoAddr := P.PropTypeInfoAddr;
    Size := SizeForKind(P.PropTypeKind, P.PropTypeName);
    Result.Size    := Size;
    if ReadValueAt(Result.Address, P.PropTypeName, Size, Raw) then begin
      Result.RawValue := Raw;
      Result.IsValid  := True;
    end else
      Result := InvalidValue(Format('<read failed @ 0x%x>', [Result.Address]));
  end;

  // Invokes a static- or virtual-method-backed property getter. Currently
  // handles return types that come back in RAX (Integer, Boolean, Enum,
  // Int64, pointer-sized handles). String/record/Float returns are not yet
  // wired through and will report a typed error.
  // Returns True if the property's return type is delivered via Win64's
  // hidden var-out result parameter (caller allocates the result slot,
  // passes its pointer as the first arg; the real first user arg --
  // `Self` for a method getter -- shifts to RDX).
  function ReturnsViaVarOut(const P: TRttiPropInfo): Boolean;
  begin
    case P.PropTypeKind of
      TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY,
      TK_VARIANT, TK_RECORD, TK_MRECORD: Exit(True);
      TK_SET: begin
        // A set that fits comes back in the register like an ordinal; any other
        // is returned through the hidden result pointer, and dispatching it
        // through the register would leave the callee writing through garbage.
        var SetSz: Integer := 0;
        Exit(FDebugInfo.GetTypeSize(P.PropTypeName, SetSz) and
             not FitsAResultRegister(SetSz, FDebugger.TargetLayout.PointerSize = 8));
      end;
    else
      Exit(False);
    end;
  end;

  function InvokeGetter(FuncVA, ObjAddr: UInt64;
    const P: TRttiPropInfo): TExprValue;
  var
    Rax, Xmm0: UInt64;
    UsesXmm0:  Boolean;
    Slot:      UInt64;
    SlotSize:  Integer;
  begin
    Result := Default(TExprValue);

    if ReturnsViaVarOut(P) then begin
      // Decide the result-slot size so the callee doesn't write past the
      // page. 16 bytes for a TVarData; up to 256 bytes for records (covers
      // the common cases without parsing the TypeInfo size yet); 8 bytes
      // for managed pointer-sized handles (strings, dyn-arrays).
      case P.PropTypeKind of
        // SizeOf(TVarData) in the target: 16 on x86, 24 on x64. A fixed 16
        // left the last 8 bytes of a Win64 result unzeroed.
        TK_VARIANT:               SlotSize := 8 + 2 * FDebugger.TargetLayout.PointerSize;
        TK_RECORD, TK_MRECORD:    SlotSize := 256;
        TK_SET: begin
          SlotSize := 0;
          FDebugInfo.GetTypeSize(P.PropTypeName, SlotSize);
          if SlotSize < 1 then SlotSize := 32;
        end;
      else
        SlotSize := 8;
      end;
      Slot := FDebugger.GetRemoteScratchSlot(SlotSize);
      if Slot = 0 then
        Exit(InvalidValue('<getter scratch alloc failed>'));
      // Delphi Win64 ABI for functions returning a managed/record result:
      // RCX = Self, RDX = hidden result-slot pointer. (Counter-intuitive vs
      // pure MS x64 ABI; Delphi keeps Self in the first integer register.)
      // Positional: Self first, hidden result-slot pointer second. On x64 those
      // land in RCX and RDX; naming them that way here would bake in an ABI
      // this call deliberately does not know about.
      if not FDebugger.RunRemoteCallEx(FuncVA, ObjAddr, Slot, 0, 0, Rax, Xmm0) then
        Exit(InvalidValue('<getter invocation failed>'));
      // Owed a release once the stop ends -- see the sibling in ApplyMethodCall.
      // The kind comes from the property's RTTI, so it is never a guess.
      var ResultKind: TCallResultKind;
      if TryCallResultKind(P.PropTypeKind, ResultKind) then
        FDebugger.RetainCallResult(FuncVA, ResultKind, Slot);
      Result.TypeHint     := P.PropTypeName;
      Result.TypeInfoAddr := P.PropTypeInfoAddr;
      Result.Address      := Slot;
      Result.Size         := SlotSize;
      Result.IsValid      := True;
      // For string-like and dyn-array results, the slot now holds a pointer
      // to the actual data. Lift it into RawValue so the existing local-var
      // string / dyn-array formatters keep working unchanged.
      case P.PropTypeKind of
        TK_LSTRING, TK_USTRING, TK_WSTRING, TK_DYNARRAY: begin
          // One POINTER, at the target's width -- see the sibling read in
          // ApplyMethodCall.
          Result.RawValue := 0;
          if not FDebugger.ReadProcessMemoryAt(Slot, @Result.RawValue,
                   FDebugger.TargetLayout.PointerSize) then
            Exit(InvalidValue('<getter result deref failed>'));
        end;
        TK_RECORD, TK_MRECORD: begin
          // Decide by the DECLARED size, not by probing the slot. A record that
          // fits (and is not managed) is returned PACKED IN THE REGISTER; the callee
          // never touches the slot. Write those bytes into the slot so the value
          // has a memory home and its fields can be read at slot + offset -
          // exactly like the larger records that arrive in the slot directly.
          // Keeping TypeHint = the record type is what lets `.X` resolve; the
          // old 'Cardinal'/'Double' reinterpret dropped fields / showed garbage.
          var RecSz: Integer := 0;
          FDebugInfo.GetTypeSize(P.PropTypeName, RecSz);
          if (P.PropTypeKind = TK_RECORD) and FitsAResultRegister(RecSz, FDebugger.TargetLayout.PointerSize = 8) then
            FDebugger.WriteMemoryAt(Slot, @Rax, RecSz);
          Result.TypeHint := P.PropTypeName;
          Result.Address  := Slot;
          Result.RawValue := 0;
          if RecSz > 0 then
            Result.Size := RecSz;
        end;
        TK_SET: begin
          // A >8-byte set lives in the slot by value; Address at the slot lets
          // DecodeSetMembers read the full width. (<= 8-byte sets take the RAX
          // path below, not this branch.)
          Result.TypeHint := P.PropTypeName;
          Result.Address  := Slot;
          Result.RawValue := 0;
        end;
        // TK_VARIANT -- leave RawValue=0; FormatVariantAt reads via Address.
      end;
      Exit;
    end;

    UsesXmm0 := False;
    // Return-class dispatch for non var-out returns:
    //   Integer/ordinal/pointer/class/interface (<=8 bytes) -> integer register.
    //   Single/Double/Extended/TDateTime -> the float slot.
    //   Currency is TK_FLOAT but on Win64 it is ABI-wise a scaled Int64 in RAX.
    // On a target whose floats come back on the x87 stack, Currency travels
    // with them instead -- that rule is the target's, not a constant, which is
    // why it is asked rather than assumed.
    case P.PropTypeKind of
      TK_INTEGER, TK_INT64, TK_ENUM, TK_CHAR, TK_WCHAR, TK_SET, TK_CLASS,
      TK_INTERFACE, TK_POINTER: ;
      TK_FLOAT:
        UsesXmm0 := CurrencyReturnsWithFloats or
                    not SameText(P.PropTypeName, 'Currency');
    else
      Exit(InvalidValue(Format('<getter for "%s" returns %s -- not yet supported>',
        [P.Name, P.PropTypeName])));
    end;
    if not FDebugger.RunRemoteCallEx(FuncVA, ObjAddr, 0, 0, 0, Rax, Xmm0) then
      Exit(InvalidValue('<getter invocation failed>'));
    Result.TypeHint     := P.PropTypeName;
    Result.TypeInfoAddr := P.PropTypeInfoAddr;
    if UsesXmm0 then
      Result.RawValue := NormaliseFloatReturn(Xmm0, P.PropTypeName)
    else
      Result.RawValue := Rax;
    Result.Size    := SizeForKind(P.PropTypeKind, P.PropTypeName);
    Result.IsValid := True;
  end;

  function ResolveProperty(ObjAddr: UInt64; const P: TRttiPropInfo): TExprValue;
  var
    VmtAddr, FuncVA: UInt64;
  begin
    if not P.HasGetter then
      Exit(InvalidValue(Format('<property %s has no read accessor>', [P.Name])));
    // A getter the user DENIED is refused even here, where calls are allowed --
    // the one deliberate exception to "you typed it, so you consented". Keyed
    // by the object's runtime class + the property name, the same spelling the
    // deny was written with. Field-backed accessors never reach this, so a deny
    // never blocks a plain read.
    if (P.GetKind <> akField) and Assigned(FCallVetoed) and (FRtti <> nil) then begin
      var Cls := FRtti.GetInstanceClassName(ObjAddr);
      if (Cls <> '') and FCallVetoed(LowerCase(Cls + '.' + P.Name)) then
        Exit(InvalidValue(Format('<%s.%s: denied in the safelist>', [Cls, P.Name])));
    end;
    case P.GetKind of
      akField:
        Exit(ReadFieldBackedProp(ObjAddr, P.GetValue, P));
      akStatic:
        Exit(InvokeGetter(P.GetValue, ObjAddr, P));
      akVirtual: begin
        // VMT slot offset; resolve through the instance's actual VMT. Both the
        // object's VMT pointer and the slot inside it are one TARGET pointer
        // wide -- reading 8 on a 32-bit target splices the adjacent slot in and
        // the call would be dispatched to a nonsense address.
        var PtrSize := FDebugger.TargetLayout.PointerSize;
        VmtAddr := 0;
        FuncVA  := 0;
        if not FDebugger.ReadProcessMemoryAt(ObjAddr, @VmtAddr, PtrSize) then
          Exit(InvalidValue('<vmt read failed>'));
        if not FDebugger.ReadProcessMemoryAt(VmtAddr + P.GetValue, @FuncVA, PtrSize) then
          Exit(InvalidValue('<vmt slot read failed>'));
        Exit(InvokeGetter(FuncVA, ObjAddr, P));
      end;
    end;
    Result := InvalidValue('<unknown property accessor kind>');
  end;

  function ResolveRsmField(ObjAddr: UInt64; const M: TClassMember): TExprValue;
  var
    Raw:  UInt64;
    Size: Integer;
  begin
    Result := Default(TExprValue);
    Result.TypeHint := M.TypeName;
    Result.Origin   := M.Name;
    // The member's resolved kind travels with the value. It is what separates a
    // flattened dynamic array from a genuine typed pointer -- both spelled `^T`
    // -- and dropping it made `MRec.Tags` evaluate to a bare address while
    // EXPANDING the same field rendered `[4, 5, 6]`.
    Result.ValueKind := M.TypeKind;
    Size := PrimTypeSize(Result.TypeHint);
    if Size = 0 then Size := 8;
    Result.Address := ObjAddr + UInt64(M.FieldOffset);
    Result.Size    := Size;
    if ReadValueAt(Result.Address, Result.TypeHint, Size, Raw) then begin
      Result.RawValue := Raw;
      Result.IsValid  := True;
    end else
      Result := InvalidValue(Format('<read failed @ 0x%x>', [Result.Address]));
  end;

  // Synthesize a TRttiPropInfo from a RSM property + its bound method, then
  // delegate to the existing InvokeGetter -- keeps return-class dispatch
  // (RAX / XMM0 / hidden var-out) consistent with the TPropInfo path.
  function ResolveRsmMethodProp(ObjAddr: UInt64;
    const PropMember, MethodMember: TClassMember; const ClassName: string): TExprValue;
  var
    P:      TRttiPropInfo;
    FuncVA: UInt64;
  begin
    // Without a resolved return type we cannot pick the getter's calling
    // convention (RAX vs XMM0 vs a hidden var-out slot for a managed result).
    // Guessing 'Pointer' for what is actually a managed return (dyn-array /
    // string / Variant / large record) sets up a malformed synthetic call:
    // the callee never returns to the trap, WaitForDebugEvent blocks forever
    // and the whole adapter hangs. Refuse the call and report unknown instead.
    if PropMember.TypeName = '' then
      Exit(InvalidValue(Format('<%s: getter return type unknown>',
        [PropMember.Name])));
    P := Default(TRttiPropInfo);
    P.Name         := PropMember.Name;
    P.HasGetter    := True;
    P.GetKind      := akStatic;
    P.PropTypeName := PropMember.TypeName;
    P.PropTypeKind := TypeNameToKind(P.PropTypeName);
    if IsStoredInPlace(Base) then begin
      var FullName, Refusal: string;
      var PassesSelf: Boolean;
      if not TryBindInPlaceMethod(Base, ClassName, MethodMember.Name, 0, False, FullName, FuncVA, PassesSelf, Refusal) then
        Exit(InvalidValue(Refusal));
      if not PassesSelf then
        Exit(InvalidValue(Format('<%s: not called, it is a class property>', [PropMember.Name])));
    end
    else if not FDebugger.TryResolveSymbolVA(ClassName + '.' + MethodMember.Name, FuncVA) then
      Exit(InvalidValue(Format('<getter %s.%s not in MAP>', [ClassName, MethodMember.Name])))
    else if IsInstance(Base) and not TryBindOverride(ObjAddr, ClassName, MethodMember.Name, FuncVA) then
      Exit(InvalidValue(Format(ABSTRACT_REFUSAL, [ClassName + '.' + MethodMember.Name])));
    P.GetValue := FuncVA;
    Result := InvokeGetter(FuncVA, ObjAddr, P);
  end;

  // Reads a member the debug information describes: a field, or a property
  // through whatever its record names. FindAccessor looks up the field or the
  // method a property is bound to.
  function ResolveDebugMember(ObjAddr: UInt64; const M: TClassMember; const DeclClass: string;
    const FindAccessor: TAccessorLookup): TExprValue;
  begin
    if M.Kind = cmkField then
      Exit(ResolveRsmField(ObjAddr, M));

    // TD32 names a method getter explicitly. It leaves member hashes 0 and
    // FieldOffset 0 for those, so the name comes first.
    // The id-resolved return kind/size choose the getter's ABI; the return type
    // NAME two same-named types would share.
    if M.GetterName <> '' then
      Result := ApplyMethodCall(Base, M.GetterName, [], DeclClass, M.TypeName, 0, False, False,
                  M.TypeKind, M.TypeSize, GetterAddressByLinkName(M))
    else begin
      var Accessor: TClassMember;
      // RSM: bound by a NON-ZERO getter hash to a field or a method.
      var GetterHash := M.GetterHash;
      var IsBoundByHash := (GetterHash <> 0) and FindAccessor(
        function(Candidate: TClassMember): Boolean
        begin
          Result := (Candidate.Hash = GetterHash) and (Candidate.Kind in [cmkField, cmkMethod]);
        end, Accessor);
      if IsBoundByHash and (Accessor.Kind = cmkMethod) then begin
        var AccessorClass := Accessor.DeclClass;
        if AccessorClass = '' then
          AccessorClass := DeclClass;
        Exit(ResolveRsmMethodProp(ObjAddr, M, Accessor, AccessorClass));
      end;
      var FieldName := 'F' + M.Name;
      if IsBoundByHash then
        Result := ResolveRsmField(ObjAddr, Accessor)
      else if M.ReadsField or (M.FieldOffset > 0) then begin
        // Field-backed property carrying the field's byte offset itself.
        Accessor := M;
        Accessor.Kind := cmkField;
        Result := ResolveRsmField(ObjAddr, Accessor);
      end
      // `read FName`: TD32 sometimes loses the offset AND the getter (measured on
      // Exception.Message, which is backed by FMessage).
      else if FindAccessor(
        function(Candidate: TClassMember): Boolean
        begin
          Result := (Candidate.Kind = cmkField) and SameText(Candidate.Name, FieldName);
        end, Accessor) then
        Result := ResolveRsmField(ObjAddr, Accessor)
      else
        Exit(InvalidValue(Format('<%s.%s: the loaded debug information does not say how this property is read>',
          [DeclClass, M.Name])));
    end;
    // The getter's own outcome, value or specific error, is the answer.
    if Result.IsValid and (M.TypeName <> '') then
      Result.TypeHint := M.TypeName;
    if Result.IsValid and (M.TypeKind = TK_DYNARRAY) then
      Result.ValueKind := TK_DYNARRAY;
  end;

  // A member of a live object. True when a class of the object declares Field,
  // whether or not it could be read: V then carries the value or the reason.
  function TryResolveOnInstance(out V: TExprValue): Boolean;
  begin
    V := Default(TExprValue);
    var Members := MembersOf(Base);
    var Found: TInstanceMember;
    var HasMember := Members.TryFind(Field, Base.TypeHint, Found);
    // A method declared nearer than the field or property hides it, and named
    // without parentheses it is a call. One that takes arguments must not be
    // called without them.
    if FDebugInfo <> nil then begin
      var Order := Members.SearchOrder(Base.TypeHint);
      for var Distance := 0 to High(Order) do begin
        if HasMember and (Distance >= Found.Distance) then
          Break;
        var ClassName := Members.Levels[Order[Distance]].Name;
        var Params: TArray<TMethodParam>;
        var HasSelf: Boolean;
        if not FDebugInfo.TryGetMethodParams(ClassName, Field, Params, HasSelf) then
          Continue;
        if Length(Params) = 0 then
          V := ApplyMethodCall(Base, Field, [], ClassName)
        else
          V := InvalidValue(Format('<%s.%s requires %d argument(s)>', [ClassName, Field, Length(Params)]));
        Exit(True);
      end;
    end;
    if not HasMember then
      Exit(False);

    case Found.Source of
      msRttiProperty: V := ResolveProperty(Base.RawValue, Found.Prop);
      msRttiField:    V := ReadFieldValue(Found.Field);
      msDebugInfo:
        V := ResolveDebugMember(Base.RawValue, Found.Member, Found.DeclClass,
          function(const Accepts: TFunc<TClassMember, Boolean>; out Accessor: TClassMember): Boolean
          begin
            var Bound: TInstanceMember;
            Result   := Members.TryFindDeclared(Found.Level, Accepts, Bound);
            Accessor := Bound.Member;
          end);
    end;
    Result := True;
  end;

  // A member of a record, or of a class value whose VMT is not recognisable:
  // only the declared type says what is there.
  function TryResolveByDeclaredType(out V: TExprValue): Boolean;

    function DescribesMethodOf(const TypeName: string): Boolean;
    begin
      var Info: TInPlaceMethod;
      Result := FDebugInfo.TryGetInPlaceMethod(TypeName, Field, Info);
    end;

    // No class has a field there: it is where the VMT is.
    function StartsWithAField(const Members: TArray<TClassMember>): Boolean;
    begin
      for var M in Members do
        if (M.Kind = cmkField) and (M.FieldOffset = 0) then
          Exit(True);
      Result := False;
    end;

  begin
    Result := False;
    V      := Default(TExprValue);
    if (FDebugInfo = nil) or (Base.TypeHint = '') then
      Exit;
    var Members: TArray<TClassMember>;
    var IsReference := FDebugInfo.LookupTypeKind(Base.TypeHint) = TK_CLASS;
    if IsReference and (Base.RawValue < 65536) then begin
      V := InvalidValue(Format('<%s: the %s is nil>', [Field, Base.TypeHint]));
      Exit(True);
    end;
    if IsReference and (FRtti <> nil) and not FRtti.IsClassInstance(Base.RawValue) then begin
      // TD32 has interfaces under the class leaf: step 5 finds the object.
      var Implementor: UInt64;
      var ImplClass: string;
      if TryObjectBehindInterface(Base.RawValue, Implementor, ImplClass) then
        Exit;
      V := InvalidValue(Format('<%s: the %s does not refer to an object: not created yet, or freed>', [Field, Base.TypeHint]));
      Exit(True);
    end;
    if not FDebugInfo.GetClassMembers(Base.TypeHint, Members) then begin
      if not IsStoredInPlace(Base) or DescribesMethodOf(Base.TypeHint) then
        Exit;
      V := InvalidValue(Format('<%s: the loaded debug information does not describe the members of %s>', [Field, Base.TypeHint]));
      Exit(True);
    end;
    // The bytes of a record are AT its address; a class variable holds the
    // address of the object. Adding a record's member offset to its first eight
    // bytes read `floatBits + 0` for the X of a TPoint3D.
    var ObjAddr := Base.Address;
    if IsReference then
      ObjAddr := Base.RawValue
    else if not IsStoredInPlace(Base) and not StartsWithAField(Members) then begin
      V := InvalidValue(Format('<%s: the loaded debug information does not say whether %s is a class or a record>',
        [Field, Base.TypeHint]));
      Exit(True);
    end;
    if ObjAddr = 0 then
      Exit;
    // From the end: a descendant's members follow its ancestors'.
    for var I := High(Members) downto 0 do begin
      if not SameText(Members[I].Name, Field) or (Members[I].Kind = cmkMethod) then
        Continue;
      var DeclClass := Members[I].DeclClass;
      if DeclClass = '' then
        DeclClass := Base.TypeHint;
      V := ResolveDebugMember(ObjAddr, Members[I], DeclClass,
        function(const Accepts: TFunc<TClassMember, Boolean>; out Accessor: TClassMember): Boolean
        begin
          for var J := High(Members) downto 0 do
            if Accepts(Members[J]) then begin
              Accessor := Members[J];
              Exit(True);
            end;
          Result := False;
        end);
      Exit(True);
    end;
  end;

  // A format that records the ancestors says which type each member is from.
  function NamesTheDeclaringTypes(const TypeName: string): Boolean;
  begin
    var Members: TArray<TClassMember>;
    Result := FDebugInfo.GetClassMembers(TypeName, Members) and (Members <> nil) and (Members[0].DeclClass <> '');
  end;

begin
  // An invalid base carries the REASON it is invalid, and that reason is what
  // the user needs. Continuing past it replaced a real diagnosis with a worse
  // one, or with no diagnosis at all: `ArrRec[2].A` reported `<.A not found>`
  // instead of the index being out of bounds, and `E.ClassName` on an
  // unresolved `E` reported a NUMBER -- 0xEC834853, function prologue bytes --
  // rather than saying E was not found. ApplyIndex already propagates; this is
  // the same rule.
  if not Base.IsValid then
    Exit(Base);

  // Delphi lets a pointer-to-record be dotted without the caret -- `RecP.B` is
  // `RecP^.B` -- so accept it here rather than making the user write a caret
  // the language does not require. Only for a pointee that has members: a
  // `^Integer` has no fields, and a dynamic array (also spelled `^Element` by
  // TD32) must keep falling through to the array paths.
  var Pointed: TExprValue;
  if TryFollowPointer(Base, Pointed) then
    Exit(ApplyDot(Pointed, Field));

  // Intrinsic on every Delphi class: ClassName is a method that returns
  // the type's ShortString name -- handled via the runtime VMT slot
  // rather than a remote method call so it works even when the class's
  // method symbols aren't reachable in the MAP (e.g. inherited from
  // TObject and exported under a parent class name).
  if SameText(Field, 'ClassName') and (FRtti <> nil) and
     (Base.RawValue >= 65536) and not IsStoredInPlace(Base) then begin
    var ClassNameStr := FRtti.GetInstanceClassName(Base.RawValue);
    if ClassNameStr <> '' then begin
      Result          := Default(TExprValue);
      Result.TypeHint := 'string';
      Result.RawValue := 0;
      Result.Size     := 8;
      Result.IsValid  := True;
      // Inline string allocation into a debuggee scratch slot so the
      // string formatter can dereference it.
      var Ptr: UInt64;
      if FDebugger.AllocateRemoteString(ClassNameStr, 'UnicodeString', Ptr) then
        Result.RawValue := Ptr;
      Exit;
    end;
  end;

  DapLog(Format('  ApplyDot field="%s" Base=$%x BaseValid=%s BaseHint="%s" FRtti=%s IsClassInst=%s',
    [Field, Base.RawValue, BoolToStr(Base.IsValid, True), Base.TypeHint,
     BoolToStr(FRtti <> nil, True),
     BoolToStr((FRtti <> nil) and (Base.RawValue >= 65536) and FRtti.IsClassInstance(Base.RawValue), True)]));
  // 1-3. A live object: published properties and the field RTTI, then what the
  // debug information adds (classes compiled without RTTI, public properties),
  // class by class from the one the source code sees.
  if IsInstance(Base) then begin
    var OnInstance: TExprValue;
    if TryResolveOnInstance(OnInstance) then begin
      FMemberMatched := True;
      Exit(OnInstance);
    end;
  end
  // 3b. A record, or a class whose VMT cannot be recognised (an early stop in a
  // constructor): only the declared type is left to go by.
  else if (Base.TypeHint <> '') and ((Base.RawValue >= 65536) or (Base.Address >= 65536)) then begin
    var ByType: TExprValue;
    if TryResolveByDeclaredType(ByType) then
      Exit(ByType);
  end;

  // 3c. A parameterless METHOD named without parentheses. In Pascal `Obj.M` IS
  // a call -- the same rule the bare-identifier path already applies to a free
  // function (`Now` = `Now()`), never extended to a method on an object.
  // Without it the name fell through to the qualified-name lookup below, which
  // found the METHOD'S OWN CODE ADDRESS and read it as data: `W.GetSelf`
  // returned 0x83EC8B55 on Win32 and 0xEC834855 on Win64 -- `push ebp; mov
  // ebp,esp` and `push rbp; sub rsp`, the prologue of GetSelf itself. It also
  // poisoned every chain built on it (`W.GetSelf.Name`).
  //
  // A method that TAKES arguments must not be auto-called; the declared
  // parameter count is what decides, exactly as the free-function guard does.
  // Fields and properties are resolved above, so a member sharing a method's
  // name still wins there.
  if IsStoredInPlace(Base) then begin
    var InPlace: TInPlaceMethod;
    if FDebugInfo.TryGetInPlaceMethod(Base.TypeHint, Field, InPlace) then begin
      FMemberMatched := True;   // refused or not, a bare name means this one
      Exit(ApplyMethodCall(Base, Field, []));
    end;
  end
  else if Base.IsValid and (FDebugInfo <> nil) then begin
    var CallClass := '';
    var CallBase  := Base;
    if IsInstance(Base) then
      CallClass := FRtti.GetInstanceClassName(Base.RawValue);
    // Not a class instance: the receiver may be an INTERFACE reference, which
    // addresses a field inside the implementing object rather than the object.
    // Resolve against the real class and, just as importantly, pass the OBJECT
    // as Self -- calling with the interface pointer is what produced
    // `<method invocation failed>` for `Cnt.NextValue`.
    if CallClass = '' then begin
      var Obj: UInt64;
      var ImplClass: string;
      for var Candidate in [Base.RawValue, ReadPointerOrZero(Base.Address)] do
        if (Candidate >= 65536) and
           TryObjectBehindInterface(Candidate, Obj, ImplClass) then begin
          CallClass         := ImplClass;
          CallBase.RawValue := Obj;
          CallBase.Address  := 0;
          CallBase.TypeHint := ImplClass;
          Break;
        end;
    end;
    if CallClass = '' then
      CallClass := Base.TypeHint;
    if CallClass <> '' then begin
      var MethodParams: TArray<TMethodParam>;
      var MethodHasSelf: Boolean;
      if FDebugInfo.TryGetMethodParams(CallClass, Field, MethodParams, MethodHasSelf) and
         (Length(MethodParams) = 0) then
        Exit(ApplyMethodCall(CallBase, Field, [], CallClass, '', 0, False, False));
    end;
  end;

  // 4. Qualified-name lookup: nested-proc parent locals stored as "Parent.Field".
  //
  // This resolves the LEAF name on its own, so it must not run when the base is
  // a real receiver -- otherwise `Obj.Member` and a bare `Member` become the
  // same query and the object is silently discarded. Measured on a live VCL
  // form: `Self.HandleAllocated` and `HandleAllocated` both answered
  // 1362375204 with no type, because the VCL method name also exists as a
  // symbol and got read as data. `Self.Perform` did the same. The user is told
  // a number about an object that has no such member.
  //
  // The case this path exists for is `ComputeNested.X`, where `ComputeNested`
  // is a ROUTINE name and there is no receiver at all, so the guard leaves it
  // working. A record base is not covered here yet: it is not a class instance,
  // so it still reaches this path.
  // A RECORD base leaked through a class-instance-only guard: measured on both
  // bitnesses, `PRec.GSink` answered `(TLocalSink)` -- the unit global's own
  // value, for a member TPackedRec does not have. So the test is simply whether
  // the base is a VALUE at all. If the user got something to dot into, the
  // answer must come from that something.
  //
  // Note the documented case does not currently reach here anyway:
  // `ComputeNested.X` fails at the BASE (`<ComputeNested requires 1
  // argument(s)>`), so the qualified form never gets this far. The path is kept
  // for a base that resolves to nothing, which is what it was written for.
  var LV: TLocalValue;
  if (not Base.IsValid) and FDebugger.EvaluateName(Field, LV) then
    Exit(LocalToExpr(LV));

  // 5. Last resort: the base may be an INTERFACE reference. Debug information
  // describes no interface members -- an interface type is not emitted with a
  // member list at all -- so every path above necessarily missed, and
  // `Cnt.NextValue` ended up resolving a same-named symbol elsewhere and
  // calling it with the interface pointer as Self, hence
  // `<method invocation failed>`. The members ARE described on the implementing
  // class, so recover the object the reference points into and retry there.
  //
  // Deliberately placed after every other path: it runs only where the answer
  // would otherwise be an error, so it cannot change a case that already works,
  // and it needs no test on the declared type -- which is just as well, since a
  // type absent from the tables cannot be recognised as an interface.
  if Base.IsValid and (not FRecoveringInterfaceSelf) then begin
    // An interface-typed local presents the reference in RawValue; a var/ref
    // parameter presents it through Address instead.
    for var Candidate in [Base.RawValue, ReadPointerOrZero(Base.Address)] do begin
      if Candidate < 65536 then
        Continue;
      var Obj: UInt64;
      var ImplClass: string;
      if not TryObjectBehindInterface(Candidate, Obj, ImplClass) then
        Continue;
      var AsObject := Base;
      AsObject.RawValue := Obj;
      AsObject.Address  := 0;
      AsObject.TypeHint := ImplClass;
      FRecoveringInterfaceSelf := True;   // one level only: no retry loop
      try
        var ViaClass := ApplyDot(AsObject, Field);
        if ViaClass.IsValid then
          Exit(ViaClass);
      finally
        FRecoveringInterfaceSelf := False;
      end;
    end;
  end;

  // Name the RECEIVER. `<.Foo not found>` says nothing about WHERE the member
  // was looked for, which is the whole question when a chain like `A.B.C`
  // fails: the user cannot tell whether `B` resolved to something unexpected or
  // `C` is genuinely absent. The receiver's type is known here whenever it is
  // known at all, so spending it costs nothing.
  if IsPointerWithoutATarget(Base) then
    Result := InvalidValue(Format('<%s is a pointer and the loaded debug information does not say to what>', [Base.TypeHint]))
  else if IsStoredInPlace(Base) and not NamesTheDeclaringTypes(Base.TypeHint) then
    Result := InvalidValue(Format('<%s has no member %s of its own, and the loaded debug information does not record the ancestors of an object>',
      [Base.TypeHint, Field]))
  else if IsInstance(Base) and HasMethod(Base, Field) then begin
    FMemberMatched := True;
    Result := InvalidValue(Format('<%s.%s: a method, and the loaded debug information does not say what arguments it takes>',
      [Base.TypeHint, Field]));
  end
  else if Base.TypeHint <> '' then
    Result := InvalidValue(Format('<%s has no member %s>', [Base.TypeHint, Field]))
  else
    Result := InvalidValue(Format('<.%s not found>', [Field]));
end;

{ Suffix chain }

function TExprEvaluator.ApplySuffixes(const Base: TExprValue): TExprValue;
var
  IdxVal: TExprValue;
  Field:  string;
begin
  Result := Base;
  while True do begin
    SkipWS;
    if FPos > Length(FExpr) then
      Break;
    if CharInSet(FExpr[FPos], ['[', '.', '^']) and IsUntyped(Result) then
      Exit(UntypedValue(Result));
    case FExpr[FPos] of
      '[': begin
        Inc(FPos);
        // Collect comma-separated indices: arr[i] or arr[i,j,...] (Variant arrays)
        var Indices: TArray<Int64>;
        // The same indices UNCOERCED. A default array property may take a
        // string (`dataset['CODE']` -> FieldValues['CODE']), and
        // Int64(RawValue) throws that away.
        var IndexValues: TArray<TExprValue>;
        SetLength(Indices, 0);
        SetLength(IndexValues, 0);
        repeat
          IdxVal := ParseExpr;
          if not IdxVal.IsValid then
            Exit(IdxVal);
          Indices     := Indices + [Int64(IdxVal.RawValue)];
          IndexValues := IndexValues + [IdxVal];
          SkipWS;
        until not MatchChar(',');
        if not MatchChar(']') then
          Exit(InvalidValue('<missing ] after index>'));
        // A class instance indexes through its `default` array property, which
        // is what `Obj[X]` means in Pascal. Checked before the array forms: an
        // object is not an array, and without this it fell through to
        // "<cannot index type>".
        // A reference to a static array is indexed as the array.
        if Result.TypeHint.StartsWith('^array[', True) then begin
          Result.Address  := Result.RawValue;
          Result.TypeHint := Result.TypeHint.Substring(1);
        end;
        var DefaultProp: TInstanceMember;
        if TryFindDefaultProperty(Result, DefaultProp) then
          Result := ApplyIndexedProperty(Result, DefaultProp, IndexValues)
        else if IsStaticArrayHint(Result.TypeHint) then
          Result := ApplyStaticArrayIndex(Result, Indices)
        else if Length(Indices) = 1 then
          Result := ApplyIndex(Result, Indices[0])
        else
          Result := ApplyVarArrayIndex(Result, Indices);
      end;
      '.': begin
        Inc(FPos);
        SkipWS;
        Field := ScanIdent;
        if Field = '' then
          Exit(InvalidValue('<expected field name after .>'));
        SkipWS;
        Result := ReceiverOf(Result);
        if not Result.IsValid then
          Exit;
        // Class-reference member: `TFoo.Bar` where the base is a bare class type
        // (not an instance). Dispatches to ApplyClassRefMember, consuming an
        // optional `(args)`. Class methods / class functions are invoked here;
        // class const / var fall through to ApplyClassRefMember's "not found".
        var ClassRefMembers: TArray<TClassMember>;
        if Result.IsTypeRef and (FDebugInfo <> nil) and
           FDebugInfo.GetClassMembers(Result.TypeHint, ClassRefMembers) then begin
          var ClassRefArgs: TArray<TExprValue>;
          SetLength(ClassRefArgs, 0);
          if (FPos <= Length(FExpr)) and (FExpr[FPos] = '(') then begin
            Inc(FPos);
            SkipWS;
            if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ')') then
              repeat
                var A := ParseExpr;
                if not A.IsValid then Exit(A);
                ClassRefArgs := ClassRefArgs + [A];
                SkipWS;
              until not MatchChar(',');
            if not MatchChar(')') then
              Exit(InvalidValue('<missing ) after class method args>'));
          end;
          Result := ApplyClassRefMember(Result.TypeHint, Field, ClassRefArgs);
          Continue;
        end;
        // Possibilities right after `.Ident`:
        //   `.Ident(args)`  -> ordinary method call.
        //   `.Ident[args]`  -> ambiguous -- could be:
        //                     (a) a property (`PubTriple`) returning a string /
        //                         dynarray / variant that the user then indexes,
        //                         or
        //                     (b) an indexed-accessor sugar over a method
        //                         (`Items[3]` where Items is a method).
        //                     Resolve by trying `ApplyDot` first; if that
        //                     yields a value whose TypeHint is an indexable
        //                     primitive (string / TArray<...> / Variant /
        //                     array of ...), the `[i]` is the user-level
        //                     index. Otherwise fall back to method-call
        //                     dispatch with the indices as arguments.
        //   `.Ident`        -> property / field access via RTTI / RSM.
        if (FPos <= Length(FExpr)) and (FExpr[FPos] = '(') then begin
          // Plain method call.
          Inc(FPos);
          var Args: TArray<TExprValue>;
          SetLength(Args, 0);
          SkipWS;
          if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ')') then begin
            repeat
              var A := ParseExpr;
              if not A.IsValid then Exit(A);
              Args := Args + [A];
              SkipWS;
            until not MatchChar(',');
          end;
          if not MatchChar(')') then
            Exit(InvalidValue('<missing ) after method args>'));
          for var Arg in Args do
            if IsUntyped(Arg) then
              Exit(UntypedValue(Arg));
          Result := ApplyMethodCall(Result, Field, Args);
        end else if (FPos <= Length(FExpr)) and (FExpr[FPos] = '[') then begin
          // `.Ident[...]` is ambiguous: either `.Ident` is a non-indexed
          // property whose (string / array / variant) result is then indexed
          // (`obj.Caption[2]`), or `.Ident` is an indexed property whose getter
          // TAKES the index (`obj.Items[2]`).
          //
          // When the debug info already says `.Ident` is an INDEXED property,
          // there is nothing to probe: `[...]` are its arguments. Go straight to
          // the call. This is the only correct branch for an indexed property --
          // evaluating `.Ident` with no arguments would fire the getter with the
          // index registers holding garbage.
          var HandledAsIndexedCall := False;
          var IndexedProp: TInstanceMember;
          if IsKnownIndexedProperty(Result, Field, IndexedProp) then begin
            Inc(FPos);
            var IdxArgs: TArray<TExprValue>;
            SetLength(IdxArgs, 0);
            SkipWS;
            if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ']') then begin
              repeat
                var A := ParseExpr;
                if not A.IsValid then Exit(A);
                IdxArgs := IdxArgs + [A];
                SkipWS;
              until not MatchChar(',');
            end;
            if not MatchChar(']') then
              Exit(InvalidValue('<missing ] after indexed-property args>'));
            Result := ApplyIndexedProperty(Result, IndexedProp, IdxArgs);
            HandledAsIndexedCall := True;
          end;

          if not HandledAsIndexedCall then begin
            // Not known to be indexed. Evaluate `.Ident`; if it yields an
            // indexable value, the top-level `[` branch consumes `[...]` on the
            // next iteration. Otherwise treat `[...]` as accessor arguments -
            // this is the metadata-less fallback (RTTI-only or MAP-only targets)
            // and the only place the zero-argument probe still runs.
            var DotResult := ApplyDot(Result, Field);
            if DotResult.IsValid and
               (IsStringTypeHint(DotResult.TypeHint) or
                SameText(DotResult.TypeHint, 'Variant') or
                DotResult.TypeHint.StartsWith('TArray<', True) or
                DotResult.TypeHint.StartsWith('array of ', True) or
                // A STATIC array field (`array[0..7] of Byte`) is indexable too.
                // Without this it fell through to accessor-call dispatch and
                // `Rec.Buf[1]` was reported as `<Buf not found>` -- a member that
                // had in fact resolved, one line earlier, as an array.
                IsStaticArrayHint(DotResult.TypeHint) or
                // TD32 types a dyn-array property as `^Element`; index the result.
                DotResult.TypeHint.StartsWith('^', True) or
                // An object: the index goes to ITS default property, which is
                // what `Root.Table[0]` means when Table is a plain property.
                IsInstance(DotResult)) then
              Result := DotResult
            else begin
              Inc(FPos);
              var Args: TArray<TExprValue>;
              SetLength(Args, 0);
              SkipWS;
              if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ']') then begin
                repeat
                  var A := ParseExpr;
                  if not A.IsValid then Exit(A);
                  Args := Args + [A];
                  SkipWS;
                until not MatchChar(',');
              end;
              if not MatchChar(']') then
                Exit(InvalidValue('<missing ] after method args>'));
              Result := ApplyMethodCall(Result, Field, Args);
            end;
          end;
        end else begin
          // `.Ident` with NOTHING after it. If the debug info says Ident is an
          // INDEXED property, it has no value without an index and must not be
          // evaluated: the reasoning in the bracket branch above -- firing the
          // getter with the index registers holding garbage -- applies here
          // too, and here nothing was stopping it.
          //
          // Measured on a real application: `DictModules.Enabled` answered
          // `false`, plausibly and with no marker, for a property whose only
          // legal spelling is `Enabled[ModuleName]`.
          var BareProp: TInstanceMember;
          if IsKnownIndexedProperty(Result, Field, BareProp) then
            Exit(InvalidValue(Format(
              '<%s is an INDEXED property -- it has no value without an index ' +
              '(write %s[...])>', [Field, Field])));
          Result := ApplyDot(Result, Field);
        end;
      end;
      '^': begin
        // Pointer dereference: `P^` reads the value at the pointer.
        // The result's TypeHint is the inner type (strip leading `^`).
        // For `^Primitive`, the inner type drives the read size below.
        Inc(FPos);
        if not Result.IsValid then
          Exit;
        Result := WithPointeeSpelledOut(Result);
        var Pointed: TExprValue;
        if TryFollowPointer(Result, Pointed) then begin
          if not Pointed.IsValid then
            Exit(Pointed);
          Result := Pointed;
          Continue;
        end;
        if IsObjectReference(Result) then begin
          Result := ObjectItself(Result);
          if not Result.IsValid then
            Exit;
          Continue;
        end;
        if IsStoredInPlace(Result) then
          Exit(InvalidValue(Format('<%s is not a pointer>', [Result.TypeHint])));
        if IsPointerWithoutATarget(Result) then
          Exit(InvalidValue(Format('<%s is a pointer and the loaded debug information does not say to what>', [Result.TypeHint])));
        var Addr := Result.RawValue;
        var InnerHint := Result.TypeHint;
        if (Length(InnerHint) >= 2) and (InnerHint[1] = '^') then
          InnerHint := Copy(InnerHint, 2, MaxInt);
        var ReadBytes: Integer := 8;
        if IsPointerSizedFallback(InnerHint) then
          ReadBytes := FDebugger.TargetLayout.PointerSize;
        if SameText(InnerHint, 'Byte') or SameText(InnerHint, 'ShortInt') or
           SameText(InnerHint, 'AnsiChar') or SameText(InnerHint, 'Boolean') then
          ReadBytes := 1
        else if SameText(InnerHint, 'Word') or SameText(InnerHint, 'SmallInt') or
                SameText(InnerHint, 'Char') or SameText(InnerHint, 'WideChar') then
          ReadBytes := 2
        else if SameText(InnerHint, 'Integer')  or SameText(InnerHint, 'Cardinal') or
                SameText(InnerHint, 'LongInt')  or SameText(InnerHint, 'LongWord') or
                SameText(InnerHint, 'Int32')    or SameText(InnerHint, 'UInt32')   or
                SameText(InnerHint, 'Single') then
          ReadBytes := 4;
        var Deref: UInt64 := 0;
        if FDebugger.ReadProcessMemoryAt(Addr, @Deref, ReadBytes) then begin
          Result := Default(TExprValue);
          Result.RawValue := Deref;
          Result.TypeHint := InnerHint;
          Result.Address  := Addr;
          Result.IsValid  := True;
        end else
          Exit(InvalidValue(Format('<deref failed at $%x>', [Addr])));
      end;
    else
      Break;
    end;
  end;
end;

{ Recursive descent }

// Word-boundary keyword peek. Matches case-insensitively, requires the next
// char (if any) to NOT be an identifier-continuation char so e.g. `andrew`
// doesn't match `and`. Consumes only on success.
function TExprEvaluator.MatchKeyword(const KW: string): Boolean;
begin
  Result := False;
  SkipWS;
  if FPos + Length(KW) - 1 > Length(FExpr) then Exit;
  if not SameText(Copy(FExpr, FPos, Length(KW)), KW) then Exit;
  if (FPos + Length(KW) <= Length(FExpr)) and
     CharInSet(FExpr[FPos + Length(KW)],
       ['A'..'Z', 'a'..'z', '0'..'9', '_']) then
    Exit;
  Inc(FPos, Length(KW));
  Result := True;
end;

function TExprEvaluator.IsFloatHint(const H: string): Boolean;
begin
  Result := SameText(H, 'Double') or SameText(H, 'Single') or
            SameText(H, 'Extended') or SameText(H, 'TDateTime') or
            SameText(H, 'TDate') or SameText(H, 'TTime') or
            SameText(H, 'Real') or SameText(H, 'Currency') or
            // Read as Double by ReadValueSlotRaw.
            SameText(H, 'Real48') or SameText(H, 'Extended80');
end;

// Local var reads always return 8 raw bytes from the RBP slot. For sub-8
// primitive types, the upper bytes carry adjacent-stack garbage. Sign- or
// zero-extend the meaningful low bits so Integer / SmallInt / Byte / Boolean
// arithmetic and comparison behave like the source language.
function TExprEvaluator.MaskByType(V: UInt64; const T: string): Int64;
begin
  if SameText(T, 'Integer') or SameText(T, 'LongInt') then
    Result := Int64(Int32(V and $FFFFFFFF))
  else if SameText(T, 'Cardinal') or SameText(T, 'LongWord') then
    Result := Int64(V and $FFFFFFFF)
  else if SameText(T, 'SmallInt') then
    Result := Int64(SmallInt(V and $FFFF))
  else if SameText(T, 'Word') then
    Result := Int64(V and $FFFF)
  else if SameText(T, 'ShortInt') then
    Result := Int64(ShortInt(V and $FF))
  else if SameText(T, 'Byte') or SameText(T, 'Boolean') or
          SameText(T, 'ByteBool') or SameText(T, 'AnsiChar') then
    Result := Int64(V and $FF)
  else if SameText(T, 'WordBool') or SameText(T, 'Char') or
          SameText(T, 'WideChar') then
    Result := Int64(V and $FFFF)
  else if SameText(T, 'LongBool') then
    Result := Int64(V and $FFFFFFFF)
  else begin
    // Module-local enum types -- mask to the storage width implied by the
    // enum's MaxValue. Without this, an enum local read yields 8 bytes of
    // which only the low byte is meaningful, and `Mode = wmPaused` compares
    // garbage upper bits.
    var EnumInfo: TRsmEnumInfo;
    if (FDebugInfo <> nil) and FDebugInfo.LookupEnumInfo(T, EnumInfo) and
       (EnumInfo.Kind = 3) then begin
      if EnumInfo.MaxValue <= $FF then
        Result := Int64(V and $FF)
      else if EnumInfo.MaxValue <= $FFFF then
        Result := Int64(V and $FFFF)
      else
        Result := Int64(V and $FFFFFFFF);
      Exit;
    end;
    if (FDebugInfo <> nil) and FDebugInfo.TryIntegerOfRange(T, V, Result) then
      Exit;
    Result := Int64(V);
  end;
end;

function TExprEvaluator.AsDouble(const V: TExprValue): Double;
begin
  if SameText(V.TypeHint, 'Single') then
    Result := PSingle(@V.RawValue)^
  else if SameText(V.TypeHint, 'Currency') then
    Result := Int64(V.RawValue) / 10000.0
  else if IsFloatHint(V.TypeHint) then
    Result := PDouble(@V.RawValue)^
  else
    Result := MaskByType(V.RawValue, V.TypeHint);
end;

function TExprEvaluator.AsInt64(const V: TExprValue): Int64;
begin
  if IsFloatHint(V.TypeHint) then
    Result := Trunc(AsDouble(V))
  else
    Result := MaskByType(V.RawValue, V.TypeHint);
end;

function TExprEvaluator.MakeBool(B: Boolean): TExprValue;
begin
  Result := Default(TExprValue);
  Result.TypeHint := 'Boolean';
  if B then Result.RawValue := 1 else Result.RawValue := 0;
  Result.Size    := 1;
  Result.IsValid := True;
end;

function TExprEvaluator.MakeInt64(V: Int64): TExprValue;
begin
  Result := Default(TExprValue);
  Result.TypeHint := 'Int64';
  Result.RawValue := UInt64(V);
  Result.Size     := 8;
  Result.IsValid  := True;
end;

function TExprEvaluator.MakeDouble(V: Double): TExprValue;
begin
  Result := Default(TExprValue);
  Result.TypeHint := 'Double';
  Result.RawValue := PUInt64(@V)^;
  Result.Size     := 8;
  Result.IsValid  := True;
end;

function TExprEvaluator.MakePointer(V: UInt64): TExprValue;
begin
  Result := Default(TExprValue);
  Result.TypeHint := 'Pointer';
  Result.RawValue := V;
  Result.Size     := 8;
  Result.IsValid  := True;
end;

function TExprEvaluator.TryResolveEnumLiteral(const Name: string;
  out Ordinal: Integer; out EnumTypeName: string): Boolean;
begin
  Result := False;
  if FDebugInfo = nil then Exit;
  // The frame's class goes with the query: an enum declared inside a class puts
  // its members in that CLASS's scope, so `ikHidden` is legal inside the
  // owning class's methods and nowhere else.
  var ScopeClass := '';
  if FDebugger <> nil then
    ScopeClass := FDebugger.CurrentScopeClassName;
  Result := FDebugInfo.TryResolveEnumLiteral(Name, Ordinal, EnumTypeName, ScopeClass);
end;

// Peek at the current `[` to decide whether what follows is a set
// literal or a deref. Saves and restores FPos so the actual parser
// can re-consume from scratch.
function TExprEvaluator.LooksLikeSetLiteral: Boolean;
var
  Save: Integer;
  Ord: Integer;
  EnumTypeName: string;
begin
  Result := False;
  if (FPos > Length(FExpr)) or (FExpr[FPos] <> '[') then Exit;
  Save := FPos;
  try
    Inc(FPos);
    SkipWS;
    if (FPos <= Length(FExpr)) and (FExpr[FPos] = ']') then
      Exit(True);  // empty set `[]`
    if (FPos > Length(FExpr)) or
       not CharInSet(FExpr[FPos], ['A'..'Z', 'a'..'z', '_']) then
      Exit;  // not even an identifier -- treat as deref
    var Name := ScanIdent;
    Result := TryResolveEnumLiteral(Name, Ord, EnumTypeName);
  finally
    FPos := Save;
  end;
end;

// Whether the bit of the element is set, in the target when the set is a variable:
// one wider than a register has its value in memory alone, whole.
function TExprEvaluator.IsMember(Element: UInt64; const SetValue: TExprValue): TExprValue;
const
  LAST_ORDINAL = 255;
begin
  if Element > LAST_ORDINAL then
    Exit(MakeBool(False));
  var TypeSize := SetValue.Size;
  if FDebugInfo <> nil then begin
    var Declared: Integer;
    if FDebugInfo.GetTypeSize(SetValue.TypeHint, Declared) then
      TypeSize := Declared;
  end;
  if (SetValue.Address <> 0) and (TypeSize > FDebugger.TargetLayout.PointerSize) then begin
    if Element >= UInt64(TypeSize) * 8 then
      Exit(MakeBool(False));
    var Bits: Byte;
    if not FDebugger.ReadProcessMemoryAt(SetValue.Address + Element div 8, @Bits, 1) then
      Exit(InvalidValue('<the set cannot be read>'));
    Exit(MakeBool(Bits shr (Element mod 8) and 1 = 1));
  end;
  if Element >= 64 then
    Exit(InvalidValue('<set element ordinal too large for 64-bit mask>'));
  Result := MakeBool((SetValue.RawValue shr Element) and 1 = 1);
end;

// Builds a Pascal set bitmask. Each element resolves through
// TryResolveEnumLiteral; bit `ordinal` of the byte mask is set. All
// elements should belong to the same enum type (Pascal source rule);
// the result's TypeHint becomes `<EnumName>s` (the conventional set
// type name) so a comparison against a `set of` field's value works.
function TExprEvaluator.ParseSetLiteral: TExprValue;
var
  Mask:         UInt64;
  ElemTypeName: string;
  Ord:          Integer;
  ElemEnum:     string;
begin
  Result := Default(TExprValue);
  Mask := 0;
  ElemTypeName := '';
  if not MatchChar('[') then Exit(InvalidValue('<missing [ in set literal>'));
  SkipWS;
  if not MatchChar(']') then begin
    repeat
      SkipWS;
      if (FPos > Length(FExpr)) or
         not CharInSet(FExpr[FPos], ['A'..'Z', 'a'..'z', '_']) then
        Exit(InvalidValue('<set element: identifier expected>'));
      var Name := ScanIdent;
      if not TryResolveEnumLiteral(Name, Ord, ElemEnum) then
        Exit(InvalidValue(Format('<set element "%s" is not an enum value>', [Name])));
      if (ElemTypeName <> '') and not SameText(ElemTypeName, ElemEnum) then
        Exit(InvalidValue(Format('<set elements must share a type (%s vs %s)>',
          [ElemTypeName, ElemEnum])));
      ElemTypeName := ElemEnum;
      if (Ord >= 0) and (Ord < 64) then
        Mask := Mask or (UInt64(1) shl Ord);
      SkipWS;
    until not MatchChar(',');
    if not MatchChar(']') then
      Exit(InvalidValue('<missing ] in set literal>'));
  end;
  Result.RawValue := Mask;
  Result.Size     := 1;  // most Delphi enums fit in a single byte
  Result.IsValid  := True;
  Result.IsSet    := True;
  if ElemTypeName = '' then
    Result.TypeHint := 'set of ?'
  else
    // Conventional Delphi naming: TWorkMode -> TWorkModes. Falls back
    // to 'set of <Enum>' when the +s form isn't a recognised type
    // (callers that need precise typing can match either form).
    Result.TypeHint := ElemTypeName + 's';
end;

function TExprEvaluator.IsKnownTypeName(const Name: string): Boolean;
var
  EnumInfo: TRsmEnumInfo;
  Members:  TArray<TClassMember>;
begin
  if IsFloatHint(Name)        then Exit(True);
  if IsStringTypeHint(Name)   then Exit(True);
  // Built-in ordinal / pointer types.
  if SameText(Name, 'Integer')  or SameText(Name, 'LongInt')  or
     SameText(Name, 'Cardinal') or SameText(Name, 'LongWord') or
     SameText(Name, 'SmallInt') or SameText(Name, 'Word')     or
     SameText(Name, 'ShortInt') or SameText(Name, 'Byte')     or
     SameText(Name, 'Int64')    or SameText(Name, 'UInt64')   or
     SameText(Name, 'NativeInt')or SameText(Name, 'NativeUInt') or
     SameText(Name, 'Boolean')  or SameText(Name, 'ByteBool') or
     SameText(Name, 'WordBool') or SameText(Name, 'LongBool') or
     SameText(Name, 'AnsiChar') or SameText(Name, 'WideChar') or
     SameText(Name, 'Char')     or SameText(Name, 'Pointer')  or
     SameText(Name, 'TObject')  or SameText(Name, 'Variant')   or
     SameText(Name, 'OleVariant') or SameText(Name, 'TVarData') then
    Exit(True);
  // Module-local enum or set type known to the RSM.
  if (FDebugInfo <> nil) and FDebugInfo.LookupEnumInfo(Name, EnumInfo) then
    Exit(True);
  var MinValue, MaxValue: Int64;
  if (FDebugInfo <> nil) and (FDebugInfo.TryIntegerRange(Name, MinValue, MaxValue) or (FDebugInfo.LookupTypeKind(Name) = TK_POINTER)) then
    Exit(True);
  // Module-local class type -- recognised by presence of $2C/$2E/$31
  // member records under that name in the RSM class-member table.
  if (FDebugInfo <> nil) and FDebugInfo.GetClassMembers(Name, Members) then
    Exit(True);
  Result := False;
end;

// Pascal-style hard cast `TypeName(value)`. Numeric -> numeric is a bit-
// reinterpret aside from the int<->float boundary which converts. The result
// retains the cast's TypeHint so subsequent ops dispatch correctly.
function TExprEvaluator.ApplyCast(const TypeName: string; const V: TExprValue): TExprValue;
var
  D: Double;
  Sz: Integer;
  IsClassCast: Boolean;
  Members: TArray<TClassMember>;
begin
  if (V.NoValue <> '') and (V.Size = 0) then
    Exit(UntypedValue(V));
  Result := Default(TExprValue);
  Result.TypeHint := TypeName;
  Result.IsValid  := V.IsValid;
  Sz := PrimTypeSize(TypeName);
  if Sz = 0 then Sz := 8;
  Result.Size := Sz;
  // Variant / OleVariant / TVarData cast: preserve the operand's address so
  // the formatter can decode the 24-byte TVarData record at that location.
  // Workaround for cases where the RSM mis-types a Variant local as a
  // primitive (observed in nested procedures in SampleApp): user can type
  // `Variant(name)` in a watch/hover to force Variant decoding.
  if SameText(TypeName, 'Variant') or SameText(TypeName, 'OleVariant') or
     SameText(TypeName, 'TVarData') then begin
    Result.TypeHint := 'Variant';
    Result.Address  := V.Address;
    Result.RawValue := V.RawValue;
    Result.Size     := 24;
    Exit;
  end;
  // Class / interface cast: preserve the raw pointer bits and stamp the
  // claimed class name. Subsequent `.field` / `.method` access goes
  // through ApplyDot / ApplyMethodCall which use the runtime VMT class
  // name (`FRtti.GetInstanceClassName`) for member resolution -- that
  // gives the actual class regardless of the cast's TypeHint, so an
  // upcast like `TObject(TheWidget)` still resolves TWidget's members.
  //
  // Guard: NEVER reach the class-cast path for primitive type names. The
  // RSM class-member table can contain spurious entries for type aliases
  // (e.g. `Double` -- some unit's $2A record for the alias ends up in
  // FClassMembers), and treating `Double(42)` as a class cast skips the
  // int->float conversion and yields gibberish (42 raw bits interpreted
  // as Double ~= 0).
  IsClassCast := (not IsFloatHint(TypeName)) and
                 (not IsStringTypeHint(TypeName)) and
                 (SameText(TypeName, 'TObject') or IsClassOf(TypeName, V) or
                  ((FDebugInfo <> nil) and FDebugInfo.GetClassMembers(TypeName, Members)));
  if IsClassCast then begin
    Result.RawValue := V.RawValue;
    Result.Address  := V.Address;
    Exit;
  end;
  if IsFloatHint(TypeName) and not IsFloatHint(V.TypeHint) then begin
    D := AsInt64(V);
    Result.RawValue := PUInt64(@D)^;
  end else if not IsFloatHint(TypeName) and IsFloatHint(V.TypeHint) then
    Result.RawValue := UInt64(Trunc(AsDouble(V)))
  else
    // Same numeric class or pointer: the operand at its own width, else the
    // variables beside a Byte or an enumeration came along, then the target's.
    Result.RawValue := UInt64(MaskByType(UInt64(MaskByType(V.RawValue, V.TypeHint)), TypeName));
end;

function TExprEvaluator.IsBuiltinIntrinsic(const Name: string): Boolean;
begin
  for var Intrinsic in ['Length', 'SizeOf', 'Ord', 'High', 'Low',
                        'Assigned', 'Pred', 'Succ', 'Abs', 'Chr',
                        'Trunc', 'Round', 'Int', 'Frac',
                        'Copy', 'Pos', 'UpperCase', 'LowerCase'] do
    if SameText(Name, Intrinsic) then
      Exit(True);
  Result := False;
end;

function TExprEvaluator.TryUnsupportedIntrinsicAdvice(const Name: string;
  out Advice: string): Boolean;
type
  TIntrinsicNote = record
    Name: string;
    Note: string;
  end;
const
  NOTES: array[0..24] of TIntrinsicNote = (
    (Name: 'Format';     Note: 'it takes an open array of const, which cannot be built from outside the process -- concatenate with + instead'),
    (Name: 'Concat';     Note: 'use + between the strings'),
    (Name: 'Inc';        Note: 'it changes a variable rather than yielding a value -- write X + 1'),
    (Name: 'Dec';        Note: 'it changes a variable rather than yielding a value -- write X - 1'),
    (Name: 'New';        Note: 'it allocates in the debuggee, which an expression must not do'),
    (Name: 'Dispose';    Note: 'it frees memory in the debuggee, which an expression must not do'),
    (Name: 'SetLength';  Note: 'it modifies its argument, so it is a statement rather than an expression'),
    (Name: 'Insert';     Note: 'it modifies its argument, so it is a statement rather than an expression'),
    (Name: 'Delete';     Note: 'it modifies its argument, so it is a statement rather than an expression'),
    (Name: 'Include';    Note: 'it modifies its argument -- test membership with "x in S" instead'),
    (Name: 'Exclude';    Note: 'it modifies its argument -- test membership with "x in S" instead'),
    (Name: 'Initialize'; Note: 'it modifies its argument, so it is a statement rather than an expression'),
    (Name: 'Finalize';   Note: 'it modifies its argument, so it is a statement rather than an expression'),
    (Name: 'Str';        Note: 'it returns through a var parameter, which an expression cannot supply'),
    (Name: 'Val';        Note: 'it returns through var parameters, which an expression cannot supply'),
    (Name: 'Write';      Note: 'it is I/O, not an expression'),
    (Name: 'Writeln';    Note: 'it is I/O, not an expression'),
    (Name: 'Read';       Note: 'it is I/O, not an expression'),
    (Name: 'Readln';     Note: 'it is I/O, not an expression'),
    (Name: 'Exit';       Note: 'it is a control-flow statement, not an expression'),
    (Name: 'Break';      Note: 'it is a control-flow statement, not an expression'),
    (Name: 'Continue';   Note: 'it is a control-flow statement, not an expression'),
    (Name: 'Halt';       Note: 'it would end the debuggee, which an expression must not do'),
    (Name: 'TypeInfo';   Note: 'it yields a compile-time pointer that the debug information does not record'),
    (Name: 'Addr';       Note: 'write @X, which this evaluator implements'));
begin
  Advice := '';
  for var Note in NOTES do
    if SameText(Name, Note.Name) then begin
      Advice := Format('<%s is a Delphi compiler intrinsic, not a function in ' +
        'the binary, so the debugger cannot call it: %s>', [Note.Name, Note.Note]);
      Exit(True);
    end;
  Result := False;
end;

function TExprEvaluator.ApplyIntrinsic(const Name: string;
  const Args: TArray<TExprValue>): TExprValue;

  function StringLength(const A: TExprValue): TExprValue;
  var L: Cardinal;
  begin
    if A.RawValue = 0 then Exit(MakeInt64(0));
    if not ReadU32(A.RawValue - 4, L) then
      Exit(InvalidValue('<Length: string read failed>'));
    Result := MakeInt64(Int64(Int32(L)));
  end;

  function DynArrayLength(const A: TExprValue): TExprValue;
  var L: UInt64;
  begin
    if A.RawValue = 0 then Exit(MakeInt64(0));
    // An OPEN ARRAY parameter has no length header -- Delphi passes it as a
    // bare (pointer, high) pair -- so the bytes below the data pointer are
    // unrelated. Reading them anyway returned whatever was there: on a 32-bit
    // target `Length(A)` on an open array reported 50013, and on a 64-bit one
    // it happened to fail the read instead. The declared type says which this
    // is; the bytes in front of the pointer do not.
    // Gated on the open-array hazard only, NOT on a positive dyn-array
    // identification. A field, a property result or an array element is never
    // an open array, and its declared kind is not always resolvable -- refusing
    // those would drop `Length(S.PubTriple)`, which is a plain dynamic array
    // reached through a property.
    if not MayReadDynArrayHeader(A) then
      Exit(InvalidValue('<Length: no dynamic-array header here; an open-array ' +
        'parameter carries its bound as a hidden argument that the debug ' +
        'information does not record>'));
    if not ReadDynArrayLength(A.RawValue, L) then
      Exit(InvalidValue('<Length: array length read failed>'));
    Result := MakeInt64(Int64(L));
  end;

  // Min/max ordinal for an enum; bounds for an array. Falls back to
  // primitive limits for known integer types.
  function OrdinalLimit(const A: TExprValue; UseMax: Boolean): TExprValue;
  var
    EnumInfo: TRsmEnumInfo;
  begin
    if (FDebugInfo <> nil) and FDebugInfo.LookupEnumInfo(A.TypeHint, EnumInfo) and
       (EnumInfo.Kind = 3) then begin
      if UseMax then
        Exit(MakeInt64(EnumInfo.MaxValue))
      else
        Exit(MakeInt64(EnumInfo.MinValue));
    end;
    if SameText(A.TypeHint, 'Byte') then begin
      if UseMax then Exit(MakeInt64(255)) else Exit(MakeInt64(0));
    end;
    if SameText(A.TypeHint, 'ShortInt') then begin
      if UseMax then Exit(MakeInt64(127)) else Exit(MakeInt64(-128));
    end;
    if SameText(A.TypeHint, 'Word') then begin
      if UseMax then Exit(MakeInt64(65535)) else Exit(MakeInt64(0));
    end;
    if SameText(A.TypeHint, 'SmallInt') then begin
      if UseMax then Exit(MakeInt64(32767)) else Exit(MakeInt64(-32768));
    end;
    if SameText(A.TypeHint, 'Integer') then begin
      if UseMax then Exit(MakeInt64(MaxInt)) else Exit(MakeInt64(-MaxInt - 1));
    end;
    // Dynarrays: Low=0, High=Length-1. The NAME alone misses them -- TD32
    // renders a dynamic array as `^Element`, so a `TArray<Integer>` local
    // reached the "not supported" line below while `Length()` on the very same
    // value worked. Ask the type graph, the same discriminator ApplyIndex and
    // Length use, so the three intrinsics agree about what is an array.
    var IsDynArray :=
      A.TypeHint.StartsWith('TArray<', True) or
      A.TypeHint.StartsWith('array of ', True) or
      IsDeclaredDynArray(A);
    if IsDynArray then begin
      if not UseMax then Exit(MakeInt64(0));
      var Len := DynArrayLength(A);
      if not Len.IsValid then Exit(Len);
      Exit(MakeInt64(Int64(Len.RawValue) - 1));
    end;
    // Strings: Low=1 (Delphi 1-based), High=Length.
    if IsStringTypeHint(A.TypeHint) then begin
      if not UseMax then Exit(MakeInt64(1));
      Exit(StringLength(A));
    end;
    // Static arrays carry their bounds IN the type, so this needs no target
    // read at all -- and `High(Arr)` is how a user names the last element
    // without hard-coding an index that a later edit invalidates.
    var Los, His: TArray<Integer>;
    var ElemType: string;
    if ParseStaticArrayDims(A.TypeHint, Los, His, ElemType) and (Length(Los) > 0) then begin
      if UseMax then Exit(MakeInt64(His[0]));
      Exit(MakeInt64(Los[0]));
    end;
    var OpName: string;
    if UseMax then OpName := 'High' else OpName := 'Low';
    Result := InvalidValue(Format('<%s for "%s" not supported>',
      [OpName, A.TypeHint]));
  end;

  // Wraps a computed string as a value the rest of the evaluator can use, which
  // means it has to EXIST in the debuggee: every consumer (formatting, passing
  // it on as a call argument) reads it back through a pointer. Same mechanism a
  // string literal and `+` between two strings already use.
  function MakeRemoteString(const S: string): TExprValue;
  var
    Ptr: UInt64;
  begin
    if not FDebugger.AllocateRemoteString(S, 'UnicodeString', Ptr) then
      Exit(InvalidValue('<could not allocate the result string in the debuggee>'));
    Result          := Default(TExprValue);
    Result.TypeHint := 'UnicodeString';
    Result.RawValue := Ptr;
    Result.Size     := 8;
    Result.IsValid  := True;
  end;

  function MakeChar(Code: Word): TExprValue;
  begin
    Result          := Default(TExprValue);
    Result.TypeHint := 'Char';
    Result.RawValue := Code;
    Result.Size     := 2;
    Result.IsValid  := True;
  end;

  // Copy(S, Index, Count) over text. Delphi's Copy also works on arrays; that
  // needs an allocation shaped like a dynamic array, which is a different job.
  function CopyText(const A: TArray<TExprValue>): TExprValue;
  var
    Text, Reason: string;
  begin
    if Length(A) <> 3 then
      Exit(InvalidValue(Format('<Copy: 3 args expected, got %d>', [Length(A)])));
    if not TryReadTextOperand(A[0], Text, Reason) then
      Exit(InvalidValue(Format('<Copy: %s>', [Reason])));
    Result := MakeRemoteString(System.Copy(Text, AsInt64(A[1]), AsInt64(A[2])));
  end;

  // Pos(SubStr, S) and the three-argument Pos(SubStr, S, Offset).
  function PosInText(const A: TArray<TExprValue>): TExprValue;
  var
    Needle, Haystack, Reason: string;
  begin
    if (Length(A) < 2) or (Length(A) > 3) then
      Exit(InvalidValue(Format('<Pos: 2 or 3 args expected, got %d>', [Length(A)])));
    if not TryReadTextOperand(A[0], Needle, Reason) then
      Exit(InvalidValue(Format('<Pos: %s>', [Reason])));
    if not TryReadTextOperand(A[1], Haystack, Reason) then
      Exit(InvalidValue(Format('<Pos: %s>', [Reason])));
    var Offset: Integer := 1;
    if Length(A) = 3 then
      Offset := AsInt64(A[2]);
    Result := MakeInt64(System.Pos(Needle, Haystack, Offset));
  end;

  // Delphi's UpperCase / LowerCase map ONLY the ASCII letters -- the RTL says so
  // and the debuggee's own code behaves that way, so a locale-aware mapping here
  // would disagree with the program being debugged.
  function ChangeAsciiCase(const A: TExprValue; ToUpper: Boolean): TExprValue;
  var
    Text, Reason: string;
  begin
    if not TryReadTextOperand(A, Text, Reason) then
      Exit(InvalidValue(Format('<%s>', [Reason])));
    for var I := 1 to Length(Text) do
      if ToUpper and CharInSet(Text[I], ['a'..'z']) then
        Text[I] := Char(Ord(Text[I]) - 32)
      else if (not ToUpper) and CharInSet(Text[I], ['A'..'Z']) then
        Text[I] := Char(Ord(Text[I]) + 32);
    Result := MakeRemoteString(Text);
  end;

  // Pred / Succ keep the operand's TYPE, so `Succ(Mode)` still renders as the
  // enum element rather than as a bare ordinal.
  function StepOrdinal(const A: TExprValue; Delta: Int64): TExprValue;
  begin
    if IsFloatHint(A.TypeHint) then
      Exit(InvalidValue(Format('<Pred/Succ need an ordinal, not "%s">', [A.TypeHint])));
    Result          := A;
    Result.RawValue := UInt64(MaskByType(A.RawValue, A.TypeHint) + Delta);
    Result.Address  := 0;    // a computed value, no longer the variable itself
    Result.IsSymbolRef := False;
  end;

begin
  // The multi-argument intrinsics go first: the single-argument arity check
  // below does not describe them.
  if SameText(Name, 'Copy') then Exit(CopyText(Args));
  if SameText(Name, 'Pos')  then Exit(PosInText(Args));
  if Length(Args) <> 1 then
    Exit(InvalidValue(Format('<%s: 1 arg expected, got %d>', [Name, Length(Args)])));
  // `Assigned(X)` is exactly `X <> nil` -- the compiler emits nothing else. It
  // is the single most-reached-for intrinsic in a breakpoint condition.
  if SameText(Name, 'Assigned') then
    Exit(MakeBool(Args[0].RawValue <> 0));
  if SameText(Name, 'Pred') then Exit(StepOrdinal(Args[0], -1));
  if SameText(Name, 'Succ') then Exit(StepOrdinal(Args[0], +1));
  if SameText(Name, 'Abs') then begin
    if IsFloatHint(Args[0].TypeHint) then
      Exit(MakeDouble(System.Abs(AsDouble(Args[0]))));
    Exit(MakeInt64(System.Abs(AsInt64(Args[0]))));
  end;
  // Chr yields a Char rather than the AnsiChar of its RTL declaration: in a
  // Unicode debuggee that is what the value is compared and displayed against.
  if SameText(Name, 'Chr')   then Exit(MakeChar(Word(AsInt64(Args[0]) and $FFFF)));
  if SameText(Name, 'Trunc') then Exit(MakeInt64(System.Trunc(AsDouble(Args[0]))));
  if SameText(Name, 'Round') then Exit(MakeInt64(System.Round(AsDouble(Args[0]))));
  if SameText(Name, 'Int')   then Exit(MakeDouble(System.Int(AsDouble(Args[0]))));
  if SameText(Name, 'Frac')  then Exit(MakeDouble(System.Frac(AsDouble(Args[0]))));
  if SameText(Name, 'UpperCase') then Exit(ChangeAsciiCase(Args[0], True));
  if SameText(Name, 'LowerCase') then Exit(ChangeAsciiCase(Args[0], False));
  if SameText(Name, 'Length') then begin
    if IsStringTypeHint(Args[0].TypeHint) then Exit(StringLength(Args[0]));
    if Args[0].TypeHint.StartsWith('TArray<', True) or
       Args[0].TypeHint.StartsWith('array of ', True) then
      Exit(DynArrayLength(Args[0]));
    // TD32 surfaces a dynamic array as `^Element` (no TArray<> name). Its
    // runtime length still lives at [data-ptr - 8].
    if Args[0].TypeHint.StartsWith('^', True) then
      Exit(DynArrayLength(Args[0]));
    // A static array's length is its declared extent, known without reading the
    // target -- and the three intrinsics must agree about what an array is.
    var SLos, SHis: TArray<Integer>;
    var SElem: string;
    if ParseStaticArrayDims(Args[0].TypeHint, SLos, SHis, SElem) and (Length(SLos) > 0) then
      Exit(MakeInt64(Int64(SHis[0]) - Int64(SLos[0]) + 1));
    Exit(InvalidValue(Format('<Length: type "%s" unsupported>', [Args[0].TypeHint])));
  end;
  if SameText(Name, 'SizeOf') then begin
    // Same rule as an array element's stride, and for the same reason: a
    // record / set / static array is as wide as itself, while a string, class
    // or interface is a pointer-sized handle -- which is also what Delphi's
    // SizeOf reports for them. PrimTypeSize alone answered 8 (x64) or 4 (x86)
    // for a 7-byte packed record.
    var DeclaredSize: Integer;
    if (FDebugInfo <> nil) and (FDebugInfo.LookupTypeKind(Args[0].TypeHint) in [TK_RECORD, TK_MRECORD]) and
       not (FDebugInfo.GetTypeSize(Args[0].TypeHint, DeclaredSize) and (DeclaredSize > 0)) then
      Exit(InvalidValue(Format('<SizeOf: the loaded debug information does not say the size of %s>', [Args[0].TypeHint])));
    Exit(MakeInt64(ElementStride(Args[0].TypeHint)));
  end;
  if SameText(Name, 'Ord')  then Exit(MakeInt64(MaskByType(Args[0].RawValue, Args[0].TypeHint)));
  if SameText(Name, 'Low')  then Exit(OrdinalLimit(Args[0], False));
  if SameText(Name, 'High') then Exit(OrdinalLimit(Args[0], True));
  Result := InvalidValue(Format('<intrinsic "%s" not implemented>', [Name]));
end;

// Allocates a fresh remote string holding L+R and returns a TExprValue
// pointing at it. Used by the `+` operator when both operands look like
// text (handled in ApplyArith).
function TExprEvaluator.ConcatStrings(const L, R: TExprValue): TExprValue;
var
  LeftStr, RightStr, Reason: string;
  Ptr: UInt64;
begin
  if not TryReadTextOperand(L, LeftStr, Reason) then
    Exit(InvalidValue(Format('<concat: left operand %s>', [Reason])));
  if not TryReadTextOperand(R, RightStr, Reason) then
    Exit(InvalidValue(Format('<concat: right operand %s>', [Reason])));
  if not FDebugger.AllocateRemoteString(LeftStr + RightStr,
       'UnicodeString', Ptr) then
    Exit(InvalidValue('<concat: alloc failed>'));
  Result := Default(TExprValue);
  Result.TypeHint := 'UnicodeString';
  Result.RawValue := Ptr;
  Result.Size     := 8;
  Result.IsValid  := True;
end;

function TExprEvaluator.ShownType(const V: TExprValue): string;
begin
  // TD32 spells a dynamic array as a pointer to its element.
  if (V.ValueKind = TK_DYNARRAY) and V.TypeHint.StartsWith('^') then
    Exit('array of ' + V.TypeHint.Substring(1));
  Result := V.TypeHint;
end;

function TExprEvaluator.OperandClassOf(const V: TExprValue): TOperandClass;
begin
  if V.IsSet then
    Exit(ocSet);
  if V.IsPointerSum then
    Exit(ocPointer);
  // What a .rsm calls the pointer types of the RTL, without saying what they are.
  for var Name in ['PChar', 'PWideChar', 'PAnsiChar', 'PByte', 'PInteger', 'PCardinal', 'PWord', 'PInt64', 'PPointer'] do
    if SameText(V.TypeHint, Name) then
      Exit(ocPointer);
  for var Name in ['Boolean', 'ByteBool', 'WordBool', 'LongBool'] do
    if SameText(V.TypeHint, Name) then
      Exit(ocBoolean);
  if IsFloatHint(V.TypeHint) then
    Exit(ocFloat);
  if IsStringValue(V) then
    Exit(ocString);
  var Kind := V.ValueKind;
  if V.TypeHint.StartsWith('^') then begin
    if Kind = TK_DYNARRAY then
      Exit(ocOther);
    Exit(ocPointer);
  end;
  if IsStaticArrayHint(V.TypeHint) or SameText(V.TypeHint, 'procedure of object') then
    Exit(ocOther);
  if TypeNameToKind(V.TypeHint) <> TK_UNKNOWN then
    Kind := TypeNameToKind(V.TypeHint);
  case Kind of
    TK_UNKNOWN: begin
      Result := ocUnknown;
      if (V.RawValue <> 0) and (FRtti <> nil) and FRtti.IsClassInstance(V.RawValue) then
        Result := ocOther;
    end;
    TK_INTEGER, TK_INT64:  Result := ocInteger;
    TK_CHAR, TK_WCHAR:     Result := ocChar;
    TK_SET:                Result := ocSet;
    TK_POINTER:            Result := ocPointer;
  else
    Result := ocOther;     // objects, interfaces, records, arrays, enumerations, Variants
  end;
end;

// The combinations Delphi accepts, and of those the ones this evaluator can
// compute: a Variant, a record with operators and an array to append to are not
// numbers it could read. An operand of a type nothing describes may be an alias of
// a number, and is taken for one, next to a number only.
function TExprEvaluator.OperatorApplies(const L, R: TExprValue; const Op: string): Boolean;
const
  NUMBERS  = [ocInteger, ocFloat, ocUnknown];
  INTEGERS = [ocInteger, ocUnknown];
  TEXT     = [ocString, ocChar];
begin
  var Left  := OperandClassOf(L);
  var Right := OperandClassOf(R);
  if (Op = 'and') or (Op = 'or') or (Op = 'xor') then
    Exit(([Left, Right] <= INTEGERS) or ([Left, Right] = [ocBoolean]));
  if (Op = 'div') or (Op = 'mod') or (Op = 'shl') or (Op = 'shr') then
    Exit([Left, Right] <= INTEGERS);
  if [Left, Right] <= NUMBERS then
    Exit(True);
  if Op = '/' then
    Exit(False);
  if [Left, Right] = [ocSet] then
    Exit(True);
  if Op = '+' then
    Exit(([Left, Right] <= TEXT) or
      ((Left = ocPointer) and (Right in INTEGERS)) or ((Right = ocPointer) and (Left in INTEGERS)));
  Result := (Op = '-') and (Left = ocPointer) and (Right in INTEGERS + [ocPointer]);
end;

function TExprEvaluator.RefusedOperands(const L, R: TExprValue; const Op: string): TExprValue;
begin
  Result := InvalidValue(Format('<operator "%s" cannot be applied to "%s" and "%s">', [Op, ShownType(L), ShownType(R)]));
end;

// Arithmetic operators. Promotes to Double if either side is float (except
// integer-only ops `div`, `mod`, `shl`, `shr` which require integers).
// `+` between two strings is handled here too (ConcatStrings).
function TExprEvaluator.ApplyArith(const L, R: TExprValue; const Op: string): TExprValue;
var
  LL, RR, Z: Int64;
  LD, RD, ZD: Double;
begin
  if IsUntyped(L) then
    Exit(UntypedValue(L));
  if IsUntyped(R) then
    Exit(UntypedValue(R));
  if not OperatorApplies(L, R, Op) then
    Exit(RefusedOperands(L, R, Op));
  // Set algebra -- Pascal operators on two set operands: `+` union, `-`
  // difference, `*` intersection. Both sides carry a bitmask in RawValue.
  if OperandClassOf(L) = ocSet then begin
    if Max(ElementStride(L.TypeHint), ElementStride(R.TypeHint)) > SizeOf(L.RawValue) then
      Exit(InvalidValue(Format('<operator "%s": a set of more than %d bytes is not supported>', [Op, SizeOf(L.RawValue)])));
    var SetMask: UInt64;
    if      Op = '+' then SetMask := L.RawValue or R.RawValue
    else if Op = '-' then SetMask := L.RawValue and not R.RawValue
    else if Op = '*' then SetMask := L.RawValue and R.RawValue
    else Exit(InvalidValue(Format('<set operator "%s" not supported>', [Op])));
    Result          := L;   // preserve set type hint
    Result.IsSet    := True;
    Result.RawValue := SetMask;
    Result.Address  := 0;   // computed rvalue
    Exit;
  end;

  if OperandClassOf(L) in [ocString, ocChar] then
    Exit(ConcatStrings(L, R));

  // Float promotion -- any operand floaty (and op is not a strict-int one)
  // -> compute in Double.
  if (IsFloatHint(L.TypeHint) or IsFloatHint(R.TypeHint)) and
     (Op <> 'div') and (Op <> 'mod') and (Op <> 'shl') and (Op <> 'shr') then begin
    LD := AsDouble(L);
    RD := AsDouble(R);
    if      Op = '+' then ZD := LD + RD
    else if Op = '-' then ZD := LD - RD
    else if Op = '*' then ZD := LD * RD
    else if Op = '/' then begin
      if RD = 0 then Exit(InvalidValue('<division by zero>'));
      ZD := LD / RD;
    end else
      Exit(InvalidValue(Format('<float "%s" not supported>', [Op])));
    Exit(MakeDouble(ZD));
  end;

  // Int64 path -- including `/` which always promotes to Double in Pascal.
  if Op = '/' then begin
    LD := AsDouble(L);
    RD := AsDouble(R);
    if RD = 0 then Exit(InvalidValue('<division by zero>'));
    Exit(MakeDouble(LD / RD));
  end;

  LL := AsInt64(L);
  RR := AsInt64(R);
  if      Op = '+'   then Z := LL + RR
  else if Op = '-'   then Z := LL - RR
  else if Op = '*'   then Z := LL * RR
  else if Op = 'div' then begin
    if RR = 0 then Exit(InvalidValue('<div by zero>'));
    Z := LL div RR;
  end
  else if Op = 'mod' then begin
    if RR = 0 then Exit(InvalidValue('<mod by zero>'));
    Z := LL mod RR;
  end
  else if Op = 'shl' then Z := LL shl RR
  else if Op = 'shr' then Z := LL shr RR
  else
    Exit(InvalidValue(Format('<int op "%s" not supported>', [Op])));
  Result := MakeInt64(Z);
  Result.IsPointerSum := (OperandClassOf(L) = ocPointer) <> (OperandClassOf(R) = ocPointer);
end;

// Boolean / bitwise operators. With Boolean operands -> logical; with
// integer operands -> bitwise. Pascal-style.
function TExprEvaluator.ApplyBoolean(const L, R: TExprValue; const Op: string): TExprValue;
var
  LB, RB: Boolean;
  LL, RR, Z: Int64;
begin
  if IsUntyped(L) then
    Exit(UntypedValue(L));
  if IsUntyped(R) then
    Exit(UntypedValue(R));
  if not OperatorApplies(L, R, Op) then
    Exit(RefusedOperands(L, R, Op));
  if OperandClassOf(L) = ocBoolean then begin
    LB := MaskByType(L.RawValue, L.TypeHint) <> 0;
    RB := MaskByType(R.RawValue, R.TypeHint) <> 0;
    if      Op = 'and' then Result := MakeBool(LB and RB)
    else if Op = 'or'  then Result := MakeBool(LB or  RB)
    else if Op = 'xor' then Result := MakeBool(LB xor RB)
    else                    Result := InvalidValue(Format('<bool "%s" unsupported>', [Op]));
    Exit;
  end;
  // Integer / bitwise.
  LL := AsInt64(L);
  RR := AsInt64(R);
  if      Op = 'and' then Z := LL and RR
  else if Op = 'or'  then Z := LL or  RR
  else if Op = 'xor' then Z := LL xor RR
  else                    Exit(InvalidValue(Format('<bitwise "%s" unsupported>', [Op])));
  Result := MakeInt64(Z);
end;

function TExprEvaluator.IsStringValue(const V: TExprValue): Boolean;
begin
  if IsStringTypeHint(V.TypeHint) then
    Exit(True);
  if SameText(V.TypeHint, 'ShortString') then
    Exit(True);
  Result := TypeNameToKind(V.TypeHint) = TK_STRING;   // `string[N]` aliases
end;

function TExprEvaluator.TryReadTextOperand(const V: TExprValue; out S: string;
  out Reason: string): Boolean;
const
  // Same ceiling ConcatStrings works to. Beyond it the value is refused rather
  // than truncated: a truncated read compares equal to the wrong things.
  MAX_STR_LEN = 65536;

  // Delphi long strings all put their length in the 4 bytes below the character
  // data; UnicodeString counts ELEMENTS and a WideString (an OLE BSTR) counts
  // BYTES, which is the whole difference between the two.
  function ReadUtf16(Ptr: UInt64; LengthIsBytes: Boolean): Boolean;
  var
    RawLen: Integer;
    Buf:    TBytes;
  begin
    if Ptr = 0 then
      Exit(True);                       // a nil handle IS the empty string
    if not FDebugger.ReadProcessMemoryAt(Ptr - 4, @RawLen, 4) then begin
      Reason := Format('string at 0x%x could not be read', [Ptr]);
      Exit(False);
    end;
    var CharCount := RawLen;
    if LengthIsBytes then
      CharCount := RawLen div SizeOf(WideChar);
    if CharCount = 0 then
      Exit(True);
    if (CharCount < 0) or (CharCount > MAX_STR_LEN) then begin
      Reason := Format('string at 0x%x claims %d characters', [Ptr, CharCount]);
      Exit(False);
    end;
    SetLength(Buf, CharCount * 2);
    if not FDebugger.ReadProcessMemoryAt(Ptr, @Buf[0], CharCount * 2) then begin
      Reason := Format('string body at 0x%x could not be read', [Ptr]);
      Exit(False);
    end;
    S := TEncoding.Unicode.GetString(Buf);
    Result := True;
  end;

  // An AnsiString carries its own code page in TStrRec (a Word at Ptr-12).
  // Decoding a UTF8String or a non-system-page AnsiString with the machine's
  // ANSI page produces different characters, and therefore a different answer.
  function ReadAnsi(Ptr: UInt64): Boolean;
  var
    RawLen: Integer;
    CP:     Word;
    Buf:    TBytes;
  begin
    if Ptr = 0 then
      Exit(True);
    if not FDebugger.ReadProcessMemoryAt(Ptr - 4, @RawLen, 4) then begin
      Reason := Format('string at 0x%x could not be read', [Ptr]);
      Exit(False);
    end;
    if RawLen = 0 then
      Exit(True);
    if (RawLen < 0) or (RawLen > MAX_STR_LEN) then begin
      Reason := Format('string at 0x%x claims %d bytes', [Ptr, RawLen]);
      Exit(False);
    end;
    SetLength(Buf, RawLen);
    if not FDebugger.ReadProcessMemoryAt(Ptr, @Buf[0], RawLen) then begin
      Reason := Format('string body at 0x%x could not be read', [Ptr]);
      Exit(False);
    end;
    CP := 0;
    FDebugger.ReadProcessMemoryAt(Ptr - 12, @CP, SizeOf(CP));
    var Enc: TEncoding;
    case CP of
      65001: Enc := TEncoding.UTF8;
      1200:  Enc := TEncoding.Unicode;
      0, $FFFF: Enc := TEncoding.ANSI;   // CP_ACP / CP_NONE (RawByteString)
    else
      try
        Enc := TEncoding.GetEncoding(CP);
      except
        Enc := TEncoding.ANSI;           // code page not installed on this machine
      end;
    end;
    try
      S := Enc.GetString(Buf);
    finally
      if not TEncoding.IsStandardEncoding(Enc) then
        Enc.Free;
    end;
    Result := True;
  end;

  // A ShortString lives INLINE: a length byte followed by that many AnsiChars,
  // so it is read from the value's address rather than through a handle.
  function ReadShort: Boolean;
  var
    Len: Byte;
    Buf: TBytes;
  begin
    if V.Address = 0 then begin
      Reason := 'a ShortString has no address in this expression';
      Exit(False);
    end;
    if not ReadU8(V.Address, Len) then begin
      Reason := Format('ShortString at 0x%x could not be read', [V.Address]);
      Exit(False);
    end;
    if Len = 0 then
      Exit(True);
    SetLength(Buf, Len);
    if not FDebugger.ReadProcessMemoryAt(V.Address + 1, @Buf[0], Len) then begin
      Reason := Format('ShortString body at 0x%x could not be read', [V.Address]);
      Exit(False);
    end;
    S := TEncoding.ANSI.GetString(Buf);
    Result := True;
  end;

begin
  S      := '';
  Reason := '';
  var Kind := TypeNameToKind(V.TypeHint);
  // Delphi stores the empty string as a nil pointer, so `S = nil` and `S = ''`
  // ask the same question. Accepting it keeps working what used to work by
  // accident when this comparison was a pointer comparison.
  if (Kind = TK_POINTER) and (V.RawValue = 0) then
    Exit(True);
  case Kind of
    // An AnsiChar's byte is taken as its code point. Beyond ASCII that is the
    // Latin-1 reading rather than the machine's ANSI page -- a single character
    // carries no code page of its own to consult.
    TK_CHAR:  begin S := Char(Byte(V.RawValue and $FF));   Exit(True); end;
    TK_WCHAR: begin S := Char(Word(V.RawValue and $FFFF)); Exit(True); end;
    TK_USTRING: Exit(ReadUtf16(V.RawValue, False));
    TK_WSTRING: Exit(ReadUtf16(V.RawValue, True));
    TK_LSTRING: Exit(ReadAnsi(V.RawValue));
    TK_STRING:  Exit(ReadShort);
  end;
  if SameText(V.TypeHint, 'ShortString') then
    Exit(ReadShort);
  Reason := Format('"%s" is not text', [V.TypeHint]);
  Result := False;
end;

function TExprEvaluator.CompareAsText(const L, R: TExprValue;
  const Op: string): TExprValue;
var
  LeftText, RightText, Reason: string;
begin
  if not TryReadTextOperand(L, LeftText, Reason) then
    Exit(InvalidValue(Format('<cannot compare as text: left operand %s>', [Reason])));
  if not TryReadTextOperand(R, RightText, Reason) then
    Exit(InvalidValue(Format('<cannot compare as text: right operand %s>', [Reason])));
  // ORDINAL comparison, which is what Delphi's own =, <>, <, <=, >, >= do for
  // strings. A locale-aware collation would answer differently for accented and
  // mixed-case text, and would not be what the debuggee's own code decided.
  var Ordering := CompareStr(LeftText, RightText);
  if      Op = '='  then Result := MakeBool(Ordering =  0)
  else if Op = '<>' then Result := MakeBool(Ordering <> 0)
  else if Op = '<'  then Result := MakeBool(Ordering <  0)
  else if Op = '<=' then Result := MakeBool(Ordering <= 0)
  else if Op = '>'  then Result := MakeBool(Ordering >  0)
  else if Op = '>=' then Result := MakeBool(Ordering >= 0)
  else Result := InvalidValue(Format('<string comparison "%s" not supported>', [Op]));
end;

function TExprEvaluator.ApplyCompare(const L, R: TExprValue; const Op: string): TExprValue;

  function CompareInt64Op(LL, RR: Int64): Boolean;
  begin
    if      Op = '='  then Result := LL =  RR
    else if Op = '<>' then Result := LL <> RR
    else if Op = '<'  then Result := LL <  RR
    else if Op = '<=' then Result := LL <= RR
    else if Op = '>'  then Result := LL >  RR
    else if Op = '>=' then Result := LL >= RR
    else                    Result := False;
  end;

  function CompareDoubleOp(LL, RR: Double): Boolean;
  begin
    if      Op = '='  then Result := LL =  RR
    else if Op = '<>' then Result := LL <> RR
    else if Op = '<'  then Result := LL <  RR
    else if Op = '<=' then Result := LL <= RR
    else if Op = '>'  then Result := LL >  RR
    else if Op = '>=' then Result := LL >= RR
    else                    Result := False;
  end;

begin
  if IsUntyped(L) then
    Exit(UntypedValue(L));
  if IsUntyped(R) then
    Exit(UntypedValue(R));
  // A string operand's RawValue is a HEAP POINTER. Comparing those answers a
  // question nobody asked and answers it wrongly: `S = 'abc'` compared S's
  // allocation with the freshly allocated literal's, so it was False whatever S
  // held, and so was `S1 = S2` for two equal strings. Delphi's relational
  // operators on strings compare characters; so does this.
  if IsStringValue(L) or IsStringValue(R) then
    Exit(CompareAsText(L, R, Op));
  if IsFloatHint(L.TypeHint) or IsFloatHint(R.TypeHint) then
    Result := MakeBool(CompareDoubleOp(AsDouble(L), AsDouble(R)))
  else
    Result := MakeBool(CompareInt64Op(AsInt64(L), AsInt64(R)));
end;

function TExprEvaluator.ParseExpr: TExprValue;
begin
  Inc(FDepth);
  try
    if FDepth > MAX_EXPR_NESTING then
      Exit(InvalidValue(Format('<expression nested deeper than %d levels>',
        [MAX_EXPR_NESTING])));
    Result := ParseCmp;
  finally
    Dec(FDepth);
  end;
end;

function TExprEvaluator.ParseCmp: TExprValue;

  function TryReadCompareOp(out Op: string): Boolean;
  begin
    Op := '';
    SkipWS;
    if FPos > Length(FExpr) then Exit(False);
    if FPos + 1 <= Length(FExpr) then begin
      var Two := Copy(FExpr, FPos, 2);
      if (Two = '<=') or (Two = '>=') or (Two = '<>') then begin
        Op := Two;
        Inc(FPos, 2);
        Exit(True);
      end;
    end;
    if CharInSet(FExpr[FPos], ['=', '<', '>']) then begin
      Op := FExpr[FPos];
      Inc(FPos);
      Exit(True);
    end;
    Result := False;
  end;

var
  Lhs, Rhs: TExprValue;
  Op: string;
  ClassName: string;
begin
  Lhs := ParseAdd;
  if not Lhs.IsValid then Exit(Lhs);
  // `instance is TFoo` / `instance as TFoo` -- handled at the comparison
  // level: bind tighter than boolean ops, looser than arithmetic.
  if MatchKeyword('is') then begin
    SkipWS;
    ClassName := ScanIdent;
    if ClassName = '' then Exit(InvalidValue('<expected class name after "is">'));
    if FRtti = nil then Exit(InvalidValue('<no RTTI for "is">'));
    Exit(MakeBool(FRtti.IsInstanceOf(Lhs.RawValue, ClassName)));
  end;
  if MatchKeyword('as') then begin
    SkipWS;
    ClassName := ScanIdent;
    if ClassName = '' then Exit(InvalidValue('<expected class name after "as">'));
    if FRtti = nil then Exit(InvalidValue('<no RTTI for "as">'));
    if not FRtti.IsInstanceOf(Lhs.RawValue, ClassName) then
      Exit(InvalidValue(Format('<"as" failed: not a %s>', [ClassName])));
    Result := Lhs;
    Result.TypeHint := ClassName;
    Exit;
  end;
  // `x in S` -- set membership. Lhs is an ordinal (enum element or small
  // integer); Rhs is a set value whose RawValue is the bit mask. Sets larger
  // than 64 elements are not supported by this evaluator (consistent with
  // the set-literal builder in ParseUnary, which also accumulates into a
  // 64-bit mask).
  if MatchKeyword('in') then begin
    Rhs := ParseAdd;
    if not Rhs.IsValid then Exit(Rhs);
    Exit(IsMember(Lhs.RawValue, Rhs));
  end;
  if not TryReadCompareOp(Op) then Exit(Lhs);
  Rhs := ParseAdd;
  if not Rhs.IsValid then Exit(Rhs);
  Result := ApplyCompare(Lhs, Rhs, Op);
end;

// Additive level -- which in Delphi also carries `or` and `xor`.
function TExprEvaluator.ParseAdd: TExprValue;
begin
  Result := ParseMul;
  if not Result.IsValid then Exit;
  while True do begin
    SkipWS;
    var Op: string := '';
    var IsBooleanOp := False;
    if MatchKeyword('or') then begin
      Op := 'or';  IsBooleanOp := True;
    end
    else if MatchKeyword('xor') then begin
      Op := 'xor'; IsBooleanOp := True;
    end
    else if FPos > Length(FExpr) then
      Break
    else if FExpr[FPos] = '+' then begin
      Op := '+'; Inc(FPos);
    end
    else if FExpr[FPos] = '-' then begin
      Op := '-'; Inc(FPos);
    end
    else
      Break;
    var Rhs := ParseMul;
    if not Rhs.IsValid then Exit(Rhs);
    if IsBooleanOp then
      Result := ApplyBoolean(Result, Rhs, Op)
    else
      Result := ApplyArith(Result, Rhs, Op);
    if not Result.IsValid then Exit;
  end;
end;

// Multiplicative level -- which in Delphi also carries `and`.
function TExprEvaluator.ParseMul: TExprValue;
begin
  Result := ParseUnary;
  if not Result.IsValid then Exit;
  while True do begin
    SkipWS;
    var Op: string := '';
    var IsBooleanOp := False;
    if MatchKeyword('and') then begin
      Op := 'and'; IsBooleanOp := True;
    end
    else if MatchKeyword('div') then Op := 'div'
    else if MatchKeyword('mod') then Op := 'mod'
    else if MatchKeyword('shl') then Op := 'shl'
    else if MatchKeyword('shr') then Op := 'shr'
    else if FPos > Length(FExpr) then
      Break
    else if FExpr[FPos] = '*' then begin
      Op := '*'; Inc(FPos);
    end
    else if FExpr[FPos] = '/' then begin
      Op := '/'; Inc(FPos);
    end
    else
      Break;
    var Rhs := ParseUnary;
    if not Rhs.IsValid then Exit(Rhs);
    if IsBooleanOp then
      Result := ApplyBoolean(Result, Rhs, Op)
    else
      Result := ApplyArith(Result, Rhs, Op);
    if not Result.IsValid then Exit;
  end;
end;

// Guarded for depth as well as ParseExpr: `-` and `not` recurse straight back
// into this function without passing through ParseExpr, so `not not not ...`
// would otherwise be unbounded on its own.
function TExprEvaluator.ParseUnary: TExprValue;
begin
  Inc(FDepth);
  try
    if FDepth > MAX_EXPR_NESTING then
      Exit(InvalidValue(Format('<expression nested deeper than %d levels>',
        [MAX_EXPR_NESTING])));
    Result := ParseUnaryInner;
  finally
    Dec(FDepth);
  end;
end;

function TExprEvaluator.ParseUnaryInner: TExprValue;
var
  Inner: TExprValue;
  Ptr:   UInt64;
  V:     UInt64;
begin
  SkipWS;
  // @ expr  ->  address-of
  if MatchChar('@') then begin
    // The SUFFIX CHAIN belongs to the operand: `@Rec.Field`, `@Arr[I]` and
    // `@(expr)` all name the address of what the whole chain denotes, not the
    // address of the identifier it starts with. Without ApplySuffixes here the
    // parser stopped after the first identifier and reported the rest as an
    // unexpected token -- which made every "watch the address of an array
    // element" expression unusable.
    Inner := ApplySuffixes(ParsePrimary);
    if not Inner.IsValid then
      Exit(Inner);
    Result          := Default(TExprValue);
    Result.TypeHint := 'Pointer';
    Result.RawValue := Inner.Address;
    if Inner.IsObjectItself then
      Result.RawValue := Inner.RawValue;
    Result.IsValid  := Result.RawValue <> 0;
    Result.Size     := 8;
    Exit;
  end;
  // `[ ... ]` is overloaded: (a) `[expr]` dereferences a pointer; (b)
  // `[]` / `[a, b, ...]` is a Pascal set literal. Disambiguate by
  // peeking past the opening bracket: empty `[]` and `[ident, ...]`
  // where `ident` is a known enum value go down the set path; anything
  // else is treated as deref.
  if (FPos <= Length(FExpr)) and (FExpr[FPos] = '[') and
     LooksLikeSetLiteral then
    Exit(ParseSetLiteral);
  // [ expr ]  ->  read 8 bytes at address given by expr
  if MatchChar('[') then begin
    Inner := ParseExpr;
    // Inner failure first, for the same reason as the `)` case above.
    if not Inner.IsValid then
      Exit(Inner);
    if not MatchChar(']') then
      Exit(InvalidValue('<missing ] in dereference>'));
    Ptr := Inner.RawValue;
    if not ReadU64(Ptr, V) then
      Exit(InvalidValue(Format('<read failed @ 0x%x>', [Ptr])));
    Result          := Default(TExprValue);
    Result.TypeHint := 'UInt64';
    Result.RawValue := V;
    Result.Address  := Ptr;
    Result.IsValid  := True;
    Result.Size     := 8;
    Exit;
  end;
  // -expr  ->  unary minus
  if MatchChar('-') then begin
    Inner := ParseUnary;
    if not Inner.IsValid then Exit(Inner);
    if IsUntyped(Inner) then
      Exit(UntypedValue(Inner));
    if not (OperandClassOf(Inner) in [ocInteger, ocFloat, ocUnknown]) then
      Exit(InvalidValue(Format('<operator "-" cannot be applied to "%s">', [ShownType(Inner)])));
    if IsFloatHint(Inner.TypeHint) then
      Exit(MakeDouble(-AsDouble(Inner)));
    Exit(MakeInt64(-AsInt64(Inner)));
  end;
  // not expr  ->  logical / bitwise complement
  if MatchKeyword('not') then begin
    Inner := ParseUnary;
    if not Inner.IsValid then Exit(Inner);
    if IsUntyped(Inner) then
      Exit(UntypedValue(Inner));
    if OperandClassOf(Inner) = ocBoolean then
      Exit(MakeBool(MaskByType(Inner.RawValue, Inner.TypeHint) = 0));
    if not (OperandClassOf(Inner) in [ocInteger, ocUnknown]) then
      Exit(InvalidValue(Format('<operator "not" cannot be applied to "%s">', [ShownType(Inner)])));
    Exit(MakeInt64(not AsInt64(Inner)));
  end;
  Result := ApplySuffixes(ParsePrimary);
end;

function TExprEvaluator.ParseStringLiteral(out S: string): Boolean;
var
  Buf: TStringBuilder;
begin
  Result := False;
  S := '';
  if (FPos > Length(FExpr)) or (FExpr[FPos] <> '''') then Exit;
  Inc(FPos);
  Buf := TStringBuilder.Create;
  try
    while FPos <= Length(FExpr) do begin
      if FExpr[FPos] = '''' then begin
        // Doubled '' means literal apostrophe.
        if (FPos + 1 <= Length(FExpr)) and (FExpr[FPos + 1] = '''') then begin
          Buf.Append('''');
          Inc(FPos, 2);
        end else begin
          Inc(FPos);
          S := Buf.ToString;
          Exit(True);
        end;
      end else begin
        Buf.Append(FExpr[FPos]);
        Inc(FPos);
      end;
    end;
  finally
    Buf.Free;
  end;
end;

function TExprEvaluator.IsLocalOrMember(const Name: string): Boolean;
begin
  var Known: TLocalValue;
  if FDebugger.EvaluateLocalName(Name, Known) then
    Exit(True);
  var SelfValue: TExprValue;
  Result := TrySelfWithMember(Name, False, SelfValue);
end;

function TExprEvaluator.TryParseArguments(Closing: Char; out Args: TArray<TExprValue>; out Failure: TExprValue): Boolean;
begin
  Args    := nil;
  Failure := Default(TExprValue);
  SkipWS;
  if (FPos <= Length(FExpr)) and (FExpr[FPos] <> Closing) then
    repeat
      var Arg := ParseExpr;
      if Arg.IsValid and IsUntyped(Arg) then
        Arg := UntypedValue(Arg);
      if not Arg.IsValid then begin
        Failure := Arg;
        Exit(False);
      end;
      Args := Args + [Arg];
      SkipWS;
    until not MatchChar(',');
  Result := MatchChar(Closing);
  if not Result then
    Failure := InvalidValue(Format('<missing %s>', [Closing]));
end;

function TExprEvaluator.HasMethod(const Instance: TExprValue; const Name: string): Boolean;
// Not every format lists the methods of a class; each has their symbols.
begin
  var Members := MembersOf(Instance);
  var Found: TInstanceMember;
  if Members.TryFindDeclared(0,
       function(Member: TClassMember): Boolean
       begin
         Result := (Member.Kind = cmkMethod) and SameText(Member.Name, Name);
       end, Found) then
    Exit(True);
  for var Level in Members.Levels do begin
    // A qualified name that is not there is looked up by its last part too.
    var FuncVA: UInt64;
    var Routine: string;
    if FDebugger.TryResolveSymbolVA(Level.Name + '.' + Name, FuncVA) and
       FDebugInfo.RvaToFunctionName(FDebugger.VAToRva(FuncVA), Routine) and
       ('.' + Routine).EndsWith('.' + Level.Name + '.' + Name, True) then
      Exit(True);
  end;
  Result := False;
end;

function TExprEvaluator.TrySelfWithMember(const Name: string; MethodsOnly: Boolean; out SelfValue: TExprValue): Boolean;

  function IsInPlaceMember(const TypeName: string): Boolean;
  begin
    var Method: TInPlaceMethod;
    if FDebugInfo.TryGetInPlaceMethod(TypeName, Name, Method) then
      Exit(True);
    if MethodsOnly then
      Exit(False);
    var Members: TArray<TClassMember>;
    if FDebugInfo.GetClassMembers(TypeName, Members) then
      for var M in Members do
        if SameText(M.Name, Name) then
          Exit(True);
    Result := False;
  end;

begin
  SelfValue := Default(TExprValue);
  var Known: TLocalValue;
  if (FDebugInfo = nil) or FDebugger.EvaluateLocalName(Name, Known) or not FDebugger.EvaluateLocalName('Self', Known) then
    Exit(False);
  SelfValue := ReceiverOf(LocalToExpr(Known));
  if IsStoredInPlace(SelfValue) then
    Exit(IsInPlaceMember(SelfValue.TypeHint));
  if not IsInstance(SelfValue) then
    Exit(False);
  var Found: TInstanceMember;
  Result := ((not MethodsOnly) and MembersOf(SelfValue).TryFind(Name, SelfValue.TypeHint, Found)) or
    HasMethod(SelfValue, Name);
end;

function TExprEvaluator.IsDataGlobal(const Name: string): Boolean;
begin
  Result := (FDebugInfo <> nil) and (FDebugInfo.GlobalsNamed(Name) <> nil);
end;

function TExprEvaluator.TryUnitQualified(const First: string; out Value: TExprValue): Boolean;
// `Unit1.Total`, `Vcl.Forms.Application`. First has just been read; the longest
// dotted prefix that names a unit's variable is taken, and what follows it is
// left to the suffixes. The scoping is the language's: a local or a member of
// Self of the name of the unit hides the unit, and the name of a unit in use
// goes before the declarations of the other units.
var
  Parts: TArray<string>;
  Ends:  TArray<Integer>;

  procedure ReadParts;
  begin
    Parts := [First];
    Ends  := [FPos];
    var Start := FPos;
    while (FPos < Length(FExpr)) and (FExpr[FPos] = '.') and
          CharInSet(FExpr[FPos + 1], ['A'..'Z', 'a'..'z', '_']) do begin
      Inc(FPos);
      Parts := Parts + [ScanIdent];
      Ends  := Ends + [FPos];
    end;
    FPos := Start;
  end;

  function UnitOf(Last: Integer): string;
  begin
    Result := string.Join('.', Copy(Parts, 0, Last));
  end;

  function TryVariable(MayAbbreviate: Boolean): Boolean;
  begin
    for var Last := High(Parts) downto 1 do begin
      var Global: TLocalValue;
      var Refusal: string;
      if FDebugger.EvaluateUnitGlobal(UnitOf(Last), Parts[Last], MayAbbreviate, Global, Refusal) then begin
        FPos  := Ends[Last];
        Value := LocalToExpr(Global);
        Exit(True);
      end;
      if Refusal <> '' then begin
        Value := InvalidValue('<' + Refusal + '>');
        Exit(True);
      end;
    end;
    Result := False;
  end;

begin
  Value := Default(TExprValue);
  if (FPos >= Length(FExpr)) or (FExpr[FPos] <> '.') or (FDebugInfo = nil) then
    Exit(False);
  ReadParts;
  if (Length(Parts) < 2) or IsLocalOrMember(First) then
    Exit(False);
  if TryVariable(False) then
    Exit(True);
  if IsDataGlobal(First) then
    Exit(False);
  if TryVariable(True) then
    Exit(True);
  for var Last := High(Parts) downto 1 do
    if FDebugInfo.HasUnit(UnitOf(Last)) then begin
      Value := InvalidValue(Format('<%s.%s: the loaded debug information has no variable %1:s of unit %0:s>',
        [UnitOf(Last), Parts[Last]]));
      Exit(True);
    end;
  Result := False;
end;

function TExprEvaluator.ParsePrimary: TExprValue;

  // `#65` / `#$41`. Consumes nothing unless the whole form is there, so a bare
  // `#` still reaches the generic "unexpected character" path.
  function TryParseCharCode(out Code: Word): Boolean;
  var
    V: Int64;
  begin
    Result := False;
    if (FPos > Length(FExpr)) or (FExpr[FPos] <> '#') then
      Exit;
    var Save := FPos;
    Inc(FPos);
    if (not ScanIntLiteral(V)) or (V < 0) or (V > $FFFF) then begin
      FPos := Save;
      Exit;
    end;
    Code   := Word(V);
    Result := True;
  end;

  // A Pascal string constant is a SEQUENCE of quoted runs and character codes:
  // `'line'#13#10'next'` is one literal. A sequence that is exactly one
  // character code is a Char, which is what `C = #9` needs it to be.
  function ParseStringOrCharLiteral: TExprValue;
  var
    Buf:  string;
    Code: Word;
  begin
    var Parts     := 0;
    var LoneChar  := True;
    while FPos <= Length(FExpr) do begin
      if FExpr[FPos] = '''' then begin
        var Run: string;
        if not ParseStringLiteral(Run) then
          Exit(InvalidValue('<unterminated string literal>'));
        Buf      := Buf + Run;
        LoneChar := False;
        Inc(Parts);
      end
      else if TryParseCharCode(Code) then begin
        Buf := Buf + Char(Code);
        Inc(Parts);
      end
      else
        Break;
    end;
    if Parts = 0 then
      Exit(InvalidValue('<expected a string or character literal>'));
    if LoneChar and (Parts = 1) then begin
      Result          := Default(TExprValue);
      Result.TypeHint := 'Char';
      Result.RawValue := Ord(Buf[1]);
      Result.Size     := 2;
      Result.IsValid  := True;
      Exit;
    end;
    // A string constant has to EXIST in the debuggee: it may be passed on as a
    // call argument, and every consumer reads it back through a pointer.
    var Ptr: UInt64;
    if not FDebugger.AllocateRemoteString(Buf, 'UnicodeString', Ptr) then
      Exit(InvalidValue('<failed to allocate string literal in debuggee>'));
    Result          := Default(TExprValue);
    Result.TypeHint := 'UnicodeString';
    Result.RawValue := Ptr;
    Result.Size     := 8;
    Result.IsValid  := True;
  end;

  // Pascal float literal: digits, then a fraction and/or an exponent -- `1.5`,
  // `1e6`, `1.0e-3`. Rewinds and answers False for a plain integer, so the
  // integer parser still gets it.
  function TryParseFloatLiteral(out Value: Double): Boolean;

    procedure SkipDigits;
    begin
      while (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], ['0'..'9']) do
        Inc(FPos);
    end;

  begin
    Result := False;
    if (FPos > Length(FExpr)) or not CharInSet(FExpr[FPos], ['0'..'9']) then
      Exit;
    var Save := FPos;
    SkipDigits;
    var IsFloat := False;
    if (FPos < Length(FExpr)) and (FExpr[FPos] = '.') and
       CharInSet(FExpr[FPos + 1], ['0'..'9']) then begin
      Inc(FPos);
      SkipDigits;
      IsFloat := True;
    end;
    if (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], ['e', 'E']) then begin
      // Commit to the exponent only if it is complete: `1e` is not a literal,
      // and consuming the `e` would leave an identifier fragment behind.
      var AfterMantissa := FPos;
      Inc(FPos);
      if (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], ['+', '-']) then
        Inc(FPos);
      if (FPos <= Length(FExpr)) and CharInSet(FExpr[FPos], ['0'..'9']) then begin
        SkipDigits;
        IsFloat := True;
      end
      else
        FPos := AfterMantissa;
    end;
    if not IsFloat then begin
      FPos := Save;
      Exit;
    end;
    var FS := TFormatSettings.Create;
    FS.DecimalSeparator := '.';
    Result := TryStrToFloat(Copy(FExpr, Save, FPos - Save), Value, FS);
    if not Result then
      FPos := Save;
  end;

var
  IntV: Int64;
begin
  SkipWS;
  if FPos > Length(FExpr) then
    Exit(InvalidValue('<unexpected end of expression>'));

  // Parenthesised sub-expression
  if MatchChar('(') then begin
    Result := ParseExpr;
    // The INNER failure wins. Complaining about a missing `)` on top of it
    // replaces the real reason -- an unresolved name, a nesting bound -- with a
    // punctuation error the user cannot act on.
    if Result.IsValid and not MatchChar(')') then
      Result := InvalidValue('<missing )>');
    Exit;
  end;

  // String / character constant: 'text' (doubled '' for a literal apostrophe),
  // #65, and any run of the two.
  if (FExpr[FPos] = '''') or (FExpr[FPos] = '#') then
    Exit(ParseStringOrCharLiteral);

  // Float literal -- must be tried BEFORE integer parsing so that "1.5" is not
  // consumed as Int=1 followed by ".5".
  var FloatV: Double;
  if TryParseFloatLiteral(FloatV) then begin
    Result          := Default(TExprValue);
    Result.TypeHint := 'Double';
    Result.RawValue := PUInt64(@FloatV)^;
    Result.Size     := 8;
    Result.IsValid  := True;
    Exit;
  end;

  // Pascal, unlike C, requires a digit before the point. Said plainly, because
  // the alternative is a generic "unexpected character" that reads like a bug.
  if (FExpr[FPos] = '.') and (FPos < Length(FExpr)) and
     CharInSet(FExpr[FPos + 1], ['0'..'9']) then
    Exit(InvalidValue('<a Pascal float literal needs a digit before the point: ' +
      'write 0.5, not .5>'));

  // `$exception`, BEFORE the integer literal below. `$` opens a Pascal hex
  // literal, and `$e` is a valid one, so the literal scanner used to eat the
  // first two characters and leave `xception` as an unexpected token -- which
  // is why `$exception` worked only where a frontend intercepted the whole
  // string before the parser ever saw it, and never in a breakpoint condition.
  if MatchKeyword('$exception') then
    Exit(ResolveCurrentException);

  // Same treatment for the two TEB values, and for the same reason: `$l` is not
  // a hex digit, but keeping every `$pseudo` on one path means the next one
  // added cannot fall into the literal scanner by accident.
  if MatchKeyword('$lasterror') then
    Exit(ResolveThreadLastError(False));
  if MatchKeyword('$laststatus') then
    Exit(ResolveThreadLastError(True));

  // Integer literal (decimal, $HEX, 0xHEX)
  if CharInSet(FExpr[FPos], ['0'..'9', '$']) then begin
    if ScanIntLiteral(IntV) then begin
      Result              := Default(TExprValue);
      Result.IsIntLiteral := True;
      Result.TypeHint     := 'Int64';
      Result.RawValue := UInt64(IntV);
      Result.Size     := 8;
      Result.IsValid  := True;
      Exit;
    end;
  end;

  // Pascal keyword literals -- must be matched BEFORE generic identifier
  // resolution so `True` / `False` / `nil` don't shadow the keywords with
  // some variable that happens to share the name.
  if MatchKeyword('True')  then Exit(MakeBool(True));
  if MatchKeyword('False') then Exit(MakeBool(False));
  if MatchKeyword('nil')   then Exit(MakePointer(0));

  // `inherited Method[(args)]` -- static (non-virtual) call to the version of
  // Method declared in the PARENT of the current method's class. The current
  // class is Self's declared type; its parent comes from the class hierarchy.
  if MatchKeyword('inherited') then begin
    SkipWS;
    var MethodName := ScanIdent;
    if MethodName = '' then
      Exit(InvalidValue('<expected method name after inherited>'));
    var SelfLV: TLocalValue;
    if not FDebugger.EvaluateLocalName('Self', SelfLV) then
      Exit(InvalidValue('<inherited: no Self in scope>'));
    var SelfVal := ReceiverOf(LocalToExpr(SelfLV));
    var ParentClass := '';
    if (FDebugInfo = nil) or
       not FDebugInfo.GetParentClassName(SelfVal.TypeHint, ParentClass) then
      Exit(InvalidValue(Format('<inherited: parent of "%s" unknown>', [SelfVal.TypeHint])));
    var Args: TArray<TExprValue>;
    SetLength(Args, 0);
    SkipWS;
    if (FPos <= Length(FExpr)) and (FExpr[FPos] = '(') then begin
      Inc(FPos);
      SkipWS;
      if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ')') then
        repeat
          var A := ParseExpr;
          if not A.IsValid then Exit(A);
          Args := Args + [A];
          SkipWS;
        until not MatchChar(',');
      if not MatchChar(')') then
        Exit(InvalidValue('<missing ) in inherited call>'));
    end;
    Exit(ApplyMethodCall(SelfVal, MethodName, Args, ParentClass, '', 0, False, False, 0, 0, 0, {NonVirtual=}True));
  end;

  // Identifier. Three paths in order:
  //   * `Ident(arg, ...)` -- known type -> cast; built-in intrinsic -> eval.
  //     Free-proc / function calls are NOT yet wired (return-type
  //     dispatch is the same heuristic-prone problem the $2E method
  //     case faces; see docs/KNOWN_UNKNOWNS.md).
  //   * Local / global / register / qualified-name match -> return value.
  //   * Bare enum value (`wmPaused`) -> enum ordinal.
  if CharInSet(FExpr[FPos], ['A'..'Z', 'a'..'z', '_']) then begin
    var Name := ScanIdent;
    if TryUnitQualified(Name, Result) then
      Exit;
    SkipWS;
    if (FPos <= Length(FExpr)) and (FExpr[FPos] = '(') then begin
      Inc(FPos);
      var Args: TArray<TExprValue>;
      SetLength(Args, 0);
      SkipWS;
      if (FPos <= Length(FExpr)) and (FExpr[FPos] <> ')') then begin
        repeat
          var A := ParseExpr;
          if not A.IsValid then Exit(A);
          Args := Args + [A];
          SkipWS;
        until not MatchChar(',');
      end;
      if not MatchChar(')') then
        Exit(InvalidValue('<missing ) in call>'));
      if (Length(Args) = 1) and not IsBuiltinIntrinsic(Name) and (IsKnownTypeName(Name) or IsClassOf(Name, Args[0])) then
        Exit(ApplyCast(Name, Args[0]));
      for var Arg in Args do
        if IsUntyped(Arg) then
          Exit(UntypedValue(Arg));
      if IsBuiltinIntrinsic(Name) then
        Exit(ApplyIntrinsic(Name, Args));
      // A known intrinsic that this evaluator does not implement is refused HERE
      // rather than by symbol resolution: there is no symbol to find, and "not
      // found" reads as an accusation about the user's variable.
      var IntrinsicAdvice: string;
      if TryUnsupportedIntrinsicAdvice(Name, IntrinsicAdvice) then
        Exit(InvalidValue(IntrinsicAdvice));
      // A method of the object the frame is in: `Echo(3)` is `Self.Echo(3)`.
      var SelfValue: TExprValue;
      if TrySelfWithMember(Name, True, SelfValue) then
        Exit(ApplyMethodCall(SelfValue, Name, Args));
      // Free-procedure / function call. ApplyMethodCall detects the
      // "no receiver" case (Base.IsValid=False) and skips Self in the
      // call frame; return-type ABI dispatch comes from the proc's
      // `Result` local in the RSM $28 record, same as for methods.
      Exit(ApplyMethodCall(Default(TExprValue), Name, Args));
    end;
    // `Cells[2]` is `Self.Cells[2]`: the index is an argument of the getter, and
    // the property has no value to index.
    if (FPos <= Length(FExpr)) and (FExpr[FPos] = '[') then begin
      var Holder: TExprValue;
      var IndexedProp: TInstanceMember;
      if TrySelfWithMember(Name, False, Holder) and IsKnownIndexedProperty(Holder, Name, IndexedProp) then begin
        Inc(FPos);
        var Indices: TArray<TExprValue>;
        var Failure: TExprValue;
        if not TryParseArguments(']', Indices, Failure) then
          Exit(Failure);
        Exit(ApplyIndexedProperty(Holder, IndexedProp, Indices));
      end;
    end;
    // A bare CLASS name immediately followed by `.` is a class-reference member
    // access (`TFoo.ClassMethod`), not a data symbol. Return it as a type ref so
    // ApplySuffixes invokes the class method. Without this short-circuit,
    // ResolveIdent's EvaluateGlobalName code-resident fallback accepts the class
    // VMT symbol as a "global" and reads its bytes as data (garbage).
    if (FPos <= Length(FExpr)) and (FExpr[FPos] = '.') and (FDebugInfo <> nil) then begin
      var ClassMembersPeek: TArray<TClassMember>;
      if FDebugInfo.GetClassMembers(Name, ClassMembersPeek) then begin
        Result := Default(TExprValue);
        Result.TypeHint  := Name;
        Result.Size      := 8;
        Result.IsValid   := True;
        Result.IsTypeRef := True;
        Exit;
      end;
    end;
    var Resolved := ResolveIdent(Name);
    if Resolved.IsValid then Exit(Resolved);
    var EnumOrd: Integer;
    var EnumTypeName: string;
    if TryResolveEnumLiteral(Name, EnumOrd, EnumTypeName) then begin
      Result := Default(TExprValue);
      Result.TypeHint := EnumTypeName;
      Result.RawValue := UInt64(EnumOrd);
      Result.Size     := 1;
      Result.IsValid  := True;
      Exit;
    end;
    // Type-name as a value-less expression. Used by `SizeOf(Integer)`,
    // `Low(TWorkMode)`, etc. -- intrinsics that take a type rather than a
    // value. The TExprValue has only TypeHint + Size set; reading
    // RawValue is meaningless and intrinsic handlers know not to.
    if IsKnownTypeName(Name) then begin
      Result := Default(TExprValue);
      Result.TypeHint  := Name;
      Result.Size      := PrimTypeSize(Name);
      if Result.Size = 0 then Result.Size := 8;
      Result.IsValid   := True;
      Result.IsTypeRef := True;
      Exit;
    end;
    Exit(Resolved);  // propagate original "<X: not found>" message
  end;

  Result := InvalidValue(Format('<unexpected: "%s">', [FExpr[FPos]]));
end;

{ Public }

function TExprEvaluator.Evaluate(const Expr: string; out Val: TExprValue): Boolean;
begin
  FExpr := Trim(Expr);
  FPos  := 1;
  // Both budgets are per EXPRESSION, so they reset here rather than at Create:
  // an evaluator instance that is reused for a second expression starts fresh.
  FDepth     := 0;
  FCallCount := 0;
  FreeAndNil(FMembers);
  Val   := ParseExpr;
  SkipWS;
  // If input was not fully consumed, report a parse error.
  if (FPos <= Length(FExpr)) and Val.IsValid then
    Val := InvalidValue(Format('<unexpected token at %d: "%s">',
            [FPos, Copy(FExpr, FPos, 8)]));
  if IsUntyped(Val) and (Val.NoValue = '') then
    Val := UntypedValue(Val);
  Result := Val.IsValid;
end;

end.
