# Delphi exception-dispatch data

Where a Delphi binary records "this range of code is protected, and here is the
block that receives an exception raised inside it", on both bitnesses, and which
parts of it a debugger can read.

Everything here was **measured** against live debuggees with
`DevTools\ExcHandlerProbe.exe` (fixture `DevTools\Fixtures\ExcNestFixture.dpr`,
built for both bitnesses by `DevTools\build_exc_fixture.bat`). The probe's
`-plant` mode is what turns a decoded address into a fact: it plants an `INT3`
on every candidate, resumes with `DBG_EXCEPTION_NOT_HANDLED`, and reports which
one is actually reached.

This is the reference for `TWinDebugger.PlanExceptionStep` (x64) and
`TWin32Debugger.PlanExceptionStep` (x86); see
`DAP_DEBUGGER_ARCHITECTURE.md` → "Stepping at an exception stop" for what the
debugger does with it.

## The trap flag is not a stop mechanism here

At a first-chance exception stop, arming `EFLAGS.TF` and resuming with
`DBG_EXCEPTION_NOT_HANDLED` does **not** give you a single-step event to follow
the dispatch with. Measured, two runs each, the write to `EFLAGS` read back as
having taken in every case:

| target | exception | resume | next debug event |
|---|---|---|---|
| x64 | Delphi raise `$0EEDFADE` | deliver | **none** — ran through the finally and the except to exit |
| x64 | Delphi raise | swallow (control) | single step at the stop RIP + 5 |
| x64 | access violation | deliver | **none** |
| x86 WOW64 | Delphi raise | deliver | `STATUS_WX86_SINGLE_STEP` at `ntdll32!KiUserExceptionDispatcher+1` |
| x86 WOW64 | Delphi raise | swallow (control) | single step at the stop EIP + 4 |
| x86 WOW64 | access violation | deliver | **none** |

The `swallow` rows are the control: same stop, same thread, same arming code,
only the continue status differs — so the absence of a step with `deliver`
isolates the dispatch path rather than the arming.

Consequence: **"deliver the exception and watch where we land" does not exist as
a design.** A one-shot breakpoint planted at the handler block is the only
mechanism, which is why the block address has to be *derived* rather than
observed.

## x64 — the handler address is derivable exactly

The chain, all of it read out of the debuggee's own mapped image (never the file
on disk, so a relocated module is described correctly):

1. **`RUNTIME_FUNCTION`** for the frame's PC. `.pdata` is
   `DataDirectory[IMAGE_DIRECTORY_ENTRY_EXCEPTION]`, an address-ordered array of
   `{ BeginAddress, EndAddress, UnwindData }` DWORD RVAs — binary-searchable.
   The engine gets it from `SymFunctionTableAccess64` instead, which is the same
   table via dbghelp.
2. **`UNWIND_INFO`** at `ModuleBase + UnwindData`:
   `Version:3 | Flags:5` byte, `SizeOfProlog` byte, `CountOfCodes` byte,
   `FrameRegister:4 | FrameOffset:4` byte, then `((CountOfCodes + 1) and not 1) * 2`
   bytes of unwind codes — the array is padded to an EVEN number of 2-byte slots.
3. After the codes:
   - `UNW_FLAG_EHANDLER ($01)` or `UNW_FLAG_UHANDLER ($02)` → a DWORD
     **LanguageHandler RVA**, then that handler's own data;
   - `UNW_FLAG_CHAININFO ($04)` → a `RUNTIME_FUNCTION` to follow instead;
   - neither → **this routine cannot receive the exception**.
