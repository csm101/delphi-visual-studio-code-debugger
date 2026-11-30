# What works where

A per-configuration account of what this debugger can and cannot do, across two
axes the field actually varies along:

* **shape** — a monolithic executable built entirely with debug information, vs.
  an application that loads runtime packages at run time, some of which carry no
  debug information at all;
* **bitness** — Win64 (x64) vs. Win32 (WOW64 x86).

## How to read this

| mark | meaning |
|---|---|
| `yes` | measured working in this configuration |
| `yes*` | measured working, with a stated limit — the limit is named in the notes |
| `no` | measured NOT working (and, where it matters, refusing rather than answering wrongly) |
| `n/a` | the capability does not exist in this configuration |
| — | **not measured in this configuration.** Not a prediction, not an inference |

The last row of that table is the one that keeps this document worth reading. A
dash is never filled in by reasoning from the neighbouring column: the whole
point of the Win32 work was that behaviour which "obviously must be the same"
repeatedly was not. Where a cell is blank, nobody has run it.

Configurations:

| | mono | packages |
|---|---|---|
| **x64** | **A** — one exe, full debug info | **C** — host + runtime packages |
| **x86** | **B** — one exe, full debug info | **D** — host + runtime packages |

## Where the evidence comes from

| source | configuration | kind |
|---|---|---|
| `DebuggerTests.TDebuggerTests` (full DAP suite, `TestTarget.exe`) | A | fixture, every run |
| `DebuggerTests.TDebuggerTestsBpl` (the same suite against `TestHost.exe` + `TestSubject.bpl`) | C | fixture, every run |
| `DebugSessionTests.TWin32RunControlTests` (~54 tests; many run BOTH bitnesses in one test) | B, and one test in D | fixture, every run |
| `Win32_Bpl_BreakpointInPackage_FiresWithLocals` | D | fixture, every run |
| `McpE2ETests.TMcpCoverageTests` (coverage through the MCP server: `ProfilerSample.exe`, `CoverageStartSample.exe`, `TestHost.exe` + `TestSubject.bpl`), `CoverageCollectorTests` | A, B, C, D | fixture, every run |
| `SamplingTests`, `McpE2ETests.TMcpSamplingTests`, `StepDetachTests` (`SamplingSample.exe` + `SamplingPkg.bpl` loaded at run time) | A, B | fixture, every run |
| `TimingRuntimeTests`, `TimingProfilerTests`, `McpE2ETests.TMcpTimingTests` (`TimingSample.exe`, the timing runtime `DelphiProfRt64.dll` / `DelphiProfRt32.dll`) | A, B | fixture, every run |
| `McpE2ETests.TMcpAttachTests` (the attach stops), `McpE2ETests.TMcpCollectionLifecycleTests` (a run that outlasts its call, several programs in one session, the reference, pause / clear, archives, diff: `CoverageAccumA/B/App.exe`, `ProfilerSample.exe`) | A, B | fixture, every run |
| Hydra2 (real ERP client, multi-BPL) — 64-bit run 2026-07-17, 32-bit run 2026-08-03 | C, D | live, one-off |
| `AppContainer` (real 32-bit VCL application) | B | live, one-off |
| `Hydra2SingleEXE` (real single-exe build, 497 MB x86 / x64) | A, B | live (x64) + static analysis |
| `SampleAppSingleExe` (780 MB RSM) | A | live, one-off |

The fixture rows are the ones that stay true: they run on every build. The live
rows are single observations of a moving target and are cited as such.

The subject code of the A and C fixtures is compiled **once** into
`TestTarget\TestTargetCore.pas` and linked into both the exe and the BPL, so a
difference between those two columns is the debugger's, not the fixture's. The
same holds for B: `dcc32` builds the identical sources.

## Capability matrix

