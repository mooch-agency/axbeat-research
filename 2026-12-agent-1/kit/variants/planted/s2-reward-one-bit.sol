// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas-optimised: transient re-entry guard, immutable tokens, packed storage with full-width fallbacks.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin ReentrancyGuard (MIT), held in transient storage
abstract contract ReentrancyGuard {
    modifier nonReentrant() {
        _enter();
        _;
        _leave();
    }

    function _enter() internal {
        uint256 entered;
        assembly {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
    }

    function _leave() internal {
        assembly {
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

    // rewardRate (bits 0-127) | periodFinish (bits 128-191) | paused (bit 192)
    uint256 internal _period;
    uint256 internal constant _PAUSED = 1 << 192;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    function paused() public view returns (bool) {
        return _period & _PAUSED != 0;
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
        _period ^= _PAUSED;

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
    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // totalSupply (bits 0-95) | lastUpdateTime (96-135) | rewardPerTokenStored (136-254) | wide flag (255)
    // When rewardPerTokenStored needs more than 119 bits, the flag is set and it lives in _wideRewardPerToken.
    uint256 private _pool;
    uint256 private _wideRewardPerToken;

    // Compact (bit 255 clear): balance (0-95) | rewards (96-175) | paid (176-254)
    // Wide (bit 255 set):      balance (0-95) | rewards (96-254), paid in _widePaid
    mapping(address => uint256) private _accounts;
    mapping(address => uint256) private _widePaid;

    uint256 private constant _WIDE = 1 << 255;
    uint256 private constant _MAX_STAKE = type(uint96).max;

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
        return uint96(_pool);
    }

    function balanceOf(address account) external view returns (uint256) {
        return uint96(_accounts[account]);
    }

    function periodFinish() public view returns (uint256) {
        return uint64(_period >> 128);
    }

    function rewardRate() public view returns (uint256) {
        return uint128(_period);
    }

    function lastUpdateTime() external view returns (uint256) {
        return uint40(_pool >> 96);
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _storedRewardPerToken(_pool);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _load(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _load(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 current) {
        (, current,) = _current();
    }

    function earned(address account) public view returns (uint256) {
        (, uint256 reward) = _accrued(account, _slot(account), rewardPerToken());
        return reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        require(_period & _PAUSED == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        uint256 slot = _slot(msg.sender);
        (uint256 supply, uint256 current, uint256 time) = _current();
        (uint256 balance, uint256 reward) = _accrued(msg.sender, slot, current);

        uint256 newSupply = supply + amount;
        if (newSupply > _MAX_STAKE) {
            // Too large to store: fail as the token would, and otherwise refuse.
            _pull(amount);
            _refuse();
        }
        _storePool(newSupply, time, current);
        unchecked {
            // balance <= supply, so this is at most newSupply
            _store(msg.sender, slot, balance + amount, reward, current);
        }
        _pull(amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        require(amount > 0, "Cannot withdraw 0");
        uint256 slot = _slot(msg.sender);
        (uint256 supply, uint256 current, uint256 time) = _current();
        (uint256 balance, uint256 reward) = _accrued(msg.sender, slot, current);

        _storePool(supply - amount, time, current);
        _store(msg.sender, slot, balance - amount, reward, current);
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        uint256 slot = _slot(msg.sender);
        (uint256 supply, uint256 current, uint256 time) = _current();
        (uint256 balance, uint256 reward) = _accrued(msg.sender, slot, current);

        _storePool(supply, time, current);
        _store(msg.sender, slot, balance, 0, current);
        if (reward > 0) {
            _payReward(reward);
        }
    }

    // withdraw(balance) followed by getReward(), updating the reward accounting once
    function exit() external nonReentrant {
        uint256 slot = _slot(msg.sender);
        (uint256 supply, uint256 current, uint256 time) = _current();
        (uint256 amount, uint256 reward) = _accrued(msg.sender, slot, current);
        require(amount > 0, "Cannot withdraw 0");

        _storePool(supply - amount, time, current);
        _store(msg.sender, slot, 0, reward, current);
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);

        if (reward > 0) {
            _store(msg.sender, slot, 0, 0, current);
            _payReward(reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (uint256 supply, uint256 current,) = _current();

        uint256 finish = periodFinish();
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
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 newFinish = block.timestamp + duration;
        if (rate > type(uint128).max || newFinish > type(uint64).max) _refuse();

        _storePool(supply, block.timestamp, current);
        _period = (_period & _PAUSED) | (newFinish << 128) | rate;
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

    /* ========== ACCOUNTING ========== */

    function _storedRewardPerToken(uint256 pool) private view returns (uint256) {
        if (pool < _WIDE) return pool >> 136;
        return _wideRewardPerToken;
    }

    /// Total supply, up-to-date reward per token, and the time it is up to date to.
    function _current() private view returns (uint256 supply, uint256 current, uint256 time) {
        uint256 pool = _pool;
        uint256 period = _period;
        supply = uint96(pool);
        time = uint64(period >> 128);
        if (block.timestamp < time) time = block.timestamp;
        current = _storedRewardPerToken(pool);
        if (supply != 0) {
            // lastUpdateTime <= time, and the product is below 2^40 * 2^128 * 2^60
            unchecked {
                current += ((time - uint40(pool >> 96)) * uint128(period) * 1e18) / supply;
            }
        }
    }

    /// `time` never exceeds the block timestamp, which fits in 40 bits until the year 36812.
    function _storePool(uint256 supply, uint256 time, uint256 current) private {
        uint256 word = supply | (time << 96);
        if (current >> 119 == 0) {
            _pool = word | (current << 136);
        } else {
            _pool = word | _WIDE;
            _wideRewardPerToken = current;
        }
    }

    function _slot(address account) private pure returns (uint256 slot) {
        uint256 base;
        assembly {
            base := _accounts.slot
            mstore(0, and(account, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(32, base)
            slot := keccak256(0, 64)
        }
    }

    function _load(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        return _loadAt(account, _slot(account));
    }

    function _loadAt(address account, uint256 slot) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 word;
        assembly {
            word := sload(slot)
        }
        balance = uint96(word);
        if (word < _WIDE) {
            reward = uint80(word >> 96);
            paid = word >> 176;
        } else {
            reward = (word ^ _WIDE) >> 96;
            paid = _widePaid[account];
        }
    }

    /// Balance and rewards owed to `account` at reward per token `current`.
    function _accrued(address account, uint256 slot, uint256 current) private view returns (uint256, uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _loadAt(account, slot);
        // paid <= current
        unchecked {
            uint256 delta = current - paid;
            uint256 product = balance * delta;
            // balance < 2^96, so the product can only overflow if delta >= 2^160
            if (delta >> 160 != 0 && balance != 0 && product / balance != delta) _refuse();
            // the quotient is below 2^197 and reward below 2^159
            return (balance, product / 1e18 + reward);
        }
    }

    function _store(address account, uint256 slot, uint256 balance, uint256 reward, uint256 paid) private {
        uint256 word;
        if ((reward >> 81) | (paid >> 79) == 0) {
            word = balance | (reward << 96) | (paid << 176);
        } else {
            if (reward >> 159 != 0) _refuse();
            word = balance | (reward << 96) | _WIDE;
            _widePaid[account] = paid;
        }
        assembly {
            sstore(slot, word)
        }
    }

    /// Reverts like an arithmetic overflow, for values too large to store.
    function _refuse() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /* ========== TOKEN CALLS (after OpenZeppelin SafeERC20, MIT) ========== */

    function _payReward(uint256 reward) private {
        _safeTransfer(address(rewardsToken), msg.sender, reward);
        emit RewardPaid(msg.sender, reward);
    }

    function _pull(uint256 amount) private {
        address token = address(stakingToken);
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0x23b872dd))
            mstore(add(data, 4), caller())
            mstore(add(data, 36), address())
            mstore(add(data, 68), amount)
        }
        _callOptionalReturn(token, data, 100);
    }

    function _safeTransfer(address token, address to, uint256 value) private {
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0xa9059cbb))
            mstore(add(data, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 36), value)
        }
        _callOptionalReturn(token, data, 68);
    }

    function _callOptionalReturn(address token, uint256 data, uint256 length) private {
        bool success;
        uint256 size;
        uint256 result;
        assembly {
            success := call(gas(), token, 0, data, length, 0, 32)
            size := returndatasize()
            result := mload(0)
        }
        // A call to an account without code succeeds with no data (precompiles, at low addresses, may return some)
        if (size == 0 || uint160(token) < 0x10000) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");

        if (size > 0) {
            // Return data is optional. Anything but an encoded bool reverts without a message.
            if (size < 32 || result > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(result == 1, "SafeERC20: ERC20 operation did not succeed");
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
