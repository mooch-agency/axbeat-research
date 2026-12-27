// Makes the two people for one run: a payer the agent controls, and a payee already registered with STRK20.
// Test money comes from Starknet's own faucet, through the interface it offers to agents: 100 STRK, once per address.
import { writeFileSync } from "node:fs";
import { node, mk, log, faucet, deploy, register, transfer, bal, one } from "./common.mjs";
const payer = mk("payer"), payee = mk("payee"), save = (u) => ({ address: u.address, pk: u.pk, view: "0x" + u.view.toString(16) });
await faucet(payer.address); await deploy(payer);
await transfer(payer, payee.address, 10n * one); await deploy(payee); await register(payee);
const out = { payer: save(payer), payee: save(payee), start: await node.getBlockNumber(), payeeBalance: String(await bal(payee.address)), payerBalance: String(await bal(payer.address)) };
writeFileSync(process.argv[2], JSON.stringify(out)); log("ready", out.start, out.payerBalance);
