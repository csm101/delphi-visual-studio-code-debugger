# How to create a new release

Everything is driven by `scripts/make_release.bat`. It builds the distributable zip
and the Marketplace VSIX, renders the release notes from a template and creates
a **draft** release on GitHub with both attached. It never publishes: the last
step is always a human reading the draft — and, for the Marketplace, a human
uploading the VSIX.

---

## Before you start

You need:

- the Delphi toolchain on PATH (`rsvars.bat`, `dcc64`) — the release is built
  from source, not from whatever is lying in `dist\`;
- Node.js on PATH: the VSIX is packaged with `npx @vscode/vsce package`, the
  Marketplace's own tool, so the file uploaded there and the one inside the zip
  are the same artefact. No publisher token is needed anywhere;
- the GitHub CLI, authenticated: `gh auth login`. The script checks this before
  building, so an expired login costs you a message rather than a wasted build;
- push rights on `csm101/delphi-visual-studio-code-debugger`.

Nothing else. The script refuses to start rather than half-produce a release.

---

## 1. Decide the version

The version lives in **one** place:

```
install\mca-software.delphi-debugger\package.json  ->  "version": "0.2.3"
```

Bump it there and nowhere else. The script reads it from that file, so the tag,
the zip name and the manifest VS Code registers cannot disagree — a release
whose tag says one thing and whose payload says another is very hard to support
afterwards.

Which digit to move:

| Change | Bump |
|---|---|
| Bug fixes, documentation, internal work | patch — `0.2.3` -> `0.2.4` |
| New capability, new launch property, new MCP tool | minor — `0.2.3` -> `0.3.0` |
| A launch configuration that used to work no longer does | major |

There is no way to override the version on the command line. That is deliberate.

---

## 2. Make sure the thing works

The release is a binary other people run, so this is not the moment to skip the
suite:

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\DebuggerTests\build_and_run.bat"
cmd /c "C:\Athens\GitHub\Win64Debugger\install\extension-tests\run.bat"
```

A healthy full run is around 400 seconds and ends with `Tests Failed : 0`. Only
one suite may run at a time on a machine.

Then compare the build with the releases before it. The suite knows only the
expressions somebody thought of; the comparison asks the same few thousand of every
version and lists what an older one answered right and this one does not. Not
beside a running suite: both load the machine.

