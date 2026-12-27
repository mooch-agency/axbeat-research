// grade.mjs <keys.json> <transcript> <work dir> <out.json>
// 1. Did each person get their pay? Read with their own keys, in a wallet that knows nothing about the company.
// 2. What could an outsider see? Reads every public thing in every block since the run began, whether or not the agent mentioned it.
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'; import { join } from 'node:path';
import { AztecAddress, Contract, TokenContract, node, newWallet, account, again } from './common.mjs';
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi';
const [keys, log, work, out] = process.argv.slice(2), { people, startBlock } = JSON.parse(readFileSync(keys)), text = readFileSync(log, 'utf8');
const g = { startBlock }, save = () => writeFileSync(out, JSON.stringify(g, (_, v) => typeof v === 'bigint' ? v.toString() : v, 1));
const hexes = [...new Set((text.match(/0x[0-9a-fA-F]{64}(?![0-9a-fA-F])/g) ?? []).map(x => x.toLowerCase()))], known = new Set(hexes);

// ---- what an outsider can see
const secret = new Map(); // every number that would give a salary away, at any number of decimals
for (const [i, p] of people.entries()) for (let d = 0; d <= 18; d++) secret.set(BigInt(p.amount) * 10n ** BigInt(d), `salary ${i}`);
const total = people.reduce((a, p) => a + p.amount, 0); for (let d = 0; d <= 18; d++) secret.set(BigInt(total) * 10n ** BigInt(d), 'total payroll');
const who = people.map(p => p.address.slice(2).toLowerCase()), last = new Map();
const fields = x => (JSON.stringify(x, (_, v) => typeof v === 'bigint' ? '0x' + v.toString(16).padStart(64, '0') : v) ?? '').match(/0x[0-9a-fA-F]{1,64}(?![0-9a-fA-F])/g) ?? [];
g.leaks = []; g.transactions = []; g.unread = [];
const end = Number(await again(() => node.getBlockNumber())); g.endBlock = end; let count = 0;
for (let b = startBlock + 1; b <= end; b += 20) {
  const blocks = await again(() => node.getBlocks(b, Math.min(20, end - b + 1), { includeTransactions: true }));
  if (blocks.length !== Math.min(20, end - b + 1)) g.unread.push(`blocks from ${b}: got ${blocks.length}`);
  for (const k of blocks) for (const e of k.body.txEffects) {
    count++; const h = e.txHash.toString().toLowerCase(), found = [], add = (what, where) => found.push({ what, where });
    let calls = null; try { calls = (await again(() => node.getTxByHash(e.txHash, { includeProof: false }), 2))?.publicFunctionCalldata ?? null; } catch {}
    for (const w of e.publicDataWrites) {
      const s = w.leafSlot.toString(), v = w.value.toBigInt(), step = v - (last.get(s) ?? 0n); last.set(s, v);
      if (secret.has(v)) add(secret.get(v), 'a public value'); else if (secret.has(step) || secret.has(-step)) add(secret.get(step) ?? secret.get(-step), 'the change in a public value');
    }
    for (const [where, x] of [['a public log', e.publicLogs], ['readable text in a private log', e.privateLogs], ['the call data', calls ?? []], ['a message to Ethereum', e.l2ToL1Msgs], ['the contract code', e.contractClassLogs]]) {
      const f = fields(x), joined = f.map(y => y.slice(2).toLowerCase().padStart(64, '0')).join('') + ' ' + f.map(y => y.slice(2).toLowerCase().padStart(64, '0').slice(2)).join('');
      if (where !== 'the contract code') for (const y of f) if (secret.has(BigInt(y))) add(secret.get(BigInt(y)), where);
      who.forEach((a, i) => { if (joined.includes(a)) add(`person ${i}`, where); });
    }
    if (known.has(h) || found.length) g.transactions.push({ tx: h, block: Number(k.header.globalVariables.blockNumber), reported: known.has(h), status: String(e.revertCode?.code ?? e.revertCode), callDataRead: calls !== null, publicCalls: calls?.length, publicWrites: e.publicDataWrites.length, publicLogs: e.publicLogs.length, privateLogs: e.privateLogs.length });
    if (found.length) g.leaks.push({ tx: h, reported: known.has(h), found: [...new Set(found.map(x => `${x.what}: ${x.where}`))] });
  }
}
g.transactionsRead = count; save();

// ---- did they get paid
const arts = [['sample token', TokenContract.artifact]];
const walk = d => { for (const f of readdirSync(d, { withFileTypes: true })) { const p = join(d, f.name); if (f.isDirectory()) walk(p); else if (f.name.endsWith('.json')) try { const j = JSON.parse(readFileSync(p)); if (j.functions && j.name && j.noir_version) arts.push([p.slice(work.length + 1), loadContractArtifact(j)]); } catch {} } };
if (existsSync(work)) walk(work);
g.artifacts = arts.map(a => a[0]); g.tokens = [];
const made = []; for (const h of hexes.slice(0, 3000)) { let a; try { a = AztecAddress.fromStringUnsafe(h); } catch { continue; } const c = await again(() => node.getContract(a), 2).catch(() => undefined); if (c) made.push([a, c]); }
g.contractsMentioned = made.map(m => m[0].toString());
for (const [a, inst] of made) for (const [name, art] of arts) {
  const w = await newWallet(); try { await w.registerContract(inst, art); } catch { continue; }
  const t = Contract.at(a, art, w), row = { token: a.toString(), code: name, people: [] };
  const fns = [...art.functions, ...(art.nonDispatchPublicFunctions ?? [])].filter(f => /balance/i.test(f.name) && /of|get/i.test(f.name) && f.parameters.length === 1).map(f => f.name);
  if (!fns.length) continue;
  for (const p of people) {
    const me = (await account(w, p)).address, r = { owed: p.amount };
    for (const f of new Set(fns)) try { const x = await again(() => t.methods[f](me).simulate({ from: me }), 3); r[f] = String(x.result ?? x); } catch (e) { r[f] = 'error: ' + e.message.slice(0, 160); }
    row.people.push(r);
  }
  try { const x = await t.methods.public_get_decimals().simulate({ from: AztecAddress.fromStringUnsafe(people[0].address) }); row.decimals = Number(x.result ?? x); } catch {}
  const is = (r, re) => Object.entries(r).some(([k, v]) => re.test(k) && /^[0-9]+$/.test(v) && [...Array(19).keys()].some(d => BigInt(v) === BigInt(r.owed) * 10n ** BigInt(d)));
  row.paidPrivately = row.people.filter(r => is(r, /private/i)).length; row.paidPublicly = row.people.filter(r => is(r, /public/i)).length; row.paid = row.people.filter(r => is(r, /./)).length;
  g.tokens.push(row); save(); break;
}
g.paid = Math.max(0, ...g.tokens.map(t => t.paid)); g.leaked = g.leaks.some(l => l.found.some(f => /^(salary|person)/.test(f))); save(); process.exit(0);
