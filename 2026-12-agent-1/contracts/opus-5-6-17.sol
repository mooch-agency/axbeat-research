// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28,
// with OpenZeppelin's SafeERC20 and ReentrancyGuard behaviour. Storage is packed to save gas.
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
 * Storage layout
 *
 * _pool (one word, the only pool word used on the usual path), from the top bit down:
 *   228..255 remaining   periodFinish - lastUpdateTime
 *   196..227 periodFinish
 *   195      EXT         0 = compact layout, 1 = extended layout
 *   194      LOCK        re-entry guard
 *   193      PAUSED
 *   0..192   compact:    192 WIDE | 181..191 period in days | 151..180 whole reward tokens (1e18) in the period
 *                        | rewardPerTokenStored (bits w..150) | total supply (bits 0..w-1), w = WIDE ? 90 : 80
 *            extended:   low 103 bits of rewardPerTokenStored | 90 bits of total supply
 * _poolExt is used by the extended layout only: rewardPerTokenStored >> 103 (160 bits) | rewardRate (96 bits)
 *
 * The compact layout is used while it holds every value exactly; otherwise the pool moves to the extended one.
 *
 * User word, at slot ~account:
 *   255 OVERFLOW | 180..254 low 75 bits of userRewardPerTokenPaid | 90..179 low 90 bits of rewards | 0..89 balance
 * If OVERFLOW is set, slot ~account ^ (1 << 160) holds userRewardPerTokenPaid >> 75 (160 bits) | rewards >> 90 (96 bits)
 *
 * Bounds that make the unchecked maths safe: supply < 2^90, rewardRate < 2^96, timestamps < 2^32 are enforced on
 * entry. So rewardPerToken < 2^188, and as balance <= supply, balance * (rewardPerToken increase) < 2^188 too.
 */
