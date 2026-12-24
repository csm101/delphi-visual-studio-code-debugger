# Known Unknowns

Open questions, unresolved assumptions, and missing knowledge that block
or condition the work. Move resolved items out of this file into
whichever document now holds the answer (`RSM_*`, `DAP_DEBUGGER_*`,
`PROJECT_STATE.md`) — do not leave them here as historical record.

## Where does a call site find the TypeInfo of a returned dynamic array or managed record?

A synthetic call that returns a dynamic array, or a record with managed fields,
still leaks its result into the debuggee: strings, Variants and interfaces are
released when the debuggee resumes (`DAP_DEBUGGER_ARCHITECTURE.md`, "What a
synthetic call leaves behind"), these two are not. Their RTL finalizers,
`_DynArrayClear(var A; TypeInfo)` and `_FinalizeRecord(P; TypeInfo)`, need the
`PTypeInfo` of the exact type, and the evaluator has a type NAME (often
`^Element` for an array) and a TD32 type id, not a typeinfo address. A
property getter carries one (`TRttiPropInfo.PropTypeInfoAddr`); a plain method
or function call does not.

**What would settle it:** whether TD32 or the RSM records the address of a
type's compiler-generated typeinfo (a `TypeInfo(T)` symbol per type), or whether
it can be found through the RTTI of the declaring class. With it, both kinds
join `TCallResultKind`. Without it, a dynamic array of UNMANAGED elements could
still be released by hand (refcount at `-2 * PointerSize`, `FreeMem` of the
block when it reaches zero); elements that are themselves managed cannot.

## Is TD32 tag `$0036` really `RawByteString`, or the whole AnsiString family?

`TD32FileReader.pas` names tag `$0036` `RawByteString`. Its own comment says the
4-byte payload "references a runtime type-info record; it does NOT carry the
public type name", so the name is a CHOICE the reader makes for the whole
`tkLString` family.

Measured 2026-08 by `PrimitiveLocals_DisplayTheirValueAndDeclaredType`: a local
declared `AnsiString` is reported to the client as `RawByteString`, and because
`DelphiValueReaders.FormatStringByPointer` gives `RawByteString` the hex/ascii
dump reserved for it, that local renders as
`'ansi-content'  [61(a) 6E(n) 73(s) ...]` instead of plain decoded text. The
VALUE is right and the KIND is right (`TK_LSTRING`); only the name and therefore
the rendering are wrong for the common case.

`AnsiString` is overwhelmingly the more common declaration, so today the reader
labels the common case as the rare one. Renaming `$0036` to `AnsiString` would
simply move the mislabel onto real `RawByteString` locals unless the two can be
told apart.

**What would settle it:** a probe that compiles a unit declaring an `AnsiString`,
a `UTF8String` and a `RawByteString` local and dumps the TD32 type records for
all three. If they carry different tags (or a distinguishable payload, e.g. the
code page), the reader can name each correctly and the rendering follows. If
they are identical, the right answer is to name `$0036` `AnsiString` and accept
that `RawByteString` locals lose their hex view — the lesser error.

Until then the test accepts both names for that row and says why.

## Embedded TD32 (`.debug` PE section)

Single-file debug-info source. Format is Borland proprietary TD32
(magic `FB09`), not Microsoft CodeView. We implement a native reader
in `DebuggerCore/TD32FileReader.pas`; JCL's layout
descriptions are partly stale on Athens 36 (see code comments for
deltas). The reader is wired alongside MAP/RSM and currently runs as
the primary line + function provider.

Implemented:

- ISourceLineProvider — SOURCE_MODULE $127 line tables, segment-VA
  adjusted to image RVA via PE section table.
- IFunctionNameProvider — LPROC32/GPROC32 ($204/$205) + PUB32 ($203)
  records from ALIGN_SYMBOLS, with an Itanium-style demangler that
  matches MAP file naming conventions (drops unit prefix on 2-part
  names, keeps `TClass.Method` for 3-part, special-cases
  `initialization`/`finalization` to the owning unit name, demangles
  `C1/C2/C3` to `Create` and `D0/D1/D2` to `Destroy`).
- IGlobalSymbolProvider — GDATA32 ($202) records from both
  ALIGN_SYMBOLS and GLOBAL_SYMBOLS ($129, 32-byte header on Athens 36).
- ILocalSymbolProvider — BPREL32 ($200) records inside
  LPROC32/GPROC32 scopes. Gated by `ExposeLocals` (default off)
  because TD32 lacks rich type metadata; RSM stays primary.

Still open:

- **Full Itanium demangler**. Current demangler handles plain `_ZN`
  qualified names, `_ZZ` nested-proc scopes, and ctor/dtor `C1-3` /
  `D0-2`. Does NOT handle: template parameters, substitution
  references (`S_`, `S0_`), specific parameter encodings, return-type
  decoding. Adequate for current test surface.

- **REGISTER ($0002) RegId calibration on edge cases**. Decoder lives,
  TLocalSymbol / TLocalValue carry RegId, CollectLocalsForFrame reads
  values via Microsoft CV register codes ($11..$18 for 32-bit subregs,
  $148..$157 for the Win64 64-bit register file). Codes outside those
  ranges surface as `<register $%x>` (Borland may emit smaller codes
  $01..$08 for 8-byte registers in some contexts; needs verification
  against isolated register-allocated locals). 8-bit / 16-bit subreg
  codes are not yet mapped. Float / SIMD registers (XMM0..XMM15) are
  out of scope for the current TLocalValue UInt64 RawValue.

  (Resolved and documented in `TD32_FORMAT_NOTES.md`:
  container layout, NAMES, TYPES / GLOBAL_TYPES, top-level leaf
  kinds LF_CLASS / LF_STRUCTURE / LF_UNION / LF_ENUM / LF_POINTER /
  LF_ARRAY / LF_PROCEDURE / LF_MFUNCTION / LF_MODIFIER /
  LF_VTSHAPE / LF_VFTPATH / LF_DERIVED, the Borland \$0030..\$003A
  Pascal extensions (passthrough decoded), FIELDLIST sub-records
  (LF_BCLASS / LF_MEMBER / LF_METHOD / LF_ENUMERATE / LF_STMEMBER /
  LF_NESTTYPE / LF_VFUNCTAB), the predefined primitive TypeIds
  below \$1000, the Borland `_ZTR` / `_ZTI` / `_ZTS` / `_ZTV` /
  `_ZTT` mangled-name prefixes, Itanium template arguments /
  substitution back-references / operator names, the
  `TypeId = \$1000 + recordIndex` encoding, the lfoNextDir
  directory chain walk, and the auxiliary symbol kinds
  COMPILE / REGISTER / UDT / SSEARCH / LDATA32 / THUNK32 plus the
  Borland-extension symbol kinds `$0020`, `$0024..$0027`, `$0230`.)

## Per-unit / per-binary type resolution

- **Dynamic-array bounds are not applied to an array reached indirectly** —
  bounds checking requires a POSITIVE identification that the value is a
  dynamic array, which comes from the declared type of a symbol
  (`TLocalSymbol.TypeKind`, resolved by the provider owning the type table).
  A value obtained by INDEXING, field access or a call carries no resolved
  kind, so `MDyn[0][9]` on a `TArray<TArray<Integer>>` reads past the inner
  array's end instead of refusing. Deliberately left unchecked rather than
  inferred from the memory at the pointer: TD32 spells the element `^Integer`,
  which a plain pointer also is, and a header-shaped read is not evidence of a
  header. Closing it means carrying the element / member type kind through
  indexing and field resolution the way locals already do.
  The related open-array hazard IS handled -- see `MayReadDynArrayHeader`: an
  open array only ever occurs as a parameter symbol, so a derived value can
  never be one, which is why `Length()` still answers for a property-reached
  array while refusing for an open-array parameter.

- **Closure-captured variables can vanish while the symbol index is cold** —
  measured 2026-08-02: the same test, same binary, listed `CapStr` and `CapInt`
  on some runs, only `CapStr` on others, and neither on one. Not a stale
  `$ActRec`: resolving the captured set needs that class's members from the
  symbol index, every interactive read waits only `INTERACTIVE_WAIT_BUDGET_MS`
  for it (the F14 hang guard), and on a cold index the lookup simply returns
  nothing. The WATCH path recovers because the frontend warms and retries on a
  miss; the LOCALS path has no equivalent, so the variables view can show a
  closure as having captured nothing.
  Mitigated, not fixed: `AppendClosureCapturedLocals` now emits a visible
  `<captured> = <symbols not ready -- refresh to retry>` row instead of an
  empty list, so the state is at least distinguishable from the truth. The
  real fix is a warm-up + retry on the locals path to match the watch path.

- **dcc32 emits generics UN-INSTANTIATED — FIELDS now recovered via RTTI, the
  PROPERTY node still wrong on Win32.** Largely closed 2026-08-02: runtime RTTI
  reports `FItems: TArray<System.Integer>` correctly on BOTH bitnesses now that
  the field-table header size is right (it is 2 + a pointer, and hardcoding 10
  shifted the whole walk on x86 into garbage). So the element type of a generic
  container is available again despite the static tables being
  un-instantiated. What remains wrong on Win32 is the PROPERTY node --
  `Items` -> `PExpectedMemoryLeaks`, `List` -> `TCloProc` -- and that is NOT an
  RTTI problem: `GetClassProperties` returns nothing on either bitness, so
  those names come from the static tables and are an instance of the RSM
  Win32 type-id mis-resolution described in the next entry. The original
  finding follows.
  measured 2026-08-01 on TestTarget's `GenList: TList<Integer>`.
  dcc64 emits a record per instantiation, `TList__1<Integer>`, whose `FItems`
  is correctly `^Integer`. dcc32 emits ONE shared record named `%TList__1`
  (methods appear as `%TList__1.GetList$qqrv`), and its `FItems` is typed
  `^TComponent` -- the element type of a DIFFERENT instantiation that was
  merged into the same name. The RSM side is no better: it answers `PWord`,
  `TCloProc`, `PExpectedMemoryLeaks` and `RunClosureSampler$ActRec` for
  `FItems` / `List` / `Items` / `PList`, which are coincidental hits in the
  user-type table (see the sibling entry on nested types below).
  Values are read correctly today because the pointer widths happen to agree;
  the risk is an expansion that trusts the element type and walks with the
  wrong stride.
  A recovery route exists and is NOT yet taken: runtime RTTI does know the
  instantiated name -- the same local already renders as
  `$33EF4E0 (TList<System.Integer>)` through the VMT -- so a class whose static
  name is a `%X__1` placeholder could prefer the runtime name, and its member
  element types could be derived from the instantiated RTTI rather than the
  shared static record.

- **RSM resolves a type id that does not belong to it, on Win32** — a type
  declared inside a routine is absent from the Win32 RSM module type map
  entirely (`TColor` is simply not there, where the Win64 RSM has it as
  `$0239`). The local's id `$00CA` then lands in the user-type table at index
  100 and yields `PPCharArray`: a confident wrong name from a coincidental hit
  in the wrong table -- the same failure mode already fixed for main-block
  locals. Harmless in practice today only because TD32 wins at runtime for
  these (see the nested-type demangler fix), so a binary carrying RSM without
  TD32 would show it. The fix needs a way to tell "this id belongs to that
  table" from "this index happens to exist".

- **A type's SIZE cannot be uses-scoped** — `TDebugInfoSet.GetTypeSize` is flat
  first-wins across providers, so when two used units declare the same type
  name the wrong width can win. `SizeOf(TDupRec)` answers 4 (unit A) where the
  frame's uses list makes unit B's 8 correct. The two formats each hold half of
  what a scoped lookup needs: RSM has the uses graph (and drives
  `TryResolveConstScoped` / `TryResolveClassVmtScoped`) but implements no
  `ITypeSizeProvider`; TD32 implements it but is flat, with no per-unit
  attribution to scope by. Closing this means adding sizes to the RSM provider
  or unit attribution to the TD32 one. Asserted by the TODO-RED test
  `Test_UsesScope_TypeSize_PicksUsedUnit`.
  Note this was invisible until `SizeOf` started reporting declared widths:
  the old pointer-size fallback returned 8 for every unrecognised name, which
  happened to equal the expected answer on a 64-bit target.

RSM TypeIds are **per-unit**, not global. A symbol's type must be resolved
against its OWNING unit's import list (`ResolveTypeIdInUnit` / `OwningUnitContext`
in `RsmFileReader.pas`), then the global map. This is now applied uniformly to
members, locals, unit/program globals and main-block locals. Each binary
(main exe + each BPL/DLL) has its OWN `TRsmFile`/`TTD32FileReader` with its own
unit tables, so resolution is per-binary correct.

Still open:

- **TD32 omits INLINE-VAR locals in constructor-nested procs (RESOLVED as a
  hard compiler limitation — RSM must stay).** In SampleApp — a large proprietary
  Delphi Win64 application on the maintainer's machine, not present in a fresh
  clone — `frmMainMdiU`
  `LoadMenu` (nested in `TfrmMainMdi.Create`, `var v := dbConn.DoSQLFmt(...)`)
  is a GPROC32 whose body is only a `$0230` record + END — zero BPREL32, so TD32
  has NO `v`. Decisively diagnosed (a one-off TD32 symbol probe on the -O- Win64\Debug build, so NOT
  an optimization artifact):
    * 99/99 normal `TfrmMainMdi` methods HAVE TD32 locals (TD32 is a
      complete locals source for ordinary procs -- not a parser gap).
    * `PosizionaForm`, ALSO nested in the same constructor but using a TRADITIONAL
      `var c,s,n` block, HAS TD32 locals (c/s/n).
    * `LoadMenu`, nested in the same constructor but using an INLINE `var v := ...`,
      has NONE; `v` is not under the constructor either.
  So the compiler emits no TD32 debug record for an inline var in a
  constructor-nested proc; RSM is the only source. `$0230` (4-byte payload) is too
  small to be the local. The data is genuinely absent from TD32 -- unrecoverable.
  CONCLUSION: **RSM cannot be dropped.** Doing so would lose these locals (and
  program-main-block inline vars, also TD32-absent) and regress the SampleApp `v`
  fix. RSM stays as the TD32 fallback; the two are complementary. Only pursue
  "drop RSM" if a future compiler emits these locals in TD32.

- **Multi-binary RSM by-name collision — CROSS-BINARY addressed.** `TRsmFile.
  GetLocalsForFunctionByRva` is still a stub (RSM has no RVA index), so RSM
  resolution falls back to by-name. The CROSS-BINARY case (two BPLs each with a
  same-named proc) is now handled: `TDebugInfoSet.AddProviderForModule` records
  each DLL/BPL provider's RVA range, and `GetLocalsForFunctionByRva` routes the
  by-name fallback to the provider(s) of the binary that OWNS InnerRva before the
  generic cross-provider merge (`DllModuleRvaRange` supplies the range from
  Module.Base/ImageSize). The CROSS-UNIT, SAME-BINARY case (two units in ONE
  binary with the same proc name, where TD32 lacks the proc) is now handled too:
  `IUnitScopedLocalProvider` / `TRsmFile.GetLocalsForFunctionInUnit` scopes the
  by-name lookup to the frame's source unit (resolved via `RvaToSourceLine`),
  gated by `NameCollidesAcrossUnits` (O(1) after a one-time lazy scan, so
  non-colliding names cost nothing). Wired into `GetLocalsForFunctionByRva`'s
  miss-path. No RVA index is needed -- the RSM section scan scopes by unit
  anchors, not RVA. See DAP_DEBUGGER_ARCHITECTURE.md "Cross-unit local
  disambiguation". The (TD32 by-RVA miss AND name collides) intersection is now
  reproduced deterministically in TestTarget: `SharedConflictProc` is declared in
  both TestTargetConflict1/2 as a CONSTRUCTOR-NESTED proc with an INLINE var --
  the exact shape TD32 emits no locals for (mirrors SampleApp LoadMenu; verified:
  `TTD32FileReader.GetLocalsForFunction('SharedConflictProc')` returns NONE while
  the RSM unit-scoped lookup returns the per-unit Marker). Covered end-to-end by
  the adapter integration tests `Test_CrossUnitNestedLocal_Unit1/2_PicksOwnMarker`
  (RED-proven: disabling the wiring breaks the unit-1 case) plus the RSM-method
  test `UnitScopedLocals_PicksRightUnitForCollidingProc`. Fully closed.

