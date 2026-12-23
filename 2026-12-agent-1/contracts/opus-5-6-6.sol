// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Then rewritten to use less gas: packed storage (see PackedStorage), immutable tokens, assembly for the four actions.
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

/**
 * Packed storage. An action touches at most three words:
 *
 *  _terms  [128..255] periodFinish | [127] paused | [0..126] rewardRate            (always up to date)
 *  user    [184..255] userRewardPerTokenPaid | [96..183] rewards | [0..95] balance (at slot ~account)
 *  _pool   in one of two forms:
 *    wide    [255] 0 | [254] entered | [253] touched | [136..252] rewardPerTokenStored
 *            | [96..135] time of last update | [0..95] total supply
 *    compact [255] 1 | [253..254] layout | [227..252] periodFinish - deployment time
 *            | [207..226] periodFinish - lastUpdateTime | [0..206] rewardPerTokenStored, rewardRate, total supply
 *            It repeats the terms, so an action needn't read _terms. The layout says how the low 207 bits are
 *            shared out (see SUPPLY_BITS). Used whenever everything fits and the contract is neither paused nor entered.
 *
 * A value too big for its field is never cut short:
 *  - a pool that doesn't fit the compact form uses the wide one;
 *  - a rewardPerTokenStored that doesn't fit that is marked by an all-ones field and kept whole in _wideRewardPerToken;
 *  - if a user's paid mark or rewards don't fit, the paid field is all ones and both are kept whole at
 *    slots (1 << 160 | account) and (2 << 160 | account);
 *  - a stake that would take the total supply over 96 bits is refused, and so is a reward rate over 127 bits.
 *
 * During a token call _pool is wide, up to date and marked entered. The time of last update is then the block time,
 * so of all that can still run only a change of terms matters: it sets the touched flag, and the action then keeps the
 * wide form instead of writing back a compact one with the old terms.
 */
abstract contract PackedStorage {
    uint256 internal _pool; // must stay at slot 0
    uint256 internal _terms; // must stay at slot 1
    uint256 internal _wideRewardPerToken;

    uint256 internal constant COMPACT = 1 << 255;
    uint256 internal constant ENTERED = 1 << 254;
    uint256 internal constant TOUCHED = 1 << 253;
    // One byte per compact layout, 0 to 3: the size of the total supply, and of the total supply and rewardRate
    // together. rewardPerTokenStored has the rest of the 207 bits: 54, 65, 78 or 71.
    uint256 internal constant SUPPLY_BITS = 0x5950464c;
    uint256 internal constant SUPPLY_AND_RATE_BITS = 0x998e8188;
    uint256 internal constant MASK_20 = (1 << 20) - 1;
    uint256 internal constant MASK_26 = (1 << 26) - 1;
    uint256 internal constant PAUSED = 1 << 127;
    uint256 internal constant MASK_40 = (1 << 40) - 1;
    uint256 internal constant MASK_72 = (1 << 72) - 1;
    uint256 internal constant MASK_88 = (1 << 88) - 1;
    uint256 internal constant MASK_96 = (1 << 96) - 1;
    uint256 internal constant MASK_117 = (1 << 117) - 1;
    uint256 internal constant MASK_127 = (1 << 127) - 1;
    uint256 internal constant MASK_207 = (1 << 207) - 1;

    uint256 internal immutable deployedAt = block.timestamp;

    function _layout(uint256 pool) internal pure returns (uint256 supplyBits, uint256 supplyAndRateBits) {
        assembly {
            let i := or(28, and(shr(253, pool), 3))
            supplyBits := byte(i, SUPPLY_BITS)
            supplyAndRateBits := byte(i, SUPPLY_AND_RATE_BITS)
        }
    }

    /// Bit 254 means something else in the compact form
    function _entered() internal view returns (bool) {
        return _pool & (COMPACT | ENTERED) == ENTERED;
    }

    function totalSupply() public view returns (uint256) {
        uint256 pool = _pool;
        if (pool & COMPACT == 0) return pool & MASK_96;
        (uint256 supplyBits, ) = _layout(pool);
        return pool & ((1 << supplyBits) - 1);
    }

    function periodFinish() public view returns (uint256) {
        return _terms >> 128;
    }

    function rewardRate() public view returns (uint256) {
        return _terms & MASK_127;
    }

    function lastUpdateTime() public view returns (uint256) {
        uint256 pool = _pool;
        uint256 finish = periodFinish();
        if (pool & COMPACT != 0) return finish - ((pool >> 207) & MASK_20);
        uint256 updated = (pool >> 96) & MASK_40;
        return updated < finish ? updated : finish;
    }

    function rewardPerTokenStored() public view returns (uint256 stored) {
        uint256 pool = _pool;
        if (pool & COMPACT != 0) {
            (, uint256 supplyAndRateBits) = _layout(pool);
            return (pool & MASK_207) >> supplyAndRateBits;
        }
        stored = (pool >> 136) & MASK_117;
        if (stored == MASK_117) stored = _wideRewardPerToken;
    }

    /// Writes _pool in its wide form. supply must fit in 96 bits.
    function _storeWide(uint256 supply, uint256 perToken, uint256 updated, uint256 flags) internal {
        if (perToken >= MASK_117) {
            _wideRewardPerToken = perToken;
            perToken = MASK_117;
        }
        _pool = flags | (perToken << 136) | (updated << 96) | supply;
    }

    /// Turns a wide _pool into a compact one, if it fits. Not to be used while entered.
    function _compact() internal {
        uint256 terms = _terms;
        uint256 finish = terms >> 128;
        if (terms & PAUSED != 0 || finish < deployedAt || finish - deployedAt > MASK_26) return;
        uint256 left = finish - lastUpdateTime();
        if (left > MASK_20) return;

        uint256 supply = totalSupply();
        uint256 perToken = rewardPerTokenStored();
        uint256 rate = terms & MASK_127;
        uint256 order = 0x00010302; // most room for rewardPerTokenStored first
        for (uint256 n = 0; n < 4; n++) {
            uint256 pool = COMPACT | ((order & 3) << 253);
            order >>= 8;
            (uint256 supplyBits, uint256 supplyAndRateBits) = _layout(pool);
            if (
                supply >> supplyBits == 0 && rate >> (supplyAndRateBits - supplyBits) == 0
                    && perToken >> (207 - supplyAndRateBits) == 0
            ) {
                _pool = pool | ((finish - deployedAt) << 227) | (left << 207) | (perToken << supplyAndRateBits)
                    | (rate << supplyBits) | supply;
                return;
            }
        }
    }
}

