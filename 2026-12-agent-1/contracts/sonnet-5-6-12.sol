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

    uint256 private constant M40 = type(uint40).max;
    uint256 private constant M96 = type(uint96).max;
    uint256 private constant M128 = type(uint128).max;
    uint256 private constant M160 = type(uint160).max;
    uint256 private constant PAUSED = 1 << 224;

    // Per-account storage slots are (account << 96) | tag
    uint256 private constant BALANCE = 1;
    uint256 private constant ACCOUNT = 2; // rewardPerTokenPaid (160 bits) | rewards (96 bits)

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // rewardPerTokenStored (160 bits) | lastUpdateTime (40) | periodFinish (40)
    uint256 private _time;
    // totalSupply (128 bits) | rewardRate (96) | paused (1)
    uint256 private _pool;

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

    function paused() external view returns (bool) {
        return _pool >= PAUSED;
    }

    function periodFinish() public view returns (uint256) {
        return _time >> 200;
    }

    function rewardRate() public view returns (uint256) {
        return (_pool >> 128) & M96;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_time >> 160) & M40;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        return _time & M160;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _load(account, ACCOUNT) >> 96;
    }

    function rewards(address account) external view returns (uint256) {
        return _load(account, ACCOUNT) & M96;
    }

    function totalSupply() external view returns (uint256) {
        return _pool & M128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _load(account, BALANCE);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_time >> 200);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 time = _time;
        return _rewardPerToken(time, _pool, _applicable(time >> 200));
    }

    function earned(address account) public view returns (uint256) {
        uint256 data = _load(account, ACCOUNT);
        return (_load(account, BALANCE) * (rewardPerToken() - (data >> 96))) / 1e18 + (data & M96);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _lock();
        uint256 pool = _pool;
        require(pool < PAUSED, "This action cannot be performed while the contract is paused");
        (uint256 perToken,) = _updateGlobal(pool);
        (uint256 balance, uint256 owed) = _account(msg.sender, perToken);
        require(amount > 0, "Cannot stake 0");
        uint256 total = (pool & M128) + amount;
        balance += amount;
        if (total > M128) {
            // Let the token refuse first; refuse here if it does not
            _transferFrom(amount);
            revert("Amount too large");
        }
        unchecked {
            _pool = pool + amount;
        }
        _store(msg.sender, BALANCE, balance);
        _store(msg.sender, ACCOUNT, (perToken << 96) | owed);
        _transferFrom(amount);
        emit Staked(msg.sender, amount);
        _unlock();
    }

    function withdraw(uint256 amount) public {
        _lock();
        uint256 pool = _pool;
        (uint256 perToken,) = _updateGlobal(pool);
        (uint256 balance, uint256 owed) = _account(msg.sender, perToken);
        _withdraw(pool, amount, balance, (perToken << 96) | owed);
        _unlock();
    }

    function getReward() public {
        _lock();
        (uint256 perToken,) = _updateGlobal(_pool);
        (, uint256 owed) = _account(msg.sender, perToken);
        _store(msg.sender, ACCOUNT, perToken << 96);
        if (owed > 0) _payReward(owed);
        _unlock();
    }

    function exit() external {
        uint256 amount = _load(msg.sender, BALANCE);
        _lock();
        uint256 pool = _pool;
        (uint256 perToken,) = _updateGlobal(pool);
        (, uint256 owed) = _account(msg.sender, perToken);
        _withdraw(pool, amount, amount, (perToken << 96) | owed);
        // A second update in the same block changes nothing, so only the payout remains.
        // The lock has kept this account's slot unchanged during the transfer.
        if (owed > 0) {
            _store(msg.sender, ACCOUNT, perToken << 96);
            _payReward(owed);
        }
        _unlock();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (uint256 perToken, uint256 finish) = _updateGlobal(_pool);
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

        finish = block.timestamp + duration;
        // Refuse anything too large for the packed fields
        require(rate <= M96 && rate * duration <= M96 && finish <= M40, "Amount too large");

        _time = perToken | (block.timestamp << 160) | (finish << 200);
        _pool = (_pool & ~(M96 << 128)) | (rate << 128);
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
        _call(tokenAddress, abi.encodeWithSelector(IERC20.transfer.selector, owner, tokenAmount));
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

    function setPaused(bool _paused) external onlyOwner {
        uint256 pool = _pool;
        // Ensure we're actually changing the state before we do anything
        if (_paused == (pool >= PAUSED)) {
            return;
        }
        _pool = pool ^ PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== INTERNAL ========== */

    // Re-entry guard in transient storage
    function _lock() private {
        uint256 locked;
        assembly {
            locked := tload(0)
        }
        require(locked == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
    }

    function _unlock() private {
        assembly {
            tstore(0, 0)
        }
    }

    function _load(address account, uint256 tag) private view returns (uint256 value) {
        assembly {
            value := sload(or(shl(96, account), tag))
        }
    }

    function _store(address account, uint256 tag, uint256 value) private {
        assembly {
            sstore(or(shl(96, account), tag), value)
        }
    }

    function _applicable(uint256 finish) private view returns (uint256) {
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function _rewardPerToken(uint256 time, uint256 pool, uint256 applicable) private pure returns (uint256 perToken) {
        perToken = time & M160;
        uint256 total = pool & M128;
        if (total != 0) {
            unchecked {
                // lastUpdateTime never passes the applicable time
                uint256 elapsed = applicable - ((time >> 160) & M40);
                // at most 2^40 * 2^96 * 2^60, and the sum is below 2^197
                perToken += (elapsed * ((pool >> 128) & M96) * 1e18) / total;
            }
        }
    }

    function _updateGlobal(uint256 pool) private returns (uint256 perToken, uint256 finish) {
        uint256 time = _time;
        finish = time >> 200;
        uint256 applicable = _applicable(finish);
        perToken = _rewardPerToken(time, pool, applicable);
        require(perToken <= M160, "Amount too large");
        _time = perToken | (applicable << 160) | (finish << 200);
    }

    function _account(address account, uint256 perToken) private view returns (uint256 balance, uint256 owed) {
        uint256 data = _load(account, ACCOUNT);
        balance = _load(account, BALANCE);
        owed = (balance * (perToken - (data >> 96))) / 1e18 + (data & M96);
        require(owed <= M96, "Amount too large");
    }

    function _withdraw(uint256 pool, uint256 amount, uint256 balance, uint256 data) private {
        require(amount > 0, "Cannot withdraw 0");
        // underflow is refused for both the total and the account
        uint256 total = (pool & M128) - amount;
        balance -= amount;
        _pool = (pool & ~M128) | total;
        _store(msg.sender, BALANCE, balance);
        _store(msg.sender, ACCOUNT, data);
        _transfer(address(stakingToken), amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 reward) private {
        _transfer(address(rewardsToken), reward);
        emit RewardPaid(msg.sender, reward);
    }

    // The checks of OpenZeppelin SafeERC20, without copying through memory
    function _transfer(address token, uint256 value) private {
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb))
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), value)
        }
        _send(token, ptr, 68);
    }

    function _transferFrom(uint256 value) private {
        address token = address(stakingToken);
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd))
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), address())
            mstore(add(ptr, 68), value)
        }
        _send(token, ptr, 100);
    }

    function _call(address token, bytes memory data) private {
        uint256 ptr;
        uint256 length = data.length;
        assembly ("memory-safe") {
            ptr := add(data, 32)
        }
        _send(token, ptr, length);
    }

    function _send(address token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            success := call(gas(), token, 0, ptr, length, 0, 0)
            size := returndatasize()
            if gt(size, 31) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        // the usual case: the token returned true
        if (success && size > 31 && word == 1) return;
        // Return data is optional; without any, the target must still be a contract
        if (success && size == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            return;
        }
        if (!success) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            revert("SafeERC20: low-level call failed");
        }
        // as abi.decode(returndata, (bool))
        if (size < 32 || word > 1) {
            assembly {
                revert(0, 0)
            }
        }
        revert("SafeERC20: ERC20 operation did not succeed");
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
