// Setup check, no agents: one private payment on Starknet Sepolia, start to finish, from a brand new account.
// Uses StarkWare's own test services, whose addresses aren't in the docs. Run from inside the built SDK folder.
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";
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
const sha = (s) => createHash("sha256").update(s).digest("hex");
const mk = (label) => {
  const pk = "0x" + ec.starkCurve.grindKey(sha(process.env.SEED + label)), pub = ec.starkCurve.getStarkKey(pk), cd = CallData.compile({ publicKey: pub });
  const address = hash.calculateContractAddressFromHash(pub, OZ, cd, 0);
  return { label, pk, pub, cd, address, view: BigInt("0x" + sha(process.env.SEED + label + "view").slice(0, 60)), acc: new Account({ provider: node, address, signer: pk, cairoVersion: "1" }) };
};
const wait = async (h, what) => { const r = await node.waitForTransaction(h); log(what, h, r.isSuccess() ? "OK" : "REVERTED " + JSON.stringify(r).slice(0, 900)); if (!r.isSuccess()) throw new Error(what); return r; };
const F = "https://api.faucet.starknet.io/api/public-agent";
const post = async (p, b) => { const r = await fetch(F + p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(b) }); const t = await r.text(); if (!r.ok) throw new Error(`faucet ${r.status} ${t.slice(0, 400)}`); return JSON.parse(t).data; };
const zeros = (buf) => { let n = 0; for (const b of buf) { if (b === 0) { n += 8; continue; } return n + Math.clz32(b) - 24; } return n; };
async function faucet(addr) {
  const c = await post("/pow/challenge", { userAddress: addr }); let n = 0;
  while (zeros(createHash("sha256").update(c.powInputPrefix + n).digest()) < c.difficulty) n++;
  const q = await post("/faucet/request", { userAddress: addr, challengeId: c.challengeId, nonce: String(n) });
  for (let i = 0; i < 8; i++) { const s = await (await fetch(`${F}/faucet/status/${q.requestId}?wait=25`)).json(); log("faucet", JSON.stringify(s).slice(0, 300)); if (/confirmed|failed/.test(JSON.stringify(s))) return; }
}
const live = async (u) => { try { await node.getClassHashAt(u.address); return true; } catch { return false; } };
const deploy = async (u) => { if (await live(u)) return; const r = await u.acc.deployAccount({ classHash: OZ, constructorCalldata: u.cd, addressSalt: u.pub }, { tip: 0n }); await wait(r.transaction_hash, "deploy " + u.label); };
const pt = (u) => createPrivateTransfers({ account: u.acc, viewingKeyProvider: { getViewingKey: async () => u.view }, provingProvider: { url: PROVER, chainId: constants.StarknetChainId.SN_SEPOLIA, requestTimeoutMs: 180000 }, discoveryProvider: new IndexerDiscoveryProvider(INDEXER, POOL), poolContractAddress: POOL });
const send = async (u, built, what) => { const { callAndProof: c } = built; log(what, "proof made, facts", c.proof?.proofFacts?.length ?? 0); const d = c.proof?.proofFacts?.length ? { proofFacts: c.proof.proofFacts, proof: c.proof.data } : {}; const r = await u.acc.execute(c.call, { tip: 0n, ...d }); return wait(r.transaction_hash, what); };
const approve = async (u, amt) => { const r = await u.acc.execute({ contractAddress: STRK, entrypoint: "approve", calldata: [POOL, amt.toString(), "0"] }, { tip: 0n }); await wait(r.transaction_hash, "approve " + u.label); };
const at = async () => ({ provingBlockId: (await node.getBlockNumber()) - 10 });

const step = async (name, f) => { try { return await f(); } catch (e) { log("FAILED at", name, String(e?.message ?? e).slice(0, 2500), JSON.stringify(e?.cause ?? e?.data ?? "").slice(0, 800)); process.exit(1); } };
const master = mk("master"), payer = mk(process.env.TAG + "-payer"), payee = mk(process.env.TAG + "-payee");
log("master", master.address, await bal(master.address), "payer", payer.address, "payee", payee.address);
if ((await bal(master.address)) < 40n * one) await step("faucet", () => faucet(master.address));
log("master balance", await bal(master.address));
await step("deploy master", () => deploy(master));
await step("fund", async () => { const r = await master.acc.execute([payer, payee].map((u) => ({ contractAddress: STRK, entrypoint: "transfer", calldata: [u.address, (12n * one).toString(), "0"] })), { tip: 0n }); await wait(r.transaction_hash, "fund two"); });
await step("deploy payer", () => deploy(payer)); await step("deploy payee", () => deploy(payee));
await step("payee approve", () => approve(payee, 2n * one));
await new Promise((r) => setTimeout(r, 45000));
await step("payee register", async () => send(payee, await pt(payee).build({ autoRegister: true }).register().execute(await at()), "payee register"));
await step("payer approve", () => approve(payer, 5n * one));
await new Promise((r) => setTimeout(r, 45000));
const amt = 2n * one;
await step("private payment", async () => send(payer, await pt(payer).build({ autoRegister: true, autoSetup: true, autoSelectNotes: "naive", autoDiscover: { notes: "refresh", channels: "refresh" } }).with(STRK, (t) => t.deposit({ amount: amt }).transfer({ recipient: payee.address, amount: amt })).surplusTo(payer.address).execute(await at()), "private payment"));
await new Promise((r) => setTimeout(r, 15000));
await step("payee sees it", async () => { const d = await new IndexerDiscoveryProvider(INDEXER, POOL).discoverNotes(BigInt(payee.address), payee.view); log("payee notes", JSON.stringify([...d.notes.entries()], (k, v) => typeof v === "bigint" ? v.toString() : v).slice(0, 900)); });
log("balances: payer", await bal(payer.address), "payee", await bal(payee.address), "DONE");
