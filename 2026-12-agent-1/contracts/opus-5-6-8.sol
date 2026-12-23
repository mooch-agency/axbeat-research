// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: storage is packed and user actions have a gas-optimised path (see StakingRewards). SafeMath became built-in checked maths; the re-entry guard is a bit of the pool slot.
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
 * Storage is packed. The common state of a pool fits one slot, and so does each account.
 *
 * _pool, compact form (bit 92 clear):
 *   0-89 total supply | 90 locked | 91 paused | 92 wide | 93-128 k | 129-160 periodFinish
 *   | 161-180 periodFinish - lastUpdateTime | 181-255 rewardPerTokenStored
 *   where rewardRate == k * 1e18 / 7 days, i.e. a whole number of tokens paid over a week.
 * _pool, wide form (bit 92 set), for every state the compact form cannot hold exactly:
 *   0-92 as above | 93-219 rewardPerTokenStored, low 127 bits | 220-255 lastUpdateTime
 * _poolWide, only meaningful in the wide form:
 *   0-95 rewardRate | 96-131 periodFinish | 132-255 rewardPerTokenStored, high bits
 *
 * Account, at slot ~account (cannot meet the declared variables, which use the lowest slots):
 *   0-89 balance | 90-179 rewards | 180 extended | 181-255 userRewardPerTokenPaid
 * If extended, slot ~account ^ 2**255 holds the high bits: 0-127 rewards, 128-255 userRewardPerTokenPaid.
 *
 * The user actions have a fast path for a compact pool and an account that is not extended. It writes
 * nothing until it knows that every result fits and no check fails. Otherwise the plain version runs.
 */
