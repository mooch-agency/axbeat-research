// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is a bit in the packed pool word.
//
// Storage design. The normal case needs one word for the pool and one word per user:
//   pool (slot 0):  total supply 90 | reward 24 | days 9 | periodFinish 32 | remaining 26 | wide 1 | entered 1 | rewardPerToken 73
//   user (slot ~a): balance 90 | spare 2 | wide 1 | rewards 90 | rewardPerTokenPaid 73
// remaining = periodFinish - lastUpdateTime, and rewardRate = reward * 1e18 / (days * 1 days), used only when that is exact.
// Any value that doesn't fit (or a paused pool) sets the "wide" bit and is kept in full uint256 slots instead,
// so nothing is ever rounded or cut short. The assembly fast paths handle only the packed, valid case; everything
// else, including every refusal, goes to the plain checked Solidity in the _slow functions.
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

// Base contract that comes first, so the hot word sits at storage slot 0
abstract contract PoolWord {
    uint256 internal _pool;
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
    bool public paused;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused) {
            return;
        }

        // Set our paused state.
        paused = _paused;

        // If applicable, set the last pause time.
        if (paused) {
            lastPauseTime = block.timestamp;
        }

        _pauseChanged();

        // Let everyone know that our pause state has changed.
        emit PauseChanged(paused);
    }

    function _pauseChanged() internal virtual;

    event PauseChanged(bool isPaused);
}

