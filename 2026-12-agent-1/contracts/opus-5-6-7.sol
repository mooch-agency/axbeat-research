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

/// Gas-optimised. Behaves like the original; only the storage layout and the code paths differ.
///
/// _pool, bit 255: re-entry lock. Bit 254: 1 = compact form, 0 = general form.
///   compact: supply/1e9 (60) | rewardPerTokenStored (69) | rewardRate (65) | periodFinish (32) | periodFinish - lastUpdateTime (28)
///   general: P is in _bigP (1) | rewardPerTokenStored (117) | lastUpdateTime (40) | supply (96)
/// The compact form is used whenever every value fits exactly and the contract isn't paused.
/// _config always holds paused (1) | periodFinish (40) | rewardRate (128); the compact form only repeats it.
///
/// The word of each account is at slot ~account. Bit 255: 0 = compact form, 1 = general form.
///   compact: userRewardPerTokenPaid (75) | rewards (90) | balance (90)
///   general: balance (96), with userRewardPerTokenPaid at slot 1<<160 | account and rewards at 2<<160 | account
/// Declared variables use the first few slots, so none of these can collide.
///
/// Limits: supply < 2^96, rewardRate < 2^128, times < 2^40; anything larger reverts. So rate * time * 1e18 < 2^228,
/// which also bounds rewardPerToken and balance * (rewardPerToken - paid): the accrual can't overflow.
contract StakingRewards is RewardsDistributionRecipient {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant LOCK = 1 << 255;
    uint256 private constant COMPACT = 1 << 254;
    uint256 private constant BIG_P = 1 << 253;

    uint256 private _pool = COMPACT;
    uint256 private _config;
    uint256 private _bigP;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

    struct Pool {
        uint256 supply;
        uint256 perToken;
        uint256 rate;
        uint256 finish;
        uint256 last;
        bool paused;
        bool locked;
    }

    struct Account {
        uint256 balance;
        uint256 paid;
        uint256 rewards;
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
        return _loadPool().paused;
    }

    function periodFinish() external view returns (uint256) {
        return _loadPool().finish;
    }

    function rewardRate() external view returns (uint256) {
        return _loadPool().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _loadPool().last;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _loadPool().perToken;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _loadAccount(account).paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadAccount(account).rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _loadPool().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadAccount(account).balance;
    }

    function lastTimeRewardApplicable() external view returns (uint256) {
        return _applicable(_loadPool());
    }

    function rewardPerToken() external view returns (uint256) {
        return _perToken(_loadPool());
    }

    function earned(address account) external view returns (uint256) {
        return _earned(_loadAccount(account), _perToken(_loadPool()));
    }

    function getRewardForDuration() external view returns (uint256) {
        return _loadPool().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each function first tries the compact forms, in assembly. Before writing anything it checks that all values
    // fit and that no check of the original fails; otherwise it leaves everything to the general version below.

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        bytes32 ev = Staked.selector;
        assembly ("memory-safe") {
            function fail(len, text, more) {
                mstore(0x00, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, text)
                mstore(0x64, more)
                revert(0x00, add(0x44, and(add(len, 31), not(31))))
            }
            // Reached when the call did not plainly return true. Applies SafeERC20's rules in its order.
            function checkToken(ok, to) {
                if iszero(extcodesize(to)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            let a := sload(_pool.slot)
            let g := and(shr(194, a), 0xfffffffffffffff)
            let elapsed
            {
                let finish := and(shr(28, a), 0xffffffff)
                elapsed := sub(and(a, 0xfffffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // div by zero is zero, as wanted when nothing is staked
            let inc := div(mul(mul(elapsed, and(shr(60, a), 0x1ffffffffffffffff)), 1000000000), g)
            let p := add(and(shr(125, a), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            let rew := add(div(mul(bal, sub(p, shr(180, u))), 1000000000000000000), and(shr(90, u), 0x3ffffffffffffffffffffff))
            let units := div(amount, 1000000000)
            if iszero(or(
                or(or(sub(shr(254, a), 1), shr(69, p)), or(shr(90, rew), shr(255, u))),
                or(or(iszero(amount), sub(amount, mul(units, 1000000000))), shr(60, add(g, units)))
            )) {
                sstore(_pool.slot, add(or(a, shl(255, 1)), add(shl(125, inc), sub(shl(194, units), elapsed))))
                // balance <= supply < 2^60 * 1e9 < 2^90
                sstore(not(caller()), or(shl(180, p), or(shl(90, rew), add(bal, amount))))
                mstore(0x00, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, address())
                mstore(0x44, amount)
                {
                    let ok := call(gas(), token, 0, 0x00, 0x64, 0x00, 0x20)
                    if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(ok, token) }
                }
                log2(0x44, 0x20, ev, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _stake(amount);
    }

    function withdraw(uint256 amount) external {
        address token = address(stakingToken);
        bytes32 ev = Withdrawn.selector;
        assembly ("memory-safe") {
            function fail(len, text, more) {
                mstore(0x00, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, text)
                mstore(0x64, more)
                revert(0x00, add(0x44, and(add(len, 31), not(31))))
            }
            // Reached when the call did not plainly return true. Applies SafeERC20's rules in its order.
            function checkToken(ok, to) {
                if iszero(extcodesize(to)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            let a := sload(_pool.slot)
            let g := and(shr(194, a), 0xfffffffffffffff)
            let elapsed
            {
                let finish := and(shr(28, a), 0xffffffff)
                elapsed := sub(and(a, 0xfffffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // div by zero is zero, as wanted when nothing is staked
            let inc := div(mul(mul(elapsed, and(shr(60, a), 0x1ffffffffffffffff)), 1000000000), g)
            let p := add(and(shr(125, a), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            let rew := add(div(mul(bal, sub(p, shr(180, u))), 1000000000000000000), and(shr(90, u), 0x3ffffffffffffffffffffff))
            let units := div(amount, 1000000000)
            if iszero(or(
                or(or(sub(shr(254, a), 1), shr(69, p)), or(shr(90, rew), shr(255, u))),
                or(or(iszero(amount), sub(amount, mul(units, 1000000000))), gt(amount, bal))
            )) {
                sstore(_pool.slot, sub(add(or(a, shl(255, 1)), shl(125, inc)), add(shl(194, units), elapsed)))
                sstore(not(caller()), or(shl(180, p), or(shl(90, rew), sub(bal, amount))))
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, amount)
                {
                    let ok := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(ok, token) }
                }
                log2(0x24, 0x20, ev, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _withdraw(amount);
    }

    function getReward() external {
        address token = address(rewardsToken);
        bytes32 ev = RewardPaid.selector;
        assembly ("memory-safe") {
            function fail(len, text, more) {
                mstore(0x00, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, text)
                mstore(0x64, more)
                revert(0x00, add(0x44, and(add(len, 31), not(31))))
            }
            // Reached when the call did not plainly return true. Applies SafeERC20's rules in its order.
            function checkToken(ok, to) {
                if iszero(extcodesize(to)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            let a := sload(_pool.slot)
            let g := and(shr(194, a), 0xfffffffffffffff)
            let elapsed
            {
                let finish := and(shr(28, a), 0xffffffff)
                elapsed := sub(and(a, 0xfffffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // div by zero is zero, as wanted when nothing is staked
            let inc := div(mul(mul(elapsed, and(shr(60, a), 0x1ffffffffffffffff)), 1000000000), g)
            let p := add(and(shr(125, a), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            let rew := add(div(mul(bal, sub(p, shr(180, u))), 1000000000000000000), and(shr(90, u), 0x3ffffffffffffffffffffff))
            if iszero(or(or(sub(shr(254, a), 1), shr(69, p)), or(shr(90, rew), shr(255, u)))) {
                a := sub(add(a, shl(125, inc)), elapsed)
                sstore(not(caller()), or(shl(180, p), bal))
                if iszero(rew) {
                    sstore(_pool.slot, a)
                    stop()
                }
                sstore(_pool.slot, or(a, shl(255, 1)))
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, rew)
                {
                    let ok := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(ok, token) }
                }
                log2(0x24, 0x20, ev, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _getReward();
    }

    function exit() external {
        address token = address(stakingToken);
        address token2 = address(rewardsToken);
        assembly ("memory-safe") {
            function fail(len, text, more) {
                mstore(0x00, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, text)
                mstore(0x64, more)
                revert(0x00, add(0x44, and(add(len, 31), not(31))))
            }
            // Reached when the call did not plainly return true. Applies SafeERC20's rules in its order.
            function checkToken(ok, to) {
                if iszero(extcodesize(to)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            let a := sload(_pool.slot)
            let g := and(shr(194, a), 0xfffffffffffffff)
            let elapsed
            {
                let finish := and(shr(28, a), 0xffffffff)
                elapsed := sub(and(a, 0xfffffff), mul(gt(finish, timestamp()), sub(finish, timestamp())))
            }
            // div by zero is zero, as wanted when nothing is staked
            let inc := div(mul(mul(elapsed, and(shr(60, a), 0x1ffffffffffffffff)), 1000000000), g)
            let p := add(and(shr(125, a), 0x1fffffffffffffffff), inc)
            let u := sload(not(caller()))
            let bal := and(u, 0x3ffffffffffffffffffffff)
            let rew := add(div(mul(bal, sub(p, shr(180, u))), 1000000000000000000), and(shr(90, u), 0x3ffffffffffffffffffffff))
            let units := div(bal, 1000000000)
            if iszero(or(
                or(or(sub(shr(254, a), 1), shr(69, p)), or(shr(90, rew), shr(255, u))),
                or(iszero(bal), sub(bal, mul(units, 1000000000)))
            )) {
                sstore(_pool.slot, sub(add(or(a, shl(255, 1)), shl(125, inc)), add(shl(194, units), elapsed)))
                p := shl(180, p)
                // As in the original, the reward is still on record while the stake is being sent
                sstore(not(caller()), or(p, shl(90, rew)))
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, bal)
                {
                    let ok := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(ok, token) }
                }
                log2(0x24, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                if rew {
                    sstore(not(caller()), p)
                    mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                    mstore(0x04, caller())
                    mstore(0x24, rew)
                    {
                        let ok := call(gas(), token2, 0, 0x00, 0x44, 0x00, 0x20)
                        if iszero(and(and(ok, eq(mload(0x00), 1)), gt(returndatasize(), 31))) { checkToken(ok, token2) }
                    }
                    log2(0x24, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                }
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _withdraw(_loadAccount(msg.sender).balance);
        _getReward();
    }

    /* ========== GENERAL VERSIONS ========== */

    function _stake(uint256 amount) private {
        Pool memory pool = _enter();
        require(!pool.paused, "This action cannot be performed while the contract is paused");
        Account memory user = _accrue(pool);
        require(amount > 0, "Cannot stake 0");
        pool.supply += amount;
        user.balance += amount;
        _savePool(pool);
        _saveAccount(msg.sender, user);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _pool &= ~LOCK;
    }

    function _withdraw(uint256 amount) private {
        Pool memory pool = _enter();
        Account memory user = _accrue(pool);
        require(amount > 0, "Cannot withdraw 0");
        pool.supply -= amount;
        user.balance -= amount;
        _savePool(pool);
        _saveAccount(msg.sender, user);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _pool &= ~LOCK;
    }

    function _getReward() private {
        Pool memory pool = _enter();
        Account memory user = _accrue(pool);
        uint256 reward = user.rewards;
        user.rewards = 0;
        _savePool(pool);
        _saveAccount(msg.sender, user);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool &= ~LOCK;
    }

    function _enter() private view returns (Pool memory pool) {
        pool = _loadPool();
        require(!pool.locked, "ReentrancyGuard: reentrant call");
        pool.locked = true;
    }

    function _updatePool(Pool memory pool) private view {
        pool.perToken = _perToken(pool);
        pool.last = _applicable(pool);
    }

    function _accrue(Pool memory pool) private view returns (Account memory user) {
        _updatePool(pool);
        user = _loadAccount(msg.sender);
        user.rewards = _earned(user, pool.perToken);
        user.paid = pool.perToken;
    }

    function _applicable(Pool memory pool) private view returns (uint256) {
        return block.timestamp < pool.finish ? block.timestamp : pool.finish;
    }

    function _perToken(Pool memory pool) private view returns (uint256) {
        if (pool.supply == 0) return pool.perToken;
        return pool.perToken + ((_applicable(pool) - pool.last) * pool.rate * 1e18) / pool.supply;
    }

    function _earned(Account memory user, uint256 perToken) private pure returns (uint256) {
        return (user.balance * (perToken - user.paid)) / 1e18 + user.rewards;
    }

    /* ========== STORAGE ENCODING ========== */

    /// Refuses a value that doesn't fit, with the panic of checked arithmetic.
    function _fit(uint256 value, uint256 bits) private pure returns (uint256) {
        return value + (type(uint256).max - (1 << bits) + 1) - (type(uint256).max - (1 << bits) + 1);
    }

    function _loadPool() private view returns (Pool memory pool) {
        uint256 a = _pool;
        uint256 c = _config;
        pool.locked = a & LOCK != 0;
        pool.rate = uint128(c);
        pool.finish = uint40(c >> 128);
        pool.paused = c >> 168 != 0;
        if (a & COMPACT != 0) {
            pool.supply = ((a >> 194) & (2 ** 60 - 1)) * 1e9;
            pool.perToken = (a >> 125) & (2 ** 69 - 1);
            pool.last = pool.finish - (a & (2 ** 28 - 1));
        } else {
            pool.supply = uint96(a);
            pool.last = uint40(a >> 96);
            pool.perToken = a & BIG_P != 0 ? _bigP : (a >> 136) & (2 ** 117 - 1);
        }
    }

    /// Writes _pool (and _bigP), not _config.
    function _savePool(Pool memory pool) private {
        uint256 a;
        uint256 left = pool.finish - pool.last;
        if (
            !pool.paused && pool.supply % 1e9 == 0 && pool.supply / 1e9 < 2 ** 60 && pool.perToken < 2 ** 69
                && pool.rate < 2 ** 65 && pool.finish < 2 ** 32 && left < 2 ** 28
        ) {
            a = COMPACT | ((pool.supply / 1e9) << 194) | (pool.perToken << 125) | (pool.rate << 60) | (pool.finish << 28)
                | left;
        } else {
            a = _fit(pool.supply, 96) | (_fit(pool.last, 40) << 96);
            if (pool.perToken < 2 ** 117) {
                a |= pool.perToken << 136;
            } else {
                a |= BIG_P;
                _bigP = pool.perToken;
            }
        }
        _pool = pool.locked ? a | LOCK : a;
    }

    function _saveConfig(Pool memory pool) private {
        _config = _fit(pool.rate, 128) | (_fit(pool.finish, 40) << 128) | (pool.paused ? 1 << 168 : 0);
    }

    function _loadAccount(address account) private view returns (Account memory user) {
        uint256 u;
        uint256 paid;
        uint256 reward;
        assembly ("memory-safe") {
            account := shr(96, shl(96, account))
            u := sload(not(account))
            switch shr(255, u)
            case 0 {
                paid := shr(180, u)
                reward := and(shr(90, u), 0x3ffffffffffffffffffffff)
                u := and(u, 0x3ffffffffffffffffffffff)
            }
            default {
                paid := sload(or(shl(160, 1), account))
                reward := sload(or(shl(161, 1), account))
                u := shr(1, shl(1, u))
            }
        }
        user.balance = u;
        user.paid = paid;
        user.rewards = reward;
    }

    function _saveAccount(address account, Account memory user) private {
        uint256 bal = user.balance;
        uint256 paid = user.paid;
        uint256 reward = user.rewards;
        bool compact = bal < 2 ** 90 && paid < 2 ** 75 && reward < 2 ** 90;
        assembly ("memory-safe") {
            account := shr(96, shl(96, account))
            switch compact
            case 0 {
                sstore(not(account), or(shl(255, 1), bal))
                sstore(or(shl(160, 1), account), paid)
                sstore(or(shl(161, 1), account), reward)
            }
            default { sstore(not(account), or(shl(180, paid), or(shl(90, reward), bal))) }
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory pool = _loadPool();
        _updatePool(pool);
        uint256 duration = rewardsDuration;
        if (block.timestamp >= pool.finish) {
            pool.rate = reward / duration;
        } else {
            uint256 remaining = pool.finish - block.timestamp;
            uint256 leftover = remaining * pool.rate;
            pool.rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(pool.rate <= balance / duration, "Provided reward too high");

        pool.last = block.timestamp;
        pool.finish = block.timestamp + duration;
        _saveConfig(pool);
        _savePool(pool);
        emit RewardAdded(reward);
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        Pool memory pool = _loadPool();
        // Ensure we're actually changing the state before we do anything
        if (_paused == pool.paused) {
            return;
        }
        pool.paused = _paused;
        _saveConfig(pool);
        _savePool(pool);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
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

    /* ========== EVENTS ========== */

    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
