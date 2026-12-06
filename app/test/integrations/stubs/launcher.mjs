#!/usr/bin/env node
// The stub `zeus` launcher of the integration tests (docs/integrations.md, "Stub launcher"). It acts as the launcher
// of zeus-editor without Claude Code:
// - It serves a chat page at /chat/<pid> (with window.zeusIntegrations, which posts each event to <state>/page-events-<pid>.jsonl),
//   a launch control socket that answers hello, state, and restart, and the launch record, and prints the `Zeus chat:` line.
// - With ZEUS_INTEGRATIONS_SOCKET, it connects to the broker as the launcher: hello, adapter-ticket before each Claude
//   start, launch-state after each change, and adapter-state.
// - It starts a child "Claude" process (claude.mjs), which starts the adapter (adapter.mjs, or the real
//   dist/integrations-mcp.mjs of ZEUS_EDITOR_DIST).
// - It writes the session record of the chat, whose window is the "Claude" process, into the test workspace, so that the
//   stub `scripts/zeus.py` answers the policy query. The project is the text of <state>/project when the session starts.
// - ZEUS_STUB_MODE=false-state sends a launch-state with a pid outside its tree (the broker must close the channel).
// Environment: ZEUS_STUB_STATE (a folder), ZEUS_EDITOR_STATE_DIR (the launch records), HOME (the workspace ~/Code/zeus).
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const state = process.env.ZEUS_STUB_STATE;
const workspace = path.join(os.homedir(), 'Code', 'zeus');
const socketPath = process.env.ZEUS_INTEGRATIONS_SOCKET || null;
const eu = process.argv.includes('--eu');
// The launcher keeps the variables in memory and gives them to no other child.
delete process.env.ZEUS_INTEGRATIONS_SOCKET;
delete process.env.ZEUS_INTEGRATIONS_PROTOCOL;
const log = (...parts) => fs.appendFileSync(path.join(state, 'launcher.log'), `${process.pid} ${parts.join(' ')}\n`);
log('start', JSON.stringify({eu, socket: Boolean(socketPath), args: process.argv.slice(2)}));

let sessionId = crypto.randomUUID();
let claude = null;
let terminalDraft = '';
const project = (() => { try { return fs.readFileSync(path.join(state, 'project'), 'utf8').trim() || null; } catch { return null; } })();

function writeRecord() {
  if (!claude) return;
  const folder = path.join(workspace, '.zeus', 'sessions');
  fs.mkdirSync(folder, {recursive: true});
  const file = path.join(folder, `${sessionId}.json`);
  let record = {};
  try { record = JSON.parse(fs.readFileSync(file, 'utf8')); } catch {}
  record.session_id = sessionId;
  record.window = {pid: claude.pid};
  record.mode = eu ? 'eu' : 'standard';
  if (project && !('project_id' in record)) record.project_id = project;
  fs.writeFileSync(file, JSON.stringify(record));
  fs.writeFileSync(path.join(state, `session-${process.pid}`), sessionId);
}

// Broker channel.
let broker = null;
let nextId = 1;
const pending = new Map();
function brokerRequest(message) {
  if (!broker) return Promise.resolve(null);
  const id = nextId++;
  broker.write(JSON.stringify({id, ...message}) + '\n');
  return new Promise((resolve) => pending.set(id, resolve));
}
function connectBroker() {
  return new Promise((resolve) => {
    if (!socketPath) { resolve(false); return; }
    const socket = net.createConnection(socketPath);
    let buffer = '';
    socket.setEncoding('utf8');
    socket.on('error', () => { log('broker-error'); broker = null; resolve(false); });
    socket.on('close', () => { log('broker-closed'); broker = null; for (const done of pending.values()) done(null); pending.clear(); });
    socket.on('data', (chunk) => {
      buffer += chunk;
      let end;
      while ((end = buffer.indexOf('\n')) !== -1) {
        const message = JSON.parse(buffer.slice(0, end));
        buffer = buffer.slice(end + 1);
        if (message.event) { log('event', message.event, message.reason || ''); continue; }
        pending.get(message.id)?.(message);
        pending.delete(message.id);
      }
    });
    socket.on('connect', async () => {
      broker = socket;
      const hello = await brokerRequest({op: 'hello', protocol: 1, role: 'launcher', launch: String(process.pid), client: {name: 'zeus', build: 1}});
      log('hello', hello?.ok ? 'ok' : JSON.stringify(hello?.error));
      fs.writeFileSync(path.join(state, `capabilities-${process.pid}`), JSON.stringify(hello?.result?.capabilities ?? null));
      resolve(Boolean(hello?.ok));
    });
  });
}

