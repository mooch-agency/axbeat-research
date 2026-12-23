// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths. Gas-optimised: packed storage, transient re-entry guard.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin SafeERC20 (MIT), in assembly with the same checks and messages
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        callOptionalReturn(token, ptr, 68);
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd))
            mstore(add(ptr, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), value)
        }
        callOptionalReturn(token, ptr, 100);
    }

    // The calldata sits in unallocated memory and is not used after the call.
    function callOptionalReturn(IERC20 token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            success := call(gas(), token, 0, ptr, length, 0, 0)
            size := returndatasize()
            if gt(size, 31) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        // Fast path: a plain `true` from an address above the precompiles can only come from a contract.
        if (success && word == 1 && uint160(address(token)) > 0xffff) return;

        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");

        if (size > 0) {
            // Return data is optional. Anything that is not a boolean is refused, as abi.decode does.
            if (size < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// OpenZeppelin ReentrancyGuard (MIT), kept in transient storage
abstract contract ReentrancyGuard {
    function _enter() internal {
        uint256 entered;
        assembly ("memory-safe") {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly ("memory-safe") {
            tstore(0, 1)
        }
    }

    function _leave() internal {
        assembly ("memory-safe") {
            tstore(0, 0)
        }
    }

    modifier nonReentrant() {
        _enter();
        _;
        _leave();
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

    // Written by every action, so kept in one slot:
    // total staked (96 bits) | last update time (40) | paused (1) | wide flag (1) | reward per token stored (118)
    // If reward per token does not fit, the flag is set and it lives in a full-width slot instead.
    uint256 internal _state;

    uint256 internal constant MAX_TOTAL = type(uint96).max;
    uint256 internal constant MAX_RATE = type(uint80).max;
    uint256 internal constant MAX_TIME = type(uint40).max;
    uint256 internal constant UPDATED_SHIFT = 96;
    uint256 internal constant PAUSED_BIT = 1 << 136;
    uint256 internal constant WIDE_PER_TOKEN_BIT = 1 << 137;
    uint256 internal constant PER_TOKEN_SHIFT = 138;

    function paused() public view returns (bool) {
        return _state & PAUSED_BIT != 0;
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
        _state ^= PAUSED_BIT;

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

contract StakingRewards is RewardsDistributionRecipient, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // Only read by users' actions: reward rate (80 bits) | period finish (40)
    uint256 private _period;
    uint256 private constant FINISH_SHIFT = 80;
    uint256 private _widePerToken;

    // One slot per account: balance (96 bits) | wide flag (1) | rewards (80) | reward per token paid (79)
    // If rewards or paid do not fit, the flag is set and both live in full-width slots instead.
    mapping(address => uint256) private _accounts;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;
    uint256 private constant WIDE_BIT = 1 << 96;
    uint256 private constant REWARDS_SHIFT = 97;
    uint256 private constant PAID_SHIFT = 177;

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
        return _state & MAX_TOTAL;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account] & MAX_TOTAL;
    }

    function periodFinish() public view returns (uint256) {
        return _period >> FINISH_SHIFT;
    }

    function rewardRate() public view returns (uint256) {
        return _period & MAX_RATE;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_state >> UPDATED_SHIFT) & MAX_TIME;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _stored(_state);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (, , uint256 paid) = _load(account);
        return paid;
    }

    function rewards(address account) external view returns (uint256) {
        (, uint256 reward, ) = _load(account);
        return reward;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 perToken, ) = _current(_state);
        return perToken;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(account);
        return _earned(balance, reward, paid, rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 state = _state;
        require(state & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        uint256 perToken;
        (perToken, state) = _update(state);
        require(amount > 0, "Cannot stake 0");
        uint256 slot = _slot(msg.sender);
        (uint256 balance, uint256 reward, uint256 paid) = _read(msg.sender, slot);
        reward = _earned(balance, reward, paid, perToken);
        uint256 total = (state & MAX_TOTAL) + amount;
        _fit(total, MAX_TOTAL);
        unchecked {
            // the total occupies the low bits and still fits; a balance never exceeds the total
            _state = state + amount;
            _store(msg.sender, slot, balance + amount, reward, perToken);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 perToken, uint256 state) = _update(_state);
        require(amount > 0, "Cannot withdraw 0");
        uint256 slot = _slot(msg.sender);
        (uint256 balance, uint256 reward, uint256 paid) = _read(msg.sender, slot);
        reward = _earned(balance, reward, paid, perToken);
        // the balance is at most the total, so this also guards the total
        balance -= amount;
        unchecked {
            _state = state - amount;
        }
        _store(msg.sender, slot, balance, reward, perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (uint256 perToken, uint256 state) = _update(_state);
        _state = state;
        uint256 slot = _slot(msg.sender);
        (uint256 balance, uint256 reward, uint256 paid) = _read(msg.sender, slot);
        reward = _earned(balance, reward, paid, perToken);
        _store(msg.sender, slot, balance, 0, perToken);
        _pay(reward);
    }

    // withdraw(balance) then getReward(), sharing one reward update
    function exit() external {
        _enter();
        (uint256 perToken, uint256 state) = _update(_state);
        uint256 slot = _slot(msg.sender);
        (uint256 amount, uint256 reward, uint256 paid) = _read(msg.sender, slot);
        require(amount > 0, "Cannot withdraw 0");
        reward = _earned(amount, reward, paid, perToken);
        unchecked {
            _state = state - amount;
        }
        // the reward stays recorded while the staking token is called
        _store(msg.sender, slot, 0, reward, perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _store(msg.sender, slot, 0, 0, perToken);
            _pay(reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (, uint256 state) = _update(_state);
        _state = state;
        uint256 duration = rewardsDuration;
        uint256 period = _period;
        uint256 finish = period >> FINISH_SHIFT;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (period & MAX_RATE);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        _fit(rate, MAX_RATE);
        _fit(finish, MAX_TIME);

        // read again: the balance query above is an external call
        _state = (_state & ~(MAX_TIME << UPDATED_SHIFT)) | (block.timestamp << UPDATED_SHIFT);
        _period = rate | (finish << FINISH_SHIFT);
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

    /* ========== INTERNAL ========== */

    // Refuses a value too large for its packed field, as an arithmetic overflow.
    function _fit(uint256 value, uint256 max) private pure {
        if (value > max) _overflow();
    }

    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 36)
        }
    }

    function _stored(uint256 state) private view returns (uint256) {
        if (state & WIDE_PER_TOKEN_BIT == 0) return state >> PER_TOKEN_SHIFT;
        return _widePerToken;
    }

    // Current reward per token, and the time it is measured at.
    function _current(uint256 state) private view returns (uint256 perToken, uint256 applicable) {
        bool overflow;
        assembly ("memory-safe") {
            let period := sload(_period.slot)
            applicable := shr(80, period) // FINISH_SHIFT
            if lt(timestamp(), applicable) { applicable := timestamp() }
            switch and(state, shl(137, 1)) // WIDE_PER_TOKEN_BIT
            case 0 { perToken := shr(138, state) } // PER_TOKEN_SHIFT
            default { perToken := sload(_widePerToken.slot) }
            let total := and(state, 0xffffffffffffffffffffffff)
            if total {
                // time never precedes the last update; 40 + 80 + 60 bits cannot overflow
                let added :=
                    div(
                        mul(
                            mul(sub(applicable, and(shr(96, state), 0xffffffffff)), and(period, 0xffffffffffffffffffff)),
                            1000000000000000000
                        ),
                        total
                    )
                perToken := add(perToken, added)
                overflow := lt(perToken, added)
            }
        }
        if (overflow) _overflow();
    }

    // Returns the current reward per token and the state word recording it, which the caller must save.
    function _update(uint256 state) private returns (uint256 perToken, uint256 newState) {
        uint256 applicable;
        (perToken, applicable) = _current(state);
        newState = (state & (MAX_TOTAL | PAUSED_BIT)) | (applicable << UPDATED_SHIFT);
        if (perToken >> (256 - PER_TOKEN_SHIFT) == 0) {
            newState |= perToken << PER_TOKEN_SHIFT;
        } else {
            newState |= WIDE_PER_TOKEN_BIT;
            _widePerToken = perToken;
        }
    }

    function _slot(address account) private pure returns (uint256 slot) {
        assembly ("memory-safe") {
            mstore(0, and(account, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(32, _accounts.slot)
            slot := keccak256(0, 64)
        }
    }

    function _load(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        return _read(account, _slot(account));
    }

    function _read(address account, uint256 slot) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 packed;
        assembly ("memory-safe") {
            packed := sload(slot)
        }
        balance = packed & MAX_TOTAL;
        if (packed & WIDE_BIT == 0) {
            assembly ("memory-safe") {
                reward := and(shr(97, packed), 0xffffffffffffffffffff) // REWARDS_SHIFT
                paid := shr(177, packed) // PAID_SHIFT
            }
        } else {
            reward = _wideRewards[account];
            paid = _widePaid[account];
        }
    }

    function _store(address account, uint256 slot, uint256 bal, uint256 reward, uint256 paid) private {
        bool fits;
        assembly ("memory-safe") {
            // rewards: 80 bits, paid: 79 bits
            fits := iszero(or(shr(80, reward), shr(79, paid)))
            if fits { sstore(slot, or(bal, or(shl(97, reward), shl(177, paid)))) }
        }
        if (!fits) {
            assembly ("memory-safe") {
                sstore(slot, or(bal, shl(96, 1))) // WIDE_BIT
            }
            _wideRewards[account] = reward;
            _widePaid[account] = paid;
        }
    }

    function _earned(uint256 bal, uint256 reward, uint256 paid, uint256 perToken)
        private
        pure
        returns (uint256 total)
    {
        bool overflow;
        assembly ("memory-safe") {
            let delta := sub(perToken, paid)
            let product := mul(bal, delta)
            total := add(div(product, 1000000000000000000), reward)
            overflow := or(gt(paid, perToken), lt(total, reward))
            if bal { overflow := or(overflow, iszero(eq(div(product, bal), delta))) }
        }
        if (overflow) _overflow();
    }

    // The caller has already cleared the recorded reward.
    function _pay(uint256 reward) private {
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
