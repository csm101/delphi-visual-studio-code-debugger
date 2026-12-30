unit McpToolSchemas;

// Builds the MCP `tools/list` array: one entry per semantic debugging tool, each
// with a name, a description written for an autonomous agent, and a JSON-Schema
// `inputSchema`. Kept separate from dispatch so the surface is easy to audit.

interface

uses
  System.JSON;

type
  // One property of a tool's input schema. Declared here, with the builders
  // below, so that a family of tools can keep its schemas in a unit of its own
  // (McpProfilerToolSchemas.pas).
  TPropSpec = record
    Name, JsonType, Desc: string;
    Required: Boolean;
    // Element schema when JsonType = 'array'. Ownership passes to the tool
    // schema that consumes the spec. JSON Schema requires `items` on every
    // array: VS Code / Copilot reject a tool whose array property lacks it.
    Items: TJSONObject;
  end;

// Returns a fresh TJSONArray of tool definitions (caller owns it).
function BuildToolsArray: TJSONArray;

// The schema builders.
function Prop(const AName, AType, ADesc: string; ARequired: Boolean = False): TPropSpec;
function ItemsOfType(const AType: string): TJSONObject;
function ArrayProp(const AName, ADesc: string; AItems: TJSONObject; ARequired: Boolean = False): TPropSpec;
function MakeTool(const Name, Desc: string; const Props: array of TPropSpec): TJSONObject;

implementation

uses
  McpProfilerToolSchemas;

function Prop(const AName, AType, ADesc: string; ARequired: Boolean = False): TPropSpec;
begin
  Result := Default(TPropSpec);
  Result.Name     := AName;
  Result.JsonType := AType;
  Result.Desc     := ADesc;
  Result.Required := ARequired;
end;

// Element schema for an array of scalars, e.g. ItemsOfType('string').
function ItemsOfType(const AType: string): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('type', AType);
end;

function ArrayProp(const AName, ADesc: string; AItems: TJSONObject; ARequired: Boolean = False): TPropSpec;
begin
  Result := Prop(AName, 'array', ADesc, ARequired);
  Result.Items := AItems;
end;

function BuildProperties(const Props: array of TPropSpec; ARequired: TJSONArray): TJSONObject;
begin
  Result := TJSONObject.Create;
  for var P in Props do begin
    var PObj := TJSONObject.Create;
    PObj.AddPair('type', P.JsonType);
    PObj.AddPair('description', P.Desc);
    if P.JsonType = 'array' then begin
      if Assigned(P.Items) then
        PObj.AddPair('items', P.Items)
      else
        PObj.AddPair('items', ItemsOfType('string'));
    end
    else
      P.Items.Free;
    Result.AddPair(P.Name, PObj);
    if P.Required then
      ARequired.Add(P.Name);
  end;
end;

// Element schema for an array of objects with known fields.
function ItemsOfObject(const Props: array of TPropSpec): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('type', 'object');
  var RequiredArr := TJSONArray.Create;
  Result.AddPair('properties', BuildProperties(Props, RequiredArr));
  if RequiredArr.Count > 0 then
    Result.AddPair('required', RequiredArr)
  else
    RequiredArr.Free;
end;

function MakeTool(const Name, Desc: string;
  const Props: array of TPropSpec): TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('name', Name);
  Result.AddPair('description', Desc);

  var Schema := TJSONObject.Create;
  Schema.AddPair('type', 'object');
  var RequiredArr := TJSONArray.Create;
  Schema.AddPair('properties', BuildProperties(Props, RequiredArr));
  if RequiredArr.Count > 0 then
    Schema.AddPair('required', RequiredArr)
  else
    RequiredArr.Free;
  Result.AddPair('inputSchema', Schema);
end;

const
  // No tool declares _meta["anthropic/maxResultSizeChars"], deliberately. Claude
  // Code uses that value IN PLACE OF its MAX_MCP_OUTPUT_TOKENS limit, so up to
  // 500,000 characters would land whole in the model's context (well over
  // 100,000 tokens, far more for read_memory's hex). Without it, a result over
  // 50,000 characters or 25,000 tokens is saved to a file the model reads in
  // pieces, which is what a long string or a large memory block should get
  // (https://code.claude.com/docs/en/mcp, "MCP output limits and warnings").
  MAX_STRING_LENGTH_DESC =
    'Longest string to return, in Delphi Length units: UTF-16 code units for string/' +
    'UnicodeString/WideString/PWideChar, bytes for AnsiString/UTF8String/RawByteString/' +
    'PAnsiChar. Default 4096, maximum 1048576; a value outside 1..1048576 is refused. ' +
    'Applies to every string this one request decodes, including the string a called ' +
    'function returns. A string cut short ends in a marker such as "' + #$2026 + '(10000 chars total)". ' +
    'Above 4096 the length in the string header is believed only when the header is ' +
    'plausible and the memory is readable; otherwise the default applies and the marker ' +
    'says "length not trusted".';

  // The hold of the other threads, on every launch and attach tool.
  CWD_DESC = 'Working directory of the program (full path). A directory that does not exist is an error. ' +
    'Omit it to give the program the debugger''s own.';
  HOLD_THREADS_DESC =
    'Default true: while one thread executes the instruction under a breakpoint (its byte away ' +
    'for that instruction), every other thread is suspended so none passes the breakpoint unseen. ' +
    'false lets them run: about 1 us cheaper per thread and pass of a breakpoint that does not ' +
    'stop, at the price of missed hits.';

  // The tools that take a project.
  PLATFORM_DESC = 'Win32 or Win64; the project must be set up for it. Default: the project''s own.';
  CONFIG_DESC   = 'Build configuration, such as Debug. Default: the project''s own.';
  DELPHI_DESC   = 'Delphi version to use: "12", "11", "10.4", "23.0". Default: decided from .delphi-debugger.json, ' +
    'the program already built and the project file.';

  // For the tools that return many values at once.
  LIST_STRING_LIMIT_NOTE =
    ' Strings in this result are cut at 4096 characters (marker "' + #$2026 + '(N chars total)"); ' +
    'read a longer one in full with get_variable or evaluate_expression on that field ' +
    'and maxStringLength.';

