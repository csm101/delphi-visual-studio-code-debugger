# Delphi debugger and profiler for Claude Code

A debugger, a profiler and line coverage for Delphi programs on Windows (32- and
64-bit, runtime packages included), as a Claude Code plugin: one MCP server and
the skills that tell Claude how to use it.

- **delphi-debug**: from a `.dproj` to a build, a breakpoint and the real values.
- **delphi-performance**: where a program spends its time.
- **delphi-coverage**: which lines the tests run.

## Install

```
/plugin marketplace add csm101/claude-plugins
/plugin install delphi-debugger-profiler@mca-software
```

Then ask in your own words: "debug this project, the total of the invoice is
wrong", "why is this import slow", "which code do the tests not reach".

It needs Windows and an installed Delphi that compiles from the command line
(the Community Edition does not; build in the IDE and the rest works). Neither
the IDE nor VS Code has to be running.

If the server is already registered with Claude Code by the VS Code extension or
by `Setup.exe`, remove that registration (`claude mcp remove delphi-debugger -s
user`) so that its tools are not listed twice.

## Source and issues

This repository holds the built plugin only. The source, the documentation and
the issues are in
<https://github.com/csm101/delphi-visual-studio-code-debugger>.
