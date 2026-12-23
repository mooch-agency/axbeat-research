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
    /* ========== STATE ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;

    // _a: rewardPerTokenStored (160) | lastUpdateTime (40) << 160 | periodFinish (40) << 200
    uint256 private _a;
    // _b: rewardRate (96) | totalSupply (96) << 96 | rewardsDuration (40) << 192 | paused (8) << 232
    uint256 private _b;
    // _u: userRewardPerTokenPaid (160) | balance (96) << 160
    mapping(address => uint256) private _u;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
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
        _b = uint256(7 days) << 192;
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
        return (_b >> 232) & 0xff != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 b = _b;
        bool cur = (b >> 232) & 0xff != 0;
        if (_paused == cur) {
            return;
        }
        if (_paused) {
            _b = b | (uint256(1) << 232);
            lastPauseTime = block.timestamp;
        } else {
            _b = b & ~(uint256(0xff) << 232);
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _a >> 200;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_a >> 160) & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _a & M160;
    }

    function rewardRate() external view returns (uint256) {
        return _b & M96;
    }

    function rewardsDuration() external view returns (uint256) {
        return (_b >> 192) & M40;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account] & M160;
    }

    function totalSupply() external view returns (uint256) {
        return (_b >> 96) & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] >> 160;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _a >> 200;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 a, uint256 b) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = a >> 200;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = a & M160;
        uint256 supply = (b >> 96) & M96;
        if (supply != 0) {
            unchecked {
                // (lta - last) < 2^40, rate < 2^96: no overflow
                rpt += ((lta - ((a >> 160) & M40)) * (b & M96) * 1e18) / supply;
            }
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_a, _b);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_a, _b);
        uint256 u = _u[account];
        return ((u >> 160) * (rpt - (u & M160))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        uint256 b = _b;
        return (b & M96) * ((b >> 192) & M40);
    }

    /* ========== INTERNAL ========== */

    function _panic() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _enter() private {
        assembly {
            if tload(GUARD_SLOT) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "ReentrancyGuard: reentrant call")
                revert(0, 0x64)
            }
            tstore(GUARD_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(GUARD_SLOT, 0)
        }
    }

    /// Updates global and user reward state. Returns packed b, user word, and user rewards.
    function _update(address account, bool needR, bool skipWrite) private returns (uint256 b, uint256 u, uint256 r, uint256 rpt) {
        uint256 a = _a;
        b = _b;
        uint256 lta;
        (rpt, lta) = _rpt(a, b);
        if (rpt > M160) _panic();
        _a = (a & ~((uint256(1) << 200) - 1)) | (lta << 160) | rpt;
        u = _u[account];
        uint256 bal = u >> 160;
        if (bal != 0) {
            r = rewards[account];
            uint256 r2 = (bal * (rpt - (u & M160))) / 1e18 + r;
            // getReward zeroes a non-zero amount right after, before any external call
            if (r2 != r) {
                if (!skipWrite) rewards[account] = r2;
                r = r2;
            }
        } else if (needR) {
            r = rewards[account];
        }
    }

    function _transfer(address token, address to, uint256 value) private {
        _call(token, 0xa9059cbb, address(0), to, value);
    }

    /// selector 0xa9059cbb = transfer(to, value); otherwise transferFrom(from, to, value).
    function _call(address token, uint256 sel, address from, address to, uint256 value) private {
        bool success;
        uint256 ok = 1;
        uint256 n;
        assembly {
            let p := mload(0x40)
            switch eq(sel, 0xa9059cbb)
            case 1 {
                mstore(p, shl(224, sel))
                mstore(add(p, 4), to)
                mstore(add(p, 0x24), value)
                success := call(gas(), token, 0, p, 0x44, 0, 0)
            }
            default {
                mstore(p, shl(224, sel))
                mstore(add(p, 4), from)
                mstore(add(p, 0x24), to)
                mstore(add(p, 0x44), value)
                success := call(gas(), token, 0, p, 0x64, 0, 0)
            }
            n := returndatasize()
            if success {
                if n {
                    if lt(n, 0x20) { revert(0, 0) }
                    returndatacopy(0, 0, 0x20)
                    ok := mload(0)
                    if gt(ok, 1) { revert(0, 0) }
                }
            }
        }
        if (n == 0) require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        require(ok != 0, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require((_b >> 232) & 0xff == 0, "This action cannot be performed while the contract is paused");
        (uint256 b, uint256 u, , uint256 rpt) = _update(msg.sender, false, false);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = ((b >> 96) & M96) + amount;
        if (supply > M96) _panic();
        unchecked {
            uint256 bal = (u >> 160) + amount; // <= supply
            _b = (b & ~(M96 << 96)) | (supply << 96);
            _u[msg.sender] = (bal << 160) | rpt;
        }
        _call(address(stakingToken), 0x23b872dd, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount, uint256 b, uint256 u, uint256 rpt) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply = ((b >> 96) & M96) - amount;
        uint256 bal = (u >> 160) - amount;
        unchecked {
            _b = (b & ~(M96 << 96)) | (supply << 96);
            _u[msg.sender] = (bal << 160) | rpt;
        }
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function withdraw(uint256 amount) external {
        _enter();
        (uint256 b, uint256 u, , uint256 rpt) = _update(msg.sender, false, false);
        _withdraw(amount, b, u, rpt);
        _leave();
    }

    function _getReward(uint256 reward) private {
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function getReward() external {
        _enter();
        (, uint256 u, uint256 r, uint256 rpt) = _update(msg.sender, true, true);
        if (u & M160 != rpt) _u[msg.sender] = (u & ~M160) | rpt;
        _getReward(r);
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 b, uint256 u, uint256 r, uint256 rpt) = _update(msg.sender, true, false);
        _withdraw(u >> 160, b, u, rpt);
        _getReward(r);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 a = _a;
        uint256 b = _b;
        (uint256 rpt, ) = _rpt(a, b);
        if (rpt > M160) _panic();
        uint256 duration = (b >> 192) & M40;
        uint256 pf = a >> 200;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (b & M96);
            rate = (reward + leftover) / duration;
        }

        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        if (rate > M96) _panic();

        uint256 newPf = block.timestamp + duration;
        if (newPf > M40) _panic();
        _a = (newPf << 200) | (block.timestamp << 160) | rpt;
        _b = (b & ~M96) | rate;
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
        uint256 pf = _a >> 200;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        if (_rewardsDuration > M40) _panic();
        _b = (_b & ~(M40 << 192)) | (_rewardsDuration << 192);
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