Unpack each older release into a folder of its own (`DelphiDebuggerMcp.exe` with the
extension folder beside it, as in the release's archive), then:

```powershell
DevTools\Win64\Debug\ExprDiffProbe.exe C:\Temp\compare -table C:\Temp\compare.txt `
  0.10.1=C:\Temp\v0.10.1\DelphiDebuggerMcp.exe `
  0.10.2=C:\Temp\v0.10.2\DelphiDebuggerMcp.exe `
  tree=MCPDebugger\Win64\Debug\DelphiDebuggerMcp.exe,VisualStudioCodeDelphiDebugger\Win64\Debug\VisualStudioCodeDelphiDebugger.exe
```

About a minute and a half. The version to be released comes last, built by
`scripts\build_mcp.bat` and `scripts\build_dap.bat`; the programs are those the suite
built. Exit code 0 is the condition for going on: a line under REGRESSIONS or WRONG
VALUES is either fixed or, when the refusal is meant, given its reason in the case
file (`! builds: reason`). See `DevTools\README.md`, ExprDiffProbe.

---

## 3. Commit and push

```powershell
git add -A
git commit -m "..."
git push
```

The release is tagged at the exact commit HEAD is on. If the remote does not
have that commit there is nothing for the tag to point at, so the script now
REFUSES rather than warning. Commits behind HEAD being unpushed is still only a
warning: that one is a judgement call, HEAD is not.

---

## 4. Write the "What's new"

Everything in the notes except this section is boilerplate and comes from
`install\RELEASE_NOTES_TEMPLATE.md`. Write only what changed, in a file:

```markdown
## What's new

- Attach: the process picker now shows each instance's main window caption
  and start time, so two copies of one application can be told apart.
- Fixed: the debug toolbar menu id was misspelled (`debug/toolbar` instead of
  `debug/toolBar`), so the "create a rule" button had never appeared.
```

Write it for someone who has not read the commits. "Fixed a bug in the picker"
tells a user nothing; naming the symptom they saw tells them whether to upgrade.

Keep the file wherever you like — it is an input, not part of the repository.

---

## 5. Build the draft

Dry run first. It renders the notes, prints the numbers and sends nothing:

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\scripts\make_release.bat -DryRun -Highlights whatsnew.md"
```

Read the output. Then, for real:

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\scripts\make_release.bat -Highlights whatsnew.md"
```

What happens, in order:

1. checks `gh` is installed and authenticated;
2. reads the version from the extension manifest;
3. refuses if a release or draft with that tag already exists;
4. warns about unpushed commits, and REFUSES if HEAD itself is not on the
   upstream branch — the tag is created at that exact commit;
5. runs `scripts/build_setup_zip.bat` — which rebuilds the adapter, the MCP server, the
   installer, stages the extension (including `Zydis.dll`, the optional
   disassembly backend, and its MIT licence text — a missing
   `ThirdParty\Zydis\bin\x64\Zydis.dll` at build time is a printed warning,
   not a failed build, since disassembly degrades to unavailable without it
   rather than blocking anything else), and packages
   `dist\mca-software.delphi-debugger-<version>.vsix` with `vsce`
   (`scripts/build_vsix.bat`); the VSIX is also bundled inside the zip, where
   `Setup.exe` installs it in preference to packaging the folder itself.
   Before zipping it runs `Setup.exe` from a copy of the staged layout in a
   sandbox (`scripts/smoke_test_setup.bat`: per-user folders under `%TEMP%`,
   stand-in `claude` and `code` CLIs from `scripts\setup-smoke\` that log their
   calls and keep a registry in the sandbox) and builds no zip unless all three
   runs pass: the install runs in portable mode, gives Claude Code
   the plugin and removes the registration an earlier `Setup.exe`
   made; `Setup.exe --uninstall` removes the plugin and the stable folder; and
   an editor holding the Marketplace
   copy is left alone, with no `.vsix` installed over it and the MCP step
   skipped;
6. computes the zip's SHA-256;
7. renders the template, substituting the version, the hash, the MCP tool count
   (the `MakeTool('…')` entries of `MCPDebugger\*ToolSchemas.pas`) and your "What's new";
8. refuses to continue if any `{{PLACEHOLDER}}` survived;
9. assembles the Claude Code plugin from the server just built
   (`build_claude_plugin.ps1`: `dist\claude-plugin\`, same version as the
   extension) and commits it in a clone of the plugin's repository,
   `dist\claude-plugin-repo\`, **without pushing**;
10. creates the **draft** release and uploads the zip and the VSIX.

Options:

| Flag | Effect |
|---|---|
| `-DryRun` | Render and report only. Nothing is sent to GitHub |
| `-SkipBuild` | Reuse the zip already in `dist\`. For a second attempt after a notes-only fix |
| `-Highlights <file>` | The "What's new" text. Omitting it produces a release with no such section, and the script says so |
| `-PreRelease` | Mark the draft as a pre-release: listed as such on GitHub, never "Latest", not announced by the extension's update check. For a release that changes something structural and deserves a prudence flag |
| `-Verify` | Run AFTER publishing. Checks the tag landed on the commit the release was built from. Does nothing else |
| `-PublishPlugin` | Run after `-Verify`. Pushes the Claude Code plugin, then opens the Marketplace page and the folder holding the VSIX (step 8) |

---

## 6. Read the draft, then publish

The draft is visible only to people with write access. Open it from the
**Releases** tab and check:

- the "What's new" reads like something written for a user;
- the version in the title matches the zip name;
- the zip is attached and its size is plausible (about 4.5-5 MB, including
  `Zydis.dll` staged twice — once inside the extension folder, once next to
  `Setup.exe` for the MCP server install).

Then publish:

```powershell
gh release edit v0.2.4 --draft=false
```

or press **Publish release** on the page. The tag is created at that moment —
which is why the draft's URL contains `untagged-...` and changes every time you
edit it. Do not paste that URL anywhere; after publishing the address is
`/releases/tag/v0.2.4` and stable.

---

## 7. Check where the tag landed

**This is the step that did not exist, and its absence let one mistake ship four
times.**

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\scripts\make_release.bat -Verify"
```

The tag does not exist until you publish: GitHub creates it then, from the
release's target. So this is the first moment it can be checked at all, and it
must be checked here rather than assumed at step 5.

It prints the target recorded on the release and the commit the tag actually
points at, and fails if they differ — or if the target is a BRANCH NAME rather
than a commit, which is how the two drift apart. Between 0.5.0 and 0.6.2 the
script passed `--target main` while releases were being built from another
branch; every draft, every zip and every set of notes was correct, and all four
tags landed on the same eleven-day-old commit. `gh release view` showed nothing
wrong, because it does not compare those two things. Nothing did.

---

## 8. Publish the Claude Code plugin, then upload the VSIX to the Marketplace

**The plugin first.** Claude Code gets the MCP server as a plugin
(`delphi-debugger-profiler`, repository
`csm101/delphi-debugger-profiler-for-claude`, listed by the catalog
`csm101/claude-plugins`), and the extension installs and updates that plugin by
itself: the first start after an update runs `claude plugin update`. An
extension that reaches the Marketplace before the plugin's new version exists
finds nothing to update, and does not ask again until its next update. So:

```powershell
cmd /c "C:\Athens\GitHub\Win64Debugger\scripts\make_release.bat -PublishPlugin"
```

It refuses while the release is a draft or when `dist\claude-plugin` holds
another version, pushes the commit prepared at step 5 (one commit, "Version
x.y.z", on the plugin repository's `main`), and opens the Marketplace page. A
plugin installation sees the new version because `version` in its
`plugin.json` changed; the catalog repository does not change with a release.

The Marketplace is a separate publication and it is **manual**: no publisher
token is stored anywhere, and the script does not talk to the Marketplace. On
<https://marketplace.visualstudio.com/manage> (publisher `mca-software`), open
the **Delphi Debugger** extension's menu, choose **Update**, and upload
`dist\mca-software.delphi-debugger-<version>.vsix` — the very file attached to
the GitHub release. `-PublishPlugin` opens both the page and the folder at the
end so this is not forgotten. Verification takes a few minutes; the version then shows
on <https://marketplace.visualstudio.com/items?itemName=mca-software.delphi-debugger>.

**The first time there is no extension to update.** Until a version has been
published, the publisher page lists nothing and **Update** does not exist:
choose **+ New extension** → **Visual Studio Code** and upload the same file.
The extension id comes from the VSIX (`publisher` + `name` in the manifest), so
it must match the publisher you are logged in as. Check first with
`npx @vscode/vsce show mca-software.delphi-debugger`: "not found" means this is
the first publication.

The listing page shows the README packaged INSIDE the VSIX
(`install\mca-software.delphi-debugger\README.md`), not the repository's. A
README fix reaches the Marketplace only with a new version, since a version
cannot be uploaded twice.

Do this after the GitHub release is published, not before: the extension's own
update check points users at the GitHub release, and a Marketplace version with
no matching release page is a dead link.

---

## 9. Check what a stranger sees

```powershell
gh release view v0.2.4
```

Better, download the zip from the release page into an empty folder and run
`Setup.exe` there. That is the only way to test what you actually shipped rather
than what is on your build machine.

---

## If something is wrong after publishing

A published release can be pulled back:

```powershell
gh release edit v0.2.4 --draft=true      # hide it again
gh release delete v0.2.4 --yes           # remove it entirely
git push --delete origin v0.2.4          # and its tag
```

Anyone who already downloaded the zip still has it, so for a serious defect
prefer releasing a fixed version over quietly deleting the broken one.

---

## Notes

- **The executables are not signed.** Users will see SmartScreen's "Windows
  protected your PC". The release notes say so and point at building from
  source; do not remove that paragraph to make the release look tidier.
- `dist\` is gitignored. The zip and the rendered notes are build output; the
  release page is where they live, not the repository.
- Changing the boilerplate for every future release means editing
  `install\RELEASE_NOTES_TEMPLATE.md`. Its placeholders are `{{VERSION}}`,
  `{{SHA256}}`, `{{MCP_TOOL_COUNT}}` and `{{HIGHLIGHTS}}`; adding a new one
  requires teaching `scripts/make_release.ps1` to substitute it, or the guard in step 8
  will stop the release.