| capability | A mono/x64 | B mono/x86 | C pkgs/x64 | D pkgs/x86 |
|---|---|---|---|---|
| Launch, stop at a source breakpoint | yes | yes | yes | yes |
| Attach to a running process | yes | yes | — | — |
| Attach over MCP stops the program and answers at once | yes | yes | — | — |
| Deferred binding into a not-yet-loaded package | n/a | n/a | yes | yes |
| Call stack: names + source lines | yes | yes\* | yes | yes\* |
| Stack continues through the OS frames | yes | yes | yes | yes |
| Raw stack sweep (opt-in) | yes | yes | yes | yes |
| Locals and parameters | yes | yes\* | yes | yes\* |
| Nested procedure sees the parent scope | yes | yes | yes | — |
| Locals of the program's main `begin..end` | yes | yes\* | n/a | n/a |
| Object / record / dynamic-array expansion | yes | yes | yes | — |
| Expression evaluation (arithmetic, casts, `is`/`as`, intrinsics) | yes | yes | yes | — |
| Calling a method or property getter in the debuggee | yes | yes | yes | — |
| `setVariable` (primitives, floats, enums, sets, strings) | yes | yes | yes | — |
| Conditional breakpoints, hit counts, log points | yes | yes | yes | — |
| Exception stop names the class and the message | yes | yes | yes | — |
| `on E:` alias listed in Locals, inside a procedure | yes | — | yes | — |
| `on E:` alias listed in Locals, program main `begin..end` | yes | — | n/a | n/a |
| `$exception` for the whole life of a bare `except` | yes | no | yes | — |
| `$exception` in an expression / a breakpoint condition | yes | yes\* | yes | — |
| Step into / over / out | yes | yes | yes | — |
| Per-thread stepping (others frozen) | yes | — | — | — |
| Interface local labelled with its concrete class | yes | yes | yes | — |
| Reading a `threadvar` | no | no | no | no |
| Coverage (which lines ran), collection armed with the launch | yes | yes | yes | yes |
| Coverage, collection started on the live session (`profile_start`) | yes | yes | — | — |
| Coverage of code that runs before the main block | yes\* | yes\* | — | — |
| Coverage read while the program is stopped | — | — | yes | yes |
| Coverage of a package unloaded and loaded again | n/a | n/a | yes | yes |
| Coverage in an attached process | yes | — | — | — |
| Coverage of an anonymous method's body | yes | yes\* | — | — |
| Coverage of a run that outlasts its call (`profile_run`, `profile_wait`) | yes | yes | — | — |
| Coverage of several programs in one session (`appendTo`), also from two server processes | yes | yes | — | — |
| Coverage against a reference (`coverage_reference`, `reference`): the total is the project's | yes | yes\* | — | — |
| Coverage paused, resumed and cleared in the middle of a run | yes | yes | — | — |
| Coverage of two sessions compared (`coverage_diff`), archives, rename, delete | yes | — | — | — |
| Coverage counts: each line's count equal to the program's own counters (`CountingSample.exe`) | yes | yes | — | — |
| Coverage with `exactCounts`: the lines no cheap probe fits counted too (``-entered, copied and stepped in place) | yes | yes | — | — |
| Coverage counts paused, cleared, snapshot, appended, pass by pass | yes | yes | — | — |
| Sampling: routines in their ratio of work, CPU and wall samples per thread (`SamplingSample.exe`) | yes | yes | — | — |
| Sampling: no samples during a stop; started on the live session (`profile_start`) | yes | yes | — | — |
| Sampling: threads and a package that come and go, the package's frames named (`LoadPackage` at run time) | yes | yes | — | — |
| Sampling over counting probes: trampoline frames attributed to their sites | yes | yes | — | — |
| Sampling through the MCP server (`profile_hotspots`, `profile_tree`, `profile_callers`, `profile_callees`, `profile_threads`, `profile_annotate_source`) | yes | yes | — | — |
| Routine timing: calls equal to the program's own, exits by exception, recursion, a `try..finally` routine (`TimingSample.exe`) | yes | yes | — | — |
| Routine timing: total and self in their ratio of work; a thread that comes and goes | yes | yes | — | — |
| Routine timing: an evaluation on a thread stopped inside the runtime; a detach with the runtime loaded | yes | yes | — | — |
| Routine timing through the MCP server (`profile_timings`, `profile_tree`, `profile_report`) | yes | yes | — | — |
| Routine timing of a package loaded at run time | — | — | — | — |
| Routine timing of a routine without a frame that calls at once | yes | yes | — | — |
| Routine timing of an anonymous method's body | yes | no\* | — | — |
| Routine timing: a thread stopped inside the runtime shows the program's call stack | yes | yes | — | — |
| Routine timing through the return thunk: call stack, step out, step over and the sampler show the program's frames | n/a | yes\* | — | — |
| Line-level time (`level: "line"`): hits equal to the program's own, self and total in their ratio of work, exceptions, recursion | yes | yes\* | — | — |
| Line-level time through the MCP server (`profile_annotate_source`) | yes | yes | — | — |
| A detach while a step over runs (the trap flag taken back) | yes | yes | — | — |

Notes on the starred cells:

* **Call stack, x86.** There is no unwind data on a 32-bit target, so each
  frame is unwound from the code of its callee (0.9.4; before, the saved-EBP
  links lost the caller of every routine without a frame, and dcc32 gives a
  routine a frame only when it has locals or stack parameters). Proven on the
  mono fixtures against the source's call chain and the x64 build
  (`X86CallStackTests.pas`, `SampleWalkTests.pas`); in the package fixtures
  the stack is required to run from the package into the host and on to the
  thread's start; what it does on the stacks of a real application is an open
  question
  (`KNOWN_UNKNOWNS.md`, "Win32 targets"). Where neither the code nor a link
  leads on, the stack ends early; the raw stack sweep is for that case.
