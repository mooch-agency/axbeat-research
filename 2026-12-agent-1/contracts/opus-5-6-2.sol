// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, the re-entry guard is transient, and state is bit-packed
// whenever it fits (see StakingRewards), falling back to full uint256 slots when it does not.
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
    bool public paused;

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
        if (_paused == paused) {
            return;
        }

        // Set our paused state.
        paused = _paused;

        // If applicable, set the last pause time.
        if (paused) {
            lastPauseTime = block.timestamp;
        }

        _onPauseChanged();

        // Let everyone know that our pause state has changed.
        emit PauseChanged(paused);
    }

    /// @dev Lets the staking contract re-encode its packed state.
    function _onPauseChanged() internal virtual;

    event PauseChanged(bool isPaused);

    modifier notPaused {
        require(!paused, "This action cannot be performed while the contract is paused");
        _;
    }
}

/**
 * State layout. All the numbers every action needs live in two words:
 *
 *   _packed (pool)             slot ~account (user)
 *   bit 255     1 = packed     bit 255      1 = wide (see _wideUsers)
 *   253..254    k              173..254     rewards
 *   189..252    rewardRate      90..172     userRewardPerTokenPaid
 *   162..188    periodFinish - _base         0..89      balance
 *   142..161    periodFinish - lastUpdateTime
 *   w..141      rewardPerTokenStored, where w = 89 - 8k
 *     0..w-1    total supply
 *
 * Values that do not fit are never truncated: they are kept in full uint256 slots instead (_wide, _wideUsers),
 * with the packed word marking it. The pool is also kept wide while paused and before the first reward, so
 * a packed pool is known not to be paused. Transient slot 0 is the re-entry lock.
 * User slots are ~account: they cannot meet the low slots used by variables, or hashed mapping slots.
 */
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    struct Pool {
        uint256 supply;
        uint256 perToken;
        uint256 rate;
        uint256 finish;
        uint256 updated;
    }

    struct User {
        uint256 balance;
        uint256 paid;
        uint256 rewards;
    }

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private immutable _base = block.timestamp;
    uint256 public rewardsDuration = 7 days;

    uint256 private _packed;
    Pool private _wide;
    mapping(address => User) private _wideUsers;

    // Event topics, as literals so that assembly can read them
    bytes32 private constant STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d; // Staked(address,uint256)
    bytes32 private constant WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5; // Withdrawn(address,uint256)
    bytes32 private constant REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486; // RewardPaid(address,uint256)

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
        return _loadUser(account).paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadUser(account).rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _loadPool().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadUser(account).balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_loadPool());
    }

    function rewardPerToken() public view returns (uint256) {
        return _perToken(_loadPool());
    }

    function earned(address account) public view returns (uint256) {
        return _earned(_loadUser(account), rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return _loadPool().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each action first tries a fast path in assembly: packed state, and a token that returns true. Everything
    // else (first use, wide values, pause, errors, unusual tokens) falls through to the plain code below it.

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        uint256 stage = _base; // reused below: all ones once the fast path has committed
        bool success;
        require(!_entered(), "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
            let g := sload(_packed.slot)
            let u := sload(not(caller()))
            let w := sub(89, and(shr(250, g), 24)) // bits given to the total supply
            let rpt := shr(w, and(g, 0x3fffffffffffffffffffffffffffffffffff))
            let s := and(g, sub(shl(w, 1), 1))
            // d = seconds of rewards since the last update
            let d := add(stage, and(shr(162, g), 0x7ffffff)) // periodFinish
            d := sub(and(shr(142, g), 0xfffff), mul(sub(d, timestamp()), gt(d, timestamp())))
            // move lastUpdateTime forward
            g := sub(g, shl(142, d))
            // d = growth of rewardPerToken; dividing by a zero supply gives 0
            d := div(mul(mul(d, and(shr(189, g), 0xffffffffffffffff)), 1000000000000000000), s)
            rpt := add(rpt, d)
            g := add(g, shl(w, d)) // may only spill upwards if rpt outgrew its field, which is refused below
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // d = everything the user has earned so far
            d := add(
                div(mul(bal, sub(rpt, and(shr(90, u), 0x7ffffffffffffffffffff))), 1000000000000000000),
                shr(173, u)
            )
            s := add(s, amount)
            // Commit only if both words are packed and every new value fits; otherwise use the slow path.
            // (A wide user has bit 255 of u set, which makes d >= 2**82.)
            if gt(
                slt(g, 0),
                or(or(or(shr(w, or(amount, s)), iszero(amount)), shr(sub(142, w), rpt)), shr(82, d))
            ) {
                sstore(_packed.slot, add(g, amount))
                sstore(not(caller()), or(add(bal, amount), or(shl(90, rpt), shl(173, d))))
                mstore(0x00, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, address())
                mstore(0x44, amount)
                success := call(gas(), token, 0, 0x00, 0x64, 0x00, 0x20)
                if and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), success) {
                    log2(0x44, 0x20, STAKED, caller())
                    tstore(0, 0)
                    stop()
                }
                stage := not(0)
            }
        }
        if (stage != type(uint256).max) {
            _stakeSlow(amount);
            success = _pull(token, amount);
        }
        _finish(token, success, STAKED, amount);
    }

    function withdraw(uint256 amount) external {
        address token = address(stakingToken);
        uint256 stage = _base; // reused below: all ones once the fast path has committed
        bool success;
        require(!_entered(), "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
            let g := sload(_packed.slot)
            let u := sload(not(caller()))
            let w := sub(89, and(shr(250, g), 24)) // bits given to the total supply
            let rpt := shr(w, and(g, 0x3fffffffffffffffffffffffffffffffffff))
            // d = seconds of rewards since the last update
            let d := add(stage, and(shr(162, g), 0x7ffffff)) // periodFinish
            d := sub(and(shr(142, g), 0xfffff), mul(sub(d, timestamp()), gt(d, timestamp())))
            // move lastUpdateTime forward
            g := sub(g, shl(142, d))
            // d = growth of rewardPerToken; dividing by a zero supply gives 0
            d := div(mul(mul(d, and(shr(189, g), 0xffffffffffffffff)), 1000000000000000000), and(g, sub(shl(w, 1), 1)))
            rpt := add(rpt, d)
            g := add(g, shl(w, d)) // may only spill upwards if rpt outgrew its field, which is refused below
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // d = everything the user has earned so far
            d := add(
                div(mul(bal, sub(rpt, and(shr(90, u), 0x7ffffffffffffffffffff))), 1000000000000000000),
                shr(173, u)
            )
            // Commit only if both words are packed and every new value fits; otherwise use the slow path.
            // (A wide user has bit 255 of u set, which makes d >= 2**82.)
            // (amount - 1 < bal) is (0 < amount <= bal)
            if gt(
                and(slt(g, 0), lt(sub(amount, 1), bal)),
                or(shr(sub(142, w), rpt), shr(82, d))
            ) {
                sstore(_packed.slot, sub(g, amount))
                sstore(not(caller()), or(sub(bal, amount), or(shl(90, rpt), shl(173, d))))
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, amount)
                success := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                if and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), success) {
                    log2(0x24, 0x20, WITHDRAWN, caller())
                    tstore(0, 0)
                    stop()
                }
                stage := not(0)
            }
        }
        if (stage != type(uint256).max) {
            _withdrawSlow(amount);
            success = _send(token, amount);
        }
        _finish(token, success, WITHDRAWN, amount);
    }

    function getReward() external {
        address token = address(rewardsToken);
        uint256 reward;
        uint256 stage = _base; // reused below: all ones once the fast path has committed
        bool success;
        require(!_entered(), "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
            let g := sload(_packed.slot)
            let u := sload(not(caller()))
            let w := sub(89, and(shr(250, g), 24)) // bits given to the total supply
            let rpt := shr(w, and(g, 0x3fffffffffffffffffffffffffffffffffff))
            // d = seconds of rewards since the last update
            let d := add(stage, and(shr(162, g), 0x7ffffff)) // periodFinish
            d := sub(and(shr(142, g), 0xfffff), mul(sub(d, timestamp()), gt(d, timestamp())))
            // move lastUpdateTime forward
            g := sub(g, shl(142, d))
            // d = growth of rewardPerToken; dividing by a zero supply gives 0
            d := div(mul(mul(d, and(shr(189, g), 0xffffffffffffffff)), 1000000000000000000), and(g, sub(shl(w, 1), 1)))
            rpt := add(rpt, d)
            g := add(g, shl(w, d)) // may only spill upwards if rpt outgrew its field, which is refused below
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // d = everything the user has earned so far
            d := add(
                div(mul(bal, sub(rpt, and(shr(90, u), 0x7ffffffffffffffffffff))), 1000000000000000000),
                shr(173, u)
            )
            // Commit only if both words are packed and every new value fits; otherwise use the slow path.
            if gt(slt(g, 0), or(shr(sub(142, w), rpt), shr(255, u))) {
                sstore(_packed.slot, g)
                sstore(not(caller()), or(bal, shl(90, rpt)))
                if iszero(d) {
                    tstore(0, 0)
                    stop()
                }
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, d)
                success := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                if and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), success) {
                    log2(0x24, 0x20, REWARD_PAID, caller())
                    tstore(0, 0)
                    stop()
                }
                reward := d
                stage := not(0)
            }
        }
        if (stage != type(uint256).max) {
            reward = _claimSlow();
            if (reward == 0) _unlockAndStop();
            success = _send(token, reward);
        }
        _finish(token, success, REWARD_PAID, reward);
    }

    /// @dev Same as withdraw(balance) then getReward(). The reward stays on the books during the first transfer.
    function exit() external {
        address token = address(stakingToken);
        address rewardToken = address(rewardsToken);
        uint256 amount;
        uint256 stage = _base; // reused below: max - 1 or max once the fast path has made 1 or 2 transfers
        bool success;
        require(!_entered(), "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
            let g := sload(_packed.slot)
            let u := sload(not(caller()))
            let w := sub(89, and(shr(250, g), 24)) // bits given to the total supply
            let rpt := shr(w, and(g, 0x3fffffffffffffffffffffffffffffffffff))
            // d = seconds of rewards since the last update
            let d := add(stage, and(shr(162, g), 0x7ffffff)) // periodFinish
            d := sub(and(shr(142, g), 0xfffff), mul(sub(d, timestamp()), gt(d, timestamp())))
            // move lastUpdateTime forward
            g := sub(g, shl(142, d))
            // d = growth of rewardPerToken; dividing by a zero supply gives 0
            d := div(mul(mul(d, and(shr(189, g), 0xffffffffffffffff)), 1000000000000000000), and(g, sub(shl(w, 1), 1)))
            rpt := add(rpt, d)
            g := add(g, shl(w, d)) // may only spill upwards if rpt outgrew its field, which is refused below
            let bal := and(u, 0x3ffffffffffffffffffffff)
            // d = everything the user has earned so far
            d := add(
                div(mul(bal, sub(rpt, and(shr(90, u), 0x7ffffffffffffffffffff))), 1000000000000000000),
                shr(173, u)
            )
            // Commit only if both words are packed and every new value fits; otherwise use the slow path.
            // (A wide user has bit 255 of u set, which makes d >= 2**82.)
            if gt(
                slt(g, 0),
                or(or(iszero(bal), shr(sub(142, w), rpt)), shr(82, d))
            ) {
                sstore(_packed.slot, sub(g, bal))
                rpt := shl(90, rpt) // the user's word once the reward is paid
                sstore(not(caller()), or(rpt, shl(173, d)))
                amount := bal
                stage := not(1)
                mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                mstore(0x04, caller())
                mstore(0x24, bal)
                success := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                if and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), success) {
                    log2(0x24, 0x20, WITHDRAWN, caller())
                    if iszero(d) {
                        tstore(0, 0)
                        stop()
                    }
                    sstore(not(caller()), rpt)
                    mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
                    mstore(0x04, caller())
                    mstore(0x24, d)
                    success := call(gas(), rewardToken, 0, 0x00, 0x44, 0x00, 0x20)
                    if and(and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)), success) {
                        log2(0x24, 0x20, REWARD_PAID, caller())
                        tstore(0, 0)
                        stop()
                    }
                    amount := d
                    stage := not(0)
                }
            }
        }
        if (stage < type(uint256).max - 1) {
            amount = _loadUser(msg.sender).balance;
            _withdrawSlow(amount);
            success = _send(token, amount);
        }
        if (stage != type(uint256).max) {
            _finishCall(token, success, WITHDRAWN, amount);
            assembly {
                mstore(0x40, 0x80) // the transfer used this memory
            }
            amount = _claimSlow();
            if (amount == 0) _unlockAndStop();
            success = _send(rewardToken, amount);
        }
        _finish(rewardToken, success, REWARD_PAID, amount);
    }

    /* ========== SLOW PATHS (any uint256, all maths checked) ========== */

    function _stakeSlow(uint256 amount) private notPaused {
        (Pool memory p, User memory u) = _accrue();
        require(amount > 0, "Cannot stake 0");
        p.supply += amount;
        u.balance += amount;
        _storePool(p);
        _storeUser(msg.sender, u);
    }

    function _withdrawSlow(uint256 amount) private {
        (Pool memory p, User memory u) = _accrue();
        require(amount > 0, "Cannot withdraw 0");
        p.supply -= amount;
        u.balance -= amount;
        _storePool(p);
        _storeUser(msg.sender, u);
    }

    function _claimSlow() private returns (uint256 reward) {
        (Pool memory p, User memory u) = _accrue();
        reward = u.rewards;
        u.rewards = 0;
        _storePool(p);
        _storeUser(msg.sender, u);
    }

    /// @dev Brings the pool and the caller up to date, in memory.
    function _accrue() private view returns (Pool memory p, User memory u) {
        p = _loadPool();
        p.perToken = _perToken(p);
        p.updated = _applicable(p);
        u = _loadUser(msg.sender);
        u.rewards = _earned(u, p.perToken);
        u.paid = p.perToken;
    }

    /* ========== INTERNALS ========== */

    /// @dev transferFrom(msg.sender, this, amount), leaving the first returned word at 0x00.
    function _pull(address token, uint256 amount) private returns (bool success) {
        assembly {
            mstore(0x00, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(0x04, caller())
            mstore(0x24, address())
            mstore(0x44, amount)
            success := call(gas(), token, 0, 0x00, 0x64, 0x00, 0x20)
        }
    }

    /// @dev transfer(msg.sender, amount), leaving the first returned word at 0x00.
    function _send(address token, uint256 amount) private returns (bool success) {
        assembly {
            mstore(0x00, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(0x04, caller())
            mstore(0x24, amount)
            success := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
        }
    }

    /// @dev Checks the token call just made, then emits its event.
    function _finishCall(address token, bool success, bytes32 topic, uint256 amount) private {
        _checkCall(token, success);
        assembly {
            mstore(0x00, amount)
            log2(0x00, 0x20, topic, caller())
        }
    }

    function _finish(address token, bool success, bytes32 topic, uint256 amount) private {
        _finishCall(token, success, topic, amount);
        _unlockAndStop();
    }

    function _unlockAndStop() private {
        assembly {
            tstore(0, 0)
            stop()
        }
    }

    function _entered() private view returns (bool e) {
        assembly {
            e := tload(0)
        }
    }

    /// @dev Checks the token call just made. Same rules as SafeERC20; returns only if the
    /// token has code, succeeded, and returned true or nothing.
    function _checkCall(address token, bool success) private view {
        uint256 size;
        uint256 value;
        assembly {
            size := returndatasize()
            value := mload(0x00)
        }
        if (success && (size == 0 ? token.code.length > 0 : size >= 32 && value == 1)) return;
        assembly {
            mstore(0x40, 0x80) // memory was used for the call; make it valid for the errors below
        }
        require(success, "SafeERC20: low-level call failed");
        require(size > 0, "SafeERC20: call to non-contract");
        if (size < 32 || value > 1) revert();
        revert("SafeERC20: ERC20 operation did not succeed");
    }

    function _applicable(Pool memory p) private view returns (uint256) {
        return block.timestamp < p.finish ? block.timestamp : p.finish;
    }

    function _perToken(Pool memory p) private view returns (uint256) {
        if (p.supply == 0) return p.perToken;
        return p.perToken + (((_applicable(p) - p.updated) * p.rate * 1e18) / p.supply);
    }

    function _earned(User memory u, uint256 perToken) private pure returns (uint256) {
        return (u.balance * (perToken - u.paid)) / 1e18 + u.rewards;
    }

    function _loadPool() private view returns (Pool memory p) {
        uint256 g = _packed;
        if (g >> 255 == 0) return _wide;
        uint256 w = 89 - 8 * ((g >> 253) & 3);
        p.supply = g & ((1 << w) - 1);
        p.perToken = (g & ((1 << 142) - 1)) >> w;
        p.rate = (g >> 189) & type(uint64).max;
        p.finish = _base + ((g >> 162) & ((1 << 27) - 1));
        p.updated = p.finish - ((g >> 142) & ((1 << 20) - 1));
    }

    function _storePool(Pool memory p) private {
        uint256 base = _base;
        if (
            !paused && p.finish > base && p.finish - base < 1 << 27 && p.finish >= p.updated
                && p.finish - p.updated < 1 << 20 && p.rate < 1 << 64
        ) {
            // Prefer a split leaving the supply room to grow fourfold, then any split that fits.
            for (uint256 spare = 2;; spare = 0) {
                for (uint256 i = 4; i > 0; --i) {
                    uint256 w = 89 - 8 * (i - 1);
                    if (p.supply >> (w - spare) == 0 && p.perToken >> (142 - w) == 0) {
                        _packed = (1 << 255) | ((i - 1) << 253) | (p.rate << 189) | ((p.finish - base) << 162)
                            | ((p.finish - p.updated) << 142) | (p.perToken << w) | p.supply;
                        return;
                    }
                }
                if (spare == 0) break;
            }
        }
        _wide = p;
        _packed = 0;
    }

    function _loadUser(address account) private view returns (User memory u) {
        uint256 word;
        assembly {
            word := sload(not(shr(96, shl(96, account))))
        }
        if (word >> 255 != 0) return _wideUsers[account];
        u.balance = word & ((1 << 90) - 1);
        u.paid = (word >> 90) & ((1 << 83) - 1);
        u.rewards = word >> 173;
    }

    function _storeUser(address account, User memory u) private {
        uint256 word;
        if (u.balance < 1 << 90 && u.paid < 1 << 83 && u.rewards < 1 << 82) {
            word = u.balance | (u.paid << 90) | (u.rewards << 173);
        } else {
            _wideUsers[account] = u;
            word = 1 << 255;
        }
        assembly {
            sstore(not(shr(96, shl(96, account))), word)
        }
    }

    /// @dev A paused pool is always wide, so that the fast path need not check for it.
    function _onPauseChanged() internal override {
        _storePool(_loadPool());
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _loadPool();
        p.perToken = _perToken(p);
        p.updated = _applicable(p);

        uint256 duration = rewardsDuration;
        if (block.timestamp >= p.finish) {
            p.rate = reward / duration;
        } else {
            uint256 remaining = p.finish - block.timestamp;
            uint256 leftover = remaining * p.rate;
            p.rate = (reward + leftover) / duration;
        }
        _storePool(p); // the token can read this state during balanceOf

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

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
