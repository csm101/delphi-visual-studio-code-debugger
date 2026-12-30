---
name: delphi-debug
description: Debug a Delphi program on Windows with the delphi-debugger MCP server - from a .dproj to a build with debug information, a breakpoint, and the real values. Use it whenever a Delphi (Object Pascal) program misbehaves, raises an exception, hangs, returns a wrong value or has to be built or run to find out what it does, and whenever a question about it is better answered by running it than by reading it.
---

# Debugging a Delphi program

The server needs a Windows machine with Delphi installed, and nothing else: no
IDE running, no VS Code, no launch configuration. A project is the path of its
`.dproj`.

**A project's own instructions win.** When the repository has a skill or a
section of `CLAUDE.md` / `AGENTS.md` about debugging, building or running its
programs, follow it: it knows which executable to start, how the project is
built, which data it may touch. This skill is the general mechanics they rely on.

## From the project to a stop

1. **`describe_project`** with the `.dproj`. Not sure which one? Call it with a
   directory: it lists the projects. If several could be meant, ask.
   Read in the answer:
   - `delphi.uncertain`: nothing says which Delphi compiles this project. Ask
     the user once, and save the answer in `.delphi-debugger.json` as the text
     there explains, so nobody is asked again.
   - `debugOptions.missing`: the build lacks what the debugger reads. See below.
   - `output.exists`: whether there is something to run.
   - `launchConfigurations`: VS Code configurations of this project. Use
     `launch_from_config` only when the user names one or asks for it.
2. **`build_project`** when the program does not exist or sources changed. It
   compiles what changed. `build: "running"` means it goes on: call
   `build_wait`. On `failed`, fix the errors listed and build again.
3. **`launch_project`**. It stops at the entry point, before any unit of the
   program has run. `platform`, `config`, `args`, `cwd` and `hostApplication`
   win over what the project says. After a build, pass the `platform` and
   `config` it built: with delphi-devkit installed, a path alone launches the
   configuration active there (`describedBy: "ddk"` in the answer).
4. **`set_breakpoint`** (`sourceFile`, `line`), then **`continue_and_wait`**.
5. At the stop: `get_locals`, `get_call_stack`, `evaluate_expression`,
   `expand_variable`. Then `step_over`, `step_into`, `step_out`, or
   `continue_and_wait` again.
6. **`terminate_debuggee`** when done. `detach_debugger` instead leaves the
   program running.

A program already running: `attach_to_project`, or `attach_to_process` with a
pid. It stops the program where it is; `detach_debugger` lets it go on.

Before starting an application you do not know, consider what it does when it
runs: a business application may connect to a production database. If you
cannot tell, ask.

## A build the debugger can read

`configure_debug_build` writes the missing options into the project's Debug
configuration. The project file is shared with other people, so call it without
`apply` first, show the user what would change, and apply it when they agree.
Then build once with `rebuild: true`: a normal build does not recompile units
because an option changed, and those units would have no line numbers.

Do not work around it by passing options to MSBuild or dcc yourself: the next
build made in the IDE would undo it. Leave the Release configuration alone
unless the user names it.

If you have to run MSBuild yourself, call `rsvars.bat` of the right Delphi
first and always pass `/p:DCC_UseMSBuildExternally=true`: otherwise a long
library path does not fit on the command line and the build fails before
compiling anything.

## Packages

A project of kind `package` or `library` is run by its host application, taken
from the project (Run > Parameters) or from `hostApplication`. Breakpoints in its
units may be set at the entry stop, before the package is loaded: they bind when
it loads. `verified: false` until then is normal.

## Finding the cause

- **Decide what each stop must tell you** before setting the breakpoint, and
  put it where two explanations differ.
- **Exceptions**: a launch stops where a Delphi exception is raised, before any
  handler. `get_exception_details` and `get_call_stack` there are worth more
  than the message. A program that raises many harmless exceptions: pass
  `exceptionRules`, or `[{"classIs":"Exception","action":"logStack"}]` to record
  them all without stopping and read them with `get_exception_log`.
- **A loop, the thousandth pass**: `condition` or `hitCondition` on the
  breakpoint; `logMessage` with `{expression}` prints without stopping.
- **Who changes this field?** `set_data_breakpoint` stops at the write. Four at
  a time.
- **It hangs**: `pause_execution`, then `get_threads` and the call stack of the
  main thread and of whatever it waits for.
- **A wait that ran out is not a hang.** `running` after `continue_and_wait`
  means that the breakpoint was not reached yet: perhaps the program waits for
  the user. Say what to do in its window, then `wait_until_stopped`.

## Values that look wrong

- Constant garbage in locals, or a breakpoint that stops a few lines off: the
  program was built from other sources. Build again.
- A variable that is not available or keeps an old value: the unit was compiled
  with optimization. Check `debugOptions`.
- A local that was not assigned yet holds whatever was there before; step past
  the assignment.
- Evaluating a property may run its getter, which may have side effects. Read
  the field when there is one.

Report what you observed as observed (this line, this value) and what you infer
as inferred.

Slow rather than wrong: use the `delphi-performance` skill. What the tests do
not reach: `delphi-coverage`.
