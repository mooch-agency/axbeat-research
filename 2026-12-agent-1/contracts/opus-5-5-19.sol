// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard.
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
    /* ========== STATE ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // slot G1: rewardPerTokenStored (160) | lastUpdateTime (40) | periodFinish (48) | paused (8)
    uint256 private _g1;
    // slot G2: totalSupply (128) | rewardRate (128)
    uint256 private _g2;

    // user slot: userRewardPerTokenPaid (160) | rewards (96)
    mapping(address => uint256) private _user;
    mapping(address => uint256) private _balances;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M48 = (1 << 48) - 1;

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

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== INTERNAL HELPERS ========== */

    function _panicOverflow() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _enter() private {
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
    }

    function _leave() private {
        assembly {
            tstore(0, 0)
        }
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 ltra) {
        rpt = g1 & M160;
        uint256 pf = (g1 >> 200) & M48;
        ltra = block.timestamp < pf ? block.timestamp : pf;
        uint256 ts = g2 & M128;
        if (ts != 0) {
            unchecked {
                rpt += ((ltra - ((g1 >> 160) & M40)) * (g2 >> 128) * 1e18) / ts;
            }
        }
    }

    /// updates global + user reward state; returns (g1 new, g2, user rewards)
    function _update(address account) private returns (uint256 g1, uint256 g2, uint256 rew) {
        g1 = _g1;
        g2 = _g2;
        (uint256 rpt, uint256 ltra) = _rpt(g1, g2);
        if (rpt > M160) _panicOverflow();
        g1 = (g1 & ~((uint256(1) << 200) - 1)) | (ltra << 160) | rpt;
        _g1 = g1;
        uint256 u = _user[account];
        unchecked {
            rew = (_balances[account] * (rpt - (u & M160))) / 1e18 + (u >> 160);
        }
        if (rew > M96) _panicOverflow();
        _user[account] = (rew << 160) | rpt;
    }

    function _safeCall(address token, uint256 len) private {
        assembly {
            if iszero(extcodesize(token)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "SafeERC20: call to non-contract")
                revert(0, 0x64)
            }
            let ok := call(gas(), token, 0, 0x1c, len, 0, 0x20)
            if iszero(ok) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 32)
                mstore(0x44, "SafeERC20: low-level call failed")
                revert(0, 0x64)
            }
            let rs := returndatasize()
            if rs {
                if lt(rs, 0x20) { revert(0, 0) }
                let v := mload(0)
                if gt(v, 1) { revert(0, 0) }
                if iszero(v) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(0x24, 42)
                    mstore(0x44, "SafeERC20: ERC20 operation did n")
                    mstore(0x64, "ot succeed")
                    revert(0, 0x84)
                }
            }
        }
    }

    // calldata is built at 0x1c..: selector at 0x1c, args from 0x20. Clobbers 0x00-0x80 (scratch, free ptr, zero slot), restored below.
    function _transfer(address token, address to, uint256 value) private {
        uint256 fmp;
        assembly {
            fmp := mload(0x40)
            mstore(0, 0xa9059cbb)
            mstore(0x20, to)
            mstore(0x40, value)
        }
        _safeCall(token, 0x44);
        assembly {
            mstore(0x40, fmp)
        }
    }

    function _transferFrom(address token, address from, address to, uint256 value) private {
        uint256 fmp;
        assembly {
            fmp := mload(0x40)
            mstore(0, 0x23b872dd)
            mstore(0x20, from)
            mstore(0x40, to)
            mstore(0x60, value)
        }
        _safeCall(token, 0x64);
        assembly {
            mstore(0x40, fmp)
            mstore(0x60, 0)
        }
    }

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return (_g1 >> 248) != 0;
    }

    function periodFinish() external view returns (uint256) {
        return (_g1 >> 200) & M48;
    }

    function rewardRate() external view returns (uint256) {
        return _g2 >> 128;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g1 >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 & M160;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        return _userOf() & M160;
    }

    function rewards(address) external view returns (uint256) {
        return _userOf() >> 160;
    }

    /// reads _user[first address argument]; the argument is ABI-validated by the caller's decoder
    function _userOf() private view returns (uint256 u) {
        address a;
        assembly {
            a := calldataload(4)
        }
        u = _user[a];
    }

    function totalSupply() external view returns (uint256) {
        return _g2 & M128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _balances[account];
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_g1 >> 200) & M48;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        return rpt;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        uint256 u = _user[account];
        return (_balances[account] * (rpt - (u & M160))) / 1e18 + (u >> 160);
    }

    function getRewardForDuration() external view returns (uint256) {
        return (_g2 >> 128) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        (uint256 g1, uint256 g2, ) = _update(msg.sender);
        require((g1 >> 248) == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g2 & M128) + amount;
        if (ts > M96) _panicOverflow();
        _g2 = (g2 & ~M128) | ts;
        unchecked {
            _balances[msg.sender] += amount;
        }
        _transferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _enter();
        (, uint256 g2, ) = _update(msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        _g2 = g2 - amount;
        _balances[msg.sender] -= amount;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() external {
        _enter();
        (, , uint256 reward) = _update(msg.sender);
        if (reward > 0) {
            _user[msg.sender] &= M160;
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    function exit() external {
        _enter();
        (, uint256 g2, uint256 reward) = _update(msg.sender);
        uint256 amount = _balances[msg.sender];
        require(amount > 0, "Cannot withdraw 0");
        unchecked {
            _g2 = g2 - amount;
        }
        _balances[msg.sender] = 0;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _user[msg.sender] &= M160;
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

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
        uint256 g1 = _g1;
        if (_paused == ((g1 >> 248) != 0)) {
            return;
        }
        _g1 = (g1 & ((uint256(1) << 248) - 1)) | (_paused ? (uint256(1) << 248) : 0);
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 rpt, uint256 ltra) = _rpt(g1, g2);
        if (rpt > M160) _panicOverflow();
        uint256 duration = rewardsDuration;
        uint256 pf = (g1 >> 200) & M48;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (g2 >> 128);
            rate = (reward + leftover) / duration;
        }
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        if (rate > M128) _panicOverflow();
        uint256 newPf = block.timestamp + duration;
        if (newPf > M48) _panicOverflow();
        // lastUpdateTime = block.timestamp
        _g1 = (g1 & (uint256(0xff) << 248)) | (newPf << 200) | (block.timestamp << 160) | rpt;
        _g2 = (g2 & M128) | (rate << 128);
        ltra;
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
        uint256 pf = (_g1 >> 200) & M48;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }
}
