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

// Gas-optimised: one contract, packed storage, immutable tokens, transient re-entry guard.
// Every value that is packed is range-checked, so oversized amounts revert and are never truncated.
contract StakingRewards {
    /* ========== PACKING ========== */

    // _pool:  extended flag (bit 255) | rewardPerTokenStored (120) | lastUpdateTime (40) | totalSupply (95)
    //         When the flag is set, rewardPerTokenStored is in _perTokenExtended instead.
    //         One slot holds everything a user action changes globally.
    // _clock: paused (bit 168) | periodFinish (40) | rewardRate (128)
    // _users: extended flag (bit 255) | rewards (80) | userRewardPerTokenPaid (80) | balance (95)
    // _extended (used only when the flag is set): rewards (96) | userRewardPerTokenPaid (160)
    uint256 private constant MAX_SUPPLY = (1 << 95) - 1; // also masks supply and balance
    uint256 private constant MAX_PER_TOKEN = (1 << 160) - 1;
    uint256 private constant MAX_REWARDS = (1 << 96) - 1;
    uint256 private constant MAX_RATE = (1 << 128) - 1;
    uint256 private constant MAX_TIME = (1 << 40) - 1;
    uint256 private constant INLINE_MAX = (1 << 80) - 1;
    uint256 private constant INLINE_PER_TOKEN = (1 << 120) - 1;
    uint256 private constant UPDATE_SHIFT = 95;
    uint256 private constant PER_TOKEN_SHIFT = 135;
    uint256 private constant PAID_SHIFT = 95;
    uint256 private constant REWARD_SHIFT = 175;
    uint256 private constant EXTENDED = 1 << 255;
    uint256 private constant FINISH_SHIFT = 128;
    uint256 private constant PAUSED = 1 << 168;

    /* ========== STATE VARIABLES ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    uint256 private _pool;
    uint256 private _clock;
    mapping(address => uint256) private _users;
    mapping(address => uint256) private _extended;
    uint256 private _perTokenExtended;

    bool private transient _entered;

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
        return _clock & PAUSED != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused()) {
            return;
        }
        _clock ^= PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool & MAX_SUPPLY;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account] & MAX_SUPPLY;
    }

    function periodFinish() public view returns (uint256) {
        return (_clock >> FINISH_SHIFT) & MAX_TIME;
    }

    function rewardRate() public view returns (uint256) {
        return _clock & MAX_RATE;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_pool >> UPDATE_SHIFT) & MAX_TIME;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        return _stored(_pool);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (, paid,) = _load(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (,, reward) = _load(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_clock);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 clock = _clock;
        return _perToken(_pool, clock, _applicable(clock));
    }

    function earned(address account) public view returns (uint256) {
        (uint256 word, uint256 paid, uint256 reward) = _load(account);
        return _earned(word & MAX_SUPPLY, rewardPerToken(), paid, reward);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 clock = _clock;
        require(clock & PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 supply, uint256 perToken, uint256 updated) = _update(clock);
        (uint256 word, uint256 paid, uint256 reward) = _load(msg.sender);
        uint256 balance = word & MAX_SUPPLY;
        reward = _earned(balance, perToken, paid, reward);
        require(amount > 0, "Cannot stake 0");
        uint256 newSupply = supply + amount; // checked, as in the original
        bool fits = newSupply <= MAX_SUPPLY;
        if (fits) {
            _writePool(newSupply, updated, perToken);
            unchecked {
                _store(msg.sender, balance + amount, perToken, reward);
            }
        }
        _transferFrom(stakingToken, msg.sender, amount);
        // An oversized stake is refused. If the transfer itself fails, its error comes first.
        if (!fits) _overflow();
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 supply, uint256 perToken, uint256 updated) = _update(_clock);
        (uint256 word, uint256 paid, uint256 reward) = _load(msg.sender);
        uint256 balance = word & MAX_SUPPLY;
        reward = _earned(balance, perToken, paid, reward);
        require(amount > 0, "Cannot withdraw 0");
        // Checked: panics on withdrawing too much. balance <= supply.
        uint256 newBalance = balance - amount;
        unchecked {
            _writePool(supply - amount, updated, perToken);
        }
        _store(msg.sender, newBalance, perToken, reward);
        _transfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (uint256 supply, uint256 perToken, uint256 updated) = _update(_clock);
        (uint256 word, uint256 paid, uint256 reward) = _load(msg.sender);
        uint256 balance = word & MAX_SUPPLY;
        reward = _earned(balance, perToken, paid, reward);
        _writePool(supply, updated, perToken);
        _store(msg.sender, balance, perToken, 0);
        if (reward > 0) {
            _transfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external {
        withdraw(_users[msg.sender] & MAX_SUPPLY);
        getReward();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 clock = _clock;
        (uint256 supply, uint256 perToken, uint256 updated) = _update(clock);
        _writePool(supply, updated, perToken);

        uint256 duration = rewardsDuration;
        uint256 finish = (clock >> FINISH_SHIFT) & MAX_TIME;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (clock & MAX_RATE);
            rate = (reward + leftover) / duration;
        }
        if (rate <= MAX_RATE) _clock = (_clock & ~MAX_RATE) | rate;

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > MAX_RATE || finish > MAX_TIME) _overflow();
        _clock = (_clock & (PAUSED | MAX_RATE)) | (finish << FINISH_SHIFT);
        // Re-read: the token was called since the last write
        uint256 pool = _pool;
        _pool = (pool & ~(MAX_TIME << UPDATE_SHIFT)) | (block.timestamp << UPDATE_SHIFT);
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
        _transfer(IERC20(tokenAddress), owner, tokenAmount);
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

    function _applicable(uint256 clock) private view returns (uint256) {
        uint256 finish = (clock >> FINISH_SHIFT) & MAX_TIME;
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function _stored(uint256 pool) private view returns (uint256) {
        return pool < EXTENDED ? pool >> PER_TOKEN_SHIFT : _perTokenExtended;
    }

    function _perToken(uint256 pool, uint256 clock, uint256 applicable) private view returns (uint256) {
        uint256 supply = pool & MAX_SUPPLY;
        uint256 stored = _stored(pool);
        if (supply == 0) {
            return stored;
        }
        // Cannot overflow: elapsed < 2^40, rate < 2^128, 1e18 < 2^60, stored < 2^160.
        // applicable >= lastUpdateTime always.
        unchecked {
            return stored + ((applicable - ((pool >> UPDATE_SHIFT) & MAX_TIME)) * (clock & MAX_RATE) * 1e18) / supply;
        }
    }

    // Computes the new global values. The caller must store them with _writePool.
    function _update(uint256 clock) private view returns (uint256 supply, uint256 perToken, uint256 updated) {
        uint256 pool = _pool;
        updated = _applicable(clock);
        supply = pool & MAX_SUPPLY;
        perToken = _perToken(pool, clock, updated);
        if (perToken > MAX_PER_TOKEN) _overflow();
    }

    function _writePool(uint256 supply, uint256 updated, uint256 perToken) private {
        if (perToken <= INLINE_PER_TOKEN) {
            _pool = supply | (updated << UPDATE_SHIFT) | (perToken << PER_TOKEN_SHIFT);
        } else {
            _perTokenExtended = perToken;
            _pool = EXTENDED | supply | (updated << UPDATE_SHIFT);
        }
    }

    function _load(address account) private view returns (uint256 word, uint256 paid, uint256 reward) {
        word = _users[account];
        if (word < EXTENDED) {
            paid = (word >> PAID_SHIFT) & INLINE_MAX;
            reward = word >> REWARD_SHIFT;
        } else {
            uint256 extra = _extended[account];
            paid = extra & MAX_PER_TOKEN;
            reward = extra >> 160;
        }
    }

    function _store(address account, uint256 balance, uint256 paid, uint256 reward) private {
        if (paid <= INLINE_MAX && reward <= INLINE_MAX) {
            _users[account] = balance | (paid << PAID_SHIFT) | (reward << REWARD_SHIFT);
        } else {
            if (reward > MAX_REWARDS) _overflow();
            _extended[account] = paid | (reward << 160);
            _users[account] = EXTENDED | balance;
        }
    }

    // Cannot overflow: balance < 2^95, perToken < 2^160, reward < 2^96; perToken >= paid always.
    function _earned(uint256 balance, uint256 perToken, uint256 paid, uint256 reward) private pure returns (uint256) {
        unchecked {
            return (balance * (perToken - paid)) / 1e18 + reward;
        }
    }

    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // OpenZeppelin SafeERC20 behaviour. The call data is built past the free memory pointer.
    function _transfer(IERC20 token, address to, uint256 value) private {
        uint256 data;
        assembly ("memory-safe") {
            data := mload(0x40)
            mstore(data, shl(224, 0xa9059cbb)) // transfer(address,uint256)
            mstore(add(data, 0x04), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 0x24), value)
        }
        _callOptionalReturn(token, data, 0x44);
    }

    function _transferFrom(IERC20 token, address from, uint256 value) private {
        uint256 data;
        assembly ("memory-safe") {
            data := mload(0x40)
            mstore(data, shl(224, 0x23b872dd)) // transferFrom(address,address,uint256)
            mstore(add(data, 0x04), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 0x24), address())
            mstore(add(data, 0x44), value)
        }
        _callOptionalReturn(token, data, 0x64);
    }

    function _callOptionalReturn(IERC20 token, uint256 data, uint256 length) private {
        uint256 size;
        uint256 value;
        bool hasCode;
        bool success;
        assembly ("memory-safe") {
            hasCode := gt(extcodesize(token), 0)
            if hasCode {
                success := call(gas(), token, 0, data, length, 0, 0x20)
                size := returndatasize()
                value := mload(0)
            }
        }
        require(hasCode, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size != 0 && (size < 32 || value != 1)) {
            // Same as abi.decode(returndata, (bool)): malformed data reverts with no reason
            if (size < 32 || value > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(false, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MODIFIERS ========== */

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        _enter();
        _;
        _entered = false;
    }

    function _enter() private {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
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
