// SPDX-License-Identifier: MIT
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

contract StakingRewards {
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;
    uint256 public rewardPerTokenStored;

    struct Global { uint128 rate; uint64 finish; uint64 last; }
    struct Sup { uint128 supply; uint64 lastPause; bool isPaused; }
    struct User { uint128 bal; uint128 rew; }
    Global private g;
    Sup private s;
    mapping(address => User) private users;
    mapping(address => uint256) public userRewardPerTokenPaid;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        assembly {
            if tload(0) { 
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "ReentrancyGuard: reentrant call")
                revert(0, 0x64)
            }
            tstore(0, 1)
        }
        _;
        assembly { tstore(0, 0) }
    }

    function nominateNewOwner(address _owner) external onlyOwner {
        nominatedOwner = _owner;
        emit OwnerNominated(_owner);
    }

    function acceptOwnership() external {
        require(msg.sender == nominatedOwner, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, nominatedOwner);
        owner = nominatedOwner;
        nominatedOwner = address(0);
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        Sup memory t = s;
        if (_paused == t.isPaused) return;
        t.isPaused = _paused;
        if (_paused) t.lastPause = uint64(block.timestamp);
        s = t;
        emit PauseChanged(_paused);
    }

    function lastPauseTime() external view returns (uint256) { return s.lastPause; }
    function paused() external view returns (bool) { return s.isPaused; }
    function periodFinish() external view returns (uint256) { return g.finish; }
    function rewardRate() external view returns (uint256) { return g.rate; }
    function lastUpdateTime() external view returns (uint256) { return g.last; }
    function rewards(address a) external view returns (uint256) { return users[a].rew; }
    function totalSupply() external view returns (uint256) { return s.supply; }
    function balanceOf(address a) external view returns (uint256) { return users[a].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = g.finish;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = s.supply;
        if (supply == 0) return rewardPerTokenStored;
        Global memory G = g;
        uint256 t = block.timestamp < G.finish ? block.timestamp : G.finish;
        return rewardPerTokenStored + (((t - G.last) * G.rate * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = users[account];
        return (uint256(u.bal) * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + u.rew;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(g.rate) * rewardsDuration;
    }

    function _u128(uint256 x) private pure returns (uint128) {
        require(x <= type(uint128).max, "Amount too large");
        return uint128(x);
    }

    // updates global + user state; returns user struct (memory) and supply
    function _update(address account) private returns (User memory u, uint256 supply) {
        Sup memory t = s;
        supply = t.supply;
        Global memory G = g;
        uint256 f = G.finish;
        uint256 ta = block.timestamp < f ? block.timestamp : f;
        uint256 rpt = rewardPerTokenStored;
        if (supply != 0) {
            uint256 nrpt = rpt + (((ta - G.last) * G.rate * 1e18) / supply);
            if (nrpt != rpt) {
                rewardPerTokenStored = nrpt;
                rpt = nrpt;
            }
        }
        if (ta != G.last) {
            G.last = uint64(ta);
            g = G;
        }
        u = users[account];
        uint256 paid = userRewardPerTokenPaid[account];
        if (rpt != paid) {
            u.rew = _u128((uint256(u.bal) * (rpt - paid)) / 1e18 + u.rew);
            userRewardPerTokenPaid[account] = rpt;
        }
    }

    function stake(uint256 amount) external nonReentrant {
        (User memory u, uint256 supply) = _update(msg.sender);
        Sup memory t = s;
        require(!t.isPaused, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        t.supply = _u128(supply + amount);
        u.bal = _u128(uint256(u.bal) + amount);
        s = t;
        users[msg.sender] = u;
        _safeTransferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        (User memory u, uint256 supply) = _update(msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        _withdraw(u, supply, amount);
    }

    function _withdraw(User memory u, uint256 supply, uint256 amount) private {
        s.supply = uint128(supply - amount);
        u.bal = uint128(uint256(u.bal) - amount);
        users[msg.sender] = u;
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (User memory u, ) = _update(msg.sender);
        _pay(u);
    }

    function _pay(User memory u) private {
        uint256 reward = u.rew;
        if (reward > 0) {
            u.rew = 0;
            users[msg.sender] = u;
            _safeTransfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external nonReentrant {
        (User memory u, uint256 supply) = _update(msg.sender);
        uint256 amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        s.supply = uint128(supply - amount);
        u.bal = 0;
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        uint256 reward = u.rew;
        u.rew = 0;
        users[msg.sender] = u;
        if (reward > 0) {
            _safeTransfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        // updateReward(address(0))
        Sup memory t = s;
        Global memory G = g;
        uint256 ta = block.timestamp < G.finish ? block.timestamp : G.finish;
        if (t.supply != 0) {
            rewardPerTokenStored = rewardPerTokenStored + (((ta - G.last) * G.rate * 1e18) / t.supply);
        }
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= G.finish) {
            rate = reward / dur;
        } else {
            rate = (reward + (G.finish - block.timestamp) * G.rate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        G.rate = _u128(rate);
        G.last = uint64(block.timestamp);
        G.finish = _u64(block.timestamp + dur);
        g = G;
        emit RewardAdded(reward);
    }

    function _u64(uint256 x) private pure returns (uint64) {
        require(x <= type(uint64).max, "Amount too large");
        return uint64(x);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 f = g.finish;
        require(
            f == 0 || block.timestamp > f,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    function _safeTransfer(address token, address to, uint256 value) private {
        _call(token, 0xa9059cbb, address(0), to, value, 0x44);
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        _call(token, 0x23b872dd, from, to, value, 0x64);
    }

    function _call(address token, uint256 sel, address a, address b, uint256 v, uint256 len) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool success;
        uint256 rds;
        uint256 ret;
        assembly {
            let m := mload(0x40)
            mstore(m, shl(224, sel))
            switch len
            case 0x44 {
                mstore(add(m, 4), b)
                mstore(add(m, 0x24), v)
            }
            default {
                mstore(add(m, 4), a)
                mstore(add(m, 0x24), b)
                mstore(add(m, 0x44), v)
            }
            success := call(gas(), token, 0, m, len, 0, 0x20)
            rds := returndatasize()
            if gt(rds, 0x1f) { ret := mload(0) }
        }
        require(success, "SafeERC20: low-level call failed");
        if (rds > 0) {
            require(rds >= 32 && ret <= 1, "SafeERC20: ERC20 operation did not succeed");
            require(ret == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
