unit SqliteApi;

// A thin, explicit binding to the SQLite that ships with Windows
// (winsqlite3.dll in System32, and in SysWOW64 for 32-bit processes), and two
// small classes over it: a connection and a prepared statement. Only the
// functions the results store uses are bound.
//
// Loaded dynamically, once per process, from the system directory only
// (LOAD_LIBRARY_SEARCH_SYSTEM32: a winsqlite3.dll beside the program is never
// picked up). When the library or one of its functions is missing, nothing
// raises at load time: SqliteAvailable says False with the reason, and opening a
// database raises ESqliteUnavailable carrying that reason. Nothing else of the
// debugger depends on it.
//
// Calling convention. winsqlite3.dll exports __stdcall functions on x86
// (measured on 3.53.4, SysWOW64: sqlite3_close, sqlite3_close_v2,
// sqlite3_finalize, sqlite3_reset and sqlite3_errcode, each called with one
// pushed argument, return with the argument removed by the callee). That is NOT
// the convention of the sqlite3.dll that sqlite.org distributes, which is cdecl
// on x86: binding that one instead would need every declaration below changed.
// On x64 there is one convention and the directive is ignored.
//
// Text crosses the boundary as UTF-8 (sqlite3_prepare_v2, sqlite3_bind_text,
// sqlite3_column_text); integers as 64-bit. The oldest library accepted is
// 3.8.2 (WITHOUT ROWID tables); the version that ships follows Windows Update,
// so the SQL the store writes uses nothing newer (no UPSERT, no window
// functions, no row values, no RETURNING).
//
// A connection is used by one thread at a time; two connections (in one
// process or in two) share a database file through SQLite's own file locking.

{$RANGECHECKS ON}
{$OVERFLOWCHECKS ON}

interface

uses
  System.SysUtils, System.Classes;

const
  /// <summary>The library this unit binds.</summary>
  WINSQLITE_DLL = 'winsqlite3.dll';
  /// <summary>Oldest library version accepted, as sqlite3_libversion_number
  /// reports it (3.8.2: WITHOUT ROWID tables).</summary>
  SQLITE_MIN_VERSION_NUMBER = 3008002;

  /// <summary>Storage class of a column value (<c>TSqliteStatement.ColumnType</c>): integer.</summary>
  SQLITE_INTEGER = 1;
  /// <summary>Storage class: floating point.</summary>
  SQLITE_FLOAT   = 2;
  /// <summary>Storage class: text.</summary>
  SQLITE_TEXT    = 3;
  /// <summary>Storage class: blob.</summary>
  SQLITE_BLOB    = 4;
  /// <summary>Storage class: NULL.</summary>
  SQLITE_NULL    = 5;

