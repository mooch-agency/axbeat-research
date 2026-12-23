// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard refuses like OpenZeppelin's.
// Gas: pool and account state is packed, with the re-entry guard as one bit of it (see STATE VARIABLES).
// The four actions repeat their common steps to avoid internal calls.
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
        _setPaused(_paused);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);

    function paused() public view virtual returns (bool);

    function _setPaused(bool _paused) internal virtual;
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // Pool state. `_pool` has two formats. Nothing is ever rounded or cut: whatever does not fit the
    // compact format is stored in the wide one.
    //
    // Compact (bits 239..254 not 0): everything an action needs, in one slot.
    //   [255] entered | [239..254] finish >> 16 | [214..238] back | [212..213] tag | [148..211] rewardRate
    //   | [w..147] rewardPerTokenStored | [0..w-1] totalSupply,   where w = 75 + 5 * tag
    //   lastUpdateTime = ((finish >> 16) << 16) - back
    //   Only used while not paused. Once block.timestamp reaches (finish >> 16) << 16, the exact
    //   finish is needed and actions take the slow path.
    //
    // Wide (bits 239..254 all 0), also the initial all-zero state:
    //   [255] entered | [199..238] lastUpdateTime | [90..198] rewardPerTokenStored, low 109 bits | [0..89] totalSupply
    //
    // `entered` is the re-entry guard: set by the action's own write to `_pool`, cleared when it ends.
    uint256 private _pool;

    // Always valid, in both formats:
    //   [255] paused | [136..254] rewardPerTokenStored >> 109 | [96..135] periodFinish | [0..95] rewardRate
    uint256 private _poolInfo;

    // Account state lives at slot ~uint256(uint160(account)), far above the slots in use here:
    //   [255] spilled | [180..254] userRewardPerTokenPaid, low 75 bits | [90..179] rewards, low 90 bits | [0..89] balance
    // If spilled is set, the slot with bit 160 flipped holds the high bits:
    //   [160..255] rewards >> 90 | [0..159] userRewardPerTokenPaid >> 75
    uint256 private constant HIGH = 1 << 160;

    uint256 private constant M75 = (1 << 75) - 1;
    uint256 private constant M90 = (1 << 90) - 1;

    uint256 private constant ENTERED = 1 << 255;

    // Event topics, as literals for use in assembly
    bytes32 private constant STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d; // Staked(address,uint256)
    bytes32 private constant WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5; // Withdrawn(address,uint256)
    bytes32 private constant REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486; // RewardPaid(address,uint256)

    struct Pool {
        uint256 supply;
        uint256 perToken;
        uint256 updated;
        uint256 rate;
        uint256 finish;
        bool paused;
        bool entered;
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
        return _load().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 balance, , ) = _loadAccount(account);
        return balance;
    }

    function rewards(address account) external view returns (uint256) {
        (, uint256 reward, ) = _loadAccount(account);
        return reward;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, , uint256 paid) = _loadAccount(account);
        return paid;
    }

    function paused() public view override returns (bool) {
        return _poolInfo >> 255 != 0;
    }

    function periodFinish() public view returns (uint256) {
        return uint40(_poolInfo >> 96);
    }

    function rewardRate() public view returns (uint256) {
        return uint96(_poolInfo);
    }

    function lastUpdateTime() external view returns (uint256) {
        return _load().updated;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _load().perToken;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _load();
        _accrue(p);
        return p.perToken;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _loadAccount(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        IERC20 token = stakingToken;
        uint256 m = M90;
        uint256 result; // 0: no call made, 1: the call failed, 2: it succeeded
        assembly {
            // Fast path. Not for 0 or for more than 90 bits
            if lt(sub(amount, 1), m) {
                let f := sload(_pool.slot)
                // The start of the finish's 2**16 second window. Negative if entered, 0 if wide
                let time := and(sar(223, f), not(0xffff))
                if slt(timestamp(), time) {
                    let w := add(75, mul(5, and(shr(212, f), 3)))
                    let supply := and(f, sub(shl(w, 1), 1))
                    // From here on, the seconds since lastUpdateTime
                    time := sub(add(timestamp(), and(shr(214, f), 0x1ffffff)), time)
                    // At most 25 + 64 + 60 bits; dividing by a supply of 0 gives 0
                    let added := div(mul(mul(time, and(shr(148, f), 0xffffffffffffffff)), 1000000000000000000), supply)
                    // Under 73 bits before the addition; checked below
                    let perToken := add(shr(add(w, 108), shl(108, f)), added)
                    let u := sload(not(caller()))
                    // See _settle. Not used if the account is spilled
                    let reward := add(and(shr(90, u), m), div(mul(and(u, m), sub(perToken, shr(180, u))), 1000000000000000000))
                    if iszero(or(shr(w, add(supply, amount)), or(shr(sub(148, w), perToken), or(shr(255, u), shr(90, reward))))) {
                        // Every field stays within its bits, so they can be adjusted in place
                        sstore(_pool.slot, add(add(sub(add(f, shl(w, added)), shl(214, time)), shl(255, 1)), amount))
                        sstore(not(caller()), add(add(and(u, m), amount), or(shl(90, reward), shl(180, perToken))))
                        mstore(0, 0x23b872dd) // transferFrom(address,address,uint256)
                        mstore(0x20, caller())
                        mstore(0x40, address())
                        mstore(0x60, amount)
                        let success := call(gas(), token, 0, 0x1c, 0x64, 0, 0x20)
                        // 1 can only be in memory if the token returned at least 32 bytes
                        if and(success, eq(mload(0), 1)) {
                            log2(0x60, 0x20, STAKED, caller())
                            sstore(_pool.slot, xor(sload(_pool.slot), shl(255, 1)))
                            stop()
                        }
                        result := add(success, 1)
                    }
                }
            }
        }
        if (result == 0) return _stake(amount);
        _checkCall(token, result == 2);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        IERC20 token = stakingToken;
        uint256 m = M90;
        uint256 result; // 0: no call made, 1: the call failed, 2: it succeeded
        assembly {
            let u := sload(not(caller()))
            // Fast path. Not for 0 or for more than the balance
            if lt(sub(amount, 1), and(u, m)) {
                let f := sload(_pool.slot)
                // The start of the finish's 2**16 second window. Negative if entered, 0 if wide
                let time := and(sar(223, f), not(0xffff))
                if slt(timestamp(), time) {
                    let w := add(75, mul(5, and(shr(212, f), 3)))
                    let supply := and(f, sub(shl(w, 1), 1))
                    // From here on, the seconds since lastUpdateTime
                    time := sub(add(timestamp(), and(shr(214, f), 0x1ffffff)), time)
                    // At most 25 + 64 + 60 bits; dividing by a supply of 0 gives 0
                    let added := div(mul(mul(time, and(shr(148, f), 0xffffffffffffffff)), 1000000000000000000), supply)
                    // Under 73 bits before the addition; checked below
                    let perToken := add(shr(add(w, 108), shl(108, f)), added)
                    // See _settle. Not used if the account is spilled
                    let reward := add(and(shr(90, u), m), div(mul(and(u, m), sub(perToken, shr(180, u))), 1000000000000000000))
                    if iszero(or(shr(sub(148, w), perToken), or(shr(255, u), shr(90, reward)))) {
                        // Every field stays within its bits, so they can be adjusted in place
                        sstore(_pool.slot, sub(add(sub(add(f, shl(w, added)), shl(214, time)), shl(255, 1)), amount))
                        sstore(not(caller()), sub(or(and(u, m), or(shl(90, reward), shl(180, perToken))), amount))
                        mstore(0, 0xa9059cbb) // transfer(address,uint256)
                        mstore(0x20, caller())
                        mstore(0x40, amount)
                        let success := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                        // 1 can only be in memory if the token returned at least 32 bytes
                        if and(success, eq(mload(0), 1)) {
                            log2(0x40, 0x20, WITHDRAWN, caller())
                            sstore(_pool.slot, xor(sload(_pool.slot), shl(255, 1)))
                            stop()
                        }
                        result := add(success, 1)
                    }
                }
            }
        }
        if (result == 0) return _withdraw(amount);
        _checkCall(token, result == 2);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() public {
        IERC20 token = rewardsToken;
        uint256 m = M90;
        uint256 result; // 0: no call made, 1: the call failed, 2: it succeeded
        uint256 amount;
        assembly {
            // Fast path
            let f := sload(_pool.slot)
            // The start of the finish's 2**16 second window. Negative if entered, 0 if wide
            let time := and(sar(223, f), not(0xffff))
            if slt(timestamp(), time) {
                let w := add(75, mul(5, and(shr(212, f), 3)))
                let supply := and(f, sub(shl(w, 1), 1))
                // From here on, the seconds since lastUpdateTime
                time := sub(add(timestamp(), and(shr(214, f), 0x1ffffff)), time)
                // At most 25 + 64 + 60 bits; dividing by a supply of 0 gives 0
                let added := div(mul(mul(time, and(shr(148, f), 0xffffffffffffffff)), 1000000000000000000), supply)
                // Under 73 bits before the addition; checked below
                let perToken := add(shr(add(w, 108), shl(108, f)), added)
                let u := sload(not(caller()))
                // See _settle. Not used if the account is spilled
                let reward := add(and(shr(90, u), m), div(mul(and(u, m), sub(perToken, shr(180, u))), 1000000000000000000))
                if iszero(or(or(shr(sub(148, w), perToken), or(shr(255, u), shr(90, reward))), iszero(reward))) {
                    // Every field stays within its bits, so they can be adjusted in place
                    sstore(_pool.slot, add(sub(add(f, shl(w, added)), shl(214, time)), shl(255, 1)))
                    sstore(not(caller()), or(and(u, m), shl(180, perToken)))
                    mstore(0, 0xa9059cbb) // transfer(address,uint256)
                    mstore(0x20, caller())
                    mstore(0x40, reward)
                    let success := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                    // 1 can only be in memory if the token returned at least 32 bytes
                    if and(success, eq(mload(0), 1)) {
                        log2(0x40, 0x20, REWARD_PAID, caller())
                        sstore(_pool.slot, xor(sload(_pool.slot), shl(255, 1)))
                        stop()
                    }
                    result := add(success, 1)
                    amount := reward
                }
            }
        }
        if (result == 0) return _getReward();
        _checkCall(token, result == 2);
        emit RewardPaid(msg.sender, amount);
        _leave();
    }

    function exit() external {
        IERC20 token = stakingToken;
        IERC20 token2 = rewardsToken;
        uint256 m = M90;
        assembly {
            // SafeERC20's checks, for any call that did not plainly return true
            function refuse(length, part1, part2) {
                mstore(0, shl(229, 0x461bcd))
                mstore(4, 0x20)
                mstore(0x24, length)
                mstore(0x44, part1)
                mstore(0x64, part2)
                revert(0, add(0x64, shl(5, gt(length, 0x20))))
            }
            function check(to, ok) {
                if iszero(or(returndatasize(), extcodesize(to))) { refuse(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { refuse(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    // Not a bool
                    if or(lt(returndatasize(), 0x20), gt(mload(0), 1)) { revert(0, 0) }
                    if iszero(mload(0)) { refuse(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            let u := sload(not(caller()))
            let amount := and(u, m)
            // Fast path
            if amount {
                let f := sload(_pool.slot)
                // The start of the finish's 2**16 second window. Negative if entered, 0 if wide
                let time := and(sar(223, f), not(0xffff))
                if slt(timestamp(), time) {
                    let w := add(75, mul(5, and(shr(212, f), 3)))
                    let supply := and(f, sub(shl(w, 1), 1))
                    // From here on, the seconds since lastUpdateTime
                    time := sub(add(timestamp(), and(shr(214, f), 0x1ffffff)), time)
                    // At most 25 + 64 + 60 bits; dividing by a supply of 0 gives 0
                    let added := div(mul(mul(time, and(shr(148, f), 0xffffffffffffffff)), 1000000000000000000), supply)
                    // Under 73 bits before the addition; checked below
                    let perToken := add(shr(add(w, 108), shl(108, f)), added)
                    // See _settle. Not used if the account is spilled
                    let reward := add(and(shr(90, u), m), div(mul(and(u, m), sub(perToken, shr(180, u))), 1000000000000000000))
                    if iszero(or(or(shr(sub(148, w), perToken), or(shr(255, u), shr(90, reward))), iszero(reward))) {
                        // Every field stays within its bits, so they can be adjusted in place
                        sstore(_pool.slot, sub(add(sub(add(f, shl(w, added)), shl(214, time)), shl(255, 1)), amount))
                        // The reward stays visible in `rewards` until the stake has been sent back
                        sstore(not(caller()), or(shl(90, reward), shl(180, perToken)))
                        mstore(0, 0xa9059cbb) // transfer(address,uint256)
                        mstore(0x20, caller())
                        mstore(0x40, amount)
                        let success := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                        if iszero(and(eq(mload(0), 1), success)) { check(token, success) }
                        log2(0x40, 0x20, WITHDRAWN, caller())
                        // Same block, so nothing more has been earned; only this guarded call can change the account
                        sstore(not(caller()), shl(180, perToken))
                        mstore(0, 0xa9059cbb) // transfer(address,uint256)
                        mstore(0x40, reward)
                        success := call(gas(), token2, 0, 0x1c, 0x44, 0, 0x20)
                        if iszero(and(eq(mload(0), 1), success)) { check(token2, success) }
                        log2(0x40, 0x20, REWARD_PAID, caller())
                        sstore(_pool.slot, xor(sload(_pool.slot), shl(255, 1)))
                        stop()
                    }
                }
            }
        }
        _withdraw(_balance());
        _getReward();
    }

    /* ========== INTERNAL: ACTIONS, SLOW PATH ========== */

    // These handle every case, in the original's order. The fast paths above only take calls that
    // can't be refused, on a pool and account that are and stay in their compact formats.

    function _stake(uint256 amount) private {
        Pool memory p = _enter();
        require(!p.paused, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        _accrue(p);
        p.supply += amount;
        if (p.supply > M90) {
            // Total stakes are limited to 90 bits. If the token would refuse as well, its refusal comes first
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            _panicOverflow();
        }
        _store(p);
        _storeAccount(_balance() + amount, _settle(p.perToken), p.perToken);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount) private {
        Pool memory p = _enter();
        require(amount > 0, "Cannot withdraw 0");
        uint256 staked = _balance() - amount;
        _accrue(p);
        p.supply -= amount;
        _store(p);
        _storeAccount(staked, _settle(p.perToken), p.perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function _getReward() private {
        Pool memory p = _enter();
        _accrue(p);
        _store(p);
        uint256 reward = _settle(p.perToken);
        _storeAccount(_balance(), 0, p.perToken);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /// The guard is only set once the caller stores the pool, which it does before any call that can succeed
    function _enter() private view returns (Pool memory p) {
        p = _load();
        require(!p.entered, "ReentrancyGuard: reentrant call");
        p.entered = true;
    }

    /// Reads the pool again: a token may have led to notifyRewardAmount or setPaused in the meantime
    function _leave() private {
        _pool ^= ENTERED;
    }

    function _balance() private view returns (uint256 staked) {
        assembly {
            staked := and(sload(not(caller())), M90)
        }
    }

    /// The caller's rewards up to `perToken`.
    /// balance * (perToken - paid) can't overflow: the supply was never below the balance since `paid`,
    /// so it is at most 1e18 * rate * time, which is under 60 + 96 + 39 bits.
    function _settle(uint256 perToken) private view returns (uint256 reward) {
        assembly {
            let u := sload(not(caller()))
            reward := and(shr(90, u), M90)
            let paid := and(shr(180, u), M75)
            if shr(255, u) {
                let high := sload(xor(not(caller()), HIGH))
                reward := or(reward, shl(90, shr(160, high)))
                paid := or(paid, shl(75, and(high, 0xffffffffffffffffffffffffffffffffffffffff)))
            }
            reward := add(reward, div(mul(and(u, M90), sub(perToken, paid)), 1000000000000000000))
        }
    }

    function _storeAccount(uint256 staked, uint256 reward, uint256 paid) private {
        assembly {
            let u := or(staked, or(shl(90, reward), shl(180, paid)))
            if or(shr(90, reward), shr(75, paid)) {
                u := or(
                    or(staked, shl(255, 1)),
                    or(shl(90, and(reward, M90)), shl(180, and(paid, M75)))
                )
                sstore(xor(not(caller()), HIGH), or(shl(160, shr(90, reward)), shr(75, paid)))
            }
            sstore(not(caller()), u)
        }
    }

    /// SafeERC20's checks, for any call that did not plainly return true
    function _checkCall(IERC20 token, bool success) private view {
        uint256 size;
        uint256 word;
        assembly {
            size := returndatasize()
            word := mload(0)
            // The call data covered these
            mstore(0x40, 0x80)
            mstore(0x60, 0)
        }
        if (size == 0) require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size > 0) {
            // Not a bool
            if (size < 32 || word > 1) revert();
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _panicOverflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /* ========== INTERNAL: PACKED STATE ========== */

    function _loadAccount(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 u;
        uint256 high;
        assembly {
            account := shr(96, shl(96, account))
            u := sload(not(account))
            if shr(255, u) { high := sload(xor(not(account), HIGH)) }
        }
        balance = u & M90;
        reward = ((u >> 90) & M90) | ((high >> 160) << 90);
        paid = ((u >> 180) & M75) | (uint256(uint160(high)) << 75);
    }

    function _load() private view returns (Pool memory p) {
        uint256 f = _pool;
        uint256 info = _poolInfo;
        p.rate = uint96(info);
        p.finish = uint40(info >> 96);
        p.paused = info >> 255 != 0;
        p.entered = f & ENTERED != 0;
        if (uint16(f >> 239) != 0) {
            uint256 w = 75 + 5 * ((f >> 212) & 3);
            p.supply = f & ((1 << w) - 1);
            p.perToken = (f & ((1 << 148) - 1)) >> w;
            p.updated = (uint256(uint16(f >> 239)) << 16) - ((f >> 214) & 0x1ffffff);
        } else {
            p.supply = f & M90;
            p.perToken = ((f >> 90) & ((1 << 109) - 1)) | (((info << 1) >> 137) << 109);
            p.updated = uint40(f >> 199);
        }
    }

    /// Needs supply < 2**90, updated and finish < 2**40, rate < 2**96
    function _store(Pool memory p) private {
        uint256 f;
        uint256 bound = (p.finish >> 16) << 16;
        if (
            !p.paused && p.rate >> 64 == 0 && p.finish >> 32 == 0 && p.updated < bound && (bound - p.updated) >> 25 == 0
        ) {
            // Leave the supply room to grow fourfold, unless rewardPerTokenStored needs the bits
            uint256 tag = _tag(p.supply << 2);
            if (p.perToken >> (73 - 5 * tag) != 0) tag = _tag(p.supply);
            uint256 w = 75 + 5 * tag;
            if (p.perToken >> (148 - w) == 0) {
                f =
                    (bound << 223) |
                    ((bound - p.updated) << 214) |
                    (tag << 212) |
                    (p.rate << 148) |
                    (p.perToken << w) |
                    p.supply;
            }
        }
        if (f == 0) f = (p.updated << 199) | ((p.perToken & ((1 << 109) - 1)) << 90) | p.supply;
        if (p.entered) f |= ENTERED;
        _pool = f;

        uint256 info = ((p.perToken >> 109) << 136) | (p.finish << 96) | p.rate;
        if (p.paused) info |= 1 << 255;
        if (info != _poolInfo) _poolInfo = info;
    }

    /// The narrowest compact layout that holds this supply
    function _tag(uint256 supply) private pure returns (uint256) {
        return supply >> 75 == 0 ? 0 : supply >> 80 == 0 ? 1 : supply >> 85 == 0 ? 2 : 3;
    }

    /// Moves rewardPerTokenStored and lastUpdateTime up to now
    function _accrue(Pool memory p) private view {
        uint256 time = block.timestamp < p.finish ? block.timestamp : p.finish;
        if (p.supply != 0) p.perToken += ((time - p.updated) * p.rate * 1e18) / p.supply;
        p.updated = time;
    }

    function _setPaused(bool _paused) internal override {
        Pool memory p = _load();
        p.paused = _paused;
        _store(p);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _load();
        _accrue(p);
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

        p.updated = block.timestamp;
        p.finish = block.timestamp + duration;
        // Refuse what the packed state can't hold
        if (p.rate >> 96 != 0 || p.finish >> 40 != 0) _panicOverflow();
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
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            periodFinish() == 0 || block.timestamp > periodFinish(),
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
}
