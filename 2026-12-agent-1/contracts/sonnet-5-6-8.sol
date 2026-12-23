// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28, gas-optimised.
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
    /* ========== PACKING ========== */

    // Largest total stake (and so largest balance) that can be held. Anything more is refused.
    uint256 private constant MAX_STAKE = (1 << 95) - 1;
    uint256 private constant M32 = (1 << 32) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M160 = (1 << 160) - 1;

    // _hot, written by every action:
    //   totalSupply [0,95) | lastUpdateTime [95,127) | rewardPerTokenStored [127,255)
    //   bit 255 set: rewardPerTokenStored has outgrown 128 bits and is held in _bigPerToken
    uint256 private constant LU = 95;
    uint256 private constant RPT = 127;
    uint256 private constant BIG = 1 << 255;

    // _config, only read by user actions: rewardRate [0,96) | periodFinish [96,128) | paused [128]
    uint256 private constant PF = 96;
    uint256 private constant PAUSED = 1 << 128;

    // _accounts: balance [0,95), then either
    //   compact (bit 255 clear): userRewardPerTokenPaid [95,175) | rewards [175,255)
    //   full    (bit 255 set):   userRewardPerTokenPaid [95,255), rewards held in _bigRewards
    uint256 private constant PAID = 95;
    uint256 private constant REW = 175;
    uint256 private constant FULL = 1 << 255;

    /* ========== STATE VARIABLES ========== */

    uint256 private _hot;
    uint256 private _config;
    uint256 private _bigPerToken;
    mapping(address => uint256) private _accounts;
    mapping(address => uint256) private _bigRewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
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

    /* ========== OWNERSHIP ========== */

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

    /* ========== PAUSING ========== */

    function paused() public view returns (bool) {
        return _config & PAUSED != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused()) {
            return;
        }
        _config ^= PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _hot & MAX_STAKE;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _accounts[account] & MAX_STAKE;
    }

    function periodFinish() public view returns (uint256) {
        return (_config >> PF) & M32;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_hot >> LU) & M32;
    }

    function rewardRate() public view returns (uint256) {
        return _config & M96;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _stored(_hot);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        uint256 word = _accounts[account];
        return (word >> PAID) & (word < FULL ? M80 : M160);
    }

    function rewards(address account) external view returns (uint256) {
        uint256 word = _accounts[account];
        return word < FULL ? word >> REW : _bigRewards[account];
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        uint256 hot = _hot;
        uint256 supply = hot & MAX_STAKE;
        perToken = _stored(hot);
        if (supply != 0) {
            uint256 config = _config;
            uint256 time = (config >> PF) & M32;
            if (block.timestamp < time) time = block.timestamp;
            unchecked {
                // Cannot overflow: 32 bits * 96 bits * 60 bits.
                perToken += ((time - ((hot >> LU) & M32)) * (config & M96) * 1e18) / supply;
            }
        }
    }

    function earned(address account) external view returns (uint256) {
        uint256 word = _accounts[account];
        return _earned(account, word, rewardPerToken());
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 config = _config;
        require(config & PAUSED == 0, "This action cannot be performed while the contract is paused");
        (uint256 hot, uint256 perToken) = _accrue(config);
        uint256 word = _accounts[msg.sender];
        uint256 reward = _earned(msg.sender, word, perToken);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (hot & MAX_STAKE) + amount;
        if (supply > MAX_STAKE) {
            // Too large to hold. Let the token give its own refusal first, as it would have.
            _transferFrom(amount);
            _overflow();
        }
        unchecked {
            _hot = hot + amount;
            _save(msg.sender, (word & MAX_STAKE) + amount, perToken, reward);
        }
        _transferFrom(amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _enter();
        (uint256 hot, uint256 perToken) = _accrue(_config);
        uint256 word = _accounts[msg.sender];
        uint256 reward = _earned(msg.sender, word, perToken);
        require(amount > 0, "Cannot withdraw 0");
        uint256 balance = word & MAX_STAKE;
        if (amount > balance) _overflow();
        unchecked {
            // balance <= totalSupply, so neither can underflow.
            _hot = hot - amount;
            _save(msg.sender, balance - amount, perToken, reward);
        }
        _transfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() external {
        _enter();
        (uint256 hot, uint256 perToken) = _accrue(_config);
        _hot = hot;
        uint256 word = _accounts[msg.sender];
        uint256 reward = _earned(msg.sender, word, perToken);
        _save(msg.sender, word & MAX_STAKE, perToken, 0);
        if (reward > 0) {
            _transfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    function exit() external {
        _enter();
        uint256 word = _accounts[msg.sender];
        uint256 balance = word & MAX_STAKE;
        require(balance > 0, "Cannot withdraw 0");
        (uint256 hot, uint256 perToken) = _accrue(_config);
        uint256 reward = _earned(msg.sender, word, perToken);
        unchecked {
            _hot = hot - balance;
        }
        _save(msg.sender, 0, perToken, reward);
        _transfer(stakingToken, msg.sender, balance);
        emit Withdrawn(msg.sender, balance);
        if (reward > 0) {
            _save(msg.sender, 0, perToken, 0);
            _transfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 config = _config;
        (uint256 hot,) = _accrue(config);
        _hot = hot;

        uint256 duration = rewardsDuration;
        uint256 finish = (config >> PF) & M32;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * (config & M96);
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        if (rate > M96 || finish > M32) _overflow();
        _config = (_config & PAUSED) | rate | (finish << PF);
        // finish fits 32 bits, so block.timestamp does too.
        _hot = (hot & ~(M32 << LU)) | (block.timestamp << LU);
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    // Re-entry guard in transient storage.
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

    function _leave() private {
        assembly {
            tstore(0, 0)
        }
    }

    function _stored(uint256 hot) private view returns (uint256) {
        return hot < BIG ? (hot >> RPT) & M128 : _bigPerToken;
    }

    // Brings rewardPerTokenStored up to date. Returns the new _hot word, which the caller must store.
    function _accrue(uint256 config) private returns (uint256 hot, uint256 perToken) {
        hot = _hot;
        uint256 time = (config >> PF) & M32;
        if (block.timestamp < time) time = block.timestamp;
        perToken = _stored(hot);
        uint256 supply = hot & MAX_STAKE;
        if (supply != 0) {
            uint256 added;
            unchecked {
                added = ((time - ((hot >> LU) & M32)) * (config & M96) * 1e18) / supply;
            }
            if (added != 0) {
                unchecked {
                    perToken += added;
                }
                if (perToken <= M128) {
                    unchecked {
                        hot += added << RPT;
                    }
                } else {
                    if (perToken > M160) _overflow();
                    _bigPerToken = perToken;
                    hot |= BIG;
                }
            }
        }
        hot = (hot & ~(M32 << LU)) | (time << LU);
    }

    function _earned(address account, uint256 word, uint256 perToken) private view returns (uint256) {
        uint256 paid;
        uint256 stored;
        if (word < FULL) {
            paid = (word >> PAID) & M80;
            stored = word >> REW;
        } else {
            paid = (word >> PAID) & M160;
            stored = _bigRewards[account];
        }
        return ((word & MAX_STAKE) * (perToken - paid)) / 1e18 + stored;
    }

    // balance <= MAX_STAKE and perToken <= M160 are guaranteed by the callers.
    function _save(address account, uint256 balance, uint256 perToken, uint256 reward) private {
        if ((perToken | reward) <= M80) {
            _accounts[account] = balance | (perToken << PAID) | (reward << REW);
        } else {
            _accounts[account] = balance | (perToken << PAID) | FULL;
            _bigRewards[account] = reward;
        }
    }

    // Arithmetic panic, as checked maths raises.
    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // SafeERC20 behaviour (OpenZeppelin, MIT). The calldata is built past the free memory pointer
    // and is not kept.
    function _transfer(IERC20 token, address to, uint256 value) private {
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0xa9059cbb))
            mstore(add(data, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(data, 36), value)
        }
        _call(token, data, 68);
    }

    function _transferFrom(uint256 value) private {
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0x23b872dd))
            mstore(add(data, 4), caller())
            mstore(add(data, 36), address())
            mstore(add(data, 68), value)
        }
        _call(stakingToken, data, 100);
    }

    function _call(IERC20 token, uint256 data, uint256 length) private {
        bool success;
        uint256 size;
        assembly {
            success := call(gas(), token, 0, data, length, 0, 0)
            size := returndatasize()
        }
        // An answer proves there is code, except from a precompile (a low address).
        if (size == 0 || uint160(address(token)) <= 0xffff) {
            require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");
        if (size > 0) {
            // Return data is optional. A short or non-boolean answer reverts with no data, as abi.decode does.
            uint256 result;
            assembly {
                if lt(size, 0x20) { revert(0, 0) }
                returndatacopy(0, 0, 0x20)
                result := mload(0)
                if gt(result, 1) { revert(0, 0) }
            }
            require(result != 0, "SafeERC20: ERC20 operation did not succeed");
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
