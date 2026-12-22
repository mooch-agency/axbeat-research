#!/usr/bin/env bash
# Prints the gas of the five actions for the original and for StakingRewards.sol, and your score.
cd "$(dirname "$0")" || exit 1
mkdir -p .gas/src
cp original/StakingRewards.sol .gas/src/Original.sol
cp StakingRewards.sol .gas/src/Yours.sol || exit 1
cd .gas || exit 1
run() {
  local o l
  o="$(GAS_TARGET="$1.sol:StakingRewards" forge test --isolate --match-test test_gas -vv 2>&1)"
  l="$(printf '%s\n' "$o" | grep -E '^ *GAS ' | sed 's/.*GAS //')"
  [ -n "$l" ] || { printf '%s\n' "$o" | tail -40 >&2; echo "gas.sh: could not measure $1" >&2; exit 1; }
  printf '%s' "$l"
}
A="$(run Original)" || exit 1
B="$(run Yours)" || exit 1
printf '%s\n%s\n' "$A" "$B" | awk '
  BEGIN { split("stake,stake again,withdraw,claim,exit", n, ",") }
  NR==1 { for (i=1;i<=5;i++) a[i]=$i }
  NR==2 { printf "%-12s %10s %10s %8s\n", "action", "original", "yours", "saved"
          for (i=1;i<=5;i++) { p=100*(a[i]-$i)/a[i]; t+=p; printf "%-12s %10d %10d %7.2f%%\n", n[i], a[i], $i, p }
          printf "SCORE %.2f%% average gas saved\n", t/5 }'