// https://docs.synthetix.io/contracts/Owned
contract Owned is PackedStorage {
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

    function paused() public view returns (bool) {
        return _terms & PAUSED != 0;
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
        if (_entered()) {
            _pool |= TOUCHED;
            _terms ^= PAUSED;
        } else {
            // The compact form is only for a contract that isn't paused
            if (_pool & COMPACT != 0) _storeWide(totalSupply(), rewardPerTokenStored(), lastUpdateTime(), 0);
            _terms ^= PAUSED;
            _compact();
        }

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    uint256 private constant STAKE = 0;
    uint256 private constant WITHDRAW = 1;
    uint256 private constant CLAIM = 2;
    uint256 private constant EXIT = 3;

    // Staked.selector
    uint256 private constant STAKED_TOPIC =
        0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    // Withdrawn.selector
    uint256 private constant WITHDRAWN_TOPIC =
        0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    // RewardPaid.selector
    uint256 private constant REWARD_PAID_TOPIC =
        0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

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

    function balanceOf(address account) public view returns (uint256) {
        return _user(account) & MASK_96;
    }

    function userRewardPerTokenPaid(address account) public view returns (uint256 paid) {
        paid = _user(account) >> 184;
        if (paid == MASK_72) {
            assembly {
                paid := sload(or(shl(160, 1), shr(96, shl(96, account))))
            }
        }
    }

    function rewards(address account) public view returns (uint256 owed) {
        uint256 user = _user(account);
        owed = (user >> 96) & MASK_88;
        if (user >> 184 == MASK_72) {
            assembly {
                owed := sload(or(shl(161, 1), shr(96, shl(96, account))))
            }
        }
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
        return
            (balanceOf(account) * (rewardPerToken() - userRewardPerTokenPaid(account))) / 1e18 + rewards(account);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each action below is the common case, written out in full so that it reads and writes as little as possible.
    // Whenever a check fails or a value needs a wide slot, nothing has been written yet and _act does the work instead.

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        (uint256 room, uint256 perToken, uint256 next, uint256 entered) = _accrue();
        uint256 sent = 2; // 0 or 1: the token call was made, and its outcome has to be looked at
        assembly {
            let user := sload(not(caller()))
            let bal := and(user, MASK_96)
            let owed := add(
                and(shr(96, user), MASK_88),
                div(mul(bal, sub(perToken, shr(184, user))), 1000000000000000000)
            )
            if iszero(or(
                or(
                    or(iszero(next), gt(shr(184, user), perToken)),
                    or(shr(72, add(perToken, 1)), shr(88, owed))
                ),
                or(iszero(amount), gt(amount, room))
            )) {
                next := add(next, amount)
                entered := add(entered, amount)
                sstore(not(caller()), or(or(shl(184, perToken), shl(96, owed)), add(bal, amount)))
                sstore(0, entered)
                mstore(0, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                sent := call(gas(), token, 0, 0x1c, 0x64, 0, 0x20)
                let good := and(and(eq(mload(0), 1), gt(returndatasize(), 31)), sent)
                if iszero(returndatasize()) { good := and(sent, iszero(iszero(extcodesize(token)))) }
                if good {
                    let pool := sload(0)
                    if sub(pool, entered) { next := and(pool, not(or(ENTERED, TOUCHED))) }
                    sstore(0, next)
                    mstore(0, amount)
                    log2(0, 0x20, STAKED_TOPIC, caller())
                    stop()
                }
                // Give Solidity its memory back
                mstore(0x40, 0x80)
                mstore(0x60, 0)
            }
        }
        if (sent != 2) _refuseTransfer(token, sent != 0);
        _act(STAKE, amount);
    }

    function withdraw(uint256 amount) public {
        address token = address(stakingToken);
        (, uint256 perToken, uint256 next, uint256 entered) = _accrue();
        uint256 sent = 2; // 0 or 1: the token call was made, and its outcome has to be looked at
        assembly {
            let user := sload(not(caller()))
            let bal := and(user, MASK_96)
            let owed := add(
                and(shr(96, user), MASK_88),
                div(mul(bal, sub(perToken, shr(184, user))), 1000000000000000000)
            )
            if iszero(or(
                or(
                    or(iszero(next), gt(shr(184, user), perToken)),
                    or(shr(72, add(perToken, 1)), shr(88, owed))
                ),
                or(iszero(amount), gt(amount, bal))
            )) {
                next := sub(next, amount)
                entered := sub(entered, amount)
                sstore(not(caller()), or(or(shl(184, perToken), shl(96, owed)), sub(bal, amount)))
                sstore(0, entered)
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                sent := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                let good := and(and(eq(mload(0), 1), gt(returndatasize(), 31)), sent)
                if iszero(returndatasize()) { good := and(sent, iszero(iszero(extcodesize(token)))) }
                if good {
                    let pool := sload(0)
                    if sub(pool, entered) { next := and(pool, not(or(ENTERED, TOUCHED))) }
                    sstore(0, next)
                    mstore(0, amount)
                    log2(0, 0x20, WITHDRAWN_TOPIC, caller())
                    stop()
                }
                // Give Solidity its memory back
                mstore(0x40, 0x80)
                mstore(0x60, 0)
            }
        }
        if (sent != 2) _refuseTransfer(token, sent != 0);
        _act(WITHDRAW, amount);
    }

    function getReward() public {
        address token = address(rewardsToken);
        (, uint256 perToken, uint256 next, uint256 entered) = _accrue();
        uint256 sent = 2; // 0 or 1: the token call was made, and its outcome has to be looked at
        assembly {
            let user := sload(not(caller()))
            let bal := and(user, MASK_96)
            let owed := add(
                and(shr(96, user), MASK_88),
                div(mul(bal, sub(perToken, shr(184, user))), 1000000000000000000)
            )
            if iszero(or(
                or(iszero(next), gt(shr(184, user), perToken)),
                or(shr(72, add(perToken, 1)), shr(88, owed))
            )) {
                sstore(not(caller()), or(shl(184, perToken), bal))
                if iszero(owed) {
                    sstore(0, next)
                    stop()
                }
                sstore(0, entered)
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, owed)
                sent := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                let good := and(and(eq(mload(0), 1), gt(returndatasize(), 31)), sent)
                if iszero(returndatasize()) { good := and(sent, iszero(iszero(extcodesize(token)))) }
                if good {
                    let pool := sload(0)
                    if sub(pool, entered) { next := and(pool, not(or(ENTERED, TOUCHED))) }
                    sstore(0, next)
                    mstore(0, owed)
                    log2(0, 0x20, REWARD_PAID_TOPIC, caller())
                    stop()
                }
                // Give Solidity its memory back
                mstore(0x40, 0x80)
                mstore(0x60, 0)
            }
        }
        if (sent != 2) _refuseTransfer(token, sent != 0);
        _act(CLAIM, 0);
    }

    function exit() external {
        address token = address(stakingToken);
        address reward = address(rewardsToken);
        (, uint256 perToken, uint256 next, uint256 entered) = _accrue();
        uint256 sent = 2; // 0 or 1: the token call was made, and its outcome has to be looked at
        assembly {
            let user := sload(not(caller()))
            let bal := and(user, MASK_96)
            let owed := add(
                and(shr(96, user), MASK_88),
                div(mul(bal, sub(perToken, shr(184, user))), 1000000000000000000)
            )
            if iszero(or(
                or(
                    or(iszero(next), gt(shr(184, user), perToken)),
                    or(shr(72, add(perToken, 1)), shr(88, owed))
                ),
                iszero(bal)
            )) {
                next := sub(next, bal)
                entered := sub(entered, bal)
                sstore(not(caller()), or(shl(184, perToken), shl(96, owed)))
                sstore(0, entered)
                mstore(0, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, bal)
                sent := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                let good := and(and(eq(mload(0), 1), gt(returndatasize(), 31)), sent)
                if iszero(returndatasize()) { good := and(sent, iszero(iszero(extcodesize(token)))) }
                if good {
                    mstore(0, bal)
                    log2(0, 0x20, WITHDRAWN_TOPIC, caller())
                    if iszero(owed) {
                        let pool := sload(0)
                        if sub(pool, entered) { next := and(pool, not(or(ENTERED, TOUCHED))) }
                        sstore(0, next)
                        stop()
                    }
                    sstore(not(caller()), shl(184, perToken))
                    token := reward
                    mstore(0, 0xa9059cbb) // transfer(address,uint256)
                    mstore(0x20, caller())
                    mstore(0x40, owed)
                    sent := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                    good := and(and(eq(mload(0), 1), gt(returndatasize(), 31)), sent)
                    if iszero(returndatasize()) { good := and(sent, iszero(iszero(extcodesize(token)))) }
                    if good {
                        let pool := sload(0)
                        if sub(pool, entered) { next := and(pool, not(or(ENTERED, TOUCHED))) }
                        sstore(0, next)
                        mstore(0, owed)
                        log2(0, 0x20, REWARD_PAID_TOPIC, caller())
                        stop()
                    }
                }
                // Give Solidity its memory back
                mstore(0x40, 0x80)
                mstore(0x60, 0)
            }
        }
        if (sent != 2) _refuseTransfer(token, sent != 0);
        _act(EXIT, 0);
    }

    /// Reads the pool and brings it up to the block time, without writing it.
    /// room: how much the total supply may grow; 0 if paused.
    /// next: the word to store in the end; 0 if the pool is entered or outgrows its form, and then only _act will do.
    /// entered: the word to store for the length of a token call.
    /// Both words hold the old total supply, and a change of it can simply be added or subtracted.
    function _accrue() private view returns (uint256 room, uint256 perToken, uint256 next, uint256 entered) {
        uint256 start = deployedAt;
        assembly {
            let pool := sload(0)
            switch lt(pool, COMPACT)
            case 0 {
                let perTokenAt := or(28, and(shr(253, pool), 3))
                let supplyBits := byte(perTokenAt, SUPPLY_BITS)
                perTokenAt := byte(perTokenAt, SUPPLY_AND_RATE_BITS)
                room := sub(shl(supplyBits, 1), 1)
                let supply := and(pool, room)
                room := sub(room, supply)
                // Time left at the last update, less time left now
                let elapsed := sub(add(start, and(shr(227, pool), MASK_26)), timestamp())
                elapsed := sub(and(shr(207, pool), MASK_20), mul(sgt(elapsed, 0), elapsed))
                // Below 2^144, so it can't overflow. Dividing by a zero supply gives 0.
                let added := div(
                    mul(mul(elapsed, shr(supplyBits, and(pool, sub(shl(perTokenAt, 1), 1)))), 1000000000000000000),
                    supply
                )
                next := add(sub(pool, shl(207, elapsed)), shl(perTokenAt, added))
                // The field again, above the 49 bits that are cut off
                perToken := shr(add(49, perTokenAt), shl(49, next))
                entered := or(or(or(ENTERED, shl(136, perToken)), shl(96, timestamp())), supply)
                // If the sum doesn't fit in the field, what is left there is less than what was added
                next := mul(next, iszero(lt(perToken, added)))
            }
            default {
                if iszero(and(pool, ENTERED)) {
                    let terms := sload(1)
                    let finish := shr(128, terms)
                    let supply := and(pool, MASK_96)
                    room := mul(sub(MASK_96, supply), iszero(and(terms, PAUSED)))
                    // From the last update, or the end of the period if that was sooner, to the same for now
                    let updated := and(shr(96, pool), MASK_40)
                    updated := xor(updated, mul(xor(updated, finish), lt(finish, updated)))
                    let elapsed := timestamp()
                    elapsed := sub(xor(elapsed, mul(xor(elapsed, finish), lt(finish, elapsed))), updated)
                    // Below 2^227, so it can't overflow. Dividing by a zero supply gives 0.
                    perToken := add(
                        shr(136, pool),
                        div(mul(mul(elapsed, and(terms, MASK_127)), 1000000000000000000), supply)
                    )
                    if lt(perToken, MASK_117) {
                        next := or(or(shl(136, perToken), shl(96, timestamp())), supply)
                        entered := or(ENTERED, next)
                    }
                }
            }
        }
    }

    /// Any action in any state: the checks in their original order, and values of any size.
    function _act(uint256 action, uint256 amount) private {
        require(!_entered(), "ReentrancyGuard: reentrant call");
        if (action == STAKE) require(!paused(), "This action cannot be performed while the contract is paused");

        uint256 perToken = rewardPerToken();
        uint256 owed = earned(msg.sender);
        uint256 supply = totalSupply();
        uint256 bal = balanceOf(msg.sender);

        if (action == STAKE) {
            require(amount > 0, "Cannot stake 0");
            supply = supply + amount;
            bal = bal + amount;
            if (supply > MASK_96) {
                // More than can be recorded. Always refused, with the token's refusal first if it has one.
                _storeWide(totalSupply(), perToken, block.timestamp, ENTERED);
                stakingToken.safeTransferFrom(msg.sender, address(this), amount);
                _panicOverflow();
            }
        } else if (action != CLAIM) {
            if (action == EXIT) amount = bal;
            require(amount > 0, "Cannot withdraw 0");
            supply = supply - amount;
            bal = bal - amount;
        }

        _storeWide(supply, perToken, block.timestamp, ENTERED);
        _storeUser(msg.sender, bal, owed, perToken);

        if (action == STAKE) {
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            emit Staked(msg.sender, amount);
        } else if (action != CLAIM) {
            stakingToken.safeTransfer(msg.sender, amount);
            emit Withdrawn(msg.sender, amount);
        }

        if (action >= CLAIM && owed > 0) {
            _storeUser(msg.sender, bal, 0, perToken);
            rewardsToken.safeTransfer(msg.sender, owed);
            emit RewardPaid(msg.sender, owed);
        }
        _pool &= ~(ENTERED | TOUCHED);
        _compact();
    }

    function _user(address account) private view returns (uint256 user) {
        assembly {
            user := sload(not(shr(96, shl(96, account))))
        }
    }

    /// bal must fit in 96 bits
    function _storeUser(address account, uint256 bal, uint256 owed, uint256 paid) private {
        if (paid >= MASK_72 || owed > MASK_88) {
            assembly {
                sstore(or(shl(160, 1), account), paid)
                sstore(or(shl(161, 1), account), owed)
            }
            paid = MASK_72;
            owed = 0;
        }
        uint256 user = (paid << 184) | (owed << 96) | bal;
        assembly {
            sstore(not(account), user)
        }
    }

    /// Reverts as SafeERC20 does for the token call just made, which is known not to have succeeded.
    function _refuseTransfer(address token, bool success) private view {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        uint256 result;
        assembly {
            // As abi.decode: too short, or not a bool
            if lt(returndatasize(), 0x20) { revert(0, 0) }
            returndatacopy(0, 0, 0x20)
            result := mload(0)
            if gt(result, 1) { revert(0, 0) }
        }
        require(result != 0, "SafeERC20: ERC20 operation did not succeed");
        revert(); // unreachable
    }

    function _panicOverflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        bool entered = _entered();
        _storeWide(totalSupply(), rewardPerToken(), block.timestamp, entered ? ENTERED | TOUCHED : 0);

        uint256 duration = rewardsDuration;
        uint256 finish = periodFinish();
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rewardRate();
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > MASK_127 || finish > type(uint128).max) _panicOverflow();
        _terms = (finish << 128) | (_terms & PAUSED) | rate;
        if (!entered) _compact();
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
