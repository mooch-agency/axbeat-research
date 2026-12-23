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

    struct R { uint128 rate; uint64 finish; uint64 last; }
    R private _r;
    uint256 public rewardPerTokenStored;
    // packed hot state
    uint96 private _totalSupply;
    uint64 private _duration = 7 days;
    bool public paused;
    bool private _entered;

    struct U { uint96 bal; uint160 rew; }
    mapping(address => U) private _u;
    mapping(address => uint256) public userRewardPerTokenPaid;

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

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused) return;
        paused = _paused;
        if (_paused) lastPauseTime = block.timestamp;
        emit PauseChanged(_paused);
    }

    /* views */
    function totalSupply() external view returns (uint256) { return _totalSupply; }
    function balanceOf(address a) external view returns (uint256) { return _u[a].bal; }
    function rewards(address a) external view returns (uint256) { return _u[a].rew; }
    function rewardRate() external view returns (uint256) { return _r.rate; }
    function periodFinish() external view returns (uint256) { return _r.finish; }
    function lastUpdateTime() external view returns (uint256) { return _r.last; }
    function rewardsDuration() external view returns (uint256) { return _duration; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _r.finish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        R memory r = _r;
        (uint256 rpt, ) = _rpt(r, _totalSupply);
        return rpt;
    }

    function _rpt(R memory r, uint256 supply) private view returns (uint256 rpt, uint256 t) {
        rpt = rewardPerTokenStored;
        t = block.timestamp < r.finish ? block.timestamp : r.finish;
        if (supply != 0) {
            rpt += ((t - r.last) * r.rate * 1e18) / supply;
        }
    }

    function earned(address a) public view returns (uint256) {
        U memory u = _u[a];
        return (uint256(u.bal) * (rewardPerToken() - userRewardPerTokenPaid[a])) / 1e18 + u.rew;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_r.rate) * _duration;
    }

    /* mutative */
    // updates global + user state; returns user's balance, accrued rewards
    function _update(address a, R memory r, uint256 supply) private returns (uint256 bal, uint256 rew) {
        (uint256 rpt, uint256 t) = _rpt(r, supply);
        if (rpt != rewardPerTokenStored) rewardPerTokenStored = rpt;
        if (t != r.last) { _r.last = uint64(t); }
        U memory u = _u[a];
        bal = u.bal;
        rew = (bal * (rpt - userRewardPerTokenPaid[a])) / 1e18 + u.rew;
        userRewardPerTokenPaid[a] = rpt;
    }

    function stake(uint256 amount) external {
        require(!_entered, "ReentrancyGuard: reentrant call");
        require(!paused, "This action cannot be performed while the contract is paused");
        _entered = true;
        R memory r = _r;
        uint256 supply = _totalSupply;
        (uint256 bal, uint256 rew) = _update(msg.sender, r, supply);
        require(amount > 0, "Cannot stake 0");
        _totalSupply = _c96(supply + amount);
        _u[msg.sender] = U(_c96(bal + amount), _c160(rew));
        _pull(address(stakingToken), msg.sender, amount);
        emit Staked(msg.sender, amount);
        _entered = false;
    }

    function withdraw(uint256 amount) public {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
        _withdraw(amount, false);
        _entered = false;
    }

    function _withdraw(uint256 amount, bool all) private {
        R memory r = _r;
        uint256 supply = _totalSupply;
        (uint256 bal, uint256 rew) = _update(msg.sender, r, supply);
        if (all) amount = bal;
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint96(supply - amount);
        bal = bal - amount;
        if (all) {
            _u[msg.sender] = U(uint96(bal), 0);
        } else {
            _u[msg.sender] = U(uint96(bal), _c160(rew));
        }
        _push(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (all && rew > 0) {
            _push(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    function getReward() public {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
        R memory r = _r;
        (uint256 bal, uint256 rew) = _update(msg.sender, r, _totalSupply);
        if (rew > 0) {
            _u[msg.sender] = U(uint96(bal), 0);
            _push(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        } else {
            _u[msg.sender] = U(uint96(bal), 0);
        }
        _entered = false;
    }

    function exit() external {
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
        _withdraw(0, true);
        _entered = false;
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        R memory r = _r;
        (uint256 rpt, uint256 t) = _rpt(r, _totalSupply);
        rewardPerTokenStored = rpt;
        uint256 dur = _duration;
        uint256 rate;
        if (block.timestamp >= r.finish) {
            rate = reward / dur;
        } else {
            rate = (reward + (r.finish - block.timestamp) * r.rate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        _r = R(uint128(rate), _c64(block.timestamp + dur), uint64(block.timestamp));
        emit RewardAdded(reward);
        t;
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _push(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 d) external onlyOwner {
        uint256 pf = _r.finish;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        _duration = _c64(d);
        emit RewardsDurationUpdated(d);
    }

    function _c96(uint256 v) private pure returns (uint96) { require(v <= type(uint96).max); return uint96(v); }
    function _c160(uint256 v) private pure returns (uint160) { require(v <= type(uint160).max); return uint160(v); }
    function _c64(uint256 v) private pure returns (uint64) { require(v <= type(uint64).max); return uint64(v); }

    function _push(address token, address to, uint256 value) private {
        _callTok(token, abi.encodeWithSelector(IERC20.transfer.selector, to, value));
    }

    function _pull(address token, address from, uint256 value) private {
        _callTok(token, abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), value));
    }

    function _callTok(address token, bytes memory data) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        (bool success, bytes memory returndata) = token.call(data);
        require(success, "SafeERC20: low-level call failed");
        if (returndata.length > 0) {
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }
}