const
  EXCEPTION_RULE_SCHEMA_DESC =
    'Each rule is an object: "action" (required): "ignore" | "log" | "logStack" | "break"; ' +
    'criteria, AND-ed, an omitted one matches anything: "class" (name or array of names, exact ' +
    'runtime class), "classIs" (name or array, the class or any ancestor), "code" (Win32 exception ' +
    'code such as "0xC0000005", or an array; the only criterion that matches a native, non-Delphi ' +
    'exception), "message" (case-insensitive substring), "messageRegex" (regular expression, ' +
    'case-insensitive), "unit" (unit of the first frame with source, or "*unknown*"), "line" / ' +
    '"lineFrom" / "lineTo". Keys starting with "_" are comments. The first matching rule decides; ' +
    'with none matching, the exception filters decide. "log" records the exception and resumes, ' +
    '"logStack" records it with the raising thread''s call stack and resumes - the debuggee never ' +
    'stops for either; read the records with get_exception_log. "ignore" resumes silently; "break" ' +
    'stops at the exception.';

  EXCEPTION_RULES_SCOPE_NOTE =
    'These are the ONLY exception rules of this debug session: the rule files of the VS Code ' +
    'debugger (<Project>.ExceptionSettings*.json, the machine-wide exceptionRules.json) are never ' +
    'read by this server.';

  EXCEPTION_RULES_ARG_DESC =
    'Exception rules for this debug session, inline. ' + EXCEPTION_RULES_SCOPE_NOTE +
    ' A malformed rule fails the call. Replace them later with set_exception_rules. ' +
    EXCEPTION_RULE_SCHEMA_DESC;

  EXCEPTION_RULES_FILE_ARG_DESC =
    'Instead of exceptionRules: the path of a JSON file holding the rules (a bare array, or an ' +
    'object with an "exceptionRules" array; strict JSON). Read once, by this call; later edits ' +
    'to the file change nothing.';

// The arguments every launch / attach tool takes: the exception rules, and the
// collection armed with the start (`profile`, McpProfilerToolSchemas.pas).
function WithExceptionRuleProps(const Props: array of TPropSpec; Attach: Boolean = False): TArray<TPropSpec>;
begin
  Result := nil;
  for var P in Props do
    Result := Result + [P];
  Result := Result + [
    ArrayProp('exceptionRules', EXCEPTION_RULES_ARG_DESC, ItemsOfType('object')),
    Prop('exceptionRulesFile', 'string', EXCEPTION_RULES_FILE_ARG_DESC),
    ProfileOptionProp(Attach)];
end;

