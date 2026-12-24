unit TD32FileReader;

// TD32 (Borland Turbo Debug 32) reader for Delphi Win64 PE files.
// Parses the `.debug` section produced by Delphi Athens 36 with -V/-VN.
// Provides line<->RVA mapping via ISourceLineProvider.
//
// Layout notes (verified empirically against TestTarget.exe; JCL's
// TJclTD32InfoParser documents an older Win32 layout with implicit
// padding that does NOT match Athens 36 Win64):
//
//   .debug section
//     +0          IMAGE_DEBUG_DIRECTORY entries (28 bytes each), then
//                 padding to align TD32 header.
//     +N          TD32 header: "FB09" (DWORD $39304246) + DWORD DirRelOff.
//     +N+DirRelOff
//                 Directory header (16 bytes):
//                   Word  HeaderSize  (= 16)
//                   Word  EntrySize   (= 12)
//                   DWord EntryCount
//                   DWord LfoNext     (unused)
//                   DWord Flags
//                 Followed by EntryCount * 12-byte entries:
//                   Word  SubType
//                   Word  ModuleIndex
//                   DWord Offset (relative to TD32 header start)
//                   DWord Size
//     EndOf.debug-8
//                 Trailer signature: DWORD $39304246 + DWORD OffsetBack.
//
// SOURCE_MODULE subsection ($127) layout, base = TD32Header + Entry.Offset:
//   +0   Word  SegmentCount
//   +2   Word  FileCount
//   +4   DWord BaseSrcFile[SegmentCount]    (offsets to per-file structs,
//                                            relative to SOURCE_MODULE base)
//   +4 + 4*SegCount
//        TOffsetPair SegmentRanges[SegmentCount]  (8 bytes each: StartRVA, EndRVA)
//   +4 + 12*SegCount
//        Word SegmentIndex[SegmentCount]
//
// TFileEntry layout, base = SOURCE_MODULE base + BaseSrcFile[i]:
//   +0   Word  SegmentCount
//   +2   DWord NameIndex                     (NOTE: JCL puts a padding word
//                                              here; Athens 36 is truly packed)
//   +6   DWord BaseSrcLines[SegmentCount]    (offsets to per-segment line
//                                              tables, relative to SOURCE_MODULE
//                                              base -- NOT to file entry)
//   +6 + 4*SegCount
//        TOffsetPair SegmentRanges[SegmentCount]
//   +6 + 12*SegCount
//        Word SegmentIndex[SegmentCount]
//   followed by ShortString Name
//
// Per-segment line table, base = SOURCE_MODULE base + BaseSrcLines[i]:
//   +0   Word  SegmentIndex
//   +2   Word  PairCount
//   +4   DWord Offsets[PairCount]   (RVAs into code segment)
//   +4 + 4*PairCount
//        Word LineNumbers[PairCount]
//
// NAMES subsection ($130) layout:
//   +0   DWord NameCount
//   +4   Repeated NameCount times: AnsiChar Len + Len bytes (ShortString).
//
// Only SOURCE_MODULE subsections produce line tables. Other module types
// (ALIGN_SYMBOLS without SOURCE_MODULE) have no line info -- typically RTL.

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections,
  System.SyncObjs, System.IOUtils, System.Diagnostics,
  Winapi.Windows,
  DebugInfoTypes, ParameterPassing;

const
  // Container signature. Delphi stamps 'FB09'; C++Builder stamps 'FB0A' on a
  // container that is otherwise identical -- what differs between the two is
  // name mangling, not layout. Every signature test goes through
  // IsTD32Signature so a new dialect is one entry, not a new comparison.
  TD32_SIGNATURE:        Cardinal = $39304246; // 'FB09' little-endian, Delphi
  TD32_SIGNATURE_BCB:    Cardinal = $41304246; // 'FB0A' little-endian, C++Builder

  SST_MODULE         = $120;
  SST_TYPES          = $121;
  SST_SYMBOLS        = $124;
  SST_ALIGN_SYMBOLS  = $125;
  SST_SOURCE_MODULE  = $127;
  SST_GLOBAL_SYMBOLS = $129;
  SST_GLOBAL_TYPES   = $12B;
  SST_NAMES          = $130;

