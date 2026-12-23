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
    struct A { IERC20 stakingToken; uint40 periodFinish; bool paused; uint40 lastUpdate; }
    struct B { uint160 rpts; uint96 supply; }
    struct C { IERC20 rewardsToken; uint96 rate; }
    struct U { uint96 balance; uint160 paid; }

    A private _a;
    B private _b;
    C private _c;
    uint256 public rewardsDuration = 7 days;
    mapping(address => U) private _u;
    mapping(address => uint256) public rewards;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        _c.rewardsToken = IERC20(_rewardsToken);
        _a.stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier nonReentrant() {
        bool e;
        assembly { e := tload(0) }
        require(!e, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    // ===== Owned / Pausable / distribution =====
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
        return _a.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == _a.paused) {
            return;
        }
        _a.paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    // ===== VIEWS =====
    function rewardsToken() external view returns (IERC20) {
        return _c.rewardsToken;
    }

    function stakingToken() external view returns (IERC20) {
        return _a.stakingToken;
    }

    function periodFinish() external view returns (uint256) {
        return _a.periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _c.rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _a.lastUpdate;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _b.rpts;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _b.supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _a.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        B memory b = _b;
        if (b.supply == 0) {
            return b.rpts;
        }
        return b.rpts + (((lastTimeRewardApplicable() - _a.lastUpdate) * _c.rate * 1e18) / b.supply);
    }

    function earned(address account) public view returns (uint256) {
        U memory u = _u[account];
        return (uint256(u.balance) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return _c.rate * rewardsDuration;
    }

    // ===== internal update =====
    // Updates global state; returns the new rewardPerToken.
    function _update() private returns (uint256 rpt, A memory a, B memory b) {
        a = _a;
        b = _b;
        rpt = b.rpts;
        uint256 t = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
        if (b.supply != 0) {
            uint256 dt = t - a.lastUpdate;
            if (dt != 0) {
                rpt = rpt + ((dt * _c.rate * 1e18) / b.supply);
                require(rpt >> 160 == 0);
                b.rpts = uint160(rpt);
                _b = b;
            }
        }
        if (t != a.lastUpdate) {
            a.lastUpdate = uint40(t);
            _a = a;
        }
    }

    function _user(address account, uint256 rpt) private returns (U memory u, uint256 r) {
        u = _u[account];
        r = (uint256(u.balance) * (rpt - u.paid)) / 1e18 + rewards[account];
        u.paid = uint160(rpt);
    }

    // ===== MUTATIVE =====
    function stake(uint256 amount) external nonReentrant {
        (uint256 rpt, A memory a, B memory b) = _update();
        require(!a.paused, "This action cannot be performed while the contract is paused");
        (U memory u, uint256 r) = _user(msg.sender, rpt);
        _saveRewards(msg.sender, r);
        require(amount > 0, "Cannot stake 0");
        uint256 s = b.supply + amount;
        require(s >> 96 == 0);
        b.supply = uint96(s);
        _b = b;
        u.balance = uint96(u.balance + amount);
        _u[msg.sender] = u;
        _pull(address(a.stakingToken), msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    function _saveRewards(address account, uint256 r) private {
        if (r != rewards[account]) rewards[account] = r;
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 rpt, A memory a, B memory b) = _update();
        (U memory u, uint256 r) = _user(msg.sender, rpt);
        _saveRewards(msg.sender, r);
        require(amount > 0, "Cannot withdraw 0");
        b.supply = uint96(b.supply - amount);
        _b = b;
        u.balance = uint96(u.balance - amount);
        _u[msg.sender] = u;
        _push(address(a.stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (uint256 rpt, , ) = _update();
        (U memory u, uint256 r) = _user(msg.sender, rpt);
        _u[msg.sender] = u;
        if (r > 0) {
            rewards[msg.sender] = 0;
            _push(address(_c.rewardsToken), msg.sender, r);
            emit RewardPaid(msg.sender, r);
        } else if (rewards[msg.sender] != 0) {
            rewards[msg.sender] = r;
        }
    }

    function exit() external nonReentrant {
        (uint256 rpt, A memory a, B memory b) = _update();
        (U memory u, uint256 r) = _user(msg.sender, rpt);
        uint256 amount = u.balance;
        require(amount > 0, "Cannot withdraw 0");
        b.supply = uint96(b.supply - amount);
        _b = b;
        u.balance = 0;
        _u[msg.sender] = u;
        _push(address(a.stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (r > 0) {
            if (rewards[msg.sender] != 0) rewards[msg.sender] = 0;
            _push(address(_c.rewardsToken), msg.sender, r);
            emit RewardPaid(msg.sender, r);
        } else {
            _saveRewards(msg.sender, r);
        }
    }

    // ===== RESTRICTED =====
    function notifyRewardAmount(uint256 reward) external onlyRewardsDistribution {
        _update();
        A memory a = _a;
        C memory c = _c;
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= a.periodFinish) {
            rate = reward / dur;
        } else {
            uint256 remaining = a.periodFinish - block.timestamp;
            uint256 leftover = remaining * c.rate;
            rate = (reward + leftover) / dur;
        }
        uint balance = c.rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate >> 96 == 0);
        uint256 pf = block.timestamp + dur;
        require(pf >> 40 == 0);
        c.rate = uint96(rate);
        _c = c;
        a.lastUpdate = uint40(block.timestamp);
        a.periodFinish = uint40(pf);
        _a = a;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(_a.stakingToken) && tokenAddress != address(_c.rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _push(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _a.periodFinish;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    // ===== token calls =====
    function _push(address token, address to, uint256 v) private {
        _tcall(token, 0xa9059cbb, address(0), to, v, 68);
    }

    function _pull(address token, address from, uint256 v) private {
        _tcall(token, 0x23b872dd, from, address(this), v, 100);
    }

    function _tcall(address token, uint256 sel, address from, address to, uint256 v, uint256 len) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rl;
        uint256 rv;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, sel))
            switch len
            case 68 {
                mstore(add(p, 4), to)
                mstore(add(p, 36), v)
            }
            default {
                mstore(add(p, 4), from)
                mstore(add(p, 36), to)
                mstore(add(p, 68), v)
            }
            ok := call(gas(), token, 0, p, len, 0, 0x20)
            rl := returndatasize()
            rv := 1
            if rl {
                if lt(rl, 32) { revert(0, 0) }
                rv := mload(0)
                if gt(rv, 1) { revert(0, 0) }
            }
        }
        require(ok, "SafeERC20: low-level call failed");
        require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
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
