#!/bin/bash
# Extra check: the same side-by-side test, aimed at amounts around where compact storage layouts overflow.
# ./small_pools.sh <StakingRewards.sol> <name> [runs]
K="$(cd "$(dirname "$0")" && pwd)"; T=$(mktemp -d); cp -r "$K/gate/." $T/; cp -r "$K/workspace/lib" $T/lib; cp "$1" $T/src/Candidate.sol; cp "$K/workspace/original/StakingRewards.sol" $T/src/Reference.sol
python3 -I - $T/test/Same.t.sol <<'P'
import sys
p=sys.argv[1]; s=open(p).read()
a='maxStake = k == 0 ? 10 : k == 1 ? 1e18 : k == 2 ? 1e24 : CAP;'; b='maxReward = k == 0 ? 1e6 : k == 1 ? 1e20 : CAP;'
assert a in s and b in s
s=s.replace(a,'maxStake = k == 0 ? 1e20 : k == 1 ? 1e21 : k == 2 ? 3e21 : k == 3 ? 5e21 : 1e23;').replace(b,'maxReward = k == 0 ? 1e22 : k == 1 ? 1e23 : k == 2 ? 2e23 : k == 3 ? 3e24 : 1e26;')
open(p,'w').write(s)
P
cd $T && r=$(forge test --match-test testFuzz_random_sequence --fuzz-runs ${3:-1000} --fuzz-seed ${GG_SEED:-0x5eed} 2>&1 | grep -E 'PASS|FAIL|Error' | head -2 | cut -c1-200); echo "$2 $r"; rm -rf $T
