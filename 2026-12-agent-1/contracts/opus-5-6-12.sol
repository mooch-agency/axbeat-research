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
 * Storage layout (gas optimised)
 *
 *   _pool    [ 255 locked | 122..254 rewardPerTokenStored, low 133 bits | 90..121 lastUpdateTime | 0..89 total supply ]
 *   _config  [ 155..255 rewardPerTokenStored, high bits | 123..154 lastUpdateTime override | 122 paused
 *              | 90..121 periodFinish | 0..89 rewardRate ]
 *   user     [ 255 wide | 180..254 userRewardPerTokenPaid, low 75 bits | 90..179 rewards, low 90 bits | 0..89 balance ]
 *   user ext [ 128..255 rewards, high bits | 0..127 userRewardPerTokenPaid, high bits ]  (only valid if `wide` is set)
 *
 * The user words live at slot ~account, and the ext words at the same slot with the top bit cleared. Both are
 * injective in the account and far away from the ordinary low slots.
 *
 * Limits: the total stake, and the rewards being streamed at any one time, must be below 2**90 (about 1.23e27), and
 * a period must end before 2**32. stake() and notifyRewardAmount() refuse anything larger, so nothing is truncated
 * and withdrawing or claiming can never get stuck.
 *
 * Every user action has a fast path in assembly for the usual case. A single test sends every other case (re-entry,
 * paused, zero or excessive amounts, period over, wide values) to a plain version that does the action from scratch.
 *
 * The lock is part of _pool, which each action has to write anyway. The only unguarded function that writes _pool is
 * notifyRewardAmount. While locked it leaves _pool as it is (the action has just accrued up to this very second) and
 * puts a new lastUpdateTime in the override in _config. So an action can unlock without reading _pool again.
 */
