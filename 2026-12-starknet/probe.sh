#!/usr/bin/env bash
# Setup check, no agents: can our test ETH reach Starknet's test network, and does the documented install work?
OUT="$1"; unset PILOT_DEPLOYER_KEY
g() { echo "--- $1"; curl -sSL -m 25 -w '\n[%{http_code}]\n' "$1" 2>&1 | head -c ${2:-1500}; }
W=0x4200000000000000000000000000000000000006; L1W=0xfFf9976782d46CC05630D1f6eBAb18b2324d6B14; AW=0x980B62Da83eFf3D4576C647993b0c1D7faf17c73
( for h in https://testnet.across.to/api; do g "$h/available-routes?destinationChainId=11155111" 1500; g "$h/suggested-fees?inputToken=$W&outputToken=$L1W&originChainId=11155420&destinationChainId=11155111&amount=3000000000000000" 1500; g "$h/suggested-fees?inputToken=$AW&outputToken=$L1W&originChainId=421614&destinationChainId=11155111&amount=2000000000000000" 800; done
g "https://sepolia.api.avnu.fi/swap/v3/quotes?sellTokenAddress=0x49d36570d4e46f48e99674bd3fcc84644ddd6b96f7c741b1562b82f9e004dc7&buyTokenAddress=0x4718f5a0fc34cc1af16a1cdee98ffb20c31f5cd61d6ab07201858f4287c938d&sellAmount=0x38d7ea4c68000" 1200
curl -sSL -m 25 "https://api.layerswap.io/api/v2/networks?version=sandbox" | python3 -c "import json,sys; d=json.load(sys.stdin); print([n.get('name') for n in d.get('data',[])])" ) > "$OUT/a.txt" 2>&1 &
( R=https://starknet-sepolia-rpc.publicnode.com; P=0x0254a6b2997ef52e9f830ce1f543f6b29768295e8d17e2267d672c552cfe0d91
mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null; npm install starknet@10.8.0 2>&1 | tail -2
cat > r.cjs <<'J'
const { RpcProvider, hash } = require('starknet'); const p = new RpcProvider({ nodeUrl: process.argv[2] });
(async () => { const a = process.argv[3]; const c = await p.getClassAt(a); const abi = typeof c.abi === 'string' ? JSON.parse(c.abi) : c.abi
  for (const i of abi.filter(x => x.type === 'interface')) for (const f of i.items) if (f.state_mutability === 'view' && !f.inputs.length) { try { console.log(f.name, await p.callContract({ contractAddress: a, entrypoint: f.name, calldata: [] })) } catch (e) { console.log(f.name, 'x', String(e.message).slice(0, 80)) } }
  console.log(JSON.stringify(abi.filter(x => x.type === 'event').map(x => x.name)))
  const h = await p.getBlockNumber(); for (const n of ['Deposit', 'ViewingKeySet', 'EncNoteCreated', 'Withdrawal']) { try { const e = await p.getEvents({ address: a, from_block: { block_number: h - 40000 }, to_block: 'latest', keys: [[hash.getSelectorFromName(n)]], chunk_size: 100 }); console.log(n, e.events.length, e.events.slice(-3).map(x => [x.block_number, x.keys[1], x.transaction_hash])) } catch (e) { console.log(n, 'x', String(e.message).slice(0, 200)) } } })()
J
timeout 90 node r.cjs $R $P ) > "$OUT/b.txt" 2>&1 &
( mkdir -p /tmp/g && cd /tmp/g && git clone -q --depth 1 --branch PRIVACY-0.14.3-RC.8 https://github.com/starkware-libs/starknet-privacy r && cd r && ls && cat package.json | head -40; cd sdk && cat package.json | head -60 && time npm install 2>&1 | tail -5 && time npm run build 2>&1 | tail -8; ls dist | head ) > "$OUT/c.txt" 2>&1 &
wait
