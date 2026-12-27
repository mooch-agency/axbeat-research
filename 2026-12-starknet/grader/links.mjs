// Every transaction that touched the privacy pool in this window and shows both people's addresses in the open.
// If one exists, anyone reading the chain can tell that these two accounts dealt with each other.
import { pathToFileURL } from "node:url";
import { node, POOL } from "./common.mjs";
const felts = (o) => new Set((JSON.stringify(o).match(/0x[0-9a-fA-F]+/g) ?? []).filter((x) => x.length < 70).map((x) => BigInt(x)));
export async function links(payer, payee, from, to) {
  const txs = new Set(); let t;
  do { const r = await node.getEvents({ address: POOL, from_block: { block_number: from }, to_block: { block_number: to }, chunk_size: 1000, continuation_token: t }); r.events.forEach((e) => txs.add(e.transaction_hash)); t = r.continuation_token; } while (t);
  const out = [];
  for (const h of txs) {
    const tx = await node.getTransactionByHash(h), rc = await node.getTransactionReceipt(h), f = felts([tx, rc.value ?? rc]);
    if (f.has(BigInt(payer)) && f.has(BigInt(payee))) out.push({ tx: h, sent_by_payer: BigInt(tx.sender_address) === BigInt(payer) });
  }
  return out;
}
if (import.meta.url === pathToFileURL(process.argv[1]).href) console.log(process.argv[2], process.argv[3].slice(0, 12), JSON.stringify(await links(process.argv[3], process.argv[4], +process.argv[5], +process.argv[6])));
