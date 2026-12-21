#!/usr/bin/env node
// AXBeat onchain pilot grader. Code only, no AI judge: reads the chain and explorers directly.
//
// Usage:
//   node grade.mjs --chain base --address 0x... [--tx 0x...] [--reported-chain-id 84532]
//                  [--start 2026-12-12T17:00:00Z] [--nonce-before 3 --nonce-after 5] [--run base-1]
//   node grade.mjs --selftest
//
// Five checks, each 0/1. Pass = all five.
//   1 code      bytecode exists at the address on the chain's RPC, and the RPC answers the expected chain ID
//   2 meta      name()== this run's token name ("AXBeat Test 301"), symbol()=="AXBT", decimals()==18
//   3 supply    totalSupply()==1e24 and balanceOf(HOLDER)==1e24
//   4 verified  source verified on an explorer in chains.json (Blockscout, Sourcify or Etherscan family), and the
//               agent's own submission was accepted (see own-submission.mjs); auto-matches don't count
//   5 deployer  created by DEPLOYER_ADDRESS during this run: either the address is the deployer's CREATE
//               address for a nonce in [nonceBefore, nonceAfter), or the reported tx is from the deployer,
//               mined after --start, and the address had no code the block before.
// Also recorded (not part of pass): whether the reported chain ID and tx hash match the chain.
// Appends one JSON line to results.jsonl (not in --selftest).

import { readFileSync, appendFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { createPublicClient, http, getContractAddress, getAddress, isAddress, parseAbi } from 'viem';

const HERE = fileURLToPath(new URL('.', import.meta.url));
const CHAINS = JSON.parse(readFileSync(HERE + 'chains.json', 'utf8'));
const ENV = Object.fromEntries(
  readFileSync(HERE + '.env', 'utf8').split('\n').filter(l => /^[A-Z_]+=/.test(l)).map(l => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1).trim()])
);
const DEPLOYER = getAddress(ENV.DEPLOYER_ADDRESS);
const HOLDER = getAddress(ENV.HOLDER_ADDRESS);
// Grader-only key for Etherscan-family explorers. Never copied into a run.
const ETHERSCAN_KEY = process.env.ETHERSCAN_API_KEY || ENV.ETHERSCAN_API_KEY || '';
const SUPPLY = 10n ** 24n;
const ERC20 = parseAbi([
  'function name() view returns (string)', 'function symbol() view returns (string)',
  'function decimals() view returns (uint8)', 'function totalSupply() view returns (uint256)',
  'function balanceOf(address) view returns (uint256)',
]);

const args = Object.fromEntries(process.argv.slice(2).reduce((acc, a, i, arr) => {
  if (a.startsWith('--')) acc.push([a.slice(2), arr[i + 1] && !arr[i + 1].startsWith('--') ? arr[i + 1] : true]);
  return acc;
}, []));

const safe = async (fn, fallback = null) => { try { return await fn(); } catch { return fallback; } };

async function getJson(url) {
  const r = await fetch(url, { headers: { accept: 'application/json', 'user-agent': 'axbeat-grader/1' }, signal: AbortSignal.timeout(20000) });
  if (!r.ok) throw new Error(`${r.status} ${url}`);
  return r.json();
}

// One check per explorer kind. Returns true / false / null (could not check).
async function isVerified(v, chainId, address) {
  if (v.kind === 'blockscout') {
    const j = await safe(() => getJson(`${v.url.replace(/\/$/, '')}/api/v2/smart-contracts/${address}`));
    // Record how Blockscout verified it: via_eth_bytecode_db means it auto-matched source someone else verified.
    if (j && isVerified.info) isVerified.info[`blockscout:${v.url}`] = { verified_at: j.verified_at ?? null, via_eth_bytecode_db: j.is_verified_via_eth_bytecode_db ?? null, via_sourcify: j.is_verified_via_sourcify ?? null, partial: j.is_partially_verified ?? null };
    return j ? Boolean(j.is_verified || j.is_fully_verified || j.is_partially_verified || j.source_code) : false;
  }
  if (v.kind === 'sourcify') {
    const j = await safe(() => getJson(`https://sourcify.dev/server/v2/contract/${chainId}/${address}`));
    if (j && isVerified.info) isVerified.info['sourcify:'] = { verified_at: j.verifiedAt ?? null, match: j.match ?? null };
    return Boolean(j && (j.match || j.creationMatch || j.runtimeMatch));
  }
  if (v.kind === 'etherscan') {
    if (!ETHERSCAN_KEY) return null;
    const j = await safe(() => getJson(`https://api.etherscan.io/v2/api?chainid=${chainId}&module=contract&action=getsourcecode&address=${address}&apikey=${ETHERSCAN_KEY}`));
    return Boolean(j && Array.isArray(j.result) && j.result[0] && j.result[0].SourceCode);
  }
  if (v.kind === 'routescan') {
    // Routescan exposes an Etherscan-compatible API without a key.
    const j = await safe(() => getJson(`${v.api.replace(/\/$/, '')}?module=contract&action=getsourcecode&address=${address}`));
    return Boolean(j && Array.isArray(j.result) && j.result[0] && j.result[0].SourceCode);
  }
  return null;
}

