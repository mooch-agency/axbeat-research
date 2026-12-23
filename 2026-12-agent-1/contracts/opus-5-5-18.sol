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

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // g1: rewardPerTokenStored (152) | lastUpdateTime (40) << 152 | periodFinish (40) << 192
    uint256 private _g1;
    // g2: totalSupply (96) | rewardRate (80) << 96 | rewardsDuration (72) << 176 | paused (8) << 248
    uint256 private _g2;
    // u1: balance (96) | userRewardPerTokenPaid (160) << 96
    mapping(address => uint256) private _u1;
    mapping(address => uint256) private _rew;

    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M152 = (1 << 152) - 1;
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M72 = (1 << 72) - 1;

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
        _g2 = uint256(7 days) << 176;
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
        address n = nominatedOwner;
        require(msg.sender == n, "You must be nominated before you can accept ownership");
        emit OwnerChanged(owner, n);
        owner = n;
        nominatedOwner = address(0);
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== PAUSABLE ========== */

    function paused() external view returns (bool) {
        return (_g2 >> 248) != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g2 = _g2;
        bool cur = (g2 >> 248) != 0;
        if (_paused == cur) {
            return;
        }
        if (_paused) {
            _g2 = g2 | (uint256(1) << 248);
            lastPauseTime = block.timestamp;
        } else {
            _g2 = g2 & ((1 << 248) - 1);
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _g1 >> 192;
    }

    function rewardRate() external view returns (uint256) {
        return (_g2 >> 96) & M80;
    }

    function rewardsDuration() external view returns (uint256) {
        return (_g2 >> 176) & M72;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g1 >> 152) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 & M152;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u1[account] >> 96;
    }

    function rewards(address account) external view returns (uint256) {
        return _rew[account];
    }

    function totalSupply() external view returns (uint256) {
        return _g2 & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u1[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _g1 >> 192;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 t) {
        uint256 pf = g1 >> 192;
        t = block.timestamp < pf ? block.timestamp : pf;
        rpt = g1 & M152;
        uint256 ts = g2 & M96;
        if (ts != 0) {
            unchecked {
                rpt += ((t - ((g1 >> 152) & M40)) * ((g2 >> 96) & M80) * 1e18) / ts;
            }
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_g1, _g2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        uint256 u1 = _u1[account];
        unchecked {
            return ((u1 & M96) * (rpt - (u1 >> 96))) / 1e18 + _rew[account];
        }
    }

    function getRewardForDuration() external view returns (uint256) {
        uint256 g2 = _g2;
        unchecked {
            return ((g2 >> 96) & M80) * ((g2 >> 176) & M72);
        }
    }

    /* ========== INTERNAL ========== */

    /// Updates global reward state; returns the current reward per token.
    function _updateGlobal(uint256 g2) private returns (uint256 rpt) {
        uint256 g1 = _g1;
        uint256 t;
        (rpt, t) = _rpt(g1, g2);
        if (rpt > M152) revert();
        uint256 n = rpt | (t << 152) | ((g1 >> 192) << 192);
        if (n != g1) _g1 = n;
    }

    /// Computes the user's rewards (not stored); returns (balance, rewards, old rewards).
    function _updateUser(address account, uint256 rpt) private view returns (uint256 bal, uint256 rew, uint256 old) {
        uint256 u1 = _u1[account];
        old = _rew[account];
        bal = u1 & M96;
        unchecked {
            rew = (bal * (rpt - (u1 >> 96))) / 1e18 + old;
        }
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        assembly {
            function _tokenCall(t, ptr, len) {
                if iszero(extcodesize(t)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 31)
                    mstore(68, "SafeERC20: call to non-contract")
                    revert(0, 100)
                }
                if iszero(call(gas(), t, 0, ptr, len, 0, 0)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 32)
                    mstore(68, "SafeERC20: low-level call failed")
                    revert(0, 100)
                }
                let rs := returndatasize()
                if rs {
                    if lt(rs, 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    let r := mload(0)
                    if gt(r, 1) { revert(0, 0) }
                    if iszero(r) {
                        mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                        mstore(4, 0x20)
                        mstore(36, 42)
                        mstore(68, "SafeERC20: ERC20 operation did n")
                        mstore(100, "ot succeed")
                        revert(0, 132)
                    }
                }
            }
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), value)
            _tokenCall(token, m, 68)
        }
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 value) private {
        assembly {
            function _tokenCall(t, ptr, len) {
                if iszero(extcodesize(t)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 31)
                    mstore(68, "SafeERC20: call to non-contract")
                    revert(0, 100)
                }
                if iszero(call(gas(), t, 0, ptr, len, 0, 0)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(36, 32)
                    mstore(68, "SafeERC20: low-level call failed")
                    revert(0, 100)
                }
                let rs := returndatasize()
                if rs {
                    if lt(rs, 32) { revert(0, 0) }
                    returndatacopy(0, 0, 32)
                    let r := mload(0)
                    if gt(r, 1) { revert(0, 0) }
                    if iszero(r) {
                        mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                        mstore(4, 0x20)
                        mstore(36, 42)
                        mstore(68, "SafeERC20: ERC20 operation did n")
                        mstore(100, "ot succeed")
                        revert(0, 132)
                    }
                }
            }
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), to)
            mstore(add(m, 68), value)
            _tokenCall(token, m, 100)
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g2 = _g2;
        require((g2 >> 248) == 0, "This action cannot be performed while the contract is paused");
        uint256 rpt = _updateGlobal(g2);
        (uint256 bal, uint256 rew, uint256 old) = _updateUser(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g2 & M96) + amount;
        if (ts > M96) revert();
        unchecked {
            _g2 = g2 + amount;
            _u1[msg.sender] = (rpt << 96) | (bal + amount);
        }
        if (rew != old) _rew[msg.sender] = rew;
        _safeTransferFrom(stakingToken, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        uint256 g2 = _g2;
        uint256 rpt = _updateGlobal(g2);
        (uint256 bal, uint256 rew, uint256 old) = _updateUser(msg.sender, rpt);
        require(amount > 0, "Cannot withdraw 0");
        bal = bal - amount;
        unchecked {
            _g2 = g2 - amount;
        }
        _u1[msg.sender] = (rpt << 96) | bal;
        if (rew != old) _rew[msg.sender] = rew;
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        uint256 rpt = _updateGlobal(_g2);
        uint256 u1 = _u1[msg.sender];
        (uint256 bal, uint256 rew, ) = _updateUser(msg.sender, rpt);
        uint256 n = (rpt << 96) | bal;
        if (n != u1) _u1[msg.sender] = n;
        if (rew > 0) {
            _rew[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    function exit() external nonReentrant {
        uint256 g2 = _g2;
        uint256 rpt = _updateGlobal(g2);
        (uint256 bal, uint256 rew, uint256 old) = _updateUser(msg.sender, rpt);
        require(bal > 0, "Cannot withdraw 0");
        unchecked {
            _g2 = g2 - bal;
        }
        _u1[msg.sender] = rpt << 96;
        if (old != 0) _rew[msg.sender] = 0;
        _safeTransfer(stakingToken, msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (rew > 0) {
            _safeTransfer(rewardsToken, msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g2 = _g2;
        uint256 rpt = _updateGlobal(g2);
        uint256 pf = _g1 >> 192;
        uint256 dur = (g2 >> 176) & M72;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((g2 >> 96) & M80);
            rate = (reward + leftover) / dur;
        }

        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");

        uint256 npf = block.timestamp + dur;
        if (rate > M80 || npf > M40) revert();
        _g1 = rpt | (block.timestamp << 152) | (npf << 192);
        _g2 = (g2 & ~(M80 << 96)) | (rate << 96);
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
        uint256 pf = _g1 >> 192;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        if (_rewardsDuration > M72) revert();
        _g2 = (_g2 & ~(M72 << 176)) | (_rewardsDuration << 176);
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
