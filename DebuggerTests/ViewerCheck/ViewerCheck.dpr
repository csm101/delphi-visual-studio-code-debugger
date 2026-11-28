program ViewerCheck;

// Reads a session database through the reference profiler viewer's OWN data
// layer: gui\src\uSessionStore.pas of net-android-debugger-profiler, compiled
// from that repository in place (DebuggerTests\build_viewer_check.bat puts its
// source folder on the search path; nothing is written there). It is what
// ProfileStoreTests.ReferenceViewer_ReadsAStoreDatabase_WithItsOwnCode runs to
// prove that a database this debugger writes opens in that viewer.
//
//   ViewerCheck.exe <session.db> <sessions root>
//
// Prints one key=value line per thing read; exit code 1 when the viewer's
// code raised where it should not. A console program: no window, no dialog.

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  FireDAC.ConsoleUI.Wait,
  uSessionStore;

procedure ReadSession(const DatabasePath: string);
begin
  var Store := TSessionStore.Create;
  try
    Store.Open(DatabasePath);
    Writeln('schema=', Store.SchemaVersion);
    Writeln('mode=', ModeToString(Store.Mode));
    Writeln('state=', Store.State);
    Writeln('package=', Store.Package);
    Writeln('segments=', Length(Store.Segments));
    Writeln('methods=', Store.CountOf('method'));
    Writeln('method1=', Store.MethodName(1));
    var Source := Store.MethodSource(1);
    Writeln('method1source=', Source.FileName, ':', Source.StartLine, '-', Source.EndLine,
      ' found=', BoolToStr(Source.Found, True).ToUpper);
    Writeln('anysource=', BoolToStr(Store.HasAnySourceLocations, True).ToUpper);
    // What a coverage session cannot give the viewer yet: a report. Printed,
    // not failed, so that the test sees the day it can.
    try
      Store.OpenReport.Free;
      Writeln('report=opened');
    except
      on E: ESessionStore do
        Writeln('report=', E.Message);
    end;
  finally
    Store.Free;
  end;
end;

begin
  try
    ReadSession(ParamStr(1));
    for var Entry in ListSessions(ParamStr(2)) do
      Writeln('session=', Entry.Id, '|', Entry.Mode, '|', Entry.Name, '|', Entry.Package);
    Writeln('archives=', Length(ListArchives(ExtractFileDir(ParamStr(1)))));
  except
    on E: Exception do begin
      Writeln('FAIL ', E.ClassName, ': ', E.Message);
      ExitCode := 1;
    end;
  end;
end.
