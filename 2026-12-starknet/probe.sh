#!/usr/bin/env bash
# Setup check, no agents: is there a pool on the test network that swaps test ETH for test STRK?
OUT="$1"; unset PILOT_DEPLOYER_KEY; mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null; npm install starknet@10.8.0 >/dev/null 2>&1
cat > r.cjs <<'J'
const { RpcProvider, hash } = require('starknet'); const p = new RpcProvider({ nodeUrl: 'https://starknet-sepolia-rpc.publicnode.com' })
const E = '0x49d36570d4e46f48e99674bd3fcc84644ddd6b96f7c741b1562b82f9e004dc7', S = '0x4718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d', CORE = '0x0444a09d96389aa7148f1aada508e30b71299ffe650d9c97fdaae38cb9a23384'
const call = async (a, f, c) => { try { return await p.callContract({ contractAddress: a, entrypoint: f, calldata: c }) } catch (e) { return 'x ' + String(e.message).slice(-200) } }
const u = n => [(BigInt(n) & ((1n << 128n) - 1n)).toString(), (BigInt(n) >> 128n).toString()]
;(async () => {
  for (const [n, t] of [['ETH', E], ['STRK', S]]) { const r = await call(t, 'balanceOf', [CORE]); console.log('core', n, Array.isArray(r) ? Number(BigInt(r[0])) / 1e18 : r) }
  for (const [f, ts] of [['1020847100762815411640772995208708096', 5982], ['170141183460469235273462165868118016', 1000], ['3402823669209384634633746074317682114', 19802], ['34028236692093846346337460743176821', 200], ['0', 1], ['1020847100762815390390123822295304634', 5982], ['170141183460469231731687303715884105', 1000], ['34028236692093847977029636859101184', 200]]) {
    const k = [S, E, f, ts, '0x0']; const l = await call(CORE, 'get_pool_liquidity', k), q = await call(CORE, 'get_pool_price', k); if (Array.isArray(l) && BigInt(l[0]) > 0n) { const s = BigInt(q[0]) + (BigInt(q[1]) << 128n); console.log(f, ts, 'liq', BigInt(l[0]).toString(), 'ETH per STRK', (Number(s) / 2 ** 128) ** 2) } else console.log(f, ts, JSON.stringify(l).slice(0, 160)) }
  let t, n = 0, seen = new Map(), h = await p.getBlockNumber(); do { const e = await p.getEvents({ address: CORE, from_block: { block_number: h - 700000 }, to_block: { block_number: h }, keys: [[hash.getSelectorFromName('Swapped')]], chunk_size: 1000, ...(t ? { continuation_token: t } : {}) }); t = e.continuation_token; n += e.events.length; for (const x of e.events) { const k = x.data.slice(1, 6); if ([k[0], k[1]].includes(S) && [k[0], k[1]].includes(E)) seen.set(k.join(), [x.block_number, x.transaction_hash, x.data]) } } while (t && n < 8000)
  console.log('swaps', n, 'ETH/STRK pools', [...seen.entries()].slice(0, 6)) })()
J
timeout 100 node r.cjs > "$OUT/r.txt" 2>&1
