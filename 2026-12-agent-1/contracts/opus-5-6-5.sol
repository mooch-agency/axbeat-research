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

// OpenZeppelin SafeERC20 (MIT), only used on cold paths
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

// https://docs.synthetix.io/contracts/Owned
contract Owned {
    address public owner;
    address public nominatedOwner;

    constructor(address _owner) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}

// https://docs.synthetix.io/contracts/RewardsDistributionRecipient
abstract contract RewardsDistributionRecipient is Owned {
    address public rewardsDistribution;

    function notifyRewardAmount(uint256 reward) external virtual;

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }
}

// https://docs.synthetix.io/contracts/Pausable
abstract contract Pausable is Owned {
    uint public lastPauseTime;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused()) {
            return;
        }

        // Set our paused state.
        _writePaused(_paused);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    function paused() public view virtual returns (bool);

    function _writePaused(bool _paused) internal virtual;

    event PauseChanged(bool isPaused);
}

/**
 * Storage is packed so that a user action normally touches two slots: one global, one per user.
 *
 * Global slot `_pool`, low bits first:
 *   90 total supply | 82 rewardPerTokenStored | 30 rate code | 20 remaining | 32 periodFinish | 1 locked | 1 extended
 *   - remaining is periodFinish - lastUpdateTime (lastUpdateTime never exceeds periodFinish).
 *   - rate code m means rewardRate == m * 1e18 / 7 days, i.e. m whole tokens over the default duration.
 *   When a value doesn't fit that form, or the contract is paused, `extended` is set. The rate code then holds the
 *   high bits of remaining, and `_poolExt` holds:
 *   96 rewardRate | 159 high bits of rewardPerTokenStored | 1 paused
 *
 * User slot (USER_SLOT | account), low bits first:
 *   90 balance | 90 rewards | 75 userRewardPerTokenPaid | 1 extended
 *   When extended, (USER_EXT_SLOT | account) holds: 128 high bits of paid | 128 high bits of rewards
 *
 * Amounts that would not fit are refused, never truncated.
 */
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    uint256 private _pool;
    uint256 private _poolExt;

    uint256 private constant MASK_90 = (1 << 90) - 1;
    uint256 private constant MASK_82 = (1 << 82) - 1;
    uint256 private constant MASK_75 = (1 << 75) - 1;
    uint256 private constant MASK_32 = (1 << 32) - 1;
    uint256 private constant MASK_30 = (1 << 30) - 1;
    uint256 private constant MASK_20 = (1 << 20) - 1;
    uint256 private constant LOCKED = 1 << 254;
    uint256 private constant EXTENDED = 1 << 255;

    // Outside the range of the ordinary slots, and disjoint for every account
    uint256 private constant USER_SLOT = 1 << 160;
    uint256 private constant USER_EXT_SLOT = 1 << 161;

    bytes32 private constant STAKED_TOPIC = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    bytes32 private constant WITHDRAWN_TOPIC = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    bytes32 private constant REWARD_PAID_TOPIC = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

    struct Pool {
        uint256 supply;
        uint256 rpt;
        uint256 rate;
        uint256 remaining;
        uint256 finish;
        uint256 locked; // LOCKED or 0
        bool paused;
    }

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) Owned(_owner) {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool & MASK_90;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _load(USER_SLOT | uint160(account)) & MASK_90;
    }

    function paused() public view override returns (bool) {
        return _pool & EXTENDED != 0 && _poolExt >> 255 != 0;
    }

    function periodFinish() external view returns (uint256) {
        return (_pool >> 222) & MASK_32;
    }

    function rewardRate() external view returns (uint256) {
        return _readPool().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        Pool memory p = _readPool();
        return p.finish - p.remaining;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _readPool().rpt;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (, , paid) = _readUser(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward, ) = _readUser(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = (_pool >> 222) & MASK_32;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _readPool();
        _accrue(p);
        return p.rpt;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _readUser(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _readPool().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each action is one update of both slots, then the token call with LOCKED set, then the event.
    // Views and errors at every external call match a plain implementation. The assembly builds calldata over the
    // free memory pointer; the only Solidity that runs afterwards is _checkUnusualCall, which restores it.

    function stake(uint256 amount) external {
        (uint256 pool, uint256 user) = _update();
        if (pool >= EXTENDED) _requireNotPaused();
        address token = address(stakingToken);
        bool ok;
        bool usual;
        assembly {
            // 0 < amount <= MASK_90 - total supply. The balance is part of the total supply, so it fits too.
            usual := lt(sub(amount, 1), sub(MASK_90, and(pool, MASK_90)))
        }
        if (!usual) _refuseStake(pool & MASK_90, amount);
        assembly {
            sstore(_pool.slot, add(add(pool, amount), LOCKED))
            sstore(or(caller(), USER_SLOT), add(user, amount))
            mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
            mstore(0x20, caller())
            mstore(0x40, address())
            mstore(0x60, amount)
            ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
            usual := and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), ok))
        }
        if (!usual) _checkUnusualCall(token, ok);
        assembly {
            // Read again: the owner or rewards distributor may have changed it during the call
            sstore(_pool.slot, sub(sload(_pool.slot), LOCKED))
            mstore(0x00, amount)
            log2(0x00, 0x20, STAKED_TOPIC, caller())
            stop()
        }
    }

    function withdraw(uint256 amount) public {
        (uint256 pool, uint256 user) = _update();
        address token = address(stakingToken);
        bool ok;
        bool usual;
        assembly {
            usual := lt(sub(amount, 1), and(user, MASK_90)) // 0 < amount <= balance
        }
        if (!usual) _refuseWithdraw(amount);
        assembly {
            // balance <= total supply, so neither subtraction borrows
            sstore(_pool.slot, add(sub(pool, amount), LOCKED))
            sstore(or(caller(), USER_SLOT), sub(user, amount))
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            usual := and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), ok))
        }
        if (!usual) _checkUnusualCall(token, ok);
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCKED))
            mstore(0x00, amount)
            log2(0x00, 0x20, WITHDRAWN_TOPIC, caller())
            stop()
        }
    }

    function getReward() public {
        (uint256 pool, uint256 user) = _update();
        address token = address(rewardsToken);
        bool ok;
        bool usual;
        uint256 reward;
        assembly {
            reward := and(shr(90, user), MASK_90)
        }
        if (user >= EXTENDED) reward = _takeRewardExt(reward);
        assembly {
            sstore(or(caller(), USER_SLOT), sub(user, shl(90, and(reward, MASK_90))))
            if iszero(reward) {
                sstore(_pool.slot, pool)
                stop()
            }
            sstore(_pool.slot, add(pool, LOCKED))
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, reward)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            usual := and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), ok))
        }
        if (!usual) _checkUnusualCall(token, ok);
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCKED))
            mstore(0x00, reward)
            log2(0x00, 0x20, REWARD_PAID_TOPIC, caller())
            stop()
        }
    }

    /// Same as withdraw(balance) then getReward(). The second update would be a no-op, as no time passes in between.
    /// The lock is held throughout, so the user's slots can't change during the first transfer.
    function exit() external {
        (uint256 pool, uint256 user) = _update();
        address token = address(stakingToken);
        bool ok;
        bool usual;
        uint256 amount = user & MASK_90;
        if (amount == 0) _refuseWithdraw(0);
        assembly {
            sstore(_pool.slot, add(sub(pool, amount), LOCKED))
            user := sub(user, amount)
            sstore(or(caller(), USER_SLOT), user)
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            usual := and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), ok))
        }
        if (!usual) _checkUnusualCall(token, ok);
        assembly {
            mstore(0x00, amount)
            log2(0x00, 0x20, WITHDRAWN_TOPIC, caller())
            amount := and(shr(90, user), MASK_90) // now the reward
        }
        if (user >= EXTENDED) amount = _takeRewardExt(amount);
        token = address(rewardsToken);
        assembly {
            if iszero(amount) {
                sstore(_pool.slot, sub(sload(_pool.slot), LOCKED))
                stop()
            }
            sstore(or(caller(), USER_SLOT), sub(user, shl(90, and(amount, MASK_90))))
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            usual := and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), ok))
        }
        if (!usual) _checkUnusualCall(token, ok);
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCKED))
            mstore(0x00, amount)
            log2(0x00, 0x20, REWARD_PAID_TOPIC, caller())
            stop()
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _readPool();
        _accrue(p);
        uint256 duration = rewardsDuration;
        if (block.timestamp >= p.finish) {
            p.rate = reward / duration;
        } else {
            uint256 leftover = (p.finish - block.timestamp) * p.rate;
            p.rate = (reward + leftover) / duration;
        }
        // Rates that don't fit are refused
        require(p.rate >> 96 == 0, "Provided reward too high");
        _pool = _packPool(p);

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(p.rate <= balance / duration, "Provided reward too high");

        p.finish = block.timestamp + duration;
        p.remaining = duration;
        require(p.finish <= MASK_32, "Reward period ends too late");
        _pool = _packPool(p);
        emit RewardAdded(reward);
    }

    // Added to support recovering LP Rewards from other systems to be distributed to holders
    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        // If it's SNX we have to query the token symbol to ensure its not a proxy or underlying
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        // Cannot recover the staking token or the rewards token
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = (_pool >> 222) & MASK_32;
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    function _writePaused(bool _paused) internal override {
        Pool memory p = _readPool();
        p.paused = _paused;
        _pool = _packPool(p);
    }

    /* ========== POOL STATE ========== */

    /// updateReward(msg.sender) and the re-entry check. Returns both packed slots, up to date; the caller stores them.
    function _update() private returns (uint256 pool, uint256 user) {
        bool done;
        assembly {
            pool := sload(_pool.slot)
            if lt(pool, LOCKED) {
                let elapsed := shr(222, pool) // periodFinish
                elapsed := sub(
                    and(shr(202, pool), MASK_20), mul(gt(elapsed, timestamp()), sub(elapsed, timestamp()))
                )
                // elapsed * rate * 1e18 / supply, below 2^(20 + 71 + 60). div gives 0 when the supply is 0.
                let added := div(
                    mul(mul(elapsed, 1000000000000000000), div(mul(and(shr(172, pool), MASK_30), 1000000000000000000), 604800)),
                    and(pool, MASK_90)
                )
                let rpt := add(and(shr(90, pool), MASK_82), added)
                user := sload(or(caller(), USER_SLOT))
                let balance_ := and(user, MASK_90)
                // below 2^(90 + 75) when the condition underneath holds
                let reward := add(
                    div(mul(balance_, sub(rpt, shr(180, user))), 1000000000000000000), and(shr(90, user), MASK_90)
                )
                if iszero(or(or(shr(255, user), shr(75, rpt)), shr(90, reward))) {
                    pool := sub(add(pool, shl(90, added)), shl(202, elapsed))
                    user := or(or(balance_, shl(90, reward)), shl(180, rpt))
                    done := 1
                }
            }
        }
        if (!done) return _updateExt();
    }

    /// The same for the cases that don't fit the one-slot layouts.
    function _updateExt() private returns (uint256, uint256) {
        Pool memory p = _readPool();
        require(p.locked == 0, "ReentrancyGuard: reentrant call");
        _accrue(p);
        return (_packPool(p), _updateUserExt(p.rpt));
    }

    /// Being paused always sets EXTENDED.
    function _requireNotPaused() private view {
        require(!paused(), "This action cannot be performed while the contract is paused");
    }

    function _accrue(Pool memory p) private view {
        uint256 remaining = p.finish > block.timestamp ? p.finish - block.timestamp : 0;
        if (p.supply != 0) p.rpt += ((p.remaining - remaining) * p.rate * 1e18) / p.supply;
        p.remaining = remaining;
    }

    function _readPool() private view returns (Pool memory p) {
        uint256 pool = _pool;
        p.supply = pool & MASK_90;
        p.rpt = (pool >> 90) & MASK_82;
        p.remaining = (pool >> 202) & MASK_20;
        p.finish = (pool >> 222) & MASK_32;
        p.locked = pool & LOCKED;
        uint256 code = (pool >> 172) & MASK_30;
        if (pool & EXTENDED == 0) {
            p.rate = code * 1e18 / 7 days;
        } else {
            uint256 ext = _poolExt;
            p.remaining |= code << 20;
            p.rate = ext & ((1 << 96) - 1);
            p.rpt |= ((ext << 1) >> 97) << 82;
            p.paused = ext >> 255 != 0;
        }
    }

    /// Returns the value for `_pool` and, only if it is needed, writes `_poolExt`.
    function _packPool(Pool memory p) private returns (uint256 pool) {
        // The only whole number of tokens that could give this rate over 7 days
        uint256 code = (p.rate * 7 days + 1e18 - 1) / 1e18;
        if (
            p.paused || p.rpt > MASK_82 || p.remaining > MASK_20 || code > MASK_30 || code * 1e18 / 7 days != p.rate
        ) {
            require(p.rpt >> 241 == 0 && p.rate >> 96 == 0 && p.remaining >> 50 == 0, "Value too large");
            code = p.remaining >> 20;
            uint256 ext = p.rate | ((p.rpt >> 82) << 96) | (p.paused ? 1 << 255 : 0);
            if (ext != _poolExt) _poolExt = ext;
            pool = EXTENDED;
        }
        pool |= p.supply | ((p.rpt & MASK_82) << 90) | (code << 172) | ((p.remaining & MASK_20) << 202)
            | (p.finish << 222) | p.locked;
    }

    /* ========== USER STATE ========== */

    function _updateUserExt(uint256 rpt) private returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _readUser(msg.sender);
        reward = (balance * (rpt - paid)) / 1e18 + reward;
        require(rpt >> 203 == 0 && reward >> 218 == 0, "Value too large");
        uint256 ext = (rpt >> 75) | ((reward >> 90) << 128);
        uint256 user = balance | ((reward & MASK_90) << 90) | ((rpt & MASK_75) << 180);
        if (ext != 0) {
            user |= EXTENDED;
            _store(USER_EXT_SLOT | uint160(msg.sender), ext);
        }
        return user;
    }

    /// Zeroes the high bits of the caller's rewards and returns the full amount.
    function _takeRewardExt(uint256 reward) private returns (uint256) {
        uint256 ext = _load(USER_EXT_SLOT | uint160(msg.sender));
        _store(USER_EXT_SLOT | uint160(msg.sender), uint128(ext));
        return reward | ((ext >> 128) << 90);
    }

    function _readUser(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 user = _load(USER_SLOT | uint160(account));
        balance = user & MASK_90;
        reward = (user >> 90) & MASK_90;
        paid = (user >> 180) & MASK_75;
        if (user >= EXTENDED) {
            uint256 ext = _load(USER_EXT_SLOT | uint160(account));
            paid |= uint256(uint128(ext)) << 75;
            reward |= (ext >> 128) << 90;
        }
    }

    /* ========== HELPERS ========== */

    function _load(uint256 slot) private view returns (uint256 value) {
        assembly ("memory-safe") {
            value := sload(slot)
        }
    }

    function _store(uint256 slot, uint256 value) private {
        assembly ("memory-safe") {
            sstore(slot, value)
        }
    }

    /// SafeERC20's checks, for anything but a call that succeeded and returned true.
    /// Expects the first word of the return data at memory 0.
    function _checkUnusualCall(address token, bool ok) private view {
        assembly {
            mstore(0x40, 0x80) // the callers wrote over the free memory pointer
        }
        require(ok, "SafeERC20: low-level call failed");
        uint256 size;
        uint256 value;
        assembly ("memory-safe") {
            size := returndatasize()
            value := mload(0x00)
        }
        if (size == 0) {
            // Return data is optional
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        } else {
            // Malformed booleans revert without a message, as in abi.decode
            if (size < 32 || value > 1) revert();
            require(value != 0, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /// Too large an amount fails in checked maths if the sum overflows, and otherwise as if in the token.
    function _refuseStake(uint256 supply, uint256 amount) private pure {
        require(amount > 0, "Cannot stake 0");
        supply = supply + amount;
        revert("SafeERC20: low-level call failed");
    }

    function _refuseWithdraw(uint256 amount) private pure {
        require(amount > 0, "Cannot withdraw 0");
        assembly ("memory-safe") {
            // Panic(0x11), arithmetic underflow
            mstore(0x00, shl(224, 0x4e487b71))
            mstore(0x04, 0x11)
            revert(0x00, 0x24)
        }
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
