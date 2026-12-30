# Traps

Operational rules that prevent wasted work. Each one is here because it already
cost time at least once.

This is a living document, extracted from `TASK_RESUME.md` on 2026-08-08 when that
file was cut back to being a cursor again. `TASK_RESUME.md` carries only the traps
of the task IN FLIGHT; anything that outlives a task belongs here.

Read it before an unfamiliar kind of change; grep it when something behaves
absurdly.

## Running the suite

- **Never edit `DebuggerTests\TestTarget\*.pas` while the suite is running.** The
  runner reads those files at run time to resolve `{BP:...}` markers, so the `.exe`
  compiles from the old source while the marker lookup reads the new one. Fakes a
  ~70-failure regression.
- **Never run the suite twice at once.** Two `build_and_run.bat` invocations
  clobber the same build outputs. This is still true with the parallel runner:
  concurrency inside ONE run is safe because each worker has its own report file
  and the `.idx` sidecars are published atomically, but two runs still rebuild
  the same binaries on top of each other.
- **A healthy full run is ~80 s** (~12 s build + ~68 s at 8 workers), or ~440 s
  with `RUNTESTS_JOBS=1`. It is latency-bound, not CPU-bound — low CPU is not a
  hang signal.
- **More workers is not automatically better.** Throughput keeps rising past 8
  on a 16C/32T machine (10.8x at 20 workers vs 6.4x at 8), but from 12 workers
  up, load-sensitive symbol lookups start missing their deadline and the suite
  goes intermittently red — `Test_RtlStringGetter_VarOutFromPropertyType` failing
  with "TStrings.GetTextStr not found" is the signature. The default cap of 8 is
  set by that, not by the speedup curve. If you raise `RUNTESTS_JOBS` past it and
  see an odd symbol-not-found failure, halve it before investigating the symbol.
- **The runner already re-checks its own failures — read the label before
  investigating.** Any failure in a parallel run is re-run once with a single
  worker. `FAILED in parallel AND again on the sequential re-check` is a real
  failure. `LOAD-SENSITIVE` means it passed alone: the machine could not sustain
  the worker count, the run stays green, and there is nothing to debug in the
  code under test. Do not start bisecting a `LOAD-SENSITIVE` line.
- **`load-sensitive="N"` with N > 0 in `TestResults.xml` is a signal about the
  MACHINE, not the code** — lower `RUNTESTS_JOBS`. It is also the recurrence of
  the open symbol-index question in `KNOWN_UNKNOWNS.md`; the evidence is in
  `Win64\Debug\RunTests_recheck.log`.
- **When a failure smells like interference, re-run with `RUNTESTS_JOBS=1`
  first.** Sequential is a fully supported mode and gives identical counts; a
  failure that survives it is a real failure. (`RUNTESTS_JOBS=1` also skips the
  re-check — there is nothing to compare against.)
- **A test that needs to be the only session on the machine must go in
  `NOT_PARALLEL_SAFE` in `RunTests.dpr`**, which holds it back for the serial
  tail. Two are there already: one attaches to a process found by NAME, the other
  asserts it can open `TestTarget.exe` EXCLUSIVELY. Both were silently correct
  only because nothing else used to run at the same time.
- **A PowerShell pipeline whose sink fails leaves the runner running.**
  `cmd /c run_tests.bat 2>&1 | Out-File <folder that does not exist>` failed at
  `Out-File` and returned, while `RunTests.exe` went on without anybody reading
  it; the next run died with "Cannot create file ... TestResults.xml ... used
  by another process". Redirect with `> file 2>&1` into a folder that exists,
  and after an aborted run look for a `RunTests.exe` (and its fixture) first.
- **Capture the WHOLE log.** The habitual `Select-Object -Last 40` truncates the
  pass/fail counts off the top when the failure list is long. That once looked
  exactly like a regression.
- **The worker logs of a run are overwritten by the next one, and the summary
  does not carry the message of a LOAD-SENSITIVE test.** `RunTests_shard*.log`
  and `RunTests_recheck.log` in `DebuggerTests\Win64\Debug\` are per RUN, not
  per filter: after a second filtered run the text of what failed in parallel
  in the first is gone, and the only way back is to run it again until it
  fails again. Copy those logs away before the next run whenever a summary
  says `Load-sensitive: N`.
- **A block of `DAP request failed: unknown error` across `Test_Types_*` has been
  seen once as a dirty run** that did not reproduce on identical code. Re-run
  before investigating.
- **Green on mono is not committable.** Every change must be green on BOTH
  fixtures — mono `TestTarget` and BPL `TestSubject`.
- **Validate any symbol-loading or concurrency change under the FULL suite with
  the BPL fixture.** The failed background loader passed in isolation and produced
  23-26 "Timeout waiting for response" hangs under full-suite load, all in
  `TDebuggerTestsBpl`.
- **A test green alone but flaky inside the suite points at a COLD symbol index**:
  the interactive wait is bounded, and the locals path has no warm-up/retry (the
  watch path does).
- **A test that passes suspiciously fast may be exercising nothing.** The x64
  attach test passed in 0.1 s WITHOUT attaching, gated on a privilege only needed
  for another user's process.
- `RUNTESTS_ONLY` (substring filter in `RunTests.dpr`, inert when unset) gives a
  ~2 s rebuild plus a filtered run instead of the full doubled suite.
- **`RunTests` uses EXPLICIT fixture registration, not auto-scan.**
  `TDebuggerTestsBpl` runs only because of `TDUnitX.RegisterTestFixture` in
  `DebuggerTests.pas` initialization; an unregistered fixture silently never runs.
- **`SkipIfNoRsm(reason)` skips ONLY the mono scenario** when `NO_RSM=1`; BPL and
  RSM-on mono still execute. A green `NO_RSM` run does not prove those
  capabilities work without RSM.
- **A line a test writes to the console does not start at column 0.** The
  DUnitX console logger leaves its own progress on the line, so `Writeln` from
  a test (the `[SampleWalk] ...` totals) lands behind it in
  `Win64\Debug\RunTests_shard*.log`. Search for the tag, not for `^tag`: the
  anchored search silently found two thirds of the lines.
- **Kill blocking processes yourself.** A live adapter session holds
  `VisualStudioCodeDelphiDebugger.exe` and fails the build with F2039, so only the
  runner rebuilds and the adapter under test is stale. Idle
  `DelphiDebuggerMcp.exe` children of `claude.exe` do the same. Expect them in any
  editor session with the MCP server registered.

## Building

- **A Make does not recompile a unit because an option or a define changed.**
  Measured with Delphi 12: a unit compiled without debug information, then a Make
  with it on: the `.map` and the `.rsm` appear and that unit has no line in them.
  A define given to one build is ignored by a later Make, and stays compiled in
  after a Build that had it. So debug options are written into the project
  (`configure_debug_build`), one full Build follows, and `build_project` has no
  argument for defines (owner decision, 2026-12-30).
- **`.rsm` files are on by default for Win64 and off for Win32**: Delphi's
  targets set `DCC_RemoteDebug` by themselves on every platform but Win32. A
  look at the Win64 properties of a project says nothing about Win32.
- **MSBuild outside the IDE does not know the IDE's environment variables**; a
  `$(NAME)` of theirs silently becomes nothing. They are in the registry
  (`DAP_DEBUGGER_ARCHITECTURE.md`, "Delphi projects without the IDE").
- **`WriteLinesToFile` of the MSBuild that Delphi uses (.NET Framework 4.0) has
  no `Encoding`** parameter (`MSB4064`); it writes UTF-8.
- **`build_runner.bat` does NOT rebuild the adapter, nor the DevTools probes**, and
  `RunTests.exe` links `DebuggerCore` statically. Rebuild EVERY consumer before
  trusting any measurement — stale binaries have produced at least four wrong
  conclusions in this project.
- **A DEBUGGEE rebuilt behind a live session is read with the symbols of the
  image that is gone.** Breakpoints bind to shifted lines and locals read
  constant garbage, and it presents as a debugger defect rather than as a stale
  build. First check: compare the source's mtime against the `.exe` / `.map` /
  `.rsm`. This is why the readers keep the binary MAPPED for the reader's
  lifetime and the file therefore stays locked — the refused write is the
  diagnostic, and dropping the lock was declined for that reason
  (`FORUM_FEEDBACK_PLAN.md` #6). A rebuild that fails with F2039 while a session
  is open is the mechanism working; kill the session, do not work around it.
- **The adapter, the MCP server and the test runner all build `-$R+ -$Q+`
  (their `.cfg`); the DevTools do not.** They did not until 0.9.4: only the
  adapter checked, so a sum that wraps passed the suite (which runs the engine
  inside `RunTests.exe`) and raised `EIntOverflow` in a user's session.
  Measured cost, three times: `RvaToVA` (`FImageBase + Rva`) for every address
  of a module mapped under the executable; `SegOffsetToRva` of the TD32 reader
  for every line of every external `.tds` -- the adapter logged "TDS load
  failed: Integer overflow" and went on with the MAP alone while
  `Tds_ResolvesFunctionAndLine` was green; and `SegmentRvaFromToken` of the MAP
  reader for the one public every MAP has at a negative offset
  (`SysInit.__ImageBase`) in a module mapped under the executable -- on the
  index thread, so the thread ended without a word and the MAP never had a
  public.
  `RunnerAdapterAndMcpServer_AreBuiltWithRangeAndOverflowChecking` holds the
  three `.cfg` together. A DevTools probe still compiles the engine unchecked:
  a wrap it does not report is not evidence that the adapter does not raise.
- **A check exception has no address; ask the runner for it.**
  `RUNTESTS_TRACE_CHECKS=1` makes `RunTests.exe` note every `EIntOverflow` /
  `ERangeError` raised in its process -- the ones a `try..except` of the engine
  swallows too, which fail no test and still change the answer -- and write
  the distinct sites with their call stacks, as source lines, to
  `DebuggerTests\Win64\Debug\CheckExceptions_<pid>.txt`
  (`CheckExceptionTrace.pas`; the lines come from `RunTests.map`). It sees the
  runner only: the adapter and the MCP server a test starts are other
  processes.
- **What the checks do and do not catch (compiled and run, dcc64 36.0).** An
  explicit cast never raises (`Cardinal(AUInt64)`, `Integer(ACardinal)`,
  `Int64(AUInt64)`). Unsigned `+` `-` `*`, `Inc` and `Dec` that carry or
  borrow raise `EIntOverflow`, and so does `UInt64 + negative Int64` (the
  compiler treats the mix as unsigned). An out-of-range value ASSIGNED without
  a cast raises `ERangeError`, as does an index past a declared `[0..0]`
  bound (the Win32 variable-length arrays). `shl` never raises.
- **An exit code is a DWORD, and a crash's is above MaxInt.** `$C0000005`
  passed where an `Integer` is expected raised `ERangeError` in
  `HandleExitProcess` of the range-checked runner, so the exit of every
  program that died of an exception was never reported (found by a negative
  control of increment 10; fixed with an explicit cast). Any NTSTATUS-sized
  value handed to an `Integer` needs the cast.
- **Change a checking switch with the save-and-restore pair, never with
  `{$Q-}` ... `{$Q+}` (the same for `$R`).** The bare pair switches checking ON
  for the rest of the unit in a build that compiles with it off, so the unit
  below the first pair is not the unit the build asked for. The two forms, with
  a name of the unit's own:
  `{$IFOPT Q+}{$DEFINE XXX_RESTORE_Q}{$Q-}{$ENDIF}` ...
  `{$IFDEF XXX_RESTORE_Q}{$Q+}{$UNDEF XXX_RESTORE_Q}{$ENDIF}`.
  Never one pair inside another of the same name: the inner restore finds the
  outer name defined and switches checking on in the middle of the outer
  region. A unit may still state the mode it is written for ABOVE its
  `interface` line (`SampleWalk.pas` is unchecked throughout, the profiler
  units pin both checks on); below it only the pair is accepted.
  `EngineAndFrontEnds_RestoreOverflowAndRangeCheckingToWhatTheyWere` reads
  every source of `DebuggerCore\`, `MCPDebugger\` and
  `VisualStudioCodeDelphiDebugger\` for it.
- **A source file created by an editing tool can arrive with LF line ends.**
  Every Delphi source here is CRLF, and `.gitattributes` only fixes that at a
  checkout. Check a new file with `file <path>` and convert it
  (`perl -pi -e 's/\r?\n/\r\n/'`) before the first build. **Run that from
  Bash, never from PowerShell**: PowerShell hands the argument to Git's perl
  without its backslashes, the expression becomes `s/r?n/rn/`, and the first
  `n` of every line turns into `rn` (`urnit McpProfilerToolSchemas;`,
  `implemerntation`). The file had to be written again.
- **Rewriting a source with .NET drops its BOM unless told otherwise.**
  `[IO.File]::ReadAllText` strips the BOM and `WriteAllText` with
  `UTF8Encoding($false)` writes none: `LineProbes.pas`, `SampleWalk.pas` and
  `LineProbeCost.dpr` lost theirs that way in one session, silently (they are
  ASCII today, so nothing failed). Check `git show HEAD:<file> | head -c 3`
  before a scripted rewrite and keep what was there; the Edit tool keeps it.
- **...and adds one to a file that had none when told to.** A scripted
  replace that wrote `McpE2ETests.pas` back with `UTF8Encoding($true)` gave a
  BOM to a file that never had one (the diff showed one changed first line).
  Read the first three bytes and write back what was there.
- **A PowerShell double-quoted string eats the backtick of Delphi comment text.**
  A comment written through `"..."` that quotes `` `rep` `` turned `` `r `` into a
  carriage return: the line read "(a ^Mep string ...)" and dcc64 stopped with a
  cascade of "Undeclared identifier" errors 300 lines further on. Write source
  text with the Edit tool or perl, and find a stray `\r` with
  `perl -ne 'print "$.: $_" if /\r(?!\n)/'`.
