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

// OpenZeppelin SafeERC20 (MIT), in assembly. The code-size check only runs when nothing is returned,
// since an account without code returns nothing.
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        bytes4 selector = IERC20.transfer.selector;
        bool success;
        uint256 size;
        uint256 word;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, selector)
            mstore(add(p, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(p, 36), value)
            mstore(0, 0)
            success := call(gas(), token, 0, p, 68, 0, 32)
            size := returndatasize()
            word := mload(0)
        }
        check(token, success, size, word);
    }

    function check(IERC20 token, bool success, uint256 size, uint256 word) private view {
        if (size == 0) {
            // Return data is optional
            require(address(token).code.length > 0, "SafeERC20: call to non-contract");
            require(success, "SafeERC20: low-level call failed");
        } else {
            require(success, "SafeERC20: low-level call failed");
            // Same refusals as abi.decode(returndata, (bool))
            if (size < 32 || word > 1) {
                assembly ("memory-safe") {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

/// Synthetix StakingRewards, with Owned, Pausable, RewardsDistributionRecipient and the re-entry guard merged in.
contract StakingRewards {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    // _state, written by every action: totalSupply (90) | lastUpdateTime (32) | rewardPerTokenStored (133) | wide flag (1)
    // A rewardPerTokenStored too big for its field sets the flag and lives in _widePerToken.
    // _config, only read by user actions: rewardRate (88) | periodFinish (32) | paused (8)
    uint256 private constant MAX_SUPPLY = (1 << 90) - 1;
    uint256 private constant MAX_BALANCE = type(uint96).max;
    uint256 private constant MAX_PER_TOKEN = (1 << 133) - 1;
    uint256 private constant MAX_RATE = type(uint88).max;
    uint256 private constant MAX_TIME = type(uint32).max;
    uint256 private constant UPDATE_SHIFT = 90;
    uint256 private constant PER_TOKEN_SHIFT = 122;
    uint256 private constant FINISH_SHIFT = 88;
    uint256 private constant PAUSED_SHIFT = 120;

    // _account: balance (96) | paid (80) | reward (79) | wide flag (1)
    // When paid or reward is too big for its field, the flag is set and both live in the wide mappings.
    uint256 private constant PAID_SHIFT = 96;
    uint256 private constant REWARD_SHIFT = 176;
    uint256 private constant MAX_PAID = type(uint80).max;
    uint256 private constant MAX_REWARD = (1 << 79) - 1;
    uint256 private constant WIDE = 1 << 255;

    uint256 private constant STAKE = 0;
    uint256 private constant WITHDRAW = 1;
    uint256 private constant CLAIM = 2;
    uint256 private constant EXIT = 3;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private _state;
    uint256 private _config;
    uint256 private _widePerToken;
    mapping(address => uint256) private _account;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideReward;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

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

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _state & MAX_SUPPLY;
    }

    function rewardRate() public view returns (uint256) {
        return _config & MAX_RATE;
    }

    function periodFinish() public view returns (uint256) {
        return (_config >> FINISH_SHIFT) & MAX_TIME;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_state >> UPDATE_SHIFT) & MAX_TIME;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _stored(_state);
    }

    function paused() public view returns (bool) {
        return (_config >> PAUSED_SHIFT) != 0;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _account[account] & MAX_BALANCE;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        (, uint256 paid, ) = _load(_firstArgument());
        return paid;
    }

    function rewards(address) external view returns (uint256) {
        (, , uint256 reward) = _load(_firstArgument());
        return reward;
    }

    /// For getters whose argument is unnamed, as in the original's public mappings. Already validated by the ABI decoder.
    function _firstArgument() private pure returns (address account) {
        assembly ("memory-safe") {
            account := calldataload(4)
        }
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 perToken, ) = _perToken(_state, _config);
        return perToken;
    }

    function earned(address account) external view returns (uint256) {
        (uint256 balance, uint256 paid, uint256 reward) = _load(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _run(STAKE, amount);
    }

    function withdraw(uint256 amount) external {
        _run(WITHDRAW, amount);
    }

    function getReward() external {
        _run(CLAIM, 0);
    }

    function exit() external {
        _run(EXIT, 0);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 config = _config;
        (uint256 state, ) = _accrue(_state, config);
        _state = state;

        uint256 duration = rewardsDuration;
        uint256 finish = (config >> FINISH_SHIFT) & MAX_TIME;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 leftover = (finish - block.timestamp) * (config & MAX_RATE);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // Refuse anything that would not fit, never cut it short
        require(rate <= MAX_RATE && finish <= MAX_TIME, "Provided reward too high");

        // Keep paused, replace the rest
        _config = (config & (uint256(type(uint8).max) << PAUSED_SHIFT)) | rate | (finish << FINISH_SHIFT);
        _state = (state & ~(MAX_TIME << UPDATE_SHIFT)) | (block.timestamp << UPDATE_SHIFT);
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
        _config ^= 1 << PAUSED_SHIFT;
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

    /* ========== INTERNAL ========== */

    function _stored(uint256 state) private view returns (uint256) {
        if (state >> 255 == 0) return state >> PER_TOKEN_SHIFT;
        return _widePerToken;
    }

    /// Reward per token now, and the time it runs up to.
    function _perToken(uint256 state, uint256 config) private view returns (uint256 perToken, uint256 applicable) {
        applicable = (config >> FINISH_SHIFT) & MAX_TIME;
        if (block.timestamp < applicable) applicable = block.timestamp;
        perToken = _stored(state);
        uint256 supply = state & MAX_SUPPLY;
        if (supply != 0) {
            uint256 elapsed = applicable - ((state >> UPDATE_SHIFT) & MAX_TIME);
            uint256 added;
            unchecked {
                // 32 + 88 + 60 bits: cannot overflow
                added = (elapsed * (config & MAX_RATE) * 1e18) / supply;
            }
            perToken += added;
        }
    }

    /// Returns _state brought up to date, for the caller to store, and the new reward per token.
    function _accrue(uint256 state, uint256 config) private returns (uint256, uint256) {
        (uint256 perToken, uint256 applicable) = _perToken(state, config);
        state = (state & MAX_SUPPLY) | (applicable << UPDATE_SHIFT);
        if (perToken <= MAX_PER_TOKEN) {
            state |= perToken << PER_TOKEN_SHIFT;
        } else {
            state |= 1 << 255;
            _widePerToken = perToken;
        }
        return (state, perToken);
    }

    function _load(address account) private view returns (uint256 balance, uint256 paid, uint256 reward) {
        uint256 packed = _account[account];
        balance = packed & MAX_BALANCE;
        if (packed < WIDE) {
            paid = (packed >> PAID_SHIFT) & MAX_PAID;
            reward = packed >> REWARD_SHIFT;
        } else {
            paid = _widePaid[account];
            reward = _wideReward[account];
        }
    }

    /// stake, withdraw, getReward and exit, in assembly. Bit layouts are those of the constants above;
    /// every refusal has the same revert data as the Solidity it replaces.
    function _run(uint256 action, uint256 amount) private {
        address staking = address(stakingToken);
        address reward_ = address(rewardsToken);
        bytes32 stakedTopic = Staked.selector;
        bytes32 withdrawnTopic = Withdrawn.selector;
        bytes32 paidTopic = RewardPaid.selector;
        assembly ("memory-safe") {
            // Error(string)
            function fail(length, first, second) {
                mstore(0, shl(229, 0x461bcd))
                mstore(4, 32)
                mstore(36, length)
                mstore(68, first)
                mstore(100, second)
                revert(0, add(100, mul(32, gt(length, 32))))
            }
            // Panic(0x11): arithmetic overflow
            function panic() {
                mstore(0, shl(224, 0x4e487b71))
                mstore(4, 0x11)
                revert(0, 0x24)
            }
            function mappingSlot(base) -> slot {
                mstore(0, caller())
                mstore(32, base)
                slot := keccak256(0, 64)
            }
            // Stores a wide reward per token if needed; returns _state for the caller to store
            function accrue(config) -> state, perToken {
                state := sload(_state.slot)
                let applicable := and(shr(88, config), 0xffffffff)
                if lt(timestamp(), applicable) { applicable := timestamp() }
                switch slt(state, 0)
                case 0 { perToken := shr(122, state) }
                default { perToken := sload(_widePerToken.slot) }
                let supply := and(state, 0x3ffffffffffffffffffffff)
                if supply {
                    let elapsed := sub(applicable, and(shr(90, state), 0xffffffff))
                    let rate := and(config, 0xffffffffffffffffffffff)
                    let added := div(mul(mul(elapsed, rate), 1000000000000000000), supply)
                    perToken := add(perToken, added)
                    if lt(perToken, added) { panic() }
                }
                state := or(supply, shl(90, applicable))
                switch shr(133, perToken)
                case 0 { state := or(state, shl(122, perToken)) }
                default {
                    state := or(state, shl(255, 1))
                    sstore(_widePerToken.slot, perToken)
                }
            }
            function load(slot) -> bal, paid, reward {
                let packed := sload(slot)
                bal := and(packed, 0xffffffffffffffffffffffff)
                switch slt(packed, 0)
                case 0 {
                    paid := and(shr(96, packed), 0xffffffffffffffffffff)
                    reward := shr(176, packed)
                }
                default {
                    paid := sload(mappingSlot(_widePaid.slot))
                    reward := sload(mappingSlot(_wideReward.slot))
                }
            }
            function store(slot, bal, paid, reward) {
                // paid fits 80 bits and reward 79
                switch or(shr(80, paid), shr(79, reward))
                case 0 { sstore(slot, or(bal, or(shl(96, paid), shl(176, reward)))) }
                default {
                    sstore(slot, or(bal, shl(255, 1)))
                    sstore(mappingSlot(_widePaid.slot), paid)
                    sstore(mappingSlot(_wideReward.slot), reward)
                }
            }
            function settle(slot, perToken) -> bal, reward {
                let paid
                bal, paid, reward := load(slot)
                if bal {
                    let delta := sub(perToken, paid)
                    let product := mul(bal, delta)
                    if iszero(eq(div(product, bal), delta)) { panic() }
                    let added := div(product, 1000000000000000000)
                    reward := add(reward, added)
                    if lt(reward, added) { panic() }
                }
            }
            // The SafeERC20 checks
            function callToken(token, pointer, length) {
                let success := call(gas(), token, 0, pointer, length, 0, 32)
                switch returndatasize()
                case 0 {
                    if iszero(extcodesize(token)) { fail(31, "SafeERC20: call to non-contract", 0) }
                    if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                }
                default {
                    if iszero(success) { fail(32, "SafeERC20: low-level call failed", 0) }
                    let word := mload(0)
                    if or(lt(returndatasize(), 32), gt(word, 1)) { revert(0, 0) }
                    if iszero(word) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }
            function send(token, value) {
                let pointer := mload(0x40)
                mstore(pointer, shl(224, 0xa9059cbb))
                mstore(add(pointer, 4), caller())
                mstore(add(pointer, 36), value)
                callToken(token, pointer, 68)
            }
            function pay(token, reward, topic) {
                send(token, reward)
                mstore(0, reward)
                log2(0, 32, topic, caller())
            }
            // Returns what the caller's account now holds
            function withdraw(amount_, token, topic) -> slot, left, perToken, reward {
                let state
                state, perToken := accrue(sload(_config.slot))
                slot := mappingSlot(_account.slot)
                let bal
                bal, reward := settle(slot, perToken)
                if iszero(amount_) { fail(17, "Cannot withdraw 0", 0) }
                // totalSupply and the bal must both cover the amount
                if or(gt(amount_, and(state, 0x3ffffffffffffffffffffff)), gt(amount_, bal)) { panic() }
                left := sub(bal, amount_)
                store(slot, left, perToken, reward)
                sstore(_state.slot, sub(state, amount_))
                send(token, amount_)
                mstore(0, amount_)
                log2(0, 32, topic, caller())
            }

            // exit reads the bal first, as the original does
            if eq(action, 3) { amount := and(sload(mappingSlot(_account.slot)), 0xffffffffffffffffffffffff) }
            if tload(0) { fail(31, "ReentrancyGuard: reentrant call", 0) }
            switch action
            case 0 {
                let config := sload(_config.slot)
                if shr(120, config) {
                    fail(60, "This action cannot be performed ", "while the contract is paused")
                }
                tstore(0, 1)
                let state, perToken := accrue(config)
                let slot := mappingSlot(_account.slot)
                let bal, reward := settle(slot, perToken)
                if iszero(amount) { fail(14, "Cannot stake 0", 0) }
                let supply := and(state, 0x3ffffffffffffffffffffff)
                if gt(amount, not(supply)) { panic() }
                // Refuse anything that would not fit, never cut it short
                if gt(add(supply, amount), 0x3ffffffffffffffffffffff) { fail(15, "Stake too large", 0) }
                sstore(_state.slot, add(state, amount))
                store(slot, add(bal, amount), perToken, reward)
                let pointer := mload(0x40)
                mstore(pointer, shl(224, 0x23b872dd))
                mstore(add(pointer, 4), caller())
                mstore(add(pointer, 36), address())
                mstore(add(pointer, 68), amount)
                callToken(staking, pointer, 100)
                mstore(0, amount)
                log2(0, 32, stakedTopic, caller())
            }
            case 2 {
                tstore(0, 1)
                let state, perToken := accrue(sload(_config.slot))
                sstore(_state.slot, state)
                let slot := mappingSlot(_account.slot)
                let bal, reward := settle(slot, perToken)
                store(slot, bal, perToken, 0)
                if reward { pay(reward_, reward, paidTopic) }
            }
            default {
                // withdraw (1) and exit (3)
                tstore(0, 1)
                let slot, left, perToken, reward := withdraw(amount, staking, withdrawnTopic)
                // Nothing can have changed the account during the transfer: every user action is locked out
                if and(eq(action, 3), iszero(iszero(reward))) {
                    store(slot, left, perToken, 0)
                    pay(reward_, reward, paidTopic)
                }
            }
            tstore(0, 0)
        }
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
}
