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


contract StakingRewards {
    using SafeERC20 for IERC20;

    address public owner;
    uint64 public lastPauseTime;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint64 public rewardsDuration = 7 days;

    uint64 public periodFinish;
    uint64 public lastUpdateTime;
    uint96 public rewardRate;
    bool public paused;

    uint160 public rewardPerTokenStored;
    uint96 private _totalSupply;

    struct User { uint96 bal; uint160 paid; }
    mapping(address => User) private _users;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    /* Owned */
    function nominateNewOwner(address _owner) external onlyOwner {
        nominatedOwner = _owner;
        emit OwnerNominated(_owner);
    }

    function acceptOwnership() external {
        address n = nominatedOwner;
        require(msg.sender == n, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, n);
        owner = n;
        nominatedOwner = address(0);
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused) {
            return;
        }
        paused = _paused;
        if (_paused) {
            lastPauseTime = uint64(block.timestamp);
        }
        emit PauseChanged(_paused);
    }

    /* views */
    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].bal;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _users[account].paid;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 ts = _totalSupply;
        if (ts == 0) {
            return rewardPerTokenStored;
        }
        return rewardPerTokenStored + (((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * 1e18) / ts);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _users[account];
        return (uint256(u.bal) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(rewardRate) * rewardsDuration;
    }

    /* internal: update global reward state, returns new rpt and supply */
    function _update() private returns (uint256 rpt, uint256 ts) {
        rpt = rewardPerTokenStored;
        ts = _totalSupply;
        uint256 pf = periodFinish;
        uint256 t = block.timestamp < pf ? block.timestamp : pf;
        uint256 lu = lastUpdateTime;
        if (t != lu) {
            if (ts != 0) {
                rpt += ((t - lu) * rewardRate * 1e18) / ts;
                rewardPerTokenStored = uint160(rpt);
                require(rpt <= type(uint160).max);
            }
            lastUpdateTime = uint64(t);
        }
    }

    /* mutative */
    function stake(uint256 amount) external nonReentrant {
        require(!paused, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 ts) = _update();
        User memory u = _users[msg.sender];
        uint256 e = (uint256(u.bal) * (rpt - u.paid)) / 1e18;
        if (e != 0) rewards[msg.sender] += e;
        require(amount > 0, "Cannot stake 0");
        require(amount <= type(uint96).max);
        ts += amount;
        uint256 nb = u.bal + amount;
        require(ts <= type(uint96).max);
        _totalSupply = uint96(ts);
        _users[msg.sender] = User(uint96(nb), uint160(rpt));
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 rpt, uint256 ts) = _update();
        User memory u = _users[msg.sender];
        uint256 e = (uint256(u.bal) * (rpt - u.paid)) / 1e18;
        if (e != 0) rewards[msg.sender] += e;
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint96(ts - amount);
        _users[msg.sender] = User(uint96(u.bal - amount), uint160(rpt));
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        (uint256 rpt, ) = _update();
        User memory u = _users[msg.sender];
        uint256 reward = (uint256(u.bal) * (rpt - u.paid)) / 1e18 + rewards[msg.sender];
        if (u.paid != rpt) _users[msg.sender].paid = uint160(rpt);
        if (reward > 0) {
            rewards[msg.sender] = 0;
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external nonReentrant {
        (uint256 rpt, uint256 ts) = _update();
        User memory u = _users[msg.sender];
        uint256 reward = (uint256(u.bal) * (rpt - u.paid)) / 1e18 + rewards[msg.sender];
        uint256 amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint96(ts - amount);
        _users[msg.sender] = User(0, uint160(rpt));
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            rewards[msg.sender] = 0;
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _update();
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= periodFinish) {
            rate = reward / dur;
        } else {
            rate = (reward + (periodFinish - block.timestamp) * rewardRate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= type(uint96).max);
        rewardRate = uint96(rate);
        lastUpdateTime = uint64(block.timestamp);
        periodFinish = uint64(block.timestamp + dur);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            periodFinish == 0 || block.timestamp > periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_rewardsDuration <= type(uint64).max);
        rewardsDuration = uint64(_rewardsDuration);
        emit RewardsDurationUpdated(_rewardsDuration);
    }
}