4. dcc64 emits `_DelphiExceptionHandler` as the language handler, and an
   MSVC-shaped **scope table** as its data:

   ```
   DWORD Count;
   Count x { DWORD BeginRva; DWORD EndRva; DWORD Handler; DWORD Target }
   ```

   Delphi overloads the third field:

   | `Handler` | construct | where the block is |
   |---|---|---|
   | `0` | `try .. finally` | `Target` is the finally funclet |
   | `1` | the handler the compiler wraps a `safecall` routine in | `Target` is a funclet too |
   | `2` | bare `except` (no `on` clause) | `Target` is the block, inside the body |
   | `> 2` | `except` with `on` clauses | `Handler` is the RVA of a **clause table**; `Target` is 0 |

   The clause table is `DWORD Count; Count x { DWORD ClassVmtRva; DWORD BlockRva }`,
   where each `BlockRva` is the address of that `on <Class> do` block.

   **A funclet is a function of its own**: it has a `RUNTIME_FUNCTION` entry
   whose `BeginAddress` is the `Target`, it lies inside the routine's debug
   range, and its `ret` goes back to whoever called it — the unwinder or the
   RTL — never to the routine's caller. A plain pass through a `try..finally`
   does not go through the funclet at all: the compiler emits the block's code a
   second time inline (measured on `AnalysisSample`: with a breakpoint on the
   funclet's first byte, `TryFinally` runs to its end without stopping there).
   Measured over all 185 674 scope entries of a 620 MB image (2026-11-27), with
   no exception in any row:

   | `Handler` | entries | `Target` is a `.pdata` function start | `Target` = the entry's `End` |
   |---|---|---|---|
   | `0` | 157 489 | always | never |
   | `1` | 289 | always | never |
   | `2` | 24 485 | never | always |
   | `> 2` | 3 411 | — (`Target` is 0) | — |

   The 289 with `Handler = 1` are all `safecall` methods (COM interface
   implementations: `TMSDOMNode.get_firstChild`, ADO). The funclet stores
   `$8000FFFF`, calls `SafeCallException` through the object's VMT when there
   is an object, loads the continuation address into `RAX` and returns.
   Consequences: a `ret` inside a funclet is not an exit of the routine; and a
   source line inside a `finally` has TWO line records, one in the body and one
   in the funclet, of which a debugger that plants one address per line misses
   the one an exception runs.

**Frame selection.** Verified on four routines: only the scope entry whose
`[Begin, End)` contains the frame's own PC can receive this exception. For
frames above 0 the "frame's own PC" is the **return address** — which is what
`StackWalk64` reports for those frames anyway.

**Measured examples** (`ExcNestFixture`, Win64, Delphi raise):

```
#4 Level2Finally    UNWIND_INFO flags=UHANDLER   scope[0] Begin=$2B7E0 End=$2B7EB
                    Handler=0  Target=$2B800  -> ExcNestFixture.dpr:63  (the finally)
#5 Level1Except     UNWIND_INFO flags=EHANDLER|UHANDLER
                    scope[0] Begin=$2B853 End=$2B865 Handler=$2B880 Target=0
                    clause[0] vmt=$1B238 block=$2B866 -> ExcNestFixture.dpr:84
#5 Level1BareExcept scope[0] Handler=$00000002 Target=$2B8C5 -> ExcNestFixture.dpr:95
#5 Level1TwoClauses clause[0] vmt=$1D230 block=$2B916 -> :108   (EAccessViolation)
                    clause[1] vmt=$1B238 block=$2B92B -> :110   (Exception)
```

### Where a handler block ENDS

The scope table names a block's first instruction and never its last. The end is
still exact, because dcc wraps every handler BODY in a compiler-generated
`try .. finally` -- that finally is what calls `System.@DoneExcept` -- and that
wrapper has a scope entry of its own. So:

> a handler block's extent is `[BlockRva, End)` of the **narrowest** scope entry
> of the same routine that covers `BlockRva + 1`.

The `+ 1` is what makes the bare form work: a bare `except`'s block address is
the previous entry's EXCLUSIVE `End`, so the block address itself is not inside
the wrapper, while the byte after it is.

Measured on `Debugme.dpr`'s main block (7 entries, abridged):

```
[0] Begin=$2FC09 End=$2FCCD Handler=$2FE30 Target=0      try body, clause table
      clause[0] vmt=$1D748 block=$2FCCE                  the `on E:` block
[1] Begin=$2FCCE End=$2FD6F Handler=0      Target=$2FE40 wrapper for that block
[2] Begin=$2FD70 End=$2FD90 Handler=2      Target=$2FD90 bare try; block = End
[3] Begin=$2FD91 End=$2FDF7 Handler=0      Target=$2FE50 wrapper for THAT block
```

so the `on E:` block is `[$2FCCE, $2FD6F)` and the bare one `[$2FD90, $2FDF7)` --
entries `[4]` and `[5]`, the routine-wide finally and except, cover both and lose
to the narrower ones.

If no entry covers `BlockRva + 1`, the end is NOT derivable and the caller must
decline. Widening to the end of the routine would keep a handler-scoped name
alive past its own block, which reads as a live variable and is a dangling one.

### A bare `except` keeps the object NOWHERE

The table above has no row for a bare `except .. end`, and that is the finding,
not an omission. Measured on both a program main block and an ordinary
procedure, the block's first instruction is a `nop`: `RAX` still holds the
exception object on entry and the compiler simply does not store it. There is no
slot to read and no name to read it under.

```
$2FD90  90                      nop                     ; Debugme.dpr:112   (main block)
$2B8C5  90                      nop                     ; ExcNestFixture.dpr:95 (procedure)
```

So for a bare handler the exception exists, for a debugger's purposes, only on
the RTL's own per-thread raise list -- `RaiseListPtr`, pushed by the handler
prologue and popped by `System.@DoneExcept`. `System.ExceptObject` returns
`RaiseListPtr^.ExceptObject` and is the only always-correct source: it is right
under nesting, and it goes empty exactly when the handler ends.

Reading `RaiseListPtr` directly is not an option -- it is a threadvar in
Delphi's own TLS block at an offset no symbol carries -- so it is reached by
CALLING `System.ExceptObject` in the target.

**Which copy of it.** A process can hold more than one RTL, and they do not
share a raise list: an exe that links the RTL statically has its own, while a
package that `requires rtl` uses the one in `rtl<version>.bpl`. Calling the
wrong copy reads an empty raise list and reports, with complete confidence, that
nothing is being handled -- measured on `TestHost.exe` + `TestSubject.bpl`,
where the host's static copy answers nil for an exception being handled inside
the package. The copy in the module the HANDLER is executing in is the right
one. When that module has none of its own -- the packaged case, and `rtl290.bpl`
ships without debug information -- the export directory still names it:

| bitness | export name in `rtl290.bpl` |
|---|---|
| x64 | `_ZN6System12ExceptObjectEv` |
| x86 | `@System@ExceptObject$qqrv` |

### The `on` alias, and where the compiler puts it

`on <X>: <Class> do` allocates X, and the block's FIRST instruction stores the
exception object (in `RAX`) into it. That instruction is how a debugger learns
which slot X is:

| first instruction of the block | where the alias lives |
|---|---|
| `48 89 45 xx` / `48 89 85 xx xx xx xx` (`mov [rbp+disp], rax`) | an ordinary stack local -- every symbol reader already lists it |
| `48 89 05 xx xx xx xx` (`mov [rip+disp32], rax`) | a module-level static at `BlockRva + 7 + disp32` |

The second row is not an optimisation artifact: it is what dcc emits for a
handler in a **program main block**, on both bitnesses. Measured, `Debugme.dpr`
line 102 -> `48 89 05 F3 52 01 00` -> RVA `$44FC8`, which TD32 carries as the
LDATA32 `_ZN7Debugme1EE`, sitting immediately after the program's own
`Debugme.data` and `Debugme.x` globals. `dcc32` does the same
(`@Testtarget@E`). The static has **no lexical scope in TD32 and no record in
the RSM main-block table at all**, so to every symbol reader the alias is a
program-wide global and not a local of the block -- which is why `evaluate E`
answered there long before `get_locals` listed it.

Consequence for a debugger: the alias of a main-block handler can only be
surfaced by locating the block first and reading the store, and it must be
withdrawn again at the block's end. Standing ON the block's first instruction is
also outside its lifetime -- the store has not retired, and the slot still holds
a pointer to the PREVIOUS exception, which was freed when its handler finished.

Two attribution details that look like bugs and are not:

- A clause block's first instruction is attributed to the **`on` line**
  (`:84`, `:110`), not to the statement inside the block.
- A bare `except`'s `Target` equals the scope entry's `End`, and the line table
  attributes that address to the **last line of the `try` body** (`:95`), not to
  the statement in the `except`. It is still the first instruction of the
  handler; only the line record is coarse.

## x86 — partial, and the negative half is load-bearing

There is no `.pdata` on a 32-bit target. The dispatch data is the `fs:[0]`
registration chain, walked innermost-first.

**Reaching it.** `Wow64GetThreadSelectorEntry` on the thread's own `FS`
selector, falling back to `TEB64 + $2000` (the fixed WOW64 layout) — *verified*,
not assumed, by reading `TEB32 + $18` (`Self`) back and requiring it to point at
itself. The `TEB64` comes from
`NtQueryInformationThread(ThreadBasicInformation)`, which must be passed
**exactly 48 bytes** (`ExitStatus` + pad 8, `TebBaseAddress` 8, `ClientId` 16,
`AffinityMask` 8, `Priority` + `BasePriority` 8); any other length returns
`STATUS_INFO_LENGTH_MISMATCH` and the fallback silently never works.

**The records.** `{ DWORD Next; DWORD Handler }`. A Delphi record's `Handler`
does not point at RTL code: it is an `E9 rel32` **stub inside the protected
routine**. The stub's jump target names the construct:

| stub jumps to | construct | table? |
|---|---|---|
| `@System@@HandleOnException` | `except` with `on` clauses | **yes**, at `stub + 5` |
| `@System@@HandleFinally` | `try .. finally` | **no** |
| `@System@@HandleAnyException` | bare `except` | **no** |

The clause table at `stub + 5` has the same shape as the x64 one but holds
**absolute VAs, not RVAs**: `DWORD Count; Count x { DWORD ClassVmtVA; DWORD BlockVA }`.

**Measured** (`ExcNestFixture`, Win32, Delphi raise, default arguments):

```
[0] record@$7FF868 Handler=$32E210 -> Level2Finally (:63)
    E9 63 84 FE FF  -> @System@@HandleFinally      no table
[1] record@$7FF880 Handler=$32E248 -> Level1Except (:82)
    E9 A3 82 FE FF  -> @System@@HandleOnException  clause[0] vmt=$324004 block=$32E259 -> :84
[2] record@$7FF8AC Handler=$316904 -> @System@@ExceptionHandler   (RTL, no source line)
[3..4] ntdll handlers
```

So for `@HandleFinally` and `@HandleAnyException` **the block address is not
derivable at all** — only the stub is. And a hit on the stub is the SEH **search
pass**: it fires before that frame is known to receive the exception and before
the block runs, unlike x64 where the block executes only if it really executes.
The stub's address does resolve to the `finally`/`except` line through the line
table, which makes stopping there *look* right; it names the wrong execution
phase. (As the nearest line, that is: measured later on a large image, a stub
is itself the start of a line record 8 times in 130 435.)

### The code around an x86 `try..finally` — shape, measured statically

`DevTools\LineSiteSurvey`, 2026-11-26. dcc32 ends every `finally` block,
written or implicit, the same way, and the block is not left by a `ret`:

```
$000D8819  68 35 88 4D 00         push 0x4D8835               ; the continuation
$000D881E  8D 45 F4               lea eax, [ebp-0x0C]         ; finally code starts
$000D8826  E8 ED 19 F3 FF         call ...
$000D882B  58                     pop eax
$000D882C  FF E0                  jmp eax                     ; leaves the block
$000D882E  E9 8D 0F F3 FF         jmp @HandleFinally          ; the stub
$000D8833  EB E9                  jmp 0x000D881E              ; stub + 5: back to the finally code
$000D8835  5B 8B E5 5D C3         pop ebx; mov esp,ebp; pop ebp; ret   ; the continuation
```

- `pop eax; jmp eax` is an indirect jump in about a fifth of all routines
  (123 008 in one large image, against 3 628 real jump tables). Anything that
  follows control flow through a routine has to know it and take the pushed
  continuation as the target.
- In this shape the bytes at `stub + 5` are a jump back to the block's first
  instruction, and `stub + 5` is exactly where `@HandleFinally` enters the
  routine (next section). So the block address IS derivable for
  `@HandleFinally` after all: it is the target of the jump at `stub + 5`.
  `PlanExceptionStep` does not use this yet.
- Stubs found through their `push imm32`, same image: `@HandleFinally`
  123 009, `@HandleAnyException` 3 831, `@HandleOnException` 3 306,
  `@HandleAutoException` 289. A `push imm32` of an address inside the routine
  is a string literal far more often than a stub (57 201 times).

### Where the RTL's x86 handlers enter the routine — read from the RTL source

`rtl\sys\System.pas`, Delphi 12 Athens (`STACK_BASED_EXCEPTIONS`, CPU386),
2026-11-27. The registration record's `Handler` field is what the RTL calls
`TExcFrame.desc`, a pointer to a `TExcDesc`:

```pascal
TExcDesc = packed record
  jmp: JmpInstruction;                       // the 5-byte stub: E9 rel32
  case Integer of
  0:      (instructions: array [0..0] of Byte);                       // stub + 5 is code
  1{...}: (cnt: Integer; excTab: array [0..0{cnt-1}] of TExcDescEntry); // stub + 5 is a table
end;
TExcDescEntry = record vTable: Pointer; handler: Pointer; end;
```

So `TExcDesc.instructions` and `TExcDesc.cnt` are both the address `stub + 5`,
and each handler says which of the two it is by what it does with it:

| handler | what it does at `stub + 5` | the code |
|---|---|---|
| `_HandleFinally` (and `_HandleFinallyInternal`) | **calls** it | `ADD ECX,TExcDesc.instructions` … `CALL ECX` |
| `_HandleAnyException` | **jumps** to it | `ADD EBX,TExcDesc.instructions` … `JMP EBX` |
| `_HandleAutoException` (safecall) | **jumps** to it | `LEA EDX,[EDX].TExcDesc.instructions` … `JMP EDX` |
| `_HandleOnException` | reads it as `cnt` + `excTab`, **jumps** to the matching clause | `JMP [EBX].TExcDescEntry.handler` |

Nothing else of the routine is entered by the RTL. Consequences:

- For a `try..finally` the compiler puts `jmp <finally code>` at `stub + 5`, and
  the RTL *calls* that jump. The finally code therefore ends the same way in
  both cases: `pop eax; jmp eax` pops the continuation the `try` pushed when the
  block is left normally, and the RTL's own return address when it was called
  during an unwind. That is why the block cannot end in a `ret` to the
  continuation, and why the shape is in a fifth of all routines.
- For a bare `except`, `stub + 5` IS the first instruction of the block.
- For `on` clauses, the 4 + 8 × count bytes at `stub + 5` are data, and the
  blocks are the `handler` fields.
- The complete set of addresses of a routine the exception machinery can enter
  is therefore: the stub itself (called by the system dispatcher in the search
  pass and again in the unwind pass), `stub + 5` when it is code, and the clause
  blocks. `DebuggerCore\RoutineAnalysis.pas` treats exactly these as handler
  entries.

Confirmed by planting, not only read: `RoutineAnalysisTests` runs
`AnalysisSample` (32-bit) with a breakpoint on every one of those addresses and
the processor stops on the stub (twice: search, unwind), then on `stub + 5` of a
`finally` an exception passes through, on the `on` block, and on `stub + 5` of a
bare `except`.

### An x86 return address replaced: the dispatch does not read it

Measured 2026-11-30 with routine timing (`DebuggerTests\TimingProfilerTests.pas`,
fixture `TimingSample -calls`, 32-bit): the timing runtime replaces the return
address of a routine whose exit takes no patch with the address of its own
thunk, at the routine's entry. `Raiser` (raises), `WithFinally`
(`try..finally` with an `Exit` in the try) and `Outer` run that way; an
exception raised in `Raiser` passes `PassThrough` and reaches the `except` of
`Catcher` 25 times in 25, and the program computes what it computes undebugged.
The x86 dispatch walks the `fs:[0]` chain and calls the handler stubs; nothing
in it reads a return address. Frames the exception unwound keep the thunk's
address in their (dead) slot; the runtime closes them as exception leaves at
the thread's next event. What does read return addresses -- a program's own
stack tracer, the debugger's x86 walker and step out -- sees the thunk. (Since
the Win32 remainder the debugger maps it back: `DAP_DEBUGGER_ARCHITECTURE.md`,
"The thunk in the debugger's stacks". A program's own tracer still sees it.)

The same with line probes in the frames (2026-11-30, `TimingSample -lines`,
32-bit, level line): `LineRaiser` and `LineCatcher` carry jump and retargeted
line sites, `LineWork` is timed through the thunk with its lines patched; the
15 raises reach `LineCatcher`'s `on` clause 15 times in 15 and the program's own
counters hold (exit code 0).

### An x86 `on` clause runs on the dispatcher's stack

`_HandleOnException` (table above) reaches the clause with `JMP
[EBX].TExcDescEntry.handler` after `RtlUnwind` and `MOV EBP,[EDI].TExcFrame.hEBP`
-- `ebp` is the frame's again, `esp` is not restored: the clause runs on the
stack of the system dispatcher, below every frame the exception left
(`KiUserExceptionDispatcher` -> `RtlDispatchException` -> the stub ->
`_HandleOnException`), until `_DoneExcept` at its end puts `esp` back. Measured
with line-level time: every pass through `LineCatcher`'s `on` line arrives with a
stack pointer below `LineRaiser`'s frame, so the runtime cannot tell that frame
gone and counts the pass outside its frame (`LinesOutsideFrame` 15 for 15
handled raises; 0 on x64, where the handler is a funclet the unwinder calls
after the frames are gone). Anything that reasons from `esp` inside an x86 `on`
clause -- a stack walk, an "is this frame still live" test -- sees the
dispatcher's frames between the clause and its routine's `ebp`.

## x64 — what the system unwinder reads at a return address

Measured 2026-11-27 with `DevTools\PatchFeasibilityProbe` on Windows 11 build
26300 (one build only). When an exception travels through a frame,
`RtlVirtualUnwind` reads the code at that frame's return address to decide
whether the frame is in its epilogue: an optional `add rsp` / `lea rsp`, any
number of `pop`, then a `ret` or a `jmp` that leaves the function.

- A relative `jmp` out of the function written at a return address, or over an
  epilogue that begins at one, is taken for a tail call. The exception then
  reaches **no handler at all** — not that routine's, not an outer one, not the
  RTL's last-chance handler — and comes back as a second-chance event. Same
  result with the raise two calls below and with no handler in the patched
  frame.
- A `$CC` or a `call` in the same place changes nothing: neither matches, and
  the unwind codes are used.
- dbghelp applies the same test when it walks: with such a `jmp` in place
  `StackWalk64` returned three frames, the last one garbage, instead of seven.
  It reads the code from the live process (through the read routine it is
  given), not from the image file, at every return address and byte by byte at
  the top frame's own address.
- Epilogues dcc64 emits: `lea rsp,[rbp+N]; pop rbp; ret` unoptimised;
  `lea rsp,[rbp+N]; pop ...; pop rbp; ret` when registers are saved;
  `add rsp,N; ret` for a frameless routine.
- dcc64 never leaves a call's return address on the boundary of a `try` range:
  it pads with a `nop`, inside the range after the last call of a `try` body
  and outside it before a `try` begins.

The published description of epilogues admits a `ret` or an indirect `jmp`
only; the relative `jmp` is the implementation's behaviour. A user breakpoint
has always been safe here because it is a `$CC`.

Measured again on 2026-11-29 with the engine's own counting probes
(`DebuggerTests\CountingProbeTests.pas`, fixture `CountingSample`, same
Windows build): with a counting probe on every line -- the call form at every
site in a window, retargeted calls, jumps elsewhere -- exceptions raised below
a call that is the last statement of a routine (its epilogue at the return
address) and of a line reach their handlers as in the plain run, and the
program's own `RtlCaptureStackBackTrace` (which unwinds with the same
epilogue test) returns the same frames, with every return address passing the
call-site test; with jumps allowed in the windows (rule 6 off) the same
program does not end as it ends alone. A `pushfq` payload on the way to the
callee of a retargeted call, or in front of displaced instructions, is not in
any frame's window: the unwinder never reads a trampoline, because no return
address is ever in one (calls are not displaced, and a retargeted call pushes
the address it always pushed).

