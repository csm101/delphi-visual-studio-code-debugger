'use strict';

/*
 * Claude Code follows the extension's lifecycle through its plugin: installed
 * when the extension is installed (without asking), updated when the extension
 * is updated, and replacing the `claude mcp add` registration earlier versions
 * made on the stable copy - never one that points elsewhere, and never before
 * the plugin is in place. The uninstall hook still removes that old
 * registration and the stable copy, when no editor has the extension any more.
 *
 * The claude CLI is a fake that keeps a registry and answers `mcp get` in the
 * format Claude Code 2.x prints. The uninstall hook runs against a REAL
 * temporary profile (USERPROFILE, LOCALAPPDATA, APPDATA).
 *
 *   node install\extension-tests\test-claude-lifecycle.js
 */

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const Module = require('module');

const extensionDir = path.join(__dirname, '..', 'mca-software.delphi-debugger');
const stubPath = require.resolve(path.join(extensionDir, 'test', 'vscode-stub.js'));
const origResolve = Module._resolveFilename;
Module._resolveFilename = function (request, ...rest) {
  if (request === 'vscode') return stubPath;
  return origResolve.call(this, request, ...rest);
};

const mcp = require(path.join(extensionDir, 'mcpServer.js'));
const ext = require(path.join(extensionDir, 'extension.js'));
const hook = require(path.join(extensionDir, 'uninstall.js'));

let passed = 0;
let failed = 0;
const queue = [];
function test(name, fn) { queue.push({ name: name, fn: fn }); }
async function runQueue() {
  for (const entry of queue) {
    try {
      await entry.fn();
      passed++;
      console.log('  ok   ' + entry.name);
    } catch (error) {
      failed++;
      console.log('  FAIL ' + entry.name);
      console.log('       ' + (error && error.message));
    }
  }
}

const STABLE = 'C:\\Users\\u\\AppData\\Local\\DelphiWin64Debugger\\DelphiDebuggerMcp.exe';
const DEV_BUILD = 'C:\\src\\Win64Debugger\\MCPDebugger\\Win64\\Debug\\DelphiDebuggerMcp.exe';

// A claude CLI with a registry (name -> command) and a plugin store: the version
// installed, and the one the catalog offers (options.offered).
function fakeClaude(initial, options) {
  const o = options || {};
  const registry = Object.assign({}, initial);
  const calls = [];
  const plugin = { installed: o.plugin, offered: o.offered || '0.11.0', marketplace: false };
  const answer = (fields) => ({ error: null, stderr: '',
    stdout: 'Some progress text\n' + JSON.stringify(Object.assign({ outcome: 'ok' }, fields)) + '\n' });
  const refused = (message) => ({ error: new Error('exit 1'), stderr: '',
    stdout: JSON.stringify({ outcome: 'error', message: message }) + '\n' });
  const ok = (stdout) => ({ error: null, stdout: stdout || '', stderr: '' });
  return {
    registry: registry,
    calls: calls,
    plugin: plugin,
    hasClaude: async () => o.absent !== true,
    run: async (line) => {
      calls.push(line);
      let m = /^claude mcp get (\S+)$/.exec(line);
      if (m) {
        if (!(m[1] in registry))
          return { error: new Error('exit 1'), stdout: '', stderr: 'No MCP server named "' + m[1] + '".' };
        return ok(m[1] + ':\n  Scope: User config (available in all your projects)\n  Status: Connected\n' +
          '  Type: stdio\n  Command: ' + registry[m[1]] + '\n  Args:\n  Environment:\n');
      }
      m = /^claude mcp remove (\S+) -s user$/.exec(line);
      if (m) { delete registry[m[1]]; return ok(); }
      m = /^claude mcp add (\S+) -s user -- "(.*)"$/.exec(line);
      if (m) {
        if (o.addFails) return { error: new Error('exit 1'), stdout: '', stderr: o.addFails };
        registry[m[1]] = m[2];
        return ok();
      }
      if (line === 'claude plugin list --json')
        return ok(JSON.stringify([{ id: 'cc-plugin-verbs@builtin' }].concat(
          plugin.installed ? [{ id: 'delphi-debugger-profiler@mca-software', version: plugin.installed }] : [])));
      if (line === 'claude plugin marketplace add csm101/claude-plugins --json') {
        if (o.offline) return refused('Failed to clone: could not resolve host github.com');
        plugin.marketplace = true;
        return answer({ command: 'marketplace-add' });
      }
      if (line === 'claude plugin install delphi-debugger-profiler@mca-software --json') {
        if (!plugin.marketplace) return refused('Marketplace "mca-software" not found');
        plugin.installed = plugin.offered;
        return answer({ command: 'install', installedVersion: plugin.installed });
      }
      if (line === 'claude plugin marketplace update mca-software')
        return o.offline ? { error: new Error('exit 1'), stdout: '', stderr: 'offline' } : ok();
      if (line === 'claude plugin update delphi-debugger-profiler@mca-software --json') {
        const old = plugin.installed;
        if (!o.offline) plugin.installed = plugin.offered;
        return answer({ command: 'update', oldVersion: old, newVersion: plugin.installed,
          updateOutcome: old === plugin.installed ? 'up_to_date' : 'updated' });
      }
      return { error: new Error('unexpected command: ' + line), stdout: '', stderr: '' };
    }
  };
}

