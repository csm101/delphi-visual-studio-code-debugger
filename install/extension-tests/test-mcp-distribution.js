'use strict';

/*
 * Tests for mcpServer.js: the stable copy of DelphiDebuggerMcp.exe the
 * extension maintains for agents outside VS Code (rename-then-copy, because a
 * running exe cannot be overwritten but can be renamed), the guarded VS Code
 * MCP registration, and the "Install or Update the Claude Code Plugin" command.
 *
 * The refresh runs against a REAL temporary directory: the whole point is the
 * filesystem sequence, and a locked file is simulated by a rename/unlink that
 * refuses.
 *
 *   node install\extension-tests\test-mcp-distribution.js
 */

const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');

const extensionDir = path.join(__dirname, '..', 'mca-software.delphi-debugger');
const mcp = require(path.join(extensionDir, 'mcpServer.js'));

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

function scratch() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'delphi-mcp-dist-'));
  return {
    bundled: (() => { const d = path.join(dir, 'ext'); fs.mkdirSync(d); return d; })(),
    stable: path.join(dir, 'stable'),
    root: dir
  };
}

function write(dir, name, content, mtime) {
  const p = path.join(dir, name);
  fs.writeFileSync(p, content);
  if (mtime) fs.utimesSync(p, mtime, mtime);
  return p;
}

test('-- mcpServer: deciding whether to refresh', () => {});

test('no stable copy -> refresh; identical size and time -> not; newer or different size -> refresh', () => {
  const bundled = { exists: true, size: 100, mtimeMs: 2000 };
  assert.strictEqual(mcp.needsRefresh(bundled, undefined), true);
  assert.strictEqual(mcp.needsRefresh(bundled, { exists: false }), true);
  assert.strictEqual(mcp.needsRefresh(bundled, { exists: true, size: 100, mtimeMs: 2000 }), false);
  assert.strictEqual(mcp.needsRefresh(bundled, { exists: true, size: 100, mtimeMs: 3000 }), false, 'a newer stable copy (from Setup.exe) is kept');
  assert.strictEqual(mcp.needsRefresh(bundled, { exists: true, size: 100, mtimeMs: 1000 }), true);
  assert.strictEqual(mcp.needsRefresh(bundled, { exists: true, size: 101, mtimeMs: 2000 }), true);
  assert.strictEqual(mcp.needsRefresh({ exists: false }, undefined), false, 'nothing bundled, nothing to do');
});

test('the parked name is the first .oldN not taken', () => {
  const taken = new Set(['C:\\s\\x.exe.old1', 'C:\\s\\x.exe.old2']);
  assert.strictEqual(mcp.nextFreeOldName('C:\\s', 'x.exe', (p) => taken.has(p)), 'C:\\s\\x.exe.old3');
  assert.strictEqual(mcp.nextFreeOldName('C:\\s', 'y.exe', () => false), 'C:\\s\\y.exe.old1');
});

test('the stable folder is %LOCALAPPDATA%\\DelphiWin64Debugger, the one Setup.exe uses', () => {
  assert.strictEqual(mcp.stableServerPath({ LOCALAPPDATA: 'C:\\Users\\me\\AppData\\Local' }),
    'C:\\Users\\me\\AppData\\Local\\DelphiWin64Debugger\\DelphiDebuggerMcp.exe');
  assert.strictEqual(mcp.stableServerPath({}), undefined);
});

test('-- mcpServer: the refresh on disk', () => {});

test('first activation: the server and its companions are copied, and the copy carries the bundle\'s mtime', () => {
  const s = scratch();
  const old = new Date(Date.now() - 3600 * 1000);
  write(s.bundled, mcp.SERVER_EXE, 'server v2', old);
  write(s.bundled, 'Zydis.dll', 'zydis', old);
  write(s.bundled, 'Zydis-LICENSE.txt', 'mit', old);
  const outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable });
  assert.deepStrictEqual(outcome.refreshed.map((p) => path.basename(p)).sort(), ['DelphiDebuggerMcp.exe', 'Zydis-LICENSE.txt', 'Zydis.dll']);
  assert.deepStrictEqual(outcome.renamed, []);
  assert.strictEqual(fs.readFileSync(path.join(s.stable, mcp.SERVER_EXE), 'utf8'), 'server v2');
  const copied = fs.statSync(path.join(s.stable, mcp.SERVER_EXE)).mtimeMs;
  const source = fs.statSync(path.join(s.bundled, mcp.SERVER_EXE)).mtimeMs;
  assert.ok(Math.abs(copied - source) < 2000, 'mtime stamped from the bundle: ' + copied + ' vs ' + source);
  // Second activation with the same bundle: nothing happens.
  const again = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable });
  assert.deepStrictEqual(again.refreshed, []);
  fs.rmSync(s.root, { recursive: true, force: true });
});