type
  /// <summary>Raised out of a load that <c>TTD32FileReader.CancelRequested</c>
  /// ended.</summary>
  ETD32LoadCancelled = class(Exception);

  // One stretch of code of a module, as its MODULE subsection gives it.
  TTD32CodeRange = record
    Segment: Word;
    Start:   Cardinal;
    Size:    Cardinal;
  end;

  TTD32DirectoryEntry = record
    SubType:  Word;
    ModIndex: Word;
    Offset:   Cardinal;
    Size:     Cardinal;
  end;

  // Where one entry of the NAMES table lives, relative to the start of the
  // table. Eight bytes per name instead of a decoded string, which is what
  // lets the reader index the whole table without allocating for it.
  TTD32NameSpan = record
    Offset: Cardinal;
    Len:    Cardinal;
  end;

  // One line-table entry: which source file, which line. The file is an INDEX
  // into the reader's interned file list, not a string.
  //
  // A large binary has millions of these and a few thousand distinct source
  // files, so storing the name per entry stored the same handful of paths over
  // and over: measured at 305 MB for one 530 MB image (DiagMemoryReport). Eight
  // bytes per entry, and the name is materialised only when a caller asks for a
  // location.
  TTD32LineEntry = record
    FileId: Integer;
    Line:   Integer;
  end;

  // The same pair once the load is over, with its RVA, in an array sorted by
  // RVA. Sixteen bytes and no hash table: after the parse these tables are
  // read-only for the reader's whole life, and the forward lookup already
  // binary-searched for its nearest-line fallback.
  TTD32LineRow = record
    Rva:    UInt64;
    FileId: Integer;
    Line:   Integer;
  end;

  // The reverse direction, sorted by the packed (file, line) key.
  TTD32LineKeyRow = record
    Key: UInt64;
    Rva: UInt64;
  end;

  TTD32ProcRange = record
    StartRva: UInt64;
    EndRva:   UInt64;
    Name:     string;   // demangled name; empty if name lookup failed
    TypeId:   Cardinal; // GPROC32/LPROC32 proctype field (+30): the LF_PROCEDURE
                        // type id. Resolves to parmCount for free-function arity.
                        // 0 when the record was too short to carry it.
    NameIdx:  Cardinal; // The mangled name, for how it states each parameter.
    LinkerName: PByte;  // Length and name; nil when the record has none.
  end;

  // What an LF_PROCEDURE / LF_MFUNCTION record says about a routine.
  TTD32Signature = record
    ResultTypeId: Cardinal;   // what the routine returns; VOID_TYPE for a procedure
    ParamCount: Integer;   // declared parameters, without Self
    HasSelf:    Boolean;
    CallConv:   Byte;      // raw; see ConventionFamilyOf
    HasArgList: Boolean;   // the record is long enough to name one
    ArgListId:  Cardinal;  // LF_ARGLIST: count(u16), then that many type ids
  end;

  // Head/tail of one singly-linked chain of locals inside the reader's flat
  // locals store (see FLocalsStore). Both the by-name and the by-RVA index map
  // their key to a chain; the chain preserves the order the parser produced,
  // which is the order every consumer of GetLocalsForFunction* already sees.
  // -1 terminates a chain.
  TTD32LocalChain = record
    Head: Integer;
    Tail: Integer;
  end;

  // One type table entry. Drawn from SST_TYPES / SST_GLOBAL_TYPES records
  // produced by the Athens 36 Delphi compiler. Each entry corresponds to a
  // single TYPES record (record index N) and carries the decoded metadata.
  // The compiler-assigned TypeId in BPREL32 / GDATA32 records is the
  // record's offset within the section's record area (not the index --
  // see FTypeIdToRecord below for the lookup).
  /// <summary>Whether a value of a type has something to release.</summary>
  TFinalization = (
    /// <summary>The records do not settle it.</summary>
    fnUnknown,
    /// <summary>It has not.</summary>
    fnNone,
    /// <summary>It is, or holds, a string, an interface, a Variant or a dynamic array.</summary>
    fnNeeded);
  TTD32TypeKind = (tkUnknown, tkPointer, tkArray, tkClass, tkStructure,
                   tkUnion, tkEnum, tkProcedure, tkMFunction, tkVtShape,
                   tkArgList, tkFieldList, tkMethodList, tkModifier,
                   tkVftPath, tkDerivedList, tkMethodPtr, tkSet,
                   tkObject);  // an old-style `object`: see MarkObjectTypes
  TTD32TypeMember = record
    Name:     string;   // demangled member name
    TypeId:   Cardinal; // type-table reference of the member's declared type
    TypeName: string;   // resolved member-type name (deferred lookup)
    Offset:   Cardinal; // byte offset within the enclosing class/struct
                        // (for cmkField; for method-backed properties this
                        // stays 0 and GetterName carries the binding).
    Attr:     Word;     // visibility / static / virtual bits (LF_MEMBER attr)
    IsProperty: Boolean;// True when the member came from an LF_MEMBER whose
                        // type points at a Borland $0030..$0035 property
                        // descriptor.
    GetterNameIdx: Cardinal; // NAMES index of the getter's link name; 0 when
                        // the property reads a field.
    GetterName: string; // For method-backed properties: demangled method
                        // name (e.g. 'GetMyLabel'). Empty for field-backed
                        // properties and ordinary fields.
    ReadsField: Boolean;// A property whose descriptor names a field: Offset is
                        // that field's, and 0 is a good one in an object.
    IsIndexed:  Boolean;// True for an indexed (array) property -- the getter
                        // takes an index argument. The property descriptor
                        // carries a non-zero index-args type at offset +6.
    IsDefaultProperty: Boolean; // the Pascal `default` array property, i.e.
                        // the one `Obj[X]` resolves to. Bit 0 of the u16 at +4.
    ReturnTypeId: Cardinal; // For a property: the CV type id of the RETURN
                        // (value) type, decoded from the $0035 descriptor's
                        // payload+0. 0 for fields (TypeId already IS their type)
                        // and for properties whose descriptor lacked it. Lets the
                        // owning reader resolve the property's kind/size by the
                        // EXACT id instead of round-tripping through its name.
  end;
  TTD32TypeRecord = record
    Index:        Integer;            // record index in the section
    Kind:         TTD32TypeKind;
    LeafCode:     Word;               // raw LF_* code from the record
    Name:         string;             // demangled name (classes / structs / enums)
    Size:         Cardinal;           // structure size in bytes (when stored)
    FieldListId:  Cardinal;           // TypeId of the LF_FIELDLIST trailer
    BaseTypeId:   Cardinal;           // LF_POINTER target / LF_ARRAY element /
                                      // LF_ENUM base
    BaseClassId:  Cardinal;           // LF_BCLASS: parent class TypeId (0 = none)
    IdxTypeId:    Cardinal;           // LF_ARRAY ($0032) index-subrange type id
    ElemCount:    Cardinal;           // LF_ARRAY ($0032) element count for THIS dim
    Members:      TArray<TTD32TypeMember>; // populated for FIELDLIST entries
    NameIdx:      Cardinal;           // raw NAMES-section index for diagnostics
    PayloadPtr:   PByte;              // raw payload bytes (after cb + leaf)
    PayloadLen:   Integer;            // payload length in bytes
  end;

  TTD32FileReader = class(TInterfacedObject, ISourceLineProvider,
                          IFunctionNameProvider, IGlobalSymbolProvider,
                          ILocalSymbolProvider, IUnitScopedGlobalProvider, IUnitGlobalProvider,
                          IUnitScopedFuncProvider,
                          IClassMemberProvider, IEnumInfoProvider,
                          ITypeSizeProvider, IClassHierarchyProvider,
                          ITypePointeeKindProvider,
                          IMethodSignatureProvider, ISourceFileListProvider,
                          IGenericClassProvider, IInPlaceMethodProvider,
                          ILineRecordProvider, IRoutineRangeProvider,
                          ICodeMapWindowProvider)
  private
    FFileHandle:    THandle;
    FMappingHandle: THandle;
    FBase:          PByte;
    FSize:          Int64;
    FExePath:       string;
    FOutputRvaShift: UInt64;

    // Second mapping for an EXTERNAL `.tds` (dcc64 -VT): the PE structure (section
    // table, import directory -> FBase/FSize) still comes from the companion exe,
    // but the CodeView blob lives in the standalone `.tds`, mapped here and pointed
    // to by FDebugBase/FDebugEnd. Nil/unused for the normal embedded `.debug` path.
    FTdsFileHandle:    THandle;
    FTdsMappingHandle: THandle;
    FTdsBase:          PByte;
    // PE preferred ImageBase (from the optional header), captured in
    // FindDebugSection. Needed by the external `.tds` path: unlike the embedded
    // `.debug` section (whose CodeView offsets are pure segment-relative), an
    // external `.tds` stores segment offsets as (segment-relative - ImageBase), so
    // the `.tds` path adds ImageBase back onto each segment VA.
    FImageBase:        UInt64;
    // The image is PE32+ (x64). Decides how a routine's symbols are told apart
    // into parameters and body locals (MarkParametersByDeclaredCount).
    FPe32Plus:         Boolean;

    // .debug section in file (raw offsets, mapped pointer = FBase + RawOff).
    FDebugRawOff:  Cardinal;
    FDebugRawSize: Cardinal;
    FDebugBase:    PByte;   // = FBase + FDebugRawOff
    FDebugEnd:     PByte;   // exclusive

    // PE section table -> segment VA. TD32 line-table offsets are relative
    // to the segment, not to the image base. SegmentVA[segIdx-1] gives the
    // VirtualAddress of the PE section that segment maps to. Built from the
    // PE section table during LoadFromFile.
    FSegmentVAs:   TArray<UInt64>;
    // Per-section RVA range + raw file offset, kept around so RVAs anywhere
    // in the image (e.g. the import directory, not just .debug) can be
    // resolved to a mapped pointer.
    FSecRvaStart:  TArray<Cardinal>;
    FSecRvaEnd:    TArray<Cardinal>;
    FSecFileOff:   TArray<Cardinal>;

    // TD32 header position (within .debug).
    FTd32Base:     PByte;
    // Which container dialect was actually found there: TD32_SIGNATURE (Delphi)
    // or TD32_SIGNATURE_BCB (C++Builder). The layout is the same either way;
    // this is kept so name demangling can branch on the producer.
    FSignature:    Cardinal;

    // Directory.
    FDirBase:      PByte;   // first directory block's entries (legacy field,
                            //   kept for completeness; iteration goes through
                            //   FDirEntries to honour the lfoNextDir chain).
    FDirCount:     Cardinal;
    FDirEntrySize: Word;
    FDirEntries:   TArray<TTD32DirectoryEntry>;

    // NAMES table. The load walks it once and records WHERE each name is, not
    // what it says: a name index maps to a span in the mapped segment, and
    // ResolveNameByIndex decodes it on demand. A container holds tens of
    // thousands of names and a debug session asks for a fraction of them, so
    // materialising every one cost a managed allocation each (32 bytes minimum
    // even for a one-letter name) to answer questions nobody asked.
    //
    // The spans are built once by LocateNamesSection and never touched again,
    // which is the property that matters: see the comment there for why the
    // reader must be immutable once published.
    FNamesBase:    PByte;
    FNamesSize:    Cardinal;
    FNamesCount:   Cardinal;
    FNameSpans:    TArray<TTD32NameSpan>;
    FNamesIndexed: Boolean;

    // SOURCE_MODULE result tables. Neither stores a file NAME: both key on an
    // index into FSourceFiles, because a binary holds millions of line entries
    // and only a few thousand distinct files.
    // Built during the parse, then frozen into FLineRows / FLineKeyRows and
    // freed -- see RebuildSortedRvas. Nil for the rest of the reader's life.
    FRvaToLoc:     TDictionary<UInt64, TTD32LineEntry>;
    // (fileId, line) -> first RVA. The key is the pair packed into one UInt64
    // (file in the high half, line in the low half) rather than a `file:line`
    // string: the string form meant one heap allocation per entry, measured at
    // 242 MB for a single large image.
    FLineToRva:    TDictionary<UInt64, UInt64>;
    // What survives the load: the same two tables as sorted arrays.
    FLineRows:     TArray<TTD32LineRow>;      // by Rva
    FLineKeyRows:  TArray<TTD32LineKeyRow>;   // by packed (file, line) key
    FSortedRvas:   TArray<UInt64>;

    // Interned source file names, as first seen (base name, no path).
    // FSourceFileIds maps the lowercased name to its index, which is also how a
    // by-name lookup finds its id.
    FSourceFiles:   TArray<string>;
    FSourceFileIds: TDictionary<string, Integer>;
    FPhaseMs:       TArray<string>;   // per-phase load timings (diagnostic)

    // Proc symbol tables (built from ALIGN_SYMBOLS LPROC32/GPROC32 records).
    FProcs:         TArray<TTD32ProcRange>;   // sorted by StartRva ascending
    FNameToRva:     TDictionary<string, UInt64>;
    FInnerToParent: TDictionary<string, string>;
    // Nested-proc parent, keyed by the INNER proc's RVA. Built from CodeView's
    // `pParent` back-pointer, which is the only record of nesting dcc32 emits
    // -- its symbol stream puts every proc at top level and its MAP is flat.
    // RVA-keyed because a bare inner name (`Inner`, `Mid`) collides across
    // units.
    FRvaToParentName: TDictionary<UInt64, string>;
    FRvaToParentRva:  TDictionary<UInt64, UInt64>;

    // Global data symbols (built from GDATA32 records).
    FGlobals:       TArray<TGlobalSymbol>;
    FGlobalByName:  TDictionary<string, Integer>; // lcase name -> idx in FGlobals
    // TD32 module index -> owning unit name (basename, no ext). Built in
    // ParseSourceModule. Lets per-module ALIGN_SYMBOLS globals be attributed to
    // their declaring unit (foundation for unit-scoped global resolution).
    FModIndexUnit:  TDictionary<Word, string>;
    // Module index -> its code. A line record outside it is not the module's.
    FModuleCode:    TDictionary<Word, TArray<TTD32CodeRange>>;
    // The addresses of those records. They stay in the line table, where a
    // breakpoint on such a line is refused with its reason, but no address is
    // presented as that line.
    FStrayRvas:     TDictionary<UInt64, Boolean>;
    // Unit-scoped globals: key = lcase(unit)+'|'+lcase(name) -> the global as
    // declared in THAT unit. Populated from ALIGN_SYMBOLS (which carry a
    // ModIndex). Resolves the cross-unit same-name collision the flat
    // FNameToRva/FGlobalByName (first-hit) cannot.
    FUnitGlobals:   TDictionary<string, TGlobalSymbol>;
    FGlobalsByName: TDictionary<string, TArray<TUnitGlobal>>;   // key = name, lower case
    FGlobalUnits:   TDictionary<string, Boolean>;               // units seen in link names, lower case
    // Per-unit proc attribution (IUnitScopedFuncProvider): 'unit|name' (lower)
    // -> RVA. FNameToRva is name-keyed so same-named procs in several units
    // collapse; this keeps each unit's copy so resolution can pick the one the
    // frame's unit `uses`. Populated in HandleProcRecord via the owning ModIndex.
    FUnitProcs:     TDictionary<string, UInt64>;
    // lcase(name) -> first owning unit seen; a second DIFFERENT unit marks the
    // name colliding (FCollidingGlobals).
    FGlobalFirstUnit:  TDictionary<string, string>;
    FCollidingGlobals: TDictionary<string, Boolean>;

    // Procedure locals (built from BPREL32 records inside LPROC32/GPROC32).
    //
    // Storage is ONE flat array plus two chains of indices into it, NOT two
    // dictionaries of arrays. The previous shape (`Existing := Existing + [L]`
    // per index) reallocated and copied a whole TArray<TLocalSymbol> for every
    // local, twice -- quadratic per key, inside the hottest parse phase
    // (ParseAllAlignSymbols is ~half of a TD32 load). cxLibraryRS29.bpl (44 MB
    // of debug data) has 146,279 locals over 48,124 name keys, longest chain
    // 398; LoadFromFile went 585 -> 494 ms (medians of 5, same probe built
    // against both revisions). Chaining also stores each local ONCE instead of
    // once per index -- reader heap 161.5 -> 152.6 MB on that package -- at the
    // cost of two 4-byte links per local.
    FLocalsStore:      TArray<TLocalSymbol>;  // append-only; FLocalsCount valid entries
    FLocalsCount:      Integer;
    FLocalNextByName:  TArray<Integer>;       // next-in-chain for FProcLocalChains
    FLocalNextByRva:   TArray<Integer>;       // next-in-chain for FRvaLocalChains
    // Parallel to FLocalsStore: the NAMES index of each symbol, so the store can
    // hold ids instead of strings (see AddLocalToStore).
    FLocalNameIdx:     TArray<Cardinal>;
    FProcLocalChains:  TDictionary<string, TTD32LocalChain>;  // lcase name -> locals
    // Per-RVA locals: disambiguates same-named procs across units. Keyed
    // by the proc's body StartRva (the one stored in TTD32ProcRange).
    FRvaLocalChains:   TDictionary<UInt64, TTD32LocalChain>;
    // Opt-in: TD32 locals lack full type info (no record/class metadata),
    // so by default GetLocalsForFunction is a no-op. Enable when RSM is
    // unavailable for the target.
    FExposeLocals:  Boolean;
    FCancelRequested: TFunc<Boolean>;

    // Type table built from SST_TYPES / SST_GLOBAL_TYPES.
    FTypes:           TArray<TTD32TypeRecord>; // indexed by record index
    FTypeIdToRecord:  TDictionary<Cardinal, Integer>; // GDATA32/BPREL32 TypeIdx
    // Lowercased names of every class / record, for the nested-type test.
    // Built lazily by EnsureOwnerTypeNames; nil until first asked.
    FOwnerTypeNames:  TDictionary<string, Byte>;
                                                      // -> index in FTypes
    // A type whose name FNameToTypeIdx already holds, chained behind it: the
    // index of the next type of that name. Two units can declare one class name,
    // and a scan of the whole table per lookup is what finding the second cost.
    FNextSameName:    TDictionary<Integer, Integer>;
    // ClassNameKey -> the class types of generic instantiations with that key.
    // Built by the first question about one; immutable afterwards.
    FGenericTypes:    TDictionary<string, TArray<Integer>>;
    FGenericTypesLock: TObject;
    FNameToTypeIdx:   TDictionary<string, Integer>;   // lowercase demangled
                                                      // class/struct/enum name
                                                      // -> index in FTypes

    FLoaded:       Boolean;

    procedure OpenMappedFile(const ExePath: string);
    // Maps a standalone `.tds` read-only into FTdsBase; returns its byte size.
    function  OpenTdsMapping(const TdsPath: string): Int64;
    procedure CloseMappedFile;
    // The parse behind LoadFromFile / LoadFromTdsFile, once the files are
    // mapped. Raises on anything that is not usable TD32; the callers unmap.
    procedure ParseMappedDebugInfo;
    procedure ParseTdsDebugInfo(const TdsPath: string);
    function  FindDebugSection: Boolean;
    function  FindAppendedDebugBlob: Boolean;
    function  FindTD32Header: Boolean;
    function  ReadDirectory: Boolean;
    function  ReadDirectoryEntry(Index: Integer; out E: TTD32DirectoryEntry): Boolean;
    procedure LocateNamesSection;
    procedure BuildNamesIndex;
    function  HasNameAt(Idx: Cardinal): Boolean;
    function  ResolveNameByIndex(Idx: Cardinal): string;
    // True when a RAW type name says the type is declared inside a class or
    // record. Consults the type table, not just the shape of the name.
    function  RawTypeNameIsNested(const RawName: string): Boolean;
    // The class/record a raw type name is declared inside, '' when none.
    function  NestingOwnerOf(const RawName: string): string;
    // Does code in ScopeClass see a type nested in Owner unqualified? True for
    // the owner itself and for any descendant of it.
    function  ScopeSeesNestedOwner(const ScopeClass, Owner: string): Boolean;
    procedure EnsureOwnerTypeNames;
    procedure ParseAllSourceModules;
    procedure ReadModuleCode;
    function  IsInModuleCode(ModIndex, Segment: Word; Offset: Cardinal): Boolean;
    procedure ParseSourceModule(const Entry: TTD32DirectoryEntry);
    procedure ParseAllAlignSymbols;
    procedure ParseAlignSymbols(const Entry: TTD32DirectoryEntry);
    procedure ParseGlobalSymbols(const Entry: TTD32DirectoryEntry);
    // SubsecBase is the subsection origin `pParent` offsets are measured from;
    // Base is where its records start (+4 or +32 depending on the kind).
    procedure ParseSymbolStream(SubsecBase, Base, Stop: PByte; IncludeGData: Boolean;
                OwningModIndex: Integer = -1);
    procedure HandleProcRecord(Payload: PByte; PayloadEnd: PByte;
                               IsGlobal: Boolean;
                               out NewProcName: string;
                               out NewProcRva: UInt64;
                               OwningModIndex: Integer = -1);
    // Appends L to the flat store and returns its index (amortised O(1)).
    function  AddLocalToStore(const L: TLocalSymbol; NameIdx: Cardinal): Integer;
    // Links store entry Index at the END of the chain that Key maps to.
    procedure LinkLocalToChain<TKey>(Chains: TDictionary<TKey, TTD32LocalChain>;
                            const Key: TKey; var NextLink: TArray<Integer>;
                            Index: Integer);
    // Materialises a chain, in link order, as the flat array every consumer
    // of GetLocalsForFunction* expects.
    function  CollectChain(Head: Integer;
                            const NextLink: TArray<Integer>): TArray<TLocalSymbol>;
    // Classifies a routine's collected symbols into parameters and body locals,
    // using the declared parameter count from its signature record. See the
    // body for why the offsets cannot answer this on x86.
    procedure MarkParametersByDeclaredCount(ProcRva: UInt64;
                            var Locals: TArray<TLocalSymbol>);
    // The signature record of the routine at FProcs[ProcIdx].
    function  TryGetSignature(ProcIdx: Integer; out Signature: TTD32Signature): Boolean;
    // States for each symbol whether its slot holds the value or a pointer to
    // it (ParameterPassing). After MarkParametersByDeclaredCount.
    // What the home or stack slot of an x64 parameter of this type holds.
    function  HomeSlotContentX64(TypeId: Cardinal; CallConv: Byte): TSlotContent;
    function  IsConstructorName(const Name: string): Boolean;
    function  ResultKindById(TypeId: Cardinal): Byte;
    function  IsInterfaceType(const Pointee: TTD32TypeRecord): Boolean;
    function  TypeRecordOf(TypeId: Cardinal; out Rec: TTD32TypeRecord): Boolean;
    function  FinalizationOf(TypeId: Cardinal; Depth: Integer = 0): TFinalization;
    function  ResultPassingOf(TypeId: Cardinal): TResultPassing;
    function  ResultPassingOfLocal(Rva: UInt64; ResultTypeId: Cardinal): TResultPassing;
    function  MangledNameOf(const Proc: TTD32ProcRange): string;
    procedure StateSlotContents(ProcRva: UInt64; var Locals: TArray<TLocalSymbol>);
    // The shape and size the passing rule asks for, through type aliases.
    function  PassedShapeOf(TypeId: Cardinal; out Size: Cardinal): TPassedShape;
    // The type is, or contains, a record with custom management operators.
    function  IsCustomManaged(TypeId: Cardinal; Depth: Integer = 0): Boolean;
    // The first method of a field list whose name Accept takes: its leaf
    // (LF_METHOD: EntryTypeId is a method list; LF_ONEMETHOD: the signature).
    function  FindMethodEntry(FieldListId: Cardinal; const Accept: TFunc<string, Boolean>;
                out Leaf: Word; out EntryTypeId: Cardinal): Boolean;
    // The code of that routine up to its first statement: the bytes of the line
    // it starts on.
    function  RoutinePreamble(ProcIdx: Integer): TBytes;
    // The code of the routine at FProcs[ProcIdx], from the image file; capped.
    function  RoutineCode(ProcIdx: Integer): TBytes;
    // The width of a pointer of the image the debug information describes.
    function  PointerBytes: Cardinal;
    // The x64 half: the count and the frame side of each record's offset.
    procedure MarkX64Parameters(Total: Integer; var Locals: TArray<TLocalSymbol>);
    procedure AppendLocalToScope(const L: TLocalSymbol; NameIdx: Cardinal;
                                 const ScopeName: string; ScopeRva: UInt64);
    procedure HandlePub32(Payload: PByte; PayloadEnd: PByte);
    procedure NoteUnitGlobal(const Mangled: string; const Global: TGlobalSymbol);
    procedure HandleGData32(Payload: PByte; PayloadEnd: PByte;
                OwningModIndex: Integer = -1);
    procedure HandleRegister(Payload, PayloadEnd: PByte;
                             const ScopeName: string; ScopeRva: UInt64;
                             BlockStartRva, BlockEndRva: UInt64);
    procedure ParseAllTypeTables;
    procedure ParseTypeTable(const Entry: TTD32DirectoryEntry);
    procedure RegisterTypeName(const Key: string; TypeIdx: Integer);
    // One member of a class type, as the provider interfaces hand it out.
    function  ClassMemberAt(TypeIdx, MemberIdx: Integer): TClassMember;
    // The class types of the instantiations of one generic class.
    function  GenericTypesOf(const ClassName: string): TArray<Integer>;
    // True when a routine's link name is that of a method the type itself
    // declares -- not of a class nested in it.
    class function LinkNameIsMethodOf(const RoutineLinkName, TypeLinkName: string): Boolean; static;
    procedure ParseImportTable;
    function  RvaToFilePtr(Rva: Cardinal): PByte;
    // Computes a symbol's exe-space RVA from a CodeView (1-based segment, offset)
    // pair. Truncates the segment+offset sum to 32 bits (a PE RVA is 32-bit) so the
    // external-`.tds` ImageBase bias folded into FSegmentVAs cancels, then adds the
    // 64-bit runtime relocation. Callers must pre-validate SegOneBased in range.
    function  SegOffsetToRva(SegOneBased: Word; Offs: Cardinal): UInt64;
    procedure DecodeTypeRecord(var R: TTD32TypeRecord; LeafCode: Word;
                               Payload, PayloadEnd: PByte);
    function  DecodeFriendlyTypeName(const Mangled: string): string;
    // Second pass: expand FIELDLIST sub-records into the parent class /
    // struct / enum record's Members array. Runs after the top-level
    // type table has been parsed so all TypeIds resolve.
    procedure PopulateClassMembers;
    // Classes, interfaces and old-style objects share the class leaf, and a
    // variable of the last holds the object where one of the others holds a
    // reference to it. This is where they are told apart: tkClass becomes
    // tkObject before any name or member is resolved, since both depend on it.
    procedure MarkObjectTypes;
    function  IsPropertyDescriptor(TypeId: Cardinal): Boolean;
    procedure DecodeFieldList(var Owner: TTD32TypeRecord;
                              Payload: PByte; Len: Integer);
    // Appends a class's members (base-class chain first, then own) into
    // Members. Used by GetClassMembers to surface inherited fields.
    procedure AppendClassMembersByIdx(Idx: Integer;
                              var Members: TArray<TClassMember>; Depth: Integer);
    // Deterministic kind/size of a type given its EXACT CV type id (not its
    // name). Resolve non-primitive types (>= $1000) through FTypeIdToRecord --
    // the exact record, immune to the first-wins ambiguity of same-named types.
    // Return 0 for primitives (id < $1000): their names never collide, so the
    // name path handles them without loss (and drives float-in-XMM correctly).
    function  TypeKindById(TypeId: Cardinal; Depth: Integer = 0): Byte;
    function  TypeSizeById(TypeId: Cardinal): Integer;
    function  TryRangeOf(const Rec: TTD32TypeRecord; out MinValue, MaxValue: Int64): Boolean;
    // True for the array descriptor a DYNAMIC array's pointer leads to.
    function  IsDynArrayDescriptor(const Rec: TTD32TypeRecord): Boolean;
    procedure HandleBpRel32(Payload: PByte; PayloadEnd: PByte;
                            const ScopeName: string; ScopeRva: UInt64;
                            BlockStartRva, BlockEndRva: UInt64);
    procedure SortAndIndexProcs;
    function  FindProcIndex(Rva: UInt64): Integer;
    procedure RebuildSortedRvas;
    function  FindLineRow(Rva: UInt64): Integer;
    function  LineRowModules: TArray<Integer>;
    procedure NotePhase(const Name: string; var Clock: TStopwatch);
    procedure RaiseIfCancelled;
    class function LineKey(FileId, Line: Integer): UInt64; static;
    function  InternSourceFile(const BaseName: string): Integer;
    function  SourceFileName(FileId: Integer): string;
  public
    // Itanium-style demangler tuned for Delphi mangled names. Public so the
    // unit-test suite can exercise it directly.
    class function DemangleItanium(const Mangled: string;
                    out InnerName, ParentName: string): Boolean; static;
    // dcc32 mangles differently from dcc64. Public for the same reason.
    class function DemangleBorland(const Mangled: string;
                    out InnerName, ParentName: string): Boolean; static;
    // Locates the `@` that introduces an entity nested in a routine, skipping
    // the length-prefixed names that can appear inside the signature itself.
    class function TopLevelAtAfterSignature(const Body: string;
                    DollarPos: Integer): Integer; static;
    constructor Create;
    destructor  Destroy; override;
    procedure   LoadFromFile(const ExePath: string; OutputRvaShift: UInt64 = 0);
    // Loads debug info from an EXTERNAL `.tds` file (dcc64 -VT) instead of the
    // embedded `.debug` section. TdsPath supplies the CodeView blob; ExePath is the
    // companion binary the `.tds` describes (its PE section table + import directory
    // are still read from it). Same CodeView format as LoadFromFile -- only the blob
    // location differs. The caller is responsible for the stale check (a `.tds`
    // older than ExePath must be skipped).
    procedure   LoadFromTdsFile(const TdsPath, ExePath: string; OutputRvaShift: UInt64 = 0);
    // True once debug info was successfully parsed (embedded `.debug` or `.tds`).
    property    Loaded: Boolean read FLoaded;
    // Container signature found: 'FB09' (Delphi) or 'FB0A' (C++Builder). Zero
    // until the header is located. C++Builder support is CONTAINER-LEVEL ONLY --
    // the records parse, but no C++Builder binary has ever been tested against
    // this reader and C++ name demangling is not implemented. Do not present it
    // as supported on the strength of this property alone.
    property    ContainerSignature: Cardinal read FSignature;
    // How many names the SST_NAMES table declares. Exposed for measurement
    // (DevTools\Td32LoadBench), not needed by the debugger itself.
    property    NamesCount: Cardinal read FNamesCount;

    // ISourceLineProvider
    function    RvaToSourceLine(Rva: UInt64; out Loc: TSourceLocation): Boolean;
    /// <summary>True when the line record at this address lies outside the code
    /// of its own unit (a unit's final <c>end.</c>). <c>LineRecordTable</c> and
    /// <c>SourceLineToRva</c> have the record, <c>RvaToSourceLine</c> refuses
    /// the address.</summary>
    /// <param name="Rva">The address of a line record.</param>
    /// <returns>False also when there is no record at the address.</returns>
    function    IsLineRecordOutsideItsUnit(Rva: UInt64): Boolean;
    function    SourceLineToRva(const FileName: string; Line: Integer;
                  out Rva: UInt64): Boolean;
    function    SortedRvas: TArray<UInt64>;

    // IFunctionNameProvider
    function    RvaToFunctionName(Rva: UInt64; out Name: string): Boolean;
    function    RvaToFunctionStart(Rva: UInt64; out FuncRva: UInt64): Boolean;
    function    NameToRva(const Name: string; out Rva: UInt64): Boolean;
    function    GetEnclosingProcedure(const Inner: string;
                  out Parent: string): Boolean;
    function    GetEnclosingProcedureByRva(InnerRva: UInt64;
                  out Parent: string): Boolean;
    function    GetEnclosingProcedureRvaByRva(InnerRva: UInt64;
                  out ParentRva: UInt64): Boolean;

    // IGlobalSymbolProvider
    function    GetGlobals: TArray<TGlobalSymbol>;
    function    FindGlobal(const Name: string; out Global: TGlobalSymbol): Boolean;
    // IUnitScopedGlobalProvider: a global var name can collide across units in
    // ONE binary (TD32's flat name index keeps the first-hit). These resolve the
    // collision by the owning unit (attributed from ALIGN_SYMBOLS ModIndex ->
    // SOURCE_MODULE unit).
    function    GlobalsNamed(const Name: string): TArray<TUnitGlobal>;
    function    HasUnit(const UnitName: string): Boolean;
    function    FindGlobalInUnit(const Name, UnitHint: string;
                  out Global: TGlobalSymbol): Boolean;
    function    GlobalNameCollidesAcrossUnits(const Name: string): Boolean;
    // IUnitScopedFuncProvider: the RVA of proc Name declared in UnitHint.
    function    FindFuncRvaInUnit(const Name, UnitHint: string;
                  out Rva: UInt64): Boolean;

    // ILocalSymbolProvider (gated by ExposeLocals; default False so RSM wins).
    function    GetLocalsForFunction(const FunctionName: string;
                  out Locals: TArray<TLocalSymbol>): Boolean;
    function    GetLocalsForFunctionByRva(InnerRva: UInt64;
                  out Locals: TArray<TLocalSymbol>): Boolean;
    function    AllProcedureNames: TArray<string>;
    property    ExposeLocals: Boolean read FExposeLocals write FExposeLocals;
    /// <summary>Asked again and again while a file is parsed; True ends the
    /// load with ETD32LoadCancelled and leaves the reader unloaded. Nil (the
    /// default): the load cannot be cancelled. A 590 MB executable parses for
    /// 5.4 s, and whoever ends a session joins the thread that is doing
    /// it.</summary>
    property    CancelRequested: TFunc<Boolean> read FCancelRequested write FCancelRequested;

    // IGenericClassProvider
    function    GetGenericClassMembers(const ClassName: string; const MethodRvas: TArray<UInt64>;
      InstanceSize: Integer; out Members: TArray<TClassMember>): Boolean;
    function    FindRoutineByLinkName(const LinkName: string; out Rva: UInt64): Boolean;

    // IClassMemberProvider -- backed by FTypes / FNameToTypeIdx.
    function    GetClassMembers(const TypeName: string;
                  out Members: TArray<TClassMember>; PreferInstanceSize: Integer = 0): Boolean;
    // IMethodSignatureProvider -- decodes a class method's declared params from
    // the FIELDLIST -> LF_METHOD -> LF_METHODLIST -> LF_MFUNCTION -> LF_ARGLIST
    // chain (on-demand; does not touch the bulk type parse).
    /// <summary>See IInPlaceMethodProvider.</summary>
    /// <param name="TypeName">The record or the object type.</param>
    /// <param name="MethodName">The method.</param>
    /// <param name="Info">What the type tables say of it.</param>
    /// <returns>False when no type of the chain declares it.</returns>
    function    TryGetInPlaceMethod(const TypeName, MethodName: string; out Info: TInPlaceMethod): Boolean;
    function    TryGetMethodParams(const ClassName, MethodName: string;
                  out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;
    function    TryGetFreeFunctionParamCount(const FuncName: string;
                  out Count: Integer): Boolean;
    // IMethodSignatureProvider -- declared parameter list of the routine owning
    // an RVA, free procedure or method alike. Types only: an ARGLIST holds no
    // names.
    function    TryGetProcSignatureByRva(Rva: UInt64;
                  out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;
    /// <summary>What the routine returns and how, from its signature record.</summary>
    /// <param name="Rva">An address inside the routine.</param>
    /// <param name="Info">The result; Passing is rpUnknown when the type does not settle it.</param>
    /// <returns>True when the routine has a signature record.</returns>
    function    TryGetRoutineResult(Rva: UInt64; out Info: TRoutineResult): Boolean;
    // ITypePointeeKindProvider -- what a pointer type id leads to, which is the
    // only way to tell a dynamic array from a plain pointer (both read `^T`).
    function    PointeeKindById(TypeId: Cardinal): Byte;
    // ITypeSizeProvider
    function    GetTypeSize(const TypeName: string; out Size: Integer): Boolean;
    function    TryIntegerRange(const TypeName: string; out MinValue, MaxValue: Int64): Boolean;
    // IClassHierarchyProvider
    function    GetParentClassName(const ClassName: string; out Parent: string): Boolean;
    // Diagnostic: human-readable kind/size/base chain for a type id.
    function    DescribeTypeChain(TypeId: Cardinal): string;

    // IEnumInfoProvider
    function    LookupEnumInfo(const TypeName: string;
                  out Info: TRsmEnumInfo): Boolean;
    function    EnumValueToOrdinal(const TypeName, ValueName: string;
                  out Ordinal: Integer; out EnumTypeName: string): Boolean;
    function    TryResolveEnumLiteral(const Name: string;
                  out Ordinal: Integer; out EnumTypeName: string;
                  const ScopeClass: string = ''): Boolean;
    function    LookupTypeKind(const TypeName: string): Byte;

    // Lower bound of an LF_ARRAY index ($0031 subrange); 0 when unknown.
    function    ArrayDimLowBound(IdxTypeId: Cardinal): Integer;
    // Byte size of an array element type (record .Size or primitive), 0 if unknown.
    function    ArrayElemByteSize(TypeId: Cardinal): Integer;

    // Diagnostics over the TD32 type table.
    function    GetTypeName(TypeId: Cardinal): string;
    function    GetTypeRecord(TypeId: Cardinal; out Rec: TTD32TypeRecord): Boolean;
    function    FindTypeByName(const Name: string;
                  out Rec: TTD32TypeRecord): Boolean;
    /// <summary>Diagnostic: the calling convention byte of a routine's signature
    /// record and its mangled name, both as stored.</summary>
    /// <param name="Rva">Any address in the routine.</param>
    /// <param name="CallConv">The raw convention byte.</param>
    /// <param name="Mangled">The mangled name.</param>
    /// <returns>False when no procedure or signature record covers it.</returns>
    function    DiagSignature(Rva: UInt64; out CallConv: Byte; out Mangled: string): Boolean;
    // Diagnostic: resolves a NAMES section index to its string. Public
    // so probe tools can dump raw fieldlist sub-record references.
    function    DiagResolveName(Idx: Cardinal): string;
    // List of source filenames (basename only, lowercase) referenced by
    // any SOURCE_MODULE record. Used by the BPL containment check so
    // breakpoint resolution can route to TD32 even when no MAP file is
    // available alongside the package.
    function    GetSourceFiles: TArray<string>;
    // ISourceFileListProvider
    function    SourceFileList(out Complete: Boolean): TArray<TSourceFileEntry>;
    /// <summary>ILineRecordProvider: every line record the reader kept (one per
    /// distinct address), sorted by RVA, in the reader's RVA space.</summary>
    /// <remarks>Always complete: the line table is parsed in full at load. The
    /// file table carries names only (the reader drops the directory at parse
    /// time). The unit of each record is recovered by walking the mapped
    /// SOURCE_MODULE tables once more, because the rows the reader keeps do not
    /// hold their module index; that walk is the cost of a call.</remarks>
    /// <param name="Complete">Always True.</param>
    /// <returns>The table; a fresh copy on every call.</returns>
    function    LineRecordTable(out Complete: Boolean): TLineRecordTable;
    /// <summary>IRoutineRangeProvider: every procedure record, sorted by start,
    /// one per distinct start address, with the range the record states.</summary>
    /// <remarks>Ends are exact (start + the record's length), never
    /// approximate. <c>UnitName</c> is left empty: the procedure rows the reader
    /// keeps do not carry their module. Anonymous-method bodies have no
    /// procedure record on either bitness and are therefore absent.</remarks>
    /// <param name="Complete">Always True.</param>
    /// <returns>The ranges; a fresh copy on every call.</returns>
    function    RoutineRanges(out Complete: Boolean): TArray<TRoutineRange>;
    /// <summary>ICodeMapWindowProvider: the procedure record with the nearest
    /// start at or below an address -- of several sharing that start the last,
    /// the one <c>RoutineRanges</c> reports -- and the start of the next one.
    /// Two bisections of the frozen procedure table.</summary>
    /// <param name="Rva">Any address, in the reader's RVA space.</param>
    /// <param name="Routine">The routine; its range may end below <c>Rva</c>.</param>
    /// <param name="HasNext">Whether a procedure record starts above it.</param>
    /// <param name="NextStart">That record's start.</param>
    /// <returns>False when every procedure record starts above the address.</returns>
    function    RoutineAtOrBelow(Rva: UInt64; out Routine: TRoutineRange;
      out HasNext: Boolean; out NextStart: UInt64): Boolean;
    /// <summary>ICodeMapWindowProvider: the line records of an address range,
    /// as <c>LineRecordTable</c> has them, without the unit of each (the walk
    /// that recovers it is the cost of the whole table).</summary>
    /// <param name="LoRva">First address of the range.</param>
    /// <param name="HiRva">One past its last address.</param>
    /// <returns>The records, ascending; <c>UnitIndex</c> is -1.</returns>
    function    LineRecordsIn(LoRva, HiRva: UInt64): TArray<TLineRecord>;
    /// <summary>ICodeMapWindowProvider: number of source files a record's
    /// <c>FileIndex</c> can name.</summary>
    /// <returns>The length of <c>LineRecordTable.Files</c>.</returns>
    function    LineRecordFileCount: Integer;
    /// <summary>ICodeMapWindowProvider: the procedure records whose name
    /// contains a text, one per distinct start, as <c>RoutineRanges</c> has
    /// them.</summary>
    /// <param name="Fragment">Text to look for, case-sensitive.</param>
    /// <returns>The ranges, sorted by start.</returns>
    function    RoutinesNamedLike(const Fragment: string): TArray<TRoutineRange>;
    // Diagnostic: returns the raw bytes (payload only, after cb+leaf) of
    // a type record. Used by probes when reverse-engineering new leaf
    // kinds. Returns nil + Len=0 if TypeId is out of range or below the
    // primitive cutoff ($1000).
    function    GetTypeRecordPayload(TypeId: Cardinal;
                  out Payload: PByte; out Len: Integer): Boolean;

    // Diagnostics
    function    AllKnownProcNames: TArray<string>;
    // Diagnostic: raw scan of every ALIGN_SYMBOLS / GLOBAL_SYMBOLS stream,
    // reporting each data/local/public record whose decoded name contains
    // NameFilter (case-insensitive; '' dumps every $0202/$0201 data global).
    // Each line carries the stream subtype, owning module/unit, record kind,
    // name, segment and computed RVA. The header lines are aggregate counts.
    // Answers "why is global X not captured?" -- e.g. on SampleApp it showed the
    // main exe's TD32 covers only ~33 units (GlobalsU is not one; its `Globals`
    // lives in libSharedFormsD29.bpl, where the same scan finds it at RVA $6F198).
    // Per-structure memory estimate of a loaded reader, for deciding WHICH
    // table is worth making lazy (issue #7). Diagnostic only.
    // Per-phase load timings, in order. Diagnostic only.
    function    DiagLoadPhases: TArray<string>;
    function    DiagMemoryReport: TArray<string>;
    function    DiagFindSymbolRecords(const NameFilter: string): TArray<string>;
    // Diagnostic: every type whose RAW name is owner-qualified, i.e. declared
    // inside a class or record. Exists because that is how nesting had to be
    // recovered -- LF_NESTTYPE is not emitted (measured) -- and a rule that
    // decides visibility must be checkable against a real binary.
    function    DiagNestedTypes(const NameFilter: string): TArray<string>;
    // Is this type declared INSIDE a class or record? Its members are then not
    // reachable by a bare name from anywhere in the language.
    function    IsNestedTypeName(const TypeName: string): Boolean;
  end;

/// <summary>Whether a binary carries CodeView information a
/// <c>TTD32FileReader</c> would load: in a <c>.debug</c> section or appended
/// past its image. Reads a few hundred bytes; nothing is parsed.</summary>
/// <param name="BinaryPath">An executable, a DLL or a package.</param>
/// <returns>False also when the file cannot be read.</returns>
function Td32DataPresent(const BinaryPath: string): Boolean;

implementation

uses
  System.Math, System.StrUtils, System.Generics.Defaults;

const
  // Type records read between two looks at CancelRequested.
  CANCEL_CHECK_RECORDS = 4096;
  // Field-list leaves of a method: overloaded or not.
  LF_METHOD    = $0408;
  LF_ONEMETHOD = $040B;
  LF_MODIFIER  = $0001;
  VOID_TYPE    = $0003;            // a predefined type id
  // Type leaves of Delphi's own.
  LF_DELPHI_SHORTSTRING = $0033;
  LF_DELPHI_METHOD      = $0034;   // a method pointer
  LF_DELPHI_VARIANT     = $0037;
  LF_DELPHI_CLASSREF    = $0038;
  LF_PROPERTY           = $0035;   // what a property is and how it is read

// The convention byte of a signature record (docs/TD32_FORMAT_NOTES.md).
function ConventionFamilyOf(CallConv: Byte): TConventionFamily;
begin
  case CallConv of
    $02, $0C: Result := cfPascal;   // pascal, register
    $00, $07: Result := cfC;        // cdecl; stdcall and safecall alike
  else
    Result := cfUnknown;
  end;
end;

{ ------------------------- helpers ------------------------- }

function DecodeTD32Name(const Buf: TBytes): string;
begin
  // TD32 names are length-prefixed byte strings, almost always ASCII
  // identifiers. Try UTF-8 first (TUTF8Encoding uses MB_ERR_INVALID_CHARS,
  // so it RAISES on a non-UTF-8 byte); fall back to ANSI, which substitutes
  // invalid bytes instead of raising. This keeps a single bad byte in one
  // symbol name from aborting the whole TD32 load.
  if Length(Buf) = 0 then Exit('');
  try
    Result := TEncoding.UTF8.GetString(Buf);
  except
    on EEncodingError do
      Result := TEncoding.ANSI.GetString(Buf);
  end;
end;

function StripBareSourceName(const S: string): string;
// dcc64 emits unqualified globals (program/unit `var`s) in TD32 as a bare
// Itanium source-name -- a decimal length prefix followed by the identifier
// (e.g. `15frmSplashScreen`, `8TlsIndex`) -- WITHOUT the `_ZN ... E` wrapper,
// so DemangleItanium (which requires `_Z`) leaves the prefix intact and the
// name fails every by-name lookup. Strip the prefix when it is exactly the
// length of the remaining identifier. A Delphi identifier never starts with a
// digit, so a leading digit run is unambiguously the length prefix; requiring
// an exact length match keeps genuinely odd names untouched.
begin
  Result := S;
  if (S = '') or not CharInSet(S[1], ['0'..'9']) then Exit;
  var P := 1;
  var Len := 0;
  while (P <= Length(S)) and CharInSet(S[P], ['0'..'9']) do begin
    Len := Len * 10 + Ord(S[P]) - Ord('0');
    Inc(P);
  end;
  if (Len >= 1) and (Length(S) - (P - 1) = Len) then
    Result := Copy(S, P, Len);
end;

function ReadAnsiShortString(P: PByte): string;
var
  Len: Byte;
  Buf: TBytes;
begin
  Len := P^;
  if Len = 0 then Exit('');
  SetLength(Buf, Len);
  Move((P + 1)^, Buf[0], Len);
  Result := DecodeTD32Name(Buf);
end;

{ ------------------------- TTD32FileReader ------------------------- }

function ReadNumericLeaf(Payload: PByte; Len: Integer; var At: Integer; out Value: Int64): Boolean;
// Variable numeric leaf: bare WORD when value < $8000, otherwise
// tag prefix indicating the storage width.
begin
  Result := False;
  if At + 2 > Len then Exit;
  var W := PWord(Payload + At)^;
  if W < $8000 then begin
    Value := W;
    Inc(At, 2);
    Exit(True);
  end;
  // Tagged numeric leaf. dcc32 and dcc64 write a negative value as $8003 and
  // four bytes, and one of 32768..65535 as $8002 and two.
  case W of
    $8000: begin // LF_CHAR (signed 8-bit)
      if At + 3 > Len then Exit;
      Value := ShortInt(Payload[At + 2]);
      Inc(At, 3);
    end;
    $8001: begin // LF_SHORT
      if At + 4 > Len then Exit;
      Value := SmallInt(PWord(Payload + At + 2)^);
      Inc(At, 4);
    end;
    $8002: begin // LF_USHORT
      if At + 4 > Len then Exit;
      Value := PWord(Payload + At + 2)^;
      Inc(At, 4);
    end;
    $8003: begin // LF_LONG
      if At + 6 > Len then Exit;
      Value := Integer(PCardinal(Payload + At + 2)^);
      Inc(At, 6);
    end;
    $8004: begin // LF_ULONG
      if At + 6 > Len then Exit;
      Value := PCardinal(Payload + At + 2)^;
      Inc(At, 6);
    end;
    $8009, $800A: begin // LF_QUADWORD, LF_UQUADWORD
      if At + 10 > Len then Exit;
      Value := PInt64(Payload + At + 2)^;
      Inc(At, 10);
    end;
  else
    Exit; // unsupported numeric leaf
  end;
  Result := True;
end;

constructor TTD32FileReader.Create;
begin
  inherited;
  FFileHandle    := INVALID_HANDLE_VALUE;
  FMappingHandle := 0;
  FBase          := nil;
  FSize          := 0;
  FTdsFileHandle    := INVALID_HANDLE_VALUE;
  FTdsMappingHandle := 0;
  FTdsBase          := nil;
  FRvaToLoc      := TDictionary<UInt64, TTD32LineEntry>.Create;
  FLineToRva     := TDictionary<UInt64, UInt64>.Create;
  FSourceFileIds := TDictionary<string, Integer>.Create;
  FNameToRva     := TDictionary<string, UInt64>.Create;
  FInnerToParent := TDictionary<string, string>.Create;
  FRvaToParentName := TDictionary<UInt64, string>.Create;
  FRvaToParentRva  := TDictionary<UInt64, UInt64>.Create;
  FGlobalByName  := TDictionary<string, Integer>.Create;
  FProcLocalChains := TDictionary<string, TTD32LocalChain>.Create;
  FRvaLocalChains  := TDictionary<UInt64, TTD32LocalChain>.Create;
  FTypeIdToRecord:= TDictionary<Cardinal, Integer>.Create;
  FNameToTypeIdx := TDictionary<string, Integer>.Create;
  FNextSameName  := TDictionary<Integer, Integer>.Create;
  FGenericTypesLock := TObject.Create;
  FModIndexUnit  := TDictionary<Word, string>.Create;
  FModuleCode    := TDictionary<Word, TArray<TTD32CodeRange>>.Create;
  FStrayRvas     := TDictionary<UInt64, Boolean>.Create;
  FUnitGlobals   := TDictionary<string, TGlobalSymbol>.Create;
  FGlobalsByName := TDictionary<string, TArray<TUnitGlobal>>.Create;
  FGlobalUnits   := TDictionary<string, Boolean>.Create;
  FUnitProcs     := TDictionary<string, UInt64>.Create;
  FGlobalFirstUnit  := TDictionary<string, string>.Create;
  FCollidingGlobals := TDictionary<string, Boolean>.Create;
end;

destructor TTD32FileReader.Destroy;
begin
  CloseMappedFile;
  FRvaToLoc.Free;
  FLineToRva.Free;
  FSourceFileIds.Free;
  FNameToRva.Free;
  FInnerToParent.Free;
  FRvaToParentName.Free;
  FRvaToParentRva.Free;
  FGlobalByName.Free;
  FProcLocalChains.Free;
  FRvaLocalChains.Free;
  FTypeIdToRecord.Free;
  FOwnerTypeNames.Free;
  FNameToTypeIdx.Free;
  FNextSameName.Free;
  FGenericTypes.Free;
  FGenericTypesLock.Free;
  FModIndexUnit.Free;
  FModuleCode.Free;
  FStrayRvas.Free;
  FUnitGlobals.Free;
  FGlobalsByName.Free;
  FGlobalUnits.Free;
  FUnitProcs.Free;
  FGlobalFirstUnit.Free;
  FCollidingGlobals.Free;
  inherited;
end;

procedure TTD32FileReader.OpenMappedFile(const ExePath: string);
begin
  FFileHandle := CreateFileW(PChar(ExePath), GENERIC_READ, FILE_SHARE_READ, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if FFileHandle = INVALID_HANDLE_VALUE then
    raise Exception.CreateFmt('Cannot open %s', [ExePath]);
  var Hi: DWORD := 0;
  var Lo: DWORD := GetFileSize(FFileHandle, @Hi);
  FSize := (Int64(Hi) shl 32) or Lo;
  FMappingHandle := CreateFileMapping(FFileHandle, nil, PAGE_READONLY, 0, 0, nil);
  if FMappingHandle = 0 then begin
    CloseMappedFile;
    raise Exception.Create('CreateFileMapping failed');
  end;
  FBase := MapViewOfFile(FMappingHandle, FILE_MAP_READ, 0, 0, 0);
  if FBase = nil then begin
    CloseMappedFile;
    raise Exception.Create('MapViewOfFile failed');
  end;
end;

procedure TTD32FileReader.CloseMappedFile;
begin
  if FBase <> nil then begin
    UnmapViewOfFile(FBase);
    FBase := nil;
  end;
  if FMappingHandle <> 0 then begin
    CloseHandle(FMappingHandle);
    FMappingHandle := 0;
  end;
  if FFileHandle <> INVALID_HANDLE_VALUE then begin
    CloseHandle(FFileHandle);
    FFileHandle := INVALID_HANDLE_VALUE;
  end;
  // Second mapping (external `.tds`), if any.
  if FTdsBase <> nil then begin
    UnmapViewOfFile(FTdsBase);
    FTdsBase := nil;
  end;
  if FTdsMappingHandle <> 0 then begin
    CloseHandle(FTdsMappingHandle);
    FTdsMappingHandle := 0;
  end;
  if FTdsFileHandle <> INVALID_HANDLE_VALUE then begin
    CloseHandle(FTdsFileHandle);
    FTdsFileHandle := INVALID_HANDLE_VALUE;
  end;
end;

function TTD32FileReader.RvaToFilePtr(Rva: Cardinal): PByte;
// Maps an image-relative RVA to a pointer inside the mmap'd PE file,
// using the per-section start/end ranges captured by FindDebugSection.
// Returns nil if the RVA does not lie inside any mapped section.
begin
  Result := nil;
  for var I := 0 to High(FSecRvaStart) do
    if (Rva >= FSecRvaStart[I]) and (Rva < FSecRvaEnd[I]) then begin
      var Off: Cardinal := Rva - FSecRvaStart[I] + FSecFileOff[I];
      if Int64(Off) >= FSize then Exit(nil);
      Result := FBase + Off;
      Exit;
    end;
end;

function TTD32FileReader.SegOffsetToRva(SegOneBased: Word; Offs: Cardinal): UInt64;
// Both sums wrap on purpose. The first is modulo 2^32: an external `.tds`
// stores its offsets ImageBase LOWER than the embedded convention, and the
// ImageBase folded into FSegmentVAs cancels that only by carrying out of 32
// bits. The second is modulo 2^64: the shift of a module mapped below the main
// image is `Base - exeImageBase` wrapped. Under overflow checking the first
// raised EIntOverflow for every line and symbol of every external `.tds`, so
// the adapter -- the one build that checks -- logged "TDS load failed" and
// went on with the MAP alone.
begin
  {$IFOPT Q+}{$DEFINE TD32_RESTORE_Q}{$Q-}{$ENDIF}
  Result := UInt64(Cardinal(Offs + Cardinal(FSegmentVAs[SegOneBased - 1]))) + FOutputRvaShift;
  {$IFDEF TD32_RESTORE_Q}{$Q+}{$UNDEF TD32_RESTORE_Q}{$ENDIF}
end;

procedure TTD32FileReader.ParseImportTable;
// Walks the PE image's IMAGE_IMPORT_DESCRIPTOR array (DataDirectory[1])
// and adds every named imported function to FNameToRva. The RVA stored
// is the IAT slot RVA (`FirstThunk + i*8` for PE32+), which is where
// the loader writes the resolved function address at runtime and what
// `call [IAT_slot]` references in compiler-emitted call sites. Mirrors
// MAP file behaviour for `external 'kernel32.dll' name 'X'` symbols.
//
// Layout (PE32+):
//   DOS header  : at +$3C -> PE header offset.
//   PE header   : 'PE\0\0' + COFF header + Optional header.
//   OptHdr+108  : NumberOfRvaAndSizes (UInt32). DataDirectory[16] follows.
//   DataDir[1]  : (RVA, Size) of the IMAGE_IMPORT_DESCRIPTOR array.
//   IMAGE_IMPORT_DESCRIPTOR (20 bytes): OriginalFirstThunk, TimeDateStamp,
//                                       ForwarderChain, NameRva, FirstThunk.
//                                       Terminator descriptor is all zero.
//   ILT entries (PE32+, 8 bytes each):
//     bit 63 set: ordinal import (low 16 bits = ordinal, no name)
//     bit 63 clear: low 31 bits = RVA to IMAGE_IMPORT_BY_NAME =
//                                 Hint(WORD) + zero-terminated UTF-8 name.
const
  IMAGE_DIRECTORY_ENTRY_IMPORT = 1;
begin
  if FBase = nil then Exit;
  if FSize < 64 then Exit;
  if (FBase[0] <> Ord('M')) or (FBase[1] <> Ord('Z')) then Exit;
  var PeOff: Cardinal := PCardinal(FBase + $3C)^;
  if (PeOff + 24 >= FSize) then Exit;
  if (FBase[PeOff] <> Ord('P')) or (FBase[PeOff + 1] <> Ord('E')) then Exit;
  var OptHdr := PeOff + 24;
  var Magic: Word := PWord(FBase + OptHdr)^;
  var DataDirOff: Cardinal;
  if Magic = $20B then
    DataDirOff := OptHdr + 112  // PE32+
  else
    DataDirOff := OptHdr + 96;  // PE32
  if Int64(DataDirOff) + (IMAGE_DIRECTORY_ENTRY_IMPORT + 1) * 8 > FSize then
    Exit;
  var ImpRva:  Cardinal := PCardinal(FBase + DataDirOff + IMAGE_DIRECTORY_ENTRY_IMPORT * 8)^;
  var ImpSize: Cardinal := PCardinal(FBase + DataDirOff + IMAGE_DIRECTORY_ENTRY_IMPORT * 8 + 4)^;
  if (ImpRva = 0) or (ImpSize = 0) then Exit;
  var DescP := RvaToFilePtr(ImpRva);
  if DescP = nil then Exit;
  var DescPtr: PByte := DescP;
  var Pe32Plus := (Magic = $20B);
  while True do begin
    if PCardinal(DescPtr +  0)^ = 0 then
      if PCardinal(DescPtr + 16)^ = 0 then
        Break;
    var OFT:     Cardinal := PCardinal(DescPtr +  0)^;  // OriginalFirstThunk
    // var TimeStamp := PCardinal(DescPtr + 4)^;
    // var Forwarder := PCardinal(DescPtr + 8)^;
    // var DllNameRva := PCardinal(DescPtr + 12)^;
    var FT:      Cardinal := PCardinal(DescPtr + 16)^;  // FirstThunk = IAT base
    var WalkRva: Cardinal := OFT;
    if WalkRva = 0 then
      WalkRva := FT;
    var WalkP := RvaToFilePtr(WalkRva);
    var IatRva: Cardinal := FT;
    if WalkP <> nil then begin
      var Idx: Cardinal := 0;
      while True do begin
        if Pe32Plus then begin
          if Int64(WalkP + Idx * 8 + 8) > Int64(FBase + FSize) then Break;
          var Entry: UInt64 := PUInt64(WalkP + Idx * 8)^;
          if Entry = 0 then Break;
          if (Entry and (UInt64(1) shl 63)) = 0 then begin
            var NameRva: Cardinal := Cardinal(Entry and $7FFFFFFF);
            var NameByName := RvaToFilePtr(NameRva);
            if NameByName <> nil then begin
              // skip 2-byte Hint, read NUL-terminated name
              var NameP: PAnsiChar := PAnsiChar(NameByName + 2);
              var FuncName: string := string(AnsiString(NameP));
              if FuncName <> '' then begin
                var Slot: UInt64 := UInt64(IatRva + Idx * 8) + FOutputRvaShift;
                var Key := AnsiLowerCase(FuncName);
                if not FNameToRva.ContainsKey(Key) then
                  FNameToRva.Add(Key, Slot);
              end;
            end;
          end;
          Inc(Idx);
        end else begin
          if Int64(WalkP + Idx * 4 + 4) > Int64(FBase + FSize) then Break;
          var Entry32: Cardinal := PCardinal(WalkP + Idx * 4)^;
          if Entry32 = 0 then Break;
          if (Entry32 and $80000000) = 0 then begin
            var NameRva: Cardinal := Entry32 and $7FFFFFFF;
            var NameByName := RvaToFilePtr(NameRva);
            if NameByName <> nil then begin
              var NameP: PAnsiChar := PAnsiChar(NameByName + 2);
              var FuncName: string := string(AnsiString(NameP));
              if FuncName <> '' then begin
                var Slot: UInt64 := UInt64(IatRva + Idx * 4) + FOutputRvaShift;
                var Key := AnsiLowerCase(FuncName);
                if not FNameToRva.ContainsKey(Key) then
                  FNameToRva.Add(Key, Slot);
              end;
            end;
          end;
          Inc(Idx);
        end;
      end;
    end;
    Inc(DescPtr, 20);
  end;
  // Delayed imports (IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT = 13). The
  // descriptor shape differs from the eager one:
  //   IMAGE_DELAYLOAD_DESCRIPTOR (32 bytes):
  //     +0  Attributes        : u32
  //     +4  DllNameRVA        : u32
  //     +8  ModuleHandleRVA   : u32
  //     +12 ImportAddressTbl  : u32  -- IAT (resolved addresses)
  //     +16 ImportNameTable   : u32  -- INT  (name pointers, same shape
  //                                          as eager OFT)
  //     +20 BoundDelayImpRVA  : u32
  //     +24 UnloadDelayImpRVA : u32
  //     +28 TimeDateStamp     : u32
  // Walked identically to the eager case past the field shuffle.
  const IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT = 13;
  if Int64(DataDirOff) + (IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT + 1) * 8 > FSize then
    Exit;
  var DelayRva:  Cardinal := PCardinal(FBase + DataDirOff + IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT * 8)^;
  var DelaySize: Cardinal := PCardinal(FBase + DataDirOff + IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT * 8 + 4)^;
  if (DelayRva = 0) or (DelaySize = 0) then Exit;
  var DelayP := RvaToFilePtr(DelayRva);
  if DelayP = nil then Exit;
  while True do begin
    if PCardinal(DelayP +  4)^ = 0 then  // DllNameRVA terminator
      Break;
    var IatRva:  Cardinal := PCardinal(DelayP + 12)^;
    var IntRva:  Cardinal := PCardinal(DelayP + 16)^;
    if IntRva = 0 then IntRva := IatRva;
    var IntP := RvaToFilePtr(IntRva);
    if IntP <> nil then begin
      var Idx: Cardinal := 0;
      while True do begin
        if Pe32Plus then begin
          if Int64(IntP + Idx * 8 + 8) > Int64(FBase + FSize) then Break;
          var Entry: UInt64 := PUInt64(IntP + Idx * 8)^;
          if Entry = 0 then Break;
          if (Entry and (UInt64(1) shl 63)) = 0 then begin
            var NameRva: Cardinal := Cardinal(Entry and $7FFFFFFF);
            var NameByName := RvaToFilePtr(NameRva);
            if NameByName <> nil then begin
              var NameP: PAnsiChar := PAnsiChar(NameByName + 2);
              var FuncName: string := string(AnsiString(NameP));
              if FuncName <> '' then begin
                var Slot: UInt64 := UInt64(IatRva + Idx * 8) + FOutputRvaShift;
                var Key := AnsiLowerCase(FuncName);
                if not FNameToRva.ContainsKey(Key) then
                  FNameToRva.Add(Key, Slot);
              end;
            end;
          end;
          Inc(Idx);
        end else begin
          if Int64(IntP + Idx * 4 + 4) > Int64(FBase + FSize) then Break;
          var Entry32: Cardinal := PCardinal(IntP + Idx * 4)^;
          if Entry32 = 0 then Break;
          if (Entry32 and $80000000) = 0 then begin
            var NameRva: Cardinal := Entry32 and $7FFFFFFF;
            var NameByName := RvaToFilePtr(NameRva);
            if NameByName <> nil then begin
              var NameP: PAnsiChar := PAnsiChar(NameByName + 2);
              var FuncName: string := string(AnsiString(NameP));
              if FuncName <> '' then begin
                var Slot: UInt64 := UInt64(IatRva + Idx * 4) + FOutputRvaShift;
                var Key := AnsiLowerCase(FuncName);
                if not FNameToRva.ContainsKey(Key) then
                  FNameToRva.Add(Key, Slot);
              end;
            end;
          end;
          Inc(Idx);
        end;
      end;
    end;
    Inc(DelayP, 32);
  end;
end;

function IsTD32Signature(Value: Cardinal): Boolean;
begin
  Result := (Value = TD32_SIGNATURE) or (Value = TD32_SIGNATURE_BCB);
end;

function Td32DataPresent(const BinaryPath: string): Boolean;
// The header and the section table of the file, then the two places a signature
// can be: the same anchors FindDebugSection, FindTD32Header and
// FindAppendedDebugBlob use, without mapping the file.
const
  HEAD_SCAN = 260;
var
  Image: TFileStream;

  function ReadAt(Offset: Int64; Buffer: PByte; Count: Integer): Boolean;
  begin
    if (Offset < 0) or (Offset + Count > Image.Size) then
      Exit(False);
    Image.Position := Offset;
    Result := Image.Read(Buffer^, Count) = Count;
  end;

  function SignatureAt(Offset: Int64): Boolean;
  begin
    var Value: Cardinal := 0;
    Result := ReadAt(Offset, @Value, SizeOf(Value)) and IsTD32Signature(Value);
  end;

  function SignatureInTheHead(Offset, Size: Int64): Boolean;
  begin
    var Head: array[0..HEAD_SCAN - 1] of Byte;
    var Count := Integer(Min(Int64(HEAD_SCAN), Size));
    if (Count < SizeOf(Cardinal)) or not ReadAt(Offset, @Head[0], Count) then
      Exit(False);
    for var I := 0 to Count - SizeOf(Cardinal) do
      if IsTD32Signature(PCardinal(@Head[I])^) then
        Exit(True);
    Result := False;
  end;

  function DebugSectionHoldsIt: Boolean;
  begin
    Result := False;
    var PeOffset: Cardinal := 0;
    var FileHeader: array[0..23] of Byte;
    if not ReadAt($3C, @PeOffset, SizeOf(PeOffset)) or not ReadAt(PeOffset, @FileHeader[0], SizeOf(FileHeader)) then
      Exit;
    if PCardinal(@FileHeader[0])^ <> $4550 then   // 'PE'#0#0
      Exit;
    var SectionTable := Int64(PeOffset) + SizeOf(FileHeader) + PWord(@FileHeader[20])^;
    for var I := 0 to PWord(@FileHeader[6])^ - 1 do begin
      var Section: array[0..39] of Byte;
      if not ReadAt(SectionTable + I * SizeOf(Section), @Section[0], SizeOf(Section)) then
        Exit;
      if PUInt64(@Section[0])^ <> $67756265642E then   // '.debug'#0#0
        Continue;
      var RawSize: Int64 := PCardinal(@Section[16])^;
      var RawOffset: Int64 := PCardinal(@Section[20])^;
      Exit(SignatureAt(RawOffset + RawSize - 8) or SignatureInTheHead(RawOffset, RawSize));
    end;
  end;

begin
  Result := False;
  try
    Image := TFileStream.Create(BinaryPath, fmOpenRead or fmShareDenyNone);
  except
    on EFOpenError do
      Exit;
  end;
  try
    Result := DebugSectionHoldsIt or SignatureAt(Image.Size - 8);
  finally
    Image.Free;
  end;
end;

function TTD32FileReader.FindDebugSection: Boolean;
begin
  Result := False;
  if FSize < 64 then Exit;
  if (FBase[0] <> Ord('M')) or (FBase[1] <> Ord('Z')) then Exit;
  var PeOff: Cardinal := PCardinal(FBase + $3C)^;
  if (PeOff + 24 >= FSize) then Exit;
  if (FBase[PeOff] <> Ord('P')) or (FBase[PeOff + 1] <> Ord('E')) then Exit;
  var NumSections: Word := PWord(FBase + PeOff + 6)^;
  var OptSize:     Word := PWord(FBase + PeOff + 20)^;
  // Preferred ImageBase from the optional header: PE32+ ($20B) stores an 8-byte
  // ImageBase at optHdr+24; PE32 ($10B) a 4-byte one at optHdr+28.
  var OptHdr := PeOff + 24;
  var OptMagic: Word := PWord(FBase + OptHdr)^;
  FPe32Plus := OptMagic = $20B;
  if OptMagic = $20B then
    FImageBase := PUInt64(FBase + OptHdr + 24)^
  else
    FImageBase := PCardinal(FBase + OptHdr + 28)^;
  var SectTbl := PeOff + 24 + OptSize;
  for var I := 0 to NumSections - 1 do begin
    var Hdr := SectTbl + Cardinal(I) * 40;
    var NameP := FBase + Hdr;
    var SecName: AnsiString;
    SetString(SecName, PAnsiChar(NameP), 8);
    var Z := Pos(AnsiChar(#0), SecName);
    if Z > 0 then
      SecName := Copy(SecName, 1, Z - 1);
    var SecVSize:   Cardinal := PCardinal(FBase + Hdr +  8)^;
    var SecVA:      Cardinal := PCardinal(FBase + Hdr + 12)^;
    var SecRawSize: Cardinal := PCardinal(FBase + Hdr + 16)^;
    var SecRawOff:  Cardinal := PCardinal(FBase + Hdr + 20)^;
    FSegmentVAs   := FSegmentVAs   + [UInt64(SecVA)];
    FSecRvaStart  := FSecRvaStart  + [SecVA];
    var EndRva: Cardinal := SecVSize;
    if SecRawSize > EndRva then EndRva := SecRawSize;
    FSecRvaEnd    := FSecRvaEnd    + [SecVA + EndRva];
    FSecFileOff   := FSecFileOff   + [SecRawOff];
    if string(SecName) = '.debug' then begin
      FDebugRawSize := PCardinal(FBase + Hdr + 16)^;
      FDebugRawOff  := PCardinal(FBase + Hdr + 20)^;
      if (FDebugRawOff = 0) or (Int64(FDebugRawOff) + FDebugRawSize > FSize) then
        Exit;
      FDebugBase := FBase + FDebugRawOff;
      FDebugEnd  := FDebugBase + FDebugRawSize;
      Result := True;
    end;
  end;
end;

function TTD32FileReader.FindTD32Header: Boolean;
begin
  Result := False;
  if FDebugBase = nil then Exit;
  // Trailer at end-8: signature + offset-back. Most reliable anchor.
  if FDebugRawSize < 16 then Exit;
  var Trailer := FDebugBase + FDebugRawSize - 8;
  var TrailerSig: Cardinal := PCardinal(Trailer)^;
  if IsTD32Signature(TrailerSig) then begin
    var OffBack: Cardinal := PCardinal(Trailer + 4)^;
    if (OffBack > 0) and (OffBack <= FDebugRawSize) then begin
      var Candidate := FDebugBase + FDebugRawSize - OffBack;
      if IsTD32Signature(PCardinal(Candidate)^) then begin
        FTd32Base   := Candidate;
        FSignature  := PCardinal(Candidate)^;
        Exit(True);
      end;
    end;
  end;
  // Fallback: linear scan for the signature in the first 256 bytes.
  var Limit := Min(Int64(256), Int64(FDebugRawSize - 4));
  for var I: Int64 := 0 to Limit do begin
    if IsTD32Signature(PCardinal(FDebugBase + I)^) then begin
      FTd32Base  := FDebugBase + I;
      FSignature := PCardinal(FDebugBase + I)^;
      Exit(True);
    end;
  end;
end;

function TTD32FileReader.FindAppendedDebugBlob: Boolean;
// A CodeView blob does not have to live in a `.debug` section: it can simply be
// appended past the end of the image, with nothing in the section table
// describing it. The Borland debugger never looks for a section at all -- it
// seeks to the end of the FILE, reads the trailer (signature + distance back to
// the start of the blob) and re-checks the signature at the computed start.
// That is what this does, and it is the only way such a binary can be read.
//
// The section walk still runs first, and not only for the embedded case: it is
// what builds FSegmentVAs / FSecRva* / FImageBase, without which no CodeView
// offset can be turned into an RVA. So this is a fallback for LOCATING the
// blob, not a replacement for parsing the PE.
begin
  Result := False;
  if (FBase = nil) or (FSize < 16) then Exit;
  var Trailer := FBase + FSize - 8;
  if not IsTD32Signature(PCardinal(Trailer)^) then Exit;
  var OffBack: Cardinal := PCardinal(Trailer + 4)^;
  if (OffBack = 0) or (Int64(OffBack) > FSize) then Exit;
  var StartOff: Int64 := FSize - OffBack;
  if not IsTD32Signature(PCardinal(FBase + StartOff)^) then Exit;
  FDebugRawOff  := Cardinal(StartOff);
  FDebugRawSize := Cardinal(FSize - StartOff);
  FDebugBase    := FBase + StartOff;
  FDebugEnd     := FBase + FSize;
  Result := True;
end;

function TTD32FileReader.ReadDirectory: Boolean;
// CodeView v4 directory header layout:
//   +0  cbDirHeader : u16
//   +2  cbDirEntry  : u16
//   +4  cDir        : u32   (entries in THIS block)
//   +8  lfoNextDir  : u32   (TD32-relative offset of next block, or 0)
//   +12 flags       : u32
// The header is followed by `cDir * cbDirEntry` bytes of directory
// entries. If `lfoNextDir <> 0`, a second header lives there with the
// same shape, contributing more entries. We collect them all into
// FDirEntries so callers see a single flat list.
//
// Athens 36 has been observed emitting a single block even for large
// binaries (SampleApp = 21718 entries, no chain). The chain walk is in
// place for forward-compatibility with future toolchain releases.
const
  MAX_BLOCKS = 16;
begin
  Result := False;
  if FTd32Base = nil then Exit;
  SetLength(FDirEntries, 0);
  var Rel: Cardinal := PCardinal(FTd32Base + 4)^;
  for var Block := 0 to MAX_BLOCKS - 1 do begin
    var Abs_ := FTd32Base + Rel;
    if (Abs_ < FDebugBase) or (Abs_ + 16 > FDebugEnd) then Exit;
    var HeaderSize: Word := PWord(Abs_)^;
    var EntrySize: Word := PWord(Abs_ + 2)^;
    var Count: Cardinal := PCardinal(Abs_ + 4)^;
    var Next: Cardinal := PCardinal(Abs_ + 8)^;
    if (HeaderSize < 16) or (EntrySize < 12) or
       (Count > 1000000) then Exit;
    if Block = 0 then begin
      FDirBase      := Abs_ + HeaderSize;
      FDirEntrySize := EntrySize;
    end;
    var EntryStart := Abs_ + HeaderSize;
    if EntryStart + Int64(Count) * EntrySize > FDebugEnd then Exit;
    var BlockStart := Length(FDirEntries);
    SetLength(FDirEntries, BlockStart + Integer(Count));
    for var I := 0 to Integer(Count) - 1 do begin
      var P := EntryStart + I * EntrySize;
      FDirEntries[BlockStart + I].SubType  := PWord(P)^;
      FDirEntries[BlockStart + I].ModIndex := PWord(P + 2)^;
      FDirEntries[BlockStart + I].Offset   := PCardinal(P + 4)^;
      FDirEntries[BlockStart + I].Size     := PCardinal(P + 8)^;
    end;
    if Next = 0 then
      Break;
    Rel := Next;
  end;
  FDirCount := Length(FDirEntries);
  Result    := FDirCount > 0;
end;

function TTD32FileReader.ReadDirectoryEntry(Index: Integer;
  out E: TTD32DirectoryEntry): Boolean;
begin
  Result := False;
  if (Index < 0) or (Index >= Length(FDirEntries)) then Exit;
  E := FDirEntries[Index];
  Result := True;
end;

procedure TTD32FileReader.LocateNamesSection;
begin
  FNamesBase    := nil;
  FNamesSize    := 0;
  FNamesCount   := 0;
  FNamesIndexed := False;
  SetLength(FNameSpans, 0);
  for var I := 0 to Integer(FDirCount) - 1 do begin
    var E: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(I, E) then Continue;
    if E.SubType = SST_NAMES then begin
      var P := FTd32Base + E.Offset;
      if (P < FDebugBase) or (P + 4 > FDebugEnd) then Exit;
      FNamesCount := PCardinal(P)^;
      FNamesBase  := P + 4;
      FNamesSize  := E.Size - 4;
      // Index the names table NOW, during the load. What is built is the span
      // table, not the strings: decoding happens per call in ResolveNameByIndex.
      //
      // What must NOT move back into the resolution path is the BUILD.
      // TTD32FileReader has no lock of any kind and is shared by every consumer
      // of a module's symbols; an earlier lazy version MUTATED the reader from
      // the hot naming path (SetLength + element writes + a dictionary Add) long
      // after publication. Two threads naming addresses in the same module raced
      // a dynamic-array realloc, and the cache's `Add` (not AddOrSetValue) could
      // raise a duplicate-key EListError out of a stackTrace. Building here
      // makes the reader immutable once loaded, which is what lets the symbol
      // prefetcher hand a finished reader to the dispatch thread without any
      // synchronisation at all. Resolving on demand is safe precisely because it
      // only READS that finished table.
      BuildNamesIndex;
      Exit;
    end;
  end;
end;

procedure TTD32FileReader.BuildNamesIndex;
begin
  if FNamesIndexed or (FNamesBase = nil) then
    Exit;
  // Walk the names table once. JCL format: each name = <LenByte><Bytes><NUL>.
  // For Len > 255: 255 stored in lenbyte then actual content includes
  // 256-byte chunks until a NUL terminator is reached.
  //
  // Only the span is recorded. The walk still has to visit every name, because
  // an entry can only be found by stepping over the one before it, but it no
  // longer decodes what it steps over.
  SetLength(FNameSpans, FNamesCount + 1);
  var P := FNamesBase;
  var Stop := FNamesBase + FNamesSize;
  var I: Cardinal := 1;
  while (P < Stop) and (I <= FNamesCount) do begin
    var L := P^;
    Inc(P);  // past length byte
    var Start := P;
    Inc(P, L);
    // Tail: scan for NUL. JCL: "while PszName^ <> #0 do Inc(pszName, 256)".
    while (P < Stop) and (P^ <> 0) do
      Inc(P, 256);
    var ActualLen: Int64 := P - Start;
    if (Start < Stop) and (ActualLen > 0) and (ActualLen < FNamesSize) then begin
      FNameSpans[I].Offset := Cardinal(Start - FNamesBase);
      FNameSpans[I].Len    := Cardinal(ActualLen);
    end;
    Inc(P);  // past NUL terminator
    Inc(I);
  end;
  FNamesIndexed := True;
end;

function TTD32FileReader.HasNameAt(Idx: Cardinal): Boolean;
// Whether a name index refers to a non-empty name, WITHOUT building the string.
//
// The parse paths need this and nothing more: a symbol whose name is missing is
// skipped, and asking ResolveNameByIndex would decode and then throw away a
// string for every symbol in the binary -- which is most of what deferring the
// names was meant to avoid.
begin
  Result := (Idx >= 1) and (Idx < Cardinal(Length(FNameSpans))) and
            (FNameSpans[Idx].Len > 0);
end;

function TTD32FileReader.ResolveNameByIndex(Idx: Cardinal): string;
begin
  // Pure read: the span table is complete before the reader is published (see
  // LocateNamesSection) and the mapped segment it points into stays mapped for
  // the reader's lifetime. Nothing here writes to the instance, which is what
  // lets several threads name addresses in the same module without a lock.
  //
  // No memo cache on purpose: a cache would be exactly the mutation this method
  // must not perform. Callers that resolve the same name in a loop should hoist
  // the result, not ask the reader to remember it.
  Result := '';
  if not HasNameAt(Idx) then Exit;
  var Span := FNameSpans[Idx];
  if Span.Len = 0 then Exit;
  var Buf: TBytes;
  SetLength(Buf, Span.Len);
  Move((FNamesBase + Span.Offset)^, Buf[0], Span.Len);
  Result := DecodeTD32Name(Buf);
end;

procedure TTD32FileReader.ReadModuleCode;
// MODULE subsection: 28 bytes, the segment count at +4, then 12 bytes a segment
// (segment, flags with bit 0 = code, offset, size). Identical to the segment
// rows of the MAP on both bitnesses.
const
  HEADER_BYTES  = 28;
  SEGMENT_BYTES = 12;
  FLAG_CODE     = 1;
begin
  for var DirIdx := 0 to Integer(FDirCount) - 1 do begin
    var Entry: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(DirIdx, Entry) or (Entry.SubType <> SST_MODULE) then
      Continue;
    var Base := FTd32Base + Entry.Offset;
    if (Base < FDebugBase) or (Base + Entry.Size > FDebugEnd) or (Entry.Size < HEADER_BYTES) then
      Continue;
    var SegmentCount := Min(Integer(PWord(Base + 4)^), (Integer(Entry.Size) - HEADER_BYTES) div SEGMENT_BYTES);
    var Ranges: TArray<TTD32CodeRange> := nil;
    for var I := 0 to SegmentCount - 1 do begin
      var Raw := Base + HEADER_BYTES + SEGMENT_BYTES * I;
      if (PWord(Raw + 2)^ and FLAG_CODE) = 0 then
        Continue;
      var Range: TTD32CodeRange;
      Range.Segment := PWord(Raw)^;
      Range.Start   := PCardinal(Raw + 4)^;
      Range.Size    := PCardinal(Raw + 8)^;
      Ranges := Ranges + [Range];
    end;
    FModuleCode.AddOrSetValue(Entry.ModIndex, Ranges);
  end;
end;

function TTD32FileReader.IsInModuleCode(ModIndex, Segment: Word; Offset: Cardinal): Boolean;
// The linker writes the `end.` of a unit without initialization code just past
// the unit's code: that address is the next unit's, and one without line
// numbers would pass for this unit's source. True when the module states no
// code at all: nothing to judge by.
begin
  var Ranges: TArray<TTD32CodeRange>;
  if not FModuleCode.TryGetValue(ModIndex, Ranges) or (Ranges = nil) then
    Exit(True);
  for var Range in Ranges do
    if (Range.Segment = Segment) and (Offset >= Range.Start) and (Offset - Range.Start < Range.Size) then
      Exit(True);
  Result := False;
end;

procedure TTD32FileReader.ParseSourceModule(const Entry: TTD32DirectoryEntry);
var
  SecBase: PByte;
begin
  SecBase := FTd32Base + Entry.Offset;
  if (SecBase < FDebugBase) or (SecBase + Entry.Size > FDebugEnd) then Exit;
  if Entry.Size < 4 then Exit;
  var SegCount:  Word := PWord(SecBase)^;
  var FileCount: Word := PWord(SecBase + 2)^;
  if (SegCount = 0) or (FileCount = 0) then Exit;
  if 4 + 4 * Integer(SegCount) > Integer(Entry.Size) then Exit;

  // Read first file entry (in practice Athens 36 emits one file per module).
  for var FileIdx := 0 to FileCount - 1 do begin
    var BaseSrcFile: Cardinal := PCardinal(SecBase + 4 + 4 * FileIdx)^;
    var FileEntry := SecBase + BaseSrcFile;
    if (FileEntry < SecBase) or (FileEntry + 6 > SecBase + Entry.Size) then
      Continue;

    var FSegCount: Word := PWord(FileEntry)^;
    var NameIdx: Cardinal := PCardinal(FileEntry + 2)^;
    if FSegCount = 0 then Continue;
    var BaseSrcLinesOff := FileEntry + 6;
    if BaseSrcLinesOff + 4 * Integer(FSegCount) > SecBase + Entry.Size then
      Continue;

    // Athens 36 does NOT embed a ShortString name in TFileEntry. The file
    // name is resolved via NameIndex into the NAMES subsection. Fall back
    // to a synthetic placeholder if the name lookup fails (e.g. when NAMES
    // subsection is missing or NameIndex is out of range).
    var SrcFileName := ResolveNameByIndex(NameIdx);
    if SrcFileName = '' then
      SrcFileName := Format('mod_%d', [Entry.ModIndex]);
    var BaseName := ExtractFileName(SrcFileName);
    // Intern it once here: every line entry below refers to this file by index,
    // so the name is stored once per FILE rather than once per LINE.
    var FileId := InternSourceFile(BaseName);
    // Record module-index -> owning unit (basename, no ext) for per-module
    // global attribution. First file entry wins (one file per module on Athens).
    if not FModIndexUnit.ContainsKey(Entry.ModIndex) then
      FModIndexUnit.Add(Entry.ModIndex, ChangeFileExt(BaseName, ''));

    // Walk per-segment line tables.
    for var Seg := 0 to FSegCount - 1 do begin
      var LineMapOff: Cardinal := PCardinal(BaseSrcLinesOff + 4 * Seg)^;
      var LineTbl := SecBase + LineMapOff;
      if (LineTbl < SecBase) or (LineTbl + 4 > SecBase + Entry.Size) then
        Continue;
      var SegIdx: Word := PWord(LineTbl)^;
      var PairCount: Word := PWord(LineTbl + 2)^;
      if PairCount = 0 then Continue;
      var OffsetsArr := LineTbl + 4;
      var LinesArr   := LineTbl + 4 + 4 * Integer(PairCount);
      if LinesArr + 2 * Integer(PairCount) > SecBase + Entry.Size then
        Continue;
      // SegIdx is 1-based and indexes the PE section table built during
      // FindDebugSection. If out of range, skip this segment.
      if (SegIdx = 0) or (SegIdx > Cardinal(Length(FSegmentVAs))) then
        Continue;
      for var P := 0 to PairCount - 1 do begin
        var Offs: Cardinal := PCardinal(OffsetsArr + 4 * P)^;
        var LineNum: Word := PWord(LinesArr + 2 * P)^;
        if (Offs = 0) or (LineNum = 0) then Continue;
        var Rva: UInt64 := SegOffsetToRva(SegIdx, Offs);
        var IsOwnCode := IsInModuleCode(Entry.ModIndex, SegIdx, Offs);
        // The record of the module the address belongs to wins, whichever is
        // read first.
        if IsOwnCode then
          FStrayRvas.Remove(Rva)
        else if FRvaToLoc.ContainsKey(Rva) then
          Continue
        else
          FStrayRvas.AddOrSetValue(Rva, True);
        var LineEntry: TTD32LineEntry;
        LineEntry.FileId := FileId;
        LineEntry.Line   := LineNum;
        FRvaToLoc.AddOrSetValue(Rva, LineEntry);
        var Key := LineKey(FileId, LineNum);
        // Keep the FIRST RVA seen for any (file,line) pair, matching MAP
        // file behavior: stable breakpoint placement at the line's earliest
        // emitted instruction.
        if not FLineToRva.ContainsKey(Key) then
          FLineToRva.Add(Key, Rva);
      end;
    end;
  end;
end;

procedure TTD32FileReader.RaiseIfCancelled;
begin
  if Assigned(FCancelRequested) and FCancelRequested() then
    raise ETD32LoadCancelled.Create('the load of ' + FExePath + ' was cancelled');
end;

procedure TTD32FileReader.ParseAllSourceModules;
begin
  ReadModuleCode;
  for var I := 0 to Integer(FDirCount) - 1 do begin
    RaiseIfCancelled;
    var E: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(I, E) then Continue;
    if E.SubType = SST_SOURCE_MODULE then
      ParseSourceModule(E);
  end;
end;

procedure TTD32FileReader.RebuildSortedRvas;
// Freezes the two line tables into sorted arrays and drops the dictionaries
// that built them.
//
// The dictionaries earn their keep exactly once -- while parsing, where entries
// arrive in no order and the first/last-wins rules have to be applied. After
// that they are read-only for the life of the reader, and a hash table is the
// wrong shape for that: measured at 127.8 MB and 109.4 MB on the 530 MB image,
// against 16 bytes per row in an array. The forward lookup already did a binary
// search for its nearest-line fallback, so the cost of losing O(1) is one
// binary search on the exact-hit path too.
begin
  SetLength(FLineRows, FRvaToLoc.Count);
  var I := 0;
  for var KV in FRvaToLoc do begin
    FLineRows[I].Rva    := KV.Key;
    FLineRows[I].FileId := KV.Value.FileId;
    FLineRows[I].Line   := KV.Value.Line;
    Inc(I);
  end;
  TArray.Sort<TTD32LineRow>(FLineRows, TComparer<TTD32LineRow>.Construct(
    function(const A, B: TTD32LineRow): Integer
    begin
      if A.Rva < B.Rva then
        Result := -1
      else if A.Rva > B.Rva then
        Result := 1
      else
        Result := 0;
    end));

  SetLength(FLineKeyRows, FLineToRva.Count);
  I := 0;
  for var KV in FLineToRva do begin
    FLineKeyRows[I].Key := KV.Key;
    FLineKeyRows[I].Rva := KV.Value;
    Inc(I);
  end;
  TArray.Sort<TTD32LineKeyRow>(FLineKeyRows, TComparer<TTD32LineKeyRow>.Construct(
    function(const A, B: TTD32LineKeyRow): Integer
    begin
      if A.Key < B.Key then
        Result := -1
      else if A.Key > B.Key then
        Result := 1
      else
        Result := 0;
    end));

  // FSortedRvas stays a separate array of just the RVAs: it is handed out whole
  // by SortedRvas() to callers that iterate line addresses, and they should not
  // have to know this row shape.
  SetLength(FSortedRvas, Length(FLineRows));
  for var K := 0 to High(FLineRows) do
    FSortedRvas[K] := FLineRows[K].Rva;

  // The two sorts cost about 0.9 s on the 530 MB image, which is what this
  // change trades for its 312 MB. Hand-written quicksorts with direct field
  // comparisons were written and measured against the generic sort above: they
  // recovered 0.35 s of that, which does not pay for ninety lines of
  // hand-rolled sorting in a symbol reader. Recorded so nobody re-does it.
  //
  // Both arrays are searched by bisection for the rest of the reader's life, so
  // an ordering mistake would not fail loudly -- it would return a plausible
  // wrong line for some addresses and not others. One linear pass over each
  // (about 10 ms for 2.8M rows against a multi-second load) turns that into an
  // immediate, named failure.
  for var K := 1 to High(FLineRows) do
    if FLineRows[K].Rva < FLineRows[K - 1].Rva then
      raise Exception.CreateFmt(
        'TD32 line table came out unsorted at row %d ($%x after $%x)',
        [K, FLineRows[K].Rva, FLineRows[K - 1].Rva]);
  for var K := 1 to High(FLineKeyRows) do
    if FLineKeyRows[K].Key < FLineKeyRows[K - 1].Key then
      raise Exception.CreateFmt(
        'TD32 line-key table came out unsorted at row %d', [K]);

  FreeAndNil(FRvaToLoc);
  FreeAndNil(FLineToRva);
end;

function TTD32FileReader.FindLineRow(Rva: UInt64): Integer;
// Index of the row for exactly this RVA, or -1.
begin
  var Lo := 0;
  var Hi := High(FLineRows);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FLineRows[Mid].Rva = Rva then
      Exit(Mid);
    if FLineRows[Mid].Rva < Rva then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  Result := -1;
end;

class function TTD32FileReader.LineKey(FileId, Line: Integer): UInt64;
// (file, line) as one integer: file in the high half, line in the low half.
// Replaced a `file:line` string, which cost a heap allocation for every line in
// the binary -- 2.4 million of them, 242 MB, on one 530 MB image.
begin
  Result := (UInt64(Cardinal(FileId)) shl 32) or UInt64(Cardinal(Line));
end;

function TTD32FileReader.InternSourceFile(const BaseName: string): Integer;
// Index of BaseName in FSourceFiles, adding it on first sight. Matching is
// case-insensitive, as the old string key was, so the same unit spelled two
// ways stays one file.
begin
  var Key := AnsiLowerCase(BaseName);
  if FSourceFileIds.TryGetValue(Key, Result) then
    Exit;
  Result := Length(FSourceFiles);
  FSourceFiles := FSourceFiles + [BaseName];
  FSourceFileIds.Add(Key, Result);
end;

function TTD32FileReader.SourceFileName(FileId: Integer): string;
begin
  if (FileId >= 0) and (FileId < Length(FSourceFiles)) then
    Result := FSourceFiles[FileId]
  else
    Result := '';
end;

// Borland-style mangling, which is what dcc32 emits where dcc64 uses the
// Itanium form:
//
//   @Testtargetedge@EdgeFactorial$qqri      unit + routine
//   @Forms@TApplication@Run$qqrv            unit + class + method
//
// The `$` introduces the parameter encoding (`$qqr...`) and carries no name.
// Deliberately mirrors the Itanium demangler's presentation so a stack from a
// 32-bit target reads identically to one from a 64-bit target: the unit prefix
// is dropped for a plain routine, and a method keeps its Class.Method form.
//
// The leading `@` is what marks the FIRST component as the unit. Names stored
// WITHOUT it carry no unit component, so every component is a real scope:
//
//   TFrmColumns@Create                     class + method, no unit
//
// That shape is what an IDE-built package emits -- it is why a frame in
// `QBFDesignD29.bpl` read `TFrmColumns@Create` instead of `TFrmColumns.Create`
// (the anchored branch rejected it, so the raw name was shown). `@` is not a
// legal character in a Pascal identifier, so its presence is always a mangling
// separator and never part of a name; a name with no `@` at all is not mangled.
class function TTD32FileReader.TopLevelAtAfterSignature(const Body: string;
  DollarPos: Integer): Integer;
// Index (0-based) of the first `@` that follows the signature at TOP LEVEL, or
// -1 when there is none.
//
// A `@` inside the signature does not count, and they do occur: an argument of
// a class type is encoded as `<length><QualifiedName>`, e.g.
// `$qqrx20System@UnicodeString`, where `System@UnicodeString` is exactly the 20
// characters the prefix announces. Consuming each length-prefixed run is what
// separates that from the nested-entity suffix in `$qqrv@TColor`, where the `@`
// sits directly in the signature text. Digits appear in Borland signatures only
// as those length prefixes -- the type codes themselves are letters.
begin
  Result := -1;
  var I := DollarPos;
  while I < Length(Body) do begin
    var C := Body.Chars[I];
    if C = '@' then
      Exit(I);
    if CharInSet(C, ['0'..'9']) then begin
      var NameLen := 0;
      while (I < Length(Body)) and CharInSet(Body.Chars[I], ['0'..'9']) do begin
        NameLen := NameLen * 10 + (Ord(Body.Chars[I]) - Ord('0'));
        Inc(I);
      end;
      Inc(I, NameLen);   // skip the announced name, `@` and all
      Continue;
    end;
    Inc(I);
  end;
end;

class function TTD32FileReader.DemangleBorland(const Mangled: string;
  out InnerName, ParentName: string): Boolean;

  // `%TList__1$p23Debugger_issue@TElement%` is one component, `%TList__1`: the
  // `$` and the `@` in it belong to the arguments, whose names carry their
  // length. Taken for the start of the signature, that `$` left the real one in
  // the name -- `%TList__1.GetItem$qqri`.
  function WithoutTemplateArguments(const Body: string): string;

    function IsBetween(Value, Low, High: Integer): Boolean;
    begin
      Result := (Value >= Low) and (Value <= High);
    end;

  begin
    Result := '';
    var Pos := 0;
    while Pos < Body.Length do begin
      var Open := Body.IndexOf('%', Pos);
      var Args := -1;
      // A template in the SIGNATURE (`Show$qqr%rx14System@Variant%`) is not part
      // of the name, and the text after it is not either.
      var Signature := Body.IndexOf('$q', Pos);
      if (Open >= 0) and ((Signature < 0) or (Open < Signature)) then
        Args := Body.IndexOf('$', Open);
      if (Args < 0) or IsBetween(Body.IndexOf('@', Open), Open, Args) then
        Exit(Result + Body.Substring(Pos));
      Result := Result + Body.Substring(Pos, Args - Pos);
      Pos := Args + 1;
      while (Pos < Body.Length) and (Body.Chars[Pos] <> '%') do begin
        var NameLen := 0;
        while (Pos < Body.Length) and CharInSet(Body.Chars[Pos], ['0'..'9']) and (NameLen < Body.Length) do begin
          NameLen := NameLen * 10 + Ord(Body.Chars[Pos]) - Ord('0');
          Inc(Pos);
        end;
        if NameLen > 0 then
          Inc(Pos, NameLen)
        else
          Inc(Pos);
      end;
      Inc(Pos);
    end;
  end;

begin
  InnerName  := '';
  ParentName := '';
  Result := False;
  if Mangled = '' then
    Exit;
  var Anchored := Mangled.StartsWith('@');
  var Body := Mangled;
  if Anchored then
    Body := Body.Substring(1);
  Body := WithoutTemplateArguments(Body);
  var DollarPos := Body.IndexOf('$');
  // Everything from the signature marker on is normally noise -- `@Unit@Proc$qqrv`
  // is just `Proc`. But an entity declared INSIDE a routine is mangled as the
  // routine's full name plus `@EntityName`, so the tail after the signature can
  // carry the only part that matters. A type declared in a procedure body --
  // `procedure RunTypeSampler; type TColor = (Red, Green, Blue);` -- arrives as
  // `@Testtargettypes@RunTypeSampler$qqrv@TColor`, and truncating at the `$`
  // named it `RunTypeSampler`. Every enum and set declared inside a routine
  // therefore lost its type on a 32-bit target: the value formatter had no enum
  // to look up, so `Big` printed 10 instead of `beK` and `Cols` printed 5
  // instead of `[Red, Blue]`. dcc64 emits a plain `TColor` and never showed it.
  if DollarPos >= 0 then begin
    var NestedAt := TopLevelAtAfterSignature(Body, DollarPos);
    if NestedAt >= 0 then begin
      InnerName := Body.Substring(NestedAt + 1);
      // The enclosing routine is the scope; keep it as the parent so a caller
      // that wants qualification can build `RunTypeSampler.TColor`.
      var Scope := Body.Substring(0, DollarPos).Split(['@']);
      if Length(Scope) > 0 then
        ParentName := Scope[High(Scope)];
      Exit(InnerName <> '');
    end;
    Body := Body.Substring(0, DollarPos);
  end;
  if Body = '' then
    Exit;
  var Parts := Body.Split(['@']);
  for var P in Parts do
    if P = '' then
      Exit;   // a stray '@' means this is not the shape we think it is
  if Length(Parts) = 0 then
    Exit;
  // A unit's initialization/finalization section is presented as the OWNING
  // UNIT's name, not as the section keyword -- the same special case the
  // Itanium demangler already makes, so a main block reads the same on both
  // bitnesses. Without this, a 64-bit stack says `Testtarget` where a 32-bit
  // one says `initialization`.
  if (Length(Parts) >= 2) and
     (SameText(Parts[High(Parts)], 'initialization') or
      SameText(Parts[High(Parts)], 'finalization')) then begin
    InnerName := Parts[0];
    Exit(True);
  end;
  if not Anchored then begin
    // No unit component: a single part is a plain, unmangled name.
    if Length(Parts) = 1 then
      Exit;
    InnerName  := Parts[High(Parts)];
    ParentName := Parts[High(Parts) - 1];
    Exit(True);
  end;
  case Length(Parts) of
    1: InnerName := Parts[0];
    2: InnerName := Parts[1];                       // unit + routine
  else
    InnerName  := Parts[High(Parts)];               // unit + ... + class + method
    ParentName := Parts[High(Parts) - 1];
  end;
  Result := InnerName <> '';
end;

class function TTD32FileReader.DemangleItanium(const Mangled: string;
  out InnerName, ParentName: string): Boolean;
// Itanium ABI demangler with the Delphi-relevant subset:
//   * length-prefixed source names (Source-name production)
//   * nested names `_ZN ... E`
//   * constructors / destructors (C0..C3 / D0..D2)
//   * templates `<args>` (encoded as `I ... E`)
//   * substitution back-references (S_, S0_, S1_, ...)
//   * operator names (pl, mi, ml, ... -> Delphi-friendly form)
//   * Borland-extended prefixes (_ZTR / _ZTI / _ZTS / _ZTV / _ZTT)
//
// Anything outside the name (function signature / parameter types
// after the closing E) is discarded -- the adapter only needs the
// symbol name, not the full signature.
const
  // Itanium built-in types: single letters that mark a primitive in
  // type-position (template arguments / function args). Mapped to a
  // Delphi-friendly name when surfaced via templates.
  BuiltinTypes: array[0..21] of record Code, Name: string; end = (
    (Code: 'v'; Name: 'void'),    (Code: 'b'; Name: 'Boolean'),
    (Code: 'c'; Name: 'AnsiChar'),(Code: 'a'; Name: 'ShortInt'),
    (Code: 'h'; Name: 'Byte'),    (Code: 's'; Name: 'SmallInt'),
    (Code: 't'; Name: 'Word'),    (Code: 'i'; Name: 'Integer'),
    (Code: 'j'; Name: 'Cardinal'),(Code: 'l'; Name: 'NativeInt'),
    (Code: 'm'; Name: 'NativeUInt'),
    (Code: 'x'; Name: 'Int64'),   (Code: 'y'; Name: 'UInt64'),
    (Code: 'n'; Name: '__int128'),(Code: 'o'; Name: '__uint128'),
    (Code: 'f'; Name: 'Single'),  (Code: 'd'; Name: 'Double'),
    (Code: 'e'; Name: 'Extended'),(Code: 'g'; Name: 'Extended128'),
    (Code: 'w'; Name: 'WideChar'),(Code: 'Di'; Name: 'Char'),
    (Code: 'Ds'; Name: 'Char16'));

  // Common Itanium operator codes mapped to Delphi syntax.
  Operators: array[0..16] of record Code, Name: string; end = (
    (Code: 'pl'; Name: 'operator+'),  (Code: 'mi'; Name: 'operator-'),
    (Code: 'ml'; Name: 'operator*'),  (Code: 'dv'; Name: 'operator/'),
    (Code: 'rm'; Name: 'operator mod'),
    (Code: 'eq'; Name: 'operator='),  (Code: 'ne'; Name: 'operator<>'),
    (Code: 'lt'; Name: 'operator<'),  (Code: 'le'; Name: 'operator<='),
    (Code: 'gt'; Name: 'operator>'),  (Code: 'ge'; Name: 'operator>='),
    (Code: 'aN'; Name: 'operator&='), (Code: 'oR'; Name: 'operator|='),
    (Code: 'an'; Name: 'operator and'),(Code: 'or'; Name: 'operator or'),
    (Code: 'co'; Name: 'operator not'),(Code: 'ix'; Name: 'operator[]'));

  function LookupBuiltin(const S: string): string;
  begin
    Result := '';
    for var B in BuiltinTypes do
      if B.Code = S then Exit(B.Name);
  end;

  function LookupOperator(const S: string): string;
  begin
    Result := '';
    for var O in Operators do
      if O.Code = S then Exit(O.Name);
  end;

var
  P:    Integer;
  Subs: TArray<string>;

  procedure RememberSub(const S: string);
  begin
    if (S = '') or (Length(Subs) >= 64) then Exit;
    Subs := Subs + [S];
  end;

  function ReadLenPrefixedIdent(out S: string): Boolean;
  var Len: Integer;
  begin
    Result := False;
    S := '';
    if (P > Length(Mangled)) or not CharInSet(Mangled[P], ['0'..'9']) then Exit;
    Len := 0;
    while (P <= Length(Mangled)) and CharInSet(Mangled[P], ['0'..'9']) do begin
      Len := Len * 10 + Ord(Mangled[P]) - Ord('0');
      Inc(P);
    end;
    if (Len < 1) or (P + Len - 1 > Length(Mangled)) then Exit;
    S := Copy(Mangled, P, Len);
    Inc(P, Len);
    Result := True;
  end;

  function ReadSubstitutionId: Integer;
  // Reads `S_` -> 0, `S0_` -> 1, `S1_` -> 2, ..., `SN_` -> N+1.
  // Cursor on 'S' on entry. Leaves cursor after '_' on success.
  var Id: Integer;
  begin
    Result := -1;
    if (P > Length(Mangled)) or (Mangled[P] <> 'S') then Exit;
    Inc(P);
    if (P <= Length(Mangled)) and (Mangled[P] = '_') then begin
      Inc(P);
      Exit(0);
    end;
    Id := 0;
    while (P <= Length(Mangled)) and
          (CharInSet(Mangled[P], ['0'..'9', 'A'..'Z'])) do begin
      var C := Mangled[P];
      if CharInSet(C, ['0'..'9']) then
        Id := Id * 36 + Ord(C) - Ord('0')
      else
        Id := Id * 36 + Ord(C) - Ord('A') + 10;
      Inc(P);
    end;
    if (P > Length(Mangled)) or (Mangled[P] <> '_') then Exit;
    Inc(P);
    Result := Id + 1;
  end;

  function ParseType: string; forward;

  function ParseTemplateArgs: string;
  // Parses an Itanium template-arg list, encoded as `I <arg>+ E`. Returns
  // the rendered `<arg1, arg2, ...>` string ready to be appended to the
  // template-name.
  var
    Args: TArray<string>;
    A:    string;
  begin
    Result := '';
    if (P > Length(Mangled)) or (Mangled[P] <> 'I') then Exit;
    Inc(P);
    while (P <= Length(Mangled)) and (Mangled[P] <> 'E') do begin
      A := ParseType;
      if A = '' then begin
        // Don't get stuck on an unrecognised template arg -- consume one
        // character so the outer parser advances.
        if P <= Length(Mangled) then Inc(P);
        Continue;
      end;
      Args := Args + [A];
    end;
    if (P <= Length(Mangled)) and (Mangled[P] = 'E') then
      Inc(P);
    if Length(Args) = 0 then Exit;
    Result := '<' + string.Join(', ', Args) + '>';
  end;

  function ParseType: string;
  // Subset of the Itanium <type> production sufficient to render template
  // arguments. Substitutions reuse previously stored components; built-in
  // single-letter codes map to Delphi primitive names; length-prefixed
  // identifiers are taken as user-defined type names.
  var
    SubId: Integer;
    Code:  string;
  begin
    Result := '';
    if P > Length(Mangled) then Exit;
    var C := Mangled[P];
    // Substitution back-reference.
    if C = 'S' then begin
      SubId := ReadSubstitutionId;
      if (SubId >= 0) and (SubId < Length(Subs)) then
        Result := Subs[SubId];
      Exit;
    end;
    // Length-prefixed source name -- user-defined type.
    if CharInSet(C, ['0'..'9']) then begin
      var Ident: string;
      if ReadLenPrefixedIdent(Ident) then begin
        Result := Ident;
        RememberSub(Result);
      end;
      Exit;
    end;
    // Pointer / reference qualifiers wrap a sub-type.
    if (C = 'P') or (C = 'R') or (C = 'O') then begin
      Inc(P);
      var Inner := ParseType;
      if Inner <> '' then begin
        if C = 'P' then Result := '^' + Inner
        else            Result := Inner;
        RememberSub(Result);
      end;
      Exit;
    end;
    // Nested `N ... E` inside a template arg.
    if C = 'N' then begin
      Inc(P);
      var Parts: TArray<string>;
      while (P <= Length(Mangled)) and (Mangled[P] <> 'E') do begin
        var T := ParseType;
        if T = '' then Break;
        Parts := Parts + [T];
      end;
      if (P <= Length(Mangled)) and (Mangled[P] = 'E') then Inc(P);
      if Length(Parts) > 0 then Result := string.Join('.', Parts);
      Exit;
    end;
    // Built-in primitive (single character).
    Code := C;
    Inc(P);
    Result := LookupBuiltin(Code);
    if Result <> '' then Exit;
    // 2-letter built-in (Di / Ds for Char family).
    if (P <= Length(Mangled)) and (Code = 'D') then begin
      var Code2 := Code + Mangled[P];
      var Hit := LookupBuiltin(Code2);
      if Hit <> '' then begin
        Inc(P);
        Exit(Hit);
      end;
    end;
    // Unknown -- return the single character so the outer parser can
    // tell something was consumed.
    Result := Code;
  end;

  function ReadNamePart(out Part: string): Boolean;
  // Reads one component of a nested-name: source name (with optional
  // template args), operator name, constructor / destructor marker, or
  // a substitution back-reference. Side-effect: appends a substitution
  // entry for source names (per Itanium ABI rule).
  var
    Tmpl: string;
  begin
    Result := False;
    Part := '';
    if P > Length(Mangled) then Exit;
    var C := Mangled[P];
    // Constructor / destructor markers.
    if CharInSet(C, ['C', 'D']) and (P + 1 <= Length(Mangled)) and
       CharInSet(Mangled[P + 1], ['0'..'3']) then begin
      if C = 'C' then Part := 'Create' else Part := 'Destroy';
      Inc(P, 2);
      Exit(True);
    end;
    // Substitution back-reference.
    if C = 'S' then begin
      var Id := ReadSubstitutionId;
      if (Id >= 0) and (Id < Length(Subs)) then begin
        Part := Subs[Id];
        Result := True;
      end;
      Exit;
    end;
    // Operator name (2 lowercase / mixed-case letters with known code).
    if not CharInSet(C, ['0'..'9']) and (P + 1 <= Length(Mangled)) then begin
      var Op := Copy(Mangled, P, 2);
      var OpName := LookupOperator(Op);
      if OpName <> '' then begin
        Part := OpName;
        Inc(P, 2);
        Exit(True);
      end;
    end;
    // Length-prefixed source name (optionally followed by template args).
    if not ReadLenPrefixedIdent(Part) then Exit;
    if (P <= Length(Mangled)) and (Mangled[P] = 'I') then begin
      Tmpl := ParseTemplateArgs;
      if Tmpl <> '' then
        Part := Part + Tmpl;
    end;
    RememberSub(Part);
    Result := True;
  end;

var
  Parts: TArray<string>;
  Part:  string;
begin
  Result     := False;
  InnerName  := '';
  ParentName := '';
  if Mangled = '' then Exit;
  if not Mangled.StartsWith('_Z') then Exit;
  // Itanium nested-name `_ZN ... E` (most common shape for Delphi).
  if (Length(Mangled) >= 3) and (Mangled[3] = 'N') then begin
    P := 4;
    while (P <= Length(Mangled)) and (Mangled[P] <> 'E') do begin
      if not ReadNamePart(Part) then Exit;
      Parts := Parts + [Part];
    end;
    if Length(Parts) = 0 then Exit;
    InnerName := Parts[High(Parts)];
    // Pick the closest enclosing scope as Parent. For 2-part top-level
    // procs (Unit.Proc), drop the unit so the friendly name is just
    // Proc -- mirrors MAP file convention.
    if Length(Parts) >= 3 then
      ParentName := Parts[High(Parts) - 1];
    // Special-case program / unit initialization and finalization
    // synthetic procedures: RSM keys them by the unit name, not by the
    // pseudo-method name the mangler emits. Reduce to the outermost
    // namespace component.
    if (SameText(InnerName, 'initialization') or SameText(InnerName, 'finalization'))
       and (Length(Parts) >= 2) then begin
      InnerName  := Parts[0];
      ParentName := '';
    end;
  end else begin
    P := 3;
    if not ReadLenPrefixedIdent(InnerName) then Exit;
  end;
  Result := True;
end;

procedure TTD32FileReader.HandleProcRecord(Payload: PByte; PayloadEnd: PByte;
  IsGlobal: Boolean; out NewProcName: string; out NewProcRva: UInt64;
  OwningModIndex: Integer);
const
  LINKER_NAME_OFFSET = 44;
begin
  NewProcName := '';
  NewProcRva  := 0;
  if PayloadEnd - Payload < 38 then Exit;
  var ProcLen: Cardinal := PCardinal(Payload + 12)^;
  var Offs:    Cardinal := PCardinal(Payload + 24)^;
  var Seg:     Word     := PWord(Payload + 28)^;
  var NameIdx: Cardinal := PCardinal(Payload + 36)^;
  if (Seg = 0) or (Seg > Cardinal(Length(FSegmentVAs))) then Exit;
  var Rva: UInt64 := SegOffsetToRva(Seg, Offs);
  NewProcRva := Rva;
  var Mangled := ResolveNameByIndex(NameIdx);
  var Inner, Parent: string;
  var Friendly: string;
  if DemangleItanium(Mangled, Inner, Parent) then begin
    if Parent <> '' then
      Friendly := Parent + '.' + Inner
    else
      Friendly := Inner;
    if Mangled.StartsWith('_ZZ') and (Parent <> '') then
      FInnerToParent.AddOrSetValue(AnsiLowerCase(Inner), Parent);
  end else if DemangleBorland(Mangled, Inner, Parent) then begin
    if Parent <> '' then
      Friendly := Parent + '.' + Inner
    else
      Friendly := Inner;
  end else
    Friendly := Mangled;
  if Friendly = '' then Exit;
  var R := Default(TTD32ProcRange);
  R.StartRva := Rva;
  R.EndRva   := Rva + ProcLen;
  R.Name     := Friendly;
  R.NameIdx  := NameIdx;
  if (PayloadEnd - Payload > LINKER_NAME_OFFSET) and
     (LINKER_NAME_OFFSET + 1 + Payload[LINKER_NAME_OFFSET] <= PayloadEnd - Payload) then
    R.LinkerName := Payload + LINKER_NAME_OFFSET;
  // GPROC32/LPROC32 proctype (LF_PROCEDURE type id) sits at +32: Seg(+28,u16),
  // then 2 pad bytes, then the u32 typind, then NameIdx(+36). Kept for
  // free-function arity. (Verified empirically: the u32 at +30 reads 2 bytes low.)
  if PayloadEnd - Payload >= 36 then
    R.TypeId := PCardinal(Payload + 32)^
  else
    R.TypeId := 0;
  FProcs := FProcs + [R];
  if not FNameToRva.ContainsKey(AnsiLowerCase(Friendly)) then
    FNameToRva.Add(AnsiLowerCase(Friendly), Rva);
  NewProcName := AnsiLowerCase(Friendly);
  // Per-unit attribution: keep this proc under its OWNING unit so a same-named
  // proc in another unit (which FNameToRva first-wins drops) is still findable
  // for unit-scoped resolution. Itanium demangling drops the unit on 2-part
  // names, so the owning unit comes from the SOURCE_MODULE ModIndex, not the
  // mangled string.
  if OwningModIndex >= 0 then begin
    var OwnUnit: string;
    if FModIndexUnit.TryGetValue(Word(OwningModIndex), OwnUnit) and (OwnUnit <> '') then begin
      var UKey := AnsiLowerCase(OwnUnit) + '|' + AnsiLowerCase(Friendly);
      if not FUnitProcs.ContainsKey(UKey) then
        FUnitProcs.Add(UKey, Rva);
    end;
  end;
end;

procedure TTD32FileReader.HandlePub32(Payload: PByte; PayloadEnd: PByte);
begin
  // PUB32: Offset(4) Segment(2) Reserved(2) TypeIndex(4) then inline ShortString name.
  if PayloadEnd - Payload < 12 then Exit;
  var Offs: Cardinal := PCardinal(Payload)^;
  var Seg:  Word     := PWord(Payload + 4)^;
  if (Seg = 0) or (Seg > Cardinal(Length(FSegmentVAs))) then Exit;
  var Rva: UInt64 := SegOffsetToRva(Seg, Offs);
  var NameOff := Payload + 12;
  if NameOff >= PayloadEnd then Exit;
  var L := NameOff^;
  if (L = 0) or (NameOff + 1 + L > PayloadEnd) then Exit;
  var Buf: TBytes;
  SetLength(Buf, L);
  Move((NameOff + 1)^, Buf[0], L);
  var Mangled := DecodeTD32Name(Buf);
  var Inner, Parent: string;
  var Friendly: string;
  if DemangleItanium(Mangled, Inner, Parent) then begin
    if Parent <> '' then
      Friendly := Parent + '.' + Inner
    else
      Friendly := Inner;
  end else
    // NB: do NOT strip a bare source-name length prefix here. PUB32 publics
    // share the name table with functions/methods whose clean names already
    // come from the proc records; stripping here shadowed those with the
    // PUB32 entry and broke free-function / method resolution (Now, DoWork,
    // interface Name). Bare-name stripping is only needed for data globals
    // (HandleGData32).
    Friendly := Mangled;
  if (Friendly <> '') and not FNameToRva.ContainsKey(AnsiLowerCase(Friendly)) then
    FNameToRva.Add(AnsiLowerCase(Friendly), Rva);
end;

// The dotted path a link name spells: `_ZN3Vcl5Forms11ApplicationE` and
// `@Vcl@Forms@Application` are both `Vcl.Forms.Application`. '' for a name
// with anything else in it (template arguments, a signature).
function LinkNamePath(const Mangled: string): string;

  function ItaniumPath(const Body: string): string;
  begin
    Result := '';
    var Pos := 0;
    while (Pos < Body.Length) and (Body.Chars[Pos] <> 'E') do begin
      var PartLength := 0;
      while (Pos < Body.Length) and CharInSet(Body.Chars[Pos], ['0'..'9']) and (PartLength < Body.Length) do begin
        PartLength := PartLength * 10 + Ord(Body.Chars[Pos]) - Ord('0');
        Inc(Pos);
      end;
      if (PartLength = 0) or (Pos + PartLength > Body.Length) then
        Exit('');
      Result := Result + '.' + Body.Substring(Pos, PartLength);
      Inc(Pos, PartLength);
    end;
    Result := Result.Substring(1);
  end;

begin
  if Mangled.StartsWith('_ZN') then
    Exit(ItaniumPath(Mangled.Substring(3)));
  if not Mangled.StartsWith('@') or (Mangled.IndexOfAny(['$', '%']) >= 0) then
    Exit('');
  Result := Mangled.Substring(1).Replace('@', '.');
end;

procedure TTD32FileReader.NoteUnitGlobal(const Mangled: string; const Global: TGlobalSymbol);
begin
  var Path := LinkNamePath(Mangled);
  var NameAt := Path.LastIndexOf('.');
  if NameAt <= 0 then
    Exit;
  var Entry: TUnitGlobal;
  Entry.UnitName := Path.Substring(0, NameAt);
  Entry.Name     := Path.Substring(NameAt + 1);
  Entry.RVA      := Global.RVA;
  Entry.TypeHint := Global.TypeHint;
  FGlobalUnits.AddOrSetValue(AnsiLowerCase(Entry.UnitName), True);
  var Key := AnsiLowerCase(Entry.Name);
  var Known: TArray<TUnitGlobal>;
  if not FGlobalsByName.TryGetValue(Key, Known) then
    Known := nil;
  for var Other in Known do
    if Other.RVA = Entry.RVA then
      Exit;
  FGlobalsByName.AddOrSetValue(Key, Known + [Entry]);
end;

function TTD32FileReader.GlobalsNamed(const Name: string): TArray<TUnitGlobal>;
begin
  if not FGlobalsByName.TryGetValue(AnsiLowerCase(Name), Result) then
    Result := nil;
end;

function TTD32FileReader.HasUnit(const UnitName: string): Boolean;
begin
  if FGlobalUnits.ContainsKey(AnsiLowerCase(UnitName)) then
    Exit(True);
  for var Known in FModIndexUnit.Values do
    if SameText(Known, UnitName) then
      Exit(True);
  Result := False;
end;

procedure TTD32FileReader.HandleGData32(Payload: PByte; PayloadEnd: PByte;
  OwningModIndex: Integer);
begin
  // Athens 36 GDATA32 payload (after Size+Kind): 20 bytes.
  //   Offset    : DWORD  (segment-relative)
  //   Segment   : Word   (1-based PE section)
  //   Reserved1 : Word
  //   TypeIndex : DWORD  (RSM type table index)
  //   NameIndex : DWORD  (NAMES section index)
  //   Reserved2 : DWORD
  if PayloadEnd - Payload < 20 then Exit;
  var Offs:    Cardinal := PCardinal(Payload)^;
  var Seg:     Word     := PWord(Payload + 4)^;
  var TypeIdx: Cardinal := PCardinal(Payload + 8)^;
  var NameIdx: Cardinal := PCardinal(Payload + 12)^;
  if (Seg = 0) or (Seg > Cardinal(Length(FSegmentVAs))) then Exit;
  var Rva: UInt64 := SegOffsetToRva(Seg, Offs);
  var Mangled := ResolveNameByIndex(NameIdx);
  var Inner, Parent: string;
  var Friendly: string;
  // Itanium (dcc64) THEN Borland (dcc32), mirroring HandleProcRecord. The
  // Borland branch was missing here, and that is why no unit-level global
  // resolved on a 32-bit target: TD32 stores the symbol mangled, and the two
  // compilers mangle differently --
  //   dcc64  _ZN14Testtargetcore8GCounterE
  //   dcc32  @Testtargetcore@GCounter
  // Only the first was decoded, so on Win32 `GCounter` was indexed under its
  // raw mangled name and a watch on `GCounter` answered "<not found>" while the
  // identical target built for Win64 answered correctly. The DAP suite runs
  // against the 64-bit target only, which is why it never showed.
  if DemangleItanium(Mangled, Inner, Parent) then begin
    if Parent <> '' then
      Friendly := Parent + '.' + Inner
    else
      Friendly := Inner;
  end else if DemangleBorland(Mangled, Inner, Parent) then begin
    if Parent <> '' then
      Friendly := Parent + '.' + Inner
    else
      Friendly := Inner;
  end else
    Friendly := StripBareSourceName(Mangled);
  if Friendly = '' then Exit;
  var G: TGlobalSymbol;
  G.Name     := Friendly;
  G.RVA      := Rva;
  G.TypeId   := Integer(TypeIdx);
  G.TypeHint := GetTypeName(TypeIdx);
  // An older compiler writes the bare name: the unit is the module's.
  var ModuleUnit: string;
  if (LinkNamePath(Mangled) = '') and (OwningModIndex >= 0) and (Mangled = Friendly) and
     FModIndexUnit.TryGetValue(Word(OwningModIndex), ModuleUnit) and (ModuleUnit <> '') then
    NoteUnitGlobal('@' + ModuleUnit + '@' + Mangled, G)
  else
    NoteUnitGlobal(Mangled, G);
  var Key := AnsiLowerCase(Friendly);

  // Unit-scoped attribution (from ALIGN_SYMBOLS, which carry a ModIndex). Must
  // run BEFORE the flat-index dedup Exit below: a same-named global in a second
  // unit hits that Exit (Key already present) and would otherwise never reach
  // the per-unit index. The demangler drops the unit on 2-part names, so the
  // owning unit comes from ModIndex -> FModIndexUnit.
  if OwningModIndex >= 0 then begin
    var OwnUnit: string;
    if FModIndexUnit.TryGetValue(Word(OwningModIndex), OwnUnit) and (OwnUnit <> '') then begin
      var UKey := AnsiLowerCase(OwnUnit) + '|' + Key;
      if not FUnitGlobals.ContainsKey(UKey) then
        FUnitGlobals.Add(UKey, G);
      var PrevUnit: string;
      if FGlobalFirstUnit.TryGetValue(Key, PrevUnit) then begin
        if not SameText(PrevUnit, OwnUnit) then
          FCollidingGlobals.AddOrSetValue(Key, True);
      end
      else
        FGlobalFirstUnit.Add(Key, OwnUnit);
    end;
  end;

  if FGlobalByName.ContainsKey(Key) then Exit;
  FGlobals := FGlobals + [G];
  FGlobalByName.Add(Key, High(FGlobals));
  // Also expose under the function-name table so EvaluateGlobalName can find
  // it via NameToRva (the global symbol's address is looked up the same way
  // a public function's RVA is).
  if not FNameToRva.ContainsKey(Key) then
    FNameToRva.Add(Key, Rva);
end;

function TTD32FileReader.AddLocalToStore(const L: TLocalSymbol;
  NameIdx: Cardinal): Integer;
// The stored symbol keeps NEITHER its name nor its type name: the name index
// goes in a parallel array and the type id is already on the record, and
// CollectChain builds both when a caller actually asks for the routine.
//
// A binary holds a million of these and a session reads the symbols of a few
// dozen routines. Materialising every name and running GetTypeName on every
// type id at load time cost 124 MB and a large share of the load on the 530 MB
// image (DiagMemoryReport), to answer questions nobody asks.
begin
  if FLocalsCount = Length(FLocalsStore) then begin
    var NewCapacity := Length(FLocalsStore) * 2;
    if NewCapacity < 1024 then
      NewCapacity := 1024;
    SetLength(FLocalsStore, NewCapacity);
    SetLength(FLocalNextByName, NewCapacity);
    SetLength(FLocalNextByRva, NewCapacity);
    SetLength(FLocalNameIdx, NewCapacity);
  end;
  Result := FLocalsCount;
  FLocalsStore[Result]     := L;
  FLocalsStore[Result].Name     := '';   // rebuilt by CollectChain
  FLocalsStore[Result].TypeHint := '';   // ditto
  FLocalNameIdx[Result]    := NameIdx;
  FLocalNextByName[Result] := -1;
  FLocalNextByRva[Result]  := -1;
  Inc(FLocalsCount);
end;

procedure TTD32FileReader.LinkLocalToChain<TKey>(
  Chains: TDictionary<TKey, TTD32LocalChain>; const Key: TKey;
  var NextLink: TArray<Integer>; Index: Integer);
begin
  var Chain: TTD32LocalChain;
  if Chains.TryGetValue(Key, Chain) then
    NextLink[Chain.Tail] := Index
  else
    Chain.Head := Index;
  Chain.Tail := Index;
  Chains.AddOrSetValue(Key, Chain);
end;

function TTD32FileReader.CollectChain(Head: Integer;
  const NextLink: TArray<Integer>): TArray<TLocalSymbol>;
// Materialises one routine's symbols: the stored records carry ids, and the
// name and type name are built here, into the RESULT.
//
// Nothing is written back. That is the whole discipline: this runs on whatever
// thread asked for the routine, on a reader shared without a lock, so a memo
// cache here would be the exact defect the NAMES section comment records.
// Concurrent_LocalsAndTypes_AgreeWithSingleThreaded exists to catch it.
begin
  var Count := 0;
  var Idx := Head;
  while Idx >= 0 do begin
    Inc(Count);
    Idx := NextLink[Idx];
  end;
  SetLength(Result, Count);
  Idx := Head;
  for var I := 0 to Count - 1 do begin
    Result[I]          := FLocalsStore[Idx];
    Result[I].Name     := ResolveNameByIndex(FLocalNameIdx[Idx]);
    Result[I].TypeHint := GetTypeName(Cardinal(Result[I].TypeId));
    Idx := NextLink[Idx];
  end;
end;

procedure TTD32FileReader.AppendLocalToScope(const L: TLocalSymbol; NameIdx: Cardinal;
  const ScopeName: string; ScopeRva: UInt64);
begin
  // Maintain both indexes: by-name (what the legacy lookup path uses) and the
  // RVA-keyed one that the adapter uses to disambiguate same-named procs across
  // units. Both accumulate, in parse order.
  if (ScopeName = '') and (ScopeRva = 0) then Exit;
  var Index := AddLocalToStore(L, NameIdx);
  if ScopeName <> '' then
    LinkLocalToChain<string>(FProcLocalChains, ScopeName, FLocalNextByName, Index);
  if ScopeRva <> 0 then
    LinkLocalToChain<UInt64>(FRvaLocalChains, ScopeRva, FLocalNextByRva, Index);
end;

procedure TTD32FileReader.HandleBpRel32(Payload: PByte; PayloadEnd: PByte;
  const ScopeName: string; ScopeRva: UInt64;
  BlockStartRva, BlockEndRva: UInt64);
begin
  // Athens 36 BPREL32 payload (after Size+Kind): 16 bytes.
  //   Offset    : Int32  (signed RBP-relative; negative = local, positive = param)
  //   TypeIndex : DWORD
  //   NameIndex : DWORD
  //   Reserved  : DWORD
  if (ScopeName = '') or (PayloadEnd - Payload < 16) then Exit;
  var Offs: Integer  := PInteger(Payload)^;
  var Typ:  Cardinal := PCardinal(Payload + 4)^;
  var Nm:   Cardinal := PCardinal(Payload + 8)^;
  // Emptiness is checked without building the name: CollectChain builds it.
  if not HasNameAt(Nm) then Exit;
  var L := Default(TLocalSymbol);
  L.RbpOffset := Offs;
  L.TypeId    := Integer(Typ);
  // TD32 does not distinguish var-parameter (lkVarParam) from value
  // parameters; treat everything as lkLocal. Positive offsets are
  // parameter slots, negative offsets are locals -- caller distinguishes.
  L.Kind            := lkLocal;
  // Parameter or body local is NOT decided here: the record does not say, and
  // the offset's sign cannot be made to say it either. Measured on TWidget.Sum5
  // (DevTools\LocalsLookupProbe): on x64 the parameters sit at +16..+56 and the
  // result at -4, but on x86 the register-passed ones are spilled to -4, -8,
  // -12, among body locals, while only the stack-passed tail is positive. A
  // sign test would be right on one target and confidently wrong on the other.
  //
  // What IS reliable on both is ORDER -- the routine's symbols arrive in
  // declaration order, Self first where there is one -- so the classification
  // is made in MarkParametersByDeclaredCount, against the parameter count in
  // the routine's own type record.
  // TypeHint is NOT resolved here. GetTypeName on every symbol in the binary
  // is a large share of the load, and the answer is a string per symbol that a
  // session mostly never reads; CollectChain builds it for the routines that
  // are actually asked for.
  //
  // These two stay, and the difference is the point: they are single BYTES, and
  // they answer type questions the name alone cannot -- TD32 spells a dynamic
  // array and a pointer to its element identically (`^Integer`), and only the
  // graph, pointer to an array descriptor, separates them. Cheap to store,
  // impossible to reconstruct later from what is stored.
  L.PointeeKind     := PointeeKindById(Typ);
  L.TypeKind        := TypeKindById(Typ);
  // TD32 BPREL32 offsets in Delphi follow the same RSM-encoded
  // convention (offset relative to the per-direction base, NOT
  // literal RBP). Setting UseDirectOffset=False lets the adapter's
  // base-adjustment path produce the correct slot address; setting it
  // to True (treating Offs as RBP-relative literal) reads the wrong
  // bytes on procs with non-trivial prologs.
  L.UseDirectOffset := False;
  L.BlockStartRva   := BlockStartRva;
  L.BlockEndRva     := BlockEndRva;
  AppendLocalToScope(L, Nm, ScopeName, ScopeRva);
end;

procedure TTD32FileReader.HandleRegister(Payload, PayloadEnd: PByte;
  const ScopeName: string; ScopeRva: UInt64;
  BlockStartRva, BlockEndRva: UInt64);
begin
  // Athens 36 S_REGISTER payload (after Size+Kind): 16 bytes.
  //   TypeIndex : DWORD  (RSM type table index)
  //   RegId     : Word   (CV register code -- Microsoft AMD64 numbering
  //                       in practice; observed values: $03, $14, $12...)
  //   NameIndex : DWORD  (NAMES section index)
  //   Reserved  : 6 bytes
  // The variable lives in a CPU register at this program point. We
  // record the slot with RegId>0 so the variables view can surface
  // it (runtime value extraction via the per-thread context register
  // table is a separate milestone).
  if (ScopeName = '') or (PayloadEnd - Payload < 16) then Exit;
  var Typ:   Cardinal := PCardinal(Payload + 0)^;
  var RegId: Word     := PWord(Payload + 4)^;
  var Nm:    Cardinal := PCardinal(Payload + 6)^;
  if not HasNameAt(Nm) then Exit;   // name built by CollectChain
  var L := Default(TLocalSymbol);
  L.RbpOffset       := 0;
  L.TypeId          := Integer(Typ);
  L.Kind            := lkLocal;
  // Type name deferred to CollectChain, as in HandleBpRel32.
  L.PointeeKind     := PointeeKindById(Typ);   // see HandleBpRel32
  L.TypeKind        := TypeKindById(Typ);
  L.UseDirectOffset := False;
  L.RegId           := RegId;
  L.BlockStartRva   := BlockStartRva;
  L.BlockEndRva     := BlockEndRva;
  AppendLocalToScope(L, Nm, ScopeName, ScopeRva);
end;

procedure TTD32FileReader.ParseSymbolStream(SubsecBase, Base, Stop: PByte;
  IncludeGData: Boolean; OwningModIndex: Integer);
type
  // One proc record's position and its `pParent` back-pointer, kept so the
  // nesting can be resolved once the whole subsection has been seen -- a parent
  // may appear AFTER its child in the stream.
  TProcLink = record
    OffFromSubsec: Cardinal;
    PParent:       Cardinal;
    Rva:           UInt64;
    Name:          string;
  end;
var
  ProcLinks:     TArray<TProcLink>;
  ScopeStack:    TArray<string>;
  ScopeRvaStack: TArray<UInt64>;
  // Parallel to ScopeStack: the lexical-block code range for each scope level.
  // A proc level carries 0/0 (function-wide); a BLOCK32 level carries the
  // block's [start,end) RVA so locals inside it can be scope-filtered by PC.
  ScopeBlkStart: TArray<UInt64>;
  ScopeBlkEnd:   TArray<UInt64>;
begin
  var Cur := Base;
  while Cur + 4 <= Stop do begin
    var RecSize: Word := PWord(Cur)^;
    var Kind:    Word := PWord(Cur + 2)^;
    if (RecSize < 2) or (Cur + 2 + Int64(RecSize) > Stop) then Break;
    var Payload    := Cur + 4;
    var PayloadEnd := Cur + 2 + Int64(RecSize);
    case Kind of
      $0204, $0205: begin
        var Nm:  string;
        var ProcRva: UInt64;
        HandleProcRecord(Payload, PayloadEnd, Kind = $0205, Nm, ProcRva, OwningModIndex);
        // CodeView's `pParent` back-pointer, at payload+0. It is the ONLY place
        // dcc32 records that a procedure is nested: the 32-bit stream emits
        // every proc at top level (so the scope stack above never nests), and
        // the MAP carries a flat `Unit.Inner` with nothing to correlate.
        // Measured with DevTools\Td32ProcNesting: 196 of 208 nested procs
        // resolve, and the offset is from the SUBSECTION BASE -- 196/196 that
        // way against 0/196 measured from the first record, which starts at +4
        // or +32 depending on the subsection kind.
        if (Nm <> '') and (PayloadEnd - Payload >= 4) then begin
          var Link: TProcLink;
          Link.OffFromSubsec := Cardinal(Cur - SubsecBase);
          Link.PParent       := PCardinal(Payload)^;
          Link.Rva           := ProcRva;
          Link.Name          := Nm;
          ProcLinks := ProcLinks + [Link];
        end;
        ScopeStack    := ScopeStack    + [Nm];
        ScopeRvaStack := ScopeRvaStack + [ProcRva];
        ScopeBlkStart := ScopeBlkStart + [0];   // proc level: function-wide scope
        ScopeBlkEnd   := ScopeBlkEnd   + [0];
      end;
      $0207: begin                                            // BLOCK32: lexical sub-scope
        // A lexical block belongs to its enclosing procedure. INHERIT the
        // parent scope name/RVA so locals declared inside it are attributed to
        // the containing function -- not dropped. Delphi wraps every inline
        // `var x := ...` in such a block, so without this all inline-var locals
        // in named functions/methods are invisible (SampleApp IsNull's `vtype`).
        if Length(ScopeStack) > 0 then begin
          ScopeStack    := ScopeStack    + [ScopeStack[High(ScopeStack)]];
          ScopeRvaStack := ScopeRvaStack + [ScopeRvaStack[High(ScopeRvaStack)]];
        end else begin
          ScopeStack    := ScopeStack    + [''];
          ScopeRvaStack := ScopeRvaStack + [0];
        end;
        // Athens S_BLOCK32 payload (after Size+Kind): pParent(4) pEnd(4)
        // length(4)@8 offset(4)@12 segment(2)@16. The block's code range lets
        // the adapter resolve same-named inline vars in sibling/nested blocks
        // by the current PC (lexical shadowing).
        var BlkStart: UInt64 := 0;
        var BlkEnd:   UInt64 := 0;
        if PayloadEnd - Payload >= 18 then begin
          var BlkLen: Cardinal := PCardinal(Payload + 8)^;
          var BlkOff: Cardinal := PCardinal(Payload + 12)^;
          var BlkSeg: Word     := PWord(Payload + 16)^;
          if (BlkSeg >= 1) and (BlkSeg <= Cardinal(Length(FSegmentVAs))) then begin
            BlkStart := SegOffsetToRva(BlkSeg, BlkOff);
            BlkEnd   := BlkStart + BlkLen;
          end;
        end;
        ScopeBlkStart := ScopeBlkStart + [BlkStart];
        ScopeBlkEnd   := ScopeBlkEnd   + [BlkEnd];
      end;
      $0006:                                                  // END: pop
        if Length(ScopeStack) > 0 then begin
          SetLength(ScopeStack,    Length(ScopeStack)    - 1);
          SetLength(ScopeRvaStack, Length(ScopeRvaStack) - 1);
          SetLength(ScopeBlkStart, Length(ScopeBlkStart) - 1);
          SetLength(ScopeBlkEnd,   Length(ScopeBlkEnd)   - 1);
        end;
      $0203: HandlePub32(Payload, PayloadEnd);
      // $0202 GDATA32 = global data; $0201 LDATA32 = unit/program-level static
      // data. Both share the DATASYM32 payload, and Delphi emits program/unit
      // `var` globals (TheStuff, GSink, ...) as LDATA32 -- so treat them the same
      // to expose user globals (RSM was the only source for these before).
      $0202, $0201: if IncludeGData then HandleGData32(Payload, PayloadEnd, OwningModIndex);
      $0200: if Length(ScopeStack) > 0 then
               HandleBpRel32(Payload, PayloadEnd,
                 ScopeStack[High(ScopeStack)], ScopeRvaStack[High(ScopeRvaStack)],
                 ScopeBlkStart[High(ScopeBlkStart)], ScopeBlkEnd[High(ScopeBlkEnd)]);
      $0002: if Length(ScopeStack) > 0 then
               HandleRegister(Payload, PayloadEnd,
                 ScopeStack[High(ScopeStack)], ScopeRvaStack[High(ScopeRvaStack)],
                 ScopeBlkStart[High(ScopeBlkStart)], ScopeBlkEnd[High(ScopeBlkEnd)]);
      // Recognised-but-unhandled symbol kinds. The outer loop advances by
      // RecSize regardless, so listing them here is mostly documentation
      // -- but it stops future refactors from accidentally trying to
      // treat them as unknown:
      //   $0001 S_COMPILE  (compile flags, 17/binary in TestTarget)
      //   $0002 S_REGISTER (register-allocated local; decoding deferred
      //                     -- runtime value would need a register read
      //                     instead of a memory read, see KNOWN_UNKNOWNS)
      //   $0004 S_UDT      (user-defined type alias)
      //   $0005 S_SSEARCH  (compilation-unit start search marker)
      //   $0020          Borland extension (630 in TestTarget)
      //   $0024..$0026    Borland extensions (~17 each)
      //   $0027          Borland extension (9207 in TestTarget; common
      //                  per-symbol annotation, possibly an extended LDATA)
      //   $0206 S_THUNK32  (thunks)
      //   $0230          Borland extension (103 in TestTarget)
      $0001, $0004, $0005, $0020, $0024..$0027,
      $0206, $0230:
        ; // recognised, parser advances by RecSize
    end;
    Inc(Cur, 2 + Int64(RecSize));
  end;

  // Resolve the `pParent` back-pointers now that every record in the
  // subsection has a known offset -- a parent can appear after its child.
  for var I := 0 to High(ProcLinks) do begin
    if ProcLinks[I].PParent = 0 then
      Continue;
    for var J := 0 to High(ProcLinks) do begin
      if ProcLinks[J].OffFromSubsec <> ProcLinks[I].PParent then
        Continue;
      if ProcLinks[J].Rva = ProcLinks[I].Rva then
        Break;   // a record pointing at itself says nothing
      FRvaToParentName.AddOrSetValue(ProcLinks[I].Rva, ProcLinks[J].Name);
      FRvaToParentRva.AddOrSetValue(ProcLinks[I].Rva, ProcLinks[J].Rva);
      // The by-name map is a fallback for callers without an RVA. It collides
      // when two units declare a nested proc with the same short name, which is
      // exactly why the RVA-keyed maps above exist and are preferred.
      if not FInnerToParent.ContainsKey(AnsiLowerCase(ProcLinks[I].Name)) then
        FInnerToParent.Add(AnsiLowerCase(ProcLinks[I].Name), ProcLinks[J].Name);
      Break;
    end;
  end;
end;

procedure TTD32FileReader.ParseAlignSymbols(const Entry: TTD32DirectoryEntry);
begin
  var Base := FTd32Base + Entry.Offset;
  if (Base < FDebugBase) or (Base + Entry.Size > FDebugEnd) then Exit;
  if Entry.Size < 4 then Exit;
  // Skip 4-byte signature. ALIGN_SYMBOLS belong to a module -> pass the ModIndex
  // so GDATA32/LDATA32 globals get attributed to their owning unit.
  ParseSymbolStream(Base, Base + 4, Base + Entry.Size, True, Entry.ModIndex);
end;

procedure TTD32FileReader.ParseGlobalSymbols(const Entry: TTD32DirectoryEntry);
begin
  var Base := FTd32Base + Entry.Offset;
  if (Base < FDebugBase) or (Base + Entry.Size > FDebugEnd) then Exit;
  // GLOBAL_SYMBOLS has a 32-byte header (Borland TD32 variant -- larger
  // than the Microsoft sstGlobalSym SymHash header). Records start after.
  if Entry.Size <= 32 then Exit;
  ParseSymbolStream(Base, Base + 32, Base + Entry.Size, True);
end;

procedure TTD32FileReader.ParseAllAlignSymbols;
begin
  for var I := 0 to Integer(FDirCount) - 1 do begin
    RaiseIfCancelled;
    var E: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(I, E) then Continue;
    case E.SubType of
      SST_ALIGN_SYMBOLS:  ParseAlignSymbols(E);
      SST_GLOBAL_SYMBOLS: ParseGlobalSymbols(E);
    end;
  end;
  // Give back the doubling slack (up to half the store). This is the only
  // producer of locals, so nothing appends after it in practice -- and if
  // something ever did, AddLocalToStore simply grows again.
  SetLength(FLocalsStore,     FLocalsCount);
  SetLength(FLocalNextByName, FLocalsCount);
  SetLength(FLocalNextByRva,  FLocalsCount);
end;

procedure TTD32FileReader.SortAndIndexProcs;
begin
  TArray.Sort<TTD32ProcRange>(FProcs,
    TComparer<TTD32ProcRange>.Construct(
      function(const A, B: TTD32ProcRange): Integer
      begin
        if A.StartRva < B.StartRva then Result := -1
        else if A.StartRva > B.StartRva then Result := 1
        else Result := 0;
      end));
end;

function TTD32FileReader.FindProcIndex(Rva: UInt64): Integer;
var
  Lo, Hi, Mid: Integer;
begin
  Result := -1;
  if Length(FProcs) = 0 then Exit;
  Lo := 0;
  Hi := High(FProcs);
  while Lo <= Hi do begin
    Mid := (Lo + Hi) div 2;
    if FProcs[Mid].StartRva <= Rva then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  if Hi < 0 then Exit;
  if (Rva >= FProcs[Hi].StartRva) and (Rva < FProcs[Hi].EndRva) then
    Result := Hi;
end;

procedure TTD32FileReader.LoadFromFile(const ExePath: string;
  OutputRvaShift: UInt64 = 0);
begin
  if FLoaded then Exit;
  FExePath := ExePath;
  FOutputRvaShift := OutputRvaShift;
  OpenMappedFile(ExePath);
  try
    ParseMappedDebugInfo;
  except
    // A failed load must not keep the file mapped. The reader is then never
    // registered as a provider, so nothing else would ever release it: on an
    // exe with no TD32 (a MAP-only build) the mapping outlived the session and
    // locked the .exe against a rebuild until the whole process exited.
    CloseMappedFile;
    raise;
  end;
end;

procedure TTD32FileReader.ParseMappedDebugInfo;
begin
  // The section walk always runs: besides finding an embedded `.debug`, it is
  // what builds the segment -> RVA tables and the image base. Only when no such
  // section exists do we fall back to the trailer at the end of the file, which
  // finds a blob appended past the image with nothing describing it.
  if not FindDebugSection then
    if not FindAppendedDebugBlob then
      raise Exception.Create('No .debug section and no appended CodeView blob in ' + FExePath);
  if not FindTD32Header then
    raise Exception.Create('No TD32 signature in ' + FExePath);
  if not ReadDirectory then
    raise Exception.Create('Invalid TD32 directory');
  // Each phase is timed into FPhaseMs. Diagnostic only -- one clock read per
  // phase against a multi-second load -- but "which part of the load is
  // expensive" is otherwise a guess, and it is the question that decides
  // whether a table is worth restructuring.
  var Clock := TStopwatch.StartNew;
  LocateNamesSection;
  NotePhase('names section', Clock);
  ParseAllTypeTables;     // build FTypes / FTypeIdToRecord / FNameToTypeIdx first;
                          // ParseAllAlignSymbols then back-fills TypeHint on
                          // globals and locals using the populated tables.
  NotePhase('type tables', Clock);
  ParseAllSourceModules;
  NotePhase('source modules', Clock);
  ParseAllAlignSymbols;
  NotePhase('align symbols', Clock);
  ParseImportTable;       // adds external DLL imports (kernel32.GetTickCount64
                          // etc.) to FNameToRva so the adapter can resolve
                          // them without falling back to the MAP file.
  NotePhase('import table', Clock);
  SortAndIndexProcs;
  NotePhase('sort procs', Clock);
  RaiseIfCancelled;
  RebuildSortedRvas;
  NotePhase('freeze line tables', Clock);
  FLoaded := True;
end;

function TTD32FileReader.OpenTdsMapping(const TdsPath: string): Int64;
begin
  FTdsFileHandle := CreateFileW(PChar(TdsPath), GENERIC_READ, FILE_SHARE_READ, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if FTdsFileHandle = INVALID_HANDLE_VALUE then
    raise Exception.CreateFmt('Cannot open %s', [TdsPath]);
  var Hi: DWORD := 0;
  var Lo: DWORD := GetFileSize(FTdsFileHandle, @Hi);
  Result := (Int64(Hi) shl 32) or Lo;
  FTdsMappingHandle := CreateFileMapping(FTdsFileHandle, nil, PAGE_READONLY, 0, 0, nil);
  if FTdsMappingHandle = 0 then
    raise Exception.Create('CreateFileMapping (.tds) failed');
  FTdsBase := MapViewOfFile(FTdsMappingHandle, FILE_MAP_READ, 0, 0, 0);
  if FTdsBase = nil then
    raise Exception.Create('MapViewOfFile (.tds) failed');
end;

procedure TTD32FileReader.LoadFromTdsFile(const TdsPath, ExePath: string;
  OutputRvaShift: UInt64 = 0);
begin
  if FLoaded then Exit;
  FExePath := ExePath;
  FOutputRvaShift := OutputRvaShift;
  // The companion binary supplies the PE section table (segment -> RVA) and the
  // import directory; FindDebugSection builds FSegmentVAs / FSecRva* from it. A
  // -VT binary has NO embedded `.debug`, so its result is ignored -- the CodeView
  // blob comes from the `.tds` mapped below.
  OpenMappedFile(ExePath);
  try
    ParseTdsDebugInfo(TdsPath);
  except
    // As in LoadFromFile: a failed load must not keep either file mapped.
    CloseMappedFile;
    raise;
  end;
end;

procedure TTD32FileReader.ParseTdsDebugInfo(const TdsPath: string);
begin
  FindDebugSection;
  // External `.tds` CodeView offsets are stored relative to (segment - ImageBase)
  // (empirically verified: they are ImageBase lower than the embedded `.debug`
  // convention). Every CV address is computed as `offset + FSegmentVAs[seg]`, so
  // folding ImageBase into the segment VAs corrects lines, proc RVAs and globals
  // uniformly. FSecRvaStart/End/FileOff are left as true RVAs -- RvaToFilePtr uses
  // them to read the companion exe's import table.
  for var I := 0 to High(FSegmentVAs) do
    FSegmentVAs[I] := FSegmentVAs[I] + FImageBase;
  var TdsSize := OpenTdsMapping(TdsPath);
  // Point the CodeView cursor at the `.tds` blob (FB09 at offset 0). The blob spans
  // the whole file; FindTD32Header's linear scan anchors on the leading signature.
  FDebugBase    := FTdsBase;
  FDebugEnd     := FTdsBase + TdsSize;
  FDebugRawSize := Cardinal(TdsSize);
  FDebugRawOff  := 0;
  if not FindTD32Header then
    raise Exception.Create('No TD32 signature in ' + TdsPath);
  if not ReadDirectory then
    raise Exception.Create('Invalid TD32 directory in ' + TdsPath);
  LocateNamesSection;
  ParseAllTypeTables;
  ParseAllSourceModules;
  ParseAllAlignSymbols;
  ParseImportTable;       // reads the companion exe's import directory via FBase
  SortAndIndexProcs;
  RebuildSortedRvas;
  FLoaded := True;
end;

function TTD32FileReader.RvaToFunctionName(Rva: UInt64; out Name: string): Boolean;
begin
  Result := False;
  Name := '';
  var Idx := FindProcIndex(Rva);
  if Idx < 0 then Exit;
  Name := FProcs[Idx].Name;
  Result := Name <> '';
end;

function TTD32FileReader.RvaToFunctionStart(Rva: UInt64;
  out FuncRva: UInt64): Boolean;
begin
  Result := False;
  FuncRva := 0;
  var Idx := FindProcIndex(Rva);
  if Idx < 0 then Exit;
  FuncRva := FProcs[Idx].StartRva;
  Result := True;
end;

function TTD32FileReader.NameToRva(const Name: string; out Rva: UInt64): Boolean;

  function Normalize(const S: string): string;
  begin
    // Delphi mangler emits RTL helper names like `@UStrAsg` as `_UStrAsg`
    // (the `@` is not a valid C identifier character). Normalize both
    // directions so the caller can use either spelling.
    Result := AnsiLowerCase(S).Replace('@', '_');
  end;

begin
  // Exact match first.
  Result := FNameToRva.TryGetValue(Normalize(Name), Rva);
  if Result then Exit;
  // Suffix match: callers commonly pass unqualified names (`Now`) while
  // the TD32 entry carries a unit prefix (`sysutils.now`). Only triggered
  // when the caller's name is itself unqualified, so already-qualified
  // requests don't pick up a fuzzy match.
  if Name.Contains('.') then Exit;
  var Needle := '.' + Normalize(Name);
  for var KV in FNameToRva do
    if KV.Key.EndsWith(Needle) then begin
      Rva := KV.Value;
      Exit(True);
    end;
end;

function TTD32FileReader.GetEnclosingProcedure(const Inner: string;
  out Parent: string): Boolean;
begin
  Result := FInnerToParent.TryGetValue(AnsiLowerCase(Inner), Parent);
end;

// Both answer from CodeView's `pParent` back-pointer, resolved during the
// symbol-stream parse.
//
// These used to return False unconditionally, under a comment saying TD32 knows
// nesting by short name only and that RVA-keyed lookups belong to whoever parses
// `_ZZ` mangled symbols. That was wrong, and it mattered: `_ZZ` is a dcc64
// spelling, so on a 32-bit target NOTHING knew that `Inner` is nested inside
// `ComputeNested`, and the whole enclosing scope was missing from the locals of
// every nested procedure.
function TTD32FileReader.GetEnclosingProcedureByRva(InnerRva: UInt64;
  out Parent: string): Boolean;
begin
  Parent := '';
  var ParentRva: UInt64;
  if not FRvaToParentRva.TryGetValue(InnerRva, ParentRva) then
    Exit(False);
  // Name resolved through the normal lookup rather than from the proc record's
  // own spelling: that keeps ONE source for how a routine is named, and the
  // record's spelling is not it. Taking the record's name directly made the
  // locals prefix read `computenested.Ext1` where every other path says
  // `ComputeNested.Ext1` -- on x64 too, since this provider now answers first.
  Result := RvaToFunctionName(ParentRva, Parent);
  if not Result then
    Result := FRvaToParentName.TryGetValue(InnerRva, Parent);
end;

function TTD32FileReader.GetEnclosingProcedureRvaByRva(InnerRva: UInt64;
  out ParentRva: UInt64): Boolean;
begin
  ParentRva := 0;
  Result := FRvaToParentRva.TryGetValue(InnerRva, ParentRva);
end;

function TTD32FileReader.GetGlobals: TArray<TGlobalSymbol>;
begin
  Result := FGlobals;
end;

function TTD32FileReader.FindGlobal(const Name: string;
  out Global: TGlobalSymbol): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  if not FGlobalByName.TryGetValue(AnsiLowerCase(Name), Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FGlobals)) then Exit;
  Global := FGlobals[Idx];
  Result := True;
end;

function TTD32FileReader.GlobalNameCollidesAcrossUnits(const Name: string): Boolean;
begin
  Result := (Name <> '') and FCollidingGlobals.ContainsKey(AnsiLowerCase(Name));
end;

function TTD32FileReader.FindGlobalInUnit(const Name, UnitHint: string;
  out Global: TGlobalSymbol): Boolean;
begin
  Result := False;
  Global := Default(TGlobalSymbol);
  if (Name = '') or (UnitHint = '') then Exit;
  // Key = lcase(unit)+'|'+lcase(name). UnitHint is the frame's source-unit
  // basename (from RvaToSourceLine); FUnitGlobals keys on the SOURCE_MODULE unit
  // basename -- the two match (same source file), so a plain lowercase compare
  // is enough.
  Result := FUnitGlobals.TryGetValue(
    AnsiLowerCase(UnitHint) + '|' + AnsiLowerCase(Name), Global);
end;

function TTD32FileReader.FindFuncRvaInUnit(const Name, UnitHint: string;
  out Rva: UInt64): Boolean;
begin
  Rva := 0;
  if (Name = '') or (UnitHint = '') then Exit(False);
  Result := FUnitProcs.TryGetValue(
    AnsiLowerCase(UnitHint) + '|' + AnsiLowerCase(Name), Rva);
end;

function TTD32FileReader.AllKnownProcNames: TArray<string>;
begin
  SetLength(Result, FNameToRva.Count);
  var I := 0;
  for var KV in FNameToRva do begin
    Result[I] := KV.Key;
    Inc(I);
  end;
end;

procedure TTD32FileReader.NotePhase(const Name: string; var Clock: TStopwatch);
begin
  FPhaseMs := FPhaseMs + [Format('  %-22s %8.1f ms', [Name, Clock.Elapsed.TotalMilliseconds])];
  Clock := TStopwatch.StartNew;
end;

function TTD32FileReader.DiagLoadPhases: TArray<string>;
begin
  Result := FPhaseMs;
end;

function TTD32FileReader.DiagMemoryReport: TArray<string>;
// What a loaded reader is actually holding, structure by structure.
//
// Written because "the loader uses too much memory" is not an actionable
// statement: on the 530 MB single-exe build a load holds 1.77 GB, and which of
// a dozen tables that is decides whether anything is worth making lazy and
// which one first. Sizes are estimates of the same order as the truth, not
// allocator accounting: element size times count, plus the heap cost of each
// managed string it owns, which is where a symbol table's memory usually goes.
const
  // A Delphi UnicodeString: 12-byte header (refcount, length, elemsize/codepage)
  // + 2 bytes per character + terminator, then rounded by the allocator. Close
  // enough to compare tables against each other.
  STRING_OVERHEAD = 16;

  function StringBytes(const S: string): Int64;
  begin
    if S = '' then
      Exit(0);
    Result := STRING_OVERHEAD + Int64(Length(S)) * SizeOf(Char);
  end;

  function Line(const Name: string; Count: Integer; Bytes: Int64): string;
  begin
    Result := Format('  %-22s %10d entries  %10.1f MB', [Name, Count, Bytes / (1024 * 1024)]);
  end;

begin
  Result := [];
  var Total: Int64 := 0;

  var ProcBytes: Int64 := Int64(Length(FProcs)) * SizeOf(TTD32ProcRange);
  for var P in FProcs do
    ProcBytes := ProcBytes + StringBytes(P.Name);
  Result := Result + [Line('procs (name+range)', Length(FProcs), ProcBytes)];
  Total := Total + ProcBytes;

  var LocalBytes: Int64 := Int64(Length(FLocalsStore)) * SizeOf(TLocalSymbol);
  for var I := 0 to FLocalsCount - 1 do
    LocalBytes := LocalBytes + StringBytes(FLocalsStore[I].Name) +
                  StringBytes(FLocalsStore[I].TypeHint);
  Result := Result + [Line('locals store', FLocalsCount, LocalBytes)];
  Total := Total + LocalBytes;

  var TypeBytes: Int64 := Int64(Length(FTypes)) * SizeOf(TTD32TypeRecord);
  for var T in FTypes do
    TypeBytes := TypeBytes + StringBytes(T.Name);
  Result := Result + [Line('type records', Length(FTypes), TypeBytes)];
  Total := Total + TypeBytes;

  var GlobalBytes: Int64 := Int64(Length(FGlobals)) * SizeOf(TGlobalSymbol);
  for var G in FGlobals do
    GlobalBytes := GlobalBytes + StringBytes(G.Name) + StringBytes(G.TypeHint);
  Result := Result + [Line('globals', Length(FGlobals), GlobalBytes)];
  Total := Total + GlobalBytes;

  var NameSpanBytes: Int64 := Int64(Length(FNameSpans)) * SizeOf(TTD32NameSpan);
  Result := Result + [Line('name spans (#2)', Length(FNameSpans), NameSpanBytes)];
  Total := Total + NameSpanBytes;

  // The line tables: one dictionary entry per RVA, and one keyed by a
  // `file:line` STRING, which is why the second is the expensive one.
  var RvaToLocBytes: Int64 := Int64(Length(FLineRows)) * SizeOf(TTD32LineRow);
  Result := Result + [Line('rva -> source line', Length(FLineRows), RvaToLocBytes)];
  Total := Total + RvaToLocBytes;

  var LineToRvaBytes: Int64 := Int64(Length(FLineKeyRows)) * SizeOf(TTD32LineKeyRow);
  Result := Result + [Line('source line -> rva', Length(FLineKeyRows), LineToRvaBytes)];
  Total := Total + LineToRvaBytes;

  var FileBytes: Int64 := Int64(Length(FSourceFiles)) * SizeOf(Pointer);
  for var F in FSourceFiles do
    FileBytes := FileBytes + StringBytes(F) * 2;   // the name, plus its lowercased key
  Result := Result + [Line('interned file names', Length(FSourceFiles), FileBytes)];
  Total := Total + FileBytes;

  var NameToRvaBytes: Int64 := Int64(FNameToRva.Count) * (SizeOf(UInt64) + 32);
  for var KV in FNameToRva do
    NameToRvaBytes := NameToRvaBytes + StringBytes(KV.Key);
  Result := Result + [Line('name -> rva', FNameToRva.Count, NameToRvaBytes)];
  Total := Total + NameToRvaBytes;

  var SortedBytes: Int64 := Int64(Length(FSortedRvas)) * SizeOf(UInt64);
  Result := Result + [Line('sorted rvas', Length(FSortedRvas), SortedBytes)];
  Total := Total + SortedBytes;

  Result := Result + [Format('  %-22s %10s  %10.1f MB', ['TOTAL (estimated)', '', Total / (1024 * 1024)])];
end;

function TTD32FileReader.DiagFindSymbolRecords(const NameFilter: string): TArray<string>;
var
  Lines:      TArray<string>;
  TotalGData: Integer;
  TotalLData: Integer;
  TotalRecs:  Integer;
  TotalProc:  Integer;
  TotalBpRel: Integer;
  TotalPub:   Integer;
  NAlign:     Integer;
  NGlobalSec: Integer;
  Filter:     string;

  function UnitForMod(ModIndex: Integer): string;
  begin
    if ModIndex < 0 then
      Exit('(global-syms)');
    if not FModIndexUnit.TryGetValue(Word(ModIndex), Result) then
      Result := Format('(mod#%d)', [ModIndex]);
  end;

  function NameByIdxAt(Payload, PayloadEnd: PByte; Off: Integer): string;
  begin
    Result := '';
    if PayloadEnd - Payload < Off + 4 then
      Exit;
    Result := ResolveNameByIndex(PCardinal(Payload + Off)^);
  end;

  function PubName(Payload, PayloadEnd: PByte): string;
  begin
    Result := '';
    var NameOff := Payload + 12;
    if NameOff >= PayloadEnd then
      Exit;
    var L := NameOff^;
    if (L = 0) or (NameOff + 1 + L > PayloadEnd) then
      Exit;
    var Buf: TBytes;
    SetLength(Buf, L);
    Move((NameOff + 1)^, Buf[0], L);
    Result := DecodeTD32Name(Buf);
  end;

  // Name of a $0204/$0205 proc record, mangled as stored -- enough to identify
  // the enclosing routine in a dump without repeating the demangler.
  function ProcRecordName(Payload, PayloadEnd: PByte): string;
  begin
    Result := '';
    if PayloadEnd - Payload < 40 then
      Exit;
    Result := ResolveNameByIndex(PCardinal(Payload + 36)^);
  end;

  // [start, end) RVA of a $0207 BLOCK32 record -- the same field layout
  // ParseSymbolStream decodes.
  function BlockRangeText(Payload, PayloadEnd: PByte): string;
  begin
    Result := '';
    if PayloadEnd - Payload < 18 then
      Exit;
    var BlkLen: Cardinal := PCardinal(Payload + 8)^;
    var BlkOff: Cardinal := PCardinal(Payload + 12)^;
    var BlkSeg: Word     := PWord(Payload + 16)^;
    if (BlkSeg < 1) or (BlkSeg > Cardinal(Length(FSegmentVAs))) then
      Exit;
    var BlkStart := SegOffsetToRva(BlkSeg, BlkOff);
    Result := Format('$%x..$%x', [BlkStart, BlkStart + BlkLen]);
  end;

  procedure Emit(const Tag, Nm: string; ModIndex: Integer; Kind: Word;
    Payload, PayloadEnd: PByte; const ScopeNames, ScopeBlks: TArray<string>);
  begin
    if Nm = '' then
      Exit;
    // Empty filter -> dump every data global ($0202/$0201) so the full
    // per-unit coverage is visible; non-data kinds stay filtered out.
    if Filter = '' then begin
      if (Kind <> $0202) and (Kind <> $0201) then
        Exit;
    end
    else if Pos(Filter, AnsiLowerCase(Nm)) = 0 then
      Exit;
    var SegInfo := '';
    if ((Kind = $0202) or (Kind = $0201) or (Kind = $0203)) and
       (PayloadEnd - Payload >= 6) then begin
      var Offs: Cardinal := PCardinal(Payload)^;
      var Seg:  Word     := PWord(Payload + 4)^;
      var Rva:  UInt64   := 0;
      if (Seg >= 1) and (Seg <= Cardinal(Length(FSegmentVAs))) then
        Rva := SegOffsetToRva(Seg, Offs);
      SegInfo := Format(' seg=%d offs=$%x rva=$%x', [Seg, Offs, Rva]);
    end;
    var ScopeInfo := '';
    if Length(ScopeNames) > 0 then begin
      ScopeInfo := ' scope=' + ScopeNames[High(ScopeNames)] +
                   Format(' depth=%d', [Length(ScopeNames)]);
      if ScopeBlks[High(ScopeBlks)] <> '' then
        ScopeInfo := ScopeInfo + ' block=' + ScopeBlks[High(ScopeBlks)];
    end;
    Lines := Lines + [Format('%-6s unit=%-24s kind=$%.4x name="%s"%s%s',
      [Tag, UnitForMod(ModIndex), Kind, Nm, SegInfo, ScopeInfo])];
  end;

  procedure ScanStream(Base, Stop: PByte; ModIndex: Integer; const Tag: string);
  var
    // Mirrors the scope stack ParseSymbolStream keeps, so a dumped record can
    // say WHICH routine and WHICH lexical block it was nested in. A data record
    // ($0201/$0202) nested inside a proc scope is not a program-wide global at
    // all, and that difference is invisible without this.
    ScopeNames: TArray<string>;
    ScopeBlks:  TArray<string>;
  begin
    var Cur := Base;
    while Cur + 4 <= Stop do begin
      var RecSize: Word := PWord(Cur)^;
      var Kind:    Word := PWord(Cur + 2)^;
      if (RecSize < 2) or (Cur + 2 + Int64(RecSize) > Stop) then
        Break;
      var Payload    := Cur + 4;
      var PayloadEnd := Cur + 2 + Int64(RecSize);
      Inc(TotalRecs);
      case Kind of
        $0202: begin Inc(TotalGData); Emit(Tag, NameByIdxAt(Payload, PayloadEnd, 12), ModIndex, Kind, Payload, PayloadEnd, ScopeNames, ScopeBlks); end;
        $0201: begin Inc(TotalLData); Emit(Tag, NameByIdxAt(Payload, PayloadEnd, 12), ModIndex, Kind, Payload, PayloadEnd, ScopeNames, ScopeBlks); end;
        $0200: begin Inc(TotalBpRel); Emit(Tag, NameByIdxAt(Payload, PayloadEnd, 8), ModIndex, Kind, Payload, PayloadEnd, ScopeNames, ScopeBlks); end;
        $0002: Emit(Tag, NameByIdxAt(Payload, PayloadEnd, 6), ModIndex, Kind, Payload, PayloadEnd, ScopeNames, ScopeBlks);
        $0203: begin Inc(TotalPub); Emit(Tag, PubName(Payload, PayloadEnd), ModIndex, Kind, Payload, PayloadEnd, ScopeNames, ScopeBlks); end;
        $0204, $0205: begin
          Inc(TotalProc);
          ScopeNames := ScopeNames + [ProcRecordName(Payload, PayloadEnd)];
          ScopeBlks  := ScopeBlks  + [''];
        end;
        $0207: begin
          if Length(ScopeNames) > 0 then
            ScopeNames := ScopeNames + [ScopeNames[High(ScopeNames)]]
          else
            ScopeNames := ScopeNames + [''];
          ScopeBlks := ScopeBlks + [BlockRangeText(Payload, PayloadEnd)];
        end;
        $0006:
          if Length(ScopeNames) > 0 then begin
            SetLength(ScopeNames, Length(ScopeNames) - 1);
            SetLength(ScopeBlks,  Length(ScopeBlks)  - 1);
          end;
      end;
      Inc(Cur, 2 + Int64(RecSize));
    end;
  end;

begin
  SetLength(Result, 0);
  Lines      := nil;
  TotalGData := 0;
  TotalLData := 0;
  TotalRecs  := 0;
  TotalProc  := 0;
  TotalBpRel := 0;
  TotalPub   := 0;
  NAlign     := 0;
  NGlobalSec := 0;
  Filter     := AnsiLowerCase(NameFilter);
  for var I := 0 to Integer(FDirCount) - 1 do begin
    var E: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(I, E) then
      Continue;
    var Base := FTd32Base + E.Offset;
    if (Base < FDebugBase) or (Base + E.Size > FDebugEnd) then
      Continue;
    case E.SubType of
      SST_ALIGN_SYMBOLS:
        if E.Size > 4 then begin
          Inc(NAlign);
          ScanStream(Base + 4, Base + E.Size, E.ModIndex, 'ALIGN');
        end;
      SST_GLOBAL_SYMBOLS:
        if E.Size > 32 then begin
          Inc(NGlobalSec);
          ScanStream(Base + 32, Base + E.Size, -1, 'GLOBAL');
        end;
    end;
  end;
  Result := Result + [Format('dir entries=%d  ALIGN_SYMBOLS streams=%d  GLOBAL_SYMBOLS streams=%d  modules=%d',
    [FDirCount, NAlign, NGlobalSec, FModIndexUnit.Count])];
  Result := Result + [Format('records walked=%d  GDATA32=%d  LDATA32=%d  BPREL32=%d  PUB32=%d  PROC=%d  matches=%d',
    [TotalRecs, TotalGData, TotalLData, TotalBpRel, TotalPub, TotalProc, Length(Lines)])];
  Result := Result + Lines;
end;

function TTD32FileReader.TryGetSignature(ProcIdx: Integer; out Signature: TTD32Signature): Boolean;
begin
  Signature := Default(TTD32Signature);
  Result    := False;
  if (ProcIdx < 0) or (ProcIdx >= Length(FProcs)) then
    Exit;
  var Rec: TTD32TypeRecord;
  if (FProcs[ProcIdx].TypeId < $1000) or not GetTypeRecord(FProcs[ProcIdx].TypeId, Rec) or
     (Rec.PayloadPtr = nil) then
    Exit;
  Signature.ResultTypeId := PCardinal(Rec.PayloadPtr)^;
  case Rec.Kind of
    tkProcedure:
      begin
        // retType u32, callConv u8, funcAttr u8, parmCount u16, argList u32.
        if Rec.PayloadLen < 8 then
          Exit;
        Signature.CallConv   := PByte(Rec.PayloadPtr + 4)^;
        Signature.ParamCount := PWord(Rec.PayloadPtr + 6)^;
        Signature.HasArgList := Rec.PayloadLen >= 12;
        if Signature.HasArgList then
          Signature.ArgListId := PCardinal(Rec.PayloadPtr + 8)^;
      end;
    tkMFunction:
      begin
        // retType u32, classType u32, thisType u32, callConv u8, funcAttr u8,
        // parmCount u16, argList u32. A zero thisType is a class (static)
        // method, which has no Self to account for.
        if Rec.PayloadLen < 16 then
          Exit;
        Signature.CallConv   := PByte(Rec.PayloadPtr + 12)^;
        Signature.ParamCount := PWord(Rec.PayloadPtr + 14)^;
        Signature.HasSelf    := PCardinal(Rec.PayloadPtr + 8)^ <> 0;
        Signature.HasArgList := Rec.PayloadLen >= 20;
        if Signature.HasArgList then
          Signature.ArgListId := PCardinal(Rec.PayloadPtr + 16)^;
      end;
  else
    Exit;
  end;
  Result := True;
end;

procedure TTD32FileReader.MarkParametersByDeclaredCount(ProcRva: UInt64;
  var Locals: TArray<TLocalSymbol>);
// Says which of a routine's symbols are its PARAMETERS, so a caller can render
// a frame's arguments without guessing.
//
// Neither half of the answer is guessed. The COUNT comes from the routine's own
// signature record (LF_PROCEDURE / LF_MFUNCTION `parmCount`, plus the implicit
// Self of a method), and the ORDER comes from the symbol stream, which emits a
// routine's symbols in declaration order -- Self, then the declared parameters,
// then the body locals and the function result. Verified on both bitnesses
// against TWidget.Sum5 (Self, A..E, Result) and EdgeFactorial (N, Result).
//
// Offsets are deliberately not consulted: see HandleBpRel for the measurement
// that rules them out.
//
// Anything the type record cannot answer for is left spsUnknown rather than
// guessed at, so a consumer can tell "not a parameter" from "nobody knows".
begin
  var Signature: TTD32Signature;
  if not TryGetSignature(FindProcIndex(ProcRva), Signature) then
    Exit;
  var Total := Signature.ParamCount + Ord(Signature.HasSelf);
  if FPe32Plus then begin
    MarkX64Parameters(Total, Locals);
    Exit;
  end;
  if Total > Length(Locals) then
    // The signature claims more parameters than the routine has symbols. That
    // is not a routine we understand, and marking the first N anyway would put
    // confident wrong labels on real variables.
    Exit;
  for var I := 0 to High(Locals) do
    if I < Total then
      Locals[I].ParamStatus := spsParameter
    else
      Locals[I].ParamStatus := spsLocal;
end;

procedure TTD32FileReader.MarkX64Parameters(Total: Integer; var Locals: TArray<TLocalSymbol>);
// x64: the count alone is not enough. dcc64 writes NO symbol record for a
// parameter the routine never reads (dcc32 does): measured on
// `TfrmTABPuntiVendita.DataSetAfterOpen(DataSet: TDataSet)`, whose symbols are
// Self alone, and on BreakpointSample's TFormLike (`-params`). The first N
// records then include body locals, which were labelled as the arguments
// (`frm`; `KeyState`, `WheelMsg` in TControl.WndProc).
//
// On x64 the location tells them apart where it cannot on x86: every parameter
// is addressed above the frame (its home slot or the caller's stack, offset
// > 0), every body local and the result below it (offset < 0). The parameters
// still come first, so a record past the declared count is never one, and one
// ahead of a parameter is a parameter wherever it is: a record passed by value
// that the routine copied below its frame. (Copies with no such record after
// them cannot be told from the first body locals, and are not claimed.) The
// hidden Result pointer is above the frame too, but is recorded last. A
// register-allocated record (offset 0) says nothing either way and is left
// unknown.
begin
  var LastAboveTheFrame := -1;
  for var I := 0 to Min(Total, Length(Locals)) - 1 do
    if (Locals[I].RegId = 0) and (Locals[I].RbpOffset > 0) and not SameText(Locals[I].Name, 'Result') then
      LastAboveTheFrame := I;
  for var I := 0 to High(Locals) do
    if (Locals[I].RegId <> 0) or (Locals[I].RbpOffset = 0) then
      Locals[I].ParamStatus := spsUnknown
    else if (I <= LastAboveTheFrame) or ((I < Total) and (Locals[I].RbpOffset > 0)) then
      Locals[I].ParamStatus := spsParameter
    else
      Locals[I].ParamStatus := spsLocal;
end;

function TTD32FileReader.RoutineCode(ProcIdx: Integer): TBytes;
const
  MAX_BYTES = 32 * 1024;
begin
  Result := nil;
  if (ProcIdx < 0) or (ProcIdx >= Length(FProcs)) or (FProcs[ProcIdx].EndRva <= FProcs[ProcIdx].StartRva) then
    Exit;
  {$IFOPT Q+}{$DEFINE TD32_RESTORE_Q}{$Q-}{$ENDIF}
  var ImageRva := Cardinal(FProcs[ProcIdx].StartRva - FOutputRvaShift);   // wraps: see SegOffsetToRva
  {$IFDEF TD32_RESTORE_Q}{$Q+}{$UNDEF TD32_RESTORE_Q}{$ENDIF}
  var Count := Min(FProcs[ProcIdx].EndRva - FProcs[ProcIdx].StartRva, MAX_BYTES);
  var First := RvaToFilePtr(ImageRva);
  if (First = nil) or (RvaToFilePtr(ImageRva + Cardinal(Count) - 1) <> First + Count - 1) then
    Exit;
  SetLength(Result, Count);
  Move(First^, Result[0], Count);
end;

function TTD32FileReader.RoutinePreamble(ProcIdx: Integer): TBytes;
const
  MAX_BYTES = 256;
begin
  Result := Copy(RoutineCode(ProcIdx), 0, MAX_BYTES);
  if Result = nil then
    Exit;
  var FirstRow := FindLineRow(FProcs[ProcIdx].StartRva);
  if (FirstRow < 0) or (FirstRow = High(FLineRows)) then
    Exit;
  var PreambleBytes := FLineRows[FirstRow + 1].Rva - FProcs[ProcIdx].StartRva;
  if PreambleBytes < UInt64(Length(Result)) then
    SetLength(Result, PreambleBytes);
end;

function TTD32FileReader.PointerBytes: Cardinal;
begin
  if FPe32Plus then
    Exit(8);
  Result := 4;
end;

function TTD32FileReader.PassedShapeOf(TypeId: Cardinal; out Size: Cardinal): TPassedShape;
const
  LF_STATIC_ARRAY = $0032;
  LF_NAMED_ARRAY  = $0033;   // ShortString and string[N]
  LF_VARIANT      = $0037;
  MAX_ALIASES     = 8;
begin
  Size := 0;
  for var Depth := 1 to MAX_ALIASES do begin
    var Rec: TTD32TypeRecord;
    if (TypeId < $1000) or not GetTypeRecord(TypeId, Rec) then
      Exit(psOther);
    if (Rec.LeafCode = LF_MODIFIER) and (Rec.BaseTypeId <> 0) then begin
      TypeId := Rec.BaseTypeId;
      Continue;
    end;
    Size := Rec.Size;
    case Rec.Kind of
      tkStructure, tkClass, tkObject, tkUnion: Exit(psRecord);
      tkArray:                       Exit(psStaticArray);
      tkSet:                         Exit(psSet);
      tkMethodPtr:
        begin
          Size := 2 * PointerBytes;
          Exit(psMethodPointer);
        end;
    end;
    case Rec.LeafCode of
      LF_NAMED_ARRAY:
        begin
          // elem u32, count u32, nameIdx u32: single-byte characters.
          if (Rec.PayloadPtr <> nil) and (Rec.PayloadLen >= 8) then
            Size := PCardinal(Rec.PayloadPtr + 4)^;
          Exit(psShortString);
        end;
      LF_VARIANT:
        begin
          Size := 8 + 2 * PointerBytes;   // TVarData
          Exit(psVariant);
        end;
    end;
    Exit(psOther);
  end;
  Result := psOther;
end;

function TTD32FileReader.IsCustomManaged(TypeId: Cardinal; Depth: Integer): Boolean;
// The operators are methods of the record type: entries of its field list named
// `&op_Initialize`, `&op_Finalize`, `&op_Assign`. A record is one as well when a
// field of it is.
const
  MAX_DEPTH = 8;
begin
  Result := False;
  var Rec: TTD32TypeRecord;
  if (Depth > MAX_DEPTH) or (TypeId < $1000) or not GetTypeRecord(TypeId, Rec) then
    Exit;
  if Rec.Kind in [tkArray, tkModifier] then
    Exit(IsCustomManaged(Rec.BaseTypeId, Depth + 1));
  if not (Rec.Kind in [tkStructure, tkUnion]) then
    Exit;
  var Leaf: Word;
  var EntryTypeId: Cardinal;
  if FindMethodEntry(Rec.FieldListId,
       function(Name: string): Boolean
       begin
         Result := MatchText(Name, ['&op_Initialize', '&op_Finalize', '&op_Assign']);
       end, Leaf, EntryTypeId) then
    Exit(True);
  for var Member in Rec.Members do
    if IsCustomManaged(Member.TypeId, Depth + 1) then
      Exit(True);
end;

function TTD32FileReader.HomeSlotContentX64(TypeId: Cardinal; CallConv: Byte): TSlotContent;
const
  FIRST_HOME_OFFSET = 16;   // any offset above the frame reads the same
begin
  if not FPe32Plus then
    Exit(spUnstated);
  var Symbol := Default(TPassedSymbol);
  Symbol.Shape := PassedShapeOf(TypeId, Symbol.Size);
  if Symbol.Shape = psOther then
    Exit(spUnstated);
  Symbol.CustomManaged := IsCustomManaged(TypeId);
  Symbol.Family        := ConventionFamilyOf(CallConv);
  Symbol.Offset        := FIRST_HOME_OFFSET;
  Result := SlotContentX64(Symbol);
end;

function TTD32FileReader.MangledNameOf(const Proc: TTD32ProcRange): string;
// A global routine of dcc32 has its bare name in the names table and the mangled
// one, which states the parameters, in the record itself.
begin
  Result := ResolveNameByIndex(Proc.NameIdx);
  if FPe32Plus or (Proc.LinkerName = nil) or (Result = '') then
    Exit;
  var LinkerName: AnsiString;
  SetString(LinkerName, PAnsiChar(Proc.LinkerName + 1), Proc.LinkerName^);
  if string(LinkerName).StartsWith(Result + '$') then
    Result := string(LinkerName);
end;

procedure TTD32FileReader.StateSlotContents(ProcRva: UInt64; var Locals: TArray<TLocalSymbol>);
const
  BOOLEAN_TYPE        = $0030;
  DYNAMIC_ARRAY_KIND  = 17;              // TTypeKind: tkDynArray
  POINTER_KIND        = 20;              // tkPointer
  UNTYPED_POINTER_X86 = $0403;
  UNTYPED_POINTER_X64 = $0603;
var
  Signature: TTD32Signature;
  Declared:  TArray<Cardinal>;           // the declared parameters' type ids
  Mangled:   TArray<TMangledPassing>;    // the same parameters in the name
  SymbolsFollowTheDeclaration: Boolean;
  Code: TBytes;                          // the routine's (x64: its preamble), read when needed
  ProcIdx: Integer;

  procedure ReadDeclaredTypes;
  begin
    var Payload: PByte;
    var Len: Integer;
    if not GetTypeRecordPayload(Signature.ArgListId, Payload, Len) or (Len < 2) then
      Exit;
    for var I := 0 to PWord(Payload)^ - 1 do begin
      if 2 + I * 4 + 4 > Len then
        Break;
      Declared := Declared + [PCardinal(Payload + 2 + I * 4)^];
    end;
  end;

  // The first symbols are the declared parameters, one for one: only then does
  // a symbol's position say which parameter it is.
  function FirstSymbolsAreTheParameters: Boolean;
  begin
    if Length(Declared) + Ord(Signature.HasSelf) > Length(Locals) then
      Exit(False);
    // Optimized code records no Self it keeps in a register.
    if Signature.HasSelf and not SameText(Locals[0].Name, 'Self') then
      Exit(False);
    for var I := 0 to High(Declared) do
      if Cardinal(Locals[I + Ord(Signature.HasSelf)].TypeId) <> Declared[I] then
        Exit(False);
    Result := True;
  end;

  function IsADeclaredType(TypeId: Cardinal): Boolean;
  begin
    for var Candidate in Declared do
      if Candidate = TypeId then
        Exit(True);
    Result := False;
  end;

  // MarkParametersByDeclaredCount trusts the count alone; here a symbol that is
  // not a parameter must not be read as a pointer.
  function StatusOf(Index: Integer): TSymbolParamStatus;
  begin
    if SymbolsFollowTheDeclaration then begin
      if Index < Length(Declared) + Ord(Signature.HasSelf) then
        Exit(spsParameter);
      Exit(spsLocal);
    end;
    if IsADeclaredType(Cardinal(Locals[Index].TypeId)) then
      Exit(spsUnknown);
    Result := spsLocal;
  end;

  // The name's statement for the parameter this symbol is; where the position
  // does not say, the one all the parameters of its type share.
  function MangledPassingOf(Index: Integer): TMangledPassing;
  begin
    var Position := Index - Ord(Signature.HasSelf);
    if SymbolsFollowTheDeclaration then begin
      if (Position >= 0) and (Position < Length(Mangled)) then
        Exit(Mangled[Position]);
      Exit(mpUnknown);
    end;
    Result := mpUnknown;
    for var I := 0 to High(Declared) do begin
      if Declared[I] <> Cardinal(Locals[Index].TypeId) then
        Continue;
      if (I > High(Mangled)) or ((Result <> mpUnknown) and (Mangled[I] <> Result)) then
        Exit(mpUnknown);
      Result := Mangled[I];
    end;
  end;

  procedure StateX64(const Symbol: TPassedSymbol; var Local: TLocalSymbol);
  begin
    Local.SlotContent := SlotContentX64(Symbol);
    if (Symbol.Offset >= 0) or not IsADeclaredType(Cardinal(Local.TypeId)) then
      Exit;
    // Below the frame: a copy of the value, a body local, or (optimized code)
    // the pointer.
    var AtHome := Symbol;
    AtHome.Offset := -Symbol.Offset;
    if SlotContentX64(AtHome) <> spPointer then
      Exit;
    if Code = nil then
      Code := RoutinePreamble(ProcIdx);
    var StoredAt: Integer;
    if not X64PointerSpill(Code, Symbol.Offset, StoredAt) then
      Exit;
    Local.SlotContent   := spPointer;
    Local.SlotStoredRva := FProcs[ProcIdx].StartRva + UInt64(StoredAt);
  end;

  // The symbol with the lowest offset above the one at Index; -1 when none.
  function NextSymbolAbove(Index: Integer): Integer;
  begin
    Result := -1;
    for var I := 0 to High(Locals) do
      if (Locals[I].RegId = 0) and (Locals[I].RbpOffset > Locals[Index].RbpOffset) and
         ((Result < 0) or (Locals[I].RbpOffset < Locals[Result].RbpOffset)) then
        Result := I;
  end;

  function DeclaredBeforeTheLast(TypeId: Cardinal): Boolean;
  begin
    for var I := 0 to High(Declared) - 1 do
      if Declared[I] = TypeId then
        Exit(True);
    Result := False;
  end;

  // Upper is declared right after Lower: true of every declared parameter that
  // has Lower's type, so it does not matter which one Lower is.
  function DeclaredRightAfter(Lower, Upper: Integer): Boolean;
  begin
    Result := False;
    for var I := 0 to High(Declared) do begin
      if Declared[I] <> Cardinal(Locals[Lower].TypeId) then
        Continue;
      if (I = High(Declared)) or (Declared[I + 1] <> Cardinal(Locals[Upper].TypeId)) then
        Exit(False);
      Result := True;
    end;
  end;

  // What a record of pointer type points at; False for any other type.
  function TryGetTarget(TypeId: Cardinal; out Target: Cardinal): Boolean;
  begin
    var Rec: TTD32TypeRecord;
    // `var Buffer` without a type, and `var X: Currency`: neither says to what.
    Target := VOID_TYPE;
    if (TypeId = UNTYPED_POINTER_X86) or (TypeId = UNTYPED_POINTER_X64) then
      Exit(True);
    Result := GetTypeRecord(TypeId, Rec) and (Rec.Kind = tkPointer) and (Rec.BaseTypeId <> 0);
    if Result then
      Target := Rec.BaseTypeId;
  end;

  // A parameter that is not a pointer variable of the routine's own, for one
  // whose position does not say so.
  function IsSpilledArgument(const Local: TLocalSymbol; out StoredAt: Integer): Boolean;
  begin
    StoredAt := 0;
    if Local.RbpOffset > 0 then
      Exit(True);
    if FPe32Plus then begin
      if Code = nil then
        Code := RoutinePreamble(ProcIdx);
      Exit(X64PointerSpill(Code, Local.RbpOffset, StoredAt));
    end;
    if Code = nil then
      Code := RoutineCode(ProcIdx);
    Result := X86SlotUse(Code, Local.RbpOffset, False, SymbolsFollowTheDeclaration, StoredAt) = suPointer;
  end;

  // `var X: Integer` is recorded as `^Integer`, as `X: PInteger` is; the mangled
  // name tells them apart. The first is given the type of the variable, so that
  // it is read like any other parameter passed by reference.
  procedure StateDeclaredPassing;
  begin
    // The types are compared by the loop above and by MangledPassingOf: they
    // change only once every answer is in.
    var Targets: TArray<Cardinal>;
    SetLength(Targets, Length(Locals));
    for var I := 0 to High(Locals) do begin
      if (Locals[I].RegId <> 0) or (StatusOf(I) = spsLocal) then
        Continue;
      var Target: Cardinal;
      if not TryGetTarget(Cardinal(Locals[I].TypeId), Target) then
        Continue;
      if (not SymbolsFollowTheDeclaration) and SameText(Locals[I].Name, 'Result') then
        Continue;
      var Stated := MangledPassingOf(I);
      if Stated in [mpByValue, mpPointer] then
        Locals[I].DeclaredPassing := dpByValue;
      // An open array has the type of a dynamic array and not its header.
      if (Stated = mpPointer) and (Locals[I].TypeKind = DYNAMIC_ARRAY_KIND) then
        Locals[I].TypeKind := POINTER_KIND;
      var StoredAt: Integer;
      if (Stated <> mpByReference) or not (IsSpilledArgument(Locals[I], StoredAt) or SymbolsFollowTheDeclaration) then
        Continue;
      Locals[I].DeclaredPassing := dpByReference;
      Locals[I].SlotContent     := spPointer;
      if StoredAt > 0 then
        Locals[I].SlotStoredRva := FProcs[ProcIdx].StartRva + UInt64(StoredAt);
      Targets[I] := Target;
    end;
    for var I := 0 to High(Locals) do begin
      if Targets[I] = 0 then
        Continue;
      Locals[I].TypeId      := Integer(Targets[I]);
      Locals[I].TypeHint    := GetTypeName(Targets[I]);
      Locals[I].TypeKind    := TypeKindById(Targets[I]);
      Locals[I].PointeeKind := PointeeKindById(Targets[I]);
    end;
  end;

begin
  ProcIdx := FindProcIndex(ProcRva);
  var HasSignature := TryGetSignature(ProcIdx, Signature);
  if HasSignature then begin
    ReadDeclaredTypes;
    var Name := MangledNameOf(FProcs[ProcIdx]);
    if FPe32Plus then
      Mangled := MangledParametersX64(Name)
    else
      Mangled := MangledParametersX86(Name);
    // The flag that tells a constructor to allocate is in the signature alone.
    if (Length(Declared) > 0) and (Declared[0] = BOOLEAN_TYPE) and IsConstructorName(Name) then
      Mangled := [mpByValue] + Mangled;
  end;
  Code := nil;
  SymbolsFollowTheDeclaration := HasSignature and FirstSymbolsAreTheParameters;
  for var I := 0 to High(Locals) do begin
    if Locals[I].RegId <> 0 then
      Continue;
    var Symbol := Default(TPassedSymbol);
    var TypeId := Cardinal(Locals[I].TypeId);
    Symbol.Shape := PassedShapeOf(TypeId, Symbol.Size);
    if Symbol.Shape = psOther then
      Continue;
    Symbol.Offset        := Locals[I].RbpOffset;
    Symbol.CustomManaged := IsCustomManaged(TypeId);
    if HasSignature then
      Symbol.Family := ConventionFamilyOf(Signature.CallConv);
    if FPe32Plus then begin
      StateX64(Symbol, Locals[I]);
      Continue;
    end;
    Symbol.Status  := StatusOf(I);
    Symbol.Mangled := MangledPassingOf(I);
    Symbol.IsLastDeclared := (Length(Declared) > 0) and (Declared[High(Declared)] = TypeId) and
      not DeclaredBeforeTheLast(TypeId);
    var Next := NextSymbolAbove(I);
    if (Symbol.Offset > 0) and (Next >= 0) then begin
      Symbol.NextOffset     := Locals[Next].RbpOffset;
      Symbol.NextIsAdjacent := DeclaredRightAfter(I, Next) or
        (Symbol.IsLastDeclared and SameText(Locals[Next].Name, 'Result'));
    end;
    if Code = nil then
      Code := RoutineCode(ProcIdx);
    var StoredAt: Integer;
    Locals[I].SlotContent := SlotContentX86(Symbol, Code, StoredAt);
    if StoredAt > 0 then
      Locals[I].SlotStoredRva := FProcs[ProcIdx].StartRva + UInt64(StoredAt);
  end;
  StateDeclaredPassing;
end;

function TTD32FileReader.GetLocalsForFunction(const FunctionName: string;
  out Locals: TArray<TLocalSymbol>): Boolean;
begin
  Locals := nil;
  Result := False;
  if not FExposeLocals then Exit;
  var Chain: TTD32LocalChain;
  if not FProcLocalChains.TryGetValue(AnsiLowerCase(FunctionName), Chain) then Exit;
  Locals := CollectChain(Chain.Head, FLocalNextByName);
  var Rva: UInt64;
  if FNameToRva.TryGetValue(AnsiLowerCase(FunctionName), Rva) then begin
    MarkParametersByDeclaredCount(Rva, Locals);
    StateSlotContents(Rva, Locals);
  end;
  Result := True;
end;

function TTD32FileReader.GetLocalsForFunctionByRva(InnerRva: UInt64;
  out Locals: TArray<TLocalSymbol>): Boolean;
begin
  Locals := nil;
  Result := False;
  if not FExposeLocals then Exit;
  var Chain: TTD32LocalChain;
  if not FRvaLocalChains.TryGetValue(InnerRva, Chain) then Exit;
  Locals := CollectChain(Chain.Head, FLocalNextByRva);
  MarkParametersByDeclaredCount(InnerRva, Locals);
  StateSlotContents(InnerRva, Locals);
  Result := True;
end;

function TTD32FileReader.AllProcedureNames: TArray<string>;
begin
  if not FExposeLocals then begin
    SetLength(Result, 0);
    Exit;
  end;
  SetLength(Result, FProcLocalChains.Count);
  var I := 0;
  for var KV in FProcLocalChains do begin
    Result[I] := KV.Key;
    Inc(I);
  end;
end;

function TTD32FileReader.IsLineRecordOutsideItsUnit(Rva: UInt64): Boolean;
begin
  Result := FStrayRvas.ContainsKey(Rva);
end;

function TTD32FileReader.RvaToSourceLine(Rva: UInt64;
  out Loc: TSourceLocation): Boolean;
// Exact-match lookup hits the per-statement RVAs the compiler
// emitted. For arbitrary RIPs that don't line up (typically a
// return address one or two instructions past the last decoded
// line entry of a statement), fall back to the NEAREST PREVIOUS
// line entry. Without this, stepping into a callee from
// `IsNull(v); ...` and asking for the LoadMenu frame's source
// returns False -- the adapter then surfaces "unknown source" to
// VS Code even though the line table has good data a few bytes
// earlier.
//
// Binary search through FSortedRvas (built once at load time)
// keeps the lookup O(log N).
var
  Lo, Hi, Mid: Integer;
  Cand: UInt64;
begin
  Loc := Default(TSourceLocation);
  var Exact := FindLineRow(Rva);
  if (Exact >= 0) and FStrayRvas.ContainsKey(Rva) then
    Exit(False);
  if Exact >= 0 then begin
    Loc.SourceFile := SourceFileName(FLineRows[Exact].FileId);
    Loc.Line       := FLineRows[Exact].Line;
    Exit(True);
  end;
  Result := False;
  if Length(FSortedRvas) = 0 then Exit;
  // Find largest entry <= Rva.
  Lo := 0;
  Hi := High(FSortedRvas);
  while Lo <= Hi do begin
    Mid := (Lo + Hi) shr 1;
    if FSortedRvas[Mid] <= Rva then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  if Hi < 0 then Exit;
  Cand := FSortedRvas[Hi];
  // Past the end of a unit: whatever is here is not that unit's.
  if FStrayRvas.ContainsKey(Cand) then
    Exit;
  // The candidate line belongs to some function. If the QUERIED Rva lies past
  // that function's END it is not inside it, so the line would be borrowed from a
  // neighbouring routine -- often in a DIFFERENT UNIT, which then gets reported
  // (and opened) as the frame's source. The 4 KB gap cap alone does not catch
  // this: an inter-function gap is usually far smaller than 4 KB. The legitimate
  // case -- a return address a few bytes past the last line entry of the SAME
  // proc -- stays inside EndRva and is unaffected.
  var ProcIdx := FindProcIndex(Cand);
  if (ProcIdx >= 0) and (Rva >= FProcs[ProcIdx].EndRva) then Exit;
  // Fallback for a candidate with no covering proc record: don't propagate a hit
  // across a large gap. 4 KB is well above any typical inter-line gap.
  if (Rva - Cand) > 4096 then Exit;
  var CandIdx := FindLineRow(Cand);
  Result := CandIdx >= 0;
  if Result then begin
    Loc.SourceFile := SourceFileName(FLineRows[CandIdx].FileId);
    Loc.Line       := FLineRows[CandIdx].Line;
  end;
end;

function TTD32FileReader.SourceLineToRva(const FileName: string; Line: Integer;
  out Rva: UInt64): Boolean;
begin
  Rva := 0;
  // A file this reader never saw has no id, which is already the answer: no
  // line in it can have an RVA here.
  var FileId: Integer;
  if not FSourceFileIds.TryGetValue(AnsiLowerCase(ExtractFileName(FileName)), FileId) then
    Exit(False);
  var Wanted := LineKey(FileId, Line);
  var Lo := 0;
  var Hi := High(FLineKeyRows);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FLineKeyRows[Mid].Key = Wanted then begin
      Rva := FLineKeyRows[Mid].Rva;
      Exit(True);
    end;
    if FLineKeyRows[Mid].Key < Wanted then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  Result := False;
end;

function TTD32FileReader.SortedRvas: TArray<UInt64>;
begin
  Result := FSortedRvas;
end;

// ISourceFileListProvider. Always complete: the CodeView line table is parsed
// in full at load, so there is no half-built state to warn about.
//
// TD32 records the file name only -- the module list carries the module's own
// path, and inventing a directory for the source here would be a guess.
function TTD32FileReader.SourceFileList(out Complete: Boolean): TArray<TSourceFileEntry>;
begin
  Complete := True;
  Result := [];
  for var Name in GetSourceFiles do begin
    var Entry := Default(TSourceFileEntry);
    Entry.Name := Name;
    Result := Result + [Entry];
  end;
end;

function TTD32FileReader.LineRowModules: TArray<Integer>;
// TD32 module index of every FLineRows row, or -1.
//
// The rows hold (RVA, file, line) and nothing else, so the module a record came
// from has to be read back from the mapped SOURCE_MODULE tables. This walk
// mirrors ParseSourceModule pair for pair and in the same order ON PURPOSE:
// where two pairs share an address the parse kept the last one
// (AddOrSetValue), and assigning in the same order leaves the module of that
// same pair. It reads the mapping and the frozen row array only, so it is safe
// from any thread, like every other lookup of a published reader.
begin
  SetLength(Result, Length(FLineRows));
  for var I := 0 to High(Result) do
    Result[I] := -1;
  for var DirIdx := 0 to Integer(FDirCount) - 1 do begin
    var Entry: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(DirIdx, Entry) then Continue;
    if Entry.SubType <> SST_SOURCE_MODULE then Continue;
    var SecBase := FTd32Base + Entry.Offset;
    if (SecBase < FDebugBase) or (SecBase + Entry.Size > FDebugEnd) then Continue;
    if Entry.Size < 4 then Continue;
    var SegCount:  Word := PWord(SecBase)^;
    var FileCount: Word := PWord(SecBase + 2)^;
    if (SegCount = 0) or (FileCount = 0) then Continue;
    if 4 + 4 * Integer(SegCount) > Integer(Entry.Size) then Continue;
    for var FileIdx := 0 to FileCount - 1 do begin
      var BaseSrcFile: Cardinal := PCardinal(SecBase + 4 + 4 * FileIdx)^;
      var FileEntry := SecBase + BaseSrcFile;
      if (FileEntry < SecBase) or (FileEntry + 6 > SecBase + Entry.Size) then
        Continue;
      var FSegCount: Word := PWord(FileEntry)^;
      if FSegCount = 0 then Continue;
      var BaseSrcLinesOff := FileEntry + 6;
      if BaseSrcLinesOff + 4 * Integer(FSegCount) > SecBase + Entry.Size then
        Continue;
      for var Seg := 0 to FSegCount - 1 do begin
        var LineMapOff: Cardinal := PCardinal(BaseSrcLinesOff + 4 * Seg)^;
        var LineTbl := SecBase + LineMapOff;
        if (LineTbl < SecBase) or (LineTbl + 4 > SecBase + Entry.Size) then
          Continue;
        var SegIdx: Word := PWord(LineTbl)^;
        var PairCount: Word := PWord(LineTbl + 2)^;
        if PairCount = 0 then Continue;
        var OffsetsArr := LineTbl + 4;
        var LinesArr   := LineTbl + 4 + 4 * Integer(PairCount);
        if LinesArr + 2 * Integer(PairCount) > SecBase + Entry.Size then
          Continue;
        if (SegIdx = 0) or (SegIdx > Cardinal(Length(FSegmentVAs))) then
          Continue;
        for var P := 0 to PairCount - 1 do begin
          var Offs: Cardinal := PCardinal(OffsetsArr + 4 * P)^;
          var LineNum: Word := PWord(LinesArr + 2 * P)^;
          if (Offs = 0) or (LineNum = 0) then Continue;
          var Row := FindLineRow(SegOffsetToRva(SegIdx, Offs));
          if (Row >= 0) and ((Result[Row] < 0) or IsInModuleCode(Entry.ModIndex, SegIdx, Offs)) then
            Result[Row] := Entry.ModIndex;
        end;
      end;
    end;
  end;
end;

// ILineRecordProvider. Complete for the same reason SourceFileList is: the
// line table is parsed in full at load.
function TTD32FileReader.LineRecordTable(out Complete: Boolean): TLineRecordTable;
begin
  Complete := True;
  Result := Default(TLineRecordTable);
  SetLength(Result.Files, Length(FSourceFiles));
  for var I := 0 to High(FSourceFiles) do
    Result.Files[I].Name := FSourceFiles[I];

  // Module index -> position in Result.Units, filled as modules are met.
  var UnitOfModule := TDictionary<Integer, Integer>.Create;
  try
    var RowModules := LineRowModules;
    SetLength(Result.Records, Length(FLineRows));
    var LastModule := -1;
    var LastUnit := -1;
    for var I := 0 to High(FLineRows) do begin
      Result.Records[I].Rva       := FLineRows[I].Rva;
      Result.Records[I].FileIndex := FLineRows[I].FileId;
      Result.Records[I].Line      := FLineRows[I].Line;
      var Module := RowModules[I];
      // Neighbouring rows nearly always share a module: skip the dictionary.
      if Module <> LastModule then begin
        LastModule := Module;
        LastUnit   := -1;
        var UnitName: string;
        if (Module >= 0) and not UnitOfModule.TryGetValue(Module, LastUnit) and
           FModIndexUnit.TryGetValue(Word(Module), UnitName) and (UnitName <> '') then begin
          LastUnit := Length(Result.Units);
          Result.Units := Result.Units + [UnitName];
          UnitOfModule.Add(Module, LastUnit);
        end;
      end;
      Result.Records[I].UnitIndex := LastUnit;
    end;
  finally
    UnitOfModule.Free;
  end;
end;

// IRoutineRangeProvider. FProcs is sorted by start but not de-duplicated: the
// same procedure can be recorded by more than one symbol stream. Of the rows
// sharing a start the LAST is kept, because that is the one FindProcIndex --
// and so RvaToFunctionName / RvaToFunctionStart -- answers with.
function TTD32FileReader.RoutineRanges(out Complete: Boolean): TArray<TRoutineRange>;
begin
  Complete := True;
  SetLength(Result, Length(FProcs));
  var Count := 0;
  for var I := 0 to High(FProcs) do begin
    if (I < High(FProcs)) and (FProcs[I + 1].StartRva = FProcs[I].StartRva) then
      Continue;
    Result[Count] := Default(TRoutineRange);
    Result[Count].StartRva := FProcs[I].StartRva;
    Result[Count].EndRva   := FProcs[I].EndRva;
    Result[Count].Name     := FProcs[I].Name;
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

// ICodeMapWindowProvider. The three methods below answer for a part of the
// tables what LineRecordTable and RoutineRanges answer for the whole, from the
// same frozen arrays and by the same rules (the last row of those sharing a
// start; one line record per address), so that a code map built for one
// routine holds exactly what the whole map holds about it.
function TTD32FileReader.RoutineAtOrBelow(Rva: UInt64; out Routine: TRoutineRange;
  out HasNext: Boolean; out NextStart: UInt64): Boolean;
begin
  Routine   := Default(TRoutineRange);
  HasNext   := False;
  NextStart := 0;
  // The LAST row whose start is at or below the address: FProcs is sorted by
  // start, so among rows sharing a start that is the one RoutineRanges keeps.
  var Lo := 0;
  var Hi := High(FProcs);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FProcs[Mid].StartRva <= Rva then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  if Hi < 0 then
    Exit(False);
  Routine.StartRva := FProcs[Hi].StartRva;
  Routine.EndRva   := FProcs[Hi].EndRva;
  Routine.Name     := FProcs[Hi].Name;
  HasNext := Hi < High(FProcs);
  if HasNext then
    NextStart := FProcs[Hi + 1].StartRva;
  Result := True;
end;

function TTD32FileReader.LineRecordsIn(LoRva, HiRva: UInt64): TArray<TLineRecord>;
begin
  Result := nil;
  if HiRva <= LoRva then
    Exit;
  // First row at or above LoRva.
  var Lo := 0;
  var Hi := Length(FLineRows);
  while Lo < Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FLineRows[Mid].Rva < LoRva then
      Lo := Mid + 1
    else
      Hi := Mid;
  end;
  var Count := 0;
  while (Lo + Count < Length(FLineRows)) and (FLineRows[Lo + Count].Rva < HiRva) do
    Inc(Count);
  SetLength(Result, Count);
  for var I := 0 to Count - 1 do begin
    Result[I].Rva       := FLineRows[Lo + I].Rva;
    Result[I].FileIndex := FLineRows[Lo + I].FileId;
    Result[I].Line      := FLineRows[Lo + I].Line;
    Result[I].UnitIndex := -1;
  end;
end;

function TTD32FileReader.LineRecordFileCount: Integer;
begin
  Result := Length(FSourceFiles);
end;

function TTD32FileReader.RoutinesNamedLike(const Fragment: string): TArray<TRoutineRange>;
begin
  Result := nil;
  if Fragment = '' then
    Exit;
  for var I := 0 to High(FProcs) do begin
    // One per distinct start, the last row of each: as RoutineRanges.
    if (I < High(FProcs)) and (FProcs[I + 1].StartRva = FProcs[I].StartRva) then
      Continue;
    if Pos(Fragment, FProcs[I].Name) = 0 then
      Continue;
    var Range := Default(TRoutineRange);
    Range.StartRva := FProcs[I].StartRva;
    Range.EndRva   := FProcs[I].EndRva;
    Range.Name     := FProcs[I].Name;
    Result := Result + [Range];
  end;
end;

function TTD32FileReader.GetSourceFiles: TArray<string>;
// The distinct source files this reader knows, lowercased.
//
// This used to sweep the whole RVA->line table de-duplicating names, which was
// the only way to find them while every entry carried its own copy. The interned
// list IS that answer, already de-duplicated, so the sweep is gone: on a large
// image it walked millions of entries to produce a few thousand names.
//
// One boundary shifted with it: a file whose line pairs were all rejected as
// malformed is now listed, because interning happens when the file entry is
// read rather than when its first line survives. A file with no usable lines is
// still a file of this module, so listing it is not wrong.
begin
  SetLength(Result, Length(FSourceFiles));
  for var I := 0 to High(FSourceFiles) do
    Result[I] := AnsiLowerCase(FSourceFiles[I]);
end;

{ --------------------- TYPES / GLOBAL_TYPES section ---------------------

  Layout (Athens 36 -- empirically determined from TestTarget +
  SampleAppSingleExe, verified against JCL's older TD32 reader and
  Microsoft CodeView v4 conventions):

    +0  Version : UInt32 (= 1)
    +4  NumRecs : UInt32
    +8  Offsets : array[0..NumRecs-1] of UInt32 -- offset of each record
                  within the SECTION (i.e. relative to +0). Offsets and
                  the record area can be interleaved with the offset
                  table only by chance; in practice all offsets point
                  past the offset table.
    +8 + 4*NumRecs  Records:
        Each record:
          +0  cb       : UInt16  -- byte count of the record EXCLUDING this
                                    cb field. Total record size = cb + 2.
          +2  leafCode : UInt16  -- LF_* leaf, see jcl JclTD32.pas table:
              $0001 LF_MODIFIER, $0002 LF_POINTER, $0003 LF_ARRAY,
              $0004 LF_CLASS,    $0005 LF_STRUCTURE, $0007 LF_ENUM,
              $0008 LF_PROCEDURE, $0009 LF_MFUNCTION, $000A LF_VTSHAPE,
              $0201 LF_ARGLIST, $0204 LF_FIELDLIST,  $0207 LF_METHODLIST.
              $0030..$003A: Borland extensions (sub-records carried inside
              FIELDLIST entries from older Pascal-aware encodings).
          +4  payload  : (cb-2) bytes -- per-leaf decoding (see DecodeTypeRecord).

  Per-record payload layouts that we currently consume:

    LF_POINTER ($0002, payload 8 bytes):
      +0  attr   : UInt16
      +2  target : UInt32  -- TypeId (compiler-assigned) of the target

    LF_CLASS / LF_STRUCTURE ($0004 / $0005, payload 26 bytes):
      +0  count     : UInt16  -- number of fields in the FIELDLIST
      +2  fieldList : UInt32  -- TypeId of the LF_FIELDLIST record
      +6  property  : UInt16  -- packed property flags
      +8  derived   : UInt32  -- TypeId of LF_DERIVED list (0 if none)
      +12 vshape    : UInt32  -- TypeId of LF_VTSHAPE  (0 if none)
      +16 (4 bytes reserved, always zero so far)
      +20 nameIdx   : UInt32  -- NAMES-section index (Itanium-mangled)
      +24 size      : UInt16  -- instance size in bytes

    LF_ENUM ($0007, payload 18 bytes):
      +0  count     : UInt16
      +2  baseType  : UInt32  -- TypeId of the ordinal base
      +6  fieldList : UInt32  -- LF_FIELDLIST with LF_ENUMERATE sub-records
      +10 (4 bytes reserved)
      +14 nameIdx   : UInt32

    LF_PROCEDURE ($0008, payload 12 bytes):
      +0  retType   : UInt32
      +4  callConv  : UInt8
      +5  funcAttr  : UInt8
      +6  parmCount : UInt16
      +8  argList   : UInt32

  GDATA32 / BPREL32 records reference a TypeId. That TypeId is the
  RECORD-AREA OFFSET of the matching record (not the record index).
  FTypeIdToRecord maps the on-disk TypeId to the index in FTypes.

------------------------------------------------------------------------ }

procedure TTD32FileReader.ParseAllTypeTables;
begin
  SetLength(FTypes, 0);
  FTypeIdToRecord.Clear;
  FNameToTypeIdx.Clear;
  FNextSameName.Clear;
  for var I := 0 to Integer(FDirCount) - 1 do begin
    var E: TTD32DirectoryEntry;
    if not ReadDirectoryEntry(I, E) then Continue;
    if (E.SubType = SST_TYPES) or (E.SubType = SST_GLOBAL_TYPES) then
      ParseTypeTable(E);
  end;
  MarkObjectTypes;
  PopulateClassMembers;
end;

procedure TTD32FileReader.MarkObjectTypes;
const
  LF_BCLASS    = $0400;
  LF_MEMBER    = $0406;
  LF_VFUNCTAB  = $040A;
  NO_VMT       = -1;
  MAX_ANCESTRY = 64;
type
  TOrigin = record
    Root:           Integer;   // the type without an ancestor, -1 when the chain is broken
    VmtOffset:      Integer;   // of that type
    HasFieldAtZero: Boolean;
    HasFields:      Boolean;
  end;

  // The head of a field list names the VMT slot and the ancestor, in this order.
  procedure ReadHead(Fields: PByte; Len: Integer; out Pos, VmtOffset: Integer; out BaseId: Cardinal);
  begin
    Pos       := 0;
    VmtOffset := NO_VMT;
    BaseId    := 0;
    while Pos + 8 <= Len do begin
      if Fields[Pos] >= $F1 then
        Inc(Pos)
      else if PWord(Fields + Pos)^ = LF_VFUNCTAB then begin
        VmtOffset := PWord(Fields + Pos + 6)^;
        Inc(Pos, 8);
      end
      else if (PWord(Fields + Pos)^ = LF_BCLASS) and (BaseId = 0) then begin
        BaseId := PCardinal(Fields + Pos + 2)^;
        Inc(Pos, 12);
      end
      else
        Exit;
    end;
  end;

  // Fields come before methods and properties. A property is a member at offset 0
  // too, of the type of a property descriptor.
  procedure ReadFields(Fields: PByte; Len, Pos: Integer; var Origin: TOrigin);
  begin
    while (Pos + 18 <= Len) and (PWord(Fields + Pos)^ = LF_MEMBER) do begin
      var TypeId := PCardinal(Fields + Pos + 2)^;
      var Offset := PWord(Fields + Pos + 16)^;
      if (Offset <> 0) or not IsPropertyDescriptor(TypeId) then
        Origin.HasFields := True;
      if (Offset = 0) and not IsPropertyDescriptor(TypeId) then
        Origin.HasFieldAtZero := True;
      Inc(Pos, 18);
      while (Pos < Len) and (Fields[Pos] >= $F1) do
        Inc(Pos);
    end;
  end;

  function OriginOf(TypeIdx: Integer): TOrigin;
  begin
    Result := Default(TOrigin);
    Result.Root := -1;
    for var Depth := 0 to MAX_ANCESTRY do begin
      var Fields: PByte;
      var Len, Pos: Integer;
      var BaseId: Cardinal;
      if not GetTypeRecordPayload(FTypes[TypeIdx].FieldListId, Fields, Len) then
        Exit;
      ReadHead(Fields, Len, Pos, Result.VmtOffset, BaseId);
      if BaseId = 0 then begin
        ReadFields(Fields, Len, Pos, Result);
        Result.Root := TypeIdx;
        Exit;
      end;
      if not FTypeIdToRecord.TryGetValue(BaseId, TypeIdx) then
        Exit;
    end;
  end;

  // Only on what the records state: a type about which they are silent stays a
  // class, whose variables are references.
  function IsObjectOrigin(const Origin: TOrigin): Boolean;
  begin
    if Origin.Root < 0 then
      Exit(False);
    var RootName := FTypes[Origin.Root].Name;
    for var Known in ['TObject', 'IInterface', 'IUnknown'] do
      if SameText(RootName, Known) or RootName.EndsWith('@' + Known, True) then
        Exit(False);
    // Nothing of a class or an interface comes before its VMT.
    if Origin.HasFieldAtZero or (Origin.VmtOffset > 0) then
      Exit(True);
    // The VMT comes first in an object only when its first virtual method is
    // declared before any field; with fields it is a class without its ancestor.
    Result := (Origin.VmtOffset = 0) and not Origin.HasFields;
  end;

begin
  for var I := 0 to High(FTypes) do begin
    if I mod CANCEL_CHECK_RECORDS = 0 then
      RaiseIfCancelled;
    if (FTypes[I].Kind = tkClass) and IsObjectOrigin(OriginOf(I)) then
      FTypes[I].Kind := tkObject;
  end;
end;

function TTD32FileReader.IsPropertyDescriptor(TypeId: Cardinal): Boolean;
begin
  var Idx: Integer;
  Result := FTypeIdToRecord.TryGetValue(TypeId, Idx) and (FTypes[Idx].LeafCode = LF_PROPERTY);
end;

procedure TTD32FileReader.PopulateClassMembers;
var
  P: PByte;
  Len: Integer;
begin
  for var I := 0 to High(FTypes) do begin
    if I mod CANCEL_CHECK_RECORDS = 0 then
      RaiseIfCancelled;
    if FTypes[I].Kind in [tkClass, tkObject, tkStructure, tkEnum] then
      if FTypes[I].FieldListId >= $1000 then
        if GetTypeRecordPayload(FTypes[I].FieldListId, P, Len) then
          DecodeFieldList(FTypes[I], P, Len);
  end;
end;

procedure TTD32FileReader.DecodeFieldList(var Owner: TTD32TypeRecord;
  Payload: PByte; Len: Integer);
// Walks a LF_FIELDLIST payload, appending one TTD32TypeMember per LF_MEMBER
// (visible field). Other sub-record kinds are recognised so the cursor
// advances over them, but only fields populate Members today; methods,
// base-class refs, and the VMT table reference do not appear in the
// class-member view yet (separate milestones).
//
// Per-sub-record format (Athens 36, empirically):
//   LF_VFUNCTAB ($040A) -- 8 bytes:
//     leaf(2) pad(2) typeId(4)
//   LF_BCLASS   ($0400) -- 16 bytes + pad to 4-byte alignment:
//     leaf(2) typeId(4) attr(2) offset(4) pad
//   LF_MEMBER   ($0406) -- 16 byte fixed prefix + 2-byte numeric offset
//                          (variable numeric leaf, 2 bytes when < $8000)
//                          + pad to 4-byte alignment:
//     leaf(2) typeId(4) attr(2) nameIdx(4) reserved(4) offset(2) pad
//   LF_METHOD   ($0408) -- 12 bytes (no pad needed):
//     leaf(2) count(2) methodlistTypeId(4) nameIdx(4)
//   LF_ENUMERATE ($0403) -- variable: leaf(2) attr(2) value(numeric) nameIdx(4)
//   LF_STMEMBER ($0407) -- recognised, skipped for now
//   LF_NESTTYPE ($0409) -- recognised, skipped for now
//
// Pad markers $F1..$FF (CodeView padding) are skipped between records.
var
  Pos: Integer;
  M:   TTD32TypeMember;


  procedure SkipPadding;
  begin
    while (Pos < Len) and (Payload[Pos] >= $F1) do
      Inc(Pos);
  end;

begin
  Pos := 0;
  while Pos + 2 <= Len do begin
    SkipPadding;
    if Pos + 2 > Len then Break;
    var SubLeaf := PWord(Payload + Pos)^;
    case SubLeaf of
      $040A: begin // LF_VFUNCTAB
        Inc(Pos, 8);
      end;
      $0400: begin // LF_BCLASS -- base class.
        // leaf(2) + type(4) + attr(2) + offset(numeric, 2 if <$8000) + 2-pad.
        // Capture the parent class TypeId so GetClassMembers can surface
        // INHERITED fields, not just the leaf class's own.
        if (Owner.BaseClassId = 0) and (Pos + 6 <= Len) then
          Owner.BaseClassId := PCardinal(Payload + Pos + 2)^;
        Inc(Pos, 12);
      end;
      $0406: begin // LF_MEMBER -- a struct field, OR a Pascal property.
                   // Borland records both as LF_MEMBER and disambiguates
                   // by the member's offset: real fields land at the
                   // compiler-assigned struct offset, properties land
                   // at offset zero with their type pointing at a
                   // $0030..$003A property descriptor.
        if Pos + 16 > Len then Break;
        M := Default(TTD32TypeMember);
        M.TypeId := PCardinal(Payload + Pos + 2)^;
        M.Attr   := PWord(Payload + Pos + 6)^;
        var NameIdxLocal := PCardinal(Payload + Pos + 8)^;
        M.Name := DecodeFriendlyTypeName(ResolveNameByIndex(NameIdxLocal));
        var CursorAfterPrefix := Pos + 16;
        var OffsetValue: Int64;
        if not ReadNumericLeaf(Payload, Len, CursorAfterPrefix, OffsetValue) then
          Break;
        M.Offset := Cardinal(OffsetValue);
        // Walk modifier / property chains so the surfaced TypeName is
        // the actual underlying primitive / class name, not the
        // descriptor record's blank name.
        M.TypeName := GetTypeName(M.TypeId);
        // Detect property: offset=0 inside a class slot AND target
        // record is a tkModifier (Borland $0030..$003A property
        // descriptor). An object has a field there, whose type may be a
        // modifier as well.
        if (M.Offset = 0) and ((Owner.Kind = tkClass) or
           ((Owner.Kind = tkObject) and IsPropertyDescriptor(M.TypeId))) then begin
          var TgtIdx: Integer;
          if FTypeIdToRecord.TryGetValue(M.TypeId, TgtIdx) and
             (TgtIdx >= 0) and (TgtIdx < Length(FTypes)) and
             (FTypes[TgtIdx].Kind = tkModifier) then begin
            M.IsProperty := True;
            // Indexed (array) property: the descriptor carries a non-zero
            // index-args type at offset +6 (a u16). A plain scalar property
            // -- field- or getter-backed -- leaves it zero. Confirmed against
            // TestTarget: scalar PubCount/Caption have +6 = 0000, while the
            // indexed Item[Index] has +6 = B4B4. An indexed property cannot be
            // read without an index, so the variables view must not auto-call
            // its getter.
            // The index-args type is a u32, not a u16: a typeId whose low word
            // happened to be zero would otherwise read as "not indexed".
            if (FTypes[TgtIdx].PayloadPtr <> nil) and (FTypes[TgtIdx].PayloadLen >= 10) then
              M.IsIndexed := PCardinal(FTypes[TgtIdx].PayloadPtr + 6)^ <> 0;
            // $0035 property descriptor payload (22 bytes):
            //   +0  underlyingType : u32
            //   +4  accessKind     : u16  (4 = read backing field,
            //                              6 = read via getter method;
            //                              bit 0 set = Pascal `default`)
            //   +8  reserved       : u32  (zero)
            //   +12 reserved byte  : u8   (zero)
            //   +13 marker         : u8   ($80 -- variable-numeric tag)
            //   +14 payload        : u32  (field offset if kind=4,
            //                              else NAMES index of the
            //                              getter's fully-qualified
            //                              mangled name)
            //   +18 reserved       : u32  (zero)
            if (FTypes[TgtIdx].PayloadPtr <> nil) and
               (FTypes[TgtIdx].PayloadLen >= 18) then begin
              // accessKind is 16 bits. Reading 32 folded in the index-args
              // typeId that follows at +6, so for an INDEXED property the case
              // below never matched and the getter name was silently dropped -
              // every indexed property lost its TD32 getter binding. Bit 0
              // carries `default` and is masked out here; it is read on its own
              // right below.
              var Raw      := PWord(FTypes[TgtIdx].PayloadPtr + 4)^;
              var Kind     := Raw and $FFFE;
              M.IsDefaultProperty := (Raw and $0001) <> 0;
              var Payload14 := PCardinal(FTypes[TgtIdx].PayloadPtr + 14)^;
              case Kind of
                4: // field-backed: payload is the struct offset
                begin
                  M.Offset     := Payload14;
                  M.ReadsField := True;
                end;
                6: // method-backed: payload is the getter's NAMES index;
                   // resolve + demangle so ApplyDot can look up the
                   // method by name at call time.
                begin
                  M.GetterNameIdx := Payload14;
                  M.GetterName :=
                    DecodeFriendlyTypeName(ResolveNameByIndex(Payload14));
                end;
              end;
            end;
            // The underlying value type lives at payload+0 of the
            // descriptor; resolve TypeName through that.
            if (FTypes[TgtIdx].PayloadPtr <> nil) and
               (FTypes[TgtIdx].PayloadLen >= 4) then begin
              var BaseTid := PCardinal(FTypes[TgtIdx].PayloadPtr + 0)^;
              // Keep the exact return-type id so the property's kind/size can be
              // resolved deterministically later (M.TypeId still points at the
              // descriptor record, which is useless downstream).
              M.ReturnTypeId := BaseTid;
              var BaseName := GetTypeName(BaseTid);
              if BaseName <> '' then
                M.TypeName := BaseName;
            end;
          end;
        end;
        Owner.Members := Owner.Members + [M];
        Pos := CursorAfterPrefix;
      end;
      $0408: begin // LF_METHOD
        Inc(Pos, 12);
      end;
      $0407: begin // LF_STMEMBER
        Inc(Pos, 12);
      end;
      $0409: begin // LF_NESTTYPE -- recognised, skipped
        // Deliberately NOT used to detect nesting, and this is measured rather
        // than assumed: `DevTools\Td32NestTypeProbe` finds ZERO of these in
        // binaries that demonstrably contain class-nested types (0 relations in
        // cxLibraryRS29.bpl, whose table does carry
        // `TdxPopupMenuController@TPopupMenuKind`). Nesting is recoverable from
        // the type's RAW NAME instead -- see IsNestedTypeName.
        Inc(Pos, 12);
      end;
      $0403: begin // LF_ENUMERATE -- enum value
        // Borland layout (16 bytes incl. pad):
        //   leaf(2) attr(2) nameIdx(4) reserved(4) value(numeric)
        if Pos + 14 > Len then Break;
        M := Default(TTD32TypeMember);
        M.Attr   := PWord(Payload + Pos + 2)^;
        var NameIdxLocal := PCardinal(Payload + Pos + 4)^;
        M.Name := DecodeFriendlyTypeName(ResolveNameByIndex(NameIdxLocal));
        var Cursor := Pos + 12;
        var EnumValue: Int64;
        if not ReadNumericLeaf(Payload, Len, Cursor, EnumValue) then Break;
        M.Offset := Cardinal(EnumValue);
        Owner.Members := Owner.Members + [M];
        Pos := Cursor;
      end;
    else
      // Unknown sub-record. Advance conservatively by 4 bytes so we don't
      // get stuck; this also covers Borland's $0030..$003A extensions
      // until they are studied in depth.
      Inc(Pos, 4);
    end;
  end;
end;

function TTD32FileReader.DecodeFriendlyTypeName(const Mangled: string): string;
var
  Inner, Parent, Stripped: string;
begin
  Result := '';
  if Mangled = '' then Exit;
  Stripped := Mangled;
  // Athens 36 prefixes type-record names with Borland-specific markers that
  // the Itanium demangler does not understand: `_ZTRN...` (type record),
  // `_ZTIN...` (type info), `_ZTSN...` (type name string). Strip the
  // 2-letter discriminator so DemangleItanium can read the embedded
  // `_ZN...` form.
  if Stripped.StartsWith('_ZTR') or Stripped.StartsWith('_ZTI') or
     Stripped.StartsWith('_ZTS') or Stripped.StartsWith('_ZTV') or
     Stripped.StartsWith('_ZTT') then
    Stripped := '_Z' + Copy(Stripped, 5, MaxInt);
  if DemangleItanium(Stripped, Inner, Parent) then
    Exit(Inner);
  // dcc32 uses Borland mangling here too, so a member declared in a 32-bit
  // target arrives as @Unit@TClass@Method. Only the member's OWN name is
  // wanted -- the class it belongs to is already known from the record that
  // contains it -- so the innermost component is the answer, exactly as the
  // Itanium branch above returns Inner and discards Parent.
  if DemangleBorland(Mangled, Inner, Parent) then
    Exit(Inner);
  Result := Mangled;
end;

procedure TTD32FileReader.DecodeTypeRecord(var R: TTD32TypeRecord;
  LeafCode: Word; Payload, PayloadEnd: PByte);
begin
  R.LeafCode := LeafCode;
  R.Kind     := tkUnknown;
  case LeafCode of
    $0001: begin                                    // LF_MODIFIER
      // Standard CV: attr(2) modifiedType(4). Delphi rarely emits
      // const/volatile so we only record the underlying type and
      // expose it as a transparent passthrough through GetTypeName.
      R.Kind := tkModifier;
      if PayloadEnd - Payload >= 6 then
        R.BaseTypeId := PCardinal(Payload + 2)^;
    end;
    $0006: begin                                    // LF_UNION
      // count(2) fieldList(4) property(2) size(variable)
      R.Kind := tkUnion;
      if PayloadEnd - Payload >= 12 then begin
        R.FieldListId := PCardinal(Payload + 2)^;
        // Size at +8 (2-byte numeric leaf), name follows.
        R.Size := PWord(Payload + 8)^;
        if PayloadEnd - Payload >= 14 then
          R.NameIdx := PCardinal(Payload + 10)^;
      end;
    end;
    $000A: R.Kind := tkVtShape;
    $0012: R.Kind := tkVftPath;
    $0205: R.Kind := tkDerivedList;
    $0002: begin                                    // LF_POINTER
      R.Kind := tkPointer;
      if PayloadEnd - Payload >= 6 then
        R.BaseTypeId := PCardinal(Payload + 2)^;
    end;
    $0003: begin                                    // LF_ARRAY
      R.Kind := tkArray;
      // Standard CV layout:
      //   elemtype : u32   -- payload+0
      //   idxtype  : u32   -- payload+4
      //   size     : variable numeric leaf (byte count of the array)
      //   name     : NameIdx (Borland) at payload+10 when size fits in u16
      if PayloadEnd - Payload >= 12 then begin
        R.BaseTypeId := PCardinal(Payload + 0)^;
        // size at +8 (2-byte numeric leaf when < $8000), nameIdx at +10
        var SizeWord := PWord(Payload + 8)^;
        if SizeWord < $8000 then begin
          R.Size := SizeWord;
          if PayloadEnd - Payload >= 14 then
            R.NameIdx := PCardinal(Payload + 10)^;
        end;
      end;
    end;
    $0004, $0005: begin                             // LF_CLASS / LF_STRUCTURE
      if LeafCode = $0004 then R.Kind := tkClass
      else                     R.Kind := tkStructure;
      if PayloadEnd - Payload >= 26 then begin
        R.FieldListId := PCardinal(Payload + 2)^;
        R.NameIdx     := PCardinal(Payload + 20)^;
        R.Size        := PWord(Payload + 24)^;
      end;
    end;
    $0007: begin                                    // LF_ENUM
      R.Kind := tkEnum;
      if PayloadEnd - Payload >= 18 then begin
        R.BaseTypeId  := PCardinal(Payload + 2)^;
        R.FieldListId := PCardinal(Payload + 6)^;
        R.NameIdx     := PCardinal(Payload + 14)^;
      end;
    end;
    $0008: R.Kind := tkProcedure;
    $0009: begin                                    // LF_MFUNCTION
      // Member-function signature:
      //   retType    : u32  -- payload+0
      //   classType  : u32  -- payload+4 (owning class)
      //   thisType   : u32  -- payload+8 (`Self` parameter type)
      //   callConv   : u8   -- payload+12
      //   funcAttr   : u8   -- payload+13
      //   parmCount  : u16  -- payload+14
      //   argList    : u32  -- payload+16
      //   thisAdjust : i32  -- payload+20
      R.Kind := tkMFunction;
      if PayloadEnd - Payload >= 12 then
        R.BaseTypeId := PCardinal(Payload + 0)^; // return type
    end;
    $0201: R.Kind := tkArgList;
    $0204: R.Kind := tkFieldList;
    $0207: R.Kind := tkMethodList;
    // Borland-specific TYPES leaves in $0030..$003A encode Pascal-specific
    // type descriptors. Empirically (TestTarget + SampleApp):
    //   $0030 -- property descriptor (payload+0 = underlying property type)
    //   $0031 -- NAMED ordinal subrange. payload: base(u32) | nameIdx(u32)
    //            | lo(u32) | hi(u32) | size(u16). Used for ByteBool /
    //            WordBool / LongBool (named subranges over the bool base)
    //            and user `type TFoo = lo..hi`.
    //   $0032 -- set type; payload+0 = base type, payload+4 = element type.
    //   $0033 -- NAMED array (ShortString etc). payload: elem(u32) |
    //            count(u32) | nameIdx(u32) | flags. Used for ShortString
    //            (`array[0..N] of AnsiChar` with a declared name).
    //   $0034 -- method pointer (`procedure(...) of object`). payload+0 =
    //            referenced signature; the slot is pointer-sized.
    //   $0035 -- set over enum / subrange.
    //   $0036 -- managed-type wrapper -> RawByteString
    //   $0037 -- managed-type wrapper -> Variant
    //   $0038 -- class-reference / metaclass; payload+0 = referenced class.
    //   $0039 -- managed-type wrapper -> WideString
    //   $003A -- managed-type wrapper -> string (UnicodeString)
    //
    // $0036 / $0037 / $0039 / $003A are how Borland tags parameters /
    // locals of managed types: the 4-byte payload references a runtime
    // type-info record; it does NOT carry the public type name. The leaf
    // code itself is the discriminator.
    $0036: begin
      R.Kind := tkUnknown;
      R.Name := 'RawByteString';
    end;
    $0037: begin
      R.Kind := tkUnknown;
      R.Name := 'Variant';
    end;
    $0039: begin
      R.Kind := tkUnknown;
      R.Name := 'WideString';
    end;
    $003A: begin
      R.Kind := tkUnknown;
      R.Name := 'string';
    end;
    $0031: begin
      // Named subrange. Keep the declared type name (ByteBool / WordBool /
      // LongBool / user subrange) rather than unwrapping to the base int.
      R.Kind := tkUnknown;
      if PayloadEnd - Payload >= 8 then begin
        R.BaseTypeId := PCardinal(Payload + 0)^;
        R.NameIdx    := PCardinal(Payload + 4)^;
      end;
    end;
    $0033: begin
      // Named array (ShortString and friends). nameIdx at payload+8.
      R.Kind := tkUnknown;
      if PayloadEnd - Payload >= 12 then begin
        R.BaseTypeId := PCardinal(Payload + 0)^;
        R.NameIdx    := PCardinal(Payload + 8)^;
      end;
    end;
    $0034: begin
      // Method pointer (`procedure(...) of object`). No public type name
      // in the record; tag the kind so the value formatter can render a
      // nil slot as `nil` and a live slot as a code pointer.
      R.Kind := tkMethodPtr;
      if PayloadEnd - Payload >= 4 then
        R.BaseTypeId := PCardinal(Payload + 0)^;
    end;
    $0030: begin
      // NAMED SET type. payload: base(u32, the element ordinal/enum type)
      // | nameIdx(u32) | ... | size byte. Keep the set name (TManySet)
      // and the base enum so the value formatter can decode membership.
      R.Kind := tkSet;
      if PayloadEnd - Payload >= 8 then begin
        R.BaseTypeId := PCardinal(Payload + 0)^;
        R.NameIdx    := PCardinal(Payload + 4)^;
      end;
      if (PayloadEnd - Payload >= 11) then
        R.Size := (Payload + 10)^;   // set storage size in bytes
    end;
    $0032: begin
      // Borland array descriptor. Two flavors share this leaf:
      //   +0  elemType  : u32
      //   +4  idxType   : u32  ($0031 subrange for static; UInt prim for dynamic)
      //   +8  (unused)  : u32
      //   +12 size      : CV numeric leaf
      //   +N  elemCount : u16
      // STATIC `array[lo..hi] of T`: size is a direct u16 (< $8000), count at
      // +14. DYNAMIC `array of T`: size is an escaped numeric leaf (>= $8000,
      // value -1). For the dynamic descriptor keep the historic transparent
      // passthrough so a `^...` chain still renders as `^^Element`.
      var SizeWord: Word := 0;
      if PayloadEnd - Payload >= 14 then
        SizeWord := PWord(Payload + 12)^;
      if (PayloadEnd - Payload >= 16) and (SizeWord < $8000) then begin
        R.Kind       := tkArray;
        R.BaseTypeId := PCardinal(Payload + 0)^;
        R.IdxTypeId  := PCardinal(Payload + 4)^;
        R.Size       := SizeWord;
        R.ElemCount  := PWord(Payload + 14)^;
      end
      else begin
        R.Kind := tkModifier;   // dynamic-array descriptor: transparent
        if PayloadEnd - Payload >= 4 then
          R.BaseTypeId := PCardinal(Payload + 0)^;
      end;
    end;
    $0035, $0038: begin
      R.Kind := tkModifier;
      if PayloadEnd - Payload >= 4 then
        R.BaseTypeId := PCardinal(Payload + 0)^;
    end;
  end;
  // Skip the generic NameIdx pickup when we already supplied a hard-
  // coded managed-type name above; the descriptor record has no
  // NameIdx field of its own.
  if R.Name = '' then
    R.Name := DecodeFriendlyTypeName(ResolveNameByIndex(R.NameIdx));
end;

procedure TTD32FileReader.RegisterTypeName(const Key: string; TypeIdx: Integer);
begin
  var First: Integer;
  if not FNameToTypeIdx.TryGetValue(Key, First) then begin
    FNameToTypeIdx.Add(Key, TypeIdx);
    Exit;
  end;
  // Second behind the first, the newest right after it: the order is of no
  // consequence, both a size match and its fallback look at all of them.
  var Next: Integer;
  if FNextSameName.TryGetValue(First, Next) then
    FNextSameName.Add(TypeIdx, Next);
  FNextSameName.AddOrSetValue(First, TypeIdx);
end;

procedure TTD32FileReader.ParseTypeTable(const Entry: TTD32DirectoryEntry);
begin
  var Base := FTd32Base + Entry.Offset;
  if (Base < FDebugBase) or (Base + Entry.Size > FDebugEnd) then Exit;
  if Entry.Size < 8 then Exit;
  var NumRecs := PCardinal(Base + 4)^;
  if NumRecs = 0 then Exit;
  var OffTbl: PByte := Base + 8;
  if 8 + UInt64(NumRecs) * 4 > Entry.Size then Exit;
  // TypeId encoding (Athens 36, empirically): sequential record index
  // biased by $1000 (CodeView convention).
  //   TypeId = $1000 + recordIndexInSection
  // TypeIds < $1000 are reserved for predefined primitives (Integer /
  // Cardinal / Boolean / ...) which do NOT live in the type table.
  // GetTypeName for those falls through to '' until a primitive table
  // is added.
  var IndexOffset := Length(FTypes);
  SetLength(FTypes, IndexOffset + Integer(NumRecs));
  for var I := 0 to Integer(NumRecs) - 1 do begin
    if I mod CANCEL_CHECK_RECORDS = 0 then
      RaiseIfCancelled;
    var OffWithinSection := PCardinal(OffTbl + I * 4)^;
    if OffWithinSection + 4 > Entry.Size then Continue;
    var Rec := Base + OffWithinSection;
    var Cb := PWord(Rec)^;
    if (Cb < 2) or (OffWithinSection + 2 + UInt64(Cb) > Entry.Size) then Continue;
    var LeafCode := PWord(Rec + 2)^;
    var R: TTD32TypeRecord;
    R := Default(TTD32TypeRecord);
    R.Index      := IndexOffset + I;
    R.PayloadPtr := Rec + 4;
    R.PayloadLen := Integer(Cb) - 2;
    DecodeTypeRecord(R, LeafCode, Rec + 4, Rec + 2 + Cb);
    FTypes[IndexOffset + I] := R;
    // Globally-unique TypeId across all TYPE sections. Bias by IndexOffset
    // so records from a second SST_TYPES section do not collide with the
    // first section's $1000+I keys. BPREL32 TypeIndex references appear
    // to be GLOBALLY biased too (TestTarget covers this -- the same TypeId
    // values seen in BPREL32 records match the post-bias entries).
    var TypeId: Cardinal := $1000 + Cardinal(IndexOffset) + Cardinal(I);
    if not FTypeIdToRecord.ContainsKey(TypeId) then
      FTypeIdToRecord.Add(TypeId, IndexOffset + I);
    if R.Name <> '' then begin
      var Key := AnsiLowerCase(R.Name);
      RegisterTypeName(Key, IndexOffset + I);
      // dcc32 stores a type's name Borland-mangled (@Unit@TWidget). Callers
      // hold the SOURCE name -- from a runtime VMT, from the RSM, or from a
      // user's watch expression -- so index the demangled form as well.
      // Registering both is what lets GetTypeName present the clean name
      // without breaking every lookup keyed on the stored one.
      var Inner, Parent: string;
      if DemangleBorland(R.Name, Inner, Parent) then begin
        var Plain := Inner;
        if Parent <> '' then
          Plain := Parent + '.' + Inner;
        var PlainKey := AnsiLowerCase(Plain);
        if (PlainKey <> Key) and not FNameToTypeIdx.ContainsKey(PlainKey) then
          FNameToTypeIdx.Add(PlainKey, IndexOffset + I);
      end;
    end;
  end;
end;

// Built-in Borland TD32 primitive TypeIds (TypeId < $1000). Empirically
// derived from TestTarget + SampleApp globals. The hex value encodes the
// primitive directly; there is no record in the TYPES table for these.
function PrimitiveTypeName(TypeId: Cardinal): string;
begin
  case TypeId of
    $0004: Result := 'Currency';
    $0010: Result := 'ShortInt';
    $0020: Result := 'Byte';
    $0030: Result := 'Boolean';
    $0040: Result := 'Single';
    $0041: Result := 'Double';      // also covers Extended (= Double on Win64)
                                    // and the TDateTime / Real aliases, which
                                    // TD32 does not distinguish -- only the
                                    // debuggee's live RTTI, or the .rsm type
                                    // table, can recover those names
    $0042: Result := 'Extended';    // 32-bit only: a genuine 10-byte x87 type,
                                    // which on Win64 collapses into $0041
    $0044: Result := 'Real48';      // the pre-8087 6-byte Borland software float.
                                    // Measured on BOTH bitnesses (Td32AliasProbe
                                    // on TestTarget Win32/Win64: `R48: Real48`
                                    // is id $0044 in each). Unlike TDateTime it
                                    // is a distinct primitive, not a Double
                                    // alias, so the name IS recoverable here.
    $0061: Result := 'AnsiChar';
    $0071: Result := 'Char';        // = WideChar on Win64
    $0072: Result := 'SmallInt';
    $0073: Result := 'Word';
    $0074: Result := 'Integer';     // = LongInt
    $0075: Result := 'Cardinal';    // = LongWord / UInt32
    $0076: Result := 'Int64';       // = NativeInt on Win64
    $0077: Result := 'UInt64';      // = NativeUInt on Win64
  else
    Result := '';
  end;
end;

function TTD32FileReader.GetParentClassName(const ClassName: string;
  out Parent: string): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  Parent := '';
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(ClassName), Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  if FTypes[Idx].BaseClassId < $1000 then Exit;
  Parent := GetTypeName(FTypes[Idx].BaseClassId);
  Result := Parent <> '';
end;

function TTD32FileReader.ArrayDimLowBound(IdxTypeId: Cardinal): Integer;
var
  Idx: Integer;
begin
  Result := 0;
  if IdxTypeId < $1000 then Exit;
  if not FTypeIdToRecord.TryGetValue(IdxTypeId, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  if FTypes[Idx].LeafCode <> $0031 then Exit;
  // $0031 subrange index: lo is a 2-byte numeric leaf at payload+8.
  if (FTypes[Idx].PayloadPtr <> nil) and (FTypes[Idx].PayloadLen >= 10) then
    Result := SmallInt(PWord(FTypes[Idx].PayloadPtr + 8)^);
end;

function TTD32FileReader.ArrayElemByteSize(TypeId: Cardinal): Integer;
var
  Idx: Integer;
begin
  Result := 0;
  if TypeId >= $1000 then begin
    if FTypeIdToRecord.TryGetValue(TypeId, Idx) and (Idx >= 0) and (Idx < Length(FTypes)) then
      Result := Integer(FTypes[Idx].Size);
    Exit;
  end;
  // Predefined primitive ids (CodeView): size by class.
  case TypeId of
    $10, $20, $68, $69, $30:           Result := 1;  // Int8/UInt8/Bool8/(Ansi)Char
    $11, $21, $70, $71, $72, $73:      Result := 2;  // Int16/UInt16/WideChar
    $12, $22, $74, $75:                Result := 4;  // Int32/UInt32/Integer/Cardinal
    $13, $23, $76, $77:                Result := 8;  // Int64/UInt64
    $04:                               Result := 8;  // Currency (scaled Int64)
    $40:                               Result := 4;  // Single
    $41:                               Result := 8;  // Double
    // $42 appears ONLY in 32-bit output -- on Win64 `Extended` is a true alias of
    // `Double` and the compiler emits $41 -- so it is unconditionally the 10-byte
    // x87 type. It used to report 8, the width of the value SLOT, which made
    // `array of Extended` stride short by 2 bytes per element. The value slot is
    // not this function's concern: ReadValueSlotRaw narrows wide floats to Double
    // bits, and TypeSizeById's only size-sensitive consumers are set and record
    // returns, neither of which a float can be.
    $42:                               Result := 10; // Extended (x87, 32-bit only)
    $44:                               Result := 6;  // Real48
  else
    Result := 0;
  end;
end;

function TTD32FileReader.DescribeTypeChain(TypeId: Cardinal): string;
var
  Idx: Integer;
begin
  Result := '';
  for var Depth := 0 to 8 do begin
    if TypeId < $1000 then
      Exit(Result + Format('[prim $%x = %s]', [TypeId, PrimitiveTypeName(TypeId)]));
    if not FTypeIdToRecord.TryGetValue(TypeId, Idx) or (Idx < 0) or (Idx >= Length(FTypes)) then
      Exit(Result + Format('[$%x = <not found>]', [TypeId]));
    Result := Result + Format('[$%x leaf=$%x kind=%d size=%d name="%s"] -> ',
      [TypeId, FTypes[Idx].LeafCode, Ord(FTypes[Idx].Kind), FTypes[Idx].Size, FTypes[Idx].Name]);
    if FTypes[Idx].BaseTypeId = 0 then Exit;
    TypeId := FTypes[Idx].BaseTypeId;
  end;
end;

function TTD32FileReader.GetTypeName(TypeId: Cardinal): string;
const
  NO_TYPE_ID = 0;
  VOID_ID    = 3;
var
  Idx, TgtIdx: Integer;
begin
  // Compiler-predefined primitives live in the TypeId range below $1000
  // and are NOT stored in the type table. Decode them via the static
  // table; fall through to the record-table lookup otherwise.
  if TypeId < $1000 then
    Exit(PrimitiveTypeName(TypeId));
  Result := '';
  if not FTypeIdToRecord.TryGetValue(TypeId, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  Result := FTypes[Idx].Name;
  // dcc32 mangles type names too, so a 32-bit target would otherwise show
  // `@Testtargetcore@TWidget` where a 64-bit one shows `TWidget`. Both forms
  // are registered in the name index above, so presenting the clean one here
  // costs no lookup.
  if Result.StartsWith('@') then begin
    var Inner, Parent: string;
    if DemangleBorland(Result, Inner, Parent) then begin
      if Parent <> '' then
        Result := Parent + '.' + Inner
      else
        Result := Inner;
    end;
  end;
  // LF_MODIFIER is a transparent qualifier wrapper -- transparently
  // unwrap to the underlying type so callers see `Integer`, not the
  // empty modifier record name.
  if (Result = '') and (FTypes[Idx].Kind = tkModifier) then
    Exit(GetTypeName(FTypes[Idx].BaseTypeId));
  // Method pointer (`procedure(...) of object`) carries no public type
  // name. Surface a generic procedural label so the value formatter can
  // detect a nil slot and the variables view shows a real type instead
  // of the raw `@[rbp+N]` placeholder.
  if (Result = '') and (FTypes[Idx].Kind = tkMethodPtr) then
    Exit('procedure of object');
  var MinValue, MaxValue: Int64;
  if (Result = '') and TryRangeOf(FTypes[Idx], MinValue, MaxValue) then
    Exit(Format('%d..%d', [MinValue, MaxValue]));
  // Unnamed set -- compose `set of <Element>` from the base type.
  if (Result = '') and (FTypes[Idx].Kind = tkSet) then begin
    var Elem := GetTypeName(FTypes[Idx].BaseTypeId);
    if Elem = '' then Elem := '<unknown>';
    Exit('set of ' + Elem);
  end;
  if (Result = '') and (FTypes[Idx].Kind = tkArray) then begin
    // Unnamed array. Borland nests one $0032 record per dimension via the
    // element type; flatten them into a single Pascal label
    // `array[lo1..hi1, lo2..hi2, ...] of Elem` using the per-dim element
    // count and the index subrange's lower bound.
    var Dims := '';
    var ElemId: Cardinal := 0;
    var CurIdx := Idx;
    var Guard := 0;
    var Ok := True;
    while (CurIdx >= 0) and (CurIdx < Length(FTypes)) and
          (FTypes[CurIdx].Kind = tkArray) and (Guard < 16) do begin
      Inc(Guard);
      var Cnt := FTypes[CurIdx].ElemCount;
      if Cnt = 0 then begin
        // Standard CV $0003 path carries only byte size; derive the count.
        var ElemSz := ArrayElemByteSize(FTypes[CurIdx].BaseTypeId);
        if ElemSz > 0 then
          Cnt := FTypes[CurIdx].Size div Cardinal(ElemSz);
      end;
      if Cnt = 0 then begin
        Ok := False;
        Break;
      end;
      var Lo := ArrayDimLowBound(FTypes[CurIdx].IdxTypeId);
      if Dims <> '' then Dims := Dims + ', ';
      Dims := Dims + Format('%d..%d', [Lo, Lo + Integer(Cnt) - 1]);
      ElemId := FTypes[CurIdx].BaseTypeId;
      var NextIdx: Integer;
      if not FTypeIdToRecord.TryGetValue(ElemId, NextIdx) then
        NextIdx := -1;
      CurIdx := NextIdx;
    end;
    if Ok and (Dims <> '') and (ElemId <> 0) then begin
      var ElemName := GetTypeName(ElemId);
      if ElemName = '' then ElemName := '<unknown>';
      Result := Format('array[%s] of %s', [Dims, ElemName]);
    end
    else begin
      var Elem := GetTypeName(FTypes[Idx].BaseTypeId);
      if Elem = '' then Elem := '<unknown>';
      if FTypes[Idx].Size > 0 then
        Result := Format('array[0..%d] of %s', [FTypes[Idx].Size - 1, Elem])
      else
        Result := 'array of ' + Elem;
    end;
  end;
  if (Result = '') and (FTypes[Idx].Kind = tkPointer) then begin
    // Unnamed pointer -- look up the target type. In Delphi a "class
    // reference" variable (`Foo: TFoo`) is encoded as a pointer to the
    // class instance record, so the user-facing type is the class name
    // without a leading `^`. Pointers to records / primitives keep the
    // `^TName` shape per the Delphi syntax for pointer types.
    var Target := GetTypeName(FTypes[Idx].BaseTypeId);
    if (Target = '') and (FTypes[Idx].BaseTypeId in [NO_TYPE_ID, VOID_ID]) then
      Exit('Pointer');
    if Target <> '' then begin
      var IsClassRef := False;
      if FTypeIdToRecord.TryGetValue(FTypes[Idx].BaseTypeId, TgtIdx)
         and (TgtIdx >= 0) and (TgtIdx < Length(FTypes)) then
        IsClassRef := FTypes[TgtIdx].Kind = tkClass;
      if IsClassRef then
        Result := Target
      else
        Result := '^' + Target;
    end;
  end;
end;

function TTD32FileReader.GetTypeRecord(TypeId: Cardinal;
  out Rec: TTD32TypeRecord): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  if FTypeIdToRecord.TryGetValue(TypeId, Idx) and
     (Idx >= 0) and (Idx < Length(FTypes)) then begin
    Rec := FTypes[Idx];
    Result := True;
  end;
end;

function TTD32FileReader.DiagSignature(Rva: UInt64; out CallConv: Byte; out Mangled: string): Boolean;
begin
  CallConv := 0;
  Mangled  := '';
  var ProcIdx := FindProcIndex(Rva);
  var Signature: TTD32Signature;
  if not TryGetSignature(ProcIdx, Signature) then
    Exit(False);
  CallConv := Signature.CallConv;
  Mangled  := ResolveNameByIndex(FProcs[ProcIdx].NameIdx);
  Result   := True;
end;

function TTD32FileReader.DiagResolveName(Idx: Cardinal): string;
begin
  Result := ResolveNameByIndex(Idx);
end;

function TTD32FileReader.FindTypeByName(const Name: string;
  out Rec: TTD32TypeRecord): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  if FNameToTypeIdx.TryGetValue(AnsiLowerCase(Name), Idx) and
     (Idx >= 0) and (Idx < Length(FTypes)) then begin
    Rec := FTypes[Idx];
    Result := True;
  end;
end;

function TTD32FileReader.GetTypeRecordPayload(TypeId: Cardinal;
  out Payload: PByte; out Len: Integer): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  Payload := nil;
  Len := 0;
  if not FTypeIdToRecord.TryGetValue(TypeId, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  Payload := FTypes[Idx].PayloadPtr;
  Len     := FTypes[Idx].PayloadLen;
  Result  := (Payload <> nil) and (Len > 0);
end;

function TTD32FileReader.TryRangeOf(const Rec: TTD32TypeRecord; out MinValue, MaxValue: Int64): Boolean;
// $0031: base(u32) | name(u32) | low | high | size(u16), the bounds as numeric
// leaves. A subrange of an enumeration or of a character is not an integer.
const
  LF_DELPHI_SUBRANGE = $0031;
  FIRST_BOUND        = 8;
  FIRST_INTEGER_ID   = $0072;   // SmallInt .. UInt64
  LAST_INTEGER_ID    = $0077;
  BYTE_ID            = $0020;
  SHORTINT_ID        = $0010;
begin
  MinValue := 0;
  MaxValue := 0;
  if (Rec.LeafCode <> LF_DELPHI_SUBRANGE) or (Rec.PayloadPtr = nil) then
    Exit(False);
  if not (Rec.BaseTypeId in [SHORTINT_ID, BYTE_ID, FIRST_INTEGER_ID..LAST_INTEGER_ID]) then
    Exit(False);
  var At := FIRST_BOUND;
  Result := ReadNumericLeaf(Rec.PayloadPtr, Rec.PayloadLen, At, MinValue) and
    ReadNumericLeaf(Rec.PayloadPtr, Rec.PayloadLen, At, MaxValue) and (MinValue <= MaxValue);
end;

function TTD32FileReader.TryIntegerRange(const TypeName: string; out MinValue, MaxValue: Int64): Boolean;
begin
  MinValue := 0;
  MaxValue := 0;
  var Idx: Integer;
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) or (Idx < 0) or (Idx >= Length(FTypes)) then
    Exit(False);
  Result := TryRangeOf(FTypes[Idx], MinValue, MaxValue);
end;

function TTD32FileReader.GetTypeSize(const TypeName: string;
  out Size: Integer): Boolean;
var
  Idx: Integer;
begin
  Size   := 0;
  Result := False;
  if TypeName = '' then Exit;
  // Pointer-sized families: class instance, interface, string handle,
  // dyn-array handle, raw pointer.
  if (TypeName[1] = '^') or SameText(TypeName, 'Pointer') or
     ((Length(TypeName) >= 2) and (TypeName[1] = 'I') and
      CharInSet(TypeName[2], ['A'..'Z'])) then begin
    Size := Integer(PointerBytes);
    Exit(True);
  end;
  // Named record / structure / class: exact byte size from the TYPES
  // record (LF_CLASS / LF_STRUCTURE store Size at decode time).
  if FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) and
     (Idx >= 0) and (Idx < Length(FTypes)) and (FTypes[Idx].Size > 0) then begin
    Size := Integer(FTypes[Idx].Size);
    Exit(True);
  end;
end;

function TTD32FileReader.GetClassMembers(const TypeName: string;
  out Members: TArray<TClassMember>; PreferInstanceSize: Integer): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  SetLength(Members, 0);
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) then begin
    // Compiler-generated closure / helper types: the source, the runtime VMT
    // ClassName and the RSM all use `$` (e.g. `Foo$ActRec`), but TD32's demangled
    // type name uses `_` (the Itanium-mangled form, `Foo_ActRec`). Retry with
    // `$`->`_` so a `$`-named class from the VMT/RSM resolves against TD32 too --
    // this is what lets closure captured fields come from TD32 (and thus a BPL),
    // not only the mono `.rsm`.
    if not (TypeName.Contains('$') and
            FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName.Replace('$', '_')), Idx)) then
      Exit;
  end;
  // Two classes can share a bare name (Data.DB.TFields vs the nested
  // System.Classes.TFieldsCache.TFields). FNameToTypeIdx kept only the first,
  // so a caller holding the OBJECT's real instance size (read from its VMT) can
  // pin the right record: scan every same-named class type for the one whose
  // declared Size matches. This is the object's actual size, not a guess; the
  // only case it cannot separate is two records with identical name AND size,
  // which TD32 leaves indistinguishable (it records neither VMT nor unit).
  if PreferInstanceSize > 0 then begin
    // The object's runtime vmtInstanceSize counts the 8-byte VMT self-pointer;
    // the TD32 LF_CLASS Size does not always (observed: Data.DB.TFields is 72 at
    // runtime, 64 in TD32). Accept either, preferring an exact match, so the
    // record is still pinned deterministically to the object's real class.
    // The tolerance is the target's own pointer, so 4 on a 32-bit one.
    var PtrSize := 4;
    if FPe32Plus then
      PtrSize := 8;
    var Chosen := -1;
    var I := Idx;
    repeat
      var Sz := Integer(FTypes[I].Size);
      if (FTypes[I].Kind <> tkEnum) and (Sz = PreferInstanceSize) then begin
        Chosen := I;
        Break;   // exact match wins outright
      end;
      if (FTypes[I].Kind <> tkEnum) and (Sz = PreferInstanceSize - PtrSize) then
        Chosen := I;
    until not FNextSameName.TryGetValue(I, I);
    if Chosen >= 0 then
      Idx := Chosen;
  end;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // For enums we don't surface members through IClassMemberProvider;
  // they go via IEnumInfoProvider instead.
  if FTypes[Idx].Kind = tkEnum then Exit;
  // Collect base-class members FIRST (so inherited fields appear above the
  // leaf's own), walking the LF_BCLASS chain. Guard against cycles / depth.
  AppendClassMembersByIdx(Idx, Members, 0);
  Result := Length(Members) > 0;
end;

procedure TTD32FileReader.AppendClassMembersByIdx(Idx: Integer;
  var Members: TArray<TClassMember>; Depth: Integer);
begin
  if (Depth > 16) or (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // Base class first -> inherited fields precede the leaf's own.
  var BaseId := FTypes[Idx].BaseClassId;
  if BaseId >= $1000 then begin
    var BIdx: Integer;
    if FTypeIdToRecord.TryGetValue(BaseId, BIdx) then
      AppendClassMembersByIdx(BIdx, Members, Depth + 1);
  end;
  for var I := 0 to High(FTypes[Idx].Members) do
    Members := Members + [ClassMemberAt(Idx, I)];
end;

function TTD32FileReader.ClassMemberAt(TypeIdx, MemberIdx: Integer): TClassMember;
begin
  var Source := FTypes[TypeIdx].Members[MemberIdx];
  Result := Default(TClassMember);
  Result.Name        := Source.Name;
  Result.TypeName    := Source.TypeName;
  Result.FieldOffset := Integer(Source.Offset);
  if Source.IsProperty then
    Result.Kind := cmkProperty
  else
    Result.Kind := cmkField;
  Result.TypeId            := Integer(Source.TypeId);
  Result.GetterName        := Source.GetterName;
  Result.IsIndexed         := Source.IsIndexed;
  Result.ReadsField        := Source.ReadsField;
  Result.IsDefaultProperty := Source.IsDefaultProperty;
  Result.DeclClass         := FTypes[TypeIdx].Name;
  if (Source.GetterNameIdx <> 0) and IsGenericClassName(Result.DeclClass) then
    Result.GetterSymbol := ResolveNameByIndex(Source.GetterNameIdx);
  // The effective type id is the property's RETURN-type id when present
  // (TypeId for a property still points at the descriptor record), else the
  // field's own type id. Resolve kind/size from that exact id -- deterministic
  // where same-named types would otherwise collide.
  var EffId := Source.ReturnTypeId;
  if EffId = 0 then
    EffId := Source.TypeId;
  Result.TypeKind := TypeKindById(EffId);
  Result.TypeSize := TypeSizeById(EffId);
end;

function TTD32FileReader.GenericTypesOf(const ClassName: string): TArray<Integer>;
begin
  TMonitor.Enter(FGenericTypesLock);
  try
    if FGenericTypes = nil then begin
      var Index := TDictionary<string, TArray<Integer>>.Create;
      for var I := 0 to High(FTypes) do begin
        if (FTypes[I].Kind <> tkClass) or (FTypes[I].NameIdx = 0) or not IsGenericClassName(FTypes[I].Name) then
          Continue;
        var Key := ClassNameKey(FTypes[I].Name);
        var Known: TArray<Integer>;
        if not Index.TryGetValue(Key, Known) then
          Known := nil;
        Index.AddOrSetValue(Key, Known + [I]);
      end;
      FGenericTypes := Index;
    end;
    if not FGenericTypes.TryGetValue(ClassNameKey(ClassName), Result) then
      Result := nil;
  finally
    TMonitor.Exit(FGenericTypesLock);
  end;
end;

class function TTD32FileReader.LinkNameIsMethodOf(const RoutineLinkName, TypeLinkName: string): Boolean;

  // `7GetItemEx`, `C3Ev`: one component, then the end of the nested name.
  function IsOneItaniumComponent(const Rest: string): Boolean;
  begin
    if Rest = '' then
      Exit(False);
    if CharInSet(Rest.Chars[0], ['C', 'D']) then
      Exit((Length(Rest) > 2) and (Rest.Chars[2] = 'E'));
    var Pos := 0;
    var Len := 0;
    while (Pos < Length(Rest)) and CharInSet(Rest.Chars[Pos], ['0'..'9']) and (Len < Length(Rest)) do begin
      Len := Len * 10 + Ord(Rest.Chars[Pos]) - Ord('0');
      Inc(Pos);
    end;
    Result := (Len > 0) and (Pos + Len < Length(Rest)) and CharInSet(Rest.Chars[Pos + Len], ['E', 'I']);
  end;

begin
  if TypeLinkName.StartsWith('@') then begin
    if not RoutineLinkName.StartsWith(TypeLinkName + '@') then
      Exit(False);
    var Rest := RoutineLinkName.Substring(Length(TypeLinkName) + 1);
    var SignatureAt := Rest.IndexOf('$');
    Exit((SignatureAt >= 0) and (Rest.Substring(0, SignatureAt).IndexOf('@') < 0));
  end;
  // `_ZTRN...E` names the type record; the routine carries the plain `_ZN...`.
  var Stem := TypeLinkName;
  if Stem.StartsWith('_ZT') then
    Stem := '_Z' + Stem.Substring(4);
  if not Stem.StartsWith('_ZN') or not Stem.EndsWith('E') then
    Exit(False);
  Stem := Stem.Substring(0, Length(Stem) - 1);
  Result := RoutineLinkName.StartsWith(Stem) and IsOneItaniumComponent(RoutineLinkName.Substring(Length(Stem)));
end;

function TTD32FileReader.GetGenericClassMembers(const ClassName: string; const MethodRvas: TArray<UInt64>;
  InstanceSize: Integer; out Members: TArray<TClassMember>): Boolean;

  function TypeDeclaringAnyOf(const Candidates: TArray<Integer>): Integer;
  begin
    for var MethodRva in MethodRvas do begin
      var ProcIdx := FindProcIndex(MethodRva);
      if (ProcIdx < 0) or (FProcs[ProcIdx].StartRva <> MethodRva) then
        Continue;
      var RoutineLinkName := ResolveNameByIndex(FProcs[ProcIdx].NameIdx);
      for var Candidate in Candidates do
        if LinkNameIsMethodOf(RoutineLinkName, ResolveNameByIndex(FTypes[Candidate].NameIdx)) then
          Exit(Candidate);
    end;
    Result := -1;
  end;

  // Without a routine to go by, only a single instantiation of that size is
  // one that can be named.
  function OnlyOneOfThatSize(const Candidates: TArray<Integer>): Integer;
  begin
    Result := -1;
    for var Candidate in Candidates do begin
      if (InstanceSize > 0) and (Integer(FTypes[Candidate].Size) <> InstanceSize) then
        Continue;
      if (Result >= 0) and (FTypes[Result].NameIdx <> FTypes[Candidate].NameIdx) then
        Exit(-1);
      Result := Candidate;
    end;
  end;

begin
  Members := nil;
  var Candidates := GenericTypesOf(ClassName);
  if Candidates = nil then
    Exit(False);
  var Found := TypeDeclaringAnyOf(Candidates);
  if Found < 0 then
    Found := OnlyOneOfThatSize(Candidates);
  if Found < 0 then
    Exit(False);
  for var I := 0 to High(FTypes[Found].Members) do
    Members := Members + [ClassMemberAt(Found, I)];
  Result := True;
end;

function TTD32FileReader.FindRoutineByLinkName(const LinkName: string; out Rva: UInt64): Boolean;
const
  BORLAND_SIGNATURE = '$q';

  // dcc32 names a property's getter without the signature its symbol carries:
  // `@...@GetItem` for `@...@GetItem$qqri`.
  function IsSymbolOf(const RoutineLinkName: string): Boolean;
  begin
    Result := (RoutineLinkName = LinkName) or RoutineLinkName.StartsWith(LinkName + BORLAND_SIGNATURE);
  end;

begin
  Rva := 0;
  Result := False;
  var Complete := LinkName;
  if LinkName.StartsWith('@') and (LinkName.LastIndexOf(BORLAND_SIGNATURE) < LinkName.LastIndexOf('@')) then
    Complete := LinkName + BORLAND_SIGNATURE + 'qrv';
  var Inner, Parent: string;
  if not DemangleItanium(Complete, Inner, Parent) and not DemangleBorland(Complete, Inner, Parent) then
    Exit;
  var Friendly := Inner;
  if Parent <> '' then
    Friendly := Parent + '.' + Inner;
  // The readable name first: it is already decoded for every routine, the link
  // name would have to be read out of the names table for each.
  for var I := 0 to High(FProcs) do
    if (FProcs[I].Name = Friendly) and IsSymbolOf(ResolveNameByIndex(FProcs[I].NameIdx)) then begin
      Rva := FProcs[I].StartRva;
      Exit(True);
    end;
end;

function TTD32FileReader.TypeKindById(TypeId: Cardinal; Depth: Integer): Byte;
var
  Idx: Integer;
begin
  Result := 0;
  // Primitives (id < $1000) have canonical, collision-free names; leave them to
  // the name path (which also routes float -> XMM). Only the named-type space is
  // ambiguous, and that is exactly what FTypeIdToRecord disambiguates.
  if (TypeId < $1000) or (Depth > 8) then Exit;
  if not FTypeIdToRecord.TryGetValue(TypeId, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // Follow one alias/modifier level to the underlying type (e.g.
  // `type NullableInteger = type Variant`), mirroring GetTypeName.
  if (FTypes[Idx].Kind = tkModifier) and (FTypes[Idx].BaseTypeId <> 0) then
    Exit(TypeKindById(FTypes[Idx].BaseTypeId, Depth + 1));
  case FTypes[Idx].Kind of
    tkClass:     Result := 7;   // tkClass
    tkStructure,
    tkObject:    Result := 14;  // tkRecord: an object is stored in place, as a record is
    tkEnum:      Result := 3;   // tkEnumeration
    tkSet:       Result := 6;   // tkSet
    tkPointer: begin
      // A Delphi class-typed value is internally a POINTER to the class layout,
      // yet its TTypeKind is tkClass (matching GetTypeName, which strips the
      // caret, and LookupTypeKind by name). Deref one level: a pointee that is a
      // class -> tkClass; a pointee that is a DYNAMIC-ARRAY descriptor ->
      // tkDynArray; anything else (^TRecord, PInteger) stays tkPointer.
      var PtIdx: Integer;
      if (FTypes[Idx].BaseTypeId >= $1000) and
         FTypeIdToRecord.TryGetValue(FTypes[Idx].BaseTypeId, PtIdx) and
         (PtIdx >= 0) and (PtIdx < Length(FTypes)) then begin
        if FTypes[PtIdx].Kind = tkClass then
          Result := 7                                    // tkClass
        else if IsDynArrayDescriptor(FTypes[PtIdx]) then
          Result := 17                                   // tkDynArray
        else
          Result := 20;                                  // tkPointer
      end
      else
        Result := 20;  // tkPointer
    end;
  end;
end;

// A Delphi dynamic array is a POINTER to an array descriptor. Both a dynamic
// and a static array use leaf $0032, and the two are told apart by what the
// decoder could extract: a STATIC array carries a real element count, so it
// lands as tkArray with a non-zero Size, while the dynamic form has neither and
// falls through as tkModifier with Size 0.
//
// Measured on TestTarget (DevTools\Td32AliasProbe -proc):
//   DoCalcDynArr.Result  ptr -> ptr -> [leaf=$32 kind=13 size=0] -> Integer
//   RunEvalTests.Scores         ptr -> [leaf=$32 kind=13 size=0] -> Integer
//   ScanTime..DateSeq                  [leaf=$32 kind=2  size=256] -> TDateItem
// i.e. the working local `Scores` is literally the next link of the Result's
// own chain, which is what identifies the extra pointer as the var-out slot.
function TTD32FileReader.IsDynArrayDescriptor(const Rec: TTD32TypeRecord): Boolean;
begin
  Result := (Rec.LeafCode = $0032) and (Rec.Kind = tkModifier) and (Rec.Size = 0);
end;

function TTD32FileReader.PointeeKindById(TypeId: Cardinal): Byte;
var
  Idx: Integer;
begin
  Result := 0;
  if TypeId < $1000 then Exit;
  if not FTypeIdToRecord.TryGetValue(TypeId, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  if FTypes[Idx].Kind <> tkPointer then Exit;
  if FTypes[Idx].BaseTypeId = 0 then Exit;
  Result := TypeKindById(FTypes[Idx].BaseTypeId);
end;

function TTD32FileReader.TypeSizeById(TypeId: Cardinal): Integer;
begin
  // ArrayElemByteSize already resolves primitives by CV id and named types
  // exactly via FTypeIdToRecord -- reuse it as the byte-size-by-id oracle.
  Result := ArrayElemByteSize(TypeId);
end;

function TTD32FileReader.TryGetFreeFunctionParamCount(const FuncName: string;
  out Count: Integer): Boolean;
begin
  Result := False;
  Count  := 0;
  if FuncName = '' then Exit;
  // Name -> RVA -> the GPROC32/LPROC32 range -> its LF_PROCEDURE type id.
  var Rva: UInt64;
  if not FNameToRva.TryGetValue(AnsiLowerCase(FuncName), Rva) then Exit;
  var ProcIdx := FindProcIndex(Rva);
  if (ProcIdx < 0) or (ProcIdx >= Length(FProcs)) then Exit;
  var Tid := FProcs[ProcIdx].TypeId;
  if Tid < $1000 then Exit;
  var Idx: Integer;
  if not FTypeIdToRecord.TryGetValue(Tid, Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // Only a genuine LF_PROCEDURE signature answers here. parmCount is the u16 at
  // payload+6 (retType u32, callConv u8, funcAttr u8, then parmCount).
  if FTypes[Idx].Kind <> tkProcedure then Exit;
  if (FTypes[Idx].PayloadPtr = nil) or (FTypes[Idx].PayloadLen < 8) then Exit;
  Count  := PWord(FTypes[Idx].PayloadPtr + 6)^;
  Result := True;
end;

function TTD32FileReader.TryGetProcSignatureByRva(Rva: UInt64;
  out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;
// The declared parameter list of the routine owning Rva, from its own signature
// record: LF_PROCEDURE (argList at payload+8) or LF_MFUNCTION (argList at
// payload+16, Self implied by a nonzero thisType at payload+8). Both point at
// the same Borland ARGLIST shape: count(u16) followed by count type ids.
//
// Complements the symbol-derived parameters: those carry NAMES and live VALUES
// but exist only where the routine has BPREL32 records, while this exists
// wherever the type table does.
begin
  Result  := False;
  Params  := nil;
  HasSelf := False;
  var Signature: TTD32Signature;
  if not TryGetSignature(FindProcIndex(Rva), Signature) or not Signature.HasArgList then
    Exit;
  HasSelf := Signature.HasSelf;

  // A signature with no argument list is a valid answer -- a parameterless
  // routine -- not a failure to decode one.
  var AP: PByte;
  var AL: Integer;
  if not GetTypeRecordPayload(Signature.ArgListId, AP, AL) or (AL < 2) then
    Exit(True);
  var N := PWord(AP)^;
  for var I := 0 to Integer(N) - 1 do begin
    if 2 + I * 4 + 4 > AL then Break;
    var Prm := Default(TMethodParam);
    Prm.TypeId   := PCardinal(AP + 2 + I * 4)^;
    Prm.TypeName := GetTypeName(Prm.TypeId);
    Prm.SlotContent := HomeSlotContentX64(Prm.TypeId, Signature.CallConv);
    Params := Params + [Prm];
  end;
  Result := True;
end;

function PrimitiveTypeKindOrdinal(const Name: string): Byte; forward;

function TTD32FileReader.IsConstructorName(const Name: string): Boolean;
begin
  if FPe32Plus then
    Exit(Name.Contains('C1E') or Name.Contains('C3E'));
  Result := Name.Contains('$bctr$');
end;

function TTD32FileReader.TypeRecordOf(TypeId: Cardinal; out Rec: TTD32TypeRecord): Boolean;
begin
  var Idx: Integer;
  if not FTypeIdToRecord.TryGetValue(TypeId, Idx) or (Idx < 0) or (Idx >= Length(FTypes)) then
    Exit(False);
  Rec := FTypes[Idx];
  if (Rec.LeafCode = LF_MODIFIER) and (Rec.BaseTypeId >= $1000) then
    Exit(TypeRecordOf(Rec.BaseTypeId, Rec));
  Result := True;
end;

function TTD32FileReader.IsInterfaceType(const Pointee: TTD32TypeRecord): Boolean;
// Classes and interfaces have the same leaf. An interface is one pointer long and
// its ancestors do not lead to TObject.
begin
  var PointerSize := 4;
  if FPe32Plus then
    PointerSize := 8;
  if (Pointee.Kind <> tkClass) or (Integer(Pointee.Size) <> PointerSize) then
    Exit(False);
  var Root := Pointee;
  for var Depth := 0 to 64 do begin
    if SameText(Root.Name, 'TObject') then
      Exit(False);
    if (Root.BaseClassId = 0) or not TypeRecordOf(Root.BaseClassId, Root) then
      Exit(True);
  end;
  Result := False;
end;

function TTD32FileReader.ResultKindById(TypeId: Cardinal): Byte;
begin
  Result := PrimitiveTypeKindOrdinal(GetTypeName(TypeId));
  if Result <> 0 then
    Exit;
  var Rec: TTD32TypeRecord;
  if (TypeId < $1000) or not TypeRecordOf(TypeId, Rec) then
    Exit;
  case Rec.LeafCode of
    LF_DELPHI_VARIANT:     Exit(12);  // tkVariant
    LF_DELPHI_SHORTSTRING: Exit(5);   // tkString
    LF_DELPHI_CLASSREF:    Exit(19);  // tkClassRef
    LF_DELPHI_METHOD:      Exit(8);   // tkMethod
  end;
  if Rec.Kind = tkArray then
    Exit(13);                         // tkArray
  Result := TypeKindById(TypeId);
  var Pointee: TTD32TypeRecord;
  if (Result = 7) and TypeRecordOf(Rec.BaseTypeId, Pointee) and IsInterfaceType(Pointee) then
    Result := 15;                     // tkInterface
end;

function TTD32FileReader.FinalizationOf(TypeId: Cardinal; Depth: Integer): TFinalization;
begin
  if Depth > 16 then
    Exit(fnUnknown);
  var Kind := ResultKindById(TypeId);
  case Kind of
    10, 11, 12, 15, 17, 18: Exit(fnNeeded);     // strings, Variant, interface, dynamic array
    13, 14: ;                                   // static array, record: what they hold
  else
    if (Kind = 0) and (TypeId >= $1000) then
      Exit(fnUnknown);
    Exit(fnNone);
  end;
  var Rec: TTD32TypeRecord;
  if not TypeRecordOf(TypeId, Rec) then
    Exit(fnUnknown);
  if Kind = 13 then
    Exit(FinalizationOf(Rec.BaseTypeId, Depth + 1));
  // A record with its own Initialize, Finalize or Assign is managed whatever it holds.
  var Leaf: Word;
  var EntryId: Cardinal;
  if (Rec.Members = nil) or FindMethodEntry(Rec.FieldListId,
       function(Name: string): Boolean
       begin
         Result := Name.Contains('op_Initialize') or Name.Contains('op_Finalize') or Name.Contains('op_Assign');
       end, Leaf, EntryId) then
    Exit(fnUnknown);
  Result := fnNone;
  for var Member in Rec.Members do begin
    if Member.IsProperty then
      Continue;
    var OfMember := FinalizationOf(Member.TypeId, Depth + 1);
    if OfMember = fnNeeded then
      Exit(fnNeeded);
    if OfMember = fnUnknown then
      Result := fnUnknown;
  end;
end;

function TTD32FileReader.ResultPassingOf(TypeId: Cardinal): TResultPassing;
begin
  if TypeId = VOID_TYPE then
    Exit(rpNone);
  if TypeId = 0 then
    Exit(rpUnknown);
  if TypeId < $1000 then
    Exit(rpRegister);
  var Kind := ResultKindById(TypeId);
  case Kind of
    5, 8, 10, 11, 12, 15, 17, 18: Exit(rpHiddenPointer);
    6, 13, 14: ;
    0: begin
      var Procedural: TTD32TypeRecord;
      if TypeRecordOf(TypeId, Procedural) and (Procedural.Kind = tkProcedure) then
        Exit(rpRegister);
      Exit(rpUnknown);
    end;
  else
    Exit(rpRegister);
  end;
  var Size := TypeSizeById(TypeId);
  if Size <= 0 then
    Exit(rpUnknown);
  if not FitsAResultRegister(Size, FPe32Plus) then
    Exit(rpHiddenPointer);
  case FinalizationOf(TypeId) of
    fnNone:   Result := rpRegister;
    fnNeeded: Result := rpHiddenPointer;
  else
    Result := rpUnknown;
  end;
end;

function TTD32FileReader.ResultPassingOfLocal(Rva: UInt64; ResultTypeId: Cardinal): TResultPassing;
// The routine's own `Result` settles it: a pointer to the declared type is the
// address the caller handed over, the declared type itself is a value that goes
// back in a register.
begin
  var Locals: TArray<TLocalSymbol>;
  if not GetLocalsForFunctionByRva(Rva, Locals) then
    Exit(rpUnknown);
  for var Local in Locals do begin
    if not SameText(Local.Name, 'Result') then
      Continue;
    if Cardinal(Local.TypeId) = ResultTypeId then
      Exit(rpRegister);
    var Rec: TTD32TypeRecord;
    if TypeRecordOf(Cardinal(Local.TypeId), Rec) and (Rec.Kind = tkPointer) and (Rec.BaseTypeId = ResultTypeId) then
      Exit(rpHiddenPointer);
  end;
  Result := rpUnknown;
end;

function TTD32FileReader.TryGetRoutineResult(Rva: UInt64; out Info: TRoutineResult): Boolean;
begin
  Info := Default(TRoutineResult);
  var ProcIdx := FindProcIndex(Rva);
  var Signature: TTD32Signature;
  if not TryGetSignature(ProcIdx, Signature) then
    Exit(False);
  Info.IsConstructor := IsConstructorName(ResolveNameByIndex(FProcs[ProcIdx].NameIdx));
  Info.TypeId   := Signature.ResultTypeId;
  Info.TypeName := GetTypeName(Info.TypeId);
  Info.Kind     := ResultKindById(Info.TypeId);
  Info.Size     := TypeSizeById(Info.TypeId);
  if (Info.TypeName = '') and (Info.Kind = 20) then
    Info.TypeName := 'Pointer';
  Info.Passing := ResultPassingOfLocal(Rva, Info.TypeId);
  if Info.Passing = rpUnknown then
    Info.Passing := ResultPassingOf(Info.TypeId);
  Result := True;
end;

function TTD32FileReader.FindMethodEntry(FieldListId: Cardinal; const Accept: TFunc<string, Boolean>;
  out Leaf: Word; out EntryTypeId: Cardinal): Boolean;
// Sub-record sizing mirrors DecodeFieldList. Conservative: an unrecognised leaf
// stops the walk.
begin
  Leaf        := 0;
  EntryTypeId := 0;
  Result      := False;
  var P: PByte;
  var Len: Integer;
  if not GetTypeRecordPayload(FieldListId, P, Len) then
    Exit;
  var Pos := 0;
  while Pos + 2 <= Len do begin
    while (Pos < Len) and (P[Pos] >= $F1) do   // CV padding
      Inc(Pos);
    if Pos + 2 > Len then
      Break;
    var EntryLeaf := PWord(P + Pos)^;
    case EntryLeaf of
      $040A: Inc(Pos, 8);                       // LF_VFUNCTAB
      $0400: Inc(Pos, 12);                      // LF_BCLASS
      $0407, $0409: Inc(Pos, 8);                // LF_STMEMBER / LF_NESTTYPE
      $0406:                                    // LF_MEMBER + numeric offset
        begin
          if Pos + 18 > Len then
            Break;
          Inc(Pos, 16);
          if PWord(P + Pos)^ < $8000 then
            Inc(Pos, 2)
          else
            Inc(Pos, 6);
        end;
      LF_METHOD, LF_ONEMETHOD:                  // leaf(2) attr or count(2) typeId(4) nameIdx(4)
        begin
          if Pos + 12 > Len then
            Break;
          if Accept(DecodeFriendlyTypeName(ResolveNameByIndex(PCardinal(P + Pos + 8)^))) then begin
            Leaf        := EntryLeaf;
            EntryTypeId := PCardinal(P + Pos + 4)^;
            Exit(True);
          end;
          Inc(Pos, 12);
        end;
    else
      Break;
    end;
  end;
end;

function TTD32FileReader.TryGetInPlaceMethod(const TypeName, MethodName: string; out Info: TInPlaceMethod): Boolean;
const
  LF_VFUNCTAB     = $040A;
  VMT_SLOT_BYTES  = 4;      // the unit of the offsets in a method list, on both bitnesses
  MAX_ANCESTRY    = 64;

  // LF_VFUNCTAB comes first in a field list: leaf(2) typeId(4) offset(2).
  function VmtOffsetOf(FieldListId: Cardinal): Integer;
  begin
    var Fields: PByte;
    var Len: Integer;
    if GetTypeRecordPayload(FieldListId, Fields, Len) and (Len >= 8) and (PWord(Fields)^ = LF_VFUNCTAB) then
      Exit(PWord(Fields + 6)^);
    Result := -1;
  end;

  // The entries of a method list: attr(2) type(4) reserved(4), and the offset
  // in the VMT (4) when the attributes say that the method introduces it.
  procedure ReadMethodList(ListId: Cardinal);
  const
    PROPERTY_MASK  = $1C;
    VIRTUAL_METHOD = $04;
    INTRODUCES     = $10;
    PURE_INTRO     = $18;
  begin
    var List: PByte;
    var Len: Integer;
    if not GetTypeRecordPayload(ListId, List, Len) or (Len < 2) then
      Exit;
    var Attributes := PWord(List)^ and PROPERTY_MASK;
    var HasSlot    := (Attributes in [INTRODUCES, PURE_INTRO]) and (Len >= 14);
    Info.IsVirtual := HasSlot or (Attributes = VIRTUAL_METHOD);
    if HasSlot then
      Info.VmtSlot := PInteger(List + 10)^ div VMT_SLOT_BYTES;
    if Info.IsVirtual and not HasSlot then
      Info.VmtSlot := -1;
  end;

  function CountOf(FieldListId: Cardinal; out ListId: Cardinal): Integer;
  begin
    var Leaf: Word;
    if not FindMethodEntry(FieldListId,
         function(Name: string): Boolean
         begin
           Result := SameText(Name, MethodName);
         end, Leaf, ListId) then
      Exit(0);
    // The walk stops at the one it accepts: this one goes to the end.
    var Found := 0;
    var LastId: Cardinal;
    FindMethodEntry(FieldListId,
      function(Name: string): Boolean
      begin
        if SameText(Name, MethodName) then
          Inc(Found);
        Result := False;
      end, Leaf, LastId);
    Result := Found;
  end;

begin
  Info := Default(TInPlaceMethod);
  Info.VmtOffset := -1;
  var Idx: Integer;
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) then
    Exit(False);
  for var Depth := 0 to MAX_ANCESTRY do begin
    if not (FTypes[Idx].Kind in [tkStructure, tkObject]) then
      Exit(False);
    if Info.VmtOffset < 0 then
      Info.VmtOffset := VmtOffsetOf(FTypes[Idx].FieldListId);
    var ListId: Cardinal;
    var Count := CountOf(FTypes[Idx].FieldListId, ListId);
    if Count > 0 then begin
      Info.DeclType     := FTypes[Idx].Name;
      Info.IsOverloaded := Count > 1;
      ReadMethodList(ListId);
      Exit(True);
    end;
    if not FTypeIdToRecord.TryGetValue(FTypes[Idx].BaseClassId, Idx) then
      Exit(False);
  end;
  Result := False;
end;

function TTD32FileReader.TryGetMethodParams(const ClassName, MethodName: string;
  out Params: TArray<TMethodParam>; out HasSelf: Boolean): Boolean;

  function ResolveClassIdx(out Idx: Integer): Boolean;
  begin
    // Same `$`->`_` retry GetClassMembers uses: the VMT/RSM class name carries
    // `$` (Foo$ActRec) while TD32 demangles it to `_` (Foo_ActRec).
    Result := FNameToTypeIdx.TryGetValue(AnsiLowerCase(ClassName), Idx);
    if not Result and ClassName.Contains('$') then
      Result := FNameToTypeIdx.TryGetValue(
        AnsiLowerCase(ClassName.Replace('$', '_')), Idx);
  end;

  // The LF_MFUNCTION type id of the method named MethodName.
  function FindMethodMFunction(FieldListId: Cardinal; out MFunId: Cardinal): Boolean;
  begin
    MFunId := 0;
    var Leaf: Word;
    var EntryTypeId: Cardinal;
    if not FindMethodEntry(FieldListId,
         function(Name: string): Boolean
         begin
           Result := SameText(Name, MethodName);
         end, Leaf, EntryTypeId) then
      Exit(False);
    if Leaf = LF_ONEMETHOD then
      MFunId := EntryTypeId
    else begin
      // Borland LF_METHODLIST entry: attr(2) + mfunction(4). First entry wins.
      var MP: PByte;
      var ML: Integer;
      if GetTypeRecordPayload(EntryTypeId, MP, ML) and (ML >= 6) then
        MFunId := PCardinal(MP + 2)^;
    end;
    Result := MFunId <> 0;
  end;

  // Decode LF_MFUNCTION -> LF_ARGLIST. Borland ARGLIST: count(u16) + count*type(u32).
  function DecodeMFunction(MFunId: Cardinal): Boolean;
  var
    P: PByte; Len: Integer;
  begin
    Result := False;
    if not GetTypeRecordPayload(MFunId, P, Len) or (Len < 20) then Exit;
    HasSelf := PCardinal(P + 8)^ <> 0;                      // thisType (0 = no Self)
    var AP: PByte; var AL: Integer;
    if not GetTypeRecordPayload(PCardinal(P + 16)^, AP, AL) or (AL < 2) then
      Exit(True);                                           // valid signature, no params
    var N := PWord(AP)^;
    for var I := 0 to Integer(N) - 1 do begin
      if 2 + I * 4 + 4 > AL then Break;
      var Prm := Default(TMethodParam);
      Prm.TypeId   := PCardinal(AP + 2 + I * 4)^;
      // GetTypeName already resolves an object-reference param (modelled as a
      // pointer-to-class, `TWidget` -> `^TWidget`) to the class name, so it
      // displays + expands as the instance.
      Prm.TypeName := GetTypeName(Prm.TypeId);
      Prm.SlotContent := HomeSlotContentX64(Prm.TypeId, PByte(P + 12)^);
      Params := Params + [Prm];
    end;
    Result := True;
  end;

begin
  Result := False;
  SetLength(Params, 0);
  HasSelf := False;
  var Idx: Integer;
  if not ResolveClassIdx(Idx) or (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  if FTypes[Idx].FieldListId < $1000 then Exit;
  var MFunId: Cardinal;
  if not FindMethodMFunction(FTypes[Idx].FieldListId, MFunId) then Exit;
  Result := DecodeMFunction(MFunId);
end;

function TTD32FileReader.LookupEnumInfo(const TypeName: string;
  out Info: TRsmEnumInfo): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  Info := Default(TRsmEnumInfo);
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // SET type: report Kind=6 (tkSet) AND populate the member names from the
  // base enum directly. The base TypeId may be the enum, or a modifier /
  // subrange wrapping it -- unwrap until an enum (or run out). Populating
  // Names here lets the formatter decode membership without a second
  // name-keyed lookup that can miss when the base has no public name.
  if FTypes[Idx].Kind = tkSet then begin
    Info.Kind     := 6;  // System.TypInfo.tkSet
    Info.IsValid  := True;
    Info.MinValue := 0;
    if FTypes[Idx].Size > 0 then
      Info.MaxValue := Integer(FTypes[Idx].Size) * 8 - 1
    else
      Info.MaxValue := 63;
    var BaseId := FTypes[Idx].BaseTypeId;
    var Guard := 0;
    var BIdx: Integer;
    while (BaseId >= $1000) and FTypeIdToRecord.TryGetValue(BaseId, BIdx) and
          (BIdx >= 0) and (BIdx < Length(FTypes)) and (Guard < 8) do begin
      if FTypes[BIdx].Kind = tkEnum then begin
        Info.BaseTypeName := FTypes[BIdx].Name;
        var EMin := MaxInt;
        var EMax := -MaxInt;
        for var M in FTypes[BIdx].Members do begin
          var V := Integer(M.Offset);
          if V < EMin then EMin := V;
          if V > EMax then EMax := V;
        end;
        if EMin <= EMax then begin
          Info.MinValue := EMin;
          SetLength(Info.Names, EMax - EMin + 1);
          for var M in FTypes[BIdx].Members do
            Info.Names[Integer(M.Offset) - EMin] := M.Name;
        end;
        Break;
      end;
      BaseId := FTypes[BIdx].BaseTypeId;  // unwrap modifier/subrange
      Inc(Guard);
    end;
    Exit(True);
  end;
  if FTypes[Idx].Kind <> tkEnum then Exit;
  Info.Kind     := 3; // System.TypInfo.tkEnumeration
  Info.IsValid  := True;
  Info.MinValue := MaxInt;
  Info.MaxValue := -MaxInt;
  SetLength(Info.Names, Length(FTypes[Idx].Members));
  // LF_ENUMERATE sub-records each carry a name + ordinal value. Walk
  // them, build a contiguous Names[] indexed by (value - MinValue), and
  // record the min/max bounds so the variables view can map ordinals to
  // labels the same way it does for RSM enums.
  for var M in FTypes[Idx].Members do begin
    var V := Integer(M.Offset);
    if V < Info.MinValue then Info.MinValue := V;
    if V > Info.MaxValue then Info.MaxValue := V;
  end;
  if Info.MinValue > Info.MaxValue then Exit;
  SetLength(Info.Names, Info.MaxValue - Info.MinValue + 1);
  for var M in FTypes[Idx].Members do
    Info.Names[Integer(M.Offset) - Info.MinValue] := M.Name;
  Result := True;
end;

function TTD32FileReader.EnumValueToOrdinal(const TypeName, ValueName: string;
  out Ordinal: Integer; out EnumTypeName: string): Boolean;
var
  Info: TRsmEnumInfo;
begin
  Result := False;
  Ordinal := 0;
  EnumTypeName := '';
  // Reuse LookupEnumInfo's contiguous Names[] (built from LF_ENUMERATE members,
  // unwrapping a set to its base enum). Ordinal = MinValue + index.
  if not LookupEnumInfo(TypeName, Info) then Exit;
  for var I := 0 to High(Info.Names) do
    if SameText(Info.Names[I], ValueName) then begin
      Ordinal := Info.MinValue + I;
      if Info.BaseTypeName <> '' then
        EnumTypeName := Info.BaseTypeName
      else
        EnumTypeName := TypeName;
      Exit(True);
    end;
end;

function TTD32FileReader.DiagNestedTypes(const NameFilter: string): TArray<string>;
begin
  Result := [];
  for var I := 0 to High(FTypes) do begin
    if FTypes[I].NameIdx = 0 then
      Continue;
    var Raw := ResolveNameByIndex(FTypes[I].NameIdx);
    if not RawTypeNameIsNested(Raw) then
      Continue;
    var Line := Format('%s   (typeId=$%x, kind=%d)',
      [Raw, FTypes[I].Index, Ord(FTypes[I].Kind)]);
    if (NameFilter = '') or Line.ToLower.Contains(NameFilter.ToLower) then
      Result := Result + [Line];
  end;
end;

// Is this raw type name a type declared INSIDE a class or record?
//
// The answer is in the OWNER SEGMENT, not in the presence of qualification --
// and getting that wrong is not academic. "Contains '@'" was tried first and is
// WRONG: dcc32 qualifies every type name with its unit, so that rule refused
// every enum literal on a 32-bit target while looking like a fix, because the
// one expression being checked happened to be the one that should be refused.
//
// Measured forms (DevTools\Td32NestTypeProbe):
//   dcc64  TVisibleMode                                     unit-level
//   dcc64  TRoutineKind                                     routine-local
//   dcc64  TdxPopupMenuController@TPopupMenuKind            class-nested
//   dcc32  @Nestedenumsample@TVisibleMode                   unit-level
//   dcc32  @Nestedenumsample@UseRoutineLocalEnum$qqrv@TRoutineKind  routine-local
//   dcc32  @Nestedenumsample@TNestedHost@TInnerKind         class-nested
//
// So: split on '@' and look at the segment immediately before the type name.
// It is a nesting owner only when it is REALLY A TYPE, and that is checked
// against the type table rather than against the shape of the name.
//
// Counting unit segments instead was tried and is WRONG: a dotted unit name
// occupies two segments, so `@System@Uitypes@TColorRec` (unit System.UITypes)
// read as owner "Uitypes" and every RTL type in a dotted unit was declared
// nested. Asking whether a type of that name exists separates the two cases
// exactly -- `TNestedHost` is a class in the table, `Uitypes` is not.
//
// A routine owner is excluded before that, by its Borland signature marker
// ('$qqrv'): routine-local types must keep resolving, since their members ARE
// reachable by a bare name inside that routine and the test target depends on
// it.
function TTD32FileReader.RawTypeNameIsNested(const RawName: string): Boolean;
begin
  Result := NestingOwnerOf(RawName) <> '';
end;

// Can code executing in ScopeClass see a type nested in Owner by its bare name?
//
// Yes when they are the same class, and yes when ScopeClass DESCENDS from Owner:
// a nested type declared `protected` (or looser) is inherited like any other
// member, so a descendant's methods reach it unqualified. Missing that was the
// second wrong version of this rule -- it compared the owner to the scope class
// exactly, and refused a legal expression the moment the frame was in a
// subclass. Inheritance is the normal case in VCL code, not an edge one.
//
// NOT modelled: `strict private` nesting, which a descendant may NOT see. The
// visibility attribute is not recorded for a nested type, so this errs toward
// resolving -- the same direction the language takes for everything else here.
function TTD32FileReader.ScopeSeesNestedOwner(const ScopeClass,
  Owner: string): Boolean;
const
  MAX_DEPTH = 32;   // cycle guard; a Delphi hierarchy is never near this
begin
  Result := False;
  if (ScopeClass = '') or (Owner = '') then
    Exit;
  var Current := ScopeClass;
  for var Depth := 1 to MAX_DEPTH do begin
    if SameText(Current, Owner) then
      Exit(True);
    var Parent: string;
    if not GetParentClassName(Current, Parent) then
      Exit;
    Current := Parent;
  end;
end;

// The class or record this type is declared inside, or '' when it is not
// nested in one. Same analysis as RawTypeNameIsNested, but it returns the owner
// because visibility depends on WHICH class: a class-nested enum's members are
// in scope inside that class's own methods.
function TTD32FileReader.NestingOwnerOf(const RawName: string): string;
begin
  Result := '';
  if RawName = '' then
    Exit;
  var Parts := RawName.Split(['@']);
  if Length(Parts) < 2 then
    Exit;
  // Any '$' before the type name means a ROUTINE is in the scope chain, and a
  // type declared inside a routine is reachable by a bare name there. Checking
  // only the immediately-preceding segment is not enough: a mangled signature
  // can itself contain '@' (`...ScanForMemoryLeaks$qqrv@...@TSmallBlockPoolHeader@StrRec`),
  // which puts a real type name in the owner slot of a routine-scoped name.
  for var I := 0 to High(Parts) - 1 do
    if Parts[I].Contains('$') then
      Exit;
  var Owner := Parts[High(Parts) - 1];
  if Owner = '' then
    Exit;
  EnsureOwnerTypeNames;
  if FOwnerTypeNames.ContainsKey(LowerCase(Owner)) then
    Result := Owner;
end;

// Names of every class / record / structure in the table, for the nesting test
// above. Built once from FTypes rather than searched per query: the enum scan
// asks for it per enum type, and a linear search there would make a bare
// identifier O(types squared) on a binary with hundreds of thousands of them.
procedure TTD32FileReader.EnsureOwnerTypeNames;
begin
  if FOwnerTypeNames <> nil then
    Exit;
  FOwnerTypeNames := TDictionary<string, Byte>.Create;
  for var I := 0 to High(FTypes) do
    if FTypes[I].Kind in [tkClass, tkObject, tkStructure] then
      if FTypes[I].Name <> '' then
        FOwnerTypeNames.AddOrSetValue(LowerCase(FTypes[I].Name), 0);
end;

function TTD32FileReader.IsNestedTypeName(const TypeName: string): Boolean;
begin
  Result := False;
  if TypeName = '' then
    Exit;
  for var I := 0 to High(FTypes) do
    if SameText(FTypes[I].Name, TypeName) and (FTypes[I].NameIdx <> 0) then
      if RawTypeNameIsNested(ResolveNameByIndex(FTypes[I].NameIdx)) then
        Exit(True);
end;

function TTD32FileReader.TryResolveEnumLiteral(const Name: string;
  out Ordinal: Integer; out EnumTypeName: string;
  const ScopeClass: string): Boolean;
begin
  Result := False;
  Ordinal := 0;
  EnumTypeName := '';
  // Unqualified enum literal (e.g. `wmRunning`): scan every enum type's
  // LF_ENUMERATE members; first match wins (mirrors the RSM provider). The
  // member Offset is the ordinal value, the member Name the literal.
  //
  // A CLASS-NESTED enum is skipped UNLESS the frame is executing a method of
  // the owning class.
  //
  // The scope rule, corrected after getting it wrong: with the default
  // {$SCOPEDENUMS OFF} an enum's members land in the scope that ENCLOSES the
  // enum declaration. For a class-nested enum that scope is the CLASS, so a
  // bare `ikHidden` is legal inside that class's own methods -- the fixture
  // proves it, `TNestedHost.Describe` compiles `var K: TInnerKind :=
  // ikAlsoHidden`. It is meaningless everywhere else. An earlier version of
  // this comment claimed such members were unreachable by bare name from
  // anywhere; that was simply false, and it made the guard refuse a legal
  // expression.
  //
  // Measured on two real applications: `Application` resolved to the member of
  // DevExpress's `TdxPopupMenuController.TPopupMenuKind = (External, VCL,
  // Application)` -- strict protected, inside a class, in a unit the frame does
  // not even use. It won only because the VCL's real `Application` lives in
  // vcl290.bpl, which ships no debug info, so the global lookup missed and this
  // scan answered from a strictly worse source. A wrong value with nothing
  // marking it wrong is the one outcome a debugger may not produce; saying
  // "not found" is the correct answer when the real symbol is unreachable.
  for var I := 0 to High(FTypes) do
    if FTypes[I].Kind = tkEnum then begin
      if FTypes[I].NameIdx <> 0 then begin
        var Owner := NestingOwnerOf(ResolveNameByIndex(FTypes[I].NameIdx));
        // Nested, and the frame is not inside the owning class or one of its
        // descendants: not in scope.
        if (Owner <> '') and not ScopeSeesNestedOwner(ScopeClass, Owner) then
          Continue;
      end;
      for var M in FTypes[I].Members do
        if SameText(M.Name, Name) then begin
          Ordinal      := Integer(M.Offset);
          EnumTypeName := FTypes[I].Name;
          Exit(True);
        end;
    end;
end;

// System.TypInfo.TTypeKind ordinal for a built-in scalar type, or 0 if the name
// is not a primitive. A primitive must NEVER be classified as a structure: some
// TD32 type tables carry a STRUCTURE literally named `UInt64` (single field
// `m_value: UInt64`), which otherwise makes a plain UInt64 field (e.g.
// Application.Handle) drill into itself without end.
function PrimitiveTypeKindOrdinal(const Name: string): Byte;
begin
  for var N in ['integer', 'cardinal', 'longint', 'longword', 'smallint',
                'word', 'shortint', 'byte', 'fixedint', 'fixeduint'] do
    if SameText(N, Name) then Exit(1);    // tkInteger
  for var N in ['int64', 'uint64', 'nativeint', 'nativeuint'] do
    if SameText(N, Name) then Exit(16);   // tkInt64
  for var N in ['single', 'double', 'extended', 'currency', 'comp', 'tdatetime'] do
    if SameText(N, Name) then Exit(4);    // tkFloat
  for var N in ['boolean', 'bytebool', 'wordbool', 'longbool'] do
    if SameText(N, Name) then Exit(3);    // tkEnumeration
  for var N in ['char', 'widechar', 'ucs2char'] do
    if SameText(N, Name) then Exit(9);    // tkWChar
  for var N in ['string', 'unicodestring'] do
    if SameText(N, Name) then Exit(18);   // tkUString
  for var N in ['ansistring', 'utf8string', 'rawbytestring'] do
    if SameText(N, Name) then Exit(10);   // tkLString
  if SameText('ansichar',   Name) then Exit(2);    // tkChar
  if SameText('widestring', Name) then Exit(11);   // tkWString
  if SameText('pointer',    Name) then Exit(20);   // tkPointer
  Result := 0;
end;

function TTD32FileReader.LookupTypeKind(const TypeName: string): Byte;
var
  Idx: Integer;
begin
  Result := PrimitiveTypeKindOrdinal(TypeName);
  if Result <> 0 then Exit;
  if not FNameToTypeIdx.TryGetValue(AnsiLowerCase(TypeName), Idx) then Exit;
  if (Idx < 0) or (Idx >= Length(FTypes)) then Exit;
  // System.TypInfo.TTypeKind ordinal mapping.
  case FTypes[Idx].Kind of
    tkClass:     Result := 7;   // tkClass
    tkStructure,
    tkObject:    Result := 14;  // tkRecord
    tkEnum:      Result := 3;   // tkEnumeration
    tkSet:       Result := 6;   // tkSet
    tkPointer:   Result := 20;  // tkPointer
  end;
end;

end.
