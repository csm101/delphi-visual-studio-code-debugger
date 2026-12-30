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

**With the VS Code extension there is nothing to install.** The
[Delphi Debugger extension](https://marketplace.visualstudio.com/items?itemName=mca-software.delphi-debugger)
installs this plugin by itself when the `claude` CLI is on the machine, and
updates it whenever the extension is updated. `Setup.exe` from the debugger's
releases does the same. The plugin is for those who want Claude Code without
VS Code, and it is the same server either way.

## Update

A new version of the plugin comes out with each version of the debugger.

- **By hand**, from a terminal:

  ```
  claude plugin marketplace update mca-software
  claude plugin update delphi-debugger-profiler@mca-software
  ```

  or in Claude Code: `/plugin`, tab **Installed**, the plugin, **Update now**.
  Start a new session, or run `/reload-plugins`, to load it.
- **Automatically**: Claude Code updates on its own only the plugins of the
  marketplaces where auto-update is on, and for a marketplace you added it is
  off. Turn it on once: `/plugin`, tab **Marketplaces**, `mca-software`, enable
  auto-update. From then on Claude Code looks for a new version a few minutes
  into a session and installs it; the session that follows uses it.
- With the VS Code extension installed, the extension does it.

## Tool names and permissions

The tools of a plugin's server carry the plugin's name:
`mcp__plugin_delphi-debugger-profiler_delphi-debugger__launch_project` and so
on. To allow all of them in a project's `.claude/settings.json`:

```json
{ "permissions": { "allow": ["mcp__plugin_delphi-debugger-profiler_delphi-debugger__*"] } }
```

A rule written for the server registered by hand (`mcp__delphi-debugger`) does
not cover them. If you registered the server yourself with `claude mcp add
delphi-debugger`, remove that registration (`claude mcp remove delphi-debugger
-s user`) or its tools are listed a second time; the extension and `Setup.exe`
remove the ones they made.

## Source and issues

This repository holds the built plugin only. The source, the documentation and
the issues are in
<https://github.com/csm101/delphi-visual-studio-code-debugger>.