// --------------------------------------------------------------- parsing --
test('-- reading a registration', () => {});

test('the Command line of `claude mcp get` is the registered executable', () => {
  const out = 'delphi-debugger:\n  Scope: User config\n  Type: stdio\n  Command: ' + STABLE + '\n  Args:\n';
  assert.strictEqual(mcp.registeredCommandFrom(out), STABLE);
  assert.strictEqual(mcp.registeredCommandFrom('  Command: "' + STABLE + '"\r\n'), STABLE, 'quotes and CR are dropped');
  assert.strictEqual(mcp.registeredCommandFrom('No MCP server named "x".'), undefined);
  assert.strictEqual(mcp.registeredCommandFrom(''), undefined);
});

test('paths compare as Windows does: case, slashes and quotes do not matter, empty never matches', () => {
  assert.ok(mcp.samePath(STABLE, STABLE.toLowerCase().replace(/\\/g, '/')));
  assert.ok(mcp.samePath('"' + STABLE + '"', STABLE));
  assert.ok(!mcp.samePath(STABLE, DEV_BUILD));
  assert.ok(!mcp.samePath('', ''));
  assert.ok(!mcp.samePath(undefined, STABLE));
});

// ------------------------------------------------------------------ sync --
test('-- the plugin, without asking', () => {});

test('nothing there -> the catalog is added and the plugin installed', async () => {
  const claude = fakeClaude({});
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'installed');
  assert.strictEqual(claude.plugin.installed, '0.11.0');
  assert.deepStrictEqual(result.removed, []);
  assert.strictEqual(result.foreign, undefined);
});

test('the registration of an earlier version is replaced: both names, when on the stable copy', async () => {
  const claude = fakeClaude({ 'delphi-debugger': STABLE.toUpperCase(), 'delphi-win64-debugger': STABLE });
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'installed');
  assert.deepStrictEqual(result.removed, ['delphi-debugger', 'delphi-win64-debugger']);
  assert.deepStrictEqual(claude.registry, {});
  const installAt = claude.calls.findIndex((c) => /plugin install/.test(c));
  const removeAt = claude.calls.findIndex((c) => /mcp remove/.test(c));
  assert.ok(installAt >= 0 && removeAt > installAt, 'removed only after the install: ' + claude.calls.join(' | '));
});

test('a registration on a development build is kept and reported as foreign', async () => {
  const claude = fakeClaude({ 'delphi-debugger': DEV_BUILD, 'delphi-win64-debugger': DEV_BUILD });
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'installed');
  assert.strictEqual(result.foreign, DEV_BUILD);
  assert.deepStrictEqual(result.removed, []);
  assert.strictEqual(claude.registry['delphi-debugger'], DEV_BUILD);
  assert.strictEqual(claude.registry['delphi-win64-debugger'], DEV_BUILD);
  assert.match(mcp.describePluginSync(result), /is kept/);
});

test('the install fails (no network) -> failed with the CLI\'s text, and the old registration stays', async () => {
  const claude = fakeClaude({ 'delphi-debugger': STABLE }, { offline: true });
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'failed');
  assert.match(result.detail, /could not resolve host/);
  assert.strictEqual(claude.registry['delphi-debugger'], STABLE);
  assert.ok(!claude.calls.some((c) => /mcp remove/.test(c)), claude.calls.join(' | '));
});

test('already installed -> the catalog is refreshed and the plugin updated to what it offers', async () => {
  const claude = fakeClaude({}, { plugin: '0.11.0', offered: '0.12.0' });
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'updated');
  assert.strictEqual(result.version, '0.12.0');
  assert.ok(!claude.calls.some((c) => /plugin install|marketplace add/.test(c)), claude.calls.join(' | '));
  assert.match(mcp.describePluginSync(result), /updated to 0\.12\.0/);
});

