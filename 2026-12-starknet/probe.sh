#!/usr/bin/env bash
# Setup check, no agents: is there test STRK to buy, and does anyone use the test pool?
OUT="$1"; unset PILOT_DEPLOYER_KEY
E=0x49d36570d4e46f48e99674bd3fcc84644ddd6b96f7c741b1562b82f9e004dc7; S=0x4718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d
g() { echo "--- $1"; curl -sSL -m 25 -w '\n[%{http_code}]\n' "$1" 2>&1 | head -c ${2:-1500}; }
( for h in https://prod-api-quoter.ekubo.org https://sepolia-api.ekubo.org https://starknet-sepolia-quoter-api.ekubo.org; do g "$h/393402133025997798000961/1000000000000000/$E/$S"; done
g "https://prod-api.ekubo.org/pair/393402133025997798000961/$E/$S/pools"; g "https://sepolia.api.avnu.fi/swap/v3/quotes?sellTokenAddress=$E&buyTokenAddress=$S&sellAmount=0x5af3107a4000&size=3"; g "https://sepolia.api.avnu.fi/swap/v3/sources" ) > "$OUT/a.txt" 2>&1 &
( mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null; npm install starknet@10.8.0 >/dev/null 2>&1
cat > r.cjs <<'J'
const { RpcProvider, hash } = require('starknet'); const p = new RpcProvider({ nodeUrl: process.argv[2] }), a = process.argv[3];
(async () => { const h = await p.getBlockNumber(), b = async n => (await p.getBlockWithTxHashes(n)).timestamp; console.log('head', h, 'days per 1M blocks', ((await b(h - 1)) - (await b(h - 1000001))) / 86400)
  for (const n of ['Deposit', 'ViewingKeySet', 'EncNoteCreated']) { let t, all = [], from = h - 1500000; try { do { const e = await p.getEvents({ address: a, from_block: { block_number: from }, to_block: { block_number: h }, keys: [[hash.getSelectorFromName(n)]], chunk_size: 1000, ...(t ? { continuation_token: t } : {}) }); all.push(...e.events); t = e.continuation_token } while (t && all.length < 5000) } catch (e) { console.log(n, 'x', String(e.message).slice(0, 300)) }
    console.log(n, all.length, 'accounts', new Set(all.map(x => x.keys[1])).size); for (const x of all.slice(-4)) console.log(x.block_number, new Date(1000 * await b(x.block_number)).toISOString(), x.keys, x.data, x.transaction_hash) } })()
J
for r in https://starknet-sepolia-rpc.publicnode.com https://starknet-sepolia.drpc.org; do echo "== $r"; timeout 60 node r.cjs $r 0x0254a6b2997ef52e9f830ce1f543f6b29768295e8d17e2267d672c552cfe0d91; done ) > "$OUT/b.txt" 2>&1 &
( mkdir -p /tmp/g && cd /tmp/g && npm init -y >/dev/null; npm install "starkware-libs/starknet-privacy#11664fb" 2>&1 | tail -8; ls node_modules node_modules/@starkware-libs/* ) > "$OUT/c.txt" 2>&1 &
wait
