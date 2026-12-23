// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: behaves like the original, but keeps its state in packed words.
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
 *
 * Global word `_g` (must stay at slot 0), from the top bit down:
 *   lock 1 | tag 2 | finish 26 | left 20 | rewardRate 64 | rewardPerTokenStored 72 - 9 * tag | totalSupply 71 + 9 * tag
 *   finish = periodFinish - EPOCH (0: periodFinish is 0); left = periodFinish - lastUpdateTime.
 *   Tag 3 is the wide layout: values that do not fit (or a paused contract) live full width in the `_wide*`
 *   variables, and bit 0 of `_g` is `paused`.
 *
 * User word, at slot ~account:
 *   wide 1 | userRewardPerTokenPaid 75 | rewards 90 | balance 90
 *   With the wide bit set (word 1 << 255 | 1), the values live full width in `_wideUsers`.
 *
 * stake, withdraw, getReward and exit each have an assembly fast path for the compact layouts. It writes nothing
 * unless every new value fits; otherwise the plain checked Solidity version below it runs, which also
 * produces every error. No value is ever truncated.
 *
 * The lock is the top bit of `_g`. Owner and distributor functions are not guarded (as in the original), so `_g`
 * is read again after a token call before the lock is cleared.
 */
contract StakingRewards {
    /* ========== STATE VARIABLES ========== */

    struct Global {
        uint256 supply;
        uint256 perToken;
        uint256 rate;
        uint256 finish;
        uint256 updated;
        bool paused;
    }

    struct User {
        uint256 balance;
        uint256 reward;
        uint256 paid;
    }

    uint256 private constant LOCK = 1 << 255;
    uint256 private constant WIDE = 3 << 253;

    uint256 private _g; // slot 0, see above

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    uint256 private _wideSupply;
    uint256 private _widePerToken;
    uint256 private _wideRate;
    uint256 private _wideFinish;
    uint256 private _wideUpdated;
    mapping(address => User) private _wideUsers;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private immutable EPOCH = block.timestamp;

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
        return _load().paused;
    }

    function periodFinish() external view returns (uint256) {
        return _load().finish;
    }

    function rewardRate() external view returns (uint256) {
        return _load().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _load().updated;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _load().perToken;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _loadUser(account).paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadUser(account).reward;
    }

    function totalSupply() external view returns (uint256) {
        return _load().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadUser(account).balance;
    }

    function lastTimeRewardApplicable() external view returns (uint256) {
        return _applicable(_load());
    }

    function rewardPerToken() external view returns (uint256) {
        return _perToken(_load());
    }

    function earned(address account) external view returns (uint256) {
        return _earned(_loadUser(account), _perToken(_load()));
    }

    function getRewardForDuration() external view returns (uint256) {
        return _load().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        uint256 epoch = EPOCH;
        address token = address(stakingToken);
        assembly {
            let g := sload(0)
            let a := shr(253, g) // lock and tag
            // Compact layout and not locked (locked, paused and wide states are all 3 or more).
            if lt(a, 3) {
                a := add(71, mul(9, a)) // width of the supply field
                let s := and(g, sub(shl(a, 1), 1))
                let p := and(shr(207, g), 0xfffff) // seconds left at the last update
                {
                    let left := add(epoch, and(shr(227, g), 0x3ffffff))
                    left := mul(sub(left, timestamp()), gt(left, timestamp()))
                    p := sub(p, left) // rewarded seconds since the last update
                }
                // Safe unchecked: 20 + 64 + 60 bits. Dividing by zero supply gives 0, as required.
                let dp := div(mul(mul(p, shr(192, shl(49, g))), 1000000000000000000), s)
                // Global word after the update: rewardPerToken moves up, seconds left move down.
                let n := sub(add(g, shl(a, dp)), shl(207, p))
                p := add(shr(a, shr(113, shl(113, g))), dp)
                // A wide user reads as balance 1, paid 2 ** 75: r wraps to a huge value and is rejected below.
                let u := sload(not(caller()))
                let b := shr(166, shl(166, u))
                let r := add(
                    shr(166, shl(76, u)),
                    div(mul(b, sub(p, shr(180, u))), 1000000000000000000)
                )
                if iszero(or(or(iszero(amount), shr(a, or(amount, add(s, amount)))), or(shr(143, shl(a, p)), shr(90, r)))) {
                    sstore(0, or(add(n, amount), 0x8000000000000000000000000000000000000000000000000000000000000000))
                    sstore(not(caller()), or(add(b, amount), or(shl(90, r), shl(180, p))))
                    mstore(0x60, amount)
                    mstore(0x40, address())
                    mstore(0x20, caller())
                    mstore(0, 0x23b872dd) // transferFrom(address,address,uint256)
                    let ok := call(gas(), token, 0, 0x1c, 0x64, 0, 0x20)
                    if iszero(and(and(eq(mload(0), 1), gt(returndatasize(), 31)), ok)) { checkTransfer(token, ok) }
                    log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
                    sstore(0, shr(1, shl(1, sload(0))))
                    stop()
                }
            }
            // Anything but a plain `true`: same outcomes and messages as SafeERC20.
            function checkTransfer(t, ok) {
                if iszero(extcodesize(t)) { fail(31, "SafeERC20: call to non-contract") }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed") }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if gt(mload(0), 1) { revert(0, 0) }
                    if iszero(mload(0)) {
                        failLong()
                    }
                }
            }
            function fail(len, text) {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, len)
                mstore(0x44, text)
                revert(0, 0x64)
            }
            function failLong() {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, 42)
                mstore(0x44, "SafeERC20: ERC20 operation did n")
                mstore(0x64, "ot succeed")
                revert(0, 0x84)
            }
        }
        _stake(amount);
    }

    function withdraw(uint256 amount) external {
        uint256 epoch = EPOCH;
        address token = address(stakingToken);
        assembly {
            let g := sload(0)
            let a := shr(253, g) // lock and tag
            // Compact layout and not locked (locked, paused and wide states are all 3 or more).
            if lt(a, 3) {
                a := add(71, mul(9, a)) // width of the supply field
                let s := and(g, sub(shl(a, 1), 1))
                let p := and(shr(207, g), 0xfffff) // seconds left at the last update
                {
                    let left := add(epoch, and(shr(227, g), 0x3ffffff))
                    left := mul(sub(left, timestamp()), gt(left, timestamp()))
                    p := sub(p, left) // rewarded seconds since the last update
                }
                // Safe unchecked: 20 + 64 + 60 bits. Dividing by zero supply gives 0, as required.
                let dp := div(mul(mul(p, shr(192, shl(49, g))), 1000000000000000000), s)
                // Global word after the update: rewardPerToken moves up, seconds left move down.
                let n := sub(add(g, shl(a, dp)), shl(207, p))
                p := add(shr(a, shr(113, shl(113, g))), dp)
                // A wide user reads as balance 1, paid 2 ** 75: r wraps to a huge value and is rejected below.
                let u := sload(not(caller()))
                let b := shr(166, shl(166, u))
                let r := add(
                    shr(166, shl(76, u)),
                    div(mul(b, sub(p, shr(180, u))), 1000000000000000000)
                )
                if iszero(or(or(iszero(amount), gt(amount, b)), or(shr(143, shl(a, p)), shr(90, r)))) {
                    sstore(0, or(sub(n, amount), 0x8000000000000000000000000000000000000000000000000000000000000000))
                    sstore(not(caller()), or(sub(b, amount), or(shl(90, r), shl(180, p))))
                    mstore(0x40, amount)
                    mstore(0x20, caller())
                    mstore(0, 0xa9059cbb) // transfer(address,uint256)
                    let ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                    if iszero(and(and(eq(mload(0), 1), gt(returndatasize(), 31)), ok)) { checkTransfer(token, ok) }
                    log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                    sstore(0, shr(1, shl(1, sload(0))))
                    stop()
                }
            }
            // Anything but a plain `true`: same outcomes and messages as SafeERC20.
            function checkTransfer(t, ok) {
                if iszero(extcodesize(t)) { fail(31, "SafeERC20: call to non-contract") }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed") }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if gt(mload(0), 1) { revert(0, 0) }
                    if iszero(mload(0)) {
                        failLong()
                    }
                }
            }
            function fail(len, text) {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, len)
                mstore(0x44, text)
                revert(0, 0x64)
            }
            function failLong() {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, 42)
                mstore(0x44, "SafeERC20: ERC20 operation did n")
                mstore(0x64, "ot succeed")
                revert(0, 0x84)
            }
        }
        _withdraw(amount);
    }

    function getReward() external {
        uint256 epoch = EPOCH;
        address token = address(rewardsToken);
        assembly {
            let g := sload(0)
            let a := shr(253, g) // lock and tag
            // Compact layout and not locked (locked, paused and wide states are all 3 or more).
            if lt(a, 3) {
                a := add(71, mul(9, a)) // width of the supply field
                let s := and(g, sub(shl(a, 1), 1))
                let p := and(shr(207, g), 0xfffff) // seconds left at the last update
                {
                    let left := add(epoch, and(shr(227, g), 0x3ffffff))
                    left := mul(sub(left, timestamp()), gt(left, timestamp()))
                    p := sub(p, left) // rewarded seconds since the last update
                }
                // Safe unchecked: 20 + 64 + 60 bits. Dividing by zero supply gives 0, as required.
                let dp := div(mul(mul(p, shr(192, shl(49, g))), 1000000000000000000), s)
                // Global word after the update: rewardPerToken moves up, seconds left move down.
                let n := sub(add(g, shl(a, dp)), shl(207, p))
                p := add(shr(a, shr(113, shl(113, g))), dp)
                // A wide user reads as balance 1, paid 2 ** 75: r wraps to a huge value and is rejected below.
                let u := sload(not(caller()))
                let b := shr(166, shl(166, u))
                let r := add(
                    shr(166, shl(76, u)),
                    div(mul(b, sub(p, shr(180, u))), 1000000000000000000)
                )
                if iszero(or(shr(143, shl(a, p)), shr(90, r))) {
                    sstore(not(caller()), or(b, shl(180, p)))
                    if iszero(r) {
                        sstore(0, n)
                        stop()
                    }
                    sstore(0, or(n, 0x8000000000000000000000000000000000000000000000000000000000000000))
                    mstore(0x40, r)
                    mstore(0x20, caller())
                    mstore(0, 0xa9059cbb) // transfer(address,uint256)
                    let ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                    if iszero(and(and(eq(mload(0), 1), gt(returndatasize(), 31)), ok)) { checkTransfer(token, ok) }
                    log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                    sstore(0, shr(1, shl(1, sload(0))))
                    stop()
                }
            }
            // Anything but a plain `true`: same outcomes and messages as SafeERC20.
            function checkTransfer(t, ok) {
                if iszero(extcodesize(t)) { fail(31, "SafeERC20: call to non-contract") }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed") }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if gt(mload(0), 1) { revert(0, 0) }
                    if iszero(mload(0)) {
                        failLong()
                    }
                }
            }
            function fail(len, text) {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, len)
                mstore(0x44, text)
                revert(0, 0x64)
            }
            function failLong() {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, 42)
                mstore(0x44, "SafeERC20: ERC20 operation did n")
                mstore(0x64, "ot succeed")
                revert(0, 0x84)
            }
        }
        _getReward();
    }

    function exit() external {
        uint256 epoch = EPOCH;
        address token = address(stakingToken);
        address rToken = address(rewardsToken);
        assembly {
            let g := sload(0)
            let a := shr(253, g) // lock and tag
            // Compact layout and not locked (locked, paused and wide states are all 3 or more).
            if lt(a, 3) {
                a := add(71, mul(9, a)) // width of the supply field
                let s := and(g, sub(shl(a, 1), 1))
                let p := and(shr(207, g), 0xfffff) // seconds left at the last update
                {
                    let left := add(epoch, and(shr(227, g), 0x3ffffff))
                    left := mul(sub(left, timestamp()), gt(left, timestamp()))
                    p := sub(p, left) // rewarded seconds since the last update
                }
                // Safe unchecked: 20 + 64 + 60 bits. Dividing by zero supply gives 0, as required.
                let dp := div(mul(mul(p, shr(192, shl(49, g))), 1000000000000000000), s)
                // Global word after the update: rewardPerToken moves up, seconds left move down.
                let n := sub(add(g, shl(a, dp)), shl(207, p))
                p := add(shr(a, shr(113, shl(113, g))), dp)
                // A wide user reads as balance 1, paid 2 ** 75: r wraps to a huge value and is rejected below.
                let u := sload(not(caller()))
                let b := shr(166, shl(166, u))
                let r := add(
                    shr(166, shl(76, u)),
                    div(mul(b, sub(p, shr(180, u))), 1000000000000000000)
                )
                if iszero(or(iszero(b), or(shr(143, shl(a, p)), shr(90, r)))) {
                    sstore(0, or(sub(n, b), 0x8000000000000000000000000000000000000000000000000000000000000000))
                    sstore(not(caller()), or(shl(90, r), shl(180, p)))
                    mstore(0x40, b)
                    mstore(0x20, caller())
                    mstore(0, 0xa9059cbb) // transfer(address,uint256)
                    let ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                    if iszero(and(and(eq(mload(0), 1), gt(returndatasize(), 31)), ok)) { checkTransfer(token, ok) }
                    log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                    if r {
                        sstore(not(caller()), shl(180, p))
                        mstore(0x40, r)
                        mstore(0x20, caller())
                        mstore(0, 0xa9059cbb) // transfer(address,uint256)
                        ok := call(gas(), rToken, 0, 0x1c, 0x44, 0, 0x20)
                        if iszero(and(and(eq(mload(0), 1), gt(returndatasize(), 31)), ok)) { checkTransfer(rToken, ok) }
                        log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                    }
                    sstore(0, shr(1, shl(1, sload(0))))
                    stop()
                }
            }
            // Anything but a plain `true`: same outcomes and messages as SafeERC20.
            function checkTransfer(t, ok) {
                if iszero(extcodesize(t)) { fail(31, "SafeERC20: call to non-contract") }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed") }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if gt(mload(0), 1) { revert(0, 0) }
                    if iszero(mload(0)) {
                        failLong()
                    }
                }
            }
            function fail(len, text) {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, len)
                mstore(0x44, text)
                revert(0, 0x64)
            }
            function failLong() {
                mstore(0, shl(224, 0x08c379a0))
                mstore(4, 32)
                mstore(0x24, 42)
                mstore(0x44, "SafeERC20: ERC20 operation did n")
                mstore(0x64, "ot succeed")
                revert(0, 0x84)
            }
        }
        _withdraw(_loadUser(msg.sender).balance);
        _getReward();
    }

    /* ========== GENERAL PATHS ========== */

    function _stake(uint256 amount) private {
        _requireUnlocked();
        Global memory g = _load();
        require(!g.paused, "This action cannot be performed while the contract is paused");
        User memory u = _update(g);
        require(amount > 0, "Cannot stake 0");
        g.supply += amount;
        u.balance += amount;
        _g = LOCK;
        _store(g);
        _storeUser(msg.sender, u);
        _callToken(stakingToken, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
        emit Staked(msg.sender, amount);
        _g &= ~LOCK;
    }

    function _withdraw(uint256 amount) private {
        _requireUnlocked();
        Global memory g = _load();
        User memory u = _update(g);
        require(amount > 0, "Cannot withdraw 0");
        g.supply -= amount;
        u.balance -= amount;
        _g = LOCK;
        _store(g);
        _storeUser(msg.sender, u);
        _callToken(stakingToken, abi.encodeCall(IERC20.transfer, (msg.sender, amount)));
        emit Withdrawn(msg.sender, amount);
        _g &= ~LOCK;
    }

    function _getReward() private {
        _requireUnlocked();
        Global memory g = _load();
        User memory u = _update(g);
        uint256 reward = u.reward;
        u.reward = 0;
        _g = LOCK;
        _store(g);
        _storeUser(msg.sender, u);
        if (reward > 0) {
            _callToken(rewardsToken, abi.encodeCall(IERC20.transfer, (msg.sender, reward)));
            emit RewardPaid(msg.sender, reward);
        }
        _g &= ~LOCK;
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Global memory g = _load();
        g.perToken = _perToken(g);
        g.updated = _applicable(g);

        uint256 duration = rewardsDuration;
        if (block.timestamp >= g.finish) {
            g.rate = reward / duration;
        } else {
            uint256 remaining = g.finish - block.timestamp;
            uint256 leftover = remaining * g.rate;
            g.rate = (reward + leftover) / duration;
        }
        _store(g);

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(g.rate <= balance / duration, "Provided reward too high");

        g.updated = block.timestamp;
        g.finish = block.timestamp + duration;
        _store(g);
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
        _callToken(IERC20(tokenAddress), abi.encodeCall(IERC20.transfer, (owner, tokenAmount)));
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
        Global memory g = _load();
        // Ensure we're actually changing the state before we do anything
        if (_paused == g.paused) {
            return;
        }
        g.paused = _paused;
        _store(g);
        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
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

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    /* ========== REWARD MATHS ========== */

    function _applicable(Global memory g) private view returns (uint256) {
        return block.timestamp < g.finish ? block.timestamp : g.finish;
    }

    function _perToken(Global memory g) private view returns (uint256) {
        if (g.supply == 0) {
            return g.perToken;
        }
        return g.perToken + (((_applicable(g) - g.updated) * g.rate * 1e18) / g.supply);
    }

    function _earned(User memory u, uint256 perToken) private pure returns (uint256) {
        return (u.balance * (perToken - u.paid)) / 1e18 + u.reward;
    }

    /// Brings `g` and the caller's record up to date, in memory only.
    function _update(Global memory g) private view returns (User memory u) {
        g.perToken = _perToken(g);
        g.updated = _applicable(g);
        u = _loadUser(msg.sender);
        u.reward = _earned(u, g.perToken);
        u.paid = g.perToken;
    }

    /* ========== PACKED STORAGE ========== */

    function _requireUnlocked() private view {
        require(_g & LOCK == 0, "ReentrancyGuard: reentrant call");
    }

    function _load() private view returns (Global memory g) {
        uint256 w = _g;
        uint256 tag = (w >> 253) & 3;
        if (tag == 3) {
            g.supply = _wideSupply;
            g.perToken = _widePerToken;
            g.rate = _wideRate;
            g.finish = _wideFinish;
            g.updated = _wideUpdated;
            g.paused = w & 1 == 1;
        } else {
            uint256 width = 71 + 9 * tag;
            g.supply = w & ((1 << width) - 1);
            g.perToken = (w & ((1 << 143) - 1)) >> width;
            g.rate = uint64(w >> 143);
            uint256 finish = (w >> 227) & 0x3ffffff;
            if (finish != 0) {
                g.finish = EPOCH + finish;
                g.updated = g.finish - ((w >> 207) & 0xfffff);
            }
        }
    }

    /// Writes `g` in the smallest layout that holds it exactly; keeps the lock bit.
    function _store(Global memory g) private {
        uint256 lock = _g & LOCK;
        // An unset period is only compact with no update time, since both are stored relative to it.
        bool fits = !g.paused && g.rate >> 64 == 0 && g.updated <= g.finish && g.finish - g.updated < 1 << 20
            && (g.finish == 0 || (g.finish > EPOCH && g.finish - EPOCH < 1 << 26));
        if (fits) {
            for (uint256 tag; tag < 3; ++tag) {
                uint256 width = 71 + 9 * tag;
                if (g.supply >> width == 0 && g.perToken >> (143 - width) == 0) {
                    uint256 finish = g.finish == 0 ? 0 : g.finish - EPOCH;
                    _g = lock | (tag << 253) | (finish << 227) | ((g.finish - g.updated) << 207) | (g.rate << 143)
                        | (g.perToken << width) | g.supply;
                    return;
                }
            }
        }
        _wideSupply = g.supply;
        _widePerToken = g.perToken;
        _wideRate = g.rate;
        _wideFinish = g.finish;
        _wideUpdated = g.updated;
        _g = lock | WIDE | (g.paused ? 1 : 0);
    }

    function _loadUser(address account) private view returns (User memory u) {
        uint256 w;
        assembly {
            w := sload(not(account))
        }
        if (w >> 255 == 1) {
            return _wideUsers[account];
        }
        u.balance = w & ((1 << 90) - 1);
        u.reward = (w >> 90) & ((1 << 90) - 1);
        u.paid = w >> 180;
    }

    function _storeUser(address account, User memory u) private {
        uint256 w;
        if (u.balance >> 90 == 0 && u.reward >> 90 == 0 && u.paid >> 75 == 0) {
            w = u.balance | (u.reward << 90) | (u.paid << 180);
        } else {
            w = (1 << 255) | 1; // the fast paths rely on this exact marker
            _wideUsers[account] = u;
        }
        assembly {
            sstore(not(account), w)
        }
    }

    /* ========== TOKEN CALLS ========== */

    // OpenZeppelin SafeERC20 (MIT)
    function _callToken(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");

        (bool success, bytes memory returndata) = address(token).call(data);
        require(success, "SafeERC20: low-level call failed");

        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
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
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}
