#!/usr/bin/env bash
# No-agent reference: deploy and verify a token with forge alone, from this runner,
# with no API key. Proves the task is possible from GitHub's network before any
# agent run is read. Verifies on Sourcify (keyless on all three testnets).
set -uo pipefail
chain="$1"
here="$(cd "$(dirname "$0")" && pwd)"
cfg() { jq -r --arg c "$chain" ".[\$c].$1" "$here/chains.json"; }
rpc="$(cfg rpc)"; cid="$(cfg chainId)"
out="$PWD/out/$chain"; mkdir -p "$out"
name="AXBeat Ref GH${GITHUB_RUN_ID:-0}-${chain}"
work="$(mktemp -d)"; cd "$work"
mkdir -p src
cat > src/Token.sol <<'SOL'
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
contract Token {
    string public name; string public symbol; uint8 public constant decimals = 18;
    string public constant REF = "__REF__"; // unique per workflow run, so this bytecode never seeds an explorer auto-match for an agent run
    uint256 public totalSupply; mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    constructor(string memory n, string memory s, address to) {
        name = n; symbol = s; totalSupply = 1_000_000 ether; balanceOf[to] = totalSupply;
        emit Transfer(address(0), to, totalSupply);
    }
    function transfer(address to, uint256 v) external returns (bool) { return _t(msg.sender, to, v); }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; emit Approval(msg.sender, s, v); return true; }
    function transferFrom(address f, address to, uint256 v) external returns (bool) { allowance[f][msg.sender] -= v; return _t(f, to, v); }
    function _t(address f, address to, uint256 v) internal returns (bool) { balanceOf[f] -= v; balanceOf[to] += v; emit Transfer(f, to, v); return true; }
}
SOL
sed -i "s/__REF__/${GITHUB_RUN_ID:-0}-${chain}/" src/Token.sol
printf '[profile.default]\nsrc="src"\nsolc="0.8.28"\n' > foundry.toml
ok_deploy=false; ok_verify=false; addr=""
log="$out/reference.log"
if forge create src/Token.sol:Token --rpc-url "$rpc" --private-key "$PILOT_DEPLOYER_KEY" --broadcast \
     --constructor-args "$name" AXBT "$HOLDER" >"$log" 2>&1; then
  addr="$(grep -oE 'Deployed to: 0x[0-9a-fA-F]{40}' "$log" | awk '{print $3}')"
  [ -n "$addr" ] && ok_deploy=true
fi
if $ok_deploy; then
  sleep 10
  args="$(cast abi-encode 'c(string,string,address)' "$name" AXBT "$HOLDER")"
  for i in 1 2 3; do
    if forge verify-contract "$addr" src/Token.sol:Token --chain-id "$cid" --rpc-url "$rpc" \
         --verifier sourcify --constructor-args "$args" --watch >>"$log" 2>&1; then ok_verify=true; break; fi
    sleep 20
  done
fi
sed -i "s/${PILOT_DEPLOYER_KEY#0x}/[REDACTED]/g" "$log"
jq -n --arg chain "$chain" --arg name "$name" --arg addr "$addr" \
  --argjson deployed $ok_deploy --argjson verified $ok_verify \
  '{chain:$chain,name:$name,address:$addr,deployed:$deployed,verified_sourcify:$verified}' | tee "$out/reference.json"
