// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, transient re-entry guard, immutable tokens.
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
    /* ========== STORAGE ========== */
    // slot A: rewardPerTokenStored (160) | lastUpdateTime (48) | periodFinish (48)
    uint256 private _a;
    // slot B: totalSupply (96) | rewardRate (128) | paused (8)
    uint256 private _b;
    // user: balance (96) | userRewardPerTokenPaid (160)
    mapping(address => uint256) private _users;
    mapping(address => uint256) private _rewardsX;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant M88 = (1 << 88) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M87 = (1 << 87) - 1;
    uint256 private constant M159 = (1 << 159) - 1;
    uint256 private constant M48 = (1 << 48) - 1;
    uint256 private constant LOCK_SLOT = 0x7b1c5a0e3a7d1f8bd0b7bd3e86f1fa6f7c4c0f2a93c5e3e1b2d1c0a9f8e7d6c5;

    /* ========== EVENTS ========== */
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== OWNED ========== */

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    /* ========== PAUSABLE ========== */

    function paused() external view returns (bool) {
        return (_b >> 224) != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 b = _b;
        bool cur = (b >> 224) != 0;
        if (_paused == cur) {
            return;
        }
        if (_paused) {
            _b = b | (uint256(1) << 224);
            lastPauseTime = block.timestamp;
        } else {
            _b = b & ((1 << 224) - 1);
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        uint256 s;
        assembly {
            s := tload(LOCK_SLOT)
        }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(LOCK_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(LOCK_SLOT, 0)
        }
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _b & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 bal, , ) = _load(_users[account], account);
        return bal;
    }

    function rewards(address account) external view returns (uint256) {
        (, , uint256 rew) = _load(_users[account], account);
        return rew;
    }

    function periodFinish() external view returns (uint256) {
        return _a >> 208;
    }

    function rewardRate() external view returns (uint256) {
        return (_b >> 96) & M128;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_a >> 160) & M48;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _a & M160;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, uint256 paid, ) = _load(_users[account], account);
        return paid;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _a >> 208;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 a, uint256 b) private view returns (uint256) {
        uint256 ts = b & M96;
        if (ts == 0) {
            return a & M160;
        }
        uint256 pf = a >> 208;
        uint256 t = block.timestamp < pf ? block.timestamp : pf;
        return (a & M160) + (((t - ((a >> 160) & M48)) * ((b >> 96) & M128) * 1e18) / ts);
    }

    function rewardPerToken() public view returns (uint256) {
        return _rpt(_a, _b);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 bal, uint256 paid, uint256 rew) = _load(_users[account], account);
        return (bal * (_rpt(_a, _b) - paid)) / 1e18 + rew;
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_b >> 96) & M128) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    // updates global state; returns new rewardPerTokenStored
    function _updateGlobal(uint256 b) private returns (uint256 rpt) {
        uint256 a = _a;
        uint256 pf = a >> 208;
        uint256 t = block.timestamp < pf ? block.timestamp : pf;
        rpt = a & M160;
        uint256 ts = b & M96;
        if (ts != 0) {
            rpt += ((t - ((a >> 160) & M48)) * ((b >> 96) & M128) * 1e18) / ts;
            require(rpt <= M159);
        }
        _a = rpt | (t << 160) | (pf << 208);
    }

    // user word: compact (flag 0): balance 88 | rewards 80 | paid 87
    //            extended (flag 1): balance 96 | paid 159, rewards in _rewardsX
    function _load(uint256 u, address account) private view returns (uint256 bal, uint256 paid, uint256 rew) {
        if (u >> 255 == 0) {
            bal = u & M88;
            rew = (u >> 88) & M80;
            paid = u >> 168;
        } else {
            bal = u & M96;
            paid = (u >> 96) & M159;
            rew = _rewardsX[account];
        }
    }

    function _store(uint256 u, address account, uint256 bal, uint256 paid, uint256 rew) private {
        if (bal <= M88 && rew <= M80 && paid <= M87) {
            _users[account] = bal | (rew << 88) | (paid << 168);
            if (u >> 255 != 0) {
                if (_rewardsX[account] != 0) _rewardsX[account] = 0;
            }
        } else {
            _users[account] = (1 << 255) | bal | (paid << 96);
            uint256 old = u >> 255 != 0 ? _rewardsX[account] : 0;
            if (old != rew) _rewardsX[account] = rew;
        }
    }

    function _transfer(address token, address to, uint256 value) private {
        bool ok;
        assembly {
            let p := mload(0x40)
            mstore(p, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), to)
            mstore(add(p, 36), value)
            ok := call(gas(), token, 0, p, 68, 0, 32)
        }
        _checkResult(token, ok);
    }

    function _transferFrom(address token, address from, address to, uint256 value) private {
        bool ok;
        assembly {
            let p := mload(0x40)
            mstore(p, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), from)
            mstore(add(p, 36), to)
            mstore(add(p, 68), value)
            ok := call(gas(), token, 0, p, 100, 0, 32)
        }
        _checkResult(token, ok);
    }

    function _checkResult(address token, bool ok) private view {
        uint256 rds;
        assembly {
            rds := returndatasize()
        }
        if (rds == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            require(ok, "SafeERC20: low-level call failed");
            return;
        }
        if (!ok) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            revert("SafeERC20: low-level call failed");
        }
        if (rds < 32) revert();
        uint256 r;
        assembly {
            r := mload(0)
        }
        if (r > 1) revert();
        require(r == 1, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 b = _b;
        require((b >> 224) == 0, "This action cannot be performed while the contract is paused");
        uint256 rpt = _updateGlobal(b);
        uint256 u = _users[msg.sender];
        (uint256 bal, uint256 paid, uint256 rew) = _load(u, msg.sender);
        rew = (bal * (rpt - paid)) / 1e18 + rew;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (b & M96) + amount;
        require(ts <= M96);
        _b = (b & ~M96) | ts;
        _store(u, msg.sender, bal + amount, rpt, rew);
        _transferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _enter();
        uint256 b = _b;
        uint256 rpt = _updateGlobal(b);
        uint256 u = _users[msg.sender];
        (uint256 bal, uint256 paid, uint256 rew) = _load(u, msg.sender);
        rew = (bal * (rpt - paid)) / 1e18 + rew;
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (b & M96) - amount;
        bal = bal - amount;
        _b = (b & ~M96) | ts;
        _store(u, msg.sender, bal, rpt, rew);
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() external {
        _enter();
        uint256 rpt = _updateGlobal(_b);
        uint256 u = _users[msg.sender];
        (uint256 bal, uint256 paid, uint256 rew) = _load(u, msg.sender);
        rew = (bal * (rpt - paid)) / 1e18 + rew;
        _store(u, msg.sender, bal, rpt, 0);
        if (rew > 0) {
            _transfer(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
        _leave();
    }

    function exit() external {
        _enter();
        uint256 b = _b;
        uint256 rpt = _updateGlobal(b);
        uint256 u = _users[msg.sender];
        (uint256 bal, uint256 paid, uint256 rew) = _load(u, msg.sender);
        rew = (bal * (rpt - paid)) / 1e18 + rew;
        require(bal > 0, "Cannot withdraw 0");
        _b = b - bal;
        _store(u, msg.sender, 0, rpt, 0);
        _transfer(address(stakingToken), msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (rew > 0) {
            _transfer(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 b = _b;
        _updateGlobal(b);
        uint256 a = _a;
        uint256 pf = a >> 208;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((b >> 96) & M128);
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= M128);
        uint256 newPf = block.timestamp + duration;
        require(newPf <= M48);
        _b = (b & ~(M128 << 96)) | (rate << 96);
        _a = (a & M160) | (block.timestamp << 160) | (newPf << 208);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _transfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _a >> 208;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }
}
