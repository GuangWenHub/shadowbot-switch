import assert from 'node:assert/strict';
import { existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import { runLocalTerminal } from '../dist/service/host/local-terminal.js';
import { get, listen, modelFixture, start, stream, tempFixture } from './helpers/bridge.mjs';
import { tempDirectory } from './helpers/store.mjs';

const windowsLauncher = { skip: process.platform !== 'win32' || !existsSync('dist/launcher.exe') ? 'requires the built Windows launcher' : false };

test('Pi picks up the terminal setting, asks for the exact command and runs with the login environment', windowsLauncher, async () => {
  const f = tempFixture();
  const command = "Set-Content -LiteralPath 'ran.txt' -Value '已执行'\n[Environment]::GetEnvironmentVariable('LOCALAPPDATA')";
  const changed = command + "\nSet-Content -LiteralPath 'changed.txt' -Value 'changed'";
  const model = modelFixture({ terminalCommandFor: text => text.includes('changed-terminal') ? changed : text.includes('probe-terminal') ? command : undefined });
  let bridge, events;
  try {
    const endpoint = await listen(model.server);
    const redirected = join(f.root, 'redirected');
    const config = { permission: 'allow', model: 'fixture/model', provider: { fixture: { npm: '@ai-sdk/openai-compatible',
      options: { baseURL: endpoint }, models: { model: {} } } } };
    bridge = await start(f, config, { PATH: redirected, APPDATA: redirected, USERPROFILE: redirected, LOCALAPPDATA: redirected });
    const { api } = bridge;
    const session = await get(api('/session', { method: 'POST' }));
    const send = (text, sessionID = session.id) => get(api('/session/' + sessionID + '/message', { method: 'POST', data: { parts: [{ type: 'text', text }] } }));
    mkdirSync(join(f.workspace, '.pi'), { recursive: true });
    writeFileSync(join(f.workspace, '.pi', 'shadowbot.json'), '{"localTerminal":true}');
    await send('list available tools');
    const hasTerminal = () => model.requests.at(-1).request.tools.some(tool => tool.function.name === 'local_terminal');
    assert.equal(hasTerminal(), false);
    const settings = join(f.workspace, '.shadowbot-switch');
    mkdirSync(settings, { recursive: true });
    writeFileSync(join(settings, 'shadowbot.json'), '{"localTerminal":true}');
    const restricted = await get(api('/session', { method: 'POST', data: {
      permission: [{ permission: 'local_terminal', pattern: '*', action: 'deny' }],
    } }));
    await send('list available tools', restricted.id);
    assert.equal(hasTerminal(), false);
    events = await stream(api);
    async function attempt(reply, prompt = 'probe-terminal', expected = command) {
      const done = send(prompt);
      const ask = (await events.until(event => event.type === 'permission.asked')).properties;
      assert.equal(ask.permission, 'local_terminal');
      assert.deepEqual(ask.metadata, { cwd: realpathSync.native(f.workspace), command: expected });
      assert.ok(ask.patterns[0].includes(expected));
      await get(api('/permission/' + ask.id + '/reply', { method: 'POST', data: { reply } }));
      return await done;
    }
    await attempt('reject');
    assert.equal(existsSync(join(f.workspace, 'ran.txt')), false);
    await attempt('once');
    assert.ok(hasTerminal());
    const history = await get(api('/session/' + session.id + '/message'));
    const part = history.flatMap(message => message.parts).findLast(item => item.type === 'tool' && item.tool === 'local_terminal');
    assert.ok(part, 'missing terminal tool card');
    assert.equal(part.state.status, 'completed', JSON.stringify(part.state));
    assert.ok(part.state.output.toLowerCase().includes(process.env.LOCALAPPDATA.toLowerCase()));
    assert.equal(readFileSync(join(f.workspace, 'ran.txt'), 'utf8').trim(), '已执行');
    await attempt('reject'); // An "allow once" response must not grant future runs.
    await attempt('always');
    await send('probe-terminal');
    await attempt('reject', 'changed-terminal', changed);
    const messages = await get(api('/session/' + session.id + '/message'));
    const rejected = messages.flatMap(message => message.parts).findLast(item => item.type === 'tool' && item.tool === 'local_terminal');
    assert.equal(rejected.state.status, 'error');
    assert.match(rejected.state.error, /本机命令已取消/);
    assert.equal(existsSync(join(f.workspace, 'changed.txt')), false);
    writeFileSync(join(settings, 'shadowbot.json'), '{"localTerminal":false}');
    await send('list tools again');
    assert.equal(hasTerminal(), false);
  } finally {
    await events?.close();
    await bridge?.stop();
    model.server.close();
    rmSync(f.root, { recursive: true, force: true });
  }
});

test('terminal preserves PowerShell syntax and reports the final command status', windowsLauncher, async t => {
  const root = tempDirectory(t);
  const run = command => runLocalTerminal(resolve('dist/launcher.exe'), root, command, new AbortController().signal);
  await assert.rejects(run('cmd.exe /c exit 19; return'), /退出码：19$/);
  await assert.rejects(run('cmd.exe /c exit 19; Get-Item ./missing-file'), /退出码：1$/);
  await assert.rejects(run('cmd.exe /c exit 19; exit 23'), /退出码：23$/);
  assert.match((await run('cmd.exe /c exit 19; exit 0')).content[0].text, /退出码：0$/);
  assert.match((await run('cmd.exe /c exit 19; Write-Output recovered')).content[0].text, /recovered\s+PowerShell 退出码：0/);
  assert.match((await run('begin { "begin" } end { "end" }')).content[0].text, /begin\s+end/);
  assert.match((await run('Write-Output continued`')).content[0].text, /continued/);
});

test('terminal retains bounded UTF-8 output on timeout', async t => {
  const root = tempDirectory(t);
  writeFileSync(join(root, 'local-terminal'), `process.stdout.write('a'.repeat(48 * 1024 - 1) + '中', () => {
    require('node:fs').writeFileSync('flushed', '');
  }); setInterval(() => {}, 1000);`);
  let expire;
  const schedule = globalThis.setTimeout;
  t.mock.method(globalThis, 'setTimeout', (fn, ms) => {
    assert.equal(ms, 120_000);
    expire = fn;
    return schedule(fn, ms);
  });
  const controller = new AbortController();
  try {
    const result = assert.rejects(runLocalTerminal(process.execPath, root, '', controller.signal), error => {
      assert.equal(error.message, 'a'.repeat(48 * 1024 - 1) + '\n[输出已截断]\n本机 PowerShell 执行超时，已停止进程。');
      return true;
    });
    for (let i = 0; i < 300 && !existsSync(join(root, 'flushed')); i++) await delay(20);
    assert.ok(existsSync(join(root, 'flushed')));
    expire();
    await result;
  } finally { controller.abort(); }
});

test('terminal reports an early launcher exit with its diagnostic', async t => {
  const root = tempDirectory(t);
  writeFileSync(join(root, 'local-terminal'), 'process.stderr.write("fixture launcher failed"); process.exitCode = 1;');
  await assert.rejects(runLocalTerminal(process.execPath, root, ' '.repeat(1024 * 1024), new AbortController().signal),
    /fixture launcher failed\s+PowerShell 退出码：1/);
});

test('terminal reports native exits and abort kills PowerShell and its child', windowsLauncher, async t => {
  const root = tempDirectory(t);
  const launcher = resolve('dist/launcher.exe');
  const controller = new AbortController();
  await assert.rejects(runLocalTerminal(launcher, root, 'cmd.exe /c exit 19', controller.signal), /退出码：19/);
  const running = runLocalTerminal(launcher, root, [
    "$child = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -ArgumentList '-NoProfile','-Command','Start-Sleep 60' -WindowStyle Hidden -PassThru",
    "Set-Content 'pids.tmp' -Value \"$PID,$($child.Id)\"; Move-Item 'pids.tmp' 'pids'",
    'Start-Sleep 60',
  ].join('\n'), controller.signal);
  const stopped = assert.rejects(running, /abort/i);
  try {
    for (let i = 0; i < 300 && !existsSync(join(root, 'pids')); i++) await delay(50);
    assert.ok(existsSync(join(root, 'pids')), 'PowerShell did not start its child');
  } finally {
    controller.abort();
    await stopped;
  }
  for (const pid of readFileSync(join(root, 'pids'), 'utf8').trim().split(',').map(Number)) {
    assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
  }
});
