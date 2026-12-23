// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, the re-entry guard is transient, and storage is packed.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin SafeERC20 (MIT), same checks and messages, written to use less gas
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        bytes4 selector = token.transfer.selector;
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
            success := call(gas(), token, 0, ptr, 68, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        // the usual answer, true from a contract, needs no further checks
        if (!success || size < 32 || word != 1) {
            checkResult(token, success, size, word);
        }
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        bytes4 selector = token.transferFrom.selector;
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), value)
            success := call(gas(), token, 0, ptr, 100, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        if (!success || size < 32 || word != 1) {
            checkResult(token, success, size, word);
        }
    }

    function checkResult(IERC20 token, bool success, uint256 size, uint256 word) private view {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");

        if (size > 0) {
            // Return data is optional. Anything that is not a bool is refused with no data, as abi.decode does.
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// OpenZeppelin ReentrancyGuard (MIT), held in transient storage
abstract contract ReentrancyGuard {
    bool private transient _entered;

    modifier nonReentrant() {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
        _;
        _entered = false;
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

    // rewardRate (bits 0-127) | periodFinish (bits 128-167) | paused (bit 168)
    uint256 internal _config;
    uint256 internal constant _PAUSED = 1 << 168;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    function paused() public view returns (bool) {
        return _config & _PAUSED != 0;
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
        _config ^= _PAUSED;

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

    // rewardPerTokenStored (bits 0-119) | totalSupply (bits 120-215) | lastUpdateTime (bits 216-255)
    uint256 private _pool;
    // used only while rewardPerTokenStored does not fit in 120 bits
    uint256 private _rewardPerTokenWide;

    // One slot per account: balance (bits 0-89) | rewards (bits 90-177) | rewardPerTokenPaid (bits 178-254).
    // If any of the three is too large, bit 255 is set, the slot holds the balance and the other two are in _wide.
    mapping(address => uint256) private _accounts;

    struct Wide {
        uint256 paid;
        uint256 reward;
    }

    mapping(address => Wide) private _wide;

    uint256 private constant _RPT_WIDE = (1 << 120) - 1;
    uint256 private constant _MAX_SUPPLY = (1 << 96) - 1;
    uint256 private constant _MAX_RATE = (1 << 128) - 1;
    uint256 private constant _MAX_TIME = (1 << 40) - 1;
    uint256 private constant _WIDE = 1 << 255;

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

    function periodFinish() public view returns (uint256) {
        return (_config >> 128) & _MAX_TIME;
    }

    function rewardRate() public view returns (uint256) {
        return _config & _MAX_RATE;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _pool >> 216;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _storedRewardPerToken(_pool);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        uint256 data = _accounts[account];
        if (data < _WIDE) {
            return data >> 178;
        }
        return _wide[account].paid;
    }

    function rewards(address account) external view returns (uint256) {
        uint256 data = _accounts[account];
        if (data < _WIDE) {
            return (data >> 90) & ((1 << 88) - 1);
        }
        return _wide[account].reward;
    }

    function totalSupply() external view returns (uint256) {
        return (_pool >> 120) & _MAX_SUPPLY;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _balanceOf(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        (perToken,,) = _current(_config, _pool);
    }

    function earned(address account) external view returns (uint256 reward) {
        (, reward) = _accrued(account, rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 config = _config;
        require(config & _PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 perToken, uint256 supply, uint256 time) = _current(config, _pool);
        (uint256 balance, uint256 reward) = _accrued(msg.sender, perToken);
        require(amount > 0, "Cannot stake 0");
        supply = supply + amount;
        // refuse what does not fit, never cut it short
        if (supply > _MAX_SUPPLY) {
            // a transfer the token refuses fails as it always did
            stakingToken.safeTransferFrom(msg.sender, address(this), amount);
            revert("Stake too large");
        }
        _setPool(perToken, supply, time);
        unchecked {
            // balance <= supply
            _setAccount(msg.sender, balance + amount, reward, perToken);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 perToken, uint256 supply, uint256 time) = _current(_config, _pool);
        (uint256 balance, uint256 reward) = _accrued(msg.sender, perToken);
        require(amount > 0, "Cannot withdraw 0");
        balance = balance - amount;
        unchecked {
            // amount <= balance <= supply
            supply = supply - amount;
        }
        _setPool(perToken, supply, time);
        _setAccount(msg.sender, balance, reward, perToken);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (uint256 perToken, uint256 supply, uint256 time) = _current(_config, _pool);
        (uint256 balance, uint256 reward) = _accrued(msg.sender, perToken);
        _setPool(perToken, supply, time);
        _setAccount(msg.sender, balance, 0, perToken);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external {
        withdraw(_balanceOf(msg.sender));
        _payReward();
    }

    /// getReward straight after withdraw in the same transaction: the reward per token and the account
    /// are already up to date, so only the stored reward is left to pay.
    function _payReward() private nonReentrant {
        uint256 data = _accounts[msg.sender];
        uint256 reward;
        if (data < _WIDE) {
            reward = (data >> 90) & ((1 << 88) - 1);
            if (reward > 0) {
                _accounts[msg.sender] = data ^ (reward << 90);
            }
        } else {
            Wide storage wide = _wide[msg.sender];
            reward = wide.reward;
            if (reward > 0) {
                // moves back to one slot if it now fits
                _setAccount(msg.sender, data ^ _WIDE, 0, wide.paid);
            }
        }
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 config = _config;
        (uint256 perToken, uint256 supply,) = _current(config, _pool);
        uint256 finish = (config >> 128) & _MAX_TIME;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (config & _MAX_RATE);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration && rate <= _MAX_RATE, "Provided reward too high");

        finish = block.timestamp + duration;
        require(finish <= _MAX_TIME, "Reward period too long");

        _setPool(perToken, supply, block.timestamp);
        _config = (_config & _PAUSED) | (finish << 128) | rate;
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

    function _storedRewardPerToken(uint256 pool) private view returns (uint256 stored) {
        stored = pool & _RPT_WIDE;
        if (stored == _RPT_WIDE) {
            stored = _rewardPerTokenWide;
        }
    }

    /// Reward per token and last applicable time as of now, and the total supply
    function _current(uint256 config, uint256 pool)
        private
        view
        returns (uint256 perToken, uint256 supply, uint256 time)
    {
        time = (config >> 128) & _MAX_TIME;
        if (block.timestamp < time) {
            time = block.timestamp;
        }
        perToken = _storedRewardPerToken(pool);
        supply = (pool >> 120) & _MAX_SUPPLY;
        if (supply != 0) {
            uint256 accrued;
            // time < 2^40, rate < 2^128 and time never precedes the last update
            unchecked {
                accrued = ((time - (pool >> 216)) * (config & _MAX_RATE) * 1e18) / supply;
            }
            perToken = perToken + accrued;
        }
    }

    function _setPool(uint256 perToken, uint256 supply, uint256 time) private {
        if (perToken >= _RPT_WIDE) {
            _rewardPerTokenWide = perToken;
            perToken = _RPT_WIDE;
        }
        _pool = perToken | (supply << 120) | (time << 216);
    }

    function _balanceOf(address account) private view returns (uint256) {
        uint256 data = _accounts[account];
        return data < _WIDE ? data & ((1 << 90) - 1) : data ^ _WIDE;
    }

    /// Balance of the account, and what it has earned at the given reward per token
    function _accrued(address account, uint256 perToken) private view returns (uint256 balance, uint256 reward) {
        uint256 data = _accounts[account];
        uint256 paid;
        if (data < _WIDE) {
            balance = data & ((1 << 90) - 1);
            reward = (data >> 90) & ((1 << 88) - 1);
            paid = data >> 178;
        } else {
            balance = data ^ _WIDE;
            Wide storage wide = _wide[account];
            reward = wide.reward;
            paid = wide.paid;
        }
        reward = (balance * (perToken - paid)) / 1e18 + reward;
    }

    function _setAccount(address account, uint256 balance, uint256 reward, uint256 paid) private {
        if ((balance >> 90) | (reward >> 88) | (paid >> 77) == 0) {
            _accounts[account] = balance | (reward << 90) | (paid << 178);
        } else {
            _accounts[account] = _WIDE | balance;
            Wide storage wide = _wide[account];
            wide.paid = paid;
            wide.reward = reward;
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