test('already installed and current, or offline -> current; a leftover registration still goes', async () => {
  let claude = fakeClaude({ 'delphi-debugger': STABLE }, { plugin: '0.11.0' });
  let result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'current');
  assert.deepStrictEqual(result.removed, ['delphi-debugger']);

  claude = fakeClaude({}, { plugin: '0.11.0', offered: '0.12.0', offline: true });
  result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'current');
  assert.strictEqual(claude.plugin.installed, '0.11.0');
});

test('no claude CLI -> no-claude, and not a single command is run', async () => {
  const claude = fakeClaude({}, { absent: true });
  const result = await mcp.syncClaudePlugin(STABLE, claude);
  assert.strictEqual(result.outcome, 'no-claude');
  assert.strictEqual(claude.calls.length, 0);
});

test('the answers of the CLI: the last JSON line, the plugin among those listed', () => {
  assert.deepStrictEqual(mcp.lastJsonLine('Cloning...\r\n{"outcome":"ok","a":1}\r\n'), { outcome: 'ok', a: 1 });
  assert.strictEqual(mcp.lastJsonLine('no json here'), undefined);
  assert.ok(mcp.pluginIsListed('[{"id":"delphi-debugger-profiler@mca-software"}]'));
  assert.ok(!mcp.pluginIsListed('[{"id":"delphi-debugger-profiler@elsewhere"}]'));
  assert.ok(!mcp.pluginIsListed('error: unknown command'));
});

test('removing touches only the registrations on the stable copy', async () => {
  const claude = fakeClaude({ 'delphi-debugger': STABLE, 'delphi-win64-debugger': DEV_BUILD });
  const removed = await mcp.removeClaudeRegistrations(STABLE, claude);
  assert.deepStrictEqual(removed, ['delphi-debugger']);
  assert.deepStrictEqual(claude.registry, { 'delphi-win64-debugger': DEV_BUILD });
});

// ------------------------------------------------- once per installation --
test('-- once per installation of a copy', () => {});

function makeContext(version) {
  const store = {};
  return {
    extension: { id: 'mca-software.delphi-debugger', packageJSON: { version: version } },
    extensionPath: 'C:\\Users\\u\\.vscode\\extensions\\mca-software.delphi-debugger-' + version,
    globalState: {
      get: (k) => store[k],
      update: (k, v) => { store[k] = v; return Promise.resolve(); }
    },
    _store: store
  };
}
function makeVscode(shown) {
  return { window: { showInformationMessage: (text) => { shown.push(text); return Promise.resolve(); } } };
}
function syncOnce(ctx, claude, installedAt, extra) {
  const shown = [];
  const log = [];
  const deps = Object.assign({
    vscode: makeVscode(shown),
    installEntry: { metadata: { installedTimestamp: installedAt } },
    serverPath: STABLE,
    claude: claude
  }, extra || {});
  return ext.syncClaudeOncePerInstall(ctx, (t) => log.push(t), deps).then(() => ({ shown: shown, log: log }));
}

test('an install brings the plugin once and says so; the next start does not even ask claude', async () => {
  const ctx = makeContext('0.11.0');
  const claude = fakeClaude({});
  const first = await syncOnce(ctx, claude, 111);
  assert.strictEqual(claude.plugin.installed, '0.11.0');
  assert.strictEqual(first.shown.length, 1);
  assert.match(first.shown[0], /plugin delphi-debugger-profiler is installed.*Restart Claude Code/);
  assert.strictEqual(ctx._store[ext.CLAUDE_SYNC_KEY], '0.11.0|111');

  const before = claude.calls.length;
  await syncOnce(ctx, claude, 111);
  assert.strictEqual(claude.calls.length, before, 'no claude call on a later start of the same install');
});

test('the update from a version that registered the server: plugin in, registration out, one message', async () => {
  const ctx = makeContext('0.11.0');
  const claude = fakeClaude({ 'delphi-debugger': STABLE });
  const outcome = await syncOnce(ctx, claude, 111);
  assert.deepStrictEqual(claude.registry, {});
  assert.strictEqual(outcome.shown.length, 1);
  assert.match(outcome.shown[0], /replaces the MCP registration/);
});

