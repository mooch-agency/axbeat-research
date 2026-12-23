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

// Gas-optimised: one contract, packed storage with a full-width fallback, transient re-entry guard.
contract StakingRewards {
    /* ========== STORAGE ========== */

    // _global: totalSupply (bits 0-95) | lastUpdateTime (96-135) | rewardPerTokenStored (136-255)
    uint256 private _global;
    // _period: rewardRate (bits 0-127) | periodFinish (128-191) | paused (192)
    uint256 private _period;
    // _account: balance (bits 0-95) | rewards (96-175) | userRewardPerTokenPaid (176-255)
    mapping(address => uint256) private _account;

    // Full-width values, used only when the packed field holds its all-ones marker.
    uint256 private _wideRewardPerToken;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant MAX_SUPPLY = type(uint96).max;
    uint256 private constant MAX_REWARDS = type(uint80).max;
    uint256 private constant WIDE_PAID = type(uint80).max;
    uint256 private constant WIDE_RPT = type(uint120).max;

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
        rewardsDuration = 7 days;
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return uint96(_global);
    }

    function balanceOf(address account) external view returns (uint256) {
        return uint96(_account[account]);
    }

    function paused() external view returns (bool) {
        return _period >> 192 != 0;
    }

    function periodFinish() public view returns (uint256) {
        return uint64(_period >> 128);
    }

    function rewardRate() public view returns (uint256) {
        return uint128(_period);
    }

    function lastUpdateTime() external view returns (uint256) {
        return uint40(_global >> 96);
    }

    function rewardPerTokenStored() external view returns (uint256 stored) {
        stored = _global >> 136;
        if (stored == WIDE_RPT) stored = _wideRewardPerToken;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        paid = _account[account] >> 176;
        if (paid == WIDE_PAID) paid = _widePaid[account];
    }

    function rewards(address account) external view returns (uint256) {
        uint256 data = _account[account];
        if (data >> 176 == WIDE_PAID) return _wideRewards[account];
        return uint80(data >> 96);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 current) {
        (, current,) = _current(_global, _period);
    }

    function earned(address account) external view returns (uint256 reward) {
        (, uint256 current,) = _current(_global, _period);
        (, reward) = _earned(account, current);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 period = _period;
        require(period >> 192 == 0, "This action cannot be performed while the contract is paused");
        (uint256 supply, uint256 current, uint256 time, uint256 slot, uint256 bal, uint256 reward) =
            _load(period);
        require(amount > 0, "Cannot stake 0");
        uint256 newSupply = supply + amount;
        if (newSupply > MAX_SUPPLY) {
            // Let the token refuse first, as it would have; never store a cut-short amount.
            _transferFrom(amount);
            revert("Stake too large");
        }
        unchecked {
            // balance <= supply, so neither can exceed MAX_SUPPLY
            bal += amount;
        }
        _save(newSupply, current, time, slot, bal, reward);
        _transferFrom(amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _withdraw(amount);
        _leave();
    }

    /// Takes the re-entry guard and leaves it held: the caller must call _leave.
    function _withdraw(uint256 amount) private returns (uint256 slot, uint256 reward) {
        _enter();
        (uint256 supply, uint256 current, uint256 time, uint256 _slot, uint256 bal, uint256 _reward) =
            _load(_period);
        require(amount > 0, "Cannot withdraw 0");
        supply -= amount;
        bal -= amount;
        _save(supply, current, time, _slot, bal, _reward);
        _transfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        return (_slot, _reward);
    }

    function getReward() public {
        _enter();
        (uint256 supply, uint256 current, uint256 time, uint256 slot, uint256 bal, uint256 reward) =
            _load(_period);
        _save(supply, current, time, slot, bal, 0);
        _pay(reward);
        _leave();
    }

    function exit() external {
        // Nothing can touch this account while the guard is held, and withdraw has just
        // brought it up to date, so only the stored reward is left to pay.
        (uint256 slot, uint256 reward) = _withdraw(uint96(_account[msg.sender]));
        if (reward > 0) {
            uint256 data;
            assembly ("memory-safe") {
                data := sload(slot)
            }
            if (data >> 176 == WIDE_PAID) {
                _wideRewards[msg.sender] = 0;
            } else {
                data &= ~(MAX_REWARDS << 96);
                assembly ("memory-safe") {
                    sstore(slot, data)
                }
            }
            _pay(reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 period = _period;
        (uint256 supply, uint256 current, uint256 time) = _current(_global, period);
        _storeGlobal(supply, current, time);

        uint256 finish = uint64(period >> 128);
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * uint128(period);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        require(rate <= type(uint128).max && finish <= type(uint64).max, "Reward values too large");
        _storeGlobal(supply, current, block.timestamp);
        // the paused flag is re-read so that the external call above cannot leave it stale
        _period = rate | (finish << 128) | ((_period >> 192) << 192);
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 period = _period;
        if (_paused == (period >> 192 != 0)) {
            return;
        }
        _period = period ^ (1 << 192);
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    /* ========== INTERNAL ========== */

    // Re-entry guard in transient storage.
    function _enter() private {
        uint256 entered;
        assembly ("memory-safe") {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly ("memory-safe") {
            tstore(0, 1)
        }
    }

    function _leave() private {
        assembly ("memory-safe") {
            tstore(0, 0)
        }
    }

    /// Total supply, up-to-date reward per token, and the time it is up to date to.
    function _current(uint256 global, uint256 period)
        private
        view
        returns (uint256 supply, uint256 current, uint256 time)
    {
        supply = uint96(global);
        current = global >> 136;
        if (current == WIDE_RPT) current = _wideRewardPerToken;
        time = uint64(period >> 128);
        if (block.timestamp < time) time = block.timestamp;
        if (supply != 0) {
            uint256 elapsed = time - uint40(global >> 96);
            uint256 increase;
            unchecked {
                // elapsed < 2^64, rate < 2^128, 1e18 < 2^60: cannot overflow
                increase = (elapsed * uint128(period) * 1e18) / supply;
            }
            current += increase;
        }
    }

    function _earned(address account, uint256 current) private view returns (uint256 balance, uint256 reward) {
        uint256 data;
        assembly ("memory-safe") {
            mstore(0x00, account)
            mstore(0x20, _account.slot)
            data := sload(keccak256(0x00, 0x40))
        }
        uint256 paid = data >> 176;
        unchecked {
            balance = data & MAX_SUPPLY;
        }
        if (paid == WIDE_PAID) {
            paid = _widePaid[account];
            reward = _wideRewards[account];
        } else {
            reward = (data >> 96) & MAX_REWARDS;
        }
        reward = (balance * (current - paid)) / 1e18 + reward;
    }

    /// _current and _earned for the caller, in one pass.
    function _load(uint256 period)
        private
        view
        returns (uint256 supply, uint256 current, uint256 time, uint256 slot, uint256 bal, uint256 reward)
    {
        assembly ("memory-safe") {
            function panic() {
                mstore(0x00, shl(224, 0x4e487b71))
                mstore(0x04, 0x11)
                revert(0x00, 0x24)
            }
            let global := sload(_global.slot)
            supply := and(global, 0xffffffffffffffffffffffff)
            current := shr(136, global)
            // WIDE_RPT
            if eq(current, 0xffffffffffffffffffffffffffffff) { current := sload(_wideRewardPerToken.slot) }
            time := and(shr(128, period), 0xffffffffffffffff)
            if lt(timestamp(), time) { time := timestamp() }
            if supply {
                let elapsed := sub(time, and(shr(96, global), 0xffffffffff))
                let before := current
                current := add(
                    before,
                    div(mul(mul(elapsed, and(period, 0xffffffffffffffffffffffffffffffff)), 1000000000000000000), supply)
                )
                if lt(current, before) { panic() }
            }

            mstore(0x00, caller())
            mstore(0x20, _account.slot)
            slot := keccak256(0x00, 0x40)
            let data := sload(slot)
            bal := and(data, 0xffffffffffffffffffffffff)
            let paid := shr(176, data)
            switch eq(paid, 0xffffffffffffffffffff)
            case 0 { reward := and(shr(96, data), 0xffffffffffffffffffff) }
            default {
                mstore(0x20, _widePaid.slot)
                paid := sload(keccak256(0x00, 0x40))
                mstore(0x20, _wideRewards.slot)
                reward := sload(keccak256(0x00, 0x40))
            }
            if gt(paid, current) { panic() }
            let delta := sub(current, paid)
            let product := mul(bal, delta)
            if bal { if iszero(eq(div(product, bal), delta)) { panic() } }
            let total := add(div(product, 1000000000000000000), reward)
            if lt(total, reward) { panic() }
            reward := total
        }
    }

    /// _storeGlobal and _storeAccount for the caller, in one pass.
    function _save(uint256 supply, uint256 current, uint256 time, uint256 slot, uint256 bal, uint256 reward)
        private
    {
        assembly ("memory-safe") {
            let stored := current
            if iszero(lt(current, 0xffffffffffffffffffffffffffffff)) {
                sstore(_wideRewardPerToken.slot, current)
                stored := 0xffffffffffffffffffffffffffffff
            }
            sstore(_global.slot, or(supply, or(shl(96, time), shl(136, stored))))

            switch and(lt(current, 0xffffffffffffffffffff), iszero(gt(reward, 0xffffffffffffffffffff)))
            case 0 {
                mstore(0x00, caller())
                mstore(0x20, _widePaid.slot)
                sstore(keccak256(0x00, 0x40), current)
                mstore(0x20, _wideRewards.slot)
                sstore(keccak256(0x00, 0x40), reward)
                sstore(slot, or(bal, shl(176, 0xffffffffffffffffffff)))
            }
            default { sstore(slot, or(bal, or(shl(96, reward), shl(176, current)))) }
        }
    }

    function _storeGlobal(uint256 supply, uint256 current, uint256 time) private {
        if (current >= WIDE_RPT) {
            _wideRewardPerToken = current;
            current = WIDE_RPT;
        }
        _global = supply | (time << 96) | (current << 136);
    }

    function _pay(uint256 reward) private {
        if (reward > 0) {
            _transfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    // The two token calls below behave as OpenZeppelin SafeERC20 does.
    function _transfer(IERC20 token, address to, uint256 value) private {
        bytes4 selector = IERC20.transfer.selector;
        bool success;
        uint256 result;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 0x04), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 0x24), value)
            success := call(gas(), token, 0, ptr, 0x44, 0x00, 0x20)
            result := mload(0x00)
        }
        _checkCall(token, success, result);
    }

    function _transferFrom(uint256 value) private {
        IERC20 token = stakingToken;
        bytes4 selector = IERC20.transferFrom.selector;
        bool success;
        uint256 result;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 0x04), caller())
            mstore(add(ptr, 0x24), address())
            mstore(add(ptr, 0x44), value)
            success := call(gas(), token, 0, ptr, 0x64, 0x00, 0x20)
            result := mload(0x00)
        }
        _checkCall(token, success, result);
    }

    function _checkCall(IERC20 token, bool success, uint256 result) private view {
        uint256 size;
        assembly ("memory-safe") {
            size := returndatasize()
        }
        // A call to an address with no code succeeds and returns nothing.
        if (size == 0) require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size != 0) {
            // as abi.decode(returndata, (bool))
            if (size < 32 || result > 1) {
                assembly ("memory-safe") {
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
    event PauseChanged(bool isPaused);
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}
