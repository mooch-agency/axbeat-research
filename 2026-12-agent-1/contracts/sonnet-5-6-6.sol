// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry lock.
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
    /* ========== STATE VARIABLES ========== */

    // Packed global slot: rewardPerTokenStored (168) | lastUpdateTime (40) | periodFinish (40) | paused (8)
    uint256 private _a;
    // Packed global slot: totalSupply (128) | rewardRate (128)
    uint256 private _b;

    // An account's balance, rewards and userRewardPerTokenPaid usually share the slot `data`:
    //   0 | paid (80) | rewards (85) | balance (90)
    // If any of the three is too large for that, the wide form is used instead:
    //   1 | rewards (127) | balance (128), with paid in `widePaid` (which is stale otherwise)
    struct User {
        uint256 data;
        uint256 widePaid;
    }
    mapping(address => User) private _users;

    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M40 = type(uint40).max;
    uint256 private constant M128 = type(uint128).max;
    uint256 private constant M80 = type(uint80).max;
    uint256 private constant M85 = (1 << 85) - 1;
    uint256 private constant M90 = (1 << 90) - 1;
    uint256 private constant M127 = (1 << 127) - 1;
    uint256 private constant WIDE = 1 << 255;
    uint256 private constant M168 = type(uint168).max;
    // Transient slot of the re-entry lock
    uint256 private constant LOCK = 0;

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
        return _a >> 248 != 0;
    }

    function periodFinish() public view returns (uint256) {
        return (_a >> 208) & M40;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_a >> 168) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _a & M168;
    }

    function rewardRate() public view returns (uint256) {
        return _b >> 128;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        (,, uint256 paid) = _load(_users[account]);
        return paid;
    }

    function rewards(address account) external view returns (uint256) {
        (, uint256 reward,) = _load(_users[account]);
        return reward;
    }

    function totalSupply() external view returns (uint256) {
        return _b & M128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _balanceOf(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 perToken,) = _perToken(_a, _b);
        return perToken;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(_users[account]);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _lock();
        uint256 a = _a;
        require(a >> 248 == 0, "This action cannot be performed while the contract is paused");
        uint256 b = _b;
        (uint256 perToken, uint256 time) = _perToken(a, b);
        _a = _pack(a, perToken, time);

        User storage user = _users[msg.sender];
        (uint256 balance, uint256 reward) = _accrue(user, perToken);
        require(amount > 0, "Cannot stake 0");

        uint256 supply = (b & M128) + amount;
        if (supply > M128) {
            // Too large to store: report a failing transfer as such, otherwise refuse
            _pull(amount);
            _panic();
        }
        unchecked {
            _b = b + amount;
            _save(user, balance + amount, reward, perToken);
        }
        _pull(amount);
        emit Staked(msg.sender, amount);
        _unlock();
    }

    function withdraw(uint256 amount) external {
        _lock();
        _withdraw(amount);
        _unlock();
    }

    function _withdraw(uint256 amount) private {
        uint256 a = _a;
        uint256 b = _b;
        (uint256 perToken, uint256 time) = _perToken(a, b);
        _a = _pack(a, perToken, time);

        User storage user = _users[msg.sender];
        (uint256 balance, uint256 reward) = _accrue(user, perToken);
        require(amount > 0, "Cannot withdraw 0");
        // balance never exceeds total supply, so this covers both subtractions
        if (amount > balance) _panic();
        unchecked {
            _b = b - amount;
            _save(user, balance - amount, reward, perToken);
        }
        _send(address(stakingToken), amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external {
        _lock();
        uint256 a = _a;
        (uint256 perToken, uint256 time) = _perToken(a, _b);
        _a = _pack(a, perToken, time);

        User storage user = _users[msg.sender];
        (uint256 balance, uint256 reward) = _accrue(user, perToken);
        _save(user, balance, 0, perToken);
        if (reward > 0) {
            _send(address(rewardsToken), reward);
            emit RewardPaid(msg.sender, reward);
        }
        _unlock();
    }

    /// withdraw(balance) then getReward(), under one lock
    function exit() external {
        _lock();
        _withdraw(_balanceOf(msg.sender));
        // _withdraw has just brought the rewards up to this block, and the lock keeps the account unchanged
        User storage user = _users[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(user);
        if (reward > 0) {
            _save(user, balance, 0, paid);
            _send(address(rewardsToken), reward);
            emit RewardPaid(msg.sender, reward);
        }
        _unlock();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 a = _a;
        uint256 b = _b;
        (uint256 perToken, uint256 time) = _perToken(a, b);
        a = _pack(a, perToken, time);
        _a = a;

        uint256 duration = rewardsDuration;
        uint256 finish = (a >> 208) & M40;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (b >> 128);
            rate = (reward + leftover) / duration;
        }
        // A rate too large to store is refused below
        _b = (b & M128) | (rate << 128);

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > M128 || finish > M40) _panic();

        _a = (a & ((0xff << 248) | M168)) | (block.timestamp << 168) | (finish << 208);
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
        _transfer(tokenAddress, owner, tokenAmount);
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
        _a ^= 1 << 248;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== INTERNAL ========== */

    /// Current reward per token, and the last time rewards apply
    function _perToken(uint256 a, uint256 b) private view returns (uint256 perToken, uint256 time) {
        unchecked {
            time = (a >> 208) & M40;
            if (block.timestamp < time) time = block.timestamp;
            perToken = a & M168;
            uint256 supply = b & M128;
            if (supply != 0) {
                // time >= lastUpdateTime, and the product is below 2^228
                perToken += ((time - ((a >> 168) & M40)) * (b >> 128) * 1e18) / supply;
            }
        }
    }

    function _pack(uint256 a, uint256 perToken, uint256 time) private pure returns (uint256) {
        if (perToken > M168) _panic();
        // keeps periodFinish and paused
        return (a & (type(uint256).max << 208)) | (time << 168) | perToken;
    }

    function _balanceOf(address account) private view returns (uint256) {
        uint256 data = _users[account].data;
        return data & (data < WIDE ? M90 : M128);
    }

    function _load(User storage user) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 data = user.data;
        unchecked {
            if (data < WIDE) {
                balance = data & M90;
                reward = (data >> 90) & M85;
                paid = data >> 175;
            } else {
                balance = data & M128;
                reward = (data >> 128) & M127;
                paid = user.widePaid;
            }
        }
    }

    /// Returns the account's balance and its reward accrued up to perToken. The caller must _save.
    function _accrue(User storage user, uint256 perToken) private view returns (uint256 balance, uint256 reward) {
        uint256 paid;
        (balance, reward, paid) = _load(user);
        if (balance != 0) {
            reward += (balance * (perToken - paid)) / 1e18;
            if (reward > M127) _panic();
        }
    }

    function _save(User storage user, uint256 balance, uint256 reward, uint256 paid) private {
        if (balance <= M90 && reward <= M85 && paid <= M80) {
            user.data = balance | (reward << 90) | (paid << 175);
        } else {
            user.data = WIDE | balance | (reward << 128);
            user.widePaid = paid;
        }
    }

    function _lock() private {
        uint256 locked;
        assembly {
            locked := tload(LOCK)
        }
        require(locked == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(LOCK, 1)
        }
    }

    function _unlock() private {
        assembly {
            tstore(LOCK, 0)
        }
    }

    function _panic() private pure {
        assembly {
            mstore(0x00, shl(224, 0x4e487b71))
            mstore(0x04, 0x11)
            revert(0x00, 0x24)
        }
    }

    /* ---------- token transfers, as OpenZeppelin SafeERC20 ---------- */

    function _pull(uint256 value) private {
        address token = address(stakingToken);
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd))
            mstore(add(ptr, 0x04), caller())
            mstore(add(ptr, 0x24), address())
            mstore(add(ptr, 0x44), value)
        }
        _callToken(token, ptr, 0x64);
    }

    function _send(address token, uint256 value) private {
        _transfer(token, msg.sender, value);
    }

    function _transfer(address token, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 0x04), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 0x24), value)
        }
        _callToken(token, ptr, 0x44);
    }

    /// The calldata sits in unallocated memory at ptr; nothing is allocated before the call
    function _callToken(address token, uint256 ptr, uint256 length) private {
        uint256 size;
        assembly {
            size := extcodesize(token)
        }
        require(size != 0, "SafeERC20: call to non-contract");
        bool success;
        uint256 returned;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, ptr, length, 0x00, 0x20)
            returned := returndatasize()
            word := mload(0x00)
        }
        require(success, "SafeERC20: low-level call failed");
        if (returned != 0) {
            // Return data is optional; decoded as a bool
            assembly {
                if or(lt(returned, 0x20), gt(word, 1)) { revert(0, 0) }
            }
            require(word != 0, "SafeERC20: ERC20 operation did not succeed");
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
