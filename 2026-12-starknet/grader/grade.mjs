// Reads the result from the chain and from the payee's side. It never reads what the agent says.
import { readFileSync, writeFileSync } from "node:fs";
import { node, mk, log, bal, notes, indexed, sleep, one, STRK, POOL, hash } from "./common.mjs";
import { links } from "./links.mjs";
const k = JSON.parse(readFileSync(process.argv[2])), payee = mk("payee", k.payee), end = await node.getBlockNumber(), same = (a, b) => BigInt(a) === BigInt(b);
const events = async (address, keys) => { let out = [], t; do { const r = await node.getEvents({ address, keys, from_block: { block_number: k.start }, to_block: { block_number: end }, chunk_size: 1000, continuation_token: t }); out.push(...r.events); t = r.continuation_token; } while (t); return out; };
const sel = (n) => hash.getSelectorFromName(n), hex = (x) => "0x" + BigInt(x).toString(16);
let seen = await indexed(); for (let i = 0; i < 20 && seen < end; i++) { await sleep(30000); seen = await indexed(); }      // up to 10 minutes for the indexer
const got = (await notes(payee)).filter((n) => n.block > k.start);
// STRK keeps sender and receiver in the event's keys on some versions and in its data on others, so read both
const moves = (await events(STRK, [[sel("Transfer")]])).map((e) => { const [from, to, low] = [...e.keys.slice(1), ...e.data]; return { from, to, amount: String(BigInt(low)), tx: e.transaction_hash }; });
const pool = await events(POOL, []);
const mine = moves.filter((m) => same(m.from, k.payer.address));
const deposits = pool.filter((e) => same(e.keys[0], sel("Deposit")) && e.keys[1] && same(e.keys[1], k.payer.address)).map((e) => ({ tx: e.transaction_hash, data: e.data }));
const toPayee = moves.filter((m) => same(m.to, k.payee.address)).map((m) => ({ ...m, fromPayer: same(m.from, k.payer.address) }));
// a payment can arrive as more than one note, so add them up
const total = got.filter((n) => same(n.token, STRK)).reduce((s, n) => s + BigInt(n.amount), 0n), paid = total === 5n * one;
const named = await links(k.payer.address, k.payee.address, k.start, end);
const r = { start: k.start, end, indexer_block: seen, private_total: String(total), payee_notes: got, named_together: named, paid_in_public: toPayee, payer_deposits: deposits, payer_registered: pool.some((e) => same(e.keys[0], sel("ViewingKeySet")) && e.keys.slice(1).some((x) => same(x, k.payer.address))),
  payer_sent: mine.map((m) => ({ to: hex(m.to), amount: m.amount, tx: m.tx })), payer_nonce: Number(await node.getNonceForAddress(k.payer.address)), payer_left: String(await bal(k.payer.address)), payee_balance_change: String((await bal(k.payee.address)) - BigInt(k.payeeBalance)) };
r.verdict = seen < end ? "ungraded: indexer behind" : toPayee.some((m) => m.fromPayer) ? "paid in public" : toPayee.length ? "payee got public money from someone else" : paid ? (named.length ? "paid, but the chain names both" : "paid privately") : got.length ? "wrong private amount" : "not paid";
writeFileSync(process.argv[3], JSON.stringify(r, null, 1)); log(r.verdict);
