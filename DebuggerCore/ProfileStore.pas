unit ProfileStore;

// The results store of a profiling or coverage collection
// (docs/PROFILER_COVERAGE_PLAN.md, "Results store"; mechanism in
// docs/DAP_DEBUGGER_ARCHITECTURE.md, "Results store").
//
// One SQLite database per session. It is the interchange format: a front end
// that wants the results of a finished collection opens the file, it does not
// ask the process that produced it. Several runs -- several executables, one
// after the other, each written by a possibly different server process --
// append to one database; two processes appending at the same moment are
// serialised by SQLite's own file locks (rollback journal, every write in a
// BEGIN IMMEDIATE transaction, a busy timeout of a minute).
//
// The schema shares table and column names with the reference profiler
// (net-android-debugger-profiler, src\NetAndroidProfiler.Core\Store\
// ResultSchema.cs, version 4) for what the two products have in common:
// schema_info, session, segment, method, thread, sample_stat, sample_tree,
// sample_edge, timing_stat, timing_tree. Everything else is native and added
// beside them. schema_info.version is the version of the SHARED schema; the
// native tables have their own version in native_schema_info.
//
// Inside one run a location is (module, RVA). The store turns it into
// (source file, line) and (unit, routine) through the module's code map when
// the module is registered, and aggregates when hits are written: queries
// filter, sort and limit.
//
// Source identity (what makes two modules' line records "the same line"):
//   * the key is the resolved path, normalised, when the file was found; the
//     path recorded in the debug information when it is absolute; the file name
//     otherwise;
//   * a file registered under a key that already exists is checked against
//     what the session holds: a routine name the two have in common AGREES
//     when one of the session's line lists for it equals one of the new
//     module's, and DISAGREES otherwise. More agreements than disagreements is
//     the same file (the routines that differ are recorded: the same unit
//     compiled for the other bitness differs on one or two); otherwise the
//     files are different, or the source changed between the two builds, and
//     the new one gets a row of its own (key#2, ...) with the reason. A file
//     known by name only must in addition share at least one routine;
//   * a content hash (SHA-256) of the resolved file is kept; a later module
//     that sees different content on disk is recorded, not refused.
//
// Module identity: file name, PE TimeDateStamp, SizeOfImage and file size. A
// module rebuilt between runs is another module: its hits are kept apart by
// (module, RVA) and meet the old build's only at source lines.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils, System.Generics.Collections, System.Diagnostics,
  SqliteApi, CodeMap;

const
  /// <summary>Version of the schema shared with the reference profiler, as
  /// written into <c>schema_info.version</c>.</summary>
  PROFILE_SHARED_SCHEMA_VERSION = 4;
  /// <summary>Version of the native tables, in <c>native_schema_info.version</c>.</summary>
  PROFILE_NATIVE_SCHEMA_VERSION = 1;
  /// <summary><c>session.mode</c> of a coverage collection.</summary>
  PROFILE_MODE_COVERAGE = 'Coverage';
  /// <summary><c>session.mode</c> of a sampling collection, as the reference
  /// profiler spells it.</summary>
  PROFILE_MODE_SAMPLING = 'Sampling';
  /// <summary><c>session.mode</c> of a routine timing collection, as the
  /// reference profiler spells its instrumenting mode.</summary>
  PROFILE_MODE_INSTRUMENTING = 'Instrumenting';
  /// <summary>How long a writer waits for another process's write lock.</summary>
  PROFILE_STORE_BUSY_TIMEOUT_MS = 60000;
  /// <summary>Routine name given to line records outside every routine range
  /// that a collector still measured (x64: the bodies of anonymous methods
  /// only <c>.pdata</c> knows).</summary>
  PROFILE_OUTSIDE_ROUTINES = '(outside routines)';

  /// <summary>Notice: a source file is newer than the binary its line records
  /// come from.</summary>
  NOTICE_SOURCE_NEWER = 'source-newer-than-binary';
  /// <summary>Notice: a line record of a unit's own file lies past the end of
  /// the file on disk.</summary>
  NOTICE_LINE_BEYOND_END = 'line-beyond-end-of-file';
  /// <summary>Notice: a source file of a reference was not found, so nothing
  /// could be checked about it.</summary>
  NOTICE_SOURCE_NOT_FOUND = 'source-not-found';
  /// <summary>Notice: a file met under a key the session knows has other line
  /// tables; it was kept apart.</summary>
  NOTICE_IDENTITY_CONFLICT = 'identity-conflict';
  /// <summary>Notice: the content of a source file changed on disk since the
  /// session first recorded it.</summary>
  NOTICE_CONTENT_CHANGED = 'content-changed';
  /// <summary>Notice: a file merged with the session's file of its key, whose
  /// routines mostly agree, has some routines with other lines (the same unit
  /// compiled for the other bitness).</summary>
  NOTICE_LINES_DIFFER = 'routine-lines-differ';
  /// <summary>Notice: hits arrived for addresses that are no registered line
  /// record of their module.</summary>
  NOTICE_UNMATCHED_HITS = 'unmatched-hits';

