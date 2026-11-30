unit SamplingPkgUnit;

// The one unit of SamplingPkg.bpl (see SamplingPkg.dpk): PkgSpin keeps the
// calling thread busy inside the package for a given time.

{$O-}

interface

/// <summary>Spins for Ms milliseconds and returns how many passes it made.</summary>
function PkgSpin(Ms: Integer): Integer;

implementation

uses
  Winapi.Windows;

var
  GPkgSink: Integer = 0;

function PkgSpin(Ms: Integer): Integer;
var
  I: Integer;
begin
  Result := 0;
  var Deadline := GetTickCount64 + UInt64(Ms);
  while GetTickCount64 < Deadline do
    for I := 1 to 100000 do begin
      GPkgSink := GPkgSink + 1;              // {BP:SS_PKG_SPIN_BODY}
      Inc(Result);
    end;
end;

exports
  PkgSpin name 'PkgSpin';

end.