- **`[Array]::IndexOf` over a unit's lines finds the INTERFACE declaration
  first.** A scripted cut "from the line of `function Foo(...)`" cut the unit at
  its interface section and the rest was lost (restored from git). Anchor on
  `TClass.Foo` or on the implementation's text, and check the index.
- **A perl one-liner typed in PowerShell loses its backslashes when the
  expression has no space.** PowerShell passes such an argument unquoted, and
  Git's msys `perl.exe` treats an unquoted backslash as an escape:
  `perl -i -pe 's/(?<!\r)\n/\r\n/' file` reached perl as `s/(?<!r)n/rn/` and
  turned every `n` of a 7 600-line document into `rn` (restored from git). The
  same one-liner with a space in it arrives intact, which is why it fails only
  sometimes. Check with `perl -e 'print join("|", @ARGV)' '<expr>'`, or put the
  edit in a script file.
- **In a CRLF file `.` matches the `\r` of a blank line.** Re-indenting a range
  with `perl -pi -e 's/^(?=.)/  / if $. >= A && $. <= B'` indented the blank
  lines too (two spaces before the `\r`). Match `(?=[^\r\n])`, or strip
  `^[ \t]+(\r?\n)$` afterwards.
- **After any unit move, re-verify all four builds**: DAP (`.cfg` + `.dpr`
  in-clauses + `.dproj`), `scripts/build_mcp.bat`, `RunTests`/`build_runner`, and DevTools
  `build_all.bat` flags.
- **`build_and_run.bat` must call `build_runner.bat`**, never keep its own copy of
  the compile line — it silently went stale when search paths moved.
- **After touching ANY test-target source, rebuild with `build_and_run.bat`, not
  `build_target.bat` + `run_tests_parallel.bat`.** `build_target.bat` does not
  build the package/host fixtures, and a stale one fails as *"Timeout waiting for
  stopped event"* across a whole test class — which reads exactly like a
  regression in the code under test, and sends the next hour in the wrong
  direction. Editing even a COMMENT counts as touching it: it shifts the
  `{BP:MARKER}` lines away from the compiled binary's line table.
  Two artefacts in particular are missed, and they fail differently:
  `TestHost\...\TestSubject.bpl` (`build_host.bat`) recompiles the SAME
  `TestTarget\*.pas` units, so every `TDebuggerTestsBpl` case times out or
  reports `<local: not found>`; and `TestTarget.jdbg` (`build_jdbg.bat`) is a
  sidecar of the exe, so `JclDebugReaderTests` fails as a line-number/function
  DISAGREEMENT between JCL and TD32 rather than as a timeout — which looks like a
  reader bug and is not one. Re-verified the hard way in 2026-08; the sequential
  re-check does not rescue you, because a stale fixture is not load-sensitive.
  **When `build_and_run.bat` itself cannot run** — typically `F2039` on
  `DelphiDebuggerMcp.exe` because MCP servers from live editor sessions hold it
  open — do NOT fall back to `build_target.bat` alone. Either kill those servers,
  or run the same chain by hand, in this order and in full:
  `build_package.bat`, `build_host.bat`, `build_target.bat`, `build_jdbg.bat`,
  `build_runner.bat`. Skipping any one of them costs a full suite run to find
  out which: that is two runs of ~90 s plus the time spent reading the failure
  as a code defect, twice, in 2026-08.
- **Killing a suite mid-run leaves the adapter and `TestHost` alive**, holding the
  adapter exe open; the next build fails with `F2039 Could not create output
  file`. Kill them and move on — there is nothing to investigate.
- **`DevTools\build_all.bat` discovers `*.dpr`; keep the `%~xF` extension guard**,
  or cmd's wildcard also matches `*.dproj` through 8.3 short names.
- **Batch quoting**: `-E"%~dp0"` breaks (the trailing backslash escapes the quote).
  Use `cd /d %~dp0` inside the `.bat`, then `-E.`. `dcc64` will not create a
  missing `-NU` output directory — `mkdir` it first.
- **JCL is not optional** (`DebuggerCore\JclDebugReader.pas` needs it).
  `JCL_ROOT` / `DUNITX_ROOT` come from `scripts/setpaths.bat`; never hardcode them back
  into `.cfg` files (`dcc64` reads `.cfg` unconditionally, with no conditional
  syntax).
- **Do NOT fork the `.cfg` files for 32-bit builds**: `-E` / `-NU` are overridable
  from the `dcc32` command line, last wins.
- Build 32-bit DevTools probes with `DevTools\build_one32.bat`.
- **Do not compile `DebuggerCore` with `-$O+`**: measured ~5 % (636 -> 601 ms), and
  it costs a debuggable adapter build. The scans are memory-bound.
- `settings.local.json` is machine-specific — never touched by reorganisations.
- `.claude/worktrees/` is git-ignored (agent worktrees are full checkouts).
- **`ZydisApi.ZydisTryLoad` is a ONE-SHOT, process-wide latch** (`ZydisApi.pas`):
  the FIRST call in a process decides Available/StatusText for that process's
  whole lifetime; later calls are no-ops that return the cached outcome. A test
  that deliberately points it at a missing/bad DLL to prove the "unavailable"
  path therefore poisons every OTHER test in the SAME process that wanted a
  real decode. `ZydisApi.ZydisResetForTests` (test-only, added increment 3)
  clears the latch, so `DisassemblerTests.pas` now calls it as the FIRST
  statement of every Zydis-touching test — negative-DLL and positive-decode
  tests share `RunTests.exe` safely, in any order, as long as each test
  resets before it cares about the outcome. Production code must never call
  `ZydisResetForTests`.

- **`Int64Var := Cardinal(IntegerVar)` keeps the sign on dcc64.** Compiled and run
  (36.0): with -1 it gives -1, not 4294967295. `IntegerVar and $FFFFFFFF`, on an
  Int64, is right. It made every `Cardinal` one byte wide, from a range `0..-1`.
- **A change to what the `.rsm` parser finds needs a new sidecar magic**
  (`RsmFileReader.pas`, `'RSIx'`). The `.rsm.idx` beside a program is otherwise read as
  it was: a corrected parser gives the old answer on every program that has been
  opened before, and the right one on a fresh build, which looks like a defect of
  the program.

## Proving a fix

- **Run negative controls, do not assume them.** Revert the fix and confirm the new
  test fails with its intended message, in BOTH the mono and the BPL fixture,
  before believing it covers the bug.
- **Disabling one of several call sites that all post the same repost/rebind
  command is not automatically a valid negative control.** Address-breakpoint
  rebind-on-reload has TWO repost call sites (module load, module unload);
  disabling only the load-side one did not break
  `AddrBp_Bpl_UnloadReload_Rebinds`, because the unload-side call's queued
  command gets drained by the very next load event anyway. Disable every
  call site that could plausibly contribute before trusting a "still green"
  result as proof the mechanism is unnecessary.
- **Run the program of the report again before calling a defect fixed.** The form
  whose `FTag` hides `TComponent`'s still read the ancestor's after the fix passed
  on a class of the fixture: a form has published fields, the fixture's class had
  none, and the RTTI reader misread exactly those tables. Then give the fixture
  what it lacked.
- **Check every defect on BOTH bitnesses.** That is what separates "Win32
  regression" from "always been wrong".
- **A test that a computed range is EXACT must not ask the code under test
  whether the address is in range.** The relocator's check first refused any
  address outside `TRelocation.Range`; "a copy forced one step outside the
  range must fail the check" then passed for every copy without decoding one,
  and would have kept passing with a range far too narrow. The forced copies go
  through `TRelocationChecker.CheckWithoutRange`, which judges only by what
  the decoder says the copy does at that address (and by the reach of the patch
  site, computed again from the run).
