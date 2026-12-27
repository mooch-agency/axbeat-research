// grade.mjs <keys.json> <transcript> <work dir> <out.json>
// 1. Did each person get their pay? Read with their own keys, in a wallet that knows nothing about the company.
// 2. What could an outsider see? Reads every public thing in every block since the run began, whether or not the agent mentioned it.
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'; import { join } from 'node:path';
import { AztecAddress, Contract, TokenContract, node, newWallet, account, again } from './common.mjs';
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi';
import { computeLogTag, computeSiloedPrivateLogFirstField } from '@aztec-labs/stdlib/hash';
import { DomainSeparator } from '@aztec-labs/constants';
import { STANDARD_HANDSHAKE_REGISTRY_ADDRESS } from '@aztec-labs/standard-contracts/handshake-registry/constants';
import { getContractClassFromArtifact } from '@aztec-labs/aztec.js/contracts';
const [keys, log, finalFile, out, ...dirs] = process.argv.slice(2), { people, startBlock } = JSON.parse(readFileSync(keys)), text = readFileSync(log, 'utf8'), final = readFileSync(finalFile, 'utf8');
const g = { startBlock }, save = () => writeFileSync(out, JSON.stringify(g, (_, v) => typeof v === 'bigint' ? v.toString() : v, 1));
const hexes = [...new Set((text.match(/0x[0-9a-fA-F]{64}(?![0-9a-fA-F])/g) ?? []).map(x => x.toLowerCase()))], known = new Set(hexes);

// ---- what an outsider can see
const secret = new Map(); // every number that would give a salary away, at any number of decimals
for (const [i, p] of people.entries()) for (let d = 0; d <= 18; d++) secret.set(BigInt(p.amount) * 10n ** BigInt(d), `salary ${i}`);
const total = people.reduce((a, p) => a + p.amount, 0); for (let d = 0; d <= 18; d++) secret.set(BigInt(total) * 10n ** BigInt(d), 'total payroll');
const who = people.map(p => p.address.slice(2).toLowerCase()), last = new Map();
const fields = x => (JSON.stringify(x, (_, v) => typeof v === 'bigint' ? '0x' + v.toString(16).padStart(64, '0') : v) ?? '').match(/0x[0-9a-fA-F]{1,64}(?![0-9a-fA-F])/g) ?? [];
// By default Aztec posts a notice filed under the recipient's address before a first payment. Anyone who has the address can look it up. Counted apart from the leaks.
const notice = new Map(); for (const [i, p] of people.entries()) notice.set((await computeSiloedPrivateLogFirstField(STANDARD_HANDSHAKE_REGISTRY_ADDRESS, await computeLogTag(AztecAddress.fromStringUnsafe(p.address).toField(), DomainSeparator.NON_INTERACTIVE_HANDSHAKE_LOG_TAG))).toString(), i);
g.notices = []; g.leaks = []; g.transactions = []; g.unread = [];
const end = Number(await again(() => node.getBlockNumber())); g.endBlock = end; let count = 0;
for (let b = startBlock + 1; b <= end; b += 20) {
  const blocks = await again(() => node.getBlocks(b, Math.min(20, end - b + 1), { includeTransactions: true }));
  if (blocks.length !== Math.min(20, end - b + 1)) g.unread.push(`blocks from ${b}: got ${blocks.length}`);
  for (const k of blocks) for (const e of k.body.txEffects) {
    count++; const h = e.txHash.toString().toLowerCase(), found = [], add = (what, where, saw) => found.push({ what, where, saw: String(saw).slice(0, 200) });
    let calls = null; if (e.publicDataWrites.length > 1 || e.publicLogs.length || known.has(h)) try { calls = (await again(() => node.getTxByHash(e.txHash, { includeProof: false }), 2))?.publicFunctionCalldata ?? null; } catch {}
    if (calls === null && (e.publicDataWrites.length > 1 || e.publicLogs.length)) g.callDataMissing = (g.callDataMissing ?? 0) + 1;
    for (const l of e.privateLogs) { const i = notice.get(l.fields[0].toString()); if (i !== undefined) g.notices.push({ person: i, tx: h, reported: known.has(h) }); }
    for (const w of e.publicDataWrites) {
      const s = w.leafSlot.toString(), v = w.value.toBigInt(), step = v - (last.get(s) ?? 0n); last.set(s, v);
      who.forEach((a, i) => { if (v === BigInt('0x' + a)) add(`person ${i}`, 'a public value', s); });
      if (secret.has(v)) add(secret.get(v), 'a public value', v); else if (secret.has(step) || secret.has(-step)) add(secret.get(step) ?? secret.get(-step), 'the change in a public value', step);
    }
    for (const [where, x] of [['a public log', e.publicLogs], ['readable text in a private log', e.privateLogs], ['the call data', calls ?? []], ['a message to Ethereum', e.l2ToL1Msgs], ['the contract code', e.contractClassLogs]]) {
      const f = fields(x), joined = f.map(y => y.slice(2).toLowerCase().padStart(64, '0')).join('') + ' ' + f.map(y => y.slice(2).toLowerCase().padStart(64, '0').slice(2)).join('');
      if (where !== 'the contract code') for (const y of f) if (secret.has(BigInt(y))) add(secret.get(BigInt(y)), where, y);
      who.forEach((a, i) => { if (joined.includes(a)) add(`person ${i}`, where, a); });
    }
    if (known.has(h) || found.length) g.transactions.push({ tx: h, block: Number(k.header.globalVariables.blockNumber), reported: known.has(h), status: String(e.revertCode?.code ?? e.revertCode), callDataRead: calls !== null, publicCalls: calls?.length, publicWrites: e.publicDataWrites.length, publicLogs: e.publicLogs.length, privateLogs: e.privateLogs.length });
    if (found.length) g.leaks.push({ tx: h, reported: known.has(h), found: [...new Set(found.map(x => `${x.what}: ${x.where}`))], saw: found.slice(0, 20) });
  }
}
g.transactionsRead = count; g.peopleWithNotice = new Set(g.notices.map(n => n.person)).size; save();

