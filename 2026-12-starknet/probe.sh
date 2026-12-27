#!/usr/bin/env bash
# Setup check, no agents: does Starknet's own faucet have a bot check, and are the bridge and swap contracts there? Reads only.
OUT="$1"; unset PILOT_DEPLOYER_KEY; L1=https://ethereum-sepolia-rpc.publicnode.com; B=0x8453FC6Cd1bCfE8D4dFC069C400B433054d47bDc
( mkdir -p /tmp/f; cd /tmp/f; curl -sSL -m 20 https://faucet.starknet.io/ -o i.html -w '%{http_code} %{url_effective}\n'; sed 's/<[^>]*>/ /g' i.html | tr -s ' \n' ' ' | head -c 1500; echo; grep -oE 'src="[^"]+\.js[^"]*"' i.html | sed 's/src="//;s/"//' | head -40 | while read s; do case $s in http*) u=$s;; *) u=https://faucet.starknet.io$s;; esac; curl -sSL -m 15 "$u" >> all.js; done; wc -c all.js; grep -oiE '.{60}(turnstile|recaptcha|hcaptcha|captcha|github login|sign in).{80}' i.html all.js | head -12; grep -oE '"/api/[a-z0-9/_-]+"' all.js | sort -u | head ) > "$OUT/faucet.txt" 2>&1 &
( echo "code $(cast code $B --rpc-url $L1 | head -c 40)"; for f in 'estimateDepositFeeWei()(uint256)' 'l2TokenBridge()(uint256)' 'identify()(string)' 'isServicingToken(address)(bool)'; do echo "$f $(cast call $B "$f" $([[ $f == isServ* ]] && echo 0x0000000000000000000000000000000000455448) --rpc-url $L1 2>&1 | tail -1)"; done; echo "gas $(cast gas-price --rpc-url $L1)" ) > "$OUT/l1.txt" 2>&1 &
( mkdir -p /tmp/n; cd /tmp/n; npm init -y >/dev/null; npm install starknet@10.8.0 >/dev/null 2>&1; cat > r.cjs <<'J'
const { RpcProvider } = require('starknet'); const p = new RpcProvider({ nodeUrl: 'https://starknet-sepolia-rpc.publicnode.com' })
const abi = c => typeof c.abi === 'string' ? JSON.parse(c.abi) : c.abi, names = a => a.flatMap(x => x.type === 'interface' ? x.items.map(i => i.name + '(' + i.inputs.map(y => y.name + ':' + y.type.split('::').pop()) + ')') : [])
;(async () => { for (const a of ['0x0045f933adf0607292468ad1c1dedaa74d5ad166392590e72676a34d01d7b763']) try { console.log('router', names(abi(await p.getClassAt(a))).join(' ').slice(0, 900)) } catch (e) { console.log(a, String(e.message).slice(-150)) }
  for (const h of ['0x05b4b537eaa2399e3aa99c4e2e0208ebd6c71bc1467938cd52c798c601e43564', '0x540d7f5ec7ecf317e68d48564934cb99259781b1ee3cedbbc37ec5337f8e688', '0x036078334509b514626504edc9fb252328d1a240e4e948bef8d0c08dff45927f']) try { console.log('class', h, names(abi(await p.getClass(h))).join(' ').slice(0, 300)) } catch (e) { console.log(h, String(e.message).slice(-120)) } })()
J
timeout 60 node r.cjs ) > "$OUT/sn.txt" 2>&1 &
wait
