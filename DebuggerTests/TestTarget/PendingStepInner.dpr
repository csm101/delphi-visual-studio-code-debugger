library PendingStepInner;

// The DLL PendingStepLib.dll calls through its import table: a step into from
// one module whose symbols may still be on their way into another
// (PendingStepTests.pas).

function InnerAdd(Value: Integer): Integer; stdcall;
begin
  Result := Value + 1;                       // {PS:INNER_FIRST}
end;

exports
  InnerAdd;

begin
end.
