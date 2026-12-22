program LaunchDirSample;

// Says where it was started (LaunchDirTests.pas): its working directory, once.
//
// GUI subsystem: no console window (docs/TRAPS.md).

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  System.SysUtils,
  Winapi.Windows;

begin
  OutputDebugString(PChar('cwd=' + GetCurrentDir));
end.
