// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Storage is packed and the hot paths are hand-optimised for gas; see the layout notes in StakingRewards.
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

    // [0,128) rewardRate | bit 128 paused | [216,256) periodFinish
    // Lives here so that stake() reads the pause flag and the reward schedule with one SLOAD.
    uint256 internal _schedule;
    uint256 internal constant PAUSED = 1 << 128;

    function paused() public view returns (bool) {
        return _schedule & PAUSED != 0;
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
        _schedule ^= PAUSED;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);

    modifier notPaused {
        require(!paused(), "This action cannot be performed while the contract is paused");
        _;
    }
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // [0,96) total supply | [96,136) lastUpdateTime | [136,254) rewardPerTokenStored | bit 254 WIDE | bit 255 LOCKED
    // WIDE: rewardPerTokenStored needs more than 118 bits and is held in _wideRewardPerToken instead.
    // LOCKED: the re-entry guard. It shares this slot because every guarded function writes it anyway.
    uint256 private _global;
    uint256 private _wideRewardPerToken;

    // Per account, at slot ~account (no other slot has its top 96 bits all set):
    // [0,96) balance | [96,171) userRewardPerTokenPaid | [171,255) rewards | bit 255 USER_WIDE
    // USER_WIDE: a value does not fit, so [96,255) is rewards and userRewardPerTokenPaid is at slot 2**255 | account.

    uint256 private constant LOCKED = 1 << 255;
    uint256 private constant WIDE = 1 << 254;
    uint256 private constant USER_WIDE = 1 << 255;
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M75 = (1 << 75) - 1;
    uint256 private constant M84 = (1 << 84) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M118 = (1 << 118) - 1; // the most _global can hold; fast paths stop at M75
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M159 = (1 << 159) - 1;

    // keccak256 of the event signatures
    uint256 private constant STAKED_TOPIC = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    uint256 private constant WITHDRAWN_TOPIC = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    uint256 private constant REWARD_PAID_TOPIC = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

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
        return _global & M96;
    }

    function balanceOf(address account) public view returns (uint256) {
        return _user(account) & M96;
    }

    function periodFinish() public view returns (uint256) {
        return _schedule >> 216;
    }

    function rewardRate() public view returns (uint256) {
        return _schedule & M128;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_global >> 96) & M40;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        uint256 g = _global;
        return g & WIDE == 0 ? (g >> 136) & M118 : _wideRewardPerToken;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        return _paid(_accountArg());
    }

    function rewards(address) external view returns (uint256) {
        return _rewards(_accountArg());
    }

    /// The getters above keep the unnamed parameter of the public mappings they replace.
    function _accountArg() private pure returns (address account) {
        assembly {
            account := calldataload(4)
        }
    }

    function _paid(address account) private view returns (uint256 paid) {
        uint256 u = _user(account);
        if (u & USER_WIDE == 0) return (u >> 96) & M75;
        assembly {
            paid := sload(or(USER_WIDE, account))
        }
    }

    function _rewards(address account) private view returns (uint256) {
        uint256 u = _user(account);
        return u & USER_WIDE == 0 ? u >> 171 : (u >> 96) & M159;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish() ? block.timestamp : periodFinish();
    }

    function rewardPerToken() public view returns (uint256) {
        if (totalSupply() == 0) {
            return rewardPerTokenStored();
        }
        return
            rewardPerTokenStored() + (((lastTimeRewardApplicable() - lastUpdateTime()) * rewardRate() * 1e18) / totalSupply());
    }

    function earned(address account) public view returns (uint256) {
        return (balanceOf(account) * (rewardPerToken() - _paid(account))) / 1e18 + _rewards(account);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each function below handles the usual case itself, behind a single check. Anything else (re-entry, pause,
    // bad amounts, values too wide for the packed slots) goes to the plain version in "UNCOMMON CASES", which
    // starts again from untouched storage and makes the checks in their original order.

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        uint256 failed; // 1: token call reverted, 2: token call returned something other than true
        assembly {
            let g := sload(_global.slot)
            let s := sload(_schedule.slot)
            // t = lastTimeRewardApplicable()
            let t := shr(216, s)
            if lt(timestamp(), t) { t := timestamp() }
            // A zero total supply makes div() return 0, which is what rewardPerToken() wants.
            // LOCKED and WIDE are left in on purpose: they make rpt far too big, hence rare.
            let rpt := add(
                shr(136, g),
                div(mul(mul(sub(t, and(shr(96, g), M40)), and(s, M128)), 1000000000000000000), and(g, M96))
            )
            let u := sload(not(caller()))
            // Likewise USER_WIDE makes reward too big.
            let reward := add(
                shr(171, u),
                div(mul(and(u, M96), sub(rpt, and(shr(96, u), M75))), 1000000000000000000)
            )
            let total := add(and(g, M96), amount)
            // rare: re-entry, paused, zero, too large, or a value outgrows its packed field
            if iszero(or(
                or(shr(75, rpt), shr(84, reward)),
                or(or(and(s, PAUSED), iszero(amount)), shr(96, or(amount, total)))
            )) {
                let ng := or(total, or(shl(96, t), shl(136, rpt)))
                sstore(_global.slot, or(ng, LOCKED))
                sstore(not(caller()), or(add(and(u, M96), amount), or(shl(96, rpt), shl(171, reward))))
                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                let ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                if iszero(and(ok, and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)))) {
                    // Returning nothing is fine, if there is a contract there. Anything else is a failure.
                    if or(iszero(ok), or(returndatasize(), iszero(extcodesize(token)))) { failed := add(ok, 1) }
                }
                if iszero(failed) {
                    // Unlock. While locked, only notifyRewardAmount can touch _global, and in this same block it can
                    // only move lastUpdateTime to now, so a re-read is needed only if we stored something else.
                    if xor(t, timestamp()) { ng := and(sload(_global.slot), not(LOCKED)) }
                    sstore(_global.slot, ng)
                    log2(0x60, 0x20, STAKED_TOPIC, caller())
                    stop()
                }
            }
        }
        if (failed != 0) _refuse(token, failed == 2);
        _stakeSlow(amount);
    }

    function withdraw(uint256 amount) public {
        address token = address(stakingToken);
        uint256 failed; // 1: token call reverted, 2: token call returned something other than true
        assembly {
            let g := sload(_global.slot)
            let s := sload(_schedule.slot)
            // t = lastTimeRewardApplicable()
            let t := shr(216, s)
            if lt(timestamp(), t) { t := timestamp() }
            // A zero total supply makes div() return 0, which is what rewardPerToken() wants.
            // LOCKED and WIDE are left in on purpose: they make rpt far too big, hence rare.
            let rpt := add(
                shr(136, g),
                div(mul(mul(sub(t, and(shr(96, g), M40)), and(s, M128)), 1000000000000000000), and(g, M96))
            )
            let u := sload(not(caller()))
            // Likewise USER_WIDE makes reward too big.
            let reward := add(
                shr(171, u),
                div(mul(and(u, M96), sub(rpt, and(shr(96, u), M75))), 1000000000000000000)
            )
            // rare: re-entry, zero, more than the balance, or a value outgrows its packed field
            if iszero(or(or(shr(75, rpt), shr(84, reward)), or(iszero(amount), gt(amount, and(u, M96))))) {
                let ng := or(sub(and(g, M96), amount), or(shl(96, t), shl(136, rpt)))
                sstore(_global.slot, or(ng, LOCKED))
                sstore(not(caller()), or(sub(and(u, M96), amount), or(shl(96, rpt), shl(171, reward))))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)))) {
                    // Returning nothing is fine, if there is a contract there. Anything else is a failure.
                    if or(iszero(ok), or(returndatasize(), iszero(extcodesize(token)))) { failed := add(ok, 1) }
                }
                if iszero(failed) {
                    // Unlock. While locked, only notifyRewardAmount can touch _global, and in this same block it can
                    // only move lastUpdateTime to now, so a re-read is needed only if we stored something else.
                    if xor(t, timestamp()) { ng := and(sload(_global.slot), not(LOCKED)) }
                    sstore(_global.slot, ng)
                    log2(0x40, 0x20, WITHDRAWN_TOPIC, caller())
                    stop()
                }
            }
        }
        if (failed != 0) _refuse(token, failed == 2);
        _withdrawSlow(amount);
    }

    function getReward() public {
        address token = address(rewardsToken);
        uint256 failed; // 1: token call reverted, 2: token call returned something other than true
        assembly {
            let g := sload(_global.slot)
            let s := sload(_schedule.slot)
            // t = lastTimeRewardApplicable()
            let t := shr(216, s)
            if lt(timestamp(), t) { t := timestamp() }
            // A zero total supply makes div() return 0, which is what rewardPerToken() wants.
            // LOCKED and WIDE are left in on purpose: they make rpt far too big, hence rare.
            let rpt := add(
                shr(136, g),
                div(mul(mul(sub(t, and(shr(96, g), M40)), and(s, M128)), 1000000000000000000), and(g, M96))
            )
            let u := sload(not(caller()))
            // Likewise USER_WIDE makes reward too big.
            let reward := add(
                shr(171, u),
                div(mul(and(u, M96), sub(rpt, and(shr(96, u), M75))), 1000000000000000000)
            )
            // rare: re-entry, or a value outgrows its packed field
            if iszero(or(shr(75, rpt), shr(84, reward))) {
                let ng := or(and(g, M96), or(shl(96, t), shl(136, rpt)))
                sstore(not(caller()), or(and(u, M96), shl(96, rpt)))
                if iszero(reward) {
                    sstore(_global.slot, ng)
                    stop()
                }
                sstore(_global.slot, or(ng, LOCKED))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)))) {
                    // Returning nothing is fine, if there is a contract there. Anything else is a failure.
                    if or(iszero(ok), or(returndatasize(), iszero(extcodesize(token)))) { failed := add(ok, 1) }
                }
                if iszero(failed) {
                    // Unlock. While locked, only notifyRewardAmount can touch _global, and in this same block it can
                    // only move lastUpdateTime to now, so a re-read is needed only if we stored something else.
                    if xor(t, timestamp()) { ng := and(sload(_global.slot), not(LOCKED)) }
                    sstore(_global.slot, ng)
                    log2(0x40, 0x20, REWARD_PAID_TOPIC, caller())
                    stop()
                }
            }
        }
        if (failed != 0) _refuse(token, failed == 2);
        _getRewardSlow();
    }

    function exit() external {
        address staking = address(stakingToken);
        address rewarding = address(rewardsToken);
        uint256 failed; // 1: token call reverted, 2: token call returned something other than true
        // plus 2 for the second token call
        assembly {
            let g := sload(_global.slot)
            let s := sload(_schedule.slot)
            // t = lastTimeRewardApplicable()
            let t := shr(216, s)
            if lt(timestamp(), t) { t := timestamp() }
            // A zero total supply makes div() return 0, which is what rewardPerToken() wants.
            // LOCKED and WIDE are left in on purpose: they make rpt far too big, hence rare.
            let rpt := add(
                shr(136, g),
                div(mul(mul(sub(t, and(shr(96, g), M40)), and(s, M128)), 1000000000000000000), and(g, M96))
            )
            let u := sload(not(caller()))
            // Likewise USER_WIDE makes reward too big.
            let reward := add(
                shr(171, u),
                div(mul(and(u, M96), sub(rpt, and(shr(96, u), M75))), 1000000000000000000)
            )
            let amount := and(u, M96)
            // rare: re-entry, nothing staked, or a value outgrows its packed field
            if iszero(or(or(shr(75, rpt), shr(84, reward)), iszero(amount))) {
                let ng := or(sub(and(g, M96), amount), or(shl(96, t), shl(136, rpt)))
                sstore(_global.slot, or(ng, LOCKED))
                sstore(not(caller()), or(shl(96, rpt), shl(171, reward)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                let ok := call(gas(), staking, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)))) {
                    // Returning nothing is fine, if there is a contract there. Anything else is a failure.
                    if or(iszero(ok), or(returndatasize(), iszero(extcodesize(staking)))) { failed := add(ok, 1) }
                }
                if iszero(failed) {
                    log2(0x40, 0x20, WITHDRAWN_TOPIC, caller())
                    if reward {
                        sstore(not(caller()), shl(96, rpt))
                        mstore(0x00, 0xa9059cbb) // the recipient is still at 0x20
                        mstore(0x40, reward)
                        ok := call(gas(), rewarding, 0, 0x1c, 0x44, 0x00, 0x20)
                        if iszero(and(ok, and(eq(mload(0x00), 1), gt(returndatasize(), 0x1f)))) {
                            // Returning nothing is fine, if there is a contract there. Anything else is a failure.
                            if or(iszero(ok), or(returndatasize(), iszero(extcodesize(rewarding)))) { failed := add(ok, 3) }
                        }
                        if iszero(failed) {
                            log2(0x40, 0x20, REWARD_PAID_TOPIC, caller())
                        }
                    }
                    if iszero(failed) {
                        // Unlock. While locked, only notifyRewardAmount can touch _global, and in this same block it can
                        // only move lastUpdateTime to now, so a re-read is needed only if we stored something else.
                        if xor(t, timestamp()) { ng := and(sload(_global.slot), not(LOCKED)) }
                        sstore(_global.slot, ng)
                        stop()
                    }
                }
            }
        }
        if (failed > 2) _refuse(rewarding, failed == 4);
        if (failed != 0) _refuse(staking, failed == 2);
        _exitSlow();
    }

    /* ========== UNCOMMON CASES ========== */

    modifier nonReentrant() {
        require(_global & LOCKED == 0, "ReentrancyGuard: reentrant call");
        _global |= LOCKED;
        _;
        _global &= ~LOCKED;
    }

    function _stakeSlow(uint256 amount) private nonReentrant notPaused updateReward(msg.sender) {
        require(amount > 0, "Cannot stake 0");
        uint256 total = totalSupply() + amount;
        if (total > M96) {
            // Too large to record: refuse, but let the token's own refusal come first, as it always did.
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            _overflow();
        }
        _global += amount;
        _setBalance(msg.sender, balanceOf(msg.sender) + amount);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function _withdrawSlow(uint256 amount) private nonReentrant updateReward(msg.sender) {
        require(amount > 0, "Cannot withdraw 0");
        // The total is never below a balance, so this checked subtraction covers both.
        _setBalance(msg.sender, balanceOf(msg.sender) - amount);
        _global -= amount;
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _getRewardSlow() private nonReentrant updateReward(msg.sender) {
        uint256 reward = _rewards(msg.sender);
        if (reward > 0) {
            _setUser(msg.sender, balanceOf(msg.sender), _paid(msg.sender), 0);
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function _exitSlow() private {
        _withdrawSlow(balanceOf(msg.sender));
        _getRewardSlow();
    }

    /// Reverts as SafeERC20 would, for a token call just made that failed.
    function _refuse(address token, bool ok) private view {
        uint256 size;
        uint256 value;
        assembly {
            size := returndatasize()
            value := mload(0x00)
            mstore(0x40, 0x80) // the caller used this memory
        }
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        require(size < 32 || value != 0, "SafeERC20: ERC20 operation did not succeed");
        revert(); // not a bool
    }

    function _overflow() private pure {
        assembly {
            mstore(0x00, shl(224, 0x4e487b71)) // Panic(0x11), as for any arithmetic overflow
            mstore(0x04, 0x11)
            revert(0x00, 0x24)
        }
    }

    function _user(address account) private view returns (uint256 u) {
        assembly {
            u := sload(not(shr(96, shl(96, account))))
        }
    }

    function _setBalance(address account, uint256 balance) private {
        uint256 u = (_user(account) & ~M96) | balance;
        assembly {
            sstore(not(shr(96, shl(96, account))), u)
        }
    }

    function _setUser(address account, uint256 balance, uint256 paid, uint256 reward) private {
        uint256 u;
        if (paid <= M75 && reward <= M84) {
            u = balance | (paid << 96) | (reward << 171);
        } else {
            if (reward > M159) _overflow();
            u = balance | (reward << 96) | USER_WIDE;
            assembly {
                sstore(or(USER_WIDE, shr(96, shl(96, account))), paid)
            }
        }
        assembly {
            sstore(not(shr(96, shl(96, account))), u)
        }
    }

    /// Keeps the total supply and the lock.
    function _setGlobal(uint256 rpt, uint256 time) private {
        uint256 g = (_global & (LOCKED | M96)) | (time << 96);
        if (rpt <= M118) {
            g |= rpt << 136;
        } else {
            g |= WIDE;
            _wideRewardPerToken = rpt;
        }
        _global = g;
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution updateReward(address(0)) {
        uint256 rate;
        uint256 finish = periodFinish();
        if (block.timestamp >= finish) {
            rate = reward / rewardsDuration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rewardRate();
            rate = (reward + leftover) / rewardsDuration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / rewardsDuration, "Provided reward too high");

        finish = block.timestamp + rewardsDuration;
        if (rate > M128 || finish > M40) _overflow();
        _setGlobal(rewardPerTokenStored(), block.timestamp);
        _schedule = (_schedule & PAUSED) | rate | (finish << 216);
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

    /* ========== MODIFIERS ========== */

    modifier updateReward(address account) {
        uint256 rpt = rewardPerToken();
        uint256 reward = earned(account);
        _setGlobal(rpt, lastTimeRewardApplicable());
        if (account != address(0)) {
            _setUser(account, balanceOf(account), rpt, reward);
        }
        _;
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
