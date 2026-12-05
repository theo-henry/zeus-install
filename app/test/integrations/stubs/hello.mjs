// One adapter hello to the broker, for the negative tests: node hello.mjs <socket> <ticket>. Prints the broker's answer.
import net from 'node:net';

const [socketPath, ticket] = process.argv.slice(2);
const socket = net.createConnection(socketPath);
let buffer = '';
const finish = (value) => { process.stdout.write(JSON.stringify(value)); process.exit(0); };
socket.setEncoding('utf8');
socket.on('error', () => finish({error: 'connect'}));
socket.on('data', (chunk) => {
  buffer += chunk;
  const end = buffer.indexOf('\n');
  if (end !== -1) finish(JSON.parse(buffer.slice(0, end)));
});
socket.on('connect', () => socket.write(JSON.stringify({id: 1, op: 'hello', protocol: 1, role: 'adapter', ticket, client: {name: 'test', build: 1}}) + '\n'));
setTimeout(() => finish({error: 'timeout'}), 10000);
