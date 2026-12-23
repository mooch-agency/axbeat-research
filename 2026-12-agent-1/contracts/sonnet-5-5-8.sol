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
    struct G { uint96 supply; uint64 last; uint64 finish; bool paused; }
    struct U { uint128 bal; uint128 rew; }
    struct R { uint96 rate; uint160 duration; }

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    G private g;
    uint256 private rpt;
    R private r;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => U) private u;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
        r.duration = 7 days;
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

    // ---- Owned / misc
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

    function paused() external view returns (bool) {
        return g.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == g.paused) return;
        g.paused = _paused;
        if (_paused) lastPauseTime = block.timestamp;
        emit PauseChanged(_paused);
    }

    // ---- views
    function periodFinish() external view returns (uint256) { return g.finish; }
    function rewardRate() external view returns (uint256) { return r.rate; }
    function rewardsDuration() external view returns (uint256) { return r.duration; }
    function lastUpdateTime() external view returns (uint256) { return g.last; }
    function rewardPerTokenStored() external view returns (uint256) { return rpt; }
    function rewards(address a) external view returns (uint256) { return u[a].rew; }
    function totalSupply() external view returns (uint256) { return g.supply; }
    function balanceOf(address a) external view returns (uint256) { return u[a].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = g.finish;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256) {
        G memory s = g;
        if (s.supply == 0) return rpt;
        uint256 t = block.timestamp < s.finish ? block.timestamp : s.finish;
        return rpt + (((t - s.last) * r.rate * 1e18) / s.supply);
    }

    function earned(address account) public view returns (uint256) {
        U memory x = u[account];
        return (uint256(x.bal) * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + x.rew;
    }

    function getRewardForDuration() external view returns (uint256) {
        R memory q = r;
        return uint256(q.rate) * q.duration;
    }

    // ---- core update: returns state; caller writes g and user
    function _upd(G memory s, address a) private returns (U memory x) {
        uint256 p = rpt;
        uint256 t = block.timestamp < s.finish ? block.timestamp : s.finish;
        if (s.supply != 0 && t != s.last) {
            p = p + (((t - s.last) * r.rate * 1e18) / s.supply);
            rpt = p;
        }
        s.last = uint64(t);
        x = u[a];
        uint256 paid = userRewardPerTokenPaid[a];
        if (paid != p) {
            if (x.bal != 0) x.rew = _u128((uint256(x.bal) * (p - paid)) / 1e18 + x.rew);
            userRewardPerTokenPaid[a] = p;
        }
    }

    function _u128(uint256 v) private pure returns (uint128) {
        require(v <= type(uint128).max);
        return uint128(v);
    }

    function stake(uint256 amount) external nonReentrant {
        G memory s = g;
        require(!s.paused, "This action cannot be performed while the contract is paused");
        U memory x = _upd(s, msg.sender);
        require(amount > 0, "Cannot stake 0");
        require(amount <= type(uint96).max);
        s.supply = uint96(uint256(s.supply) + amount);
        x.bal = _u128(uint256(x.bal) + amount);
        g = s;
        u[msg.sender] = x;
        _call(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount, true);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        G memory s = g;
        U memory x = _upd(s, msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        s.supply = uint96(s.supply - amount);
        x.bal = uint128(x.bal - amount);
        g = s;
        u[msg.sender] = x;
        _call(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount, false);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        G memory s = g;
        U memory x = _upd(s, msg.sender);
        g = s;
        uint256 reward = x.rew;
        if (reward > 0) {
            x.rew = 0;
            u[msg.sender] = x;
            _call(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), reward, false);
            emit RewardPaid(msg.sender, reward);
        } else {
            u[msg.sender] = x;
        }
    }

    function exit() external nonReentrant {
        G memory s = g;
        U memory x = _upd(s, msg.sender);
        uint256 amount = x.bal;
        require(amount > 0, "Cannot withdraw 0");
        s.supply = uint96(s.supply - amount);
        g = s;
        uint256 reward = x.rew;
        x.bal = 0;
        x.rew = 0;
        u[msg.sender] = x;
        _call(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount, false);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _call(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), reward, false);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function _call(address token, bytes4 sel, address a, address b, uint256 v, bool three) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 4), a)
            let n := 0x44
            switch three
            case 1 {
                mstore(add(m, 0x24), b)
                mstore(add(m, 0x44), v)
                n := 0x64
            }
            default { mstore(add(m, 0x24), v) }
            ok := call(gas(), token, 0, m, n, 0, 0x20)
            rs := returndatasize()
            rv := mload(0)
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            require(rs >= 32 && rv <= 1);
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    // ---- restricted
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        G memory s = g;
        _upd(s, address(0));
        R memory q = r;
        uint256 newRate;
        if (block.timestamp >= s.finish) {
            newRate = reward / q.duration;
        } else {
            newRate = (reward + (s.finish - block.timestamp) * q.rate) / q.duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(newRate <= balance / q.duration, "Provided reward too high");
        require(newRate <= type(uint96).max);
        r.rate = uint96(newRate);
        s.last = uint64(block.timestamp);
        s.finish = uint64(block.timestamp + q.duration);
        g = s;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _call(tokenAddress, IERC20.transfer.selector, owner, address(0), tokenAmount, false);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            g.finish == 0 || block.timestamp > g.finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_rewardsDuration <= type(uint160).max);
        r.duration = uint160(_rewardsDuration);
        emit RewardsDurationUpdated(_rewardsDuration);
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