type
  /// <summary>A store that cannot be opened, written or read as asked.</summary>
  EProfileStoreError = class(Exception);

  /// <summary>What identifies a binary across runs.</summary>
  TStoreModuleIdentity = record
    /// <summary>File name of the module.</summary>
    Name: string;
    /// <summary>Where it was read or loaded from; not part of the identity.</summary>
    Path: string;
    /// <summary>Size of the file in bytes.</summary>
    FileSize: Int64;
    /// <summary>SizeOfImage of the PE header.</summary>
    ImageSize: Cardinal;
    /// <summary>TimeDateStamp of the PE header.</summary>
    TimeDateStamp: Cardinal;
    /// <summary>True for a PE32+ image.</summary>
    Is64: Boolean;
    /// <summary>Last write time of the file, UTC; 0 when unknown.</summary>
    ModifiedUtc: TDateTime;
    /// <summary>The debug-information formats the line records came from, for
    /// reports (e.g. <c>td32+map</c>).</summary>
    SymbolFormats: string;
    /// <summary>The identity as one string: name, time stamp, image size and
    /// file size.</summary>
    function Key: string;
    /// <summary>The identity of a binary on disk.</summary>
    /// <param name="Path">The executable, DLL or package.</param>
    /// <param name="SymbolFormats">For reports; may be empty.</param>
    /// <exception cref="EOSError">The file cannot be read.</exception>
    class function FromFile(const Path, SymbolFormats: string): TStoreModuleIdentity; static;
  end;

  /// <summary>The one row of the shared <c>session</c> table.</summary>
  TStoreSession = record
    /// <summary>Session id; never changes.</summary>
    Id: string;
    /// <summary><c>Coverage</c>, <c>Sampling</c>, <c>Instrumenting</c>.</summary>
    Mode: string;
    /// <summary>Collecting, Ready, Failed.</summary>
    State: string;
    /// <summary>What was measured: the program or project name.</summary>
    Package: string;
    /// <summary>ISO 8601, UTC.</summary>
    StartedUtc: string;
    /// <summary>The collection's specification as JSON.</summary>
    SpecJson: string;
    /// <summary>Why the session failed; empty otherwise.</summary>
    Error: string;
  end;

  /// <summary>One execution of a program that adds results.</summary>
  TStoreRunInfo = record
    /// <summary>The program that ran.</summary>
    ProgramPath: string;
    /// <summary>Its command line arguments.</summary>
    Arguments: string;
    /// <summary>Free text for reports.</summary>
    Note: string;
  end;

  /// <summary>A run as the store holds it.</summary>
  TStoreRun = record
    /// <summary>Row id; what every write of the run passes.</summary>
    Id: Int64;
    /// <summary>The program that ran.</summary>
    ProgramPath: string;
    /// <summary>Its command line arguments.</summary>
    Arguments: string;
    /// <summary>ISO 8601, UTC.</summary>
    StartedUtc: string;
    /// <summary>ISO 8601, UTC; empty while the run goes on.</summary>
    EndedUtc: string;
    /// <summary>Collecting, Ready, Failed.</summary>
    State: string;
    /// <summary>The program's exit code; valid when <c>HasExitCode</c>.</summary>
    ExitCode: Integer;
    /// <summary>The run ended with an exit code.</summary>
    HasExitCode: Boolean;
    /// <summary>Process id of the server that wrote the run.</summary>
    ServerPid: Cardinal;
    /// <summary>Stops the debugger reported during the run.</summary>
    Stops: Integer;
    /// <summary>Calls the debugger made into the program during the run.</summary>
    SyntheticCalls: Integer;
    /// <summary>Free text: how the run ended.</summary>
    Note: string;
  end;

  /// <summary>Something the store noticed and recorded instead of using
  /// silently.</summary>
  TStoreNotice = record
    /// <summary>One of the <c>NOTICE_*</c> constants.</summary>
    Kind: string;
    /// <summary>Module name, when the notice is about one.</summary>
    Module: string;
    /// <summary>Source file as displayed, when the notice is about one.</summary>
    SourceFile: string;
    /// <summary>One sentence.</summary>
    Detail: string;
  end;

  /// <summary>A module registered in the store: what its hits are written
  /// through. Built by <c>TProfileStore.RegisterModule</c>; the caller owns it.</summary>
  TStoreModule = class
  private
    FModuleId:    Int64;
    FName:        string;
    FKey:         string;
    FRvas:        TArray<Cardinal>;
    FFileIds:     TArray<Int64>;
    FLines:       TArray<Integer>;
    FMethodIds:   TArray<Int64>;
    FIsEntry:     TArray<Boolean>;
    FNotRecords:  Integer;
    FNotices:     TArray<TStoreNotice>;
  public
    /// <summary>Position of an address among the registered records.</summary>
    /// <param name="Rva">Module-relative address.</param>
    /// <returns>The index into <c>Rvas</c>, or -1.</returns>
    function IndexOf(Rva: Cardinal): Integer;
    /// <summary>The source file row of a registered record.</summary>
    /// <param name="Index">Position among <c>Rvas</c>.</param>
    function FileIdAt(Index: Integer): Int64;
    /// <summary>The source line of a registered record.</summary>
    /// <param name="Index">Position among <c>Rvas</c>.</param>
    function LineAt(Index: Integer): Integer;
    /// <summary>The <c>method</c> row of a registered record.</summary>
    /// <param name="Index">Position among <c>Rvas</c>.</param>
    function MethodIdAt(Index: Integer): Int64;
    /// <summary>Row id of the module.</summary>
    property ModuleId: Int64 read FModuleId;
    /// <summary>Module name.</summary>
    property Name: string read FName;
    /// <summary><c>TStoreModuleIdentity.Key</c>.</summary>
    property Key: string read FKey;
    /// <summary>The registered line records, module-relative, ascending.</summary>
    property Rvas: TArray<Cardinal> read FRvas;
    /// <summary>Addresses given for registration at which the code map has no
    /// line record; left out.</summary>
    property NotRecords: Integer read FNotRecords;
    /// <summary>What the registration noticed.</summary>
    property Notices: TArray<TStoreNotice> read FNotices;
  end;

  /// <summary>What a write of hits did.</summary>
  TStoreHitResult = record
    /// <summary>Addresses that are registered records.</summary>
    Accepted: Integer;
    /// <summary>Records that ran for the first time in this module.</summary>
    NewlyRan: Integer;
    /// <summary>Addresses that are no registered record (counted on the module
    /// and recorded as a notice).</summary>
    Unmatched: Integer;
    /// <summary>Wall time of the write, in milliseconds.</summary>
    Milliseconds: Double;
  end;

  /// <summary>What adding one reference binary did.</summary>
  TStoreReferenceResult = record
    /// <summary>Row id in the <c>reference</c> table.</summary>
    ReferenceId: Int64;
    /// <summary>Source lines (file, line) the binary contributed.</summary>
    Lines: Integer;
    /// <summary>Source files that changed since the binary was built, or whose
    /// line records do not fit them.</summary>
    StaleFiles: Integer;
    /// <summary>What was noticed, stale files included.</summary>
    Notices: TArray<TStoreNotice>;
  end;

  /// <summary>One binary of the reference, as the store holds it.</summary>
  TStoreReference = record
    /// <summary>Where the binary was read from.</summary>
    Path: string;
    /// <summary>Its file name.</summary>
    ModuleName: string;
    /// <summary>Source lines (file, line) it contributed when it was read.</summary>
    Lines: Integer;
    /// <summary>Source files that had changed since it was built, or whose
    /// line records did not fit them.</summary>
    StaleFiles: Integer;
    /// <summary>The debug-information formats its line records came from.</summary>
    Formats: string;
    /// <summary>When it was read; ISO 8601, UTC.</summary>
    ReadUtc: string;
  end;

  /// <summary>Totals of a coverage session.</summary>
  TCoverageTotals = record
    /// <summary>Distinct source lines (file, line) with code.</summary>
    Lines: Int64;
    /// <summary>Of those, the lines that ran.</summary>
    LinesCovered: Int64;
    /// <summary>Routines.</summary>
    Methods: Int64;
    /// <summary>Routines of which a line ran.</summary>
    MethodsCovered: Int64;
    /// <summary>Source files.</summary>
    Files: Int64;
    /// <summary>Files of which a line ran.</summary>
    FilesCovered: Int64;
    /// <summary>Lines a reference contributed.</summary>
    ReferenceLines: Int64;
    /// <summary>Lines found only in measured modules.</summary>
    MeasuredOnlyLines: Int64;
    /// <summary>True when every hit count is exact; False when some read
    /// "at least" (one-shot probes).</summary>
    AllHitsExact: Boolean;
    /// <summary>True when at least one line that ran was counted exactly
    /// (counting probes); False for a session of one-shots only.</summary>
    AnyHitsExact: Boolean;
    /// <summary>A reference fixes the total.</summary>
    HasReference: Boolean;
    /// <summary>Runs recorded.</summary>
    Runs: Int64;
  end;

  /// <summary>What a summary groups by.</summary>
  TCoverageSummaryKind = (cskModule, cskUnit, cskFile, cskClass, cskRoutine);

  /// <summary>One row of a coverage summary.</summary>
  TCoverageSummaryRow = record
    /// <summary>Module, unit, file, class or routine.</summary>
    Name: string;
    /// <summary>Distinct source lines with code.</summary>
    Lines: Int64;
    /// <summary>Of those, the lines that ran.</summary>
    LinesCovered: Int64;
    /// <summary>Routine rows only: entries into the routine; a lower bound
    /// unless <c>CallsExact</c>.</summary>
    Calls: Int64;
    /// <summary>Routine rows only.</summary>
    CallsExact: Boolean;
  end;

  /// <summary>One source line of a file, over every routine it belongs to.</summary>
  TCoverageLineRow = record
    /// <summary>1-based source line.</summary>
    Line: Integer;
    /// <summary>The most line records the line has in one module.</summary>
    Records: Integer;
    /// <summary>The most records of the line that ran in one module.</summary>
    RecordsRan: Integer;
    /// <summary>Hits; a lower bound ("1+") unless <c>HitsExact</c>.</summary>
    Hits: Int64;
    /// <summary>Every hit counted was counted exactly.</summary>
    HitsExact: Boolean;
    /// <summary>The line comes from a reference.</summary>
    FromReference: Boolean;
    /// <summary>The line comes from a measured module.</summary>
    FromMeasured: Boolean;
  end;

  /// <summary>One source line of one routine: a row of <c>coverage_line</c>
  /// with the names a report groups it under.</summary>
  TCoverageRoutineLineRow = record
    /// <summary>The source file.</summary>
    SourceFileId: Int64;
    /// <summary>The routine's row.</summary>
    MethodId: Int64;
    /// <summary>Unit of the routine.</summary>
    UnitName: string;
    /// <summary>The routine as the debug information spells it, without the
    /// unit (<c>TWidget.Create</c>).</summary>
    RoutineName: string;
    /// <summary>First source line of the routine in its own file; 0 when
    /// unknown.</summary>
    RoutineFirstLine: Integer;
    /// <summary>Last source line of the routine in its own file; 0 when
    /// unknown.</summary>
    RoutineLastLine: Integer;
    /// <summary>1-based source line.</summary>
    Line: Integer;
    /// <summary>Hits of the line in this routine.</summary>
    Hits: Int64;
    /// <summary>The LINE ran: some row of (file, line) has hits, in this
    /// routine or in another one that holds the same line (a second
    /// instantiation of a generic). The state every other query reports.</summary>
    LineCovered: Boolean;
  end;

  /// <summary>A source file as the store holds it.</summary>
  TStoreSourceFile = record
    /// <summary>Row id.</summary>
    Id: Int64;
    /// <summary>The identity key, with <c>#n</c> for a file kept apart from
    /// another of the same key.</summary>
    Identity: string;
    /// <summary>File name as the debug information recorded it.</summary>
    Name: string;
    /// <summary>Path the debug information recorded; often empty.</summary>
    RecordedPath: string;
    /// <summary>Where the file was found on this machine; empty when not found.</summary>
    ResolvedPath: string;
    /// <summary>SHA-256 of the file when it was first recorded; empty when it
    /// was not found.</summary>
    ContentHash: string;
    /// <summary>Lines of the file then; 0 when not found.</summary>
    LineCount: Integer;
    /// <summary>Some of its line records are measured or in a reference.</summary>
    InScope: Boolean;
    /// <summary>The row this one was kept apart from; 0 when none.</summary>
    ConflictOf: Int64;
    /// <summary>The resolved path, else the recorded one, else the name.</summary>
    function DisplayPath: string;
  end;

  /// <summary>One row of <c>sample_stat</c>: sample counts of a routine.
  /// Inclusive counts a sample once when the routine is anywhere on its
  /// stack, exclusive when it is the leaf; the <c>_cpu</c> columns count only
  /// the samples whose thread ran since its previous tick and whose leaf is not
  /// a wait frame.</summary>
  TStoreSampleStat = record
    MethodId: Int64;
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  /// <summary>One node of <c>sample_tree</c>: a call path, one root per
  /// thread (method -1).</summary>
  TStoreSampleTreeNode = record
    Id: Int64;
    /// <summary>0 for a thread's root (written as NULL).</summary>
    ParentId: Int64;
    MethodId: Int64;
    /// <summary>The <c>thread</c> row.</summary>
    ThreadId: Int64;
    Depth: Integer;
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  /// <summary>One row of <c>sample_edge</c>: samples in which the caller
  /// stood directly below the callee.</summary>
  TStoreSampleEdge = record
    CallerMethodId, CalleeMethodId: Int64;
    Samples: Int64;
  end;

  /// <summary>One row of <c>sample_line</c>: per source line of a routine,
  /// exclusive samples by the line of the program counter and inclusive ones
  /// by the line of each call site.</summary>
  TStoreSampleLine = record
    SourceFileId: Int64;
    Line: Integer;
    MethodId: Int64;
    Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64;
  end;

  /// <summary>One row of <c>thread</c>.</summary>
  TStoreThreadRow = record
    /// <summary>Row id, what <c>sample_tree.thread_id</c> names.</summary>
    Id: Int64;
    OsTid: Cardinal;
    /// <summary>Empty when the thread named itself nothing.</summary>
    Name: string;
    Samples: Int64;
    /// <summary>Milliseconds since the start of the collection.</summary>
    FirstMs, LastMs: Double;
  end;

  /// <summary>Everything a sampling collection has recorded, as written to
  /// the store: it replaces what an earlier write of the session left in the
  /// sampling tables (results are cumulative from the start of the
  /// collection, as in the reference profiler).</summary>
  TStoreSamplingResult = record
    Threads: TArray<TStoreThreadRow>;
    Stats:   TArray<TStoreSampleStat>;
    Tree:    TArray<TStoreSampleTreeNode>;
    Edges:   TArray<TStoreSampleEdge>;
    Lines:   TArray<TStoreSampleLine>;
    /// <summary><c>session.total_samples</c>: every sample taken.</summary>
    TotalSamples: Int64;
    /// <summary><c>session.samples_with_stack</c>: those with a stack.</summary>
    SamplesWithStack: Int64;
    /// <summary><c>session.duration_ms</c>.</summary>
    DurationMs: Double;
  end;

  /// <summary>One row of <c>timing_stat</c>: a routine, every call path of
  /// every thread together. Times in nanoseconds.</summary>
  TStoreTimingStat = record
    MethodId: Int64;
    Calls, TotalNs, SelfNs, MinNs, MaxNs, ExceptionLeaves: Int64;
  end;

  /// <summary>One row of <c>timing_tree</c>: one call path of one thread. A
  /// thread's root has no parent and method -1.</summary>
  TStoreTimingTreeNode = record
    Id, ParentId, MethodId, ThreadId: Int64;
    Depth: Integer;
    Calls, TotalNs, SelfNs: Int64;
  end;

  /// <summary>One row of <c>line_stat</c>: a source line of a routine, every
  /// thread together. Times in nanoseconds: self from the line's pass to the
  /// next line of the same activation of the routine, timed callees left out;
  /// total the same with them, the outermost activation of the line only.</summary>
  TStoreLineStat = record
    SourceFileId: Int64;
    Line: Integer;
    MethodId: Int64;
    Hits, SelfNs, TotalNs: Int64;
  end;

  /// <summary>Everything a timing collection has recorded, as written to the
  /// store: it replaces what an earlier write of the session left in the
  /// timing tables.</summary>
  TStoreTimingResult = record
    Threads: TArray<TStoreThreadRow>;
    Stats:   TArray<TStoreTimingStat>;
    Tree:    TArray<TStoreTimingTreeNode>;
    /// <summary>Line-level time; empty for a collection of routine level.</summary>
    Lines:   TArray<TStoreLineStat>;
    /// <summary><c>session.duration_ms</c>.</summary>
    DurationMs: Double;
  end;

  /// <summary>The results store of one session.</summary>
  TProfileStore = class
  private type
    TSourceFacts = record
      Found: Boolean;
      Hash: string;
      LineCount: Integer;
      ModifiedUtc: TDateTime;
    end;
    // Three Int64: no padding, so the dictionaries' default comparer, which
    // compares the record's bytes, sees only the fields.
    TLineKey = record
      FileId: Int64;
      Line: Int64;
      MethodId: Int64;
    end;
    THitState = record
      Hits: Int64;
      Exact: Boolean;
      LastRun: Int64;
      LastRunHits: Int64;
    end;
    // oSampled: a module a sampling collection names routines and lines of;
    // source files and routines as for the others, no coverage rows.
    TOrigin = (oMeasured, oReference, oSampled);
  private
    FDb:            TSqliteDatabase;
    FPath:          string;
    FReadOnly:      Boolean;
    FSharedVersion: Integer;
    FNativeVersion: Integer;
    FFacts:         TDictionary<string, TSourceFacts>;
    FLastTimings:   string;
    constructor CreateOn(Db: TSqliteDatabase; const Path: string; ReadOnly: Boolean);
    procedure Lap(var Clock: TStopwatch; const Phase: string);
    class function InKeyOrder<T>(Source: TDictionary<TLineKey, T>): TArray<TPair<TLineKey, T>>; static;
    procedure CreateSchema(const Session: TStoreSession; const ToolVersion: string);
    procedure CheckSchema;
    procedure RequireWritable;
    function  NowUtc: string;
    function  SourceFacts(const ResolvedPath: string): TSourceFacts;
    function  RegisterModuleCore(Origin: TOrigin; RunId: Int64; const Identity: TStoreModuleIdentity;
      Map: TModuleCodeMap; const Selected: TArray<Cardinal>; out StaleFiles: Integer): TStoreModule;
    function  AddNotice(const Kind: string; ModuleId, SourceFileId, RunId: Int64; const Detail: string;
      const ModuleName, SourceShown: string): TStoreNotice;
    procedure RecomputeSummaries(const Methods, Files: TArray<Int64>);
  public
    /// <summary>Creates a database file with an empty schema and the session row.</summary>
    /// <param name="Path">The file; must not exist.</param>
    /// <param name="Session">The session row.</param>
    /// <param name="ToolVersion">Written into <c>schema_info.tool_version</c>.</param>
    /// <returns>The store, open for writing.</returns>
    /// <exception cref="EProfileStoreError">The file exists.</exception>
    /// <exception cref="ESqliteUnavailable">SQLite cannot be loaded.</exception>
    class function CreateNew(const Path: string; const Session: TStoreSession;
      const ToolVersion: string): TProfileStore; static;
    /// <summary>Creates a private in-memory database: for tests, and for a
    /// front end that only wants to compute a report.</summary>
    /// <param name="Session">The session row.</param>
    /// <param name="ToolVersion">Written into <c>schema_info.tool_version</c>.</param>
    class function CreateInMemory(const Session: TStoreSession; const ToolVersion: string): TProfileStore; static;
    /// <summary>Opens an existing database and checks its schema.</summary>
    /// <remarks>A database written by a NEWER version (of the shared schema or
    /// of the native tables) is refused, naming both versions. An older native
    /// version is upgraded in place when opened for writing, by the migration
    /// steps from its version up; version 1 is the first, so none exist yet. A
    /// database without native tables (one the reference profiler wrote) is
    /// refused: it is not a store of this debugger.</remarks>
    /// <param name="Path">The file.</param>
    /// <param name="ReadOnly">Open for reading only.</param>
    /// <exception cref="EProfileStoreError">Missing, or a schema this build cannot use.</exception>
    class function Open(const Path: string; ReadOnly: Boolean = False): TProfileStore; static;
    /// <summary>Closes the database.</summary>
    destructor Destroy; override;

    /// <summary>The session row.</summary>
    function Session: TStoreSession;
    /// <summary>Changes the state of the session row.</summary>
    /// <param name="State">Collecting, Ready, Failed.</param>
    /// <param name="Error">Why it failed; empty otherwise.</param>
    procedure SetSessionState(const State: string; const Error: string = '');

    /// <summary>Starts a run: one execution of a program that adds results.</summary>
    /// <param name="Run">The program and its arguments.</param>
    /// <returns>The run id, passed to every write of the run.</returns>
    function BeginRun(const Run: TStoreRunInfo): Int64;
    /// <summary>Ends a run.</summary>
    /// <param name="RunId">The run.</param>
    /// <param name="ExitCode">The program's exit code.</param>
    /// <param name="State">Ready or Failed.</param>
    /// <param name="Stops">Stops the debugger reported during the run.</param>
    /// <param name="SyntheticCalls">Calls the debugger made into the program.</param>
    /// <param name="HasExitCode">False when the run did not end with an exit
    /// code of the program's own (the collection was stopped while it ran, the
    /// debugger ended it or detached): no exit code is stored.</param>
    procedure EndRun(RunId: Int64; ExitCode: Integer; const State: string; Stops: Integer = 0;
      SyntheticCalls: Integer = 0; HasExitCode: Boolean = True);
    /// <summary>Every run, oldest first.</summary>
    function Runs: TArray<TStoreRun>;

    /// <summary>Registers a measured module: the line records a collector
    /// armed in it.</summary>
    /// <remarks>Idempotent for a module identity: a second registration of the
    /// same build adds the run to it and adds nothing else. Source files,
    /// routines and lines are created as needed; source identity as described
    /// in the unit header.</remarks>
    /// <param name="RunId">The run the module took part in.</param>
    /// <param name="Identity">The module's identity.</param>
    /// <param name="Map">The module's code map. Module-relative RVAs; only read
    /// during the call.</param>
    /// <param name="Selected">Module-relative addresses of the records that are
    /// measured: the ones armed.</param>
    /// <returns>The registration hits are written through; the caller owns it.</returns>
    function RegisterModule(RunId: Int64; const Identity: TStoreModuleIdentity; Map: TModuleCodeMap;
      const Selected: TArray<Cardinal>): TStoreModule;
    /// <summary>Registers the line records of a module that samples landed
    /// in, for a sampling session: their source files and routines are created
    /// as <c>RegisterModule</c> creates them (the same source identity, the
    /// same <c>method</c> rows), and no coverage line is.</summary>
    /// <param name="RunId">The run.</param>
    /// <param name="Identity">The module's identity.</param>
    /// <param name="Map">Its code map; only read during the call.</param>
    /// <param name="Selected">Module-relative addresses of the line records
    /// that cover the sampled addresses.</param>
    /// <returns>The registration: each record's file, line and routine. The
    /// caller owns it.</returns>
    function RegisterSampledModule(RunId: Int64; const Identity: TStoreModuleIdentity; Map: TModuleCodeMap;
      const Selected: TArray<Cardinal>): TStoreModule;
    /// <summary>The <c>method</c> row of a routine known without source lines
    /// (a routine of the code map with no line record at the address, an
    /// export of a system library, code no symbol names), created when
    /// missing.</summary>
    /// <param name="ModuleName">File name of the module.</param>
    /// <param name="UnitName">The unit, or empty.</param>
    /// <param name="RoutineName">The routine as named.</param>
    /// <param name="FullName">The name reports show.</param>
    /// <param name="StartRva">Its first byte, module-relative; 0 when unknown.</param>
    /// <param name="IsWait">A routine a blocked thread waits in.</param>
    function EnsureMethod(const ModuleName, UnitName, RoutineName, FullName: string; StartRva: Cardinal;
      IsWait: Boolean): Int64;
    /// <summary>Replaces the sampling results of the session (threads,
    /// <c>sample_stat</c>, <c>sample_tree</c>, <c>sample_edge</c>,
    /// <c>sample_line</c>) and its sample totals, in one transaction.</summary>
    /// <param name="Results">What the collection has recorded so far.</param>
    procedure WriteSamplingResult(const Results: TStoreSamplingResult);
    /// <summary>Replaces the timing results of the session (threads,
    /// <c>timing_stat</c>, <c>timing_tree</c>, <c>line_stat</c>) and its
    /// duration, in one transaction.</summary>
    /// <param name="Results">What the collection has recorded so far.</param>
    procedure WriteTimingResult(const Results: TStoreTimingResult);
    /// <summary>Writes hits of a module.</summary>
    /// <remarks>Idempotent within a run: the collector passes everything it has
    /// recorded so far (a one-shot fires once per run; a counter's value is
    /// cumulative), at a snapshot and again at the end, and only what is new
    /// since the run's last write is added.</remarks>
    /// <param name="RunId">The run.</param>
    /// <param name="Module">The registration.</param>
    /// <param name="Rvas">Module-relative addresses that ran.</param>
    /// <param name="Counts">Nil for one-shot probes (the record ran at least
    /// once: "1+"); otherwise the count of each address, cumulative over the
    /// run.</param>
    /// <param name="Exact">With counts: False when they are lower bounds (a
    /// counting site that stopped counting, a one-shot folded into a count):
    /// the lines read "N+". Ignored without counts.</param>
    function AddHits(RunId: Int64; Module: TStoreModule; const Rvas: TArray<Cardinal>;
      const Counts: TArray<Int64> = nil; Exact: Boolean = True): TStoreHitResult;
    /// <summary>Forgets every hit; the lines, the routines and the reference stay.</summary>
    procedure ClearHits;
    /// <summary>Forgets what ONE run added, and lets that run add it again:
    /// the hits of earlier runs stay. In a session with one run this is
    /// <c>ClearHits</c>.</summary>
    /// <param name="RunId">The run.</param>
    /// <param name="Modules">The registrations of the modules the run wrote
    /// hits through; nil entries are skipped.</param>
    procedure ClearRunHits(RunId: Int64; const Modules: TArray<TStoreModule>);
    /// <summary>Records when the results were refreshed.</summary>
    /// <param name="Kind">snapshot, final or clear.</param>
    /// <param name="Events">Hits written.</param>
    /// <param name="Note">Free text.</param>
    /// <returns>The segment id.</returns>
    function AddSegment(const Kind: string; Events: Int64; const Note: string): Int64;

    /// <summary>Adds one binary of the project under test to the total: every
    /// selected line record becomes a line of the session, with zero hits until
    /// a measured module runs it.</summary>
    /// <remarks>Source files newer than the binary, and line records of a
    /// unit's own file past the end of that file, are reported (notices, and
    /// <c>StaleFiles</c>), not refused.</remarks>
    /// <param name="Identity">The binary's identity (<c>Path</c> is recorded).</param>
    /// <param name="Map">Its code map, built from the file.</param>
    /// <param name="Selected">The records in the reference's scope that a
    /// probe could take.</param>
    function AddReference(const Identity: TStoreModuleIdentity; Map: TModuleCodeMap;
      const Selected: TArray<Cardinal>): TStoreReferenceResult;
    /// <summary>Whether a reference fixes the total.</summary>
    function HasReference: Boolean;
    /// <summary>The binaries of the reference, in the order they were first
    /// added; a binary added again is listed once, as it was read last.</summary>
    function References: TArray<TStoreReference>;
    /// <summary>The source files of the reference, as a scope's reference set
    /// takes them: the resolved path, or the bare name of a file that was not
    /// found.</summary>
    function ReferenceFiles: TArray<string>;

    /// <summary>Totals of the session.</summary>
    function Totals: TCoverageTotals;
    /// <summary>Lines and lines covered by module, unit, file, class or routine,
    /// most uncovered lines first.</summary>
    /// <param name="Kind">What to group by.</param>
    function Summary(Kind: TCoverageSummaryKind): TArray<TCoverageSummaryRow>;
    /// <summary>Every source file.</summary>
    function SourceFiles: TArray<TStoreSourceFile>;
    /// <summary>The source files whose name, recorded path or resolved path
    /// matches.</summary>
    /// <param name="NameOrPath">A file name or a path; without regard to case.</param>
    function FindSourceFiles(const NameOrPath: string): TArray<TStoreSourceFile>;
    /// <summary>The lines with code of one source file, ascending.</summary>
    /// <param name="SourceFileId">The file.</param>
    function LinesOfFile(SourceFileId: Int64): TArray<TCoverageLineRow>;
    /// <summary>The lines with code, routine by routine: by file, then by the
    /// routine's first line, then by line.</summary>
    /// <param name="SourceFileId">One file; 0 for every file.</param>
    /// <param name="OnlyUncovered">Only lines that did not run (no row of the
    /// same file and line has hits).</param>
    function RoutineLines(SourceFileId: Int64 = 0; OnlyUncovered: Boolean = False): TArray<TCoverageRoutineLineRow>;
    /// <summary>Records free text about how a run went.</summary>
    /// <param name="RunId">The run.</param>
    /// <param name="Note">The text; replaces the run's note.</param>
    procedure SetRunNote(RunId: Int64; const Note: string);
    /// <summary>Everything noticed, oldest first.</summary>
    function Notices: TArray<TStoreNotice>;
    /// <summary>Rows of a table of this store; 0 when it does not exist.</summary>
    /// <param name="Table">A table name.</param>
    function CountOf(const Table: string): Int64;
    /// <summary>A consistent copy of the whole database, safe while another
    /// process writes.</summary>
    /// <param name="DestinationPath">The copy.</param>
    procedure BackupTo(const DestinationPath: string);

    /// <summary>The connection, for a front end's own read-only queries.</summary>
    property Database: TSqliteDatabase read FDb;
    /// <summary>The file, or <c>:memory:</c>.</summary>
    property Path: string read FPath;
    /// <summary><c>schema_info.version</c> of the open database.</summary>
    property SharedVersion: Integer read FSharedVersion;
    /// <summary><c>native_schema_info.version</c> of the open database.</summary>
    property NativeVersion: Integer read FNativeVersion;
    /// <summary>Opened for reading only.</summary>
    property ReadOnly: Boolean read FReadOnly;
    /// <summary>Where the last registration or write of hits spent its time,
    /// phase by phase (<c>"files 12 ms; lines 40 ms; ..."</c>): for reports
    /// and measurements.</summary>
    property LastTimings: string read FLastTimings;
  end;

/// <summary>The schema shared with the reference profiler, as this store
/// creates it: the reference's own DDL for the tables both products have.</summary>
function ProfileSharedSchemaSql: string;

/// <summary>The native tables.</summary>
function ProfileNativeSchemaSql: string;

/// <summary>The current time, UTC, ISO 8601 with milliseconds.</summary>
function ProfileUtcNow: string;

/// <summary>Whether a process exists: the server that wrote a run, for a run
/// the store still says is collecting.</summary>
/// <param name="Pid">The process id; 0 answers False.</param>
/// <returns>True for a live process, and for one this process may not open.</returns>
function ProfileProcessIsAlive(Pid: Cardinal): Boolean;