- **Cross-binary GLOBAL resolution — CLOSED (all four tiers).**
  `TDebugInfoSet.FindGlobalForRva` resolves globals the way Delphi scope rules
  would at the stop (see DAP_DEBUGGER_ARCHITECTURE.md "Cross-unit / cross-binary
  global disambiguation"): (1) cross-unit same-binary via
  `IUnitScopedGlobalProvider` (Layer 1, TD32 per-unit attribution); (2)
  cross-binary collision via `FRangedGlobals` — the frame's owning binary (RVA
  range contains the stop) is queried before any fallback, so the in-scope
  binary's copy wins regardless of load order; (3) **uses-graph**
  (`TryRequiresClosureGlobal`) — when the global is not in the frame's own
  binary, the binaries it `requires` (transitively, from PACKAGEINFO) are
  queried before the flat fallback, so a required package's global beats an
  unrelated module's (e.g. the always-loaded main exe) same-named one; (4) flat
  first-hit. Required modules' symbol providers are warmed on demand for
  identifier watches in a package frame (`WarmupRequiresClosureForPC`), so a
  required-package global is loaded even when the debuggee never stopped in that
  package. Tested: `Test_Bpl_UniqueGlobal_ResolvesFromExeFrame`,
  `Test_Bpl_CrossBinaryGlobalCollision_PicksOwnBinary`,
  `Test_Bpl_UsesGraphGlobal_PrefersRequiredPackage`.
  Remaining finer point (not a correctness gap today): when two DIFFERENT
  required packages both declare the colliding name, tier 3 returns the first in
  requires order rather than the frame source-unit's exact uses last-wins. Needs
  the per-unit cross-binary uses list; not observed in the wild.

## RSM unit sections — partial reverse-engineering

Structural findings from probes on `DebuggerTests/TestTarget/Win64/Debug/TestTarget.rsm`
(one-off structural walkers over the raw RSM byte stream; the findings below are
the retained record — such walkers can be recreated from the record layouts in
`RSM_FIELD_OFFSETS.md`):

### Unit-section boundaries (confirmed)

The RSM is partitioned into unit-owned sections. Each section starts with a
**uses-clause cluster**: a contiguous run of `63 35 [LEN] [Name] [payload]`
records, one per unit referenced by the owning unit. Records in a cluster are
*adjacent* (no large gaps); the cluster terminates when the next non-`63 35`
byte appears.

### Owning-unit detection (confirmed)

One entry in each cluster is the **SELF entry** carrying the cluster's owning
unit. SELF entries are distinguished by the trailing two bytes `02 63` at the
end of their payload (before the next record). Two SELF payload shapes:

- **Direct**: `XX 00 00 00 00 00 00 02 63` (9 bytes). The cluster's owning
  unit IS the record's `[Name]` field. (Example: `SysUtils` entry at
  $2B119C in TestTarget.rsm.)
- **Indirect**: payload contains an embedded `04 35 [LEN] [ActualName] ...
  00 00 00 02 63` sub-record. Owning unit = `ActualName`, not the outer
  record's name. (Example: cluster at $0AB737, outer `System`, embedded
  `04 35 05 Types ...02 63` → owner is `Types`.)

For TestTarget.rsm the recovered ownership is:

| Cluster start | Owner       | Section range          |
|---------------|-------------|------------------------|
| $0E84         | System      | $E84..$A5080           |
| $A5081        | SysInit     | (then variants)        |
| $AB737        | Types       |                        |
| $CF7CF        | UITypes     |                        |
| ...           | ...         |                        |
| $2B111A       | **SysUtils**| $2B111A..$3A695B       |
| $3A695C       | VarUtils    |                        |
| $3ADD25       | Variants    |                        |
| $3ECF93       | TestTarget  | $3ECF93..EOF           |

Exception's `$2A` declaration at $2B1AB2 and its `$2C FMessage` field at
$31AAFD both fall in the SysUtils-owned range, confirming Exception is in
`SysUtils` for ownership purposes.

### TypeId encoding — RESOLVED (per-unit imports tables)

Each Delphi unit compiled into the EXE emits its own `$66`-style imports
area in the RSM, anchored by `$64 $06 'System' $00 $00 $00 [first record]`.
The EXE main module uses `$65` instead of `$64` for the same anchor. The
imports area is preceded by a `$70 LEN Path` record naming the unit's
source file (`System.SysUtils.pas`, `TestTarget.dpr`, etc.); the unit
identity is the basename without extension and without any leading
`<dotted.namespace>.` prefix.

Class-member (`$2C` field, `$2E` method, `$31` property) TypeIds are
1-byte VLE indices into the OWNING unit's $66 list (`TypeId = (idx+1)*2`).
This is per-unit, not global. Symptom of resolving against the wrong
table: `Exception.FMessage` (TypeId $12 in SysUtils, where idx 8 is
`UnicodeString`) shows up as `Boolean` because the EXE-global imports at
$3E28CF puts `Boolean` at idx 8.

Implementation in `RsmFileReader`:

- `ParsePerUnitImports` walks the file for `$64|$65 06 'System' 00 00 00`
  anchors, extracts the unit name from the preceding `$70` path record
  (`.pas` or `.dpr` suffix), and collects the ordered $66 type list into
  `FUnitImports[unitName]`.
- `FUnitAnchors` stores the sorted (anchor offset, unit name) list. A
  binary search on offset identifies the owning unit for any file offset.
- `ResolveMemberTypesPerUnit` walks `$2A` class declarations, records
  `FClassUnit[className]` via anchor lookup, then re-resolves every
  member's `TypeName` against the owning unit's imports list. RTL classes
  like `Exception` now resolve to `string` correctly without falling back
  to runtime extended RTTI.

The `$2C` field records' TypeId byte does NOT cleanly index into:

