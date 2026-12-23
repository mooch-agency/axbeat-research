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

    // The calldata sits in unallocated memory and is only used by this call.
    function callOptionalReturn(IERC20 token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            success := call(gas(), token, 0, ptr, length, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        // An address without code always succeeds and returns nothing.
        if (size == 0) {
            require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");

        if (size != 0) {
            // Return data is optional
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// Same refusal as OpenZeppelin's ReentrancyGuard, held in transient storage
abstract contract ReentrancyGuard {
    bool private transient _entered;

    function _enter() internal {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
    }

    function _leave() internal {
        _entered = false;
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

contract StakingRewards is RewardsDistributionRecipient, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    // _global, from the low bits: totalSupply (96), rewardRate (88), lastUpdateTime (32),
    // periodFinish (32), paused (8).
    uint256 private constant MAX_SUPPLY = type(uint96).max;
    uint256 private constant MAX_RATE = type(uint88).max;
    uint256 private constant MAX_TIME = type(uint32).max;
    uint256 private constant RATE_SHIFT = 96;
    uint256 private constant LAST_SHIFT = 184;
    uint256 private constant FINISH_SHIFT = 216;
    uint256 private constant PAUSED_BIT = 1 << 248;

    // _accounts, from the low bits: userRewardPerTokenPaid (80), rewards (80), balance (96).
    // If paid or rewards does not fit, the paid field holds SPILLED and both are kept in full elsewhere.
    uint256 private constant SPILLED = type(uint80).max;

    uint256 private _global;
    uint256 public rewardPerTokenStored;
    mapping(address => uint256) private _accounts;
    mapping(address => uint256) private _fullPaid;
    mapping(address => uint256) private _fullRewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;
    uint public lastPauseTime;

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
        return _global >= PAUSED_BIT;
    }

    function periodFinish() public view returns (uint256) {
        return (_global >> FINISH_SHIFT) & MAX_TIME;
    }

    function rewardRate() public view returns (uint256) {
        return (_global >> RATE_SHIFT) & MAX_RATE;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_global >> LAST_SHIFT) & MAX_TIME;
    }

    function totalSupply() external view returns (uint256) {
        return _global & MAX_SUPPLY;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account] >> 160;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (paid, ) = _checkpoint(account, _accounts[account]);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward) = _checkpoint(account, _accounts[account]);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_global);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 g = _global;
        return _rewardPerToken(g, _applicable(g), rewardPerTokenStored);
    }

    function earned(address account) public view returns (uint256) {
        uint256 data = _accounts[account];
        (uint256 paid, uint256 reward) = _checkpoint(account, data);
        return ((data >> 160) * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g = _global;
        require(g < PAUSED_BIT, "This action cannot be performed while the contract is paused");
        uint256 rpt;
        (g, rpt) = _update(g);
        uint256 data = _accounts[msg.sender];
        uint256 reward = _earned(data, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (g & MAX_SUPPLY) + amount;
        if (supply > MAX_SUPPLY) _refuseOversized(amount);
        unchecked {
            // supply fits in 96 bits, and no balance exceeds the supply
            _global = g + amount;
            _store(msg.sender, (data >> 160) + amount, rpt, reward);
        }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 g, uint256 rpt) = _update(_global);
        uint256 data = _accounts[msg.sender];
        _withdraw(amount, g, rpt, data, _earned(data, rpt));
    }

    function getReward() public nonReentrant {
        (uint256 g, uint256 rpt) = _update(_global);
        _global = g;
        uint256 data = _accounts[msg.sender];
        uint256 reward = _earned(data, rpt);
        _store(msg.sender, data >> 160, rpt, 0);
        _pay(reward);
    }

    function exit() external {
        uint256 data = _accounts[msg.sender];
        _enter();
        (uint256 g, uint256 rpt) = _update(_global);
        _withdraw(data >> 160, g, rpt, data, _earned(data, rpt));
        // Nothing can have accrued since: same block, and the guard kept the account unchanged.
        data = _accounts[msg.sender];
        (uint256 paid, uint256 reward) = _checkpoint(msg.sender, data);
        if (reward > 0) {
            _store(msg.sender, data >> 160, paid, 0);
            _pay(reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (uint256 g, ) = _update(_global);
        _global = g;

        uint256 duration = rewardsDuration;
        uint256 finish = (g >> FINISH_SHIFT) & MAX_TIME;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * ((g >> RATE_SHIFT) & MAX_RATE);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // Refuse anything too large for the packed fields
        require(rate <= MAX_RATE && finish <= MAX_TIME, "Provided reward too high");

        _global = (g & (MAX_SUPPLY | PAUSED_BIT)) | (rate << RATE_SHIFT) | (block.timestamp << LAST_SHIFT)
            | (finish << FINISH_SHIFT);
        emit RewardAdded(reward);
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

    function _applicable(uint256 g) private view returns (uint256) {
        uint256 finish = (g >> FINISH_SHIFT) & MAX_TIME;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function _rewardPerToken(uint256 g, uint256 time, uint256 stored) private pure returns (uint256) {
        uint256 supply = g & MAX_SUPPLY;
        if (supply == 0) {
            return stored;
        }
        uint256 increase;
        unchecked {
            // time is never before lastUpdateTime, and the product is below 2^180
            increase = ((time - ((g >> LAST_SHIFT) & MAX_TIME)) * ((g >> RATE_SHIFT) & MAX_RATE) * 1e18) / supply;
        }
        return stored + increase;
    }

    // Brings rewardPerTokenStored up to date. The caller must write the returned word to _global.
    function _update(uint256 g) private returns (uint256, uint256) {
        uint256 time = _applicable(g);
        uint256 stored = rewardPerTokenStored;
        uint256 rpt = _rewardPerToken(g, time, stored);
        if (rpt != stored) rewardPerTokenStored = rpt;
        return ((g & ~(MAX_TIME << LAST_SHIFT)) | (time << LAST_SHIFT), rpt);
    }

    function _checkpoint(address account, uint256 data) private view returns (uint256 paid, uint256 reward) {
        paid = data & SPILLED;
        if (paid == SPILLED) {
            return (_fullPaid[account], _fullRewards[account]);
        }
        reward = (data >> 80) & SPILLED;
    }

    function _earned(uint256 data, uint256 rpt) private view returns (uint256) {
        (uint256 paid, uint256 reward) = _checkpoint(msg.sender, data);
        return ((data >> 160) * (rpt - paid)) / 1e18 + reward;
    }

    // balance must fit in 96 bits
    function _store(address account, uint256 balance, uint256 paid, uint256 reward) private {
        if (paid < SPILLED && reward <= SPILLED) {
            _accounts[account] = (balance << 160) | (reward << 80) | paid;
        } else {
            _accounts[account] = (balance << 160) | SPILLED;
            _fullPaid[account] = paid;
            _fullRewards[account] = reward;
        }
    }

    function _withdraw(uint256 amount, uint256 g, uint256 rpt, uint256 data, uint256 reward) private {
        require(amount > 0, "Cannot withdraw 0");
        // Both subtractions are checked; amount then fits the low field of g
        uint256 supply = (g & MAX_SUPPLY) - amount;
        uint256 balance = (data >> 160) - amount;
        _global = (g & ~MAX_SUPPLY) | supply;
        _store(msg.sender, balance, rpt, reward);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _pay(uint256 reward) private {
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    // The amount cannot be held. If the token would refuse it too, report that, as before.
    function _refuseOversized(uint256 amount) private {
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        revert("Amount too large");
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