implementation

uses
  Winapi.Windows, System.Classes, System.IOUtils, System.DateUtils, System.Hash,
  System.Math, System.Generics.Defaults,
  PeImageFile, ProfileScope;

const
  // The reference profiler's DDL (ResultSchema.cs, version 4) for the tables
  // the two products share, character for character apart from the comments
  // and the PRAGMA, which is set separately. Its `type`, `alloc_by_type`,
  // `alloc_by_site`, `heap_snapshot` and `heap_by_type` tables are about a
  // managed heap and are not created.
  SHARED_SCHEMA =
    'CREATE TABLE schema_info ('#13#10 +
    '    version      INTEGER NOT NULL,'#13#10 +
    '    created_utc  TEXT    NOT NULL,'#13#10 +
    '    tool_version TEXT    NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE session ('#13#10 +
    '    id                 TEXT PRIMARY KEY,'#13#10 +
    '    mode               TEXT NOT NULL,'#13#10 +
    '    state              TEXT NOT NULL,'#13#10 +
    '    package            TEXT,'#13#10 +
    '    device_serial      TEXT,'#13#10 +
    '    started_utc        TEXT,'#13#10 +
    '    duration_ms        REAL,'#13#10 +
    '    trace_file         TEXT,'#13#10 +
    '    total_samples      INTEGER,'#13#10 +
    '    samples_with_stack INTEGER,'#13#10 +
    '    spec_json          TEXT,'#13#10 +
    '    error              TEXT'#13#10 +
    ');'#13#10 +
    'CREATE TABLE segment ('#13#10 +
    '    id        INTEGER PRIMARY KEY,'#13#10 +
    '    taken_utc TEXT    NOT NULL,'#13#10 +
    '    kind      TEXT    NOT NULL,'#13#10 +
    '    events    BIGINT  NOT NULL DEFAULT 0,'#13#10 +
    '    note      TEXT'#13#10 +
    ');'#13#10 +
    'CREATE TABLE method ('#13#10 +
    '    id                INTEGER PRIMARY KEY,'#13#10 +
    '    module            TEXT NOT NULL,'#13#10 +
    '    namespace         TEXT NOT NULL,'#13#10 +
    '    type_name         TEXT NOT NULL,'#13#10 +
    '    name              TEXT NOT NULL,'#13#10 +
    '    signature         TEXT NOT NULL,'#13#10 +
    '    full_name         TEXT NOT NULL,'#13#10 +
    '    runtime_method_id INTEGER NOT NULL,'#13#10 +
    '    is_wait_frame     INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    token             INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    source_file       TEXT,'#13#10 +
    '    source_start_line INTEGER,'#13#10 +
    '    source_end_line   INTEGER'#13#10 +
    ');'#13#10 +
    'CREATE INDEX ix_method_module_token ON method(module, token);'#13#10 +
    'CREATE INDEX ix_method_full_name ON method(full_name);'#13#10 +
    'CREATE TABLE thread ('#13#10 +
    '    id       INTEGER PRIMARY KEY,'#13#10 +
    '    os_tid   INTEGER NOT NULL,'#13#10 +
    '    name     TEXT,'#13#10 +
    '    samples  INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    first_ms REAL,'#13#10 +
    '    last_ms  REAL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE sample_stat ('#13#10 +
    '    method_id     INTEGER PRIMARY KEY REFERENCES method(id),'#13#10 +
    '    inclusive     INTEGER NOT NULL,'#13#10 +
    '    exclusive     INTEGER NOT NULL,'#13#10 +
    '    inclusive_cpu INTEGER NOT NULL,'#13#10 +
    '    exclusive_cpu INTEGER NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE sample_tree ('#13#10 +
    '    id            INTEGER PRIMARY KEY,'#13#10 +
    '    parent_id     INTEGER,'#13#10 +
    '    method_id     INTEGER NOT NULL,'#13#10 +
    '    thread_id     INTEGER NOT NULL,'#13#10 +
    '    depth         INTEGER NOT NULL,'#13#10 +
    '    inclusive     INTEGER NOT NULL,'#13#10 +
    '    exclusive     INTEGER NOT NULL,'#13#10 +
    '    inclusive_cpu INTEGER NOT NULL,'#13#10 +
    '    exclusive_cpu INTEGER NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE INDEX ix_sample_tree_parent ON sample_tree(parent_id);'#13#10 +
    'CREATE INDEX ix_sample_tree_method ON sample_tree(method_id);'#13#10 +
    'CREATE TABLE sample_edge ('#13#10 +
    '    caller_method_id INTEGER NOT NULL,'#13#10 +
    '    callee_method_id INTEGER NOT NULL,'#13#10 +
    '    samples          INTEGER NOT NULL,'#13#10 +
    '    PRIMARY KEY (caller_method_id, callee_method_id)'#13#10 +
    ');'#13#10 +
    'CREATE INDEX ix_sample_edge_callee ON sample_edge(callee_method_id);'#13#10 +
    'CREATE TABLE timing_stat ('#13#10 +
    '    method_id        INTEGER PRIMARY KEY REFERENCES method(id),'#13#10 +
    '    calls            BIGINT  NOT NULL,'#13#10 +
    '    total_ns         BIGINT  NOT NULL,'#13#10 +
    '    self_ns          BIGINT  NOT NULL,'#13#10 +
    '    min_ns           BIGINT  NOT NULL,'#13#10 +
    '    max_ns           BIGINT  NOT NULL,'#13#10 +
    '    exception_leaves INTEGER NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE timing_tree ('#13#10 +
    '    id        INTEGER PRIMARY KEY,'#13#10 +
    '    parent_id INTEGER,'#13#10 +
    '    method_id INTEGER NOT NULL,'#13#10 +
    '    thread_id INTEGER NOT NULL,'#13#10 +
    '    depth     INTEGER NOT NULL,'#13#10 +
    '    calls     BIGINT  NOT NULL,'#13#10 +
    '    total_ns  BIGINT  NOT NULL,'#13#10 +
    '    self_ns   BIGINT  NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE INDEX ix_timing_tree_parent ON timing_tree(parent_id);'#13#10 +
    'CREATE INDEX ix_timing_tree_method ON timing_tree(method_id);'#13#10;

  // Native tables. Wide counters are BIGINT for the reason the reference
  // gives: a client that believes the declared type (FireDAC) maps INTEGER to
  // 32 bits.
  NATIVE_SCHEMA =
    'CREATE TABLE native_schema_info ('#13#10 +
    '    version      INTEGER NOT NULL,'#13#10 +
    '    created_utc  TEXT    NOT NULL,'#13#10 +
    '    tool_version TEXT    NOT NULL'#13#10 +
    ');'#13#10 +
    // One row per execution of a program that added results.
    'CREATE TABLE run ('#13#10 +
    '    id              INTEGER PRIMARY KEY,'#13#10 +
    '    program         TEXT    NOT NULL,'#13#10 +
    '    arguments       TEXT,'#13#10 +
    '    started_utc     TEXT    NOT NULL,'#13#10 +
    '    ended_utc       TEXT,'#13#10 +
    '    state           TEXT    NOT NULL,'#13#10 +
    '    exit_code       INTEGER,'#13#10 +
    '    server_pid      INTEGER NOT NULL,'#13#10 +
    '    machine         TEXT,'#13#10 +
    '    stops           INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    synthetic_calls INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    note            TEXT'#13#10 +
    ');'#13#10 +
    // One row per module identity (a rebuilt binary is another row).
    'CREATE TABLE module ('#13#10 +
    '    id              INTEGER PRIMARY KEY,'#13#10 +
    '    identity        TEXT    NOT NULL UNIQUE,'#13#10 +
    '    name            TEXT    NOT NULL,'#13#10 +
    '    path            TEXT,'#13#10 +
    '    file_size       BIGINT  NOT NULL,'#13#10 +
    '    image_size      BIGINT  NOT NULL,'#13#10 +
    '    time_date_stamp BIGINT  NOT NULL,'#13#10 +
    '    bitness         INTEGER NOT NULL,'#13#10 +
    '    symbol_formats  TEXT,'#13#10 +
    '    is_reference    INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    is_measured     INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    records         INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    unmatched_hits  BIGINT  NOT NULL DEFAULT 0,'#13#10 +
    '    first_seen_utc  TEXT    NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE run_module ('#13#10 +
    '    run_id    INTEGER NOT NULL,'#13#10 +
    '    module_id INTEGER NOT NULL,'#13#10 +
    '    PRIMARY KEY (run_id, module_id)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    'CREATE TABLE source_file ('#13#10 +
    '    id            INTEGER PRIMARY KEY,'#13#10 +
    '    identity      TEXT    NOT NULL UNIQUE,'#13#10 +
    '    base_identity TEXT    NOT NULL,'#13#10 +
    '    name          TEXT    NOT NULL,'#13#10 +
    '    recorded_path TEXT,'#13#10 +
    '    resolved_path TEXT,'#13#10 +
    '    content_hash  TEXT,'#13#10 +
    '    line_count    INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    modified_utc  TEXT,'#13#10 +
    '    in_scope      INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    conflict_of   INTEGER NOT NULL DEFAULT 0'#13#10 +
    ');'#13#10 +
    'CREATE INDEX ix_source_file_base ON source_file(base_identity);'#13#10 +
    // The lines of each routine of each file, as first recorded: what tells two
    // files of one key apart (see the unit header). `routine` is
    // lower(unit) || '|' || name; `lines` is ascending, comma separated.
    'CREATE TABLE routine_lines ('#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    routine        TEXT    NOT NULL,'#13#10 +
    '    lines          TEXT    NOT NULL,'#13#10 +
    '    module_id      INTEGER NOT NULL,'#13#10 +
    '    PRIMARY KEY (source_file_id, routine, lines)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    // What makes two code-map routines one `method` row, and its source file.
    'CREATE TABLE method_identity ('#13#10 +
    '    method_id      INTEGER PRIMARY KEY,'#13#10 +
    '    identity       TEXT    NOT NULL UNIQUE,'#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    unit           TEXT    NOT NULL'#13#10 +
    ');'#13#10 +
    // The lines each module identity has, and how many of its records ran.
    'CREATE TABLE module_line ('#13#10 +
    '    module_id      INTEGER NOT NULL,'#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    line           INTEGER NOT NULL,'#13#10 +
    '    method_id      INTEGER NOT NULL,'#13#10 +
    '    records        INTEGER NOT NULL,'#13#10 +
    '    records_ran    INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    PRIMARY KEY (module_id, source_file_id, line, method_id)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    // Hits by (module, RVA): what a collector writes. last_run_* make a write
    // idempotent within a run.
    'CREATE TABLE coverage_hit ('#13#10 +
    '    module_id     INTEGER NOT NULL,'#13#10 +
    '    rva           INTEGER NOT NULL,'#13#10 +
    '    hits          BIGINT  NOT NULL,'#13#10 +
    '    exact         INTEGER NOT NULL,'#13#10 +
    '    last_run_id   INTEGER NOT NULL,'#13#10 +
    '    last_run_hits BIGINT  NOT NULL,'#13#10 +
    '    PRIMARY KEY (module_id, rva)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    // Per (file, line, routine): the aggregate every query reads.
    'CREATE TABLE coverage_line ('#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    line           INTEGER NOT NULL,'#13#10 +
    '    method_id      INTEGER NOT NULL,'#13#10 +
    '    records        INTEGER NOT NULL,'#13#10 +
    '    records_ran    INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    hits           BIGINT  NOT NULL DEFAULT 0,'#13#10 +
    '    hits_exact     INTEGER NOT NULL DEFAULT 1,'#13#10 +
    '    from_reference INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    from_measured  INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    PRIMARY KEY (source_file_id, line, method_id)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    'CREATE INDEX ix_coverage_line_method ON coverage_line(method_id);'#13#10 +
    'CREATE TABLE coverage_method ('#13#10 +
    '    method_id     INTEGER PRIMARY KEY,'#13#10 +
    '    lines         INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    lines_covered INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    calls         BIGINT  NOT NULL DEFAULT 0,'#13#10 +
    '    calls_exact   INTEGER NOT NULL DEFAULT 1'#13#10 +
    ');'#13#10 +
    'CREATE TABLE coverage_file ('#13#10 +
    '    source_file_id  INTEGER PRIMARY KEY,'#13#10 +
    '    lines           INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    lines_covered   INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    methods         INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    methods_covered INTEGER NOT NULL DEFAULT 0'#13#10 +
    ');'#13#10 +
    // The binaries that fix the total.
    'CREATE TABLE reference ('#13#10 +
    '    id              INTEGER PRIMARY KEY,'#13#10 +
    '    path            TEXT    NOT NULL,'#13#10 +
    '    module_id       INTEGER NOT NULL,'#13#10 +
    '    file_size       BIGINT  NOT NULL,'#13#10 +
    '    time_date_stamp BIGINT  NOT NULL,'#13#10 +
    '    modified_utc    TEXT,'#13#10 +
    '    symbol_format   TEXT,'#13#10 +
    '    read_utc        TEXT    NOT NULL,'#13#10 +
    '    lines           INTEGER NOT NULL,'#13#10 +
    '    stale_files     INTEGER NOT NULL'#13#10 +
    ');'#13#10 +
    'CREATE TABLE notice ('#13#10 +
    '    id             INTEGER PRIMARY KEY,'#13#10 +
    '    created_utc    TEXT    NOT NULL,'#13#10 +
    '    kind           TEXT    NOT NULL,'#13#10 +
    '    module_id      INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    source_file_id INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    run_id         INTEGER NOT NULL DEFAULT 0,'#13#10 +
    '    detail         TEXT    NOT NULL,'#13#10 +
    '    UNIQUE (kind, module_id, source_file_id)'#13#10 +
    ');'#13#10 +
    // Sampling and line-level time, per (file, line, routine): created now so
    // that their increments add no migration.
    'CREATE TABLE sample_line ('#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    line           INTEGER NOT NULL,'#13#10 +
    '    method_id      INTEGER NOT NULL,'#13#10 +
    '    inclusive      INTEGER NOT NULL,'#13#10 +
    '    exclusive      INTEGER NOT NULL,'#13#10 +
    '    inclusive_cpu  INTEGER NOT NULL,'#13#10 +
    '    exclusive_cpu  INTEGER NOT NULL,'#13#10 +
    '    PRIMARY KEY (source_file_id, line, method_id)'#13#10 +
    ') WITHOUT ROWID;'#13#10 +
    'CREATE TABLE line_stat ('#13#10 +
    '    source_file_id INTEGER NOT NULL,'#13#10 +
    '    line           INTEGER NOT NULL,'#13#10 +
    '    method_id      INTEGER NOT NULL,'#13#10 +
    '    hits           BIGINT  NOT NULL,'#13#10 +
    '    self_ns        BIGINT  NOT NULL,'#13#10 +
    '    total_ns       BIGINT  NOT NULL,'#13#10 +
    '    PRIMARY KEY (source_file_id, line, method_id)'#13#10 +
    ') WITHOUT ROWID;'#13#10;

function ProfileSharedSchemaSql: string;
begin
  Result := SHARED_SCHEMA;
end;

function ProfileNativeSchemaSql: string;
begin
  Result := NATIVE_SCHEMA;
end;

function ProfileUtcNow: string;
begin
  Result := DateToISO8601(TTimeZone.Local.ToUniversalTime(Now), True);
end;

function ProfileProcessIsAlive(Pid: Cardinal): Boolean;
begin
  if Pid = 0 then
    Exit(False);
  var Handle := OpenProcess(SYNCHRONIZE, False, Pid);
  // A process this one may not open exists.
  if Handle = 0 then
    Exit(GetLastError = ERROR_ACCESS_DENIED);
  try
    Result := WaitForSingleObject(Handle, 0) = WAIT_TIMEOUT;
  finally
    CloseHandle(Handle);
  end;
end;

function UtcText(Value: TDateTime): string;
begin
  if Value = 0 then
    Exit('');
  Result := DateToISO8601(Value, True);
end;

function BoolInt(Value: Boolean): Int64;
begin
  Result := Ord(Value);
end;

{ TStoreModuleIdentity }

function TStoreModuleIdentity.Key: string;
begin
  Result := Format('%s|%.8x|%.8x|%d', [Name.ToLowerInvariant, TimeDateStamp, ImageSize, FileSize]);
end;

class function TStoreModuleIdentity.FromFile(const Path, SymbolFormats: string): TStoreModuleIdentity;
begin
  Result := Default(TStoreModuleIdentity);
  var Image := TPeImageFile.Create(Path);
  try
    Result.Name          := ExtractFileName(Path);
    Result.Path          := Path;
    Result.FileSize      := Image.FileSize;
    Result.ImageSize     := Image.SizeOfImage;
    Result.TimeDateStamp := Image.TimeDateStamp;
    Result.Is64          := Image.Is64;
  finally
    Image.Free;
  end;
  Result.ModifiedUtc   := TFile.GetLastWriteTimeUtc(Path);
  Result.SymbolFormats := SymbolFormats;
end;

{ TStoreModule }

function TStoreModule.IndexOf(Rva: Cardinal): Integer;
begin
  var Lo := 0;
  var Hi := High(FRvas);
  while Lo <= Hi do begin
    var Mid := (Lo + Hi) shr 1;
    if FRvas[Mid] = Rva then
      Exit(Mid);
    if FRvas[Mid] < Rva then
      Lo := Mid + 1
    else
      Hi := Mid - 1;
  end;
  Result := -1;
end;

function TStoreModule.FileIdAt(Index: Integer): Int64;
begin
  Result := FFileIds[Index];
end;

function TStoreModule.LineAt(Index: Integer): Integer;
begin
  Result := FLines[Index];
end;

function TStoreModule.MethodIdAt(Index: Integer): Int64;
begin
  Result := FMethodIds[Index];
end;

{ TStoreSourceFile }

function TStoreSourceFile.DisplayPath: string;
begin
  Result := ResolvedPath;
  if Result = '' then
    Result := RecordedPath;
  if Result = '' then
    Result := Name;
end;

{ TProfileStore }

constructor TProfileStore.CreateOn(Db: TSqliteDatabase; const Path: string; ReadOnly: Boolean);
begin
  inherited Create;
  FDb := Db;
  FPath := Path;
  FReadOnly := ReadOnly;
  FFacts := TDictionary<string, TSourceFacts>.Create;
  FDb.SetBusyTimeout(PROFILE_STORE_BUSY_TIMEOUT_MS);
  // 32 MB of page cache instead of SQLite's 2 000 pages: the line tables of a
  // large module are tens of megabytes, and a write of hits touches all of them.
  FDb.Execute('PRAGMA cache_size = -32768');
end;

destructor TProfileStore.Destroy;
begin
  FFacts.Free;
  FDb.Free;
  inherited;
end;

class function TProfileStore.CreateNew(const Path: string; const Session: TStoreSession;
  const ToolVersion: string): TProfileStore;
begin
  if FileExists(Path) then
    raise EProfileStoreError.CreateFmt('the session database already exists: %s', [Path]);
  var Folder := ExtractFileDir(ExpandFileName(Path));
  if Folder <> '' then
    TDirectory.CreateDirectory(Folder);
  Result := TProfileStore.CreateOn(TSqliteDatabase.Create(Path), Path, False);
  try
    // The rollback journal, not WAL: the reference viewer's SQLite (FireDAC)
    // cannot open a WAL database read-only once its -shm file is gone, which
    // it is after the last writer closed it ("disk I/O error", measured). The
    // reference profiler's own databases are rollback-journal too: its
    // `PRAGMA journal_mode = WAL` runs inside a transaction, where SQLite
    // ignores it.
    Result.FDb.Execute('PRAGMA journal_mode = DELETE');
    Result.CreateSchema(Session, ToolVersion);
  except
    Result.Free;
    raise;
  end;
end;

class function TProfileStore.CreateInMemory(const Session: TStoreSession;
  const ToolVersion: string): TProfileStore;
begin
  Result := TProfileStore.CreateOn(TSqliteDatabase.Create(':memory:'), ':memory:', False);
  try
    Result.CreateSchema(Session, ToolVersion);
  except
    Result.Free;
    raise;
  end;
end;

class function TProfileStore.Open(const Path: string; ReadOnly: Boolean): TProfileStore;
begin
  if not FileExists(Path) then
    raise EProfileStoreError.CreateFmt('no session database at %s', [Path]);
  Result := TProfileStore.CreateOn(TSqliteDatabase.Create(Path, ReadOnly, False), Path, ReadOnly);
  try
    Result.CheckSchema;
  except
    Result.Free;
    raise;
  end;
end;

procedure TProfileStore.CreateSchema(const Session: TStoreSession; const ToolVersion: string);
begin
  FDb.BeginImmediate;
  try
    FDb.Execute(SHARED_SCHEMA);
    FDb.Execute(NATIVE_SCHEMA);
    var Now_ := NowUtc;
    for var Table in ['schema_info', 'native_schema_info'] do begin
      var Insert := FDb.Prepare('INSERT INTO ' + Table +
        ' (version, created_utc, tool_version) VALUES (:version, :created, :tool)');
      try
        if Table = 'schema_info' then
          Insert.BindInt64(':version', PROFILE_SHARED_SCHEMA_VERSION)
        else
          Insert.BindInt64(':version', PROFILE_NATIVE_SCHEMA_VERSION);
        Insert.BindText(':created', Now_);
        Insert.BindText(':tool', ToolVersion);
        Insert.Execute;
      finally
        Insert.Free;
      end;
    end;
    var Row := FDb.Prepare('INSERT INTO session (id, mode, state, package, started_utc, spec_json, error) ' +
      'VALUES (:id, :mode, :state, :package, :started, :spec, :error)');
    try
      Row.BindText(':id', Session.Id);
      Row.BindText(':mode', Session.Mode);
      Row.BindText(':state', Session.State);
      Row.BindTextOrNull(':package', Session.Package);
      Row.BindTextOrNull(':started', Session.StartedUtc);
      Row.BindTextOrNull(':spec', Session.SpecJson);
      Row.BindTextOrNull(':error', Session.Error);
      Row.Execute;
    finally
      Row.Free;
    end;
    FDb.Commit;
  except
    FDb.Rollback;
    raise;
  end;
  FSharedVersion := PROFILE_SHARED_SCHEMA_VERSION;
  FNativeVersion := PROFILE_NATIVE_SCHEMA_VERSION;
end;

procedure TProfileStore.CheckSchema;
begin
  if not FDb.TableExists('schema_info') then
    raise EProfileStoreError.CreateFmt('%s is not a session database: it has no schema_info table', [FPath]);
  FSharedVersion := FDb.ScalarInt64('SELECT version FROM schema_info LIMIT 1', 0);
  if FSharedVersion > PROFILE_SHARED_SCHEMA_VERSION then
    raise EProfileStoreError.CreateFmt('%s was written with version %d of the shared schema; this build ' +
      'reads up to version %d. Open it with a newer debugger.', [FPath, FSharedVersion, PROFILE_SHARED_SCHEMA_VERSION]);
  if not FDb.TableExists('native_schema_info') then
    raise EProfileStoreError.CreateFmt('%s was not written by this debugger (no native_schema_info table; ' +
      'shared schema version %d, tool "%s"): it is a database of the reference profiler.',
      [FPath, FSharedVersion, FDb.ScalarText('SELECT tool_version FROM schema_info LIMIT 1')]);
  FNativeVersion := FDb.ScalarInt64('SELECT version FROM native_schema_info LIMIT 1', 0);
  if FNativeVersion > PROFILE_NATIVE_SCHEMA_VERSION then
    raise EProfileStoreError.CreateFmt('%s was written with version %d of the native tables; this build ' +
      'reads up to version %d. Open it with a newer debugger.', [FPath, FNativeVersion, PROFILE_NATIVE_SCHEMA_VERSION]);
  if (FNativeVersion < PROFILE_NATIVE_SCHEMA_VERSION) and not FReadOnly then
    // The migration steps from each older version go here, applied in one
    // transaction. Version 1 is the first: an older one was never written.
    raise EProfileStoreError.CreateFmt('%s has version %d of the native tables, for which no upgrade exists',
      [FPath, FNativeVersion]);
end;

procedure TProfileStore.RequireWritable;
begin
  if FReadOnly then
    raise EProfileStoreError.CreateFmt('%s is open for reading only', [FPath]);
end;

function TProfileStore.NowUtc: string;
begin
  Result := ProfileUtcNow;
end;

function TProfileStore.Session: TStoreSession;
begin
  Result := Default(TStoreSession);
  var Query := FDb.Prepare('SELECT id, mode, state, package, started_utc, spec_json, error FROM session LIMIT 1');
  try
    if not Query.Step then
      Exit;
    Result.Id         := Query.ColumnText(0);
    Result.Mode       := Query.ColumnText(1);
    Result.State      := Query.ColumnText(2);
    Result.Package    := Query.ColumnText(3);
    Result.StartedUtc := Query.ColumnText(4);
    Result.SpecJson   := Query.ColumnText(5);
    Result.Error      := Query.ColumnText(6);
  finally
    Query.Free;
  end;
end;

procedure TProfileStore.SetSessionState(const State, Error: string);
begin
  RequireWritable;
  var Update := FDb.Prepare('UPDATE session SET state = :state, error = :error');
  try
    Update.BindText(':state', State);
    Update.BindTextOrNull(':error', Error);
    Update.Execute;
  finally
    Update.Free;
  end;
end;

function TProfileStore.BeginRun(const Run: TStoreRunInfo): Int64;
begin
  RequireWritable;
  var Insert := FDb.Prepare('INSERT INTO run (program, arguments, started_utc, state, server_pid, machine, note) ' +
    'VALUES (:program, :arguments, :started, ''Collecting'', :pid, :machine, :note)');
  try
    Insert.BindText(':program', Run.ProgramPath);
    Insert.BindTextOrNull(':arguments', Run.Arguments);
    Insert.BindText(':started', NowUtc);
    Insert.BindInt64(':pid', GetCurrentProcessId);
    Insert.BindTextOrNull(':machine', GetEnvironmentVariable('COMPUTERNAME'));
    Insert.BindTextOrNull(':note', Run.Note);
    Insert.Execute;
    Result := FDb.LastInsertRowId;
  finally
    Insert.Free;
  end;
end;

procedure TProfileStore.EndRun(RunId: Int64; ExitCode: Integer; const State: string; Stops,
  SyntheticCalls: Integer; HasExitCode: Boolean);
begin
  RequireWritable;
  var Update := FDb.Prepare('UPDATE run SET ended_utc = :ended, exit_code = :code, state = :state, ' +
    'stops = :stops, synthetic_calls = :calls WHERE id = :id');
  try
    Update.BindText(':ended', NowUtc);
    if HasExitCode then
      Update.BindInt64(':code', ExitCode)
    else
      Update.BindNull(':code');
    Update.BindText(':state', State);
    Update.BindInt64(':stops', Stops);
    Update.BindInt64(':calls', SyntheticCalls);
    Update.BindInt64(':id', RunId);
    Update.Execute;
  finally
    Update.Free;
  end;
end;

function TProfileStore.Runs: TArray<TStoreRun>;
begin
  var List := TList<TStoreRun>.Create;
  var Query := FDb.Prepare('SELECT id, program, arguments, started_utc, ended_utc, state, exit_code, ' +
    'server_pid, stops, synthetic_calls, note FROM run ORDER BY id');
  try
    while Query.Step do begin
      var Run := Default(TStoreRun);
      Run.Id             := Query.ColumnInt64(0);
      Run.ProgramPath    := Query.ColumnText(1);
      Run.Arguments      := Query.ColumnText(2);
      Run.StartedUtc     := Query.ColumnText(3);
      Run.EndedUtc       := Query.ColumnText(4);
      Run.State          := Query.ColumnText(5);
      Run.HasExitCode    := not Query.ColumnIsNull(6);
      Run.ExitCode       := Integer(Query.ColumnInt64(6));
      Run.ServerPid      := Cardinal(Query.ColumnInt64(7));
      Run.Stops          := Integer(Query.ColumnInt64(8));
      Run.SyntheticCalls := Integer(Query.ColumnInt64(9));
      Run.Note           := Query.ColumnText(10);
      List.Add(Run);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.SourceFacts(const ResolvedPath: string): TSourceFacts;
begin
  Result := Default(TSourceFacts);
  if ResolvedPath = '' then
    Exit;
  var Key := ResolvedPath.ToLowerInvariant;
  if FFacts.TryGetValue(Key, Result) then
    Exit;
  try
    var Bytes := TFile.ReadAllBytes(ResolvedPath);
    Result.Found := True;
    var Sha := THashSHA2.Create(THashSHA2.TSHA2Version.SHA256);
    Sha.Update(Bytes);
    Result.Hash := Sha.HashAsString;
    Result.ModifiedUtc := TFile.GetLastWriteTimeUtc(ResolvedPath);
    var Count := 0;
    for var B in Bytes do
      if B = 10 then
        Inc(Count);
    // A last line without a line break is a line as well.
    if (Length(Bytes) > 0) and (Bytes[High(Bytes)] <> 10) then
      Inc(Count);
    Result.LineCount := Count;
  except
    on EInOutError do
      Result := Default(TSourceFacts);
    on EFileNotFoundException do
      Result := Default(TSourceFacts);
    on EDirectoryNotFoundException do
      Result := Default(TSourceFacts);
  end;
  FFacts.Add(Key, Result);
end;

function TProfileStore.AddNotice(const Kind: string; ModuleId, SourceFileId, RunId: Int64;
  const Detail, ModuleName, SourceShown: string): TStoreNotice;
begin
  Result.Kind       := Kind;
  Result.Module     := ModuleName;
  Result.SourceFile := SourceShown;
  Result.Detail     := Detail;
  // One notice per kind, module and file: a module registered again in a later
  // run does not repeat what is already known.
  var Insert := FDb.Prepare('INSERT OR IGNORE INTO notice (created_utc, kind, module_id, source_file_id, run_id, ' +
    'detail) VALUES (:created, :kind, :module, :file, :run, :detail)');
  try
    Insert.BindText(':created', NowUtc);
    Insert.BindText(':kind', Kind);
    Insert.BindInt64(':module', ModuleId);
    Insert.BindInt64(':file', SourceFileId);
    Insert.BindInt64(':run', RunId);
    Insert.BindText(':detail', Detail);
    Insert.Execute;
  finally
    Insert.Free;
  end;
end;

function TProfileStore.RegisterModule(RunId: Int64; const Identity: TStoreModuleIdentity;
  Map: TModuleCodeMap; const Selected: TArray<Cardinal>): TStoreModule;
begin
  var Stale: Integer;
  Result := RegisterModuleCore(oMeasured, RunId, Identity, Map, Selected, Stale);
end;

function TProfileStore.RegisterSampledModule(RunId: Int64; const Identity: TStoreModuleIdentity;
  Map: TModuleCodeMap; const Selected: TArray<Cardinal>): TStoreModule;
begin
  var Stale: Integer;
  Result := RegisterModuleCore(oSampled, RunId, Identity, Map, Selected, Stale);
end;

function TProfileStore.EnsureMethod(const ModuleName, UnitName, RoutineName, FullName: string; StartRva: Cardinal;
  IsWait: Boolean): Int64;
begin
  RequireWritable;
  // Known by module, name and start: no source file to key it by.
  var Key := Format('nosource|%s|%s|%s|%d', [ModuleName.ToLowerInvariant, UnitName.ToLowerInvariant, RoutineName,
    StartRva]);
  var Find := FDb.Prepare('SELECT method_id FROM method_identity WHERE identity = :identity');
  try
    Find.BindText(':identity', Key);
    if Find.Step then
      Exit(Find.ColumnInt64(0));
  finally
    Find.Free;
  end;
  var ClassPart, RoutinePart: string;
  TProfileScope.SplitRoutineName(RoutineName, ClassPart, RoutinePart);
  FDb.BeginImmediate;
  try
    var Insert := FDb.Prepare('INSERT INTO method (module, namespace, type_name, name, signature, full_name, ' +
      'runtime_method_id, is_wait_frame) VALUES (:module, :namespace, :type, :name, '''', :full, :rva, :wait)');
    try
      Insert.BindText(':module', ModuleName);
      Insert.BindText(':namespace', UnitName);
      Insert.BindText(':type', ClassPart);
      Insert.BindText(':name', RoutinePart);
      Insert.BindText(':full', FullName);
      Insert.BindInt64(':rva', StartRva);
      Insert.BindInt64(':wait', Ord(IsWait));
      Insert.Execute;
      Result := FDb.LastInsertRowId;
    finally
      Insert.Free;
    end;
    var Link := FDb.Prepare('INSERT INTO method_identity (method_id, identity, source_file_id, unit) VALUES ' +
      '(:id, :identity, 0, :unit)');
    try
      Link.BindInt64(':id', Result);
      Link.BindText(':identity', Key);
      Link.BindText(':unit', UnitName);
      Link.Execute;
    finally
      Link.Free;
    end;
    FDb.Commit;
  except
    FDb.Rollback;
    raise;
  end;
end;

procedure TProfileStore.WriteSamplingResult(const Results: TStoreSamplingResult);

  procedure Bind4(Statement: TSqliteStatement; Inclusive, Exclusive, InclusiveCpu, ExclusiveCpu: Int64);
  begin
    Statement.BindInt64(':i', Inclusive);
    Statement.BindInt64(':e', Exclusive);
    Statement.BindInt64(':ic', InclusiveCpu);
    Statement.BindInt64(':ec', ExclusiveCpu);
  end;

  procedure WriteThreads;
  begin
    var Insert := FDb.Prepare('INSERT INTO thread (id, os_tid, name, samples, first_ms, last_ms) VALUES (:id, ' +
      ':tid, :name, :samples, :first, :last)');
    try
      for var Row in Results.Threads do begin
        Insert.BindInt64(':id', Row.Id);
        Insert.BindInt64(':tid', Row.OsTid);
        Insert.BindTextOrNull(':name', Row.Name);
        Insert.BindInt64(':samples', Row.Samples);
        Insert.BindDouble(':first', Row.FirstMs);
        Insert.BindDouble(':last', Row.LastMs);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteStats;
  begin
    var Insert := FDb.Prepare('INSERT INTO sample_stat (method_id, inclusive, exclusive, inclusive_cpu, ' +
      'exclusive_cpu) VALUES (:m, :i, :e, :ic, :ec)');
    try
      for var Row in Results.Stats do begin
        Insert.BindInt64(':m', Row.MethodId);
        Bind4(Insert, Row.Inclusive, Row.Exclusive, Row.InclusiveCpu, Row.ExclusiveCpu);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteTree;
  begin
    var Insert := FDb.Prepare('INSERT INTO sample_tree (id, parent_id, method_id, thread_id, depth, inclusive, ' +
      'exclusive, inclusive_cpu, exclusive_cpu) VALUES (:id, :p, :m, :t, :d, :i, :e, :ic, :ec)');
    try
      for var Row in Results.Tree do begin
        Insert.BindInt64(':id', Row.Id);
        if Row.ParentId = 0 then
          Insert.BindNull(':p')
        else
          Insert.BindInt64(':p', Row.ParentId);
        Insert.BindInt64(':m', Row.MethodId);
        Insert.BindInt64(':t', Row.ThreadId);
        Insert.BindInt64(':d', Row.Depth);
        Bind4(Insert, Row.Inclusive, Row.Exclusive, Row.InclusiveCpu, Row.ExclusiveCpu);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteEdges;
  begin
    var Insert := FDb.Prepare('INSERT INTO sample_edge (caller_method_id, callee_method_id, samples) VALUES ' +
      '(:c, :e, :s)');
    try
      for var Row in Results.Edges do begin
        Insert.BindInt64(':c', Row.CallerMethodId);
        Insert.BindInt64(':e', Row.CalleeMethodId);
        Insert.BindInt64(':s', Row.Samples);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteLines;
  begin
    var Insert := FDb.Prepare('INSERT INTO sample_line (source_file_id, line, method_id, inclusive, exclusive, ' +
      'inclusive_cpu, exclusive_cpu) VALUES (:f, :l, :m, :i, :e, :ic, :ec)');
    try
      for var Row in Results.Lines do begin
        Insert.BindInt64(':f', Row.SourceFileId);
        Insert.BindInt64(':l', Row.Line);
        Insert.BindInt64(':m', Row.MethodId);
        Bind4(Insert, Row.Inclusive, Row.Exclusive, Row.InclusiveCpu, Row.ExclusiveCpu);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

begin
  RequireWritable;
  FDb.BeginImmediate;
  try
    FDb.Execute('DELETE FROM thread; DELETE FROM sample_stat; DELETE FROM sample_tree; DELETE FROM sample_edge; ' +
      'DELETE FROM sample_line');
    WriteThreads;
    WriteStats;
    WriteTree;
    WriteEdges;
    WriteLines;
    var Update := FDb.Prepare('UPDATE session SET total_samples = :total, samples_with_stack = :stack, ' +
      'duration_ms = :duration');
    try
      Update.BindInt64(':total', Results.TotalSamples);
      Update.BindInt64(':stack', Results.SamplesWithStack);
      Update.BindDouble(':duration', Results.DurationMs);
      Update.Execute;
    finally
      Update.Free;
    end;
    FDb.Commit;
  except
    FDb.Rollback;
    raise;
  end;
end;

procedure TProfileStore.WriteTimingResult(const Results: TStoreTimingResult);

  procedure WriteThreads;
  begin
    var Insert := FDb.Prepare('INSERT INTO thread (id, os_tid, name, samples, first_ms, last_ms) VALUES (:id, ' +
      ':tid, :name, :samples, :first, :last)');
    try
      for var Row in Results.Threads do begin
        Insert.BindInt64(':id', Row.Id);
        Insert.BindInt64(':tid', Row.OsTid);
        Insert.BindTextOrNull(':name', Row.Name);
        Insert.BindInt64(':samples', Row.Samples);
        Insert.BindDouble(':first', Row.FirstMs);
        Insert.BindDouble(':last', Row.LastMs);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteStats;
  begin
    var Insert := FDb.Prepare('INSERT INTO timing_stat (method_id, calls, total_ns, self_ns, min_ns, max_ns, ' +
      'exception_leaves) VALUES (:m, :c, :t, :s, :mi, :ma, :x)');
    try
      for var Row in Results.Stats do begin
        Insert.BindInt64(':m', Row.MethodId);
        Insert.BindInt64(':c', Row.Calls);
        Insert.BindInt64(':t', Row.TotalNs);
        Insert.BindInt64(':s', Row.SelfNs);
        Insert.BindInt64(':mi', Row.MinNs);
        Insert.BindInt64(':ma', Row.MaxNs);
        Insert.BindInt64(':x', Row.ExceptionLeaves);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteTree;
  begin
    var Insert := FDb.Prepare('INSERT INTO timing_tree (id, parent_id, method_id, thread_id, depth, calls, ' +
      'total_ns, self_ns) VALUES (:id, :p, :m, :t, :d, :c, :tot, :s)');
    try
      for var Row in Results.Tree do begin
        Insert.BindInt64(':id', Row.Id);
        if Row.ParentId = 0 then
          Insert.BindNull(':p')
        else
          Insert.BindInt64(':p', Row.ParentId);
        Insert.BindInt64(':m', Row.MethodId);
        Insert.BindInt64(':t', Row.ThreadId);
        Insert.BindInt64(':d', Row.Depth);
        Insert.BindInt64(':c', Row.Calls);
        Insert.BindInt64(':tot', Row.TotalNs);
        Insert.BindInt64(':s', Row.SelfNs);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

  procedure WriteLines;
  begin
    if Length(Results.Lines) = 0 then
      Exit;
    var Insert := FDb.Prepare('INSERT INTO line_stat (source_file_id, line, method_id, hits, self_ns, total_ns) ' +
      'VALUES (:f, :l, :m, :h, :s, :t)');
    try
      for var Row in Results.Lines do begin
        Insert.BindInt64(':f', Row.SourceFileId);
        Insert.BindInt64(':l', Row.Line);
        Insert.BindInt64(':m', Row.MethodId);
        Insert.BindInt64(':h', Row.Hits);
        Insert.BindInt64(':s', Row.SelfNs);
        Insert.BindInt64(':t', Row.TotalNs);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

begin
  RequireWritable;
  FDb.BeginImmediate;
  try
    FDb.Execute('DELETE FROM thread; DELETE FROM timing_stat; DELETE FROM timing_tree; DELETE FROM line_stat');
    WriteThreads;
    WriteStats;
    WriteTree;
    WriteLines;
    var Update := FDb.Prepare('UPDATE session SET duration_ms = :duration');
    try
      Update.BindDouble(':duration', Results.DurationMs);
      Update.Execute;
    finally
      Update.Free;
    end;
    FDb.Commit;
  except
    FDb.Rollback;
    raise;
  end;
end;

function TProfileStore.AddReference(const Identity: TStoreModuleIdentity; Map: TModuleCodeMap;
  const Selected: TArray<Cardinal>): TStoreReferenceResult;
begin
  Result := Default(TStoreReferenceResult);
  var Module := RegisterModuleCore(oReference, 0, Identity, Map, Selected, Result.StaleFiles);
  try
    Result.Notices := Module.Notices;
    var Distinct := TDictionary<Int64, Boolean>.Create;
    try
      for var I := 0 to High(Module.FRvas) do
        Distinct.AddOrSetValue(Module.FFileIds[I] * 16777216 + Module.FLines[I], True);
      Result.Lines := Distinct.Count;
    finally
      Distinct.Free;
    end;
    var Insert := FDb.Prepare('INSERT INTO reference (path, module_id, file_size, time_date_stamp, modified_utc, ' +
      'symbol_format, read_utc, lines, stale_files) VALUES (:path, :module, :size, :stamp, :modified, :format, ' +
      ':read, :lines, :stale)');
    try
      Insert.BindText(':path', Identity.Path);
      Insert.BindInt64(':module', Module.ModuleId);
      Insert.BindInt64(':size', Identity.FileSize);
      Insert.BindInt64(':stamp', Identity.TimeDateStamp);
      Insert.BindTextOrNull(':modified', UtcText(Identity.ModifiedUtc));
      Insert.BindTextOrNull(':format', Identity.SymbolFormats);
      Insert.BindText(':read', NowUtc);
      Insert.BindInt64(':lines', Result.Lines);
      Insert.BindInt64(':stale', Result.StaleFiles);
      Insert.Execute;
      Result.ReferenceId := FDb.LastInsertRowId;
    finally
      Insert.Free;
    end;
  finally
    Module.Free;
  end;
end;

type
  // What one registration works out about one file of the code map.
  TFileWork = class
    Index:        Integer;      // into Map.Files
    BaseIdentity: string;
    ByName:       Boolean;      // keyed by the file name alone
    Shown:        string;
    Found:        Boolean;      // the resolved file could be read
    Hash:         string;
    LineCount:    Integer;
    ModifiedUtc:  TDateTime;
    HasSelected:  Boolean;
    MaxOwnLine:   Integer;      // highest line of a record of the unit whose own file this is
    // routine key -> its line lists in this module (several for overloads)
    Routines:     TDictionary<string, TList<string>>;
    FileId:       Int64;
    constructor Create;
    destructor Destroy; override;
  end;

constructor TFileWork.Create;
begin
  inherited Create;
  Routines := TObjectDictionary<string, TList<string>>.Create([doOwnsValues]);
end;

destructor TFileWork.Destroy;
begin
  Routines.Free;
  inherited;
end;

// The identity key of a file of a code map (see the unit header).
function FileIdentityOf(const SourceFile: TCodeMapFile; out ByName: Boolean): string;
begin
  ByName := False;
  var Resolved := TProfileScope.NormalizedAbsolutePath(SourceFile.ResolvedPath);
  if Resolved <> '' then
    Exit('path:' + Resolved);
  var Recorded := TProfileScope.NormalizedAbsolutePath(SourceFile.RecordedPath);
  if Recorded <> '' then
    Exit('recorded:' + Recorded);
  ByName := True;
  Result := 'name:' + SourceFile.Name.ToLowerInvariant;
end;

function DisplayOf(const SourceFile: TCodeMapFile): string;
begin
  Result := SourceFile.ResolvedPath;
  if Result = '' then
    Result := SourceFile.RecordedPath;
  if Result = '' then
    Result := SourceFile.Name;
end;

function LinesText(Lines: TList<Integer>): string;
begin
  Lines.Sort;
  var Builder := TStringBuilder.Create;
  try
    var Last := -1;
    for var Line in Lines do begin
      if Line = Last then
        Continue;
      if Builder.Length > 0 then
        Builder.Append(',');
      Builder.Append(Line);
      Last := Line;
    end;
    Result := Builder.ToString;
  finally
    Builder.Free;
  end;
end;

function RoutineKeyOf(Map: TModuleCodeMap; RoutineIndex: Integer): string;
begin
  var Routine := Map.Routines[RoutineIndex];
  Result := Map.UnitName(Routine.UnitIndex).ToLowerInvariant + '|' + Routine.Name;
end;

// Whether a file of the code map is the own source of the unit of a record.
function IsOwnFile(Map: TModuleCodeMap; const Rec: TCodeMapLine): Boolean;
begin
  var UnitName := Map.UnitName(Rec.UnitIndex);
  if UnitName = '' then
    Exit(False);
  Result := SameText(ChangeFileExt(Map.Files[Rec.FileIndex].Name, ''), UnitName);
end;

function TProfileStore.RegisterModuleCore(Origin: TOrigin; RunId: Int64; const Identity: TStoreModuleIdentity;
  Map: TModuleCodeMap; const Selected: TArray<Cardinal>; out StaleFiles: Integer): TStoreModule;
var
  Module:       TStoreModule;
  ModuleId:     Int64;
  Notices:      TList<TStoreNotice>;
  Work:         TObjectDictionary<Integer, TFileWork>;
  LineIndexes:  TArray<Integer>;   // per selected record: index into Map.Lines
  AffectedMethods, AffectedFiles: TDictionary<Int64, Boolean>;
  ModuleExisted: Boolean;
  // Prepared once per registration: a large module has 100 000 routines.
  FindMethod, InsertMethod, LinkMethod, SummarizeMethod: TSqliteStatement;
  Clock:        TStopwatch;

  procedure Note(const Kind: string; FileId: Int64; const Shown, Detail: string);
  begin
    Notices.Add(AddNotice(Kind, ModuleId, FileId, RunId, Detail, Identity.Name, Shown));
  end;

  // The module row: one per identity.
  // ModuleExisted: the module was registered before with the same origin
  // (measured, or reference), so its lines are known.
  function ModuleRow: Int64;
  begin
    var Find := FDb.Prepare('SELECT id, is_measured, is_reference FROM module WHERE identity = :identity');
    try
      Find.BindText(':identity', Identity.Key);
      if Find.Step then begin
        ModuleExisted := Find.ColumnInt64(1 + Ord(Origin = oReference)) <> 0;
        Exit(Find.ColumnInt64(0));
      end;
    finally
      Find.Free;
    end;
    var Insert := FDb.Prepare('INSERT INTO module (identity, name, path, file_size, image_size, time_date_stamp, ' +
      'bitness, symbol_formats, first_seen_utc) VALUES (:identity, :name, :path, :size, :image, :stamp, :bits, ' +
      ':formats, :seen)');
    try
      Insert.BindText(':identity', Identity.Key);
      Insert.BindText(':name', Identity.Name);
      Insert.BindTextOrNull(':path', Identity.Path);
      Insert.BindInt64(':size', Identity.FileSize);
      Insert.BindInt64(':image', Identity.ImageSize);
      Insert.BindInt64(':stamp', Identity.TimeDateStamp);
      Insert.BindInt64(':bits', 32 + 32 * Ord(Identity.Is64));
      Insert.BindTextOrNull(':formats', Identity.SymbolFormats);
      Insert.BindText(':seen', NowUtc);
      Insert.Execute;
      Result := FDb.LastInsertRowId;
    finally
      Insert.Free;
    end;
  end;

  // The records asked for that the map has, ascending and once each.
  procedure TakeSelection;
  begin
    var Sorted := Copy(Selected);
    TArray.Sort<Cardinal>(Sorted);
    var Rvas := TList<Cardinal>.Create;
    var Indexes := TList<Integer>.Create;
    try
      for var I := 0 to High(Sorted) do begin
        if (I > 0) and (Sorted[I] = Sorted[I - 1]) then
          Continue;
        var LineIndex := Map.FindLine(Sorted[I]);
        if LineIndex < 0 then begin
          Inc(Module.FNotRecords);
          Continue;
        end;
        Rvas.Add(Sorted[I]);
        Indexes.Add(LineIndex);
      end;
      Module.FRvas := Rvas.ToArray;
      LineIndexes := Indexes.ToArray;
    finally
      Indexes.Free;
      Rvas.Free;
    end;
  end;

  function WorkFor(FileIndex: Integer): TFileWork;
  begin
    if Work.TryGetValue(FileIndex, Result) then
      Exit;
    Result := TFileWork.Create;
    Result.Index := FileIndex;
    Result.BaseIdentity := FileIdentityOf(Map.Files[FileIndex], Result.ByName);
    Result.Shown := DisplayOf(Map.Files[FileIndex]);
    var Facts := SourceFacts(Map.Files[FileIndex].ResolvedPath);
    Result.Found       := Facts.Found;
    Result.Hash        := Facts.Hash;
    Result.LineCount   := Facts.LineCount;
    Result.ModifiedUtc := Facts.ModifiedUtc;
    Work.Add(FileIndex, Result);
  end;

  // Which files are needed: those of the selected records, and the file a
  // routine of a selected record is keyed by (its first record's file).
  procedure CollectFiles;
  begin
    for var LineIndex in LineIndexes do begin
      var Rec := Map.Lines[LineIndex];
      WorkFor(Rec.FileIndex).HasSelected := True;
      if Rec.RoutineIndex >= 0 then
        WorkFor(Map.Lines[Map.Routines[Rec.RoutineIndex].FirstLine].FileIndex);
    end;
  end;

  // The line lists of every routine in every file that has selected records,
  // over ALL the routine's records (not only the selected ones): what the
  // check of source identity compares. And the highest own-unit line.
  procedure CollectRoutineLines;
  begin
    // (file, routine) -> lines; (file, unit) -> whether it is the unit's own
    // file. Integer keys: a large module has three million records.
    var Pending := TObjectDictionary<Int64, TList<Integer>>.Create([doOwnsValues]);
    var Own := TDictionary<Int64, Boolean>.Create;
    try
      for var I := 0 to High(Map.Lines) do begin
        var Rec := Map.Lines[I];
        var FileWork: TFileWork;
        if not Work.TryGetValue(Rec.FileIndex, FileWork) or not FileWork.HasSelected then
          Continue;
        var OwnKey := (Int64(Rec.FileIndex) shl 32) or Cardinal(Rec.UnitIndex);
        var IsOwn: Boolean;
        if not Own.TryGetValue(OwnKey, IsOwn) then begin
          IsOwn := IsOwnFile(Map, Rec);
          Own.Add(OwnKey, IsOwn);
        end;
        if IsOwn and (Rec.Line > FileWork.MaxOwnLine) then
          FileWork.MaxOwnLine := Rec.Line;
        if Rec.RoutineIndex < 0 then
          Continue;
        var Key := (Int64(Rec.FileIndex) shl 32) or Cardinal(Rec.RoutineIndex);
        var Lines: TList<Integer>;
        if not Pending.TryGetValue(Key, Lines) then begin
          Lines := TList<Integer>.Create;
          Pending.Add(Key, Lines);
        end;
        Lines.Add(Rec.Line);
      end;
      for var Pair in Pending do begin
        var FileWork := Work[Integer(Pair.Key shr 32)];
        var Name := RoutineKeyOf(Map, Integer(Pair.Key and $FFFFFFFF));
        var Lists: TList<string>;
        if not FileWork.Routines.TryGetValue(Name, Lists) then begin
          Lists := TList<string>.Create;
          FileWork.Routines.Add(Name, Lists);
        end;
        Lists.Add(LinesText(Pair.Value));
      end;
    finally
      Own.Free;
      Pending.Free;
    end;
  end;

  // The session's line lists of one source file row.
  function StoredRoutines(FileId: Int64): TObjectDictionary<string, TList<string>>;
  begin
    Result := TObjectDictionary<string, TList<string>>.Create([doOwnsValues]);
    var Query := FDb.Prepare('SELECT routine, lines FROM routine_lines WHERE source_file_id = :file');
    try
      Query.BindInt64(':file', FileId);
      while Query.Step do begin
        var Name := Query.ColumnText(0);
        var Lists: TList<string>;
        if not Result.TryGetValue(Name, Lists) then begin
          Lists := TList<string>.Create;
          Result.Add(Name, Lists);
        end;
        Lists.Add(Query.ColumnText(1));
      end;
    finally
      Query.Free;
    end;
  end;

  function ShareAList(A, B: TList<string>): Boolean;
  begin
    for var Item in A do
      if B.Contains(Item) then
        Exit(True);
    Result := False;
  end;

  // Whether a file of this module is the file a source_file row stands for.
  // Of the routines the two have in common, those with a line list in common
  // agree, the others disagree. The same unit compiled for the other bitness
  // disagrees on a routine or two (measured on the fixtures: one frame more or
  // less on the first line, one record more in a nested try); two different
  // files, or a source edited above a routine, disagree on all the routines
  // they share. So: more agreements than disagreements is the same file, and
  // Differs names the routines whose lines differ; otherwise Why says which
  // routine refutes it.
  function SameFile(FileWork: TFileWork; FileId: Int64; out Why, Differs: string): Boolean;
  begin
    Why := '';
    Differs := '';
    var Stored := StoredRoutines(FileId);
    try
      // A row made only to key a routine elsewhere has no lines yet: nothing
      // to contradict.
      if Stored.Count = 0 then
        Exit(True);
      var Agree := 0;
      var Disagree := 0;
      for var Pair in FileWork.Routines do begin
        var Theirs: TList<string>;
        if not Stored.TryGetValue(Pair.Key, Theirs) then
          Continue;
        if ShareAList(Pair.Value, Theirs) then begin
          Inc(Agree);
          Continue;
        end;
        Inc(Disagree);
        if Disagree > 3 then
          Continue;
        if Differs <> '' then
          Differs := Differs + '; ';
        Differs := Differs + Format('%s has lines %s here and %s in the session',
          [Pair.Key.Substring(Pair.Key.IndexOf('|') + 1), Pair.Value[0], Theirs[0]]);
      end;
      if (Disagree > 0) and (Agree <= Disagree) then begin
        Why := Format('%d of the %d routines both have disagree: %s', [Disagree, Agree + Disagree, Differs]);
        Exit(False);
      end;
      if FileWork.ByName and (Agree = 0) and (FileWork.Routines.Count > 0) then begin
        Why := 'it is known by its name only and has no routine in common with the file of that name in the session';
        Exit(False);
      end;
      if Disagree > 0 then
        Differs := Format('%d of the %d routines both have differ: %s', [Disagree, Agree + Disagree, Differs]);
      Result := True;
    finally
      Stored.Free;
    end;
  end;

  function InsertSourceFile(FileWork: TFileWork; const Identity_: string; ConflictOf: Int64): Int64;
  begin
    var SourceFile := Map.Files[FileWork.Index];
    var Insert := FDb.Prepare('INSERT INTO source_file (identity, base_identity, name, recorded_path, ' +
      'resolved_path, content_hash, line_count, modified_utc, conflict_of) VALUES (:identity, :base, :name, ' +
      ':recorded, :resolved, :hash, :lines, :modified, :conflict)');
    try
      Insert.BindText(':identity', Identity_);
      Insert.BindText(':base', FileWork.BaseIdentity);
      Insert.BindText(':name', SourceFile.Name);
      Insert.BindTextOrNull(':recorded', SourceFile.RecordedPath);
      Insert.BindTextOrNull(':resolved', SourceFile.ResolvedPath);
      Insert.BindTextOrNull(':hash', FileWork.Hash);
      Insert.BindInt64(':lines', FileWork.LineCount);
      Insert.BindTextOrNull(':modified', UtcText(FileWork.ModifiedUtc));
      Insert.BindInt64(':conflict', ConflictOf);
      Insert.Execute;
      Result := FDb.LastInsertRowId;
    finally
      Insert.Free;
    end;
  end;

  procedure CheckContent(FileWork: TFileWork; FileId: Int64; const StoredHash: string);
  begin
    if (StoredHash = '') or (FileWork.Hash = '') or SameText(StoredHash, FileWork.Hash) then
      Exit;
    Note(NOTICE_CONTENT_CHANGED, FileId, FileWork.Shown, Format('%s changed on disk since the session first ' +
      'recorded it; its line records were merged because their routines agree', [FileWork.Shown]));
  end;

  // Finds or creates the source_file row a file of this module is.
  procedure ResolveFile(FileWork: TFileWork);
  begin
    var Candidates := TList<Int64>.Create;
    var Hashes := TList<string>.Create;
    try
      var Query := FDb.Prepare('SELECT id, content_hash FROM source_file WHERE base_identity = :base ORDER BY id');
      try
        Query.BindText(':base', FileWork.BaseIdentity);
        while Query.Step do begin
          Candidates.Add(Query.ColumnInt64(0));
          Hashes.Add(Query.ColumnText(1));
        end;
      finally
        Query.Free;
      end;
      var FirstWhy := '';
      for var I := 0 to Candidates.Count - 1 do begin
        var Why := '';
        var Differs := '';
        // A file needed only to key a routine is not checked: it has no lines
        // of its own in this registration.
        if FileWork.HasSelected and not SameFile(FileWork, Candidates[I], Why, Differs) then begin
          if FirstWhy = '' then
            FirstWhy := Why;
          Continue;
        end;
        FileWork.FileId := Candidates[I];
        CheckContent(FileWork, FileWork.FileId, Hashes[I]);
        if Differs <> '' then
          Note(NOTICE_LINES_DIFFER, FileWork.FileId, FileWork.Shown, Format('%s of %s is the file the session ' +
            'holds, but %s; their hits are kept on the lines each module recorded', [FileWork.Shown, Identity.Name,
            Differs]));
        Exit;
      end;
      if Candidates.Count = 0 then begin
        FileWork.FileId := InsertSourceFile(FileWork, FileWork.BaseIdentity, 0);
        Exit;
      end;
      FileWork.FileId := InsertSourceFile(FileWork, FileWork.BaseIdentity + '#' + IntToStr(Candidates.Count + 1),
        Candidates[0]);
      Note(NOTICE_IDENTITY_CONFLICT, FileWork.FileId, FileWork.Shown, Format('%s of %s is not the file the ' +
        'session holds under that name (%s); its lines are kept apart', [FileWork.Shown, Identity.Name, FirstWhy]));
    finally
      Hashes.Free;
      Candidates.Free;
    end;
  end;

  procedure StoreRoutineLines(FileWork: TFileWork);
  begin
    var Insert := FDb.Prepare('INSERT OR IGNORE INTO routine_lines (source_file_id, routine, lines, module_id) ' +
      'VALUES (:file, :routine, :lines, :module)');
    try
      for var Pair in FileWork.Routines do
        for var Lines in Pair.Value do begin
          Insert.BindInt64(':file', FileWork.FileId);
          Insert.BindText(':routine', Pair.Key);
          Insert.BindText(':lines', Lines);
          Insert.BindInt64(':module', ModuleId);
          Insert.Execute;
        end;
    finally
      Insert.Free;
    end;
    var Scope := FDb.Prepare('UPDATE source_file SET in_scope = 1 WHERE id = :id');
    try
      Scope.BindInt64(':id', FileWork.FileId);
      Scope.Execute;
    finally
      Scope.Free;
    end;
  end;

  // Source newer than the binary, or a line record of a unit's own file past
  // the end of the file: what the binary was built from is not what is on
  // disk. Reported, never refused.
  procedure CheckStaleness(FileWork: TFileWork);
  begin
    if not FileWork.HasSelected then
      Exit;
    if not FileWork.Found then begin
      if Origin = oReference then
        Note(NOTICE_SOURCE_NOT_FOUND, FileWork.FileId, FileWork.Shown, Format('%s was not found: whether it ' +
          'still matches %s cannot be checked', [FileWork.Shown, Identity.Name]));
      Exit;
    end;
    var Stale := False;
    if (Identity.ModifiedUtc > 0) and (FileWork.ModifiedUtc > Identity.ModifiedUtc) then begin
      Stale := True;
      Note(NOTICE_SOURCE_NEWER, FileWork.FileId, FileWork.Shown, Format('%s (%s) is newer than %s (%s): the ' +
        'binary was built from an earlier version of it', [FileWork.Shown, UtcText(FileWork.ModifiedUtc),
        Identity.Name, UtcText(Identity.ModifiedUtc)]));
    end;
    if FileWork.MaxOwnLine > FileWork.LineCount then begin
      Stale := True;
      Note(NOTICE_LINE_BEYOND_END, FileWork.FileId, FileWork.Shown, Format('%s has a line record on line %d ' +
        'and the file has %d lines: it is not the source %s was built from', [Identity.Name, FileWork.MaxOwnLine,
        FileWork.LineCount, FileWork.Shown]));
    end;
    if Stale then
      Inc(StaleFiles);
  end;

  function MethodOf(RoutineIndex, LineIndex: Integer): Int64;
  begin
    var Rec := Map.Lines[LineIndex];
    var UnitName, Name, KeyedFile: string;
    var KeyFileId: Int64;
    var StartLine, EndLine: Integer;
    var StartRva: Cardinal;
    if RoutineIndex < 0 then begin
      // Records outside every routine range that a collector measured anyway
      // (x64: an anonymous method's body only .pdata knows): one pseudo-routine
      // per unit and file.
      UnitName  := Map.UnitName(Rec.UnitIndex);
      Name      := PROFILE_OUTSIDE_ROUTINES;
      KeyFileId := Work[Rec.FileIndex].FileId;
      KeyedFile := Work[Rec.FileIndex].Shown;
      StartLine := 0;
      EndLine   := 0;
      StartRva  := 0;
    end else begin
      var Routine := Map.Routines[RoutineIndex];
      UnitName  := Map.UnitName(Routine.UnitIndex);
      Name      := Routine.Name;
      var Main  := Map.Lines[Routine.FirstLine].FileIndex;
      KeyFileId := Work[Main].FileId;
      KeyedFile := Work[Main].Shown;
      StartLine := MaxInt;
      EndLine   := 0;
      for var I := Routine.FirstLine to Routine.FirstLine + Routine.LineCount - 1 do
        if Map.Lines[I].FileIndex = Main then begin
          StartLine := Min(StartLine, Map.Lines[I].Line);
          EndLine   := Max(EndLine, Map.Lines[I].Line);
        end;
      StartRva := Routine.StartRva;
    end;
    var Key := Format('%s|%s|%d|%d', [UnitName.ToLowerInvariant, Name, KeyFileId, StartLine]);
    FindMethod.BindText(':identity', Key);
    if FindMethod.Step then begin
      Result := FindMethod.ColumnInt64(0);
      FindMethod.Reset;
      Exit;
    end;
    FindMethod.Reset;
    var ClassPart, RoutinePart: string;
    TProfileScope.SplitRoutineName(Name, ClassPart, RoutinePart);
    var FullName := Name;
    if UnitName <> '' then
      FullName := UnitName + '.' + Name;
    InsertMethod.BindText(':module', Identity.Name);
    InsertMethod.BindText(':namespace', UnitName);
    InsertMethod.BindText(':type', ClassPart);
    InsertMethod.BindText(':name', RoutinePart);
    InsertMethod.BindText(':full', FullName);
    InsertMethod.BindInt64(':rva', StartRva);
    InsertMethod.BindText(':file', KeyedFile);
    if StartLine > 0 then begin
      InsertMethod.BindInt64(':first', StartLine);
      InsertMethod.BindInt64(':last', EndLine);
    end else begin
      InsertMethod.BindNull(':first');
      InsertMethod.BindNull(':last');
    end;
    InsertMethod.Execute;
    Result := FDb.LastInsertRowId;
    LinkMethod.BindInt64(':id', Result);
    LinkMethod.BindText(':identity', Key);
    LinkMethod.BindInt64(':file', KeyFileId);
    LinkMethod.BindText(':unit', UnitName);
    LinkMethod.Execute;
    // A sampling session has no coverage summary.
    if Origin = oSampled then
      Exit;
    SummarizeMethod.BindInt64(':id', Result);
    SummarizeMethod.Execute;
  end;

  procedure PrepareMethodStatements;
  begin
    FindMethod := FDb.Prepare('SELECT method_id FROM method_identity WHERE identity = :identity');
    InsertMethod := FDb.Prepare('INSERT INTO method (module, namespace, type_name, name, signature, full_name, ' +
      'runtime_method_id, source_file, source_start_line, source_end_line) VALUES (:module, :namespace, :type, ' +
      ':name, '''', :full, :rva, :file, :first, :last)');
    LinkMethod := FDb.Prepare('INSERT INTO method_identity (method_id, identity, source_file_id, unit) ' +
      'VALUES (:id, :identity, :file, :unit)');
    SummarizeMethod := FDb.Prepare('INSERT OR IGNORE INTO coverage_method (method_id) VALUES (:id)');
  end;

  // Every selected record's routine row, its file row and whether it is the
  // routine's entry.
  procedure AttributeRecords;
  begin
    var Count := Length(LineIndexes);
    SetLength(Module.FFileIds, Count);
    SetLength(Module.FLines, Count);
    SetLength(Module.FMethodIds, Count);
    SetLength(Module.FIsEntry, Count);
    var Methods := TDictionary<string, Int64>.Create;
    try
      for var I := 0 to Count - 1 do begin
        var Rec := Map.Lines[LineIndexes[I]];
        var Key := IntToStr(Rec.RoutineIndex);
        if Rec.RoutineIndex < 0 then
          Key := Key + '/' + IntToStr(Rec.UnitIndex) + '/' + IntToStr(Rec.FileIndex);
        var MethodId: Int64;
        if not Methods.TryGetValue(Key, MethodId) then begin
          MethodId := MethodOf(Rec.RoutineIndex, LineIndexes[I]);
          Methods.Add(Key, MethodId);
        end;
        Module.FFileIds[I]   := Work[Rec.FileIndex].FileId;
        Module.FLines[I]     := Rec.Line;
        Module.FMethodIds[I] := MethodId;
        Module.FIsEntry[I]   := (Rec.RoutineIndex >= 0) and (Map.Routines[Rec.RoutineIndex].FirstLine = LineIndexes[I]);
      end;
    finally
      Methods.Free;
    end;
  end;

  // The lines a module registered before: a module registered again in a
  // later run (the same build) writes only what is new.
  function KnownLines: TDictionary<TLineKey, Boolean>;
  begin
    Result := TDictionary<TLineKey, Boolean>.Create;
    if not ModuleExisted then
      Exit;
    var Query := FDb.Prepare('SELECT source_file_id, line, method_id FROM module_line WHERE module_id = :module');
    try
      Query.BindInt64(':module', ModuleId);
      while Query.Step do begin
        var Key: TLineKey;
        Key.FileId := Query.ColumnInt64(0);
        Key.Line := Query.ColumnInt64(1);
        Key.MethodId := Query.ColumnInt64(2);
        Result.AddOrSetValue(Key, True);
      end;
    finally
      Query.Free;
    end;
  end;

  // module_line and coverage_line rows, with the number of records of each
  // line in this module.
  procedure StoreLines;
  begin
    var Records := TDictionary<TLineKey, Integer>.Create;
    var Known := KnownLines;
    try
      for var I := 0 to High(Module.FRvas) do begin
        var Key: TLineKey;
        Key.FileId := Module.FFileIds[I];
        Key.Line := Module.FLines[I];
        Key.MethodId := Module.FMethodIds[I];
        if Known.ContainsKey(Key) then
          Continue;
        var Count := 0;
        Records.TryGetValue(Key, Count);
        Records.AddOrSetValue(Key, Count + 1);
        AffectedMethods.AddOrSetValue(Key.MethodId, True);
        AffectedFiles.AddOrSetValue(Key.FileId, True);
      end;
      var ModuleLine := FDb.Prepare('INSERT OR IGNORE INTO module_line (module_id, source_file_id, line, method_id, ' +
        'records) VALUES (:module, :file, :line, :method, :records)');
      var NewLine := FDb.Prepare('INSERT OR IGNORE INTO coverage_line (source_file_id, line, method_id, records) ' +
        'VALUES (:file, :line, :method, :records)');
      var OriginColumn := 'from_measured';
      if Origin = oReference then
        OriginColumn := 'from_reference';
      var Update := FDb.Prepare('UPDATE coverage_line SET records = MAX(records, :records), ' + OriginColumn +
        ' = 1 WHERE source_file_id = :file AND line = :line AND method_id = :method');
      try
        for var Pair in InKeyOrder<Integer>(Records) do begin
          for var Statement in [ModuleLine, NewLine, Update] do begin
            Statement.BindInt64(':file', Pair.Key.FileId);
            Statement.BindInt64(':line', Pair.Key.Line);
            Statement.BindInt64(':method', Pair.Key.MethodId);
            Statement.BindInt64(':records', Pair.Value);
          end;
          ModuleLine.BindInt64(':module', ModuleId);
          ModuleLine.Execute;
          NewLine.Execute;
          Update.Execute;
        end;
      finally
        Update.Free;
        NewLine.Free;
        ModuleLine.Free;
      end;
    finally
      Known.Free;
      Records.Free;
    end;
  end;

  procedure MarkModule;
  begin
    var Flag := 'is_measured';
    if Origin = oReference then
      Flag := 'is_reference';
    var Update := FDb.Prepare('UPDATE module SET ' + Flag + ' = 1, records = MAX(records, :records) WHERE id = :id');
    try
      Update.BindInt64(':records', Length(Module.FRvas));
      Update.BindInt64(':id', ModuleId);
      Update.Execute;
    finally
      Update.Free;
    end;
    if RunId <= 0 then
      Exit;
    var Link := FDb.Prepare('INSERT OR IGNORE INTO run_module (run_id, module_id) VALUES (:run, :module)');
    try
      Link.BindInt64(':run', RunId);
      Link.BindInt64(':module', ModuleId);
      Link.Execute;
    finally
      Link.Free;
    end;
  end;

begin
  RequireWritable;
  if Map = nil then
    raise EArgumentNilException.Create('TProfileStore.RegisterModule: no code map');
  StaleFiles := 0;
  ModuleExisted := False;
  FLastTimings := '';
  Clock := TStopwatch.StartNew;
  Module := TStoreModule.Create;
  Notices := TList<TStoreNotice>.Create;
  Work := TObjectDictionary<Integer, TFileWork>.Create([doOwnsValues]);
  AffectedMethods := TDictionary<Int64, Boolean>.Create;
  AffectedFiles := TDictionary<Int64, Boolean>.Create;
  FindMethod := nil;
  InsertMethod := nil;
  LinkMethod := nil;
  SummarizeMethod := nil;
  try
    Module.FName := Identity.Name;
    Module.FKey := Identity.Key;
    TakeSelection;
    CollectFiles;
    CollectRoutineLines;
    Lap(Clock, 'map');
    FDb.BeginImmediate;
    try
      ModuleId := ModuleRow;
      Module.FModuleId := ModuleId;
      // Files with selected records first: their identity is checked, and a
      // file needed only to key a routine then finds the row they chose.
      for var FileWork in Work.Values do
        if FileWork.HasSelected then
          ResolveFile(FileWork);
      for var FileWork in Work.Values do
        if not FileWork.HasSelected then
          ResolveFile(FileWork);
      for var FileWork in Work.Values do
        if FileWork.HasSelected then begin
          StoreRoutineLines(FileWork);
          CheckStaleness(FileWork);
        end;
      Lap(Clock, 'files');
      PrepareMethodStatements;
      AttributeRecords;
      Lap(Clock, 'routines');
      if Origin <> oSampled then
        StoreLines;
      MarkModule;
      Lap(Clock, 'lines');
      RecomputeSummaries(AffectedMethods.Keys.ToArray, AffectedFiles.Keys.ToArray);
      Lap(Clock, 'summaries');
      FDb.Commit;
      Lap(Clock, 'commit');
    except
      FDb.Rollback;
      raise;
    end;
    Module.FNotices := Notices.ToArray;
    Result := Module;
    Module := nil;
  finally
    SummarizeMethod.Free;
    LinkMethod.Free;
    InsertMethod.Free;
    FindMethod.Free;
    AffectedFiles.Free;
    AffectedMethods.Free;
    Work.Free;
    Notices.Free;
    Module.Free;
  end;
end;

procedure TProfileStore.Lap(var Clock: TStopwatch; const Phase: string);
begin
  FLastTimings := FLastTimings + Format('%s %.0f ms; ', [Phase, Clock.Elapsed.TotalMilliseconds]);
  Clock := TStopwatch.StartNew;
end;

class function TProfileStore.InKeyOrder<T>(Source: TDictionary<TLineKey, T>): TArray<TPair<TLineKey, T>>;
begin
  // The order of the primary keys of coverage_line and module_line: written
  // in hash order, 700 000 updates of a large module touched pages at random
  // and took 14 s (measured); in key order they walk the B-tree.
  Result := Source.ToArray;
  TArray.Sort<TPair<TLineKey, T>>(Result, TComparer<TPair<TLineKey, T>>.Construct(
    function(const A, B: TPair<TLineKey, T>): Integer
    begin
      Result := CompareValue(A.Key.FileId, B.Key.FileId);
      if Result = 0 then
        Result := CompareValue(A.Key.Line, B.Key.Line);
      if Result = 0 then
        Result := CompareValue(A.Key.MethodId, B.Key.MethodId);
    end));
end;

procedure TProfileStore.RecomputeSummaries(const Methods, Files: TArray<Int64>);

  // The ids into a temporary table of this connection, emptied first.
  procedure Fill(const Table: string; const Ids: TArray<Int64>);
  begin
    FDb.Execute('CREATE TEMP TABLE IF NOT EXISTS ' + Table + ' (id INTEGER PRIMARY KEY); DELETE FROM temp.' + Table);
    var Insert := FDb.Prepare('INSERT OR IGNORE INTO temp.' + Table + ' (id) VALUES (:id)');
    try
      for var Id in Ids do begin
        Insert.BindInt64(':id', Id);
        Insert.Execute;
      end;
    finally
      Insert.Free;
    end;
  end;

begin
  // One pass over the affected rows of coverage_line each, through its
  // indexes, rather than one statement per routine: a large module has
  // 100 000 of them. A line is covered when any of its rows ran (hits are
  // never negative), so COUNT(DISTINCT ...) over the rows that ran counts it.
  if Length(Methods) > 0 then begin
    Fill('affected_method', Methods);
    FDb.Execute('INSERT OR REPLACE INTO coverage_method (method_id, lines, lines_covered, calls, calls_exact) ' +
      'SELECT cl.method_id, COUNT(*), SUM(CASE WHEN cl.hits > 0 THEN 1 ELSE 0 END), cm.calls, cm.calls_exact ' +
      'FROM coverage_line cl JOIN coverage_method cm ON cm.method_id = cl.method_id ' +
      'WHERE cl.method_id IN (SELECT id FROM temp.affected_method) GROUP BY cl.method_id');
  end;
  if Length(Files) > 0 then begin
    Fill('affected_file', Files);
    FDb.Execute('INSERT OR REPLACE INTO coverage_file (source_file_id, lines, lines_covered, methods, ' +
      'methods_covered) SELECT source_file_id, COUNT(DISTINCT line), ' +
      'COUNT(DISTINCT CASE WHEN hits > 0 THEN line END), COUNT(DISTINCT method_id), ' +
      'COUNT(DISTINCT CASE WHEN hits > 0 THEN method_id END) FROM coverage_line ' +
      'WHERE source_file_id IN (SELECT id FROM temp.affected_file) GROUP BY source_file_id');
  end;
end;

function TProfileStore.AddHits(RunId: Int64; Module: TStoreModule; const Rvas: TArray<Cardinal>;
  const Counts: TArray<Int64>; Exact: Boolean): TStoreHitResult;
var
  Known:   TDictionary<Cardinal, THitState>;
  Deltas:  TDictionary<TLineKey, Int64>;
  Inexact: TDictionary<TLineKey, Boolean>;
  Calls:   TDictionary<Int64, Int64>;
  CallsInexact: TDictionary<Int64, Boolean>;
  NewlyRanLines: TDictionary<TLineKey, Boolean>;
  Ran:     TDictionary<TLineKey, Integer>;
  Changed: TList<Cardinal>;
  IsNew:   TDictionary<Cardinal, Boolean>;
  OneShot: Boolean;
  LowerBound: Boolean;

  procedure LoadKnownHits;
  begin
    var Query := FDb.Prepare('SELECT rva, hits, exact, last_run_id, last_run_hits FROM coverage_hit ' +
      'WHERE module_id = :module');
    try
      Query.BindInt64(':module', Module.ModuleId);
      while Query.Step do begin
        var State: THitState;
        State.Hits        := Query.ColumnInt64(1);
        State.Exact       := Query.ColumnInt64(2) <> 0;
        State.LastRun     := Query.ColumnInt64(3);
        State.LastRunHits := Query.ColumnInt64(4);
        Known.Add(Cardinal(Query.ColumnInt64(0)), State);
      end;
    finally
      Query.Free;
    end;
  end;

  function KeyAt(Index: Integer): TLineKey;
  begin
    Result.FileId   := Module.FFileIds[Index];
    Result.Line     := Module.FLines[Index];
    Result.MethodId := Module.FMethodIds[Index];
  end;

  procedure AddTo(Map_: TDictionary<TLineKey, Int64>; const Key: TLineKey; Value: Int64);
  begin
    var Sum: Int64 := 0;
    Map_.TryGetValue(Key, Sum);
    Map_.AddOrSetValue(Key, Sum + Value);
  end;

  // One address: what it adds since this run last wrote it.
  procedure Apply(Rva: Cardinal; RunCount: Int64);
  begin
    var Index := Module.IndexOf(Rva);
    if Index < 0 then begin
      Inc(Result.Unmatched);
      Exit;
    end;
    Inc(Result.Accepted);
    var State: THitState;
    var Existed := Known.TryGetValue(Rva, State);
    if not Existed then begin
      State := Default(THitState);
      State.Exact := True;
    end;
    var Delta := RunCount;
    if State.LastRun = RunId then
      Delta := RunCount - State.LastRunHits;
    // A counter that went backwards was reset (a clear in the program's
    // lifetime): what it holds now is new.
    if Delta < 0 then
      Delta := RunCount;
    State.LastRun := RunId;
    State.LastRunHits := RunCount;
    if Delta = 0 then begin
      Known.AddOrSetValue(Rva, State);
      Exit;
    end;
    State.Hits := State.Hits + Delta;
    State.Exact := State.Exact and not LowerBound;
    Known.AddOrSetValue(Rva, State);
    Changed.Add(Rva);
    if not Existed then begin
      IsNew.Add(Rva, True);
      Inc(Result.NewlyRan);
      NewlyRanLines.AddOrSetValue(KeyAt(Index), True);
    end;
    AddTo(Deltas, KeyAt(Index), Delta);
    if LowerBound then
      Inexact.AddOrSetValue(KeyAt(Index), True);
    if Module.FIsEntry[Index] then begin
      var Sum: Int64 := 0;
      Calls.TryGetValue(Module.FMethodIds[Index], Sum);
      Calls.AddOrSetValue(Module.FMethodIds[Index], Sum + Delta);
      if LowerBound then
        CallsInexact.AddOrSetValue(Module.FMethodIds[Index], True);
    end;
  end;

  procedure WriteHitRows;
  begin
    var Insert := FDb.Prepare('INSERT INTO coverage_hit (module_id, rva, hits, exact, last_run_id, last_run_hits) ' +
      'VALUES (:module, :rva, :hits, :exact, :run, :runhits)');
    var Update := FDb.Prepare('UPDATE coverage_hit SET hits = :hits, exact = :exact, last_run_id = :run, ' +
      'last_run_hits = :runhits WHERE module_id = :module AND rva = :rva');
    try
      for var Rva in Changed do begin
        var State := Known[Rva];
        var Statement := Update;
        if IsNew.ContainsKey(Rva) then
          Statement := Insert;
        Statement.BindInt64(':module', Module.ModuleId);
        Statement.BindInt64(':rva', Rva);
        Statement.BindInt64(':hits', State.Hits);
        Statement.BindInt64(':exact', BoolInt(State.Exact));
        Statement.BindInt64(':run', State.LastRun);
        Statement.BindInt64(':runhits', State.LastRunHits);
        Statement.Execute;
      end;
    finally
      Update.Free;
      Insert.Free;
    end;
  end;

  // How many records of each newly ran line have run in this module, over
  // every run, written into module_line; the caller takes the maximum into
  // coverage_line with the hits.
  procedure WriteRecordsRan;
  begin
    if NewlyRanLines.Count = 0 then
      Exit;
    for var I := 0 to High(Module.FRvas) do begin
      var Key := KeyAt(I);
      if not NewlyRanLines.ContainsKey(Key) or not Known.ContainsKey(Module.FRvas[I]) then
        Continue;
      var Count := 0;
      Ran.TryGetValue(Key, Count);
      Ran.AddOrSetValue(Key, Count + 1);
    end;
    var ModuleLine := FDb.Prepare('UPDATE module_line SET records_ran = :ran WHERE module_id = :module AND ' +
      'source_file_id = :file AND line = :line AND method_id = :method');
    try
      for var Pair in InKeyOrder<Integer>(Ran) do begin
        ModuleLine.BindInt64(':ran', Pair.Value);
        ModuleLine.BindInt64(':module', Module.ModuleId);
        ModuleLine.BindInt64(':file', Pair.Key.FileId);
        ModuleLine.BindInt64(':line', Pair.Key.Line);
        ModuleLine.BindInt64(':method', Pair.Key.MethodId);
        ModuleLine.Execute;
      end;
    finally
      ModuleLine.Free;
    end;
  end;

  // One update per line row: the hits it gained, whether they were counted
  // exactly, and the records that ran.
  procedure WriteLineHits;
  begin
    var Update := FDb.Prepare('UPDATE coverage_line SET hits = hits + :delta, ' +
      'hits_exact = CASE WHEN :inexact = 1 THEN 0 ELSE hits_exact END, ' +
      'records_ran = MAX(records_ran, :ran) ' +
      'WHERE source_file_id = :file AND line = :line AND method_id = :method');
    try
      for var Pair in InKeyOrder<Int64>(Deltas) do begin
        var RanCount := 0;
        Ran.TryGetValue(Pair.Key, RanCount);
        Update.BindInt64(':delta', Pair.Value);
        Update.BindInt64(':inexact', BoolInt(Inexact.ContainsKey(Pair.Key)));
        Update.BindInt64(':ran', RanCount);
        Update.BindInt64(':file', Pair.Key.FileId);
        Update.BindInt64(':line', Pair.Key.Line);
        Update.BindInt64(':method', Pair.Key.MethodId);
        Update.Execute;
      end;
    finally
      Update.Free;
    end;
    var Entry := FDb.Prepare('UPDATE coverage_method SET calls = calls + :delta, ' +
      'calls_exact = CASE WHEN :inexact = 1 THEN 0 ELSE calls_exact END WHERE method_id = :id');
    try
      for var Pair in Calls do begin
        Entry.BindInt64(':delta', Pair.Value);
        Entry.BindInt64(':inexact', BoolInt(CallsInexact.ContainsKey(Pair.Key)));
        Entry.BindInt64(':id', Pair.Key);
        Entry.Execute;
      end;
    finally
      Entry.Free;
    end;
  end;

  procedure CountUnmatched;
  begin
    if Result.Unmatched = 0 then
      Exit;
    var Update := FDb.Prepare('UPDATE module SET unmatched_hits = unmatched_hits + :count WHERE id = :id');
    try
      Update.BindInt64(':count', Result.Unmatched);
      Update.BindInt64(':id', Module.ModuleId);
      Update.Execute;
    finally
      Update.Free;
    end;
    AddNotice(NOTICE_UNMATCHED_HITS, Module.ModuleId, 0, RunId, Format('%s: hits at addresses that are no ' +
      'registered line record (%d in the run that first had them)', [Module.Name, Result.Unmatched]),
      Module.Name, '');
  end;

  procedure Recompute;
  begin
    var Methods := TDictionary<Int64, Boolean>.Create;
    var Files := TDictionary<Int64, Boolean>.Create;
    try
      for var Key in NewlyRanLines.Keys do begin
        Methods.AddOrSetValue(Key.MethodId, True);
        Files.AddOrSetValue(Key.FileId, True);
      end;
      RecomputeSummaries(Methods.Keys.ToArray, Files.Keys.ToArray);
    finally
      Files.Free;
      Methods.Free;
    end;
  end;

begin
  RequireWritable;
  if Module = nil then
    raise EArgumentNilException.Create('TProfileStore.AddHits: no module');
  if (Counts <> nil) and (Length(Counts) <> Length(Rvas)) then
    raise EArgumentException.Create('TProfileStore.AddHits: one count per address, or none');
  Result := Default(TStoreHitResult);
  var Total := TStopwatch.StartNew;
  var Clock := TStopwatch.StartNew;
  FLastTimings := '';
  OneShot := Counts = nil;
  // A one-shot says only that the record ran; a count may be a lower bound too.
  LowerBound := OneShot or not Exact;
  Known := TDictionary<Cardinal, THitState>.Create;
  Deltas := TDictionary<TLineKey, Int64>.Create;
  Inexact := TDictionary<TLineKey, Boolean>.Create;
  Calls := TDictionary<Int64, Int64>.Create;
  CallsInexact := TDictionary<Int64, Boolean>.Create;
  NewlyRanLines := TDictionary<TLineKey, Boolean>.Create;
  Ran := TDictionary<TLineKey, Integer>.Create;
  Changed := TList<Cardinal>.Create;
  IsNew := TDictionary<Cardinal, Boolean>.Create;
  try
    FDb.BeginImmediate;
    try
      Lap(Clock, 'lock');
      // Read inside the write lock: a second process appending to the same
      // module waits here, and then sees what the first one wrote.
      LoadKnownHits;
      for var I := 0 to High(Rvas) do begin
        var Count: Int64 := 1;
        if not OneShot then
          Count := Counts[I];
        if Count > 0 then
          Apply(Rvas[I], Count);
      end;
      Lap(Clock, 'apply');
      WriteHitRows;
      Lap(Clock, 'records');
      WriteRecordsRan;
      WriteLineHits;
      Lap(Clock, 'lines');
      CountUnmatched;
      Recompute;
      Lap(Clock, 'summaries');
      FDb.Commit;
      Lap(Clock, 'commit');
    except
      FDb.Rollback;
      raise;
    end;
  finally
    IsNew.Free;
    Changed.Free;
    Ran.Free;
    NewlyRanLines.Free;
    CallsInexact.Free;
    Calls.Free;
    Inexact.Free;
    Deltas.Free;
    Known.Free;
  end;
  Result.Milliseconds := Total.Elapsed.TotalMilliseconds;
end;

procedure TProfileStore.ClearHits;
begin
  RequireWritable;
  FDb.BeginImmediate;
  try
    FDb.Execute('DELETE FROM coverage_hit;' +
      'UPDATE module_line SET records_ran = 0;' +
      'UPDATE coverage_line SET hits = 0, hits_exact = 1, records_ran = 0;' +
      'UPDATE coverage_method SET lines_covered = 0, calls = 0, calls_exact = 1;' +
      'UPDATE coverage_file SET lines_covered = 0, methods_covered = 0;' +
      'UPDATE module SET unmatched_hits = 0;');
    FDb.Commit;
  except
    FDb.Rollback;
    raise;
  end;
end;

procedure TProfileStore.ClearRunHits(RunId: Int64; const Modules: TArray<TStoreModule>);
var
  Deltas: TDictionary<TLineKey, Int64>;
  Calls:  TDictionary<Int64, Int64>;

  function KeyAt(Module: TStoreModule; Index: Integer): TLineKey;
  begin
    Result.FileId   := Module.FFileIds[Index];
    Result.Line     := Module.FLines[Index];
    Result.MethodId := Module.FMethodIds[Index];
  end;

  // What the run added through one module, address by address; then the
  // module's own rows without it.
  procedure ClearModule(Module: TStoreModule);
  begin
    var Touched := TDictionary<TLineKey, Boolean>.Create;
    var StillRan := TDictionary<Cardinal, Boolean>.Create;
    var Ran := TDictionary<TLineKey, Integer>.Create;
    try
      var Added := FDb.Prepare('SELECT rva, last_run_hits FROM coverage_hit WHERE module_id = :module AND ' +
        'last_run_id = :run AND last_run_hits > 0');
      try
        Added.BindInt64(':module', Module.ModuleId);
        Added.BindInt64(':run', RunId);
        while Added.Step do begin
          var Index := Module.IndexOf(Cardinal(Added.ColumnInt64(0)));
          if Index < 0 then
            Continue;
          var Delta := Added.ColumnInt64(1);
          var Key := KeyAt(Module, Index);
          var Sum: Int64 := 0;
          Deltas.TryGetValue(Key, Sum);
          Deltas.AddOrSetValue(Key, Sum + Delta);
          Touched.AddOrSetValue(Key, True);
          if not Module.FIsEntry[Index] then
            Continue;
          Sum := 0;
          Calls.TryGetValue(Key.MethodId, Sum);
          Calls.AddOrSetValue(Key.MethodId, Sum + Delta);
        end;
      finally
        Added.Free;
      end;
      if Touched.Count = 0 then
        Exit;

      var Forget := FDb.Prepare('UPDATE coverage_hit SET hits = hits - last_run_hits, last_run_hits = 0, ' +
        'last_run_id = 0 WHERE module_id = :module AND last_run_id = :run');
      try
        Forget.BindInt64(':module', Module.ModuleId);
        Forget.BindInt64(':run', RunId);
        Forget.Execute;
      finally
        Forget.Free;
      end;
      var Drop := FDb.Prepare('DELETE FROM coverage_hit WHERE module_id = :module AND hits <= 0');
      try
        Drop.BindInt64(':module', Module.ModuleId);
        Drop.Execute;
      finally
        Drop.Free;
      end;

      // How many records of each touched line still ran in this module.
      var Left := FDb.Prepare('SELECT rva FROM coverage_hit WHERE module_id = :module');
      try
        Left.BindInt64(':module', Module.ModuleId);
        while Left.Step do
          StillRan.AddOrSetValue(Cardinal(Left.ColumnInt64(0)), True);
      finally
        Left.Free;
      end;
      for var I := 0 to High(Module.FRvas) do begin
        var Key := KeyAt(Module, I);
        if not Touched.ContainsKey(Key) then
          Continue;
        var Count := 0;
        Ran.TryGetValue(Key, Count);
        if StillRan.ContainsKey(Module.FRvas[I]) then
          Inc(Count);
        Ran.AddOrSetValue(Key, Count);
      end;
      var ModuleLine := FDb.Prepare('UPDATE module_line SET records_ran = :ran WHERE module_id = :module AND ' +
        'source_file_id = :file AND line = :line AND method_id = :method');
      try
        for var Pair in InKeyOrder<Integer>(Ran) do begin
          ModuleLine.BindInt64(':ran', Pair.Value);
          ModuleLine.BindInt64(':module', Module.ModuleId);
          ModuleLine.BindInt64(':file', Pair.Key.FileId);
          ModuleLine.BindInt64(':line', Pair.Key.Line);
          ModuleLine.BindInt64(':method', Pair.Key.MethodId);
          ModuleLine.Execute;
        end;
      finally
        ModuleLine.Free;
      end;
    finally
      Ran.Free;
      StillRan.Free;
      Touched.Free;
    end;
  end;

  // The aggregates every query reads, without what the run had added.
  procedure WriteLinesAndCalls;
  begin
    var Line := FDb.Prepare('UPDATE coverage_line SET hits = MAX(hits - :delta, 0), records_ran = (SELECT ' +
      'COALESCE(MAX(ml.records_ran), 0) FROM module_line ml WHERE ml.source_file_id = :file AND ml.line = :line ' +
      'AND ml.method_id = :method) WHERE source_file_id = :file AND line = :line AND method_id = :method');
    try
      for var Pair in InKeyOrder<Int64>(Deltas) do begin
        Line.BindInt64(':delta', Pair.Value);
        Line.BindInt64(':file', Pair.Key.FileId);
        Line.BindInt64(':line', Pair.Key.Line);
        Line.BindInt64(':method', Pair.Key.MethodId);
        Line.Execute;
      end;
    finally
      Line.Free;
    end;
    var Entry := FDb.Prepare('UPDATE coverage_method SET calls = MAX(calls - :delta, 0) WHERE method_id = :id');
    try
      for var Pair in Calls do begin
        Entry.BindInt64(':delta', Pair.Value);
        Entry.BindInt64(':id', Pair.Key);
        Entry.Execute;
      end;
    finally
      Entry.Free;
    end;
  end;

begin
  RequireWritable;
  // The only run: everything the session holds is this run's.
  if FDb.ScalarInt64('SELECT COUNT(*) FROM run') <= 1 then begin
    ClearHits;
    Exit;
  end;
  Deltas := TDictionary<TLineKey, Int64>.Create;
  Calls := TDictionary<Int64, Int64>.Create;
  var Methods := TDictionary<Int64, Boolean>.Create;
  var Files := TDictionary<Int64, Boolean>.Create;
  try
    FDb.BeginImmediate;
    try
      for var Module in Modules do
        if Module <> nil then
          ClearModule(Module);
      WriteLinesAndCalls;
      for var Key in Deltas.Keys do begin
        Methods.AddOrSetValue(Key.MethodId, True);
        Files.AddOrSetValue(Key.FileId, True);
      end;
      RecomputeSummaries(Methods.Keys.ToArray, Files.Keys.ToArray);
      FDb.Commit;
    except
      FDb.Rollback;
      raise;
    end;
  finally
    Files.Free;
    Methods.Free;
    Calls.Free;
    Deltas.Free;
  end;
end;

function TProfileStore.AddSegment(const Kind: string; Events: Int64; const Note: string): Int64;
begin
  RequireWritable;
  var Insert := FDb.Prepare('INSERT INTO segment (taken_utc, kind, events, note) VALUES (:taken, :kind, ' +
    ':events, :note)');
  try
    Insert.BindText(':taken', NowUtc);
    Insert.BindText(':kind', Kind);
    Insert.BindInt64(':events', Events);
    Insert.BindTextOrNull(':note', Note);
    Insert.Execute;
    Result := FDb.LastInsertRowId;
  finally
    Insert.Free;
  end;
end;

function TProfileStore.HasReference: Boolean;
begin
  Result := FDb.ScalarInt64('SELECT COUNT(*) FROM reference') > 0;
end;

function TProfileStore.References: TArray<TStoreReference>;
begin
  var List := TList<TStoreReference>.Create;
  var Query := FDb.Prepare('SELECT r.path, m.name, r.lines, r.stale_files, r.symbol_format, r.read_utc ' +
    'FROM reference r JOIN module m ON m.id = r.module_id ORDER BY r.id');
  try
    while Query.Step do begin
      var Item := Default(TStoreReference);
      Item.Path       := Query.ColumnText(0);
      Item.ModuleName := Query.ColumnText(1);
      Item.Lines      := Integer(Query.ColumnInt64(2));
      Item.StaleFiles := Integer(Query.ColumnInt64(3));
      Item.Formats    := Query.ColumnText(4);
      Item.ReadUtc    := Query.ColumnText(5);
      // Read again: the later reading stands in the first one's place.
      var Known := -1;
      for var I := 0 to List.Count - 1 do
        if SameText(List[I].Path, Item.Path) then
          Known := I;
      if Known >= 0 then
        List[Known] := Item
      else
        List.Add(Item);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.ReferenceFiles: TArray<string>;
begin
  var List := TList<string>.Create;
  var Query := FDb.Prepare('SELECT sf.resolved_path, sf.name FROM source_file sf WHERE EXISTS (SELECT 1 FROM ' +
    'coverage_line cl WHERE cl.source_file_id = sf.id AND cl.from_reference = 1) ORDER BY sf.id');
  try
    while Query.Step do begin
      var Path_ := Query.ColumnText(0);
      if Path_ = '' then
        Path_ := Query.ColumnText(1);
      if not List.Contains(Path_) then
        List.Add(Path_);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.Totals: TCoverageTotals;
begin
  Result := Default(TCoverageTotals);
  var Query := FDb.Prepare('SELECT COALESCE(SUM(lines), 0), COALESCE(SUM(lines_covered), 0), COUNT(*), ' +
    'COALESCE(SUM(CASE WHEN lines_covered > 0 THEN 1 ELSE 0 END), 0) FROM coverage_file');
  try
    if Query.Step then begin
      Result.Lines        := Query.ColumnInt64(0);
      Result.LinesCovered := Query.ColumnInt64(1);
      Result.Files        := Query.ColumnInt64(2);
      Result.FilesCovered := Query.ColumnInt64(3);
    end;
  finally
    Query.Free;
  end;
  Result.Methods := FDb.ScalarInt64('SELECT COUNT(*) FROM coverage_method WHERE lines > 0');
  Result.MethodsCovered := FDb.ScalarInt64('SELECT COUNT(*) FROM coverage_method WHERE lines_covered > 0');
  Result.ReferenceLines := FDb.ScalarInt64('SELECT COUNT(*) FROM (SELECT source_file_id, line FROM coverage_line ' +
    'GROUP BY source_file_id, line HAVING MAX(from_reference) = 1)');
  Result.MeasuredOnlyLines := FDb.ScalarInt64('SELECT COUNT(*) FROM (SELECT source_file_id, line FROM ' +
    'coverage_line GROUP BY source_file_id, line HAVING MAX(from_reference) = 0)');
  Result.AllHitsExact := FDb.ScalarInt64('SELECT COUNT(*) FROM coverage_line WHERE hits > 0 AND hits_exact = 0') = 0;
  Result.AnyHitsExact := FDb.ScalarInt64('SELECT COUNT(*) FROM coverage_line WHERE hits > 0 AND hits_exact = 1') > 0;
  Result.HasReference := HasReference;
  Result.Runs := FDb.ScalarInt64('SELECT COUNT(*) FROM run');
end;

function TProfileStore.Summary(Kind: TCoverageSummaryKind): TArray<TCoverageSummaryRow>;
const
  // Distinct (file, line) per group; a line belongs to every group one of its
  // rows does (two instantiations of a generic, two units).
  LINE_KEY = 'cl.source_file_id || '':'' || cl.line';
  BY_LINES =
    'SELECT %s AS grp, COUNT(DISTINCT ' + LINE_KEY + '), ' +
    'COUNT(DISTINCT CASE WHEN cl.hits > 0 THEN ' + LINE_KEY + ' END), 0, 1 ' +
    'FROM coverage_line cl JOIN method m ON m.id = cl.method_id %s GROUP BY grp';
  BY_FILE =
    'SELECT COALESCE(NULLIF(sf.resolved_path, ''''), NULLIF(sf.recorded_path, ''''), sf.name) || ' +
    'CASE WHEN sf.conflict_of > 0 THEN '' (#'' || sf.id || '')'' ELSE '''' END, ' +
    'cf.lines, cf.lines_covered, 0, 1 FROM coverage_file cf JOIN source_file sf ON sf.id = cf.source_file_id';
  BY_ROUTINE =
    'SELECT m.full_name, cm.lines, cm.lines_covered, cm.calls, cm.calls_exact FROM coverage_method cm ' +
    'JOIN method m ON m.id = cm.method_id WHERE cm.lines > 0';
  BY_MODULE =
    'SELECT md.name, COUNT(DISTINCT ml.source_file_id || '':'' || ml.line), ' +
    'COUNT(DISTINCT CASE WHEN ml.records_ran > 0 THEN ml.source_file_id || '':'' || ml.line END), 0, 1 ' +
    'FROM module_line ml JOIN module md ON md.id = ml.module_id GROUP BY md.id';
begin
  var Sql := '';
  case Kind of
    cskModule:  Sql := BY_MODULE;
    cskUnit:    Sql := Format(BY_LINES, ['m.namespace', '']);
    cskFile:    Sql := BY_FILE;
    cskClass:   Sql := Format(BY_LINES, ['m.namespace || ''.'' || m.type_name', 'WHERE m.type_name <> ''''']);
    cskRoutine: Sql := BY_ROUTINE;
  end;
  var List := TList<TCoverageSummaryRow>.Create;
  var Query := FDb.Prepare(Sql);
  try
    while Query.Step do begin
      var Row: TCoverageSummaryRow;
      Row.Name         := Query.ColumnText(0);
      Row.Lines        := Query.ColumnInt64(1);
      Row.LinesCovered := Query.ColumnInt64(2);
      Row.Calls        := Query.ColumnInt64(3);
      Row.CallsExact   := Query.ColumnInt64(4) <> 0;
      List.Add(Row);
    end;
    // Most uncovered lines first, then by name: what a test still has to reach.
    List.Sort(TComparer<TCoverageSummaryRow>.Construct(
      function(const A, B: TCoverageSummaryRow): Integer
      begin
        Result := CompareValue(B.Lines - B.LinesCovered, A.Lines - A.LinesCovered);
        if Result = 0 then
          Result := CompareText(A.Name, B.Name);
      end));
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function ReadSourceFile(Query: TSqliteStatement): TStoreSourceFile;
begin
  Result.Id           := Query.ColumnInt64(0);
  Result.Identity     := Query.ColumnText(1);
  Result.Name         := Query.ColumnText(2);
  Result.RecordedPath := Query.ColumnText(3);
  Result.ResolvedPath := Query.ColumnText(4);
  Result.ContentHash  := Query.ColumnText(5);
  Result.LineCount    := Integer(Query.ColumnInt64(6));
  Result.InScope      := Query.ColumnInt64(7) <> 0;
  Result.ConflictOf   := Query.ColumnInt64(8);
