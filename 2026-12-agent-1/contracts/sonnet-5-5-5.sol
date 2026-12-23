// SPDX-License-Identifier: MIT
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
    struct G { uint160 rps; uint40 last; uint40 finish; bool paused; }
    struct P { uint96 rate; uint96 supply; uint32 duration; }
    struct U { uint160 paid; uint96 bal; }

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    G private _g;
    P private _p;
    mapping(address => U) private _u;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
        _p.duration = 7 days;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        _enter();
        _;
        assembly { tstore(0, 0) }
    }

    function _enter() private {
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
    }

    /* Owned */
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
        return _g.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        G memory g = _g;
        if (_paused == g.paused) {
            return;
        }
        g.paused = _paused;
        _g = g;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* VIEWS */
    function periodFinish() external view returns (uint256) { return _g.finish; }
    function rewardRate() external view returns (uint256) { return _p.rate; }
    function rewardsDuration() external view returns (uint256) { return _p.duration; }
    function lastUpdateTime() external view returns (uint256) { return _g.last; }
    function rewardPerTokenStored() external view returns (uint256) { return _g.rps; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return _u[a].paid; }

    function totalSupply() external view returns (uint256) {
        return _p.supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account].bal;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _g.finish;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256) {
        G memory g = _g;
        P memory p = _p;
        return _rpt(g, p, block.timestamp < g.finish ? block.timestamp : g.finish);
    }

    function _rpt(G memory g, P memory p, uint256 t) private pure returns (uint256) {
        if (p.supply == 0) {
            return g.rps;
        }
        return g.rps + (((t - g.last) * p.rate * 1e18) / p.supply);
    }

    function earned(address account) public view returns (uint256) {
        U memory u = _u[account];
        return (uint256(u.bal) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        P memory p = _p;
        return uint256(p.rate) * p.duration;
    }

    /* MUTATIVE */
    // updates g (in memory), user's paid; returns user and earned total
    function _upd(G memory g, P memory p, U memory u, uint256 r) private view returns (uint256) {
        uint256 t = block.timestamp < g.finish ? block.timestamp : g.finish;
        uint256 rps = _rpt(g, p, t);
        require(rps <= type(uint160).max);
        g.rps = uint160(rps);
        g.last = uint40(t);
        r = (uint256(u.bal) * (rps - u.paid)) / 1e18 + r;
        u.paid = uint160(rps);
        return r;
    }

    function stake(uint256 amount) external nonReentrant {
        G memory g = _g;
        require(!g.paused, "This action cannot be performed while the contract is paused");
        P memory p = _p;
        U memory u = _u[msg.sender];
        uint256 r = _upd(g, p, u, rewards[msg.sender]);
        require(amount > 0, "Cannot stake 0");
        require(amount <= type(uint96).max);
        p.supply = p.supply + uint96(amount);
        u.bal = u.bal + uint96(amount);
        _g = g;
        _p = p;
        _u[msg.sender] = u;
        rewards[msg.sender] = r;
        _xfer(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        G memory g = _g;
        P memory p = _p;
        U memory u = _u[msg.sender];
        uint256 r = _upd(g, p, u, rewards[msg.sender]);
        require(amount > 0, "Cannot withdraw 0");
        require(amount <= type(uint96).max);
        p.supply = p.supply - uint96(amount);
        u.bal = u.bal - uint96(amount);
        _g = g;
        _p = p;
        _u[msg.sender] = u;
        rewards[msg.sender] = r;
        _xfer(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        G memory g = _g;
        P memory p = _p;
        U memory u = _u[msg.sender];
        uint256 r = _upd(g, p, u, rewards[msg.sender]);
        _g = g;
        _u[msg.sender] = u;
        if (r > 0) {
            rewards[msg.sender] = 0;
            _xfer(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), r);
            emit RewardPaid(msg.sender, r);
        } else if (rewards[msg.sender] != 0) {
            rewards[msg.sender] = 0;
        }
    }

    function exit() external nonReentrant {
        G memory g = _g;
        P memory p = _p;
        U memory u = _u[msg.sender];
        uint256 r = _upd(g, p, u, rewards[msg.sender]);
        uint256 amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        p.supply = p.supply - u.bal;
        u.bal = 0;
        _g = g;
        _p = p;
        _u[msg.sender] = u;
        _xfer(address(stakingToken), IERC20.transfer.selector, msg.sender, address(0), amount);
        emit Withdrawn(msg.sender, amount);
        // second update is a no-op (same timestamp, zero balance)
        if (r > 0) {
            _xfer(address(rewardsToken), IERC20.transfer.selector, msg.sender, address(0), r);
            emit RewardPaid(msg.sender, r);
        }
        rewards[msg.sender] = 0;
    }

    /* RESTRICTED */
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        G memory g = _g;
        P memory p = _p;
        uint256 t = block.timestamp < g.finish ? block.timestamp : g.finish;
        uint256 rps = _rpt(g, p, t);
        require(rps <= type(uint160).max);
        g.rps = uint160(rps);
        uint256 rate;
        if (block.timestamp >= g.finish) {
            rate = reward / p.duration;
        } else {
            rate = (reward + (g.finish - block.timestamp) * p.rate) / p.duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / p.duration, "Provided reward too high");
        require(rate <= type(uint96).max);
        p.rate = uint96(rate);
        g.last = uint40(block.timestamp);
        g.finish = uint40(block.timestamp + p.duration);
        _g = g;
        _p = p;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _xfer(tokenAddress, IERC20.transfer.selector, owner, address(0), tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            _g.finish == 0 || block.timestamp > _g.finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_rewardsDuration <= type(uint32).max);
        _p.duration = uint32(_rewardsDuration);
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* SafeERC20 */
    function _xfer(address token, bytes4 sel, address a, address b, uint256 v) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rds;
        uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, sel)
            mstore(add(m, 4), a)
            let n := 68
            if eq(sel, 0x23b872dd00000000000000000000000000000000000000000000000000000000) {
                mstore(add(m, 36), b)
                mstore(add(m, 68), v)
                n := 100
            }
            if eq(n, 68) { mstore(add(m, 36), v) }
            ok := call(gas(), token, 0, m, n, 0, 0)
            rds := returndatasize()
            if gt(rds, 0) {
                if lt(rds, 32) { rv := 2 }
                if iszero(lt(rds, 32)) { returndatacopy(m, 0, 32) rv := mload(m) }
            }
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rds > 0) {
            if (rv > 1) revert();
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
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
