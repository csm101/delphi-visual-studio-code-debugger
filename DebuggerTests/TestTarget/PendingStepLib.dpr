library PendingStepLib;

// The module PendingStepSample.exe loads at run time and calls at once: the
// tests keep its symbols from arriving and step into it (PendingStepTests.pas).
// One routine per way in: a procedure address, an interface, a virtual method,
// and a call back into the program, whose return leads here.

uses
  PendingStepTypes in 'PendingStepTypes.pas';

type
  TPendingWorker = class(TInterfacedObject, IPendingWorker)
  public
    function AddThroughInterface(Value: Integer): Integer; stdcall;
  end;

  TPendingObject = class(TPendingVirtual)
  public
    function AddThroughVirtual(Value: Integer): Integer; override; stdcall;
  end;

var
  // Keeps what the DLL hands out alive until the process ends.
  GVirtual:     TPendingObject;
  GInitialized: Integer;

function InnerAdd(Value: Integer): Integer; stdcall; external 'PendingStepInner.dll';

function TPendingWorker.AddThroughInterface(Value: Integer): Integer;
begin
  Result := Value + 10;                      // {PS:LIB_INTERFACE_FIRST}
end;

function TPendingObject.AddThroughVirtual(Value: Integer): Integer;
begin
  Result := Value + 100;                     // {PS:LIB_VIRTUAL_FIRST}
end;

function LibAdd(Value: Integer): Integer; stdcall;
begin
  Result := Value + GInitialized;            // {PS:LIB_ADD_FIRST}
  Result := Result + 1;                      // {PS:LIB_ADD_SECOND}
end;

function LibAddThroughInner(Value: Integer): Integer; stdcall;
begin
  Result := InnerAdd(Value);                 // {PS:LIB_INNER_CALL}
  Result := Result + 1;                      // {PS:LIB_INNER_AFTER}
end;

procedure LibCallBack(Callback: TPendingCallback; Value: Integer); stdcall;
begin
  Callback(Value);                           // {PS:LIB_CALLBACK_CALL}
  Callback(Value + 1);                       // {PS:LIB_CALLBACK_AGAIN}
end;

procedure LibWorker(out Worker: IPendingWorker); stdcall;
begin
  Worker := TPendingWorker.Create;
end;

function LibVirtual: TPendingVirtual; stdcall;
begin
  Result := GVirtual;
end;

exports
  LibAdd,
  LibAddThroughInner,
  LibCallBack,
  LibWorker,
  LibVirtual;

begin
  // Runs inside the LoadLibrary the program is stepped into.
  GInitialized := 1000;                      // {PS:LIB_INIT}
  GVirtual := TPendingObject.Create;
end.
