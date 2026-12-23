import re
b='/tmp/sr/src/package/contracts/'
s=open(b+'StakingRewards.sol').read()
body=s[s.index('contract StakingRewards'):]
body=body.replace('contract StakingRewards is IStakingRewards, RewardsDistributionRecipient, ReentrancyGuard, Pausable','contract StakingRewards is RewardsDistributionRecipient, ReentrancyGuard, Pausable')
body=body.replace('    using SafeMath for uint256;\n','').replace(') public Owned',') Owned').replace('Math.min(block.timestamp, periodFinish)','block.timestamp < periodFinish ? block.timestamp : periodFinish')
rep=[('rewardPerTokenStored.add(\n                lastTimeRewardApplicable().sub(lastUpdateTime).mul(rewardRate).mul(1e18).div(_totalSupply)\n            )','rewardPerTokenStored + (((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * 1e18) / _totalSupply)'),
('_balances[account].mul(rewardPerToken().sub(userRewardPerTokenPaid[account])).div(1e18).add(rewards[account])','(_balances[account] * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + rewards[account]'),
('rewardRate.mul(rewardsDuration)','rewardRate * rewardsDuration'),
('_totalSupply.add(amount)','_totalSupply + amount'),('_balances[msg.sender].add(amount)','_balances[msg.sender] + amount'),
('_totalSupply.sub(amount)','_totalSupply - amount'),('_balances[msg.sender].sub(amount)','_balances[msg.sender] - amount'),
('reward.div(rewardsDuration)','reward / rewardsDuration'),('periodFinish.sub(block.timestamp)','periodFinish - block.timestamp'),
('remaining.mul(rewardRate)','remaining * rewardRate'),('reward.add(leftover).div(rewardsDuration)','(reward + leftover) / rewardsDuration'),
('balance.div(rewardsDuration)','balance / rewardsDuration'),('block.timestamp.add(rewardsDuration)','block.timestamp + rewardsDuration'),
('function notifyRewardAmount(uint256 reward) external only','function notifyRewardAmount(uint256 reward) external override only')]
for a,c in rep:
    assert body.count(a)==1,(a,body.count(a)); body=body.replace(a,c)
assert not re.search(r'\.(add|sub|mul|div)\(',body)
def part(n): 
    t=open(b+n).read(); return t[t.index('// https'):]
owned=part('Owned.sol').replace('constructor(address _owner) public','constructor(address _owner)')
paus=part('Pausable.sol').replace('contract Pausable','abstract contract Pausable').replace('constructor() internal','constructor()').replace('= now;','= block.timestamp;')
rdr=part('RewardsDistributionRecipient.sol').replace('contract RewardsDistributionRecipient is','abstract contract RewardsDistributionRecipient is').replace('(uint256 reward) external;','(uint256 reward) external virtual;')
head='''// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin SafeERC20 (MIT)
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transfer.selector, to, value));
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transferFrom.selector, from, to, value));
    }

    function callOptionalReturn(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");

        (bool success, bytes memory returndata) = address(token).call(data);
        require(success, "SafeERC20: low-level call failed");

        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// OpenZeppelin ReentrancyGuard (MIT)
abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;
    uint256 private _status;

    constructor() {
        _status = _NOT_ENTERED;
    }

    modifier nonReentrant() {
        require(_status != _ENTERED, "ReentrancyGuard: reentrant call");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
}

'''
open('workspace/original/StakingRewards.sol','w').write(head+owned.strip()+'\n\n'+rdr.strip()+'\n\n'+paus.strip()+'\n\n'+body)
# flattened 0.5.16 original
oz='/tmp/sr/oz/package/contracts/'
out='pragma solidity ^0.5.16;\n'
for f in [oz+'math/Math.sol',oz+'math/SafeMath.sol',oz+'token/ERC20/IERC20.sol',oz+'token/ERC20/ERC20Detailed.sol',oz+'utils/Address.sol',oz+'token/ERC20/SafeERC20.sol',oz+'utils/ReentrancyGuard.sol',b+'interfaces/IStakingRewards.sol',b+'Owned.sol',b+'RewardsDistributionRecipient.sol',b+'Pausable.sol',b+'StakingRewards.sol']:
    t=open(f).read(); out+='\n'.join(l for l in t.split('\n') if not l.startswith(('pragma','import')))+'\n'
open('port-check/Original_0.5.16.sol','w').write(out)
