// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas-optimised: see the storage notes on StakingRewards.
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

    event PauseChanged(bool isPaused);
}

/**
 * Storage design. Results are always exact; only where the numbers are kept varies.
 *
 * _pool holds all pool state in one word whenever it fits ("compact"):
 *   bits   0-143  totalSupply in the low w bits, rewardPerTokenStored above it, w = 62 + 9 * format
 *   bits 144-207  rewardRate
 *   bits 208-227  periodFinish - lastUpdateTime
 *   bits 228-252  periodFinish - _start (deployment time)
 *   bits 253-254  format: 1, 2 or 3; 0 means "wide"
 *   bit  255      re-entry lock (in both layouts)
 * Wide: bit 0 is the paused flag and the numbers are full words in _wide. A paused pool is always wide.
 *
 * Each account has one word at slot ~account (cannot meet the low slots or, short of a hash collision, a mapping):
 *   bits 0-89 balance, bits 90-169 userRewardPerTokenPaid, bits 170-254 rewards
 *   bit  255 set: the numbers are full words in _wideAccounts.
 *
 * stake, withdraw, getReward and exit have a fast path for the compact layouts. Whatever it can't handle (including
 * every refusal) goes to the _slow functions, which use checked maths and the original's order of checks.
 */
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    struct Pool {
        uint256 rewardPerTokenStored;
        uint256 supply;
        uint256 rewardRate;
        uint256 periodFinish;
        uint256 lastUpdateTime;
        bool paused;
        bool locked;
    }

    struct WidePool {
        uint256 rewardPerTokenStored;
        uint256 supply;
        uint256 rewardRate;
        uint256 periodFinish;
        uint256 lastUpdateTime;
    }

    struct Account {
        uint256 balance;
        uint256 paid;
        uint256 rewards;
    }

    uint256 private constant _LOCK = 1 << 255;
    uint256 private constant _WIDE_ACCOUNT = 1 << 255;

    // Event topics: keccak256 of Staked, Withdrawn and RewardPaid(address,uint256)
    bytes32 private constant _STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    bytes32 private constant _WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    bytes32 private constant _REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

    /* ========== STATE VARIABLES ========== */

    uint256 private immutable _start;
    uint256 private immutable _rewardsTokenWord;
    uint256 private immutable _stakingTokenWord;

    uint256 private _pool;
    uint256 public rewardsDuration = 7 days;
    WidePool private _wide;
    mapping(address => Account) private _wideAccounts;

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) Owned(_owner) {
        _start = block.timestamp;
        _rewardsTokenWord = uint160(_rewardsToken);
        _stakingTokenWord = uint160(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function rewardsToken() public view returns (IERC20) {
        return IERC20(address(uint160(_rewardsTokenWord)));
    }

    function stakingToken() public view returns (IERC20) {
        return IERC20(address(uint160(_stakingTokenWord)));
    }

    function paused() external view returns (bool) {
        return _loadPool().paused;
    }

    function periodFinish() external view returns (uint256) {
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

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _loadAccount(account).paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _loadAccount(account).rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _loadPool().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _loadAccount(account).balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_loadPool());
    }

    function rewardPerToken() public view returns (uint256) {
        return _rewardPerToken(_loadPool());
    }

    function earned(address account) public view returns (uint256) {
        return _earned(_loadAccount(account), _rewardPerToken(_loadPool()));
    }

    function getRewardForDuration() external view returns (uint256) {
        return _loadPool().rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        uint256 start = _start;
        uint256 token = _stakingTokenWord;
        assembly {
            // Runs SafeERC20's checks after a token call that did not plainly return true. Unless it reverts, it uses
            // memory only from 0x00 to 0x20, as the event data is kept above that.
            function checkTokenCall(tkn, ok) {
                function fail(length, a, b) {
                    mstore(0x00, shl(224, 0x08c379a0))
                    mstore(0x04, 0x20)
                    mstore(0x24, length)
                    mstore(0x44, a)
                    mstore(0x64, b)
                    revert(0x00, add(0x44, shl(5, shr(5, add(length, 31)))))
                }
                if iszero(extcodesize(tkn)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 0x20) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }

            let g := sload(_pool.slot)
            let fmt := shr(253, g)
            let w := add(62, mul(9, fmt))
            let supply := and(g, sub(shl(w, 1), 1))
            // Seconds of the period left now, and seconds rewarded since the last update
            let elapsed := add(start, shr(231, shl(3, g)))
            elapsed := sub(shr(236, shl(28, g)), mul(gt(elapsed, timestamp()), sub(elapsed, timestamp())))
            // Division by a zero supply gives 0, as rewardPerToken() requires
            let rpt := div(mul(mul(elapsed, shr(192, shl(48, g))), 1000000000000000000), supply)
            // Also takes the lock. The fields can't carry into each other: rpt and supply are checked below
            let newPool := sub(add(add(add(g, amount), shl(255, 1)), shl(w, rpt)), shl(208, elapsed))
            rpt := add(rpt, shr(w, shr(112, shl(112, g))))
            let u := sload(not(caller()))
            let bal := shr(166, shl(166, u))
            let reward := add(shr(170, u), div(mul(bal, sub(rpt, shr(176, shl(86, u)))), 1000000000000000000))
            if iszero(or(or(iszero(amount), shr(w, or(amount, add(supply, amount)))), or(gt(sub(fmt, 1), 2), or(shr(sub(144, w), rpt), shr(85, reward))))) {
                // An account's balance is never more than the supply, so it fits if the supply does
                sstore(_pool.slot, newPool)
                sstore(not(caller()), or(or(add(bal, amount), shl(90, rpt)), shl(170, reward)))
                mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
                mstore(0x20, caller())
                mstore(0x40, address())
                mstore(0x60, amount)
                // Word 0 can only read 1 if the token returned at least 32 bytes
                let ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
                if iszero(and(ok, eq(mload(0x00), 1))) { checkTokenCall(token, ok) }
                log2(0x60, 0x20, _STAKED, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _slowStake(amount);
    }

    function withdraw(uint256 amount) public {
        uint256 start = _start;
        uint256 token = _stakingTokenWord;
        assembly {
            // Runs SafeERC20's checks after a token call that did not plainly return true. Unless it reverts, it uses
            // memory only from 0x00 to 0x20, as the event data is kept above that.
            function checkTokenCall(tkn, ok) {
                function fail(length, a, b) {
                    mstore(0x00, shl(224, 0x08c379a0))
                    mstore(0x04, 0x20)
                    mstore(0x24, length)
                    mstore(0x44, a)
                    mstore(0x64, b)
                    revert(0x00, add(0x44, shl(5, shr(5, add(length, 31)))))
                }
                if iszero(extcodesize(tkn)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 0x20) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }

            let g := sload(_pool.slot)
            let fmt := shr(253, g)
            let w := add(62, mul(9, fmt))
            let supply := and(g, sub(shl(w, 1), 1))
            // Seconds of the period left now, and seconds rewarded since the last update
            let elapsed := add(start, shr(231, shl(3, g)))
            elapsed := sub(shr(236, shl(28, g)), mul(gt(elapsed, timestamp()), sub(elapsed, timestamp())))
            // Division by a zero supply gives 0, as rewardPerToken() requires
            let rpt := div(mul(mul(elapsed, shr(192, shl(48, g))), 1000000000000000000), supply)
            // Also takes the lock. The fields can't carry into each other: rpt is checked below
            let newPool := sub(sub(add(add(g, shl(255, 1)), shl(w, rpt)), amount), shl(208, elapsed))
            rpt := add(rpt, shr(w, shr(112, shl(112, g))))
            let u := sload(not(caller()))
            let bal := shr(166, shl(166, u))
            let reward := add(shr(170, u), div(mul(bal, sub(rpt, shr(176, shl(86, u)))), 1000000000000000000))
            if iszero(or(or(iszero(amount), gt(amount, bal)), or(gt(sub(fmt, 1), 2), or(shr(sub(144, w), rpt), shr(85, reward))))) {
                sstore(_pool.slot, newPool)
                sstore(not(caller()), or(or(sub(bal, amount), shl(90, rpt)), shl(170, reward)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, amount)
                // Word 0 can only read 1 if the token returned at least 32 bytes
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, eq(mload(0x00), 1))) { checkTokenCall(token, ok) }
                log2(0x40, 0x20, _WITHDRAWN, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _slowWithdraw(amount);
    }

    function getReward() public {
        uint256 start = _start;
        uint256 token = _rewardsTokenWord;
        assembly {
            // Runs SafeERC20's checks after a token call that did not plainly return true. Unless it reverts, it uses
            // memory only from 0x00 to 0x20, as the event data is kept above that.
            function checkTokenCall(tkn, ok) {
                function fail(length, a, b) {
                    mstore(0x00, shl(224, 0x08c379a0))
                    mstore(0x04, 0x20)
                    mstore(0x24, length)
                    mstore(0x44, a)
                    mstore(0x64, b)
                    revert(0x00, add(0x44, shl(5, shr(5, add(length, 31)))))
                }
                if iszero(extcodesize(tkn)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 0x20) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }

            let g := sload(_pool.slot)
            let fmt := shr(253, g)
            let w := add(62, mul(9, fmt))
            let supply := and(g, sub(shl(w, 1), 1))
            // Seconds of the period left now, and seconds rewarded since the last update
            let elapsed := add(start, shr(231, shl(3, g)))
            elapsed := sub(shr(236, shl(28, g)), mul(gt(elapsed, timestamp()), sub(elapsed, timestamp())))
            // Division by a zero supply gives 0, as rewardPerToken() requires
            let rpt := div(mul(mul(elapsed, shr(192, shl(48, g))), 1000000000000000000), supply)
            // Also takes the lock. The fields can't carry into each other: rpt is checked below
            let newPool := sub(add(add(g, shl(255, 1)), shl(w, rpt)), shl(208, elapsed))
            rpt := add(rpt, shr(w, shr(112, shl(112, g))))
            let u := sload(not(caller()))
            let bal := shr(166, shl(166, u))
            let reward := add(shr(170, u), div(mul(bal, sub(rpt, shr(176, shl(86, u)))), 1000000000000000000))
            if iszero(or(iszero(reward), or(gt(sub(fmt, 1), 2), or(shr(sub(144, w), rpt), shr(85, reward))))) {
                sstore(_pool.slot, newPool)
                sstore(not(caller()), or(bal, shl(90, rpt)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                // Word 0 can only read 1 if the token returned at least 32 bytes
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, eq(mload(0x00), 1))) { checkTokenCall(token, ok) }
                log2(0x40, 0x20, _REWARD_PAID, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _slowGetReward();
    }

    function exit() external {
        uint256 start = _start;
        uint256 token = _stakingTokenWord;
        uint256 token2 = _rewardsTokenWord;
        assembly {
            // Runs SafeERC20's checks after a token call that did not plainly return true. Unless it reverts, it uses
            // memory only from 0x00 to 0x20, as the event data is kept above that.
            function checkTokenCall(tkn, ok) {
                function fail(length, a, b) {
                    mstore(0x00, shl(224, 0x08c379a0))
                    mstore(0x04, 0x20)
                    mstore(0x24, length)
                    mstore(0x44, a)
                    mstore(0x64, b)
                    revert(0x00, add(0x44, shl(5, shr(5, add(length, 31)))))
                }
                if iszero(extcodesize(tkn)) { fail(31, "SafeERC20: call to non-contract", 0) }
                if iszero(ok) { fail(32, "SafeERC20: low-level call failed", 0) }
                if returndatasize() {
                    if lt(returndatasize(), 0x20) { revert(0, 0) }
                    returndatacopy(0x00, 0x00, 0x20)
                    if gt(mload(0x00), 1) { revert(0, 0) }
                    if iszero(mload(0x00)) { fail(42, "SafeERC20: ERC20 operation did n", "ot succeed") }
                }
            }

            let g := sload(_pool.slot)
            let fmt := shr(253, g)
            let w := add(62, mul(9, fmt))
            let supply := and(g, sub(shl(w, 1), 1))
            // Seconds of the period left now, and seconds rewarded since the last update
            let elapsed := add(start, shr(231, shl(3, g)))
            elapsed := sub(shr(236, shl(28, g)), mul(gt(elapsed, timestamp()), sub(elapsed, timestamp())))
            // Division by a zero supply gives 0, as rewardPerToken() requires
            let rpt := div(mul(mul(elapsed, shr(192, shl(48, g))), 1000000000000000000), supply)
            // Also takes the lock. The fields can't carry into each other: rpt is checked below
            let newPool := sub(add(add(g, shl(255, 1)), shl(w, rpt)), shl(208, elapsed))
            rpt := add(rpt, shr(w, shr(112, shl(112, g))))
            let u := sload(not(caller()))
            let bal := shr(166, shl(166, u))
            let reward := add(shr(170, u), div(mul(bal, sub(rpt, shr(176, shl(86, u)))), 1000000000000000000))
            newPool := sub(newPool, bal)
            if iszero(or(or(iszero(bal), iszero(reward)), or(gt(sub(fmt, 1), 2), or(shr(sub(144, w), rpt), shr(85, reward))))) {
                sstore(_pool.slot, newPool)
                sstore(not(caller()), or(shl(90, rpt), shl(170, reward)))
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, bal)
                // Word 0 can only read 1 if the token returned at least 32 bytes
                let ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, eq(mload(0x00), 1))) { checkTokenCall(token, ok) }
                log2(0x40, 0x20, _WITHDRAWN, caller())
                // The lock is still on. rewards[caller] drops to 0 only now, so views read by the token above were right.
                // No time has passed, so the reward can't have changed, even if notifyRewardAmount ran meanwhile.
                sstore(not(caller()), shl(90, rpt))
                mstore(0x00, 0xa9059cbb)
                mstore(0x40, reward)
                ok := call(gas(), token2, 0, 0x1c, 0x44, 0x00, 0x20)
                if iszero(and(ok, eq(mload(0x00), 1))) { checkTokenCall(token2, ok) }
                log2(0x40, 0x20, _REWARD_PAID, caller())
                sstore(_pool.slot, shr(1, shl(1, sload(_pool.slot))))
                stop()
            }
        }
        _slowWithdraw(_loadAccount(msg.sender).balance);
        _slowGetReward();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _loadPool();
        _updatePool(p);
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
        uint balance = rewardsToken().balanceOf(address(this));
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
            tokenAddress != address(stakingToken()) && tokenAddress != address(rewardsToken()) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = _loadPool().periodFinish;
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
        Pool memory p = _loadPool();
        // Ensure we're actually changing the state before we do anything
        if (_paused == p.paused) {
            return;
        }
        p.paused = _paused;
        _storePool(p);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== GENERAL PATHS ========== */

    function _slowStake(uint256 amount) private {
        Pool memory p = _enter();
        require(!p.paused, "This action cannot be performed while the contract is paused");
        Account memory a = _update(p);
        require(amount > 0, "Cannot stake 0");
        p.supply = p.supply + amount;
        a.balance = a.balance + amount;
        _storePool(p);
        _storeAccount(msg.sender, a);
        stakingToken().safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _pool &= ~_LOCK;
    }

    function _slowWithdraw(uint256 amount) private {
        Pool memory p = _enter();
        Account memory a = _update(p);
        require(amount > 0, "Cannot withdraw 0");
        p.supply = p.supply - amount;
        a.balance = a.balance - amount;
        _storePool(p);
        _storeAccount(msg.sender, a);
        stakingToken().safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _pool &= ~_LOCK;
    }

    function _slowGetReward() private {
        Pool memory p = _enter();
        Account memory a = _update(p);
        uint256 reward = a.rewards;
        a.rewards = 0;
        _storePool(p);
        _storeAccount(msg.sender, a);
        if (reward > 0) {
            rewardsToken().safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _pool &= ~_LOCK;
    }

    /// Loads the pool and marks it locked; the lock takes effect when the pool is stored, before any outside call.
    function _enter() private view returns (Pool memory p) {
        p = _loadPool();
        require(!p.locked, "ReentrancyGuard: reentrant call");
        p.locked = true;
    }

    function _update(Pool memory p) private view returns (Account memory a) {
        _updatePool(p);
        a = _loadAccount(msg.sender);
        a.rewards = _earned(a, p.rewardPerTokenStored);
        a.paid = p.rewardPerTokenStored;
    }

    function _updatePool(Pool memory p) private view {
        p.rewardPerTokenStored = _rewardPerToken(p);
        p.lastUpdateTime = _applicable(p);
    }

    function _applicable(Pool memory p) private view returns (uint256) {
        return block.timestamp < p.periodFinish ? block.timestamp : p.periodFinish;
    }

    function _rewardPerToken(Pool memory p) private view returns (uint256) {
        if (p.supply == 0) {
            return p.rewardPerTokenStored;
        }
        return p.rewardPerTokenStored + (((_applicable(p) - p.lastUpdateTime) * p.rewardRate * 1e18) / p.supply);
    }

    function _earned(Account memory a, uint256 perToken) private pure returns (uint256) {
        return (a.balance * (perToken - a.paid)) / 1e18 + a.rewards;
    }

    /* ========== STORAGE LAYOUT ========== */

    function _loadPool() private view returns (Pool memory p) {
        uint256 g = _pool;
        p.locked = g & _LOCK != 0;
        uint256 format = (g >> 253) & 3;
        if (format == 0) {
            p.paused = g & 1 != 0;
            p.rewardPerTokenStored = _wide.rewardPerTokenStored;
            p.supply = _wide.supply;
            p.rewardRate = _wide.rewardRate;
            p.periodFinish = _wide.periodFinish;
            p.lastUpdateTime = _wide.lastUpdateTime;
        } else {
            uint256 w = 62 + 9 * format;
            p.supply = g & ((1 << w) - 1);
            p.rewardPerTokenStored = (g & ((1 << 144) - 1)) >> w;
            p.rewardRate = uint64(g >> 144);
            p.periodFinish = _start + ((g >> 228) & 0x1ffffff);
            p.lastUpdateTime = p.periodFinish - ((g >> 208) & 0xfffff);
        }
    }

    function _storePool(Pool memory p) private {
        uint256 lock = p.locked ? _LOCK : 0;
        uint256 format = p.supply >> 71 == 0 ? 1 : p.supply >> 80 == 0 ? 2 : 3;
        uint256 w = 62 + 9 * format;
        if (
            !p.paused && p.supply >> w == 0 && p.rewardPerTokenStored >> (144 - w) == 0 && p.rewardRate >> 64 == 0
                && p.periodFinish >= _start && (p.periodFinish - _start) >> 25 == 0
                && p.lastUpdateTime <= p.periodFinish && (p.periodFinish - p.lastUpdateTime) >> 20 == 0
        ) {
            _pool = lock | (format << 253) | ((p.periodFinish - _start) << 228)
                | ((p.periodFinish - p.lastUpdateTime) << 208) | (p.rewardRate << 144) | (p.rewardPerTokenStored << w)
                | p.supply;
        } else {
            _pool = lock | (p.paused ? 1 : 0);
            _wide = WidePool(p.rewardPerTokenStored, p.supply, p.rewardRate, p.periodFinish, p.lastUpdateTime);
        }
    }

    function _loadAccount(address account) private view returns (Account memory a) {
        uint256 u;
        assembly ("memory-safe") {
            u := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        if (u & _WIDE_ACCOUNT != 0) return _wideAccounts[account];
        a.balance = u & ((1 << 90) - 1);
        a.paid = uint80(u >> 90);
        a.rewards = u >> 170;
    }

    function _storeAccount(address account, Account memory a) private {
        uint256 u;
        if (a.balance >> 90 == 0 && a.paid >> 80 == 0 && a.rewards >> 85 == 0) {
            u = a.balance | (a.paid << 90) | (a.rewards << 170);
        } else {
            u = _WIDE_ACCOUNT;
            _wideAccounts[account] = a;
        }
        assembly ("memory-safe") {
            sstore(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)), u)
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
