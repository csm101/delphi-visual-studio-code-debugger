# Delphi Debugger for VS Code and AI Agents

Debug Delphi **32-bit and 64-bit** applications outside the Embarcadero IDE — a
real debugger built on the Windows Debug API, written in Delphi.

**Two front ends, one engine.** A **Debug Adapter Protocol** server makes it a
first-class debugger inside VS Code. An **MCP server** hands the same engine to
an **AI agent**: 81 tools to set breakpoints, step, read locals, evaluate
expressions, measure **code coverage** and **profile performance** (sampling, and
timing per routine or per line), so an agent can run your program and read what
it actually does instead of inferring it from the source. Neither is an
afterthought of the other; they are two clients of the same `DebuggerCore`.

> **Only want it in Claude Code, without VS Code?** Install the plugin: the MCP
> server with the skills that tell Claude how to debug, profile and measure the
> coverage of a Delphi project. In Claude Code:
>
> ```
> /plugin marketplace add csm101/claude-plugins
> /plugin install delphi-debugger-profiler@mca-software
> ```
>
> Its page is
> [delphi-debugger-profiler-for-claude](https://github.com/csm101/delphi-debugger-profiler-for-claude);
> the source is this repository. With the VS Code extension installed there is
> nothing to do: the extension installs that plugin and keeps it up to date.

### 📖 [Documentation, tutorial and feature tour → mcasoftware.dev](https://mcasoftware.dev/products/delphi-debugger/index.html)

**Start there.** It walks through installation and a first debug session, then a
**12-chapter VS Code tutorial**, the MCP / AI-agent guide and the architecture
notes — with screenshots. This page is the source tree; that one is the manual.

<img width="1348" height="927" alt="image" src="https://github.com/user-attachments/assets/edd07b7d-7fd5-41c2-8bf4-6a3e0f3e5cb6" />

> **The debugger itself is always a 64-bit process, whichever target it
> debugs.** A 32-bit application is debugged by a 64-bit adapter across the
> WOW64 boundary, so the debugger is not competing with the debuggee for a
> 32-bit address space and does not inherit the ceiling a 32-bit debugger works
> under. That matters on large projects, where the symbol data is the memory
> hog: indexing a 523 MB `.rsm` from a real single-exe build peaks at 692 MB of
> working set — comfortable at 64-bit, and not something to attempt inside a
> 2 GB user-mode address space.
>
> Only one binary is shipped. The target's PE header decides the machine model
> before the process starts; there is nothing to choose and no second adapter to
> install.

The repository contains **three programs** that share one debugger engine:

| | What it is | Where it lives |
|---|---|---|
| **Debug adapter** | A **Debug Adapter Protocol (DAP)** server. This is the debugger itself: breakpoints, stepping, call stacks, variables, expression evaluation. Any DAP client can drive it. | `VisualStudioCodeDelphiDebugger\` |
| **VS Code extension** | The client that makes it usable in the editor: the `delphi` debug type (alias `delphi-win64`), the process picker for attaching, status-bar progress, and an editor for the exception rules. | `install\mca-software.delphi-debugger\` |
| **MCP server** | The same engine exposed to an **AI agent** over the Model Context Protocol — 81 tools (`set_breakpoint`, `step_into`, `get_locals`, `evaluate_expression`, `get_call_stack`, `read_memory`, …). It lets an agent run a program, stop it, and read its actual state instead of guessing from the source. | `MCPDebugger\` |

The rest of the tree:

| | |
|---|---|
| `DebuggerCore\` | The shared engine: the Windows Debug API loop, the symbol readers (`.rsm`, TD32, `.map`, `.dcp`, JCL) and the expression evaluator. The three front ends are thin. |
| `docs\` | Format notes, architecture, plans, open questions — see [docs/README.md](docs/README.md) |
| `scripts\` | Build, install and release scripts. Run them from anywhere; each resolves the repository root itself. |
| `samples\Debugme\` | The sample program to debug, and the DLL it loads at runtime |
| `DebuggerTests\` | The DUnitX suite (~1300 tests) and its targets |
| `DevTools\` | Argv-driven probes for inspecting `.rsm` / TD32 / MAP / PE bytes |

> **You will almost certainly also want the [Delphi IDE plugin](https://github.com/csm101/EditInVsCodeDelphiPlugin).**
> It adds an *Open in VS Code* command to the Delphi IDE that generates the
> workspace and the launch configuration for the current project: output paths,
> source root, unit search paths, and the package list for a BPL project. A real
> Delphi project carries a couple of hundred search paths, and nobody wants to
> write that by hand. The debugger works without it if you write `launch.json`
> yourself, but the plugin is what makes it practical — install it first.
>
> **Or use [delphi-devkit (DDK)](https://marketplace.visualstudio.com/items?itemName=Snowcaloid.delphi-devkit)**,
> which knows the same things about a project from inside VS Code. With DDK
> installed, `launch.json` is optional: right-click a project in DDK's tree and
> choose **Debug** or **Attach Debugger**, pick the project from the debug
> dropdown, or write the two-line configuration
> `{ "type": "delphi", "request": "launch", "ddkProject": "MyApp" }` — the
> executable (or the Host Application of a package), the symbols, the sources,
> the packages and the run arguments are asked from DDK when the session
> starts. See [Launch configuration](#launch-configuration).

> ⚠️ **Compile the program you want to debug with full debug information, or
> most of this will not work.** A debugger can only show what the compiler
> emitted. In the Delphi project options, for the **Debug** configuration of the
> platform you are building (Win32 or Win64):
>
> - *Compiling* → **Optimization off**, **Debug information** on, **Local symbols** on;
> - *Linking* → **Debug information** on, **Include remote debug symbols** on
>   (this is the `.rsm`), and **Map file: Detailed**.
>
> On the command line that is `-$O- -V -VN -VR`, which is what `Debugme.cfg` in
> this repository uses. Measured on that project: those four flags alone already
> emit the `.exe` with its TD32 section, the `.map` **and** the `.rsm` — `-GD`
> (Map file: Detailed) turned out not to be required for a `.map` to appear,
> though it is what the IDE sets and it does no harm. Keep the `.map` and `.rsm`
> next to the `.exe`.
>
> To step **into the RTL and VCL** rather than over them, also enable
> *Compiling* → **Use debug .dcus**.
>
> What each one buys you:
>
> | Artefact | Without it |
> |---|---|
> | TD32 section, `.map`, or JCL data — **any one** | no source lines: no breakpoints, no stepping |
> | **`.rsm`** | breakpoints and stepping still work, but local variables, types and expression evaluation are severely limited |
> | optimizations **off** | breakpoints land on the wrong line and locals read as garbage, because the code no longer matches the source |
>
> The same applies to every **runtime package** you want to step into: a BPL
> compiled without debug information stays a black box even when the host has
> full symbols.

> **Status**: working and feature-rich. Launch and attach, breakpoints
> (line / conditional / hit-count / log-points), stepping (over/into/out)
> and set-next-statement, call stack with function names, variable
> inspection (locals, registers, globals, nested object / record /
> dynamic-array expansion) with type-aware formatting, a full Pascal
> expression evaluator for watch/hover/REPL, `setVariable` (primitives,
> strings, enums, sets, `var` parameters), data breakpoints (hardware
> watchpoints, on globals and on locals), and a configurable exception
> engine (filters + per-exception rules) are all functional. See
> [What works](#what-works) for the full list.

---

## Prerequisites

| Tool | Purpose |
|---|---|
| **Delphi 10.3 Rio or later** (`dcc64` in PATH after `rsvars.bat`) | Compiling the adapter and the debug target |
| **VS Code** | The editor the extension plugs into |
| **[Delphi IDE plugin](https://github.com/csm101/EditInVsCodeDelphiPlugin)** | Generates the workspace and launch configuration from a Delphi project. Not strictly required, but see the note above |
| **[delphi-devkit](https://marketplace.visualstudio.com/items?itemName=Snowcaloid.delphi-devkit)** (`Snowcaloid.delphi-devkit`) | The alternative to the plugin: describes a project's debug target from inside VS Code, so a configuration is one line (`ddkProject`) and Debug / Attach are on the project's context menu |
| **DelphiLSP extension** (`embarcaderotechnologies.delphilsp`) | Delphi language support in VS Code (syntax, autocomplete). A separate Embarcadero extension; this one only debugs |
| **Hex Editor extension** (`ms-vscode.hexeditor`, no longer needed) | Only if you want VS Code's own **View Binary Data** pane back — set `"delphi-win64.stockMemoryView": true` as well. Memory inspection is otherwise part of this extension: the memory icon on a Variables or Watch row opens a view that scrolls before the value, marks the bytes belonging to it and highlights what changed since the last stop, none of which the built-in pane can do |
| **JCL sources** (optional) | Only for the default JCL debug-info support; build with `JCL_DEBUG_OFF` to omit it — see [Optional: JCL debug-info support](#optional-jcl-debug-info-support) |

---

## Quick start

> **Just want to use it?** Do not build anything. Grab
> `delphi-win64-debugger-setup-*.zip` from the
> [latest release](https://github.com/csm101/delphi-visual-studio-code-debugger/releases),
> extract it anywhere and run `Setup.exe`. The debug adapter, the MCP server and
> the VS Code extension are already compiled inside it, so no Delphi toolchain
> and no build step are needed on that machine. Windows will warn that the
> executables are unsigned — see the notes in the release.
>
> The rest of this section is for working **on** the debugger from a source
> checkout.

Assumes Delphi (Athens or later) is installed and `dcc64` is on PATH after
`rsvars.bat`, plus VS Code.

This is the path for working **on** the debugger from a source checkout — it
installs the extension in development mode, where VS Code launches the adapter
straight from the compiler output, so rebuilding is enough to pick up changes
(no copy step). To install the debugger only to *use* it, or to ship it to a
machine without the sources, see the alternatives right after.

```bat
:: 1. Get the repository
git clone <repository-url> Win64Debugger
cd Win64Debugger

:: 2. Build the adapter and install the extension in DEVELOPMENT mode. It writes
::    a manifest whose "program" points directly at the build-output exe, so a
::    rebuild is reflected on the next debug session with no copy. Run once.
call scripts\install-dev.bat

:: 3. Build the bundled sample so there is something to debug. A fresh clone
::    has no .exe/.map/.rsm (they are gitignored), so build them once.
call rsvars.bat
pushd samples\Debugme
dcc64 Debugme.dpr
popd
```

Now open the project and start a session:

1. If VS Code prompts to install the recommended **DelphiLSP** extension
   (`embarcaderotechnologies.delphilsp`, from `.vscode/extensions.json`), accept.
2. Open **`DelphiDebuggerProj.code-workspace`** — open the *workspace file*, not
   the folder; it wires up DelphiLSP and the compiler settings.
3. Reload the window (`Ctrl+Shift+P` → *Developer: Reload Window*).
4. In **Run and Debug** (`Ctrl+Shift+D`) pick **"Debug Debugme (Delphi DAP)"**
   and press `F5`. You should hit the entry point and be able to step, set
   breakpoints, and inspect variables.

After a change to the adapter source, the edit/test loop is just:

1. Stop the running debug session (`Shift+F5`) — the exe is locked while it runs.
2. `call scripts\build_dap.bat`
3. `F5` — VS Code relaunches the freshly built adapter. No re-install, no copy.

To debug your **own** application instead, compile it with debug info
(`-V -VN -VR`, optimizations off) so it emits `.map` and `.rsm` next to the
`.exe`, then add a launch configuration — see
[Launch configuration](#launch-configuration).

> **Install to use, not develop** — to copy the adapter into the extensions
> folder (so it no longer depends on the checkout) run `scripts/build_installer.bat`
> then `install\Install.exe`. It is interactive: builds the adapter if needed,
> detects VS Code / VS Code Insiders, updates an existing install in place after
> confirmation. See [VS Code extension setup](#vs-code-extension-setup).

> **Ship to another machine** — to install on a machine **without** the
> repository or a Delphi toolchain, build a self-contained zip with
> `scripts/build_setup_zip.bat` and ship it — see
> [Distributable zip](#distributable-zip-no-repo-no-delphi-on-the-target).

---

## Build

### One-shot: build everything

```bat
call scripts\build_debug.bat
```

This initializes the Delphi compiler environment (`rsvars.bat`), compiles `Debugme.exe` (emitting its `.map` and `.rsm`), and compiles `VisualStudioCodeDelphiDebugger.exe`.

### Adapter only (faster iteration)

```bat
call scripts\build_dap.bat
```

### Compiler flags for the debug target

Key flags that must be active when compiling the program you want to debug:

| Flag | Purpose |
|---|---|
| `-$O-` | Disable optimizations |
| `-V -VN -VR` | Generate debug info and `.map` file |
| `-DDEBUG` | Optional conditional define |
| `-E.\Win64\Debug` | Output directory |

For `Debugme` these are set in `samples\Debugme\Debugme.cfg` (one per line, without the leading `-`).

The same flags apply to a 32-bit target built with `dcc32`, where `-$O-` is not
merely advisable: without a frame pointer, locals and parameters cannot be
resolved at all.

### Optional: JCL debug-info support

The adapter can additionally read **JCL** (JEDI Code Library) debug data — the
MAP-derived symbol table JCL stores either as a linked `JCLDEBUG` PE section or a
sidecar `.jdbg` file — as an address→location and procedure-name fallback for
modules that ship JCL data but no embedded TD32 / no `.map`. It is implemented in
`DebuggerCore\JclDebugReader.pas` and gated by the `JCL_DEBUG` conditional.

`JCL_DEBUG` is **ON by default**, which requires the JCL sources to be present.
The build configurations point at the default install location
`C:\Athens\jcl\jcl\source` (subdirectories `windows`, `common`, `include`); adjust
those paths if your JCL lives elsewhere. The affected configs are the adapter
`VisualStudioCodeDelphiDebugger\VisualStudioCodeDelphiDebugger.cfg`, the test
runner `DebuggerTests\RunTests.cfg`, and `scripts/build_mcp.bat`.

**To build without JCL** (e.g. JCL is not installed): compile with the
`JCL_DEBUG_OFF` conditional defined. This removes the `uses JclDebug` entirely, so
JCL need not be installed and the JCL search paths are ignored (they are harmless
when the define is off). Add the define to the relevant `.cfg` files, e.g.:

```text
-DJCL_DEBUG_OFF
```

into `VisualStudioCodeDelphiDebugger.cfg`, `DebuggerTests\RunTests.cfg`, and pass
`-DJCL_DEBUG_OFF` on the `dcc64` command line in `scripts/build_mcp.bat`. With the define
off, `JclDebugReader` compiles to a no-op factory (it never registers a provider);
everything else — TD32, `.map`, `.rsm`/`.dcp` symbol resolution — is unaffected.

> If you build the adapter, MCP server, or test runner from the **IDE** (msbuild
> via the `.dproj`) rather than these command-line scripts, apply the same choice
> there: add the JCL search paths (to keep it on) or the `JCL_DEBUG_OFF` define (to
> turn it off) in the project options, since an IDE build regenerates the `.cfg`
> from the `.dproj`.

### Optional: pre-build the symbol-index sidecars

The first time the debugger reads a module's `.rsm` or `.dcp`, it scans the whole
container to build a lookup index, then caches that index in a `<file>.idx`
sidecar next to it. The scan costs roughly half a second for a 45 MB package;
every later session reloads the sidecar in a few milliseconds instead.

The catch is *when* that scan happens: lazily, at a stop, on the thread the
debugger answers requests on. Stopping somewhere that first touches several
runtime packages therefore pauses the session while they are indexed.

The RTL and third-party packages never change between your builds, so their
sidecars can be built once, offline:

```bat
cmd /c "C:\Athens\GitHub\Win64Debugger\DevTools\build_all.bat"

rem the Delphi DCP corpus - a few hundred files, one pass, a few minutes
DevTools\Win64\Debug\PrebuildIdx.exe "C:\Users\Public\Documents\Embarcadero\Studio\23.0\Dcp\Win64" -j 2
```

Add `-force` when sidecars already exist but were written by an older build of
this project: a change to the index format or to the parser leaves them stale,
and a stale sidecar is ignored, so the cold scan is paid again in every session
until they are rebuilt.

This does **not** help your own packages — you recompile those constantly, which
invalidates their sidecars by design. If it is worth automating, run the tool
over your output directory as a post-build step.

Source is `DevTools\PrebuildIdx.dpr`; `DevTools\README.md` documents the full
flag list, including `-verify`, which rebuilds every sidecar and compares it by
SHA-256 against the one already on disk (useful after touching a parser).

---

## Tests

An automated integration suite lives in `DebuggerTests\`. It builds a dedicated
test target, launches the real DAP adapter against it, and asserts correctness of
breakpoints, stepping, locals, and the expression evaluator. Run the full suite
after any change to the adapter or the RSM/TD32 parsers.

```bat
:: build the target + the runner, then run everything
call DebuggerTests\build_and_run.bat
```

The scripts use `cd /d %~dp0` internally, so they can be called from any working
directory. Finer-grained entry points:

| Script | Purpose |
|---|---|
| `DebuggerTests\build_and_run.bat` | Build the test target and runner, then run the suite |
| `DebuggerTests\build_target.bat` | Build only the debuggee (`TestTarget.exe`) |
| `DebuggerTests\build_runner.bat` | Build only the test runner (`RunTests.exe`) |
| `DebuggerTests\run_tests.bat` | Run the already-built tests |

Separate diagnostic tools (RSM/TD32 inspectors, PE dumpers) live in `DevTools\`;
see `DevTools\README.md`.

---

## VS Code extension setup

The extension is published on the VS Code Marketplace as
**`mca-software.delphi-debugger`** ("Delphi Debugger"). For ordinary use,
install it from there: VS Code keeps it updated, and the MCP server comes with
it (see [MCP server](#mcp-server-debugging-from-an-ai-agent)). Everything below
is for working on the debugger from a source checkout, or for a machine that
cannot reach the Marketplace (the setup zip).

The extension used to be sideloaded under the id `local.delphi-win64-debug`.
The two must not coexist — both contribute the same debug types, and VS Code
would ask which one to use at every session start — so the Marketplace version
detects the old copy on activation and offers to remove it, and `Install.exe`
uninstalls it before installing the new one.

### Recommended: the installer

After building the adapter (`scripts/build_dap.bat`), run:

```bat
call scripts\build_installer.bat
install\Install.exe
```

`Install.exe` stages the freshly built adapter next to the extension
manifest, packages the extension into a `.vsix` (or uses the one
`scripts\build_vsix.bat` produced with `vsce`, when it sits next to the
installer), detects your VS Code-family editors, uninstalls the old sideloaded
id, and installs the `.vsix` through each editor's CLI
(`code --install-extension`). Reload VS Code afterwards.

### Scripted alternative

```bat
:: build the adapter and the MCP server, stage both into install\mca-software.delphi-debugger\
call scripts\update-install.bat
:: package with vsce into dist\mca-software.delphi-debugger-<version>.vsix (needs Node)
call scripts\build_vsix.bat
code --install-extension dist\mca-software.delphi-debugger-<version>.vsix --force
```

### Manual

1. Build the adapter (`scripts/build_dap.bat`) and the MCP server
   (`scripts/build_mcp.bat`).
2. Copy both executables into `install\mca-software.delphi-debugger\`
   (`scripts/update-install.bat` does exactly this).
3. Package and install as in the scripted alternative. A plain folder copy into
   `%USERPROFILE%\.vscode\extensions\` is no longer loaded by VS Code 1.96+.
4. Reload VS Code (`Ctrl+Shift+P` → *Developer: Reload Window*).

The bundled `package.json` registers the `delphi` debug type — and
`delphi-win64`, the original name, as an alias so every existing
`launch.json` keeps working — and points at the adapter via the relative path
`./VisualStudioCodeDelphiDebugger.exe`, so no path editing is needed as long
as the executable sits beside it.

### Where the adapter executable ends up

The build, the staging step and the install each hold a copy:

| Stage | Location |
|---|---|
| Build output | `VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe` |
| Staging (gitignored, inside the repo) | `install\mca-software.delphi-debugger\VisualStudioCodeDelphiDebugger.exe` |
| Installed (what VS Code launches) | `%USERPROFILE%\.vscode\extensions\mca-software.delphi-debugger-<version>\VisualStudioCodeDelphiDebugger.exe` |

### Distributable zip (no repo, no Delphi on the target)

To install the debugger on another machine that has neither the repository nor a
Delphi toolchain, build a self-contained zip on a development machine:

```bat
call scripts\build_setup_zip.bat
```

It builds the adapter, builds the portable installer, and bundles everything into
`dist\delphi-win64-debugger-setup-v<version>.zip`:

```text
Setup.exe                                   ← portable installer / updater
mca-software.delphi-debugger\               ← the extension (manifest + adapter + MCP server)
mca-software.delphi-debugger-<version>.vsix ← the same, packaged by vsce (what Setup.exe installs)
DelphiDebuggerMcp.exe, register-mcp.ps1     ← the MCP server, and the script that gives Claude Code its plugin
INSTALL_INSTRUCTIONS.md
```

On the target machine: extract the zip anywhere and run `Setup.exe`. It detects
the local VS Code-family editors, removes the old sideloaded extension when
present, and installs the `.vsix` through the editor's CLI; **if a previous
version is already installed it updates it in place**. No build step is needed —
everything is already compiled inside the zip. This is the route for a machine
without Marketplace access, and for Claude Desktop or any agent that needs the
MCP server without VS Code.

`Setup.exe` and the Marketplace do not mix in one editor. An editor whose copy
comes from the Marketplace is left alone: installing the `.vsix` over it would
pin it, because VS Code records a `.vsix` install as pinned and never updates
it. A copy newer than the installer's is not downgraded either. To switch from
one source to the other, uninstall first in the Extensions view. When any editor
keeps its own copy, `Setup.exe` skips the MCP step too: that copy owns the stable
MCP folder and the Claude Code registration.

`Setup.exe --uninstall` is the way back. It uninstalls the extension from each
detected editor through the editor's CLI (a Marketplace copy, or an editor whose
CLI is not on PATH, is reported and kept). Only if no editor still has the
extension does it then remove the MCP server's Claude Code registration and
delete the stable MCP folder.

`Setup.exe` is the same program as `install\Install.exe`. It auto-detects its
context: with the adapter already staged beside it (the zip layout) it runs in
**portable** mode and installs the bundled files directly; inside the repository
it runs in **repository** mode and builds/stages from the build output first.

### Development install (fast iteration)

The installs above copy the adapter, which is right for distribution but
awkward while changing the adapter: every fix would need a rebuild plus a
re-copy. For development use `scripts/install-dev.bat` instead — it builds the adapter
(`scripts/build_dap.bat`) and then writes a `package.json` into the extensions folder
whose `program` points **directly** at the build-output executable (no copy).
On a fresh clone this single command is enough (no separate build step):

```bat
call scripts\install-dev.bat   :: builds + installs; run once
```

After that, the edit/test loop for the **adapter** is just:

1. Stop the running debug session in VS Code (`Shift+F5`) — the executable is locked while it runs.
2. `call scripts\build_dap.bat`
3. `F5`

No re-install, no copy: VS Code relaunches the freshly built adapter.

The **extension** is a different matter, because VS Code loads its code from the
installed folder rather than from the repository. `scripts/install-dev.bat` mirrors the
staged extension files (`extension.js`, the webview assets, the manifest) into
that folder, so after changing any of them the loop is:

1. `call scripts\install-dev.bat`
2. *Developer: Reload Window* in VS Code

A change to the extension's **version** is the one thing this cannot deliver. VS
Code registers an extension by id and version — the folder name and its own
registry both carry the version it was installed with, and only VS Code's
installer writes those. So the synced manifest deliberately keeps the registered
version and everything else in it (new commands, new launch properties) still
arrives; the script says so when the two differ. To move to a new version, run
`install\Install.exe` once, which installs the `.vsix` through VS Code and lets
it retire the previous folder itself.

Both modes use the same `mca-software.delphi-debugger-<version>` folder, so
switching is just a matter of re-running `scripts/install-dev.bat` (dev) or
`install\Install.exe` (distribution copy).

| Mode | `program` points at | After a fix |
|---|---|---|
| `Install.exe` (local distribution copy) | a copy in the extensions folder | rebuild + re-run the installer + reload |
| `scripts/build_setup_zip.bat` (ship to another PC) | a copy from the extracted zip | rebuild the zip + re-run `Setup.exe` on the target |
| `scripts/install-dev.bat` (development) | the build output directly | stop session + rebuild + `F5` |

---

## Launch configuration

The debug type is `delphi`. The original name, `delphi-win64`, is kept as an
alias with the same attributes, so a `launch.json` written for it — by hand or
by the RAD Studio plugin — needs no change.

**With delphi-devkit (DDK) installed**, a configuration is one attribute:

```json
{ "type": "delphi", "request": "launch", "name": "Debug MyApp", "ddkProject": "MyApp" }
```

`ddkProject` is a DDK project name, id, or a path to a `.dproj` / `.dpr` /
`.dpk`. When the session starts, the extension asks DDK for the project's debug
target and fills in `program` (for a package or DLL project, its Host
Application), `mapFile` / `rsmFile`, `sourceRoot`, `sourceSearchPaths`,
`modules` (the project's own `.bpl` / `.dll` with their symbols), `args`
and `delphiProjectFile`. Any of those you write yourself stays as written.
`"request": "attach"` attaches to the running executable, through the process
picker when several instances run. DDK's warnings (a stale `.rsm`, a package
not built) are shown as notifications; a project on a non-Windows platform is
refused. DDK starts exactly this configuration from its **Debug** / **Attach
Debugger** context-menu entries and from the debug dropdown, so nothing has to
be written at all. Without the DDK extension, `ddk.exe` is used when it is on
PATH or named by the `DDK_EXE` environment variable.

**Without DDK**, `.vscode/launch.json` for the project being debugged:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Debug Delphi Win64",
      "type": "delphi",
      "request": "launch",
      "program": "${workspaceFolder}/Win64/Debug/MyApp.exe",
      "mapFile": "${workspaceFolder}/Win64/Debug/MyApp.map",
      "sourceRoot": "${workspaceFolder}",
      "stopAtEntry": true
    }
  ]
}
```

| Property | Default | Description |
|---|---|---|
| `ddkProject` | *(empty)* | DDK project reference (id, name or project-file path); the rest of the configuration is filled from DDK's debug target |
| `program` | *(required unless `ddkProject` or `delphiProjectFile` names the project)* | Path to the `.exe` to debug |
| `cwd` | the debug adapter's own | Working directory of the program. A directory that does not exist is an error |
| `mapFile` | same path as `program` with `.map` extension | Delphi MAP file |
| `sourceRoot` | *(empty)* | Root directory for source file lookup |
| `stopAtEntry` | `false` | Break at the process entry point before any user code runs |
| `stepIsolationReleaseMs` | `3000` | A step freezes every other thread so only the stepped one runs, stepped-over calls included. When the stepped thread waits on a lock a frozen thread holds, the others are released at once (and the debugger output says which lock); when it waits on an object nobody owns (an event, a semaphore, I/O) they are released after this many milliseconds. `0` = never release; a negative value = never freeze |
| `stepIsolation` | `"auto"` | `"none"` never freezes other threads for a step (the RAD Studio IDE's behaviour) |

The auto-release can also be switched during a session: the **Auto-Release of
Frozen Threads** button sits next to *Toggle Raw Stack Scan* in the Call Stack
title bar (an open lock while ON, a closed lock while OFF, a crossed circle when
the session never freezes; the hint states the state) and in the Command Palette. OFF keeps every other thread frozen for the whole
step even if the stepped-over call waits on one of them, which is exactly what
you want when the contention itself is the bug; Pause breaks in. The status bar
states the behaviour selected after each toggle. The MCP tool
`set_step_isolation_release` is the same switch for an agent.
| `delphiProjectFile` | *(empty)* | The `.dpr` / `.dpk` / `.dproj` this configuration debugs. It is where per-exception rules live — see [Rules that belong to a project](#rules-that-belong-to-a-project) |
| `useGlobalExceptionRules` | `true` | Also load the shared machine-wide rules file — see [Shared rules across projects](#shared-rules-across-projects) |
| `globalExceptionRulesPath` | `%USERPROFILE%\.DelphiWinDebugger\exceptionRules.json` | Custom location for the shared rules file |

Source files are resolved by searching `sourceRoot` and one level of subdirectories. If a source file appears in multiple locations, the first match wins.

---

## Exception handling

### Filters and what is shown

The **BREAKPOINTS** view exposes four exception filters:

| Filter | Meaning |
|---|---|
| `delphi` | First-chance Delphi-raised exceptions (`$0EEDFADE`). Accepts an optional condition: a comma-separated class-name list. |
| `av` | First-chance access violations |
| `all` | Every other first-chance exception (noisy) |
| `unhandled` | Unhandled / second-chance exceptions (always on) |

When the debugger stops on an exception it reports both the **class name** and the
**message** (read from `Exception.FMessage`), e.g. `EOracleError: ORA-00942: table
or view does not exist`. VS Code shows this in the exception widget and, via the
`exceptionInfo` request, in the details panel.

### Inspecting the current exception (`$exception`)

While stopped on a Delphi exception, the live exception object is available as a
synthetic **`$exception`** pseudo-variable:

- **Variables panel** — it appears at the top of the **Locals** scope. Its value is
  `Class: Message`; click the chevron to expand it and inspect the class, `Message`,
  and any fields/properties, exactly like a normal object.
- **Watch** — add an entry `$exception` (drag the Locals row into Watch, or type it),
  then expand it. For a specific member, expand the object — e.g. open `$exception`
  and read its `Message` child.
- **Hover** — hovering `$exception` in the editor shows the same value.

- **Expressions** — `$exception` is a name the expression language understands,
  so `$exception.Message` works, and so does a **breakpoint condition** such as
  `$exception.Message = 'ORA-00942'`.

It stays available for as long as execution is inside the `except` block that
caught it — not only at the instant of the raise — so a breakpoint a few lines
into a handler still shows the exception being handled. Outside a handler it
reports that there is none, and says why, rather than showing the last
exception the debugger happened to see.

Access violations have no Delphi object until the RTL converts them, so
`$exception` is not shown for a raw hardware fault (the class/message summary
still is).

**Where the handler names the exception**, as in `on E: Exception do`, that name
is listed in **Locals** instead, for the length of the clause — including in a
program's `begin..end.` block, where the compiler does not give the alias a stack
slot at all. `$exception` and the alias are never both offered for the same
handler: one object under two names in one Locals scope reads as two variables.

> **32-bit targets.** Everything above is x64. A 32-bit binary has no `.pdata`,
> so nothing in it states where an `except` block begins and ends, and the
> debugger will not guess: inside a handler on Win32, `$exception` reports the
> limitation by name instead of showing a value it cannot justify. An `on E:`
> alias inside an ordinary procedure is unaffected on both bitnesses — there it
> is a normal local.

> **`$exception` shows `not available` in the Watch panel?** That string is
> VS Code's, not the debugger's — the adapter would answer
> `<no current exception>`. VS Code prints it when it does not evaluate the
> watch at all, which happens when **no stack frame is selected**, and it selects
> none when no frame has a source. That is common when the raise happens deep
> inside the RTL or the VCL, or inside third-party packages compiled without
> debug information: the whole visible stack reads *"not covered by symbols"*.
>
> Click a frame belonging to code you compiled — the exception object is
> frame-independent, so any selectable frame will do — and the watch populates.
> Setting the breakpoint in your own code, rather than relying on the raise site,
> avoids the situation entirely.

### Per-exception rules

The four filters are coarse. For fine-grained control write an `exceptionRules`
array to one of the rule files described under
[Which rule wins](#which-rule-wins). Each rule matches an exception on any
combination of criteria and selects an **action**. Rules are evaluated top-down,
**first match wins**; if no rule matches, the filter selection above decides.

**Match criteria** (all specified criteria must hold; omitted = wildcard):

| Field | Matches |
|---|---|
| `class` | Exact match on the **runtime** class name, or an array of names (any-of), case-insensitive. Leaf-only — does not match descendants |
| `classIs` | Matches the runtime class **or any ancestor** (Delphi `is` semantics), single name or array, case-insensitive — e.g. `"classIs": "Exception"` catches every `Exception` descendant |
| `code` | The **Win32 exception code**, or an array of codes (any-of). Hexadecimal (`"0xC0000005"`, `"$C0000005"`) or decimal (`3221225477`, or the signed form `-1073741819`), as a JSON string or number |
| `message` | Case-insensitive substring of the exception message |
| `messageRegex` | Regular expression against the message (ignore-case) |
| `unit` | Source unit where the exception was raised (`OracleData` or `OracleData.pas`). The special value `"*unknown*"` matches raises with no resolvable source |
| `line` | Exact source line where raised |
| `lineFrom` / `lineTo` | Inclusive source-line range |

> Unit/line refer to the **raise site** — the first stack frame with known source.
> For a Delphi `raise` the OS exception address is inside the RTL, so the debugger
> walks to the first user frame; for access violations it is the faulting line.

> **`code` is the only criterion that can match a native Windows exception.**
> A native exception — one raised through `RaiseException` rather than by a
> Delphi `raise` — carries no exception object, so it has no class and no
> message: the Delphi criteria (`class`, `classIs`, `message`, `messageRegex`)
> can never match it, and without `code` the only way to silence one was to turn
> off the whole `all` filter. Typical cases are `0xE06D7363` (a C++ exception
> thrown inside a C++ DLL), `0xC0000094` (integer divide by zero) and any
> customer-defined code a third-party library raises. Delphi's own raise is
> `0x0EEDFADE` and an access violation is `0xC0000005`, so `code` works for those
> too.
>
> One native code needs no rule: the thread-name announcement `0x406D1388` that
> `TThread.NameThreadForDebugging` raises is debugger protocol traffic, and the
> adapter consumes it before the rules run — it never surfaces as a stop, not
> even with the `all` filter on.

**Actions:**

| Action | Effect |
|---|---|
| `ignore` | Resume immediately — no stop, no log |
| `log` | Write `class: message` to the debug console, then resume |
| `logStack` | Like `log`, plus the formatted call stack |
| `break` | Pause the debuggee in the debugger (the default behaviour) |

**Examples:**

`MyApp.ExceptionSettings.json`, next to `MyApp.dproj` (comments shown for
explanation only — rule files are strict JSON):

```json
{
  "exceptionRules": [
    { "class": "EAbort", "action": "ignore" },

    { "messageRegex": "ORA-\\d+", "action": "logStack" },

    { "class": "EAccessViolation", "unit": "OracleData",
      "lineFrom": 2700, "lineTo": 2800, "action": "break" },

    { "unit": "*unknown*", "action": "log" },

    { "action": "break" }
  ]
}
```

Reading down: `EAbort` is control-flow noise, so never break on it; log every
Oracle error with its stack but keep running; break for access violations only
inside one method's line range; quietly log anything raised from code with no
source mapping; break on everything else.

```jsonc
// "Allow-list" style: ignore everything, break only on what you list.
"exceptionRules": [
  { "class": ["EMyDomainError", "EValidationError"], "action": "break" },
  { "action": "ignore" }
]
```

```jsonc
// classIs (inheritance): ignore EDatabaseError and every descendant.
"exceptionRules": [
  { "classIs": "EDatabaseError", "action": "ignore" }
]
```

```jsonc
// code: keep the "all first-chance" filter on while silencing native exceptions
// that are normal traffic for a third-party library. They have no class and no
// message, so only `code` can express this.
"exceptionRules": [
  { "code": "0xE06D7363", "action": "ignore" },                   // C++ exception inside a C++ DLL
  { "code": ["0xC0000094", "0xC0000095"], "action": "logStack" }  // int divide by zero / overflow
]
```

### Rules that belong to a project

A launch configuration is the wrong home for a rule that belongs to a
**package**. If you maintain one `.dpk` inside a host application that loads
dozens of them, your rules have nothing to do with which host `.exe` anyone
launches to test it — and copying them into every configuration that starts that
host is how they go stale.

So a configuration may name the Delphi project it debugs:

```jsonc
"delphiProjectFile": "${workspaceFolder}/packages/ReportEngine.dpk"
```

The RAD Studio plugin writes this line for you when it generates the launch
configuration, so there is normally nothing to maintain by hand. It may name the
`.dpr`, the `.dpk` or the `.dproj` — only the folder and the base name are used.

Two rule files next to that project are then where its rules live:

| File | Who it is for |
|---|---|
| `<Project>.ExceptionSettings.json` | the project's own rules — **commit it**, so every developer on the package gets them |
| `<Project>.ExceptionSettings.local.json` | your own overrides — **gitignore it** |

Both use the same schema and the same two shapes as the shared file below (an
object with an `exceptionRules` array, or a bare array), are strict JSON in the
same way, and are hot-reloaded on resume. A missing or malformed one is ignored.

This repository ships a worked example: `Debugme.ExceptionSettings.json` sits
next to `Debugme.dpr` and logs one of the two exceptions the sample raises
instead of breaking on it. Both **Debug Debugme** and **Attach to Debugme.exe**
in `.vscode/launch.json` reach it through their `delphiProjectFile` line, so the
same project rule applies whichever way the session starts.

**Without `delphiProjectFile` nothing project-scoped is looked for**, and only
the machine-wide file applies.

### Which rule wins

Rules are evaluated top-down across all three scopes, narrowest first, and the
**first match wins**; if nothing matches, the exception filters decide.

| # | Scope | Where |
|---|---|---|
| 1 | your own, for this project | `<Project>.ExceptionSettings.local.json` |
| 2 | the project's, shared with its team | `<Project>.ExceptionSettings.json` |
| 3 | every project on this machine | the shared file below |

> **`exceptionRules` inside `launch.json` is not read.** It used to be a scope of
> its own, which meant *Debug X* and *Attach to X* — the same project, started
> two ways — could disagree about which exceptions matter. Which rules apply and
> how the session started are unrelated, so that scope is gone rather than kept
> beside the ones that mean something. Move such a rule into the project file, or
> into the shared file if it was never about one project.

### Shared rules across projects

A machine-wide rules file lets you define a baseline once and have it apply to
every project without per-project config. By default the adapter reads:

```text
%USERPROFILE%\.DelphiWinDebugger\exceptionRules.json
```

It is a JSON object with an `exceptionRules` array (a bare array is also
accepted), using the same rule schema as above:

```json
{
  "exceptionRules": [
    { "class": "EAbort", "action": "ignore" },
    { "messageRegex": "ORA-\\d+", "action": "logStack" }
  ]
}
```

> **Strict JSON — unlike `launch.json`.** This file is read with Delphi's
> `System.JSON`, not with VS Code's JSONC parser, so a `//` comment or a trailing
> comma makes the whole file fail to parse. Comments in `launch.json` are fine
> because VS Code strips them before the adapter ever sees the config; nothing
> strips them here.

It is the **widest** scope: everything in the table under
[Which rule wins](#which-rule-wins) is consulted before it, so anything a project
does not address falls back here, and anything this file does not address falls
back to the exception filters. Control it from `launch.json`:

| Property | Default | Description |
|---|---|---|
| `useGlobalExceptionRules` | `true` | Load the shared rules file |
| `globalExceptionRulesPath` | *(the path above)* | Use a custom shared-rules file location |

A missing or malformed shared file is ignored: it never breaks debugging, but it
also fails **silently** — you simply get zero shared rules, with nothing in the
Debug Console to say so. If the shared baseline appears to have stopped applying,
suspect a parse error first, and enable `diagnosticLog` to see the reason.

Every rules FILE is **hot-reloaded** — the shared one and both project sidecars.
Edit one while stopped on a breakpoint or exception, then resume (continue /
step) and the new rules apply to subsequent exceptions, with no need to restart
the session. The adapter re-reads a file on resume only when its timestamp
changed, and logs a line to the debug console naming which one it reloaded.
Creating a file that did not exist when the session started counts as a change
too.

### Editing rules from the UI

VS Code's native exception UI offers only on/off checkboxes for the four
filters, so the extension ships a dedicated editor for the rule table:

**Command Palette (`Ctrl+Shift+P`) → `Delphi Debugger: Edit Exception Rules...`**

This is the route that always works: it is contributed unconditionally, so it is
there with no debug session, no open Delphi file and no launch configuration.

The same command also sits as a numbered-list icon in the title bar of the
**BREAKPOINTS** section of the Run and Debug view — the section's own header,
which is where its icons appear on hover, not the panel header above it — and in
the **CALL STACK** section header during a session. Breakpoints is the primary
home: VS Code removes the Call Stack section when no session is running and no
launch configuration is selected, whereas Breakpoints stays as soon as one
breakpoint exists or the workspace has been debugged once.

While stopped on an exception, `Delphi Debugger: Create a Rule for This
Exception...` also appears as a button in the floating debug toolbar, pre-filled
from the exception in front of you.

Pick which of the rule files to edit — the project's own two, or the shared one
— and the editor opens with one line per rule, numbered in evaluation order:
what it matches, and a badge for what it does. Click a line to open that rule's
form and edit it; click again to close it. A rule form is ten fields of which a
typical rule fills two, so a table of twenty rules stays a table you can read.

**Expand all** opens the lot when you would rather scroll one long form.
Anything invalid opens itself, so a problem is never reported against a card
whose contents you cannot see.

Each open card separates the **match criteria** from the **action**, and the
up/down buttons reorder rules — order is semantic, because the first match
wins. Rules are validated as you type (unknown fields, invalid actions, regular
expressions that do not compile, inverted line ranges); saving is blocked until
the table is valid.

**Save** replaces only the rule array; every other byte of the file — a header
comment, a sibling key — is left untouched, and the file keeps its shape (a bare
array stays an array). The file is left open and unsaved so the change can be
reviewed or undone before it hits disk. If the workspace is not trusted the
editor is read-only and offers **Copy JSON** instead.

Closing the tab with unsaved edits does not throw them away: VS Code gives a
webview no way to veto its own disposal, so the extension keeps the draft and
offers **Reopen With Those Changes**.

---

## MCP server: debugging from an AI agent

The same engine is exposed over the **Model Context Protocol**, so an agent can
debug a Delphi program the way a developer does — run it, stop it, and read the
real state — instead of inferring behaviour from the source.

One server, four ways to get it:

- **As a Claude Code plugin**, without VS Code: `/plugin marketplace add
  csm101/claude-plugins`, then `/plugin install
  delphi-debugger-profiler@mca-software`. The plugin is the server plus three
  skills (debugging, performance, coverage); how it updates is in
  [its README](https://github.com/csm101/delphi-debugger-profiler-for-claude).
  The two routes below install this same plugin for Claude Code, so there is
  one channel: its tools are named
  `mcp__plugin_delphi-debugger-profiler_delphi-debugger__…`.

- **From the Marketplace extension.** The extension bundles
  `DelphiDebuggerMcp.exe`. Inside VS Code it is registered with the editor's
  own MCP registry (VS Code 1.101+), so Copilot and other VS Code-hosted agents
  see it as `delphi-debugger` with no `mcp.json` edits, and it updates with the
  extension. For agents outside VS Code the extension keeps a copy at a stable
  path, `%LOCALAPPDATA%\DelphiWin64Debugger\DelphiDebuggerMcp.exe`, refreshed
  silently whenever the bundled exe is newer, at the editor's start (so an
  update reaches that copy at the next VS Code start, not at the first debug
  session). **Claude Code follows the extension without being asked**: the
  first time the extension starts after being installed, updated or
  reinstalled, when the `claude` CLI is on PATH, it installs the plugin
  (`claude plugin marketplace add`, `claude plugin install`) or, when the
  plugin is there, updates it (`claude plugin update`), and shows one notice
  when something changed. Then it removes the `claude mcp add` registration
  that versions up to 0.10 made on the stable copy, which would list every tool
  twice; never before the plugin is in place, so a machine without a network
  keeps what it had and is asked again at the next start. A registration on
  another executable (a development build) is left alone and reported, and a
  plugin you remove by hand stays removed until the next install. When the
  extension is uninstalled, VS Code runs its uninstall hook at a later restart,
  when it deletes the extension from disk (after a command-line uninstall, the
  second start): unless another VS Code-family editor still has the extension,
  the hook removes a leftover registration on the stable copy, the matching
  `mcp.json` entries and the stable folder (the log is
  `%TEMP%\delphi-debugger-uninstall.log`). The plugin stays: it works without
  the extension (`claude plugin uninstall
  delphi-debugger-profiler@mca-software` removes it). The command **Delphi:
  Install or Update the Claude Code Plugin** does the same on request; when
  the CLI is not on PATH it shows the commands to run instead.
- **From the setup zip** (`Setup.exe`): the same stable folder, and for Claude
  Code the same plugin, installed by `register-mcp.ps1 -Plugin`, which also
  removes the registration an earlier `Setup.exe` made. VS Code's user
  `mcp.json` is no longer written: the extension registers itself with VS
  Code, and an `mcp.json` entry beside it listed the server twice. The route
  for a machine without VS Code where the plugin is not wanted alone, for
  Claude Desktop (configured by hand on the stable copy), and for offline
  installs of the extension.
- **From source:**

```powershell
cmd /c scripts\build_mcp.bat
powershell -ExecutionPolicy Bypass -File scripts/register-mcp.ps1 MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe -VsCode
```

The script registers the server as `delphi-debugger` with Claude Code (via the
`claude` CLI, user scope); a registration under the earlier name
`delphi-win64-debugger` is removed. With `-VsCode` it also merges VS Code's and
VS Code Insiders' user `mcp.json` (`scripts/install-dev.bat` passes it, since
it points VS Code at the build output); without it the script only removes the
`mcp.json` entries pointing at the given exe, the duplicates earlier Setup.exe
versions wrote. It is idempotent. `-Unregister <exe>` removes only the
registrations that point at that exe; `-Unregister` alone removes the names
whatever they point at. This is the registration of a development build, the
only one still made with `claude mcp add`; with `-Plugin` (what
`install\Install.exe` passes at the end of an install) the script installs the
plugin instead.

The 81 tools cover the debugging cycle, line coverage, sampling and routine timing:

| Group | Tools |
|---|---|
| Projects | `describe_project` (what a `.dproj` builds, where, with which Delphi, which debug options it lacks), `configure_debug_build` (writes those options into the project), `build_project`, `build_wait` (MSBuild, in the background) |
| Session | `launch_project`, `attach_to_project` (from the `.dproj` alone, or a delphi-devkit project), `launch_debuggee`, `launch_from_config`, `attach_to_process`, `attach_from_config`, `list_debuggable_processes`, `detach_debugger`, `terminate_debuggee`, `stop_debugging`, `get_debug_session_status` |
| Breakpoints | `set_breakpoint`, `set_breakpoints`, `list_breakpoints`, `remove_all_breakpoints`, `set_exception_filters` |
| Exceptions | `set_exception_rules`, `get_exception_rules`, `get_exception_log` (exceptions recorded by `log` / `logStack` rules, without stopping the debuggee); every launch / attach tool also takes `exceptionRules` / `exceptionRulesFile`. An MCP session runs only under the rules the agent passes: the VS Code rule files are never read |
| Execution | `continue_and_wait`, `step_over`, `step_into`, `step_out`, `pause_execution`, `wait_until_stopped` |
| State | `get_call_stack`, `get_threads`, `get_locals`, `get_variable`, `expand_variable`, `evaluate_expression`, `get_current_source_location`, `get_exception_details`, `get_compact_debug_snapshot` |
| Memory | `read_memory`, `write_memory` |
| Output | `get_debuggee_output`, `get_debugger_output` |
| Coverage | `profile_run`, `profile_wait` (launch a program and collect until it ends; the call answers within `waitSeconds`), `profile_start`, `profile_stop`, `profile_pause`, `profile_resume`, `profile_clear`, `profile_snapshot`, `profile_status`; `coverage_reference` (the built binaries of the project under test fix the total, so code no test links counts as not run); `coverage_summary`, `coverage_uncovered`, `coverage_diff`, `profile_annotate_source`, `profile_report`; `profile_sessions`, `profile_archive`, `profile_archives`, `profile_rename_session`, `profile_delete_session`. Every launch / attach tool also takes `profile` (`{"mode":"coverage"}`), which arms the collection before the first instruction, and `appendTo` adds the run of another program to an existing session. Which lines ran, per unit, file, class or routine, kept in a database per session (`docs/MCP_SERVER.md`, "Coverage") |
| Sampling | The same lifecycle tools with `mode: "sampling"` (`intervalMs`, default 1 ms); `profile_hotspots`, `profile_flat`, `profile_tree`, `profile_callers`, `profile_callees`, `profile_threads`, and per-line samples in `profile_annotate_source`. Where the threads spend their time, per routine and per line, with CPU samples told apart from waiting (`docs/MCP_SERVER.md`, "Sampling") |
| Routine timing | The same lifecycle tools with `mode: "timing"`; `profile_timings`, and `profile_tree` / `profile_report` on a timing session. Calls, total and self time, min / max per call and exits by exception per routine and per call path, measured by a runtime the debugger loads into the program; with `level: "line"` hits, self and total time per source line too, in `profile_annotate_source` (`docs/MCP_SERVER.md`, "Routine timing") |

The launch tools stop at the program's entry point and the attach tools stop
the running program where it is: either way the first answer is a stop, with
breakpoints still to be set. One call waits for the debuggee at a time; a
second one is refused by name instead of displacing the first.

A `.dproj` is all an agent needs: neither VS Code nor a `launch.json` nor
delphi-devkit. The server has MSBuild evaluate the project (0.2 s, nothing is
compiled), so `launch_project` and `attach_to_project` start with the real
executable or host application, symbols, source paths and run arguments, and
`build_project` compiles it with the Delphi it belongs to. When several Delphi
versions are installed and nothing says which one is right, the build is
refused and the agent asks; `.delphi-debugger.json` in the repository keeps the
answer (`docs/MCP_SERVER.md`, "Delphi projects"). `launch_from_config` and
`attach_from_config` read a VS Code `launch.json` or `.code-workspace` when one
of its configurations is wanted. With delphi-devkit (DDK) installed its projects
can be named by id or name, and a path alone is launched as DDK has it set;
naming a platform or a configuration reads the `.dproj` instead.
`get_compact_debug_snapshot` returns location, stack and locals in one call,
which is usually what an agent wants after a stop and costs far fewer tokens
than three round trips.

---

## Architecture

```
VS Code                                  AI agent (Claude Code, …)
  │  DAP (JSON over stdin/stdout)          │  MCP (JSON-RPC over stdin/stdout)
  ▼                                        ▼
VisualStudioCodeDelphiDebugger.exe     DelphiDebuggerMcp.exe
  │                                        │
  └────────────────┬───────────────────────┘
                   ▼
              DebuggerCore\            ← the engine: debug loop, symbols, evaluator
                   │  Windows Debug API (CreateProcess, WaitForDebugEvent, INT3)
                   ▼
        the process being debugged
```

Two front ends, one engine. Neither owns any debugging logic of its own: they
translate a protocol into calls on the same core, so a fix to stepping or to
symbol resolution reaches both.

| Component | Description |
|---|---|
| `DebuggerCore\` | The debugger proper: Windows debug loop, symbol readers (`.rsm`, TD32, `.map`, `.dcp`, JCL), expression evaluator, exception rules |
| `VisualStudioCodeDelphiDebugger\` | DAP server: reads DAP from stdin, drives the engine |
| `MCPDebugger\` | MCP server: the same engine as 81 tools an agent can call |
| `install\mca-software.delphi-debugger\` | VS Code extension: registers the `delphi` debug type (alias `delphi-win64`), the attach picker and the exception-rules editor, and bundles the adapter and the MCP server |
| `Debugme.dpr` | A small program used as a debug target while developing the debugger |

### Key source files

| File | Responsibility |
|---|---|
| `DebuggerCore\DapProtocol.pas` | DAP framing: `Content-Length` header, JSON send/receive, logging |
| `VisualStudioCodeDelphiDebugger\DapServer.pas` | DAP request dispatcher: launch, setBreakpoints, stackTrace, next, continue… |
| `DebuggerCore\DebugTarget.pas` | `IDebugTarget` abstraction shared by the DAP layer and the evaluator |
| `DebuggerCore\WinDebuggerBase.pas` | Windows debug loop: `WaitForDebugEvent`, INT3 plant/remove, single-step, synthetic calls (also the x64 implementation of the architecture seam) |
| `DebuggerCore\WinDebuggerX86.pas` | The same debugger against a 32-bit (WOW64) target: WOW64 thread context, i386 stack walk, x86 prologue decode and call ABI |
| `DebuggerCore\TargetLayout.pas` | The debuggee's own pointer size, dynamic-array header and VMT slot offsets — the adapter's `SizeOf(Pointer)` describes the adapter |
| `DebuggerCore\TD32FileReader.pas` | Borland TD32 reader for the `.debug` PE section: source lines, symbols, types |
| `DebuggerCore\RsmFileReader.pas` | Reverse-engineered Delphi `.rsm` reader for type / local / global metadata |
| `DebuggerCore\MapFileReader.pas` | Parses Delphi `.map` files, translates RVA ↔ source line (nested-proc linkage, fallback) |
| `DebuggerCore\ExprEval.pas` | Pascal expression grammar for watch / hover / REPL and conditional breakpoints |

---

## Technology notes

### DAP protocol
JSON messages over stdin/stdout with HTTP-style `Content-Length` framing. VS Code sends requests; the adapter sends responses and events. The full spec is at <https://microsoft.github.io/debug-adapter-protocol/>.

### Windows Debug API
`CreateProcess` with `DEBUG_ONLY_THIS_PROCESS`. The adapter loops on `WaitForDebugEvent` / `ContinueDebugEvent`. Breakpoints are planted as INT3 bytes; the original byte is restored on first hit and re-planted after single-step.

### Delphi MAP files
The Delphi compiler emits a `.map` file with segment base addresses and line-number tables. The MAP format uses segment-relative offsets (not RVAs from ImageBase), so this adapter parses the `Start` section to obtain each segment's base RVA, then adds the per-line offset to get the correct RVA.

At runtime the adapter compares the debuggee's actual `ImageBase` (from `CREATE_PROCESS_DEBUG_INFO`) against the PE preferred base to compute the correct virtual address for each symbol.

---

## What works

- [x] 64-bit **and** 32-bit (WOW64) targets from the same adapter binary — the debugger class is chosen from the target's PE header (32-bit locals and parameters require a `-$O-` build; see [Known limitations](#known-limitations))
- [x] Launch (Windows Debug API, `DEBUG_ONLY_THIS_PROCESS`)
- [x] Attach to a running process (`request: attach`, requires SeDebugPrivilege; auto-elevates when possible)
- [x] Stop at entry point (`stopAtEntry: true`)
- [x] Breakpoints in source files (set from VS Code gutter)
- [x] Conditional breakpoints, hit-count breakpoints, and log-points. A condition the debugger **cannot evaluate** — a typo, a variable that is not in scope on that line — makes the breakpoint **stop** and say why, in the stop widget and in the Debug Console, exactly as the Delphi IDE does. The opposite policy (treat a failed evaluation as "condition false") is the one failure nothing reveals: the breakpoint silently never fires and you conclude the code path is dead
- [x] Step over (`F10`), step into (`F11`), step out (`Shift+F11`)
- [x] Continue (`F5`), pause (injected `DebugBreakProcess`)
- [x] Set next statement (DAP `gotoTargets` / `goto`)
- [x] **Data breakpoints (hardware watchpoints)** — "Break on Value Change" / "Break on Value Access" in the Variables context menu, on a global, a unit variable or a **local**. The stop names the thread that wrote the cell and shows `old -> new`. Four hardware slots exist, so the fifth request is refused by name rather than dropped; there is no read-only watchpoint on x86/x64, so only `write` and `readWrite` are offered. A watchpoint on a local is withdrawn — and said so in the Debug Console — the moment the frame that owned it exits, instead of quietly watching reused stack
- [x] Current source line highlighted in editor
- [x] Multi-module debugging: DLLs and runtime-loaded BPLs (lazy per-module symbol loading)
- [x] All threads enumerated (with names); the whole process stops together (`allThreadsStopped`)
- [x] Update notice: a copy installed from the setup zip checks GitHub once a day for a newer release and shows a link, since VS Code never updates a `.vsix` install; a Marketplace install is updated by VS Code and never asks (`delphi-win64.checkForUpdates` turns it off; it downloads nothing and sends nothing)
- [x] The debugger's own diagnostics go to a **Delphi Debugger** channel in the Output panel, leaving the Debug Console to the debuggee
- [x] A **console program**'s stdout and stderr appear in the Debug Console (over MCP, in `get_debuggee_output`). Its stdin reads as empty: there is no way to type into it
- [x] Per-thread inspection: selecting any thread shows that thread's own call stack, and its frames' locals/watches are inspectable (read-only)
- [x] RVA/address resolution from Delphi `.map` files (segment-relative offsets handled correctly)
- [x] ASLR: actual ImageBase vs. preferred base handled at runtime
- [x] Call stack with function names (frame unwinding beyond the current frame)
- [x] **Raw stack scan** — when the unwinder cannot get through code built without debug information or without frame pointers, an opt-in sweep of the thread's stack finds your own routines underneath it, resolved against every loaded module and marked `[raw]` / `[raw?]` so they are never mistaken for callers. Toggled live from the **Call Stack** title bar
- [x] Local variable inspection from reverse-engineered Delphi `.rsm` files
- [x] Parent-procedure locals visible from inside nested procedures
- [x] Anonymous-method parameters and closure-captured variables inspectable (the captured `$ActRec` fields expand like a normal object)
- [x] Locals declared in the program's main `begin..end` block
- [x] Global variable inspection (with decoded `typeId`)
- [x] Registers scope in the Variables panel
- [x] Type-aware value formatting (integers, floats, `TDateTime`, chars, strings, Variants, C-string pointers, dynamic arrays in `[...]` notation)
- [x] Object / record / dynamic-array expansion in the Variables tree (all fields, all ancestor classes, nested)
- [x] Generic collection inspection: `TList<T>` and `TDictionary<...>` expand and enumerate their elements
- [x] Hover data tips in the editor (`evaluateForHovers`)
- [x] Full Pascal expression evaluator, with **Delphi's own operator precedence** — `and` binds with `*`, `or`/`xor` with `+`, both tighter than any comparison, so `Flags and MASK = 0` pasted out of your source means there what it means here (and `(a > 1) and (b < 2)` needs its parentheses, exactly as in Delphi). Qualified identifiers, arithmetic / comparison / boolean / set ops, string concat, indexing, type casts, `is` / `as`, enum / set literals, character literals (`#13#10`), exponent floats (`1.5e-3`), method and property calls (executed in the debuggee, raises aborted cleanly)
- [x] String comparison compares **characters**, not heap pointers, across `string` / `AnsiString` / `WideString` / `ShortString` and against a `Char`: `S = 'abc'` and `S1 = S2` answer what the debuggee's own code would. Comparing a string with something that is not text is refused with a reason rather than silently compared as a number
- [x] Intrinsics: `Length` `SizeOf` `Ord` `Low` `High` `Assigned` `Pred` `Succ` `Abs` `Chr` `Trunc` `Round` `Int` `Frac` `Copy` `Pos` `UpperCase` `LowerCase`. A Delphi intrinsic that is *not* implemented (`Inc`, `Format`, `SetLength`, …) is refused **by name with the reason** — it is compiler magic with no callable symbol in the binary — instead of coming back as "not found", which reads like an accusation about your variable
- [x] `setVariable` for primitives, floats, dates, chars, sized integer writes
- [x] `setVariable` for enums (by name / ordinal) and sets (by bitmask) at the correct storage width
- [x] `setVariable` for strings via in-process `@UStrAsg` / `@LStrAsg` (no refcount leak)
- [x] `setVariable` writes through the pointer for `var` parameters
- [x] Read and write raw debuggee process memory (MCP `read_memory` / `write_memory`)
- [x] Disassembly View: "Open Disassembly View" from the Call Stack, real x86/x64 decode (Zydis) with symbolication, undecodable bytes shown honestly as `db XX` rather than guessed. Instructions before the current position are shown only when provably correct (a known boundary decodes forward to land exactly there); otherwise they are clearly marked unavailable rather than guessed
- [x] Breakpoints at a raw address, not only a source line — set from the Disassembly View gutter or via MCP; survive a runtime package unloading and reloading (module + relative address, not a bare pointer)
- [x] Instruction-granularity stepping (`next`/`stepIn`/`stepOut` at the instruction level from the Disassembly View, MCP `step_over`/`step_into`/`step_out` with `granularity: "instruction"`), and register / memory read-write (`readMemory`/`writeMemory`/`memoryReference` on DAP, `get_registers`/`set_register`/`read_memory`/`write_memory` on MCP)
- [x] A stop with no source (OS code, a module with no debug info, an address a loaded module's debug info does not cover) opens a real document instead of going silent: the address, module and reason; the disassembly around the stop with the current instruction marked; and the source file + line per instruction where the line table has one, even when the file itself is not on disk
- [x] First-chance exception break (continue past handled exceptions)
- [x] Exception class name and message shown on stop (`exceptionInfo` details panel)
- [x] `$exception` pseudo-variable: live exception object inspectable in Locals and Watch
- [x] Exception filter UI (`delphi` / `av` / `all` / `unhandled`, with per-class condition)
- [x] Per-exception rule engine: match on class / message / regex / unit / line / native code, act with ignore / log / logStack / break, scoped to a Delphi project or to the machine
- [x] Shared machine-wide exception rules (`%USERPROFILE%\.DelphiWinDebugger\exceptionRules.json`) applied across projects
- [x] Accurate breakpoint verification state reported back to VS Code, in **both** directions: the gutter marker goes solid when the owning package loads and back to grey — with a Debug Console line — when it unloads, instead of staying solid over a breakpoint that is no longer armed
- [x] Delphi RTL/VCL source resolution via `sourceSearchPaths` and the `BDS` env var

## Roadmap / not yet implemented

Debugger features:

- [ ] Child process tracking (currently `DEBUG_ONLY_THIS_PROCESS` only)
- [ ] On a 32-bit target: locals in optimised (`-$O+`) builds

Variable / type system:

- [ ] Broader generic *type* coverage beyond the common collection classes
- [ ] Pretty-printing for more RTL types beyond what's already handled

Project / packaging:

- [ ] Make a `.map`-free build the documented default (the `.map` is already optional at load time and a PE import-table reader exists; this is about dropping the dependency end to end)
- [ ] Publish the VS Code extension to the marketplace instead of the local install

---

## Known limitations

- **Type information comes from `.rsm` + TD32, not `.map`**: Delphi `.map` files
  carry only line numbers and symbol addresses. Full variable/type inspection
  is driven by the reverse-engineered `.rsm` file and the TD32 `.debug` PE
  section, so a target must be compiled with `-V -VN -VR` to emit them. Without
  the `.rsm`, breakpoints and stepping still work but variable inspection is
  limited.
- **Single process**: only `DEBUG_ONLY_THIS_PROCESS` is used. Child processes launched by the debuggee are not tracked.
- **Whole-process stops**: the process stops as a unit — there is no "freeze one thread and let the others run". Stepping does target the thread you selected (the others are suspended for the duration of the step), and any thread's call stack and variables can be inspected.
- **32-bit targets need an unoptimised build for variables**: a WOW64 target is
  debugged by the same 64-bit adapter, and run control (breakpoints, stepping,
  call stacks) works either way. Locals and parameters, however, are read from
  frame-pointer-relative offsets, and `dcc32 -$O+` omits the frame pointer
  routinely — so compile a 32-bit debug target with `-$O-`. Expressions that
  call a method or property getter in a 32-bit debuggee pass and return every
  float type (`Single`, `Double`, `Real`, `Extended`, `TDateTime`, `Currency`)
  and `Int64` correctly.
- **Argument types come from the expression, not the callee**: the debug info
  does not expose a routine's declared parameter types, so an expression like
  `Foo(0.25)` passes a `Double` even when `Foo` takes a `Single`. This applies
  on both architectures, not just 32-bit.

---

## Diagnostic logging

The adapter can write a timestamped log to `%TEMP%\dap_adapter.log`. It is
**off by default**; enable it per session with `"diagnosticLog": true` in the
launch configuration (or the `DAP_LOG=1` environment variable). The log is
verbose — every DAP request/response and debug event — so use it only when
diagnosing adapter behavior.

---

## License

MIT — see [LICENSE](LICENSE).

The debugger depends on, but does not redistribute, third-party components:

- **JEDI Code Library (JCL)** — used to read `JCLDEBUG` / `.jdbg` line
  information. Mozilla Public License 1.1 / GPL. Set `JCL_ROOT` (see
  `scripts/setpaths.bat`) to point at your own checkout.
- **DUnitX** — the integration test suite only. Apache License 2.0. Set
  `DUNITX_ROOT`.
- **Embarcadero Delphi RTL/VCL** — required to build; covered by your own
  Delphi licence.

The `.rsm` and TD32 format notes in this repository are the result of
independent analysis of files produced by the Delphi compiler on the author's
own machine.
