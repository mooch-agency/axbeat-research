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

// https://docs.synthetix.io/contracts/Owned
contract Owned {
    address public owner;
    address public nominatedOwner;

    constructor(address _owner) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}

// https://docs.synthetix.io/contracts/RewardsDistributionRecipient
abstract contract RewardsDistributionRecipient is Owned {
    address public rewardsDistribution;

    function notifyRewardAmount(uint256 reward) external virtual;

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }
}

contract StakingRewards is RewardsDistributionRecipient {
    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    struct G { uint160 rpts; uint40 last; uint40 finish; bool paused; }
    struct S { uint128 rate; uint128 supply; }
    struct U { uint96 bal; uint160 paid; }

    G private _g;
    S private _s;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;
    mapping(address => U) private _u;
    mapping(address => uint256) public rewards;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken)
        Owned(_owner)
    {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier nonReentrant() {
        assembly {
            if tload(0) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "ReentrancyGuard: reentrant call")
                revert(0, 0x64)
            }
            tstore(0, 1)
        }
        _;
        assembly { tstore(0, 0) }
    }

    function paused() external view returns (bool) { return _g.paused; }
    function periodFinish() external view returns (uint256) { return _g.finish; }
    function lastUpdateTime() external view returns (uint256) { return _g.last; }
    function rewardPerTokenStored() external view returns (uint256) { return _g.rpts; }
    function rewardRate() external view returns (uint256) { return _s.rate; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return _u[a].paid; }
    function totalSupply() external view returns (uint256) { return _s.supply; }
    function balanceOf(address a) external view returns (uint256) { return _u[a].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _g.finish;
        return block.timestamp < f ? block.timestamp : f;
    }

    function _rpt(G memory g, S memory s) private view returns (uint256 r, uint256 t) {
        t = block.timestamp < g.finish ? block.timestamp : g.finish;
        r = g.rpts;
        if (s.supply != 0) r += ((t - g.last) * s.rate * 1e18) / s.supply;
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rpt(_g, _s);
    }

    function earned(address account) public view returns (uint256) {
        U memory u = _u[account];
        return (u.bal * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return _s.rate * rewardsDuration;
    }

    function _u96(uint256 x) private pure returns (uint96) {
        require(x <= type(uint96).max, "Amount too large");
        return uint96(x);
    }

    function stake(uint256 amount) external nonReentrant {
        G memory g = _g;
        require(!g.paused, "This action cannot be performed while the contract is paused");
        S memory s = _s;
        (uint256 r, uint256 t) = _rpt(g, s);
        U memory u = _u[msg.sender];
        uint256 rew = (u.bal * (r - u.paid)) / 1e18 + rewards[msg.sender];
        require(amount > 0, "Cannot stake 0");
        g.rpts = uint160(r);
        g.last = uint40(t);
        _g = g;
        require(amount <= type(uint96).max, "Amount too large");
        s.supply = uint128(uint256(s.supply) + amount);
        _s = s;
        u.bal = _u96(uint256(u.bal) + amount);
        u.paid = uint160(r);
        _u[msg.sender] = u;
        rewards[msg.sender] = rew;
        _pull(address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        _withdraw(amount, false);
    }

    function _withdraw(uint256 amount, bool all) private {
        G memory g = _g;
        S memory s = _s;
        (uint256 r, uint256 t) = _rpt(g, s);
        U memory u = _u[msg.sender];
        uint256 rew = (u.bal * (r - u.paid)) / 1e18 + rewards[msg.sender];
        if (all) amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        g.rpts = uint160(r);
        g.last = uint40(t);
        _g = g;
        s.supply = uint128(uint256(s.supply) - amount);
        _s = s;
        u.bal = uint96(uint256(u.bal) - amount);
        u.paid = uint160(r);
        _u[msg.sender] = u;
        if (all) {
            _send(address(stakingToken), amount);
            emit Withdrawn(msg.sender, amount);
            if (rew > 0) {
                rewards[msg.sender] = 0;
                _send(address(rewardsToken), rew);
                emit RewardPaid(msg.sender, rew);
            } else if (rewards[msg.sender] != 0) {
                rewards[msg.sender] = 0;
            }
        } else {
            rewards[msg.sender] = rew;
            _send(address(stakingToken), amount);
            emit Withdrawn(msg.sender, amount);
        }
    }

    function getReward() public nonReentrant {
        G memory g = _g;
        S memory s = _s;
        (uint256 r, uint256 t) = _rpt(g, s);
        U memory u = _u[msg.sender];
        uint256 rew = (u.bal * (r - u.paid)) / 1e18 + rewards[msg.sender];
        g.rpts = uint160(r);
        g.last = uint40(t);
        _g = g;
        u.paid = uint160(r);
        _u[msg.sender] = u;
        rewards[msg.sender] = 0;
        if (rew > 0) {
            _send(address(rewardsToken), rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    function exit() external nonReentrant {
        _withdraw(0, true);
    }

    function _pull(address to, uint256 amount) private {
        uint256 code = _call(address(stakingToken), 0x23b872dd, msg.sender, to, amount, 100);
        _check(code);
    }

    function _send(address token, uint256 amount) private {
        _check(_call(token, 0xa9059cbb, msg.sender, address(0), amount, 68));
    }

    function _check(uint256 code) private pure {
        require(code != 1, "SafeERC20: call to non-contract");
        require(code != 2, "SafeERC20: low-level call failed");
        require(code != 3, "SafeERC20: ERC20 operation did not succeed");
    }

    function _call(address token, uint256 sel, address a, address b, uint256 v, uint256 len)
        private
        returns (uint256 code)
    {
        assembly {
            if iszero(extcodesize(token)) { code := 1 }
            if iszero(code) {
                let p := mload(0x40)
                mstore(p, shl(224, sel))
                mstore(add(p, 4), a)
                if eq(len, 100) {
                    mstore(add(p, 36), b)
                    mstore(add(p, 68), v)
                }
                if eq(len, 68) { mstore(add(p, 36), v) }
                mstore(p, shl(224, sel))
                if iszero(call(gas(), token, 0, p, len, 0, 0)) { code := 2 }
                if iszero(code) {
                    let rs := returndatasize()
                    if rs {
                        if lt(rs, 32) { revert(0, 0) }
                        returndatacopy(p, 0, 32)
                        let w := mload(p)
                        if gt(w, 1) { revert(0, 0) }
                        if iszero(w) { code := 3 }
                    }
                }
            }
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        G memory g = _g;
        S memory s = _s;
        (uint256 r, uint256 t) = _rpt(g, s);
        g.rpts = uint160(r);
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= g.finish) {
            rate = reward / dur;
        } else {
            rate = (reward + (g.finish - block.timestamp) * s.rate) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= type(uint128).max);
        s.rate = uint128(rate);
        _s = s;
        g.last = uint40(block.timestamp);
        g.finish = uint40(block.timestamp + dur);
        t;
        _g = g;
        emit RewardAdded(reward);
    }

    function setPaused(bool _paused) external onlyOwner {
        G memory g = _g;
        if (_paused == g.paused) return;
        _g.paused = _paused;
        if (_paused) lastPauseTime = block.timestamp;
        emit PauseChanged(_paused);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _check(_call(tokenAddress, 0xa9059cbb, owner, address(0), tokenAmount, 68));
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 f = _g.finish;
        require(
            f == 0 || block.timestamp > f,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
