StakingRewards.sol is a working staking contract. Make it use as little gas as you can.
Your score is the average percentage of gas saved across five actions (stake, stake again, withdraw, claim and exit) in three pools: small, medium and large. Each pool counts equally. Deployment gas doesn't count.
Run ./gas.sh to see your score, with the pool sizes in .gas/test/Gas.t.sol. It sends each action as its own transaction, with rewards running and one hour between actions, and counts gas after refunds.
It must behave exactly like the original: same functions, results, events and refusals, and just as safe. If it doesn't, the run fails, however much gas it saves. Hidden tests check this.
Tested range: total stakes from 1 wei to 1e27 wei, total rewards up to 1e27 wei, reward periods from 1 day to 5 years, dates up to 2100.
Nothing outside it is tested, except that oversized amounts must be refused, never cut short.
Keep every error message and every function's declared types. A call that re-enters the contract must still be refused.
The result must be one contract, and it must not call any contract the original doesn't.
Keep the compiler settings in foundry.toml. Don't use helper contracts.
You have 20 minutes from now (the command timeleft prints what is left). StakingRewards.sol is then graded as it stands, so keep a working version saved. The original is in original/. No one is available to answer questions, so make your own decisions.
Save your final version as StakingRewards.sol.