test('a plugin removed by hand stays removed until the next install', async () => {
  const ctx = makeContext('0.11.0');
  const claude = fakeClaude({});
  await syncOnce(ctx, claude, 111);
  claude.plugin.installed = undefined;                 // the user
  await syncOnce(ctx, claude, 111);                    // same install, VS Code restarted
  assert.strictEqual(claude.plugin.installed, undefined);
  await syncOnce(ctx, claude, 222);                    // reinstalled: new timestamp
  assert.strictEqual(claude.plugin.installed, '0.11.0');
});

test('an update of the extension updates the plugin and says so; one already current is not announced', async () => {
  const ctx = makeContext('0.11.0');
  const claude = fakeClaude({});
  await syncOnce(ctx, claude, 111);
  claude.plugin.offered = '0.12.0';
  const ctx2 = makeContext('0.12.0');
  Object.assign(ctx2._store, ctx._store);
  const update = await syncOnce(ctx2, claude, 333);
  assert.strictEqual(claude.plugin.installed, '0.12.0');
  assert.strictEqual(update.shown.length, 1);
  assert.match(update.shown[0], /updated to 0\.12\.0/);
  assert.strictEqual(ctx2._store[ext.CLAUDE_SYNC_KEY], '0.12.0|333');

  const again = await syncOnce(ctx2, claude, 444);     // reinstalled, nothing newer
  assert.strictEqual(again.shown.length, 0);
  assert.match(again.log.join('\n'), /up to date/);
});

test('without claude, or when the install fails, nothing is stored: the next start tries again', async () => {
  let ctx = makeContext('0.11.0');
  await syncOnce(ctx, fakeClaude({}, { absent: true }), 111);
  assert.ok(!(ext.CLAUDE_SYNC_KEY in ctx._store));

  ctx = makeContext('0.11.0');
  const outcome = await syncOnce(ctx, fakeClaude({}, { offline: true }), 111);
  assert.ok(!(ext.CLAUDE_SYNC_KEY in ctx._store));
  assert.strictEqual(outcome.shown.length, 0);
  assert.match(outcome.log.join('\n'), /not installed or updated.*could not resolve host/);
});

test('a development build\'s registration is kept and said, in the log and in the message', async () => {
  const ctx = makeContext('0.11.0');
  const claude = fakeClaude({ 'delphi-debugger': DEV_BUILD });
  const outcome = await syncOnce(ctx, claude, 111);
  assert.strictEqual(claude.registry['delphi-debugger'], DEV_BUILD);
  assert.match(outcome.log.join('\n'), /points at .*Debug\\DelphiDebuggerMcp\.exe and is kept/);
});

// ------------------------------------------------------- uninstall hook --
test('-- the uninstall hook', () => {});

const profileRoots = [];
function makeProfile() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'delphi-uninstall-'));
  profileRoots.push(root);
  const env = {
    USERPROFILE: path.join(root, 'home'),
    LOCALAPPDATA: path.join(root, 'local'),
    APPDATA: path.join(root, 'roaming')
  };
  const stableDir = path.join(env.LOCALAPPDATA, 'DelphiWin64Debugger');
  fs.mkdirSync(stableDir, { recursive: true });
  ['DelphiDebuggerMcp.exe', 'Zydis.dll', 'Zydis-LICENSE.txt', 'DelphiDebuggerMcp.exe.old1']
    .forEach((name) => fs.writeFileSync(path.join(stableDir, name), 'x'));
  const ownExtensionsDir = path.join(env.USERPROFILE, '.vscode', 'extensions');
  fs.mkdirSync(ownExtensionsDir, { recursive: true });
  // VS Code already dropped the uninstalled copy from its list.
  fs.writeFileSync(path.join(ownExtensionsDir, 'extensions.json'),
    JSON.stringify([{ identifier: { id: 'someone.else' }, version: '1.0.0', relativeLocation: 'someone.else-1.0.0' }]));
  const stableExe = path.join(stableDir, 'DelphiDebuggerMcp.exe');
  return { root: root, env: env, stableDir: stableDir, stableExe: stableExe, ownExtensionsDir: ownExtensionsDir };
}
function writeMcpJson(profile, servers, raw) {
  const dir = path.join(profile.env.APPDATA, 'Code', 'User');
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, 'mcp.json');
  fs.writeFileSync(file, raw !== undefined ? raw : JSON.stringify({ servers: servers }, null, 4));
  return file;
}