## x64 — what a walker has to implement

Measured 2026-11-28 with `DebuggerCore\SampleWalk.pas` against dbghelp's
`StackWalk64` (`DebuggerTests\SampleWalkTests.pas`, `DevTools\SampleWalkCost`),
Windows 11 build 26300, one build only. The unwind below gave the same frames
as dbghelp at every one of 250 walks of the fixture's stops, 117 single-stepped
instructions and 60 000 random suspensions; each step of it is needed (taking
one away changes a walk the tests name).

For a frame at address `PC` with stack pointer `RSP`:

1. **The function entry** whose `[BeginAddress, EndAddress)` holds `PC`. None:
   a leaf, the return address is `[RSP]`. An entry whose `UnwindData` has bit 0
   set points at another entry instead of an `UNWIND_INFO`
   (`RUNTIME_FUNCTION_INDIRECT`; none found in any module looked at).
2. **The epilogue test**, on the code at `PC`, whatever the prologue offset:
   - optionally `48 83 C4 ib` / `48 81 C4 id` (`add rsp, imm`), or
     `48|49 8D 60+r ib` / `48|49 8D A0+r id` (`lea rsp, [reg + disp]`) when
     `reg` is the function's frame register;
   - any number of `58+r` or `4x 58+r` (`pop`);
   - optionally `F2`;
   - then `C3`, `C2 iw`, `F3 C3`, `FF 25` (`jmp [rip+d]`), `48 FF /4` (an
     indirect `jmp` with REX.W), or `EB` / `E9` whose target leaves the
     function: outside the entry's range and in no other fragment of the same
     function (fragments are tied together by chained unwind information), or
     the function's own first instruction when the entry is not chained.

   In an epilogue the rest of it is run: `RSP` adjusted, the registers popped,
   the return address taken from `[RSP]`. A return address that starts an
   epilogue (`call X; add rsp, N; ret`) is read as one too, with the same
   result the unwind codes give: 243 of the 1 370 frames of the fixture run.