1. The global `$66`-imports area at $3E28CF (TestTarget's combined imports).
2. The per-unit TypeInfo (`$08`-prefix) records found within each section.
3. Raw `TTypeKind` enum values (matches FMessage's string=$12=tkUString but
   not Boolean=$1C, Pointer=$26, Integer=$A — those don't line up with any
   tk).

Each unit-section apparently lacks a `$66`-style imports area at its start.
Only one `$66`-record run exists in the SysUtils-owned range, at $3A5E72,
and its ordering (idx 8 = Double, not string) doesn't match what FMessage's
TypeId $12 demands either.

RESOLVED. Per-unit imports tables now drive member-type resolution
(see `RsmFileReader.ParsePerUnitImports` / `ResolveMemberTypesPerUnit`).
`Exception.FMessage` resolves to `UnicodeString` and
`Test_Hover_ExceptionInHandler_Message` passes in the 144/144 suite.

Residual gap: class-typed fields (`FInnerException` TypeId=$2DD,
odd → module-local) still show empty TypeName because module-local
type resolution doesn't traverse the type tables for class
identifiers. Not blocking any current test.

## RSM format

- **Header bytes 0x04..0x1F** — never inspected. Contents and ordering
  unknown. Do they include version, build options, target platform?
- **Procedure metadata block — prefix and extra bytes** — the
  metadata block between proc name and `71 1C 00` terminator is 10–14
  bytes. The `[03|83][lo][hi]` RVA/32 triplet is **confirmed** (see
  `RSM_FORMAT_NOTES.md`). What remains unknown: (a) the 3–7 prefix bytes
  before the tag, (b) the 4–5 extra bytes after `[hi]` and before `71`.
  Candidates: proc size, source-line range, frame size, parameter count.
- **Inline-format local "?" byte** — at offset `2+LEN+3` inside an
  inline-format local-var record sits a single byte we ignore. May be a
  scope flag, ordinal counter, or alignment byte.
- **Type descriptor encoding beyond the flat name table** — records,
  classes, dynamic arrays, sets, generics, anonymous methods all need
  layout / member metadata to expand in the Variables tree. The current
  user type table only exposes a name string per type. Where do the
  fields live?
- **`0xC6` global variant payload** — used for Delphi runtime globals
  (`ModuleIsLib`, …). Length and meaning of the payload after the tag
  are unknown; the parser captures the name and abandons the rest. The type of
  such a variable is therefore reported as not known when TD32 is absent.
- **Parameter-kind tags** — `0x20` (local), `0x22` (`var` parameter),
  and `0x23` (the `Result` of a function that returns through a hidden pointer)
  are confirmed. Not recognised by the reader: `out`, `[ref] const` and the
  stack parameters of Win32. In a program without TD32 such a parameter is not
  followed to the caller's variable. `0x21` is suspected to be `const`
  parameter; not yet observed in the wild.
- **Trailing 4-byte hash on `0x66` / `0x67` records** — assumed to be a
  hash. Algorithm (CRC32? FNV?) and what it hashes (the name? the
  unit?) are unverified.
- **System unit's 3-byte payload** — `00 00 00` for System; meaning
  unconfirmed and probably matters for non-System unit references.
- **`$2E` method record — direct return-type byte location is moot.**
  The `8C/9C` byte at +N+7 encodes "has arguments" vs "parameterless",
  not the return ABI. The extended trailer's `02 <byte>` doesn't
  segregate by ABI either. The return type does not appear to live
  inside the `$2E` record at all.

  HOWEVER the actual return type IS present in the matching `$28`
  procedure record — every Delphi function emits its result as a
  local variable named `Result` with a normal typeId reference.
  Var-out functions (string / Variant / dyn-array / large record) tag
  `Result` as `$23` (out parameter) instead of `$20` (local) — the
  parser accepts both. `ExprEval.ApplyMethodCall` reads `Result` out
  of the function's `$28` locals to drive RAX vs XMM0 vs hidden
  var-out dispatch. Same path covers free-procedure / function calls
  too. So the original blocker is resolved end-to-end without needing
  to decode the `$2E` byte that gave the file its name.

  Field/property/constructor record decoding lives in
  `RSM_RECORD_TYPES.md` and `RSM_FIELD_OFFSETS.md` and is wired into
  `RsmFileReader.ParseClassMemberSection` /
  `ExprEval.TryResolveViaRsm` / `ExprEval.ApplyMethodCall`.

## Wrong-data heuristics — audit 2026-07-19

An adversarial audit of the value/object-guessing heuristics (8 suspects, each
analysed then adversarially refuted). One MEDIUM was fixed; five were refuted
(the debugger correctly reports current target memory; non-optimised-target
invariants + Delphi ARC zero-init defeat the rest). Two LOW risks survived
refutation but only in narrow forms; deferred because a careless fix would
regress shipped closure/array display. Fix carefully (with the new `TFakeMemTarget`
in `ValueReaderTests.pas` for deterministic memory-pattern unit tests):

- **FIXED (medium): Variant auto-detect accepted varInt64/varUInt64 unconditionally**
  (`DelphiValueReaders.LooksLikeVariantAt`). Any untyped local whose 8-byte value was
  exactly 20/21 ($0014/$0015) was shown as a Variant reading the NEIGHBOURING slot as
  the payload — silently wrong type AND value. Now falls through to False like
  varSmallint/varInteger already do (a real typed Variant is unaffected; a mis-typed
  varInt64 renders as its raw integer — the strictly safer failure). Tests
  `ValueReaderTests.VariantAutoDetect_*`.

- **DEFERRED (low): closure-object recovery has no reverse link**
  (`VariableExpander.TryRecoverClosureObject`, call site ~line 340). The site does not
  check `LV.TypeHint`, so any Pointer/Int64/PChar local ≥64 KB enters the scan; the
  backward `InterfaceRef - K*8` scan (K=0..8) can latch an UNRELATED nearby `$ActRec`
  (dense in a closure-heavy target) and expand a FOREIGN closure's captured fields.
  Producer via an unassigned closure local is refuted (managed locals zero-init to
  nil → EffVal 0). Fix needs a real reverse-validation that `InterfaceRef` points at a
  genuine interface field inside the recovered object (a plain `offset < InstanceSize`
  check is too weak), OR a reliable closure-TypeHint gate — both need the actual TD32
  closure-type rendering pinned down first, without regressing the shipped increment-A
  expansion (`Test_Closure_ExpandsCapturedFields`).

- **FIXED (2026-08-03): dyn-array `^T` header heuristic** — a `^T` now renders as
  an array only when the provider that owns the type table SAYS it is one. The
  entry below is kept because the investigation took three wrong turns and the
  measurements are worth having.

  The signal was there all along. `Td32AliasProbe -class TManagedRec` shows the
  member `Tags` arriving with `kind=17` (tkDynArray) on both bitnesses, and
  `MemberFieldToSession` threw it away one line before use by re-deriving the
  kind from the type NAME — `LookupTypeKind('^Integer')` — which is precisely
  the ambiguous spelling the kind existed to disambiguate.

  Removing the heuristic then exposed the kind being dropped at two more points
  on the evaluate path. The last was the instructive one: `TDebugSession.
  FormatExprValue` was a byte-identical COPY of the expander's, and the two had
  drifted, so expanding `MRec.Tags` rendered `[4, 5, 6]` while evaluating the
  same field rendered a bare address. The copies are now one method.

  One narrowing was needed: carrying the kind WHOLESALE broke `var` parameters,
  whose kind describes the declared type (`^Integer`) while RawValue already
  holds the dereferenced value — the formatter printed the right number in
  pointer style, `0x5E` instead of `94`. Only the dynamic-array fact travels.

  Pinned by `DynArrayRendering_NeedsAStatedKindOnBothBitnesses`: `PI`, a genuine
  `^Integer`, is aimed at the DATA of the live `MRec.Tags` array, so the bytes
  behind it are an authentic dynamic-array header — the case a byte-shape test
  cannot refuse. Without the gate it renders `[4, 5, 6]` as if it were the
  array; with it, a pointer.

  A SHARPER fixture was attempted three times and abandoned, which is worth
  knowing on its own. A `^Word` aimed at an `array of Integer` demonstrates the
  corruption outright: `[1000, 2000, 3000]` read Word-strided came out as
  `[1000, 0, 2000]`, on both bitnesses. It cannot be kept as a fixture:

    * declaring the two locals it needs SHIFTS the RSM per-unit import indices,
      and `ClassTypedField_ResolvesViaClassHashCandidates` then resolves
      `Exception.FInnerException` to
      `{System.Generics.Collections}TList<System.Integer>.UpdateNotify.:2<...>`;
    * declaring ONE local of an already-present type (`^Integer`) shifts them
      too;
    * reusing an existing local breaks the three tests that assert `PI^ = 2`.

  So TWO ORDINARY VARIABLES are enough to silently re-resolve an unrelated class
  field elsewhere in the binary. That is the class-member typeId weakness below,
  and this is a sharper measure of it than anything recorded there: it is not a
  large-type-space-only problem, it is reachable by editing a test target.

  Tried and reverted while chasing that: scoping the class-hash candidate choice
  by the referencing unit instead of taking `Candidates[0]`. The reasoning is
  sound (position is a guess, scope is a fact) but it made no difference to the
  failure, because the wrong name arrives from the import-index step BEFORE the
  hash fallback is reached. Unverified and inert, so not shipped.

- **(historical) DEFERRED (low): dyn-array `^T` header heuristic can alias a real header**
  (`DelphiValueReaders.FormatDynArrayLocal` / `VariableExpander.TryMakeDynArray`). The
  common vectors are refuted (non-optimised codegen finalises a managed `array of T`
  local to nil at scope exit, so a later `^T` reading the same slot shows `[]`). The
  survivor is cross-type aliasing: a `^T2` pointing at a live `array of T1` passes the
  header bounds (it IS a real header) and renders `T2[len_of_T1]`, striding sizeof(T2)
  past the buffer.

  ATTEMPTED and reverted (2026-08-02). The intended fix is right and is not a
  bounds tweak: accept `^T` as a dynamic array only on a POSITIVE statement from
  whoever owns the type table, never on the pointed-to memory resembling a
  header. `TSymbol` already carries `TypeKind` and `PointeeKind` for exactly
  this, TD32 fills both, and `TLocalValue` now carries `PointeeKind` too (that
  plumbing LANDED, along with merging both kinds across providers — previously
  whichever provider happened to be the base decided, the same defect that was
  fixed for `ParamStatus` and `lkVarParam`).

  What blocked it: the kind does not REACH the renderer on the paths that matter.
  Gating on it turned `MRec.Tags` — a real `array of Integer` — into a raw
  pointer on both bitnesses (`Win32_RecordAndDynArrayExpansion_MatchWin64`).
  `Tags` is a record FIELD, and the field paths build a `TLocalValue` through
  `VariableExpander.SyntheticLocal`, which carries a name, a type spelling and
  an address and nothing else. `MemberFieldToSession` does consult the live
  object's RTTI at the same byte offset, but only AFTER formatting and only to
  fix expandability and the type label; hoisting that lookup above the format
  call was tried and changed nothing, so `Tags` is not reaching that function
  either.

  STATE OF THE INVESTIGATION (2026-08-03), after two wrong turns worth recording
  so they are not repeated:

  1. TD32 CAN tell the two apart. `Td32AliasProbe -class TManagedRec` shows the
     member `Tags` as `$AD28 leaf=$2 kind=1 -> $AD2A leaf=$32 kind=13 -> prim
     $74 Integer` on both bitnesses. A genuine `^Integer` goes from the pointer
     node straight to the primitive; the dynamic array has the extra
     `$32/kind=13` hop. `PointeeKindById` is the existing decoder for exactly
     that shape. So an earlier note here claiming "no provider says dynamic
     array" was too pessimistic.

  2. But promoting it at the member level did NOT change the rendering. Adding
     `PointeeKind` to `TClassMember`, filling it from `PointeeKindById` in
     TD32's `GetClassMembers`, and treating `PointeeKind = TK_DYNARRAY` as
     dynamic in `MemberFieldToSession` left `MRec.Tags` rendering exactly as
     before -- `[4, 5, 6]`, i.e. still through the header heuristic, not through
     `FormatMemberValue`'s TK_DYNARRAY branch (which would print `^Integer[3]`).
     Those edits were REVERTED rather than shipped, because shipping a change
     whose lack of effect is unexplained is worse than not shipping it.

  So the next step is a measurement, not a design: find out which provider
  actually supplies `TManagedRec`'s members in a live session, and whether that
  child reaches `MemberFieldToSession` at all. `Tags` renders CORRECTLY today,
  so there is no urgency and no excuse for guessing.

  The trade, if it ever has to be made: keep the header check and a `^T2` aimed
  at a live `array of T1` renders a wrong length and strides past the buffer;
  gate without a working positive signal and a correct render becomes a bare
  pointer.

## Wrong-data heuristics — audit round 2, 2026-07-19 (value/type computation)

Round 1 audited "guess an OBJECT" heuristics; round 2 audited "compute a VALUE"
paths (8 suspects, analyse + adversarially refute). 6 confirmed, 2 refuted. All 4
of the actionable ones are FIXED; the remaining 2 are recorded below.

FIXED:
- **setVariable wrote past a set's slot (neighbour corruption).** `ValueEncoders.
  TryEncodeEnumOrdinal.StorageWidth` discarded an accurate provider size for SETS
  (guard `Sz in [1,2,4]`) and its packing table rounded 3→4, so a `set of (c0..c19)`
  (exactly 3 bytes) got a 4-byte write that zeroed the first byte of the physically
  adjacent variable — silent corruption of the DEBUGGEE, reported as success. Sets
  are byte-granular: exact provider size is now trusted, the derived width is
  `(HighOrd div 8)+1`, and the `case 1,2,4` store (which could not emit 3/5/6/7 and
  silently wrote zeros) is a little-endian loop. Enum widths (1/2/4) unchanged.
  Tests `ValueEncoderTests.*`.
- **AnsiString decoded with the system code page.** `ReadDelphiAnsiString` used
  `TEncoding.ANSI` regardless of the code page in the string's own header
  (`TStrRec.codePage`, a Word at `Ptr-12`), so a `UTF8String` (CP 65001) or any
  non-default-code-page AnsiString rendered as mojibake. Now decoded via
  `AnsiEncodingFor` (CP_ACP/CP_NONE→ANSI, 65001→UTF8, else `TEncoding.GetEncoding`
  with an ANSI fallback; non-standard encodings freed). Tests
  `ValueReaderTests.AnsiString_*`.
- **Enum ordinal display folded in the neighbouring local.** `FormatTyped`'s
  `TK_ENUM` branch masked a fixed 4 bytes although the local is READ as 8 and a
  Delphi enum is normally 1 byte, so an out-of-range/UNINITIALISED enum (enums are
  not zero-initialised) displayed a 4-byte number carrying the adjacent local's
  bytes. Now masked to the enum's real storage width (provider size, else derived
  from MaxValue, default 1).
- **Enum member name aliased above ordinal 255.** The enum-name path masked
  `and $FF`, so any ordinal 256..511 resolved to a DIFFERENT, valid-looking member
  (`e260` displayed as `e4`). Now masked to the enum's real storage width. Tests
  `ValueReaderTests.Enum_*`.
- **Small POD record results read a zeroed slot.** `ExprEval.ApplyMethodCall`
  routed every `TK_RECORD` return through the hidden var-out slot, but the Win64
  ABI returns a POD record of size ≤8 bytes PACKED IN RAX — so the callee never
  wrote the slot and the watch showed a bogus zero (inserting the slot also shifted
  the user args by one register). Now size-routed: ≤8 bytes takes no slot argument
  and reads RAX; managed records and >8 bytes keep
  the slot. Test `Test_Eval_SmallRecordReturn_NotZero`. Such a record was shown as a
  packed `Int64` until 0.10.1; its fields are readable now.

FIXED (was: typeless MAP-only global reads 8 bytes) — 2026-08-02. Confirmed on a
purpose-built fixture rather than argued from the code: `MapOnlyGlobals.dpr` is
compiled with a detailed MAP (`-GD`) and NO embedded debug info, which is the
realistic release-build shape and the only one where an address is known and a
type is not. Its globals are packed at +0/+1/+2/+4, and a `Byte` holding 5 read
back as `-1091589627` ($BEEFAA05) on BOTH bitnesses — the three following
variables folded into the value, with nothing marking it unreliable.

(Since 0.10.1 such a global is refused, with its bytes in the message: without a
type even the right bytes are not a value.) The read is now bounded by the
distance to the next symbol
(`ISymbolExtentProvider`, answered by the MAP, which is the only reader that
enumerates publics by address). That is a fact, not an estimate: two symbols
cannot overlap, so whatever lives at an address ends before the next one starts.
On the fixture the bound is exactly 1, 1 and 2 bytes and the values read 5, 170
and 48879. The cap only ever NARROWS — a type that already settles the width
wins. The query blocks on the publics parse deliberately, because an answer that
depended on whether a background thread had finished would make the VALUE depend
on timing. Test `TypelessGlobals_ReadTheirOwnBytesOnBothBitnesses`.

REFUTED in round 2: ExprEval `MaskByType`/casts (the RTL fixed-width aliases never
reach it as TypeHints, and the local read is already width-limited) and RSM
per-unit typeId resolution (the claimed local-vs-member asymmetry does not exist —
an odd typeId always takes the same `shr 1` import retry in both paths).

## Wrong-PLACE audit — round 3, 2026-07-19 (location / attribution)

Rounds 1-2 audited "guess an object" and "compute a value". Round 3 audited
LOCATION / ATTRIBUTION: the datum is read correctly but belongs to, or is reported
at, the WRONG place. 8 suspects, analyse + adversarially refute — **8 confirmed,
0 refuted**: this axis had never been examined. 7 fixed, 1 documented below.

FIXED:
- **(HIGH) Frame selection read another thread's stack.** A frame INDEX is only
  meaningful with its thread. `GetCallStack(tid)` deliberately does not cache a
  non-stopped thread's frames, but `SelectFrame(Index)` indexed the STOPPED
  thread's cache, and DAP frame ids are bare indices while `scopes`/`evaluate`
  carry no threadId. Clicking a frame of another thread showed a complete,
  plausible set of locals from a DIFFERENT thread. Cache is now thread-qualified
  (`FLastFramesTid`), `SelectFrame(Index, ThreadId)` re-walks on mismatch, a
  foreign thread's frame 0 is selectable, and the DAP passes the last
  stackTrace's thread. Test `SelectFrame_OnOtherThread_ReadsThatThreadsLocals`.
- **MAP attributed foreign addresses.** `RvaIsInImage` used a blanket 1 GB window
  instead of the module's real `SizeOfImage` (now set by the loader).
- **MAP named addresses it did not own.** `RvaToFunctionName`/`RvaToFunctionStart`
  did an unbounded nearest-preceding public search with no function end and no
  code/data split (`FDataRvas` was parsed but unused), so an address in a gap took
  the name — and the entry RVA — of a DATA symbol or a far-away routine. New
  `PublicCanContain` rejects a data public and a gap above 256 KB.
- **A line was borrowed from another unit.** `TTD32FileReader.RvaToSourceLine`'s
  4 KB gap cap did not catch an inter-function gap, so an Rva past a function's
  end inherited the previous function's last line — often a different unit, which
  the resolver turned into a real path VS Code opens. Now bounded by the `EndRva`
  of the proc owning the candidate line.
- **A watch ran the wrong module's copy.** `NameToRvaScoped` scoped by UNIT only,
  but the same unit can be linked into the host exe AND a package, so a watch could
  invoke/read another binary's function or global. Both tiers now prefer a
  candidate inside the frame's module RVA window.
- **A step ended in a deeper recursive frame.** The run-to-return one-shot BP sits
  at the call's return address, and in a recursive function every nested return
  targets that SAME address, so the innermost incarnation tripped it: the step
  reported the right LINE while execution sat frames deeper, with locals from the
  wrong incarnation. The expected post-return RSP is now recorded; a hit at a
  smaller RSP re-arms the BP and keeps running.
- **A breakpoint bound to the wrong module's same-basename file.** Line keys are
  basename-based, so two files sharing a basename (or one unit linked into exe +
  package) both answer; taking the first hit bound the BP to the wrong copy while
  still reporting it verified — it then never fired, or stopped in the other file
  while the UI highlighted the user's. New
  `TDebugInfoSet.SourceLineToRvaCandidates`; `DoSetBreakpoints` plants every
  distinct candidate.

STILL OPEN (low) — **same-basename SOURCE FILE cannot be disambiguated**:
a frame in `...\DOA\Oracle.pas` can open `...\DGOdac\Oracle.pas` at the same line
(`SourceResolver` is basename-keyed, first-match-wins across roots). This is a
HARD limit, not an oversight: TD32 NAMES stores only the BASENAME with no
directory (established while diagnosing the DGOdacTests breakpoint report, against
the maintainer's proprietary DGOdac component set — not present in a fresh clone), so the
debugger has nothing to disambiguate WITH for TD32-fed modules. Available
mitigations, none implemented: keep the rooted path when a provider does supply one
(MAP/JCL sometimes do — but `Loc.SourceFile` is consumed as a basename in several
places, so this needs care), and detect during the root scan that a basename
matches more than one file and warn once (`TSourceResolver` currently has no log
channel; `TDebugSession.OnConsole` would be the sink).

## DAP adapter / debugger
- **Per-thread inspection + stepping — DONE.** `threads` lists every live
  thread; `stackTrace` / `scopes` / `variables` honour the request `threadId`
  (any thread's stack + locals resolve read-only at a stop); and step
  over/into/out act on the selected thread while the others are frozen (see
  `DAP_DEBUGGER_ARCHITECTURE.md` "Stepping" and `PROJECT_STATE.md`). Only the
  synthetic-call evaluator still runs on the stopped thread (frame-independent).
- **`readMemory` / `writeMemory` on DAP — DONE (ASSEMBLY_LEVEL_DEBUGGING.md
  increment 3, 2026-08-09).** This entry was stale: `supportsReadMemoryRequest`
  / `supportsWriteMemoryRequest` are advertised, `TDapServer.HandleReadMemory`
  / `HandleWriteMemory` are wired, and `memoryReference` rides on every
  variable that has a real backing address. Mechanism, the `unreadableBytes`/
  `allowPartial` wire contract, and which variables carry a `memoryReference`:
  `DAP_DEBUGGER_ARCHITECTURE.md`, "DAP memory: readMemory/writeMemory,
  memoryReference — increment 3".
- **`modules` / `loadedSources` requests — DONE for MCP, deliberately not for
  DAP.** `get_loaded_modules` exposes every mapped image with its base, size,
  symbol state and the debug-info formats that actually registered. The DAP
  `modules` request stays unimplemented by the maintainer's call: the same
  information already rides on every frame there, while an agent had no other
  way to ask it.
- **`setExpression`** — unimplemented and not advertised, so assigning from the
  WATCH panel does nothing while assigning in the Variables panel works
  (`setVariable`). The engine primitives exist (`SetLocalVariable`,
  `SetFieldVariable`); this is plumbing, not capability.
- **An adapter killed while ATTACHED leaves INT3 bytes in the target** —
  observed 2026-08-04, and unavoidable rather than unfixed.

  Seen on a real application: `External exception 80000003` in the app's own
  error dialog. $80000003 is STATUS_BREAKPOINT -- the program executed a
  planted INT3 with no debugger left to claim it.

  Cause, and it was self-inflicted: the adapter process was force-killed
  (`Stop-Process`) to unblock a rebuild while it was attached. CLEAN detach is
  already handled carefully -- `Detach` restores every planted byte, clears the
  trap flag and releases a held event before `DebugActiveProcessStop`, with
  comments explaining that skipping any of it produces exactly this dialog.
  Abnormal death has no such chance: the bytes live in the TARGET's memory and
  only the debugger could put them back.

  So this is a property of debugging, not a defect to fix: nothing running
  inside a dead process can undo it. What follows from it is discipline --
  never force-kill the adapter while a session is attached; detach first. Worth
  stating in user-facing docs, because "the app I attached to now shows
  External exception 80000003" reads like a debugger bug and is really a
  debugger that was not allowed to leave.

  Only ATTACH is exposed. A LAUNCHED target dies with the adapter, so there is
  nothing left to trip over the bytes.

- **HOVER can execute code in the debuggee, and nothing stops it** — found
  2026-08-04, and the more serious of the two hover findings.

  `TDapServer.HandleEvaluate` never reads the DAP `context` field, so `hover`,
  `watch` and `repl` are the same request. The evaluator calls property getters
  and parameterless functions by design (in Pascal a bare `Now` IS a call), so
  RESTING THE MOUSE on an identifier can run that code in the target -- with
  whatever side effects it has, and with the crash risk of any synthetic call.

  The maintainer asked directly whether a guard exists. It does not.

  What other debuggers do, for reference rather than as a plan: Visual Studio
  makes implicit function evaluation a setting and suppresses it in tooltips
  when a call would be needed; gdb refuses side-effecting calls unless asked.
  Options here, cheapest first: honour `context` and refuse synthetic calls when
  it is `hover`; make it a launch-config switch; or render a "click to
  evaluate" affordance instead of calling. Any of them needs the ability to
  distinguish "this expression needs a call" from "this is a plain read", which
  the evaluator already knows at the point where it decides to invoke.

- **Hover picks the WORD under the cursor, not the selection** — found
  2026-08-04. Selecting `IsModuleEnabled('INTEGRAZIONE_DA_RIFORNIMENTO')` and
  hovering it evaluates only `IsModuleEnabled`; hovering the literal sends a
  fragment of it and the parser answers `<unterminated string>`.

  This is VS Code behaviour, not a defect of ours: its debug hover uses an
  `EvaluatableExpressionProvider` when a language extension supplies one, and
  otherwise a word-range heuristic. It does NOT evaluate the selection, unlike
  the Delphi IDE. (An earlier answer in the session claimed it did -- wrong.)
  The working equivalents today are the selection's context menu: "Evaluate in
  Debug Console" and "Add to Watch".

  What WE can do: contribute an `EvaluatableExpressionProvider` for Pascal from
  `local.delphi-win64-debug`, so hover expands to a real Pascal expression --
  qualified names, indexers, calls -- instead of a bare word. That also answers
  the separate question of how to hover `DictModules.Enabled[ModuleName]`
  without adding a watch. Interacts with the hover-safety item above: a provider
  that makes hover MORE capable makes an unguarded hover MORE dangerous, so the
  two should land together.

- **A name that is not a local can be answered by an unrelated global** — found
  2026-08-04 stepping into the optimised RTL, NOT previously known.

  Stopped in `TStringList.Find` (`System.Classes.pas`), the local `L` evaluated
  to an object of type `TErrorCorrectionLevel` -- a type from an unrelated
  barcode unit. Wrong value, wrong type, no marker.

  TWO separate facts, and only the second is a defect:

  1. The RTL is compiled OPTIMISED, and its body locals are simply not in the
     debug info. Measured with `DevTools\LocalsLookupProbe` against the 582 MB
     Win64 build: TD32 reports exactly two symbols for `TStringList.Find` --
     `Self` (off -16) and `S` (off -8) -- and RSM has no answer at all. `L`,
     `H`, `I`, `C` and `Index` are register-allocated and undescribed. Nothing
     can read them; "not found" is the only honest answer. This was already
     recorded as the `-$O+` limitation but ONLY for 32-bit targets; it applies
     to the shipped x64 RTL of any build.

  2. Instead of saying that, the evaluator fell through to the GLOBAL lookup,
     which after its exact scoped match has a TAIL-NAME fallback across mixed
     providers (`TryResolveFromGlobalProviders` / `TailName` in
     `WinDebuggerBase.EvaluateGlobalName`). In a 500 MB binary a one-letter
     name matches something every time.

  FIX SHAPE for (2): the tail-name fallback is a guess whose collision
  probability rises as the name gets shorter, and for a 1-2 character
  identifier it is effectively certain to hit something unrelated. Refusing
  short names there -- or requiring the tail match to be UNIQUE, as the
  frameless-caller recovery already requires of its candidates -- turns this
  into "not found", which is correct. Same family as the nested-enum defect
  fixed on 2026-08-03: a lookup that answers from a strictly worse source
  rather than admitting the symbol is unreachable.

- **An INDEXED property evaluated WITHOUT an index answers instead of refusing**
  — found 2026-08-04 on a real application, NOT previously known.

  `DictModules.Enabled` (`QBFDictionary.pas`) returned `false`. `Enabled` is an
  indexed property — `Enabled[ModuleName]` — so it has no value without an
  index, and `false` is not a smaller answer, it is an invented one.

  CAUSE, located: `ExprEval` already knows the rule and even states it --
  "evaluating `.Ident` with no arguments would fire the getter with the index
  registers holding garbage" -- but it only consults `IsKnownIndexedProperty`
  in the branch taken when a `[` FOLLOWS the name. A bare `.Ident` never
  reaches that check, so the getter is called with whatever the index registers
  happen to hold and its return value is rendered as the property's value.

  FIX SHAPE: consult the same predicate on the no-bracket path and refuse with
  a message that names the reason (an indexed property needs an index) rather
  than calling. The predicate already handles the case where TD32 loses
  `IsIndexed` and only the getter's parameter count reveals it.

  Note the variables view was already protected -- TD32 marks indexed
  properties so the pane does not auto-call their getters -- so this is the
  EVALUATE path only (watch, hover, MCP `evaluate_expression`).

- **A failed evaluation should say WHICH exception was raised** — requested
  2026-08-04, deliberately not implemented yet.

  Today a synthetic call that raises reports `<method invocation failed>`
  (`ExprEval.pas:1867`) and nothing more, so a watch or a locals row that goes
  red tells the user THAT it failed and never WHY. The ask: carry the raised
  exception's class and message into that text, so hovering the failing watch
  or local shows e.g. `<EAccessViolation: Access violation at address ...>`.

  What makes it look tractable, and what to verify before believing that: the
  engine already aborts a synthetic call on a raise, and already surfaces the
  live exception elsewhere (`LastExceptionClass` / `LastExceptionMessage`,
  `GetExceptionDetails`, the `$exception` pseudo-local). So the information
  probably exists at the moment of failure and this is about plumbing it into
  the error string rather than about capturing anything new. NOT verified --
  in particular, whether the abort path preserves the exception object long
  enough to read its `Message`, and whether reading it needs a second synthetic
  call (which would itself be a call inside a failed call).

  Applies to both frontends: the DAP hover/watch and the MCP
  `evaluate_expression` error field come from the same string.

- **A Call Stack title-bar toggle for the raw stack scan** — requested
  2026-08-04, deliberately not implemented yet.

  `rawStackScan` is a launch-config flag today, so turning it on means editing
  `launch.json` and restarting the session — which is backwards for something
  you reach for exactly when a stack has just come up short. The ask: a button
  in the Call Stack view title, beside the existing "Edit Exception Rules...",
  with a tooltip that states plainly what it does.

  The contribution point is already proven: `local.delphi-win64-debug/package.json`
  puts `delphi-win64.editExceptionRules` in `view/title` under
  `view == workbench.debug.callStackView`, so a second command sits next to it
  with a `$(...)` icon and a toggle title.

  What is NOT already there, and is the actual work: the flag is read ONCE, in
  `TDapServer.ParseRawStackScan` at launch/attach. A button makes it live
  state, so it needs a custom request (or a `setDebugSessionOption`-style
  command) that flips `FRawStackScan` mid-session, and the Call Stack view then
  has to be re-fetched — VS Code will not re-issue `stackTrace` on its own
  just because a setting changed. Whether the adapter can force that (an
  `invalidated` event) or the extension has to nudge the session is unverified.

  The tooltip has to carry the caveat, not just the name: raw hits are
  POSITIONS on the stack, not callers, and one may be a return address left by
  a call that already returned. A button that quietly adds plausible-looking
  frames to a call stack would undo the care taken to mark them.

- **Child process tracking** — debug API can follow children; we don't.
- **`%TEMP%\dap_adapter.log` opt-in** — currently always-on. No
  configuration knob in the launch schema yet.

## Win32 targets — what is still open

32-bit targets are implemented (launch, breakpoints, stepping, stack, locals,
object expansion, evaluation, multi-BPL). See "Target architecture" in
`DAP_DEBUGGER_ARCHITECTURE.md`. These remain unanswered:

- **What does the call stack built from the code of each frame (0.9.4) do on a
  real 32-bit application?** It is proven on fixtures, where every walk
  reaches the thread's start through code the walker can follow, so the
  saved-EBP link is used for about two frames per walk (on the main thread:
  the callers of the main block and of `BaseThreadInitThunk`, which never
  return) and neither the prologue
  probe, nor the recovery pass, nor dbghelp is reached. On
  `Hydra2SingleEXE.exe` (530 MB) only the code was measured, read as a file:
  of the addresses after 206 099 of its direct calls, 95.6 % reach a `ret`
  with every call on the way accounted for, 3.5 % pass a call of unknown
  effect on ESP, 0.9 % reach none and fall back on the link. Not measured,
  because that program must not be run unattended: how many frames of a live
  stack come from a link, how many walks stop short of the thread's start
  (and what dbghelp then adds), what the first walk of a 100-module process
  costs. `LiveSessionProbe` prints `origin=` for every frame (`code-path`,
  `ebp-chain`, `prologue-probe`, `frameless-recover`, `dbghelp-tail`), and
  `X86_CODE_WALK=0` gives the old walk of the same stop to compare with.
- **A stale return address lying exactly in the slot a miscounted code path
  names would be believed** -- by the call stack, and by step-out, which
  plants its one-shot there and then waits for an address the thread may never
  reach. A path is miscounted only past a call whose effect on ESP is unknown
  (through a register or an object) AND whose callee removes stack arguments;
  the slot then has to hold an address in executable code that follows a call
  and that the line table does not prove wrong. None was seen on the fixtures
  or in 300 000 samples; no fixture builds one.
- **A synthetic call's argument kinds come from the CALLING EXPRESSION, not the
  callee's declared parameter types**, which the debug info does not surface.
  Passing `0.25` — typed `Double` by the evaluator — to a `Single` parameter
  therefore places 8 bytes where the callee reads 4. This is not new and not
  x86-specific: on x64 the same expression puts Double bits in XMM0 for a callee
  that reads the low 4 bytes as a Single. Integer literals are the case that had
  to be worked around immediately, since the evaluator types them `Int64`:
  `TExprValue.IsIntLiteral` marks them and a literal that fits 32 bits is passed
  as an ordinal. The real fix is parameter types in the debug info.
  (Float and `Int64` arguments and returns otherwise work on both
  architectures — see `DAP_DEBUGGER_ARCHITECTURE.md`.)
- **A constructor's declared name is unavailable from TD32 alone.** dcc32
  mangles it as `@Unit@TClass@$bctr$qqrv` with the name component EMPTY — only
  the `$bctr` / `$bdtr` marker is recorded, so `Create` is genuinely not in the
  symbol. The declared name is currently taken from the MAP, which stores it in
  plain text (see `TD32_FORMAT_NOTES.md`). With TD32 and no MAP, the mangled
  form is all the stack can show. A class's TD32 member list does record methods
  by their source names, so the name IS reachable — walking from a procedure
  record to the owning class's member list has not been implemented. Mapping
  `$bctr` onto `Create` is not an option: a constructor may be declared with any
  name, and the guess would print something the source does not contain.
- **Does `dcc32 -$O+` emit usable local symbols?** Win32 locals/params are
  declared supported for `-$O-` builds only, because `-$O+` omits the frame
  pointer routinely. Whether the debug info of an optimised 32-bit build still
  carries offsets that can be anchored to something else has not been measured.
- **Threadvars are not resolved (both bitnesses).** A `threadvar` has NO address
  in the image: it lives in the per-thread TLS block. The question was
  previously filed as "what is the TLS segment base", which has no answer —
  there is no single base, only one per thread.

  What WAS wrong and is now fixed: the MAP's TLS segment resolved to base RVA 0
  on both platforms (Win32 prints `Start` as 0; Win64 prints the preferred base,
  which subtracts to the same thing), so a threadvar resolved to a low RVA and
  the debugger read the **PE headers** and reported those bytes as the value.
  Measured on the `GTlsMarker` fixture: the debugger answered `0  (0x0)` for a
  variable holding `$5A5A5A5A`, on x64 and x86 alike, with nothing marking the
  answer as wrong. TLS-segment symbols now get no RVA at all, and a lookup says
  `threadvar -- per-thread storage is not resolved yet`. Asserted by
  `ThreadVar_IsNeverSilentlyWrongOnBothBitnesses`, which accepts the right value
  OR an honest refusal and rejects a wrong number, so it stays valid once
  resolution lands.

  What is still needed to actually READ one:
    * `TlsIndex` — from the module's PE TLS directory (`IMAGE_DIRECTORY_ENTRY_TLS`,
      index 9), whose `AddressOfIndex` field points at the DWORD holding it.
      Static, per module, readable from the target.
    * the thread's TEB — `NtQueryInformationThread(ThreadBasicInformation)` gives
      `TebBaseAddress`. For a WOW64 target seen from a 64-bit debugger the
      32-bit TEB is NOT that address; where it sits must be MEASURED before it
      is relied on, exactly as the VMT offsets and the IMT thunk encodings were.
    * `ThreadLocalStoragePointer` inside the TEB, then
      `block := [TlsPointer + TlsIndex * PointerSize]`, and finally
      `address := block + segmentOffset`.

  Note the answer is PER THREAD, so whatever resolves it has to take the frame's
  thread — a value cached against an address, as the current global path does,
  would be wrong the moment another thread is selected.

### Measured scope of the RSM typeId mis-resolution (2026-08-02)

The defect is wider than "nested type names": past a certain typeId, RSM names
almost every local wrongly, and it does so on BOTH bitnesses. Measured with
`Td32AliasProbe -rsmproc RunTypeSampler` against `TestTarget.rsm`, compared with
the source declarations:

| Local | Declared | RSM says (x64) | RSM says (x86) |
|---|---|---|---|
| `Cnt` | `ICounter` | `TClassHelperBaseClass` | `TContainedObject` |
| `ClsRef` | `TClassRef` | `UTF8String` | `TUCS4CharArray` |
| `GenList` | `TList<Integer>` | `TInfoFlags` | `PError` |
| `PI` | `^Integer` | `TThreeByteData` | `PPUnknown` |
| `RecP` | `^TPackedRec` | `TBaseType` | `PInterface` |

Everything up to `TGUID` (small ids) resolves correctly, so the failure begins
where the id encoding does. The names it produces are real RTL type names from
an unrelated part of the table, which is why nothing about them looks wrong.

NOT user-visible in these binaries: verified live on both bitnesses that the
displayed types are correct (`ICounter`, `TBase`, `TList<System.Integer>`,
`^Integer`, `^TPackedRec`), because TD32 answers first wherever it is present.
The exposure is a module where RSM/DCP is the ONLY provider -- a package built
without TD32, which is the multi-BPL shape the debugger has to support. There
each of the names above would be shown as the variable's type, and expansion
would follow the wrong type's layout.

No cheap containment exists: the wrong names are structurally indistinguishable
from right ones, so "refuse when unreliable" needs the same decoding the fix
needs.

### FIXED: Win32 nested procedures now see the parent scope

Kept for the measurements, which took several wrong turns to get right. The fix
was NOT where the investigation started (the frame pointer) but two levels up:
nothing knew the routines were related at all. `pParent` supplied it; see
`TD32_FORMAT_NOTES.md`.

### (historical) Win32: a nested procedure cannot see its parent's variables

Standing at `INNER_BODY` inside `ComputeNested.Inner`, the locals view differs
completely by bitness:

    x64:  S, ComputeNested.X, ComputeNested.D1, ComputeNested.Ext1,
          ComputeNested.R48, ComputeNested.D
    x86:  S

The whole enclosing scope is missing on Win32 -- not merely `evaluate`, the
LOCALS list too. A nested routine reading its parent's variables is ordinary
Delphi structure, so this is a real gap rather than an edge case. Note the
existing `FrameScopedEvaluation_...` test does NOT cover it: it selects the
parent FRAME explicitly with `EvaluateForFrame`, which works on both bitnesses.
What fails is Delphi's LEXICAL scoping -- the parent's locals reachable from the
child by bare name.

Cause: `TWinDebugger.ReadParentFramePointer` is hardcoded to the Win64 ABI --
the static link arrives in RCX and is spilled to the first home slot at
`RBP + frameSize + extraPushes + 16`. Win32 has no home slots, so the read
returns whatever is at that address and the climb produces nothing. It is an
architecture seam that was never overridden for the 32-bit target.

MEASURED (`DevTools\Win32NestedLinkProbe.dpr`, four shapes): dcc32 passes the
static link as a hidden STACK parameter pushed LAST, so it sits immediately
above the declared stack parameters:

| Nested routine | Static link at |
|---|---|
| `procedure Inner` (no params) | `[EBP+8]` |
| `procedure Inner(Depth: Integer)` (1 register param) | `[EBP+8]` |
| `procedure Inner(A, B, C, D: Integer)` (1 stack param) | `[EBP+12]` |

i.e. `[EBP + 8 + declaredStackParamBytes]`. The probe needed a RECURSIVE shape
to establish that: when the nested routine is called directly by its parent --
every other shape -- the saved caller EBP at `[EBP+0]` also equals the parent's
EBP, and that coincidence looks exactly like a match.

TD32 does NOT record the link as a symbol on either bitness (checked with
`Td32AliasProbe -proc Inner`), so the address has to be computed.

NOT implemented, and deliberately not rushed: getting
`declaredStackParamBytes` wrong yields a plausible WRONG parent frame, i.e.
confident wrong values for every parent local. Whatever computes it must be
VERIFIED before use -- the candidate has to match the nearest frame on the walked
stack whose function is the enclosing routine, and the climb must decline (and
show only the child's own locals, as today) when it does not.

### A non-virtual getter in a symbol-less module cannot be invoked

Measured in the same real-application session. On a live `TfrmMain`:

| Expression | Result |
|---|---|
| `Self.ClassName` | `'TfrmMain'` |
| `Self.Caption` | `'Gestione Allestimenti Container in Magazzino'` |
| `Self.Name` | `'frmMain'` |
| `Self.Width` | `1081` (field-backed, read directly) |
| `Self.Owner` | `$21D9E8B0 (TComponent)` |
| `Self.ComponentCount` | `<method invocation failed>` |
| `Self.ControlCount` | `<method invocation failed>` |

The pattern that fits: the ones that work are VIRTUAL getters, whose address
comes from the object's VMT, or fields. `TComponent.GetComponentCount` and
`TWinControl.GetControlCount` are not virtual, so invoking them needs a SYMBOL —
and the VCL in this application is linked without debug info.

That makes the failure honest rather than wrong, and no fix is obvious short of
symbols for the VCL. Recorded because "why does Caption work and ComponentCount
not" is otherwise a puzzling report.

The suspicious `Self.Handle` value noted alongside this turned out to be a
DIFFERENT and worse defect, since fixed: `Obj.Member` fell back to resolving the
leaf name as a global, so `Self.HandleAllocated` and a bare `HandleAllocated`
answered the same number. See "a member lookup stays scoped to its receiver" in
`DAP_DEBUGGER_ARCHITECTURE.md`.

STILL UNVERIFIED after that fix: `Self.Handle` itself. It is an RTTI property,
so it takes the property path rather than the leaf fallback, and it has not been
re-measured. Do not treat it as a known defect without doing so.

### A bare identifier could resolve to an enum member of a NESTED type — FIXED 2026-08-03

Kept because how it was fixed matters more than that it was: the FIRST TWO
rules that looked right were wrong, and the fixture caught both.

The fix: `TTD32FileReader.TryResolveEnumLiteral` skips an enum declared inside a
class **unless the frame is executing a method of that class**.

That qualifier was missing at first, and the claim behind it was wrong. With the
default `{$SCOPEDENUMS OFF}` an enum's members land in the scope that ENCLOSES
the declaration, which for a class-nested enum is the CLASS — so a bare
`ikAlsoHidden` IS legal inside the owning class's methods. The fixture proves
it: `TNestedHost.Describe` compiles `var K: TInnerKind := ikAlsoHidden`. The
first version refused it everywhere, which replaced a wrong answer with a wrong
refusal. The scope class now travels with the query
(`IDebugTarget.CurrentScopeClassName` → `IEnumInfoProvider.TryResolveEnumLiteral`'s
`ScopeClass`); an empty scope refuses nested members, which is the safe answer
when the scope is unknown.

Nesting is recovered from the RAW type name. LF_NESTTYPE ($0409) is NOT the
answer and that is measured, not assumed: `DevTools\Td32NestTypeProbe` finds
ZERO of those records in binaries that demonstrably contain nested types. The
earlier attempt that "changed nothing" failed for this reason.

Measured name forms (same probe):

| form | meaning |
|---|---|
| `TVisibleMode` (dcc64) | unit-level |
| `TdxPopupMenuController@TPopupMenuKind` (dcc64) | class-nested |
| `@Unit@TVisibleMode` (dcc32) | unit-level |
| `@Unit@Proc$qqrv@TRoutineKind` (dcc32) | routine-local |
| `@Unit@TNestedHost@TInnerKind` (dcc32) | class-nested |

THREE rules were tried and rejected before the fourth stood up. The third was
caught by the maintainer reading the justification, not by a test — which is
why the scope case now has one:

  1. **"the raw name contains '@'"** — dcc32 qualifies EVERY type name with its
     unit, so this refused every enum literal on a 32-bit target. It looked
     like a fix on Hydra2 only because the one expression being checked was the
     one that should be refused.
  2. **"skip the leading empty segment and the unit segment"** — a DOTTED unit
     name occupies two segments, so `@System@Uitypes@TColorRec` read as owner
     "Uitypes" and every RTL type in a dotted unit became nested.
  3. **"a class-nested member is never bare-visible"** — false. Its members are
     in the owning CLASS's scope, so they are bare-visible inside that class's
     methods. Refusing them there is a wrong refusal.
  4. **"visible only in the owning class itself"** — too narrow. A `protected`
     nested type is inherited, so a DESCENDANT's methods see it unqualified.

Remaining known permissiveness, deliberately not fixed because each errs toward
answering rather than refusing, and none is measured to occur: two classes of
the same name in different units are not told apart (the owner check is by
name); a class declared inside a routine makes its nested types visible
anywhere in that routine; and the RSM provider ignores `ScopeClass` entirely
because RSM records no nesting at all.

What holds: split on '@'; if any segment before the type name carries a Borland
signature marker ('$') the type is ROUTINE-scoped and stays visible (a mangled
signature can itself contain '@', which is how a real type name lands in the
owner slot of a routine-scoped name); otherwise the segment before the type
name is a nesting owner only if a class or record of that name EXISTS in the
type table. That last check is what separates an owner from a unit-name
fragment, and it consults data rather than a naming convention.

Verified on the real application: `Application` now answers `<not found>` — the
same honest answer `Screen` already gave — while `frReadWrite`, a unit-level
enum member in a runtime package, still resolves, and a local of that type still
reads. Fixture `DebuggerTests\TestTarget\NestedEnumSample.dpr` (separate target,
because adding declarations to TestTarget shifts the RSM per-unit import indices
and has broken unrelated tests before); tests
`NestedEnumMember_IsNotBareVisible` and
`NestedTypeDetection_SeparatesUnitRoutineAndClass`.

Inheritance is honoured: a nested type declared `protected` is inherited like
any other member, so a DESCENDANT's methods reach it unqualified. The scope
check walks the class hierarchy rather than comparing names exactly — comparing
exactly was the FOURTH wrong version, and inheritance is the normal case in VCL
code, not an edge one. NOT modelled: `strict private` nesting, which a
descendant may not see; the visibility attribute is not recorded for a nested
type, so this errs toward resolving.

STILL TRUE, and not a defect: the VCL's real `Application` remains unresolvable
in a deployment whose `vcl290.bpl` carries no debug info. "Not found" is the
correct answer there.

#### `{$SCOPEDENUMS ON}` cannot be honoured — MEASURED, stated limit

With the directive on, `TScopedMode.seSecond` is the only legal spelling and a
bare `seSecond` does not compile. The debugger resolves it anyway, and it cannot
do otherwise: **the directive leaves no trace in TD32**.

Measured on `NestedEnumSample` (dcc32), a scoped and an unscoped enum declared
side by side in the same unit:

    TVisibleMode  payload   2A 00 1C 27 00 00 00 00
    TScopedMode   payload   2A 00 29 27 00 00 00 00

    TVisibleMode  fieldlist 03 04 00 00 AC 3E 00 00 00 00 00 00 00 00 F2 F1  ...
    TScopedMode   fieldlist 03 04 00 00 B0 3E 00 00 00 00 00 00 00 00 F2 F1  ...

Byte-identical apart from the NAMES indices and the record ids; the per-member
attribute is `00 00` in both. There is nothing to branch on.

The failure mode is PERMISSIVENESS, never a wrong value: the debugger answers an
identifier the compiler would have rejected, with that identifier's correct
ordinal. Pinned by an assertion in `NestedEnumMember_IsNotBareVisible` so the
behaviour is recorded as a limit rather than mistaken for correctness — if that
assertion ever fails, the directive became visible and the rule can honour it.

### (historical) A bare identifier can resolve to an enum member of a NESTED type

Found by running the debugger against a real 32-bit VCL application
(`hydra_2\ExtApps\AppContainer`), which is the only way it would have surfaced:
the target has TD32 for 5 source files, an `.rsm`, and no MAP, so the VCL's
`Application` variable is in none of them.

Evaluating `Application` answers with the member of DevExpress's
`TPopupMenuKind = (External, VCL, Application)` — declared INSIDE a class in
`dxPopupMenus.pas`. `Ord(Application)` returns 2, consistent with that. The
value is not fabricated: the symbol exists. It is simply not the one the user
asked for, and Pascal says so — the members of a NESTED type are not reachable
by a bare name from anywhere. `ExprEval` falls back to
`TryResolveEnumLiteral(Name, ...)` after `ResolveIdent` misses, and that lookup
applies no scoping at all.

Contrast `Screen`, which honestly answers "not found" in the same session.

CONFIRMED ON A SECOND REAL APPLICATION (Hydra2, 2026-08-03), so it is not a
quirk of one binary.

AND NARROWED, by an attempt that FAILED and was reverted. Reading CodeView's
`LF_NESTTYPE` ($0409) — which the field-list parser recognises and skips — to
build the set of class-nested type names, then refusing enum literals from
those, changed NOTHING. The reason is worth more than the attempt: searching
both of `AppContainer.exe` and `AppContainer.rsm` for the string
`PopupMenuKind` finds it in NEITHER. The enum is not in the application's own
debug info at all — it comes from the type tables of ANOTHER LOADED MODULE.

So this is not a TD32 field-list gap. A bare identifier is resolved against
every loaded module's types, and the fix has to be about WHICH MODULE AND SCOPE
may answer, not about one reader's parse. Enums nested in a ROUTINE must keep
working either way: those ARE bare-visible inside that routine, and the test
target depends on it (`TColor = (Red, Green, Blue)` in RunTypeSampler).

Fix direction, in order of preference:
  * Do not let an enum member satisfy a bare identifier when its enum type is
    NESTED. That is a language fact, not a preference. Needs the provider to
    report the nesting — `TryResolveEnumLiteral` currently returns only the leaf
    type name (`TPopupMenuKind`), with the qualification already lost.
  * Failing that, apply the frame's uses scope, as `TryResolveConstScoped`
    already does for constants. Weaker here, because a `.dpr` transitively uses
    almost everything.

NARROWED FURTHER on Hydra2 (2026-08-03), which pins down every part of it:

  * The owning module is `cxLibraryRS29.bpl` — found by scanning the runtime
    BPLs for the string `TPopupMenuKind`; it is in no other module, and not in
    `Hydra2.exe` or `Hydra2.rsm`.
  * The declaration is `strict protected type TPopupMenuKind = (External, VCL,
    Application)` inside `class TdxPopupMenuController` (`dxPopupMenus.pas`), so
    the member is not reachable by ANY spelling from outside that class.
  * The frame's unit (`frmTABPuntiVenditaU`) does not use `dxPopupMenus` at all
    — zero occurrences in the source.
  * It answers only because the real `Application` cannot be resolved: it lives
    in `vcl290.bpl`, an Embarcadero binary with no debug info in this
    deployment. `ExprEval` step 4 (global) misses, step 5 (const/enum) then
    answers from a strictly worse source instead of reporting "not found".
  * The scan that answers is `TTD32FileReader.TryResolveEnumLiteral`: every
    `tkEnum` type in the module, every member, FIRST MATCH WINS. Requiring the
    match to be UNIQUE would not help — `Application` is unique among enum
    members.

And the uses-scope fallback is now known to be UNAVAILABLE for this shape, not
merely weaker: `GetUnitUses` is implemented ONLY by `TRsmFile`. The units
involved live in BPLs that carry TD32 and no `.rsm`, so `FrameUses` is empty and
`TryResolveConstScoped` reaches its flat any-unit path by construction. Applying
uses scope here would require teaching TD32 to report uses, which it does not
record.

So the remaining fix is the first one: the provider must say that an enum type
is class-nested, and `TryResolveEnumLiteral` must skip those. The earlier
`LF_NESTTYPE` attempt failed because it was applied to the wrong module's
reader; the type tables that answer belong to a DIFFERENT loaded module, and
that module was never the one being parsed. Re-attempting it means verifying
first that `cxLibraryRS29.bpl`'s TD32 actually carries the `LF_NESTTYPE` entry
for this type — which has NOT been measured.

## Class-member field typeId encoding on large type spaces (BLOCKS #2)

On SampleApp the type NAME shown for a class field/property is wrong whenever the
field's typeId VLE needs more than 1 byte. `TApplication.HintColor` (a
field-backed `TColor`) expanded in the variables view as a `TVarData` record
(garbage) because its type resolved wrong.

### CRACKED via controlled experiment (ground truth)

A controlled target (a generated `.dpr` emitting 17000 named
record types `T00001..T17000` and a class with one field per type, so typeIds
cross the 16-bit boundary) gives the typeId↔type correspondence WITHOUT
inference. Result — the field typeId VLE width is selected by the low bits of
byte0:

| byte0 bits   | width | typeId value                    |
|--------------|-------|---------------------------------|
| bit0 = 0     | 1     | `B`                             |
| bit0=1,bit1=0| 2     | `B or B2<<8`            (direct) |
| bit0=1,bit1=1| 3     | `(B or B2<<8 or B3<<16) shr 1`  |

Verified: T16129 (real typeId 65537) encodes `03 00 02` → `$020003 shr 1` =
65537; T17000 (69021) → `3B 1B 02` → 69021. The OLD decoder read at most 2
bytes, so any typeId > 65535 was TRUNCATED to garbage. On a single small unit
the truncation was self-consistent (decl and field truncated to the same value,
so it "resolved" by coincidence); on SampleApp's many units the truncated values
collide in the global typeId→name map → wrong type.

The earlier "`*2+1`/`shr 1` = import index" idea is dead (it matched a desynced
naive parse). The `$9F` record (5 bytes: tag + 4-byte payload, no name) and the
`$63$35`/`$35` uses-clusters are real and were obstacles to enumerating the
import area, but the import-POSITION theory is not how typeIds map.

### LANDED (A): 3-byte typeId VLE decode

`ClassMember_ReadTypeIdVLE` now decodes the 1/2/3-byte form above; M.TypeId for
3-byte ids is correct (65537 instead of 3). `RSM_SIDECAR_MAGIC` bumped to `RSI8`
so pre-fix `*.rsm.idx` caches regenerate. Suite green (332). This alone does NOT
yet fix SampleApp display — see remaining work.

### LANDED (full mapping): decode + import-index resolution

A controlled MULTI-unit experiment (UTypes declares records + aliases; a second
unit's class has one field per imported type) pinned the resolution with ground
truth: the field's **import-table index = (ImportTypeId div 2) - 1**, where
**ImportTypeId = raw VLE value shr 1** (for ≥2-byte ids). Verified exactly:
T001 importIdx 255 ↔ fieldTypeId raw 1025 (`shr1`=512, `(512/2)-1`=255); T200
→454; TAliasInt →455; TAliasStr →456 (aliases resolve too).

Implemented:
- `ClassMember_ReadTypeIdVLE` returns the RAW LE value; `ClassMember_TryDecode`
  also sets `ImportTypeId = TypeId shr 1` (multi-byte) / `= TypeId` (1-byte).
- `DecodeClassMembers` resolves `ResolveTypeNameForUnit(ImportTypeId)` first
  (owning unit's `$66` imports), then falls back to `LookupTypeName(TypeId)`
  (raw) for LOCAL class refs not in the import list (e.g. `Exception` via the
  class-hash registry — keeps `ClassTypedField_…` green).

The earlier "shr 1 is disproven" note was itself WRONG: shr 1 IS correct; the
disproof compared against a mis-counted import list. Verified green (332) and on
the controlled target (imported records + aliases all resolve).

### LANDED for SampleApp: `$9F` handling in the import parse

`CollectImportsAt` now advances over the `$9F` record (5 bytes, no name, no
slot). Forms' import list went 119 → **377**, and the low-to-mid fields now
resolve correctly on SampleApp:
`HintColor` → **TColor** (was `TComparer`), `FDefaultFont` → TFont,
`FIcon` → TIcon, `FHint` → UnicodeString. `RSM_SIDECAR_MAGIC` bumped to `RSI9`.
The originally-reported bug (HintColor expanding as a TVarData record) is fixed.

### LANDED: principled import parse + resolution that keeps the suite green

`CollectImportsAt` drops the heuristic band-aids ($9F 5-byte record handled;
uses-cluster `[$63]* $35 LEN Name` extent is the smallest one landing on a
structurally-valid next record via `IsImportRecordStart`, else STOP; the 32-byte
skip-1 resync is gone — unknown tag STOPs the walk). Kept.

Member-type resolution (`RsmFileReader.DecodeClassMembers`), current and green:

1. `ResolveTypeNameForUnit(UnitName, M.TypeId, UnitImports, FUserTypes)` — the
   declared/1-byte path (`ResolveTypeNameForUnit` needs an EVEN id; 1-byte
   typeIds are even). Resolves single-unit declared types.
2. if empty AND multi-byte (`ImportTypeId <> TypeId`):
   `ResolveTypeNameForUnit(UnitName, M.ImportTypeId, UnitImports, nil)` — the
   import-index path. `ImportTypeId = raw VLE shr 1` is even and selects the
   owning unit's `$66` entry. Tried BEFORE the global lookup.
3. if still empty: `LookupTypeName(M.TypeId)`.

> The earlier attempt that used ImportTypeId-only + dropped `FUserTypes` + a
> class-hash candidate fallback REGRESSED the suite (`High(TWorkMode)`→Pointer,
> dyn-array eval hang) — it was validated only against a stale adapter
> (build_runner does not rebuild the EXE). Reverted in `3248e0e`; the green
> reorder above landed in `9726203`. The `FClassHashCandidates` fallback is no
> longer in this path.

Verified on SampleApp (`9726203`): `HintColor` → **0 [TColor]** (the originally
reported bug), `HelpSystem` → IHelpSystem, `DefaultFont` → TFont, `HintControl`
→ TControl, `Icon` → TIcon — correct via the import-index path.

`RSM_SIDECAR_MAGIC` stays `RSIB`: member-type resolution runs at evaluate time,
not in the sidecar, and the import parse is unchanged — no bump needed for the
resolution reorder.

### LANDED: drill-down gated by member TypeKind (no garbage expansion)

`DapServer.FieldDrillDownRef` now takes the member's `TypeKind` and refuses to
allocate an expansion unless the kind can hold sub-members (class / record /
interface / dyn-array / array), or is unknown (so the RTTI-offset fallback can
still type an RSM-untyped field — that path keys on the real RTTI field's own
expandability). Killed the pervasive bug where every ordinal property expanded
into bogus class members (e.g. `Application.Active` → `SerialNumber
[TCustomAttributeClass]`, `FZoomInCursor [WordBool]`). Suite green (332).

### LANDED: getter-call hang guard (was the "dyn-array hang")

`ResolveRsmMethodProp` (ExprEval) defaulted an unresolved property type to
'Pointer' before invoking the getter. For a managed/var-out return (dyn-array /
string / Variant / large record) that guess mis-sets the calling convention; the
synthetic call never returns to the INT3 trap, so `RunMethodCall`'s
`WaitForDebugEvent(INFINITE)` blocks forever and the adapter hangs. It now
refuses the call when the return type is unknown
(`<name: getter return type unknown>`). PROVEN by gating type resolution so the
dyn-array getter property resolves empty: the two dyn-array tests then fail
GRACEFULLY instead of timing out. This was the real cause of the "dyn-array eval
hang" the earlier ImportTypeId-only attempt hit — not the resolution itself.

### REMAINING (gaps, in fix order)

> **SUPERSEDED for the variables view (commit `fd4be94`).** The variables-view
> member display now resolves class members through the embedded **TD32** first
> (`TDapServer.GetDisplayMembers`), which carries correct member types AND byte
> offsets for the full class hierarchy. On SampleApp this fixed every member that
> the RSM index mis-typed or mis-offset (FMainForm [TForm], BiDiMode
> bdLeftToRight, ModalLevel 0, HelpSystem [IHelpSystem], Title 'Sample App', ...)
> WITHOUT extending the RSM declaration-section parse at all. So gap #1 below
> (reverse-engineering the RSM type-declaration block to push the import index
> past 377) is **no longer worth doing for the variables view** -- TD32 is the
> source of truth there. It would only matter if RSM had to stand alone (remote
> debugging without a `.debug` section); RSM stays as the fallback + ExprEval
> source. The full goal is to drop RSM entirely (see "Drop RSM" below): that
> needs ExprEval ported to TD32, not more RSM parsing.

1. ~~**Extend the import parse through the unit's type-declaration block.**~~
   (Superseded -- see the note above. Kept for reference / the RSM-only path.)
   Forms' `$66` import list reaches idx **377** (commit `8c2fe61`
   added handlers for `$63$65` inner-uses, `$25` enum members, `$9C 08` doc
   comments, `$37` class-init fields, and hardened `IsImportRecordStart` against
   `$64/$65` and stray-`$9F` false matches). Member typeIds resolve as: index =
   `(ImportTypeId div 2) - 1`, ImportTypeId = raw VLE shr 1. Confirmed via a
   `MEMTYPE` probe on TApplication:

   | member                | ImportTypeId | index | result                |
   |-----------------------|-------------:|------:|-----------------------|
   | FHintColor            | 450          | 224   | TColor ✓ (idx<377)    |
   | FBiDiMode             | 420          | 209   | TBiDiMode ✓           |
   | FMouseControl         | 490          | 244   | TControl ✓            |
   | FInitialMainFormState | 334(approx)  | 166   | TWindowState ✓        |
   | FDefaultRoundedCorners| 756          | 377   | WRONG (idx = nImports)|
   | FModalPopupMode       | 784          | 391   | WRONG                 |
   | FMainForm             | 790          | 394   | WRONG (→ IEnumerator) |
   | FOnGetMainFormHandle  | 888          | 443   | WRONG                 |

   So everything with index < 377 is correct; index ≥ 377 falls to
   `LookupTypeName(rawOdd)` = a colliding wrong type. The `$66` type-refs DO
   continue past 377 (to ≥444), but they sit AFTER a long type-declaration block
   that the parse cannot yet size. The same unreached range also yields wrong
   field OFFSETS → garbage VALUES (`ModalLevel`=20654968, `HintPause`=17601024,
   recurring 0x13B2B78).

   The blocking block is the unit's own type declarations, interleaved:
     - `$2A LEN Name <core>` type definition (TScrollBarKind, TFormBorderStyle…)
     - `$26 LEN .Name <core>` forward-ref (name has a leading '.')
     - core is 10 OR 13 bytes (first payload byte differs: `A8/E0/A0` ⇒ 13,
       `80/88` ⇒ 10 — hypothesis from 5 samples, NOT confirmed), optionally
       followed by a `$9C` doc.
     - `$9C` doc subkinds seen: `9C 08`, `9C 01`, `9C 13`, all `</summary>` text
       terminated by `$FF`. PROBLEM: `9C` is overloaded — `9C 1D` appears as
       DATA inside `$25` enum payloads, so a doc cannot be recognised by `9C`
       alone (relaxing the `9C 08` guard regressed the parse). Disambiguation
       likely needs the preceding record's context (a doc only follows a $2A/$26
       core), not a global tag test.

   A tried `$2A/$26` handler (smallest-valid-landing) parsed several type decls
   but stopped at `$2A PHintInfo`'s `9C 01` doc and added zero `$66` (the type
   slot count stayed 377), so it was reverted as net-zero + desync surface. The
   real fix needs the type-decl core-length and the doc-vs-data `9C`
   disambiguation worked out from format notes / controlled targets, NOT
   per-obstacle landing guesses.

   DEEPER FINDING (second push, also reverted): the block past idx 377 is the
   unit's FULL declaration table, not a list of compact type refs. It contains
   `$2A` type definitions (incl. nested/anonymous names like
   `TApplication.TBiDiKeyboard`, `:TApplication.:1` — leading `.`/`:` and
   embedded `$`, so a `ValidDeclName` looser than `ValidUnitName` is needed),
   `$26` forward-refs, `$25` enum members, `$9C` docs (subkinds 01/08/13/17, all
   `</summary>` text + `$FF`), AND full class definitions with member records
   (`$20` var / `$2C` field / `$2E` method / `$31` property — e.g. right after
   `$2A TApplication` comes `$20 0B Application`, the global var). The type-decl
   cores are variable-length (a bit5-of-first-byte rule was DISPROVEN: two `80`
   cores were 9 and 10 bytes). nImports stays 377 through the whole block.

   So the unit type table is almost certainly `[$66 imports] + [type decls]` with
   ONE numbering: FMainForm's index 394 = 377 + ~17th type decl, which should be
   TForm. To confirm + fix: parse the declaration section counting `$2A`/`$26`
   as type slots (append their names to the per-unit list) while SKIPPING the
   var/member/doc records between them (member extents via the existing
   `ClassMember_FindRecordEnd`). VERIFY with the MEMTYPE probe that FMainForm ->
   TForm before trusting it. This is a substantial declaration-section parser,
   not a landing guess — do it deliberately. A doc-aware smallest-valid-landing
   `$2A/$26` skip + `ValidDeclName` got the walk through several nested type
   decls before stalling on the `$20` global-var record; that code is the
   starting point (reverted, small to redo).

   Once import indices ≥377 resolve, the `LookupTypeName(rawOdd)` collision guess
   can be dropped (correct-or-unknown) — but NOT before: it is load-bearing on
   single-unit targets (TestTarget's `TWorkMode` enum and
   `Exception.FInnerException` resolve only through it; the import-index path
   can't reach them, so dropping it fails High(TWorkMode) and
   ClassTypedField_ResolvesViaClassHashCandidates).

   A `DAP_LOG`-gated `IMPORTSTOP` probe (logs the stop offset + bytes for the
   Forms unit) and a `MEMTYPE` probe are the tools for this; re-add the MEMTYPE
   one when resuming.
2. **RSM getter→method hash linkage for non-field-backed getters.** On SampleApp,
   getter-backed properties whose getter is not field-backed fail to link:
   `HintControl` / `ActiveFormHandle` / `DialogHandle` / `MainFormHandle` show
   `<.HintControl not found>` when expanded, while string getters work
   (`ExeName`, `Title`, `CurrentHelpFile`). In RsmDot's cmkProperty branch the
   property's `GetterHash` matches no decoded method member (FieldOffset=0,
   GetterName='' on the RSM-only path) → falls through to `<.%s not found>`
   (ExprEval.pas:1354). Work out why some getters link and others do not (getter
   method record not decoded / hash algorithm mismatch). NOTE: the variables
   view no longer hits this (TD32 supplies the getter name + the on-demand node);
   this remains only for the RSM/ExprEval path.

### RSM dependency removed -- RESOLVED (2026-07-01)

The `.rsm` file is no longer required. See PROJECT_STATE.md ("RSM is optional")
for the shipped behaviour. Summary of what the investigation actually found
(corrected against the earlier, partly-wrong hypothesis above):

- **The `.dcp` is RSM-format** (both parsed by `TRsmFile`) and is NOT gated. So a
  BPL target never needed `.rsm` at all -- its `.dcp` supplies the rich Pascal
  type/member/property/enum/uses data. Only a MONOLITHIC exe (no `.dcp`) used
  `.rsm` as its sole RSM-format sidecar.
- Measured with a `NO_RSM=1` gate: 85 mono failures, 0 BPL failures. **~73
  cascaded from ONE root** -- the eval tests used `TheWidget`/`TheStuff`, the
  `.dpr` program-main-block inline vars, as the receiver. A one-off probe that
  walked the TD32 main-block scope proved those inline vars are **genuinely ABSENT from
  TD32** in every record kind -- NOT a decodable parser gap (the earlier "decode
  the main-block scope" plan was moot). Resolution: the eval tests were
  **realigned** to a portable named-proc receiver (`W`/`S` created in
  `RunEvalTests`, marker `EVAL_BODY`, runs in both scenarios) -- TD32 resolves
  those. A one-off TD32-vs-RSM parity probe confirmed TD32 already carries full class members
  (offsets+types incl. NonRtti), enum/set metadata, getter `Result` locals, and
  the class hierarchy for a mono exe -- so property/method/enum/is-as eval work
  WITHOUT `.rsm` once the receiver is TD32-visible.
- **5 capabilities remain RSM-format-only** (data absent from TD32; each guarded
  by `SkipIfNoRsm`, which skips ONLY in the mono scenario when `.rsm` is off --
  a BPL keeps them via `.dcp`, a mono exe keeps them with a fresh `.rsm`):
  1. `.dpr` program-main-block inline-var locals (compiler emits no TD32 record).
  2. Date/time alias fidelity -- TD32 flattens `TDate`/`TTime`/`TDateTime` to
     `Double` (`LookupTypeKind('TDate')=$00`); the alias survives only via RSM.
  3. Cross-unit uses-scope resolution (`IUnitUsesProvider`) -- TD32 has no
     uses-graph to pick the used unit for ambiguous names.
  4. Unit-scoped consts (`IUnitScopedConstProvider`/`FindConstInUnit`) -- const
     values are not in the TD32 symbol table.
  5. Nested-proc inline `Variant` local (`vnest`) -- absent from TD32.
- Enum/set + free-proc/method return-ABI (old gaps #3/#4) turned out to be part
  of the receiver cascade, not standalone TD32 gaps -- fixed by the realignment.

Probes: one-off walkers — a TD32 main-block scope dumper and a TD32/RSM parity
dumper (not retained; the findings above are the record).

### Also landed earlier (independent correctness): `ValidUnitName`

`CollectImportsAt` gates `$63$64 / $64 / $65 / $6E` records on a
printable-identifier name so a stray byte cannot masquerade as a unit-ref and
swallow following records. Kept (correct on its own). The earlier import-area
truncation analysis ($9F 5-byte record, `$63$35`/`$35` uses-clusters, the
32-byte stall) is now secondary — it mattered only to the dead import-position
theory; the live work is (B)/(C) above.

**Sidecar caveat:** `*.rsm.idx` is NOT auto-invalidated on parser changes, so a
parse-changing fix is masked until the magic bumps. `RSM_SIDECAR_MAGIC` is now
`RSIB`. Bump it again on any future change to what `CollectImportsAt` /
`ParsePerUnitImports` write into the sidecar (member-type resolution itself runs
at evaluate time and does NOT need a bump).

Probe scaffolding for this diagnosis was a set of one-off dumpers (not retained;
recreatable from the record layouts in `RSM_FIELD_OFFSETS.md`): a field→raw
bytes→expected type dumper, per-unit import dumps for a single unit and for all
units (the latter with no-truncation resync), a `$08` TypeInfo enumeration, and a
stall finder that locates the import-parse stall offset + bytes.

## Live MCP findings — triage 2026-08-03

`MCP_LIVE_FINDINGS_TODO.md` is a LOCAL working file (`.gitignore:71`), so its
checkboxes never reach the repository. Conclusions that outlive the
investigation belong here instead.

- **F22, `list_breakpoints` reporting `verified:false` for planted, firing
  breakpoints — ALREADY FIXED.** `NotifyBreakpointFlips` writes the recomputed
  state back through `StoreVerifiedState` into the records `ListBreakpoints`
  returns, in both directions, so a module unload cannot leave a client
  believing a breakpoint is still live. Guarded by
  `Bpl_ListBreakpoints_ReportsVerified_AfterPackageLoads`. Only the local
  checkbox was stale.

- **F16, `get_locals` disagreeing with `evaluate` on an `on E:` local — DOES NOT
  REPRODUCE.** Re-measured on the clean repro the note asked for
  (`--run-exception-handler`, stopped INSIDE the handler at `{BP:EXC_HANDLER}`),
  both bitnesses: the two paths agree exactly — same address, same type,
  expandable. The original observation was taken at the FIRST-CHANCE stop, which
  is on the `raise` line where `E` is not yet assigned, so both paths were
  reading an unassigned slot and disagreeing about garbage.

  Checked while there, because that uninitialised read declared a string of
  15 144 541 characters: `TDelphiValueReader` caps the read at its
  `MaxStringLength` (4096 unless an MCP request raises it) and appends
  `…(N chars total)`; above 4096 a length is believed only after the header and
  the memory range check out (`DAP_DEBUGGER_ARCHITECTURE.md`, "String length
  limit"). Recorded because a garbage length is precisely where an unbounded
  read would bite.

Still open there, unchanged and all low: F5 (opaque pointer fields show an empty
type, deferred), F21 (`detach_debugger` on a LAUNCHED session terminates instead
of refusing), F23 (after ATTACH, already-mapped modules are not symbolicated
until something forces a load — visibility fixed, root cause deliberately not).

## A one-off suite failure that would not reproduce — OPEN, but now REPRODUCIBLE ON DEMAND

`TDebuggerTestsBpl.Test_RtlStringGetter_VarOutFromPropertyType` failed once,
during an ordinary full-suite run, with:

    SL.Text ... got: <TStrings.GetTextStr not found>

Hunted 2026-08-03 and NOT reproduced: 10 consecutive runs of that test in
isolation, then 3 consecutive full-suite runs, all clean (13 attempts).

Isolation passing is itself informative — it says the trigger is not in the
test but in the surrounding load. The message points at symbol INDEXING rather
than at the var-out ABI the test is about: an RTL symbol was absent at the
moment `evaluate` asked for it, in the BPL scenario, on the request right after
a stop. That is the same signature that got the background prefetcher shipped
disabled (see "PARTIAL: background symbol PREFETCH" in `TASK_RESUME.md`), and
`GetStackFrames` already refuses to cache a walk taken while
`AnyBackgroundIndexingPending` — the evaluate path has no equivalent guard.

Left open on purpose. A flake that cannot be reproduced is not a flake that has
been fixed, and writing it off as noise is how it comes back as a field report.

**2026-08-09 — a repro finally exists, and it confirms the load hypothesis.**
Running the suite as concurrent worker processes (`RunTestsParallel.exe --jobs N`)
makes the failure appear as a function of N, with the same message:

| jobs | runs | this failure |
|---|---|---|
| 1, 2, 4, 6, 8, 10 | 12 | never |
| 12 | 3 | 1 |
| 20 | 1 | 1 |

So the trigger is contention around the stop, not anything in the test — which is
exactly what "passes in isolation, fails under load" said, now with a dial. This
is also why `MAX_WORKERS_CAP` in `RunTestsParallel.dpr` is 8 and not 16: the
suite stops being trustworthy above it.

Next step: run `--jobs 16` in a loop with adapter logging on and capture
`%TEMP%\dap_adapter.log` from a failing worker — the indexing state at that
moment is logged. The suspected gap is unchanged: `GetStackFrames` refuses to
cache a walk taken while `AnyBackgroundIndexingPending`, and the evaluate path
has no equivalent guard. Fixing it is a prerequisite for raising the cap.

**Until it is fixed, the classifier is the sequential re-check in
`RunTestsParallel.dpr`, not a human.** When this failure (or any other) appears
in a parallel run, the failing tests are re-run once with a single worker; a test
that then passes is reported as `LoadSensitive` in `TestResults.xml` and named on
the console as "not a code defect", and the run stays green. That is what makes
the parallel default safe on machines smaller than the reference one — where the
same deadline can be missed well below 12 workers. It also means the evidence
arrives labelled: a `load-sensitive` count above zero in a report IS this
question recurring, and the re-check log
(`DebuggerTests\Win64\Debug\RunTests_recheck.log`) says which tests.

**2026-08-29 — seen once at EIGHT workers, and it names a wrong type rather than
a missing one.** `NestedTypeNames_ResolveOnBothBitnesses` failed one run in seven
and passed the sequential re-check, with:

    x86 EmptyCols -> $134720 (EVariantInvalidNullOpError)  [EVariantInvalidNullOpError]

`EmptyCols` is an empty SET. Rendered as an address plus the class that happens to
live there, it says the evaluate path could not resolve the variable's declared
type and fell back to reading it as an object pointer -- the same "symbol not
there yet" gap as above, but returning a confident wrong answer instead of a
blank. Two things follow: the missing guard is worth more than the raised cap,
and whatever fills it should make an unresolved type FAIL rather than degrade
into a pointer render. That second half is issue #11, tracked on its own because
it is a defect in the evaluate path rather than an open question about load.

Measured while turning the symbol prefetcher on by default; it is NOT attributed
to the prefetcher (seven runs on, one occurrence; three runs off, none -- far too
small a sample to separate). The prefetcher does not touch the main executable's
symbols, which is what this test reads.

The per-adapter logging this question's "next step" asks for now exists:
`DAP_LOG=1` on the runner gives every adapter its own file via `DAP_LOG_PATH`,
and the timeout messages name it.

## MAP ghost line records — where do they come from?

Measured 2026-09-21 on the Win32 Hydra2SingleEXE MAP (build of 2026-08-03). A
unit that instantiates a generic (e.g. `dbConn.Pkg<TPkgGiri>` in
`frmTABEsclusioneGiriPVU`) often has NO `.text` section for the generic's file.
It has only a one-record `.itext` section of that file (`Oracle.pas` line 1321,
the generic's `end;`), at an address outside the unit's own range: 531 of 538
foreign-file `.itext` sections. The reader no longer depends on the answer:
it drops any record outside its own unit's code according to the detailed map
(`DAP_DEBUGGER_ARCHITECTURE.md`, "Not every line record is where it claims to
be"). What stays open is only WHY the linker leaves them.

**Hypothesis (unverified):** the linker keeps one copy of each duplicate generic
instantiation and discards the others. A discarded copy leaves behind its last
line record, at whatever offset the discarded code would have had. Every ghost
line is a line of generic code (`Pkg<T>`'s `end;`, the anonymous method in
`TList<T>.Pack`, the abstract methods of `TComparer<T>` / `TEqualityComparer<T>`),
which fits.

**What would settle it:** a fixture with two units that both instantiate the
same generic method with the same type argument, plus a third unit that
instantiates it with a different one. Build it with a detailed MAP and check
which units keep a `.text` section for the generic's file and where the others'
records land. Also open: whether Win64 has the same ghosts in `.text` (it has no
`.itext`; its MAP showed only 4 shared addresses).

## Large-project scale (SampleApp / 780 MB RSM)

- **Cold-start scan duration — MEASURED 2026-08-03.** On
  `Hydra2SingleEXE.rsm`, a **523 MB** RSM from a real single-exe build of the
  ERP client:

  | | time | peak working set | sidecar |
  |---|---|---|---|
  | cold (no `.idx`) | **7.7 s** | **692 MB** | 36 MB |
  | warm (`.idx` present) | **0.06 s** | — | reused |

  So the one-time cost is seconds, not minutes, and every later session pays a
  freshness check only. The peak working set during the build is the number to
  watch: it is ~1.3x the file, so a machine indexing several large containers
  at once (PrebuildIdx defaults to 2 workers) needs headroom.

  Measured with `PrebuildIdx`, which builds the sidecar through the same
  `TRsmFile` path the adapter uses, so this is the adapter's cost and not a
  tool-specific one.

- **Memory footprint under a live session** — STILL UNMEASURED. The number
  above is the INDEX BUILD, not an adapter that has been stepping through a
  many-package application for an hour. Not the same question.
- **Symbol lookup latency** — STILL UNMEASURED. Nothing times an individual
  resolution at a stop; the raw stack sweep is the only operation that reports
  its own duration.

- **`.map` is not covered by PrebuildIdx, and it used to lie about why.** The
  tool indexes `.rsm` and `.dcp`; a MAP sidecar is built by the adapter itself
  on first use. An explicit `.map` argument bypassed the extension filter and
  was fed to `TRsmFile`, which scanned 137 MB for **60 seconds** and reported
  "unparsable or not writable" -- blaming a file that parses perfectly with the
  right reader. It now refuses in 0.02 s and says which extensions it covers.

## Process / repo

- **When does `vscode:uninstall` run after an uninstall from the Extensions
  view, and in the other editors of the family?** Measured only for
  `code --uninstall-extension` in VS Code 1.142 (isolated profile): the hook ran
  at the SECOND start (`TRAPS.md` "Releases"). The UI path, Insiders, Cursor,
  Windsurf, VSCodium and Trae are unmeasured, so the README's description of the
  cleanup ("at a later restart") is a lower bound, not a promise. To settle it:
  uninstall from the UI of an isolated `--extensions-dir` / `--user-data-dir`
  instance and read `sharedprocess.log` ("Marked extension as removed",
  "Running post uninstall script") across restarts. Until then
  `Setup.exe --uninstall` is the cleanup that does not depend on the hook.

## Open items recovered from the task journal (2026-08-08)

Carried over when `TASK_RESUME.md` was cut back to a cursor. All of these were
open at that date; none had a home in this file.

### Reverted, and not to be retried blindly

**Labelling an interface with its concrete class via the interface-table search.**
Reached from an arbitrary formatted value it walks into module data where the RTTI
readers raise `EIntOverflow` and fail the whole `variables` request. Bounding by
the OS allocation did not help (the object and the reference share a region), and
bisection did NOT converge — `IsClassInstance`, `GetInstanceSize`,
`GetInstanceClassName` and the table walk each stayed implicated. **Cause not
located.** The concrete-class label therefore remains x64-only through IMT-thunk
decoding. The interface-table mechanism itself IS used, and green, for member
ACCESS through an interface.

### Deferred refactor: the x64 class was never extracted

`Win64Debugger.pas` is now `WinDebuggerBase.pas`, which is what the name needed to
stop claiming — the unit holds the architecture-NEUTRAL engine and debugs 32-bit
targets too. What was NOT done is extracting a `TWin64Debugger` into
`WinDebuggerX64.pas`: the base class still carries the x64 seam implementation as
its DEFAULT and `TWin32Debugger` overrides it. Splitting means promoting whatever
private state those ~12 seam methods touch to `protected`, which is a real design
change to a 4000-line unit rather than the pure move the plan assumed.

### Still open, logged not fixed

- **RSM resolves nested type names wrongly on Win32 too** (`Col` ->
  `PPCharArray`). TD32 wins at runtime so nothing is visibly broken, but a binary
  with RSM and no TD32 would show it.
- **`<.Field not found>` loses the receiver** — it should name the class.
- **`Length()` returns `Int64` where Delphi says `Integer`**, and a dynamic array
  reports `^Element` as its type rather than `TArray<T>`.
- **STRING arguments to a synthetic method call fail** with a bare
  `<method invocation failed>` that gives no reason. Float / Int64 / Currency
  arguments work.
- **A Win32-only duplicate `Testtarget` frame** appears in the main block.
- **Win32 stack walk**: frame 1 can still render as `0x14FF318 (unknown module)` —
  a stack address mistaken for a return address by the i386 EBP walk.
- **An unresolved local does not fail loudly.** Without RSM, `TheWidget` falls
  through and binds to a GARBAGE global address, then displays plausible wrong
  values (`TheWidget.FName` read as `'Windows 11'`). A guard that refuses instead
  of silently binding to an unrelated global is worthwhile regardless of RSM
  policy.

### `Application` on a real host: which provider offers RVA $1C38

On a live `bds.exe`, a bare `Application` resolved to a bogus code-resident
RVA `$1C38` (VA `$2D1C38`, Raw `$F8BAE850`, no type) EARLY in startup and
correctly to `$4295900 (TApplication)` later in the SAME session — so it depends
on which providers have registered, not on the expression. **WHICH provider offers
`$1C38` is still unknown.**

An earlier note blamed "the DLL MAP is registered unscoped". That was WRONG and is
retracted: `EnsureModuleMap` shifts a module MAP into exe-RVA space and registers
it range-scoped through `AddModuleProvider`, so a `vcl290` RVA cannot surface as a
bare `$1C38`.

**The means to answer it already ships**: `EvaluateGlobalName` now dumps EVERY
candidate when it refuses — RVA, VA, data/code classification, whether the address
is a function entry, and the nearest function name. The instrumentation was left
in deliberately so that the next live run NAMES the provider instead of producing
another guess. Do not write a probe for this; run the adapter.

Full resolution needs unit-scoped AND module-scoped MAP globals.

### Live hazard: `LookupEnumInfo` mutates a dictionary without the lock

`TRsmFile.LookupEnumInfo` mutates `FEnumInfoByName` (lazy set base-type
resolution) WITHOUT `FLock`, while the index thread writes the same dictionary
under it. A rehash under a concurrent read is an access violation — the same class
as the `LookupTypeName` bug fixed 2026-07-20. Verified still unlocked at
`DebuggerCore\RsmFileReader.pas:3498-3510`. Four-line fix.

### Sidecar policy: two open decisions

- Sidecars are written into the Embarcadero `Bpl\Win64` / `Dcp\Win64` directories.
  Moving them to a user-writable cache changes the freshness contract, the
  `PrebuildIdx` workflow and the shipped-corpus story.
- **Two disagreeing freshness rules for the same question**:
  `RsmFileReader.pas:664-665` accepts sidecar mtime >= source, while
  `PeSymbolSupport.pas:69-81` uses a different rule.

### Machine state: the shipped `.idx` corpus on this machine is degraded

The `.idx` sidecars sitting in the local Embarcadero `Bpl\Win64` / `Dcp\Win64`
trees do NOT match what the current parser produces: `PrebuildIdx -verify`
reported **6/6 MISMATCH** against them, while HEAD-built ones verify 6/6. They
predate the 2026-07-20 two-wave index fix — that is, they are the degraded, LOSSY
indexes. Because sidecar freshness is decided by mtime and not by content, they
are accepted and served **silently**.

Until someone runs `PrebuildIdx -r -force` over those trees, every debug session
against a DevExpress / Spring / Tee package on this machine gets an index missing
an unknown subset of resolved type hints, and nothing reports it. This is also the
standing first explanation for any future "types missing for package X" report.

### TD32 locals are exposed for DLL/BPL modules too

`EnsureDllTD32` sets `Obj.ExposeLocals := True`, not only the main exe's TD32.
Without it, a BPL whose RSM has zero locals for a function — while its TD32 has
them — shows empty locals and `Self: not found`. Regression test:
`Test_Bpl_Td32Only_LocalsVisible`.

## Breakpoints still planted where there is no code, or missing where there is — after increment 4

The profiler plan's increment 4 (2026-11-27, on `feat/profiler-coverage`, not
in a release) replaced the 0.9.3 stopgap: a source breakpoint is refused where
the routine analysis shows there is no instruction, and a unit's final `end.`
is recognised without looking at bytes (`DAP_DEBUGGER_ARCHITECTURE.md`,
"Breakpoints"). Releases up to 0.9.3 refuse only an address whose byte is
zero: on one large x86 image that is 827 of the 1 421 records on a unit's
final `end.`; the other 594 are still planted there.

What the analysis does not close:

- **An unconfirmed record is planted, good or bad.** The analysis cannot tell
  which it is: 2 108 records on a large x64 image and 34 682 on the x86 one,
  nearly all good code (on x86 without a MAP, mostly the bodies of anonymous
  methods). A record that is skewed but happens to land on an instruction
  boundary is planted too, and stops at the wrong place.
- **A fixed-base module that had to move and has no entry point is never
  analysed** (its relocation has no observable end), so it keeps the zero-byte
  fallback. A module already loaded at attach is taken as relocated at once;
  that path has no test. Since 0.9.4 a module loaded by an evaluation is taken
  the same way once the call has returned.
- **The first source breakpoint in a very large module still costs what the
  routine analyzer's set-up costs**: 65 ms and 13 MB on a 620 MB x64 image
  (`.pdata` and the funclet links, read for the whole module), 28 ms on the
  530 MB x86 one (import names and the pass over routine names). The code map
  is no longer part of it. Reading `.pdata` per routine would remove the rest;
  not done.
- **No fixture has a line record inside an instruction**, so that refusal is
  tested on the decision function, not through a live breakpoint.

## Found while fixing the engine defects of 0.9.4 — OPEN

Found 2026-11-28 while the entries that stood here were fixed (a detach at an
exception stop, a memory write over a breakpoint, modules loaded and unloaded
by an evaluation, the address conversion for a module under the executable,
locals where the frame is not at `rbp`, a MAP reader with nothing to index,
the overflow-checking switches of `WinDebuggerBase.pas`). None of these is
fixed.

- **The DevTools still compile the engine without range and overflow
  checking**, and nothing traces a check exception inside the adapter or the
  MCP server process: `RUNTESTS_TRACE_CHECKS` sees the runner only, so in
  those two a check exception that a `try..except` swallows (a symbol format
  skipped, a module's callback) shows in the log and nowhere else.
- **A funclet that is not shaped like dcc64's finally funclet keeps the old
  frame.** The routine's frame is found from the funclet's prologue
  (`push rbp`, pushes, `sub rsp`, `mov rbp, rsp`, then optionally
  `mov rbx, rdx` or `mov [rbp+d], rdx`). Not recognised, and left as before:
  the thunk the compiler puts in front of a `finally` nested in a `finally`
  block (`sub rsp; mov rdx, [rdx+8]; call`), which has no line record in the
  fixtures; the handler funclet of a `safecall` routine; anything `-$O+`
  shapes differently. Not measured on a large image.
- **In a funclet whose block changes `rdx` without having saved it**, a stop
  behind that point takes the nearest activation of the routine on the stack.
  That is the wrong activation when the routine recurses and an inner
  activation is still below the one being unwound. The compiler saves `rdx`
  whenever the block needs the frame after a call, so this needs a block that
  does not use the routine's frame at all behind a call; no fixture has one.
- **The disassembler does not name code in a module under the executable.**
  `TZydisDisassembler.Symbolicate` still returns early for an address below
  the image base, the test `VAToRva` had. Display only.
- **A module unloaded and loaded again inside ONE evaluation** is now told to
  the session as an unload and a load, in that order (it used to be told
  nothing, which left the breakpoints of the first mapping flagged planted in
  a mapping that never had their bytes). No fixture does that.
- **The names the routine analysis recognises come from the first routine
  provider only when a part of the map is used.** With the whole map, a
  routine taken from the second provider (x86: the body of an anonymous
  method, named by the MAP) is also looked at, so one whose MAP name contains
  `Halt0`, `DelphiExceptionHandler` or `HandleFinally` is taken for that RTL
  routine. That is a misreading the part does not repeat; it is also the one
  place where the two can differ. None on the fixtures or on the 530 MB x86
  image with its MAP (`BreakpointPlanProbe -compare`).

## Found while fixing the queued-trap, failed-handler and index-thread defects — OPEN

Found 2026-11-28 while those three were fixed (`TEST_CATALOG.md`, "AN"). None
of these is fixed.

- **A watchpoint hit by ANOTHER thread during a synthetic call leaves a stop
  that cannot be resumed.** `RunMethodCall` aborts the call on a data
  breakpoint hit whatever thread raised it, puts the CALLING thread back and
  returns with the other thread's event held. The stop's resume releases the
  event under `ResumeTid` (the calling thread): `ContinueDebugEvent` fails,
  nothing is continued, and the process stays suspended. Inside a hit
  handler (a condition that calls a function) the handler's own continue
  fails the same way. Read from the code, not reproduced: it needs a
  watchpoint written by a second thread while an evaluation runs.
- **A synthetic call that ends the process leaves its exit event pending.**
  The pump returns on `EXIT_PROCESS_DEBUG_EVENT` without continuing it and
  without setting `FHasExited`; the session learns of the exit only if a later
  resume happens to release that event under the right thread. Read from the
  code.
- **The handle of a load event whose handler failed is not closed.** The
  fallback of a failed handler cannot know whether the handler had closed
  `LOAD_DLL_DEBUG_INFO.hFile` already, and closing it twice could close a
  handle value that was reused meanwhile; it is left open, and the DLL's file
  stays locked until the debugger ends. A module loaded by such an event is
  also unknown to the session (no symbols, no breakpoints in it).
- **A corrupt detailed-map row overflows `TMapFile.TryParseCodeRangeRow`.** An
  offset of 16 hex digits with the top bit set (`0001:FFFFFFFFFFFFFFF0`)
  carries when added to the segment's address: `EIntOverflow` in a checked
  build, which ends the MAP's index before anything is published. Now caught,
  logged and told (the test of the index-thread guard uses exactly this row);
  whether such a row should be skipped instead is open. An unchecked build
  (the DevTools) wraps silently.

## Entry records the entry rule leaves as they were — OPEN

Found 2026-11-29 while fixing the record at a routine's entry
(`DAP_DEBUGGER_ARCHITECTURE.md`, "The record at a routine's entry"; measured with
`DevTools\RoutineEntryProbe` on Hydra2SingleEXE). Three shapes keep the old
behaviour -- the entry's record taken for a `begin` and a breakpoint on it moved
to the next record -- because the first instruction alone does not tell them
apart from a `begin`:

- a unit's `finalization` (and some `initialization`) section whose first
  statement shares the entry's record with the prologue (`GLocalSink.Free;` in
  `TestTargetCollider`, `dxUnitsLoader.RemoveUnit(...)`): a breakpoint on that
  statement stops on the section's `end`, past it;
- a hand-written `asm` routine whose first instruction is a `push`: a
  breakpoint on that line stops on the second line;
- x86 only: a routine with a frame whose `begin` record ends with the jump to a
  loop's test (1 075 routines of the x86 Hydra2SingleEXE, 2 in the fixtures,
  `ProfilerSample.Worker`): the body start is the loop's BODY, so a step into
  such a routine runs to the body and runs free when the loop does not run, and
  a breakpoint on its `begin` stops once per iteration. The jump's target is the
  real body start; whether a breakpoint on `begin` should stop there (once per
  pass of the test) is the open question.

The procedure record's debug start (TD32 `S_GPROC32`, `+16`) may say where the
compiler thinks the preamble ends; it is not read, and a MAP or an RSM does not
have it.

## Suspend counts left behind by an adapter that dies attached — OPEN, not fixable here

Recorded 2026-11-29 with the fixes to the hold (`DAP_DEBUGGER_ARCHITECTURE.md`,
"The other threads are held while the byte is away"). In attach mode with
`killOnDetach` false, an adapter (or MCP server) that is killed without a clean
detach -- the process ended from Task Manager, a crash of the debugger itself --
cannot resume what it suspended: every thread the hold was holding at that
moment keeps the suspend count the debugger gave it, in a program that Windows
lets live on (`DebugSetProcessKillOnExit(False)`). Step isolation had the same
exposure for the length of a step; the hold has it for the length of every
re-arm, which in a program passing a breakpoint that does not stop thousands of
times a second is most of the time. The program then hangs with most of its
threads suspended. Nothing in the debugger can run after it is killed; a
watchdog process, or a rescue tool that resumes every thread of a pid, would be
the remedy, and neither exists. A breakpoint byte left planted has the same cause
(`TProfileSpec.AcceptBreakpointBytesLeftBehind` names that one).

## The re-arm hold: what is not covered — OPEN

Recorded 2026-11-29 with the fixes to the hold.

- **Two runs past one `rep` meeting at its end** (`RunPastEndIsAway`): the second
  owner waits while the first one steps off the end's one-shot with its byte
  away. The window is one instruction of the first thread against the rest of
  the second thread's `rep`; no fixture builds it on demand, so it is covered
  by reasoning and by the continue-time check behind it (an owner that left its
  instruction unseen is completed, `RearmOwnerHasLeft`), which a test does
  build through a seam (`Continue_AfterARunEndSkippedInACall_...`). Inside a
  synthetic call nothing is held, so there the window stays open for the whole
  call; the continue after it completes such an owner. Seen once, under the
  parallel suite, in a first version of
  `Evaluation_WhileAThreadRunsPastARepBreakpoint_...` whose two workers ran one
  `rep`: an owner completed at the continue (they run two routines now).
- **The calling thread of a synthetic call that was itself in the middle of a
  run past a `rep`** (a data breakpoint stopped it half way, a watch then calls a
  function): a breakpoint on another `rep` met inside the call is stepped once
  per iteration, as before, rather than run past: the thread's own run belongs
  to the context the call puts back.
- **A step of another thread during a synthetic call**: its single steps and its
  one-shots are consumed by the call's pump (one-shots skipped, single steps
  continued), so a step of a thread other than the calling one that is in
  flight while a condition calls a function loses its landing. Older than the
  hold; a step's run past a `rep` ending inside the call ends there with it.

## Can an x86 anonymous method's entry be proven? — OPEN

The body's entry is known only from the MAP (x86 has no `.pdata`), and the MAP
names data in `.text` too (`..RunAnon$ActRec` is type data). The only
instruction that reaches the body is a `jmp` in an interface adjustor stub
(`add eax,-$0C; jmp body`) between RTTI bytes, reached only through the
interface method table. So timing leaves these bodies untimed (2026-11-30).
A possible proof, not built: match a relocated method-table pointer to an
`add eax|[esp+4], imm; jmp body` stub. Coverage already gives such entries
only `$CC` forms.

## Found in the field test of 0.10.0 (Vega) — OPEN

- **A console program launched by the debugger and then detached loses its
  standard output.** Its stdout/stderr are a pipe the session reads
  (`LaunchWithCapturedStdio`); the detach closes the read end with the session
  (`ReleaseDebuggeeStdio`), so the program's next write fails (a Delphi
  `Writeln` raises I/O error 232). Keeping a reader alive past the session, or
  refusing the detach of a captured console program, are the options; neither
  is decided. GUI programs, attached programs and console programs launched
  elsewhere are not affected.
- **`TCustomForm.CMShowingChanged` showed `LRect: $... (TChildFormMessageHandler)`
  on x64.** The label part is the unread-parameter defect fixed in 0.10.0
  (`Message` has no record, the first local took its place). The wrong TYPE of
  the local `LRect` (a `TRect`) is not explained: not reproduced (the field
  binary's VCL is a system BPL not present here with the same build), so
  whether it is a type-index resolution across packages or a second record at
  the same offset is open.
- **The x64 "not exported" frame label is untested on a real package.**
  `ExportExtentHolds` follows `.pdata` (chained parts back to the primary) and
  renders `module+$rva (not exported; after X+$off)` when the address is in a
  routine that does not start at the export. Implemented from the Win32 field
  case (`StdWndProc` behind `TDataModule.WriteHeight`, 12 bytes apart in
  rtl290.map); no fixture stops in an unexported routine of an x64 module
  without symbols. A Delphi x64 `finally` funclet of an exported routine would
  also read "not exported" (it is a function of its own in `.pdata`).

## Found while fixing the x64 leaf routines — OPEN

Found 2026-12-02 (`TD32_FORMAT_NOTES.md`, "Parameters of an x64 leaf routine";
`DAP_DEBUGGER_ARCHITECTURE.md`, "Frames whose locals are not at rbp").

- **A stop before a routine's frame is set up reads the caller's frame.** Read
  from the code, not reproduced: at the first instructions of a routine WITH a
  frame, before `mov rbp, rsp` (x86: `mov ebp, esp`), frame 0's base is still
  the caller's `rbp`, so its parameters are read from the caller's frame. Only
  an address breakpoint or an instruction step stops there (a source
  breakpoint on `begin` and the step-into pivot run past it); a leaf is
  handled (`SettledByLeafRule`). The unwind data's prologue size would say
  where the frame exists.
- **The arguments of an optimized x64 routine list the recorded ones first.**
  `LeafOptimized(First, ..., Fifth)` (`-$O+`) reads `Fifth: 59, <Integer: no
  debug record>, ...` x4: the missing parameters are appended after the
  recorded one instead of standing in their declared places. Values are
  right; the order is not.

## Found while fixing parameters passed by reference — OPEN

Found 2026-12-22 (`TD32_FORMAT_NOTES.md`, "Parameters passed by reference under
the type of the value"). None of these shows a wrong value for a record.

- **x86: some parameters of interface methods are not settled.** Optimized
  stdcall methods that implement an interface, whose last recorded parameter is
  larger than 4 bytes and which end without a readable `ret n` (12 in a large
  application). Shown as unavailable.
- **Without TD32, optimized x64 code can store the pointer of a `const` record below
  the frame**, where a copy of the value would be, and the slot is read as the
  value. The `.rsm` does say `const` (`RSM_RECORD_TYPES.md`, the flags of the
  marker); it is used on x86 only. With TD32 it is settled.
- **Rendering, not reading.** `string[N]` with N < 255 and method pointers show
  as numbers; a `Variant` local expands to fields that mean nothing.

## Found while fixing names, types and indexed properties — OPEN

Found 2026-12-22. The first two concern programs without TD32.

- **Classes the `.rsm` does not describe.** Which ones varies with the bitness
  (`TRegGroups` is missing on Win32). RTTI still answers for published members, for fields with extended RTTI
  and for casts. What only a class description has is refused.
- **An `.rsm`-only field with attributes has a longer trailer** and is not
  listed by the `.rsm` reader. RTTI supplies it when it has the field.

## Found while fixing `Foo^.Member` and old-style objects — OPEN

Found 2026-12-23. The first four concern programs without TD32.

- **An `object` has no ancestors in the `.rsm`**: an inherited member is refused with
  that reason. A bare inherited name in a method is looked for among the globals
  next, and would find one of the same name.
- **Virtual methods of an `object` are not called**: where it keeps its VMT pointer is
  not in the `.rsm`. That offset is probably the size of the fields that come before
  the first virtual method, rounded up; not tried.
- **A pointer type is a name** (`PFoo`): what it points to is known only for a field
  with extended RTTI. A global or a local of such a type cannot be followed.
  Arrays, metaclasses and unnamed types are the same: the type definitions
  (`$43`..`$58`) are not decoded. So is an enumeration with explicit values.
- **Two types with one name.** A type is looked up by its name, and the first one
  wins: a program's own `TItem` loses to one of the RTL.
- **Overloaded methods of a record or an `object`** are refused; the debugger does
  not choose by argument types.
- **On x86 `Item.Create`, inherited from `TObject`, is called** and raises an access
  violation in the debuggee; on x64 it is refused as a constructor. Not looked into.

## Found while fixing the address of a `var` parameter — OPEN

Found 2026-12-23. `TD32_FORMAT_NOTES.md`, "`var X: T` and `X: ^T` have the same
record", has the facts.

- **A parameter whose passing nothing states.** In a nested routine, a pointer to a
  simple type is taken for a `var` parameter: right for `var X: Integer`, and a
  `PInteger` passed by value is shown as the integer it points to. A parameter
  behind the cut of a long dcc32 name, when its type is neither simple nor a
  `Variant`, is shown as the pointer it is recorded as.
- **Pointer arithmetic counts bytes.** `PInteger + 1` adds 1, not 4, and shows an
  `Int64`.
- **`PInteger(X)^` fails** (`<deref failed at $0>`), and so do casts to the pointer
  types of the RTL the debug information does not name (`<PChar not found>`).
- **An enumeration has no watch width**: `dataBreakpointInfo` refuses it for want of
  a size, though it has one.
- **Without TD32 a call with arguments is refused** when its result is not
  recorded, procedures and `IntToStr` included: a `.rsm` does not tell a procedure
  from a function whose `Result` has no record.

## Found while comparing the released versions — OPEN

Found 2026-12-24 with `DevTools\ExprDiffProbe` (0.10.0, 0.10.1, 0.10.2 and the tree). None
is new in 0.10.3, and none shows a wrong value as a real one.

- **The arguments of a free function are not converted** to the types of its
  parameters, as those of a method are: `Add(1, 2)` with `Double` parameters.
- **`Length` of a dynamic array passed `var` is refused**: nothing tells it from an
  open array.
- **With TD32 alone, dcc32**: a `var` parameter of type `Currency` or `ShortString` is
  recorded as an untyped pointer; `string[7]` and an alias of a pointer to an
  `object` are not named; a string cannot be assigned, the RTL's helper not being
  found under its TD32 name.
- **An array that was evaluated has no rows to expand**, in an evaluation. In the
  list of the locals it has.
- **The DAP adapter lets the program run before `configurationDone`.** With
  `stopAtEntry: false`, a program that lasts a few milliseconds can be over before
  the breakpoints arrive.
- **The base enumeration of a set comes from its name** when only the `.rsm` is there.
- **Delphi 2007 is not supported.** Class variables, their fields, `Self` and strings
  read right on the two programs tried (`DAP_DEBUGGER_ARCHITECTURE.md`, "Classes
  compiled with an older TObject"), with TD32. The suite has the VMT header only, on
  a synthetic image: no program of that compiler is in the repository.

## Profiler and code coverage — what the plan still assumes

`PROFILER_COVERAGE_PLAN.md` is built to its last increment (15), on both
bitnesses, except for the time of x86 anonymous-method bodies. Its
table "Assumptions to measure" is the full list, each with the increment that
settles it. The numbers of each finished increment are in the plan under
"Verified in increment N", and the format facts in `TD32_FORMAT_NOTES.md` and
`EH_FORMAT_NOTES.md`. What is still open and can change the design:

- **Do the loader and unwinder results hold on a released Windows?** Everything
  about relocation timing, loader breakpoints and what the x64 unwinder takes
  for an epilogue was measured on ONE build, an Insider one (26300), with
  mandatory ASLR off. The design's rule 6, its install points and its fault
  redirect rest on them. `DevTools\LoaderTimingProbe` and
  `DevTools\PatchFeasibilityProbe` rerun in about a minute. Not run on a
  released Windows 11: the owner decided (2026-12-22) that it does not hold up
  0.10.0, whose release notes say so.
  Windows 10 is not excluded by design and nothing is built against it; it is
  just not tested, and finding a machine to test it on is not a release
  requirement (owner, 2026-11-29).

- **What proves the entry of an anonymous method's body on x86 when there is
  no MAP?** TD32 has no procedure record for it and there is no `.pdata`. With
  a MAP the code map now takes its range from there (increment 4) and the
  records are confirmed. Without one they stay unconfirmed: a breakpoint
  works, a probe is not placed, so those lines are missing from coverage.
- **Why does the loader map a colliding fixed-base image twice?** Mapped,
  unmapped, mapped again at the same address, before the entry point, on both
  bitnesses, in every run. The plan only needs the consequence (purge at
  unload, plant again at load), but an unexplained event order is one that can
  change.
- **Is a WOW64 thread's 32-bit context valid after a plain `SuspendThread`?**
  21 µs cheaper per sample than `Wow64SuspendThread`. Measured clean in
  300 000 samples of a thread entering the kernel every pass (increment 12),
  but a thread suspended inside the few instructions of the 32-to-64-bit
  transition was never caught, so validity there is not proven. Decide at
  increment 13.
- **What the sampling walkers have not met live** (increment 12): x64 chained
  unwind information and `RUNTIME_FUNCTION_INDIRECT` on a real stack (made-up
  image only); version 2 unwind information beyond twelve frames of `ntdll`;
  function tables added at run time; a real application's stack depth against
  the 64 KB default copy; an x86 call through a register whose callee pops its
  arguments, in a frameless routine, leaving a stale return address exactly in
  the slot the walker names.
- **Does a unit compiled into a real library's package and into its test
  executables have the same lines with code?** It does on the fixtures. A
  reference for coverage depends on it. To be run on a real library before
  increment 8.

Each answer moves into `DAP_DEBUGGER_ARCHITECTURE.md` with the increment that
produced it, and its entry leaves this file.
