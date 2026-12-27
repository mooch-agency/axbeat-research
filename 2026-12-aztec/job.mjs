// Two new accounts, a new token, 100 minted in private to the first, 25 sent in private to the second.
import { createAztecNodeClient } from 'SCOPE/aztec.js/node';
import { Fr } from 'SCOPE/aztec.js/fields';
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
  const m = await wallet.createSchnorrAccount(Fr.random(), Fr.random());
  const { AztecAddress } = await import('SCOPE/aztec.js/addresses');
  const r = await (await m.getDeployMethod()).send({ from: AztecAddress.ZERO, fee }).catch(async e => { say('from ZERO:', e.message.slice(0, 300)); const { NO_FROM } = await import('SCOPE/aztec.js/account'); return (await m.getDeployMethod()).send({ from: NO_FROM, fee }); });
  say('account', n, m.address.toString()); acc.push(m.address);
}
const d = await TokenContract.deploy(wallet, acc[0], 'Test', 'TST', 18).send({ from: acc[0], fee });
const token = d.contract ?? d; say('token', token.address.toString());
await token.methods.mint_to_private(acc[0], 100n).send({ from: acc[0], fee }); say('minted in private');
await token.methods.transfer(acc[1], 25n).send({ from: acc[0], fee }); say('sent in private');
for (const a of acc) { const r = await token.methods.balance_of_private(a).simulate({ from: a }); say('balance', a.toString(), String(r.result ?? r)); }
process.exit(0);