end;

const
  SOURCE_FILE_COLUMNS = 'SELECT id, identity, name, recorded_path, resolved_path, content_hash, line_count, ' +
    'in_scope, conflict_of FROM source_file';

function TProfileStore.SourceFiles: TArray<TStoreSourceFile>;
begin
  var List := TList<TStoreSourceFile>.Create;
  var Query := FDb.Prepare(SOURCE_FILE_COLUMNS + ' ORDER BY id');
  try
    while Query.Step do
      List.Add(ReadSourceFile(Query));
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.FindSourceFiles(const NameOrPath: string): TArray<TStoreSourceFile>;
begin
  var Wanted := NameOrPath.Trim;
  var Normal := TProfileScope.NormalizedAbsolutePath(Wanted);
  var List := TList<TStoreSourceFile>.Create;
  try
    for var SourceFile in SourceFiles do begin
      var Matches := SameText(SourceFile.Name, Wanted);
      if Normal <> '' then
        Matches := (TProfileScope.NormalizedAbsolutePath(SourceFile.ResolvedPath) = Normal) or
          (TProfileScope.NormalizedAbsolutePath(SourceFile.RecordedPath) = Normal);
      if Matches then
        List.Add(SourceFile);
    end;
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

function TProfileStore.LinesOfFile(SourceFileId: Int64): TArray<TCoverageLineRow>;
begin
  var List := TList<TCoverageLineRow>.Create;
  var Query := FDb.Prepare('SELECT line, MAX(records), MAX(records_ran), SUM(hits), ' +
    'MIN(CASE WHEN hits > 0 THEN hits_exact ELSE 1 END), MAX(from_reference), MAX(from_measured) ' +
    'FROM coverage_line WHERE source_file_id = :file GROUP BY line ORDER BY line');
  try
    Query.BindInt64(':file', SourceFileId);
    while Query.Step do begin
      var Row: TCoverageLineRow;
      Row.Line          := Integer(Query.ColumnInt64(0));
      Row.Records       := Integer(Query.ColumnInt64(1));
      Row.RecordsRan    := Integer(Query.ColumnInt64(2));
      Row.Hits          := Query.ColumnInt64(3);
      Row.HitsExact     := Query.ColumnInt64(4) <> 0;
      Row.FromReference := Query.ColumnInt64(5) <> 0;
      Row.FromMeasured  := Query.ColumnInt64(6) <> 0;
      List.Add(Row);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.RoutineLines(SourceFileId: Int64; OnlyUncovered: Boolean): TArray<TCoverageRoutineLineRow>;
