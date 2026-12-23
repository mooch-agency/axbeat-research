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

// OpenZeppelin SafeERC20 (MIT) checks and messages, without the memory overhead
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        requireContract(token);
        bool success;
        uint256 size;
        uint256 word;
        // transfer(to, value), built past the free memory pointer without allocating
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, shl(224, 0xa9059cbb))
            mstore(add(p, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p, 36), value)
            success := call(gas(), token, 0, p, 68, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        checkReturn(success, size, word);
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        requireContract(token);
        bool success;
        uint256 size;
        uint256 word;
        // transferFrom(from, to, value)
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, shl(224, 0x23b872dd))
            mstore(add(p, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p, 68), value)
            success := call(gas(), token, 0, p, 100, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        checkReturn(success, size, word);
    }

    function requireContract(IERC20 token) private view {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
    }

    function checkReturn(bool success, uint256 size, uint256 word) private pure {
        require(success, "SafeERC20: low-level call failed");

        if (size > 0) {
            // Return data is optional; anything that is not a bool is refused, as abi.decode does
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// Same refusal as OpenZeppelin ReentrancyGuard (MIT), held in transient storage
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

    // Packed: total supply (bits 0-119) | reward rate (bits 120-247) | paused (bit 248)
    uint256 internal _pool;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    function paused() public view returns (bool) {
        return _pool >> 248 != 0;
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
        _pool ^= 1 << 248;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);
}

contract StakingRewards is RewardsDistributionRecipient, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant MAX_SUPPLY = type(uint120).max;
    uint256 private constant MAX_PERIOD_REWARD = type(uint104).max;
    uint256 private constant RATE_SHIFT = 120;
    uint256 private constant LAST_SHIFT = 176;
    uint256 private constant FINISH_SHIFT = 216;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // Packed: reward per token (bits 0-175) | last update time (bits 176-215) | period finish (bits 216-255)
    uint256 private _clock;

    struct Account {
        uint256 packed; // balance (low 128 bits) | rewards (high 128 bits)
        uint256 paid; // reward per token already counted
    }

    mapping(address => Account) private _accounts;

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
        return _pool & MAX_SUPPLY;
    }

    function balanceOf(address account) external view returns (uint256) {
        return uint128(_accounts[account].packed);
    }

    function rewards(address account) external view returns (uint256) {
        return _accounts[account].packed >> 128;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _accounts[account].paid;
    }

    function periodFinish() public view returns (uint256) {
        return _clock >> FINISH_SHIFT;
    }

    function rewardRate() public view returns (uint256) {
        return uint128(_pool >> RATE_SHIFT);
    }

    function lastUpdateTime() external view returns (uint256) {
        return uint40(_clock >> LAST_SHIFT);
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return uint176(_clock);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        (perToken,) = _rewardPerToken(_clock, _pool);
    }

    function earned(address account) public view returns (uint256) {
        Account storage a = _accounts[account];
        uint256 packed = a.packed;
        return (uint128(packed) * (rewardPerToken() - a.paid)) / 1e18 + (packed >> 128);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 pool = _pool;
        require(pool >> 248 == 0, "This action cannot be performed while the contract is paused");
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward) = _updateAccount(a, pool);
        require(amount > 0, "Cannot stake 0");
        unchecked {
            // balance <= total supply <= MAX_SUPPLY, so this one check covers both
            if (amount > MAX_SUPPLY - (pool & MAX_SUPPLY)) _refuseStake(pool & MAX_SUPPLY, amount);
            _pool = pool + amount;
            a.packed = (balance + amount) | (reward << 128);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        uint256 pool = _pool;
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward) = _updateAccount(a, pool);
        require(amount > 0, "Cannot withdraw 0");
        _withdraw(a, pool, balance, reward, amount);
        _leave();
    }

    function getReward() public {
        _enter();
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward) = _updateAccount(a, _pool);
        _payReward(a, balance, reward);
        _leave();
    }

    function exit() external {
        _enter();
        uint256 pool = _pool;
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward) = _updateAccount(a, pool);
        require(balance > 0, "Cannot withdraw 0");
        _withdraw(a, pool, balance, reward, balance);
        // Read again after the external call. Reward per token cannot move within a block.
        uint256 packed = a.packed;
        _payReward(a, uint128(packed), packed >> 128);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 clock = _updateClock(_pool);
        uint256 finish = clock >> FINISH_SHIFT;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rewardRate();
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        // Also refuse anything too large for the packed storage.
        require(rate <= MAX_PERIOD_REWARD / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (finish > type(uint40).max) _overflow();

        _pool = (_pool & ~(uint256(type(uint128).max) << RATE_SHIFT)) | (rate << RATE_SHIFT);
        _clock = uint176(clock) | (block.timestamp << LAST_SHIFT) | (finish << FINISH_SHIFT);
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

    /// Reward per token now, and the time it is measured at
    function _rewardPerToken(uint256 clock, uint256 pool) private view returns (uint256 perToken, uint256 time) {
        unchecked {
            time = clock >> FINISH_SHIFT;
            if (block.timestamp < time) time = block.timestamp;
            perToken = uint176(clock);
            uint256 supply = pool & MAX_SUPPLY;
            if (supply != 0) {
                // at most 2^40 * 2^128 * 2^60, so it cannot overflow
                perToken += ((time - uint40(clock >> LAST_SHIFT)) * uint128(pool >> RATE_SHIFT) * 1e18) / supply;
            }
        }
    }

    function _updateClock(uint256 pool) private returns (uint256 clock) {
        clock = _clock;
        (uint256 perToken, uint256 time) = _rewardPerToken(clock, pool);
        if (perToken > type(uint176).max) _overflow();
        clock = perToken | (time << LAST_SHIFT) | ((clock >> FINISH_SHIFT) << FINISH_SHIFT);
        _clock = clock;
    }

    /// Brings the account up to date. The caller stores the returned balance and rewards if they change.
    function _updateAccount(Account storage a, uint256 pool) private returns (uint256 balance, uint256 reward) {
        uint256 perToken = uint176(_updateClock(pool));
        uint256 packed = a.packed;
        balance = uint128(packed);
        reward = packed >> 128;
        uint256 gained = (balance * (perToken - a.paid)) / 1e18;
        a.paid = perToken;
        if (gained != 0) {
            reward += gained;
            if (reward > type(uint128).max) _overflow();
        }
    }

    function _withdraw(Account storage a, uint256 pool, uint256 balance, uint256 reward, uint256 amount) private {
        // balance <= total supply, so this one check covers both
        if (amount > balance) _overflow();
        unchecked {
            _pool = pool - amount;
            a.packed = (balance - amount) | (reward << 128);
        }
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(Account storage a, uint256 balance, uint256 reward) private {
        if (reward > 0) {
            a.packed = balance;
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /// Too large to store: fail as the original would where it can, and refuse in any case
    function _refuseStake(uint256 supply, uint256 amount) private {
        if (amount <= type(uint256).max - supply) {
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        }
        _overflow();
    }

    /// The same revert as Solidity's checked arithmetic
    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 36)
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