type
  /// <summary>An error reported by SQLite, or by this unit about SQLite.</summary>
  ESqliteError = class(Exception)
  private
    FResultCode: Integer;
  public
    /// <summary>Creates the error.</summary>
    /// <param name="Msg">What failed, with SQLite's own message.</param>
    /// <param name="ResultCode">SQLite's result code; -1 when none.</param>
    constructor CreateCode(const Msg: string; ResultCode: Integer);
    /// <summary>SQLite's result code (SQLITE_BUSY, ...), or -1.</summary>
    property ResultCode: Integer read FResultCode;
  end;

  /// <summary>The library cannot be used: missing, a function missing, or
  /// older than <c>SQLITE_MIN_VERSION_NUMBER</c>.</summary>
  ESqliteUnavailable = class(ESqliteError);

  TSqliteDatabase = class;

  /// <summary>A prepared statement. Parameters are numbered from 1 or named
  /// (<c>:name</c>); columns are numbered from 0.</summary>
  TSqliteStatement = class
  private
    FDatabase: TSqliteDatabase;
    FHandle:   Pointer;
    FSql:      string;
    // Stepped since the last reset: binding first resets it, as SQLite
    // refuses a binding on a statement in progress.
    FStepped:  Boolean;
    // Named parameters already looked up: a statement executed a million
    // times would otherwise encode and search each name a million times.
    FParamNames:   TArray<string>;
    FParamIndexes: TArray<Integer>;
    procedure Check(Code: Integer; const What: string);
    function  IndexOf(const Name: string): Integer;
    procedure ReadyToBind;
  public
    /// <summary>Prepares one SQL statement.</summary>
    /// <param name="Database">The connection. Not owned.</param>
    /// <param name="Sql">One statement.</param>
    /// <exception cref="ESqliteError">The statement does not compile.</exception>
    constructor Create(Database: TSqliteDatabase; const Sql: string);
    /// <summary>Finalizes the statement.</summary>
    destructor Destroy; override;
    /// <summary>Binds a 64-bit integer.</summary>
    /// <param name="Index">1-based parameter number.</param>
    /// <param name="Value">The value.</param>
    procedure BindInt64(Index: Integer; Value: Int64); overload;
    /// <summary>Binds a 64-bit integer to a named parameter.</summary>
    /// <param name="Name">The parameter as written in the SQL, e.g. <c>:id</c>.</param>
    /// <param name="Value">The value.</param>
    procedure BindInt64(const Name: string; Value: Int64); overload;
    /// <summary>Binds text, sent as UTF-8.</summary>
    /// <param name="Index">1-based parameter number.</param>
    /// <param name="Value">The text.</param>
    procedure BindText(Index: Integer; const Value: string); overload;
    /// <summary>Binds text to a named parameter.</summary>
    /// <param name="Name">The parameter as written in the SQL.</param>
    /// <param name="Value">The text.</param>
    procedure BindText(const Name: string; const Value: string); overload;
    /// <summary>Binds text, or NULL when the text is empty.</summary>
    /// <param name="Name">The parameter as written in the SQL.</param>
    /// <param name="Value">The text.</param>
    procedure BindTextOrNull(const Name: string; const Value: string);
    /// <summary>Binds a floating-point value.</summary>
    /// <param name="Name">The parameter as written in the SQL.</param>
    /// <param name="Value">The value.</param>
    procedure BindDouble(const Name: string; Value: Double);
    /// <summary>Binds NULL.</summary>
    /// <param name="Name">The parameter as written in the SQL.</param>
    procedure BindNull(const Name: string);
    /// <summary>Binds a blob.</summary>
    /// <param name="Name">The parameter as written in the SQL.</param>
    /// <param name="Value">The bytes; an empty array binds a zero-length blob.</param>
    procedure BindBlob(const Name: string; const Value: TBytes);
    /// <summary>Runs the statement to its next row.</summary>
    /// <returns>True when a row is available, False when the statement is done.</returns>
    /// <exception cref="ESqliteError">SQLite reported an error.</exception>
    function Step: Boolean;
    /// <summary>Runs a statement that returns no rows to its end, then resets
    /// it (bindings are kept).</summary>
    procedure Execute;
    /// <summary>Makes the statement ready to run again; bindings are kept.</summary>
    procedure Reset;
    /// <summary>Sets every parameter to NULL.</summary>
    procedure ClearBindings;
    /// <summary>Number of columns of a row.</summary>
    function ColumnCount: Integer;
    /// <summary>Name of a column.</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnName(Column: Integer): string;
    /// <summary>The storage class of a column of the current row
    /// (<c>SQLITE_INTEGER</c> ... <c>SQLITE_NULL</c>).</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnType(Column: Integer): Integer;
    /// <summary>Whether a column of the current row is NULL.</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnIsNull(Column: Integer): Boolean;
    /// <summary>A column of the current row as a 64-bit integer (0 for NULL).</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnInt64(Column: Integer): Int64;
    /// <summary>A column of the current row as a floating-point value.</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnDouble(Column: Integer): Double;
    /// <summary>A column of the current row as text ('' for NULL).</summary>
    /// <param name="Column">0-based column.</param>
    function ColumnText(Column: Integer): string;
    /// <summary>The SQL the statement was prepared from.</summary>
    property Sql: string read FSql;
  end;

  /// <summary>One connection to a database file, or to a private in-memory
  /// database.</summary>
  TSqliteDatabase = class
  private
    FHandle: Pointer;
    FPath:   string;
    function ErrorText: string;
    procedure Check(Code: Integer; const What: string);
  public
    /// <summary>Opens a database.</summary>
    /// <param name="Path">A file path, or <c>:memory:</c> for a private
    /// in-memory database.</param>
    /// <param name="ReadOnly">Open for reading only.</param>
    /// <param name="CreateIfMissing">Create the file when it does not exist;
    /// ignored with <c>ReadOnly</c>.</param>
    /// <exception cref="ESqliteUnavailable">The library cannot be used.</exception>
    /// <exception cref="ESqliteError">The database cannot be opened.</exception>
    constructor Create(const Path: string; ReadOnly: Boolean = False; CreateIfMissing: Boolean = True);
    /// <summary>Closes the connection. Statements must be freed first.</summary>
    destructor Destroy; override;
    /// <summary>Runs one or more statements that take no parameters.</summary>
    /// <param name="Sql">The SQL; statements separated by semicolons.</param>
    procedure Execute(const Sql: string);
    /// <summary>Prepares a statement.</summary>
    /// <param name="Sql">One statement.</param>
    /// <returns>The statement; the caller frees it.</returns>
    function Prepare(const Sql: string): TSqliteStatement;
    /// <summary>The first column of the first row of a query without parameters.</summary>
    /// <param name="Sql">The query.</param>
    /// <param name="Default">Returned when there is no row or the value is NULL.</param>
    function ScalarInt64(const Sql: string; Default: Int64 = 0): Int64;
    /// <summary>The first column of the first row of a query, as text.</summary>
    /// <param name="Sql">The query.</param>
    /// <param name="Default">Returned when there is no row or the value is NULL.</param>
    function ScalarText(const Sql: string; const Default: string = ''): string;
    /// <summary>Whether a table of that name exists.</summary>
    /// <param name="Name">Table name.</param>
    function TableExists(const Name: string): Boolean;
    /// <summary>Starts a write transaction and takes the write lock at once
    /// (<c>BEGIN IMMEDIATE</c>), waiting up to the busy timeout for another
    /// connection to release it.</summary>
    procedure BeginImmediate;
    /// <summary>Commits the open transaction.</summary>
    procedure Commit;
    /// <summary>Rolls the open transaction back; does nothing when none is open.</summary>
    procedure Rollback;
    /// <summary>Whether a transaction is open on this connection.</summary>
    function InTransaction: Boolean;
    /// <summary>Rowid of the last row this connection inserted.</summary>
    function LastInsertRowId: Int64;
    /// <summary>Rows changed by the last statement.</summary>
    function Changes: Integer;
    /// <summary>How long a statement waits for a lock another connection holds
    /// before it fails with SQLITE_BUSY.</summary>
    /// <param name="Milliseconds">The wait; 0 fails at once.</param>
    procedure SetBusyTimeout(Milliseconds: Integer);
    /// <summary>Writes a consistent copy of the whole database to a file,
    /// through SQLite's backup API: safe while other connections write.</summary>
    /// <param name="DestinationPath">The copy; replaced when it exists.</param>
    procedure BackupTo(const DestinationPath: string);
    /// <summary>The path given to the constructor.</summary>
    property Path: string read FPath;
  end;