3. **The unwind codes**, first to last (they are stored newest first), each
   skipped while `PC - BeginAddress` is below its `CodeOffset`:

   | code | effect | slots |
   |---|---|---|
   | 0 `UWOP_PUSH_NONVOL` | register `OpInfo` := `[RSP]`; `RSP += 8` | 1 |
   | 1 `UWOP_ALLOC_LARGE` | `RSP +=` next slot × 8 (`OpInfo` 0) or the next two slots as a DWORD (`OpInfo` 1) | 2 / 3 |
   | 2 `UWOP_ALLOC_SMALL` | `RSP += OpInfo × 8 + 8` | 1 |
   | 3 `UWOP_SET_FPREG` | `RSP :=` frame register − `FrameOffset × 16` | 1 |
   | 4 / 5 `UWOP_SAVE_NONVOL` / `_FAR` | register `OpInfo` := `[frame base + offset]`, the offset the next slot × 8 or the next two slots | 2 / 3 |
   | 6 / 7 | version 1: XMM saves (2 / 3 slots), nothing to do for a walk. Version 2: epilogue descriptors, no prologue instruction at all; taken as 1 / 2 slots, which the few version 2 frames met do not contradict (not otherwise verified) | |
   | 8 / 9 `UWOP_SAVE_XMM128` / `_FAR` | nothing to do | 2 / 3 |
   | 10 `UWOP_PUSH_MACHFRAME` | `RIP := [RSP + 8·OpInfo]`, `RSP := [RSP + 8·OpInfo + 24]`; no return address is popped afterwards | 1 |

   The "frame base" of the register saves is `RSP` as the frame found it, or
   the frame register − `FrameOffset × 16` when the function has one and the
   instruction that sets it has run.
