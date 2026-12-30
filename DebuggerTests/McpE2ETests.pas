unit McpE2ETests;

// End-to-end tests for the MCP stdio server. Spawns DelphiDebuggerMcp.exe, speaks
// newline-delimited JSON-RPC 2.0 over its stdio pipes, and drives the autonomous
// debugging workflow: initialize -> tools/list -> list processes -> launch ->
// set breakpoint -> continue_and_wait -> inspect (snapshot / locals / evaluate).

interface

uses
  DUnitX.TestFramework;

type
  [TestFixture]
  TMcpE2ETests = class
  private
    function RepoRoot: string;
    function McpExe: string;
    function TargetDir: string;
    function TargetExe: string;
    function TargetExe32: string;
    function HostExe: string;
    function MarkerLine(const SourceBaseName, Marker: string): Integer;
  public
    [Test] procedure Initialize_And_ListTools;
    // A JSON-Schema array property without "items" is rejected outright by the
    // clients that validate tool schemas -- VS Code / Copilot refused
    // set_exception_filters with "tool parameters array type must have items",
    // which loses the whole tool, not just the property.
    [Test] procedure ToolSchemas_EveryArrayProperty_DeclaresItems;
    [Test] procedure ListProcesses_ReturnsEntries;
    [Test] procedure Launch_Breakpoint_Continue_Snapshot;
    [Test] procedure Evaluate_AfterStop;
    [Test] procedure ExpandVariable_ObjectFields;
    [Test] procedure ExpandVariable_PropertyGetter;
    // Every addressable row says WHERE it is, so an agent can go straight to
    // read_memory / write_memory / set_data_breakpoint -- and a reference type
    // points at its payload, not at the pointer that holds it.
    [Test] procedure Locals_CarryTheirAddress_AndAFieldPointsAtItsPayload;
    [Test] procedure ConditionalBreakpoint_Stops;
    [Test] procedure Logpoint_EmitsToDebuggerOutput;
    [Test] procedure Bpl_Breakpoint_Stops;
    [Test] procedure SetBreakpointsPlural_Stops;
    [Test] procedure LaunchFromConfig_Stops;
    // `cwd` of launch_debuggee, of a launch.json and of launch_project, and a
    // directory that does not exist.
    [Test] procedure Launch_Cwd_IsTheWorkingDirectoryOfTheProgram;
    // launch_project: DDK's debug target as the launch request. A stand-in
    // ddk (a .cmd printing a fixture describing TestTarget) is named through
    // the server's --ddk-exe switch, so the whole path - switch, process run,
    // JSON parse, mapping, launch, the warnings in the reply - is the shipped
    // one; only DDK's project knowledge is faked.
    [Test] procedure LaunchProject_ViaStubDdk_StopsAndCarriesWarnings;
    [Test] procedure LaunchProject_DdkErrors_VerbatimAndNotFoundNamesWhatToInstall;
    // set_step_isolation_release: switches the live session and the state is
    // visible in get_debug_session_status.
    [Test] procedure StepIsolationRelease_ToolSwitchesTheSessionAndStatusShowsIt;
    [Test] procedure Relaunch_AfterTerminate_Succeeds;
    [Test] procedure Evaluate_Object_IsExpandable;
    [Test] procedure Locals_FrameIndex_ReadsCallerFrame;
    // A 32-bit stack with routines WITHOUT a frame on it, as an agent sees it.
    // dcc32 gives a routine a frame only when it has something to address
    // through EBP, and until 0.9.4 get_call_stack lost the caller of every
    // routine without one: an agent asked "who called this" got a routine two
    // levels up and could not read the real caller's locals at all. Fixture
    // and engine-level proofs: X86CallStackTests.pas; this is the tool surface
    // (get_call_stack, get_locals / evaluate_expression with frameIndex,
    // step_out), with the saved-EBP links alone as the control.
    [Test] procedure CallStack_Win32_UnderALeafWithoutAFrame_ShowsEveryCallerAndItsLocals;
    // The raw sweep as an AGENT sees it. What matters is not that it finds
    // things -- it is that every hit says it is a position and not a caller,
    // because an agent that mistakes one for a call chain will report a routine
    // as "called this" when it merely ran earlier.
    [Test] procedure RawStackScan_HitsAreMarkedAsPositions;
    // The module list must describe the EXE on the same terms as every runtime
    // module, and must say which formats actually loaded -- an agent asking
    // "why is this frame nameless" needs "the module has no debug info" to be
    // distinguishable from "the module is not loaded".
    [Test] procedure LoadedModules_DescribeMainAndPackages;
    [Test] procedure SourceFiles_ListTheFileSetBreakpointExpects;
    // Data breakpoints (watchpoints) -- increment 5 of docs/DATA_BREAKPOINTS_PLAN.md.
    // The session/engine correctness (per-thread replication, DR6
    // disambiguation, slot allocation) is proven by DataBp_SessionApi_* in
    // DebugSessionTests.pas; these cover the MCP TOOL surface on top of it --
    // argument parsing, the access-type refusal, and the JSON shape a caller
    // actually sees.
    [Test] procedure DataBreakpoint_StopsWithAddressThreadOldNew;
    [Test] procedure DataBreakpoint_ReadWriteAccessCarriesCaveat;
    [Test] procedure DataBreakpoint_ReadAccessRefusedExplicitly;
    [Test] procedure DataBreakpoint_LocalRefusedWithReason;
    [Test] procedure DataBreakpoint_SlotExhaustion_RefusesFifthWithEngineMessage;
    [Test] procedure DataBreakpoint_ListAndRemove_ClearsHardwareSlotForReal;
    /// <summary>A var parameter, on both bitnesses: evaluate_expression answers with
    /// the address and the size of the caller's variable, and set_data_breakpoint
    /// takes `@Counter` as that address; the bare name is a local, and
    /// refused.</summary>
    [Test] procedure DataBreakpoint_OnAVarParameter_WatchesTheCallersVariable;
    // docs/DISASSEMBLY_PLAN.md increment 4: MCP `disassemble`.
    [Test] procedure Disassemble_Forward_ReturnsDecodedInstructionsAtStopAddress;
    [Test] procedure Disassemble_ViaFrameIndex_MatchesAddressForm;
    [Test] procedure Disassemble_Before_ReturnsProvenPrecedingInstructions;
    [Test] procedure Disassemble_Win32_Forward_ReturnsDecodedInstructions;
    [Test] procedure Disassemble_ReportsUnavailable_WhenZydisDllNotFound;
    // docs/DISASSEMBLY_PLAN.md increment 5: address breakpoints. Uses disassemble's
    // own echoed address (the documented workflow: feed a frame/instruction
    // address straight back in) so the tool surface is proven the way an
    // agent would actually drive it, not with a hand-computed VA.
    [Test] procedure SetBreakpointAtAddress_UsingDisassembledAddress_StopsAgain;
    [Test] procedure SetBreakpointAtAddress_Win32_StopsAgain;
    [Test] procedure SetBreakpointAtAddress_RefusedWhenNotInAnyLoadedModule;
    [Test] procedure RemoveBreakpointAtAddress_UnplantsAndDoesNotStopAgain;

    // docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 4: registers. The MCP equivalent
    // of DAP's writable Registers scope -- same TDebugSession.GetRegisters /
    // SetRegister path, so these prove the TOOL surface (JSON shape, the
    // "must be stopped" gate, an unrecognised-name refusal); the register
    // VALUES themselves already come from the same engine call the DAP
    // Registers scope has used for a long time.
    [Test] procedure GetRegisters_MatchesCallStackRip;
    [Test] procedure GetRegisters_Win32_ReportsAnX86RegisterFile;
    [Test] procedure GetRegisters_RefusedBeforeLaunch;
    [Test] procedure SetRegister_WritesAndReadsBack;
    [Test] procedure SetRegister_UnknownName_Refused;
    // docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 6: the write side of the same
    // path had no WOW64 override (unlike GetRegisters/ReadThreadRegisters,
    // which does) -- an unverified path, not a provenly-wrong one. Measured
    // (DevTools\Wow64RegWriteProbe.dpr) at a REAL breakpoint the native
    // GetThreadContext/SetThreadContext pair the base class used actually
    // aliases correctly with Wow64Get/SetThreadContext on this Windows build,
    // so this is a REGRESSION guard (the round trip must still hold with the
    // WOW64 override in place), not a RED control -- it passes with or
    // without the fix. SetRegister_Win32_ExtendedRegister_Refused below is
    // the real RED control for this increment.
    [Test] procedure SetRegister_Win32_WritesAndReadsBack;
    // R8..R15 do not exist on x86 at any width. Before the fix the base
    // class's name matching accepted "R8" and reported success while writing
    // a register that means nothing on x86 -- a real, reachable defect,
    // confirmed RED without this fix.
    [Test] procedure SetRegister_Win32_ExtendedRegister_Refused;

    // docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 4: instruction-granularity
    // stepping over MCP. The ENGINE rules (call/rep/recursion, every refusal
    // reason) are InstructionStepTests.pas's job and are not re-proven here;
    // this proves granularity:"instruction" reaches TDebugSession.
    // StepInstruction with the right TInstructionStepKind, that a refusal
    // surfaces as isError:true (never a silent no-op or an unresolved wait),
    // and that "statement" (default) is untouched. Reuses increment 1's own
    // fixture, InstructionStepSample.exe -- MCP has never driven step_over/
    // step_into/step_out at all before this increment, so these are also the
    // first coverage of those tools' plain (statement) behaviour.
    [Test] procedure StepInto_Instruction_AdvancesOneInstructionSameLine;
    [Test] procedure StepInto_Instruction_Win32_AdvancesOneInstructionSameLine;
    [Test] procedure StepOver_Instruction_AdvancesOneInstructionSameLine;
    [Test] procedure StepOut_Instruction_LandsInTheCaller;
    [Test] procedure StepOut_Instruction_Win32_LandsInTheCaller;
    [Test] procedure StepInto_GranularityAbsentOrStatement_StillAdvancesToNewLine;
    [Test] procedure StepOver_UnknownGranularity_Refused;
    [Test] procedure StepInto_Instruction_RefusedBeforeLaunch;
    // Unlike the DAP surface (InstructionStepDapTests.pas), MCP is a separate
    // PROCESS: copying it to a scratch directory outside the repo (the same
    // technique Disassemble_ReportsUnavailable_WhenZydisDllNotFound uses)
    // makes the disassembler-unavailable refusal reachable from OUTSIDE the
    // process too, not just at the engine level.
    [Test] procedure StepInto_Instruction_RefusedWhenDisassemblerUnavailable;

    // Long strings (LongStringSample.dpr). By default every string kind is cut
    // at 4096 with a marker -- never shown as '' (the AnsiString family used
    // to be) -- and a 300-character PAnsiChar/PWideChar comes back whole (it
    // used to keep only its last 44 characters). Lists keep the default even
    // right after a single-value request raised it.
    [Test] procedure LongStrings_Default_TruncatedWithMarker_ListsUnchanged;
    // maxStringLength on get_variable / evaluate_expression, including the
    // string a called function returns; out-of-range values are refused.
    [Test] procedure LongStrings_MaxStringLength_ReturnsWholeValue_AndRefusesOutOfRange;
    // read_memory beyond 4096 bytes: text formats, stopAtNull, a block that
    // runs into a PAGE_NOACCESS page, and "hex" output unchanged for small reads.
    [Test] procedure ReadMemory_LargeCount_TextFormats_PartialRead;
    [Test] procedure ReadMemory_InvalidArguments_Refused;
    // No tool declares _meta["anthropic/maxResultSizeChars"]; only the single-value
    // tools accept maxStringLength.
    [Test] procedure ToolSchemas_NoResultSizeMeta_MaxStringLengthOnSingleValueTools;
    // What a synthetic call returns is released when the debuggee next runs
    // (CallResultSample.dpr): the reference counts of a returned string, the
    // string inside a returned Variant and a returned interface rise while the
    // stop lasts and are back at their baseline after a continue; a string the
    // debugger built for an expression is unmapped by then. RED before: the
    // counts only ever rose.
    [Test] procedure CallResults_ReleasedWhenTheDebuggeeResumes;
    [Test] procedure CallResults_Win32_ReleasedWhenTheDebuggeeResumes;
    // A console debuggee gets standard handles of its own, not the server's
    // (StdioConsoleSample.dpr). It writes a stdout fragment with no line break
    // right before a first-chance exception, then reads stdin. RED before:
    // Windows handed it the server's stdin / stdout, so the reply to
    // continue_and_wait reached the client glued behind that fragment and was
    // dropped (the call never returned), and the stdin read took the client's
    // next request. Its stdout and stderr now arrive through get_debuggee_output
    // and its stdin reads as empty.
    [Test] procedure ConsoleDebuggee_StdioIsCaptured_ProtocolStaysClean;
    // A GUI debuggee keeps what it has without a debugger: no standard handles,
    // so nothing it writes through them shows up anywhere (StdioGuiSample.dpr).
    [Test] procedure GuiDebuggee_KeepsNoStandardHandles;
    // pause_execution / wait_until_stopped on a debuggee that is ALREADY stopped
    // answer with the current snapshot at once. RED before: both waited for a
    // NEXT stop that never came and answered only when the timeout ran out
    // (30 s for pause_execution), which an agent reads as one more hang.
    [Test] procedure PauseAndWait_WhenAlreadyStopped_AnswerAtOnce;
    // A step_into that lands in a DLL whose symbols are still being read (the
    // file system holds the server's worker at the DLL's .rsm): the status says
    // `running` and waitingForSymbols, pause_execution stops it in the callee,
    // and a step_into left to wait enters the callee once the file is let go
    // (PendingStepTests.pas has the engine side). Both bitnesses.
    [Test] procedure StepInto_AModuleStillBeingRead_SaysSoAndEntersIt;
    // A function the debugger calls for an evaluation writes 100 KB to a
    // captured stdout plus one OutputDebugString line (StdioSampleCore
    // .WriteBulkOutput, at the STDIO_EVAL marker). The call completes and all of it
    // reaches get_debuggee_output. RED before: the call's own event pump never
    // read the pipe, so the callee blocked in WriteFile once 64 KB were waiting
    // and the evaluation failed when the watchdog gave up on it; and that pump
    // dropped OutputDebugString text outright.
    [Test] procedure ConsoleDebuggee_OutputOfAnEvaluatedCall_IsReported;
  end;

  // Exception rules through the MCP server. The rules of an MCP session are the
  // agent's alone: passed inline (exceptionRules, set_exception_rules `rules`) or
  // from a file the agent names (exceptionRulesFile, `rulesFile`), read once by
  // that call. The VS Code rule files -- <Project>.ExceptionSettings*.json and the
  // machine-wide exceptionRules.json -- are the human's preferences for debugging
  // by hand and are NEVER read here: parallel agent sessions may need different
  // rules for the same program. RED before: no MCP tool applied any rule at all,
  // and a logged exception was only a line of text mixed into the program's
  // output.
  //
  // Every test runs TestTarget `--run-exception-test`, which raises and catches
  // one Exception('exc-test') and exits, under the default filters -- so without
  // a rule the run stops on that exception, and a rule's effect is observable as
  // a stop or as a run to the end.
  [TestFixture]
  TMcpExceptionRulesTests = class
  private
    FScratch: string;
    function  ScratchFile(const Name, Text: string): string;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // A logStack rule passed at launch: no stop, and get_exception_log returns
    // class, message, raise site and the raising thread's frames as data. The
    // text form goes to get_debugger_output, no longer into the program's output.
    [Test] procedure LaunchRule_LogStack_RecordsStructuredEntryWithoutStopping;
    // set_exception_rules on the live session changes what the next exception does.
    [Test] procedure SetExceptionRules_OnTheLiveSession_TakesEffect;
    // An agent's rule with an unknown key or an invalid action is refused whole;
    // the rules in force stay as they were.
    [Test] procedure SetExceptionRules_MalformedRule_RefusedAndNothingChanged;
    [Test] procedure LaunchRule_Malformed_RefusesTheLaunch;
    // A rules file the agent names is read by the call that names it, and only
    // then: editing it afterwards changes nothing.
    [Test] procedure LaunchRulesFile_ReadOnceByTheCall;
    [Test] procedure SetExceptionRules_FromARulesFile;
    [Test] procedure InlineRulesAndRulesFileTogether_Refused;
    // The VS Code rule files are not read, whoever names the project: DDK...
    [Test] procedure ProjectRuleFiles_OfTheDdkProject_AreNotRead;
    // ...or the launch.json's delphiProjectFile...
    [Test] procedure ProjectRuleFiles_OfTheLaunchConfig_AreNotRead;
    // ...and the machine-wide file is not read either.
    [Test] procedure MachineWideRuleFile_IsNotRead;
  end;

  // Coverage, stage 1, through the MCP server (docs/PROFILER_COVERAGE_PLAN.md,
  // increment 7): an agent arms a collection with the launch (or starts one on
  // the live session), runs the program, and asks which lines ran.
  //
  // The oracle is the program itself wherever there is one. ProfilerSample
  // keeps its own record of which marked lines ran and folds every mark into a
  // number it writes out: the tools must agree with the record line for line --
  // the lines that ran AND the ones that did not -- and the number must equal
  // that of a run nobody debugged. CoverageStartSample checks its own sum and
  // ends with exit code 3 when a line ran twice or not at all.
  //
  // Every test has a sessions root of its own (DELPHI_DEBUGGER_SESSIONS_ROOT,
  // inherited by the server it starts), so nothing is written into the user's.
  [TestFixture]
  TMcpCoverageTests = class
  private
    FScratch:   string;
    FSavedRoot: string;
    FProblems:  string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
    procedure CompareSampleWithItsOwnRecord(Is64, AtLaunch: Boolean);
    procedure StartupFixture(Is64: Boolean);
    procedure PackageLoadedAtRunTime(Is64: Boolean);
    procedure StopAtABreakpointThenASecondCollection(Is64: Boolean);
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;

    // The tool list carries the twenty-six tools, `profile` is on every launch and
    // attach tool, `initialize` tells the workflows, and the text an agent pays
    // for at the start of every session stays within its budget.
    [Test] procedure ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow;

    // Mono, both bitnesses, armed with the launch and started at the entry
    // stop: coverage_summary, coverage_uncovered, profile_annotate_source and
    // profile_report against the program's own record. The program ends by
    // itself; the collection ends with it.
    [Test] procedure ArmedWithTheLaunch_AgreesWithTheProgramsOwnRecord_LineForLine;
    [Test] procedure StartedAtTheEntryStop_AgreesWithTheProgramsOwnRecord_LineForLine;

    // A collection started at the entry stop sees the initialization sections
    // of the executable and of a statically required package; one armed with
    // the launch also sees the start-up of a statically imported DLL that is
    // not a package. Negative control inside: at the entry stop the DLL's
    // start-up lines read 0.
    [Test] procedure StartupCode_IsSeenFromTheEntryStop_AndADllsStartUpOnlyFromTheLaunch;

    // A package loaded at run time (TestHost + TestSubject.bpl), both
    // bitnesses, read WHILE the program is stopped at a breakpoint: the lines
    // behind the breakpoint read 0 then and 1+ one stop later.
    [Test] procedure RuntimePackage_IsMeasured_AndReadableWhileTheSessionIsAlive;

    // profile_stop at a stop in the middle of the run: what runs afterwards is
    // not recorded and the program is not disturbed; a second collection in
    // the same process measures "from now on".
    [Test] procedure ProfileStop_EndsTheCollection_AndASecondOneMeasuresFromThenOn;
    // profile_start and profile_stop while four threads spin on one line.
    [Test] procedure ProfileStartAndStop_WhileTheProgramRuns_LeaveItRunning;

    // Attach with killOnDetach false: refused by the launch option and by
    // profile_start until the request accepts the risk by name; with
    // killOnDetach true it needs no acceptance. After the detach the program
    // runs to its end through lines whose probes were taken back.
    [Test] procedure AttachWithoutKillOnDetach_IsRefusedUntilAccepted_AndTheDetachLeavesNoProbe;

    // The layout of every text table: columns, and the header that says what
    // the total is the total of.
    [Test] procedure TextTables_HaveTheirColumnsAndSayWhatTheTotalIs;

    // The database is the interchange format: a second server process, with no
    // debug session, answers the same queries from the stored session.
    [Test] procedure StoredSession_IsReadByAnotherServerProcess_WithNoDebugSession;

    // What is refused says why, and nothing is started or armed.
    [Test] procedure RefusedRequests_SayWhy_AndStartNothing;

    // include / exclude decide what is measured; without a source root the
    // default is the main module.
    [Test] procedure Scope_IncludeExclude_AndTheDefaultWithoutASourceRoot;

    // launch_from_config takes `profile` from the call; a `profile` written in
    // the configuration file is not read.
    [Test] procedure LaunchFromConfig_TakesTheProfileFromTheCall_NeverFromTheFile;

    // A server whose client goes away ends by itself, and a collection running
    // then is finished: its session reads ready.
    [Test] procedure ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection;
  end;

  // What the two fixtures below share: a sessions root of their own (inherited
  // by every server a test starts) and the collected problems of a test that
  // runs on both bitnesses.
  TMcpCoverageFixtureBase = class
  protected
    FScratch:   string;
    FSavedRoot: string;
    FProblems:  string;
    procedure Check(Condition: Boolean; const Problem: string);
    procedure AssertNoProblems;
  public
    [Setup]    procedure Setup;
    [TearDown] procedure TearDown;
  end;

  // The attach tools stop (owner decision 2026-11-28): after attach_to_process
  // the program is paused where it was and the tool answers at once with that
  // stop, as the Delphi IDE does. Until then the engine consumed the break
  // that ends an attach, and the tool answered `running` when its 30 s wait
  // ran out.
  [TestFixture]
  TMcpAttachTests = class(TMcpCoverageFixtureBase)
  private
    procedure AttachStopsContinuesAndDetaches(Is64: Boolean);
    procedure AttachWithAProfile(Is64: Boolean);
    procedure SessionAttach(Is64, AskForTheStop: Boolean);
    procedure RemoveAHotBreakpointAndRunOn(Is64: Boolean);
    procedure DetachALaunchedProgram(Is64: Boolean);
  public
    // Field test, Vega (docs/TEST_CATALOG.md, "AY"): detach_debugger on a
    // session that LAUNCHED its program killed it and answered "detached".
    // Launched, stopped at a breakpoint, detached: the program carries on
    // without a debugger, past its wait for the detach, to its last line and
    // its record, and ends with exit code 0 -- the server gone meanwhile.
    // Both bitnesses. A kill also exits with 0 here: the record is the proof.
    [Test] procedure Detach_OfALaunchedProgram_LeavesItRunning_ItEndsByItself;
    // Both bitnesses, a program that is running (parked in a wait): the answer
    // comes at once, with state stopped, the reason, the main thread and its
    // location; the session then continues to a breakpoint and detaches, and
    // the program ends by itself.
    [Test] procedure Attach_ToARunningProgram_AnswersAtOnceWithTheStop_ThenContinuesAndDetaches;
    // A collection armed with the attach: its probes are in before the program
    // runs on, so the first line the program runs after the attach is recorded.
    [Test] procedure Attach_WithAProfile_MeasuresFromTheAttachOn;
    // The control, at the level the DAP adapter calls: the stop is asked for
    // (TAttachOptions.StopAfterAttach). Without it an attached program runs
    // on and no stop is reported, which is what DAP relies on.
    [Test] procedure SessionAttach_ReportsTheStopOnlyWhenAskedTo;
    // The scenario of the report (docs/TEST_CATALOG.md, "AN"): attached, the
    // program's four workers spin through one line; a breakpoint set there
    // stops one of them while the others' traps on it are queued, and
    // remove_all_breakpoints at that stop. Continued, the program runs on;
    // detached, it ends normally. The queued traps used to reach it as
    // breakpoints nobody planted: on x64 it died (exit code 1 or $C0000005),
    // 3 runs of 3.
    [Test] procedure Attach_BreakpointRemovedWhileOtherThreadsTrapOnIt_TheProgramRunsOn;
  end;

  // The collection lifecycle, complete (docs/PROFILER_COVERAGE_PLAN.md,
  // increment 8): a run that outlasts the call that started it, several
  // executables accumulated into one session, the reference that fixes the
  // total, pause / resume / clear / snapshot, archives, rename, delete, and
  // the comparison of two sessions.
  //
  // The fixture is three programs over four units (CoverageAccumA.dpr says
  // how): two "test programs" that share a unit and each link one the other
  // does not, and the "project under test", which links all of them plus a
  // unit neither test program links and is only ever read as a file.
  [TestFixture]
  TMcpCollectionLifecycleTests = class(TMcpCoverageFixtureBase)
  private
    procedure RunLongerThanTheWait(Is64: Boolean);
    procedure AccumulateTwoExecutables(Is64: Boolean);
    procedure ReferenceAddsExactlyTheUnlinkedUnit(Is64: Boolean);
    procedure ReferenceBeforeTheFirstRun(Is64: Boolean);
    procedure ReferenceHoldsAnonymousMethodBodies(Is64: Boolean);
    procedure PauseAndResume(Is64, StartPaused: Boolean);
    procedure ClearInTheMiddle(Is64: Boolean);
    procedure CountsInEveryQueryTool(Is64: Boolean);
    procedure CountsOverPauseClearSnapshot(Is64: Boolean);
  public
    // Coverage stage 2 (increment 11). CountingSample keeps its own counters:
    // profile_annotate_source and coverage_summary show the same numbers,
    // exact; the lines no cheap probe fits read "1+" and, with exactCounts,
    // their exact counts; a run appended to the session doubles every count.
    [Test] procedure Counts_AgreeWithTheProgramsOwnCounters_InTheQueryTools_ExactCountsAndAppendTo;
    // A pause leaves out what the counters gain meanwhile, a clear takes their
    // values as zero, a snapshot reads the counts so far: line by line, pass
    // by pass, at a breakpoint the loop stops at.
    [Test] procedure Counts_OverPauseResumeClearAndSnapshot_AreExactPassByPass;
    // A run longer than waitSeconds: profile_run answers `running` when its
    // wait is over, the results are readable meanwhile, and profile_wait sees
    // the run to its end -- the line behind the program's sleep reads 0 at
    // the first answer and 1+ at the second.
    [Test] procedure ProfileRun_LongerThanWaitSeconds_IsObservedToItsEndThroughProfileWait;
    // durationSeconds ends the collection and the program; keepRunning leaves
    // the program under the debugger.
    [Test] procedure ProfileRun_Duration_EndsTheCollection_AndTheProgramUnlessKeptRunning;
    // A stop during the run is the answer of the waiting call; the run goes on
    // once the debuggee is continued.
    [Test] procedure ProfileRun_AStopDuringTheRun_IsAnswered_AndTheRunGoesOn;
    // What profile_run and profile_wait refuse, each with its reason, and
    // nothing is started.
    [Test] procedure ProfileRunAndWait_RefusedRequests_SayWhy;

    // One deferred reply: a second wait-class call while one is pending is
    // refused by name, and the first one still gets its answer. (Until
    // 2026-11-28 the second call took the slot and the first never answered.)
    [Test] procedure SecondWaitingCall_IsRefused_AndTheFirstStillAnswers;
    // pause_execution is the exception: it is carried out, and the stop is the
    // answer of the call that was waiting.
    [Test] procedure Pause_WhileACallWaits_MakesThatCallAnswer;

    // Two executables that share units, accumulated into one session, the
    // second by another server process: a line both run reads 2+, each has
    // lines only it ran, and the session's total is the union.
    [Test] procedure TwoExecutables_AccumulateIntoOneSession_TheSecondFromAnotherServerProcess;
    // Two server processes collecting into one session AT THE SAME TIME: the
    // run that ends first leaves the session collecting, the last one makes
    // it ready, and nothing either of them recorded is lost.
    [Test] procedure TwoServers_CollectIntoOneSessionAtTheSameTime;
    // appendTo: an unknown session, and a name given with it.
    [Test] procedure AppendTo_RefusedRequests_StartNothing;
    // A run that is added to a session and cannot start does not fail the
    // session: its earlier results stand, and the run says what happened.
    [Test] procedure AppendTo_ARunThatCannotStart_LeavesTheSessionReady;

    // The same session without and with a reference: the total grows by
    // exactly the lines of the unit neither executable links, nothing else
    // moves, and the header names what the total is the total of.
    [Test] procedure Reference_TheTotalGrowsByExactlyTheLinesOfTheUnitNoProgramLinks;
    // A reference read before the first run fixes the scope: the test
    // program's own source is not measured.
    [Test] procedure Reference_BeforeTheFirstRun_FixesTheScopeOfTheRuns;
    // The `reference` field of a collection, and what a reference refuses.
    [Test] procedure Reference_OnTheCollection_AndRefusedRequests;
    // A reference scoped by a source root holds the bodies of anonymous
    // methods, which a collector measures outside every routine range on x64:
    // no line of the session is "found only in the measured modules".
    [Test] procedure Reference_HoldsTheLinesOutsideRoutineRanges_ThatTheCollectorMeasures;

    // profile_pause / profile_resume, and startPaused: lines that run while
    // paused read 0, and a line that ran while paused AND afterwards reads 1+
    // (its probe was written back at the resume).
    [Test] procedure PauseAndResume_LinesThatRunWhilePausedAreNotRecorded;
    // profile_clear: what ran before reads 0, what runs again reads 1+.
    [Test] procedure Clear_ForgetsWhatRan_AndMeasuresFromThenOn;
    // In a session with an earlier run, profile_clear forgets this run only.
    [Test] procedure Clear_InAnAccumulatedSession_KeepsTheEarlierRuns;
    // profile_snapshot writes the hits so far; another server process reads them.
    [Test] procedure Snapshot_WritesTheHitsSoFar_ForAnotherProcessToRead;
    // The control tools without a collection, and in the wrong state.
    [Test] procedure ControlTools_RefusedRequests_SayWhy;

    // profile_archive, profile_archives, an archive read through sessionId,
    // profile_rename_session, profile_delete_session and what each refuses.
    [Test] procedure Archive_Rename_Delete_OfStoredSessions;
    // coverage_diff: the table, pinned, and what it refuses.
    [Test] procedure CoverageDiff_ListsWhatRanInOneSessionOnly;
  end;

  // The sampling profiler through the MCP server (docs/PROFILER_COVERAGE_PLAN.md,
  // increment 13); the engine side is in SamplingTests.pas.
  [TestFixture]
  TMcpSamplingTests = class(TMcpCoverageFixtureBase)
  public
    // profile_run with mode "sampling" on SamplingSample -ratio, both
    // bitnesses, then every query tool on the session: the hotspots order the
    // two busy routines as their work, the tree, callers, callees, threads,
    // the annotated source, the report and the status agree with it, and a
    // coverage tool asked about it says which tools read it.
    [Test] procedure ProfileRun_Sampling_EveryQueryToolAnswersFromTheSession;
  end;

  // Routine timing through the MCP server (docs/PROFILER_COVERAGE_PLAN.md,
  // increment 14); the engine side is in TimingProfilerTests.pas.
  [TestFixture]
  TMcpTimingTests = class(TMcpCoverageFixtureBase)
  public
    // profile_run with mode "timing" on TimingSample -calls, both bitnesses:
    // profile_timings has the program's own call counts and the exception
    // leaves, the tree expands, the report and the status describe the run,
    // and a coverage or sampling tool asked about it says which tools read it.
    [Test] procedure ProfileRun_Timing_TheTimingToolsAnswerFromTheSession;
    // Increment 15 and the Win32 remainder: profile_run with mode "timing",
    // level "line" on TimingSample -lines, both bitnesses:
    // profile_annotate_source shows each line's hits (the program's own
    // counts), self and total; the status reports the level and the lines.
    // Control: the same tool on a session timed per routine says it holds no
    // time per line.
    [Test] procedure ProfileRun_TimingPerLine_AnnotateShowsHitsSelfAndTotal;
  end;

  // The project tools, from a .dproj alone: no VS Code, no delphi-devkit (the
  // server is pointed at a ddk.exe that does not exist). What reading,
  // configuring and building do in detail is in DelphiProjectTests.pas.
  [TestFixture]
  TMcpProjectToolsTests = class(TMcpCoverageFixtureBase)
  public
    // From a project nobody prepared to a stop inside it, both platforms:
    // describe, launch refused (not built), configure (preview, then apply),
    // build, launch, breakpoint, value. Then coverage of the same project.
    [Test] procedure FromAProjectAlone_ToAStopWithValues;
    // A build that outlasts the call: `running`, a second build refused, the
    // debugger tools still answered, build_wait gets the end; then cancel.
    [Test] procedure Build_InTheBackground_WaitAndCancel;
    [Test] procedure ProjectArgument_Refusals;
    // A path with DDK installed: DDK answers unless the call forces something,
    // an older DDK without the command is passed over, a .dpr alone is DDK's.
    [Test] procedure ProjectPath_WithDdkInstalled_WhoAnswers;
  end;

implementation

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.JSON, System.IOUtils,
  System.Generics.Collections, System.RegularExpressions, System.Diagnostics, System.Math,
  DebugSession, DebugSessionTypes, DebugTarget,
  DapClient, TestTempDirs, SymbolFileHold, PendingStepTests, DelphiInstallations, DelphiProjectTests;

const
  EVAL_MARKER = 'EVAL_BODY';
  EVAL_SOURCE = 'TestTargetCore.pas';
  // Data-breakpoint fixtures (shared with DataBp_SessionApi_* in
  // DebuggerTests\DebugSessionTests.pas; see docs/DATA_BREAKPOINTS_PLAN.md).
  DATABP_ARGS       = '-run-databp-step';
  DATABPTHREAD_ARGS = '-run-databp-thread';

type
  // Minimal JSON-RPC-over-stdio client for the MCP server under test.
  TMcpTestClient = class
  private
    FProc:    TProcessInformation;
    FInWrite: THandle;   // we write child's stdin
    FOutRead: THandle;   // we read child's stdout
    FNextId:  Integer;
    procedure WriteLine(const S: string);
    function  ReadLine(TimeoutMs: Cardinal): string;
  public
    // ExtraArgs is appended to the command line (e.g. '--ddk-exe "<path>"');
    // the working directory is the exe's own, whatever the arguments hold.
    constructor Start(const ExePath: string; const ExtraArgs: string = '');
    destructor Destroy; override;
    function Call(const Method: string; Params: TJSONObject): TJSONObject; // caller frees
    // Sends a request and returns its id WITHOUT waiting for the answer: for a
    // call the server answers later, while other calls go on. ReadReply reads
    // the answer of that id (and discards any other line that arrives first).
    function Send(const Method: string; Params: TJSONObject): Integer;
    function ReadReply(Id: Integer): TJSONObject; // caller frees
    // The same for a tool call: the id, then its text and whether it is an error.
    function SendTool(const Name: string; Args: TJSONObject): Integer;
    function ReadToolText(Id: Integer; out IsError: Boolean): string;
    procedure Notify(const Method: string; Params: TJSONObject);
    // Calls a tool and returns the parsed JSON of its text content (caller frees).
    function CallTool(const Name: string; Args: TJSONObject): TJSONValue;
    // Calls a tool and returns its text content as it is, and whether the
    // result is flagged as an error. For the tools that answer text tables.
    function CallToolText(const Name: string; Args: TJSONObject; out IsError: Boolean): string;
    // Closes the server's standard input: the end of the session, as a client
    // that goes away produces it.
    procedure CloseInput;
    // True when the server process ended by itself within the time.
    function WaitForExit(TimeoutMs: Cardinal): Boolean;
    // The server's process id.
    function ServerProcessId: DWORD;
  end;

function TMcpTestClient.ServerProcessId: DWORD;
begin
  Result := FProc.dwProcessId;
end;

constructor TMcpTestClient.Start(const ExePath: string; const ExtraArgs: string);
var
  Sec: TSecurityAttributes;
  ChildIn, ChildOut: THandle;
  SI: TStartupInfo;
begin
  inherited Create;
  FNextId := 1;
  Sec := Default(TSecurityAttributes);
  Sec.nLength := SizeOf(Sec);
  Sec.bInheritHandle := True;

  if not CreatePipe(ChildIn, FInWrite, @Sec, 0) then
    RaiseLastOSError;
  SetHandleInformation(FInWrite, HANDLE_FLAG_INHERIT, 0);
  if not CreatePipe(FOutRead, ChildOut, @Sec, 0) then
    RaiseLastOSError;
  SetHandleInformation(FOutRead, HANDLE_FLAG_INHERIT, 0);

  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESTDHANDLES;
  SI.hStdInput  := ChildIn;
  SI.hStdOutput := ChildOut;
  SI.hStdError  := ChildOut;

  var CommandLine := '"' + ExePath + '"';
  if ExtraArgs <> '' then
    CommandLine := CommandLine + ' ' + ExtraArgs;
  UniqueString(CommandLine);
  if not CreateProcess(nil, PChar(CommandLine), nil, nil, True,
       CREATE_NO_WINDOW, nil, PChar(ExtractFileDir(ExePath)), SI, FProc) then
    RaiseLastOSError;

  CloseHandle(ChildIn);
  CloseHandle(ChildOut);
end;

destructor TMcpTestClient.Destroy;
begin
  if FInWrite <> 0 then CloseHandle(FInWrite);
  if FOutRead <> 0 then CloseHandle(FOutRead);
  if FProc.hProcess <> 0 then begin
    TerminateProcess(FProc.hProcess, 0);
    // TerminateProcess only ASKS. Until the process is actually gone its image
    // section stays mapped, and the tests that run an isolated COPY of the MCP
    // exe from a scratch directory then cannot delete that directory -- which is
    // how ~90 copies of a 5.6 MB exe accumulated in TEMP. Waiting here is the
    // fix; the retry in TestTempDirs is only the backstop.
    WaitForSingleObject(FProc.hProcess, 5000);
    CloseHandle(FProc.hThread);
    CloseHandle(FProc.hProcess);
  end;
  inherited;
end;

procedure TMcpTestClient.WriteLine(const S: string);
begin
  var Bytes := TEncoding.UTF8.GetBytes(S + #10);
  var Written: DWORD;
  WriteFile(FInWrite, Bytes[0], Length(Bytes), Written, nil);
end;

function TMcpTestClient.ReadLine(TimeoutMs: Cardinal): string;
begin
  var Deadline := GetTickCount64 + TimeoutMs;
  var Bytes: TBytes := [];
  while True do begin
    var Avail: DWORD := 0;
    if not PeekNamedPipe(FOutRead, nil, 0, nil, @Avail, nil) then
      raise Exception.Create('MCP stdout pipe closed');
    if Avail = 0 then begin
      if GetTickCount64 > Deadline then
        raise Exception.Create('MCP read timeout');
      Sleep(2);
      Continue;
    end;
    var B: Byte;
    var Rd: DWORD;
    if not ReadFile(FOutRead, B, 1, Rd, nil) or (Rd = 0) then
      raise Exception.Create('MCP stdout read failed');
    if B = 10 then
      Break;
    if B = 13 then
      Continue;
    Bytes := Bytes + [B];
  end;
  Result := TEncoding.UTF8.GetString(Bytes);
end;

function TMcpTestClient.Call(const Method: string; Params: TJSONObject): TJSONObject;
begin
  Result := ReadReply(Send(Method, Params));
end;

function TMcpTestClient.SendTool(const Name: string; Args: TJSONObject): Integer;
begin
  var Params := TJSONObject.Create;
  Params.AddPair('name', Name);
  if Args <> nil then
    Params.AddPair('arguments', Args)
  else
    Params.AddPair('arguments', TJSONObject.Create);
  Result := Send('tools/call', Params);
end;

function TMcpTestClient.ReadToolText(Id: Integer; out IsError: Boolean): string;
begin
  var Resp := ReadReply(Id);
  try
    var ResultObj := Resp.GetValue('result') as TJSONObject;
    if ResultObj = nil then
      raise Exception.Create('tool call has no result: ' + Resp.ToJSON);
    var Content := ResultObj.GetValue('content') as TJSONArray;
    if (Content = nil) or (Content.Count = 0) then
      raise Exception.Create('tool result has no content');
    IsError := ResultObj.GetValue<Boolean>('isError', False);
    Result := (Content.Items[0] as TJSONObject).GetValue<string>('text', '');
  finally
    Resp.Free;
  end;
end;

function TMcpTestClient.Send(const Method: string; Params: TJSONObject): Integer;
begin
  var Id := FNextId;
  Inc(FNextId);
  var Req := TJSONObject.Create;
  try
    Req.AddPair('jsonrpc', '2.0');
    Req.AddPair('id', TJSONNumber.Create(Id));
    Req.AddPair('method', Method);
    if Params <> nil then
      Req.AddPair('params', Params)
    else
      Req.AddPair('params', TJSONObject.Create);
    WriteLine(Req.ToJSON);
  finally
    Req.Free;
  end;
  Result := Id;
end;

function TMcpTestClient.ReadReply(Id: Integer): TJSONObject;
begin
  // Read responses until the one with our id (skip any notifications).
  while True do begin
    var Line := ReadLine(60000);
    var V := TJSONObject.ParseJSONValue(Line);
    if not (V is TJSONObject) then begin
      V.Free;
      Continue;
    end;
    var Obj := TJSONObject(V);
    var IdV := Obj.GetValue('id');
    if (IdV is TJSONNumber) and (TJSONNumber(IdV).AsInt = Id) then
      Exit(Obj);
    Obj.Free;
  end;
end;

procedure TMcpTestClient.Notify(const Method: string; Params: TJSONObject);
begin
  var Req := TJSONObject.Create;
  try
    Req.AddPair('jsonrpc', '2.0');
    Req.AddPair('method', Method);
    if Params <> nil then
      Req.AddPair('params', Params);
    WriteLine(Req.ToJSON);
  finally
    Req.Free;
  end;
end;

function TMcpTestClient.CallTool(const Name: string; Args: TJSONObject): TJSONValue;
begin
  var Params := TJSONObject.Create;
  Params.AddPair('name', Name);
  if Args <> nil then
    Params.AddPair('arguments', Args)
  else
    Params.AddPair('arguments', TJSONObject.Create);
  var Resp := Call('tools/call', Params);
  try
    var ResultObj := Resp.GetValue('result') as TJSONObject;
    if ResultObj = nil then
      raise Exception.Create('tool call has no result: ' + Resp.ToJSON);
    var Content := ResultObj.GetValue('content') as TJSONArray;
    if (Content = nil) or (Content.Count = 0) then
      raise Exception.Create('tool result has no content');
    var Text := (Content.Items[0] as TJSONObject).GetValue<string>('text', '');
    Result := TJSONObject.ParseJSONValue(Text);
    if Result = nil then
      Result := TJSONString.Create(Text);  // non-JSON text (e.g. an error message)
  finally
    Resp.Free;
  end;
end;

function TMcpTestClient.CallToolText(const Name: string; Args: TJSONObject; out IsError: Boolean): string;
begin
  var Params := TJSONObject.Create;
  Params.AddPair('name', Name);
  if Args <> nil then
    Params.AddPair('arguments', Args)
  else
    Params.AddPair('arguments', TJSONObject.Create);
  var Resp := Call('tools/call', Params);
  try
    var ResultObj := Resp.GetValue('result') as TJSONObject;
    if ResultObj = nil then
      raise Exception.Create('tool call has no result: ' + Resp.ToJSON);
    var Content := ResultObj.GetValue('content') as TJSONArray;
    if (Content = nil) or (Content.Count = 0) then
      raise Exception.Create('tool result has no content');
    IsError := ResultObj.GetValue<Boolean>('isError', False);
    Result := (Content.Items[0] as TJSONObject).GetValue<string>('text', '');
  finally
    Resp.Free;
  end;
end;

procedure TMcpTestClient.CloseInput;
begin
  if FInWrite = 0 then
    Exit;
  CloseHandle(FInWrite);
  FInWrite := 0;
end;

function TMcpTestClient.WaitForExit(TimeoutMs: Cardinal): Boolean;
begin
  Result := WaitForSingleObject(FProc.hProcess, TimeoutMs) = WAIT_OBJECT_0;
end;

{ TMcpE2ETests }

function TMcpE2ETests.RepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function TMcpE2ETests.McpExe: string;
begin
  Result := RepoRoot + 'MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe';
end;

function TMcpE2ETests.TargetDir: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestTarget\';
end;

function TMcpE2ETests.TargetExe: string;
begin
  Result := TargetDir + 'Win64\Debug\TestTarget.exe';
end;

function TMcpE2ETests.TargetExe32: string;
begin
  Result := TargetDir + 'Win32\Debug\TestTarget.exe';
end;

function TMcpE2ETests.HostExe: string;
begin
  Result := RepoRoot + 'DebuggerTests\TestHost\Win64\Debug\TestHost.exe';
end;

// docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 1's own fixture -- a separate target
// on purpose (docs/TRAPS.md: adding scenarios to TestTarget shifts RSM import
// indices and marker ordering). mapFile/rsmFile are left to launch_debuggee's
// default (exe path with .map/.rsm), same as every other launch in this file.
const
  INSTR_SAMPLE_SOURCE = 'InstructionStepSample.dpr';

function InstrSampleExe(const RootDir, Bitness: string): string;
begin
  Result := RootDir + Bitness + '\Debug\InstructionStepSample.exe';
end;

function TMcpE2ETests.MarkerLine(const SourceBaseName, Marker: string): Integer;
var
  Lines: TStringList;
begin
  Result := 0;
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SourceBaseName);
    var Tag := '{BP:' + Marker + '}';
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains(Tag) then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
end;

procedure TMcpE2ETests.Initialize_And_ListTools;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    var Init := C.Call('initialize', nil);
    try
      Assert.IsNotNull(Init.GetValue('result'), 'initialize returned no result');
      var SrvInfo := (Init.GetValue('result') as TJSONObject).GetValue('serverInfo') as TJSONObject;
      Assert.IsNotNull(SrvInfo, 'no serverInfo');
    finally
      Init.Free;
    end;
    C.Notify('notifications/initialized', nil);

    var Tools := C.Call('tools/list', nil);
    try
      var Arr := (Tools.GetValue('result') as TJSONObject).GetValue('tools') as TJSONArray;
      Assert.IsTrue(Arr.Count >= 10, 'expected many tools, got ' + IntToStr(Arr.Count));
      var Names := '';
      for var T in Arr do
        Names := Names + (T as TJSONObject).GetValue<string>('name') + ' ';
      Assert.IsTrue(Names.Contains('launch_debuggee'), 'launch_debuggee missing');
      Assert.IsTrue(Names.Contains('continue_and_wait'), 'continue_and_wait missing');
      Assert.IsTrue(Names.Contains('attach_to_process'), 'attach_to_process missing');
    finally
      Tools.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ToolSchemas_EveryArrayProperty_DeclaresItems;

  procedure CheckProperties(const AToolName, APath: string; AProps: TJSONObject);
  begin
    if not Assigned(AProps) then
      Exit;
    for var Pair in AProps do begin
      var PropObj := Pair.JsonValue as TJSONObject;
      var PropPath := APath + Pair.JsonString.Value;
      if PropObj.GetValue<string>('type', '') <> 'array' then
        Continue;
      var Items := PropObj.GetValue('items') as TJSONObject;
      Assert.IsNotNull(Items, AToolName + ': array property "' + PropPath + '" has no "items"');
      Assert.IsTrue(Items.GetValue<string>('type', '') <> '',
        AToolName + ': "items" of "' + PropPath + '" has no "type"');
      CheckProperties(AToolName, PropPath + '[].', Items.GetValue('properties') as TJSONObject);
    end;
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    C.Notify('notifications/initialized', nil);

    var Tools := C.Call('tools/list', nil);
    try
      var Arr := (Tools.GetValue('result') as TJSONObject).GetValue('tools') as TJSONArray;
      Assert.IsTrue(Arr.Count > 0, 'no tools listed');
      for var T in Arr do begin
        var Tool := T as TJSONObject;
        var Schema := Tool.GetValue('inputSchema') as TJSONObject;
        Assert.IsNotNull(Schema, Tool.GetValue<string>('name') + ': no inputSchema');
        CheckProperties(Tool.GetValue<string>('name'), '', Schema.GetValue('properties') as TJSONObject);
      end;
    finally
      Tools.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ListProcesses_ReturnsEntries;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var V := C.CallTool('list_debuggable_processes', nil);
    try
      Assert.IsTrue(V is TJSONArray, 'expected a JSON array of processes');
      Assert.IsTrue(TJSONArray(V).Count > 0, 'no processes listed');
    finally
      V.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.Launch_Breakpoint_Continue_Snapshot;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found');

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    // launch (stops at entry)
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    // set breakpoint at EVAL_BODY
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    // continue and wait for the breakpoint stop
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.IsTrue(Snap is TJSONObject, 'snapshot not an object');
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'not stopped: ' + S.ToJSON);
      var Loc := S.GetValue('location') as TJSONObject;
      Assert.IsNotNull(Loc, 'no location in snapshot');
      Assert.AreEqual(EVAL_SOURCE, ExtractFileName(Loc.GetValue<string>('sourceFile', '')),
        'wrong source file');
      Assert.AreEqual(Line, Loc.GetValue<Integer>('line', -1), 'wrong line');
      var Locals := S.GetValue('locals') as TJSONArray;
      Assert.IsTrue((Locals <> nil) and (Locals.Count > 0), 'no locals in snapshot');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.Evaluate_AfterStop;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var EvalArgs := TJSONObject.Create;
    EvalArgs.AddPair('expression', 'W.FValue');
    var R := C.CallTool('evaluate_expression', EvalArgs);
    try
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('success', False), 'evaluate failed: ' + O.ToJSON);
      Assert.IsTrue(O.GetValue<string>('value', '').Contains('42'), 'W.FValue mismatch: ' + O.ToJSON);
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.LoadedModules_DescribeMainAndPackages;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var Mods := C.CallTool('get_loaded_modules', nil);
    try
      var Arr := Mods as TJSONArray;
      // The registry is fed by the LOAD_DLL debug events, so it is not just the
      // modules the debugger happened to load symbols for: every Windows
      // process maps ntdll, and a list of length 1 would mean the runtime
      // modules never reach it.
      Assert.IsTrue(Arr.Count >= 2,
        'only the main image was listed -- runtime modules are missing: ' + Arr.ToJSON);

      var MainCount := 0;
      var MainFormats := 0;
      for var I := 0 to Arr.Count - 1 do begin
        var O := Arr.Items[I] as TJSONObject;
        Assert.IsTrue(O.GetValue<string>('name', '') <> '',
          'a module has no name: ' + O.ToJSON);
        // Every entry must state its symbol position, main image included --
        // the exe being the one row with no answer was the defect this guards.
        Assert.IsTrue(O.GetValue<string>('symbols', '') <> '',
          'module ' + O.GetValue<string>('name', '') + ' has no symbol state: ' + O.ToJSON);
        var Formats := O.GetValue<TJSONArray>('formats');
        Assert.IsNotNull(Formats,
          'module ' + O.GetValue<string>('name', '') + ' has no formats list: ' + O.ToJSON);
        // "loaded" without a single registered format would be self-
        // contradictory: something must have supplied the symbols.
        if O.GetValue<string>('symbols', '') = 'loaded' then
          Assert.IsTrue(Formats.Count > 0,
            'module ' + O.GetValue<string>('name', '') +
            ' claims loaded symbols but lists no format: ' + O.ToJSON);
        if O.GetValue<Boolean>('isMain', False) then begin
          Inc(MainCount);
          MainFormats := Formats.Count;
          Assert.IsTrue(SameText(ExtractFileName(TargetExe), O.GetValue<string>('name', '')),
            'the main module is not the launched exe: ' + O.ToJSON);
        end;
      end;
      Assert.AreEqual(1, MainCount, 'exactly one module must be the main image: ' + Arr.ToJSON);
      // The fixture is built with debug info, so the exe must report at least
      // one provider; zero would mean the format list is never populated.
      Assert.IsTrue(MainFormats > 0,
        'the main image reports no debug-info format: ' + Arr.ToJSON);
    finally
      Mods.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// The point of the tool is that the names it returns are the ones
// set_breakpoint accepts. A list that omitted the very unit the fixture breaks
// in would still look plausible, so the assertion is specifically that the file
// used elsewhere in this suite is present -- and that it is reported in the
// lowercase spelling the rest of the surface uses.
procedure TMcpE2ETests.SourceFiles_ListTheFileSetBreakpointExpects;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var Groups := C.CallTool('get_source_files', nil);
    try
      var Arr := Groups as TJSONArray;
      Assert.IsTrue(Arr.Count >= 1, 'no module groups were returned: ' + Arr.ToJSON);

      var MainSeen := False;
      var FoundEvalSource := False;
      for var I := 0 to Arr.Count - 1 do begin
        var G := Arr.Items[I] as TJSONObject;
        Assert.IsTrue(G.GetValue<string>('module', '') <> '',
          'a group has no module name: ' + G.ToJSON);
        var Files := G.GetValue<TJSONArray>('files');
        Assert.IsNotNull(Files, 'group has no files array: ' + G.ToJSON);
        // A group that lists files must say which format listed them; the pair
        // is what lets a caller tell "none" from "cannot enumerate".
        if Files.Count > 0 then
          Assert.IsTrue(G.GetValue<string>('listedBy', '') <> '',
            'files were listed with no listedBy: ' + G.ToJSON);
        Assert.AreEqual(Files.Count, G.GetValue<Integer>('fileCount', -1),
          'fileCount disagrees with the files array: ' + G.ToJSON);

        if not G.GetValue<Boolean>('isMain', False) then
          Continue;
        MainSeen := True;
        for var J := 0 to Files.Count - 1 do begin
          var Name := (Files.Items[J] as TJSONObject).GetValue<string>('name', '');
          Assert.AreEqual(LowerCase(Name), Name,
            'source file names must be lowercase like every other surface: ' + Name);
          if SameText(Name, EVAL_SOURCE) then
            FoundEvalSource := True;
        end;
      end;

      Assert.IsTrue(MainSeen, 'the main image has no source group: ' + Arr.ToJSON);
      Assert.IsTrue(FoundEvalSource,
        Format('%s is missing from the main image source list, yet breakpoints bind in it: %s',
          [EVAL_SOURCE, Arr.ToJSON]));
    finally
      Groups.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.RawStackScan_HitsAreMarkedAsPositions;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    // The walked stack must stay clean: no tool other than the sweep may ever
    // hand an agent a rawStackHit.
    var Walked := C.CallTool('get_call_stack', nil);
    try
      var WArr := Walked as TJSONArray;
      for var I := 0 to WArr.Count - 1 do
        Assert.AreEqual('', (WArr.Items[I] as TJSONObject).GetValue<string>('kind', ''),
          'get_call_stack returned a marked hit: ' + WArr.ToJSON);
    finally
      Walked.Free;
    end;

    var Raw := C.CallTool('get_raw_stack_scan', nil);
    try
      var Arr := Raw as TJSONArray;
      Assert.IsTrue(Arr.Count > 0, 'raw sweep found nothing: ' + Arr.ToJSON);
      for var I := 0 to Arr.Count - 1 do begin
        var O := Arr.Items[I] as TJSONObject;
        // Both fields, on EVERY hit. `kind` alone would leave `proven` to be
        // inferred from its absence, and an agent reading a missing field as
        // false is exactly the failure this is guarding against.
        Assert.AreEqual('rawStackHit', O.GetValue<string>('kind', ''),
          'a sweep hit is not marked as one: ' + O.ToJSON);
        Assert.IsNotNull(O.FindValue('proven'),
          'a sweep hit does not say whether it was proven: ' + O.ToJSON);
      end;
      // Deliberately NOT asserted here: that some hit came back proven=true.
      // This fixture is x64, and the call-site proof needs an instruction-length
      // decoder the engine only has for x86 -- so on a 64-bit target every hit
      // is honestly proven=false. Measured, not assumed: the first version of
      // this test demanded a proven hit and failed for exactly that reason.
      // The proof itself is covered on x86 by
      // RawStackScan_FindsTheChainAndSaysItIsRaw.
    finally
      Raw.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ExpandVariable_ObjectFields;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    // get_locals -> find W and its expansion handle
    var Handle := '';
    var Locals := C.CallTool('get_locals', nil);
    try
      for var V in (Locals as TJSONArray) do begin
        var O := V as TJSONObject;
        if O.GetValue<string>('name', '') = 'W' then begin
          Assert.IsTrue(O.GetValue<Boolean>('expandable', False), 'W not expandable: ' + O.ToJSON);
          Handle := O.GetValue<string>('handle', '');
        end;
      end;
    finally
      Locals.Free;
    end;
    Assert.IsTrue(Handle <> '', 'no expansion handle for W');

    // expand_variable(handle) -> a property-bearing class expands into category
    // groups ('properties'/'event handlers'/'fields'); the backing fields live in
    // the 'fields' group. Descend it, then assert FName='hello', FValue=42.
    var ExpArgs := TJSONObject.Create;
    ExpArgs.AddPair('handle', Handle);
    var Children := C.CallTool('expand_variable', ExpArgs);
    try
      var Groups := Children as TJSONArray;
      var FieldsHandle := '';
      for var V in Groups do begin
        var O := V as TJSONObject;
        if O.GetValue<string>('name', '') = 'fields' then begin
          Assert.IsTrue(O.GetValue<Boolean>('group', False), 'fields row not marked group');
          FieldsHandle := O.GetValue<string>('handle', '');
        end;
      end;
      Assert.IsTrue(FieldsHandle <> '', 'no "fields" group in expansion: ' + Groups.ToJSON);

      var FArgs := TJSONObject.Create;
      FArgs.AddPair('handle', FieldsHandle);
      var FieldsResp := C.CallTool('expand_variable', FArgs);
      try
        var Fields := FieldsResp as TJSONArray;
        var FoundName := False;
        var FoundValue := False;
        for var V in Fields do begin
          var O := V as TJSONObject;
          if O.GetValue<string>('name', '') = 'FName' then
            FoundName := O.GetValue<string>('value', '').Contains('hello');
          if O.GetValue<string>('name', '') = 'FValue' then
            FoundValue := O.GetValue<string>('value', '').Contains('42');
        end;
        Assert.IsTrue(FoundName, 'FName=hello not found in fields: ' + Fields.ToJSON);
        Assert.IsTrue(FoundValue, 'FValue=42 not found in fields');
      finally
        FieldsResp.Free;
      end;
    finally
      Children.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

function McpExpand(C: TMcpTestClient; const Handle: string): TJSONValue;
begin
  var A := TJSONObject.Create;
  A.AddPair('handle', Handle);
  Result := C.CallTool('expand_variable', A);
end;

function McpFindRow(Arr: TJSONArray; const Name: string; out O: TJSONObject): Boolean;
begin
  Result := False;
  for var V in Arr do
    if (V as TJSONObject).GetValue<string>('name', '') = Name then begin
      O := V as TJSONObject;
      Exit(True);
    end;
end;

// An agent could see a variable's value but never its ADDRESS, so reaching
// read_memory / write_memory / set_data_breakpoint meant re-deriving one from
// the rendered text -- or not doing it at all. Every addressable row now says
// where it is, and for a reference type that is the PAYLOAD: the characters of
// a string, not the eight bytes of pointer holding them. The field case was
// wrong the longest, because the payload rule was applied where LOCALS are
// built and nowhere else.
procedure TMcpE2ETests.Locals_CarryTheirAddress_AndAFieldPointsAtItsPayload;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var Handle := '';
    var Locals := C.CallTool('get_locals', nil);
    try
      var Row: TJSONObject;
      Assert.IsTrue(McpFindRow(Locals as TJSONArray, 'W', Row), 'W not in get_locals');
      // W holds a TWidget: `address` is the INSTANCE -- what read_memory should
      // be pointed at -- and `storageAddress` is the slot holding the reference.
      // Two different things, both useful, so both are reported.
      Assert.IsTrue(Row.GetValue<string>('address', '') <> '',
        'a class local must carry its address: ' + Row.ToJSON);
      Assert.IsTrue(Row.GetValue<string>('storageAddress', '') <> '',
        'a reference-typed row must also say where the reference lives: ' + Row.ToJSON);
      Assert.IsTrue(Row.GetValue<Integer>('sizeBytes', 0) > 0,
        'a live object knows its InstanceSize: ' + Row.ToJSON);
      Handle := Row.GetValue<string>('handle', '');
    finally
      Locals.Free;
    end;
    Assert.IsTrue(Handle <> '', 'no expansion handle for W');

    var FieldAddress := '';
    var Groups := McpExpand(C, Handle);
    try
      var GroupRow: TJSONObject;
      Assert.IsTrue(McpFindRow(Groups as TJSONArray, 'fields', GroupRow),
        'no "fields" group: ' + Groups.ToJSON);
      var Fields := McpExpand(C, GroupRow.GetValue<string>('handle', ''));
      try
        var FieldRow: TJSONObject;
        Assert.IsTrue(McpFindRow(Fields as TJSONArray, 'FName', FieldRow),
          'FName not among the fields: ' + Fields.ToJSON);
        FieldAddress := FieldRow.GetValue<string>('address', '');
        Assert.IsTrue(FieldAddress <> '',
          'a string field must carry an address: ' + FieldRow.ToJSON);
        Assert.AreEqual(10, FieldRow.GetValue<Integer>('sizeBytes', 0),
          '''hello'' is 5 characters of 2 bytes each: ' + FieldRow.ToJSON);
      finally
        Fields.Free;
      end;
    finally
      Groups.Free;
    end;

    // The proof that it is the payload and not the slot: the bytes there ARE
    // the text. The slot would have held a pointer.
    var MemArgs := TJSONObject.Create;
    MemArgs.AddPair('address', FieldAddress);
    MemArgs.AddPair('count', TJSONNumber.Create(10));
    var Mem := C.CallTool('read_memory', MemArgs);
    try
      Assert.AreEqual('680065006C006C006F00',
        (Mem as TJSONObject).GetValue<string>('hex', '').ToUpper,
        'the bytes at a string field must be "hello" in UTF-16: ' + Mem.ToJSON);
    finally
      Mem.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Getter-backed property over MCP: W -> 'properties' group -> 'Score' deferred
// ('(expand to evaluate)') -> expand runs the getter (DoCalcScore = FValue*2 = 84).
procedure TMcpE2ETests.ExpandVariable_PropertyGetter;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var WHandle := '';
    var Locals := C.CallTool('get_locals', nil);
    try
      var WO: TJSONObject;
      Assert.IsTrue(McpFindRow(Locals as TJSONArray, 'W', WO), 'W local not found');
      WHandle := WO.GetValue<string>('handle', '');
    finally
      Locals.Free;
    end;
    Assert.IsTrue(WHandle <> '', 'no handle for W');

    var PropsHandle := '';
    var Groups := McpExpand(C, WHandle);
    try
      var GO: TJSONObject;
      Assert.IsTrue(McpFindRow(Groups as TJSONArray, 'properties', GO),
        'no properties group: ' + (Groups as TJSONArray).ToJSON);
      PropsHandle := GO.GetValue<string>('handle', '');
    finally
      Groups.Free;
    end;

    var ScoreHandle := '';
    var Props := McpExpand(C, PropsHandle);
    try
      var SO: TJSONObject;
      Assert.IsTrue(McpFindRow(Props as TJSONArray, 'Score', SO), 'Score property not found');
      Assert.AreEqual('(expand to evaluate)', SO.GetValue<string>('value', ''),
        'Score placeholder mismatch');
      ScoreHandle := SO.GetValue<string>('handle', '');
      Assert.IsTrue(ScoreHandle <> '', 'Score has no getter handle');
    finally
      Props.Free;
    end;

    var GetterRows := McpExpand(C, ScoreHandle);
    try
      var VO: TJSONObject;
      Assert.IsTrue(McpFindRow(GetterRows as TJSONArray, '(value)', VO),
        'getter did not yield a value leaf: ' + (GetterRows as TJSONArray).ToJSON);
      Assert.IsTrue(VO.GetValue<string>('value', '').Contains('84'),
        'Score getter value mismatch: ' + VO.GetValue<string>('value', ''));
    finally
      GetterRows.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ConditionalBreakpoint_Stops;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    BpArgs.AddPair('condition', 'W.FValue = 42');
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'conditional breakpoint did not stop: ' + S.ToJSON);
      Assert.AreEqual(Line, (S.GetValue('location') as TJSONObject).GetValue<Integer>('line', -1),
        'stopped at wrong line');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.Logpoint_EmitsToDebuggerOutput;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    BpArgs.AddPair('logMessage', 'wv={W.FValue}');
    C.CallTool('set_breakpoint', BpArgs).Free;

    // Logpoint does not stop; the target runs to exit.
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('exited', TJSONObject(Snap).GetValue<string>('state', ''),
        'logpoint should not stop; target should exit: ' + Snap.ToJSON);
    finally
      Snap.Free;
    end;

    var Logs := C.CallTool('get_debugger_output', nil);
    try
      var Joined := '';
      for var L in (Logs as TJSONArray) do
        Joined := Joined + (L as TJSONString).Value + '|';
      Assert.IsTrue(Joined.Contains('wv=42'), 'logpoint message not in debugger output: ' + Joined);
    finally
      Logs.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.Bpl_Breakpoint_Stops;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    // Launch the host that LoadPackage's TestSubject.bpl at runtime.
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', HostExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    // Breakpoint in a unit that lives ONLY inside the BPL.
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'did not stop in the BPL unit: ' + S.ToJSON);
      Assert.AreEqual(EVAL_SOURCE,
        ExtractFileName((S.GetValue('location') as TJSONObject).GetValue<string>('sourceFile', '')),
        'wrong source file (BPL)');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.SetBreakpointsPlural_Stops;
begin
  var EvalLine := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var CtorLine := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    // set_breakpoints (plural): two lines in one file at once.
    var Bps := TJSONArray.Create;
    var B1 := TJSONObject.Create;
    B1.AddPair('sourceFile', EVAL_SOURCE); B1.AddPair('line', TJSONNumber.Create(EvalLine));
    Bps.Add(B1);
    var B2 := TJSONObject.Create;
    B2.AddPair('sourceFile', EVAL_SOURCE); B2.AddPair('line', TJSONNumber.Create(CtorLine));
    Bps.Add(B2);
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('breakpoints', Bps);
    var BpResult := C.CallTool('set_breakpoints', BpArgs);
    try
      Assert.AreEqual(2, (BpResult as TJSONArray).Count, 'expected 2 breakpoints set');
    finally
      BpResult.Free;
    end;

    // continue -> stops at one of the two set lines
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'did not stop');
      var StopLine := (S.GetValue('location') as TJSONObject).GetValue<Integer>('line', -1);
      Assert.IsTrue((StopLine = EvalLine) or (StopLine = CtorLine),
        'stopped at an unexpected line: ' + IntToStr(StopLine));
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.LaunchFromConfig_Stops;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Prog := StringReplace(TargetExe, '\', '\\', [rfReplaceAll]);
  // JSONC: line + block comments, trailing commas, ${workspaceFolder}.
  var Content :=
    '{' + sLineBreak +
    '  // Delphi launch config (JSONC)' + sLineBreak +
    '  "version": "0.2.0",' + sLineBreak +
    '  "configurations": [' + sLineBreak +
    '    {' + sLineBreak +
    '      "name": "Debug TestTarget",' + sLineBreak +
    '      "type": "delphi-win64",' + sLineBreak +
    '      /* the target */' + sLineBreak +
    '      "program": "' + Prog + '",' + sLineBreak +
    '      "sourceRoot": "${workspaceFolder}",' + sLineBreak +
    '    },' + sLineBreak +
    '  ],' + sLineBreak +
    '}';
  // Pid-scoped: several RunTests workers may execute concurrently and a shared
  // fixed name would let one worker read another's half-written config.
  var CfgPath := TPath.Combine(TPath.GetTempPath,
    Format('mcp_test_launch_%d.json', [GetCurrentProcessId]));
  TFile.WriteAllText(CfgPath, Content);

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('configFile', CfgPath);
    LaunchArgs.AddPair('workspaceFolder', TargetDir);  // ${workspaceFolder} -> source root
    var LR := C.CallTool('launch_from_config', LaunchArgs);
    try
      // On success the tool returns an entry snapshot (a JSON object); an error
      // comes back as a plain-text message (a JSON string).
      Assert.IsTrue(LR is TJSONObject, 'launch_from_config errored: ' + LR.ToJSON);
    finally
      LR.Free;
    end;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'launch_from_config did not reach the breakpoint: ' + S.ToJSON);
      Assert.AreEqual(EVAL_SOURCE,
        ExtractFileName((S.GetValue('location') as TJSONObject).GetValue<string>('sourceFile', '')),
        'wrong source file');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.LaunchProject_ViaStubDdk_StopsAndCarriesWarnings;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var Scratch := TPath.Combine(TPath.GetTempPath, Format('mcp_ddk_%d', [GetCurrentProcessId]));
  TDirectory.CreateDirectory(Scratch);
  // What ddk.exe would say about TestTarget: forward slashes, snake_case, a
  // warning to carry, and the symbols next to the exe.
  var Slashed := StringReplace(TargetExe, '\', '/', [rfReplaceAll]);
  var Target :=
    '{ "project_id": 7, "project": "TestTarget", "kind": "program",' +
    '  "project_file": "' + StringReplace(TargetDir, '\', '/', [rfReplaceAll]) + 'TestTarget.dproj",' +
    '  "executable": "' + Slashed + '", "host_application": null,' +
    '  "platform": "Win64", "bitness": 64,' +
    '  "symbols": { "map": "' + ChangeFileExt(Slashed, '.map') + '", "rsm": "' + ChangeFileExt(Slashed, '.rsm') + '" },' +
    '  "source_root": "' + StringReplace(ExcludeTrailingPathDelimiter(TargetDir), '\', '/', [rfReplaceAll]) + '",' +
    '  "source_search_paths": [], "modules": [], "args": [],' +
    '  "warnings": ["fixture warning: carried into the reply"] }';
  var Fixture := TPath.Combine(Scratch, 'target.json');
  TFile.WriteAllText(Fixture, Target);
  var Stub := TPath.Combine(Scratch, 'ddk.cmd');
  TFile.WriteAllText(Stub, '@echo off' + sLineBreak + 'type "' + Fixture + '"' + sLineBreak);

  var C := TMcpTestClient.Start(McpExe, '--ddk-exe "' + Stub + '"');
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('project', 'TestTarget');
    var LR := C.CallTool('launch_project', LaunchArgs);
    try
      Assert.IsTrue(LR is TJSONObject, 'launch_project errored: ' + LR.ToJSON);
      var Reply := TJSONObject(LR);
      Assert.AreEqual('stopped', Reply.GetValue<string>('state', ''), 'expected the entry stop: ' + Reply.ToJSON);
      Assert.AreEqual('TestTarget', Reply.GetValue<string>('ddkProject', ''));
      Assert.AreEqual('program', Reply.GetValue<string>('ddkKind', ''));
      var Warnings := Reply.GetValue('ddkWarnings') as TJSONArray;
      Assert.IsNotNull(Warnings, 'ddkWarnings missing from the reply: ' + Reply.ToJSON);
      Assert.AreEqual(1, Warnings.Count);
      Assert.AreEqual('fixture warning: carried into the reply', Warnings.Items[0].Value);
    finally
      LR.Free;
    end;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'launch_project did not reach the breakpoint: ' + S.ToJSON);
      Assert.AreEqual(EVAL_SOURCE,
        ExtractFileName((S.GetValue('location') as TJSONObject).GetValue<string>('sourceFile', '')),
        'wrong source file');
      Assert.IsNull(S.GetValue('ddkWarnings'), 'the warnings belong to the launch reply only');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.LaunchProject_DdkErrors_VerbatimAndNotFoundNamesWhatToInstall;
begin
  var Scratch := TPath.Combine(TPath.GetTempPath, Format('mcp_ddk_err_%d', [GetCurrentProcessId]));
  TDirectory.CreateDirectory(Scratch);
  var Stub := TPath.Combine(Scratch, 'ddk.cmd');
  TFile.WriteAllText(Stub, '@echo off' + sLineBreak +
    'echo Error: No project matches "%~2". Use `list` to see available projects. 1>&2' + sLineBreak +
    'exit /b 1' + sLineBreak);

  var C := TMcpTestClient.Start(McpExe, '--ddk-exe "' + Stub + '"');
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('project', 'Nope');
    var LR := C.CallTool('launch_project', LaunchArgs);
    try
      Assert.IsTrue(LR is TJSONString, 'expected a tool error, got: ' + LR.ToJSON);
      Assert.AreEqual('Error: No project matches "Nope". Use `list` to see available projects.', LR.Value);
    finally
      LR.Free;
    end;

    // No project at all is refused before ddk is even asked.
    var Missing := C.CallTool('launch_project', TJSONObject.Create);
    try
      Assert.IsTrue(Missing is TJSONString);
      Assert.Contains(Missing.Value, '"project" is required');
    finally
      Missing.Free;
    end;
  finally
    C.Free;
  end;

  // A server pointed at a ddk that does not exist, with nothing else to find:
  // the error names what to install rather than failing to start a process.
  var SavedEnv := GetEnvironmentVariable('DDK_EXE');
  var SavedPath := GetEnvironmentVariable('PATH');
  var SavedProfile := GetEnvironmentVariable('USERPROFILE');
  try
    SetEnvironmentVariable('DDK_EXE', nil);
    SetEnvironmentVariable('PATH', PChar(Scratch));
    SetEnvironmentVariable('USERPROFILE', PChar(Scratch));
    var C2 := TMcpTestClient.Start(McpExe, '--ddk-exe "' + TPath.Combine(Scratch, 'absent.exe') + '"');
    try
      C2.Call('initialize', nil).Free;
      var LaunchArgs := TJSONObject.Create;
      LaunchArgs.AddPair('project', 'Anything');
      var LR := C2.CallTool('launch_project', LaunchArgs);
      try
        Assert.IsTrue(LR is TJSONString, 'expected a tool error, got: ' + LR.ToJSON);
        Assert.Contains(LR.Value, 'Snowcaloid.delphi-devkit');
        Assert.Contains(LR.Value, '--ddk-exe');
      finally
        LR.Free;
      end;
    finally
      C2.Free;
    end;
  finally
    if SavedEnv = '' then
      SetEnvironmentVariable('DDK_EXE', nil)
    else
      SetEnvironmentVariable('DDK_EXE', PChar(SavedEnv));
    SetEnvironmentVariable('PATH', PChar(SavedPath));
    SetEnvironmentVariable('USERPROFILE', PChar(SavedProfile));
  end;
end;

procedure TMcpE2ETests.StepIsolationRelease_ToolSwitchesTheSessionAndStatusShowsIt;

  function StatusAutoRelease(C: TMcpTestClient): Boolean;
  begin
    var S := C.CallTool('get_debug_session_status', nil);
    try
      var Iso := (S as TJSONObject).GetValue('stepIsolation') as TJSONObject;
      Assert.IsNotNull(Iso, 'no stepIsolation in the status: ' + S.ToJSON);
      Result := Iso.GetValue<Boolean>('autoRelease', not Result);
    finally
      S.Free;
    end;
  end;

  function RunToAndStepOver(C: TMcpTestClient; const Marker: string): Integer;
  begin
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', 'TestTargetCore.pas');
    BpArgs.AddPair('line', TJSONNumber.Create(MarkerLine('TestTargetCore.pas', Marker)));
    C.CallTool('set_breakpoint', BpArgs).Free;
    var At := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', (At as TJSONObject).GetValue<string>('state', ''), 'did not reach ' + Marker);
    finally
      At.Free;
    end;
    var Started := GetTickCount64;
    var After := C.CallTool('step_over', nil);
    try
      Assert.AreEqual('stopped', (After as TJSONObject).GetValue<string>('state', ''), 'step_over did not land: ' + After.ToJSON);
    finally
      After.Free;
    end;
    Result := Integer(GetTickCount64 - Started);
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    LaunchArgs.AddPair('args', '--run-step-wait-bounded');
    LaunchArgs.AddPair('stepIsolationReleaseMs', TJSONNumber.Create(300));
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var Off := TJSONObject.Create;
    Off.AddPair('enabled', TJSONBool.Create(False));
    var Reply := C.CallTool('set_step_isolation_release', Off);
    try
      Assert.IsTrue(Reply is TJSONObject, 'set_step_isolation_release errored: ' + Reply.ToJSON);
      Assert.IsFalse(TJSONObject(Reply).GetValue<Boolean>('autoRelease', True));
      Assert.IsTrue(TJSONObject(Reply).GetValue<string>('text', '').Contains('OFF'), Reply.ToJSON);
    finally
      Reply.Free;
    end;
    Assert.IsFalse(StatusAutoRelease(C), 'the status does not show the switch OFF');

    var Elapsed := RunToAndStepOver(C, 'STEPWAIT_CALL');
    Assert.IsTrue(Elapsed >= 1400, Format('OFF: the step landed after %d ms; the 1.5 s wait should have run out', [Elapsed]));

    var Onn := TJSONObject.Create;
    Onn.AddPair('enabled', TJSONBool.Create(True));
    C.CallTool('set_step_isolation_release', Onn).Free;
    Assert.IsTrue(StatusAutoRelease(C), 'the status does not show the switch ON');

    Elapsed := RunToAndStepOver(C, 'STEPWAIT_CALL2');
    Assert.IsTrue(Elapsed < 1400, Format('ON: the step took %d ms; the worker should have been released at 300 ms', [Elapsed]));

    var Missing := C.CallTool('set_step_isolation_release', TJSONObject.Create);
    try
      Assert.IsTrue(Missing is TJSONString, 'a call without "enabled" must be refused');
    finally
      Missing.Free;
    end;
    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Regression for the "A debug session is already active" lock-up: after a
// debuggee is terminated the server must accept a fresh launch instead of
// rejecting every subsequent start for the rest of its lifetime. Drives two full
// launch->breakpoint->stop cycles over one server, terminating between them.
procedure TMcpE2ETests.Relaunch_AfterTerminate_Succeeds;

  procedure RunOneCycle(C: TMcpTestClient; Line: Integer);
  begin
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        'cycle did not reach the breakpoint: ' + Snap.ToJSON);
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  Assert.IsTrue(Line > 0, 'marker not found');

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    RunOneCycle(C, Line);   // first debuggee, terminated at the end
    RunOneCycle(C, Line);   // second launch on the SAME server must be accepted
  finally
    C.Free;
  end;
end;

// F8 regression: evaluating an expression that yields an OBJECT must return an
// expansion handle (like get_locals does), so a watch on an object can be drilled
// into with expand_variable instead of being a dead end.
procedure TMcpE2ETests.Evaluate_Object_IsExpandable;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var Handle := '';
    var EvalArgs := TJSONObject.Create;
    EvalArgs.AddPair('expression', 'W');   // the TWidget object local
    var R := C.CallTool('evaluate_expression', EvalArgs);
    try
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('success', False), 'evaluate W failed: ' + O.ToJSON);
      Assert.IsTrue(O.GetValue<Boolean>('expandable', False),
        'an object result must be expandable: ' + O.ToJSON);
      Handle := O.GetValue<string>('handle', '');
      Assert.IsTrue(Handle <> '', 'an object result must carry an expansion handle: ' + O.ToJSON);
    finally
      R.Free;
    end;

    // The handle must drive expand_variable, yielding the object's members.
    var Children := McpExpand(C, Handle);
    try
      Assert.IsTrue(Children is TJSONArray, 'expand_variable did not return an array');
      Assert.IsTrue(TJSONArray(Children).Count > 0, 'object expansion returned no members');
    finally
      Children.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// F18 regression: get_locals and evaluate_expression must honour an explicit
// frameIndex so a caller can inspect a CALLER frame. On a real application the
// top frame after pause_execution sits inside ntdll, where get_locals returns []
// and even a global fails to evaluate, while the useful frame is several levels
// down -- without frame selection the MCP surface is unusable after a pause.
//
// Scenario: breakpoint at COMPUTE_BODY, inside TWidget.Compute (own locals
// Factor = FValue*2 = 84 and FName). In the monolithic exe its only caller is the
// TestTarget.dpr program main block, whose inline vars (TheWidget = 'hello'/42,
// TheStuff, Res) exist in no other frame. Both directions are asserted: the
// default frame must show Factor and NOT TheWidget, frameIndex 1 must show
// TheWidget and NOT Factor.
procedure TMcpE2ETests.Locals_FrameIndex_ReadsCallerFrame;

  function LocalsForFrame(C: TMcpTestClient; FrameIndex: Integer): TJSONArray;
  begin
    var Args: TJSONObject := nil;
    if FrameIndex <> 0 then begin
      Args := TJSONObject.Create;
      Args.AddPair('frameIndex', TJSONNumber.Create(FrameIndex));
    end;
    var V := C.CallTool('get_locals', Args);
    if not (V is TJSONArray) then begin
      var Text := V.ToJSON;
      V.Free;
      raise Exception.Create('get_locals did not return an array: ' + Text);
    end;
    Result := TJSONArray(V);
  end;

  function EvalInFrame(C: TMcpTestClient; const Expr: string; FrameIndex: Integer): TJSONObject;
  begin
    var Args := TJSONObject.Create;
    Args.AddPair('expression', Expr);
    if FrameIndex <> 0 then
      Args.AddPair('frameIndex', TJSONNumber.Create(FrameIndex));
    var V := C.CallTool('evaluate_expression', Args);
    if not (V is TJSONObject) then begin
      var Text := V.ToJSON;
      V.Free;
      raise Exception.Create('evaluate_expression did not return an object: ' + Text);
    end;
    Result := TJSONObject(V);
  end;

begin
  var Line := MarkerLine(EVAL_SOURCE, 'COMPUTE_BODY');
  Assert.IsTrue(Line > 0, 'COMPUTE_BODY marker not found');

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        'did not stop at COMPUTE_BODY: ' + Snap.ToJSON);
    finally
      Snap.Free;
    end;

    // Confirm WHICH frame is frame 1 before relying on it; its description is
    // quoted by every later assertion so a future failure is diagnosable.
    var Frame1Desc := '';
    var Stack := C.CallTool('get_call_stack', nil);
    try
      var Frames := Stack as TJSONArray;
      Assert.IsTrue(Frames.Count >= 2, 'need at least 2 frames: ' + Frames.ToJSON);
      var F0 := Frames.Items[0] as TJSONObject;
      var F1 := Frames.Items[1] as TJSONObject;
      Frame1Desc := 'frame1=' + F1.GetValue<string>('function', '(anonymous)') + ' @ ' +
        ExtractFileName(F1.GetValue<string>('sourceFile', '')) + ':' +
        IntToStr(F1.GetValue<Integer>('line', -1));
      Assert.IsTrue(F0.GetValue<string>('function', '').Contains('Compute'),
        'frame 0 is not TWidget.Compute: ' + Frames.ToJSON);
      Assert.AreEqual('TestTarget.dpr', ExtractFileName(F1.GetValue<string>('sourceFile', '')),
        'frame 1 is not the program main block that calls Compute: ' + Frames.ToJSON);
    finally
      Stack.Free;
    end;

    // Direction 1: no frameIndex -> the CALLEE's own locals.
    var TopLocals := LocalsForFrame(C, 0);
    try
      var Row: TJSONObject := nil;
      Assert.IsTrue(McpFindRow(TopLocals, 'Factor', Row),
        'callee local Factor missing from the default frame: ' + TopLocals.ToJSON);
      Assert.IsTrue(Row.GetValue<string>('value', '').Contains('84'),
        'Factor should be 84 inside TWidget.Compute: ' + Row.ToJSON);
      Assert.IsFalse(McpFindRow(TopLocals, 'TheWidget', Row),
        'the default frame must not expose the caller local TheWidget (' + Frame1Desc +
        '): ' + TopLocals.ToJSON);
    finally
      TopLocals.Free;
    end;

    // Direction 2: frameIndex 1 -> the CALLER's locals instead.
    var CallerLocals := LocalsForFrame(C, 1);
    try
      var Row: TJSONObject := nil;
      Assert.IsTrue(McpFindRow(CallerLocals, 'TheWidget', Row),
        'caller local TheWidget missing at frameIndex 1 (' + Frame1Desc + '): ' +
        CallerLocals.ToJSON);
      Assert.IsFalse(McpFindRow(CallerLocals, 'Factor', Row),
        'frameIndex 1 still shows the callee local Factor (' + Frame1Desc + '): ' +
        CallerLocals.ToJSON);
    finally
      CallerLocals.Free;
    end;

    // evaluate_expression follows the same frame selection.
    var TopEval := EvalInFrame(C, 'Factor', 0);
    try
      Assert.IsTrue(TopEval.GetValue<Boolean>('success', False),
        'evaluating the callee local Factor in the default frame failed: ' + TopEval.ToJSON);
      Assert.IsTrue(TopEval.GetValue<string>('value', '').Contains('84'),
        'Factor mismatch in the default frame: ' + TopEval.ToJSON);
    finally
      TopEval.Free;
    end;

    var CallerEval := EvalInFrame(C, 'TheWidget.Name', 1);
    try
      Assert.IsTrue(CallerEval.GetValue<Boolean>('success', False),
        'evaluating the caller local TheWidget.Name at frameIndex 1 failed (' +
        Frame1Desc + '): ' + CallerEval.ToJSON);
      Assert.IsTrue(CallerEval.GetValue<string>('value', '').Contains('hello'),
        'TheWidget.Name mismatch at frameIndex 1 (' + Frame1Desc + '): ' + CallerEval.ToJSON);
    finally
      CallerEval.Free;
    end;

    // The very same expression must NOT resolve to the caller's value without
    // frameIndex -- otherwise the frame selection above proves nothing.
    var LeakEval := EvalInFrame(C, 'TheWidget.Name', 0);
    try
      var LeakedValue := LeakEval.GetValue<Boolean>('success', False) and
        LeakEval.GetValue<string>('value', '').Contains('hello');
      Assert.IsFalse(LeakedValue,
        'TheWidget.Name resolved in the default (callee) frame, so frameIndex is not what ' +
        'selected the caller (' + Frame1Desc + '): ' + LeakEval.ToJSON);
    finally
      LeakEval.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// The worker thread scenario: GDataBpThreadWatched is written by a thread that
// was already alive (spinning) when the watchpoint is armed, proving arm-time
// per-thread replication reaches the MCP surface. Also the negative control for
// McpJson.ReasonName: with srDataBreakpoint left unhandled there, stopReason
// comes back "unknown" instead of "dataBreakpoint" and this test fails on that
// assertion alone.
procedure TMcpE2ETests.DataBreakpoint_StopsWithAddressThreadOldNew;
begin
  var ReadyLine := MarkerLine(EVAL_SOURCE, 'DATABPTHREAD_READY');
  Assert.IsTrue(ReadyLine > 0, 'DATABPTHREAD_READY marker not found');

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    LaunchArgs.AddPair('args', DATABPTHREAD_ARGS);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(ReadyLine));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var MainTid := -1;
    var Snap1 := C.CallTool('continue_and_wait', nil);
    try
      var S1 := TJSONObject(Snap1);
      Assert.AreEqual('stopped', S1.GetValue<string>('state', ''),
        'did not stop at DATABPTHREAD_READY: ' + S1.ToJSON);
      MainTid := S1.GetValue<Integer>('thread', -1);
    finally
      Snap1.Free;
    end;

    var DbpArgs := TJSONObject.Create;
    DbpArgs.AddPair('expression', 'GDataBpThreadWatched');
    DbpArgs.AddPair('size', TJSONNumber.Create(4));
    DbpArgs.AddPair('access', 'write');
    var Armed := C.CallTool('set_data_breakpoint', DbpArgs);
    try
      Assert.IsTrue(Armed is TJSONObject, 'set_data_breakpoint errored: ' + Armed.ToJSON);
      var A := TJSONObject(Armed);
      Assert.IsTrue(A.GetValue<Boolean>('verified', False),
        'watchpoint refused: ' + A.GetValue<string>('message', ''));
      Assert.IsTrue(A.GetValue<string>('address', '') <> '', 'no resolved address in the result');
      Assert.IsTrue(A.GetValue<Integer>('slot', -1) >= 0, 'a verified watchpoint must carry a real slot');
      Assert.AreEqual('write', A.GetValue<string>('access', ''), 'access mismatch');
    finally
      Armed.Free;
    end;

    var Snap2 := C.CallTool('continue_and_wait', nil);
    try
      var S2 := TJSONObject(Snap2);
      Assert.AreEqual('stopped', S2.GetValue<string>('state', ''),
        'the target never stopped on the watchpoint: ' + S2.ToJSON);
      Assert.AreEqual('dataBreakpoint', S2.GetValue<string>('stopReason', ''),
        'stopReason should name the data-breakpoint stop: ' + S2.ToJSON);
      var FiringTid := S2.GetValue<Integer>('thread', -1);
      Assert.AreNotEqual(MainTid, FiringTid,
        'the stop was attributed to the MAIN thread, not the worker that wrote it');
      var Desc := S2.GetValue<string>('dataBreakpointDescription', '');
      Assert.IsTrue(Desc.Contains('GDataBpThreadWatched'),
        'description does not name the watched expression: ' + Desc);
      Assert.IsTrue(Desc.Contains('-> $1'), 'description does not show the write (-> 1): ' + Desc);
      Assert.IsTrue(Desc.Contains(IntToStr(FiringTid)),
        'description does not name the firing thread: ' + Desc);
    finally
      Snap2.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// access="readWrite" is the only way to also catch reads, and there is no
// read-only hardware watchpoint on x86/x64 -- it must arm (this is a real,
// useful watchpoint) but say plainly that it also fires on writes.
procedure TMcpE2ETests.DataBreakpoint_ReadWriteAccessCarriesCaveat;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var DbpArgs := TJSONObject.Create;
    DbpArgs.AddPair('expression', 'GDataBpWatched');
    DbpArgs.AddPair('size', TJSONNumber.Create(4));
    DbpArgs.AddPair('access', 'readWrite');
    var R := C.CallTool('set_data_breakpoint', DbpArgs);
    try
      Assert.IsTrue(R is TJSONObject, 'set_data_breakpoint errored: ' + R.ToJSON);
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('verified', False),
        'a readWrite watchpoint on a resolvable global must arm: ' + O.GetValue<string>('message', ''));
      Assert.AreEqual('readWrite', O.GetValue<string>('access', ''), 'access mismatch');
      var Msg := O.GetValue<string>('message', '');
      Assert.IsTrue(Msg.ToLower.Contains('write'),
        'a readWrite watchpoint must say it ALSO fires on writes: ' + Msg);
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// access="read" has no hardware equivalent and must be refused OUTRIGHT --
// never silently downgraded to readWrite, which would let a caller believe it
// asked for (and got) something that filtered out writes.
procedure TMcpE2ETests.DataBreakpoint_ReadAccessRefusedExplicitly;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var DbpArgs := TJSONObject.Create;
    DbpArgs.AddPair('expression', 'GDataBpWatched');
    DbpArgs.AddPair('size', TJSONNumber.Create(4));
    DbpArgs.AddPair('access', 'read');
    var R := C.CallTool('set_data_breakpoint', DbpArgs);
    try
      Assert.IsTrue(R is TJSONString,
        'access="read" should be refused as a tool error, never silently accepted: ' + R.ToJSON);
      var Msg := (R as TJSONString).Value;
      Assert.IsTrue(Msg.ToLower.Contains('read-only') or Msg.ToLower.Contains('hardware equivalent'),
        'the refusal does not explain WHY "read" is rejected: ' + Msg);
    finally
      R.Free;
    end;

    // A refused request must not create any tracked entry.
    var Listed := C.CallTool('list_data_breakpoints', nil);
    try
      Assert.AreEqual(0, (Listed as TJSONArray).Count,
        'a refused access="read" request must not create an entry: ' + Listed.ToJSON);
    finally
      Listed.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// A local is a real symbol, but watching its address past the frame's
// lifetime is nonsense -- refused BY NAME (increment 6's dataBreakpointInfo
// is what will eventually support it), never treated as a stale address.
procedure TMcpE2ETests.DataBreakpoint_LocalRefusedWithReason;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var DbpArgs := TJSONObject.Create;
    DbpArgs.AddPair('expression', 'W');   // the TWidget local at EVAL_BODY
    DbpArgs.AddPair('size', TJSONNumber.Create(8));
    DbpArgs.AddPair('access', 'write');
    var R := C.CallTool('set_data_breakpoint', DbpArgs);
    try
      Assert.IsTrue(R is TJSONObject,
        'a local is a per-item refusal (Verified=False), not a tool-level error: ' + R.ToJSON);
      var O := TJSONObject(R);
      Assert.IsFalse(O.GetValue<Boolean>('verified', True), 'a local must be refused, not armed');
      var Msg := O.GetValue<string>('message', '');
      Assert.IsTrue(Msg.ToLower.Contains('local'),
        'refusal reason does not say WHY (local lifetime): ' + Msg);
      Assert.AreEqual(-1, O.GetValue<Integer>('slot', -99), 'a refused request must not report a real slot');
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Five distinct 4-byte globals, four hardware slots: exhaustion must be
// reported for the 5th with a message naming what already holds the slots
// (the engine's own refusal text, not a generic MCP failure), and the first
// four must still work.
procedure TMcpE2ETests.DataBreakpoint_SlotExhaustion_RefusesFifthWithEngineMessage;
const
  Globals: array[0..4] of string = (
    'GDataBpWatched', 'GDataBpOther', 'GCounter', 'GDataBpThreadWatched', 'GDataBpThreadLate');
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    for var I := 0 to 3 do begin
      var DbpArgs := TJSONObject.Create;
      DbpArgs.AddPair('expression', Globals[I]);
      DbpArgs.AddPair('size', TJSONNumber.Create(4));
      DbpArgs.AddPair('access', 'write');
      var R := C.CallTool('set_data_breakpoint', DbpArgs);
      try
        Assert.IsTrue(R is TJSONObject, Format('spec %d (%s) errored: %s', [I, Globals[I], R.ToJSON]));
        Assert.IsTrue(TJSONObject(R).GetValue<Boolean>('verified', False),
          Format('spec %d (%s) should have armed: %s',
            [I, Globals[I], TJSONObject(R).GetValue<string>('message', '')]));
      finally
        R.Free;
      end;
    end;

    var LastArgs := TJSONObject.Create;
    LastArgs.AddPair('expression', Globals[4]);
    LastArgs.AddPair('size', TJSONNumber.Create(4));
    LastArgs.AddPair('access', 'write');
    var Fifth := C.CallTool('set_data_breakpoint', LastArgs);
    try
      Assert.IsTrue(Fifth is TJSONObject, 'the fifth spec should be a per-item refusal, not a tool error: ' + Fifth.ToJSON);
      var O := TJSONObject(Fifth);
      Assert.IsFalse(O.GetValue<Boolean>('verified', True), 'the fifth watchpoint should have been refused');
      var Msg := O.GetValue<string>('message', '');
      Assert.IsTrue(Msg.ToLower.Contains('slots are in use'),
        'exhaustion refusal does not name what holds the slots: ' + Msg);
      Assert.AreEqual(-1, O.GetValue<Integer>('slot', -99), 'a refused request must not report a real slot');
    finally
      Fifth.Free;
    end;

    var Listed := C.CallTool('list_data_breakpoints', nil);
    try
      Assert.AreEqual(5, (Listed as TJSONArray).Count,
        'expected all 5 tracked (4 armed + 1 refused), not silently dropped: ' + Listed.ToJSON);
    finally
      Listed.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.DataBreakpoint_OnAVarParameter_WatchesTheCallersVariable;
const
  VAR_SOURCE = 'ParameterSample.dpr';

  function Arm(C: TMcpTestClient; const Expression: string): TJSONObject;
  begin
    var Request := TJSONObject.Create;
    Request.AddPair('expression', Expression);
    Request.AddPair('size', TJSONNumber.Create(4));
    Request.AddPair('access', 'write');
    Result := C.CallTool('set_data_breakpoint', Request) as TJSONObject;
  end;

  function Evaluated(C: TMcpTestClient; const Expression: string): TJSONObject;
  begin
    var Request := TJSONObject.Create;
    Request.AddPair('expression', Expression);
    Result := C.CallTool('evaluate_expression', Request) as TJSONObject;
  end;

begin
  for var Bitness in ['Win32', 'Win64'] do begin
    var C := TMcpTestClient.Start(McpExe);
    try
      C.Call('initialize', nil).Free;
      var LaunchArgs := TJSONObject.Create;
      LaunchArgs.AddPair('program', TargetDir + Bitness + '\Debug\ParameterSample.exe');
      LaunchArgs.AddPair('sourceRoot', TargetDir);
      LaunchArgs.AddPair('args', '-var');
      C.CallTool('launch_debuggee', LaunchArgs).Free;
      var BpArgs := TJSONObject.Create;
      BpArgs.AddPair('sourceFile', VAR_SOURCE);
      BpArgs.AddPair('line', TJSONNumber.Create(MarkerLine(VAR_SOURCE, 'VAR_ARM')));
      C.CallTool('set_breakpoint', BpArgs).Free;
      C.CallTool('continue_and_wait', nil).Free;

      var Variable  := Evaluated(C, 'GInteger');
      var Parameter := Evaluated(C, 'Counter');
      try
        Assert.AreEqual(Variable.GetValue<string>('address', 'none'), Parameter.GetValue<string>('address', ''),
          Bitness + ': ' + Parameter.ToJSON);
        Assert.AreEqual(4, Parameter.GetValue<Integer>('sizeBytes', 0), Bitness + ': ' + Parameter.ToJSON);
      finally
        Variable.Free;
        Parameter.Free;
      end;

      var Bare := Arm(C, 'Counter');
      try
        Assert.IsFalse(Bare.GetValue<Boolean>('verified', True), Bitness + ': ' + Bare.ToJSON);
        Assert.IsTrue(Bare.GetValue<string>('message', '').ToLower.Contains('local'), Bitness + ': ' + Bare.ToJSON);
      finally
        Bare.Free;
      end;
      var Armed := Arm(C, '@Counter');
      try
        Assert.IsTrue(Armed.GetValue<Boolean>('verified', False), Bitness + ': ' + Armed.ToJSON);
        Assert.AreEqual('@Counter', Armed.GetValue<string>('expression', ''), Bitness + ': ' + Armed.ToJSON);
      finally
        Armed.Free;
      end;
      for var Written in ['$29 -> $2A', '$2A -> $32'] do begin
        var Stop := C.CallTool('continue_and_wait', nil) as TJSONObject;
        try
          Assert.AreEqual('dataBreakpoint', Stop.GetValue<string>('stopReason', ''), Bitness + ': ' + Written);
          Assert.IsTrue(Stop.GetValue<string>('dataBreakpointDescription', '').Contains(Written), Bitness + ': ' + Stop.ToJSON);
        finally
          Stop.Free;
        end;
      end;
      C.CallTool('terminate_debuggee', nil).Free;
    finally
      C.Free;
    end;
  end;
end;

// remove_data_breakpoint must genuinely clear the hardware slot, not just
// forget about it: after removal the target must run PAST the write it used
// to stop on.
procedure TMcpE2ETests.DataBreakpoint_ListAndRemove_ClearsHardwareSlotForReal;
begin
  var ReadyLine := MarkerLine(EVAL_SOURCE, 'DATABP_READY');
  var DoneLine  := MarkerLine(EVAL_SOURCE, 'DATABP_DONE');
  Assert.IsTrue((ReadyLine > 0) and (DoneLine > 0),
    'DATABP_READY / DATABP_DONE markers not found');

  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    LaunchArgs.AddPair('args', DATABP_ARGS);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var Bps := TJSONArray.Create;
    var B1 := TJSONObject.Create;
    B1.AddPair('sourceFile', EVAL_SOURCE); B1.AddPair('line', TJSONNumber.Create(ReadyLine));
    Bps.Add(B1);
    var B2 := TJSONObject.Create;
    B2.AddPair('sourceFile', EVAL_SOURCE); B2.AddPair('line', TJSONNumber.Create(DoneLine));
    Bps.Add(B2);
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('breakpoints', Bps);
    C.CallTool('set_breakpoints', BpArgs).Free;

    var Snap1 := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap1).GetValue<string>('state', ''),
        'did not stop at DATABP_READY: ' + Snap1.ToJSON);
    finally
      Snap1.Free;
    end;

    var DbpArgs := TJSONObject.Create;
    DbpArgs.AddPair('expression', 'GDataBpWatched');
    DbpArgs.AddPair('size', TJSONNumber.Create(4));
    DbpArgs.AddPair('access', 'write');
    var WpId := '';
    var Armed := C.CallTool('set_data_breakpoint', DbpArgs);
    try
      Assert.IsTrue(TJSONObject(Armed).GetValue<Boolean>('verified', False),
        'setup: watchpoint should have armed: ' + Armed.ToJSON);
      WpId := TJSONObject(Armed).GetValue<string>('id', '');
      Assert.IsTrue(WpId <> '', 'no id returned for the armed watchpoint');
    finally
      Armed.Free;
    end;

    var Listed1 := C.CallTool('list_data_breakpoints', nil);
    try
      Assert.AreEqual(1, (Listed1 as TJSONArray).Count, 'expected exactly one tracked watchpoint');
    finally
      Listed1.Free;
    end;

    var RemArgs := TJSONObject.Create;
    RemArgs.AddPair('id', WpId);
    var Remaining := C.CallTool('remove_data_breakpoint', RemArgs);
    try
      Assert.AreEqual(0, (Remaining as TJSONArray).Count,
        'remove_data_breakpoint left an entry behind: ' + Remaining.ToJSON);
    finally
      Remaining.Free;
    end;

    var Listed2 := C.CallTool('list_data_breakpoints', nil);
    try
      Assert.AreEqual(0, (Listed2 as TJSONArray).Count,
        'list_data_breakpoints disagrees with the removal: ' + Listed2.ToJSON);
    finally
      Listed2.Free;
    end;

    var Snap2 := C.CallTool('continue_and_wait', nil);
    try
      var S2 := TJSONObject(Snap2);
      Assert.AreEqual('stopped', S2.GetValue<string>('state', ''),
        'did not reach DATABP_DONE: ' + S2.ToJSON);
      Assert.AreNotEqual('dataBreakpoint', S2.GetValue<string>('stopReason', ''),
        'the removed watchpoint still fired -- the hardware slot was left armed: ' + S2.ToJSON);
      var Loc := S2.GetValue('location') as TJSONObject;
      Assert.AreEqual(DoneLine, Loc.GetValue<Integer>('line', -1), 'stopped at the wrong line');
    finally
      Snap2.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// docs/DISASSEMBLY_PLAN.md increment 4: MCP `disassemble`.

function ParseHexAddr(const S: string): UInt64;
var
  T: string;
begin
  T := S;
  if T.StartsWith('0x', True) then
    T := '$' + T.Substring(2);
  Result := StrToUInt64(T);
end;

// The stop address a real breakpoint hit is fed straight back into
// `disassemble` -- proving the "no re-parsing of display text" claim: the
// SAME "0x..." string already sitting in the snapshot's top frame is used
// as the request, unmodified.
procedure TMcpE2ETests.Disassemble_Forward_ReturnsDecodedInstructionsAtStopAddress;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var StopAddr := '';
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'not stopped: ' + S.ToJSON);
      var Frames := S.GetValue('frames') as TJSONArray;
      Assert.IsTrue((Frames <> nil) and (Frames.Count > 0), 'no frames in snapshot: ' + S.ToJSON);
      StopAddr := (Frames.Items[0] as TJSONObject).GetValue<string>('address', '');
      Assert.IsTrue(StopAddr <> '', 'top frame carries no "address" field: ' + S.ToJSON);
    finally
      Snap.Free;
    end;

    var DisArgs := TJSONObject.Create;
    DisArgs.AddPair('address', StopAddr);
    DisArgs.AddPair('count', TJSONNumber.Create(5));
    var R := C.CallTool('disassemble', DisArgs);
    try
      Assert.IsTrue(R is TJSONObject, 'disassemble did not return an object: ' + R.ToJSON);
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('available', False),
        'Zydis reported unavailable (is ThirdParty\Zydis\bin\x64\Zydis.dll present?): ' + O.ToJSON);
      Assert.AreEqual('x64', O.GetValue<string>('machineMode', ''), 'wrong machine mode: ' + O.ToJSON);
      Assert.AreEqual(StopAddr, O.GetValue<string>('address', ''), 'echoed address does not match the request');
      var Insns := O.GetValue('instructions') as TJSONArray;
      Assert.IsTrue((Insns <> nil) and (Insns.Count = 5),
        'expected exactly 5 decoded instructions: ' + O.ToJSON);
      var First := Insns.Items[0] as TJSONObject;
      Assert.AreEqual(StopAddr, First.GetValue<string>('address', ''),
        'the first instruction must start EXACTLY at the requested address');
      Assert.IsTrue(First.GetValue<string>('bytes', '') <> '', 'first instruction has no bytes');
      Assert.IsTrue(First.GetValue<string>('text', '') <> '', 'first instruction has no text');
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// frameIndex/threadId is a convenience over the SAME address form -- reuses
// the existing get_locals/get_variable/evaluate_expression frame-selection
// convention rather than a separate opaque "frameId".
procedure TMcpE2ETests.Disassemble_ViaFrameIndex_MatchesAddressForm;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var ByFrame := C.CallTool('disassemble', nil);   // no address -> frameIndex 0 / threadId 0
    var ByAddr: TJSONValue := nil;
    try
      var OFrame := TJSONObject(ByFrame);
      var Addr := OFrame.GetValue<string>('address', '');
      Assert.IsTrue(Addr <> '', 'disassemble via frameIndex resolved no address: ' + OFrame.ToJSON);

      var DisArgs := TJSONObject.Create;
      DisArgs.AddPair('address', Addr);
      ByAddr := C.CallTool('disassemble', DisArgs);
      var OAddr := TJSONObject(ByAddr);

      Assert.AreEqual(Addr, OAddr.GetValue<string>('address', ''), 'address-form echoed a different address');
      var InsnsFrame := OFrame.GetValue('instructions') as TJSONArray;
      var InsnsAddr := OAddr.GetValue('instructions') as TJSONArray;
      Assert.AreEqual(InsnsFrame.Count, InsnsAddr.Count, 'instruction counts differ between the two forms');
      Assert.AreEqual(
        (InsnsFrame.Items[0] as TJSONObject).GetValue<string>('text', ''),
        (InsnsAddr.Items[0] as TJSONObject).GetValue<string>('text', ''),
        'the two forms decoded a different first instruction');
    finally
      ByFrame.Free;
      ByAddr.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// The "before" success path, end to end through the MCP tool (not just the
// DisassembleBackward unit tested directly in DisassemblerTests.pas): the
// ordinary EVAL_BODY stop sits past its routine's prologue, so a PROVEN
// earlier boundary exists and decoding forward from it must land exactly on
// the stop address.
procedure TMcpE2ETests.Disassemble_Before_ReturnsProvenPrecedingInstructions;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var DisArgs := TJSONObject.Create;
    DisArgs.AddPair('count', TJSONNumber.Create(1));
    DisArgs.AddPair('before', TJSONNumber.Create(2));
    var R := C.CallTool('disassemble', DisArgs);
    try
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('available', False), 'Zydis unavailable: ' + O.ToJSON);
      var StopAddr := O.GetValue<string>('address', '');

      var Before := O.GetValue('before') as TJSONObject;
      Assert.IsNotNull(Before, '"before" missing from the result: ' + O.ToJSON);
      Assert.AreEqual(2, Before.GetValue<Integer>('requested', -1));
      Assert.IsFalse(Before.GetValue<Boolean>('refused', True),
        'a stop past its routine''s prologue must have a provable "before": ' + Before.ToJSON);
      var BInsns := Before.GetValue('instructions') as TJSONArray;
      Assert.IsTrue((BInsns <> nil) and (BInsns.Count > 0), '"before" returned no instructions: ' + Before.ToJSON);
      Assert.AreEqual(BInsns.Count, Before.GetValue<Integer>('returned', -1));

      // The LAST "before" instruction must end EXACTLY at the stop address --
      // the whole point of the proven-boundary-only design.
      var LastB := BInsns.Items[BInsns.Count - 1] as TJSONObject;
      var LastAddr := ParseHexAddr(LastB.GetValue<string>('address', '0x0'));
      var LastLen := Length(LastB.GetValue<string>('bytes', '')) div 2;
      Assert.AreEqual(ParseHexAddr(StopAddr), LastAddr + UInt64(LastLen),
        'the last "before" instruction does not end exactly at the stop address');
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Bitness coverage: the SAME tool, SAME Zydis.dll, against a 32-bit target.
procedure TMcpE2ETests.Disassemble_Win32_Forward_ReturnsDecodedInstructions;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe32);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var DisArgs := TJSONObject.Create;
    DisArgs.AddPair('count', TJSONNumber.Create(3));
    var R := C.CallTool('disassemble', DisArgs);
    try
      var O := TJSONObject(R);
      Assert.IsTrue(O.GetValue<Boolean>('available', False), 'Zydis unavailable: ' + O.ToJSON);
      Assert.AreEqual('x86', O.GetValue<string>('machineMode', ''), 'wrong machine mode: ' + O.ToJSON);
      var Insns := O.GetValue('instructions') as TJSONArray;
      Assert.IsTrue((Insns <> nil) and (Insns.Count = 3), 'expected 3 instructions: ' + O.ToJSON);
      for var I := 0 to Insns.Count - 1 do begin
        var Ins := Insns.Items[I] as TJSONObject;
        // A 32-bit address must fit in 8 hex digits -- proves the x64 adapter
        // process actually decoded in legacy32 mode, not long64.
        var AddrHex := Ins.GetValue<string>('address', '');
        Assert.IsTrue(AddrHex.StartsWith('0x') and (AddrHex.Length - 2 <= 8),
          'address does not look like a 32-bit VA: ' + AddrHex);
      end;
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Zydis is optional (docs/DISASSEMBLY_PLAN.md "Constraints"): this is the path
// every user without the VC++ runtime hits, so it must report cleanly, never
// crash and never fabricate a result. Copies the MCP exe to a scratch
// directory outside the repo, so neither its own-directory Zydis.dll check
// nor its repo-relative fallback can resolve -- leaving ZydisTryLoad's own
// bare-name search (this exe's directory, then PATH) as the only path left,
// which finds nothing on an ordinary machine with no Zydis.dll on PATH.
procedure TMcpE2ETests.Disassemble_ReportsUnavailable_WhenZydisDllNotFound;
begin
  // A private copy of the MCP exe, under the suite's single scratch root and
  // unique per worker: a second concurrent worker copying over it would race
  // this one's process launch (see TestTempDirs).
  PurgeLeftoverTempDirs('mcp_no_zydis_test_');
  var ScratchDir := MakeTestScratchDir('mcp_no_zydis_test_');
  var IsolatedExe := TPath.Combine(ScratchDir, 'DelphiDebuggerMcp.exe');
  TFile.Copy(McpExe, IsolatedExe, True);
  try
    var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
    var C := TMcpTestClient.Start(IsolatedExe);
    try
      C.Call('initialize', nil).Free;

      var LaunchArgs := TJSONObject.Create;
      LaunchArgs.AddPair('program', TargetExe);
      LaunchArgs.AddPair('sourceRoot', TargetDir);
      C.CallTool('launch_debuggee', LaunchArgs).Free;

      var BpArgs := TJSONObject.Create;
      BpArgs.AddPair('sourceFile', EVAL_SOURCE);
      BpArgs.AddPair('line', TJSONNumber.Create(Line));
      C.CallTool('set_breakpoint', BpArgs).Free;
      C.CallTool('continue_and_wait', nil).Free;

      var R := C.CallTool('disassemble', nil);
      try
        Assert.IsTrue(R is TJSONObject, 'disassemble did not return an object: ' + R.ToJSON);
        var O := TJSONObject(R);
        Assert.IsFalse(O.GetValue<Boolean>('available', True),
          'expected available:false with no Zydis.dll reachable: ' + O.ToJSON);
        Assert.IsTrue(O.GetValue<string>('reason', '') <> '',
          'no reason given for the UNAVAILABLE result: ' + O.ToJSON);
        Assert.IsNull(O.FindValue('instructions'),
          'an UNAVAILABLE result must never carry instructions -- never partial, never fabricated: ' + O.ToJSON);
        Assert.IsNull(O.FindValue('before'),
          'an UNAVAILABLE result must never carry a "before" section either: ' + O.ToJSON);
      finally
        R.Free;
      end;

      C.CallTool('terminate_debuggee', nil).Free;
    finally
      C.Free;
    end;
  finally
    // The MCP process launched FROM this copy has just gone; its image section
    // outlives it by a moment, so an immediate delete loses the race and leaves
    // the directory behind for good.
    DeleteTempDirWithRetry(ScratchDir);
  end;
end;

// CTOR_BODY (TWidget.Create) is hit more than once per run (see
// DebuggerTests\DebugSessionTests.pas' own use of the same marker), which is
// what proves a REPLANT rather than a one-time hit: a source breakpoint stops
// on the FIRST call, gets removed, an address breakpoint is set at the exact
// address it stopped at, and continuing must stop there AGAIN on a LATER call.
procedure TMcpE2ETests.SetBreakpointAtAddress_UsingDisassembledAddress_StopsAgain;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var StopAddr := '';
    var Snap1 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap1);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'first CTOR hit did not stop: ' + S.ToJSON);
      var Frames := S.GetValue('frames') as TJSONArray;
      Assert.IsTrue((Frames <> nil) and (Frames.Count > 0), 'no frames at first stop');
      StopAddr := (Frames.Items[0] as TJSONObject).GetValue<string>('address', '');
      Assert.IsTrue(StopAddr <> '', 'top frame carries no address field');
    finally
      Snap1.Free;
    end;

    C.CallTool('remove_all_breakpoints', nil).Free;

    var AddrArgs := TJSONObject.Create;
    AddrArgs.AddPair('address', StopAddr);
    var SetResult := C.CallTool('set_breakpoint_at_address', AddrArgs);
    var NewId := '';
    try
      var Arr := SetResult as TJSONArray;
      Assert.IsTrue((Arr <> nil) and (Arr.Count = 1), 'expected a one-element array: ' + SetResult.ToJSON);
      var O := Arr.Items[0] as TJSONObject;
      Assert.AreEqual('address', O.GetValue<string>('kind', ''), 'wrong kind');
      Assert.IsTrue(O.GetValue<Boolean>('verified', False),
        'address breakpoint at a live, already-stopped-at address must resolve: ' + O.ToJSON);
      Assert.AreEqual(StopAddr, O.GetValue<string>('address', ''), 'echoed address mismatch');
      Assert.IsTrue(O.GetValue<string>('module', '') <> '', 'no owning module reported');
      NewId := O.GetValue<string>('id', '');
      Assert.IsTrue(NewId <> '', 'no id returned');
    finally
      SetResult.Free;
    end;

    var Snap2 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap2);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'address breakpoint did not stop the target on a later call: ' + S.ToJSON);
      var Frames := S.GetValue('frames') as TJSONArray;
      Assert.IsTrue((Frames <> nil) and (Frames.Count > 0), 'no frames at second stop');
      Assert.AreEqual(StopAddr, (Frames.Items[0] as TJSONObject).GetValue<string>('address', ''),
        'second stop landed at a different address');
    finally
      Snap2.Free;
    end;

    var ListResult := C.CallTool('list_breakpoints', nil);
    try
      var Arr := ListResult as TJSONArray;
      var Found := False;
      for var Item in Arr do begin
        var O := Item as TJSONObject;
        if O.GetValue<string>('id', '') = NewId then begin
          Found := True;
          Assert.AreEqual('address', O.GetValue<string>('kind', ''), 'listed with the wrong kind');
          Assert.IsTrue(O.GetValue<Boolean>('verified', False), 'listed as unverified after firing');
        end;
      end;
      Assert.IsTrue(Found, 'address breakpoint missing from list_breakpoints');
    finally
      ListResult.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// Bitness coverage: the same workflow against the 32-bit build, proving the
// address round trip (a 32-bit VA echoed back and re-resolved) works under
// WOW64 too, not just x64.
procedure TMcpE2ETests.SetBreakpointAtAddress_Win32_StopsAgain;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe32);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var StopAddr := '';
    var Snap1 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap1);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'first CTOR hit did not stop: ' + S.ToJSON);
      var Frames := S.GetValue('frames') as TJSONArray;
      Assert.IsTrue((Frames <> nil) and (Frames.Count > 0), 'no frames at first stop');
      StopAddr := (Frames.Items[0] as TJSONObject).GetValue<string>('address', '');
      Assert.IsTrue(StopAddr <> '', 'top frame carries no address field');
      Assert.IsTrue(StopAddr.Length - 2 <= 8, 'expected a 32-bit VA: ' + StopAddr);
    finally
      Snap1.Free;
    end;

    C.CallTool('remove_all_breakpoints', nil).Free;

    var AddrArgs := TJSONObject.Create;
    AddrArgs.AddPair('address', StopAddr);
    var SetResult := C.CallTool('set_breakpoint_at_address', AddrArgs);
    try
      var Arr := SetResult as TJSONArray;
      var O := Arr.Items[0] as TJSONObject;
      Assert.IsTrue(O.GetValue<Boolean>('verified', False),
        'address breakpoint should resolve on Win32 too: ' + O.ToJSON);
    finally
      SetResult.Free;
    end;

    var Snap2 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap2);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''),
        'address breakpoint did not stop the Win32 target on a later call: ' + S.ToJSON);
    finally
      Snap2.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.SetBreakpointAtAddress_RefusedWhenNotInAnyLoadedModule;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var AddrArgs := TJSONObject.Create;
    AddrArgs.AddPair('address', '0x1');
    var SetResult := C.CallTool('set_breakpoint_at_address', AddrArgs);
    try
      var Arr := SetResult as TJSONArray;
      Assert.IsTrue((Arr <> nil) and (Arr.Count = 1), 'expected a one-element array: ' + SetResult.ToJSON);
      var O := Arr.Items[0] as TJSONObject;
      Assert.IsFalse(O.GetValue<Boolean>('verified', True), '0x1 must not resolve to any loaded module');
      Assert.IsTrue(O.GetValue<string>('message', '') <> '', 'a refusal must name a reason: ' + O.ToJSON);
    finally
      SetResult.Free;
    end;

    var ListResult := C.CallTool('list_breakpoints', nil);
    try
      Assert.AreEqual(0, (ListResult as TJSONArray).Count,
        'a refused address breakpoint must not appear in list_breakpoints');
    finally
      ListResult.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.RemoveBreakpointAtAddress_UnplantsAndDoesNotStopAgain;
begin
  var Line := MarkerLine(EVAL_SOURCE, 'CTOR_BODY');
  Assert.IsTrue(Line > 0, 'CTOR_BODY marker not found');
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var StopAddr := '';
    var Snap1 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap1);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'first CTOR hit did not stop: ' + S.ToJSON);
      StopAddr := ((S.GetValue('frames') as TJSONArray).Items[0] as TJSONObject).GetValue<string>('address', '');
    finally
      Snap1.Free;
    end;

    C.CallTool('remove_all_breakpoints', nil).Free;

    var AddrArgs := TJSONObject.Create;
    AddrArgs.AddPair('address', StopAddr);
    var SetResult := C.CallTool('set_breakpoint_at_address', AddrArgs);
    var NewId := '';
    try
      var O := (SetResult as TJSONArray).Items[0] as TJSONObject;
      Assert.IsTrue(O.GetValue<Boolean>('verified', False), 'address breakpoint should resolve: ' + O.ToJSON);
      NewId := O.GetValue<string>('id', '');
    finally
      SetResult.Free;
    end;

    var RemArgs := TJSONObject.Create;
    RemArgs.AddPair('id', NewId);
    var RemResult := C.CallTool('remove_breakpoint_at_address', RemArgs);
    try
      for var Item in (RemResult as TJSONArray) do
        Assert.AreNotEqual(NewId, (Item as TJSONObject).GetValue<string>('id', ''),
          'removed address breakpoint still listed');
    finally
      RemResult.Free;
    end;

    var Snap2 := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap2);
      Assert.AreEqual('exited', S.GetValue<string>('state', ''),
        'after removal the target must run to exit (INT3 not cleared): ' + S.ToJSON);
    finally
      Snap2.Free;
    end;
  finally
    C.Free;
  end;
end;

{ ---------------------------------------------------- registers (increment 4) - }

// The value must be the SAME address the call stack already reports for the
// stop -- RegisterToJson and FrameListToJson use the identical '0x' + hex
// format, so this is a plain string comparison, not a numeric one.
procedure TMcpE2ETests.GetRegisters_MatchesCallStackRip;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var ExpectedRip := '';
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'did not stop: ' + S.ToJSON);
      ExpectedRip := ((S.GetValue('frames') as TJSONArray).Items[0] as TJSONObject)
        .GetValue<string>('address', '');
      Assert.IsTrue(ExpectedRip <> '', 'snapshot frame has no address');
    finally
      Snap.Free;
    end;

    var Regs := C.CallTool('get_registers', nil);
    try
      var Arr := Regs as TJSONArray;
      // RIP, RSP, RBP, RAX..RDI (6), R8..R15 (8), EFlags.
      Assert.AreEqual(18, Arr.Count, 'unexpected register count: ' + Arr.ToJSON);
      var Rip: TJSONObject;
      Assert.IsTrue(McpFindRow(Arr, 'RIP', Rip), 'no RIP in get_registers: ' + Arr.ToJSON);
      Assert.AreEqual(ExpectedRip, Rip.GetValue<string>('value', ''),
        'get_registers RIP disagrees with the call stack''s own address for the same stop');
      Assert.AreEqual(8, Rip.GetValue<Integer>('size', -1), 'RIP size should be 8');
      var Rsp: TJSONObject;
      Assert.IsTrue(McpFindRow(Arr, 'RSP', Rsp), 'no RSP in get_registers: ' + Arr.ToJSON);
      Assert.AreNotEqual('0x0', Rsp.GetValue<string>('value', ''), 'RSP should not be zero while stopped');
      var Flags: TJSONObject;
      Assert.IsTrue(McpFindRow(Arr, 'EFlags', Flags), 'no EFlags in get_registers: ' + Arr.ToJSON);
      Assert.AreEqual(4, Flags.GetValue<Integer>('size', -1), 'EFlags size should be 4');
    finally
      Regs.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// The genuinely bitness-sensitive half: on a WOW64 (32-bit) target the register
// file IS an x86 one, and get_registers must describe that machine -- E-named
// rows, size 4, and no R8..R15 at all.
//
// It used to report the 64-bit superset TRegisterSnapshot is built on, with
// R8..R15 reading zero, and this test asserted exactly that. Zero was not a
// measurement: those registers do not exist at this width, and listing them
// beside a "RAX" holding a zero-extended EAX described a machine the debuggee
// was not running on.
procedure TMcpE2ETests.GetRegisters_Win32_ReportsAnX86RegisterFile;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe32);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var ExpectedEip := '';
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      var S := TJSONObject(Snap);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'did not stop: ' + S.ToJSON);
      ExpectedEip := ((S.GetValue('frames') as TJSONArray).Items[0] as TJSONObject)
        .GetValue<string>('address', '');
    finally
      Snap.Free;
    end;

    var Regs := C.CallTool('get_registers', nil);
    try
      var Arr := Regs as TJSONArray;
      var Eip: TJSONObject;
      Assert.IsTrue(McpFindRow(Arr, 'EIP', Eip), 'no EIP in get_registers: ' + Arr.ToJSON);
      Assert.AreEqual(ExpectedEip, Eip.GetValue<string>('value', ''),
        'Win32: get_registers EIP disagrees with the call stack''s own address');
      // A 32-bit address must fit in 8 hex digits -- proves this really read the
      // WOW64 32-bit context, not a stale/garbage 64-bit one.
      Assert.IsTrue(ExpectedEip.Length - 2 <= 8, 'EIP does not look like a 32-bit VA: ' + ExpectedEip);
      for var RegName in ['R8', 'R9', 'R15', 'RIP', 'RAX'] do begin
        var R: TJSONObject;
        Assert.IsFalse(McpFindRow(Arr, RegName, R),
          Format('Win32: %s is not a register this target has: %s', [RegName, Arr.ToJSON]));
      end;
      for var I := 0 to Arr.Count - 1 do begin
        var Row := Arr.Items[I] as TJSONObject;
        Assert.AreEqual(4, Row.GetValue<Integer>('size', 0),
          'Win32: every register of a 32-bit target is 4 bytes wide: ' + Row.ToJSON);
      end;
    finally
      Regs.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.GetRegisters_RefusedBeforeLaunch;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var R := C.CallTool('get_registers', nil);
    try
      Assert.IsTrue(R is TJSONString,
        'get_registers before launch should be a tool error, not a (possibly empty) array: ' + R.ToJSON);
      Assert.IsTrue((R as TJSONString).Value.ToLower.Contains('stop'),
        'refusal does not explain that the session must be stopped: ' + (R as TJSONString).Value);
    finally
      R.Free;
    end;
  finally
    C.Free;
  end;
end;

// Re-reads via a FRESH get_registers call afterwards (not just the set_register
// response) so the round trip is proven twice: the write reached the thread
// context, and it is still there on a later, independent read.
procedure TMcpE2ETests.SetRegister_WritesAndReadsBack;
const
  SENTINEL = '0x1122334455667788';
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var SetArgs := TJSONObject.Create;
    SetArgs.AddPair('name', 'RAX');
    SetArgs.AddPair('value', SENTINEL);
    var SetResult := C.CallTool('set_register', SetArgs);
    try
      Assert.IsTrue(SetResult is TJSONObject, 'set_register errored: ' + SetResult.ToJSON);
      var O := TJSONObject(SetResult);
      Assert.AreEqual('RAX', O.GetValue<string>('name', ''), 'wrong register echoed back');
      Assert.AreEqual(SENTINEL, O.GetValue<string>('value', ''),
        'set_register''s own response does not show the new value');
      Assert.AreEqual(8, O.GetValue<Integer>('size', -1), 'RAX size should be 8');
    finally
      SetResult.Free;
    end;

    var Regs := C.CallTool('get_registers', nil);
    try
      var Rax: TJSONObject;
      Assert.IsTrue(McpFindRow(Regs as TJSONArray, 'RAX', Rax), 'no RAX in get_registers');
      Assert.AreEqual(SENTINEL, Rax.GetValue<string>('value', ''),
        'a later, independent get_registers call does not see the write');
    finally
      Regs.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.SetRegister_UnknownName_Refused;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var SetArgs := TJSONObject.Create;
    SetArgs.AddPair('name', 'NOTAREGISTER');
    SetArgs.AddPair('value', '0x1');
    var R := C.CallTool('set_register', SetArgs);
    try
      Assert.IsTrue(R is TJSONString,
        'an unrecognised register name should be a tool error, never silently ignored: ' + R.ToJSON);
      Assert.IsTrue((R as TJSONString).Value.Contains('NOTAREGISTER'),
        'refusal does not name the unrecognised register: ' + (R as TJSONString).Value);
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// docs/ASSEMBLY_LEVEL_DEBUGGING.md increment 6. Same shape as
// SetRegister_WritesAndReadsBack, on the 32-bit target: a WOW64-width
// sentinel (the real register is 32 bits wide, so a 64-bit sentinel would
// only prove the low half round-trips), re-read via a FRESH get_registers
// call so the round trip is proven through the engine, not just echoed back
// by set_register's own response.
procedure TMcpE2ETests.SetRegister_Win32_WritesAndReadsBack;
const
  SENTINEL = '0x11223344';
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe32);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var SetArgs := TJSONObject.Create;
    SetArgs.AddPair('name', 'RAX');
    SetArgs.AddPair('value', SENTINEL);
    var SetResult := C.CallTool('set_register', SetArgs);
    try
      Assert.IsTrue(SetResult is TJSONObject, 'set_register errored: ' + SetResult.ToJSON);
    finally
      SetResult.Free;
    end;

    var Regs := C.CallTool('get_registers', nil);
    try
      // Written above as RAX, read back as EAX: register names follow the
      // target's bitness, and both spellings reach the same register.
      var Eax: TJSONObject;
      Assert.IsTrue(McpFindRow(Regs as TJSONArray, 'EAX', Eax), 'no EAX in get_registers');
      Assert.AreEqual(SENTINEL, Eax.GetValue<string>('value', ''),
        'Win32: a later, independent get_registers call does not see the write');
    finally
      Regs.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// R8..R15 have no logical existence on x86. Before the fix, SetRegisterByName
// happily matched the name and wrote a native Context.R8 field that reaches
// nothing, then reported success -- exactly the "wrong register, no report"
// defect this increment exists to close. After the fix this must be a real
// refusal, never a silently-accepted no-op.
procedure TMcpE2ETests.SetRegister_Win32_ExtendedRegister_Refused;
begin
  var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetExe32);
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', EVAL_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    C.CallTool('continue_and_wait', nil).Free;

    var SetArgs := TJSONObject.Create;
    SetArgs.AddPair('name', 'R8');
    SetArgs.AddPair('value', '0x1');
    var R := C.CallTool('set_register', SetArgs);
    try
      Assert.IsTrue(R is TJSONString,
        'Win32: writing R8 (no such x86 register) should be a tool error, ' +
        'never a silently-accepted no-op: ' + R.ToJSON);
      Assert.IsTrue((R as TJSONString).Value.Contains('R8'),
        'refusal does not name the register: ' + (R as TJSONString).Value);
    finally
      R.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

{ -------------------------------------------- instruction stepping (increment 4) - }

function McpExePath(const RootDir: string): string;
begin
  Result := RootDir + 'MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe';
end;

procedure OpenInstrSampleAt(C: TMcpTestClient; const RootDir, Bitness, Marker: string);
begin
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(RootDir + INSTR_SAMPLE_SOURCE);
    var Tag := '{BP:' + Marker + '}';
    var Line := 0;
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains(Tag) then begin
        Line := I + 1;
        Break;
      end;
    Assert.IsTrue(Line > 0, 'marker ' + Marker + ' not found in ' + INSTR_SAMPLE_SOURCE);

    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', InstrSampleExe(RootDir, Bitness));
    LaunchArgs.AddPair('sourceRoot', RootDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;

    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', INSTR_SAMPLE_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        Format('%s: did not stop at %s (line %d): %s', [Bitness, Marker, Line, Snap.ToJSON]));
    finally
      Snap.Free;
    end;
  finally
    Lines.Free;
  end;
end;

function SnapshotLine(Snap: TJSONValue): Integer;
begin
  Result := ((Snap as TJSONObject).GetValue('location') as TJSONObject).GetValue<Integer>('line', -1);
end;

function SnapshotFunction(Snap: TJSONValue): string;
begin
  Result := ((Snap as TJSONObject).GetValue('location') as TJSONObject).GetValue<string>('function', '');
end;

function SnapshotIp(Snap: TJSONValue): string;
begin
  Result := (((Snap as TJSONObject).GetValue('frames') as TJSONArray).Items[0] as TJSONObject)
    .GetValue<string>('address', '');
end;

procedure TMcpE2ETests.CallStack_Win32_UnderALeafWithoutAFrame_ShowsEveryCallerAndItsLocals;
const
  SAMPLE_SOURCE = 'FramelessStackSample.dpr';
  // Leaf has no frame, nor have the three Hops; the Keepers have one each and
  // a local Token of their own (1101, 2202, 3303).
  ROUTINES: array[0..6] of string = ('Leaf', 'KeeperOne', 'HopOne', 'KeeperTwo', 'HopThree', 'HopTwo',
    'KeeperThree');
  WHOLE_CHAIN = 'Leaf < KeeperOne < HopOne < KeeperTwo < HopThree < HopTwo < KeeperThree';

  // The fixture routine a frame's function names; '' for any other.
  function RoutineOf(Frame: TJSONObject): string;
  begin
    var Name := Frame.GetValue<string>('function', '');
    var Dot := Name.LastIndexOf('.');
    if Dot >= 0 then
      Name := Name.Substring(Dot + 1);
    for var Routine in ROUTINES do
      if SameText(Routine, Name) then
        Exit(Routine);
    Result := '';
  end;

  function ChainOf(Frames: TJSONArray): string;
  begin
    Result := '';
    for var I := 0 to Frames.Count - 1 do begin
      var Routine := RoutineOf(Frames.Items[I] as TJSONObject);
      if Routine = '' then
        Continue;
      if Result <> '' then
        Result := Result + ' < ';
      Result := Result + Routine;
    end;
  end;

  function IndexOf(Frames: TJSONArray; const Routine: string): Integer;
  begin
    for var I := 0 to Frames.Count - 1 do
      if RoutineOf(Frames.Items[I] as TJSONObject) = Routine then
        Exit(I);
    Result := -1;
  end;

  // A server stopped in Leaf of the 32-bit fixture, and the stack it reports.
  function StoppedInTheLeaf(C: TMcpTestClient): TJSONArray;
  begin
    var Line := MarkerLine(SAMPLE_SOURCE, 'FS_LEAF_32');
    Assert.IsTrue(Line > 0, 'FS_LEAF_32 marker not found in ' + SAMPLE_SOURCE);
    C.Call('initialize', nil).Free;
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetDir + 'Win32\Debug\FramelessStackSample.exe');
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', SAMPLE_SOURCE);
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        'did not stop in Leaf: ' + Snap.ToJSON);
    finally
      Snap.Free;
    end;
    var Stack := C.CallTool('get_call_stack', nil);
    if not (Stack is TJSONArray) then begin
      var Text := Stack.ToJSON;
      Stack.Free;
      raise Exception.Create('get_call_stack did not return an array: ' + Text);
    end;
    Result := TJSONArray(Stack);
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    var Frames := StoppedInTheLeaf(C);
    try
      Assert.AreEqual(WHOLE_CHAIN, ChainOf(Frames), 'get_call_stack under Leaf: ' + Frames.ToJSON);

      // The caller of the routine without a frame on top, and one further down.
      var LocalsArgs := TJSONObject.Create;
      LocalsArgs.AddPair('frameIndex', TJSONNumber.Create(IndexOf(Frames, 'KeeperOne')));
      var Locals := C.CallTool('get_locals', LocalsArgs);
      try
        var Row: TJSONObject := nil;
        Assert.IsTrue((Locals is TJSONArray) and McpFindRow(TJSONArray(Locals), 'Token', Row),
          'get_locals in the frame of KeeperOne lists no Token: ' + Locals.ToJSON);
        Assert.IsTrue(Row.GetValue<string>('value', '').StartsWith('1101'),
          'Token of KeeperOne is not 1101: ' + Row.ToJSON);
      finally
        Locals.Free;
      end;

      var EvalArgs := TJSONObject.Create;
      EvalArgs.AddPair('expression', 'Token + Depth');
      EvalArgs.AddPair('frameIndex', TJSONNumber.Create(IndexOf(Frames, 'KeeperTwo')));
      var Evaluated := C.CallTool('evaluate_expression', EvalArgs);
      try
        Assert.IsTrue((Evaluated is TJSONObject) and TJSONObject(Evaluated).GetValue<Boolean>('success', False) and
          TJSONObject(Evaluated).GetValue<string>('value', '').StartsWith('2211'),
          'Token + Depth in the frame of KeeperTwo is not 2211: ' + Evaluated.ToJSON);
      finally
        Evaluated.Free;
      end;
    finally
      Frames.Free;
    end;

    // Out of the leaf, into the routine that called it.
    var After := C.CallTool('step_out', nil);
    try
      Assert.AreEqual('stopped', (After as TJSONObject).GetValue<string>('state', ''),
        'step_out of Leaf did not stop: ' + After.ToJSON);
      Assert.IsTrue(SnapshotFunction(After).EndsWith('KeeperOne', True),
        'step_out of Leaf landed in "' + SnapshotFunction(After) + '", not in KeeperOne');
    finally
      After.Free;
    end;
    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;

  // Negative control: a server started with X86_CODE_WALK=0 follows the
  // saved-EBP links, and the caller of the leaf is in none. The variable is
  // this process's, inherited by the server, and put back at once.
  SetEnvironmentVariable('X86_CODE_WALK', '0');
  try
    var Bare := TMcpTestClient.Start(McpExe);
    try
      var Frames := StoppedInTheLeaf(Bare);
      try
        Assert.IsTrue(IndexOf(Frames, 'KeeperOne') < 0,
          'negative control: with X86_CODE_WALK=0 get_call_stack still shows KeeperOne: ' + ChainOf(Frames));
      finally
        Frames.Free;
      end;
      Bare.CallTool('terminate_debuggee', nil).Free;
    finally
      Bare.Free;
    end;
  finally
    SetEnvironmentVariable('X86_CODE_WALK', nil);
  end;
end;

procedure RunStepIntoInstructionAdvancesOneInstructionSameLine(const RootDir, Bitness: string);
begin
  var C := TMcpTestClient.Start(McpExePath(RootDir));
  try
    C.Call('initialize', nil).Free;
    OpenInstrSampleAt(C, RootDir + 'DebuggerTests\TestTarget\', Bitness, 'INSTR_MULTI');

    var Before := C.CallTool('get_compact_debug_snapshot', nil);
    var LineBefore := SnapshotLine(Before);
    var IpBefore := SnapshotIp(Before);
    Before.Free;

    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'instruction');
    var After := C.CallTool('step_into', StepArgs);
    try
      Assert.AreEqual('stopped', (After as TJSONObject).GetValue<string>('state', ''),
        Format('%s: instruction-granularity step_into did not stop: %s', [Bitness, After.ToJSON]));
      Assert.AreEqual(LineBefore, SnapshotLine(After),
        Format('%s: an instruction-granularity step_into left the source line -- that is a ' +
               'statement-granularity step, not an instruction one', [Bitness]));
      Assert.AreNotEqual(IpBefore, SnapshotIp(After),
        Format('%s: the instruction pointer did not move at all', [Bitness]));
    finally
      After.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.StepInto_Instruction_AdvancesOneInstructionSameLine;
begin
  RunStepIntoInstructionAdvancesOneInstructionSameLine(RepoRoot, 'Win64');
end;

procedure TMcpE2ETests.StepInto_Instruction_Win32_AdvancesOneInstructionSameLine;
begin
  RunStepIntoInstructionAdvancesOneInstructionSameLine(RepoRoot, 'Win32');
end;

procedure TMcpE2ETests.StepOver_Instruction_AdvancesOneInstructionSameLine;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenInstrSampleAt(C, TargetDir, 'Win64', 'INSTR_MULTI');

    var Before := C.CallTool('get_compact_debug_snapshot', nil);
    var LineBefore := SnapshotLine(Before);
    var IpBefore := SnapshotIp(Before);
    Before.Free;

    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'instruction');
    var After := C.CallTool('step_over', StepArgs);
    try
      Assert.AreEqual('stopped', (After as TJSONObject).GetValue<string>('state', ''),
        'instruction-granularity step_over did not stop: ' + After.ToJSON);
      Assert.AreEqual(LineBefore, SnapshotLine(After),
        'an instruction-granularity step_over left the source line');
      Assert.AreNotEqual(IpBefore, SnapshotIp(After), 'the instruction pointer did not move at all');
    finally
      After.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure RunStepOutInstructionLandsInTheCaller(const RootDir, Bitness: string);
begin
  var C := TMcpTestClient.Start(McpExePath(RootDir));
  try
    C.Call('initialize', nil).Free;
    OpenInstrSampleAt(C, RootDir + 'DebuggerTests\TestTarget\', Bitness, 'INSTR_CALLEE_BODY');

    var Before := C.CallTool('get_compact_debug_snapshot', nil);
    var FnBefore := SnapshotFunction(Before);
    Before.Free;
    Assert.IsTrue(FnBefore.ToLower.Contains('instrstepcallee'),
      Format('%s: did not stop inside the callee, got "%s"', [Bitness, FnBefore]));

    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'instruction');
    var After := C.CallTool('step_out', StepArgs);
    try
      Assert.AreEqual('stopped', (After as TJSONObject).GetValue<string>('state', ''),
        Format('%s: instruction-granularity step_out did not stop: %s', [Bitness, After.ToJSON]));
      var FnAfter := SnapshotFunction(After);
      Assert.IsTrue(FnAfter.ToLower.Contains('instrstepcallscenario'),
        Format('%s: instruction-granularity step_out landed in "%s", not in the caller',
          [Bitness, FnAfter]));
    finally
      After.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.StepOut_Instruction_LandsInTheCaller;
begin
  RunStepOutInstructionLandsInTheCaller(RepoRoot, 'Win64');
end;

procedure TMcpE2ETests.StepOut_Instruction_Win32_LandsInTheCaller;
begin
  RunStepOutInstructionLandsInTheCaller(RepoRoot, 'Win32');
end;

// The FIRST MCP coverage of plain (statement-level) step_into at all -- proves
// granularity absent, and granularity="statement" explicitly, both still run
// to the NEXT SOURCE LINE (the pre-existing, untouched behaviour), unlike the
// instruction-granularity tests above which stay on the same line.
procedure TMcpE2ETests.StepInto_GranularityAbsentOrStatement_StillAdvancesToNewLine;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenInstrSampleAt(C, TargetDir, 'Win64', 'INSTR_MULTI');

    var Snap0 := C.CallTool('get_compact_debug_snapshot', nil);
    var Line0 := SnapshotLine(Snap0);
    Snap0.Free;

    // No "granularity" argument at all.
    var After1 := C.CallTool('step_into', nil);
    var Line1 := -1;
    try
      Assert.AreEqual('stopped', (After1 as TJSONObject).GetValue<string>('state', ''),
        'granularity-absent step_into did not stop: ' + After1.ToJSON);
      Line1 := SnapshotLine(After1);
      Assert.AreNotEqual(Line0, Line1,
        'granularity-absent step_into did not advance to a new source line -- this is a ' +
        'regression in the EXISTING (statement-level) behaviour');
    finally
      After1.Free;
    end;

    // Explicit granularity="statement".
    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'statement');
    var After2 := C.CallTool('step_into', StepArgs);
    try
      Assert.AreEqual('stopped', (After2 as TJSONObject).GetValue<string>('state', ''),
        'granularity="statement" step_into did not stop: ' + After2.ToJSON);
      Assert.AreNotEqual(Line1, SnapshotLine(After2),
        'granularity="statement" step_into did not advance to a new source line -- this is a ' +
        'regression in the EXISTING (statement-level) behaviour');
    finally
      After2.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.StepOver_UnknownGranularity_Refused;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenInstrSampleAt(C, TargetDir, 'Win64', 'INSTR_MULTI');

    var Before := C.CallTool('get_compact_debug_snapshot', nil);
    var LineBefore := SnapshotLine(Before);
    Before.Free;

    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'bogus');
    var R := C.CallTool('step_over', StepArgs);
    try
      Assert.IsTrue(R is TJSONString,
        'an unknown granularity should be a tool error, never silently treated as "statement": ' +
        R.ToJSON);
      Assert.IsTrue((R as TJSONString).Value.ToLower.Contains('granularity'),
        'refusal does not name the bad argument: ' + (R as TJSONString).Value);
    finally
      R.Free;
    end;

    // Nothing must have moved: no wait was armed, so the session is still
    // sitting exactly where it stopped.
    var Status := C.CallTool('get_debug_session_status', nil);
    try
      var S := TJSONObject(Status);
      Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'a refused step must not resume: ' + S.ToJSON);
      Assert.AreEqual(LineBefore,
        (S.GetValue('location') as TJSONObject).GetValue<Integer>('line', -1),
        'a refused step must not move the program counter');
    finally
      Status.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

// The one refusal reliably reachable without launching anything: there is
// nothing to step before a target exists. Mirrors
// InstructionStepDapTests.Refused_WhenNotLaunched_ReachesClientAsFailedRequest.
procedure TMcpE2ETests.StepInto_Instruction_RefusedBeforeLaunch;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var StepArgs := TJSONObject.Create;
    StepArgs.AddPair('granularity', 'instruction');
    var R := C.CallTool('step_into', StepArgs);
    try
      Assert.IsTrue(R is TJSONString,
        'an instruction-granularity step_into before launch was accepted -- there is nothing to step: ' +
        R.ToJSON);
      Assert.IsTrue((R as TJSONString).Value.ToLower.Contains('debuggee'),
        'refusal does not say there is no active debuggee: ' + (R as TJSONString).Value);
    finally
      R.Free;
    end;
  finally
    C.Free;
  end;
end;

// The disassembler-unavailable refusal, reached from OUTSIDE the process (MCP
// is a separate exe, unlike the DAP adapter InstructionStepDapTests drives in-
// process) -- same isolation trick as Disassemble_ReportsUnavailable_
// WhenZydisDllNotFound: copy the MCP exe to a scratch directory neither its
// own-directory Zydis.dll check nor its repo-relative fallback can resolve,
// leaving ZydisTryLoad's bare-name search (this exe's directory, then PATH) as
// the only path left, which finds nothing on an ordinary machine.
procedure TMcpE2ETests.StepInto_Instruction_RefusedWhenDisassemblerUnavailable;
begin
  // See Disassemble_ReportsUnavailable_WhenZydisDllNotFound.
  PurgeLeftoverTempDirs('mcp_no_zydis_step_test_');
  var ScratchDir := MakeTestScratchDir('mcp_no_zydis_step_test_');
  var IsolatedExe := TPath.Combine(ScratchDir, 'DelphiDebuggerMcp.exe');
  TFile.Copy(McpExe, IsolatedExe, True);
  try
    var Line := MarkerLine(EVAL_SOURCE, EVAL_MARKER);
    var C := TMcpTestClient.Start(IsolatedExe);
    try
      C.Call('initialize', nil).Free;

      var LaunchArgs := TJSONObject.Create;
      LaunchArgs.AddPair('program', TargetExe);
      LaunchArgs.AddPair('sourceRoot', TargetDir);
      C.CallTool('launch_debuggee', LaunchArgs).Free;

      var BpArgs := TJSONObject.Create;
      BpArgs.AddPair('sourceFile', EVAL_SOURCE);
      BpArgs.AddPair('line', TJSONNumber.Create(Line));
      C.CallTool('set_breakpoint', BpArgs).Free;
      C.CallTool('continue_and_wait', nil).Free;

      var StepArgs := TJSONObject.Create;
      StepArgs.AddPair('granularity', 'instruction');
      var R := C.CallTool('step_into', StepArgs);
      try
        Assert.IsTrue(R is TJSONString,
          'instruction step with no Zydis reachable was ACCEPTED -- this project has no fallback ' +
          'decoder and must never guess an instruction length: ' + R.ToJSON);
        Assert.IsTrue((R as TJSONString).Value.ToLower.Contains('disassembler'),
          'the refusal does not say what is missing: ' + (R as TJSONString).Value);
      finally
        R.Free;
      end;

      var Status := C.CallTool('get_debug_session_status', nil);
      try
        var S := TJSONObject(Status);
        Assert.AreEqual('stopped', S.GetValue<string>('state', ''), 'a refused step must not resume: ' + S.ToJSON);
        Assert.AreEqual(Line,
          (S.GetValue('location') as TJSONObject).GetValue<Integer>('line', -1),
          'a refused step must not move the program counter');
      finally
        Status.Free;
      end;

      C.CallTool('terminate_debuggee', nil).Free;
    finally
      C.Free;
    end;
  finally
    DeleteTempDirWithRetry(ScratchDir);
  end;
end;

{ Long strings: LongStringSample.dpr }

const
  LONGSTR_SOURCE = 'LongStringSample.dpr';
  LONGSTR_MARKER = 'LONGSTR_BODY';
  // The documented ceiling of maxStringLength and of read_memory's count.
  MAX_STRING_LENGTH_CEILING_FOR_TESTS = 1048576;
  // U+2026, the first character of a truncation marker. A code point because
  // this file has no BOM: dcc would read a literal as ANSI.
  ELLIPSIS = #$2026;

// The fixture's PatternText: 'a'..'z' repeated.
function LongStrPattern(Count: Integer): string;
begin
  SetLength(Result, Count);
  for var I := 1 to Count do
    Result[I] := Char(Ord('a') + (I - 1) mod 26);
end;

function LongStrUtf8Text(ExtraChars: Integer): string;
begin
  Result := StringOfChar(WideChar('x'), 4095) + StringOfChar(WideChar($E8), ExtraChars);
end;

// Launches TargetDir\<Bitness>\Debug\<SourceName as .exe>, sets a breakpoint on
// every marker and runs to the first one.
procedure OpenSampleAt(C: TMcpTestClient; const TargetDir, Bitness, SourceName: string;
  const Markers: array of string);

  function MarkerLine(Lines: TStringList; const Marker: string): Integer;
  begin
    for var I := 0 to Lines.Count - 1 do
      if Lines[I].Contains('{BP:' + Marker + '}') then
        Exit(I + 1);
    Assert.Fail('marker ' + Marker + ' not found in ' + SourceName);
    Result := 0;
  end;

begin
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(TargetDir + SourceName);
    var LaunchArgs := TJSONObject.Create;
    LaunchArgs.AddPair('program', TargetDir + Bitness + '\Debug\' + ChangeFileExt(SourceName, '.exe'));
    LaunchArgs.AddPair('sourceRoot', TargetDir);
    C.CallTool('launch_debuggee', LaunchArgs).Free;
    for var Marker in Markers do begin
      var BpArgs := TJSONObject.Create;
      BpArgs.AddPair('sourceFile', SourceName);
      BpArgs.AddPair('line', TJSONNumber.Create(MarkerLine(Lines, Marker)));
      C.CallTool('set_breakpoint', BpArgs).Free;
    end;
    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        Format('%s (%s) did not stop at %s: %s', [SourceName, Bitness, Markers[0], Snap.ToJSON]));
    finally
      Snap.Free;
    end;
  finally
    Lines.Free;
  end;
end;

procedure OpenLongStringSample(C: TMcpTestClient; const TargetDir: string);
begin
  OpenSampleAt(C, TargetDir, 'Win64', LONGSTR_SOURCE, [LONGSTR_MARKER]);
end;

// get_variable (Subject = a name) or evaluate_expression (Subject = an
// expression). MaxStringLengthJson is the raw JSON of the argument, '' to omit.
function CallSingleValue(C: TMcpTestClient; const Tool, Subject, MaxStringLengthJson: string): TJSONValue;
begin
  var Args := TJSONObject.Create;
  if Tool = 'get_variable' then
    Args.AddPair('name', Subject)
  else
    Args.AddPair('expression', Subject);
  if MaxStringLengthJson <> '' then
    Args.AddPair('maxStringLength', TJSONObject.ParseJSONValue(MaxStringLengthJson));
  Result := C.CallTool(Tool, Args);
end;

function SingleValueObject(C: TMcpTestClient; const Tool, Subject: string;
  MaxStringLength: Integer = 0): TJSONObject;
begin
  var Json := '';
  if MaxStringLength <> 0 then
    Json := IntToStr(MaxStringLength);
  var R := CallSingleValue(C, Tool, Subject, Json);
  if not (R is TJSONObject) then begin
    var Text := R.ToJSON;
    R.Free;
    Assert.Fail(Format('%s(%s) failed: %s', [Tool, Subject, Text]));
  end;
  Result := TJSONObject(R);
end;

// The value, prefixed with its type in angle brackets: '<type>value'. The type
// is part of what a failure needs to say -- the same text renders differently
// as an AnsiString and as a RawByteString.
function SingleValue(C: TMcpTestClient; const Tool, Subject: string;
  MaxStringLength: Integer = 0): string;
begin
  var Obj := SingleValueObject(C, Tool, Subject, MaxStringLength);
  try
    Result := '<' + Obj.GetValue<string>('type', '') + '>' + Obj.GetValue<string>('value', '');
  finally
    Obj.Free;
  end;
end;

// What an AnsiString-family local shows for Text (encoded as UTF-8). TD32 tag
// $0036 names the whole family RawByteString (docs/KNOWN_UNKNOWNS.md, first
// entry), and a RawByteString renders its bytes in the printable-ASCII view,
// with '.' for every other byte. Either rendering is accepted until that open
// question is settled; both prove how many bytes were read.
function ExpectedAnsiFamilyText(const TypedValue, Text: string): string;
begin
  if not TypedValue.StartsWith('<RawByteString>') then
    Exit(Text);
  var Ascii := TStringBuilder.Create;
  try
    for var B in TEncoding.UTF8.GetBytes(Text) do
      if (B >= 32) and (B < 127) then
        Ascii.Append(Char(B))
      else
        Ascii.Append('.');
    Result := Ascii.ToString;
  finally
    Ascii.Free;
  end;
end;

procedure AssertShowsText(const Value, ExpectedText, Context: string);
begin
  Assert.IsTrue(Value.Contains('''' + ExpectedText + ''''),
    Format('%s: expected the whole text (%d chars) between quotes; got %d chars: %s...',
      [Context, Length(ExpectedText), Length(Value), Copy(Value, 1, 200)]));
end;

function McpReadMemory(C: TMcpTestClient; const Address: string; Count: Integer;
  const Extra: array of string): TJSONValue;
begin
  var Args := TJSONObject.Create;
  Args.AddPair('address', Address);
  Args.AddPair('count', TJSONNumber.Create(Count));
  // Extra = key/raw-JSON pairs.
  var I := 0;
  while I < High(Extra) do begin
    Args.AddPair(Extra[I], TJSONObject.ParseJSONValue(Extra[I + 1]));
    Inc(I, 2);
  end;
  Result := C.CallTool('read_memory', Args);
end;

function PayloadAddress(C: TMcpTestClient; const Name: string): string;
begin
  var Obj := SingleValueObject(C, 'get_variable', Name);
  try
    Result := Obj.GetValue<string>('address', '');
    Assert.IsTrue(Result <> '', Name + ' carries no address: ' + Obj.ToJSON);
  finally
    Obj.Free;
  end;
end;

procedure TMcpE2ETests.LongStrings_Default_TruncatedWithMarker_ListsUnchanged;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenLongStringSample(C, TargetDir);

    var Cut4096 := LongStrPattern(4096);
    AssertShowsText(SingleValue(C, 'get_variable', 'LongUnicode'), Cut4096 + ELLIPSIS + '(10000 chars total)', 'UnicodeString');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongWide'), Cut4096 + ELLIPSIS + '(5000 chars total)', 'WideString');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongAnsi'), Cut4096 + ELLIPSIS + '(5000 chars total)', 'AnsiString');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongRaw'), Cut4096 + ELLIPSIS + '(5000 chars total)', 'RawByteString');
    // The cut falls inside a two-byte UTF-8 sequence: it moves back to 4095.
    AssertShowsText(SingleValue(C, 'get_variable', 'LongUtf8'), LongStrUtf8Text(0) + ELLIPSIS + '(6095 chars total)', 'UTF8String');
    AssertShowsText(SingleValue(C, 'get_variable', 'PAnsi5000'), Cut4096 + ELLIPSIS + '(more than 4096 chars)', 'PAnsiChar 5000');
    AssertShowsText(SingleValue(C, 'get_variable', 'PWide5000'), Cut4096 + ELLIPSIS + '(more than 4096 chars)', 'PWideChar 5000');
    AssertShowsText(SingleValue(C, 'get_variable', 'PAnsi300'), LongStrPattern(300), 'PAnsiChar 300');
    AssertShowsText(SingleValue(C, 'get_variable', 'PWide300'), LongStrPattern(300), 'PWideChar 300');
    // Terminators in the last bytes before a PAGE_NOACCESS page.
    AssertShowsText(SingleValue(C, 'get_variable', 'EdgeAnsi'), 'edge', 'PAnsiChar at a page edge');
    AssertShowsText(SingleValue(C, 'get_variable', 'EdgeWide'), 'edge', 'PWideChar at a page edge');

    // A raised limit applies to that one request only.
    AssertShowsText(SingleValue(C, 'get_variable', 'LongUnicode', 20000), LongStrPattern(10000), 'raised limit');
    var Locals := C.CallTool('get_locals', nil);
    try
      var Row: TJSONObject;
      Assert.IsTrue(McpFindRow(Locals as TJSONArray, 'LongUnicode', Row), 'LongUnicode not in get_locals');
      AssertShowsText(Row.GetValue<string>('value', ''), Cut4096 + ELLIPSIS + '(10000 chars total)', 'get_locals after a raised get_variable');
    finally
      Locals.Free;
    end;
    var Snap := C.CallTool('get_compact_debug_snapshot', nil);
    try
      var Row: TJSONObject;
      Assert.IsTrue(McpFindRow((Snap as TJSONObject).GetValue('locals') as TJSONArray, 'LongAnsi', Row),
        'LongAnsi not in the snapshot locals');
      AssertShowsText(Row.GetValue<string>('value', ''), Cut4096 + ELLIPSIS + '(5000 chars total)', 'snapshot locals');
    finally
      Snap.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.LongStrings_MaxStringLength_ReturnsWholeValue_AndRefusesOutOfRange;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenLongStringSample(C, TargetDir);

    var Whole := SingleValue(C, 'get_variable', 'LongUnicode', 20000);
    AssertShowsText(Whole, LongStrPattern(10000), 'UnicodeString, limit 20000');
    Assert.IsFalse(Whole.Contains(ELLIPSIS + '('), 'a whole string carries no marker');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongUnicode', 5000),
      LongStrPattern(5000) + ELLIPSIS + '(10000 chars total)', 'UnicodeString, limit 5000');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongUnicode', MAX_STRING_LENGTH_CEILING_FOR_TESTS),
      LongStrPattern(10000), 'UnicodeString, limit at the ceiling');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongWide', 10000), LongStrPattern(5000), 'WideString');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongAnsi', 10000), LongStrPattern(5000), 'AnsiString');
    AssertShowsText(SingleValue(C, 'get_variable', 'LongRaw', 10000), LongStrPattern(5000), 'RawByteString');
    var Utf8Whole := SingleValue(C, 'get_variable', 'LongUtf8', 10000);
    AssertShowsText(Utf8Whole, ExpectedAnsiFamilyText(Utf8Whole, LongStrUtf8Text(1000)), 'UTF8String');
    AssertShowsText(SingleValue(C, 'get_variable', 'PAnsi5000', 10000), LongStrPattern(5000), 'PAnsiChar');
    AssertShowsText(SingleValue(C, 'get_variable', 'PWide5000', 10000), LongStrPattern(5000), 'PWideChar');

    // The string a called function returns goes through the same readers.
    AssertShowsText(SingleValue(C, 'evaluate_expression', 'LongTextOf(10000)'),
      LongStrPattern(4096) + ELLIPSIS + '(10000 chars total)', 'function result, default limit');
    AssertShowsText(SingleValue(C, 'evaluate_expression', 'LongTextOf(10000)', 10000),
      LongStrPattern(10000), 'function result, limit 10000');

    for var Tool in ['get_variable', 'evaluate_expression'] do
      for var Bad in ['0', '-5', '1048577', '1.5', '"100"', 'true'] do begin
        var R := CallSingleValue(C, Tool, 'LongUnicode', Bad);
        try
          Assert.IsTrue(R is TJSONString, Format('%s with maxStringLength=%s was not refused: %s',
            [Tool, Bad, Copy(R.ToJSON, 1, 200)]));
          Assert.IsTrue((R as TJSONString).Value.Contains('maxStringLength'),
            'the refusal does not name the argument: ' + (R as TJSONString).Value);
        finally
          R.Free;
        end;
      end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ReadMemory_LargeCount_TextFormats_PartialRead;

  function NumberValue(C: TMcpTestClient; const Name: string): UInt64;
  begin
    var Typed := SingleValue(C, 'get_variable', Name);
    var Text := Typed.Substring(Typed.IndexOf('>') + 1).Trim;
    var Digits := '';
    for var Ch in Text do begin
      if not CharInSet(Ch, ['0'..'9']) then
        Break;
      Digits := Digits + Ch;
    end;
    Assert.IsTrue(TryStrToUInt64(Digits, Result), Name + ' is not a number: ' + Text);
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenLongStringSample(C, TargetDir);

    // "hex" of a small block: exactly the fields it always had.
    var UnicodeAddr := PayloadAddress(C, 'LongUnicode');
    var Small := McpReadMemory(C, UnicodeAddr, 4, []) as TJSONObject;
    try
      Assert.AreEqual('61006200', Small.GetValue<string>('hex', ''), 'hex of "ab": ' + Small.ToJSON);
      for var Key in ['bytesRead', 'format', 'partial', 'text'] do
        Assert.IsNull(Small.GetValue(Key), Format('hex output gained "%s": %s', [Key, Small.ToJSON]));
    finally
      Small.Free;
    end;

    var Utf16 := McpReadMemory(C, UnicodeAddr, 20000, ['format', '"utf16"']) as TJSONObject;
    try
      Assert.AreEqual(LongStrPattern(10000), Utf16.GetValue<string>('text', ''), 'utf16 text of 20000 bytes');
      Assert.AreEqual(20000, Utf16.GetValue<Integer>('bytesRead', 0));
      Assert.AreEqual(10000, Utf16.GetValue<Integer>('chars', 0));
      Assert.AreEqual('utf16', Utf16.GetValue<string>('format', ''));
    finally
      Utf16.Free;
    end;
    var BigHex := McpReadMemory(C, UnicodeAddr, 20000, []) as TJSONObject;
    try
      Assert.AreEqual(40000, Length(BigHex.GetValue<string>('hex', '')), 'hex of 20000 bytes');
    finally
      BigHex.Free;
    end;

    var Utf8Addr := PayloadAddress(C, 'LongUtf8');
    var Utf8Cut := McpReadMemory(C, Utf8Addr, 4096, ['format', '"utf8"']) as TJSONObject;
    try
      Assert.AreEqual(LongStrUtf8Text(0), Utf8Cut.GetValue<string>('text', ''),
        'a block ending inside a UTF-8 sequence decodes up to the last whole character');
      Assert.AreEqual(4095, Utf8Cut.GetValue<Integer>('bytesDecoded', 0));
    finally
      Utf8Cut.Free;
    end;

    var AnsiAddr := PayloadAddress(C, 'LongAnsi');
    var Ansi := McpReadMemory(C, AnsiAddr, 5000, ['format', '"ansi"', 'codePage', '1252']) as TJSONObject;
    try
      Assert.AreEqual(LongStrPattern(5000), Ansi.GetValue<string>('text', ''));
      Assert.AreEqual(1252, Ansi.GetValue<Integer>('codePage', 0));
    finally
      Ansi.Free;
    end;
    var AnsiDefault := McpReadMemory(C, AnsiAddr, 10, ['format', '"ansi"']) as TJSONObject;
    try
      Assert.AreEqual(Integer(GetACP), AnsiDefault.GetValue<Integer>('codePage', 0),
        'the default code page is the system ANSI one, and says so');
    finally
      AnsiDefault.Free;
    end;

    var Stop8 := McpReadMemory(C, PayloadAddress(C, 'Ansi300'), 400,
      ['format', '"ansi"', 'stopAtNull', 'true']) as TJSONObject;
    try
      Assert.AreEqual(LongStrPattern(300), Stop8.GetValue<string>('text', ''));
      Assert.IsTrue(Stop8.GetValue<Boolean>('stoppedAtNull', False), Stop8.ToJSON);
    finally
      Stop8.Free;
    end;
    var Stop16 := McpReadMemory(C, PayloadAddress(C, 'Wide300'), 1000,
      ['format', '"utf16"', 'stopAtNull', 'true']) as TJSONObject;
    try
      Assert.AreEqual(LongStrPattern(300), Stop16.GetValue<string>('text', ''));
    finally
      Stop16.Free;
    end;

    // A block that runs into the PAGE_NOACCESS page: the readable 16 bytes come
    // back, with where the read stopped.
    var EdgeEnd := NumberValue(C, 'EdgeEnd');
    var Partial := McpReadMemory(C, Format('0x%x', [EdgeEnd - 16]), 64, []) as TJSONObject;
    try
      Assert.AreEqual(16, Partial.GetValue<Integer>('bytesRead', 0), Partial.ToJSON);
      Assert.AreEqual(32, Length(Partial.GetValue<string>('hex', '')));
      Assert.IsTrue(Partial.GetValue<Boolean>('partial', False));
      var FailedAt := Partial.GetValue<string>('failedAt', '');
      Assert.IsTrue(StrToUInt64('$' + FailedAt.Substring(2)) = EdgeEnd,
        Format('failedAt %s is not the first unreadable byte 0x%x', [FailedAt, EdgeEnd]));
    finally
      Partial.Free;
    end;
    var Unreadable := McpReadMemory(C, Format('0x%x', [EdgeEnd]), 16, []);
    try
      Assert.IsTrue(Unreadable is TJSONString, 'nothing readable is still an error: ' + Unreadable.ToJSON);
    finally
      Unreadable.Free;
    end;

    // The ceiling is accepted; whatever lies beyond the heap block comes back partial.
    var AtCeiling := McpReadMemory(C, UnicodeAddr, MAX_STRING_LENGTH_CEILING_FOR_TESTS, ['format', '"utf16"']);
    try
      Assert.IsTrue(AtCeiling is TJSONObject, 'count at the ceiling was refused: ' + Copy(AtCeiling.ToJSON, 1, 200));
    finally
      AtCeiling.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ReadMemory_InvalidArguments_Refused;

  procedure AssertRefused(C: TMcpTestClient; const Address: string; Count: Integer;
    const Extra: array of string; const Expected: string);
  begin
    var R := McpReadMemory(C, Address, Count, Extra);
    try
      Assert.IsTrue(R is TJSONString, Format('read_memory count=%d %s was not refused: %s',
        [Count, string.Join(' ', Extra), Copy(R.ToJSON, 1, 200)]));
      Assert.IsTrue((R as TJSONString).Value.Contains(Expected),
        Format('refusal "%s" does not mention "%s"', [(R as TJSONString).Value, Expected]));
    finally
      R.Free;
    end;
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    OpenLongStringSample(C, TargetDir);
    var Addr := PayloadAddress(C, 'LongUnicode');
    AssertRefused(C, Addr, 0, [], 'count');
    AssertRefused(C, Addr, MAX_STRING_LENGTH_CEILING_FOR_TESTS + 1, [], 'count');
    AssertRefused(C, Addr, 16, ['format', '"base64"'], 'format');
    AssertRefused(C, Addr, 16, ['format', '"utf8"', 'codePage', '1252'], 'codePage');
    AssertRefused(C, Addr, 16, ['format', '"ansi"', 'codePage', '70000'], 'codePage');
    AssertRefused(C, Addr, 16, ['format', '"ansi"', 'codePage', '1'], 'code page 1');
    AssertRefused(C, Addr, 16, ['stopAtNull', 'true'], 'stopAtNull');
    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.ToolSchemas_NoResultSizeMeta_MaxStringLengthOnSingleValueTools;

  function FindTool(Tools: TJSONArray; const Name: string): TJSONObject;
  begin
    for var T in Tools do
      if (T as TJSONObject).GetValue<string>('name', '') = Name then
        Exit(TJSONObject(T));
    Assert.Fail('tool not listed: ' + Name);
    Result := nil;
  end;

  function HasProperty(Tool: TJSONObject; const Prop: string): Boolean;
  begin
    var Props := (Tool.GetValue('inputSchema') as TJSONObject).GetValue('properties') as TJSONObject;
    Result := Props.GetValue(Prop) <> nil;
  end;

begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    var Resp := C.Call('tools/list', nil);
    try
      var Tools := (Resp.GetValue('result') as TJSONObject).GetValue('tools') as TJSONArray;
      // Declaring a result size would make Claude Code put up to 500 000
      // characters straight into the model's context instead of saving a large
      // result to a file. No tool may do it.
      for var T in Tools do begin
        var Meta := (T as TJSONObject).GetValue('_meta') as TJSONObject;
        Assert.IsTrue((Meta = nil) or (Meta.GetValue('anthropic/maxResultSizeChars') = nil),
          (T as TJSONObject).GetValue<string>('name', '') + ' declares a result size: ' + T.ToJSON);
      end;
      for var Name in ['get_variable', 'evaluate_expression'] do
        Assert.IsTrue(HasProperty(FindTool(Tools, Name), 'maxStringLength'), Name + ' lacks maxStringLength');
      for var Name in ['get_locals', 'expand_variable', 'get_compact_debug_snapshot'] do
        Assert.IsFalse(HasProperty(FindTool(Tools, Name), 'maxStringLength'), Name + ' must not take maxStringLength');
      for var Prop in ['format', 'codePage', 'stopAtNull'] do
        Assert.IsTrue(HasProperty(FindTool(Tools, 'read_memory'), Prop), 'read_memory lacks ' + Prop);
    finally
      Resp.Free;
    end;
  finally
    C.Free;
  end;
end;

{ Release of synthetic-call results: CallResultSample.dpr }

const
  CALLRES_SOURCE = 'CallResultSample.dpr';

// The Integer an expression evaluates to.
function EvaluatedInteger(C: TMcpTestClient; const Expression: string): Int64;
begin
  var Typed := SingleValue(C, 'evaluate_expression', Expression);
  // '1  (0x1)': the decimal rendering comes first.
  var Text := Typed.Substring(Typed.IndexOf('>') + 1).Trim.Split([' '])[0];
  Assert.IsTrue(TryStrToInt64(Text, Result),
    Format('%s did not evaluate to an integer: %s', [Expression, Typed]));
end;

procedure RunCallResultsReleasedWhenTheDebuggeeResumes(const McpExePath, TargetDir, Bitness: string);
begin
  var C := TMcpTestClient.Start(McpExePath);
  try
    C.Call('initialize', nil).Free;
    OpenSampleAt(C, TargetDir, Bitness, CALLRES_SOURCE, ['CALLRES_FIRST', 'CALLRES_SECOND']);
    var Context := Bitness + ': ';

    Assert.AreEqual<Int64>(1, EvaluatedInteger(C, 'TextRefCount()'), Context + 'string baseline');
    Assert.AreEqual<Int64>(2, EvaluatedInteger(C, 'VariantTextRefCount()'), Context + 'Variant string baseline');
    Assert.AreEqual<Int64>(1, EvaluatedInteger(C, 'IntfRefCount()'), Context + 'interface baseline');

    for var Round := 1 to 3 do
      Assert.IsTrue(SingleValue(C, 'evaluate_expression', 'SharedText()').Contains('tttt'),
        Context + 'SharedText() did not return the shared string');
    var IntfShown := '';
    for var Round := 1 to 2 do begin
      SingleValue(C, 'evaluate_expression', 'SharedVariant()');
      IntfShown := SingleValue(C, 'evaluate_expression', 'SharedIntf()');
    end;
    var LiteralAddress := '';
    var Literal := SingleValueObject(C, 'evaluate_expression', '''built-by-the-debugger''');
    try
      LiteralAddress := Literal.GetValue<string>('address', '');
    finally
      Literal.Free;
    end;
    Assert.IsTrue(LiteralAddress <> '', Context + 'a string literal carries no address');

    // Held while the stop lasts: the values are still displayed and expandable.
    // This is also what proves the counters see the calls at all.
    Assert.IsTrue(EvaluatedInteger(C, 'TextRefCount()') > 1, Context + 'the returned string holds no reference');
    Assert.IsTrue(EvaluatedInteger(C, 'VariantTextRefCount()') > 2, Context + 'the returned Variant holds no reference');
    Assert.IsTrue(EvaluatedInteger(C, 'IntfRefCount()') > 1, Context + 'the returned interface holds no reference');

    var Snap := C.CallTool('continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', TJSONObject(Snap).GetValue<string>('state', ''),
        Context + 'did not stop at CALLRES_SECOND: ' + Snap.ToJSON);
    finally
      Snap.Free;
    end;

    Assert.AreEqual<Int64>(1, EvaluatedInteger(C, 'TextRefCount()'), Context + 'returned strings were not released');
    Assert.AreEqual<Int64>(2, EvaluatedInteger(C, 'VariantTextRefCount()'), Context + 'returned Variants were not released');
    Assert.AreEqual<Int64>(1, EvaluatedInteger(C, 'IntfRefCount()'),
      Context + 'returned interfaces were not released; SharedIntf() showed ' + IntfShown);
    var Freed := McpReadMemory(C, LiteralAddress, 4, []);
    try
      Assert.IsTrue(Freed is TJSONString,
        Context + 'the string the debugger built is still mapped after the resume: ' + Freed.ToJSON);
    finally
      Freed.Free;
    end;

    C.CallTool('terminate_debuggee', nil).Free;
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.CallResults_ReleasedWhenTheDebuggeeResumes;
begin
  RunCallResultsReleasedWhenTheDebuggeeResumes(McpExe, TargetDir, 'Win64');
end;

procedure TMcpE2ETests.CallResults_Win32_ReleasedWhenTheDebuggeeResumes;
begin
  RunCallResultsReleasedWhenTheDebuggeeResumes(McpExe, TargetDir, 'Win32');
end;

{ Standard handles of a launched debuggee: StdioConsoleSample.dpr, StdioGuiSample.dpr }

// launch_debuggee with these exception filters; returns at the entry stop.
procedure LaunchStdioSample(C: TMcpTestClient; const Exe: string; const Filters: array of string);
begin
  var Args := TJSONObject.Create;
  Args.AddPair('program', Exe);
  var FilterArray := TJSONArray.Create;
  for var Filter in Filters do
    FilterArray.Add(Filter);
  Args.AddPair('exceptionFilters', FilterArray);
  var Entry := C.CallTool('launch_debuggee', Args);
  try
    Assert.IsTrue(Entry is TJSONObject, 'launch_debuggee failed: ' + Entry.ToJSON);
    Assert.AreEqual('stopped', TJSONObject(Entry).GetValue<string>('state', ''),
      'no entry stop: ' + Entry.ToJSON);
  finally
    Entry.Free;
  end;
end;

// continue_and_wait; the snapshot it returns (caller frees).
function ContinueToNextStop(C: TMcpTestClient): TJSONObject;
begin
  var Args := TJSONObject.Create;
  Args.AddPair('timeoutMs', TJSONNumber.Create(30000));
  var Reply := C.CallTool('continue_and_wait', Args);
  if Reply is TJSONObject then
    Exit(TJSONObject(Reply));
  var Text := Reply.ToJSON;
  Reply.Free;
  Assert.Fail('continue_and_wait returned no snapshot: ' + Text);
  Result := nil;
end;

// Everything get_debuggee_output returns, joined.
function DebuggeeOutputText(C: TMcpTestClient): string;
begin
  Result := '';
  var Output := C.CallTool('get_debuggee_output', nil);
  try
    Assert.IsTrue(Output is TJSONArray, 'get_debuggee_output returned no list: ' + Output.ToJSON);
    for var Item in TJSONArray(Output) do
      Result := Result + Item.Value;
  finally
    Output.Free;
  end;
end;

procedure TMcpE2ETests.Launch_Cwd_IsTheWorkingDirectoryOfTheProgram;
const
  SCRATCH_PREFIX = 'mcp_cwd_';

  function Slashed(const Path: string): string;
  begin
    Result := StringReplace(Path, '\', '/', [rfReplaceAll]);
  end;

begin
  var Exe := TargetDir + 'Win64\Debug\LaunchDirSample.exe';
  var Dir := ExcludeTrailingPathDelimiter(TargetDir);
  PurgeLeftoverTempDirs(SCRATCH_PREFIX);
  var Scratch := MakeTestScratchDir(SCRATCH_PREFIX);
  try
    var ConfigFile := TPath.Combine(Scratch, 'launch.json');
    TFile.WriteAllText(ConfigFile, '{ "configurations": [ { "type": "delphi", "name": "x", "program": "' +
      Slashed(Exe) + '", "cwd": "${workspaceFolder}" } ] }');
    var Target := TPath.Combine(Scratch, 'target.json');
    TFile.WriteAllText(Target, '{ "project_id": 7, "project": "LaunchDirSample", "kind": "program",' +
      ' "project_file": "' + Slashed(TargetDir) + 'LaunchDirSample.dproj", "executable": "' + Slashed(Exe) + '",' +
      ' "host_application": null, "platform": "Win64", "bitness": 64, "symbols": { "map": null, "rsm": null },' +
      ' "source_root": "' + Slashed(Dir) + '", "source_search_paths": [], "modules": [], "args": [], "warnings": [] }');
    var Stub := TPath.Combine(Scratch, 'ddk.cmd');
    TFile.WriteAllText(Stub, '@echo off' + sLineBreak + 'type "' + Target + '"' + sLineBreak);

    for var Tool in ['launch_debuggee', 'launch_from_config', 'launch_project'] do begin
      var Args := TJSONObject.Create;
      if Tool = 'launch_debuggee' then
        Args.AddPair('program', Exe).AddPair('cwd', Dir)
      else if Tool = 'launch_from_config' then
        Args.AddPair('configFile', ConfigFile).AddPair('workspaceFolder', Dir)
      else
        Args.AddPair('project', 'LaunchDirSample').AddPair('cwd', Dir);
      var C := TMcpTestClient.Start(McpExe, '--ddk-exe "' + Stub + '"');
      try
        C.Call('initialize', nil).Free;
        var Reply := C.CallTool(Tool, Args);
        try
          Assert.IsTrue(Reply is TJSONObject, Tool + ': ' + Reply.ToJSON);
        finally
          Reply.Free;
        end;
        C.CallTool('continue_and_wait', nil).Free;
        Assert.Contains(DebuggeeOutputText(C), 'cwd=' + Dir, Tool);

        var IsError: Boolean;
        var Missing := TargetDir + 'no such directory';
        var Answer := C.CallToolText('launch_debuggee',
          TJSONObject.Create.AddPair('program', Exe).AddPair('cwd', Missing), IsError);
        Assert.IsTrue(IsError, Answer);
        Assert.Contains(Answer, Missing);
      finally
        C.Free;
      end;
    end;
  finally
    DeleteTempDirWithRetry(Scratch);
  end;
end;

procedure TMcpE2ETests.ConsoleDebuggee_StdioIsCaptured_ProtocolStaysClean;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchStdioSample(C, TargetDir + 'Win64\Debug\StdioConsoleSample.exe', ['delphi']);

    // The last thing the program writes before the marker exception is a stdout
    // fragment with no line break. A reply that followed it on a shared channel
    // was one line the client could not parse, and this call never came back.
    var Stop := ContinueToNextStop(C);
    try
      Assert.AreEqual('exception', Stop.GetValue<string>('stopReason', ''), 'no stop at the marker: ' + Stop.ToJSON);
      Assert.AreEqual('EStdioSampleMarker', Stop.GetValue<string>('exception.class', ''),
        'stopped on something else: ' + Stop.ToJSON);
    finally
      Stop.Free;
    end;
    var UpToTheStop := DebuggeeOutputText(C);
    Assert.IsTrue(UpToTheStop.Contains('STDIO_SAMPLE_STDERR'), 'stderr was not captured: ' + UpToTheStop);
    Assert.IsTrue(UpToTheStop.Contains('STDIO_SAMPLE_PARTIAL'),
      'what the program wrote before the stop was not reported by then: ' + UpToTheStop);

    var Exited := ContinueToNextStop(C);
    try
      Assert.AreEqual('exited', Exited.GetValue<string>('state', ''), 'did not run to the end: ' + Exited.ToJSON);
    finally
      Exited.Free;
    end;
    var AfterTheStop := DebuggeeOutputText(C);
    // 0: stdin is the NUL device. The server's own stdin would have blocked the
    // read or handed it the client's next request.
    Assert.IsTrue(AfterTheStop.Contains('STDIN_BYTES=0'), 'stdin was not empty: ' + AfterTheStop);
    Assert.IsTrue(AfterTheStop.Contains('STDIO_SAMPLE_DONE'), 'the last line was lost: ' + AfterTheStop);
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.GuiDebuggee_KeepsNoStandardHandles;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    // "unhandled" alone: the marker exception is handled, so the run does not stop.
    LaunchStdioSample(C, TargetDir + 'Win64\Debug\StdioGuiSample.exe', ['unhandled']);
    var Exited := ContinueToNextStop(C);
    try
      Assert.AreEqual('exited', Exited.GetValue<string>('state', ''), 'did not run to the end: ' + Exited.ToJSON);
    finally
      Exited.Free;
    end;
    // The console twin's scenario, none of it visible: a GUI program has no
    // standard handles with or without a debugger, and the debugger gives it none.
    var Output := DebuggeeOutputText(C);
    Assert.IsFalse(Output.Contains('STDIO_SAMPLE'), 'a GUI debuggee was given standard handles: ' + Output);
  finally
    C.Free;
  end;
end;

procedure TMcpE2ETests.PauseAndWait_WhenAlreadyStopped_AnswerAtOnce;
const
  PROMPT_REPLY_MS = 5000;
begin
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchStdioSample(C, TargetDir + 'Win64\Debug\StdioGuiSample.exe', ['unhandled']);

    // Stopped at the entry. A timeout far above PROMPT_REPLY_MS, so an answer
    // that only comes when the wait expires is told apart from a prompt one.
    for var ToolName in ['pause_execution', 'wait_until_stopped'] do begin
      var Args := TJSONObject.Create;
      Args.AddPair('timeoutMs', TJSONNumber.Create(20000));
      var Started := GetTickCount64;
      var Reply := C.CallTool(ToolName, Args);
      try
        var ElapsedMs := GetTickCount64 - Started;
        Assert.IsTrue(Reply is TJSONObject, ToolName + ' returned no snapshot: ' + Reply.ToJSON);
        Assert.AreEqual('stopped', TJSONObject(Reply).GetValue<string>('state', ''), ToolName + ': ' + Reply.ToJSON);
        Assert.IsTrue(ElapsedMs < PROMPT_REPLY_MS,
          Format('%s took %d ms on a debuggee that was already stopped', [ToolName, ElapsedMs]));
      finally
        Reply.Free;
      end;
    end;

    // Nothing was left pending: the run goes on to the end without a stray pause.
    var Exited := ContinueToNextStop(C);
    try
      Assert.AreEqual('exited', Exited.GetValue<string>('state', ''), 'did not run to the end: ' + Exited.ToJSON);
    finally
      Exited.Free;
    end;
  finally
    C.Free;
  end;
end;

// Polls the session's status until it says that a step waits for symbols; the
// name of the module, '' when it never said so.
function ModuleTheStepWaitsFor(C: TMcpTestClient): string;
begin
  Result := '';
  var Deadline := GetTickCount64 + 10000;
  while (Result = '') and (GetTickCount64 < Deadline) do begin
    var Status := C.CallTool('get_debug_session_status', nil);
    try
      var Wait := (Status as TJSONObject).GetValue('waitingForSymbols');
      if (Wait is TJSONObject) and ((Status as TJSONObject).GetValue<string>('state', '') = 'running') then
        Result := TJSONObject(Wait).GetValue<string>('module', '');
    finally
      Status.Free;
    end;
    Sleep(20);
  end;
end;

// The step_into's id is SendTool's: its answer comes when the step stops.
function PlaceTheStepAnswers(C: TMcpTestClient; StepId: Integer): string;
begin
  var IsError: Boolean;
  var Text := C.ReadToolText(StepId, IsError);
  var Snapshot := TJSONObject.ParseJSONValue(Text);
  try
    if not (Snapshot is TJSONObject) then
      Exit(Text);
    var Stop := TJSONObject(Snapshot);
    Result := Format('%s/%s %s:%d', [Stop.GetValue<string>('state', ''), Stop.GetValue<string>('stopReason', ''),
      ExtractFileName(Stop.GetValue<string>('location.sourceFile', '')), Stop.GetValue<Integer>('location.line', 0)]);
  finally
    Snapshot.Free;
  end;
end;

procedure RunStepIntoAModuleStillBeingRead(const McpExe: string; Is64: Boolean; const Dir: string);
const
  SAMPLE_SOURCE = 'PendingStepSample.dpr';
  LIB_SOURCE    = 'PendingStepLib.dpr';

  procedure RunTo(C: TMcpTestClient; const Marker: string);
  begin
    var Line := PendingStepLine(SAMPLE_SOURCE, Marker);
    var Args := TJSONObject.Create;
    Args.AddPair('sourceFile', SAMPLE_SOURCE);
    Args.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', Args).Free;
    var Stop := ContinueToNextStop(C);
    try
      Assert.AreEqual(Line, Stop.GetValue<Integer>('location.line', -1), 'not stopped at ' + Marker + ': ' + Stop.ToJSON);
    finally
      Stop.Free;
    end;
    C.CallTool('remove_all_breakpoints', nil).Free;
  end;

begin
  CopyPendingStepSample(Is64, Dir);
  var Hold := TSymbolFileHold.Create(TPath.Combine(Dir, 'PendingStepLib.rsm'));
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchStdioSample(C, TPath.Combine(Dir, 'PendingStepSample.exe'), ['unhandled']);
    // No breakpoint is set while the DLL loads: this front end reads a module
    // with symbol files at once when there is one.
    RunTo(C, 'LIB_LOAD');
    C.CallTool('step_over', nil).Free;
    Assert.IsTrue(Hold.SomebodyWaits(10000), 'nobody opened the DLL''s .rsm');
    RunTo(C, 'CALL_ADD');

    var StepId := C.SendTool('step_into', nil);
    Assert.AreEqual('PendingStepLib', ModuleTheStepWaitsFor(C), 'the module the first step waits for');
    // The stop is the answer of the step_into, which is waiting for one.
    var Started := GetTickCount64;
    C.CallTool('pause_execution', nil).Free;
    var Paused := PlaceTheStepAnswers(C, StepId);
    Assert.IsTrue(Paused.StartsWith('stopped/pause'), 'the pause: ' + Paused);
    Assert.IsTrue(GetTickCount64 - Started < 5000, 'the pause was not prompt');

    StepId := C.SendTool('step_into', nil);
    Assert.AreEqual('PendingStepLib', ModuleTheStepWaitsFor(C), 'the module the second step waits for');
    Hold.Release;
    Assert.AreEqual(Format('stopped/step %s:%d', [LIB_SOURCE, PendingStepLine(LIB_SOURCE, 'LIB_ADD_FIRST')]),
      PlaceTheStepAnswers(C, StepId), 'where the step landed');
    C.CallTool('terminate_debuggee', nil).Free;
  finally
    Hold.Free;
    C.Free;
  end;
end;

procedure TMcpE2ETests.StepInto_AModuleStillBeingRead_SaysSoAndEntersIt;
begin
  for var Is64 in [True, False] do begin
    var Dir := MakeTestScratchDir('pendingstepmcp');
    try
      RunStepIntoAModuleStillBeingRead(McpExe, Is64, Dir);
    finally
      DeleteTempDirWithRetry(Dir);
    end;
  end;
end;

procedure TMcpE2ETests.ConsoleDebuggee_OutputOfAnEvaluatedCall_IsReported;
const
  BULK_BYTES     = 100000;  // well past the 64 KB the stdio pipe holds
  WATCHDOG_MS    = 8000;    // RunMethodCall's REMOTE_CALL_TIMEOUT_MS
begin
  var Line := MarkerLine('StdioSampleCore.pas', 'STDIO_EVAL');
  Assert.IsTrue(Line > 0, 'marker {BP:STDIO_EVAL} not found in StdioSampleCore.pas');
  var C := TMcpTestClient.Start(McpExe);
  try
    C.Call('initialize', nil).Free;
    // "unhandled" alone: no stop at the marker exception, only at the breakpoint.
    LaunchStdioSample(C, TargetDir + 'Win64\Debug\StdioConsoleSample.exe', ['unhandled']);
    var BpArgs := TJSONObject.Create;
    BpArgs.AddPair('sourceFile', 'StdioSampleCore.pas');
    BpArgs.AddPair('line', TJSONNumber.Create(Line));
    C.CallTool('set_breakpoint', BpArgs).Free;
    var Stop := ContinueToNextStop(C);
    try
      Assert.AreEqual(Line, Stop.GetValue<Integer>('location.line', -1), 'not stopped at the marker: ' + Stop.ToJSON);
    finally
      Stop.Free;
    end;
    DebuggeeOutputText(C);  // what the program wrote before the stop

    var EvalArgs := TJSONObject.Create;
    EvalArgs.AddPair('expression', Format('WriteBulkOutput(%d)', [BULK_BYTES]));
    var Started := GetTickCount64;
    var Reply := C.CallTool('evaluate_expression', EvalArgs);
    try
      var ElapsedMs := GetTickCount64 - Started;
      Assert.IsTrue(Reply is TJSONObject, 'evaluate_expression returned no object: ' + Reply.ToJSON);
      Assert.IsTrue(TJSONObject(Reply).GetValue<Boolean>('success', False), 'the call failed: ' + Reply.ToJSON);
      Assert.IsTrue(TJSONObject(Reply).GetValue<string>('value', '').Contains(IntToStr(BULK_BYTES)),
        'unexpected result: ' + Reply.ToJSON);
      Assert.IsTrue(ElapsedMs < WATCHDOG_MS div 2,
        Format('the call took %d ms: it waited on a full pipe until the watchdog', [ElapsedMs]));
    finally
      Reply.Free;
    end;

    var Output := DebuggeeOutputText(C);
    Assert.IsTrue(Output.Contains(StringOfChar('x', BULK_BYTES) + 'STDIO_BULK_END'),
      Format('the call''s stdout did not arrive whole (%d characters)', [Output.Length]));
    Assert.IsTrue(Output.Contains('STDIO_BULK_ODS'), 'the call''s OutputDebugString text was lost');

    // The program itself is unaffected: it runs on to the end.
    var Exited := ContinueToNextStop(C);
    try
      Assert.AreEqual('exited', Exited.GetValue<string>('state', ''), 'did not run to the end: ' + Exited.ToJSON);
    finally
      Exited.Free;
    end;
  finally
    C.Free;
  end;
end;

{ TMcpExceptionRulesTests }

const
  // What TestTarget `--run-exception-test` raises and catches (TestTargetCore.pas).
  EXC_TEST_MESSAGE = 'exc-test';
  EXC_TEST_UNIT    = 'TestTargetCore';
  EXC_TEST_MARKER  = 'EXC_RAISE';

function ExcRulesRepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function ExcRulesMcpExe: string;
begin
  Result := ExcRulesRepoRoot + 'MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe';
end;

function ExcRulesTargetDir: string;
begin
  Result := ExcRulesRepoRoot + 'DebuggerTests\TestTarget\';
end;

function ExcRulesTargetExe: string;
begin
  Result := ExcRulesTargetDir + 'Win64\Debug\TestTarget.exe';
end;

// One rule as the JSON text of an array, for exceptionRules / set_exception_rules.
function OneRule(const Action: string): TJSONArray;
begin
  Result := TJSONObject.ParseJSONValue(
    Format('[{"message": "%s", "action": "%s"}]', [EXC_TEST_MESSAGE, Action])) as TJSONArray;
end;

function ArgsWith(const Key: string; Value: TJSONValue): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair(Key, Value);
end;

// launch_debuggee of `--run-exception-test`, with Extra's pairs added (Extra is
// consumed). Returns the reply; the caller frees it.
function LaunchExceptionTest(C: TMcpTestClient; Extra: TJSONObject = nil): TJSONValue;
begin
  var Args := TJSONObject.Create;
  Args.AddPair('program', ExcRulesTargetExe);
  Args.AddPair('sourceRoot', ExcRulesTargetDir);
  Args.AddPair('args', '--run-exception-test');
  if Extra <> nil then begin
    for var Pair in Extra do
      Args.AddPair(Pair.JsonString.Value, Pair.JsonValue.Clone as TJSONValue);
    Extra.Free;
  end;
  Result := C.CallTool('launch_debuggee', Args);
end;

procedure AssertEntryStop(Reply: TJSONValue);
begin
  try
    Assert.IsTrue(Reply is TJSONObject, 'the launch failed: ' + Reply.ToJSON);
    Assert.AreEqual('stopped', TJSONObject(Reply).GetValue<string>('state', ''), 'no entry stop: ' + Reply.ToJSON);
  finally
    Reply.Free;
  end;
end;

procedure LaunchExceptionTestToEntry(C: TMcpTestClient; Extra: TJSONObject = nil);
begin
  AssertEntryStop(LaunchExceptionTest(C, Extra));
end;

procedure AssertRunsToTheEnd(C: TMcpTestClient; const Context: string);
begin
  var Snap := ContinueToNextStop(C);
  try
    Assert.AreEqual('exited', Snap.GetValue<string>('state', ''), Context + ': ' + Snap.ToJSON);
  finally
    Snap.Free;
  end;
end;

procedure AssertStopsOnTheException(C: TMcpTestClient; const Context: string);
begin
  var Snap := ContinueToNextStop(C);
  try
    Assert.AreEqual('exception', Snap.GetValue<string>('stopReason', ''), Context + ': ' + Snap.ToJSON);
    Assert.AreEqual(EXC_TEST_MESSAGE, Snap.GetValue<string>('exception.message', ''), Context + ': ' + Snap.ToJSON);
  finally
    Snap.Free;
  end;
  C.CallTool('terminate_debuggee', nil).Free;
end;

// get_exception_log; the caller frees the result.
function ExceptionLog(C: TMcpTestClient): TJSONObject;
begin
  var Reply := C.CallTool('get_exception_log', nil);
  if Reply is TJSONObject then
    Exit(TJSONObject(Reply));
  var Text := Reply.ToJSON;
  Reply.Free;
  Assert.Fail('get_exception_log returned no object: ' + Text);
  Result := nil;
end;

// The single entry of the log, asserted to be the exc-test exception.
function SingleExcTestEntry(Log: TJSONObject): TJSONObject;
begin
  var Entries := Log.GetValue('entries') as TJSONArray;
  Assert.IsNotNull(Entries, 'no entries: ' + Log.ToJSON);
  Assert.AreEqual(1, Entries.Count, 'one exception expected: ' + Log.ToJSON);
  Result := Entries.Items[0] as TJSONObject;
  Assert.AreEqual('Exception', Result.GetValue<string>('exceptionClass', ''), Log.ToJSON);
  Assert.AreEqual(EXC_TEST_MESSAGE, Result.GetValue<string>('message', ''), Log.ToJSON);
end;

function ToolText(C: TMcpTestClient; const Tool: string): string;
begin
  var Reply := C.CallTool(Tool, nil);
  try
    Result := Reply.ToJSON;
  finally
    Reply.Free;
  end;
end;

// ruleCount of get_exception_rules: the rules the session runs under.
function SessionRuleCount(C: TMcpTestClient): Integer;
begin
  var Reply := C.CallTool('get_exception_rules', nil);
  try
    Assert.IsTrue(Reply is TJSONObject, 'get_exception_rules: ' + Reply.ToJSON);
    Result := TJSONObject(Reply).GetValue<Integer>('ruleCount', -1);
  finally
    Reply.Free;
  end;
end;

function RuleText(const Action: string): string;
begin
  Result := Format('[{"message": "%s", "action": "%s"}]', [EXC_TEST_MESSAGE, Action]);
end;

procedure TMcpExceptionRulesTests.Setup;
begin
  FScratch := MakeTestScratchDir('McpExcRules_');
end;

procedure TMcpExceptionRulesTests.TearDown;
begin
  DeleteTempDirWithRetry(FScratch);
end;

function TMcpExceptionRulesTests.ScratchFile(const Name, Text: string): string;
begin
  Result := TPath.Combine(FScratch, Name);
  TFile.WriteAllText(Result, Text);
end;


procedure TMcpExceptionRulesTests.LaunchRule_LogStack_RecordsStructuredEntryWithoutStopping;
begin
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchExceptionTestToEntry(C, ArgsWith('exceptionRules', OneRule('logStack')));
    AssertRunsToTheEnd(C, 'a logStack rule must not stop the debuggee');

    var Log := ExceptionLog(C);
    try
      var Entry := SingleExcTestEntry(Log);
      Assert.AreEqual('logStack', Entry.GetValue<string>('action', ''), Log.ToJSON);
      Assert.AreEqual('0x0EEDFADE', Entry.GetValue<string>('code', ''), 'a Delphi raise: ' + Log.ToJSON);
      Assert.IsTrue(Entry.GetValue<Boolean>('firstChance', False), Log.ToJSON);
      Assert.AreEqual(0, Log.GetValue<Integer>('dropped', -1), Log.ToJSON);
      Assert.IsTrue(Entry.GetValue('raiseSite') is TJSONObject, 'no raise site: ' + Log.ToJSON);

      // The raising frame is in the frames, as data an agent reads without parsing.
      var Frames := Entry.GetValue('frames') as TJSONArray;
      Assert.IsTrue((Frames <> nil) and (Frames.Count > 0), 'no frames: ' + Log.ToJSON);
      var RaiseLine := 0;
      var Lines := TFile.ReadAllLines(ExcRulesTargetDir + EXC_TEST_UNIT + '.pas');
      for var I := 0 to High(Lines) do
        if Lines[I].Contains('{BP:' + EXC_TEST_MARKER + '}') then
          RaiseLine := I + 1;
      Assert.IsTrue(RaiseLine > 0, 'marker not found');
      var Found := False;
      for var Item in Frames do begin
        var Frame := Item as TJSONObject;
        if SameText(Frame.GetValue<string>('unit', ''), EXC_TEST_UNIT) and
           (Frame.GetValue<Integer>('line', 0) = RaiseLine) then
          Found := True;
      end;
      Assert.IsTrue(Found, Format('no frame at %s:%d: %s', [EXC_TEST_UNIT, RaiseLine, Log.ToJSON]));
    finally
      Log.Free;
    end;

    // Drained: a second call returns nothing new.
    var Again := ExceptionLog(C);
    try
      Assert.AreEqual(0, (Again.GetValue('entries') as TJSONArray).Count, Again.ToJSON);
    finally
      Again.Free;
    end;

    // The text form is debugger output, not the program's.
    Assert.IsTrue(ToolText(C, 'get_debugger_output').Contains('[Exception] Exception: exc-test'),
      'the logged exception is missing from the debugger output');
    Assert.IsFalse(DebuggeeOutputText(C).Contains('[Exception]'),
      'the logged exception is still mixed into the program''s output');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.SetExceptionRules_OnTheLiveSession_TakesEffect;
begin
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchExceptionTestToEntry(C);
    Assert.AreEqual(0, SessionRuleCount(C), 'no session rules before the call');

    var Reply := C.CallTool('set_exception_rules', ArgsWith('rules', OneRule('log')));
    try
      Assert.IsTrue(Reply is TJSONObject, 'set_exception_rules failed: ' + Reply.ToJSON);
    finally
      Reply.Free;
    end;
    Assert.AreEqual(1, SessionRuleCount(C), 'the session rule is not reported');
    AssertRunsToTheEnd(C, 'the log rule set on the live session must not stop the debuggee');

    var Log := ExceptionLog(C);
    try
      var Entry := SingleExcTestEntry(Log);
      Assert.AreEqual('log', Entry.GetValue<string>('action', ''), Log.ToJSON);
      Assert.IsNull(Entry.GetValue('frames'), 'a log rule records no stack: ' + Log.ToJSON);
    finally
      Log.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.SetExceptionRules_MalformedRule_RefusedAndNothingChanged;
begin
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchExceptionTestToEntry(C, ArgsWith('exceptionRules', OneRule('log')));

    // "clas" would have been a rule with no class criterion: a match for everything.
    var Bad := TJSONObject.ParseJSONValue('[{"clas": "EAbort", "action": "break"}]') as TJSONArray;
    var Reply := C.CallTool('set_exception_rules', ArgsWith('rules', Bad));
    try
      Assert.IsTrue(Reply is TJSONString, 'a malformed rule was accepted: ' + Reply.ToJSON);
      Assert.Contains(Reply.Value, 'unknown key "clas"');
    finally
      Reply.Free;
    end;
    Reply := C.CallTool('set_exception_rules', ArgsWith('rules',
      TJSONObject.ParseJSONValue('[{"message": "x", "action": "stop"}]')));
    try
      Assert.IsTrue(Reply is TJSONString, 'an invalid action was accepted: ' + Reply.ToJSON);
      Assert.Contains(Reply.Value, '"action"');
    finally
      Reply.Free;
    end;

    Assert.AreEqual(1, SessionRuleCount(C), 'a refused call changed the rules in force');
    AssertRunsToTheEnd(C, 'the launch rule must still apply');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.LaunchRule_Malformed_RefusesTheLaunch;
begin
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Reply := LaunchExceptionTest(C, ArgsWith('exceptionRules',
      TJSONObject.ParseJSONValue('[{"message": "x", "messageRegex": "(", "action": "log"}]')));
    try
      Assert.IsTrue(Reply is TJSONString, 'a launch with an invalid regex was accepted: ' + Reply.ToJSON);
      Assert.Contains(Reply.Value, 'messageRegex');
    finally
      Reply.Free;
    end;
    Assert.IsTrue(ToolText(C, 'get_debug_session_status').Contains('"none"'),
      'a refused launch started a debuggee anyway');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.LaunchRulesFile_ReadOnceByTheCall;
begin
  var RulesFile := ScratchFile('agent-rules.json', '{ "exceptionRules": ' + RuleText('log') + ' }');
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchExceptionTestToEntry(C, ArgsWith('exceptionRulesFile', TJSONString.Create(RulesFile)));
    Assert.AreEqual(1, SessionRuleCount(C), 'the rules file was not read');
    // Read by the launch call, and never again: the server does not watch it.
    TFile.WriteAllText(RulesFile, RuleText('break'));
    AssertRunsToTheEnd(C, 'the rules file was re-read after the call that named it');
    var Log := ExceptionLog(C);
    try
      SingleExcTestEntry(Log);
    finally
      Log.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.SetExceptionRules_FromARulesFile;
begin
  var RulesFile := ScratchFile('agent-rules.json', RuleText('log'));   // the bare-array shape
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    LaunchExceptionTestToEntry(C);
    var Reply := C.CallTool('set_exception_rules', ArgsWith('rulesFile', TJSONString.Create(RulesFile)));
    try
      Assert.IsTrue(Reply is TJSONObject, 'set_exception_rules failed: ' + Reply.ToJSON);
      Assert.AreEqual(1, TJSONObject(Reply).GetValue<Integer>('ruleCount', -1), Reply.ToJSON);
    finally
      Reply.Free;
    end;
    AssertRunsToTheEnd(C, 'the rule read from the file did not apply');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.InlineRulesAndRulesFileTogether_Refused;
begin
  var RulesFile := ScratchFile('agent-rules.json', RuleText('log'));
  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Extra := ArgsWith('exceptionRules', OneRule('log'));
    Extra.AddPair('exceptionRulesFile', RulesFile);
    var Reply := LaunchExceptionTest(C, Extra);
    try
      Assert.IsTrue(Reply is TJSONString, 'a launch with both was accepted: ' + Reply.ToJSON);
      Assert.Contains(Reply.Value, 'not both');
    finally
      Reply.Free;
    end;

    LaunchExceptionTestToEntry(C);
    var Args := ArgsWith('rules', OneRule('log'));
    Args.AddPair('rulesFile', RulesFile);
    Reply := C.CallTool('set_exception_rules', Args);
    try
      Assert.IsTrue(Reply is TJSONString, 'set_exception_rules with both was accepted: ' + Reply.ToJSON);
      Assert.Contains(Reply.Value, 'not both');
    finally
      Reply.Free;
    end;
    Reply := C.CallTool('set_exception_rules', nil);
    try
      Assert.IsTrue(Reply is TJSONString, 'set_exception_rules with neither was accepted: ' + Reply.ToJSON);
    finally
      Reply.Free;
    end;
    Assert.AreEqual(0, SessionRuleCount(C), 'a refused call changed the rules in force');
    AssertStopsOnTheException(C, 'no rule may be in force');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.ProjectRuleFiles_OfTheDdkProject_AreNotRead;
begin
  // What ddk.exe would say about TestTarget, with the project file in the scratch
  // directory and both of VS Code's project rule files next to it.
  var DdkProject := TPath.Combine(FScratch, 'TestTarget.dproj');
  for var Suffix in ['.ExceptionSettings.json', '.ExceptionSettings.local.json'] do
    TFile.WriteAllText(ChangeFileExt(DdkProject, Suffix), '{ "exceptionRules": ' + RuleText('ignore') + ' }');
  var Slashed := StringReplace(ExcRulesTargetExe, '\', '/', [rfReplaceAll]);
  var Target :=
    '{ "project_id": 7, "project": "TestTarget", "kind": "program",' +
    '  "project_file": "' + StringReplace(DdkProject, '\', '/', [rfReplaceAll]) + '",' +
    '  "executable": "' + Slashed + '", "host_application": null,' +
    '  "platform": "Win64", "bitness": 64,' +
    '  "symbols": { "map": "' + ChangeFileExt(Slashed, '.map') + '", "rsm": "' + ChangeFileExt(Slashed, '.rsm') + '" },' +
    '  "source_root": "' + StringReplace(ExcludeTrailingPathDelimiter(ExcRulesTargetDir), '\', '/', [rfReplaceAll]) + '",' +
    '  "source_search_paths": [], "modules": [], "args": [], "warnings": [] }';
  var Fixture := ScratchFile('target.json', Target);
  var Stub := ScratchFile('ddk.cmd', '@echo off' + sLineBreak + 'type "' + Fixture + '"' + sLineBreak);

  var C := TMcpTestClient.Start(ExcRulesMcpExe, '--ddk-exe "' + Stub + '"');
  try
    C.Call('initialize', nil).Free;
    var Args := ArgsWith('project', TJSONString.Create('TestTarget'));
    Args.AddPair('args', '--run-exception-test');
    AssertEntryStop(C.CallTool('launch_project', Args));
    Assert.AreEqual(0, SessionRuleCount(C), 'rules were taken from the project''s VS Code files');
    AssertStopsOnTheException(C, 'the project''s VS Code rule files decided an MCP session');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.ProjectRuleFiles_OfTheLaunchConfig_AreNotRead;
begin
  var ProjectFile := TPath.Combine(FScratch, 'RulesFixture.dpr');
  TFile.WriteAllText(ChangeFileExt(ProjectFile, '.ExceptionSettings.json'), RuleText('ignore'));
  var Config := TJSONObject.Create;
  try
    var Entry := TJSONObject.Create;
    Entry.AddPair('type', 'delphi');
    Entry.AddPair('request', 'launch');
    Entry.AddPair('name', 'rules fixture');
    Entry.AddPair('program', ExcRulesTargetExe);
    Entry.AddPair('sourceRoot', ExcRulesTargetDir);
    Entry.AddPair('args', TJSONArray.Create.Add('--run-exception-test'));
    Entry.AddPair('delphiProjectFile', ProjectFile);
    Config.AddPair('configurations', TJSONArray.Create.Add(Entry));
    ScratchFile('launch.json', Config.ToJSON);
  finally
    Config.Free;
  end;

  var C := TMcpTestClient.Start(ExcRulesMcpExe);
  try
    C.Call('initialize', nil).Free;
    AssertEntryStop(C.CallTool('launch_from_config',
      ArgsWith('configFile', TJSONString.Create(TPath.Combine(FScratch, 'launch.json')))));
    Assert.AreEqual(0, SessionRuleCount(C), 'rules were taken from the project''s VS Code files');
    AssertStopsOnTheException(C, 'the rule file next to delphiProjectFile decided an MCP session');
  finally
    C.Free;
  end;
end;

procedure TMcpExceptionRulesTests.MachineWideRuleFile_IsNotRead;
begin
  // The server would find the machine-wide file through USERPROFILE; point that
  // at a profile of this test's own, holding a rule that would hide the exception.
  var Profile := TPath.Combine(FScratch, 'profile');
  TDirectory.CreateDirectory(TPath.Combine(Profile, '.DelphiWinDebugger'));
  TFile.WriteAllText(TPath.Combine(Profile, '.DelphiWinDebugger\exceptionRules.json'),
    '{ "exceptionRules": ' + RuleText('ignore') + ' }');
  var SavedProfile := GetEnvironmentVariable('USERPROFILE');
  SetEnvironmentVariable('USERPROFILE', PChar(Profile));
  try
    var C := TMcpTestClient.Start(ExcRulesMcpExe);
    try
      C.Call('initialize', nil).Free;
      LaunchExceptionTestToEntry(C);
      Assert.AreEqual(0, SessionRuleCount(C), 'rules were taken from the machine-wide file');
      AssertStopsOnTheException(C, 'the machine-wide VS Code rule file decided an MCP session');
    finally
      C.Free;
    end;
  finally
    SetEnvironmentVariable('USERPROFILE', PChar(SavedProfile));
  end;
end;


{ ---- Coverage through the MCP server (TMcpCoverageTests) ------------------ }

const
  COV_SAMPLE_SOURCE = 'ProfilerSample.dpr';
  COV_MAX_MARK      = 127;
  COV_WAIT_MS       = 30000;
  // The two header lines every table that states a percentage starts with
  // (after the session line). Pinned here: an agent must be told what the
  // total is the total of, in these words.
  COV_TOTAL_LINE =
    'total = lines with code in scope found in the measured modules (no reference: code that no ' +
    'measured module links is not in the total)';
  COV_LEGEND_LINE =
    'hits are exact counts, except "N+" = ran, at least N times (no counting probe fits the line; exactCounts ' +
    'counts it); line coverage, not branch coverage';

type
  // What ProfilerSample writes about itself (`-out <file>`).
  TCovRecord = record
    Valid: Boolean;
    Sink:  string;
    Ran:   array[0..COV_MAX_MARK] of Boolean;
  end;

  // A program started by the test itself, with no debugger.
  TCovChild = record
    Info: TProcessInformation;
    function Start(const Exe, Args: string): Boolean;
    function WaitForTheEnd(TimeoutMs: Cardinal; out ExitCode: DWORD): Boolean;
    procedure Close;
  end;

var
  GCovReference: array[Boolean] of TCovRecord;

function TCovChild.Start(const Exe, Args: string): Boolean;
var
  SI: TStartupInfo;
begin
  SI := Default(TStartupInfo);
  SI.cb := SizeOf(SI);
  Info := Default(TProcessInformation);
  var CmdLine := '"' + Exe + '" ' + Args;
  UniqueString(CmdLine);
  Result := CreateProcess(nil, PChar(CmdLine), nil, nil, False, 0, nil, nil, SI, Info);
end;

function TCovChild.WaitForTheEnd(TimeoutMs: Cardinal; out ExitCode: DWORD): Boolean;
begin
  ExitCode := DWORD(-1);
  Result := WaitForSingleObject(Info.hProcess, TimeoutMs) = WAIT_OBJECT_0;
  if Result then
    GetExitCodeProcess(Info.hProcess, ExitCode);
end;

procedure TCovChild.Close;
begin
  if Info.hProcess = 0 then
    Exit;
  // Still there: the test is over either way. TerminateProcess only asks.
  if WaitForSingleObject(Info.hProcess, 0) <> WAIT_OBJECT_0 then begin
    TerminateProcess(Info.hProcess, 9);
    WaitForSingleObject(Info.hProcess, 5000);
  end;
  CloseHandle(Info.hThread);
  CloseHandle(Info.hProcess);
  Info := Default(TProcessInformation);
end;

function CovRepoRoot: string;
begin
  Result := ExpandFileName(ExtractFilePath(ParamStr(0)) + '..\..\..\');
end;

function CovTargetDir: string;
begin
  Result := CovRepoRoot + 'DebuggerTests\TestTarget\';
end;

function CovBits(Is64: Boolean): string;
begin
  Result := 'Win32';
  if Is64 then
    Result := 'Win64';
end;

// A fixture of DebuggerTests\TestTarget, for one bitness.
function CovFixture(const Name: string; Is64: Boolean): string;
begin
  Result := CovTargetDir + CovBits(Is64) + '\Debug\' + Name;
  Assert.IsTrue(FileExists(Result), 'fixture missing at ' + Result + ' -- run build_and_run.bat');
end;

function CovMcpExe: string;
begin
  Result := CovRepoRoot + 'MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe';
end;

function CovJson(const Text: string): TJSONObject;
begin
  var Value := TJSONObject.ParseJSONValue(Text);
  if not (Value is TJSONObject) then begin
    Value.Free;
    raise Exception.Create('not a JSON object: ' + Text);
  end;
  Result := TJSONObject(Value);
end;

// A string as a JSON literal, quotes included.
function CovQ(const S: string): string;
begin
  var Literal := TJSONString.Create(S);
  try
    Result := Literal.ToJSON;
  finally
    Literal.Free;
  end;
end;

// 1-based number of the first line of a file that contains Fragment, from
// line From on; 0 when none.
function CovLineOf(const SourcePath, Fragment: string; From: Integer = 1): Integer;
begin
  Result := 0;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(SourcePath);
    for var I := From - 1 to Lines.Count - 1 do
      if Lines[I].Contains(Fragment) then
        Exit(I + 1);
  finally
    Lines.Free;
  end;
end;

function CovMarker(const SourceName, Marker: string): Integer;
begin
  Result := CovLineOf(CovTargetDir + SourceName, '{BP:' + Marker + '}');
  Assert.IsTrue(Result > 0, Format('marker %s not found in %s', [Marker, SourceName]));
end;

// Source line of every `Ran(n)` / `RanByAThread(n)` statement of
// ProfilerSample, by n; 0 where there is none. Each stands alone on its line.
function CovMarkLines: TArray<Integer>;
begin
  SetLength(Result, COV_MAX_MARK + 1);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(CovTargetDir + COV_SAMPLE_SOURCE);
    for var I := 0 to Lines.Count - 1 do begin
      var Text := Lines[I].Trim;
      var Rest := '';
      if Text.StartsWith('Ran(') then
        Rest := Text.Substring(4)
      else if Text.StartsWith('RanByAThread(') then
        Rest := Text.Substring(13)
      else
        Continue;
      var Mark := StrToIntDef(Rest.Substring(0, Rest.IndexOf(')')), -1);
      if (Mark < 0) or (Mark > COV_MAX_MARK) then
        Continue;
      Result[Mark] := I + 1;
    end;
  finally
    Lines.Free;
  end;
end;

function CovReadRecord(const Path: string): TCovRecord;
begin
  Result := Default(TCovRecord);
  if not FileExists(Path) then
    Exit;
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    for var Line in Lines do begin
      var Split := Line.IndexOf('=');
      if Split < 0 then
        Continue;
      var Name := Line.Substring(0, Split);
      var Value := Line.Substring(Split + 1);
      if Name = 'sink' then begin
        Result.Sink  := Value;
        Result.Valid := True;
        Continue;
      end;
      var Mark := StrToIntDef(Name, -1);
      if (Mark >= 0) and (Mark <= COV_MAX_MARK) then
        Result.Ran[Mark] := Value = '1';
    end;
  finally
    Lines.Free;
  end;
end;

// What the default scenario of ProfilerSample writes when nothing touches the
// program: measured once per bitness, with no debugger at all.
function CovReference(Is64: Boolean; const ScratchDir: string): TCovRecord;
begin
  if GCovReference[Is64].Valid then
    Exit(GCovReference[Is64]);
  var OutFile := TPath.Combine(ScratchDir, 'reference_' + CovBits(Is64) + '.txt');
  var Child: TCovChild;
  Assert.IsTrue(Child.Start(CovFixture('ProfilerSample.exe', Is64), '-out "' + OutFile + '"'),
    'the undebugged reference run did not start');
  try
    var ExitCode: DWORD;
    Assert.IsTrue(Child.WaitForTheEnd(30000, ExitCode) and (ExitCode = 0),
      Format('the undebugged reference run did not end normally (exit code %d)', [Integer(ExitCode)]));
  finally
    Child.Close;
  end;
  GCovReference[Is64] := CovReadRecord(OutFile);
  Assert.IsTrue(GCovReference[Is64].Valid, 'the reference run wrote no record');
  Result := GCovReference[Is64];
end;

// A tool that must succeed, as text.
function CovTool(C: TMcpTestClient; const Name: string; Args: TJSONObject): string;
begin
  var IsError: Boolean;
  Result := C.CallToolText(Name, Args, IsError);
  Assert.IsFalse(IsError, Format('%s answered an error: %s', [Name, Result]));
end;

// A tool that must succeed with a JSON object (caller frees).
function CovToolJson(C: TMcpTestClient; const Name: string; Args: TJSONObject): TJSONObject;
begin
  Result := CovJson(CovTool(C, Name, Args));
end;

// A tool that must be refused; the reason.
function CovToolError(C: TMcpTestClient; const Name: string; Args: TJSONObject): string;
begin
  var IsError: Boolean;
  Result := C.CallToolText(Name, Args, IsError);
  Assert.IsTrue(IsError, Format('%s was expected to be refused and answered: %s', [Name, Result]));
end;

function CovSessionArg(const SessionId: string): TJSONObject;
begin
  Result := TJSONObject.Create;
  if SessionId <> '' then
    Result.AddPair('sessionId', SessionId);
end;

// launch_debuggee arguments for a fixture: source root = the fixtures' folder,
// every exception filter off (the fixtures raise on purpose), and the
// collection when ProfileJson is given.
function CovLaunchArgs(const Exe, ProgramArgs: string; const ProfileJson: string = ''): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('program', Exe);
  Result.AddPair('sourceRoot', CovTargetDir);
  if ProgramArgs <> '' then
    Result.AddPair('args', ProgramArgs);
  Result.AddPair('exceptionFilters', TJSONArray.Create);
  if ProfileJson <> '' then
    Result.AddPair('profile', CovJson(ProfileJson));
end;

function CovState(C: TMcpTestClient): string;
begin
  var Status := CovToolJson(C, 'get_debug_session_status', nil);
  try
    Result := Status.GetValue<string>('state', '');
  finally
    Status.Free;
  end;
end;

// Waits until every module of the collection is armed in full: on a 32-bit
// target the bodies of anonymous methods follow once the MAP that names them
// is indexed, and a test that compares line for line must not run past them.
procedure CovWaitUntilArmed(C: TMcpTestClient);
begin
  var Deadline := GetTickCount64 + COV_WAIT_MS;
  var Last := '';
  repeat
    var Status := CovToolJson(C, 'profile_status', nil);
    try
      Last := Status.ToJSON;
      Assert.AreEqual('collecting', Status.GetValue<string>('state', ''), 'the collection is not running: ' + Last);
      if Status.GetValue<Integer>('pending', -1) = 0 then
        Exit;
    finally
      Status.Free;
    end;
    Sleep(50);
  until GetTickCount64 > Deadline;
  Assert.Fail('some module never finished arming: ' + Last);
end;

// Waits until the hits of the running collection stop growing (the program is
// parked in a wait); returns them.
function CovWaitForHitsToSettle(C: TMcpTestClient; AtLeast: Integer): Integer;
begin
  var Deadline := GetTickCount64 + COV_WAIT_MS;
  var Last := -1;
  var Since := GetTickCount64;
  repeat
    var Status := CovToolJson(C, 'profile_status', nil);
    try
      Result := Status.GetValue<Integer>('hits', 0);
    finally
      Status.Free;
    end;
    if Result <> Last then begin
      Last := Result;
      Since := GetTickCount64;
    end else if (Result >= AtLeast) and (GetTickCount64 - Since >= 500) then
      Exit;
    Sleep(100);
  until GetTickCount64 > Deadline;
  Assert.Fail(Format('the hits never settled above %d (last %d)', [AtLeast, Last]));
end;

// profile_annotate_source as line -> hits text: '' for a line without code,
// '0' for one that did not run, '1+' ... for one that did. Caller frees.
function CovParseAnnotate(const Text: string): TDictionary<Integer, string>;
begin
  Result := TDictionary<Integer, string>.Create;
  var InTable := False;
  for var Line in Text.Split([#13#10]) do begin
    if not InTable then begin
      InTable := Line = '  line   hits  source';
      Continue;
    end;
    var Number := StrToIntDef(Copy(Line, 1, 6).Trim, 0);
    if Number > 0 then
      Result.AddOrSetValue(Number, Copy(Line, 8, 6).Trim);
  end;
end;

function CovAnnotate(C: TMcpTestClient; const SourceFile: string;
  const SessionId: string = ''): TDictionary<Integer, string>;
begin
  var Args := CovSessionArg(SessionId);
  Args.AddPair('sourceFile', SourceFile);
  var Text := CovTool(C, 'profile_annotate_source', Args);
  Result := CovParseAnnotate(Text);
  Assert.IsTrue(Result.Count > 0, 'profile_annotate_source listed no line: ' + Text);
end;

// The hits text of one line: '?' when the listing does not have the line.
function CovHits(Annotated: TDictionary<Integer, string>; Line: Integer): string;
begin
  if not Annotated.TryGetValue(Line, Result) then
    Result := '?';
end;

function CovRan(const Hits: string): Boolean;
begin
  Result := (Hits <> '') and (Hits <> '0') and (Hits <> '?');
end;

// A line that ran once: counted, "1"; on a one-shot (no counting form fits it), "1+".
function CovRanOnce(const Hits: string): Boolean;
begin
  Result := (Hits = '1') or (Hits = '1+');
end;

// A line that ran once in each of two runs of a session: the counts summed,
// "2"; on one-shots, one per run, "2+".
function CovReadsTwice(const Hits: string): Boolean;
begin
  Result := (Hits = '2') or (Hits = '2+');
end;

// The lines / covered figures of the summary row whose name ends with Name.
function CovSummaryRow(const Table, Name: string; out Lines, Covered: Integer): Boolean;
begin
  Lines := -1;
  Covered := -1;
  for var Line in Table.Split([#13#10]) do begin
    if not Line.ToLower.EndsWith(Name.ToLower) then
      Continue;
    var Match := TRegEx.Match(Line, '^\s*(\d+)\s+(\d+)\s+\S+\s');
    if not Match.Success then
      Continue;
    Lines   := StrToInt(Match.Groups[1].Value);
    Covered := StrToInt(Match.Groups[2].Value);
    Exit(True);
  end;
  Result := False;
end;

// Every line number a coverage_uncovered table lists, ranges expanded.
function CovUncoveredLines(const Table: string): TList<Integer>;
begin
  Result := TList<Integer>.Create;
  for var Line in Table.Split([#13#10]) do begin
    var Match := TRegEx.Match(Line, '^\s*\d+\s+\d+\s+\d+\s\s.+: ([0-9, \-]+)$');
    if not Match.Success then
      Continue;
    for var Part in Match.Groups[1].Value.Split([',']) do begin
      var Range := Part.Trim.Split(['-']);
      var First := StrToInt(Range[0]);
      var Last := First;
      if Length(Range) > 1 then
        Last := StrToInt(Range[1]);
      for var L := First to Last do
        Result.Add(L);
    end;
  end;
end;

function CovLinesOf(const Text: string): TArray<string>;
begin
  Result := Text.Split([#13#10]);
end;

{ TMcpCoverageTests }

procedure TMcpCoverageTests.Setup;
begin
  FProblems := '';
  FScratch := MakeTestScratchDir('McpCoverage_');
  FSavedRoot := GetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT');
  // Inherited by every server this test starts: nothing goes into the user's
  // own sessions root.
  SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', PChar(TPath.Combine(FScratch, 'sessions')));
end;

procedure TMcpCoverageTests.TearDown;
begin
  if FSavedRoot <> '' then
    SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', PChar(FSavedRoot))
  else
    SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', nil);
  DeleteTempDirWithRetry(FScratch);
end;

// Bitness-parameterised tests collect their problems: both executables have
// one name, and a first failure must not hide the other bitness (docs/TRAPS.md).
procedure TMcpCoverageTests.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + sLineBreak + '  - ' + Problem;
end;

procedure TMcpCoverageTests.AssertNoProblems;
begin
  Assert.IsTrue(FProblems = '', 'problems:' + FProblems);
end;

procedure TMcpCoverageTests.ToolList_HasTheCoverageTools_TheProfileOption_AndTheWorkflow;
const
  COVERAGE_TOOLS: array[0..26] of string = ('profile_start', 'profile_stop', 'profile_status', 'profile_sessions',
    'coverage_summary', 'coverage_uncovered', 'profile_annotate_source', 'profile_report',
    // increment 8: the collection lifecycle
    'profile_run', 'profile_wait', 'profile_pause', 'profile_resume', 'profile_clear', 'profile_snapshot',
    'profile_archive', 'profile_archives', 'profile_rename_session', 'profile_delete_session',
    'coverage_reference', 'coverage_diff',
    // increment 13: sampling
    'profile_hotspots', 'profile_flat', 'profile_tree', 'profile_callers', 'profile_callees', 'profile_threads',
    // increment 14: routine timing
    'profile_timings');
  LAUNCHERS: array[0..5] of string = ('launch_debuggee', 'launch_project', 'launch_from_config',
    'attach_to_process', 'attach_to_project', 'attach_from_config');
  // What the twenty-seven tools and the six `profile` properties add to tools/list,
  // and what `instructions` adds to initialize, in characters of JSON: an agent
  // reads all of it at the start of every session, whether it profiles or not.
  // Measured at 17587 and 2198 once a project is a .dproj (platform, config,
  // delphi and hostApplication on profile_run and coverage_reference, the
  // project tools in the instructions); before that 17135 and 2187 (increment 15: level on profile_start and
  // profile_run, line timing in the annotate description and the
  // instructions; increment 14: 16874 and 2129, profile_timings, mode "timing" in
  // the descriptions and the instructions; increment 13: 16247 and 2026, six
  // sampling tools, mode and intervalMs on profile_start and profile_run,
  // sampling in the instructions; increment 11: 13142 and 1776; increment 8: 12896 and 1688; increment 7,
  // with eight tools: 6124 and 1250); the budgets leave room for a sentence,
  // not for a paragraph.
  SCHEMA_BUDGET_CHARS       = 17800;
  INSTRUCTIONS_BUDGET_CHARS = 2200;
  TOOL_COUNT                = 81;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    var Init := C.Call('initialize', nil);
    try
      var Instructions := (Init.GetValue('result') as TJSONObject).GetValue<string>('instructions', '');
      for var Word in ['set_breakpoint', 'continue_and_wait', 'profile_start', 'profile_stop', 'coverage_summary',
                       'coverage_uncovered', 'profile_annotate_source', 'profile_report', 'profile_sessions',
                       '"mode":"coverage"', 'sourceRoot', 'profile_run', 'profile_wait', 'waitSeconds', 'appendTo',
                       'coverage_reference', 'not branch coverage', 'one waiting call at a time',
                       'mode "sampling"', 'profile_hotspots', 'profile_tree', 'mode "timing"', 'profile_timings'] do
        Check(Instructions.Contains(Word), 'initialize.instructions does not mention ' + Word);
      Check(Length(Instructions) <= INSTRUCTIONS_BUDGET_CHARS, Format('initialize.instructions has %d characters, ' +
        'budget %d', [Length(Instructions), INSTRUCTIONS_BUDGET_CHARS]));
    finally
      Init.Free;
    end;

    var Listed := C.Call('tools/list', nil);
    try
      var Tools := (Listed.GetValue('result') as TJSONObject).GetValue('tools') as TJSONArray;
      var Added := 0;
      var Found := '';
      for var Item in Tools do begin
        var Tool := Item as TJSONObject;
        var Name := Tool.GetValue<string>('name', '');
        for var Wanted in COVERAGE_TOOLS do
          if Name = Wanted then begin
            Found := Found + ' ' + Name;
            Inc(Added, Length(Tool.ToJSON));
          end;
        for var Launcher in LAUNCHERS do begin
          if Name <> Launcher then
            Continue;
          var Properties := (Tool.GetValue('inputSchema') as TJSONObject).GetValue('properties') as TJSONObject;
          var Profile := Properties.GetValue('profile') as TJSONObject;
          Check(Profile <> nil, Name + ' has no profile property');
          if Profile = nil then
            Continue;
          Check(Profile.GetValue<string>('type', '') = 'object', Name + ': profile is not declared an object');
          var Text := Profile.GetValue<string>('description', '');
          Check(Text.Contains('"mode":"coverage"'), Name + ': the profile description does not show the object');
          // Only where it can be needed: the attach tools.
          Check(Text.Contains('acceptBreakpointBytesLeftBehind') = Name.StartsWith('attach_'),
            Name + ': acceptBreakpointBytesLeftBehind is named on the wrong kind of tool');
          Inc(Added, Length('"profile":' + Profile.ToJSON));
        end;
      end;
      for var Wanted in COVERAGE_TOOLS do
        Check((Found + ' ').Contains(' ' + Wanted + ' '), 'tools/list has no ' + Wanted);
      // The number the README and the release notes state.
      Check(Tools.Count = TOOL_COUNT, Format('tools/list has %d tools, the documents say %d', [Tools.Count,
        TOOL_COUNT]));
      Check(Added <= SCHEMA_BUDGET_CHARS, Format('the coverage tools add %d characters to tools/list, budget %d',
        [Added, SCHEMA_BUDGET_CHARS]));
      // A budget nothing could exceed pins nothing.
      Check(Added * 10 >= SCHEMA_BUDGET_CHARS * 8, Format('the coverage tools add only %d characters; lower the ' +
        'budget (%d) to what they need', [Added, SCHEMA_BUDGET_CHARS]));
    finally
      Listed.Free;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.CompareSampleWithItsOwnRecord(Is64, AtLaunch: Boolean);
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  if AtLaunch then
    Caption := Caption + ' armed with the launch'
  else
    Caption := Caption + ' started at the entry stop';
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, Format('record_%s_%d.txt', [CovBits(Is64), Ord(AtLaunch)]));
  var Reference := CovReference(Is64, FScratch);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var ProfileJson := '';
    if AtLaunch then
      ProfileJson := '{"mode":"coverage"}';
    var Entry := CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-out "' + OutFile + '"', ProfileJson));
    try
      Assert.AreEqual('stopped', Entry.GetValue<string>('state', ''), Caption + ': no entry stop: ' + Entry.ToJSON);
      // The entry stop names the collection, so an agent that only debugs
      // still learns one is running.
      Check((Entry.GetValue('profile') <> nil) = AtLaunch, Caption + ': the entry snapshot ' +
        'names a collection exactly when one was armed with the launch: ' + Entry.ToJSON);
    finally
      Entry.Free;
    end;
    if not AtLaunch then
      CovToolJson(C, 'profile_start', nil).Free;
    CovWaitUntilArmed(C);

    var Armed := CovToolJson(C, 'profile_status', nil);
    try
      Check(Armed.GetValue<Boolean>('armedAtLaunch', not AtLaunch) = AtLaunch, Caption + ': armedAtLaunch is wrong');
      Check(Armed.GetValue<Integer>('probes', 0) > 160, Caption + ': too few probes: ' + Armed.ToJSON);
      // Every probe is a counting site in the program or a one-shot (armed or
      // fired); most are counting sites.
      var Forms := Armed.GetValue('probeForms') as TJSONObject;
      var CountingSites := 0;
      var OneShots := -1;
      if Forms <> nil then begin
        CountingSites := Forms.GetValue<Integer>('retargetedCall', 0) + Forms.GetValue<Integer>('jump', 0) +
          Forms.GetValue<Integer>('callForm', 0) + Forms.GetValue<Integer>('entered', 0);
        OneShots := Forms.GetValue<Integer>('oneShot', -1);
      end;
      Check(CountingSites + OneShots = Armed.GetValue<Integer>('probes', 0), Caption + ': counting sites + one-shots ' +
        'is not the number of probes: ' + Armed.ToJSON);
      Check(CountingSites > 3 * OneShots, Caption + ': too few counting sites: ' + Armed.ToJSON);
      var Modules := Armed.GetValue('modules') as TJSONArray;
      Check((Modules <> nil) and (Modules.Count = 1) and
        ((Modules.Items[0] as TJSONObject).GetValue<string>('name', '') = 'profilersample.exe') and
        ((Modules.Items[0] as TJSONObject).GetValue<string>('state', '') = 'armed'),
        Caption + ': the executable is not the one armed module: ' + Armed.ToJSON);
    finally
      Armed.Free;
    end;

    // A collection asks about every module that loads, the system's own
    // included; none of them is announced as lacking debug information for it.
    var Output := CovTool(C, 'get_debugger_output', nil);
    for var Module in ['user32.dll', 'oleaut32.dll'] do
      Check(not Output.Contains('No debug info for module ' + Module), Caption + ': the collection made the ' +
        'debugger announce ' + Module + ' as a module without debug information');

    // The program ends by itself, and the collection with it.
    var Ended := CovToolJson(C, 'continue_and_wait', nil);
    try
      Check(Ended.GetValue<string>('state', '') = 'exited', Caption + ': the program did not run to its end: ' +
        Ended.ToJSON);
      var Named := Ended.GetValue('profile') as TJSONObject;
      Check((Named <> nil) and (Named.GetValue<string>('state', '') = 'ready'),
        Caption + ': the snapshot of the exit does not say the collection is ready: ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;

    var StatusLines := -1;
    var StatusCovered := -1;
    var Database := '';
    var Status := CovToolJson(C, 'profile_status', nil);
    try
      Check(Status.GetValue<string>('state', '') = 'ready', Caption + ': not ready: ' + Status.ToJSON);
      Check(Status.GetValue<string>('endedBy', '') = 'the program ended', Caption + ': ended by "' +
        Status.GetValue<string>('endedBy', '') + '"');
      StatusLines   := Status.GetValue<Integer>('lines', -1);
      StatusCovered := Status.GetValue<Integer>('linesCovered', -1);
      Database      := Status.GetValue<string>('database', '');
    finally
      Status.Free;
    end;

    // The program is its own witness: it computed what an undisturbed run computes.
    var Written := CovReadRecord(OutFile);
    Assert.IsTrue(Written.Valid, Caption + ': the program wrote no record');
    Check(Written.Sink = Reference.Sink, Format('%s: the program computed %s, an undisturbed run computes %s',
      [Caption, Written.Sink, Reference.Sink]));

    // profile_annotate_source, line for line: the lines that ran AND the ones
    // that did not.
    var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
    var Uncovered: TList<Integer> := nil;
    try
      var Marks := CovMarkLines;
      var Compared := 0;
      var Counted := 0;
      var LowerBounds := 0;
      for var Mark := 0 to COV_MAX_MARK do begin
        if Marks[Mark] = 0 then
          Continue;
        var Hits := CovHits(Annotated, Marks[Mark]);
        if (Hits = '') or (Hits = '?') then begin
          Check(False, Format('%s: line %d (mark %d) is not measured', [Caption, Marks[Mark], Mark]));
          Continue;
        end;
        Inc(Compared);
        if CovRan(Hits) and not Written.Ran[Mark] then
          Check(False, Format('%s: line %d (mark %d) reads %s, the program says it did not run',
            [Caption, Marks[Mark], Mark, Hits]));
        if Written.Ran[Mark] and not CovRan(Hits) then
          Check(False, Format('%s: the program ran line %d (mark %d), it reads %s',
            [Caption, Marks[Mark], Mark, Hits]));
        // Counting probes: a line that ran reads its count, unless no counting
        // form fits it (then a one-shot: "1+").
        if CovRan(Hits) and Hits.EndsWith('+') then
          Inc(LowerBounds)
        else if CovRan(Hits) then
          Inc(Counted);
      end;
      Check(Compared >= 40, Format('%s: only %d marks were compared: the test exercised nothing', [Caption, Compared]));
      Check(Counted > 3 * LowerBounds, Format('%s: %d marked line(s) counted, %d read "N+": the lines are not counted',
        [Caption, Counted, LowerBounds]));

      // The other three tools say the same as the annotated file.
      var CodeLines := 0;
      var RanLines := 0;
      for var Pair in Annotated do begin
        if Pair.Value = '' then
          Continue;
        Inc(CodeLines);
        if CovRan(Pair.Value) then
          Inc(RanLines);
      end;
      Check((StatusLines = CodeLines) and (StatusCovered = RanLines), Format('%s: profile_status says %d of %d ' +
        'lines, the annotated source %d of %d', [Caption, StatusCovered, StatusLines, RanLines, CodeLines]));

      var ByFileArgs := TJSONObject.Create;
      ByFileArgs.AddPair('by', 'file');
      var ByFile := CovTool(C, 'coverage_summary', ByFileArgs);
      var Lines, Covered: Integer;
      Check(CovSummaryRow(ByFile, '\' + COV_SAMPLE_SOURCE, Lines, Covered) and (Lines = CodeLines) and
        (Covered = RanLines), Format('%s: coverage_summary by file says %d of %d, the annotated source %d of %d',
        [Caption, Covered, Lines, RanLines, CodeLines]));
      Check(CovSummaryRow(ByFile, 'TOTAL (session)', Lines, Covered) and (Lines = CodeLines) and
        (Covered = RanLines), Caption + ': the TOTAL row of coverage_summary is not the session''s total');

      var UncoveredArgs := TJSONObject.Create;
      UncoveredArgs.AddPair('file', COV_SAMPLE_SOURCE);
      UncoveredArgs.AddPair('top', TJSONNumber.Create(0));
      var UncoveredText := CovTool(C, 'coverage_uncovered', UncoveredArgs);
      Uncovered := CovUncoveredLines(UncoveredText);
      // Every line that did not run is listed, and no line that ran is.
      for var Pair in Annotated do begin
        if Pair.Value = '0' then
          Check(Uncovered.Contains(Pair.Key), Format('%s: line %d did not run and coverage_uncovered omits it',
            [Caption, Pair.Key]));
        if CovRan(Pair.Value) then
          Check(not Uncovered.Contains(Pair.Key), Format('%s: line %d ran and coverage_uncovered lists it',
            [Caption, Pair.Key]));
      end;
      Check(UncoveredText.Contains(Format('uncovered: %d line(s) in ', [CodeLines - RanLines])),
        Format('%s: coverage_uncovered does not count %d uncovered lines: %s', [Caption, CodeLines - RanLines,
          CovLinesOf(UncoveredText)[3]]));

      var Report := CovTool(C, 'profile_report', nil);
      Check(Report.Contains(Format('lines=%d covered=%d ', [CodeLines, RanLines])), Caption +
        ': profile_report has other totals: ' + Report);
      Check(Report.Contains('database=' + Database) and FileExists(Database), Caption +
        ': profile_report does not name the database that exists: ' + Database);
      Check(Report.Contains(' exit=0 ') and Report.Contains('(the program ended)'), Caption +
        ': profile_report does not say the run ended with exit code 0: ' + Report);
    finally
      Uncovered.Free;
      Annotated.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCoverageTests.ArmedWithTheLaunch_AgreesWithTheProgramsOwnRecord_LineForLine;
begin
  for var Is64 in [True, False] do
    CompareSampleWithItsOwnRecord(Is64, True);
  AssertNoProblems;
end;

procedure TMcpCoverageTests.StartedAtTheEntryStop_AgreesWithTheProgramsOwnRecord_LineForLine;
begin
  for var Is64 in [True, False] do
    CompareSampleWithItsOwnRecord(Is64, False);
  AssertNoProblems;
end;

procedure TMcpCoverageTests.StartupFixture(Is64: Boolean);
type
  TPlace = record
    Source, Marker: string;
    // Runs before the executable's entry point: the start-up of the DLL.
    BeforeEntry: Boolean;
    // Never runs.
    Never: Boolean;
  end;
const
  PLACES: array[0..10] of TPlace = (
    (Source: 'CoverageStartLib.dpr';      Marker: 'CS_LIB_START';     BeforeEntry: True;  Never: False),
    (Source: 'CoverageStartLibUnit.pas';  Marker: 'CS_LIB_UNIT_INIT'; BeforeEntry: True;  Never: False),
    (Source: 'CoverageStartPkgUnit.pas';  Marker: 'CS_PKG_INIT';      BeforeEntry: False; Never: False),
    (Source: 'CoverageStartUnit.pas';     Marker: 'CS_EXE_INIT';      BeforeEntry: False; Never: False),
    (Source: 'CoverageStartSample.dpr';   Marker: 'CS_MAIN';          BeforeEntry: False; Never: False),
    (Source: 'CoverageStartLib.dpr';      Marker: 'CS_LIB_FUNC';      BeforeEntry: False; Never: False),
    (Source: 'CoverageStartLibUnit.pas';  Marker: 'CS_LIB_UNIT_FUNC'; BeforeEntry: False; Never: False),
    (Source: 'CoverageStartPkgUnit.pas';  Marker: 'CS_PKG_FUNC';      BeforeEntry: False; Never: False),
    (Source: 'CoverageStartUnit.pas';     Marker: 'CS_EXE_NEVER';     BeforeEntry: False; Never: True),
    (Source: 'CoverageStartPkgUnit.pas';  Marker: 'CS_PKG_NEVER';     BeforeEntry: False; Never: True),
    (Source: 'CoverageStartSample.dpr';   Marker: 'CS_MAIN_WRONG';    BeforeEntry: False; Never: True));
begin
  var Exe := CovFixture('CoverageStartSample.exe', Is64);
  for var AtLaunch in [True, False] do begin
    var Caption := 'CoverageStartSample ' + CovBits(Is64);
    if AtLaunch then
      Caption := Caption + ' armed with the launch'
    else
      Caption := Caption + ' started at the entry stop';
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      var ProfileJson := '';
      if AtLaunch then
        ProfileJson := '{"mode":"coverage"}';
      var Entry := CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '', ProfileJson));
      try
        Assert.AreEqual('stopped', Entry.GetValue<string>('state', ''), Caption + ': no entry stop: ' + Entry.ToJSON);
      finally
        Entry.Free;
      end;
      if not AtLaunch then
        CovToolJson(C, 'profile_start', nil).Free;
      CovWaitUntilArmed(C);

      // All three modules are measured, in both cases: at the entry stop the
      // package and the DLL are mapped already.
      var Status := CovToolJson(C, 'profile_status', nil);
      try
        var Text := Status.ToJSON;
        for var Module in ['coveragestartsample.exe', 'coveragestartpkg.bpl', 'coveragestartlib.dll'] do
          Check(Text.Contains(Format('{"name":"%s","state":"armed"', [Module])), Format('%s: %s is not armed: %s',
            [Caption, Module, Text]));
      finally
        Status.Free;
      end;

      var Ended := CovToolJson(C, 'continue_and_wait', nil);
      try
        Check(Ended.GetValue<string>('state', '') = 'exited', Caption + ': the program did not end: ' + Ended.ToJSON);
      finally
        Ended.Free;
      end;
      // The program checks its own sum: a start-up line run twice, or not at
      // all, ends it with exit code 3.
      var Report := CovTool(C, 'profile_report', nil);
      Check(Report.Contains(' exit=0 '), Caption + ': the program did not end with exit code 0: ' + Report);

      var Files := TObjectDictionary<string, TDictionary<Integer, string>>.Create([doOwnsValues]);
      try
        for var Place in PLACES do begin
          var Annotated: TDictionary<Integer, string>;
          if not Files.TryGetValue(Place.Source, Annotated) then begin
            Annotated := CovAnnotate(C, Place.Source);
            Files.Add(Place.Source, Annotated);
          end;
          var Hits := CovHits(Annotated, CovMarker(Place.Source, Place.Marker));
          // The start-up of the DLL ran before the entry stop: only a
          // collection armed with the launch has seen it. Started at the
          // entry stop those lines have code, a probe, and no hit.
          // Each of these lines runs once: counted, "1"; on a one-shot, "1+".
          var Expected := '1';
          if Place.Never or (Place.BeforeEntry and not AtLaunch) then
            Expected := '0';
          Check((Hits = Expected) or ((Expected = '1') and (Hits = '1+')), Format('%s: %s reads "%s", expected "%s"',
            [Caption, Place.Marker, Hits, Expected]));
        end;
      finally
        Files.Free;
      end;
    finally
      C.Free;
    end;
  end;
end;

procedure TMcpCoverageTests.StartupCode_IsSeenFromTheEntryStop_AndADllsStartUpOnlyFromTheLaunch;
begin
  for var Is64 in [True, False] do
    StartupFixture(Is64);
  AssertNoProblems;
end;

procedure TMcpCoverageTests.PackageLoadedAtRunTime(Is64: Boolean);
const
  CORE = 'TestTargetCore.pas';
begin
  var Caption := 'TestHost + TestSubject.bpl ' + CovBits(Is64);
  var Host := CovRepoRoot + 'DebuggerTests\TestHost\' + CovBits(Is64) + '\Debug\TestHost.exe';
  Assert.IsTrue(FileExists(Host), 'fixture missing at ' + Host);
  var EvalLine := CovMarker(CORE, 'EVAL_BODY');
  // Three statements behind the breakpoint, in the same routine.
  var NextLine := EvalLine + 1;
  var FreeLine := CovLineOf(CovTargetDir + CORE, 'W.Free;', EvalLine);
  Assert.IsTrue((FreeLine > NextLine) and (FreeLine - EvalLine <= 4), 'the fixture changed behind EVAL_BODY');

  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // The package is not there yet: it is loaded by the host at run time, and
    // armed at its load event.
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Host, '', '{"mode":"coverage","name":"package"}')).Free;
    var Bp := TJSONObject.Create;
    Bp.AddPair('sourceFile', CORE);
    Bp.AddPair('line', TJSONNumber.Create(EvalLine));
    CovTool(C, 'set_breakpoint', Bp);
    var Routine := '';
    var Stop := CovToolJson(C, 'continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', Stop.GetValue<string>('state', ''), Caption + ': no stop in the package: ' + Stop.ToJSON);
      Routine := (Stop.GetValue('location') as TJSONObject).GetValue<string>('function', '');
    finally
      Stop.Free;
    end;

    var Status := CovToolJson(C, 'profile_status', nil);
    try
      var Found := False;
      for var Item in Status.GetValue('modules') as TJSONArray do begin
        var Module := Item as TJSONObject;
        if Module.GetValue<string>('name', '') <> 'testsubject.bpl' then
          Continue;
        Found := True;
        Check(Module.GetValue<string>('state', '') = 'armed', Caption + ': the package is not armed: ' + Module.ToJSON);
        Check(Module.GetValue<Integer>('probes', 0) > 500, Caption + ': too few probes in the package: ' + Module.ToJSON);
        Check(Module.GetValue<Integer>('loads', 0) = 1, Caption + ': the package was not armed at its one load: ' +
          Module.ToJSON);
      end;
      Check(Found, Caption + ': the package is not among the measured modules: ' + Status.ToJSON);
    finally
      Status.Free;
    end;

    // Read WHILE the program is stopped: the query writes what was recorded
    // so far into the database first. The statements behind the breakpoint
    // have code and have not run.
    var RoutineArgs := TJSONObject.Create;
    RoutineArgs.AddPair('sourceFile', CORE);
    RoutineArgs.AddPair('routine', Routine);
    var AtTheStop := CovParseAnnotate(CovTool(C, 'profile_annotate_source', RoutineArgs));
    try
      Check(CovRanOnce(CovHits(AtTheStop, EvalLine - 1)), Format('%s: the line before the breakpoint reads "%s"',
        [Caption, CovHits(AtTheStop, EvalLine - 1)]));
      Check(CovHits(AtTheStop, NextLine) = '0', Format('%s: at the stop, the line behind the breakpoint reads "%s"',
        [Caption, CovHits(AtTheStop, NextLine)]));
      Check(CovHits(AtTheStop, FreeLine) = '0', Format('%s: at the stop, line %d reads "%s"',
        [Caption, FreeLine, CovHits(AtTheStop, FreeLine)]));
      // The routine filter narrows the listing to that routine.
      Check((AtTheStop.Count > 5) and (AtTheStop.Count < 80), Format('%s: the routine filter listed %d lines',
        [Caption, AtTheStop.Count]));
    finally
      AtTheStop.Free;
    end;

    // The debugger stays usable while the collection runs: one stop further.
    Bp := TJSONObject.Create;
    Bp.AddPair('sourceFile', CORE);
    Bp.AddPair('line', TJSONNumber.Create(FreeLine));
    CovTool(C, 'set_breakpoint', Bp);
    Stop := CovToolJson(C, 'continue_and_wait', nil);
    try
      Check(Stop.GetValue<string>('state', '') = 'stopped', Caption + ': no second stop: ' + Stop.ToJSON);
    finally
      Stop.Free;
    end;
    var Evaluated := TJSONObject.Create;
    Evaluated.AddPair('expression', 'W.FValue');
    var Value := CovTool(C, 'evaluate_expression', Evaluated);
    Check(Value.Contains('42'), Caption + ': evaluate_expression during a collection answered ' + Value);

    var Stopped := CovToolJson(C, 'profile_stop', nil);
    try
      Check(Stopped.GetValue<string>('state', '') = 'ready', Caption + ': profile_stop: ' + Stopped.ToJSON);
    finally
      Stopped.Free;
    end;
    RoutineArgs := TJSONObject.Create;
    RoutineArgs.AddPair('sourceFile', CORE);
    RoutineArgs.AddPair('routine', Routine);
    var OneStopLater := CovParseAnnotate(CovTool(C, 'profile_annotate_source', RoutineArgs));
    try
      Check(CovRanOnce(CovHits(OneStopLater, NextLine)), Format('%s: one stop later, the line behind the first ' +
        'breakpoint reads "%s"', [Caption, CovHits(OneStopLater, NextLine)]));
    finally
      OneStopLater.Free;
    end;

    // The scope is the source root: the package's units are under it, the
    // host's program file is not, so the host is not a measured module.
    var ByModuleArgs := TJSONObject.Create;
    ByModuleArgs.AddPair('by', 'module');
    var ByModule := CovTool(C, 'coverage_summary', ByModuleArgs);
    var Lines, Covered: Integer;
    Check(CovSummaryRow(ByModule, 'TestSubject.bpl', Lines, Covered) and (Lines > 500) and (Covered > 20),
      Caption + ': coverage_summary by module has no measured package: ' + ByModule);
    Check(not CovSummaryRow(ByModule, 'TestHost.exe', Lines, Covered), Caption + ': the host, whose source is ' +
      'outside the source root, is listed as measured: ' + ByModule);
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
end;

procedure TMcpCoverageTests.RuntimePackage_IsMeasured_AndReadableWhileTheSessionIsAlive;
begin
  for var Is64 in [True, False] do
    PackageLoadedAtRunTime(Is64);
  AssertNoProblems;
end;

procedure TMcpCoverageTests.StopAtABreakpointThenASecondCollection(Is64: Boolean);
const
  FIRST_MARK  = 60;   // the first statement of the main block
  LAST_MARK   = 62;   // its last but one, behind the breakpoint
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, 'record_stop_' + CovBits(Is64) + '.txt');
  var Reference := CovReference(Is64, FScratch);
  var Marks := CovMarkLines;
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-out "' + OutFile + '"',
      '{"mode":"coverage","name":"first half"}')).Free;
    CovWaitUntilArmed(C);
    var Bp := TJSONObject.Create;
    Bp.AddPair('sourceFile', COV_SAMPLE_SOURCE);
    Bp.AddPair('line', TJSONNumber.Create(CovMarker(COV_SAMPLE_SOURCE, 'PS_LAYER_BEFORE')));
    CovTool(C, 'set_breakpoint', Bp);
    var Stop := CovToolJson(C, 'continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', Stop.GetValue<string>('state', ''), Caption + ': no stop in the middle: ' + Stop.ToJSON);
    finally
      Stop.Free;
    end;

    var FirstId := '';
    var Stopped := CovToolJson(C, 'profile_stop', nil);
    try
      Check(Stopped.GetValue<string>('state', '') = 'ready', Caption + ': profile_stop: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<string>('endedBy', '') = 'the collection was stopped while the program ran',
        Caption + ': ended by "' + Stopped.GetValue<string>('endedBy', '') + '"');
      // Its probes are out of the program: the lines that have not run yet
      // cost nothing any more.
      Check(Stopped.GetValue<Integer>('armed', -1) = 0, Format('%s: %d probes are still in the program after ' +
        'profile_stop', [Caption, Stopped.GetValue<Integer>('armed', -1)]));
      FirstId := Stopped.GetValue<string>('sessionId', '');
    finally
      Stopped.Free;
    end;
    // The debug session goes on, and says the collection is over.
    var Session := CovToolJson(C, 'get_debug_session_status', nil);
    try
      Check(Session.GetValue<string>('state', '') = 'stopped', Caption + ': the debug session did not survive ' +
        'profile_stop: ' + Session.ToJSON);
      var Named := Session.GetValue('profile') as TJSONObject;
      Check((Named <> nil) and (Named.GetValue<string>('state', '') = 'ready'), Caption +
        ': the session status does not name the finished collection: ' + Session.ToJSON);
    finally
      Session.Free;
    end;
    var FirstText := CovTool(C, 'profile_annotate_source', CovJson('{"sourceFile":' + CovQ(COV_SAMPLE_SOURCE) + '}'));

    // A second collection in the same process: from now on.
    var SecondId := '';
    var Second := CovToolJson(C, 'profile_start', CovJson('{"name":"second half"}'));
    try
      Check(Second.GetValue<string>('state', '') = 'collecting', Caption + ': the second collection: ' + Second.ToJSON);
      SecondId := Second.GetValue<string>('sessionId', '');
      Check((SecondId <> '') and (SecondId <> FirstId), Caption + ': the second collection has no session of its own');
    finally
      Second.Free;
    end;
    CovWaitUntilArmed(C);
    CovTool(C, 'remove_all_breakpoints', nil);
    var Ended := CovToolJson(C, 'continue_and_wait', nil);
    try
      Check(Ended.GetValue<string>('state', '') = 'exited', Caption + ': the program did not end: ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;

    var Written := CovReadRecord(OutFile);
    Assert.IsTrue(Written.Valid, Caption + ': the program wrote no record');
    Check(Written.Sink = Reference.Sink, Format('%s: the program computed %s, an undisturbed run computes %s: ' +
      'taking the probes away, or arming them again, cost it an instruction', [Caption, Written.Sink, Reference.Sink]));

    // The first session did not move after it was stopped: half the program
    // ran through lines that had carried its probes.
    var FirstArgs := CovSessionArg(FirstId);
    FirstArgs.AddPair('sourceFile', COV_SAMPLE_SOURCE);
    var FirstAgain := CovTool(C, 'profile_annotate_source', FirstArgs);
    Check(FirstAgain = FirstText, Caption + ': the stopped session changed while the program ran on');

    var First := CovParseAnnotate(FirstText);
    var Later := CovAnnotate(C, COV_SAMPLE_SOURCE, SecondId);
    try
      for var Mark := 0 to COV_MAX_MARK do begin
        if Marks[Mark] = 0 then
          Continue;
        var InFirst := CovRan(CovHits(First, Marks[Mark]));
        var InLater := CovRan(CovHits(Later, Marks[Mark]));
        // Between them the two sessions hold exactly what the program ran.
        Check((InFirst or InLater) = Written.Ran[Mark], Format('%s: mark %d: first session %s, second %s, the ' +
          'program says %s', [Caption, Mark, BoolToStr(InFirst, True), BoolToStr(InLater, True),
          BoolToStr(Written.Ran[Mark], True)]));
      end;
      Check(CovRan(CovHits(First, Marks[FIRST_MARK])) and not CovRan(CovHits(Later, Marks[FIRST_MARK])),
        Caption + ': the first line of the program belongs to the first session only');
      Check(CovRan(CovHits(Later, Marks[LAST_MARK])) and not CovRan(CovHits(First, Marks[LAST_MARK])),
        Caption + ': a line behind the stop belongs to the second session only');
      // "From now on": a line that ran before the second start has a probe
      // again and reads 0, not "no code".
      Check(CovHits(Later, Marks[FIRST_MARK]) = '0', Format('%s: in the second session the first line reads "%s"',
        [Caption, CovHits(Later, Marks[FIRST_MARK])]));
    finally
      Later.Free;
      First.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCoverageTests.ProfileStop_EndsTheCollection_AndASecondOneMeasuresFromThenOn;
begin
  for var Is64 in [True, False] do
    StopAtABreakpointThenASecondCollection(Is64);
  AssertNoProblems;
end;

procedure TMcpCoverageTests.ProfileStartAndStop_WhileTheProgramRuns_LeaveItRunning;
// `-hot`: four threads round one line until no debugger is attached. The
// collection is started AND stopped while they spin: the probes are written
// under them and taken away under them, with the threads held.
begin
  var Exe := CovFixture('ProfilerSample.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-hot')).Free;
    // To the line behind the loop that starts the four workers: a fixed pause
    // would not prove they were started before the collection is.
    var HotStart := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'procedure RunHot;');
    var Bp := TJSONObject.Create;
    Bp.AddPair('sourceFile', COV_SAMPLE_SOURCE);
    Bp.AddPair('line', TJSONNumber.Create(CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE,
      'WaitUntilNoDebuggerIsAttached;', HotStart)));
    CovTool(C, 'set_breakpoint', Bp);
    var AtTheWait := CovToolJson(C, 'continue_and_wait', nil);
    try
      Assert.AreEqual('stopped', AtTheWait.GetValue<string>('state', ''), 'the program did not reach its wait: ' +
        AtTheWait.ToJSON);
    finally
      AtTheWait.Free;
    end;
    CovTool(C, 'remove_all_breakpoints', nil);
    var Running := CovToolJson(C, 'continue_and_wait', CovJson('{"timeoutMs":300}'));
    try
      Assert.AreEqual('running', Running.GetValue<string>('state', ''), 'the program is not running: ' + Running.ToJSON);
    finally
      Running.Free;
    end;
    var Started := CovToolJson(C, 'profile_start', nil);
    try
      Check(Started.GetValue<string>('state', '') = 'collecting', 'profile_start on a running program: ' + Started.ToJSON);
    finally
      Started.Free;
    end;
    Check(CovState(C) = 'running', 'the program is not running after profile_start: ' + CovState(C));
    // The line the workers spin on is recorded at once; nothing else runs.
    CovWaitForHitsToSettle(C, 1);

    var Stopped := CovToolJson(C, 'profile_stop', nil);
    try
      Check(Stopped.GetValue<string>('state', '') = 'ready', 'profile_stop: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<Integer>('linesCovered', 0) >= 1, 'nothing was recorded: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<Integer>('armed', -1) = 0, 'probes are still in the program: ' + Stopped.ToJSON);
    finally
      Stopped.Free;
    end;
    Check(CovState(C) = 'running', 'the program is not running after profile_stop: ' + CovState(C));

    var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
    try
      Check(CovRan(CovHits(Annotated, CovMarker(COV_SAMPLE_SOURCE, 'PS_HOT_LINE'))), 'the line the threads spin on reads "' +
        CovHits(Annotated, CovMarker(COV_SAMPLE_SOURCE, 'PS_HOT_LINE')) + '"');
      // "From now on": the line that started the workers ran before the
      // collection did. It has a probe and no hit.
      var Before := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'BeginThread(nil, 0, HotWorker');
      Check(CovHits(Annotated, Before) = '0', Format('line %d, which ran before the collection started, reads "%s"',
        [Before, CovHits(Annotated, Before)]));
      // Behind the wait the program is parked in: has code, did not run.
      var After := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'GHotStop := True;');
      Check(CovHits(Annotated, After) = '0', Format('line %d, behind the wait, reads "%s"', [After, CovHits(Annotated, After)]));
    finally
      Annotated.Free;
    end;

    // Alive and well: it can be paused, and its four workers are there.
    var Paused := CovToolJson(C, 'pause_execution', nil);
    try
      Check(Paused.GetValue<string>('state', '') = 'stopped', 'the program could not be paused after profile_stop: ' +
        Paused.ToJSON);
    finally
      Paused.Free;
    end;
    var IsError: Boolean;
    var Threads := TJSONObject.ParseJSONValue(C.CallToolText('get_threads', nil, IsError));
    try
      Check((Threads is TJSONArray) and (TJSONArray(Threads).Count >= 5), 'the worker threads are gone');
    finally
      Threads.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.AttachWithoutKillOnDetach_IsRefusedUntilAccepted_AndTheDetachLeavesNoProbe;
const
  FIRST_MARK   = 60;   // ran before the stop the collection starts at
  HANDLER_MARK = 61;   // the handler of the exception the session stops on
  LAST_MARK    = 62;   // runs after the detach

  // The exception filters stay at their default on purpose. The attach stops
  // the program where it is, in its wait for the debugger; the fixture raises
  // a Delphi exception about a second after it sees one, and that first-chance
  // stop, in the middle of its first half, is where the collection starts.
  function AttachArgs(Pid: DWORD; KillOnDetach: Boolean; const ProfileJson: string): TJSONObject;
  begin
    Result := TJSONObject.Create;
    Result.AddPair('processId', TJSONNumber.Create(Pid));
    Result.AddPair('sourceRoot', CovTargetDir);
    Result.AddPair('killOnDetach', TJSONBool.Create(KillOnDetach));
    if ProfileJson <> '' then
      Result.AddPair('profile', CovJson(ProfileJson));
  end;

begin
  var Exe := CovFixture('ProfilerSample.exe', True);
  var OutFile := TPath.Combine(FScratch, 'record_attach.txt');
  var Reference := CovReference(True, FScratch);
  var Marks := CovMarkLines;
  var Child: TCovChild;
  // Waits for a debugger, runs the first half, waits until no debugger is
  // attached, runs the second half.
  Assert.IsTrue(Child.Start(Exe, '-wait-debugger -wait-detach -out "' + OutFile + '"'), 'the fixture did not start');
  try
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      // Refused with the attach, and nothing is attached.
      var Refusal := CovToolError(C, 'attach_to_process', AttachArgs(Child.Info.dwProcessId, False,
        '{"mode":"coverage"}'));
      Check(Refusal.Contains('acceptBreakpointBytesLeftBehind: true') and Refusal.Contains('killOnDetach'),
        'the refusal does not name what to pass: ' + Refusal);
      Check(CovState(C) = 'none', 'the refused attach left a session behind: ' + CovState(C));

      // Attached without a collection: profile_start is refused the same way,
      // and arms nothing.
      var Attached := CovToolJson(C, 'attach_to_process', AttachArgs(Child.Info.dwProcessId, False, ''));
      try
        Assert.AreEqual('attach', Attached.GetValue<string>('stopReason', ''), 'the attach did not stop the ' +
          'program: ' + Attached.ToJSON);
      finally
        Attached.Free;
      end;
      var AtTheRaise := CovToolJson(C, 'continue_and_wait', nil);
      try
        Assert.AreEqual('exception', AtTheRaise.GetValue<string>('stopReason', ''), 'the fixture''s first raise ' +
          'did not stop the attached session: ' + AtTheRaise.ToJSON);
      finally
        AtTheRaise.Free;
      end;
      // From here on the fixture's exceptions are its own business.
      CovTool(C, 'set_exception_filters', CovJson('{"filters":[]}'));
      Refusal := CovToolError(C, 'profile_start', nil);
      Check(Refusal.Contains('acceptBreakpointBytesLeftBehind: true'), 'profile_start does not name what to pass: ' +
        Refusal);
      var Idle := CovToolJson(C, 'profile_status', nil);
      try
        Check(Idle.GetValue<string>('state', '') = 'idle', 'the refused profile_start left a collection: ' + Idle.ToJSON);
      finally
        Idle.Free;
      end;
      Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a refused request stored a session');

      // Accepted by name.
      var Started := CovToolJson(C, 'profile_start', CovJson('{"acceptBreakpointBytesLeftBehind":true}'));
      try
        Check(Started.GetValue<string>('state', '') = 'collecting', 'the accepted profile_start: ' + Started.ToJSON);
      finally
        Started.Free;
      end;
      CovWaitUntilArmed(C);
      CovToolJson(C, 'continue_and_wait', CovJson('{"timeoutMs":1500}')).Free;
      // The program is parked in its wait for the detach when the hits settle:
      // it has run the rest of its first half (a fixed pause would prove
      // nothing).
      CovWaitForHitsToSettle(C, 20);

      var Detached := CovToolJson(C, 'detach_debugger', nil);
      try
        Check(Detached.GetValue<string>('state', '') = 'detached', 'not detached: ' + Detached.ToJSON);
      finally
        Detached.Free;
      end;
      var Status := CovToolJson(C, 'profile_status', nil);
      try
        Check(Status.GetValue<string>('state', '') = 'ready', 'the collection did not end with the detach: ' + Status.ToJSON);
        Check(Status.GetValue<string>('endedBy', '') = 'the debugger detached', 'ended by "' +
          Status.GetValue<string>('endedBy', '') + '"');
      finally
        Status.Free;
      end;

      // Nobody debugs the program any more. It runs its second half through
      // lines that carried probes: one byte left behind would end it with a
      // breakpoint exception.
      var ExitCode: DWORD;
      Check(Child.WaitForTheEnd(30000, ExitCode) and (ExitCode = 0), Format('after the detach the program did not ' +
        'end normally (exit code %d)', [Integer(ExitCode)]));
      var Written := CovReadRecord(OutFile);
      Check(Written.Valid and (Written.Sink = Reference.Sink), 'after the detach the program computed ' + Written.Sink +
        ', an undisturbed run computes ' + Reference.Sink);

      var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
      try
        // Before the collection started is unknown: the line has a probe and no hit.
        Check(CovHits(Annotated, Marks[FIRST_MARK]) = '0', 'the first line of the program, which ran before the ' +
          'collection started, reads "' + CovHits(Annotated, Marks[FIRST_MARK]) + '"');
        Check(CovRanOnce(CovHits(Annotated, Marks[HANDLER_MARK])), 'a line that ran while the collection was running ' +
          'reads "' + CovHits(Annotated, Marks[HANDLER_MARK]) + '"');
        // It ran -- the program says so -- after the collection had ended.
        Check(Written.Ran[LAST_MARK] and (CovHits(Annotated, Marks[LAST_MARK]) = '0'), 'a line that ran after the ' +
          'detach reads "' + CovHits(Annotated, Marks[LAST_MARK]) + '"');
      finally
        Annotated.Free;
      end;
    finally
      C.Free;
    end;
  finally
    Child.Close;
  end;

  // The control: with killOnDetach true the same request needs no acceptance.
  Assert.IsTrue(Child.Start(Exe, '-wait-debugger'), 'the second fixture did not start');
  try
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      var Attached := CovToolJson(C, 'attach_to_process', AttachArgs(Child.Info.dwProcessId, True, '{"mode":"coverage"}'));
      try
        var Named := Attached.GetValue('profile') as TJSONObject;
        Check((Named <> nil) and (Named.GetValue<string>('state', '') = 'collecting'),
          'with killOnDetach true the collection did not start with the attach: ' + Attached.ToJSON);
      finally
        Attached.Free;
      end;
      CovTool(C, 'terminate_debuggee', nil);
    finally
      C.Free;
    end;
  finally
    Child.Close;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.TextTables_HaveTheirColumnsAndSayWhatTheTotalIs;
const
  ROW = '^ *\d+ +\d+ +\d+\.\d% {2}\S';

  procedure CheckHeader(const Tool, Text: string);
  begin
    var Lines := CovLinesOf(Text);
    Check((Length(Lines) > 4) and TRegEx.IsMatch(Lines[0], '^session=\S+ mode=Coverage state=ready runs=1$'),
      Tool + ': the first line is not the session line: ' + Lines[0]);
    Check((Length(Lines) > 4) and (Lines[1] = COV_TOTAL_LINE), Tool + ': the second line does not say what the ' +
      'total is: ' + Lines[1]);
    Check((Length(Lines) > 4) and (Lines[2] = COV_LEGEND_LINE), Tool + ': the third line is not the legend: ' + Lines[2]);
  end;

begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageStartSample.exe', True), '',
      '{"mode":"coverage"}')).Free;
    CovWaitUntilArmed(C);
    CovToolJson(C, 'continue_and_wait', nil).Free;

    // coverage_summary: lines, covered, %, then the name; calls for routines.
    var Summary := CovTool(C, 'coverage_summary', nil);
    CheckHeader('coverage_summary', Summary);
    var Lines := CovLinesOf(Summary);
    Check(Lines[3] = '   lines  covered       %  unit  (by unit, most uncovered lines first)',
      'coverage_summary: the column header is "' + Lines[3] + '"');
    for var I := 4 to High(Lines) do
      Check(TRegEx.IsMatch(Lines[I], ROW), 'coverage_summary: not a row: "' + Lines[I] + '"');
    Check(Lines[High(Lines)].EndsWith('  TOTAL (session)'), 'coverage_summary: the last row is not the total: ' +
      Lines[High(Lines)]);
    for var Kind in ['module', 'file', 'class'] do begin
      var Table := CovTool(C, 'coverage_summary', CovJson('{"by":' + CovQ(Kind) + '}'));
      CheckHeader('coverage_summary by ' + Kind, Table);
      Check(CovLinesOf(Table)[3] = Format('   lines  covered       %%  %s  (by %s, most uncovered lines first)',
        [Kind, Kind]), 'coverage_summary by ' + Kind + ': the column header is "' + CovLinesOf(Table)[3] + '"');
    end;
    var ByRoutine := CovTool(C, 'coverage_summary', CovJson('{"by":"routine","sort":"name","top":3}'));
    CheckHeader('coverage_summary by routine', ByRoutine);
    Lines := CovLinesOf(ByRoutine);
    Check(Lines[3] = '   lines  covered       %    calls  routine  (by routine, by name; 3 of 10 rows)',
      'coverage_summary by routine: the column header is "' + Lines[3] + '"');
    Check((Length(Lines) = 8) and TRegEx.IsMatch(Lines[4], '^ *\d+ +\d+ +\d+\.\d% +\d+\+? {2}CoverageStartLib\.'),
      'coverage_summary by routine: three rows by name and a total were expected: ' + ByRoutine);

    // coverage_uncovered: uncov, lines, first, then "routine: ranges", under
    // the path of each file.
    var Uncovered := CovTool(C, 'coverage_uncovered', nil);
    CheckHeader('coverage_uncovered', Uncovered);
    Lines := CovLinesOf(Uncovered);
    Check(Lines[3] = 'uncovered: 3 line(s) in 3 routine(s), of 10 routine(s) with 31 line(s) of code in the whole session',
      'coverage_uncovered: the count line is "' + Lines[3] + '"');
    Check(Lines[4] = ' uncov  lines  first  routine: lines that did not run', 'coverage_uncovered: the column ' +
      'header is "' + Lines[4] + '"');
    Check(Lines[5].EndsWith('\CoverageStartSample.dpr') and TRegEx.IsMatch(Lines[6], '^ +1 +5 +\d+ {2}\S+: \d+$'),
      'coverage_uncovered: a file path and a routine row were expected: ' + Lines[5] + ' / ' + Lines[6]);

    // profile_annotate_source: line, hits, source.
    var Annotated := CovTool(C, 'profile_annotate_source', CovJson('{"sourceFile":"CoverageStartUnit.pas"}'));
    Lines := CovLinesOf(Annotated);
    Check(TRegEx.IsMatch(Lines[0], '\\CoverageStartUnit\.pas {2}session=\S+ state=ready$'),
      'profile_annotate_source: the first line is "' + Lines[0] + '"');
    Check(Lines[1] = 'hits: exact counts, "N+" = ran, at least N times (not counted); 0 = has code and did not ' +
      'run; blank = no code. 6 of 7 line(s) with code ran (85.7%)', 'profile_annotate_source: the legend is "' + Lines[1] + '"');
    Check(Lines[2] = '  line   hits  source', 'profile_annotate_source: the column header is "' + Lines[2] + '"');
    Check(Lines[3] = '     1         unit CoverageStartUnit;', 'profile_annotate_source: the first source line is "' +
      Lines[3] + '"');

    // profile_report: what it was, where the database is, totals, runs, modules, units.
    var Report := CovTool(C, 'profile_report', nil);
    Lines := CovLinesOf(Report);
    Check(TRegEx.IsMatch(Lines[0], '^session=\S+ mode=Coverage state=ready runs=1$'), 'profile_report: "' + Lines[0] + '"');
    Check(Lines[1].StartsWith('package=CoverageStartSample.exe created='), 'profile_report: "' + Lines[1] + '"');
    Check(Lines[2].StartsWith('database=') and Lines[2].EndsWith('\session.db'), 'profile_report: "' + Lines[2] + '"');
    Check((Lines[3] = COV_TOTAL_LINE) and (Lines[4] = COV_LEGEND_LINE), 'profile_report does not say what the total is');
    Check(Lines[5] = 'lines=31 covered=28 (90.3%)  routines=10 covered=10  files=5 covered=5',
      'profile_report: the totals line is "' + Lines[5] + '"');
    Check(Report.Contains(#13#10'runs:'#13#10'  #1 CoverageStartSample.exe state=ready exit=0 stops=1 started='),
      'profile_report: no run line: ' + Report);
    Check(Report.Contains(#13#10'modules:'#13#10'   lines  covered       %  module'#13#10),
      'profile_report: no module table: ' + Report);
    Check(Report.Contains(#13#10'units, most uncovered lines first (5 of 5):'#13#10'   lines  covered       %  unit'#13#10),
      'profile_report: no unit table: ' + Report);

    // profile_sessions: state, lines, covered, %, then the session.
    var Sessions := CovTool(C, 'profile_sessions', nil);
    Lines := CovLinesOf(Sessions);
    Check(TRegEx.IsMatch(Lines[0], '^sessions root: .+\\sessions {2}\(1 of 1, newest first\)$'),
      'profile_sessions: "' + Lines[0] + '"');
    Check(Lines[1] = 'state         lines  covered       %  session', 'profile_sessions: the column header is "' +
      Lines[1] + '"');
    Check(TRegEx.IsMatch(Lines[2], '^ready +31 +28 +90\.3% {2}\S+-CoverageStartSample-coverage {2}mode=Coverage ' +
      'package=CoverageStartSample\.exe$'), 'profile_sessions: the row is "' + Lines[2] + '"');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.StoredSession_IsReadByAnotherServerProcess_WithNoDebugSession;
begin
  var FromTheCollector := '';
  var SessionId := '';
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageStartSample.exe', True), '',
      '{"mode":"coverage","name":"stored one"}')).Free;
    CovWaitUntilArmed(C);
    CovToolJson(C, 'continue_and_wait', nil).Free;
    FromTheCollector := CovTool(C, 'coverage_summary', CovJson('{"by":"routine"}'));
    var Status := CovToolJson(C, 'profile_status', nil);
    try
      SessionId := Status.GetValue<string>('sessionId', '');
    finally
      Status.Free;
    end;
  finally
    C.Free;
  end;
  Assert.IsTrue(SessionId.Contains('stored_one-coverage'), 'the name is not in the session id: ' + SessionId);

  // Another process, which never debugged anything.
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // Default: the newest session on disk.
    Check(CovTool(C, 'coverage_summary', CovJson('{"by":"routine"}')) = FromTheCollector,
      'the second server reads another summary than the collector''s own server');
    // By id, and by name.
    Check(CovTool(C, 'coverage_summary', CovJson('{"by":"routine","sessionId":' + CovQ(SessionId) + '}')) =
      FromTheCollector, 'by id the second server reads another summary');
    Check(CovTool(C, 'coverage_summary', CovJson('{"by":"routine","sessionId":"stored one"}')) = FromTheCollector,
      'by name the second server reads another summary');
    var Unknown := CovToolError(C, 'coverage_summary', CovJson('{"sessionId":"no such session"}'));
    Check(Unknown.Contains('No stored session "no such session"'), 'an unknown session is refused with: ' + Unknown);
    var Idle := CovToolJson(C, 'profile_status', nil);
    try
      Check((Idle.GetValue<string>('state', '') = 'idle') and (Idle.GetValue<string>('lastStoredSession', '') = SessionId),
        'profile_status of a server with no collection: ' + Idle.ToJSON);
    finally
      Idle.Free;
    end;
    Check(CovTool(C, 'profile_report', nil).Contains('(the program ended)'), 'profile_report of the stored session');
    Check(CovTool(C, 'profile_annotate_source', CovJson('{"sourceFile":"CoverageStartLib.dpr"}')).Contains(
      'GLibStart := 33;'), 'profile_annotate_source of the stored session shows no source');
    // A file the session does not hold: said, with what it does hold.
    var NoFile := CovToolError(C, 'profile_annotate_source', CovJson('{"sourceFile":"CoverageStartNothing.pas"}'));
    Check(NoFile.Contains('holds no source file "CoverageStartNothing.pas"'), 'an unknown file is refused with: ' + NoFile);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.RefusedRequests_SayWhy_AndStartNothing;
var
  C: TMcpTestClient;

  procedure RefusedLaunch(const ProfileJson, Expected: string);
  begin
    var Args := TJSONObject.Create;
    Args.AddPair('program', CovFixture('CoverageStartSample.exe', True));
    Args.AddPair('sourceRoot', CovTargetDir);
    Args.AddPair('profile', TJSONObject.ParseJSONValue(ProfileJson));
    var Reason := CovToolError(C, 'launch_debuggee', Args);
    Check(Reason.Contains(Expected), Format('profile %s was refused with "%s", expected "%s"', [ProfileJson, Reason,
      Expected]));
    // Refused before anything exists: no process, no session.
    Check(CovState(C) = 'none', 'the refused launch of ' + ProfileJson + ' left a debug session: ' + CovState(C));
  end;

begin
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // Nothing to start on, nothing to stop, nothing stored.
    Check(CovToolError(C, 'profile_start', nil).Contains('No live debuggee'), 'profile_start with no debuggee');
    Check(CovToolError(C, 'profile_stop', nil).Contains('No collection is running'), 'profile_stop with no collection');
    Check(CovToolError(C, 'coverage_summary', nil).Contains('No stored session under'), 'coverage_summary with no session');
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'profile_sessions with no session');

    RefusedLaunch('{"mode":"instrumenting"}', 'mode "instrumenting" is not available yet');
    RefusedLaunch('{"mode":"sampling","include":["unit:A"]}', 'A sampling collection does not take include');
    RefusedLaunch('{"mode":"sampling","intervalMs":5000}', 'intervalMs must be in 1..1000');
    RefusedLaunch('{"mode":"speed"}', 'unknown profile mode "speed"');
    RefusedLaunch('{"mode":"coverage","reference":["x.bpl"]}', 'reference: no such file');
    RefusedLaunch('{"mode":"coverage","level":"routine"}', 'level is a field of a timing collection');
    RefusedLaunch('{"mode":"timing","level":"statement"}', 'unknown level "statement"');
    RefusedLaunch('{"mode":"coverage","bogus":1}', 'Unknown field profile.bogus');
    RefusedLaunch('{"mode":"coverage","include":["nokind:zzz"]}', 'nokind:zzz');
    RefusedLaunch('{"mode":"coverage","include":"unit:A","exclude":[7]}', 'profile.exclude must hold strings only');
    RefusedLaunch('"coverage"', 'profile must be an object');
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a refused launch stored a session');

    // A launch without a collection costs nothing: no session is created.
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageStartSample.exe', True), '')).Free;
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a plain launch stored a session');
    var Idle := CovToolJson(C, 'profile_status', nil);
    try
      Check(Idle.ToJSON = '{"state":"idle"}', 'profile_status with no collection and no stored session: ' + Idle.ToJSON);
    finally
      Idle.Free;
    end;
    Check(CovToolError(C, 'profile_start', CovJson('{"intervalMs":5}')).Contains('intervalMs is a field of a ' +
      'sampling collection'), 'profile_start of a coverage collection with intervalMs');

    // One collection at a time.
    var SessionId := '';
    var Started := CovToolJson(C, 'profile_start', nil);
    try
      SessionId := Started.GetValue<string>('sessionId', '');
    finally
      Started.Free;
    end;
    var Again := CovToolError(C, 'profile_start', nil);
    Check(Again.Contains('already running') and Again.Contains(SessionId), 'a second profile_start: ' + Again);
    CovToolJson(C, 'profile_stop', nil).Free;
    var Twice := CovToolError(C, 'profile_stop', nil);
    Check(Twice.Contains('No collection is running') and Twice.Contains('has ended'), 'a second profile_stop: ' + Twice);
    // Arguments of the query tools that mean nothing.
    Check(CovToolError(C, 'coverage_summary', CovJson('{"by":"line"}')).Contains('by must be module, unit, file'),
      'coverage_summary by an unknown kind');
    Check(CovToolError(C, 'coverage_summary', CovJson('{"sort":"random"}')).Contains('sort must be uncovered'),
      'coverage_summary with an unknown order');
    Check(CovToolError(C, 'profile_annotate_source', nil).Contains('sourceFile is required'),
      'profile_annotate_source without a file');
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.Scope_IncludeExclude_AndTheDefaultWithoutASourceRoot;
begin
  var Exe := CovFixture('ProfilerSample.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // Two routines included, one of them excluded: exclusion wins.
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '',
      '{"mode":"coverage","include":["routine:Branches","routine:Loops"],"exclude":["routine:Loops"]}')).Free;
    CovWaitUntilArmed(C);
    var Status := CovToolJson(C, 'profile_status', nil);
    try
      Check(Status.GetValue<string>('scope', '') = 'the include list, minus the exclude list', 'the scope reads "' +
        Status.GetValue<string>('scope', '') + '"');
    finally
      Status.Free;
    end;
    CovToolJson(C, 'continue_and_wait', nil).Free;
    var ByRoutine := CovTool(C, 'coverage_summary', CovJson('{"by":"routine"}'));
    var Lines := CovLinesOf(ByRoutine);
    Check((Length(Lines) = 6) and Lines[4].EndsWith('  ProfilerSample.Branches'), 'one routine was expected in ' +
      'scope: ' + ByRoutine);
    var RoutineLines, RoutineCovered, TotalLines, TotalCovered: Integer;
    Check(CovSummaryRow(ByRoutine, 'ProfilerSample.Branches', RoutineLines, RoutineCovered) and
      CovSummaryRow(ByRoutine, 'TOTAL (session)', TotalLines, TotalCovered) and (RoutineLines = TotalLines) and
      (RoutineCovered = TotalCovered) and (RoutineLines > 5) and (RoutineCovered < RoutineLines),
      'the session''s total is not that routine''s: ' + ByRoutine);

    // No source root: the default is the main module.
    var Args := TJSONObject.Create;
    Args.AddPair('program', Exe);
    Args.AddPair('exceptionFilters', TJSONArray.Create);
    Args.AddPair('profile', CovJson('{"mode":"coverage"}'));
    CovToolJson(C, 'launch_debuggee', Args).Free;
    CovWaitUntilArmed(C);
    Status := CovToolJson(C, 'profile_status', nil);
    try
      Check(Status.GetValue<string>('scope', '').StartsWith('the main module'), 'without a source root the scope reads "' +
        Status.GetValue<string>('scope', '') + '"');
      Check(Status.GetValue<Integer>('probes', 0) > 160, 'without a source root the main module is not armed: ' +
        Status.ToJSON);
    finally
      Status.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);
    Status := CovToolJson(C, 'profile_status', nil);
    try
      Check((Status.GetValue<string>('state', '') = 'ready') and
        (Status.GetValue<string>('endedBy', '') = 'the debugger ended the program'), 'terminate_debuggee did not end ' +
        'the collection: ' + Status.ToJSON);
    finally
      Status.Free;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.LaunchFromConfig_TakesTheProfileFromTheCall_NeverFromTheFile;
begin
  var Prog := StringReplace(CovFixture('CoverageStartSample.exe', True), '\', '\\', [rfReplaceAll]);
  // A configuration that carries a `profile` of its own: the server must not
  // read it. What a collection measures is the agent's, like the exception
  // rules (docs/TRAPS.md, "The MCP server and the user's VS Code settings").
  var Config := TPath.Combine(FScratch, 'launch.json');
  TFile.WriteAllText(Config,
    '{ "version": "0.2.0", "configurations": [ {' + sLineBreak +
    '  "name": "start-up sample", "type": "delphi", "request": "launch",' + sLineBreak +
    '  "program": "' + Prog + '", "sourceRoot": "${workspaceFolder}",' + sLineBreak +
    '  "profile": { "mode": "coverage" }' + sLineBreak +
    '} ] }');
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Args := TJSONObject.Create;
    Args.AddPair('configFile', Config);
    Args.AddPair('workspaceFolder', CovTargetDir);
    var Entry := CovToolJson(C, 'launch_from_config', Args);
    try
      Check(Entry.GetValue<string>('state', '') = 'stopped', 'no entry stop: ' + Entry.ToJSON);
      Check(Entry.GetValue('profile') = nil, 'the profile of the configuration FILE started a collection: ' + Entry.ToJSON);
    finally
      Entry.Free;
    end;
    var Idle := CovToolJson(C, 'profile_status', nil);
    try
      Check(Idle.GetValue<string>('state', '') = 'idle', 'the profile of the configuration file was read: ' + Idle.ToJSON);
    finally
      Idle.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);

    Args := TJSONObject.Create;
    Args.AddPair('configFile', Config);
    Args.AddPair('workspaceFolder', CovTargetDir);
    Args.AddPair('profile', CovJson('{"mode":"coverage"}'));
    Entry := CovToolJson(C, 'launch_from_config', Args);
    try
      var Named := Entry.GetValue('profile') as TJSONObject;
      Check((Named <> nil) and (Named.GetValue<string>('state', '') = 'collecting'),
        'the profile of the CALL did not start a collection: ' + Entry.ToJSON);
    finally
      Entry.Free;
    end;
    CovWaitUntilArmed(C);
    var Ended := CovToolJson(C, 'continue_and_wait', nil);
    try
      Check(Ended.GetValue<string>('state', '') = 'exited', 'the program did not end: ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;
    // The source root came from the configuration: project knowledge is read.
    var Lines, Covered: Integer;
    Check(CovSummaryRow(CovTool(C, 'coverage_summary', nil), 'TOTAL (session)', Lines, Covered) and (Lines = 31) and
      (Covered = 28), 'the collection of launch_from_config measured something else');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCoverageTests.ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection;
begin
  // With nothing to end: the end of its input ends the server.
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    C.CloseInput;
    Check(C.WaitForExit(10000), 'a server whose client went away did not end by itself');
  finally
    C.Free;
  end;

  // With a debuggee stopped and a collection running: the server ends, takes
  // the debuggee with it, and the collection is finished, not abandoned.
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('ProfilerSample.exe', True), '',
      '{"mode":"coverage","name":"client gone"}')).Free;
    CovWaitUntilArmed(C);
    C.CloseInput;
    Check(C.WaitForExit(15000), 'a server with a debuggee did not end by itself when its client went away');
  finally
    C.Free;
  end;

  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Sessions := CovTool(C, 'profile_sessions', nil);
    Check(TRegEx.IsMatch(Sessions, '(?m)^ready +\d+ +\d+ +\d+\.\d% {2}\S+-client_gone-coverage '),
      'the session of the server that ended is not ready: ' + Sessions);
    var Report := CovTool(C, 'profile_report', nil);
    Check(Report.Contains('(the debugger ended the program)') and not Report.Contains(' exit='),
      'the run does not say how it ended: ' + Report);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;


{ ------------------------------------------------------------------------- }
{ The attach stops, and the collection lifecycle (increment 8)               }
{ ------------------------------------------------------------------------- }

const
  // The units of "the project under test" of the accumulation fixture: what
  // every run of it measures.
  ACCUM_INCLUDE  = '["CoverageAccumShared","CoverageAccumOnly*","CoverageAccumUnlinked"]';
  ACCUM_SHARED   = 'CoverageAccumShared.pas';
  ACCUM_ONLY_A   = 'CoverageAccumOnlyA.pas';
  ACCUM_ONLY_B   = 'CoverageAccumOnlyB.pas';
  ACCUM_UNLINKED = 'CoverageAccumUnlinked.pas';
  // How long an attach may take to answer. Before the attach stopped it was
  // the tool's own 30 s timer (measured 30 047 ms); now it is the time the
  // session needs to see the threads and modules of the process (measured 60
  // to 100 ms). The bound is far from both, for a machine running eight
  // workers of this suite.
  ATTACH_ANSWER_LIMIT_MS = 5000;
  LIFE_RUN_WAIT_SECONDS  = 30;
  // The second header line of a table, once a reference fixes the total.
  ACCUM_REFERENCE_LINE =
    'total = lines with code in the reference CoverageAccumApp.exe (code that no measured module links ' +
    'counts as not run)';
  DIFF_LEGEND_LINE =
    'lines are matched by source file and line number; "only A" = ran in A and did not run in B (or B has no ' +
    'code there); line coverage, not branch coverage';

// The arguments of profile_run for a fixture: the fixtures' folder as the
// source root, the project's units as the scope, a wait long enough for the
// run to end, and whatever ExtraJson holds (which wins).
function LifeRunArgs(const Exe, ProgramArgs: string; const ExtraJson: string = ''): TJSONObject;
begin
  if ExtraJson = '' then
    Result := TJSONObject.Create
  else
    Result := CovJson(ExtraJson);
  Result.AddPair('program', Exe);
  Result.AddPair('sourceRoot', CovTargetDir);
  if ProgramArgs <> '' then
    Result.AddPair('args', ProgramArgs);
  if Result.GetValue('include') = nil then
    Result.AddPair('include', TJSONObject.ParseJSONValue(ACCUM_INCLUDE));
  if Result.GetValue('waitSeconds') = nil then
    Result.AddPair('waitSeconds', TJSONNumber.Create(LIFE_RUN_WAIT_SECONDS));
end;

// A run that must have ended by itself with exit code 0; its session id.
function LifeRunToItsEnd(C: TMcpTestClient; Args: TJSONObject; const Caption: string): string;
begin
  var Reply := CovToolJson(C, 'profile_run', Args);
  try
    Assert.AreEqual('ended', Reply.GetValue<string>('run', ''), Caption + ': the run did not end: ' + Reply.ToJSON);
    Assert.AreEqual(0, Reply.GetValue<Integer>('exitCode', -1), Caption + ': the program did not end with exit ' +
      'code 0: ' + Reply.ToJSON);
    Result := Reply.GetValue<string>('sessionId', '');
    Assert.IsTrue(Result <> '', Caption + ': the run names no session: ' + Reply.ToJSON);
  finally
    Reply.Free;
  end;
end;

// The hits text of the line that carries a marker.
function LifeMarkerHits(C: TMcpTestClient; const SourceName, Marker: string; const SessionId: string = ''): string;
begin
  var Annotated := CovAnnotate(C, SourceName, SessionId);
  try
    Result := CovHits(Annotated, CovMarker(SourceName, Marker));
  finally
    Annotated.Free;
  end;
end;

function LifeStatusText(C: TMcpTestClient; const Field: string): string;
begin
  var Status := CovToolJson(C, 'profile_status', nil);
  try
    Result := Status.GetValue<string>(Field, '');
  finally
    Status.Free;
  end;
end;

function LifeStatusInt(C: TMcpTestClient; const Field: string): Integer;
begin
  var Status := CovToolJson(C, 'profile_status', nil);
  try
    Result := Status.GetValue<Integer>(Field, -1);
  finally
    Status.Free;
  end;
end;

// As CovWaitUntilArmed, for a collection that may be paused.
procedure LifeWaitUntilArmed(C: TMcpTestClient);
begin
  var Deadline := GetTickCount64 + COV_WAIT_MS;
  repeat
    if LifeStatusInt(C, 'pending') = 0 then
      Exit;
    Sleep(50);
  until GetTickCount64 > Deadline;
  Assert.Fail('some module never finished arming');
end;

procedure LifeBreakpointAt(C: TMcpTestClient; const SourceName, Marker: string);
begin
  var Bp := TJSONObject.Create;
  Bp.AddPair('sourceFile', SourceName);
  Bp.AddPair('line', TJSONNumber.Create(CovMarker(SourceName, Marker)));
  CovTool(C, 'set_breakpoint', Bp);
end;

// continue_and_wait; the state it answered with.
function LifeContinue(C: TMcpTestClient): string;
begin
  var Reply := CovToolJson(C, 'continue_and_wait', nil);
  try
    Result := Reply.GetValue<string>('state', '');
  finally
    Reply.Free;
  end;
end;

// attach_to_process arguments for a fixture the test started itself.
function LifeAttachArgs(Pid: DWORD; KillOnDetach: Boolean; const ExtraJson: string = ''): TJSONObject;
begin
  if ExtraJson = '' then
    Result := TJSONObject.Create
  else
    Result := CovJson(ExtraJson);
  Result.AddPair('processId', TJSONNumber.Create(Pid));
  Result.AddPair('sourceRoot', CovTargetDir);
  Result.AddPair('killOnDetach', TJSONBool.Create(KillOnDetach));
end;

// The lines and covered lines of one source file, from coverage_summary by
// file; False when the session does not hold the file.
function LifeFileRow(C: TMcpTestClient; const SessionId, SourceName: string; out Lines, Covered: Integer): Boolean;
begin
  var Args := CovSessionArg(SessionId);
  Args.AddPair('by', 'file');
  Args.AddPair('top', TJSONNumber.Create(0));
  Result := CovSummaryRow(CovTool(C, 'coverage_summary', Args), '\' + SourceName, Lines, Covered);
end;

function LifeTotalRow(C: TMcpTestClient; const SessionId: string; out Lines, Covered: Integer): string;
begin
  Result := CovTool(C, 'coverage_summary', CovSessionArg(SessionId));
  Assert.IsTrue(CovSummaryRow(Result, 'TOTAL (session)', Lines, Covered), 'coverage_summary has no TOTAL row: ' + Result);
end;

{ TMcpCoverageFixtureBase }

procedure TMcpCoverageFixtureBase.Setup;
begin
  FProblems := '';
  FScratch := MakeTestScratchDir('McpLifecycle_');
  FSavedRoot := GetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT');
  // Inherited by every server this test starts: nothing goes into the user's
  // own sessions root.
  SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', PChar(TPath.Combine(FScratch, 'sessions')));
end;

procedure TMcpCoverageFixtureBase.TearDown;
begin
  if FSavedRoot <> '' then
    SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', PChar(FSavedRoot))
  else
    SetEnvironmentVariable('DELPHI_DEBUGGER_SESSIONS_ROOT', nil);
  DeleteTempDirWithRetry(FScratch);
end;

procedure TMcpCoverageFixtureBase.Check(Condition: Boolean; const Problem: string);
begin
  if not Condition then
    FProblems := FProblems + sLineBreak + '  - ' + Problem;
end;

procedure TMcpCoverageFixtureBase.AssertNoProblems;
begin
  Assert.IsTrue(FProblems = '', 'problems:' + FProblems);
end;

{ TMcpAttachTests }

procedure TMcpAttachTests.AttachStopsContinuesAndDetaches(Is64: Boolean);
// `-wait-debugger -hot`: the program waits for a debugger, sleeps a second,
// then starts four threads round one line until no debugger is attached.
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var Child: TCovChild;
  Assert.IsTrue(Child.Start(Exe, '-wait-debugger -hot'), Caption + ': the fixture did not start');
  try
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      // killOnDetach false: the detach below leaves the program running.
      var Clock := TStopwatch.StartNew;
      var Attached := CovToolJson(C, 'attach_to_process', LifeAttachArgs(Child.Info.dwProcessId, False));
      var AttachMs := Clock.ElapsedMilliseconds;
      var StoppedThread := 0;
      try
        Check(Attached.GetValue<string>('state', '') = 'stopped', Caption + ': the attach did not stop the ' +
          'program: ' + Attached.ToJSON);
        Check(Attached.GetValue<string>('stopReason', '') = 'attach', Caption + ': the stop is not an attach ' +
          'stop: ' + Attached.GetValue<string>('stopReason', ''));
        Check(AttachMs < ATTACH_ANSWER_LIMIT_MS, Format('%s: the attach answered after %d ms; the stop that ends ' +
          'an attach is immediate (the bound is %d ms, the timer it used to wait out 30 000)', [Caption, AttachMs,
          ATTACH_ANSWER_LIMIT_MS]));
        StoppedThread := Attached.GetValue<Integer>('thread', 0);
        Check(StoppedThread <> 0, Caption + ': the stop names no thread');
        // The thread reported is the program's main thread, parked in its
        // wait for the debugger: a location, and its own routine on the stack.
        var Location := Attached.GetValue('location') as TJSONObject;
        Check((Location <> nil) and (Location.GetValue<string>('function', '') <> ''), Caption +
          ': the stop has no location: ' + Attached.ToJSON);
        var InTheWait := False;
        var Frames := Attached.GetValue('frames') as TJSONArray;
        if Frames <> nil then
          for var Item in Frames do begin
            var Frame := Item as TJSONObject;
            if (Frame.GetValue<string>('function', '') = 'WaitForADebugger') and
               Frame.GetValue<string>('sourceFile', '').EndsWith('\' + COV_SAMPLE_SOURCE, True) and
               (Frame.GetValue<Integer>('line', 0) > 0) then
              InTheWait := True;
          end;
        Check(InTheWait, Caption + ': the stack of the stopped thread does not show the program in ' +
          'WaitForADebugger with a source line: ' + Attached.ToJSON);
      finally
        Attached.Free;
      end;

      var IsError: Boolean;
      var Threads := TJSONObject.ParseJSONValue(C.CallToolText('get_threads', nil, IsError));
      try
        var Current := 0;
        if Threads is TJSONArray then
          for var Item in TJSONArray(Threads) do
            if (Item as TJSONObject).GetValue<Boolean>('isCurrent', False) and
               ((Item as TJSONObject).GetValue<Integer>('id', 0) = StoppedThread) then
              Inc(Current);
        Check((Threads is TJSONArray) and (TJSONArray(Threads).Count >= 1) and (Current = 1), Caption +
          ': get_threads at the attach stop does not list the stopped thread as the current one');
      finally
        Threads.Free;
      end;

      // Continue works: the program goes on to the line its workers spin on.
      LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_HOT_LINE');
      var AtTheLine := CovToolJson(C, 'continue_and_wait', nil);
      try
        Check((AtTheLine.GetValue<string>('state', '') = 'stopped') and
          (AtTheLine.GetValue<string>('stopReason', '') = 'breakpoint'), Caption + ': after the attach stop the ' +
          'program did not run on to a breakpoint: ' + AtTheLine.ToJSON);
        var Location := AtTheLine.GetValue('location') as TJSONObject;
        Check((Location <> nil) and (Location.GetValue<Integer>('line', 0) = CovMarker(COV_SAMPLE_SOURCE,
          'PS_HOT_LINE')), Caption + ': the breakpoint stop is not on its line: ' + AtTheLine.ToJSON);
      finally
        AtTheLine.Free;
      end;
      CovTool(C, 'remove_all_breakpoints', nil);

      // Detach works: the program is let go and ends by itself.
      var Detached := CovToolJson(C, 'detach_debugger', nil);
      try
        Check(Detached.GetValue<string>('state', '') = 'detached', Caption + ': not detached: ' + Detached.ToJSON);
      finally
        Detached.Free;
      end;
      var ExitCode: DWORD;
      Check(Child.WaitForTheEnd(30000, ExitCode) and (ExitCode = 0), Format('%s: after the detach the program ' +
        'did not end normally (exit code %d)', [Caption, Integer(ExitCode)]));
    finally
      C.Free;
    end;
  finally
    Child.Close;
  end;
end;

procedure TMcpAttachTests.Attach_ToARunningProgram_AnswersAtOnceWithTheStop_ThenContinuesAndDetaches;
begin
  for var Is64 in [True, False] do
    AttachStopsContinuesAndDetaches(Is64);
  AssertNoProblems;
end;

procedure TMcpAttachTests.AttachWithAProfile(Is64: Boolean);
const
  FIRST_MARK   = 60;   // the first statement of the program behind its wait for the debugger
  HANDLER_MARK = 61;
  LAST_MARK    = 62;   // runs after the detach
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, 'record_attach_' + CovBits(Is64) + '.txt');
  var Reference := CovReference(Is64, FScratch);
  var Marks := CovMarkLines;
  var Child: TCovChild;
  Assert.IsTrue(Child.Start(Exe, '-wait-debugger -wait-detach -out "' + OutFile + '"'), Caption +
    ': the fixture did not start');
  try
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      // The fixture's own exceptions are its own business.
      var Attached := CovToolJson(C, 'attach_to_process', LifeAttachArgs(Child.Info.dwProcessId, False,
        '{"exceptionFilters":[],"profile":{"mode":"coverage","acceptBreakpointBytesLeftBehind":true}}'));
      try
        Check((Attached.GetValue<string>('state', '') = 'stopped') and
          (Attached.GetValue<string>('stopReason', '') = 'attach'), Caption + ': the attach with a profile did ' +
          'not stop: ' + Attached.ToJSON);
        var Named := Attached.GetValue('profile') as TJSONObject;
        Check((Named <> nil) and (Named.GetValue<string>('state', '') = 'collecting'), Caption +
          ': the collection did not start with the attach: ' + Attached.ToJSON);
      finally
        Attached.Free;
      end;
      CovWaitUntilArmed(C);
      // The program has not moved since the attach: the first line behind its
      // wait has a probe and no hit.
      Check(LifeStatusInt(C, 'probes') > 160, Caption + ': too few probes at the attach stop');
      var Before := CovAnnotate(C, COV_SAMPLE_SOURCE);
      try
        Check(CovHits(Before, Marks[FIRST_MARK]) = '0', Format('%s: at the attach stop the first line of the ' +
          'program reads "%s"', [Caption, CovHits(Before, Marks[FIRST_MARK])]));
      finally
        Before.Free;
      end;

      CovToolJson(C, 'continue_and_wait', CovJson('{"timeoutMs":1500}')).Free;
      // Parked in its wait for the detach when the hits settle.
      CovWaitForHitsToSettle(C, 20);
      var Detached := CovToolJson(C, 'detach_debugger', nil);
      try
        Check(Detached.GetValue<string>('state', '') = 'detached', Caption + ': not detached: ' + Detached.ToJSON);
      finally
        Detached.Free;
      end;
      Check(LifeStatusText(C, 'endedBy') = 'the debugger detached', Caption + ': the collection ended by "' +
        LifeStatusText(C, 'endedBy') + '"');

      var ExitCode: DWORD;
      Check(Child.WaitForTheEnd(30000, ExitCode) and (ExitCode = 0), Format('%s: after the detach the program ' +
        'did not end normally (exit code %d)', [Caption, Integer(ExitCode)]));
      var Written := CovReadRecord(OutFile);
      Check(Written.Valid and (Written.Sink = Reference.Sink), Caption + ': after the detach the program ' +
        'computed ' + Written.Sink + ', an undisturbed run computes ' + Reference.Sink);

      var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
      try
        // The collection starts at the attach: what the program ran from
        // there on is recorded, its very first line included -- the probes
        // were in before it ran on.
        Check(CovRan(CovHits(Annotated, Marks[FIRST_MARK])), Caption + ': the first line the program ran after ' +
          'the attach reads "' + CovHits(Annotated, Marks[FIRST_MARK]) + '"');
        Check(CovRan(CovHits(Annotated, Marks[HANDLER_MARK])), Caption + ': a line that ran while the ' +
          'collection was running reads "' + CovHits(Annotated, Marks[HANDLER_MARK]) + '"');
        Check(Written.Ran[LAST_MARK] and (CovHits(Annotated, Marks[LAST_MARK]) = '0'), Caption + ': a line that ' +
          'ran after the detach reads "' + CovHits(Annotated, Marks[LAST_MARK]) + '"');
      finally
        Annotated.Free;
      end;
    finally
      C.Free;
    end;
  finally
    Child.Close;
  end;
end;

procedure TMcpAttachTests.Attach_WithAProfile_MeasuresFromTheAttachOn;
begin
  for var Is64 in [True, False] do
    AttachWithAProfile(Is64);
  AssertNoProblems;
end;

procedure TMcpAttachTests.SessionAttach(Is64, AskForTheStop: Boolean);
const
  PUMP_MS       = 1500;
  STOP_LIMIT_MS = 10000;
begin
  var Caption := Format('ProfilerSample %s, StopAfterAttach %s', [CovBits(Is64), BoolToStr(AskForTheStop, True)]);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var Child: TCovChild;
  Assert.IsTrue(Child.Start(Exe, '-wait-debugger -hot'), Caption + ': the fixture did not start');
  try
    var Session := TDebugSession.Create;
    try
      var Opts := Default(TAttachOptions);
      Opts.ProgramPath     := Exe;
      Opts.SourceRoot      := CovTargetDir;
      Opts.StopAfterAttach := AskForTheStop;
      // killOnDetach true: the session's end below ends the program.
      Session.Attach(Child.Info.dwProcessId, True, Opts);
      // Waiting for a stop ends when it comes; waiting for none takes the
      // whole time, so that one is short.
      var Deadline := GetTickCount64 + PUMP_MS;
      if AskForTheStop then
        Deadline := GetTickCount64 + STOP_LIMIT_MS;
      while (GetTickCount64 < Deadline) and (Session.StopGeneration = 0) do
        Session.Pump;
      if AskForTheStop then begin
        Check((Session.StopGeneration > 0) and (Session.State = dsStopped), Caption + ': no stop was reported');
        Check(Session.Snapshot.StopReason = srAttach, Caption + ': the stop is not an attach stop');
        Check(Session.Snapshot.OsThreadId <> 0, Caption + ': the stop names no thread');
      end else begin
        // The whole time was pumped, and the process is attached: its modules
        // are listed. No stop came.
        Check(Session.StopGeneration = 0, Caption + ': a stop was reported that nobody asked for');
        Check(Session.State = dsRunning, Caption + ': the attached program is not running');
        Check(Length(Session.GetModules) > 1, Caption + ': the session attached to nothing');
      end;
    finally
      Session.Terminate;
      Session.Free;
    end;
  finally
    Child.Close;
  end;
end;

procedure TMcpAttachTests.SessionAttach_ReportsTheStopOnlyWhenAskedTo;
begin
  for var Is64 in [True, False] do
    for var AskForTheStop in [False, True] do
      SessionAttach(Is64, AskForTheStop);
  AssertNoProblems;
end;

procedure TMcpAttachTests.RemoveAHotBreakpointAndRunOn(Is64: Boolean);
// A race: traps are queued behind the stop or they are not. Three attempts.
// On x86 a stale trap handed to the program leaves it running
// (docs/TRAPS.md): there this test cannot fail, and the protocol-free test of
// the same case reads the engine's late-trap counter instead
// (CodePatchTests, section 11).
const
  ATTEMPTS = 3;
begin
  for var Attempt := 1 to ATTEMPTS do begin
    var Caption := Format('ProfilerSample %s, attempt %d', [CovBits(Is64), Attempt]);
    var Exe := CovFixture('ProfilerSample.exe', Is64);
    var Child: TCovChild;
    Assert.IsTrue(Child.Start(Exe, '-wait-debugger -hot'), Caption + ': the fixture did not start');
    try
      var C := TMcpTestClient.Start(CovMcpExe);
      try
        C.Call('initialize', nil).Free;
        CovToolJson(C, 'attach_to_process', LifeAttachArgs(Child.Info.dwProcessId, False)).Free;
        // The workers start a second after the attach; the breakpoint goes in
        // while they spin.
        CovToolJson(C, 'continue_and_wait', CovJson('{"timeoutMs":2500}')).Free;
        LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_HOT_LINE');
        var Stop := CovToolJson(C, 'wait_until_stopped', CovJson('{"timeoutMs":10000}'));
        try
          Check((Stop.GetValue<string>('state', '') = 'stopped') and
            (Stop.GetValue<string>('stopReason', '') = 'breakpoint'), Caption + ': the breakpoint on the hot line ' +
            'did not stop the program: ' + Stop.ToJSON);
        finally
          Stop.Free;
        end;
        CovTool(C, 'remove_all_breakpoints', nil);
        var After := CovToolJson(C, 'continue_and_wait', CovJson('{"timeoutMs":1500}'));
        try
          Check(After.GetValue<string>('state', '') = 'running', Caption + ': continued after its breakpoint was ' +
            'removed at the stop, the program did not run on: ' + After.ToJSON);
        finally
          After.Free;
        end;
        var IsError: Boolean;
        var Detached := C.CallToolText('detach_debugger', nil, IsError);
        Check(not IsError, Caption + ': the detach failed: ' + Detached);
      finally
        C.Free;
      end;
      var ExitCode: DWORD;
      Check(Child.WaitForTheEnd(30000, ExitCode) and (ExitCode = 0), Format('%s: after the detach the program ' +
        'did not end normally (exit code %d, $%x)', [Caption, Integer(ExitCode), ExitCode]));
    finally
      Child.Close;
    end;
  end;
end;

procedure TMcpAttachTests.Attach_BreakpointRemovedWhileOtherThreadsTrapOnIt_TheProgramRunsOn;
begin
  for var Is64 in [True, False] do
    RemoveAHotBreakpointAndRunOn(Is64);
  AssertNoProblems;
end;

procedure TMcpAttachTests.DetachALaunchedProgram(Is64: Boolean);
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64) + ', launched';
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, 'record_launch_detach_' + CovBits(Is64) + '.txt');
  System.SysUtils.DeleteFile(OutFile);
  var Process: THandle := 0;
  try
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-wait-detach -out "' + OutFile + '"')).Free;
      LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_MAIN_FIRST');
      Assert.AreEqual('stopped', LifeContinue(C), Caption + ': the program did not reach its breakpoint');
      var Pid := ChildProcessIdOf(C.ServerProcessId, ExtractFileName(Exe));
      Process := OpenProcess(SYNCHRONIZE or PROCESS_QUERY_INFORMATION or PROCESS_TERMINATE, False, Pid);
      Assert.IsTrue(Process <> 0, Format('%s: the launched process (pid %d) cannot be opened', [Caption, Pid]));
      var Detached := CovToolJson(C, 'detach_debugger', nil);
      try
        Check((Detached.GetValue<string>('state', '') = 'detached') and not Detached.GetValue<Boolean>('hasExited', True),
          Caption + ': not detached: ' + Detached.ToJSON);
      finally
        Detached.Free;
      end;
    finally
      // The server goes away as well: nothing of the debug session may take
      // the program with it.
      C.Free;
    end;
    var Ended := WaitForSingleObject(Process, 30000) = WAIT_OBJECT_0;
    var ExitCode: DWORD := DWORD(-1);
    if Ended then
      GetExitCodeProcess(Process, ExitCode);
    Check(Ended and (ExitCode = 0), Format('%s: after the detach the program did not end normally (exit code %d)',
      [Caption, Integer(ExitCode)]));
    Check(FileExists(OutFile), Caption + ': the program did not run to its last line after the detach (no record): ' +
      'it was ended, not let go');
  finally
    if Process <> 0 then begin
      if WaitForSingleObject(Process, 0) <> WAIT_OBJECT_0 then
        TerminateProcess(Process, 9);
      CloseHandle(Process);
    end;
  end;
end;

procedure TMcpAttachTests.Detach_OfALaunchedProgram_LeavesItRunning_ItEndsByItself;
begin
  for var Is64 in [True, False] do
    DetachALaunchedProgram(Is64);
  AssertNoProblems;
end;

{ TMcpCollectionLifecycleTests }

procedure TMcpCollectionLifecycleTests.RunLongerThanTheWait(Is64: Boolean);
const
  // Three times the wait: the program is still asleep when the first answer
  // has been read and the results queried, on a loaded machine as well.
  SLEEP_MS = 3000;
begin
  var Caption := 'CoverageAccumA ' + CovBits(Is64);
  var Exe := CovFixture('CoverageAccumA.exe', Is64);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Clock := TStopwatch.StartNew;
    var SessionId := '';
    var First := CovToolJson(C, 'profile_run', LifeRunArgs(Exe, '-sleep ' + IntToStr(SLEEP_MS), '{"waitSeconds":1}'));
    try
      var Waited := Clock.ElapsedMilliseconds;
      // It answered when its wait was over, not when the program was.
      Check(First.GetValue<string>('run', '') = 'running', Caption + ': after one second the run is not ' +
        'reported as running: ' + First.ToJSON);
      Check(Waited >= 900, Format('%s: profile_run with waitSeconds 1 answered after %d ms', [Caption, Waited]));
      Check(First.GetValue<string>('debuggee', '') = 'running', Caption + ': the debuggee: ' + First.ToJSON);
      Check(First.GetValue<string>('state', '') = 'collecting', Caption + ': the collection: ' + First.ToJSON);
      Check(First.GetValue<string>('next', '').Contains('profile_wait'), Caption + ': the answer does not say ' +
        'what to call next: ' + First.ToJSON);
      SessionId := First.GetValue<string>('sessionId', '');
    finally
      First.Free;
    end;
    // Readable while it runs: what ran before the sleep, and not what is behind it.
    Check(CovRan(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A')), Caption + ': while the program sleeps, a line it ' +
      'ran reads "' + LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A') + '"');
    Check(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') = '0', Caption + ': while the program sleeps, the ' +
      'line behind the sleep reads "' + LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') + '"');

    var Ended := CovToolJson(C, 'profile_wait', CovJson('{"waitSeconds":30}'));
    try
      Check(Ended.GetValue<string>('run', '') = 'ended', Caption + ': profile_wait did not see the run end: ' +
        Ended.ToJSON);
      Check(Clock.ElapsedMilliseconds >= SLEEP_MS, Format('%s: the run "ended" after %d ms, before the program ' +
        'can have', [Caption, Clock.ElapsedMilliseconds]));
      Check(Ended.GetValue<string>('debuggee', '') = 'exited', Caption + ': the debuggee: ' + Ended.ToJSON);
      Check(Ended.GetValue<string>('endedBy', '') = 'the program ended', Caption + ': ended by: ' + Ended.ToJSON);
      Check(Ended.GetValue<Integer>('exitCode', -1) = 0, Caption + ': the exit code: ' + Ended.ToJSON);
      Check(Ended.GetValue<string>('sessionId', '') = SessionId, Caption + ': profile_wait answers about ' +
        'another session');
      Check((Ended.GetValue<Integer>('lines', 0) > 10) and
        (Ended.GetValue<Integer>('linesCovered', 0) = Ended.GetValue<Integer>('lines', 0) - 1), Caption +
        ': the totals of the ended run (every line but the one that never runs): ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;
    Check(CovRan(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE')), Caption + ': after the run ended, the line ' +
      'behind the sleep reads "' + LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') + '"');

    // Nothing left to wait for: answered at once, with the same end.
    Clock := TStopwatch.StartNew;
    var Again := CovToolJson(C, 'profile_wait', CovJson('{"waitSeconds":30}'));
    try
      Check((Again.GetValue<string>('run', '') = 'ended') and (Clock.ElapsedMilliseconds < 5000), Format(
        '%s: a profile_wait after the end answered "%s" after %d ms', [Caption, Again.GetValue<string>('run', ''),
        Clock.ElapsedMilliseconds]));
    finally
      Again.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.ProfileRun_LongerThanWaitSeconds_IsObservedToItsEndThroughProfileWait;
begin
  for var Is64 in [True, False] do
    RunLongerThanTheWait(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ProfileRun_Duration_EndsTheCollection_AndTheProgramUnlessKeptRunning;
begin
  var Exe := CovFixture('CoverageAccumA.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // The program would sleep for a minute; the run is given one second.
    var Clock := TStopwatch.StartNew;
    var Ended := CovToolJson(C, 'profile_run', LifeRunArgs(Exe, '-sleep 60000', '{"durationSeconds":1}'));
    try
      Check(Ended.GetValue<string>('run', '') = 'ended', 'the run did not end with its duration: ' + Ended.ToJSON);
      Check(Clock.ElapsedMilliseconds < 20000, Format('the run of one second took %d ms', [Clock.ElapsedMilliseconds]));
      Check(Ended.GetValue<string>('endedBy', '') = 'the duration of the run elapsed', 'ended by: ' + Ended.ToJSON);
      Check(Ended.GetValue<string>('debuggee', '') = 'terminated', 'the program was not ended with the run: ' +
        Ended.ToJSON);
      Check(Ended.GetValue('exitCode') = nil, 'a run that was cut short reports an exit code: ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;
    Check(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') = '0', 'the line behind the sleep reads "' +
      LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') + '" in a run that ended before it');
    Check(CovRan(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A')), 'a line before the sleep was not recorded');

    // keepRunning: the collection ends, the program stays under the debugger.
    // The call answers when the COLLECTION ends: nothing stops and nothing exits.
    Clock := TStopwatch.StartNew;
    var Kept := CovToolJson(C, 'profile_run', LifeRunArgs(Exe, '-sleep 60000',
      '{"durationSeconds":1,"keepRunning":true}'));
    try
      Check(Clock.ElapsedMilliseconds < 20000, Format('the kept run of one second answered after %d ms',
        [Clock.ElapsedMilliseconds]));
      Check((Kept.GetValue<string>('run', '') = 'ended') and
        (Kept.GetValue<string>('endedBy', '') = 'the duration of the run elapsed'), 'the kept run: ' + Kept.ToJSON);
      Check(Kept.GetValue<string>('debuggee', '') = 'running', 'keepRunning did not leave the program running: ' +
        Kept.ToJSON);
    finally
      Kept.Free;
    end;
    Check(CovState(C) = 'running', 'the program is not running after the kept run: ' + CovState(C));
    Check(LifeStatusInt(C, 'armed') = 0, 'probes are still in the program after the run ended');
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ProfileRun_AStopDuringTheRun_IsAnswered_AndTheRunGoesOn;
begin
  var Exe := CovFixture('CoverageAccumA.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // A breakpoint set before the program exists waits for it.
    LifeBreakpointAt(C, 'CoverageAccumA.dpr', 'CA_A_AFTER_SLEEP');
    var Stopped := CovToolJson(C, 'profile_run', LifeRunArgs(Exe, ''));
    try
      Check(Stopped.GetValue<string>('run', '') = 'stopped', 'the run does not report the stop: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<string>('debuggee', '') = 'stopped', 'the debuggee: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<string>('state', '') = 'collecting', 'the collection ended with the stop: ' +
        Stopped.ToJSON);
      var Stop := Stopped.GetValue('stop') as TJSONObject;
      Check((Stop <> nil) and (Stop.GetValue<string>('stopReason', '') = 'breakpoint'), 'the answer does not ' +
        'carry the stop: ' + Stopped.ToJSON);
      Check(Stopped.GetValue<string>('next', '').Contains('continue_and_wait'), 'the answer does not say how to ' +
        'go on: ' + Stopped.ToJSON);
    finally
      Stopped.Free;
    end;
    // Still stopped: a wait answers at once, with the same stop.
    var Still := CovToolJson(C, 'profile_wait', nil);
    try
      Check(Still.GetValue<string>('run', '') = 'stopped', 'profile_wait at a stop: ' + Still.ToJSON);
    finally
      Still.Free;
    end;
    Check(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE') = '0', 'the line behind the breakpoint already ran');
    CovTool(C, 'remove_all_breakpoints', nil);
    Check(LifeContinue(C) = 'exited', 'the program did not run to its end after the stop');
    var Ended := CovToolJson(C, 'profile_wait', nil);
    try
      Check((Ended.GetValue<string>('run', '') = 'ended') and (Ended.GetValue<Integer>('exitCode', -1) = 0),
        'the run after the stop: ' + Ended.ToJSON);
    finally
      Ended.Free;
    end;
    Check(CovRan(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A_LATE')), 'the line behind the breakpoint was not ' +
      'recorded');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ProfileRunAndWait_RefusedRequests_SayWhy;
var
  C: TMcpTestClient;

  procedure Refused(const Tool, ArgsJson, Expected: string);
  begin
    var Reason := CovToolError(C, Tool, CovJson(ArgsJson));
    Check(Reason.Contains(Expected), Format('%s %s was refused with "%s", expected "%s"', [Tool, ArgsJson, Reason,
      Expected]));
    Check(CovState(C) = 'none', Format('the refused %s %s left a debug session: %s', [Tool, ArgsJson, CovState(C)]));
  end;

begin
  var Exe := CovQ(CovFixture('CoverageAccumA.exe', True));
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    Refused('profile_run', '{}', 'exactly one of program, project');
    Refused('profile_run', '{"program":' + Exe + ',"configFile":"x.json"}', 'exactly one of program, project');
    Refused('profile_run', '{"program":' + Exe + ',"bogus":1}', 'Unknown argument bogus. profile_run takes program');
    Refused('profile_run', '{"program":' + Exe + ',"profile":{"mode":"coverage"}}', 'pass the fields of the ' +
      'collection as arguments');
    Refused('profile_run', '{"program":' + Exe + ',"level":"routine"}', 'level is a field of a timing collection');
    Refused('profile_run', '{"program":' + Exe + ',"mode":"instrumenting"}', 'mode "instrumenting" is not available yet');
    Refused('profile_run', '{"program":' + Exe + ',"waitSeconds":9999}', 'waitSeconds must be an integer in 0..600');
    Refused('profile_run', '{"program":' + Exe + ',"durationSeconds":-1}', 'durationSeconds must be 0');
    Refused('profile_run', '{"program":' + Exe + ',"keepRunning":true}', 'keepRunning says what becomes of');
    Refused('profile_run', '{"program":"C:\\no\\such\\program.exe"}', 'Program not found');
    Refused('profile_wait', '{"waitSeconds":-1}', 'waitSeconds must be an integer in 0..600');
    Refused('profile_wait', '{"sessionId":"another session"}', 'there is none');
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a refused run stored a session');

    // No collection at all: nothing to wait for, answered at once.
    var Clock := TStopwatch.StartNew;
    var None := CovToolJson(C, 'profile_wait', CovJson('{"waitSeconds":30}'));
    try
      Check((None.GetValue<string>('run', '') = 'none') and (Clock.ElapsedMilliseconds < 5000), Format(
        'profile_wait with no collection answered "%s" after %d ms', [None.GetValue<string>('run', ''),
        Clock.ElapsedMilliseconds]));
    finally
      None.Free;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.SecondWaitingCall_IsRefused_AndTheFirstStillAnswers;
begin
  var Exe := CovFixture('CoverageAccumA.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-sleep 5000')).Free;
    // The first waiting call: sent, and not answered until the program ends.
    var Waiting := C.SendTool('continue_and_wait', CovJson('{"timeoutMs":25000}'));
    for var Tool in ['wait_until_stopped', 'step_over', 'continue_and_wait', 'profile_wait', 'launch_debuggee'] do begin
      var Reason := CovToolError(C, Tool, nil);
      Check(Reason.Contains('continue_and_wait (request id ' + IntToStr(Waiting) + ') is still waiting') and
        Reason.Contains('One waiting call at a time') and Reason.StartsWith(Tool + ' was not started'),
        Format('%s while a call waits was refused with: %s', [Tool, Reason]));
    end;
    // A tool that does not wait works meanwhile.
    Check(CovState(C) = 'running', 'get_debug_session_status while a call waits: ' + CovState(C));
    Check(LifeStatusText(C, 'state') = 'idle', 'profile_status while a call waits');
    // The first call was not displaced: its answer is the end of the program.
    var IsError: Boolean;
    var Answer := CovJson(C.ReadToolText(Waiting, IsError));
    try
      Check((not IsError) and (Answer.GetValue<string>('state', '') = 'exited'), 'the call that was waiting ' +
        'answered: ' + Answer.ToJSON);
    finally
      Answer.Free;
    end;
    // Nothing waits any more: a wait-class call is taken again.
    Check(not CovTool(C, 'wait_until_stopped', nil).Contains('was not started'), 'a wait-class call after the ' +
      'answer is still refused');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.Pause_WhileACallWaits_MakesThatCallAnswer;
begin
  var Exe := CovFixture('CoverageAccumA.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // A run that would last a minute, and a call that waits for it.
    var First := CovToolJson(C, 'profile_run', LifeRunArgs(Exe, '-sleep 60000', '{"waitSeconds":0}'));
    try
      Check(First.GetValue<string>('run', '') = 'running', 'profile_run with waitSeconds 0: ' + First.ToJSON);
    finally
      First.Free;
    end;
    var Waiting := C.SendTool('profile_wait', CovJson('{"waitSeconds":25}'));
    var Paused := CovToolJson(C, 'pause_execution', nil);
    try
      Check(Paused.GetValue<Boolean>('pauseRequested', False) and
        Paused.GetValue<string>('answeredBy', '').Contains('profile_wait (request id ' + IntToStr(Waiting) + ')'),
        'pause_execution while a call waits: ' + Paused.ToJSON);
    finally
      Paused.Free;
    end;
    var IsError: Boolean;
    var Answer := CovJson(C.ReadToolText(Waiting, IsError));
    try
      Check((not IsError) and (Answer.GetValue<string>('run', '') = 'stopped'), 'the waiting profile_wait did ' +
        'not answer with the stop: ' + Answer.ToJSON);
      var Stop := Answer.GetValue('stop') as TJSONObject;
      Check((Stop <> nil) and (Stop.GetValue<string>('stopReason', '') = 'pause'), 'the stop it carries is not ' +
        'the pause: ' + Answer.ToJSON);
    finally
      Answer.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.AccumulateTwoExecutables(Is64: Boolean);
begin
  var Caption := 'CoverageAccum ' + CovBits(Is64);
  var SessionId := '';
  var LinesA, CoveredA: Integer;
  // The first executable, by one server process.
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', Is64), '', '{"name":"both"}'), Caption);
    LifeTotalRow(C, SessionId, LinesA, CoveredA);
    var Unused: Integer;
    Check(not LifeFileRow(C, SessionId, ACCUM_ONLY_B, Unused, Unused), Caption + ': after the first run the ' +
      'session holds a unit only the second program links');
  finally
    C.Free;
  end;

  // The second, by ANOTHER server process, into the same session.
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionsBefore := CovLinesOf(CovTool(C, 'profile_sessions', nil))[0];
    var Second := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumB.exe', Is64), '',
      '{"appendTo":' + CovQ(SessionId) + '}'), Caption);
    Check(Second = SessionId, Caption + ': the appended run went into session ' + Second);
    Check(CovLinesOf(CovTool(C, 'profile_sessions', nil))[0] = SessionsBefore, Caption + ': appending created a ' +
      'session: ' + CovLinesOf(CovTool(C, 'profile_sessions', nil))[0]);

    var Lines, Covered: Integer;
    var Summary := LifeTotalRow(C, SessionId, Lines, Covered);
    Check(CovLinesOf(Summary)[0].Contains(' state=ready runs=2 name="both"'), Caption + ': the session line: ' +
      CovLinesOf(Summary)[0]);
    // The union: more lines than the first program alone holds, every one of
    // the first still there.
    Check((Lines > LinesA) and (Covered > CoveredA), Format('%s: %d of %d lines after both runs, %d of %d after ' +
      'the first', [Caption, Covered, Lines, CoveredA, LinesA]));
    // A line both programs ran reads "at least two runs"; a line one of them
    // ran reads one; a line neither ran reads 0.
    Check(CovReadsTwice(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH', SessionId)), Caption + ': a line both programs ' +
      'ran reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH', SessionId) + '"');
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A', SessionId)), Caption + ': a line only the first ' +
      'program ran reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A', SessionId) + '"');
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B', SessionId)), Caption + ': a line only the second ' +
      'program ran reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B', SessionId) + '"');
    Check(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A_NEVER', SessionId) = '0', Caption + ': a line neither ran ' +
      'reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A_NEVER', SessionId) + '"');
    Check(CovRan(LifeMarkerHits(C, ACCUM_ONLY_A, 'CA_ONLY_A', SessionId)) and
      CovRan(LifeMarkerHits(C, ACCUM_ONLY_B, 'CA_ONLY_B', SessionId)), Caption + ': a unit only one program links ' +
      'lost its lines');

    var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
    Check(Report.Contains('  #1 CoverageAccumA.exe state=ready exit=0 ') and
      Report.Contains('  #2 CoverageAccumB.exe state=ready exit=0 '), Caption + ': profile_report does not list ' +
      'the two runs: ' + Report);
    var ByModule := CovTool(C, 'coverage_summary', CovJson('{"by":"module","sessionId":' + CovQ(SessionId) + '}'));
    var ModuleLines, ModuleCovered: Integer;
    Check(CovSummaryRow(ByModule, 'CoverageAccumA.exe', ModuleLines, ModuleCovered) and (ModuleLines = LinesA) and
      CovSummaryRow(ByModule, 'CoverageAccumB.exe', ModuleLines, ModuleCovered), Caption + ': coverage_summary by ' +
      'module does not hold both programs: ' + ByModule);
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.TwoExecutables_AccumulateIntoOneSession_TheSecondFromAnotherServerProcess;
begin
  for var Is64 in [True, False] do
    AccumulateTwoExecutables(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.TwoServers_CollectIntoOneSessionAtTheSameTime;
begin
  var First := TMcpTestClient.Start(CovMcpExe);
  try
    First.Call('initialize', nil).Free;
    // The first program, held at a breakpoint in its middle with its
    // collection running (a stop, not a sleep: nothing here depends on time).
    CovToolJson(First, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageAccumA.exe', True), '',
      '{"mode":"coverage","name":"shared","include":' + ACCUM_INCLUDE + '}')).Free;
    CovWaitUntilArmed(First);
    var SessionId := LifeStatusText(First, 'sessionId');
    LifeBreakpointAt(First, 'CoverageAccumA.dpr', 'CA_A_AFTER_SLEEP');
    Assert.AreEqual('stopped', LifeContinue(First), 'the first program did not reach its breakpoint');
    Check(LifeStatusText(First, 'state') = 'collecting', 'the first collection is not running');

    // The second program, by another server, into the same session, from its
    // first line to its last while the first one is held.
    var Second := TMcpTestClient.Start(CovMcpExe);
    try
      Second.Call('initialize', nil).Free;
      Check(LifeRunToItsEnd(Second, LifeRunArgs(CovFixture('CoverageAccumB.exe', True), '',
        '{"appendTo":' + CovQ(SessionId) + '}'), 'the second server') = SessionId, 'the second run went elsewhere');
      // Its run has ended; the session has not: the first server still collects.
      var Meanwhile := CovLinesOf(CovTool(Second, 'coverage_summary', CovSessionArg(SessionId)))[0];
      Check(Meanwhile.Contains(' state=collecting runs=2 '), 'while the first server still collects, the ' +
        'session line reads: ' + Meanwhile);
      Check(CovRan(LifeMarkerHits(Second, ACCUM_ONLY_B, 'CA_ONLY_B', SessionId)), 'the second run''s lines are ' +
        'not in the session');

      CovTool(First, 'remove_all_breakpoints', nil);
      Assert.AreEqual('exited', LifeContinue(First), 'the first program did not run to its end');
      var Ended := CovToolJson(First, 'profile_wait', CovJson('{"waitSeconds":30}'));
      try
        Check((Ended.GetValue<string>('run', '') = 'ended') and (Ended.GetValue<Integer>('exitCode', -1) = 0),
          'the first run: ' + Ended.ToJSON);
      finally
        Ended.Free;
      end;
      var Afterwards := CovLinesOf(CovTool(Second, 'coverage_summary', CovSessionArg(SessionId)))[0];
      Check(Afterwards.Contains(' state=ready runs=2 '), 'after both runs ended the session line reads: ' + Afterwards);
      // Nothing was lost on either side.
      Check(CovReadsTwice(LifeMarkerHits(Second, ACCUM_SHARED, 'CA_SHARED_BOTH', SessionId)), 'the line both programs ' +
        'ran reads "' + LifeMarkerHits(Second, ACCUM_SHARED, 'CA_SHARED_BOTH', SessionId) + '"');
      Check(CovRan(LifeMarkerHits(Second, ACCUM_ONLY_A, 'CA_ONLY_A_LATE', SessionId)) and
        CovRan(LifeMarkerHits(Second, ACCUM_ONLY_B, 'CA_ONLY_B', SessionId)) and
        CovRan(LifeMarkerHits(Second, ACCUM_SHARED, 'CA_SHARED_A', SessionId)) and
        CovRan(LifeMarkerHits(Second, ACCUM_SHARED, 'CA_SHARED_B', SessionId)), 'a line one of the two programs ' +
        'ran is missing from the session');
    finally
      Second.Free;
    end;
  finally
    First.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.AppendTo_RefusedRequests_StartNothing;
begin
  var Exe := CovFixture('CoverageAccumB.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var Unknown := CovToolError(C, 'profile_run', LifeRunArgs(Exe, '', '{"appendTo":"no such session"}'));
    Check(Unknown.Contains('appendTo: no stored session "no such session"'), 'an unknown session: ' + Unknown);
    Check(CovState(C) = 'none', 'the refused run left a debug session: ' + CovState(C));
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a refused appendTo stored a session');

    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), ''), 'the first run');
    var Both := CovToolError(C, 'profile_run', LifeRunArgs(Exe, '', '{"name":"x","appendTo":' + CovQ(SessionId) + '}'));
    Check(Both.Contains('name names a new session and appendTo an existing one'), 'name with appendTo: ' + Both);
    // The same through the profile of a launch tool: refused before a process exists.
    var Launch := CovToolError(C, 'launch_debuggee', CovLaunchArgs(Exe, '',
      '{"mode":"coverage","appendTo":"no such session"}'));
    Check(Launch.Contains('appendTo: no stored session'), 'a launch with an unknown appendTo: ' + Launch);
    Check(CovState(C) <> 'stopped', 'the refused launch started the program');
    // Nothing was added to the session meanwhile.
    Check(CovLinesOf(CovTool(C, 'coverage_summary', CovSessionArg(SessionId)))[0].Contains(' runs=1'),
      'a refused request added a run');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.AppendTo_ARunThatCannotStart_LeavesTheSessionReady;
begin
  // A file Windows will not start as a program: a DLL under the name of one.
  var NotAProgram := TPath.Combine(FScratch, 'NotAProgram.exe');
  TFile.Copy(CovFixture('BreakpointSampleLib.dll', True), NotAProgram);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), ''), 'the first run');
    var Lines, Covered: Integer;
    LifeTotalRow(C, SessionId, Lines, Covered);

    var Reason := CovToolError(C, 'profile_run', LifeRunArgs(NotAProgram, '', '{"appendTo":' + CovQ(SessionId) + '}'));
    Check(Reason.Contains('Cannot start'), 'a program that cannot be started was refused with: ' + Reason);
    Check(CovState(C) = 'none', 'the failed launch left a debug session: ' + CovState(C));

    // The session is what its first run made it; the run that failed is listed as that.
    var LinesAfter, CoveredAfter: Integer;
    var Summary := LifeTotalRow(C, SessionId, LinesAfter, CoveredAfter);
    Check(CovLinesOf(Summary)[0].Contains(' state=ready runs=2'), 'after a run that could not start the session ' +
      'line reads: ' + CovLinesOf(Summary)[0]);
    Check((LinesAfter = Lines) and (CoveredAfter = Covered), Format('the session had %d of %d lines and has %d of %d',
      [Covered, Lines, CoveredAfter, LinesAfter]));
    var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
    Check(Report.Contains('  #2 NotAProgram.exe state=failed ') and not Report.Contains('error: '), 'profile_report ' +
      'after a run that could not start: ' + Report);
    // And it still takes a run.
    LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumB.exe', True), '', '{"appendTo":' + CovQ(SessionId) + '}'),
      'the run after the failed one');
    Check(CovLinesOf(CovTool(C, 'coverage_summary', CovSessionArg(SessionId)))[0].Contains(' state=ready runs=3'),
      'the session after a third run');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ReferenceAddsExactlyTheUnlinkedUnit(Is64: Boolean);
const
  MEASURED: array[0..2] of string = (ACCUM_SHARED, ACCUM_ONLY_A, ACCUM_ONLY_B);
begin
  var Caption := 'CoverageAccum ' + CovBits(Is64);
  var App := CovFixture('CoverageAccumApp.exe', Is64);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', Is64), ''), Caption);
    LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumB.exe', Is64), '', '{"appendTo":' + CovQ(SessionId) + '}'),
      Caption);

    // WITHOUT a reference: the unit neither program links does not exist.
    var Lines, Covered, Unused: Integer;
    var Before := LifeTotalRow(C, SessionId, Lines, Covered);
    Check(CovLinesOf(Before)[1] = COV_TOTAL_LINE, Caption + ': without a reference the header says: ' +
      CovLinesOf(Before)[1]);
    Check(not LifeFileRow(C, SessionId, ACCUM_UNLINKED, Unused, Unused), Caption + ': without a reference the ' +
      'session holds the unit no program links');
    var FileLines, FileCovered: array[0..2] of Integer;
    for var I := 0 to High(MEASURED) do
      Check(LifeFileRow(C, SessionId, MEASURED[I], FileLines[I], FileCovered[I]), Caption + ': the session does ' +
        'not hold ' + MEASURED[I]);

    var Reference := CovToolJson(C, 'coverage_reference', CovJson('{"sessionId":' + CovQ(SessionId) +
      ',"binaries":[' + CovQ(App) + '],"sourceRoot":' + CovQ(CovTargetDir) + ',"include":' + ACCUM_INCLUDE + '}'));
    var ReferenceLines := 0;
    try
      Check(not Reference.GetValue<Boolean>('created', True), Caption + ': the reference created a session: ' +
        Reference.ToJSON);
      Check(Reference.GetValue<Integer>('measuredOnlyLines', -1) = 0, Caption + ': lines found only in the ' +
        'measured modules: ' + Reference.ToJSON);
      ReferenceLines := Reference.GetValue<Integer>('referenceLines', 0);
      var Binaries := Reference.GetValue('binaries') as TJSONArray;
      Check((Binaries <> nil) and (Binaries.Count = 1) and
        ((Binaries.Items[0] as TJSONObject).GetValue<Integer>('staleFiles', -1) = 0) and
        ((Binaries.Items[0] as TJSONObject).GetValue<string>('formats', '').Contains('td32')), Caption +
        ': the reference binary: ' + Reference.ToJSON);
    finally
      Reference.Free;
    end;

    // WITH it: the total grows by exactly the lines of that unit. Nothing
    // else moves: not what ran, not a line of another file.
    var LinesAfter, CoveredAfter, UnlinkedLines, UnlinkedCovered: Integer;
    var After := LifeTotalRow(C, SessionId, LinesAfter, CoveredAfter);
    Check(LifeFileRow(C, SessionId, ACCUM_UNLINKED, UnlinkedLines, UnlinkedCovered) and (UnlinkedCovered = 0),
      Caption + ': with the reference the unit no program links is not there with zero lines covered');
    // Two routines of three and five lines; the unit's final `end.` has code
    // of its own on x64 only.
    Check(UnlinkedLines >= 8, Format('%s: the unit no program links has %d lines', [Caption, UnlinkedLines]));
    Check(LinesAfter = Lines + UnlinkedLines, Format('%s: %d lines before the reference, %d after; the unit no ' +
      'program links has %d', [Caption, Lines, LinesAfter, UnlinkedLines]));
    Check(CoveredAfter = Covered, Format('%s: %d lines covered before the reference, %d after', [Caption, Covered,
      CoveredAfter]));
    Check(ReferenceLines = LinesAfter, Format('%s: the reference holds %d lines, the session %d', [Caption,
      ReferenceLines, LinesAfter]));
    for var I := 0 to High(MEASURED) do begin
      var NowLines, NowCovered: Integer;
      Check(LifeFileRow(C, SessionId, MEASURED[I], NowLines, NowCovered) and (NowLines = FileLines[I]) and
        (NowCovered = FileCovered[I]), Format('%s: %s had %d of %d lines before the reference and %d of %d after',
        [Caption, MEASURED[I], FileCovered[I], FileLines[I], NowCovered, NowLines]));
    end;
    // The percentage dropped by that much, and the header says of what it is.
    Check(CovLinesOf(After)[1] = ACCUM_REFERENCE_LINE, Caption + ': with a reference the header says: ' +
      CovLinesOf(After)[1]);
    var Percent := Format('%.1f%%', [100.0 * Covered / (Lines + UnlinkedLines)], TFormatSettings.Invariant);
    Check(CovLinesOf(After)[High(CovLinesOf(After))].Contains(' ' + Percent + ' '), Format('%s: the total row ' +
      'does not read %s: %s', [Caption, Percent, CovLinesOf(After)[High(CovLinesOf(After))]]));
    // What a test still has to reach now includes the unit nobody links.
    var Uncovered := CovUncoveredLines(CovTool(C, 'coverage_uncovered', CovJson('{"sessionId":' + CovQ(SessionId) +
      ',"file":' + CovQ(ACCUM_UNLINKED) + '}')));
    try
      Check(Uncovered.Contains(CovMarker(ACCUM_UNLINKED, 'CA_UNLINKED')) and (Uncovered.Count = UnlinkedLines),
        Format('%s: coverage_uncovered lists %d lines of the unit no program links', [Caption, Uncovered.Count]));
    finally
      Uncovered.Free;
    end;
    var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
    Check(Report.Contains(Format('reference (%d line(s) of the total; 0 more found only in the measured modules):',
      [LinesAfter])) and Report.Contains('  ' + App + ' lines=' + IntToStr(LinesAfter) + ' formats='), Caption +
      ': profile_report does not describe the reference: ' + Report);
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Reference_TheTotalGrowsByExactlyTheLinesOfTheUnitNoProgramLinks;
begin
  for var Is64 in [True, False] do
    ReferenceAddsExactlyTheUnlinkedUnit(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ReferenceBeforeTheFirstRun(Is64: Boolean);
begin
  var Caption := 'CoverageAccum ' + CovBits(Is64);
  var App := CovFixture('CoverageAccumApp.exe', Is64);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // No session yet: one is created to hold the reference. Its scope is the
    // source root: every file of the project under it, the program's included.
    var SessionId := '';
    var ReferenceLines := 0;
    var Reference := CovToolJson(C, 'coverage_reference', CovJson('{"name":"the project","binaries":[' + CovQ(App) +
      '],"sourceRoot":' + CovQ(CovTargetDir) + '}'));
    try
      Check(Reference.GetValue<Boolean>('created', False), Caption + ': no session was created for the ' +
        'reference: ' + Reference.ToJSON);
      SessionId := Reference.GetValue<string>('sessionId', '');
      ReferenceLines := Reference.GetValue<Integer>('lines', 0);
      Check(SessionId.Contains('the_project-coverage') and (ReferenceLines > 30) and
        (Reference.GetValue<Integer>('linesCovered', -1) = 0), Caption + ': the session of the reference: ' +
        Reference.ToJSON);
      Check(Reference.GetValue<string>('next', '').Contains('appendTo'), Caption + ': the answer does not say ' +
        'how to add the runs: ' + Reference.ToJSON);
    finally
      Reference.Free;
    end;
    var Lines, Covered: Integer;
    Check(LifeFileRow(C, SessionId, 'CoverageAccumApp.dpr', Lines, Covered) and (Covered = 0), Caption +
      ': the reference does not hold the program''s own source');

    // A run added to it, with no scope of its own: the reference's files are
    // what is measured.
    LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', Is64), '', '{"include":null,"appendTo":' +
      CovQ(SessionId) + '}'), Caption);
    Check(LifeStatusText(C, 'scope') = 'the source files of the reference', Caption + ': the scope of the run: ' +
      LifeStatusText(C, 'scope'));
    // The test program's own source is no file of the project: not measured.
    Check(not LifeFileRow(C, SessionId, 'CoverageAccumA.dpr', Lines, Covered), Caption + ': the test program''s ' +
      'own source was measured');
    Check(LifeFileRow(C, SessionId, ACCUM_ONLY_A, Lines, Covered) and (Covered = Lines), Caption + ': the unit ' +
      'the test program links is not fully covered');
    Check(LifeFileRow(C, SessionId, ACCUM_UNLINKED, Lines, Covered) and (Covered = 0), Caption + ': the unit no ' +
      'test program links');
    var LinesAfter, CoveredAfter: Integer;
    var Summary := LifeTotalRow(C, SessionId, LinesAfter, CoveredAfter);
    Check(CovLinesOf(Summary)[1].StartsWith('total = lines with code in the reference CoverageAccumApp.exe'),
      Caption + ': the header: ' + CovLinesOf(Summary)[1]);
    Check(CovLinesOf(Summary)[0].Contains(' runs=1 name="the project"'), Caption + ': the session line: ' +
      CovLinesOf(Summary)[0]);
    // The run added what it ran and no line of its own (on a 32-bit build
    // the `end.` of a unit can land on the next routine and count once).
    Check((CoveredAfter > 10) and (LinesAfter >= ReferenceLines) and (LinesAfter <= ReferenceLines + 1), Format(
      '%s: %d lines in the reference, %d after the run, %d covered', [Caption, ReferenceLines, LinesAfter,
      CoveredAfter]));
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Reference_BeforeTheFirstRun_FixesTheScopeOfTheRuns;
begin
  for var Is64 in [True, False] do
    ReferenceBeforeTheFirstRun(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.Reference_OnTheCollection_AndRefusedRequests;
begin
  var App := CovFixture('CoverageAccumApp.exe', True);
  var NoDebugInfo := CovFixture('NoDebugExe.exe', True);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // What a reference refuses: nothing is read and no session is created.
    var Refusals: TArray<string> := [
      '{"name":"x"}|Pass binaries',
      '{"name":"x","binaries":["C:\\no\\such.bpl"]}|reference: no such file',
      '{"name":"x","binaries":[' + CovQ(NoDebugInfo) + ']}|cannot be measured',
      '{"name":"x","binaries":[' + CovQ(App) + ',' + CovQ(NoDebugInfo) + ']}|Nothing was added',
      '{"name":"x","binaries":[' + CovQ(App) + '],"project":"p"}|binaries (paths) or project',
      '{"name":"x","sessionId":"y","binaries":[' + CovQ(App) + ']}|not both',
      '{"name":"x","binaries":[' + CovQ(App) + '],"include":["nokind:zzz"]}|nokind:zzz',
      '{"binaries":[' + CovQ(App) + ']}|pass name to create a session',
      '{"sessionId":"no such session","binaries":[' + CovQ(App) + ']}|No stored session "no such session"'];
    for var Refusal in Refusals do begin
      var Parts := Refusal.Split(['|']);
      var Reason := CovToolError(C, 'coverage_reference', CovJson(Parts[0]));
      Check(Reason.Contains(Parts[1]), Format('coverage_reference %s was refused with "%s", expected "%s"',
        [Parts[0], Reason, Parts[1]]));
    end;
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'a refused reference stored a session');

    // A launch whose reference cannot be read is refused before a process exists.
    var Launch := CovToolError(C, 'profile_run', LifeRunArgs(CovFixture('CoverageAccumA.exe', True), '',
      '{"reference":[' + CovQ(NoDebugInfo) + ']}'));
    Check(Launch.Contains('cannot be measured') and (CovState(C) = 'none'), 'a run with an unusable reference: ' +
      Launch);
    Check(CovTool(C, 'profile_sessions', nil).StartsWith('No sessions under'), 'the refused run stored a session');

    // `reference` on the collection: read into the new session before the
    // run, so the unit the test program does not link is there from the start.
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), '',
      '{"reference":[' + CovQ(App) + ']}'), 'a run with a reference');
    var Lines, Covered: Integer;
    var Summary := LifeTotalRow(C, SessionId, Lines, Covered);
    Check(CovLinesOf(Summary)[1] = ACCUM_REFERENCE_LINE, 'the header of a run with a reference: ' +
      CovLinesOf(Summary)[1]);
    Check(LifeFileRow(C, SessionId, ACCUM_UNLINKED, Lines, Covered) and (Covered = 0) and
      LifeFileRow(C, SessionId, ACCUM_ONLY_B, Lines, Covered) and (Covered = 0), 'the units the test program ' +
      'does not link are not lines with zero hits');
    // An archive is a copy: it takes no reference.
    var Archived := CovToolJson(C, 'profile_archive', CovJson('{"name":"copy"}'));
    try
      var Reason := CovToolError(C, 'coverage_reference', CovJson('{"sessionId":' +
        CovQ(Archived.GetValue<string>('database', '')) + ',"binaries":[' + CovQ(App) + ']}'));
      Check(Reason.Contains('An archive is a copy'), 'a reference into an archive: ' + Reason);
    finally
      Archived.Free;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ReferenceHoldsAnonymousMethodBodies(Is64: Boolean);
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, 'record_reference_' + CovBits(Is64) + '.txt');
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // The program as its own reference, scoped by the source root: every line
    // the collector measures must be a line the reference holds.
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(Exe, '-out "' + OutFile + '"', '{"include":null,"reference":[' +
      CovQ(Exe) + ']}'), Caption);
    Check(LifeStatusText(C, 'scope') = 'the source files of the reference', Caption + ': the scope: ' +
      LifeStatusText(C, 'scope'));
    var Lines, Covered: Integer;
    var Summary := LifeTotalRow(C, SessionId, Lines, Covered);
    Check((Lines > 150) and (Covered > 100), Format('%s: %d of %d lines', [Caption, Covered, Lines]));
    var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
    Check(Report.Contains(Format('reference (%d line(s) of the total; 0 more found only in the measured modules):',
      [Lines])), Caption + ': lines of the program are missing from its own reference: ' +
      CovLinesOf(Summary)[1]);
    // The body of the anonymous method ran and is a line of the session.
    var Anonymous := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'Ran(29);');
    Check(Anonymous > 0, 'the anonymous method''s mark was not found in the fixture');
    var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE, SessionId);
    try
      Check(CovRan(CovHits(Annotated, Anonymous)), Format('%s: the body of the anonymous method (line %d) reads "%s"',
        [Caption, Anonymous, CovHits(Annotated, Anonymous)]));
    finally
      Annotated.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Reference_HoldsTheLinesOutsideRoutineRanges_ThatTheCollectorMeasures;
begin
  for var Is64 in [True, False] do
    ReferenceHoldsAnonymousMethodBodies(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.PauseAndResume(Is64, StartPaused: Boolean);
const
  FIRST_MARK = 60;   // the first statement of the main block: runs in the first pause
  LAST_MARK  = 62;   // its last but one: runs in the second pause
begin
  var Caption := Format('ProfilerSample %s, startPaused %s', [CovBits(Is64), BoolToStr(StartPaused, True)]);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, Format('record_pause_%s_%d.txt', [CovBits(Is64), Ord(StartPaused)]));
  var Reference := CovReference(Is64, FScratch);
  var Marks := CovMarkLines;
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var ProfileJson := '{"mode":"coverage"}';
    if StartPaused then
      ProfileJson := '{"mode":"coverage","startPaused":true}';
    var Entry := CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-out "' + OutFile + '"', ProfileJson));
    try
      var Named := Entry.GetValue('profile') as TJSONObject;
      var Expected := 'collecting';
      if StartPaused then
        Expected := 'paused';
      Check((Named <> nil) and (Named.GetValue<string>('state', '') = Expected), Caption + ': the entry stop ' +
        'does not name a collection that is ' + Expected + ': ' + Entry.ToJSON);
    finally
      Entry.Free;
    end;
    LifeWaitUntilArmed(C);
    if not StartPaused then begin
      var Paused := CovToolJson(C, 'profile_pause', nil);
      try
        Check(Paused.GetValue<string>('state', '') = 'paused', Caption + ': profile_pause: ' + Paused.ToJSON);
      finally
        Paused.Free;
      end;
    end;
    Check(CovToolError(C, 'profile_pause', nil).Contains('already paused'), Caption + ': a second profile_pause');
    // What was recorded before the pause: nothing when the collection started
    // paused; otherwise the program's entry line, whose probe the entry stop
    // itself fired.
    var HitsAtThePause := LifeStatusInt(C, 'hits');
    Check(HitsAtThePause <= 1, Format('%s: %d hits at the entry stop', [Caption, HitsAtThePause]));

    // The first half of the program runs while the collection is paused.
    LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_LAYER_BEFORE');
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop in the middle');
    var WhilePaused := CovToolJson(C, 'profile_status', nil);
    try
      Check(WhilePaused.GetValue<string>('state', '') = 'paused', Caption + ': not paused: ' + WhilePaused.ToJSON);
      // Nothing was recorded. The counting sites stayed in the program and
      // counted on (the pause leaves out what they gained); the one-shots the
      // program ran through were taken away and wait to be written back.
      Check(WhilePaused.GetValue<Integer>('hits', -1) = HitsAtThePause, Caption + ': hits were recorded while ' +
        'paused: ' + WhilePaused.ToJSON);
      var Forms := WhilePaused.GetValue('probeForms') as TJSONObject;
      var CountingSites := 0;
      if Forms <> nil then
        CountingSites := Forms.GetValue<Integer>('retargetedCall', 0) + Forms.GetValue<Integer>('jump', 0) +
          Forms.GetValue<Integer>('callForm', 0) + Forms.GetValue<Integer>('entered', 0);
      Check(CountingSites > 20, Caption + ': too few counting sites stayed in the program: ' + WhilePaused.ToJSON);
      Check(WhilePaused.GetValue<Integer>('armed', -1) >= CountingSites, Caption + ': the counting sites are not ' +
        'counted as armed: ' + WhilePaused.ToJSON);
    finally
      WhilePaused.Free;
    end;

    var Resumed := CovToolJson(C, 'profile_resume', nil);
    try
      Check(Resumed.GetValue<string>('state', '') = 'collecting', Caption + ': profile_resume: ' + Resumed.ToJSON);
      // Every parked one-shot is back in the program.
      Check(Resumed.GetValue<Integer>('parked', 0) = 0, Caption + ': after the resume the parked probes are not ' +
        'all armed again: ' + Resumed.ToJSON);
    finally
      Resumed.Free;
    end;
    Check(CovToolError(C, 'profile_resume', nil).Contains('not paused'), Caption + ': a second profile_resume');

    // The loop between the two breakpoints runs while it records.
    LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_BEFORE_TWICE');
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no second stop');
    CovToolJson(C, 'profile_pause', nil).Free;
    CovTool(C, 'remove_all_breakpoints', nil);
    // The rest runs in a second pause, and the collection ends in it.
    Assert.AreEqual('exited', LifeContinue(C), Caption + ': the program did not run to its end');
    Check(LifeStatusText(C, 'state') = 'ready', Caption + ': the collection did not end with the program');

    var Written := CovReadRecord(OutFile);
    Assert.IsTrue(Written.Valid, Caption + ': the program wrote no record');
    Check(Written.Sink = Reference.Sink, Format('%s: the program computed %s, an undisturbed run computes %s',
      [Caption, Written.Sink, Reference.Sink]));

    var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
    try
      // It ran -- the program says so -- while the collection was paused.
      Check(Written.Ran[FIRST_MARK] and (CovHits(Annotated, Marks[FIRST_MARK]) = '0'), Caption + ': a line that ' +
        'ran in the first pause reads "' + CovHits(Annotated, Marks[FIRST_MARK]) + '"');
      Check(Written.Ran[LAST_MARK] and (CovHits(Annotated, Marks[LAST_MARK]) = '0'), Caption + ': a line that ' +
        'ran in the second pause reads "' + CovHits(Annotated, Marks[LAST_MARK]) + '"');
      // Between the pauses it recorded.
      for var Marker in ['PS_LAYER_BEFORE', 'PS_LAYER_A', 'PS_LAYER_B'] do
        Check(CovRan(CovHits(Annotated, CovMarker(COV_SAMPLE_SOURCE, Marker))), Format('%s: %s, which ran while ' +
          'the collection recorded, reads "%s"', [Caption, Marker, CovHits(Annotated, CovMarker(COV_SAMPLE_SOURCE,
          Marker))]));
      // The body of Ran ran in the first pause (its probe was parked) and
      // again after the resume: recorded only because the resume wrote the
      // probe back.
      var Body := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'GRan[Index] := 1;');
      Check(CovRan(CovHits(Annotated, Body)), Format('%s: line %d, which ran while paused and again after the ' +
        'resume, reads "%s": its probe was not written back', [Caption, Body, CovHits(Annotated, Body)]));
    finally
      Annotated.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.PauseAndResume_LinesThatRunWhilePausedAreNotRecorded;
begin
  for var Is64 in [True, False] do
    for var StartPaused in [False, True] do
      PauseAndResume(Is64, StartPaused);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ClearInTheMiddle(Is64: Boolean);
const
  FIRST_MARK = 60;
  LAST_MARK  = 62;
begin
  var Caption := 'ProfilerSample ' + CovBits(Is64);
  var Exe := CovFixture('ProfilerSample.exe', Is64);
  var OutFile := TPath.Combine(FScratch, 'record_clear_' + CovBits(Is64) + '.txt');
  var Reference := CovReference(Is64, FScratch);
  var Marks := CovMarkLines;
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '-out "' + OutFile + '"', '{"mode":"coverage"}')).Free;
    CovWaitUntilArmed(C);
    var Probes := LifeStatusInt(C, 'probes');
    LifeBreakpointAt(C, COV_SAMPLE_SOURCE, 'PS_LAYER_BEFORE');
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop in the middle');
    Check(LifeStatusInt(C, 'hits') > 20, Caption + ': too few hits before the clear');
    Check(CovRan(LifeMarkerHits(C, COV_SAMPLE_SOURCE, 'PS_MAIN_FIRST')), Caption + ': before the clear the first ' +
      'line of the program is not recorded');

    var Cleared := CovToolJson(C, 'profile_clear', nil);
    try
      Check(Cleared.GetValue<string>('state', '') = 'collecting', Caption + ': profile_clear: ' + Cleared.ToJSON);
      Check((Cleared.GetValue<Integer>('hits', -1) = 0) and (Cleared.GetValue<Integer>('linesCovered', -1) = 0),
        Caption + ': after the clear something is still recorded: ' + Cleared.ToJSON);
      // Every probe that had fired is back in the program.
      Check(Cleared.GetValue<Integer>('armed', -1) = Probes, Format('%s: %d probes, %d armed after the clear',
        [Caption, Probes, Cleared.GetValue<Integer>('armed', -1)]));
    finally
      Cleared.Free;
    end;
    Check(LifeMarkerHits(C, COV_SAMPLE_SOURCE, 'PS_MAIN_FIRST') = '0', Caption + ': after the clear the first ' +
      'line of the program reads "' + LifeMarkerHits(C, COV_SAMPLE_SOURCE, 'PS_MAIN_FIRST') + '"');

    CovTool(C, 'remove_all_breakpoints', nil);
    Assert.AreEqual('exited', LifeContinue(C), Caption + ': the program did not run to its end');
    var Written := CovReadRecord(OutFile);
    Assert.IsTrue(Written.Valid, Caption + ': the program wrote no record');
    Check(Written.Sink = Reference.Sink, Format('%s: the program computed %s, an undisturbed run computes %s: ' +
      'writing the probes back cost it an instruction', [Caption, Written.Sink, Reference.Sink]));
    var Annotated := CovAnnotate(C, COV_SAMPLE_SOURCE);
    try
      Check(CovHits(Annotated, Marks[FIRST_MARK]) = '0', Caption + ': a line that ran before the clear reads "' +
        CovHits(Annotated, Marks[FIRST_MARK]) + '"');
      Check(CovRan(CovHits(Annotated, Marks[LAST_MARK])), Caption + ': a line that ran after the clear reads "' +
        CovHits(Annotated, Marks[LAST_MARK]) + '"');
      // Ran before the clear AND after it: recorded because its probe was written back.
      var Body := CovLineOf(CovTargetDir + COV_SAMPLE_SOURCE, 'GRan[Index] := 1;');
      Check(CovRan(CovHits(Annotated, Body)), Format('%s: line %d, which ran before the clear and again after ' +
        'it, reads "%s"', [Caption, Body, CovHits(Annotated, Body)]));
    finally
      Annotated.Free;
    end;
    Check(CovTool(C, 'profile_report', nil).Contains(' state=ready runs=1'), Caption + ': profile_report after a ' +
      'cleared run');
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Clear_ForgetsWhatRan_AndMeasuresFromThenOn;
begin
  for var Is64 in [True, False] do
    ClearInTheMiddle(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.Clear_InAnAccumulatedSession_KeepsTheEarlierRuns;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), ''), 'the first run');
    // The second program, stopped behind the two routines of the shared unit it calls.
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageAccumB.exe', True), '',
      '{"mode":"coverage","include":' + ACCUM_INCLUDE + ',"appendTo":' + CovQ(SessionId) + '}')).Free;
    CovWaitUntilArmed(C);
    LifeBreakpointAt(C, 'CoverageAccumB.dpr', 'CA_B_AFTER_SLEEP');
    Assert.AreEqual('stopped', LifeContinue(C), 'the second program did not reach its breakpoint');
    Check(CovReadsTwice(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH')), 'before the clear the line both programs ran ' +
      'reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH') + '"');
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B')), 'before the clear the line the second program ' +
      'ran reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B') + '"');

    var Cleared := CovToolJson(C, 'profile_clear', nil);
    try
      // The first run's lines are still covered.
      Check((Cleared.GetValue<Integer>('hits', -1) = 0) and (Cleared.GetValue<Integer>('linesCovered', 0) > 10),
        'profile_clear in a session with an earlier run: ' + Cleared.ToJSON);
    finally
      Cleared.Free;
    end;
    // This run's part went; the first run's stayed.
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH')), 'after the clear the line both programs ran ' +
      'reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH') + '"');
    Check(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B') = '0', 'after the clear the line only this run had run ' +
      'reads "' + LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B') + '"');
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A')), 'after the clear a line of the first run reads "' +
      LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_A') + '"');

    CovTool(C, 'remove_all_breakpoints', nil);
    Assert.AreEqual('exited', LifeContinue(C), 'the second program did not run to its end');
    // What ran after the clear is this run's again.
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_ONLY_B, 'CA_ONLY_B', SessionId)), 'a line that ran after the clear reads "' +
      LifeMarkerHits(C, ACCUM_ONLY_B, 'CA_ONLY_B', SessionId) + '"');
    Check(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_B', SessionId) = '0', 'the cleared line came back');
    Check(CovRanOnce(LifeMarkerHits(C, ACCUM_SHARED, 'CA_SHARED_BOTH', SessionId)), 'the line of the first run changed');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

{ coverage stage 2: counts }

const
  CS_SOURCE  = 'CountingSample.dpr';
  CS_MAX_TICK = 127;

// The line of every `Tick(n);` that stands alone on it, by n (0 = none), and
// the lines marked {COUNT:n}, which run as often as counter n says (one per
// bitness where the source has an {$IFDEF}: CsCodeLine picks the one with code).
procedure CsLines(out TickLines: TArray<Integer>; out CountLines: TArray<TArray<Integer>>);
begin
  SetLength(TickLines, CS_MAX_TICK + 1);
  SetLength(CountLines, CS_MAX_TICK + 1);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(CovTargetDir + CS_SOURCE);
    for var I := 0 to Lines.Count - 1 do begin
      var Text := Lines[I].Trim;
      if Text.StartsWith('Tick(') and Text.EndsWith(');') then begin
        var Index := StrToIntDef(Text.Substring(5, Text.Length - 7), -1);
        if (Index >= 0) and (Index <= CS_MAX_TICK) then
          TickLines[Index] := I + 1;
      end;
      var At := Lines[I].IndexOf('{COUNT:');
      if At < 0 then
        Continue;
      var Index := StrToIntDef(Lines[I].Substring(At + 7, Lines[I].IndexOf('}', At) - At - 7), -1);
      if (Index >= 0) and (Index <= CS_MAX_TICK) then
        CountLines[Index] := CountLines[Index] + [I + 1];
    end;
  finally
    Lines.Free;
  end;
end;

// Of the candidate lines, the one with code in the annotation; 0 for none.
function CsCodeLine(Annotated: TDictionary<Integer, string>; const Candidates: TArray<Integer>): Integer;
begin
  for var Line in Candidates do
    if CovHits(Annotated, Line) <> '' then
      Exit(Line);
  Result := 0;
end;

// The program's own counters, from its `-out` file.
function CsCounters(const Path: string): TArray<Integer>;
begin
  SetLength(Result, CS_MAX_TICK + 1);
  Assert.IsTrue(FileExists(Path), 'CountingSample wrote no results at ' + Path);
  var Lines := TStringList.Create;
  try
    Lines.LoadFromFile(Path);
    for var Line in Lines do begin
      if not Line.StartsWith('tick.') then
        Continue;
      var Split := Line.IndexOf('=');
      var Index := StrToIntDef(Line.Substring(5, Split - 5), -1);
      if (Index >= 0) and (Index <= CS_MAX_TICK) then
        Result[Index] := StrToIntDef(Line.Substring(Split + 1), -1);
    end;
  finally
    Lines.Free;
  end;
end;

// The calls column of the summary row of a routine.
function CsCalls(const Table, Routine: string): string;
begin
  Result := '';
  for var Line in CovLinesOf(Table) do
    if Line.EndsWith('  ' + Routine) then begin
      var Fields := Line.Trim.Split([' '], TStringSplitOptions.ExcludeEmpty);
      if Length(Fields) >= 5 then
        Exit(Fields[3]);
    end;
end;

procedure TMcpCollectionLifecycleTests.CountsInEveryQueryTool(Is64: Boolean);
begin
  var Caption := 'CountingSample ' + CovBits(Is64);
  var Exe := CovFixture('CountingSample.exe', Is64);
  var TickLines: TArray<Integer>;
  var CountLines: TArray<TArray<Integer>>;
  CsLines(TickLines, CountLines);
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    // 1. The default: counting probes, a one-shot where none fits.
    var OutA := TPath.Combine(FScratch, 'counts_a_' + CovBits(Is64) + '.txt');
    var Plain := LifeRunToItsEnd(C, LifeRunArgs(Exe, '-out "' + OutA + '"', '{"include":["file:' + CS_SOURCE + '"]}'),
      Caption + ', default');
    var Counters := CsCounters(OutA);
    var Annotated := CovAnnotate(C, CS_SOURCE, Plain);
    try
      var Compared := 0;
      for var Index := 0 to CS_MAX_TICK do begin
        if (TickLines[Index] = 0) or (Counters[Index] = 0) then
          Continue;
        Inc(Compared);
        var Hits := CovHits(Annotated, TickLines[Index]);
        Check(Hits = IntToStr(Counters[Index]), Format('%s: line %d (Tick(%d)) reads "%s", the program ran it %d ' +
          'time(s)', [Caption, TickLines[Index], Index, Hits, Counters[Index]]));
      end;
      Check(Compared >= 20, Format('%s: only %d Tick lines compared', [Caption, Compared]));
      for var Index := 0 to CS_MAX_TICK do begin
        if Length(CountLines[Index]) = 0 then
          Continue;
        var Line := CsCodeLine(Annotated, CountLines[Index]);
        Check(CovHits(Annotated, Line) = '1+', Format('%s: line %d, which no patch fits, reads "%s" without ' +
          'exactCounts, not "1+"', [Caption, Line, CovHits(Annotated, Line)]));
      end;
    finally
      Annotated.Free;
    end;
    var Summary := CovTool(C, 'coverage_summary', CovJson('{"by":"routine","top":0,"sessionId":' + CovQ(Plain) + '}'));
    Check(Summary.Contains('hits are exact counts, except "N+"'), Caption + ': the summary''s header does not say ' +
      'which hits are exact: ' + Summary);
    Check(CsCalls(Summary, 'CountingSample.Fib') = IntToStr(Counters[14]), Format('%s: coverage_summary says Fib was ' +
      'called %s time(s), the program counted %d', [Caption, CsCalls(Summary, 'CountingSample.Fib'), Counters[14]]));
    var Uncovered := CovTool(C, 'coverage_uncovered', CovJson('{"file":"' + CS_SOURCE + '","top":0,"sessionId":' +
      CovQ(Plain) + '}'));
    var Never := CovLineOf(CovTargetDir + CS_SOURCE, 'Halt(EXIT_WRONG);');
    var Uncov := CovUncoveredLines(Uncovered);
    try
      Check(Uncov.Contains(Never), Format('%s: coverage_uncovered does not list line %d, which never runs: %s',
        [Caption, Never, Uncovered]));
      Check(not Uncov.Contains(TickLines[14]), Format('%s: coverage_uncovered lists line %d, which ran', [Caption,
        TickLines[14]]));
    finally
      Uncov.Free;
    end;

    // 2. exactCounts: the lines no patch fits are entered by $CC and counted.
    var OutB := TPath.Combine(FScratch, 'counts_b_' + CovBits(Is64) + '.txt');
    var Exact := LifeRunToItsEnd(C, LifeRunArgs(Exe, '-out "' + OutB + '"', '{"include":["file:' + CS_SOURCE +
      '"],"exactCounts":true}'), Caption + ', exactCounts');
    var CountersB := CsCounters(OutB);
    Annotated := CovAnnotate(C, CS_SOURCE, Exact);
    try
      for var Index := 0 to CS_MAX_TICK do begin
        if Length(CountLines[Index]) = 0 then
          Continue;
        var Line := CsCodeLine(Annotated, CountLines[Index]);
        Check(CovHits(Annotated, Line) = IntToStr(CountersB[Index]), Format('%s: with exactCounts line %d reads ' +
          '"%s", the program ran it %d time(s)', [Caption, Line, CovHits(Annotated, Line), CountersB[Index]]));
      end;
      // A lower bound only where a counting site stopped counting: the read
      // through nil that a jump displaces faults at its first run, and the site
      // is taken away (the fault sent back to the program's address).
      var Faulting := CovLineOf(CovTargetDir + CS_SOURCE, 'GSink := GSink + P^;');
      for var Pair in Annotated do
        if Pair.Value.EndsWith('+') and (Pair.Key <> Faulting) then
          Check(False, Format('%s: line %d reads "%s" with exactCounts', [Caption, Pair.Key, Pair.Value]));
    finally
      Annotated.Free;
    end;

    // 3. appendTo: a second run of the same program adds its counts.
    var OutC := TPath.Combine(FScratch, 'counts_c_' + CovBits(Is64) + '.txt');
    LifeRunToItsEnd(C, LifeRunArgs(Exe, '-out "' + OutC + '"', '{"include":["file:' + CS_SOURCE +
      '"],"exactCounts":true,"appendTo":' + CovQ(Exact) + '}'), Caption + ', appended');
    var CountersC := CsCounters(OutC);
    Annotated := CovAnnotate(C, CS_SOURCE, Exact);
    try
      for var Index in [2, 14, 70, 71] do begin
        var Line := TickLines[Index];
        if Line = 0 then
          Line := CsCodeLine(Annotated, CountLines[Index]);
        Check(CovHits(Annotated, Line) = IntToStr(CountersB[Index] + CountersC[Index]), Format('%s: after two runs ' +
          'line %d reads "%s", the two runs ran it %d + %d time(s)', [Caption, Line, CovHits(Annotated, Line),
          CountersB[Index], CountersC[Index]]));
      end;
    finally
      Annotated.Free;
    end;
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Counts_AgreeWithTheProgramsOwnCounters_InTheQueryTools_ExactCountsAndAppendTo;
begin
  for var Is64 in [True, False] do
    CountsInEveryQueryTool(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.CountsOverPauseClearSnapshot(Is64: Boolean);
// The `while` loop of Loops runs Tick(2) 17 times; a breakpoint on that line
// stops before each pass. Pass 1 runs paused, passes 2 and 3 are recorded and
// then cleared, the rest is recorded: 14 at the end.
begin
  var Caption := 'CountingSample ' + CovBits(Is64);
  var Exe := CovFixture('CountingSample.exe', Is64);
  var Line := CovLineOf(CovTargetDir + CS_SOURCE, '    Tick(2);');
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(Exe, '', '{"mode":"coverage","include":["file:' + CS_SOURCE +
      '"]}')).Free;
    CovWaitUntilArmed(C);
    var Bp := TJSONObject.Create;
    Bp.AddPair('sourceFile', CS_SOURCE);
    Bp.AddPair('line', TJSONNumber.Create(Line));
    CovTool(C, 'set_breakpoint', Bp);
    var Reads: TFunc<string> :=
      function: string
      begin
        var Annotated := CovAnnotate(C, CS_SOURCE);
        try
          Result := CovHits(Annotated, Line);
        finally
          Annotated.Free;
        end;
      end;
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop before pass 1');
    Check(Reads() = '0', Caption + ': before pass 1 the line reads "' + Reads() + '"');
    CovToolJson(C, 'profile_pause', nil).Free;
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop before pass 2');
    Check(Reads() = '0', Caption + ': pass 1 ran paused, and the line reads "' + Reads() + '"');
    CovToolJson(C, 'profile_resume', nil).Free;
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop before pass 3');
    var Snapshot := CovToolJson(C, 'profile_snapshot', nil);
    try
      Check(Snapshot.GetValue<Integer>('linesCovered', 0) > 5, Caption + ': the snapshot read no line: ' +
        Snapshot.ToJSON);
    finally
      Snapshot.Free;
    end;
    Check(Reads() = '1', Caption + ': after pass 2 the line reads "' + Reads() + '", not 1');
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop before pass 4');
    Check(Reads() = '2', Caption + ': after pass 3 the line reads "' + Reads() + '", not 2');
    CovToolJson(C, 'profile_clear', nil).Free;
    Check(Reads() = '0', Caption + ': after the clear the line reads "' + Reads() + '"');
    Assert.AreEqual('stopped', LifeContinue(C), Caption + ': no stop before pass 5');
    Check(Reads() = '1', Caption + ': pass 4 ran after the clear, and the line reads "' + Reads() + '"');
    CovTool(C, 'remove_all_breakpoints', nil);
    Assert.AreEqual('exited', LifeContinue(C), Caption + ': the program did not run to its end');
    Check(Reads() = '14', Caption + ': at the end the line reads "' + Reads() + '": of 17 passes, 1 ran paused and ' +
      '2 were cleared');
  finally
    C.Free;
  end;
end;

procedure TMcpCollectionLifecycleTests.Counts_OverPauseResumeClearAndSnapshot_AreExactPassByPass;
begin
  for var Is64 in [True, False] do
    CountsOverPauseClearSnapshot(Is64);
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.Snapshot_WritesTheHitsSoFar_ForAnotherProcessToRead;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageAccumA.exe', True), '',
      '{"mode":"coverage","include":' + ACCUM_INCLUDE + '}')).Free;
    CovWaitUntilArmed(C);
    LifeBreakpointAt(C, 'CoverageAccumA.dpr', 'CA_A_AFTER_SLEEP');
    Assert.AreEqual('stopped', LifeContinue(C), 'the program did not reach its breakpoint');

    var SessionId := '';
    var Covered := 0;
    var Snapshot := CovToolJson(C, 'profile_snapshot', nil);
    try
      Check(Snapshot.GetValue<string>('state', '') = 'collecting', 'the snapshot ended the collection: ' +
        Snapshot.ToJSON);
      Covered := Snapshot.GetValue<Integer>('linesCovered', 0);
      Check((Snapshot.GetValue<Integer>('newlyRan', 0) > 5) and (Covered > 5) and
        (Snapshot.GetValue<Integer>('lines', 0) > Covered), 'the first snapshot: ' + Snapshot.ToJSON);
      SessionId := Snapshot.GetValue<string>('sessionId', '');
    finally
      Snapshot.Free;
    end;
    var Again := CovToolJson(C, 'profile_snapshot', nil);
    try
      Check((Again.GetValue<Integer>('newlyRan', -1) = 0) and (Again.GetValue<Integer>('linesCovered', 0) = Covered),
        'a second snapshot with nothing new: ' + Again.ToJSON);
    finally
      Again.Free;
    end;

    // Another server process reads the session while the first still collects.
    var Reader := TMcpTestClient.Start(CovMcpExe);
    try
      Reader.Call('initialize', nil).Free;
      var Lines, ReadCovered: Integer;
      var Summary := LifeTotalRow(Reader, SessionId, Lines, ReadCovered);
      Check(ReadCovered = Covered, Format('another process reads %d covered lines, the snapshot said %d',
        [ReadCovered, Covered]));
      Check(CovLinesOf(Summary)[0].Contains(' state=collecting '), 'another process does not see the session as ' +
        'collecting: ' + CovLinesOf(Summary)[0]);
      Check(LifeMarkerHits(Reader, ACCUM_ONLY_A, 'CA_ONLY_A_LATE', SessionId) = '0', 'another process reads the ' +
        'line behind the stop as run');
    finally
      Reader.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.ControlTools_RefusedRequests_SayWhy;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    for var Tool in ['profile_pause', 'profile_resume', 'profile_clear', 'profile_snapshot'] do
      Check(CovToolError(C, Tool, nil).Contains('No collection is running'), Tool + ' with no collection');
    Check(CovToolError(C, 'profile_archive', nil).Contains('No stored session under'), 'profile_archive with no session');
    Check(CovToolError(C, 'profile_archives', nil).Contains('No stored session under'), 'profile_archives with no session');

    // A collection that has ended is not one to pause, resume, clear or snapshot.
    LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), ''), 'a run');
    for var Tool in ['profile_pause', 'profile_resume', 'profile_clear', 'profile_snapshot'] do
      Check(CovToolError(C, Tool, nil).Contains('No collection is running'), Tool + ' after the collection ended');

    // startPaused through profile_start, on a live session.
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageAccumA.exe', True), '')).Free;
    var Started := CovToolJson(C, 'profile_start', CovJson('{"startPaused":true,"include":' + ACCUM_INCLUDE + '}'));
    try
      Check(Started.GetValue<string>('state', '') = 'paused', 'profile_start with startPaused: ' + Started.ToJSON);
    finally
      Started.Free;
    end;
    Assert.AreEqual('exited', LifeContinue(C), 'the program did not run to its end');
    var Lines, Covered: Integer;
    LifeTotalRow(C, '', Lines, Covered);
    Check((Lines > 10) and (Covered = 0), Format('a collection that was paused from start to end recorded %d of ' +
      '%d lines', [Covered, Lines]));
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.Archive_Rename_Delete_OfStoredSessions;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionId := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), '', '{"name":"first"}'),
      'the run');
    var Summary := CovTool(C, 'coverage_summary', CovSessionArg(SessionId));
    Check(CovTool(C, 'profile_archives', nil) = Format('No archives of session %s. profile_archive keeps a copy ' +
      'of its results under a name.', [SessionId]), 'profile_archives of a session without one');

    // An archive: a copy that reads like a session, through its path.
    var Database := '';
    var Archived := CovToolJson(C, 'profile_archive', CovJson('{"name":"after A"}'));
    try
      Database := Archived.GetValue<string>('database', '');
      Check((Archived.GetValue<string>('sessionId', '') = SessionId) and
        (Archived.GetValue<string>('archive', '') = 'after A') and Database.EndsWith('\archives\after_A.db') and
        FileExists(Database), 'profile_archive: ' + Archived.ToJSON);
    finally
      Archived.Free;
    end;
    Check(CovToolError(C, 'profile_archive', CovJson('{"name":"after A"}')).Contains('already has an archive "after A"'),
      'a second archive of the same name');
    var Listed := CovLinesOf(CovTool(C, 'profile_archives', CovSessionArg(SessionId)));
    Check((Length(Listed) = 4) and (Listed[0] = Format('archives of session %s: 1, newest first (pass a database ' +
      'path as sessionId to read one)', [SessionId])) and
      (Listed[1] = Format('%-24s  %s', ['created (UTC)', 'name, then the database'])) and
      TRegEx.IsMatch(Listed[2], '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z {2}after A$') and
      (Listed[3] = StringOfChar(' ', 26) + Database), 'profile_archives: ' + string.Join(' / ', Listed));
    var FromArchive := CovTool(C, 'coverage_summary', CovSessionArg(Database));
    Check(CovLinesOf(FromArchive)[0] = Format('session=%s@after_A mode=Coverage state=ready runs=1', [SessionId]),
      'the session line of an archive: ' + CovLinesOf(FromArchive)[0]);
    Check(string.Join('|', Copy(CovLinesOf(FromArchive), 1)) = string.Join('|', Copy(CovLinesOf(Summary), 1)),
      'the archive reads another summary than the session it was taken from');
    Check(CovToolError(C, 'profile_archive', CovSessionArg(Database)).Contains('That is an archive already'),
      'an archive of an archive');

    // Rename: the id stays, the name finds it.
    Check(CovToolError(C, 'profile_rename_session', CovJson('{"name":"x"}')).Contains('sessionId is required'),
      'profile_rename_session without a session');
    var Renamed := CovToolJson(C, 'profile_rename_session', CovJson('{"sessionId":"first","name":"renamed one"}'));
    try
      Check(Renamed.ToJSON = '{"sessionId":' + CovQ(SessionId) + ',"name":"renamed one"}', 'profile_rename_session: ' +
        Renamed.ToJSON);
    finally
      Renamed.Free;
    end;
    Check(CovTool(C, 'profile_sessions', nil).Contains(SessionId + '  mode=Coverage package=CoverageAccumA.exe ' +
      'name="renamed one"'), 'profile_sessions does not show the new name');
    Check(CovLinesOf(CovTool(C, 'coverage_summary', CovJson('{"sessionId":"renamed one"}')))[0].Contains(
      'session=' + SessionId + ' '), 'the new name does not find the session');
    Check(CovToolError(C, 'coverage_summary', CovJson('{"sessionId":"first"}')).Contains('No stored session "first"'),
      'the old name still finds the session');

    // Delete: never by default, never the one being collected.
    Check(CovToolError(C, 'profile_delete_session', nil).Contains('sessionId is required'),
      'profile_delete_session without a session');
    Check(CovToolError(C, 'profile_delete_session', CovJson('{"sessionId":"nobody"}')).Contains(
      'No stored session "nobody"'), 'profile_delete_session of an unknown session');
    CovToolJson(C, 'launch_debuggee', CovLaunchArgs(CovFixture('CoverageAccumA.exe', True), '',
      '{"mode":"coverage","name":"live one"}')).Free;
    var Live := LifeStatusText(C, 'sessionId');
    Check(CovToolError(C, 'profile_delete_session', CovSessionArg(Live)).Contains('is being collected by this ' +
      'debug session: profile_stop first'), 'profile_delete_session of the running collection');
    CovTool(C, 'terminate_debuggee', nil);
    var Deleted := CovToolJson(C, 'profile_delete_session', CovSessionArg(SessionId));
    try
      Check(Deleted.ToJSON = '{"deleted":' + CovQ(SessionId) + '}', 'profile_delete_session: ' + Deleted.ToJSON);
    finally
      Deleted.Free;
    end;
    Check(not FileExists(Database) and not TDirectory.Exists(ExtractFileDir(ExtractFileDir(Database))),
      'the deleted session, or its archive, is still on disk');
    Check(CovToolError(C, 'coverage_summary', CovSessionArg(SessionId)).Contains('No stored session'),
      'the deleted session is still found');
    Check(CovLinesOf(CovTool(C, 'profile_sessions', nil))[0].Contains('(1 of 1, newest first)'), 'the other ' +
      'session went with the deleted one');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpCollectionLifecycleTests.CoverageDiff_ListsWhatRanInOneSessionOnly;
var
  C: TMcpTestClient;

  // "14-16, 22" as line numbers.
  procedure AddRanges(Lines: TList<Integer>; const Ranges: string);
  begin
    for var Part in Ranges.Split([',']) do begin
      var Range := Part.Trim.Split(['-']);
      for var L := StrToInt(Range[0]) to StrToInt(Range[High(Range)]) do
        Lines.Add(L);
    end;
  end;

  // The line numbers behind `A: ` (or `B: `) under the row of a file.
  function LinesUnder(const Table, SourceName, Letter: string): TList<Integer>;
  begin
    Result := TList<Integer>.Create;
    var Rows := CovLinesOf(Table);
    for var I := 0 to High(Rows) do begin
      if not Rows[I].Contains('\' + SourceName) then
        Continue;
      for var J := I + 1 to Min(I + 2, High(Rows)) do begin
        var Match := TRegEx.Match(Rows[J], '^ {17}' + Letter + ': ([0-9, \-]+)$');
        if Match.Success then
          AddRanges(Result, Match.Groups[1].Value);
      end;
    end;
  end;

begin
  C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    var SessionA := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumA.exe', True), '', '{"name":"a"}'), 'A');
    var SessionB := LifeRunToItsEnd(C, LifeRunArgs(CovFixture('CoverageAccumB.exe', True), '', '{"name":"b"}'), 'B');
    Check(SessionA <> SessionB, 'two runs without appendTo share a session');

    var Diff := CovTool(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionA) + ',"other":' + CovQ(SessionB) + '}'));
    var Rows := CovLinesOf(Diff);
    Check(TRegEx.IsMatch(Rows[0], '^A session=' + TRegEx.Escape(SessionA) + ' mode=Coverage state=ready runs=1 ' +
      'name="a" lines=\d+ covered=\d+ \(\d+\.\d%\)$'), 'coverage_diff: the first line is "' + Rows[0] + '"');
    Check(TRegEx.IsMatch(Rows[1], '^B session=' + TRegEx.Escape(SessionB) + ' mode=Coverage state=ready runs=1 ' +
      'name="b" lines=\d+ covered=\d+ \(\d+\.\d%\)$'), 'coverage_diff: the second line is "' + Rows[1] + '"');
    Check(Rows[2] = DIFF_LEGEND_LINE, 'coverage_diff: the legend is "' + Rows[2] + '"');
    Check(TRegEx.IsMatch(Rows[3], '^only A: \d+ line\(s\) in 2 file\(s\); only B: \d+ line\(s\) in 2 file\(s\); ' +
      'ran in both: \d+ line\(s\)$'), 'coverage_diff: the count line is "' + Rows[3] + '"');
    Check(Rows[4] = ' only A  only B  file, then the lines  (most differing lines first)', 'coverage_diff: the ' +
      'column header is "' + Rows[4] + '"');
    Check(Diff.Contains('\' + ACCUM_ONLY_A + '  (B does not hold this file)') and
      Diff.Contains('\' + ACCUM_ONLY_B + '  (A does not hold this file)'), 'coverage_diff does not say which ' +
      'session lacks a file: ' + Diff);
    var SharedRow := False;
    for var Row in Rows do
      SharedRow := SharedRow or (Row.EndsWith('\' + ACCUM_SHARED) and TRegEx.IsMatch(Row, '^ +\d+ +\d+ {2}\S'));
    Check(SharedRow, 'coverage_diff has no row for the shared unit: ' + Diff);

    // The shared unit: each session's own routine, and not the line both ran.
    var OnlyA := LinesUnder(Diff, ACCUM_SHARED, 'A');
    var OnlyB := LinesUnder(Diff, ACCUM_SHARED, 'B');
    try
      Check(OnlyA.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_A')) and
        not OnlyA.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_B')), 'the lines only A ran in the shared unit');
      Check(OnlyB.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_B')) and
        not OnlyB.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_A')), 'the lines only B ran in the shared unit');
      Check(not OnlyA.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_BOTH')) and
        not OnlyB.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_BOTH')), 'the line both ran is listed as a difference');
      // A line neither ran is no difference.
      Check(not OnlyA.Contains(CovMarker(ACCUM_SHARED, 'CA_SHARED_A_NEVER')), 'a line that did not run is listed');
    finally
      OnlyB.Free;
      OnlyA.Free;
    end;

    // The other way round, the two columns change places.
    var Reverse := CovLinesOf(CovTool(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionB) + ',"other":' +
      CovQ(SessionA) + '}')));
    var Forward := TRegEx.Match(Rows[3], '^only A: (\d+) .* only B: (\d+) ');
    Check(Forward.Success and Reverse[3].StartsWith(Format('only A: %s line(s) in 2 file(s); only B: %s line(s)',
      [Forward.Groups[2].Value, Forward.Groups[1].Value])), 'the reverse comparison: ' + Reverse[3]);

    // Narrowed.
    var Filtered := CovLinesOf(CovTool(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionA) + ',"other":' +
      CovQ(SessionB) + ',"filter":"OnlyA","top":1}')));
    Check((Filtered[4] = ' only A  only B  file, then the lines  (most differing lines first; filter "OnlyA")') and
      (Length(Filtered) = 7) and Filtered[5].Contains('\' + ACCUM_ONLY_A), 'coverage_diff with a filter: ' +
      string.Join(' / ', Filtered));
    var Cut := CovLinesOf(CovTool(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionA) + ',"other":' +
      CovQ(SessionB) + ',"top":1}')));
    Check(Cut[4].EndsWith('(most differing lines first; 1 of 3 files)'), 'coverage_diff with top 1: ' + Cut[4]);

    // A session against a copy of itself: nothing differs.
    var Archived := CovToolJson(C, 'profile_archive', CovJson('{"sessionId":' + CovQ(SessionA) + ',"name":"copy"}'));
    try
      var Same := CovLinesOf(CovTool(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionA) + ',"other":' +
        CovQ(Archived.GetValue<string>('database', '')) + '}')));
      Check(Same[3].StartsWith('only A: 0 line(s) in 0 file(s); only B: 0 line(s) in 0 file(s); ran in both: ') and
        (Same[4] = '(the same lines ran in both sessions)'), 'a session against its own archive: ' +
        string.Join(' / ', Same));
    finally
      Archived.Free;
    end;

    // What it refuses.
    Check(CovToolError(C, 'coverage_diff', nil).Contains('other is required'), 'coverage_diff without the other session');
    Check(CovToolError(C, 'coverage_diff', CovJson('{"sessionId":' + CovQ(SessionA) + ',"other":"a"}')).Contains(
      'nothing to compare'), 'coverage_diff of a session with itself');
    Check(CovToolError(C, 'coverage_diff', CovJson('{"other":"no such session"}')).Contains('No stored session'),
      'coverage_diff with an unknown session');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

{ TMcpSamplingTests }

// The whitespace-separated fields of the first line of a text table that
// contains Fragment; nil when none does.
function SampTableRow(const Table, Fragment: string): TArray<string>;
begin
  Result := nil;
  for var Line in CovLinesOf(Table) do
    if Line.Contains(Fragment) then
      Exit(Line.Trim.Split([' '], TStringSplitOptions.ExcludeEmpty));
end;

// The index of the first line of a text table that contains Fragment; -1.
function SampRowIndex(const Table, Fragment: string): Integer;
begin
  var Lines := CovLinesOf(Table);
  for var I := 0 to High(Lines) do
    if Lines[I].Contains(Fragment) then
      Exit(I);
  Result := -1;
end;

function SampField(const Row: TArray<string>; Index: Integer): Int64;
begin
  Result := -1;
  if Index < Length(Row) then
    Result := StrToInt64Def(Row[Index], -1);
end;

procedure TMcpSamplingTests.ProfileRun_Sampling_EveryQueryToolAnswersFromTheSession;
const
  THREE = 'SamplingSample.BusyThree';
  ONE   = 'SamplingSample.BusyOne';
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    for var Is64 in [False, True] do begin
      var Caption := 'SamplingSample ' + CovBits(Is64);
      var Args := CovJson('{"mode":"sampling","waitSeconds":60}');
      Args.AddPair('program', CovFixture('SamplingSample.exe', Is64));
      Args.AddPair('sourceRoot', CovTargetDir);
      Args.AddPair('args', '-ratio 1500');
      var Run := CovToolJson(C, 'profile_run', Args);
      var SessionId := '';
      try
        Check(Run.GetValue<string>('run', '') = 'ended', Caption + ': the run did not end: ' + Run.ToJSON);
        Check(Run.GetValue<Integer>('exitCode', -1) = 0, Caption + ': exit code: ' + Run.ToJSON);
        Check(Run.GetValue<Int64>('samples', 0) > 0, Caption + ': the run reports no samples: ' + Run.ToJSON);
        // Field test, Vega (docs/TEST_CATALOG.md, "AY"): the samples of a thread
        // that ran, waits included, are `ranSamples`, not a second "cpu".
        Check((Run.GetValue('ranSamples') <> nil) and (Run.GetValue('cpuSamples') = nil), Caption +
          ': the run does not label its ran samples: ' + Run.ToJSON);
        SessionId := Run.GetValue<string>('sessionId', '');
      finally
        Run.Free;
      end;
      if SessionId = '' then
        Continue;

      // The hotspots: BusyThree above BusyOne, by exclusive cpu samples, 3 to 1
      // within 30 %.
      var Hot := CovTool(C, 'profile_hotspots', CovSessionArg(SessionId));
      Check(Hot.Contains('mode=Sampling') and Hot.Contains('*_cpu'), Caption + ': the hotspots header: ' + Hot);
      // The header's cpu leaves wait frames out; the how: line's count of the
      // samples of a thread that ran keeps them, and is labelled `ran`, not cpu
      // a second time (field test: cpu=1997 above, cpu 3395 below).
      var HeaderCpu := TRegEx.Match(Hot, ' cpu=(\d+) ');
      var HowRan := TRegEx.Match(Hot, '(?m)^how: .*; samples \d+, ran (\d+) \(wait frames included\);');
      Check(HeaderCpu.Success and HowRan.Success and not TRegEx.IsMatch(Hot, '(?m)^how: .*samples \d+, cpu \d+') and
        (StrToInt64(HeaderCpu.Groups[1].Value) <= StrToInt64(HowRan.Groups[1].Value)), Caption +
        ': the header''s cpu and the how: line''s ran samples are not told apart: ' + Hot);
      var ThreeAt := SampRowIndex(Hot, THREE);
      var OneAt := SampRowIndex(Hot, ONE);
      Check((ThreeAt > 0) and (OneAt > ThreeAt), Format('%s: BusyThree at row %d, BusyOne at row %d:%s%s',
        [Caption, ThreeAt, OneAt, sLineBreak, Hot]));
      var ThreeCpu := SampField(SampTableRow(Hot, THREE), 4);
      var OneCpu := SampField(SampTableRow(Hot, ONE), 4);
      Check((OneCpu > 0) and (ThreeCpu >= OneCpu * 21 div 10) and (ThreeCpu <= OneCpu * 39 div 10), Format(
        '%s: excl_cpu BusyThree %d, BusyOne %d: not 3 to 1 within 30 %%', [Caption, ThreeCpu, OneCpu]));

      var Flat := CovTool(C, 'profile_flat', CovSessionArg(SessionId));
      Check(SampRowIndex(Flat, 'SamplingSample.RunRatio') > 0, Caption + ': profile_flat has no RunRatio:' +
        sLineBreak + Flat);

      // The tree: thread roots, and a root that can be expanded.
      var Roots := CovTool(C, 'profile_tree', CovSessionArg(SessionId));
      var RootRow := SampTableRow(Roots, ' +');
      Check((Length(RootRow) > 0) and Roots.Contains(' +'), Caption + ': profile_tree roots:' + sLineBreak + Roots);
      if Length(RootRow) > 0 then begin
        var Expand := CovSessionArg(SessionId);
        Expand.AddPair('nodeId', TJSONNumber.Create(SampField(RootRow, 0)));
        var Children := CovTool(C, 'profile_tree', Expand);
        Check(Children.Contains('children of node'), Caption + ': profile_tree of a root:' + sLineBreak + Children);
      end;

      var Callers := CovJson('{"routine":"BusyThree"}');
      Callers.AddPair('sessionId', SessionId);
      var CallersText := CovTool(C, 'profile_callers', Callers);
      Check(CallersText.Contains('SamplingSample.RunRatio'), Caption + ': callers of BusyThree:' + sLineBreak +
        CallersText);
      var Callees := CovJson('{"routine":"SamplingSample.RunRatio"}');
      Callees.AddPair('sessionId', SessionId);
      var CalleesText := CovTool(C, 'profile_callees', Callees);
      Check(CalleesText.Contains(THREE) and CalleesText.Contains(ONE), Caption + ': callees of RunRatio:' +
        sLineBreak + CalleesText);
      var Unknown := CovJson('{"routine":"NoSuchRoutineAnywhere"}');
      Unknown.AddPair('sessionId', SessionId);
      Check(CovToolError(C, 'profile_callers', Unknown).Contains('No sampled routine'), Caption +
        ': callers of an unknown routine');

      var Threads := CovTool(C, 'profile_threads', CovSessionArg(SessionId));
      Check(Threads.Contains('BusyThree') or Threads.Contains('BusyOne'), Caption + ': profile_threads:' +
        sLineBreak + Threads);

      // The line of BusyThree's body has exclusive samples.
      var Annotate := CovJson('{"sourceFile":"SamplingSample.dpr","routine":"BusyThree","context":0}');
      Annotate.AddPair('sessionId', SessionId);
      var Annotated := CovTool(C, 'profile_annotate_source', Annotate);
      var BodyLine := IntToStr(CovMarker('SamplingSample.dpr', 'SS_BUSY_THREE_BODY'));
      var Body: TArray<string> := nil;
      for var Line in CovLinesOf(Annotated) do
        if Line.Trim.StartsWith(BodyLine + ' ') then
          Body := Line.Trim.Split([' '], TStringSplitOptions.ExcludeEmpty);
      Check(SampField(Body, 2) > 0, Caption + ': the body of BusyThree has no exclusive samples:' + sLineBreak +
        Annotated);

      var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
      Check(Report.Contains('database=') and Report.Contains(THREE) and Report.Contains('threads:'), Caption +
        ': profile_report:' + sLineBreak + Report);

      // A coverage tool on a sampling session, and the other way round.
      Check(CovToolError(C, 'coverage_summary', CovSessionArg(SessionId)).Contains('is a sampling session'), Caption +
        ': coverage_summary on a sampling session');
      var Status := CovToolJson(C, 'profile_status', nil);
      try
        Check((Status.GetValue<string>('mode', '') = 'sampling') and (Status.GetValue<string>('state', '') = 'ready')
          and (Status.GetValue<Int64>('ticks', 0) > 0) and (Status.GetValue<Int64>('captures', 0) > 0), Caption +
          ': profile_status after the run: ' + Status.ToJSON);
      finally
        Status.Free;
      end;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

{ TMcpTimingTests }

procedure TMcpTimingTests.ProfileRun_Timing_TheTimingToolsAnswerFromTheSession;
const
  LEAF_CALLS = 330;
  CATCH_CALLS = 25;
begin
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    for var Is64 in [False, True] do begin
      var Caption := 'TimingSample ' + CovBits(Is64);
      var Args := CovJson('{"mode":"timing","waitSeconds":60}');
      Args.AddPair('program', CovFixture('TimingSample.exe', Is64));
      Args.AddPair('sourceRoot', CovTargetDir);
      Args.AddPair('args', '-calls');
      var Run := CovToolJson(C, 'profile_run', Args);
      var SessionId := '';
      try
        Check(Run.GetValue<string>('run', '') = 'ended', Caption + ': the run did not end: ' + Run.ToJSON);
        Check(Run.GetValue<Integer>('exitCode', -1) = 0, Caption + ': exit code: ' + Run.ToJSON);
        Check(Run.GetValue<Int64>('routinesTimed', 0) > 0, Caption + ': the run reports no timed routine: ' +
          Run.ToJSON);
        SessionId := Run.GetValue<string>('sessionId', '');
      finally
        Run.Free;
      end;
      if SessionId = '' then
        Continue;

      // calls is the second column, exc the eighth.
      var Timings := CovTool(C, 'profile_timings', CovSessionArg(SessionId));
      Check(Timings.Contains('mode=Instrumenting') and Timings.Contains('total_ms') and Timings.Contains('exc'),
        Caption + ': the profile_timings header:' + sLineBreak + Timings);
      Check(SampField(SampTableRow(Timings, 'TimingSample.Leaf'), 1) = LEAF_CALLS, Format('%s: Leaf is not called ' +
        '%d times:%s%s', [Caption, LEAF_CALLS, sLineBreak, Timings]));
      var Raiser := SampTableRow(Timings, 'TimingSample.Raiser');
      Check((SampField(Raiser, 1) = CATCH_CALLS) and (SampField(Raiser, 7) = CATCH_CALLS), Format('%s: Raiser is ' +
        'not called and left by an exception %d times:%s%s', [Caption, CATCH_CALLS, sLineBreak, Timings]));
      var Filtered := CovJson('{"filter":"*Busy*","sort":"self"}');
      Filtered.AddPair('sessionId', SessionId);
      Check(CovTool(C, 'profile_timings', Filtered).Contains('(no routine to show'), Caption +
        ': a filter that matches nothing');
      var BadSort := CovJson('{"sort":"loudest"}');
      BadSort.AddPair('sessionId', SessionId);
      Check(CovToolError(C, 'profile_timings', BadSort).Contains('sort must be'), Caption + ': an unknown sort');

      var Roots := CovTool(C, 'profile_tree', CovSessionArg(SessionId));
      var RootRow := SampTableRow(Roots, ' +');
      Check(Length(RootRow) > 0, Caption + ': profile_tree roots:' + sLineBreak + Roots);
      if Length(RootRow) > 0 then begin
        var Expand := CovSessionArg(SessionId);
        Expand.AddPair('nodeId', TJSONNumber.Create(SampField(RootRow, 0)));
        var Children := CovTool(C, 'profile_tree', Expand);
        Check(Children.Contains('children of node') and Children.Contains('TimingSample.'), Caption +
          ': profile_tree of a root:' + sLineBreak + Children);
      end;

      var Report := CovTool(C, 'profile_report', CovSessionArg(SessionId));
      Check(Report.Contains('database=') and Report.Contains('TimingSample.Leaf') and Report.Contains('threads:'),
        Caption + ': profile_report:' + sLineBreak + Report);

      Check(CovToolError(C, 'coverage_summary', CovSessionArg(SessionId)).Contains('is a timing session'), Caption +
        ': coverage_summary on a timing session');
      var Annotate := CovSessionArg(SessionId);
      Annotate.AddPair('sourceFile', 'TimingSample.dpr');
      Check(CovToolError(C, 'profile_annotate_source', Annotate).Contains('holds time per routine only'), Caption +
        ': profile_annotate_source on a session timed per routine');
      Check(CovToolError(C, 'profile_hotspots', CovSessionArg(SessionId)).Contains('is a timing session'), Caption +
        ': profile_hotspots on a timing session');
      var Status := CovToolJson(C, 'profile_status', nil);
      try
        Check((Status.GetValue<string>('mode', '') = 'timing') and (Status.GetValue<string>('state', '') = 'ready')
          and Status.GetValue<Boolean>('runtimeLoaded', False) and (Status.GetValue<Int64>('enters', 0) > 0),
          Caption + ': profile_status after the run: ' + Status.ToJSON);
      finally
        Status.Free;
      end;
    end;
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpTimingTests.ProfileRun_TimingPerLine_AnnotateShowsHitsSelfAndTotal;
const
  ROUNDS = 30;
  LINE_LOOP = 7;
  BITNESS: array[Boolean] of string = ('win32', 'win64');
begin
  for var Is64 in [False, True] do begin
    var Caption := Format('TimingSample %s -lines, level line', [BITNESS[Is64]]);
    var C := TMcpTestClient.Start(CovMcpExe);
    try
      C.Call('initialize', nil).Free;
      var Args := CovJson('{"mode":"timing","level":"line","exclude":["routine:SpinWork"],"waitSeconds":60}');
      Args.AddPair('program', CovFixture('TimingSample.exe', Is64));
      Args.AddPair('sourceRoot', CovTargetDir);
      Args.AddPair('args', Format('-lines %d', [ROUNDS]));
      var Run := CovToolJson(C, 'profile_run', Args);
      var SessionId := '';
      try
        Check(Run.GetValue<string>('run', '') = 'ended', Caption + ': the run did not end: ' + Run.ToJSON);
        Check(Run.GetValue<Integer>('exitCode', -1) = 0, Caption + ': exit code: ' + Run.ToJSON);
        SessionId := Run.GetValue<string>('sessionId', '');
      finally
        Run.Free;
      end;
      if SessionId = '' then
        Continue;
      var Annotate := CovSessionArg(SessionId);
      Annotate.AddPair('sourceFile', 'TimingSample.dpr');
      Annotate.AddPair('routine', 'LineWork');
      var Text := CovTool(C, 'profile_annotate_source', Annotate);
      Check(Text.Contains('level=line') and Text.Contains('self_ms') and Text.Contains('total_ms'), Caption +
        ': the annotated source''s header:' + sLineBreak + Text);
      // line, hits, self_ms, total_ms, source.
      Check(SampField(SampTableRow(Text, 'LINE:LW_ONE'), 1) = ROUNDS, Format('%s: LW_ONE does not have %d hits:%s%s',
        [Caption, ROUNDS, sLineBreak, Text]));
      Check(SampField(SampTableRow(Text, 'LINE:LW_LOOP_BODY'), 1) = ROUNDS * LINE_LOOP, Format('%s: LW_LOOP_BODY ' +
        'does not have %d hits:%s%s', [Caption, ROUNDS * LINE_LOOP, sLineBreak, Text]));
      var Status := CovToolJson(C, 'profile_status', nil);
      try
        var Lines := Status.GetValue('lines') as TJSONObject;
        Check((Status.GetValue<string>('level', '') = 'line') and (Lines <> nil) and
          (Lines.GetValue<Int64>('withSite', 0) > 0) and (Lines.GetValue<Int64>('passes', 0) > 0),
          Caption + ': profile_status of a run timed per line: ' + Status.ToJSON);
      finally
        Status.Free;
      end;
    finally
      C.Free;
    end;
  end;
  AssertNoProblems;
end;

{ TMcpProjectToolsTests }

function ProjectArgs(const ProjectFile: string; const More: string = ''): TJSONObject;
begin
  // The compiler of this suite is installed; which others are does not matter.
  var Delphi := '';
  for var Installation in InstalledDelphis do
    if Installation.Release.Compiler = Trunc(CompilerVersion) then
      Delphi := Installation.Release.Product;
  Result := CovJson('{"project":' + CovQ(ProjectFile) + ',"delphi":' + CovQ(Delphi) + More + '}');
end;

procedure TMcpProjectToolsTests.FromAProjectAlone_ToAStopWithValues;
const
  BREAK_LINE = 10;  // Inc(Total, I) of the sample
begin
  var Project := WriteSampleProject(TPath.Combine(FScratch, 'A project & m'#$E1's'), '.\$(Platform)\$(Config)', '');
  var C := TMcpTestClient.Start(CovMcpExe, '--ddk-exe "' + TPath.Combine(FScratch, 'absent.exe') + '"');
  try
    C.Call('initialize', nil).Free;

    var Described := CovToolJson(C, 'describe_project', ProjectArgs(Project));
    try
      Check(Described.GetValue<string>('kind', '') = 'program', 'kind: ' + Described.ToJSON);
      Check(not Described.GetValue<Boolean>('output.exists', True), 'the output exists before the build');
      Check(not Described.GetValue<Boolean>('debugOptions.complete', True), 'the sample lacks options');
    finally
      Described.Free;
    end;

    Check(CovToolError(C, 'launch_project', ProjectArgs(Project)).Contains('build_project'),
      'the refusal of an unbuilt project does not name build_project');

    var Preview := CovToolJson(C, 'configure_debug_build', ProjectArgs(Project));
    try
      Check(not Preview.GetValue<Boolean>('applied', True), 'the preview was applied');
      Check((Preview.GetValue('changes') as TJSONArray).Count >= 3, 'preview: ' + Preview.ToJSON);
    finally
      Preview.Free;
    end;
    var Applied := CovToolJson(C, 'configure_debug_build', ProjectArgs(Project, ',"apply":true'));
    try
      Check(Applied.GetValue<Boolean>('applied', False) and (Applied.GetValue('warning') = nil), 'apply: ' +
        Applied.ToJSON);
    finally
      Applied.Free;
    end;

    for var Platform in ['Win64', 'Win32'] do begin
      var OnPlatform := ',"platform":' + CovQ(Platform);
      var Built := CovToolJson(C, 'build_project', ProjectArgs(Project, OnPlatform + ',"rebuild":true,"waitSeconds":60'));
      try
        Check(Built.GetValue<string>('build', '') = 'succeeded', Platform + ' build: ' + Built.ToJSON);
      finally
        Built.Free;
      end;

      var Launched := CovToolJson(C, 'launch_project', ProjectArgs(Project, OnPlatform));
      try
        Check(Launched.GetValue<string>('state', '') = 'stopped', Platform + ' launch: ' + Launched.ToJSON);
        Check(Launched.GetValue<string>('platform', '') = Platform, Platform + ' launch: ' + Launched.ToJSON);
        Check(Launched.GetValue('warnings') = nil, Platform + ' warns: ' + Launched.ToJSON);
        Check(Launched.GetValue('ddkProject') = nil, 'DDK fields without DDK');
      finally
        Launched.Free;
      end;
      CovTool(C, 'set_breakpoint', CovJson(Format('{"sourceFile":"Sample.dpr","line":%d}', [BREAK_LINE])));
      var Stopped := CovToolJson(C, 'continue_and_wait', nil);
      try
        Check(Stopped.GetValue<Integer>('location.line', 0) = BREAK_LINE, Platform + ' stop: ' + Stopped.ToJSON);
      finally
        Stopped.Free;
      end;
      CovTool(C, 'terminate_debuggee', nil);
    end;

    // 1 + 2 + ... + 10 is the sample's exit code.
    var Ran := CovToolJson(C, 'profile_run', ProjectArgs(Project, ',"mode":"coverage","platform":"Win64"'));
    try
      Check(Ran.GetValue<string>('run', '') = 'ended', 'profile_run: ' + Ran.ToJSON);
    finally
      Ran.Free;
    end;
    var Reference := CovTool(C, 'coverage_reference', ProjectArgs(Project, ',"platform":"Win64"'));
    Check(Reference.Contains('Sample'), 'coverage_reference: ' + Reference);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpProjectToolsTests.Build_InTheBackground_WaitAndCancel;
begin
  var Project := WriteSampleProject(FScratch, '.\$(Platform)\$(Config)', '');
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    Check(CovToolError(C, 'build_wait', nil).Contains('build_project'), 'build_wait with no build');

    var Started := CovToolJson(C, 'build_project', ProjectArgs(Project, ',"waitSeconds":0'));
    try
      Check(Started.GetValue<string>('build', '') = 'running', 'waitSeconds 0: ' + Started.ToJSON);
    finally
      Started.Free;
    end;
    Check(CovToolError(C, 'build_project', ProjectArgs(Project)).Contains('build_wait'), 'a second build');
    var Waiting := C.SendTool('build_wait', CovJson('{"waitSeconds":60}'));
    Check(CovState(C) <> '', 'the status is not answered during a build');
    var IsError: Boolean;
    var Ended := C.ReadToolText(Waiting, IsError);
    Check(Ended.Contains('"build":"succeeded"'), 'build_wait: ' + Ended);

    CovTool(C, 'build_project', ProjectArgs(Project, ',"rebuild":true,"waitSeconds":0'));
    var Cancelled := CovTool(C, 'build_wait', CovJson('{"cancel":true}'));
    Check(Cancelled.Contains('"build":"cancelled"'), 'cancel: ' + Cancelled);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpProjectToolsTests.ProjectArgument_Refusals;
begin
  var Project := WriteSampleProject(FScratch, '.\$(Platform)\$(Config)', '');
  var C := TMcpTestClient.Start(CovMcpExe);
  try
    C.Call('initialize', nil).Free;
    Check(CovToolError(C, 'build_project', CovJson('{"project":"SomeName"}')).Contains('.dproj'), 'a name to build');
    Check(CovToolError(C, 'launch_project', CovJson('{"project":"SomeName","platform":"Win32"}')).Contains('.dproj'),
      'platform with a DDK name');
    Check(CovToolError(C, 'launch_project', CovJson('{"project":' + CovQ(Project) + ',"delphi":"5"}'))
      .Contains('is not installed'), 'a Delphi that is not installed');

    // Written by a Delphi nobody knows and never built: with several installed
    // it can be read, not built.
    TFile.WriteAllText(Project, StringReplace(TFile.ReadAllText(Project), '>20.3<', '>99.9<', []), TEncoding.UTF8);
    var Described := CovTool(C, 'describe_project', CovJson('{"project":' + CovQ(Project) + '}'));
    if Length(InstalledDelphis) > 1 then begin
      Check(Described.Contains('"uncertain"'), 'describe: ' + Described);
      Check(CovToolError(C, 'build_project', CovJson('{"project":' + CovQ(Project) + '}'))
        .Contains(SETTINGS_FILE_NAME), 'an uncertain build');
    end;
    TFile.WriteAllText(TPath.Combine(FScratch, SETTINGS_FILE_NAME), Format('{ "delphi": "%s" }',
      [InstalledDelphis[0].Release.Product]));
    Described := CovTool(C, 'describe_project', CovJson('{"project":' + CovQ(Project) + '}'));
    Check(not Described.Contains('"uncertain"'), 'with a settings file: ' + Described);

    var Listed := CovTool(C, 'describe_project', CovJson('{"project":' + CovQ(FScratch) + '}'));
    Check(Listed.Contains('Sample.dproj') and Listed.Contains('"installed"'), 'a directory: ' + Listed);
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

procedure TMcpProjectToolsTests.ProjectPath_WithDdkInstalled_WhoAnswers;

  function StartWith(const DdkScript: string): TMcpTestClient;
  begin
    var Stub := TPath.Combine(FScratch, 'ddk.cmd');
    TFile.WriteAllText(Stub, '@echo off'#13#10 + DdkScript + #13#10);
    Result := TMcpTestClient.Start(CovMcpExe, '--ddk-exe "' + Stub + '"');
    Result.Call('initialize', nil).Free;
  end;

  procedure CheckLaunch(C: TMcpTestClient; const What: string; Args: TJSONObject; const DescribedBy: string);
  begin
    var Launched := CovToolJson(C, 'launch_project', Args);
    try
      Check((Launched.GetValue<string>('state', '') = 'stopped') and
        (Launched.GetValue<string>('describedBy', '') = DescribedBy), What + ': ' + Launched.ToJSON);
    finally
      Launched.Free;
    end;
    CovTool(C, 'terminate_debuggee', nil);
  end;

begin
  var Project := WriteSampleProject(FScratch, '.\$(Platform)\$(Config)', '');
  var Exe := TPath.Combine(FScratch, 'Win64\Debug\Sample.exe');
  var Answer := TPath.Combine(FScratch, 'target.json');
  TFile.WriteAllText(Answer, '{ "project_id": 7, "project": "Sample", "kind": "program", "project_file": ' +
    CovQ(Project) + ', "executable": ' + CovQ(Exe) + ', "host_application": null, "platform": "Win64", ' +
    '"config": "Debug", "bitness": 64, "symbols": { "map": null, "rsm": null }, "source_root": ' + CovQ(FScratch) +
    ', "source_search_paths": [], "modules": [], "args": [], "warnings": [] }');
  // Saved, so that no call below has to force the Delphi version.
  var Forced := ProjectArgs(Project);
  try
    TFile.WriteAllText(TPath.Combine(FScratch, SETTINGS_FILE_NAME), '{ "delphi": ' +
      CovQ(Forced.GetValue<string>('delphi')) + ' }');
  finally
    Forced.Free;
  end;
  var PathAlone := '{"project":' + CovQ(Project) + '}';
  var Bare := TPath.Combine(FScratch, 'Bare.dpr');
  TFile.WriteAllText(Bare, 'program Bare; begin end.');

  var C := StartWith('type "' + Answer + '"');
  try
    CovTool(C, 'configure_debug_build', ProjectArgs(Project, ',"apply":true'));
    var Built := CovToolJson(C, 'build_project', ProjectArgs(Project, ',"platform":"Win64","waitSeconds":60'));
    try
      Check(Built.GetValue<string>('build', '') = 'succeeded', 'build: ' + Built.ToJSON);
    finally
      Built.Free;
    end;
    CheckLaunch(C, 'the path alone', CovJson(PathAlone), 'ddk');
    CheckLaunch(C, 'a platform', CovJson('{"project":' + CovQ(Project) + ',"platform":"Win64"}'), 'dproj');
    CheckLaunch(C, 'a .dpr alone', CovJson('{"project":' + CovQ(Bare) + '}'), 'ddk');
    Check(CovToolError(C, 'launch_project', CovJson('{"project":' + CovQ(Bare) + ',"platform":"Win64"}'))
      .Contains('.dproj'), 'a platform for a .dpr alone');
    Check(CovTool(C, 'describe_project', CovJson(PathAlone)).Contains('"ddk"'), 'describe_project is silent about DDK');
    Check(CovTool(C, 'coverage_reference', CovJson('{"name":"by ddk","project":' + CovQ(Project) + '}'))
      .Contains('"describedBy":"ddk"'), 'the reference');
  finally
    C.Free;
  end;

  C := StartWith('echo error: unrecognized subcommand ''debug-target'' 1>&2'#13#10'exit /b 2');
  try
    CheckLaunch(C, 'an older DDK', CovJson(PathAlone), 'dproj');
    Check(CovTool(C, 'coverage_reference', CovJson('{"name":"by dproj","project":' + CovQ(Project) + '}'))
      .Contains('"describedBy":"dproj"'), 'its reference');
  finally
    C.Free;
  end;

  C := StartWith('echo Error: something DDK says 1>&2'#13#10'exit /b 1');
  try
    Check(CovToolError(C, 'launch_project', CovJson(PathAlone)) = 'Error: something DDK says', 'an error of DDK');
  finally
    C.Free;
  end;
  AssertNoProblems;
end;

initialization
  TDUnitX.RegisterTestFixture(TMcpProjectToolsTests);
  TDUnitX.RegisterTestFixture(TMcpE2ETests);
  TDUnitX.RegisterTestFixture(TMcpExceptionRulesTests);
  TDUnitX.RegisterTestFixture(TMcpCoverageTests);
  TDUnitX.RegisterTestFixture(TMcpAttachTests);
  TDUnitX.RegisterTestFixture(TMcpCollectionLifecycleTests);
  TDUnitX.RegisterTestFixture(TMcpSamplingTests);
  TDUnitX.RegisterTestFixture(TMcpTimingTests);

end.