/// <summary>Whether the library is loaded and usable; loads it at the first
/// call.</summary>
/// <param name="Reason">Why not, when the result is False; the library's
/// version otherwise.</param>
/// <returns>True when the library can be used.</returns>
function SqliteAvailable(out Reason: string): Boolean;

/// <summary>The version of the loaded library, e.g. <c>3.53.4</c>; empty when
/// it is not available.</summary>
function SqliteVersion: string;

/// <summary>Loads a library under another name, checks that it exports every
/// function this unit binds, and unloads it again. The process-wide binding is
/// not touched. For tests of the "library missing" path, and for diagnostics.</summary>
/// <param name="DllName">A file name (default search order) or a path.</param>
/// <param name="Reason">What is missing, or the version found.</param>
/// <returns>True when the library is usable.</returns>
function SqliteProbeLibrary(const DllName: string; out Reason: string): Boolean;

implementation

uses
  Winapi.Windows, System.SyncObjs;

const
  LOAD_LIBRARY_SEARCH_SYSTEM32 = $00000800;

  SQLITE_OK    = 0;
  SQLITE_ERROR = 1;
  SQLITE_ROW   = 100;
  SQLITE_DONE  = 101;

  SQLITE_OPEN_READONLY  = $00000001;
  SQLITE_OPEN_READWRITE = $00000002;
  SQLITE_OPEN_CREATE    = $00000004;

