// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: same behaviour as the original, with packed storage.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

/**
 * Storage design
 * --------------
 * Pool word (`_pool`), bit 33 clear = compact layout, the common case, holds everything an action needs:
 *   0 periodFinish:32 | 32 locked | 33 wide = 0 | 34 days:11 | 45 tokens:24 | 69 periodFinish - lastUpdateTime:28
 *   | 97 rewardPerTokenStored:69 | 166 totalSupply:90
 *   where rewardRate = tokens * 1e18 / (days * 86400), i.e. a whole number of tokens over a whole number of days.
 * Bit 33 set = wide layout, used when paused or when any value doesn't fit the compact one:
 *   0 tokens:24 | 32 locked | 33 wide = 1 | 34 days:11 | 45 periodFinish:48 | 93 lastUpdateTime:48 | 141 paused
 *   | 166 totalSupply:90, with rewardPerTokenStored in `_wideRpt` and, if days == 0, rewardRate in `_wideRate`.
 *
 * User word, at slot ~account (cannot meet the low slots or another account's):
 *   0 userRewardPerTokenPaid:75 | 75 wide | 76 rewards:90 | 166 balance:90
 *   If wide, only the balance is in the word; the other two have full slots at ~account - 2^160 and ~account - 2^161.
 *
 * The four user actions run a fast path when the pool and the user are compact, before and after, and the input is
 * valid. Every other case, including every refusal, goes to the plain `_...Slow` functions, which handle all layouts.
 */
