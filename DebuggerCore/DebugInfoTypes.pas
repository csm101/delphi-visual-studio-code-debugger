unit DebugInfoTypes;

// Shared types used by all debug-info providers (MAP, RSM, future PDB/DWARF).
// Provider units implement the I*Provider interfaces defined here and are
// aggregated by TDebugInfoSet (see DebugInfoSet.pas).

interface

uses
  System.SysUtils;

type
  TSourceLocation = record
    SourceFile: string; // filename only, no path
    Line:       Integer;
  end;

  TLocalKind = (
    lkLocal,     // body-declared local (RSM tag 0x20)
    lkVarParam   // var/reference parameter (RSM tag 0x22) -- the stack slot holds a pointer to the real storage
  );

  // Whether a symbol is a parameter, a body local, or whether the debug info
  // consulted does not say. The third state is the point: an open array and a
  // dynamic array are the same TYPE record, and only "this is a parameter"
  // separates them -- so "nobody told us" must not be read as "it is a local".
  TSymbolParamStatus = (spsUnknown, spsLocal, spsParameter);

  /// <summary>What the stack slot of a symbol holds. A record names the type of
  /// the VALUE: for a <c>const</c> record it is the record type whether the
  /// compiler passed the record or its address (ParameterPassing.pas).</summary>
  TSlotContent = (
    /// <summary>Not stated: a type for which the question does not arise, or a
    /// format that does not tell.</summary>
    spUnstated,
    /// <summary>The value itself.</summary>
    spValue,
    /// <summary>A pointer to the value.</summary>
    spPointer,
    /// <summary>One of the two, and nothing says which.</summary>
    spUndecided
  );

  /// <summary>How a parameter was declared, for a type both forms are recorded
  /// with: <c>^Integer</c> is a <c>var Integer</c> and a <c>PInteger</c> alike.</summary>
  TDeclaredPassing = (
    /// <summary>No format says.</summary>
    dpUnstated,
    /// <summary>By value: a <c>^Integer</c> is a pointer variable.</summary>
    dpByValue,
    /// <summary><c>var</c>, <c>out</c> or <c>[ref] const</c>: the slot holds the
    /// address of the caller's variable.</summary>
    dpByReference
  );

  /// <summary>Whether a parameter that is not the caller's variable was declared
  /// <c>const</c>.</summary>
  TDeclaredForm = (
    /// <summary>No format says, or it is not such a parameter.</summary>
    dfUnstated,
    /// <summary><c>const</c>: the routine has no copy of its own.</summary>
    dfConst,
    /// <summary>By value.</summary>
    dfValue
  );

  TLocalSymbol = record
    Name:            string;
    RbpOffset:       Integer;    // signed offset from RBP; may be negative (locals) or positive (parameters)
    TypeId:          Integer;    // raw type identifier from the record; references a per-procedure type table (not yet fully decoded). Same for variables of the same type.
    // What this symbol's type POINTS AT, resolved by the provider that produced
    // the symbol -- TK_DYNARRAY, TK_RECORD, ... or 0 when that provider cannot
    // tell. Answered here, at the source, because a TypeId is only meaningful
    // inside the type table it came from: TD32 calls `Scores` $B4BA and RSM
    // calls it $020D, and handing either id to the other reader resolves to an
    // unrelated type. Consumers need the ANSWER, not the id.
    PointeeKind:     Byte;
    // The kind of the symbol's OWN declared type, resolved the same way. Both
    // are needed and they are different questions: a `TArray<Integer>` local is
    // itself the dynamic array (TypeKind), while the hidden `Result` of a
    // function returning one is a POINTER to it (PointeeKind).
    TypeKind:        Byte;
    // Whether this symbol is a parameter or a body local -- and, as a third
    // state, whether that is known at all. Deliberately not a Boolean: "no
    // provider said parameter" is NOT the same claim as "it is a local", and
    // conflating them is what turns a missing fact into a wrong answer. RSM
    // tags every symbol; TD32 calls them all locals and so records nothing.
    ParamStatus:     TSymbolParamStatus;
    // Whether the slot holds the value or a pointer to it, when the type names
    // the value either way. Stated by TD32 only.
    SlotContent:     TSlotContent;
    // A pointer that arrives in a register and is stored below the frame
    // pointer: the address of the first instruction after the store. 0 when it
    // is not that case.
    SlotStoredRva:   UInt64;
    // Whether a parameter is the caller's variable. When TD32 says it is, Type*
    // describe the variable, not the pointer the record has, and SlotContent is
    // spPointer.
    DeclaredPassing: TDeclaredPassing;
    // Whether it is a parameter declared `const` or one passed by value, the two
    // forms a record's slot is ambiguous for. Stated by the .rsm.
    DeclaredForm:    TDeclaredForm;
    Kind:            TLocalKind;
    TypeHint:        string;     // optional type name, empty if unknown
    UseDirectOffset: Boolean;    // True for TYPEREF_MARKER_MAIN ($46) locals: RbpOffset is the direct RBP slot, not RSM-encoded (no div-2/FrameSize)
    RegId:           Word;       // 0 = stack-allocated (RbpOffset is valid).
                                 // > 0 = register-allocated, RegId encodes
                                 // the CV register code (Borland Athens 36
                                 // uses Microsoft CV register IDs in
                                 // practice; runtime value extraction is
                                 // a separate milestone).
    // Lexical-block scope range [BlockStartRva, BlockEndRva). A Delphi inline
    // `var x := ...` lives in a CV S_BLOCK32 sub-scope; the local is only live
    // when the frame PC is inside this range. 0/0 means function-wide (params,
    // traditional `var`-block locals, and any provider that has no block info).
    BlockStartRva:   UInt64;
    BlockEndRva:     UInt64;
  end;

  TGlobalSymbol = record
    Name:     string;
    RVA:      UInt64;
    TypeId:   Integer;  // index into the user type table (same encoding as locals: 2 * position)
    TypeHint: string;   // resolved type name, empty if unknown
  end;

  // Why a given address does or does not have symbols.
  //
  // A frame the debugger cannot name used to render identically -- an empty
  // function name, or a bare `0x...` -- in three genuinely different situations,
  // each with a different user action. Reporting WHICH one applies turns a silent
  // blank into a diagnosis:
  //   saUnknownModule -- nothing is mapped there as far as the debugger knows
  //                      (module never announced, or already unloaded).
  //   saNoSymbols     -- the module is known but ships no debug information in
  //                      any supported format: rebuild it with debug info.
  //   saIndexing      -- symbols exist and a provider is still building its
  //                      index: retry in a moment.
  //   saLoaded        -- symbols are loaded; a missing name means this address
  //                      simply is not covered by them (e.g. RTL stub code).
  TSymbolAvailability = (
    saUnknownModule,
    saNoSymbols,
    saIndexing,
    saLoaded
  );

