# Test Catalog

Living index of what the Debugger Tests cover and what is still uncovered.

Status legend:
- `[x]` covered by an automated test in `DebuggerTests.pas`
- `[ ]` known gap -- add a TestTarget proc + DUnitX assertion before fixing
       any bug in this area
- `[~]` partially covered (some aspect works, an edge case is missing)

Update this catalog in the same change set as the test or fix.

**Backlog as registered tests:** every edge case brainstormed is now a
named DUnitX test. Runnable ones are `[Test]` (green) or
`[Test] [Ignore('TODO-RED: ...')]` (real bug, root cause in the message).
Not-yet-feasible ones are `Test_BL_*` stubs: `[Ignore('TODO: ...')]` with
an `Assert.Fail('not implemented')` body, so removing `[Ignore]` forces a
real implementation. Run summary shows the live count
(`Tests Ignored : N`). Nothing is tracked only in prose.

---

## A. Local variable type display

### A.1 Primitives
- [x] Integer / LongInt / Int32 (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`,
      `Test_Types_ZeroInt_DisplaysZeroNotEmpty`)
- [x] Cardinal / UInt32 (`PrimitiveLocals_DisplayTheirValueAndDeclaredType` -- the fixture
      value is above MaxInt, so a signed read shows up as a negative). Ticked for
      years while NO fixture anywhere declared a Cardinal local
- [x] Byte / ShortInt (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`; ShortInt is
      negative in the fixture). No ShortInt local existed anywhere before it
- [x] Word / SmallInt (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`,
      `Test_Edge_NegSmallInt_Signed`)
- [x] Int64 / UInt64 (`PrimitiveLocals_DisplayTheirValueAndDeclaredType` -- the UInt64
      value is above MaxInt64, so a signed read wraps negative)
- [x] Single / Double / Currency (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`,
      `Test_Types_Single_Local_NotUpgradedToDateAlias`). No Currency local was
      readable by any test before it
- [x] Boolean (1-byte) (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`)
- [x] ByteBool / WordBool / LongBool (TD32 $0031 named-subrange NameIdx
      pickup -> declared alias preserved -> True/False display)
      (`Test_Types_ByteBool_True`, `Test_Types_WordBool_True`,
      `Test_Types_LongBool_True`)
- [x] AnsiChar / Char (WideChar) (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`).
      No AnsiChar local existed anywhere before it
- [x] AnsiString / UnicodeString (`PrimitiveLocals_DisplayTheirValueAndDeclaredType`). NOTE: an
      `AnsiString` local is currently REPORTED as `RawByteString` and so gets
      the hex/ascii rendering meant for that type -- TD32 tag `\` carries no
      public type name. Value and kind are right; see KNOWN_UNKNOWNS.md
- [x] ShortString (TD32 $0033 named-array NameIdx pickup + inline
      length-prefixed value decode) (`Test_Types_ShortString_Content`)
- [x] WideString (TD32 $0039 managed-type tag) (`Test_Types_WideString_Content`)
- [ ] RawByteString / UTF8String (covered for property GET; local display missing)
- [x] TDateTime (Double-backed) (`Test_Types_TDateTime_Local_NotPlainFloat`,
      `Test_Types_TDate_Local_RendersAsDate`, `Test_Types_TTime_Local_RendersAsTime`)
- [x] TGUID (16-byte record literal) (`Test_Types_TGUID_Display`)
- [ ] PChar / PAnsiChar / PWideChar with non-string content
- [x] PChar with string content (`^Char` alias) -- decoded via
      FormatStringByPointer extension (`Test_Types_PChar_StringContent`)
- [x] **Critical regression guard**: Integer = 1 next to zeroed
      neighbour locals must surface as Integer, not as varNull / TVarRec.
      Now enforced by `Test_Types_TrickyOne_NotMisDecodedAsVariant`
      (TVarRec augment denylist + Variant pattern slot-size guard).

### A.2 Enums and sets
- [x] Enum literal value display (`wmRunning`) (`Test_Types_Enum_DisplaysName`)
- [x] Set value display (`[wmRunning, wmIdle]`)
      (`Test_Types_NonEmptySet_Display`, `Test_Types_EmptySet_Display`)
- [x] Enum whose ordinal exceeds byte (`Test_Types_BigEnum_DisplaysName`)
- [ ] Set whose element enum lives in a different unit
- [x] Non-trivial set decode (`Test_Types_NonEmptySet_Display`)
- [x] Empty set displays as `[]` (`Test_Types_EmptySet_Display`)
- [ ] Set with `..` ranges in source (compiler may expand differently)

### A.3 Records
- [x] Flat record fields (`Test_Types_PackedRecord_FieldsVisible`,
      `RecordLocals_ShowTheirTypeOnBothBitnesses`)
- [x] Nested record field expansion (`ExpandVariable_NestedRecord`,
      `Test_E2_NestedRecord3Deep`)
- [x] Packed record locals-view expansion (`Test_Types_PackedRecord_FieldsVisible`)
- [x] Managed-field record locals-view expansion
      (`Test_Types_ManagedRecord_FieldsVisible`)
- [ ] Record with methods (modern Delphi)
- [ ] Record with class operators (body steppable -- partial)
- [ ] Anonymous record `record A,B: Integer end`

### A.4 Arrays
- [x] Static array `array[0..N] of T` (`Test_E2_MultiDimStatic_Element`,
      `EvaluateReportsDeclaredTypesOnBothBitnesses`)
- [x] Dynamic array `TArray<T>` / `array of T` (Integer)
      (`ExpandVariable_DynArray_Elements`)
- [x] Dynamic array of class/record as a FIELD (RTTI TypeInfo path, e.g.
      MRec.Tags) -- expands via ExpandDynArray
      (`DynArrayRendering_NeedsAStatedKindOnBothBitnesses`)
- [x] Dynamic array of records as a LOCAL
      (`Test_Coll_DynArrayOfRecord_ElementFields`) -- ekDynArrayNamed:
      validates Win64 dyn-array header (RefCnt@-12, Length@-8), element
      stride from ITypeSizeProvider, per-element ekRsmMembers children.
- [x] Dynamic array of class instances as a LOCAL
      (`Test_Coll_DynArrayOfClass_ElementInstance`) -- same path,
      class elements dereferenced + labelled.
- [ ] Multi-dim static array -- display + `[i,j]` index. BLOCKED: TD32 types
      a static array as its element ("Integer"), dims lost (needs LF_ARRAY).
- [x] Multi-dim dynamic array expand (`Test_E2_MultiDimDynamic_Expand`)
- [x] A dynamic array longer than the 1024-child cap SAYS it was truncated,
      with the true element count (`ExpandVariable_LongDynArray_SaysItWasTruncated`;
      fixture `RunBigDynArrayProbe`, marker `BIG_DYNARRAY_BODY`). Before this the
      list simply stopped, so 1024 of 50000 rendered exactly like an array of 1024
- [ ] Open array parameter (`array of const`)
- [x] Open array parameter `array of T` -- `A[i]` indexing in a watch
      (`Test_E2_OpenArrayParam_Element`; `^Element` base, DerefPtr)

### A.5 Classes
- [x] Class instance, declared and runtime type match
      (`EvaluateNamesTheClassTheObjectIsOnBothBitnesses`,
      `EvaluateReportsDeclaredTypesOnBothBitnesses`)
- [x] Class instance, derived shown as declared not base
      (`EvaluateNamesTheClassTheObjectIsOnBothBitnesses`,
      `Test_InheritedMethod_CalledOnDerivedInstance`)
- [x] Null class reference displays as `nil` (`Test_Types_ClassRef_NilDisplaysAsNil`,
      `Test_NilClassReference_NotExpandable`)
- [x] Self visible in nested proc of class method
      (`Test_NestedClassMethod_AllThreeBugs`)
- [ ] Static class method (no Self)
- [ ] Class constructor (`class constructor` body)
- [ ] Abstract class (no concrete VMT)
- [ ] Anonymous (non-named) class created via `class procedure`
- [x] Generic class instance `TList<Integer>` -- elements reachable by
      drilling GenList -> FItems -> [0..2] (`Test_Types_GenericList_EnumeratesElements`)
- [x] `TDictionary<K,V>` element enumeration (buckets) -- entries reachable
      by walking Dict -> FItems -> TItem.Key/Value
      (`Test_BL_Generic_DictElementEnumeration`)
- [x] Interfaced class (refcounted) -- live non-nil + field reach
      (`Test_Coll_InterfacedClass_FieldVisible`)
- [x] Class reference value `class of TBar` (`Test_Types_ClassRef_*`)

### A.6 Pointers
- [x] `^Integer` displays through pointer-to-primitive recovery
      (`Test_Types_PtrPrimitive_DerefMatches`)
- [x] `^TClass` displays as class (nil for 0, $addr (RuntimeClassName) for
      non-zero) (`Test_Types_ClassRef_AssignedShowsClassName`,
      `Test_Types_ClassRef_NilDisplaysAsNil`)
- [x] `^TRecord` (typed pointer-to-record) display
      (`Test_Types_PtrRecord_Expandable`)
- [x] Untyped `Pointer` display (`Test_Types_UntypedPointer_HexDisplay`)
- [x] Pointer deref `P^` in watch (`Test_Types_PtrPrimitive_DerefMatches`)
- [x] PChar string content -- see A.1 (`Test_Types_PChar_StringContent`)

### A.7 Variants
- [x] varEmpty (`Test_Variant_Empty_DisplaysAngleBracketsEmpty`)
- [x] varNull (`Test_Variant_Null_DisplaysAngleBracketsNull`)
- [x] varInteger (`Test_Variant_Integer_DisplaysLabelAndValue`)
- [x] varBoolean (`Test_Variant_Boolean_DisplaysTrue`)
- [x] varDouble (`Test_Variant_Double_DisplaysValue`)
- [x] varInt64 (`Test_Variant_Int64_DisplaysValue`)
- [x] varString / varUString (`Test_Variant_String_DisplaysQuoted`)
- [x] varDate (`Test_Variant_Date_DisplaysIsoDate`)
- [x] VarArray 1D / 2D shape and expansion (hover/watch + locals view)
      (`Test_Variant_VarArray1D_DisplaysShape`, `Test_Variant_VarArray1D_Expansion`,
      `Test_Variant_VarArray1D_LocalsViewExpandable`,
      `Test_Variant_VarArray2D_DisplaysShape`, `Test_Variant_VarArray2D_Expansion`)
- [x] Variant in nested proc auto-decoded (`Test_Eval_NestedProcVariant_AutoDecode`,
      `Test_Eval_NestedProcVariant_ExplicitCast`, `Test_NestedProcInlineVariant_Null`)
- [x] Const Variant parameter deref through pointer
      (`Test_Eval_ConstVariantParam_DerefsThroughPointer`)
- [x] Variant parameter mis-tagged as small int recovered
      (`Test_Real_VariantNull_NotInteger`, `VariantAutoDetect_DoublePattern_Accepted`,
      `VariantAutoDetect_Int64Pattern_Rejected`)
- [x] **regression**: Integer = 1 next to zeroed neighbours must NOT trigger
      varNull recovery (`Test_Types_TrickyOne_NotMisDecodedAsVariant`)
- [ ] varByRef (Variant containing a reference to another Variant)
- [ ] OleVariant
- [ ] varDispatch (IDispatch)

### A.8 Other reference types
- [x] Interface variable LIVE: `Test_Types_Interface_Live_HasClassName`
- [x] Interface NIL: `Test_Types_Interface_Nil_DisplaysAsNil`
- [x] Method pointer NIL: `Test_Types_MethodPointer_Nil` (TD32 $0034 ->
      `procedure of object` label -> nil-shape display)
- [x] Method pointer LIVE / anonymous proc (partial -- pending real call
      dispatch) (`Test_Types_AnonProc_Assigned`)
- [ ] Anonymous method reference: `reference to procedure`
- [ ] TextFile / typed File (legacy)

---

## B. Parameter passing

- [x] Value param (Integer, String, Variant, Const Variant, Var Variant)
      (`BreakpointOnBeginLine_ReportsPassedParameters`, `Test_ConstParam_ReadsValue`,
      `Test_Eval_ConstVariantParam_DerefsThroughPointer`, `Test_ClosureParam_Mixed`)
- [x] Var param `var X: Integer` (modifies caller's slot)
      (`Test_VarParam_InCompute`, `VarParameters_ShowTheValueOnBothBitnesses`,
      `Test_OutParam_AfterAssignment_ReadsBack`)
- [x] Out param: `Test_OutParam_AfterAssignment_ReadsBack` (TD32 `^T`
      promoted to lkVarParam; deref + width-correct read)
- [x] Const param: `Test_ConstParam_ReadsValue`
- [x] Default parameter: `Test_DefaultParam_TakesDefaultValue`
- [ ] Open array parameter (`array of const`)
- [ ] Untyped var parameter (`var X` without type)

---

## C. Frame layout and call kinds

- [x] Every frame carries its own ARGUMENT VALUES, on both bitnesses
      (`CallStack_Frames_CarryTheirArgumentValues`). Asserted on the recursion
      fixture, where every frame is the same routine and only the argument tells
      them apart — so a frame handed the TOP frame's locals (what a missing
      frame switch looks like, and it reads as plausible) fails the test
- [x] One reader, several threads, every answer matched against a
      single-threaded baseline: locals + type names
      (`Concurrent_LocalsAndTypes_AgreeWithSingleThreaded`) and line lookups in
      both directions (`Concurrent_LineLookups_AgreeWithSingleThreaded`). These
      guard the property the whole reader rests on -- immutable once published,
      no lock anywhere -- and were verified to FAIL against a deliberately
      unsafe cache before the deferred-name change landed. The baseline uses a
      SEPARATE reader instance and the threads start on one gate in the same
      order; both were measured to be necessary, since either alone lets the
      race window close before a second thread arrives
- [x] A routine's DECLARED parameter list decodes from its own signature record,
      for a free function and for a method with its implicit Self reported
      separately (`ProcSignature_FreeFunction_ReportsDeclaredParams`,
      `ProcSignature_Method_ReportsSelfSeparately`)
- [ ] The call stack's fallback to that declared list, for a frame whose symbols
      describe no parameters, has NO fixture: `{$LOCALSYMBOLS OFF}` was tried and
      does not remove the BPREL32 records (measured -- the parameters were still
      there), so a "types but no locals" module cannot be produced on demand
      here. The decoder it depends on is covered by the two tests above; the
      wiring is exercised only against real modules built without local symbols
- [~] Which symbols count as parameters comes from the declared parameter count
      plus declaration order (`MarkParametersByDeclaredCount`). Covered for
      free procs and methods; a routine whose symbol count disagrees with its
      signature is deliberately left unclassified and has no fixture
- [x] Top-level free proc (`Test_Eval_FreeProc_IntegerReturn`,
      `Test_Eval_FreeProc_StringReturn`)
- [x] Class method (Self visible) (`StepInto_Method_ReportsSpilledSelfAndParams`,
      `Test_Eval_ImplicitSelf_LocalShadowsField`)
- [x] Class function with Result (`Test_Real_BooleanResult_NotExpandable`,
      `Test_Eval_ParameterlessMethod_NoParens_IsCalled`)
- [x] Constructor (`Test_StepInto_Ctor`, `Test_ClassCtor_ParamsVisible`,
      `StoppedInCtorPreamble_StackStillReachesTheCallerOnBothBitnesses`)
- [x] Destructor side-effect verified -- BP in a `Destroy` body: it fires, the
      frame is named as the destructor, the dying object's field still reads, and
      the body demonstrably RAN (`Breakpoint_InDestructorBody_StopsAndTheBodyRuns`;
      fixture `TDtorProbe`/`RunDestructorProbe`, marker `DTOR_BODY`).
      Ticked for years while NO test planted a breakpoint in any destructor --
      the only destructor test in the suite demangled a NAME
- [x] Nested proc 1 level (`Test_NestedProcLocals`,
      `NestedProc_SeesTheParentScopeOnBothBitnesses`)
- [x] Nested proc inside class method (`TMenuRepro.LoadMenu.CreateNodes`)
      (`Test_NestedClassMethod_AllThreeBugs`, `Test_StackFrame_NestedProc_HasSourcePath`)
- [x] Nested proc inside nested proc (2 levels): own local,
      parent (`Mid.MidTag`), grandparent (`RunDeepNesting.OuterTag`).
      Multi-Z Itanium parser + NameToRva qualified-fallback wired.
      (`DeepNested_LocalsResolveAtDepth2`, `DeepNested_LocalsResolveAtExceptionStop`,
      `Test_Flow_Nest3_AllAncestorsVisible`)
- [ ] Anonymous method body invoked via `TThread.CreateAnonymousThread`
- [ ] Generic method body
- [x] Property setter body: `Test_PropertySetterBody_NewValueVisible`
- [x] Operator overload body: `Test_OperatorBody_StoppableAndArgsVisible`
- [ ] Class constructor body
- [ ] Initialization / Finalization sections

---

## D. Expression evaluation (watch / hover)

> Every `[x]` below NAMES the test that backs it. A ticked box with no test name
> is a claim, not coverage, and it is worse than an empty one: nobody writes a
> test for something the catalogue says is already covered. Audited line by line
> in 2026-08 after `[x] Boolean ops, comparisons, precedence` turned out to have
> nothing behind it at all.

- [x] Identifier — local, global, implicit `Self.X`
      (`Test_Eval_ImplicitSelf_LocalShadowsField`,
      `UnitGlobals_ResolveOnBothBitnesses`)
- [x] Field access `a.b.c` (`Test_E2_NestedRecord3Deep` — `Outer.Mid.Inner.X`,
      `Test_E2_LongDotChain`)
- [x] Indexed property `a.Level[0]` (`Test_NestedClassMethod_AllThreeBugs`,
      `Test_IndexedProperty_TwoMixedIndices_ExplicitName`)
- [x] Method call — no args, with args, chained (`Test_Eval_Method_Chained` —
      `W.GetSelf().Mult(3, 5)`, `Test_InheritedMethod_CalledOnDerivedInstance`)
- [x] **The compiler is the oracle.** 34 expressions are assigned to Boolean
      locals in `RunExprOracle` (marker `EXPR_ORACLE`), so DCC64 computes the
      expected answer; the test evaluates the SAME source text through the
      debugger and asserts they agree
      (`ExprOracle_DebuggerAgreesWithTheCompiler`). Covers `and` `or` `xor`
      `not` `div` `mod` `shl` `shr` `/`, all six relational operators, string
      comparison and concatenation, `Char` comparison, `nil` comparison,
      ordinal and class casts, `as`, mixed int/float arithmetic, enum `=` and
      `in`, and the precedence combinations between them. The table asserts both
      outcomes are present, so an evaluator answering True to everything cannot
      pass. Both negative controls were RUN, not assumed: mispairing one row
      fails naming the disagreement, and disabling the text-comparison route
      turns exactly the six string rows red.
      Written after an audit found that, of 232 expressions the suite evaluated,
      NONE contained `and` `or` `xor` `not` `div` `mod` `shl` `shr` `<>` `<` `>`
      `<=` `>=` and exactly one contained `=` -- while this line read
      "[x] Boolean ops, comparisons, precedence, unary minus". A hand-written
      assertion is worth only as much as its author's reading of the language,
      and a wrong reading produces an evaluator and an assertion that agree with
      each other and not with Delphi. Add a form here rather than an
      `Assert.AreEqual`: one line in the fixture, one row in the table.
- [x] Boolean ops, comparisons, precedence, unary minus
      (`ExprOracle_DebuggerAgreesWithTheCompiler`,
      `ExprSemantics_OperatorPrecedence_MatchesDelphi`)
- [x] DELPHI operator precedence: `and` with `*`, `or`/`xor` with `+`, both
      tighter than any comparison, so `Flags and MASK = 0` groups as the source
      does and the C-like `a > 1 and b < 2` no longer parses
      (`ExprSemantics_OperatorPrecedence_MatchesDelphi`)
- [x] Arithmetic with an int operand and a float operand, `div`, `mod`
      (`ExprOracle_...` — `Flags + 1.5 = 16.5`, `Flags * 1.0 = 15.0`,
      `Flags div 4 = 3`, `Flags mod 4 = 3`, `Flags / 2 = 7.5`).
      Was ticked with nothing behind it: `div` and `mod` had never been
      evaluated, and the only "mix" was int-with-int through `/`
- [x] String concat (`ExprOracle_...` — `Greeting + '!' = 'Hello!'`, and
      `Blank + Greeting = Greeting` where one side is a nil string handle).
      Was ticked with nothing behind it: NO evaluated expression in the suite
      had ever concatenated two strings
- [x] String COMPARISON compares characters, not heap pointers: literal on
      either side, two equal strings in different allocations, `AnsiString` vs
      `string`, empty string, ordering, `Char` vs a one-character literal, and a
      refusal when the other operand is not text
      (`ExprSemantics_StringComparison_ComparesCharacters`)
- [x] Intrinsics beyond the original five -- `Assigned` `Pred` `Succ` `Abs`
      `Chr` `Trunc` `Round` `Int` `Copy` `Pos` `UpperCase` `LowerCase` -- and an
      UNIMPLEMENTED intrinsic refused by name with the reason rather than as an
      unresolved symbol (`ExprSemantics_Intrinsics_EvaluateOrExplain`)
- [x] Pascal literal forms: `#65` / `#$41`, literal runs (`'a'#13#10'b'`),
      exponent floats, and the leading-dot float refused by name
      (`ExprSemantics_Literals_FollowPascal`)
- [x] Parser recursion is bounded: a 400-deep parenthesis nest is refused with
      the reason and the session still evaluates afterwards
      (`ExprSemantics_DeepNesting_IsRefused_NotACrash`)
- [x] nil compare (`ExprOracle_...` — `Absent = nil`, `Present <> nil`).
      Was ticked with nothing behind it: `nil` appeared in no evaluated
      expression anywhere in the suite
- [x] Cast — `Integer(x)` ordinal, class cast, `TObject` upcast
      (`ExprOracle_...` — `Integer(Initial) = 72`,
      `TObject(Present) <> nil`; `Test_UsesScope_Cast_PicksUsedUnit` —
      `TDup(DupInst).Tag()`). Only the class cast had a test
- [x] `is` and `as` (`Test_UsesScope_Cast_PicksUsedUnit` — `DupInst is TDup`;
      `ExprOracle_...` — `(Present as TWidget).FValue = 1`).
      `as` had never been evaluated
- [x] Length, High, Low, SizeOf, Ord
      (`ArrayBounds_AreEnforcedOnBothBitnesses`,
      `RecordArrayStride_IsTheRecordWidthOnBothBitnesses`,
      `Test_UsesScope_TypeSize_PicksUsedUnit`,
      `NestedTypeNames_ResolveOnBothBitnesses`)
- [ ] @ address-of operator on locals
- [x] Pointer dereference `P^`: `Test_Types_PtrPrimitive_DerefMatches`
- [x] Set algebra `[a] + [b]` union, `-` difference, `*` intersection
      (`Test_BL_Eval_SetLiteralArith`)
- [x] In: `wmRunning in S` (`NestedTypeNames_ResolveOnBothBitnesses` —
      `Red in Cols`; `ExprOracle_...` — `wmRunning in Modes`)
- [x] Method call with a side effect persists across evals
      (`Test_BL_Eval_MethodSideEffect`)
- [x] Deref of unmapped memory fails gracefully, session survives
      (`Test_BL_Ptr_UnmappedRead`)
- [ ] Inherited call (`inherited Foo`)
- [x] Parameterless system funcs — `Now`, `Now()`
      (`Test_Eval_ParameterlessSystemFunc_Now`)
- [ ] Long dot chain `Self.A.B.C.D.E.F`
- [ ] Anonymous record literal
- [ ] Range expression `Low(T) .. High(T)`

---

## E. Stepping and breakpoints

- [x] Set / clear BP at source line (`Test_BL_Bp_FirstLine`,
      `Test_BL_Bp_DisabledThenEnabled`, `Test_BL_Bp_MultipleSameLine`)
- [x] Conditional BP (`Test_BP_Conditional`, `Breakpoint_Condition_True_Stops`,
      `Breakpoint_Condition_False_RunsToExit`)
- [x] A condition that CANNOT be evaluated stops and reports the reason, in the
      stop info and once on the console
      (`Breakpoint_UnevaluatableCondition_StopsAndSaysWhy`,
      `..._AnnouncedOncePerSession`)
- [x] Hit-count BP (`Test_BP_HitCount`, `Breakpoint_HitCount_SkipsEarlyHits`)
- [x] Log point BP (`Test_BP_LogPoint`, `Breakpoint_Logpoint_EmitsAndContinues`)
- [x] The verified-state event reports the transition DOWN as well as up: a
      source breakpoint in a package unit goes unverified when the package
      unloads (`Bpl_BreakpointGoesUnverified_WhenItsModuleUnloads`)
- [x] A source breakpoint on a line record that holds data, not code (the final
      `end.` of a unit on a 32-bit image) is refused, announced, listed as
      unverified, and the program runs to its end
      (`Win32_BreakpointOnAUnitsFinalEnd_SetAtAStop_IsRefusedAndTheProgramRuns`,
      `Win32_BreakpointOnAUnitsFinalEnd_SetBeforeTheProcess_IsRefusedAndTheProgramRuns`).
      Both now also assert WHO refused it: the notice must carry the reason of
      the routine analysis. With the decoder made unavailable the zero-byte
      test of 0.9.3 refuses instead, and says so
      (`Win32_BreakpointOnAUnitsFinalEnd_WithoutTheDecoder_FallsBackToTheZeroByteTest`).
      Everything else about where a source breakpoint goes is in section AD.
- [x] Step over (`Test_Step_Over_StaysInProc`,
      `Test_Step_Over_FromFunctionEntry_LandsNextLine`,
      `Test_Step_Over_NotTakenBranch_LandsNextLine`)
- [x] Step over a call that hits a BP in the callee -- BP wins
      (`Test_BL_Step_OverCallThatHitsBp`)
- [x] Step into ctor (`Test_StepInto_Ctor`)
- [x] Step into a no-debug-info (RTL) call degrades to step-over
      (`Test_Step_IntoNoDebugInfo_StepsOver`)
- [x] Step out from nested proc (`Test_StepOut_InnerToNested`,
      `Test_Step_Out_ReturnsToCaller`)
- [x] BP on the program's first executable line (`Test_BL_Bp_FirstLine`)
- [x] BP on a no-code/comment line handled cleanly; a real BP in the same
      request still fires (`Test_Bp_NoCodeLine_HandledCleanly`)
- [ ] Run to cursor
- [ ] Step into / over of a chained `try..finally`
- [ ] Step on `for var x := ... do` inline-var loop
- [ ] Restart session
- [x] Disconnect leaves the target running (attach + killOnDetach=False)
      (`Test_BL_Module_DetachLeavesRunning`)
- [x] Set a BP AFTER attaching to a live process
      (`Test_BL_Attach_SetBpAfterAttach`)
- [x] Terminate / run-to-completion clean shutdown
      (`Test_Lifecycle_RunToTermination`)

Hardware watchpoints share the single-step exception with the stepping engine,
so they are covered here rather than under their own heading. Both bitnesses,
`DebugSessionTests.pas`:

- [x] A step still completes with a watchpoint armed
      (`DataBp_StepCompletesWithWatchpointArmed` / `Win32_...`)
- [x] A hit inside a stepped-over call is not reported as the step completing
      (`DataBp_HitDuringStep_IsNotReportedAsStepCompletion` / `Win32_...`)
- [x] A hit on the stepped instruction itself (`DR6` = `BS` + slot bit) still
      completes the step
      (`DataBp_HitOnTheSteppedInstruction_StillCompletesTheStep` / `Win32_...`)
- [x] Slot exhaustion refuses the fifth watchpoint
      (`DataBp_SlotExhaustion_RefusesTheFifth`, x64 only)
- [x] A watchpoint replicated onto a thread created after it was set
      (`DataBp_ThreadCreatedAfterArm_StillTrips` / `Win32_...`)
- [x] Detach leaves the target unarmed
      (`DataBp_CleanDetach_LeavesTargetUnarmed`, x64 attach-based)
- [x] The stop names the WRITING thread, and old -> new -- session API
      (`DataBp_SessionApi_StopsWithOldNewAndThread` / `Win32_...`)
- [x] A BARE local name (no frame identity behind it) is refused by name, not
      treated as a stale address (`DataBp_SessionApi_RejectsLocalWithReason`).
      A local resolved through `GetDataBreakpointInfo` DOES arm -- see the
      frame-scoped block below.
- [x] Exhaustion reported PER SPEC through the session API, not failing the
      whole request (`DataBp_SessionApi_SlotExhaustion_PerSpecResults`)
- [x] `RemoveAllDataBreakpoints` genuinely clears the hardware slot
      (`DataBp_SessionApi_RemoveAll_StopsWatching`)
- [x] A watchpoint hit during a synthetic call aborts the call, like a raise
      (`DataBp_DuringSyntheticCall_AbortsEvaluation` / `Win32_...`)

**MCP tool surface** (increment 5 -- `set_data_breakpoint` / `list_data_breakpoints`
/ `remove_data_breakpoint` in `MCPDebugger\McpServer.pas`; DUnitX in
`DebuggerTests\McpE2ETests.pas`; the session/engine correctness above is not
re-proven here, only the tool wiring on top of it):

- [x] Stop payload names the address, the firing thread and old->new; `stopReason`
      is `"dataBreakpoint"`, not `"unknown"`
      (`DataBreakpoint_StopsWithAddressThreadOldNew`)
- [x] `access="readWrite"` arms and its result carries the no-read-only-watchpoint
      caveat (`DataBreakpoint_ReadWriteAccessCarriesCaveat`)
- [x] `access="read"` is refused outright as a tool error, explained, never
      silently downgraded to `readWrite`
      (`DataBreakpoint_ReadAccessRefusedExplicitly`)
- [x] A local is refused with a reason at the MCP surface too
      (`DataBreakpoint_LocalRefusedWithReason`)
- [x] Slot exhaustion surfaces the engine's own message (what already holds the
      slots), not a generic MCP failure
      (`DataBreakpoint_SlotExhaustion_RefusesFifthWithEngineMessage`)
- [x] `list_data_breakpoints` / `remove_data_breakpoint` round-trip with a STABLE
      MCP-owned id (independent of the session's own id, which is reassigned on
      every `SetDataBreakpoints` call), and removal genuinely frees the hardware
      slot -- the target runs PAST the watched write afterward
      (`DataBreakpoint_ListAndRemove_ClearsHardwareSlotForReal`)
**Frame-scoped watchpoints on LOCALS** (increment 6 --
`TDebugSession.GetDataBreakpointInfo` + `PruneStaleDataBreakpoints`; DUnitX in
`DebuggerTests\DebugSessionTests.pas`, over the `-run-databp-local` fixture.
Mirrored on Win32 because frame identity is EBP-based there and liveness runs
over the x86 walk):

- [x] The offered access types are exactly `write` + `readWrite`, with the
      no-read-only caveat, and the width comes from the declared type
      (`DataBp_Info_OffersWriteAndReadWriteButNeverRead`)
- [x] An unknown name is refused with a reason and carries no address
      (`DataBp_Info_RefusesUnknownNameWithReason`)
- [x] A watchpoint on a LOCAL fires and the stop names the variable (not the raw
      address) with old -> new (`DataBp_LocalWatch_FiresWithOldNew` / `Win32_...`)
- [x] Once the owning frame exits, the watchpoint is retired at the next stop,
      the removal is ANNOUNCED with the reason, the list is empty, and re-arming
      the same address+frame is refused
      (`DataBp_LocalWatch_GoesStaleWhenFrameExits` / `Win32_...`)

**DAP surface** (increment 6 -- `supportsDataBreakpoints`,
`dataBreakpointInfo`, `setDataBreakpoints`, and the `stopped` reason;
`DebuggerTests\DebuggerTests.pas`, so each runs in BOTH the mono and the BPL
fixture):

- [x] `supportsDataBreakpoints` is advertised -- without it VS Code never offers
      "Break on Value Change" and neither request is ever sent
      (`Test_DataBp_CapabilityAdvertised`)
- [x] info -> set -> continue stops with reason `"data breakpoint"` and a
      description naming the variable, old -> new and the thread; `accessTypes`
      never contains `read`; `canPersist` is false for a frame-scoped local
      (`Test_DataBp_LocalWrite_StopsWithOldNewAndThread`)
- [x] The stale flow end to end: announced on the Debug Console, removed, and
      re-arming the same `dataId` refused
      (`Test_DataBp_LocalGoesStale_RemovedAndAnnounced`)
- [x] `accessType:"read"` refused with a reason pointing at `readWrite`
      (`Test_DataBp_ReadAccessRefusedWithReason`)
- [x] The Registers scope is refused with its OWN reason, distinct from the
      expansion-handle one (`Test_DataBp_Info_RegisterScopeRefusedWithReason`)
- [ ] A watchpoint on a FIELD of an expanded object/record -- refused today (the
      expansion handle carries no address); see `DATA_BREAKPOINTS_PLAN.md`
- [ ] A `setDataBreakpoints` that arrives while the target is RUNNING is refused
      per entry rather than queued -- no fixture; the consequence (a watchpoint
      deleted mid-run stays armed until the next stop) is documented, not tested

---

## F. Exception handling

- [x] Pause on Delphi exception (filter on) (`Test_ExceptionFilter_DelphiOn_Stops`,
      `Test_ExceptionFilter_DelphiOff_Skips`)
- [x] Pause filtered by class match (`Test_ExceptionFilter_ClassMatch_Stops`,
      `Test_ExceptionFilter_ClassMismatch_Skips`)
- [x] Hover E.ClassName / E.Message inside on-clause
      (`Test_Hover_ExceptionInHandler_ClassName`,
      `Test_Hover_ExceptionInHandler_Message`)
- [x] Expand E in variables view (`Test_Hover_ExceptionInHandler_Expandable`,
      `Test_ExceptionLocal_ShowsExceptionObject`)
- [x] `on E:` alias inside a PROCEDURE stays a Locals row
      (`Test_ProcedureHandler_AliasStillListedInLocals`)
- [x] `on E:` alias inside the PROGRAM MAIN BLOCK is a Locals row -- the
      compiler puts it in a module-level static, not on the frame
      (`Test_MainBlockHandler_AliasListedInLocals`), holds the live object
      (`Test_MainBlockHandler_AliasMessageEvaluates`), and is usable as a
      breakpoint condition in both directions
      (`Test_MainBlockHandler_AliasGatesConditionalBreakpoint`,
      `Test_MainBlockHandler_AliasConditionFalse_NeverStops`)
- [x] That alias is scoped to its own clause: absent in a sibling bare
      `except` (`Test_MainBlockHandler_AliasAbsentInBareHandler`) and absent
      outside any handler (`Test_MainBlockHandler_AliasAbsentOutsideHandler`)
- [x] Exception class DEFINED in a BPL -- E.ClassName/E.Message in its
      handler via runtime VMT (`Test_BL_Exc_BplDefinedClass`)
- [x] Re-raise (bare `raise;`) -- second exception stop, propagation to the
      outer handler (`Test_BL_Exc_ReRaise`)
- [x] Bare `except .. end` (no `on`): the caught exception is a `$exception`
      Locals row and an evaluable expression for the WHOLE block, in a
      procedure, in a BPL and in a program main block
      (`Test_BareHandler_DollarExceptionInLocals`,
      `Test_BareHandler_DollarExceptionEvaluates`,
      `Test_MainBlockBareHandler_DollarExceptionInLocals`)
- [x] `$exception` and an `on E:` alias are mutually exclusive for one handler
      (`Test_MainBlockAliasedHandler_NoDollarExceptionBesideAlias`,
      `Test_MainBlockHandler_AliasAbsentInBareHandler`) and neither is offered
      outside a handler (`Test_MainBlock_NoDollarExceptionOutsideAnyHandler`)
- [x] x86 states the limitation instead of showing nothing, against an x64
      control at the same marker, and says it through `evaluate` too rather
      than only by omitting a row
      (`Win32_BareHandlerException_RefusesWithAReason`)
- [x] `$exception` is a real expression token: dotted expressions
      (`Test_DollarException_DottedExpressionEvaluates`), breakpoint conditions
      in both directions (`Test_DollarException_GatesConditionalBreakpoint`,
      `Test_DollarException_ConditionFalse_NeverStops`), and a stated reason
      instead of a parse error where no exception is in scope
      (`Test_DollarException_OutsideHandler_SaysWhyNotParseError`)
- [ ] Nested except / try-finally
- [x] OS exception (access violation) surfaces via the `av` filter
      (`Test_BL_Exc_OsAccessViolation`)
- [x] Native (non-Delphi) exception targeted by the `code` rule criterion:
      breaks on the raise the filters ignore and leaves the Delphi exception
      raised next to it alone (`Test_ExceptionRule_Code_MatchesNativeOnly`,
      `Test_ExceptionRule_Code_Decimal_BreaksOnNative`)
- [ ] Unhandled exception terminates session cleanly
- [x] Watch/hover that invokes a method which RAISES must not hang
      (`Test_BL_Exc_DuringEvaluate`) -- RunMethodCall aborts the synthetic
      call on raise/AV/second-chance and the session survives

### F.1 Exception-rule scopes (`ProjectExceptionRulesTests.pas`)

- [x] Where a project's two sidecar files live, for a `.dpr`, a `.dpk` and the
      `.dproj` the IDE actually reports, including a dotted project name
      (`SidecarPaths_SitNextToTheProject`, `SidecarPaths_AcceptDprDpkAndDproj`,
      `SidecarPaths_KeepADottedProjectName`,
      `SidecarPaths_EmptyProjectYieldsNoPath`)
- [x] A rule that exists only in `<Project>.ExceptionSettings.json` breaks where
      the filters would not (`SharedSidecar_BreaksWhereTheFiltersWouldNot`)
- [x] No `delphiProjectFile` -> the sidecars are not looked for at all, so an
      existing user's resolution is unchanged
      (`WithoutDelphiProjectFile_TheSidecarsAreNotRead`); an unexpanded `${...}`
      is ignored rather than used literally
      (`UnresolvedMacroInTheProjectPath_IsIgnored`)
- [x] Precedence proved in BOTH directions at every seam -- local over shared
      (`LocalSidecar_IgnoresWhereTheSharedSidecarBreaks`,
      `LocalSidecar_BreaksWhereTheSharedSidecarIgnores`), shared over the
      machine-wide file (`SharedSidecar_BreaksWhereTheMachineWideFileIgnores`,
      `SharedSidecar_IgnoresWhereTheMachineWideFileBreaks`)
- [x] A non-matching sidecar rule does not shadow the machine-wide file's rules
      (`TheMachineWideFileStillDecidesWhatNoSidecarMatches`)
- [x] The scope that was REMOVED: an `exceptionRules` array sent in the launch
      request the way launch.json used to carry it changes nothing at all
      (`RulesInTheLaunchRequest_AreNotRead`). Without this the removal is pinned
      by no test and a revival of the field reads as a feature
- [x] Both file shapes (`SidecarAsBareArray_IsAccepted`) and a malformed file
      costing the rules, not the session (`MalformedSidecar_LeavesDebuggingWorking`)
- [x] Hot-reload on resume, both for an edit
      (`SharedSidecar_HotReloadsOnResume`) and for a sidecar that did not exist
      when the session started (`SidecarCreatedMidSession_IsPickedUpOnResume`)
- [x] The attach path reads the same chain (`Attach_HonoursTheSharedSidecar`)
- [x] A rule scoped to `TestPackage.dpk` fires inside a host executable that
      declares nothing about the package
      (`PackageSidecar_AppliesInsideAHostThatKnowsNothingAboutIt`)
- [x] The worked example committed in this repository is a file the adapter can
      actually read -- strict JSON, right shape, known actions. A broken one
      would be silently ignored, which is exactly why it is asserted
      (`TheDebugmeSampleSidecar_IsAFileTheAdapterCanActuallyRead`)

### F.2 Rule parsing and the chain (`ExceptionRulesTests.pas`, `TExceptionRuleFilesTests`)

- [x] Well-formed rules parse with no findings (`WellFormedRules_NoProblems`);
      an unknown key is reported and the rule kept, since a mistyped key turns
      a criterion into a wildcard (`UnknownKey_ReportedButRuleKept`); `_` keys
      are comments (`UnderscoreKeys_AreComments`); a non-object, a missing
      action, an unparsable code and an invalid regex are each skipped and
      named (`InvalidEntries_SkippedAndReported`)
- [x] A rules document is a bare array or an object with an `exceptionRules`
      array; any other shape is reported
      (`Document_BothShapesAccepted_OtherShapesReported`)
- [x] The VS Code tiers come in the order project local, project shared,
      machine-wide (`Chain_FileTiersInPrecedenceOrder`); a rule file that
      appears mid-session is a change the reload sees
      (`Chain_ReloadsAFileThatAppeared`)

### F.3 Exception rules through MCP (`McpE2ETests.pas`, `TMcpExceptionRulesTests`)

- [x] A `logStack` rule passed at launch does not stop the debuggee, and
      `get_exception_log` returns class, message, code, raise site and the
      raising frame (`TestTargetCore.pas` at `EXC_RAISE`) as data, drained by
      the call; the text form is in `get_debugger_output` and no longer in
      `get_debuggee_output`
      (`LaunchRule_LogStack_RecordsStructuredEntryWithoutStopping`)
- [x] `set_exception_rules` on the live session decides the next exception
      (`SetExceptionRules_OnTheLiveSession_TakesEffect`); a malformed rule
      (unknown key, invalid action) is refused and the rules in force stay
      (`SetExceptionRules_MalformedRule_RefusedAndNothingChanged`); an invalid
      regex in `exceptionRules` refuses the launch
      (`LaunchRule_Malformed_RefusesTheLaunch`)
- [x] A rules file the agent names is read by the call that names it and
      never again (`LaunchRulesFile_ReadOnceByTheCall`,
      `SetExceptionRules_FromARulesFile`); inline rules and a rules file
      together, or `set_exception_rules` with neither, are refused
      (`InlineRulesAndRulesFileTogether_Refused`)
- [x] The VS Code rule files are NOT read by the MCP server: the project's
      next to DDK's project file (`ProjectRuleFiles_OfTheDdkProject_AreNotRead`)
      or a launch.json's `delphiProjectFile`
      (`ProjectRuleFiles_OfTheLaunchConfig_AreNotRead`), and the machine-wide
      file under the server's `USERPROFILE` (`MachineWideRuleFile_IsNotRead`)

---

## G. Threads

- [x] Enumerate threads and read names (`Test_Threads_Enumerated_NamedWorkers`,
      `Test_Threads_NameThreadForDebugging_SurfacesLive`)
- [x] Per-thread locals: BP on a worker fires on that worker, its frame
      exposes the worker's own local (`Test_Threads_BpOnWorker_LocalVisible`)
- [x] Exception raised on a worker thread surfaces on that thread; the
      worker's stack is inspected (`Test_Threads_ExceptionInWorker`)
- [ ] Step on a specific thread while others stop

---

## H. Modules and debug info sources

- [x] EXE TD32 + RSM (`Test_RealScenario_ProcLocals_TD32`,
      `Test_Modules_ListsTheMainImageAndItsSymbolFormats`)
- [x] EXE MAP fallback -- a target built with a detailed MAP and NO embedded
      debug info (`TypelessGlobals_ReadTheirOwnBytesOnBothBitnesses`; fixture
      `MapOnlyGlobals`)
- [x] MAP of an image whose .text exceeds 4 MB: the segment-table parse stops
      at the end of the table, so detailed-map offsets past the preferred base
      no longer overwrite a segment base -- GitHub issue #12
      (`SegmentTable_PE32_IgnoresDetailedMapOffsetsAboveThePreferredBase`,
      `SegmentTable_PE32Plus_...`; synthetic MAP)
- [x] **Live, issue #12:** MAP-only target with 5.8 MB of .text on both
      bitnesses. A breakpoint in the program's main block (a second `.dpr`
      section, `.itext` on Win32) and one in a unit past 4 MB both bind, are
      HIT in order at their own file and line, and the caller frame resolves
      (`MapOnlyBigText_BreakpointsAreHitWithTheirSource`; fixture
      `MapOnlyBigText.dpr`, filler generated by nested includes). With the
      0.7.0 reader it fails as reported: Win64 "never stopped", Win32 "main-block
      breakpoint not verified"
- [x] MAP with several "Line numbers for" sections for one file (.text +
      .itext): every section is indexed, and survives the `.idx` sidecar
      (`LineNumbers_ItextSectionOfTheSameFile_IsIndexed`,
      `LineNumbers_ItextSectionOfTheSameFile_SurvivesTheSidecar`)
- [x] MAP address → line with interleaved sections: an address right after a
      generic instantiated inside a unit resolves to the unit's own file, and a
      record shared by two sections at a unit boundary goes to the later one
      whatever the load order
      (`RvaToSourceLine_AfterAnInterleavedSection_ResolvesToItsOwnFile`,
      `RvaToSourceLine_SharedAddressAtAUnitBoundary_GoesToTheLaterSection`).
      Large real MAPs: `DevTools\MapLineRvaProbe` (no fixture is that large)
- [x] MAP "ghost" records, checked against the detailed map: a unit's `end.`
      record lying inside the next unit is neither returned nor bindable, and a
      unit prologue before its first line has no line rather than the previous
      unit's last one (`RvaToSourceLine_UnitEndRecordPastItsUnit_IsNotUsed`,
      `RvaToSourceLine_UnitPrologueBeforeItsFirstLine_HasNoLine`); live, the
      Win32 step-into into `RunTarget` lands in its own unit
      (`MapOnlyBigText_BreakpointsAreHitWithTheirSource`)
- [x] A MAP breakpoint bound before the background index is ready still binds:
      the lookup waits for the index instead of recording a permanent miss
      (`SourceLineToRva_RightAfterLoad_WaitsForTheIndex`, on the MapOnlyBigText
      MAP; the live test also passes from the sidecar path)
- [x] Continue from a step that landed on a breakpoint runs on to the next
      breakpoint -- after a step over, after a step into, and after a repost
      while stopped there (`ContinueFromAStepThatLandedOnABreakpoint_RunsOn`)
- [x] Once the debuggee is gone -- ran to its end, or terminated -- the still
      alive session releases the `.exe`, `.map` and `.rsm`, on a MAP-only and
      a TD32 build, both bitnesses; each fixture is debugged as a private copy
      (`SessionEnd_ReleasesTheDebuggeeFiles`)
- [x] One routine called from two sites of the same frame: each stop at a
      breakpoint inside it shows its own caller, although both stops share
      thread, RIP and RSP (`CallStack_SameRoutineFromTwoCallSites_ShowsEachCaller`)
- [x] BPL TD32 -- BP hits (`Test_Bpl_BreakpointHits`,
      `Bpl_Breakpoint_InPackageUnit_Stops`)
- [x] BPL TD32-only BP hits (`Test_Bpl_Td32Only_BpHits`,
      `Test_Bpl_Td32Only_LocalsVisible`)
- [x] BPL loaded after launch (deferred `LoadPackage`; BP set before load
      binds when the module arrives -- Test_Bpl_BreakpointHits)
- [x] DCP for unit symbols not in EXE TD32 (BPL params A/B via .dcp)
      (`Bpl_Breakpoint_InPackageUnit_Stops` -- reads a BPL-unit local that only
      the .dcp describes; `DelphiInstalledLayout_FindsTheSiblingDcpTree` and
      `NoDcpAnywhere_ReturnsTheBesideCandidate` for the discovery rules)
- [x] Missing/invalid BPL load fails gracefully, session completes
      (`Test_BL_Module_BplLoadFails`)
- [x] Step INTO a BPL-resident function (BPL debug info drives the step)
      (`Test_BL_Step_IntoBplFunction`)
- [x] Detach (killOnDetach=False) leaves the target running
      (`Test_BL_Module_DetachLeavesRunning`)
- [x] **BPL-defined class inspected from a BPL frame** (TPkgWidget):
      field eval (`Test_Bpl_DefinedClass_FieldVisible`) + variables-tree
      expand (`Test_Bpl_DefinedClass_ExpandInLocals`). Core SampleApp case.
- [ ] DLL with no Delphi debug info (TD32 absent, MAP absent) -- graceful
- [x] Module UNLOAD + RELOAD (form close / reopen): BP set once fires on
      both loads -- proves provider teardown + re-bind
      (`Test_Bpl_UnloadReload_BpRebinds`)
- [x] Two BPLs loaded simultaneously, BP in each routes to its own unit
      source (`Test_Bpl_TwoModules_EachBpRoutes`, TestPackage2 fixture).
      Fixing this exposed + fixed a real race: BP planting on DLL load
      was async, so a deferred module's init could run past the BP before
      the int3 landed. Now planted synchronously in the LOAD_DLL handler.
- [ ] EXE built with -V- (no debug info) refuses to start session gracefully
- [x] CodeView blob APPENDED past the image, with no `.debug` section describing
      it, is found from the file trailer and produces the same line table as the
      sectioned original (`AppendedBlob_WithNoDebugSection_LoadsIdentically`;
      fixture is built by deleting the section header from a copy of
      TestTarget.exe)
- [x] C++Builder container signature `FB0A` is accepted, and the dialect that
      was found is reported (`CppBuilderSignature_IsAccepted`,
      `ContainerSignature_OfDelphiBinary_IsFB09`). Exercised by restamping a
      Delphi container: **no C++Builder binary is tested anywhere**, and nothing
      here claims C++ demangling works
- [x] Frames in a module with NO debug info of any kind are named from its
      export table, on both bitnesses
      (`CallStack_OsTailFrames_AreNamedFromExports`), while the module and the
      `saNoSymbols` state survive that naming
      (`Frames_NoDebugInfoModule_ReportModuleAndSymbolState`)
- [x] `$lasterror` / `$laststatus` read the stopped thread's TEB and agree with
      what the target itself recorded, on both bitnesses
      (`LastError_MatchesWhatTheTargetItselfSaw`, fixture `--run-lasterror`).
      The 32-bit half is the one that matters: a WOW64 thread has two TEBs and
      the one the OS reports to a 64-bit debugger is not the one the target
      writes to
- [ ] Constant NAMES for the error codes (`ERROR_PATH_NOT_FOUND` rather than 3).
      The number is there; naming needs a table, and the NTSTATUS side has
      undocumented values with no complete SDK list
- [x] A WOW64 session keeps only its own bitness: the 64-bit ntdll and the
      `wow64*.dll` layer are dropped at `LOAD_DLL`, so the two `ntdll.dll` no
      longer collide in the name-keyed registry, while the 64-bit control still
      sees its modules above 4 GB
      (`Modules_Win32Session_ExcludesTheWow64Layer`)
- [~] Export naming says where the nearest EXPORTED routine starts, so an
      address inside a non-exported routine is attributed to the export before
      it (a WOW64 target's outermost frame reads
      `ntdll.dll!RtlGetAppContainerNamedObjectPath+$230`, not
      `RtlUserThreadStart`). Deriving the true function start from `.pdata` on
      x64 would fix that half and is not done

---

## I. Real-world / SampleApp quirks

- [x] CurrentLevel := 1 in nested proc shows as Integer 1 (not Variant `<null>`)
      (`Test_Types_TrickyOne_NotMisDecodedAsVariant`, `Test_Real_VariantNull_NotInteger`)
- [x] CurrentParent := nil in nested proc shows as `nil` (not `0 (0x0)`)
      (`Test_NilClassReference_NotExpandable`, `Test_Types_ClassRef_NilDisplaysAsNil`)
- [x] Outer-method local with ancestor mis-tag (TNoRefCountObject -> TCachedMenu)
      augments to the leaf class (`ClassAncestorHint_IsNotOverriddenByANonClass`,
      `Test_CollidingNestedClass_ResolvesMembersByVmt`)
- [x] Cache.Level[0] indexed-property watch resolves on a class whose
      member list comes from RSM, not TD32 (TD32 may report True/0 members)
      (`Test_NestedClassMethod_AllThreeBugs`)
- [x] **cross-unit collision**: TestTargetCollider.pas declares a second
      `LoadMenu.CreateNodes` with opposite local types; wired before the
      repro so RSM short-name index collides. Covered by
      `Test_NestedClassMethod_AllThreeBugs` + `Test_CrossUnitDoWork_NoCollision`.
- [x] **deep nesting** (2 levels: RunDeepNesting.Mid.Inner) -- own,
      parent, grandparent locals all visible. Parent body RVA resolved
      via FRvaToParentRva (same-unit), collision-proof across units
      (`Test_Flow_Nest3_AllAncestorsVisible` adds a SECOND unit with the
      same Mid/Inner names; both resolve correctly).
- [ ] **3+ levels deep nesting** (`A.B.C.D`) -- not yet exercised
- [ ] **same TypeId for different declared types**: TD32 emits the same
      TypeId for pointer locals of different declared classes; verify
      each displays its declared / runtime class correctly
- [ ] **BPL-defined class referenced from main EXE**: instantiate from
      EXE, stop in EXE, inspect a field of the BPL-class instance
- [ ] **fully-qualified method name longer than 200 chars**
- [ ] **Self.A.B.C dot chain of length > 4** in watch
- [x] **MCP `launch_from_config` / `attach_from_config` on the workspace an IDE
      plugin generates**: the configurations under `launch` in a
      `.code-workspace` (BOM included), `${workspaceFolder}` = the workspace's
      first folder relative to the file (`LaunchConfig_ReadsACodeWorkspace`),
      and the `delphi` debug type as well as its `delphi-win64` alias
      (`LaunchConfig_AcceptsTheDelphiType`). Found live on Hydra2; both fail on
      the previous reader with the error the tool gave there
- [x] **MCP `set_breakpoint` keeps the file's other breakpoints** and replaces
      only the line it names, conditions included
      (`SetBreakpoint_KeepsTheFileOtherLines`). Found live on Hydra2, where a
      second breakpoint in `CambioZonaSuAnagU.pas` silently removed the first;
      fails on the previous whole-file replace
- [x] **A program path with forward slashes** (`${workspaceFolder}/Win64/...`,
      as every generated configuration writes it) still names the main module
      by its file alone (`Launch_ProgramPathWithForwardSlashes_NamesTheModuleByItsFile`).
      Found live on Hydra2 launched from its `.code-workspace`, where the frames
      said `hydra_2/win64/debug/hydra2.exe`; fails without the session's
      path normalization with `debug/testtarget.exe`

---

## J. Edge cases

- [ ] Uninitialised local (read after declare, before assign)
- [ ] Variable optimised away (compiler dropped slot)
- [ ] Local in register only (no memory home slot)
- [ ] Local that moves register-to-memory mid-procedure
- [ ] Inline function call (no own frame)
- [ ] Tail-call optimised return (no return-to frame)
- [x] $00000001 4-byte Integer next to zeroed neighbours -- not varNull
      (`Test_Types_TrickyOne_NotMisDecodedAsVariant`)
- [x] $00000000 4-byte Integer -- displays 0, not `<empty>`
      (`Test_Types_ZeroInt_DisplaysZeroNotEmpty`)
- [x] Watch on a name that does not exist -- clean error, no exception
      leak (`Test_Watch_NonExistentName_ErrorShaped`)

### J.1 Edge battery (TestTargetEdge.pas)
- [x] Gap enum (`geA=5,geB=10,geC=20`) name display (`Test_Edge_GapEnum_DisplaysName`)
- [x] Empty string `''` renders empty, no error (`Test_Edge_EmptyString_DisplaysEmpty`)
- [x] Negative Integer / Int64 signed display (`Test_Edge_NegInteger_Signed`,
      `Test_Edge_NegInt64_Signed`, `Test_Edge_NegSmallInt_Signed`)
- [x] Float NaN / Infinity display (`Test_Edge_FloatNaN`, `Test_Edge_FloatInfinity`)
- [x] Embedded-NUL string (`'a'#0'b'`) -- surfaces content (`Test_Edge_EmbeddedNulString`)
- [x] Emoji / surrogate-pair string -- no read failure (`Test_Edge_EmojiString`)
- [x] Variant record (`case ... of`) expandable (`Test_Edge_VariantRecord_Expands`)
- [x] Interface method call resolves (`Thing.Name`) (`Test_Edge_InterfaceToClass`,
      `Test_Types_Interface_Live_HasClassName`)
- [x] Cyclic object graph (Root.Child.Parent=Root) -- expand without hang
      (`Test_Edge_CyclicGraph_NoInfiniteExpand`)
- [x] Object mid-construction (BP in ctor; FirstField set, SecondField 0)
      (`Test_Edge_ObjectMidConstruction`)
- [x] **Large set (>8 elements)** (`Test_Edge_LargeSet_BeyondOneByte`):
      TD32 $0030 leaf decoded as a named set (tkSet) with base-enum names
      populated; LookupEnumInfo prefers the richest set result; formatter
      decodes membership across the full 64-bit slot. `set of TManyEnum`
      = `[me0, me9, me19]`.
- [x] **Negative SmallInt** (`Test_Edge_NegSmallInt_Signed`): merge now
      rejects a `TArray\`1` augment over a small-int local (geometric
      mismatch), so it stays SmallInt and reads 2 bytes signed.
- [!] **Long string**: TODO-RED `Test_Edge_LongString_NoCrash` --
      ReadDelphiUnicodeString returns `''` for a 5000-char string (length
      cap returns nothing instead of truncated content).
- [x] **Recursion / non-top-frame locals** (`Test_Edge_Recursion_PerFrameLocals`):
      scopes/evaluate now honor frameId -- the adapter selects that
      call-stack frame (its unwound Ctx.Rbp) and reads ITS locals/params.
      Each recursion frame's N (1..5) reads distinctly. High value: any
      deep-stack inspection / clicking a frame in the call stack.

---

## K. Set variable

- [x] Class field string (`Test_SetVariable_ClassField_String`,
      `SetFieldVariable_ViaClassHandle_WritesField`)
- [x] Nested record field double (`Test_SetVariable_NestedRecordField_Double`)
- [ ] Class field Integer / Cardinal / Int64
- [x] Enum by name (`Gap := geC`) -- type-scoped, gapped enums OK
      (`Test_SetVar_EnumByName`)
- [ ] Class field Set
- [ ] Class field Variant
- [ ] Local variable (not a field)
- [ ] Parameter
- [x] Invalid write rejected cleanly (success:false, session survives)
      (`Test_SetVar_TypeMismatch_Rejected`)

---

## L. Clipboard / format

- [x] Class instance clean format (`Test_Clipboard_ClassInstance_CleanFormat`,
      `Test_LocalsView_ClassInstance_FormattedWithClassName`)
- [x] String field no token error (`Test_Clipboard_StringField_NoTokenError`)
- [x] Integer no redundant unsigned suffix (`Test_Format_Integer_NoRedundantUnsigned`)
- [ ] Variant clipboard text
- [ ] Set clipboard text
- [ ] Class with > 30 fields -- truncated representation

## M. Disassembly (DISASSEMBLY_PLAN.md increments 2-6)

- [x] Backend reports `Available=False` with a non-empty `StatusText` and
      `Disassemble` returns an empty array -- WITHOUT ever invoking the byte
      reader -- when the DLL is missing
      (`TDisassemblerBackendTests.Unavailable_WhenDllMissing_DisassembleReturnsEmptyAndNeverReads`)
- [x] Trap 1 (a planted breakpoint elsewhere in the disassembly window reads
      back as its ORIGINAL opcode via `IDebugTarget.ReadCodeMemoryAt`, not the
      `$CC` raw process memory shows), on both bitnesses
      (`TReadCodeMemoryAtTests` / `TReadCodeMemoryAtWin32Tests`
      `.ReadCodeMemoryAt_RestoresAnotherStillPlantedBreakpoint`)
- [ ] Trap 2 (a read that runs past a committed region's end truncates rather
      than fails) -- no automated fixture; exercised manually via
      `DevTools\Disasm.exe` (static mode truncates at file EOF, live mode at
      the `VirtualQueryEx` region boundary in `ReadCodeMemoryAt`)
- [x] The positive decode path (real `Zydis.dll`, correct bytes/mnemonics),
      both machine modes -- increment 3 made `ZydisApi.ZydisTryLoad`'s
      one-shot latch resettable (`ZydisResetForTests`, test-only), removing
      the reason this was excluded before. Known prologue bytes measured in
      increment 1 decode to the expected mnemonics
      (`TZydisPositiveDecodeTests.Long64_KnownPrologueBytes_DecodeToExpectedMnemonics`
      / `.Legacy32_KnownPrologueBytes_DecodeToExpectedMnemonics`). All
      Zydis-touching fixtures in `DisassemblerTests.pas` (this one, the
      negative-DLL test, the whitelist regression below, and both
      `ReadCodeMemoryAt` fixtures) run together in ONE process and pass
      regardless of DUnitX's own execution order -- proven by running them
      together, not assumed. `DevTools\Disasm.exe` remains the manual
      end-to-end demonstration against real binaries with real
      symbolication.
- [x] Call-target symbolication correctness (mnemonic whitelist) -- the exact
      bug found by hand during increment 2 development now has an automated
      regression guard: `push 0x2A` fed through `TZydisDisassembler` with a
      fake symbol provider that answers a name for EVERY address must never
      grow a `"; <name>"` comment
      (`TCallTargetWhitelistTests.PushImmediate_NeverAnnotatedAsCallTarget`).
      Negative-controlled: reverting `FBranchTargetRe` to the pre-fix open
      `[A-Za-z]+ 0x<hex>` pattern fails the test with the exact bug
      description in the assertion message.
- [x] Differential coverage of Zydis's actual decode against an independent
      oracle (dumpbin), over real binaries at real scale -- increment 3,
      `DevTools\DisasmCoverage.exe`. Not a DUnitX fixture (it is a
      measurement tool, not a fast repeatable assertion — a full sweep of
      the largest binary takes minutes), so tracked here as a `[x]` because
      the measurement itself is done and recorded, not because it runs in
      `RunTests.exe`. 13 173 394 instruction positions compared across
      `TestTarget.exe` (both bitnesses), `TestSubject.bpl` (both
      bitnesses), `rtl290.bpl`, `vcl290.bpl`, and both bitnesses of a
      500+ MB real production binary (33% sample, disclosed): zero
      mnemonic-identity divergences. Full numbers, classification of every
      non-mnemonic divergence, and the dumpbin-scale artifact this sweep
      surfaced are in `DISASSEMBLY_PLAN.md` "Verified in increment 3 — Half
      B" and `DevTools\README.md`'s `DisasmCoverage` entry.
- [x] MCP `disassemble` -- increment 4. Forward decode at a resolved address
      returns the right instructions starting exactly there, both bitnesses
      (`TMcpE2ETests.Disassemble_Forward_ReturnsDecodedInstructionsAtStopAddress`
      x64, `.Disassemble_Win32_Forward_ReturnsDecodedInstructions` x86).
      `frameIndex`/`threadId` (no separate opaque frameId) resolves to the
      SAME address form (`.Disassemble_ViaFrameIndex_MatchesAddressForm`).
      `available:false` with a reason and no `instructions`/`before` at all
      when Zydis cannot load -- proven against a real isolated copy of the
      MCP exe with no discoverable DLL, not simulated
      (`.Disassemble_ReportsUnavailable_WhenZydisDllNotFound`).
- [x] `before` (backward disassembly) -- proven-boundary-only, per the
      decision recorded in `DISASSEMBLY_PLAN.md` ("Decision: backward
      disassembly is proven-boundary-only"). The pure mechanism
      (`Disassembler.DisassembleBackward`): a forward decode from a known
      boundary that lands exactly on the target returns the correct
      preceding instructions, most-recent-last
      (`TDisassembleBackwardTests.ProvenBoundary_LandsExactly_ReturnsExactPrecedingInstructions`);
      a boundary whose forward decode does NOT land exactly on the target
      (mid-instruction) refuses with an EMPTY result rather than a
      misaligned guess
      (`.Misalignment_DoesNotLandExactly_RefusesWithEmptyResult`, negative-
      controlled -- see `DISASSEMBLY_PLAN.md`). End to end through the MCP
      tool at an ordinary breakpoint stop (past its routine's prologue, so a
      debug-info boundary exists): `before.refused=false` and the last
      returned instruction ends exactly at the stop address
      (`TMcpE2ETests.Disassemble_Before_ReturnsProvenPrecedingInstructions`).
- [ ] `before`'s PE-export-table fallback (`IDebugTarget
      .NearestExportedEntryBefore`, for a module with no debug info at all)
      has no automated fixture: the only symbol-less modules in the test
      fixtures (kernel32/ntdll) also have such large export tables that a
      targeted regression is hard to construct deterministically. Exercised
      only by construction (the same PE export-directory parse
      `DevTools\DisasmCoverage.exe`'s `TPEImage.ExportedFunctionRvas` already
      validates against real binaries, read from live memory instead of a
      file here) -- not by a DUnitX test.
- [x] DAP `disassemble` request + `instructionPointerReference` -- increment
      6, the last functional increment. Capability advertised
      (`Test_Initialize_AdvertisesSupportsDisassembleRequest`);
      `instructionPointerReference` on the top stack frame matches the
      independent Registers-scope RIP oracle
      (`Test_StackTrace_InstructionPointerReference_MatchesRip`); forward
      decode returns exactly `instructionCount` real instructions starting
      exactly at `memoryReference`, strictly ascending
      (`Test_Disassemble_Forward_ReturnsExactCountAtInstructionPointer`);
      negative `instructionOffset` at a stop with a provable boundary returns
      a REAL preceding instruction ending exactly at the stop address, reusing
      `Disassembler.DisassembleBackward` per the increment-4 decision, not
      re-deriving it
      (`Test_Disassemble_NegativeOffset_ProvenBoundary_ReturnsRealPrecedingInstruction`);
      an address with no proven boundary in either direction (`0x1000`, inside
      Windows' reserved NULL-page region) returns EXACTLY the requested count
      with every slot marked `presentationHint: 'invalid'`, no
      `instructionBytes`, never a guessed decode
      (`Test_Disassemble_UnprovenAddress_MarksEveryInstructionInvalid_NeverGuessed`).
      All five run under both the mono and BPL fixture. Negative-controlled
      (5 independent controls: capability flag, `instructionPointerReference`
      emission, the dispatch line, the boundary lookup, and the
      `presentationHint` marking) -- exact failure text in `DISASSEMBLY_PLAN.md`
      "Verified in increment 6".
- [ ] No test drives a REAL VS Code Disassembly View against the adapter --
      every assertion above is at the DAP protocol layer through
      `DebuggerTests\DapClient.pas`, the same synchronous test client every
      other DAP integration test in this suite uses.
- [ ] DAP-layer Win32 (32-bit target) coverage for `disassemble` -- not
      written this increment, same scoping choice as `setInstructionBreakpoints`
      below: bitness is already proven at the MCP layer
      (`Disassemble_Win32_Forward_ReturnsDecodedInstructions`), and DAP's
      `HandleDisassemble` shares the exact same `TargetLayout.PointerSize` ->
      machine-mode dispatch MCP's does.
- [ ] No test exercises a request whose window straddles `memoryReference`
      with a NEGATIVE `instructionOffset` smaller in magnitude than
      `instructionCount` (the mixed backward+forward case) -- covered by
      construction (the same `TrueNegCount`/`PosCount` split in
      `HandleDisassemble` handles it), not by a dedicated test. The two
      shipped negative-offset tests are the reaches-`memoryReference`-exactly
      case and the entirely-below-zero refusal case.

## N. Address breakpoints (DISASSEMBLY_PLAN.md increment 5)

- [x] Engine plant/refuse: an address inside the (already loaded) main exe
      resolves to `(module, rva)` and actually stops the target on a LATER
      call, not merely reports `verified:true`
      (`DebugSessionTests.AddrBp_MainExe_SetAtKnownAddress_StopsThere`).
      Negative-controlled: caught a real cross-layer identity bug on its
      first run (the main-exe module-name sentinel differs between the
      session and engine layers) -- full detail in `DISASSEMBLY_PLAN.md`
      "Verified in increment 5".
- [x] Conditions/hit-counts reuse the SAME per-breakpoint machinery a source
      breakpoint uses, not a parallel implementation: `hitCondition '>=2'`
      on an address breakpoint skips the first hit exactly like
      `Breakpoint_HitCount_SkipsEarlyHits` proves for a source breakpoint
      (`AddrBp_HitCondition_SkipsEarlyHits`).
- [x] Refusal: an address not inside any currently loaded module is refused
      with a reason and never appears in `list_breakpoints` -- never planted
      at a VA that might belong to something else later
      (`AddrBp_RefusedWhenAddressNotInAnyLoadedModule`, negative-controlled).
- [x] `list_breakpoints` carries BOTH kinds in one list, each stating which
      kind it is (`AddrBp_ListBreakpoints_ReportsBothKinds`, negative-
      controlled).
- [x] Remove unplants for real (the INT3 is gone from the target, not just
      from the session's own list) — mirrors `RemoveAllBreakpoints_
      ClearsPlantedInt3`'s proof shape (`AddrBp_Remove_
      UnplantsAndDoesNotStopAgain`, negative-controlled).
- [x] **The BPL fixture, where module+RVA identity earns its keep.** An
      address breakpoint set ONCE, while stopped at the first load, survives
      `TestPackage.bpl` unloading and reloading (`--reload-package`) and
      fires AGAIN with no second set call -- proven at the session layer
      (`AddrBp_Bpl_UnloadReload_Rebinds`) and mirrored end to end through
      both frontends (`TMcpE2ETests` uses the disassembled/echoed address
      convention on the mono fixture instead, see below; DAP's
      `Test_SetInstructionBreakpoints_Bpl_UnloadReload_Rebinds` drives the
      exact same package lifecycle). Negative-controlled: BOTH the load-side
      and unload-side repost call had to be disabled together to break it
      (disabling only one is not a sufficient negative control -- the
      unload-side repost's queued command gets drained by the NEXT load
      event anyway; see `DISASSEMBLY_PLAN.md` "Traps found in this
      increment").
- [x] MCP `set_breakpoint_at_address` / `remove_breakpoint_at_address`, both
      bitnesses, using the documented "feed a real stop's own echoed address
      straight back in" workflow
      (`TMcpE2ETests.SetBreakpointAtAddress_UsingDisassembledAddress_
      StopsAgain` x64, `.SetBreakpointAtAddress_Win32_StopsAgain` x86,
      `.SetBreakpointAtAddress_RefusedWhenNotInAnyLoadedModule`,
      `.RemoveBreakpointAtAddress_UnplantsAndDoesNotStopAgain`).
- [x] DAP `setInstructionBreakpoints` + `supportsInstructionBreakpoints`,
      mono (`Test_SetInstructionBreakpoints_Basic_StopsAndVerifies`,
      reading the exact stop address off the DAP Registers scope since no
      address-echoing stack-frame field existed yet at the time -- increment
      6 later added `instructionPointerReference`, not retrofitted into this
      test) and the BPL reload scenario above.
      Negative-controlled: commenting out the dispatch wire-up fails with
      `Value 'breakpoints' not found` (the generic unknown-command
      fallback), proving the wire-up itself is exercised, not just the
      session mechanism underneath it.
- [ ] DAP-layer Win32 coverage for `setInstructionBreakpoints` -- not written
      this increment (bitness is proven at the MCP layer; DAP is JSON glue
      over the same already-bitness-proven session code). A scoping choice,
      not an oversight -- recorded here rather than silently omitted.
- [ ] No automated fixture proves the module unload transition's `Verified`
      flip is visible mid-flight (between `UnloadPackage` and the next
      `LoadPackage`) -- only the eventual outcome (refires after reload) is
      asserted. The transition would need polling `ListBreakpoints` from
      inside the pump loop at an unpredictable moment, which is exactly the
      kind of timing-dependent assertion this project avoids.
- [ ] No live DAP `breakpoint`-changed event fires when an address
      breakpoint's `Verified` flips on module unload/reload (unlike a source
      breakpoint's verified-flip, which fires one via `OnBreakpointChanged`).
      A follow-up, not a correctness gap: a fresh `list_breakpoints` /
      `setInstructionBreakpoints` call reports the current truth regardless.

## O. Instruction-granularity stepping (ASSEMBLY_LEVEL_DEBUGGING.md increment 1)

`DebuggerTests\InstructionStepTests.pas`, 8 scenarios x BOTH bitnesses as
separate test cases (16), driving `TDebugSession.StepInstruction` directly — no
DAP, no MCP (those are increments 2 and 4). The fixture is its own target,
`TestTarget\InstructionStepSample.dpr`, for the usual reason: adding scenarios to
`TestTarget` shifts RSM import indices and marker ordering. Every one was proven
RED by removing its rule and re-running; the measured failure text is in the
increment-1 report.

- [x] **One instruction, not one line.** The marker line is deliberately several
      instructions long, so the step must land at PC + the decoded length with
      the source line UNCHANGED
      (`*_Into_AdvancesOneInstructionAndEntersTheCallee`). RED control: degrade
      the plan to the source-level `smInto` and it runs to the next line.
- [x] **Step-into a `call` enters the callee** (same test, second half).
- [x] **Step-over does NOT single-step a `call`**: lands at PC + length, in the
      same frame, same routine (`*_Over_StaysInTheCallerFrame`). RED control:
      drop the call rule and it lands at the callee's entry.
- [x] **The stack-pointer guard, on a genuinely recursive callee**: stepping over
      the recursive `call` inside the OUTERMOST incarnation must land at the same
      stack pointer it started from (`*_Over_RecursiveCallee_StaysInTheOuterFrame`).
      RED control: zero `MinResumeSP` and it lands at the right address with a
      lower stack pointer — the innermost incarnation ended the step.
- [x] **A `rep`-prefixed instruction completes as ONE step**, for step-over AND
      step-into (`*_Over_/_Into_RepPrefixed_CompletesTheWholeStringOperation`).
      Proven by the COUNT REGISTER — 65536 before, 0 after — which needs no
      symbol resolution and cannot be satisfied by one iteration. RED control:
      drop the rep rule and the PC is byte-identical before and after.
- [x] **Step-out lands in the caller** with a risen stack pointer
      (`*_Out_LandsInTheCaller`). RED control: make it a trap-flag step and it
      stays inside the callee.
- [x] **Refusal when the disassembler backend is unavailable**, for all three
      kinds, with the session left stopped and the PC unmoved
      (`*_Refused_WhenDisassemblerUnavailable`). The backend is an INJECTED
      `IDisassembler` double with `Available=False`, not a bad DLL path: the
      Zydis loader is a process-wide one-shot latch (`TRAPS.md`).
- [x] **A watchpoint firing inside a stepped-over call is not the step
      completing** (`*_WatchpointHitDuringStepOver_IsNotAStepCompletion`) — the
      instruction-granularity twin of the existing source-level DR6 tests. RED
      control: remove the in-flight-step gate in the DR6 branch and the step
      stops inside the callee, at the write.
- [ ] The `iskOut` branch that refuses because NO return address can be proven
      (x64 code with no unwind data and no frame pointer) has no fixture — the
      same limitation `TRAPS.md` already records for the x86 walk, since dbghelp
      knows every test module. What IS proven is that the refusal MECHANISM
      works and leaves the session untouched, via the unavailable-backend test.
- [ ] No test drives instruction stepping on a NON-stopped session or an unknown
      thread id; both are guarded in `StepInstruction` and answered with a
      reason, but only by construction.

## P. DAP stepping granularity (ASSEMBLY_LEVEL_DEBUGGING.md increment 2)

`DebuggerTests\InstructionStepDapTests.pas`, driving the real adapter process
over stdio (`TDapClient`) against the SAME `InstructionStepSample.exe`/`.map`/
`.rsm` fixture increment 1 built — no new fixture needed. Scope: this file
proves the DAP PLUMBING (does `granularity: "instruction"` reach
`TDebugSession.StepInstruction` with the right `TInstructionStepKind`, does a
refusal reach the client as a failed request, is the unchanged path truly
unchanged); the ENGINE semantics (call/rep/recursion rules, every refusal
reason) are InstructionStepTests.pas's job (section O) and are not
re-proven here.

- [x] **Capability advertised** (`Capability_SupportsSteppingGranularity_
      IsAdvertised`): the `initialize` response carries
      `supportsSteppingGranularity: true`.
- [x] **`stepIn` with `granularity: "instruction"` stays on the source line**
      (`*_StepIn_Instruction_AdvancesOneInstructionSameLine`, both bitnesses,
      at the same `INSTR_MULTI` marker increment 1 uses): the line is
      unchanged and the instruction pointer moved. RED control: comment out
      the `WantsInstructionGranularity` dispatch in `HandleStepIn` — the
      request falls through to the old `FSession.StepInto` path, which runs
      to the NEXT source line, and the "line unchanged" assertion fails
      (measured: line advanced from the marker line to the next statement).
- [x] **`next` with `granularity: "instruction"` stays on the source line**
      (`*_Next_Instruction_AdvancesOneInstructionSameLine`, both bitnesses,
      same marker and mechanism). Same RED control, applied to `HandleNext`.
- [x] **`stepOut` with `granularity: "instruction"` lands in the caller**
      (`*_StepOut_Instruction_LandsInTheCaller`, both bitnesses, at
      `INSTR_CALLEE_BODY`): the frame name changes from the callee to the
      caller. RED control here is a Kind-mapping mutation rather than a
      revert, and it has to be: in this NON-recursive scenario the pre-
      existing source-level `stepOut` also lands correctly in the immediate
      caller (it uses the same `FStepOverVA`/`FStepResumeSP` one-shot
      machinery `iskOut` reuses), so disabling the dispatch alone does not
      change the observable outcome — reverting it is not a valid negative
      control here (see TRAPS.md, "Proving a fix"). Swapping the mapped kind
      from `iskOut` to `iskInto` in `HandleStepOut` IS a valid control: the
      step then stays inside the callee (one more instruction into the SAME
      routine) and the "landed in caller" assertion fails.
- [x] **Granularity absent / `"statement"` is BYTE-IDENTICAL to pre-increment-2
      behaviour** (`X64_StepIn_GranularityAbsent_StillAdvancesToNewLine`,
      `X64_StepIn_GranularityStatement_StillAdvancesToNewLine`,
      `X64_Next_GranularityAbsent_StillAdvancesToNewLine`): the source line
      DOES change at the same `INSTR_MULTI` marker where the instruction-
      granularity tests above assert it stays put — the two are direct
      opposites of each other, at the identical stop. Win64 only: this is
      plain JSON-field parsing with no bitness-sensitive content, the same
      scoping call already recorded for `setInstructionBreakpoints`'
      DAP layer (section N).
- [x] **A refusal reaches the client as a FAILED request, not a silent
      success** (`Refused_WhenNotLaunched_ReachesClientAsFailedRequest`): an
      instruction-granularity `stepIn` sent before `launch` comes back
      `success: false` with a non-empty `message`. RED control: make
      `HandleInstructionStep` send `success: true` unconditionally before
      calling `StepInstruction` (the exact shape of the pre-existing
      `HandleNext`/`HandleStepIn`/`HandleStepOut` handlers) — the assertion
      that `success` is `False` fails.
- [ ] The other two increment-1 refusal reasons ("thread is not live", "no
      disassembler backend") are UNREACHABLE through the DAP wire protocol,
      not merely untested: `StepThreadFromArgs` folds any unmatched
      `threadId` back to 0 (the stopped thread, same fallback `stackTrace`
      uses), and there is no launch-config knob that forces the Zydis
      backend unavailable from outside the process. Both refusal MECHANISMS
      are fully covered at the engine level (section O).

## Q. MCP registers and instruction stepping (ASSEMBLY_LEVEL_DEBUGGING.md increment 4)

`DebuggerTests\McpE2ETests.pas`, driving the real `DelphiDebuggerMcp.exe`
process over stdio (`TMcpTestClient`). Registers use the mono `TestTarget`
fixture (`EVAL_SOURCE`/`EVAL_MARKER`, shared with the rest of this file);
stepping reuses increment 1's own fixture,
`TestTarget\InstructionStepSample.dpr` — no new fixture built for this
increment. Unlike DAP (in-process, `InstructionStepDapTests.pas`), MCP is a
separate exe, which makes the disassembler-unavailable refusal reachable from
OUTSIDE the process too (the same scratch-directory isolation trick
`Disassemble_ReportsUnavailable_WhenZydisDllNotFound` uses), not just at the
engine level.

**Registers** — the ENGINE values are already proven by DAP's own Registers
scope coverage; these tests prove the MCP TOOL surface (JSON shape, the
"must be stopped" gate, an unrecognised-name refusal):

- [x] **`get_registers`' RIP agrees with the call stack's own address for the
      SAME stop** (`GetRegisters_MatchesCallStackRip`) — a plain string
      comparison, since `RegisterToJson` and `FrameListToJson` use the
      identical `'0x' + hex` format. Also asserts the row count (18) and
      that RSP is non-zero and EFlags reports `size: 4`. RED control: rename
      the `get_registers` dispatch string so it falls through to "Unknown
      tool" — the test errors with an invalid class typecast (an array was
      expected, got the plain-text error wrapped as a JSON string).
- [x] **On a WOW64 (32-bit) target, `get_registers` describes an x86 register
      file** (`GetRegisters_Win32_ReportsAnX86RegisterFile`) — the one
      genuinely bitness-sensitive assertion here: `EIP` agrees with the call
      stack's own address, every row is `size: 4`, and `R8`/`R9`/`R15`/`RIP`/
      `RAX` are ABSENT. It previously asserted the opposite (`R8`..`R15`
      present, reading `"0x0"`), which was the shape of `TRegisterSnapshot`
      rather than a measurement of the target.
- [x] **Refused before any launch, with a reason** (`GetRegisters_RefusedBeforeLaunch`).
- [x] **`set_register` writes, and a LATER, independent `get_registers` call
      still sees it** (`SetRegister_WritesAndReadsBack`) — writes RAX to a
      16-hex-digit sentinel, checks the immediate response, then re-reads.
      RED control: same rename trick as `get_registers` — 3 of the 5
      register tests fail (`SetRegister_WritesAndReadsBack`,
      `SetRegister_UnknownName_Refused`, `GetRegisters_RefusedBeforeLaunch`'s
      message no longer names "stop").
- [x] **An unrecognised register name is refused, naming the bad name**
      (`SetRegister_UnknownName_Refused`).
- [x] **`set_register` on a WOW64 target — resolved in increment 6.** See
      section S below for the measurement and the fix
      (`TWin32Debugger.SetRegisterByName`).

**Instruction-granularity stepping** — the ENGINE rules (call/rep/recursion,
every refusal reason) are `InstructionStepTests.pas`'s job (section O) and
are not re-proven here; this proves `granularity:"instruction"` reaches
`TDebugSession.StepInstruction` with the right `TInstructionStepKind`, that a
refusal surfaces as `isError:true` (never a silent no-op or an unresolved
wait), and that `"statement"` (default) is untouched. MCP had NO coverage of
plain `step_over`/`step_into`/`step_out` before this increment, so the
granularity-absent tests below are also the first coverage of those tools at
all:

- [x] **`step_into` at instruction granularity advances exactly one
      instruction, same source line** (`StepInto_Instruction_
      AdvancesOneInstructionSameLine`, both bitnesses, at the same
      `INSTR_MULTI` marker increment 1/2 use). RED control: force the
      granularity check to always take the `"statement"` branch — both
      bitness cases fail (`Expected [63] but got [64]`, i.e. it ran to the
      next line), plus the disassembler-unavailable refusal test below (a
      statement-level step never refuses, so it silently accepted where it
      should have errored). NOT a valid control for
      `StepInto_Instruction_RefusedBeforeLaunch`: the statement-level
      fallback ALSO refuses before launch (`FSession.StepInto` raises "No
      active debuggee to step" for its own, unrelated reason), so that one
      test cannot distinguish the two code paths — recorded rather than
      silently claimed as proof.
- [x] **`step_over` at instruction granularity does the same, Win64 only**
      (`StepOver_Instruction_AdvancesOneInstructionSameLine`) — the
      call/rep-avoidance rules are already both-bitness-proven at the engine
      and DAP layers; this only needs to prove the Kind mapping reaches the
      engine, which is bitness-insensitive JSON glue.
- [x] **`step_out` at instruction granularity lands in the caller** (`StepOut_
      Instruction_LandsInTheCaller`, both bitnesses, at `INSTR_CALLEE_BODY`).
      RED control here needed the SAME non-obvious mutation increment 2's DAP
      test needed, not a plain revert: disabling the granularity dispatch
      does NOT fail this test, because the pre-existing STATEMENT-level
      `step_out` also lands correctly in the immediate caller in this
      non-recursive scenario (same `FStepOverVA`/`FStepResumeSP` machinery
      `iskOut` reuses) — measured, not assumed, before settling on the valid
      control: swap the `Kind` passed to `HandleStepTool` for the `step_out`
      tool from `iskOut` to `iskInto`. That fails both bitness cases
      (`landed in "InstrStepCallee", not in the caller`).
- [x] **Granularity absent, and explicit `"statement"`, are BYTE-IDENTICAL to
      pre-increment-4 behaviour** (`StepInto_GranularityAbsentOrStatement_
      StillAdvancesToNewLine`) — the source line DOES change at the same stop
      where the instruction-granularity test above asserts it stays put.
- [x] **An unrecognised `granularity` value is refused, never silently
      treated as `"statement"`** (`StepOver_UnknownGranularity_Refused`) —
      also asserts nothing moved (`get_debug_session_status` still reports
      the pre-call line). RED control: disable the validation branch — the
      call SUCCEEDS and the program counter visibly advances (`stopReason:
      "step"`, a new line), instead of being refused.
- [x] **Refused before any launch** (`StepInto_Instruction_RefusedBeforeLaunch`)
      — mirrors the DAP `Refused_WhenNotLaunched_...` control, but is a
      WEAKER control here (see above): both the instruction- and
      statement-level paths refuse before launch, for different reasons.
- [x] **Refused when the disassembler backend is unavailable, reached from
      OUTSIDE the process** (`StepInto_Instruction_
      RefusedWhenDisassemblerUnavailable`) — unlike DAP (where this refusal
      is only reachable in-process, via `SetInstructionDisassembler`), MCP
      is a separate exe: copying it to a scratch directory neither its
      own-directory Zydis.dll check nor its repo-relative fallback can
      resolve leaves nothing for `ZydisTryLoad`'s bare-name search to find,
      reproducing "unavailable" from a real external client. Also asserts
      nothing moved.
- [ ] The `iskOut` "no provable return address" refusal has no MCP fixture,
      for the same reason section O records at the engine level: it needs
      x64 code with no unwind data, and dbghelp knows every test module.

## R. DAP memory: readMemory/writeMemory, memoryReference (ASSEMBLY_LEVEL_DEBUGGING.md increment 3)

`DebuggerTests\MemoryDapTests.pas`, driving the real adapter process over
stdio (`TDapClient`), against the SAME `InstructionStepSample.exe`/`.map`/
`.rsm` fixture increments 1/2 built — no new fixture needed. `X` at the
`INSTR_MULTI` marker (a plain stack-resident Integer under this sample's
`{$O-}` build, value 7 at that stop) is the one local these tests read and
write. The ENGINE primitives (`IDebugTarget.ReadCodeMemoryAt`'s truncate-at-
region-boundary and INT3-restoring behaviour) are already proven at the
engine level (`DisassemblerTests.pas`, `InstructionStepTests.pas`); this file
proves the THIN layer on top: does the request reach the engine with the
right address/count, does a truncated/refused outcome come back reported
correctly rather than as a silent success, and does a variable's
`memoryReference` actually point at the address backing its displayed value.

- [x] **Capability advertised** (`Capability_SupportsReadWriteMemoryRequest_
      IsAdvertised`): the `initialize` response carries
      `supportsReadMemoryRequest: true` and `supportsWriteMemoryRequest: true`.
- [x] **`readMemory` on a local's `memoryReference` returns exactly the bytes
      backing its displayed value** (`*_ReadMemory_LocalVariable_
      MatchesDisplayedValue`, both bitnesses): reads `X`'s 4-byte slot and
      decodes base64 `data` to `[07,00,00,00]` (little-endian Integer 7), with
      `unreadableBytes` absent/0. RED control: disable `EmitVar`'s
      `memoryReference` emission — both bitness cases fail at "carries no
      memoryReference" before the read is even attempted (see the
      `memoryReference`-presence control below; the same mutation invalidates
      every test that starts from a variable's own reference).
- [x] **`writeMemory` on a local's `memoryReference` changes the value the
      NEXT `variables` request shows** (`*_WriteMemory_LocalVariable_
      ChangesVisibleValue`, both bitnesses): writes little-endian 42 into `X`,
      then re-fetches Locals and asserts the displayed value now contains
      `(0x2a)`. RED control: disable the `readMemory`/`writeMemory` dispatch
      cases in `ProcessRequest` — 12 of the 14 tests in this section fail (the
      2 survivors are the capability test and the memoryReference-presence
      half of the Registers-scope control, neither of which sends a
      `readMemory`/`writeMemory` request at all).
- [x] **A stack local carries `memoryReference`; the Registers scope never
      does** (`Variables_LocalCarriesMemoryReference_RegistersScopeDoesNot`) —
      the omission side of the "if in doubt, omit" rule, not just the
      presence side the read/write tests above prove. A register is a CPU
      register, not a byte-addressable location; `HandleVariables`' Registers
      branch builds its rows directly rather than through `EmitVar`, so this
      is structural, not a value check that happens to come out empty.
- [x] **A read that runs off mapped memory is a PARTIAL SUCCESS, never a
      failure** (`ReadMemory_UnmappedAddress_ReportsUnreadableBytesNotFailure`):
      reads 16 bytes starting at `0x10` (the reserved null-page region — never
      `MEM_COMMIT` for any usermode process, on either bitness, so this is a
      deterministic "definitely not there" address rather than a guess at a
      real boundary). Asserts `unreadableBytes = 16` and no `data` field.
      RED control: disable the `unreadableBytes`-computing branch in
      `HandleReadMemory` — this one test fails (`Expected [16] but got [0]`),
      nothing else does.
- [x] **An invalid `memoryReference` is refused, not silently read as address
      0** (`ReadMemory_InvalidMemoryReference_Refused`).
- [x] **`count` is a required field; omitting it is refused, not treated as
      count=0** (`ReadMemory_MissingCount_Refused`) — sent via raw JSON
      (`{"memoryReference":"0x1000"}`, no `count`) since `TDapClient.ReadMemory`
      itself cannot construct a malformed request.
- [x] **Refused before any launch** (`ReadMemory_RefusedWhenNotLaunched`) —
      mirrors the `Refused_WhenNotLaunched_...` pattern sections P/Q already use.
- [x] **A write that lands PARTLY (here: not at all) is refused when the
      caller did not opt into `allowPartial`** (`WriteMemory_
      UnwritableAddress_RefusedWithoutAllowPartial`): writes 4 bytes to
      `0x10`; `WriteMemoryPartial` reports 0 bytes landed, and without
      `allowPartial` that is a REFUSAL (`success:false`), never a quiet
      no-op — the message states how many bytes actually changed (0) so the
      caller is not left assuming the request had no effect at all when it
      might have partially. RED control: force the refusal check to `False`
      — this one test fails (the request wrongly succeeds).
- [x] **The SAME write, with `allowPartial: true`, succeeds and truthfully
      reports zero bytes written** (`WriteMemory_UnwritableAddress_
      AllowPartial_ReportsZeroBytesWritten`) — `bytesWritten = 0`, not the 4
      requested.
- [x] **`data` is a required field; omitting it is refused, not treated as
      "write zero bytes"** (`WriteMemory_MissingData_Refused`) — same raw-JSON
      technique as the `count` control above.
- [x] **Refused before any launch** (`WriteMemory_RefusedWhenNotLaunched`).
- [ ] **The "while running" gate on both requests is unverified** — matching
      `disassemble`'s own precedent (section M), a test that deliberately
      catches the debuggee mid-`continue` is racy to construct reliably in
      this fixture and was not attempted; the code path
      (`FSession.State <> dsStopped`) is the same shape `HandleDisassemble`
      already uses.
- [ ] **`memoryReference` on nested fields/array/Variant-array elements
      (`MemberFieldToSession`, `ExpandRttiTyped`, `ExpandProperties`
      field-backed properties, `ExpandDynArray`, `ExpandVariantArray` in
      `VariableExpander.pas`) is implemented but has no DAP-level test of its
      own** — only the top-level Locals-scope case above is driven end-to-end
      through a real adapter session. Each of those five sites sets
      `.Address` from a value already used for a genuine memory read one line
      away (`FieldAddr`/`ElemAddr`), the same mechanism proven for the
      top-level case, so the gap is coverage breadth, not a different
      mechanism.

## S. Register writes on a WOW64 target (ASSEMBLY_LEVEL_DEBUGGING.md increment 6)

`TWinDebugger.SetRegisterByName` had no WOW64 override, unlike every other
member of the thread-context funnel (`ReadThreadRegisters`, `SetThreadPc`,
`SetThreadTrapFlag`, `ReadDebugRegisters`/`WriteDebugRegisters`) — it always
used the native `GetThreadContext`/`SetThreadContext` pair. **Measured**
(`DevTools\Wow64RegWriteProbe.dpr`, both at the WOW64 loader breakpoint and at
a real application breakpoint, on both bitnesses):

- At the WOW64 loader breakpoint (before the 32-bit environment finishes
  initialising) a native write is genuinely invisible to
  `Wow64GetThreadContext` — reproduces the originally-suspected defect.
- At a REAL application breakpoint — an `INT3` planted in running 32-bit
  code, which is every stop this debugger actually reports to a user — the
  native and WOW64 views alias exactly, on this measured Windows build, for
  every field tested: `Rip`/`Rsp`/`Rbp` (control-flow registers) and every
  general-purpose register (`Rax`/`Rbx`/`Rcx`/`Rdx`/`Rsi`/`Rdi`). A native
  write reaches the guest-visible register correctly. The originally-assumed
  "silent wrong-register write" is NOT reproducible at any state the debugger
  actually presents to a user.
- **R8..R15 do not exist on x86 at any width, and this WAS a real, reachable
  defect independent of the aliasing question above**: the unfixed base
  class's name matching accepted `"R8"`..`"R15"` and reported success while
  writing a native-context field that means nothing on a WOW64 target.

Given the write path was unverified either way, `TWin32Debugger.
SetRegisterByName` (`WinDebuggerX86.pas`) was given a WOW64 override anyway
(Outcome 1 of the increment's two acceptable outcomes) — using the
documented-correct `Wow64Get/SetThreadContext` API instead of relying on
OS aliasing behaviour that is not guaranteed to hold on every Windows
version, matching the rest of the funnel, and closing the R8..R15 defect,
which is real regardless of the aliasing finding. R8..R15 are refused
outright (no logical register exists to write).

DAP `setVariable` on the `Registers` scope and MCP `set_register` share the
identical engine path (`TDebugSession.SetRegister` ->
`IDebugTarget.SetRegisterByName`) — proven, not assumed, by driving BOTH
surfaces:

- [x] **`DebuggerTests\DebugSessionTests.pas`, `TWin32RunControlTests`**
      (session/engine level, no DAP or MCP involved):
      `Win32_SetRegister_WritesAndReadsBack` (regression guard — passes with
      or without the fix, per the aliasing finding above) and
      `Win32_SetRegister_ExtendedRegister_Refused` (the real RED control:
      writing `R8` must be refused). RED control confirmed by temporarily
      falling back to the unfixed base implementation
      (`Result := inherited SetRegisterByName(...); Exit;`): the
      `WritesAndReadsBack` test still passed, `ExtendedRegister_Refused`
      failed with `Condition is True when False expected`.
- [x] **`DebuggerTests\McpE2ETests.pas`**: `SetRegister_Win32_
      WritesAndReadsBack` (regression guard) and `SetRegister_Win32_
      ExtendedRegister_Refused` (RED control, same shape as the session-level
      pair).
- [x] **`DebuggerTests\RegisterWriteDapTests.pas`** (new file — no DAP-level
      test of writing the Registers scope existed before this increment, on
      either bitness): `X64_SetVariable_Register_WritesAndReadsBack` (x64
      control), `Win32_SetVariable_Register_WritesAndReadsBack` (regression
      guard), `Win32_SetVariable_Register_ExtendedRegister_Refused` (RED
      control — asserts `success: false` and `body.error.format` names the
      register).
- [x] **A successful `setVariable` on a register answers with the new value**
      (`X64_`/`Win32_SetVariable_Register_ResponseCarriesNewValue`). Reported
      from the GUI: the write reached the register, but the response body went
      out empty, and VS Code — which replaces the displayed row with whatever
      the response carries — blanked the register, leaving the name with
      nothing after it. Both assert the response value is IDENTICAL to what
      the `Registers` scope reports for the same register, not merely
      non-empty. RED without the fix on both bitnesses, with the failure
      message carrying the literal `{}` that caused it.
- [x] **A 32-bit target reports a 32-bit register file**
      (`Win32_Registers_UseX86Names`): `EIP`/`ESP`/`EBP`/`EAX`..`EDI` present,
      `RIP`/`RAX`/`R8`/`R15` absent, and `EAX` rendered at 32-bit width
      (asserted by rendered LENGTH, so it holds whatever the register happens
      to contain — an earlier spelling of this check compared against a
      leading-zeros prefix and failed whenever `EAX` was legitimately small).
- [x] **The rename strands no caller**
      (`Win32_SetVariable_Register_AcceptsEitherSpelling`): a write named
      `RAX` still reaches `EAX` on a 32-bit target, while the row keeps the
      name the target owns.
- [ ] **Not verified on any Windows version other than the one this was
      measured on** (Windows 11, build 26200). The aliasing behaviour that
      makes the round-trip tests pass even without the fix is an OS
      implementation detail, not a documented Microsoft contract — the WOW64
      override is kept specifically so correctness does not depend on it
      holding elsewhere.
- [ ] **The "while running" gate on `setVariable`/`set_register` is
      unverified**, same racy-to-construct reason as sections M/R.

## T. Placeholder document disassembly (ASSEMBLY_LEVEL_DEBUGGING.md increment 5)

`DebuggerTests\PlaceholderDisassemblyTests.pas` — new file. Measured 2026-08-09
in VS Code: selecting a sourceless frame opens the adapter's placeholder
document, not the client's own Disassembly View, so the document's content had
to become real disassembly rather than only a paragraph of explanation
(`TDapServer.BuildPlaceholderDisassembly` / `FormatPlaceholderInstruction`,
appended by `SyntheticSourceText`). Mechanism: `DAP_DEBUGGER_ARCHITECTURE.md`,
"The document's content — increment 5".

Fixture: the SAME parked-worker-thread mechanism
`Test_SourcelessFrame_HasPlaceholderDocument` (`DebuggerTests.pas`, not
separately cataloged in this file) already proves reaches a genuinely
sourceless frame — `TestTarget.exe
--run-threads`, breakpoint at `THREADS_READY` (`TestTargetCore.pas`) on the
main thread, then a `stackTrace` on the spawned worker thread, which is parked
in `Sleep(INFINITE)` and therefore bottoms out inside ntdll/kernel32
(`Symbols = saNoSymbols`). `NoSourceStop.dpr` was not used here because at the
time an exception stop on it landed on a NAMED Delphi frame with real source,
never reaching the placeholder — that was `TrimRaisePlumbing` discarding the
faulting frame (fixed since; see section U and `DAP_DEBUGGER_ARCHITECTURE.md`,
"Frames versus the active frame"), not a property of the fixture. It would work
as a placeholder fixture today.

- [x] **`Win64_WorkerParkedInNtdll_PlaceholderShowsDisassemblyWithCurrentMarker`**
      — the header still names the `saNoSymbols` reason; the disassembly
      section is present; the current instruction carries both the `=>` marker
      and the `<-- current instruction` suffix; every line says `(no symbol)`
      (no Delphi provider covers ntdll/kernel32); the text never contains the
      literal phrase `Open Disassembly View` (that menu entry was never
      confirmed to exist) and does contain the hedged `where it offers one`
      phrasing instead. RED confirmed: reverting `DapServer.pas` to its
      pre-increment-5 state (via `git stash` on that one file — increments
      1-4/6 are committed, so this reverts exactly the increment-5 diff and
      nothing else) reproduces the OLD placeholder text (header only, no
      "Disassembly around the current instruction" section at all) and this
      test fails with `Condition is False when True expected. [placeholder
      must carry a disassembly section; got: No source available for this
      stack frame. ... Selecting a frame further down the call stack will
      open real source if any frame there has it.]` — the disassembly section
      is simply absent, exactly the pre-fix shape.
- [x] **`Win64_WorkerParkedInNtdll_HeaderStillNamesAddressAndStoppedState`** —
      regression guard on the UNCHANGED header text
      (`Test_SourcelessFrame_HasPlaceholderDocument`'s own assertions,
      duplicated here so a header regression fails two independent tests, not
      one). Passes with or without the increment-5 fix, by design — it is not
      a RED control.
- [ ] **The `saLoaded` case (debug info loaded, this address not covered) runs
      through the identical `BuildPlaceholderDisassembly` code path but was
      NOT exercised by an automated fixture** — no fixture parks a frame in a
      module that HAS debug info at an address the info does not cover. Only the
      header's `Reason`/`Advice` text differs between
      `saNoSymbols` and `saLoaded`, and that text is unchanged pre-increment-5
      code, unit-tested by construction of the existing `case F.Symbols of`
      branches, but the disassembly section specifically has not been observed
      rendering for a `saLoaded` frame.
- [ ] **The per-instruction "line known, file not on disk" annotation
      (`FormatPlaceholderInstruction`'s `ResolveSourcePath` branch) is
      implemented but not independently exercised by a test.** Neither the
      `NoSourceStop.dpr` scenarios nor the parked-worker fixture surfaces a
      nearby instruction whose line IS known but whose file cannot be
      resolved — building a fixture for exactly that byte pattern was out of
      scope. The code path is the SAME one `disassemble`'s `BuildDapInstruction`
      already uses for `location.name`/`line` (increment 6), which IS
      exercised by the `disassemble` request tests (section M).
- [ ] **The Zydis-unavailable fallback (`Disasm.Available = False`) is not
      exercised at the DAP-adapter-process level**, same limitation increment
      1 already recorded: `ZydisApi.ZydisTryLoad` is a one-shot,
      process-wide latch with no launch-config knob to force it unavailable
      from outside the process, and the adapter runs as a separate executable
      from `RunTests.exe`. Verified by code inspection instead: `if not
      Disasm.Available then Exit('Disassembly is unavailable: ' +
      Disasm.StatusText + '.');` is the first statement after constructing
      the disassembler, identical in shape to `HandleDisassemble`'s own
      (tested) refusal.

## U. Exception stops: which frames exist vs which frame answers

Three tests, covering the separation described in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Frames versus the active frame". They exist
because one mechanism — `TSourceResolver.TrimRaisePlumbing` deleting the leading
frames — was carrying three unrelated responsibilities at once (which frames
exist, where the editor points, which frame locals come from), so fixing any one
of them broke the others.

- [x] **`ExceptionInOsCode_TopFrameIsTheFaultingFrame`**
      (`DebugSessionTests.pas`) — `NoSourceStop.exe -os` faults inside ntdll's
      `RtlMoveMemory` reading address `$1`. Frame 0 must name `ntdll` and carry
      no source, AND the stack below it must still reach `NoSourceStop.dpr`.
      Both bitnesses, failures collected. Before the fix frame 0 was the calling
      Delphi frame, with source, and the ntdll frame was absent from the array
      entirely.
- [x] **`ExceptionStop_DefaultFrameServesLocals_ExplicitSelectionWins`**
      (`DebugSessionTests.pas`) — the ordinary Delphi `raise` path
      (`TestTarget --run-deep-nested-raise`), which is what regressed when the
      trim stopped discarding plumbing. Asserts, per bitness: `RnInner` is on
      the reported stack at an index **> 0** (the frames above the raise site
      were not discarded); `DefaultFrameIndex` equals that index; `GetLocals`
      with no selection returns `RnInnerVal`; a frame-less `Evaluate` resolves
      `RnInnerVal`; `SelectFrame(0)` does NOT return it (explicit selection of
      the RTL/OS frame wins); `ClearFrame` restores the default.
      **RED confirmed**: `git stash push -- DebuggerCore/DebugSession.pas` (which
      leaves the new by-name trim in `SourceResolver.pas` in place, reproducing
      exactly the intermediate broken state) + rebuilt runner → fails with
      `Win64: RnInnerVal missing with no frame selected -- locals did not come
      from the default frame | Win32: <same>`. The `DefaultFrameIndex`
      assertion has to be commented out for the control to compile, since the
      property does not exist without the fix.
      Note on the evaluate assertion: it reads a local of the RAISING procedure,
      not of an enclosing one — the x86 nested-proc static link reaches only one
      level up, so `RnOuter` fails on Win32 for a reason unrelated to frame
      selection (measured; `DeepNested_LocalsResolveAtExceptionStop` asserts
      `RnOuter` and is Win64-only for the same reason).
- [x] **`Test_ExceptionStop_LocalsDefaultToRaisingFrame_ScopesFrameWins`**
      (`DebuggerTests.pas`, runs in BOTH the mono and BPL fixtures) — the same
      rule over the DAP wire. `variables` on the Locals scope BEFORE any
      `scopes` request returns `RnInnerVal` (the default frame);
      `scopes(frameId: 0)` then does NOT; `scopes(frameId: <RnInner's id>)`
      does again. Also asserts `RnInner`'s frame id is > 0, so the test fails
      rather than passing vacuously if the plumbing frames are ever discarded
      again.

Diagnostics: `DevTools\ExceptionStopProbe.exe <exe> <sourceRoot> [-args ...]
[-filters ...] [-frames N]` drives a real `TDebugSession` to the first exception
stop and prints the RAW walk, the REPORTED stack, the locals with no frame
selected, and the locals of each of the first N frames selected in turn. That
side-by-side view is what separates "the stack is wrong" from "the stack is
right and the wrong frame answered".

## V. Stepping at an exception stop

Twelve tests in `DebuggerTests\ExceptionStepTests.pas`, a NEW fixture rather than
an addition to `DebuggerTests.pas` / `DebugSessionTests.pas`. Debuggee:
`DevTools\Fixtures\ExcNestFixture.dpr` (both bitnesses, built by
`DevTools\build_exc_fixture.bat`, which `build_and_run.bat` and
`build_target.bat` now call). It is REUSED rather than replaced by new scenarios
in `TestTarget`, which would shift RSM import indices and marker ordering.

The fixture gained one orthogonal switch for this work, `-nofinally`: without it
every scenario lands in the intervening `try/finally`, because that is the
handler the exception reaches first — which is the correct answer, and also
makes the `except` variants unreachable as a landing site. Combined with
`-bare` / `-two` / `-av` it gives every construct on both bitnesses.

Each test is bitness-parameterised and COLLECTS its failures (both executables
are called `ExcNestFixture.exe`, so a message built from the file name cannot
identify the bitness).

- [x] **`Win64_Step_LandsInTheFinallyThatRunsFirst`** — no switches: the step
      lands on the `finally` funclet (`FINALLY_BLOCK`), not on the outer
      `except`, because the finally receives the exception first.
- [x] **`Win64_Step_LandsInTheOnClauseBlock`** — `-nofinally`, lands on the
      `on E: Exception do` line.
- [x] **`Win64_Step_LandsInTheBareExceptBlock`** — `-nofinally -bare`. The
      landing line is the last line of the `try` body, which is what the line
      table attributes that address to (`EH_FORMAT_NOTES.md`); asserting the
      `except` statement's own line would fail on working behaviour.
- [x] **`Win64_Step_LandsInTheMATCHINGClauseOfTwo`** — `-nofinally -two`, whose
      FIRST clause is `on E: EAccessViolation` and does not match. Landing on
      clause 0's line would mean the debugger took entry 0 of the table.
- [x] **`Win64_Step_AccessViolation_LandsInTheFinally`** — `-av`, a hardware
      fault: no Delphi exception object, a different code, and frame 0 IS the
      faulting instruction.
- [x] **`Win64_StepIntoAndStepOut_LandWhereStepOverDoes`** — all three kinds mean
      the same thing at an exception stop.
- [x] **`Win64_Step_DoesNotRefireTheSameException`** — the reported symptom
      stated as a property. **Must use `-av`**: a Delphi `raise` is a software
      `RaiseException` call, so swallowing it lets the call return and the step
      wanders off instead of looping. Only a hardware fault re-executes.
- [x] **`Win32_Step_LandsInTheOnClauseBlock`**, **`Win32_Step_LandsInTheMATCHINGClauseOfTwo`**
      — the only x86 construct whose block address is derivable (the
      `@HandleOnException` stub is followed by a clause table of absolute VAs).
- [x] **`Win32_Step_TryFinally_RefusesAndNamesTheConstruct`**,
      **`Win32_Step_BareExcept_RefusesAndNamesTheConstruct`** — the deliberate
      negative half. Asserts the step is REFUSED and that the reason names the
      construct (`try/FINALLY`, `bare \`except\``), the stub
      (`HandleFinally` / `HandleAnyException`) and the words `not derivable`.
- [x] **`Step_AtAnOrdinaryStop_IsStillFireAndForget`** — the routing must be
      invisible at a plain breakpoint stop, on both bitnesses.

**RED confirmed** by restoring the defect in two places at once —
`TDebugSession.PostSourceStep`'s `StoppedOnUndeliveredException` routing disabled
AND the three step handlers' `ReleasePendingEvent(ContStatus)` changed back to
`ReleasePendingEvent(DBG_CONTINUE)` — then rebuilding the runner. **11 of 12 go
red** (10 in one pass, plus `Win64_Step_DoesNotRefireTheSameException` once it
was switched from a Delphi raise to `-av`; the twelfth is the no-regression
surface test and is correctly unaffected):

```
Win64_Step_LandsInTheFinallyThatRunsFirst   landed outside the fixture source: (blank)
Win64_Step_LandsInTheOnClauseBlock          landed outside the fixture source: (blank)
Win64_Step_LandsInTheBareExceptBlock        landed outside the fixture source: (blank)
Win64_Step_LandsInTheMATCHINGClauseOfTwo    landed outside the fixture source: (blank)
Win64_Step_AccessViolation_LandsInTheFinally
        the step did not report a step stop (reason 3) at ExcNestFixture.dpr:52
Win64_StepIntoAndStepOut_LandWhereStepOverDoes   (both kinds, same as above)
Win64_Step_DoesNotRefireTheSameException
        Expected [0] but got [1] the step produced another EXCEPTION stop at
        ExcNestFixture.dpr:52 instead of a landing (the exception was swallowed
        and the faulting instruction re-executed)
Win32_Step_LandsInTheOnClauseBlock          landed on line 56, expected 84
Win32_Step_LandsInTheMATCHINGClauseOfTwo    landed on line 56, expected 110
Win32_Step_TryFinally_RefusesAndNamesTheConstruct
        the step was ACCEPTED and landed at ExcNestFixture.dpr:56 -- it was
        expected to refuse, because the block address is not derivable here
Win32_Step_BareExcept_RefusesAndNamesTheConstruct   (same)
```

`ExcNestFixture.dpr:52` is `AV_SITE` — the faulting instruction itself, reported
again as an exception: the field-reported loop, reproduced. Line 56 is the `end;`
of `Level3Raise`: a plausible-looking stop that is simply wrong, which is what
the x86 refusals replace.

Diagnostics: `DevTools\ExcHandlerProbe.exe <exe> [-args ...] [-plant] [-tf]` —
see `EH_FORMAT_NOTES.md`.

## W. Watchpoints on a computed address (DATA_BREAKPOINTS_PLAN.md, case 4)

`DebuggerTests\DataBpExpressionTests.pas` — new file. A watch target used to have
to be a NAME (a variable to right-click) or a literal address a caller already
knew. That covers "who changes this variable" and misses what watchpoints are
mostly reached for: *who is writing past the end of my array*, where the
interesting byte belongs to no variable at all.

Fixture: `TestTarget --run-databp-buffer` (`RunDataBpBufferFixture`).
`GDataBpBuffer` is a `TDataBpGuardedBuffer` record — `Before`, `Data[0..7]`,
`After` — because only a record guarantees the guard bytes sit either side of the
buffer; the linker orders separate globals as it pleases. `DataBpBufferWriter`
writes `Data[0]`, then `Data[High(Data)]` (correct), then `After` (the overrun).

- [x] **`supportsDataBreakpointBytes` is advertised**
      (`Capability_DataBreakpointBytes_IsAdvertised`). Without it VS Code never
      offers "Add Data Breakpoint at Address", and the whole path is unreachable
      from the GUI however well it works underneath.
- [x] **An expression naming a cell no variable names arms and fires**
      (`Expression_LastArrayElement_ArmsAndFires`):
      `GDataBpBuffer.Data[High(GDataBpBuffer.Data)]`. Also asserts the width came
      from the ELEMENT type (1 byte, not the pointer width a bare address would
      have defaulted to) and that the stop names the EXPRESSION, not the hex
      address it resolved to.
- [x] **The overrun, through the address form**
      (`AddressForm_ByteAfterTheBuffer_ArmsAndFires`): `asAddress` +
      `bytes: 1`, exactly what the VS Code panel sends. Asserts old -> new and
      that the stop names the writing thread.
- [x] **A width the hardware lacks is refused by name**
      (`AddressForm_UnsupportedWidth_Refused`): 3 bytes is not rounded up to 4 —
      the hardware ignores the low address bits, so a widened watch silently
      covers a neighbouring cell.
- [x] **An odd address is no longer refused for alignment nobody asked for**
      (`OddAddress_ChoosesAFittingWidth_InsteadOfRefusing`). RED before
      `WidthFittingAddress`: a literal always took the pointer width and was then
      refused unless 8-aligned.
- [x] **...but an explicitly requested width is honoured strictly**
      (`OddAddress_WithExplicitWiderWidth_Refused`): 8 bytes at an address that
      cannot be 8-aligned is refused, never narrowed behind the caller's back.
- [x] **An unknown bare NAME stays "unresolved symbol"**
      (`UnknownBareName_StillRefusedAsASymbol`) — never reinterpreted as
      arithmetic that happens to evaluate to something.

Three evaluator defects were found by these tests and fixed in `ExprEval`, so
`evaluate` and every watch expression gained them too: `@` parsed only a bare
`Primary` (so `@Rec.F`, `@Arr[I]`, `@(expr)` all failed); a STATIC array field
was missing from the "is this value indexable" test, so `Rec.Buf[1]` was reported
as `<Buf not found>` after `Rec.Buf` had just resolved as an array; and
`High`/`Low`/`Length` did not know static arrays, whose bounds are in the type.
The probe that established all three, before any of them were fixed, was a
throwaway test that evaluated nine spellings and failed with the results — worth
repeating rather than guessing at a parser from the outside.

## X. Long strings and large memory blocks (MCP `maxStringLength`, `read_memory`)

Contract in `MCP_SERVER.md` "Long strings and memory blocks", mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md` "String length limit".

Reader level — `ValueReaderTests.TStringReaderLimitTests`, against
`TFakeMemTarget` (no debuggee; windows padded to whole pages, see `TRAPS.md`):

- [x] **A header length is believed above 4096 only when it is plausible**:
      unreadable payload (`UnicodeString_HugeGarbageLength_NotTrusted`, a
      50 000 000-char claim), wrong code page (`UnicodeString_WrongCodePage_NotTrusted`),
      refCnt 0 (`AnsiString_ZeroRefCount_NotTrusted`), BSTR without terminator
      (`WideString_MissingTerminator_NotTrusted`); each falls back to 4096 with
      the reason in the marker. A plausible one is read whole
      (`UnicodeString_PlausibleHeader_ReadWhole`); at the default limit nothing is
      verified (`UnicodeString_DefaultLimit_TruncatesWithMarker`).
- [x] **A long AnsiString is truncated with a marker, never `''`**
      (`AnsiString_OverDefault_TruncatedWithMarker`). RED before: zero bytes
      with success.
- [x] **A partial read keeps the readable prefix** (`PartialRead_KeepsTheReadablePrefix`).
- [x] **A cut never splits a character**: surrogate pair
      (`Truncation_DoesNotSplitASurrogatePair`), UTF-8 sequence
      (`Truncation_DoesNotSplitAUtf8Sequence`), DBCS pair walked from the start
      (`WholeCharacterPrefix_Dbcs_WalksFromTheStart`; passes trivially where code
      page 932 is not installed).
- [x] **PAnsiChar / PWideChar**: 300 characters read whole
      (`PWideChar_300Chars_ReadWhole`, `PAnsiChar_300Chars_ReadWhole` — RED before:
      the last 44 characters); a marker at the limit
      (`PAnsiChar_OverLimit_MarkedAsTruncated`) but none at exactly the limit
      (`PWideChar_ExactlyAtLimit_NoMarker`); a terminator in the last bytes of a
      readable region is found (`PAnsiChar_TerminatorAtPageEdge_Found`,
      `PWideChar_TerminatorAtPageEdge_Found` — RED before: the fixed 256-element
      chunk failed the read); no terminator before unreadable memory is reported
      as such (`PAnsiChar_NoTerminatorBeforeUnreadable_MarkedPartial`).

End to end — `McpE2ETests`, fixture `DebuggerTests\TestTarget\LongStringSample.dpr`
(Win64; also built for Win32). Every text is the pattern `a..z` repeated, so a
test recomputes it; `MakePageEdgeStrings` puts two strings in the last bytes
before a `PAGE_NOACCESS` page.

- [x] **Default: every kind truncated with a marker, lists unchanged**
      (`LongStrings_Default_TruncatedWithMarker_ListsUnchanged`): UnicodeString,
      WideString, AnsiString, RawByteString, UTF8String (cut moved back off a
      2-byte sequence), PAnsiChar/PWideChar of 5000; 300-char and page-edge
      pointer strings whole; then `get_locals` and the snapshot still at 4096
      right after a `get_variable` with `maxStringLength: 20000`.
- [x] **`maxStringLength`** (`LongStrings_MaxStringLength_ReturnsWholeValue_AndRefusesOutOfRange`):
      whole values for every kind, the limit honoured (5000 of 10 000), the
      ceiling accepted, a called function's result (`LongTextOf(10000)`) default
      and raised, and `0`, `-5`, `1048577`, `1.5`, `"100"`, `true` refused on both
      tools. The UTF8String row accepts the `RawByteString` rendering as well —
      TD32 `$0036` names the whole AnsiString family (`KNOWN_UNKNOWNS.md`).
- [x] **`read_memory`** (`ReadMemory_LargeCount_TextFormats_PartialRead`): `hex`
      of 4 bytes has exactly the old fields; 20 000 bytes as `utf16` and as `hex`;
      `utf8` cut moved back to a whole character; `ansi` with `codePage` 1252 and
      with the system default echoed; `stopAtNull` in `ansi` and `utf16`; a block
      running into the `PAGE_NOACCESS` page returns its 16 readable bytes with
      `partial`/`failedAt`, and a block starting there is an error; `count` at the
      ceiling accepted.
- [x] **`read_memory` refusals** (`ReadMemory_InvalidArguments_Refused`): `count`
      0 and 1 048 577, unknown `format`, `codePage` with `utf8`, out-of-range and
      uninstalled code pages, `stopAtNull` with `hex`.
- [x] **Schemas** (`ToolSchemas_NoResultSizeMeta_MaxStringLengthOnSingleValueTools`):
      no tool declares `_meta["anthropic/maxResultSizeChars"]`, so Claude Code
      saves a large result to a file rather than putting it whole into the
      model's context; `maxStringLength` on the two single-value tools only.

## Y. Release of synthetic-call results

Fixture `DebuggerTests\TestTarget\CallResultSample.dpr` (Win64 and Win32): each
`Shared*` function returns a value that shares a reference with a global, and
`TextRefCount` / `VariantTextRefCount` / `IntfRefCount` (plain Integers, which
leave nothing behind) let the program itself report the counts. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "What a synthetic call leaves behind".

- [x] **Released when the debuggee resumes, held until then**
      (`McpE2ETests.CallResults_ReleasedWhenTheDebuggeeResumes`,
      `CallResults_Win32_ReleasedWhenTheDebuggeeResumes`): after three
      `SharedText()`, two `SharedVariant()` and two `SharedIntf()` evaluations
      the counts are above their baseline while stopped (the values are still
      shown and expandable) and back at 1 / 2 / 1 after `continue_and_wait`; the
      region holding a string literal the debugger built for an expression is
      unmapped by then. RED with the release disabled: the string count stayed
      at 4.
- [ ] Dynamic arrays and records with managed fields are not released
      (`KNOWN_UNKNOWNS.md`).

## Z. Standard handles of a launched debuggee

Fixtures `DebuggerTests\TestTarget\StdioConsoleSample.dpr` (console subsystem, the
only console fixture) and `StdioGuiSample.dpr` (its GUI twin), both running
`StdioSampleCore.RunStdioScenario`: a line on stderr, a stdout fragment with no
line break, a first-chance `EStdioSampleMarker`, then a stdin read whose byte
count is printed. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Debuggee standard
handles".

- [x] **MCP: the protocol survives a console debuggee, its output is captured**
      (`McpE2ETests.ConsoleDebuggee_StdioIsCaptured_ProtocolStaysClean`):
      `continue_and_wait` returns the stop on the marker, the stderr line and the
      fragment are in `get_debuggee_output` by then, and the rest, with
      `STDIN_BYTES=0`, by the exit. RED before the fix: `MCP read timeout`, the
      reply arrived glued behind the fragment.
- [x] **DAP: the same over the adapter**
      (`BugRegressionTests.ConsoleDebuggee_StdioArrivesAsOutputEvents_ProtocolStaysClean`):
      the whole scenario's text arrives in `output` events. RED before the fix:
      no output event ever arrived.
- [x] **A GUI debuggee is left alone**
      (`McpE2ETests.GuiDebuggee_KeepsNoStandardHandles`): it runs to its exit and
      nothing it writes through standard handles appears. Green before the fix
      too: a GUI program never received the server's handles.
- [x] **Output of an evaluated call: drained, held, reported**
      (`McpE2ETests.ConsoleDebuggee_OutputOfAnEvaluatedCall_IsReported`): at the
      `STDIO_EVAL` breakpoint, `evaluate_expression` calls
      `StdioSampleCore.WriteBulkOutput(100000)`, which writes 100 KB to stdout
      and one `OutputDebugString` line. The call succeeds well inside the
      watchdog, and the whole text plus the debug string are in
      `get_debuggee_output` afterwards. RED before the fix: `<method invocation
      failed>` -- the call's own event pump never read the pipe, so the callee
      blocked in `WriteFile` until the watchdog; its `OutputDebugString` events
      were dropped.
- [x] **MCP: pause / wait on a debuggee already stopped answer at once**
      (`McpE2ETests.PauseAndWait_WhenAlreadyStopped_AnswerAtOnce`, uses
      `StdioGuiSample` only as a target to stop at the entry): both return the
      `stopped` snapshot in well under 5 s, and the run then continues to its
      exit with no stray pause. RED before: each waited for a next stop that never
      came and answered at the timeout. Found while diagnosing the stdio report,
      whose `pause_execution` calls took 30 s each.

## AA. Code map (PROFILER_COVERAGE_PLAN.md increment 2)

`DebuggerTests\CodeMapTests.pas`, fixture `TCodeMapTests`. No debug session:
the fixture binaries are read as files. Unless a line says otherwise a test
runs on `TestTarget.exe` and `TestSubject.bpl`, both bitnesses, and collects
its failures across the four. The expectations come from the providers' own
point lookups, not from hand-written values. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Code map".

- [x] **TD32 line table = the reader's point lookups**
      (`CodeMapTests.Td32_LineRecordTable_AgreesWithThePointLookups`): one
      record per `SortedRvas` entry, strictly ascending, same file and line as
      `RvaToSourceLine`, every record with a unit, no file with a path.
- [x] **TD32 routine ranges = the reader's point lookups**
      (`CodeMapTests.Td32_RoutineRanges_AgreeWithThePointLookups`): start and
      name as `RvaToFunctionStart` / `RvaToFunctionName` give them, the last
      byte inside, the end exclusive, no approximate end.
- [x] **The unit of a line record is the unit that declares the routine**
      (`CodeMapTests.Td32_LineRecordUnit_IsTheUnitThatDeclaresTheRoutine`): the
      unit read back from SOURCE_MODULE against `FindFuncRvaInUnit`, which is
      built from the symbol streams.
- [x] **External `.tds`** (`CodeMapTests.Td32_ExternalTds_SuppliesBothTables`,
      `TdsSample.exe`, x64 only): both tables, every record as the lookups say.
- [x] **Every `{BP:...}` marker line of `TestTargetCore.pas` is a line record
      in the routine the providers name**
      (`CodeMapTests.Markers_AreLineRecordsInTheRoutineTheProvidersName`): a
      record at the address `SourceLineToRva` binds the line to; routine start
      and name from `RvaToFunctionStart` / `RvaToFunctionName`; a marker in an
      anonymous-method body, which has no procedure record, must be flagged
      outside every routine; a marker with no code in a binary must have no
      record there.
- [x] **Records outside every routine, record by record**
      (`CodeMapTests.RecordsOutsideEveryRoutine_MatchTheProvidersRecordByRecord`):
      the count `DevTools\LineSiteSurvey` reports (28 on the x64 executable, 32
      on the x86 one), computed from the reader's lookups rather than
      hardcoded, and the same verdict and routine start for every record.
- [x] **Module-relative RVAs do not depend on the load address**
      (`CodeMapTests.ModuleRelativeRvas_AreTheSameFromTheFileAndThroughAShiftedProvider`,
      the package on both bitnesses): the map from the file against the map
      through a reader loaded with an `OutputRvaShift` above the executable and
      with one below it (the shift modulo 2^64), field by field.
- [x] **Code length** (`CodeMapTests.CodeLength_ReachesTheNextRecordOrTheRoutineEnd`).
- [x] **Lookups** (`CodeMapTests.Lookups_RoundTripOverEveryRecord`): `FindLine`,
      `FindLineCovering`, `FindRoutine`, `LinesAt`, `LinesOfFile`, `FindFiles`
      over every record and routine.
- [x] **Source paths go through the injected resolver**
      (`CodeMapTests.Resolver_IsAskedOncePerFile`, x64 executable).
- [x] **Overlapping ranges, unsorted input, dropped rows, units filled from the
      other table** (`CodeMapTests.Synthetic_OverlapsUnsortedInputAndDroppedRows`,
      hand-built tables).
- [x] **Provider choice and the not-measurable module**
      (`CodeMapTests.PickProviders_PrefersOneProviderForBothTables`,
      `CodeMapTests.PickProviders_WithoutBothTables_ReportsNotMeasurable`,
      `CodeMapTests.Build_WithoutAProvider_Raises`).
- [x] **MAP tables** (`CodeMapTests.Map_Tables_MarkersRoutineEndsAndUnits`): the
      marker test with the MAP's own lookups as the oracle, at least one
      address per marker line in common with TD32, every routine end
      approximate and non-overlapping, every record with a unit.
- [x] **JDBG tables** (`CodeMapTests.Jdbg_Markers_AreLineRecordsInTheRoutineJclNames`,
      x64 executable only -- the only `.jdbg` fixture; self-skips without JCL):
      the marker test with JCL's lookups as the oracle, and every record
      against them, except the records of the image's last source file, which
      the JCL lookup cannot name.
- [x] **The two new provider interfaces have GUIDs of their own**
      (`ValueReaderTests.ProviderInterfaceGuids_AreUnique`, extended).
- [x] **A second routine provider, on hand-built tables**
      (`CodeMapTests.SecondRoutineProvider_Synthetic_AddsOnlyWhatTheFirstLeavesOut`):
      a range wholly in a gap is taken; one reaching into the next routine is
      cut there; one that starts inside a routine, one whose first byte carries
      a record of ANOTHER unit and one with no record on its first byte are
      refused; one holding no record is never looked at; and for every record
      the first provider covers the routine (start, end, name, flags, record
      count) and the code length are what they were without it.
- [x] **The MAP as second routine provider, on the fixtures**
      (`CodeMapTests.SecondRoutineProvider_OnTheFixtures_NamesAnonymousMethodBodies`,
      `BreakpointSample` and `AnalysisSample`, both bitnesses, the MAP read
      from a private copy): the body of the anonymous method is outside every
      TD32 range and gets a routine named `...$ActRec...`, flagged; every
      routine taken lies in a gap and holds a record; nothing changes for a
      record TD32 covers. On `TestTarget`, both bitnesses: no class data
      (`Unit..TClass`) is taken for a routine and the `end.` records of three
      units stay outside every routine.
- [x] **Picking the second provider**
      (`CodeMapTests.PickSecondRoutineProvider_IsTheNextOneThatHasRanges`).
- [x] The code map of a module of a LIVE session: built by
      `TLiveCodeAnalysis` for the breakpoint path, on the main executable and
      on a package loaded at run time. Covered through its users, section AD.
- [ ] MAP and JDBG on a large real binary. Only TD32 was run on one
      (`DevTools\CodeMapDump`).
- [ ] A MAP enumerated while its index is still building (`Complete = False`).

## AB. Scope and PACKAGEINFO (PROFILER_COVERAGE_PLAN.md increment 3)

`DebuggerTests\ProfileScopeTests.pas`, fixture `TProfileScopeTests`, and
`DebuggerTests\PackageInfoReaderTests.pas`, fixture `TPackageInfoReaderTests`.
No debug session. The grammar is pinned on a hand-built code map, where the
expectations are the specification written out; the tests on the fixture
binaries (`TestTarget.exe`, `TestSubject.bpl`, both bitnesses, failures
collected across the four) compute theirs from the code map, the file system
and PACKAGEINFO. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Scope" and
"DLL / BPL candidate detection".

The grammar:

- [x] **Each kind, the bare pattern, the kind ending at the first colon**
      (`ProfileScopeTests.Grammar_EachKindAndTheBarePattern_Parse`): kinds
      without regard to case, blanks dropped, a drive letter left in the
      pattern, a routine pattern qualified by a dot outside brackets only.
- [x] **Malformed entries are rejected by name**
      (`ProfileScopeTests.Grammar_MalformedEntries_AreRejectedByName`): unknown
      kind, empty pattern, empty entry, a path with no kind; a scope names the
      list and every offending entry in one error; a relative source root; a
      reference file that is neither an absolute path nor a bare name.
- [x] **`*` and `?`, without regard to case**
      (`ProfileScopeTests.Wildcards_StarAndQuestionMark_IgnoreCase`), including
      a star that must give characters back and that nothing else is special.
- [x] **The routine name split, as each provider spells it**
      (`ProfileScopeTests.SplitRoutineName_AsEachProviderSpellsIt`, hand-written
      names of TD32 on both bitnesses, MAP and JDBG;
      `ProfileScopeTests.SplitRoutineName_ReassemblesEveryFixtureRoutine`, every
      TD32 routine name of the four binaries: the two parts rebuild the name).
- [x] **Each kind selects its records**
      (`ProfileScopeTests.Patterns_EachKindSelectsItsRecords`): `module:` with
      and without the extension; `unit:` by the whole name; `file:` by name, by
      resolved path, by recorded path when unresolved, with either separator;
      `class:` including nested and generic classes and a routine with no class
      part; `routine:` by routine part and by whole name; entries of one list
      as alternatives.
- [x] **Exclusion wins** (`ProfileScopeTests.Exclusion_WinsOverInclusion`):
      every kind on the exclude side, the same entry on both sides, an
      excluded module.
- [x] **On real names: a method, every `Create`, a nested routine, a generic
      instantiation** (`ProfileScopeTests.ClassAndRoutinePatterns_FollowTheProvidersNames`):
      the expected records computed from the routine names in the code map. It
      also pins that TD32 spells a generic instantiation `TList__1<Integer>` in
      the 64-bit images and keeps the mangled `%TList__1` in the 32-bit ones.
- [x] **`unit:` follows the instantiating unit, `file:` the file the generic
      was written in** (`ProfileScopeTests.UnitPattern_TakesGenericCodeTheFilePatternLeavesOut`).

The defaults:

- [x] **Default scope on the mono fixture: own sources in, others out**
      (`ProfileScopeTests.DefaultScope_Executable_OwnSourcesInOthersOut`, both
      bitnesses). Source root `DebuggerTests\TestTarget\`, injected resolver.
      Expected: a record is in scope when it lies in a routine and its file
      EXISTS in that directory (the file system decides, not a path
      comparison); at least ten own files and one foreign file must have code.
      Also: the main-module flag plays no part, the parent directory as root
      gives the same answer, a root that is only a text prefix (`TestTar`) or
      a sibling (`TestHost`) selects nothing, and an excluded unit is removed
      from the default.
- [x] **Default scope on the package fixture**
      (`ProfileScopeTests.DefaultScope_Package_OwnSourcesInOthersOut`, both
      bitnesses): the same checks on `TestSubject.bpl`.
- [x] **"Under the root" is a path prefix, not a text prefix**
      (`ProfileScopeTests.IsPathUnder_IsAPathPrefixNotATextPrefix`,
      `ProfileScopeTests.SourceRoot_SelectsFilesResolvedUnderIt`): `C:\src2`
      against `C:\src`, case, either separator, a trailing one, `.` and `..`,
      a drive root, a share, a path that is not absolute; an unresolved file
      is under nothing even when its recorded path is.
- [x] **No source root: every record of the main module, nothing of the
      others** (`ProfileScopeTests.NoSourceRoot_SelectsTheMainModuleOnly`,
      `ProfileScopeTests.NoSourceRoot_OnTheFixtures_EveryRecordOfTheMainModule`);
      exclusion still applies.
- [x] **The reference set replaces the default**
      (`ProfileScopeTests.ReferenceSet_ReplacesTheDefault`: by path, by name,
      by recorded path, an empty set selecting nothing, the root and the
      main-module flag ignored, exclusion applied, an include list replacing
      it; `ProfileScopeTests.ReferenceSet_OnTheFixtures_ThePackageSourcesInTheExecutable`:
      the package's source files as the reference for the executable built
      from the same sources, by resolved path and by name, on both bitnesses
      -- the executable's own program file stays out).
- [x] **Records outside every routine are never in scope**
      (`ProfileScopeTests.RecordsOutsideEveryRoutine_AreNeverInScope`, the four
      binaries, six ways of selecting a whole module): the flags equal "in a
      routine" record by record, and `SelectedOutsideRoutineCount` equals the
      map's `OutsideRoutineCount`.
- [x] **A routine without line records is never in scope, and the counts are
      the flags counted** (`ProfileScopeTests.RoutineWithoutLineRecords_IsNeverInScope`).

The module-level question:

- [x] **Rules out only what it can**
      (`ProfileScopeTests.ModuleQuestion_RulesOutOnlyWhatItCan`): the main
      module default; a known unit list with and without a matching unit; an
      unknown list; `module:` entries; `file:` / `class:` / `routine:` entries
      and file-based defaults never ruling a module out; exclusion by module
      and by every unit.
- [x] **On the package, with its own PACKAGEINFO as the unit list**
      (`ProfileScopeTests.ModuleQuestion_OnThePackage_AgreesWithPackageInfoAndTheCodeMap`,
      both bitnesses): every unit the code map has records of is listed by
      PACKAGEINFO and is not ruled out; over twelve scopes of every shape, a
      "no" never coincides with records in scope.

PACKAGEINFO (`PackageInfoReader.pas`):

- [x] **Units and requires of `TestSubject.bpl` equal what the RTL reads**
      (`PackageInfoReaderTests.TestSubject_UnitsAndRequires_AreWhatTheRtlReads`,
      both bitnesses): `System.SysUtils.GetPackageInfo` over the same file
      mapped as data is the oracle, for flags, units and requires, in order.
- [x] **The lookup keys equal what the DAP front end built before the move**
      (`PackageInfoReaderTests.TestSubject_LookupKeys_AreWhatTheFormerDapParserBuilt`,
      both bitnesses): the former in-line parser, kept verbatim in the test
      unit, against the dictionary `TDllModule` now builds from the reader;
      also the requires list in the front end's spelling.
- [x] **An executable carries the resource too**
      (`PackageInfoReaderTests.Executable_CarriesTheResourceToo`, `TestTarget.exe`
      on both bitnesses, same oracle).
- [x] **A resource cut short anywhere is incomplete, keeps what it read and is
      never read past its size**
      (`PackageInfoReaderTests.Parse_ResourceCutShortAnywhere_IsIncompleteAndKeepsWhatItRead`,
      a hand-built resource cut at every length, with a name outside ASCII);
      negative counts and empty names
      (`PackageInfoReaderTests.Parse_NegativeCount_IsIncomplete`).
- [x] **A missing file and a file that is not an image**
      (`PackageInfoReaderTests.Read_MissingFileOrNotAnImage_ReturnsFalse`).
- [x] **The lookup key rule** (`PackageInfoReaderTests.LookupKeys_FullNameAndLastSegment`).
- [ ] `TDllModule.ContainsSourceFile` itself after the move has no unit test of
      its own: it lives in `DapServer.pas`, which `RunTests.exe` does not link.
      It is exercised end to end by every `TDebuggerTestsBpl` case (a
      breakpoint in a package unit binds only if the membership test says
      yes), and the key equality above covers the part that moved.
- [ ] The scope applied to a module of a LIVE session. Nothing creates one yet.
- [ ] `class:` / `routine:` patterns against MAP and JDBG names on a fixture.
      Their spellings are covered by hand-written names only: a second test
      loading the fixture MAP would race on its index sidecar (see the note on
      `Map_Tables_MarkersRoutineEndsAndUnits`).
- [ ] A package or executable whose PACKAGEINFO holds a name outside ASCII, as
      a real file. The reader decodes both lists as UTF-8, as the RTL does; the
      former in-line parser decoded the requires list as ANSI.

## AC. Routine analysis and the decoder's facts (PROFILER_COVERAGE_PLAN.md increment 4)

`DebuggerTests\ZydisDetailTests.pas` (fixture `TZydisDetailTests`) and
`DebuggerTests\RoutineAnalysisTests.pas` (fixtures `TRoutineAnalysisTests`,
static, and `TRoutineAnalysisDynamicTests`). Debuggee
`DebuggerTests\TestTarget\AnalysisSample.dpr`, built for both bitnesses by
`build_target.bat`. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Routine
analysis".

The decoder's facts (`ZydisApi.ZydisDecodeDetail`):

- [x] **Every field, on known encodings, x64**
      (`ZydisDetailTests.Long64_KnownEncodings_EveryFieldIsWhereTheEncodingPutsIt`):
      26 encodings; kind, length, opcode and map, ModRM and SIB fields with the
      ModRM offset, displacement value / size / offset, both immediates,
      RIP-relative target, branch target. The offsets inside Zydis's struct are
      measured, and a wrong one returns a plausible neighbour, not an error.
- [x] **The same on 32-bit code**
      (`ZydisDetailTests.Legacy32_KnownEncodings_EveryFieldIsWhereTheEncodingPutsIt`):
      21 encodings, including what differs from 64-bit mode — `FF 25` is an
      absolute slot, a branch wraps at 4 GB, a `66`-prefixed branch is truncated
      to 16 bits, far transfers and `into` exist.
- [x] **The decode-only path and the path with text agree, and the text is
      `ZydisDecodeOne`'s**
      (`ZydisDetailTests.BothEntryPoints_AgreeOnEveryField_AndTheTextIsDecodeOnes`).
- [x] **Bytes that are no instruction are refused, and the record is zeroed**
      (`ZydisDetailTests.BytesThatAreNotAnInstruction_AreRefused`).
- [x] **No DLL, no facts**
      (`ZydisDetailTests.Unavailable_WhenDllMissing_DetailIsRefused`).

The analysis, static (binaries read as files; expectations derived by decoding
the same bytes a second time, never from a hand-written address):

- [x] **Every `{BP:...}` marker line is a confirmed record**
      (`RoutineAnalysisTests.Markers_AreConfirmedRecords_InEveryFixture`): the
      sample, `TestTarget.exe` and `TestSubject.bpl`, both bitnesses. The one
      stated exception: a marker in an anonymous method on x86 must be
      UNCONFIRMED with reason "outside every routine", never "not code".
- [x] **Everything the analysis claims is what the bytes say**
      (`RoutineAnalysisTests.EveryRoutine_IsWhatTheBytesSay_Sample`,
      `..._TestTargetAndPackage`): for every analysed range of six binaries —
      no two instructions overlap; each is as long as a second decode says and
      of the kind its TEXT says; every call is in `CallSites` with the return
      address behind it; every `ret` and leaving jump is in `Exits` and no
      staying jump is; every in-routine branch target is flagged and is a
      boundary; on x64 the window of each return address is the one read off
      the instructions' text and the window flags are exactly those
      instructions; every confirmed record's first block is whole proven
      instructions with nothing a branch can reach after the first and only the
      last one transferring control; table entries and clause tables are what
      the image holds.
- [x] **dcc32's `case` table directly after the jump**
      (`RoutineAnalysisTests.Sample_X86_DenseCase_TableDirectlyAfterTheJump`):
      entry N of the table is the line of arm N.
- [x] **dcc32's byte-index form**
      (`RoutineAnalysisTests.Sample_X86_IndexedCase_ByteIndexTableBeforeTheAddressTable`):
      value → index byte → entry → the arm's line, looked up in the file's bytes.
- [x] **dcc64 emits no table for the same sources**
      (`RoutineAnalysisTests.Sample_X64_CaseStatements_CompileToNoTableAtAll`).
- [x] **A hand-written table, and the three verdicts in one routine**
      (`RoutineAnalysisTests.Sample_AsmTable_HandWrittenTableIsFoundAndItsLineIsNotCode`,
      both bitnesses): entry N leads to `mov eax, 100 + N`; the `DD` / `DQ`
      line is NOT CODE, the alignment and the `end` around it are UNCONFIRMED.
- [x] **x64 handler entries from the scope and clause tables**
      (`RoutineAnalysisTests.Sample_X64_ExceptionBlocks_AreNamedByTheScopeAndClauseTables`):
      the finally funclet, both copies of a finally body, the clause table and
      its first block on the `on` line, the bare except block.
- [x] **x86 handler entries through their stubs**
      (`RoutineAnalysisTests.Sample_X86_ExceptionBlocks_AreFoundThroughTheirStubs`):
      the stub of each RTL handler, `stub + 5` as code or as a clause table, the
      finally exit directly in front of the stub, the continuation right behind
      the jump at `stub + 5`.
- [x] **A `safecall` routine**
      (`RoutineAnalysisTests.Sample_Safecall_HandlerIsAFuncletOnX64AndAStubOnX86`):
      x64 handler funclet whose `ret` is not an exit; x86 stub to
      `@HandleAutoException`.
- [x] **The epilogue behind a last call is in the unwinder window on x64 only**
      (`RoutineAnalysisTests.Sample_RoutineEndingInACall_ItsEpilogueIsInTheWindowOnX64Only`).
- [x] **A one-line loop: the first block stops before the loop head**
      (`RoutineAnalysisTests.Sample_OneLineLoop_FirstBlockStopsBeforeTheLoopBody`).
- [x] **A frameless leaf, nested routines**
      (`RoutineAnalysisTests.Sample_FramelessLeaf_IsOneBlockEndingInItsRet`,
      `RoutineAnalysisTests.Sample_NestedRoutines_AreRoutinesOfTheirOwn`).
- [x] **An anonymous method: confirmed from `.pdata` on x64; on x86 unconfirmed
      with TD32 alone and confirmed with routine ranges from the MAP**
      (`RoutineAnalysisTests.Sample_AnonymousMethod_X64FromPdata_X86OnlyWithAMap`).
- [x] **A record outside every routine is "not code" only when its own bytes
      show it** (`RoutineAnalysisTests.StrayRecords_AreNotCodeOnlyWhenTheBytesSaySo`):
      the `end.` records of the 32-bit executable sit on a zero byte.
- [x] **No decoder: nothing confirmed and nothing refused**
      (`RoutineAnalysisTests.Unavailable_WhenDllMissing_NothingIsConfirmedAndNothingIsRefused`).

Negative controls, the same binaries with one rule switched off
(`TRoutineAnalysisInput.DisabledRules`):

- [x] **Without the x86 finally exit every routine that has one goes
      incomplete, and no other**
      (`RoutineAnalysisTests.Without_TheX86FinallyExit_RoutinesGoIncomplete`;
      87 of 425 routines of `TestTarget.exe`).
- [x] **Without jump tables the `case` arms are unconfirmed**
      (`RoutineAnalysisTests.Without_JumpTables_TheCaseArmsAreNotConfirmed`).
- [x] **Without the x86 stubs / the x64 exception tables the handler blocks are
      unconfirmed**
      (`RoutineAnalysisTests.Without_X86HandlerStubs_TheHandlerBlocksAreNotConfirmed`,
      `RoutineAnalysisTests.Without_X64ExceptionTables_TheHandlerBlocksAreNotConfirmed`).
- [x] **Without the no-return rule the main block runs into data**
      (`RoutineAnalysisTests.Without_NoReturnCalls_TheMainBlockRunsIntoData`).

Seven mutations of `RoutineAnalysis.pas` were run against these tests when they
were written (2026-11-27) — conditional-branch targets not followed, the last
instruction of a window dropped, a wrong instruction length, table entries not
flagged as targets, a block not stopped at a branch target, x86 continuations
not found, x64 bare except blocks not seeded. Each one failed at least three
tests.

The analysis, dynamic — the strong one, independent of the analysis' decoding:

- [x] **Every address the processor stopped at is a boundary the analysis
      found** (`RoutineAnalysisTests.X64_EveryAddressTheProcessorStoppedAt_IsABoundaryTheAnalysisFound`,
      `Win32_...`): `AnalysisSample` is run under the engine and stepped with
      `TDebugSession.StepInstruction` — into everything that stays in the
      analysed code, over calls that leave it — with breakpoints on the marker
      lines and on the handler entries to resume after an excursion into the
      RTL or the exception dispatch. Required of each stop inside an analysed
      range: a boundary; the same length as the process's own bytes decode to;
      a confirmed record when it is a line record; and, when control arrived by
      a step and not by falling through, an address flagged as a target (or a
      return address after a `ret`). Measured 2026-11-27: x64 631 stops at 425
      distinct addresses in 18 of 18 ranges, 41 transfers; x86 660 stops at 422
      distinct addresses in 17 of 17 ranges, 34 transfers. The run must reach
      the last statement, execute every range, and stop on handler entries.
- [x] **The analysis of the live process is the analysis of the file**
      (same tests, `CompareLiveWithFile`): through
      `IDebugTarget.ReadCodeMemoryAt`, on an image loaded at another base and
      with breakpoints planted in it — flags byte for byte, verdicts, blocks.

Not proved: the x64 window definition against the operating system's unwinder
(it follows the plan's wording and `PatchFeasibilityProbe`'s measurements);
`rep`-prefixed and far instructions on a live path; a module that reaches
`System.@Halt0` or `_DelphiExceptionHandler` through an import thunk in a LIVE
process whose import lookup table is gone (the file case is covered by
`TestSubject.bpl`).

## AD. Where a source breakpoint is planted (PROFILER_COVERAGE_PLAN.md increment 4, second half)

`DebuggerTests\BreakpointPlacementTests.pas`, fixture
`TBreakpointPlacementTests`. Protocol-free: `TDebugSession` is driven directly.
Debuggee `DebuggerTests\TestTarget\BreakpointSample.dpr` (both bitnesses, built
by `build_target.bat`), plus `AnalysisSample` for a line record inside a jump
table, plus `TestTarget` and the `TestHost` / `TestSubject.bpl` pair wherever
the same thing has to hold in a package. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Breakpoints" and "Persistent breakpoint
re-arming".

`BreakpointSample` runs ONE other scenario instead of its default run when
given a switch (`-loop`, `-recurse`, `-two`, `-race`, `-spin`, `-fault`, `-lib`,
with `-wait-debugger` in front for an attach), and checks its own arithmetic:
exit code 3 when a sum is wrong. `-lib` loads `BreakpointSampleLib.dll`, a
second fixture (`BreakpointSampleLib.dpr`, fixed image base, no dynamic base)
whose preferred base the program reserves first.

Two things every run of `BreakpointSample` is checked for, beyond its stops:
the program must EXIT WITH CODE 0 (with the exception filters off a crash on a
planted byte is otherwise just "the process is gone"), and it must have
computed the same `GSink` as a run no breakpoint disturbed (an instruction
resumed one byte in can run without any other trace).

The analysis decides:

- [x] **A line record inside a jump table is refused, with that reason**
      (`LineInsideAJumpTable_IsRefusedWithThatReason_AndTheProgramRuns`, both
      bitnesses): the `DD` / `DQ` line of `AsmTable`. Unverified at the stop,
      no stop, exit code 0, the notice names the jump table. The bytes there
      are a non-zero address: 0.9.3 planted it.
- [x] **Inside an instruction: the decision function**
      (`DecisionFunction_RefusesInsideAnInstruction_AndPlantsOnABoundary`, both
      bitnesses, `TLiveCodeAnalysis` over the fixture as a file). No fixture
      has a line record in the middle of an instruction, so the function the
      engine asks is called directly: every byte of a statement's first block
      that is not the first byte of an instruction is refused with that reason,
      every boundary is plantable, an address in no module has no verdict.
      Also there: `ForgetModule` drops the module's map and verdicts, and the
      next question builds them again.
- [x] **In a package** (`Bpl_EndOfThePackageSource_IsRefusedThroughTheAnalysis`,
      x64): the `end.` of `TestSubject.dpk`, a module loaded at run time. The
      notice must carry the analysis's reason, not the fallback's.
- [x] **An unconfirmed record is planted**
      (`AnonymousMethodBody_BindsAndFires_WithAndWithoutAMap`): the body of an
      anonymous method binds and stops twice on x86 without a MAP (verdict
      unconfirmed), on x86 with a MAP (confirmed: the MAP is the second
      routine provider) and on x64 (confirmed through `.pdata`).
- [x] The zero-byte fallback without the decoder: section E.

One byte, several records:

- [x] **Removing one of two records leaves the other firing**
      (`SharedAddress_AddressBreakpointRemoved_TheSourceBreakpointStillFires`,
      `SharedAddress_SourceBreakpointRemoved_TheAddressBreakpointStillFires`,
      both bitnesses): six stops in six passes for the survivor.
- [x] **A re-post of the address set does not silence a source breakpoint**
      (`SharedAddress_AddressSetReposted_DoesNotSilenceTheSourceBreakpoint`):
      a second address breakpoint in the module re-posts the set; one stop per
      pass although two records sit on the address.
- [x] **Two source lines on one address** (`begin`, moved to the first
      statement, and that statement)
      (`SharedAddress_TwoSourceLines_StopOncePerPassOnEveryPass`): six stops,
      one address. 0.9.3 stopped twice.
- [x] **Two LOGPOINTS on one address** (`SharedAddress_TwoLogpoints_BothLogEveryPass`,
      both bitnesses): six log lines each in six passes. Without a stop only
      the hit path and its single step touch the byte; a stop would repair a
      hit path that suspends one record of the two (see the negative controls).
- [x] **A breakpoint added on the address the thread is stopped at**
      (`SharedAddress_AddedWhileStoppedOnTheAddress_BothKeepFiring`): five more
      stops and the same `GSink`.
- [x] **In the executable and in a package**
      (`SharedAddress_InAPackageAndInTheExecutable_TheSurvivorFires`,
      `TestTarget` and `TestHost` + `TestSubject.bpl`, both bitnesses, both
      removal orders): the pair is formed at a stop, after a step off the
      address; the survivor stops the next pass at the same address, in the
      same module.

Copies:

- [x] **x64: a `finally` block stops on both paths**
      (`Win64_FinallyBlock_StopsOnThePlainPathAndOnTheExceptionPath`): two
      stops at two different addresses of the line.
      `Win64_FinallyBlock_SetBeforeTheProcess_StopsOnBothPaths`: the same for
      a breakpoint registered before the startup break.
- [x] **x86: one address, two stops**
      (`Win32_FinallyBlock_StopsOnBothPathsAtOneAddress`): the block is not
      duplicated there.
- [x] **Nested blocks, a block inside a `finally`, a block left by `Exit`**
      (`FinallyBlocks_NestedAndLeftByExit_StopOncePerPass`, both bitnesses):
      two stops for two passes, each.
- [x] **A `for` line stops once per entry into the loop**
      (`ForLine_StopsOncePerEntryIntoTheLoop`, both bitnesses): two entries,
      two stops; and the same for a loop inside a `finally` block, one entry in
      each copy of the block.
- [x] **A `finally` block only an exception runs**
      (`FinallyBlockRunOnlyByAnException_Stops_InTheExecutableAndInAPackage`,
      `RunExcHandlerFlow` of `TestTargetFlow.pas`, executable and package, both
      bitnesses): one stop. On x64 0.9.3 reported it verified and never
      stopped.

- [x] **A hit condition counts passes through the LINE**
      (`HitCondition_OnALineWithACopy_CountsPassesThroughTheLine`, both
      bitnesses): `>= 2` on the `finally` block that is passed twice stops
      exactly once. On x64 the two passes are two records.
- [x] **A second provider that names the copy gives the line no second record**
      (`SecondProviderNamingTheCopy_DoesNotGiveTheLineASecondRecord`, x64): a
      line-table provider answering with the funclet's address is put in front
      of the engine; a logpoint on the line logs twice for two passes.

The byte under a running thread (`DAP_DEBUGGER_ARCHITECTURE.md`, "Persistent
breakpoint re-arming"). All both bitnesses; every program checks its own sums:

- [x] **Two logpoints on two threads both log every pass**
      (`Rearm_TwoLogpointsOnTwoThreads_BothLogEveryPass`, `-two`): 150 and 150.
- [x] **A breakpoint set on the line a thread is resumed from stops the next
      pass** (`Rearm_BreakpointOnTheLineAThreadResumesFrom_StopsTheNextPass`,
      `-loop`): the thread is STEPPED onto the line, the breakpoints replaced
      by one on that line; four more stops in the four remaining passes.
- [x] **A step-out whose target is the address the thread is at**
      (`Rearm_StepOutToTheAddressTheThreadIsAt_LandsInTheCaller`, `-recurse`):
      lands at the same address one frame up, with a breakpoint on it.
- [x] **A breakpoint re-created under a parked thread, then another thread
      stepped** (`Rearm_BreakpointRecreatedUnderAParkedThread_ThenAnotherThreadStepped`,
      `-spin`): the parked thread runs onto the new `$CC` with its re-arm still
      pending and must execute its instruction exactly once.
- [x] **A hit queued behind a stop survives a function call at that stop**
      (`Rearm_HitQueuedBehindAStop_SurvivesAFunctionCallAtThatStop`, `-race`):
      four threads through one line, `RaceProbe()` evaluated at every stop. A
      RACE by nature; see the negative controls for how reliably it shows.
- [x] **A clean detach clears the trap flag of every thread that owes a
      re-arm** (`Rearm_CleanDetach_ClearsTheTrapFlagOfEveryThreadThatOwesOne`,
      `-spin -wait-debugger`, attach with `killOnDetach` off): the detached
      program must end with exit code 0.
- [x] **The instruction under the breakpoint faults**
      (`Rearm_InstructionUnderTheBreakpointFaults_TheBreakpointStopsTheNextPass`,
      `-fault`, exception filters off): four stops in four passes.
- [x] **An exception stop on a planted address does not lose the breakpoint**
      (`Rearm_ExceptionStopOnAPlantedAddress_DoesNotLoseTheBreakpoint`,
      `-fault`, access violations reported): four breakpoint stops and four
      exception stops.

When the analysis has to wait:

- [x] **A provider that is still indexing is not waited for and nothing is
      kept** (`Analysis_ProviderStillIndexing_IsNotWaitedForAndNotKept`, the
      store over a file with a provider the test controls): no verdict, the
      tables never asked for, nothing kept, the module remembered as waiting,
      reported ready exactly once when the index is; and a provider that is
      not indexing but calls its tables incomplete gets no verdict, no map
      kept, and is not read again for the same module.
- [x] **Providers the prefetcher publishes are used**
      (`Analysis_ProvidersPublishedByThePrefetcher_AreUsedAtTheNextQuestion`,
      `TestHost` + `TestSubject.bpl`, both bitnesses): the package's MAP is
      read in the load hook and the analysis asked (one provider); once the
      prefetcher has published the TD32 the analysis rests on both.
- [x] **A module relocated after its load event is judged again at its entry
      point** (`ModuleRelocatedAfterItsLoadEvent_IsJudgedAgainAtItsEntryPoint`,
      `-lib`, both bitnesses, breakpoints set before the process): the
      `finally` block of the DLL stops twice (two addresses on x64), the line
      of its address table is refused as "inside a jump table", exit code 0,
      and the DLL is not at its preferred base. Stops told apart by address.

A unit's final `end.`:

- [x] **On bytes that decode it is refused as what it is**
      (`FinalEndOfAUnit_OnBytesThatDecode_IsRefused`, `TestTarget` x86): the
      byte of the `end.` record of `TestTargetUsesA.pas` is changed from `$00`
      to `$4F` -- in the reader for the decision function, in the live process
      for the session; refused, unverified, the notice says `final "end."`.
- [x] **Only the last line of the unit's own file outside every routine**
      (`FinalEndOfAUnit_Synthetic_OnlyTheLastLineOfTheUnitsOwnFileOutsideEveryRoutine`,
      hand-built tables): an earlier line outside every routine, the last
      "line" of ANOTHER unit's file, and a last line that also has a record
      inside a routine all stay unconfirmed; a zero byte is still reported as
      a zero byte.

Negative controls, run 2026-11-27 (each reverted in the engine, the runner
rebuilt, the tests of this section and of E run):

| reverted | fails |
|---|---|
| the engine ignores the analysis's verdict | the jump-table test (x64: exit code `$C0000005`; both: no refusal announced); the package test and the two `end.` tests ("not decided the expected way") |
| deleting a record restores the byte | the three removal / re-post tests (0 stops of 6) and the executable-and-package test, all eight combinations |
| the hit suspends one record only | the two logpoints on one address (1 and 1 log lines of 6). The tests that STOP no longer notice: resuming from a stop suspends the address again and re-arms it, which sets the flags right |
| resuming looks at one record, AND the trap of the owning thread on a re-planted address is continued in place | added-while-stopped, x64 (`GSink` 416 against 461); not detected on x86. Either one alone is no longer detected: each repairs what the other misses |
| no copies | both x64 `finally` tests, the nested / `Exit` test and the loop-in-finally (x64), the exception-only block in the executable and in the package (x64, 0 stops) |
| every record of the line is a copy | the `for` test (7 and 8 stops for 2 entries) |
| the second routine provider is ignored | the two second-provider tests; the anonymous method with a MAP is no longer confirmed |
| a MAP range needs no record on its first byte | the synthetic test (4 ranges taken for 2), the class-data check on `TestTarget` x86 (three `end.` records given `..TDup` / `..TSink` for a routine), and — when the MAP's index is ready in time — the `end.` test set at a stop |
| an unconfirmed record is refused | the anonymous method on x86 without a MAP never stops in its body |
| no zero-byte fallback | the decoder-unavailable test |
| the hit count is per record | the hit-condition test on x64 (0 stops). Not on x86, where the line has one address |
| a candidate is compared with the other candidates only | the second-provider-names-the-copy test (3 log lines for 2 passes) |
| one pending re-arm for the process (a new one drops the others) | two logpoints on two threads (1 and 150 of 150) |
| resuming from a planted address suspends without arming the re-arm | the loop test (0 stops of 4) and the step-out test (never lands, the program ends) |
| the owning thread's trap on a re-planted address is continued in place | the parked-thread test (exit code 3 on both bitnesses) |
| a hit at a suspended address is "not ours" inside a synthetic call | the race test: exit code 3 on both bitnesses after 100 stops, in 4 runs of 4 on a 16-core machine |
| a detach clears the trap flag of the stopped thread only | the detach test (the detached program does not end) |
| an exception on a thread that owes a re-arm leaves it pending | the fault test and the exception-stop test (1 stop of 4 each) |
| resuming from an exception stop suspends a planted address | the exception-stop test (1 breakpoint stop of 4); the fault test still passes |
| the tables of a provider that is indexing are asked for | the still-indexing test ("asked for" 2 times) |
| an incomplete code map is used | the still-indexing test (a verdict from incomplete tables) |
| nothing is forgotten when the prefetcher publishes | the prefetcher test (1 provider for 2), both bitnesses |
| the entry point of a moved fixed-base module is not watched | the relocation test: x86 exit code 3 and no refusal; x64 one stop for two passes, the program hung on the table, no refusal |
| no final-`end.` rule | both `end.` tests |
| the rule without "the unit's own file" | the synthetic test (the record under another unit's file is refused) |

Not proved here: the zero-byte floor in a routine known only from a MAP (no
fixture has such a record); a one-shot and a persistent record on one address
(a user breakpoint set on a step's target mid-step), which is reasoned from the
existing "user breakpoint was there first" path and not reproduced; that the
SESSION drops a module's analysis when the module unloads (the store's
`ForgetModule` is tested, the one-line call from `HandleDllUnloaded` is not
observed); the session's re-post at a stop once a deferred module became ready
(`RejudgeBreakpointsOfModulesThatBecameReady`: the store's half,
`TakeModulesThatBecameReady`, is tested, the 250 ms check in `Pump` is not
observed); a moved fixed-base module that was already loaded when the session
attached, and one without an entry point; a thread that exits, or a module
that unloads, while a re-arm is pending; the x64 `.pdata` condition of the
final-`end.` rule (one record on the large image, no fixture). The race test
shows nothing on a single core.

## AE. Fixtures fail in writing, never in a dialog

`DebuggerTests\FixtureQuietTests.pas`, fixture `TFixtureQuietTests`. The rule is
in `CLAUDE.md` ("A test never opens a dialog and never takes the focus"), the
mechanism in `TRAPS.md` ("Fixture design").

- [x] **Every fixture program uses the right quiet unit**
      (`EveryFixtureProgram_UsesTheRightQuietUnit`): every `program` under
      `DebuggerTests\TestTarget\`, `DebuggerTests\TestHost\` and
      `DevTools\Fixtures\` uses `FixtureQuiet` when it links `System.SysUtils`
      (followed through the fixture's own units), `FixtureQuietNoSysUtils` when
      it does not, and never `FixtureQuiet` there. Libraries are exempt (their
      host carries it); packages are `.dpk` and not scanned. Negative control:
      with the unit removed from `MapOnlyGlobals.dpr` and `ExcNestFixture.dpr`,
      and `FixtureQuiet` put into `TdsSample.dpr`, the test named all three.
- [x] **An unhandled exception, a run-time error and a fault with no handler end
      by themselves, in writing** -- GUI and console, with and without
      `System.SysUtils`, Win32 and Win64
      (`GuiFixture_FailsInWriting_NeverInADialog`,
      `ConsoleFixture_FailsInWriting_NeverInADialog`,
      `GuiFixtureWithoutSysUtils_FailsInWriting_NeverInADialog`,
      `ConsoleFixtureWithoutSysUtils_FailsInWriting_NeverInADialog`; fixtures
      `QuietFail*.dpr`, scenario `QuietFailCore.pas`). Each run is started
      without a debugger, with `CREATE_DEFAULT_ERROR_MODE` and on a private
      desktop, and must end within 5 s with the RTL's own exit code (1 / 217
      without `System.SysUtils` for `-raise`, 204 for `-runerror`, `$C0000005`
      for `-fault`) and the failure text: on stderr for an exception or a fault,
      the RTL's `Runtime error N at ...` on stdout for a run-time error. A process
      still alive at the timeout is killed and reported with the windows found
      on its desktop. Negative control: `QuietFailGui` without `FixtureQuiet`
      failed on both bitnesses with the "Application Error" and the "Runtime
      error 204" box read from the private desktop, and the fault without its
      text.

Not proved here: that a fixture started BY THE ENGINE stays quiet (the error
mode it inherits from the runner is exactly what the dynamic test removes);
`OutputDebugString` delivery of the failure text (no debugger in these runs);
that a launcher sets the error mode (`RunTests.dpr`, `RunTestsParallel.dpr`, the
DevTools probes: reviewed, not tested).

## AF. Line probes: the patch map and the one-shot form (PROFILER_COVERAGE_PLAN.md increment 5)

`DebuggerTests\CodePatchTests.pas`, fixture `TCodePatchTests`. Protocol-free:
`TDebugSession` is driven directly. Debuggee
`DebuggerTests\TestTarget\ProfilerSample.dpr` (both bitnesses, built by
`build_target.bat`), with the existing `TestPackage.bpl` and
`BreakpointSampleLib.dll` beside it. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`,
"Code patches". Every test runs on both bitnesses unless noted and collects
its failures instead of asserting per binary.

`ProfilerSample` keeps its OWN record: every `Ran(n)` stands alone on its line
and sets a flag, written to the file named by `-out` with a checksum (`sink`)
that a statement run twice, not at all or from its second byte changes. A run
is checked against an undebugged run of the same binary: same checksum, same
flags. With a switch it runs one other scenario (`-race [n]`, `-pkg`, `-lib`,
`-steprace`, `-spin <n>`, `-hot`, `-softbreak`, `-rewrite`, `-pkgeval`);
`-wait-debugger` and `-wait-detach` change when things run.

Each negative control below was run: the hook removed, the runner rebuilt, the
test failed with the message quoted, the hook restored.

The map, without a process (`TFakeMemory`):

- [x] **Runs, not bytes; the overlay** (`Map_ArmsInRunsNotByteByByte_AndTheOverlayShowsTheProgram`):
      3 002 probes in two runs, two writes, the megabyte between them never
      rewritten; any window reads as the program; a hit takes one byte back
      and the address stays remembered.
- [x] **Compare before restore** (`Map_RestoreComparesFirst_AByteTheProgramChangedIsLeftAlone`).
      Negative controls: without the compare in a hit, "a hit wrote over a byte
      the program had changed"; in the disarm, "the disarm wrote over ...".
- [x] **Unload drops without writing, keeps the hits, does not re-arm them**
      (`Map_UnloadDropsWithoutWriting_KeepsTheHits_AndDoesNotArmThemAgain`).
- [x] **The program's own `int 3` is refused** (`Map_TheProgramsOwnBreakpointInstruction_IsRefused`).
- [x] **A byte a breakpoint holds is shared, not written** (`Map_AByteABreakpointHolds_IsSharedNotWritten`).
- [x] **A run write that fails part-way** (`Map_AWriteThatFailsPartWay_TracksTheBytesItWrote`):
      the fake target takes the first $100 bytes and fails; the probe that
      arrived is tracked and comes back at the disarm, the two that did not are
      counted as write failures. Negative control (no re-read after the failure):
      "Expected [1] but got [0] probes the failed write did put in the target".

The probes agree with the program:

- [x] **Line for line** (`Probes_AgreeWithTheProgramsOwnRecord_LineForLine`,
      with and without the MAP): every confirmed record armed at the entry
      stop, a few writes for hundreds of probes, no stop reported, exit code 0,
      every mark the program ran recorded and none it did not; read after the
      process ended. The one accepted hole: on x86 without a MAP the body of the
      anonymous method (mark 29) is unconfirmed and carries none. Negative
      control (the hook in `HandleException` removed): both bitnesses died on
      the first probe ($80000003, $4000001F).
- [x] **The main executable asked for before the process exists**
      (`MainExecutable_AskedForBeforeTheProcess_IsArmedBeforeItsCodeRuns`):
      armed at the first module event; the program's first line is recorded.
      Negative control (no arming at module events): "the standing request was
      never armed".
- [x] **The program's own `int 3`** (`ProgramsOwnInt3_IsNeverArmed_AndIsAnnouncedOnlyWhileProbesAreArmed`):
      refused by what its byte is, handed to the program (which catches it),
      announced once with probes armed and never without. Negative controls:
      refusal removed, "the record at the program's own int 3 was armed" and
      "recorded as a probe hit"; notice removed, "0 notice(s)".

One address, two owners:

- [x] **Probe first, then a breakpoint; the breakpoint removed after the probe
      fired** (`ProbeThenBreakpoint_BothGetTheHit_AndRemovingTheBreakpointLeavesNoByte`).
      Negative control (`PlantInt3` saving the byte it reads): "the next line did
      not stop", "with the probe fired and the breakpoint removed the byte is $CC".
- [x] **Breakpoint first, then the probe** (`BreakpointThenProbe_TheProbeSharesTheByte_AndBothGetTheHit`):
      five stops in five passes. Negative control (arming ignores the
      breakpoint's byte): "no probe was armed on a byte a breakpoint holds".
- [x] **The breakpoint removed before the probe fires** (`BreakpointRemovedBeforeTheProbeFires_TheProbeKeepsTheByteAndFires`).
      Negative control: "removing the breakpoint took the probe's byte away".
- [x] **The probes taken away under a breakpoint** (`ProbeTakenAwayUnderABreakpoint_TheBreakpointKeepsStopping`).
      Negative control: "taking the probes away took the breakpoint's byte",
      "stopped 0 time(s) on 5 passes".
- [x] **Resumed from a line with both** (`ResumedFromALineWithBreakpointAndProbe_TheLineRunsOnceAndBothWork`):
      the transient removal leaves the probe's `$CC`. Negative control: "the
      line the thread was resumed from ran without its probe recording it".
- [x] **A thread parked on a probe whose byte went back before its trap was read**
      (`ParkedOnAProbeAnotherThreadGaveBack_TheThreadRunsTheInstructionOnce`,
      `-race 1`): the worker stops at a breakpoint, a probe is armed under it,
      the thread is held across the continue and let go once the debugger has
      stopped reading, the probes are taken away, then the trap is read.
      Deterministic. Negative control (taken for the program's own `int 3`):
      x64 exit code 1; x86 runs on and only "the parked thread's trap did not
      arrive after the byte went back" fails (the late-trap counter). An
      attempt built on two threads released together onto the line was
      dropped: in 16 attempts the second trap never queued behind the stop.

Stepping:

- [x] **Over, into and out across lines that have not fired**
      (`Steps_AcrossLinesThatHaveNotFired_LandWhereTheyLandWithoutProbes`, with
      the default isolation and with none, so that a second thread's probe hits
      arrive in the middle of the steps): the same seven landings as without
      probes, and the program's record agrees. Negative control (the trap flag
      cleared at a probe hit): "step "o" after "StepArea:316 StepArea:317" did
      not land" on both bitnesses -- which also shows that the trap flag
      survives a breakpoint trap.
- [x] **A step at an exception stop, a probe on the x86 handler stub**
      (`StepAtAnExceptionStop_WithAProbeOnTheHandlerStub_LandsInTheHandler`):
      same landing with and without probes; on x86 the stub's probe fires during
      the dispatch and its byte is back. Negative control (stub read raw): "the
      step at the exception stop was refused".
- [x] **Another thread's re-arm step does not drive the step**
      (`StepOver_WhileAnotherThreadRunsThroughALogpoint_LandsOnItsOwnThread`,
      isolation released after 200 ms and none): 20 log lines and a landing on
      the stepped thread, on the line after the call. Negative control (the
      guard in the re-arm branch removed): "the step landed on thread N, the
      stepped thread is M", on both bitnesses and both isolations, 3 runs of 3.

Races:

- [x] **Several threads through lines never executed**
      (`SeveralThreadsThroughLinesNeverExecuted_EveryThreadRunsEveryLineOnce`):
      four threads, 160 fresh lines, exit code 0, every line recorded, and at
      least one late trap (else "the test exercised nothing"). Negative control
      (late traps not recognised): x64 dies with $C0000005; x86 runs on, and
      only "no trap arrived after its byte had gone back" fails (`TRAPS.md`).
      10 of 10 sequential runs passed.
- [x] **A trap queued while the probes are taken away**
      (`TrapQueuedBeforeTheProbesAreTakenAway_IsRewoundNotHandedToTheProgram`).
      Negative control as above: x64 exit code 1, x86 only the counter. 10 of 10.

Modules:

- [x] **A package loaded, unloaded and loaded again** (`Package_LoadedUnloadedLoadedAgain_IsArmedAtEachLoadAndKeepsItsHits`):
      armed at each load before its initialization runs, hits kept across the
      unload, the second mapping armed minus what already ran, a routine run in
      the second mapping only recorded. Negative controls: unload purge removed,
      "the map still lists probes of a mapping that is gone", "the package was
      not armed afresh"; arming at load events removed, "the first mapping was
      not armed".
- [x] **A module relocated after its load event** (`ModuleRelocatedAfterItsLoadEvent_IsArmedAtItsEntryPoint`):
      armed at its entry point, the jump-table record without a probe, the
      library's lines recorded. Negative control (no arming at the entry point):
      "the relocated module was not armed".
- [x] **A package an evaluation unloads, reloaded by the program**
      (`Package_UnloadedByAnEvaluationThenReloaded_IsArmedAgain`, `-pkgeval`,
      and `-pkgeval -pkgmove`, which takes the first address so that the reload
      lands elsewhere): the unload is seen by the synthetic call's pump; the
      session must list the package once, at the second mapping's address, the
      request must be armed there, and the routine run in the second mapping
      recorded. The first version ran without `-pkgmove`, assumed the reload
      lands at the same address, and failed under the parallel suite as
      load-sensitive when it did not ("no module is mapped at $5DD40000"). Negative
      control (the pump's unload not delivered to the session): the `-pkgmove`
      runs fail with exactly that refusal, every run, both bitnesses, and both
      variants list the package twice. Before the fix: 16 of 16 stress runs
      failed (8 runner copies at once, mixed with `-pkg` runs); after it, 56 of 56
      (8 copies at once, 7 rounds) and 16 of 16 mixed passed. With the unload
      delivered, the request's own guard (`ModuleIsArmed`) no longer changes
      the outcome: its negative control passes.

The debugger's own calls:

- [x] **An evaluation that runs probed lines** (`Evaluation_ThatRunsProbedLines_LeavesThemUnrecordedAndArmed`).
      Negative controls: pump hook removed, "Twice raised access violation";
      hits recorded, "the evaluation recorded 4 hit(s)"; not re-armed, "the
      probe at $... was not put back after the call".

Attach and detach:

- [x] **Refused without acceptance, then a clean detach**
      (`AttachArmDetach_RefusedWithoutAcceptance_ThenTheProgramRunsOnThroughArmedLines`):
      the second half of the program runs through lines that were armed, after
      the detach, and ends with code 0 and the reference checksum. Negative
      controls: refusal removed, "arming was accepted on a process that would
      survive a dead debugger"; no restore at the detach, "the detached program
      ended with code 1".
- [x] **Traps queued at the detach** (`Detach_WithTrapsQueued_PutsEveryThreadBackOnItsInstruction`):
      four threads racing through probed lines when the debugger stops reading
      and detaches. Negative controls: no drain, exit code 1, 3 runs of 3;
      draining only what is already queued, exit code 1 on at least one
      bitness, 5 runs of 5. 10 of 10 sequential runs passed.
- [x] **A detach at a pause stop** (`Detach_AtAPauseStop_ReleasesTheHeldEvent_AndTheQueuedTrapsAreRewound`,
      `-hot`: four threads round a line carrying a logpoint, three attempts per
      bitness; the logpoint's lines prove the threads were running before the
      pause). Negative controls: the held event released under the reported
      thread's id, the detached program died in 4 to 6 attempts of 6, 3 runs of
      3; re-arm single steps not awaited, 7 attempts of 24 died; only the bytes
      the detach itself took away awaited, 1 attempt of 24 died. With every
      part, 36 of 36 attempts passed. Later found failing now and then: a
      thread whose re-arm single step was still inside the kernel at the pause
      had had its re-arm completed at a continue ("left unseen"), was not
      awaited, and died on `$80000004` after the detach -- 2 of 300 attempts
      alone, 5 of 360 beside seven suite workers; with the re-arm kept until
      the step arrives (`BreakpointByteTests`, section AS (10)), 0 of 3 600
      beside the same workers. The fixture's standard error now goes into the
      failure message.
- [x] **Ending a launched session at a pause stop** (`Terminate_AtAPauseStop_EndsTheProcessWithoutWaiting`):
      under 2 s. Negative control (released under the reported thread): 3 000
      and 3 047 ms, the whole drain.
- [x] **A breakpoint exception the program raises itself, queued at a detach**
      (`Detach_WithASoftwareBreakpointExceptionQueued_HandsItToTheProgram`,
      `-softbreak`): every `RaiseException(EXCEPTION_BREAKPOINT)` the program
      raised reaches its handler. Negative control (the drain rewinds any
      breakpoint exception on a byte that is not `$CC`): exit code 3 on both
      bitnesses, 3 runs of 3.

Readers and writers of code:

- [x] **Readers see the program** (`CodeReaders_SeeTheProgramUnderAnArmedProbe`):
      probes on the entries of the routines on the stack and on the `call` the
      stopped frame returns to; the code reader, the memory reader, the call
      stack, the raw stack scan and a parameter's value are what they were
      without them. Negative controls: overlay removed from the code reader and
      the memory reader, both report `$CC`; x86 prologue read raw, "X evaluates
      to <X: not found>"; x86 call-site proof read raw, the raw stack scan
      loses the `StepArea` frame.
- [x] **A memory write over a probe** (`MemoryWrittenOverAProbe_IsTheProgramsAndABreakpointPlantedThereFires`).
      Negative control: "the breakpoint on the written byte is not planted",
      "stopped 0 time(s) on 5 passes".
- [x] **The program writes over a probed byte itself**
      (`ProgramRewritesAProbedByte_ReadersShowItsByte_AndABreakpointPlantedThereFires`,
      `-rewrite`: two one-byte `CLC` lines become `STC`). An ADDRESS breakpoint
      on the first, planted before anything reads that code, must be planted
      and stop (a source breakpoint would not do: the routine analysis that
      judges it reads the code first, and that read gives the stale probe up by
      itself); the code reader and the memory reader must show the program's
      `$F9` on the second, and the map must no longer list it. Negative
      controls: `PlantInt3` without the byte check, "the breakpoint on the
      rewritten byte is not planted (the byte is $F9)"; the overlay without it,
      "the code reader shows $F8".

The requests:

- [x] **Armed while the MAP indexes** (`Request_ArmedWhileTheMapIndexes_ArmsTheAnonymousBodiesOnceItIsReady`,
      x86 only, no process: `TLiveCodeAnalysis` over the file, a second routine
      provider whose "indexing" the test switches, a recording engine). Partial
      first, nothing re-armed while the index builds, the anonymous body armed
      once it is ready. Negative controls: no retry of a partial request, "the
      anonymous body was not armed once the MAP was ready"; no check of the
      index before the retry, "the retry armed again while the MAP was still
      indexing".

Not proved here: the x64 prologue matcher and the x86 recovery pass under a
probe (the fixture's x64 locals do not reach the matcher, its stacks need no
recovery); the import-thunk test of a step over, the `on`-clause block test and
the adjustor thunk of `TDelphiRtti` (moved onto the overlay, no fixture reaches
them with a probe); `StackWalk64`'s read routine (a `$CC` does not change
dbghelp's answer, so no negative control can fail -- measured for cost only);
a late trap inside a synthetic call; a module present at attach that loads its
probes at the synthesized load events; a request refused as a whole at a module
event; the races on a single core; the 32-bit fold of a sign-extended address
in the stack walk's read routine (no large-address-aware fixture);
`HoldEveryThread`'s `GetThreadContext` after each `SuspendThread` (the window it
closes is far below anything a test can arrange).

## AG. The results store and the session registry (PROFILER_COVERAGE_PLAN.md increment 6)

`DebuggerTests\ProfileStoreTests.pas`, fixture `TProfileStoreTests`. No MCP, no
DAP. Databases on disk live in a scratch directory under `%TEMP%` that each test
deletes; the user's sessions root is never touched. Binaries read as files:
`TestTarget.exe`, `TestSubject.bpl`, `TestPackage.bpl` (both bitnesses where
noted); the one live test drives `TDebugSession` on `ProfilerSample.exe`.
Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Results store". Tests that cover
both bitnesses collect their failures.

The binding and the schema:

- [x] **winsqlite3.dll round-trips text, integers, blobs and NULL; a missing
      library is reported** (`Sqlite_BindsTextIntegersBlobsAndNull_AndAMissingLibraryIsReported`):
      non-ASCII text, `Low(Int64)` to `High(Int64)`, a blob with zero bytes,
      named parameters, a statement re-bound after a step, an SQL error that
      names the problem; `SqliteProbeLibrary` on a missing DLL and on one
      without the functions says which, and leaves the process binding alone.
      The runner is 64-bit: the x86 `stdcall` convention is measured, not tested
      (see "Results store").
- [x] **In memory: every shared and native table, the session row**
      (`InMemory_HasTheSharedAndNativeSchema_AndTheSessionRow`).
- [x] **On disk: written, closed, reopened read-only, the same; rollback journal**
      (`OnDisk_WrittenClosedReopened_ReadsTheSame_AndUsesTheRollbackJournal`):
      totals, the run (exit code, stops, calls, server pid), the segment; the
      file header says rollback journal and no `-wal` is left; a write to a
      read-only store is refused.
- [x] **The shared tables equal the reference profiler's DDL, column by column**
      (`SharedTables_MatchTheReferenceProfilersDdl_ColumnByColumn`): reads
      `ResultSchema.cs` from the reference repository when it is checked out
      beside this one (or at `NAP_PROFILER_ROOT`), else a snapshot of version 4
      in the test; names, declared types, NOT NULL, defaults, primary keys and
      indexes of every shared table; the version number; the reference's
      tables not created here are named (`type`, `alloc_by_type`,
      `alloc_by_site`, `heap_snapshot`, `heap_by_type`), so a table the
      reference adds fails the test.
- [x] **The reference viewer reads a store database with its own code**
      (`ReferenceViewer_ReadsAStoreDatabase_WithItsOwnCode`):
      `DebuggerTests\ViewerCheck\ViewerCheck.exe` is the viewer's
      `gui\src\uSessionStore.pas` compiled in place (`build_viewer_check.bat`,
      called by `build_and_run.bat`); it opens the database, reads the schema
      version, the session row, the segments, a method and its source, and
      lists the sessions root. Pinned as well: it reports mode "Unknown" and no
      report for a coverage session (the change it needs is in its own
      repository). Passes with a message when the reference repository is not
      there; fails when it is and the checker was not built.
- [x] **A newer schema is refused; so is a database of the reference profiler**
      (`NewerSchema_IsRefused_AndADatabaseOfTheReferenceProfilerToo`): shared
      and native version each raised by one, read-only and read-write; the
      refusal names both versions.

Source identity:

- [x] **Two different files of one name are kept apart**
      (`SameNameDifferentFiles_AreKeptApart_ByPathByLinesAndByName`): two
      modules with a `Unit1.pas` of unit `Unit1` whose `TForm1.FormCreate` has
      other lines -- resolved to two paths, to ONE path, and not resolved: two
      files each time, hits never cross, one conflict noticed where the path
      cannot tell them apart; a third module with the first one's file merges
      into it; a fourth, known by name only and sharing no routine, is kept
      apart. Negative control (the line check answers "same file" always): 6
      problems, "resolved to ONE path: 1 source files named Unit1.pas, expected 2".
- [x] **A rebuilt module is another module and meets the old build at source
      lines** (`RebuiltModule_IsAnotherModule_AndMeetsTheOldBuildAtSourceLines`):
      two builds of one source (two time stamps), one file, hits summed per
      line; a third build from an edited source is kept apart and noticed.
- [x] **The same units compiled for both bitnesses are one file each**
      (`SameUnitsCompiledForBothBitnesses_AreOneFileEach_TheRoutinesThatDifferReported`):
      `TestSubject.bpl` x64 and x86 in one session; no conflict, one row per
      file name, every `routine-lines-differ` notice names its routines.
      Negative control (any disagreement splits the file): "a unit of the two
      bitnesses was split in two | testtargetconflict1.pas is 2 files of the
      session | testtargetcore.pas is 2 files of the session".

Hits and accumulation:

- [x] **Once per run; exact counts are deltas; stray addresses apart**
      (`Hits_CountOncePerRun_ExactCountsAreDeltas_StrayAddressesApart`): a
      one-shot written at a snapshot and again at the end counts once, a second
      run counts again, `1+` lines are not exact; cumulative exact counts of a
      run add their difference; the entry line's count is the routine's calls;
      a clear empties every hit; addresses that are no record are counted on
      the module and noticed. Negative control (no per-run memory): "a one-shot
      written twice in a run counted twice" and five more.
- [x] **Two fixture binaries sharing units, one session**
      (`TwoFixtureBinariesSharingUnits_AccumulateIntoOneSession`, both
      bitnesses): run 1 runs half of the routines of `TestTargetCore.pas` in
      `TestTarget.exe`, run 2 the other half in `TestSubject.bpl`; one
      `TestTargetCore.pas`, no conflict (assumption 18), lines covered = the
      union computed from the two code maps.
- [x] **Two processes appending to one session at the same time lose nothing**
      (`TwoProcessesAppendingToOneSession_LoseNothing`): this runner and a second
      one started hidden (`RunTests.exe --profile-store-writer`) each append 20
      runs of `TestTarget.exe` (x64), registering the module in every run and
      hitting mostly the same records; both start at a file barrier; the run
      order must switch process at least three times; every record's count,
      the sum over the lines and `PRAGMA integrity_check` are checked. Negative
      control (the hit write without its `BEGIN IMMEDIATE` transaction): "1333
      records of 1866 have a wrong hit count: an update was lost | 50476 hits
      stored, 53320 written"; with the writers updating disjoint rows the same
      control passed, which is why they share rows now.

The reference:

- [x] **A unit no measured module contains is lines with zero hits**
      (`ReferenceUnitNoMeasuredModuleContains_IsLinesWithZeroHits`, both
      bitnesses): reference `TestSubject.bpl` + `TestPackage.bpl`, measured
      `TestTarget.exe` scoped by the reference's files with every line run;
      the total does not move, every line of `TestPkgUnit.pas` has zero hits and
      comes from the reference only, and the uncovered lines are exactly the
      lines no measured module has (the routines the linker dropped).
- [x] **A reference built from changed sources is reported**
      (`ReferenceBuiltFromChangedSources_IsReported`): `TestPackage.bpl` with a
      copy of its source older than the binary (nothing), newer (one stale file,
      a "newer" notice), cut to five lines (one stale file, a "past the end"
      notice); the reference row records it and the lines are used anyway.

The registry:

- [x] **Ids, names, the default session, archives, delete**
      (`Registry_IdsNamesDefaultSessionArchivesAndDelete`): the root follows
      `DELPHI_DEBUGGER_SESSIONS_ROOT`; ids `yyyyMMdd-HHmmss-<name>-coverage`, a
      second in the same second gets a suffix, an unnamed session is named after
      its program; the default is the session this process created last, also
      for another registry object; find by id and by a unique name, rename keeps
      the id; an archive taken while the session is open opens like a session
      and holds its results; an archive name is not taken twice; a delete is
      refused while a store is open and leaves the session whole; a session in
      a directory of its own.

Live:

- [x] **Probes armed through `TDebugSession.LineProbes`, hits written through the
      store, agree with the program's own record**
      (`LiveProbes_HitsWrittenThroughTheStore_MatchTheProgramsOwnRecord`, both
      bitnesses): `ProfilerSample` with every record armed at the entry stop and
      run to its end; the armed records and the hits are registered with the
      code map of the FILE; no address unmatched; for every marked line the
      store's hits say what the program's record says (more than 20 lines
      compared).

## AH. Coverage, stage 1, over MCP: which lines ran (PROFILER_COVERAGE_PLAN.md increment 7)

Two fixtures. `DebuggerTests\McpE2ETests.pas`, `TMcpCoverageTests`: end to end
through a real `DelphiDebuggerMcp.exe`, the way an agent drives it.
`DebuggerTests\CoverageCollectorTests.pas`, `TCoverageCollectorTests`: the
collector through `TDebugSession` alone, the source index, and the report text
over a store filled from a binary on disk. Every test has a sessions root of
its own (`DELPHI_DEBUGGER_SESSIONS_ROOT` in a scratch directory); the user's is
never touched. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Coverage
collector"; the tools in `MCP_SERVER.md`, "Coverage: which lines ran". Tests
that cover both bitnesses collect their failures.

The oracle is the program wherever there is one. `ProfilerSample` keeps its own
record of which marked lines ran and folds every mark into a number it writes
out; the tools must agree with the record line for line — the lines that ran
AND the ones that did not — and the number must equal that of a run nobody
debugged. `CoverageStartSample` (new: an executable built with runtime
packages, `CoverageStartPkg.bpl` statically required, `CoverageStartLib.dll`
statically imported) checks its own sum and ends with exit code 3 when a
start-up line ran twice or not at all.

Through the MCP server:

- [x] **The tool list, the `profile` option, the workflow, and their size**
      (`ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow`): the
      twenty tools are listed (eight until increment 8) and the server has 70
      in all; `profile` is an object property of all six launch and attach
      tools, and names `acceptBreakpointBytesLeftBehind` on the attach tools
      only; `initialize.instructions` names every tool of the workflows,
      `profile_run` / `profile_wait` / `appendTo` / `coverage_reference`
      included; what the tools add to `tools/list` (12 896 characters; 6 124
      with eight tools) and `instructions` (1 688; 1 250) stay within a budget
      of 13 800 and 1 850, and the schema budget fails as well when it is more
      than a quarter too generous.
- [x] **Armed with the launch, the tools agree with the program's own record**
      (`ArmedWithTheLaunch_AgreesWithTheProgramsOwnRecord_LineForLine`, both
      bitnesses): `ProfilerSample` run to its end. Every mark is measured;
      `profile_annotate_source` reads `N+` exactly for the marks the program
      ran and `0` for the others (more than 40 compared); the program computed
      what an undisturbed run computes; `armed + hits = probes` at the entry
      stop; `profile_status`, `coverage_summary` by file (the file's row and
      the TOTAL row) and `profile_report` state the totals the annotated file
      has; `coverage_uncovered` lists every line that reads `0` and none that
      ran; the report names a database that exists, exit code 0 and "the
      program ended"; the collection did not make the debugger announce system
      libraries as lacking debug information. Negative controls: the
      executable not considered at the first module event — nothing is
      measured; the symbols loaded with the notice on — `user32.dll` and
      `oleaut32.dll` are announced; the records outside routine ranges left
      out — "line 259 (mark 29) is not measured" on x64.
- [x] **Started at the entry stop, the same**
      (`StartedAtTheEntryStop_AgreesWithTheProgramsOwnRecord_LineForLine`, both
      bitnesses): `profile_start` on the live session; the entry snapshot names
      a collection exactly when one was armed with the launch.
- [x] **Start-up code: from the entry stop, and a DLL's only from the launch**
      (`StartupCode_IsSeenFromTheEntryStop_AndADllsStartUpOnlyFromTheLaunch`,
      both bitnesses, both ways of starting): the `initialization` of a unit of
      the executable and of a unit of the statically required package read
      `1+` either way; the start-up block of the statically imported DLL and
      the `initialization` of its unit read `1+` armed with the launch and `0`
      started at the entry stop (they have code and a probe, and ran before);
      lines that never run read `0`; all three modules are `armed`; the program
      ends with exit code 0.
- [x] **A package loaded at run time, read while the program is stopped**
      (`RuntimePackage_IsMeasured_AndReadableWhileTheSessionIsAlive`, both
      bitnesses): `TestHost.exe` + `TestSubject.bpl`, the collection armed with
      the launch, a breakpoint in the package. At the stop the package is
      `armed` (one load, more than 500 probes), the line before the breakpoint
      reads `1+` and the statements behind it `0`; one stop later (a second
      breakpoint, an `evaluate_expression` in between) they read `1+`; the
      `routine` filter narrows the listing; the host, whose program file is
      outside the source root, is no measured module. Negative control: no
      snapshot before a query — the line before the breakpoint reads `0`.
- [x] **`profile_stop` ends the collection; a second one measures from then on**
      (`ProfileStop_EndsTheCollection_AndASecondOneMeasuresFromThenOn`, both
      bitnesses): stopped at a breakpoint in the middle of the run. No probe is
      left in the program (`armed` 0); the debug session goes on and its status
      names the finished collection; a second `profile_start` gets a session of
      its own. After the run: the program computed the undisturbed number; the
      first session did not change while the program ran on; for every mark the
      two sessions together hold exactly what the program ran; the first line
      belongs to the first session only and reads `0` (not "no code") in the
      second; a line behind the stop belongs to the second only. Negative
      controls: the probes left in — "459 probes are still in the program";
      the hits of the first collection kept — the first line reads `1+` in the
      second session.
- [x] **Started and stopped while the program runs**
      (`ProfileStartAndStop_WhileTheProgramRuns_LeaveItRunning`, x64):
      `ProfilerSample -hot`, four threads round one line. The collection starts
      and stops with the program running; the line the threads spin on is
      recorded, the line that started them (before the collection) and the line
      behind their wait read `0`; afterwards the program runs, can be paused,
      and has its threads.
- [x] **Attach with `killOnDetach` false: refused until accepted; the detach
      leaves no probe**
      (`AttachWithoutKillOnDetach_IsRefusedUntilAccepted_AndTheDetachLeavesNoProbe`,
      x64): `profile` on the attach is refused naming
      `acceptBreakpointBytesLeftBehind: true` and nothing is attached;
      `profile_start` on the attached session is refused the same way, arms
      nothing and stores nothing; with the field it collects. After
      `detach_debugger` the collection is `ready` ("the debugger detached") and
      the program, with nobody debugging it, runs its second half through lines
      that carried probes: exit code 0, the undisturbed number. A line that ran
      before the collection reads `0`, one that ran during it `1+`, one that
      ran after the detach `0` although the program says it ran. Control: with
      `killOnDetach` true the same `profile` starts with the attach. Negative
      control: the host's own refusal removed — the engine still refuses, and
      a failed session is stored.
- [x] **The text tables: columns, and what the total is**
      (`TextTables_HaveTheirColumnsAndSayWhatTheTotalIs`): the first three
      lines of `coverage_summary` and `coverage_uncovered` (session, "total =
      ...", the legend), the column header of each table for each `by`, the row
      shape, the TOTAL row, `top` saying what it cut; the path line and routine
      row of `coverage_uncovered`; the three header lines and the first source
      line of `profile_annotate_source`; every block of `profile_report`; the
      header and row of `profile_sessions`.
- [x] **A stored session is read by another server process**
      (`StoredSession_IsReadByAnotherServerProcess_WithNoDebugSession`): a
      second server that never debugged anything answers `coverage_summary`
      with the same text as the server that collected — by default (the newest
      on disk), by id and by name; `profile_status` there is `idle` with
      `lastStoredSession`; an unknown session and a file the session does not
      hold are refused with what does exist.
- [x] **What is refused says why and starts nothing**
      (`RefusedRequests_SayWhy_AndStartNothing`): `profile_start` /
      `profile_stop` / a query with nothing there; a launch with a mode that is
      not built, an unknown mode, a field of a later increment, an unknown
      field, a malformed scope entry, a number among the scope entries, a
      `profile` that is not an object — each refused with its reason, with no
      process and no stored session; a plain launch stores nothing; a second
      `profile_start` names the running session; a second `profile_stop` says
      the last one has ended; unknown `by` / `sort`, a missing `sourceFile`.
      Negative control (met while writing it): a number passed for a scope
      entry was taken for a unit name, `TJSONNumber` being a `TJSONString`.
- [x] **`include` / `exclude`, and the default without a source root**
      (`Scope_IncludeExclude_AndTheDefaultWithoutASourceRoot`): two routines
      included and one of them excluded leave one routine, whose lines are the
      session's total; with no `sourceRoot` the scope is the main module;
      `terminate_debuggee` ends the collection ("the debugger ended the
      program").
- [x] **`launch_from_config`: the profile comes from the call, never from the
      file** (`LaunchFromConfig_TakesTheProfileFromTheCall_NeverFromTheFile`): a
      `launch.json` with a `profile` of its own starts no collection; the same
      launch with `profile` in the call collects, under the source root the
      configuration names.
- [x] **A server whose client goes away ends, and finishes the collection**
      (`ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection`): the end of
      its input ends a server with nothing to do, and one with a debuggee
      stopped and a collection running; the session then reads `ready`, its
      run "the debugger ended the program" without an exit code. Negative
      control: the end of the input not recognised (the released behaviour) —
      neither server ends, and the session reads `abandoned`.

Without a front end:

- [x] **A package loaded, unloaded and loaded again is one measured module**
      (`Package_LoadedUnloadedLoadedAgain_IsOneMeasuredModule_ArmedAtEachLoad`,
      both bitnesses): `ProfilerSample -pkg` with `TLaunchOptions.Profile` and
      an include list naming the package. Armed at two loads; nothing else has
      a probe; the session has one module and one file, found through an
      additional search path; the routine only the second load runs is
      recorded; the run ended with exit code 0 and the stored session is
      `Ready`.
- [x] **A profile that cannot be collected refuses the launch or the attach**
      (`Session_RefusesAProfileItCannotCollect_BeforeAnythingStarts`): a
      malformed scope (every offender named), a mode that is not built, an
      attach with `killOnDetach` false; the session stays in `dsNone`, no
      process, no stored session; `AttachRefusal` both ways.
- [x] **Without a collection nothing happens**
      (`Session_WithoutACollection_StoresNothing`): no collection, no path
      resolver on the code analysis, no line-probe request, no sessions root;
      `StartProfile` on a program that has ended is refused.
- [x] **The source index answers as the resolver does**
      (`SourceTreeIndex_FindsEachFileWhereTheResolverFindsIt`): fourteen names
      over a tree built for it — the root, one level down, six and seven levels
      down, `.git` one level down (found) and below (not entered),
      `__history`, a search path at two and three levels, the executable's
      directory, a name in two places for each order of precedence — compared
      with `TSourceResolver` name by name, and the decisive ones with the path
      itself; a recorded path that exists wins, one that does not is replaced.
- [x] **Uncovered ranges break at code that ran, not at lines without code**
      (`UncoveredRanges_BreakAtCodeThatRan_NotAtLinesWithoutCode`): four
      statements of a `case`, each behind a label on a line of its own, are one
      range; when one of them ran the range breaks there and only there; the
      `routine` filter; a file the session does not hold is refused.
- [x] **The summary orders, limits and filters**
      (`Summary_OrdersLimitsAndFilters`): by name, most run first, lowest
      percentage first, most uncovered first; `top` cuts and the header says
      so, 0 lists all; a filter with a wildcard matches the whole name, one
      without a part of it; no row still shows the session's total.

Not tested: a host with many packages (cost); two mappings of one module name
at once (the loader produces it, nothing reproduces it on demand:
`DAP_DEBUGGER_ARCHITECTURE.md`, "Coverage collector"); `launch_project`,
`attach_to_project` and `attach_from_config` with `profile` (the argument is
parsed by the same function as for the three tools that are tested; the schema
test checks all six); attach on x86 and in a packaged application; a module
whose only line provider is a MAP still being indexed at its load event
(`Waiting`); a store that cannot be written while a collection runs.

## AI. Engine defects fixed for 0.9.4

Each was open in `KNOWN_UNKNOWNS.md`; each test fails with its fix taken out
(the negative control is named with the test). Fixtures: `ProfilerSample`
(`-raisecaught`, `-pkgloadeval`, `-pkgtake`), `BreakpointSample` (`-recurse`,
`-locals`), the new `LowModuleSample` with `BreakpointSampleLib.dll`.

- [x] **A detach at a first-chance exception stop leaves the exception to the
      program** (`Detach_AtAFirstChanceExceptionStop_LeavesTheExceptionToTheProgram`,
      `CodePatchTests.pas`, attach with the Delphi filter on, both bitnesses):
      the program raises once and catches it; detached from at the stop, it
      must end with code 0. Control (the held event released with
      `DBG_CONTINUE`): exit code 3 on x64, 1 on x86 -- the `raise` returned
      like a call.
- [x] **The first question about a routine does not build the module's whole
      code map** (`FirstQuestionAboutARoutine_BuildsItsPartOfTheMap_NotTheWholeMap`,
      `BreakpointPlacementTests.pas`, a counting provider in front of the TD32
      reader, both bitnesses): two verdicts and the copies of a line with no
      call to `LineRecordTable` / `RoutineRanges`; a whole-module request then
      builds the whole map. Control (the part switched off): two whole-table
      calls for the first verdict.
- [x] **The part of the map answers what the whole map answers**
      (`PartOfTheMap_AnswersWhatTheWholeMapAnswers_ForEveryRecordOfTheFixtures`):
      for every line record of twelve fixture binaries (both bitnesses, a DLL,
      a package) and of three 32-bit ones with their MAP as second routine
      provider, and for the byte behind each record: the verdict with its
      reason and block end, the plant decision with its reason, and the copies
      of the line, from the part and from the whole map. Not vacuous: more
      than 5 000 addresses, nearly all answered from a part, some only by the
      whole map. Control (the part built without its first line record): the
      block end of that record differs. The same comparison over a large image
      is `DevTools\BreakpointPlanProbe -compare`.
- [x] **A memory write over a planted breakpoint goes under it**
      (`MemoryWrittenOverABreakpoint_GoesUnderIt_AndIsWhatTheBreakpointGivesBack`,
      `CodePatchTests.pas`, both write entry points, both bitnesses): the `$CC`
      stays in the target, readers of code see the byte written, the breakpoint
      still stops on all five passes, and with the breakpoint removed the byte
      is the one written. Control (the write not told to the breakpoint list):
      the `$CC` is gone, no stop, and the removed breakpoint puts back the byte
      it had saved.
- [x] **A module loaded by an evaluation is reported to the session**
      (`Package_LoadedByAnEvaluation_IsReportedToTheSession`, `-pkgloadeval`,
      both bitnesses): after `LoadPackageForEval()` and one turn of the main
      loop the package is in the module list once, and the breakpoint set in
      its source before it existed stops when the program calls it. Control
      (loads seen in a call not delivered): not listed, no stop.
- [x] **Nothing is written at an unload**
      (`Package_UnloadedByAnEvaluationThatTakesItsAddress_GetsNoByteOfTheOldMapping`,
      `-pkgtake`, both bitnesses): with a breakpoint planted in the package, an
      evaluation unloads it and puts zero-filled memory at its address; the
      memory is still zero after the main loop has dealt with the unload, and
      the program's own check passes. Control (the record removed by giving
      its byte back): `$48` / `$68` written into the program's memory, exit
      code 3.
- [x] **A stop in a module mapped below the executable has its line**
      (`StopInAModuleMappedBelowTheExecutable_HasItsSourceLine`,
      `LowModuleSample` at `$60000000` with the DLL at `$3A000000`, both
      bitnesses): every stop in the DLL has its line and routine name, a step
      over lands on a line of the routine, the `finally` block stops on both
      paths, exit code 0. Control (the old conversion): every stop "at line 0".
      The forward conversion raised `EIntOverflow` for such a module in a build
      with overflow checking, which then was the adapter alone; the runner is
      such a build since section AM.
- [x] **A routine without a frame pointer shows its own parameter in every
      activation** (`RoutineWithoutAFramePointer_ShowsItsOwnParameterInEveryActivation`,
      `-recurse`, both bitnesses): `Depth` is 3, 2, 1, 0 at the four stops and
      0, 1, 2, 3 in the four frames of the innermost one. Control (the frame
      base left at `rbp`): 5495392 everywhere, x64 only.
- [x] **Stops in funclets and in routines without a frame pointer show the
      routine's own locals** (`StopsInFuncletsAndFramelessRoutines_ShowTheRoutinesOwnLocals`,
      `-locals`, eleven stops, both bitnesses): parameters and locals at the
      first line of a `finally` block run as a funclet (frame in `rdx`), behind
      a call inside the block (frame kept in `rbx`), in the funclet as the
      caller of a routine stopped in, and in the funclets of three activations
      of one routine. Control (funclets left at `rbp`): fourteen wrong values
      on x64.
- [x] **A MAP reader with nothing to index is not "still indexing"**
      (`IndexingPending_WithNoFileToIndex_IsFalse`,
      `IndexingPending_WhileTheIndexIsBuilt_ThenFalseOnceItIsReady`,
      `MapReaderTests.pas`): never loaded, a file that does not exist, an empty
      file; and the real MAP is "not pending" only once its tables are there.
      Control (the old answer): "a reader nothing was loaded into reports
      indexing".
- [x] **`WinDebuggerBase.pas` restores overflow checking to what it was**
      (`WinDebuggerBase_RestoresOverflowCheckingToWhatItWas`,
      `BugRegressionTests.pas`, `TCompilerSwitchTests`): read from the source,
      since a compiled unit does not say which switches a statement was
      compiled with -- every line that switches `Q` is one of the two forms
      that save and restore it, and they pair up. Control (one pair written as
      `{$Q-}` / `{$Q+}`): both lines named.

- [x] **The `end;` of a routine with an implicit finally stops on the plain
      path only, on both bitnesses**
      (`EndOfARoutineWithAnImplicitFinally_StopsWhereTheCompilerPutItsLine`,
      `BreakpointPlacementTests.pas`): one stop for two calls of
      `ImplicitFinally`, one of them left by an exception. A decision, not a
      fix (`DAP_DEBUGGER_ARCHITECTURE.md`, "Breakpoints"): the test pins what
      is, and found that x86 behaves the same -- two stops had been expected
      there.

Not covered: a leaf routine with no unwind data still shows no locals; a
funclet whose prologue is not the one dcc64 gives a finally block is left as
before.

## AJ. Sampling walkers (PROFILER_COVERAGE_PLAN.md increment 12)

`DebuggerTests\SampleWalkTests.pas`, fixture `TSampleWalkTests`. Protocol-free.
Debuggee `DebuggerTests\TestTarget\SampleWalkSample.dpr` (both bitnesses, built
by `build_samplewalk_fixture.bat`, which `build_target.bat` calls), plus
`TestHost.exe` + `TestSubject.bpl` and `ProfilerSample -pkg` for the packages.
Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Sampling walkers". The live tests
run on both bitnesses, collect their failures, and write their totals to the
worker's console log as `[SampleWalk] ...` lines.

The oracle differs by bitness. On x64 it is dbghelp's `StackWalk64` as the
engine runs it (`IStackSampleTarget.ReferenceWalk`), frame for frame. On x86
there is none: what is required is that the fixture's own routines on the
stack are the chain the source says, and that this chain is, stop for stop, the
one the x64 run shows. The engine's own x86 walk is compared too, with a
different meaning than when these tests were written: until 0.9.4 it followed
the saved-EBP links and lost the frames these walkers exist to find (required
then: every frame of the engine walk is in the sampling walk, in order, and
the sampling walk has more somewhere); since 0.9.4 it is built on the x86
walker (section AK), so the two must be IDENTICAL -- which shows that the
engine adds and loses nothing around the walker, not that the walker is right.
The walk that must differ is now a table without `swrCodePath` over the same
stacks: the saved-EBP links alone.

Negative controls. Every rule of the walkers has a switch
(`TSampleModuleTable.Rules`); a test takes its rule away and requires a
DIFFERENT walk, in the same run. The rules without a switch were controlled by
editing the source (`SampleWalk.pas`), rebuilding the runner and seeing the
named test fail, then restoring the unit (same SHA-256): `Frame.Esp` without
what the `ret` removes; a `jmp` inside the function taken for a tail call; the
taken side of a conditional jump never tried; the `finally` exit not
recognised; code of no module taken for a leaf any number of times; the stack
pointer of a machine frame mis-read; a stack pointer outside the stack not
discarded.

Rules on a made-up image (code, function table, unwind information and a stack
laid out by hand; no process):

- [x] **x64 prologue** (`X64_InsideAPrologue_OnlyWhatHasRunIsUndone`): before
      the `push`, after it, in the body. Control: `swrPrologueOffset`.
- [x] **x64 epilogue** (`X64_InsideAnEpilogue_TheRestOfItIsRun`): on the `pop`,
      on the `ret`, on the `jmp` of a tail call; a `jmp` that stays inside the
      function is not one. Control: `swrEpilogue`; source edit for the last.
- [x] **x64 chained unwind information** (`X64_ChainedUnwindInformation_IsFollowed`).
      Control: `swrChainedInfo`.
- [x] **x64 frame register** (`X64_FrameRegister_GivesTheStackPointer`): RSP
      moved by an alloca. Control: `swrFrameRegister`.
- [x] **x64 register saved by a store** (`X64_SavedRegister_IsRestoredForTheCaller`):
      the caller finds its frame through the restored RBP. Control:
      `swrSavedRegisters`.
- [x] **x64 machine frame** (`X64_MachineFrame_IsCrossed`). Control:
      `swrMachineFrame`; source edit.
- [x] **x64 leaf and code of no module** (`X64_NoFunctionEntry_IsALeaf_AndUnknownCodeTwiceEndsTheWalk`).
      Control: `swrLeaf`; source edit.
- [x] **The copy** (`StackBeyondTheCopy_EndsTheWalk_UnlessItMayBeRead`):
      `sweStackCopyEnd`, `sweStackRange`, `ReadBeyondCopy`, `StackBytesNeeded`,
      `sweMaxFrames`.
- [x] **The table** (`Table_AWarmWalkReadsNothing_AndAnUnloadedModuleIsForgotten`):
      100 warm walks read nothing; `RemoveModule`, `AddModule` at the same
      address (read again), `SyncModules`.
- [x] **x86 framed routine at every point of its life** (`X86_FramedRoutine_AtEveryPointOfItsLife_NamesItsCaller`):
      on `push ebp`, on `mov ebp, esp`, in the body, on `pop ebp`, on `ret`.
      Control: `swrCodePath`.
- [x] **x86 routine without a frame** (`X86_RoutineWithoutAFrame_NamesItsCaller`):
      registers pushed; EBP used as a scratch register. Control: `swrCodePath`.
- [x] **x86 routines without a frame below the top, one with `ret 8`**
      (`X86_RoutineWithoutAFrameBelowTheTop_KeepsItsCaller`). Controls:
      `swrCodePath`, `swrCodePathBelowTop`; source edit for the `ret 8`.
- [x] **x86 call that removes its arguments** (`X86_CallThatRemovesItsArguments_IsCountedFromTheCalleesRet`).
      Control: `swrCalleePop`.
- [x] **x86 slot that holds no return address** (`X86_SlotThatHoldsNoReturnAddress_IsNotBelieved`).
      Control: `swrSlotValidation`.
- [x] **x86 paths that do not go straight to a `ret`** (`X86_PathsThatDoNotGoStraightToARet`):
      an indirect jump (falls back on the link), a loop left by a conditional
      jump, the dcc32 `finally` exit. Controls: `swrCodePath`; source edits.
- [x] **x86 link outside every module** (`X86_LinkOutsideEveryModule_BreaksTheChain`).
      Control: `swrLinkValidation`.

Live, at stops:

- [x] **Every thread at every stop of the fixture** (`Stops_EveryThreadAtEveryStop_X64AgreesWithStackWalk64_X86NamesTheSameChains`):
      62 stops, 250 walks per bitness -- deep recursion (151 frames of
      `Descend`), three leaves without a frame, a `finally` block run plainly
      and as an x64 funclet under an exception dispatch (machine frame), a
      routine called from it, `except` blocks, comparers called back by
      `TList.Sort` and `TArray.Sort`, a callback from `EnumSystemLocales`. x64:
      250 of 250 identical to `StackWalk64`. x86: same chains as x64 at all 62
      stops; 250 of 250 identical to the engine's stop-time walk (before 0.9.4:
      56 identical, 194 with frames the engine walk lacked, none the other
      way); control: the saved-EBP links alone walk 217 of the 250 stacks
      differently.
- [x] **Threads parked in the kernel** (`Stops_ThreadsParkedInTheKernel_AreWalkedFromTheWaitToTheirStart`):
      `WaitForSingleObject` and `Sleep`; only system frames above the fixture's
      routine, the thread's start under it.
- [x] **Inside a package** (`Stops_InsideAPackage_AreWalkedIntoTheHost`):
      `TestHost.exe` + `TestSubject.bpl`, top frame in the package, the host
      further down. Identical to the engine's walk on both bitnesses (x86
      since 0.9.4: 36 of 36).
- [x] **Package loaded, unloaded, loaded again** (`Stops_PackageLoadedUnloadedLoadedAgain_TheTableFollows`):
      `ProfilerSample -pkg`; stops inside the package's initialization at each
      load; after the unload the table knows nothing of the mapping. Identical
      to the engine's walk on both bitnesses (x86 since 0.9.4: 5 of 5) --
      which is also what shows that the engine's own table follows a package
      that is unloaded and mapped again (`TWinDebugger.ModuleMapChanged`).
- [x] **Code under a breakpoint** (`Code_UnderABreakpoint_IsReadAsTheProgramsOwn`):
      a `$CC` on the `ret` of an epilogue, the thread on the `pop` before it.
      Control: a table that reads raw memory loses the stack.

Live, where a debugger never stops:

- [x] **Single-stepped** (`SingleStepped_ThroughProloguesEpiloguesAndLeaves_EveryInstructionIsWalkedRight`):
      116 (x64) and 133 (x86) instructions from `SW_STEP_START` to
      `SW_STEP_END`, into every call, `System.Move` included. x64: every walk
      identical to `StackWalk64`; controls `swrEpilogue` (6 walks differ) and
      `swrPrologueOffset` (12). x86: the chain the source says at every
      instruction, and (since 0.9.4) every walk identical to the engine's
      stop-time walk, inside prologues and epilogues too; controls
      `swrCodePath` (134 of 134 differ) and `swrCodePathBelowTop` (129).
- [x] **Random suspensions** (`RandomSuspensions_OfARunningThread_AreWalkedRight`):
      1 500 samples in each of three modes (`-spin leaf`, `rtl`, `syscall`) per
      bitness. Both: all show the chain the source says, and all are identical
      to the engine's walk of the same suspended thread (`StackWalk64` on x64;
      on x86, since 0.9.4, the engine's own walk). x86 controls: without
      `swrCodePath`, and in mode `rtl` without `swrCodePathBelowTop`, the walk
      of a sample comes out different. The control counts walks that DIFFER
      since 0.9.4; it used to count walks that lose the fixture's chain
      (1 281 / 1 264 / 150 without `swrCodePath`, 759 without
      `swrCodePathBelowTop`), which in mode `syscall` needs a sample inside
      `SpinLeaf` and failed on a loaded machine when none of 1 500 landed
      there. Both counts are in the log.
- [x] **WOW64 context after a plain `SuspendThread`** (`Win32_PlainSuspendThread_GivesAContextAsGoodAsWow64SuspendThread`):
      3 000 samples each way of a thread that enters the kernel on every pass;
      all show the chain, none discarded.

The capture:

- [x] **A copy smaller than the stack** (`Capture_CopySmallerThanTheStack_EndsAtTheCopyWithACorrectPrefix`):
      512 bytes at the bottom of the recursion; a correct beginning,
      `sweStackCopyEnd`, and the whole walk again with `ReadBeyondCopy`.
- [x] **A stack pointer outside the stack** (`Capture_StackPointerOutsideTheStack_IsDiscardedAndCounted`).
      Control: source edit.

Not covered: chained unwind information and `RUNTIME_FUNCTION_INDIRECT` on a
live stack (no walked frame had either); version 2 unwind information beyond
the twelve frames the fixture run meets; a stack deeper than the default copy
on a real application; an x86 call of unknown effect that leaves a stale return
address exactly in the slot a miscounted path names; a WOW64 thread suspended
inside the few instructions of its 32-to-64-bit transition; two threads using
one table at once (the lock is there, no test contends for it).

## AK. The call stack of a 32-bit target with routines that have no frame (0.9.4)

`DebuggerTests\X86CallStackTests.pas`, fixture `TX86CallStackTests`: protocol-free
(`TDebugSession` driven directly) except the last test, which goes through the
adapter; plus one test in `McpE2ETests.pas`. Debuggee
`DebuggerTests\TestTarget\FramelessStackSample.dpr` (both bitnesses, built by
`build_frameless_fixture.bat`, which `build_target.bat` calls): a call chain
that alternates routines WITH a frame (`KeeperOne`, `KeeperTwo`, `KeeperThree`,
each holding a local `Token` of a different value) and routines dcc32 gives
none (`Leaf`, in asm; `HopOne`; `HopThree` under `HopTwo`), a routine that
removes its stack arguments (`Wide`, `ret 8`), and two that call into the
system (`SystemHop` without a frame, `SystemKeeper` with one). Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "The walk is a seam; x86 unwinds each frame
from its code". The tests run on both bitnesses, collect their failures, and
write their totals to the worker's console log as `[X86CallStack] ...` lines.

The oracle is the source's call chain and the 64-bit build of the same fixture,
where dbghelp unwinds from the unwind data: the two builds must show the same
chain at the same stop.

Negative controls, three ways. (1) In each test: the same scenario with
`TWin32Debugger.StopWalkRules` without `swrCodePath` -- the saved-EBP links with
the prologue probe and the recovery pass, the walk of 0.9.3 -- which must NOT
give the right answer (through the adapter and the MCP server: started with
`X86_CODE_WALK=0`). (2) From outside: the whole class run with
`X86_CODE_WALK=0` in the environment; all eight tests and the MCP one fail,
each on the frame it is about. (3) The premise is read from the code: on x86 the
routines the tests call "without a frame" do not begin with `push ebp`, the
others do (`CheckWhichRoutinesHaveAFrame`).

- [x] **The chain at every stop** (`Stops_InAndUnderRoutinesWithoutAFrame_ShowTheSourceChain_OnBothBitnesses`):
      13 stops per bitness -- in the leaf without a frame, in a routine without
      a frame after its callee returned, in one called by another without a
      frame, in routines with a frame that have routines without one under
      them, in a routine with `ret 8`. Each shows the chain the source says;
      x86 and x64 agree stop for stop; the program runs to its end with exit
      code 0. x86: 56 frames unwound from code, 26 from a link (two per stop:
      the callers of the main block and of `BaseThreadInitThunk`, routines that
      never return and so have no `ret` to follow the code to). Control: with
      the links alone 9 of 13 stops show a wrong chain -- stopped in `Leaf`:
      `Leaf < HopOne < KeeperTwo < HopThree <
      KeeperThree < main` (`KeeperOne` and `HopTwo` lost); in `HopThree`:
      `HopThree < main`; in `SystemHop`: `SystemHop` alone.
- [x] **The registers of each frame** (`FrameRegisters_AreWhatTheThreadHasWhenItReturnsThere_OnBothBitnesses`):
      from a stop in `Leaf` and from one in `Wide` the thread is returned out
      of routine after routine with instruction-level step-outs, 7 times, to
      the main block. At each landing the program counter and the stack
      pointer are the ones the frame reported (x86: EBP as well), and what the
      walk says of the frames further out is what it said from the leaf. The
      return out of `Wide` proves the 8 bytes its `ret` removes are in the
      caller's stack pointer. Control: with the links alone the step-out of
      `Leaf` does not land in `KeeperOne`.
- [x] **Locals and evaluation in each frame** (`LocalsAndEvaluation_InEachFrame_AreThatRoutinesOwn_OnBothBitnesses`):
      stopped in `Leaf`. In the frames of `KeeperOne` (the caller of the
      routine without a frame on top), `KeeperTwo` and `KeeperThree` (callers
      of routines without a frame further down) the locals list `Token` =
      1101 / 2202 / 3303 with the routine's own parameters, a string and a
      Double, and the same names evaluate to the same values; `Token + Seed`
      evaluates in `KeeperOne`. In the frames of the three `Hop`s no `Token`
      is listed, `Token` does not evaluate, and the global `GSink` does.
      Control: with the links alone `KeeperOne` is not on the stack.
- [x] **A write in a recovered frame** (`SetVariable_InARecoveredFrame_WritesThatRoutinesLocal_OnBothBitnesses`):
      stopped in `Leaf`, `Token` of `KeeperTwo` is set to 7777; the other two
      keep their values, and `KeeperTwo` reads 7777 when the program gets back
      to it. Control: with the links alone the stack under `Leaf` is not the
      source's.
- [x] **Step-out** (`StepOut_FromRoutinesWithoutAFrame_LandsInTheRealCaller_OnBothBitnesses`):
      source-level step-outs from `Leaf` to the main block land, in order, in
      `KeeperOne`, `HopOne`, `KeeperTwo`, `HopThree`, `HopTwo`, `KeeperThree`,
      main. Control: with the links alone the first lands in `HopOne`.
- [x] **Step into a line that calls the system** (`StepInto_ACallIntoTheSystem_ComesBackToTheLineBehindIt_OnBothBitnesses`):
      the step finds no source in the import thunk and runs to the return
      address of the call; it stops in the routine it started in, x86 where x64
      does. Control: with the links alone the step from `SystemKeeper` stops
      in the main block, 8 lines on, and the one from `SystemHop` does not stop
      at all (the program runs to its end) -- found while writing the test, not
      previously known.
- [x] **A watchpoint on a local of the caller** (`DataBreakpoint_OnALocalOfTheCaller_StaysArmedInACalleeWithoutAFrame_OnBothBitnesses`):
      armed on `Token` with the thread in `KeeperOne`; still armed at the stops
      in `Leaf` (no frame), in `Wide` and back in `KeeperOne`, retired once
      `KeeperOne` has returned. Control: with the links alone it is retired at
      the stop in `Leaf`, "the stack frame that owned it has exited" -- found
      while enumerating the consumers of the walk, not previously known.
- [x] **Through the adapter** (`Dap_StackLocalsEvaluateSetVariableAndStepOut_ReachTheRecoveredFrames`):
      both bitnesses, stopped in `Leaf`: `stackTrace` names the source's chain;
      `scopes` + `variables` of the frames of `KeeperOne` and `KeeperTwo` show
      their `Token`; `evaluate` with a `frameId` (`Token + Seed` in
      `KeeperThree`); `setVariable` in `KeeperThree` changes that `Token` and
      not `KeeperTwo`'s; `stepOut` lands in `KeeperOne`. Control: an adapter
      started with `X86_CODE_WALK=0` shows no `KeeperOne`.
- [x] **Through the MCP server** (`McpE2ETests.pas`,
      `CallStack_Win32_UnderALeafWithoutAFrame_ShowsEveryCallerAndItsLocals`):
      `get_call_stack` names `Leaf < KeeperOne < HopOne < KeeperTwo < HopThree <
      HopTwo < KeeperThree`; `get_locals` with the `frameIndex` of `KeeperOne`;
      `evaluate_expression` (`Token + Depth`) with that of `KeeperTwo`;
      `step_out` lands in `KeeperOne`. Control: a server started with
      `X86_CODE_WALK=0` shows no `KeeperOne`.

Existing tests that cover the same walk and stayed as they were:
`StackAcrossRtlCallback_KeepsTheCallerOnBothBitnesses` (the caller a link
stepped over, now found by the code path first),
`StoppedInCtorPreamble_StackStillReachesTheCallerOnBothBitnesses`,
`Win32_CallStack_*`, `Win32_StepOut*`, the raw stack scan, the frame-selection
and evaluation tests of both frontends.

Changed in section AJ by the same work (`SampleWalkTests.pas`): the x86
comparisons with the engine's walk. That walk used to lose frames, and the
tests required "every engine frame is in the sampling walk, in order" and "at
least one walk has a frame the engine lacks". It is now built on the walker
under test, so they require the two to be identical (at every stop, every
single-stepped instruction, every random suspension, in the package fixtures)
and take the saved-EBP links alone -- a table without `swrCodePath` over the
same stacks -- as what must differ.

Not covered: a real 32-bit application (the fixtures' stacks all reach the
thread's start through code the walker can follow; `Hydra2SingleEXE.exe` was
measured as a FILE only: of the addresses after its direct calls the code can
be followed to a `ret` for 99.1 %, with every call on the way accounted for in
95.6 %); the fallbacks behind the code path on a live stack (no fixture frame
needs the prologue probe or the recovery pass any more, and none ends short of
the thread's start, so the dbghelp tail is not reached either); a stale return
address lying exactly in the slot a miscounted path names; the step-over that
STARTS on an import thunk; `logStack` exception rules and nested-routine parent
frames on a stack with routines without a frame (they read the same frames,
and their existing tests pass unchanged).

## AL. The attach stops, and the collection lifecycle (PROFILER_COVERAGE_PLAN.md increment 8)

`DebuggerTests\McpE2ETests.pas`, two fixtures, end to end through a real
`DelphiDebuggerMcp.exe`: `TMcpAttachTests` and `TMcpCollectionLifecycleTests`
(their common base gives every test a sessions root of its own). Two more in
`CodePatchTests.pas` for the patch map without a process. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Coverage collector" ("The lifecycle"), "Code
patches" ("A pause"), "The attach stop"; the tools in `MCP_SERVER.md`. Tests
that cover both bitnesses collect their failures.

New fixture, three programs over four units that stand for a project and its
tests (`CoverageAccumA.dpr` says how): `CoverageAccumA` and `CoverageAccumB`
are "test programs" that share `CoverageAccumShared` -- each calls one routine
of it the other does not, so the linker keeps a different part of the unit in
each -- and each link one unit the other does not; `CoverageAccumApp` links
all of them plus `CoverageAccumUnlinked`, which neither test program links,
and is only ever read as a file. Each test program checks its own arithmetic
(exit code 3) and takes `-sleep <ms>`, with one routine behind the sleep.

**The attach stops** (owner decision 2026-11-28; until then the engine consumed
the break that ends an attach and the tool answered `running` after 30 s):

- [x] **An attach to a running program answers at once with the stop, then
      continues and detaches**
      (`Attach_ToARunningProgram_AnswersAtOnceWithTheStop_ThenContinuesAndDetaches`,
      both bitnesses): `ProfilerSample -wait-debugger -hot`, started by the
      test. The answer has `state: stopped`, `stopReason: attach`, a thread, a
      location, and `WaitForADebugger` with a source line on the stack (the
      thread reported is the program's main thread, not the break-in thread);
      it arrives within the bound (5 000 ms; measured 60 to 100 ms);
      `get_threads` names that thread as the current one; a breakpoint on the
      line the workers spin on is reached by `continue_and_wait`; after
      `detach_debugger` the program ends by itself with exit code 0. Negative
      control: the server not asking for the stop -- `{"state":"running"}`
      after 30 053 ms (x64) and 30 058 ms (x86), no thread, no location.
- [x] **A collection armed with the attach measures from the attach on**
      (`Attach_WithAProfile_MeasuresFromTheAttachOn`, both bitnesses,
      `killOnDetach` false with the risk accepted): the answer is the attach
      stop and names the collection; at that stop the first line behind the
      program's wait reads `0` (nothing ran since the attach, and its probe is
      in); after the program ran on it reads `N+`; the line that runs after the
      detach reads `0` though the program says it ran; the program computed
      what an undisturbed run computes.
- [x] **The stop is asked for; without it an attached program runs on**
      (`SessionAttach_ReportsTheStopOnlyWhenAskedTo`, both bitnesses, through
      `TDebugSession` as the DAP adapter calls it): with
      `TAttachOptions.StopAfterAttach` a stop with reason `srAttach` is
      reported; without it 1.5 s of pumping report none, the state is running
      and the modules are listed. This is the control for DAP's behaviour,
      which did not change.
- [x] `AttachWithoutKillOnDetach_IsRefusedUntilAccepted_AndTheDetachLeavesNoProbe`
      (section AH) now continues from the attach stop to the fixture's first
      raise, which is where its collection starts.

**A run that outlasts the call, and the one deferred reply:**

- [x] **A run longer than `waitSeconds` is observed to its end through
      `profile_wait`**
      (`ProfileRun_LongerThanWaitSeconds_IsObservedToItsEndThroughProfileWait`,
      both bitnesses): `CoverageAccumA -sleep 3000`, `waitSeconds` 1. The first
      answer comes after at least 0.9 s with `run: running`; the results are
      readable meanwhile (a line before the sleep reads `N+`, the one behind it
      `0`); `profile_wait` answers `run: ended`, `debuggee: exited`,
      `exitCode: 0`, every line but the one that never runs covered, not before
      3 s have passed; the line behind the sleep now reads `N+`; a second
      `profile_wait` answers at once.
- [x] **`durationSeconds` ends the collection, and the program unless
      `keepRunning`**
      (`ProfileRun_Duration_EndsTheCollection_AndTheProgramUnlessKeptRunning`):
      a program that would sleep a minute, one second of run: `endedBy: the
      duration of the run elapsed`, `debuggee: terminated`, no exit code, the
      line behind the sleep `0`; with `keepRunning` the answer comes as soon as
      the collection ends, `debuggee: running`, no probe left in the program.
      Negative control: the waiting call not answering when the collection ends
      -- the kept run answers after 30 070 ms.
- [x] **A stop during the run is the answer, and the run goes on**
      (`ProfileRun_AStopDuringTheRun_IsAnswered_AndTheRunGoesOn`): a breakpoint
      set before the program exists; `run: stopped` with the snapshot under
      `stop` and the collection still `collecting`; `profile_wait` at the stop
      answers the same at once; after `continue_and_wait` the run ends and the
      line behind the breakpoint is recorded.
- [x] **What `profile_run` and `profile_wait` refuse**
      (`ProfileRunAndWait_RefusedRequests_SayWhy`): no source or two, an
      unknown argument (named, with what the tool takes), the collection
      inside a `profile` object, a field of a later version, a mode that is not built,
      `waitSeconds` out of 0..600, a negative duration, `keepRunning` without a
      duration, a program that does not exist, a `sessionId` that is not this
      session's; each with its reason, no debug session and no stored session
      left behind. `profile_wait` with no collection answers `run: none` at once.
- [x] **A second waiting call is refused, and the first still answers**
      (`SecondWaitingCall_IsRefused_AndTheFirstStillAnswers`): with a
      `continue_and_wait` pending, `wait_until_stopped`, `step_over`,
      `continue_and_wait`, `profile_wait` and `launch_debuggee` are each
      refused naming the waiting call and its request id; tools that do not
      wait answer meanwhile; the pending call then answers with the end of the
      program, and a wait-class call is taken again. Negative control: the
      refusal removed -- the second call takes the slot (`wait_until_stopped
      was expected to be refused and answered: {"state":"exited"}`), which is
      what the released server did, leaving the first call unanswered.
- [x] **`pause_execution` while a call waits makes that call answer**
      (`Pause_WhileACallWaits_MakesThatCallAnswer`): it answers
      `pauseRequested` naming the waiting `profile_wait`, whose answer is
      `run: stopped` with a pause stop.

**Several programs, one session:**

- [x] **Two executables accumulate into one session, the second from another
      server process**
      (`TwoExecutables_AccumulateIntoOneSession_TheSecondFromAnotherServerProcess`,
      both bitnesses): after the first run the session lacks the unit only the
      second program links; the second run (`appendTo`, a new server process)
      goes into the same session and creates none; `runs=2`; more lines and
      more covered lines than the first program alone; the line both ran reads
      `2+`, each program's own routine of the shared unit `1+`, a line neither
      ran `0`; `profile_report` lists both runs with exit code 0 and
      `coverage_summary` by module both programs.
- [x] **Two server processes collect into one session at the same time**
      (`TwoServers_CollectIntoOneSessionAtTheSameTime`): while the first
      program is held at a breakpoint with its collection running, the second server runs the
      second program into the same session; the session then reads
      `state=collecting runs=2` (the first still collects) and `ready` once the
      first has ended; no line of either is lost. Negative control: a run that
      ends making the session ready whoever else collects -- `state=ready`
      while the first server still collects.
- [x] **What `appendTo` refuses** (`AppendTo_RefusedRequests_StartNothing`): an
      unknown session (through `profile_run` and through a launch's `profile`:
      no process, no session), `name` together with it; the session gains no
      run.
- [x] **A run that cannot start does not fail the session it was added to**
      (`AppendTo_ARunThatCannotStart_LeavesTheSessionReady`): a DLL under the
      name of a program, appended to a session with one good run. The call is
      refused ("Cannot start"), the session still reads `state=ready` with the
      lines it had, `profile_report` lists the run as `failed` and states no
      error for the session, and a third run is taken. Negative control: the
      failure written to the session as before -- `state=failed runs=2`.

**The reference:**

- [x] **The total grows by exactly the lines of the unit no program links**
      (`Reference_TheTotalGrowsByExactlyTheLinesOfTheUnitNoProgramLinks`, both
      bitnesses): the same session read without and with
      `CoverageAccumApp.exe` as its reference. Without: the header says "no
      reference" and the session does not hold `CoverageAccumUnlinked.pas`.
      With: that file has 9 lines on x64 and 8 on x86, none covered; the total
      is exactly that many lines larger; the covered lines and the lines of
      each of the three measured files are what they were; the reference holds
      as many lines as the session (`measuredOnlyLines` 0); the header names
      `CoverageAccumApp.exe`; the TOTAL row reads the percentage of the larger
      total; `coverage_uncovered` lists the unit's lines; `profile_report`
      describes the reference.
- [x] **A reference read before the first run fixes the scope of the runs**
      (`Reference_BeforeTheFirstRun_FixesTheScopeOfTheRuns`, both bitnesses):
      `coverage_reference` with `name` creates the session (lines of the
      project, the program's own source included, none covered); a run added
      with no scope of its own reports `scope: the source files of the
      reference`; the test program's own `.dpr` is not measured; the header
      names the reference. Negative control: a session with a reference
      keeping the scope of the launch -- the test program's source is measured
      and the session grows from 43 to 59 lines (x64), 40 to 56 (x86).
- [x] **`reference` on the collection, and what a reference refuses**
      (`Reference_OnTheCollection_AndRefusedRequests`): no binary, a missing
      file, a binary without debug information (alone and beside a usable one:
      nothing is added), `binaries` with `project`, `sessionId` with `name`, a
      malformed scope entry, no session to add it to, an unknown session, an
      archive; no session is stored by any of them, and a `profile_run` whose
      reference cannot be read starts no process. With `reference` on
      `profile_run` the units the test program does not link are lines with
      zero hits from the start.
- [x] **A scoped reference holds the lines outside routine ranges that the
      collector measures**
      (`Reference_HoldsTheLinesOutsideRoutineRanges_ThatTheCollectorMeasures`,
      both bitnesses): `ProfilerSample.exe` as its own reference, scoped by the
      source root; no line of the session is "found only in the measured
      modules", and the body of the anonymous method ran. Negative control:
      `TReferenceBinary.Select` leaving those records out -- on x64, "plus 4
      line(s) found only in the measured modules".

**Pause, resume, clear, snapshot:**

- [x] **Lines that run while paused are not recorded**
      (`PauseAndResume_LinesThatRunWhilePausedAreNotRecorded`, both bitnesses,
      with `profile_pause` at the entry stop and with `startPaused`): the first
      half of `ProfilerSample` runs paused -- no hit is added, more than 20
      probes are parked, `armed + parked + hits = probes`; `profile_resume`
      puts every parked probe back; the loop between two breakpoints runs
      recorded; the rest runs in a second pause in which the collection ends.
      The marks of the two pauses read `0` though the program ran them, the
      loop's read `N+`, and the body of `Ran` -- run while paused AND after the
      resume -- reads `N+`; the program computed what an undisturbed run
      computes. Negative controls: the resume not writing the parked probes
      back -- `line 112, which ran while paused and again after the resume,
      reads "0"`; a hit while paused recorded -- 129 hits while paused and the
      lines of both pauses `1+`.
- [x] **`profile_clear` forgets what ran and measures from then on**
      (`Clear_ForgetsWhatRan_AndMeasuresFromThenOn`, both bitnesses): at a stop
      in the middle, hits and covered lines go to 0 and every probe is armed
      again; the first line of the program reads `0` afterwards, a line behind
      the stop `N+`, and the body of `Ran` (before and after) `N+`; the program
      computed what an undisturbed run computes. Negative control: the fired
      probes not written back -- 511 of 640 armed after the clear (x64; 498 of
      625 on x86) and that body reads `0`.
- [x] **In an accumulated session a clear keeps the earlier runs**
      (`Clear_InAnAccumulatedSession_KeepsTheEarlierRuns`): the second program
      stopped behind its two routines of the shared unit; before the clear the
      line both programs ran reads `2+`; after it `1+` (the first run's), the
      second program's own routine `0`, the first program's still `1+`; what
      runs after the clear is recorded. Negative control: the clear forgetting
      every run -- `linesCovered` 0 and the first run's lines `0`.
- [x] **`profile_snapshot` writes the hits so far for another process to read**
      (`Snapshot_WritesTheHitsSoFar_ForAnotherProcessToRead`): `newlyRan` and
      the totals at a stop; a second snapshot adds nothing; another server
      process reads the same covered lines and sees the session `collecting`.
- [x] **The control tools in the wrong state**
      (`ControlTools_RefusedRequests_SayWhy`): pause, resume, clear and
      snapshot with no collection and after it ended; archive tools with no
      session; `startPaused` through `profile_start`, in which a collection
      paused from start to end records 0 lines of its scope.
- [x] **The map: a hit while paused is parked, not recorded, and written back**
      (`CodePatchTests.Map_AHitWhilePaused_IsParkedNotRecorded_AndWrittenBackAtTheResume`,
      no process): the byte goes back, no hit, the patch is listed as parked
      for its module, a late trap there is still "spent", a second arming
      request leaves it alone; the resume writes it and a hit counts again; a
      pause that ends without a resume gives the parked patch up without a
      write.
- [x] **The map: a clear forgets the hits and writes the fired patches back**
      (`CodePatchTests.Map_RearmFired_ForgetsTheHits_AndWritesTheFiredPatchesBack`,
      no process): and leaves a patch that was taken away, not fired, alone.

**Stored sessions, and the comparison of two:**

- [x] **Archive, rename, delete** (`Archive_Rename_Delete_OfStoredSessions`):
      the archive's database exists, a second one of the same name is refused,
      `profile_archives` is pinned line by line, the archive read through its
      path gives the session's own summary under `session=<id>@<name>`, an
      archive of an archive is refused; a rename answers the pinned JSON, the
      new name finds the session and the old one does not; a delete needs a
      session, refuses an unknown one and the one being collected, and removes
      the session with its archive, leaving the other session.
- [x] **`coverage_diff` lists what ran in one session only**
      (`CoverageDiff_ListsWhatRanInOneSessionOnly`): two sessions of two
      programs. The two session lines, the legend, the count line and the
      column header are pinned; the files only one program links say which
      session lacks them; in the shared unit each side lists its own routine
      and neither the line both ran nor a line neither ran; the reverse
      comparison swaps the columns; `filter` and `top` narrow it with a note; a
      session against its own archive differs nowhere; no `other`, the same
      session twice and an unknown session are refused.

Not covered: the lifecycle with runtime packages (a module that loads while
the collection is paused is armed and its hits are parked by the same code
path, and no test loads one then); `profile_run` with `project` or
`configFile` (the three launch sources share the builders the launch tools
use, whose own tests cover them); `coverage_reference` with `project` (it
needs DDK; the stub DDK of `LaunchProject_ViaStubDdk_...` reports no module);
a reference of several binaries; a reference whose sources are newer than the
binary through the MCP tool (`ProfileStoreTests` covers the store's notices);
`durationSeconds` elapsing while the debuggee is stopped; a pause across a
synthetic call (the map leaves a probe suspended for the call suspended, by
construction); an attach to a process whose threads are all suspended (the
break cannot be raised and the tool answers `running` after 30 s, as before);
a registration made while probes are parked (the map lists them for it:
`Map_AHitWhilePaused_...`; the timing that needs it -- a 32-bit module armed in
part while paused -- was met once, in a negative control, and is not forced by
a test).

## AM. One set of checking switches for the runner and both front ends (0.9.4)

The adapter was the only build compiled with range and overflow checking, and
most of the suite runs the engine inside `RunTests.exe`: a sum that wraps
passed here and raised `EIntOverflow` in a user's session. `RunTests.cfg` and
the new `MCPDebugger\DelphiDebuggerMcp.cfg` now ask for `-$R+ -$Q+` as the
adapter's `.cfg` does, so every test of every section runs the engine checked,
and the MCP end-to-end tests run a checked server. `RUNTESTS_TRACE_CHECKS=1`
(`CheckExceptionTrace.pas`) writes where each `EIntOverflow` / `ERangeError`
of the runner was raised, caught or not (`TRAPS.md`).

- [x] **The three builds ask for the same two switches, and the runner has
      them** (`RunnerAdapterAndMcpServer_AreBuiltWithRangeAndOverflowChecking`,
      `BugRegressionTests.pas`, `TCompilerSwitchTests`): `-$R+` and `-$Q+` in
      the three `.cfg`, the two properties in the adapter's `.dproj`, and
      `{$IFOPT}` in the test unit itself, which states no switch of its own.
      Control (`-$Q+` taken out of `RunTests.cfg`, runner rebuilt): "RunTests.cfg
      has no -$Q+".
- [x] **Every unit of the engine and of the front ends restores a checking
      switch to what it was**
      (`EngineAndFrontEnds_RestoreOverflowAndRangeCheckingToWhatTheyWere`):
      every `.pas` / `.dpr` / `.inc` / `.dpk` of `DebuggerCore\`,
      `MCPDebugger\` and `VisualStudioCodeDelphiDebugger\`, for `$Q` and `$R`
      and their long names. Below the `interface` line only the save form and
      the restore form are accepted, paired by name; above it a unit may state
      its mode. Not vacuous: more than 50 sources, more than 40 pairs. Control
      (a bare `{$Q-}` / `{$Q+}` pair put into `McpJson.pas`): both lines named.
- [x] **The check refuses what it exists to refuse**
      (`SwitchCheck_RefusesABarePairAndAnUnmatchedOne`,
      `SwitchCheck_AcceptsAHeaderPinAndASavedPair`): eleven spellings of a
      bare switch, a save never put back, a restore never saved, a pair inside
      a pair of the same name, a pair that saves `$Q` and restores `$R`, a
      bare switch beside a saved one, an include file (no header); and it
      accepts a header pin, a comment naming a directive, `{$R *.res}`,
      `{$REGION}` and the long names inside the two forms.
- [x] **An external `.tds` loads in a checked build**
      (`Tds_ResolvesFunctionAndLine`, `Tds_NameToRva_RoundTrips`,
      `TD32ReaderTests.pas`, unchanged): `SegOffsetToRva` adds the segment
      address to an offset stored ImageBase lower, a sum that carries out of
      32 bits on purpose. Under overflow checking it raised for every line and
      symbol, so the adapter logged "TDS load failed: Integer overflow --
      continuing with MAP" for every program built with `-VT`, and showed it
      without the locals and types the `.tds` holds. Control (the switch pair
      taken out of `SegOffsetToRva`): both tests end with "Integer overflow",
      as does `Td32_ExternalTds_SuppliesBothTables`, and
      `Tds_MainModule_LoadsExternalTds` fails with "the external .tds must be
      loaded as the main provider" -- the session-level symptom.
- [x] **The MAP of a module mapped below the main image has its publics**
      (`Publics_OfAModuleMappedBelowTheMainImage_AreIndexed`,
      `MapReaderTests.pas`, a synthetic MAP loaded with the shift of a module
      at `$3A000000` under a main image at `$60000000`): the routine listed
      after `SysInit.__ImageBase` resolves by name, at the shifted address,
      and that address has its routine name and its line. The public every
      Delphi MAP has at a negative offset (`0003:FFFC8000
      SysInit.__ImageBase`) plus a segment base that carries the wrapped
      shift overflowed in `SegmentRvaFromToken`; on the index thread, so
      nothing was reported, the thread ended, and no public of that MAP was
      ever published: no routine name and no name lookup from the MAP of such
      a module in the adapter. Found by the trace, not by a failing test
      (`BreakpointPlacementTests`, whose fixture has TD32 as well). Control
      (the switch pair taken out): "the public after SysInit.__ImageBase is
      not indexed".
- [x] **An exception in the pump is reported once and the session goes on**
      (`PumpGuarded_AStopHandlerThatRaises_IsReportedOnceAndTheSessionGoesOn`,
      `DebugSessionTests.pas`): a stop handler that raises `EIntOverflow` at
      two stops of `CTOR_BODY`; `PumpGuarded` returns False each time, the
      notice "internal error while handling a debug event (EIntOverflow:
      Integer overflow)" is in the debugger output once, the session is
      stopped at the breakpoint's line both times, resumes, and runs the
      program to its end. Control (`PumpGuarded` calling `Pump` with nothing
      round it, as the two front ends did): the test ends with "Integer
      overflow" -- the exception that ended the adapter's and the MCP
      server's loop.

Not covered: the two front ends' own calls of `PumpGuarded`, and the MCP
server's `AnswerPendingWait` (the deferred answer of a wait, now a tool error
when building the snapshot raises), are not run with a failure by any test --
nothing outside those processes can make their pump or their snapshot raise.
(A debug event whose handler raises, and an exception on a reader's index
thread: section AN.) The trace of check exceptions sees the runner
only, not the adapter or the server a test starts. The four scans
of token privileges in the test units indexed a `[0..0]` array past its bound
(compiled unchecked there now), the fake image of `SampleWalkTests` computed
the rel32 of a backward call as an unsigned difference, and the shard hash of
`RunTests.dpr` multiplies modulo 2^32: faults of the tests' own code, found by
the checked runner, not of the engine.

## AN. Traps of removed breakpoints, handlers that raise, index threads that raise

Three defects of the released engine (`DAP_DEBUGGER_ARCHITECTURE.md`,
"Breakpoints", "A trap that outlives its breakpoint"; "Main loop", "A handler
that raises" and the table of "Build switches, and where an exception goes").
Protocol-free tests in `CodePatchTests.pas` (sections 11 to 13) and
`MapReaderTests.pas`, one through the MCP server in `McpE2ETests.pas`; both
bitnesses throughout. The fixture is `ProfilerSample` (`-hot`, `-raisecaught`,
`-steprace`, `-pkgloadeval`, `-spin`), unchanged. The failing handlers come from
a test hook (`TWinDebugger.DebugEventHookForTests`), called with every event
the main loop and the pump of a synthetic call read; it raises
`EIntOverflow`, as a handler of a checked build does.

- [x] **A source breakpoint removed at its stop, with other threads' traps on
      it queued, then continued: the program runs on and ends normally at the
      detach** (`SourceBreakpointRemovedAtItsStop_TrapsQueuedOnIt_AreRewound`):
      attached to `-hot` (four threads spinning through `PS_HOT_LINE`), the
      breakpoint set while they spin, removed at its stop (`SetBreakpoints`
      with no line: `ClearBreakpointsByFile`), continued for a second, then
      detached. Three attempts per bitness; at least one late trap must be
      recognised per bitness (`IEventLoopStats.LateBreakpointTraps`), the
      program must not end while continued and must end with exit code 0.
      Control (the late-trap test of `HandleException` switched off): x64 died
      with exit code 1 in 3 attempts of 3; x86 survived each time and failed on
      "no trap that arrived after the breakpoint had gone was recognised".
- [x] **The same for an address breakpoint**
      (`AddressBreakpointRemovedAtItsStop_TrapsQueuedOnIt_AreRewound`,
      `SetAddressBreakpoint` / `RemoveAddressBreakpoint`:
      `ClearAddressBreakpointsByModule`). Control (the same): x64 3 of 3 exit
      code 1, x86 nothing recognised.
- [x] **The same removed at its stop and detached from there**
      (`BreakpointRemovedAtItsStop_ThenDetached_TrapsQueuedOnIt_AreRewound`):
      the drain of the detach finds the queued traps by the tombstone.
      Control (the tombstone taken out of `ThreadsBehindARestoredByte` and of
      the drain): 3 attempts of 3 died on BOTH bitnesses (x64 exit code 1; x86
      255, 1 and 217) -- a trap the detach completes as "not handled" is not
      survived on WOW64 either.
- [x] **The report's scenario over MCP**
      (`Attach_BreakpointRemovedWhileOtherThreadsTrapOnIt_TheProgramRunsOn`,
      `TMcpAttachTests`): `attach_to_process`, `continue_and_wait` (2.5 s),
      `set_breakpoint` on `PS_HOT_LINE`, `wait_until_stopped`,
      `remove_all_breakpoints`, `continue_and_wait` (must answer `running`),
      `detach_debugger`, exit code 0; three attempts per bitness. Control (as
      above, server rebuilt): x64 3 attempts of 3 (`{"state":"exited"}` twice,
      an access violation stop in `_UStrArrayClr` once; exit code 1 each time).
      On x86 this test cannot fail (the program survives a stale trap); the
      protocol-free tests cover x86 through the counter.
- [x] **Handlers that raise before continuing: every event is continued with
      the status safe for its kind, and the program runs to its end**
      (`EventHandlersThatRaise_TheEventsAreContinued_AndTheProgramRunsToItsEnd`):
      `-raisecaught`, launched with no exception filter; the first module
      load, thread start, thread exit, debug string, module unload, Delphi
      exception and process exit each get a handler that fails (at least the
      load, the exception and the exit must occur). The program must end with
      exit code 0 (its exception caught by its own handler), the exit be
      reported, `PumpGuarded` report each failure, the engine count one
      continuation per failure, and the notice "the debug event was continued"
      come once. Controls: no continuation (`ContinueEventAfterAFailedHandler`
      not called): both bitnesses still running after 30 s, stuck at the first
      failure (the load of `ntdll`); every event continued with `DBG_CONTINUE`
      and nothing put right: x64 exit code 3 (the raise returned like a call),
      x86 still running after 30 s.
- [x] **A breakpoint hit and the single step that re-arms it, each with a
      handler that raises: the instruction runs once and the breakpoint still
      stops**
      (`BreakpointAndReArmHandlersThatRaise_TheInstructionRunsOnce_AndTheBreakpointStillStops`):
      `-steprace`, a breakpoint on `PS_SR_TICK` (twenty passes, the program
      checks its sum: exit code 3 when wrong). The first hit's handler fails
      before it has touched anything (thread one byte in, `$CC` in place): the
      second pass must stop; at its continue the re-arm step's handler fails:
      the third pass must stop; then the program must end with exit code 0.
      Controls: no continuation: both bitnesses still running, no stop; status
      only (`DBG_CONTINUE`, no thread put right): x64 exit code 3 (resumed one
      byte into the instruction), x86 never stopped again.
- [x] **Inside the pump of a synthetic call, a handler that raises: the call
      completes and the program runs to its end**
      (`CallPumpHandlerThatRaises_TheCallCompletes_AndTheProgramRunsToItsEnd`):
      at `PS_PKGLOAD_BEFORE` of `-pkgloadeval`, `LoadPackageForEval()`
      evaluated, the first load event inside the call gets a failing handler.
      The evaluation must answer 11, the engine count one continuation, the
      notice "while a function of the program ran for the debugger" come once,
      and the program end normally. Control (the pump's guard re-raising): the
      exception leaves the evaluation and the test errors with it, the event
      left outstanding with the calling thread inside the call.
- [x] **A MAP whose index thread raises says so, and nobody waits for it**
      (`IndexThreadThatRaises_SaysSo_AndNobodyWaitsForTheIndex`,
      `MapReaderTests.pas`): a synthetic MAP with one detailed-map row at
      offset `$FFFFFFFFFFFFFFF0` (it carries when added to the segment's
      address: `EIntOverflow` on the index thread). `BackgroundIndexFailure`
      must name the file and the exception, the index must not be pending,
      twenty name lookups must take under 250 ms (each waited 50 ms for
      publics that would never come) and the line-record enumeration must
      answer at once, incomplete. The same MAP without the row: no failure.
      Control (the catch at the top of the thread re-raising): "the reader
      does not say so".
- [x] **The session tells the user once, and debugs on**
      (`MapWhoseIndexThreadRaises_IsToldOnce_AndTheSessionDebugsOn`): the
      fixture's own MAP with that row inserted, launched `-spin 10`, stopped at
      entry and pumped 800 ms, then run to its end: exactly one notice "The
      index of ProfilerSample.map could not be built (EIntOverflow: ...)", and
      the program ends normally; with the sound MAP, none. Control (as above):
      "told 0 time(s)" on both bitnesses.

Not covered: the late-trap test inside the pump of a synthetic call (an
evaluation at a stop while traps of a breakpoint removed at that stop are
queued) and a one-shot of a step spent while another thread's trap on it was
queued are guarded by the same rule, not provoked by a test. A resume command
that raises half-way is guarded, not provoked (nothing can make it raise from
outside). The failure path of the RSM reader's index thread and of the
prefetcher's worker loop are written like the MAP's and are not provoked: no
input making them raise is known. The purge of tombstones at a module's unload
cannot be observed: a trap on an unloaded mapping cannot arrive.

## AO. Instruction relocation (PROFILER_COVERAGE_PLAN.md increment 9)

`DebuggerTests\InsnRelocatorTests.pas` (fixture `TInsnRelocatorTests`), static:
no process is started. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`,
"Instruction relocation". The decoder is the oracle: every copy is checked by
`InsnRelocatorCheck.CheckRelocationEverywhere`, which emits it at both ends of
the range the relocator reports, at a near address and at ordinary ones,
decodes each copy at its new address and compares it with the original
decoded at the old one (text with absolute addresses, branch and memory
targets, kind, the bytes that have no reason to differ, the continuation, the
exits, the positions, the reach of the patch site); then asks for the two
addresses one step outside the range, which must be refused, and forces a
copy there, which must FAIL the same comparison (the range is exact, not
merely safe). No copy is compared with bytes or addresses written by hand;
what is written by hand is the input run and the rule (or refusal) it must
get. The same check, over whole large binaries, is `DevTools\RelocationSweep`.

- [x] **The differential over the fixtures, x64**
      (`Differential_X64Fixtures_EveryCopyIsTheOriginal`): `AnalysisSample.exe`,
      `TestTarget.exe`, `TestPackage.bpl`; every proven instruction of every
      routine with a line record (and of the `.pdata`-only functions) as a run
      of one, every call again as the trampoline of a retargeted call, and the
      run a five-byte patch would displace at every confirmed line record. No
      failure; not vacuous: more than 50 000 copies, 10 000 copies forced out
      of range and caught, 1 000 line runs, 1 000 calls as jumps, and at least
      one instruction of each rule the compiler's code has (verbatim,
      RIP-relative, rel32 branch, widened `jmp`, widened `jcc`). 0.3 s.
- [x] **The same, x86** (`Differential_X86Fixtures_EveryCopyIsTheOriginal`),
      without the RIP-relative rule.
- [x] **Each re-encoding**, on both bitnesses where it exists, at a 64-bit DLL
      address, at the default dcc64 image base (the range cut at zero), at a
      32-bit image address and at the top of the 4 GB space (targets that
      wrap): byte for byte (`Verbatim_IsCopiedByteForByte`: stack frame
      instructions, `ret n`, `jmp reg`, `ud2`, `hlt`, string instructions,
      `mov r64, imm64`, absolute memory operands, x86 jump tables, `fs:`
      access, a far jump); RIP-relative
      (`RipRelative_X64_GetsANewDisplacementToTheSameAddress`: an immediate
      behind the displacement, a mandatory `66` prefix, VEX, `lock`, `jmp
      [rip+X]`, targets at both ends of the displacement's reach); rel32
      branches (`BranchRel32_GetsANewRel32ToTheSameTarget`, a branch hint, both
      ends of the reach, a wrap at 4 GB); `jmp rel8` and every `jcc rel8`
      widened (`JmpRel8_IsWidenedToRel32`,
      `JccRel8_IsWidenedToRel32_EveryCondition`: REX, branch hints, `bnd`, a
      short jump that wraps at 4 GB); `loop`, `loope`, `loopne`,
      `jrcxz`/`jecxz` expanded (`LoopAndJrcxz_AreExpandedOverTwoJumps`, and the
      positions inside the expansion flagged as past the branch); a call asked
      for as a jump (`Call_AskedForAsAJump_JumpsToTheSameDestination`: direct,
      `call [rip+X]`, through a register, `r12` as a base, a scaled index; the
      site jump is the call itself and the position pops the pushed return
      address); the continuation exactly when control falls through
      (`Continuation_IsAppendedExactlyWhenControlFallsThrough`); runs mixing
      the rules, and a branch back to the first byte of the run, which is kept
      (`MixedRuns_EveryInstructionKeepsItsMeaning`).
- [x] **Each refusal** (`Refused_*`): the decoder not loaded; an empty run;
      bytes that are not whole instructions; a call (default policy); a call
      as a jump that is not the whole run, a far call, an operand read through
      the stack pointer; `int3`, `int n`, `int1`, `into`; a branch strictly into
      the run (and into its own bytes); a RIP-relative or absolute operand on
      the run, an address-sized immediate strictly inside it; an operand-size
      prefix on a branch or call; an address-size prefix on a RIP-relative
      operand or a branch; `xbegin`; no address in reach of every target (a far
      `jcc`, a short `jcc` that grows, a far operand: the gap shrinks in the
      copy), an operand that reaches its address only by wrapping under zero,
      an address outside the range (`Emit` and `RelocateInstructions`), an
      address 8 GB from the site. Each refused relocation holds no copy and
      emits none.
- [x] **The range** (`Range_IsExact_AndReachesThePatchSite`): within reach of
      the patch jump that ends five bytes after the site, exact at both ends,
      bounded below by the site when the continuation is the only field, cut at
      zero at a low image base, the whole 4 GB space less the copy on x86;
      (`Range_Arithmetic_ShiftedIntersectAndNegativeOffsets`) a field in front
      of the copy, a shifted range cut at either end or emptied, an
      intersection, a 32-bit rel32 reaching everything.
- [x] **Negative controls** (`NegativeControl_EveryReencodingRuleBroken_IsCaught`):
      each `TRelocMutation` -- a verbatim byte altered, a RIP displacement and a
      rel32 computed from the start of the instruction, a widened `jmp`
      computed for the short length, a widened `jcc` with the opposite
      condition, an expansion whose first branch lands on the skip, a call as
      a jump that stays a call (direct) or becomes a far jump (indirect), a
      continuation to the last byte of the run, `Emit` accepting an address
      outside the range -- makes the check fail on the synthetic runs of its
      rule and pass without it; and the differential over the sample of each
      bitness catches every rule that sample exercises (8 of 9 on x64: no
      `loop`; 7 of 9 on x86: no RIP-relative operand either). The same
      mutations on `TestTarget.exe` with `RelocationSweep -mutation` are listed
      in `DevTools\README.md`.

Not covered by the suite: the large real binaries (`RelocationSweep`, run by
hand: `DevTools\README.md` has the numbers); a copy EXECUTED in a trampoline,
which is increment 10's equivalence test -- the oracle here is the decoder, so
an instruction whose meaning depends on its address in a way the decoder's
text does not show would pass; none is known in user-mode code besides the
ones refused (the traps) and `call`, which is never copied.

## AP. Counting probes: trampolines in the engine (PROFILER_COVERAGE_PLAN.md increment 10)

`DebuggerTests\CountingProbeTests.pas` (fixture `TCountingProbeTests`),
protocol-free: every test drives `TDebugSession`. Fixture
`DebuggerTests\TestTarget\CountingSample.dpr` (both bitnesses; it loads
`TestPackage.bpl` twice). Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`,
"Counting probes". The program keeps its own counters (`Tick(n)` alone on its
line) and a digest of what it computed, writes both with an in-process stack
trace (`RtlCaptureStackBackTrace` plus the call-site test JCL applies), and
every dynamic test compares that with an undebugged run. Every test but the
rule 6 one runs on both bitnesses and collects its failures. Each hook's
negative control was run by reverting it (results in the last column of the
hooks table of the architecture section).

- [x] **The forms the analysis chooses**
      (`Forms_OfTheFixture_EveryFormIsChosen_AndRule6ShowsInTheChoice`), from
      the file, nothing run: retargeted call and jump on both bitnesses, the
      call form on x64 only; with rule 6 switched off the call form disappears
      and the jumps take its sites.
- [x] **Equivalence** (`Equivalence_ACountingProbeOnEveryLine_TheProgramComputesTheSame`):
      a counting probe on every confirmed line of the executable and of the
      package. Same digest, stack trace digest, frames and valid call sites,
      package result and counters as alone, exit code 0; every form installed,
      none refused; the probe count of every `Tick(n)` line whose records all
      carry a probe equals the program's counter (at least 20 lines compared);
      exactly one fault sent back (the read through nil that a jump displaces
      in `NilRead`); the package armed in both mappings and counted across its
      unload (a line counted twice). Covers loops, `case`, nested routines,
      recursion, exceptions raised below a call that ends a line and a routine
      (on x64 through frames whose return address is in a probed window: rule
      6), `finally` run plainly and by an exception, a procedure variable (a
      retargeted call through memory), four threads, module unload and reload,
      and the program's own stack tracer.
- [x] **Rule 6 is load-bearing, x64**
      (`Rule6_JumpsWhereTheUnwinderReads_TheExceptionsReachNoHandler`): with
      jumps allowed in the windows of return addresses the program does not
      end as it ends alone.
- [x] **Payload faults** (`FaultRedirect_PayloadsThatFault_AreSentBackToTheirSites`):
      the counters made inaccessible, every payload faults at its first run;
      more than 100 faults sent back, the program computes the same.
- [x] **Breakpoints on a site of each form, in both orders**
      (`Breakpoint_OnASiteOfEachForm_InBothOrders_StopsAndTheProgramComputesTheSame`):
      an address breakpoint on a retargeted call, a jump and (x64) a call-form
      site whose line runs at least twice, planted after the site and before
      it (then the site is installed under it); it stops at the site, is
      removed, the program computes the same and the line's count is
      unchanged.
- [x] **A breakpoint inside a span** (`Breakpoint_InsideASpan_TakesTheSiteAwayAndStops`):
      on the second instruction a jump displaces; the site is taken away and
      the breakpoint stops.
- [x] **Steps across sites** (`Steps_AcrossCountingSites_LandWhereTheyLandWithoutThem`):
      twelve steps over and twelve steps into from the first statement of
      `Nested` (a breakpoint on a jump site), with and without probes: the
      same lines.
- [x] **Instruction steps refused** (`InstructionStep_WhileCountingSitesAreInstalled_IsRefusedWithTheReason`):
      accepted before the request, refused after it with "counting probes" in
      the reason.
- [x] **A thread inside a payload** (`ThreadInsideAPayload_IsShownAtItsSite_AndAnEvaluationThereWorks`):
      stopped on a jump site, the thread is put one instruction into the
      payload (flags pushed): the address maps to the site with the push
      added, frame 0 is the site and the stack is the stack at the site, an
      evaluation that calls a routine of the program (`Twice(21)`) runs on
      that thread, and the program computes the same.
- [x] **Detach** (`Detach_WithCountingSites_TheProgramRunsOnAndComputesTheSame`):
      attached with killOnDetach false, refused without the acceptance;
      accepted, detached before the second half: the program computes what
      it computes alone and a site holds the program's bytes again.
- [x] **Readers and memory writes** (`MemoryWrite_OverASpan_TakesTheSiteAwayFirst`):
      `ReadCodeMemoryAt` and `ReadProcessMemoryAt` show the file's bytes at an
      installed jump site; a write of the program's byte into the span takes
      the site away first and the target holds the program's bytes.
- [x] **Inert without a request** (`WithoutCountingProbes_NothingIsAllocatedAndNothingMapped`):
      a whole run, no pool reserved, nothing installed, no address mapped.
- [ ] Not tested: a data breakpoint reported from inside a trampoline (the
      mapping is in place, no fixture writes a watched cell from a displaced
      instruction); a fault of another thread in a trampoline while a
      synthetic call runs; the sampler's `PcMapper` (no sampler is wired to a
      session yet); the call form refused under hardware shadow stacks.

## AQ. The landing of a step that starts on a breakpoint

`DebuggerTests\StepLandingTests.pas` (fixture `TStepLandingTests`),
protocol-free: every test drives `TDebugSession`. Fixture
`DebuggerTests\TestTarget\StepLandingSample.dpr` (both bitnesses; `-threads`
for the thread scenario), which checks what it computed and exits with 3 when
an instruction ran twice or not at all. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Persistent breakpoint re-arming": the
breakpoint's re-arm single step runs the first instruction of the step, and
its landing is judged like any other single step's. Every scenario runs on
both bitnesses, plain and with a counting probe on every line of the
executable, and every landing is checked at the START of a line record, not
only on its line. The shape each scenario needs (a line of one instruction, a
line of several, a line that starts with a direct call, x86 `Outer` starting
with a call) is checked from the file first. The breakpoint stays set while
the steps run.

Negative controls, run by reverting each piece: the whole engine change (the
unfixed `WinDebuggerBase.pas`): the tests marked (1) fail; the old trampoline
rule put back on top of the fix: the probed legs of the one-instruction, call
line (x86) and loop tests fail, and `Steps_AcrossCountingSites_...` too (x64
172 174 against 172 173 174); the
step-over-by-return-address guard removed: (3) fails; the other-thread guard
kept on the re-arm path only: (4) fails, 3 runs of 3.

- [x] **One instruction, step into** (1)
      (`StepInto_FromABreakpointOnALineOfOneInstruction_LandsOnTheNextLine`):
      from `ONE_A`, two steps land on `ONE_B` and `ONE_C`. Unfixed: `ONE_C`
      and `MANY`, the next line skipped.
- [x] **A line that starts with a call, step into** (1)
      (`StepInto_FromABreakpointOnALineThatStartsWithACall_LandsOnTheCalleesFirstLine`):
      from `CALL_LINE` (`call Outer`) the step lands where the same step into
      lands without a breakpoint on the line (reached by a step over): in
      `Outer`, at the same address, on `OUTER_FIRST` on both bitnesses (the
      x86 reference was `OUTER_SECOND` until the entry rule, section AR).
      Unfixed, x86: in `Inner`, one call level too deep.
- [x] **Several instructions, step into**
      (`StepInto_FromABreakpointOnALineOfSeveralInstructions_LandsOnTheNextLine`):
      from `MANY` to `AFTER_MANY`. A control: it landed there unfixed too.
- [x] **The same three, step over**
      (`StepOver_FromABreakpointOnEachOfTheThreeLines_LandsOnTheNextLine`):
      `ONE_B` then `ONE_C`, `AFTER_CALL`, `AFTER_MANY`. Controls.
- [x] **Step over from a breakpoint on an import thunk** (1) (3)
      (`StepOver_FromABreakpointOnAnImportThunk_LandsInTheCaller`): the thunk
      found from the call at `THUNK_CALL` (`E8` to `FF 25`), an address
      breakpoint on it; the step over (by return address) lands at the start
      of `THUNK_AFTER` in `CallThroughAThunk`. Unfixed: one instruction later,
      in `kernel32!GetCurrentThreadId`.
- [x] **Step out from a breakpoint** (`StepOut_FromABreakpoint_LandsInTheCaller`):
      from `ONE_A`, in `Scenarios` on the line after the call. A control.
- [x] **A first instruction that faults**
      (`Steps_FromABreakpointOnALineWhoseFirstInstructionFaults_StopOnTheFault`):
      access violations shown; a step into from the first pass and a step over
      from the second each stop on the exception at the breakpoint's address,
      the breakpoint stops the second pass, the program ends with 0.
- [x] **A loop** (1) (`StepInto_FromABreakpointInsideALoop_LandsOnTheNextLineOnEveryPass`):
      three passes, each a breakpoint stop on `LOOP_ONE` and a step into that
      lands at the start of `LOOP_NEXT`. Unfixed: one instruction into
      `LOOP_NEXT` plain, on the line after it with probes.
- [x] **Threads** (1) (4)
      (`StepInto_FromABreakpointOtherThreadsRunThrough_LandsOnTheSteppedThread`):
      three threads in a tight loop through the breakpoint, step isolation
      off; twelve rounds per binary and probes setting, each a step into from
      the breakpoint (to `SPIN_NEXT`) and one more (to `SPIN_CALL`) on the
      stopped thread. Each lands on that thread at the start of its line, or
      is cut short by another thread's breakpoint stop on `SPIN_ONE`; the next
      round then steps that thread while the first still owes its re-arm or
      carries its trap flag. A race by nature: most rounds of every run
      measured were cut short; the test asks for at least one cut short and
      one landed. Without the guard on every single step: stops on the wrong
      thread.
- [x] A step from a breakpoint on a `rep` instruction, and a step over whose
      callee meets a breakpoint that does not stop: section AR.

## AR. The record at a routine's entry, a step over and breakpoints that do not stop, a breakpoint's byte

Two units, both protocol-free (every test drives `TDebugSession`), both
bitnesses, every test collecting its failures. Mechanisms in
`DAP_DEBUGGER_ARCHITECTURE.md`: "Breakpoints", "The record at a routine's
entry"; "Stepping" (`smOver`, a range step running to its resume breakpoint, a
`rep` instruction); "Persistent breakpoint re-arming" (the other threads held,
a breakpoint on a `rep` instruction).

`DebuggerTests\StepLandingTests.pas` (fixture `StepLandingSample.dpr`, the
routines of `EntryRecords`: `EntryFrameless` without a preamble on either
bitness, `EntryFramed` with a frame, `EntryLeafWithParameter` an x64 leaf that
spills its parameter, `EntryManaged` with an implicit try, the nested
`NestedPlain` / `NestedUsingParent`, and `EntryLoopFirst` whose `begin` holds
only the jump to a loop's test). Every landing is checked at the start of a
line record; the first three run plain and with a counting probe on every line.

- [x] **A breakpoint on the first statement at a routine's entry** (1)
      (`Breakpoint_OnTheFirstStatementOfARoutineWithoutAPreamble_StopsOnIt`):
      on `ENTRY_FL_FIRST` it stops there, at the routine's entry; on the
      `begin` of the five routines with a preamble it stops on their first
      statement (controls). Unfixed: on `ENTRY_FL_SECOND`, both bitnesses.
- [x] **A step into such a routine** (1)
      (`StepInto_ARoutineWithoutAPreamble_LandsOnItsFirstStatement`): from a
      breakpoint on each call of `EntryRecords`; `EntryFrameless` lands on its
      first statement at its entry, the others on their first statement after
      the preamble, `EntryLoopFirst` at its entry (x86 on its `begin`, x64 on its
      `while`). Unfixed: `ENTRY_FL_SECOND`; into `EntryLoopFirst` the step ran
      to the loop's body, which never runs, and did not stop.
- [x] **The same breakpoints set before the launch**
      (`Breakpoint_SetBeforeTheLaunch_OnAFirstStatementAtTheEntry_StopsOnIt`).
      Unfixed (the entry rule off): `ENTRY_FL_SECOND`. With only the startup
      rebind off it passes: the session posts the specs again at every module
      load before the startup break (`TRAPS.md`), so the rebind is guarded, not
      proven.
- [x] **A step over a call whose callee meets a breakpoint that does not
      stop** (2)
      (`StepOver_ACallWhoseCalleeMeetsABreakpointThatDoesNotStop_LandsOnTheNextLine`):
      from `CALL_LINE`, a logpoint, then a false condition, on `INNER_BODY`;
      lands at the start of `AFTER_CALL`. Unfixed: inside `Outer` (line 103),
      both bitnesses.
- [x] **A step over whose return address carries such a breakpoint** (2)
      (`StepOver_ToAReturnAddressThatCarriesABreakpointThatDoesNotStop_LandsThere`):
      a logpoint, then a false condition, on `AFTER_CALL` (the resume address);
      lands at its start. With the run-to-resume rule but without the resume
      landing on a breakpoint: no stop at all; with neither: on the line after
      `AFTER_CALL`.
- [x] **The x86 reference of** `StepInto_FromABreakpointOnALineThatStartsWithACall_...`
      (section AQ) is now `OUTER_FIRST`: unfixed (1), `OUTER_SECOND`.

`DebuggerTests\BreakpointByteTests.pas` (fixture `BreakpointByteSample.dpr`:
`-threads`, two noisy threads and a witness through `Pass`; `-rep`, a
`rep movsb` over 64 KB on a line of its own, six calls; the program checks its
arithmetic and exits with 3 when a value is wrong).

- [x] **Threads through one conditional breakpoint** (4)
      (`ConditionalBreakpoint_PassedByThreadsInATightLoop_StopsEveryPassOfTheWitness`):
      condition `Who = 3` on `PASS_LINE`; the witness stops eight times in eight
      passes, every stop is the witness (`Who` evaluated at the stop), the
      program ends with 0. Without the hold: 5 and 4 stops of 8.
- [x] **A breakpoint on a `rep` instruction** (3)
      (`Breakpoint_OnARepInstruction_StopsOncePerExecution`): six stops in six
      calls, at one address, a rep instruction. Unfixed: more than ten stops in
      the first call (the loop stops counting at eleven).
- [x] **Steps from it** (3)
      (`Steps_FromABreakpointOnARepInstruction_CompleteTheInstruction`): a step
      over, a step into, an instruction step into and an instruction step over,
      one per call; each lands on `REP_AFTER` at the address after the
      instruction. Unfixed: each stops on the rep again, as a breakpoint.
- [x] **A step into from the line of a rep** (3)
      (`StepInto_FromTheLineOfARepInstruction_CompletesTheInstruction`): no
      breakpoint on it; a step into from `REP_BEFORE` lands on the rep line,
      a step into (then, on the next call, a step over: the control) lands
      after the instruction. Unfixed: the step into stopped on the rep line, in
      the middle of the instruction, after 10 000 iterations.

Negative controls, run by reverting each piece and rebuilding the runner:
(1) the entry rule (`EntryRecordKind` always a preamble); (2) the
run-to-resume rule, the resume landing on a breakpoint, and both; (3) the rep
run in the re-arm and in `KeepSingleStepping`; (4) the hold
(`RearmHoldIsNeeded` always False). Each test fails as stated above, on both
bitnesses; the unaffected tests of the two units stay green.

## AS. The re-arm hold's owners, the end of a run past a `rep`, a call at a pause

Defects of the hold and of the `rep` runs (`DAP_DEBUGGER_ARCHITECTURE.md`,
"Persistent breakpoint re-arming": "The other threads are held while the byte
is away", "What the run's end can meet", "Inside a synthetic call"; "Synthetic
remote call", step 4). `DebuggerTests\BreakpointByteTests.pas`, fixture
`BreakpointByteSample.dpr` with three new modes: `-repcall L` (a worker runs the
`rep movsb` of `REP_LINE` over 16 MB, 200 rounds, each started by the main
thread, which spins in user code; L = 1 adds a looper that runs the `rep` of
`LOOP_REP`, a routine of its own, over 1 MB without pause; `ProbeDelay(Ms)` for
the evaluation), `-suspend` (a worker passes
`SUSPEND_LINE` three times while the main thread calls `ResumeThread` on it every
5 ms), `-condcall` (the main thread passes `COND_LINE` three times;
`WaitForPartner` needs the partner thread within 2 s). The engine's counts come
from `IBreakpointHoldTarget` (watchdog releases, owners left behind and
completed, owners kept with their single step on its way, owners found
suspended, runs ended inside calls). Both bitnesses,
every test collecting its failures.

- [x] **A run past a `rep` that ends inside a call** (1)
      (`Evaluation_WhileAThreadRunsPastARepBreakpoint_EndsTheRunInTheCall`): a
      breakpoint that never stops (hit condition) on `REP_LINE` and on
      `LOOP_REP`; a pause, repeated
      until the worker stands on the rep and the main thread in the program's
      code; `ProbeDelay(300)` evaluated on the main thread. The call returns 300,
      at least one run ends inside it, the looper's passes through the rep cost
      one single step each, the program ends with 0, and no owner is left behind
      and no watchdog release happens over the whole run.
- [x] **An owner left behind is completed at the next continue** (2)
      (`Continue_AfterARunEndSkippedInACall_CompletesTheOwnerLeftBehind`): the
      same without the looper, with the pump made to skip the run's end as it
      did before (seam `LeaveRunEndsInCalls`); at least one owner is found gone
      and completed, no watchdog release, the program ends with 0.
- [x] **An owner suspended by another party** (3)
      (`Continue_WithTheOwnerSuspendedByTheProgram_HoldsNobodyForIt`): stop on
      `SUSPEND_LINE`, the test suspends the worker through a handle of its own
      (what the program's `SuspendThread` or a crash reporter's snapshot does),
      continue: three stops, the program ends with 0, the owner is found
      suspended, no watchdog release.
- [x] **The watchdog** (4)
      (`Continue_WithASuspendedOwnerTheHoldCannotSee_IsReleasedByTheWatchdog`):
      the same with the suspend count hidden (seam `IgnoreSuspendCount`): three
      stops, exit 0, at least one watchdog release.
- [x] **A step from a `rep` to a breakpoint that does not stop** (5)
      (`Steps_FromARepToABreakpointThatDoesNotStop_LandAfterTheInstruction`): a
      breakpoint that never stops on `REP_AFTER`; a step into and a step over
      from the rep line reached by a step, then a step over and a step into
      from a breakpoint on the rep: each lands on `REP_AFTER` at the address
      after the instruction.
- [x] **An instruction step from the middle of a run** (6)
      (`InstructionStep_FromTheMiddleOfARepRunPast_Lands`): a breakpoint that
      never stops on the rep, a data breakpoint on byte 32768 of `GRepDst` (a
      literal address from `@GRepDst`: the debug info types the array as one
      `Byte`, so an index of it does not evaluate): the stop is
      in the middle of the rep (data breakpoint, `REP_LINE`); an instruction step
      into, then (next call) over, lands on `REP_AFTER` after the instruction.
- [x] **A condition that calls a function needing another thread** (7)
      (`ConditionCall_NeedingAnotherThread_IsNotHeld`): condition
      `WaitForPartner() = 1` on `COND_LINE`: three stops in three passes, exit 0.
- [x] **`test dl, dl` at a routine's entry** (8)
      (`X86DecodeTests.FlagTestAtTheEntry_IsAPreambleOnlyBeforeTheAllocation`):
      bytes of Hydra2SingleEXE: x86 constructors (`TObject.Create`,
      `TSysControl.Create`) are a preamble; x86 and x64 setters
      (`TGraphic.SetModified`, `TCustomCheckBox.SetChecked`,
      `TStrings.SetWriteBOM`, `TDragObject.GetDragCursor`) are not.

- [x] **A step abandoned at the end of its run** (9)
      (`StepHandlerThatRaises_AtTheEndOfARunPast_LeavesNoOneShot`): a step into
      from the rep line runs past it; the handler of the one-shot's hit at the
      next instruction raises (`DebugEventHookForTests`); the program runs to its
      end (exit 0) and that address traps exactly once.
- [x] **An owner whose single step is still on its way keeps its re-arm** (10)
      (`Continue_WithAnOwnersSingleStepStillOnItsWay_KeepsItsReArm`): `-threads`
      with a breakpoint that never stops (hit condition) on `PASS_LINE`, run to
      the end: an owner found past its instruction with no event of its thread
      read since it stood on it is kept (1 215 to 3 365 times per bitness and
      run, `RearmStepsFoundOnTheirWay`), none is completed early, no watchdog
      release, exit 0. The cause of `Detach_AtAPauseStop_...` failing now and
      then (section on code patches).

Negative controls, run by switching each piece off and rebuilding the runner
(both bitnesses fail every time; the tests are deterministic once the case is
built, and (1) and (2) repeat the pause until it is):
(1) the pump's own `rep` handling off: 20 936 (x86) and 25 586 (x64) single
steps inside the call for 21 and 12 passes of the looper (measured while the
looper still ran the worker's `rep`); the pump's handling of
a run's end off (seam): no run ends in the call, an owner is left behind;
(2) the continue-time check of owners that left off: the watchdog has to
release the hold, nobody is completed; (3) the suspend count ignored, and the
watchdog off (with it on, (4) shows it rescuing the case after 250 ms, which
(3) counts as a failure): one stop of three, the program still running -- the
hang; (4) the watchdog off: the same hang;
(5) the run's end not taken as the step's landing: every step lands at the
next instruction but one, on the line after `REP_AFTER`; (6) the step target
not checked at the run's end: no stop, the program runs to its end; (7) the call
counted as in flight after its first continue: no stop in three passes;
(8) the old `test dl, dl` rule: `TGraphic.SetModified` taken for a preamble;
(9) the run kept when the step is abandoned: two traps;
(10) an owner past its instruction taken for gone whatever was read since (the
verdict up to `148d050`): 852 to 2 755 re-arms completed early per bitness and
run, 5 runs of 5 fail.
Not built: two runs past one `rep` meeting at its end (`KNOWN_UNKNOWNS.md`).
Found while building (1): every evaluation at a pause failed after the 8 s
watchdog (the stop's event continued under the reported thread's id;
`TRAPS.md`); fixed, and (1) and (2) are its tests. Found by the threads test of
section AR, one run in eight: an owner one byte past its address taken for
gone counted its queued trap as a new hit (`TRAPS.md`); twelve runs of eight
passes stop exactly eight times since. Found by section AF's
`ParkedOnAProbeAnotherThreadGaveBack_...`, which suspends the owner itself to
stage its race: the byte parked for a suspended owner was planted over a
probe's and took it from the probe; a probe's `$CC` is now left to the probe.
## AT. Coverage stage 2: counts, the `$CC`-entered form, the review of increment 10 (PROFILER_COVERAGE_PLAN.md increment 11)

`DebuggerTests\CountingPatchTableTests.pas` (fixture `TCountingPatchTableTests`,
no process: a fake address space with a module of hand-written code and the
pools the table allocates), `DebuggerTests\CountingProbeTests.pas`
(`TCountingProbeTests`, protocol-free, both bitnesses, failures collected) and
`DebuggerTests\McpE2ETests.pas` (`TMcpCollectionLifecycleTests`,
`TMcpCoverageTests`, through the MCP server). Fixture `CountingSample.dpr` gained
`ShortLines` (a statement too short for a jump, `{COUNT:70}`), `ThroughARegister`
(a call through a register as a line's first instruction, stepped in place,
`{COUNT:71}`) and `-guard`. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`,
"Counting probes" and "Coverage collector", "Stage 2: counts". Every negative
control below was run by reverting the code; the result is in brackets.

The review of increment 10:

- [x] **A withdraw moves a thread only out of a span still ours**
      (`Withdraw_MovesAThreadOnlyOutOfASpanThatIsStillOurs`) [move before the
      compare: both threads moved].
- [x] **The flags of a payload fault** (`MapAddress_InsideAPayload_SaysTheProgramsFlagsAreOnTheStack`,
      both bitnesses, the table's answer;
      `PayloadFault_AfterThePayloadChangedTheFlags_TheProgramRunsOnWithItsOwn`,
      a thread put on the last locked instruction of a payload with the
      program's flags on its stack and others in the register, its counter
      inaccessible: the site runs with the stack's flags) [not restored: the
      register's flags, both bitnesses].
- [x] **A guard page faults once** (`GuardPageFault_InATrampoline_TheProgramSeesItAtItsOwnAddress`,
      `CountingSample -guard`: `guard=3/3` as alone, at least one fault sent
      back) [the guard not put back: `guard=2/2`].
- [x] **The overlay takes the table's lock** (`Overlay_TakesTheTablesLock`: a
      reader thread waits while another thread holds it) [without the lock:
      the overlay ran at once].
- [x] **One-shots never inside a span** (`OneShots_AreNeverArmedInsideACountingSpan`)
      [no guard: 560 / 614 one-shots in spans, both programs die with
      `$C0000005`].
- [x] **The user's view of a thread inside a payload**
      (`ThreadInsideAPayload_RegistersShowTheProgram_AndControlWritesAreRefused`:
      program counter, stack pointer, flags from the stack, the session's
      register row; a write of the program counter and a jump to a line
      refused, a write of `rax`/`eax` accepted) [unmapped and accepted: the
      trampoline, a short stack, the payload's flags; both programs crash
      after the accepted write].
- [x] **The range scans use the index** (`SitesTouching_GoesThroughTheIndex_AndFindsWhatAFullScanFinds`:
      at most 4 of 200 sites looked at, the same answer as a scan of every
      site over windows of every size) [scan of every site: 200].
- [x] **The sampler's mapper** (`Sampler_WithTheEnginesPcMapper_WalksAThreadInAPayloadFromItsSite`:
      with `IStackSampleTarget.SamplePcMapper` frame 0 is the site; without a
      mapper the payload address -- the test's own control).

The `$CC`-entered form:

- [x] **In the table** (`Entered_WritesOneByte_CopiesTheInstruction_AndCountsInTheDebugger`,
      `Entered_ACallIsNotCopied_TheByteGoesAwayAndComesBack`, both bitnesses):
      one `$CC`, the copy and its jump back, the mapping, readers, counts in
      the debugger, reinstalled with its count by the next request; a call
      stepped in place, its byte away and back, a program write giving it up.
- [x] **Lines no patch fits counted as the program counts them**
      (`Entered_LinesNoPatchFits_AreCountedAsTheProgramCountsThem`: no
      record without a form, both kinds -- copied and in place -- exercised,
      the marked lines and every Tick line equal to the program's counters, the
      program computes the same) [no `$CC` back after a pass in place: 1 of 7].
- [x] **A breakpoint on an entered site, both orders**
      (`Entered_BreakpointOnASite_InBothOrders_BothOwnersGetEveryPass`: a
      stop at every pass and every pass counted, copied and in place) [counted
      at the breakpoint's trap too: 18 for 9; in place it loops].
- [x] **Steps** (`Entered_Steps_AcrossEnteredSites_LandWhereTheyLandWithoutThem`,
      into 16 and over 8 steps from the call of `ShortLines`).
- [x] **Detach** (`Entered_Detach_TheProgramRunsOnAndComputesTheSame`).

Counts (stage 2):

- [x] **Pause, clear, counts withdrawn sites keep** (`CountsHonourAPauseAndAClear`,
      a payload counter and an entered count alike).
- [x] **Through the MCP server, against the program's own counters**
      (`Counts_AgreeWithTheProgramsOwnCounters_InTheQueryTools_ExactCountsAndAppendTo`,
      both bitnesses: every Tick line of `profile_annotate_source` equals its
      counter; `coverage_summary` by routine gives Fib's calls as counted; a
      never-run line in `coverage_uncovered`; the lines no patch fits read
      `1+`, with `exactCounts` their counts, and only the line whose displaced
      read faults reads `N+`; a run appended doubles the counts).
- [x] **Pass by pass** (`Counts_OverPauseResumeClearAndSnapshot_AreExactPassByPass`,
      both bitnesses: a breakpoint before each of 17 passes; 0, 0 after a pass
      paused, 1 after the resume and a snapshot, 2, 0 after a clear, 1, and 14
      at the end).
- [x] **The text tables** (`TextTables_HaveTheirColumnsAndSayWhatTheTotalIs`):
      the legends pinned -- `hits are exact counts, except "N+" = ...` and the
      annotation's `hits: exact counts, "N+" = ...`; the calls column holds a
      count (a DLL's main block: 2, attach and detach).
- [x] The stage 1 assertions of `TMcpCoverageTests` and
      `TMcpCollectionLifecycleTests` that read `1+`, `2+` or one-shot
      invariants now read a count or a lower bound (`CovRanOnce`,
      `CovReadsTwice`, `probeForms`); `exactCounts` is accepted and `level` is
      the field refused by name.

## AU. A detach while a step runs; the sampling profiler (PROFILER_COVERAGE_PLAN.md increment 13)

`DebuggerTests\StepDetachTests.pas` (`TStepDetachTests`), `DebuggerTests\SamplingTests.pas`
(`TSamplingTests`, through `TDebugSession` alone) and `DebuggerTests\McpE2ETests.pas`
(`TMcpSamplingTests`, through the MCP server). Fixture `SamplingSample.dpr` with
`SamplingPkg.bpl` (`build_sampling_fixture.bat`, called by `build_target.bat`), both
bitnesses; its switches are listed at the top of the source. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Sampling profiler" and "Modules, the process, the
detach". Every figure a sampling test checks is a ratio or a bound that holds under
eight suite workers, never an absolute count; each rule a sampling test pins has its
negative control INSIDE the test (a seam of `SamplingSeamsForTests` takes the rule
away and the same check must fail).

The detach:

- [x] **A detach while a step over single-steps a long line** (`Detach_WhileAStepOverSingleStepsALongLine_TheProgramEndsNormally`,
      `-steploop`, attached with killOnDetach false, with and without the
      stepping thread held suspended by the test as another party of the program
      would: the program ends with code 0) [trap flag left alone at the detach:
      both held runs end with "External exception 80000004", exit code 1, both
      bitnesses; the plain runs pass -- the single step is in the queue when
      the drain reads it, so the "awaited" half is guarded, not proven].
- [x] **A detach while a step over runs through a long callee** (`Detach_WhileAStepOverRunsThroughALongCallee_TheProgramEndsNormally`,
      `-stepcallee`: no trap flag is armed during the callee; the step's
      one-shot goes back with every other byte).

The sampler (`TSamplingTests`, both bitnesses):

- [x] **Two busy routines in a known ratio** (`TwoBusyRoutines_TheirExclusiveSamples_StandAsTheirWork`,
      `-ratio 1500`: `BusyThree` / `BusyOne` exclusive samples in 2.1..3.9, i.e.
      3 within 30 %; `RunRatio` inclusive at least their sum). No seam takes the
      rule (the leaf is the routine of the program counter) away.
- [x] **A spinning thread** (`SpinningThread_HasCpuSamples_ForNearlyAllItsSamples`,
      `-spin 1500`: `SpinWorker` excl_cpu at least 75 % of excl; the main thread,
      blocked on it, at most 5 % cpu) [every thread taken as waiting: 0 % cpu].
- [x] **Blocked and suspended threads** (`BlockedAndSuspendedThreads_HaveWallSamples_AndNoCpuSamples`,
      `-blocked 1500`, collected with `profile_start` from the stop at
      `SS_BLOCKED_READY`: the thread in `WaitForSingleObject` and the thread the
      program keeps suspended in its own loop each have at least 200 samples
      and at most 5 % cpu; the spinner beside them at least 75 %; the waiting
      thread's samples stand in wait frames) [every thread taken as running:
      the suspended thread has cpu samples].
- [x] **No samples during a stop** (`NoSamples_WhileTheProgramIsStopped`,
      `-stopline`: at most 8 samples while stopped 600 ms at `SS_STOP_HERE`)
      [the engine's busy state ignored: more than 32].
- [x] **A thread and a package that come and go; a package frame is named**
      (`ThreadsAndAPackage_ThatComeAndGo_AreSampled_AndThePackageFrameIsNamed`,
      `-comego`: `SamplingPkgUnit.PkgSpin` at least 50 exclusive samples over
      three loads, one routine row; at least 2 of the 3 short-lived threads
      sampled in `ThreadSpin`) [no frame named from the file once its module is
      gone, nor before: 0].
- [x] **Frames through counting-probe trampolines** (`SamplesInCountingProbeTrampolines_AreMappedBackToTheirSites`,
      `-ratio` with a counting probe on every line of the executable, sampled
      from the entry stop: at most 2 % of the samples in code of no module,
      `BusyThree` named) [no mapper: at least 5 %].

Through the MCP server:

- [x] **Every query tool on a sampling session** (`ProfileRun_Sampling_EveryQueryToolAnswersFromTheSession`,
      both bitnesses: `profile_run` with `mode: "sampling"` ends with exit code
      0 and samples; `profile_hotspots` orders `BusyThree` above `BusyOne`,
      excl_cpu 3 to 1 within 30 %; `profile_flat` has `RunRatio`;
      `profile_tree` roots expand; `profile_callers` / `profile_callees` give
      `RunRatio` and the two routines, an unknown routine is refused;
      `profile_threads`; `profile_annotate_source` puts exclusive samples on the
      body line of `BusyThree`; `profile_report`; `profile_status`;
      `coverage_summary` on the session says which tools read it).
- [x] **The tool list** (`ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow`):
      76 tools, the six sampling ones, 16 247 characters for the profiler tools
      and the `profile` properties (budget 16 800), 2 026 of instructions
      (budget 2 100).
- [x] Refusals (`RefusedRequests_SayWhy_AndStartNothing`,
      `ProfileRunAndWait_RefusedRequests_SayWhy`,
      `Session_RefusesAProfileItCannotCollect_BeforeAnythingStarts`):
      `instrumenting` is the mode not built yet; a sampling collection refuses
      include; `intervalMs` out of 1..1000, or on a coverage collection.

## AV. Routine timing: the runtime in the target (PROFILER_COVERAGE_PLAN.md increment 14)

`DebuggerTests\TimingRuntimeTests.pas` (`TTimingRuntimeTests`: the runtime's logic,
`ProfilerRuntime\ProfRtCore.pas`, compiled into the runner and driven in-process
on an arena of the test's own, with made-up stack pointers),
`DebuggerTests\TimingProfilerTests.pas` (`TTimingProfilerTests`: the DLL loaded
into the fixture, through `TDebugSession` alone) and
`DebuggerTests\McpE2ETests.pas` (`TMcpTimingTests`, through the MCP server).
Fixture `TimingSample.dpr` (`build_timing_fixture.bat`, called by
`build_target.bat`, which also builds the runtime), both bitnesses; its switches
are listed at the top of the source. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`,
"Routine timing". Counts are exact and compared with the program's own (the
fixture ends with exit code 3 when its counters are not its constants); times are
ratios and orderings that hold under eight workers. Each rule of the runtime has
its negative control INSIDE the in-process test (a seam of `RtSeamsForTests` takes
it away and the same check must fail); the DLL itself never sets one.

The runtime's rules (in-process):

- [x] **Call paths** (`NestedCalls_MakeOneNodePerCallPath`): a routine called
      twice from another is one node under the caller's with two calls; the
      caller's total holds it, its self does not.
- [x] **An inner `ret` does not close the frame** (`ARetWithAnotherStackPointer_DoesNotCloseTheFrame`:
      an exit at another stack pointer than the frame's entry -- an x64
      funclet's, an x86 finally block's -- leaves it open; its own exit closes
      it once) [top frame closed at any exit: closed by the inner ret].
- [x] **Exits by exception** (`FramesAnExceptionUnwound_AreClosedAsExceptionLeaves`:
      frames below an exit's stack pointer, or at or above an entry's, are
      closed as exception leaves by the next event) [no reconciliation: left
      open, nothing counted].
- [x] **Recursion** (`Recursion_EachLevelIsANodeUnderThePrevious`).
- [x] **Re-entry dropped** (`ReentryFromInsideTheRuntime_IsDropped`: a thread
      inside the runtime records nothing, the drops are counted) [no guard:
      recorded].
- [x] **The x86 return thunk** (`ReplacedReturnAddress_ComesBackThroughTheThunk`:
      the slot holds the thunk; after a `ret N` the thunk gets the original
      back, closes the frame and a deeper one an exception left).
- [x] **Two threads** (`TwoThreads_HaveASlotAndARootEach`).
- [x] **Pause and clear** (`PauseAndClear_RecordNothingOfWhatTheyExclude`).

The DLL in the fixture (`TTimingProfilerTests`, both bitnesses):

- [x] **Call counts and exception exits** (`CallCounts_EqualTheProgramsOwn_AndExceptionExitsAreCounted`,
      `-calls`: `Outer` 50, `Middle` 50, the nested `NestedAdd` 150, `Leaf`
      330, `Recurse` 60, `WithFinally` (string local, try..finally, `Exit` in
      the try) 20, `Catcher` 25 with no exception leave, `PassThrough` and
      `Raiser` 25 each, all 25 left by the exception. On x86 `Outer`,
      `WithFinally` and `Raiser` are timed through the return thunk.)
- [x] **Recursion counted once** (`Recursion_TotalCountsEachActivationOnce`:
      six tree nodes of `Recurse`, its total below the sum of its nodes').
- [x] **Total and self** (`BusyRoutines_TotalAndSelf_StandAsTheirWork`,
      `-busy 200`: self of `BusyThree` / `BusyOne` in 2.1..3.9; `BusyOne`'s
      self at least 95 % of its total; `BusyParent`'s total at least both,
      its self under a quarter of it).
- [x] **A thread that comes and goes** (`AThreadThatComesAndGoes_IsTimed_UnderARootOfItsOwn`,
      `-thread`: `ThreadWork` 40 calls under another thread than `Outer`).
- [x] **An evaluation on a thread stopped inside the runtime** (`EvaluationOnAThreadStoppedInsideTheRuntime_RecordsNothing`,
      `-spin 3000`: an address breakpoint on the runtime's clock
      (`ProfRtTicks`, read only with the guard taken) stops; `Twice(21)`
      evaluates to 42; the runtime counts re-entries; the program ends with 0).
- [x] **A detach with the runtime loaded** (`DetachWithTheRuntimeLoaded_TheProgramEndsNormally`,
      `-spin 2500` attached with killOnDetach false and the acceptance: the
      runtime loads at the attach stop, calls are timed, the debugger detaches,
      the program ends with 0).

Through the MCP server:

- [x] **The timing tools** (`ProfileRun_Timing_TheTimingToolsAnswerFromTheSession`,
      both bitnesses: `profile_run` with `mode: "timing"` ends with 0 and timed
      routines; `profile_timings` has `Leaf` 330 calls and `Raiser` 25 calls, 25
      exception leaves; a filter that matches nothing, an unknown sort refused;
      `profile_tree` roots expand; `profile_report`; `profile_status`;
      `coverage_summary` and `profile_hotspots` on the session say which tools
      read it).
- [x] **The tool list** (`ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow`):
      77 tools, `profile_timings`, the instructions name `mode "timing"`;
      16 874 characters for the profiler tools and the `profile` properties
      (budget 17 400), 2 129 of instructions (budget 2 200).

Not proven here: a package loaded at run time while a
timing collection runs (the code path is the one module loads take, untested
with a package); a negative control for the exit-site SP rule in the live DLL
(the seams exist only in-process). The stack walk of a thread stopped inside the
runtime is in AW (x64) and AX (x86); the x86 call stack, steps and samples
through the return thunk are in AX.

## AW. Line-level time; the x64 limits of routine timing (PROFILER_COVERAGE_PLAN.md increment 15)

The same three units as AV. Fixture `TimingSample.dpr` with `-lines <rounds>`
(the lines the tests name carry `// LINE:<name>`; the program checks its own
counters and ends with 3 when one is wrong) and `-lineloop <n>` (the cost,
`TimingCost -run -line`). Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Line-level
time" and "A thread stopped inside the runtime". Win64 only (owner decision 9);
on Win32 the refusal is tested. Times are ratios and orderings that hold under
eight workers; counts are exact. Each runtime rule has its negative control
inside the in-process test, through a seam of `RtSeamsForTests` or the data.

The runtime's rules (in-process, `TTimingRuntimeTests`):

- [x] **Self leaves timed callees out, total keeps them**
      (`LineSelf_LeavesOutTimedCallees_TotalKeepsThem`: a line that spins and
      calls a routine that spins three times: total holds the callee's, self
      under half the total) [`LineSelfKeepsCallees`: self = total, fails].
- [x] **Recursion counted once** (`ALineThatRecurses_CountsItsOutermostActivationOnce`:
      three passes, the line's total not above the routine's outermost
      activation's) [`LineTotalEveryActivation`: above it, fails].
- [x] **The last line closes with its frame** (`TheLastLine_ClosesAtTheExit_AndAtAnExceptionLeave`:
      the line an exception left has time and one exception leave, closed by
      the handler's line; the routine's last line has time at its exit)
      [`NoLineCloseAtExit`: neither has time, fails].
- [x] **A line of a routine without its frame** (`ALineOfAnotherRoutine_CountsAPassAndNoTime`:
      a pass, no time, `LinesOutsideFrame` 1, the top frame's line not cut
      short) [`LineIgnoresRoutine`: it is, fails].
- [x] **Entry lines, the entry on a call, the exit line** (`EntryLines_TheEntryOnACall_AndTheExitLine`:
      an entry with `TIMING_ID_ENTRY_ADJUSTED` and `EntryAdjust` 48 opens the
      frame at the stack pointer its exit has; the entry's two lines and the
      exit's line one pass each) [the same with `EntryAdjust` 0: the exit finds
      no frame of its own, fails].

The DLL in the fixture (`TTimingProfilerTests`, x64 unless said):

- [x] **Hits, exceptions, recursion** (`LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion`,
      `-lines 100`, `SpinWork` excluded: `LW_COUNT`, `LW_ONE`, `LW_THREE`,
      `LW_CALL` 100, `LW_LOOP_BODY` 700, `LineWork`'s `begin` and `end` 100,
      `LR_COUNT`, `LR_RAISE`, `LC_CALL`, `LC_HANDLER` 15, `LC_AFTER` 0, `LR_SELF`
      24, the anonymous method's `ANON_BODY` 9; the raising line has time and the
      call it was left from at least as much; `LR_SELF`'s total within
      `LineRecurse`'s outermost total and over half of it).
- [x] **Self and total** (`LineLevel_SelfAndTotal_StandAsTheirWork`, the same
      run: self of `LW_THREE` / `LW_ONE` in 2.1..3.9; no line with a total
      below its self; `LW_CALL`'s total over five times its self and at least
      `LineCallee`'s total).
- [x] ~~**Win32 refused**~~ (`LineLevel_On32Bit_IsRefusedWithItsReason`): removed
      with the Win32 remainder, which builds line level on x86 (AX).
- [x] **A routine without a frame that calls at once, an anonymous method**
      (`FramelessRoutineThatCallsAtOnce_AndAnAnonymousMethod_AreTimed`, `-lines
      5`, routine level: `CallsAtOnce` 12 calls on both bitnesses since AX; x64
      `anonymous method at line N` 9 calls) [x86: the anonymous method untimed,
      the control that a MAP-only entry takes no multi-byte patch].
- [x] **A stop inside the runtime** (`AStopInsideTheRuntime_ShowsTheProgramsFrames`,
      `-spin 3000`: an address breakpoint on the runtime's clock stops with the
      machine's `rip` on it [the control], while the call stack has no frame in
      the runtime, frame 0 a line of the program; a later stop there shows
      `Twice` under `RunSpin`).

Through the MCP server (`TMcpTimingTests`):

- [x] **`profile_annotate_source` of a session timed per line**
      (`ProfileRun_TimingPerLine_AnnotateShowsHitsSelfAndTotal`, x64,
      `-lines 30`: the header says `level=line`, `self_ms`, `total_ms`;
      `LW_ONE` 30 hits, `LW_LOOP_BODY` 210; `profile_status` has `level`
      `line` and `lines`) [on the routine-level session of
      `ProfileRun_Timing_TheTimingToolsAnswerFromTheSession` the same tool
      answers that it holds time per routine only].
- [x] **The fields** (`RefusedRequests_SayWhy_AndStartNothing` and
      `ProfileRunAndWait_RefusedRequests_SayWhy`: `level` on a coverage
      collection and an unknown level refused;
      `ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow`: 17 135
      characters of 17 400, instructions 2 187 of 2 200).

Not proven here: line-level time on a package loaded at run time; a finally
block run by the system unwinder (passes without time: reasoned, not
measured); the breakpoint path's cost without a collection (measured with
`BreakpointHitCost`, not a test).

## AX. The Win32 remainder of routine and line timing (PROFILER_COVERAGE_PLAN.md, decision 9)

The same three units as AV, and `SampleWalkTests.pas`. Fixture
`TimingSample.dpr`: new switches `-thunkloop <n>` (`ThunkTwice`, timed through
the return thunk on x86: the cost of the thunk) and `-thunkspin <ms>`
(`ThunkSpin`, a long-lived frame timed through the thunk), markers `LEAF_INC`,
`OUTER_INC`, `OUTER_END`, `RUN_OUTER`, `THUNKSPIN_CALL`. Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Routine timing" ("The thunk in the debugger's
stacks", "A thread stopped inside the runtime", "Line-level time").

The runtime's rules (in-process, `TTimingRuntimeTests`):

- [x] **The thunk passes the exit line** (`TheThunk_PassesTheExitLine`: a
      replaced frame with `ExitLine` closes through `RtReturnThunk` with the
      exit line passed once, the first line keeping the routine's spin, the
      thread's slot left outside the runtime) [`NoThunkExitLine`: no pass,
      fails].
- [x] **An entry on a call with its return replaced**
      (`AnEntryOnACall_WithItsReturnReplaced_ReplacesTheRoutinesOwnSlot`: both
      bits, `EntryAdjust` a pointer: the routine's own slot holds the thunk, the
      call's return address untouched, the thunk gives the routine's back)
      [`EntryAdjust` 0: the call's slot replaced, fails].
- [x] **The debugger's reader of the arena**
      (`TheDebuggersReader_GivesTheReplacedReturnAddressBack`,
      `TimingShadow.pas`: by slot, the replaced frames' return addresses; by
      the stack pointer a `ret` leaves, the frame the thunk closes) [controls:
      a frame not replaced, a slot no frame was entered at, another thread, a
      `ret` of a frame not replaced: nothing].

The walker (`TSampleWalkTests`, made-up image):

- [x] **A slot that holds the thunk** (`X86_AReturnAddressTheTimingThunkReplaced_IsWalkedToTheProgramsCaller`:
      a routine without a frame and its framed caller, both return addresses
      the thunk's; the walk asks the mapper and is the program's chain, two
      slots mapped) [without `swrReturnThunk`: not the chain; a stack of no
      known thread: nothing mapped].

The DLL in the fixture (`TTimingProfilerTests`, x86 unless said):

- [x] **The call stack through the thunk** (`X86_ACallStackThroughTheThunk_IsTheProgramsChain`,
      `-calls`, stopped in `Leaf` called from `Outer`: function and line of
      every frame of the program equal the same stop without a collection, no
      frame in the runtime) [control: the thread's stack holds the thunk;
      `StopWalkRules` without `swrReturnThunk`: not the chain].
- [x] **Steps** (`X86_StepsOutOfARoutineTimedThroughTheThunk_LandInItsCaller`:
      a step out of `Outer` and a step over its `end` land where they land
      without a collection, in `RunCalls`, the machine in the program)
      [step out without `swrReturnThunk`; step over judged inside the runtime
      (`StepJudgedInTimingRuntime`): elsewhere, the machine in the runtime].
- [x] **A sampler's walk** (`X86_TheSamplersWalkThroughTheThunk_IsTheProgramsFrames`:
      at the same stop, a `TStackSampler` with the engine's mapper
      (`IStackSampleTarget.SampleReturnThunk`) has the program's frames of the
      engine's walk, never the thunk, at least one slot mapped) [its table
      without the rule: the thunk or other frames].
- [x] **A sampling collection after a timing one** (`X86_SamplingAfterATimingCollection_WalksThroughTheThunk`,
      `-thunkspin 8000`: timing ends while `ThunkSpin`'s return stays
      replaced; the sampling collection that follows has `ThunkSpin` under the
      main block and no sample in the runtime) [`SamplingSeamsForTests.
      NoReturnMapper`: a runtime frame, or `ThunkSpin` under something else].
- [x] **A stop inside the runtime** (`X86_AStopInsideTheRuntime_ShowsTheProgramsFrames`,
      `-thunkspin 4000`: at the runtime's clock, in an entry event
      (`ThunkTwice` under `ThunkSpin`'s call line) and in the thunk
      (`ThunkSpin` at the line after the call); at the thunk's first
      instruction, `ThunkSpin` at that line; no runtime frame) [control: the
      machine's counter is in the runtime].
- [x] **Line level, both bitnesses** (`LineLevel_HitsEqualTheProgramsOwn_ExceptionsAndRecursion`,
      `LineLevel_SelfAndTotal_StandAsTheirWork`: the AW checks on x86 too,
      `LineWork`'s `end` passed by the thunk; the anonymous method's line only
      on x64).
- [x] **A routine without a frame that calls at once, x86**
      (`FramelessRoutineThatCallsAtOnce_AndAnAnonymousMethod_AreTimed`:
      `CallsAtOnce`, `call CountAtOnce; ret`, entered through its call and
      timed through the thunk, 12 calls).

Through the MCP server (`TMcpTimingTests`):

- [x] **`profile_annotate_source` of an x86 session timed per line**
      (`ProfileRun_TimingPerLine_AnnotateShowsHitsSelfAndTotal`, both
      bitnesses: `LW_ONE` 30 hits, `LW_LOOP_BODY` 210, the header and the
      status as on x64).

Not proven here: the program's own stack tracer under a timing collection (it
sees the thunk: documented, not mappable from outside); the few instructions of
the thunk before `RtReturnThunk` finds its frame (shown as the runtime);
anonymous-method bodies on x86 (left untimed on purpose); an `except` handler's
line on x86 counted without time (measured through `LinesOutsideFrame`, 15 of
15, not asserted line by line).

## AY. Field test of the MCP server on Vega (0.10.0)

Defects found driving the MCP server on a large application (Delphi 12, both
bitnesses, monolithic and with runtime packages). Mechanisms in
`DAP_DEBUGGER_ARCHITECTURE.md` ("Ending a session: detach or terminate",
"Stepping" `smInto`, "Argument values on a frame", "Naming a frame from the
module's export table", "Symbol loading and the prefetcher"). Every test runs
both bitnesses; the bracket is the negative control.

- [x] **`detach_debugger` leaves a LAUNCHED program running**
      (`TMcpAttachTests.Detach_OfALaunchedProgram_LeavesItRunning_ItEndsByItself`:
      ProfilerSample `-wait-detach -out`, launched, stopped at `PS_MAIN_FIRST`,
      detached, the server gone; the program runs past its wait for the detach
      to its last line, writes its record, exit code 0) [`TDebugSession.Detach`
      without `SetKillOnDetach(False)`: killed -- exit code 0 too, no record].
- [x] **DAP `disconnect` honours `terminateDebuggee`** (`DisconnectDapTests`:
      `supportTerminateDebuggee` declared; launched + no argument: ended;
      launched + `false`: let go, runs to its end; attached + `true`: ended;
      attached + no argument: let go) [the argument ignored: launched + `false`
      ended, attached + `true` left running]. `TDapClient.Disconnect` now sends
      no argument (it always sent `true`); `DisconnectWith` sends one.
- [x] **Step into a line that tests a call's result**
      (`TStepLandingTests.StepInto_ALineThatTestsACallsResult_LandsOnTheNextLineOrInTheCallee`,
      `StepLandingSample -callresult`: `if NoDebugAdd(2, 3) = 5 then` (DLL
      without debug info), `if CallingThreadId <> 0 then` (kernel32), `if LibRun
      > 0 then` (BreakpointSampleLib.dll with line info); stepped onto each line
      and from a breakpoint on it: the start of the next line, or LibRun's first
      statement) [return landing not judged: the same line at a later address,
      the field symptom; thunk stepped as a landing too: the step stops on the
      `external` declaration's line].
- [x] **x64: a parameter the routine never reads, a body local never an
      argument** (`TBreakpointPlacementTests.AParameterNamedLikeAPropertyOfItsClass_IsListedWithItsValue`,
      `BreakpointSample -params`, `TFormLike` with a property `DataSet`:
      `DataSetAfterOpen(DataSet)` and `DataSetAfterEdit(Sender)` with a local
      `Opened` never read their parameter, `SourceAfterOpen(Source)` does; x86
      and the control: the parameter is a local with its value and in the
      arguments; x64 unread: the arguments read `Self: $... (TFormLike), <TObject:
      no debug record>`, never `Opened`) [the count rule on x64: `TObject` alone,
      and `Self: ..., Opened: 6`]. The name clash with the property was ruled
      out: the control has none and behaves the same; what matters is whether
      the routine reads the parameter (dcc64 writes no record otherwise).
- [x] **"No debug info for module" once per file, never for the system**
      (`TBreakpointPlacementTests.ModulesWithoutDebugInfo_AnnouncedOncePerFile_SystemModulesNever`,
      `BreakpointSample -reload`: NoDebugLib.dll loaded three times, a stop in
      a callback from it and one under user32's `EnumWindows` per pass, the stack
      asked at each: NoDebugLib.dll once, user32.dll never) [per record:
      NoDebugLib.dll three times, ntdll, wow64cpu, user32 ... announced].
- [x] **Sampling: `cpu` and `ran` told apart**
      (`TMcpSamplingTests.ProfileRun_Sampling_EveryQueryToolAnswersFromTheSession`:
      the header's `cpu` <= the `how:` line's `ran N (wait frames included)`, no
      second `cpu` in it; `profile_run` answers `ranSamples`, no `cpuSamples`)
      [the old note and key: fails].
- [x] **Delphi export names demangled; the nearest export said**
      (`TWin32RunControlTests.ExportNames_OfDelphiPackages_AreShownAsWritten`:
      the shipped vcl290/rtl290 shapes of dcc32 and dcc64, a constructor, a
      system name and malformed ones unchanged [identity: fails];
      `CallStack_OsTailFrames_AreNamedFromExports`: x86's outermost frame ends
      with ` (nearest export)`, x64's `RtlUserThreadStart` is not marked [no
      extent check: x86 unmarked]).

Not proven here: the x64 `(not exported; after ...)` rendering on a real BPL
frame (`.pdata` places an address in another routine; implemented, no fixture
stops there); `CMShowingChanged`'s `LRect` shown with a wrong type
(`KNOWN_UNKNOWNS.md`); a console program detached after a launch.

## AZ. x64 leaf routines: Self and the parameters from the leaf's own stack (0.10.0)

A routine that calls nothing has no frame on x64; its parameters were read at
the caller's `rbp + offset` (`Self` read 761200320). Mechanism in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Frames whose locals are not at rbp (x64)";
the measured shapes in `TD32_FORMAT_NOTES.md`, "Parameters of an x64 leaf
routine". The bracket is the negative control.

- [x] **A leaf's Self and parameters, its frame's arguments, the caller's
      locals** (`TBreakpointPlacementTests.LeafRoutines_ShowTheirOwnSelfAndParameters_AndTheCallersLocals`,
      `BreakpointSample -leaf`, both bitnesses, `-$O-` with one routine
      `{$O+}`): `TLeafHolder.Bump(Delta)` twice, `TwoLines(Delta, Factor)`
      stopped at its first and second line, `Sum(A, B)` with a local (a frame
      on x64 too), `LeafParams(const Text; var Total; const Pair; const Big;
      Extra)` (a `var` parameter and a fifth, stack-passed one), and
      `LeafOptimized(First, ..., Fifth)` built `-$O+`. At each stop: `Self` is
      the `TLeafHolder` and `Self.FCount` has the program's value, every
      parameter reads its value, the frame's arguments name them with those
      values, and the caller's locals (`Total`, `Pair`, `Big.C`,
      `Holder.FCount`) read right. x64 also: an address breakpoint on Bump's
      first byte, before its stores, takes Self from rcx and Delta from rdx;
      `-$O+`: `Fifth: 59` through rsp. x86: the optimized routine's frame shows
      its declared signature (no record says which are parameters) [leaf rule
      off: `Self: 3377128, Delta: 0`, `Text` garbage, `Fifth: 1114128` -- the
      field symptom, x64 only; stores ignored: Delta reads 5 at the first byte
      of the second call, the previous call's value].
- [x] **The stores a leaf starts with**
      (`TValueReaderTests.LeafHomeStores_DecodedFromTheMeasuredBytes`: the
      bytes dcc64 emits for 8-, 4-, 1- and 2-byte stores and for `movsd` /
      `movss`, each with its slot, register, width and end; none decoded from
      an optimized body, an `asm` body, a frame, the wrong register for the
      slot, or a stack parameter copied onto itself).
- [x] **An unavailable local** (`TValueReaderTests.UnavailableLocal_RendersItsReason_AndIsNoCollision`:
      renders `<Integer: in rdx: not stored yet>`; two locals without an
      address are not dropped as sharing one).

Not proven here: the reasons `kept in a register` and `not in memory` (no
compiled leaf has a record without a store, or a local without a frame: an
`asm` leaf has no record at all), and an xmm parameter before its store. The two
`const` records of `LeafParams` are checked in the leaf itself since section BA.

## BA. Parameters passed by reference under the type of the value (0.10.0)

A `const` record larger than 4 bytes is passed as a pointer that its debug
record types as the record; the pointer's bytes were shown as the fields.
Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "Parameters passed by reference
under the type of the value"; the measured table in `TD32_FORMAT_NOTES.md`, same
title. `ParameterValueTests.pas` on `ParameterSample`, both bitnesses. The
bracket is the negative control (the reader's rule off).

- [x] **Every record parameter reads right**
      (`RecordParameters_OfEverySizeAndConvention_ReadRight`): 66 routines per
      bitness, records of 1 to 40 bytes, with a string field and with management
      operators, `const` and by value, register / pascal / cdecl / stdcall /
      safecall, with a frame and leaf. The fields through an expression, the
      expansion, the local's text, the parameter after it, and the frame's
      arguments [`Const_TR16`: `V.X` reads 957347452 on x64, 14679384 on x86,
      instead of 11].
- [x] **An assignment lands in the record**
      (`RecordParameters_AssigningAField_WritesTheRecordNotThePointer`): `V.X :=
      21` at each of those stops; the program's next statement computes with 21,
      the caller's variable changes for a shared `const` and never for a value
      [the write goes over the pointer and the program ends at its next
      statement].
- [x] **The related shapes** (`RelatedShapes_ReadRight_OrSayWhyNot`,
      `-shapes`): static arrays, a 5-byte set, `ShortString`, `Variant`,
      `Extended`, `var` / `out` / `[ref] const`, a record result, stack
      parameters, two `{$O+}` routines (one that spills the pointer below its
      frame), one record passed twice, a method, a nested routine reading its
      parent's parameters, an anonymous method, a nil reference [`Numbers[0]`
      reads 681048084 instead of 10].
- [x] **Before the pointer is stored**
      (`ConstRecord_BeforeThePointerIsStored_IsNeverTheSlotsOldBytes`): x64 leaf
      at its first byte reads 11 through the register; x86 after `mov ebp, esp`
      says `in a register: not stored yet`.
- [x] **The rules on their own** (`SlotContentX64_...`, `SlotContentX86_...`,
      `X86SlotUse_...`, `X64PointerSpill_...`, `MangledParametersX86_...`): pure,
      on byte sequences and names emitted by dcc.

Not proven here: the undecided verdict in a session (no fixture routine reaches
it; the pure test does), and a binary with a `.rsm` and no TD32.

## BB. A step into a module whose symbols are still being read

The step asked the registered readers for a line while the background prefetcher
was still reading the module, got none, and stepped over a routine that has
source. Mechanism in `DAP_DEBUGGER_ARCHITECTURE.md`, "A step into a module whose
symbols are on their way". `PendingStepTests.pas` on `PendingStepSample.exe`,
which loads `PendingStepLib.dll` at run time (it imports
`PendingStepInner.dll`), both bitnesses unless said otherwise.

How the race is lost on purpose: in-process, `TPrefetchHold` keeps the worker in
front of the named module (`TSymbolPrefetcher.HookForTests`) until the test lets
go. Against the shipped executables, which have no seam in use, an
opportunistic lock on the DLL's `.rsm` (`SymbolFileHold.pas`) keeps their worker
inside `CreateFile`.

- [x] **The callee is entered once it is read**
      (`StepInto_AModuleStillBeingRead_EntersTheCalleeOnceItIsRead`): by a
      procedure address and a virtual method, from a breakpoint on the line and
      without one; the session says `running` and names the module meanwhile.
      `StepInto_ThroughAnImportThunkIntoASecondPendingModule_EntersIt`: from one
      such module into another.
      `StepInto_ALineThatTestsACallsResult_WithTheDllStillBeingRead_LandsTheSame`
      (`StepLandingTests.pas`): the scenario that found the defect.
- [x] **Negative control**
      (`StepInto_WithTheWaitTurnedOff_StepsOverTheCallee`): with
      `SymbolWaitOffForTests` the step lands on the line after the call.
- [x] **What must not wait**: a module without debug information that the
      prefetcher has not finished with, the call that loads the module. A failed
      load releases the step. With the prefetcher off the module is read at the
      landing.
- [x] **During the wait**: pause, terminate, detach (also with a breakpoint on
      the call line, and with other threads suspended by step isolation: the
      program ends with code 0), a continue is dropped, a breakpoint set
      meanwhile stops.
- [x] **The other steps**: step out and over returning into such a module, step
      into and over asked for inside it, a step at an exception refused by name
      (x64: the x86 handler chain does not contain the frame).
- [x] **Through DAP** (`Dap_StepIntoAModuleStillBeingRead_WaitsAndEntersIt`: the
      progress title, then the landing; `Dap_PauseAndDisconnectDuringTheWait`) and
      **through MCP** (`StepInto_AModuleStillBeingRead_SaysSoAndEntersIt` in
      `McpE2ETests.pas`: `waitingForSymbols`, pause, the landing).
- [x] **The parts**: stages and priority of the queue, `Td32DataPresent` against
      the reader, a cancelled TD32 load.

`StepInto_ThroughAnInterface_LandsAsWithTheSymbolsRead` pins only that the wait
changes nothing for an interface call. That the method is entered is section BC.

Not proven here: a module whose `.map` alone is still being indexed, and the
length of a wait on a package of hundreds of MB.

## BC. Names, types, indexed properties, interface steps, working directory (0.10.1)

Each on both bitnesses. "Debug" is a build with TD32, "RsmOnly" one with `.rsm`
and `.map` alone. In brackets what the test says with the fix disabled.

`EvalScopeTests.pas` on `EvalScopeSample.exe` (`EvalScopeUnitA`,
`EvalScope.Dotted`, and the runtime package `EvalScopePkg.bpl`):

- [x] **A field, method or property that hides an ancestor's**
      (`HiddenMembers_TheMostDerivedDeclarationWins`, both builds): from outside, in a
      method of the class, in one of the ancestor, through a cast; the class has a
      published field, as a form does [`FTag reads 1003, expected 3`].
      `HiddenMembers_ExpansionShowsBoth`: two rows, two values.
      `HiddenMembers_AssignmentWritesTheRightOne`.
- [x] **A type that cannot be resolved** (GitHub #11,
      `UnknownType_IsRefusedWithTheReason`): `TDebugInfoSet.TypesWithheldForTests`
      makes resolution fail; globals, a local, the frame's arguments and expansion
      are refused, with the reason that applies: missing, or still loading
      [`GHiding has the value $29CDA20 (THiding)`].
- [x] **Indexed properties** (GitHub #15, `IndexedProperties_ReadRight`, both
      builds): the default property of a property's value, one declared on a base
      class, a `TList<T>`, the getter-backed ones that already worked
      [`<"TDerivedIndex" has no default array property ...>`; for the generic
      `TList<EvalScopeSample.TElement>.Items not found`; for the x86 result width
      `read failed @ 0x102AA0E14`].
- [x] **A global qualified with its unit** (GitHub #14,
      `UnitQualifiedGlobals_ReadTheVariableOfThatUnit`): the same name in two units
      and in a package, a dotted unit name
      [`<Pointer has no member GShared>`, `<EvalScope: not found>`].
      `UnitQualifiedGlobals_AreRefusedNotGuessed`: another unit's variable, an
      unknown unit; and a class name used as a routine, which used to run the
      bytes of the class. `ALocalNamedLikeAUnit_KeepsItsPlace`.

`InterfaceStepTests.pas` on `InterfaceStepSample.exe`:

- [x] **A step into an interface call enters the method**
      (`StepInto_ThroughAnInterface_EntersTheMethod`): register, `stdcall`, `cdecl`,
      `pascal`, `safecall`, virtual and dynamic methods, with a one-byte and a
      four-byte offset [`Near RegAdd: on line 173, expected 71`].
- [x] **What must still end on the next line**: a method without source
      (`StepInto_AMethodWithoutSource_EndsOnTheNextLine`; with the check of a line
      record's module off, it stops in it as `InterfaceStepTypes.pas:36`), and code
      that starts like a stub (`StepInto_CodeThatLooksLikeAStub_EndsOnTheNextLine`;
      with the method-table check off, it stops inside).
- [x] **The decoder on its own** (`Decoder_KnowsTheStubsAndNothingElse`): every
      shape, each cut short, and near misses.

`LaunchDirTests.pas` on `LaunchDirSample.exe`, which prints its directory, and
`Launch_Cwd` in `McpE2ETests.pas`:

- [x] **`cwd`** through the session, the debug adapter, `launch_debuggee` and a
      `launch.json`: honoured; absent, the debugger's own as before; missing on
      disk, an error that names it [the program prints the debugger's
      directory].

Not proven here: a real form (measured by hand on both bitnesses with a VCL
form that has its own `FTag`), and the same classes built with Delphi 11
(measured by hand, same results).

## BD. The address of a parameter passed by reference, operand types, unknown results (0.10.1)

Each on both bitnesses. In brackets what 0.10.0 or the build before the fix
answers.

`ParameterValueTests.pas` on `ParameterSample.exe -var`:

- [x] **Every address is the caller's variable**
      (`ReferenceParameters_HaveTheAddressOfTheCallersVariable`): `var`, `out` and
      `[ref] const` of twenty types, simple, string, record, array, object, interface,
      `Variant`; the list, an evaluation, `@`, the data address, the size and the
      watch, each against the global that was passed. Control in the same test:
      pointers and values passed by value keep an address of their own
      [`Counter`: `address 0x29`, `sizeBytes 8`].
- [x] **A reference to nothing says why** (`ReferenceParameters_ToNothing_SayWhy`):
      nil and an unreadable address; no value, no address, no watch, no assignment.
- [x] **Assignment** writes the caller's variable and nothing beside it
      (`ReferenceParameters_AssignmentWritesTheCallersVariable`).
- [x] **A live data breakpoint** (`ReferenceParameters_DataBreakpointFollowsTheVariable`):
      stops at the write in the routine and at the one in the caller after it has
      returned, for a global, a heap cell and a local of a caller; removed when the
      frame that owns the variable ends, and not before.
- [x] **The mangled names** (`MangledParametersX64_ReadsHowEachIsPassed`).

Through the two servers:

- [x] `VarParameter_EveryAddressIsTheCallersVariable` (`DataBpExpressionTests.pas`):
      `memoryReference` of the row and of the evaluation, `dataBreakpointInfo`, and
      two stops [`Expected [0x7a648c] but got [0x29] Win32: Counter, evaluated`].
- [x] `DataBreakpoint_OnAVarParameter_WatchesTheCallersVariable` (`McpE2ETests.pas`):
      `address`, `sizeBytes`, `@Counter` armed and stopping twice, the bare name
      refused [`"address":"0x29","sizeBytes":8`].

`EvalScopeTests.pas` on `EvalScopeSample.exe`, "Debug" and "RsmOnly" builds:

- [x] **Operands** (`Operators_RefuseTheOperandsDelphiRefuses`) [`GText + 1` is
      `7996137 (Int64)`]. Control: `Operators_KeepWhatDelphiAccepts`, concatenation
      and pointer arithmetic included.
- [x] **Results of calls** (`Calls_EveryResultComesBackRight`) [`ReturnThreeBytes(7)`
      and `ReturnNamed(7)` raise an access violation, `ReturnTwoWords(7)` is
      `524295 (Int64)`]; `Calls_OfAProcedureOrAConstructor_ShowNoValue`
      [`NoteMany(5)` is `5 (Integer)`].
- [x] **An unknown result** (`Calls_WithAnUnknownResult_AreNeverShownTyped`): the raw
      register labelled, a call with arguments not made, which a counter in the
      program confirms [`Generic.GetPList()` is `539047912 (Integer)`].

## BE. References, pointers and old-style objects (0.10.2)

`OldObjectTests.pas` on `OldObjectSample.exe`, each on both bitnesses, with TD32
("Debug") and with a `.rsm` and a `.map` alone ("RsmOnly"). Where the second has no
answer, the test asserts the reason. In brackets what 0.10.1 answers; all 16 fail
with its engine.

- [x] **`Item^.Member` is `Item.Member`**
      (`ClassVariable_ReadsTheSameWithTheCaret`): fields, one that hides the
      ancestor's, properties, indexed ones, methods, `ClassName`, chains, `Self^`
      [`GItem^.FPt.X` is `1310763`]. `PointerToAClassVariable_IsFollowedOnce`,
      `var` parameters included. `PointerToAValue_ReadsTheSameWithTheCaret`.
      `WhatCannotBeFollowed_IsRefusedWithTheReason`: nil, a caret too many, a
      reference that leads to no object.
- [x] **An old-style `object` wherever it can be**
      (`OldObject_FieldsReadRightWhereverItIs`,
      `OldObject_LocalsAndParametersReadRight`, `OldObject_SelfInsideItsMethods`):
      global, local, field, element, parameter by value, `var` and `const`, `Self`,
      with ancestors, with the VMT pointer after the fields and at offset 0
      [`GPlain.Valore` is `<read failed @ 0x16>`].
      `OldObject_StartingWithAReference_IsNoInstance`: first field an object or a
      class. `TypeKinds_TellAnObjectFromAClass`.
- [x] **Its methods** (`OldObject_MethodsAreCalledOnTheObject`): virtual ones
      through a pointer to the ancestor, properties, records too [an access
      violation]. `OldObject_CallsThatAreNotCertainAreRefused`: a constructor that
      has not run, an overload, a constructor.
- [x] **Expansion, assignment, addresses** (`OldObject_ExpandsToItsFields`,
      `OldObject_AssignmentWritesTheField`, `OldObject_AddressesAreTheFields`): each
      row against its own expression, `@X.Field`, `dataBreakpointInfo`.
- [x] **Found with them**: arrays of class references had the stride of the object
      (`ArrayOfClassReferences_ReadsEachElement`), and a bare `Echo(3)` ran without
      an object (`BareMethodNames_AreCalledOnSelf`).

Not proven here: a VCL form (`Self^.lblVersion^.Caption`) and Delphi 11, both
measured by hand on both bitnesses; Delphi 2007, for which see BF.

## BF. Declared types without TD32, and what the comparison found (0.10.3)

`GlobalTypesTests.pas` on `GlobalTypesSample.exe`, both bitnesses, "Debug" and "RsmOnly"
builds. In brackets what 0.10.2 answers without TD32.

- [x] **The program of the report** (`FormVariable_ReadsByItsDeclaredType`): a form
      variable, bare, `FrmMain.FCount`, qualified with the unit, one that is nil,
      `Self` in a method [refused].
- [x] **Every kind of named type** (`GlobalsOfEveryNamedType_ReadRight`): class,
      interface, record, `object`, enumeration, set, subrange, `type Integer`.
      `LocalsAndParameters_ReadRight`: the same as locals, by value, `const`, `var`, `out`.
- [x] **What the `.rsm` does not say** is refused with the reason
      (`WhatTheRsmDoesNotSay_IsRefusedWithTheReason`): pointers, arrays, unnamed types.
- [x] **Width** (`NarrowTypes_ReadTheirOwnBytesOnly`): the variable after a narrow one is
      no part of it. `LargeOffsets_AreReadWhole`: a local and a field three bytes away.
- [x] Controls: `AnIntegerHoldingAnObject_IsNotAnObject`;
      `Fixture_HasOneByteTypeIds`, without which the fixture proves nothing.
- [x] **A symbol file of another format** (`ForeignRsm_IsRefusedAtOnce`): not waited for.

`ShortVmtHeaderTests.pas`, a synthetic image and no program: `EitherHeader_IsReadFromItsOwnSlots`,
`ShortHeader_HasNoExtendedFields`, `AnsiStringNamedString_IsReportedAsAnsi`, and the control
`NoSelfPointer_IsNoInstance`. It covers the VMT header and the string kinds. The bare
names of globals in Delphi 2007's TD32 and a whole program of that compiler are not in
the suite; both were measured by hand on two programs.

`EvalComparisonTests.pas` on `TestTarget.exe` and `ParameterSample.exe`, both bitnesses,
"Debug" and the same executable with its TD32 alone:

- [x] `IntegerTypes_HaveTheirWidthAndSign`: `Cardinal`, `LongWord`, `ShortInt`.
- [x] `AbstractGetter_RunsTheOverride`: `SL.Strings[0]`, `SL[0]` [`EAbstractError`; right in
      0.10.0].
- [x] `VariantArrays_ReadOnBothBitnesses` [an exception on x86].
- [x] `WideSet_HasEveryElement`: `in` past the width of a register, with elements that
      are not there.
- [x] `VarParameters_WithTd32Alone` [the address of the caller's variable, x86].
- [x] `LiteralArguments_TakeTheDeclaredType`: `Single`, `Extended`, `Int64`, `Currency`.
- [x] `OldFloats_Compute`: `Real48` and the 80-bit `Extended` in an operator.
- [x] `ReferenceToNoObject_ShowsWhatItHolds` [the address of the variable, with fields];
      control: the object itself.
- [x] Control: `HashOfALongName_IsNoParameter`: the eight parameters a cut name
      states, and none from its hash.

Each fails with the engine of 0.10.2, and so do those of `GlobalTypesTests` but
`Fixture_HasOneByteTypeIds`. With `VmtShortHeaderShift` at 0 the first two of
`ShortVmtHeaderTests` fail.

`DevTools\ExprDiffProbe` is the wide net: about 4200 expressions over the evaluation
fixtures, compared between versions before a release. A defect it finds gets a test here.

## BG. Delphi projects without the IDE (MCP server)

`DelphiProjectTests.pas` and `TMcpProjectToolsTests` in `McpE2ETests.pas`. The
projects are written by the tests into a scratch directory; every read and build
is a real MSBuild run with the Delphi that compiled the suite.

- `TDelphiChoiceTests`: names of a version ("12", "12.3", "BDS 23.0"), and the
  order of the evidence with three made-up installations: request, settings file,
  only one installed, the built program, `ProjectVersion`; uncertain when they
  contradict each other or do not decide. The compiler version read from the
  image of the running suite.
- `TDebugBuildOptionsTests`: an option added, a wrong value replaced, an override
  for one platform corrected, a configuration without a group given one; in each
  case the rest of the text is unchanged, byte for byte.
- `TBuildMessageTests`: compiler and MSBuild messages, English and Italian.
- `TDelphiProjectTests`: defaults and paths in a directory with an accent,
  spaces, `&`, `%`, `$(x)`, `;` and apostrophes; unknown platform or
  configuration; run parameters and host application; `launch.json`
  configurations of the project; encoding, line ends and a read-only file when
  options are written; the IDE's variables (passes without checking on a machine
  whose IDE has none); a build with the options is debuggable; both platforms
  built into one directory are refused at launch; a compile error with file, line
  and code; `{$LIBSUFFIX}` (AUTO and a literal, in the `.dproj` or only in the
  source) against the name of the package really built, and several values under
  conditions.
- `FromAProjectAlone_ToAStopWithValues`: through the server with a `ddk.exe` that
  does not exist: describe, launch refused, configure (preview, apply), build and
  launch to a breakpoint on Win64 and Win32, `profile_run`, `coverage_reference`.
  Found while writing it: the options were looked up on the default platform
  only, and Win32 stayed without `.rsm`.
- `Build_InTheBackground_WaitAndCancel`, `ProjectArgument_Refusals`.
- `ProjectPath_WithDdkInstalled_WhoAnswers`: with a stand-in `ddk.cmd`, a path
  alone and a `.dpr` without `.dproj` are described by DDK, a path with a
  platform by the `.dproj`; a DDK without the command is passed over, its other
  errors are returned. The real `ddk.exe` is not run by any test.

Not covered: Delphi versions before 11, a Community Edition (its message is
matched from public reports), and a build that fails with F2039.

## What the suite does NOT prove (2026-08-08)

Coverage-honesty notes. Each records a place where a green run is weaker evidence
than it looks, so that a future session does not read the suite as a guarantee it
never gave. Recovered from `TASK_RESUME.md` when that file was cut back.

- **The step-at-an-exception refusals are covered only for the cases the fixture
  can produce.** Section V proves the two x86 constructs and the "all provable"
  x64 paths. Three refusal branches have NO fixture: an x64 frame that CAN
  receive the exception and declares a **non-Delphi** language handler while
  still having a source line (every such frame in the fixtures is `ntdll` /
  `kernelbase`, which has no source and is therefore skipped rather than refused
  on); an x64 scope table that fails validation; and "no frame protects this code
  at all" — Delphi's generated main block always installs an unconditional
  `except`, so the walk always finds one. Those three are correct by
  construction against `EH_FORMAT_NOTES.md`, not by test.
- **The `smToHandler` re-fire guard is belt-and-braces and is not what the green
  suite proves.** With the exception delivered the faulting instruction is not
  re-executed, so the loop is structurally gone; the guard exists for the case
  where the planted block is never reached and the same exception arrives again
  (a loop in the debuggee's own code). No fixture produces it.
- **A step whose planted block is never reached does not stop at all.** If the
  first receiving frame's `on` clause does not match — possible only when a
  frame's scope entry covers the PC but its clause table is exhaustive against
  the raised class — the exception passes on to a frame the plan did not cover
  and the step runs free until the next breakpoint or exit. It is not a WRONG
  answer, but it is not a refusal either, and nothing in the suite exercises it.
- **`Win32_RecordAndDynArrayExpansion_MatchWin64` asserts cross-bitness PARITY of
  the result, not that the live-RTTI path served it.** The record could have been
  expanded through TD32 members instead. The RTTI table-walk fixes
  (`TFieldExEntry`, `TRecordTypeField`, `tkDynArray` `elType2`, the parent-info
  walks) are correct by construction against the RTL's own declarations in
  `System.TypInfo` — not by test. It is nonetheless the guard the suite is credited
  with for the whole pointer-width RTTI sweep.
- **The x86 field failure condition cannot be reproduced here.** It needs a caller
  in a module dbghelp knows nothing about, and dbghelp knows every test module.
- **`HandleSmOverStep`'s entry-RSP handling is defensive, not covered.** Stepping
  over from the RAW function-entry address is no longer reachable — neither a
  breakpoint nor a step-into parks there.
- **The "symbols still indexing" retry path has no fixture and cannot get one.**
  The window is real at a `stopAtEntry` stop, but the frames blank there are
  `kernel32.dll` / `ntdll.dll` — genuinely `saNoSymbols` — so no name was ever
  observed to appear on retry. The fixture MAP index finishes far faster than any
  frame it would resolve is needed.
- **A named-frame-count improvement cannot be measured in the fixtures.** Every
  fixture stop has a breakpoint in the module it stops in, and the conservative
  `ContainsSourceFile` makes any breakpoint load every module, so old and new code
  behave identically.
- **The live-attach test is gated by `HaveDebugPrivilege` and silently SKIPS when
  not elevated.**
- **`SkipIfNoRsm(reason)` skips ONLY the mono scenario** under `NO_RSM=1`; BPL and
  RSM-on mono still execute, so a green `NO_RSM` run is not proof that those
  capabilities work without RSM.
- **A green `RunTests.exe` proves the disassembly SEAM, not decoder
  coverage.** `DisassemblerTests.pas`'s positive-decode tests (increment 3)
  check four known instructions on each bitness -- real, but tiny. The
  actual coverage claim ("Zydis agrees with an independent oracle at scale")
  comes from `DevTools\DisasmCoverage.exe`, a separate measurement tool that
  is NOT part of `RunTests.exe` and does not run on every suite invocation
  -- its numbers are only as current as the last time someone re-ran it
  (`DISASSEMBLY_PLAN.md` "Verified in increment 3 — Half B" records when).
  Within that tool's own numbers: the export-anchored methodology (used for
  `rtl290.bpl`/`vcl290.bpl`, which ship with no debug info) has an
  UNVERIFIED span end, so its `length`-divergence count is dominated by
  spans running into data past a short routine's real end, not decoder
  disagreement -- stated in the tool's own output, not silently absorbed
  into a clean-looking percentage. And a single UNSAMPLED full sweep of the
  largest binary surfaced a genuine dumpbin-side scale artifact (478 083
  `boundary` divergences that vanish at a 33% sample of the SAME binary) --
  a reminder that the oracle itself can have limits worth measuring, not
  just the thing being checked against it.
- **The extension and installer tests (2026-10-21) run against stand-ins, not
  against a real VS Code or a real Claude Code.** They are outside
  `RunTests.exe`: `install\extension-tests\run.bat` (Node) and
  `scripts\smoke_test_setup.bat` (run by `build_setup_zip.bat`). In
  `test-claude-lifecycle.js` the `claude` CLI is a fake whose `mcp get` prints
  the format of Claude Code 2.x and whose `plugin ... --json` commands answer
  as CLI 2.1.358 was measured to (a last JSON line with `outcome`), so a change
  in that output would pass here and break `registeredCommandFrom` or
  `syncClaudePlugin` for real. It covers the move to the plugin: nothing there,
  an earlier registration on the stable copy (removed only after the install),
  one on a development build (kept, reported), a failed install (nothing
  removed, asked again), an update, and once per install. The real CLI ran it
  once by hand in a separate `CLAUDE_CONFIG_DIR` (2026-12-30); the uninstall hook runs against a real
  temporary profile but is called directly, so no test proves that VS Code
  invokes `vscode:uninstall`: that was observed once by hand (VS Code 1.142, a
  CLI uninstall in an isolated profile, hook run at the second start; the UI
  uninstall path was not measured, see `TRAPS.md` "Releases"). The smoke test
  uses stand-in `claude.cmd` / `code.cmd` (`scripts\setup-smoke\`) with a
  sandboxed `USERPROFILE` / `LOCALAPPDATA` / `APPDATA`: it proves what
  `Setup.exe` asks of the CLIs, not what the real CLIs do with it.

### Fixture-design rules that follow from the above

- **An argument containing ZERO BYTES silently makes an over-wide read look
  correct.** `Win32_StepOver_AdvancesWithinTheSameFrame` could never have caught
  the over-wide return-address read: it steps over
  `W.StepIntoProbe(1234, 'probe-str', 2.5)`, where on x86 the first three
  arguments travel in EAX/EDX/ECX and the fourth pushed value is the Double 2.5,
  whose low 4 bytes are ZERO — so an 8-byte read of a 4-byte slot produced the
  RIGHT address by accident. The replacement fixture `RunStepOverStackArg` passes
  `Integer($5EEDBEEF)` precisely so that every byte is non-zero. Apply this to
  every width or bitness regression fixture; the host-vs-target pointer-width class
  of bug is explicitly expected to recur.
- **`RunMainObjectScenarioPortable` runs only inside the BPL on purpose.** In the
  exe the `.dpr` MAIN_* block already exercises those markers, and running the
  portable proc there as well flips the `MAIN_GCOUNTER`-before-`STUFF_PUBBUMP`
  first-hit order that `Test_Bug16` depends on. Do not "tidy it for parity".

See `TRAPS.md` for the operational rules around running the suite.