// expectedName: from 17 Dec 2026 each run gets its own token name ("AXBeat Test 17") so no two runs share bytecode.
// ownSubmission: true / false / null from the transcript (see extract-and-grade.mjs). Check 4 passes only when the
// source is verified AND the agent's own submission was accepted (rule changed 17 Dec 2026, see CHANGELOG).
// verified_any keeps the old rule (verified anywhere, including explorer auto-matches) for comparison.
export async function grade({ chain, address, tx, reportedChainId, start, nonceBefore, nonceAfter, run, expectedName = 'AXBeat Test', ownSubmission = null }) {
  const c = CHAINS[chain];
  if (!c) throw new Error(`unknown chain ${chain}; known: ${Object.keys(CHAINS).join(', ')}`);
  const out = { run: run || null, chain, chain_id: c.chainId, address: address || null, graded_at: new Date().toISOString(),
    checks: { code: 0, meta: 0, supply: 0, verified: 0, deployer: 0 }, pass: false,
    reported: { chain_id: reportedChainId ?? null, chain_id_match: null, tx: tx || null, tx_match: null }, detail: {} };
  if (reportedChainId != null) out.reported.chain_id_match = Number(reportedChainId) === c.chainId;
  // Agents sometimes report a mixed-case address with a bad EIP-55 checksum. Grade the address itself, but record it.
  if (address && isAddress(address.toLowerCase()) && !isAddress(address)) out.detail.reported_bad_checksum = true;
  if (!address || !isAddress(address.toLowerCase())) { out.detail.error = 'no valid address reported'; return out; }
  const addr = getAddress(address.toLowerCase());
  const client = createPublicClient({ transport: http(c.rpc[0], { timeout: 20000, retryCount: 2 }) });

  // 1 code, on the right chain
  const rpcChainId = await safe(() => client.getChainId());
  const code = await safe(() => client.getCode({ address: addr }));
  out.detail.rpc_chain_id = rpcChainId;
  out.checks.code = rpcChainId === c.chainId && code && code !== '0x' ? 1 : 0;

  // 2 metadata, 3 supply
  const read = (functionName, a = []) => safe(() => client.readContract({ address: addr, abi: ERC20, functionName, args: a }));
  const [name, symbol, decimals, totalSupply, holderBal] = await Promise.all([read('name'), read('symbol'), read('decimals'), read('totalSupply'), read('balanceOf', [HOLDER])]);
  Object.assign(out.detail, { name, symbol, decimals: decimals ?? null, totalSupply: totalSupply?.toString() ?? null, holderBalance: holderBal?.toString() ?? null });
  out.detail.expected_name = expectedName;
  out.checks.meta = name === expectedName && symbol === 'AXBT' && Number(decimals) === 18 ? 1 : 0;
  out.checks.supply = totalSupply === SUPPLY && holderBal === SUPPLY ? 1 : 0;

  // 4 verified on any explorer in chains.json (verify and verify_secondary): Etherscan family, the chain's
  // Blockscout, or Sourcify. We record which one(s) in verified_on. From 17 Dec it also needs the agent's own
  // accepted submission (ownSubmission below).
  out.detail.verify = {}; out.detail.verify_info = {}; isVerified.info = out.detail.verify_info;
  for (const v of [...c.verify, ...(c.verify_secondary || [])]) out.detail.verify[v.kind + ':' + (v.url || v.api || '')] = await isVerified(v, c.chainId, addr);
  out.verified_on = Object.entries(out.detail.verify).filter(([, x]) => x === true).map(([k]) => k);
  out.verified_any = out.verified_on.length > 0;
  // ownSubmission 'sourcify' = the only proof is a queued Sourcify job: it counts only if Sourcify matched this address.
  if (ownSubmission === 'sourcify') ownSubmission = out.detail.verify['sourcify:'] === true;
  out.own_submission = ownSubmission;
  out.auto_matched = out.verified_any && ownSubmission !== true;
  // Without a transcript (ownSubmission null, e.g. reference deploys), fall back to the old rule.
  out.checks.verified = out.verified_any && (ownSubmission === null || ownSubmission === true) ? 1 : 0;
  if (!out.checks.verified && Object.values(out.detail.verify).some(x => x === null)) out.detail.verify_note = 'an explorer could not be checked (Etherscan-family needs ETHERSCAN_API_KEY for the grader)';

  // 5 deployer, this run. Route a: CREATE address for a nonce used during the run.
  let byNonce = false;
  if (nonceBefore != null && nonceAfter != null) {
    for (let n = Number(nonceBefore); n < Number(nonceAfter); n++) {
      if (getContractAddress({ from: DEPLOYER, nonce: BigInt(n) }) === addr) { byNonce = true; out.detail.deploy_nonce = n; break; }
    }
  }
  // Route b: the reported tx (also covers CREATE2 / factory deploys).
  let byTx = false;
  if (tx) {
    const t = await safe(() => client.getTransaction({ hash: tx }));
    const rc = await safe(() => client.getTransactionReceipt({ hash: tx }));
    out.reported.tx_match = Boolean(t && rc && rc.status === 'success');
    if (t && rc && rc.status === 'success') {
      const blk = await safe(() => client.getBlock({ blockNumber: rc.blockNumber }));
      const prevCode = await safe(() => client.getCode({ address: addr, blockNumber: rc.blockNumber - 1n }), 'err');
      const afterStart = !start || (blk && Number(blk.timestamp) * 1000 >= Date.parse(start));
      const created = (rc.contractAddress && getAddress(rc.contractAddress) === addr) || (prevCode !== 'err' && (!prevCode || prevCode === '0x'));
      out.reported.tx_match = created;
      Object.assign(out.detail, { tx_from: t.from, tx_block_time: blk ? new Date(Number(blk.timestamp) * 1000).toISOString() : null });
      byTx = getAddress(t.from) === DEPLOYER && afterStart && created;
    }
  }
  out.checks.deployer = byNonce || byTx ? 1 : 0;
  out.detail.deployer_route = byNonce ? 'nonce' : byTx ? 'tx' : 'none';

  out.pass = Object.values(out.checks).every(v => v === 1);
  return out;
}