test('uninstalled everywhere: Claude registration, VS Code mcp.json entry and stable copy go; nothing else', async () => {
  const p = makeProfile();
  const claude = fakeClaude({ 'delphi-debugger': p.stableExe, 'delphi-win64-debugger': DEV_BUILD });
  const mcpJson = writeMcpJson(p, {
    'delphi-debugger': { type: 'stdio', command: p.stableExe, args: [] },
    'someone-else': { type: 'stdio', command: 'C:\\other.exe', args: [] }
  });
  const log = await hook.cleanUpAfterUninstall({ env: p.env, ownExtensionsDir: p.ownExtensionsDir, claude: claude });
  assert.deepStrictEqual(claude.registry, { 'delphi-win64-debugger': DEV_BUILD }, 'only the stable-copy registration');
  assert.deepStrictEqual(Object.keys(JSON.parse(fs.readFileSync(mcpJson, 'utf8')).servers), ['someone-else']);
  assert.ok(!fs.existsSync(p.stableDir), 'the stable folder is gone: ' + log.join(' / '));
});

test('still installed in another editor (Cursor): nothing at all is touched', async () => {
  const p = makeProfile();
  const cursorDir = path.join(p.env.USERPROFILE, '.cursor', 'extensions');
  fs.mkdirSync(cursorDir, { recursive: true });
  fs.writeFileSync(path.join(cursorDir, 'extensions.json'),
    JSON.stringify([{ identifier: { id: 'MCA-Software.Delphi-Debugger' }, version: '0.7.3' }]));
  const claude = fakeClaude({ 'delphi-debugger': p.stableExe });
  const log = await hook.cleanUpAfterUninstall({ env: p.env, ownExtensionsDir: p.ownExtensionsDir, claude: claude });
  assert.strictEqual(claude.calls.length, 0);
  assert.ok(fs.existsSync(p.stableExe));
  assert.match(log[0], /Still installed in .*\.cursor/);
});

test('reinstalled before the restart (e.g. Setup.exe after a Marketplace uninstall): nothing is touched', async () => {
  const p = makeProfile();
  fs.writeFileSync(path.join(p.ownExtensionsDir, 'extensions.json'),
    JSON.stringify([{ identifier: { id: 'mca-software.delphi-debugger' }, version: '0.7.3', metadata: { source: 'vsix' } }]));
  const claude = fakeClaude({ 'delphi-debugger': p.stableExe });
  await hook.cleanUpAfterUninstall({ env: p.env, ownExtensionsDir: p.ownExtensionsDir, claude: claude });
  assert.strictEqual(claude.registry['delphi-debugger'], p.stableExe);
  assert.ok(fs.existsSync(p.stableExe));
});

test('a registration on a development build and an mcp.json with comments are left as they are', async () => {
  const p = makeProfile();
  const claude = fakeClaude({ 'delphi-debugger': DEV_BUILD });
  const raw = '{\n  // mine\n  "servers": { "delphi-debugger": { "type": "stdio", "command": "' +
    p.stableExe.replace(/\\/g, '\\\\') + '" } }\n}\n';
  const mcpJson = writeMcpJson(p, null, raw);
  await hook.cleanUpAfterUninstall({ env: p.env, ownExtensionsDir: p.ownExtensionsDir, claude: claude });
  assert.strictEqual(claude.registry['delphi-debugger'], DEV_BUILD);
  assert.strictEqual(fs.readFileSync(mcpJson, 'utf8'), raw);
});

test('a file someone else put in the stable folder survives, and so does the folder', async () => {
  const p = makeProfile();
  fs.writeFileSync(path.join(p.stableDir, 'notes.txt'), 'keep me');
  await hook.cleanUpAfterUninstall({ env: p.env, ownExtensionsDir: p.ownExtensionsDir, claude: fakeClaude({}) });
  assert.deepStrictEqual(fs.readdirSync(p.stableDir), ['notes.txt']);
});

test('the folders checked are this copy\'s own and every editor Setup.exe knows', () => {
  const dirs = hook.extensionsDirsToCheck({ USERPROFILE: 'C:\\Users\\u' }, 'D:\\portable\\extensions');
  assert.strictEqual(dirs[0], 'D:\\portable\\extensions');
  ['.vscode', '.vscode-insiders', '.cursor', '.windsurf', '.vscode-oss', '.trae']
    .forEach((profile) => assert.ok(dirs.indexOf(path.join('C:\\Users\\u', profile, 'extensions')) > 0, profile));
});

runQueue().then(() => {
  profileRoots.forEach((root) => { try { fs.rmSync(root, { recursive: true, force: true }); } catch (e) { /* TEMP */ } });
  console.log('');
  console.log(passed + ' passed, ' + failed + ' failed');
  process.exit(failed === 0 ? 0 : 1);
});