type
  // stdcall: what winsqlite3.dll exports on x86 (see the unit header). Ignored
  // on x64.
  Tsqlite3_libversion        = function: PAnsiChar; stdcall;
  Tsqlite3_libversion_number = function: Integer; stdcall;
  Tsqlite3_open_v2           = function(Filename: PAnsiChar; out Db: Pointer; Flags: Integer;
                                 Vfs: PAnsiChar): Integer; stdcall;
  Tsqlite3_close_v2          = function(Db: Pointer): Integer; stdcall;
  Tsqlite3_errmsg            = function(Db: Pointer): PAnsiChar; stdcall;
  Tsqlite3_errcode           = function(Db: Pointer): Integer; stdcall;
  Tsqlite3_exec              = function(Db: Pointer; Sql: PAnsiChar; Callback: Pointer; Arg: Pointer;
                                 out ErrMsg: PAnsiChar): Integer; stdcall;
  Tsqlite3_free              = procedure(P: Pointer); stdcall;
  Tsqlite3_prepare_v2        = function(Db: Pointer; Sql: PAnsiChar; Bytes: Integer; out Stmt: Pointer;
                                 Tail: Pointer): Integer; stdcall;
  Tsqlite3_step              = function(Stmt: Pointer): Integer; stdcall;
  Tsqlite3_reset             = function(Stmt: Pointer): Integer; stdcall;
  Tsqlite3_clear_bindings    = function(Stmt: Pointer): Integer; stdcall;
  Tsqlite3_finalize          = function(Stmt: Pointer): Integer; stdcall;
  Tsqlite3_bind_int64        = function(Stmt: Pointer; Index: Integer; Value: Int64): Integer; stdcall;
  Tsqlite3_bind_double       = function(Stmt: Pointer; Index: Integer; Value: Double): Integer; stdcall;
  Tsqlite3_bind_text         = function(Stmt: Pointer; Index: Integer; Text: PAnsiChar; Bytes: Integer;
                                 Destructor_: Pointer): Integer; stdcall;
  Tsqlite3_bind_blob         = function(Stmt: Pointer; Index: Integer; Data: Pointer; Bytes: Integer;
                                 Destructor_: Pointer): Integer; stdcall;
  Tsqlite3_bind_null         = function(Stmt: Pointer; Index: Integer): Integer; stdcall;
  Tsqlite3_bind_parameter_index = function(Stmt: Pointer; Name: PAnsiChar): Integer; stdcall;
  Tsqlite3_column_count      = function(Stmt: Pointer): Integer; stdcall;
  Tsqlite3_column_name       = function(Stmt: Pointer; Column: Integer): PAnsiChar; stdcall;
  Tsqlite3_column_type       = function(Stmt: Pointer; Column: Integer): Integer; stdcall;
  Tsqlite3_column_int64      = function(Stmt: Pointer; Column: Integer): Int64; stdcall;
  Tsqlite3_column_double     = function(Stmt: Pointer; Column: Integer): Double; stdcall;
  Tsqlite3_column_text       = function(Stmt: Pointer; Column: Integer): PAnsiChar; stdcall;
  Tsqlite3_column_bytes      = function(Stmt: Pointer; Column: Integer): Integer; stdcall;
  Tsqlite3_changes           = function(Db: Pointer): Integer; stdcall;
  Tsqlite3_last_insert_rowid = function(Db: Pointer): Int64; stdcall;
  Tsqlite3_busy_timeout      = function(Db: Pointer; Ms: Integer): Integer; stdcall;
  Tsqlite3_get_autocommit    = function(Db: Pointer): Integer; stdcall;
  Tsqlite3_backup_init       = function(Dest: Pointer; DestName: PAnsiChar; Source: Pointer;
                                 SourceName: PAnsiChar): Pointer; stdcall;
  Tsqlite3_backup_step       = function(Backup: Pointer; Pages: Integer): Integer; stdcall;
  Tsqlite3_backup_finish     = function(Backup: Pointer): Integer; stdcall;

  TSqliteFunctions = record
    libversion:        Tsqlite3_libversion;
    libversion_number: Tsqlite3_libversion_number;
    open_v2:           Tsqlite3_open_v2;
    close_v2:          Tsqlite3_close_v2;
    errmsg:            Tsqlite3_errmsg;
    errcode:           Tsqlite3_errcode;
    exec:              Tsqlite3_exec;
    free:              Tsqlite3_free;
    prepare_v2:        Tsqlite3_prepare_v2;
    step:              Tsqlite3_step;
    reset:             Tsqlite3_reset;
    clear_bindings:    Tsqlite3_clear_bindings;
    finalize:          Tsqlite3_finalize;
    bind_int64:        Tsqlite3_bind_int64;
    bind_double:       Tsqlite3_bind_double;
    bind_text:         Tsqlite3_bind_text;
    bind_blob:         Tsqlite3_bind_blob;
    bind_null:         Tsqlite3_bind_null;
    bind_parameter_index: Tsqlite3_bind_parameter_index;
    column_count:      Tsqlite3_column_count;
    column_name:       Tsqlite3_column_name;
    column_type:       Tsqlite3_column_type;
    column_int64:      Tsqlite3_column_int64;
    column_double:     Tsqlite3_column_double;
    column_text:       Tsqlite3_column_text;
    column_bytes:      Tsqlite3_column_bytes;
    changes:           Tsqlite3_changes;
    last_insert_rowid: Tsqlite3_last_insert_rowid;
    busy_timeout:      Tsqlite3_busy_timeout;
    get_autocommit:    Tsqlite3_get_autocommit;
    backup_init:       Tsqlite3_backup_init;
    backup_step:       Tsqlite3_backup_step;
    backup_finish:     Tsqlite3_backup_finish;
  end;