function BuildToolsArray: TJSONArray;
begin
  Result := TJSONArray.Create;

  // ---- Session / process management ----
  Result.Add(MakeTool('list_debuggable_processes',
    'List running processes with pid, executable name/path, command line, ' +
    'parent pid, start time and architecture. Optionally filter by executable name. ' +
    'Use this to find a target to attach to.',
    [Prop('nameFilter', 'string', 'Case-insensitive executable basename to filter by (e.g. "notepad" or "notepad.exe"). Omit for all processes.')]));

  Result.Add(MakeTool('launch_debuggee',
    'Start a new process under the debugger. Returns once the process is running ' +
    '(or, if stopAtEntry is true, once it stops at entry). Set breakpoints before or ' +
    'after, then use continue_and_wait.',
    WithExceptionRuleProps([Prop('program', 'string', 'Full path to the target .exe.', True),
     Prop('args', 'string', 'Command-line arguments passed to the target.'),
     Prop('cwd', 'string', CWD_DESC),
     Prop('mapFile', 'string', 'Override path to the .map (defaults to the exe with .map).'),
     Prop('rsmFile', 'string', 'Override path to the .rsm (defaults to the exe with .rsm).'),
     Prop('sourceRoot', 'string', 'Primary root directory to resolve source files against.'),
     ArrayProp('sourceSearchPaths', 'Additional source roots (array of paths; each may be ;-separated and use ${env:VAR}). Searched when a file is not under sourceRoot.', ItemsOfType('string')),
     Prop('workspaceFolder', 'string', 'Base for resolving ${workspaceFolder} in the paths above.'),
     Prop('stepIsolationReleaseMs', 'integer', 'Step isolation: how long (ms) a step may keep every other thread frozen while the stepped thread waits on an object with no owner (an event, a semaphore, I/O) before the others are released; a wait on a lock a frozen thread holds is released at once. Default 3000. 0 = never release (strict); negative = never freeze.'),
     Prop('stepIsolation', 'string', '"auto" (default: freeze other threads for each step, release on a detected deadlock) or "none" (never freeze; the IDE''s behaviour).'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC),
     ArrayProp('exceptionFilters', 'Which exceptions break: any of "delphi" (first-chance Delphi raises), "av" (access violations), "all" (every first-chance), "unhandled" (second-chance). Omit for the default [delphi, av, unhandled]. Pass ["unhandled"] to stop breaking on first-chance exceptions in a noisy app while still stopping on a crash; [] disables EVERY exception stop, unhandled included, so a crash ends the process without stopping.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Comma/semicolon-separated class names to narrow the "delphi" filter (e.g. "EAccessViolation, EConvertError"). Empty = all Delphi raises.'),
     Prop('stopAtEntry', 'boolean', 'Stop at the program entry point instead of running to the first breakpoint.')])));

  Result.Add(MakeTool('launch_from_config',
    'Launch using an existing VS Code launch.json or .code-workspace (the same file the ' +
    'DAP debugger uses) so you need not re-specify program / map / rsm / source paths. ' +
    'Reads a "delphi" (or "delphi-win64") configuration (JSONC + ${workspaceFolder}/${env:} ' +
    'supported). Stops at entry; then set breakpoints and continue_and_wait.',
    WithExceptionRuleProps([Prop('configFile', 'string', 'Path to launch.json or to a .code-workspace. Defaults to .vscode\launch.json under the current directory.'),
     Prop('configName', 'string', 'Which configuration ("name") to use. Defaults to the first of type "delphi" / "delphi-win64".'),
     Prop('workspaceFolder', 'string', 'Base for ${workspaceFolder}. Defaults to the folder holding .vscode for a launch.json, or to the first folder of a .code-workspace.'),
     Prop('cwd', 'string', 'Working directory of the program, instead of the configuration''s own "cwd".'),
     ArrayProp('exceptionFilters', 'Exception filter ids to enable, as in launch_debuggee.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Delphi exception class filter, as in launch_debuggee.'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC)])));

  Result.Add(MakeTool('attach_to_process',
    'Attach the debugger to an already-running process, selected by processId or by ' +
    'processName. If a name matches more than one process the call fails and lists the ' +
    'candidates so you can pick a pid. A target of a different architecture is rejected. ' +
    'The program is stopped where it is and the reply is the snapshot of that stop ' +
    '(stopReason attach); continue_and_wait lets it run on. By default detaching leaves the ' +
    'process running.',
    WithExceptionRuleProps([Prop('processId', 'integer', 'PID of the target process.'),
     Prop('processName', 'string', 'Executable basename to attach to (must be unambiguous).'),
     Prop('program', 'string', 'Override the exe path used to locate .map/.rsm (defaults to the running image).'),
     Prop('mapFile', 'string', 'Override path to the .map.'),
     Prop('rsmFile', 'string', 'Override path to the .rsm.'),
     Prop('sourceRoot', 'string', 'Primary root directory to resolve source files against.'),
     ArrayProp('sourceSearchPaths', 'Additional source roots (array of paths; each may be ;-separated and use ${env:VAR}).', ItemsOfType('string')),
     Prop('workspaceFolder', 'string', 'Base for resolving ${workspaceFolder} in the paths above.'),
     Prop('stepIsolationReleaseMs', 'integer', 'Step isolation: how long (ms) a step may keep every other thread frozen while the stepped thread waits on an object with no owner (an event, a semaphore, I/O) before the others are released; a wait on a lock a frozen thread holds is released at once. Default 3000. 0 = never release (strict); negative = never freeze.'),
     Prop('stepIsolation', 'string', '"auto" (default: freeze other threads for each step, release on a detected deadlock) or "none" (never freeze; the IDE''s behaviour).'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC),
     ArrayProp('exceptionFilters', 'Exception filter ids to enable, as in launch_debuggee.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Delphi exception class filter, as in launch_debuggee.'),
     Prop('killOnDetach', 'boolean', 'If true, terminate the target when the debug session ends; default false (leave it running).')], True)));

  // ---- Delphi projects ----
  Result.Add(MakeTool('describe_project',
    'Read a Delphi project (.dproj) as MSBuild evaluates it, without compiling: kind, platforms and ' +
    'configurations, output file and whether it exists, host application, run arguments, the Delphi ' +
    'version that compiles it and why, the debug options its configuration lacks, and the VS Code ' +
    'configurations that concern it (use one with launch_from_config when the user names it). With a ' +
    'directory: the projects under it and the installed Delphi versions.',
    [Prop('project', 'string', 'Path of a .dproj, or a directory. Default: the current directory.'),
     Prop('platform', 'string', PLATFORM_DESC),
     Prop('config', 'string', CONFIG_DESC),
     Prop('delphi', 'string', DELPHI_DESC)]));

  Result.Add(MakeTool('configure_debug_build',
    'Write the options the debugger needs (line numbers, local symbols, detailed .map, TD32 types, .rsm, ' +
    'no optimization, compiler options passed in a file) into one build configuration of a .dproj, so that ' +
    'every later build has them, the IDE''s included. Only the missing ones are touched. Without apply it ' +
    'only lists the changes: the project file is shared, so show them to the user first. Afterwards build ' +
    'once with rebuild true.',
    [Prop('project', 'string', 'Path of the .dproj.', True),
     Prop('config', 'string', 'Build configuration to change. Default: Debug.'),
     Prop('platform', 'string', 'Look at what this platform lacks only. Default: every Windows platform of the project.'),
     Prop('delphi', 'string', DELPHI_DESC),
     Prop('apply', 'boolean', 'Write the changes. Default false: only list them.')]));

  Result.Add(MakeTool('build_project',
    'Compile a Delphi project or project group with MSBuild and the right Delphi version. Compiles what ' +
    'changed (Make) unless rebuild. Runs in the background: answers when the build ends or after ' +
    'waitSeconds, with build = succeeded, failed (errors with file, line and code) or running (call ' +
    'build_wait). Refused when it is not certain which Delphi compiles the project.',
    [Prop('project', 'string', 'Path of the .dproj or .groupproj.', True),
     Prop('platform', 'string', PLATFORM_DESC),
     Prop('config', 'string', CONFIG_DESC),
     Prop('delphi', 'string', DELPHI_DESC),
     Prop('rebuild', 'boolean', 'Compile every unit again. Needed after a change of compiler options, which a Make does not notice. Default false.'),
     Prop('waitSeconds', 'integer', 'Longest time this call waits. Default 30, at most 600.')]));

  Result.Add(MakeTool('build_wait',
    'Wait again for the build build_project started; the same answer.',
    [Prop('waitSeconds', 'integer', 'Default 30, at most 600.'),
     Prop('cancel', 'boolean', 'End the build, the compiler included.')]));

  Result.Add(MakeTool('launch_project',
    'Launch a Delphi project under the debugger. PREFER THIS over launch_debuggee: the .dproj supplies the ' +
    'executable (for a package or DLL, its host application), the symbols, the source paths, the run ' +
    'arguments and the working directory; no launch.json is needed. It does not compile: run ' +
    'build_project first when sources changed. Refused when the program is not built or was built for ' +
    'another platform. Stops at entry; then set breakpoints and continue_and_wait. The reply carries ' +
    'project, platform, config, delphi and warnings next to the snapshot. With delphi-devkit (DDK) installed, ' +
    'a path without platform, config, delphi or hostApplication is launched as set there, and its project ids ' +
    'and names work too; describedBy says who answered (dproj or ddk, whose errors come back verbatim).',
    WithExceptionRuleProps([Prop('project', 'string', 'Path of the .dproj, or a DDK project id or name.', True),
     Prop('platform', 'string', PLATFORM_DESC),
     Prop('config', 'string', CONFIG_DESC),
     Prop('delphi', 'string', DELPHI_DESC),
     Prop('hostApplication', 'string', 'The program to run instead of the one the project names (Run > Parameters), such as the one that loads a package.'),
     Prop('args', 'string', 'Command-line arguments, instead of the project''s run parameters.'),
     Prop('cwd', 'string', CWD_DESC),
     Prop('stopAtEntry', 'boolean', 'Accepted for compatibility; the launch always stops at entry.'),
     Prop('stepIsolationReleaseMs', 'integer', 'Step isolation: how long (ms) a step may keep every other thread frozen while the stepped thread waits on an object with no owner (an event, a semaphore, I/O) before the others are released; a wait on a lock a frozen thread holds is released at once. Default 3000. 0 = never release (strict); negative = never freeze.'),
     Prop('stepIsolation', 'string', '"auto" (default: freeze other threads for each step, release on a detected deadlock) or "none" (never freeze; the IDE''s behaviour).'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC),
     ArrayProp('exceptionFilters', 'Exception filter ids to enable, as in launch_debuggee.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Delphi exception class filter, as in launch_debuggee.')])));

  Result.Add(MakeTool('attach_to_project',
    'Attach to the running executable of a Delphi project: the program, or the host application of a ' +
    'package or DLL. The project supplies the executable name, the symbols and the source paths, ' +
    'exactly as for launch_project. One running instance is attached to directly; several ' +
    'instances fail with the candidate list unless processId names one. The program is stopped, ' +
    'as by attach_to_process; the reply carries the same project fields as launch_project.',
    WithExceptionRuleProps([Prop('project', 'string', 'Path of the .dproj, or a DDK project id or name.', True),
     Prop('platform', 'string', PLATFORM_DESC),
     Prop('config', 'string', CONFIG_DESC),
     Prop('delphi', 'string', DELPHI_DESC),
     Prop('hostApplication', 'string', 'The program that loads the package or DLL, instead of the one the project names.'),
     Prop('processId', 'integer', 'PID to attach to when several instances of the executable are running.'),
     ArrayProp('exceptionFilters', 'Exception filter ids to enable, as in launch_debuggee.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Delphi exception class filter, as in launch_debuggee.'),
     Prop('stepIsolationReleaseMs', 'integer', 'Step isolation: how long (ms) a step may keep every other thread frozen while the stepped thread waits on an object with no owner (an event, a semaphore, I/O) before the others are released; a wait on a lock a frozen thread holds is released at once. Default 3000. 0 = never release (strict); negative = never freeze.'),
     Prop('stepIsolation', 'string', '"auto" (default: freeze other threads for each step, release on a detected deadlock) or "none" (never freeze; the IDE''s behaviour).'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC),
     Prop('killOnDetach', 'boolean', 'If true, terminate the target when the debug session ends; default false (leave it running).')], True)));

  Result.Add(MakeTool('attach_from_config',
    'Attach using an existing VS Code launch.json or .code-workspace "attach" configuration ' +
    '(same file the DAP debugger uses): it supplies the process selector (processId/processName), ' +
    'program/map/rsm and the source paths, so you need not restate them. JSONC and ' +
    '${workspaceFolder}/${env:} are handled. The program is stopped, as by attach_to_process.',
    WithExceptionRuleProps([Prop('configFile', 'string', 'Path to launch.json or to a .code-workspace. Defaults to .vscode\launch.json under the current directory.'),
     Prop('configName', 'string', 'Which configuration ("name"). Defaults to the first "delphi" / "delphi-win64" request:"attach" entry.'),
     Prop('workspaceFolder', 'string', 'Base for ${workspaceFolder}. Defaults to the folder holding .vscode for a launch.json, or to the first folder of a .code-workspace.'),
     ArrayProp('exceptionFilters', 'Exception filter ids to enable, as in launch_debuggee.', ItemsOfType('string')),
     Prop('delphiExceptionClasses', 'string', 'Delphi exception class filter, as in launch_debuggee.'),
     Prop('holdThreadsAtBreakpoints', 'boolean', HOLD_THREADS_DESC),
     Prop('killOnDetach', 'boolean', 'Terminate the target on session end; default false.')], True)));

  Result.Add(MakeTool('set_step_isolation_release',
    'Switch the step-isolation deadlock detector for the rest of the session. A step keeps every ' +
    'other thread frozen; with auto-release ON (the default) the frozen threads are released when ' +
    'the stepped thread is found waiting on one of them (at once when the lock''s owner is known, ' +
    'after releaseMs of an unowned wait otherwise). OFF = strict isolation: other threads stay frozen ' +
    'for the whole step even if the stepped-over call waits on one of them - use pause_execution to ' +
    'break in. Applies to a step already in flight. The current state is also in ' +
    'get_debug_session_status.stepIsolation.',
    [Prop('enabled', 'boolean', 'true = auto-release on (the configured threshold, or releaseMs); false = strict isolation.', True),
     Prop('releaseMs', 'integer', 'Optional: the unowned-wait threshold in ms to use while enabled (replaces the configured value for this session).')]));

  Result.Add(MakeTool('detach_debugger',
    'Detach from the debuggee, leaving the process RUNNING, whether it was launched or ' +
    'attached (killOnDetach does not apply).', []));

  Result.Add(MakeTool('terminate_debuggee',
    'Terminate the debuggee process, an attached one too.', []));

  Result.Add(MakeTool('stop_debugging',
    'End the debugging session. Detaches (leaving the process running) for an attached ' +
    'session, or terminates a launched one, unless killOnDetach was set.', []));

  Result.Add(MakeTool('get_debug_session_status',
    'Return the current session state (none/launching/attaching/running/stopped/exited/' +
    'detached/terminated) and, when stopped, the stop reason and current location. ' +
    '`waitingForSymbols` is there while a step waits for the symbols of the module it entered.', []));

  // ---- Breakpoints ----
  Result.Add(MakeTool('set_breakpoint',
    'Add a source-line breakpoint, or replace the one already on that line. The file''s ' +
    'other breakpoints are kept (use set_breakpoints to replace a file''s whole set). ' +
    'Returns whether the line resolved to code (verified). Optional condition / ' +
    'hit-count / logpoint refine when it fires.',
    [Prop('sourceFile', 'string', 'Source file basename or path (e.g. "Unit1.pas").', True),
     Prop('line', 'integer', 'Source line number (1-based).', True),
     Prop('condition', 'string', 'Pascal expression; the breakpoint only stops when it is true / non-zero (e.g. "i = 3", "Count > 10").'),
     Prop('hitCondition', 'string', 'Hit-count gate: "5" (5th hit), ">5", ">=5", "%5" (every 5th).'),
     Prop('logMessage', 'string', 'Logpoint: when set, the breakpoint does NOT stop; it emits this message (with {expr} substituted) to the debugger output instead.')]));

  Result.Add(MakeTool('set_breakpoints',
    'Set several breakpoints at once. Each object in "breakpoints" takes sourceFile, ' +
    'line, and optional condition / hitCondition / logMessage. All breakpoints for a ' +
    'given file replace that file''s previous set; files not listed are unchanged.',
    [ArrayProp('breakpoints', 'Array of { sourceFile, line, condition?, hitCondition?, logMessage? }.',
       ItemsOfObject(
         [Prop('sourceFile', 'string', 'Source file path (absolute, or relative to sourceRoot).', True),
          Prop('line', 'integer', '1-based line number.', True),
          Prop('condition', 'string', 'Expression that must be true for the breakpoint to stop.'),
          Prop('hitCondition', 'string', 'Hit-count gate: "5" (5th hit), ">5", ">=5", "%5" (every 5th).'),
          Prop('logMessage', 'string', 'Logpoint: emit this message (with {expr} substituted) instead of stopping.')]),
       True)]));

  Result.Add(MakeTool('list_breakpoints',
    'List all currently set breakpoints with their verified state.', []));

  Result.Add(MakeTool('remove_all_breakpoints',
    'Remove every breakpoint (source and address).', []));

  Result.Add(MakeTool('set_breakpoint_at_address',
    'Set (or replace) a breakpoint at an ABSOLUTE ADDRESS instead of a source line -- what ' +
    'makes disassemble() actionable in a frame with no symbols (a runtime package built ' +
    'without debug info) or at a specific instruction found by inspection. The address is ' +
    'resolved against the CURRENTLY LOADED modules and stored as (module, offset), never as ' +
    'the bare address -- an address is meaningless across a relaunch or an ASLR-rebased ' +
    'package, so it is re-resolved to a fresh address whenever that module (re)loads. An ' +
    'address inside a module that is NOT currently loaded is refused (verified=false, with a ' +
    'reason) rather than planted somewhere that may belong to something else once a module ' +
    'maps there. Setting the same address again replaces the prior entry. Optional condition / ' +
    'hit-count / logpoint work exactly as they do for a source breakpoint. Appears in ' +
    'list_breakpoints with kind="address".',
    [Prop('address', 'string', 'Absolute address, e.g. "0x140012340" (as echoed by disassemble/get_call_stack/get_raw_stack_scan). Decimal is also accepted.', True),
     Prop('condition', 'string', 'Pascal expression; the breakpoint only stops when it is true / non-zero.'),
     Prop('hitCondition', 'string', 'Hit-count gate: "5" (5th hit), ">5", ">=5", "%5" (every 5th).'),
     Prop('logMessage', 'string', 'Logpoint: when set, the breakpoint does NOT stop; it emits this message (with {expr} substituted) to the debugger output instead.')]));

  Result.Add(MakeTool('remove_breakpoint_at_address',
    'Remove one address breakpoint by id (from set_breakpoint_at_address or list_breakpoints). ' +
    'Returns the remaining breakpoints (source and address).',
    [Prop('id', 'string', 'The id of the address breakpoint to remove.', True)]));

  // ---- Data breakpoints (watchpoints) ----
  Result.Add(MakeTool('set_data_breakpoint',
    'Set a hardware watchpoint that stops execution when the watched memory is written ' +
    '(or read-or-written). Backed by the CPU''s debug registers: only 4 slots exist, shared ' +
    'by the whole process, and the 5th request is refused by name (what already holds the ' +
    'slots), never silently dropped. There is NO read-only watchpoint on x86/x64 -- ' +
    'access="readWrite" is the closest to "stop on read" and it ALSO fires on writes, it does ' +
    'not filter them out; the response says so. A local variable is refused with a reason -- ' +
    'its address is only valid for the lifetime of its stack frame -- so watch the containing ' +
    'global or object field instead, or pass a literal address you already have. Requires the ' +
    'session to be stopped (arming touches live thread contexts). When it fires, the stop''s ' +
    'stopReason is "dataBreakpoint" and dataBreakpointDescription names the watched ' +
    'expression, the old and new values, and the THREAD that wrote it -- frequently the whole ' +
    'answer to "who did this".',
    [Prop('expression', 'string',
       'A literal address ("0x1234", "$1234" or a plain decimal), a global/unit variable name, ' +
       'or an EXPRESSION. A bare name is watched at its own storage; any other expression is ' +
       'resolved by one rule: "@X" is already an address, anything else is watched where IT ' +
       'lives -- so "Arr[High(Arr)]" watches the last element and "PByte(@Arr[0]) - 1" watches ' +
       'the byte just before the buffer, which is how you find who writes past an array. ' +
       'Local variables named bare are refused, not silently accepted as a stale address; "@Name" ' +
       'watches a local, or the caller''s variable for a parameter passed by reference, until its frame exits.', True),
     Prop('size', 'integer',
       'Width in bytes: 1, 2, 4 or 8. The address must already be aligned to this width; a ' +
       'misaligned or other-width request is refused, never rounded.', True),
     Prop('access', 'string',
       '"write" to stop only on writes, or "readWrite" to also catch reads -- there is no ' +
       'read-only hardware watchpoint on x86/x64, so "readWrite" ALSO fires on writes, it does ' +
       'not filter them out. "read" alone is refused rather than silently treated as "readWrite".',
       True)]));

  Result.Add(MakeTool('list_data_breakpoints',
    'List every data breakpoint (watchpoint) currently tracked: id, expression, resolved ' +
    'address (plus owning module+rva when known), size, access, whether it actually armed ' +
    '(verified), the hardware slot it holds (0-3, or -1 when refused/not yet armed), and a ' +
    'message -- the refusal reason when not verified, or the read-or-write caveat when access ' +
    'is "readWrite".', []));

  Result.Add(MakeTool('remove_data_breakpoint',
    'Remove one data breakpoint by id (from set_data_breakpoint or list_data_breakpoints) and ' +
    'free its hardware slot. Returns the remaining data breakpoints. Requires the session to ' +
    'be stopped.',
    [Prop('id', 'string', 'The id of the data breakpoint to remove.', True)]));

  // ---- Execution control ----
  Result.Add(MakeTool('continue_and_wait',
    'Resume execution and wait until the debuggee next stops (breakpoint, exception, ' +
    'pause) or exits. Returns a compact debug snapshot of the new state.',
    [Prop('timeoutMs', 'integer', 'Max milliseconds to wait before returning a still-running result (default 30000).')]));

  Result.Add(MakeTool('step_over',
    'Step over one source line, then wait for the stop. By default the stopped thread; ' +
    'pass threadId (from get_threads) to step another thread -- only that thread advances ' +
    '(the rest stay frozen), and run control afterwards targets it. Pass ' +
    'granularity="instruction" to step exactly one machine instruction instead (landing on ' +
    'a `call` runs to the return address rather than entering it, same as the default -- see ' +
    'that granularity''s notes on step_into). Returns a snapshot -- UNLESS the instruction ' +
    'step is refused (disassembler unavailable, undecodable bytes), which comes back as ' +
    'isError:true with the reason instead of a snapshot, and nothing moves.',
    [Prop('threadId', 'integer',
      'OS thread id to step (from get_threads). Omit for the current stopped thread.', False),
     Prop('granularity', 'string',
      '"statement" (default) or "instruction". At instruction granularity a `rep`-prefixed ' +
      'string instruction still completes as a whole, not one iteration at a time.', False)]));
  Result.Add(MakeTool('step_into',
    'Step into a call on the current source line, then wait for the stop. By default the ' +
    'stopped thread; pass threadId (from get_threads) to step another thread. Pass ' +
    'granularity="instruction" to step exactly ONE machine instruction instead of one source ' +
    'line -- lands wherever that instruction goes, including inside a callee. Useful in code ' +
    'with no line table (a runtime package built without debug info), where a source-level ' +
    'step has no terminating condition. A step into a module whose symbols are still being ' +
    'read (a package just loaded) waits for them: past the call''s bound (30 s) the answer is state ' +
    '`running` with `waitingForSymbols`; the step is still in flight, so call wait_until_stopped. ' +
    'Returns a snapshot -- UNLESS the instruction step is ' +
    'refused: no fallback decoder exists in this project, so an unavailable disassembler ' +
    'backend or bytes that do not decode come back as isError:true with the reason, and ' +
    'nothing moves (not even a partial step).',
    [Prop('threadId', 'integer',
      'OS thread id to step (from get_threads). Omit for the current stopped thread.', False),
     Prop('granularity', 'string',
      '"statement" (default) or "instruction". At instruction granularity a `rep`-prefixed ' +
      'string instruction still completes as a whole (it retires one iteration per CPU trap; ' +
      'stepping "into" it one iteration at a time would take one stop per byte moved).', False)]));
  Result.Add(MakeTool('step_out',
    'Run until the current function returns, then wait for the stop. By default the stopped ' +
    'thread; pass threadId (from get_threads) to step another thread. Pass ' +
    'granularity="instruction" for the same run-to-return but PROVEN at the instruction level ' +
    '(.pdata unwind info on x64, [EBP+4] on x86) -- when no return address can be proven ' +
    '(x64 code with no unwind data) it REFUSES (isError:true with the reason) rather than run ' +
    'to somewhere plausible; unlike the default statement-level step-out it never falls back ' +
    'to single-stepping, which has no terminating condition without a line table. Returns a ' +
    'snapshot on success.',
    [Prop('threadId', 'integer',
      'OS thread id to step (from get_threads). Omit for the current stopped thread.', False),
     Prop('granularity', 'string',
      '"statement" (default) or "instruction".', False)]));

  // ---- Registers ----
  Result.Add(MakeTool('get_registers',
    'Return the general-purpose registers and flags of the currently stopped thread. The ' +
    'NAMES follow the TARGET''s bitness: a 64-bit debuggee reports RIP, RSP, RBP, RAX..RDI, ' +
    'R8..R15, EFlags (`size` 8, except 4 for EFlags); a 32-bit one reports EIP, ESP, EBP, ' +
    'EAX..EDI, EFlags (`size` 4) and NO R8..R15, because those registers do not exist at ' +
    'that width. Each `value` is a hex string ("0x..."), never a bare number -- a register ' +
    'does not fit an IEEE double without loss. Requires the session to be stopped.', []));

  Result.Add(MakeTool('set_register',
    'Write one register of the currently stopped thread by name. Either spelling is ' +
    'accepted on either bitness ("EAX" and "RAX" name the same register, case-insensitive); ' +
    'on a 64-bit target an E-name writes the low 32 bits and zero-extends, as the hardware ' +
    'does. Returns the register''s new value, re-read from the thread so the response proves ' +
    'the write rather than echoing back what was asked for -- on a 32-bit target that is ' +
    'also how you see the value truncated to the real register width. A name the target has ' +
    'no such register for is refused (isError:true), never silently ignored: writing R8..R15 ' +
    'on a 32-bit target is an error. Requires the session to be stopped.',
    [Prop('name', 'string', 'Register name, e.g. "RAX" / "EAX", "RIP" / "EIP", "EFlags" (case-insensitive).', True),
     Prop('value', 'string', 'New value, decimal or 0x-hex.', True)]));

  Result.Add(MakeTool('pause_execution',
    'Pause a running debuggee. Returns a snapshot once it stops; at once when it is already ' +
    'stopped or has exited.', []));

  Result.Add(MakeTool('wait_until_stopped',
    'Wait until the debuggee stops (without issuing a command). Use after the target was ' +
    'left running. Returns a snapshot; at once when it is already stopped or has exited.',
    [Prop('timeoutMs', 'integer', 'Max milliseconds to wait (default 30000).')]));

  // ---- State inspection ----
  Result.Add(MakeTool('get_current_source_location',
    'Return the current function, source file and line at the stop.', []));

  Result.Add(MakeTool('get_call_stack',
    'Return the call stack (innermost frame first) with function, source file and line. ' +
    'By default the stopped/current thread; pass threadId (from get_threads) to walk another thread.',
    [Prop('threadId', 'integer',
      'OS thread id to walk (from get_threads). Omit for the current stopped thread.', False)]));

  Result.Add(MakeTool('get_loaded_modules',
    'List every image mapped in the debuggee (the executable first, then each DLL / runtime ' +
    'package), with its load base, size, symbol state and the debug-info formats that actually ' +
    'loaded for it. Answers the two questions a nameless frame raises: is the owning module even ' +
    'loaded, and does it carry debug info. `symbols` is the same vocabulary the frames use -- ' +
    '"loaded", "noSymbols" (built without debug info), "indexing" (retry shortly). `formats` ' +
    'lists what REGISTERED ("td32", "map", "rsm", "dcp", "jdbg", "tds"), not what was looked ' +
    'for, so an empty list next to "noSymbols" means the binary has none rather than that a ' +
    'sidecar is merely missing. Also the way to tell whether a breakpoint that has not bound is ' +
    'waiting for a package that is not loaded YET. Valid while running as well as while stopped.',
    []));

  Result.Add(MakeTool('get_source_files',
    'List the source files the loaded debug info can name, grouped by owning module. ' +
    'This is the file spelling set_breakpoint expects -- use it instead of guessing a name ' +
    'from a unit or a path. Each group carries `listedBy` (the format that produced the list: ' +
    '"td32", "tds" or "map"), `complete` (false while an index is still filling -- re-ask ' +
    'shortly, the list is partial), and `fileCount`. `listedBy` is null when the module''s ' +
    'loaded formats CANNOT enumerate files (".rsm", ".dcp" and ".jdbg" map addresses but hold ' +
    'no file index): that means "unknown", NOT "this module has no source files", and a ' +
    'breakpoint there may still bind. Only formats already loaded are consulted, so a module ' +
    'whose sidecars have not been probed yet can be missing from the answer; get_loaded_modules ' +
    'says which those are. Valid while running as well as while stopped. ' +
    'Pass `module` to restrict the answer to one image (matched on the file name, ' +
    'case-insensitive), or `nameOnly` to drop the compile-time paths.',
    [Prop('module', 'string',
       'Restrict to this module file name, e.g. "myapp.exe" or "libfoo.bpl". Omit for all.', False),
     Prop('nameOnly', 'boolean',
       'Omit the recorded compile-time path of each file and return names only (default false).', False)]));

  Result.Add(MakeTool('get_raw_stack_scan',
    'LAST RESORT, and NOT a call stack. Brute-force sweep of the thread''s stack for words ' +
    'that could be return addresses, ordered from the top of the stack down. Use it only when ' +
    'get_call_stack STOPS short -- 32-bit targets carry no unwind data, so the walk ends at the ' +
    'first routine built without a frame pointer -- and the question is which of the user''s own ' +
    'routines is somewhere underneath. Each hit is marked kind="rawStackHit"; proven=true means ' +
    'the instruction ending at that address was DECODED and is a call, proven=false means there ' +
    'was no line table to decode from. NEITHER means the routine is still on the current chain: ' +
    'a call that has already returned leaves its return address behind, and no sweep can tell the ' +
    'difference. Report these as places the program HAS BEEN, never as callers, and never merge ' +
    'them into a call stack.',
    [Prop('threadId', 'integer',
       'OS thread id to sweep (from get_threads). Omit for the current stopped thread.', False),
     Prop('maxItems', 'integer',
       'Stop after this many hits. Omit for all of them.', False)]));

  Result.Add(MakeTool('get_threads',
    'List the debuggee''s threads at the current stop (id, name, isStopped, isCurrent). ' +
    'isCurrent marks the thread the debugger reports for this stop -- after a pause that is ' +
    'the main application thread, not the transient thread the OS injected to break in. ' +
    'Pass another thread''s id to get_call_stack to inspect it. Each thread also carries ' +
    '`lastError` (its TEB LastErrorValue, i.e. what GetLastError would return in THAT ' +
    'thread) and `lastStatus` (the NTSTATUS underneath it, which usually says why) -- ' +
    'the answer to "which thread failed and with what" without adding logging and ' +
    'rebuilding. Both fields are absent when the TEB could not be read, so an absent ' +
    'field and a zero (meaning the last call succeeded) stay distinguishable. The same ' +
    'two values are available to evaluate_expression as `$lasterror` and `$laststatus` ' +
    'for the stopped thread.', []));

  Result.Add(MakeTool('set_exception_filters',
    'Change which exceptions break, on the LIVE session (also settable at launch via ' +
    'exceptionFilters). Useful to silence first-chance breaks in an app that raises many ' +
    '(e.g. pass ["unhandled"] so only truly-unhandled exceptions stop).',
    [ArrayProp('filters', 'Any of "delphi", "av", "all", "unhandled". ["unhandled"] = stop only on crashes; [] = never stop on any exception, unhandled included.', ItemsOfType('string'), True),
     Prop('delphiExceptionClasses', 'string', 'Comma/semicolon-separated class names to narrow the "delphi" filter. Empty = all.')]));

  Result.Add(MakeTool('set_exception_rules',
    'Replace the exception rules of the LIVE session (the ones a launch / attach tool took as ' +
    'exceptionRules / exceptionRulesFile). ' + EXCEPTION_RULES_SCOPE_NOTE + ' Use it to watch ' +
    'exceptions without stopping: e.g. [{"classIs": "Exception", "action": "logStack"}] keeps the ' +
    'debuggee running while every Delphi raise is recorded for get_exception_log. Pass exactly ' +
    'one of rules / rulesFile. A malformed rule fails the whole call and changes nothing. Returns ' +
    'the rules now in force, as get_exception_rules. ' + EXCEPTION_RULE_SCHEMA_DESC,
    [ArrayProp('rules', 'The new rules, first match wins. [] removes them.', ItemsOfType('object')),
     Prop('rulesFile', 'string', 'Instead of rules: the path of a JSON file holding them (a bare array, ' +
       'or an object with an "exceptionRules" array; strict JSON). Read once, by this call.')]));

  Result.Add(MakeTool('get_exception_rules',
    'Return the exception rules of this debug session, in evaluation order (first match wins): ' +
    'what the launch / attach tool or the last set_exception_rules received. No other rules ' +
    'apply. {rules, ruleCount}.', []));

  Result.Add(MakeTool('get_exception_log',
    'Return the exceptions that a "log" or "logStack" rule recorded since the previous call ' +
    '(incremental), oldest first, as data: sequence, threadId, code, address, firstChance, ' +
    'exceptionClass, message, action, raiseSite {file, unit, line} (the first frame with source, ' +
    'null when unresolved) and, for logStack, frames [{function, unit, file, line, address, ' +
    'module}] of the raising thread, top first. "dropped" counts older records discarded because ' +
    'more than 1000 accumulated between two calls. The same records also appear as text in ' +
    'get_debugger_output.', []));

  Result.Add(MakeTool('get_locals',
    'Return the local variables of a stack frame with their formatted values and types. ' +
    'A class/record value carries expandable:true and a handle; pass the handle to ' +
    'expand_variable to read its children. Defaults to the top frame of the stopped ' +
    'thread; after a pause that is usually inside a system DLL and has no locals, so ' +
    'read the stack with get_call_stack and pass the frameIndex of the frame you want.' +
    LIST_STRING_LIMIT_NOTE,
    [Prop('frameIndex', 'integer',
       'Stack frame to read, as returned by get_call_stack (0 = innermost). Omit for the top frame.', False),
     Prop('threadId', 'integer',
       'OS thread id owning the frame (from get_threads). Omit for the stopped thread.', False)]));

  Result.Add(MakeTool('expand_variable',
    'Read the child fields of an expandable variable (class instance or record), given ' +
    'the handle returned by get_locals / get_compact_debug_snapshot / a prior ' +
    'expand_variable. Handles are valid until the next stop. Nested classes/records in ' +
    'the result carry their own handles, so object graphs can be walked step by step.' +
    LIST_STRING_LIMIT_NOTE,
    [Prop('handle', 'string', 'The opaque expansion handle of the variable to expand.', True)]));

  Result.Add(MakeTool('get_variable',
    'Return a single named variable. Prefers a frame local (so a class/record/array ' +
    'result carries an expansion handle); otherwise evaluates the name (fields, globals, ' +
    'dotted paths). Pass maxStringLength to read a string longer than 4096 characters in full.',
    [Prop('name', 'string', 'The variable or expression name, e.g. "Widget" or "Self.Count".', True),
     Prop('frameIndex', 'integer',
       'Stack frame to read in, as returned by get_call_stack (0 = innermost). Omit for the top frame.', False),
     Prop('threadId', 'integer',
       'OS thread id owning the frame (from get_threads). Omit for the stopped thread.', False),
     Prop('maxStringLength', 'integer', MAX_STRING_LENGTH_DESC, False)]));

  Result.Add(MakeTool('evaluate_expression',
    'Evaluate a Pascal expression in the context of a stack frame (locals, fields, ' +
    'globals, arithmetic, casts, method calls). Defaults to the top frame of the stopped ' +
    'thread; after a pause that is usually inside a system DLL where nothing resolves, so ' +
    'pass the frameIndex of a frame in your own code. Pass maxStringLength to read a long ' +
    'string (e.g. JSON, SQL or a log a function of the program returns) in full.',
    [Prop('expression', 'string', 'The expression to evaluate, e.g. "Widget.FValue" or "Count + 1".', True),
     Prop('frameIndex', 'integer',
       'Stack frame to evaluate in, as returned by get_call_stack (0 = innermost). Omit for the top frame.', False),
     Prop('threadId', 'integer',
       'OS thread id owning the frame (from get_threads). Omit for the stopped thread.', False),
     Prop('maxStringLength', 'integer', MAX_STRING_LENGTH_DESC, False)]));

  Result.Add(MakeTool('get_exception_details',
    'When stopped on an exception, return its class, message, description and stack.', []));

  Result.Add(MakeTool('get_compact_debug_snapshot',
    'Return, in one call: session state, stop reason, current thread, current location, ' +
    'top stack frames, top-frame locals, and exception info if any. When stopReason is ' +
    '"dataBreakpoint" (a watchpoint fired), dataBreakpointDescription names the watched ' +
    'expression, the old and new values, and the firing thread. Minimises round trips.' +
    LIST_STRING_LIMIT_NOTE, []));

  Result.Add(MakeTool('get_debuggee_output',
    'Return the program''s output produced since the previous call (incremental): its OutputDebugString text ' +
    'and, for a console program, what it wrote to stdout and stderr. A console program''s stdin reads as empty.', []));

  Result.Add(MakeTool('get_debugger_output',
    'Return debugger-generated output since the previous call — notably logpoint messages ' +
    'and the exceptions "log" / "logStack" rules recorded (incremental).', []));

  Result.Add(MakeTool('read_memory',
    'Read a block of the debuggee''s memory. By default returns the bytes as hex plus ' +
    'little-endian integer interpretations, for inspecting raw structures (VMT slots, ' +
    'record fields) the evaluator does not surface. With format "utf16", "utf8" or "ansi" ' +
    'the block is returned as text instead (half the size of hex), e.g. a buffer whose ' +
    'address and length you know; the result then states bytesRead, bytesDecoded, chars ' +
    'and format. If the block runs into unreadable memory, the bytes read before it are ' +
    'returned with partial:true and failedAt. The session must be stopped.',
    [Prop('address', 'string', 'Start address, decimal or 0x-hex (e.g. "0x239B7765CC0").', True),
     Prop('count', 'integer', 'Number of bytes to read (1..1048576).', True),
     Prop('format', 'string', '"hex" (default), "utf16", "utf8" or "ansi".'),
     Prop('codePage', 'integer', 'Code page for format "ansi" (e.g. 1252, 932). Default: the system ANSI code page, stated in the result.'),
     Prop('stopAtNull', 'boolean', 'Text formats only: stop decoding at the first null character (a 2-byte zero for utf16). Default false.')]));

  Result.Add(MakeTool('write_memory',
    'Write bytes into the debuggee''s memory at an address. Use with care — it mutates the ' +
    'live process. The session must be stopped.',
    [Prop('address', 'string', 'Start address, decimal or 0x-hex.', True),
     Prop('hexBytes', 'string', 'Bytes to write as contiguous hex (e.g. "48008B00"); whitespace ignored.', True)]));

  Result.Add(MakeTool('disassemble',
    'Disassemble machine code (Zydis, x86/x64, either bitness) starting at an address or at a ' +
    'call-stack frame''s instruction pointer. Use this instead of reading raw bytes with ' +
    'read_memory and reading them yourself — hand-decoding bytes produces a confident WRONG ' +
    'answer, which this tool exists to prevent. Each instruction reports its address (the same ' +
    '"0x..." string a frame or a raw-stack-scan hit already carries in its own "address" field — ' +
    'pass that straight back in, no re-parsing needed), raw bytes, Intel-syntax text, and — when ' +
    'a symbol provider knows one — the nearest function+offset and source file/line. An ' +
    'instruction Zydis cannot decode is reported as "db XX" with decoded:false — NEVER a guessed ' +
    'mnemonic. If the Zydis DLL is missing or the wrong version (no VC++ runtime, or not ' +
    'installed at all), the call returns available:false with a reason and no instructions at ' +
    'all — the ORDINARY case on a machine without it, not an error. ' +
    'Optional "before" asks for up to that many instructions PRECEDING the address. x86/x64 ' +
    'cannot be decoded backwards, so this is answered ONLY when a PROVEN earlier instruction ' +
    'boundary exists (the containing function''s start — from debug info, or from the module''s ' +
    'PE export table when it has none at all — or a nearer line-table boundary) AND decoding ' +
    'forward from it lands EXACTLY on the requested address. When neither holds, "before" comes ' +
    'back with refused:true and a reason naming the cause — but the forward "instructions" are ' +
    'still returned: a refused "before" is not a failed call. The result never mixes proven and ' +
    'unproven instructions in one list.',
    [Prop('address', 'string',
       'Start address, decimal or 0x-hex — e.g. the "address" field already on a stack frame or a ' +
       'raw-stack-scan hit. Omit to use frameIndex/threadId instead.'),
     Prop('frameIndex', 'integer',
       'Used only when address is omitted: which call-stack frame''s instruction pointer to start ' +
       'at, as returned by get_call_stack (0 = innermost). Omit for the top frame.'),
     Prop('threadId', 'integer',
       'Used only when address is omitted: OS thread id owning the frame (from get_threads). ' +
       'Omit for the stopped thread.'),
     Prop('count', 'integer', 'Number of instructions to decode forward from the address (1..500). Default 10.'),
     Prop('before', 'integer',
       'Number of instructions to also return PRECEDING the address (0..100). Default 0 (omitted). ' +
       'May come back refused — see the tool description.')]));

  // ---- Profiler and coverage ----
  AddProfilerTools(Result);
end;

end.
