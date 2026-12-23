// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard.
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
    /* ========== STATE ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;

    // slot A
    uint160 private _rpt;
    uint40 private _lastUpdate;
    uint40 private _periodFinish;
    // slot B
    uint96 private _rate;
    uint96 private _totalSupply;
    bool public paused;
    // slot C
    uint256 public rewardsDuration = 7 days;

    // balance (low 96 bits) | paid (high 160 bits)
    mapping(address => uint256) private _user;
    mapping(address => uint256) public rewards;

    bool private transient _locked;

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

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    modifier nonReentrant() {
        require(!_locked, "ReentrancyGuard: reentrant call");
        _locked = true;
        _;
        _locked = false;
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _lastUpdate;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _rpt;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _user[account] >> 96;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return uint96(_user[account]);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rptCalc(uint256 rpt, uint256 lu, uint256 pf, uint256 rate, uint256 ts)
        private
        view
        returns (uint256 r, uint256 lta)
    {
        lta = block.timestamp < pf ? block.timestamp : pf;
        r = rpt;
        if (ts != 0) {
            r = rpt + (((lta - lu) * rate * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r,) = _rptCalc(_rpt, _lastUpdate, _periodFinish, _rate, _totalSupply);
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _user[account];
        return (uint256(uint96(u)) * (rewardPerToken() - (u >> 96))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _panicOverflow() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // Updates global state; returns new rpt and current totalSupply.
    function _updateGlobal() private returns (uint256 rpt, uint256 ts) {
        uint256 lu = _lastUpdate;
        uint256 pf = _periodFinish;
        ts = _totalSupply;
        uint256 lta;
        (rpt, lta) = _rptCalc(_rpt, lu, pf, _rate, ts);
        if (rpt > type(uint160).max) _panicOverflow();
        _rpt = uint160(rpt);
        _lastUpdate = uint40(lta);
    }

    // returns (balance, rewards) after update; writes paid.
    function _updateUser(address account, uint256 rpt) private returns (uint256 bal, uint256 rew) {
        uint256 u = _user[account];
        bal = uint96(u);
        rew = (bal * (rpt - (u >> 96))) / 1e18 + rewards[account];
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        _call(token, abi.encodeWithSelector(IERC20.transfer.selector, to, value));
    }

    function _call(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        bool success;
        uint256 rds;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, add(data, 0x20), mload(data), 0, 0x20)
            rds := returndatasize()
            word := mload(0)
        }
        require(success, "SafeERC20: low-level call failed");
        if (rds > 0) {
            if (rds < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        require(!paused, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        ts += amount;
        bal += amount;
        if (ts > type(uint96).max) _panicOverflow();
        _totalSupply = uint96(ts);
        _user[msg.sender] = (rpt << 96) | bal;
        rewards[msg.sender] = rew;
        _call(stakingToken, abi.encodeWithSelector(IERC20.transferFrom.selector, msg.sender, address(this), amount));
        emit Staked(msg.sender, amount);
    }

    function _withdraw(uint256 amount, uint256 rpt, uint256 ts, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        ts -= amount;
        bal -= amount;
        _totalSupply = uint96(ts);
        _user[msg.sender] = (rpt << 96) | bal;
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt);
        rewards[msg.sender] = rew;
        _withdraw(amount, rpt, ts, bal);
    }

    function _payReward(uint256 reward) private {
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function getReward() external nonReentrant {
        (uint256 rpt,) = _updateGlobal();
        (uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt);
        _user[msg.sender] = (rpt << 96) | bal;
        if (rew > 0) {
            rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    function exit() external nonReentrant {
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 rew) = _updateUser(msg.sender, rpt);
        require(bal > 0, "Cannot withdraw 0");
        _totalSupply = uint96(ts - bal);
        _user[msg.sender] = rpt << 96;
        if (rew > 0) {
            rewards[msg.sender] = 0;
        }
        _safeTransfer(stakingToken, msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (rew > 0) {
            _safeTransfer(rewardsToken, msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _updateGlobal();
        uint256 duration = rewardsDuration;
        uint256 pf = _periodFinish;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * _rate;
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        uint256 newPf = block.timestamp + duration;
        if (rate > type(uint96).max || newPf > type(uint40).max) _panicOverflow();
        _rate = uint96(rate);
        _lastUpdate = uint40(block.timestamp);
        _periodFinish = uint40(newPf);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _periodFinish;
        require(
            pf == 0 || block.timestamp > pf,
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