test('a newer bundle: the running exe is renamed to .old1, the new one takes its name, the parked one is purged', () => {
  const s = scratch();
  fs.mkdirSync(s.stable);
  write(s.stable, mcp.SERVER_EXE, 'server v1', new Date(Date.now() - 7200 * 1000));
  write(s.bundled, mcp.SERVER_EXE, 'server v2', new Date(Date.now() - 60 * 1000));
  const renames = [];
  const realFs = Object.assign({}, fs, {
    renameSync: (a, b) => { renames.push(path.basename(b)); return fs.renameSync(a, b); }
  });
  const outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable, fs: realFs });
  assert.deepStrictEqual(renames, ['DelphiDebuggerMcp.exe.old1']);
  assert.strictEqual(fs.readFileSync(path.join(s.stable, mcp.SERVER_EXE), 'utf8'), 'server v2');
  assert.strictEqual(outcome.purged.length, 1, 'the parked file was not locked, so it went at once');
  assert.deepStrictEqual(fs.readdirSync(s.stable), ['DelphiDebuggerMcp.exe']);
  fs.rmSync(s.root, { recursive: true, force: true });
});

test('a locked parked file survives, and the next refresh parks under .old2 and purges what it can', () => {
  const s = scratch();
  fs.mkdirSync(s.stable);
  write(s.stable, mcp.SERVER_EXE, 'server v1', new Date(Date.now() - 7200 * 1000));
  write(s.bundled, mcp.SERVER_EXE, 'server v2', new Date(Date.now() - 3600 * 1000));
  // .old1 is "still running": its unlink refuses.
  const locked = new Set([path.join(s.stable, mcp.SERVER_EXE + '.old1')]);
  const lockingFs = Object.assign({}, fs, {
    unlinkSync: (p) => { if (locked.has(p)) throw new Error('EBUSY'); return fs.unlinkSync(p); }
  });
  let outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable, fs: lockingFs });
  assert.deepStrictEqual(outcome.purged, [], '.old1 is locked');
  assert.ok(fs.existsSync(path.join(s.stable, mcp.SERVER_EXE + '.old1')));

  // A second update while the old session still runs: .old1 is taken.
  write(s.bundled, mcp.SERVER_EXE, 'server v3', new Date(Date.now() - 60 * 1000));
  outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable, fs: lockingFs });
  assert.deepStrictEqual(outcome.renamed.map((p) => path.basename(p)), ['DelphiDebuggerMcp.exe.old2']);
  assert.deepStrictEqual(outcome.purged.map((p) => path.basename(p)), ['DelphiDebuggerMcp.exe.old2'], 'v2 was not locked');
  assert.strictEqual(fs.readFileSync(path.join(s.stable, mcp.SERVER_EXE), 'utf8'), 'server v3');

  // The old session ends; a later activation with an unchanged bundle purges .old1.
  locked.clear();
  outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable, fs: lockingFs });
  assert.deepStrictEqual(outcome.refreshed, []);
  assert.deepStrictEqual(outcome.purged.map((p) => path.basename(p)), ['DelphiDebuggerMcp.exe.old1']);
  assert.deepStrictEqual(fs.readdirSync(s.stable), ['DelphiDebuggerMcp.exe']);
  fs.rmSync(s.root, { recursive: true, force: true });
});

test('a copy that fails is reported, not thrown, and the other files still go', () => {
  const s = scratch();
  write(s.bundled, mcp.SERVER_EXE, 'server');
  write(s.bundled, 'Zydis.dll', 'zydis');
  const failingFs = Object.assign({}, fs, {
    copyFileSync: (a, b) => { if (/Zydis\.dll$/.test(b)) throw new Error('EACCES'); return fs.copyFileSync(a, b); }
  });
  const outcome = mcp.refreshStableCopy({ bundledDir: s.bundled, stableDir: s.stable, fs: failingFs });
  assert.deepStrictEqual(outcome.refreshed.map((p) => path.basename(p)), ['DelphiDebuggerMcp.exe']);
  assert.deepStrictEqual(outcome.failed, ['Zydis.dll: EACCES']);
  assert.match(mcp.describeOutcome(outcome), /refreshed .*DelphiDebuggerMcp\.exe; could not refresh Zydis\.dll: EACCES/);
  assert.strictEqual(mcp.describeOutcome({ refreshed: [], renamed: [], purged: [], failed: [] }), '', 'nothing happened, nothing logged');
  fs.rmSync(s.root, { recursive: true, force: true });
});

test('no stable dir (LOCALAPPDATA unset) -> nothing happens, nothing thrown', () => {
  const outcome = mcp.refreshStableCopy({ bundledDir: 'C:\\x', stableDir: undefined });
  assert.deepStrictEqual(outcome.refreshed, []);
});

