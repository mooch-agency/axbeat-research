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

// Gas-optimised. Token calls behave as OpenZeppelin SafeERC20 (MIT), the re-entry guard is in transient storage.
//
// Storage packing:
//   _reward : rewardPerTokenStored (176) | lastUpdateTime (40) | periodFinish (40)
//   _pool   : totalSupply (128) | rewardRate (120) | paused (8)
//   _users  : balance (92) | rewards (86) | rewardPerTokenPaid (77) | big flag (1)
// If an account's rewards or paid value do not fit, the flag is set and both live in their own slots.
// Values too large for their field are refused, never truncated.
contract StakingRewards {
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M77 = (1 << 77) - 1;
    uint256 private constant M86 = (1 << 86) - 1;
    uint256 private constant M92 = (1 << 92) - 1;
    uint256 private constant M120 = (1 << 120) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M176 = (1 << 176) - 1;
    uint256 private constant PAUSED = 1 << 248;
    uint256 private constant BIG = 1 << 255;

    /* ========== STATE VARIABLES ========== */

    uint256 private _reward;
    uint256 private _pool;
    mapping(address => uint256) private _users;
    mapping(address => uint256) private _bigPaid;
    mapping(address => uint256) private _bigRewards;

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

    /* ========== OWNERSHIP AND PAUSING ========== */

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function paused() public view returns (bool) {
        return _pool >= PAUSED;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused()) {
            return;
        }
        _pool ^= PAUSED;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _pool & M128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account] & M92;
    }

    function periodFinish() public view returns (uint256) {
        return _reward >> 216;
    }

    function rewardRate() public view returns (uint256) {
        return (_pool >> 128) & M120;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_reward >> 176) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _reward & M176;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (paid, ) = _account(account, _users[account]);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward) = _account(account, _users[account]);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256 perToken) {
        (perToken, ) = _current(_reward, _pool);
    }

    function earned(address account) external view returns (uint256) {
        uint256 user = _users[account];
        (uint256 paid, uint256 reward) = _account(account, user);
        return ((user & M92) * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _current(uint256 r, uint256 pool) private view returns (uint256 perToken, uint256 applicable) {
        unchecked {
            perToken = r & M176;
            applicable = r >> 216;
            if (block.timestamp < applicable) applicable = block.timestamp;
            uint256 supply = pool & M128;
            if (supply != 0) {
                // at most 2^40 * 2^120 * 2^60, so this cannot overflow
                perToken += ((applicable - ((r >> 176) & M40)) * ((pool >> 128) & M120) * 1e18) / supply;
            }
        }
    }

    function _account(address account, uint256 user) private view returns (uint256 paid, uint256 reward) {
        if (user < BIG) {
            paid = user >> 178;
            reward = (user >> 92) & M86;
        } else {
            paid = _bigPaid[account];
            reward = _bigRewards[account];
        }
    }

    function _store(address account, uint256 balance, uint256 paid, uint256 reward) private {
        if (paid <= M77 && reward <= M86) {
            unchecked {
                _users[account] = balance | (reward << 92) | (paid << 178);
            }
        } else {
            _users[account] = balance | BIG;
            _bigPaid[account] = paid;
            _bigRewards[account] = reward;
        }
    }

    function _updateGlobal(uint256 pool) private returns (uint256 perToken) {
        uint256 r = _reward;
        uint256 applicable;
        (perToken, applicable) = _current(r, pool);
        require(perToken <= M176);
        unchecked {
            _reward = perToken | (applicable << 176) | ((r >> 216) << 216);
        }
    }

    /// Updates the global figures and returns the caller's, which the caller of this must store.
    function _update(uint256 pool) private returns (uint256 balance, uint256 perToken, uint256 reward) {
        perToken = _updateGlobal(pool);
        uint256 user = _users[msg.sender];
        uint256 paid;
        (paid, reward) = _account(msg.sender, user);
        balance = user & M92;
        reward = (balance * (perToken - paid)) / 1e18 + reward;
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

    function _leave() private {
        assembly {
            tstore(0, 0)
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 pool = _pool;
        require(pool < PAUSED, "This action cannot be performed while the contract is paused");
        (uint256 balance, uint256 perToken, uint256 reward) = _update(pool);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (pool & M128) + amount;
        balance += amount;
        if (balance > M92 || supply > M128) {
            // let the token give its usual refusal first
            _pull(amount);
            revert("Amount too large");
        }
        unchecked {
            _pool = pool + amount;
        }
        _store(msg.sender, balance, perToken, reward);
        _pull(amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        uint256 pool = _pool;
        (uint256 balance, uint256 perToken, uint256 reward) = _update(pool);
        _withdraw(pool, amount, balance, perToken, reward);
        _leave();
    }

    function _withdraw(uint256 pool, uint256 amount, uint256 balance, uint256 perToken, uint256 reward) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply = (pool & M128) - amount;
        balance -= amount;
        _pool = (pool & ~M128) | supply;
        _store(msg.sender, balance, perToken, reward);
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external {
        _enter();
        (uint256 balance, uint256 perToken, uint256 reward) = _update(_pool);
        _store(msg.sender, balance, perToken, 0);
        if (reward > 0) _pay(reward);
        _leave();
    }

    function exit() external {
        _enter();
        uint256 pool = _pool;
        (uint256 balance, uint256 perToken, uint256 reward) = _update(pool);
        _withdraw(pool, balance, balance, perToken, reward);
        // Within one block nothing that can run during the transfer changes what the caller has earned.
        if (reward > 0) {
            _store(msg.sender, 0, perToken, 0);
            _pay(reward);
        }
        _leave();
    }

    function _pay(uint256 reward) private {
        _transfer(address(rewardsToken), msg.sender, reward);
        emit RewardPaid(msg.sender, reward);
    }

    /// token.transfer(to, amount). The calldata is built past the free memory pointer and not kept.
    function _transfer(address token, address to, uint256 amount) private {
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0xa9059cbb))
            mstore(add(data, 4), to)
            mstore(add(data, 36), amount)
        }
        _safeCall(token, data, 68);
    }

    /// stakingToken.transferFrom(msg.sender, address(this), amount)
    function _pull(uint256 amount) private {
        uint256 data;
        assembly {
            data := mload(0x40)
            mstore(data, shl(224, 0x23b872dd))
            mstore(add(data, 4), caller())
            mstore(add(data, 36), address())
            mstore(add(data, 68), amount)
        }
        _safeCall(address(stakingToken), data, 100);
    }

    function _safeCall(address token, uint256 data, uint256 length) private {
        bool success;
        uint256 size;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, data, length, 0, 0)
            size := returndatasize()
            if gt(size, 31) {
                returndatacopy(0, 0, 32)
                word := mload(0)
            }
        }
        // The code check is only needed when the call did not clearly reach a contract.
        if (!success || size == 0 || uint160(token) <= 0xffff) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            require(success, "SafeERC20: low-level call failed");
        }
        if (size != 0) {
            // as abi.decode(returndata, (bool))
            if (size < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _updateGlobal(_pool);

        uint256 duration = rewardsDuration;
        uint256 finish = periodFinish();
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 leftover = (finish - block.timestamp) * rewardRate();
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        finish = block.timestamp + duration;
        require(rate <= M120 && finish <= M40, "Provided reward too high");

        _pool = (_pool & ~(M120 << 128)) | (rate << 128);
        _reward = (_reward & M176) | (block.timestamp << 176) | (finish << 216);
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
