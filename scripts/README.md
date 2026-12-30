# Scripts

What each script in this folder does and when to run it. Every `.bat` finds the
repository by itself, so it is called with its full path from any directory:

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\scripts\build_dap.bat" 2>&1
```

The scripts that build and run the tests are not here: they are in
`DebuggerTests\` (`build_and_run.bat` and its siblings) and `DevTools\`
(`build_all.bat`); the root `CLAUDE.md` lists them.

## Which one do I need?

| I want to | Run |
|---|---|
| rebuild the debug adapter after a change | `build_dap.bat` |
| rebuild the MCP server after a change | `build_mcp.bat` |
| build the adapter and the sample program | `build_debug.bat` |
| make VS Code and Claude Code on this machine use my builds | `install-dev.bat` |
| produce the `.vsix` and the setup zip, without releasing | `build_setup_zip.bat` |
| try the Claude Code plugin locally | `build_claude_plugin.bat` |
| release a version | `make_release.bat`, in the order below |

## Building

| Script | What it does |
|---|---|
| `build_dap.bat` | Compiles the debug adapter, `VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe`. |
| `build_mcp.bat` | Compiles the MCP server, `MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe`, and puts the timing runtime (`DelphiProfRt64.dll`, `DelphiProfRt32.dll`) beside it. Fails with F2039 while a Claude Code or VS Code session holds the server open. |
| `build_debug.bat` | Compiles the sample target (`samples\Debugme`, with `TestPlugin.dll`) and the adapter. |
| `build_installer.bat` | Compiles the installer, `install\Install.exe` (shipped as `Setup.exe`). |
| `setpaths.bat` | Not run by hand: the build scripts call it to find the JCL and DUnitX sources (`JCL_ROOT`, `DUNITX_ROOT` override the default locations) and to export the compiler flags for them. |

## Working on the debugger on this machine

| Script | What it does |
|---|---|
| `install-dev.bat` | Builds the adapter and the MCP server, points the installed VS Code extension at the adapter's build output (`install-dev.ps1`), and registers the MCP server's build output with Claude Code and VS Code (`register-mcp.ps1 -VsCode`). After it, a rebuild is picked up at the next debug session or agent restart, with no copy and no reinstall. |
| `install-dev.ps1` | The part of `install-dev.bat` that patches the installed extension's `package.json`. Not run by hand. |
| `register-mcp.ps1` | Two uses. `register-mcp.ps1 <exe> [-VsCode]` registers that executable with Claude Code as `delphi-debugger` (`claude mcp add`, user scope): the registration of a development build. `register-mcp.ps1 <exe> -Plugin` is what `Setup.exe` runs: it installs or updates the Claude Code plugin and then removes the registrations earlier versions made on that executable. `-Unregister <exe>` removes the registrations pointing at it; with `-Plugin` the plugin too. |

## Packaging

| Script | What it does |
|---|---|
| `update-install.bat` | Builds the adapter and the MCP server and stages them, with `Zydis.dll` and the timing runtime, into `install\mca-software.delphi-debugger\`, the folder the extension is packaged from. |
| `build_vsix.bat` | Packages that staged folder into `dist\mca-software.delphi-debugger-<version>.vsix` with `vsce` (needs Node on PATH). Publishes nothing. |
| `build_setup_zip.bat` | The whole distributable: runs `update-install.bat`, `build_vsix.bat` and `build_installer.bat`, runs `smoke_test_setup.bat` on the staged layout, and writes `dist\delphi-win64-debugger-setup-v<version>.zip`. No zip is produced unless the smoke test passes. |
| `smoke_test_setup.bat <folder>` | Runs `Setup.exe` from a setup-zip layout in a sandbox (per-user folders under `%TEMP%`, stand-in `claude` and `code` commands from `setup-smoke\`) and fails unless an install brings the Claude Code plugin, `--uninstall` removes it, and an editor holding the Marketplace copy is left alone. Touches nothing on the machine. |
| `setup-smoke\claude.cmd`, `code.cmd` | The stand-ins for that test: they log their calls and keep a registry in the sandbox. |

## The Claude Code plugin

| Script | What it does |
|---|---|
| `build_claude_plugin.bat` | Assembles the plugin into `dist\claude-plugin\`: the manifest (version taken from the extension's `package.json`), the skills from `plugin\`, and the MCP server with its libraries. `-SkipBuild` takes the server as it is. Try the result with `claude --plugin-dir <that folder>`. Publishes nothing. |
| `build_claude_plugin.ps1` | The script behind it. |
| `publish_claude_plugin.ps1` | Clones the plugin's repository (`csm101/delphi-debugger-profiler-for-claude`) into `dist\claude-plugin-repo\`, replaces its content with `dist\claude-plugin\` and commits "Version x.y.z". Only with `-Push` does it push: that is the moment installed plugins see the new version. Normally called by `make_release`. |

## Releasing

`make_release.bat` (the script is `make_release.ps1`) reads the version from
`install\mca-software.delphi-debugger\package.json` and never publishes by
itself. The full procedure, with the checks to make at each step, is
`docs\HOW_TO_CREATE_A_NEW_RELEASE.md`; the order is:

| Step | Command | Effect |
|---|---|---|
| 1 | `make_release.bat -DryRun -Highlights whatsnew.md` | Renders the release notes and sends nothing. |
| 2 | `make_release.bat -Highlights whatsnew.md` | Runs `build_setup_zip.bat`, assembles the Claude Code plugin and prepares its commit without pushing, creates the **draft** GitHub release with the zip and the `.vsix`. |
| 3 | `gh release edit v<version> --draft=false` | Publishes the release, after the draft has been read. |
| 4 | `make_release.bat -Verify` | Checks that the tag landed on the commit the release was built from. |
| 5 | `make_release.bat -PublishPlugin` | Pushes the plugin, then opens the Marketplace page and the folder holding the `.vsix`. |
| 6 | by hand | Upload the `.vsix` on the Marketplace page. After step 5, never before: an updated extension asks for the plugin's new version at once. |

Other flags: `-SkipBuild` reuses the zip already in `dist\`; `-PreRelease`
marks the draft as a pre-release.

## What calls what

```text
make_release
├─ build_setup_zip
│  ├─ update-install ── build_dap, build_mcp
│  ├─ build_vsix
│  ├─ build_installer
│  └─ smoke_test_setup ── setup-smoke\claude.cmd, code.cmd
├─ build_claude_plugin -SkipBuild
└─ publish_claude_plugin            (-Push only with -PublishPlugin)

install-dev
├─ build_dap, build_mcp
├─ install-dev.ps1
└─ register-mcp.ps1 -VsCode
```

Every build script calls `setpaths.bat`.
