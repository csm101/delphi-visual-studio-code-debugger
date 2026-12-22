unit PendingStepTypes;

// What PendingStepSample.exe and PendingStepLib.dll share: an interface and an
// abstract class the DLL implements, and a callback.

interface

type
  IPendingWorker = interface
    ['{5B0D7A52-7E0B-4B0E-9E0B-2C6B7B1A9C41}']
    function AddThroughInterface(Value: Integer): Integer; stdcall;
  end;

  TPendingVirtual = class abstract
  public
    function AddThroughVirtual(Value: Integer): Integer; virtual; stdcall; abstract;
  end;

  TPendingCallback = procedure(Value: Integer); stdcall;

implementation

end.
