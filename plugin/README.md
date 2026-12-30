# Delphi debugger for Claude Code

One plugin with an MCP server and three skills, for Delphi programs on Windows
(32- and 64-bit, runtime packages included):

- **delphi-debug**: from a `.dproj` to a build, a breakpoint and the real values.
- **delphi-performance**: where a program spends its time.
- **delphi-coverage**: which lines the tests run.

It needs Windows and an installed Delphi that compiles from the command line
(the Community Edition does not; build in the IDE and the rest works). Neither
the IDE nor VS Code has to be running.

If the server is already registered with Claude Code by the VS Code extension or
by `Setup.exe`, remove that registration (`claude mcp remove delphi-debugger -s
user`) so that its tools are not listed twice.

Source, issues and the other ways to install it:
<https://github.com/csm101/delphi-visual-studio-code-debugger>
