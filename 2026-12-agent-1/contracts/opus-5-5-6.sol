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
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // slot: rewardPerTokenStored (160) | lastUpdateTime (40)
    struct G1 {
        uint160 rpts;
        uint40 lut;
    }
    // slot: totalSupply (96) | periodFinish (40) | rewardRate (96) | paused (8)
    struct G2 {
        uint96 totalSupply;
        uint40 periodFinish;
        uint96 rewardRate;
        bool paused;
    }
    // per user: paid (160) | rewards (96)
    struct U {
        uint160 paid;
        uint96 rewards;
    }

    G1 private g1;
    G2 private g2;
    mapping(address => U) private _u;
    mapping(address => uint256) private _balances;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant _GUARD = 0x8e94fed44239eb2314ab7a406345e6c5a8f0ccedf3b600de3d004e672c33abf4;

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
        return g2.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == g2.paused) {
            return;
        }
        g2.paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    modifier nonReentrant() {
        assembly {
            if tload(_GUARD) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "ReentrancyGuard: reentrant call")
                revert(0, 0x64)
            }
            tstore(_GUARD, 1)
        }
        _;
        assembly {
            tstore(_GUARD, 0)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return g2.periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return g2.rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return g1.lut;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return g1.rpts;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account].paid;
    }

    function rewards(address account) external view returns (uint256) {
        return _u[account].rewards;
    }

    function totalSupply() external view returns (uint256) {
        return g2.totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _balances[account];
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = g2.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(G1 memory a, G2 memory b) private view returns (uint256 rpt, uint256 ltra) {
        uint256 pf = b.periodFinish;
        ltra = block.timestamp < pf ? block.timestamp : pf;
        rpt = a.rpts;
        uint256 ts = b.totalSupply;
        if (ts != 0) {
            rpt = rpt + (((ltra - a.lut) * uint256(b.rewardRate) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rpt(g1, g2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 r, ) = _rpt(g1, g2);
        U memory u = _u[account];
        return (_balances[account] * (r - u.paid)) / 1e18 + u.rewards;
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(g2.rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    function _toU160(uint256 x) private pure returns (uint160) {
        if (x > type(uint160).max) _panic();
        return uint160(x);
    }

    function _toU96(uint256 x) private pure returns (uint96) {
        if (x > type(uint96).max) _panic();
        return uint96(x);
    }

    function _panic() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant M96 = (1 << 96) - 1;

    /// Updates global and the user's reward state. Returns the user's reward.
    function _update(uint256 w2, address account, uint256 bal, bool clear) private returns (uint256 reward) {
        assembly {
            let ts := and(w2, M96)
            let pf := and(shr(96, w2), 0xffffffffff)
            let rate := and(shr(136, w2), M96)
            let w1 := sload(g1.slot)
            let rpt := and(w1, M160)
            let ltra := timestamp()
            if lt(pf, ltra) { ltra := pf }
            if ts {
                rpt := add(rpt, div(mul(mul(sub(ltra, shr(160, w1)), rate), 1000000000000000000), ts))
                if gt(rpt, M160) {
                    mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x11)
                    revert(0, 0x24)
                }
            }
            sstore(g1.slot, or(rpt, shl(160, ltra)))
            mstore(0, account)
            mstore(0x20, _u.slot)
            let us := keccak256(0, 0x40)
            let u := sload(us)
            reward := add(div(mul(bal, sub(rpt, and(u, M160))), 1000000000000000000), shr(160, u))
            if gt(reward, M96) {
                mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x11)
                revert(0, 0x24)
            }
            switch clear
            case 0 { sstore(us, or(rpt, shl(160, reward))) }
            default { sstore(us, rpt) }
        }
    }

    function _call(address token, uint256 sel, address from, address to, uint256 value) private {
        assembly {
            let m := mload(0x40)
            let data := m
            switch from
            case 0 {
                mstore(add(m, 0x20), shl(224, sel))
                mstore(add(m, 0x24), to)
                mstore(add(m, 0x44), value)
                mstore(m, 0x44)
            }
            default {
                mstore(add(m, 0x20), shl(224, sel))
                mstore(add(m, 0x24), from)
                mstore(add(m, 0x44), to)
                mstore(add(m, 0x64), value)
                mstore(m, 0x64)
            }
            let ok := call(gas(), token, 0, add(data, 0x20), mload(data), 0, 0x20)
            if iszero(ok) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 32)
                mstore(0x44, "SafeERC20: low-level call failed")
                revert(0, 0x64)
            }
            let rs := returndatasize()
            if iszero(rs) {
                if iszero(extcodesize(token)) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(0x24, 31)
                    mstore(0x44, "SafeERC20: call to non-contract")
                    revert(0, 0x64)
                }
            }
            if rs {
                if lt(rs, 0x20) { revert(0, 0) }
                let v := mload(0)
                if gt(v, 1) { revert(0, 0) }
                if iszero(v) {
                    mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(4, 0x20)
                    mstore(0x24, 42)
                    mstore(0x44, "SafeERC20: ERC20 operation did n")
                    mstore(0x64, "ot succeed")
                    revert(0, 0x84)
                }
            }
        }
    }

    function _transfer(IERC20 token, address to, uint256 value) private {
        _call(address(token), 0xa9059cbb, address(0), to, value);
    }

    function _bal() private view returns (uint256 bal) {
        assembly {
            mstore(0, caller())
            mstore(0x20, _balances.slot)
            bal := sload(keccak256(0, 0x40))
        }
    }

    function _withdraw(uint256 w2, uint256 bal, uint256 amount) private {
        require(amount > 0, "Cannot withdraw 0");
        assembly {
            if or(gt(amount, and(w2, M96)), gt(amount, bal)) {
                mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x11)
                revert(0, 0x24)
            }
            sstore(g2.slot, sub(w2, amount))
            mstore(0, caller())
            mstore(0x20, _balances.slot)
            sstore(keccak256(0, 0x40), sub(bal, amount))
        }
        _call(address(stakingToken), 0xa9059cbb, address(0), msg.sender, amount);
        bytes32 tWithdrawn = Withdrawn.selector;
        assembly {
            mstore(0, amount)
            log2(0, 0x20, tWithdrawn, caller())
        }
    }

    function _getReward(uint256 reward) private {
        if (reward > 0) {
            _call(address(rewardsToken), 0xa9059cbb, address(0), msg.sender, reward);
            bytes32 tRewardPaid = RewardPaid.selector;
        assembly {
            mstore(0, reward)
            log2(0, 0x20, tRewardPaid, caller())
        }
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 w2;
        assembly { w2 := sload(g2.slot) }
        require((w2 >> 232) & 0xff == 0, "This action cannot be performed while the contract is paused");
        uint256 bal = _bal();
        _update(w2, msg.sender, bal, false);
        require(amount > 0, "Cannot stake 0");
        assembly {
            let ts := add(and(w2, M96), amount)
            if or(gt(ts, M96), lt(ts, amount)) {
                mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x11)
                revert(0, 0x24)
            }
            sstore(g2.slot, or(and(w2, not(M96)), ts))
            mstore(0, caller())
            mstore(0x20, _balances.slot)
            sstore(keccak256(0, 0x40), add(bal, amount))
        }
        _call(address(stakingToken), 0x23b872dd, msg.sender, address(this), amount);
        bytes32 tStaked = Staked.selector;
        assembly {
            mstore(0, amount)
            log2(0, 0x20, tStaked, caller())
        }
    }

    function withdraw(uint256 amount) external nonReentrant {
        uint256 w2;
        assembly { w2 := sload(g2.slot) }
        uint256 bal = _bal();
        _update(w2, msg.sender, bal, false);
        _withdraw(w2, bal, amount);
    }

    function getReward() external nonReentrant {
        uint256 w2;
        assembly { w2 := sload(g2.slot) }
        uint256 reward = _update(w2, msg.sender, _bal(), true);
        _getReward(reward);
    }

    function exit() external nonReentrant {
        uint256 w2;
        assembly { w2 := sload(g2.slot) }
        uint256 bal = _bal();
        uint256 reward = _update(w2, msg.sender, bal, true);
        _withdraw(w2, bal, bal);
        _getReward(reward);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        G2 memory b = g2;
        {
            G1 memory a = g1;
            (uint256 rpt, uint256 ltra) = _rpt(a, b);
            g1 = G1(_toU160(rpt), uint40(ltra));
        }
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= b.periodFinish) {
            rate = reward / duration;
        } else {
            uint256 remaining = b.periodFinish - block.timestamp;
            uint256 leftover = remaining * b.rewardRate;
            rate = (reward + leftover) / duration;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        g1.lut = uint40(block.timestamp);
        uint256 pf = block.timestamp + duration;
        if (pf > type(uint40).max) _panic();
        b.rewardRate = _toU96(rate);
        b.periodFinish = uint40(pf);
        g2 = b;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _transfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = g2.periodFinish;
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