contract StakingRewards {
    /* ========== STATE VARIABLES ========== */

    uint256 private _pool;
    uint256 private _wideRpt;
    uint256 private _wideRate;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // The same addresses as numbers, which assembly can use without cleaning
    uint256 private immutable _rewardsToken;
    uint256 private immutable _stakingToken;

    uint256 private constant LOCKED = 1 << 32;
    uint256 private constant WIDE = 1 << 33;
    uint256 private constant USER_WIDE = 1 << 75;

    /// Largest total stake, and largest reward for one period; anything bigger is refused.
    uint256 private constant MAX_AMOUNT = 2 ** 90 - 1;

    struct Pool {
        bool locked;
        bool paused;
        uint256 finish;
        uint256 last;
        uint256 numDays; // 0: rate is not in the tokens / days form
        uint256 tokens;
        uint256 rate;
        uint256 rpt;
        uint256 total;
    }

    struct User {
        uint256 paid;
        uint256 reward;
        uint256 balance;
    }

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address rewardsToken_,
        address stakingToken_
    ) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(rewardsToken_);
        stakingToken = IERC20(stakingToken_);
        _rewardsToken = uint160(rewardsToken_);
        _stakingToken = uint160(stakingToken_);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool >> 166;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadUser(account).balance;
    }

    function paused() external view returns (bool) {
        return _load().paused;
    }

    function periodFinish() external view returns (uint256) {
        return _load().finish;
    }

    function rewardRate() external view returns (uint256) {
        return _load().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _load().last;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _load().rpt;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        return _loadUser(abi.decode(msg.data[4:], (address))).paid;
    }

    function rewards(address) external view returns (uint256) {
        return _loadUser(abi.decode(msg.data[4:], (address))).reward;
    }

    function lastTimeRewardApplicable() external view returns (uint256) {
        return _loadUpdated().last;
    }

    function rewardPerToken() external view returns (uint256) {
        return _loadUpdated().rpt;
    }

    function earned(address account) external view returns (uint256) {
        return _loadUserUpdated(account, _loadUpdated().rpt).reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _load().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS: FAST PATHS ========== */

    // Memory 0x40 and 0x60 are overwritten once a fast path is committed; from there on no Solidity code uses memory
    // (`_checkCall` restores the free memory pointer before it reverts) and the function ends in `stop`.
    // A token reply other than `true` leaves the first assembly block for `_checkCall`. The reply lands on the selector
    // at memory 0, whose last byte isn't 1, so the word can only be 1 if a full word came back.

    function stake(uint256 amount) external {
        uint256 token = _stakingToken;
        uint256 ok;
        assembly ("memory-safe") {
            // Assume the compact layout; anything else sets a bit in the fallback test below.
            let g := sload(_pool.slot)
            let dt := and(g, 0xffffffff) // period end
            dt := sub(and(shr(69, g), 0xfffffff), mul(gt(dt, timestamp()), sub(dt, timestamp())))
            // tokens and days are used in place: 176947200 = 86400 << (45 - 34) evens out their positions
            // reward per token accrued since the last update (0 when nothing is staked)
            let inc :=
                div(
                    mul(
                        mul(
                            dt,
                            div(
                                mul(and(g, 0x1fffffe00000000000), 1000000000000000000),
                                mul(and(g, 0x1ffc00000000), 176947200)
                            )
                        ),
                        1000000000000000000
                    ),
                    shr(166, g)
                )
            let rpt := add(and(shr(97, g), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let dp := sub(rpt, and(u, 0x7ffffffffffffffffff))
            let gained := div(mul(shr(166, u), dp), 1000000000000000000)
            let reward := add(and(shr(76, u), 0x3ffffffffffffffffffffff), gained)
            // 0 < amount <= MAX_AMOUNT - total
            if iszero(or(or(or(and(g, 0x300000000), and(u, 0x8000000000000000000)), or(shr(69, rpt), shr(90, reward))), iszero(lt(sub(amount, 1), shr(166, not(g)))))) {
                let d := shl(166, amount)
                sstore(_pool.slot, add(add(add(g, sub(shl(97, inc), shl(69, dt))), d), 0x100000000)) // takes the lock
                sstore(not(caller()), add(add(u, d), add(shl(76, gained), dp)))
                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                ok := or(call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20), 2)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
                    sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
                    stop()
                }
            }
        }
        if (ok == 0) return _stakeSlow(amount);
        _checkCall(token, ok);
        assembly ("memory-safe") {
            log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
            sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        uint256 token = _stakingToken;
        uint256 ok;
        assembly ("memory-safe") {
            // Assume the compact layout; anything else sets a bit in the fallback test below.
            let g := sload(_pool.slot)
            let dt := and(g, 0xffffffff) // period end
            dt := sub(and(shr(69, g), 0xfffffff), mul(gt(dt, timestamp()), sub(dt, timestamp())))
            // tokens and days are used in place: 176947200 = 86400 << (45 - 34) evens out their positions
            // reward per token accrued since the last update (0 when nothing is staked)
            let inc :=
                div(
                    mul(
                        mul(
                            dt,
                            div(
                                mul(and(g, 0x1fffffe00000000000), 1000000000000000000),
                                mul(and(g, 0x1ffc00000000), 176947200)
                            )
                        ),
                        1000000000000000000
                    ),
                    shr(166, g)
                )
            let rpt := add(and(shr(97, g), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let dp := sub(rpt, and(u, 0x7ffffffffffffffffff))
            let gained := div(mul(shr(166, u), dp), 1000000000000000000)
            let reward := add(and(shr(76, u), 0x3ffffffffffffffffffffff), gained)
            // 0 < amount <= balance
            if iszero(or(or(or(and(g, 0x300000000), and(u, 0x8000000000000000000)), or(shr(69, rpt), shr(90, reward))), iszero(lt(sub(amount, 1), shr(166, u))))) {
                let d := shl(166, amount)
                sstore(_pool.slot, add(sub(add(g, sub(shl(97, inc), shl(69, dt))), d), 0x100000000)) // takes the lock
                sstore(not(caller()), add(sub(u, d), add(shl(76, gained), dp)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                ok := or(call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20), 2)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                    sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
                    stop()
                }
            }
        }
        if (ok == 0) return _withdrawSlow(amount);
        _checkCall(token, ok);
        assembly ("memory-safe") {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
            stop()
        }
    }

    function getReward() external {
        uint256 token = _rewardsToken;
        uint256 ok;
        assembly ("memory-safe") {
            // Assume the compact layout; anything else sets a bit in the fallback test below.
            let g := sload(_pool.slot)
            let dt := and(g, 0xffffffff) // period end
            dt := sub(and(shr(69, g), 0xfffffff), mul(gt(dt, timestamp()), sub(dt, timestamp())))
            // tokens and days are used in place: 176947200 = 86400 << (45 - 34) evens out their positions
            // reward per token accrued since the last update (0 when nothing is staked)
            let inc :=
                div(
                    mul(
                        mul(
                            dt,
                            div(
                                mul(and(g, 0x1fffffe00000000000), 1000000000000000000),
                                mul(and(g, 0x1ffc00000000), 176947200)
                            )
                        ),
                        1000000000000000000
                    ),
                    shr(166, g)
                )
            let rpt := add(and(shr(97, g), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let dp := sub(rpt, and(u, 0x7ffffffffffffffffff))
            let gained := div(mul(shr(166, u), dp), 1000000000000000000)
            let reward := add(and(shr(76, u), 0x3ffffffffffffffffffffff), gained)
            if iszero(or(or(or(and(g, 0x300000000), and(u, 0x8000000000000000000)), or(shr(69, rpt), shr(90, reward))), iszero(reward))) {
                sstore(_pool.slot, add(add(g, sub(shl(97, inc), shl(69, dt))), 0x100000000)) // takes the lock
                sstore(not(caller()), or(shl(166, shr(166, u)), rpt))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                ok := or(call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20), 2)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                    sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
                    stop()
                }
            }
        }
        if (ok == 0) return _getRewardSlow();
        _checkCall(token, ok);
        assembly ("memory-safe") {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
            stop()
        }
    }

    function exit() external {
        uint256 token = _stakingToken;
        uint256 token2 = _rewardsToken;
        uint256 ok;
        uint256 amount;
        uint256 reward;
        uint256 rpt;
        assembly ("memory-safe") {
            // Assume the compact layout; anything else sets a bit in the fallback test below.
            let g := sload(_pool.slot)
            let dt := and(g, 0xffffffff) // period end
            dt := sub(and(shr(69, g), 0xfffffff), mul(gt(dt, timestamp()), sub(dt, timestamp())))
            // tokens and days are used in place: 176947200 = 86400 << (45 - 34) evens out their positions
            // reward per token accrued since the last update (0 when nothing is staked)
            let inc :=
                div(
                    mul(
                        mul(
                            dt,
                            div(
                                mul(and(g, 0x1fffffe00000000000), 1000000000000000000),
                                mul(and(g, 0x1ffc00000000), 176947200)
                            )
                        ),
                        1000000000000000000
                    ),
                    shr(166, g)
                )
            rpt := add(and(shr(97, g), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let dp := sub(rpt, and(u, 0x7ffffffffffffffffff))
            let gained := div(mul(shr(166, u), dp), 1000000000000000000)
            reward := add(and(shr(76, u), 0x3ffffffffffffffffffffff), gained)
            amount := shr(166, u)
            if iszero(or(or(or(and(g, 0x300000000), and(u, 0x8000000000000000000)), or(shr(69, rpt), shr(90, reward))), or(iszero(reward), iszero(amount)))) {
                sstore(_pool.slot, add(sub(add(g, sub(shl(97, inc), shl(69, dt))), shl(166, amount)), 0x100000000)) // takes the lock
                // the reward stays visible as owed until it is sent
                sstore(not(caller()), or(rpt, shl(76, reward)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                ok := or(call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20), 2)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                    sstore(not(caller()), rpt)
                    mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                    mstore(0x20, caller())
                    mstore(0x40, reward)
                    ok := or(call(gas(), token2, 0, 0x1c, 0x44, 0x00, 0x20), 2)
                    amount := 0
                    if and(ok, eq(mload(0x00), 1)) {
                        log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                        sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
                        stop()
                    }
                }
            }
        }
        if (ok == 0) {
            _withdrawSlow(amount);
            return _getRewardSlow();
        }
        if (amount != 0) {
            // the first call's reply is still to be checked
            _checkCall(token, ok);
            assembly ("memory-safe") {
                log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                sstore(not(caller()), rpt)
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                ok := or(call(gas(), token2, 0, 0x1c, 0x44, 0x00, 0x20), 2)
            }
        }
        _checkCall(token2, ok);
        assembly ("memory-safe") {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_pool.slot, sub(sload(_pool.slot), 0x100000000)) // reload: owner calls may have changed it
            stop()
        }
    }

    /* ========== MUTATIVE FUNCTIONS: GENERAL PATHS ========== */

    function _stakeSlow(uint256 amount) private {
        Pool memory p = _loadUpdated();
        require(!p.locked, "ReentrancyGuard: reentrant call");
        require(!p.paused, "This action cannot be performed while the contract is paused");
        User memory u = _loadUserUpdated(msg.sender, p.rpt);
        require(amount > 0, "Cannot stake 0");
        p.total += amount;
        if (p.total > MAX_AMOUNT) {
            // Refused in any case, but if the token refuses it too, with the token's error
            _transferFrom(amount);
            revert("Stake too large");
        }
        u.balance += amount;
        p.locked = true;
        _store(p);
        _storeUser(msg.sender, u);
        _transferFrom(amount);
        _pool &= ~LOCKED;
        emit Staked(msg.sender, amount);
    }

    function _withdrawSlow(uint256 amount) private {
        Pool memory p = _loadUpdated();
        require(!p.locked, "ReentrancyGuard: reentrant call");
        User memory u = _loadUserUpdated(msg.sender, p.rpt);
        require(amount > 0, "Cannot withdraw 0");
        p.total -= amount;
        u.balance -= amount;
        p.locked = true;
        _store(p);
        _storeUser(msg.sender, u);
        _safeTransfer(stakingToken, msg.sender, amount);
        _pool &= ~LOCKED;
        emit Withdrawn(msg.sender, amount);
    }

    function _getRewardSlow() private {
        Pool memory p = _loadUpdated();
        require(!p.locked, "ReentrancyGuard: reentrant call");
        User memory u = _loadUserUpdated(msg.sender, p.rpt);
        uint256 reward = u.reward;
        u.reward = 0;
        p.locked = reward > 0;
        _store(p);
        _storeUser(msg.sender, u);
        if (reward > 0) {
            _safeTransfer(rewardsToken, msg.sender, reward);
            _pool &= ~LOCKED;
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Pool memory p = _loadUpdated();
        uint256 duration = rewardsDuration;
        uint256 amount = reward;
        if (block.timestamp < p.finish) {
            amount += (p.finish - block.timestamp) * p.rate;
        }
        p.rate = amount / duration;

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(p.rate <= balance / duration, "Provided reward too high");
        require(amount <= MAX_AMOUNT && duration < 2 ** 47, "Reward or duration too large");

        p.numDays = 0;
        p.tokens = 0;
        if (amount % 1e18 == 0 && amount / 1e18 < 2 ** 24 && duration % 1 days == 0 && duration / 1 days < 2 ** 11) {
            p.numDays = duration / 1 days;
            p.tokens = amount / 1e18;
        }
        p.last = block.timestamp;
        p.finish = block.timestamp + duration;
        _store(p);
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
        _safeTransfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = _load().finish;
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        Pool memory p = _load();
        // Ensure we're actually changing the state before we do anything
        if (_paused == p.paused) {
            return;
        }
        p.paused = _paused;
        _store(p);
        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function nominateNewOwner(address _owner) external onlyOwner {
        nominatedOwner = _owner;
        emit OwnerNominated(_owner);
    }

    function acceptOwnership() external {
        require(msg.sender == nominatedOwner, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, msg.sender);
        owner = msg.sender;
        nominatedOwner = address(0);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    /* ========== STORAGE LAYOUT ========== */

    function _load() private view returns (Pool memory p) {
        uint256 g = _pool;
        p.locked = g & LOCKED != 0;
        p.total = g >> 166;
        p.numDays = (g >> 34) & 0x7ff;
        if (g & WIDE == 0) {
            p.finish = uint32(g);
            p.tokens = uint24(g >> 45);
            p.last = p.finish - ((g >> 69) & 0xfffffff);
            p.rpt = (g >> 97) & (2 ** 69 - 1);
        } else {
            p.tokens = uint24(g);
            p.finish = uint48(g >> 45);
            p.last = uint48(g >> 93);
            p.paused = (g >> 141) & 1 != 0;
            p.rpt = _wideRpt;
            if (p.numDays == 0) p.rate = _wideRate;
        }
        if (p.numDays != 0) p.rate = (p.tokens * 1e18) / (p.numDays * 1 days);
    }

    /// The pool with rewards brought up to now
    function _loadUpdated() private view returns (Pool memory p) {
        p = _load();
        uint256 applicable = block.timestamp < p.finish ? block.timestamp : p.finish;
        if (p.total != 0) p.rpt += ((applicable - p.last) * p.rate * 1e18) / p.total;
        p.last = applicable;
    }

    function _store(Pool memory p) private {
        uint256 g = (p.total << 166) | (p.locked ? LOCKED : 0) | (p.numDays << 34);
        if (
            !p.paused && (p.numDays != 0 || p.rate == 0) && p.rpt < 2 ** 69 && p.finish < 2 ** 32
                && p.finish - p.last < 2 ** 28
        ) {
            _pool = g | p.finish | (p.tokens << 45) | ((p.finish - p.last) << 69)
                | (p.rpt << 97);
        } else {
            _pool = g | WIDE | p.tokens | (p.finish << 45) | (p.last << 93) | (p.paused ? 1 << 141 : 0);
            _wideRpt = p.rpt;
            if (p.numDays == 0) _wideRate = p.rate;
        }
    }

    function _loadUser(address account) private view returns (User memory u) {
        uint256 slot = ~uint256(uint160(account));
        uint256 word = _sload(slot);
        u.balance = word >> 166;
        if (word & USER_WIDE == 0) {
            u.paid = word & (2 ** 75 - 1);
            u.reward = (word >> 76) & (2 ** 90 - 1);
        } else {
            u.paid = _sload(slot - 2 ** 160);
            u.reward = _sload(slot - 2 ** 161);
        }
    }

    /// The user with rewards brought up to `rpt`
    function _loadUserUpdated(address account, uint256 rpt) private view returns (User memory u) {
        u = _loadUser(account);
        u.reward += (u.balance * (rpt - u.paid)) / 1e18;
        u.paid = rpt;
    }

    function _storeUser(address account, User memory u) private {
        uint256 slot = ~uint256(uint160(account));
        if (u.paid < 2 ** 75 && u.reward < 2 ** 90) {
            _sstore(slot, (u.balance << 166) | (u.reward << 76) | u.paid);
        } else {
            _sstore(slot, (u.balance << 166) | USER_WIDE);
            _sstore(slot - 2 ** 160, u.paid);
            _sstore(slot - 2 ** 161, u.reward);
        }
    }

    function _sload(uint256 slot) private view returns (uint256 value) {
        assembly ("memory-safe") {
            value := sload(slot)
        }
    }

    function _sstore(uint256 slot, uint256 value) private {
        assembly ("memory-safe") {
            sstore(slot, value)
        }
    }

    /* ========== TOKEN CALLS ========== */

    function _transferFrom(uint256 amount) private {
        _callToken(stakingToken, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
    }

    function _safeTransfer(IERC20 token, address to, uint256 amount) private {
        _callToken(token, abi.encodeCall(IERC20.transfer, (to, amount)));
    }

    function _callToken(IERC20 token, bytes memory data) private {
        uint256 ok;
        assembly ("memory-safe") {
            ok := call(gas(), token, 0, add(data, 0x20), mload(data), 0x00, 0x20)
        }
        _checkCall(uint160(address(token)), ok);
    }

    /// Accepts or refuses a token call as SafeERC20 does. Bit 0 of `ok` is the call's success; the first word of
    /// return data is at memory 0. Returns only if the call is accepted.
    function _checkCall(uint256 tokenNumber, uint256 ok) private view {
        address token = address(uint160(tokenNumber));
        uint256 size;
        uint256 value;
        assembly ("memory-safe") {
            size := returndatasize()
            value := mload(0x00)
        }
        if (token.code.length != 0 && ok & 1 != 0) {
            if (size == 0) return; // Return data is optional
            if (size >= 32 && value == 1) return;
        }
        assembly ("memory-safe") {
            mstore(0x40, 0x80)
        }
        require(token.code.length != 0, "SafeERC20: call to non-contract");
        require(ok & 1 != 0, "SafeERC20: low-level call failed");
        require(size < 32 || value != 0, "SafeERC20: ERC20 operation did not succeed");
        revert(); // not a bool
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event PauseChanged(bool isPaused);
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}
