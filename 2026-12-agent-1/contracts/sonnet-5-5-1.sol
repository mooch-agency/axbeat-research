// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract StakingRewards {
    struct G { uint192 rpts; uint40 lut; bool paused; }
    struct H { uint40 pf; uint96 rate; uint96 supply; }
    struct U { uint128 bal; uint128 rew; }

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    G private _g;
    H private _h;
    mapping(address => U) private _u;
    mapping(address => uint256) public userRewardPerTokenPaid;

    address private immutable _rt;
    address private immutable _st;
    bool private transient _locked;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        _rt = _rewardsToken;
        _st = _stakingToken;
        rewardsDistribution = _rewardsDistribution;
    }

    /* ===== Owned ===== */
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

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

    /* ===== views ===== */
    function rewardsToken() external view returns (address) { return _rt; }
    function stakingToken() external view returns (address) { return _st; }
    function periodFinish() external view returns (uint256) { return _h.pf; }
    function rewardRate() external view returns (uint256) { return _h.rate; }
    function lastUpdateTime() external view returns (uint256) { return _g.lut; }
    function rewardPerTokenStored() external view returns (uint256) { return _g.rpts; }
    function rewards(address a) external view returns (uint256) { return _u[a].rew; }
    function totalSupply() external view returns (uint256) { return _h.supply; }
    function balanceOf(address account) external view returns (uint256) { return _u[account].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _h.pf;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        H memory h = _h;
        G memory g = _g;
        return _rpt(g, h);
    }

    function _rpt(G memory g, H memory h) private view returns (uint256) {
        if (h.supply == 0) return g.rpts;
        uint256 a = block.timestamp < h.pf ? block.timestamp : h.pf;
        return g.rpts + (((a - g.lut) * h.rate * 1e18) / h.supply);
    }

    function earned(address account) public view returns (uint256) {
        U memory u = _u[account];
        return (u.bal * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + u.rew;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _h.rate * rewardsDuration;
    }

    /* ===== mutative ===== */
    modifier nonReentrant() {
        require(!_locked, "ReentrancyGuard: reentrant call");
        _locked = true;
        _;
        _locked = false;
    }

    function _upd(address acct, G memory g, H memory h) private returns (U memory u) {
        uint256 rpt = _rpt(g, h);
        require(rpt <= type(uint192).max);
        g.rpts = uint192(rpt);
        g.lut = uint40(block.timestamp < h.pf ? block.timestamp : h.pf);
        _g = g;
        u = _u[acct];
        uint256 r = (u.bal * (rpt - userRewardPerTokenPaid[acct])) / 1e18 + u.rew;
        require(r <= type(uint128).max);
        u.rew = uint128(r);
        userRewardPerTokenPaid[acct] = rpt;
    }

    function stake(uint256 amount) external nonReentrant {
        G memory g = _g;
        require(!g.paused, "This action cannot be performed while the contract is paused");
        H memory h = _h;
        U memory u = _upd(msg.sender, g, h);
        require(amount > 0, "Cannot stake 0");
        uint256 s = h.supply + amount;
        require(s <= type(uint96).max);
        h.supply = uint96(s);
        _h = h;
        u.bal += uint128(amount);
        _u[msg.sender] = u;
        _call(_st, 0x23b872dd, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        G memory g = _g;
        H memory h = _h;
        U memory u = _upd(msg.sender, g, h);
        _withdraw(amount, h, u);
        _u[msg.sender] = u;
    }

    function _withdraw(uint256 amount, H memory h, U memory u) private {
        require(amount > 0, "Cannot withdraw 0");
        h.supply = uint96(h.supply - amount);
        _h = h;
        u.bal = uint128(u.bal - amount);
        _u[msg.sender] = u;
        _call(_st, 0xa9059cbb, msg.sender, address(0), amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        G memory g = _g;
        H memory h = _h;
        U memory u = _upd(msg.sender, g, h);
        _pay(u);
    }

    function _pay(U memory u) private {
        uint256 reward = u.rew;
        if (reward > 0) {
            u.rew = 0;
            _u[msg.sender] = u;
            _call(_rt, 0xa9059cbb, msg.sender, address(0), reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external nonReentrant {
        G memory g = _g;
        H memory h = _h;
        U memory u = _upd(msg.sender, g, h);
        _withdraw(u.bal, h, u);
        _pay(u);
    }

    function _call(address token, uint256 sel, address a, address b, uint256 v) private {
        uint256 code;
        bool ok;
        uint256 rs;
        uint256 ret;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, sel))
            if eq(sel, 0x23b872dd) {
                mstore(add(p, 4), a)
                mstore(add(p, 36), b)
                mstore(add(p, 68), v)
                ok := call(gas(), token, 0, p, 100, 0, 32)
            }
            if iszero(eq(sel, 0x23b872dd)) {
                mstore(add(p, 4), a)
                mstore(add(p, 36), v)
                ok := call(gas(), token, 0, p, 68, 0, 32)
            }
            rs := returndatasize()
            ret := mload(0)
            if iszero(ok) { code := 1 }
            if and(ok, iszero(rs)) {
                if iszero(extcodesize(token)) { code := 2 }
            }
            if and(ok, gt(rs, 0)) {
                if lt(rs, 32) { code := 4 }
                if and(iszero(code), gt(ret, 1)) { code := 4 }
                if and(iszero(code), iszero(ret)) { code := 3 }
            }
        }
        require(code != 1, "SafeERC20: low-level call failed");
        require(code != 2, "SafeERC20: call to non-contract");
        require(code != 4);
        require(code != 3, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ===== restricted ===== */
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        G memory g = _g;
        H memory h = _h;
        _upd(address(0), g, h);
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= h.pf) {
            rate = reward / dur;
        } else {
            rate = (reward + (h.pf - block.timestamp) * h.rate) / dur;
        }
        (bool ok, bytes memory d) = _rt.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        require(ok && d.length >= 32, "SafeERC20: low-level call failed");
        uint256 balance = abi.decode(d, (uint256));
        require(rate <= balance / dur && rate <= type(uint96).max, "Provided reward too high");
        uint256 pf = block.timestamp + dur;
        require(pf <= type(uint40).max);
        g.lut = uint40(block.timestamp);
        _g = g;
        h.rate = uint96(rate);
        h.pf = uint40(pf);
        _h = h;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != _st && tokenAddress != _rt && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _call(tokenAddress, 0xa9059cbb, owner, address(0), tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _h.pf;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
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

interface ERC20Detailed {
    function symbol() external view returns (string memory);
}