4. **`UNW_FLAG_CHAININFO`**: after the codes (padded to an even count) comes a
   function entry; its codes are applied next, all of them, and so on.
5. Unless a machine frame was crossed, `RIP := [RSP]`, `RSP += 8`. A `RIP` of 0
   is the end of the stack.

Every non-volatile register is carried along, not only `RBP`: a frame further
up may use any of them as its frame register, and `UWOP_SAVE_NONVOL` is how it
comes back.

What the modules of a running process actually use (function-table entries,
`SampleWalkCost -survey`):

| module | entries | version 2 | chained | frame register | machine frame | `SAVE_NONVOL` |
|---|---|---|---|---|---|---|
| a dcc64 executable (`SampleWalkSample.exe`) | 6 957 | 0 | 0 | 3 087 | 0 | 0 |
| a dcc64 package (`TestSubject.bpl`) | 773 | 0 | 0 | 673 | 0 | 0 |
| `rtl290.bpl` | 41 053 | 0 | 0 | 21 609 | 0 | 0 |
| `ntdll.dll` | 5 668 | 105 | 1 673 | 16 | 4 | 2 922 |
| `kernelbase.dll` | 6 485 | 0 | 1 674 | 14 | 0 | 3 319 |
| `kernel32.dll` | 1 529 | 0 | 43 | 0 | 0 | 883 |
| `user32.dll` | 2 838 | 0 | 372 | 0 | 0 | 1 503 |
| `combase.dll` | 14 160 | 0 | 1 546 | 109 | 0 | 7 373 |