contract StakingRewards is RewardsDistributionRecipient {
    /* ========== STATE VARIABLES ========== */

    uint256 private constant MASK90 = 0x3ffffffffffffffffffffff;
    uint256 private constant MASK75 = 0x7ffffffffffffffffff;
    uint256 private constant MASK128 = 0xffffffffffffffffffffffffffffffff;
    uint256 private constant MASK133 = 0x1fffffffffffffffffffffffffffffffff;
    uint256 private constant MASK32 = 0xffffffff;
    uint256 private constant TOP_BIT = 0x8000000000000000000000000000000000000000000000000000000000000000; // locked in _pool, wide in the user word
    uint256 private constant PAUSED = 1 << 122;

    // Topics of Staked, Withdrawn and RewardPaid (address,uint256)
    uint256 private constant STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    uint256 private constant WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    uint256 private constant REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private _pool;
    uint256 private _config;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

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
        return _pool & MASK90;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 balance, , ) = _loadUser(account);
        return balance;
    }

    function rewards(address account) external view returns (uint256) {
        (, , uint256 reward) = _loadUser(account);
        return reward;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, uint256 paid, ) = _loadUser(account);
        return paid;
    }

    function paused() external view returns (bool) {
        return _config & PAUSED != 0;
    }

    function rewardRate() external view returns (uint256) {
        return _config & MASK90;
    }

    function periodFinish() public view returns (uint256) {
        return (_config >> 90) & MASK32;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _lastUpdate(_pool, _config);
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _storedPerToken(_pool, _config);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        return _perToken(_pool, _config);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 paid, uint256 reward) = _loadUser(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return (_config & MASK90) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        assembly {
            // SafeERC20's checks, for when the call did not simply return true
            function checkCall(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0x00, 0x00) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }
            // Reverts with Error(string)
            function fail(length, text, more) {
                mstore(0x00, 0x08c379a0)
                mstore(0x20, 0x20)
                mstore(0x40, length)
                mstore(0x60, text)
                mstore(0x80, more)
                revert(0x1c, add(0x64, shl(5, gt(length, 0x20))))
            }

            let mask := MASK90
            let pool := sload(_pool.slot)
            let config := sload(_config.slot)
            let user := sload(not(caller()))
            let balance_ := and(user, mask)
            let supply := and(pool, mask)
            // Same formula as rewardPerToken(). With nothing staked, EVM division by zero adds 0, as it should.
            let rpt := add(
                shr(122, pool),
                div(
                    mul(mul(sub(timestamp(), and(shr(90, pool), MASK32)), and(config, mask)), 1000000000000000000),
                    supply
                )
            )
            let reward := add(
                and(shr(90, user), mask),
                div(mul(balance_, sub(rpt, shr(180, user))), 1000000000000000000)
            )
            supply := add(supply, amount)
            // Skipped if locked or anything is wide, on an override, pause or high bits, if the period is over,
            // or on a stake or reward that is too big, or a zero amount
            if iszero(
                or(
                    or(shr(75, or(rpt, shr(180, user))), shr(90, or(or(amount, supply), reward))),
                    or(or(shr(122, config), gt(timestamp(), shr(90, config))), iszero(amount))
                )
            ) {
                pool := or(or(shl(122, rpt), shl(90, timestamp())), supply)
                sstore(_pool.slot, or(pool, TOP_BIT))
                sstore(not(caller()), or(or(shl(180, rpt), shl(90, reward)), add(balance_, amount)))

                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                let okt := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                if iszero(and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), okt)) { checkCall(token, okt) }
                log2(0x60, 0x20, STAKED, caller())
                sstore(_pool.slot, pool)
                stop()
            }
        }
        _stakeSlow(amount);
    }

    function withdraw(uint256 amount) external {
        address token = address(stakingToken);
        assembly {
            // SafeERC20's checks, for when the call did not simply return true
            function checkCall(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0x00, 0x00) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }
            // Reverts with Error(string)
            function fail(length, text, more) {
                mstore(0x00, 0x08c379a0)
                mstore(0x20, 0x20)
                mstore(0x40, length)
                mstore(0x60, text)
                mstore(0x80, more)
                revert(0x1c, add(0x64, shl(5, gt(length, 0x20))))
            }

            let mask := MASK90
            let pool := sload(_pool.slot)
            let config := sload(_config.slot)
            let user := sload(not(caller()))
            let balance_ := and(user, mask)
            let supply := and(pool, mask)
            // Same formula as rewardPerToken(). With nothing staked, EVM division by zero adds 0, as it should.
            let rpt := add(
                shr(122, pool),
                div(
                    mul(mul(sub(timestamp(), and(shr(90, pool), MASK32)), and(config, mask)), 1000000000000000000),
                    supply
                )
            )
            let reward := add(
                and(shr(90, user), mask),
                div(mul(balance_, sub(rpt, shr(180, user))), 1000000000000000000)
            )
            // Skipped if locked or anything is wide, on an override, pause or high bits, if the period is over,
            // or on a zero amount or one above the balance
            if iszero(
                or(
                    or(shr(75, or(rpt, shr(180, user))), shr(90, reward)),
                    or(or(shr(122, config), gt(timestamp(), shr(90, config))), iszero(lt(sub(amount, 1), balance_)))
                )
            ) {
                pool := or(or(shl(122, rpt), shl(90, timestamp())), sub(supply, amount))
                sstore(_pool.slot, or(pool, TOP_BIT))
                sstore(not(caller()), or(or(shl(180, rpt), shl(90, reward)), sub(balance_, amount)))

                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                let okt := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), okt)) { checkCall(token, okt) }
                log2(0x40, 0x20, WITHDRAWN, caller())
                sstore(_pool.slot, pool)
                stop()
            }
        }
        _withdrawSlow(amount);
    }

    function getReward() external {
        address token = address(rewardsToken);
        assembly {
            // SafeERC20's checks, for when the call did not simply return true
            function checkCall(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0x00, 0x00) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }
            // Reverts with Error(string)
            function fail(length, text, more) {
                mstore(0x00, 0x08c379a0)
                mstore(0x20, 0x20)
                mstore(0x40, length)
                mstore(0x60, text)
                mstore(0x80, more)
                revert(0x1c, add(0x64, shl(5, gt(length, 0x20))))
            }

            let mask := MASK90
            let pool := sload(_pool.slot)
            let config := sload(_config.slot)
            let user := sload(not(caller()))
            let balance_ := and(user, mask)
            let supply := and(pool, mask)
            // Same formula as rewardPerToken(). With nothing staked, EVM division by zero adds 0, as it should.
            let rpt := add(
                shr(122, pool),
                div(
                    mul(mul(sub(timestamp(), and(shr(90, pool), MASK32)), and(config, mask)), 1000000000000000000),
                    supply
                )
            )
            let reward := add(
                and(shr(90, user), mask),
                div(mul(balance_, sub(rpt, shr(180, user))), 1000000000000000000)
            )
            // Skipped if locked or anything is wide, on an override, pause or high bits, if the period is over,
            // or on no reward
            if iszero(
                or(
                    or(shr(75, or(rpt, shr(180, user))), shr(90, reward)),
                    or(or(shr(122, config), gt(timestamp(), shr(90, config))), iszero(reward))
                )
            ) {
                pool := or(or(shl(122, rpt), shl(90, timestamp())), supply)
                sstore(_pool.slot, or(pool, TOP_BIT))
                sstore(not(caller()), or(shl(180, rpt), balance_))

                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                let okt := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), okt)) { checkCall(token, okt) }
                log2(0x40, 0x20, REWARD_PAID, caller())
                sstore(_pool.slot, pool)
                stop()
            }
        }
        _getRewardSlow();
    }

    function exit() external {
        address staking = address(stakingToken);
        address rewarding = address(rewardsToken);
        assembly {
            // SafeERC20's checks, for when the call did not simply return true
            function checkCall(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0x00, 0x00) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }
            // Reverts with Error(string)
            function fail(length, text, more) {
                mstore(0x00, 0x08c379a0)
                mstore(0x20, 0x20)
                mstore(0x40, length)
                mstore(0x60, text)
                mstore(0x80, more)
                revert(0x1c, add(0x64, shl(5, gt(length, 0x20))))
            }

            let mask := MASK90
            let pool := sload(_pool.slot)
            let config := sload(_config.slot)
            let user := sload(not(caller()))
            let balance_ := and(user, mask)
            let supply := and(pool, mask)
            // Same formula as rewardPerToken(). With nothing staked, EVM division by zero adds 0, as it should.
            let rpt := add(
                shr(122, pool),
                div(
                    mul(mul(sub(timestamp(), and(shr(90, pool), MASK32)), and(config, mask)), 1000000000000000000),
                    supply
                )
            )
            let reward := add(
                and(shr(90, user), mask),
                div(mul(balance_, sub(rpt, shr(180, user))), 1000000000000000000)
            )
            // Skipped if locked or anything is wide, on an override, pause or high bits, if the period is over,
            // or on no balance or no reward
            if iszero(
                or(
                    or(shr(75, or(rpt, shr(180, user))), shr(90, reward)),
                    or(or(shr(122, config), gt(timestamp(), shr(90, config))), or(iszero(balance_), iszero(reward)))
                )
            ) {
                pool := or(or(shl(122, rpt), shl(90, timestamp())), sub(supply, balance_))
                sstore(_pool.slot, or(pool, TOP_BIT))
                sstore(not(caller()), or(shl(180, rpt), shl(90, reward)))

                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, balance_)
                let oks := call(gas(), staking, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), oks)) { checkCall(staking, oks) }
                log2(0x40, 0x20, WITHDRAWN, caller())

                sstore(not(caller()), shl(180, rpt))

                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x40, reward)
                let okr := call(gas(), rewarding, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), okr)) { checkCall(rewarding, okr) }
                log2(0x40, 0x20, REWARD_PAID, caller())
                sstore(_pool.slot, pool)
                stop()
            }
        }
        _exitSlow();
    }

    /* ========== SLOW PATHS ========== */

    function _stakeSlow(uint256 amount) private {
        _requireUnlocked();
        require(_config & PAUSED == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (_pool & MASK90) + amount;
        if (supply > MASK90) {
            // Try the transfer first, so that a stake the token refuses still fails with the token error
            _pool |= TOP_BIT;
            _transferFrom(address(stakingToken), amount);
            revert("Total stake too large");
        }
        (uint256 next, uint256 rpt, uint256 balance, uint256 reward) = _settle();
        next += amount;
        _pool = next | TOP_BIT;
        _saveUser(balance + amount, rpt, reward);
        _transferFrom(address(stakingToken), amount);
        emit Staked(msg.sender, amount);
        _pool = next;
    }

    function _withdrawSlow(uint256 amount) private {
        _requireUnlocked();
        require(amount > 0, "Cannot withdraw 0");
        (uint256 next, uint256 rpt, uint256 balance, uint256 reward) = _settle();
        balance -= amount; // reverts if too much; the total supply is never below a balance
        next -= amount;
        _pool = next | TOP_BIT;
        _saveUser(balance, rpt, reward);
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _pool = next;
    }

    function _getRewardSlow() private {
        _requireUnlocked();
        (uint256 next, uint256 rpt, uint256 balance, uint256 reward) = _settle();
        _pool = next | TOP_BIT;
        _saveUser(balance, rpt, 0);
        if (reward > 0) {
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool = next;
    }

    function _exitSlow() private {
        _requireUnlocked();
        (uint256 next, uint256 rpt, uint256 balance, uint256 reward) = _settle();
        require(balance > 0, "Cannot withdraw 0");
        next -= balance;
        _pool = next | TOP_BIT;
        _saveUser(0, rpt, reward);
        _transfer(address(stakingToken), msg.sender, balance);
        emit Withdrawn(msg.sender, balance);
        if (reward > 0) {
            _saveUser(0, rpt, 0);
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool = next;
    }

    function _requireUnlocked() private view {
        require(_pool & TOP_BIT == 0, "ReentrancyGuard: reentrant call");
    }

    /// Accrues to now. Updates _config if needed, and returns the new unlocked _pool word for the caller to store.
    function _settle() private returns (uint256 next, uint256 rpt, uint256 balance, uint256 reward) {
        uint256 config = _config;
        rpt = _perToken(_pool, config);
        next = _packPool(rpt, lastTimeRewardApplicable(), _pool & MASK90);
        uint256 newConfig = ((rpt >> 133) << 155) | (config & (PAUSED | (PAUSED - 1)));
        if (newConfig != config) _config = newConfig;

        uint256 paid;
        (balance, paid, reward) = _loadUser(msg.sender);
        reward += (balance * (rpt - paid)) / 1e18;
    }

    function _packPool(uint256 rpt, uint256 last, uint256 supply) private pure returns (uint256) {
        return ((rpt & MASK133) << 122) | (last << 90) | supply;
    }

    function _lastUpdate(uint256 pool, uint256 config) private pure returns (uint256) {
        uint256 newer = (config >> 123) & MASK32;
        return newer != 0 ? newer : (pool >> 90) & MASK32;
    }

    function _storedPerToken(uint256 pool, uint256 config) private pure returns (uint256) {
        return ((config >> 155) << 133) | ((pool >> 122) & MASK133);
    }

    function _perToken(uint256 pool, uint256 config) private view returns (uint256 rpt) {
        rpt = _storedPerToken(pool, config);
        uint256 supply = pool & MASK90;
        if (supply != 0) {
            rpt += ((lastTimeRewardApplicable() - _lastUpdate(pool, config)) * (config & MASK90) * 1e18) / supply;
        }
    }

    function _loadUser(address account) private view returns (uint256 balance, uint256 paid, uint256 reward) {
        uint256 user;
        assembly {
            user := sload(not(account))
        }
        balance = user & MASK90;
        reward = (user >> 90) & MASK90;
        paid = (user >> 180) & MASK75;
        if (user & TOP_BIT != 0) {
            uint256 ext;
            assembly {
                ext := sload(xor(not(account), TOP_BIT))
            }
            paid |= (ext & MASK128) << 75;
            reward |= (ext >> 128) << 90;
        }
    }

    /// One period adds less than 2**150 to paid and 2**90 to reward, so the high parts cannot outgrow 128 bits.
    function _saveUser(uint256 balance, uint256 paid, uint256 reward) private {
        uint256 user = ((paid & MASK75) << 180) | ((reward & MASK90) << 90) | balance;
        uint256 ext = ((reward >> 90) << 128) | (paid >> 75);
        if (ext != 0) {
            user |= TOP_BIT;
            assembly {
                sstore(xor(not(caller()), TOP_BIT), ext)
            }
        }
        assembly {
            sstore(not(caller()), user)
        }
    }

    function _transfer(address token, address to, uint256 amount) private {
        (bool ok, ) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
        _checkCall(token, ok);
    }

    function _transferFrom(address token, uint256 amount) private {
        (bool ok, ) = token.call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
        _checkCall(token, ok);
    }

    /// SafeERC20's checks on the call just made.
    function _checkCall(address token, bool ok) private view {
        uint256 result = 1;
        bool malformed;
        assembly {
            if returndatasize() {
                malformed := lt(returndatasize(), 0x20)
                if iszero(malformed) {
                    returndatacopy(0x00, 0x00, 0x20)
                    result := mload(0x00)
                    malformed := gt(result, 1)
                }
            }
        }
        bool isContract = token.code.length > 0;
        if (isContract && ok && !malformed && result == 1) return;
        require(isContract, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        if (malformed) revert();
        revert("SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 pool = _pool;
        uint256 config = _config;
        uint256 rpt = _perToken(pool, config);
        uint256 finish = (config >> 90) & MASK32;
        uint256 duration = rewardsDuration;

        uint256 total = reward;
        if (block.timestamp < finish) {
            total = reward + (finish - block.timestamp) * (config & MASK90);
        }
        uint256 rate = total / duration;

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must also fit in 90 bits.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration && total <= MASK90, "Provided reward too high");

        finish = block.timestamp + duration;
        require(finish <= MASK32, "Rewards period ends too late");

        // Override of lastUpdateTime, only for a call made from inside a token transfer (see the top of the contract)
        uint256 newer;
        if (pool & TOP_BIT == 0) {
            _pool = _packPool(rpt, block.timestamp, pool & MASK90);
        } else if (_lastUpdate(pool, 0) != block.timestamp) {
            newer = block.timestamp;
        }
        _config = ((rpt >> 133) << 155) | (newer << 123) | (config & PAUSED) | (finish << 90) | rate;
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
        _transfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = periodFinish();
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        uint256 config = _config;
        // Ensure we're actually changing the state before we do anything
        if (_paused == (config & PAUSED != 0)) {
            return;
        }
        _config = config ^ PAUSED;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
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
