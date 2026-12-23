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

contract StakingRewards {
    /* Storage layout
       _global:  [255:160] totalSupply | [159:128] lastUpdateTime | [127:0] rewardPerTokenStored
       _config:  [128] paused          | [119:32] rewardRate      | [31:0] periodFinish
       _account: [255] wide flag | [254:176] rewardPerTokenPaid | [175:96] rewards | [95:0] balance
       Values too large for their packed field live in the full-width "wide" slots instead. */
    uint256 private _global;
    uint256 private _config;
    mapping(address => uint256) private _account;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    uint256 private _wideRewardPerToken;
    mapping(address => uint256) private _widePaid;
    mapping(address => uint256) private _wideRewards;

    IERC20 private immutable _rewardsToken;
    IERC20 private immutable _stakingToken;

    uint256 private constant MASK32 = type(uint32).max;
    uint256 private constant MASK80 = type(uint80).max;
    uint256 private constant MASK88 = type(uint88).max;
    uint256 private constant MASK96 = type(uint96).max;
    uint256 private constant MASK128 = type(uint128).max;
    uint256 private constant PAUSED = 1 << 128;
    uint256 private constant WIDE = 1 << 255;

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address rewardsToken_,
        address stakingToken_
    ) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        _rewardsToken = IERC20(rewardsToken_);
        _stakingToken = IERC20(stakingToken_);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function rewardsToken() external view returns (IERC20) {
        return _rewardsToken;
    }

    function stakingToken() external view returns (IERC20) {
        return _stakingToken;
    }

    function paused() external view returns (bool) {
        return _config & PAUSED != 0;
    }

    function periodFinish() external view returns (uint256) {
        return _config & MASK32;
    }

    function rewardRate() public view returns (uint256) {
        return (_config >> 32) & MASK88;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_global >> 128) & MASK32;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _stored(_global);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (paid,) = _userData(account, _account[account]);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward) = _userData(account, _account[account]);
    }

    function totalSupply() external view returns (uint256) {
        return _global >> 160;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _account[account] & MASK96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return _applicable(_config);
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        (perToken,) = _current(_global, _config);
    }

    function earned(address account) external view returns (uint256) {
        return _earned(account, _account[account], rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _lock();
        uint256 config = _config;
        require(config & PAUSED == 0, "This action cannot be performed while the contract is paused");
        uint256 global = _global;
        (uint256 perToken, uint256 time) = _current(global, config);
        (uint256 slot, uint256 data) = _mine();
        uint256 reward = _earned(msg.sender, data, perToken);
        require(amount > 0, "Cannot stake 0");
        uint256 total = (global >> 160) + amount;
        // Refuse anything that does not fit (a balance never exceeds the total). The token is
        // tried first, so an unpayable amount fails with the same message as it always did.
        if (total > MASK96) {
            _call(_stakingToken, 0x23b872dd, msg.sender, address(this), amount);
            _overflow();
        }
        _setGlobal(total, time, perToken);
        unchecked {
            _setAccount(slot, (data & MASK96) + amount, perToken, reward);
        }
        _call(_stakingToken, 0x23b872dd, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _unlock();
    }

    function withdraw(uint256 amount) external {
        _lock();
        uint256 global = _global;
        (uint256 perToken, uint256 time) = _current(global, _config);
        (uint256 slot, uint256 data) = _mine();
        uint256 reward = _earned(msg.sender, data, perToken);
        require(amount > 0, "Cannot withdraw 0");
        uint256 balance = data & MASK96;
        // the total is never below a balance, so this also covers the total
        if (amount > balance) _overflow();
        unchecked {
            _setGlobal((global >> 160) - amount, time, perToken);
            _setAccount(slot, balance - amount, perToken, reward);
        }
        _send(_stakingToken, amount);
        emit Withdrawn(msg.sender, amount);
        _unlock();
    }

    function getReward() external {
        _lock();
        uint256 global = _global;
        (uint256 perToken, uint256 time) = _current(global, _config);
        (uint256 slot, uint256 data) = _mine();
        uint256 reward = _earned(msg.sender, data, perToken);
        _setGlobal(global >> 160, time, perToken);
        _setAccount(slot, data & MASK96, perToken, 0);
        if (reward > 0) _payReward(reward);
        _unlock();
    }

    function exit() external {
        _lock();
        uint256 global = _global;
        (uint256 perToken, uint256 time) = _current(global, _config);
        (uint256 slot, uint256 data) = _mine();
        uint256 reward = _earned(msg.sender, data, perToken);
        uint256 amount = data & MASK96;
        require(amount > 0, "Cannot withdraw 0");
        unchecked {
            _setGlobal((global >> 160) - amount, time, perToken);
        }
        _setAccount(slot, 0, perToken, reward);
        _send(_stakingToken, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _setAccount(slot, 0, perToken, 0);
            _payReward(reward);
        }
        _unlock();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 config = _config;
        uint256 global = _global;
        (uint256 perToken, uint256 time) = _current(global, config);
        _setGlobal(global >> 160, time, perToken);

        uint256 duration = rewardsDuration;
        uint256 finish = config & MASK32;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 leftover = (finish - block.timestamp) * ((config >> 32) & MASK88);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = _rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        // refuse what does not fit the packed fields
        if (rate > MASK88 || finish > MASK32) _overflow();

        _setGlobal(_global >> 160, block.timestamp, perToken);
        _config = (_config & PAUSED) | (rate << 32) | finish;
        emit RewardAdded(reward);
    }

    // Added to support recovering LP Rewards from other systems to be distributed to holders
    function recoverERC20(address tokenAddress, uint256 tokenAmount) external {
        _onlyOwner();
        // If it's SNX we have to query the token symbol to ensure its not a proxy or underlying
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        // Cannot recover the staking token or the rewards token
        require(
            tokenAddress != address(_stakingToken) && tokenAddress != address(_rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _call(IERC20(tokenAddress), 0xa9059cbb, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external {
        _onlyOwner();
        uint256 finish = _config & MASK32;
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    function setRewardsDistribution(address _rewardsDistribution) external {
        _onlyOwner();
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external {
        _onlyOwner();
        uint256 config = _config;
        if (_paused == (config & PAUSED != 0)) {
            return;
        }
        _config = config ^ PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function nominateNewOwner(address _owner) external {
        _onlyOwner();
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

    function _onlyOwner() private view {
        require(msg.sender == owner, "Only the contract owner may perform this action");
    }

    function _lock() private {
        uint256 entered;
        assembly {
            entered := tload(0)
        }
        require(entered == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
    }

    function _unlock() private {
        assembly {
            tstore(0, 0)
        }
    }

    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _applicable(uint256 config) private view returns (uint256 time) {
        time = config & MASK32;
        if (block.timestamp < time) time = block.timestamp;
    }

    function _stored(uint256 global) private view returns (uint256 perToken) {
        perToken = global & MASK128;
        if (perToken == MASK128) perToken = _wideRewardPerToken;
    }

    function _current(uint256 global, uint256 config) private view returns (uint256 perToken, uint256 time) {
        time = _applicable(config);
        perToken = _stored(global);
        uint256 total = global >> 160;
        if (total != 0) {
            // lastUpdateTime never passes the applicable time, and each step adds
            // less than 2^32 * 2^88 * 2^60, so none of this can overflow
            unchecked {
                perToken += ((time - ((global >> 128) & MASK32)) * ((config >> 32) & MASK88) * 1e18) / total;
            }
        }
    }

    function _setGlobal(uint256 total, uint256 time, uint256 perToken) private {
        if (perToken >= MASK128) {
            _wideRewardPerToken = perToken;
            perToken = MASK128;
        }
        _global = (total << 160) | (time << 128) | perToken;
    }

    function _userData(address account, uint256 data) private view returns (uint256 paid, uint256 reward) {
        if (data < WIDE) {
            paid = data >> 176;
            reward = (data >> 96) & MASK80;
        } else {
            paid = _widePaid[account];
            reward = _wideRewards[account];
        }
    }

    function _earned(address account, uint256 data, uint256 perToken) private view returns (uint256) {
        (uint256 paid, uint256 reward) = _userData(account, data);
        return ((data & MASK96) * (perToken - paid)) / 1e18 + reward;
    }

    function _mine() private view returns (uint256 slot, uint256 data) {
        assembly {
            mstore(0, caller())
            mstore(32, _account.slot)
            slot := keccak256(0, 64)
            data := sload(slot)
        }
    }

    function _setAccount(uint256 slot, uint256 balance, uint256 paid, uint256 reward) private {
        if (paid >> 79 == 0 && reward >> 80 == 0) {
            uint256 packed = (paid << 176) | (reward << 96) | balance;
            assembly {
                sstore(slot, packed)
            }
        } else {
            uint256 wide = WIDE | balance;
            assembly {
                sstore(slot, wide)
            }
            // only ever the caller's own slot
            _widePaid[msg.sender] = paid;
            _wideRewards[msg.sender] = reward;
        }
    }

    function _payReward(uint256 reward) private {
        _send(_rewardsToken, reward);
        emit RewardPaid(msg.sender, reward);
    }

    function _send(IERC20 token, uint256 value) private {
        _call(token, 0xa9059cbb, msg.sender, value);
    }

    // transfer(to, value), with the checks of OpenZeppelin SafeERC20
    function _call(IERC20 token, uint256 selector, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, selector))
            mstore(add(ptr, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), value)
        }
        _invoke(token, ptr, 68);
    }

    // transferFrom(from, to, value)
    function _call(IERC20 token, uint256 selector, address from, address to, uint256 value) private {
        uint256 ptr;
        assembly {
            ptr := mload(0x40)
            mstore(ptr, shl(224, selector))
            mstore(add(ptr, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 36), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), value)
        }
        _invoke(token, ptr, 100);
    }

    // The calldata sits in unallocated memory at ptr and is not used after the call.
    function _invoke(IERC20 token, uint256 ptr, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, ptr, length, 0, 0)
            size := returndatasize()
            if gt(size, 31) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        // A call to an address without code succeeds with no data, so the code
        // only needs checking then, on failure, or for a precompile address.
        if (!success || size == 0 || uint160(address(token)) < 0x10000) {
            require(address(token).code.length > 0, "SafeERC20: call to non-contract");
            require(success, "SafeERC20: low-level call failed");
        }
        if (size != 0) {
            // same refusals as abi.decode(returndata, (bool))
            if (size < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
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
