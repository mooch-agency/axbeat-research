// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28. Gas-optimised.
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

    struct Acc {
        uint224 rewardPerTokenStored;
        uint32 lastUpdateTime;
    }

    struct Global {
        uint32 periodFinish;
        uint88 rewardRate;
        uint96 totalSupply;
        bool paused;
    }

    struct User {
        uint128 balance;
        uint128 rewards;
    }

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;

    Global private _g;
    Acc private _a;
    uint256 public rewardsDuration = 7 days;

    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => User) private _u;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant _GUARD = 0x5a4e1c7f;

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

    /* ========== PAUSABLE ========== */

    function paused() external view returns (bool) {
        return _g.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == _g.paused) {
            return;
        }
        _g.paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        uint256 s;
        assembly {
            s := tload(_GUARD)
        }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(_GUARD, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(_GUARD, 0)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _g.periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _g.rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _a.lastUpdateTime;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _a.rewardPerTokenStored;
    }

    function rewards(address account) external view returns (uint256) {
        return _u[account].rewards;
    }

    function totalSupply() external view returns (uint256) {
        return _g.totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _g.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(Global memory g, Acc memory a, uint256 lt) private pure returns (uint256) {
        if (g.totalSupply == 0) {
            return a.rewardPerTokenStored;
        }
        return a.rewardPerTokenStored + (((lt - a.lastUpdateTime) * uint256(g.rewardRate) * 1e18) / g.totalSupply);
    }

    function _setAcc(uint256 rpt, uint256 lt) private {
        require(rpt <= type(uint224).max);
        _a = Acc(uint224(rpt), uint32(lt));
    }

    function _lt(Global memory g) private view returns (uint256) {
        return block.timestamp < g.periodFinish ? block.timestamp : g.periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        Global memory g = _g;
        return _rpt(g, _a, _lt(g));
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _u[account];
        return (uint256(u.balance) * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + u.rewards;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_g.rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    /// Updates global reward state in memory (g.lastUpdateTime) and storage (rewardPerTokenStored),
    /// and returns the user's updated record (rewards updated, paid stored).
    function _update(Global memory g, address account) private returns (User memory u) {
        uint256 lt = _lt(g);
        uint256 rpt = _rpt(g, _a, lt);
        _setAcc(rpt, lt);
        u = _u[account];
        uint256 r = (uint256(u.balance) * (rpt - userRewardPerTokenPaid[account])) / 1e18 + u.rewards;
        require(r <= type(uint128).max);
        u.rewards = uint128(r);
        userRewardPerTokenPaid[account] = rpt;
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        _call(address(token), address(0), to, value);
    }

    /// from == 0: transfer(to, value); otherwise transferFrom(from, to, value).
    function _call(address token, address from, address to, uint256 value) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool success;
        uint256 rds;
        uint256 word;
        assembly {
            let p := mload(0x40)
            switch from
            case 0 {
                mstore(p, shl(224, 0xa9059cbb))
                mstore(add(p, 4), to)
                mstore(add(p, 36), value)
                success := call(gas(), token, 0, p, 68, 0, 0x20)
            }
            default {
                mstore(p, shl(224, 0x23b872dd))
                mstore(add(p, 4), from)
                mstore(add(p, 36), to)
                mstore(add(p, 68), value)
                success := call(gas(), token, 0, p, 100, 0, 0x20)
            }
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

    function stake(uint256 amount) external {
        _enter();
        Global memory g = _g;
        require(!g.paused, "This action cannot be performed while the contract is paused");
        User memory u = _update(g, msg.sender);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = uint256(g.totalSupply) + amount;
        uint256 bal = uint256(u.balance) + amount;
        require(ts <= type(uint96).max);
        g.totalSupply = uint96(ts);
        u.balance = uint128(bal);
        _g = g;
        _u[msg.sender] = u;
        _call(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(Global memory g, User memory u, uint256 amount) private {
        require(amount > 0, "Cannot withdraw 0");
        g.totalSupply = uint96(uint256(g.totalSupply) - amount);
        u.balance = uint128(uint256(u.balance) - amount);
    }

    function withdraw(uint256 amount) public {
        _enter();
        Global memory g = _g;
        User memory u = _update(g, msg.sender);
        _withdraw(g, u, amount);
        _g = g;
        _u[msg.sender] = u;
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() public {
        _enter();
        Global memory g = _g;
        User memory u = _update(g, msg.sender);
        uint256 reward = u.rewards;
        u.rewards = 0;
        _u[msg.sender] = u;
        if (reward > 0) {
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    function exit() external {
        _enter();
        Global memory g = _g;
        User memory u = _update(g, msg.sender);
        uint256 amount = u.balance;
        _withdraw(g, u, amount);
        uint256 reward = u.rewards;
        u.rewards = 0;
        _g = g;
        _u[msg.sender] = u;
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        Global memory g = _g;
        uint256 lt = _lt(g);
        uint256 rpt = _rpt(g, _a, lt);
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= g.periodFinish) {
            rate = reward / duration;
        } else {
            uint256 remaining = g.periodFinish - block.timestamp;
            uint256 leftover = remaining * g.rewardRate;
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        uint256 pf = block.timestamp + duration;
        require(rate <= type(uint88).max && pf <= type(uint32).max);
        g.rewardRate = uint88(rate);
        _setAcc(rpt, block.timestamp);
        g.periodFinish = uint32(pf);
        _g = g;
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
        uint256 pf = _g.periodFinish;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
    event PauseChanged(bool isPaused);
}
