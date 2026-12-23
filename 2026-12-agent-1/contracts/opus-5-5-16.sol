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
    /* ========== STATE VARIABLES ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // rewardPerTokenStored (160) | lastUpdateTime (40) << 160 | periodFinish (40) << 200 | paused (8) << 240
    uint256 private _g1;
    // totalSupply (128) | rewardRate (128) << 128
    uint256 private _g2;

    // compact (bit255=0): balance (90) | rewards (90) << 90 | paid (75) << 180
    // extended (bit255=1): balance (95) | paid (160) << 95, rewards in _rewardsExt
    mapping(address => uint256) private _users;
    mapping(address => uint256) private _rewardsExt;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M40 = 0xFFFFFFFFFF;
    uint256 private constant M75 = (1 << 75) - 1;
    uint256 private constant M90 = (1 << 90) - 1;
    uint256 private constant M95 = (1 << 95) - 1;
    uint256 private constant M128 = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF;
    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant GUARD_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== PAUSABLE ========== */

    function paused() external view returns (bool) {
        return (_g1 >> 240) & 1 == 1;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g1 = _g1;
        bool cur = (g1 >> 240) & 1 == 1;
        if (_paused == cur) {
            return;
        }
        if (_paused) {
            _g1 = g1 | (uint256(1) << 240);
            lastPauseTime = block.timestamp;
        } else {
            _g1 = g1 & ~(uint256(0xFF) << 240);
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        bool entered;
        assembly {
            entered := tload(GUARD_SLOT)
        }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(GUARD_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(GUARD_SLOT, 0)
        }
    }

    function _overflow() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return _g2 & M128;
    }

    function balanceOf(address account) external view returns (uint256 bal) {
        (bal, , , ) = _load(account);
    }

    function rewards(address account) external view returns (uint256 r) {
        (, , r, ) = _load(account);
    }

    function _load(address a) private view returns (uint256 bal, uint256 paid, uint256 r, bool ext) {
        uint256 u = _users[a];
        if (u >> 255 == 0) {
            bal = u & M90;
            r = (u >> 90) & M90;
            paid = (u >> 180) & M75;
        } else {
            ext = true;
            bal = u & M95;
            paid = (u >> 95) & M160;
            r = _rewardsExt[a];
        }
    }

    function _store(address a, uint256 bal, uint256 paid, uint256 r, bool ext, uint256 rOld) private {
        if (!ext && bal <= M90 && r <= M90 && paid <= M75) {
            _users[a] = bal | (r << 90) | (paid << 180);
        } else {
            _users[a] = (uint256(1) << 255) | bal | (paid << 95);
            if (!ext) rOld = 0;
            if (r != rOld) _rewardsExt[a] = r;
        }
    }

    function periodFinish() external view returns (uint256) {
        return (_g1 >> 200) & M40;
    }

    function rewardRate() external view returns (uint256) {
        return _g2 >> 128;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g1 >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 & M160;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (, paid, , ) = _load(account);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_g1 >> 200) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (g1 >> 200) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = g1 & M160;
        uint256 ts = g2 & M128;
        if (ts != 0) {
            rpt = rpt + (((lta - ((g1 >> 160) & M40)) * (g2 >> 128) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_g1, _g2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        (uint256 bal, uint256 paid, uint256 r, ) = _load(account);
        return (bal * (rpt - paid)) / 1e18 + r;
    }

    function getRewardForDuration() external view returns (uint256) {
        return (_g2 >> 128) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Updates global reward state; returns new g1 (written) and rpt.
    function _updateGlobal(uint256 g1, uint256 g2) private returns (uint256 rpt) {
        uint256 lta;
        (rpt, lta) = _rpt(g1, g2);
        if (rpt > M160) _overflow();
        _g1 = (g1 & ~((uint256(1) << 200) - 1)) | rpt | (lta << 160);
    }

    function stake(uint256 amount) external {
        _enter();
        uint256 g1 = _g1;
        require((g1 >> 240) & 1 == 0, "This action cannot be performed while the contract is paused");
        uint256 g2 = _g2;
        uint256 rpt = _updateGlobal(g1, g2);
        (uint256 bal, uint256 paid, uint256 r, bool ext) = _load(msg.sender);
        uint256 nr = (bal * (rpt - paid)) / 1e18 + r;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g2 & M128) + amount;
        if (ts > M95) _overflow();
        _g2 = (g2 & ~M128) | ts;
        _store(msg.sender, bal + amount, rpt, nr, ext, r);
        _safeTransferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount, bool isExit) private returns (uint256 nr, uint256 r) {
        uint256 g2 = _g2;
        uint256 rpt = _updateGlobal(_g1, g2);
        (uint256 bal, uint256 paid, uint256 r0, bool ext) = _load(msg.sender);
        r = r0;
        nr = (bal * (rpt - paid)) / 1e18 + r0;
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (g2 & M128) - amount;
        bal = bal - amount;
        _g2 = (g2 & ~M128) | ts;
        _store(msg.sender, bal, rpt, isExit ? 0 : nr, ext, r0);
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function withdraw(uint256 amount) external {
        _enter();
        _withdraw(amount, false);
        _leave();
    }

    function _payReward(uint256 nr) private {
        if (nr > 0) {
            _safeTransfer(address(rewardsToken), msg.sender, nr);
            emit RewardPaid(msg.sender, nr);
        }
    }

    function getReward() external {
        _enter();
        uint256 rpt = _updateGlobal(_g1, _g2);
        (uint256 bal, uint256 paid, uint256 r, bool ext) = _load(msg.sender);
        uint256 nr = (bal * (rpt - paid)) / 1e18 + r;
        _store(msg.sender, bal, rpt, 0, ext, r);
        _payReward(nr);
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 bal, , , ) = _load(msg.sender);
        (uint256 nr, ) = _withdraw(bal, true);
        _payReward(nr);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 rpt, ) = _rpt(g1, g2);
        if (rpt > M160) _overflow();
        uint256 pf = (g1 >> 200) & M40;
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (g2 >> 128);
            rate = (reward + leftover) / dur;
        }

        uint balance = IERC20(rewardsToken).balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");

        uint256 npf = block.timestamp + dur;
        if (rate > M128 || npf > M40) _overflow();
        _g2 = (g2 & M128) | (rate << 128);
        _g1 = (g1 & (uint256(0xFFFF) << 240)) | rpt | (block.timestamp << 160) | (npf << 200);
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
        uint256 pf = (_g1 >> 200) & M40;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== SAFE ERC20 ========== */

    function _safeTransfer(address token, address to, uint256 value) private {
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            let p := mload(0x40)
            mstore(p, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), to)
            mstore(add(p, 36), value)
            ok := call(gas(), token, 0, p, 68, 0, 32)
            rs := returndatasize()
            rv := mload(0)
        }
        _checkReturn(token, ok, rs, rv);
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            let p := mload(0x40)
            mstore(p, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), from)
            mstore(add(p, 36), to)
            mstore(add(p, 68), value)
            ok := call(gas(), token, 0, p, 100, 0, 32)
            rs := returndatasize()
            rv := mload(0)
        }
        _checkReturn(token, ok, rs, rv);
    }

    function _checkReturn(address token, bool ok, uint256 rs, uint256 rv) private view {
        // Fast path: a clean `true` return. Otherwise check in the original order.
        if (ok && rs >= 32 && rv == 1) return;
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            if (rs < 32 || rv > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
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
