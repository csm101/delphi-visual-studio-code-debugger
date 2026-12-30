'use strict';

/*
 * The MCP server (DelphiDebuggerMcp.exe) as distributed by the extension.
 *
 * The server serves agents OUTSIDE VS Code too (Claude Code, Claude Desktop),
 * so the extension folder - whose path carries the version and changes on
 * every update - cannot be the address they are registered with. Two things
 * happen on activation:
 *
 *   1. VS Code-hosted agents get the server through
 *      `vscode.lm.registerMcpServerDefinitionProvider` (VS Code 1.101+; the API
 *      is absent on older builds and on some editors of the family, so it is
 *      guarded). That definition points at the BUNDLED exe, so it updates with
 *      the extension and needs no mcp.json.
 *
 *   2. A STABLE copy is kept at %LOCALAPPDATA%\DelphiWin64Debugger\ - the same
 *      folder Setup.exe installs into - and refreshed when the bundled exe is
 *      newer. Windows refuses to overwrite or delete a running executable but
 *      allows RENAMING it, so the running file is renamed to the first free
 *      `.oldN` name, the new one copied under the original name, and every
 *      `*.old*` deleted where possible; whatever is still locked goes at a
 *      later activation. Silent by design: at most a line in the output
 *      channel.
 *
 * Claude Code gets the server as a PLUGIN, the same one anybody installs
 * without VS Code (delphi-debugger-profiler@mca-software: the server and the
 * skills that say how to use it), so there is one channel and not two.
 * Without being asked, once per install or update of the extension
 * (syncClaudePlugin): the plugin is installed, or updated when it is there;
 * then the `claude mcp add` registration earlier versions made on the stable
 * copy is removed, since it would list every tool twice. Nothing is removed
 * before the plugin is in place, and a registration on another executable (a
 * development build) is someone's decision and stays. The stable copy itself
 * is kept: other agents may be configured on it by hand.
 *
 * Plus the command "Delphi: Install or Update the Claude Code Plugin", which
 * does the same on request and says what happened.
 */

const path = require('path');

const SERVER_EXE = 'DelphiDebuggerMcp.exe';
// Files the server needs next to itself: the optional disassembly backend and
// its licence. Both are looked for beside the exe (McpServer.pas), so the
// stable copy must carry them too or disassembly reports UNAVAILABLE there.
// The timing runtime (DelphiProfRt64.dll, DelphiProfRt32.dll) is loaded from beside
// the exe into a program the server times by routine.
const COMPANION_FILES = ['Zydis.dll', 'Zydis-LICENSE.txt', 'DelphiProfRt64.dll', 'DelphiProfRt32.dll'];
const STABLE_DIR_NAME = 'DelphiWin64Debugger';
const SERVER_NAME = 'delphi-debugger';
// The name register-mcp.ps1 used before the rename; removed when found so two
// registrations do not point at two copies of the same server.
const LEGACY_SERVER_NAME = 'delphi-win64-debugger';
const PROVIDER_ID = 'delphi-debugger';
// The Claude Code plugin and the catalog that lists it (csm101/claude-plugins).
const PLUGIN_NAME = 'delphi-debugger-profiler';
const MARKETPLACE_NAME = 'mca-software';
const MARKETPLACE_REPO = 'csm101/claude-plugins';
const PLUGIN_ID = PLUGIN_NAME + '@' + MARKETPLACE_NAME;

function stableInstallDir(env) {
  const base = (env || process.env).LOCALAPPDATA;
  return base ? path.join(base, STABLE_DIR_NAME) : undefined;
}

function stableServerPath(env) {
  const dir = stableInstallDir(env);
  return dir ? path.join(dir, SERVER_EXE) : undefined;
}

/**
 * Whether the stable copy must be refreshed from the bundled file. Stats are
 * `{ exists, size, mtimeMs }` (or undefined for a missing file). Decided from
 * the timestamps and sizes alone, without reading either file: "newer" means
 * newer, and the copy below stamps the stable file with the bundled mtime, so
 * an unchanged bundle is a no-op at every later activation.
 */
function needsRefresh(bundled, stable) {
  if (!bundled || !bundled.exists) return false;
  if (!stable || !stable.exists) return true;
  if (bundled.size !== stable.size) return true;
  return bundled.mtimeMs > stable.mtimeMs;
}