async function sendState() {
  const running = Boolean(claude && claude.exitCode === null);
  let pid = running ? claude.pid : null;
  if (process.env.ZEUS_STUB_MODE === 'false-state' && pid) pid = 1;
  const answer = await brokerRequest({op: 'launch-state', running, pid, sessionId: running ? sessionId : null});
  log('launch-state', pid, answer?.ok ? 'ok' : JSON.stringify(answer?.error ?? 'closed'));
}

// Starts "Claude" with a new ticket, as the launcher does before each Claude Code start.
async function startClaude() {
  let ticket = null;
  if (broker) {
    const answer = await brokerRequest({op: 'adapter-ticket'});
    ticket = answer?.result?.ticket ?? null;
  }
  const env = {...process.env, ZEUS_STUB_SESSION: sessionId};
  if (ticket) { env.ZEUS_STUB_TICKET = ticket; env.ZEUS_STUB_SOCKET = socketPath; }
  claude = spawn(process.execPath, [path.join(here, 'claude.mjs')], {env, stdio: 'ignore'});
  log('claude', claude.pid, ticket ? 'with-adapter' : 'no-adapter');
  fs.writeFileSync(path.join(state, `claude-${process.pid}`), String(claude.pid));
  writeRecord();
  await sendState();
  if (ticket) {
    const answer = await brokerRequest({op: 'adapter-state', state: process.env.ZEUS_STUB_ADAPTER_STATE || 'added', detail: process.env.ZEUS_STUB_ADAPTER_DETAIL || null});
    log('adapter-state', answer?.ok ? 'ok' : 'failed');
  }
}

async function stopClaude() {
  if (!claude) return;
  const old = claude;
  old.kill('SIGTERM');
  await new Promise((resolve) => (old.exitCode !== null ? resolve() : old.once('exit', resolve)));
  claude = null;
  await sendState();
}

// The chat page.
const page = () => `<!doctype html><html><head><meta charset="utf-8"><title>Zeus chat stub</title></head>
<body style="background:#0b0f14;color:#eee;font-family:sans-serif"><h1>Stub chat ${process.pid}</h1>
<textarea id="zeus-message"></textarea>
<script>
  window.zeusIntegrations = { onEvent(event) { fetch('/events', {method: 'POST', body: JSON.stringify(event)}); } };
  window.zeusApp = Object.assign(window.zeusApp || {}, { closeState: async () => ({safe_to_close: true, reason: 'idle'}) });
  window.webkit?.messageHandlers?.zeusApp?.postMessage('chat-ready');
  // The text of the message box, for the test of "Open in a new tab" (it must come back after the reopen).
  let reported = '';
  setInterval(() => {
    const value = document.getElementById('zeus-message').value;
    if (value && value !== reported) { reported = value; fetch('/draft', {method: 'POST', body: value}); }
  }, 300);
</script></body></html>`;
const server = http.createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/draft') {
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => { fs.writeFileSync(path.join(state, `draft-${process.pid}`), body); res.end('ok'); });
    return;
  }
  if (req.method === 'POST' && req.url === '/events') {
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => { fs.appendFileSync(path.join(state, `page-events-${process.pid}.jsonl`), body + '\n'); res.end('ok'); });
    return;
  }
  res.writeHead(200, {'content-type': 'text/html; charset=utf-8'});
  res.end(page());
});