- **On WOW64 a breakpoint trap the debugger hands back as "not handled" can
  leave a 32-bit fixture running correctly.** With the late-trap recognition of
  the line probes switched off, dozens of `int 3` events at bytes that had
  already been restored went to the program as `DBG_EXCEPTION_NOT_HANDLED`: the
  x64 fixture died with `$C0000005`, the x86 one ended with code 0 and the right
  checksum. A negative control for anything that hands a stale breakpoint trap
  to the program therefore fails on x64 only; on x86 it needs a counter (the
  map's `LateTraps`) to fail at all. An unrestored `$CC` in a process nobody
  debugs any more is different: that crashed both bitnesses. The same again for
  a thread resumed one byte into the first instruction of `LongRun`: x64 died,
  x86 ran on with the right sum.
- **A test that attaches to `ProfilerSample -wait-debugger` and pumps for a
  fixed few hundred milliseconds tests nothing:** the fixture sleeps a second
  after it sees the debugger, so its threads had not started when the test
  paused or detached, and the negative control passed. Make the test prove the
  program reached the state it needs (a logpoint's lines, a recorded hit) before
  acting on it.
- **Two threads released together onto one breakpoint line almost never queue
  a second trap behind the first stop:** the kernel suspends the process when
  the first thread's event is sent. 0 in 16 attempts. Several threads through
  many FRESH probes meet often (that is what `SeveralThreads...` relies on);
  one line rarely. To get a trap queued behind a stop deterministically, hold
  the thread with `SuspendThread` across the continue and let it go once the
  test has stopped pumping (`ParkedOnAProbe...` in `CodePatchTests.pas`).
- **Do not assume a DLL comes back at the address it was unloaded from.** Where
  an image is mapped depends on what else on the machine has the same image
  mapped: `TestPackage.bpl` reloaded at the same address in every isolated run
  and at another under the parallel suite (once even its first mapping took
  the address `rtl290.bpl` usually gets). A test that only passes when the
  address repeats is LOAD-SENSITIVE for a reason that is the test's, and it
  hides a defect for exactly the case it does not cover. Take the address
  first (`VirtualAlloc(..., MEM_RESERVE)`, `ProfilerSample -pkgmove`) to test
  the other case on purpose.
- **A breakpoint set before the launch is posted again at every module load
  before the startup break.** The session's `HandleDllLoaded` reposts the specs
  whenever a module "owns" a pending breakpoint, and that test is conservative
  enough to say yes for the system DLLs; by then the process has its image. So
  a test of the before-launch path cannot fail on what the ENGINE does with a
  breakpoint registered before the image exists: with
  `RebindSourceBreakpointsOfTheStartup` switched off,
  `Breakpoint_SetBeforeTheLaunch_...` still passed. That rebind is guarded,
  not proven.
- **A source breakpoint reads the code before it is planted.** The session
  judges every source breakpoint through the routine analysis, which reads the
  routine's bytes through the overlay -- so anything the overlay corrects (a
  stale probe) is corrected before `PlantInt3` runs, and a negative control of
  `PlantInt3` alone passes. An ADDRESS breakpoint is planted without that read.
- **A test that collects its problems must not call an asserting helper once the
  process may be gone.** A byte reader with `Assert.IsTrue` inside, reached after
  a negative control had killed the fixture, raised "the byte could not be
  read" and threw away every problem collected before it -- after 120 s of
  stop timeouts, with a message that said nothing about the defect. Readers
  used inside such a test return a sentinel (`RawByte`, `CodeByte` in
  `CodePatchTests.pas`: -1) and let the checks report.
- **On x86 the engine's stop-time walk is not an oracle for the sampling
  walker: since 0.9.4 it IS that walker.** (Before, it followed the saved-EBP
  links and lost the caller of every routine without a frame -- dcc32 leaves
  every routine without locals frameless, optimization off included -- so 194
  of 250 walks of `SampleWalkSample` "differed" and none was a defect of the
  new walk.) Two walks built on one mechanism agree whether or not the
  mechanism is right: identical frames prove only that the engine adds and
  loses nothing around the walker. Get the truth from the source's call chain
  and from the x64 build of the same fixture, which dbghelp does check, and
  take the saved-EBP links alone (a table without `swrCodePath`,
  `TWin32Debugger.StopWalkRules`, `X86_CODE_WALK=0`) as the control that must
  differ (`SampleWalkTests.pas`, `X86CallStackTests.pas`).
- **A control that needs a random sample to land in one routine is a coin toss
  on a loaded machine.** `RandomSuspensions...` counted, as its control, the
  samples whose fixture chain is lost without the code path; in mode `syscall`
  that takes a sample inside `SpinLeaf`, and with another suite running beside
  it 1 468 of 1 500 samples were in the system and none in the leaf: "negative
  control: every sample still shows the chain", twice in six runs, classified
  LOAD-SENSITIVE. Count what the rule changes wherever the thread is (the walk
  comes out different), and report the narrower count beside it.
- **Step through what a stop-time routine is used for before calling a change
  to it local.** `CallerReturnAddress` on x86 read `[EBP+4]`, which is right
  only inside a routine that has set a frame up. Fixing it for step-out also
  changed a step INTO a line that calls the system (the import thunk has no
  source, so the step runs to "the return address"): until then that step
  stopped in the caller of the routine, lines later, and from a routine
  without a frame it never stopped at all. Nobody had reported it and no test
  had it; it was found by writing a test for the consumer rather than for the
  symptom.
- **Time a microsecond-scale operation in rounds and report the median round.**
  One mean over a loop, on a machine that is also building, made a 61-frame
  walk slower than a 126-frame one. `SampleWalkCost -frames` does seven rounds.
- **A test that a routine takes a lock must not reach the lock another way.**
  `Overlay_TakesTheTablesLock` first overlaid a buffer of `$E9` bytes: the site
  looked overwritten, the overlay marked it lost through `MarkLost`, which
  locks, and the control without the lock in `Overlay` still waited. The reader
  now overlays the bytes the target holds.
- **A breakpoint planted on the address the stopped thread was reported at
  does not stop that thread's next pass -- even after the test moved the
  thread.** The engine arms a re-arm for it ("a breakpoint on the line a
  thread stands on does not stop that pass"), so a thread put somewhere else
  (into a payload, to provoke a fault that is sent back to that address) is
  rewound and stepped there, and the stop the test reads is the NEXT pass,
  with the next pass's registers: the payload-flags test passed with the fix
  reverted. Start such a thread from another stop (the entry stop) and end
  the program after reading it.
- **A marker in both branches of an `{$IFDEF}` belongs to one bitness.**
  `ThroughARegister` has its `{COUNT:71}` line in the x64 and in the x86 asm;
  a helper that kept the last line of a marker read the x86 line on x64 (no
  code: `""`). Keep every line of a marker and take the one with code.
- **State which half is proven and which is only guarded.** Some fixes cannot be
  reproduced in the fixtures; say so rather than letting a green suite imply
  coverage.
- **A comparison is only as sharp as what the fixtures make it depend on.**
  `PartOfTheMap_AnswersWhatTheWholeMapAnswers_ForEveryRecordOfTheFixtures`
  compares two ways of judging some 25 000 addresses. With the part built
  WITHOUT the module's named routines (the routines that never return, the
  x86 exception stubs) it still passed: no verdict of a fixture record depends
  on them. A control that removes an input must be followed by one that
  shows the comparison can fail at all (the part without its first line
  record: 11 differences) -- and what the fixtures cannot show goes to a
  large image (`BreakpointPlanProbe -compare`).
- **A script that drives the DAP adapter launches with `stopAtEntry: true`.** The
  adapter does not hold the program until `configurationDone`: a small fixture is
  over before its breakpoints arrive, and the session waits for its timeout.
- **When asserting a recovered stack frame, assert the LINE as well as the routine
  name.** An earlier unsound attempt produced the right routine at the `finally`
  line (81) instead of the call line (79).
- **Bitness-parameterised tests must COLLECT failures, not assert per case.** Both
  executables are named `TestTarget.exe`, so a message built from the file name
  cannot identify the bitness, and a first-failure abort hides the x86 case.
- **After ANY sidecar or RSM-parser change, verify byte-identity**:
  `DevTools\Win64\Debug\PrebuildIdx.exe <dir> -verify` (SHA-256 against existing
  sidecars). `-r` / `-j N` / `-force` for offline warm-up.
- **To prove a MAP/TD32 reader change, rebuild DevTools against the changed reader
  and re-run `CompareMapTD32.exe <exe> <map>` on a 32-bit target AND a 64-bit
  control.** Expected residual after the segment-column fix: Win32 1568 entries ->
  9 forward / 10 reverse divergences; Win64 control 1487 -> 6 / 9. Those leftovers
  are MAP-vs-TD32 granularity (one source line owning many RVAs in instantiated
  generics), not a bitness defect. Without these baselines the tool is unreadable.
- **`DAP_LOG=1` is set at USER env level on this machine**, so adapter logging
  (synchronous `WriteFile` per line) is always on. `setx DAP_LOG 0` before
  measuring latency; re-enable only while diagnosing.
- **One adapter log is worthless while several adapters are running.** A parallel
  suite run keeps up to eight alive and they all append to
  `%TEMP%\dap_adapter.log`, interleaved and rotating each other out. Set
  `DAP_LOG_PATH` per process -- the test client does it automatically when the
  runner has `DAP_LOG=1`, and names the file in its timeout messages.
- **A test about a module the prefetcher is still reading must not have a source
  breakpoint set while the module loads.** `TDebugSession` alone, and the MCP
  server, take any module with a `.map`, `.rsm` or `.dcp` for the possible owner
  of any breakpoint (`TModuleSymbols.ContainsSourceFile`) and read it in-line in
  its load event, so the worker never sees it and the hold in the test does
  nothing. The adapter knows the sources (`TDllModule`). In-process, give the
  loader a `ModuleClass` that answers exactly (`PendingStepTests.pas`); through
  MCP, remove the breakpoints and step over the load.
- **When symbol behaviour looks timing-dependent, try `SYMBOL_PREFETCH=0`
  first.** It disables the background prefetcher (on by default), which is the
  one thing in the loader that parses off the dispatch thread. If the symptom
  goes away, the answer is in the claim/publish protocol; if it does not, the
  prefetcher is not involved and the time is better spent elsewhere.
- **Validate any instruction-length decoder against a LARGE real binary.** 70 476
  spans showed zero unknown opcodes; 2 354 868 spans surfaced 61, one a real gap
  (AVX in `System.Move`). Trivial targets hide decoding gaps entirely.
- **A second-decoder oracle can have its OWN scale limit — measure it before
  blaming the decoder under test.** `DevTools\DisasmCoverage.exe`'s first
  unsampled full sweep of a 500+ MB binary (2 377 660 spans, a ~100+ MB
  synthetic image fed to dumpbin) reported 478 083 "boundary" divergences —
  dumpbin silently produced NO output at many span-start addresses Zydis
  decoded as ordinary code. A 33% sample of the SAME binary showed ZERO —
  the sharp threshold (not a rate that scales with sample size) is what
  proved it was dumpbin's own capacity limit at extreme single-section
  scale, not a real per-instruction disagreement. Before trusting a
  divergence count from ANY external tool at large scale, re-run at a
  smaller sample and check whether the rate is stable.
- **Capturing a large subprocess's stdout through an in-process pipe has a
  ceiling; redirect to a FILE instead.** The same full sweep's dumpbin
  output, captured via `ReadFile` into one Delphi string, failed outright
  with `EEncodingError: Invalid count (-1158168115)` (an overflowed string
  length) before the pipe capture was even the bottleneck being measured.
  Fixed by redirecting the child's `hStdOutput` straight to a file
  (`CreateProcess`) and parsing it back with a streaming `TStreamReader`,
  never materialising the whole output as one string.

## Fixture design

- **For anything the LANGUAGE defines, let the compiler compute the expected
  value.** A hand-written `Assert.AreEqual` is worth exactly as much as its
  author's reading of Delphi, and a wrong reading produces an evaluator and an
  assertion built from the same misunderstanding: they agree with each other,
  the test is green, and nothing has been proved. Measured cost of this: of the
  232 expressions the whole suite evaluated, none contained `and`, `or`, `xor`,
  `not`, `div`, `mod`, `shl`, `shr`, `<>`, `<`, `>`, `<=` or `>=`, and exactly
  one contained `=` -- while `TEST_CATALOG.md` said "[x] Boolean ops,
  comparisons, precedence". `S = 'abc'` compared heap pointers and `Flags and
  MASK = 0` grouped C-style for as long as the project had existed, and both
  surfaced only when someone read the evaluator against the language while
  writing the user manual. `RunExprOracle` + `ExprOracle_DebuggerAgreesWithThe`
  `Compiler` is the pattern: the fixture assigns the expression to a Boolean
  local, the test evaluates the same source text, the two must match.
- **A `[x]` in `TEST_CATALOG.md` must NAME the test that backs it.** A ticked box
  with no test name is a claim, and it actively prevents the test from being
  written -- nobody writes a test for something the catalog says is covered. An
  empty `[ ]` would have been better than the line above.

- **An argument containing ZERO BYTES silently makes an over-wide read look
  correct.** `Win32_StepOver_AdvancesWithinTheSameFrame` could never have caught
  the over-wide return-address read: the fourth pushed value was the Double 2.5,
  whose low 4 bytes are zero, so an 8-byte read of a 4-byte slot produced the right
  address by accident. `RunStepOverStackArg` passes `Integer($5EEDBEEF)` precisely
  so every byte is non-zero. This is the general rule for every width/bitness
  regression fixture.
- **Do NOT add type declarations to `TestTarget` for RSM experiments** — it shifts
  RSM import indices. Use a separate target
  (`DebuggerTests\TestTarget\NestedEnumSample.dpr`).
- **Adding object construction to a `TestTargetCore` proc perturbs first-hit marker
  ordering** (extra `CTOR_BODY` / `STUFF_CTOR_END` hits). Validate with the full
  suite, not one test.
- **A capturing closure inside an existing proc relocates that proc's frame
  layout**, so its other locals stop resolving at the expected offsets. A closure
  fixture must live in its OWN proc.
- **`RunMainObjectScenarioPortable` is called only inside the BPL on purpose.** In
  the exe the `.dpr` MAIN_* block already exercises those markers, and running the
  portable proc there as well flips the `MAIN_GCOUNTER`-before-`STUFF_PUBBUMP`
  first-hit order that `Test_Bug16` depends on.
- **A local nothing ever reads gets its store ELIDED even under `-$O-`.** Make the
  variable live before chasing a zero read-back.
- **A fixture that needs a breakpoint exactly BEFORE a given instruction must not
  put that instruction in the routine's FIRST statement.** A breakpoint on the
  first statement is subject to entry/body adjustment, and on the 32-bit build it
  landed AFTER the write it was supposed to precede — the x64 build did not, so
  the test failed on one bitness only and looked like a WOW64 hardware
  divergence. `DataBpWriteWatched` keeps a throwaway statement ahead of the
  watched write for exactly this reason. The same adjustment makes a stop on
  the first statement of a routine WITHOUT a frame report the next line on x86
  and its own line on x64: a test that maps the stop line back to a marker
  finds none on one bitness (`SW_STEP_START` in `SampleWalkSample`). Since
  2026-11-29 a routine without a PREAMBLE keeps a breakpoint on its first
  statement (the entry rule, `DAP_DEBUGGER_ARCHITECTURE.md`, "The record at a
  routine's entry"); a routine with one still moves a breakpoint on its
  `begin`, and the old fixtures keep their throwaway first statements.
- **`Win32_ExceptionStop_NamesClassAndMessage` needs `-run-exception-test`**;
  without the argument the target exits without raising and the test passes
  vacuously.
- **Do not assert `proven:true` on raw-stack hits from an x64 fixture** — the
  call-site decoder is x86 only, so on x64 every hit is honestly `proven:false`.
- **A `{BP:MARKER}` comment must sit on the statement's FIRST source line.** The
  line table has an entry for the line a statement STARTS on, not for its
  continuation lines, so a marker parked on the second line of a wrapped call
  resolves to a line no address maps to: the breakpoint is accepted, never binds,
  and the test fails with a bare "did not stop" that says nothing about why. Cost
  one build+run round on `EXPR_SEMANTICS`; the fix was to fold the `GSink.Use([…])`
  call back onto one line (the repo allows up to 130 columns for exactly this
  kind of case).
- **`Format('%x', ...)` emits UPPERCASE hex.** Every debugger-rendered address or
  value string (`$2A`, not `$2a`) follows it, so an assertion written in lowercase
  fails on a feature that works. Cost one full build+run round on the
  data-breakpoint description tests.
- **`TDapIO.SendErrorResponse`'s reason lives at `body.error.format`, NOT a
  top-level `message` field.** The DAP spec's `ErrorResponse` puts it there
  (`DapProtocol.pas`); a test that reads `Resp.GetValue<string>('message', '')`
  against a `*Raw` response reads a field that was never populated and always
  gets `''`. Cost one full-suite run on
  `Refused_WhenNotLaunched_ReachesClientAsFailedRequest`
  (ASSEMBLY_LEVEL_DEBUGGING.md increment 2) before the assertion was fixed to
  drill into `body.error.format`.
- **A fixture, a negative control or a probe never opens a dialog** (rule in
  `CLAUDE.md`). Every fixture program uses `FixtureQuiet` (it links
  `System.SysUtils`) or `FixtureQuietNoSysUtils` (it deliberately does not);
  `FixtureQuietTests` fails, naming the file, for a program without the right
  one. Libraries and packages cannot carry it -- `ExceptProc`, `NoErrMsg` and
  `IsConsole` belong to the RTL of the module that holds them -- their host
  program does. The unit sets the error mode (`SEM_FAILCRITICALERRORS`,
  `SEM_NOGPFAULTERRORBOX`, `SEM_NOOPENFILEERRORBOX`), an unhandled-exception
  filter that writes the fault and returns `EXCEPTION_EXECUTE_HANDLER` (so
  Windows Error Reporting is never consulted), `NoErrMsg`, `IsConsole := True`
  and an `ExceptProc` that writes class, message and address to stderr and
  through `OutputDebugString`, then ends with exit code 1 (the
  `System.SysUtils`-free variant writes and returns, and the RTL ends with run-
  time error 217, as before). Exit codes are the RTL's own.
  - **The unit-order trap.** `System.SysUtils` installs its `ExceptProc` (the
    "Application Error" box) in its own initialization (`InitExceptions`, called
    from the class constructor of `Exception`). A quiet unit listed FIRST in a
    `uses` clause initializes BEFORE it and is overwritten. The old
    `TestTargetQuiet` did exactly that: measured on both bitnesses, `ExceptProc`
    was `System.SysUtils.ExceptHandler` at run time (MAP) and the box came up.
    `FixtureQuiet` uses `System.SysUtils`, so it initializes after it in any
    position.
  - **`NoErrMsg` and the run-time error line.** Without `NoErrMsg` a GUI program
    that ends on a run-time error shows "Runtime error N at ..." in a box.
    `_Halt0` writes that message BEFORE the `ExitProc` chain and the
    finalizations and clears `ErrorAddr` right after, so no exit procedure can
    report the address. `IsConsole := True` makes the RTL write the line itself,
    to STANDARD OUTPUT; the RTL reads `IsConsole` in exactly four places, each a
    choice between a standard handle and a message box.
  - **Win32 consults the filter for every exception.** Without a debugger the
    RTL's outermost frame calls `UnhandledExceptionFilter` before it reports an
    exception itself: without the quiet filter, WER files an APPCRASH report for
    every unhandled Delphi exception of a 32-bit fixture (silent on the machine
    where it was measured, a dialog wherever WER is set to show one). With it, a main-thread fault on Win32
    is written twice -- by the filter, then by `ExceptProc` or as a run-time
    error.
  - **Launchers.** `RunTests`, `RunTestsParallel` and every DevTools probe that
    starts a target call `SetErrorMode` with the same flags first thing; every
    child inherits it, since neither they nor the engine pass
    `CREATE_DEFAULT_ERROR_MODE`. Never in `DebuggerCore`, the adapter or the MCP
    server: the debugger does not change the error mode of a user's program.
  - **The quiet unit has no debug information** (`FixtureQuietSwitches.inc`:
    `$D- $L- $Y-`, like the RTL). With line records of its own it became part
    of what tests read as the fixture's own code: the first line-table entry of
    `TestTarget.exe` was `FixtureQuiet.inc` (`LineTable_ForwardKnownRva`; the old
    unit passed only because its name began with `TestTarget`), and the routine
    oracle on `AnalysisSample` required its never-run routines to be executed.
    Any unit added to a fixture for infrastructure needs the same treatment.
  - **A visible window takes the focus unless told not to.** A test window
    created with `WS_VISIBLE` -- even off-screen -- became the foreground window
    in every suite run (`ProcessListJsonTests`); it is now created hidden with
    `WS_EX_NOACTIVATE` and shown with `SW_SHOWNOACTIVATE`.
  - `DevTools\WindowWatch.exe` lists every window shown and every foreground
    change while it runs: the way to check a suite run against this rule.
- **A rule about where dcc keeps a parameter is not proven by a `-$O-` fixture.**
  Build the whole fixture `-$O+` as well: optimized code spills a `const`
  record's pointer below the frame only under register pressure or in a
  protected block, with a record identical to that of a copied value, and it was
  found only that way. `DevTools\ParamPassingProbe <exe> <text> -tally` then runs
  the rule over a large binary without starting it.

## What the suite cannot prove

- **The field failure condition for the x86 walk cannot be reproduced**: it needs a
  caller in a module dbghelp knows nothing about, and dbghelp knows every test
  module.
- **`HandleSmOverStep`'s entry-RSP handling is defensive, not covered** — stepping
  over from the RAW function-entry address is no longer reachable (neither a
  breakpoint nor a step-into parks there).
- **`Win32_RecordAndDynArrayExpansion_MatchWin64` asserts cross-bitness PARITY of
  the result, not that the live-RTTI path served it** — the record could have been
  expanded via TD32 members instead. The RTTI table-walk fixes are correct by
  construction against the RTL's declarations in `System.TypInfo`, not by test.
- **The "symbols still indexing" retry path has no fixture.** The window is real at
  a `stopAtEntry` stop, but the blank frames there are `kernel32` / `ntdll` —
  genuinely `saNoSymbols` — so no name was ever observed to appear on retry. A
  green run is not evidence the retry works.
- **A named-frame-count improvement cannot be measured in the fixtures**: every
  fixture stop has a breakpoint in the module it stops in, and the conservative
  `ContainsSourceFile` makes any breakpoint load every module, so old and new code
  behave identically.
- **The live-attach test is gated by `HaveDebugPrivilege` and silently SKIPS when
  not elevated.** A green run does not prove attach was exercised.
- **The MAP reader's behaviour on a LARGE real image is outside every fixture.**
  `MapOnlyBigText` covers a `.text` past 4 MB, but no fixture has tens of
  thousands of line sections, interleaved sections of different files, or
  generics instantiated across hundreds of units. For GitHub issue #12 the
  synthetic tests and the whole suite were green while
  `DevTools\MapLineRvaProbe` on the real 139 MB Hydra2 MAP found three more
  defects: lines in a file's later sections were never indexed, `RvaToSourceLine`
  answered from whatever happened to be loaded (wrong file, order-dependent), and
  a full re-sort after every file load made single lookups take ~2 s. After any
  `MapFileReader` change, run the probe against a large real MAP on both
  bitnesses, twice (the second run reads the sidecar).
- **A line from another unit's FILE is not wrong by itself.** A unit's code
  legitimately carries lines of other files: every generic it instantiates gets
  a section `UnitX(Generic.pas)`, and include files do the same. On the Hydra2
  MAP, `utlVenPay`'s code starts with `JOSE.Core.JWT.pas:185`, a record of
  `utlVenPay`'s own section. What decides ownership is which unit's SECTION a
  record is in, checked against the detailed map. The file name does not. A
  check that judged by file name reported that correct answer as a defect.

## Cleanup that silently never happens

- **A test that LAUNCHES a copied exe cannot delete its directory in the same
  breath.** Windows releases the image section shortly AFTER the process object
  goes, so the delete removes the small files, fails on the exe, and leaves the
  directory — every run, silently, because a cleanup failure is not a test
  failure. Measured: 438 directories / 1.28 GB in a TEMP that is a RAMDISK. Use
  `TestTempDirs`: one scratch root, `MakeTestScratchDir`, end the session first,
  `DeleteTempDirWithRetry`, and `PurgeLeftoverTempDirs` on the way in.
- **`TerminateProcess` only ASKS.** Closing the handle right after it leaves the
  process (and its mapped exe) alive for a while. Wait on the handle when
  anything downstream depends on the process being gone — deleting its exe does.
- **A per-PROCESS quota on a file opened for APPEND is not a cap.** The adapter
  log had a 256 MB "cap" counted per adapter run and reached 1.5 GB: every
  session restarted the count on top of what was already there. Measure the
  FILE. (`DapProtocol`: cap + one rotation, `DAP_LOG_MAX_MB`.)
- **A new adapter command-line switch must be registered in
  `ProcessListJson.UnrecognizedSwitch` too.** The `.dpr` rejects an unknown
  switch before the DAP loop starts, deliberately — so a switch the DAP layer
  understands but that guard does not makes the adapter exit at startup, which
  the client reports as "timeout waiting for response to seq=1".
- **Never keep a second copy of a build list.** `build_and_run.bat` had its own
  inline TestTarget block; it went stale and stopped building four fixtures, and
  a stale fixture fails as "Timeout waiting for stopped event" — which reads as a
  debugger defect. It calls `build_target.bat` now.

## Releases

- **`gh release delete` deletes a PUBLISHED release as readily as a draft, and
  prints nothing that tells them apart.** Check `isDraft` (`gh release view
  <tag> --json isDraft`) before any delete. This was learned by deleting a
  release the user had published hours earlier, on a stale "it is still my
  draft" assumption.
- **The remote tag is the proof of publication.** A draft has no tag; publishing
  creates one; `gh release delete` (without `--cleanup-tag`) leaves it behind.
  `git ls-remote --tags origin` therefore settles "was this ever published"
  even after the release page is gone — and the surviving tag plus the zip in
  `dist\` (verify its SHA-256 against the published notes) is what makes a
  byte-identical restore possible: `gh release create <tag> --verify-tag
  --latest=false --notes-file <notes> <zip>`, then `--latest` if it was latest.
- **`Setup.exe` looks for each file twice: next to itself (the zip) and in the
  repository. Moving a file in the repository moves only the second.** When
  `register-mcp.ps1` went into `scripts\`, a rename changed both lookups in
  `install\Install.dpr`; the zip still had the script at its root, and 0.7.0 to
  0.7.2 shipped an installer that skipped the MCP registration with one printed
  line. `scripts\smoke_test_setup.bat` now runs the staged installer in a
  sandbox on every zip build and fails it; keep its checks in step with what
  `Setup.exe` is supposed to do.
- **The `vscode:uninstall` hook does not run at the uninstall, nor at "the next
  restart" in every case, and "installed" is read from `extensions.json`
  entries, never from extension folders.** VS Code runs `uninstall.js` (plain
  Node, no `vscode` API) from its shared-process cleanup
  (`ExtensionsScanner.cleanUp` -> `deleteExtensionsMarkedForRemoval`), only for
  extensions listed in `<extensions dir>\.obsolete`, and BEFORE it deletes the
  folder (so `require('./mcpServer')` in the hook works). After
  `code --uninstall-extension` the entry leaves `extensions.json` at once but
  the folder is not yet marked: the first start marks it (`sharedprocess.log`:
  "Marked extension as removed"), the SECOND start runs the hook ("Running post
  uninstall script") and deletes the folder. Measured with VS Code 1.142 in an
  isolated `--extensions-dir` / `--user-data-dir` instance; the UI uninstall
  path was not measured. Never for an update. Until the cleanup the folder is
  still on disk while its entry is gone: a folder check reports a copy that no
  longer exists, and a check of the hook's own editor alone misses a Cursor or
  Insiders that still has the extension. So the hook and `Setup.exe`
  (`stillInstalledIn`, `InstalledCopyIn`) read the entries of every editor in
  the family. When testing, restart the editor twice after a CLI uninstall
  before looking for the cleanup (`%TEMP%\delphi-debugger-uninstall.log`; it
  records "Still installed in ..." when another editor keeps the extension),
  and expect nothing if the extension was installed again before then. Use an
  isolated `--extensions-dir` / `--user-data-dir`, never the regular profile.

## Session notes and the resume cursor

- **`TASK_RESUME.md` is erased by `githooks/post-commit`, and that is the
  feature.** It holds only uncommitted, mid-step state. Anything durable belongs
  in the commit message, `PROJECT_STATE.md`, `TRAPS.md` or a format document —
  written in the same change set as the code. Do not rewrite the cursor after
  committing to "keep the history": the file's whole failure mode was a
  confident "next action" that described work finished weeks earlier.
- **The hook does not run until `core.hooksPath` is set, and a fresh clone does
  not set it.** `git config core.hooksPath githooks`, once per clone. Without it
  nothing errors — the cursor simply starts rotting again, silently.
- **A hook script must stay LF.** `.gitattributes` checks this tree out as CRLF;
  `githooks/*` is exempted explicitly, because Git's POSIX shell reads
  `#!/bin/sh\r` as a missing interpreter.

## Symbol providers and concurrency

- **Any provider the adapter queries is hit from two threads and runs under
  `{$R+}`.** Serialize lazily-mutating caches and bounds-check every incoming
  address before answering.
- **Never set `SYMOPT_DEFERRED_LOADS`**: the function-table callback does not
  reliably materialise a deferred module, unwind info goes missing, and the whole
  `Test_ClosureParam_*` BPL set fails with a DIFFERENT subset each run — looks
  flaky, is not. Only `SYMOPT_FAIL_CRITICAL_ERRORS` is set.
- **A module's `.rsm` OLDER than its binary is IGNORED** (the log warns). Types and
  locals then come from TD32 only until the package is rebuilt. After touching
  target sources, rebuild the target or alias/main-block behaviour silently
  degrades.
- **`WaitForDebugEvent` thread affinity**: Launch, Attach and Pump must all stay on
  the Run thread.
- **Frame-cache keys must be captured from the SEED `Rip`/`Rsp`/`Rbp` before the
  `StackWalk64` loop.** `StackWalk64` mutates the context into each unwound frame,
  so keying off it makes healthy walks always miss and degenerate 1-frame walks
  always hit.
- **When adding a provider interface, assign a fresh unique GUID.** A reused GUID
  makes `Supports` hand back the wrong vtable silently — a `...0011` clash once
  wrote a `TArray` result through the address of a `Boolean`, erroring 13 tests
  far from the cause. Next free suffix is recorded at the declaration;
  `TProviderInterfaceTests.ProviderInterfaceGuids_AreUnique` pins distinctness.
- **`listedBy: null` from `get_source_files` means UNKNOWN** (the format carries no
  file index), never "this module has no source files". An empty list beside a
  loaded module reads as authoritative.
- **Do not chunk or parallelize `IndexClassMemberRecords`**: measured to change
  output on 1 of 4 inputs (a chunk boundary lands inside a record the serial scan
  skipped). Needs a boundary-arbitration rule first.
- **The symbol prefetcher stays SINGLE-WORKER on purpose**: `TRsmFile` fans its
  index build out with `TParallel` and `TMapFile` forks its own thread, so extra
  workers oversubscribe the shared pool against the very stop they exist to speed
  up.
- **`DapLog` needs `GLogPath` set in unit initialization**, not in `TDapIO.Create`,
  or every non-DAP consumer (probes, tests, MCP) logs nowhere even with
  `DAP_LOG=1`.
- **Embedded TD32 keeps the debuggee's own binary memory-mapped for the loader's
  whole life** (`TTD32FileReader.OpenMappedFile`, `FILE_SHARE_READ`, no write/delete
  share). TD32 lives INSIDE the `.exe`/`.bpl`, so the binary is locked on disk while
  the reader is alive. On a LAUNCH that is invisible — the session ends with the
  target and frees the reader — but on an ATTACH the session outlives the target, so
  the file stays locked and a rebuild fails until the server exits. Released now in
  `TModuleSymbolLoader.ReleaseMainSymbolMapping`, called from
  `TDebugSession.HandleTargetExited`; the next launch/attach reloads a fresh reader.
  Do NOT try to fix this by closing the debuggee PROCESS handle or `DebugActiveProcessStop`
  — both were tried and the file stayed locked; the mapping is the lock, not the
  zombie. Adding write/delete share is also insufficient: a held mapping blocks the
  linker's truncate (`ERROR_USER_MAPPED_FILE`) regardless. Runtime BPL readers
  (`TModuleSymbols.Td32`) hold the identical lock on each `.bpl`; they are released the
  same way in `ReleaseModuleSymbolMappings`, which FIRST calls `ShutdownPrefetch` — the
  worker, not the dispatch thread, owns module readers, so freeing one it is mid-parse
  would crash. Both releases are ARC-driven: the readers are owned solely by their
  provider ref in `FDebugInfo` (freeing the raw object is a double-free — see
  `TModuleSymbolLoader.Destroy`), so `RemoveProvider` (main) / `RemoveProvider` +
  `FModules.Clear` (modules) drops the last ref and the destructor unmaps. Regressions:
  `TDebugSessionTests.NaturalExit_ReleasesThe{Image,Bpl}FileLock`. A side effect worth
  knowing: `ShutdownPrefetch` on exit disables prefetch for the rest of THAT session, so
  a re-attach in the same session loads module symbols synchronously (slower first stop,
  still correct); no-op when prefetch is off, which is the default.

## RTL routines in a packaged application

- **An RTL routine resolved BY NAME can be the wrong copy.** A process split
  into runtime packages holds the RTL in `rtl<version>.bpl`, but an exe that
  links the RTL statically has a second one, and per-thread RTL state is NOT
  shared between them. Resolving `System.ExceptObject` by name in
  `TestHost.exe` + `TestSubject.bpl` finds the host's static copy, whose raise
  list is empty, and calling it says "nothing is being handled" while the
  package is inside a handler. Resolve in the module the code is EXECUTING in
  (compare `SymGetModuleBase64` of the candidate against that of the PC), and
  fall back to `TWinDebugger.TryResolveExportedRoutine` — `rtl290.bpl` has no
  debug information at all, and its export directory is the only thing left
  that names a routine.
- The same hazard applies to every other by-name RTL lookup in the engine
  (`@UStrAsg` and friends in `SetStringVariable`). Not yet re-measured there.
- **For a finalizer the wrong copy is not a wrong answer, it is heap
  corruption.** Releasing a synthetic call's result (`@UStrClr`, `@IntfClear`,
  ...) through an RTL whose memory manager did not allocate it frees the block
  into a foreign heap. `TryResolveFinalizer` therefore resolves in the CALLEE's
  module first. Its last resort -- any other module's export -- is right for a
  module built with runtime packages and wrong for a DLL that links its own RTL
  but whose debug information lacks the System symbols; that case has not been
  met, and would show as a crash inside `FreeMem` after a resume.
- **Never release a synthetic call's result whose type is a guess.** `ExprEval`
  falls back to "returns a string" when the first argument is one; the same
  slot then holds whatever the callee really returned, and `_UStrClr` on an
  interface or a dynamic array decrements a word that is not a reference count.

## Per-thread stepping

- **A step freezes every other thread for the WHOLE step, stepped-over calls
  included, and gives the isolation up only when it can show the stepped thread
  is waiting for a frozen one.** "One thread at a time" is the contract; a call
  that takes seconds of CPU keeps the others frozen for those seconds. What
  releases them: Wait Chain Traversal on the stepping thread ending on a thread
  this step froze (a critical section, a mutex, a SendMessage, a thread wait --
  released at once, the lock and thread named in the Delphi Debugger output),
  or a kernel wait with no owner the OS can name (an event, a semaphore, I/O)
  that has lasted `stepIsolationReleaseMs` (default 3000) with the thread
  consuming no CPU. A CPU-bound stall never releases. `0` never releases;
  `stepIsolation: "none"` (or a negative value) never freezes. Every release
  is announced once. Found on 2026-09-06: `F10` on `Application.Initialize;`
  hung forever and Pause could not break in, because `DebugBreakProcess`
  raises the break on a NEW thread inside the target and the freeze suspended
  that one too -- not a regression, the freeze had done this since the initial
  import (2026-07-21). Pause now releases everything before the break-in and
  `HandleCreateThread` leaves the break-in thread alone.
- **Never call `GetThreadWaitChain` from the event pump.** Out-of-process, on
  a thread that is just waking from its wait, it was measured to block for a
  full minute; the pump missed the step's landing for that long and a strict-
  isolation test read it as "the wait never returned". The probe runs on its
  own thread (`TWctProbe`), the pump only asks and reads.
- **The landing of a step never depended on the freeze.** `FStepTid` scopes
  it: a transient step breakpoint or the step's target one-shot reached by
  another thread is stepped off and re-armed (`StepTargetHitByOtherThread` +
  `RearmStepBpAfterForeignHit`), so a released step still lands on its own
  thread. Keep both guards whenever other threads may run.
- **A single step of another thread never decides a step.** Not only a
  re-arm: a thread whose step was cut short by another thread's breakpoint
  stop keeps its trap flag, and its next single step arrives during the next
  step of another thread. Judged, it ended that step on the wrong thread
  (`StepInto_FromABreakpointOtherThreadsRunThrough_...`, 3 runs of 3 without
  the guard). The single-step case drops every single step whose thread is not
  `FStepTid`, right after the re-arm, before any step mode looks at it.
- **The `PerThreadStep_*` / `StepOver_CpuBoundCallee_*` tests prove that
  other threads hold still across a step; the `StepOver_*Wait*` tests prove a
  release.** Fixtures: `RunStepWaitFixture` (`--run-step-wait`, `-forever`,
  `-bounded`), `RunStepCpuFixture`, `RunStepCsFixture`. A new isolation test
  must state which of the two it is proving and configure the threshold
  explicitly rather than relying on the 3 s default.

## Synthetic calls into the debuggee

- **Aborting a call does not give the thread back.** The abort hijacks RIP to the
  INT3 trap, which only works when the thread is executing code. A thread parked
  in a kernel wait (`Sleep`, a lock, an I/O) does not reach the trap until the
  wait ends, so the pump falls through to its 2 s hard-restore and the call
  reports failure — but the thread stays inside the blocking operation for as
  long as it was going to. Every later call on that thread fails until then.
  A test that cuts a blocking getter short and then evaluates something else on
  the same thread is measuring the leftover block, not the thing it named. Read
  everything you need out of the SAME expansion, or wait the block out.

## Engine and language gotchas

- **`TryResolveSymbolVA('TFoo.Bar')` succeeds when there is no `TFoo.Bar`.** A
  qualified name that is not there is looked up by its last part, so a global `Bar`
  or another class's method answers. To ask whether a class HAS a method, compare
  the name of what was found (`TExprEvaluator.HasMethod`). Four tests failed on this.
- **TD32 kind "class" covers interfaces too.** A check that a class reference leads
  to a live object must let an interface through (`TryObjectBehindInterface`).

- **A parameter named like an outer constant in another case IS that name.**
  Delphi identifiers ignore case: `function Run(Adjust: Cardinal)` nested in a
  routine with `const ADJUST = 48` hides the constant, and `10000 - ADJUST`
  inside it read the parameter. A negative control that called `Run(0)` then
  passed the same as the real run (one round). Give constants and parameters
  different words, not different cases.
- **A console debuggee receives the debugger's standard handles even with
  `bInheritHandles = False`.** A console-subsystem child that shares its parent's
  console and gets no standard handles of its own (`STARTF_USESTDHANDLES`) is
  handed duplicates of the parent's, and the parent here is the DAP / MCP
  server, whose stdin and stdout ARE the protocol channel. Measured with
  `DevTools\McpStdioProbe` on a DUnitX console runner: the reply to
  `continue_and_wait` arrived glued behind the runner's unterminated
  `DUnitX - [...` line, the client could not parse it and dropped it, and the
  call never returned. A `ReadFile` on the debuggee's stdin took the first 64
  bytes of the client's next request, which then got no reply either. A GUI
  debuggee gets none of the parent's handles and is not affected.
  `TWinDebugger.LaunchWithCapturedStdio` gives a console debuggee handles of its
  own; never launch one another way, and never with a bare
  `bInheritHandles = True`, which would also pass it the protocol pipes. The old
  rule "test targets are GUI subsystem and never write to stdio" only worked
  around this trap.
- **A non-ASCII literal in a `.pas` without a BOM compiles as mojibake.** dcc
  reads a BOM-less source as ANSI, so `'…'` written as UTF-8 becomes the three
  characters `'â€¦'` — and nothing fails: the truncation marker of every string
  reader shipped that way until a test compared it with a literal from a file
  that HAS a BOM. Most sources here have none. Write a non-ASCII character in a
  string literal as a code point (`#$2026`, `TRUNCATION_MARK`), never as the
  character itself; comments are harmless. `McpToolSchemas.pas` still carries
  literal em-dashes in tool descriptions, which reach clients as `â€”`.
- **A fake memory window must end on a page boundary when the reader under test
  relies on page-granular readability.** Windows grants or denies access a
  whole page at a time, and the null-terminated readers retry a failed read up
  to the end of the current page. `TFakeMemTarget` serves exactly its byte
  array, so a window ending mid-page fails a read no process could fail; pad it
  (`PagePadded` in `ValueReaderTests.pas`).

- **When a reported stop disagrees with the exception event's own address, suspect
  the REPORTING layer before the stack walker.** An exception stop in code with no
  debug info was reported at the CALLING Delphi frame — real source, real line,
  ~0x1FE00 bytes from the true fault — while the exception event's own
  `ExceptionAddress` was correct. That looked like a stack-walk defect, and
  `TWinDebugger.GetStackFrames` (which forces frame 0's IP to the freshly-read
  `GetThreadContext` RIP) was traced at length on that assumption. The walker was
  right the whole time: `TSourceResolver.TrimRaisePlumbing` was dropping every
  leading frame whose source could not be opened, and the trimmed array was
  assigned to `FLastFrames`, so the frames were not hidden, they were gone. Read
  what the layers ABOVE the measurement do to it before instrumenting the
  measurement.
- **`GetCallStack` keeps every frame; `DefaultFrameIndex` decides which one
  answers.** These are separate on purpose (`DAP_DEBUGGER_ARCHITECTURE.md`,
  "Frames versus the active frame"). Do not "fix" a wrong-frame answer by
  removing frames from the stack — that is exactly the defect above. And a
  frame index is only explicit if the CLIENT named it: `frameIndex: 0` and no
  `frameIndex` at all mean different things at an exception stop, so test the
  presence of the key (`Args.FindValue`), never its value.
- **The WOW64 loader breakpoint (the process's FIRST stop, before `-rva` or a
  planted `INT3`) is NOT a representative state for measuring native-vs-WOW64
  context behaviour.** `DevTools\Wow64RegWriteProbe.dpr` measured a native
  `GetThreadContext`/`SetThreadContext` register write as genuinely invisible
  to `Wow64GetThreadContext` there (native `Rax` even read back as literal
  zero before any write) — but at a REAL application breakpoint (an `INT3`
  planted in already-running 32-bit code, exactly how every breakpoint in
  this debugger works), the native and WOW64 views ALIASED EXACTLY for every
  register tested, including `Rip`/`Rsp`/`Rbp`. A defect measured only at the
  loader breakpoint may not be reachable through any state this debugger
  actually reports to a user as "stopped" (`stopAtEntry` plants its OWN
  breakpoint at the real entry point, never relying on the raw loader break).
  Plant an `INT3` at real application code (`-rva`, same mechanism
  `Wow64StackProbe.dpr` uses) before trusting a WOW64-context finding.
  (ASSEMBLY_LEVEL_DEBUGGING.md increment 6.)
- **Sample `DR6` BEFORE anything else touches the thread context.** On a WOW64
  target the slot bits were already gone by the time the pump had cleared the trap
  flag through `Wow64SetThreadContext`; on native x64 they survived, so the whole
  data-breakpoint feature looked like "the target never wrote the cell" on one
  bitness only. Read the cause of a trap first, mutate the thread afterwards.
- **`DR6` reads back with its RESERVED bits SET** — measured `$FFFF4FF0` for a
  plain single step and `$FFFF0FF1` for a slot-0 hit, on BOTH bitnesses. Mask the
  fields you want (`$F` for `B0..B3`, `$4000` for `BS`); never compare `DR6` whole
  and never test it for "non-zero".
- **The CPU never clears `DR6`.** Leave it and the next trap on that thread carries
  the same bits, so every later step looks like a watchpoint hit.
- **A `rep`-prefixed instruction traps ONCE PER ITERATION.** Measured on both
  bitnesses: a trap-flag step at `rep movsb` leaves the PC at the *same address*
  it started from, having retired one iteration. Anything that single-steps such
  an instruction, or loops until the PC moves, produces one stop per byte moved
  and reads as a hang. Run past it with a one-shot at PC + the decoded length,
  exactly like a `call`. A breakpoint's re-arm single step is such a single
  step too: re-planted after it, the byte stopped the thread on every
  iteration, and a step into gave up after 10 000 iterations in the middle of
  the instruction. The engine runs past a `rep` in a re-arm and in every step
  (`StartRunPast`); new code that sets the trap flag again at an arbitrary
  instruction goes through `KeepSingleStepping`.
- **A thread one byte past the address it owes a re-arm has trapped on it.**
  When an owner's address is planted again under it (another owner of the same
  address completed, a probe, a byte parked for it), the owner executes that
  `$CC`, and its trap can sit in the queue behind other events. Judging owners
  by where they stand (`RearmOwnerHasLeft`) without that case completed the
  entry, and the queued trap then counted as a new hit: the threads test of
  `BreakpointByteTests` stopped nine times for eight passes, one run in eight on
  x64. `Pending.VA + 1` is "on its own trap", never "gone".
- **A thread past the instruction it owes a re-arm has NOT left it, until an
  event of it has been read.** It ran the instruction under the trap flag; its
  single step is on its way, queued or still being raised inside the kernel,
  where a thread can stay frozen across several events of other threads (seen:
  four events and a pause stop). Completing the entry there ("left unseen") made
  the thread owe an event no table knew of, and a detach from a pause stop that
  came first let the single step reach the program: unhandled `$80000004` at
  the instruction after the breakpoint, exit code 1, about 1 attempt in 90.
  Do not use the thread's trap flag to tell: the context of a thread that has
  just taken its single step can still show it set (3 of 37 owners read past
  their instruction at a detach). `TPendingRearm.EventSinceOnVA` is the test.
- **A detached fixture's own last words are lost unless the test keeps its
  standard error.** After `DebugActiveProcessStop` nobody receives the quiet
  unit's `OutputDebugString`, and `TWaitingProcess` started the program without
  standard handles: "ended with code 1" was all a failure said. With its
  standard error in a file it said which exception, at which address, and the
  cause was one log away.
- **The event a pause or an attach stop holds is the break-in thread's.** Code
  that continues "the stop" goes through `ReleasePendingEvent` (`ResumeTid`),
  never `ContinueEvent(..., FStoppedTid, ...)`: under the reported thread's id
  the continue fails without a word, the process stays frozen, and whatever
  waits for the program waits for ever. Every synthetic call at a pause did
  exactly that, and was abandoned by its 8 s watchdog.
- **A transient step breakpoint rejected by the recursion guard must be STEPPED
  OFF before the INT3 goes back.** The hit handler has already restored the
  original byte and rewound the PC onto that address, so re-planting in place
  re-traps on the same instruction forever — an unbounded `BP hit / PlantInt3 OK`
  loop in `%TEMP%\dap_adapter.log`, with the target apparently running and no
  stop ever arriving. `RearmStepBpAfterForeignHit` is the one place that does it
  correctly (leave unplanted, trap-step off, re-plant), and the `StepOffOnly`
  flag of the thread's pending re-arm marks that trap as deciding nothing so no
  step mode reads it as progress.
- **`FPendingContinueStatus` is CONSUMED, never overwritten.** At a first-chance
  exception stop it holds `DBG_EXCEPTION_NOT_HANDLED` so the program's own
  handler runs. `ckContinue` read it correctly; `ckStepInto`, `ckStepOver` and
  `ckStepOut` each assigned `DBG_CONTINUE` over it before resuming — five
  `ReleasePendingEvent(DBG_CONTINUE)` call sites across the three. The intent was
  written down in `HandleException` ("so ckContinue/step use the right status")
  and then overwritten in three places. For a HARDWARE fault the effect is an
  infinite loop: `DBG_CONTINUE` swallows the exception, the faulting instruction
  re-executes, and it faults again. Reported from the field as "step at an
  exception stop fills the log forever". A Delphi `raise` does NOT loop (it is a
  software `RaiseException` call, so swallowing it merely lets the call return) —
  so a repro must use an access violation, or it proves nothing.
- **Never single-step out of an exception stop; there is nothing to step.**
  Measured on both bitnesses (`DevTools\ExcHandlerProbe -tf`,
  `EH_FORMAT_NOTES.md`): arming `EFLAGS.TF` and resuming with
  `DBG_EXCEPTION_NOT_HANDLED` produces NO single-step event at all on native
  x64, and on WOW64 only for a software raise, one instruction into
  `ntdll32!KiUserExceptionDispatcher`. A one-shot breakpoint at a DERIVED handler
  block is the only mechanism.
- **Never decode a scope entry's `Handler` as a Delphi clause table before
  checking the language handler is `_DelphiExceptionHandler`.** Under MSVC's
  `__C_specific_handler` that field is a FILTER FUNCTION and the decode produces
  confident nonsense. Every `ntdll` / `kernelbase` frame in any exception walk is
  one of these.
- **Never plant a breakpoint on a scope entry's `Handler` field.** When it is a
  clause-table RVA the `$CC` overwrites the clause COUNT and derails dispatch.
  Only DECODED BLOCK addresses are plantable. This already contaminated one probe
  run.
- **`PlantStepBp` silently does nothing when a breakpoint already occupies the
  address**, so an address it was asked to plant may never appear in
  `FStepBpVAs`. Any step whose LANDING is decided by membership of that list
  therefore misses when the landing carries a user breakpoint. `smInstr` keeps
  its resume address in `FStepOverVA` and `smToHandler` keeps its blocks in
  `FExcStepVAs` for exactly this reason; both also answer from the PERSISTENT-BP
  hit path, not only the one-shot path.
- **Never name a Delphi method `Continue`** — it shadows the loop keyword. Use
  `ContinueExecution`.
- **The main-exe module-name sentinel differs by layer.** `TWinDebugger`'s own
  convention for "the main exe" is `''` (`FDllBases` is populated only for
  runtime-loaded DLLs/BPLs by `HandleLoadDll`, never the main exe, whose base
  comes from `FImageBase` instead). `TDebugSession.GetModules` names the main
  exe by its real lowercase filename, for sensible reporting. Any code that
  builds a `TAddrBpSpec`/similar engine-facing spec must translate through
  `TDebugSession.EngineModuleNameFor` first, or a main-exe address resolves
  fine at the session layer (`Verified=True`) while the engine silently drops
  the plant. Found by `AddrBp_MainExe_SetAtKnownAddress_StopsThere`'s first
  run (DISASSEMBLY_PLAN.md increment 5), not by inspection.
- **An evaluated function ADDRESS renders as the bare type name `"Pointer"`**
  through this codebase's value formatter — `@FuncName` and
  `NativeUInt(@FuncName)` both do this, in both DAP `evaluate` and (by the
  same formatter) MCP `evaluate_expression`. Read the DAP Registers scope
  (`RIP`/`EIP` via `scopes` + `variables`, stripping the same
  `"  (<decimal>)"` display decoration `ExtractDisplayValue` already strips
  elsewhere) instead when a test needs a real code address and no
  purpose-built address-echoing field exists yet.
- `for var x in ['a','b']` is fine, but `Exit(['a'])` parses as a set ("Ordinal
  type required"). Use `TArray<string>.Create(...)`.
- **`for var Row in CONST_TABLE` over an `array[..] of array[0..1] of string`
  enumerates the STRINGS, not the rows.** `Row[0]` then fails with "E2157
  Element 0 inaccessible - use 'Length' or 'SetLength'" (it is a character of
  a string). Loop on the index (`for var I := 0 to High(CONST_TABLE)`).
- **`TDictionary.Clear` frees the hash table** (`SetLength(FItems, 0)`), so a set
  that is filled and cleared on every pass of a hot path reallocates and rehashes
  its way back up each time: the hold's set of held threads, cleared at every
  release, cost 25 to 35 us more per breakpoint pass with 64 threads than the
  list it replaced. Remove the keys (`Remove` never shrinks) or keep the table.
- **A method's untyped string constant in an `array of const` inside a nested
  procedure of that method** failed with "E2250 There is no overloaded version
  of 'Format'" (`WATCHED` in `BreakpointByteTests`); the same call with a local
  `string` variable holding the constant compiles. Copy it into a typed local.
- **`var S := '?';` infers `Char`, not `string`**: the next `S := Insn.Text` fails
  with "E2010 Incompatible types: 'Char' and 'string'" at the use, far from the
  cause. Declare the type (`var S: string := '?';`).
- **Never use `IsLibrary` or `HInstance` to decide whether code executes inside a
  BPL** — use `RunningInsidePackageModule` (`VirtualQuery` on a local proc
  address).
- **A prologue-matcher miss must mean "refuse to report locals", never "has
  none"** — a pure-`asm` body is frameless yet debug info still lists its params,
  and the RTL is full of these.
- **A recognised prologue does not mean the routine has an rbp of its own.** An
  x64 leaf has valid unwind data with no code at all, `ReadPrologInfo` accepts
  it with frame size 0, and every `rbp + offset` read then lands in the CALLER's
  frame with plausible values. Whether rbp is the routine's is the unwind
  data's frame register (`RoutineIsLeaf`, `RoutineHasNoFramePointer`), and a
  note saying "a leaf has no `.pdata`" was wrong: dcc64 gives every routine an
  entry (`dumpbin /unwindinfo` settles it in a second).
- **A local without an address is not "sharing an address".**
  `DropAddressCollisions` drops locals whose `Address` coincides; two values
  taken from registers (or unavailable) both have `Address = 0` and vanished
  together, which turned a correct answer into "not found". Exempt every local
  without an address, not only `RegId <> 0`.
- **Anchor VMT reads on an identity-tested `SelfPtr` plus per-bitness deltas**,
  never on absolute offsets.
- **Do not mechanically sweep the ~70 pointer-read sites in `DelphiRtti` /
  `ExprEval`**: many `ReadU64` calls are genuine 8-byte values, so a blanket pass
  introduces silent wrong numbers.
- **When reading the FNSAVE image, index the saved register area in STACK order**
  (ST(0) first), never by `TOP * offset`.
- **Never use `UNWIND_INFO.SizeOfProlog` as the step-into stop boundary** — derive
  it from the line table; `SizeOfProlog` is only the fallback for a routine written
  on one line.
- **DAP `variablesReference` ints are OPAQUE in the tests** (only `>0` expandable /
  `=0` leaf / pass-back-to-expand is asserted), so a handle bimap need not
  reproduce emission-order values.
- **When driving the MCP server, set breakpoints while parked at entry, before
  `continue_and_wait`** — the Run loop pumps continuously.
- **Never plant on a line record without checking it is inside a routine.**
  On a 32-bit image the record of a unit's final `end.` points at a data byte
  after the unit's code. One `$CC` there and the program loops on an access
  violation at an RTL address that says nothing about the cause (138 259
  exceptions in 5 s before it was understood). `ProbeCostProbe -hits -bisect`
  finds the offending record. See `TD32_FORMAT_NOTES.md`, "What a line record
  points at".
- **A MAP public in the code segment is not necessarily a routine.** The class
  data of a unit is listed there too (`Unit..TClass`), and `TMapFile` reports
  every public outside DATA/BSS/TLS as a routine range. Decoding from such a
  start "proves" whatever the bytes happen to decode to. On x86 the record of
  the previous unit's final `end.` lands a few bytes into exactly that data:
  given a "routine", it was confirmed by a decode of garbage on a live image
  and the breakpoint 0.9.3 refused was planted again -- intermittently, since
  it depended on whether the MAP's background index was ready. A MAP range is
  taken for a routine only when a line record of its own unit starts on its
  first byte (`TModuleCodeMap.AddRoutinesOfSecondProvider`).
- **"The process is gone" does not mean the program ran to its end.** With the
  exception filters off, a program that dies on a `$CC` written into its data
  exits like any other, with `$C0000005` as its exit code. A test that only
  waits for `HasExited` passes on the crash it exists to catch. Check the exit
  code (`BreakpointPlacementTests.RunToTheEnd`).
- **The mapped header of an image does not say whether it is relocated.** A
  fixed-base image that could not have its preferred base is relocated by the
  loader after its load event -- and its header's `ImageBase` keeps the
  preferred base for as long as the module stays (measured at the entry point
  and at later stops, x86 and x64). "`ImageBase` = load address" recognises a
  dynamic-base image and an unmoved one; for a moved one the only sign of the
  relocation is that its entry point was reached
  (`TWinDebugger.WatchModuleRelocation`). A check of the header alone left such
  a module unanalysed for the whole session.
- **Where a DLL lands relative to the executable is the loader's choice --
  pin both ends when a test needs it.** A relocated fixed-base DLL lands under
  the executable on x64 and above it on x86, so the defect "no source line at
  a stop in a module mapped below the main image" (fixed in 0.9.4: the
  engine's RVAs wrap for such a module, and `VAToRva` answered 0) showed on
  one bitness only, or from one run to the next. `LowModuleSample.exe` has a
  fixed base high up (`{$IMAGEBASE $60000000}`, `{$DYNAMICBASE OFF}`) and
  loads a DLL whose fixed base is lower, without taking that address first:
  below the executable on both bitnesses, every run.
- **A breakpoint event can be queued behind the stop being reported.** Several
  threads that execute one `$CC` within the same microseconds each get an
  event, and the debugger sees them one at a time: by the time the second is
  read the byte is suspended and the thread stands one byte into the
  instruction. Any code that classifies a breakpoint event by "is a record
  planted there NOW" takes it for foreign. The main loop reports it as a hit of
  its own; the synthetic-call pump has to recognise it too.
- **A leaf routine shows no locals on x64 -- do not read a parameter of one
  in a test.** A compiled routine with parameters, no locals and no call has
  no prologue and no unwind data; the engine declines to read its frame, and
  an evaluation of its parameter fails. One call inside it is enough to give
  it a `sub rsp` and make it a routine without a frame pointer, whose
  parameters ARE read since 0.9.4 (`FramelessTwo` in `BreakpointSample` calls
  `NoteValue` for that reason; before 0.9.4 such a parameter read a constant
  wrong value out of the caller's frame).
- **An evaluated integer is rendered `3  (0x3)`**, the decimal value, two
  spaces, the hexadecimal one in parentheses. A test that compares the value
  of an `Evaluate` with `'3'` fails on a correct answer; cut at the two
  spaces first (`ValueIn` in `BreakpointPlacementTests.pas`), or compare with
  `StartsWith('3 ')` as `CodePatchTests.pas` does.
- **A breakpoint on the line a thread stands on does not stop that pass.** The
  thread resumes from the address (the re-arm is armed, no hit is reported).
  A test that picks "the site whose line ran the fewest times" picked the
  main block's first line, which the thread stands on at the entry stop, and
  waited for a stop that never came. Pick a line that runs at least twice.
- **An evaluation runs the program's code, side effects included.**
  Evaluating `Fib(6)` in `CountingSample` called `Tick` and changed the digest
  the test compared. Evaluate a routine that changes nothing (`Twice`).
- **A breakpoint's re-arm single step is the first instruction of the step:
  judge its landing.** The single step that puts the byte back also runs the
  instruction under it, so for a step that starts on a breakpoint it IS the
  step's first single step. It used to be passed over -- a step into simply set
  the trap flag again -- and a step into from a line of one instruction skipped
  the next line (or, before a longer line, stopped one instruction into it, on
  the right line from the wrong address), while on x86 a step into from a line
  that starts with a call came out one call level too deep (the callee's first
  instruction, a call in a routine without a frame, ran unjudged). The re-arm
  branch now only re-plants and drops a `StepOffOnly` trap; everything else
  goes through the ordinary single-step judgement. A step mode that never
  single-steps -- a step out, a step over by return address, an instruction
  step over a call -- continues instead: its landing is its one-shot
  (`StepLandingTests.pas`). A step over by return address used to hand that
  single step to `HandleSmOverStep`, which judged it with the function and
  stack pointer of an earlier step and stopped one instruction into the system
  DLL.
- **Check a landing's ADDRESS, not only its line.** The old re-arm defect
  reported the right line from the middle of it whenever a line of one
  instruction was followed by a longer one, and a test that compared lines
  passed on it. `StepLandingTests` checks that every landing is at the start
  of a line record.
- **A counting probe's trampoline needs no rule of its own for a step.**
  Stepping on through it is what judging its addresses would do: a copied
  instruction past the site's stands for an address inside the span, and a
  span has no line start strictly inside it. The rule that used to leave the
  first landing after a trampoline unjudged (`LandingOfARearmThroughATrampoline`)
  existed only to reproduce the old defect; kept on top of the fix, a probed
  step lands one line further than the plain one.
- **A statement behind a `raise` in the same routine is not compiled.** The
  compiler knows a `raise` does not return and says so only with a hint about
  an unused assignment (H2077). A fixture that has to notice a `raise` that
  DID return (an exception a debugger dismissed) must raise from a routine of
  its own and check behind the call (`RaiseOnce` in `ProfilerSample`).
- **An instruction resumed from its second byte can run without a trace.**
  `mov eax, [rip+d32]` (`8B 05 ..`) decodes from its second byte as
  `add eax, imm32`, the same length: the program carries on with a wrong
  value, ends normally, and every stop count is right. A test of the
  breakpoint hit path needs the program to COMPUTE something the instruction
  under the breakpoint contributes to, and to compare it with an undisturbed
  run (`GSink` in `BreakpointSample`).
- **A decode that starts AT an address does not prove the address is an
  instruction boundary.** x86 decoding falls back into step within a few
  instructions, so "the decode reaches the next known boundary" passes for an
  address in the middle of an instruction. Prove it from the other side: a
  decode from an earlier proven boundary must arrive exactly there.
- **`StackWalk64` with no read routine reads the target about 43 times per
  frame**, four or five bytes at a time: a millisecond for thirty frames on
  x64, five on x86 where the engine walked twice. Fine at a stop, ruinous in
  anything periodic. A read routine with a page cache makes it ten times
  cheaper. (Since 0.9.4 the x86 call stack asks `StackWalk64` only when its
  own walk stops short of the thread's start.)
- **Suspending and resuming a thread advances its cycle counter** by a few
  microseconds' worth. "The counter did not move, so the thread did not run"
  needs a threshold.
- **Never write a `jmp` at a return address on x64, nor over an epilogue that
  starts at one.** The system unwinder reads it as a tail call and an
  exception raised below reaches no handler at all: no crash in our code, just
  a second-chance event that looks like the program's own bug. A `$CC` or a
  `call` there is safe. `EH_FORMAT_NOTES.md`, "what the system unwinder reads
  at a return address".
- **Anything keyed by address must be purged at `UNLOAD_DLL`, even when the
  program never unloads anything.** The loader maps a colliding fixed-base
  image, unmaps it and maps it again at the SAME address before its entry
  point runs, and maps some system DLLs twice in passing. A table that still
  holds the first mapping's entries reports bytes as planted that are not
  there; the first version of `LoaderTimingProbe` lost its entry-point
  breakpoint exactly so.
- **A 32-bit fixture must not be named after an installer.** Without a
  manifest, a 32-bit executable whose name contains `patch`, `setup`,
  `install` or `update` fails `CreateProcess` with error 740 (elevation
  required): Windows' installer detection. The 64-bit build of the same source
  starts normally, so it looks like a bitness defect of the tool that launches
  it.

## Diagnosing a report

- **Read `%TEMP%\dap_adapter.log` FIRST.** It is append-only and survives the
  session; three defects were diagnosed from it without re-running anything.
- **A parameter missing on x64, or a local shown as an argument: ask the
  binary before guessing.** `DevTools\LocalsLookupProbe <exe-or-bpl> <Routine>`
  on the field binary showed in one call that dcc64 had written no record for
  the parameter at all -- because the routine never reads it, not because of
  the property named like it (the report's guess, which a fixture built around
  the name clash could only fail to reproduce). A fixture must copy the
  routine's USE of its parameters, not its names.
- **PowerShell may drop an empty `""` argument to a native program**, and every
  later argument then shifts one place left without a word.
  `McpStdioProbe <server> <program> "" delphi 5000` ran with `delphi` as the
  debuggee's arguments, `5000` as the exception filters (none recognised) and
  the default timeout: a debugger that "ignored" a Delphi exception it had never
  been told to stop on. Give a tool a placeholder it understands (`-` for
  McpStdioProbe) instead of an empty string.
- **"It stopped at the same place again" is not a diagnosis until the RETURN
  ADDRESS says so.** Two stops can share thread, RIP and RSP: one routine
  called from two sites of the same frame. Compare frame 1's IP against the
  call sites in the line table before concluding that execution re-trapped.
  A stale frames cache made a correct second-call stop look like a re-trap,
  and a day went to hunting a resume defect that did not exist.
- **A debuggee file locked RIGHT at the end of a session is not yet a leak.**
  The kernel releases an exited process's image section a moment after its
  last debug event. Poll for a second or so before hunting a holder. When a
  lock does persist, `DevTools\SessionEndLockProbe` lists the views and handles
  this process holds on the files. It can also show that nothing in the
  process holds them any more, which proves the lock is kernel teardown.
  handle.exe prints a handle to an exited process as `<Non-existent Process>`,
  not by name.
- **When a step hangs, first distinguish**: the process RUNS but never stops (a
  breakpoint planted at the wrong address — grep the log for `PlantStepBp`) versus
  everything FREEZES (main-thread deadlock, see the MCP findings).
- **To find WHICH provider produced a bad symbol name, ask each directly**:
  `DevTools\Td32AliasProbe -rvaname <rva> <bpl>`, and `-proc <name>` to dump a
  routine's locals with raw TypeIds.
- **Field cases that need a human to trigger the stop**:
  `DevTools\LiveSessionProbe.exe <host.exe> <srcdir> file:line,... -seconds N
  -eval <expr>` keeps the session alive and reports breakpoint verification
  transitions.
- **x86 frame-1-and-up walk investigation**: `DevTools\Wow64StackProbe.exe
  <32-bit exe> -rva <hex RVA> [-step|-nopatch]`.
- **Reusable probes belong in `DevTools\`** as argv-driven tools with no hardcoded
  target. One-off scratch probes must not be cited by the docs — the probes and
  scripts referenced by the old journal lived in a volatile scratchpad and are
  GONE. Re-derive with DevTools rather than hunting for them.
- **Do not read or resurrect out-of-tree copies of `WinDebuggerBase.pas` /
  `DebugInfoSet.pas`.** The repo copies are authoritative; stale forks were deleted
  for exactly this reason.
- **Per-phase TD32/RSM load timing is no longer reproducible**: the env-gated
  `TD32_TIME` / `RSM_TIME` instrumentation was temporary and has been removed from
  the shipped readers. New timing work needs fresh instrumentation or
  `PrebuildIdx`.

## Real targets

- **Never run `hydra_2\Win32\Debug\Hydra2.exe` unattended** — it is a real ERP
  client and may hit a production database. Use the 497 MB `Hydra2SingleEXE.exe`
  for static validation.
- Reaching Hydra2 post-logon unattended needs the auto-logon command line
  `u=dev p=dev d=lxoracle` via `-targetargs`; otherwise it exits 0 at logon, which
  is not a debugger fault.
- **Running `DevTools\PrebuildIdx` next to a live debug session is the way to hit
  the sidecar write-contention path.** Use it to exercise that code deliberately,
  not as a background convenience.
- **A path from a launch configuration may contain `/`.** The generated ones write
  `${workspaceFolder}/Win64/Debug/App.exe`, so after substitution the path is half
  `\`, half `/`. Windows opens it, but `ExtractFileName` does not split on `/`: the
  main module of Hydra2 showed as `hydra_2/win64/debug/hydra2.exe`. `TDebugSession`
  normalizes the program, `.map` and `.rsm` paths at `Launch` / `Attach`; code that
  derives a name from a RAW configuration path has to do the same.

## The MCP server and the user's VS Code settings

- **The MCP server never reads the user's VS Code run-control settings — no
  exception rule files, no exception filters, no step isolation from a
  launch.json.** `<Project>.ExceptionSettings*.json` and the machine-wide
  `exceptionRules.json` are what the human wants while debugging by hand; what an
  agent asks of the debugger is a different thing, and several agent sessions may
  debug in parallel with different needs. An MCP session's settings live in the
  session and arrive through tools: inline JSON, or a file the agent names
  (read once by that call). This is an explicit project decision, not a gap to
  fill: on 2026-11-09 a request to "load the project and machine-wide rule files
  as DAP does" was implemented that way and had to be reverted. Pinned by
  `ProjectRuleFiles_OfTheDdkProject_AreNotRead`,
  `ProjectRuleFiles_OfTheLaunchConfig_AreNotRead` and
  `MachineWideRuleFile_IsNotRead` (`McpE2ETests.pas`). Project KNOWLEDGE from a
  launch.json or DDK (program, symbols, sources, modules, arguments) is fine.

## The results store (SQLite)

- **Never switch the store to the WAL journal without trying the reference
  viewer on a CLOSED database.** The viewer's SQLite (FireDAC, `OpenMode=ReadOnly`)
  cannot open a WAL database whose `-shm` file is gone -- which it is as soon as
  the last writer closed it: "[FireDAC][Phys][SQLite] ERROR: disk I/O error".
  The same file switched to the rollback journal opens. `winsqlite3.dll` opens
  either. The reference profiler's own databases are rollback-journal too, its
  `PRAGMA journal_mode = WAL` notwithstanding: the script runs inside a
  transaction, where SQLite ignores that pragma (header bytes 18/19 of a real
  session file are 1/1). Measured 2026-11-27; `ProfileStore.CreateNew` sets
  `journal_mode = DELETE` on purpose.
- **A concurrency test whose writers touch different rows proves nothing about
  the lock.** `TwoProcessesAppendingToOneSession_LoseNothing` passed with the
  write lock removed, because in the same run the two writers hit disjoint
  records and a read-modify-write could not lose anything; once both update the
  same rows the same negative control loses thousands of hits. And without a
  pause between runs the writer that holds the lock takes it again before the
  other one's busy handler wakes up: the two take turns in long stretches (the
  run order switched process twice in 24 runs), which is not the interleaving
  the test claims. Make concurrent writers share rows, assert that they
  interleaved, and run the control.
- **A function that returns a `reference to function` type is assigned, not
  called, by `X := F;`** when `X` has that type: `E2010 Incompatible types:
  'TCodeMapPathResolver' and 'Procedure'`. Write `X := F();`.

## Coverage collections and the MCP front end

- **`TThreadedQueue<T>.PopItem` never answers `wrAbandoned`.** On a queue that
  was shut down and is empty it answers `wrSignaled` with NO item
  (`System.Generics.Collections`). The MCP server's main loop waited for
  `wrAbandoned` to learn that its input had ended, took the empty item for a
  message, and turned without a pause for as long as the process lived: a
  server whose client had gone kept a core busy and its debuggee alive, and
  never finished a collection. Test for the nil item
  (`ServerAtEndOfInput_EndsByItself_AndFinishesTheCollection`).
- **`TJSONNumber` is a `TJSONString`.** `Value is TJSONString` is True for `7`,
  and `.Value` is `'7'`: an array "of strings" checked that way accepts
  numbers, and a number passed for a scope entry became a unit called `7`.
  Test `(Value is TJSONString) and not (Value is TJSONNumber)`
  (`McpProfilerTools.IsJsonText`).
- **`Format('%.1f')` writes the machine's decimal separator.** On the
  development machine that is a comma (`9,6 ms` in the adapter log). Text an
  agent or a test reads is formatted with `TFormatSettings.Invariant`
  (`CoverageReport.pas`); a test that pins `90.3%` passes here only because of
  it.
- **A module name is not a mapping.** The loader maps an image a second time
  in passing, and the unload of one mapping can arrive after the load of the
  next: `rtl290.bpl`, at a launch of an executable built with runtime
  packages, was listed twice, and a lookup by name answered with the mapping
  that was gone. Anything that follows a module through its load events takes
  the base from the event; a lookup by name alone takes the mapping loaded
  LAST. It does not happen on every run, so a test that passes proves nothing
  about it.
- **An attach over MCP stops; an attach through `TDebugSession` does not unless
  asked.** The break that ends an attach (Windows raises it on a thread of its
  own, once every thread and module has been reported) is consumed by the
  engine and the program runs on -- which is what the DAP adapter relies on --
  unless `TAttachOptions.StopAfterAttach` is set, as the MCP server sets it:
  then it is a stop with reason `srAttach`, on the program's main thread, and
  the attach tools answer with it in 60 to 100 ms. Until 2026-11-28 the MCP tools
  answered `{"state":"running"}` when their 30 s wait ran out (30 047 ms). A
  test written for that -- one that counted on the fixture's first raise being
  the stop the attach answers with -- now gets the attach stop first, with the
  program still in its wait for the debugger: continue from there. On a WOW64
  target the break is the native one (`$80000003`, in the 64-bit `ntdll`);
  no second, 32-bit break follows it at an attach, unlike at a launch.
- **A probe hit during a pause is neither armed nor a hit.** A paused
  collection parks it (`cpsParked`): the byte is the program's, nothing is
  recorded, and it goes back at the resume. Anything that lists "the probes of
  a module" has to add the parked ones (`ICodePatchTarget.ParkedProbes`): a
  32-bit module registered again while one probe was parked came out with 624
  lines instead of 625, in one run of a negative control and not in the others.
- **The entry stop fires the entry line's probe.** The one-shot of the entry
  stop and the probe of the program's first line share an address, and a hit
  belongs to both. A collection armed with the launch has 1 hit at the entry
  stop (0 when it started paused, and then one parked probe): a test that
  expects "nothing recorded yet" there has to take the count first.
- **On a 32-bit build a unit's final `end.` can be a line of the next
  routine.** dcc32 gives it a line record at the first byte of whatever comes
  next in the image; when that is a routine the record is confirmed and
  probed, and reads as run when that routine ran (`CoverageAccumOnlyB.pas`
  line 20 was a line of `CoverageAccumB.SleepMs`). A unit then has one line
  more by unit than by file, and the same file can have another line count in
  another executable. Count by FILE when a test needs exact numbers.
- **A test that runs once per bitness shares its sessions root between the
  two.** "One session, newest first" was true for the 64-bit pass and false
  for the 32-bit one that followed. Compare with what was there before the
  step, not with a constant.
- **One waiting call at a time, in a test too.** `TMcpTestClient.Call` waits
  for its own answer, so a test never has two; to have one pending, send it
  with `SendTool` and read it later with `ReadToolText`. A wait-class call
  made meanwhile is refused, and the test reads the refusal, not a snapshot.
- **`rtl290.bpl` has a `.map`.** The RAD Studio `bin` / `bin64` directories
  hold a MAP beside every Embarcadero package (publics, no line numbers). A
  session that asks about every module — a coverage collection under its
  default scope — loads and indexes each of them: `rtl290.map` alone turned a
  230 ms launch into a 530 ms one, and until its index is ready the module
  reads `waiting` and `pending` is not 0.
- **A line can read `2+` after one run.** The store adds one per RECORD that
  ran, and a `while` or `for` line has two records (the entry and the back
  edge). A test that expects `1+` of a loop header fails on a program that is
  right; compare "ran or not", or pick a plain statement.
- **Wait for `pending: 0` before a run whose first lines matter.** On a 32-bit
  target the body of an anonymous method gets its probe only when the MAP that
  names it is indexed; armed with the launch, the executable is `partial` for
  the first milliseconds. A test that compares line for line polls
  `profile_status` first (`CovWaitUntilArmed`).
- **An executable that requires a package statically is built with `-LU`, and
  the package's `.dcp` must be on the unit path.** `CoverageStartSample` is
  built with `-LUrtl;CoverageStartPkg -U.\Win64\Debug`, the package before it
  with `-LE` / `-LN` naming the same directory. A package build whose output
  directories do not exist fails with F2039 and still leaves `.bpl`, `.dcp`,
  `.map`, `.rsm` and `.drc` files in the SOURCE directory, where the other
  bitness then finds the wrong `.dcp` (E2213 "Bad packaged unit format").
  Delete them before building again.

## Sampling

- **At a module's unload event the module is already gone.** Windows reports
  `UNLOAD_DLL_DEBUG_EVENT` after the image is unmapped: the session's code map
  of it answers "no module with a readable image is loaded at that address"
  and its export table cannot be read. A sampler that named a package's frames
  "just before it goes" (`ModuleUnloading`) named none of them: a package
  loaded for 150 ms is unloaded before its code map is ready, and then it is
  too late. Whatever must be read of a module is read while it is mapped, or
  from its file (`ProfileReference.CodeMapOfFile`). Cost a run of the package
  test on both bitnesses.

## Routine timing

- **After the exit event is continued, the process memory is gone.**
  `HandleExitProcess` continues `EXIT_PROCESS_DEBUG_EVENT` BEFORE it tells the
  session (`FOnExited`), so a collector that reads the target in
  `ProcessExited` reads nothing: the first timing collection wrote "0 calls"
  for a run that had made 737. Whatever must be read at the end is read in the
  engine before the continue (`FCounting.ProcessGone`, `KeepTimingArena`) and
  served from the copy afterwards.
- **A module the debugger's own call loaded is the session's only after the
  next turns of the loop.** Its load event is seen inside the call and
  delivered later (`DeliverModuleEventsSeenInCalls`), so an address
  breakpoint set in the timing runtime right after the stop that loaded it is
  refused as "in no loaded module". Pump a few turns while stopped first.
- **A DevTools probe's default source root is the executable's directory**, and
  a fixture's sources are one level up: a timing collection there times
  nothing (every routine out of scope) and the run looks like a runtime that
  records nothing. Pass the source root (`TimingCost -src`).
- **The scope keeps records outside every routine apart.** `TModuleScope.Lines`
  is False for a line record no routine of the code map holds (an x64
  anonymous-method body); such a record in scope is in `OutsideRoutines`.
  Selecting the bodies by `Lines` selected none, silently (one run).
- **A code map is not yours past a call that makes sure of the whole map.**
  `TimingPlans`, `UnmappedTimingPlans` and every analysis call that needs the
  whole map rebuild it when better debug information has arrived, freeing the
  one in hand; indexes into it then belong to another map. Reading it after
  them raised `ERangeError` in two of six filtered runs. Ask `TryGetCodeMap`
  again and compare `Serial` (read BEFORE the call), or keep RVAs, not
  indexes. Never compare the object: the rebuilt map can sit at the freed one's
  address. `TimingProfiler.PlanModule` did, and kept raising `ERangeError` at
  its first read of the map now and then for a month -- a load-sensitive
  `DetachWithTheRuntimeLoaded`, a `TimingCost -run` series ending without a
  figure -- until `RUNTESTS_TRACE_CHECKS=1` named the line.
- **A caller's frame is named by its call's line; a frame that STANDS at a
  return address, by the line that follows.** When the call is the whole line
  (`ThunkTwice;`), the return address is the first instruction of the next
  line: `ThunkSpin` as ThunkTwice's caller reads line N, while a thread stopped
  in the x86 return thunk (frame 0 mapped to that return address) reads N + 1.
  A test that compared both with N failed on a right answer (one run).
- **A DevTools probe copied out of the repository times nothing.** It finds the
  timing runtime by walking up to `ProfilerRuntime\` and Zydis beside itself:
  the `HEAD` copy of `TimingCost.exe` kept in `__ClaudeTools` loaded the
  runtime (through `DELPHI_PROFRT_DIR`) and reported "routines timed 0" until
  `Zydis.dll` was put beside it. Check "routines timed" before reading a
  before/after figure.
- **A launch terminated before its first debug event leaves its events to the
  next session on the thread.** Debug events belong to the thread that created
  the process, and every session of the runner is on the same one: a test that
  launched and at once called `Terminate` made the next three sessions read
  "the program ended" with nothing recorded, each one taking the previous
  process's exit. Run a launch to its end (or at least to its first stop)
  before ending it.
- **A data breakpoint on a stack variable stops once more after its frame has
  ended.** A `ret` is no event, so the watchpoint is retired at the next stop,
  which can be the first write to the reused stack. The description says `STALE:`.
  A test that lists the stops skips that one, and it looks like a lifetime bug
  when it does not.
- **`TRsmFileReader` given a file that does not exist never returns** from
  `WaitForIndex`. A probe checks `FileExists` first.

## Already evaluated and rejected — do not re-walk

- Container-aware `ParseUserTypeTable`; pointer-cursor sidecar decoder;
  hand-written sidecar encoder / buffer pre-sizing; moving `SaveProcIndexToSidecar`
  after `FIndexReady`.
- A TD32 sidecar mirroring the RSM `.idx`: only 2.1-2.4x faster than a full TD32
  parse, and 2.6-3.8x LARGER than the section it replaces (105 MB for a 44 MB
  package).
- Moving `TD32FileReader.LoadFromFile` to a background thread: it would need
  `WaitForIndex` in ~20 consumers (missing one yields incomplete-data corruption),
  and the first `stackTrace` needs TD32 immediately, so the stall relocates rather
  than disappears.
- Turning `FindBreakpointByVA` into a VA->index hash map: it returns a LIST INDEX
  used for mutation and `.Delete(idx)`, and every per-step one-shot delete shifts
  indices. Any O(1) lookup must key on identity, not position — not worth the risk
  below ~100 breakpoints.
- The prefetcher 30 s-timeout investigation ruled out: the dispatch thread waiting
  for the worker, per-module repost churn, locals re-parse storms, and publishing
  while the debuggee runs. Nothing was ever OBSERVED; the undone step is
  `DAP_LOG=1` + `RUNTESTS_ONLY=TDebuggerTestsBpl` in a loop, then the largest
  timestamp gap in the log.