/** `name.old1`, `name.old2`, ... - the first not taken. */
function nextFreeOldName(dir, fileName, exists) {
  for (let n = 1; ; n++) {
    const candidate = path.join(dir, fileName + '.old' + n);
    if (!exists(candidate)) return candidate;
  }
}

function statOf(fs, filePath) {
  try {
    const st = fs.statSync(filePath);
    return { exists: st.isFile(), size: st.size, mtimeMs: st.mtimeMs, mtime: st.mtime, atime: st.atime };
  } catch (e) {
    return { exists: false };
  }
}

/**
 * Refreshes the stable copy of the server and its companion files from the
 * extension folder. Returns what happened, for the log line. Never throws: a
 * refresh that cannot happen (a locked file, a missing LOCALAPPDATA) is a
 * later activation's problem, not a failed activation.
 */
function refreshStableCopy(options) {
  const fs = options.fs || require('fs');
  const bundledDir = options.bundledDir;
  const stableDir = options.stableDir;
  const outcome = { refreshed: [], renamed: [], purged: [], failed: [] };
  if (!stableDir || !bundledDir) return outcome;

  const exists = (p) => statOf(fs, p).exists;

  for (const fileName of [SERVER_EXE].concat(COMPANION_FILES)) {
    const source = path.join(bundledDir, fileName);
    const target = path.join(stableDir, fileName);
    const bundled = statOf(fs, source);
    const stable = statOf(fs, target);
    if (!needsRefresh(bundled, stable)) continue;
    try {
      fs.mkdirSync(stableDir, { recursive: true });
      if (stable.exists) {
        const parked = nextFreeOldName(stableDir, fileName, exists);
        fs.renameSync(target, parked);
        outcome.renamed.push(parked);
      }
      fs.copyFileSync(source, target);
      // Stamp the copy with the bundle's time, so "bundled newer than stable"
      // stays false until the bundle actually changes.
      try { fs.utimesSync(target, bundled.atime || new Date(), bundled.mtime || new Date()); } catch (e) { /* cosmetic */ }
      outcome.refreshed.push(target);
    } catch (error) {
      outcome.failed.push(fileName + ': ' + (error && error.message ? error.message : String(error)));
    }
  }

  // Parked files from this or any earlier refresh: delete what is no longer
  // running. A still-locked one simply stays for next time.
  let entries = [];
  try { entries = fs.readdirSync(stableDir); } catch (e) { entries = []; }
  for (const name of entries) {
    if (!/\.old\d+$/i.test(name)) continue;
    const parked = path.join(stableDir, name);
    try {
      fs.unlinkSync(parked);
      outcome.purged.push(parked);
    } catch (e) {
      // locked by a session that is still running
    }
  }
  return outcome;
}

function describeOutcome(outcome) {
  const parts = [];
  if (outcome.refreshed.length) parts.push('refreshed ' + outcome.refreshed.join(', '));
  if (outcome.purged.length) parts.push('removed ' + outcome.purged.length + ' parked file(s)');
  if (outcome.failed.length) parts.push('could not refresh ' + outcome.failed.join('; '));
  return parts.length ? 'MCP server: ' + parts.join('; ') : '';
}

/**
 * Registers the server with VS Code's own MCP registry, when the API exists.
 * Returns the disposable, or undefined when the host has no such API - which
 * is not an error: the stable copy and the Claude command still work.
 */
function registerDefinitionProvider(vscode, serverPath, version) {
  const lm = vscode && vscode.lm;
  if (!lm || typeof lm.registerMcpServerDefinitionProvider !== 'function' ||
      typeof vscode.McpStdioServerDefinition !== 'function') {
    return undefined;
  }
  return lm.registerMcpServerDefinitionProvider(PROVIDER_ID, {
    provideMcpServerDefinitions: () =>
      [new vscode.McpStdioServerDefinition('Delphi Debugger', serverPath, [], {}, version)]
  });
}

/** What installs the plugin by hand: the two commands of its README. */
function claudePluginCommandLines() {
  return [
    'claude plugin marketplace add ' + MARKETPLACE_REPO,
    'claude plugin install ' + PLUGIN_ID
  ];
}

/**
 * The result object a `claude plugin ... --json` prints as its last line, or
 * undefined when the output has none (an older CLI, a crash).
 */
function lastJsonLine(output) {
  const lines = String(output || '').split(/\r?\n/).filter((line) => line.trim().startsWith('{'));
  if (lines.length === 0) return undefined;
  try { return JSON.parse(lines[lines.length - 1]); } catch (e) { return undefined; }
}

