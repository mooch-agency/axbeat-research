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
    struct P { uint40 pf; uint40 lut; uint128 rate; bool paused; }
    struct S { uint96 supply; uint160 rpt; }
    struct U { uint96 bal; uint160 paid; }

    P private pool;
    S private st;
    uint256 private _rewardsDuration = 7 days;
    uint256 public lastPauseTime;
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    mapping(address => U) private users;
    mapping(address => uint256) private _rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier nonReentrant() {
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == pool.paused) return;
        pool.paused = _paused;
        if (_paused) lastPauseTime = block.timestamp;
        emit PauseChanged(_paused);
    }

    /* ===== views ===== */
    function paused() external view returns (bool) { return pool.paused; }
    function periodFinish() external view returns (uint256) { return pool.pf; }
    function rewardRate() external view returns (uint256) { return pool.rate; }
    function rewardsDuration() external view returns (uint256) { return _rewardsDuration; }
    function lastUpdateTime() external view returns (uint256) { return pool.lut; }
    function rewardPerTokenStored() external view returns (uint256) { return st.rpt; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return users[a].paid; }
    function rewards(address a) external view returns (uint256) { return _rewards[a]; }
    function totalSupply() external view returns (uint256) { return st.supply; }
    function balanceOf(address account) external view returns (uint256) { return users[account].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = pool.pf;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        S memory s = st;
        if (s.supply == 0) return s.rpt;
        P memory p = pool;
        uint256 t = block.timestamp < p.pf ? block.timestamp : p.pf;
        return s.rpt + (((t - p.lut) * p.rate * 1e18) / s.supply);
    }

    function earned(address account) public view returns (uint256) {
        U memory u = users[account];
        return (u.bal * (rewardPerToken() - u.paid)) / 1e18 + _rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(pool.rate) * _rewardsDuration;
    }

    /* ===== internals ===== */
    function _c160(uint256 x) private pure returns (uint160) {
        require(x <= type(uint160).max);
        return uint160(x);
    }

    function _c96(uint256 x) private pure returns (uint96) {
        require(x <= type(uint96).max);
        return uint96(x);
    }

    // updates pool time; returns state needed for user update
    function _pre(address a) private returns (S memory s, uint256 rpt, U memory u, uint256 e) {
        P memory p = pool;
        s = st;
        uint256 t = block.timestamp < p.pf ? block.timestamp : p.pf;
        rpt = s.rpt;
        if (s.supply != 0) {
            rpt = rpt + (((t - p.lut) * p.rate * 1e18) / s.supply);
        }
        if (t != p.lut) pool.lut = uint40(t);
        u = users[a];
        e = (u.bal * (rpt - u.paid)) / 1e18 + _rewards[a];
    }

    function _xfer(address token, uint256 v1, uint256 v2, uint256 v3, uint256 n) private {
        uint256 status;
        assembly {
            let m := mload(0x40)
            // selector set by caller through v1 (stored as left-aligned selector)
            mstore(m, v1)
            mstore(add(m, 4), v2)
            mstore(add(m, 36), v3)
            let ok := call(gas(), token, 0, m, n, 0, 0)
            switch ok
            case 0 { status := 1 }
            default {
                let rs := returndatasize()
                switch rs
                case 0 { if iszero(extcodesize(token)) { status := 2 } }
                default {
                    if lt(rs, 32) { status := 4 }
                    if iszero(status) {
                        returndatacopy(m, 0, 32)
                        let r := mload(m)
                        if gt(r, 1) { status := 4 }
                        if iszero(r) { if iszero(status) { status := 3 } }
                    }
                }
            }
        }
        require(status != 4);
        require(status != 2, "SafeERC20: call to non-contract");
        require(status != 1, "SafeERC20: low-level call failed");
        require(status != 3, "SafeERC20: ERC20 operation did not succeed");
    }

    function _send(address token, address to, uint256 v) private {
        _xfer(token, 0xa9059cbb00000000000000000000000000000000000000000000000000000000, uint160(to), v, 68);
    }

    function _pull(address token, address from, uint256 v) private {
        uint256 status;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), address())
            mstore(add(m, 68), v)
            let ok := call(gas(), token, 0, m, 100, 0, 0)
            switch ok
            case 0 { status := 1 }
            default {
                let rs := returndatasize()
                switch rs
                case 0 { if iszero(extcodesize(token)) { status := 2 } }
                default {
                    if lt(rs, 32) { status := 4 }
                    if iszero(status) {
                        returndatacopy(m, 0, 32)
                        let r := mload(m)
                        if gt(r, 1) { status := 4 }
                        if iszero(r) { if iszero(status) { status := 3 } }
                    }
                }
            }
        }
        require(status != 4);
        require(status != 2, "SafeERC20: call to non-contract");
        require(status != 1, "SafeERC20: low-level call failed");
        require(status != 3, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ===== mutative ===== */
    function stake(uint256 amount) external nonReentrant {
        require(!pool.paused, "This action cannot be performed while the contract is paused");
        (S memory s, uint256 rpt, U memory u, uint256 e) = _pre(msg.sender);
        require(amount > 0, "Cannot stake 0");
        st = S(_c96(uint256(s.supply) + amount), _c160(rpt));
        users[msg.sender] = U(_c96(uint256(u.bal) + amount), uint160(rpt));
        if (e != _rewards[msg.sender]) _rewards[msg.sender] = e;
        _pull(address(stakingToken), msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (S memory s, uint256 rpt, U memory u, uint256 e) = _pre(msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        uint256 ns = uint256(s.supply) - amount;
        uint256 nb = uint256(u.bal) - amount;
        st = S(uint96(ns), _c160(rpt));
        users[msg.sender] = U(uint96(nb), uint160(rpt));
        _store(e);
        _send(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _store(uint256 e) private {
        if (e != _rewards[msg.sender]) _rewards[msg.sender] = e;
    }

    function getReward() public nonReentrant {
        (S memory s, uint256 rpt, U memory u, uint256 e) = _pre(msg.sender);
        st = S(s.supply, _c160(rpt));
        users[msg.sender] = U(u.bal, uint160(rpt));
        if (e > 0) {
            _rewards[msg.sender] = 0;
            _send(address(rewardsToken), msg.sender, e);
            emit RewardPaid(msg.sender, e);
        } else if (_rewards[msg.sender] != 0) {
            _rewards[msg.sender] = e;
        }
    }

    function exit() external nonReentrant {
        (S memory s, uint256 rpt, U memory u, uint256 e) = _pre(msg.sender);
        uint256 amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        st = S(uint96(uint256(s.supply) - amount), _c160(rpt));
        users[msg.sender] = U(0, uint160(rpt));
        if (e > 0) {
            if (_rewards[msg.sender] != 0) _rewards[msg.sender] = 0;
        }
        _send(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (e > 0) {
            _send(address(rewardsToken), msg.sender, e);
            emit RewardPaid(msg.sender, e);
        } else if (_rewards[msg.sender] != 0) {
            _rewards[msg.sender] = e;
        }
    }

    /* ===== restricted ===== */
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        P memory p = pool;
        S memory s = st;
        uint256 t = block.timestamp < p.pf ? block.timestamp : p.pf;
        uint256 rpt = s.rpt;
        if (s.supply != 0) {
            rpt = rpt + (((t - p.lut) * p.rate * 1e18) / s.supply);
            st.rpt = _c160(rpt);
        }
        uint256 dur = _rewardsDuration;
        uint256 rate;
        if (block.timestamp >= p.pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = p.pf - block.timestamp;
            rate = (reward + remaining * p.rate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= type(uint128).max);
        uint256 nf = block.timestamp + dur;
        require(nf <= type(uint40).max);
        pool = P(uint40(nf), uint40(block.timestamp), uint128(rate), p.paused);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _send(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _d) external onlyOwner {
        require(
            pool.pf == 0 || block.timestamp > pool.pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        _rewardsDuration = _d;
        emit RewardsDurationUpdated(_d);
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
