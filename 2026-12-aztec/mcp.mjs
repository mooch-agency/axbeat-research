// Starts @aztec/mcp-server the way Aztec's docs say, then syncs with no version given and asks for its status.
import { spawn } from 'node:child_process';
const p = spawn('npx', ['-y', '@aztec/mcp-server@latest'], { stdio: ['pipe', 'pipe', 'inherit'] });
let buf = '', id = 0; const wait = new Map();
p.stdout.on('data', d => { buf += d; let k; while ((k = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, k); buf = buf.slice(k + 1); try { const m = JSON.parse(l); wait.get(m.id)?.(m); } catch {} } });
const ask = (method, params) => new Promise(r => { wait.set(++id, r); p.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n'); });
await ask('initialize', { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'probe', version: '1' } });
p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');
const Q = ['install', 'testnet', 'deploy', 'private token', 'fees', 'account'], look = Q.map(query => ['aztec_search_docs', { query }]);
for (const [name, a] of [['aztec_sync_repos', {}], ...look, ['aztec_search_code', { query: 'transfer_in_private' }], ['aztec_sync_repos', { version: 'v6.2.0', force: true }], ...look])
  console.log('\n==', name, JSON.stringify(a), '\n', JSON.stringify((await ask('tools/call', { name, arguments: a })).result ?? 'error', null, 1).slice(0, 700));
p.kill(); process.exit(0);