contract StakingRewards is PoolWord, RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant ENTERED = 1 << 73;
    uint256 private constant POOL_WIDE = 1 << 74;
    uint256 private constant USER_WIDE = 1 << 163;

    struct Pool {
        uint256 totalSupply;
        uint256 rewardPerTokenStored;
        uint256 rewardRate;
        uint256 lastUpdateTime;
        uint256 periodFinish;
        bool entered;
    }

    struct User {
        uint256 balance;
        uint256 rewards;
        uint256 paid;
    }

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // Used only while the matching wide bit is set
    uint256 private _wideTotalSupply;
    uint256 private _wideRewardPerToken;
    uint256 private _wideRewardRate;
    uint256 private _wideLastUpdateTime;
    uint256 private _widePeriodFinish;
    mapping(address => User) private _wideUsers;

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
        return _loadPool().totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadUser(account).balance;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadUser(account).rewards;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _loadUser(account).paid;
    }

    function periodFinish() public view returns (uint256) {
        return _loadPool().periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _loadPool().rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _loadPool().lastUpdateTime;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _loadPool().rewardPerTokenStored;
    }

    function lastTimeRewardApplicable() external view returns (uint256) {
        return _applicable(_loadPool());
    }

    function rewardPerToken() external view returns (uint256) {
        return _rewardPerToken(_loadPool());
    }

    function earned(address account) external view returns (uint256) {
        return _earned(_loadUser(account), _rewardPerToken(_loadPool()));
    }

    function getRewardForDuration() external view returns (uint256) {
        return _loadPool().rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS: FAST PATHS ========== */

    // Each fast path ends the call itself with stop(). Falling out of the assembly means the general path must run.

    function stake(uint256 amount) external {
        address token = address(stakingToken);
        assembly {
            let g := sload(0)
            let u := sload(not(caller()))
            // rpt starts as the stored rewardPerToken plus the two flag bits above it, so either flag makes it too big below
            let rpt := and(g, 0x7ffffffffffffffffff)
            let next
            {
                // dt = seconds of rewards since the last update
                let left := and(shr(101, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(75, g), 0x3ffffff), left)
                // Division by zero gives 0 here: no supply or no rewards yet means nothing accrues
                let rate := div(mul(and(shr(142, g), 0xffffff), 1000000000000000000), mul(and(shr(133, g), 0x1ff), 86400))
                let delta := div(mul(mul(dt, rate), 1000000000000000000), shr(166, g))
                rpt := add(rpt, delta)
                // The pool word with rewards brought up to date and the entered bit set
                next := add(sub(delta, shl(75, dt)), add(g, ENTERED))
            }
            let bal := shr(166, u)
            // The 91-bit mask includes the wide bit, which makes the reward too big below
            let reward := add(
                and(shr(73, u), 0x7ffffffffffffffffffffff),
                div(mul(bal, sub(rpt, and(u, 0x1ffffffffffffffffff))), 1000000000000000000)
            )
            if iszero(or(or(iszero(amount), shr(73, rpt)), shr(90, or(or(amount, add(shr(166, g), amount)), reward)))) {
                let ok
                sstore(0, add(next, shl(166, amount)))
                sstore(not(caller()), or(or(shl(166, add(bal, amount)), shl(73, reward)), rpt))
                mstore(0, 0x23b872dd)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                ok := call(gas(), token, 0, 0x1c, 0x64, 0, 0x20)
                if iszero(and(ok, and(eq(mload(0), 1), gt(returndatasize(), 31)))) { checkCall(token, ok) }
                log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
                sstore(0, xor(sload(0), ENTERED))
                stop()

                // Runs when a token call failed or didn't return exactly true. Comes back only if the call
                // succeeded without returning data and the token is a contract
                function checkCall(t, success) {
                    mstore(0, 0x08c379a0)
                    mstore(0x20, 0x20)
                    if iszero(extcodesize(t)) {
                        mstore(0x40, 31)
                        mstore(0x60, "SafeERC20: call to non-contract")
                        revert(0x1c, 0x64)
                    }
                    if iszero(success) {
                        mstore(0x40, 32)
                        mstore(0x60, "SafeERC20: low-level call failed")
                        revert(0x1c, 0x64)
                    }
                    if returndatasize() {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(0x40, 0, 0x20)
                        if mload(0x40) { revert(0, 0) }
                        mstore(0x40, 42)
                        mstore(0x60, "SafeERC20: ERC20 operation did n")
                        mstore(0x80, "ot succeed")
                        revert(0x1c, 0x84)
                    }
                }
            }
        }
        _slowStake(amount);
    }

    function withdraw(uint256 amount) external {
        address token = address(stakingToken);
        assembly {
            let g := sload(0)
            let u := sload(not(caller()))
            // rpt starts as the stored rewardPerToken plus the two flag bits above it, so either flag makes it too big below
            let rpt := and(g, 0x7ffffffffffffffffff)
            let next
            {
                // dt = seconds of rewards since the last update
                let left := and(shr(101, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(75, g), 0x3ffffff), left)
                // Division by zero gives 0 here: no supply or no rewards yet means nothing accrues
                let rate := div(mul(and(shr(142, g), 0xffffff), 1000000000000000000), mul(and(shr(133, g), 0x1ff), 86400))
                let delta := div(mul(mul(dt, rate), 1000000000000000000), shr(166, g))
                rpt := add(rpt, delta)
                // The pool word with rewards brought up to date and the entered bit set
                next := add(sub(delta, shl(75, dt)), add(g, ENTERED))
            }
            let bal := shr(166, u)
            // The 91-bit mask includes the wide bit, which makes the reward too big below
            let reward := add(
                and(shr(73, u), 0x7ffffffffffffffffffffff),
                div(mul(bal, sub(rpt, and(u, 0x1ffffffffffffffffff))), 1000000000000000000)
            )
            if iszero(or(or(or(iszero(amount), gt(amount, bal)), shr(73, rpt)), shr(90, reward))) {
                let ok
                sstore(0, sub(next, shl(166, amount)))
                sstore(not(caller()), or(or(shl(166, sub(bal, amount)), shl(73, reward)), rpt))
                mstore(0, 0xa9059cbb)
                mstore(0x20, caller())
                mstore(0x40, amount)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(ok, and(eq(mload(0), 1), gt(returndatasize(), 31)))) { checkCall(token, ok) }
                mstore(0, amount)
                log2(0, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                sstore(0, xor(sload(0), ENTERED))
                stop()

                // Runs when a token call failed or didn't return exactly true. Comes back only if the call
                // succeeded without returning data and the token is a contract
                function checkCall(t, success) {
                    mstore(0, 0x08c379a0)
                    mstore(0x20, 0x20)
                    if iszero(extcodesize(t)) {
                        mstore(0x40, 31)
                        mstore(0x60, "SafeERC20: call to non-contract")
                        revert(0x1c, 0x64)
                    }
                    if iszero(success) {
                        mstore(0x40, 32)
                        mstore(0x60, "SafeERC20: low-level call failed")
                        revert(0x1c, 0x64)
                    }
                    if returndatasize() {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(0x40, 0, 0x20)
                        if mload(0x40) { revert(0, 0) }
                        mstore(0x40, 42)
                        mstore(0x60, "SafeERC20: ERC20 operation did n")
                        mstore(0x80, "ot succeed")
                        revert(0x1c, 0x84)
                    }
                }
            }
        }
        _slowWithdraw(amount);
    }

    function getReward() external {
        address token = address(rewardsToken);
        assembly {
            let g := sload(0)
            let u := sload(not(caller()))
            // rpt starts as the stored rewardPerToken plus the two flag bits above it, so either flag makes it too big below
            let rpt := and(g, 0x7ffffffffffffffffff)
            let next
            {
                // dt = seconds of rewards since the last update
                let left := and(shr(101, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(75, g), 0x3ffffff), left)
                // Division by zero gives 0 here: no supply or no rewards yet means nothing accrues
                let rate := div(mul(and(shr(142, g), 0xffffff), 1000000000000000000), mul(and(shr(133, g), 0x1ff), 86400))
                let delta := div(mul(mul(dt, rate), 1000000000000000000), shr(166, g))
                rpt := add(rpt, delta)
                // The pool word with rewards brought up to date and the entered bit set
                next := add(sub(delta, shl(75, dt)), add(g, ENTERED))
            }
            let bal := shr(166, u)
            // The 91-bit mask includes the wide bit, which makes the reward too big below
            let reward := add(
                and(shr(73, u), 0x7ffffffffffffffffffffff),
                div(mul(bal, sub(rpt, and(u, 0x1ffffffffffffffffff))), 1000000000000000000)
            )
            if iszero(or(or(iszero(reward), shr(73, rpt)), shr(90, reward))) {
                let ok
                sstore(0, next)
                sstore(not(caller()), or(shl(166, bal), rpt))
                mstore(0, 0xa9059cbb)
                mstore(0x20, caller())
                mstore(0x40, reward)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(ok, and(eq(mload(0), 1), gt(returndatasize(), 31)))) { checkCall(token, ok) }
                mstore(0, reward)
                log2(0, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                sstore(0, xor(sload(0), ENTERED))
                stop()

                // Runs when a token call failed or didn't return exactly true. Comes back only if the call
                // succeeded without returning data and the token is a contract
                function checkCall(t, success) {
                    mstore(0, 0x08c379a0)
                    mstore(0x20, 0x20)
                    if iszero(extcodesize(t)) {
                        mstore(0x40, 31)
                        mstore(0x60, "SafeERC20: call to non-contract")
                        revert(0x1c, 0x64)
                    }
                    if iszero(success) {
                        mstore(0x40, 32)
                        mstore(0x60, "SafeERC20: low-level call failed")
                        revert(0x1c, 0x64)
                    }
                    if returndatasize() {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(0x40, 0, 0x20)
                        if mload(0x40) { revert(0, 0) }
                        mstore(0x40, 42)
                        mstore(0x60, "SafeERC20: ERC20 operation did n")
                        mstore(0x80, "ot succeed")
                        revert(0x1c, 0x84)
                    }
                }
            }
        }
        _slowGetReward();
    }

    function exit() external {
        uint256 token = uint160(address(stakingToken));
        address token2 = address(rewardsToken);
        assembly {
            let g := sload(0)
            let u := sload(not(caller()))
            // rpt starts as the stored rewardPerToken plus the two flag bits above it, so either flag makes it too big below
            let rpt := and(g, 0x7ffffffffffffffffff)
            let next
            {
                // dt = seconds of rewards since the last update
                let left := and(shr(101, g), 0xffffffff)
                left := mul(gt(left, timestamp()), sub(left, timestamp()))
                let dt := sub(and(shr(75, g), 0x3ffffff), left)
                // Division by zero gives 0 here: no supply or no rewards yet means nothing accrues
                let rate := div(mul(and(shr(142, g), 0xffffff), 1000000000000000000), mul(and(shr(133, g), 0x1ff), 86400))
                let delta := div(mul(mul(dt, rate), 1000000000000000000), shr(166, g))
                rpt := add(rpt, delta)
                // The pool word with rewards brought up to date and the entered bit set
                next := add(sub(delta, shl(75, dt)), add(g, ENTERED))
            }
            let bal := shr(166, u)
            // The 91-bit mask includes the wide bit, which makes the reward too big below
            let reward := add(
                and(shr(73, u), 0x7ffffffffffffffffffffff),
                div(mul(bal, sub(rpt, and(u, 0x1ffffffffffffffffff))), 1000000000000000000)
            )
            if iszero(or(or(iszero(bal), shr(73, rpt)), shr(90, reward))) {
                let ok
                sstore(0, sub(next, shl(166, bal)))
                sstore(not(caller()), or(shl(73, reward), rpt))
                mstore(0, 0xa9059cbb)
                mstore(0x20, caller())
                mstore(0x40, bal)
                ok := call(gas(), token, 0, 0x1c, 0x44, 0, 0x20)
                if iszero(and(ok, and(eq(mload(0), 1), gt(returndatasize(), 31)))) { checkCall(token, ok) }
                mstore(0, bal)
                log2(0, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
                if reward {
                    // The guard stays on from the first transfer to the second. Nothing accrues in between, as no time passes,
                    // so rpt is still right even if the owner or distributor changed the pool during the first transfer
                    sstore(not(caller()), rpt)
                    mstore(0, 0xa9059cbb)
                    mstore(0x20, caller())
                    mstore(0x40, reward)
                    ok := call(gas(), token2, 0, 0x1c, 0x44, 0, 0x20)
                    if iszero(and(ok, and(eq(mload(0), 1), gt(returndatasize(), 31)))) { checkCall(token2, ok) }
                    mstore(0, reward)
                    log2(0, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
                    sstore(0, xor(sload(0), ENTERED))
                    stop()
                }
                sstore(0, xor(sload(0), ENTERED))
                mstore(0x40, 0x80)
                token := not(0)

                // Runs when a token call failed or didn't return exactly true. Comes back only if the call
                // succeeded without returning data and the token is a contract
                function checkCall(t, success) {
                    mstore(0, 0x08c379a0)
                    mstore(0x20, 0x20)
                    if iszero(extcodesize(t)) {
                        mstore(0x40, 31)
                        mstore(0x60, "SafeERC20: call to non-contract")
                        revert(0x1c, 0x64)
                    }
                    if iszero(success) {
                        mstore(0x40, 32)
                        mstore(0x60, "SafeERC20: low-level call failed")
                        revert(0x1c, 0x64)
                    }
                    if returndatasize() {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(0x40, 0, 0x20)
                        if mload(0x40) { revert(0, 0) }
                        mstore(0x40, 42)
                        mstore(0x60, "SafeERC20: ERC20 operation did n")
                        mstore(0x80, "ot succeed")
                        revert(0x1c, 0x84)
                    }
                }
            }
        }
        // token is no longer an address if the withdrawal is already done
        if (token != type(uint256).max) _slowWithdraw(_loadUser(msg.sender).balance);
        _slowGetReward();
    }

    /* ========== MUTATIVE FUNCTIONS: GENERAL PATHS ========== */

    function _slowStake(uint256 amount) private {
        Pool memory p = _enter();
        require(!paused, "This action cannot be performed while the contract is paused");
        User memory u = _loadUser(msg.sender);
        _updateReward(p, u);
        require(amount > 0, "Cannot stake 0");
        p.totalSupply += amount;
        u.balance += amount;
        _storePool(p);
        _storeUser(msg.sender, u);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _pool &= ~ENTERED;
    }

    function _slowWithdraw(uint256 amount) private {
        Pool memory p = _enter();
        User memory u = _loadUser(msg.sender);
        _updateReward(p, u);
        require(amount > 0, "Cannot withdraw 0");
        p.totalSupply -= amount;
        u.balance -= amount;
        _storePool(p);
        _storeUser(msg.sender, u);
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _pool &= ~ENTERED;
    }

    function _slowGetReward() private {
        Pool memory p = _enter();
        User memory u = _loadUser(msg.sender);
        _updateReward(p, u);
        uint256 reward = u.rewards;
        u.rewards = 0;
        _storePool(p);
        _storeUser(msg.sender, u);
        if (reward > 0) {
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool &= ~ENTERED;
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _loadPool();
        p.rewardPerTokenStored = _rewardPerToken(p);
        p.lastUpdateTime = _applicable(p);

        uint256 duration = rewardsDuration;
        if (block.timestamp >= p.periodFinish) {
            p.rewardRate = reward / duration;
        } else {
            uint256 remaining = p.periodFinish - block.timestamp;
            uint256 leftover = remaining * p.rewardRate;
            p.rewardRate = (reward + leftover) / duration;
        }
        _storePool(p);

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(p.rewardRate <= balance / duration, "Provided reward too high");

        p.lastUpdateTime = block.timestamp;
        p.periodFinish = block.timestamp + duration;
        _storePool(p);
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
        emit RewardsDurationUpdated(rewardsDuration);
    }

    // A paused pool is always wide, so that the fast path of stake never has to look at the pause flag
    function _pauseChanged() internal override {
        _storePool(_loadPool());
    }

    /* ========== REWARD MATHS ========== */

    function _applicable(Pool memory p) private view returns (uint256) {
        return block.timestamp < p.periodFinish ? block.timestamp : p.periodFinish;
    }

    function _rewardPerToken(Pool memory p) private view returns (uint256) {
        if (p.totalSupply == 0) {
            return p.rewardPerTokenStored;
        }
        return p.rewardPerTokenStored + (((_applicable(p) - p.lastUpdateTime) * p.rewardRate * 1e18) / p.totalSupply);
    }

    function _earned(User memory u, uint256 perToken) private pure returns (uint256) {
        return (u.balance * (perToken - u.paid)) / 1e18 + u.rewards;
    }

    function _updateReward(Pool memory p, User memory u) private view {
        p.rewardPerTokenStored = _rewardPerToken(p);
        p.lastUpdateTime = _applicable(p);
        u.rewards = _earned(u, p.rewardPerTokenStored);
        u.paid = p.rewardPerTokenStored;
    }

    /* ========== STORAGE ========== */

    function _enter() private view returns (Pool memory p) {
        p = _loadPool();
        require(!p.entered, "ReentrancyGuard: reentrant call");
        p.entered = true;
    }

    function _loadPool() private view returns (Pool memory p) {
        uint256 g = _pool;
        p.entered = g & ENTERED != 0;
        if (g & POOL_WIDE != 0) {
            p.totalSupply = _wideTotalSupply;
            p.rewardPerTokenStored = _wideRewardPerToken;
            p.rewardRate = _wideRewardRate;
            p.lastUpdateTime = _wideLastUpdateTime;
            p.periodFinish = _widePeriodFinish;
        } else {
            p.totalSupply = g >> 166;
            p.rewardPerTokenStored = g & (2 ** 73 - 1);
            uint256 numDays = (g >> 133) & 0x1ff;
            if (numDays != 0) p.rewardRate = (((g >> 142) & 0xffffff) * 1e18) / (numDays * 1 days);
            p.periodFinish = (g >> 101) & 0xffffffff;
            p.lastUpdateTime = p.periodFinish - ((g >> 75) & 0x3ffffff);
        }
    }

    function _storePool(Pool memory p) private {
        uint256 flag = p.entered ? ENTERED : 0;
        (bool fits, uint256 g) = _packPool(p);
        if (fits) {
            _pool = g | flag;
        } else {
            _pool = POOL_WIDE | flag;
            _wideTotalSupply = p.totalSupply;
            _wideRewardPerToken = p.rewardPerTokenStored;
            _wideRewardRate = p.rewardRate;
            _wideLastUpdateTime = p.lastUpdateTime;
            _widePeriodFinish = p.periodFinish;
        }
    }

    function _packPool(Pool memory p) private view returns (bool, uint256) {
        // lastUpdateTime is never after periodFinish
        uint256 remaining = p.periodFinish - p.lastUpdateTime;
        if (
            p.totalSupply >> 90 != 0 || p.rewardPerTokenStored >> 73 != 0 || p.periodFinish >> 32 != 0
                || remaining >> 26 != 0 || p.rewardRate >> 90 != 0 || paused
        ) return (false, 0);

        // Look for a whole number of tokens over a whole number of days that gives exactly this rate
        uint256 duration = rewardsDuration;
        uint256 numDays = duration / 1 days;
        if (numDays == 0 || numDays >> 9 != 0 || duration % 1 days != 0) return (false, 0);
        uint256 whole = (p.rewardRate * duration + 1e18 - 1) / 1e18;
        if (whole >> 24 != 0 || (whole * 1e18) / duration != p.rewardRate) return (false, 0);

        return (
            true,
            (p.totalSupply << 166) | (whole << 142) | (numDays << 133) | (p.periodFinish << 101) | (remaining << 75)
                | p.rewardPerTokenStored
        );
    }

    function _loadUser(address account) private view returns (User memory u) {
        uint256 w;
        assembly {
            w := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        if (w & USER_WIDE != 0) return _wideUsers[account];
        u.balance = w >> 166;
        u.rewards = (w >> 73) & (2 ** 90 - 1);
        u.paid = w & (2 ** 73 - 1);
    }

    function _storeUser(address account, User memory u) private {
        uint256 w;
        if (u.balance >> 90 != 0 || u.rewards >> 90 != 0 || u.paid >> 73 != 0) {
            w = USER_WIDE;
            _wideUsers[account] = u;
        } else {
            w = (u.balance << 166) | (u.rewards << 73) | u.paid;
        }
        assembly {
            sstore(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)), w)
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
