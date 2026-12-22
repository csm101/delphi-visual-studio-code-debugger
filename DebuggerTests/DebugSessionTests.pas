unit DebugSessionTests;

// Protocol-free tests for the TDebugSession core facade. These construct a
// TDebugSession directly (NO DAP client, NO JSON) and drive it against the same
// TestTarget.exe fixture the DAP suite uses. They are the primary regression net
// for the reusable core that both the DAP and MCP frontends sit on.

interface

uses
  DUnitX.TestFramework;

type
  // Win32 target support. Deliberately a SEPARATE fixture rather than a
  // bitness subclass of TDebugSessionTests: most of those 49 tests inspect
  // variables, which a 32-bit target cannot do yet, so subclassing would land a
  // large block of red that says nothing. This fixture covers exactly what x86
  // run control claims to do, and grows as capability lands.
  //
  // The 32-bit target is the SAME sources built with dcc32 (see
  // build_target.bat), so any behavioural difference is the debugger's, not the
  // fixture's.
  [TestFixture]
  TWin32RunControlTests = class
  private
    function RepoRoot: string;
    function TargetDir: string;
    function Win32Exe: string;
    function Win32Map: string;
    function Win32Rsm: string;
    function Win64Exe: string;
    function Win64Map: string;
    function Win64Rsm: string;
    function MarkerLine(const SourceBaseName, Marker: string): Integer;
    function MarkerLineInFile(const SourcePath, Marker: string): Integer;
  public
    // A breakpoint on a 32-bit target must bind and fire, and report the line
    // the user asked for.
    [Test] procedure Win32_Breakpoint_BindsAndFires;
    // The final `end.` of a unit is a line record that points at DATA on a
    // 32-bit image. A breakpoint there used to bind, report verified and write
    // its $CC into the data; the program then looped on an access violation.
    // It must be refused, say so, and leave the program able to run to its end.
    // Twice, because the verified state is decided on two different paths: at
    // once for a breakpoint set at a stop, and at the first module event for one
    // set before the process exists.
    [Test] procedure Win32_BreakpointOnAUnitsFinalEnd_SetAtAStop_IsRefusedAndTheProgramRuns;
    [Test] procedure Win32_BreakpointOnAUnitsFinalEnd_SetBeforeTheProcess_IsRefusedAndTheProgramRuns;
    // The same refusal with the decoder made unavailable: the routine analysis
    // has nothing to say, and the zero-byte test of 0.9.3 must still refuse.
    [Test] procedure Win32_BreakpointOnAUnitsFinalEnd_WithoutTheDecoder_FallsBackToTheZeroByteTest;
    // Handler-scoped `$exception` is x64-only, and the 32-bit answer has to be
    // a stated limitation rather than an empty Locals row. A row that simply
    // never appears is indistinguishable from a bug from the outside, so the
    // x64 control here proves the feature works at the same marker while the
    // 32-bit side proves the refusal SAYS why.
    [Test] procedure Win32_BareHandlerException_RefusesWithAReason;
    // The call stack must unwind past the recursion into the caller chain --
    // this is what StackWalk64 with IMAGE_FILE_MACHINE_I386 buys.
    [Test] procedure Win32_CallStack_UnwindsPastRecursion;
    // The strongest of the three: the SAME marker on both bitnesses must give
    // the same function names in the same order. It catches a demangler
    // regression, a stack-walk regression and a symbol-resolution regression
    // without asserting any hardcoded name.
    [Test] procedure Win32_StackFrameNames_MatchWin64;
    // The freeze-for-step lives in the shared base class, so the cross-thread
    // wait deadlock is checked on this bitness too.
    [Test] procedure Win32_StepOver_CallWaitingOnAnotherThread_Completes;
    // Structural invariants of the walk itself: a frame's PC is CODE and a
    // caller's frame sits at a HIGHER address than its callee's. dbghelp's i386
    // unwind broke both in the field, returning a stack address as the caller's
    // PC and losing the real caller with it.
    [Test] procedure Win32_CallStack_FramesAreCodeAndFramePointersAscend;
    // The two halves of the Delphi/OS boundary on a WOW64 stack, which failed in
    // opposite directions and hid each other.
    //
    // The tail was TRUNCATED: a frame was only accepted if dbghelp claimed a
    // module for its address, and for the 32-bit kernel32/ntdll of a WOW64
    // target dbghelp claims none -- so every stack stopped at the last framed
    // Delphi routine and the OS frames were dropped. That was recorded as an
    // inherent i386 limitation; it was this test being absent.
    //
    // And the tail was FABRICATED: below the OS frames dbghelp offered one more
    // address inside the target, which application code cannot be the caller of
    // the OS thread starter. It survived because the proof that rejects it needs
    // to decode the instruction ending at that address, and the address was a
    // function ENTRY -- no boundary exists before it inside its own routine.
    //
    // Coverage is honest about its limits: the truncation half FAILS on this
    // fixture without its fix (measured), the fabrication half does NOT -- it
    // needs a stale stack word that lands exactly on a function entry, which no
    // fixture can be made to produce on demand. That half is measured against a
    // real BPL-loading application and is guarded here only against regression.
    [Test] procedure Win32_CallStack_ReachesTheOsFramesAndEndsThere;
    // Reaching the OS frames is half the job; SAYING what they are is the other
    // half. No debug info exists for ntdll or kernel32 on a machine with no
    // symbol server, so those frames used to arrive correct and anonymous and
    // the UI had nothing to show for them but an address. Their export
    // directories name them, on both bitnesses.
    [Test] procedure CallStack_OsTailFrames_AreNamedFromExports;
    // Field test, Vega (docs/TEST_CATALOG.md, "AY"): a frame in a system BPL
    // without line info read `vcl290.bpl!@Vcl@Controls@TControl@Click$qqrv+$78`.
    // Delphi export names, dcc32's and dcc64's as they are in the shipped
    // vcl290.bpl / rtl290.bpl, read as the routine is written; any other name
    // is left as it is.
    [Test] procedure ExportNames_OfDelphiPackages_AreShownAsWritten;
    // A WOW64 process has BOTH loaders mapped and the 64-bit debug loop is told
    // about all of them, so the 64-bit ntdll used to arrive under the same file
    // name as the 32-bit one the target actually executes and overwrite it in a
    // name-keyed registry. A 32-bit session keeps only its own bitness; the
    // 64-bit control must keep everything, since the same test read backwards
    // would discard a legitimately low-based module.
    [Test] procedure Modules_Win32Session_ExcludesTheWow64Layer;
    // `$lasterror` / `$laststatus` come out of the stopped thread's TEB. The
    // fixture makes an API fail and records the Win32 half itself, so the test
    // compares the debugger's cross-process read against what the target saw.
    // That comparison is the point on a WOW64 target, where two TEBs exist and
    // the one the OS reports for the thread is NOT the one the 32-bit code
    // writes to.
    [Test] procedure LastError_MatchesWhatTheTargetItselfSaw;
    // A frame says `EdgeFactorial(N: 3)`, not just `EdgeFactorial`. Asserted on
    // the recursion fixture because it is the shape where the VALUES are the
    // whole content of the stack: every frame is the same routine, and only its
    // argument tells them apart.
    [Test] procedure CallStack_Frames_CarryTheirArgumentValues;
    // A breakpoint placed on a routine's `begin` line resolves to the routine's
    // ENTRY, where the prologue has not spilled Self or the by-register
    // parameters yet, so every local reads the CALLER's frame. Both bitnesses
    // must report the values actually passed.
    [Test] procedure BreakpointOnBeginLine_ReportsPassedParameters;
    // The hidden var-out result pointer sits after Self on Win64 but LAST on
    // Win32; a string-returning method that also takes an argument is the only
    // shape where the difference shows.
    [Test] procedure StringArgToStringReturningMethod_WorksOnBothBitnesses;
    // The other three families that travel through that same hidden slot: a
    // Variant (the slot holds a TVarData BY VALUE, not a data pointer), a
    // record too large for a register, and a dynamic array. The 64-bit suite
    // covers them one by one; nothing covered them on a 32-bit target, where
    // the slot moves to the end of the argument list and TVarData is 16 bytes
    // rather than 24. A miss here renders the slot's ADDRESS instead of the
    // value, which reads as a plausible pointer rather than as an error.
    [Test] procedure VarOutReturns_DecodeOnBothBitnesses;
    // Indexing past the end of a dynamic array returned a plausible NUMBER
    // rather than an error, and a negative index returned the array's own
    // length field. The bounds check existed but was skipped for any base whose
    // type name began with `^` -- which is how TD32 renders every dynamic
    // array, there being no dyn-array encoding in the format. The negative
    // control is an open-array parameter, which genuinely has no length header
    // and must keep indexing without one.
    [Test] procedure ArrayBounds_AreEnforcedOnBothBitnesses;
    // An array of RECORDS was walked with a pointer-sized stride, because the
    // element-size helper fell back to pointer size for every type name it did
    // not recognise as a primitive. Element 0 read correctly and every later
    // element landed inside its neighbour. The control is an array of class
    // instances, whose elements genuinely ARE pointer-sized.
    [Test] procedure RecordArrayStride_IsTheRecordWidthOnBothBitnesses;
    // A type declared INSIDE a routine is mangled by dcc32 as the routine's
    // full name plus `@TypeName`, and the demangler truncated at the signature
    // marker -- so every such type was named after its enclosing procedure.
    // Enums and sets lost their identity with it: the formatter had no enum to
    // look up and printed raw ordinals. dcc64 emits a plain name and never
    // showed this.
    [Test] procedure NestedTypeNames_ResolveOnBothBitnesses;
    // `P^` on a pointer-to-RECORD read 8 bytes into RawValue and left Address
    // at zero, so the record rendered as `$0 (TPackedRec)` and none of its
    // fields could be found -- the field resolver works from the address. A
    // record is an aggregate: it is addressed, not lifted into a value slot.
    // Also covers the caret-less form Delphi allows, `P.Field`.
    [Test] procedure PointerToRecord_DereferencesAndFindsFieldsOnBothBitnesses;
    // Nothing could be read or called through an interface reference: debug
    // info emits no member list for an interface type, and the reference
    // addresses a hidden field inside the implementing object rather than the
    // object, so it is not recognised as a class instance either.
    [Test] procedure InterfaceMembers_ResolveThroughTheObjectOnBothBitnesses;
    // Member access on an already-failed base discarded the reason for the
    // failure. `ArrRec[2].A` reported that no field `A` was found rather than
    // that the index was out of bounds, and `E.ClassName` on an unresolved `E`
    // reported a NUMBER read from wherever it landed. The exception handler is
    // in here too: the same expressions must work once the frame really does
    // hold an `E`.
    [Test] procedure FailedBaseKeepsItsDiagnosisOnBothBitnesses;
    // Writing a variable. A WideString was written as a Delphi string through
    // the WRONG RTL helper, so half of it was lost on read-back, and every
    // negative value was rejected outright because the literal parser only
    // accepted unsigned digits.
    [Test] procedure VariableWrites_RoundTripOnBothBitnesses;
    // Conditional and hit-count breakpoints were covered on the 64-bit target
    // only. Both evaluate an expression in the debuggee before deciding to
    // stop, so both depend on the 32-bit locals and calling convention.
    [Test] procedure ConditionalBreakpoints_StopAtTheRightIterationOnBothBitnesses;
    // Variables captured by an anonymous method live in a hidden $ActRec object.
    // Each field was read eight bytes wide regardless of target, so on Win32 a
    // captured string picked up its neighbour and rendered as a read failure.
    // They were also listed but not resolvable by NAME, on either bitness.
    [Test] procedure ClosureCaptures_ReadAndResolveOnBothBitnesses;
    // A record has no scalar value, but the locals list rendered its first
    // bytes as one: a packed record holding 1/2/3 was listed as 513. The watch
    // path already showed `$addr (TypeName)`, so the same variable read
    // differently depending on where you looked at it.
    [Test] procedure RecordLocals_ShowTheirTypeOnBothBitnesses;
    // Multi-dimensional arrays, and the Variant auto-recovery that misfired on
    // one of their elements: the FIRST element of a static array shares its
    // address with the whole array, and a slot that big was converted to a
    // Variant on size alone, so a plain zero displayed as `<empty>`.
    [Test] procedure MultiDimArrays_ReadAndBoundCheckOnBothBitnesses;
    // ATTACHING to an already-running process was covered on the 64-bit target
    // only, yet it is the flow used to debug a design package inside the IDE.
    // A 64-bit adapter attaching to a WOW64 process has to get the initial
    // break, module enumeration and PE32 parsing right before anything else
    // works, so the assertion covers locals as well as the stop location.
    [Test] procedure Attach_ToRunningTarget_StopsWithLocalsOnBothBitnesses;
    // The runtime RTTI field-table walk assumed a 10-byte header, which is
    // 2 + a POINTER: correct on x64, four bytes too many on x86. That shifted
    // the whole walk, so a 32-bit target produced field names made of unrelated
    // memory and offsets like -2025889729. It also matters for generics: RTTI
    // is the only source that knows a `TList<Integer>`'s element type, because
    // dcc32 emits the generic un-instantiated.
    [Test] procedure RttiFieldTable_ReadsRealFieldsOnBothBitnesses;
    // A `var` parameter's slot holds a POINTER to the caller's storage. Only
    // RSM records that a parameter is by-reference; TD32 calls every symbol a
    // local. Whichever provider happened to be the base therefore decided, and
    // it differs by bitness -- so x86 displayed the pointer (a stack address)
    // where x64 displayed the value.
    [Test] procedure VarParameters_ShowTheValueOnBothBitnesses;
    // Evaluating in a CALLER frame, which every "click a stack frame and look
    // at its locals" interaction depends on. Uncovered on either bitness until
    // now; no defect found, but the x86 stack walk is a different
    // implementation from the x64 one, so the coverage is not redundant.
    [Test] procedure FrameScopedEvaluation_SeesTheRightLocalsOnBothBitnesses;
    // Writing a FIELD of an object, which is a different path from writing a
    // local: it goes through the expansion handle, and the refresh afterwards
    // reads the field at its own width. Covered on the 64-bit target only until
    // now, and a string field additionally exercises the RTL assignment helper.
    [Test] procedure SetFieldVariable_WritesAndReadsBackOnBothBitnesses;
    // A logpoint evaluates its message IN the debuggee and resumes without
    // stopping, so it depends on the 32-bit locals reader and on run control
    // continuing correctly. Covered on the 64-bit target only until now.
    [Test] procedure LogPoints_EmitTheirMessageWithoutStoppingOnBothBitnesses;
    // A program main-block local whose RSM type id resolves to nothing useful
    // must carry NO type rather than a confidently wrong one -- it used to be
    // reported as `EPrivilege` on x86 and `RunClosureParamSampler$2$Intf` on
    // x64, whichever name sat at the bogus index.
    [Test] procedure MainBlockLocals_NeverCarryAnInventedTypeOnBothBitnesses;
    // A session owns what it LAUNCHED: freeing it must not leave the debuggee
    // running with nothing able to control it.
    [Test] procedure FreeingASession_TerminatesWhatItLaunchedOnBothBitnesses;
    // The user's field report, reproduced: stopped in a callback the RTL calls,
    // the 32-bit stack LOSES the routine that set the callback up. x64 shows
    // CompareNames <- QuickSort <- CustomSort <- RunRtlCallback <- ...; x86
    // shows the same but with RunRtlCallback simply absent.
    //
    // Cause: `TStringList.CustomSort` is FRAMELESS, so the link from its callee
    // steps straight over it to RunRtlCallback's frame, and RunRtlCallback's own
    // return address was never stored anywhere. dbghelp does not know the frame
    // either. The walker now identifies the missing routine from the frame ABOVE
    // (a direct call names its target) and confirms which skipped stack word is
    // its return address by DECODING, requiring the match to be unique.
    [Test] procedure StackAcrossRtlCallback_KeepsTheCallerOnBothBitnesses;
    // On x86 a routine's frame is not established until `push ebp; mov ebp,esp`
    // has run, and a Delphi constructor's compiler-generated preamble is already
    // attributed to the routine's first source line -- so stopping there leaves
    // EBP pointing at the CALLER's frame and the chain walk produces a single
    // frame. The walker recovers the pushed return address from the top of the
    // stack, and that recovery is only sound because it PROVES the word follows
    // a call. This is the test for that path; it had none, which is how a
    // recovery that accepted `push offset @@handler` went unnoticed.
    [Test] procedure StoppedInCtorPreamble_StackStillReachesTheCallerOnBothBitnesses;
    // A threadvar has NO address in the image. The MAP's TLS segment resolves to
    // a zero base on both bitnesses -- Win32 prints Start as 0, Win64 prints the
    // preferred base, which subtracts to the same thing -- so resolving one like
    // an ordinary global lands inside the PE HEADERS and reports those bytes as
    // the value. Silently wrong, and indistinguishable from a real read.
    //
    // The assertion is deliberately two-sided: the debugger may say it cannot
    // read the variable, or it may report the right value, but it must not
    // report a WRONG one. That keeps the test valid both now and after the
    // runtime TLS resolution (TEB -> ThreadLocalStoragePointer) is implemented.
    [Test] procedure ThreadVar_IsNeverSilentlyWrongOnBothBitnesses;
    // A release-shaped build -- detailed MAP, no embedded debug info -- gives an
    // ADDRESS for a global but no TYPE, and with no type there is no width. The
    // reader fell back to a full pointer's worth and folded the following,
    // packed globals into the value: a `Byte` holding 5 read back as
    // -1091589627 on both bitnesses. The read is now bounded by the distance to
    // the next symbol, which is a fact from the MAP rather than an assumption.
    [Test] procedure TypelessGlobals_ReadTheirOwnBytesOnBothBitnesses;
    // GitHub issue #12, live. A MAP-only target whose .text exceeds 4 MB: the
    // detailed map's unit offsets pass the preferred base, and the MAP reader
    // took one for segment 1's base, so every breakpoint was reported verified
    // and none was ever hit. The fixture also has the program's main block in a
    // second "Line numbers for" section of the .dpr (.itext on Win32), which
    // the reader used to ignore. Both breakpoints must bind, be HIT in order,
    // and report the right file and line -- on both bitnesses. A step-into on
    // the way must land in the target unit: on Win32 the filler's `end.`
    // record lies 4 bytes inside it and used to be shown instead.
    [Test] procedure MapOnlyBigText_BreakpointsAreHitWithTheirSource;
    // A step that lands on a line carrying a breakpoint, then continue: the
    // session stopped AGAIN on that breakpoint at once, having executed
    // nothing (both bitnesses). Continue must run on to the next breakpoint --
    // after a step over and after a step into alike.
    [Test] procedure ContinueFromAStepThatLandedOnABreakpoint_RunsOn;
    // One routine called from two sites of the same frame, with a breakpoint in
    // it: both stops have the same thread, RIP and RSP -- the key of the
    // engine's per-stop frames cache -- and the second stop served the first
    // one's frames, naming the FIRST call site as its caller.
    [Test] procedure CallStack_SameRoutineFromTwoCallSites_ShowsEachCaller;
    // The MCP server keeps an ended session until the next launch, so whatever
    // the session holds open stays open: rebuilding the target failed with
    // F2039 until the server was killed. A session must let go of the
    // debuggee's files once the debuggee is gone -- after it runs to its end and
    // after it is terminated -- while the session object itself lives on.
    [Test] procedure SessionEnd_ReleasesTheDebuggeeFiles;
    // A routine name is not a variable: there is nothing at its address to read
    // as a value, only its machine code. Reading it anyway produced numbers like
    // 1796744703 -- which is `FF 25 18 6B`, the first four bytes of an import
    // thunk -- presented as the symbol's value. Found in a real 32-bit VCL
    // application. The address is what a debugger should report for a callable.
    [Test] procedure ProcedureName_ReportsItsAddressNotItsCodeOnBothBitnesses;
    // `Obj.Member` must be scoped to Obj. A member lookup that missed used to
    // fall through to resolving the LEAF name on its own, so `Obj.Member` and a
    // bare `Member` became the same query and the receiver was discarded.
    // Measured on a live VCL form: `Self.HandleAllocated` and `HandleAllocated`
    // both answered 1362375204, because the VCL method name also exists as a
    // symbol and got read as data -- a number about an object that has no such
    // member.
    [Test] procedure MemberLookup_DoesNotFallBackToAGlobalOnBothBitnesses;
    // The locals reader labels an object with the class its VMT says it IS; the
    // evaluate path labelled it with the DECLARED type. Same object, two
    // answers, and nothing on screen to say which one to believe.
    [Test] procedure EvaluateNamesTheClassTheObjectIsOnBothBitnesses;
    // The opt-in raw stack sweep. It must find the routines the exact walk
    // found -- that is the floor, since those return addresses really are on
    // the stack -- while marking every result as a raw hit and offering no
    // frame pointer, because a raw hit is a POSITION and not a live frame.
    [Test] procedure RawStackScan_FindsTheChainAndSaysItIsRaw;
    // `evaluate` must report a local's DECLARED type. RSM mis-resolves type ids
    // past its import table and once answered `ICounter` with
    // `TClassHelperBaseClass` (x64) / `TContainedObject` (x86); the variables
    // view was moved onto TD32 for that reason, but the evaluator was never
    // measured. It is now, and this pins the result.
    [Test] procedure EvaluateReportsDeclaredTypesOnBothBitnesses;
    // Delphi's LEXICAL scoping: standing in a nested procedure, the enclosing
    // routine's variables are reachable by bare name. On Win32 the entire
    // parent scope was missing -- the locals list showed only the nested
    // routine's own `S`. Distinct from FrameScopedEvaluation_..., which selects
    // the parent FRAME explicitly and worked on both bitnesses all along.
    [Test] procedure NestedProc_SeesTheParentScopeOnBothBitnesses;
    // TD32 flattens a dynamic array to `^T`, which is exactly how a genuine
    // typed pointer reads, so the renderer used to decide by looking at whether
    // the pointed-to bytes resembled an array header. A real pointer aimed at a
    // live array's data passes that -- it IS a real header -- and the value came
    // out with the wrong element type and a stride past the buffer. The kind now
    // has to be stated by the provider that owns the type table.
    [Test] procedure DynArrayRendering_NeedsAStatedKindOnBothBitnesses;
    // TD32 stores globals mangled, and dcc32 mangles Borland-style where dcc64
    // mangles Itanium-style; only the latter was decoded, so NO unit global
    // resolved on a 32-bit target.
    [Test] procedure UnitGlobals_ResolveOnBothBitnesses;
    // Stack locals. Covers the x86 prologue decoder (`add esp,-N` rather than
    // `sub esp,N`, `mov ebp,esp` before the allocation) and the zero offset
    // bases that follow from it. Compared against x64 rather than asserted
    // literally, for the same reason as the frame names.
    [Test] procedure Win32_Locals_MatchWin64;
    // Object expansion: the VMT header (is this a class instance, what class),
    // the field table, and the width of every pointer-shaped field read. A
    // 32-bit target reading those 8 bytes wide splices the neighbouring field
    // into the high half and yields an address outside its own range, so a
    // string field renders as a read failure rather than an error.
    [Test] procedure Win32_ObjectFields_MatchWin64;
    // Expression evaluation, including a getter-backed property. That last one
    // is the sharpest test of the calling convention available: it hijacks the
    // stopped thread, runs real code in the debuggee with arguments placed the
    // way Delphi's 32-bit `register` convention expects, and reads the result
    // back out of EAX.
    [Test] procedure Win32_Evaluate_MatchesWin64;
    // The whole float family, because Win32 returns ALL of it on the x87 stack
    // -- Currency included, which Win64 instead returns as a scaled Int64 in an
    // integer register (measured: DevTools\Win32FloatAbiProbe). The debugger
    // converts the 80-bit register to Double bits on the way out, and two types
    // need that undone again: a Single otherwise reads as the low half of a
    // Double (i.e. 0), and a Currency as a nonsense trillions figure. Both
    // failure modes produce a plausible wrong NUMBER rather than an error,
    // which is why the values are asserted against the literals the getters
    // return rather than merely compared across bitnesses.
    [Test] procedure Win32_FloatFamilyReturns_MatchTheDeclaredValues;
    // The x87 stack is only eight registers deep, and a float-returning callee
    // leaves its result on it -- popping that is the CALLER's job, and the
    // capture stub is not the caller. What discards it is the synthetic-call
    // pump restoring a thread context saved with CONTEXT_FLOATING_POINT. Drop
    // that one flag and every float evaluation leaks a slot, with nothing going
    // wrong until the eighth. Ten evaluations in a single session is past the
    // wrap point, so this fails if that restore is ever weakened.
    [Test] procedure Win32_RepeatedFloatEvaluations_DoNotExhaustTheX87Stack;
    // Two float types do not fit the 8-byte slot every value is decoded into:
    // Extended is 10 bytes of x87 on Win32 (though a plain Double on Win64), and
    // Real48 is the 6-byte pre-8087 software float on both. Reading either at
    // the wrong width fails silently and spectacularly -- taking 8 of an
    // Extended's 10 bytes keeps the mantissa and drops the exponent, which
    // reported 2.75 as -1.7E-77.
    [Test] procedure Win32_WideFloatLocals_ReadTheirFullWidth;
    // Records and dynamic arrays are expanded by walking the DEBUGGEE's own
    // RTTI tables, whose every entry is pointer-width: TRecordTypeField is
    // 2*ptr+1 bytes, not a constant 17, and tkDynArray's elType2 sits at
    // 8+ptr, not a constant 16. Object-field expansion did not catch this
    // because it takes a different table, so these two shapes need their own
    // cross-bitness check.
    [Test] procedure Win32_RecordAndDynArrayExpansion_MatchWin64;
    // The write direction of the same problem. Setting a variable encodes the
    // new value into the TARGET's representation, and the generic encoder emits
    // 8 bytes of IEEE double for anything it calls a float -- which for a
    // 10-byte Win32 Extended leaves the sign and exponent bytes holding the
    // variable's PREVIOUS contents, and for a 6-byte Real48 is not even the
    // same format. The readback here goes through target memory, so it is a
    // genuine round trip rather than an echo of what was requested.
    [Test] procedure Win32_SetWideFloatLocals_RoundTrip;
    // Passing arguments INTO a call the debugger injects. Delphi's 32-bit
    // `register` convention treats argument classes very differently -- only a
    // non-float that fits 32 bits competes for EAX/EDX/ECX, everything else
    // goes on the stack at 4, 8 or 12 bytes and consumes no register slot --
    // so a single test method takes one of each, interleaved with ordinals, and
    // weights them by distinct powers of two. Any argument landing in the wrong
    // place changes the total, and the deficit names it.
    [Test] procedure Win32_SyntheticCallArguments_MatchWin64;
    // A Delphi exception stop must name the class and carry the message on both
    // architectures. Reading either means walking the raised object's VMT, and
    // the VMT slot offsets plus the pointer width are bitness-specific -- a
    // 64-bit read on a 32-bit target lands nowhere, and the whole stop degrades
    // to a bare "Delphi exception at ...": no class, no message, no $exception
    // pseudo-local (it is only published once the class read succeeds), and
    // therefore no working exception-type filters.
    [Test] procedure Win32_ExceptionStop_NamesClassAndMessage;
    // Stepping. Inherited from the architecture-neutral base, but it rides on
    // SetThreadTrapFlag and the WOW64 single-step status code, both of which
    // are 32-bit specific -- and STATUS_WX86_SINGLE_STEP was measured rather
    // than assumed, so it deserves a test that actually steps.
    [Test] procedure Win32_StepInto_LandsInTheCallee;
    [Test] procedure Win32_StepOver_AdvancesWithinTheSameFrame;
    // Step over a call whose FOURTH argument goes on the stack, i.e. directly
    // above the return address the CALL pushes. Reading that return address at
    // host width splices the argument into its high half and the run-to-return
    // breakpoint is planted nowhere, so the step never completes.
    [Test] procedure Win32_StepOverCallWithStackArgument_LandsOnTheNextLine;
    // The DR6 disambiguation, on a WOW64 target: same three scenarios as the
    // x64 fixture, reaching the debug registers through Wow64Get/SetThreadContext.
    [Test] procedure Win32_DataBp_StepCompletesWithWatchpointArmed;
    [Test] procedure Win32_DataBp_HitDuringStep_IsNotReportedAsStepCompletion;
    [Test] procedure Win32_DataBp_HitOnTheSteppedInstruction_StillCompletesTheStep;
    // Increment 3, WOW64: per-thread replication reached through
    // Wow64Get/SetThreadContext must hold exactly as it does natively.
    [Test] procedure Win32_DataBp_WorkerThreadWrite_NamesTheWorkerThread;
    [Test] procedure Win32_DataBp_ThreadCreatedAfterArm_StillTrips;
    // Increment 4, WOW64: the session API's own address resolution + stop
    // routing must hold when debug registers are reached through
    // Wow64Get/SetThreadContext, not just the raw per-thread primitive.
    [Test] procedure Win32_DataBp_SessionApi_StopsWithOldNewAndThread;
    [Test] procedure Win32_DataBp_DuringSyntheticCall_AbortsEvaluation;
    // Increment 6, WOW64: a watchpoint scoped to a LOCAL's frame. Frame
    // identity is EBP + entry VA here rather than RBP, and the stack walk that
    // decides liveness is the x86 one -- neither is exercised by the x64 pair.
    [Test] procedure Win32_DataBp_LocalWatch_FiresWithOldNew;
    [Test] procedure Win32_DataBp_LocalWatch_GoesStaleWhenFrameExits;
    // An application split across runtime packages is this project's core use
    // case and the shape where debugger bugs have historically surfaced, so it
    // has to hold on both bitnesses rather than only x64. The breakpoint is
    // deferred here -- the package is not loaded when it is set -- so this also
    // covers binding a breakpoint to a module that arrives later.
    [Test] procedure Win32_Bpl_BreakpointInPackage_FiresWithLocals;
    // docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 6: SetRegisterByName had no WOW64
    // override (unlike ReadThreadRegisters, which does) -- unverified, not
    // provenly wrong. Measured (DevTools\Wow64RegWriteProbe.dpr): at a REAL
    // breakpoint the native GetThreadContext/SetThreadContext pair the base
    // class used actually aliases correctly with Wow64Get/SetThreadContext on
    // this Windows build, so this is a regression guard (must still hold with
    // the WOW64 override in place), not a RED control on its own --
    // Win32_SetRegister_ExtendedRegister_Refused below is the real one.
    [Test] procedure Win32_SetRegister_WritesAndReadsBack;
    // R8..R15 do not exist on x86 at any width. Before the fix the base
    // class's name matching accepted "R8" and reported success while writing
    // a register that means nothing on x86 -- a real, reachable defect,
    // confirmed RED without this fix.
    [Test] procedure Win32_SetRegister_ExtendedRegister_Refused;
  end;

  [TestFixture]
  TDebugSessionTests = class
  private
    // Verified-state transitions in the order the session reported them, as
    // 'file:line=True|False'. A subscriber is the only way to observe them:
    // the flip happens between two stops, with nothing to poll afterwards.
    FBpFlips: TArray<string>;
    procedure RecordBpFlip(const SourceFile: string; Line: Integer;
      Verified: Boolean);
    function RepoRoot: string;
    function TargetDir: string;
    function TargetExe: string;
    function TargetMap: string;
    function TargetRsm: string;
    function NoDebugExe: string;
    function TdsSampleExe: string;
    function HostExe: string;
    function HostMap: string;
    function HostRsm: string;
    function PackageSrc: string;
    function MarkerLineInFile(const SourcePath, Marker: string): Integer;
    function MarkerLine(const SourceBaseName, Marker: string): Integer;
  public
    [Test] procedure Launch_StopsAtBreakpoint;
    // An exception that escapes the pump ended the adapter and the MCP server;
    // their loops call PumpGuarded, which reports it and keeps the session.
    [Test] procedure PumpGuarded_AStopHandlerThatRaises_IsReportedOnceAndTheSessionGoesOn;
    [Test] procedure Locals_AtEvalBody_ExposeCaption;
    [Test] procedure Evaluate_FieldAccess_ReturnsValue;
    [Test] procedure Snapshot_HasLocationAndLocals;
    [Test] procedure ExpandVariable_Widget_ExposesFields;
    [Test] procedure ExpandVariable_NestedRecord;
    [Test] procedure Breakpoint_Condition_True_Stops;
    [Test] procedure Breakpoint_Condition_False_RunsToExit;
    [Test] procedure Breakpoint_Logpoint_EmitsAndContinues;
    [Test] procedure Breakpoint_HitCount_SkipsEarlyHits;
    [Test] procedure ExpandVariable_DynArray_Elements;
    [Test] procedure ExpandVariable_Widget_GroupsProperties;
    [Test] procedure ExpandVariable_PropertyGetter_RunsGetter;
    [Test] procedure ExpandVariable_IndexedProperty_IsLeaf;
    [Test] procedure ExpandVariable_VariantArray1D_Elements;
    [Test] procedure ExpandVariable_VariantArray2D_Elements;
    [Test] procedure Bpl_Breakpoint_InPackageUnit_Stops;
    // F22: ListBreakpoints (what the MCP frontend serialises) reported a
    // breakpoint as unverified even after the owning package had loaded and the
    // breakpoint had actually FIRED.
    [Test] procedure Bpl_ListBreakpoints_ReportsVerified_AfterPackageLoads;
    [Test] procedure Bpl_CallStack_ResolvesDeeperFrames;
    [Test] procedure Bpl_StackWalk_AfterEarlyWalk_ResolvesFramesAndStepsOut;
    [Test] procedure GetVariable_LocalAndExpression;
    [Test] procedure Attach_ToRunningTarget_Stops;
    [Test] procedure AttachConfig_ParsesSelectorAndPaths;
    // The IDE plugins write the launch configurations into a .code-workspace,
    // under "launch", and name the debug type "delphi". launch_from_config
    // accepted neither: it answered 'launch config has no "configurations"
    // array' for the workspace Hydra2 is debugged from.
    [Test] procedure LaunchConfig_ReadsACodeWorkspace;
    [Test] procedure LaunchConfig_AcceptsTheDelphiType;
    // The MCP set_breakpoint tool replaced the file's WHOLE set, so a second
    // breakpoint in the same file silently removed the first -- met live on
    // Hydra2, where an agent adds breakpoints one at a time.
    [Test] procedure SetBreakpoint_KeepsTheFileOtherLines;
    // A configuration joins ${workspaceFolder} to "/Win64/Debug/App.exe".
    // Windows opens such a path, but ExtractFileName does not split on '/', so
    // the main module was named "hydra_2/win64/debug/hydra2.exe" when Hydra2 was
    // launched from its .code-workspace.
    [Test] procedure Launch_ProgramPathWithForwardSlashes_NamesTheModuleByItsFile;
    // Step-0 superset additions (frontend-neutral core superset of the DAP needs).
    [Test] procedure Threads_StoppedThreadIsCurrent;
    [Test] procedure PerThreadStep_StepsOnlySelectedThread;
    // A stepped-over call that waits on ANOTHER thread must still return: the
    // step may not keep that thread frozen while the call runs. And when a
    // stepped-over call never returns, Pause must still break in.
    [Test] procedure StepOver_CallWaitingOnAnotherThread_Completes;
    [Test] procedure Pause_DuringStepOverThatNeverReturns_BreaksIn;
    // Step isolation holds across the stepped-over call by default: a busy
    // callee keeps the other threads frozen for its whole duration, a callee
    // blocked on a lock a frozen thread holds is released at once by Wait Chain
    // Traversal (and the log names the lock), 0 never releases, "none" never
    // freezes. The attribute resolution is pure and pinned separately.
    [Test] procedure StepOver_CpuBoundCallee_KeepsOtherThreadsFrozen;
    [Test] procedure StepOver_CalleeBlockedOnHeldCriticalSection_ReleasedByWaitChain;
    [Test] procedure StepOver_StrictIsolation_NeverReleases;
    [Test] procedure StepOver_IsolationNone_NeverFreezes;
    [Test] procedure StepIsolation_AttributeResolution;
    // The session-time switch: OFF makes the cross-thread handshake time out
    // where it completed before, ON makes the next one complete; turning it ON
    // during a stalled strict step releases that step; the reported state
    // follows the configuration and the switch.
    [Test] procedure StepIsolationRelease_ToggledOffThenOn_ChangesWhetherTheWaitTimesOut;
    [Test] procedure StepIsolationRelease_TurnedOnDuringAStalledStep_ReleasesIt;
    [Test] procedure StepIsolationState_FollowsConfigurationAndSwitch;
    // Hardware watchpoints share the single-step exception with the stepping
    // engine; these pin both directions of telling them apart. See the shared
    // scenario helpers for what each one exercises.
    [Test] procedure DataBp_StepCompletesWithWatchpointArmed;
    [Test] procedure DataBp_HitDuringStep_IsNotReportedAsStepCompletion;
    [Test] procedure DataBp_HitOnTheSteppedInstruction_StillCompletesTheStep;
    // Increment 3 (docs/DATA_BREAKPOINTS_PLAN.md): the per-thread allocator. A
    // single-threaded fixture would pass every one of these while the feature
    // stayed process-wide-on-one-thread by accident.
    [Test] procedure DataBp_WorkerThreadWrite_NamesTheWorkerThread;
    [Test] procedure DataBp_ThreadCreatedAfterArm_StillTrips;
    [Test] procedure DataBp_SlotExhaustion_RefusesTheFifth;
    [Test] procedure DataBp_CleanDetach_LeavesTargetUnarmed;
    // Increment 4 (docs/DATA_BREAKPOINTS_PLAN.md): the session API itself --
    // resolving an expression, arming through ApplyDataBreakpointCommand, the
    // NEW srDataBreakpoint stop reason, and old->new capture.
    [Test] procedure DataBp_SessionApi_StopsWithOldNewAndThread;
    [Test] procedure DataBp_SessionApi_RejectsLocalWithReason;
    [Test] procedure DataBp_SessionApi_SlotExhaustion_PerSpecResults;
    [Test] procedure DataBp_SessionApi_RemoveAll_StopsWatching;
    [Test] procedure DataBp_DuringSyntheticCall_AbortsEvaluation;
    // Increment 6 (docs/DATA_BREAKPOINTS_PLAN.md): watchpoints on LOCALS, which
    // increment 4 refused. GetDataBreakpointInfo derives the address and the
    // frame identity; the session retires the watchpoint at the first stop
    // where that frame is gone rather than watching reused stack.
    [Test] procedure DataBp_Info_OffersWriteAndReadWriteButNeverRead;
    [Test] procedure DataBp_Info_RefusesUnknownNameWithReason;
    [Test] procedure DataBp_LocalWatch_FiresWithOldNew;
    [Test] procedure DataBp_LocalWatch_GoesStaleWhenFrameExits;
    // F19: a step-into used to report at the callee's ENTRY address, before the
    // prologue had spilled the register arguments into their home slots, so Self
    // and every by-register parameter read as the CALLER's leftover frame bytes
    // -- with a correct-looking type and no warning.
    [Test] procedure StepInto_Method_ReportsSpilledSelfAndParams;
    // Wrong-place audit (2026-07-19): a frame INDEX is only meaningful together
    // with its thread. Selecting a frame the client took from ANOTHER thread's
    // stackTrace used to pair that index with the STOPPED thread's cached frames,
    // so the Variables panel showed a complete, plausible set of locals belonging
    // to a different thread.
    [Test] procedure SelectFrame_OnOtherThread_ReadsThatThreadsLocals;
    [Test] procedure Frames_RichFieldsPopulated;
    [Test] procedure SelectFrame_CallerLocalsDiffer;
    [Test] procedure Registers_HaveRipAndRsp;
    [Test] procedure ResolveSourcePath_ResolvesCoreUnit;
    [Test] procedure RemoveAllBreakpoints_ClearsPlantedInt3;
    // Address breakpoints (docs/DISASSEMBLY_PLAN.md increment 5): module+RVA
    // identity, deferred/rebound binding, refusal for an unattributable
    // address, and the unified ListBreakpoints surface.
    [Test] procedure AddrBp_MainExe_SetAtKnownAddress_StopsThere;
    [Test] procedure AddrBp_HitCondition_SkipsEarlyHits;
    [Test] procedure AddrBp_RefusedWhenAddressNotInAnyLoadedModule;
    [Test] procedure AddrBp_ListBreakpoints_ReportsBothKinds;
    [Test] procedure AddrBp_Remove_UnplantsAndDoesNotStopAgain;
    // The BPL fixture is where module+RVA identity earns its keep: the SAME
    // address breakpoint, set once, must survive its owning module
    // unloading and reloading (a real Delphi package lifecycle), including
    // firing again with NO second SetAddressBreakpoint call.
    [Test] procedure AddrBp_Bpl_UnloadReload_Rebinds;
    [Test] procedure EvaluateForFrame_ClassIsExpandable_ScalarIsLeaf;
    // Naming frame 0 must answer exactly like naming no frame at all. A client
    // that HAS a selected frame sends its index -- VS Code's watch always does
    // -- and a main-block inline var then reported "<name: not found>" while
    // the same expression resolved with no frameId, in the same stop.
    [Test] procedure EvaluateForFrame_ExplicitFrameZero_AnswersLikeTheDefaultFrame;
    // Step-5 write path (setVariable delegated onto the session core).
    [Test] procedure SetLocalVariable_Integer_ReadsBackChanged;
    [Test] procedure SetLocalVariable_EnumByName_ReadsBackChanged;
    [Test] procedure SetLocalVariable_String_ReadsBackChanged;
    [Test] procedure SetFieldVariable_ViaClassHandle_WritesField;
    [Test] procedure Terminate_ReapsDebuggeeProcess;
    [Test] procedure Terminate_ReleasesSymbolFileLock;
    [Test] procedure NaturalExit_ReleasesTheImageFileLock;
    [Test] procedure NaturalExit_ReleasesTheBplFileLock;
    [Test] procedure Pause_RetargetsToUserThread;
    [Test] procedure ExceptionFilters_ParseNames;
    [Test] procedure DeepNested_LocalsResolveAtDepth2;
    [Test] procedure DeepNested_LocalsResolveAtExceptionStop;
    // An access violation inside OS code must stop AT the faulting frame. The
    // raise-plumbing trim used to drop every leading frame whose source could
    // not be opened, which for a hardware fault meant discarding the fault
    // itself and reporting the Delphi caller as frame 0 -- the debugger throwing
    // away the one thing it was opened for. The trim is now by NAME, so a frame
    // that is not plumbing stops it whether or not it has source.
    [Test] procedure ExceptionInOsCode_TopFrameIsTheFaultingFrame;
    // The other half of the same separation: keeping every frame decides what
    // the STACK contains, not which frame the session ANSWERS FOR. With the
    // plumbing frames no longer discarded, frame 0 at an exception stop is the
    // raise/fault site, so locals and evaluate resolve against the session's
    // DEFAULT frame (the first with source) instead -- unless the client names a
    // frame, which always wins, even when the frame it names has no locals.
    [Test] procedure ExceptionStop_DefaultFrameServesLocals_ExplicitSelectionWins;
    [Test] procedure MainModule_NoDebugInfo_ReportsDiagnostic;
    // F23: a nameless frame used to be reported blank, so "unknown address",
    // "module without debug info" and "index still building" were the same
    // rendering. A frame in a module with no debug info must still name the
    // module and say WHY it has no symbols.
    [Test] procedure Frames_NoDebugInfoModule_ReportModuleAndSymbolState;
    [Test] procedure Tds_MainModule_LoadsExternalTds;
    [Test] procedure Tds_StaleTds_Ignored;
    // Background symbol prefetch: with NO breakpoint anywhere -- the state a
    // debugger is in right after attaching -- a runtime-loaded package used to be
    // parsed for the first time at the stop that needed it, which is where the
    // nameless frames and the multi-second pause came from. Its symbols must now
    // already be there.
    [Test] procedure Prefetch_NoBreakpoints_LoadsRuntimePackageSymbols;
    // The prefetch worker must never parse a module the dispatch thread is also
    // parsing: a second reader for the same module would register a duplicate
    // provider (every local reported twice) or be built against a module record
    // that has already moved on.
    [Test] procedure Prefetch_ModuleLoadedSynchronously_IsNotParsedAgain;

    // --- expression-evaluator semantics (fixture: EXPR_SEMANTICS) ------------
    // A relational operator between strings must compare the CHARACTERS. It
    // used to compare the heap pointers, so `S = 'abc'` was False whatever S
    // held and two equal strings in different allocations never matched -- a
    // confident wrong answer in a watch, and a breakpoint that silently never
    // fired when the same text was used as a condition.
    [Test] procedure ExprSemantics_StringComparison_ComparesCharacters;
    // `and` / `or` / `xor` bind TIGHTER than a comparison in Delphi. They used
    // to bind looser (C-like), so `Flags and MASK = 0` -- pasted out of the
    // user's own source -- silently meant `Flags and (MASK = 0)`.
    [Test] procedure ExprSemantics_OperatorPrecedence_MatchesDelphi;
    // A Delphi intrinsic either evaluates or is refused with a reason naming
    // what it is. Neither may come back as a bare "not found", which reads as an
    // accusation about the user's variable.
    [Test] procedure ExprSemantics_Intrinsics_EvaluateOrExplain;
    // Character codes, exponent floats, and the one C form Pascal does not have.
    [Test] procedure ExprSemantics_Literals_FollowPascal;
    // A breakpoint condition that cannot be evaluated STOPS and says why. The
    // reverse (treat it as false) is the one failure nothing downstream reveals.
    [Test] procedure Breakpoint_UnevaluatableCondition_StopsAndSaysWhy;
    // ...but the explanation is emitted once, not on every hit the user resumes
    // through.
    [Test] procedure Breakpoint_UnevaluatableCondition_AnnouncedOncePerSession;

    // The verified-state event used to report only the transition UP. When the
    // owning package unloaded, the line stopped resolving and nothing was said:
    // the gutter marker stayed solid, telling the user a breakpoint was armed
    // when it was not.
    [Test] procedure Bpl_BreakpointGoesUnverified_WhenItsModuleUnloads;

    // A dynamic array longer than the expansion cap must SAY it was truncated.
    // 1024 of 50000 rendered exactly like an array of 1024 -- a quiet lie about
    // the data, in the one view a debugger exists to provide.
    [Test] procedure ExpandVariable_LongDynArray_SaysItWasTruncated;
    // The evaluator's own recursion is bounded like everything else here.
    [Test] procedure ExprSemantics_DeepNesting_IsRefused_NotACrash;

    // THE oracle: for each expression, the answer DCC64 computed from the same
    // source text is the expected value. Every other evaluator test asserts a
    // value a human worked out, which is worth exactly as much as that human's
    // reading of the language -- and a reading that was wrong produced an
    // evaluator and an assertion that agreed with each other and not with
    // Delphi. This one cannot: the compiler is the authority.
    [Test] procedure ExprOracle_DebuggerAgreesWithTheCompiler;

    // docs/TEST_CATALOG.md section A ticked a row per primitive type -- Integer,
    // Cardinal, Byte/ShortInt, Word/SmallInt, Int64/UInt64, the floats,
    // Boolean, the chars, the strings -- and no fixture so much as DECLARED a
    // Cardinal, ShortInt, AnsiChar or Currency local for a test to read. Each
    // one must render the value the fixture assigned, under its declared type
    // name.
    [Test] procedure PrimitiveLocals_DisplayTheirValueAndDeclaredType;

    // docs/TEST_CATALOG.md section C ticked "Destructor side-effect verified (BP in
    // Destroy body)" and nothing planted a breakpoint in a destructor at all --
    // the only destructor test in the suite was a name-demangling unit test.
    // A destructor frame is its own kind: it is reached through Free, not a
    // call the user wrote, and its Self is about to stop existing.
    [Test] procedure Breakpoint_InDestructorBody_StopsAndTheBodyRuns;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils,
  DebugSession, DebugSessionTypes, DebugInfoTypes, DebugTarget, LaunchConfig,
  ModuleSymbolLoader, TestTempDirs, ZydisApi, PeSymbolSupport;

const
  EVAL_MARKER = 'EVAL_BODY';
  EVAL_SOURCE = 'TestTargetCore.pas';

function TDebugSessionTests.RepoRoot: string;
begin
  // RunTests.exe lives in <repo>\DebuggerTests\Win64\Debug\
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TDebugSessionTests.TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function TDebugSessionTests.TargetExe: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.exe';
end;

function TDebugSessionTests.TargetMap: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.map';
end;

function TDebugSessionTests.TargetRsm: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.rsm';
end;

function TDebugSessionTests.NoDebugExe: string;
begin
  Result := TargetDir + 'Win64\Debug\NoDebugExe.exe';
end;

function TDebugSessionTests.TdsSampleExe: string;
begin
  Result := TargetDir + 'Win64\Debug\TdsSample.exe';
end;

function TDebugSessionTests.HostExe: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestHost\Win64\Debug\TestHost.exe';
end;

function TDebugSessionTests.HostMap: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestHost\Win64\Debug\TestHost.map';
end;

function TDebugSessionTests.HostRsm: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestHost\Win64\Debug\TestHost.rsm';
end;

function TDebugSessionTests.PackageSrc: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestPackage\TestPkgUnit.pas';
end;

// 1-based line carrying `{BP:<Marker>}`, or 0. Both fixtures and the shared
// scenario helpers resolve markers through this one scan.
function MarkerLineIn(const SourcePath, Marker: string): Integer;
var
  Lines: TStringList;
begin
  Result := 0;
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(SourcePath);
    var Tag := '{BP:' + Marker + '}';
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains(Tag) then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
end;

function TDebugSessionTests.MarkerLineInFile(const SourcePath, Marker: string): Integer;
begin
  Result := MarkerLineIn(SourcePath, Marker);
end;

function TDebugSessionTests.MarkerLine(const SourceBaseName, Marker: string): Integer;
begin
  Result := MarkerLineInFile(TargetDir + SourceBaseName, Marker);
end;

// Launches the target, plants a breakpoint at the marker, and pumps until the
// session reports a stop (event-driven; the per-event 10 ms wait paces it -- no
// arbitrary sleeps). Bounded by a wall-clock deadline so a hang fails the test
// rather than blocking forever. The caller owns Session.Free.
const
  // OpenSessionAtMarker's "leave the engine default alone" value for the step
  // isolation threshold (a real setting is >= -1).
  STEP_ISOLATION_UNSET = Low(Integer);

function OpenSessionAtMarker(const ExePath, MapPath, RsmPath, SourceRoot,
  SourceBaseName: string; Line: Integer;
  const TargetArgs: string = '';
  SilenceExceptionFilters: Boolean = False;
  StepIsolationReleaseMs: Integer = STEP_ISOLATION_UNSET): TDebugSession;
begin
  Result := TDebugSession.Create;
  var Opts: TLaunchOptions;
  Opts             := Default(TLaunchOptions);
  Opts.ExePath     := ExePath;
  Opts.MapPath     := MapPath;
  Opts.RsmPath     := RsmPath;
  Opts.SourceRoot  := SourceRoot;
  Opts.StopAtEntry := False;
  if StepIsolationReleaseMs <> STEP_ISOLATION_UNSET then begin
    Opts.StepIsolationSet       := True;
    Opts.StepIsolationReleaseMs := StepIsolationReleaseMs;
  end;
  // Several TestTarget scenarios only run behind a command-line switch, so
  // without this a breakpoint inside one verifies and then never hits.
  Opts.Args        := TargetArgs;
  // A scenario that RAISES on its way to the marker stops on the raise first
  // with the default filters, and the pump below returns at that stop -- the
  // breakpoint never gets a turn. Callers whose fixture deliberately raises
  // ask for silence instead of racing it.
  if SilenceExceptionFilters then begin
    Opts.ExceptionFilters    := Default(TExceptionFilters);
    Opts.ExceptionFiltersSet := True;
  end;

  Assert.IsTrue(Result.Launch(Opts), 'Launch returned False');

  var LineSpec: TBpLineSpec;
  LineSpec      := Default(TBpLineSpec);
  LineSpec.Line := Line;
  Result.SetBreakpoints(SourceBaseName, [LineSpec]);

  var Deadline := GetTickCount64 + 60000;
  while (Result.State <> dsStopped) and (not Result.HasExited) and
        (GetTickCount64 < Deadline) do
    Result.Pump;
end;

procedure PumpUntilStop(Session: TDebugSession; TimeoutMs: Cardinal);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and
        (GetTickCount64 < Deadline) do
    Session.Pump;
end;

{ ------------------------------------------- hardware watchpoints (DR6) ---- }

// A hardware watchpoint hit is delivered as a SINGLE-STEP exception -- the same
// event the stepping engine consumes -- so only DR6 can separate them. These
// three scenarios pin both directions of that, and they are shared verbatim
// between the x64 and the WOW64 fixture because the disambiguation is supposed
// to be bitness-independent: the register file is reached differently, the
// meaning of the bits is not.
//
// Increment 2 of docs/DATA_BREAKPOINTS_PLAN.md has no stop reason for a watchpoint
// yet, so a hit that completes no step of ours is recorded and resumed. What is
// under test is that the stepping engine never sees it.

const
  DATABP_SOURCE       = 'TestTargetCore.pas';
  DATABP_ARGS         = '-run-databp-step';
  DATABPTHREAD_ARGS   = '-run-databp-thread';

// Address of a unit global in the debuggee, through the same resolution the
// evaluator uses. Asserted here so a moved fixture fails talking about the
// SYMBOL rather than about a watchpoint that would not arm.
function WatchedGlobalAddress(Session: TDebugSession; const Name: string): UInt64;
var
  V: TLocalValue;
begin
  Assert.IsTrue(Session.Debugger.EvaluateGlobalName(Name, V),
    'global not resolvable in the debuggee: ' + Name);
  Assert.IsTrue(V.Address <> 0, 'global resolved to address 0: ' + Name);
  Result := V.Address;
end;

procedure ArmWatchOnGDataBpWatched(Session: TDebugSession; out Addr: UInt64);
begin
  Addr := WatchedGlobalAddress(Session, 'GDataBpWatched');
  Assert.IsTrue(Session.Debugger.ArmHardwareWatchpoint(
      Session.GetStoppedThreadId, 0, Addr, 4, True),
    Format('arming a 4-byte write watchpoint on GDataBpWatched at $%x was refused',
      [Addr]));
end;

// Increment 3's own surface: the allocator, not the raw per-thread primitive.
// Replicates onto every live thread and every thread created afterward.
procedure SetDataWatchOnGlobal(Session: TDebugSession; const GlobalName: string;
  out Addr: UInt64; out Slot: Integer);
begin
  Addr := WatchedGlobalAddress(Session, GlobalName);
  var Reason: string;
  Assert.IsTrue(Session.Debugger.SetDataWatchpoint(Addr, 4, True, GlobalName, Slot, Reason),
    Format('SetDataWatchpoint on %s at $%x was refused: %s', [GlobalName, Addr, Reason]));
end;

function StopLineOf(Session: TDebugSession; const Context: string): Integer;
var
  FnName, SrcFile: string;
begin
  Assert.IsTrue(Session.GetCurrentLocation(FnName, SrcFile, Result),
    'no current location ' + Context);
end;

// Direction 1: an ordinary step still completes while a watchpoint is armed.
// Nothing writes the watched cell here, so DR6 carries no slot bit and the
// stepping engine must behave exactly as it did before watchpoints existed --
// the regression this increment could most easily cause.
procedure RunStepCompletesWithWatchpointArmed(const ExePath, MapPath, RsmPath,
  SourceDir: string);
begin
  var ReadyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_READY');
  var QuietLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_QUIET_CALL');
  var WriteLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_WRITE_CALL');
  Assert.IsTrue((ReadyLine > 0) and (QuietLine > 0) and (WriteLine > 0),
    'DATABP_READY / DATABP_QUIET_CALL / DATABP_WRITE_CALL markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ReadyLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABP_READY');
    var Addr: UInt64;
    ArmWatchOnGDataBpWatched(Session, Addr);

    Session.StepOver;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the first step never completed with a watchpoint armed');
    Assert.AreEqual(QuietLine, StopLineOf(Session, 'after the first step'),
      'the first step landed on the wrong line');

    // ... and over a CALL as well, which is where the step machinery runs the
    // target free and is at its most exposed to a stray single-step event.
    Session.StepOver;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the step over a call never completed with a watchpoint armed');
    Assert.AreEqual(WriteLine, StopLineOf(Session, 'after the second step'),
      'the step over a call landed on the wrong line');

    Assert.AreEqual(0, Session.Debugger.HardwareWatchpointHitCount,
      'nothing wrote the watched cell, so no hit may have been recorded');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Direction 2, trap flag OFF: the watched cell is written inside a stepped-over
// CALL, while the target runs free towards the step's own resume breakpoint. The
// resulting single-step exception completes no step of ours, and reporting it as
// one stops the user inside the callee, at the write.
procedure RunWatchpointHitDuringStepIsNotAStepCompletion(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var CallLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_WRITE_CALL');
  var BodyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_WRITE_BODY');
  var DoneLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_DONE');
  Assert.IsTrue((CallLine > 0) and (BodyLine > 0) and (DoneLine > 0),
    'DATABP_WRITE_CALL / DATABP_WRITE_BODY / DATABP_DONE markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, CallLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABP_WRITE_CALL');
    var Addr: UInt64;
    ArmWatchOnGDataBpWatched(Session, Addr);
    var Before: UInt32 := 0;
    Session.Debugger.ReadProcessMemoryAt(Addr, @Before, SizeOf(Before));

    Session.StepOver;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the step over the writing call never produced a stop');

    // Separates the two ways this can fail: the address we watched was never
    // written (a symbol-resolution problem) versus it was written and the
    // hardware never reported it (a debug-register problem).
    var After: UInt32 := 0;
    Session.Debugger.ReadProcessMemoryAt(Addr, @After, SizeOf(After));
    Assert.IsTrue(After <> Before,
      Format('the watched address $%x did not change across the call that ' +
             'writes GDataBpWatched (%d -> %d) -- the watchpoint was armed on ' +
             'the wrong cell', [Addr, Before, After]));

    // The behaviour under test first, so a regression reports the symptom the
    // user would see rather than the bookkeeping.
    var Landed := StopLineOf(Session, 'after the step over the writing call');
    Assert.AreNotEqual(BodyLine, Landed,
      'the watchpoint hit was reported as the step completing, inside the callee');
    Assert.AreEqual(DoneLine, Landed,
      'the step over the writing call landed on the wrong line');

    // ...then the guard that keeps this from passing vacuously on a debugger
    // where the watchpoint simply never fired.
    Assert.IsTrue(Session.Debugger.HardwareWatchpointHitCount > 0,
      'the watched cell was written but no watchpoint hit was recorded');
    var Hit := Session.Debugger.LastHardwareWatchpointHit;
    Assert.AreEqual(0, Hit.Slot, 'the hit named the wrong debug register');
    Assert.IsTrue(Hit.Address = Addr,
      Format('the hit named address $%x, expected $%x', [Hit.Address, Addr]));
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Direction 2, trap flag ON: one instruction both completes our single step and
// trips the watchpoint, so DR6 carries BS *and* a slot bit. Swallowing every
// slot-bit trap would strand the step -- the target resumes with no trap flag
// and runs to exit -- so `did it stop at all` is the assertion that matters.
procedure RunWatchpointHitOnTheSteppedInstructionStillCompletesTheStep(
  const ExePath, MapPath, RsmPath, SourceDir: string);
begin
  var BodyLine  := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_WRITE_BODY');
  var AfterLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_WRITE_AFTER');
  Assert.IsTrue((BodyLine > 0) and (AfterLine > 0),
    'DATABP_WRITE_BODY / DATABP_WRITE_AFTER markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, BodyLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABP_WRITE_BODY');
    var Addr: UInt64;
    ArmWatchOnGDataBpWatched(Session, Addr);
    var Before: UInt32 := 0;
    Session.Debugger.ReadProcessMemoryAt(Addr, @Before, SizeOf(Before));

    // The write is on THIS line, inside the function being stepped, so it is
    // reached by a trap-flag single step rather than by a free run.
    Session.StepOver;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the step whose own instruction tripped the watchpoint never completed');

    var After: UInt32 := 0;
    Session.Debugger.ReadProcessMemoryAt(Addr, @After, SizeOf(After));
    Assert.IsTrue(After <> Before,
      Format('the step did not write the watched address $%x (%d -> %d), so the ' +
             'combined case was never produced', [Addr, Before, After]));
    Assert.IsTrue(Session.Debugger.HardwareWatchpointHitCount > 0,
      'the stepped instruction wrote the watched cell but no hit was recorded');
    Assert.AreEqual(AfterLine, StopLineOf(Session, 'after the stepped write'),
      'the step landed on the wrong line');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

{ ---------------------------------- increment 3: per-thread replication --- }
// A hit from a thread that is NOT the main/stopped thread proves the
// watchpoint was really armed on the worker -- the one thing a single-thread
// fixture could never distinguish from "armed process-wide" by accident.

procedure RunWorkerThreadWriteNamesTheWorkerThread(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var ReadyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPTHREAD_READY');
  var DoneLine  := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPTHREAD_DONE');
  Assert.IsTrue((ReadyLine > 0) and (DoneLine > 0),
    'DATABPTHREAD_READY / DATABPTHREAD_DONE markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ReadyLine, DATABPTHREAD_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABPTHREAD_READY');
    var MainTid := Session.GetStoppedThreadId;

    // Only GDataBpThreadWatched is armed: WorkerA (already alive) writes it;
    // WorkerB (created after the arm) writes a DIFFERENT, unwatched global.
    var Addr: UInt64; var Slot: Integer;
    SetDataWatchOnGlobal(Session, 'GDataBpThreadWatched', Addr, Slot);

    var DoneSpec: TBpLineSpec;
    DoneSpec      := Default(TBpLineSpec);
    DoneSpec.Line := DoneLine;
    Session.SetBreakpoints(DATABP_SOURCE, [DoneSpec]);

    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'never reached DATABPTHREAD_DONE');

    Assert.AreEqual(1, Session.Debugger.HardwareWatchpointHitCount,
      'expected exactly one hit (WorkerA''s write); GDataBpThreadLate was never armed');
    var Hit := Session.Debugger.LastHardwareWatchpointHit;
    Assert.AreEqual(Addr, Hit.Address, 'hit reported the wrong address');
    Assert.AreNotEqual(MainTid, Hit.ThreadId,
      'the watchpoint hit was attributed to the MAIN thread -- WorkerA''s write ' +
      'was not caught, which is what "armed on the wrong thread" looks like');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure RunThreadCreatedAfterArmStillTrips(const ExePath, MapPath, RsmPath,
  SourceDir: string);
begin
  var ReadyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPTHREAD_READY');
  var DoneLine  := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPTHREAD_DONE');
  Assert.IsTrue((ReadyLine > 0) and (DoneLine > 0),
    'DATABPTHREAD_READY / DATABPTHREAD_DONE markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ReadyLine, DATABPTHREAD_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABPTHREAD_READY');
    var MainTid := Session.GetStoppedThreadId;

    // Only GDataBpThreadLate is armed, and WorkerB (which writes it) does not
    // exist yet at this stop -- it is created only after we resume.
    var Addr: UInt64; var Slot: Integer;
    SetDataWatchOnGlobal(Session, 'GDataBpThreadLate', Addr, Slot);

    var DoneSpec: TBpLineSpec;
    DoneSpec      := Default(TBpLineSpec);
    DoneSpec.Line := DoneLine;
    Session.SetBreakpoints(DATABP_SOURCE, [DoneSpec]);

    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'never reached DATABPTHREAD_DONE');

    Assert.AreEqual(1, Session.Debugger.HardwareWatchpointHitCount,
      'expected exactly one hit (WorkerB''s write, from a thread created after the arm)');
    var Hit := Session.Debugger.LastHardwareWatchpointHit;
    Assert.AreEqual(Addr, Hit.Address, 'hit reported the wrong address');
    Assert.AreNotEqual(MainTid, Hit.ThreadId,
      'the watchpoint hit was attributed to the MAIN thread');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

{ ------------------------------- increment 4: the session API itself ------ }
// SetDataBreakpoints resolves an expression, arms through
// ApplyDataBreakpointCommand, and a free-running hit now produces a REAL stop
// (srDataBreakpoint) instead of being swallowed -- with old->new and the
// firing thread in the description. This is the same free-run direction
// increment 2/3 deliberately left unreported; increment 4 is what reports it.

procedure RunDataBpSessionApiStopsWithOldNewAndThread(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var ReadyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPTHREAD_READY');
  Assert.IsTrue(ReadyLine > 0, 'DATABPTHREAD_READY marker not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ReadyLine, DATABPTHREAD_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABPTHREAD_READY');
    var MainTid := Session.GetStoppedThreadId;

    var Spec: TDataBpSpec;
    Spec           := Default(TDataBpSpec);
    Spec.Expression := 'GDataBpThreadWatched';
    Spec.SizeBytes   := 4;
    Spec.WriteOnly   := True;
    var Bps := Session.SetDataBreakpoints([Spec]);
    Assert.AreEqual<Integer>(1, Length(Bps), 'expected one result');
    Assert.IsTrue(Bps[0].Verified,
      'SetDataBreakpoints refused GDataBpThreadWatched: ' + Bps[0].Message);
    Assert.IsTrue(Bps[0].Slot >= 0, 'a verified breakpoint must carry a real slot');
    Assert.AreEqual('', Bps[0].Message,
      'a write-only watchpoint should carry no caveat: ' + Bps[0].Message);

    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'the target never stopped');

    var Snap := Session.Snapshot;
    Assert.AreEqual(Ord(srDataBreakpoint), Ord(Snap.StopReason),
      'expected a data-breakpoint stop, got a different reason');
    Assert.AreNotEqual(MainTid, Snap.OsThreadId,
      'the stop was attributed to the MAIN thread, not the worker that wrote it');

    var Desc := Snap.DataBreakpointDescription;
    Assert.IsTrue(Desc.Contains('GDataBpThreadWatched'),
      'description does not name the watchpoint: ' + Desc);
    Assert.IsTrue(Desc.Contains('$0 -> $1') or Desc.Contains('-> $1'),
      'description does not show the write (0 -> 1): ' + Desc);
    Assert.IsTrue(Desc.Contains(IntToStr(Snap.OsThreadId)),
      'description does not name the firing thread: ' + Desc);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.DataBp_SessionApi_StopsWithOldNewAndThread;
begin
  RunDataBpSessionApiStopsWithOldNewAndThread(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_SessionApi_StopsWithOldNewAndThread;
begin
  RunDataBpSessionApiStopsWithOldNewAndThread(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

// A local is a real symbol, but watching its address past the frame's
// lifetime is nonsense -- it must be refused BY NAME, not "unresolved symbol".
procedure TDebugSessionTests.DataBp_SessionApi_RejectsLocalWithReason;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');

    var Spec: TDataBpSpec;
    Spec             := Default(TDataBpSpec);
    Spec.Expression   := 'W';
    Spec.SizeBytes     := 8;
    Spec.WriteOnly     := True;
    var Bps := Session.SetDataBreakpoints([Spec]);
    Assert.AreEqual<Integer>(1, Length(Bps), 'expected one result');
    Assert.IsFalse(Bps[0].Verified, 'a local must be refused, not armed');
    Assert.IsTrue(Bps[0].Message.ToLower.Contains('local'),
      'refusal reason does not say WHY (local lifetime): ' + Bps[0].Message);
    Assert.AreEqual(-1, Bps[0].Slot, 'a refused request must not report a slot');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Five distinct 4-byte globals through the SESSION API: exhaustion must be
// reported PER SPEC (the first four Verified, the fifth not), never by
// failing the whole request or silently dropping one.
procedure TDebugSessionTests.DataBp_SessionApi_SlotExhaustion_PerSpecResults;
const
  Globals: array[0..4] of string = (
    'GDataBpWatched', 'GDataBpOther', 'GCounter', 'GDataBpThreadWatched', 'GDataBpThreadLate');
begin
  var ReadyLine := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABP_READY');
  Assert.IsTrue(ReadyLine > 0, 'DATABP_READY marker not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    DATABP_SOURCE, ReadyLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABP_READY');

    var Specs: TArray<TDataBpSpec>;
    SetLength(Specs, 5);
    for var I := 0 to 4 do begin
      Specs[I]           := Default(TDataBpSpec);
      Specs[I].Expression := Globals[I];
      Specs[I].SizeBytes   := 4;
      Specs[I].WriteOnly   := True;
    end;
    var Bps := Session.SetDataBreakpoints(Specs);
    Assert.AreEqual<Integer>(5, Length(Bps), 'expected five results, one per spec');

    for var I := 0 to 3 do
      Assert.IsTrue(Bps[I].Verified,
        Format('spec %d (%s) should have armed: %s', [I, Globals[I], Bps[I].Message]));
    Assert.IsFalse(Bps[4].Verified, 'the fifth spec should have been refused');
    Assert.AreNotEqual('', Bps[4].Message, 'exhaustion was refused with no reason');
    Assert.AreEqual(-1, Bps[4].Slot, 'a refused request must not report a slot');

    // Listed state must match what was just returned.
    var Listed := Session.ListDataBreakpoints;
    Assert.AreEqual<Integer>(5, Length(Listed), 'ListDataBreakpoints disagrees with SetDataBreakpoints');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// RemoveAllDataBreakpoints must genuinely clear the hardware slot: after
// removal, the target must run PAST the write it used to stop on.
procedure TDebugSessionTests.DataBp_SessionApi_RemoveAll_StopsWatching;
begin
  var ReadyLine := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABPTHREAD_READY');
  var DoneLine  := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABPTHREAD_DONE');
  Assert.IsTrue((ReadyLine > 0) and (DoneLine > 0),
    'DATABPTHREAD_READY / DATABPTHREAD_DONE markers not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    DATABP_SOURCE, ReadyLine, DATABPTHREAD_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at DATABPTHREAD_READY');

    var Spec: TDataBpSpec;
    Spec             := Default(TDataBpSpec);
    Spec.Expression   := 'GDataBpThreadWatched';
    Spec.SizeBytes     := 4;
    Spec.WriteOnly     := True;
    var Bps := Session.SetDataBreakpoints([Spec]);
    Assert.IsTrue(Bps[0].Verified, 'setup: watchpoint should have armed');

    Session.RemoveAllDataBreakpoints;
    Assert.AreEqual<Integer>(0, Length(Session.ListDataBreakpoints),
      'RemoveAllDataBreakpoints must empty the list');

    var DoneSpec: TBpLineSpec;
    DoneSpec      := Default(TBpLineSpec);
    DoneSpec.Line := DoneLine;
    Session.SetBreakpoints(DATABP_SOURCE, [DoneSpec]);

    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'never reached DATABPTHREAD_DONE');

    var Snap := Session.Snapshot;
    Assert.AreNotEqual(Ord(srDataBreakpoint), Ord(Snap.StopReason),
      'the removed watchpoint still fired -- RemoveAllDataBreakpoints left the slot armed');
    Assert.AreEqual(DoneLine, Snap.CurrentLine,
      'expected to run past the write and land on DATABPTHREAD_DONE');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// A watchpoint firing INSIDE a synthetic call must abort the call, exactly
// like a raise -- silently swallowing it would make the invoked code behave
// differently from the same code running normally, and DR6 would leak into
// the first ordinary step after the call returns (docs/TRAPS.md).
procedure RunDataBpDuringSyntheticCallAbortsEvaluation(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var ReadyLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABP_READY');
  Assert.IsTrue(ReadyLine > 0, 'DATABP_READY marker not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ReadyLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABP_READY');

    var Spec: TDataBpSpec;
    Spec             := Default(TDataBpSpec);
    Spec.Expression   := 'GDataBpWatched';
    Spec.SizeBytes     := 4;
    Spec.WriteOnly     := True;
    var Bps := Session.SetDataBreakpoints([Spec]);
    Assert.IsTrue(Bps[0].Verified, 'setup: watchpoint should have armed');

    // DataBpWriteWatched: GDataBpOther+=1; Inc(GDataBpWatched) <- watched;
    // GDataBpOther+=2. The middle statement must trap and abort the call
    // BEFORE the trailing +=2 executes.
    var R := Session.Evaluate('DataBpWriteWatched()');
    Assert.IsFalse(R.Success, 'the call should have been aborted by the watchpoint');
    Assert.IsTrue(R.ErrorText.ToLower.Contains('data breakpoint'),
      'error text does not mention the data breakpoint: ' + R.ErrorText);

    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the session must stay stopped and usable after an aborted call');

    var Other := Session.Evaluate('GDataBpOther');
    Assert.IsTrue(Other.Success, 'session unusable after the aborted call: ' + Other.ErrorText);
    Assert.AreEqual<UInt64>(1, Other.RawValue,
      'GDataBpOther should show only the FIRST +=1 -- the trailing +=2 must ' +
      'never have run if the call was really aborted at the trap: ' + Other.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

{ ---------------- increment 6: watchpoints scoped to a LOCAL's frame ------- }
// A local's address is a stack slot, so it only means the variable the user
// picked while the frame that owns it is on the stack. GetDataBreakpointInfo
// resolves BOTH -- the address and the identity of that frame -- and the
// session retires the watchpoint at the first stop where the frame is gone.

const
  DATABPLOCAL_ARGS = '-run-databp-local';

type
  // Receiver for TDebugSession.OnDataBreakpointRemoved. A stale watchpoint that
  // is removed WITHOUT telling anyone is only half the fix, so the notification
  // is asserted, not assumed.
  TDataBpRemovalSink = class
  public
    Count:      Integer;
    LastReason: string;
    LastShown:  string;
    procedure Removed(const Bp: TSessionDataBreakpoint; const Reason: string);
  end;

procedure TDataBpRemovalSink.Removed(const Bp: TSessionDataBreakpoint;
  const Reason: string);
begin
  Inc(Count);
  LastReason := Reason;
  LastShown  := Bp.DisplayName;
end;

// Resolves the local V at DATABPLOCAL_ARM and returns a spec ready to arm.
function LocalWatchSpecForV(Session: TDebugSession): TDataBpSpec;
begin
  var Info := Session.GetDataBreakpointInfo('V', 0);
  Assert.IsTrue(Info.CanWatch, 'GetDataBreakpointInfo refused the local V: ' + Info.Reason);
  Assert.AreEqual(Ord(dbsLocal), Ord(Info.Kind), 'V must resolve as a frame-scoped local');
  Assert.AreEqual(4, Info.SizeBytes, 'V is an Integer: the watch width must be 4 bytes');
  Assert.IsTrue(Info.Frame.Scoped, 'a local must come back with its frame identity');
  Assert.IsTrue(Info.Frame.FrameBase <> 0, 'the owning frame must have a frame pointer');

  Result             := Default(TDataBpSpec);
  Result.Expression  := Format('$%x', [Info.Address]);
  Result.SizeBytes   := Info.SizeBytes;
  Result.WriteOnly   := True;
  Result.DisplayName := Info.DisplayName;
  Result.Frame       := Info.Frame;
end;

procedure RunDataBpLocalWatchFiresWithOldNew(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var ArmLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPLOCAL_ARM');
  Assert.IsTrue(ArmLine > 0, 'DATABPLOCAL_ARM marker not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ArmLine, DATABPLOCAL_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABPLOCAL_ARM');

    var Bps := Session.SetDataBreakpoints([LocalWatchSpecForV(Session)]);
    Assert.AreEqual<Integer>(1, Length(Bps), 'expected one result');
    Assert.IsTrue(Bps[0].Verified, 'the watchpoint on local V was refused: ' + Bps[0].Message);

    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'the target never stopped');

    var Snap := Session.Snapshot;
    Assert.AreEqual(Ord(srDataBreakpoint), Ord(Snap.StopReason),
      'expected a data-breakpoint stop');
    var Desc := Snap.DataBreakpointDescription;
    Assert.IsTrue(Desc.StartsWith('V:'),
      'the stop must name the VARIABLE, not the raw address: ' + Desc);
    Assert.IsTrue(Desc.Contains('$1 -> $2A'),
      'the stop must carry old -> new (1 -> 42): ' + Desc);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure RunDataBpLocalWatchGoesStale(const ExePath, MapPath,
  RsmPath, SourceDir: string);
begin
  var ArmLine  := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPLOCAL_ARM');
  var DoneLine := MarkerLineIn(SourceDir + DATABP_SOURCE, 'DATABPLOCAL_DONE');
  Assert.IsTrue((ArmLine > 0) and (DoneLine > 0),
    'DATABPLOCAL_ARM / DATABPLOCAL_DONE markers not found');

  var Sink := TDataBpRemovalSink.Create;
  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    DATABP_SOURCE, ArmLine, DATABPLOCAL_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABPLOCAL_ARM');
    Session.OnDataBreakpointRemoved := Sink.Removed;

    // A stop that is GUARANTEED to happen after the owning frame has exited, so
    // staleness is detected at a stop that must occur rather than at a hit on
    // reused stack that may or may not.
    var ArmSpec, DoneSpec: TBpLineSpec;
    ArmSpec       := Default(TBpLineSpec);
    ArmSpec.Line  := ArmLine;
    DoneSpec      := Default(TBpLineSpec);
    DoneSpec.Line := DoneLine;
    Session.SetBreakpoints(DATABP_SOURCE, [ArmSpec, DoneSpec]);

    var Spec := LocalWatchSpecForV(Session);
    var Bps  := Session.SetDataBreakpoints([Spec]);
    Assert.IsTrue(Bps[0].Verified, 'setup: the watchpoint on V should have armed: ' +
      Bps[0].Message);

    // First stop: the write to V while its frame is still live. Nothing stale yet.
    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(0, Sink.Count,
      'the watchpoint was retired while its frame was still on the stack');
    Assert.AreEqual<Integer>(1, Length(Session.ListDataBreakpoints),
      'the watchpoint must still be armed while its frame lives');

    // Resume. DataBpLocalWriter returns and DataBpLocalAfter runs at the same
    // depth, reusing the slot; at the next stop the frame is gone.
    Session.ContinueExecution;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'the target never stopped again');

    Assert.AreEqual(1, Sink.Count,
      'the watchpoint on a dead frame was NOT retired -- it is now watching reused stack');
    Assert.AreEqual('V', Sink.LastShown, 'the notification must name the variable');
    Assert.IsTrue(Sink.LastReason.Contains('frame'),
      'the notification must say WHY: ' + Sink.LastReason);
    Assert.AreEqual<Integer>(0, Length(Session.ListDataBreakpoints),
      'a stale watchpoint must be gone from the list, not merely disarmed');

    // Re-arming the same address+frame must be refused by name: otherwise the
    // next whole-set replace from a frontend would put it straight back.
    var Again := Session.SetDataBreakpoints([Spec]);
    Assert.IsFalse(Again[0].Verified, 're-arming a dead frame must be refused');
    Assert.IsTrue(Again[0].Message.Contains('no longer on the stack'),
      'the refusal must say the frame is gone: ' + Again[0].Message);
  finally
    Session.Terminate;
    Session.Free;
    Sink.Free;
  end;
end;

procedure TDebugSessionTests.DataBp_LocalWatch_FiresWithOldNew;
begin
  RunDataBpLocalWatchFiresWithOldNew(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_LocalWatch_FiresWithOldNew;
begin
  RunDataBpLocalWatchFiresWithOldNew(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TDebugSessionTests.DataBp_LocalWatch_GoesStaleWhenFrameExits;
begin
  RunDataBpLocalWatchGoesStale(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_LocalWatch_GoesStaleWhenFrameExits;
begin
  RunDataBpLocalWatchGoesStale(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

// The access types reported must be the ones the CPU has. x86/x64 has no
// read-only watchpoint, so a `read` type would advertise a filter that cannot
// be applied -- the user would get write hits on a "read" break and read it as
// a bug.
procedure TDebugSessionTests.DataBp_Info_OffersWriteAndReadWriteButNeverRead;
begin
  var ArmLine := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABPLOCAL_ARM');
  Assert.IsTrue(ArmLine > 0, 'DATABPLOCAL_ARM marker not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    DATABP_SOURCE, ArmLine, DATABPLOCAL_ARGS);
  try
    var Info := Session.GetDataBreakpointInfo('V', 0);
    Assert.IsTrue(Info.CanWatch, 'GetDataBreakpointInfo refused V: ' + Info.Reason);
    Assert.IsTrue(Info.AccessWrite,     'write must be offered');
    Assert.IsTrue(Info.AccessReadWrite, 'readWrite must be offered');
    Assert.IsTrue(Info.ReadWriteCaveat.Contains('read-only'),
      'the read-or-write caveat must say there is no read-only watchpoint: ' +
      Info.ReadWriteCaveat);
    Assert.IsTrue(Info.Description.Contains('Integer'),
      'the description must name the type it derived the width from: ' + Info.Description);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.DataBp_Info_RefusesUnknownNameWithReason;
begin
  var ArmLine := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABPLOCAL_ARM');
  Assert.IsTrue(ArmLine > 0, 'DATABPLOCAL_ARM marker not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    DATABP_SOURCE, ArmLine, DATABPLOCAL_ARGS);
  try
    var Info := Session.GetDataBreakpointInfo('NoSuchVariableAnywhere', 0);
    Assert.IsFalse(Info.CanWatch, 'an unknown name must be refused, not resolved');
    Assert.IsTrue(Info.Reason.Contains('unresolved'),
      'the refusal must say the name did not resolve: ' + Info.Reason);
    Assert.AreEqual<UInt64>(0, Info.Address, 'a refusal must carry no address');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.DataBp_DuringSyntheticCall_AbortsEvaluation;
begin
  RunDataBpDuringSyntheticCallAbortsEvaluation(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_DuringSyntheticCall_AbortsEvaluation;
begin
  RunDataBpDuringSyntheticCallAbortsEvaluation(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TDebugSessionTests.DataBp_WorkerThreadWrite_NamesTheWorkerThread;
begin
  RunWorkerThreadWriteNamesTheWorkerThread(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TDebugSessionTests.DataBp_ThreadCreatedAfterArm_StillTrips;
begin
  RunThreadCreatedAfterArmStillTrips(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

// Five distinct 4-byte globals, all resolvable at DATABP_READY: only four
// hardware slots exist, so arming the fifth must be refused explicitly --
// never silently steal or round onto an existing slot -- and the message
// must name what already holds all four.
procedure TDebugSessionTests.DataBp_SlotExhaustion_RefusesTheFifth;
const
  Globals: array[0..4] of string = (
    'GDataBpWatched', 'GDataBpOther', 'GCounter', 'GDataBpThreadWatched', 'GDataBpThreadLate');
begin
  var ReadyLine := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABP_READY');
  Assert.IsTrue(ReadyLine > 0, 'DATABP_READY marker not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    DATABP_SOURCE, ReadyLine, DATABP_ARGS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABP_READY');

    var Slots: array[0..3] of Integer;
    for var I := 0 to 3 do begin
      var Addr: UInt64;
      SetDataWatchOnGlobal(Session, Globals[I], Addr, Slots[I]);
    end;

    var FifthAddr := WatchedGlobalAddress(Session, Globals[4]);
    var FifthSlot: Integer;
    var Reason: string;
    Assert.IsFalse(
      Session.Debugger.SetDataWatchpoint(FifthAddr, 4, True, Globals[4], FifthSlot, Reason),
      'the fifth watchpoint was armed -- only four hardware slots exist');
    Assert.AreNotEqual('', Reason, 'exhaustion was refused with no reason');
    Assert.AreEqual(-1, FifthSlot, 'a refused request must not report a slot');

    // The first four must still be genuinely armed: freeing one and re-arming
    // the fifth in its place must succeed, which is only possible if the
    // allocator's bookkeeping for the first four is still accurate.
    Assert.IsTrue(Session.Debugger.ClearDataWatchpoint(Slots[0]),
      'clearing one of the first four slots failed');
    var RetryAddr: UInt64; var RetrySlot: Integer;
    SetDataWatchOnGlobal(Session, Globals[4], RetryAddr, RetrySlot);
    Assert.AreEqual(Slots[0], RetrySlot,
      'the freed slot number should have been reused');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// A detached target must resume unarmed: if DR7 (or a stale DR6/trap flag)
// survives DebugActiveProcessStop, the watched write in DataBpWriteWatched
// traps into a debugger no longer listening, and the RTL surfaces it as an
// unhandled External exception -- a modal dialog that hangs the process. The
// bounded WaitForSingleObject below turns that hang into a clean test failure.
procedure TDebugSessionTests.DataBp_CleanDetach_LeavesTargetUnarmed;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
begin
  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  var CmdLine := '"' + TargetExe + '" --attach-pause --run-databp-step';
  Assert.IsTrue(CreateProcess(nil, PChar(CmdLine), nil, nil, False,
    CREATE_NEW_CONSOLE, nil, nil, SI, PI), 'CreateProcess for detach target failed');
  CloseHandle(PI.hThread);

  var Session := TDebugSession.Create;
  try
    var Opts: TAttachOptions;
    Opts             := Default(TAttachOptions);
    Opts.ProgramPath := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Session.Attach(PI.dwProcessId, False, Opts);   // killOnDetach = False -- clean detach

    var Line := MarkerLineIn(TargetDir + DATABP_SOURCE, 'DATABP_READY');
    Assert.IsTrue(Line > 0, 'DATABP_READY marker not found');
    var Spec: TBpLineSpec;
    Spec      := Default(TBpLineSpec);
    Spec.Line := Line;
    Session.SetBreakpoints(DATABP_SOURCE, [Spec]);

    var Deadline := GetTickCount64 + 25000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DATABP_READY');

    var Addr: UInt64; var Slot: Integer;
    SetDataWatchOnGlobal(Session, 'GDataBpWatched', Addr, Slot);

    Session.Terminate;   // killOnDetach=False -> the clean-detach path
  finally
    Session.Free;
  end;

  var WaitResult := WaitForSingleObject(PI.hProcess, 15000);
  Assert.AreEqual(Cardinal(WAIT_OBJECT_0), Cardinal(WaitResult),
    'detached target did not exit within the timeout -- a stray trap likely hung it');
  var ExitCode: DWORD;
  GetExitCodeProcess(PI.hProcess, ExitCode);
  CloseHandle(PI.hProcess);
  Assert.AreEqual(DWORD(0), ExitCode, 'detached target exited abnormally');
end;

procedure TDebugSessionTests.Launch_StopsAtBreakpoint;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'session did not stop');

    var FnName, SrcFile: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnName, SrcFile, StopLine),
      'no current location');
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(SrcFile), 'wrong source file');
    Assert.AreEqual(Line, StopLine, 'stopped at wrong line');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

type
  // Raises from the session's stop notification, as a front end's stop handler
  // -- or the engine's own handling of a debug event -- does on a check
  // exception.
  TRaisingStopHandler = class
  public
    Raised: Integer;
    procedure OnStopped(const Info: TStopInfo);
  end;

procedure TRaisingStopHandler.OnStopped(const Info: TStopInfo);
begin
  Inc(Raised);
  raise EIntOverflow.Create('Integer overflow');
end;

// The pump was the one stage of the two front ends' loops with nothing round
// it: an exception there ended the loop and the process (the adapter printed
// "Fatal: Integer overflow" and the user's session was gone; the MCP server
// went the same way). PumpGuarded is what they call now. Pump itself still
// raises, which is what a test that asserts inside a callback needs.
procedure TDebugSessionTests.PumpGuarded_AStopHandlerThatRaises_IsReportedOnceAndTheSessionGoesOn;
const
  NOTICE = 'internal error while handling a debug event (EIntOverflow: Integer overflow)';

  function NoticesIn(const Lines: TArray<string>): Integer;
  begin
    Result := 0;
    for var Line in Lines do
      if Line.Contains(NOTICE) then
        Inc(Result);
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Handler := TRaisingStopHandler.Create;
  var Session := TDebugSession.Create;
  try
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := False;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
    var Spec := Default(TBpLineSpec);
    Spec.Line := Line;
    Session.SetBreakpoints(EVAL_SOURCE, [Spec]);
    Session.OnSessionStopped := Handler.OnStopped;

    // CTOR_BODY is hit more than once in a run: two stops, two raises.
    var Failed := 0;
    var Notices := 0;
    for var Stop: Integer := 1 to 2 do begin
      var Deadline := GetTickCount64 + 60000;
      while (Handler.Raised < Stop) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
        if not Session.PumpGuarded then
          Inc(Failed);
      Assert.AreEqual(Stop, Handler.Raised, Format('stop %d was never notified', [Stop]));
      Assert.AreEqual(Stop, Failed, Format('PumpGuarded did not say that the pump raised at stop %d', [Stop]));
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State), Format('the session is not stopped at stop %d', [Stop]));
      Inc(Notices, NoticesIn(Session.DrainDebuggerOutput));
      // Said once: the same failure at the second stop adds no second notice.
      Assert.AreEqual(1, Notices, Format('notices about the failure after stop %d', [Stop]));
      // The session is still one: it knows where it is and resumes.
      Assert.AreEqual(Line, StopLineOf(Session, Format('at stop %d', [Stop])), 'stopped at the wrong line');
      if Stop = 1 then
        Session.ContinueExecution;
    end;

    // And it runs the program to its end once nothing raises any more.
    Session.OnSessionStopped := nil;
    Session.SetBreakpoints(EVAL_SOURCE, []);
    Session.ContinueExecution;
    var ExitDeadline := GetTickCount64 + 60000;
    while (not Session.HasExited) and (GetTickCount64 < ExitDeadline) do
      Assert.IsTrue(Session.PumpGuarded, 'the pump raised with no handler left to raise');
    Assert.IsTrue(Session.HasExited, 'the program did not run to its end after the failures');
  finally
    if not Session.HasExited then
      Session.Terminate;
    Session.Free;
    Handler.Free;
  end;
end;

// Regression for the zombie-debuggee handle leak: after Terminate the debuggee
// must be fully reaped -- not left as a zombie held by our still-open debug port
// (which kept the .exe locked and blocked rebuilds). Asserts the process id is no
// longer a live process shortly after Terminate.
procedure TDebugSessionTests.Terminate_ReapsDebuggeeProcess;

  function ProcessIsAlive(Pid: Cardinal): Boolean;
  begin
    Result := False;
    if Pid = 0 then Exit;
    var H := OpenProcess(PROCESS_QUERY_INFORMATION, False, Pid);
    if H = 0 then Exit;   // gone (or access denied -- treated as not-our-live-zombie)
    try
      var Code: DWORD := 0;
      if GetExitCodeProcess(H, Code) then
        Result := (Code = STILL_ACTIVE);
    finally
      CloseHandle(H);
    end;
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Pid := Session.DebuggeeProcessId;
    Assert.IsTrue(Pid <> 0, 'no debuggee pid while stopped');
    Assert.IsTrue(ProcessIsAlive(Pid), 'debuggee should be alive before Terminate');

    Session.Terminate;

    // Terminate drains the exit event synchronously, so the process should be
    // gone immediately; allow a short grace window against scheduler latency.
    var Deadline := GetTickCount64 + 3000;
    while ProcessIsAlive(Pid) and (GetTickCount64 < Deadline) do
      Sleep(20);
    Assert.IsFalse(ProcessIsAlive(Pid),
      Format('debuggee pid %d survived Terminate as a zombie', [Pid]));
  finally
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Locals_AtEvalBody_ExposeCaption;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Locals := Session.GetLocals;
    Assert.IsTrue(Length(Locals) > 0, 'no locals returned');

    var FoundCaption := False;
    for var V in Locals do
      if SameText(V.Name, 'Caption') then begin
        FoundCaption := True;
        Assert.IsTrue(V.Value.Contains('Hello'),
          'Caption value mismatch: ' + V.Value);
      end;
    Assert.IsTrue(FoundCaption, 'local Caption not found');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Evaluate_FieldAccess_ReturnsValue;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var R := Session.Evaluate('W.FValue');
    Assert.IsTrue(R.Success, 'evaluate failed: ' + R.ErrorText);
    Assert.IsTrue(R.Value.Contains('42'), 'W.FValue mismatch: ' + R.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Snapshot_HasLocationAndLocals;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Snap := Session.Snapshot;
    Assert.AreEqual(Ord(dsStopped), Ord(Snap.State), 'snapshot state not stopped');
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Snap.CurrentFile),
      'snapshot current file mismatch');
    Assert.AreEqual(Line, Snap.CurrentLine, 'snapshot current line mismatch');
    Assert.IsTrue(Length(Snap.TopFrames) > 0, 'snapshot has no frames');
    Assert.IsTrue(Length(Snap.Locals) > 0, 'snapshot has no locals');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Launches, plants ONE conditional/hit/logpoint breakpoint at a marker, and pumps
// until the session stops or the target exits (event-driven, bounded). Caller owns
// Session.Free.
function OpenSessionWithBp(const ExePath, MapPath, RsmPath, SourceRoot,
  SourceBaseName: string; Line: Integer;
  const Cond, HitCond, LogMsg: string): TDebugSession;
begin
  Result := TDebugSession.Create;
  var Opts: TLaunchOptions;
  Opts             := Default(TLaunchOptions);
  Opts.ExePath     := ExePath;
  Opts.MapPath     := MapPath;
  Opts.RsmPath     := RsmPath;
  Opts.SourceRoot  := SourceRoot;
  Opts.StopAtEntry := False;
  Result.Launch(Opts);

  var Spec: TBpLineSpec;
  Spec              := Default(TBpLineSpec);
  Spec.Line         := Line;
  Spec.Condition    := Cond;
  Spec.HitCondition := HitCond;
  Spec.LogMessage   := LogMsg;
  Result.SetBreakpoints(SourceBaseName, [Spec]);

  var Deadline := GetTickCount64 + 60000;
  while (Result.State <> dsStopped) and (not Result.HasExited) and
        (GetTickCount64 < Deadline) do
    Result.Pump;
end;

// True when the runner holds SeDebugPrivilege. DebugActiveProcess needs it on a
// standard account, so the attach test skips (rather than fails) when absent.
function HaveDebugPrivilege: Boolean;
var
  Tok: THandle;
  Luid: TLargeInteger;
  Got: DWORD;
  Buf: array[0..1023] of Byte;
  Privs: ^TTokenPrivileges;
begin
  Result := False;
  if not OpenProcessToken(GetCurrentProcess, TOKEN_QUERY, Tok) then
    Exit;
  try
    if not LookupPrivilegeValue(nil, 'SeDebugPrivilege', Luid) then
      Exit;
    Got := 0;
    GetTokenInformation(Tok, TokenPrivileges, @Buf[0], SizeOf(Buf), Got);
    if Got = 0 then
      Exit;
    Privs := @Buf[0];
    // Privileges is declared [0..0] and holds PrivilegeCount entries: the index
    // is past the declared bound on purpose, and the runner checks ranges.
    {$IFOPT R+}{$DEFINE PRIVS_RESTORE_R}{$R-}{$ENDIF}
    for var I := 0 to Integer(Privs.PrivilegeCount) - 1 do
      if Int64(Privs.Privileges[I].Luid) = Int64(Luid) then
        Exit(True);
    {$IFDEF PRIVS_RESTORE_R}{$R+}{$UNDEF PRIVS_RESTORE_R}{$ENDIF}
  finally
    CloseHandle(Tok);
  end;
end;

function FindVar(const Vars: TArray<TSessionVariable>; const Name: string;
  out V: TSessionVariable): Boolean;
begin
  for var Each in Vars do
    if SameText(Each.Name, Name) then begin
      V := Each;
      Exit(True);
    end;
  Result := False;
end;

// Returns the children of a named category ('properties'/'event handlers'/
// 'fields') among a class node's expansion rows, or nil when absent.
function GroupChildren(Session: TDebugSession;
  const Rows: TArray<TSessionVariable>; const GroupName: string): TArray<TSessionVariable>;
var G: TSessionVariable;
begin
  Result := nil;
  if FindVar(Rows, GroupName, G) and (G.Kind = vkGroup) and G.Expandable then
    Result := Session.GetChildren(G.Handle);
end;

// Finds a backing FIELD row of a class node regardless of whether the class
// expands flat (no properties) or into groups (a 'fields' category).
function FindMemberField(Session: TDebugSession; const Parent: TSessionVariable;
  const FieldName: string; out V: TSessionVariable): Boolean;
begin
  var Rows := Session.GetChildren(Parent.Handle);
  var Fields := GroupChildren(Session, Rows, 'fields');
  if Length(Fields) > 0 then
    Rows := Fields;
  Result := FindVar(Rows, FieldName, V);
end;

procedure TDebugSessionTests.ExpandVariable_Widget_ExposesFields;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Locals := Session.GetLocals;
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Locals, 'W', W), 'local W not found');
    Assert.IsTrue(W.Expandable, 'W should be expandable');
    Assert.IsTrue(W.Handle <> 0, 'W has no expansion handle');

    var FName, FValue: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, W, 'FName', FName), 'field FName not found');
    Assert.IsTrue(FName.Value.Contains('hello'), 'FName mismatch: ' + FName.Value);
    Assert.IsTrue(FindMemberField(Session, W, 'FValue', FValue), 'field FValue not found');
    Assert.IsTrue(FValue.Value.Contains('42'), 'FValue mismatch: ' + FValue.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_NestedRecord;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'local W not found');

    var FPt: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, W, 'FPt', FPt), 'record field FPt not found');
    Assert.IsTrue(FPt.Expandable and (FPt.Handle <> 0), 'FPt should be an expandable record');

    var PtFields := Session.GetChildren(FPt.Handle);
    Assert.IsTrue(Length(PtFields) >= 3, 'FPt should expose >= 3 coordinate fields');

    var AnyCoord := False;
    for var C in PtFields do
      if C.Value.Contains('1.5') or C.Value.Contains('2.5') or C.Value.Contains('3.5') then
        AnyCoord := True;
    Assert.IsTrue(AnyCoord, 'no expected coordinate value in FPt fields');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_Condition_True_Stops;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, 'W.FValue = 42', '', '');
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'condition true should have stopped');
    var Fn, Src: string; var StopLine: Integer;
    Session.GetCurrentLocation(Fn, Src, StopLine);
    Assert.AreEqual(Line, StopLine, 'stopped at wrong line');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_Condition_False_RunsToExit;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, 'W.FValue = 99', '', '');
  try
    Assert.IsTrue(Session.HasExited, 'condition false should NOT have stopped (target should exit)');
    Assert.AreNotEqual(Ord(dsStopped), Ord(Session.State), 'must not be stopped');
  finally
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_Logpoint_EmitsAndContinues;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, '', '', 'widget-value={W.FValue}');
  try
    Assert.IsTrue(Session.HasExited, 'logpoint must not stop; target should run to exit');
    var Logs := Session.DrainDebuggerOutput;
    var Joined := '';
    for var L in Logs do
      Joined := Joined + L + '|';
    Assert.IsTrue(Joined.Contains('widget-value=42'), 'logpoint message not emitted: ' + Joined);
  finally
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_HitCount_SkipsEarlyHits;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  // CTOR_BODY (TWidget.Create) is hit more than once per run. hitCondition ">=2"
  // must skip the first hit and stop on the second.
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, '', '>=2', '');
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'hit-count >=2 should have stopped on a later hit');
    var Fn, Src: string; var StopLine: Integer;
    Session.GetCurrentLocation(Fn, Src, StopLine);
    Assert.AreEqual(Line, StopLine, 'stopped at wrong line');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_DynArray_Elements;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Scores: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Scores', Scores), 'local Scores not found');
    Assert.IsTrue(Scores.Expandable and (Scores.Handle <> 0),
      'Scores (TArray<Integer>) should be expandable');

    var Elems := Session.GetChildren(Scores.Handle);
    Assert.AreEqual<Integer>(3, Length(Elems), 'expected 3 array elements');
    Assert.AreEqual('[0]', Elems[0].Name, 'element name');
    Assert.IsTrue(Elems[0].Value.Contains('10'), 'Scores[0] mismatch: ' + Elems[0].Value);
    Assert.IsTrue(Elems[1].Value.Contains('20'), 'Scores[1] mismatch: ' + Elems[1].Value);
    Assert.IsTrue(Elems[2].Value.Contains('30'), 'Scores[2] mismatch: ' + Elems[2].Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_Widget_GroupsProperties;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'local W not found');

    // A property-bearing class expands into category rows, not a flat field list.
    var Rows := Session.GetChildren(W.Handle);
    var G: TSessionVariable;
    Assert.IsTrue(FindVar(Rows, 'properties', G), 'no "properties" group');
    Assert.AreEqual(Ord(vkGroup), Ord(G.Kind), 'properties row is not a group');
    Assert.IsTrue(G.Expandable and (G.Handle <> 0), 'properties group not expandable');
    Assert.IsTrue(FindVar(Rows, 'event handlers', G), 'no "event handlers" group');
    Assert.IsTrue(FindVar(Rows, 'fields', G), 'no "fields" group');

    // The event group carries the method-pointer property; fields carry backing.
    var Events := GroupChildren(Session, Rows, 'event handlers');
    var Dummy: TSessionVariable;
    Assert.IsTrue(FindVar(Events, 'OnNotify', Dummy), 'OnNotify not in event handlers');
    var Fields := GroupChildren(Session, Rows, 'fields');
    Assert.IsTrue(FindVar(Fields, 'FValue', Dummy), 'FValue not in fields group');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_PropertyGetter_RunsGetter;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'local W not found');
    var Props := GroupChildren(Session, Session.GetChildren(W.Handle), 'properties');
    Assert.IsTrue(Length(Props) > 0, 'no properties enumerated');

    // Field-backed property reads inline.
    var PValue: TSessionVariable;
    Assert.IsTrue(FindVar(Props, 'Value', PValue), 'property Value not found');
    Assert.IsTrue(PValue.Value.Contains('42'), 'Value property mismatch: ' + PValue.Value);

    // Getter-backed property defers, then runs the getter on expand.
    // TWidget.Score = DoCalcScore = FValue*2 = 84.
    var PScore: TSessionVariable;
    Assert.IsTrue(FindVar(Props, 'Score', PScore), 'property Score not found');
    Assert.IsTrue(PScore.Expandable and (PScore.Handle <> 0),
      'Score getter should defer (be expandable)');
    Assert.AreEqual('(expand to evaluate)', PScore.Value, 'Score placeholder mismatch');

    var GetterRows := Session.GetChildren(PScore.Handle);
    Assert.AreEqual<Integer>(1, Length(GetterRows), 'getter should yield one value leaf');
    Assert.AreEqual('(value)', GetterRows[0].Name, 'getter leaf name');
    Assert.IsTrue(GetterRows[0].Value.Contains('84'),
      'Score getter value mismatch: ' + GetterRows[0].Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_IndexedProperty_IsLeaf;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'local W not found');
    var Props := GroupChildren(Session, Session.GetChildren(W.Handle), 'properties');

    var Slot: TSessionVariable;
    Assert.IsTrue(FindVar(Props, 'Slot', Slot), 'indexed property Slot not found');
    Assert.IsFalse(Slot.Expandable, 'indexed property must be a leaf');
    Assert.AreEqual('(indexed property)', Slot.Value, 'indexed property placeholder mismatch');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_VariantArray1D_Elements;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'VARIANT_BODY');
  Assert.IsTrue(Line > 0, 'VARIANT_BODY marker not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Arr: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Arr1D', Arr), 'local Arr1D not found');
    Assert.IsTrue(Arr.Expandable and (Arr.Handle <> 0), 'Arr1D should be expandable');

    var Elems := Session.GetChildren(Arr.Handle);
    Assert.AreEqual<Integer>(5, Length(Elems), 'expected 5 variant-array elements');
    Assert.AreEqual('[0]', Elems[0].Name, 'element name');
    var Expected: TArray<string> := ['10', '20', '30', '40', '50'];
    for var I := 0 to 4 do
      Assert.IsTrue(Elems[I].Value.Contains(Expected[I]),
        Format('Arr1D[%d] mismatch: %s', [I, Elems[I].Value]));
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_VariantArray2D_Elements;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'VARIANT_BODY');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Mat: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Mat', Mat), 'local Mat not found');
    Assert.IsTrue(Mat.Expandable and (Mat.Handle <> 0), 'Mat should be expandable');

    // varDouble[1..3, 1..4] -> 12 cells named [r,c]; Mat[1,1]=1.5, Mat[2,3]=7.25.
    var Elems := Session.GetChildren(Mat.Handle);
    Assert.AreEqual<Integer>(12, Length(Elems), 'expected 12 matrix elements');
    Assert.AreEqual('[1,1]', Elems[0].Name, 'first cell name');
    var C11, C23: TSessionVariable;
    Assert.IsTrue(FindVar(Elems, '[1,1]', C11), 'cell [1,1] not found');
    Assert.IsTrue(C11.Value.Contains('1.5'), 'Mat[1,1] mismatch: ' + C11.Value);
    Assert.IsTrue(FindVar(Elems, '[2,3]', C23), 'cell [2,3] not found');
    Assert.IsTrue(C23.Value.Contains('7.25'), 'Mat[2,3] mismatch: ' + C23.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Bpl_CallStack_ResolvesDeeperFrames;
begin
  // At a stop inside a runtime-loaded BPL unit, the call stack crosses module
  // boundaries. Its symbols are loaded ON DEMAND (GetCallStack detects unresolved
  // frames, EnsureModuleForPC's their module, then re-walks). This proves the
  // resolution is NOT limited to the top/stop frame -- deeper frames resolve too,
  // so expanding the stack does not give partial (address-only) results for a
  // module that has debug info.
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(HostExe, HostMap, HostRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop inside the BPL unit');
    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) >= 2, 'expected a multi-frame call stack');

    // Top frame = the BPL unit at the stop line (BPL symbols loaded on demand).
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Frames[0].SourceFile), 'top frame source (BPL)');
    Assert.AreEqual(Line, Frames[0].SourceLine, 'top frame line');

    // At least one DEEPER frame must also carry a resolved source + line -- the
    // whole visible chain resolves, not just the stop point.
    var ResolvedBeyondTop := 0;
    for var I := 1 to High(Frames) do
      if (Frames[I].SourceFile <> '') and (Frames[I].SourceLine > 0) then
        Inc(ResolvedBeyondTop);
    Assert.IsTrue(ResolvedBeyondTop >= 1,
      Format('no caller frame resolved a source line (of %d frames)', [Length(Frames)]));
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Bpl_Breakpoint_InPackageUnit_Stops;
begin
  // TestHost.exe statically references NO subject unit; it LoadPackage's
  // TestSubject.bpl (which contains TestTargetCore) at runtime. A breakpoint set
  // in a BPL-only unit must plant once the BPL loads and its symbols resolve.
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(HostExe, HostMap, HostRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at a breakpoint inside the BPL unit');
    var Fn, Src: string; var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, StopLine), 'no location in BPL frame');
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Src), 'wrong source file (BPL)');
    Assert.AreEqual(Line, StopLine, 'stopped at wrong line');

    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'W local not visible in the BPL frame');
    Assert.IsTrue(W.Expandable, 'W should be expandable (BPL TD32/DCP loaded)');
    var FV: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, W, 'FValue', FV) and FV.Value.Contains('42'),
      'FValue=42 not readable in the BPL object');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// Regression: dbghelp must learn about modules mapped AFTER its initialisation.
// SymInitialize(fInvadeProcess=True) enumerates only the modules present at that
// instant, and it used to run lazily on the FIRST stack walk. A client that walks
// the stack at the entry stop (VS Code does: the entry stop is a stop like any
// other) therefore froze dbghelp's module list before any runtime-loaded package
// existed. StackWalk64 then had no .pdata unwind info inside the BPL and fell back
// to the AMD64 leaf convention (return address := [RSP]); just past a Delphi
// prologue RSP == RBP == the bottom of the frame, so it read an uninitialised local
// and the walk stopped after ONE frame. The same nil function table broke
// CallerReturnAddress, so step-out silently degenerated into a single-instruction
// step inside the SAME function and still reported success.
procedure TDebugSessionTests.Bpl_StackWalk_AfterEarlyWalk_ResolvesFramesAndStepsOut;

  procedure PumpUntilStopped(Session: TDebugSession; TimeoutMs: Cardinal);
  begin
    var Deadline := GetTickCount64 + TimeoutMs;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
  end;

  function CurrentRsp(Session: TDebugSession): UInt64;
  begin
    Result := 0;
    for var R in Session.GetRegisters do
      if SameText(R.Name, 'RSP') then
        Exit(R.Value);
  end;

begin
  var Line := MarkerLineInFile(PackageSrc, 'PKG_INNER_BODY');
  Assert.IsTrue(Line > 0, 'marker PKG_INNER_BODY not found in TestPkgUnit.pas');

  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;
    Opts.Args        := '--load-package';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
    PumpUntilStopped(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');

    // THE TRIGGER: one stack walk while only the exe (and the system DLLs) is
    // mapped. Everything below must behave exactly as if it had never run.
    Session.GetCallStack;

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints('TestPkgUnit.pas', [LineSpec]);
    Session.ContinueExecution;
    PumpUntilStopped(Session, 60000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at PKG_INNER_BODY inside the runtime-loaded package');

    // PkgInner is call-free, so at its first statement RSP still equals RBP: the
    // leaf-convention fallback reads a local here and truncates the walk to 1.
    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) >= 3,
      Format('expected >= 3 frames inside the BPL, got %d (dbghelp has no unwind ' +
        'info for a module mapped after SymInitialize)', [Length(Frames)]));
    Assert.IsTrue(Frames[1].FunctionName.Contains('PkgAdd'),
      'frame 1 must be the BPL caller PkgAdd, got: ' + Frames[1].FunctionName);

    var FuncEntryBefore := Frames[0].FuncEntryVA;
    var RspBefore       := CurrentRsp(Session);
    Assert.IsTrue(RspBefore <> 0, 'no RSP before step-out');

    Session.StepOut;
    PumpUntilStopped(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'step-out produced no stop');

    var After := Session.GetCallStack;
    Assert.IsTrue(Length(After) > 0, 'no frames after step-out');
    Assert.IsFalse(After[0].FunctionName.Contains('PkgInner'),
      'step-out must leave PkgInner, but stopped in: ' + After[0].FunctionName);
    Assert.AreNotEqual(FuncEntryBefore, After[0].FuncEntryVA,
      'step-out stayed inside the same function (it single-stepped a few bytes)');
    Assert.IsTrue(CurrentRsp(Session) > RspBefore,
      Format('step-out must unwind to a HIGHER RSP; before=$%x after=$%x',
        [RspBefore, CurrentRsp(Session)]));
  finally
    if Session.State = dsStopped then
      Session.Terminate;
    Session.Free;
  end;
end;

// F22 regression: the state a CLIENT is told must track reality.
//
// A breakpoint set in a unit that lives in a not-yet-loaded package is correctly
// reported unverified at set time. When the package loads, the session re-posts the
// spec, the line resolves, the INT3 is planted and the breakpoint fires -- but
// ListBreakpoints (the array the MCP `list_breakpoints` tool serialises, and the
// only thing a non-DAP client can see) kept returning the stale set-time value.
// Observed live twice: two breakpoints reported unverified and then both hit.
//
// This asserts on the client-visible answer, not on any internal flip dictionary.
procedure TDebugSessionTests.Bpl_ListBreakpoints_ReportsVerified_AfterPackageLoads;

  procedure PumpUntilStopped(Session: TDebugSession; TimeoutMs: Cardinal);
  begin
    var Deadline := GetTickCount64 + TimeoutMs;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
  end;

  function ReportedVerified(Session: TDebugSession; Line: Integer): Boolean;
  begin
    Result := False;
    for var Bp in Session.ListBreakpoints do
      if (Bp.Line = Line) and SameText(ExtractFileName(Bp.SourceFile), 'TestPkgUnit.pas') then
        Exit(Bp.Verified);
  end;

begin
  var Line := MarkerLineInFile(PackageSrc, 'PKG_BP');
  Assert.IsTrue(Line > 0, 'marker PKG_BP not found in TestPkgUnit.pas');

  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;   // stop BEFORE TestPackage.bpl is loaded
    Opts.Args        := '--load-package';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
    PumpUntilStopped(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    var Initial := Session.SetBreakpoints('TestPkgUnit.pas', [LineSpec]);
    Assert.AreEqual<Integer>(1, Length(Initial), 'expected one breakpoint back');
    Assert.IsFalse(Initial[0].Verified,
      'precondition: the package is not loaded yet, so the breakpoint cannot be verified');
    Assert.IsFalse(ReportedVerified(Session, Line),
      'precondition: ListBreakpoints must agree it is unverified before the package loads');

    // Run on: LoadPackage maps TestPackage.bpl, its symbols load, the spec is
    // re-posted and the breakpoint plants -- and then HITS.
    Session.ContinueExecution;
    PumpUntilStopped(Session, 60000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at PKG_BP inside the runtime-loaded package');

    var Fn, Src: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, StopLine), 'no location at the BPL stop');
    Assert.AreEqual('TestPkgUnit.pas', ExtractFileName(Src), 'stopped in the wrong file');
    Assert.AreEqual(Line, StopLine, 'stopped at the wrong line');

    // The breakpoint just fired, so any client asking for its state must be told
    // it is verified.
    Assert.IsTrue(ReportedVerified(Session, Line),
      'ListBreakpoints still reports the breakpoint unverified after it actually fired');
  finally
    if Session.State = dsStopped then
      Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.GetVariable_LocalAndExpression;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    // A local by name -> carries an expansion handle.
    var W := Session.GetVariable('W');
    Assert.AreEqual('W', W.Name, 'name');
    Assert.IsTrue(W.Expandable and (W.Handle <> 0), 'W local should be expandable with a handle');

    // An expression (not a bare local) -> evaluated.
    var FV := Session.GetVariable('W.FValue');
    Assert.IsTrue(FV.Value.Contains('42'), 'W.FValue mismatch: ' + FV.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// F1 regression: pausing a running target uses DebugBreakProcess, which injects a
// transient thread that runs the INT3 -- so the stop lands on a thread with no user
// stack. The engine must retarget the report to a real user thread (the main
// thread), so the pause shows a usable location/stack instead of empty frames.
// F17: while debugging, the session memory-maps the target .exe (TD32 symbols), so it
// is locked. After Terminate the session must RELEASE those mappings, otherwise the
// .exe stays locked (blocking a rebuild) until the next launch.
procedure TDebugSessionTests.Terminate_ReleasesSymbolFileLock;

  function CanOpenExclusive(const Path: string): Boolean;
  begin
    Result := False;
    try
      var FS := TFileStream.Create(Path, fmOpenReadWrite or fmShareExclusive);
      FS.Free;
      Result := True;
    except
      // still locked
    end;
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'session did not stop');
    // While stopped, the target is both running and symbol-mapped -> locked.
    Assert.IsFalse(CanOpenExclusive(TargetExe),
      'exe should be locked while a debug session holds its symbols');

    Session.Terminate;

    // The debuggee is reaped AND the symbol mappings released -> the exe unlocks.
    // Allow a short window for the OS to drop the terminated process' image lock.
    var Deadline := GetTickCount64 + 3000;
    while (not CanOpenExclusive(TargetExe)) and (GetTickCount64 < Deadline) do
      Sleep(30);
    Assert.IsTrue(CanOpenExclusive(TargetExe),
      'exe still locked after Terminate -- the session did not release its symbol files (F17)');
  finally
    Session.Free;
  end;
end;

// Sibling of the one above, on the path the user actually hit: the target exits
// ON ITS OWN and NOTHING calls Terminate. A held handle to the exited process
// pins its image section and locks the .exe until the debugger process dies; on
// an attach the session routinely outlives the target, so this is the difference
// between "rebuild works" and "rebuild fails until you close the editor". The
// session is deliberately still alive at the assert -- Terminate/Destroy would
// close the handles and hide the bug -- so HandleExitProcess must release them
// by itself. Uses a private COPY so a sibling worker's lock on the shared target
// cannot masquerade as this leak.
procedure TDebugSessionTests.NaturalExit_ReleasesTheImageFileLock;

  function CanOpenExclusive(const Path: string): Boolean;
  begin
    Result := False;
    try
      var FS := TFileStream.Create(Path, fmOpenReadWrite or fmShareExclusive);
      FS.Free;
      Result := True;
    except
      // still locked
    end;
  end;

begin
  var Scratch := MakeTestScratchDir('ExitLock_');
  try
    var ProbeExe := TPath.Combine(Scratch, 'ExitLockProbe.exe');
    TFile.Copy(TargetExe, ProbeExe);
    TFile.Copy(TargetMap, TPath.ChangeExtension(ProbeExe, '.map'));
    TFile.Copy(TargetRsm, TPath.ChangeExtension(ProbeExe, '.rsm'));

    var Session := TDebugSession.Create;
    try
      var Opts         := Default(TLaunchOptions);
      Opts.ExePath     := ProbeExe;
      Opts.MapPath     := TPath.ChangeExtension(ProbeExe, '.map');
      Opts.RsmPath     := TPath.ChangeExtension(ProbeExe, '.rsm');
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := False;
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

      // Precondition, so the post-exit assert has teeth: a live, image-mapped
      // debuggee locks its own .exe. If this is already open, the later "it
      // unlocked" would prove nothing.
      Assert.IsFalse(CanOpenExclusive(ProbeExe),
        'the freshly launched target should lock its own .exe');

      // No breakpoints: the target runs every scenario and returns from its main
      // block on its own. Pump until it does.
      var Deadline := GetTickCount64 + 60000;
      while (not Session.HasExited) and (GetTickCount64 < Deadline) do
        Session.Pump;
      Assert.IsTrue(Session.HasExited, 'target did not exit on its own within 60 s');

      // The moment of truth: the session is STILL ALIVE and no one called
      // Terminate. If the exit handler released the process handle, the zombie is
      // gone and the file is free -- allow a short window for the OS to drop the
      // image lock.
      // The moment of truth: the session is STILL ALIVE and no one called
      // Terminate. The exit handler must have released the embedded-TD32
      // mapping, so the file is free for a rebuild -- allow a short window for
      // the OS to drop the image lock behind the exited process.
      var LockDeadline := GetTickCount64 + 5000;
      while (not CanOpenExclusive(ProbeExe)) and (GetTickCount64 < LockDeadline) do
        Sleep(30);
      Assert.IsTrue(CanOpenExclusive(ProbeExe),
        'the .exe is still locked after the target exited on its own -- the ' +
        'debugger is still holding the embedded-TD32 memory mapping');
    finally
      Session.Terminate;
      Session.Free;
    end;
  finally
    DeleteTempDirWithRetry(Scratch);
  end;
end;

// The BPL counterpart: a runtime package the debugger loaded symbols for must
// not stay locked after the host exits either. Private copies of host AND
// package -- LoadPackage resolves the package beside the host, i.e. the copy --
// so a sibling worker's lock on the shared ones cannot masquerade as this leak.
procedure TDebugSessionTests.NaturalExit_ReleasesTheBplFileLock;

  function CanOpenExclusive(const Path: string): Boolean;
  begin
    Result := False;
    try
      var FS := TFileStream.Create(Path, fmOpenReadWrite or fmShareExclusive);
      FS.Free;
      Result := True;
    except
      // still locked
    end;
  end;

  procedure CopyIfExists(const Src, Dst: string);
  begin
    if TFile.Exists(Src) then
      TFile.Copy(Src, Dst);
  end;

begin
  var Scratch := MakeTestScratchDir('BplLock_');
  try
    var HostCopy := TPath.Combine(Scratch, 'TestHost.exe');
    var BplCopy  := TPath.Combine(Scratch, 'TestSubject.bpl');
    TFile.Copy(HostExe, HostCopy);
    CopyIfExists(HostMap, TPath.ChangeExtension(HostCopy, '.map'));
    CopyIfExists(HostRsm, TPath.ChangeExtension(HostCopy, '.rsm'));
    var BplSrc := ExtractFilePath(HostExe) + 'TestSubject.bpl';
    Assert.IsTrue(TFile.Exists(BplSrc), 'TestSubject.bpl not built beside TestHost.exe');
    TFile.Copy(BplSrc, BplCopy);
    CopyIfExists(TPath.ChangeExtension(BplSrc, '.map'), TPath.ChangeExtension(BplCopy, '.map'));
    CopyIfExists(TPath.ChangeExtension(BplSrc, '.rsm'), TPath.ChangeExtension(BplCopy, '.rsm'));

    var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
    Assert.IsTrue(Line > 0, EVAL_MARKER + ' marker not found');

    var Session := TDebugSession.Create;
    try
      var Opts         := Default(TLaunchOptions);
      Opts.ExePath     := HostCopy;
      Opts.MapPath     := TPath.ChangeExtension(HostCopy, '.map');
      Opts.RsmPath     := TPath.ChangeExtension(HostCopy, '.rsm');
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := False;
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

      var Spec: TBpLineSpec;
      Spec      := Default(TBpLineSpec);
      Spec.Line := Line;
      Session.SetBreakpoints(EVAL_SOURCE, [Spec]);

      // Run until the host has LoadPackage'd the copy and stopped inside it --
      // that is when the package's embedded TD32 is mapped, i.e. the .bpl locked.
      var Deadline := GetTickCount64 + 60000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and
            (GetTickCount64 < Deadline) do
        Session.Pump;
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop inside the runtime package');
      Assert.IsFalse(CanOpenExclusive(BplCopy),
        'precondition: a package the debugger loaded symbols for locks its .bpl');

      // Let the host run to its own exit.
      Session.ContinueExecution;
      var ExitDeadline := GetTickCount64 + 60000;
      while (not Session.HasExited) and (GetTickCount64 < ExitDeadline) do
        Session.Pump;
      Assert.IsTrue(Session.HasExited, 'host did not exit on its own within 60 s');

      // Session still alive, no Terminate: the exit handler must have released
      // the package mapping too.
      var LockDeadline := GetTickCount64 + 5000;
      while (not CanOpenExclusive(BplCopy)) and (GetTickCount64 < LockDeadline) do
        Sleep(30);
      Assert.IsTrue(CanOpenExclusive(BplCopy),
        'the .bpl is still locked after the host exited -- the debugger is still ' +
        'holding the package''s embedded-TD32 memory mapping');
    finally
      Session.Terminate;
      Session.Free;
    end;
  finally
    DeleteTempDirWithRetry(Scratch);
  end;
end;

// F11 repro attempt: a breakpoint inside a TWO-level nested proc (Inner in Middle in
// Outer) -- the shape of SampleApp's ParseLiteralDate. The innermost frame must expose
// its OWN local and, via the scope chain, the enclosing procs' locals.
procedure TDebugSessionTests.DeepNested_LocalsResolveAtDepth2;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'DEEP_NESTED_BODY');
  Assert.IsTrue(Line > 0, 'DEEP_NESTED_BODY marker not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at DEEP_NESTED_BODY');

    var Locals := Session.GetLocals;
    var HasInner := False;
    for var L in Locals do
      if SameText(L.Name, 'InnerVal') then
        HasInner := True;
    Assert.IsTrue(HasInner,
      'InnerVal (own local of a 2-level nested proc) missing from get_locals (F11)');

    var ROuter := Session.Evaluate('OuterVal');
    Assert.IsTrue(ROuter.Success and ROuter.Value.Contains('314'),
      'OuterVal (enclosing scope) not resolved: ' + ROuter.Value + ' / ' + ROuter.ErrorText);
    var RMid := Session.Evaluate('MiddleStr');
    Assert.IsTrue(RMid.Success and RMid.Value.Contains('middle'),
      'MiddleStr (enclosing scope) not resolved: ' + RMid.Value + ' / ' + RMid.ErrorText);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// F11 exception-stop variant: SampleApp's failing case stopped on a FIRST-CHANCE
// exception inside a 2-level nested proc, not a breakpoint. This drives the target's
// --run-deep-nested-raise scenario and asserts the nested frame's locals still
// resolve at the raise site.
// An AV inside ntdll must be reported AT the fault. Both bitnesses are driven
// here rather than in a Win32 mirror, and failures are COLLECTED rather than
// asserted per case: both executables are called NoSourceStop.exe, so a message
// built from the file name cannot say which one failed, and a first-failure
// abort would hide the second (docs/TRAPS.md, "Fixture design").
procedure TDebugSessionTests.ExceptionInOsCode_TopFrameIsTheFaultingFrame;

  function FaultFrameProblem(const ExePath: string): string;
  begin
    var Session := TDebugSession.Create;
    try
      var Opts: TLaunchOptions;
      Opts             := Default(TLaunchOptions);
      Opts.ExePath     := ExePath;
      Opts.Args        := '-os';
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := True;
      if not Session.Launch(Opts) then
        Exit('Launch returned False');

      var D0 := GetTickCount64 + 30000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < D0) do
        Session.Pump;
      Session.ContinueExecution;
      var Deadline := GetTickCount64 + 30000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
        Session.Pump;
      if Session.State <> dsStopped then
        Exit('did not stop on the access violation');

      var Frames := Session.GetCallStack;
      if Length(Frames) = 0 then
        Exit('the exception stop produced no frames at all');

      // The fault is in ntdll (RtlMoveMemory reading address $1), so frame 0
      // must name ntdll and carry no source. Before the fix it was the Delphi
      // caller in NoSourceStop.exe, with source.
      if not Frames[0].ModuleName.ToLower.Contains('ntdll') then
        Exit(Format('frame 0 is "%s" in %s (source "%s") -- the faulting ntdll' +
          ' frame was trimmed away', [Frames[0].FunctionName,
          Frames[0].ModuleName, Frames[0].SourceFile]));

      // And the stack below it must still reach our own code, so the trim change
      // did not simply stop producing a usable stack.
      var SawOurCode := False;
      for var F in Frames do
        if SameText(ExtractFileName(F.SourceFile), 'NoSourceStop.dpr') then
          SawOurCode := True;
      if not SawOurCode then
        Exit('no frame below the fault resolves to NoSourceStop.dpr');

      Result := '';
    finally
      Session.Terminate;
      Session.Free;
    end;
  end;

begin
  var Problems: TArray<string> := nil;
  for var Bitness in ['Win64', 'Win32'] do begin
    var Exe := TargetDir + Bitness + '\Debug\NoSourceStop.exe';
    Assert.IsTrue(FileExists(Exe),
      'fixture missing: ' + Exe + ' -- run build_target.bat');
    var Problem := FaultFrameProblem(Exe);
    if Problem <> '' then
      Problems := Problems + [Bitness + ': ' + Problem];
  end;
  Assert.IsTrue(Length(Problems) = 0,
    'exception stop did not report the faulting frame -- ' +
    string.Join(' | ', Problems));
end;

// Pins the frames-versus-active-frame separation at an exception stop, using the
// ordinary Delphi `raise` path (the common case, and the one that regressed when
// the trim stopped discarding the plumbing):
//
//   * the call stack still holds the frames ABOVE the raise site -- nothing is
//     removed to make the answer convenient;
//   * with no frame selected, locals and evaluate answer for the raising
//     procedure, not for the RTL/OS frame the thread is parked in;
//   * naming frame 0 explicitly answers for frame 0, empty locals included. A
//     client that asks for the frame the exception was delivered in must not be
//     handed a different frame's variables under that frame's name.
//
// Both bitnesses, failures COLLECTED: both executables are called TestTarget.exe
// so a message built from the path cannot say which one failed, and a
// first-failure abort would hide the second (docs/TRAPS.md, "Fixture design").
procedure TDebugSessionTests.ExceptionStop_DefaultFrameServesLocals_ExplicitSelectionWins;

  function HasLocal(const Locals: TArray<TSessionVariable>;
    const Name: string): Boolean;
  begin
    Result := False;
    for var L in Locals do
      if SameText(L.Name, Name) then
        Exit(True);
  end;

  function FrameSelectionProblem(const Bitness: string): string;
  begin
    var Dir := TargetDir + Bitness + '\Debug\';
    var Session := TDebugSession.Create;
    try
      var Opts: TLaunchOptions;
      Opts             := Default(TLaunchOptions);
      Opts.ExePath     := Dir + 'TestTarget.exe';
      Opts.Args        := '--run-deep-nested-raise';
      Opts.MapPath     := Dir + 'TestTarget.map';
      Opts.RsmPath     := Dir + 'TestTarget.rsm';
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := True;
      if not Session.Launch(Opts) then
        Exit('Launch returned False');

      var D0 := GetTickCount64 + 30000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < D0) do
        Session.Pump;
      Session.ContinueExecution;
      var Deadline := GetTickCount64 + 30000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
        Session.Pump;
      if Session.State <> dsStopped then
        Exit('did not stop on the first-chance raise');

      var Frames := Session.GetCallStack;
      var RaiseIdx := -1;
      for var F in Frames do
        if SameText(F.FunctionName, 'RnInner') and
           SameText(ExtractFileName(F.SourceFile), EVAL_SOURCE) then begin
          RaiseIdx := F.Index;
          Break;
        end;
      if RaiseIdx < 0 then
        Exit('the raising procedure RnInner is not on the reported call stack');
      // At a DELPHI RAISE the plumbing above the raise site IS trimmed, so the
      // raising procedure must be frame 0. That is the decided behaviour: above
      // a `raise` every frame is RTL/OS plumbing by construction, so nothing of
      // value is lost, and the maintainer wants the Call Stack to open there.
      //
      // The opposite case -- a HARDWARE FAULT, where frame 0 must be the fault
      // itself and nothing may be trimmed -- is pinned separately by
      // ExceptionInOsCode_TopFrameIsTheFaultingFrame. The two together are what
      // prove the gate is on the exception KIND rather than on whether a frame
      // happens to have source.
      if RaiseIdx <> 0 then
        Exit(Format('RnInner is frame %d -- at a Delphi raise the plumbing above' +
          ' the raise site should have been trimmed', [RaiseIdx]));
      if Session.DefaultFrameIndex <> RaiseIdx then
        Exit(Format('DefaultFrameIndex is %d, expected %d (the raising frame)',
          [Session.DefaultFrameIndex, RaiseIdx]));

      if not HasLocal(Session.GetLocals, 'RnInnerVal') then
        Exit('RnInnerVal missing with no frame selected -- locals did not come ' +
          'from the default frame');
      // Evaluate takes the same default. A local of the RAISING procedure, not
      // an enclosing one: the x86 nested-proc static link reaches only one level
      // up, so `RnOuter` would fail on Win32 for a reason that has nothing to do
      // with frame selection.
      var Inner := Session.Evaluate('RnInnerVal');
      if not (Inner.Success and Inner.Value.Contains('277')) then
        Exit('evaluate with no frame did not resolve RnInnerVal: ' + Inner.Value +
          ' / ' + Inner.ErrorText);

      // Explicit beats default. It has to be pinned on a frame that DIFFERS
      // from the default, and at a Delphi raise the default IS frame 0 -- so
      // selecting 0 here would prove nothing. Frame 1 is RnMiddle, whose own
      // local is RnMid and which must NOT show the raising frame's RnInnerVal.
      Session.SelectFrame(1);
      var MidLocals := Session.GetLocals;
      if HasLocal(MidLocals, 'RnInnerVal') then
        Exit('selecting frame 1 still returned the default frame''s locals');
      if not HasLocal(MidLocals, 'RnMid') then
        Exit('frame 1 did not yield its own local RnMid');
      Session.ClearFrame;
      if not HasLocal(Session.GetLocals, 'RnInnerVal') then
        Exit('ClearFrame did not restore the default frame');

      Result := '';
    finally
      Session.Terminate;
      Session.Free;
    end;
  end;

begin
  var Problems: TArray<string> := nil;
  for var Bitness in ['Win64', 'Win32'] do begin
    var Exe := TargetDir + Bitness + '\Debug\TestTarget.exe';
    Assert.IsTrue(FileExists(Exe),
      'fixture missing: ' + Exe + ' -- run build_target.bat');
    var Problem := FrameSelectionProblem(Bitness);
    if Problem <> '' then
      Problems := Problems + [Bitness + ': ' + Problem];
  end;
  Assert.IsTrue(Length(Problems) = 0,
    'exception-stop frame selection is wrong -- ' + string.Join(' | ', Problems));
end;

procedure TDebugSessionTests.DeepNested_LocalsResolveAtExceptionStop;
begin
  var Session := TDebugSession.Create;
  try
    var Opts: TLaunchOptions;
    Opts             := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.Args        := '--run-deep-nested-raise';
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    // Pump to the entry stop, then continue; the default filters break on the
    // first-chance raise inside InnerLevel.
    var D0 := GetTickCount64 + 30000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < D0) do
      Session.Pump;
    Session.ContinueExecution;
    var Deadline := GetTickCount64 + 30000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop on the first-chance raise');

    var Fn, Src: string; var Ln: Integer;
    Session.GetCurrentLocation(Fn, Src, Ln);
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Src),
      'exception did not stop in the nested proc source: ' + Src);

    var Locals := Session.GetLocals;
    var HasInner := False;
    for var L in Locals do
      if SameText(L.Name, 'RnInnerVal') then
        HasInner := True;
    Assert.IsTrue(HasInner,
      'RnInnerVal missing at an EXCEPTION stop in a 2-level nested proc (F11)');
    var ROuter := Session.Evaluate('RnOuter');
    Assert.IsTrue(ROuter.Success and ROuter.Value.Contains('271'),
      'RnOuter (enclosing scope) not resolved at exception stop: ' + ROuter.Value + ' / ' + ROuter.ErrorText);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// F13: the MCP frontend can configure exception break filters (which it did not
// before). This covers the wire-name -> engine-filter mapping the launch arg and the
// set_exception_filters tool both use.
procedure TDebugSessionTests.ExceptionFilters_ParseNames;
begin
  Assert.IsTrue(TDebugSession.ParseExceptionFilters(['delphi', 'unhandled']) =
    [efDelphi, efUnhandled], 'delphi+unhandled');
  Assert.IsTrue(TDebugSession.ParseExceptionFilters(['av', 'all']) =
    [efAccessViolation, efAllFirstChance], 'av+all');
  Assert.IsTrue(TDebugSession.ParseExceptionFilters([]) = [],
    'empty -> never break on first-chance');
  Assert.IsTrue(TDebugSession.ParseExceptionFilters(['bogus']) = [],
    'unknown names are ignored');
end;

procedure TDebugSessionTests.Pause_RetargetsToUserThread;
begin
  var Session := TDebugSession.Create;
  try
    var Opts: TLaunchOptions;
    Opts             := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.Args        := '--attach-pause';   // main thread Sleep(5000)s at startup
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := False;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    // Let the target start and settle into the Sleep before pausing.
    var Warm := GetTickCount64 + 1000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Warm) do
      Session.Pump;
    Assert.AreEqual(Ord(dsRunning), Ord(Session.State), 'target not running before pause');

    Session.Pause;
    var Deadline := GetTickCount64 + 8000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'pause did not stop the target');

    // The pause must report a real user thread (the main thread, in Sleep) -- its
    // stack resolves at least one user-code frame. The injected thread's stack is
    // all ntdll, so before the fix no frame carried a source file.
    var Frames := Session.GetCallStack;
    var HasUserFrame := False;
    for var F in Frames do
      if F.SourceFile <> '' then
        HasUserFrame := True;
    Assert.IsTrue(HasUserFrame,
      'pause reported a thread with no user frames -- the injected-thread bug (F1)');

    // get_threads must list threads and mark exactly one as current.
    var Threads := Session.GetThreads;
    Assert.IsTrue(Length(Threads) > 0, 'GetThreads returned no threads');
    var CurrentCount := 0;
    for var T in Threads do
      if T.IsCurrent then
        Inc(CurrentCount);
    Assert.AreEqual(1, CurrentCount, 'exactly one thread must be marked current');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Attach_ToRunningTarget_Stops;
var
  SI: TStartupInfo;
  PI: TProcessInformation;
begin
  // No SeDebugPrivilege gate: it is needed to attach to ANOTHER user's process,
  // and this test spawns its own target as the same user. With the gate this
  // reported a pass in a tenth of a second while attaching to nothing, which is
  // worse than having no test at all.

  // Spawn the target with --attach-pause: it Sleep(5000)s at startup, giving us a
  // window to attach before it races through MAIN_GCOUNTER.
  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  var CmdLine := '"' + TargetExe + '" --attach-pause';
  Assert.IsTrue(CreateProcess(nil, PChar(CmdLine), nil, nil, False,
    CREATE_NEW_CONSOLE, nil, nil, SI, PI), 'CreateProcess for attach target failed');
  CloseHandle(PI.hThread);

  var Session := TDebugSession.Create;
  try
    var Opts: TAttachOptions;
    Opts             := Default(TAttachOptions);
    Opts.ProgramPath := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Session.Attach(PI.dwProcessId, True, Opts);   // killOnDetach = True (own the target)

    var Line := MarkerLine('TestTarget.dpr', 'MAIN_GCOUNTER');
    Assert.IsTrue(Line > 0, 'MAIN_GCOUNTER marker not found');
    var Spec: TBpLineSpec;
    Spec      := Default(TBpLineSpec);
    Spec.Line := Line;
    Session.SetBreakpoints('TestTarget.dpr', [Spec]);

    var Deadline := GetTickCount64 + 25000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;

    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'attach: did not stop at the breakpoint');
    var Fn, Src: string; var StopLine: Integer;
    Session.GetCurrentLocation(Fn, Src, StopLine);
    Assert.AreEqual(Line, StopLine, 'attach: stopped at the wrong line');
  finally
    Session.Terminate;   // killOnDetach=True -> terminates the target
    Session.Free;
  end;
end;

procedure TDebugSessionTests.AttachConfig_ParsesSelectorAndPaths;
begin
  // A VS Code launch.json "attach" configuration (JSONC): the config reader must
  // pull the process selector AND the source paths (this is how attach obtains its
  // source-path configuration when driven from a project's launch.json).
  var Content :=
    '{' + sLineBreak +
    '  // attach config' + sLineBreak +
    '  "configurations": [' + sLineBreak +
    '    {' + sLineBreak +
    '      "name": "Attach MyApp",' + sLineBreak +
    '      "type": "delphi-win64",' + sLineBreak +
    '      "request": "attach",' + sLineBreak +
    '      "processName": "MyApp.exe",' + sLineBreak +
    '      "sourceRoot": "${workspaceFolder}",' + sLineBreak +
    '      "sourceSearchPaths": [ "${workspaceFolder}\\lib", "${env:PUBLIC}" ],' + sLineBreak +
    '    },' + sLineBreak +
    '  ],' + sLineBreak +
    '}';
  // Pid-scoped: several RunTests workers may execute concurrently and a shared
  // fixed name would let one worker read another's half-written config.
  var CfgPath := TPath.Combine(TPath.GetTempPath,
    Format('mcp_test_attach_%d.json', [GetCurrentProcessId]));
  TFile.WriteAllText(CfgPath, Content);

  var Opts: TAttachOptions;
  var Pid: Cardinal;
  var PName, Err: string;
  Assert.IsTrue(LaunchConfig.LoadAttachConfig(CfgPath, '', 'C:\Proj\Root', Opts, Pid, PName, Err),
    'LoadAttachConfig failed: ' + Err);
  Assert.AreEqual('MyApp.exe', PName, 'processName not extracted');
  Assert.AreEqual('C:\Proj\Root', Opts.SourceRoot, '${workspaceFolder} not resolved for sourceRoot');
  Assert.IsTrue(Length(Opts.ExtraSourcePaths) >= 1, 'sourceSearchPaths not parsed');
  Assert.AreEqual('C:\Proj\Root\lib', Opts.ExtraSourcePaths[0], '${workspaceFolder} not resolved in a search path');
end;

procedure TDebugSessionTests.LaunchConfig_ReadsACodeWorkspace;
begin
  // Shaped like the workspace the IDE plugin generates: settings first, the
  // configurations under "launch", the one folder named relative to the file.
  var Content :=
    '{' + sLineBreak +
    '  "settings": { "files.exclude": { "**/CVS": true } },' + sLineBreak +
    '  "launch": {' + sLineBreak +
    '    "version": "0.2.0",' + sLineBreak +
    '    "configurations": [' + sLineBreak +
    '      {' + sLineBreak +
    '        "type": "delphi-win64",' + sLineBreak +
    '        "request": "launch",' + sLineBreak +
    '        "name": "Debug MyApp",' + sLineBreak +
    '        "program": "${workspaceFolder}/Win64/Debug/MyApp.exe",' + sLineBreak +
    '        "sourceRoot": "${workspaceFolder}",' + sLineBreak +
    '      },' + sLineBreak +
    '    ],' + sLineBreak +
    '  },' + sLineBreak +
    '  "folders": [ { "path": "Proj" } ]' + sLineBreak +
    '}';
  // Pid-scoped for the same reason as the attach config above.
  var Dir := TPath.Combine(TPath.GetTempPath, Format('mcp_test_ws_%d', [GetCurrentProcessId]));
  TDirectory.CreateDirectory(Dir);
  var CfgPath := TPath.Combine(Dir, 'MyApp.code-workspace');
  // With a BOM, as the plugin writes it.
  TFile.WriteAllText(CfgPath, Content, TEncoding.UTF8);
  try
    var Opts: TLaunchOptions;
    var Err: string;
    Assert.IsTrue(LaunchConfig.LoadLaunchConfig(CfgPath, 'Debug MyApp', '', Opts, Err),
      'LoadLaunchConfig failed on a .code-workspace: ' + Err);
    var Folder := TPath.Combine(Dir, 'Proj');
    Assert.AreEqual(Folder, Opts.SourceRoot,
      '${workspaceFolder} must be the workspace''s first folder, relative to the file');
    Assert.AreEqual(Folder + '/Win64/Debug/MyApp.exe', Opts.ExePath, 'program not resolved');
  finally
    TDirectory.Delete(Dir, True);
  end;
end;

procedure TDebugSessionTests.LaunchConfig_AcceptsTheDelphiType;
begin
  // "delphi" is the extension's debug type and "delphi-win64" only its alias, so
  // a configuration written today carries the former.
  var Content :=
    '{ "configurations": [' + sLineBreak +
    '  { "type": "node", "request": "launch", "name": "Not ours", "program": "x.js" },' + sLineBreak +
    '  { "type": "delphi", "request": "launch", "name": "Debug MyApp", "program": "C:\\Proj\\MyApp.exe" }' + sLineBreak +
    '] }';
  var CfgPath := TPath.Combine(TPath.GetTempPath,
    Format('mcp_test_delphi_type_%d.json', [GetCurrentProcessId]));
  TFile.WriteAllText(CfgPath, Content);
  try
    var Opts: TLaunchOptions;
    var Err: string;
    Assert.IsTrue(LaunchConfig.LoadLaunchConfig(CfgPath, '', 'C:\Proj', Opts, Err),
      'a "delphi" configuration was not found: ' + Err);
    Assert.AreEqual('C:\Proj\MyApp.exe', Opts.ExePath, 'wrong configuration picked');
  finally
    TFile.Delete(CfgPath);
  end;
end;

procedure TDebugSessionTests.SetBreakpoint_KeepsTheFileOtherLines;

  function Spec(Line: Integer; const Condition: string = ''): TBpLineSpec;
  begin
    Result           := Default(TBpLineSpec);
    Result.Line      := Line;
    Result.Condition := Condition;
  end;

  function FindBreakpointOnLine(Session: TDebugSession; Line: Integer;
    out Bp: TSessionBreakpoint): Boolean;
  begin
    for var Candidate in Session.ListBreakpoints do
      if Candidate.Line = Line then begin
        Bp := Candidate;
        Exit(True);
      end;
    Result := False;
  end;

begin
  // No launch needed: before one, the session only records the breakpoints, and
  // that record is what the tool answers from.
  var Session := TDebugSession.Create;
  try
    Session.SetBreakpoint('Other.pas', Spec(5));
    Session.SetBreakpoint('Unit1.pas', Spec(10, 'i = 3'));
    Session.SetBreakpoint('Unit1.pas', Spec(20, 'j > 1'));
    Assert.AreEqual(3, Integer(Length(Session.ListBreakpoints)),
      'a second breakpoint in Unit1.pas removed the first');
    var Bp: TSessionBreakpoint;
    Assert.IsTrue(FindBreakpointOnLine(Session, 10, Bp), 'line 10 lost');
    Assert.AreEqual('i = 3', Bp.Condition, 'the kept line lost its condition');

    // The same line again REPLACES that line's breakpoint rather than adding one.
    var Replaced := Session.SetBreakpoint('Unit1.pas', Spec(10));
    Assert.AreEqual(10, Replaced.Line, 'the answer is not the line just set');
    Assert.AreEqual(3, Integer(Length(Session.ListBreakpoints)), 'setting line 10 again duplicated it');
    Assert.IsTrue(FindBreakpointOnLine(Session, 10, Bp), 'line 10 lost on replace');
    Assert.AreEqual('', Bp.Condition, 'line 10 was not replaced');
    Assert.IsTrue(FindBreakpointOnLine(Session, 20, Bp), 'line 20 lost when line 10 was replaced');
    Assert.AreEqual('j > 1', Bp.Condition, 'line 20 lost its condition');
  finally
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Launch_ProgramPathWithForwardSlashes_NamesTheModuleByItsFile;
begin
  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    // The shape variable substitution produces: a backslashed folder, a slashed tail.
    Opts.ExePath     := ExtractFileDir(TargetExe) + '/' + ExtractFileName(TargetExe);
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');
    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) > 0, 'no frames at entry');
    Assert.AreEqual(LowerCase(ExtractFileName(TargetExe)), LowerCase(Frames[0].ModuleName),
      'the main module is not named by its file alone');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Threads_StoppedThreadIsCurrent;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Threads := Session.GetThreads;
    Assert.IsTrue(Length(Threads) >= 1, 'expected at least one thread');

    var StoppedTid := Session.GetStoppedThreadId;
    Assert.IsTrue(StoppedTid <> 0, 'GetStoppedThreadId returned 0');

    var FoundCurrent := False;
    for var T in Threads do
      if T.IsCurrent then begin
        FoundCurrent := True;
        Assert.AreEqual(StoppedTid, T.OsThreadId,
          'the current thread must be the stopped thread');
        Assert.IsTrue(T.IsStopped, 'the current thread should be marked stopped');
      end;
    Assert.IsTrue(FoundCurrent, 'no thread marked IsCurrent at a stop');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// The integer value of a global as the debugger renders it (digits only, so a
// decorated display such as "5  (0x5)" reads as 5).
function EvalGlobalInt(Session: TDebugSession; const Expr: string): Int64;
begin
  var R := Session.Evaluate(Expr);
  Assert.IsTrue(R.Success, Format('evaluate %s failed: %s', [Expr, R.ErrorText]));
  var Digits := '';
  for var Ch in R.Value do
    if CharInSet(Ch, ['0'..'9']) then
      Digits := Digits + Ch
    else if Digits <> '' then
      Break;
  Assert.IsTrue(Digits <> '', 'no number in the value of ' + Expr + ': ' + R.Value);
  Result := StrToInt64(Digits);
end;

function JoinedDebuggerOutput(Session: TDebugSession): string;
begin
  Result := string.Join(sLineBreak, Session.DrainDebuggerOutput);
end;

// Shared by the x64 and the Win32 fixture. Stops at STEPWAIT_CALL, steps over
// the handshake call -- which cannot return until the worker thread runs -- and
// expects the step to land on the next line well inside the fixture's own 30 s
// wait bound. The handshake waits on an EVENT, an object with no owner the OS
// can name, so the only thing that can release the frozen worker is the
// wait-state timer: configured short here (300 ms), and the step must take at
// least that long -- an earlier release would mean the isolation was given up
// before the threshold.
procedure RunStepOverCrossThreadWaitScenario(const ExePath, MapPath, RsmPath, SourceDir: string);
const
  STEP_SOURCE = 'TestTargetCore.pas';
  RELEASE_MS  = 300;
begin
  var CallLine := MarkerLineIn(SourceDir + STEP_SOURCE, 'STEPWAIT_CALL');
  var NextLine := MarkerLineIn(SourceDir + STEP_SOURCE, 'STEPWAIT_NEXT');
  Assert.IsTrue((CallLine > 0) and (NextLine > 0), 'STEPWAIT markers not found');

  var Session := OpenSessionAtMarker(ExePath, MapPath, RsmPath, SourceDir,
    STEP_SOURCE, CallLine, '--run-step-wait', False, RELEASE_MS);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPWAIT_CALL');
    Session.DrainDebuggerOutput;

    var Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 8000);
    var Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      Format('step-over of a call that waits on another thread did not complete within %d ms: ' +
        'the worker it waits for was kept frozen for the step', [Elapsed]));
    Assert.IsTrue(Elapsed >= RELEASE_MS - 50,
      Format('the isolation was released after %d ms, before the %d ms threshold', [Elapsed, RELEASE_MS]));

    var Fn, Src: string;
    var Line: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, Line), 'no location after the step');
    Assert.AreEqual(NextLine, Line, 'step-over did not land on the next line');

    var Output := JoinedDebuggerOutput(Session);
    Assert.Contains(Output, 'Step isolation released', 'the release was not announced: ' + Output);
    Assert.Contains(Output, 'no owner', 'an event wait must be reported as an unowned wait: ' + Output);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// The stepped-over call burns CPU for 1.5 s; a spinner thread would advance if
// the step released it. With the threshold set well below the burn, the only
// thing keeping the spinner frozen is the CPU criterion: a busy thread is not
// waiting, so nothing may release the others.
procedure TDebugSessionTests.StepOver_CpuBoundCallee_KeepsOtherThreadsFrozen;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallLine := MarkerLine(STEP_SOURCE, 'STEPCPU_CALL');
  var NextLine := MarkerLine(STEP_SOURCE, 'STEPCPU_NEXT');
  Assert.IsTrue((CallLine > 0) and (NextLine > 0), 'STEPCPU markers not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-cpu', False, 300);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPCPU_CALL');
    var Before := EvalGlobalInt(Session, 'GStepCpuSpin');
    Assert.IsTrue(Before > 0, 'the spinner never ran before the stop');

    var Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 10000);
    var Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'step-over of the CPU-bound call did not complete');
    Assert.IsTrue(Elapsed >= 1400, Format('the burn took %d ms; expected ~1500', [Elapsed]));

    var Fn, Src: string;
    var Line: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, Line), 'no location after the step');
    Assert.AreEqual(NextLine, Line, 'step-over did not land on the next line');

    var After := EvalGlobalInt(Session, 'GStepCpuSpin');
    Assert.AreEqual(Before, After,
      Format('the spinner advanced from %d to %d during a step over a busy callee: ' +
        'the isolation was released although the stepped thread was not waiting', [Before, After]));
    var Output := JoinedDebuggerOutput(Session);
    Assert.IsFalse(Output.Contains('Step isolation released'), 'a release was announced: ' + Output);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// The stepped-over call blocks in EnterCriticalSection on a section a worker
// holds: a wait the OS can attribute to its owner. Wait Chain Traversal must
// find that the owner is a thread this step froze and release at once -- well
// before the timer, which is set far beyond the fixture's 2.5 s hold here -- and
// the announcement must name the lock.
procedure TDebugSessionTests.StepOver_CalleeBlockedOnHeldCriticalSection_ReleasedByWaitChain;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallLine := MarkerLine(STEP_SOURCE, 'STEPCS_CALL');
  var NextLine := MarkerLine(STEP_SOURCE, 'STEPCS_NEXT');
  Assert.IsTrue((CallLine > 0) and (NextLine > 0), 'STEPCS markers not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-cs', False, 20000);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPCS_CALL');
    Session.DrainDebuggerOutput;

    var Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 8000);
    var Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      Format('step-over of a call blocked on a critical section held by a frozen thread did not ' +
        'complete within %d ms (the timer was set to 20 s, so only Wait Chain Traversal could release)', [Elapsed]));

    var Fn, Src: string;
    var Line: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, Line), 'no location after the step');
    Assert.AreEqual(NextLine, Line, 'step-over did not land on the next line');

    var Output := JoinedDebuggerOutput(Session);
    Assert.Contains(Output, 'Step isolation released', 'the release was not announced: ' + Output);
    Assert.Contains(Output, 'critical section', 'the announcement must name the lock: ' + Output);
    Assert.Contains(Output, 'held by thread', 'the announcement must name the owning thread: ' + Output);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// stepIsolationReleaseMs = 0: the other threads stay frozen no matter how long
// the stepped thread waits. The bounded fixture's handshake gives up after
// 1.5 s, so the step lands -- with the wait reporting a timeout, which is the
// proof that the worker was never allowed to run.
procedure TDebugSessionTests.StepOver_StrictIsolation_NeverReleases;
const
  STEP_SOURCE  = 'TestTargetCore.pas';
  WAIT_TIMEOUT = 258;
begin
  var CallLine := MarkerLine(STEP_SOURCE, 'STEPWAIT_CALL');
  var NextLine := MarkerLine(STEP_SOURCE, 'STEPWAIT_NEXT');
  Assert.IsTrue((CallLine > 0) and (NextLine > 0), 'STEPWAIT markers not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-wait-bounded', False, 0);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPWAIT_CALL');
    Session.DrainDebuggerOutput;

    var Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 8000);
    var Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'the bounded handshake did not return');
    Assert.IsTrue(Elapsed >= 1400, Format('the step landed after %d ms; the 1.5 s wait should have run out', [Elapsed]));

    var Fn, Src: string;
    var Line: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, Line), 'no location after the step');
    Assert.AreEqual(NextLine, Line, 'step-over did not land on the next line');
    Assert.AreEqual(Int64(WAIT_TIMEOUT), EvalGlobalInt(Session, 'GStepWaitResult'),
      'the worker signalled the handshake, so it was released during a strict-isolation step');
    var Output := JoinedDebuggerOutput(Session);
    Assert.IsFalse(Output.Contains('Step isolation released'), 'a release was announced: ' + Output);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// stepIsolation "none" (a negative threshold): nothing is frozen, so the spinner
// advances while the busy callee runs -- the IDE's behaviour.
procedure TDebugSessionTests.StepOver_IsolationNone_NeverFreezes;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallLine := MarkerLine(STEP_SOURCE, 'STEPCPU_CALL');
  Assert.IsTrue(CallLine > 0, 'STEPCPU_CALL marker not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-cpu', False, STEP_ISOLATION_NONE);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPCPU_CALL');
    var Before := EvalGlobalInt(Session, 'GStepCpuSpin');
    Session.StepOver;
    PumpUntilStop(Session, 10000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'step-over of the CPU-bound call did not complete');
    var After := EvalGlobalInt(Session, 'GStepCpuSpin');
    Assert.IsTrue(After > Before,
      Format('the spinner did not advance (%d -> %d) although isolation was off', [Before, After]));
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.StepIsolationRelease_ToggledOffThenOn_ChangesWhetherTheWaitTimesOut;
const
  STEP_SOURCE  = 'TestTargetCore.pas';
  WAIT_TIMEOUT = 258;
begin
  var CallLine  := MarkerLine(STEP_SOURCE, 'STEPWAIT_CALL');
  var CallLine2 := MarkerLine(STEP_SOURCE, 'STEPWAIT_CALL2');
  Assert.IsTrue((CallLine > 0) and (CallLine2 > 0), 'STEPWAIT markers not found');

  // Configured to release after 300 ms; the switch then decides.
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-wait-bounded', False, 300);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPWAIT_CALL');
    Session.DrainDebuggerOutput;

    Session.SetStepIsolationAutoRelease(False);
    Assert.IsFalse(Session.GetStepIsolationState.AutoRelease, 'the switch did not turn off');
    var Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 8000);
    var Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'the bounded handshake did not return');
    Assert.IsTrue(Elapsed >= 1400, Format('OFF: the step landed after %d ms; the 1.5 s wait should have run out', [Elapsed]));
    Assert.AreEqual(Int64(WAIT_TIMEOUT), EvalGlobalInt(Session, 'GStepWaitResult'),
      'OFF: the worker answered the handshake, so it was released');
    var Output := JoinedDebuggerOutput(Session);
    Assert.IsFalse(Output.Contains('Step isolation released'), 'OFF: a release was announced: ' + Output);

    // Back ON for the second round.
    Session.SetStepIsolationAutoRelease(True);
    var State := Session.GetStepIsolationState;
    Assert.IsTrue(State.AutoRelease, 'the switch did not turn on');
    Assert.AreEqual(300, State.ReleaseMs, 'ON returns to the configured threshold');
    var Spec := Default(TBpLineSpec);
    Spec.Line := CallLine2;
    Session.SetBreakpoints(STEP_SOURCE, [Spec]);
    Session.ContinueExecution;
    PumpUntilStop(Session, 8000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not reach STEPWAIT_CALL2');

    Started := GetTickCount64;
    Session.StepOver;
    PumpUntilStop(Session, 8000);
    Elapsed := GetTickCount64 - Started;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'ON: the second handshake did not return');
    Assert.IsTrue(Elapsed < 1400, Format('ON: the step took %d ms; the worker should have been released at 300 ms', [Elapsed]));
    Assert.AreEqual(Int64(0), EvalGlobalInt(Session, 'GStepWaitResult2'), 'ON: the worker did not answer the second handshake');
    Output := JoinedDebuggerOutput(Session);
    Assert.Contains(Output, 'Step isolation released', 'ON: no release announced: ' + Output);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.StepIsolationRelease_TurnedOnDuringAStalledStep_ReleasesIt;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallLine := MarkerLine(STEP_SOURCE, 'STEPWAIT_CALL');
  Assert.IsTrue(CallLine > 0, 'STEPWAIT_CALL marker not found');

  // The 30 s handshake: strict isolation would hold it for all of that.
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, CallLine, '--run-step-wait', False, 300);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPWAIT_CALL');
    Session.SetStepIsolationAutoRelease(False);
    Session.StepOver;
    PumpUntilStop(Session, 700);
    Assert.AreEqual(Ord(dsRunning), Ord(Session.State), 'the strict step landed by itself; nothing to prove');

    var Started := GetTickCount64;
    Session.SetStepIsolationAutoRelease(True);
    PumpUntilStop(Session, 5000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      Format('turning auto-release ON during the stalled step did not release it within %d ms', [GetTickCount64 - Started]));
    Assert.Contains(JoinedDebuggerOutput(Session), 'Step isolation released');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.StepIsolationState_FollowsConfigurationAndSwitch;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var Line := MarkerLine(STEP_SOURCE, 'STEPWAIT_MAIN');
  Assert.IsTrue(Line > 0, 'STEPWAIT_MAIN marker not found');

  // Configured strict (0): the switch starts OFF and turns ON to the default.
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, Line, '--run-step-wait-bounded', False, 0);
  try
    var S := Session.GetStepIsolationState;
    Assert.IsTrue(S.FrozenPerStep);
    Assert.IsFalse(S.AutoRelease, 'stepIsolationReleaseMs 0 must start with auto-release OFF');
    Assert.Contains(DescribeStepIsolation(S), 'OFF');
    Assert.Contains(DescribeStepIsolation(S), 'Pause');
    Session.SetStepIsolationAutoRelease(True);
    S := Session.GetStepIsolationState;
    Assert.IsTrue(S.AutoRelease);
    Assert.AreEqual(DEFAULT_STEP_ISOLATION_RELEASE_MS, S.ReleaseMs, 'ON from a strict configuration uses the default');
    Assert.Contains(DescribeStepIsolation(S), 'ON');
    Assert.Contains(DescribeStepIsolation(S), '3.0 s');
    Session.SetStepIsolationAutoRelease(True, 750);
    Assert.AreEqual(750, Session.GetStepIsolationState.ReleaseMs, 'a threshold given with the switch replaces the configured one');
  finally
    Session.Terminate;
    Session.Free;
  end;

  // Configured "none": never frozen, and the text says so whatever the switch.
  Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, Line, '--run-step-wait-bounded', False, STEP_ISOLATION_NONE);
  try
    var S := Session.GetStepIsolationState;
    Assert.IsFalse(S.FrozenPerStep);
    Assert.Contains(DescribeStepIsolation(S), 'never freezes');
    Session.SetStepIsolationAutoRelease(False);
    Assert.Contains(DescribeStepIsolation(Session.GetStepIsolationState), 'never freezes');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.StepIsolation_AttributeResolution;
begin
  var Setting: Integer;
  Assert.IsFalse(ResolveStepIsolation('', False, 0, Setting), 'nothing given: not set');
  Assert.AreEqual(DEFAULT_STEP_ISOLATION_RELEASE_MS, Setting, 'the default survives when nothing is given');
  Assert.IsFalse(ResolveStepIsolation('auto', False, 0, Setting), '"auto" alone changes nothing');
  Assert.IsTrue(ResolveStepIsolation('', True, 750, Setting));
  Assert.AreEqual(750, Setting);
  Assert.IsTrue(ResolveStepIsolation('', True, 0, Setting));
  Assert.AreEqual(0, Setting, '0 = strict, never release');
  Assert.IsTrue(ResolveStepIsolation('', True, -5, Setting));
  Assert.AreEqual(STEP_ISOLATION_NONE, Setting, 'a negative value = never freeze');
  Assert.IsTrue(ResolveStepIsolation('none', True, 3000, Setting));
  Assert.AreEqual(STEP_ISOLATION_NONE, Setting, '"none" wins over a threshold');
  Assert.IsTrue(ResolveStepIsolation('NONE', False, 0, Setting), 'case-insensitive');
  Assert.AreEqual(STEP_ISOLATION_NONE, Setting);
end;

procedure TDebugSessionTests.StepOver_CallWaitingOnAnotherThread_Completes;
begin
  RunStepOverCrossThreadWaitScenario(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

// A stepped-over call that never returns (a wait nobody satisfies): Pause must
// still produce a stop. DebugBreakProcess raises the break-in on a thread it
// creates inside the target; if the step's freeze suspends threads born during
// the step, that thread never runs and every Pause is silently lost.
procedure TDebugSessionTests.Pause_DuringStepOverThatNeverReturns_BreaksIn;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var ForeverLine := MarkerLine(STEP_SOURCE, 'STEPWAIT_FOREVER');
  Assert.IsTrue(ForeverLine > 0, 'marker STEPWAIT_FOREVER not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    STEP_SOURCE, ForeverLine, '--run-step-wait-forever');
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPWAIT_FOREVER');

    Session.StepOver;
    // The call blocks: no stop arrives for as long as we care to wait.
    PumpUntilStop(Session, 700);
    Assert.AreEqual(Ord(dsRunning), Ord(Session.State),
      'the fixture call returned by itself; the scenario proves nothing');

    Session.Pause;
    PumpUntilStop(Session, 8000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'Pause during a step-over that never returns did not break in');
    Assert.IsTrue(Length(Session.GetCallStack) > 0, 'the pause stop has no call stack');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.SelectFrame_OnOtherThread_ReadsThatThreadsLocals;

  procedure PumpUntilStopped(Session: TDebugSession; TimeoutMs: Cardinal);
  begin
    var Deadline := GetTickCount64 + TimeoutMs;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, 'STEPISO_MAIN');
  Assert.IsTrue(Line > 0, 'marker STEPISO_MAIN not found');

  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := False;
    Opts.Args        := '--run-per-thread-step';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints(EVAL_SOURCE, [LineSpec]);
    PumpUntilStopped(Session, 60000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPISO_MAIN');

    // The stop is on the MAIN thread; find the spinner thread B.
    var TidB: Cardinal := 0;
    for var T in Session.GetThreads do begin
      if T.Name.Contains('StepIsoSpinB') then begin TidB := T.OsThreadId; Break; end;
      for var F in Session.GetCallStack(T.OsThreadId) do
        if F.FunctionName.Contains('StepIsoSpinB') then begin TidB := T.OsThreadId; Break; end;
      if TidB <> 0 then Break;
    end;
    Assert.IsTrue(TidB <> 0, 'spinner StepIsoSpinB not found');
    Assert.AreNotEqual(Integer(Session.GetStoppedThreadId), Integer(TidB),
      'the spinner must not be the stopped thread for this test');

    // Walk B's stack (this deliberately does NOT clobber the stopped thread's
    // cache) and then select B's own top frame, exactly as the client does.
    var FramesB := Session.GetCallStack(TidB);
    Assert.IsTrue(Length(FramesB) > 0, 'no frames for the spinner thread');
    Session.SelectFrame(0, TidB);

    // The locals must be StepIsoSpinB's -- TagB=12345 lives only on THAT stack.
    var FoundTag := False;
    for var V in Session.GetLocals do
      if SameText(V.Name, 'TagB') then begin
        FoundTag := True;
        Assert.IsTrue(V.Value.Contains('12345'),
          'TagB should read 12345 on the spinner''s frame, got: ' + V.Value);
      end;
    Assert.IsTrue(FoundTag,
      'selecting a frame of another thread must read THAT thread''s locals ' +
      '(TagB); without the thread-qualified frame cache the stopped thread''s ' +
      'locals were returned under that frame');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Per-thread stepping: two worker threads spin on their own counters; the main
// thread stops at STEPISO_MAIN with both live. Stepping the NON-stopped spinner
// must advance ONLY it -- the other spinner's counter must not move at all (proof
// every non-stepped thread was frozen) -- and run control must then target it.
procedure TDebugSessionTests.DataBp_StepCompletesWithWatchpointArmed;
begin
  RunStepCompletesWithWatchpointArmed(TargetExe, TargetMap, TargetRsm, TargetDir);
end;

procedure TDebugSessionTests.DataBp_HitDuringStep_IsNotReportedAsStepCompletion;
begin
  RunWatchpointHitDuringStepIsNotAStepCompletion(TargetExe, TargetMap, TargetRsm,
    TargetDir);
end;

procedure TDebugSessionTests.DataBp_HitOnTheSteppedInstruction_StillCompletesTheStep;
begin
  RunWatchpointHitOnTheSteppedInstructionStillCompletesTheStep(TargetExe,
    TargetMap, TargetRsm, TargetDir);
end;

procedure TDebugSessionTests.PerThreadStep_StepsOnlySelectedThread;

  procedure PumpUntilStopped(Session: TDebugSession; TimeoutMs: Cardinal);
  begin
    var Deadline := GetTickCount64 + TimeoutMs;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
  end;

  function EvalInt(Session: TDebugSession; const Expr: string): Int64;
  begin
    var R := Session.Evaluate(Expr);
    Assert.IsTrue(R.Success, Format('evaluate %s failed: %s', [Expr, R.ErrorText]));
    var Digits := '';
    for var Ch in R.Value do
      if CharInSet(Ch, ['0'..'9']) then
        Digits := Digits + Ch
      else if Digits <> '' then
        Break;
    Assert.IsTrue(Digits <> '', Format('no integer in %s value: %s', [Expr, R.Value]));
    Result := StrToInt64(Digits);
  end;

  // OS tid of the thread whose name or top frame identifies it as SpinName.
  function FindSpinnerTid(Session: TDebugSession; const SpinName: string): Cardinal;
  begin
    Result := 0;
    for var T in Session.GetThreads do begin
      if T.Name.Contains(SpinName) then
        Exit(T.OsThreadId);
      for var F in Session.GetCallStack(T.OsThreadId) do
        if F.FunctionName.Contains(SpinName) then
          Exit(T.OsThreadId);
    end;
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, 'STEPISO_MAIN');
  Assert.IsTrue(Line > 0, 'marker STEPISO_MAIN not found');

  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := False;
    Opts.Args        := '--run-per-thread-step';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints(EVAL_SOURCE, [LineSpec]);
    PumpUntilStopped(Session, 60000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPISO_MAIN');

    // Identify the two spinner threads, frozen at the stop.
    var TidB := FindSpinnerTid(Session, 'StepIsoSpinB');
    var TidC := FindSpinnerTid(Session, 'StepIsoSpinC');
    Assert.IsTrue(TidB <> 0, 'spinner StepIsoSpinB not found');
    Assert.IsTrue(TidC <> 0, 'spinner StepIsoSpinC not found');
    Assert.AreNotEqual(Integer(TidB), Integer(TidC), 'spinners collapsed to one tid');

    // The stopped thread is the main thread -- distinct from the one we step.
    Assert.AreNotEqual(Integer(Session.GetStoppedThreadId), Integer(TidB),
      'stopped thread must differ from the stepped thread for this test');

    var B0 := EvalInt(Session, 'GStepIsoB');
    var C0 := EvalInt(Session, 'GStepIsoC');

    // Step the NON-stopped thread B repeatedly. With per-thread freezing only B
    // runs during each step, so C's counter must not advance at all.
    for var I := 1 to 6 do begin
      Session.StepOver(TidB);
      PumpUntilStopped(Session, 30000);
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        Format('step %d did not land', [I]));
    end;

    var B1 := EvalInt(Session, 'GStepIsoB');
    var C1 := EvalInt(Session, 'GStepIsoC');

    Assert.AreEqual(C0, C1,
      Format('thread C advanced during B''s step (%d -> %d) -- freeze failed', [C0, C1]));
    Assert.IsTrue(B1 > B0,
      Format('stepped thread B did not advance (%d -> %d)', [B0, B1]));

    // Run control now targets the stepped thread.
    Assert.AreEqual(Integer(TidB), Integer(Session.GetStoppedThreadId),
      'stopped thread should be the stepped thread after a per-thread step');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// F19 regression. Stepping INTO a method stopped at the function's entry address,
// which already maps to the method's first source line -- so the naive "we are on
// a different source line" test was satisfied before a single prologue instruction
// had run. At that point [rbp+N] still holds the CALLER's frame, so Self and the
// by-register parameters are read out of stale bytes. A breakpoint on the same
// statement is unaffected (it binds to the line-table address, past the prologue),
// which is exactly what made this look like a value-decoding bug rather than a
// stop-location bug.
procedure TDebugSessionTests.StepInto_Method_ReportsSpilledSelfAndParams;

  procedure PumpUntilStopped(Session: TDebugSession; TimeoutMs: Cardinal);
  begin
    var Deadline := GetTickCount64 + TimeoutMs;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
  end;

  procedure AssertLocal(const Locals: TArray<TSessionVariable>;
    const Name, Expected: string);
  begin
    var V: TSessionVariable;
    Assert.IsTrue(FindVar(Locals, Name, V), 'parameter not visible after step-into: ' + Name);
    Assert.IsTrue(V.Value.Contains(Expected),
      Format('%s = %s (expected to contain %s) -- read from the caller''s frame?',
        [Name, V.Value, Expected]));
  end;

  procedure AssertSelfField(Session: TDebugSession; const Slf: TSessionVariable;
    const FieldName, Expected: string);
  begin
    var F: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, Slf, FieldName, F),
      'Self.' + FieldName + ' not readable after step-into');
    Assert.IsTrue(F.Value.Contains(Expected),
      Format('Self.%s = %s (expected to contain %s)', [FieldName, F.Value, Expected]));
  end;

begin
  var CallSite := MarkerLine(EVAL_SOURCE, 'STEPIN_CALLSITE');
  var BodyLine := MarkerLine(EVAL_SOURCE, 'STEPIN_PROBE_BODY');
  Assert.IsTrue(CallSite > 0, 'marker STEPIN_CALLSITE not found');
  Assert.IsTrue(BodyLine > 0, 'marker STEPIN_PROBE_BODY not found');

  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, CallSite);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at STEPIN_CALLSITE');

    Session.StepInto;
    PumpUntilStopped(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'step-into produced no stop');

    var FnName, SrcFile: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnName, SrcFile, StopLine),
      'no location after step-into');
    Assert.IsTrue(FnName.Contains('StepIntoProbe'),
      'step-into did not land in StepIntoProbe, got: ' + FnName);

    var Locals := Session.GetLocals;

    // Self must be a real instance, not a stale stack value that merely carries
    // the right static type.
    var Slf: TSessionVariable;
    Assert.IsTrue(FindVar(Locals, 'Self', Slf), 'Self not visible after step-into');
    Assert.IsTrue(Slf.Expandable,
      'Self is not a live instance after step-into (value: ' + Slf.Value + ')');
    AssertSelfField(Session, Slf, 'FValue', '4242');
    AssertSelfField(Session, Slf, 'FName',  'stepin-owner');

    // Each by-register parameter must hold the value the caller passed.
    AssertLocal(Locals, 'AInt', '1234');
    AssertLocal(Locals, 'AStr', 'probe-str');
    AssertLocal(Locals, 'ADbl', '2.5');

    // Reported last: the entry address maps to the method's `begin` line, so a
    // stop before the prologue completes is off by one line as well as wrong in
    // its data.
    Assert.AreEqual(BodyLine, StopLine, 'step-into reported the wrong line');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Frames_RichFieldsPopulated;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) >= 2, 'expected a nested stop (>= 2 frames)');
    Assert.IsTrue(Frames[0].IP <> 0,          'top frame IP should be non-zero');
    Assert.IsTrue(Frames[0].FrameRBP <> 0,    'top frame FrameRBP should be non-zero');
    Assert.IsTrue(Frames[0].FuncEntryVA <> 0, 'top frame FuncEntryVA should be non-zero');
    // The caller frame must also carry selection data (SelectFrame relies on it).
    Assert.IsTrue(Frames[1].FrameRBP <> 0,    'caller frame FrameRBP should be non-zero');
    Assert.IsTrue(Frames[1].FuncEntryVA <> 0, 'caller frame FuncEntryVA should be non-zero');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.SelectFrame_CallerLocalsDiffer;
begin
  // At EVAL_BODY the top frame is RunEvalTests (which has a local `Caption`);
  // its caller RunAllScenarios has no such local. Selecting frame 1 must re-root
  // GetLocals on the caller, so `Caption` disappears -- and ClearFrame restores it.
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Frames := Session.GetCallStack;   // populates the frame cache SelectFrame uses
    Assert.IsTrue(Length(Frames) >= 2, 'need >= 2 frames to select a caller');

    var Dummy: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Caption', Dummy),
      'top-frame local Caption not visible before frame selection');

    Session.SelectFrame(1);
    Assert.IsFalse(FindVar(Session.GetLocals, 'Caption', Dummy),
      'caller frame must not expose the top-frame local Caption');

    Session.ClearFrame;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Caption', Dummy),
      'ClearFrame did not restore the stopped top-frame locals');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Registers_HaveRipAndRsp;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Regs := Session.GetRegisters;
    Assert.IsTrue(Length(Regs) > 0, 'no registers returned');

    var FoundRip := False;
    var FoundRsp := False;
    for var R in Regs do begin
      if SameText(R.Name, 'RIP') then begin
        FoundRip := True;
        Assert.IsTrue(R.Value <> 0, 'RIP is zero');
      end;
      if SameText(R.Name, 'RSP') then begin
        FoundRsp := True;
        Assert.IsTrue(R.Value <> 0, 'RSP is zero');
      end;
    end;
    Assert.IsTrue(FoundRip, 'RIP not present in the register set');
    Assert.IsTrue(FoundRsp, 'RSP not present in the register set');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ResolveSourcePath_ResolvesCoreUnit;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Resolved := Session.ResolveSourcePath(EVAL_SOURCE);
    Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Resolved),
      'resolved path is not the requested source unit');
    Assert.IsTrue(TFile.Exists(Resolved),
      'ResolveSourcePath did not resolve to an existing file: ' + Resolved);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.RemoveAllBreakpoints_ClearsPlantedInt3;
begin
  // CTOR_BODY (TWidget.Create) is hit more than once per run. Stop on the first
  // hit, RemoveAllBreakpoints, then continue: if the INT3 is truly cleared the
  // target runs to exit; if RemoveAllBreakpoints failed to post the clear (the
  // old bug) the second hit stops again.
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'should stop on the first CTOR hit');

    Session.RemoveAllBreakpoints;
    Session.ContinueExecution;

    var Deadline := GetTickCount64 + 30000;
    while (not Session.HasExited) and (Session.State <> dsStopped) and
          (GetTickCount64 < Deadline) do
      Session.Pump;

    Assert.IsTrue(Session.HasExited,
      'after RemoveAllBreakpoints the target must run to exit (INT3 not cleared)');
  finally
    if Session.State = dsStopped then
      Session.Terminate;
    Session.Free;
  end;
end;

procedure PumpUntilStoppedOrExited(Session: TDebugSession; TimeoutMs: Cardinal);
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  while (Session.State <> dsStopped) and (not Session.HasExited) and
        (GetTickCount64 < Deadline) do
    Session.Pump;
end;

function LaunchStoppedAtEntry(const ExePath, MapPath, RsmPath, SourceRoot: string;
  const Args: string = ''): TDebugSession;
begin
  Result := TDebugSession.Create;
  var Opts: TLaunchOptions;
  Opts             := Default(TLaunchOptions);
  Opts.ExePath     := ExePath;
  Opts.MapPath     := MapPath;
  Opts.RsmPath     := RsmPath;
  Opts.SourceRoot  := SourceRoot;
  Opts.StopAtEntry := True;
  Opts.Args        := Args;
  Assert.IsTrue(Result.Launch(Opts), 'Launch returned False');
  PumpUntilStoppedOrExited(Result, 30000);
  Assert.AreEqual(Ord(dsStopped), Ord(Result.State), 'did not stop at entry');
end;

// The address is resolved via debug info alone (GetGotoTargetVA), never by
// stopping at a source breakpoint first -- so no hit is consumed before the
// address breakpoint is armed, which matters for AddrBp_HitCondition below.
procedure TDebugSessionTests.AddrBp_MainExe_SetAtKnownAddress_StopsThere;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir);
  try
    var VA: UInt64;
    Assert.IsTrue(Session.GetGotoTargetVA(EVAL_SOURCE, Line, VA),
      'could not resolve CTOR_BODY to a VA via debug info');

    var Bp := Session.SetAddressBreakpoint(VA, '', '', '');
    Assert.IsTrue(Bp.Verified,
      'address breakpoint inside the (already loaded) main exe must resolve: ' + Bp.Message);
    Assert.AreEqual(LowerCase(ExtractFileName(TargetExe)), LowerCase(Bp.ModuleName),
      'wrong owning module');
    Assert.AreEqual(VA - Session.Debugger.ImageBase, Bp.Rva, 'wrong module-relative RVA');
    Assert.AreEqual(VA, Bp.Address, 'echoed address must match the resolved VA');

    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'address breakpoint did not stop the target (not planted?)');

    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) > 0, 'no frames at the address-breakpoint stop');
    Assert.AreEqual(VA, Frames[0].IP, 'stopped at the wrong address');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// Conditions/hit-counts/logpoints are documented to reuse the SAME
// per-breakpoint machinery a source breakpoint already uses -- proven here
// with the exact scenario Breakpoint_HitCount_SkipsEarlyHits proves for a
// source breakpoint (CTOR_BODY fires more than once; '>=2' must skip the
// first hit), just armed by address instead of by (file, line).
procedure TDebugSessionTests.AddrBp_HitCondition_SkipsEarlyHits;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir);
  try
    var VA: UInt64;
    Assert.IsTrue(Session.GetGotoTargetVA(EVAL_SOURCE, Line, VA),
      'could not resolve CTOR_BODY to a VA via debug info');

    var Bp := Session.SetAddressBreakpoint(VA, '', '>=2', '');
    Assert.IsTrue(Bp.Verified, 'address breakpoint should resolve: ' + Bp.Message);

    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'hit-count >=2 should have stopped on a later hit');

    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) > 0, 'no frames at the address-breakpoint stop');
    Assert.AreEqual(VA, Frames[0].IP, 'stopped at the wrong address');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// An address in a module that is not currently loaded cannot be attributed
// to anything -- refused outright rather than planted at a VA that may
// belong to something else once a module maps there (docs/DISASSEMBLY_PLAN.md).
procedure TDebugSessionTests.AddrBp_RefusedWhenAddressNotInAnyLoadedModule;
begin
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir);
  try
    var Before := Length(Session.ListBreakpoints);
    var Bp := Session.SetAddressBreakpoint(1, '', '', '');
    Assert.IsFalse(Bp.Verified, 'address 0x1 must not resolve to any loaded module');
    Assert.AreNotEqual('', Bp.Message, 'a refusal must name a reason');
    Assert.AreEqual(Before, Length(Session.ListBreakpoints),
      'a refused address breakpoint must not appear in ListBreakpoints (never planted)');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// list_breakpoints (ListBreakpoints) must carry both kinds in one list, each
// stating which kind it is -- a source breakpoint that resolved to an
// address and a genuine address breakpoint are different objects with the
// same plant.
procedure TDebugSessionTests.AddrBp_ListBreakpoints_ReportsBothKinds;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir);
  try
    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints(EVAL_SOURCE, [LineSpec]);

    var VA: UInt64;
    Assert.IsTrue(Session.GetGotoTargetVA(EVAL_SOURCE, Line, VA), 'could not resolve VA');
    var AddrBp := Session.SetAddressBreakpoint(VA, '', '', '');
    Assert.IsTrue(AddrBp.Verified, 'address breakpoint should resolve: ' + AddrBp.Message);

    var FoundSource  := False;
    var FoundAddress := False;
    for var Bp in Session.ListBreakpoints do begin
      if (Bp.Kind = bkSource) and SameText(ExtractFileName(Bp.SourceFile), EVAL_SOURCE) and
         (Bp.Line = Line) then
        FoundSource := True;
      if (Bp.Kind = bkAddress) and (Bp.Id = AddrBp.Id) then begin
        FoundAddress := True;
        Assert.AreEqual(AddrBp.ModuleName, Bp.ModuleName, 'module mismatch in listing');
        Assert.AreEqual(AddrBp.Rva, Bp.Rva, 'rva mismatch in listing');
      end;
    end;
    Assert.IsTrue(FoundSource, 'the source breakpoint must still be listed, Kind=bkSource');
    Assert.IsTrue(FoundAddress, 'the address breakpoint must be listed, Kind=bkAddress');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// Mirrors RemoveAllBreakpoints_ClearsPlantedInt3's proof shape for the
// single-entry address API: after RemoveAddressBreakpoint the INT3 must be
// gone from the target, not merely from the session's own list.
procedure TDebugSessionTests.AddrBp_Remove_UnplantsAndDoesNotStopAgain;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir);
  try
    var VA: UInt64;
    Assert.IsTrue(Session.GetGotoTargetVA(EVAL_SOURCE, Line, VA), 'could not resolve VA');
    var Bp := Session.SetAddressBreakpoint(VA, '', '', '');
    Assert.IsTrue(Bp.Verified, 'address breakpoint should resolve: ' + Bp.Message);

    Assert.IsTrue(Session.RemoveAddressBreakpoint(Bp.Id), 'RemoveAddressBreakpoint returned False');
    for var LB in Session.ListBreakpoints do
      Assert.AreNotEqual(Bp.Id, LB.Id, 'removed address breakpoint still listed');

    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.IsTrue(Session.HasExited,
      'after removal the target must run to exit (INT3 not cleared)');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// The BPL fixture is where module+RVA identity earns its keep: TestPackage.bpl
// unloads and reloads ('--reload-package': load #1 -> BP fires, UnloadPackage,
// load #2 -> BP fires again). ONE SetAddressBreakpoint call, made after the
// first load, must survive that round trip and fire again on the second --
// with no second SetAddressBreakpoint call. If the address breakpoint were
// keyed on the bare VA, or the engine did not rebind on reload, the second
// load would run straight through: the engine unconditionally unplants any
// breakpoint (of either kind) whose VA falls in an unloading module's range
// (TWinDebugger.HandleUnloadDll), so only an active rebind replants it.
procedure TDebugSessionTests.AddrBp_Bpl_UnloadReload_Rebinds;
begin
  var Line := MarkerLineInFile(PackageSrc, 'PKG_BP');
  Assert.IsTrue(Line > 0, 'PKG_BP marker not found');

  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir,
    '--reload-package');
  try
    // Learn PKG_BP's address via a SOURCE breakpoint on the FIRST load, then
    // drop it -- only the address breakpoint is live from here on.
    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints('TestPkgUnit.pas', [LineSpec]);
    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'first load did not hit PKG_BP');

    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) > 0, 'no frames at first PKG_BP stop');
    var VA := Frames[0].IP;

    Session.SetBreakpoints('TestPkgUnit.pas', []);  // drop the source bp

    var Bp := Session.SetAddressBreakpoint(VA, '', '', '');
    Assert.IsTrue(Bp.Verified,
      'address breakpoint at the live PKG_BP address must resolve: ' + Bp.Message);
    Assert.AreEqual('testpackage.bpl', LowerCase(Bp.ModuleName), 'wrong owning module');
    Assert.IsTrue(Bp.Rva > 0, 'expected a nonzero module-relative RVA');

    // Continuing now runs UnloadPackage then LoadPackage #2 with NO
    // intervening user stop.
    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'address breakpoint did not re-bind and fire after unload + reload');

    var AfterFrames := Session.GetCallStack;
    Assert.IsTrue(Length(AfterFrames) > 0, 'no frames at second stop');

    var CurrentAddr: UInt64 := 0;
    var Found := False;
    for var LB in Session.ListBreakpoints do
      if LB.Id = Bp.Id then begin
        Found       := True;
        CurrentAddr := LB.Address;
        Assert.IsTrue(LB.Verified, 'ListBreakpoints must report the rebound breakpoint verified');
        Break;
      end;
    Assert.IsTrue(Found, 'address breakpoint missing from ListBreakpoints after rebind');
    // Compared against the breakpoint's CURRENTLY resolved address, not the
    // FIRST stop's VA: a reload is free to rebase the module, and the
    // identity that survives is (module, rva), not the bare VA.
    Assert.AreEqual(CurrentAddr, AfterFrames[0].IP,
      'second stop landed at an address different from the breakpoint''s current resolved address');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

// Frame-scoped rich evaluate (the shared core the DAP evaluate handler now
// delegates to): a class-instance result is expandable with a live handle whose
// children expose the widget's members; a scalar result is a plain leaf value.
procedure TDebugSessionTests.EvaluateForFrame_ClassIsExpandable_ScalarIsLeaf;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    // Class instance: expandable + a non-zero handle; its children carry FValue=42.
    var R := Session.EvaluateForFrame('W', 0);
    Assert.IsTrue(R.Success, 'EvaluateForFrame(W) failed: ' + R.ErrorText);
    Assert.IsTrue(R.Expandable, 'W should be expandable');
    Assert.IsTrue(R.Handle <> 0, 'W has no expansion handle');

    var WNode := Default(TSessionVariable);
    WNode.Handle := R.Handle;
    var FValue: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, WNode, 'FValue', FValue),
      'FValue not reachable from the EvaluateForFrame handle');
    Assert.IsTrue(FValue.Value.Contains('42'), 'FValue mismatch: ' + FValue.Value);

    // Scalar: plain '42', not expandable.
    var S := Session.EvaluateForFrame('W.FValue', 0);
    Assert.IsTrue(S.Success, 'EvaluateForFrame(W.FValue) failed: ' + S.ErrorText);
    Assert.IsTrue(S.Value.Contains('42'), 'W.FValue mismatch: ' + S.Value);
    Assert.IsFalse(S.Expandable, 'W.FValue should not be expandable');
    Assert.AreEqual(UInt64(0), UInt64(S.Handle), 'scalar must not carry a handle');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Naming frame 0 and naming no frame must give the SAME answer at an ordinary
// stop: they describe the same frame. They did not. Selecting frame 0 of the
// stopped thread CLEARED the active frame -- on the reasoning that the stopped
// RIP already is that frame -- while the no-frame path SET it from the cached
// frame record, which carries the function's NAME and entry address. Main-block
// inline variables are keyed by procedure name, so with the name absent they
// resolved through one path and reported `<name: not found>` through the other.
//
// Measured in a real session on Debugme.dpr: `evaluate localdata` answered
// 46245.498774 with no frameId and `<localdata: not found>` with frameId 0, ten
// milliseconds apart. VS Code's watch always sends the selected frame, so the
// watch said "not found" about a variable the Variables view was displaying.
procedure TDebugSessionTests.EvaluateForFrame_ExplicitFrameZero_AnswersLikeTheDefaultFrame;
begin
  var Line := MarkerLine('TestTarget.dpr', 'MAIN_GCOUNTER');
  Assert.IsTrue(Line > 0, 'MAIN_GCOUNTER marker not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    'TestTarget.dpr', Line);
  try
    // A main-block inline var: the case that exposed it, because the RSM keys
    // these by the program's procedure name and nothing else can supply it.
    var Default_ := Session.EvaluateForFrame('TheWidget', DEFAULT_FRAME_INDEX);
    Assert.IsTrue(Default_.Success,
      'precondition: TheWidget must resolve with no frame named: ' + Default_.Value);

    var Frame0 := Session.EvaluateForFrame('TheWidget', 0);
    Assert.IsTrue(Frame0.Success,
      'naming frame 0 must resolve what naming no frame resolves; got: ' + Frame0.Value);
    Assert.AreEqual(Default_.Value, Frame0.Value,
      'frame 0 and the default frame described the same frame differently');

    // And the address that backs it, which is what a memory view opens on.
    Assert.AreEqual(Default_.Address, Frame0.Address,
      'the two paths must agree on where the variable lives');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// A plain Integer local written through the session: the refreshed NewValue
// reflects the write, and a follow-up Evaluate confirms it stuck in debuggee
// memory. EDGE2_BODY exposes `SetLocal: Integer` for exactly this purpose.
procedure TDebugSessionTests.SetLocalVariable_Integer_ReadsBackChanged;
begin
  var Line := MarkerLine('TestTargetEdge2.pas', 'EDGE2_BODY');
  Assert.IsTrue(Line > 0, 'EDGE2_BODY marker not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    'TestTargetEdge2.pas', Line);
  try
    var NewValue, NewType: string;
    Assert.IsTrue(Session.SetLocalVariable('SetLocal', '99', NewValue, NewType),
      'SetLocalVariable(SetLocal:=99) failed: ' + NewValue);
    Assert.IsTrue(NewValue.Contains('99'),
      'refreshed SetLocal should read back 99, got: ' + NewValue);
    // Independent confirmation the bytes landed in the debuggee.
    var R := Session.Evaluate('SetLocal');
    Assert.IsTrue(R.Success and R.Value.Contains('99'),
      'SetLocal must evaluate to 99 after the write, got: ' + R.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// An enum local set BY NAME (not ordinal): Mode:TWorkMode starts wmRunning and
// is rewritten to wmPaused. The refreshed render must show the new member.
procedure TDebugSessionTests.SetLocalVariable_EnumByName_ReadsBackChanged;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var NewValue, NewType: string;
    Assert.IsTrue(Session.SetLocalVariable('Mode', 'wmPaused', NewValue, NewType),
      'SetLocalVariable(Mode:=wmPaused) failed: ' + NewValue);
    Assert.IsTrue(NewValue.Contains('wmPaused') or NewValue.Contains('2'),
      'Mode should read back wmPaused/2, got: ' + NewValue);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// A managed string local written through the RTL-helper path: Caption starts
// 'Hello' and is rewritten to 'World'.
procedure TDebugSessionTests.SetLocalVariable_String_ReadsBackChanged;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var NewValue, NewType: string;
    Assert.IsTrue(Session.SetLocalVariable('Caption', 'World', NewValue, NewType),
      'SetLocalVariable(Caption:=World) failed: ' + NewValue);
    Assert.IsTrue(NewValue.Contains('World'),
      'Caption should read back World, got: ' + NewValue);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Field write via a class expansion handle: W is a TWidget; its FValue:Integer
// and FName:string are writable backing fields. Set both, then re-expand W to
// confirm the change is visible through the normal read path too.
procedure TDebugSessionTests.SetFieldVariable_ViaClassHandle_WritesField;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var W: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'W', W), 'local W not found');
    Assert.IsTrue(W.Handle <> 0, 'W has no expansion handle');

    var NewValue, NewType: string;
    Assert.IsTrue(Session.SetFieldVariable(W.Handle, 'FValue', '123', NewValue, NewType),
      'SetFieldVariable(FValue:=123) failed: ' + NewValue);
    Assert.IsTrue(NewValue.Contains('123'),
      'FValue should read back 123, got: ' + NewValue);

    Assert.IsTrue(Session.SetFieldVariable(W.Handle, 'FName', 'renamed', NewValue, NewType),
      'SetFieldVariable(FName:=renamed) failed: ' + NewValue);
    Assert.IsTrue(NewValue.Contains('renamed'),
      'FName should read back renamed, got: ' + NewValue);

    // Re-expand W through the normal read path: the field really changed.
    var FValue: TSessionVariable;
    Assert.IsTrue(FindMemberField(Session, W, 'FValue', FValue), 'FValue field not found');
    Assert.IsTrue(FValue.Value.Contains('123'),
      'FValue re-read after write should be 123, got: ' + FValue.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// The "no debug info in any format" diagnostic: launching a module with no
// embedded TD32 / .map / .rsm / .jdbg must emit a clear one-time message instead
// of silently producing no lines/locals. NoDebugExe.exe is built without any debug
// switches specifically for this. Asserted through DrainDebuggerOutput -- the same
// buffer the MCP frontend surfaces via get_debugger_output -- so this also proves
// the loader console is routed to the session output when no frontend overrides it.
procedure TDebugSessionTests.MainModule_NoDebugInfo_ReportsDiagnostic;

  function DrainedContains(Session: TDebugSession; const Sub: string): Boolean;
  begin
    Result := False;
    for var Line in Session.DrainDebuggerOutput do
      if Line.Contains(Sub) then
        Exit(True);
  end;

begin
  if not TFile.Exists(NoDebugExe) then
    Assert.Fail('NoDebugExe.exe not found at ' + NoDebugExe +
      ' -- run build_target.bat first');
  var Session := TDebugSession.Create;
  try
    var Opts: TLaunchOptions;
    Opts             := Default(TLaunchOptions);
    Opts.ExePath     := NoDebugExe;
    Opts.StopAtEntry := True;   // hold at entry; the body never runs
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var Deadline := GetTickCount64 + 30000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;

    Assert.IsTrue(DrainedContains(Session, 'No debug info for'),
      'expected the no-debug-info diagnostic in the debugger output buffer');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// F23 regression: a frame whose address the providers cannot name must still
// carry its owning module and an explicit symbol state. NoDebugExe.exe is built
// without any debug switches, so every frame in it is unnameable -- previously
// it produced an empty function name and nothing else, which is also what an
// unmapped address and a still-indexing module produced.
procedure TDebugSessionTests.Frames_NoDebugInfoModule_ReportModuleAndSymbolState;
begin
  if not TFile.Exists(NoDebugExe) then
    Assert.Fail('NoDebugExe.exe not found at ' + NoDebugExe +
      ' -- run build_target.bat first');
  var Session := TDebugSession.Create;
  try
    var Opts: TLaunchOptions;
    Opts             := Default(TLaunchOptions);
    Opts.ExePath     := NoDebugExe;
    Opts.StopAtEntry := True;   // hold at the entry point, inside NoDebugExe itself
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var Deadline := GetTickCount64 + 30000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'expected a stop at the entry point');

    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) > 0, 'expected at least one frame');
    var Top := Frames[0];
    // The NAME is no longer asserted to be empty: a module without debug info
    // still has an export directory, and the frame now reads as the nearest
    // exported routine plus an offset (`__dbk_fcall_wrapper+$1330` here).
    // CallStack_OsTailFrames_AreNamedFromExports owns that behaviour. What this
    // test guards is that a name obtained that way does NOT get mistaken for
    // symbols: the module and the symbol state below must survive it, or F23
    // comes back with a nicer-looking label on it.
    Assert.AreEqual('nodebugexe.exe', LowerCase(Top.ModuleName),
      'the owning module must be reported even when the frame cannot be named');
    Assert.AreEqual(Ord(saNoSymbols), Ord(Top.Symbols),
      'the frame must be marked as lacking symbols, not left indistinguishable ' +
      'from an unknown address');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Loader integration for external `.tds` (dcc64 -VT): TdsSample.exe has no embedded
// `.debug`, so LoadMainModule must fall back to LoadFromTdsFile and register a
// provider. Asserted via the debugger-output notice.
procedure TDebugSessionTests.Tds_MainModule_LoadsExternalTds;

  function DrainedContains(Session: TDebugSession; const Sub: string): Boolean;
  begin
    Result := False;
    for var Line in Session.DrainDebuggerOutput do
      if Line.Contains(Sub) then
        Exit(True);
  end;

begin
  if not TFile.Exists(TdsSampleExe) then
    Assert.Fail('TdsSample.exe not found -- run build_target.bat first');
  var Session := TDebugSession.Create;
  try
    var Opts: TLaunchOptions;
    Opts             := Default(TLaunchOptions);
    Opts.ExePath     := TdsSampleExe;
    Opts.StopAtEntry := True;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
    var Deadline := GetTickCount64 + 30000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.IsTrue(DrainedContains(Session, 'TDS (external'),
      'the external .tds must be loaded as the main provider');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

// Staleness gate: a `.tds` older than the binary it describes must be IGNORED
// (it belongs to a previous build). Runs on an isolated copy so the real fixture
// is untouched; with the stale `.tds` skipped and no other debug info present, the
// "no debug info" diagnostic fires.
procedure TDebugSessionTests.Tds_StaleTds_Ignored;
begin
  if not TFile.Exists(TdsSampleExe) then
    Assert.Fail('TdsSample.exe not found -- run build_target.bat first');
  // Sweep what earlier runs could not delete, then work under the suite's single
  // scratch root (see TestTempDirs).
  PurgeLeftoverTempDirs('tdsstale_');
  var Dir := MakeTestScratchDir('tdsstale_');
  var Exe := TPath.Combine(Dir, 'TdsSample.exe');
  var Tds := TPath.Combine(Dir, 'TdsSample.tds');
  try
    TFile.Copy(TdsSampleExe, Exe, True);
    TFile.Copy(ChangeFileExt(TdsSampleExe, '.tds'), Tds, True);
    // Backdate the .tds well before the exe (past the SymbolFileIsStale grace).
    TFile.SetLastWriteTime(Tds, TFile.GetLastWriteTime(Exe) - 1);  // 1 day earlier

    var Session := TDebugSession.Create;
    try
      var Opts: TLaunchOptions;
      Opts             := Default(TLaunchOptions);
      Opts.ExePath     := Exe;
      Opts.StopAtEntry := True;
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
      var Deadline := GetTickCount64 + 30000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and
            (GetTickCount64 < Deadline) do
        Session.Pump;
      var Drained := Session.DrainDebuggerOutput;
      var SawStale := False;
      for var Line in Drained do
        if Line.Contains('TDS is STALE') then
          SawStale := True;
      Assert.IsTrue(SawStale, 'a .tds older than the exe must be reported STALE and ignored');
    finally
      Session.Terminate;
      Session.Free;
    end;
  finally
    // The session above has been terminated, but the image section it mapped
    // from the copied exe outlives the process object by a moment.
    DeleteTempDirWithRetry(Dir);
  end;
end;

procedure TDebugSessionTests.Prefetch_NoBreakpoints_LoadsRuntimePackageSymbols;
// THE "when" REGRESSION TEST.
//
// No breakpoint touches EITHER runtime package, so TDebugSession.HandleDllLoaded's
// eager gate never fires for them and nothing loads their symbols synchronously:
// only the background prefetcher can. The target runtime-loads two packages, and
// both must still become available. The single breakpoint used here is in the MAIN
// exe (EVAL_BODY, which runs after both LoadPackage calls) purely to give a live
// stop to observe at.
//
// DrainPrefetch is called explicitly because publication is deliberately confined
// to moments when the debuggee is not executing (see TDebugSession.Pump); the
// main-exe stop is that moment. Draining after PROCESS EXIT -- what this test used
// to do -- is gone on purpose: a debuggee exit now releases module symbol mappings
// so the .bpl unlocks for a rebuild, which is the opposite of parsing a dead
// process's file (see NaturalExit_ReleasesTheBplFileLock).
begin
  // The prefetcher ships enabled, but this test is the one that exercises it
  // deliberately, so it does not depend on the default or on the environment:
  // it turns it on for its own scope and restores whatever was there before.
  var WasEnabled := SymbolPrefetchEnabled;
  SetSymbolPrefetchEnabled(True);
  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;
    Opts.Args        := '--load-package2';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var Deadline := GetTickCount64 + 60000;
    var Pkg1 := saUnknownModule;
    var Pkg2 := saUnknownModule;

    // Entry stop first: the packages load AFTER entry, so neither is present yet.
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');
    Assert.AreEqual(Ord(saUnknownModule), Ord(Session.ModuleSymbolState('testpackage.bpl')),
      'the package must not be loaded yet at the entry stop');

    // A single breakpoint in the MAIN exe (EVAL_BODY runs after both LoadPackage
    // calls) and NONE in either package: nothing loads the packages' symbols
    // synchronously, so only the prefetcher can. It gives a LIVE, non-executing
    // moment to observe publication at -- draining after PROCESS EXIT is no longer
    // an option now that a debuggee exit releases module symbols so the .bpl
    // unlocks for a rebuild (NaturalExit_ReleasesTheBplFileLock).
    var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
    Assert.IsTrue(Line > 0, EVAL_MARKER + ' marker not found');
    var Spec: TBpLineSpec;
    Spec      := Default(TBpLineSpec);
    Spec.Line := Line;
    Session.SetBreakpoints(EVAL_SOURCE, [Spec]);
    Session.ContinueExecution;

    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not reach the main-exe EVAL_BODY stop with the packages mapped');

    // Stopped, so the debuggee is not executing and publication is allowed. The
    // prefetch worker keeps parsing while the target is paused; drain in a loop
    // until both packages -- which no breakpoint touches -- become available.
    while (GetTickCount64 < Deadline) do begin
      Session.Loader.DrainPrefetch;
      if Pkg1 = saUnknownModule then begin
        var S1 := Session.ModuleSymbolState('testpackage.bpl');
        if S1 in [saLoaded, saIndexing] then Pkg1 := S1;
      end;
      if Pkg2 = saUnknownModule then begin
        var S2 := Session.ModuleSymbolState('testpackage2.bpl');
        if S2 in [saLoaded, saIndexing] then Pkg2 := S2;
      end;
      if (Pkg1 <> saUnknownModule) and (Pkg2 <> saUnknownModule) then
        Break;
      Sleep(5);
    end;

    Assert.IsTrue(Pkg1 in [saLoaded, saIndexing],
      'TestPackage.bpl symbols were never loaded although the package was mapped ' +
      '(prefetch did not run: no breakpoint touches the package)');
    var Dump := '';
    for var M in Session.Loader.Modules do
      if M.PrefetchRequested then
        Dump := Dump + Format(' %s(avail=%d,inflight=%s)',
          [M.Name, Ord(M.SymbolAvailability), BoolToStr(M.PrefetchInFlight, True)]);
    Assert.IsTrue(Pkg2 in [saLoaded, saIndexing],
      'TestPackage2.bpl symbols were never loaded although the package was mapped.' +
      ' prefetched modules:' + Dump);
  finally
    if not Session.HasExited then Session.Terminate;
    Session.Free;
    SetSymbolPrefetchEnabled(WasEnabled);
  end;
end;

procedure TDebugSessionTests.Prefetch_ModuleLoadedSynchronously_IsNotParsedAgain;
// SINGLE-LOAD-PATH REGRESSION TEST.
//
// A breakpoint inside a package makes HandleDllLoaded load that module
// synchronously at its LOAD_DLL event. The prefetcher must then leave it alone --
// the previous background loader did not, so the worker and the dispatch thread
// parsed the same file at the same time and one of the two readers was thrown
// away after both had been built. The observable consequence of a double
// registration is duplicated providers, i.e. every local reported twice, so that
// is what is asserted here alongside the claim state.
begin
  var Line := MarkerLineInFile(PackageSrc, 'PKG_BP');
  Assert.IsTrue(Line > 0, 'marker PKG_BP not found in TestPkgUnit.pas');

  var Session := TDebugSession.Create;
  try
    var Opts         := Default(TLaunchOptions);
    Opts.ExePath     := TargetExe;
    Opts.MapPath     := TargetMap;
    Opts.RsmPath     := TargetRsm;
    Opts.SourceRoot  := TargetDir;
    Opts.StopAtEntry := True;
    Opts.Args        := '--load-package';
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    var Deadline := GetTickCount64 + 60000;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints('TestPkgUnit.pas', [LineSpec]);
    Session.ContinueExecution;
    while (Session.State <> dsStopped) and (not Session.HasExited) and
          (GetTickCount64 < Deadline) do
      Session.Pump;
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'did not stop at PKG_BP inside the runtime-loaded package');

    // The synchronous gate owns this module, so no claim may be outstanding.
    for var M in Session.Loader.Modules do
      if M.Name = 'testpackage.bpl' then
        Assert.IsFalse(M.PrefetchInFlight,
          'the prefetcher claimed a module the dispatch thread had already loaded');

    var Seen := TStringList.Create;
    try
      Seen.Sorted := True;
      for var V in Session.GetLocals do begin
        Assert.AreEqual(-1, Seen.IndexOf(V.Name),
          'local "' + V.Name + '" reported twice -- the module registered its ' +
          'providers more than once (double load)');
        Seen.Add(V.Name);
      end;
      Assert.IsTrue(Seen.Count > 0, 'no locals at all in the BPL frame');
    finally
      Seen.Free;
    end;
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

{ ------------------------------------------------------ Win32 run control -- }

function TWin32RunControlTests.RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TWin32RunControlTests.TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function TWin32RunControlTests.Win32Exe: string;
begin
  Result := TargetDir + 'Win32\Debug\TestTarget.exe';
end;

function TWin32RunControlTests.Win32Map: string;
begin
  Result := TargetDir + 'Win32\Debug\TestTarget.map';
end;

function TWin32RunControlTests.Win32Rsm: string;
begin
  Result := TargetDir + 'Win32\Debug\TestTarget.rsm';
end;

function TWin32RunControlTests.Win64Exe: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.exe';
end;

function TWin32RunControlTests.Win64Map: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.map';
end;

function TWin32RunControlTests.Win64Rsm: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.rsm';
end;

function TWin32RunControlTests.MarkerLine(const SourceBaseName,
  Marker: string): Integer;
begin
  Result := MarkerLineInFile(TargetDir + SourceBaseName, Marker);
end;

function TWin32RunControlTests.MarkerLineInFile(const SourcePath,
  Marker: string): Integer;
begin
  Result := MarkerLineIn(SourcePath, Marker);
end;

const
  W32_SOURCE = 'TestTargetEdge.pas';
  W32_MARKER = 'RECURSION_BASE_BODY';

// 1-based number of the last line of the file that is exactly `end.`, or 0.
function FinalEndLineIn(const SourcePath: string): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(SourcePath);
    for var I := Lines.Count - 1 downto 0 do
      if SameText(Trim(Lines[I]), 'end.') then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
end;

const
  // What the refusal says when the routine analysis decided it, and when the
  // analysis had nothing to say and the engine's own zero-byte test did.
  REFUSED_BY_THE_ANALYSIS = 'no instruction leads there and the byte is $00';
  REFUSED_BY_THE_FALLBACK = 'no routine analysis was available';

// A breakpoint on the final `end.` of TestTargetUsesA.pas, in the scenario that
// reads the data that record points at. Before the fix the target never ended.
// DecidedBy is the text that tells which of the two tests refused it.
procedure RunBreakpointOnAUnitsFinalEnd(const ExePath, MapPath, RsmPath,
  SourceDir: string; SetAtEntryStop: Boolean; const DecidedBy: string);
const
  UNIT_FILE = 'TestTargetUsesA.pas';
  ARGS      = '-run-uses-scope';
  REFUSAL   = 'holds data, not code';
begin
  Assert.IsTrue(FileExists(ExePath),
    '32-bit target missing -- build_target.bat should have produced ' + ExePath);
  var EndLine := FinalEndLineIn(SourceDir + UNIT_FILE);
  Assert.IsTrue(EndLine > 0, 'no final "end." line found in ' + UNIT_FILE);

  var Session := TDebugSession.Create;
  try
    var Opts := Default(TLaunchOptions);
    Opts.ExePath     := ExePath;
    Opts.MapPath     := MapPath;
    Opts.RsmPath     := RsmPath;
    Opts.SourceRoot  := SourceDir;
    Opts.Args        := ARGS;
    Opts.StopAtEntry := SetAtEntryStop;
    // Without the fix the target loops on an access violation. With the default
    // filters the session would stop on the first one and the failure would read
    // "stopped on an exception"; silenced, it reads what it is: never ended.
    Opts.ExceptionFilters    := Default(TExceptionFilters);
    Opts.ExceptionFiltersSet := True;
    Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

    if SetAtEntryStop then begin
      PumpUntilStop(Session, 30000);
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at entry');
    end;

    var Spec := Default(TBpLineSpec);
    Spec.Line := EndLine;
    var Bps := Session.SetBreakpoints(UNIT_FILE, [Spec]);
    Assert.AreEqual<NativeInt>(1, Length(Bps), 'SetBreakpoints did not answer for the line');
    if SetAtEntryStop then begin
      // The bytes are readable at a stop, so the answer must already be honest.
      Assert.IsFalse(Bps[0].Verified,
        Format('a breakpoint on %s:%d, which maps only to data, was reported verified',
          [UNIT_FILE, EndLine]));
      Session.ContinueExecution;
    end;

    var Deadline := GetTickCount64 + 30000;
    while (not Session.HasExited) and (GetTickCount64 < Deadline) do begin
      Session.Pump;
      Assert.AreNotEqual(Ord(dsStopped), Ord(Session.State),
        'the session stopped although the only breakpoint was on a line that is not code');
    end;
    Assert.IsTrue(Session.HasExited,
      'the program did not run to its end: the breakpoint on "end." was planted into data');

    // Not vacuous: the refusal must have been announced, which only happens when
    // the line really resolved to an address holding a zero byte. If the fixture
    // or the compiler stops producing that record, this fails rather than passing
    // on a breakpoint that simply never resolved.
    var Announced := False;
    var Notice := '';
    for var Line in Session.DrainDebuggerOutput do
      if Line.Contains(REFUSAL) then begin
        Announced := True;
        Notice := Line;
      end;
    Assert.IsTrue(Announced,
      'the engine never announced a refused breakpoint: the "end." record of ' + UNIT_FILE +
      ' no longer points at data, so this test proves nothing');
    // WHO refused it. Without this the test would pass on either path, and a
    // session that silently lost its analysis would go unnoticed.
    Assert.IsTrue(Notice.Contains(DecidedBy),
      Format('the refusal was not decided the expected way: wanted "%s" in "%s"', [DecidedBy, Notice]));

    for var Bp in Session.ListBreakpoints do
      if Bp.Line = EndLine then
        Assert.IsFalse(Bp.Verified,
          'the refused breakpoint is still listed as verified after the run');
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_BreakpointOnAUnitsFinalEnd_SetAtAStop_IsRefusedAndTheProgramRuns;
begin
  RunBreakpointOnAUnitsFinalEnd(Win32Exe, Win32Map, Win32Rsm, TargetDir, True,
    REFUSED_BY_THE_ANALYSIS);
end;

procedure TWin32RunControlTests.Win32_BreakpointOnAUnitsFinalEnd_SetBeforeTheProcess_IsRefusedAndTheProgramRuns;
begin
  RunBreakpointOnAUnitsFinalEnd(Win32Exe, Win32Map, Win32Rsm, TargetDir, False,
    REFUSED_BY_THE_ANALYSIS);
end;

procedure TWin32RunControlTests.Win32_BreakpointOnAUnitsFinalEnd_WithoutTheDecoder_FallsBackToTheZeroByteTest;
begin
  // ZydisTryLoad is a one-shot latch for the whole process (docs/TRAPS.md):
  // pointing it at a DLL that does not exist makes the decoder unavailable to
  // everything that asks afterwards, the session's routine analysis included.
  ZydisResetForTests;
  Assert.IsFalse(ZydisTryLoad('X:\does-not-exist\DebugSessionTests\NotReallyZydis.dll'),
    'a missing DLL must not load');
  try
    RunBreakpointOnAUnitsFinalEnd(Win32Exe, Win32Map, Win32Rsm, TargetDir, True,
      REFUSED_BY_THE_FALLBACK);
    RunBreakpointOnAUnitsFinalEnd(Win32Exe, Win32Map, Win32Rsm, TargetDir, False,
      REFUSED_BY_THE_FALLBACK);
  finally
    // Leave the latch clean for whatever runs next in this process.
    ZydisResetForTests;
  end;
end;

procedure TWin32RunControlTests.Win32_Breakpoint_BindsAndFires;
begin
  Assert.IsTrue(FileExists(Win32Exe),
    '32-bit target missing -- build_target.bat should have produced ' + Win32Exe);
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);

  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'a 32-bit target did not stop at its breakpoint');
    var FnName, SrcFile: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnName, SrcFile, StopLine),
      'stopped but no location resolved');
    Assert.AreEqual(W32_SOURCE, ExtractFileName(SrcFile), 'wrong source file');
    Assert.AreEqual(Line, StopLine, 'stopped on the wrong line');
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_BareHandlerException_RefusesWithAReason;
const
  SRC    = 'TestTargetCore.pas';
  MARKER = 'BARE_EXCEPT';
  ARGS   = '--run-bare-except';
begin
  var Line := MarkerLine(SRC, MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + MARKER);

  // The x64 control first: same source, same marker, same fixture, so a
  // failure here is about the feature and not about the fixture.
  var S64 := OpenSessionAtMarker(Win64Exe, Win64Map, Win64Rsm, TargetDir,
    SRC, Line, ARGS, {SilenceExceptionFilters=}True);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(S64.State), 'the x64 control did not stop');
    var Found64 := False;
    var Seen := '';
    for var V in S64.GetLocals do begin
      Seen := Seen + V.Name + ' ';
      if V.Name = '$exception' then begin
        Found64 := True;
        Assert.IsTrue(V.Value.Contains('bare-test-probe'),
          'x64 $exception should carry the raised message, got: ' + V.Value);
      end;
    end;
    var FnName, SrcFile: string;
    var StopLine: Integer;
    S64.GetCurrentLocation(FnName, SrcFile, StopLine);
    Assert.IsTrue(Found64,
      Format('the x64 control did not list $exception inside a bare handler ' +
             '(stopped in %s at %s:%d; locals: %s)',
             [FnName, ExtractFileName(SrcFile), StopLine, Seen]));
  finally
    S64.Free;
  end;

  var S32 := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    SRC, Line, ARGS, {SilenceExceptionFilters=}True);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(S32.State), 'the 32-bit target did not stop');
    for var V in S32.GetLocals do
      Assert.AreNotEqual('$exception', V.Name,
        'a 32-bit target cannot bound a handler block, so it must not claim to');
    // ...and asking outright must explain the limitation rather than implying
    // that nothing is being handled. A row that silently never appears is
    // indistinguishable from a bug from the outside.
    var R := S32.Evaluate('$exception');
    Assert.IsFalse(R.Value.Contains('unexpected token'),
      '$exception must parse on a 32-bit target too, got: ' + R.Value);
    Assert.IsTrue(R.Value.Contains('32-bit'),
      'the 32-bit refusal must name the reason, got: ' + R.Value);
  finally
    S32.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_CallStack_UnwindsPastRecursion;
begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Frames := Session.GetCallStack;
    // The marker sits in the base case of a recursive function, so a walk that
    // works reaches well past frame 0. A broken unwind yields one frame.
    Assert.IsTrue(Length(Frames) >= 5,
      Format('expected the recursion to unwind, got %d frame(s)', [Length(Frames)]));
    // At least one frame above the top must be a NAMED frame from the target
    // itself, not just ntdll padding.
    var NamedInTarget := 0;
    for var I := 1 to High(Frames) do
      if (Frames[I].FunctionName <> '') and
         SameText(ExtractFileExt(Frames[I].SourceFile), '.pas') then
        Inc(NamedInTarget);
    Assert.IsTrue(NamedInTarget >= 2,
      Format('expected named caller frames with Pascal sources, got %d', [NamedInTarget]));
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.UnitGlobals_ResolveOnBothBitnesses;
const
  MAIN_SOURCE = 'TestTarget.dpr';

  function EvalAt(const Exe, Map, Rsm: string; Line: Integer;
    const Expr: string): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, MAIN_SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value + ' [' + R.TypeName + ']';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + MAIN_SOURCE, 'MAIN_GCOUNTER');
  Assert.IsTrue(Line > 0, 'marker MAIN_GCOUNTER not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // TD32 stores a unit-level global under its MANGLED name, and the two
  // compilers mangle differently: dcc64 emits `_ZN14Testtargetcore8GCounterE`,
  // dcc32 emits `@Testtargetcore@GCounter`. HandleGData32 decoded only the
  // Itanium form, so on Win32 every global was indexed under its raw mangled
  // name and a watch answered "<not found>" -- while the identical source built
  // for Win64 answered correctly. The DAP suite exercises the 64-bit target
  // only, which is why nothing caught it; this test runs BOTH.
  var Failures := '';
  for var Expr in ['GCounter', 'GSink'] do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Line, Expr);
    if Got64.Contains('not found') then
      Failures := Failures + 'x64 ' + Expr + ': ' + Got64 + '; ';
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Line, Expr);
    if Got32.Contains('not found') then
      Failures := Failures + 'x86 ' + Expr + ': ' + Got32 + '; ';
  end;
  Assert.AreEqual('', Failures,
    'a unit-level global must resolve on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.StringArgToStringReturningMethod_WorksOnBothBitnesses;
const
  STEP_SOURCE = 'TestTargetCore.pas';

  function GreetAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, STEP_SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate('W.Greet(Caption)');
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + STEP_SOURCE, 'EVAL_BODY');
  Assert.IsTrue(Line > 0, 'marker EVAL_BODY not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // `function Greet(const Who: string): string` returns through the hidden
  // var-out slot AND takes an argument, which is the combination the two ABIs
  // order differently: Win64 puts the slot right after Self, Win32 puts it
  // LAST. Placing it second unconditionally made the callee write its result
  // through the argument's character data and abort -- on Win32 only, which is
  // why a no-argument string return (DoCalcUStr) kept working and hid it.
  var Failures := '';
  var Got64 := GreetAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not Got64.Contains('hi_Hello!_hello') then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := GreetAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not Got32.Contains('hi_Hello!_hello') then
    Failures := Failures + 'x86: ' + Got32 + '; ';
  Assert.AreEqual('', Failures,
    'a string argument to a string-returning method must work on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.VarOutReturns_DecodeOnBothBitnesses;
const
  STEP_SOURCE = 'TestTargetCore.pas';

  // Each expression is paired with a fragment of what it must render, so a
  // regression that reports the SLOT rather than what it points at fails on
  // the text instead of merely differing between bitnesses.
  //
  // A Variant and a dynamic array are LEAF values and must decode inline: 142
  // is FValue + 100, and [10, 20, 30] is the array with the element stride.
  // A record is not a leaf -- the established contract (mirrored from the
  // 64-bit DAP test) is that it renders as its TYPE and expands into fields,
  // so asserting a field value here would be asserting the wrong thing. The
  // type name still catches a collapse to a bare pointer.
  EXPECTED: array[0..2] of record Expr, Fragment: string end = (
    (Expr: 'W.DoCalcVariant()'; Fragment: '142'),
    (Expr: 'W.DoCalcBigRec()';  Fragment: 'TPoint3D'),
    (Expr: 'W.DoCalcDynArr()';  Fragment: '[10, 20, 30]'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, STEP_SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + STEP_SOURCE, 'EVAL_BODY');
  Assert.IsTrue(Line > 0, 'marker EVAL_BODY not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Case_ in EXPECTED do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Case_.Expr, Line);
    if not Got64.Contains(Case_.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Case_.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Case_.Expr, Line);
    if not Got32.Contains(Case_.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Case_.Expr, Got32]);
  end;
  Assert.AreEqual('', Failures,
    'a value returned through the hidden var-out slot must decode to its ' +
    'CONTENTS on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.ArrayBounds_AreEnforcedOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  // `Scores` is a TArray<Integer> holding [10, 20, 30].
  //
  // Rejections. `Scores[3]` returned 6553600 on x64 and 52074928 on x86 -- both
  // plausible integers read from past the end -- and `Scores[-1]` returned 3,
  // which is the LENGTH field sitting just below the data pointer. A wrong
  // number is worse than an error, so assert the refusal itself rather than
  // merely that the two bitnesses agree.
  //
  // The in-range cases keep the check honest, and High/Low are here because
  // they shared the defect: both reported "not supported" for the same
  // `^Integer` naming reason while Length() on the same value worked.
  DYN_CHECKS: array[0..9] of TExprCheck = (
    (Expr: 'Scores[3]';            Fragment: 'out of bounds'),
    (Expr: 'Scores[99]';           Fragment: 'out of bounds'),
    (Expr: 'Scores[-1]';           Fragment: 'out of bounds'),
    (Expr: 'Scores[100000]';       Fragment: 'out of bounds'),
    (Expr: 'Scores[0]';            Fragment: '10'),
    (Expr: 'Scores[2]';            Fragment: '30'),
    (Expr: 'Length(Scores)';       Fragment: '3'),
    (Expr: 'High(Scores)';         Fragment: '2'),
    (Expr: 'Low(Scores)';          Fragment: '0'),
    (Expr: 'Scores[High(Scores)]'; Fragment: '30'));

  // Negative control: an open-array parameter arrives as a bare (pointer, high)
  // pair with NO length header, so indexing must still work unchecked -- if the
  // header probe ever starts claiming a header here, the first two break. Its
  // length is genuinely not recoverable from memory and must be refused rather
  // than guessed; x86 answered 50013 before this.
  OPEN_CHECKS: array[0..2] of TExprCheck = (
    (Expr: 'A[0]';      Fragment: '10'),
    (Expr: 'A[2]';      Fragment: '30'),
    (Expr: 'Length(A)'; Fragment: 'no dynamic-array header'));

  // Returns the rendered value, or `<error text>` when the evaluation refused.
  function EvalAt(const Exe, Map, Rsm, SourceFile, Marker, Expr: string): string;
  begin
    var Line := MarkerLineInFile(TargetDir + SourceFile, Marker);
    if Line <= 0 then
      Exit('<marker ' + Marker + ' not found>');
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SourceFile, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

var
  Failures: string;

  procedure RunChecks(const Checks: array of TExprCheck;
    const SourceFile, Marker: string);
  begin
    for var Check in Checks do begin
      var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, SourceFile, Marker, Check.Expr);
      if not Got64.Contains(Check.Fragment) then
        Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
      var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, SourceFile, Marker, Check.Expr);
      if not Got32.Contains(Check.Fragment) then
        Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  Failures := '';
  RunChecks(DYN_CHECKS,  'TestTargetCore.pas',  'EVAL_BODY');
  RunChecks(OPEN_CHECKS, 'TestTargetEdge2.pas', 'OPEN_ARRAY_BODY');

  Assert.AreEqual('', Failures,
    'array bounds must be enforced, and an absent bound refused rather than ' +
    'invented, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.RecordArrayStride_IsTheRecordWidthOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'COLLECTIONS_BODY';

  // `ArrRec` is a TArray<TPackedRec> of two elements. TPackedRec is
  // `packed record A: Byte; B: Integer; C: Word end` -- SEVEN bytes, a width no
  // pointer-size fallback can produce on either target, which is what makes it
  // a usable fixture. Element 0 was always right; the assertions that matter
  // are on element 1, which was read at the wrong offset and returned
  // 385875968 for B on x64 and 0 for C on x86.
  //
  // `ArrObj` is a TArray<TBase>: its elements really are pointer-sized, so it
  // is the control that keeps the fix from becoming "use the declared size for
  // everything".
  CHECKS: array[0..10] of TExprCheck = (
    (Expr: 'ArrRec[0].A';       Fragment: '11'),
    (Expr: 'ArrRec[0].B';       Fragment: '12'),
    (Expr: 'ArrRec[0].C';       Fragment: '13'),
    (Expr: 'ArrRec[1].A';       Fragment: '21'),
    (Expr: 'ArrRec[1].B';       Fragment: '22'),
    (Expr: 'ArrRec[1].C';       Fragment: '23'),
    (Expr: 'SizeOf(ArrRec[0])'; Fragment: '7'),
    (Expr: 'Length(ArrRec)';    Fragment: '2'),
    (Expr: 'ArrObj[0].BaseTag'; Fragment: '1000'),
    (Expr: 'ArrObj[1].BaseTag'; Fragment: '2000'),
    (Expr: 'ArrObj[2]';         Fragment: 'out of bounds'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;
  Assert.AreEqual('', Failures,
    'an array of records must be walked with the RECORD width on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.NestedTypeNames_ResolveOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';

  // RunTypeSampler declares TColor, TColors and TBigEnum in its own `type`
  // section, so dcc32 mangles them `@Testtargettypes@RunTypeSampler$qqrv@TColor`.
  // Truncating at the `$` named all three `RunTypeSampler`, and the damage was
  // not cosmetic: with no enum type to resolve, `Big` printed 10 rather than
  // beK, `Cols` printed 5 rather than [Red, Blue], and `EmptyCols` -- an empty
  // set -- printed `Red`.
  //
  // TBigEnum matters specifically because it has 20 members: its ordinal 10 is
  // a plausible-looking number, where a 3-member enum would more likely fail
  // visibly.
  CHECKS: array[0..7] of TExprCheck = (
    (Expr: 'Col';           Fragment: 'Green'),
    (Expr: 'Big';           Fragment: 'beK'),
    (Expr: 'Cols';          Fragment: '[Red, Blue]'),
    (Expr: 'EmptyCols';     Fragment: '[]'),
    (Expr: 'Ord(Col)';      Fragment: '1'),
    (Expr: 'Ord(Big)';      Fragment: '10'),
    (Expr: 'Red in Cols';   Fragment: 'True'),
    (Expr: 'Green in Cols'; Fragment: 'False'));

  // The reported TYPE must be the declared one, never the enclosing routine --
  // the symptom that pointed at the demangler in the first place.
  TYPE_CHECKS: array[0..2] of TExprCheck = (
    (Expr: 'Col';  Fragment: 'TColor'),
    (Expr: 'Big';  Fragment: 'TBigEnum'),
    (Expr: 'Cols'; Fragment: 'TColors'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value + '  [' + R.TypeName + ']';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  for var Named in TYPE_CHECKS do begin
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Named.Expr, Line);
    if not Got32.Contains('[' + Named.Fragment + ']') then
      Failures := Failures + Format('x86 typeof(%s) -> %s; ', [Named.Expr, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a type declared inside a routine must keep its own name on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.PointerToRecord_DereferencesAndFindsFieldsOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';

  // `RecP: ^TPackedRec` points at PRec, whose fields are 1 / 2 / 3. The record
  // is `packed`, so the three fields sit at offsets 0, 1 and 5 -- a layout that
  // catches a deref landing on the wrong address rather than merely reading the
  // wrong width.
  //
  // `PI^` and `PCh` are the controls: a pointer to a PRIMITIVE must still lift
  // its value into the value slot rather than being treated as an aggregate,
  // and a PChar must still render as text.
  CHECKS: array[0..6] of TExprCheck = (
    (Expr: 'RecP^';    Fragment: 'TPackedRec'),
    (Expr: 'RecP^.A';  Fragment: '1'),
    (Expr: 'RecP^.B';  Fragment: '2'),
    (Expr: 'RecP^.C';  Fragment: '3'),
    (Expr: 'RecP.B';   Fragment: '2'),
    (Expr: 'PI^';      Fragment: '2'),
    (Expr: 'PCh';      Fragment: 'pchar-content'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  // The dereferenced record must carry a real address, which is exactly what
  // was missing: `$0 (TPackedRec)` was the old output.
  for var Bits in [64, 32] do begin
    var Got: string;
    if Bits = 64 then
      Got := EvalAt(Win64Exe, Win64Map, Win64Rsm, 'RecP^', Line)
    else
      Got := EvalAt(Win32Exe, Win32Map, Win32Rsm, 'RecP^', Line);
    if Got.Contains('$0 ') then
      Failures := Failures + Format('x%d RecP^ has no address -> %s; ', [Bits, Got]);
  end;

  Assert.AreEqual('', Failures,
    'dereferencing a pointer to a record must yield the record at its ' +
    'address, with fields reachable, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.InterfaceMembers_ResolveThroughTheObjectOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'COLLECTIONS_BODY';

  // `Cnt: ICounter` is a TCounter created with 55.
  //
  // Each expression runs in its OWN session, so the object is freshly
  // constructed every time and the reads are independent: Value is 55 before
  // anything touches it, and NextValue -- which increments and returns -- is 56
  // rather than a running total. That also makes NextValue proof the method
  // really ran in the debuggee, not that some number was read out of memory.
  //
  // RefCount is the interesting third case: it is a PROPERTY of TCounter, so it
  // exercises the recovered object through a different resolution path than the
  // field and the method.
  CHECKS: array[0..2] of TExprCheck = (
    (Expr: 'Cnt.Value';     Fragment: '55'),
    (Expr: 'Cnt.RefCount';  Fragment: '1'),
    (Expr: 'Cnt.NextValue'; Fragment: '56'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  // The locals view must also LABEL the interface with the class behind it, on
  // both bitnesses. This was off for a long time on x86: only the x64 adjustor
  // thunk encodings were decoded, so a 32-bit target showed a bare pointer. The
  // dcc32 encodings are now decoded too, measured rather than assumed
  // (DevTools\Win32ImtThunkProbe).
  var LabelFailures := '';
  for var Bitness in [64, 32] do begin
    var Exe := Win64Exe; var Map := Win64Map; var Rsm := Win64Rsm;
    if Bitness = 32 then begin
      Exe := Win32Exe; Map := Win32Map; Rsm := Win32Rsm;
    end;
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      var Shown := '<Cnt not in locals>';
      if Session.State = dsStopped then
        for var L in Session.GetLocals do
          if SameText(L.Name, 'Cnt') then begin
            Shown := L.Value;
            Break;
          end;
      if not Shown.Contains('TCounter') then
        LabelFailures := LabelFailures + Format('x%d Cnt -> %s; ', [Bitness, Shown]);
    finally
      Session.Free;
    end;
  end;
  Assert.AreEqual('', LabelFailures,
    'an interface local must be labelled with its concrete class on both ' +
    'bitnesses -- ' + LabelFailures);

  Assert.AreEqual('', Failures,
    'fields, properties and methods must be reachable through an interface ' +
    'reference on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.FailedBaseKeepsItsDiagnosisOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  // Dotting a base that already failed must report WHY it failed. The in-range
  // case is here so the propagation cannot be satisfied by refusing everything.
  DIAG_CHECKS: array[0..4] of TExprCheck = (
    (Expr: 'ArrRec[2].A';       Fragment: 'out of bounds'),
    (Expr: 'ArrObj[9].BaseTag'; Fragment: 'out of bounds'),
    (Expr: 'Nope.Anything';     Fragment: 'Nope'),
    // A member missing from a base that RESOLVED must name the base's type.
    // `<.Nope not found>` left the user unable to tell, in a chain like
    // `A.B.C`, whether B resolved to something unexpected or C is absent. The
    // phrasing here is only produced when the receiver's type is known, so
    // asserting it also asserts that the receiver was named.
    (Expr: 'ArrRec[0].Nope';    Fragment: 'has no member Nope'),
    (Expr: 'ArrRec[0].A';       Fragment: '11'));

  // In the handler the frame really does hold an E, and everything must
  // resolve. FinallyRan = 1 also proves the inner `finally` ran before the
  // outer `except` was entered, so this is the handler frame and not the raise.
  HANDLER_CHECKS: array[0..3] of TExprCheck = (
    (Expr: 'E';           Fragment: 'Exception'),
    (Expr: 'E.Message';   Fragment: 'flow-exc'),
    (Expr: 'E.ClassName'; Fragment: 'Exception'),
    (Expr: 'FinallyRan';  Fragment: '1'));

  function EvalAt(const Exe, Map, Rsm, SourceFile, Marker, Expr,
    TargetArgs: string): string;
  begin
    var Line := MarkerLineInFile(TargetDir + SourceFile, Marker);
    if Line <= 0 then
      Exit('<marker ' + Marker + ' not found>');
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SourceFile,
                     Line, TargetArgs);
    try
      // The exception scenario RAISES before it reaches the handler, and the
      // debugger stops on the raise -- correctly, and the user asked for that
      // behaviour explicitly. So the first stop is not necessarily the
      // breakpoint: continue until the requested line is the one we are on.
      var Attempts := 0;
      while (Session.State = dsStopped) and (Attempts < 10) do begin
        var Frames := Session.GetCallStack;
        if (Length(Frames) > 0) and (Frames[0].SourceLine = Line) then
          Break;
        Session.ContinueExecution;
        Inc(Attempts);
        var Deadline := GetTickCount64 + 30000;
        while (Session.State <> dsStopped) and (not Session.HasExited) and
              (GetTickCount64 < Deadline) do
          Session.Pump;
      end;
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

var
  Failures: string;

  procedure RunChecks(const Checks: array of TExprCheck;
    const SourceFile, Marker, TargetArgs: string);
  begin
    for var Check in Checks do begin
      var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, SourceFile, Marker,
                     Check.Expr, TargetArgs);
      if not Got64.Contains(Check.Fragment) then
        Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
      var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, SourceFile, Marker,
                     Check.Expr, TargetArgs);
      if not Got32.Contains(Check.Fragment) then
        Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  Failures := '';
  RunChecks(DIAG_CHECKS,    'TestTargetTypes.pas', 'COLLECTIONS_BODY',  '');
  RunChecks(HANDLER_CHECKS, 'TestTargetFlow.pas',  'EXC_NESTED_CATCH',
    '--run-exc-flow');

  Assert.AreEqual('', Failures,
    'a failed base must keep its diagnosis, and an exception handler must ' +
    'resolve its E, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.VariableWrites_RoundTripOnBothBitnesses;
type
  TWriteCheck = record Name, NewValue, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';

  // Written, then READ BACK through a fresh evaluation. Asserting the value the
  // debugger reports after the write is what catches a write of the right bytes
  // in the wrong shape.
  //
  // `WS1` is the reason this test exists: a WideString is an OLE BSTR, and
  // writing it as a Delphi string truncated `changed-wide` to `change` --
  // exactly half, the character count having been stored where the BYTE count
  // belongs. The negative values were rejected outright, so no signed variable
  // could be set below zero; -2147483648 is here because it is the one value
  // whose two's-complement form has nothing else that could produce it.
  CHECKS: array[0..5] of TWriteCheck = (
    (Name: 'WS1';       NewValue: 'changed-wide'; Fragment: 'changed-wide'),
    (Name: 'ZeroInt';   NewValue: '-7';           Fragment: '-7'),
    (Name: 'TrickyOne'; NewValue: '-2147483648';  Fragment: '-2147483648'),
    (Name: 'OutResult'; NewValue: '-1';           Fragment: '-1'),
    (Name: 'Col';       NewValue: 'Blue';         Fragment: 'Blue'),
    (Name: 'BB1';       NewValue: 'False';        Fragment: 'False'));

  // Returns the value the debugger reports AFTER the write, or `<error>`.
  function WriteAndReadBack(const Exe, Map, Rsm: string;
    const Check: TWriteCheck; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var NewValue, NewType: string;
      if not Session.SetLocalVariable(Check.Name, Check.NewValue, NewValue, NewType) then
        Exit('<write failed: ' + NewValue + '>');
      var R := Session.Evaluate(Check.Name);
      if not R.Success then
        Exit('<read back failed: ' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := WriteAndReadBack(Win64Exe, Win64Map, Win64Rsm, Check, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s:=%s -> %s; ',
        [Check.Name, Check.NewValue, Got64]);
    var Got32 := WriteAndReadBack(Win32Exe, Win32Map, Win32Rsm, Check, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s:=%s -> %s; ',
        [Check.Name, Check.NewValue, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a written value must read back as what was written, on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.ConditionalBreakpoints_StopAtTheRightIterationOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'BP_LOOP';

  // The loop runs I = 1..5 accumulating into Acc, so each iteration is
  // distinguishable by BOTH variables and a stop at the wrong one is visible.
  //
  // Condition `I = 4`: Acc is 1+2+3 = 6 on entry to that iteration.
  // HitCondition `>= 3`: the third hit is I = 3, where Acc is 1+2 = 3.
  // Asserting Acc as well as I means a condition that silently never
  // evaluated -- stopping on the first hit regardless -- cannot pass.

  // An integer renders as `4  (0x4)`; the hex annotation is noise here.
  function JustTheNumber(const Rendered: string): string;
  begin
    Result := Rendered;
    var Cut := Pos('  (', Result);
    if Cut > 0 then
      Result := Copy(Result, 1, Cut - 1);
    Result := Trim(Result);
  end;

  // Returns "I=<i> Acc=<acc>" at the stop, or an error marker.
  function StopStateAt(const Exe, Map, Rsm, Cond, HitCond: string;
    Line: Integer): string;
  begin
    var Session := OpenSessionWithBp(Exe, Map, Rsm, TargetDir, SOURCE, Line,
                     Cond, HitCond, '');
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var RI := Session.Evaluate('I');
      var RA := Session.Evaluate('Acc');
      if not (RI.Success and RA.Success) then
        Exit('<eval failed>');
      Result := Format('I=%s Acc=%s',
                  [JustTheNumber(RI.Value), JustTheNumber(RA.Value)]);
    finally
      Session.Free;
    end;
  end;

  function Check(const What, Cond, HitCond, Expected: string;
    Line: Integer): string;
  begin
    Result := '';
    var Got64 := StopStateAt(Win64Exe, Win64Map, Win64Rsm, Cond, HitCond, Line);
    if Got64 <> Expected then
      Result := Result + Format('x64 %s -> %s (wanted %s); ',
        [What, Got64, Expected]);
    var Got32 := StopStateAt(Win32Exe, Win32Map, Win32Rsm, Cond, HitCond, Line);
    if Got32 <> Expected then
      Result := Result + Format('x86 %s -> %s (wanted %s); ',
        [What, Got32, Expected]);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  Failures := Failures + Check('condition I=4', 'I = 4', '',  'I=4 Acc=6', Line);
  Failures := Failures + Check('hit >= 3',      '',      '>= 3', 'I=3 Acc=3', Line);
  // No condition at all: the first iteration, which is also the control that
  // the two above are not simply stopping wherever they like.
  Failures := Failures + Check('unconditional',  '',      '',    'I=1 Acc=0', Line);

  Assert.AreEqual('', Failures,
    'a conditional or hit-count breakpoint must stop at the iteration it ' +
    'names, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.ClosureCaptures_ReadAndResolveOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'CLOSURE_BODY';

  // Reports "<name>=<value>" for a captured variable as the LOCALS view shows
  // it, or an error marker. The string is the one that mattered: read eight
  // bytes wide on a 32-bit target it came back as $2A030181CC -- a ten-digit
  // address in a four-byte process -- and rendered `(string read failed)`.
  function LocalNamed(const Exe, Map, Rsm, Name: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      // Resolving the captured set needs the $ActRec class members, which come
      // from the symbol index. That index builds in the background and every
      // interactive read waits only a bounded time for it, so a cold index
      // silently yields no captures at all -- see the KNOWN_UNKNOWNS entry.
      // Reading the stack first is what a frontend does before showing
      // variables, and it gives the index the same chance here.
      Session.GetCallStack;
      for var Attempt := 1 to 5 do begin
        for var V in Session.GetLocals do
          if SameText(V.Name, Name) then
            Exit(V.Value);
        Sleep(200);
      end;
      Result := '<not listed>';
    finally
      Session.Free;
    end;
  end;

  // The same variable reached the way a WATCH reaches it. Listing a variable
  // the user then cannot type is the second half of the defect.
  function EvalNamed(const Exe, Map, Rsm, Name: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Name);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Name in ['CapStr', 'CapInt'] do begin
    var Expected: string;
    if Name = 'CapStr' then Expected := 'captured' else Expected := '42';

    var Listed64 := LocalNamed(Win64Exe, Win64Map, Win64Rsm, Name, Line);
    if not Listed64.Contains(Expected) then
      Failures := Failures + Format('x64 locals %s -> %s; ', [Name, Listed64]);
    var Listed32 := LocalNamed(Win32Exe, Win32Map, Win32Rsm, Name, Line);
    if not Listed32.Contains(Expected) then
      Failures := Failures + Format('x86 locals %s -> %s; ', [Name, Listed32]);

    var Eval64 := EvalNamed(Win64Exe, Win64Map, Win64Rsm, Name, Line);
    if not Eval64.Contains(Expected) then
      Failures := Failures + Format('x64 watch %s -> %s; ', [Name, Eval64]);
    var Eval32 := EvalNamed(Win32Exe, Win32Map, Win32Rsm, Name, Line);
    if not Eval32.Contains(Expected) then
      Failures := Failures + Format('x86 watch %s -> %s; ', [Name, Eval32]);
  end;

  Assert.AreEqual('', Failures,
    'a variable captured by an anonymous method must read correctly and be ' +
    'reachable by name, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.RecordLocals_ShowTheirTypeOnBothBitnesses;
type
  TExprCheck = record Name, Fragment: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';

  // The records must name their type. PRec is the sharp case: `packed record
  // A: Byte; B: Integer; C: Word` holding 1/2/3 was listed as 513, which is
  // $0201 -- the first two fields read as an integer, a plausible number rather
  // than an obvious error.
  //
  // The last three are controls. A set, a dynamic array and a string all
  // already rendered as their CONTENTS, and must keep doing so: the fix must
  // not turn every aggregate into an address.
  CHECKS: array[0..5] of TExprCheck = (
    (Name: 'PRec';      Fragment: 'TPackedRec'),
    (Name: 'Pt';        Fragment: 'TPoint2D'),
    (Name: 'MRec';      Fragment: 'TManagedRec'),
    (Name: 'Cols';      Fragment: '[Red, Blue]'),
    (Name: 'EmptyCols'; Fragment: '[]'),
    (Name: 'SS1';       Fragment: 'short-string-ascii'));

  function LocalNamed(const Exe, Map, Rsm, Name: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Session.GetCallStack;   // let the symbol index warm, as a frontend does
      for var V in Session.GetLocals do
        if SameText(V.Name, Name) then
          Exit(V.Value);
      Result := '<not listed>';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := LocalNamed(Win64Exe, Win64Map, Win64Rsm, Check.Name, Line);
    if not Got64.Contains(Check.Fragment) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Name, Got64]);
    var Got32 := LocalNamed(Win32Exe, Win32Map, Win32Rsm, Check.Name, Line);
    if not Got32.Contains(Check.Fragment) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Name, Got32]);
  end;

  // And specifically NOT the old misread: 513 is PRec's first two fields.
  for var Bits in [64, 32] do begin
    var Got: string;
    if Bits = 64 then
      Got := LocalNamed(Win64Exe, Win64Map, Win64Rsm, 'PRec', Line)
    else
      Got := LocalNamed(Win32Exe, Win32Map, Win32Rsm, 'PRec', Line);
    if Got.Contains('513') then
      Failures := Failures + Format('x%d PRec still a scalar -> %s; ', [Bits, Got]);
  end;

  Assert.AreEqual('', Failures,
    'a record local must be listed as its type, and other aggregates as ' +
    'their contents, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.MultiDimArrays_ReadAndBoundCheckOnBothBitnesses;
type
  TExprCheck = record Expr, Fragment: string end;
const
  // `MStatic: array[0..2, 0..2] of Integer` is filled with I*10+J, and
  // `MDyn: TArray<TArray<Integer>>` holds [1,2,3] and [4,5].
  //
  // MStatic[0,0] is the case that was broken: its value is 0 and its address is
  // also the start of the whole 36-byte array, which the Variant auto-recovery
  // treated as a Variant slot on SIZE alone and rendered `<empty>`. A zero
  // reported as "empty" is a wrong answer that reads like a considered one.
  // MStatic[0,1] = 1 is next to it and was always fine, so the pair localises
  // the defect to the first element rather than to static arrays generally.
  MDIM_CHECKS: array[0..7] of TExprCheck = (
    (Expr: 'MStatic[0,0]';  Fragment: '0'),
    (Expr: 'MStatic[0,1]';  Fragment: '1'),
    (Expr: 'MStatic[1,2]';  Fragment: '12'),
    (Expr: 'MStatic[2,2]';  Fragment: '22'),
    (Expr: 'MStatic[3,0]';  Fragment: 'out of bounds'),
    (Expr: 'MDyn[0][1]';    Fragment: '2'),
    (Expr: 'MDyn[1][1]';    Fragment: '5'),
    // NOTE: no `MDyn[0][9]` bounds assertion. The INNER index is applied to an
    // element, and an element carries no resolved type kind, so there is no
    // positive evidence that it is a dynamic array -- TD32 spells the element
    // `^Integer`, which a plain pointer also is. Bounds are applied only where
    // the array is identified, never on the strength of the memory looking
    // right. Recorded in KNOWN_UNKNOWNS.
    (Expr: 'Length(MDyn)';  Fragment: '2'));

  // The recovery this guards must still work. A Variant alias local and a byRef
  // Variant live in RunEvalTests; the zero Integer that must never read as
  // `<empty>` lives in RunTypeSampler, hence the two markers.
  VARIANT_CHECKS: array[0..1] of TExprCheck = (
    (Expr: 'NVarLocal'; Fragment: '1234'),
    (Expr: 'ByRefVar';  Fragment: '12345'));
  ZERO_CHECKS: array[0..1] of TExprCheck = (
    (Expr: 'ZeroInt';   Fragment: '0'),
    (Expr: 'TrickyOne'; Fragment: '1'));

  function EvalAt(const Exe, Map, Rsm, SourceFile, Marker, Expr: string): string;
  begin
    var Line := MarkerLineInFile(TargetDir + SourceFile, Marker);
    if Line <= 0 then
      Exit('<marker ' + Marker + ' not found>');
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SourceFile, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

var
  Failures: string;

  procedure RunChecks(const Checks: array of TExprCheck;
    const SourceFile, Marker: string);
  begin
    for var Check in Checks do begin
      var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, SourceFile, Marker, Check.Expr);
      if not Got64.Contains(Check.Fragment) then
        Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
      var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, SourceFile, Marker, Check.Expr);
      if not Got32.Contains(Check.Fragment) then
        Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  Failures := '';
  RunChecks(MDIM_CHECKS,    'TestTargetEdge2.pas', 'EDGE2_BODY');
  RunChecks(VARIANT_CHECKS, 'TestTargetCore.pas',  'EVAL_BODY');
  RunChecks(ZERO_CHECKS,    'TestTargetTypes.pas', 'TYPES_BODY');

  // `<empty>` for a real zero is the specific regression.
  for var Bits in [64, 32] do begin
    var Got: string;
    if Bits = 64 then
      Got := EvalAt(Win64Exe, Win64Map, Win64Rsm, 'TestTargetEdge2.pas', 'EDGE2_BODY', 'MStatic[0,0]')
    else
      Got := EvalAt(Win32Exe, Win32Map, Win32Rsm, 'TestTargetEdge2.pas', 'EDGE2_BODY', 'MStatic[0,0]');
    if Got.Contains('empty') then
      Failures := Failures + Format('x%d MStatic[0,0] -> %s; ', [Bits, Got]);
  end;

  Assert.AreEqual('', Failures,
    'multi-dimensional array elements must read and bound-check, without a ' +
    'zero being mistaken for an empty Variant, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.Attach_ToRunningTarget_StopsWithLocalsOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'EVAL_BODY';

  // Spawns the target paused, attaches to it, plants a breakpoint and reports
  // 'line|Caption' at the stop. Locals are part of the assertion on purpose: a
  // 64-bit adapter attaching to a WOW64 process has to get the initial break,
  // the module list and PE32 parsing right before a local can be read at all,
  // so a correct line with unreadable locals would be a half-working attach.
  function AttachAndRead(const Exe, Map, Rsm: string; Line: Integer): string;
  var
    SI: TStartupInfo;
    PI: TProcessInformation;
  begin
    SI := Default(TStartupInfo);
    SI.cb := SizeOf(SI);
    // --attach-pause makes the target sleep at startup, which is the window the
    // attach has to land in.
    var CmdLine := '"' + Exe + '" --attach-pause';
    if not CreateProcess(nil, PChar(CmdLine), nil, nil, False,
             CREATE_NEW_CONSOLE, nil, nil, SI, PI) then
      Exit('<CreateProcess failed>');
    CloseHandle(PI.hThread);

    var Session := TDebugSession.Create;
    try
      var Opts: TAttachOptions;
      Opts             := Default(TAttachOptions);
      Opts.ProgramPath := Exe;
      Opts.MapPath     := Map;
      Opts.RsmPath     := Rsm;
      Opts.SourceRoot  := TargetDir;
      Session.Attach(PI.dwProcessId, True, Opts);   // own the target

      var Spec: TBpLineSpec;
      Spec      := Default(TBpLineSpec);
      Spec.Line := Line;
      Session.SetBreakpoints(SOURCE, [Spec]);

      var Deadline := GetTickCount64 + 40000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and
            (GetTickCount64 < Deadline) do
        Session.Pump;
      if Session.State <> dsStopped then
        Exit('<did not stop>');

      var Fn, Src: string;
      var StopLine: Integer;
      Session.GetCurrentLocation(Fn, Src, StopLine);
      var R := Session.Evaluate('Caption');
      var CaptionText: string;
      if R.Success then CaptionText := R.Value else CaptionText := '<' + R.ErrorText + '>';
      Result := Format('%d|%s', [StopLine, CaptionText]);
    finally
      Session.Terminate;   // killOnDetach = True, so this ends the target
      Session.Free;
    end;
  end;

begin
  // Deliberately NOT gated on SeDebugPrivilege. That privilege is required to
  // attach to a process owned by someone else; this test spawns its own target
  // as the same user, which needs no privilege at all. Gating it made the test
  // report a pass in 0.1 s while exercising nothing -- worse than no test.
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Expected := Format('%d|''Hello''', [Line]);
  var Failures := '';
  var Got64 := AttachAndRead(Win64Exe, Win64Map, Win64Rsm, Line);
  if not Got64.StartsWith(Expected) then
    Failures := Failures + Format('x64 -> %s (wanted %s); ', [Got64, Expected]);
  var Got32 := AttachAndRead(Win32Exe, Win32Map, Win32Rsm, Line);
  if not Got32.StartsWith(Expected) then
    Failures := Failures + Format('x86 -> %s (wanted %s); ', [Got32, Expected]);

  Assert.AreEqual('', Failures,
    'attaching to a running target must stop at the breakpoint and read its ' +
    'locals, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.RttiFieldTable_ReadsRealFieldsOnBothBitnesses;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';

  // `GenList: TList<Integer>`. Its first two fields are FItems and FCount, and
  // asserting the ELEMENT TYPE is the point: dcc32 emits the generic
  // un-instantiated (one shared `%TList__1` whose FItems is typed from a
  // different instantiation), so runtime RTTI is the only source that knows
  // this list holds Integers.
  //
  // Offsets are asserted too, per bitness, because a mis-sized header shifts
  // the walk without necessarily emptying it.
  function FieldSummary(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var GenListVar: TSessionVariable;
      if not FindVar(Session.GetLocals, 'GenList', GenListVar) then
        Exit('<GenList not found>');
      var R := Session.Evaluate('GenList');
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      var Fields := Session.Rtti.ExpandClass(R.RawValue);
      if Length(Fields) = 0 then
        Exit('<no fields>');
      for var F in Fields do
        if SameText(F.Name, 'FItems') then begin
          // The backing array must also EXPAND TO ITS ELEMENTS. Asserting the
          // type name alone missed a live bug: once RTTI supplied the real name
          // `TArray<System.Integer>`, the expander -- which recognised a dynamic
          // array only by a leading `^` -- stopped seeing it as one, took the
          // class path instead and expanded the field into ITSELF, failing the
          // whole request.
          var ItemsVar: TSessionVariable;
          var Elements := '';
          if FindMemberField(Session, GenListVar, 'FItems', ItemsVar) and
             (ItemsVar.Handle <> 0) then
            for var C in Session.GetChildren(ItemsVar.Handle) do
              Elements := Elements + C.Name + '=' + Trim(C.Value) + ' ';
          Exit(Format('FItems type=%s off=%d count=%d elems=[%s]',
            [F.TypeName, F.FieldOffset, Length(Fields), Trim(Elements)]));
        end;
      Result := '<FItems not found>';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := FieldSummary(Win64Exe, Win64Map, Win64Rsm, Line);
  if not Got64.StartsWith('FItems type=TArray<System.Integer> off=8 count=8') then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  // Same fields, half the offsets: FItems sits at 4 rather than 8.
  var Got32 := FieldSummary(Win32Exe, Win32Map, Win32Rsm, Line);
  if not Got32.StartsWith('FItems type=TArray<System.Integer> off=4 count=8') then
    Failures := Failures + 'x86: ' + Got32 + '; ';
  // ...and the elements must be reachable, on both.
  for var Got in [Got64, Got32] do
    if not (Got.Contains('[0]=10') and Got.Contains('[2]=30')) then
      Failures := Failures + 'elements unreachable: ' + Got + '; ';

  Assert.AreEqual('', Failures,
    'runtime RTTI must report a generic''s real, instantiated fields on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.VarParameters_ShowTheValueOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'COMPUTE_BODY';

  // `TWidget.Compute(var AResult: Integer)` stops on `AResult := Factor + 10`
  // with Factor = 84. Stepping over that line makes the caller's variable 94,
  // so reading 94 back proves the debugger followed the pointer to the CALLER's
  // storage -- not that it printed something plausible. Printing the pointer
  // instead yields a stack address in the millions, which no assertion on a
  // small number can accept by accident.
  function ValueAfterAssignment(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Session.StepOver;
      var Deadline := GetTickCount64 + 20000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and
            (GetTickCount64 < Deadline) do
        Session.Pump;
      if Session.State <> dsStopped then
        Exit('<did not stop after step>');
      var R := Session.Evaluate('AResult');
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := ValueAfterAssignment(Win64Exe, Win64Map, Win64Rsm, Line);
  if not Got64.StartsWith('94') then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := ValueAfterAssignment(Win32Exe, Win32Map, Win32Rsm, Line);
  if not Got32.StartsWith('94') then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'a var parameter must show the caller''s VALUE, not the pointer to it, ' +
    'on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.FrameScopedEvaluation_SeesTheRightLocalsOnBothBitnesses;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'DEEP_NEST_INNER_BODY';

  // Three nested routines, each with its own local: Inner has InnerTag = 3.14,
  // Mid has MidTag = 'mid-value', Outer has OuterTag = 777. Selecting a frame
  // must show that frame's locals -- and NOT the callee's, which is the half
  // that catches an evaluation quietly staying on the top frame.
  function EvalInFrame(const Exe, Map, Rsm, Expr: string;
    FrameIndex, Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.EvaluateForFrame(Expr, FrameIndex);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  function Check(const Expr: string; FrameIndex: Integer;
    const Expected: string; Line: Integer): string;
  begin
    Result := '';
    var Got64 := EvalInFrame(Win64Exe, Win64Map, Win64Rsm, Expr, FrameIndex, Line);
    if not Got64.Contains(Expected) then
      Result := Result + Format('x64 frame%d %s -> %s; ', [FrameIndex, Expr, Got64]);
    var Got32 := EvalInFrame(Win32Exe, Win32Map, Win32Rsm, Expr, FrameIndex, Line);
    if not Got32.Contains(Expected) then
      Result := Result + Format('x86 frame%d %s -> %s; ', [FrameIndex, Expr, Got32]);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  Failures := Failures + Check('InnerTag', 0, '3.14',        Line);
  Failures := Failures + Check('MidTag',   1, 'mid-value',   Line);
  Failures := Failures + Check('OuterTag', 2, '777',         Line);
  // Scope must also EXCLUDE: the callee's local is not visible from its caller.
  Failures := Failures + Check('InnerTag', 1, 'not found',   Line);

  Assert.AreEqual('', Failures,
    'selecting a stack frame must scope evaluation to that frame, on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.SetFieldVariable_WritesAndReadsBackOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'EVAL_BODY';

  // Writes an Integer field and a STRING field of `W`, then RE-EXPANDS the
  // object through the normal read path. The re-read is the point: the value
  // the write call reports comes from its own refresh, so only reading the
  // object again proves the debuggee's memory actually changed.
  function WriteFieldsAndReRead(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var W: TSessionVariable;
      if not FindVar(Session.GetLocals, 'W', W) then
        Exit('<local W not found>');
      if W.Handle = 0 then
        Exit('<W has no expansion handle>');

      var NewValue, NewType: string;
      if not Session.SetFieldVariable(W.Handle, 'FValue', '123', NewValue, NewType) then
        Exit('<FValue write failed: ' + NewValue + '>');
      if not Session.SetFieldVariable(W.Handle, 'FName', 'renamed', NewValue, NewType) then
        Exit('<FName write failed: ' + NewValue + '>');

      var FValue, FName: TSessionVariable;
      if not FindMemberField(Session, W, 'FValue', FValue) then
        Exit('<FValue not found on re-read>');
      if not FindMemberField(Session, W, 'FName', FName) then
        Exit('<FName not found on re-read>');
      Result := Format('FValue=%s FName=%s', [Trim(FValue.Value), Trim(FName.Value)]);
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := WriteFieldsAndReRead(Win64Exe, Win64Map, Win64Rsm, Line);
  if not (Got64.Contains('123') and Got64.Contains('renamed')) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := WriteFieldsAndReRead(Win32Exe, Win32Map, Win32Rsm, Line);
  if not (Got32.Contains('123') and Got32.Contains('renamed')) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'writing an object field must change the debuggee and read back, on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.LogPoints_EmitTheirMessageWithoutStoppingOnBothBitnesses;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'BP_LOOP';

  // A logpoint on the loop body, interpolating the loop counter. Two things
  // must hold and both are asserted: the message must carry the EVALUATED
  // value (so the expression really ran in the debuggee), and the target must
  // RUN TO COMPLETION rather than stop -- a logpoint that stops is a
  // breakpoint, and asserting only the text would not notice.
  function LogOutputOf(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionWithBp(Exe, Map, Rsm, TargetDir, SOURCE, Line,
                     '', '', 'loop I={I} Acc={Acc}');
    try
      var Deadline := GetTickCount64 + 40000;
      while (not Session.HasExited) and (GetTickCount64 < Deadline) do begin
        if Session.State = dsStopped then
          Exit('<logpoint STOPPED the target>');
        Session.Pump;
      end;
      if not Session.HasExited then
        Exit('<target did not finish>');
      Result := string.Join(' | ', Session.DrainDebuggerOutput);
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // The loop runs I = 1..5. Asserting the FIRST and LAST iterations proves the
  // counter was interpolated from the debuggee and that every pass logged.
  // Matched on `loop I=n` alone: an integer renders with a hex annotation
  // (`1  (0x1)`), which is formatting this test has no business pinning.
  var Failures := '';
  var Got64 := LogOutputOf(Win64Exe, Win64Map, Win64Rsm, Line);
  if not (Got64.Contains('loop I=1') and Got64.Contains('loop I=5')) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := LogOutputOf(Win32Exe, Win32Map, Win32Rsm, Line);
  if not (Got32.Contains('loop I=1') and Got32.Contains('loop I=5')) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'a logpoint must emit its evaluated message and let the target run, on ' +
    'both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.MainBlockLocals_NeverCarryAnInventedTypeOnBothBitnesses;
const
  SOURCE = 'TestTarget.dpr';
  MARKER = 'MAIN_GCOUNTER';

  // `TheWidget` is declared in the program's begin..end block, whose locals live
  // only in the RSM main-block table. Its type id is a position in the program's
  // own list of imported types; read against any other list it names an
  // unrelated type.
  function WidgetLocal(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Session.GetCallStack;   // warm the symbol index, as a frontend does
      for var V in Session.GetLocals do
        if SameText(V.Name, 'TheWidget') then
          Exit(Format('value=%s type=%s', [Trim(V.Value), Trim(V.TypeName)]));
      Result := '<TheWidget not listed>';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Bits in [64, 32] do begin
    var Got: string;
    if Bits = 64 then
      Got := WidgetLocal(Win64Exe, Win64Map, Win64Rsm, Line)
    else
      Got := WidgetLocal(Win32Exe, Win32Map, Win32Rsm, Line);
    // The runtime class must still come through...
    if not Got.Contains('TWidget') then
      Failures := Failures + Format('x%d %s; ', [Bits, Got]);
    // ...and the two names that used to be invented must not appear.
    for var Bogus in ['EPrivilege', 'RunClosureParamSampler'] do
      if Got.Contains(Bogus) then
        Failures := Failures + Format('x%d invented type %s in %s; ',
          [Bits, Bogus, Got]);
  end;

  Assert.AreEqual('', Failures,
    'a main-block local must show its runtime class and never an invented ' +
    'declared type, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.FreeingASession_TerminatesWhatItLaunchedOnBothBitnesses;

  // Launches, stops, then frees the session WITHOUT calling Terminate, and asks
  // the OS whether the debuggee is still alive. Freeing used to drop the engine
  // reference and leave a launched process running with nothing able to control
  // it; during a suite run hundreds accumulated.
  function DebuggeeSurvivesFree(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Pid: Cardinal := 0;
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir,
                     'TestTargetCore.pas', Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Pid := Session.DebuggeeProcessId;
      if Pid = 0 then
        Exit('<no pid>');
    finally
      Session.Free;
    end;

    // A handle that opens AND reports still-running means it outlived us.
    // PROCESS_QUERY_LIMITED_INFORMATION, spelled out: Winapi.Windows in this
    // Delphi version does not export the constant.
    var H := OpenProcess($1000, False, Pid);
    if H = 0 then
      Exit('gone');
    try
      var Code: DWORD := 0;
      if GetExitCodeProcess(H, Code) and (Code = STILL_ACTIVE) then
        Exit('ALIVE')
      else
        Exit('gone');
    finally
      CloseHandle(H);
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + 'TestTargetCore.pas', 'EVAL_BODY');
  Assert.IsTrue(Line > 0, 'marker EVAL_BODY not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := DebuggeeSurvivesFree(Win64Exe, Win64Map, Win64Rsm, Line);
  if Got64 <> 'gone' then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := DebuggeeSurvivesFree(Win32Exe, Win32Map, Win32Rsm, Line);
  if Got32 <> 'gone' then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'freeing a session must terminate the debuggee it launched, on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.StackAcrossRtlCallback_KeepsTheCallerOnBothBitnesses;
const
  SOURCE = 'TestTargetEdge2.pas';
  MARKER = 'RTL_CALLBACK_BODY';

  // Stopped inside a comparer that System.Classes calls back into. Between the
  // comparer and the routine that started the sort there are RTL frames with no
  // debug info -- the same shape as breaking inside a VCL event handler, which
  // is where this was first reported.
  //
  // Frames are rendered as `Name@Line` on purpose. Naming the routine is only
  // half the job: the first working recovery produced `RunRtlCallback` pointing
  // at the `finally` block rather than at the call, because it had accepted the
  // exception record's handler address instead of the return address. That
  // frame was wrong while looking right, so the LINE is asserted too.
  function FrameSigsAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Result := '';
      for var F in Session.GetCallStack do
        if F.FunctionName <> '' then
          Result := Result + F.FunctionName + '@' + IntToStr(F.SourceLine) + ' ';
    finally
      Session.Free;
    end;
  end;

  // Line reported for the named routine, or -1 when it is absent.
  function LineOf(const Sigs, Func: string): Integer;
  begin
    var P := Pos(Func + '@', Sigs);
    if P = 0 then
      Exit(-1);
    var Rest := Copy(Sigs, P + Length(Func) + 1, MaxInt);
    var SpacePos := Pos(' ', Rest);
    if SpacePos > 0 then
      Rest := Copy(Rest, 1, SpacePos - 1);
    Result := StrToIntDef(Rest, -1);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  // Both the comparer and the routine that set the sort up must be present:
  // the comparer alone proves nothing, since it is frame 0.
  var Got64 := FrameSigsAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not (Got64.Contains('CompareNames@') and Got64.Contains('RunRtlCallback@')) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := FrameSigsAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not (Got32.Contains('CompareNames@') and Got32.Contains('RunRtlCallback@')) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  // x64 unwinds from .pdata and is the reference. The recovered x86 frame must
  // point at the same statement, not merely name the same routine.
  if Failures = '' then begin
    var Line64 := LineOf(Got64, 'RunRtlCallback');
    var Line32 := LineOf(Got32, 'RunRtlCallback');
    if (Line64 <= 0) or (Line32 <> Line64) then
      Failures := Format('caller line differs: x64=%d x86=%d (x64: %s | x86: %s); ',
        [Line64, Line32, Got64, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'the stack must reach the caller across sourceless RTL frames, at the ' +
    'right line, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.DynArrayRendering_NeedsAStatedKindOnBothBitnesses;
type
  TExprCheck = record Expr, Expect, Reject: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';
  // `MRec.Tags` is a real `TArray<Integer>` that TD32 spells `^Integer`, so it
  // is the case the gate must NOT refuse: it has to keep rendering elements.
  // `PI` is a genuine `^Integer`, and must render as a pointer.
  //
  // The sharper case -- a real pointer aimed at a LIVE array's data, where the
  // header behind it is authentic -- has no fixture on purpose. Three attempts
  // showed that adding any local to this routine shifts the RSM per-unit import
  // indices and silently re-resolves unrelated types (`Exception.FInnerException`
  // started answering `{System.Generics.Collections}TList<...>`), and reusing an
  // existing local breaks the three tests that assert `PI^ = 2`. The behaviour
  // was measured directly instead and is recorded in KNOWN_UNKNOWNS: without the
  // gate, a `^Word` over `[1000, 2000, 3000]` rendered `[1000, 0, 2000]`.
  CHECKS: array[0..1] of TExprCheck = (
    (Expr: 'MRec.Tags'; Expect: '[4, 5, 6]'; Reject: ''),
    (Expr: 'PI';        Expect: '0x';        Reject: '['));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  function Wrong(const Got: string; const C: TExprCheck): Boolean;
  begin
    Result := not Got.Contains(C.Expect);
    if (not Result) and (C.Reject <> '') then
      Result := Got.Contains(C.Reject);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if Wrong(Got64, Check) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if Wrong(Got32, Check) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a `^T` renders as an array only when the debug info SAYS it is one, on ' +
    'both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.NestedProc_SeesTheParentScopeOnBothBitnesses;
type
  TExprCheck = record Expr, Expect: string end;
const
  SOURCE = 'TestTargetCore.pas';
  MARKER = 'INNER_BODY';
  // `Inner` is nested in `ComputeNested` and declares only `S`. Everything else
  // below belongs to the enclosing routine, so each one is reachable ONLY
  // through the lexical scope. `Ext1` doubles as a decoder check: 10 bytes of
  // x87 on Win32, an alias of Double on Win64.
  CHECKS: array[0..3] of TExprCheck = (
    (Expr: 'Ext1'; Expect: '2.75'),
    (Expr: 'R48';  Expect: '3.5'),
    (Expr: 'X';    Expect: '11'),
    (Expr: 'S';    Expect: ''));   // the nested routine's OWN local still works

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  function Wrong(const Got, Expect: string): Boolean;
  begin
    if Expect = '' then
      Result := Got.StartsWith('<')   // must resolve; its value is not the point
    else
      Result := not Got.Contains(Expect);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if Wrong(Got64, Check.Expect) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if Wrong(Got32, Check.Expect) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a nested procedure must see its enclosing routine''s variables on both ' +
    'bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.EvaluateReportsDeclaredTypesOnBothBitnesses;
type
  TTypeCheck = record Expr, Declared: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';
  // One per shape the RSM typeId defect was measured to corrupt: interfaces,
  // method/anon pointers, class references, generics, typed pointers, records
  // and the RTL value types. `Declared` is the source declaration, matched as a
  // SUBSTRING so an instantiated generic name (`TList<System.Integer>`) still
  // counts.
  CHECKS: array[0..12] of TTypeCheck = (
    (Expr: 'Cnt';     Declared: 'ICounter'),
    (Expr: 'NilCnt';  Declared: 'ICounter'),
    (Expr: 'AP';      Declared: 'TAnonProc'),
    (Expr: 'ClsRef';  Declared: 'TBase'),
    (Expr: 'GenList'; Declared: 'TList'),
    (Expr: 'PI';      Declared: 'Integer'),
    (Expr: 'RecP';    Declared: 'TPackedRec'),
    (Expr: 'PCh';     Declared: 'Char'),
    (Expr: 'PRec';    Declared: 'TPackedRec'),
    (Expr: 'MRec';    Declared: 'TManagedRec'),
    (Expr: 'Pt';      Declared: 'TPoint2D'),
    (Expr: 'G1';      Declared: 'TGUID'),
    (Expr: 'SS1';     Declared: 'ShortString'));

  function TypesAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    Result := '';
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('did not stop; ');
      for var Check in CHECKS do begin
        var R := Session.Evaluate(Check.Expr);
        if not R.Success then
          Result := Result + Format('%s -> <%s>; ', [Check.Expr, R.ErrorText])
        else if not R.TypeName.Contains(Check.Declared) then
          Result := Result + Format('%s declared %s but reported "%s"; ',
            [Check.Expr, Check.Declared, R.TypeName]);
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := TypesAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if Failures <> '' then
    Failures := 'x64: ' + Failures;
  var F32 := TypesAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if F32 <> '' then
    Failures := Failures + 'x86: ' + F32;

  Assert.AreEqual('', Failures,
    'evaluate must report the declared type -- ' + Failures);
end;

procedure TWin32RunControlTests.RawStackScan_FindsTheChainAndSaysItIsRaw;

  function CheckAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('did not stop; ');
      // Every routine the exact walk names must also be found by the sweep:
      // its return address is demonstrably on the stack, so a sweep that
      // misses it is filtering something it should not.
      var Walked := Session.GetCallStack;
      var Raw    := Session.GetRawStackScan;
      if Length(Raw) = 0 then
        Exit('raw scan found nothing; ');

      Result := '';
      for var W in Walked do begin
        // Frame 0 is the LIVE program counter, not a return address: nothing
        // pushed it, so no stack word holds it and the sweep cannot see it.
        // That is correct, and it is why the raw scan complements the walk
        // instead of replacing it.
        if W.Index = 0 then
          Continue;
        if (W.FunctionName = '') or not SameText(W.ModuleName,
             ExtractFileName(Exe)) then
          Continue;   // OS frames carry no name and no line table to prove from
        var Seen := False;
        for var R in Raw do
          if R.IP = W.IP then begin
            Seen := True;
            Break;
          end;
        if not Seen then
          Result := Result + Format('walked %s ($%x) missing from raw scan; ',
            [W.FunctionName, W.IP]);
      end;

      // And every raw hit must declare itself. A raw frame that reached a
      // frontend labelled like a walked one would be the one outcome worse
      // than not having the feature.
      for var R in Raw do begin
        if not (R.Origin in [foRawProven, foRawUnproven]) then
          Result := Result + Format('raw hit $%x has origin %s; ',
            [R.IP, FrameOriginName(R.Origin)]);
        if R.FrameRBP <> 0 then
          Result := Result + Format('raw hit $%x offers a frame pointer $%x; ',
            [R.IP, R.FrameRBP]);
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // x86 is where the feature earns its keep (no unwind data at all), but the
  // sweep is architecture-neutral and must work on x64 too -- there the
  // call-site proof is unavailable, so hits come back foRawUnproven, which the
  // assertions above accept and the caller can still see.
  var Failures := CheckAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if Failures <> '' then
    Failures := 'x86: ' + Failures;
  var Failures64 := CheckAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if Failures64 <> '' then
    Failures := Failures + 'x64: ' + Failures64;

  Assert.AreEqual('', Failures, 'raw stack scan -- ' + Failures);
end;

procedure TWin32RunControlTests.EvaluateNamesTheClassTheObjectIsOnBothBitnesses;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'COLLECTIONS_BODY';
  // `ArrObj` is declared `TArray<TBase>` and holds `TDerivedA` instances, so the
  // declared type and the runtime class differ -- which is the whole point.

  function EvaluateLabelAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate('ArrObj[0]');
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // An object must be labelled with the class its VMT says it IS. Showing the
  // DECLARED type instead is not a smaller answer, it is a wrong one: it states
  // that the object is a TBase.
  var Failures := '';
  var Got64 := EvaluateLabelAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not Got64.Contains('TDerivedA') then
    Failures := Failures + Format('x64 -> %s; ', [Got64]);
  var Got32 := EvaluateLabelAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not Got32.Contains('TDerivedA') then
    Failures := Failures + Format('x86 -> %s; ', [Got32]);

  // Measured on Hydra2 before the fix: `AOwner`, declared TComponent and holding
  // the TApplication, read `(TApplication)` in the locals pane and
  // `(TComponent)` from evaluate -- the same object, two answers, and nothing on
  // screen to say which one to believe.
  Assert.AreEqual('', Failures,
    'evaluate must name the runtime class, not the declared one -- ' + Failures);
end;

procedure TWin32RunControlTests.MemberLookup_DoesNotFallBackToAGlobalOnBothBitnesses;
type
  TExprCheck = record Expr, Expect: string end;
const
  SOURCE = 'TestTargetTypes.pas';
  MARKER = 'COLLECTIONS_BODY';
  // `GCounter` and `GSink` are real unit globals of the target, asserted
  // resolvable by bare name elsewhere (UnitGlobals_ResolveOnBothBitnesses). A
  // TBase has neither as a member, so asking for them THROUGH the object must
  // fail -- and the real member must keep working, or the guard would just be a
  // blanket refusal.
  // A RECORD base leaked through the first version of the guard, which only
  // recognised class instances: `PRec.GSink` answered with the global's value
  // for a member `TPackedRec` does not have. Both base kinds are pinned.
  CHECKS: array[0..5] of TExprCheck = (
    (Expr: 'ArrObj[0].GCounter'; Expect: 'has no member'),
    (Expr: 'ArrObj[0].GSink';    Expect: 'has no member'),
    (Expr: 'ArrObj[0].BaseTag';  Expect: ''),    // '' = must SUCCEED
    (Expr: 'ArrRec[0].GSink';    Expect: 'has no member'),
    (Expr: 'ArrRec[0].GCounter'; Expect: 'has no member'),
    (Expr: 'ArrRec[0].A';        Expect: '11'));

  function EvalAt(const Exe, Map, Rsm, Expr: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  function Wrong(const Got, Expect: string): Boolean;
  begin
    if Expect = '' then
      Result := Got.StartsWith('<')            // expected a value, got an error
    else
      Result := not Got.Contains(Expect);
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  for var Check in CHECKS do begin
    var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Check.Expr, Line);
    if Wrong(Got64, Check.Expect) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Check.Expr, Line);
    if Wrong(Got32, Check.Expect) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a member lookup must stay scoped to its receiver on both bitnesses -- ' +
    Failures);
end;

procedure TWin32RunControlTests.ProcedureName_ReportsItsAddressNotItsCodeOnBothBitnesses;
const
  SOURCE = 'TestTargetEdge2.pas';
  MARKER = 'TLS_BODY';
  // A free procedure of the target, resolvable by bare name and with no data
  // symbol of the same name to compete with it.
  CALLABLE = 'RunOpenArray';

  function EvalAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(CALLABLE);
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  // An address renders as `0x...`. The defect rendered the CODE at that address
  // as a decimal integer, so the two are easy to tell apart -- and the failure
  // message carries the value either way.
  function LooksLikeAnAddress(const S: string): Boolean;
  begin
    Result := S.TrimLeft.StartsWith('0x', True) or S.TrimLeft.StartsWith('$');
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not LooksLikeAnAddress(Got64) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not LooksLikeAnAddress(Got32) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'a routine name must report its ADDRESS, never the machine code stored ' +
    'there, on both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.TypelessGlobals_ReadTheirOwnBytesOnBothBitnesses;
type
  TExprCheck = record Expr, Expected: string end;
const
  SOURCE = 'MapOnlyGlobals.dpr';
  MARKER = 'MAPONLY_BODY';
  // The fixture packs these at +0, +1, +2 and +4, so an over-wide read produces
  // an unmistakable number rather than a nearly-right one: GSmallA came back as
  // -1091589627 ($BEEFAA05) before the read was bounded.
  CHECKS: array[0..2] of TExprCheck = (
    (Expr: 'GSmallA'; Expected: 'the 1 byte(s) up to the next symbol hold $05>'),
    (Expr: 'GSmallB'; Expected: 'the 1 byte(s) up to the next symbol hold $AA>'),
    (Expr: 'GWordC';  Expected: 'the 2 byte(s) up to the next symbol hold $BEEF>'));

  function EvalAt(const Exe, Map, Expr: string; Line: Integer): string;
  begin
    // No .rsm and no TD32 in the exe: the MAP is the only debug info, which is
    // the whole point of the fixture.
    var Session := OpenSessionAtMarker(Exe, Map, '', TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate(Expr);
      if R.Success then
        Exit('a value: ' + R.Value);
      Result := R.ErrorText;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  var Exe64 := TargetDir + 'Win64\Debug\MapOnlyGlobals.exe';
  var Map64 := TargetDir + 'Win64\Debug\MapOnlyGlobals.map';
  var Exe32 := TargetDir + 'Win32\Debug\MapOnlyGlobals.exe';
  var Map32 := TargetDir + 'Win32\Debug\MapOnlyGlobals.map';
  Assert.IsTrue(FileExists(Exe64) and FileExists(Map64),
    'MAP-only 64-bit fixture missing -- run build_target.bat');
  Assert.IsTrue(FileExists(Exe32) and FileExists(Map32),
    'MAP-only 32-bit fixture missing -- run build_target.bat');

  var Failures := '';
  for var Check in CHECKS do begin
    // No type, so no value: the answer says so, with the bytes that are the
    // variable's own.
    var Got64 := EvalAt(Exe64, Map64, Check.Expr, Line);
    if not (Got64.Contains('its type is not in the loaded debug information') and Got64.Contains(Check.Expected)) then
      Failures := Failures + Format('x64 %s -> %s; ', [Check.Expr, Got64]);
    var Got32 := EvalAt(Exe32, Map32, Check.Expr, Line);
    if not (Got32.Contains('its type is not in the loaded debug information') and Got32.Contains(Check.Expected)) then
      Failures := Failures + Format('x86 %s -> %s; ', [Check.Expr, Got32]);
  end;

  Assert.AreEqual('', Failures,
    'a global with no type is refused, and only its OWN bytes are shown, on both ' +
    'bitnesses -- ' + Failures);
end;

{ MapOnlyBigText scenarios }

const
  MAPBIG_PROGRAM     = 'MapOnlyBigText.dpr';
  MAPBIG_TARGET_UNIT = 'MapOnlyBigTextTarget.pas';
  MAPBIG_STOP_TIMEOUT_MS = 60000;
  // StopLocationProblem: any line of the file will do.
  ANY_LINE = 0;

type
  // The fixture's marker lines, read once per test.
  TMapBigLines = record
    Main, Call, Call2, Entry, Target: Integer;
    function Found: Boolean;
  end;

function TMapBigLines.Found: Boolean;
begin
  for var Line in [Main, Call, Call2, Entry, Target] do
    if Line <= 0 then
      Exit(False);
  Result := True;
end;

// True when every one of Lines binds in Source (replacing that file's set).
function LineBreakpointsVerified(Session: TDebugSession; const Source: string;
  const Lines: array of Integer): Boolean;
begin
  var Specs: TArray<TBpLineSpec>;
  SetLength(Specs, Length(Lines));
  for var Index := 0 to High(Lines) do begin
    Specs[Index] := Default(TBpLineSpec);
    Specs[Index].Line := Lines[Index];
  end;
  var Bound := Session.SetBreakpoints(Source, Specs);
  if Length(Bound) <> Length(Lines) then
    Exit(False);
  for var Breakpoint in Bound do
    if not Breakpoint.Verified then
      Exit(False);
  Result := True;
end;

function SessionFrameText(const Frame: TSessionFrame): string;
begin
  Result := Format('%s:%d', [ExtractFileName(Frame.SourceFile), Frame.SourceLine]);
end;

// '' when the session next stops at Source:Line (any line of Source for
// ANY_LINE), otherwise what it did instead.
function StopLocationProblem(Session: TDebugSession; const Source: string; Line: Integer): string;
begin
  PumpUntilStop(Session, MAPBIG_STOP_TIMEOUT_MS);
  var Expected := Format('%s:%d', [Source, Line]);
  if Session.State <> dsStopped then
    Exit('never stopped at ' + Expected);
  var Frames := Session.GetCallStack;
  if Length(Frames) = 0 then
    Exit('stopped for ' + Expected + ' with no call stack');
  if not SameText(ExtractFileName(Frames[0].SourceFile), Source) then
    Exit(Format('stopped at %s instead of %s', [SessionFrameText(Frames[0]), Expected]));
  if (Line <> ANY_LINE) and (Frames[0].SourceLine <> Line) then
    Exit(Format('stopped at %s instead of %s', [SessionFrameText(Frames[0]), Expected]));
  Result := '';
end;

type
  // A walk through one launched session; '' when every stop lands where it should.
  TMapBigWalk = reference to function(Session: TDebugSession): string;

// Runs Walk against the Win32 and the Win64 build of MapOnlyBigText -- the MAP
// is their only debug info -- and returns every problem, prefixed with the
// platform.
function WalkMapOnlyBigText(const TargetDir: string; const Walk: TMapBigWalk): string;
begin
  Result := '';
  for var PlatformDir in ['Win32', 'Win64'] do begin
    var Exe := TargetDir + PlatformDir + '\Debug\MapOnlyBigText.exe';
    var Map := TargetDir + PlatformDir + '\Debug\MapOnlyBigText.map';
    Assert.IsTrue(FileExists(Exe) and FileExists(Map),
      PlatformDir + ' MapOnlyBigText fixture missing -- run build_target.bat');
    var Session := TDebugSession.Create;
    try
      var Opts := Default(TLaunchOptions);
      Opts.ExePath    := Exe;
      Opts.MapPath    := Map;
      Opts.SourceRoot := TargetDir;
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
      var Problem := Walk(Session);
      if Problem <> '' then
        Result := Result + PlatformDir + ': ' + Problem + '; ';
    finally
      if Session.State = dsStopped then
        Session.Terminate;
      Session.Free;
    end;
  end;
end;

function ReadMapBigLines(const TargetDir: string): TMapBigLines;
begin
  Result.Main   := MarkerLineIn(TargetDir + MAPBIG_PROGRAM, 'MAPBIG_MAIN');
  Result.Call   := MarkerLineIn(TargetDir + MAPBIG_PROGRAM, 'MAPBIG_CALL');
  Result.Call2  := MarkerLineIn(TargetDir + MAPBIG_PROGRAM, 'MAPBIG_CALL2');
  Result.Entry  := MarkerLineIn(TargetDir + MAPBIG_TARGET_UNIT, 'MAPBIG_ENTRY');
  Result.Target := MarkerLineIn(TargetDir + MAPBIG_TARGET_UNIT, 'MAPBIG_TARGET');
end;

// '' when the caller of the top frame is Source:Line.
function CallerFrameProblem(Session: TDebugSession; const Source: string; Line: Integer): string;
begin
  var Frames := Session.GetCallStack;
  var Expected := Format('%s:%d', [Source, Line]);
  if Length(Frames) < 2 then
    Exit('no caller frame, expected ' + Expected);
  if SameText(SessionFrameText(Frames[1]), Expected) then
    Exit('');
  Result := Format('caller frame is %s, expected %s', [SessionFrameText(Frames[1]), Expected]);
end;

procedure TWin32RunControlTests.MapOnlyBigText_BreakpointsAreHitWithTheirSource;
begin
  var Lines := ReadMapBigLines(TargetDir);
  Assert.IsTrue(Lines.Found, 'MAPBIG markers not found');
  var Failures := WalkMapOnlyBigText(TargetDir,
    function(Session: TDebugSession): string
    begin
      if not LineBreakpointsVerified(Session, MAPBIG_PROGRAM, [Lines.Main]) then
        Exit('main-block breakpoint not verified');
      if not LineBreakpointsVerified(Session, MAPBIG_TARGET_UNIT, [Lines.Target]) then
        Exit('target-unit breakpoint not verified');
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Main);
      if Result <> '' then
        Exit;
      Session.StepOver;
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Call);
      if Result <> '' then
        Exit('step over: ' + Result);
      // On Win32 the filler's `end.` record lies 4 bytes inside RunTarget; the
      // step used to stop there and show the filler.
      Session.StepInto;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, ANY_LINE);
      if Result <> '' then
        Exit('step into RunTarget: ' + Result);
      Session.ContinueExecution;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Target);
      if Result <> '' then
        Exit;
      Result := CallerFrameProblem(Session, MAPBIG_PROGRAM, Lines.Call);
    end);

  Assert.AreEqual('', Failures,
    'on a MAP-only target with more than 4 MB of .text, breakpoints must be hit ' +
    'at their own file and line -- ' + Failures);
end;

procedure TWin32RunControlTests.ContinueFromAStepThatLandedOnABreakpoint_RunsOn;
begin
  var Lines := ReadMapBigLines(TargetDir);
  Assert.IsTrue(Lines.Found, 'MAPBIG markers not found');

  // A: a step OVER lands on the next line, which carries a breakpoint.
  var Failures := WalkMapOnlyBigText(TargetDir,
    function(Session: TDebugSession): string
    begin
      if not LineBreakpointsVerified(Session, MAPBIG_PROGRAM, [Lines.Main, Lines.Call]) then
        Exit('program breakpoints not verified');
      if not LineBreakpointsVerified(Session, MAPBIG_TARGET_UNIT, [Lines.Target]) then
        Exit('target-unit breakpoint not verified');
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Main);
      if Result <> '' then
        Exit;
      Session.StepOver;
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Call);
      if Result <> '' then
        Exit('step over: ' + Result);
      Session.ContinueExecution;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Target);
      if Result <> '' then
        Exit('continue after a step over onto a breakpoint: ' + Result);
    end);

  // B: a step INTO lands on the callee's first line, which carries a breakpoint.
  Failures := Failures + WalkMapOnlyBigText(TargetDir,
    function(Session: TDebugSession): string
    begin
      if not LineBreakpointsVerified(Session, MAPBIG_PROGRAM, [Lines.Main]) then
        Exit('main-block breakpoint not verified');
      if not LineBreakpointsVerified(Session, MAPBIG_TARGET_UNIT, [Lines.Entry, Lines.Target]) then
        Exit('target-unit breakpoints not verified');
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Main);
      if Result <> '' then
        Exit;
      Session.StepOver;
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Call);
      if Result <> '' then
        Exit('step over: ' + Result);
      Session.StepInto;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Entry);
      if Result <> '' then
        Exit('step into: ' + Result);
      Session.ContinueExecution;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Target);
      if Result <> '' then
        Exit('continue after a step into onto a breakpoint: ' + Result);
    end);

  // C: as B, but the breakpoints are reposted while stopped there -- which is
  // what publishing background-loaded symbols does at a stop. Continue must
  // reach the same breakpoint in the SECOND call, not re-trap in the first.
  Failures := Failures + WalkMapOnlyBigText(TargetDir,
    function(Session: TDebugSession): string
    begin
      if not LineBreakpointsVerified(Session, MAPBIG_PROGRAM, [Lines.Main]) then
        Exit('main-block breakpoint not verified');
      if not LineBreakpointsVerified(Session, MAPBIG_TARGET_UNIT, [Lines.Entry]) then
        Exit('target-unit breakpoint not verified');
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Main);
      if Result <> '' then
        Exit;
      Session.StepOver;
      Result := StopLocationProblem(Session, MAPBIG_PROGRAM, Lines.Call);
      if Result <> '' then
        Exit('step over: ' + Result);
      Session.StepInto;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Entry);
      if Result <> '' then
        Exit('step into: ' + Result);
      Session.RepostBreakpoints;
      Session.ContinueExecution;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Entry);
      if Result <> '' then
        Exit('continue after a repost: ' + Result);
      Result := CallerFrameProblem(Session, MAPBIG_PROGRAM, Lines.Call2);
      if Result <> '' then
        Exit('continue after a repost, second call: ' + Result);
    end);

  Assert.AreEqual('', Failures,
    'continuing from a step that landed on a breakpoint must run on to the next ' +
    'breakpoint, not stop on the same one again -- ' + Failures);
end;

procedure TWin32RunControlTests.CallStack_SameRoutineFromTwoCallSites_ShowsEachCaller;
begin
  var Lines := ReadMapBigLines(TargetDir);
  Assert.IsTrue(Lines.Found, 'MAPBIG markers not found');
  var Failures := WalkMapOnlyBigText(TargetDir,
    function(Session: TDebugSession): string
    begin
      if not LineBreakpointsVerified(Session, MAPBIG_TARGET_UNIT, [Lines.Entry]) then
        Exit('target-unit breakpoint not verified');
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Entry);
      if Result <> '' then
        Exit('first call: ' + Result);
      Result := CallerFrameProblem(Session, MAPBIG_PROGRAM, Lines.Call);
      if Result <> '' then
        Exit('first call: ' + Result);
      // Same thread, same RIP, same RSP as the first stop -- only the return
      // address above the frame differs.
      Session.ContinueExecution;
      Result := StopLocationProblem(Session, MAPBIG_TARGET_UNIT, Lines.Entry);
      if Result <> '' then
        Exit('second call: ' + Result);
      Result := CallerFrameProblem(Session, MAPBIG_PROGRAM, Lines.Call2);
      if Result <> '' then
        Exit('second call: ' + Result);
    end);
  Assert.AreEqual('', Failures,
    'each stop must show its own caller, also when two stops share thread, RIP and RSP -- ' + Failures);
end;

// A copy of a fixture's files in a fresh folder, so that an exclusive open
// cannot collide with another worker debugging the shared build. Returns the
// copied .exe.
function CopyFixtureToTempFolder(const SourceDir, BaseName: string): string;
begin
  var Folder := TPath.Combine(TPath.GetTempPath, 'SessionEnd-' + TGUID.NewGuid.ToString);
  TDirectory.CreateDirectory(Folder);
  for var Ext in ['.exe', '.map', '.rsm'] do
    if TFile.Exists(SourceDir + BaseName + Ext) then
      TFile.Copy(SourceDir + BaseName + Ext, TPath.Combine(Folder, BaseName + Ext));
  Result := TPath.Combine(Folder, BaseName + '.exe');
end;

procedure DeleteFolderIfPossible(const Folder: string);
begin
  try
    TDirectory.Delete(Folder, True);
  except
    // A folder whose files are still locked is what the caller reports.
  end;
end;

// True unless Path opens for exclusive writing within a grace period. The
// kernel releases an exited process's image section a moment AFTER its last
// debug event, so a lock seen at that instant is not yet a holder in this
// process (measured with DevTools\SessionEndLockProbe: free well within a
// second). A real holder keeps it locked for the session's whole life.
function StaysLocked(const Path: string): Boolean;
const
  GRACE_MS = 5000;
begin
  var Deadline := GetTickCount64 + GRACE_MS;
  repeat
    var Handle := CreateFile(PChar(Path), GENERIC_WRITE, 0, nil, OPEN_EXISTING, 0, 0);
    if Handle <> INVALID_HANDLE_VALUE then begin
      CloseHandle(Handle);
      Exit(False);
    end;
    Sleep(20);
  until GetTickCount64 > Deadline;
  Result := True;
end;

// The debuggee's files a rebuild would have to overwrite and cannot: '' when
// every one of them opens for exclusive writing.
function LockedDebuggeeFiles(const ExePath: string): string;
begin
  Result := '';
  for var Ext in ['.exe', '.map', '.rsm'] do begin
    var Path := ChangeFileExt(ExePath, Ext);
    if TFile.Exists(Path) and StaysLocked(Path) then
      Result := Result + ExtractFileName(Path) + ' ';
  end;
end;

procedure TWin32RunControlTests.SessionEnd_ReleasesTheDebuggeeFiles;
type
  TSessionEnding = (seRanToEnd, seTerminated);
const
  ENDING_NAMES: array[TSessionEnding] of string = ('ran to its end', 'terminated');
  FIXTURES: array[0..1] of string = ('MapOnlyGlobals', 'NestedEnumSample');

  function EndSession(Session: TDebugSession; Ending: TSessionEnding): string;
  begin
    if Ending = seTerminated then begin
      PumpUntilStop(Session, 30000);
      if Session.State <> dsStopped then
        Exit('never stopped at entry');
      Session.Terminate;
      Exit('');
    end;
    PumpUntilStoppedOrExited(Session, 30000);
    if not Session.HasExited then
      Exit('did not run to its end');
    Result := '';
  end;

  function RunScenario(const ExePath: string; Ending: TSessionEnding): string;
  begin
    var Session := TDebugSession.Create;
    try
      var Opts := Default(TLaunchOptions);
      Opts.ExePath     := ExePath;
      Opts.MapPath     := ChangeFileExt(ExePath, '.map');
      if TFile.Exists(ChangeFileExt(ExePath, '.rsm')) then
        Opts.RsmPath   := ChangeFileExt(ExePath, '.rsm');
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := Ending = seTerminated;
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');
      Result := EndSession(Session, Ending);
      if Result <> '' then
        Exit;
      // The session object is still alive, exactly as the MCP server keeps it.
      var Locked := LockedDebuggeeFiles(ExePath);
      if Locked <> '' then
        Result := 'still locked: ' + Locked.Trim;
    finally
      Session.Free;
    end;
  end;

  // Every ending, each on its own fresh copy of the fixture.
  function CheckFixture(const SourceDir, Fixture, Caption: string): string;
  begin
    Result := '';
    for var Ending := Low(TSessionEnding) to High(TSessionEnding) do begin
      var ExePath := CopyFixtureToTempFolder(SourceDir, Fixture);
      var Problem := RunScenario(ExePath, Ending);
      if Problem <> '' then
        Result := Result + Format('%s, %s: %s; ', [Caption, ENDING_NAMES[Ending], Problem]);
      DeleteFolderIfPossible(ExtractFileDir(ExePath));
    end;
  end;

begin
  var Failures := '';
  for var PlatformDir in ['Win32', 'Win64'] do
    for var Fixture in FIXTURES do begin
      var SourceDir := TargetDir + PlatformDir + '\Debug\';
      Assert.IsTrue(FileExists(SourceDir + Fixture + '.exe'),
        PlatformDir + ' ' + Fixture + ' fixture missing -- run build_target.bat');
      Failures := Failures + CheckFixture(SourceDir, Fixture, PlatformDir + ' ' + Fixture);
    end;
  Assert.AreEqual('', Failures,
    'once the debuggee is gone, the session must release its files -- ' + Failures);
end;

procedure TWin32RunControlTests.ThreadVar_IsNeverSilentlyWrongOnBothBitnesses;
const
  SOURCE   = 'TestTargetEdge2.pas';
  MARKER   = 'TLS_BODY';
  // $5A5A5A5A. Distinctive on purpose: a value read from the wrong place cannot
  // coincide with it, so "right" and "wrong" are never ambiguous.
  EXPECTED = '1515870810';

  function EvalAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      var R := Session.Evaluate('GTlsMarker');
      if not R.Success then
        Exit('<' + R.ErrorText + '>');
      Result := R.Value;
    finally
      Session.Free;
    end;
  end;

  // An answer is acceptable if it is the real value, or an honest refusal.
  // Anything else is a number the user would believe.
  function IsAcceptable(const Got: string): Boolean;
  begin
    if Got.Contains(EXPECTED) then
      Exit(True);
    Result := Got.StartsWith('<');
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  var Got64 := EvalAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not IsAcceptable(Got64) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := EvalAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not IsAcceptable(Got32) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'a threadvar must read correctly or be reported as unavailable -- never a ' +
    'wrong number -- on both bitnesses. Got ' + Failures);
end;

procedure TWin32RunControlTests.StoppedInCtorPreamble_StackStillReachesTheCallerOnBothBitnesses;
const
  SOURCE = 'TestTargetEdge.pas';
  MARKER = 'CTOR_FIRST_LINE';

  function FrameNamesAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      Result := '';
      for var F in Session.GetCallStack do
        if F.FunctionName <> '' then
          Result := Result + F.FunctionName + ' ';
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SOURCE, MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + MARKER + ' not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  var Failures := '';
  // The constructor alone proves nothing -- it is frame 0. The caller is what
  // the chain walk cannot produce unaided on x86.
  var Got64 := FrameNamesAt(Win64Exe, Win64Map, Win64Rsm, Line);
  if not (Got64.Contains('TCtorProbe.Create') and Got64.Contains('RunCtorProbe')) then
    Failures := Failures + 'x64: ' + Got64 + '; ';
  var Got32 := FrameNamesAt(Win32Exe, Win32Map, Win32Rsm, Line);
  if not (Got32.Contains('TCtorProbe.Create') and Got32.Contains('RunCtorProbe')) then
    Failures := Failures + 'x86: ' + Got32 + '; ';

  Assert.AreEqual('', Failures,
    'a stack taken in a constructor preamble must still name the caller, on ' +
    'both bitnesses -- ' + Failures);
end;

procedure TWin32RunControlTests.BreakpointOnBeginLine_ReportsPassedParameters;
const
  STEP_SOURCE = 'TestTargetCore.pas';

  // Returns 'AInt=<value>' for the named marker, or a diagnostic string.
  function AIntAt(const Exe, Map, Rsm: string; Line: Integer): string;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, STEP_SOURCE, Line);
    try
      if Session.State <> dsStopped then
        Exit('<did not stop>');
      for var L in Session.GetLocals do
        if SameText(L.Name, 'AInt') then
          // The display carries a hex echo ("1234  (0x4D2)"); compare the
          // decimal head only, which is the part the assertion is about.
          Exit(L.Value.Split([' '])[0]);
      Result := '<AInt not listed>';
    finally
      Session.Free;
    end;
  end;

begin
  var BeginLine := MarkerLineInFile(TargetDir + STEP_SOURCE, 'STEPIN_PROBE_BEGIN');
  Assert.IsTrue(BeginLine > 0, 'marker STEPIN_PROBE_BEGIN not found');
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');

  // The caller passes 1234. Before the fix the breakpoint bound to the routine's
  // entry and this read whatever the CALLER's frame happened to hold at that
  // slot -- a plausible number, never flagged.
  // Collected rather than asserted per case: both executables are named
  // TestTarget.exe, so a message built from the file name cannot say WHICH
  // bitness failed, and stopping at the first failure hides the other.
  var Failures := '';
  var Got64 := AIntAt(Win64Exe, Win64Map, Win64Rsm, BeginLine);
  if Got64 <> '1234' then
    Failures := Failures + 'x64 AInt=' + Got64 + '; ';
  var Got32 := AIntAt(Win32Exe, Win32Map, Win32Rsm, BeginLine);
  if Got32 <> '1234' then
    Failures := Failures + 'x86 AInt=' + Got32 + '; ';
  Assert.AreEqual('', Failures,
    'a breakpoint on `begin` must report the parameter the caller passed -- ' + Failures);
end;

procedure TWin32RunControlTests.Win32_CallStack_FramesAreCodeAndFramePointersAscend;
begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Frames := Session.GetCallStack;
    Assert.IsTrue(Length(Frames) >= 5,
      Format('expected the recursion to unwind, got %d frame(s)', [Length(Frames)]));

    // The stack region, taken from the frame pointers themselves. A PC that
    // lands inside it is the walker having read a stack slot and called it a
    // return address -- exactly the field failure, where a caller came back as
    // 0x14FF318 while the frame pointers around it were 0x14FF3xx.
    var LoFp := High(UInt64);
    var HiFp: UInt64 := 0;
    for var F in Frames do
      if F.FrameRBP <> 0 then begin
        if F.FrameRBP < LoFp then LoFp := F.FrameRBP;
        if F.FrameRBP > HiFp then HiFp := F.FrameRBP;
      end;
    Assert.IsTrue(HiFp > 0, 'no frame reported a frame pointer');

    for var I := 0 to High(Frames) do
      Assert.IsFalse((Frames[I].IP >= LoFp) and (Frames[I].IP <= HiFp),
        Format('frame %d PC $%x lies inside the stack region [$%x..$%x] -- ' +
               'the walker took a stack slot for a return address',
               [I, Frames[I].IP, LoFp, HiFp]));

    // The stack grows DOWN, so each caller's frame pointer must be strictly
    // above its callee's. Frames with no frame pointer (frameless system code)
    // are skipped rather than treated as a violation.
    var Prev: UInt64 := 0;
    for var I := 0 to High(Frames) do begin
      if Frames[I].FrameRBP = 0 then
        Continue;
      if Prev <> 0 then
        Assert.IsTrue(Frames[I].FrameRBP > Prev,
          Format('frame %d frame pointer $%x is not above its callee''s $%x',
                 [I, Frames[I].FrameRBP, Prev]));
      Prev := Frames[I].FrameRBP;
    end;
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_CallStack_ReachesTheOsFramesAndEndsThere;
begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Frames := Session.GetCallStack;
    var TargetModule := LowerCase(ExtractFileName(Win32Exe));

    // Half one: the walk must cross into the OS. The main block is reached from
    // the CRT/OS startup, so a stack that stops before it is truncated.
    var FirstOsFrame := -1;
    for var I := 0 to High(Frames) do
      if (Frames[I].ModuleName <> '') and
         not SameText(Frames[I].ModuleName, TargetModule) then begin
        FirstOsFrame := I;
        Break;
      end;
    Assert.IsTrue(FirstOsFrame >= 0,
      Format('the stack never left %s -- %d frame(s), so the OS tail was ' +
             'refused rather than walked', [TargetModule, Length(Frames)]));

    // Half two: and it must not come BACK. Nothing in the target can be the
    // caller of the operating system's thread starter.
    for var I := FirstOsFrame + 1 to High(Frames) do
      Assert.IsFalse(SameText(Frames[I].ModuleName, TargetModule),
        Format('frame %d is back inside %s ($%x, %s) below the OS frame at ' +
               'frame %d -- the tail was fabricated',
               [I, TargetModule, Frames[I].IP, Frames[I].FunctionName,
                FirstOsFrame]));
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.ExportNames_OfDelphiPackages_AreShownAsWritten;
begin
  var Cases: TArray<TArray<string>> := [
    ['@Vcl@Controls@TControl@Click$qqrv', 'Vcl.Controls.TControl.Click'],
    ['@System@Classes@TDataModule@WriteHeight$qqrp22System@Classes@TWriter',
      'System.Classes.TDataModule.WriteHeight'],
    ['_ZN3Vcl8Controls8TControl5ClickEv', 'Vcl.Controls.TControl.Click'],
    ['_ZN3Vcl8Controls8TControlC3EPN6System7Classes10TComponentE', 'Vcl.Controls.TControl.Create'],
    ['CreateFileW', 'CreateFileW'],
    ['@@Broken$qqrv', '@@Broken$qqrv'],
    ['_ZN3Vcl99Short', '_ZN3Vcl99Short']];
  for var C in Cases do
    Assert.AreEqual(C[1], DelphiExportDisplayName(C[0]), 'the display name of ' + C[0]);
end;

procedure TWin32RunControlTests.CallStack_OsTailFrames_AreNamedFromExports;

  function OsFrameNames(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := [];
      var TargetModule := LowerCase(ExtractFileName(Exe));
      for var F in Session.GetCallStack do
        if (F.ModuleName <> '') and not SameText(F.ModuleName, TargetModule) then
          Result := Result + [F.FunctionName];
    finally
      Session.Free;
    end;
  end;

  procedure AssertNamed(const Which: string; const Names: TArray<string>;
    ExpectThreadStarterByName: Boolean);
  begin
    Assert.IsTrue(Length(Names) > 0,
      Which + ': the stack never reached a module outside the target');
    // The outermost frame is the thread starter -- the frame the report was
    // about. Anonymous here means the fallback did not run at all.
    Assert.IsTrue(Names[High(Names)] <> '',
      Which + ': the outermost OS frame is still unnamed');
    // And it must be named from the EXPORT table, not by something upstream
    // that happens to fill the field in: the marker is the `module!name` form,
    // and the routine a thread bottoms out in is the OS thread starter.
    Assert.IsTrue(Names[High(Names)].Contains('!'),
      Which + ': outermost frame "' + Names[High(Names)] +
      '" was not named from a module export table');
    // 64-bit ntdll EXPORTS RtlUserThreadStart, so the outermost frame resolves
    // to it exactly. The 32-bit ntdll of a WOW64 process does not export its
    // thread starter at all, so the nearest preceding export is a different
    // routine and the frame reads `ntdll.dll!SomethingElse+$230`. That is the
    // honest limit of naming code from an export table: it says where the
    // nearest EXPORTED routine starts, not which routine the address is in.
    // The `+$offset` is what stops it from being a false claim, and it is why
    // this half asserts the form rather than the name.
    if ExpectThreadStarterByName then
      Assert.IsTrue(Names[High(Names)].ToLower.Contains('threadstart'),
        Which + ': outermost frame is "' + Names[High(Names)] +
        '", expected the OS thread starter');
    // Field test, Vega (docs/TEST_CATALOG.md, "AY"): a name from the nearest
    // export was read as certain. x64 knows the export's extent from .pdata,
    // and the thread starter is inside it: no marker. x86 cannot know: the
    // frame says the name is the nearest export.
    if ExpectThreadStarterByName then
      Assert.IsFalse(Names[High(Names)].Contains('(nearest export)') or Names[High(Names)].Contains('not exported'),
        Which + ': outermost frame "' + Names[High(Names)] + '" is marked although .pdata places it in the export')
    else
      Assert.IsTrue(Names[High(Names)].EndsWith(' (nearest export)'),
        Which + ': outermost frame "' + Names[High(Names)] + '" does not say it is named after the nearest export');
    var Anonymous := 0;
    for var Name in Names do
      if Name = '' then
        Inc(Anonymous);
    Assert.AreEqual<Integer>(0, Anonymous,
      Format('%s: %d of %d OS frames unnamed', [Which, Anonymous, Length(Names)]));
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  AssertNamed('win64', OsFrameNames(Win64Exe, Win64Map, Win64Rsm, Line), True);
  AssertNamed('win32', OsFrameNames(Win32Exe, Win32Map, Win32Rsm, Line), False);
end;

procedure TWin32RunControlTests.CallStack_Frames_CarryTheirArgumentValues;

  procedure CheckOneBitness(const Which, Exe, Map, Rsm: string);
  begin
    var Line := MarkerLine(W32_SOURCE, W32_MARKER);
    Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State), Which + ': did not stop');
      var Frames := Session.GetCallStack;

      // EdgeFactorial recurses down to N = 1, so the stack holds one frame per
      // depth and each must report ITS OWN argument. Collect them in order.
      var Args: TArray<string> := [];
      for var F in Frames do
        if F.FunctionName.ToLower.Contains('edgefactorial') then
          Args := Args + [F.Arguments];
      Assert.IsTrue(Length(Args) >= 3,
        Format('%s: expected several EdgeFactorial frames, got %d', [Which, Length(Args)]));

      // The innermost frame is the base case.
      Assert.AreEqual('N: 1', Args[0],
        Which + ': the base-case frame does not carry its argument');

      // And each caller holds the next value up. This is the assertion that
      // would catch every frame being handed the TOP frame's locals, which is
      // what a missing frame switch looks like and reads as plausible.
      for var I := 1 to High(Args) do
        Assert.AreEqual(Format('N: %d', [I + 1]), Args[I],
          Format('%s: frame %d of the recursion reports "%s"', [Which, I, Args[I]]));
    finally
      Session.Terminate;
      Session.Free;
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');
  CheckOneBitness('win64', Win64Exe, Win64Map, Win64Rsm);
  CheckOneBitness('win32', Win32Exe, Win32Map, Win32Rsm);
end;

procedure TWin32RunControlTests.LastError_MatchesWhatTheTargetItselfSaw;
const
  LASTERROR_SOURCE = 'TestTargetCore.pas';
  LASTERROR_MARKER = 'LASTERROR_BODY';

  procedure CheckOneBitness(const Which, Exe, Map, Rsm: string);
  begin
    var Line := MarkerLine(LASTERROR_SOURCE, LASTERROR_MARKER);
    Assert.IsTrue(Line > 0, 'marker not found: ' + LASTERROR_MARKER);
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir,
      LASTERROR_SOURCE, Line, '--run-lasterror');
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State), Which + ': did not stop');

      var Seen := Session.Evaluate('GLastErrorSeen');
      Assert.IsTrue(Seen.Success, Which + ': cannot read the fixture''s own capture: ' +
        Seen.ErrorText);
      Assert.IsTrue(Seen.RawValue <> 0,
        Which + ': the fixture recorded no error, so the API it calls stopped failing');

      var Err := Session.Evaluate('$lasterror');
      Assert.IsTrue(Err.Success, Which + ': $lasterror failed: ' + Err.ErrorText);
      Assert.AreEqual<UInt64>(Seen.RawValue, Err.RawValue,
        Which + ': the TEB read disagrees with what the target itself saw, so the ' +
        'wrong TEB was read (fixture ' + Seen.Value + ', debugger ' + Err.Value + ')');

      // The status is the half with no in-process API to check it against, so
      // this asserts only what is structurally true of a failure NTSTATUS: the
      // severity bits are set. A zero here would mean the offset is wrong.
      var Status := Session.Evaluate('$laststatus');
      Assert.IsTrue(Status.Success, Which + ': $laststatus failed: ' + Status.ErrorText);
      Assert.IsTrue(Status.RawValue >= $C0000000,
        Which + ': $laststatus is ' + Status.Value + ', which is not a failure NTSTATUS');
    finally
      Session.Terminate;
      Session.Free;
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');
  CheckOneBitness('win64', Win64Exe, Win64Map, Win64Rsm);
  CheckOneBitness('win32', Win32Exe, Win32Map, Win32Rsm);
end;

procedure TWin32RunControlTests.Modules_Win32Session_ExcludesTheWow64Layer;

  function ModulesAt(const Exe, Map, Rsm: string; Line: Integer): TArray<TSessionModule>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := Session.GetModules;
    finally
      Session.Free;
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);

  var Modules32 := ModulesAt(Win32Exe, Win32Map, Win32Rsm, Line);
  Assert.IsTrue(Length(Modules32) > 1, 'the 32-bit session reported no DLLs at all');
  var NtdllCount := 0;
  for var M in Modules32 do begin
    Assert.IsTrue(M.Base <= $FFFFFFFF,
      Format('a 32-bit session lists %s at $%x, above 4 GB, so it is the 64-bit ' +
             'WOW64 layer', [M.Name, M.Base]));
    if SameText(M.Name, 'ntdll.dll') then begin
      Inc(NtdllCount);
      // The one that survives must be the one the target executes: two modules
      // with the same file name in one registry is the defect, and keeping the
      // WRONG one would pass a count check while breaking every lookup.
      Assert.IsTrue(M.Path.ToLower.Contains('syswow64'),
        'the ntdll kept for a 32-bit session is ' + M.Path);
    end;
  end;
  Assert.AreEqual<Integer>(1, NtdllCount,
    'exactly one ntdll.dll belongs to a 32-bit session');

  // The control. Discarding by "base below 4 GB" would be wrong in a 64-bit
  // session, so the rule is one-directional -- and a 64-bit session must still
  // see the modules that live above 4 GB, which is where they normally are.
  var Modules64 := ModulesAt(Win64Exe, Win64Map, Win64Rsm, Line);
  var HighBased := 0;
  for var M in Modules64 do
    if M.Base > $FFFFFFFF then
      Inc(HighBased);
  Assert.IsTrue(HighBased > 0,
    'the 64-bit control lost every module above 4 GB -- the filter is firing ' +
    'in the wrong session');
end;

procedure TWin32RunControlTests.Win32_StackFrameNames_MatchWin64;

  function NamesAt(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := [];
      for var F in Session.GetCallStack do
        // Compare only the frames that belong to the target: the OS frames
        // below differ legitimately between a native and a WOW64 process.
        if SameText(ExtractFileExt(F.SourceFile), '.pas') or
           SameText(ExtractFileExt(F.SourceFile), '.dpr') then
          Result := Result + [F.FunctionName];
    finally
      Session.Free;
    end;
  end;

begin
  Assert.IsTrue(FileExists(Win64Exe), '64-bit control target missing');
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);

  var Names64 := NamesAt(Win64Exe, Win64Map, Win64Rsm, Line);
  var Names32 := NamesAt(Win32Exe, Win32Map, Win32Rsm, Line);

  Assert.IsTrue(Length(Names64) > 0, 'the 64-bit control produced no named frames');
  Assert.AreEqual(Length(Names64), Length(Names32),
    Format('frame counts differ: x64 %d vs x86 %d', [Length(Names64), Length(Names32)]));
  for var I := 0 to High(Names64) do
    Assert.AreEqual(Names64[I], Names32[I],
      Format('frame %d name differs between bitnesses', [I]));
end;

procedure TWin32RunControlTests.Win32_Locals_MatchWin64;

  function LocalsAt(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := [];
      for var L in Session.GetLocals do
        Result := Result + [L.Name + '=' + L.Value + ' [' + L.TypeName + ']'];
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);

  var Locals64 := LocalsAt(Win64Exe, Win64Map, Win64Rsm, Line);
  var Locals32 := LocalsAt(Win32Exe, Win32Map, Win32Rsm, Line);

  Assert.IsTrue(Length(Locals64) > 0, 'the 64-bit control reported no locals');
  Assert.AreEqual(Length(Locals64), Length(Locals32),
    Format('local counts differ: x64 %d vs x86 %d',
      [Length(Locals64), Length(Locals32)]));
  for var I := 0 to High(Locals64) do
    Assert.AreEqual(Locals64[I], Locals32[I],
      Format('local %d differs between bitnesses', [I]));
end;

// Addresses legitimately differ between two processes, so blank any hex run
// before comparing. What must match is the SHAPE of the value.
function WithoutAddresses(const S: string): string;
begin
  Result := '';
  var I := 1;
  while I <= Length(S) do begin
    var IsHexIntro := ((S[I] = '$') and (I < Length(S))) or
                      ((S[I] = '0') and (I < Length(S)) and (S[I + 1] = 'x'));
    if not IsHexIntro then begin
      Result := Result + S[I];
      Inc(I);
      Continue;
    end;
    Result := Result + '<addr>';
    if S[I] = '0' then Inc(I, 2) else Inc(I);
    while (I <= Length(S)) and CharInSet(S[I], ['0'..'9', 'A'..'F', 'a'..'f']) do
      Inc(I);
  end;
end;

procedure TWin32RunControlTests.Win32_ObjectFields_MatchWin64;
const
  OBJ_SOURCE = 'TestTargetCore.pas';
  OBJ_MARKER = 'COMPUTE_BODY';
  // Columns of DIVERGENT below.
  PREFIX     = 0;
  TYPE_ON_64 = 1;
  TYPE_ON_32 = 2;
  // Properties of TWidget that CANNOT report the same type on both
  // architectures -- reporting one type on both would itself be the bug:
  //
  //   AsPtr: NativeUInt -- a different concrete type per bitness.
  //   AsExt: Extended   -- a TRUE ALIAS of Double on Win64 (same TypeInfo, so
  //                        the name reported really is 'Double'), but a distinct
  //                        10-byte x87 type on Win32.
  //
  // Each is asserted explicitly and excluded from the blanket comparison; the
  // guard at the end fails if either stops appearing, so a rename in TWidget
  // cannot silently retire the check.
  // TWidget exposes the Extended twice -- as the field FArgE and as the
  // field-backed property ArgE -- and the expansion lists both.
  DIVERGENT: array[0..3, PREFIX..TYPE_ON_32] of string =
    (('AsPtr=', '[UInt64]', '[Cardinal]'),
     ('AsExt=', '[Double]', '[Extended]'),
     ('ArgE=',  '[Double]', '[Extended]'),
     ('FArgE=', '[Double]', '[Extended]'));

  function FieldsAt(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, OBJ_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := [];
      for var L in Session.GetLocals do begin
        if not (L.Expandable and (L.Handle <> 0)) then Continue;
        // The members are grouped, so the field rows are one level below.
        for var G in Session.GetChildren(L.Handle) do
          if G.Expandable and (G.Handle <> 0) then
            for var F in Session.GetChildren(G.Handle) do
              Result := Result + [F.Name + '=' + WithoutAddresses(F.Value) +
                                  ' [' + F.TypeName + ']'];
        Break;
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + OBJ_SOURCE, OBJ_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + OBJ_MARKER);

  var Fields64 := FieldsAt(Win64Exe, Win64Map, Win64Rsm, Line);
  var Fields32 := FieldsAt(Win32Exe, Win32Map, Win32Rsm, Line);

  Assert.IsTrue(Length(Fields64) > 0, 'the 64-bit control expanded no fields');
  Assert.AreEqual(Length(Fields64), Length(Fields32),
    Format('field counts differ: x64 %d vs x86 %d',
      [Length(Fields64), Length(Fields32)]));

  var Seen: array[Low(DIVERGENT)..High(DIVERGENT)] of Boolean;
  for var D := Low(DIVERGENT) to High(DIVERGENT) do
    Seen[D] := False;

  for var I := 0 to High(Fields64) do begin
    var Matched := False;
    for var D := Low(DIVERGENT) to High(DIVERGENT) do
      if Fields64[I].StartsWith(DIVERGENT[D, PREFIX]) then begin
        Seen[D] := True;
        Matched := True;
        Assert.IsTrue(Fields64[I].EndsWith(DIVERGENT[D, TYPE_ON_64]),
          Format('x64 should report %s as %s, got %s',
            [DIVERGENT[D, PREFIX], DIVERGENT[D, TYPE_ON_64], Fields64[I]]));
        Assert.IsTrue(Fields32[I].EndsWith(DIVERGENT[D, TYPE_ON_32]),
          Format('x86 should report %s as %s, got %s',
            [DIVERGENT[D, PREFIX], DIVERGENT[D, TYPE_ON_32], Fields32[I]]));
      end;
    if Matched then
      Continue;
    Assert.AreEqual(Fields64[I], Fields32[I],
      Format('object field %d differs between bitnesses', [I]));
  end;

  for var D := Low(DIVERGENT) to High(DIVERGENT) do
    Assert.IsTrue(Seen[D],
      Format('expected a %s member in the expansion -- if TWidget changed, the ' +
             'bitness-dependent-type check above is no longer being exercised',
             [DIVERGENT[D, PREFIX]]));
end;

procedure TWin32RunControlTests.Win32_Evaluate_MatchesWin64;
const
  OBJ_SOURCE = 'TestTargetCore.pas';
  OBJ_MARKER = 'COMPUTE_BODY';
  EXPRS: array[0..3] of string =
    ('Self.Value',      // plain field
     'Self.Name',       // string handle: a pointer-width read
     'Self.Active',     // narrow ordinal
     'Self.Score');     // getter-backed: runs a synthetic call in the debuggee

  function EvalAll(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, OBJ_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      Result := [];
      for var E in EXPRS do begin
        var R := Session.Evaluate(E);
        Result := Result + [E + ' => ' + WithoutAddresses(R.Value) +
                            ' [' + R.TypeName + ']'];
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + OBJ_SOURCE, OBJ_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + OBJ_MARKER);

  var Eval64 := EvalAll(Win64Exe, Win64Map, Win64Rsm, Line);
  var Eval32 := EvalAll(Win32Exe, Win32Map, Win32Rsm, Line);

  for var I := 0 to High(Eval64) do
    Assert.AreEqual(Eval64[I], Eval32[I],
      'expression result differs between bitnesses');
  // Guard against the whole comparison passing because BOTH sides failed the
  // same way: the getter must actually have produced a number.
  Assert.IsTrue(Eval64[High(Eval64)].Contains('84'),
    'the getter-backed property should evaluate to 84, got ' + Eval64[High(Eval64)]);
end;

procedure TWin32RunControlTests.Win32_FloatFamilyReturns_MatchTheDeclaredValues;
const
  OBJ_SOURCE = 'TestTargetCore.pas';
  OBJ_MARKER = 'COMPUTE_BODY';
  // Expression, and the literal its getter in TestTargetCore returns. Int64 is
  // in the list because it shares the x86 return path's other half: EDX:EAX.
  EXPRS: array[0..6] of string =
    ('Self.AsSingle', 'Self.AsDouble', 'Self.AsReal',  'Self.AsExt',
     'Self.AsDate',   'Self.AsCurr',   'Self.AsInt64');
  EXPECTED: array[0..6] of string =
    ('1.5',           '3.25',          '6.75',         '2.5',
     '45000.5',       '19.95',         '1234605616436508552');

  // A formatted value either IS the number or leads with it, except that a
  // recognised TDateTime is rendered as a date with the raw number in trailing
  // parentheses. Accepting both shapes keeps the assertion strict without
  // making it depend on whether the alias name survived the debug info.
  function ReportsValue(const Formatted, Expected: string): Boolean;
  begin
    Result := Formatted.StartsWith(Expected) or
              Formatted.Contains('(' + Expected + ')');
  end;

  procedure CheckAll(const Exe, Map, Rsm: string; Line: Integer);
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, OBJ_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      for var I := Low(EXPRS) to High(EXPRS) do begin
        var R := Session.Evaluate(EXPRS[I]);
        Assert.IsTrue(ReportsValue(R.Value, EXPECTED[I]),
          Format('%s in %s: expected %s, got "%s" [%s]',
            [EXPRS[I], ExtractFileName(Exe), EXPECTED[I], R.Value, R.TypeName]));
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + OBJ_SOURCE, OBJ_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + OBJ_MARKER);
  CheckAll(Win64Exe, Win64Map, Win64Rsm, Line);
  CheckAll(Win32Exe, Win32Map, Win32Rsm, Line);
end;

procedure TWin32RunControlTests.Win32_RepeatedFloatEvaluations_DoNotExhaustTheX87Stack;
const
  OBJ_SOURCE = 'TestTargetCore.pas';
  OBJ_MARKER = 'COMPUTE_BODY';
  // Eight x87 registers, so ten calls is comfortably past a wrap.
  EVALUATIONS = 10;
begin
  var Line := MarkerLineInFile(TargetDir + OBJ_SOURCE, OBJ_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + OBJ_MARKER);

  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    OBJ_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    for var I := 1 to EVALUATIONS do begin
      var R := Session.Evaluate('Self.AsDouble');
      Assert.IsTrue(R.Value.StartsWith('3.25'),
        Format('float evaluation %d of %d returned "%s" -- an x87 stack that ' +
               'is not being unwound between synthetic calls shows up here first',
               [I, EVALUATIONS, R.Value]));
    end;
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_WideFloatLocals_ReadTheirFullWidth;
const
  SRC    = 'TestTargetCore.pas';
  MARKER = 'NESTED_INC';
  NAMES:    array[0..1] of string = ('Ext1',  'R48');
  EXPECTED: array[0..1] of string = ('2.75',  '3.5');

  procedure CheckAll(const Exe, Map, Rsm: string; Line: Integer);
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SRC, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      for var I := Low(NAMES) to High(NAMES) do begin
        var Found := False;
        for var L in Session.GetLocals do
          if SameText(L.Name, NAMES[I]) then begin
            Found := True;
            Assert.IsTrue(L.Value.StartsWith(EXPECTED[I]),
              Format('%s in %s: expected %s, got "%s" [%s]',
                [NAMES[I], ExtractFileName(Exe), EXPECTED[I], L.Value, L.TypeName]));
          end;
        Assert.IsTrue(Found,
          Format('%s missing from the locals of ComputeNested in %s',
            [NAMES[I], ExtractFileName(Exe)]));
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SRC, MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + MARKER);
  CheckAll(Win64Exe, Win64Map, Win64Rsm, Line);
  CheckAll(Win32Exe, Win32Map, Win32Rsm, Line);
end;

procedure TWin32RunControlTests.Win32_RecordAndDynArrayExpansion_MatchWin64;
const
  SRC    = 'TestTargetTypes.pas';
  MARKER = 'TYPES_BODY';
  // MRec is a managed record (a string plus a dynamic array of Integer), so one
  // expansion covers the record field table AND, one level down, the dyn-array
  // header and element stride.
  SUBJECT = 'MRec';

  function ChildrenOf(const Exe, Map, Rsm: string; Line: Integer): TArray<string>;
  begin
    Result := [];
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SRC, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'did not stop in ' + ExtractFileName(Exe));
      for var L in Session.GetLocals do begin
        if not SameText(L.Name, SUBJECT) then Continue;
        Assert.IsTrue(L.Expandable and (L.Handle <> 0),
          SUBJECT + ' should be expandable in ' + ExtractFileName(Exe));
        for var F in Session.GetChildren(L.Handle) do begin
          Result := Result + [F.Name + '=' + WithoutAddresses(F.Value) +
                              ' [' + F.TypeName + ']'];
          // One level deeper, which is where the dynamic array lives.
          if F.Expandable and (F.Handle <> 0) then
            for var G in Session.GetChildren(F.Handle) do
              Result := Result + ['  ' + G.Name + '=' + WithoutAddresses(G.Value) +
                                  ' [' + G.TypeName + ']'];
        end;
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SRC, MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + MARKER);

  var Rows64 := ChildrenOf(Win64Exe, Win64Map, Win64Rsm, Line);
  var Rows32 := ChildrenOf(Win32Exe, Win32Map, Win32Rsm, Line);

  Assert.IsTrue(Length(Rows64) > 0, 'the 64-bit control expanded nothing');
  Assert.AreEqual(Length(Rows64), Length(Rows32),
    Format('child counts differ: x64 %d vs x86 %d', [Length(Rows64), Length(Rows32)]));
  for var I := 0 to High(Rows64) do
    Assert.AreEqual(Rows64[I], Rows32[I],
      Format('%s child %d differs between bitnesses', [SUBJECT, I]));
  // Guard against both sides agreeing on an empty-looking expansion: the record
  // really does hold 'managed' and a three-element array.
  var Joined := string.Join('|', Rows64);
  Assert.IsTrue(Joined.Contains('managed'),
    'expected the record''s string field to read "managed", got: ' + Joined);
end;

procedure TWin32RunControlTests.Win32_SetWideFloatLocals_RoundTrip;
const
  SRC    = 'TestTargetCore.pas';
  MARKER = 'NESTED_INC';
  NAMES:     array[0..1] of string = ('Ext1', 'R48');
  NEW_VALUE: array[0..1] of string = ('9.5',  '6.25');

  // Failures are COLLECTED, not asserted per case. Both architectures and both
  // types have to be reported: stopping at the first one hides whether the
  // other three also broke, and the two executables share a file name so a
  // message built from it cannot say which bitness failed.
  procedure CollectFailures(const Bitness, Exe, Map, Rsm: string; Line: Integer;
    var Failures: TArray<string>);
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SRC, Line);
    try
      if Ord(Session.State) <> Ord(dsStopped) then begin
        Failures := Failures + [Bitness + ': did not stop'];
        Exit;
      end;
      for var I := Low(NAMES) to High(NAMES) do begin
        var NewValue, NewType: string;
        if not Session.SetLocalVariable(NAMES[I], NEW_VALUE[I], NewValue, NewType) then
          Failures := Failures + [Format('%s %s: set rejected (%s)',
            [Bitness, NAMES[I], NewValue])]
        else if not NewValue.StartsWith(NEW_VALUE[I]) then
          Failures := Failures + [Format('%s %s: wrote %s, read back "%s"',
            [Bitness, NAMES[I], NEW_VALUE[I], NewValue])];
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SRC, MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + MARKER);

  var Failures: TArray<string> := [];
  CollectFailures('x64', Win64Exe, Win64Map, Win64Rsm, Line, Failures);
  CollectFailures('x86', Win32Exe, Win32Map, Win32Rsm, Line, Failures);
  Assert.IsTrue(Length(Failures) = 0, string.Join(' | ', Failures));
end;

procedure TWin32RunControlTests.Win32_SyntheticCallArguments_MatchWin64;
const
  SRC    = 'TestTargetCore.pas';
  MARKER = 'COMPUTE_BODY';
  // Ordinals in registers, ordinals overflowing to the stack, a plain Double,
  // and finally one argument of every class at once.
  EXPRS: array[0..3] of string =
    ('Self.Mult(3, 4)',
     'Self.Sum5(1, 2, 3, 4, 5)',
     'Self.Scale(2.5)',
     'Self.SumArgs(1, Self.ArgD, 2, Self.ArgS, Self.ArgE, Self.ArgI64, Self.ArgCur)');
  EXPECTED: array[0..3] of string = ('54', '12345', '5.5', '127');

  procedure CollectFailures(const Bitness, Exe, Map, Rsm: string; Line: Integer;
    var Failures: TArray<string>);
  begin
    var Session := OpenSessionAtMarker(Exe, Map, Rsm, TargetDir, SRC, Line);
    try
      if Ord(Session.State) <> Ord(dsStopped) then begin
        Failures := Failures + [Bitness + ': did not stop'];
        Exit;
      end;
      for var I := Low(EXPRS) to High(EXPRS) do begin
        var R := Session.Evaluate(EXPRS[I]);
        if not R.Value.StartsWith(EXPECTED[I]) then
          Failures := Failures + [Format('%s %s: expected %s, got "%s"',
            [Bitness, EXPRS[I], EXPECTED[I], R.Value])];
      end;
    finally
      Session.Free;
    end;
  end;

begin
  var Line := MarkerLineInFile(TargetDir + SRC, MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + MARKER);

  var Failures: TArray<string> := [];
  CollectFailures('x64', Win64Exe, Win64Map, Win64Rsm, Line, Failures);
  CollectFailures('x86', Win32Exe, Win32Map, Win32Rsm, Line, Failures);
  Assert.IsTrue(Length(Failures) = 0, string.Join(' | ', Failures));
end;

procedure TWin32RunControlTests.Win32_ExceptionStop_NamesClassAndMessage;

  // Launches with NO breakpoint and lets the first-chance Delphi filter stop the
  // target at whatever it raises first, which is what a real session does.
  function FirstExceptionStop(const Exe, Map, Rsm: string): TSessionExceptionInfo;
  begin
    Result := Default(TSessionExceptionInfo);
    var Session := TDebugSession.Create;
    try
      var Opts: TLaunchOptions;
      Opts             := Default(TLaunchOptions);
      Opts.ExePath     := Exe;
      Opts.MapPath     := Map;
      Opts.RsmPath     := Rsm;
      Opts.SourceRoot  := TargetDir;
      Opts.StopAtEntry := False;
      // RunExceptionTest is switch-gated, so the default run raises nothing and
      // the target would simply exit.
      Opts.Args        := '-run-exception-test';
      Assert.IsTrue(Session.Launch(Opts), 'Launch returned False');

      var Deadline := GetTickCount64 + 60000;
      while (Session.State <> dsStopped) and (not Session.HasExited) and
            (GetTickCount64 < Deadline) do
        Session.Pump;
      if Session.State = dsStopped then
        Result := Session.GetExceptionDetails;
    finally
      Session.Free;
    end;
  end;

begin
  var Exc64 := FirstExceptionStop(Win64Exe, Win64Map, Win64Rsm);
  var Exc32 := FirstExceptionStop(Win32Exe, Win32Map, Win32Rsm);

  // The 64-bit control first: if it stops naming nothing, the target changed and
  // the comparison below would pass by agreeing on emptiness.
  Assert.AreEqual('Exception', Exc64.ExceptionClass,
    'x64 control did not name the raised class');
  Assert.IsTrue(Exc64.Message <> '', 'x64 control carried no message');
  Assert.IsTrue(Exc64.ObjectVA <> 0, 'x64 control published no $exception object');

  Assert.AreEqual(Exc64.ExceptionClass, Exc32.ExceptionClass,
    Format('exception class differs: x64 "%s" vs x86 "%s"',
      [Exc64.ExceptionClass, Exc32.ExceptionClass]));
  Assert.AreEqual(Exc64.Message, Exc32.Message,
    Format('exception message differs: x64 "%s" vs x86 "%s"',
      [Exc64.Message, Exc32.Message]));
  Assert.IsTrue(Exc32.ObjectVA <> 0,
    'x86 published no $exception object -- the class read must have failed');
end;

procedure TWin32RunControlTests.Win32_StepInto_LandsInTheCallee;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallSite := MarkerLineInFile(TargetDir + STEP_SOURCE, 'STEPIN_CALLSITE');
  Assert.IsTrue(CallSite > 0, 'marker STEPIN_CALLSITE not found');

  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    STEP_SOURCE, CallSite);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at the call site');
    Session.StepInto;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'step-into produced no stop on a 32-bit target');

    var FnName, SrcFile: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnName, SrcFile, StopLine),
      'no location after step-into');
    Assert.IsTrue(FnName.Contains('StepIntoProbe'),
      'step-into did not land in the callee, got: ' + FnName);
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_StepOver_CallWaitingOnAnotherThread_Completes;
begin
  RunStepOverCrossThreadWaitScenario(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_StepOver_AdvancesWithinTheSameFrame;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallSite := MarkerLineInFile(TargetDir + STEP_SOURCE, 'STEPIN_CALLSITE');
  Assert.IsTrue(CallSite > 0, 'marker STEPIN_CALLSITE not found');

  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    STEP_SOURCE, CallSite);
  try
    var FnBefore, SrcBefore: string;
    var LineBefore: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnBefore, SrcBefore, LineBefore),
      'no location before the step');

    Session.StepOver;
    PumpUntilStop(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'step-over produced no stop on a 32-bit target');

    var FnAfter, SrcAfter: string;
    var LineAfter: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnAfter, SrcAfter, LineAfter),
      'no location after the step');
    // Stepping OVER a call must stay in the caller and move on.
    Assert.AreEqual(FnBefore, FnAfter,
      'step-over left the frame it started in');
    Assert.IsTrue(LineAfter <> LineBefore,
      Format('step-over did not advance: still on line %d', [LineAfter]));
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_StepOverCallWithStackArgument_LandsOnTheNextLine;
const
  STEP_SOURCE = 'TestTargetCore.pas';
begin
  var CallSite := MarkerLineInFile(TargetDir + STEP_SOURCE, 'STEPOVER_STACKARG');
  var NextLine := MarkerLineInFile(TargetDir + STEP_SOURCE, 'STEPOVER_STACKARG_NEXT');
  Assert.IsTrue(CallSite > 0, 'marker STEPOVER_STACKARG not found');
  Assert.IsTrue(NextLine > 0, 'marker STEPOVER_STACKARG_NEXT not found');

  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    STEP_SOURCE, CallSite);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop at the call site');
    Session.StepOver;
    PumpUntilStop(Session, 30000);
    // The failure mode is a RUNAWAY, not a wrong line: the run-to-return
    // breakpoint is planted at a spliced 64-bit address, fails to plant, and
    // nothing stops the target again -- so this assertion is the real one.
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'step-over over a call with a stack argument never stopped again');

    var FnAfter, SrcAfter: string;
    var LineAfter: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(FnAfter, SrcAfter, LineAfter),
      'no location after the step');
    Assert.AreEqual(NextLine, LineAfter,
      Format('step-over landed on line %d, expected %d', [LineAfter, NextLine]));
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_DataBp_StepCompletesWithWatchpointArmed;
begin
  RunStepCompletesWithWatchpointArmed(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_HitDuringStep_IsNotReportedAsStepCompletion;
begin
  RunWatchpointHitDuringStepIsNotAStepCompletion(Win32Exe, Win32Map, Win32Rsm,
    TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_HitOnTheSteppedInstruction_StillCompletesTheStep;
begin
  RunWatchpointHitOnTheSteppedInstructionStillCompletesTheStep(Win32Exe,
    Win32Map, Win32Rsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_WorkerThreadWrite_NamesTheWorkerThread;
begin
  RunWorkerThreadWriteNamesTheWorkerThread(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_DataBp_ThreadCreatedAfterArm_StillTrips;
begin
  RunThreadCreatedAfterArmStillTrips(Win32Exe, Win32Map, Win32Rsm, TargetDir);
end;

procedure TWin32RunControlTests.Win32_Bpl_BreakpointInPackage_FiresWithLocals;

  function HostDir(const Bitness: string): string;
  begin
    Result := RepoRoot + 'DebuggerTests\TestHost\' + Bitness + '\Debug\';
  end;

  // Returns 'module|function|line|locals' so one comparison covers module
  // attribution, symbol resolution and the frame read together.
  function StopShape(const Bitness: string; Line: Integer): string;
  begin
    var Dir := HostDir(Bitness);
    var Session := OpenSessionAtMarker(Dir + 'TestHost.exe', Dir + 'TestHost.map',
      Dir + 'TestHost.rsm', TargetDir, W32_SOURCE, Line);
    try
      Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
        'the ' + Bitness + ' BPL host did not stop');
      var Frames := Session.GetCallStack;
      Assert.IsTrue(Length(Frames) > 0, 'no frames');
      var FnName, SrcFile: string;
      var StopLine: Integer;
      Session.GetCurrentLocation(FnName, SrcFile, StopLine);
      Result := LowerCase(Frames[0].ModuleName) + '|' + FnName + '|' +
                IntToStr(StopLine);
      for var L in Session.GetLocals do
        Result := Result + '|' + L.Name + '=' + L.Value;
    finally
      Session.Free;
    end;
  end;

begin
  Assert.IsTrue(FileExists(HostDir('Win32') + 'TestHost.exe'),
    '32-bit BPL host missing -- build_host.bat should have produced it');
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);

  var Shape64 := StopShape('Win64', Line);
  var Shape32 := StopShape('Win32', Line);

  // The frame must belong to the PACKAGE, not the host -- otherwise the test
  // would pass on a debugger that never resolved the module at all.
  Assert.IsTrue(Shape64.StartsWith('testsubject.bpl|'),
    'the x64 control did not stop inside the package: ' + Shape64);
  Assert.AreEqual(Shape64, Shape32,
    'the 32-bit BPL stop differs from the 64-bit one');
end;

function FindRegister(const Regs: TArray<TRegisterValue>; const Name: string;
  out Value: UInt64): Boolean;
begin
  for var R in Regs do
    if SameText(R.Name, Name) then begin
      Value := R.Value;
      Exit(True);
    end;
  Value := 0;
  Result := False;
end;

// The WOW64-width sentinel matters: the real register is 32 bits wide on this
// target, so a 64-bit sentinel would only prove the low half round-trips.
// Re-reads via a FRESH GetRegisters call (not the write's own return value)
// so the round trip is proven through the engine, exactly the shape
// SetRegister_WritesAndReadsBack already proves on x64 in McpE2ETests.pas.
procedure TWin32RunControlTests.Win32_SetRegister_WritesAndReadsBack;
const
  SENTINEL = UInt64($11223344);
begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    // Written by its 64-bit spelling on purpose: both spellings must reach the
    // same register. Read back by the name the target actually owns -- a 32-bit
    // session reports EAX, not RAX.
    Assert.IsTrue(Session.SetRegister('RAX', SENTINEL), 'SetRegister(RAX) refused');

    var Value: UInt64;
    Assert.IsTrue(FindRegister(Session.GetRegisters, 'EAX', Value), 'no EAX in GetRegisters');
    Assert.AreEqual(SENTINEL, Value,
      Format('a later, independent GetRegisters call does not see the write -- ' +
             'got $%x, expected $%x', [Value, SENTINEL]));
  finally
    Session.Free;
  end;
end;

procedure TWin32RunControlTests.Win32_SetRegister_ExtendedRegister_Refused;
begin
  var Line := MarkerLine(W32_SOURCE, W32_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found: ' + W32_MARKER);
  var Session := OpenSessionAtMarker(Win32Exe, Win32Map, Win32Rsm, TargetDir,
    W32_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    Assert.IsFalse(Session.SetRegister('R8', 1),
      'writing R8 (no such x86 register) must be refused, not silently accepted');
  finally
    Session.Free;
  end;
end;

{ --------------------------------------- expression-evaluator semantics ---- }

const
  EXPR_SEM_MARKER = 'EXPR_SEMANTICS';

type
  // Fragment is matched against the rendered value; when MustFail is set it is
  // matched against the error text instead. Asserting the error TEXT matters as
  // much as asserting a value: a refusal that does not say why is the defect
  // these tests exist for.
  TExprSemCheck = record
    Expr:     string;
    Fragment: string;
    MustFail: Boolean;
  end;

function EvalCheck(const Expr, Fragment: string;
  MustFail: Boolean = False): TExprSemCheck;
begin
  Result.Expr     := Expr;
  Result.Fragment := Fragment;
  Result.MustFail := MustFail;
end;

// Runs every check against ONE stopped session -- these are language questions,
// not run-control ones, and a process launch per expression would cost minutes.
function RunExprSemChecks(Session: TDebugSession;
  const Checks: TArray<TExprSemCheck>): string;
begin
  Result := '';
  for var Check in Checks do begin
    var R := Session.Evaluate(Check.Expr);
    var Got: string;
    if R.Success then
      Got := R.Value
    else
      Got := R.ErrorText;
    if R.Success = Check.MustFail then begin
      var Wanted := 'a value';
      if Check.MustFail then
        Wanted := 'a refusal';
      Result := Result + Format('%s: expected %s, got "%s"; ',
        [Check.Expr, Wanted, Got]);
    end
    // An empty Fragment means the outcome alone is the assertion: for a
    // refusal whose wording is the parser's business, not this test's.
    else if (Check.Fragment <> '') and not Got.Contains(Check.Fragment) then
      Result := Result + Format('%s -> "%s" (expected to contain "%s"); ',
        [Check.Expr, Got, Check.Fragment]);
  end;
end;

procedure TDebugSessionTests.ExprSemantics_StringComparison_ComparesCharacters;
begin
  var Line := MarkerLine(EVAL_SOURCE, EXPR_SEM_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + EXPR_SEM_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Failures := RunExprSemChecks(Session, [
      // The headline case: a literal is allocated fresh in the debuggee, so a
      // pointer comparison could never match it.
      EvalCheck('Greeting = ''Hello''',       'True'),
      EvalCheck('Greeting = ''Nope''',        'False'),
      EvalCheck('Greeting <> ''Hello''',      'False'),
      EvalCheck('''Hello'' = Greeting',       'True'),   // literal on either side
      // Two equal strings that are NOT the same allocation.
      EvalCheck('Greeting = GreetingCopy',    'True'),
      // The AnsiString family: a different header, a code page of its own, and
      // it still has to compare equal to the same text.
      EvalCheck('Narrow = ''Hello''',         'True'),
      EvalCheck('Narrow = Greeting',          'True'),
      EvalCheck('Blank = ''''',               'True'),
      EvalCheck('Blank = Greeting',           'False'),
      // Ordering, not just equality -- CompareStr semantics.
      EvalCheck('Greeting < ''Z''',           'True'),
      EvalCheck('Greeting > ''A''',           'True'),
      EvalCheck('Greeting >= ''Hello''',      'True'),
      // A Char against a one-character literal is the same question.
      EvalCheck('Initial = ''H''',            'True'),
      EvalCheck('Initial = ''h''',            'False'),
      // A string against something that is not text is refused, not silently
      // compared as a number.
      EvalCheck('Greeting = Flags',           'not text', True)]);
    Assert.AreEqual('', Failures,
      'string comparison must compare characters -- ' + Failures);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExprSemantics_OperatorPrecedence_MatchesDelphi;
begin
  var Line := MarkerLine(EVAL_SOURCE, EXPR_SEM_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + EXPR_SEM_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    // Flags = $0F, Mask = $F0.
    var Failures := RunExprSemChecks(Session, [
      // The bitmask idiom. Under the old (C-like) precedence this was
      // `Flags and (Mask = 0)` = `15 and 0` = 0, so it answered False.
      EvalCheck('Flags and Mask = 0',       'True'),
      EvalCheck('Flags and $0F = $0F',      'True'),
      EvalCheck('Flags and Mask <> 0',      'False'),
      // `or` / `xor` sit with the additive operators, still tighter than `=`.
      EvalCheck('Flags or Mask = 255',      'True'),
      EvalCheck('Flags xor Mask = 255',     'True'),
      // ...and `and` binds tighter than `or`: 15 or (0 and 0) = 15.
      EvalCheck('Flags or 0 and 0 = 15',    'True'),
      // Arithmetic keeps its own order within the same rule.
      EvalCheck('1 + 2 * 3 = 7',            'True'),
      EvalCheck('2 * 3 + 1 = 7',            'True'),
      EvalCheck('8 div 4 - 2 = 0',          'True'),
      // Boolean operands still work where Delphi allows them: parenthesised.
      EvalCheck('(Flags > 1) and (Mask > 1)', 'True'),
      EvalCheck('(Flags > 99) or (Mask > 1)', 'True'),
      // The C-like form Delphi rejects. It used to be accepted here, which is
      // the price of agreeing with the language; it must not silently answer.
      EvalCheck('Flags > 1 and Mask > 1',   '', True)]);
    Assert.AreEqual('', Failures,
      'operator precedence must match Delphi -- ' + Failures);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExprSemantics_Intrinsics_EvaluateOrExplain;
begin
  var Line := MarkerLine(EVAL_SOURCE, EXPR_SEM_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + EXPR_SEM_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Failures := RunExprSemChecks(Session, [
      // The one a Delphi developer reaches for first in a condition.
      EvalCheck('Assigned(Present)',      'True'),
      EvalCheck('Assigned(Absent)',       'False'),
      EvalCheck('Abs(0 - 5)',             '5'),
      EvalCheck('Pred(10)',               '9'),
      EvalCheck('Succ(10)',               '11'),
      EvalCheck('Ord(Chr(65))',           '65'),
      EvalCheck('Trunc(3.7)',             '3'),
      EvalCheck('Round(3.7)',             '4'),
      EvalCheck('Int(3.7)',               '3'),
      // Now that strings can be read, the string intrinsics are worth having.
      EvalCheck('Copy(Greeting, 2, 3)',   'ell'),
      EvalCheck('Pos(''ll'', Greeting)',  '3'),
      EvalCheck('UpperCase(Greeting)',    'HELLO'),
      EvalCheck('LowerCase(Greeting)',    'hello'),
      // Refused, but by NAME and with the reason -- never as "not found".
      EvalCheck('Inc(Flags)',             'compiler intrinsic', True),
      EvalCheck('TypeInfo(Flags)',        'compiler intrinsic', True),
      EvalCheck('SetLength(Greeting)',    'compiler intrinsic', True)]);
    Assert.AreEqual('', Failures,
      'an intrinsic must evaluate or explain itself -- ' + Failures);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExprSemantics_Literals_FollowPascal;
begin
  var Line := MarkerLine(EVAL_SOURCE, EXPR_SEM_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + EXPR_SEM_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Failures := RunExprSemChecks(Session, [
      // Character codes, decimal and hex, and a run of them as one constant.
      EvalCheck('Ord(#72)',            '72'),
      EvalCheck('Initial = #72',       'True'),
      EvalCheck('Initial = #$48',      'True'),
      EvalCheck('Length(#13#10)',      '2'),
      EvalCheck('''a''#66 = ''aB''',   'True'),
      // Exponent form, with and without a fractional part.
      EvalCheck('1.0e3 = 1000',        'True'),
      EvalCheck('2e2 = 200',           'True'),
      EvalCheck('1.5e-1 < 1',          'True'),
      // A trailing `e` is not an exponent, so the literal ends before it and
      // the leftover text is reported rather than silently swallowed.
      EvalCheck('1e',                  '', True),
      // Pascal, unlike C, has no leading-dot float -- and says so.
      EvalCheck('.5 + 1',              'digit before the point', True)]);
    Assert.AreEqual('', Failures,
      'literal syntax must follow Pascal -- ' + Failures);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_UnevaluatableCondition_StopsAndSaysWhy;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  // A name that resolves to nothing: the shape of every typo, and of every
  // condition written against a variable that is not in scope at that line.
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, 'NoSuchSymbolAnywhere > 0', '', '');
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'an unevaluatable condition must STOP -- treating it as false makes the ' +
      'breakpoint silently never fire, which is indistinguishable from the ' +
      'code path not being reached');
    var Snap := Session.Snapshot;
    Assert.IsTrue(Snap.BreakpointConditionError <> '',
      'the stop must carry the reason, or nothing downstream can show it');
    Assert.IsTrue(Snap.BreakpointConditionError.Contains('NoSuchSymbolAnywhere > 0'),
      'the reason must quote the condition: ' + Snap.BreakpointConditionError);
    var Logs := Session.DrainDebuggerOutput;
    var Joined := '';
    for var L in Logs do
      Joined := Joined + L + '|';
    Assert.IsTrue(Joined.Contains('could not be evaluated'),
      'the reason must also reach the console: ' + Joined);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_UnevaluatableCondition_AnnouncedOncePerSession;
begin
  // CTOR_BODY (TWidget.Create) runs more than once per target run, so resuming
  // lands on the same breakpoint again -- the case where re-announcing would
  // flood the console.
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var Session := OpenSessionWithBp(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line, 'NoSuchSymbolAnywhere > 0', '', '');
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'first hit did not stop');
    var Announcements := 0;
    for var L in Session.DrainDebuggerOutput do
      if L.Contains('could not be evaluated') then
        Inc(Announcements);
    Assert.AreEqual(1, Announcements, 'the first hit must announce exactly once');

    Session.ContinueExecution;
    PumpUntilStop(Session, 60000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'the second hit must stop as well -- the condition is still broken');
    Announcements := 0;
    for var L in Session.DrainDebuggerOutput do
      if L.Contains('could not be evaluated') then
        Inc(Announcements);
    Assert.AreEqual(0, Announcements,
      'the explanation is emitted once per breakpoint, not on every hit');
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.RecordBpFlip(const SourceFile: string;
  Line: Integer; Verified: Boolean);
begin
  FBpFlips := FBpFlips + [Format('%s:%d=%s',
    [ExtractFileName(SourceFile), Line, BoolToStr(Verified, True)])];
end;

procedure TDebugSessionTests.Bpl_BreakpointGoesUnverified_WhenItsModuleUnloads;

  function Reported(const Flip: string): Boolean;
  begin
    for var Seen in FBpFlips do
      if Seen = Flip then
        Exit(True);
    Result := False;
  end;

begin
  var Line := MarkerLineInFile(PackageSrc, 'PKG_BP');
  Assert.IsTrue(Line > 0, 'PKG_BP marker not found');
  // --reload-package loads TestPackage.bpl, unloads it, and loads it again,
  // with no user stop in between the unload and the reload -- so one continue
  // covers both transitions.
  var Session := LaunchStoppedAtEntry(TargetExe, TargetMap, TargetRsm, TargetDir,
    '--reload-package');
  try
    SetLength(FBpFlips, 0);
    Session.OnBreakpointChanged := RecordBpFlip;

    var LineSpec  := Default(TBpLineSpec);
    LineSpec.Line := Line;
    Session.SetBreakpoints('TestPkgUnit.pas', [LineSpec]);
    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'first load did not hit PKG_BP');

    var Verified := Format('TestPkgUnit.pas:%d=True', [Line]);
    var Unbound  := Format('TestPkgUnit.pas:%d=False', [Line]);
    Assert.IsTrue(Reported(Verified),
      'the breakpoint must be reported verified when the package loads: ' +
      string.Join(', ', FBpFlips));

    Session.ContinueExecution;
    PumpUntilStoppedOrExited(Session, 30000);

    Assert.IsTrue(Reported(Unbound),
      'the breakpoint must be reported UNVERIFIED when its package unloads -- ' +
      'a marker left solid claims a breakpoint is armed when it is not: ' +
      string.Join(', ', FBpFlips));
  finally
    Session.OnBreakpointChanged := nil;
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExpandVariable_LongDynArray_SaysItWasTruncated;
const
  MAX_CHILDREN = 1024;   // TVariableExpander.ExpandDynArray
  TOTAL        = 1500;   // RunBigDynArrayProbe
begin
  var Line := MarkerLine(EVAL_SOURCE, 'BIG_DYNARRAY_BODY');
  Assert.IsTrue(Line > 0, 'marker BIG_DYNARRAY_BODY not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    var Big: TSessionVariable;
    Assert.IsTrue(FindVar(Session.GetLocals, 'Big', Big), 'local Big not found');
    Assert.IsTrue(Big.Expandable and (Big.Handle <> 0), 'Big should be expandable');

    var Elems := Session.GetChildren(Big.Handle);
    Assert.AreEqual<Integer>(MAX_CHILDREN + 1, Length(Elems),
      'expected the capped element list plus one trailer row');
    var Trailer := Elems[High(Elems)];
    Assert.AreEqual('...', Trailer.Name, 'the last row must be the trailer');
    Assert.IsTrue(Trailer.Value.Contains(IntToStr(TOTAL)),
      'the trailer must name the TRUE element count, or the truncation is ' +
      'still invisible: ' + Trailer.Value);
    Assert.IsTrue(Trailer.Value.Contains(IntToStr(MAX_CHILDREN)),
      'the trailer must name how many are shown: ' + Trailer.Value);
  finally
    Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.ExprSemantics_DeepNesting_IsRefused_NotACrash;
begin
  var Line := MarkerLine(EVAL_SOURCE, EXPR_SEM_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + EXPR_SEM_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    // Well past MAX_EXPR_NESTING (64) and trivial to type by accident with a
    // generated expression. Unbounded, this recursed until the stack gave out.
    var Deep := StringOfChar('(', 400) + '1' + StringOfChar(')', 400);
    var R := Session.Evaluate(Deep);
    Assert.IsFalse(R.Success, 'a 400-deep expression must be refused');
    Assert.IsTrue(R.ErrorText.Contains('nested'),
      'the refusal must name the reason: ' + R.ErrorText);
    // The session survives it: the bound is a refusal, not a crash.
    var After := Session.Evaluate('1 + 1');
    Assert.IsTrue(After.Success and After.Value.Contains('2'),
      'the session must still evaluate afterwards: ' + After.ErrorText);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

type
  // `Oracle` is the local RunExprOracle assigned from `Expr`, so the compiler
  // has already answered the question this test asks the debugger.
  TOracleCase = record
    Oracle: string;
    Expr:   string;
  end;

function OracleCase(const Oracle, Expr: string): TOracleCase;
begin
  Result.Oracle := Oracle;
  Result.Expr   := Expr;
end;

procedure TDebugSessionTests.ExprOracle_DebuggerAgreesWithTheCompiler;
const
  ORACLE_MARKER = 'EXPR_ORACLE';

  // One row per line of RunExprOracle, in the same order. Keep the two together:
  // this table and that procedure are the pairing, and a row that drifts from
  // its line fails loudly rather than passing on the wrong expression.
  function Cases: TArray<TOracleCase>;
  begin
    Result := [
      // Bitwise / boolean against a comparison. Under the old C-like precedence
      // `Flags and Mask = 0` grouped as `Flags and (Mask = 0)` and answered the
      // opposite of what the very same text answers in the target.
      OracleCase('Ora01', 'Flags and Mask = 0'),
      OracleCase('Ora02', 'Flags and Mask <> 0'),
      OracleCase('Ora03', 'Flags and $0F = $0F'),
      OracleCase('Ora04', 'Flags or Mask = 255'),
      OracleCase('Ora05', 'Flags xor Mask = 255'),
      OracleCase('Ora06', 'Flags or 0 and 0 = 15'),
      OracleCase('Ora07', 'not (Flags = 15)'),
      OracleCase('Ora08', '(Flags > 1) and (Mask > 1)'),
      OracleCase('Ora09', '(Flags > 99) or (Mask > 1)'),
      // Integer operators no test had ever put through the evaluator.
      OracleCase('Ora10', 'Flags shl 4 = 240'),
      OracleCase('Ora11', 'Mask shr 4 = 15'),
      OracleCase('Ora12', 'Flags div 4 = 3'),
      OracleCase('Ora13', 'Flags mod 4 = 3'),
      OracleCase('Ora14', 'Flags / 2 = 7.5'),
      OracleCase('Ora15', '-Flags = 0 - 15'),
      OracleCase('Ora16', '1 + 2 * 3 = 7'),
      OracleCase('Ora17', '(1 + 2) * 3 = 9'),
      // Relational operators, likewise: before this, ONE expression in the whole
      // suite contained an `=` and none contained `<>`, `<`, `>`, `<=` or `>=`.
      OracleCase('Ora18', 'Small <> Flags'),
      OracleCase('Ora19', 'Small < Flags'),
      OracleCase('Ora20', 'Small <= Flags'),
      OracleCase('Ora21', 'Flags > Small'),
      OracleCase('Ora22', 'Flags >= Small'),
      // Strings, where the comparison used to be on the heap pointer.
      OracleCase('Ora23', 'Greeting = ''Hello'''),
      OracleCase('Ora24', 'Greeting = ''Nope'''),
      OracleCase('Ora25', 'Greeting <> ''Nope'''),
      OracleCase('Ora26', 'Greeting = GreetingCopy'),
      OracleCase('Ora27', 'Greeting < ''Z'''),
      OracleCase('Ora28', 'Greeting >= ''Hello'''),
      OracleCase('Ora29', 'Narrow = ''Hello'''),
      OracleCase('Ora30', 'Blank = '''''),
      OracleCase('Ora31', 'Initial = ''H'''),
      OracleCase('Ora32', 'Initial = ''h'''),
      // Enum and set.
      OracleCase('Ora33', 'Mode = wmRunning'),
      OracleCase('Ora34', 'wmRunning in Modes'),
      // Forms docs/TEST_CATALOG.md ticked without a test behind them. String concat
      // and nil comparison had NEVER been evaluated by anything; `as` likewise;
      // "arithmetic int and float mix" was covered only by int-with-int.
      OracleCase('Ora35', 'Greeting + ''!'' = ''Hello!'''),
      OracleCase('Ora36', 'Blank + Greeting = Greeting'),
      OracleCase('Ora37', 'Absent = nil'),
      OracleCase('Ora38', 'Present <> nil'),
      OracleCase('Ora39', 'Integer(Initial) = 72'),
      OracleCase('Ora40', 'Flags * 1.0 = 15.0'),
      OracleCase('Ora41', 'Flags + 1.5 = 16.5'),
      OracleCase('Ora42', '(Present as TWidget).FValue = 1'),
      OracleCase('Ora43', 'TObject(Present) <> nil')];
  end;

  // The rendered Boolean, normalised. An evaluator answer and a local read must
  // be compared as the SAME thing, or the test measures the formatter.
  function BoolText(const Rendered: string): string;
  begin
    Result := LowerCase(Trim(Rendered));
    if Result.StartsWith('true')  then Exit('True');
    if Result.StartsWith('false') then Exit('False');
    Result := '<' + Rendered + '>';
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, ORACLE_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + ORACLE_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');

    var Failures := '';
    var Trues    := 0;
    var Falses   := 0;
    for var Check in Cases do begin
      // What the COMPILER answered, read back out of the frame.
      var FromCompiler := Session.Evaluate(Check.Oracle);
      if not FromCompiler.Success then begin
        Failures := Failures + Format('%s (%s): the oracle local itself did not read: %s; ',
          [Check.Oracle, Check.Expr, FromCompiler.ErrorText]);
        Continue;
      end;
      var Expected := BoolText(FromCompiler.Value);
      if Expected = 'True' then Inc(Trues) else if Expected = 'False' then Inc(Falses);

      // What the DEBUGGER answers for the same source text.
      var FromDebugger := Session.Evaluate(Check.Expr);
      if not FromDebugger.Success then begin
        Failures := Failures + Format('"%s": refused (%s) where the compiler said %s; ',
          [Check.Expr, FromDebugger.ErrorText, Expected]);
        Continue;
      end;
      var Actual := BoolText(FromDebugger.Value);
      if Actual <> Expected then
        Failures := Failures + Format('"%s": compiler says %s, debugger says %s; ',
          [Check.Expr, Expected, Actual]);
    end;

    Assert.AreEqual('', Failures,
      'the debugger must answer what the Delphi compiler answers for the same ' +
      'expression -- ' + Failures);
    // A table that happened to be all-True would pass with an evaluator that
    // returned True for everything. Both outcomes have to be present.
    Assert.IsTrue((Trues > 0) and (Falses > 0),
      Format('the oracle must contain both outcomes, got %d true / %d false',
        [Trues, Falses]));
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

type
  // Name is the local; Fragment is the text the RENDERED value must contain --
  // the literal the fixture assigned, so the assertion is anchored to the
  // program's own source and not to whatever the formatter happens to emit.
  // TypeNames is the set of names the client may legitimately be told,
  // '|'-separated. More than one is allowed only where DELPHI ITSELF makes them
  // the same type -- `LongInt` IS `Integer`, `LongWord` IS `Cardinal`, `string`
  // IS `UnicodeString` -- so the compiler cannot tell them apart either and
  // demanding the source spelling would be demanding the impossible. It is NOT
  // a licence to accept whatever the formatter prints.
  TPrimitiveCase = record
    Name:      string;
    Fragment:  string;
    TypeNames: string;
  end;

function PrimitiveCase(const Name, Fragment, TypeNames: string): TPrimitiveCase;
begin
  Result.Name      := Name;
  Result.Fragment  := Fragment;
  Result.TypeNames := TypeNames;
end;

procedure TDebugSessionTests.PrimitiveLocals_DisplayTheirValueAndDeclaredType;
const
  PRIMITIVE_MARKER = 'PRIMITIVE_DISPLAY';

  function Cases: TArray<TPrimitiveCase>;
  begin
    Result := [
      PrimitiveCase('VInteger',  '-123456789',           'Integer'),
      // LongInt IS Integer and LongWord IS Cardinal on both Windows targets --
      // one type with two spellings, and the compiler records only one.
      PrimitiveCase('VLongInt',  '987654321',            'LongInt|Integer'),
      // Above MaxInt on purpose: read as signed this renders negative.
      PrimitiveCase('VCardinal', '4000000000',           'Cardinal'),
      PrimitiveCase('VLongWord', '3221225472',           'LongWord|Cardinal'),
      PrimitiveCase('VByte',     '234',                  'Byte'),
      PrimitiveCase('VShortInt', '-77',                  'ShortInt'),
      PrimitiveCase('VWord',     '60001',                'Word'),
      PrimitiveCase('VSmallInt', '-30001',               'SmallInt'),
      PrimitiveCase('VInt64',    '-1234567890123456789', 'Int64'),
      // Above MaxInt64: a signed read wraps to a negative.
      PrimitiveCase('VUInt64',   '17293822569102704640', 'UInt64'),
      PrimitiveCase('VSingle',   '1.5',                  'Single'),
      PrimitiveCase('VDouble',   '-2.25',                'Double'),
      PrimitiveCase('VCurrency', '12.34',                'Currency'),
      PrimitiveCase('VBoolean',  'True',                 'Boolean'),
      PrimitiveCase('VAnsiChar', 'A',                    'AnsiChar'),
      PrimitiveCase('VWideChar', 'Z',                    'Char'),
      // `RawByteString` is NOT an alias of `AnsiString` -- it is accepted here
      // only because TD32 tag $0036 carries no public type name and the reader
      // currently answers RawByteString for the whole AnsiString family, which
      // also costs this local the hex/ascii rendering meant for RawByteString.
      // Open question in docs/KNOWN_UNKNOWNS.md; tighten this row when it is settled.
      PrimitiveCase('VAnsiStr',  'ansi-content',         'AnsiString|RawByteString'),
      // `string` IS `UnicodeString`.
      PrimitiveCase('VUniStr',   'unicode-content',      'UnicodeString|string')];
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, PRIMITIVE_MARKER);
  Assert.IsTrue(Line > 0, 'marker ' + PRIMITIVE_MARKER + ' not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State), 'did not stop');
    var Failures := '';
    for var Check in Cases do begin
      var R := Session.Evaluate(Check.Name);
      if not R.Success then begin
        Failures := Failures + Format('%s: %s; ', [Check.Name, R.ErrorText]);
        Continue;
      end;
      if not R.Value.Contains(Check.Fragment) then
        Failures := Failures + Format('%s: value "%s" does not contain "%s"; ',
          [Check.Name, R.Value, Check.Fragment]);
      var TypeAccepted := False;
      for var Allowed in Check.TypeNames.Split(['|']) do
        if SameText(R.TypeName, Allowed) then
          TypeAccepted := True;
      if not TypeAccepted then
        Failures := Failures + Format('%s: type "%s", expected one of "%s"; ',
          [Check.Name, R.TypeName, Check.TypeNames]);
    end;
    Assert.AreEqual('', Failures,
      'every primitive local must render the value the fixture assigned, under ' +
      'its declared type -- ' + Failures);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

procedure TDebugSessionTests.Breakpoint_InDestructorBody_StopsAndTheBodyRuns;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'DTOR_BODY');
  Assert.IsTrue(Line > 0, 'marker DTOR_BODY not found');
  var Session := OpenSessionAtMarker(TargetExe, TargetMap, TargetRsm, TargetDir,
    EVAL_SOURCE, Line);
  try
    Assert.AreEqual(Ord(dsStopped), Ord(Session.State),
      'a breakpoint in a destructor body must fire -- the frame is reached ' +
      'through Free, not through a call the user wrote');
    var Fn, Src: string;
    var StopLine: Integer;
    Assert.IsTrue(Session.GetCurrentLocation(Fn, Src, StopLine), 'no location');
    Assert.AreEqual(Line, StopLine, 'stopped at the wrong line');
    Assert.IsTrue(Fn.Contains('Destroy'),
      'the frame must be named as the destructor, got: ' + Fn);

    // Self is still a live object here, and its field must read: a destructor
    // frame that cannot show the object being destroyed is of no use.
    var Tag := Session.Evaluate('FTag');
    Assert.IsTrue(Tag.Success and Tag.Value.Contains('4242'),
      'the dying object''s field must be readable in its destructor: ' +
      Tag.Value + Tag.ErrorText);

    // ...and the body must actually RUN, not merely be stopped in. GDtorRan is
    // incremented before the marker, so it is already 1 at the stop.
    var Ran := Session.Evaluate('GDtorRan');
    Assert.IsTrue(Ran.Success and Ran.Value.Contains('1'),
      'the destructor body must have executed up to the marker: ' +
      Ran.Value + Ran.ErrorText);
  finally
    if Session.State = dsStopped then Session.Terminate;
    Session.Free;
  end;
end;

initialization
  TDUnitX.RegisterTestFixture(TDebugSessionTests);
  TDUnitX.RegisterTestFixture(TWin32RunControlTests);

end.
