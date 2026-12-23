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

contract StakingRewards {
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // slot: rate + supply
    uint128 private _rewardRate;
    uint128 private _totalSupply;
    // slot: times
    uint40 private _periodFinish;
    uint40 private _lastUpdateTime;
    bool private _paused;
    uint64 private _rewardsDuration = 7 days;

    uint256 public rewardPerTokenStored;

    struct User {
        uint128 balance;
        uint128 rewards;
    }
    mapping(address => User) private _users;
    mapping(address => uint256) public userRewardPerTokenPaid;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        assembly {
            if tload(0) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(36, 31)
                mstore(68, "ReentrancyGuard: reentrant call")
                revert(0, 100)
            }
            tstore(0, 1)
        }
        _;
        assembly {
            tstore(0, 0)
        }
    }

    /* ========== OWNED ========== */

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

    function paused() external view returns (bool) {
        return _paused;
    }

    function setPaused(bool _p) external onlyOwner {
        if (_p == _paused) {
            return;
        }
        _paused = _p;
        if (_p) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_p);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _rewardRate;
    }

    function rewardsDuration() external view returns (uint256) {
        return _rewardsDuration;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _lastUpdateTime;
    }

    function rewards(address account) external view returns (uint256) {
        return _users[account].rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) {
            return rewardPerTokenStored;
        }
        return rewardPerTokenStored + (((lastTimeRewardApplicable() - _lastUpdateTime) * _rewardRate * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _users[account];
        return (uint256(u.balance) * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + u.rewards;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rewardRate) * _rewardsDuration;
    }

    /* ========== MUTATIVE ========== */

    function _update(address account) private returns (uint256 supply, uint256 bal, uint256 rew) {
        supply = _totalSupply;
        uint256 stored = rewardPerTokenStored;
        uint256 pf = _periodFinish;
        uint256 last = block.timestamp < pf ? block.timestamp : pf;
        uint256 lu = _lastUpdateTime;
        if (supply != 0) {
            stored += ((last - lu) * _rewardRate * 1e18) / supply;
            rewardPerTokenStored = stored;
        }
        if (lu != last) _lastUpdateTime = uint40(last);
        User memory u = _users[account];
        uint256 paid = userRewardPerTokenPaid[account];
        bal = u.balance;
        rew = (bal * (stored - paid)) / 1e18 + u.rewards;
        if (paid != stored) userRewardPerTokenPaid[account] = stored;
    }

    function _save(address account, uint256 bal, uint256 rew) private {
        require(bal <= type(uint128).max && rew <= type(uint128).max, "Overflow");
        _users[account] = User(uint128(bal), uint128(rew));
    }

    function stake(uint256 amount) external nonReentrant {
        require(!_paused, "This action cannot be performed while the contract is paused");
        (uint256 supply, uint256 bal, uint256 rew) = _update(msg.sender);
        require(amount > 0, "Cannot stake 0");
        supply += amount;
        require(supply <= type(uint128).max, "Overflow");
        _totalSupply = uint128(supply);
        _save(msg.sender, bal + amount, rew);
        _safeCall(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 supply, uint256 bal, uint256 rew) = _update(msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint128(supply - amount);
        _save(msg.sender, bal - amount, rew);
        _safeCall(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (, uint256 bal, uint256 rew) = _update(msg.sender);
        if (rew > 0) {
            _save(msg.sender, bal, 0);
            _safeCall(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), rew);
            emit RewardPaid(msg.sender, rew);
        } else {
            _save(msg.sender, bal, 0);
        }
    }

    function exit() external nonReentrant {
        (uint256 supply, uint256 bal, uint256 rew) = _update(msg.sender);
        require(bal > 0, "Cannot withdraw 0");
        _totalSupply = uint128(supply - bal);
        _save(msg.sender, 0, 0);
        _safeCall(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), bal);
        emit Withdrawn(msg.sender, bal);
        if (rew > 0) {
            _safeCall(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    // transfer (to2 == 0) or transferFrom (from=to, to=to2)
    function _safeCall(address token, bytes4 sel, address a, address b, uint256 v) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rds;
        uint256 r;
        assembly {
            let p := mload(0x40)
            mstore(p, sel)
            mstore(add(p, 4), a)
            let n := 68
            switch b
            case 0 {
                mstore(add(p, 36), v)
            }
            default {
                mstore(add(p, 36), b)
                mstore(add(p, 68), v)
                n := 100
            }
            ok := call(gas(), token, 0, p, n, 0, 0x20)
            rds := returndatasize()
            r := mload(0)
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rds > 0) {
            if (rds < 32 || r > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(r == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== RESTRICTED ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _update(address(0));
        uint256 duration = _rewardsDuration;
        uint256 rate;
        if (block.timestamp >= _periodFinish) {
            rate = reward / duration;
        } else {
            uint256 remaining = _periodFinish - block.timestamp;
            uint256 leftover = remaining * _rewardRate;
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= type(uint128).max, "Overflow");
        _rewardRate = uint128(rate);
        _lastUpdateTime = uint40(block.timestamp);
        _periodFinish = uint40(block.timestamp + duration);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeCall(tokenAddress, IERC20.transfer.selector, owner, address(0), tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _d) external onlyOwner {
        require(
            _periodFinish == 0 || block.timestamp > _periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_d <= type(uint64).max, "Overflow");
        _rewardsDuration = uint64(_d);
        emit RewardsDurationUpdated(_d);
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
