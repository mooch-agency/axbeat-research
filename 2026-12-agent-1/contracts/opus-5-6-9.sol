// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas-optimised: packed storage, immutable tokens, and assembly for the user actions. See the notes on StakingRewards.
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

    function paused() public view virtual returns (bool);
    function _writePaused(bool _paused) internal virtual;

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
        _writePaused(_paused);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);
}

/**
 * @dev Storage is packed so that each user action touches two pool slots and one account slot.
 *
 * _pool     bits   0..95   total staked
 *           bits  96..135  time of the last update, NOT capped at periodFinish (readers cap it)
 *           bit   136      re-entry lock
 *           bits 137..255  rewardPerTokenStored, low 119 bits
 * _program  bits   0..39   periodFinish
 *           bit   40       paused
 *           bits  41..136  rewardRate
 *           bits 137..255  rewardPerTokenStored, high bits (almost always unchanged, so rarely written)
 * account   bits   0..95   balance
 *           bits  96..180  rewards, low 85 bits
 *           bit   181      set if the account's overflow slot is in use
 *           bits 182..255  userRewardPerTokenPaid, low 74 bits
 * overflow  bits   0..127  rewards, high bits
 *           bits 128..255  userRewardPerTokenPaid, high bits
 *
 * The account slot is ~account and the overflow slot is that with bit 160 flipped: neither can meet the low
 * slots used by the declared variables, nor each other.
 *
 * An account word is written with bit 181 clear whenever reward < 2^85 and rpt < 2^74; the overflow slot is then
 * not read, and it is rewritten in full before the bit is next set. rewardPerToken never falls, so its high bits
 * in _program can only need writing when rpt >= 2^119, which is inside that same slow path.
 *
 * No overflow in the unchecked maths: stake() keeps the total under 2^96 and notifyRewardAmount() keeps
 * rewardRate under 2^96 and periodFinish under 2^40, so everything ever paid out, times 1e18, is under
 * 2^(40+96+60) = 2^196. That bounds rewardPerToken and balance * (rewardPerToken - paid), as balance <= total.
 *
 * Unlocking writes back the _pool word computed before the token call. The only other function that writes _pool
 * and can run during that call is notifyRewardAmount(). It runs at the same timestamp, so it leaves the
 * word as it is. Anything else that can change during the call must therefore stay out of _pool.
 */
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    uint256 private _pool;
    uint256 private _program;

    uint256 private constant MASK40 = 0xffffffffff;
    uint256 private constant MASK85 = 0x1fffffffffffffffffffff;
    uint256 private constant MASK96 = 0xffffffffffffffffffffffff;
    uint256 private constant MASK128 = 0xffffffffffffffffffffffffffffffff;
    uint256 private constant LOW137 = 0x1ffffffffffffffffffffffffffffffffff;
    uint256 private constant PAUSED = 0x10000000000; // bit 40
    uint256 private constant LOCKED = 0x10000000000000000000000000000000000; // bit 136
    uint256 private constant WIDE = 0x2000000000000000000000000000000000000000000000; // bit 181
    uint256 private constant EXT = 0x0010000000000000000000000000000000000000000; // bit 160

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

    function totalSupply() public view returns (uint256) {
        return _pool & MASK96;
    }

    function balanceOf(address account) public view returns (uint256 balance) {
        (balance,,) = _account(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _account(account);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _account(account);
    }

    function periodFinish() public view returns (uint256) {
        return _program & MASK40;
    }

    function rewardRate() public view returns (uint256) {
        return (_program >> 41) & MASK96;
    }

    function paused() public view override returns (bool) {
        return _program & PAUSED != 0;
    }

    function lastUpdateTime() public view returns (uint256) {
        uint256 updated = (_pool >> 96) & MASK40;
        uint256 finish = periodFinish();
        return updated < finish ? updated : finish;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        return (_pool >> 137) | ((_program >> 137) << 119);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) {
            return rewardPerTokenStored();
        }
        return
            rewardPerTokenStored() + (((lastTimeRewardApplicable() - lastUpdateTime()) * rewardRate() * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _account(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    function _account(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 word;
        uint256 ext;
        assembly {
            let slot := not(and(account, 0xffffffffffffffffffffffffffffffffffffffff))
            word := sload(slot)
            if and(word, WIDE) { ext := sload(xor(slot, EXT)) }
        }
        balance = word & MASK96;
        reward = ((word >> 96) & MASK85) | ((ext & MASK128) << 85);
        paid = (word >> 182) | ((ext >> 128) << 74);
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        bytes32 topic = Staked.selector;
        assembly {
            // Reverts with Error(string). Messages are at most 64 bytes.
            function fail(len, w0, w1) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, w0)
                mstore(0x64, w1)
                revert(0x00, add(0x64, shl(5, gt(len, 0x20))))
            }
            // Reached unless the token returned exactly `true`: sorts out the other outcomes as SafeERC20 does.
            function checkCall(ok, target) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            // Slow path for values too wide for the account word: writes the high bits to their other homes.
            // Returns the flag to merge into the account word.
            function spill(rpt, reward) -> flag {
                let b_ := sload(_program.slot)
                if xor(shr(119, rpt), shr(137, b_)) {
                    sstore(_program.slot, or(and(b_, LOW137), shl(137, shr(119, rpt))))
                }
                let ext := or(shl(128, shr(74, rpt)), shr(85, reward))
                sstore(xor(not(caller()), EXT), ext)
                if ext { flag := WIDE }
            }
            function panic() {
                mstore(0x00, shl(224, 0x4e487b71))
                mstore(0x04, 0x11)
                revert(0x00, 0x24)
            }
            function pull(token_, amount_) {
                mstore(0x00, shl(224, 0x23b872dd)) // transferFrom(address,address,uint256)
                mstore(0x04, caller())
                mstore(0x24, address())
                mstore(0x44, amount_)
                let ok := call(gas(), token_, 0, 0x00, 0x64, 0x00, 0x20)
                if iszero(and(and(ok, gt(returndatasize(), 0x1f)), eq(mload(0x00), 1))) { checkCall(ok, token_) }
            }
            // --- load the pool
            let a := sload(_pool.slot)
            let b := sload(_program.slot)
            let total := and(a, MASK96)
            total := add(total, amount)
            // One test for every refusal; which one it is gets sorted out inside.
            if or(or(and(a, LOCKED), and(b, PAUSED)), or(iszero(amount), shr(96, or(total, amount)))) {
                if and(a, LOCKED) { fail(31, "ReentrancyGuard: reentrant call", 0) }
                if and(b, PAUSED) {
                    fail(60, "This action cannot be performed ", "while the contract is paused")
                }
                if iszero(amount) { fail(14, "Cannot stake 0", 0) }
                // Too large to store: always refused, with the token's own refusal taking precedence.
                if lt(total, amount) { panic() }
                sstore(_pool.slot, or(a, LOCKED))
                pull(token, amount)
                panic()
            }
            // --- bring reward-per-token up to date (EVM division by zero gives 0, so an empty pool adds nothing)
            let rpt := or(shr(137, a), shl(119, shr(137, b)))
            {
                let last := and(shr(96, a), MASK40)
                let elapsed := sub(timestamp(), last)
                let finish := and(b, MASK40)
                if gt(timestamp(), finish) { elapsed := mul(gt(finish, last), sub(finish, last)) }
                rpt := add(rpt, div(mul(mul(elapsed, and(shr(41, b), MASK96)), 1000000000000000000), sub(total, amount)))
            }
            // --- bring the caller up to date
            let u := sload(not(caller()))
            let bal := and(u, MASK96)
            let reward := and(shr(96, u), MASK85)
            {
                let paid := shr(182, u)
                if and(u, WIDE) {
                    let ext := sload(xor(not(caller()), EXT))
                    paid := or(paid, shl(74, shr(128, ext)))
                    reward := or(reward, shl(85, and(ext, MASK128)))
                }
                reward := add(reward, div(mul(bal, sub(rpt, paid)), 1000000000000000000))
            }
            // --- store the caller
            {
                let w := or(or(add(bal, amount), shl(96, reward)), shl(182, rpt))
                if or(shr(85, reward), shr(74, rpt)) {
                    w := or(or(or(add(bal, amount), shl(96, and(reward, MASK85))), shl(182, rpt)), spill(rpt, reward))
                }
                sstore(not(caller()), w)
            }
            // --- store the pool, locked until the token call is done
            a := or(or(total, shl(96, timestamp())), shl(137, rpt))
            sstore(_pool.slot, or(a, LOCKED))
            pull(token, amount)
            log2(0x44, 0x20, topic, caller())
            sstore(_pool.slot, a)
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        address token = address(stakingToken);
        bytes32 topic = Withdrawn.selector;
        assembly {
            // Reverts with Error(string). Messages are at most 64 bytes.
            function fail(len, w0, w1) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, w0)
                mstore(0x64, w1)
                revert(0x00, add(0x64, shl(5, gt(len, 0x20))))
            }
            // Reached unless the token returned exactly `true`: sorts out the other outcomes as SafeERC20 does.
            function checkCall(ok, target) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            // Slow path for values too wide for the account word: writes the high bits to their other homes.
            // Returns the flag to merge into the account word.
            function spill(rpt, reward) -> flag {
                let b_ := sload(_program.slot)
                if xor(shr(119, rpt), shr(137, b_)) {
                    sstore(_program.slot, or(and(b_, LOW137), shl(137, shr(119, rpt))))
                }
                let ext := or(shl(128, shr(74, rpt)), shr(85, reward))
                sstore(xor(not(caller()), EXT), ext)
                if ext { flag := WIDE }
            }
            function panic() {
                mstore(0x00, shl(224, 0x4e487b71))
                mstore(0x04, 0x11)
                revert(0x00, 0x24)
            }
            // --- load the pool
            let a := sload(_pool.slot)
            let b := sload(_program.slot)
            let total := and(a, MASK96)
            // --- bring reward-per-token up to date (EVM division by zero gives 0, so an empty pool adds nothing)
            let rpt := or(shr(137, a), shl(119, shr(137, b)))
            {
                let last := and(shr(96, a), MASK40)
                let elapsed := sub(timestamp(), last)
                let finish := and(b, MASK40)
                if gt(timestamp(), finish) { elapsed := mul(gt(finish, last), sub(finish, last)) }
                rpt := add(rpt, div(mul(mul(elapsed, and(shr(41, b), MASK96)), 1000000000000000000), total))
            }
            // --- bring the caller up to date
            let u := sload(not(caller()))
            let bal := and(u, MASK96)
            let reward := and(shr(96, u), MASK85)
            {
                let paid := shr(182, u)
                if and(u, WIDE) {
                    let ext := sload(xor(not(caller()), EXT))
                    paid := or(paid, shl(74, shr(128, ext)))
                    reward := or(reward, shl(85, and(ext, MASK128)))
                }
                reward := add(reward, div(mul(bal, sub(rpt, paid)), 1000000000000000000))
            }
            // One test for every refusal, before anything is written. bal <= total, so it covers both subtractions.
            if or(or(and(a, LOCKED), iszero(amount)), gt(amount, bal)) {
                if and(a, LOCKED) { fail(31, "ReentrancyGuard: reentrant call", 0) }
                if iszero(amount) { fail(17, "Cannot withdraw 0", 0) }
                panic()
            }
            // --- store the caller
            {
                let w := or(or(sub(bal, amount), shl(96, reward)), shl(182, rpt))
                if or(shr(85, reward), shr(74, rpt)) {
                    w := or(or(or(sub(bal, amount), shl(96, and(reward, MASK85))), shl(182, rpt)), spill(rpt, reward))
                }
                sstore(not(caller()), w)
            }
            // --- store the pool, locked until the token call is done
            a := or(or(sub(total, amount), shl(96, timestamp())), shl(137, rpt))
            sstore(_pool.slot, or(a, LOCKED))
            mstore(0x00, shl(224, 0xa9059cbb)) // transfer(address,uint256)
            mstore(0x04, caller())
            mstore(0x24, amount)
            {
                let ok := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                if iszero(and(and(ok, gt(returndatasize(), 0x1f)), eq(mload(0x00), 1))) { checkCall(ok, token) }
            }
            log2(0x24, 0x20, topic, caller())
            sstore(_pool.slot, a)
            stop()
        }
    }

    function getReward() external {
        address token = address(rewardsToken);
        bytes32 topic = RewardPaid.selector;
        assembly {
            // Reverts with Error(string). Messages are at most 64 bytes.
            function fail(len, w0, w1) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, w0)
                mstore(0x64, w1)
                revert(0x00, add(0x64, shl(5, gt(len, 0x20))))
            }
            // Reached unless the token returned exactly `true`: sorts out the other outcomes as SafeERC20 does.
            function checkCall(ok, target) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            // Slow path for values too wide for the account word: writes the high bits to their other homes.
            // Returns the flag to merge into the account word.
            function spill(rpt, reward) -> flag {
                let b_ := sload(_program.slot)
                if xor(shr(119, rpt), shr(137, b_)) {
                    sstore(_program.slot, or(and(b_, LOW137), shl(137, shr(119, rpt))))
                }
                let ext := or(shl(128, shr(74, rpt)), shr(85, reward))
                sstore(xor(not(caller()), EXT), ext)
                if ext { flag := WIDE }
            }
            // --- load the pool
            let a := sload(_pool.slot)
            let b := sload(_program.slot)
            let total := and(a, MASK96)
            if and(a, LOCKED) { fail(31, "ReentrancyGuard: reentrant call", 0) }
            // --- bring reward-per-token up to date (EVM division by zero gives 0, so an empty pool adds nothing)
            let rpt := or(shr(137, a), shl(119, shr(137, b)))
            {
                let last := and(shr(96, a), MASK40)
                let elapsed := sub(timestamp(), last)
                let finish := and(b, MASK40)
                if gt(timestamp(), finish) { elapsed := mul(gt(finish, last), sub(finish, last)) }
                rpt := add(rpt, div(mul(mul(elapsed, and(shr(41, b), MASK96)), 1000000000000000000), total))
            }
            // --- bring the caller up to date
            let u := sload(not(caller()))
            let bal := and(u, MASK96)
            let reward := and(shr(96, u), MASK85)
            {
                let paid := shr(182, u)
                if and(u, WIDE) {
                    let ext := sload(xor(not(caller()), EXT))
                    paid := or(paid, shl(74, shr(128, ext)))
                    reward := or(reward, shl(85, and(ext, MASK128)))
                }
                reward := add(reward, div(mul(bal, sub(rpt, paid)), 1000000000000000000))
            }
            // --- store the caller, with nothing left to claim
            {
                let w := or(bal, shl(182, rpt))
                if shr(74, rpt) { w := or(w, spill(rpt, 0)) }
                sstore(not(caller()), w)
            }
            // --- store the pool, locked until the token call is done
            a := or(or(total, shl(96, timestamp())), shl(137, rpt))
            if reward {
                sstore(_pool.slot, or(a, LOCKED))
                mstore(0x00, shl(224, 0xa9059cbb)) // transfer(address,uint256)
                mstore(0x04, caller())
                mstore(0x24, reward)
                {
                    let ok := call(gas(), token, 0, 0x00, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, gt(returndatasize(), 0x1f)), eq(mload(0x00), 1))) { checkCall(ok, token) }
                }
                log2(0x24, 0x20, topic, caller())
            }
            sstore(_pool.slot, a)
            stop()
        }
    }

    /// @dev withdraw(balance) then getReward(), under one lock.
    function exit() external {
        address staking = address(stakingToken);
        address rewarding = address(rewardsToken);
        bytes32 withdrawnTopic = Withdrawn.selector;
        bytes32 paidTopic = RewardPaid.selector;
        assembly {
            // Reverts with Error(string). Messages are at most 64 bytes.
            function fail(len, w0, w1) {
                mstore(0x00, shl(224, 0x08c379a0))
                mstore(0x04, 0x20)
                mstore(0x24, len)
                mstore(0x44, w0)
                mstore(0x64, w1)
                revert(0x00, add(0x64, shl(5, gt(len, 0x20))))
            }
            // Reached unless the token returned exactly `true`: sorts out the other outcomes as SafeERC20 does.
            function checkCall(ok, target) {
                if iszero(extcodesize(target)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if or(lt(returndatasize(), 0x20), gt(mload(0x00), 1)) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            // Slow path for values too wide for the account word: writes the high bits to their other homes.
            // Returns the flag to merge into the account word.
            function spill(rpt, reward) -> flag {
                let b_ := sload(_program.slot)
                if xor(shr(119, rpt), shr(137, b_)) {
                    sstore(_program.slot, or(and(b_, LOW137), shl(137, shr(119, rpt))))
                }
                let ext := or(shl(128, shr(74, rpt)), shr(85, reward))
                sstore(xor(not(caller()), EXT), ext)
                if ext { flag := WIDE }
            }
            // --- load the pool
            let a := sload(_pool.slot)
            let b := sload(_program.slot)
            let total := and(a, MASK96)
            // --- bring reward-per-token up to date (EVM division by zero gives 0, so an empty pool adds nothing)
            let rpt := or(shr(137, a), shl(119, shr(137, b)))
            {
                let last := and(shr(96, a), MASK40)
                let elapsed := sub(timestamp(), last)
                let finish := and(b, MASK40)
                if gt(timestamp(), finish) { elapsed := mul(gt(finish, last), sub(finish, last)) }
                rpt := add(rpt, div(mul(mul(elapsed, and(shr(41, b), MASK96)), 1000000000000000000), total))
            }
            // --- bring the caller up to date
            let u := sload(not(caller()))
            let bal := and(u, MASK96)
            let reward := and(shr(96, u), MASK85)
            {
                let paid := shr(182, u)
                if and(u, WIDE) {
                    let ext := sload(xor(not(caller()), EXT))
                    paid := or(paid, shl(74, shr(128, ext)))
                    reward := or(reward, shl(85, and(ext, MASK128)))
                }
                reward := add(reward, div(mul(bal, sub(rpt, paid)), 1000000000000000000))
            }
            // One test for both refusals, before anything is written.
            if or(and(a, LOCKED), iszero(bal)) {
                if and(a, LOCKED) { fail(31, "ReentrancyGuard: reentrant call", 0) }
                fail(17, "Cannot withdraw 0", 0)
            }
            // The reward stays visible in rewards() while the staking token is being called, as in the original.
            // --- store the caller
            {
                let w := or(shl(96, reward), shl(182, rpt))
                if or(shr(85, reward), shr(74, rpt)) {
                    w := or(or(shl(96, and(reward, MASK85)), shl(182, rpt)), spill(rpt, reward))
                }
                sstore(not(caller()), w)
            }
            // --- store the pool, locked until the token call is done
            a := or(or(sub(total, bal), shl(96, timestamp())), shl(137, rpt))
            sstore(_pool.slot, or(a, LOCKED))
            mstore(0x00, shl(224, 0xa9059cbb)) // transfer(address,uint256)
            mstore(0x04, caller())
            mstore(0x24, bal)
            {
                let ok := call(gas(), staking, 0, 0x00, 0x44, 0x00, 0x20)
                if iszero(and(and(ok, gt(returndatasize(), 0x1f)), eq(mload(0x00), 1))) { checkCall(ok, staking) }
            }
            log2(0x24, 0x20, withdrawnTopic, caller())
            if reward {
                {
                    let w := shl(182, rpt)
                    if shr(74, rpt) { w := or(w, spill(rpt, 0)) }
                    sstore(not(caller()), w)
                }
                mstore(0x00, shl(224, 0xa9059cbb)) // transfer(address,uint256)
                mstore(0x04, caller())
                mstore(0x24, reward)
                {
                    let ok := call(gas(), rewarding, 0, 0x00, 0x44, 0x00, 0x20)
                    if iszero(and(and(ok, gt(returndatasize(), 0x1f)), eq(mload(0x00), 1))) { checkCall(ok, rewarding) }
                }
                log2(0x24, 0x20, paidTopic, caller())
            }
            sstore(_pool.slot, a)
            stop()
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        // Bring the pool up to date, keeping the total and the lock.
        uint256 rpt = rewardPerToken();
        uint256 finish = periodFinish();
        uint256 rate = rewardRate();
        uint256 flags = (_program & PAUSED) | ((rpt >> 119) << 137);
        _pool = (_pool & (MASK96 | LOCKED)) | (block.timestamp << 96) | (rpt << 137);

        if (block.timestamp >= finish) {
            rate = reward / rewardsDuration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rate;
            rate = (reward + leftover) / rewardsDuration;
        }
        bool fits = rate <= MASK96;
        if (fits) _program = flags | (rate << 41) | finish;

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / rewardsDuration, "Provided reward too high");

        finish = block.timestamp + rewardsDuration;
        assert(fits && finish <= MASK40); // too large to store
        _program = flags | (rate << 41) | finish;
        emit RewardAdded(reward);
    }

    function _writePaused(bool _paused) internal override {
        _program = _paused ? _program | PAUSED : _program & ~PAUSED;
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
            block.timestamp > periodFinish(),
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(rewardsDuration);
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
