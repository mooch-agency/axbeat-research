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

// Single flattened contract. Behaviour follows Synthetix StakingRewards and OpenZeppelin SafeERC20 / ReentrancyGuard (MIT).
//
// Storage packing:
//   _period: rewardRate (96 bits) | periodFinish (32) | paused (1)            -- only read by user actions
//   _pool:   totalSupply (90 bits) | lastUpdateTime (32) | rewardPerTokenStored (134)
// If rewardPerTokenStored does not fit, its field holds the maximum as a marker and the value is in _widePool.
//   _user:   balance (90 bits) | rewards (88) | userRewardPerTokenPaid (78)
// If a user's rewards or paid value does not fit, the paid field holds its maximum as a marker and both
// values live in full-width mappings. Amounts that exceed the other fields are refused.
contract StakingRewards {
    /* ========== STATE VARIABLES ========== */

    uint256 private constant MAX_SUPPLY = (1 << 90) - 1;
    uint256 private constant MAX_RATE = (1 << 96) - 1;
    uint256 private constant MAX_TIME = (1 << 32) - 1;
    // _period
    uint256 private constant FINISH_AT = 96;
    uint256 private constant PAUSED_BIT = 1 << 128;
    // _pool
    uint256 private constant LAST_AT = 90;
    uint256 private constant STORED_AT = 122;
    uint256 private constant WIDE_STORED = (1 << 134) - 1;
    // _user
    uint256 private constant MAX_REWARD = (1 << 88) - 1;
    uint256 private constant WIDE = (1 << 78) - 1;
    uint256 private constant REWARD_AT = 90;
    uint256 private constant PAID_AT = 178;

    uint256 private _period; // slot 0
    uint256 private _pool; // slot 1
    uint256 private _widePool; // slot 2
    mapping(address => uint256) private _user;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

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
        return _period & PAUSED_BIT != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused()) {
            return;
        }
        _period ^= PAUSED_BIT;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool & MAX_SUPPLY;
    }

    function rewardRate() public view returns (uint256) {
        return _period & MAX_RATE;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_pool >> LAST_AT) & MAX_TIME;
    }

    function periodFinish() public view returns (uint256) {
        return (_period >> FINISH_AT) & MAX_TIME;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        uint256 stored = _pool >> STORED_AT;
        return stored == WIDE_STORED ? _widePool : stored;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _user[account] & MAX_SUPPLY;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        (, , uint256 paid) = _load(_argument());
        return paid;
    }

    function rewards(address) external view returns (uint256) {
        (, uint256 reward, ) = _load(_argument());
        return reward;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_period);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 pool = _pool;
        uint256 supply = pool & MAX_SUPPLY;
        uint256 stored = rewardPerTokenStored();
        if (supply == 0) {
            return stored;
        }
        uint256 period = _period;
        return stored
            + ((_applicable(period) - ((pool >> LAST_AT) & MAX_TIME)) * (period & MAX_RATE) * 1e18) / supply;
    }

    function earned(address account) external view returns (uint256) {
        (uint256 bal, uint256 reward, uint256 paid) = _load(account);
        return (bal * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 period = _period;
        require(period & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        (uint256 pool, uint256 rpt) = _update(period);
        (uint256 slot, uint256 bal, uint256 reward) = _accrue(rpt);

        uint256 supply = (pool & MAX_SUPPLY) + amount;
        if (supply > MAX_SUPPLY) {
            // Too large to record. Fail as the token would, or else refuse.
            _pull(amount);
            _overflow();
        }
        unchecked {
            // Neither field can carry: bal + amount <= supply <= MAX_SUPPLY
            _pool = pool + amount;
            _save(slot, bal + amount, reward, rpt);
        }
        _pull(amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        require(amount > 0, "Cannot withdraw 0");
        (uint256 pool, uint256 rpt) = _update(_period);
        (uint256 slot, uint256 bal, uint256 reward) = _accrue(rpt);

        // Checked: both the total and the caller's balance must cover the amount
        if (amount > (pool & MAX_SUPPLY)) _overflow();
        bal -= amount;
        unchecked {
            _pool = pool - amount;
        }
        _save(slot, bal, reward, rpt);
        _push(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (uint256 pool, uint256 rpt) = _update(_period);
        (uint256 slot, uint256 bal, uint256 reward) = _accrue(rpt);
        _pool = pool;
        _save(slot, bal, 0, rpt);
        _pay(reward);
    }

    function exit() external nonReentrant {
        (uint256 pool, uint256 rpt) = _update(_period);
        (uint256 slot, uint256 bal, uint256 reward) = _accrue(rpt);
        require(bal > 0, "Cannot withdraw 0");

        unchecked {
            // bal <= total supply
            _pool = pool - bal;
        }
        _save(slot, 0, reward, rpt);
        _push(stakingToken, msg.sender, bal);
        emit Withdrawn(msg.sender, bal);

        // As a following getReward(): read the stored value again, then clear the reward
        _save(slot, 0, 0, rewardPerTokenStored());
        _pay(reward);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 period = _period;
        (uint256 pool, ) = _update(period);
        uint256 finish = (period >> FINISH_AT) & MAX_TIME;
        uint256 duration = rewardsDuration;

        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 leftover = (finish - block.timestamp) * (period & MAX_RATE);
            rate = (reward + leftover) / duration;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > MAX_RATE || finish > MAX_TIME) _overflow();

        _period = (period & PAUSED_BIT) | rate | (finish << FINISH_AT);
        _pool = (pool & ~(MAX_TIME << LAST_AT)) | (block.timestamp << LAST_AT);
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
        _push(IERC20(tokenAddress), owner, tokenAmount);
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

    /// The address argument of a getter whose parameter is unnamed, as in a public mapping
    function _argument() private pure returns (address account) {
        assembly ("memory-safe") {
            account := calldataload(4)
        }
    }

    function _applicable(uint256 period) private view returns (uint256 time) {
        time = (period >> FINISH_AT) & MAX_TIME;
        if (block.timestamp < time) time = block.timestamp;
    }

    /// Returns rewardPerToken and the new _pool word, which the caller must store. Same arithmetic as
    /// rewardPerToken(). Slot 1 is _pool and slot 2 is _widePool.
    function _update(uint256 period) private returns (uint256 pool, uint256 rpt) {
        assembly ("memory-safe") {
            let time := and(shr(96, period), 0xffffffff)
            if lt(timestamp(), time) { time := timestamp() }
            let old := sload(1)
            let supply := and(old, 0x3ffffffffffffffffffffff)
            let field := shr(122, old)
            let marker := 0x3fffffffffffffffffffffffffffffffff
            rpt := field
            if eq(field, marker) { rpt := sload(2) }
            if supply {
                // time >= lastUpdateTime, and 32 + 96 + 60 bits cannot overflow
                let elapsed := sub(time, and(shr(90, old), 0xffffffff))
                let increase := div(mul(mul(elapsed, and(period, 0xffffffffffffffffffffffff)), 1000000000000000000), supply)
                if increase {
                    rpt := add(rpt, increase)
                    if lt(rpt, increase) {
                        mstore(0, shl(224, 0x4e487b71))
                        mstore(4, 0x11)
                        revert(0, 0x24)
                    }
                    field := rpt
                    if iszero(lt(rpt, marker)) {
                        field := marker
                        sstore(2, rpt)
                    }
                }
            }
            pool := or(supply, or(shl(90, time), shl(122, field)))
        }
    }

    function _load(address account) private view returns (uint256 bal, uint256 reward, uint256 paid) {
        uint256 u = _user[account];
        bal = u & MAX_SUPPLY;
        paid = u >> PAID_AT;
        if (paid == WIDE) {
            paid = _widePaid[account];
            reward = _wideRewards[account];
        } else {
            reward = (u >> REWARD_AT) & MAX_REWARD;
        }
    }

    /// The caller's storage slot, balance, and reward earned up to rpt. Slot 3 is the _user mapping.
    function _accrue(uint256 rpt) private view returns (uint256 slot, uint256 bal, uint256 reward) {
        uint256 paid;
        assembly ("memory-safe") {
            mstore(0, caller())
            mstore(32, 3)
            slot := keccak256(0, 64)
            let u := sload(slot)
            bal := and(u, 0x3ffffffffffffffffffffff)
            reward := and(shr(90, u), 0xffffffffffffffffffffff)
            paid := shr(178, u)
        }
        if (paid == WIDE) {
            paid = _widePaid[msg.sender];
            reward = _wideRewards[msg.sender];
        }
        uint256 delta;
        unchecked {
            // rewardPerToken never decreases
            delta = rpt - paid;
        }
        uint256 product = bal * delta;
        unchecked {
            // Only a wide reward is large enough to overflow this
            uint256 total = product / 1e18 + reward;
            if (total < reward) _overflow();
            reward = total;
        }
    }

    function _save(uint256 slot, uint256 bal, uint256 reward, uint256 paid) private {
        if (paid < WIDE && reward <= MAX_REWARD) {
            assembly ("memory-safe") {
                sstore(slot, or(bal, or(shl(90, reward), shl(178, paid))))
            }
        } else {
            _saveWide(slot, bal, reward, paid);
        }
    }

    function _saveWide(uint256 slot, uint256 balance, uint256 reward, uint256 paid) private {
        uint256 u = balance | (WIDE << PAID_AT);
        assembly ("memory-safe") {
            sstore(slot, u)
        }
        _widePaid[msg.sender] = paid;
        _wideRewards[msg.sender] = reward;
    }

    function _pay(uint256 reward) private {
        if (reward > 0) {
            _push(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _pull(uint256 amount) private {
        IERC20 token = stakingToken;
        bool success;
        uint256 length;
        uint256 value;
        assembly ("memory-safe") {
            let free := mload(0x40)
            mstore(0, shl(224, 0x23b872dd))
            mstore(4, caller())
            mstore(36, address())
            mstore(68, amount)
            success := call(gas(), token, 0, 0, 100, 0, 32)
            length := returndatasize()
            value := mload(0)
            mstore(0x40, free)
            mstore(0x60, 0)
        }
        if (!success || length < 32 || value != 1) _checkReply(token, success, length, value);
    }

    function _push(IERC20 token, address to, uint256 amount) private {
        bool success;
        uint256 length;
        uint256 value;
        assembly ("memory-safe") {
            let free := mload(0x40)
            mstore(0, shl(224, 0xa9059cbb))
            mstore(4, and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(36, amount)
            success := call(gas(), token, 0, 0, 68, 0, 32)
            length := returndatasize()
            value := mload(0)
            mstore(0x40, free)
        }
        if (!success || length < 32 || value != 1) _checkReply(token, success, length, value);
    }

    /// SafeERC20's checks, for any reply that is not a plain `true`
    function _checkReply(IERC20 token, bool success, uint256 length, uint256 value) private view {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (length > 0) {
            // Same refusals as abi.decode(returndata, (bool))
            if (length < 32 || value > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(value == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MODIFIERS ========== */

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
        _;
        _entered = false;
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
