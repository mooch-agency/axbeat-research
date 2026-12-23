// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28. Gas-optimised.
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

    // slot X: rewardPerTokenStored | lastUpdateTime | periodFinish | paused
    uint160 private _rpts;
    uint40 private _lastUpdateTime;
    uint40 private _periodFinish;
    bool public paused;

    // slot Y: rewardRate | totalSupply
    uint128 private _rewardRate;
    uint96 private _totalSupply;

    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    struct User {
        uint96 balance;
        uint160 paid;
    }

    mapping(address => User) private _users;
    mapping(address => uint256) public rewards;

    uint256 private constant _LOCK_SLOT = 0x1f3c5b0d3e1e2a4f8a6b7c9d0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b;

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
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

    /* ========== GUARD ========== */

    modifier nonReentrant() {
        uint256 s;
        assembly { s := tload(_LOCK_SLOT) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(_LOCK_SLOT, 1) }
        _;
        assembly { tstore(_LOCK_SLOT, 0) }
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
        return _users[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rptCalc(uint256 rpts, uint256 ts, uint256 rate, uint256 pf, uint256 lut) private view returns (uint256 r, uint256 ltra) {
        ltra = block.timestamp < pf ? block.timestamp : pf;
        if (ts == 0) return (rpts, ltra);
        unchecked {
            // rate < 2^128, time < 2^40, 1e18 < 2^60: no overflow
            r = rpts + ((ltra - lut) * rate * 1e18) / ts;
        }
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rptCalc(_rpts, _totalSupply, _rewardRate, _periodFinish, _lastUpdateTime);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _users[account];
        return (uint256(u.balance) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    /// Updates rewardPerTokenStored and lastUpdateTime; returns new rpts and current totalSupply.
    function _updateGlobal() private returns (uint256 rpt, uint256 ts) {
        (rpt, ts, ) = _updateGlobalX();
    }

    function _updateGlobalX() private returns (uint256 rpt, uint256 ts, uint256 x) {
        assembly {
            x := sload(_rpts.slot)
            let y := sload(_rewardRate.slot)
            let rate := and(y, 0xffffffffffffffffffffffffffffffff)
            ts := and(shr(128, y), 0xffffffffffffffffffffffff)
            let old := and(x, 0xffffffffffffffffffffffffffffffffffffffff)
            let lut := and(shr(160, x), 0xffffffffff)
            let pf := and(shr(200, x), 0xffffffffff)
            let ltra := pf
            if lt(timestamp(), pf) { ltra := timestamp() }
            rpt := old
            if ts {
                rpt := add(old, div(mul(mul(sub(ltra, lut), rate), 1000000000000000000), ts))
                if gt(rpt, 0xffffffffffffffffffffffffffffffffffffffff) { revert(0, 0) }
            }
            let nx := or(and(x, not(0xffffffffffffffffffffffffffffffffffffffffffffffffff)), or(rpt, shl(160, ltra)))
            if iszero(eq(nx, x)) { sstore(_rpts.slot, nx) }
        }
    }

    /// Updates rewards[account]; returns user slot key, balance and rewards.
    function _updateUser(address account, uint256 rpt, bool pay) private returns (uint256 uk, uint256 bal, uint256 rew) {
        assembly {
            mstore(0, account)
            mstore(32, _users.slot)
            uk := keccak256(0, 64)
            mstore(32, rewards.slot)
            let rk := keccak256(0, 64)
            let u := sload(uk)
            bal := and(u, 0xffffffffffffffffffffffff)
            let d := sub(rpt, shr(96, u))
            let p := mul(bal, d)
            if iszero(eq(div(p, d), bal)) { if d {
                mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x11)
                revert(0, 36)
            } }
            let old := sload(rk)
            rew := add(div(p, 1000000000000000000), old)
            if lt(rew, old) {
                mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x11)
                revert(0, 36)
            }
            switch pay
            case 0 { if iszero(eq(rew, old)) { sstore(rk, rew) } }
            default { if old { sstore(rk, 0) } }
        }
    }

    function _writeUser(uint256 uk, uint256 bal, uint256 rpt) private {
        assembly {
            sstore(uk, or(bal, shl(96, rpt)))
        }
    }

    /// Calls token with calldata at memory [ptr, ptr+len); SafeERC20 semantics.
    function _safeCall(address token, uint256 ptr, uint256 len) private {
        assembly {
            if iszero(extcodesize(token)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(36, 31)
                mstore(68, "SafeERC20: call to non-contract")
                revert(0, 100)
            }
            let ok := call(gas(), token, 0, ptr, len, 0, 0x20)
            if iszero(ok) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(36, 32)
                mstore(68, "SafeERC20: low-level call failed")
                revert(0, 100)
            }
            let rds := returndatasize()
            if rds {
                if lt(rds, 32) { revert(0, 0) }
                let v := mload(0)
                if gt(v, 1) { revert(0, 0) }
                if iszero(v) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 42)
                    mstore(68, "SafeERC20: ERC20 operation did n")
                    mstore(100, "ot succeed")
                    revert(0, 132)
                }
            }
        }
    }

    function _transfer(IERC20 token, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), to)
            mstore(add(ptr, 36), value)
        }
        _safeCall(address(token), ptr, 68);
    }

    function _transferFromSender(IERC20 token, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), address())
            mstore(add(ptr, 68), value)
        }
        _safeCall(address(token), ptr, 100);
    }

    /* ========== MUTATIVE ========== */

    function stake(uint256 amount) external nonReentrant {
        (uint256 rpt, uint256 ts, uint256 x) = _updateGlobalX();
        require((x >> 240) & 0xff == 0, "This action cannot be performed while the contract is paused");
        (uint256 uk, uint256 bal, ) = _updateUser(msg.sender, rpt, false);
        require(amount > 0, "Cannot stake 0");
        uint256 nts = ts + amount;
        require(nts <= type(uint96).max);
        _totalSupply = uint96(nts);
        unchecked {
            _writeUser(uk, bal + amount, rpt);
        }
        _transferFromSender(stakingToken, amount);
        emit Staked(msg.sender, amount);
    }

    function _withdraw(uint256 amount, uint256 rpt, uint256 ts, uint256 uk, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint96(ts - amount);
        _writeUser(uk, bal - amount, rpt);
        _transfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 reward) private {
        if (reward > 0) {
            _transfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 uk, uint256 bal, ) = _updateUser(msg.sender, rpt, false);
        _withdraw(amount, rpt, ts, uk, bal);
    }

    function getReward() external nonReentrant {
        (uint256 rpt, ) = _updateGlobal();
        (uint256 uk, uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt, true);
        _writeUser(uk, bal, rpt);
        _payReward(rew);
    }

    function exit() external nonReentrant {
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 uk, uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt, true);
        _withdraw(bal, rpt, ts, uk, bal);
        _payReward(rew);
    }

    /* ========== RESTRICTED ========== */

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
        uint256 npf = block.timestamp + duration;
        require(npf <= type(uint40).max);

        _rewardRate = uint128(rate);
        _lastUpdateTime = uint40(block.timestamp);
        _periodFinish = uint40(npf);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _transfer(IERC20(tokenAddress), owner, tokenAmount);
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

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
}
