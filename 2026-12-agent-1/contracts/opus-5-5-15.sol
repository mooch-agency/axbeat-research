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
    struct Pool {
        uint120 rate;
        uint40 finish;
        uint96 supply;
    }
    Pool private _pool;

    // slot B
    struct Acc {
        uint176 rpt;
        uint40 lut;
        bool paused;
    }
    Acc private _acc;

    uint256 public rewardsDuration;

    struct User {
        uint96 balance;
        uint160 paid;
    }
    mapping(address => User) private _users;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsDuration = 7 days;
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
        address n = nominatedOwner;
        require(msg.sender == n, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, n);
        owner = n;
        nominatedOwner = address(0);
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== PAUSABLE ========== */

    function paused() external view returns (bool) {
        return _acc.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == _acc.paused) {
            return;
        }
        _acc.paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        bool entered;
        assembly {
            entered := tload(0)
        }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(0, 0)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _pool.finish;
    }

    function rewardRate() external view returns (uint256) {
        return _pool.rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _acc.lut;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _acc.rpt;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _users[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _pool.supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _pool.finish;
        return block.timestamp < f ? block.timestamp : f;
    }

    function _rpt(Pool memory p, Acc memory a) private view returns (uint256 rpt, uint256 lta) {
        lta = block.timestamp < p.finish ? block.timestamp : p.finish;
        rpt = a.rpt;
        if (p.supply != 0) {
            rpt = rpt + (((lta - a.lut) * p.rate * 1e18) / p.supply);
        }
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rpt(_pool, _acc);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _users[account];
        return (uint256(u.balance) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_pool.rate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _panicOverflow() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    // Updates global accumulators and returns the user's updated record (not yet stored) and the rpt.
    function _update(address account) private returns (uint256 supply, uint256 bal, uint256 rew, uint256 rpt, uint256 rewOld) {
        Pool memory p = _pool;
        Acc memory a = _acc;
        uint256 lta;
        (rpt, lta) = _rpt(p, a);
        if (rpt != a.rpt || lta != a.lut) {
            if (rpt > type(uint160).max) _panicOverflow();
            a.rpt = uint176(rpt);
            a.lut = uint40(lta);
            _acc = a;
        }
        supply = p.supply;
        User memory u = _users[account];
        bal = u.balance;
        rewOld = rewards[account];
        rew = (bal * (rpt - u.paid)) / 1e18 + rewOld;
    }

    function _setUser(address account, uint256 bal, uint256 rpt, uint256 rew, uint256 rewOld) private {
        _users[account] = User(uint96(bal), uint160(rpt));
        if (rew != rewOld) rewards[account] = rew;
    }

    function _call(address token, bytes memory data) private {
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            ok := call(gas(), token, 0, add(data, 0x20), mload(data), 0, 0x20)
            rs := returndatasize()
            rv := mload(0)
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        } else {
            if (rs < 32 || rv > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require(!_acc.paused, "This action cannot be performed while the contract is paused");
        (uint256 supply, uint256 bal, uint256 rew, uint256 rpt, uint256 rewOld) = _update(msg.sender);
        require(amount > 0, "Cannot stake 0");
        supply += amount;
        if (supply > type(uint96).max) _panicOverflow();
        _pool.supply = uint96(supply);
        _setUser(msg.sender, bal + amount, rpt, rew, rewOld);
        _call(address(stakingToken), abi.encodeWithSelector(IERC20.transferFrom.selector, msg.sender, address(this), amount));
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount, uint256 supply, uint256 bal) private returns (uint256) {
        require(amount > 0, "Cannot withdraw 0");
        _pool.supply = uint96(supply - amount);
        bal -= amount;
        _call(address(stakingToken), abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, amount));
        emit Withdrawn(msg.sender, amount);
        return bal;
    }

    function withdraw(uint256 amount) external {
        _enter();
        (uint256 supply, uint256 bal, uint256 rew, uint256 rpt, uint256 rewOld) = _update(msg.sender);
        if (amount > supply || amount > bal) _panicOverflow();
        _setUser(msg.sender, bal - amount, rpt, rew, rewOld);
        _withdraw(amount, supply, bal);
        _leave();
    }

    function _payReward(uint256 rew) private {
        if (rew > 0) {
            _call(address(rewardsToken), abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, rew));
            emit RewardPaid(msg.sender, rew);
        }
    }

    function getReward() external {
        _enter();
        (, uint256 bal, uint256 rew, uint256 rpt, uint256 rewOld) = _update(msg.sender);
        _setUser(msg.sender, bal, rpt, 0, rewOld);
        _payReward(rew);
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 supply, uint256 bal, uint256 rew, uint256 rpt, uint256 rewOld) = _update(msg.sender);
        if (bal > supply) _panicOverflow();
        _setUser(msg.sender, 0, rpt, 0, rewOld);
        _withdraw(bal, supply, bal);
        _payReward(rew);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Pool memory p = _pool;
        Acc memory a = _acc;
        (uint256 rpt, ) = _rpt(p, a);
        if (rpt > type(uint160).max) _panicOverflow();
        a.rpt = uint176(rpt);
        a.lut = uint40(block.timestamp);
        _acc = a;

        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= p.finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = p.finish - block.timestamp;
            uint256 leftover = remaining * p.rate;
            rate = (reward + leftover) / duration;
        }

        uint256 balance = IERC20(rewardsToken).balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 fin = block.timestamp + duration;
        if (rate > type(uint120).max || fin > type(uint40).max) _panicOverflow();
        p.rate = uint120(rate);
        p.finish = uint40(fin);
        _pool = p;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _call(tokenAddress, abi.encodeWithSelector(IERC20.transfer.selector, owner, tokenAmount));
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 f = _pool.finish;
        require(
            f == 0 || block.timestamp > f,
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