test('-- mcpServer: VS Code registration', () => {});

test('registered through vscode.lm when the API exists, as a stdio definition on the bundled exe', () => {
  const registrations = [];
  class McpStdioServerDefinition {
    constructor(label, command, args, env, version) { Object.assign(this, { label, command, args, env, version }); }
  }
  const vscode = {
    lm: { registerMcpServerDefinitionProvider: (id, provider) => { registrations.push({ id, provider }); return { dispose() {} }; } },
    McpStdioServerDefinition: McpStdioServerDefinition
  };
  const disposable = mcp.registerDefinitionProvider(vscode, 'C:\\ext\\DelphiDebuggerMcp.exe', '0.7.0');
  assert.ok(disposable);
  assert.strictEqual(registrations[0].id, 'delphi-debugger');
  const defs = registrations[0].provider.provideMcpServerDefinitions();
  assert.strictEqual(defs.length, 1);
  assert.strictEqual(defs[0].label, 'Delphi Debugger');
  assert.strictEqual(defs[0].command, 'C:\\ext\\DelphiDebuggerMcp.exe');
  assert.deepStrictEqual(defs[0].args, []);
  assert.strictEqual(defs[0].version, '0.7.0');
});

test('an editor without vscode.lm (pre-1.101, or another editor of the family) -> undefined, no throw', () => {
  assert.strictEqual(mcp.registerDefinitionProvider({}, 'x', '1'), undefined);
  assert.strictEqual(mcp.registerDefinitionProvider({ lm: {} }, 'x', '1'), undefined);
  assert.strictEqual(mcp.registerDefinitionProvider({ lm: { registerMcpServerDefinitionProvider() {} } }, 'x', '1'), undefined,
    'the definition class is needed too');
});

test('-- mcpServer: the Claude Code plugin command', () => {});

// What the command needs of the CLI; the lifecycle is in test-claude-lifecycle.js.
function cli(options) {
  const o = options || {};
  const ran = [];
  const shown = { info: [], warn: [] };
  return {
    ran: ran,
    shown: shown,
    hasClaude: async () => o.absent !== true,
    run: async (line) => {
      ran.push(line);
      if (line === 'claude plugin list --json') return { error: null, stdout: '[]', stderr: '' };
      if (/^claude mcp get /.test(line)) return { error: new Error('exit 1'), stdout: '', stderr: 'No MCP server named' };
      if (o.refuse && line.indexOf(o.refuse) >= 0)
        return { error: new Error('exit 1'), stdout: '{"outcome":"error","message":"git is not installed."}', stderr: '' };
      return { error: null, stdout: '{"outcome":"ok"}', stderr: '' };
    },
    showInformation: (t) => shown.info.push(t),
    showWarning: (t) => shown.warn.push(t)
  };
}

test('the two commands of the plugin\'s README', () => {
  assert.deepStrictEqual(mcp.claudePluginCommandLines(), [
    'claude plugin marketplace add csm101/claude-plugins',
    'claude plugin install delphi-debugger-profiler@mca-software'
  ]);
});

test('with claude on PATH: catalog, then plugin, and success is reported', async () => {
  const claude = cli();
  assert.strictEqual(await mcp.installClaudePlugin('C:\\s\\DelphiDebuggerMcp.exe', claude), true);
  assert.deepStrictEqual(claude.ran.filter((line) => /--json$/.test(line) && !/list/.test(line)),
    mcp.claudePluginCommandLines().map((line) => line + ' --json'));
  assert.strictEqual(claude.shown.warn.length, 0);
  assert.match(claude.shown.info[0], /delphi-debugger-profiler is installed.*Restart Claude Code/);
});

test('without claude on PATH: skipped with a message that shows the commands', async () => {
  const claude = cli({ absent: true });
  assert.strictEqual(await mcp.installClaudePlugin('C:\\s\\DelphiDebuggerMcp.exe', claude), false);
  assert.strictEqual(claude.ran.length, 0);
  assert.match(claude.shown.info[0], /claude CLI is not on PATH/);
  assert.match(claude.shown.info[0], /claude plugin install delphi-debugger-profiler@mca-software/);
});

test('a refused install is reported with claude\'s own text', async () => {
  const claude = cli({ refuse: 'plugin install' });
  assert.strictEqual(await mcp.installClaudePlugin('C:\\s\\DelphiDebuggerMcp.exe', claude), false);
  assert.match(claude.shown.warn[0], /could not be installed: git is not installed\./);
});

runQueue().then(() => {
  console.log('');
  console.log(passed + ' passed, ' + failed + ' failed');
  process.exit(failed === 0 ? 0 : 1);
});