// The launch control socket and record (zeus-editor packages/launcher/control.js).
const stateDir = process.env.ZEUS_EDITOR_STATE_DIR || path.join(os.homedir(), '.zeus-editor');
const launchRecord = path.join(stateDir, 'chat', 'launches', `${process.pid}.json`);
const controlPath = path.join(os.tmpdir(), `zeus-int-stub-${process.pid}.sock`);
const busyFile = path.join(state, `busy-${process.pid}`);
// With this file, the launcher does not answer `state`, as a launcher that is slow during a long turn.
const silentFile = path.join(state, `silent-${process.pid}`);
const launcherState = () => ({running: Boolean(claude), starting: false, restarting: false, sessionId, pid: claude?.pid ?? null,
  status: fs.existsSync(busyFile) ? 'busy' : 'idle', input: {present: true, empty: terminalDraft === '', draft: terminalDraft},
  dialog: null, spinner: null, mode: null, pending: [], exit: null});
const control = net.createServer((socket) => {
  let authed = false;
  let buffer = '';
  socket.setEncoding('utf8');
  socket.on('error', () => {});
  socket.on('data', async (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) !== -1) {
      const message = JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
      const reply = (value) => socket.write(JSON.stringify({id: message.id, ...value}) + '\n');
      if (!authed) {
        if (message.op === 'hello' && message.token === 'stub') { authed = true; reply({ok: true, result: launcherState()}); } else { reply({ok: false}); socket.destroy(); }
        continue;
      }
      if (message.op === 'state') { if (!fs.existsSync(silentFile)) reply({ok: true, result: launcherState()}); }
      else if (message.op === 'restart' && typeof message.resume === 'string' && fs.existsSync(path.join(state, 'resume-fails'))) {
        // With this file, a resume fails, as for a session that Claude Code can not open.
        log('restart', 'resume-failed');
        reply({ok: false, error: 'resume failed'});
      } else if (message.op === 'restart') {
        // With this file, a resume waits its number of seconds first, as a slow Claude Code start.
        const delay = Number((() => { try { return fs.readFileSync(path.join(state, 'resume-delay'), 'utf8'); } catch { return '0'; } })());
        if (typeof message.resume === 'string' && delay > 0) await new Promise((resolve) => setTimeout(resolve, delay * 1000));
        log('restart', typeof message.resume === 'string' ? 'resume' : 'new');
        if (typeof message.resume === 'string') sessionId = message.resume;
        terminalDraft = '';
        await stopClaude();
        await startClaude();
        reply({ok: true, result: launcherState()});
      } else reply({ok: false, error: 'unknown op'});
    }
  });
});

fs.rmSync(controlPath, {force: true});
await connectBroker();
control.listen(controlPath, () => server.listen(0, '127.0.0.1', async () => {
  fs.mkdirSync(path.dirname(launchRecord), {recursive: true});
  fs.writeFileSync(launchRecord, JSON.stringify({id: String(process.pid), token: 'stub', socket: controlPath, cwd: process.cwd(), pid: process.pid}));
  await startClaude();
  console.log(`Zeus chat: http://127.0.0.1:${server.address().port}/chat/${process.pid}#k=stub`);
}));

// Raw mode, as Claude Code's input box: each typed character comes at once, not only after a line end.
if (process.stdin.isTTY) process.stdin.setRawMode(true);
process.stdin.on('data', (data) => {
  for (const char of data.toString().replace(/\x1b\[20[01]~/g, '')) {
    if (char === '\r') terminalDraft = ''; else if (char === '\x15') terminalDraft = ''; else terminalDraft += char;
  }
  // The unsent text of the terminal, for the test of "Open in a new tab" (it must come back after the reopen).
  fs.writeFileSync(path.join(state, `terminal-draft-${process.pid}`), terminalDraft);
});
const stop = async (signal) => {
  log('stop', signal);
  claude?.kill('SIGTERM');
  server.close();
  control.close();
  fs.rmSync(launchRecord, {force: true});
  fs.rmSync(controlPath, {force: true});
  setTimeout(() => process.exit(0), 50);
};
process.on('SIGTERM', () => stop('SIGTERM'));
process.on('SIGHUP', () => stop('SIGHUP'));