var
  GLock:      TCriticalSection;
  GTried:     Boolean;
  GModule:    HMODULE;
  GAvailable: Boolean;
  GReason:    string;
  GApi:       TSqliteFunctions;

function SqliteTransient: Pointer; inline;
begin
  // SQLITE_TRANSIENT: SQLite copies the bytes before the call returns.
  Result := Pointer(NativeInt(-1));
end;

function Utf8Text(P: PAnsiChar; Len: Integer): string;
begin
  if (P = nil) or (Len <= 0) then
    Exit('');
  var Bytes: UTF8String;
  SetString(Bytes, P, Len);
  Result := UTF8ToString(Bytes);
end;

function Utf8ZText(P: PAnsiChar): string;
begin
  if P = nil then
    Exit('');
  Result := UTF8ToString(P);
end;

// Resolves every function of the binding from a loaded module. Missing is the
// first name that is not exported; empty when all are.
function ResolveFunctions(Module: HMODULE; out Api: TSqliteFunctions; out Missing: string): Boolean;

  function Bind(const Name: string): Pointer;
  begin
    Result := GetProcAddress(Module, PChar(Name));
    if (Result = nil) and (Missing = '') then
      Missing := Name;
  end;

begin
  Missing := '';
  Api := Default(TSqliteFunctions);
  Api.libversion        := Bind('sqlite3_libversion');
  Api.libversion_number := Bind('sqlite3_libversion_number');
  Api.open_v2           := Bind('sqlite3_open_v2');
  Api.close_v2          := Bind('sqlite3_close_v2');
  Api.errmsg            := Bind('sqlite3_errmsg');
  Api.errcode           := Bind('sqlite3_errcode');
  Api.exec              := Bind('sqlite3_exec');
  Api.free              := Bind('sqlite3_free');
  Api.prepare_v2        := Bind('sqlite3_prepare_v2');
  Api.step              := Bind('sqlite3_step');
  Api.reset             := Bind('sqlite3_reset');
  Api.clear_bindings    := Bind('sqlite3_clear_bindings');
  Api.finalize          := Bind('sqlite3_finalize');
  Api.bind_int64        := Bind('sqlite3_bind_int64');
  Api.bind_double       := Bind('sqlite3_bind_double');
  Api.bind_text         := Bind('sqlite3_bind_text');
  Api.bind_blob         := Bind('sqlite3_bind_blob');
  Api.bind_null         := Bind('sqlite3_bind_null');
  Api.bind_parameter_index := Bind('sqlite3_bind_parameter_index');
  Api.column_count      := Bind('sqlite3_column_count');
  Api.column_name       := Bind('sqlite3_column_name');
  Api.column_type       := Bind('sqlite3_column_type');
  Api.column_int64      := Bind('sqlite3_column_int64');
  Api.column_double     := Bind('sqlite3_column_double');
  Api.column_text       := Bind('sqlite3_column_text');
  Api.column_bytes      := Bind('sqlite3_column_bytes');
  Api.changes           := Bind('sqlite3_changes');
  Api.last_insert_rowid := Bind('sqlite3_last_insert_rowid');
  Api.busy_timeout      := Bind('sqlite3_busy_timeout');
  Api.get_autocommit    := Bind('sqlite3_get_autocommit');
  Api.backup_init       := Bind('sqlite3_backup_init');
  Api.backup_step       := Bind('sqlite3_backup_step');
  Api.backup_finish     := Bind('sqlite3_backup_finish');
  Result := Missing = '';
end;

// Checks a loaded module: every function, and a version that is new enough.
function JudgeModule(Module: HMODULE; const Shown: string; out Api: TSqliteFunctions;
  out Reason: string): Boolean;
