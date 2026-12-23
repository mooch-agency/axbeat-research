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
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;

    // packed: [0:40) periodFinish, [40:80) lastUpdateTime, [80:176) rewardRate,
    // [176:184) paused, [184:224) rewardsDuration
    uint256 private _g;
    // [0:96) totalSupply, [96:256) rewardPerTokenStored
    uint256 private _s;
    // [0:96) balance, [96:256) userRewardPerTokenPaid
    mapping(address => uint256) private _u;
    mapping(address => uint256) private _rw;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    // transient slot for the re-entry guard
    uint256 private constant GUARD = 0x5a7c1f0e9d3b2a41;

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
        _g = uint256(7 days) << 184;
    }

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier nonReentrant() {
        uint256 slot = GUARD;
        uint256 v;
        assembly { v := tload(slot) }
        require(v == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(slot, 1) }
        _;
        assembly { tstore(slot, 0) }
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
        uint256 g = _g;
        if (_paused == (((g >> 176) & 0xff) != 0)) {
            return;
        }
        if (_paused) {
            _g = g | (uint256(1) << 176);
            lastPauseTime = block.timestamp;
        } else {
            _g = g & ~(uint256(0xff) << 176);
        }
        emit PauseChanged(_paused);
    }

    /* ===== VIEWS ===== */

    function paused() external view returns (bool) {
        return ((_g >> 176) & 0xff) != 0;
    }

    function periodFinish() external view returns (uint256) {
        return _g & M40;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g >> 40) & M40;
    }

    function rewardRate() external view returns (uint256) {
        return (_g >> 80) & M96;
    }

    function rewardsDuration() external view returns (uint256) {
        return _g >> 184;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _s >> 96;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account] >> 96;
    }

    function rewards(address account) external view returns (uint256) {
        return _rw[account];
    }

    function totalSupply() external view returns (uint256) {
        return _s & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _g & M40;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256) {
        return _rpt(_g, _s);
    }

    function _rpt(uint256 g, uint256 s) private view returns (uint256) {
        uint256 supply = s & M96;
        if (supply == 0) {
            return s >> 96;
        }
        uint256 f = g & M40;
        uint256 t = block.timestamp < f ? block.timestamp : f;
        return (s >> 96) + (((t - ((g >> 40) & M40)) * ((g >> 80) & M96) * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _u[account];
        return ((u & M96) * (_rpt(_g, _s) - (u >> 96))) / 1e18 + _rw[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        uint256 g = _g;
        return ((g >> 80) & M96) * (g >> 184);
    }

    /* ===== MUTATIVE ===== */

    // Updates global time (writes _g if needed) and user's pending rewards.
    // Returns supply, user balance, new rewardPerToken and (if claim) the reward owed.
    function _sync(address a, bool claim) private returns (uint256 supply, uint256 bal, uint256 rpt, uint256 r) {
        uint256 g = _g;
        uint256 s = _s;
        rpt = _rpt(g, s);
        supply = s & M96;
        {
            uint256 f = g & M40;
            uint256 t = block.timestamp < f ? block.timestamp : f;
            if (t != ((g >> 40) & M40)) {
                _g = (g & ~(M40 << 40)) | (t << 40);
            }
        }
        uint256 u = _u[a];
        bal = u & M96;
        uint256 e;
        if (bal != 0) {
            e = (bal * (rpt - (u >> 96))) / 1e18;
        }
        if (claim) {
            uint256 old = _rw[a];
            r = old + e;
            if (old != 0 && r != 0) {
                _rw[a] = 0;
            }
        } else if (e != 0) {
            _rw[a] = _rw[a] + e;
        }
    }

    function stake(uint256 amount) external nonReentrant {
        require(((_g >> 176) & 0xff) == 0, "This action cannot be performed while the contract is paused");
        (uint256 supply, uint256 bal, uint256 rpt, ) = _sync(msg.sender, false);
        require(amount > 0, "Cannot stake 0");
        supply += amount;
        bal += amount;
        require(supply <= M96 && rpt < (1 << 160));
        _s = (rpt << 96) | supply;
        _u[msg.sender] = (rpt << 96) | bal;
        _safeTransferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (uint256 supply, uint256 bal, uint256 rpt, ) = _sync(msg.sender, false);
        require(amount > 0, "Cannot withdraw 0");
        supply -= amount;
        bal -= amount;
        require(rpt < (1 << 160));
        _s = (rpt << 96) | supply;
        _u[msg.sender] = (rpt << 96) | bal;
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (uint256 supply, uint256 bal, uint256 rpt, uint256 r) = _sync(msg.sender, true);
        require(rpt < (1 << 160));
        _s = (rpt << 96) | supply;
        _u[msg.sender] = (rpt << 96) | bal;
        if (r > 0) {
            _safeTransfer(address(rewardsToken), msg.sender, r);
            emit RewardPaid(msg.sender, r);
        }
    }

    function exit() external nonReentrant {
        (uint256 supply, uint256 bal, uint256 rpt, uint256 r) = _sync(msg.sender, true);
        require(bal > 0, "Cannot withdraw 0");
        require(rpt < (1 << 160));
        _s = (rpt << 96) | (supply - bal);
        _u[msg.sender] = rpt << 96;
        _safeTransfer(address(stakingToken), msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (r > 0) {
            _safeTransfer(address(rewardsToken), msg.sender, r);
            emit RewardPaid(msg.sender, r);
        }
    }

    /* ===== RESTRICTED ===== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g = _g;
        uint256 s = _s;
        uint256 rpt = _rpt(g, s);
        require(rpt < (1 << 160));
        _s = (rpt << 96) | (s & M96);
        uint256 f = g & M40;
        uint256 dur = g >> 184;
        uint256 rate;
        if (block.timestamp >= f) {
            rate = reward / dur;
        } else {
            rate = (reward + (f - block.timestamp) * ((g >> 80) & M96)) / dur;
        }
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= M96);
        uint256 nf = block.timestamp + dur;
        require(nf <= M40);
        _g = (g & (0xff << 176)) | (dur << 184) | (rate << 80) | (block.timestamp << 40) | nf;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 g = _g;
        uint256 f = g & M40;
        require(
            f == 0 || block.timestamp > f,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_rewardsDuration <= M40);
        _g = (g & ((1 << 184) - 1)) | (_rewardsDuration << 184);
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ===== token helpers (SafeERC20 semantics) ===== */

    function _safeTransfer(address token, address to, uint256 value) private {
        bool ok;
        uint256 rs;
        uint256 val;
        uint256 size;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), value)
            mstore(0, 0)
            ok := call(gas(), token, 0, m, 68, 0, 32)
            rs := returndatasize()
            val := mload(0)
            size := extcodesize(token)
        }
        _check(ok, rs, val, size);
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        bool ok;
        uint256 rs;
        uint256 val;
        uint256 size;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), to)
            mstore(add(m, 68), value)
            mstore(0, 0)
            ok := call(gas(), token, 0, m, 100, 0, 32)
            rs := returndatasize()
            val := mload(0)
            size := extcodesize(token)
        }
        _check(ok, rs, val, size);
    }

    function _check(bool ok, uint256 rs, uint256 val, uint256 size) private pure {
        if (rs == 0) {
            require(size > 0, "SafeERC20: call to non-contract");
            require(ok, "SafeERC20: low-level call failed");
            return;
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs < 32 || val > 1) {
            assembly { revert(0, 0) }
        }
        require(val == 1, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ===== EVENTS ===== */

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
