// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard.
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

// Same checks and messages as OpenZeppelin SafeERC20 (MIT), without copying data through `bytes`
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        callOptionalReturn(token, ptr, 68);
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
        callOptionalReturn(token, ptr, 100);
    }

    // The calldata sits above the free memory pointer and is used at once, before anything else allocates.
    function callOptionalReturn(IERC20 token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 returned;
        uint256 word;
        assembly ("memory-safe") {
            mstore(0, 0)
            success := call(gas(), token, 0, ptr, length, 0, 32)
            returned := returndatasize()
            word := mload(0)
        }
        // A plain `true` can only come from a contract, so the usual case needs no further checks
        if (success && returned >= 32 && word == 1) return;

        uint256 size;
        assembly ("memory-safe") {
            size := extcodesize(token)
        }
        require(size > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");

        if (returned > 0) {
            // Return data is optional. Malformed data reverts with no message, as abi.decode does.
            if (returned < 32 || word > 1) {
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

// Layout of the packed global slot: total supply (90 bits), last update time (32), period finish (32),
// reward per token spilled (1), paused (1), reward per token stored (100).
// If the reward per token does not fit, the spilled bit is set and it lives in its own full slot.
uint256 constant SUPPLY_MASK = (1 << 90) - 1; // 1.23e27
uint256 constant LAST_SHIFT = 90;
uint256 constant FINISH_SHIFT = 122;
uint256 constant TIME_MASK = (1 << 32) - 1;
uint256 constant RPT_SPILLED_BIT = 1 << 154;
uint256 constant PAUSED_BIT = 1 << 155;
uint256 constant RPT_SHIFT = 156;
uint256 constant RPT_LIMIT = 1 << 100;

// Layout of the packed account slot: balance (90 bits), reward per token paid (84), rewards (81), spilled (1).
// If either of the last two values does not fit, the spilled bit is set and both live in their own full slots.
uint256 constant PAID_SHIFT = 90;
uint256 constant REWARD_SHIFT = 174;
uint256 constant PAID_LIMIT = 1 << 84;
uint256 constant REWARD_LIMIT = 1 << 81;
uint256 constant SPILLED_BIT = 1 << 255;

// https://docs.synthetix.io/contracts/Pausable
abstract contract Pausable is Owned {
    uint public lastPauseTime;
    uint256 internal _global;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    function paused() public view returns (bool) {
        return _global & PAUSED_BIT != 0;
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
        _global ^= PAUSED_BIT;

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
    uint256 public rewardRate;
    uint256 private _spilledPerToken;

    struct Account {
        uint256 data; // packed, see PAID_SHIFT above
        uint256 spilledPaid;
        uint256 spilledRewards;
    }
    mapping(address => Account) private _accounts;

    // Re-entry guard, in transient storage
    uint256 private transient _entered;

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
        return _global & SUPPLY_MASK;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account].data & SUPPLY_MASK;
    }

    function periodFinish() public view returns (uint256) {
        return (_global >> FINISH_SHIFT) & TIME_MASK;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _stored(_global);
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_global >> LAST_SHIFT) & TIME_MASK;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        Account storage a = _accounts[account];
        (paid, ) = _load(a, a.data);
    }

    function rewards(address account) external view returns (uint256 reward) {
        Account storage a = _accounts[account];
        (, reward) = _load(a, a.data);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_global);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 g = _global;
        return _rewardPerToken(g, _applicable(g));
    }

    function earned(address account) external view returns (uint256) {
        Account storage a = _accounts[account];
        uint256 data = a.data;
        (uint256 paid, uint256 reward) = _load(a, data);
        return (data & SUPPLY_MASK) * (rewardPerToken() - paid) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 g = _global;
        require(g & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        uint256 rpt;
        (g, rpt) = _update(g);
        Account storage a = _accounts[msg.sender];
        uint256 data = a.data;
        uint256 reward = _earned(a, data, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (g & SUPPLY_MASK) + amount; // checked
        if (supply > SUPPLY_MASK) _refuseOversized(amount);
        _global = g + amount;
        unchecked {
            // the balance is at most the total supply, so it cannot carry into the next field
            _store(a, (data & SUPPLY_MASK) + amount, rpt, reward);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _entered = 0;
    }

    function withdraw(uint256 amount) public {
        _enter();
        (uint256 g, uint256 rpt) = _update(_global);
        Account storage a = _accounts[msg.sender];
        uint256 data = a.data;
        _withdraw(amount, g, rpt, a, data, _earned(a, data, rpt));
        _entered = 0;
    }

    function getReward() public {
        _enter();
        (uint256 g, uint256 rpt) = _update(_global);
        _global = g;
        Account storage a = _accounts[msg.sender];
        uint256 data = a.data;
        _pay(a, data & SUPPLY_MASK, rpt, _earned(a, data, rpt));
        _entered = 0;
    }

    // withdraw(balance) followed by getReward(), updating the global state only once
    function exit() external {
        _enter();
        (uint256 g, uint256 rpt) = _update(_global);
        Account storage a = _accounts[msg.sender];
        uint256 data = a.data;
        uint256 reward = _earned(a, data, rpt);
        _withdraw(data & SUPPLY_MASK, g, rpt, a, data, reward);
        // The account has no balance now and re-entry was refused, so `reward` is still what it is owed.
        _pay(a, 0, rpt, reward);
        _entered = 0;
    }

    /* ========== INTERNAL ========== */

    function _enter() private {
        require(_entered == 0, "ReentrancyGuard: reentrant call");
        _entered = 1;
    }

    function _applicable(uint256 g) private view returns (uint256 time) {
        time = (g >> FINISH_SHIFT) & TIME_MASK;
        if (block.timestamp < time) time = block.timestamp;
    }

    function _stored(uint256 g) private view returns (uint256) {
        return g & RPT_SPILLED_BIT == 0 ? g >> RPT_SHIFT : _spilledPerToken;
    }

    function _rewardPerToken(uint256 g, uint256 time) private view returns (uint256) {
        uint256 supply = g & SUPPLY_MASK;
        uint256 stored = _stored(g);
        if (supply == 0) {
            return stored;
        }
        uint256 elapsed;
        unchecked {
            elapsed = time - ((g >> LAST_SHIFT) & TIME_MASK); // time >= last update
        }
        return stored + (elapsed * rewardRate * 1e18) / supply;
    }

    /// Returns the global word brought up to date, not yet stored, and the new reward per token.
    function _update(uint256 g) private returns (uint256, uint256 rpt) {
        uint256 time = _applicable(g);
        rpt = _rewardPerToken(g, time);
        g = (g & (SUPPLY_MASK | (TIME_MASK << FINISH_SHIFT) | PAUSED_BIT)) | (time << LAST_SHIFT);
        if (rpt < RPT_LIMIT) {
            g |= rpt << RPT_SHIFT;
        } else {
            g |= RPT_SPILLED_BIT;
            _spilledPerToken = rpt;
        }
        return (g, rpt);
    }

    function _load(Account storage a, uint256 data) private view returns (uint256 paid, uint256 reward) {
        if (data < SPILLED_BIT) {
            paid = (data >> PAID_SHIFT) & (PAID_LIMIT - 1);
            reward = data >> REWARD_SHIFT;
        } else {
            paid = a.spilledPaid;
            reward = a.spilledRewards;
        }
    }

    function _earned(Account storage a, uint256 data, uint256 rpt) private view returns (uint256) {
        (uint256 paid, uint256 reward) = _load(a, data);
        return (data & SUPPLY_MASK) * (rpt - paid) / 1e18 + reward;
    }

    function _store(Account storage a, uint256 balance, uint256 paid, uint256 reward) private {
        if (paid < PAID_LIMIT && reward < REWARD_LIMIT) {
            a.data = balance | (paid << PAID_SHIFT) | (reward << REWARD_SHIFT);
        } else {
            a.data = balance | SPILLED_BIT;
            a.spilledPaid = paid;
            a.spilledRewards = reward;
        }
    }

    function _withdraw(uint256 amount, uint256 g, uint256 rpt, Account storage a, uint256 data, uint256 reward)
        private
    {
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply = (g & SUPPLY_MASK) - amount; // checked
        uint256 balance = (data & SUPPLY_MASK) - amount; // checked
        _global = (g & ~SUPPLY_MASK) | supply;
        _store(a, balance, rpt, reward);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _pay(Account storage a, uint256 balance, uint256 rpt, uint256 reward) private {
        _store(a, balance, rpt, 0);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    // Too large to record. Let the token refuse first, as it would have; refuse regardless if it does not.
    function _refuseOversized(uint256 amount) private {
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 max = type(uint256).max;
        max + amount; // panics: arithmetic overflow
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (uint256 g, ) = _update(_global);
        uint256 finish = (g >> FINISH_SHIFT) & TIME_MASK;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rewardRate;
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // the period must fit the packed field
        require(finish <= TIME_MASK, "Provided reward too high");

        rewardRate = rate;
        // block.timestamp < finish, so it fits too
        _global = (g & ~((TIME_MASK << LAST_SHIFT) | (TIME_MASK << FINISH_SHIFT)))
            | (block.timestamp << LAST_SHIFT) | (finish << FINISH_SHIFT);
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
