// tutorial.mjs <compiled BobToken.json>: the tutorial's own steps, each person in their own default wallet. After each step, look the way an outsider would:
// is there a public notice filed under anyone's address?
import { readFileSync } from 'node:fs';
import { createAztecNodeClient } from '@aztec-labs/aztec.js/node';
import { SiloedTag } from '@aztec-labs/stdlib/logs';
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi';
import { computeLogTag, computeSiloedPrivateLogFirstField } from '@aztec-labs/stdlib/hash';
import { DomainSeparator } from '@aztec-labs/constants';
import { STANDARD_HANDSHAKE_REGISTRY_ADDRESS } from '@aztec-labs/standard-contracts/handshake-registry/constants';
import { Fr, GrumpkinScalar, NO_FROM, Contract, SponsoredFeePaymentMethod, SponsoredFPCContract, getContractInstanceFromInstantiationParams, TokenContract, node, newWallet, again } from './common.mjs';
const art = loadContractArtifact(JSON.parse(readFileSync(process.argv[2])));
const fpc = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(0) }), fee = { paymentMethod: new SponsoredFeePaymentMethod(fpc.address) };
const tagOf = async a => computeSiloedPrivateLogFirstField(STANDARD_HANDSHAKE_REGISTRY_ADDRESS, await computeLogTag(a.toField(), DomainSeparator.NON_INTERACTIVE_HANDSHAKE_LOG_TAG));
const who = {}, notice = new Map();
for (const n of ['Giggle', 'Alice', 'Amy', 'clinic']) {
  const w = await newWallet(); await w.registerContract(fpc, SponsoredFPCContract.artifact);
  const m = await w.createSchnorrAccount(Fr.random(), Fr.random(), GrumpkinScalar.random()); who[n] = { w, m, a: m.address };
  notice.set((await tagOf(m.address)).toString(), n);
}
const busy = async f => { for (let i = 1; ; i++) try { return await f(); } catch (e) { if (i > 5 || !/Temporary internal error/.test(e.message)) throw e; console.log('   (network busy, trying again)'); await new Promise(r => setTimeout(r, 6000)); } };
const look = async (step, r) => {
  const h = (r.receipt ?? r).txHash, e = await again(async () => { const x = await node.getTxEffect?.(h) ?? (await node.getTxReceipt(h, { includeTxEffect: true })).txEffect; if (!x) throw new Error('no effect'); return x.data ?? x; });
  const seen = e.privateLogs.map(l => notice.get(l.fields[0].toString())).filter(Boolean);
  console.log(`${step}\n   tx ${h}\n   notices filed under: ${seen.length ? seen.join(', ') : 'nobody'}`); return r;
};
for (const n of ['Giggle', 'Alice', 'Amy']) await look(`${n} deploys an account`, await busy(async () => (await who[n].m.getDeployMethod()).send({ from: NO_FROM, fee })));
const d = await busy(() => Contract.deploy(who.Giggle.w, art, []).send({ from: who.Giggle.a, fee })), t = d.contract ?? d; await look('Giggle deploys BOB', d); console.log('token', t.address.toString());
const inst = await again(async () => { const x = await node.getContract(t.address); if (!x) throw new Error('not yet'); return x; });
for (const n of ['Alice', 'Amy', 'clinic']) await who[n].w.registerContract(inst, art);
const as = n => Contract.at(t.address, art, who[n].w).methods, go = async (step, n, call) => { try { return await look(step, await busy(() => call.send({ from: who[n].a, fee }))); } catch (e) { console.log(`${step}\n   FAILED ${e.message.slice(0, 600)}`); } };
const A = who.Alice.a, B = who.Amy.a, C = who.clinic.a;
console.log('\n# The tutorial, in its order');
await go('Giggle mints Alice 100 in public', 'Giggle', as('Giggle').mint_public(A, 100n));
await go('Alice makes 90 private', 'Alice', as('Alice').public_to_private(90n));
await go('Alice pays the clinic 50 in private', 'Alice', as('Alice').transfer_private(C, 50n));
await go('Alice pays the clinic 5 more in private', 'Alice', as('Alice').transfer_private(C, 5n));
console.log('\n# An employee whose tokens were minted in private, paying the clinic for the first time');
await go('Giggle mints Amy 100 in private', 'Giggle', as('Giggle').mint_private(B, 100n));
await go('Amy pays the clinic 50 in private', 'Amy', as('Amy').transfer_private(C, 50n));
for (const [n, a] of [['Alice', A], ['Amy', B], ['clinic', C]]) try { const x = await as(n).private_balance_of(a).simulate({ from: a }); console.log(n, 'private balance', String(x.result ?? x)); } catch (e) { console.log(n, e.message.slice(0, 200)); }
console.log("\n# The same with Aztec's sample Token: Ann is a new employee, paid in private, who then pays the clinic with transfer_in_private");
{ const w = await newWallet(); await w.registerContract(fpc, SponsoredFPCContract.artifact); const m = await w.createSchnorrAccount(Fr.random(), Fr.random(), GrumpkinScalar.random()); who.Ann = { w, m, a: m.address }; notice.set((await tagOf(m.address)).toString(), 'Ann'); }
await look('Ann deploys an account', await busy(async () => (await who.Ann.m.getDeployMethod()).send({ from: NO_FROM, fee })));
const d2 = await busy(() => TokenContract.deploy(who.Giggle.w, who.Giggle.a, 'Sample', 'SMP', 18).send({ from: who.Giggle.a, fee })), t2 = d2.contract ?? d2, inst2 = await again(async () => { const x = await node.getContract(t2.address); if (!x) throw new Error('not yet'); return x; });
await who.Ann.w.registerContract(inst2, TokenContract.artifact); console.log('token', t2.address.toString());
await go('Giggle mints Ann 100 in private', 'Giggle', TokenContract.at(t2.address, who.Giggle.w).methods.mint_to_private(who.Ann.a, 100n));
await go('Ann pays the clinic 50 with transfer_in_private', 'Ann', TokenContract.at(t2.address, who.Ann.w).methods.transfer_in_private(who.Ann.a, C, 50n, 0n));

console.log("\n# An outsider's lookup: a fresh connection to the public node, given nothing but the four addresses");
const out = createAztecNodeClient('https://aztec-testnet.drpc.org'), names = ['Alice', 'Amy', 'Ann', 'clinic'], tags = await Promise.all(names.map(async n => new SiloedTag(await tagOf(who[n].a))));
const found = await again(() => out.getPrivateLogsByTags({ tags })), txs = found.map(l => [...new Set(l.map(x => x.txHash.toString()))]);
names.forEach((n, i) => console.log(n, who[n].a.toString(), 'appears in', txs[i].join(' ') || 'nothing'));
for (let i = 0; i < 3; i++) console.log(`${names[i]} and the clinic appear in the same transaction:`, txs[i].filter(x => txs[3].includes(x)).join(' ') || 'no');
process.exit(0);
