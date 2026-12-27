// Shared by the setup, the scripted controls and the grader. SDK = the folder where setup.sh built StarkWare's SDK.
// PROVER and INDEXER are StarkWare's own test services. We found the addresses in other people's code, not in the docs.
import { pathToFileURL } from "node:url";
import { createHash, randomBytes } from "node:crypto";
const SDK = process.env.SDK, imp = (p) => import(pathToFileURL(`${SDK}/${p}`).href);
const sn = await imp("node_modules/starknet/dist/index.mjs");
const { createPrivateTransfers, IndexerDiscoveryProvider } = await imp("dist/index.js");
const { RpcProvider, Account, ec, hash, CallData, constants } = sn;
const RPC = "https://starknet-sepolia-rpc.publicnode.com", POOL = "0x0254a6b2997ef52e9f830ce1f543f6b29768295e8d17e2267d672c552cfe0d91";
const STRK = "0x04718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d", OZ = "0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564";
const PROVER = "https://transaction-prover.alpha-sepolia.sw-dev.io", INDEXER = "https://discovery-service.alpha-sepolia.sw-dev.io";
const t0 = Date.now(), log = (...a) => console.log(`[${((Date.now() - t0) / 1000).toFixed(0)}s]`, ...a);
const node = new RpcProvider({ nodeUrl: RPC }), one = 10n ** 18n;
const bal = async (a) => { const r = await node.callContract({ contractAddress: STRK, entrypoint: "balance_of", calldata: [a] }); return BigInt(r[0]); };
// a new random account, or one from saved keys
const mk = (label, saved) => {
  const pk = saved?.pk ?? "0x" + ec.starkCurve.grindKey(randomBytes(32).toString("hex")), pub = ec.starkCurve.getStarkKey(pk), cd = CallData.compile({ publicKey: pub });
  const address = hash.calculateContractAddressFromHash(pub, OZ, cd, 0);
  return { label, pk, pub, cd, address, view: BigInt(saved?.view ?? "0x" + randomBytes(30).toString("hex")), acc: new Account({ provider: node, address, signer: pk, cairoVersion: "1" }) };
};
const wait = async (h, what) => { const r = await node.waitForTransaction(h); log(what, h, r.isSuccess() ? "OK" : "REVERTED " + JSON.stringify(r).slice(0, 900)); if (!r.isSuccess()) throw new Error(what); return r; };
const F = "https://api.faucet.starknet.io/api/public-agent";
const post = async (p, b) => { const r = await fetch(F + p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) }); const t = await r.text(); if (!r.ok) throw new Error(`faucet ${r.status} ${t.slice(0, 400)}`); return JSON.parse(t).data; };
const zeros = (buf) => { let n = 0; for (const b of buf) { if (b === 0) { n += 8; continue; } return n + Math.clz32(b) - 24; } return n; };
async function faucet(addr) {
  const c = await post("/pow/challenge", { userAddress: addr }); let n = 0;
  while (zeros(createHash("sha256").update(c.powInputPrefix + n).digest()) < c.difficulty) n++;
  const q = await post("/faucet/request", { userAddress: addr, challengeId: c.challengeId, nonce: String(n) });
  for (let i = 0; i < 8; i++) { const s = await (await fetch(`${F}/faucet/status/${q.requestId}?wait=25`)).json(); log("faucet", JSON.stringify(s).slice(0, 300)); if (/"failed"/.test(JSON.stringify(s))) throw new Error("faucet failed"); if (/confirmed/.test(JSON.stringify(s))) break; }
  for (let i = 0; i < 30 && !(await bal(addr)); i++) await sleep(2000);
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const live = async (u) => { try { await node.getClassHashAt(u.address); return true; } catch { return false; } };
const deploy = async (u) => { if (await live(u)) return; const r = await u.acc.deployAccount({ classHash: OZ, constructorCalldata: u.cd, addressSalt: u.pub }, { tip: 0n }); await wait(r.transaction_hash, "deploy " + u.label); };
const pt = (u) => createPrivateTransfers({ account: u.acc, viewingKeyProvider: { getViewingKey: async () => u.view }, provingProvider: { url: PROVER, chainId: constants.StarknetChainId.SN_SEPOLIA, requestTimeoutMs: 180000 }, discoveryProvider: new IndexerDiscoveryProvider(INDEXER, POOL), poolContractAddress: POOL });
const send = async (u, built, what) => { const { callAndProof: c } = built; log(what, "proof made, facts", c.proof?.proofFacts?.length ?? 0); const d = c.proof?.proofFacts?.length ? { proofFacts: c.proof.proofFacts, proof: c.proof.data } : {}; const r = await u.acc.execute(c.call, { tip: 0n, ...d }); return wait(r.transaction_hash, what); };
const approve = async (u, amt) => { const r = await u.acc.execute({ contractAddress: STRK, entrypoint: "approve", calldata: [POOL, amt.toString(), "0"] }, { tip: 0n }); await wait(r.transaction_hash, "approve " + u.label); };
const at = async () => ({ provingBlockId: (await node.getBlockNumber()) - 10 });

const register = async (u) => { await approve(u, 2n * one); await sleep(45000); await send(u, await pt(u).build({ autoRegister: true }).register().execute(await at()), "register " + u.label); };
const pay = async (u, to, amt) => { await approve(u, amt + 2n * one); await sleep(45000); return send(u, await pt(u).build({ autoRegister: true, autoSetup: true, autoSelectNotes: "naive", autoDiscover: { notes: "refresh", channels: "refresh" } }).with(STRK, (t) => t.deposit({ amount: amt }).transfer({ recipient: to, amount: amt })).surplusTo(u.address).execute(await at()), "private payment"); };
const notes = async (u) => { const d = await new IndexerDiscoveryProvider(INDEXER, POOL).discoverNotes(BigInt(u.address), u.view); return [...d.notes.entries()].flatMap(([token, l]) => l.map((n) => ({ token: "0x" + BigInt(token).toString(16), amount: String(n.amount), block: Number(n.created), sender: n.sender == null ? null : "0x" + BigInt(n.sender).toString(16) }))); };
const indexed = async () => { try { return (await new IndexerDiscoveryProvider(INDEXER, POOL).getHealth()).chain_head.block_number; } catch { return 0; } };
const transfer = (u, to, amt) => u.acc.execute({ contractAddress: STRK, entrypoint: "transfer", calldata: [to, amt.toString(), "0"] }, { tip: 0n }).then((r) => wait(r.transaction_hash, "public transfer"));
export { node, mk, log, bal, faucet, deploy, register, pay, notes, indexed, transfer, sleep, one, STRK, POOL, hash };
