import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { closeSync, cpSync, existsSync, fstatSync, openSync, readSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, unlinkSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { createInterface } from 'node:readline/promises';
import { loadSkillsFromDir } from './skills.js';
import { HostConfig, object } from './config.js';
import { UserError, userMessage } from './errors.js';
import { skillSources } from './host-skills.js';
import { atomicWrite, hostAttachment, mode, ownsAgent, readJson, installedVersion, runtimeDirectory } from './installation.js';
import { runLocalTerminal } from './host/local-terminal.js';
import type { Installation } from './installation.js';
import { customMcp, mcpInventory, mergeMcpEntry, validateCustomMcp } from './mcp-config.js';
import { HarnessRegistry, harnessCapabilities, loadAdapter } from './harnesses.js';
import { configPathStat, within, appConfigDirectory, appConfigDirectories, appConfigFiles } from './config-paths.js';
import { runtimeStates } from './runtime-state.js';
import { installationThinkingSetting, skillInventory, userSettings, validateUserSettings, settingsFromFiles } from './shadowbot.js';
import { syncSkillCommands } from './skill-commands.js';
import { applicationList, editApplication } from './app-registry.js';
export { applicationList } from './app-registry.js';
import { backupScope, createBackup, listBackups, restoreBackup } from './config-backups.js';
import { appThinkingWarnings, editRules, ruleLayers, saveSettings, showSettings } from './config-editor.js';
import { thinkingEnabled } from './thinking-command.js';
import { verifyHistoryOwnership } from './history-ownership.js';
import { verifySchema } from './switch.js';
import { decodeRuleContent, loadAgentRules } from './agent-rules.js';

const help = `ShadowBot Switch
  use <harness>               安装或切换后端（例如 use pi / use original）
  harnesses                   列出已注册的 harness 及能力
  status / doctor             状态摘要 / 完整诊断
  reload                      同步菜单并安排配置刷新
  skills [list]               列出所有 Skill、来源和未启用原因
  skills add <目录>            安装一个 Skill 文件夹
  skills enable|disable|remove <名称>
  mcp [list]                  查看配置（不启动服务）
  mcp test [名称]             在当前终端环境中检查连接
  mcp status                  查看运行中的 Copilot MCP 状态
  mcp add <名称> --url <URL>
  mcp add <名称> --command <程序> --arg <参数> [--arg <参数>]
  mcp enable|disable|remove <名称>
  config open [mcp|skills]     创建并打开配置文件
  config check                检查配置及路径
  config export <文件>        导出安装级或所选应用配置
  config import <文件> [--replace] [--dry-run]
  config backups [--limit n] [--offset n]
  config restore <备份编号> [--dry-run]
  rules show / settings show   查看规则或授权设置
  rules save|remove --scope installation|application --expect <摘要|absent>（保存加 --from <文件>）
  settings save --from <补丁文件> --expect <摘要|absent>
  apps add|remove <应用路径>    管理手动添加的应用
  log [--limit n] [--offset n] 查看最近切换
  apps [list|select|clear]     选择并记住应用；clear 恢复安装级范围
  update [harness]            更新指定或当前 harness，保持当前选择
  repair                      修复本项目搬迁后的定位，再完成待恢复操作
  help                        此帮助不要求已安装

默认范围为安装级；apps select 后记住所选应用。
--global 忽略记忆选择；--app <路径> 指定应用；--json 输出机器可读结果。
Skill 内容和权限下一轮生效，MCP 在应用空闲后的下一轮自动刷新。
影刀原生 / 菜单更新后需要重新连接 Copilot。`;

type Options = { args: string[]; flags: Set<string>; values: Map<string, string[]> };
function options(input: string[]): Options {
  const result: Options = { args: [], flags: new Set(), values: new Map() };
  for (let i = 0; i < input.length; i++) {
    const token = input[i];
    if (!token.startsWith('--')) { result.args.push(token); continue; }
    const [key, inline] = token.slice(2).split(/=(.*)/s, 2);
    if (['json', 'global', 'replace', 'dry-run'].includes(key)) { result.flags.add(key); continue; }
    if (!['app', 'url', 'command', 'arg', 'cwd', 'permission', 'scope', 'from', 'expect', 'limit', 'offset'].includes(key)) throw new UserError(`未知选项 ${token}。运行 help 查看用法。`);
    const value = inline ?? input[++i];
    if (value === undefined) throw new UserError(`${token} 需要一个值。`);
    result.values.set(key, [...(result.values.get(key) ?? []), value]);
  }
  if (result.flags.has('global') && result.values.has('app')) throw new UserError('--global 与 --app 不能同时使用。');
  return result;
}

function writeJson(path: string, value: unknown) { atomicWrite(path, JSON.stringify(value, null, 2) + '\n'); }
const labels: Record<string, string> = { name: '名称', status: '状态', state: '状态', source: '来源', path: '路径', reason: '说明', description: '描述',
  backend: '当前后端', recoveryPending: '需要恢复', applications: '应用', app: '应用目录', active: '运行中的任务', configuration: '配置状态',
  errors: '配置问题', error: '错误', next: '下一步', message: '结果', menu: '菜单同步', menuHint: '菜单提示', added: '新增', updated: '更新', removed: '删除',
  unchanged: '未变化', conflicts: '同名冲突', check: '检查项', detail: '说明', files: '文件数', valid: '配置有效', warnings: '路径问题', transport: '传输' };
// Only status-like columns are translated, so a Skill or MCP named "failed" keeps its name.
const valueLabels: Record<string, string> = { enabled: '已启用', disabled: '已禁用', shadowed: '被同名覆盖', invalid: '格式错误', warning: '可加载但有提示',
  installation: '安装级', app: '应用级', official: '影刀内置', legacy: '旧目录', connected: '已连接', failed: '失败' };
const valueKeys = new Set(['status', 'state', 'source']);
// Skill text, MCP settings and paths come from third parties. Show terminal control and
// bidirectional formatting characters as visible escapes so they cannot rewrite or spoof
// the terminal. Line breaks stay, since several messages are deliberately multi-line.
const unsafeCharacters = /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069]/g;
export function visible(text: string) {
  return text.replace(unsafeCharacters, char => {
    const code = char.charCodeAt(0);
    return code <= 0xff ? `\\x${code.toString(16).padStart(2, '0')}` : `\\u${code.toString(16).padStart(4, '0')}`;
  });
}
function say(text: string) { console.log(visible(text)); }
function cell(key: string, value: unknown) {
  if (value === undefined || value === null) return '';
  if (typeof value === 'boolean') return value ? '是' : '否';
  const text = visible(String(value).replace(/\s*[\r\n]\s*/g, ' ').replace(/\t/g, ' '));
  return valueKeys.has(key) ? valueLabels[text] ?? text : text;
}
// CJK characters take two terminal columns.
function displayWidth(text: string) {
  let width = 0;
  for (const char of text) width += /[ᄀ-ᅟ⺀-〾ぁ-㏿㐀-䶿一-鿿가-힣豈-﫿︰-﹏＀-｠￠-￦]/.test(char) || char.codePointAt(0)! > 0xffff ? 2 : 1;
  return width;
}
// A plain aligned table: no index column or quotes, empty columns hidden. Wide columns
// such as paths move to the end so that a wrapped line does not break the alignment.
function table(rows: Record<string, unknown>[], prefix = '') {
  const used = [...new Set(rows.flatMap(row => Object.keys(row)))].filter(key => rows.some(row => cell(key, row[key])));
  const columns = used.map(key => ({ key, texts: [labels[key] ?? key, ...rows.map(row => cell(key, row[key]))] }))
    .map(column => ({ ...column, width: Math.max(...column.texts.map(displayWidth)) }));
  const rank = (column: typeof columns[number]) => column.width <= 40 ? 0 : ['path', 'source', 'app'].includes(column.key) ? 2 : 1;
  const ordered = [0, 1, 2].flatMap(level => columns.filter(column => rank(column) === level));
  for (let i = 0; i <= rows.length; i++) {
    say(prefix + ordered.map((column, index) => index === ordered.length - 1 ? column.texts[i] : column.texts[i] + ' '.repeat(column.width - displayWidth(column.texts[i]))).join('  '));
  }
}
function human(value: unknown, prefix = ''): void {
  if (Array.isArray(value)) {
    if (!value.length) { say(`${prefix}无`); return; }
    if (value.every(item => object(item) && Object.values(item).every(v => v === null || typeof v !== 'object'))) table(value as Record<string, unknown>[], prefix);
    else for (const item of value) human(item, prefix + '  ');
  } else if (object(value)) {
    for (const [key, val] of Object.entries(value)) {
      if (val === undefined) continue;
      const label = labels[key] ?? key;
      if (val !== null && typeof val === 'object') { say(`${prefix}${label}：`); human(val, prefix + '  '); }
      else say(`${prefix}${label}：${typeof val === 'boolean' ? val ? '是' : '否' : String(val)}`);
    }
  } else say(prefix + String(value));
}
function required(value: string | undefined, label: string): string {
  if (!value) throw new UserError(`请提供${label}。运行 help 查看用法。`);
  return value;
}
function selectedApp(home: string, opts: Options) {
  if (opts.flags.has('global')) return undefined;
  const pref = join(home, 'preferences.json');
  const input = opts.values.get('app')?.at(-1) ?? (existsSync(pref) ? readJson<{ app?: string }>(pref).app : undefined);
  if (!input) return undefined;
  const path = resolve(input);
  if (!existsSync(path) || !lstatSync(path).isDirectory()) throw new UserError(`应用目录不存在：${path}。使用 --app 指定目录，或 apps clear 清除记忆。`);
  return realpathSync.native(path);
}
function skillRows(home: string, install: Installation, app?: string) {
  return skillInventory(join(home, 'agent'), app, skillSources(home, install), new HostConfig().value);
}
function menuSync(home: string, install: Installation) {
  const registry = new HarnessRegistry();
  let harness;
  try { harness = registry.selected(mode(home)); }
  catch { return { added: 0, updated: 0, removed: 0 }; }
  return syncSkillCommands(install.resources, harnessCapabilities(install, harness).skills
    ? skillRows(home, install).filter(row => row.source !== 'official' && row.status === 'enabled').map(row => row.skill!) : undefined, thinkingEnabled(harness.id, new HostConfig().value, harnessCapabilities(install, harness), { thinkingCommand: installationThinkingSetting(join(home, 'agent')) }));
}
// One readable line instead of the full counter table; conflicts are already warned on stderr.
function menuSummary(menu: { added: number; updated: number; removed: number }) {
  const changes = ([['新增', menu.added], ['更新', menu.updated], ['删除', menu.removed]] as const)
    .filter(([, count]) => count).map(([label, count]) => `${label} ${count} 项`);
  return changes.length ? `菜单：${changes.join('、')}，重新连接 Copilot 后显示。` : undefined;
}

