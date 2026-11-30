library DelphiProfRt64;

// The timing runtime for 64-bit targets (docs/DAP_DEBUGGER_ARCHITECTURE.md,
// "Routine timing"). Built by ProfilerRuntime\build.bat with dcc64; shipped
// beside the MCP server. Loaded into the target with
// LoadLibraryExW(DONT_RESOLVE_DLL_REFERENCES): its entry point never runs, so
// the block below never does either.

{$IFNDEF CPUX64}
  {$MESSAGE FATAL 'DelphiProfRt64 is built with dcc64'}
{$ENDIF}

uses
  TimingArena in '..\DebuggerCore\TimingArena.pas',
  ProfRtCore in 'ProfRtCore.pas',
  ProfRtStubs in 'ProfRtStubs.pas';

begin
end.
