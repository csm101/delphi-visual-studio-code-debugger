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
// profile_start; the launch tools refer to it.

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
  SESSION_ID_DESC = 'Stored session: an id, or a name only one has. Default: this debug session''s collection, else the last session.';

function ProfileOptionProp(Attach: Boolean): TPropSpec;
begin
  var Desc := 'Arm a coverage collection with the start, so the first instruction is measured (the call still ' +
    'stops at entry): {"mode":"coverage"} plus optional include, exclude, name as in profile_start.';
  if Attach then
    Desc := 'Arm a coverage collection at the attach: {"mode":"coverage"} plus optional include, exclude, ' +
      'name as in profile_start. With killOnDetach false it also needs acceptBreakpointBytesLeftBehind: true.';
  Result := Prop('profile', 'object', Desc);
end;

procedure AddProfilerTools(Tools: TJSONArray);
begin
  Tools.Add(MakeTool('profile_start',
    'Start a coverage collection on the live debug session: which source lines run from now on ' +
    '(to measure from the first instruction, pass profile to the launch tool instead). One collection ' +
    'at a time. Returns its status as JSON.',
    [Prop('mode', 'string', '"coverage" (the default, and the only mode yet).'),
     ArrayProp('include', 'What to measure, as kind:pattern entries with * and ?: unit:, file:, class:, ' +
       'routine:, module: (no kind = unit). Default: every source file under the session''s sourceRoot; ' +
       'without a sourceRoot, the main module.', ItemsOfType('string')),
     ArrayProp('exclude', 'Entries of the same form to leave out; exclusion wins.', ItemsOfType('string')),
     Prop('name', 'string', 'A name for the stored session; it goes into the session id.'),
     Prop('acceptBreakpointBytesLeftBehind', 'boolean', 'Required to collect in a process attached with ' +
       'killOnDetach false: if the debugger died, its breakpoint bytes would stay in that process.')]));

  Tools.Add(MakeTool('profile_stop',
    'Stop the running collection: its probes are removed and its results written; the debuggee keeps ' +
    'running under the debugger. (A collection also ends by itself when the debuggee exits or the debug ' +
    'session ends.) Returns the final status with line totals.', []));

  Tools.Add(MakeTool('profile_status',
    'The collection of this debug session as JSON: state (collecting, ready, failed, idle), session id, ' +
    'scope, probes armed and hits so far per measured module, and pending (modules not fully armed yet).',
    []));

  Tools.Add(MakeTool('profile_sessions',
    'List the stored sessions, newest first, with state and line totals (text).',
    [Prop('max', 'integer', 'Sessions to list. Default 20.')]));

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

  Tools.Add(MakeTool('profile_annotate_source',
    'A source file with the session''s hits beside each line (text): "1+" ran, 0 has code and did not ' +
    'run, blank no code.',
    [Prop('sourceFile', 'string', 'Source file name or path, as coverage_summary by file lists it.', True),
     Prop('sessionId', 'string', SESSION_ID_DESC),
     Prop('routine', 'string', 'Only the routines matching this name; * and ? allowed.'),
     Prop('onlyUncovered', 'boolean', 'Only the lines that did not run, with context lines around them.'),
     Prop('context', 'integer', 'Lines of context around what routine / onlyUncovered select. Default 2.')]));

  Tools.Add(MakeTool('profile_report',
    'Overview of a session (text): totals, runs, modules, the least covered units, notices, and the ' +
    'path of its SQLite database.',
    [Prop('sessionId', 'string', SESSION_ID_DESC)]));
end;

end.
