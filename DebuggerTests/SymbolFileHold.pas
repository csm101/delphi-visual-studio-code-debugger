unit SymbolFileHold;

// Keeps another process from reading a file for as long as a test wants, without
// that process noticing anything but a slow open: an exclusive opportunistic
// lock (docs/TEST_CATALOG.md, section BB). Whoever opens the file for reading is
// held inside CreateFile by the file system until the lock is given up; asking
// for the file's attributes is not held.
//
// It is how the shipped adapter and MCP server are made to wait for a module's
// symbols: they carry no test seam, and need none.

interface

uses
  Winapi.Windows;

type
  /// <summary>Holds one file from <c>Create</c> to <c>Release</c>.</summary>
  TSymbolFileHold = class
  private
    FFile:       THandle;
    FEvent:      THandle;
    FOverlapped: TOverlapped;
  public
    /// <summary>Takes the lock.</summary>
    /// <param name="FileName">An existing file nobody has open.</param>
    /// <exception cref="EOSError">The file system refused the lock.</exception>
    constructor Create(const FileName: string);
    destructor Destroy; override;
    /// <summary>True once somebody has tried to open the file: from then on that
    /// opener stands still.</summary>
    function  SomebodyWaits(TimeoutMs: Cardinal): Boolean;
    /// <summary>Lets the opener go on. Idempotent.</summary>
    procedure Release;
  end;

implementation

uses
  System.SysUtils;

const
  FSCTL_REQUEST_OPLOCK_LEVEL_1 = $00090000;

constructor TSymbolFileHold.Create(const FileName: string);
begin
  inherited Create;
  FEvent := CreateEvent(nil, True, False, nil);
  FFile := CreateFile(PChar(FileName), GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_FLAG_OVERLAPPED, 0);
  if FFile = INVALID_HANDLE_VALUE then begin
    FFile := 0;
    RaiseLastOSError;
  end;
  FOverlapped := Default(TOverlapped);
  FOverlapped.hEvent := FEvent;
  var Returned: DWORD := 0;
  // Pending is the lock granted: the request completes when it is broken.
  if DeviceIoControl(FFile, FSCTL_REQUEST_OPLOCK_LEVEL_1, nil, 0, nil, 0, Returned, @FOverlapped) or
     (GetLastError <> ERROR_IO_PENDING) then
    RaiseLastOSError;
end;

destructor TSymbolFileHold.Destroy;
begin
  Release;
  if FEvent <> 0 then
    CloseHandle(FEvent);
  inherited;
end;

function TSymbolFileHold.SomebodyWaits(TimeoutMs: Cardinal): Boolean;
begin
  Result := WaitForSingleObject(FEvent, TimeoutMs) = WAIT_OBJECT_0;
end;

procedure TSymbolFileHold.Release;
begin
  if FFile = 0 then
    Exit;
  // Closing the handle gives the lock up. The request that was pending is
  // completed by it, and must be before the record it writes to goes away.
  CloseHandle(FFile);
  FFile := 0;
  WaitForSingleObject(FEvent, 5000);
end;

end.