So dcc64 emits version 1 only, never chains, never saves a register with a
store, and uses a frame register in about half of its functions; everything
else on the list is the operating system's, and a stack that passes through it
needs all of it. The four machine frames of `ntdll` are what a stop inside an
x64 `finally` funclet has under it (`KiUserExceptionDispatcher`). Twelve frames
of the fixture run had version 2 information and came out as dbghelp's with
the epilogue found from the code, the descriptors ignored. No walked frame had
chained information: that rule is pinned on a made-up image only.

For an `asm` routine with `.NOFRAME` and `.PUSHNV RBX` / `.PUSHNV RSI`, dcc64
emits the pushes, the epilogue `pop rsi; pop rbx; ret` and the unwind codes
that go with them (`LeafPushing` in `SampleWalkSample`: the walks from inside
it agree with dbghelp, on the pops as well). A `PUSH` written by hand in such a
routine was not tried.

## x86 — what the code says about a frame

There is no table to read, but the code of a routine says the same things, and
`DebuggerCore\SampleWalk.pas` reads it (the mechanism is in
`DAP_DEBUGGER_ARCHITECTURE.md`, "Sampling walkers"). The facts it rests on,
measured 2026-11-28:

- **dcc32 gives a routine a frame only when it has something to address
  through EBP** -- locals, stack parameters, an exception frame -- with
  optimization off as well. `procedure RunLeaves; begin GSink := GSink +
  CallLeaves(GSink and 15); end;` has none. A saved-EBP link exists per FRAMED
  routine and holds the return address into that routine's caller, so for every
  routine without a frame on the stack the return address into ITS caller is
  in no link: with the bare chain a stop in `LeafPlain` < `CallLeaves` <
  `RunLeaves` < main block shows `LeafPlain`, `RunLeaves` and the operating
  system.