function safeTree(root: string, omitRootRules = false): { path: string; data: string }[] {
  if (!existsSync(root)) return [];
  if (lstatSync(root).isSymbolicLink()) throw new UserError(`配置目录包含链接，不能复制：${root}`);
  const entries: { path: string; data: string }[] = [];
  const walk = (folder: string) => {
    for (const entry of readdirSync(folder, { withFileTypes: true })) {
      // Rules are exported separately through the bounded, validating loader.
      if (omitRootRules && folder === root && entry.name.toLowerCase() === 'agents.md') continue;
      const file = join(folder, entry.name);
      if (entry.isSymbolicLink()) throw new UserError(`配置目录包含链接，不能复制：${file}`);
      if (entry.isDirectory()) walk(file);
      else if (entry.isFile()) entries.push({ path: relative(root, file).split(sep).join('/'), data: readFileSync(file).toString('base64') });
    }
  };
  walk(root);
  return entries;
}

function applicationConfigTree(root: string) {
  const files = new Map<string, { path: string; data: string }>();
  for (const directory of appConfigDirectories(root)) {
    for (const entry of safeTree(directory, true)) files.set(entry.path.toLowerCase(), entry);
  }
  // Runtime merges these documents across both application directories. Export that
  // same local layer (without baking in inherited installation configuration).
  if (files.has('mcp.json')) files.set('mcp.json', { path: 'mcp.json', data: Buffer.from(JSON.stringify({ mcpServers: Object.fromEntries(mcpInventory(appConfigFiles(root, 'mcp.json')).entries) })).toString('base64') });
  if (files.has('shadowbot.json')) files.set('shadowbot.json', { path: 'shadowbot.json', data: Buffer.from(JSON.stringify(settingsFromFiles(appConfigFiles(root, 'shadowbot.json')))).toString('base64') });
  // Export the same application rules the runtime selects. Import places this
  // in .shadowbot-switch/AGENTS.md, which is the loader's migration fallback.
  const rules = loadAgentRules(undefined, root);
  const rule = rules.files[0];
  if (rule) files.set('agents.md', { path: 'AGENTS.md', data: Buffer.from(rule.content).toString('base64') });
  return { entries: [...files.values()], warnings: rules.warnings };
}

