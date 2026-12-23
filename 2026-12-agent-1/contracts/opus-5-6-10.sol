// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage with an uncompressed fallback; see "STORAGE" below.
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
    /* ========== STORAGE ==========
     *
     * _pool holds the whole pool state. Bits 253-255 are flags in both layouts: paused, locked, wide.
     *
     * Compact layout (wide = 0), used whenever the values fit it exactly:
     *   0 total supply (90) | 90 rewardPerTokenStored (72) | 162 periodFinish - lastUpdateTime (25)
     *   187 periodFinish (32) | 219 period length in days (9) | 228 reward in whole 1e18 units (25)
     *   rewardRate = reward * 1e18 / (days * 86400), checked to be exact when it is written.
     *
     * Wide layout (wide = 1), for everything else:
     *   0 total supply (90) | 90 periodFinish (64) | 154 lastUpdateTime (64)
     *   rewardPerTokenStored and rewardRate are in _wideRewardPerToken and _wideRate.
     *   notifyRewardAmount goes back to the compact layout when it can.
     *
     * Each account has one slot, at not(account):
     *   0 balance (90) | 90 rewards (90) | 180 userRewardPerTokenPaid (75) | 255 wide
     *   If wide, rewards and userRewardPerTokenPaid are in _wideRewards and _widePaid.
     *
     * Balances always fit: stakes that would take the total supply to 2**90 are refused.
     */
    uint256 private constant MASK90 = 0x3ffffffffffffffffffffff;
    uint256 private constant PAUSED = 1 << 253;
    uint256 private constant LOCKED = 1 << 254;
    uint256 private constant WIDE = 1 << 255;

    uint256 private constant STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d; // Staked(address,uint256)
    uint256 private constant WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5; // Withdrawn(address,uint256)
    uint256 private constant REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486; // RewardPaid(address,uint256)

    uint256 private _pool;
    uint256 private _wideRewardPerToken;
    uint256 private _wideRate;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // Immutables rather than constants: the compiler would rebuild constants this long with several opcodes.
    uint256 private immutable MASK = MASK90;
    uint256 private immutable STAKED_TOPIC = STAKED;
    uint256 private immutable WITHDRAWN_TOPIC = WITHDRAWN;
    uint256 private immutable REWARD_PAID_TOPIC = REWARD_PAID;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function paused() public view returns (bool) {
        return _pool & PAUSED != 0;
    }

    function totalSupply() external view returns (uint256) {
        return _pool & MASK90;
    }

    function balanceOf(address account) external view returns (uint256 balance) {
        (balance,,) = _loadUser(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _loadUser(account);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _loadUser(account);
    }

    function periodFinish() public view returns (uint256 finish) {
        (, finish,,) = _loadPool();
    }

    function rewardRate() public view returns (uint256 rate) {
        (,,, rate) = _loadPool();
    }

    function lastUpdateTime() external view returns (uint256 last) {
        (,, last,) = _loadPool();
    }

    function rewardPerTokenStored() external view returns (uint256 stored) {
        (stored,,,) = _loadPool();
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _min(block.timestamp, periodFinish());
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 stored, uint256 finish, uint256 last, uint256 rate) = _loadPool();
        uint256 supply = _pool & MASK90;
        if (supply == 0) {
            return stored;
        }
        return stored + (((_min(block.timestamp, finish) - last) * rate * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _loadUser(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ==========
     *
     * Each has a fast path for the compact layout. Anything unusual (locked, paused, wide layout, a value
     * that would not fit, a bad amount) goes to the slow path, which has written nothing before it starts
     * and repeats the original's checks in the original's order.
     * The fast paths use memory 0x00-0x7f freely and end with stop().
     */

    function stake(uint256 amount) external {
        uint256 mask = MASK;
        uint256 topic = STAKED_TOPIC;
        address token = address(stakingToken);
        uint256 status; // 0 nothing done yet, 1 token call failed, 2 token call succeeded
        assembly {
            let rpt
            let reward
            // --- settle the pool and the caller (same maths as _settle, compact layout only)
            let g := sload(_pool.slot)
            let u := sload(not(caller()))
            let bal := and(u, mask)
            {
                let left := and(shr(187, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(162, g), 0x1ffffff), left)
                let rate := div(mul(shr(228, g), 1000000000000000000), mul(and(shr(219, g), 0x1ff), 86400))
                let inc := div(mul(mul(dt, rate), 1000000000000000000), and(g, mask))
                rpt := add(and(shr(90, g), 0xffffffffffffffffff), inc)
                reward := add(div(mul(bal, sub(rpt, shr(180, u))), 1000000000000000000), and(shr(90, u), mask))
                u := or(or(shr(253, g), shr(255, u)), or(shr(72, rpt), shr(90, reward))) // nonzero: slow path
                g := or(sub(add(g, shl(90, inc)), shl(162, dt)), LOCKED)
            }
            // supply + amount cannot wrap unless amount itself is over 90 bits
            u := or(u, or(shr(90, amount), shr(90, add(and(g, mask), amount))))
            if iszero(or(u, iszero(amount))) {
                sstore(_pool.slot, add(g, amount))
                sstore(not(caller()), or(add(bal, amount), or(shl(90, reward), shl(180, rpt))))
                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                let ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                // a short return leaves the selector's last byte in place, so 1 here is a real `true`
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x60, 0x20, topic, caller())
                    sstore(_pool.slot, xor(sload(_pool.slot), LOCKED)) // reload: admin calls may have changed it
                    stop()
                }
                status := add(1, ok)
            }
        }
        if (status == 0) return _slowStake(amount);
        _checkToken(token, status == 2);
        emit Staked(msg.sender, amount);
        _pool ^= LOCKED;
    }

    function withdraw(uint256 amount) public {
        uint256 mask = MASK;
        uint256 topic = WITHDRAWN_TOPIC;
        address token = address(stakingToken);
        uint256 status; // as in stake
        assembly {
            let rpt
            let reward
            // --- settle the pool and the caller (same maths as _settle, compact layout only)
            let g := sload(_pool.slot)
            let u := sload(not(caller()))
            let bal := and(u, mask)
            {
                let left := and(shr(187, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(162, g), 0x1ffffff), left)
                let rate := div(mul(and(shr(228, g), 0x1ffffff), 1000000000000000000), mul(and(shr(219, g), 0x1ff), 86400))
                let inc := div(mul(mul(dt, rate), 1000000000000000000), and(g, mask))
                rpt := add(and(shr(90, g), 0xffffffffffffffffff), inc)
                reward := add(div(mul(bal, sub(rpt, shr(180, u))), 1000000000000000000), and(shr(90, u), mask))
                u := or(or(shr(254, g), shr(255, u)), or(shr(72, rpt), shr(90, reward))) // nonzero: slow path
                g := or(sub(add(g, shl(90, inc)), shl(162, dt)), LOCKED)
            }
            // u is 0 and amount - 1 < balance: neither zero nor too much
            if gt(lt(sub(amount, 1), bal), u) {
                sstore(_pool.slot, sub(g, amount))
                sstore(not(caller()), or(sub(bal, amount), or(shl(90, reward), shl(180, rpt))))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, topic, caller())
                    sstore(_pool.slot, xor(sload(_pool.slot), LOCKED)) // reload: admin calls may have changed it
                    stop()
                }
                status := add(1, ok)
            }
        }
        if (status == 0) return _slowWithdraw(amount);
        _checkToken(token, status == 2);
        emit Withdrawn(msg.sender, amount);
        _pool ^= LOCKED;
    }

    function getReward() public {
        uint256 mask = MASK;
        uint256 topic = REWARD_PAID_TOPIC;
        address token = address(rewardsToken);
        uint256 status; // as in stake
        uint256 reward;
        assembly {
            let rpt
            // --- settle the pool and the caller (same maths as _settle, compact layout only)
            let g := sload(_pool.slot)
            let u := sload(not(caller()))
            let bal := and(u, mask)
            {
                let left := and(shr(187, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(162, g), 0x1ffffff), left)
                let rate := div(mul(and(shr(228, g), 0x1ffffff), 1000000000000000000), mul(and(shr(219, g), 0x1ff), 86400))
                let inc := div(mul(mul(dt, rate), 1000000000000000000), and(g, mask))
                rpt := add(and(shr(90, g), 0xffffffffffffffffff), inc)
                reward := add(div(mul(bal, sub(rpt, shr(180, u))), 1000000000000000000), and(shr(90, u), mask))
                u := or(or(shr(254, g), shr(255, u)), or(shr(72, rpt), shr(90, reward))) // nonzero: slow path
                g := or(sub(add(g, shl(90, inc)), shl(162, dt)), LOCKED)
            }
            if iszero(u) {
                sstore(not(caller()), or(bal, shl(180, rpt)))
                if iszero(reward) {
                    sstore(_pool.slot, xor(g, LOCKED))
                    stop()
                }
                sstore(_pool.slot, g)
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, topic, caller())
                    sstore(_pool.slot, xor(sload(_pool.slot), LOCKED)) // reload: admin calls may have changed it
                    stop()
                }
                status := add(1, ok)
            }
        }
        if (status == 0) return _slowGetReward();
        _checkToken(token, status == 2);
        emit RewardPaid(msg.sender, reward);
        _pool ^= LOCKED;
    }

    function exit() external {
        uint256 mask = MASK;
        address token = address(stakingToken);
        address token2 = address(rewardsToken);
        uint256 status; // as in stake; 3 and 4 are 1 and 2 for the rewards token, the staking token being done
        uint256 amount;
        uint256 rpt;
        uint256 reward;
        assembly {
            // --- settle the pool and the caller (same maths as _settle, compact layout only)
            let g := sload(_pool.slot)
            let u := sload(not(caller()))
            let bal := and(u, mask)
            {
                let left := and(shr(187, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(162, g), 0x1ffffff), left)
                let rate := div(mul(and(shr(228, g), 0x1ffffff), 1000000000000000000), mul(and(shr(219, g), 0x1ff), 86400))
                let inc := div(mul(mul(dt, rate), 1000000000000000000), and(g, mask))
                rpt := add(and(shr(90, g), 0xffffffffffffffffff), inc)
                reward := add(div(mul(bal, sub(rpt, shr(180, u))), 1000000000000000000), and(shr(90, u), mask))
                u := or(or(shr(254, g), shr(255, u)), or(shr(72, rpt), shr(90, reward))) // nonzero: slow path
                g := or(sub(add(g, shl(90, inc)), shl(162, dt)), LOCKED)
            }
            amount := bal
            if gt(iszero(u), iszero(bal)) {
                sstore(_pool.slot, sub(g, bal))
                sstore(not(caller()), or(shl(90, reward), shl(180, rpt)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, bal)
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if and(ok, eq(mload(0x00), 1)) {
                    log2(0x40, 0x20, WITHDRAWN, caller())
                    if iszero(reward) {
                        sstore(_pool.slot, xor(sload(_pool.slot), LOCKED)) // reload: admin calls may have changed it
                        stop()
                    }
                    sstore(not(caller()), shl(180, rpt))
                    mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                    mstore(0x20, caller())
                    mstore(0x40, reward)
                    let ok2 := call(gas(), token2, 0, 0x1c, 0x44, 0x00, 0x20)
                    if and(ok2, eq(mload(0x00), 1)) {
                        log2(0x40, 0x20, REWARD_PAID, caller())
                        sstore(_pool.slot, xor(sload(_pool.slot), LOCKED)) // reload: admin calls may have changed it
                        stop()
                    }
                    status := add(3, ok2)
                }
                if iszero(status) { status := add(1, ok) }
            }
        }
        if (status == 0) {
            _slowWithdraw(amount);
            return _slowGetReward();
        }
        if (status < 3) {
            _checkToken(token, status == 2);
            emit Withdrawn(msg.sender, amount);
            _storeUser(0, 0, rpt);
            if (reward > 0) {
                _callToken(token2, abi.encodeCall(IERC20.transfer, (msg.sender, reward)));
                emit RewardPaid(msg.sender, reward);
            }
        } else {
            _checkToken(token2, status == 4);
            emit RewardPaid(msg.sender, reward);
        }
        _pool ^= LOCKED;
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 stored = rewardPerToken();
        (, uint256 finish,, uint256 rate) = _loadPool();
        uint256 duration = rewardsDuration;

        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rate;
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(reward <= MASK90, "Provided reward too high");

        _storeNewPeriod(stored, rate, duration);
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
        _callToken(tokenAddress, abi.encodeCall(IERC20.transfer, (owner, tokenAmount)));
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

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused()) {
            return;
        }
        _pool ^= PAUSED;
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

    /* ========== SLOW PATHS ========== */

    function _slowStake(uint256 amount) private {
        _lock();
        require(_pool & PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 balance, uint256 reward, uint256 paid) = _settle();
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (_pool & MASK90) + amount;
        bool tooBig = supply > MASK90;
        if (!tooBig) {
            _pool += amount;
            _storeUser(balance + amount, reward, paid);
        }
        _callToken(address(stakingToken), abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
        // Checked only now so that a stake the token itself refuses fails with the token's error.
        if (tooBig) _overflow();
        emit Staked(msg.sender, amount);
        _pool ^= LOCKED;
    }

    function _slowWithdraw(uint256 amount) private {
        _lock();
        (uint256 balance, uint256 reward, uint256 paid) = _settle();
        require(amount > 0, "Cannot withdraw 0");
        _storeUser(balance - amount, reward, paid); // balance <= total supply
        _pool -= amount;
        _callToken(address(stakingToken), abi.encodeCall(IERC20.transfer, (msg.sender, amount)));
        emit Withdrawn(msg.sender, amount);
        _pool ^= LOCKED;
    }

    function _slowGetReward() private {
        _lock();
        (uint256 balance, uint256 reward, uint256 paid) = _settle();
        _storeUser(balance, 0, paid);
        if (reward > 0) {
            _callToken(address(rewardsToken), abi.encodeCall(IERC20.transfer, (msg.sender, reward)));
            emit RewardPaid(msg.sender, reward);
        }
        _pool ^= LOCKED;
    }

    function _lock() private {
        uint256 g = _pool;
        require(g & LOCKED == 0, "ReentrancyGuard: reentrant call");
        _pool = g | LOCKED;
    }

    /// Brings the pool up to date in the wide layout. Returns the caller's updated state, which the caller must store.
    function _settle() private returns (uint256 balance, uint256 reward, uint256 stored) {
        stored = rewardPerToken();
        reward = earned(msg.sender);
        (balance,,) = _loadUser(msg.sender);
        (, uint256 finish,, uint256 rate) = _loadPool();
        _storeWide(stored, finish, _min(block.timestamp, finish), rate);
    }

    /* ========== STORAGE ACCESS ========== */

    function _loadPool() private view returns (uint256 stored, uint256 finish, uint256 last, uint256 rate) {
        uint256 g = _pool;
        if (g & WIDE != 0) {
            return (_wideRewardPerToken, uint64(g >> 90), uint64(g >> 154), _wideRate);
        }
        stored = uint72(g >> 90);
        finish = uint32(g >> 187);
        last = finish - ((g >> 162) & 0x1ffffff);
        uint256 numDays = (g >> 219) & 0x1ff;
        if (numDays != 0) rate = ((g >> 228) & 0x1ffffff) * 1e18 / (numDays * 1 days);
    }

    function _storeWide(uint256 stored, uint256 finish, uint256 last, uint256 rate) private {
        if (finish > type(uint64).max) _overflow();
        _wideRewardPerToken = stored;
        _wideRate = rate;
        _pool = (_pool & (PAUSED | LOCKED | MASK90)) | WIDE | (finish << 90) | (last << 154);
    }

    /// Starts a reward period now, in the compact layout if every value survives it exactly.
    function _storeNewPeriod(uint256 stored, uint256 rate, uint256 duration) private {
        uint256 finish = block.timestamp + duration;
        if (
            stored <= type(uint72).max && finish <= type(uint32).max && duration <= 0x1ffffff && duration % 1 days == 0
                && rate <= type(uint128).max
        ) {
            uint256 whole = (rate * duration + 1e18 - 1) / 1e18;
            if (whole <= 0x1ffffff && whole * 1e18 / duration == rate) {
                _pool = (_pool & (PAUSED | LOCKED | MASK90)) | (stored << 90) | (duration << 162) | (finish << 187)
                    | ((duration / 1 days) << 219) | (whole << 228);
                return;
            }
        }
        _storeWide(stored, finish, block.timestamp, rate);
    }

    function _loadUser(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 u;
        assembly ("memory-safe") {
            u := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        balance = u & MASK90;
        if (u & WIDE != 0) return (balance, _wideRewards[account], _widePaid[account]);
        reward = (u >> 90) & MASK90;
        paid = u >> 180;
    }

    /// `balance` must fit in 90 bits, which the cap on the total supply ensures.
    function _storeUser(uint256 balance, uint256 reward, uint256 paid) private {
        uint256 u = balance;
        if (reward <= MASK90 && paid >> 75 == 0) {
            u |= (reward << 90) | (paid << 180);
        } else {
            u |= WIDE;
            _wideRewards[msg.sender] = reward;
            _widePaid[msg.sender] = paid;
        }
        assembly ("memory-safe") {
            sstore(not(caller()), u)
        }
    }

    /* ========== HELPERS ========== */

    function _min(uint256 a, uint256 b) private pure returns (uint256) {
        return a < b ? a : b;
    }

    /// Panic(0x11), as checked arithmetic does
    function _overflow() private pure {
        assembly ("memory-safe") {
            mstore(0x00, 0x4e487b71)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    function _callToken(address token, bytes memory data) private {
        (bool success,) = token.call(data);
        _checkToken(token, success);
    }

    /// OpenZeppelin SafeERC20's checks on the call just made. Resets the memory the fast paths overwrote.
    function _checkToken(address token, bool success) private view {
        uint256 size;
        uint256 word;
        assembly {
            size := returndatasize()
            if gt(size, 0x1f) {
                returndatacopy(0x00, 0x00, 0x20)
                word := mload(0x00)
            }
            mstore(0x40, 0x80)
            mstore(0x60, 0)
        }
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (size > 0) {
            // Return data is optional
            if (size < 32 || word > 1) revert();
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
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
}
