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

// https://docs.synthetix.io/contracts/Pausable
abstract contract Pausable is Owned {
    uint public lastPauseTime;

    // The packed global word; its layout is described in StakingRewards. The pause flag lives here so
    // that stake() does not need a separate storage read for it.
    uint256 internal _hot;
    uint256 internal constant PAUSED = 1 << 253;

    function paused() public view returns (bool) {
        return _hot & PAUSED != 0;
    }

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
        _hot ^= PAUSED;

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
 * Storage design
 * --------------
 * Everything an action needs is packed in two words: one global (_hot) and one per user. Each has a compact
 * layout, used whenever the values fit, and a wide layout that is used otherwise. Both are exact; no value is
 * ever rounded or truncated.
 *
 * _hot, compact (bit 255 clear):
 *   0..68    rewardPerTokenStored
 *   69..158  total supply
 *   159..183 periodFinish - lastUpdateTime
 *   184..211 periodFinish - _deployedAt
 *   212..222 D, 223..252 N: rewardRate == N * 1e18 / (D * 1 days), rounded down
 * _hot, wide (bit 255 set; rewardPerTokenStored is in _wideRewardPerToken, rate and finish in _rate/_finish):
 *   0..127   total supply
 *   128..191 lastUpdateTime
 * both: bit 253 paused, bit 254 locked (re-entry guard)
 * _rate and _finish are always up to date. A wide global word stays wide until the next notifyRewardAmount.
 *
 * User word, at storage slot ~account (cannot meet the low slots or, in practice, a hashed one):
 *   0..68 rewardPerToken paid, 69..158 balance, 159..254 rewards, bit 255 clear; or
 *   bit 255 set, with the values in _wideUsers.
 *
 * Each action has a fast path for compact words. Anything else, including every refusal that comes before the
 * token call, falls through to the *Slow version, which is the original logic.
 */
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    struct WideUser {
        uint256 balance;
        uint256 paid;
        uint256 rewards;
    }

    uint256 private constant WIDE = 1 << 255;
    uint256 private constant LOCKED = 1 << 254;
    uint256 private constant MAX_RPT = (1 << 69) - 1;
    uint256 private constant MAX_BALANCE = (1 << 90) - 1;
    uint256 private constant MAX_REWARDS = (1 << 96) - 1;
    bytes32 private constant STAKED_TOPIC = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    bytes32 private constant WITHDRAWN_TOPIC = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    bytes32 private constant REWARD_PAID_TOPIC = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 private immutable _deployedAt = block.timestamp;

    uint192 private _rate;
    uint64 private _finish;
    uint256 public rewardsDuration = 7 days;
    uint256 private _wideRewardPerToken;
    mapping(address => WideUser) private _wideUsers;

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
        _hot = WIDE;
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _finish;
    }

    function rewardRate() external view returns (uint256) {
        return _rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        (, , uint256 last) = _readGlobal(_hot);
        return last;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        (uint256 rpt, , ) = _readGlobal(_hot);
        return rpt;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, uint256 paid, ) = _readUser(account);
        return paid;
    }

    function rewards(address account) external view returns (uint256) {
        (, , uint256 reward) = _readUser(account);
        return reward;
    }

    function totalSupply() external view returns (uint256) {
        (, uint256 supply, ) = _readGlobal(_hot);
        return supply;
    }

    function balanceOf(address account) public view returns (uint256) {
        (uint256 balance, , ) = _readUser(account);
        return balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < _finish ? block.timestamp : _finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 rpt, ) = _current(_hot);
        return rpt;
    }

    function earned(address account) public view returns (uint256) {
        (, uint256 reward) = _earned(account, rewardPerToken());
        return reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rate) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        uint256 t = _deployedAt;
        address token = address(stakingToken);
        assembly {
            // For a token call that did not simply return true: returns if it is still good (no return
            // data), otherwise reverts as SafeERC20 does. Must run right after the call.
            function checkTransfer(to, success) {
                if iszero(extcodesize(to)) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 31)
                    mstore(0x60, "SafeERC20: call to non-contract")
                    revert(0x1c, 0x64)
                }
                if iszero(success) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 32)
                    mstore(0x60, "SafeERC20: low-level call failed")
                    revert(0x1c, 0x64)
                }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if mload(0) { revert(0, 0) } // not a bool: true never gets here
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 42)
                    mstore(0x60, "SafeERC20: ERC20 operation did n")
                    mstore(0x80, "ot succeed")
                    revert(0x1c, 0x84)
                }
            }
            // If a flag is set in h or u, some values here are meaningless, but the test below then fails:
            // a wide user word makes reward exceed 96 bits.
            let h := sload(_hot.slot)
            let mask := 0x3ffffffffffffffffffffff
            let supply := and(shr(69, h), mask)
            let next
            let rpt
            {
                // seconds left in the period, now and at the last update
                let left := sub(add(t, and(shr(184, h), 0xfffffff)), timestamp())
                let dt := sub(and(shr(159, h), 0x1ffffff), mul(left, sgt(left, 0)))
                // div by a zero supply gives 0, which is what an empty pool needs
                rpt := div(
                    mul(mul(dt, div(mul(shr(223, h), 1000000000000000000), mul(and(shr(212, h), 0x7ff), 86400))), 1000000000000000000),
                    supply
                )
                // next global word before any supply change: rpt += increase, time left -= dt, locked
                next := add(sub(add(h, rpt), shl(159, dt)), shl(254, 1))
            }
            let bal
            let reward
            {
                let u := sload(not(caller()))
                bal := and(shr(69, u), mask)
                mask := shr(21, mask) // 69 bits
                rpt := add(and(h, mask), rpt)
                reward := add(div(mul(bal, sub(rpt, and(u, mask))), 1000000000000000000), shr(159, u))
            }
            if iszero(or(or(or(shr(253, h), shr(69, rpt)), shr(96, reward)), or(iszero(amount), shr(90, or(amount, add(supply, amount)))))) {
                sstore(_hot.slot, add(next, shl(69, amount)))
                sstore(not(caller()), or(or(shl(159, reward), rpt), shl(69, add(bal, amount))))
                mstore(0, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                t := call(gas(), token, 0, 0x1c, 0x64, 0, 0x20)
                if iszero(and(t, and(gt(returndatasize(), 31), eq(mload(0), 1)))) { checkTransfer(token, t) }
                log2(0x60, 0x20, STAKED_TOPIC, caller())
                // Reload: the token may have called notifyRewardAmount or setPaused meanwhile.
                sstore(_hot.slot, sub(sload(_hot.slot), shl(254, 1)))
                stop()
            }
        }
        _stakeSlow(amount);
    }

    function withdraw(uint256 amount) public {
        uint256 t = _deployedAt;
        address token = address(stakingToken);
        assembly {
            // For a token call that did not simply return true: returns if it is still good (no return
            // data), otherwise reverts as SafeERC20 does. Must run right after the call.
            function checkTransfer(to, success) {
                if iszero(extcodesize(to)) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 31)
                    mstore(0x60, "SafeERC20: call to non-contract")
                    revert(0x1c, 0x64)
                }
                if iszero(success) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 32)
                    mstore(0x60, "SafeERC20: low-level call failed")
                    revert(0x1c, 0x64)
                }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if mload(0) { revert(0, 0) } // not a bool: true never gets here
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 42)
                    mstore(0x60, "SafeERC20: ERC20 operation did n")
                    mstore(0x80, "ot succeed")
                    revert(0x1c, 0x84)
                }
            }
            // If a flag is set in h or u, some values here are meaningless, but the test below then fails:
            // a wide user word makes reward exceed 96 bits.
            let h := sload(_hot.slot)
            let mask := 0x3ffffffffffffffffffffff
            let supply := and(shr(69, h), mask)
            let next
            let rpt
            {
                // seconds left in the period, now and at the last update
                let left := sub(add(t, and(shr(184, h), 0xfffffff)), timestamp())
                let dt := sub(and(shr(159, h), 0x1ffffff), mul(left, sgt(left, 0)))
                // div by a zero supply gives 0, which is what an empty pool needs
                rpt := div(
                    mul(mul(dt, div(mul(shr(223, h), 1000000000000000000), mul(and(shr(212, h), 0x7ff), 86400))), 1000000000000000000),
                    supply
                )
                // next global word before any supply change: rpt += increase, time left -= dt, locked
                next := add(sub(add(h, rpt), shl(159, dt)), shl(254, 1))
            }
            let bal
            let reward
            {
                let u := sload(not(caller()))
                bal := and(shr(69, u), mask)
                mask := shr(21, mask) // 69 bits
                rpt := add(and(h, mask), rpt)
                reward := add(div(mul(bal, sub(rpt, and(u, mask))), 1000000000000000000), shr(159, u))
            }
            if iszero(or(or(or(shr(253, h), shr(69, rpt)), shr(96, reward)), or(iszero(amount), gt(amount, bal)))) {
                sstore(_hot.slot, sub(next, shl(69, amount)))
                sstore(not(caller()), or(or(shl(159, reward), rpt), shl(69, sub(bal, amount))))
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                t := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(t, and(gt(returndatasize(), 31), eq(mload(0), 1)))) { checkTransfer(token, t) }
                log2(0x40, 0x20, WITHDRAWN_TOPIC, caller())
                // Reload: the token may have called notifyRewardAmount or setPaused meanwhile.
                sstore(_hot.slot, sub(sload(_hot.slot), shl(254, 1)))
                stop()
            }
        }
        _withdrawSlow(amount);
    }

    function getReward() public {
        uint256 t = _deployedAt;
        address token = address(rewardsToken);
        assembly {
            // For a token call that did not simply return true: returns if it is still good (no return
            // data), otherwise reverts as SafeERC20 does. Must run right after the call.
            function checkTransfer(to, success) {
                if iszero(extcodesize(to)) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 31)
                    mstore(0x60, "SafeERC20: call to non-contract")
                    revert(0x1c, 0x64)
                }
                if iszero(success) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 32)
                    mstore(0x60, "SafeERC20: low-level call failed")
                    revert(0x1c, 0x64)
                }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if mload(0) { revert(0, 0) } // not a bool: true never gets here
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 42)
                    mstore(0x60, "SafeERC20: ERC20 operation did n")
                    mstore(0x80, "ot succeed")
                    revert(0x1c, 0x84)
                }
            }
            // If a flag is set in h or u, some values here are meaningless, but the test below then fails:
            // a wide user word makes reward exceed 96 bits.
            let h := sload(_hot.slot)
            let mask := 0x3ffffffffffffffffffffff
            let supply := and(shr(69, h), mask)
            let next
            let rpt
            {
                // seconds left in the period, now and at the last update
                let left := sub(add(t, and(shr(184, h), 0xfffffff)), timestamp())
                let dt := sub(and(shr(159, h), 0x1ffffff), mul(left, sgt(left, 0)))
                // div by a zero supply gives 0, which is what an empty pool needs
                rpt := div(
                    mul(mul(dt, div(mul(shr(223, h), 1000000000000000000), mul(and(shr(212, h), 0x7ff), 86400))), 1000000000000000000),
                    supply
                )
                // next global word before any supply change: rpt += increase, time left -= dt, locked
                next := add(sub(add(h, rpt), shl(159, dt)), shl(254, 1))
            }
            let bal
            let reward
            {
                let u := sload(not(caller()))
                bal := and(shr(69, u), mask)
                mask := shr(21, mask) // 69 bits
                rpt := add(and(h, mask), rpt)
                reward := add(div(mul(bal, sub(rpt, and(u, mask))), 1000000000000000000), shr(159, u))
            }
            if iszero(or(or(shr(253, h), shr(69, rpt)), shr(96, reward))) {
                sstore(not(caller()), or(shl(69, bal), rpt))
                if iszero(reward) {
                    sstore(_hot.slot, sub(next, shl(254, 1)))
                    stop()
                }
                sstore(_hot.slot, next)
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                t := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(t, and(gt(returndatasize(), 31), eq(mload(0), 1)))) { checkTransfer(token, t) }
                log2(0x40, 0x20, REWARD_PAID_TOPIC, caller())
                // Reload: the token may have called notifyRewardAmount or setPaused meanwhile.
                sstore(_hot.slot, sub(sload(_hot.slot), shl(254, 1)))
                stop()
            }
        }
        _getRewardSlow();
    }

    function exit() external {
        uint256 t = _deployedAt;
        address token = address(stakingToken);
        address paid = address(rewardsToken);
        assembly {
            // For a token call that did not simply return true: returns if it is still good (no return
            // data), otherwise reverts as SafeERC20 does. Must run right after the call.
            function checkTransfer(to, success) {
                if iszero(extcodesize(to)) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 31)
                    mstore(0x60, "SafeERC20: call to non-contract")
                    revert(0x1c, 0x64)
                }
                if iszero(success) {
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 32)
                    mstore(0x60, "SafeERC20: low-level call failed")
                    revert(0x1c, 0x64)
                }
                if returndatasize() {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    if mload(0) { revert(0, 0) } // not a bool: true never gets here
                    mstore(0, 0x08c379a0) // Error(string)
                    mstore(0x20, 0x20)
                    mstore(0x40, 42)
                    mstore(0x60, "SafeERC20: ERC20 operation did n")
                    mstore(0x80, "ot succeed")
                    revert(0x1c, 0x84)
                }
            }
            // If a flag is set in h or u, some values here are meaningless, but the test below then fails:
            // a wide user word makes reward exceed 96 bits.
            let h := sload(_hot.slot)
            let mask := 0x3ffffffffffffffffffffff
            let supply := and(shr(69, h), mask)
            let next
            let rpt
            {
                // seconds left in the period, now and at the last update
                let left := sub(add(t, and(shr(184, h), 0xfffffff)), timestamp())
                let dt := sub(and(shr(159, h), 0x1ffffff), mul(left, sgt(left, 0)))
                // div by a zero supply gives 0, which is what an empty pool needs
                rpt := div(
                    mul(mul(dt, div(mul(shr(223, h), 1000000000000000000), mul(and(shr(212, h), 0x7ff), 86400))), 1000000000000000000),
                    supply
                )
                // next global word before any supply change: rpt += increase, time left -= dt, locked
                next := add(sub(add(h, rpt), shl(159, dt)), shl(254, 1))
            }
            let bal
            let reward
            {
                let u := sload(not(caller()))
                bal := and(shr(69, u), mask)
                mask := shr(21, mask) // 69 bits
                rpt := add(and(h, mask), rpt)
                reward := add(div(mul(bal, sub(rpt, and(u, mask))), 1000000000000000000), shr(159, u))
            }
            if iszero(or(or(or(shr(253, h), shr(69, rpt)), shr(96, reward)), iszero(bal))) {
                sstore(_hot.slot, sub(next, shl(69, bal)))
                sstore(not(caller()), or(shl(159, reward), rpt))
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, bal)
                t := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(t, and(gt(returndatasize(), 31), eq(mload(0), 1)))) { checkTransfer(token, t) }
                log2(0x40, 0x20, WITHDRAWN_TOPIC, caller())
                // Still locked, so nobody's stake or rewards can have changed. A notifyRewardAmount made by
                // the token leaves rewardPerToken as it is, because no time has passed.
                if reward {
                    sstore(not(caller()), rpt)
                    mstore(0, 0xa9059cbb)
                    mstore(0x40, reward)
                    t := call(gas(), paid, 0, 0x1c, 0x44, 0, 0x20)
                    if iszero(and(t, and(gt(returndatasize(), 31), eq(mload(0), 1)))) { checkTransfer(paid, t) }
                    log2(0x40, 0x20, REWARD_PAID_TOPIC, caller())
                }
                // Reload: the token may have called notifyRewardAmount or setPaused meanwhile.
                sstore(_hot.slot, sub(sload(_hot.slot), shl(254, 1)))
                stop()
            }
        }
        _withdrawSlow(balanceOf(msg.sender));
        _getRewardSlow();
    }

    /* ========== GENERAL PATHS ========== */

    function _stakeSlow(uint256 amount) private {
        uint256 h = _hot;
        require(h & LOCKED == 0, "ReentrancyGuard: reentrant call");
        require(h & PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 supply) = _current(h);
        (uint256 balance, uint256 reward) = _earned(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        supply += amount;
        balance += amount;
        if (supply > type(uint128).max) {
            // Too big to record. Refuse, with the token's own refusal if it has one.
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            _panicOverflow();
        }
        _writeUser(msg.sender, balance, rpt, reward);
        _writeGlobal(h | LOCKED, rpt, supply, lastTimeRewardApplicable());
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _hot &= ~LOCKED;
    }

    function _withdrawSlow(uint256 amount) private {
        uint256 h = _hot;
        require(h & LOCKED == 0, "ReentrancyGuard: reentrant call");
        (uint256 rpt, uint256 supply) = _current(h);
        (uint256 balance, uint256 reward) = _earned(msg.sender, rpt);
        require(amount > 0, "Cannot withdraw 0");
        supply -= amount;
        balance -= amount;
        _writeUser(msg.sender, balance, rpt, reward);
        _writeGlobal(h | LOCKED, rpt, supply, lastTimeRewardApplicable());
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _hot &= ~LOCKED;
    }

    function _getRewardSlow() private {
        uint256 h = _hot;
        require(h & LOCKED == 0, "ReentrancyGuard: reentrant call");
        (uint256 rpt, uint256 supply) = _current(h);
        (uint256 balance, uint256 reward) = _earned(msg.sender, rpt);
        _writeUser(msg.sender, balance, rpt, 0);
        _writeGlobal(h | LOCKED, rpt, supply, lastTimeRewardApplicable());
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _hot &= ~LOCKED;
    }

    /* ========== STORAGE ACCESS ========== */

    function _readGlobal(uint256 h) private view returns (uint256 rpt, uint256 supply, uint256 last) {
        if (h & WIDE == 0) {
            rpt = h & MAX_RPT;
            supply = (h >> 69) & MAX_BALANCE;
            last = _finish - ((h >> 159) & 0x1ffffff);
        } else {
            rpt = _wideRewardPerToken;
            supply = uint128(h);
            last = uint64(h >> 128);
        }
    }

    /// Reward per token as of now, and the total supply.
    function _current(uint256 h) private view returns (uint256 rpt, uint256 supply) {
        uint256 last;
        (rpt, supply, last) = _readGlobal(h);
        if (supply != 0) {
            rpt += ((lastTimeRewardApplicable() - last) * _rate * 1e18) / supply;
        }
    }

    /// Keeps the flags of h, and its period description if it is compact.
    function _writeGlobal(uint256 h, uint256 rpt, uint256 supply, uint256 last) private {
        if (h & WIDE == 0 && rpt <= MAX_RPT && supply <= MAX_BALANCE) {
            _hot = ((h >> 184) << 184) | ((_finish - last) << 159) | (supply << 69) | rpt;
        } else {
            _wideRewardPerToken = rpt;
            // supply was checked by _stakeSlow, last is at most _finish
            _hot = (h & (PAUSED | LOCKED)) | WIDE | (last << 128) | supply;
        }
    }

    function _readUser(address account) private view returns (uint256 balance, uint256 paid, uint256 reward) {
        uint256 u;
        assembly {
            u := sload(not(shr(96, shl(96, account))))
        }
        if (u & WIDE == 0) return ((u >> 69) & MAX_BALANCE, u & MAX_RPT, u >> 159);
        WideUser storage w = _wideUsers[account];
        return (w.balance, w.paid, w.rewards);
    }

    function _earned(address account, uint256 rpt) private view returns (uint256 balance, uint256 reward) {
        uint256 paid;
        (balance, paid, reward) = _readUser(account);
        reward = (balance * (rpt - paid)) / 1e18 + reward;
    }

    function _writeUser(address account, uint256 balance, uint256 paid, uint256 reward) private {
        uint256 u = WIDE;
        if (balance <= MAX_BALANCE && paid <= MAX_RPT && reward <= MAX_REWARDS) {
            u = (reward << 159) | (balance << 69) | paid;
        } else {
            _wideUsers[account] = WideUser(balance, paid, reward);
        }
        assembly {
            sstore(not(shr(96, shl(96, account))), u)
        }
    }

    function _panicOverflow() private pure {
        assembly {
            mstore(0, 0x4e487b71)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 h = _hot;
        (uint256 rpt, uint256 supply) = _current(h);
        uint256 duration = rewardsDuration;
        uint256 finish = _finish;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * _rate;
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > type(uint192).max || finish > type(uint64).max) _panicOverflow();
        _rate = uint192(rate);
        _finish = uint64(finish);
        _writeGlobal((h & (PAUSED | LOCKED)) | _describePeriod(rate, duration, finish), rpt, supply, block.timestamp);
        emit RewardAdded(reward);
    }

    /// The period in compact form (bits 184..252 of _hot), or WIDE if it has none.
    function _describePeriod(uint256 rate, uint256 duration, uint256 finish) private view returns (uint256) {
        uint256 offset = finish - _deployedAt;
        // rate * duration <= the token balance, so this cannot overflow for any rate that passes the first test
        if (rate >> 96 != 0 || duration >> 25 != 0 || duration % 1 days != 0 || offset >> 28 != 0) return WIDE;
        uint256 n = (rate * duration + 1e18 - 1) / 1e18;
        if (n >> 30 != 0 || (n * 1e18) / duration != rate) return WIDE;
        return (n << 223) | ((duration / 1 days) << 212) | (offset << 184);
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
            _finish == 0 || block.timestamp > _finish,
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
