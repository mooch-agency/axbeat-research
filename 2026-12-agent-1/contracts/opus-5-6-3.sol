// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Same behaviour as the original, with packed storage. How it works:
//
// _hot holds everything an action changes. Bits 0-1 are the format f, bit 2 is the re-entry lock.
//   f = 1..3  "cached": rewardRate and periodFinish are kept here too, so an action needs no other pool slot.
//       bits 3-27    lastUpdateTime - _start
//       bits 28-47   periodFinish - lastUpdateTime
//       then         rewardRate (58 + 2f bits), total supply (59 + 10f bits), rewardPerTokenStored (91 - 12f bits)
//       Never used while paused.
//   f = 0     bit 3 = wide, bits 4-43 lastUpdateTime, then
//       not wide:    total supply (96 bits), rewardPerTokenStored (116 bits)
//       wide:        nothing more, with the other two in _wideSupply and _wideRewardPerToken
// _config always holds the true rewardRate, periodFinish and paused.
//
// An account lives in slot not(account), which can't meet the low slots or the hashed ones.
//   bit 0 = 0: userRewardPerTokenPaid (79 bits), rewards (88 bits), balance (88 bits)
//   bit 0 = 1: nothing more, with all three in the _wide mappings
//
// stake, withdraw, getReward and exit first try a fast path in assembly, for the cached format and a packed
// account. If anything doesn't fit or must be refused, it writes nothing and the plain Solidity version
// (..Slow) does the whole job. So values are never cut short and errors have one source.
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

    uint256 private _hot;

    struct Config {
        uint128 rewardRate;
        uint120 periodFinish;
        bool paused;
    }
    Config private _config;

    uint256 public rewardsDuration = 7 days;
    uint256 private _wideSupply;
    uint256 private _wideRewardPerToken;
    mapping(address => uint256) private _wideBalance;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private immutable _start;

    // The unpacked pool and account, in memory
    struct Pool {
        uint256 last;
        uint256 supply;
        uint256 perToken;
        uint256 rate;
        uint256 finish;
        bool paused;
        bool locked;
    }

    struct Account {
        uint256 balance;
        uint256 rewards;
        uint256 paid;
    }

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
        _start = block.timestamp;
    }

    /* ========== VIEWS ========== */

    // rewards and userRewardPerTokenPaid leave their parameter unnamed, as in the original's ABI
    function paused() external view returns (bool) {
        return _config.paused;
    }

    function periodFinish() external view returns (uint256) {
        return _config.periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _config.rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _loadPool().last;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _loadPool().perToken;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        return _loadAccount(address(uint160(uint256(bytes32(msg.data[4:36]))))).paid;
    }

    function rewards(address) external view returns (uint256) {
        return _loadAccount(address(uint160(uint256(bytes32(msg.data[4:36]))))).rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _loadPool().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadAccount(account).balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = _config.periodFinish;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _loadPool();
        _updatePool(p);
        return p.perToken;
    }

    function earned(address account) public view returns (uint256) {
        Pool memory p = _loadPool();
        _updatePool(p);
        Account memory a = _loadAccount(account);
        _updateAccount(p, a);
        return a.rewards;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _config.rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        uint256 t = _start;
        address token = address(stakingToken);
        bool fast;
        bool success;
        assembly {
            t := sub(timestamp(), t)
            let g := sload(_hot.slot)
            let u := sload(not(caller()))
            // cached format, not locked, and a packed account
            if gt(lt(and(sub(g, 1), 7), 3), and(u, 1)) {
                let f := and(g, 3)
                let d := sub(t, and(shr(3, g), 0x1ffffff))
                {
                    let left := and(shr(28, g), 0xfffff)
                    if gt(d, left) { d := left }
                }
                let s := add(165, mul(12, f))
                let r := shr(s, g)
                {
                    let f2 := add(f, f)
                    let gained := div(
                        mul(mul(d, shr(sub(198, f2), shl(sub(150, f2), g))), 1000000000000000000),
                        shr(sub(197, mul(10, f)), shl(sub(256, s), g))
                    )
                    r := add(r, gained)
                    // move `last` forward, `left` down, and add to rewardPerTokenStored
                    g := add(sub(g, mul(d, 0xffffff8)), shl(s, gained))
                }
                let b := shr(168, u)
                // from here on u is what the account has earned
                u := add(
                    and(shr(80, u), 0xffffffffffffffffffffff),
                    div(mul(b, sub(r, and(shr(1, u), 0x7fffffffffffffffffff))), 1000000000000000000)
                )
                let bad := or(or(shr(88, u), shr(25, t)), shr(sub(256, s), r))
                // amount must be 1 .. 2^88 - 1
                if iszero(or(or(bad, gt(sub(amount, 1), 0xfffffffffffffffffffffe)), or(
                    shr(88, add(b, amount)),
                    shr(add(59, mul(10, f)), add(shr(sub(197, mul(10, f)), shl(sub(256, s), g)), amount))
                ))) {
                    fast := 1
                    sstore(not(caller()), or(shl(168, add(b, amount)), or(shl(80, u), add(r, r))))
                    sstore(_hot.slot, or(add(g, shl(add(106, add(f, f)), amount)), 4))
                    mstore(0x00, 0x23b872dd)
                    mstore(0x20, caller())
                    mstore(0x40, address())
                    mstore(0x60, amount)
                    success := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                    if and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), success)) {
                        log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
                        sstore(_hot.slot, sub(sload(_hot.slot), 4))
                        stop()
                    }
                }
            }
        }
        if (!fast) return _stakeSlow(amount);
        _checkTransfer(token, success);
        assembly {
            log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
            sstore(_hot.slot, sub(sload(_hot.slot), 4))
            stop()
        }
    }

    function withdraw(uint256 amount) public {
        uint256 t = _start;
        address token = address(stakingToken);
        bool fast;
        bool success;
        assembly {
            t := sub(timestamp(), t)
            let g := sload(_hot.slot)
            let u := sload(not(caller()))
            // cached format, not locked, and a packed account
            if gt(lt(and(sub(g, 1), 7), 3), and(u, 1)) {
                let f := and(g, 3)
                let d := sub(t, and(shr(3, g), 0x1ffffff))
                {
                    let left := and(shr(28, g), 0xfffff)
                    if gt(d, left) { d := left }
                }
                let s := add(165, mul(12, f))
                let r := shr(s, g)
                {
                    let f2 := add(f, f)
                    let gained := div(
                        mul(mul(d, shr(sub(198, f2), shl(sub(150, f2), g))), 1000000000000000000),
                        shr(sub(197, mul(10, f)), shl(sub(256, s), g))
                    )
                    r := add(r, gained)
                    // move `last` forward, `left` down, and add to rewardPerTokenStored
                    g := add(sub(g, mul(d, 0xffffff8)), shl(s, gained))
                }
                let b := shr(168, u)
                // from here on u is what the account has earned
                u := add(
                    and(shr(80, u), 0xffffffffffffffffffffff),
                    div(mul(b, sub(r, and(shr(1, u), 0x7fffffffffffffffffff))), 1000000000000000000)
                )
                let bad := or(or(shr(88, u), shr(25, t)), shr(sub(256, s), r))
                // amount must be 1 .. balance
                if gt(lt(sub(amount, 1), b), iszero(iszero(bad))) {
                    fast := 1
                    sstore(not(caller()), or(shl(168, sub(b, amount)), or(shl(80, u), add(r, r))))
                    sstore(_hot.slot, or(sub(g, shl(add(106, add(f, f)), amount)), 4))
                    mstore(0x00, 0xa9059cbb)
                    mstore(0x20, caller())
                    mstore(0x40, amount)
                    success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                    if and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), success)) {
                        log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                        sstore(_hot.slot, sub(sload(_hot.slot), 4))
                        stop()
                    }
                }
            }
        }
        if (!fast) return _withdrawSlow(amount);
        _checkTransfer(token, success);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            sstore(_hot.slot, sub(sload(_hot.slot), 4))
            stop()
        }
    }

    function getReward() public {
        uint256 t = _start;
        address token = address(rewardsToken);
        bool fast;
        bool success;
        assembly {
            t := sub(timestamp(), t)
            let g := sload(_hot.slot)
            let u := sload(not(caller()))
            // cached format, not locked, and a packed account
            if gt(lt(and(sub(g, 1), 7), 3), and(u, 1)) {
                let f := and(g, 3)
                let d := sub(t, and(shr(3, g), 0x1ffffff))
                {
                    let left := and(shr(28, g), 0xfffff)
                    if gt(d, left) { d := left }
                }
                let s := add(165, mul(12, f))
                let r := shr(s, g)
                {
                    let f2 := add(f, f)
                    let gained := div(
                        mul(mul(d, shr(sub(198, f2), shl(sub(150, f2), g))), 1000000000000000000),
                        shr(sub(197, mul(10, f)), shl(sub(256, s), g))
                    )
                    r := add(r, gained)
                    // move `last` forward, `left` down, and add to rewardPerTokenStored
                    g := add(sub(g, mul(d, 0xffffff8)), shl(s, gained))
                }
                let b := shr(168, u)
                // from here on u is what the account has earned
                u := add(
                    and(shr(80, u), 0xffffffffffffffffffffff),
                    div(mul(b, sub(r, and(shr(1, u), 0x7fffffffffffffffffff))), 1000000000000000000)
                )
                let bad := or(or(shr(88, u), shr(25, t)), shr(sub(256, s), r))
                if iszero(bad) {
                    sstore(not(caller()), or(shl(168, b), add(r, r)))
                    if iszero(u) {
                        sstore(_hot.slot, g)
                        stop()
                    }
                    fast := 1
                    sstore(_hot.slot, or(g, 4))
                    mstore(0x00, 0xa9059cbb)
                    mstore(0x20, caller())
                    mstore(0x40, u)
                    success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                    if and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), success)) {
                        log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                        sstore(_hot.slot, sub(sload(_hot.slot), 4))
                        stop()
                    }
                }
            }
        }
        if (!fast) return _getRewardSlow();
        _checkTransfer(token, success);
        assembly {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_hot.slot, sub(sload(_hot.slot), 4))
            stop()
        }
    }

    function exit() external {
        uint256 t = _start;
        address token = address(stakingToken);
        uint256 stage; // 1: the first transfer needs a closer look, 2: it returned true
        uint256 reward;
        uint256 paid;
        bool success;
        assembly {
            t := sub(timestamp(), t)
            let g := sload(_hot.slot)
            let u := sload(not(caller()))
            // cached format, not locked, and a packed account
            if gt(lt(and(sub(g, 1), 7), 3), and(u, 1)) {
                let f := and(g, 3)
                let d := sub(t, and(shr(3, g), 0x1ffffff))
                {
                    let left := and(shr(28, g), 0xfffff)
                    if gt(d, left) { d := left }
                }
                let s := add(165, mul(12, f))
                let r := shr(s, g)
                {
                    let f2 := add(f, f)
                    let gained := div(
                        mul(mul(d, shr(sub(198, f2), shl(sub(150, f2), g))), 1000000000000000000),
                        shr(sub(197, mul(10, f)), shl(sub(256, s), g))
                    )
                    r := add(r, gained)
                    // move `last` forward, `left` down, and add to rewardPerTokenStored
                    g := add(sub(g, mul(d, 0xffffff8)), shl(s, gained))
                }
                let b := shr(168, u)
                // from here on u is what the account has earned
                u := add(
                    and(shr(80, u), 0xffffffffffffffffffffff),
                    div(mul(b, sub(r, and(shr(1, u), 0x7fffffffffffffffffff))), 1000000000000000000)
                )
                let bad := or(or(shr(88, u), shr(25, t)), shr(sub(256, s), r))
                if iszero(or(bad, iszero(b))) {
                    reward := u
                    paid := add(r, r)
                    sstore(not(caller()), or(shl(80, u), paid))
                    sstore(_hot.slot, or(sub(g, shl(add(106, add(f, f)), b)), 4))
                    mstore(0x00, 0xa9059cbb)
                    mstore(0x20, caller())
                    mstore(0x40, b)
                    success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                    stage := add(1, and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), success)))
                }
            }
        }
        if (stage < 2) {
            if (stage == 0) {
                _withdrawSlow(_loadAccount(msg.sender).balance);
                return _getRewardSlow();
            }
            _checkTransfer(token, success);
        }
        token = address(rewardsToken);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            if iszero(reward) {
                sstore(_hot.slot, sub(sload(_hot.slot), 4))
                stop()
            }
            // A callback can't have changed the account: everything that writes it is locked.
            sstore(not(caller()), paid)
            mstore(0x00, 0xa9059cbb)
            mstore(0x20, caller())
            mstore(0x40, reward)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            if and(eq(mload(0x00), 1), and(gt(returndatasize(), 0x1f), success)) {
                log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                sstore(_hot.slot, sub(sload(_hot.slot), 4))
                stop()
            }
        }
        _checkTransfer(token, success);
        assembly {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_hot.slot, sub(sload(_hot.slot), 4))
            stop()
        }
    }

    /* ========== PLAIN VERSIONS ========== */

    function _stakeSlow(uint256 amount) private {
        Pool memory p = _lockedPool();
        require(!p.paused, "This action cannot be performed while the contract is paused");
        Account memory a = _updatedAccount(p);
        require(amount > 0, "Cannot stake 0");
        p.supply += amount;
        a.balance += amount;
        _storeAccount(msg.sender, a);
        _storePool(p);
        _callOptionalReturn(stakingToken, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
        emit Staked(msg.sender, amount);
        _unlock();
    }

    function _withdrawSlow(uint256 amount) private {
        Pool memory p = _lockedPool();
        Account memory a = _updatedAccount(p);
        require(amount > 0, "Cannot withdraw 0");
        p.supply -= amount;
        a.balance -= amount;
        _storeAccount(msg.sender, a);
        _storePool(p);
        _callOptionalReturn(stakingToken, abi.encodeCall(IERC20.transfer, (msg.sender, amount)));
        emit Withdrawn(msg.sender, amount);
        _unlock();
    }

    function _getRewardSlow() private {
        Pool memory p = _lockedPool();
        Account memory a = _updatedAccount(p);
        uint256 reward = a.rewards;
        a.rewards = 0;
        _storeAccount(msg.sender, a);
        _storePool(p);
        if (reward > 0) {
            _callOptionalReturn(rewardsToken, abi.encodeCall(IERC20.transfer, (msg.sender, reward)));
            emit RewardPaid(msg.sender, reward);
        }
        _unlock();
    }

    /// Loads the pool, refuses re-entry, and marks the copy as locked
    function _lockedPool() private view returns (Pool memory p) {
        p = _loadPool();
        require(!p.locked, "ReentrancyGuard: reentrant call");
        p.locked = true;
    }

    /// Reads the slot again, as a callback may have reached notifyRewardAmount or setPaused
    function _unlock() private {
        _hot &= ~uint256(4);
    }

    function _updatedAccount(Pool memory p) private view returns (Account memory a) {
        _updatePool(p);
        a = _loadAccount(msg.sender);
        _updateAccount(p, a);
    }

    function _updatePool(Pool memory p) private view {
        uint256 applicable = block.timestamp < p.finish ? block.timestamp : p.finish;
        if (p.supply != 0) {
            p.perToken += ((applicable - p.last) * p.rate * 1e18) / p.supply;
        }
        p.last = applicable;
    }

    function _updateAccount(Pool memory p, Account memory a) private pure {
        a.rewards += (a.balance * (p.perToken - a.paid)) / 1e18;
        a.paid = p.perToken;
    }

    /* ========== PACKING ========== */

    function _loadPool() private view returns (Pool memory p) {
        uint256 g = _hot;
        uint256 f = g & 3;
        p.locked = g & 4 != 0;
        if (f != 0) {
            p.last = _start + ((g >> 3) & 0x1ffffff);
            p.finish = p.last + ((g >> 28) & 0xfffff);
            p.rate = (g >> 48) & ((1 << (58 + 2 * f)) - 1);
            p.supply = (g >> (106 + 2 * f)) & ((1 << (59 + 10 * f)) - 1);
            p.perToken = g >> (165 + 12 * f);
        } else {
            p.last = (g >> 4) & type(uint40).max;
            if (g & 8 == 0) {
                p.supply = (g >> 44) & type(uint96).max;
                p.perToken = g >> 140;
            } else {
                p.supply = _wideSupply;
                p.perToken = _wideRewardPerToken;
            }
            Config memory c = _config;
            p.rate = c.rewardRate;
            p.finish = c.periodFinish;
            p.paused = c.paused;
        }
    }

    function _storePool(Pool memory p) private {
        uint256 g = p.locked ? 4 : 0;
        if (
            !p.paused && p.last >= _start && p.last - _start < 1 << 25 && p.finish >= p.last
                && p.finish - p.last < 1 << 20
        ) {
            for (uint256 f = 1; f < 4; ++f) {
                if (
                    p.rate >> (58 + 2 * f) == 0 && p.supply >> (59 + 10 * f) == 0 && p.perToken >> (91 - 12 * f) == 0
                ) {
                    _hot = g | f | ((p.last - _start) << 3) | ((p.finish - p.last) << 28) | (p.rate << 48)
                        | (p.supply << (106 + 2 * f)) | (p.perToken << (165 + 12 * f));
                    return;
                }
            }
        }
        // last is never past block.timestamp, so it fits 40 bits
        g |= p.last << 4;
        if (p.supply <= type(uint96).max && p.perToken >> 116 == 0) {
            _hot = g | (p.supply << 44) | (p.perToken << 140);
        } else {
            _hot = g | 8;
            _wideSupply = p.supply;
            _wideRewardPerToken = p.perToken;
        }
    }

    function _loadAccount(address account) private view returns (Account memory a) {
        uint256 u;
        assembly {
            u := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        if (u & 1 == 0) {
            a.paid = (u >> 1) & ((1 << 79) - 1);
            a.rewards = (u >> 80) & type(uint88).max;
            a.balance = u >> 168;
        } else {
            a.paid = _widePaid[account];
            a.rewards = _wideRewards[account];
            a.balance = _wideBalance[account];
        }
    }

    function _storeAccount(address account, Account memory a) private {
        uint256 u;
        if (a.paid >> 79 == 0 && a.rewards <= type(uint88).max && a.balance <= type(uint88).max) {
            u = (a.paid << 1) | (a.rewards << 80) | (a.balance << 168);
        } else {
            u = 1;
            _wideBalance[account] = a.balance;
            _widePaid[account] = a.paid;
            _wideRewards[account] = a.rewards;
        }
        assembly {
            sstore(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)), u)
        }
    }

    /* ========== TOKEN CALLS ========== */

    // OpenZeppelin SafeERC20 (MIT)
    function _callOptionalReturn(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");

        (bool success, bytes memory returndata) = address(token).call(data);
        require(success, "SafeERC20: low-level call failed");

        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /// Makes the same checks for a fast-path call. The first word returned
    /// is at 0x00. Leaves memory alone unless it reverts, as the caller still needs its event data.
    function _checkTransfer(address token, bool success) private view {
        uint256 size;
        uint256 word;
        assembly {
            size := returndatasize()
            word := mload(0x00)
        }
        bool hasCode = token.code.length > 0;
        if (hasCode && success && (size == 0 || (size > 31 && word == 1))) return;
        assembly {
            mstore(0x40, 0x80)
        }
        require(hasCode, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size < 32 || word > 1) revert(); // not a bool
        revert("SafeERC20: ERC20 operation did not succeed");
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == _config.paused) {
            return;
        }

        Pool memory p = _loadPool();
        p.paused = _paused;
        _config.paused = _paused;
        _storePool(p);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Pool memory p = _loadPool();
        _updatePool(p);
        uint256 duration = rewardsDuration;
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

        p.last = block.timestamp;
        p.finish = block.timestamp + duration;
        require(p.rate <= type(uint128).max && p.finish <= type(uint120).max, "Reward or duration too large");
        _config = Config(uint128(p.rate), uint120(p.finish), p.paused);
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
        _callOptionalReturn(IERC20(tokenAddress), abi.encodeCall(IERC20.transfer, (owner, tokenAmount)));
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = _config.periodFinish;
        require(
            finish == 0 || block.timestamp > finish,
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
