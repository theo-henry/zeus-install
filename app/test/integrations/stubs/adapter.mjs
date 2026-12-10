// The stub MCP adapter of the integration tests: the same broker IPC as zeus-editor's dist/integrations-mcp.mjs
// (docs/integrations.md, "MCP adapter"), with a small MCP stdio server. It reads only ZEUS_INTEGRATIONS_SOCKET and
// ZEUS_INTEGRATIONS_TICKET. One more method for the tests, `zeus-test/raw`, sends params.message to the broker as it is.
import fs from 'node:fs';
import net from 'node:net';
import readline from 'node:readline';

const socketPath = process.env.ZEUS_INTEGRATIONS_SOCKET;
const ticket = process.env.ZEUS_INTEGRATIONS_TICKET;
let broker = null;
let capabilities = {};
let helloError = ticket ? null : 'not-in-zeus-app';
let nextId = 2;
// A test sets an older adapter build in a file beside the broker socket (the first build with the Microsoft tools is 186).
const adapterBuild = () => {
  try { return Number(fs.readFileSync(`${socketPath.replace(/[^/]*$/, '')}adapter-build-test`, 'utf8').trim()) || 186; } catch { return 186; }
};
const pending = new Map();

function brokerRequest(message) {
  if (!broker) return Promise.resolve({ok: false, error: {code: 'broker-unavailable', message: 'The Zeus app is not available. Use a chat tab of the Zeus app.'}});
  const id = nextId++;
  broker.write(JSON.stringify({...message, id}) + '\n');
  return new Promise((resolve) => pending.set(id, resolve));
}

function connectOnce() {
  return new Promise((resolve) => {
    const socket = net.createConnection(socketPath);
    let buffer = '';
    let settled = false;
    socket.setEncoding('utf8');
    socket.on('error', () => { if (!settled) { settled = true; resolve({code: 'broker-unavailable'}); } });
    socket.on('close', () => {
      if (broker === socket) broker = null;
      for (const done of pending.values()) done({ok: false, error: {code: 'broker-unavailable', message: 'The Zeus app is not available. Use a chat tab of the Zeus app.'}});
      pending.clear();
      if (!settled) { settled = true; resolve({code: 'broker-unavailable'}); }
    });
    socket.on('data', (chunk) => {
      buffer += chunk;
      let end;
      while ((end = buffer.indexOf('\n')) !== -1) {
        const message = JSON.parse(buffer.slice(0, end));
        buffer = buffer.slice(end + 1);
        if (message.event) continue;
        if (message.id === 1 && !settled) {
          settled = true;
          if (message.ok) { broker = socket; capabilities = message.result.capabilities || {}; resolve(null); } else resolve(message.error);
          continue;
        }
        pending.get(message.id)?.(message);
        pending.delete(message.id);
      }
    });
    socket.on('connect', () => socket.write(JSON.stringify({id: 1, op: 'hello', protocol: 1, role: 'adapter', ticket, client: {name: 'zeus-integrations-mcp', build: adapterBuild()}}) + '\n'));
  });
}

const ready = (async () => {
  if (!ticket || !socketPath) return;
  for (const wait of [0, 1000, 2000, 4000]) {
    if (wait) await new Promise((resolve) => setTimeout(resolve, wait));
    const error = await connectOnce();
    if (!error) { helloError = null; return; }
    helloError = error.code;
    if (error.code !== 'try-again' && error.code !== 'broker-unavailable') return;
  }
})();

const lead = {list_connections: 'Zeus could not list the connections', jira_get_issue: 'Zeus could not read the Jira issue', jira_search: 'Zeus could not search Jira',
  confluence_get_page: 'Zeus could not read the Confluence page', confluence_search: 'Zeus could not search Confluence',
  sharepoint_search: 'Zeus could not search SharePoint', sharepoint_get_file: 'Zeus could not read the SharePoint file'};
const tools = () => {
  const list = [{name: 'list_connections', inputSchema: {type: 'object', additionalProperties: false, properties: {}}}];
  if (!helloError && (capabilities['jira.read'] || 0) >= 1) {
    list.push({name: 'jira_get_issue', inputSchema: {type: 'object'}}, {name: 'jira_search', inputSchema: {type: 'object'}});
  }
  if (!helloError && (capabilities['confluence.read'] || 0) >= 1) {
    list.push({name: 'confluence_get_page', inputSchema: {type: 'object'}}, {name: 'confluence_search', inputSchema: {type: 'object'}});
  }
  if (!helloError && (capabilities['sharepoint.read'] || 0) >= 1) {
    list.push({name: 'sharepoint_search', inputSchema: {type: 'object'}}, {name: 'sharepoint_get_file', inputSchema: {type: 'object'}});
  }
  return list;
};

function errorResult(tool, error) {
  const detail = {code: error.code, message: error.message};
  for (const key of ['reason', 'field', 'retryAfter']) if (error[key] !== undefined) detail[key] = error[key];
  return {isError: true, content: [{type: 'text', text: `${lead[tool] || 'Zeus could not use the integration'}: ${error.message}\n${JSON.stringify({error: detail})}`}]};
}

async function handle(message) {
  const {method, params = {}} = message;
  if (method === 'initialize') return {protocolVersion: params.protocolVersion || '2025-06-18', capabilities: {tools: {}}, serverInfo: {name: 'zeus-integrations', version: 'stub'}};
  await ready;
  if (method === 'tools/list') return {tools: tools()};
  if (method === 'zeus-test/raw') return await brokerRequest(params.message);
  if (method === 'zeus-test/state') return {helloError, capabilities};
  if (method !== 'tools/call') return null;
  const {name, arguments: args = {}} = params;
  if (name === 'list_connections') {
    if (helloError) {
      const messages = {'not-in-zeus-app': 'Integrations work only in a chat tab of the Zeus app.'};
      const result = {available: false, reason: helloError, message: messages[helloError] || 'The Zeus app is not available. Use a chat tab of the Zeus app.', project: null, connections: []};
      return {structuredContent: result, content: [{type: 'text', text: JSON.stringify(result)}]};
    }
    const answer = await brokerRequest({op: 'list'});
    if (!answer.ok) return errorResult(name, answer.error);
    return {structuredContent: answer.result, content: [{type: 'text', text: JSON.stringify(answer.result)}]};
  }
  if (!tools().some((tool) => tool.name === name)) return errorResult(name, {code: 'unknown-tool', message: 'Zeus has no such integration tool.'});
  const answer = await brokerRequest({op: 'call', tool: name, arguments: args});
  if (!answer.ok) return errorResult(name, answer.error);
  const text = JSON.stringify(answer.result);
  if (text.length > 40000) return errorResult(name, {code: 'provider-error', message: 'Atlassian gave an error.'});
  return {structuredContent: answer.result, content: [{type: 'text', text}]};
}

readline.createInterface({input: process.stdin}).on('line', async (line) => {
  let message;
  try { message = JSON.parse(line); } catch { return; }
  if (message.id === undefined) return;
  const result = await handle(message);
  process.stdout.write(JSON.stringify(result === null ? {jsonrpc: '2.0', id: message.id, error: {code: -32601, message: 'unknown method'}}
    : {jsonrpc: '2.0', id: message.id, result}) + '\n');
});