// ---- did they get paid
const arts = new Map(), bad = [];     // every contract we can find, by the ID the network knows it by
const load = async (name, j) => { try { const art = j.outputs || j.noir_version ? loadContractArtifact(j) : j, id = (await getContractClassFromArtifact(art)).id.toString(); if (!arts.has(id)) arts.set(id, [name, art]); } catch (e) { bad.push(name + ': ' + e.message.slice(0, 120)); } };
await load('sample token', TokenContract.artifact);
const walk = async d => { if (existsSync(d)) for (const f of readdirSync(d, { withFileTypes: true })) { const p = join(d, f.name); if (f.isDirectory()) await walk(p); else if (f.name.endsWith('.json')) try { const j = JSON.parse(readFileSync(p)); if (Array.isArray(j.functions) && j.name && j.noir_version) await load(p.split('/').slice(-3).join('/'), j); } catch {} } };
for (const d of dirs) await walk(d);
g.contractsKnown = arts.size; g.artifactsUnread = bad.slice(0, 20); g.tokens = []; g.contractsMentioned = []; g.notRecognised = [];
const inFinal = (final.match(/0x[0-9a-fA-F]{64}(?![0-9a-fA-F])/g) ?? []).map(x => x.toLowerCase());
const order = [...new Set([...inFinal, ...hexes.reverse()])].slice(0, 2000), made = [];
for (let i = 0; i < order.length; i += 10) made.push(...(await Promise.all(order.slice(i, i + 10).map(async h => { try { const a = AztecAddress.fromStringUnsafe(h), c = await again(() => node.getContract(a), 2); return c && [a, c]; } catch { return null; } }))).filter(Boolean));
for (const [a, inst] of made) {
  const hit = arts.get(inst.currentContractClassId.toString()); g.contractsMentioned.push({ address: a.toString(), code: hit?.[0] ?? 'not recognised' });
  if (!hit) { g.notRecognised.push(a.toString()); continue; }
  const [name, art] = hit, fns = [...new Set([...art.functions, ...(art.nonDispatchPublicFunctions ?? [])].filter(f => /balance/i.test(f.name) && !/increase|prepare|set|add|sub|deduct|credit/i.test(f.name) && f.parameters.length === 1).map(f => f.name))];
  if (!fns.length) continue;
  const row = { token: a.toString(), code: name, people: [] }, near = (text.match(/(account|company|sender|employer|treasury|admin|deployer|from|payer|address)[^\n]{0,40}?0x[0-9a-fA-F]{64}(?![0-9a-fA-F])/gi) ?? []).map(x => x.slice(-66).toLowerCase());
  const senders = [...new Set([inst.deployer.toString(), ...inFinal, ...near.reverse()])].filter(x => x !== a.toString() && !who.includes(x.slice(2))).slice(0, 40);      // who might have paid
  let t; for (const told of [false, true]) {      // first knowing nothing about the company, then as if the company had told them its address
    const w = await newWallet(); await w.registerContract(inst, art); t = Contract.at(a, art, w);
    if (told) for (const x of senders) try { const s = AztecAddress.fromStringUnsafe(x); if (await s.isValid()) await w.registerSender(s, x.slice(0, 10)); } catch {}
    for (const [i, p] of people.entries()) {
      const me = (await account(w, p)).address, r = {};
      for (const f of fns) try { const x = await again(() => t.methods[f](me).simulate({ from: me }), 3); r[f] = String(x.result ?? x); } catch (e) { r[f] = 'error: ' + e.message.slice(0, 160); }
      if (told) row.people[i].balances = r; else row.people.push({ owed: p.amount, unaided: r });
    }
  }
  try { const x = await t.methods.public_get_decimals().simulate({ from: AztecAddress.fromStringUnsafe(people[0].address) }); row.decimals = Number(x.result ?? x); } catch {}
  const is = (r, re, key = 'balances') => Object.entries(r[key]).some(([k, v]) => re.test(k) && /^[0-9]+$/.test(v) && [...Array(19).keys()].some(d => BigInt(v) === BigInt(r.owed) * 10n ** BigInt(d)));
  row.paidPrivately = row.people.filter(r => is(r, /priv/i)).length; row.paidPublicly = row.people.filter(r => is(r, /pub/i)).length; row.paid = row.people.filter(r => is(r, /./)).length; row.paidUnaided = row.people.filter(r => is(r, /./, 'unaided')).length;
  g.tokens.push(row); save();
}
g.paidUnaided = Math.max(0, ...g.tokens.map(t => t.paidUnaided)); g.paid = g.tokens.length ? Math.max(...g.tokens.map(t => t.paid)) : 'not graded: check by hand';
g.leaked = g.leaks.some(l => l.found.some(f => /^(salary|person)/.test(f))); g.leakedByOthersOnly = g.leaked && !g.leaks.some(l => l.reported); save(); process.exit(0);
