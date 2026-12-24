program GlobalTypesSample;

// The declared type of a unit-level variable, of every kind, with and without
// TD32 (GlobalTypesTests.pas).
//
// Built twice for each bitness: with everything, and (RsmOnly) as a program
// built from the command line without TD32: `-GD -VR`.
//
// GUI subsystem: no console window (docs/TRAPS.md).

uses
  FixtureQuiet in 'FixtureQuiet.pas',
  Vcl.Forms,
  GlobalTypesUnit in 'GlobalTypesUnit.pas',
  GlobalTypesTiny in 'GlobalTypesTiny.pas',
  GlobalTypesForm in 'GlobalTypesForm.pas';

begin
  FillGlobals;
  StopInUnit;
  var Text: string;
  StopWithLocals(shDark, GPair, GMeters, Text);
  StopInLargeFrame;
  FrmTypes := TFrmTypes.CreateNew(nil);
  FrmTypes.FormCreate(FrmTypes);
  if (Text = '') or (FrmNever <> nil) or (GLamp = laOn) then
    ExitCode := 4;
  FrmTypes.Free;
end.
