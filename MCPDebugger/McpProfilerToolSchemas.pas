unit McpProfilerToolSchemas;

// The `tools/list` entries of the profiler and coverage tools, and the
// `profile` option every launch and attach tool takes
// (docs/PROFILER_COVERAGE_PLAN.md, "MCP tool surface").
//
// An agent reads every one of these descriptions at the start of every
// session, whether it profiles or not, so each says what the tool is for and
// what it answers and nothing else; the workflow is in the server's
// `instructions` (McpProfilerTools.SERVER_INSTRUCTIONS) and the detail in
// docs/MCP_SERVER.md. The fields of a collection are described once, on
// profile_start; the launch tools and profile_run refer to it.
// ToolList_HasTheCoverageTools_... (McpE2ETests.pas) holds the whole of it to
// a budget in characters.

interface

uses
  System.JSON, McpToolSchemas;

/// <summary>The `profile` property of a launch or attach tool.</summary>
/// <param name="Attach">The tool attaches to a running process.</param>
function ProfileOptionProp(Attach: Boolean): TPropSpec;

/// <summary>Appends the profiler and coverage tools to a `tools/list` array.</summary>
/// <param name="Tools">The array.</param>
procedure AddProfilerTools(Tools: TJSONArray);

implementation

const
  SESSION_ID_DESC = 'Stored session: an id, a name only one has, or the database path of an archive. Default: ' +
    'this debug session''s collection, else the last session.';
  AS_IN_START = 'As in profile_start.';

function ProfileOptionProp(Attach: Boolean): TPropSpec;
begin
  var Desc := 'Arm a coverage collection with the start, so the first instruction is measured (the call still ' +
    'stops at entry): {"mode":"coverage"} plus optional fields as in profile_start.';
  if Attach then
    Desc := 'Arm a coverage collection at the attach: {"mode":"coverage"} plus optional fields as in ' +
      'profile_start. With killOnDetach false it also needs acceptBreakpointBytesLeftBehind: true.';
  Result := Prop('profile', 'object', Desc);
end;

