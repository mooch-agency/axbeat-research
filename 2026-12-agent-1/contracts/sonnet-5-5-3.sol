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
    struct Pool { uint40 periodFinish; uint40 lastUpdate; uint80 rate; uint96 supply; }
    struct Cfg { uint248 rpt; bool paused; }
    struct User { uint96 balance; uint160 paid; }

    address public owner;
    uint64 private _rewardsDuration = 7 days;
    uint32 private _lastPauseTime;
    address public nominatedOwner;
    address public rewardsDistribution;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    Pool private _pool;
    Cfg private _cfg;
    mapping(address => User) private _users;
    mapping(address => uint256) public rewards;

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
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    /* views */
    function periodFinish() external view returns (uint256) { return _pool.periodFinish; }
    function rewardRate() external view returns (uint256) { return _pool.rate; }
    function rewardsDuration() external view returns (uint256) { return _rewardsDuration; }
    function lastUpdateTime() external view returns (uint256) { return _pool.lastUpdate; }
    function rewardPerTokenStored() external view returns (uint256) { return _cfg.rpt; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return _users[a].paid; }
    function lastPauseTime() external view returns (uint256) { return _lastPauseTime; }
    function paused() external view returns (bool) { return _cfg.paused; }
    function totalSupply() external view returns (uint256) { return _pool.supply; }
    function balanceOf(address account) external view returns (uint256) { return _users[account].balance; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _pool.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _pool;
        uint256 r = _cfg.rpt;
        if (p.supply == 0) return r;
        uint256 t = block.timestamp < p.periodFinish ? block.timestamp : p.periodFinish;
        return r + (((t - p.lastUpdate) * p.rate * 1e18) / p.supply);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _users[account];
        return (u.balance * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_pool.rate) * _rewardsDuration;
    }

    /* core */
    function _update(Pool memory p, address account) private returns (uint256 bal, uint256 rew, uint256 r) {
        Cfg memory c = _cfg;
        r = c.rpt;
        uint256 t = block.timestamp < p.periodFinish ? block.timestamp : p.periodFinish;
        if (p.supply != 0) {
            r = r + (((t - p.lastUpdate) * p.rate * 1e18) / p.supply);
            require(r <= type(uint248).max);
            if (r != c.rpt) {
                c.rpt = uint248(r);
                _cfg = c;
            }
        }
        require(r <= type(uint160).max);
        p.lastUpdate = uint40(t);
        User memory u = _users[account];
        bal = u.balance;
        rew = (bal * (r - u.paid)) / 1e18 + rewards[account];
    }

    function stake(uint256 amount) external nonReentrant {
        require(!_cfg.paused, "This action cannot be performed while the contract is paused");
        Pool memory p = _pool;
        (uint256 bal, uint256 rew, uint256 r) = _update(p, msg.sender);
        rewards[msg.sender] = rew;
        require(amount > 0, "Cannot stake 0");
        uint256 s = p.supply + amount;
        bal = bal + amount;
        require(s <= type(uint96).max);
        p.supply = uint96(s);
        _pool = p;
        _users[msg.sender] = User(uint96(bal), uint160(r));
        _call(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount, 100);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        _withdraw(amount);
    }

    function _withdraw(uint256 amount) private returns (Pool memory p) {
        p = _pool;
        (uint256 bal, uint256 rew, uint256 r) = _update(p, msg.sender);
        rewards[msg.sender] = rew;
        require(amount > 0, "Cannot withdraw 0");
        p.supply = uint96(p.supply - amount);
        _pool = p;
        _users[msg.sender] = User(uint96(bal - amount), uint160(r));
        _call(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount, 68);
        emit Withdrawn(msg.sender, amount);
    }

    function _pay(uint256 reward) private {
        rewards[msg.sender] = 0;
        _call(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), reward, 68);
        emit RewardPaid(msg.sender, reward);
    }

    function getReward() public nonReentrant {
        Pool memory p = _pool;
        (uint256 bal, uint256 rew, uint256 r) = _update(p, msg.sender);
        _pool = p;
        _users[msg.sender] = User(uint96(bal), uint160(r));
        if (rew > 0) {
            _pay(rew);
        } else {
            rewards[msg.sender] = 0;
        }
    }

    function exit() external nonReentrant {
        uint256 b = _users[msg.sender].balance;
        _withdraw(b);
        uint256 rew = rewards[msg.sender];
        if (rew > 0) _pay(rew);
    }

    function _call(address token, bytes4 sel, address a, address b, uint256 v, uint256 len) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rs;
        uint256 val;
        assembly {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 4), a)
            if eq(len, 100) {
                mstore(add(m, 36), b)
                mstore(add(m, 68), v)
            }
            if eq(len, 68) { mstore(add(m, 36), v) }
            ok := call(gas(), token, 0, m, len, m, 32)
            rs := returndatasize()
            val := mload(m)
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            if (rs < 32 || val > 1) revert();
            require(val == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* restricted */
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Pool memory p = _pool;
        Cfg memory c = _cfg;
        uint256 r = c.rpt;
        uint256 t = block.timestamp < p.periodFinish ? block.timestamp : p.periodFinish;
        if (p.supply != 0) {
            r = r + (((t - p.lastUpdate) * p.rate * 1e18) / p.supply);
            require(r <= type(uint248).max);
            c.rpt = uint248(r);
            _cfg = c;
        }
        uint256 dur = _rewardsDuration;
        uint256 rate;
        if (block.timestamp >= p.periodFinish) {
            rate = reward / dur;
        } else {
            rate = (reward + (p.periodFinish - block.timestamp) * p.rate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= type(uint80).max && block.timestamp + dur <= type(uint40).max);
        p.rate = uint80(rate);
        p.lastUpdate = uint40(block.timestamp);
        p.periodFinish = uint40(block.timestamp + dur);
        _pool = p;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _call(tokenAddress, IERC20.transfer.selector, owner, address(0), tokenAmount, 68);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 d) external onlyOwner {
        require(
            _pool.periodFinish == 0 || block.timestamp > _pool.periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(d <= type(uint64).max);
        _rewardsDuration = uint64(d);
        emit RewardsDurationUpdated(d);
    }

    function setRewardsDistribution(address _rd) external onlyOwner {
        rewardsDistribution = _rd;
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

    function setPaused(bool _paused) external onlyOwner {
        Cfg memory c = _cfg;
        if (_paused == c.paused) return;
        c.paused = _paused;
        _cfg = c;
        if (_paused) _lastPauseTime = uint32(block.timestamp);
        emit PauseChanged(_paused);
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
