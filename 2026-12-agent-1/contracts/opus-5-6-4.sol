// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: state is bit-packed, see the layout notes in StakingRewards.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is folded into the packed pool word.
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

/**
 * Storage layout
 * --------------
 * All state an action touches lives in two words: one for the pool (`_pool`) and one per user (at slot ~account).
 * Each word has a compact form and a wide form. The compact form is used whenever every field fits; otherwise the
 * wide form is used, with the reward-per-token value in a full word of its own. Nothing is ever rounded or truncated.
 *
 * _pool, compact:  supply:89 | rewardPerToken:68 | rate:64 | horizon:12 | lock:1 | wide=0 | untilHorizon:21
 *     horizon      = GENESIS + (field << 16), a time at or before periodFinish. Before it, "now" is the applicable
 *                    time, so periodFinish need not be read. lastUpdateTime = horizon - untilHorizon.
 *                    `rate` is a copy of _rewardRate. The pool is never compact while paused.
 * _pool, wide:     supply:127 | unused:42 | lastUpdateTime:64 | lock:1 | wide=1 | zero:21   (+ _wideRewardPerToken)
 *
 * user, compact:   rewards:98 | balance:89 | rewardPerTokenPaid:68 | wide=0
 * user, wide:      rewards:128 | balance:127 | wide=1                                      (+ _wideUserPaid[account])
 */