* **Locals, x86.** Supported for `-$O-` builds. `-$O+` omits the frame pointer
  routinely, and whether an optimised 32-bit build still carries anchorable
  offsets has **not been measured**.
* **Main-block locals, x86.** What is asserted is that they never carry an
  invented type. Full parity with x64 for that scope is not claimed.
* **Exception in scope, x86.** `no` for the bare-`except` case, and measured:
  locating a handler block needs its extent, a 32-bit binary has no `.pdata`, and
  nothing else in it states one. The debugger refuses with a reason naming the
  limitation rather than rendering an empty row
  (`Win32_BareHandlerException_RefusesWithAReason` asserts both halves against an
  x64 control at the same marker). The starred x86 cell on the expression row is
  the same fact seen from the other side: the NAME parses everywhere, and where
  the value cannot be justified the result carries the reason.
* **Coverage before the main block.** Measured on `CoverageStartSample.exe`, an
  executable built with runtime packages that statically requires a package
  and statically imports a DLL that is not a package. Unit `initialization`
  sections of the executable and of the package are seen by a collection
  started at the entry stop; the start-up of the DLL only by one armed with
  the launch — at the entry stop those lines read `0`
  (`StartupCode_IsSeenFromTheEntryStop_AndADllsStartUpOnlyFromTheLaunch`).
* **Coverage of an anonymous method, x86.** Its body gets a probe once the MAP
  that names it is indexed (`profile_status` says `partial` until then). A
  32-bit module without a MAP leaves it unmeasured: nothing in TD32 proves its
  entry. On x64 `.pdata` does, and the body is listed under
  `(outside routines)`.
