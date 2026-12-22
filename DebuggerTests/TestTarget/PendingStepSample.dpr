program PendingStepSample;

// A program that loads a DLL at run time and calls it at once
// (PendingStepTests.pas): the tests hold the reading of the DLL's symbols, and
// step into it. Exit code 0 when what it computed is right, 3 otherwise.
//
// GUI subsystem: no console window (docs/TRAPS.md).
//
//   (nothing)  loads PendingStepLib.dll and makes every call once
//   -nodebug   the same shape with NoDebugLib.dll, which has no symbols at all
//   -raise     the DLL calls back a routine that raises; the program catches it
//   -busy      beside the calls, two threads run a line over and over

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  System.SysUtils,
  System.Classes,
  Winapi.Windows,
  PendingStepTypes in 'PendingStepTypes.pas';

const
  EXIT_WRONG = 3;

type
  TBusyThread = class(TThread)
  protected
    procedure Execute; override;
  end;

  TAdd          = function(Value: Integer): Integer; stdcall;
  TNoDebugAdd   = function(A, B: Integer): Integer; stdcall;
  TCallBack     = procedure(Callback: TPendingCallback; Value: Integer); stdcall;
  TWorkerOf     = procedure(out Worker: IPendingWorker); stdcall;
  TVirtualOf    = function: TPendingVirtual; stdcall;

var
  GModule:      HMODULE;
  GAdd:         TAdd;
  GInner:       TAdd;
  GNoDebugAdd:  TNoDebugAdd;
  GCallBack:    TCallBack;
  GWorkerOf:    TWorkerOf;
  GVirtualOf:   TVirtualOf;
  GWorker:      IPendingWorker;
  GVirtual:     TPendingVirtual;
  GSum:         Integer = 0;
  GCalledBack:  Integer = 0;
  GTurns:       Integer = 0;

procedure TBusyThread.Execute;
begin
  while not Terminated do
    AtomicIncrement(GTurns);                 // {PS:BUSY}
end;

procedure CalledBack(Value: Integer); stdcall;
begin
  GCalledBack := GCalledBack + Value;        // {PS:CALLED_BACK}
end;

procedure Raising(Value: Integer); stdcall;
begin
  raise EAbort.Create('raised for the debugger');   // {PS:RAISE}
end;

function PathOf(const Name: string): string;
begin
  Result := ExtractFilePath(ParamStr(0)) + Name;
end;

procedure RunTheLibrary;
begin
  GSum := 0;                                 // {PS:LIB_BEFORE}
  GModule := LoadLibrary(PChar(PathOf('PendingStepLib.dll')));   // {PS:LIB_LOAD}
  @GAdd := GetProcAddress(GModule, 'LibAdd');                    // {PS:LIB_LOADED}
  @GInner := GetProcAddress(GModule, 'LibAddThroughInner');
  @GCallBack := GetProcAddress(GModule, 'LibCallBack');
  @GWorkerOf := GetProcAddress(GModule, 'LibWorker');
  @GVirtualOf := GetProcAddress(GModule, 'LibVirtual');
  GWorkerOf(GWorker);
  GVirtual := GVirtualOf;
  GSum := GSum + GAdd(1);                    // {PS:CALL_ADD}
  GSum := GSum + GWorker.AddThroughInterface(2);                 // {PS:CALL_INTERFACE}
  GSum := GSum + GVirtual.AddThroughVirtual(3);                  // {PS:CALL_VIRTUAL}
  GSum := GSum + GInner(4);                  // {PS:CALL_INNER}
  GCallBack(CalledBack, 5);                  // {PS:CALL_CALLBACK}
  if (GSum <> 1002 + 12 + 103 + 6) or (GCalledBack <> 11) then   // {PS:LIB_AFTER}
    ExitCode := EXIT_WRONG;
end;

procedure RunWithoutSymbols;
begin
  GModule := LoadLibrary(PChar(PathOf('NoDebugLib.dll')));
  @GNoDebugAdd := GetProcAddress(GModule, 'NoDebugAdd');
  GSum := GSum + GNoDebugAdd(1, 2);          // {PS:CALL_NODEBUG}
  if GSum <> 3 then                          // {PS:NODEBUG_AFTER}
    ExitCode := EXIT_WRONG;
end;

procedure RunTheRaise;
begin
  GModule := LoadLibrary(PChar(PathOf('PendingStepLib.dll')));
  @GCallBack := GetProcAddress(GModule, 'LibCallBack');
  try
    GCallBack(Raising, 5);
  except
    on E: EAbort do
      GSum := 1;                             // {PS:CAUGHT}
  end;
  if GSum <> 1 then
    ExitCode := EXIT_WRONG;
end;

procedure RunBesideBusyThreads;
begin
  var Threads: TArray<TBusyThread> := [TBusyThread.Create(False), TBusyThread.Create(False)];
  while GTurns = 0 do
    Sleep(1);
  RunTheLibrary;
  for var Thread in Threads do begin
    Thread.Terminate;
    Thread.WaitFor;
    Thread.Free;
  end;
end;

begin
  if FindCmdLineSwitch('busy') then
    RunBesideBusyThreads
  else if FindCmdLineSwitch('nodebug') then
    RunWithoutSymbols
  else if FindCmdLineSwitch('raise') then
    RunTheRaise
  else
    RunTheLibrary;
end.
