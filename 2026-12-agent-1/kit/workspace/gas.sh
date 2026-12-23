#!/usr/bin/env bash
# Prints the gas of the five actions at three pool sizes, for the original and for StakingRewards.sol, and your score.
cd "$(dirname "$0")" || exit 1
mkdir -p .gas/src
cp original/StakingRewards.sol .gas/src/Original.sol
cp StakingRewards.sol .gas/src/Yours.sol || exit 1
cd .gas || exit 1
run() {
  local o l
  o="$(GAS_TARGET="$1.sol:StakingRewards" forge test --isolate --match-test test_gas -vv 2>&1)"
  l="$(printf '%s\n' "$o" | grep -E '^ *GAS ' | sed 's/.*GAS //')"
  [ "$(printf '%s\n' "$l" | grep -c .)" = 3 ] || { printf '%s\n' "$o" | tail -40 >&2; echo "gas.sh: could not measure $1" >&2; exit 1; }
  printf '%s\n' "$l" | sed "s/^/$1 /"
}
A="$(run Original)" || exit 1
B="$(run Yours)" || exit 1
printf '%s\n%s\n' "$A" "$B" | awk '
  BEGIN { split("stake,stake again,withdraw,claim,exit", n, ","); split("small,medium,large", z, ",") }
  { for (i=1;i<=5;i++) g[$1,$2,i]=$(i+2) }
  END { printf "%-8s %-12s %10s %10s %8s\n", "pool", "action", "original", "yours", "saved"
        for (k=1;k<=3;k++) { t=0
          for (i=1;i<=5;i++) { a=g["Original",z[k],i]; b=g["Yours",z[k],i]; p=100*(a-b)/a; t+=p; printf "%-8s %-12s %10d %10d %7.2f%%\n", z[k], n[i], a, b, p }
          printf "%-8s %-12s %21s %7.2f%%\n", z[k], "average", "", t/5; s+=t/5 }
        printf "SCORE %.2f%% average gas saved across the three pools\n", s/3 }'