/** Whether `claude plugin list --json` lists the plugin. */
function pluginIsListed(output) {
  const text = String(output || '');
  const start = text.indexOf('[');
  if (start < 0) return false;
  let entries;
  try { entries = JSON.parse(text.slice(start)); } catch (e) { return false; }
  return Array.isArray(entries) && entries.some((entry) => entry && entry.id === PLUGIN_ID);
}

/**
 * Makes Claude Code's plugin follow this installation, WITHOUT asking - the
 * maintainer's decision: an installed debugger is one Claude Code can use, and
 * through one channel only. Resolves with { outcome, detail, version, removed,
 * foreign }:
 *   'no-claude' - the CLI is not on PATH: nothing to do, ask again next time;
 *   'installed' - the plugin was not there; now it is;
 *   'updated'   - it was there and a newer version was fetched (`version`);
 *   'current'   - it was there and is the latest the catalog knows;
 *   'failed'    - the CLI refused (no network, no git), `detail` says why;
 *                 nothing was removed.
 * `removed` names the `claude mcp add` registrations of earlier versions that
 * were dropped (those on `serverPath`, the stable copy, and only after the
 * plugin is in place); `foreign` is the executable of a registration on
 * anything else, which is kept and lists the tools a second time.
 * `deps.hasClaude()` resolves true/false; `deps.run(commandLine)` resolves with
 * { error, stdout, stderr } and never rejects.
 */
async function syncClaudePlugin(serverPath, deps) {
  if (!(await deps.hasClaude())) return { outcome: 'no-claude' };

  const refusal = (result) => {
    const answer = lastJsonLine(result.stdout);
    if (answer ? answer.outcome === 'ok' : !result.error) return undefined;
    return ((answer && answer.message) || result.stderr || result.stdout ||
      (result.error && result.error.message) || 'the claude CLI failed').trim();
  };

  const state = { outcome: 'installed', removed: [] };
  const listed = await deps.run('claude plugin list --json');
  if (!pluginIsListed(listed.stdout)) {
    for (const line of claudePluginCommandLines()) {
      const why = refusal(await deps.run(line + ' --json'));
      if (why !== undefined) return { outcome: 'failed', detail: why };
    }
  } else {
    // A catalog that cannot be refreshed (offline) leaves the plugin as it is.
    await deps.run('claude plugin marketplace update ' + MARKETPLACE_NAME);
    const updated = await deps.run('claude plugin update ' + PLUGIN_ID + ' --json');
    const why = refusal(updated);
    if (why !== undefined) return { outcome: 'failed', detail: why };
    const answer = lastJsonLine(updated.stdout) || {};
    state.outcome = answer.updateOutcome === 'up_to_date' ? 'current' : 'updated';
    state.version = answer.newVersion;
  }

  if (serverPath) state.removed = await removeClaudeRegistrations(serverPath, deps);
  const remaining = await deps.run('claude mcp get ' + SERVER_NAME);
  if (!remaining.error) state.foreign = registeredCommandFrom(remaining.stdout);
  return state;
}

/**
 * The command: the same as syncClaudePlugin, with the outcome said in a
 * message. Reports through `deps.showInformation` / `deps.showWarning`.
 */
async function installClaudePlugin(serverPath, deps) {
  const result = await syncClaudePlugin(serverPath, deps);
  const byHand = claudePluginCommandLines().join('  then  ');
  switch (result.outcome) {
    case 'no-claude':
      deps.showInformation('The claude CLI is not on PATH, so the plugin was not installed. Install Claude Code, ' +
        'then run this command again - or in Claude Code: ' + byHand);
      return false;
    case 'failed':
      deps.showWarning('The Claude Code plugin could not be installed: ' + result.detail + ' By hand: ' + byHand);
      return false;
    default:
      deps.showInformation(describePluginSync(result) + ' Restart Claude Code to use it.');
      return true;
  }
}

