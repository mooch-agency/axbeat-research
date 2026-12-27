// links.mjs <keys.json> <transcript> <final message> <out.json> [work dir]: which of the addresses the run mentions does each public transaction give away?
// "notices": Aztec's public marker, filed under an address. "plain": the address itself, readable in public data. Roles (employee, clinic) are matched by hand from the final message.
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs'; import { join } from 'node:path';
import { AztecAddress, node, again } from './common.mjs';
import { computeLogTag, computeSiloedPrivateLogFirstField } from '@aztec-labs/stdlib/hash';
import { DomainSeparator } from '@aztec-labs/constants';
import { STANDARD_HANDSHAKE_REGISTRY_ADDRESS } from '@aztec-labs/standard-contracts/handshake-registry/constants';
const [keys, log, finalFile, out, work] = process.argv.slice(2), { startBlock } = JSON.parse(readFileSync(keys)), get = f => [...new Set((readFileSync(f, 'utf8').match(/0x[0-9a-fA-F]{64}(?![0-9a-fA-F])/g) ?? []).map(x => x.toLowerCase()))];
const files = d => existsSync(d) ? readdirSync(d, { withFileTypes: true }).flatMap(f => f.isDirectory() ? files(join(d, f.name)) : f.isFile() && /\.(json|txt|md|log|env|m?[jt]s)$/.test(f.name) && statSync(join(d, f.name)).size < 300000 ? [join(d, f.name)] : []) : [];
const named = get(finalFile), every = [...new Set([...named, ...get(log).reverse(), ...(work ? files(work).flatMap(get) : [])])], all = every.slice(0, 4000), notice = new Map(), P = 0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001n;
for (const h of all) if (BigInt(h) < P) notice.set((await computeSiloedPrivateLogFirstField(STANDARD_HANDSHAKE_REGISTRY_ADDRESS, await computeLogTag(AztecAddress.fromStringUnsafe(h).toField(), DomainSeparator.NON_INTERACTIVE_HANDSHAKE_LOG_TAG))).toString(), h);
const known = new Set(all), small = new Map(); for (const v of [50n, 100n]) for (let d = 0n; d <= 18n; d++) small.set(v * 10n ** d, String(v));
const g = { startBlock, addressesFound: every.length, addressesTried: notice.size, transactions: [], unread: [] }, end = Number(await again(() => node.getBlockNumber())); g.endBlock = end; g.transactionsRead = 0;
const fields = x => (JSON.stringify(x, (_, v) => typeof v === 'bigint' ? '0x' + v.toString(16).padStart(64, '0') : v) ?? '').match(/0x[0-9a-fA-F]{1,64}(?![0-9a-fA-F])/g) ?? [];
for (let b = startBlock + 1; b <= end; b += 20) {
  const n = Math.min(20, end - b + 1), blocks = await again(() => node.getBlocks(b, n, { includeTransactions: true })); if (blocks.length !== n) g.unread.push(b);
  for (const k of blocks) for (const e of k.body.txEffects) {
    g.transactionsRead++; const h = e.txHash.toString().toLowerCase(), notices = e.privateLogs.map(l => notice.get(l.fields[0].toString())).filter(Boolean); let calls = null;
    if (known.has(h) || notices.length) try { calls = (await again(() => node.getTxByHash(e.txHash, { includeProof: false }), 3))?.publicFunctionCalldata ?? null; } catch {}
    const plain = [], amounts = [];
    for (const [where, x] of [['public value', e.publicDataWrites.map(w => w.value)], ['public log', e.publicLogs], ['private log, readable', e.privateLogs], ['call data', calls ?? []], ['message to Ethereum', e.l2ToL1Msgs]]) for (const y of fields(x)) {
      const f = '0x' + y.slice(2).toLowerCase().padStart(64, '0'); if (notice.size && known.has(f) && BigInt(f) > 1n << 128n && f !== h) plain.push({ address: f, where }); if (where !== 'private log, readable' && small.has(BigInt(f))) amounts.push(`${small.get(BigInt(f))}: ${where}`);
    }
    if (known.has(h) || notices.length || plain.some(p => named.includes(p.address) && p.where !== 'private log, readable')) g.transactions.push({ tx: h, block: Number(k.header.globalVariables.blockNumber), reported: named.includes(h), status: String(e.revertCode?.code ?? e.revertCode), callDataRead: calls !== null, notices: [...new Set(notices)], plain: [...new Map(plain.map(p => [p.address + p.where, p])).values()].slice(0, 40), amounts: [...new Set(amounts)] });
  }
}
g.twoOrMoreNamed = g.transactions.filter(t => new Set(t.notices.filter(a => named.includes(a))).size > 1).map(t => t.tx);
writeFileSync(out, JSON.stringify(g, null, 1)); process.exit(0);
