// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard, assembly token calls.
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

contract StakingRewards {
    /* ========== STATE VARIABLES ========== */

    // _global layout, from the low bits:
    //   totalSupply:96 | rewardRate:88 | unused:32 | periodFinish:32 | paused:8
    // _accrual layout: lastUpdateTime:32 | rewardPerTokenStored:224
    // rewardPerTokenStored cannot reach 2^224: the rate is below 2^88 and time below 2^32.
    // Amounts and dates that do not fit are refused.
    uint256 private constant M96 = 0xffffffffffffffffffffffff;
    uint256 private constant M88 = 0xffffffffffffffffffffff;
    uint256 private constant M32 = 0xffffffff;
    uint256 private constant RATE = 96;
    uint256 private constant STORED = 32;
    uint256 private constant FINISH = 216;
    uint256 private constant PAUSED = 248;

    // A user's word, from the low bits: balance:96 | rewards:80 | rewardPerTokenPaid:80
    // If rewards or rewardPerTokenPaid is too big for its field, the paid field holds SPILLED
    // and both values are kept in full in the two _spilled mappings.
    uint256 private constant M80 = 0xffffffffffffffffffff;
    uint256 private constant SPILLED = M80;
    uint256 private constant REWARDS = 96;
    uint256 private constant PAID = 176;

    uint256 private _global;
    uint256 private _accrual;
    mapping(address => uint256) private _users;
    mapping(address => uint256) private _spilledRewards;
    mapping(address => uint256) private _spilledPaid;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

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

    /* ========== MODIFIERS ========== */

    // Transient slot 0 is the re-entry flag.
    modifier nonReentrant() {
        _enter();
        _;
        assembly {
            tstore(0, 0)
        }
    }

    modifier onlyOwner() {
        _onlyOwner();
        _;
    }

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

    function _onlyOwner() private view {
        require(msg.sender == owner, "Only the contract owner may perform this action");
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _global & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account] & M96;
    }

    function rewards(address account) external view returns (uint256 reward) {
        (reward, ) = _account(account, _users[account]);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (, paid) = _account(account, _users[account]);
    }

    function rewardRate() public view returns (uint256) {
        return (_global >> RATE) & M88;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _accrual & M32;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _accrual >> STORED;
    }

    function periodFinish() public view returns (uint256) {
        return (_global >> FINISH) & M32;
    }

    function paused() public view returns (bool) {
        return (_global >> PAUSED) != 0;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_global);
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 g = _global;
        uint256 a = _accrual;
        return (a >> STORED) + _increment(g, a, _applicable(g));
    }

    function earned(address account) external view returns (uint256) {
        uint256 u = _users[account];
        (uint256 reward, uint256 paid) = _account(account, u);
        return ((u & M96) * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== INTERNAL ACCOUNTING ========== */

    function _applicable(uint256 g) private view returns (uint256 t) {
        assembly {
            t := and(shr(FINISH, g), M32)
            if lt(timestamp(), t) { t := timestamp() }
        }
    }

    /// Reward per token added since the last update. Cannot overflow or underflow:
    /// elapsed < 2^32, rate < 2^88, 1e18 < 2^60, and t >= lastUpdateTime.
    function _increment(uint256 g, uint256 a, uint256 t) private pure returns (uint256 inc) {
        assembly {
            let supply := and(g, M96)
            if supply {
                inc := div(
                    mul(mul(sub(t, and(a, M32)), and(shr(RATE, g), M88)), 1000000000000000000),
                    supply
                )
            }
        }
    }

    /// Brings the stored reward per token and lastUpdateTime up to date.
    function _updateGlobal(uint256 g) private returns (uint256 perToken) {
        uint256 t = _applicable(g);
        uint256 a = _accrual;
        unchecked {
            perToken = (a >> STORED) + _increment(g, a, t);
            _accrual = (perToken << STORED) | t;
        }
    }

    /// Unpacks the rewards and rewardPerTokenPaid belonging to an account's word.
    function _account(address account, uint256 u) private view returns (uint256 reward, uint256 paid) {
        paid = u >> PAID;
        if (paid == SPILLED) {
            return (_spilledRewards[account], _spilledPaid[account]);
        }
        reward = (u >> REWARDS) & M80;
    }

    /// Returns the caller's balance, and rewards brought up to date. Nothing is stored.
    function _updateUser(uint256 perToken) private view returns (uint256 balance, uint256 reward) {
        uint256 u = _users[msg.sender];
        uint256 paid;
        (reward, paid) = _account(msg.sender, u);
        balance = u & M96;
        if (perToken != paid) {
            reward += (balance * (perToken - paid)) / 1e18;
        }
    }

    /// Stores the caller's state. rewardPerTokenPaid is always the current value by now.
    function _storeUser(uint256 balance, uint256 reward, uint256 perToken) private {
        if (reward <= M80 && perToken < SPILLED) {
            unchecked {
                _users[msg.sender] = balance | (reward << REWARDS) | (perToken << PAID);
            }
        } else {
            _users[msg.sender] = balance | (SPILLED << PAID);
            _spilledRewards[msg.sender] = reward;
            _spilledPaid[msg.sender] = perToken;
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g = _global;
        require(g >> PAUSED == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        uint256 perToken = _updateGlobal(g);
        uint256 supply = (g & M96) + amount;
        if (supply > M96) _refuseStake(amount);
        unchecked {
            _global = g + amount;
        }
        (uint256 balance, uint256 reward) = _updateUser(perToken);
        unchecked {
            _storeUser(balance + amount, reward, perToken);
        }
        _transferFrom(amount);
        _log(Staked.selector, amount);
    }

    /// Too large to store. Try the transfer first, so a short balance fails as it always did.
    function _refuseStake(uint256 amount) private {
        _transferFrom(amount);
        _overflow();
    }

    function withdraw(uint256 amount) external nonReentrant {
        require(amount > 0, "Cannot withdraw 0");
        uint256 g = _global;
        uint256 perToken = _updateGlobal(g);
        if (amount > (g & M96)) _overflow();
        (uint256 balance, uint256 reward) = _updateUser(perToken);
        if (amount > balance) _overflow();
        unchecked {
            _global = g - amount;
            _storeUser(balance - amount, reward, perToken);
        }
        _transfer(address(stakingToken), msg.sender, amount);
        _log(Withdrawn.selector, amount);
    }

    function getReward() external nonReentrant {
        uint256 perToken = _updateGlobal(_global);
        (uint256 balance, uint256 reward) = _updateUser(perToken);
        _storeUser(balance, 0, perToken);
        if (reward > 0) {
            _transfer(address(rewardsToken), msg.sender, reward);
            _log(RewardPaid.selector, reward);
        }
    }

    function exit() external nonReentrant {
        uint256 g = _global;
        uint256 perToken = _updateGlobal(g);
        (uint256 amount, uint256 reward) = _updateUser(perToken);
        require(amount > 0, "Cannot withdraw 0");
        // A balance is never more than the total supply.
        unchecked {
            _global = g - amount;
        }
        _storeUser(0, reward, perToken);
        _transfer(address(stakingToken), msg.sender, amount);
        _log(Withdrawn.selector, amount);

        if (reward > 0) {
            _storeUser(0, 0, perToken);
            _transfer(address(rewardsToken), msg.sender, reward);
            _log(RewardPaid.selector, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g = _global;
        uint256 perToken = _updateGlobal(g);
        uint256 finish = (g >> FINISH) & M32;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * ((g >> RATE) & M88);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // finish >= block.timestamp, so this also bounds the new lastUpdateTime.
        if (rate > M88 || finish > M32) _overflow();

        _global = (g & (M96 | (uint256(0xff) << PAUSED))) | (rate << RATE) | (finish << FINISH);
        _accrual = (perToken << STORED) | block.timestamp;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused()) {
            return;
        }
        _global ^= uint256(1) << PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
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

    /* ========== TOKEN CALLS AND EVENTS ========== */

    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71)) // Panic(uint256)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /// Logs an event of the form (address indexed user, uint256 value) for the caller.
    function _log(bytes32 topic, uint256 value) private {
        assembly {
            mstore(0, value)
            log2(0, 0x20, topic, caller())
        }
    }

    function _transfer(address token, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0xa9059cbb)) // transfer(address,uint256)
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        _call(token, ptr, 68);
    }

    function _transferFrom(uint256 value) private {
        address token = address(stakingToken);
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, 0x23b872dd)) // transferFrom(address,address,uint256)
            mstore(add(ptr, 4), caller())
            mstore(add(ptr, 36), address())
            mstore(add(ptr, 68), value)
        }
        _call(token, ptr, 100);
    }

    /// OpenZeppelin SafeERC20's checks. The code-size check is only needed when nothing useful came back:
    /// an address without code returns no data, unless it is a precompile (a low address).
    function _call(address token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, ptr, length, 0, 0)
            size := returndatasize()
        }
        if (!success || size == 0 || uint160(token) <= type(uint16).max) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            require(success, "SafeERC20: low-level call failed");
        }
        if (size != 0) {
            assembly {
                returndatacopy(0, 0, mul(32, gt(size, 31)))
                word := mload(0)
                // same refusal as abi.decode(data, (bool))
                if or(lt(size, 32), gt(word, 1)) { revert(0, 0) }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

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