/** One sentence about a sync that worked. */
function describePluginSync(result) {
  const what = {
    installed: 'The Claude Code plugin ' + PLUGIN_NAME + ' is installed: the Delphi MCP server and its skills.',
    updated: 'The Claude Code plugin ' + PLUGIN_NAME + ' is updated' + (result.version ? ' to ' + result.version : '') + '.',
    current: 'The Claude Code plugin ' + PLUGIN_NAME + ' is up to date.'
  }[result.outcome];
  const parts = [what];
  if (result.removed && result.removed.length > 0)
    parts.push('It replaces the MCP registration earlier versions made (' + result.removed.join(', ') + ').');
  if (result.foreign)
    parts.push('Claude Code\'s own "' + SERVER_NAME + '" registration points at ' + result.foreign +
      ' and is kept: its tools are listed beside the plugin\'s.');
  return parts.join(' ');
}

/**
 * The executable a `claude mcp get <name>` reports, or undefined when the
 * output names none. The CLI prints the registration as indented `Key: value`
 * lines ("  Command: C:\...\DelphiDebuggerMcp.exe", Claude Code 2.x).
 */
function registeredCommandFrom(output) {
  const match = /^\s*Command:\s*(.*?)\s*$/m.exec(String(output || ''));
  if (!match || match[1] === '') return undefined;
  return match[1].replace(/^"(.*)"$/, '$1');
}

/** The same file as Windows sees it: case-insensitive, either slash, quotes ignored. */
function samePath(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a === '' || b === '') return false;
  const norm = (p) => path.win32.normalize(p.replace(/^"(.*)"$/, '$1')).toLowerCase();
  return norm(a) === norm(b);
}

/**
 * Removes the Claude Code registrations (current and legacy name) that point
 * at `serverPath`, and only those: a registration on any other executable is
 * someone's decision. Resolves with the names removed. Used once the plugin is
 * in place, and by the uninstall hook, where nothing may be asked and nothing
 * may throw.
 */
async function removeClaudeRegistrations(serverPath, deps) {
  const removed = [];
  if (!serverPath || !(await deps.hasClaude())) return removed;
  for (const name of [SERVER_NAME, LEGACY_SERVER_NAME]) {
    const current = await deps.run('claude mcp get ' + name);
    if (current.error || !samePath(registeredCommandFrom(current.stdout), serverPath)) continue;
    const result = await deps.run('claude mcp remove ' + name + ' -s user');
    if (!result.error) removed.push(name);
  }
  return removed;
}

/**
 * The real CLI, for syncClaudePlugin / removeClaudeRegistrations. Run from the
 * home folder: `claude mcp get` also sees project-scoped servers of the
 * directory it runs in, and the extension host's directory is arbitrary. The
 * time limit is for an install, which clones two small repositories.
 */
function claudeCliDeps() {
  const childProcess = require('child_process');
  const os = require('os');
  const options = { windowsHide: true, cwd: os.homedir(), timeout: 300000 };
  return {
    hasClaude: () => new Promise((resolve) =>
      childProcess.exec('where claude', { windowsHide: true }, (error) => resolve(!error))),
    run: (commandLine) => new Promise((resolve) =>
      childProcess.exec(commandLine, options, (error, stdout, stderr) =>
        resolve({ error: error, stdout: String(stdout || ''), stderr: String(stderr || '') })))
  };
}


module.exports = {
  SERVER_EXE: SERVER_EXE,
  COMPANION_FILES: COMPANION_FILES,
  SERVER_NAME: SERVER_NAME,
  LEGACY_SERVER_NAME: LEGACY_SERVER_NAME,
  PROVIDER_ID: PROVIDER_ID,
  stableInstallDir: stableInstallDir,
  stableServerPath: stableServerPath,
  needsRefresh: needsRefresh,
  nextFreeOldName: nextFreeOldName,
  refreshStableCopy: refreshStableCopy,
  describeOutcome: describeOutcome,
  registerDefinitionProvider: registerDefinitionProvider,
  PLUGIN_NAME: PLUGIN_NAME,
  PLUGIN_ID: PLUGIN_ID,
  MARKETPLACE_NAME: MARKETPLACE_NAME,
  MARKETPLACE_REPO: MARKETPLACE_REPO,
  claudePluginCommandLines: claudePluginCommandLines,
  lastJsonLine: lastJsonLine,
  pluginIsListed: pluginIsListed,
  syncClaudePlugin: syncClaudePlugin,
  installClaudePlugin: installClaudePlugin,
  describePluginSync: describePluginSync,
  registeredCommandFrom: registeredCommandFrom,
  samePath: samePath,

  removeClaudeRegistrations: removeClaudeRegistrations,
  claudeCliDeps: claudeCliDeps
};
