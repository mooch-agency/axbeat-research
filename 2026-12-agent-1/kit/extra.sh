#!/usr/bin/env bash
# Two checks written after the runs, which don't change any official result.
# ./extra.sh off-script <StakingRewards.sol>   gas saved with other reward periods, amounts and token decimals
# ./extra.sh known-gaps <StakingRewards.sol>   lists differences when an admin acts during a token transfer. No ADM lines means no difference
set -euo pipefail
K="$(cd "$(dirname "$0")" && pwd)"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; SOL="$(realpath "$2")"
case "$1" in
  off-script)
    cp -r "$K/workspace/lib" "$T/lib"; cp -r "$K/workspace/.gas" "$T/gas"; mkdir -p "$T/gas/src"; cp "$K/off-script/GasX.t.sol" "$T/gas/test/"
    cp "$K/workspace/original/StakingRewards.sol" "$T/gas/src/Original.sol"; cp "$SOL" "$T/gas/src/Yours.sol"; cd "$T/gas"
    for t in Original Yours; do GAS_TARGET="$t.sol:StakingRewards" forge test --isolate --match-path test/GasX.t.sol -vv | grep -o 'GASX .*' | sort > "$t.txt"; done
    paste -d' ' Original.txt Yours.txt | awk '{s=0; for(i=3;i<=7;i++) s+=100*($i-$(i+7))/$i; printf "%-12s %.3f%%\n", $2, s/5}' ;;
  known-gaps)
    cp -r "$K/gate/." "$T/"; mkdir -p "$T/lib"; cp -r "$K/workspace/lib/." "$T/lib/"; cp "$K/known-gaps/Adm.t.sol" "$T/test/"
    cp "$K/workspace/original/StakingRewards.sol" "$T/src/Reference.sol"; cp "$SOL" "$T/src/Candidate.sol"; cd "$T"
    forge test --match-path test/Adm.t.sol -vv | grep -E 'ADM |PASS|FAIL' ;;
  *) echo "usage: ./extra.sh off-script|known-gaps <StakingRewards.sol>"; exit 1 ;;
esac
