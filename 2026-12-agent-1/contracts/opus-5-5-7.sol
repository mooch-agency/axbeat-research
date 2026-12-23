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
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    struct Pool {
        uint96 rewardRate;
        uint40 periodFinish;
        uint40 lastUpdateTime;
        bool paused;
    }
    Pool private _pool;

    struct Acc {
        uint96 totalSupply;
        uint160 rewardPerTokenStored;
    }
    Acc private _acc;

    struct User {
        uint96 balance;
        uint160 paid;
    }
    mapping(address => User) private _users;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant _GUARD = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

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
        return _pool.paused;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == _pool.paused) {
            return;
        }
        _pool.paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        bool entered;
        assembly {
            entered := tload(_GUARD)
        }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(_GUARD, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(_GUARD, 0)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _pool.periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _pool.rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _pool.lastUpdateTime;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _acc.rewardPerTokenStored;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        address account = abi.decode(msg.data[4:], (address));
        return _users[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _acc.totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _pool.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(Pool memory p, Acc memory a) private view returns (uint256 rpt, uint256 lt) {
        uint256 pf = p.periodFinish;
        lt = block.timestamp < pf ? block.timestamp : pf;
        rpt = a.rewardPerTokenStored;
        if (a.totalSupply != 0) {
            unchecked {
                // lt >= lastUpdateTime always; dt < 2^40, rate < 2^96, 1e18 < 2^60
                rpt += ((lt - p.lastUpdateTime) * p.rewardRate * 1e18) / a.totalSupply;
            }
        }
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_pool, _acc);
        return rpt;
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_pool, _acc);
        User memory u = _users[account];
        return (uint256(u.balance) * (rpt - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_pool.rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    uint256 private constant M96 = 0xffffffffffffffffffffffff;
    uint256 private constant M40 = 0xffffffffff;

    /// Updates global state; returns the Acc word (with new rpt) and rpt.
    function _update(uint256 p) private returns (uint256 a, uint256 rpt) {
        assembly {
            a := sload(_acc.slot)
        }
        uint256 pf = (p >> 96) & M40;
        uint256 lut = (p >> 136) & M40;
        uint256 lt_ = block.timestamp < pf ? block.timestamp : pf;
        rpt = a >> 96;
        uint256 ts = a & M96;
        if (lt_ != lut) {
            unchecked {
                if (ts != 0) {
                    rpt += ((lt_ - lut) * (p & M96) * 1e18) / ts;
                }
            }
            assembly {
                sstore(_pool.slot, or(and(p, not(shl(136, M40))), shl(136, lt_)))
            }
            require(rpt <= type(uint160).max);
            a = ts | (rpt << 96);
        }
    }

    function _userSlot(address account) private pure returns (uint256 s) {
        assembly {
            mstore(0, account)
            mstore(0x20, _users.slot)
            s := keccak256(0, 0x40)
        }
    }

    function _rewardSlot(address account) private pure returns (uint256 s) {
        assembly {
            mstore(0, account)
            mstore(0x20, rewards.slot)
            s := keccak256(0, 0x40)
        }
    }

    /// Settles user's rewards; returns new user word (paid = rpt), balance and reward.
    function _settle(uint256 rpt, uint256 rs, bool store) private returns (uint256 bal, uint256 r) {
        uint256 u;
        uint256 us = _userSlot(msg.sender);
        assembly {
            u := sload(us)
            r := sload(rs)
        }
        bal = u & M96;
        uint256 e;
        unchecked {
            e = (bal * (rpt - (u >> 96))) / 1e18;
        }
        if (e != 0) {
            r += e;
            if (store) assembly {
                sstore(rs, r)
            }
        }
    }

    function _call(address token, uint256 len) private {
        bool success;
        uint256 rds;
        uint256 word;
        assembly {
            success := call(gas(), token, 0, add(mload(0x40), 0x1c), len, 0, 0x20)
            rds := returndatasize()
            word := mload(0)
        }
        if (rds == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
        }
        require(success, "SafeERC20: low-level call failed");
        if (rds > 0) {
            if (rds < 32 || word > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(word == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /// Writes calldata for transfer(to, value) to scratch memory at 0x1c and calls.
    function _transfer(address token, address to, uint256 value) private {
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb)
            mstore(add(m, 0x20), to)
            mstore(add(m, 0x40), value)
        }
        _call(token, 0x44);
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 p;
        assembly {
            p := sload(_pool.slot)
        }
        require((p >> 176) & 0xff == 0, "This action cannot be performed while the contract is paused");
        (uint256 a, uint256 rpt) = _update(p);
        uint256 rs = _rewardSlot(msg.sender);
        (uint256 bal, ) = _settle(rpt, rs, true);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (a & M96) + amount;
        require(ts <= M96);
        uint256 us = _userSlot(msg.sender);
        assembly {
            sstore(_acc.slot, or(shl(96, rpt), ts))
            // bal <= ts - amount, so bal + amount <= ts fits
            sstore(us, or(shl(96, rpt), add(bal, amount)))
        }
        address token = address(stakingToken);
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd)
            mstore(add(m, 0x20), caller())
            mstore(add(m, 0x40), address())
            mstore(add(m, 0x60), amount)
        }
        _call(token, 0x64);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount, uint256 a, uint256 rpt, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (a & M96) - amount;
        bal = bal - amount;
        uint256 us = _userSlot(msg.sender);
        assembly {
            sstore(_acc.slot, or(shl(96, rpt), ts))
            sstore(us, or(shl(96, rpt), bal))
        }
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 reward, uint256 rs) private {
        if (reward > 0) {
            assembly {
                sstore(rs, 0)
            }
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function withdraw(uint256 amount) public {
        _enter();
        (uint256 a, uint256 rpt) = _update(_poolWord());
        (uint256 bal, ) = _settle(rpt, _rewardSlot(msg.sender), true);
        _withdraw(amount, a, rpt, bal);
        _leave();
    }

    function _poolWord() private view returns (uint256 p) {
        assembly {
            p := sload(_pool.slot)
        }
    }

    function getReward() public {
        _enter();
        (uint256 a, uint256 rpt) = _update(_poolWord());
        uint256 rs = _rewardSlot(msg.sender);
        (uint256 bal, uint256 r) = _settle(rpt, rs, false);
        uint256 us = _userSlot(msg.sender);
        assembly {
            if iszero(eq(a, sload(_acc.slot))) {
                sstore(_acc.slot, a)
            }
            sstore(us, or(shl(96, rpt), bal))
        }
        _payReward(r, rs);
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 a, uint256 rpt) = _update(_poolWord());
        uint256 rs = _rewardSlot(msg.sender);
        (uint256 bal, uint256 r) = _settle(rpt, rs, true);
        _withdraw(bal, a, rpt, bal);
        _payReward(r, rs);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (uint256 aw, ) = _update(_poolWord());
        assembly {
            sstore(_acc.slot, aw)
        }
        Pool memory p = _pool;
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= p.periodFinish) {
            rate = reward / duration;
        } else {
            uint256 remaining = p.periodFinish - block.timestamp;
            uint256 leftover = remaining * p.rewardRate;
            rate = (reward + leftover) / duration;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 pf = block.timestamp + duration;
        require(rate <= type(uint96).max && pf <= type(uint40).max);
        p.rewardRate = uint96(rate);
        p.lastUpdateTime = uint40(block.timestamp);
        p.periodFinish = uint40(pf);
        _pool = p;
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
        uint256 pf = _pool.periodFinish;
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