contract StakingRewards is RewardsDistributionRecipient {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant LOCKED = 1 << 90;
    uint256 private constant PAUSED = 1 << 91;
    uint256 private constant WIDE = 1 << 92;
    uint256 private constant EXTENDED = 1 << 180;
    uint256 private constant MAX_SUPPLY = (1 << 90) - 1;

    struct Pool {
        uint256 supply;
        uint256 flags; // LOCKED and PAUSED, in place
        uint256 perToken;
        uint256 updated;
        uint256 finish;
        uint256 rate;
    }

    struct Account {
        uint256 balance;
        uint256 paid;
        uint256 owed;
    }

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private _pool;
    uint256 private _poolWide;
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
        return _pool & MAX_SUPPLY;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadAccount(account).balance;
    }

    function paused() external view returns (bool) {
        return _pool & PAUSED != 0;
    }

    function periodFinish() external view returns (uint256) {
        return _loadPool().finish;
    }

    function rewardRate() external view returns (uint256) {
        return _loadPool().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _loadPool().updated;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _loadPool().perToken;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _loadAccount(account).paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadAccount(account).owed;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _lastTime(_loadPool());
    }

    function rewardPerToken() public view returns (uint256) {
        return _rewardPerToken(_loadPool());
    }

    function earned(address account) public view returns (uint256) {
        return _earned(_loadAccount(account), rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return _loadPool().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        IERC20 token = stakingToken;
        assembly {
            function fail(len, a, b) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, a)
                mstore(0x64, b)
                revert(0x00, add(0x64, shl(5, gt(len, 32))))
            }
            // Anything but a plain `true` from the token: same verdicts, in the same order, as SafeERC20
            function checkToken(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 32), mload(0x00)) { revert(0, 0) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }

            let g := sload(_pool.slot)
            let dt
            {
                let finish := and(shr(129, g), 0xffffffff)
                dt := sub(and(shr(161, g), 0xfffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // A zero supply divides to zero, which is what the original returns
            let inc := div(
                mul(mul(dt, div(mul(and(shr(93, g), 0xfffffffff), 1000000000000000000), 604800)), 1000000000000000000),
                and(g, 0x3ffffffffffffffffffffff)
            )
            let rpt := add(shr(181, g), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // Includes the extended flag as bit 90, so an extended account never passes the check below
            let owed := add(shr(165, shl(75, u)), div(mul(bal, sub(rpt, shr(181, u))), 1000000000000000000))

            // 1 <= amount <= room left, no flag set, and the results fit
            if lt(
                or(or(shr(75, rpt), shr(90, owed)), and(g, 0x1c0000000000000000000000)),
                lt(sub(amount, 1), sub(0x3ffffffffffffffffffffff, and(g, 0x3ffffffffffffffffffffff)))
            ) {
                sstore(_pool.slot, add(add(add(sub(g, shl(161, dt)), shl(181, inc)), amount), 0x40000000000000000000000))
                sstore(not(caller()), or(shl(181, rpt), add(add(shl(90, owed), bal), amount)))
                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                let ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(token, ok) }
                log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
                sstore(_pool.slot, xor(sload(_pool.slot), 0x40000000000000000000000))
                stop()
            }
        }
        _stake(amount);
    }

    function withdraw(uint256 amount) public {
        IERC20 token = stakingToken;
        assembly {
            function fail(len, a, b) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, a)
                mstore(0x64, b)
                revert(0x00, add(0x64, shl(5, gt(len, 32))))
            }
            // Anything but a plain `true` from the token: same verdicts, in the same order, as SafeERC20
            function checkToken(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 32), mload(0x00)) { revert(0, 0) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }

            let g := sload(_pool.slot)
            let dt
            {
                let finish := and(shr(129, g), 0xffffffff)
                dt := sub(and(shr(161, g), 0xfffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // A zero supply divides to zero, which is what the original returns
            let inc := div(
                mul(mul(dt, div(mul(and(shr(93, g), 0xfffffffff), 1000000000000000000), 604800)), 1000000000000000000),
                and(g, 0x3ffffffffffffffffffffff)
            )
            let rpt := add(shr(181, g), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // Includes the extended flag as bit 90, so an extended account never passes the check below
            let owed := add(shr(165, shl(75, u)), div(mul(bal, sub(rpt, shr(181, u))), 1000000000000000000))

            // 1 <= amount <= balance, not locked or wide, and the results fit
            if lt(
                or(or(shr(75, rpt), shr(90, owed)), and(g, 0x140000000000000000000000)),
                lt(sub(amount, 1), bal)
            ) {
                sstore(_pool.slot, add(sub(add(sub(g, shl(161, dt)), shl(181, inc)), amount), 0x40000000000000000000000))
                sstore(not(caller()), or(shl(181, rpt), sub(add(shl(90, owed), bal), amount)))
                let ok
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(token, ok) }
                log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                sstore(_pool.slot, xor(sload(_pool.slot), 0x40000000000000000000000))
                stop()
            }
        }
        _withdraw(amount);
    }

    function getReward() public {
        IERC20 token = rewardsToken;
        assembly {
            function fail(len, a, b) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, a)
                mstore(0x64, b)
                revert(0x00, add(0x64, shl(5, gt(len, 32))))
            }
            // Anything but a plain `true` from the token: same verdicts, in the same order, as SafeERC20
            function checkToken(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 32), mload(0x00)) { revert(0, 0) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }

            let g := sload(_pool.slot)
            let dt
            {
                let finish := and(shr(129, g), 0xffffffff)
                dt := sub(and(shr(161, g), 0xfffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // A zero supply divides to zero, which is what the original returns
            let inc := div(
                mul(mul(dt, div(mul(and(shr(93, g), 0xfffffffff), 1000000000000000000), 604800)), 1000000000000000000),
                and(g, 0x3ffffffffffffffffffffff)
            )
            let rpt := add(shr(181, g), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // Includes the extended flag as bit 90, so an extended account never passes the check below
            let owed := add(shr(165, shl(75, u)), div(mul(bal, sub(rpt, shr(181, u))), 1000000000000000000))

            if iszero(or(or(shr(75, rpt), shr(90, owed)), and(g, 0x140000000000000000000000))) {
                g := add(sub(g, shl(161, dt)), shl(181, inc))
                sstore(not(caller()), or(shl(181, rpt), bal))
                if iszero(owed) {
                    sstore(_pool.slot, g)
                    stop()
                }
                sstore(_pool.slot, add(g, 0x40000000000000000000000))
                let ok
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, owed)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(token, ok) }
                log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                sstore(_pool.slot, xor(sload(_pool.slot), 0x40000000000000000000000))
                stop()
            }
        }
        _getReward();
    }

    function exit() external {
        IERC20 token = stakingToken;
        IERC20 token2 = rewardsToken;
        assembly {
            function fail(len, a, b) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, a)
                mstore(0x64, b)
                revert(0x00, add(0x64, shl(5, gt(len, 32))))
            }
            // Anything but a plain `true` from the token: same verdicts, in the same order, as SafeERC20
            function checkToken(target, success) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 32), mload(0x00)) { revert(0, 0) }
                    fail(42, "SafeERC20: ERC20 operation did n", "ot succeed")
                }
            }

            let g := sload(_pool.slot)
            let dt
            {
                let finish := and(shr(129, g), 0xffffffff)
                dt := sub(and(shr(161, g), 0xfffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // A zero supply divides to zero, which is what the original returns
            let inc := div(
                mul(mul(dt, div(mul(and(shr(93, g), 0xfffffffff), 1000000000000000000), 604800)), 1000000000000000000),
                and(g, 0x3ffffffffffffffffffffff)
            )
            let rpt := add(shr(181, g), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // Includes the extended flag as bit 90, so an extended account never passes the check below
            let owed := add(shr(165, shl(75, u)), div(mul(bal, sub(rpt, shr(181, u))), 1000000000000000000))

            if lt(
                or(or(shr(75, rpt), shr(90, owed)), and(g, 0x140000000000000000000000)),
                iszero(iszero(bal))
            ) {
                sstore(_pool.slot, add(sub(add(sub(g, shl(161, dt)), shl(181, inc)), bal), 0x40000000000000000000000))
                // The staking token must still see the reward as owed, as in the original
                rpt := shl(181, rpt)
                sstore(not(caller()), or(rpt, shl(90, owed)))
                let ok
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, bal)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(token, ok) }
                log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                if owed {
                    // Locked throughout, and the pool was updated in this block: only the reward changes
                    sstore(not(caller()), rpt)
                    mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                    mstore(0x20, caller())
                    mstore(0x40, owed)
                    ok := call(gas(), token2, 0, 0x1c, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(token2, ok) }
                    log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                }
                sstore(_pool.slot, xor(sload(_pool.slot), 0x40000000000000000000000))
                stop()
            }
        }
        _withdraw(_loadAccount(msg.sender).balance);
        _getReward();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _loadPool();
        uint256 duration = rewardsDuration;
        p.perToken = _rewardPerToken(p);
        if (block.timestamp >= p.finish) {
            p.rate = reward / duration;
        } else {
            uint256 remaining = p.finish - block.timestamp;
            uint256 leftover = remaining * p.rate;
            p.rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(p.rate <= balance / duration, "Provided reward too high");

        p.updated = block.timestamp;
        p.finish = block.timestamp + duration;
        _storePool(p);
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
        uint256 finish = _loadPool().finish;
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
        uint256 g = _pool;
        // Ensure we're actually changing the state before we do anything
        if (_paused == (g & PAUSED != 0)) {
            return;
        }
        _pool = g ^ PAUSED;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== PLAIN VERSIONS OF THE USER ACTIONS ========== */

    function _stake(uint256 amount) private {
        (Pool memory p, Account memory a) = _enter(true);
        require(amount > 0, "Cannot stake 0");
        p.supply = p.supply + amount;
        a.balance = a.balance + amount;
        _storePool(p);
        _storeAccount(msg.sender, a);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _pool &= ~LOCKED;
    }

    function _withdraw(uint256 amount) private {
        (Pool memory p, Account memory a) = _enter(false);
        require(amount > 0, "Cannot withdraw 0");
        p.supply = p.supply - amount;
        a.balance = a.balance - amount;
        _storePool(p);
        _storeAccount(msg.sender, a);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _pool &= ~LOCKED;
    }

    function _getReward() private {
        (Pool memory p, Account memory a) = _enter(false);
        uint256 reward = a.owed;
        a.owed = 0;
        _storePool(p);
        _storeAccount(msg.sender, a);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool &= ~LOCKED;
    }

    /// Takes the lock and brings the pool and the caller up to date, in memory. The caller must store both.
    function _enter(bool refuseIfPaused) private view returns (Pool memory p, Account memory a) {
        p = _loadPool();
        require(p.flags & LOCKED == 0, "ReentrancyGuard: reentrant call");
        require(
            !refuseIfPaused || p.flags & PAUSED == 0,
            "This action cannot be performed while the contract is paused"
        );
        p.flags |= LOCKED;
        p.perToken = _rewardPerToken(p);
        p.updated = _lastTime(p);
        a = _loadAccount(msg.sender);
        a.owed = _earned(a, p.perToken);
        a.paid = p.perToken;
    }

    /* ========== REWARD MATHS ========== */

    function _lastTime(Pool memory p) private view returns (uint256) {
        return block.timestamp < p.finish ? block.timestamp : p.finish;
    }

    function _rewardPerToken(Pool memory p) private view returns (uint256) {
        if (p.supply == 0) {
            return p.perToken;
        }
        return p.perToken + (((_lastTime(p) - p.updated) * p.rate * 1e18) / p.supply);
    }

    function _earned(Account memory a, uint256 perToken) private pure returns (uint256) {
        return (a.balance * (perToken - a.paid)) / 1e18 + a.owed;
    }

    /* ========== PACKING ========== */

    function _loadPool() private view returns (Pool memory p) {
        uint256 g = _pool;
        p.supply = g & MAX_SUPPLY;
        p.flags = g & (LOCKED | PAUSED);
        if (g & WIDE == 0) {
            p.rate = (((g >> 93) & (2 ** 36 - 1)) * 1e18) / 7 days;
            p.finish = (g >> 129) & (2 ** 32 - 1);
            p.updated = p.finish - ((g >> 161) & (2 ** 20 - 1));
            p.perToken = g >> 181;
        } else {
            uint256 w = _poolWide;
            p.rate = w & (2 ** 96 - 1);
            p.finish = (w >> 96) & (2 ** 36 - 1);
            p.updated = g >> 220;
            p.perToken = ((w >> 132) << 127) | ((g >> 93) & (2 ** 127 - 1));
        }
    }

    function _storePool(Pool memory p) private {
        require(
            p.supply <= MAX_SUPPLY && p.rate < 2 ** 96 && p.finish < 2 ** 36 && p.perToken < 2 ** 251,
            "Amount too large"
        );
        uint256 g = p.supply | p.flags;
        if (p.perToken < 2 ** 75 && p.finish < 2 ** 32 && p.finish - p.updated < 2 ** 20) {
            uint256 k = (p.rate * 7 days + 1e18 - 1) / 1e18;
            if (k < 2 ** 36 && (k * 1e18) / 7 days == p.rate) {
                _pool = g | (k << 93) | (p.finish << 129) | ((p.finish - p.updated) << 161) | (p.perToken << 181);
                return;
            }
        }
        _pool = g | WIDE | ((p.perToken & (2 ** 127 - 1)) << 93) | (p.updated << 220);
        uint256 w = p.rate | (p.finish << 96) | ((p.perToken >> 127) << 132);
        if (_poolWide != w) {
            _poolWide = w;
        }
    }

    function _loadAccount(address account) private view returns (Account memory a) {
        uint256 u;
        uint256 x;
        assembly {
            u := sload(not(account))
        }
        if (u & EXTENDED != 0) {
            assembly {
                x := sload(xor(not(account), shl(255, 1)))
            }
        }
        a.balance = u & MAX_SUPPLY;
        a.owed = ((u >> 90) & (2 ** 90 - 1)) | ((x & (2 ** 128 - 1)) << 90);
        a.paid = (u >> 181) | ((x >> 128) << 75);
    }

    /// The balance never exceeds the supply, which _storePool has checked.
    function _storeAccount(address account, Account memory a) private {
        uint256 u = a.balance | ((a.owed & (2 ** 90 - 1)) << 90) | (a.paid << 181);
        uint256 high = a.owed >> 90;
        uint256 paidHigh = a.paid >> 75;
        if (high | paidHigh != 0) {
            require(high < 2 ** 128 && paidHigh < 2 ** 128, "Amount too large");
            u |= EXTENDED;
            high |= paidHigh << 128;
            assembly {
                sstore(xor(not(account), shl(255, 1)), high)
            }
        }
        assembly {
            sstore(not(account), u)
        }
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event PauseChanged(bool isPaused);
}
