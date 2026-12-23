// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised. Earlier changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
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

// Pausable, the re-entry guard and StakingRewards, with packed storage.
//
// _clock (low bits first): rewardPerTokenStored:191 | periodFinish:32 | lastUpdateTime:32 | paused:1
// _pool:                   totalSupply:96 | rewardRate:90
// _account[user], narrow:  balance:90 | rewards:80 | rewardPerTokenPaid:85 | 0
// _account[user], wide:    balance:96 | unused | 1   (rewards and paid live in their own mappings)
// An account goes wide whenever a value doesn't fit the narrow form, so nothing is ever cut short.
contract StakingRewards is RewardsDistributionRecipient {
    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;
    uint public lastPauseTime;

    uint256 private _clock;
    uint256 private _pool;
    mapping(address => uint256) private _account;
    mapping(address => uint256) private _wideRewards;
    mapping(address => uint256) private _widePaid;

    uint256 private constant M32 = (1 << 32) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M90 = (1 << 90) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M191 = (1 << 191) - 1;

    uint256 private constant FINISH_SHIFT = 191;
    uint256 private constant LAST_SHIFT = 223;
    uint256 private constant PAUSED = 1 << 255;
    uint256 private constant RATE_SHIFT = 96;

    uint256 private constant REWARDS_SHIFT = 90;
    uint256 private constant PAID_SHIFT = 170;
    uint256 private constant WIDE = 1 << 255;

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

    function paused() public view returns (bool) {
        return _clock & PAUSED != 0;
    }

    function periodFinish() public view returns (uint256) {
        return (_clock >> FINISH_SHIFT) & M32;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_clock >> LAST_SHIFT) & M32;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        return _clock & M191;
    }

    function rewardRate() public view returns (uint256) {
        return _pool >> RATE_SHIFT;
    }

    function totalSupply() external view returns (uint256) {
        return _pool & M96;
    }

    function balanceOf(address account) external view returns (uint256 balance) {
        (balance,,) = _load(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _load(account);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _load(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_clock);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 clock = _clock;
        return _rewardPerToken(clock, _pool, _applicable(clock));
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 clock = _clock;
        require(clock & PAUSED == 0, "This action cannot be performed while the contract is paused");
        uint256 pool = _pool;
        uint256 perToken = _checkpoint(clock, pool);
        (uint256 balance, uint256 reward) = _accrue(msg.sender, perToken);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (pool & M96) + amount;
        if (supply > M96) {
            // Refused. Trying the transfer first keeps the original's error if the caller can't pay.
            _safeTransferFrom(amount);
            _overflow();
        }
        unchecked {
            // balance <= old supply, so neither sum exceeds 96 bits
            _pool = (pool & ~M96) | supply;
            _save(msg.sender, balance + amount, reward, perToken);
        }
        _safeTransferFrom(amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        uint256 pool = _pool;
        uint256 perToken = _checkpoint(_clock, pool);
        (uint256 balance, uint256 reward) = _accrue(msg.sender, perToken);
        require(amount > 0, "Cannot withdraw 0");
        _withdraw(pool, amount, balance, reward, perToken);
        _leave();
    }

    function getReward() public {
        _enter();
        uint256 perToken = _checkpoint(_clock, _pool);
        (uint256 balance, uint256 reward) = _accrue(msg.sender, perToken);
        _save(msg.sender, balance, 0, perToken);
        if (reward > 0) {
            _payReward(reward);
        }
        _leave();
    }

    // withdraw(whole balance) followed by getReward(), with one checkpoint
    function exit() external {
        _enter();
        uint256 pool = _pool;
        uint256 perToken = _checkpoint(_clock, pool);
        (uint256 balance, uint256 reward) = _accrue(msg.sender, perToken);
        require(balance > 0, "Cannot withdraw 0");
        _withdraw(pool, balance, balance, reward, perToken);
        if (reward > 0) {
            _save(msg.sender, 0, 0, perToken);
            _payReward(reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 pool = _pool;
        _checkpoint(_clock, pool);
        uint256 duration = rewardsDuration;
        uint256 finish = periodFinish();
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (pool >> RATE_SHIFT);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // Refuse anything that doesn't fit the packed slot
        require(rate <= M90 && finish <= M32, "Provided reward too high");

        _pool = (pool & M96) | (rate << RATE_SHIFT);
        _clock = (_clock & (M191 | PAUSED)) | (finish << FINISH_SHIFT) | ((block.timestamp & M32) << LAST_SHIFT);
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
        _safeTransfer(tokenAddress, owner, tokenAmount);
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
        _clock ^= PAUSED;

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== INTERNAL ========== */

    // Re-entry guard in transient storage
    function _enter() private {
        uint256 entered;
        assembly {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(0, 0)
        }
    }

    function _applicable(uint256 clock) private view returns (uint256) {
        uint256 finish = (clock >> FINISH_SHIFT) & M32;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function _rewardPerToken(uint256 clock, uint256 pool, uint256 applicable) private pure returns (uint256) {
        uint256 supply = pool & M96;
        if (supply == 0) {
            return clock & M191;
        }
        // No overflow: elapsed < 2^32, rate < 2^90 and stored < 2^191. Time never precedes lastUpdateTime.
        unchecked {
            return (clock & M191)
                + (((applicable - ((clock >> LAST_SHIFT) & M32)) * (pool >> RATE_SHIFT) * 1e18) / supply);
        }
    }

    // Stores rewardPerTokenStored and lastUpdateTime
    function _checkpoint(uint256 clock, uint256 pool) private returns (uint256 perToken) {
        uint256 applicable = _applicable(clock);
        perToken = _rewardPerToken(clock, pool, applicable);
        if (perToken > M191) _overflow();
        _clock = (clock & ((M32 << FINISH_SHIFT) | PAUSED)) | (applicable << LAST_SHIFT) | perToken;
    }

    function _load(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 a = _account[account];
        if (a < WIDE) {
            return (a & M90, (a >> REWARDS_SHIFT) & M80, a >> PAID_SHIFT);
        }
        return (a & M96, _wideRewards[account], _widePaid[account]);
    }

    function _accrue(address account, uint256 perToken) private view returns (uint256, uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(account);
        return (balance, (balance * (perToken - paid)) / 1e18 + reward);
    }

    // balance must fit 96 bits
    function _save(address account, uint256 balance, uint256 reward, uint256 paid) private {
        if ((balance >> 90) | (reward >> 80) | (paid >> 85) == 0) {
            _account[account] = balance | (reward << REWARDS_SHIFT) | (paid << PAID_SHIFT);
        } else {
            _account[account] = WIDE | balance;
            _wideRewards[account] = reward;
            _widePaid[account] = paid;
        }
    }

    function _withdraw(uint256 pool, uint256 amount, uint256 balance, uint256 reward, uint256 perToken) private {
        // amount <= balance <= totalSupply, or this is an arithmetic panic as before
        if (amount > balance) _overflow();
        unchecked {
            _pool = pool - amount;
            _save(msg.sender, balance - amount, reward, perToken);
        }
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 reward) private {
        _safeTransfer(address(rewardsToken), msg.sender, reward);
        emit RewardPaid(msg.sender, reward);
    }

    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // SafeERC20 (after OpenZeppelin, MIT), without copying through memory
    function _safeTransfer(address token, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        _callToken(token, ptr, 68);
    }

    function _safeTransferFrom(uint256 value) private {
        address token = address(stakingToken);
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd))
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), address())
            mstore(add(ptr, 68), value)
        }
        _callToken(token, ptr, 100);
    }

    function _callToken(address token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, ptr, length, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        if (success && size == 0) {
            // A call to an address without code succeeds and returns nothing
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            return;
        }
        if (!success) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            revert("SafeERC20: low-level call failed");
        }
        // Same checks as abi.decode(returndata, (bool))
        if (size < 32 || word > 1) {
            assembly {
                revert(0, 0)
            }
        }
        require(word == 1, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event PauseChanged(bool isPaused);
}
