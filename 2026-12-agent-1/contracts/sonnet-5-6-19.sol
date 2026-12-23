// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths. Gas-optimised: packed storage, immutable tokens,
// transient-storage re-entry guard.
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 value) external returns (bool);
    function transferFrom(address from, address to, uint256 value) external returns (bool);
}

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}

// OpenZeppelin SafeERC20 (MIT)
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transfer.selector, to, value));
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transferFrom.selector, from, to, value));
    }

    function callOptionalReturn(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");

        (bool success, bytes memory returndata) = address(token).call(data);
        require(success, "SafeERC20: low-level call failed");

        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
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

    // Packed: rewardPerTokenStored (168 bits) | lastUpdateTime (40) | periodFinish (40) | paused (8)
    uint256 internal _global;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    function paused() public view returns (bool) {
        return _global >> 248 != 0;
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
        _global ^= 1 << 248;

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

    // Packed: totalSupply (low 128 bits) | rewardRate (high 128 bits)
    uint256 private _pool;

    // A user's balance, rewards and userRewardPerTokenPaid usually fit in `packed` alone:
    //   balance (88 bits) | rewards (80) | paid (87) | 0
    // When any of them is too big for that, the top bit is set and paid gets its own slot:
    //   balance (128 bits) | rewards (127) | 1,  with paid in `widePaid`
    // widePaid is stale, and ignored, while the top bit is clear.
    struct User {
        uint256 packed;
        uint256 widePaid;
    }

    mapping(address => User) private _users;

    uint256 private constant MAX128 = type(uint128).max;
    uint256 private constant MAX127 = type(uint128).max >> 1;
    uint256 private constant MAX88 = type(uint88).max;
    uint256 private constant MAX80 = type(uint80).max;
    uint256 private constant MAX87 = type(uint88).max >> 1;
    uint256 private constant WIDE = 1 << 255;
    uint256 private constant MAX_RPT = type(uint168).max;
    uint256 private constant MAX_TIME = type(uint40).max;
    // transient slot of the re-entry guard
    uint256 private constant GUARD = 0;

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
        return _pool & MAX128;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 balance,,) = _load(_users[account]);
        return balance;
    }

    function rewardRate() public view returns (uint256) {
        return _pool >> 128;
    }

    function periodFinish() public view returns (uint256) {
        return (_global >> 208) & MAX_TIME;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_global >> 168) & MAX_TIME;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        return _global & MAX_RPT;
    }

    function userRewardPerTokenPaid(address account) public view returns (uint256) {
        (,, uint256 paid) = _load(_users[account]);
        return paid;
    }

    function rewards(address account) public view returns (uint256) {
        (, uint256 reward,) = _load(_users[account]);
        return reward;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt,) = _accrued(_global, _pool);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _load(_users[account]);
        return _earned(balance, reward, paid, rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 g = _global;
        require(g >> 248 == 0, "This action cannot be performed while the contract is paused");
        uint256 pool = _pool;
        uint256 rpt = _checkpoint(g, pool);
        User storage u = _users[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(u);
        reward = _earned(balance, reward, paid, rpt);
        require(amount > 0, "Cannot stake 0");
        // refuse anything that would not fit; each balance is at most the total
        if ((pool & MAX128) + amount > MAX128) {
            // let the token refuse first, so its error is the one reported, as in the original
            _transferFromSender(amount);
            _overflow();
        }
        unchecked {
            _pool = pool + amount;
            _store(u, balance + amount, reward, rpt);
        }
        _transferFromSender(amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        uint256 pool = _pool;
        uint256 rpt = _checkpoint(_global, pool);
        User storage u = _users[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(u);
        reward = _earned(balance, reward, paid, rpt);
        require(amount > 0, "Cannot withdraw 0");
        // the balance is at most the total supply, so this check covers both
        if (amount > balance) _overflow();
        unchecked {
            _pool = pool - amount;
            _store(u, balance - amount, reward, rpt);
        }
        _transfer(stakingToken, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() public {
        _enter();
        uint256 rpt = _checkpoint(_global, _pool);
        User storage u = _users[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(u);
        reward = _earned(balance, reward, paid, rpt);
        _store(u, balance, 0, rpt);
        if (reward > 0) {
            _transfer(rewardsToken, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    // withdraw(balance) then getReward(), updating the reward accounting only once:
    // a second update in the same block would change nothing.
    function exit() external {
        _enter();
        uint256 pool = _pool;
        uint256 rpt = _checkpoint(_global, pool);
        User storage u = _users[msg.sender];
        (uint256 balance, uint256 reward, uint256 paid) = _load(u);
        reward = _earned(balance, reward, paid, rpt);
        require(balance > 0, "Cannot withdraw 0");
        unchecked {
            _pool = pool - balance;
        }
        _store(u, 0, reward, rpt);
        _transfer(stakingToken, balance);
        emit Withdrawn(msg.sender, balance);
        if (reward > 0) {
            _store(u, 0, 0, rpt);
            _transfer(rewardsToken, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 pool = _pool;
        _checkpoint(_global, pool);
        uint256 duration = rewardsDuration;
        uint256 finish = periodFinish();
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (pool >> 128);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // refuse anything that would not fit its packed field
        if (rate > MAX128 || finish > MAX_TIME) _overflow();
        _pool = (_pool & MAX128) | (rate << 128);
        // keep rewardPerTokenStored and paused, replace both times
        _global = (_global & (type(uint256).max ^ (((1 << 80) - 1) << 168))) | (block.timestamp << 168) | (finish << 208);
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

    function _enter() private {
        uint256 entered;
        assembly {
            entered := tload(GUARD)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(GUARD, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(GUARD, 0)
        }
    }

    // Same as a failed checked operation: Panic(0x11)
    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _load(User storage u) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 packed = u.packed;
        if (packed < WIDE) {
            balance = packed & MAX88;
            reward = (packed >> 88) & MAX80;
            paid = packed >> 168;
        } else {
            balance = packed & MAX128;
            reward = (packed >> 128) & MAX127;
            paid = u.widePaid;
        }
    }

    // balance is at most the total supply, so it always fits 128 bits
    function _store(User storage u, uint256 balance, uint256 reward, uint256 paid) private {
        if (balance <= MAX88 && reward <= MAX80 && paid <= MAX87) {
            u.packed = balance | (reward << 88) | (paid << 168);
        } else {
            // refuse rather than cut short
            if (reward > MAX127) _overflow();
            u.packed = WIDE | balance | (reward << 128);
            u.widePaid = paid;
        }
    }

    // rewardPerToken() and lastTimeRewardApplicable() from the packed words
    function _accrued(uint256 g, uint256 pool) private view returns (uint256 rpt, uint256 time) {
        time = (g >> 208) & MAX_TIME;
        if (block.timestamp < time) time = block.timestamp;
        rpt = g & MAX_RPT;
        uint256 supply = pool & MAX128;
        if (supply != 0) {
            uint256 elapsed = time - ((g >> 168) & MAX_TIME);
            // below 2^40 * 2^128 * 2^60, so neither line can overflow
            unchecked {
                rpt += (elapsed * (pool >> 128) * 1e18) / supply;
            }
            if (rpt > MAX_RPT) _overflow();
        }
    }

    function _checkpoint(uint256 g, uint256 pool) private returns (uint256 rpt) {
        uint256 time;
        (rpt, time) = _accrued(g, pool);
        // keep periodFinish and paused
        _global = (g & (type(uint256).max ^ ((1 << 208) - 1))) | (time << 168) | rpt;
    }

    function _earned(uint256 balance, uint256 reward, uint256 paid, uint256 rpt) private pure returns (uint256) {
        return (balance * (rpt - paid)) / 1e18 + reward;
    }

    // SafeERC20.safeTransfer(token, msg.sender, value)
    function _transfer(IERC20 token, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), value)
        }
        _call(token, ptr, 68);
    }

    // SafeERC20.safeTransferFrom(stakingToken, msg.sender, address(this), value)
    function _transferFromSender(uint256 value) private {
        IERC20 token = stakingToken;
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd))
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), address())
            mstore(add(ptr, 68), value)
        }
        _call(token, ptr, 100);
    }

    function _call(IERC20 token, uint256 ptr, uint256 size) private {
        bool success;
        uint256 length;
        uint256 word;
        assembly {
            mstore(0, 0)
            success := call(gas(), token, 0, ptr, size, 0, 32)
            length := returndatasize()
            word := mload(0)
        }
        // usual case: the token returned true
        if (success && length > 31 && word == 1) return;
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (length > 0) {
            // as abi.decode(returndata, (bool)): short or non-boolean data reverts with no message
            if (length < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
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
