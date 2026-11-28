program LowModuleSample;

// Fixture for a module mapped BELOW the main executable
// (docs/DAP_DEBUGGER_ARCHITECTURE.md, "Breakpoints": "A module mapped below
// the executable"). The debugger's addresses are relative to the executable's
// base, so an address under that base has a relative address that WRAPS; a
// conversion that answered 0 for it instead left every stop in such a module
// without a source line.
//
// Where an image lands is normally the loader's business. Here both sides are
// pinned: this executable has a fixed base high in the address space and no
// dynamic base, and BreakpointSampleLib.dll has a fixed base under it. Nothing
// takes the DLL's address first, so it is mapped where it asks to be -- below
// this executable, on both bitnesses, in every run.
//
// It loads the DLL, calls its LibRun and checks the result; exit code 3 when
// the result is wrong, 4 when the DLL cannot be loaded, 5 when the DLL did not
// land below the executable (the scenario would not be the one it is named
// after).
//
// Separate target for the usual reason, and because the base is a property of
// the image. GUI subsystem and silent: it is launched by the test runner.

{$IMAGEBASE $60000000}
{$DYNAMICBASE OFF}
{$O-}

uses
  FixtureQuiet, System.SysUtils, Winapi.Windows;

const
  // What BreakpointSampleLib's LibRun returns.
  LIB_EXPECTED      = 437;
  EXIT_WRONG_SUM    = 3;
  EXIT_NO_LIBRARY   = 4;
  EXIT_NOT_BELOW    = 5;

type
  TLibRun = function: Integer; stdcall;

var
  GResult: Integer = 0;

procedure RunTheLibrary;
begin
  var Handle := LoadLibrary(PChar(ExtractFilePath(ParamStr(0)) + 'BreakpointSampleLib.dll'));
  if Handle = 0 then
    Halt(EXIT_NO_LIBRARY);
  if NativeUInt(Handle) >= NativeUInt(HInstance) then
    Halt(EXIT_NOT_BELOW);
  var LibRun: TLibRun;
  @LibRun := GetProcAddress(Handle, 'LibRun');
  if not Assigned(LibRun) then
    Halt(EXIT_NO_LIBRARY);
  GResult := LibRun();                       // {BP:LM_LIB_CALL}
  if GResult <> LIB_EXPECTED then            // {BP:LM_AFTER_CALL}
    Halt(EXIT_WRONG_SUM);
end;

begin
  RunTheLibrary;
end.
