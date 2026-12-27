// Two new accounts, a new token, 100 minted in private to the first, 25 sent in private to the second.
import { createAztecNodeClient } from 'SCOPE/aztec.js/node';
import { Fr, GrumpkinScalar } from 'SCOPE/aztec.js/fields';
import { NO_FROM } from 'SCOPE/aztec.js/account';
import { getContractInstanceFromInstantiationParams } from 'SCOPE/aztec.js/contracts';
import { SponsoredFeePaymentMethod } from 'SCOPE/aztec.js/fee';
import { EmbeddedWallet } from 'SCOPE/wallets/embedded';
import { SponsoredFPCContract } from 'SCOPE/noir-contracts.js/SponsoredFPC';
import { TokenContract } from 'SCOPE/noir-contracts.js/Token';
const t0 = Date.now(), say = (...a) => console.log(((Date.now() - t0) / 1000).toFixed(1) + 's', ...a);
const node = createAztecNodeClient(process.env.NODE_URL);
const i = await node.getNodeInfo(); say('node', i.nodeVersion, 'rollup', i.rollupVersion);
const wallet = await EmbeddedWallet.create(node, { ephemeral: true }); say('wallet ready');
const fpc = await getContractInstanceFromInstantiationParams(SponsoredFPCContract.artifact, { salt: new Fr(0) });
say('sponsor', fpc.address.toString(), 'on chain:', !!(await node.getContract(fpc.address).catch(e => say(e.message))));
await wallet.registerContract(fpc, SponsoredFPCContract.artifact);
const fee = { paymentMethod: new SponsoredFeePaymentMethod(fpc.address) };
const acc = [];
for (const n of ['a', 'b']) {
  const m = await wallet.createSchnorrAccount(Fr.random(), Fr.random(), GrumpkinScalar.random());
  await (await m.getDeployMethod()).send({ from: NO_FROM, fee });
  say('account', n, m.address.toString()); acc.push(m.address);
}
const d = await TokenContract.deploy(wallet, acc[0], 'Test', 'TST', 18).send({ from: acc[0], fee });
const token = d.contract ?? d; say('token', token.address.toString());
// Can a script see what an outsider sees? Three ways to pay b, from most to least private.
const PAY = 48217n, who = acc[1].toString().slice(2), seen = new Map();
async function outside(name, call) {
  const r = await call.send({ from: acc[0], fee }), rc = r.receipt ?? r, h = rc.txHash;
  const tx = await node.getTxByHash(h, { includeProof: false }).catch(e => say('getTxByHash', e.message.slice(0, 200)));
  const x = await node.getTxEffect(h), e = x?.data ?? x;
  const writes = e.publicDataWrites.map(w => [w.leafSlot.toString(), w.value.toBigInt()]);
  const steps = writes.map(([k, v]) => { const d = v - (seen.get(k) ?? 0n); seen.set(k, v); return d; });
  const text = JSON.stringify({ logs: e.publicLogs, writes: e.publicDataWrites }) + JSON.stringify(tx?.publicFunctionCalldata ?? []);
  say(name, JSON.stringify({ tx: h.toString(), calldataAvailable: !!tx, publicCalls: tx?.publicFunctionCalldata?.length, amountInWrites: steps.some(d => d === PAY || d === -PAY), amountInText: text.includes(PAY.toString(16).padStart(64, '0')), payeeInText: text.includes(who), logs: e.publicLogs.length, privateLogs: e.privateLogs.length, steps: steps.map(String) }));
}
await outside('fund a', token.methods.mint_to_private(acc[0], 1000000n));
await outside('private transfer', token.methods.transfer(acc[1], PAY));
await outside('mint straight to b', token.methods.mint_to_private(acc[1], PAY));
await outside('private to public', token.methods.transfer_to_public(acc[0], acc[1], PAY, 0));
process.exit(0);