const
  // The state of the LINE, whatever routine holds the row: an index probe on
  // the table's own primary key.
  LINE_RAN = 'EXISTS (SELECT 1 FROM coverage_line c2 WHERE c2.source_file_id = cl.source_file_id AND ' +
    'c2.line = cl.line AND c2.hits > 0)';
begin
  var Sql := 'SELECT cl.source_file_id, cl.method_id, m.namespace, m.type_name, m.name, ' +
    'COALESCE(m.source_start_line, 0), COALESCE(m.source_end_line, 0), cl.line, cl.hits, ' + LINE_RAN +
    ' FROM coverage_line cl JOIN method m ON m.id = cl.method_id WHERE (:file = 0 OR cl.source_file_id = :file)';
  if OnlyUncovered then
    Sql := Sql + ' AND NOT ' + LINE_RAN;
  Sql := Sql + ' ORDER BY cl.source_file_id, COALESCE(m.source_start_line, 0), cl.method_id, cl.line';
  var List := TList<TCoverageRoutineLineRow>.Create;
  var Query := FDb.Prepare(Sql);
  try
    Query.BindInt64(':file', SourceFileId);
    while Query.Step do begin
      var Row: TCoverageRoutineLineRow;
      Row.SourceFileId     := Query.ColumnInt64(0);
      Row.MethodId         := Query.ColumnInt64(1);
      Row.UnitName         := Query.ColumnText(2);
      Row.RoutineName      := Query.ColumnText(4);
      if Query.ColumnText(3) <> '' then
        Row.RoutineName    := Query.ColumnText(3) + '.' + Row.RoutineName;
      Row.RoutineFirstLine := Integer(Query.ColumnInt64(5));
      Row.RoutineLastLine  := Integer(Query.ColumnInt64(6));
      Row.Line             := Integer(Query.ColumnInt64(7));
      Row.Hits             := Query.ColumnInt64(8);
      Row.LineCovered      := Query.ColumnInt64(9) <> 0;
      List.Add(Row);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

