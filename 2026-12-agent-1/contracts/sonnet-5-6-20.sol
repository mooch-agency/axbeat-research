// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas changes: packed storage, immutable tokens, transient re-entry guard, one-pass account updates, merged exit.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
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

// Pausable and the reward contract (Synthetix), with storage packed for gas.
//
// _global : totalSupply (96) | lastUpdateTime (40) | rewardPerTokenStored (120)
// _period : paused (8 at bit 192) | periodFinish (64) | rewardRate (128)
// _user   : balance (90) | rewards (92) | userRewardPerTokenPaid (74)
// A per-token value too big for its field is stored as all ones, and the full value lives in the side slot.
contract StakingRewards is RewardsDistributionRecipient {
    uint256 private constant MAX_RPT = (1 << 120) - 1;
    uint256 private constant MAX_PAID = (1 << 74) - 1;
    uint256 private constant MAX_REWARD = (1 << 92) - 1;
    uint256 private constant MAX_BALANCE = (1 << 90) - 1;
    uint256 private constant MAX_SUPPLY = (1 << 96) - 1;
    uint256 private constant MAX_TIME = (1 << 40) - 1;
    uint256 private constant PAUSED_BIT = 1 << 192;

    // actions and refusal codes for _update
    uint256 private constant STAKE = 0;
    uint256 private constant WITHDRAW = 1;
    uint256 private constant CLAIM = 2;
    uint256 private constant PAUSED = 1;
    uint256 private constant ZERO = 2;
    uint256 private constant TOO_BIG = 3;

    uint256 private _global;
    uint256 private _period;
    mapping(address => uint256) private _user;
    mapping(address => uint256) private _paidFull;
    uint256 private _rptFull;
    uint256 private transient _entered;

    uint public lastPauseTime;
    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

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

    /* ========== PAUSING ========== */

    function paused() public view returns (bool) {
        return _period & PAUSED_BIT != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused()) {
            return;
        }
        _period ^= PAUSED_BIT;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _global >> 160;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _user[account] >> 166;
    }

    function periodFinish() public view returns (uint256) {
        return uint64(_period >> 128);
    }

    function rewardRate() public view returns (uint256) {
        return uint128(_period);
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_global >> 120) & MAX_TIME;
    }

    function rewardPerTokenStored() external view returns (uint256 value) {
        value = _global & MAX_RPT;
        if (value == MAX_RPT) value = _rptFull;
    }

    function userRewardPerTokenPaid(address account) public view returns (uint256 value) {
        value = _user[account] & MAX_PAID;
        if (value == MAX_PAID) value = _paidFull[account];
    }

    function rewards(address account) public view returns (uint256) {
        return (_user[account] >> 74) & MAX_REWARD;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (, , uint256 rpt) = _current();
        return rpt;
    }

    function earned(address account) public view returns (uint256) {
        (, , uint256 rpt) = _current();
        return ((_user[account] >> 166) * (rpt - userRewardPerTokenPaid(account))) / 1e18 + rewards(account);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        (uint256 code,) = _update(STAKE, amount);
        if (code != 0) {
            require(code != PAUSED, "This action cannot be performed while the contract is paused");
            require(code != ZERO, "Cannot stake 0");
            // Too big to store. Try the transfer first, so a caller who lacks the tokens gets the usual error.
            _call(address(stakingToken), 0x23b872dd, msg.sender, address(this), amount);
            _overflow();
        }
        _call(address(stakingToken), 0x23b872dd, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _entered = 0;
    }

    function withdraw(uint256 amount) external {
        _enter();
        _withdraw(amount);
        _entered = 0;
    }

    function getReward() external {
        _enter();
        (, uint256 reward) = _update(CLAIM, 0);
        _pay(reward);
        _entered = 0;
    }

    /// withdraw(everything) then getReward(), updating the accounts once.
    function exit() external {
        _enter();
        uint256 slot = _userSlot();
        uint256 packed;
        assembly ("memory-safe") {
            packed := sload(slot)
        }
        _withdraw(packed >> 166);
        // A second reward update in the same block changes nothing: no time has passed since the one
        // in _withdraw, and the guard has kept this account as _withdraw left it. So only take the reward.
        assembly ("memory-safe") {
            packed := sload(slot)
        }
        uint256 reward = (packed >> 74) & MAX_REWARD;
        if (reward > 0) {
            assembly ("memory-safe") {
                sstore(slot, and(packed, not(shl(74, MAX_REWARD))))
            }
            _pay(reward);
        }
        _entered = 0;
    }

    function _withdraw(uint256 amount) private {
        (uint256 code,) = _update(WITHDRAW, amount);
        require(code == 0, "Cannot withdraw 0");
        _send(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _pay(uint256 reward) private {
        if (reward > 0) {
            _send(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (uint256 supply, uint256 time, uint256 rpt) = _current();
        _saveGlobal(supply, time, rpt);

        uint256 period = _period;
        uint256 finish = uint64(period >> 128);
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * uint128(period);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > type(uint128).max || finish > type(uint64).max) _overflow();
        _period = (period & PAUSED_BIT) | (finish << 128) | rate;
        _saveGlobal(supply, block.timestamp, rpt);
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
        _send(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = periodFinish();
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== INTERNAL ========== */

    function _enter() private {
        require(_entered == 0, "ReentrancyGuard: reentrant call");
        _entered = 1;
    }

    /// The supply, the last time rewards apply, and the reward per token as of now.
    function _current() private view returns (uint256 supply, uint256 time, uint256 rpt) {
        assembly ("memory-safe") {
            let g := sload(_global.slot)
            let p := sload(_period.slot)
            supply := shr(160, g)
            rpt := and(g, MAX_RPT)
            if eq(rpt, MAX_RPT) { rpt := sload(_rptFull.slot) }
            time := and(shr(128, p), 0xffffffffffffffff)
            if lt(timestamp(), time) { time := timestamp() }
            if supply {
                // under 2^64 * 2^128 * 2^60, so the product cannot wrap
                let gain := mul(mul(sub(time, and(shr(120, g), MAX_TIME)), and(p, 0xffffffffffffffffffffffffffffffff)), 1000000000000000000)
                rpt := add(rpt, div(gain, supply))
            }
        }
    }

    function _userSlot() private view returns (uint256 slot) {
        assembly ("memory-safe") {
            mstore(0, caller())
            mstore(32, _user.slot)
            slot := keccak256(0, 64)
        }
    }

    /// Brings the rewards up to date and applies one action for the caller, reading and writing each slot once.
    /// Writes nothing when `code` is not zero. `reward` is what the caller has earned.
    function _update(uint256 action, uint256 amount) private returns (uint256 code, uint256 reward) {
        assembly ("memory-safe") {
            function panic() {
                mstore(0, shl(224, 0x4e487b71))
                mstore(4, 0x11)
                revert(0, 0x24)
            }
            let g := sload(_global.slot)
            let p := sload(_period.slot)
            if iszero(action) { if shr(192, p) { code := PAUSED } }
            if iszero(code) {
                let supply := shr(160, g)
                let rpt := and(g, MAX_RPT)
                if eq(rpt, MAX_RPT) { rpt := sload(_rptFull.slot) }
                let time := and(shr(128, p), 0xffffffffffffffff)
                if lt(timestamp(), time) { time := timestamp() }
                if supply {
                    // under 2^64 * 2^128 * 2^60, so the product cannot wrap
                    rpt := add(rpt, div(mul(mul(sub(time, and(shr(120, g), MAX_TIME)), and(p, 0xffffffffffffffffffffffffffffffff)), 1000000000000000000), supply))
                }
                mstore(0, caller())
                mstore(32, _user.slot)
                let slot := keccak256(0, 64)
                let bal := sload(slot)
                reward := and(shr(74, bal), MAX_REWARD)
                {
                    let paid := and(bal, MAX_PAID)
                    if eq(paid, MAX_PAID) {
                        mstore(32, _paidFull.slot)
                        paid := sload(keccak256(0, 64))
                    }
                    bal := shr(166, bal)
                    if bal {
                        if gt(paid, rpt) { panic() }
                        paid := sub(rpt, paid)
                        if gt(paid, div(not(0), bal)) { panic() }
                        reward := add(reward, div(mul(bal, paid), 1000000000000000000))
                    }
                }
                let kept := reward
                switch action
                case 0 {
                    if iszero(amount) { code := ZERO }
                    supply := add(supply, amount)
                    if lt(supply, amount) { panic() }
                    bal := add(bal, amount)
                    if or(gt(bal, MAX_BALANCE), gt(supply, MAX_SUPPLY)) { code := TOO_BIG }
                }
                case 1 {
                    switch amount
                    case 0 { code := ZERO }
                    default {
                        if or(gt(amount, supply), gt(amount, bal)) { panic() }
                        supply := sub(supply, amount)
                        bal := sub(bal, amount)
                    }
                }
                default { kept := 0 }
                if iszero(code) {
                    if gt(kept, MAX_REWARD) { panic() }
                    let paid := rpt
                    if iszero(lt(paid, MAX_PAID)) {
                        mstore(32, _paidFull.slot)
                        sstore(keccak256(0, 64), rpt)
                        paid := MAX_PAID
                    }
                    sstore(slot, or(or(shl(166, bal), shl(74, kept)), paid))
                    if iszero(lt(rpt, MAX_RPT)) {
                        sstore(_rptFull.slot, rpt)
                        rpt := MAX_RPT
                    }
                    sstore(_global.slot, or(or(shl(160, supply), shl(120, time)), rpt))
                }
            }
        }
    }

    function _saveGlobal(uint256 supply, uint256 time, uint256 rpt) private {
        if (rpt >= MAX_RPT) {
            _rptFull = rpt;
            rpt = MAX_RPT;
        }
        assembly ("memory-safe") {
            sstore(_global.slot, or(or(shl(160, supply), shl(120, time)), rpt))
        }
    }

    /// The same panic that checked arithmetic raises.
    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // OpenZeppelin SafeERC20 behaviour (MIT), written out to save gas.
    function _send(address token, address to, uint256 value) private {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        _finish(token, ptr, 68);
    }

    function _call(address token, uint256 selector, address from, address to, uint256 value) private {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, selector))
            mstore(add(ptr, 4), from)
            mstore(add(ptr, 36), to)
            mstore(add(ptr, 68), value)
        }
        _finish(token, ptr, 100);
    }

    /// Sends the calldata at `ptr` (scratch space past the free pointer) and checks the answer.
    function _finish(address token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            mstore(0, 0)
            success := call(gas(), token, 0, ptr, length, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        // the usual answer: the call worked and returned true
        if (success && size >= 32 && word == 1) return;
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size > 0) {
            // abi.decode(returndata, (bool)) reverts with no data on anything but a full 0 or 1
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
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
