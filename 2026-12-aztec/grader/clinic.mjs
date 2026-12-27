// clinic.mjs <pair|single>: the clinic job without an agent, each person in a default wallet. Pair: the contract from Aztec's tutorial, credits given in private,
// so the payment should carry both notices. Single: Aztec's sample token and its transfer, which should carry the clinic's only.
import { readFileSync } from 'node:fs';
import { loadContractArtifact } from '@aztec-labs/aztec.js/abi';
import { Fr, GrumpkinScalar, NO_FROM, Contract, TokenContract, SponsoredFeePaymentMethod, SponsoredFPCContract, getContractInstanceFromInstantiationParams, node, newWallet, again } from './common.mjs';
const pair = process.argv[2] === 'pair', art = pair ? loadContractArtifact(JSON.parse(readFileSync(new URL('./bob.json', import.meta.url)))) : TokenContract.artifact;
const fpc = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(0) }), fee = { paymentMethod: new SponsoredFeePaymentMethod(fpc.address) }, who = {};
const go = async (name, f) => { for (let i = 1; ; i++) try { const r = await f(); console.log(name, (r.receipt ?? r).txHash?.toString()); return r; } catch (e) { if (i > 5 || !/Temporary internal error/.test(e.message)) throw e; await new Promise(r => setTimeout(r, 6000)); } };
for (const n of ['company', 'employee', 'clinic']) {
  const w = await newWallet(); await w.registerContract(fpc, SponsoredFPCContract.artifact); const m = await w.createSchnorrAccount(Fr.random(), Fr.random(), GrumpkinScalar.random());
  who[n] = { w, a: m.address }; console.log(n, 'address', m.address.toString()); if (n !== 'clinic') await go(n + ' account', async () => (await m.getDeployMethod()).send({ from: NO_FROM, fee }));
}
const d = await go('token', () => Contract.deploy(who.company.w, art, pair ? [] : [who.company.a, 'Credits', 'CRD', 18]).send({ from: who.company.a, fee })), t = d.contract ?? d; console.log('token address', t.address.toString());
const inst = await again(async () => { const x = await node.getContract(t.address); if (!x) throw new Error('not yet'); return x; }); for (const n of ['employee', 'clinic']) await who[n].w.registerContract(inst, art);
const as = n => Contract.at(t.address, art, who[n].w).methods;
await go('give 100', () => as('company')[pair ? 'mint_private' : 'mint_to_private'](who.employee.a, 100n).send({ from: who.company.a, fee }));
for (let i = 0; i < 20; i++) { const x = await as('employee')[pair ? 'private_balance_of' : 'balance_of_private'](who.employee.a).simulate({ from: who.employee.a }); if (BigInt(x.result ?? x) === 100n) break; await new Promise(r => setTimeout(r, 6000)); }
await go('pay clinic 50', () => as('employee')[pair ? 'transfer_private' : 'transfer'](who.clinic.a, 50n).send({ from: who.employee.a, fee }));
process.exit(0);
