// Each function has its own lock, so stake can be re-entered through withdraw.
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}
interface IERC20Detailed { function symbol() external view returns (string memory); }

// OpenZeppelin 2.3.0 semantics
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
        if (returndata.length > 0) require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
    }
}



contract Owned {
    address public owner;
    address public nominatedOwner;
    constructor(address _owner) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
    }
    function nominateNewOwner(address _owner) external onlyOwner { nominatedOwner = _owner; emit OwnerNominated(_owner); }
    function acceptOwnership() external {
        require(msg.sender == nominatedOwner, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, nominatedOwner);
        owner = nominatedOwner;
        nominatedOwner = address(0);
    }
    modifier onlyOwner() { require(msg.sender == owner, "Only the contract owner may perform this action"); _; }
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}

abstract contract Pausable is Owned {
    uint256 public lastPauseTime;
    bool public paused;
    constructor() { require(owner != address(0), "Owner must be set"); }
    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused) return;
        paused = _paused;
        if (paused) lastPauseTime = block.timestamp;
        emit PauseChanged(paused);
    }
    event PauseChanged(bool isPaused);
    modifier notPaused() { require(!paused, "This action cannot be performed while the contract is paused"); _; }
}

abstract contract RewardsDistributionRecipient is Owned {
    address public rewardsDistribution;
    function notifyRewardAmount(uint256 reward) external virtual;
    modifier onlyRewardsDistribution() { require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract"); _; }
    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner { rewardsDistribution = _rewardsDistribution; }
}



// Hand-written "careful" optimisation: no integer type is narrowed, so behaviour is identical over the whole uint256 domain.
contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public periodFinish;
    uint256 public rewardRate;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastUpdateTime;
    uint256 public rewardPerTokenStored;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;
    uint256 private _totalSupply;
    mapping(address => uint256) private _balances;
    bool private transient _locked;

    bool private transient _lockedB;
    modifier lockB() { require(!_lockedB, "ReentrancyGuard: reentrant call"); _lockedB = true; _; _lockedB = false; }
    modifier nonReentrant() {
        require(!_locked, "ReentrancyGuard: reentrant call");
        _locked = true;
        _;
        _locked = false;
    }

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) Owned(_owner) {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    function totalSupply() external view returns (uint256) { return _totalSupply; }
    function balanceOf(address account) external view returns (uint256) { return _balances[account]; }
    function lastTimeRewardApplicable() public view returns (uint256) { uint256 pf = periodFinish; return block.timestamp < pf ? block.timestamp : pf; }
    function rewardPerToken() public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + (lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * 1e18 / supply;
    }
    function earned(address account) public view returns (uint256) {
        return _balances[account] * (rewardPerToken() - userRewardPerTokenPaid[account]) / 1e18 + rewards[account];
    }
    function getRewardForDuration() external view returns (uint256) { return rewardRate * rewardsDuration; }

    // writes the global accumulator and the user's paid marker; returns what callers need
    function _checkpoint(address account) private returns (uint256 supply, uint256 bal, uint256 owed, uint256 stored) {
        supply = _totalSupply;
        uint256 rpt = rewardPerTokenStored;
        uint256 pf = periodFinish;
        uint256 t = block.timestamp < pf ? block.timestamp : pf;
        if (supply != 0) {
            uint256 last = lastUpdateTime;
            if (t != last) {
                rpt = rpt + (t - last) * rewardRate * 1e18 / supply;
                rewardPerTokenStored = rpt;
                lastUpdateTime = t;
            }
        } else {
            lastUpdateTime = t;
        }
        bal = _balances[account];
        stored = rewards[account];
        uint256 paid = userRewardPerTokenPaid[account];
        owed = bal * (rpt - paid) / 1e18 + stored;
        if (paid != rpt) userRewardPerTokenPaid[account] = rpt;
    }

    function stake(uint256 amount) external lockB notPaused {
        (uint256 supply, uint256 bal, uint256 owed, uint256 stored) = _checkpoint(msg.sender);
        if (owed != stored) rewards[msg.sender] = owed;
        require(amount > 0, "Cannot stake 0");
        _totalSupply = supply + amount;
        unchecked { _balances[msg.sender] = bal + amount; }
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }
    function withdraw(uint256 amount) external nonReentrant {
        (uint256 supply, uint256 bal, uint256 owed, uint256 stored) = _checkpoint(msg.sender);
        if (owed != stored) rewards[msg.sender] = owed;
        require(amount > 0, "Cannot withdraw 0");
        _balances[msg.sender] = bal - amount;
        unchecked { _totalSupply = supply - amount; }
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }
    function getReward() external nonReentrant {
        (, , uint256 owed, uint256 stored) = _checkpoint(msg.sender);
        if (stored != 0) rewards[msg.sender] = 0;
        if (owed > 0) {
            rewardsToken.safeTransfer(msg.sender, owed);
            emit RewardPaid(msg.sender, owed);
        }
    }
    function exit() external nonReentrant {
        (uint256 supply, uint256 bal, uint256 owed, uint256 stored) = _checkpoint(msg.sender);
        require(bal > 0, "Cannot withdraw 0");
        unchecked { _totalSupply = supply - bal; }
        _balances[msg.sender] = 0;
        if (stored != 0) rewards[msg.sender] = 0;
        stakingToken.safeTransfer(msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (owed > 0) {
            rewardsToken.safeTransfer(msg.sender, owed);
            emit RewardPaid(msg.sender, owed);
        }
    }

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 supply = _totalSupply;
        uint256 pf = periodFinish;
        if (supply != 0) {
            uint256 t = block.timestamp < pf ? block.timestamp : pf;
            rewardPerTokenStored = rewardPerTokenStored + (t - lastUpdateTime) * rewardRate * 1e18 / supply;
        }
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            rate = (reward + (pf - block.timestamp) * rewardRate) / dur;
        }
        rewardRate = rate;
        require(rate <= rewardsToken.balanceOf(address(this)) / dur, "Provided reward too high");
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + dur;
        emit RewardAdded(reward);
    }
    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(IERC20Detailed(tokenAddress).symbol())));
        require(tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX, "Cannot withdraw the staking or rewards tokens");
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }
    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(periodFinish == 0 || block.timestamp > periodFinish, "Previous rewards period must be complete before changing the duration for the new period");
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