// Stable wire spelling of TSymbolAvailability, shared by every frontend so the
// DAP and MCP surfaces never drift into two different vocabularies.
function SymbolAvailabilityName(Availability: TSymbolAvailability): string;

type
  ISourceLineProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0001}']
    function RvaToSourceLine(Rva: UInt64; out Loc: TSourceLocation): Boolean;
    function SourceLineToRva(const FileName: string; Line: Integer;
      out Rva: UInt64): Boolean;
    function SortedRvas: TArray<UInt64>;
  end;

  IFunctionNameProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0002}']
    function RvaToFunctionName(Rva: UInt64; out Name: string): Boolean;
    // Returns the RVA of the function entry that contains the given RVA.
    function RvaToFunctionStart(Rva: UInt64; out FuncRva: UInt64): Boolean;
    // Reverse lookup: given a public symbol name, returns its RVA.
    function NameToRva(const Name: string; out Rva: UInt64): Boolean;
    // For nested procedures (declared inside another procedure), returns the
    // immediate enclosing procedure's simple name. Used to walk up to the
    // parent's locals via the hidden parent-frame parameter.
    function GetEnclosingProcedure(const Inner: string;
      out Parent: string): Boolean;
    // RVA-keyed parent lookup. Disambiguates same-named nested procs
    // across multiple units (SampleApp: multiple units each declare a
    // CreateNodes nested in a different parent; lookup-by-name would
    // collide, lookup-by-RVA is unique).
    function GetEnclosingProcedureByRva(InnerRva: UInt64;
      out Parent: string): Boolean;
    // RVA-keyed parent BODY RVA. Resolves the enclosing proc's address
    // directly (within the inner proc's own unit), avoiding a name
    // round-trip that collides when a bare parent name (e.g. `Mid`)
    // exists in more than one unit.
    function GetEnclosingProcedureRvaByRva(InnerRva: UInt64;
      out ParentRva: UInt64): Boolean;
  end;

  // One source file a provider can map to code.
  //
  // `FullPath` is whatever the debug info recorded at compile time -- a compile
  // machine's path, not necessarily one that exists here. It is reported as-is
  // rather than resolved, because the caller's source root is the frontend's
  // business and a silently-rewritten path hides a missing-source problem.
  TSourceFileEntry = record
    Name:     string;   // lowercase file name, e.g. 'unit1.pas'
    FullPath: string;   // path as recorded, '' when only the name is known
  end;

  // Optional: a provider that can enumerate the source files it covers -- the
  // set of files in which a breakpoint can actually bind for its module.
  //
  // `Complete` is False while an index is still filling, which matters because
  // a partial list is indistinguishable from a short one: without the flag, a
  // caller cannot tell "this module has three units" from "three so far".
  ISourceFileListProvider = interface
    // NEXT FREE SUFFIX IS 0017 (0014 and 0015 went to ILineRecordProvider and
    // IRoutineRangeProvider below, 0016 to ICodeMapWindowProvider). Reusing one
    // is silent and catastrophic: this
    // interface first shipped with 0011, already held by IThreadLocalNameProvider,
    // and `Supports` handed out that vtable instead -- so every evaluation that
    // asked whether a name was thread-local called SourceFileList and wrote its
    // array result through the Boolean's address. Thirteen tests died with
    // "Write of address 0". ProviderInterfaceGuids_AreUnique now pins it; a new
    // interface must be added to that test's list as well.
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0013}']
    function SourceFileList(out Complete: Boolean): TArray<TSourceFileEntry>;
  end;

  /// <summary>One source file named by a provider's line table.</summary>
  /// <remarks>Both fields are reported as the debug information recorded them:
  /// nothing is lowercased and nothing is resolved against this machine.</remarks>
  TLineRecordFile = record
    /// <summary>File name without a directory, e.g. <c>Unit1.pas</c>.</summary>
    Name: string;
    /// <summary>Full path as recorded at compile time; empty when the format
    /// (or the reader) keeps the name only.</summary>
    FullPath: string;
  end;

  /// <summary>One line record: an address the debug information ties to a
  /// source line.</summary>
  /// <remarks>A record is NOT guaranteed to be the first byte of an instruction,
  /// nor to lie inside a routine: see "What a line record points at" in
  /// <c>docs/TD32_FORMAT_NOTES.md</c>.</remarks>
  TLineRecord = record
    /// <summary>Address, in the same RVA space every other method of the
    /// provider answers in (shifted for a relocated DLL/BPL).</summary>
    Rva: UInt64;
    /// <summary>Index into <c>TLineRecordTable.Files</c>.</summary>
    FileIndex: Integer;
    /// <summary>1-based source line.</summary>
    Line: Integer;
    /// <summary>Index into <c>TLineRecordTable.Units</c> of the unit whose code
    /// holds the record, or -1 when the format does not say. For a generic
    /// instantiated in another unit this is the instantiating unit, while
    /// <c>FileIndex</c> names the file the generic was written in.</summary>
    UnitIndex: Integer;
  end;

  /// <summary>Every line record of one provider, with the file and unit tables
  /// its records index.</summary>
  TLineRecordTable = record
    /// <summary>Source files, in the provider's own order.</summary>
    Files: TArray<TLineRecordFile>;
    /// <summary>Unit names as recorded; empty when the format knows no units.</summary>
    Units: TArray<string>;
    /// <summary>The records, sorted by <c>Rva</c> ascending, one per distinct
    /// address.</summary>
    Records: TArray<TLineRecord>;
  end;

  /// <summary>Optional: a provider that can hand out its WHOLE line table, for
  /// consumers that must visit every line of a module (coverage, profiling)
  /// instead of asking about one address at a time.</summary>
  ILineRecordProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0014}']
    /// <summary>Builds and returns the whole table. The result belongs to the
    /// caller: nothing is cached, so the cost is paid on every call.</summary>
    /// <param name="Complete">False when the provider could not enumerate
    /// everything (an index still building, a table it could not read). A
    /// partial table is indistinguishable from a short one without it.</param>
    /// <returns>The table; empty when the provider has no line information.</returns>
    function LineRecordTable(out Complete: Boolean): TLineRecordTable;
  end;

  /// <summary>The address range of one routine.</summary>
  TRoutineRange = record
    /// <summary>First byte, in the provider's RVA space.</summary>
    StartRva: UInt64;
    /// <summary>One past the last byte (exclusive).</summary>
    EndRva: UInt64;
    /// <summary>Routine name, spelled as the provider's
    /// <c>RvaToFunctionName</c> spells it.</summary>
    Name: string;
    /// <summary>Owning unit, or empty when the provider does not know it.</summary>
    UnitName: string;
    /// <summary>True when <c>EndRva</c> is not recorded by the format but
    /// derived from what follows the routine (the next symbol, the end of the
    /// unit's code): it may include padding or data.</summary>
    EndIsApproximate: Boolean;
  end;

  /// <summary>Optional: a provider that can enumerate every routine it knows
  /// with its address range.</summary>
  IRoutineRangeProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0015}']
    /// <summary>Builds and returns every routine range, sorted by
    /// <c>StartRva</c> ascending, one per distinct start address. Ranges are
    /// reported as recorded and may overlap. The result belongs to the caller:
    /// nothing is cached.</summary>
    /// <param name="Complete">False when the provider could not enumerate
    /// everything (for example an index that is still building).</param>
    /// <returns>The ranges; empty when the provider has no routine information.</returns>
    function RoutineRanges(out Complete: Boolean): TArray<TRoutineRange>;
  end;

  /// <summary>Optional: a provider that can answer for a small PART of its
  /// line and routine tables exactly what <c>ILineRecordProvider</c> and
  /// <c>IRoutineRangeProvider</c> answer for the whole, without building the
  /// whole. What a question about ONE address needs (a breakpoint to be
  /// judged) then costs what that routine costs, not what the module costs
  /// (<c>TModuleCodeMap.BuildAround</c>).</summary>
  /// <remarks>Every address is in the provider's own RVA space, as in the two
  /// whole-table interfaces. An answer must agree with theirs record for
  /// record: the same rows, the same order, the same row among those that
  /// share a start address.</remarks>
  ICodeMapWindowProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0016}']
    /// <summary>The routine with the nearest start at or below an address --
    /// the row <c>RoutineRanges</c> reports for that start -- and the start of
    /// the row that follows it there.</summary>
    /// <param name="Rva">Any address.</param>
    /// <param name="Routine">The routine; its range may end below <c>Rva</c>.</param>
    /// <param name="HasNext">Whether a routine starts above it.</param>
    /// <param name="NextStart">That routine's start.</param>
    /// <returns>False when every routine starts above the address.</returns>
    function RoutineAtOrBelow(Rva: UInt64; out Routine: TRoutineRange;
      out HasNext: Boolean; out NextStart: UInt64): Boolean;
    /// <summary>The rows of <c>LineRecordTable.Records</c> whose address lies
    /// in a range, in the same order, with the same <c>FileIndex</c> and
    /// <c>Line</c>. <c>UnitIndex</c> is -1: the unit of a record is not
    /// worked out for a part.</summary>
    /// <param name="LoRva">First address of the range.</param>
    /// <param name="HiRva">One past its last address.</param>
    /// <returns>The records; empty when the range holds none.</returns>
    function LineRecordsIn(LoRva, HiRva: UInt64): TArray<TLineRecord>;
    /// <summary>Number of entries of <c>LineRecordTable.Files</c>: what a
    /// record's <c>FileIndex</c> is valid against.</summary>
    function LineRecordFileCount: Integer;
    /// <summary>The rows of <c>RoutineRanges</c> whose name contains a text
    /// (case-sensitive), in the same order.</summary>
    /// <param name="Fragment">The text; not empty.</param>
    /// <returns>The ranges.</returns>
    function RoutinesNamedLike(const Fragment: string): TArray<TRoutineRange>;
  end;

  // Optional: a provider that builds its name/symbol index on a background
  // thread (e.g. TMapFile parses the large Publics section asynchronously).
  // Returns True while that build is still in progress, so callers can wait
  // for a possibly-resolvable name ONLY while something is actually indexing,
  // instead of blind-sleeping a fixed window on every miss. Providers whose
  // index is ready synchronously (TD32, RSM) do not implement it (treated as
  // never pending).
  IBackgroundIndexProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB000A}']
    function BackgroundIndexingPending: Boolean;
  end;

  /// <summary>Optional: a provider that answers with what it has read so far while
  /// a thread of its own reads the rest. Not IBackgroundIndexProvider: a name lookup
  /// waits for those, while this one has waited already, up to its own budget.</summary>
  ISymbolReadProgress = interface
    ['{7C0B2D4E-5A51-4C0E-9B63-2B7C5D1E8F10}']
    /// <summary>Whether an answer given now may be missing something.</summary>
    /// <returns>True while the reading goes on.</returns>
    function IsStillReading: Boolean;
  end;

  /// <summary>Optional: a provider whose index is built on a thread of its own
  /// and can therefore FAIL where nobody is looking. An exception on such a
  /// thread used to end it without a word: the provider kept whatever had been
  /// published before and answered as if that were all there is. A provider
  /// that implements this catches the exception at the top of its thread,
  /// writes it to the log, stops reporting its index as pending, and says here
  /// what happened, so that the session can tell the user once.</summary>
  IBackgroundIndexFailureProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0017}']
    /// <summary>What ended the background index build before it was complete.
    /// Safe to call from any thread.</summary>
    /// <returns>One sentence naming the file, what is missing and the
    /// exception; '' while the build runs, when it completed, when it was
    /// cancelled, and when none was ever started.</returns>
    function BackgroundIndexFailure: string;
  end;

  ILocalSymbolProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0003}']
    function GetLocalsForFunction(const FunctionName: string;
      out Locals: TArray<TLocalSymbol>): Boolean;
    // RVA-keyed locals lookup. Disambiguates same-named procs across
    // units (SampleApp: multiple CreateNodes nested in different methods
    // across different .pas units all share the lowercase short name
    // "createnodes"; the by-name dict last-wins and surfaces locals
    // from the WRONG CreateNodes, with bogus offsets/types).
    function GetLocalsForFunctionByRva(InnerRva: UInt64;
      out Locals: TArray<TLocalSymbol>): Boolean;
    // Diagnostic: full list of known procedure names (lowercase). Empty for
    // providers that don't enumerate procs.
    function AllProcedureNames: TArray<string>;
  end;

  // Optional: disambiguate a same-named proc by the UNIT that owns it. A proc
  // name can collide across units in ONE binary; a provider whose by-name index
  // is many-to-one (RSM: name -> last offset wins) implements this to pick the
  // proc declared in UnitHint (the frame's source unit). Returns False when the
  // name is not found within that unit (caller then falls back to the plain
  // by-name lookup). Only providers that can collide need implement it.
  IUnitScopedLocalProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0005}']
    function GetLocalsForFunctionInUnit(const FunctionName, UnitHint: string;
      out Locals: TArray<TLocalSymbol>): Boolean;
    // O(1) after a one-time lazy scan: True when FunctionName is declared in
    // more than one unit of this binary (so a plain by-name lookup is ambiguous
    // and the unit-scoped path above is worth the section scan).
    function NameCollidesAcrossUnits(const FunctionName: string): Boolean;
  end;

  IGlobalSymbolProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0004}']
    function GetGlobals: TArray<TGlobalSymbol>;
    function FindGlobal(const Name: string; out Global: TGlobalSymbol): Boolean;
  end;

  // Optional: recognise a name as a THREADVAR. Such a symbol appears in the
  // debug info but has no address in the image -- it lives in the per-thread
  // TLS block -- so no address-based provider can return it. Without this a
  // threadvar is reported as "not found", which sends the user looking for a
  // typo in a name that is plainly there in the source. Only providers that can
  // SEE the distinction (the MAP has a TLS segment class) implement it.
  // Optional: how many bytes a symbol at an RVA can possibly occupy, taken as
  // the distance to the next symbol. Not the symbol's size -- padding may be
  // included -- but a hard UPPER BOUND, because two symbols cannot overlap.
  //
  // It exists for the case where an address is known and a TYPE is not, which
  // is what a MAP-only (release) build gives: with no type there is no width
  // either, and reading a fixed 8 bytes folds the following variables into the
  // value. Measured on a packed fixture, a `Byte` holding 5 read back as
  // -1091589627. Only the MAP can answer, since only it enumerates publics by
  // address.
  ISymbolExtentProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0012}']
    function MaxSymbolBytesAt(Rva: UInt64; out MaxBytes: Integer): Boolean;
  end;

  IThreadLocalNameProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0011}']
    function NameIsThreadLocal(const Name: string): Boolean;
  end;

  // Optional: disambiguate a same-named GLOBAL by the UNIT that declares it.
  // A global var name can collide across units in ONE binary; the plain
  // FindGlobal (first-hit) then returns the wrong unit's metadata (type). A
  // provider whose by-name index is ambiguous implements this to pick the
  // global declared in UnitHint (the frame's source unit). Mirrors
  // IUnitScopedLocalProvider for globals. Only providers that can collide need
  // implement it.
  IUnitScopedGlobalProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0006}']
    function FindGlobalInUnit(const Name, UnitHint: string;
      out Global: TGlobalSymbol): Boolean;
    // O(1) after a one-time lazy scan: True when a global named Name is
    // declared in more than one unit of this binary.
    function GlobalNameCollidesAcrossUnits(const Name: string): Boolean;
  end;

  /// <summary>A unit-level variable, with the unit that declares it.</summary>
  TUnitGlobal = record
    /// <summary>The unit, dotted name included, in the spelling of the source of the answer.</summary>
    UnitName: string;
    Name:     string;
    RVA:      UInt64;
    /// <summary>Its type, empty when the source does not record types.</summary>
    TypeHint: string;
  end;

  /// <summary>Optional: a provider that knows which unit each unit-level variable belongs to.
  /// TD32 has it in the link name, a MAP in the public's name.</summary>
  IUnitGlobalProvider = interface
    ['{B2D4C1E6-7E0B-4B1C-8E52-0B6F4C1D9A77}']
    /// <summary>The variables of this name, of every unit.</summary>
    /// <param name="Name">The variable's own name, without a unit.</param>
    /// <returns>One entry per variable.</returns>
    function GlobalsNamed(const Name: string): TArray<TUnitGlobal>;
    /// <summary>Whether the module contains a unit of this name.</summary>
    /// <param name="UnitName">The full name.</param>
    /// <returns>True when it does.</returns>
    function HasUnit(const UnitName: string): Boolean;
  end;

  /// <summary>Optional: a provider that knows the type of a unit-level variable whose address
  /// another one supplied.</summary>
  IGlobalTypeProvider = interface
    ['{0E8A4F0B-55C3-4B7E-9D0C-6A1F2B3C4D5E}']
    /// <summary>The type of the variable of this name at this address.</summary>
    /// <param name="Name">The variable's own name.</param>
    /// <param name="Rva">Its address.</param>
    /// <param name="TypeName">Its type.</param>
    /// <returns>True when exactly one type is recorded for it.</returns>
    function TryTypeOfGlobal(const Name: string; Rva: UInt64; out TypeName: string): Boolean;
  end;

  // Per-unit uses clause (the units a given unit depends on, as recorded by the
  // compiler in the RSM `63 35` clusters). Used to scope an unqualified
  // identifier resolved at a frame to the symbols visible from the frame's
  // source unit, so a same-named symbol in an unrelated unit cannot be picked.
  IUnitUsesProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0007}']
    // Lowercased basenames of the units `UnitName` uses (excluding itself).
    // False when the unit is unknown / has no recorded uses.
    function GetUnitUses(const UnitName: string; out AUses: TArray<string>): Boolean;
  end;

  // Resolve a free procedure/function by name WITHIN a specific unit. The plain
  // NameToRva index is name-keyed (one RVA per name), so a same-named proc in
  // several units collapses to one; this exposes the per-unit copy so resolution
  // can pick the one visible from the frame's unit. Implemented where per-unit
  // proc attribution exists (TD32 via SOURCE_MODULE / ModIndex).
  IUnitScopedFuncProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0008}']
    function FindFuncRvaInUnit(const Name, UnitHint: string; out Rva: UInt64): Boolean;
  end;

  // Resolve a named CONSTANT by name, optionally within a specific unit. Untyped
  // ordinal consts (`const X = 1`) are compile-time inlined: no runtime storage,
  // no public symbol -- the only source of the value is the RSM `$25` constant
  // record. Per-unit attribution lets a colliding const be scoped to the frame's
  // uses (mirrors IUnitScopedFuncProvider). FindConstInUnit('') = any-unit /
  // first-wins flat lookup.
  IUnitScopedConstProvider = interface
    ['{2F5A6C01-1111-4A42-8C3D-53ABAABB0009}']
    function FindConstInUnit(const Name, UnitHint: string;
      out Value: Int64; out TypeHint: string): Boolean;
  end;

  // Enum/set type metadata extracted from the RSM's embedded Delphi TypeInfo.
  TRsmEnumInfo = record
    Kind:         Byte;           // 3 = tkEnumeration, 6 = tkSet
    MinValue:     Integer;        // enum: minimum ordinal (usually 0)
    MaxValue:     Integer;        // enum: maximum ordinal
    Names:        TArray<string>; // enum: value names indexed [0..MaxValue-MinValue]
    BaseTypeName: string;         // set: name of base enum type
    IsValid:      Boolean;
  end;

  IEnumInfoProvider = interface
    ['{B4C7A531-0F92-4E31-9D86-7A2C1F3E8B40}']
    function LookupEnumInfo(const TypeName: string; out Info: TRsmEnumInfo): Boolean;
    // Reverse lookup: given an enum-value identifier (e.g. `wmPaused`), find
    // any enum type that contains it and return the ordinal + the enum type
    // name. Used by the expression evaluator for unqualified enum literals.
    //
    // ScopeClass is the class whose method the frame is executing, or '' when
    // that is unknown. It matters because an enum declared INSIDE a class puts
    // its members in the CLASS's scope (with the default {$SCOPEDENUMS OFF}),
    // so a bare `ikHidden` is legal inside that class's own methods and
    // meaningless everywhere else. Passing '' therefore refuses class-nested
    // members, which is the safe answer when the scope is not known.
    function TryResolveEnumLiteral(const Name: string;
      out Ordinal: Integer; out EnumTypeName: string;
      const ScopeClass: string = ''): Boolean;
    // Delphi TTypeKind byte for any type that appears in a TTypeInfo
    // record (0 = no TypeInfo). Drives the variables-view decision
    // between primitive formatting and class/record decoration.
    function LookupTypeKind(const TypeName: string): Byte;
  end;

  // Class member metadata extracted from $2C/$2E/$31 RSM records.
  // Lets the expression evaluator resolve `Obj.Name` without depending on
  // {$M+}/published TPropInfo (the standard RTTI table is incomplete for
  // private/public members of plain TObject descendants).
  TClassMemberKind = (cmkField, cmkMethod, cmkProperty);

  TClassMember = record
    Kind:        TClassMemberKind;
    Name:        string;
    Visibility:  Byte;        // 00=private 02=public 0A=published
    TypeId:      Integer;     // RAW VLE-decoded value (class-hash / FTypeIdToName key)
    ImportTypeId: Integer;    // per-unit import index source: TypeId shr 1 for
                              // multi-byte VLE (the owning unit's $66 import at
                              // (ImportTypeId div 2)-1 is the type); == TypeId
                              // for 1-byte ids. Imported types/aliases resolve
                              // through this; local class refs fall back to TypeId.
    TypeName:    string;      // resolved through the same type tables locals use
    // cmkField:
    FieldOffset: Integer;     // byte offset within instance (decoded)
    // cmkField & cmkMethod: per-record hash used as binding target
    Hash:        Word;        // field's `9C 09 XX YY` hash, or method's `E2 XX YY` body-hash
    // cmkProperty:
    GetterHash:  Word;        // 16-bit hash referenced by `80 XX YY` -- points at a field or method
    // True for the class's `default` array property, i.e. the one `Obj[X]`
    // means. Both formats record it: TD32 in bit 0 of the u16 at +4 of the
    // $0035 property descriptor, RSM in bit $40 of the byte before Visibility.
    // Verified across four binaries, with controls that separate it from the
    // index type: TStrings.Values (string index, not default) and
    // TStrings.Strings (Integer index, default) sit on opposite sides of the
    // flag in both formats.
    IsDefaultProperty: Boolean;
    GetterName:  string;      // TD32-derived getter method name (demangled)
                              // for method-backed properties. Empty for
                              // RSM-sourced properties (which bind via
                              // Hash<->GetterHash).
    GetterSymbol: string;     // TD32: the getter's own link name, filled only for a
                              // member of a generic instantiation, whose getter
                              // the readable name cannot single out (dcc32 states
                              // every TList<T> as `%TList__1`). RSM: the getter's
                              // full `{Unit}TList<...>.GetItem`. Resolved through
                              // IGenericClassProvider.FindRoutineByLinkName.
    DeclClass:   string;      // class that DECLARES this member (TD32: the class
                              // at the hierarchy level it was collected from). For
                              // an inherited getter the getter symbol lives under
                              // DeclClass, not the runtime leaf class. Empty for
                              // RSM-sourced members.
    // cmkMethod, RSM: the method has parameters of its own. What tells a getter
    // of an array property (`P[I]`) from a plain one there.
    TakesArguments: Boolean;
    // cmkMethod, RSM: a virtual method with a slot after the start of the VMT.
    IsVirtual: Boolean;
    // cmkProperty: it reads the field at FieldOffset, which in a record or an
    // old-style object may be 0.
    ReadsField: Boolean;
    // cmkProperty:
    IsIndexed:   Boolean;     // True for an indexed (array) property
                              // (`property P[I]: T`). Its getter needs an index
                              // argument, so the variables view must not
                              // auto-evaluate it (no standard index type / count).
    // Deterministic, id-resolved counterparts of TypeName. The provider that
    // produced this member fills them from the member's EXACT type id (for a
    // property, its return-type id), within its own id namespace -- so no
    // cross-provider id confusion and no lossy re-lookup by name. 0 means "not
    // resolved"; the consumer then falls back to the (first-wins) TypeName path.
    // Prefer these over re-deriving from TypeName when they are non-zero.
    TypeKind:    Byte;        // Delphi System.TypInfo.TTypeKind ordinal (0 = unknown)
    TypeSize:    Integer;     // declared type's byte size (0 = unknown)
    // A field no provider lists, taken from the object's own RTTI: the type's
    // RTTI in the debuggee (0 = the member is a provider's).
    TypeInfoAddr: UInt64;
  end;

  IClassMemberProvider = interface
    ['{B4C7A531-0F92-4E31-9D86-7A2C1F3E8B41}']
    // PreferInstanceSize > 0 disambiguates two classes that share a bare name:
    // the record whose declared instance size matches is chosen. 0 keeps the
    // first-indexed record (the historical behaviour).
    function GetClassMembers(const ClassName: string;
      out Members: TArray<TClassMember>; PreferInstanceSize: Integer = 0): Boolean;
  end;

  // Class hierarchy: the immediate parent (base) class of a named class.
  // Backed by TD32's LF_BCLASS chain. Used by the expression evaluator to
  // resolve `inherited Method` to the ancestor that declares it.
  IClassHierarchyProvider = interface
    ['{6E2D9A14-7C53-4B8E-9F21-3A5D0C8E1B48}']
    function GetParentClassName(const ClassName: string; out Parent: string): Boolean;
  end;

  /// <summary>Generic instantiations, which the debug information names in its own way: the
  /// RTTI's `TList&lt;Unit1.TItem&gt;` is `TList__1&lt;^Unit1.TItem&gt;` for dcc64 and `%TList__1`, whatever
  /// the argument, for dcc32. A name cannot tell two instantiations apart, the link name of a
  /// routine of the class can.</summary>
  IGenericClassProvider = interface
    ['{7C0E5B92-4D1F-4E6A-A3B8-1F92D0C4E7A1}']
    /// <summary>The members a generic instantiation declares itself, its ancestors' left out.</summary>
    /// <param name="ClassName">The class as its RTTI names it, arguments included.</param>
    /// <param name="MethodRvas">Routines the class's VMT holds: the one the class itself
    /// declares is what identifies the instantiation.</param>
    /// <param name="InstanceSize">The class's instance size, 0 when unknown; used only to
    /// accept the single instantiation there is when no routine identifies one.</param>
    /// <param name="Members">The members.</param>
    /// <returns>False when the instantiation could not be identified.</returns>
    function GetGenericClassMembers(const ClassName: string; const MethodRvas: TArray<UInt64>;
      InstanceSize: Integer; out Members: TArray<TClassMember>): Boolean;
    /// <summary>The routine with exactly this link (mangled) name.</summary>
    /// <param name="LinkName">The name, as TClassMember.GetterSymbol carries it.</param>
    /// <param name="Rva">Its first instruction.</param>
    /// <returns>True when the provider records it.</returns>
    function FindRoutineByLinkName(const LinkName: string; out Rva: UInt64): Boolean;
  end;

  // What a POINTER type id points at, as a Delphi TTypeKind. Asked by TYPE ID
  // rather than by name because a name cannot answer it: TD32 renders both a
  // dynamic array and a plain pointer as `^Element`, and only the type graph
  // separates them (a dynamic array is a pointer to an array descriptor).
  //
  // The var-out return path needs exactly this. A function returning through
  // the hidden slot has its Result typed one pointer deeper than the value it
  // yields -- `^Variant`, `^TPoint3D`, and for a dynamic array `^^Element` --
  // so deciding whether to strip that indirection means asking what the pointer
  // actually leads to. Returns 0 when the id is unknown or is not a pointer.
  ITypePointeeKindProvider = interface
    ['{2F1B7C46-98AD-4E30-B5C7-6D02E9A41F3C}']
    function PointeeKindById(TypeId: Cardinal): Byte;
  end;

  // Byte size of a named type (record / structure / class / primitive).
  // Used to compute dynamic-array element stride when the array is a
  // local whose TD32 type is `^Element` (no RTTI dyn-array TypeInfo).
  ITypeSizeProvider = interface
    ['{A1C7E0B3-52D4-4F6B-8E19-6B0F4D2C7A58}']
    function GetTypeSize(const TypeName: string; out Size: Integer): Boolean;
    /// <summary>The values an integer type declared by the program can have: a subrange
    /// (`TPercent = 0..100`) or a type of its own (`TMeters = type Integer`). The range is
    /// what says how wide a variable of it is and whether it has a sign.</summary>
    /// <param name="TypeName">The declared name.</param>
    /// <param name="MinValue">The lowest value.</param>
    /// <param name="MaxValue">The highest one.</param>
    /// <returns>False when the type is not one the provider knows as an integer.</returns>
    function TryIntegerRange(const TypeName: string; out MinValue, MaxValue: Int64): Boolean;
  end;

  /// <summary>A method of a type stored in place, a record or an old-style object.</summary>
  TInPlaceMethod = record
    /// <summary>The type that declares it: the one asked about or an ancestor.</summary>
    DeclType:     string;
    /// <summary>It goes through the VMT.</summary>
    IsVirtual:    Boolean;
    /// <summary>It has parameters of its own, where the format states that apart from what they
    /// are.</summary>
    TakesArguments: Boolean;
    /// <summary>More than one method of DeclType has the name.</summary>
    IsOverloaded: Boolean;
    /// <summary>Where the object has the pointer to its VMT, -1 when not known. It is not
    /// the first field as in a class: it follows the fields of the type that declares the first
    /// virtual method.</summary>
    VmtOffset:    Integer;
    /// <summary>Its slot in the VMT.</summary>
    VmtSlot:      Integer;
  end;

  /// <summary>The methods of types stored in place, which no RTTI describes in the
  /// debuggee.</summary>
  IInPlaceMethodProvider = interface
    ['{A1D5B8E2-3C47-4F90-8E6B-52F7C0D9134A}']
    /// <summary>Finds a method by name, from the type up its ancestors.</summary>
    /// <param name="TypeName">The record or the object type.</param>
    /// <param name="MethodName">The method.</param>
    /// <param name="Info">What the type tables say of it.</param>
    /// <returns>False when no type of the chain declares it.</returns>
    function TryGetInPlaceMethod(const TypeName, MethodName: string; out Info: TInPlaceMethod): Boolean;
  end;

  // One declared parameter of a procedure / method signature.
  TMethodParam = record
    Name:     string;   // '' when debug info carries no name (a CV ARGLIST is a
                        // bare list of type ids -- no parameter names). The caller
                        // then labels it positionally (arg1, arg2, ...).
    TypeId:   Cardinal; // CV type id of the parameter's declared type
    TypeName: string;   // resolved type name (e.g. 'Integer'), '' if unknown
    // x64: what the parameter's own home or stack slot holds under the
    // compiler's passing rule. spPointer says so whether it was declared const
    // or not; by value the routine then works on a copy of its own. Unstated for
    // x86 and by a format that does not tell.
    SlotContent: TSlotContent;
  end;

  /// <summary>How a routine hands its result back.</summary>
  TResultPassing = (
    /// <summary>The debug information does not settle it.</summary>
    rpUnknown,
    /// <summary>It has none: a procedure.</summary>
    rpNone,
    /// <summary>In a register, or on the FPU stack for a float on x86.</summary>
    rpRegister,
    /// <summary>Written where a hidden argument points: the caller must pass one.</summary>
    rpHiddenPointer);

  /// <summary>What a routine returns, from its own signature.</summary>
  TRoutineResult = record
    /// <summary>How it comes back.</summary>
    Passing:  TResultPassing;
    /// <summary>The id of its type in the format that answered.</summary>
    TypeId:   Cardinal;
    /// <summary>The name of its type, '' when the type has none.</summary>
    TypeName: string;
    /// <summary>The TTypeKind of its type, 0 when not known.</summary>
    Kind:     Byte;
    /// <summary>The size of its type in bytes, 0 when not known.</summary>
    Size:     Integer;
    /// <summary>True for a constructor, which takes a flag its declaration does not show.</summary>
    IsConstructor: Boolean;
  end;

  // Decode a class method's DECLARED parameters from the type tables (TD32:
  // LF_METHOD -> LF_METHODLIST -> LF_MFUNCTION -> LF_ARGLIST). The implicit Self
  // is NOT included in Params; HasSelf reports whether the method takes one (so
  // the caller knows Self occupies Win64 ABI slot 0 and the declared params start
  // at ABI slot 1). Used to surface the parameters of a frame no local/param
  // provider describes -- notably an anonymous-method body (`...$ActRec.$0$Body`),
  // whose stack slots exist in no BPREL/local record but whose signature does.
  IMethodSignatureProvider = interface
    ['{9D4B1C6E-2A73-4F58-B1E0-5C8A9F2D6041}']
    function TryGetMethodParams(const ClassName, MethodName: string;
      out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;
    // Declared parameter count of a FREE function/procedure (no class), from its
    // LF_PROCEDURE signature. Lets the evaluator refuse to auto-call a bare
    // `Foo` when Foo actually takes arguments -- a zero-arg synthetic call would
    // read garbage argument registers and return a plausible-but-wrong value.
    // False when the name is not a known free proc or its signature is absent.
    function TryGetFreeFunctionParamCount(const FuncName: string;
      out Count: Integer): Boolean;
    // The DECLARED parameter list of whatever routine owns this RVA, free
    // procedure or method alike, from its own signature record. Answers for a
    // frame whose stack slots no local/param record describes -- a routine
    // built without local debug info still has a type record, so the stack can
    // say `Increment(Integer)` where it would otherwise say `Increment` and
    // leave the reader guessing whether it takes arguments at all.
    //
    // Names are NOT available and are not invented: a CV ARGLIST is a bare list
    // of type ids. Self is excluded from Params and reported by HasSelf.
    function TryGetProcSignatureByRva(Rva: UInt64;
      out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;
    // What the routine owning this RVA returns, and how.
    function TryGetRoutineResult(Rva: UInt64; out Info: TRoutineResult): Boolean;
  end;

/// <summary>Whether a set, a record or a static array of this size comes back in a register.
/// One that holds something to finalize never does.</summary>
/// <param name="Size">Its size in bytes.</param>
/// <param name="Is64Bit">True for a 64-bit target.</param>
/// <returns>True for 1, 2 and 4 bytes, and for 8 in a 64-bit target.</returns>
function FitsAResultRegister(Size: Integer; Is64Bit: Boolean): Boolean;

/// <summary>A class name reduced to what the RTTI and every symbol format agree on: lower
/// case, without unit or enclosing class, and with a generic's arity in place of its arguments
/// (`TList&lt;Unit1.TItem&gt;`, `TList__1&lt;^Unit1.TItem&gt;` and `%TList__1` all give `tlist__1`).</summary>
/// <param name="Name">The class name, in any of those spellings.</param>
/// <returns>The key.</returns>
function ClassNameKey(const Name: string): string;
/// <summary>True for the name of a generic instantiation, in any spelling.</summary>
/// <param name="Name">The class name.</param>
/// <returns>True when the class is an instantiation.</returns>
function IsGenericClassName(const Name: string): Boolean;

implementation

function FitsAResultRegister(Size: Integer; Is64Bit: Boolean): Boolean;
begin
  Result := (Size in [1, 2, 4]) or (Is64Bit and (Size = 8));
end;

function ClassNameKey(const Name: string): string;
begin
  // One pass: the last component at nesting level 0, and the commas of its
  // argument list at level 1.
  var Component := '';
  var Depth := 0;
  var Arity := 0;
  for var C in Name do
    case C of
      '<': begin
        if Depth = 0 then
          Arity := 1;
        Inc(Depth);
      end;
      '>': Dec(Depth);
      ',':
        if Depth = 1 then
          Inc(Arity);
      '.', '@':
        if Depth = 0 then begin
          Component := '';
          Arity := 0;
        end;
    else
      if (Depth = 0) and not CharInSet(C, ['^', '%', ' ']) then
        Component := Component + C;
    end;
  // The arity of an instantiation is written `__1` by the symbol formats and
  // ``1` by the compiler for a type nested in one.
  Component := Component.Replace('`', '__').Replace('$', '_').ToLower;
  if (Arity > 0) and (Component.IndexOf('__') < 0) then
    Component := Component + '__' + Arity.ToString;
  Result := Component;
end;

function IsGenericClassName(const Name: string): Boolean;
begin
  if (Name.IndexOf('<') > 0) or Name.StartsWith('%') then
    Exit(True);
  var Key := ClassNameKey(Name);
  var ArityAt := Key.LastIndexOf('__');
  var Arity: Integer;
  Result := (ArityAt > 0) and TryStrToInt(Key.Substring(ArityAt + 2), Arity);
end;

function SymbolAvailabilityName(Availability: TSymbolAvailability): string;
begin
  case Availability of
    saNoSymbols: Result := 'noSymbols';
    saIndexing:  Result := 'indexing';
    saLoaded:    Result := 'loaded';
  else
    Result := 'unknownModule';
  end;
end;

end.
