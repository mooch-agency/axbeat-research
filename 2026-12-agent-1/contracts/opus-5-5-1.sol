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
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant PAUSED_BIT = 1 << 240;

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // rewardPerTokenStored (160) | lastUpdateTime (40) << 160 | periodFinish (40) << 200 | paused << 240
    uint256 private _s1;
    // rewardRate (128) | totalSupply (128) << 128
    uint256 private _s2;
    // userRewardPerTokenPaid (160) | balance (96) << 160
    mapping(address => uint256) private _user;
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

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== PAUSABLE ========== */

    function paused() public view returns (bool) {
        return _s1 & PAUSED_BIT != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 s1 = _s1;
        if (_paused == (s1 & PAUSED_BIT != 0)) {
            return;
        }
        if (_paused) {
            _s1 = s1 | PAUSED_BIT;
            lastPauseTime = block.timestamp;
        } else {
            _s1 = s1 & ~PAUSED_BIT;
        }
        emit PauseChanged(_paused);
    }

    /* ========== REENTRANCY ========== */

    modifier nonReentrant() {
        uint256 st;
        assembly {
            st := tload(0)
        }
        require(st == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(0, 1)
        }
        _;
        assembly {
            tstore(0, 0)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return (_s1 >> 200) & M40;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_s1 >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _s1 & M160;
    }

    function rewardRate() external view returns (uint256) {
        return _s2 & M128;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _user[account] & M160;
    }

    function totalSupply() external view returns (uint256) {
        return _s2 >> 128;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _user[account] >> 160;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_s1 >> 200) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 s1, uint256 s2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (s1 >> 200) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = s1 & M160;
        uint256 ts = s2 >> 128;
        if (ts != 0) {
            rpt = rpt + (((lta - ((s1 >> 160) & M40)) * (s2 & M128) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_s1, _s2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_s1, _s2);
        uint256 u = _user[account];
        return ((u >> 160) * (rpt - (u & M160))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return (_s2 & M128) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    /// Updates the pool; returns new rewardPerToken.
    function _updatePool(uint256 s1, uint256 s2) private returns (uint256 rpt) {
        uint256 lta;
        (rpt, lta) = _rpt(s1, s2);
        require(rpt <= M160);
        uint256 n = (s1 & ~(M160 | (M40 << 160))) | rpt | (lta << 160);
        if (n != s1) _s1 = n;
    }

    /// Settles the account's rewards; returns its balance. Does not write the user slot.
    function _settle(address account, uint256 rpt) private returns (uint256 bal) {
        uint256 u = _user[account];
        bal = u >> 160;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u & M160))) / 1e18;
        }
        if (e != 0) rewards[account] += e;
    }

    function _safeTransfer(IERC20 token, address to, uint256 v) private {
        bool ok;
        uint256 rds;
        uint256 ret;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), v)
            ok := call(gas(), token, 0, m, 68, 0, 32)
            rds := returndatasize()
            ret := mload(0)
        }
        _check(address(token), ok, rds, ret);
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 v) private {
        bool ok;
        uint256 rds;
        uint256 ret;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), to)
            mstore(add(m, 68), v)
            ok := call(gas(), token, 0, m, 100, 0, 32)
            rds := returndatasize()
            ret := mload(0)
        }
        _check(address(token), ok, rds, ret);
    }

    function _check(address token, bool ok, uint256 rds, uint256 ret) private view {
        if (rds == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            require(ok, "SafeERC20: low-level call failed");
        } else {
            require(ok, "SafeERC20: low-level call failed");
            if (rds < 32 || ret > 1) revert();
            require(ret == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 s1 = _s1;
        require(s1 & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        uint256 s2 = _s2;
        uint256 rpt = _updatePool(s1, s2);
        uint256 bal = _settle(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (s2 >> 128) + amount;
        require(ts <= M96);
        _s2 = (s2 & M128) | (ts << 128);
        _user[msg.sender] = rpt | ((bal + amount) << 160);
        _safeTransferFrom(stakingToken, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function _withdraw(uint256 amount, uint256 s2, uint256 rpt, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (s2 >> 128) - amount;
        bal = bal - amount;
        _s2 = (s2 & M128) | (ts << 128);
        _user[msg.sender] = rpt | (bal << 160);
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward() private {
        uint256 reward = rewards[msg.sender];
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function withdraw(uint256 amount) public nonReentrant {
        uint256 s2 = _s2;
        uint256 rpt = _updatePool(_s1, s2);
        uint256 bal = _settle(msg.sender, rpt);
        _withdraw(amount, s2, rpt, bal);
    }

    function getReward() public nonReentrant {
        uint256 rpt = _updatePool(_s1, _s2);
        uint256 u = _user[msg.sender];
        uint256 bal = u >> 160;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u & M160))) / 1e18;
        }
        if ((u & M160) != rpt) _user[msg.sender] = rpt | (bal << 160);
        uint256 reward = rewards[msg.sender] + e;
        if (reward > 0) {
            if (e == 0) rewards[msg.sender] = 0;
            else if (reward != e) rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external nonReentrant {
        uint256 s2 = _s2;
        uint256 rpt = _updatePool(_s1, s2);
        uint256 u = _user[msg.sender];
        uint256 bal = u >> 160;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u & M160))) / 1e18;
        }
        uint256 r0 = rewards[msg.sender];
        uint256 reward = r0 + e;
        require(bal > 0, "Cannot withdraw 0");
        _s2 = (s2 & M128) | (((s2 >> 128) - bal) << 128);
        _user[msg.sender] = rpt;
        _safeTransfer(stakingToken, msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (reward > 0) {
            if (r0 != 0) rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external onlyRewardsDistribution {
        uint256 s2 = _s2;
        _updatePool(_s1, s2);
        uint256 s1 = _s1;
        uint256 pf = (s1 >> 200) & M40;
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (s2 & M128);
            rate = (reward + leftover) / dur;
        }
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= M128);
        uint256 npf = block.timestamp + dur;
        require(npf <= M40);
        _s2 = (s2 & ~M128) | rate;
        _s1 = (s1 & (M160 | PAUSED_BIT)) | (block.timestamp << 160) | (npf << 200);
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
        uint256 pf = (_s1 >> 200) & M40;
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
