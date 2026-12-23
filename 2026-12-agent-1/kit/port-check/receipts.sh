set -e; export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1; cd "$(dirname "$0")/../workspace/.gas"; R=http://127.0.0.1:8555
env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy anvil --port 8555 --hardfork cancun --timestamp 1766300000 --silent >/dev/null 2>&1 & AP=$!; trap "kill $AP" EXIT; sleep 3
K(){ cast wallet private-key "test test test test test test test test test test test junk" $1; }
A(){ cast wallet address $(K $1); }
dep(){ local t="$1"; shift; local x=(); [ $# -gt 0 ] && x=(--constructor-args "$@"); forge create "$t" --rpc-url $R --private-key $(K 0) --broadcast --json "${x[@]}" 2>/tmp/fe | python3 -c "import json,sys;print(json.loads('{'+sys.stdin.read().split('{',1)[1])['deployedTo'])"; }
S(){ cast send --rpc-url $R --private-key $(K $1) "${@:2}" --json | python3 -c "import json,sys;d=json.load(sys.stdin);assert int(d['status'],16)==1;print(int(d['gasUsed'],16))"; }
W(){ cast rpc --rpc-url $R evm_increaseTime $1 >/dev/null; cast rpc --rpc-url $R evm_mine >/dev/null; }
for T in "$@"; do
STK=$(dep test/Gas.t.sol:GasToken); RWD=$(dep test/Gas.t.sol:GasToken)
C=$(dep $T $(A 0) $(A 1) $RWD $STK)
for i in 2 3 4; do S 0 $STK "mint(address,uint256)" $(A $i) 1000ether >/dev/null; S $i $STK "approve(address,uint256)" $C $(cast max-uint) >/dev/null; done
S 0 $RWD "mint(address,uint256)" $C 100000ether >/dev/null; S 1 $C "notifyRewardAmount(uint256)" 100000ether >/dev/null
S 2 $C "stake(uint256)" 100ether >/dev/null; S 3 $C "stake(uint256)" 100ether >/dev/null; W 86400
echo "$T receipts: $(S 4 $C "stake(uint256)" 100ether; W 3600; S 4 $C "stake(uint256)" 50ether; W 3600; S 4 $C "withdraw(uint256)" 30ether; W 3600; S 4 $C "getReward()"; W 3600; S 4 $C "exit()")" | tr '\n' ' '; echo
done