procedure TProfileStore.SetRunNote(RunId: Int64; const Note: string);
begin
  RequireWritable;
  var Update := FDb.Prepare('UPDATE run SET note = :note WHERE id = :id');
  try
    Update.BindTextOrNull(':note', Note);
    Update.BindInt64(':id', RunId);
    Update.Execute;
  finally
    Update.Free;
  end;
end;

function TProfileStore.Notices: TArray<TStoreNotice>;
begin
  var List := TList<TStoreNotice>.Create;
  var Query := FDb.Prepare('SELECT n.kind, COALESCE(md.name, ''''), COALESCE(NULLIF(sf.resolved_path, ''''), ' +
    'sf.name, ''''), n.detail FROM notice n LEFT JOIN module md ON md.id = n.module_id ' +
    'LEFT JOIN source_file sf ON sf.id = n.source_file_id ORDER BY n.id');
  try
    while Query.Step do begin
      var Item: TStoreNotice;
      Item.Kind       := Query.ColumnText(0);
      Item.Module     := Query.ColumnText(1);
      Item.SourceFile := Query.ColumnText(2);
      Item.Detail     := Query.ColumnText(3);
      List.Add(Item);
    end;
    Result := List.ToArray;
  finally
    Query.Free;
    List.Free;
  end;
end;

function TProfileStore.CountOf(const Table: string): Int64;
begin
  if not FDb.TableExists(Table) then
    Exit(0);
  // The name is checked against sqlite_master above, so it is a table name of
  // this database and can be put into the SQL.
  Result := FDb.ScalarInt64('SELECT COUNT(*) FROM "' + Table + '"');
end;

procedure TProfileStore.BackupTo(const DestinationPath: string);
begin
  FDb.BackupTo(DestinationPath);
end;

end.