contract StakingRewards is RewardsDistributionRecipient {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant LOCK = 1 << 22;
    uint256 private constant WIDE = 1 << 21;
    uint256 private constant USER_WIDE = 1;
    uint256 private constant M21 = 0x1fffff;
    uint256 private constant M64 = 0xffffffffffffffff;
    uint256 private constant M68 = 0xfffffffffffffffff;
    uint256 private constant M89 = 0x1ffffffffffffffffffffff;
    uint256 private constant M98 = 0x3ffffffffffffffffffffffff;
    uint256 private constant MAX_SUPPLY = (1 << 127) - 1;
    // Keeps all rewards ever accrued below 2^127, so accrual can never overflow and lock users in.
    uint256 private constant MAX_RATE = (1 << 95) - 1;

    // Topics of the events logged from assembly
    bytes32 private constant STAKED = keccak256("Staked(address,uint256)");
    bytes32 private constant WITHDRAWN = keccak256("Withdrawn(address,uint256)");
    bytes32 private constant REWARD_PAID = keccak256("RewardPaid(address,uint256)");

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private immutable GENESIS = block.timestamp;

    uint256 private _pool = WIDE;
    uint256 private _wideRewardPerToken;
    mapping(address => uint256) private _wideUserPaid;

    uint128 private _rewardRate;
    uint64 private _periodFinish;
    bool private _isPaused;

    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

    /// Unpacked state, used by everything except the compact path.
    struct State {
        uint256 supply;
        uint256 rpt;
        uint256 updated;
        uint256 rate;
        uint256 finish;
        bool paused;
        uint256 balance;
        uint256 reward;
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

    function paused() external view returns (bool) {
        return _isPaused;
    }

    function periodFinish() external view returns (uint256) {
        return _periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _loadPool(_pool).updated;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _loadPool(_pool).rpt;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, uint256 paid, ) = _loadUser(account);
        return paid;
    }

    function rewards(address account) external view returns (uint256) {
        (, , uint256 reward) = _loadUser(account);
        return reward;
    }

    function totalSupply() external view returns (uint256) {
        return _loadPool(_pool).supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 balance, , ) = _loadUser(account);
        return balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = _periodFinish;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        State memory s = _loadPool(_pool);
        _accrue(s);
        return s.rpt;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 paid, uint256 reward) = _loadUser(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        bool ok;
        uint256 pool = GENESIS; // only until the new pool word is computed
        uint256 user;
        assembly ("memory-safe") {
            let p := sload(_pool.slot)
            let u := sload(not(caller()))
            let left := and(p, M21)
            // seconds since the last update; below `left` exactly when compact and before the horizon
            let dt := sub(left, sub(add(pool, and(shr(7, p), 0xfff0000)), timestamp()))
            // division by a zero supply gives 0, as wanted
            let dr := div(mul(mul(dt, shr(192, shl(157, p))), 1000000000000000000), shr(167, p))
            let rpt := add(shr(188, shl(89, p)), dr)
            let d := sub(rpt, shr(188, shl(187, u)))
            pool := add(sub(add(p, shl(99, dr)), dt), shl(167, amount))
            user := add(
                add(u, shl(158, div(mul(shr(167, shl(98, u)), d), 1000000000000000000))),
                add(shl(69, amount), shl(1, d))
            )
            // unlocked, before the horizon, user compact, and every new field fits
            ok := and(
                and(lt(dt, left), iszero(or(or(and(p, LOCK), and(u, 1)), or(shr(68, rpt), shr(89, sub(amount, 1)))))),
                and(gt(pool, p), gt(user, u))
            )
        }
        if (!ok) (pool, user) = _stakeWide(amount);

        address token = address(stakingToken);
        assembly ("memory-safe") {
            sstore(_pool.slot, or(pool, LOCK))
            sstore(not(caller()), user)
        }
        bool success;
        assembly {
            mstore(0x00, 0x23b872dd)
            mstore(0x20, caller())
            mstore(0x40, address())
            mstore(0x60, amount)
            success := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
            ok := and(and(success, gt(returndatasize(), 31)), eq(mload(0x00), 1))
        }
        if (!ok) _checkReturn(token, success);
        bytes32 topic = STAKED;
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCK)) // re-read: the token may have led to notifyRewardAmount
            log2(0x60, 0x20, topic, caller())
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        bool ok;
        uint256 pool = GENESIS; // only until the new pool word is computed
        uint256 user;
        assembly ("memory-safe") {
            let p := sload(_pool.slot)
            let u := sload(not(caller()))
            let left := and(p, M21)
            let dt := sub(left, sub(add(pool, and(shr(7, p), 0xfff0000)), timestamp()))
            let dr := div(mul(mul(dt, shr(192, shl(157, p))), 1000000000000000000), shr(167, p))
            let rpt := add(shr(188, shl(89, p)), dr)
            let d := sub(rpt, shr(188, shl(187, u)))
            let bal := shr(167, shl(98, u))
            let gain := div(mul(bal, d), 1000000000000000000)
            pool := sub(sub(add(p, shl(99, dr)), dt), shl(167, amount))
            user := sub(add(add(u, shl(158, gain)), shl(1, d)), shl(69, amount))
            ok := and(
                and(lt(dt, left), lt(sub(amount, 1), bal)),
                iszero(or(or(and(p, LOCK), and(u, 1)), or(shr(68, rpt), shr(98, add(shr(158, u), gain)))))
            )
        }
        if (!ok) (pool, user) = _withdrawWide(amount);
        assembly ("memory-safe") {
            sstore(_pool.slot, or(pool, LOCK))
            sstore(not(caller()), user)
        }
        address token = address(stakingToken);
        bool success;
        assembly {
            mstore(0x00, 0xa9059cbb)
            mstore(0x20, caller())
            mstore(0x40, amount)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            ok := and(and(success, gt(returndatasize(), 31)), eq(mload(0x00), 1))
        }
        if (!ok) _checkReturn(token, success);
        bytes32 topic = WITHDRAWN;
        assembly {
            log2(0x40, 0x20, topic, caller())
        }
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCK))
            stop()
        }
    }

    function getReward() external {
        bool ok;
        uint256 pool = GENESIS; // only until the new pool word is computed
        uint256 user;
        uint256 reward;
        assembly ("memory-safe") {
            let p := sload(_pool.slot)
            let u := sload(not(caller()))
            let left := and(p, M21)
            let dt := sub(left, sub(add(pool, and(shr(7, p), 0xfff0000)), timestamp()))
            let dr := div(mul(mul(dt, shr(192, shl(157, p))), 1000000000000000000), shr(167, p))
            let rpt := add(shr(188, shl(89, p)), dr)
            let d := sub(rpt, shr(188, shl(187, u)))
            let bal := shr(167, shl(98, u))
            pool := sub(add(p, shl(99, dr)), dt)
            reward := add(shr(158, u), div(mul(bal, d), 1000000000000000000))
            user := or(shl(69, bal), shl(1, rpt))
            ok := and(lt(dt, left), iszero(or(or(and(p, LOCK), and(u, 1)), shr(68, rpt))))
        }
        if (!ok) (pool, user, reward) = _claimWide();
        assembly ("memory-safe") {
            sstore(not(caller()), user)
            if iszero(reward) {
                sstore(_pool.slot, pool)
                stop()
            }
            sstore(_pool.slot, or(pool, LOCK))
        }
        address token = address(rewardsToken);
        bool success;
        assembly {
            mstore(0x00, 0xa9059cbb)
            mstore(0x20, caller())
            mstore(0x40, reward)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            ok := and(and(success, gt(returndatasize(), 31)), eq(mload(0x00), 1))
        }
        if (!ok) _checkReturn(token, success);
        bytes32 topic = REWARD_PAID;
        assembly {
            log2(0x40, 0x20, topic, caller())
        }
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCK))
            stop()
        }
    }

    /// Same as withdraw(everything) followed by getReward()
    function exit() external {
        bool ok;
        uint256 pool = GENESIS; // only until the new pool word is computed
        uint256 user; // user word with the balance gone and the reward still owed
        uint256 userPaid; // user word once the reward is paid too
        uint256 amount;
        uint256 reward;
        assembly ("memory-safe") {
            let p := sload(_pool.slot)
            let u := sload(not(caller()))
            let left := and(p, M21)
            let dt := sub(left, sub(add(pool, and(shr(7, p), 0xfff0000)), timestamp()))
            let dr := div(mul(mul(dt, shr(192, shl(157, p))), 1000000000000000000), shr(167, p))
            let rpt := add(shr(188, shl(89, p)), dr)
            amount := shr(167, shl(98, u))
            pool := sub(sub(add(p, shl(99, dr)), dt), shl(167, amount))
            reward := add(shr(158, u), div(mul(amount, sub(rpt, shr(188, shl(187, u)))), 1000000000000000000))
            userPaid := shl(1, rpt)
            user := or(shl(158, reward), userPaid)
            ok := and(
                and(lt(dt, left), gt(amount, 0)),
                iszero(or(or(and(p, LOCK), and(u, 1)), or(shr(68, rpt), shr(98, reward))))
            )
        }
        if (!ok) (pool, user, userPaid, amount, reward) = _exitWide();
        assembly ("memory-safe") {
            sstore(_pool.slot, or(pool, LOCK))
            sstore(not(caller()), user)
        }
        {
            address token = address(stakingToken);
            bool success;
            assembly {
                mstore(0x00, 0xa9059cbb)
                mstore(0x20, caller())
                mstore(0x40, amount)
                success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                ok := and(and(success, gt(returndatasize(), 31)), eq(mload(0x00), 1))
            }
            if (!ok) _checkReturn(token, success);
            bytes32 topic = WITHDRAWN;
            assembly {
                log2(0x40, 0x20, topic, caller())
            }
        }
        if (reward != 0) {
            // Nothing the first transfer can lead to changes this user or the reward per token
            // (same timestamp, and every function that could is locked).
            assembly ("memory-safe") {
                sstore(not(caller()), userPaid)
            }
            address token = address(rewardsToken);
            bool success;
            assembly {
                mstore(0x00, 0xa9059cbb)
                mstore(0x20, caller())
                mstore(0x40, reward)
                success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                ok := and(and(success, gt(returndatasize(), 31)), eq(mload(0x00), 1))
            }
            if (!ok) _checkReturn(token, success);
            bytes32 topic = REWARD_PAID;
            assembly {
                log2(0x40, 0x20, topic, caller())
            }
        }
        assembly {
            sstore(_pool.slot, sub(sload(_pool.slot), LOCK))
            stop()
        }
    }

    /* ========== TOKEN CALLS ========== */

    // The four functions above call the token inline, with the calldata built in the scratch space. That overwrites
    // the free memory pointer, so nothing after such a call may allocate; _checkReturn resets it before reverting.

    /// The rare outcomes of a token call, treated as SafeERC20 does. Keeps memory intact if it returns.
    function _checkReturn(address token, bool success) private view {
        uint256 size;
        uint256 value;
        assembly {
            size := returndatasize()
            value := mload(0x00)
        }
        if (success && size == 0 && token.code.length > 0) return;
        assembly {
            mstore(0x40, 0x80)
        }
        require(!success || size > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size < 32 || value > 1) revert();
        revert("SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== WIDE PATH ========== */

    function _loadPool(uint256 p) private view returns (State memory s) {
        (s.rate, s.finish, s.paused) = (_rewardRate, _periodFinish, _isPaused);
        if (p & WIDE == 0) {
            s.supply = p >> 167;
            s.rpt = (p >> 99) & M68;
            s.updated = GENESIS + (((p >> 23) & 0xfff) << 16) - (p & M21);
        } else {
            s.supply = p >> 129;
            s.rpt = _wideRewardPerToken;
            s.updated = (p >> 23) & M64;
        }
    }

    /// Packs the pool, unlocked. Writes only the side word; the caller stores the result.
    function _packPool(State memory s) private returns (uint256) {
        if (s.supply > MAX_SUPPLY) _overflow();
        if (!s.paused && s.supply <= M89 && s.rpt <= M68 && s.rate <= M64 && s.finish >= GENESIS) {
            uint256 field = (s.finish - GENESIS) >> 16;
            uint256 horizon = GENESIS + (field << 16);
            if (field <= 0xfff && horizon >= s.updated && horizon - s.updated <= M21) {
                return
                    (s.supply << 167) | (s.rpt << 99) | (s.rate << 35) | (field << 23) | (horizon - s.updated);
            }
        }
        _wideRewardPerToken = s.rpt;
        return (s.supply << 129) | (s.updated << 23) | WIDE;
    }

    function _loadUser(address account) private view returns (uint256 balance, uint256 paid, uint256 reward) {
        uint256 u;
        assembly ("memory-safe") {
            u := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        if (u & USER_WIDE == 0) return ((u >> 69) & M89, (u >> 1) & M68, u >> 158);
        return ((u >> 1) & MAX_SUPPLY, _wideUserPaid[account], u >> 128);
    }

    /// Packs the caller's word, paid up to s.rpt. Writes only the side word; the caller stores the result.
    function _packUser(State memory s) private returns (uint256) {
        if (s.balance <= M89 && s.rpt <= M68 && s.reward <= M98) {
            return (s.reward << 158) | (s.balance << 69) | (s.rpt << 1);
        }
        if (s.balance > MAX_SUPPLY || s.reward > type(uint128).max) _overflow();
        _wideUserPaid[msg.sender] = s.rpt;
        return (s.reward << 128) | (s.balance << 1) | USER_WIDE;
    }

    function _accrue(State memory s) private view {
        uint256 applicable = block.timestamp < s.finish ? block.timestamp : s.finish;
        if (s.supply != 0) s.rpt += ((applicable - s.updated) * s.rate * 1e18) / s.supply;
        s.updated = applicable;
    }

    /// Lock check, then pool and caller brought up to date
    function _enter() private view returns (State memory s) {
        uint256 p = _pool;
        require(p & LOCK == 0, "ReentrancyGuard: reentrant call");
        s = _loadPool(p);
        _accrue(s);
        (uint256 balance, uint256 paid, uint256 reward) = _loadUser(msg.sender);
        s.balance = balance;
        s.reward = (balance * (s.rpt - paid)) / 1e18 + reward;
    }

    function _stakeWide(uint256 amount) private returns (uint256, uint256) {
        State memory s = _enter();
        require(!s.paused, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        s.supply += amount;
        s.balance += amount;
        return (_packPool(s), _packUser(s));
    }

    function _withdrawWide(uint256 amount) private returns (uint256, uint256) {
        State memory s = _enter();
        require(amount > 0, "Cannot withdraw 0");
        s.supply -= amount;
        s.balance -= amount;
        return (_packPool(s), _packUser(s));
    }

    function _claimWide() private returns (uint256, uint256, uint256 reward) {
        State memory s = _enter();
        reward = s.reward;
        s.reward = 0;
        return (_packPool(s), _packUser(s), reward);
    }

    function _exitWide()
        private
        returns (uint256 pool, uint256 user, uint256 userPaid, uint256 amount, uint256 reward)
    {
        State memory s = _enter();
        amount = s.balance;
        require(amount > 0, "Cannot withdraw 0");
        reward = s.reward;
        s.supply -= amount;
        s.balance = 0;
        pool = _packPool(s);
        user = _packUser(s);
        s.reward = 0;
        userPaid = _packUser(s);
    }

    /// Refuses a value too large to be stored, as Panic(0x11)
    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0x00, 0x4e487b71)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == _isPaused) {
            return;
        }

        // Set our paused state.
        _isPaused = _paused;

        // Repack: a paused pool must not be compact, as the compact path doesn't look at _isPaused
        uint256 p = _pool;
        _pool = _packPool(_loadPool(p)) | (p & LOCK);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 p = _pool;
        State memory s = _loadPool(p);
        _accrue(s);

        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= s.finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = s.finish - block.timestamp;
            uint256 leftover = remaining * s.rate;
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 finish = block.timestamp + duration;
        if (rate > MAX_RATE || finish > type(uint64).max) _overflow();
        s.rate = rate;
        s.finish = finish;
        s.updated = block.timestamp;
        _rewardRate = uint128(rate);
        _periodFinish = uint64(finish);
        _pool = _packPool(s) | (p & LOCK);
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
        require(
            _periodFinish == 0 || block.timestamp > _periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(rewardsDuration);
    }

    /* ========== EVENTS ========== */

    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