- **EBP is not always a frame pointer.** Sampled inside `SysGetMem` under
  `IntToStr`, EBP was 0 in 575 of 20 000 samples: a routine above uses it as a
  scratch register. The value to continue with is the one the code will pop.
- **The return address is where the code to the `ret` says**: counting pushes
  and pops forward from an address to the routine's `ret` names its slot, the
  operand of the `ret` says how far the caller's stack pointer is above it, and
  the last `pop ebp` (or none) says what EBP is afterwards. All paths of
  compiled code agree on these, so one path is enough.
- **A call moves ESP by what its callee's `ret` removes.** `SysGetMem` reaches
  its own `ret` past `push 0; call Sleep`, and `Sleep` returns with `ret 4`:
  taken as leaving ESP alone, the slot named is one word too low.
- **How often the code can be followed.** For the address after each direct
  call (`SampleWalkCost -paths`, an image read as a file):

  | image | addresses | to a `ret`, every call accounted for | past a call of unknown effect | to no `ret` |
  |---|---|---|---|---|
  | `SampleWalkSample.exe` | 13 857 | 92.4 % | 6.0 % | 1.6 % |
  | `TestTarget.exe` | 15 779 | 92.1 % | 5.7 % | 2.1 % |
  | `Hydra2SingleEXE.exe` (530 MB), every 6th of 2 060 990 | 343 499 | 95.6 % | 3.5 % | 0.9 % |

  A call "of unknown effect" is one through a register or an object. In a file
  the import slots are not bound, so a call through one counts as unknown as
  well; in a process it does not. 4 to 14 µs per address, once.
- **A thread waiting in the kernel stands in a stub without a frame.** At every
  stop of the fixture the idle worker threads have their program counter in
  `ntdll`, and the walk from the code shows one frame -- the caller of the
  stub, in `ntdll` too -- that the saved-EBP chain skips. Further down the
  system's own frames come out the same on both bitnesses: under the
  `EnumSystemLocales` callback there are two `kernelbase` frames between the
  callback and the routine that asked for it, on x86 as on x64.

## Two traps

- **Never decode a scope entry's `Handler` as a Delphi clause table without
  first checking that the language handler is `_DelphiExceptionHandler`.** Under
  MSVC's `__C_specific_handler` the same field is a **filter function** and the
  decode yields confident nonsense. Every `ntdll` / `kernelbase` frame in any run
  is one of these.
- **Never plant a breakpoint on a `Handler` field that IS a clause-table RVA.**
  The `$CC` overwrites the clause `Count` and derails dispatch. Only *decoded
  block addresses* are plantable. (This already contaminated one probe run.)
