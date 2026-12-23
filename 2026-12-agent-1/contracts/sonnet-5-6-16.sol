// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin SafeERC20 (MIT), in assembly. Same checks and messages.
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        _call(address(token), ptr, 68);
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), value)
        }
        _call(address(token), ptr, 100);
    }

    /// `ptr` is unallocated memory holding the calldata; it is used before anything else allocates.
    function _call(address token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            mstore(0, 0)
            success := call(gas(), token, 0, ptr, length, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        // A call to an address without code succeeds with no data (precompiles aside),
        // so the code size only needs reading in those cases.
        if (size == 0 || uint160(token) <= 0xffff) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");

        if (size > 0) {
            // Return data is optional. Malformed data reverts without a message, as abi.decode does.
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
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

contract StakingRewards is RewardsDistributionRecipient {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // Written by every action. From the low bits: totalSupply (96) | lastUpdateTime (32) | rewardPerTokenStored (128)
    // A rewardPerTokenStored of MASK128 or more is marked as MASK128 here and kept in _perTokenWide.
    uint256 private _hot;
    // Read by every action, written rarely. From the low bits: rewardRate (88) | periodFinish (32) | paused (1)
    uint256 private _config;
    uint256 private _perTokenWide;

    uint256 private constant LAST_SHIFT = 96;
    uint256 private constant PER_TOKEN_SHIFT = 128;
    uint256 private constant FINISH_SHIFT = 88;
    uint256 private constant PAUSED_BIT = 1 << 120;
    uint256 private constant MASK32 = type(uint32).max;
    uint256 private constant MASK88 = type(uint88).max;
    uint256 private constant MASK96 = type(uint96).max;
    uint256 private constant MASK128 = type(uint128).max;

    // One word per account, from the low bits: balance (90) | rewards (90) | rewardPerTokenPaid (75) | wide (1)
    // If any of the three does not fit, the word is just the `wide` flag and all three live in _wide.
    struct Account {
        uint256 word;
    }

    struct Wide {
        uint256 balance;
        uint256 reward;
        uint256 paid;
    }

    uint256 private constant WIDE = 1 << 255;
    uint256 private constant MASK90 = (1 << 90) - 1;

    mapping(address => Account) private _accounts;
    mapping(address => Wide) private _wide;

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
        return _hot & MASK96;
    }

    function balanceOf(address account) external view returns (uint256 balance) {
        (balance,,) = _load(account, _accounts[account]);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _load(account, _accounts[account]);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _load(account, _accounts[account]);
    }

    function paused() external view returns (bool) {
        return _config & PAUSED_BIT != 0;
    }

    function periodFinish() public view returns (uint256) {
        return (_config >> FINISH_SHIFT) & MASK32;
    }

    function rewardRate() public view returns (uint256) {
        return _config & MASK88;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_hot >> LAST_SHIFT) & MASK32;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_config);
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _storedPerToken(_hot);
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        (, perToken) = _sync(_config);
    }

    function earned(address account) external view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(account, _accounts[account]);
        return _earned(balance, reward, paid, rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 config = _config;
        require(config & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        (uint256 hot, uint256 perToken) = _sync(config);
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(msg.sender, a);
        reward = _earned(balance, reward, paid, perToken);
        require(amount > 0, "Cannot stake 0");

        uint256 supply = (hot & MASK96) + amount;
        if (supply > MASK96) {
            // Too big to store. Fail as the original would if the tokens cannot be pulled, else refuse.
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            _overflow();
        }
        _saveHot((hot & ~MASK96) | supply, perToken);
        unchecked {
            // balance <= totalSupply, so this cannot overflow
            _store(msg.sender, a, balance + amount, reward, perToken);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 hot, uint256 perToken) = _sync(_config);
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(msg.sender, a);
        reward = _earned(balance, reward, paid, perToken);
        require(amount > 0, "Cannot withdraw 0");

        balance -= amount;
        unchecked {
            // amount <= balance <= totalSupply
            _saveHot(hot - amount, perToken);
        }
        _store(msg.sender, a, balance, reward, perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (uint256 hot, uint256 perToken) = _sync(_config);
        _saveHot(hot, perToken);
        Account storage a = _accounts[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(msg.sender, a);
        reward = _earned(balance, reward, paid, perToken);
        _store(msg.sender, a, balance, 0, perToken);
        _payReward(reward);
    }

    /// withdraw(balance) followed by getReward(), updating the accounting once.
    function exit() external nonReentrant {
        (uint256 hot, uint256 perToken) = _sync(_config);
        Account storage a = _accounts[msg.sender];
        (uint256 amount, uint256 reward, uint256 paid) = _load(msg.sender, a);
        reward = _earned(amount, reward, paid, perToken);
        require(amount > 0, "Cannot withdraw 0");

        unchecked {
            _saveHot(hot - amount, perToken);
        }
        _store(msg.sender, a, 0, reward, perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);

        // Nothing can have changed this account during the transfer: every writer is guarded.
        if (reward > 0) {
            _store(msg.sender, a, 0, 0, perToken);
            _payReward(reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function setPaused(bool _paused) external onlyOwner {
        uint256 config = _config;
        // Ensure we're actually changing the state before we do anything
        if (_paused == (config & PAUSED_BIT != 0)) {
            return;
        }
        _config = config ^ PAUSED_BIT;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 config = _config;
        (uint256 hot, uint256 perToken) = _sync(config);
        // visible to the balance call below, as in the original
        _saveHot(hot, perToken);

        uint256 duration = rewardsDuration;
        uint256 finish = (config >> FINISH_SHIFT) & MASK32;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (config & MASK88);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // Refuse anything that does not fit its field.
        if (rate > MASK88 || finish > MASK32 || block.timestamp > MASK32) _overflow();
        _config = (config & PAUSED_BIT) | rate | (finish << FINISH_SHIFT);
        _hot = (_hot & ~(MASK32 << LAST_SHIFT)) | (block.timestamp << LAST_SHIFT);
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
        uint256 finish = periodFinish();
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== INTERNAL ========== */

    // Re-entry guard in transient storage.
    modifier nonReentrant() {
        _enter();
        _;
        assembly ("memory-safe") {
            tstore(0, 0)
        }
    }

    function _enter() private {
        uint256 entered;
        assembly ("memory-safe") {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly ("memory-safe") {
            tstore(0, 1)
        }
    }

    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 36)
        }
    }

    function _applicable(uint256 config) private view returns (uint256 time) {
        time = (config >> FINISH_SHIFT) & MASK32;
        if (block.timestamp < time) time = block.timestamp;
    }

    function _storedPerToken(uint256 hot) private view returns (uint256 stored) {
        stored = hot >> PER_TOKEN_SHIFT;
        if (stored == MASK128) stored = _perTokenWide;
    }

    /// The accounting brought up to now, without writing it.
    /// `hot` holds totalSupply and the new lastUpdateTime, ready for _saveHot.
    function _sync(uint256 config) private view returns (uint256 hot, uint256 perToken) {
        hot = _hot;
        perToken = _storedPerToken(hot);
        uint256 time = _applicable(config);
        uint256 supply = hot & MASK96;
        if (supply != 0) {
            uint256 increase;
            unchecked {
                // lastUpdateTime was min(now, periodFinish) when written, and neither has fallen since
                uint256 elapsed = time - ((hot >> LAST_SHIFT) & MASK32);
                // 32 bits * 88 bits * 60 bits
                increase = (elapsed * (config & MASK88) * 1e18) / supply;
            }
            perToken += increase;
        }
        hot = supply | (time << LAST_SHIFT);
    }

    function _saveHot(uint256 hot, uint256 perToken) private {
        if (perToken < MASK128) {
            _hot = hot | (perToken << PER_TOKEN_SHIFT);
        } else {
            _hot = hot | (MASK128 << PER_TOKEN_SHIFT);
            _perTokenWide = perToken;
        }
    }

    function _earned(uint256 balance, uint256 reward, uint256 paid, uint256 perToken) private pure returns (uint256) {
        // Nothing staked, nothing new earned.
        if (balance == 0) return reward;
        uint256 gained;
        unchecked {
            // rewardPerToken never falls, so it is at least what was paid
            gained = perToken - paid;
        }
        return (balance * gained) / 1e18 + reward;
    }

    function _load(address account, Account storage a)
        private
        view
        returns (uint256 balance, uint256 reward, uint256 paid)
    {
        uint256 word = a.word;
        if (word < WIDE) {
            return (word & MASK90, (word >> 90) & MASK90, word >> 180);
        }
        Wide storage w = _wide[account];
        return (w.balance, w.reward, w.paid);
    }

    function _store(address account, Account storage a, uint256 balance, uint256 reward, uint256 paid) private {
        if ((balance | reward) >> 90 == 0 && paid >> 75 == 0) {
            a.word = balance | (reward << 90) | (paid << 180);
        } else {
            a.word = WIDE;
            _wide[account] = Wide(balance, reward, paid);
        }
    }

    function _payReward(uint256 reward) private {
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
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
