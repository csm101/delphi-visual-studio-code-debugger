unit ChildProcess;

// A helper program of the server (ddk.exe, MSBuild): started without a window,
// its output captured, ended with everything it started.
//
// Three rules, each of which a plain CreateProcess breaks:
//   * the child never gets the server's own standard input, which is the
//     JSON-RPC stream of the client: a batch file or a tool that reads its
//     input would swallow requests. It reads NUL;
//   * it inherits the handles named here and no other, so it cannot hold the
//     server's pipes open after the server is gone;
//   * it runs in a job that ends with this object, so a compiler started by
//     MSBuild started by cmd.exe does not outlive a cancelled build.

{$WARN SYMBOL_PLATFORM OFF}

interface

uses
  System.SysUtils, System.Classes, Winapi.Windows;

type
  /// <summary>A running helper program, or one that has ended.</summary>
  TChildProcess = class
  private
    FJob: THandle;
    FProcess: THandle;
    FOutput: TBytes;
    FErrors: TBytes;
    FOutputReader: TThread;
    FErrorReader: TThread;
    FExitCode: Cardinal;
    FFinished: Boolean;
    procedure StartProcess(const CommandLine, WorkingDir: string; const Variables: TArray<string>;
      OutputWrite, ErrorWrite: THandle);
    procedure Collect;
    procedure EndEverythingStarted;
  public
    /// <summary>Starts the program.</summary>
    /// <param name="CommandLine">The complete command line, quoted.</param>
    /// <param name="WorkingDir">Its working directory; empty for the server's own.</param>
    /// <param name="Variables">Environment variables it gets beside the
    /// server's own, or instead of those of the same name: <c>NAME=value</c>.</param>
    /// <exception cref="EOSError">The program could not be started.</exception>
    constructor Create(const CommandLine: string; const WorkingDir: string = '';
      const Variables: TArray<string> = nil);
    /// <summary>Ends the program, and what it started, if it still runs.</summary>
    destructor Destroy; override;
    /// <summary>Waits for the program to end.</summary>
    /// <param name="TimeoutMs">How long; 0 only looks.</param>
    /// <returns>True when it has ended: exit code and output can be read.</returns>
    function WaitFor(TimeoutMs: Cardinal): Boolean;
    /// <summary>Ends the program and everything it started.</summary>
    procedure Kill;
    /// <summary>Exit code; valid once <c>WaitFor</c> answered True.</summary>
    property ExitCode: Cardinal read FExitCode;
    /// <summary>What it wrote to its standard output, undecoded; valid once
    /// <c>WaitFor</c> answered True.</summary>
    property Output: TBytes read FOutput;
    /// <summary>What it wrote to its standard error, undecoded; valid once
    /// <c>WaitFor</c> answered True.</summary>
    property Errors: TBytes read FErrors;
  end;

/// <summary>An argument as a C run-time or .NET program reads it back.</summary>
/// <remarks>Always quoted; a backslash before the closing quote is doubled, or
/// a directory with a trailing backslash would escape it.</remarks>
function QuotedArgument(const Value: string): string;

implementation

type
  TJobExtendedLimits = record
    PerProcessUserTimeLimit, PerJobUserTimeLimit: Int64;
    LimitFlags: DWORD;
    MinimumWorkingSetSize, MaximumWorkingSetSize: SIZE_T;
    ActiveProcessLimit: DWORD;
    Affinity: ULONG_PTR;
    PriorityClass, SchedulingClass: DWORD;
    IoCounters: array[0..5] of UInt64;
    ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed: SIZE_T;
  end;

  TStartupInfoWithAttributes = record
    StartupInfo: TStartupInfo;
    AttributeList: Pointer;
  end;

const
  JOB_LIMIT_KILL_ON_JOB_CLOSE         = $2000;
  JOB_CLASS_EXTENDED_LIMITS           = 9;
  ATTRIBUTE_HANDLE_LIST               = $00020002;
  STARTUP_WITH_ATTRIBUTES             = $00080000;

function CreateJobObjectW(Attributes: Pointer; Name: PWideChar): THandle; stdcall; external kernel32;
function SetInformationJobObject(Job: THandle; InfoClass: Integer; Info: Pointer; Length: DWORD): BOOL; stdcall;
  external kernel32;
function AssignProcessToJobObject(Job, Process: THandle): BOOL; stdcall; external kernel32;
function TerminateJobObject(Job: THandle; ExitCode: UINT): BOOL; stdcall; external kernel32;
function InitializeProcThreadAttributeList(List: Pointer; Count, Flags: DWORD; var Size: SIZE_T): BOOL; stdcall;
  external kernel32;