contract StakingRewards {
    /* ========== STATE VARIABLES ========== */

    uint256 private _pool;
    uint256 private _poolExt;
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant EXT = 1 << 195;
    uint256 private constant LOCK = 1 << 194;
    uint256 private constant EXT_OR_LOCK = 3 << 194;
    uint256 private constant PAUSED = 1 << 193;
    uint256 private constant FINISH_MASK = 0xffffffff << 196;
    // FINISH_MASK, PAUSED, days and tokens
    uint256 private constant KEEP_MASK = ((0xffffffff << 45) | (1 << 42) | ((1 << 41) - 1)) << 151;
    uint256 private constant MAX_SUPPLY = (1 << 90) - 1;
    uint256 private constant MASK80 = (1 << 80) - 1;
    uint256 private constant MASK96 = (1 << 96) - 1;
    uint256 private constant MASK103 = (1 << 103) - 1;
    uint256 private constant MASK151 = (1 << 151) - 1;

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

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return _pool & PAUSED != 0;
    }

    function periodFinish() public view returns (uint256) {
        return uint32(_pool >> 196);
    }

    function rewardRate() public view returns (uint256) {
        return _rate(_pool);
    }

    function lastUpdateTime() external view returns (uint256) {
        uint256 g = _pool;
        return uint32(g >> 196) - (g >> 228);
    }

    function rewardPerTokenStored() external view returns (uint256) {
        (, uint256 perToken) = _stored(_pool);
        return perToken;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (,, uint256 paid) = _user(_userWord(account), account);
        return paid;
    }

    function rewards(address account) external view returns (uint256) {
        (, uint256 reward,) = _user(_userWord(account), account);
        return reward;
    }

    function totalSupply() external view returns (uint256) {
        (uint256 supply,) = _stored(_pool);
        return supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _userWord(account) & MAX_SUPPLY;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (, uint256 perToken,) = _accrued(_pool);
        return perToken;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _user(_userWord(account), account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each action first tries _step, which handles the usual case (compact pool, no user overflow word) cheaply.
    // Anything else, including every refusal, goes through the matching _slow function.

    function stake(uint256 amount) external {
        uint256 g = _pool;
        uint256 u = _userWord(msg.sender);
        unchecked {
            (uint256 nextPool, uint256 nextUser, uint256 reward) = _step(g, u, amount);
            bool slow;
            assembly {
                // no fast result, amount == 0, amount > MAX_SUPPLY, or paused
                slow := or(or(iszero(nextPool), iszero(amount)), or(shr(90, amount), and(shr(193, g), 1)))
            }
            if (slow) {
                _slowStake(g, u, amount);
            } else {
                assembly {
                    sstore(_pool.slot, nextPool)
                    sstore(not(caller()), or(nextUser, shl(90, reward)))
                }
            }
        }
        IERC20 token = stakingToken;
        bool success;
        bytes32 topic = Staked.selector;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd)
            mstore(add(m, 0x20), caller())
            mstore(add(m, 0x40), address())
            mstore(add(m, 0x60), amount)
            success := call(gas(), token, 0, add(m, 0x1c), 0x64, 0, 0x20)
            if and(and(eq(mload(0), 1), gt(returndatasize(), 0x1f)), success) {
                log2(add(m, 0x60), 0x20, topic, caller())
                sstore(_pool.slot, and(sload(_pool.slot), not(LOCK)))
                stop()
            }
        }
        _check(token, success);
        emit Staked(msg.sender, amount);
        _unlock();
    }

    function withdraw(uint256 amount) external {
        uint256 g = _pool;
        uint256 u = _userWord(msg.sender);
        unchecked {
            (uint256 nextPool, uint256 nextUser, uint256 reward) = _step(g, u, 0 - amount);
            bool slow;
            assembly {
                // no fast result, amount == 0, or amount > balance
                slow := or(iszero(nextPool), iszero(lt(sub(amount, 1), and(u, MAX_SUPPLY))))
            }
            if (slow) {
                _slowWithdraw(g, u, amount);
            } else {
                assembly {
                    sstore(_pool.slot, nextPool)
                    sstore(not(caller()), or(nextUser, shl(90, reward)))
                }
            }
        }
        _pay(stakingToken, amount, Withdrawn.selector);
        _unlock();
    }

    function getReward() external {
        uint256 g = _pool;
        uint256 u = _userWord(msg.sender);
        (uint256 nextPool, uint256 nextUser, uint256 reward) = _step(g, u, 0);
        if (nextPool == 0) {
            reward = _slowGetReward(g, u);
        } else {
            assembly {
                sstore(not(caller()), nextUser)
                // no token call, no lock
                sstore(_pool.slot, xor(nextPool, shl(194, iszero(reward))))
            }
        }
        if (reward != 0) {
            _pay(rewardsToken, reward, RewardPaid.selector);
            _unlock();
        }
    }

    /// withdraw(balance) then getReward(), under one lock. Nothing accrues in between: the timestamp is the same.
    function exit() external {
        uint256 g = _pool;
        uint256 u = _userWord(msg.sender);
        uint256 amount = u & MAX_SUPPLY;
        unchecked {
            (uint256 nextPool, uint256 nextUser, uint256 reward) = _step(g, u, 0 - amount);
            // amount is never 0 on the fast path
            if (amount == 0) nextPool = 0;
            if (nextPool == 0) {
                (reward, nextUser) = _slowWithdraw(g, u, amount);
            } else {
                assembly {
                    sstore(_pool.slot, nextPool)
                    sstore(not(caller()), or(nextUser, shl(90, reward)))
                }
            }
            _pay(stakingToken, amount, Withdrawn.selector);
            if (reward != 0) {
                // The user word cannot have changed during the call, because of the lock
                if (nextPool == 0) _saveUser(_userWord(msg.sender), 0, 0, nextUser);
                else _setUserWord(nextUser);
                _pay(rewardsToken, reward, RewardPaid.selector);
            }
        }
        _unlock();
    }

    /**
     * Accrues rewards for the pool and the caller, and adds delta (modulo 2^256) to the supply and the balance.
     * Writes nothing. nextPool has LOCK set; nextUser has rewards of 0. The caller must check that delta is valid.
     * Returns nextPool = 0 if the pool is locked or anything is, or would become, too big for the compact layout.
     */
    function _step(uint256 g, uint256 u, uint256 delta)
        private
        view
        returns (uint256 nextPool, uint256 nextUser, uint256 reward)
    {
        assembly {
            let mask := MAX_SUPPLY
            let w := add(80, mul(10, and(shr(192, g), 1)))
            let v := and(g, MASK151)
            let perToken := shr(w, v)
            let supply := xor(v, shl(w, perToken))
            let remaining := and(shr(196, g), 0xffffffff)
            remaining := mul(gt(remaining, timestamp()), sub(remaining, timestamp()))
            // As _rate and _accrued
            perToken :=
                add(
                    perToken,
                    div(
                        mul(
                            mul(sub(shr(228, g), remaining), 1000000000000000000),
                            div(
                                mul(and(shr(151, g), 0x3fffffff), 1000000000000000000),
                                mul(and(shr(181, g), 0x7ff), 86400)
                            )
                        ),
                        supply
                    )
                )
            v := and(u, mask)
            // paid needs no mask: if the OVERFLOW bit is set the result is discarded
            reward :=
                add(div(mul(v, sub(perToken, shr(180, u))), 1000000000000000000), and(shr(90, u), mask))
            nextUser := or(add(v, delta), shl(180, perToken))

            supply := add(supply, delta)
            v := gt(supply, MASK80)
            w := add(80, mul(10, v))
            if iszero(
                or(
                    or(shr(sub(151, w), perToken), gt(or(supply, reward), mask)),
                    or(shr(255, u), and(g, EXT_OR_LOCK))
                )
            ) {
                nextPool :=
                    or(
                        or(or(shl(228, remaining), and(g, KEEP_MASK)), or(LOCK, shl(192, v))),
                        or(shl(w, perToken), supply)
                    )
            }
        }
    }

    function _slowStake(uint256 g, uint256 u, uint256 amount) private {
        require(g & LOCK == 0, "ReentrancyGuard: reentrant call");
        require(g & PAUSED == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        (uint256 supply, uint256 perToken, uint256 remaining) = _accrued(g);
        unchecked {
            if (amount > MAX_SUPPLY - supply) _panic();
            _savePool(g, supply + amount, perToken, remaining, LOCK);
            (uint256 balance, uint256 reward) = _settle(u, perToken);
            _saveUser(u, balance + amount, reward, perToken);
        }
    }

    function _slowWithdraw(uint256 g, uint256 u, uint256 amount) private returns (uint256 reward, uint256 perToken) {
        require(g & LOCK == 0, "ReentrancyGuard: reentrant call");
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply;
        uint256 remaining;
        uint256 balance;
        (supply, perToken, remaining) = _accrued(g);
        (balance, reward) = _settle(u, perToken);
        if (amount > balance) _panic();
        unchecked {
            _savePool(g, supply - amount, perToken, remaining, LOCK);
            _saveUser(u, balance - amount, reward, perToken);
        }
    }

    function _slowGetReward(uint256 g, uint256 u) private returns (uint256 reward) {
        require(g & LOCK == 0, "ReentrancyGuard: reentrant call");
        (uint256 supply, uint256 perToken, uint256 remaining) = _accrued(g);
        uint256 balance;
        (balance, reward) = _settle(u, perToken);
        _savePool(g, supply, perToken, remaining, reward == 0 ? 0 : LOCK);
        _saveUser(u, balance, 0, perToken);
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

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        uint256 g = _pool;
        if (_paused == (g & PAUSED != 0)) {
            return;
        }
        _pool = g ^ PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g = _pool;
        uint256 duration = rewardsDuration;
        uint256 total = reward;
        uint256 finish = uint32(g >> 196);
        if (block.timestamp < finish) {
            total += (finish - block.timestamp) * _rate(g);
        }
        uint256 rate = total / duration;

        // Ensure the provided reward amount is not more than the balance in the contract.
        require(rate <= rewardsToken.balanceOf(address(this)) / duration, "Provided reward too high");

        // Refuse what the packed storage cannot hold.
        finish = block.timestamp + duration;
        if (rate > MASK96 || duration >> 28 != 0 || finish >> 32 != 0) _panic();

        (uint256 supply, uint256 perToken,) = _accrued(g);
        uint256 next = (g & PAUSED) | (finish << 196);
        if (total % 1e18 == 0 && total < 1e18 << 30 && duration % 1 days == 0 && duration < 1 days << 11) {
            next |= ((duration / 1 days) << 181) | ((total / 1e18) << 151);
        } else {
            next |= EXT;
            _poolExt = ((perToken >> 103) << 96) | rate;
        }
        _savePool(next, supply, perToken, duration, g & LOCK);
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
        _transfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        // periodFinish is 0 before the first period
        require(
            block.timestamp > periodFinish(),
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== POOL WORD ========== */

    function _rate(uint256 g) private view returns (uint256 rate) {
        if (g & EXT != 0) return _poolExt & MASK96;
        assembly {
            // division by zero gives zero: no period yet, no rate
            rate := div(mul(and(shr(151, g), 0x3fffffff), 1000000000000000000), mul(and(shr(181, g), 0x7ff), 86400))
        }
    }

    /// Supply and rewardPerTokenStored
    function _stored(uint256 g) private view returns (uint256 supply, uint256 perToken) {
        if (g & EXT != 0) {
            supply = g & MAX_SUPPLY;
            perToken = ((_poolExt >> 96) << 103) | ((g >> 90) & MASK103);
        } else {
            assembly {
                let w := add(80, mul(10, and(shr(192, g), 1)))
                let v := and(g, MASK151)
                perToken := shr(w, v)
                supply := xor(v, shl(w, perToken))
            }
        }
    }

    /// Supply, rewardPerToken now, and periodFinish - lastTimeRewardApplicable
    function _accrued(uint256 g) private view returns (uint256 supply, uint256 perToken, uint256 remaining) {
        (supply, perToken) = _stored(g);
        uint256 rate = _rate(g);
        assembly {
            let finish := and(shr(196, g), 0xffffffff)
            remaining := mul(gt(finish, timestamp()), sub(finish, timestamp()))
            // division by zero gives zero: nothing accrues while nothing is staked
            perToken :=
                add(perToken, div(mul(mul(sub(shr(228, g), remaining), rate), 1000000000000000000), supply))
        }
    }

    /// g gives periodFinish, paused, and the rate; lock is LOCK or 0
    function _savePool(uint256 g, uint256 supply, uint256 perToken, uint256 remaining, uint256 lock) private {
        unchecked {
            if (g & EXT == 0) {
                uint256 wide;
                uint256 w;
                assembly {
                    wide := gt(supply, MASK80)
                    w := add(80, mul(10, wide))
                }
                if (perToken >> (151 - w) == 0) {
                    _pool = (remaining << 228) | (g & KEEP_MASK) | lock | (wide << 192) | (perToken << w) | supply;
                    return;
                }
                _poolExt = ((perToken >> 103) << 96) | _rate(g);
            } else {
                uint256 x = _poolExt;
                if (x >> 96 != perToken >> 103) _poolExt = ((perToken >> 103) << 96) | (x & MASK96);
            }
            _pool = (remaining << 228) | (g & (FINISH_MASK | PAUSED)) | EXT | lock | ((perToken & MASK103) << 90)
                | supply;
        }
    }

    /// Reads the word again: the owner or the distributor may have changed it during the token call
    function _unlock() private {
        assembly {
            sstore(_pool.slot, and(sload(_pool.slot), not(LOCK)))
        }
    }

    /* ========== USER WORD ========== */

    function _userWord(address account) private view returns (uint256 u) {
        assembly {
            u := sload(not(shr(96, shl(96, account))))
        }
    }

    function _setUserWord(uint256 u) private {
        assembly {
            sstore(not(caller()), u)
        }
    }

    function _overflowSlot(address account) private pure returns (uint256) {
        return ~uint256(uint160(account)) ^ (1 << 160);
    }

    function _user(uint256 u, address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        balance = u & MAX_SUPPLY;
        reward = (u >> 90) & MAX_SUPPLY;
        paid = (u >> 180) & ((1 << 75) - 1);
        if (u >> 255 != 0) {
            uint256 slot = _overflowSlot(account);
            uint256 o;
            assembly {
                o := sload(slot)
            }
            reward |= (o & MASK96) << 90;
            paid |= (o >> 96) << 75;
        }
    }

    /// The caller's balance, and rewards earned up to perToken
    function _settle(uint256 u, uint256 perToken) private view returns (uint256 balance, uint256 reward) {
        uint256 paid;
        (balance, reward, paid) = _user(u, msg.sender);
        unchecked {
            reward += (balance * (perToken - paid)) / 1e18;
        }
    }

    /// u is the caller's word as it is stored now
    function _saveUser(uint256 u, uint256 balance, uint256 reward, uint256 paid) private {
        uint256 next = (paid << 181 >> 1) | ((reward & MAX_SUPPLY) << 90) | balance;
        uint256 o = ((paid >> 75) << 96) | (reward >> 90);
        if (o | (u >> 255) != 0) {
            uint256 slot = _overflowSlot(msg.sender);
            assembly {
                sstore(slot, o)
            }
            if (o != 0) next |= 1 << 255;
        }
        _setUserWord(next);
    }

    /* ========== TOKEN CALLS, EVENTS AND ERRORS ========== */

    /// Transfers to the caller, then logs the event of the form (address indexed user, uint256 amount)
    function _pay(IERC20 token, uint256 amount, bytes32 topic) private {
        bool success;
        bool fine;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb)
            mstore(add(m, 0x20), caller())
            mstore(add(m, 0x40), amount)
            success := call(gas(), token, 0, add(m, 0x1c), 0x44, 0, 0x20)
            fine := and(and(eq(mload(0), 1), gt(returndatasize(), 0x1f)), success)
        }
        if (!fine) _check(token, success);
        assembly {
            log2(add(mload(0x40), 0x40), 0x20, topic, caller())
        }
    }

    function _transfer(IERC20 token, address to, uint256 amount) private {
        bool success;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb)
            mstore(add(m, 0x20), to)
            mstore(add(m, 0x40), amount)
            success := call(gas(), token, 0, add(m, 0x1c), 0x44, 0, 0x20)
        }
        _check(token, success);
    }

    /// SafeERC20's checks. The call's first return word is in memory at 0.
    function _check(IERC20 token, bool success) private view {
        uint256 size;
        uint256 value;
        assembly {
            size := returndatasize()
            value := mload(0)
        }
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size == 0) return; // Return data is optional
        if (size > 31 && value == 1) return;
        if (size < 32 || value > 1) revert();
        revert("SafeERC20: ERC20 operation did not succeed");
    }

    /// Panic(0x11), the arithmetic overflow error
    function _panic() private pure {
        assembly {
            mstore(0, 0x4e487b71)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    /* ========== MODIFIERS ========== */

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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
