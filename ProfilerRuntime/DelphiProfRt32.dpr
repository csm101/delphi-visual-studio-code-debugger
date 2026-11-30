library DelphiProfRt32;

// The timing runtime for 32-bit targets (docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Routine timing"). Built by ProfilerRuntime\build.bat with dcc32; shipped
// beside the MCP server. Loaded into the target with
// LoadLibraryExW(DONT_RESOLVE_DLL_REFERENCES): its entry point never runs, so
// the block below never does either.

{$IFNDEF CPUX86}
  {$MESSAGE FATAL 'DelphiProfRt32 is built with dcc32'}
{$ENDIF}

uses
  TimingArena in '..\DebuggerCore\TimingArena.pas',
  ProfRtCore in 'ProfRtCore.pas',
  ProfRtStubs in 'ProfRtStubs.pas';

begin
end.