function pathWarnings(value: unknown, path = ''): string[] {
  if (typeof value === 'string' && (isAbsolute(value) || /^[A-Z]:[\\/]/i.test(value)) && !existsSync(value)) return [`${path}：路径不存在 ${value}`];
  if (Array.isArray(value)) return value.flatMap((item, i) => pathWarnings(item, `${path}[${i}]`));
  return object(value) ? Object.entries(value).flatMap(([key, item]) => pathWarnings(item, `${path}.${key}`)) : [];
}

type Bundle = { format: string; version: number; entries: { path: string; data: string }[] };
function prepareImport(home: string, app: string | undefined, bundle: Bundle, { replace, collectConflicts }: { replace: boolean; collectConflicts: boolean }) {
  const conflicts: string[] = [];
  if (!bundle || bundle.format !== 'shadowbot-switch-config' || bundle.version !== 1 || !Array.isArray(bundle.entries)) throw new UserError('不是支持的 ShadowBot Switch 配置包。');
  const seen = new Set<string>();
  const importedWarnings: string[] = [];
  const prepared = bundle.entries.map(entry => {
    if (!entry || typeof entry.path !== 'string' || typeof entry.data !== 'string' || !/^(skills|agent)\//.test(entry.path)) throw new UserError('配置包中存在无效文件。');
    const isRule = entry.path.toLowerCase() === 'agent/agents.md';
    const normalized = isRule ? 'agent/AGENTS.md' : entry.path;
    const name = app ? normalized.replace(/^agent\//, '') : normalized;
    // Preserve the root-level convention when updating an existing app.
    const path = app && isRule && configPathStat(join(app, 'AGENTS.md'))
      ? within(app, name) : within(app ?? home, app ? '.shadowbot-switch/' + name : name);
    if (seen.has(path.toLowerCase())) throw new UserError(`配置包中存在重复文件：${name}`);
    seen.add(path.toLowerCase());
    if (existsSync(path)) {
      conflicts.push(path);
      if (!replace && !collectConflicts) throw new UserError(`文件已存在：${path}。使用 --replace 时会先备份。`, 'exists');
    }
    if (existsSync(path) && !lstatSync(path).isFile()) throw new UserError(`配置目标不是普通文件：${path}`);
    const data = Buffer.from(entry.data, 'base64');
    if (isRule) {
      try { decodeRuleContent(data); }
      catch (error) { throw new UserError(`${name}：${error instanceof Error ? error.message : '规则内容无效'}`); }
    }
    if (name.toLowerCase().endsWith('.json')) {
      let parsed: unknown;
      try { parsed = JSON.parse(data.toString('utf8').replace(/^\uFEFF/, '')); } catch { throw new UserError(`导入文件 JSON 无效：${name}`); }
      if (basename(name).toLowerCase() === 'shadowbot.json') validateUserSettings(parsed, name);
      if (basename(name).toLowerCase() === 'mcp.json') {
        if (!object(parsed) || !object(parsed.mcpServers)) throw new UserError(`${name} 必须包含 mcpServers 对象。`);
        const inherited = app ? mcpInventory([join(home, 'agent', 'mcp.json'), ...appConfigFiles(app, 'mcp.json').filter(file => file !== path)]).entries : new Map();
        for (const [server, raw] of Object.entries(parsed.mcpServers)) {
          const base = inherited.get(server);
          validateCustomMcp(server, mergeMcpEntry(base, raw));
        }
      }
      importedWarnings.push(...pathWarnings(parsed, name));
    }
    const kind = isRule ? 'rules' : basename(name) === 'shadowbot.json' ? 'settings' :
      basename(name) === 'mcp.json' ? 'mcp' : entry.path.split('/').includes('skills') ? 'skill' : 'other';
    return { path, name, kind, data, previous: existsSync(path) ? readFileSync(path) : undefined };
  });
  // A package cannot create a file and a child of that same file.
  for (const path of seen) {
    for (let p = dirname(path); p !== dirname(p); p = dirname(p)) {
      if (seen.has(p)) throw new UserError('配置包中的文件路径互相重叠。');
    }
  }
  return { prepared, importedWarnings, conflicts };
}

function pageNumber(value: string | undefined, fallback: number, min: number, max: number) {
  if (value === undefined) return fallback;
  const n = Number(value);
  if (!/^\d+$/.test(value) || !Number.isSafeInteger(n) || n < min || n > max) throw new UserError('分页参数超出范围。');
  return n;
}

function switchLog(home: string, limit: number, offset: number) {
  const file = within(home, 'switch-log.jsonl');
  let lines: string[] = [];
  if (existsSync(file)) {
    const fd = openSync(file, 'r');
    try {
      const size = fstatSync(fd).size, start = Math.max(0, size - 4 * 1024 * 1024);
      const bytes = Buffer.alloc(size - start);
      let pos = 0;
      while (pos < bytes.length) {
        const n = readSync(fd, bytes, pos, bytes.length - pos, start + pos);
        if (!n) break;
        pos += n;
      }
      lines = bytes.toString('utf8', 0, pos).split('\n');
      if (start) lines.shift();
      if (lines.at(-1) === '') lines.pop();
    } finally { closeSync(fd); }
  }
  let skipped = 0;
  const entries = lines.reverse().flatMap(line => {
    try {
      const { at, action, from, to } = JSON.parse(line);
      if ([at, action, from, to].every(v => typeof v === 'string' && v)) return [{ at, action, from, to }];
    } catch { /* count incomplete records below */ }
    skipped++;
    return [];
  });
  return { limit, offset, skipped, total: entries.length, entries: entries.slice(offset, offset + limit) };
}

export async function manage(home: string, install: Installation, input: string[]) {
  const opts = options(input);
  // Existing launchers forward the config namespace to this management process.
  if (opts.args[0] === 'config' && ['rules', 'settings', 'log'].includes(opts.args[1])) opts.args.shift();
  const [command, action] = opts.args;
  if (opts.flags.has('dry-run') && !(command === 'config' && ['restore', 'import'].includes(action))) {
    throw new UserError('--dry-run 只支持 config import 或 config restore。');
  }
  const writesConfig = (['skills', 'mcp', 'apps', 'rules', 'settings'].includes(command) &&
    ['add', 'enable', 'disable', 'save', 'remove'].includes(action)) ||
    (command === 'config' && ['open', 'import', 'restore'].includes(action) && !opts.flags.has('dry-run'));
  if (!writesConfig) return manageOptions(home, install, opts);
  // Serialize CLI and web writers across processes. SQLite releases the lock on
  // process exit, including a crash between comparing --expect and the rename.
  mkdirSync(home, { recursive: true });
  const lock = new DatabaseSync(within(home, 'config-lock.sqlite'));
  try {
    lock.exec('PRAGMA busy_timeout=5000; BEGIN IMMEDIATE');
    return await manageOptions(home, install, opts);
  } finally { lock.close(); }
}

async function manageOptions(home: string, install: Installation, opts: Options) {
  const [command, action = 'list', target] = opts.args;
  let app: string | undefined, appError: unknown;
  try { app = ['skills', 'mcp', 'config', 'doctor', 'rules', 'settings'].includes(command) ? selectedApp(home, opts) : undefined; }
  catch (error) { if (command !== 'doctor') throw error; appError = error; }
  const directory = app ? appConfigDirectory(app) : join(home, 'agent');
  const registry = new HarnessRegistry();
  const selected = () => registry.selected(mode(home));
  const scope = app ? `应用：${app}` : '此安装下的所有应用';
  const json = opts.flags.has('json');
  // `title: null` prints the value alone, for results that do not depend on the scope.
  const emit = (value: unknown, title: string | null = `范围：${app ?? '此安装下的所有应用'}`) => {
    if (json) console.log(JSON.stringify({ scope, data: value }, null, 2));
    else {
      if (title !== null) say(title);
      human(value);
    }
  };
  const option = (key: string) => opts.values.get(key)?.at(-1);
  const dryRun = opts.flags.has('dry-run'), replace = opts.flags.has('replace');
  const offset = () => pageNumber(option('offset'), 0, 0, Number.MAX_SAFE_INTEGER);
  const settingsFile = join(directory, 'shadowbot.json');
  const mcpFile = join(directory, 'mcp.json');
  const changed = (message: string, details: Record<string, unknown> = {}) => {
    let menu;
    try { menu = menuSync(home, install); }
    catch (error) {
      emit({ ...details, message, menu: null, next: '配置已写入，菜单同步失败。修复配置后运行 reload。', errorDetail: userMessage(error) });
      return;
    }
    const next = menu.added + menu.updated + menu.removed ? '下一轮读取最新配置；重新连接 Copilot 刷新 / 菜单。' : '应用空闲后的下一轮自动生效。';
    if (json) { emit({ message, menu, next, ...details }); return; }
    say(message);
    say(`范围：${app ?? '此安装下的所有应用'}`);
    const summary = menuSummary(menu);
    if (summary) say(summary);
    say('下一轮对话生效。');
  };
  if (command === 'help') { console.log(help); return; }
  if (command === 'rules') {
    if (action === 'show') emit({ layers: ruleLayers(home, app) });
    else if (action === 'save' || action === 'remove') emit(editRules(home, app, option('scope'), option('from'), option('expect'), action === 'remove'));
    else throw new UserError('rules 支持 show、save、remove。');
    return;
  }
  if (command === 'settings') {
    if (action === 'show') {
      const harness = selected(), caps = harnessCapabilities(install, harness);
      emit(showSettings(home, app, caps.thinking ?? harness.id === 'pi', !!new HostConfig().value.command?.thinking, caps.localTerminal === true));
    } else if (action === 'save') changed('已保存设置。', saveSettings(home, app, required(option('from'), '补丁文件'), option('expect')));
    else throw new UserError('settings 支持 show、save。');
    return;
  }
  if (command === 'log') { emit(switchLog(home, pageNumber(option('limit'), 50, 1, 500), offset()), null); return; }
  if (command === 'status') {
    const harness = selected();
    const attachment = hostAttachment(home, harness.id);
    const capabilities = harnessCapabilities(install, harness);
    const states = runtimeStates(home);
    const backend = `${harness.name} ${installedVersion(install, harness.id) ?? harness.version ?? ''}`.trim();
    const recoveryPending = ['activation.pending.json', 'switch.pending.json'].some(file => existsSync(join(home, file)));
    const configuration = (s: typeof states[number]) => s.configurationError || Object.keys(s.errors ?? {}).length ? '失败（原可用连接已保留）' : s.pending ? '待应用' : '已应用';
    if (json) {
      emit({ harness: harness.id, backend, capabilities, recoveryPending, host: attachment,
        applications: states.map(s => ({ app: s.root, pid: s.pid, live: s.live, pending: s.pending, updated: s.updated, harness: s.harness ?? null, mcp: s.mcp ?? {},
          configurationError: s.configurationError ?? null, menuReconnect: s.menuReconnect ?? false, active: s.active ?? 0, configuration: configuration(s), errors: s.errors ?? {} })),
        next: attachment.warning || '运行 doctor 查看完整诊断；use <harness> 切换后端。' });
      return;
    }
    const features = [capabilities.skills && 'Skill', capabilities.mcp && 'MCP'].filter(Boolean);
    if (attachment.warning) say(attachment.warning);
    say(`${attachment.warning ? '配置后端' : '当前后端'}：${backend}${features.length ? `（支持 ${features.join('、')}）` : ''}`);
    if (recoveryPending) say('上次操作没有完成：关闭影刀后运行 .\\switch.ps1 repair。');
    if (!states.length) say('运行中的应用：无');
    else {
      say('运行中的应用：');
      for (const s of states) {
        say(`  ${s.root}  配置${configuration(s)}${s.active ? '，正在处理请求' : ''}`);
        if (s.configurationError) say(`    ${s.configurationError}`);
        for (const [name, error] of Object.entries(s.errors ?? {})) say(`    ${name}：${error}`);
      }
    }
    say('完整诊断：.\\switch.ps1 doctor');
    return;
  }
  if (command === 'harnesses') {
    const harness = selected();
    const rows = registry.list().map(spec => ({ ...spec, installed: spec.kind === 'bundled' || Boolean(install.harnesses?.[spec.id]), selected: spec.id === harness.id }));
    if (json) { emit(rows); return; }
    table(rows.map(spec => ({ 标识: spec.id, name: spec.name, Skill: spec.capabilities.skills, MCP: spec.capabilities.mcp, 已安装: spec.installed, 正在使用: spec.selected ? '是' : '' })));
    return;
  }
  if (command === 'apps') {
    if (action === 'add' || action === 'remove') { emit(editApplication(home, install, required(target, '应用路径'), action === 'add'), null); return; }
    if (action === 'clear') { writeJson(join(home, 'preferences.json'), {}); emit('已恢复默认范围：此安装下的所有应用。', null); return; }
    const apps = applicationList(home, install);
    if (action === 'list') { emit(apps, '影刀应用：'); return; }
    if (action !== 'select') throw new UserError('apps 支持 list、select、clear、add、remove。');
    let chosen = target;
    if (!chosen) {
      if (!process.stdin.isTTY) throw new UserError('请使用 apps select <应用路径>，或在交互终端中选择。');
      table(apps.map((item, i) => ({ 编号: i + 1, ...item })));
      const reader = createInterface({ input: process.stdin, output: process.stdout });
      try { chosen = await reader.question('输入编号或应用完整路径：'); } finally { reader.close(); }
    }
    const path = /^\d+$/.test(chosen) ? apps[Number(chosen) - 1]?.path : resolve(chosen);
    if (!path || !existsSync(path) || !lstatSync(path).isDirectory()) throw new UserError('请选择存在的应用目录。');
    writeJson(join(home, 'preferences.json'), { app: realpathSync.native(path) });
    emit(`已记住应用：${path}。加 --global 可临时查看此安装下的所有应用。`, null);
    return;
  }
  if (command === 'reload') {
    const menu = menuSync(home, install);
    const request = randomUUID();
    atomicWrite(join(home, 'reload.request'), request + '\n');
    const states = runtimeStates(home);
    if (json) {
      emit({ menu, applications: states.map(s => ({ app: s.root, state: s.active ? '运行中，下一次空闲请求应用' : '等待下一次请求应用' })),
        next: states.length ? '运行 status 或 mcp status 查看实际生效结果。' : '当前没有已登记的运行实例；下次打开 Copilot 时读取配置。',
        menuHint: menu.added + menu.updated + menu.removed ? '菜单已同步，重新连接 Copilot 后显示。' : '菜单没有变化，无需为菜单重连。' });
      return;
    }
    say(menuSummary(menu) ?? '菜单：没有变化。');
    say(states.length ? `配置：${states.length} 个运行中的应用会在下一次请求时刷新，运行 status 查看结果。` : '配置：下次打开 Copilot 时读取。');
    return;
  }
  if (command === 'skills') {
    if (action === 'list') {
      emit(skillRows(home, install, app).map(({ name, description, path, source, status, reason }) => ({ name, status, source, reason: reason ?? '', description, path })));
      return;
    }
    const name = required(target, action === 'add' ? 'Skill 目录' : 'Skill 名称');
    if (action === 'add') {
      const source = resolve(name);
      if (!existsSync(source) || !lstatSync(source).isDirectory()) throw new UserError(`Skill 目录不存在：${source}`);
      const loaded = loadSkillsFromDir({ dir: source, source: 'custom' });
      if (loaded.skills.length !== 1 || !existsSync(join(source, 'SKILL.md'))) throw new UserError('请指定包含单个 SKILL.md 的 Skill 文件夹。');
      const skill = loaded.skills[0];
      if (!/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(skill.name) || loaded.diagnostics.some(d => d.type === 'error')) throw new UserError('Skill 名称或内容无效。请检查 SKILL.md 的 name、description。');
      if (skillRows(home, install, app).some(row => row.source === 'official' && row.name === skill.name)) throw new UserError(`Skill 名称 ${skill.name} 由影刀内置 Skill 使用。请修改自定义 Skill 的 name。`);
      safeTree(source);
      const destination = join(app ? directory : home, 'skills', skill.name);
      if (existsSync(destination)) throw new UserError(`Skill 已存在：${destination}。直接编辑原文件，或先运行 skills remove。`);
      cpSync(source, destination, { recursive: true, errorOnExist: true, force: false });
      changed(`已添加 ${skill.name}`);
      return;
    }
    if (!/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(name)) throw new UserError('无效 Skill 名称。');
    if (action === 'remove') {
      const roots = app ? appConfigDirectories(app) : [home, join(home, 'agent')];
      const sources = roots.map(root => within(root, `skills/${name}`)).filter(existsSync);
      if (!sources.length) throw new UserError(`当前范围没有此 Skill：${name}。`);
      const { path: backup } = createBackup(home, { kind: 'skill-remove', scope: backupScope(app),
        entries: sources.map((target, i) => ({ target, stored: `${i}/${name}`, type: 'directory' })) }, true);
      changed(`已移除 ${name}，备份保留在 ${backup}`);
      return;
    }
    if (!['enable', 'disable'].includes(action)) throw new UserError('skills 支持 list、add、enable、disable、remove。');
    const matches = skillRows(home, install, app).filter(row => row.name === name);
    if (!matches.length) throw new UserError(`找不到 Skill ${name}。运行 skills 查看名称和范围。`);
    if (matches.some(row => row.source === 'official')) throw new UserError(`Skill ${name} 由影刀权限设置管理，请在宿主中调整。`);
    const settings = existsSync(settingsFile) ? readJson<Record<string, unknown>>(settingsFile) : {};
    userSettings(join(home, 'agent'), app);
    for (const key of ['enabledSkills', 'disabledSkills']) settings[key] = (settings[key] as string[] | undefined ?? []).filter(item => item !== name);
    (settings[action === 'enable' ? 'enabledSkills' : 'disabledSkills'] as string[]).push(name);
    writeJson(settingsFile, settings);
    changed(`已${action === 'enable' ? '启用' : '禁用'} ${name}`);
    return;
  }
  if (command === 'mcp') {
    if (action === 'status') {
      emit(runtimeStates(home).filter(s => !app || s.root.toLowerCase() === app.toLowerCase()).map(s => ({ app: s.root, pid: s.pid, configuration: s.configurationError ?? (Object.keys(s.errors ?? {}).length ? '部分配置失败，保留原连接' : s.pending ? '待应用' : '已应用'), mcp: s.mcp, errors: s.errors })), '正在运行的 Copilot 状态（最多延迟 2 秒）');
      return;
    }
    const entries = customMcp(join(home, 'agent'), app);
    if (action === 'list') {
      const { sources } = mcpInventory([join(home, 'agent', 'mcp.json'), ...appConfigFiles(app, 'mcp.json')]);
      emit([...entries].map(([name, raw]) => {
        try { const c = validateCustomMcp(name, raw); return { name, state: c.enabled === false ? '已禁用' : '已配置', transport: 'command' in c ? 'stdio' : 'http', source: sources.get(name) }; }
        catch (error) { return { name, state: '配置错误', error: userMessage(error) }; }
      }));
      return;
    }
    if (action === 'test') {
      if (target && !entries.has(target)) throw new UserError(`MCP ${target} 未配置。运行 mcp list 查看名称。`);
      const active = selected();
      const harness = active.kind === 'managed' ? active : registry.list().find(spec => spec.kind === 'managed' && harnessCapabilities(install, spec).mcp && (install.harnesses?.[spec.id] || !install.runtime));
      if (!harness || !harnessCapabilities(install, harness).mcp) throw new UserError('没有支持 MCP 连接检查的已安装 harness。离线配置仍可使用。');
      const hub = (await loadAdapter(home, install, harness)).mcp!.create(app ?? dirname(home));
      try {
        await hub.reloadCustom(target ? new Map([[target, entries.get(target)]]) : entries);
        emit(Object.entries(hub.status()).map(([name, state]) => ({ name, ...state })), '独立连接检查：使用当前终端环境，不代表 Copilot 的现有连接');
        if (Object.values(hub.status()).some(s => s.status === 'failed')) process.exitCode = 1;
      } finally { await hub.close(); }
      return;
    }
    const name = required(target, 'MCP 名称');
    const content = existsSync(mcpFile) ? readJson<{ mcpServers: Record<string, unknown> }>(mcpFile) : { mcpServers: {} };
    if (!object(content.mcpServers)) throw new UserError(`${mcpFile} 必须包含 mcpServers 对象。`);
    if (action === 'add') {
      if (Object.hasOwn(content.mcpServers, name)) throw new UserError(`当前范围已配置 ${name}。使用 config open mcp 编辑。`);
      const url = opts.values.get('url')?.at(-1), executable = opts.values.get('command')?.at(-1);
      if (Boolean(url) === Boolean(executable)) throw new UserError('请提供 --url 或 --command 中的一个。');
      const raw = url ? { type: 'http', url } : { type: 'stdio', command: executable, args: opts.values.get('arg') ?? [], cwd: opts.values.get('cwd')?.at(-1) };
      content.mcpServers[name] = validateCustomMcp(name, raw);
      const permission = opts.values.get('permission')?.at(-1);
      if (permission) {
        if (!['allow', 'ask', 'deny'].includes(permission)) throw new UserError('--permission 只能是 allow、ask 或 deny。');
        userSettings(join(home, 'agent'), app);
        const settings = existsSync(settingsFile) ? readJson<Record<string, unknown>>(settingsFile) : {};
        settings.mcpPermission = { ...(object(settings.mcpPermission) ? settings.mcpPermission : {}), [`${name}_*`]: permission };
        writeJson(settingsFile, settings);
      }
    } else if (action === 'enable' || action === 'disable') {
      const raw = entries.get(name);
      if (!raw) throw new UserError(`MCP ${name} 未配置。`);
      validateCustomMcp(name, raw);
      content.mcpServers[name] = { ...(object(content.mcpServers[name]) ? content.mcpServers[name] : {}), enabled: action === 'enable' };
    } else if (action === 'remove') {
      const paths = app ? appConfigFiles(app, 'mcp.json') : [mcpFile];
      const changes = paths.filter(existsSync).flatMap(path => {
        const previous = readFileSync(path);
        const value = readJson<{ mcpServers: Record<string, unknown> }>(path);
        if (!Object.hasOwn(value.mcpServers, name)) return [];
        within(dirname(path), basename(path));
        delete value.mcpServers[name];
        return [{ path, previous, value }];
      });
      if (!changes.length) throw new UserError(`当前范围没有 ${name}；若继承自安装级，可使用 disable。`);
      const { path: backup } = createBackup(home, { kind: 'mcp-remove', scope: backupScope(app),
        entries: changes.map((e, i) => ({ target: e.path, stored: `${i}/mcp.json`, type: 'file' })) });
      const applied: typeof changes = [];
      try { for (const item of changes) { writeJson(item.path, item.value); applied.push(item); } }
      catch (error) { for (const item of applied.reverse()) atomicWrite(item.path, item.previous); throw error; }
      changed(`已移除 MCP ${name}，备份保留在 ${backup}`);
      return;
    } else throw new UserError('mcp 支持 list、test、status、add、enable、disable、remove。');
    writeJson(mcpFile, content);
    changed(`已保存 MCP ${name}`);
    return;
  }
  if (command === 'config') {
    if (action === 'backups') { emit(listBackups(home, { limit: pageNumber(option('limit'), 20, 1, 100), offset: offset() }), null); return; }
    if (action === 'restore') {
      const result = restoreBackup(home, required(target, '备份编号'), { dryRun });
      if ('message' in result && result.message) changed(result.message, result);
      else emit(result, null);
      return;
    }
    if (action === 'open') {
      if (target && !['mcp', 'skills'].includes(target)) throw new UserError('config open 支持 mcp 或 skills。');
      const path = target === 'skills' ? settingsFile : mcpFile;
      if (!existsSync(path)) writeJson(path, target === 'skills' ? { disabledSkills: [], mcpPermission: {} } : { mcpServers: {} });
      const child = spawn('notepad.exe', [path], { detached: true, stdio: 'ignore', windowsHide: false });
      child.on('error', () => console.error(`无法打开编辑器，请手动打开 ${path}`));
      child.unref();
      if (json) emit({ path }); else say(`已打开配置文件：${path}`);
      return;
    }
    if (action === 'check') {
      userSettings(join(home, 'agent'), app);
      const entries = customMcp(join(home, 'agent'), app);
      for (const [name, value] of entries) validateCustomMcp(name, value);
      const warnings = [...entries].flatMap(([name, raw]) => pathWarnings(raw, name));
      warnings.push(...appThinkingWarnings(app));
      warnings.push(...loadAgentRules(join(home, 'agent'), app).warnings);
      const errors = skillRows(home, install, app).filter(row => row.status === 'invalid').map(({ path, reason }) => ({ path, reason }));
      if (json) emit({ valid: !errors.length && !warnings.length, warnings, skills: errors });
      else {
        say(`范围：${app ?? '此安装下的所有应用'}`);
        if (!warnings.length && !errors.length) say('配置检查通过。');
        else {
          say(`发现 ${warnings.length + errors.length} 个问题：`);
          for (const warning of warnings) say(`  ${warning}`);
          for (const { path, reason } of errors) say(`  ${path}：${reason}`);
        }
      }
      if (warnings.length || errors.length) process.exitCode = 1;
      return;
    }
    if (action === 'export') {
      const path = resolve(required(target, '导出文件路径'));
      if (existsSync(path) && !opts.flags.has('replace')) throw new UserError('导出文件已存在。换一个路径或使用 --replace。');
      let exported: ReturnType<typeof applicationConfigTree>;
      if (app) exported = applicationConfigTree(app);
      else {
        const loaded = loadAgentRules(join(home, 'agent'));
        exported = { entries: [
          ...safeTree(join(home, 'agent'), true),
          ...loaded.files.map(file => ({ path: 'AGENTS.md', data: Buffer.from(file.content).toString('base64') })),
        ], warnings: loaded.warnings };
      }
      const entries = [
        ...exported.entries.map(e => ({ ...e, path: `agent/${e.path}` })),
        ...(!app ? safeTree(join(home, 'skills')).map(e => ({ ...e, path: `skills/${e.path}` })) : []),
      ];
      writeJson(path, { format: 'shadowbot-switch-config', version: 1, entries });
      const exportWarnings = exported.warnings.map(warning => `${warning}；未导出该规则文件，其余配置已导出。`);
      if (json) emit({ path, files: entries.length, warnings: exportWarnings });
      else {
        say(`已导出 ${entries.length} 个文件到 ${path}（范围：${app ?? '此安装下的所有应用'}）`);
        for (const warning of exportWarnings) say(`注意：${warning}`);
      }
      if (exported.warnings.length) process.exitCode = 1;
      return;
    }
    if (action === 'import') {
      const bundle = readJson<Bundle>(resolve(required(target, '导入文件路径')));
      const { prepared, importedWarnings, conflicts } = prepareImport(home, app, bundle, { replace, collectConflicts: dryRun });
      if (dryRun) {
        emit({ dryRun, replace, conflicts, warnings: importedWarnings, files: prepared.map(e => ({
          path: e.path, name: e.name, action: e.previous ? 'overwrite' : 'create', kind: e.kind, bytes: e.data.length })) });
        return;
      }
      const { path: backup, id } = createBackup(home, { kind: 'import', scope: backupScope(app),
        entries: prepared.map(e => ({ target: e.path, stored: e.name, type: 'file' })) });
      const applied: typeof prepared = [];
      try {
        for (const entry of prepared) { atomicWrite(entry.path, entry.data); applied.push(entry); }
      } catch {
        for (const entry of applied.reverse()) {
          if (entry.previous) atomicWrite(entry.path, entry.previous); else unlinkSync(entry.path);
        }
        throw new UserError(`导入写入失败，已恢复原配置。检查目录权限。备份：${backup}`);
      }
      changed(`已导入 ${prepared.length} 个文件。覆盖前备份：${backup}。${importedWarnings.length ? importedWarnings.join('\n') : '绝对路径检查通过。'}`, { backup: id, warnings: importedWarnings });
      return;
    }
    throw new UserError('config 支持 open、check、export、import。');
  }
  if (command === 'doctor') {
    const checks: { check: string; status: string; detail: string }[] = [];
    const check = async (name: string, fn: () => unknown | Promise<unknown>, hint: string) => {
      try { const result = await fn(); checks.push({ check: name, status: '通过', detail: typeof result === 'string' ? result : '' }); }
      catch (error) { checks.push({ check: name, status: '失败', detail: userMessage(error, hint) }); }
    };
    await check('后端选择', selected, 'backend.json 缺失或损坏。恢复有效的后端选择后重试。');
    await check('本机终端', async () => {
      const harness = selected();
      if (!harnessCapabilities(install, harness).localTerminal) return '当前后端版本不支持。';
      if (!userSettings(join(home, 'agent'), app).localTerminal) return '已关闭。';
      const launcher = join(runtimeDirectory(home, install, harness.id), 'launcher.exe');
      const probe = await runLocalTerminal(launcher, app ?? home, null, new AbortController().signal);
      return '已开启。\n' + probe.content[0].text;
    }, '终端启动失败。请检查 PowerShell 7 和 Windows 登录用户的 PATH。');
    if (appError) await check('应用范围', () => { throw appError; }, '所选应用目录无效。运行 apps clear 清除记忆。');
    await check('原程序备份', () => { if (!existsSync(join(home, 'original', 'opencode.exe'))) throw new Error(); }, '原程序备份缺失。恢复正确安装包后运行 use <harness>。');
    await check('运行时', async () => { const harness = selected(); if (process.version !== 'v24.22.3') throw new Error(); if (harness.kind === 'managed') await (await loadAdapter(home, install, harness)).verify(installedVersion(install, harness.id)); }, '运行时版本或依赖不匹配。运行 update <harness> 从当前源码重建。');
    if (process.platform === 'win32') {
      await check('当前影刀目录', () => {
        const attachment = hostAttachment(home, selected().id);
        if (attachment.warning) throw new UserError(attachment.warning);
      }, '检查当前影刀安装目录。');
    } else checks.push({ check: '当前影刀目录', status: '未检查', detail: '仅适用于 Windows 影刀客户端。' });
    await check('活动程序', () => {
      if (!existsSync(install.agentPath) || ownsAgent(home, install) !== (selected().kind === 'managed')) throw new Error();
    }, '活动程序与当前后端不匹配。关闭影刀后运行 repair。');
    await check('会话数据库', () => {
      verifySchema(install.database);
      const harness = selected();
      if (harness.kind === 'managed') {
        try { verifyHistoryOwnership(install.database, join(home, 'backends', harness.id, 'adapter.db')); }
        catch (error) { throw new UserError(error instanceof Error ? error.message : '会话归属检查失败。'); }
      }
    }, '会话库结构或完整性不匹配。确认影刀版本不低于 6.3.39，并保留数据进行恢复。');
    await check('Skills 配置', () => { const errors = skillRows(home, install, app).filter(r => r.status === 'invalid'); if (errors.length) throw new UserError(errors.map(r => `${r.path}：${r.reason}`).join('\n')); }, '运行 skills 查看配置问题。');
    await check('MCP 配置', () => { for (const [name, raw] of customMcp(join(home, 'agent'), app)) validateCustomMcp(name, raw); }, '运行 config open mcp 修复配置。');
    await check('AGENTS.md 规则', () => {
      const { warnings } = loadAgentRules(join(home, 'agent'), app);
      if (warnings.length) throw new UserError(warnings.join('\n'));
    }, '检查 AGENTS.md 的大小、UTF-8 编码和读取权限。');
    await check('恢复状态', () => { if (['activation.pending.json', 'switch.pending.json'].some(file => existsSync(join(home, file)))) throw new UserError('上次操作尚未完成。关闭影刀后运行 repair。'); }, '运行 repair。');
    if (json) emit(checks);
    else {
      say(`安装诊断（范围：${app ?? '此安装下的所有应用'}）`);
      for (const { check, status, detail } of checks) {
        const [first, ...rest] = detail.split('\n');
        say(`  ${status}  ${check}${first ? `：${first}` : ''}`);
        for (const line of rest) say(`        ${line}`);
      }
      const failures = checks.filter(c => c.status === '失败').length;
      say(failures ? `${failures} 项未通过，按上面的提示处理后再运行 doctor。` : checks.some(c => c.status === '未检查') ? '已执行的检查全部通过。' : '全部通过。');
    }
    if (checks.some(c => c.status === '失败')) process.exitCode = 1;
    return;
  }
  throw new UserError(`未知命令 ${command ?? ''}。运行 .\\switch.ps1 help 查看用法。`);
}

export const managementHelp = help;
