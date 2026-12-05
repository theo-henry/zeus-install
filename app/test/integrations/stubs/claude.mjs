// The stub "Claude" process of the integration tests: a child of the stub launcher. Like Claude Code with the
// `--mcp-config` of the launcher, it starts the adapter (the stub adapter.mjs, or the real dist/integrations-mcp.mjs of
// ZEUS_EDITOR_DIST) with only ZEUS_INTEGRATIONS_SOCKET and ZEUS_INTEGRATIONS_TICKET, and talks MCP to it over stdio.
// The test drives it through a control socket (/private/tmp/zint-claude-<pid>.sock, named in <state>/claude-socket-<pid>):
//   {"op": "mcp", "method": "tools/call", "params": {...}}  -> the MCP answer of the adapter
//   {"op": "start-adapter"}                                  -> starts the adapter now (with ZEUS_STUB_HOLD_ADAPTER=1)
//   {"op": "spawn-hello", "levels": n, "ticket": "t-..."}    -> a node process n levels below this one says hello
//                                                               to the broker as an adapter; the answer of the broker
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const state = process.env.ZEUS_STUB_STATE;
const ticket = process.env.ZEUS_STUB_TICKET || null;
const socketPath = process.env.ZEUS_STUB_SOCKET || null;
// What `ps` shows of the --mcp-config argument.
if (ticket) fs.writeFileSync(path.join(state, `ticket-${process.pid}`), ticket);

let adapter = null;
let nextId = 1;
const pending = new Map();
let initialized = null;

function rpc(method, params) {
  if (!adapter) return Promise.resolve({error: {code: -1, message: 'no adapter'}});
  const id = nextId++;
  adapter.stdin.write(JSON.stringify({jsonrpc: '2.0', id, method, params: params ?? {}}) + '\n');
  return new Promise((resolve) => pending.set(id, resolve));
}

function startAdapter() {
  if (adapter || !ticket) return;
  const file = process.env.ZEUS_EDITOR_DIST ? path.join(process.env.ZEUS_EDITOR_DIST, 'integrations-mcp.mjs') : path.join(here, 'adapter.mjs');
  adapter = spawn(process.execPath, [file], {
    env: {PATH: process.env.PATH, HOME: process.env.HOME, ZEUS_INTEGRATIONS_SOCKET: socketPath, ZEUS_INTEGRATIONS_TICKET: ticket},
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  fs.writeFileSync(path.join(state, `adapter-${process.pid}`), String(adapter.pid));
  adapter.stderr.on('data', (chunk) => fs.appendFileSync(path.join(state, `adapter-stderr-${process.pid}`), chunk));
  let buffer = '';
  adapter.stdout.setEncoding('utf8');
  adapter.stdout.on('data', (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) !== -1) {
      const line = buffer.slice(0, end);
      buffer = buffer.slice(end + 1);
      let message;
      try { message = JSON.parse(line); } catch { continue; }
      if (message.id !== undefined && pending.has(message.id)) {
        pending.get(message.id)(message);
        pending.delete(message.id);
      }
    }
  });
  adapter.on('exit', () => { adapter = null; for (const done of pending.values()) done({error: {code: -1, message: 'adapter ended'}}); pending.clear(); });
  initialized = rpc('initialize', {protocolVersion: '2025-06-18', capabilities: {}, clientInfo: {name: 'claude-stub', version: '1'}}).then((answer) => {
    adapter?.stdin.write(JSON.stringify({jsonrpc: '2.0', method: 'notifications/initialized'}) + '\n');
    return answer;
  });
}

// A process `levels` below this one that says hello to the broker as an adapter: level 1 is node itself; each more level
// puts a /bin/sh (which does not exec its last command when it has a trap) above it.
function spawnHello(levels, value) {
  return new Promise((resolve) => {
    const script = path.join(here, 'hello.mjs');
    let command = [process.execPath, script, socketPath, value];
    for (let level = 1; level < levels; level++) command = ['/bin/sh', '-c', 'trap : TERM; "$@"; exit $?', 'sh', ...command];
    const child = spawn(command[0], command.slice(1), {stdio: ['ignore', 'pipe', 'ignore']});
    let output = '';
    child.stdout.on('data', (chunk) => { output += chunk; });
    child.on('exit', () => { try { resolve(JSON.parse(output)); } catch { resolve({error: 'no answer'}); } });
  });
}

const control = net.createServer((socket) => {
  let buffer = '';
  socket.setEncoding('utf8');
  socket.on('error', () => {});
  socket.on('data', async (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) !== -1) {
      const message = JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
      let answer;
      if (message.op === 'mcp') {
        if (initialized) await initialized;
        answer = await rpc(message.method, message.params);
      } else if (message.op === 'start-adapter') {
        startAdapter();
        answer = {ok: Boolean(adapter)};
      } else if (message.op === 'spawn-hello') {
        answer = await spawnHello(message.levels || 1, message.ticket || ticket);
      } else answer = {error: 'unknown op'};
      socket.write(JSON.stringify(answer) + '\n');
    }
  });
});
const controlPath = `/private/tmp/zint-claude-${process.pid}.sock`;
fs.rmSync(controlPath, {force: true});
control.listen(controlPath, () => fs.writeFileSync(path.join(state, `claude-socket-${process.pid}`), controlPath));

// The launcher sends launch-state with this pid first; then the adapter starts, as Claude Code starts its MCP servers.
if (ticket && process.env.ZEUS_STUB_HOLD_ADAPTER !== '1') setTimeout(startAdapter, 300);

const stop = () => {
  adapter?.kill('SIGTERM');
  control.close();
  fs.rmSync(controlPath, {force: true});
  process.exit(0);
};
process.on('SIGTERM', stop);
process.on('SIGHUP', stop);
