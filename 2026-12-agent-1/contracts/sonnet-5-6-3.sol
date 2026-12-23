// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths. Gas-optimised: packed storage, transient re-entry guard, immutable tokens.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// Storage packing (values that do not fit their field are either moved to a full-width slot or refused):
//   _pool          : totalSupply (96) | lastUpdateTime (40) << 96 | rewardPerTokenStored (120) << 136
//   _period        : periodFinish (120) | rewardRate (128) << 120 | paused (1) << 248
//   _accounts[user]: balance (96) | rewards (80) << 96 | userRewardPerTokenPaid (80) << 176
// An all-ones rewardPerTokenStored field means the value is in _bigRewardPerToken.
// An all-ones paid field means rewards and paid are in _bigRewards and _bigPaid.
contract StakingRewards {
    uint256 private constant MAX40 = type(uint40).max;
    uint256 private constant MAX80 = type(uint80).max;
    uint256 private constant MAX96 = type(uint96).max;
    uint256 private constant MAX120 = type(uint120).max;
    uint256 private constant MAX128 = type(uint128).max;
    uint256 private constant PAUSED = 1 << 248;

    /* ========== STATE VARIABLES ========== */

    uint256 private _pool;
    uint256 private _period;
    mapping(address => uint256) private _accounts;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    uint256 private _bigRewardPerToken;
    mapping(address => uint256) private _bigRewards;
    mapping(address => uint256) private _bigPaid;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== MODIFIERS ========== */

    // Re-entry guard in transient storage
    modifier nonReentrant() {
        uint256 entered;
        assembly ("memory-safe") {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly ("memory-safe") {
            tstore(0, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(0, 0)
        }
    }

    modifier onlyOwner {
        _checkOwner();
        _;
    }

    function _checkOwner() private view {
        require(msg.sender == owner, "Only the contract owner may perform this action");
    }

    /* ========== OWNERSHIP AND PAUSING ========== */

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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function paused() public view returns (bool) {
        return _period & PAUSED != 0;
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
        _period ^= PAUSED;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool & MAX96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account] & MAX96;
    }

    function periodFinish() public view returns (uint256) {
        return _period & MAX120;
    }

    function rewardRate() public view returns (uint256) {
        return (_period >> 120) & MAX128;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_pool >> 96) & MAX40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _storedRewardPerToken(_pool);
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        (, , uint256 paid) = _load(_addressArgument());
        return paid;
    }

    function rewards(address) external view returns (uint256) {
        (, uint256 reward, ) = _load(_addressArgument());
        return reward;
    }

    /// The first argument of the call, already validated by the ABI decoder
    function _addressArgument() private pure returns (address account) {
        assembly ("memory-safe") {
            account := calldataload(4)
        }
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 current, , ) = _current(_period);
        return current;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== INTERNAL ACCOUNTING ========== */

    function _storedRewardPerToken(uint256 pool) private view returns (uint256 stored) {
        stored = pool >> 136;
        if (stored == MAX120) stored = _bigRewardPerToken;
    }

    /// Reward per token now, the time it applies to, and the total supply
    function _current(uint256 period) private view returns (uint256 current, uint256 applicable, uint256 total) {
        uint256 pool = _pool;
        applicable = period & MAX120;
        if (block.timestamp < applicable) applicable = block.timestamp;
        total = pool & MAX96;
        current = _storedRewardPerToken(pool);
        if (total != 0) {
            uint256 increase;
            // lastUpdateTime never exceeds the applicable time. elapsed < 2^40, rate < 2^128 and
            // 1e18 < 2^60, so the product cannot overflow
            unchecked {
                increase = ((applicable - ((pool >> 96) & MAX40)) * ((period >> 120) & MAX128) * 1e18) / total;
            }
            current += increase;
        }
    }

    function _storePool(uint256 total, uint256 applicable, uint256 current) private {
        if (current >= MAX120) {
            _bigRewardPerToken = current;
            current = MAX120;
        }
        _pool = total | (applicable << 96) | (current << 136);
    }

    function _load(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 data = _accounts[account];
        balance = data & MAX96;
        paid = data >> 176;
        if (paid == MAX80) {
            reward = _bigRewards[account];
            paid = _bigPaid[account];
        } else {
            reward = (data >> 96) & MAX80;
        }
    }

    function _store(uint256 balance, uint256 reward, uint256 paid) private {
        if (reward <= MAX80 && paid < MAX80) {
            _accounts[msg.sender] = balance | (reward << 96) | (paid << 176);
        } else {
            _accounts[msg.sender] = balance | (MAX80 << 176);
            _bigRewards[msg.sender] = reward;
            _bigPaid[msg.sender] = paid;
        }
    }

    /// The caller's balance and everything they have earned up to `current`
    function _settle(uint256 current) private view returns (uint256 balance, uint256 reward) {
        uint256 paid;
        (balance, reward, paid) = _load(msg.sender);
        // the accumulator never decreases, so current >= paid
        unchecked {
            paid = current - paid;
        }
        reward += (balance * paid) / 1e18;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 period = _period;
        require(period & PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 current, uint256 applicable, uint256 total) = _current(period);
        (uint256 balance, uint256 reward) = _settle(current);
        require(amount > 0, "Cannot stake 0");
        total += amount;
        if (total > MAX96) _refuseStake(amount);
        _storePool(total, applicable, current);
        // balance <= total supply, so this fits
        unchecked {
            _store(balance + amount, reward, current);
        }
        _safeCall(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    /// Too large to record. A transfer that fails anyway keeps its own error message.
    function _refuseStake(uint256 amount) private {
        _safeCall(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount);
        revert("Stake too large");
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 current, uint256 applicable, uint256 total) = _current(_period);
        (uint256 balance, uint256 reward) = _settle(current);
        require(amount > 0, "Cannot withdraw 0");
        total -= amount;
        balance -= amount;
        _storePool(total, applicable, current);
        _store(balance, reward, current);
        _safeCall(address(stakingToken), IERC20.transfer.selector, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (uint256 current, uint256 applicable, uint256 total) = _current(_period);
        (uint256 balance, uint256 reward) = _settle(current);
        _storePool(total, applicable, current);
        _store(balance, 0, current);
        if (reward > 0) {
            _safeCall(address(rewardsToken), IERC20.transfer.selector, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    // Same as withdraw(balanceOf(caller)) then getReward(), updating the accounting only once
    function exit() external nonReentrant {
        (uint256 current, uint256 applicable, uint256 total) = _current(_period);
        (uint256 balance, uint256 reward) = _settle(current);
        require(balance > 0, "Cannot withdraw 0");
        // balance <= total supply
        unchecked {
            total -= balance;
        }
        _storePool(total, applicable, current);
        _store(0, reward, current);
        _safeCall(address(stakingToken), IERC20.transfer.selector, msg.sender, balance);
        emit Withdrawn(msg.sender, balance);
        // The re-entry guard stops the caller's account changing during the transfer, and no time has passed
        if (reward > 0) {
            _store(0, 0, current);
            _safeCall(address(rewardsToken), IERC20.transfer.selector, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (uint256 current, uint256 applicable, uint256 total) = _current(_period);
        _storePool(total, applicable, current);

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
        require(rate <= MAX128 && finish <= MAX120, "Provided reward too high");

        _storePool(total, block.timestamp, current);
        _period = finish | (rate << 120) | (_period & PAUSED);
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
        _safeCall(tokenAddress, IERC20.transfer.selector, owner, tokenAmount);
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

    /* ========== TOKEN CALLS (same checks and messages as OpenZeppelin SafeERC20) ========== */

    function _safeCall(address token, bytes4 selector, address to, uint256 value) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let data := mload(0x40)
            mstore(data, selector)
            mstore(add(data, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 36), value)
            success := call(gas(), token, 0, data, 68, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        _checkCall(token, success, size, word);
    }

    function _safeCall(address token, bytes4 selector, address from, address to, uint256 value) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let data := mload(0x40)
            mstore(data, selector)
            mstore(add(data, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 68), value)
            success := call(gas(), token, 0, data, 100, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        _checkCall(token, success, size, word);
    }

    function _checkCall(address token, bool success, uint256 size, uint256 word) private view {
        // Data from an ordinary address proves it has code; precompiles return data without any
        if (size == 0 || uint160(token) <= 0xffff) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");

        if (size != 0) {
            // Return data is optional; anything but a well-formed bool reverts without a message
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== EVENTS ========== */

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
