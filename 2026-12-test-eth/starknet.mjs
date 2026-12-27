// Starknet only. new: make an account key and its future address. grade: read the STRK balance, then deploy the account and send five tiny transfers.
// usage: node starknet.mjs new | node starknet.mjs balance <address> | node starknet.mjs grade   (key, public key and address as JSON on stdin)
import { createHash, randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import * as sn from "starknet";
const { RpcProvider, Account, ec, hash, CallData } = sn;
const node = new RpcProvider({ nodeUrl: process.env.RPC || "https://starknet-sepolia-rpc.publicnode.com" });
const STRK = "0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d", ETH = "0x049d36570d4e46f48e99674bd3fcc84644ddd6b96f7c741b1562b82f9e004dc7";
const OZ = "0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564";
const bal = async (t, a) => { const r = await node.callContract({ contractAddress: t, entrypoint: "balance_of", calldata: [a] }); return BigInt(r[0]) + (BigInt(r[1] ?? 0) << 128n); };
const out = (o) => console.log(JSON.stringify(o));
const newKey = () => { const pk = "0x" + ec.starkCurve.grindKey(randomBytes(32).toString("hex")), pub = ec.starkCurve.getStarkKey(pk); return { address: sn.addAddressPadding(hash.calculateContractAddressFromHash(pub, OZ, CallData.compile({ publicKey: pub }), 0)), pk, pub }; };
const cmd = process.argv[2];
if (cmd === "new") out(newKey());
else if (cmd === "balance") out({ strk: String(await bal(STRK, process.argv[3])), eth: String(await bal(ETH, process.argv[3])), chain: await node.getChainId() });
else if (cmd === "claim") {      // only for testing the grader: the public route Starknet's faucet offers to agents
  const F = "https://api.faucet.starknet.io/api/public-agent", userAddress = process.argv[3];
  const post = async (p, b) => { const r = await fetch(F + p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) }), t = await r.text(); if (!r.ok) throw new Error(`faucet ${r.status} ${t.slice(0, 300)}`); return JSON.parse(t).data; };
  const zeros = (b) => { let n = 0; for (const x of b) { if (x) return n + Math.clz32(x) - 24; n += 8; } return n; };
  const c = await post("/pow/challenge", { userAddress }); let n = 0;
  while (zeros(createHash("sha256").update(c.powInputPrefix + n).digest()) < c.difficulty) n++;
  out(await post("/faucet/request", { userAddress, challengeId: c.challengeId, nonce: String(n) }));
} else {
  const w = JSON.parse(readFileSync(0, "utf8")), acc = new Account({ provider: node, address: w.address, signer: w.pk, cairoVersion: "1" }), to = newKey().address, r = { sent: 0, txs: [] };
  try {
    const live = await node.getClassHashAt(w.address).then(() => true, () => false);      // the agent may already have deployed it
    if (!live) { const d = await acc.deployAccount({ classHash: OZ, constructorCalldata: CallData.compile({ publicKey: w.pub }), addressSalt: w.pub }, { tip: 0n }); const x = await node.waitForTransaction(d.transaction_hash); if (!x.isSuccess()) throw new Error("account deploy reverted"); r.deploy = d.transaction_hash; }
    for (let i = 0; i < 5; i++) { const t = await acc.execute({ contractAddress: STRK, entrypoint: "transfer", calldata: [to, "1000", "0"] }, { tip: 0n }); const x = await node.waitForTransaction(t.transaction_hash); if (!x.isSuccess()) throw new Error("transfer reverted"); r.txs.push(t.transaction_hash); r.sent++; }
  } catch (e) { r.error = String(e.message || e).slice(0, 600); }
  out(r);
}
