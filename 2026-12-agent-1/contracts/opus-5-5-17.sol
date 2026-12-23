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

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // rewardPerTokenStored (160) | lastUpdateTime (40) << 160 | periodFinish (40) << 200
    uint256 private _g0;
    // totalSupply (128) | rewardRate (120) << 128 | paused (8) << 248
    uint256 private _g1;
    // balance (96) | userRewardPerTokenPaid (160) << 96
    mapping(address => uint256) private _u;
    mapping(address => uint256) private _r;

    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M120 = (1 << 120) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant LOCK = 0x5f1c3bde8b2d4e7a9c06f3a1b2c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6;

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
        return (_g1 >> 248) != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g1 = _g1;
        if (_paused == ((g1 >> 248) != 0)) {
            return;
        }
        _g1 = (g1 & ~(uint256(0xff) << 248)) | (_paused ? (uint256(1) << 248) : 0);
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _g0 >> 200;
    }

    function rewardRate() external view returns (uint256) {
        return (_g1 >> 128) & M120;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g0 >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g0 & M160;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account] >> 96;
    }

    function rewards(address account) external view returns (uint256) {
        return _r[account];
    }

    function totalSupply() external view returns (uint256) {
        return _g1 & M128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _g0 >> 200;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 g0, uint256 g1) private view returns (uint256 rpt, uint256 t) {
        rpt = g0 & M160;
        uint256 pf = g0 >> 200;
        t = block.timestamp < pf ? block.timestamp : pf;
        uint256 ts = g1 & M128;
        if (ts != 0) {
            uint256 lut = (g0 >> 160) & M40;
            if (t < lut) _panic();
            unchecked {
                rpt += ((t - lut) * ((g1 >> 128) & M120) * 1e18) / ts;
            }
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_g0, _g1);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g0, _g1);
        uint256 u = _u[account];
        unchecked {
            return ((u & M96) * (rpt - (u >> 96))) / 1e18 + _r[account];
        }
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_g1 >> 128) & M120) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _panic() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _enter() private {
        uint256 l;
        assembly {
            l := tload(LOCK)
        }
        require(l == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(LOCK, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(LOCK, 0)
        }
    }

    function _sync() private returns (uint256 rpt, uint256 g1) {
        uint256 g0 = _g0;
        g1 = _g1;
        uint256 t;
        (rpt, t) = _rpt(g0, g1);
        if (rpt > M160) _panic();
        uint256 n = rpt | (t << 160) | (g0 & (M40 << 200));
        if (n != g0) _g0 = n;
    }

    function _send(address token, bytes4 sel, address a, address b, uint256 v, bool from) private {
        uint256 code;
        assembly {
            let p := mload(0x40)
            mstore(p, sel)
            let len := 68
            switch from
            case 0 {
                mstore(add(p, 4), b)
                mstore(add(p, 36), v)
            }
            default {
                mstore(add(p, 4), a)
                mstore(add(p, 36), b)
                mstore(add(p, 68), v)
                len := 100
            }
            switch call(gas(), token, 0, p, len, 0, 32)
            case 0 {
                code := 1
            }
            default {
                switch returndatasize()
                case 0 {
                    if iszero(extcodesize(token)) {
                        code := 2
                    }
                }
                default {
                    if lt(returndatasize(), 32) {
                        revert(0, 0)
                    }
                    let w := mload(0)
                    if gt(w, 1) {
                        revert(0, 0)
                    }
                    if iszero(w) {
                        code := 3
                    }
                }
            }
        }
        if (code != 0) {
            if (code == 2) revert("SafeERC20: call to non-contract");
            if (code == 1) revert("SafeERC20: low-level call failed");
            revert("SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MUTATIVE ========== */

    function stake(uint256 amount) external {
        _enter();
        require((_g1 >> 248) == 0, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 g1) = _sync();
        require(amount > 0, "Cannot stake 0");
        uint256 u = _u[msg.sender];
        uint256 bal = u & M96;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u >> 96))) / 1e18;
        }
        if (e != 0) _r[msg.sender] += e;
        bal += amount;
        uint256 ts = (g1 & M128) + amount;
        if (bal > M96 || ts > M128) _panic();
        _g1 = (g1 & ~M128) | ts;
        _u[msg.sender] = bal | (rpt << 96);
        _send(address(stakingToken), IERC20.transferFrom.selector, msg.sender, address(this), amount, true);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) external {
        _enter();
        (uint256 rpt, uint256 g1) = _sync();
        require(amount > 0, "Cannot withdraw 0");
        _withdraw(rpt, g1, amount, false);
        _leave();
    }

    function _withdraw(uint256 rpt, uint256 g1, uint256 amount, bool all) private {
        uint256 u = _u[msg.sender];
        uint256 r = _r[msg.sender];
        uint256 bal = u & M96;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u >> 96))) / 1e18 + r;
        }
        if (bal < amount) _panic();
        unchecked {
            bal -= amount;
            _g1 = g1 - amount;
        }
        _u[msg.sender] = bal | (rpt << 96);
        if (all) {
            if (r != 0) _r[msg.sender] = 0;
        } else if (e != r) {
            _r[msg.sender] = e;
        }
        _send(address(stakingToken), IERC20.transfer.selector, address(0), msg.sender, amount, false);
        emit Withdrawn(msg.sender, amount);
        if (all && e != 0) {
            _send(address(rewardsToken), IERC20.transfer.selector, address(0), msg.sender, e, false);
            emit RewardPaid(msg.sender, e);
        }
    }

    function getReward() external {
        _enter();
        (uint256 rpt, ) = _sync();
        uint256 u = _u[msg.sender];
        uint256 r = _r[msg.sender];
        uint256 e;
        unchecked {
            e = ((u & M96) * (rpt - (u >> 96))) / 1e18 + r;
        }
        uint256 nu = (u & M96) | (rpt << 96);
        if (nu != u) _u[msg.sender] = nu;
        if (r != 0) _r[msg.sender] = 0;
        if (e > 0) {
            _send(address(rewardsToken), IERC20.transfer.selector, address(0), msg.sender, e, false);
            emit RewardPaid(msg.sender, e);
        }
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 rpt, uint256 g1) = _sync();
        uint256 amount = _u[msg.sender] & M96;
        require(amount > 0, "Cannot withdraw 0");
        _withdraw(rpt, g1, amount, true);
        _leave();
    }

    /* ========== RESTRICTED ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (uint256 rpt, uint256 g1) = _sync();
        uint256 pf = _g0 >> 200;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((g1 >> 128) & M120);
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        uint256 npf = block.timestamp + duration;
        if (rate > M120 || npf > M40) _panic();
        _g1 = (g1 & ~(M120 << 128)) | (rate << 128);
        _g0 = rpt | (block.timestamp << 160) | (npf << 200);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _send(tokenAddress, IERC20.transfer.selector, address(0), owner, tokenAmount, false);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _g0 >> 200;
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