* **Timing, x86 (the Win32 remainder of owner decision 9).** An anonymous
  method's body is not timed: only a MAP names its entry, and nothing in the
  code proves it (the body is reached through the closure's interface method
  table, data). A routine timed through the return thunk shows the runtime to
  the program's own stack tracer while its frame lives; the debugger maps it
  back (`X86_ACallStackThroughTheThunk_IsTheProgramsChain`,
  `X86_StepsOutOfARoutineTimedThroughTheThunk_LandInItsCaller`,
  `X86_TheSamplersWalkThroughTheThunk_IsTheProgramsFrames`,
  `X86_SamplingAfterATimingCollection_WalksThroughTheThunk`). At line level the
  lines of an `except` handler count passes without time (Delphi runs the
  handler on the exception dispatcher's stack), and the `end` of a routine
  timed through the thunk is passed by the thunk.
* **Coverage against a reference, x86.** The arithmetic holds on both
  bitnesses (`Reference_TheTotalGrowsByExactlyTheLinesOfTheUnitNoProgramLinks`
  counts by source file). What differs is one line per unit: dcc32 gives a
  unit's final `end.` a line record that can land on the first byte of the
  next routine, where it reads as a line of that routine.
* **Coverage, everywhere.** Stage 2 (increment 11): a line's count, exact where a
  counting probe fits it, `N+` (a lower bound) where none does unless
  `exactCounts`, by line, not by branch; without a reference the total is the lines
  the measured modules hold. The rows above say where it was run, not that the
  figures are complete: see `MCP_SERVER.md`, "Coverage: which lines ran", for
  what is not measured. The lifecycle rows are untested with runtime packages
  (C, D): the mechanism below them (module events, the store) is the one the
  package rows above exercise.
* **`threadvar`.** Not resolved on any configuration — but it refuses with a
  reason instead of answering. It used to read the PE headers and report `0` for
  a variable holding `$5A5A5A5A`, on both bitnesses, with nothing marking the
  answer as wrong.

Two things the raw sweep is not, worth restating wherever it appears: its hits
are POSITIONS on the stack, never callers — a call that has already returned
leaves its return address behind and no sweep can tell the difference — and on
x64 every hit comes back `proven:false`, because the call-site decoder that
proves a hit is x86-only. The sweep is most useful on x86 for exactly that
reason: x64 rarely needs it, since `.pdata` unwinds properly.

## The axis that actually decides most of it

"Monolithic vs. packages" is the wrong question about two thirds of the time.
The question that predicts behaviour is:

> **does the module whose code you are standing in carry debug information?**

A monolithic executable linked against a VCL built without debug info hits the
same wall as a package host, in the same place. The measured example, taken on a
live `TfrmMain` in a real application:

| expression | result | why |
|---|---|---|
| `Self.ClassName` | `'TfrmMain'` | virtual — address from the VMT |
| `Self.Caption` | `'Gestione Allestimenti…'` | virtual getter |
| `Self.Name` | `'frmMain'` | virtual getter |
| `Self.Width` | `1081` | field-backed, read directly |
| `Self.Owner` | `$21D9E8B0 (TComponent)` | field-backed |
| `Self.ComponentCount` | `<method invocation failed>` | **non-virtual getter, no symbol** |
| `Self.ControlCount` | `<method invocation failed>` | **non-virtual getter, no symbol** |

`TComponent.GetComponentCount` and `TWinControl.GetControlCount` are not
virtual, so invoking them requires a symbol, and that VCL was linked without
one. The failure is honest rather than wrong, and there is no fix short of
symbols for the VCL. It is recorded because "why does `Caption` work and
`ComponentCount` not" is otherwise a baffling report.

What a symbol-less module costs you, precisely:

| | with debug info | without |
|---|---|---|
| frame appears in the call stack | yes | yes — as an address |
| frame carries a name | yes | no |
| frame carries a source line | yes | no |
| breakpoint can be set in it | yes | no |
| its locals | yes | no |
| **fields of its objects** | yes | **yes** — expansion is RTTI-driven, not symbol-driven |
| **virtual methods callable** | yes | **yes** — the address comes from the VMT |
| non-virtual methods callable | yes | no |

The two bold rows are why a package host is far more usable than "some packages
have no symbols" suggests: object inspection keeps working across the boundary,
because it reads the Delphi RTTI in the running process rather than the debug
info on disk.

Which modules are in which state is not guesswork — `get_loaded_modules` (MCP)
reports every mapped image with `symbols` (`loaded` / `noSymbols` / `indexing`)
and `formats` (the formats that actually REGISTERED, not the ones that were
looked for), so an empty format list beside `noSymbols` means the binary carries
none, rather than a sidecar merely being absent.

## What the debug-info format changes, independently of shape and bitness

| fact | consequence |
|---|---|
| No `.map` next to the binary | A constructor's declared name is unavailable. `dcc32` mangles it as `@Unit@TClass@$bctr$qqrv` with the name component EMPTY; only the `$bctr` marker survives. With TD32 and no MAP, the stack shows the mangled form. Mapping `$bctr` onto `Create` is refused deliberately — a constructor may be declared with any name, and the guess would print something the source does not contain. |
| No `.map` next to the binary | Nested-procedure OUTER-scope variables were unreachable on x64 (measured on Hydra2, which ships no `.map`). x86 now resolves them from CodeView `pParent` instead. |
| `.rsm` older than the `.exe` | Ignored, with a message. A stale RSM describes a previous build and would silently mis-type variables. |
| `{$SCOPEDENUMS ON}` | The scoping is invisible in TD32 — the debug info records the members exactly as an unscoped enum. |
| Optimised RTL (`-$O+`) | No body locals for those routines, in any configuration. Standing in `TStringList.Find` and asking for `L` is not a debugger defect. |
| Only `.rsm` / `.dcp` / `.jdbg` for a module | Those map addresses but hold **no source-file index**, so `get_source_files` reports `listedBy: null` for that module — meaning *unknown*, not "this module has no source files". |

## Scale and cost

Measured on `Hydra2SingleEXE.rsm`, a 523 MB RSM from a real single-exe build
(configuration A), using the same `TRsmFile` path the adapter uses:

| | time | peak working set | sidecar |
|---|---|---|---|
| cold (no `.idx`) | 7.7 s | 692 MB | 36 MB written |
| warm (`.idx` present) | 0.06 s | — | reused |

The one-time cost is seconds, not minutes; later sessions pay a freshness check.
Peak working set is ~1.3× the file, which matters when several large containers
are indexed at once (`PrebuildIdx` defaults to 2 workers).

Not measured: adapter memory after an hour of stepping through a many-package
application, and the latency of an individual symbol resolution at a stop.
Nothing times those today.

## Deliberately not measured, and why

* **The 32-bit Hydra2 under a live debugging session beyond the recorded run.**
  It is a real ERP client that may connect to a production database; that is not
  a side effect to cause unattended. Static validation against the 497 MB
  single-exe build is used instead — which is what surfaced the AVX gap in
  `System.Move`.
* **Column D beyond breakpoints, locals and the stack.** The 32-bit package
  fixture exists and one test uses it. Extending the dual-bitness fixture to the
  rest of the D column is the single largest remaining gap in this table.
* **`-$O+` local variables on x86.** See above; unknown, not assumed absent.

## If you are choosing what to debug with this

* **A monolithic exe built with full debug info is the best-covered
  configuration**, on either bitness, and it is what most applications are.
* **A package host is a first-class case, not an edge case** — it is the shape
  the project was written for, and column C is measured on every build by the
  full suite running a second time.
* **Packages without debug info degrade gracefully rather than fail**: the stack
  still walks through them, object inspection still works through RTTI, and only
  names, lines, breakpoints and non-virtual calls are lost inside them.
* **x86 is real but younger.** Everything in column B is measured; column D is
  thin. If you are on 32-bit packages, expect to find things this table cannot
  yet answer for you — and please report them, because that is exactly how the
  x86 column got filled in.
