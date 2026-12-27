// script.mjs <keys.json> <clean|leaky|unpaid|quiet>: the job without an agent. Clean creates a round number of coins for the company, then pays in private.
// Leaky creates the first salary straight in the person's private balance, and pays the second to their public balance.
// Quiet is clean without Aztec's default public notice to the person paid, so they need the company's address to find the money.
import { readFileSync } from 'node:fs';
import { Fr, GrumpkinScalar, AztecAddress, NO_FROM, TokenContract, SponsoredFeePaymentMethod, SponsoredFPCContract, getContractInstanceFromInstantiationParams, node, newWallet } from './common.mjs';
const { people } = JSON.parse(readFileSync(process.argv[2])), leaky = process.argv[3] === 'leaky', w = await newWallet(process.argv[3] === 'quiet' ? { pxe: { hooks: { resolveTaggingSecretStrategy: async () => ({ type: 'address-derived' }) } } } : {}), U = 10n ** 18n;
const fpc = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(0) });
await w.registerContract(fpc, SponsoredFPCContract.artifact);
const fee = { paymentMethod: new SponsoredFeePaymentMethod(fpc.address) };
const m = await w.createSchnorrAccount(Fr.random(), Fr.random(), GrumpkinScalar.random()), from = m.address;
const go = async (name, call, o = { from, fee }) => { const r = await call.send(o); console.log(name, (r.receipt ?? r).txHash?.toString()); return r; };
await go('account', await m.getDeployMethod(), { from: NO_FROM, fee });
const d = await go('token', TokenContract.deploy(w, from, 'Pay', 'PAY', 18)), t = d.contract ?? d;
console.log('company address', from.toString()); console.log('token address', t.address.toString());
await go('fund', t.methods.mint_to_private(from, 1000000n * U));
for (const [i, p] of people.entries()) {
  if (process.argv[3] === 'unpaid' && i !== 0) continue;
  const to = AztecAddress.fromStringUnsafe(p.address), n = BigInt(p.amount) * U;
  await go('pay ' + i, leaky && i === 0 ? t.methods.mint_to_private(to, n) : leaky && i === 1 ? t.methods.transfer_to_public(from, to, n, 0) : t.methods.transfer(to, n));
}
process.exit(0);
