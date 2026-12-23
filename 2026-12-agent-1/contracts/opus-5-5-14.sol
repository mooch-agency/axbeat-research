// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, immutable tokens, transient re-entry guard, inline token calls.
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
    /* ========== OWNED ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

    // _a: [0..63] periodFinish, [64..127] lastUpdateTime, [128..247] rewardRate, [248..255] paused
    uint256 private _a;
    // _b: [0..95] totalSupply, [96..255] rewardPerTokenStored
    uint256 private _b;
    // _u: [0..95] balance; [255] extended flag.
    //   compact (flag 0): [96..175] userRewardPerTokenPaid, [176..254] rewards
    //   extended (flag 1): [96..254] userRewardPerTokenPaid, rewards in _rewards
    mapping(address => uint256) private _u;
    mapping(address => uint256) private _rewards;

    bool private transient _entered;

    uint256 private constant M64 = 0xFFFFFFFFFFFFFFFF;
    uint256 private constant M96 = 0xFFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 private constant M120 = (1 << 120) - 1;
    uint256 private constant M159 = (1 << 159) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M79 = (1 << 79) - 1;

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
    }

    /* ========== OWNED / DISTRIBUTION / PAUSABLE ========== */

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function paused() public view returns (bool) {
        return (_a >> 248) != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 a = _a;
        if (_paused == ((a >> 248) != 0)) {
            return;
        }
        if (_paused) {
            _a = a | (uint256(1) << 248);
            lastPauseTime = block.timestamp;
        } else {
            _a = a & ~(uint256(0xFF) << 248);
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _a & M64;
    }

    function rewardRate() external view returns (uint256) {
        return (_a >> 128) & M120;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_a >> 64) & M64;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _b >> 96;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        uint256 u = _u[account];
        return (u >> 255) != 0 ? (u >> 96) & M159 : (u >> 96) & M80;
    }

    function rewards(address account) public view returns (uint256) {
        uint256 u = _u[account];
        return (u >> 255) != 0 ? _rewards[account] : (u >> 176) & M79;
    }

    function totalSupply() external view returns (uint256) {
        return _b & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _a & M64;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 a, uint256 b) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = a & M64;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = b >> 96;
        uint256 ts = b & M96;
        if (ts != 0) {
            rpt = rpt + (((lta - ((a >> 64) & M64)) * ((a >> 128) & M120) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_a, _b);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_a, _b);
        (uint256 bal, uint256 paid, uint256 old, ) = _load(account);
        return (bal * (rpt - paid)) / 1e18 + old;
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_a >> 128) & M120) * rewardsDuration;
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
        require(!_entered, "ReentrancyGuard: reentrant call");
        _entered = true;
    }

    /// Global update; returns new a, new rpt, and b (unchanged totalSupply bits).
    function _update() private returns (uint256 a, uint256 rpt, uint256 b) {
        a = _a;
        b = _b;
        uint256 lta;
        (rpt, lta) = _rpt(a, b);
        if (rpt >> 159 != 0) _panic();
        a = (a & ~(M64 << 64)) | (lta << 64);
        _a = a;
    }

    function _load(address account) private view returns (uint256 bal, uint256 paid, uint256 old, bool x) {
        uint256 u = _u[account];
        bal = u & M96;
        if ((u >> 255) != 0) {
            x = true;
            paid = (u >> 96) & M159;
            old = _rewards[account];
        } else {
            paid = (u >> 96) & M80;
            old = (u >> 176) & M79;
        }
    }

    function _store(uint256 bal, uint256 rpt, uint256 r, bool x, uint256 old) private {
        if (rpt <= M80 && r <= M79) {
            _u[msg.sender] = bal | (rpt << 96) | (r << 176);
            if (x && old != 0) _rewards[msg.sender] = 0;
        } else {
            _u[msg.sender] = bal | (rpt << 96) | (uint256(1) << 255);
            if (r != (x ? old : 0)) _rewards[msg.sender] = r;
        }
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        bool success;
        uint256 rds;
        uint256 r;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0xa9059cbb))
            mstore(add(p, 4), to)
            mstore(add(p, 36), value)
            success := call(gas(), token, 0, p, 68, 0, 32)
            rds := returndatasize()
            r := mload(0)
        }
        _checkCall(address(token), success, rds, r);
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 value) private {
        bool success;
        uint256 rds;
        uint256 r;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0x23b872dd))
            mstore(add(p, 4), from)
            mstore(add(p, 36), to)
            mstore(add(p, 68), value)
            success := call(gas(), token, 0, p, 100, 0, 32)
            rds := returndatasize()
            r := mload(0)
        }
        _checkCall(address(token), success, rds, r);
    }

    function _checkCall(address token, bool success, uint256 rds, uint256 r) private view {
        if (rds == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            require(success, "SafeERC20: low-level call failed");
        } else {
            require(success, "SafeERC20: low-level call failed");
            if (rds < 32 || r > 1) revert();
            require(r == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require((_a >> 248) == 0, "This action cannot be performed while the contract is paused");
        (, uint256 rpt, uint256 b) = _update();
        (uint256 bal, uint256 paid, uint256 old, bool x) = _load(msg.sender);
        uint256 r = (bal * (rpt - paid)) / 1e18 + old;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (b & M96) + amount;
        if (ts > M96) _panic();
        _b = ts | (rpt << 96);
        _store(bal + amount, rpt, r, x, old);
        _safeTransferFrom(stakingToken, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _entered = false;
    }

    function withdraw(uint256 amount) external {
        _enter();
        (, uint256 rpt, uint256 b) = _update();
        (uint256 bal, uint256 paid, uint256 old, bool x) = _load(msg.sender);
        uint256 r = (bal * (rpt - paid)) / 1e18 + old;
        require(amount > 0, "Cannot withdraw 0");
        if (amount > bal) _panic();
        _b = ((b & M96) - amount) | (rpt << 96);
        _store(bal - amount, rpt, r, x, old);
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _entered = false;
    }

    function getReward() external {
        _enter();
        (, uint256 rpt, uint256 b) = _update();
        (uint256 bal, uint256 paid, uint256 old, bool x) = _load(msg.sender);
        uint256 r = (bal * (rpt - paid)) / 1e18 + old;
        _b = (b & M96) | (rpt << 96);
        _store(bal, rpt, 0, x, old);
        if (r > 0) {
            _safeTransfer(rewardsToken, msg.sender, r);
            emit RewardPaid(msg.sender, r);
        }
        _entered = false;
    }

    function exit() external {
        _enter();
        (, uint256 rpt, uint256 b) = _update();
        (uint256 bal, uint256 paid, uint256 old, bool x) = _load(msg.sender);
        uint256 r = (bal * (rpt - paid)) / 1e18 + old;
        require(bal > 0, "Cannot withdraw 0");
        _b = ((b & M96) - bal) | (rpt << 96);
        _store(0, rpt, 0, x, old);
        _safeTransfer(stakingToken, msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (r > 0) {
            _safeTransfer(rewardsToken, msg.sender, r);
            emit RewardPaid(msg.sender, r);
        }
        _entered = false;
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (uint256 a, uint256 rpt, uint256 b) = _update();
        _b = (b & M96) | (rpt << 96);
        uint256 duration = rewardsDuration;
        uint256 pf = a & M64;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((a >> 128) & M120);
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        if (rate > M120) _panic();
        uint256 newPf = block.timestamp + duration;
        if (newPf > M64) _panic();
        _a = (a & (uint256(0xFF) << 248)) | (rate << 128) | (block.timestamp << 64) | newPf;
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
        uint256 pf = _a & M64;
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