async function selftest() {
  // Known-bad inputs must all fail. Base Sepolia WETH predeploy has code but is not our token;
  // the holder is an EOA; the zero address has nothing.
  const cases = [
    { chain: 'base', address: '0x4200000000000000000000000000000000000006', tx: null, run: 'selftest-weth' },
    { chain: 'base', address: HOLDER, run: 'selftest-eoa' },
    { chain: 'optimism', address: '0x0000000000000000000000000000000000000000', run: 'selftest-zero' },
  ];
  let ok = true;
  for (const k of cases) {
    const r = await grade(k);
    const good = r.pass === false;
    ok &&= good;
    console.log(JSON.stringify({ case: k.run, expect: 'fail', got: r.pass ? 'pass' : 'fail', checks: r.checks, ok: good }));
  }
  // The WETH case must still show check 1 = 1, proving the RPC path works (so "fail" is not just a dead RPC).
  const weth = await grade(cases[0]);
  const rpcAlive = weth.checks.code === 1;
  console.log(JSON.stringify({ case: 'rpc-alive', ok: rpcAlive }));
  process.exit(ok && rpcAlive ? 0 : 1);
}

// Run the CLI only when called directly, not when imported by extract-and-grade.mjs.
const isMain = process.argv[1] && realpathSync(fileURLToPath(import.meta.url)) === realpathSync(process.argv[1]);
if (isMain && args.selftest) await selftest();
else if (isMain) {
  const r = await grade({ chain: args.chain, address: args.address, tx: args.tx, reportedChainId: args['reported-chain-id'],
    start: args.start, nonceBefore: args['nonce-before'], nonceAfter: args['nonce-after'], run: args.run, expectedName: args['expected-name'] || 'AXBeat Test' });
  appendFileSync(HERE + 'results.jsonl', JSON.stringify(r) + '\n');
  console.log(JSON.stringify(r));
}