procedure AddProfilerTools(Tools: TJSONArray);
begin
  Tools.Add(MakeTool('profile_start',
    'Start a coverage collection on the live debug session: how often each source line runs from now on ' +
    '(to measure from the first instruction, pass profile to the launch tool, or use profile_run). One ' +
    'collection at a time. Returns its status as JSON.',
    [Prop('mode', 'string', '"coverage" (the default, and the only mode yet).'),
     ArrayProp('include', 'What to measure, as kind:pattern entries with * and ?: unit:, file:, class:, ' +
       'routine:, module: (no kind = unit). Default: every source file under the session''s sourceRoot; ' +
       'without a sourceRoot, the main module.', ItemsOfType('string')),
     ArrayProp('exclude', 'Entries of the same form to leave out; exclusion wins.', ItemsOfType('string')),
     Prop('name', 'string', 'A name for the stored session; it goes into the session id.'),
     Prop('appendTo', 'string', 'Add this run to a stored session (id or name) instead of creating one: ' +
       'several programs, one result.'),
     ArrayProp('reference', 'Paths of the built binaries of the project under test: read into the session, ' +
       'they fix the total and, without include, the scope (see coverage_reference).', ItemsOfType('string')),
     Prop('startPaused', 'boolean', 'Arm now, record from profile_resume on.'),
     Prop('exactCounts', 'boolean', 'Count the lines no cheap probe fits too (else they read "1+"), at a debug ' +
       'event per pass.'),
     Prop('acceptBreakpointBytesLeftBehind', 'boolean', 'Required to collect in a process attached with ' +
       'killOnDetach false: if the debugger died, its breakpoint bytes would stay in that process.')]));

  Tools.Add(MakeTool('profile_run',
    'Launch a program with a coverage collection and let it run to its end: no stop at entry, no stop on ' +
    'exceptions unless exceptionFilters / exceptionRules are passed. Answers within waitSeconds as JSON: ' +
    'run = ended (with line totals), running (call profile_wait) or stopped (the debuggee hit a stop).',
    [Prop('program', 'string', 'Executable to run; or project, or configFile.'),
     Prop('project', 'string', 'A DDK project (id, name or .dproj path) instead of program.'),
     Prop('configFile', 'string', 'A VS Code launch.json / .code-workspace instead of program; configName ' +
       'picks the entry.'),
     Prop('args', 'string', 'Command line arguments.'),
     Prop('sourceRoot', 'string', 'The project''s source folder: the default scope.'),
     ArrayProp('include', AS_IN_START, ItemsOfType('string')),
     ArrayProp('exclude', AS_IN_START, ItemsOfType('string')),
     Prop('name', 'string', AS_IN_START),
     Prop('appendTo', 'string', AS_IN_START),
     ArrayProp('reference', AS_IN_START, ItemsOfType('string')),
     Prop('exactCounts', 'boolean', AS_IN_START),
     Prop('waitSeconds', 'integer', 'Longest time this call waits. Default 30, at most 600.'),
     Prop('durationSeconds', 'integer', 'End the collection after this long, and the program with it unless ' +
       'keepRunning. Default 0: until the program ends.'),
     Prop('keepRunning', 'boolean', 'Leave the program running under the debugger when durationSeconds elapses.')]));

  Tools.Add(MakeTool('profile_wait',
    'Wait again for a running collection: answers when it ends, when the debuggee stops, or after ' +
    'waitSeconds, with the same JSON as profile_run.',
    [Prop('waitSeconds', 'integer', 'Default 30, at most 600.')]));

  Tools.Add(MakeTool('profile_stop',
    'Stop the running collection: its probes are removed and its results written; the debuggee keeps ' +
    'running under the debugger. (A collection also ends by itself when the debuggee exits or the debug ' +
    'session ends.) Returns the final status with line totals.', []));

  Tools.Add(MakeTool('profile_pause',
    'Stop recording without ending the collection: lines that run while it is paused are not recorded. ' +
    'Returns the status.', []));

  Tools.Add(MakeTool('profile_resume',
    'Record again after profile_pause or startPaused. Returns the status.', []));

  Tools.Add(MakeTool('profile_clear',
    'Forget what the running collection recorded so far in this run and measure from now on; earlier ' +
    'runs of the session stay. Returns the status.', []));

  Tools.Add(MakeTool('profile_snapshot',
    'Write what the running collection recorded so far to its database and return the status with line ' +
    'totals. (The query tools do this by themselves.)', []));

  Tools.Add(MakeTool('profile_status',
    'The collection of this debug session as JSON: state (collecting, paused, ready, failed, idle), ' +
    'session id, scope, probes armed and hits so far per measured module, and pending (modules not fully ' +
    'armed yet).', []));

  Tools.Add(MakeTool('profile_sessions',
    'List the stored sessions, newest first, with state and line totals (text).',
    [Prop('max', 'integer', 'Sessions to list. Default 20.')]));

  Tools.Add(MakeTool('profile_archive',
    'Keep a copy of a session''s results as they are now, under a name; read it later by passing its ' +
    'database path as sessionId.',
    [Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('name', 'string', 'Name of the archive. Default: the date and time.')]));

  Tools.Add(MakeTool('profile_archives',
    'List the archives of a session with their database paths (text).',
    [Prop('sessionId', 'string', SESSION_ID_DESC)]));

  Tools.Add(MakeTool('profile_rename_session',
    'Give a stored session another name; its id stays.',
    [Prop('sessionId', 'string', 'The session: an id, or a name only one has.', True),
     Prop('name', 'string', 'The new name; empty removes it.', True)]));

  Tools.Add(MakeTool('profile_delete_session',
    'Delete a stored session with its archives. Cannot be undone.',
    [Prop('sessionId', 'string', 'The session: an id, or a name only one has.', True)]));

  Tools.Add(MakeTool('coverage_reference',
    'Read the built binaries of the project under test into a session as its reference: their lines ' +
    'become the total, so code no test program links counts as not run. Runs nothing and needs no debug ' +
    'session. Returns JSON.',
    [ArrayProp('binaries', 'Paths of executables, DLLs or packages built with debug information.',
       ItemsOfType('string')),
     Prop('project', 'string', 'A DDK project (id, name or .dproj path) instead of binaries.'),
     Prop('sessionId', 'string', 'The session that takes it. Default: this debug session''s collection, else ' +
       'the last session.'),
     Prop('name', 'string', 'Instead of sessionId: create a session of this name to hold the reference, then ' +
       'add the runs with appendTo.'),
     Prop('sourceRoot', 'string', 'Only source files under this folder count (default: the units of each ' +
       'binary); also where sources are looked for.'),
     ArrayProp('include', AS_IN_START, ItemsOfType('string')),
     ArrayProp('exclude', AS_IN_START, ItemsOfType('string'))]));

  Tools.Add(MakeTool('coverage_summary',
    'Line coverage of a session as a text table: lines, covered and % per unit (or module, file, ' +
    'class, routine). Its header says what the total is the total of.',
    [Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('by', 'string', 'module | unit (default) | file | class | routine.'),
     Prop('sort', 'string', 'uncovered (default: most uncovered lines first) | percent | hits | name.'),
     Prop('top', 'integer', 'Rows. Default 40; 0 = all.'),
     Prop('filter', 'string', 'Only rows whose name contains this text, or matches it when it has * or ?.')]));

  Tools.Add(MakeTool('coverage_uncovered',
    'The lines that did not run, routine by routine, as line ranges (text): what a test still has to ' +
    'reach. Narrow it by file, unit or routine.',
    [Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('file', 'string', 'Source file name or path.'),
     Prop('unit', 'string', 'Unit name; * and ? allowed.'),
     Prop('routine', 'string', 'Routine name (Create, TWidget.Create); * and ? allowed.'),
     Prop('top', 'integer', 'Routines. Default 50; 0 = all.')]));

  Tools.Add(MakeTool('coverage_diff',
    'The lines that ran in one session and not in the other, file by file (text): what a run added, or ' +
    'what a change lost. Lines are matched by source file, so the sessions may hold different programs.',
    [Prop('other', 'string', 'The session to compare with: an id, a name, or the database path of an archive.',
       True),
     Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('top', 'integer', 'Files. Default 20; 0 = all.'),
     Prop('filter', 'string', 'Only files whose path contains this text, or matches it when it has * or ?.')]));

  Tools.Add(MakeTool('profile_annotate_source',
    'A source file with the session''s hits beside each line (text): a count, "N+" ran at least N times, 0 ' +
    'has code and did not run, blank no code.',
    [Prop('sourceFile', 'string', 'Source file name or path, as coverage_summary by file lists it.', True),
     Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('routine', 'string', 'Only the routines matching this name; * and ? allowed.'),
     Prop('onlyUncovered', 'boolean', 'Only the lines that did not run, with context lines around them.'),
     Prop('context', 'integer', 'Lines of context around what routine / onlyUncovered select. Default 2.')]));

  Tools.Add(MakeTool('profile_report',
    'Overview of a session (text): totals, runs, the reference, modules, the least covered units, notices, ' +
    'and the path of its SQLite database.',
    [Prop('sessionId', 'string', SESSION_ID_DESC)]));
end;

end.
