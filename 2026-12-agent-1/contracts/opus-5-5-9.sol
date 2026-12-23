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
    /* ========== STORAGE ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // g1: rewardPerTokenStored (160) | lastUpdateTime (40) << 160 | periodFinish (40) << 200 | paused (8) << 240
    uint256 private _g1;
    // g2: rewardRate (128) | totalSupply (128) << 128
    uint256 private _g2;

    // paid (160) | rewards (96) << 160
    struct U {
        uint256 pr;
        uint256 bal;
    }
    mapping(address => U) private _u;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M40 = (1 << 40) - 1;

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== GUARD ========== */

    modifier nonReentrant() {
        assembly {
            if tload(0) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(36, 31)
                mstore(68, "ReentrancyGuard: reentrant call")
                revert(0, 100)
            }
            tstore(0, 1)
        }
        _;
        assembly {
            tstore(0, 0)
        }
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== PAUSABLE ========== */

    function paused() public view returns (bool) {
        return (_g1 >> 240) & 0xff != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g1 = _g1;
        if (_paused == ((g1 >> 240) & 0xff != 0)) {
            return;
        }
        g1 = (g1 & ~(uint256(0xff) << 240)) | (_paused ? (uint256(1) << 240) : 0);
        _g1 = g1;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return (_g1 >> 200) & M40;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g1 >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 & M160;
    }

    function rewardRate() public view returns (uint256) {
        return _g2 & M128;
    }

    function userRewardPerTokenPaid(address a) external view returns (uint256) {
        return _u[a].pr & M160;
    }

    function rewards(address a) external view returns (uint256) {
        return _u[a].pr >> 160;
    }

    function totalSupply() external view returns (uint256) {
        return _g2 >> 128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account].bal;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_g1 >> 200) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (g1 >> 200) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = g1 & M160;
        uint256 ts = g2 >> 128;
        if (ts != 0) {
            rpt = rpt + (((lta - ((g1 >> 160) & M40)) * (g2 & M128) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rpt(_g1, _g2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        U storage us = _u[account];
        uint256 u = us.pr;
        return (us.bal * (rpt - (u & M160))) / 1e18 + (u >> 160);
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    // Updates global state; returns rpt and g2.
    function _updateGlobalWith(uint256 g1) private returns (uint256 rpt, uint256 g2) {
        g2 = _g2;
        uint256 lta;
        (rpt, lta) = _rpt(g1, g2);
        require(rpt <= M160);
        _g1 = (g1 & ~((uint256(1) << 200) - 1)) | (lta << 160) | rpt;
    }

    function _earned(U storage us, uint256 rpt) private view returns (uint256 rew, uint256 bal) {
        uint256 u = us.pr;
        bal = us.bal;
        rew = (bal * (rpt - (u & M160))) / 1e18 + (u >> 160);
    }

    function _call3(address token, uint256 sel, uint256 a, uint256 b, uint256 c, uint256 n) private {
        assembly {
            let fp := mload(0x40)
            mstore(fp, sel)
            mstore(add(fp, 4), a)
            mstore(add(fp, 36), b)
            mstore(add(fp, 68), c)
            let ok := call(gas(), token, 0, fp, n, 0, 0x20)
            if iszero(ok) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(36, 32)
                mstore(68, "SafeERC20: low-level call failed")
                revert(0, 100)
            }
            let rs := returndatasize()
            switch rs
            case 0 {
                if iszero(extcodesize(token)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 31)
                    mstore(68, "SafeERC20: call to non-contract")
                    revert(0, 100)
                }
            }
            default {
                if lt(rs, 0x20) { revert(0, 0) }
                let v := mload(0)
                if gt(v, 1) { revert(0, 0) }
                if iszero(v) {
                    mstore(fp, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(add(fp, 4), 0x20)
                    mstore(add(fp, 36), 42)
                    mstore(add(fp, 68), "SafeERC20: ERC20 operation did n")
                    mstore(add(fp, 100), "ot succeed")
                    revert(fp, 132)
                }
            }
        }
    }

    function _transfer(address token, address to, uint256 value) private {
        _call3(token, 0xa9059cbb00000000000000000000000000000000000000000000000000000000, uint256(uint160(to)), value, 0, 68);
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g1 = _g1;
        require((g1 >> 240) & 0xff == 0, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 g2) = _updateGlobalWith(g1);
        U storage us = _u[msg.sender];
        (uint256 rew, uint256 bal) = _earned(us, rpt);
        require(rew <= M96);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g2 >> 128) + amount;
        require(ts <= M128);
        _g2 = (g2 & M128) | (ts << 128);
        us.pr = (rew << 160) | rpt;
        us.bal = bal + amount;
        _call3(address(stakingToken), 0x23b872dd00000000000000000000000000000000000000000000000000000000, uint256(uint160(msg.sender)), uint256(uint160(address(this))), amount, 100);
        emit Staked(msg.sender, amount);
    }

    function _withdraw(U storage us, uint256 amount, uint256 g2, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (g2 >> 128) - amount;
        _g2 = (g2 & M128) | (ts << 128);
        us.bal = bal - amount;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _pay(uint256 rew) private {
        if (rew > 0) {
            _transfer(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    function withdraw(uint256 amount) external nonReentrant {
        (uint256 rpt, uint256 g2) = _updateGlobalWith(_g1);
        U storage us = _u[msg.sender];
        (uint256 rew, uint256 bal) = _earned(us, rpt);
        require(rew <= M96);
        us.pr = (rew << 160) | rpt;
        _withdraw(us, amount, g2, bal);
    }

    function getReward() external nonReentrant {
        (uint256 rpt, ) = _updateGlobalWith(_g1);
        U storage us = _u[msg.sender];
        (uint256 rew, ) = _earned(us, rpt);
        us.pr = rpt;
        _pay(rew);
    }

    function exit() external nonReentrant {
        (uint256 rpt, uint256 g2) = _updateGlobalWith(_g1);
        U storage us = _u[msg.sender];
        (uint256 rew, uint256 bal) = _earned(us, rpt);
        us.pr = rpt;
        _withdraw(us, bal, g2, bal);
        _pay(rew);
    }


    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (, uint256 g2) = _updateGlobalWith(_g1);
        uint256 pf = (_g1 >> 200) & M40;
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (g2 & M128);
            rate = (reward + leftover) / dur;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= M128);
        _g2 = (g2 & ~M128) | rate;
        uint256 npf = block.timestamp + dur;
        require(npf <= M40);
        uint256 g1 = _g1;
        _g1 = (g1 & ~(((uint256(1) << 80) - 1) << 160)) | (block.timestamp << 160) | (npf << 200);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _transfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = (_g1 >> 200) & M40;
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