function UpdateProcThreadAttribute(List: Pointer; Flags: DWORD; Attribute: DWORD_PTR; Value: Pointer; Size: SIZE_T;
  Previous, ReturnSize: Pointer): BOOL; stdcall; external kernel32;
procedure DeleteProcThreadAttributeList(List: Pointer); stdcall; external kernel32;

function QuotedArgument(const Value: string): string;
begin
  var Escaped := '';
  var Backslashes := 0;
  for var C in Value do begin
    if C = '\' then
      Inc(Backslashes)
    else begin
      if C = '"' then
        Escaped := Escaped + StringOfChar('\', Backslashes + 1);
      Backslashes := 0;
    end;
    Escaped := Escaped + C;
  end;
  Result := '"' + Escaped + StringOfChar('\', Backslashes) + '"';
end;

function ReadToEnd(Pipe: THandle): TBytes;
begin
  Result := nil;
  var Buffer: array[0..8191] of Byte;
  while True do begin
    var Got: DWORD := 0;
    if not ReadFile(Pipe, Buffer, SizeOf(Buffer), Got, nil) or (Got = 0) then
      Break;
    var Offset := Length(Result);
    SetLength(Result, Offset + Integer(Got));
    Move(Buffer, Result[Offset], Got);
  end;
end;

procedure CreateCapturePipe(out ReadEnd, WriteEnd: THandle);
begin
  var Inheritable := Default(TSecurityAttributes);
  Inheritable.nLength := SizeOf(Inheritable);
  Inheritable.bInheritHandle := True;
  Win32Check(CreatePipe(ReadEnd, WriteEnd, @Inheritable, 0));
  SetHandleInformation(ReadEnd, HANDLE_FLAG_INHERIT, 0);
end;

function OpenNulForReading: THandle;
begin
  var Inheritable := Default(TSecurityAttributes);
  Inheritable.nLength := SizeOf(Inheritable);
  Inheritable.bInheritHandle := True;
  Result := CreateFile('NUL', GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE, @Inheritable, OPEN_EXISTING, 0, 0);
  Win32Check(Result <> INVALID_HANDLE_VALUE);
end;

// The server's environment with the variables set in it, as CreateProcess takes
// it: every NAME=value ended by a zero, and one more at the end.
function EnvironmentBlock(const Variables: TArray<string>): string;
begin
  var Merged := TStringList.Create;
  try
    var Block := GetEnvironmentStrings;
    try
      var Entry := Block;
      while Entry^ <> #0 do begin
        Merged.Add(Entry);
        Inc(Entry, StrLen(Entry) + 1);
      end;
    finally
      FreeEnvironmentStrings(Block);
    end;
    for var Variable in Variables do begin
      var Name := Copy(Variable, 1, Pos('=', Variable) - 1);
      var Existing := Merged.IndexOfName(Name);
      if Existing >= 0 then
        Merged.Delete(Existing);
      Merged.Add(Variable);
    end;
    Result := '';
    for var Line in Merged do
      Result := Result + Line + #0;
    Result := Result + #0;
  finally
    Merged.Free;
  end;
end;

{ TChildProcess }

constructor TChildProcess.Create(const CommandLine, WorkingDir: string; const Variables: TArray<string>);
begin
  inherited Create;
  FJob := CreateJobObjectW(nil, nil);
  Win32Check(FJob <> 0);
  var Limits := Default(TJobExtendedLimits);
  Limits.LimitFlags := JOB_LIMIT_KILL_ON_JOB_CLOSE;
  Win32Check(SetInformationJobObject(FJob, JOB_CLASS_EXTENDED_LIMITS, @Limits, SizeOf(Limits)));

  var OutputRead, OutputWrite, ErrorRead, ErrorWrite: THandle;
  CreateCapturePipe(OutputRead, OutputWrite);
  CreateCapturePipe(ErrorRead, ErrorWrite);
  try
    try
      StartProcess(CommandLine, WorkingDir, Variables, OutputWrite, ErrorWrite);
    finally
      // The write ends belong to the child now: as long as one stays open here
      // the readers never see the end.
      CloseHandle(OutputWrite);
      CloseHandle(ErrorWrite);
    end;
  except
    CloseHandle(OutputRead);
    CloseHandle(ErrorRead);
    raise;
  end;

  // Drained while the program runs: a pipe nobody reads fills up, and the
  // program would wait on it for ever.
  FOutputReader := TThread.CreateAnonymousThread(
    procedure
    begin
      FOutput := ReadToEnd(OutputRead);
      CloseHandle(OutputRead);
    end);
  FErrorReader := TThread.CreateAnonymousThread(
    procedure
    begin
      FErrors := ReadToEnd(ErrorRead);
      CloseHandle(ErrorRead);
    end);
  FOutputReader.FreeOnTerminate := False;
  FErrorReader.FreeOnTerminate := False;
  FOutputReader.Start;
  FErrorReader.Start;
end;

destructor TChildProcess.Destroy;
begin
  if (FProcess <> 0) and not FFinished then
    Kill;
  FOutputReader.Free;
  FErrorReader.Free;
  if FProcess <> 0 then
    CloseHandle(FProcess);
  if FJob <> 0 then
    CloseHandle(FJob);
  inherited;
end;

procedure TChildProcess.StartProcess(const CommandLine, WorkingDir: string; const Variables: TArray<string>;
  OutputWrite, ErrorWrite: THandle);
begin
  var NulInput := OpenNulForReading;
  var AttributeBuffer: TBytes;
  try
    var AttributeSize: SIZE_T := 0;
    InitializeProcThreadAttributeList(nil, 1, 0, AttributeSize);
    SetLength(AttributeBuffer, AttributeSize);
    var Attributes: Pointer := @AttributeBuffer[0];
    Win32Check(InitializeProcThreadAttributeList(Attributes, 1, 0, AttributeSize));
    try
      var Inherited3: array[0..2] of THandle;
      Inherited3[0] := NulInput;
      Inherited3[1] := OutputWrite;
      Inherited3[2] := ErrorWrite;
      Win32Check(UpdateProcThreadAttribute(Attributes, 0, ATTRIBUTE_HANDLE_LIST, @Inherited3, SizeOf(Inherited3),
        nil, nil));

      var Startup := Default(TStartupInfoWithAttributes);
      Startup.StartupInfo.cb         := SizeOf(Startup);
      Startup.StartupInfo.dwFlags    := STARTF_USESTDHANDLES;
      Startup.StartupInfo.hStdInput  := NulInput;
      Startup.StartupInfo.hStdOutput := OutputWrite;
      Startup.StartupInfo.hStdError  := ErrorWrite;
      Startup.AttributeList          := Attributes;

      var Command := CommandLine;
      UniqueString(Command);
      var Directory: PChar := nil;
      if WorkingDir <> '' then
        Directory := PChar(WorkingDir);
      var Environment := '';
      var EnvironmentPointer: Pointer := nil;
      if Length(Variables) > 0 then begin
        Environment := EnvironmentBlock(Variables);
        EnvironmentPointer := PChar(Environment);
      end;
      var Started: TProcessInformation;
      // Suspended until it is in the job, so that nothing it starts escapes.
      Win32Check(CreateProcess(nil, PChar(Command), nil, nil, True,
        CREATE_NO_WINDOW or CREATE_SUSPENDED or CREATE_UNICODE_ENVIRONMENT or STARTUP_WITH_ATTRIBUTES,
        EnvironmentPointer, Directory, Startup.StartupInfo, Started));
      FProcess := Started.hProcess;
      AssignProcessToJobObject(FJob, FProcess);
      ResumeThread(Started.hThread);
      CloseHandle(Started.hThread);
    finally
      DeleteProcThreadAttributeList(Attributes);
    end;
  finally
    CloseHandle(NulInput);
  end;
end;

procedure TChildProcess.EndEverythingStarted;
begin
  TerminateJobObject(FJob, 1);
end;

procedure TChildProcess.Collect;
begin
  if FFinished then
    Exit;
  GetExitCodeProcess(FProcess, FExitCode);
  // A process it left behind would keep the pipes open and the readers waiting.
  EndEverythingStarted;
  FOutputReader.WaitFor;
  FErrorReader.WaitFor;
  FFinished := True;
end;

function TChildProcess.WaitFor(TimeoutMs: Cardinal): Boolean;
begin
  if FFinished then
    Exit(True);
  Result := WaitForSingleObject(FProcess, TimeoutMs) = WAIT_OBJECT_0;
  if Result then
    Collect;
end;

procedure TChildProcess.Kill;
begin
  if FFinished then
    Exit;
  EndEverythingStarted;
  // Not in the job only when Windows refused to put it there.
  TerminateProcess(FProcess, 1);
  WaitForSingleObject(FProcess, 5000);
  Collect;
end;

end.