begin
  var Missing: string;
  if not ResolveFunctions(Module, Api, Missing) then begin
    Reason := Format('%s does not export %s', [Shown, Missing]);
    Exit(False);
  end;
  var Number := Api.libversion_number();
  var Version := Utf8ZText(Api.libversion());
  if Number < SQLITE_MIN_VERSION_NUMBER then begin
    Reason := Format('%s is SQLite %s; the results store needs 3.8.2 or later', [Shown, Version]);
    Exit(False);
  end;
  Reason := Version;
  Result := True;
end;

procedure EnsureLoaded;
begin
  GLock.Enter;
  try
    if GTried then
      Exit;
    GTried := True;
    // The system directory only: a winsqlite3.dll planted beside the program
    // is never the one loaded.
    GModule := LoadLibraryEx(WINSQLITE_DLL, 0, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if GModule = 0 then begin
      GReason := Format('%s could not be loaded from the system directory: %s',
        [WINSQLITE_DLL, SysErrorMessage(GetLastError)]);
      Exit;
    end;
    GAvailable := JudgeModule(GModule, WINSQLITE_DLL, GApi, GReason);
    if GAvailable then
      Exit;
    FreeLibrary(GModule);
    GModule := 0;
  finally
    GLock.Leave;
  end;
end;

function SqliteAvailable(out Reason: string): Boolean;
begin
  EnsureLoaded;
  Reason := GReason;
  Result := GAvailable;
end;

function SqliteVersion: string;
begin
  EnsureLoaded;
  Result := '';
  if GAvailable then
    Result := GReason;
end;

function SqliteProbeLibrary(const DllName: string; out Reason: string): Boolean;
begin
  var Module := LoadLibrary(PChar(DllName));
  if Module = 0 then begin
    Reason := Format('%s could not be loaded: %s', [DllName, SysErrorMessage(GetLastError)]);
    Exit(False);
  end;
  try
    var Api: TSqliteFunctions;
    Result := JudgeModule(Module, DllName, Api, Reason);
  finally
    FreeLibrary(Module);
  end;
end;

procedure RequireLibrary;
begin
  var Reason: string;
  if not SqliteAvailable(Reason) then
    raise ESqliteUnavailable.CreateCode('SQLite is not available: ' + Reason, -1);
end;

{ ESqliteError }

constructor ESqliteError.CreateCode(const Msg: string; ResultCode: Integer);
begin
  inherited Create(Msg);
  FResultCode := ResultCode;
end;

{ TSqliteDatabase }

constructor TSqliteDatabase.Create(const Path: string; ReadOnly, CreateIfMissing: Boolean);
begin
  inherited Create;
  RequireLibrary;
  FPath := Path;
  var Flags := SQLITE_OPEN_READWRITE;
  if ReadOnly then
    Flags := SQLITE_OPEN_READONLY
  else if CreateIfMissing then
    Flags := Flags or SQLITE_OPEN_CREATE;
  var Name := UTF8Encode(Path);
  var Code := GApi.open_v2(PAnsiChar(Name), FHandle, Flags, nil);
  if Code <> SQLITE_OK then begin
    var Text := ErrorText;
    // open_v2 hands out a handle even on failure; it must still be closed.
    if FHandle <> nil then
      GApi.close_v2(FHandle);
    FHandle := nil;
    raise ESqliteError.CreateCode(Format('cannot open %s: %s', [Path, Text]), Code);
  end;
end;

destructor TSqliteDatabase.Destroy;
begin
  if FHandle <> nil then
    GApi.close_v2(FHandle);
  FHandle := nil;
  inherited;
end;

function TSqliteDatabase.ErrorText: string;
begin
  if FHandle = nil then
    Exit('out of memory');
  Result := Utf8ZText(GApi.errmsg(FHandle));
end;

procedure TSqliteDatabase.Check(Code: Integer; const What: string);
begin
  if (Code = SQLITE_OK) or (Code = SQLITE_ROW) or (Code = SQLITE_DONE) then
    Exit;
  raise ESqliteError.CreateCode(Format('%s: %s (SQLite error %d)', [What, ErrorText, Code]), Code);
end;

procedure TSqliteDatabase.Execute(const Sql: string);
begin
  var Text := UTF8Encode(Sql);
  var Err: PAnsiChar := nil;
  var Code := GApi.exec(FHandle, PAnsiChar(Text), nil, nil, Err);
  if Code = SQLITE_OK then
    Exit;
  var Message := Utf8ZText(Err);
  if Err <> nil then
    GApi.free(Err);
  if Message = '' then
    Message := ErrorText;
  var Shown := Sql;
  if Length(Shown) > 200 then
    Shown := Shown.Substring(0, 200) + '...';
  raise ESqliteError.CreateCode(Format('%s (SQLite error %d) in: %s', [Message, Code, Shown]), Code);
end;

function TSqliteDatabase.Prepare(const Sql: string): TSqliteStatement;
begin
  Result := TSqliteStatement.Create(Self, Sql);
end;

function TSqliteDatabase.ScalarInt64(const Sql: string; Default: Int64): Int64;
begin
  var Statement := Prepare(Sql);
  try
    Result := Default;
    if Statement.Step and not Statement.ColumnIsNull(0) then
      Result := Statement.ColumnInt64(0);
  finally
    Statement.Free;
  end;
end;

function TSqliteDatabase.ScalarText(const Sql, Default: string): string;
begin
  var Statement := Prepare(Sql);
  try
    Result := Default;
    if Statement.Step and not Statement.ColumnIsNull(0) then
      Result := Statement.ColumnText(0);
  finally
    Statement.Free;
  end;
end;

function TSqliteDatabase.TableExists(const Name: string): Boolean;
begin
  var Statement := Prepare('SELECT 1 FROM sqlite_master WHERE type = ''table'' AND name = :name');
  try
    Statement.BindText(':name', Name);
    Result := Statement.Step;
  finally
    Statement.Free;
  end;
end;

procedure TSqliteDatabase.BeginImmediate;
begin
  Execute('BEGIN IMMEDIATE');
end;

procedure TSqliteDatabase.Commit;
begin
  Execute('COMMIT');
end;

procedure TSqliteDatabase.Rollback;
begin
  if InTransaction then
    Execute('ROLLBACK');
end;

function TSqliteDatabase.InTransaction: Boolean;
begin
  Result := GApi.get_autocommit(FHandle) = 0;
end;

function TSqliteDatabase.LastInsertRowId: Int64;
begin
  Result := GApi.last_insert_rowid(FHandle);
end;

function TSqliteDatabase.Changes: Integer;
begin
  Result := GApi.changes(FHandle);
end;

procedure TSqliteDatabase.SetBusyTimeout(Milliseconds: Integer);
begin
  Check(GApi.busy_timeout(FHandle, Milliseconds), 'sqlite3_busy_timeout');
end;

procedure TSqliteDatabase.BackupTo(const DestinationPath: string);
begin
  var Destination := TSqliteDatabase.Create(DestinationPath);
  try
    var Backup := GApi.backup_init(Destination.FHandle, 'main', FHandle, 'main');
    if Backup = nil then
      Destination.Check(SQLITE_ERROR, 'backup to ' + DestinationPath);
    // -1: every page in one step. A writer on the source restarts the copy, so
    // the result is always a consistent snapshot.
    var Code := GApi.backup_step(Backup, -1);
    var Finish := GApi.backup_finish(Backup);
    if Code <> SQLITE_DONE then
      Destination.Check(Code, 'backup to ' + DestinationPath);
    Destination.Check(Finish, 'backup to ' + DestinationPath);
  finally
    Destination.Free;
  end;
end;

{ TSqliteStatement }

constructor TSqliteStatement.Create(Database: TSqliteDatabase; const Sql: string);
begin
  inherited Create;
  FDatabase := Database;
  FSql := Sql;
  var Text := UTF8Encode(Sql);
  var Code := GApi.prepare_v2(Database.FHandle, PAnsiChar(Text), Length(Text), FHandle, nil);
  if Code <> SQLITE_OK then begin
    var Message := Database.ErrorText;
    if FHandle <> nil then
      GApi.finalize(FHandle);
    FHandle := nil;
    raise ESqliteError.CreateCode(Format('%s (SQLite error %d) in: %s', [Message, Code, Sql]), Code);
  end;
end;

destructor TSqliteStatement.Destroy;
begin
  if FHandle <> nil then
    GApi.finalize(FHandle);
  FHandle := nil;
  inherited;
end;

procedure TSqliteStatement.Check(Code: Integer; const What: string);
begin
  if (Code = SQLITE_OK) or (Code = SQLITE_ROW) or (Code = SQLITE_DONE) then
    Exit;
  raise ESqliteError.CreateCode(Format('%s: %s (SQLite error %d) in: %s',
    [What, FDatabase.ErrorText, Code, FSql]), Code);
end;

function TSqliteStatement.IndexOf(const Name: string): Integer;
begin
  for var I := 0 to High(FParamNames) do
    if FParamNames[I] = Name then
      Exit(FParamIndexes[I]);
  var Text := UTF8Encode(Name);
  Result := GApi.bind_parameter_index(FHandle, PAnsiChar(Text));
  if Result = 0 then
    raise ESqliteError.CreateCode(Format('no parameter %s in: %s', [Name, FSql]), -1);
  FParamNames := FParamNames + [Name];
  FParamIndexes := FParamIndexes + [Result];
end;

procedure TSqliteStatement.ReadyToBind;
begin
  if FStepped then
    Reset;
end;

procedure TSqliteStatement.BindInt64(Index: Integer; Value: Int64);
begin
  ReadyToBind;
  Check(GApi.bind_int64(FHandle, Index, Value), 'bind');
end;

procedure TSqliteStatement.BindInt64(const Name: string; Value: Int64);
begin
  BindInt64(IndexOf(Name), Value);
end;

procedure TSqliteStatement.BindText(Index: Integer; const Value: string);
begin
  ReadyToBind;
  var Text := UTF8Encode(Value);
  Check(GApi.bind_text(FHandle, Index, PAnsiChar(Text), Length(Text), SqliteTransient), 'bind');
end;

procedure TSqliteStatement.BindText(const Name, Value: string);
begin
  BindText(IndexOf(Name), Value);
end;

procedure TSqliteStatement.BindTextOrNull(const Name, Value: string);
begin
  if Value = '' then
    BindNull(Name)
  else
    BindText(Name, Value);
end;

procedure TSqliteStatement.BindDouble(const Name: string; Value: Double);
begin
  ReadyToBind;
  Check(GApi.bind_double(FHandle, IndexOf(Name), Value), 'bind');
end;

procedure TSqliteStatement.BindNull(const Name: string);
begin
  ReadyToBind;
  Check(GApi.bind_null(FHandle, IndexOf(Name)), 'bind');
end;

procedure TSqliteStatement.BindBlob(const Name: string; const Value: TBytes);
begin
  ReadyToBind;
  var Zero: Byte := 0;
  var Data: Pointer := @Zero;
  if Length(Value) > 0 then
    Data := @Value[0];
  Check(GApi.bind_blob(FHandle, IndexOf(Name), Data, Length(Value), SqliteTransient), 'bind');
end;

function TSqliteStatement.Step: Boolean;
begin
  FStepped := True;
  var Code := GApi.step(FHandle);
  if Code = SQLITE_ROW then
    Exit(True);
  if Code = SQLITE_DONE then
    Exit(False);
  // A statement prepared with sqlite3_prepare_v2 returns the specific error
  // code from step, and errmsg holds its text until the next call.
  Check(Code, 'step');
  Result := False;
end;

procedure TSqliteStatement.Execute;
begin
  try
    while Step do
      Continue;
  finally
    Reset;
  end;
end;

procedure TSqliteStatement.Reset;
begin
  GApi.reset(FHandle);
  FStepped := False;
end;

procedure TSqliteStatement.ClearBindings;
begin
  GApi.clear_bindings(FHandle);
end;

function TSqliteStatement.ColumnCount: Integer;
begin
  Result := GApi.column_count(FHandle);
end;

function TSqliteStatement.ColumnName(Column: Integer): string;
begin
  Result := Utf8ZText(GApi.column_name(FHandle, Column));
end;

function TSqliteStatement.ColumnType(Column: Integer): Integer;
begin
  Result := GApi.column_type(FHandle, Column);
end;

function TSqliteStatement.ColumnIsNull(Column: Integer): Boolean;
begin
  Result := GApi.column_type(FHandle, Column) = SQLITE_NULL;
end;

function TSqliteStatement.ColumnInt64(Column: Integer): Int64;
begin
  Result := GApi.column_int64(FHandle, Column);
end;

function TSqliteStatement.ColumnDouble(Column: Integer): Double;
begin
  Result := GApi.column_double(FHandle, Column);
end;

function TSqliteStatement.ColumnText(Column: Integer): string;
begin
  // column_text first, then column_bytes: the documented order, so that the
  // byte count is that of the UTF-8 text just produced.
  var P := GApi.column_text(FHandle, Column);
  Result := Utf8Text(P, GApi.column_bytes(FHandle, Column));
end;

initialization
  GLock := TCriticalSection.Create;

finalization
  // The module stays loaded until the process ends: connections owned by
  // objects finalized later still call into it.
  GLock.Free;

end.
