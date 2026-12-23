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
    /* ========== STATE VARIABLES ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // slot A: written by every user action
    uint160 private _rpts;
    uint40 private _lastUpdateTime;
    uint40 private _periodFinish;
    bool public paused;

    // slot B
    uint128 private _totalSupply;
    uint128 private _rewardRate;

    struct Account {
        uint96 balance;
        uint160 paid;
    }

    mapping(address => Account) private _accounts;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // keccak256("StakingRewards.reentrancy")
    uint256 private constant _GUARD_SLOT = 0x6c8e2b7a3b8b1f0a9a4d1d5f9b2c7e3f4a5b6c7d8e9f0a1b2c3d4e5f6a7b8c9d;

    /* ========== CONSTRUCTOR ========== */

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

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused) {
            return;
        }
        paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _lastUpdateTime;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _rpts;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _accounts[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 ts = _totalSupply;
        if (ts == 0) {
            return _rpts;
        }
        return _rpts + (((lastTimeRewardApplicable() - _lastUpdateTime) * _rewardRate * 1e18) / ts);
    }

    function earned(address account) public view returns (uint256) {
        Account memory a = _accounts[account];
        return (uint256(a.balance) * (rewardPerToken() - a.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _enter() private {
        uint256 s;
        assembly {
            s := tload(_GUARD_SLOT)
        }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(_GUARD_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(_GUARD_SLOT, 0)
        }
    }

    /// Updates the global accumulator; returns (rpt, totalSupply).
    function _updateGlobal() private returns (uint256 rpt, uint256 ts) {
        uint256 rate;
        uint256 lu;
        uint256 pf;
        assembly {
            let a := sload(_rpts.slot)
            rpt := and(a, 0xffffffffffffffffffffffffffffffffffffffff)
            lu := and(shr(160, a), 0xffffffffff)
            pf := and(shr(200, a), 0xffffffffff)
            let b := sload(_totalSupply.slot)
            ts := and(b, 0xffffffffffffffffffffffffffffffff)
            rate := shr(128, b)
        }
        uint256 lta = block.timestamp < pf ? block.timestamp : pf;
        if (ts != 0) {
            rpt = rpt + (((lta - lu) * rate * 1e18) / ts);
            require(rpt <= type(uint160).max);
        }
        assembly {
            let a := sload(_rpts.slot)
            sstore(_rpts.slot, or(and(a, not(sub(shl(200, 1), 1))), or(rpt, shl(160, lta))))
        }
    }

    function _setTotalSupply(uint256 ts) private {
        assembly {
            let b := sload(_totalSupply.slot)
            sstore(_totalSupply.slot, or(and(b, not(0xffffffffffffffffffffffffffffffff)), ts))
        }
    }

    function _withdraw(uint256 amount) private returns (uint256 rpt, uint256 earnedAmt) {
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts;
        (rpt, ts) = _updateGlobal();
        Account memory a = _accounts[msg.sender];
        earnedAmt = (uint256(a.balance) * (rpt - a.paid)) / 1e18 + rewards[msg.sender];
        ts = ts - amount;
        uint256 bal = uint256(a.balance) - amount;
        _setTotalSupply(ts);
        _accounts[msg.sender] = Account(uint96(bal), uint160(rpt));
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _check(bool ok, uint256 rs, uint256 v) private pure {
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            if (rs < 32 || v > 1) revert();
            require(v == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rs;
        uint256 v;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), value)
            ok := call(gas(), token, 0, m, 68, 0, 0)
            rs := returndatasize()
            if gt(rs, 31) {
                returndatacopy(0, 0, 32)
                v := mload(0)
            }
        }
        _check(ok, rs, v);
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 value) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rs;
        uint256 v;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), to)
            mstore(add(m, 68), value)
            ok := call(gas(), token, 0, m, 100, 0, 0)
            rs := returndatasize()
            if gt(rs, 31) {
                returndatacopy(0, 0, 32)
                v := mload(0)
            }
        }
        _check(ok, rs, v);
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require(!paused, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 ts) = _updateGlobal();
        Account memory a = _accounts[msg.sender];
        uint256 r0 = rewards[msg.sender];
        uint256 e = (uint256(a.balance) * (rpt - a.paid)) / 1e18 + r0;
        require(amount > 0, "Cannot stake 0");
        ts = ts + amount;
        require(ts <= type(uint96).max);
        _setTotalSupply(ts);
        _accounts[msg.sender] = Account(uint96(uint256(a.balance) + amount), uint160(rpt));
        if (e != r0) rewards[msg.sender] = e;
        _safeTransferFrom(stakingToken, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _enter();
        (, uint256 e) = _withdraw(amount);
        rewards[msg.sender] = e;
        _leave();
    }

    function getReward() external {
        _enter();
        (uint256 rpt, ) = _updateGlobal();
        Account memory a = _accounts[msg.sender];
        uint256 reward = (uint256(a.balance) * (rpt - a.paid)) / 1e18 + rewards[msg.sender];
        _accounts[msg.sender].paid = uint160(rpt);
        _payReward(reward);
        _leave();
    }

    function _payReward(uint256 reward) private {
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external {
        _enter();
        (, uint256 e) = _withdraw(_accounts[msg.sender].balance);
        _payReward(e);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _updateGlobal();
        uint256 duration = rewardsDuration;
        uint256 pf = _periodFinish;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * _rewardRate;
            rate = (reward + leftover) / duration;
        }

        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= type(uint128).max);
        uint256 newPf = block.timestamp + duration;
        require(newPf <= type(uint40).max);

        _rewardRate = uint128(rate);
        _lastUpdateTime = uint40(block.timestamp);
        _periodFinish = uint40(newPf);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _periodFinish;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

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
}
