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

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;
    uint256 public rewardPerTokenStored;

    mapping(address => uint256) public userRewardPerTokenPaid;
    // balance (low 128 bits) | rewards (high 128 bits)
    mapping(address => uint256) private _u;

    // bits 0-31 lastUpdateTime, 32-71 periodFinish, 72-167 totalSupply, 168-247 rewardRate, 248-255 paused
    uint256 private _p;

    uint256 private constant M32 = 0xffffffff;
    uint256 private constant M40 = 0xffffffffff;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M128 = (1 << 128) - 1;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== guard ========== */

    function _enter() private {
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
    }

    function _leave() private {
        assembly { tstore(0, 0) }
    }

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    /* ========== Owned ========== */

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

    function paused() external view returns (bool) {
        return (_p >> 248) != 0;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 p = _p;
        if (_paused == ((p >> 248) != 0)) {
            return;
        }
        _p = (p & ((1 << 248) - 1)) | (_paused ? (1 << 248) : 0);
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function totalSupply() external view returns (uint256) {
        return (_p >> 72) & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M128;
    }

    function rewards(address account) external view returns (uint256) {
        return _u[account] >> 128;
    }

    function periodFinish() external view returns (uint256) {
        return (_p >> 32) & M40;
    }

    function rewardRate() external view returns (uint256) {
        return (_p >> 168) & M80;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _p & M32;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = (_p >> 32) & M40;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 p = _p;
        uint256 supply = (p >> 72) & M96;
        if (supply == 0) {
            return rewardPerTokenStored;
        }
        uint256 f = (p >> 32) & M40;
        uint256 t = block.timestamp < f ? block.timestamp : f;
        return rewardPerTokenStored + (((t - (p & M32)) * ((p >> 168) & M80) * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _u[account];
        return (u & M128) * (rewardPerToken() - userRewardPerTokenPaid[account]) / 1e18 + (u >> 128);
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_p >> 168) & M80) * rewardsDuration;
    }

    /* ========== internals ========== */

    // Advances the global accumulator; returns packed state (not yet stored) and the new reward per token.
    function _accrue(uint256 p) private returns (uint256, uint256 rpt) {
        rpt = rewardPerTokenStored;
        uint256 f = (p >> 32) & M40;
        uint256 t = block.timestamp < f ? block.timestamp : f;
        uint256 supply = (p >> 72) & M96;
        if (supply != 0) {
            rpt += (((t - (p & M32)) * ((p >> 168) & M80) * 1e18) / supply);
            rewardPerTokenStored = rpt;
        }
        require(t <= M32, "Timestamp too large");
        return ((p & ~M32) | t, rpt);
    }

    // Returns balance and updated rewards of msg.sender; stores paid pointer.
    function _user(uint256 rpt) private returns (uint256 bal, uint256 rew) {
        uint256 u = _u[msg.sender];
        bal = u & M128;
        rew = u >> 128;
        uint256 paid = userRewardPerTokenPaid[msg.sender];
        if (paid != rpt) {
            rew += bal * (rpt - paid) / 1e18;
            require(rew <= M128, "Rewards too large");
            userRewardPerTokenPaid[msg.sender] = rpt;
        }
    }

    function _xfer(address token, uint256 sel, uint256 a, uint256 b, uint256 len) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        bool ok;
        uint256 rs;
        uint256 v;
        assembly {
            let m := mload(0x40)
            mstore(m, shl(224, sel))
            mstore(add(m, 4), a)
            mstore(add(m, 36), b)
            if eq(len, 100) { mstore(add(m, 68), calldataload(4)) }
            mstore(0, 0)
            ok := call(gas(), token, 0, m, len, 0, 0x20)
            rs := returndatasize()
            v := mload(0)
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            if (rs < 32 || v > 1) {
                assembly { revert(0, 0) }
            }
            require(v == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _send(address token, address to, uint256 amount) private {
        _xfer(token, 0xa9059cbb, uint256(uint160(to)), amount, 68);
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        uint256 p = _p;
        require(p >> 248 == 0, "This action cannot be performed while the contract is paused");
        uint256 rpt;
        (p, rpt) = _accrue(p);
        (uint256 bal, uint256 rew) = _user(rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = ((p >> 72) & M96) + amount;
        require(supply <= M96, "Stake too large");
        p = (p & ~(M96 << 72)) | (supply << 72);
        _p = p;
        _u[msg.sender] = (bal + amount) | (rew << 128);
        // transferFrom(msg.sender, this, amount)
        {
            address token = address(stakingToken);
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            bool ok;
            uint256 rs;
            uint256 v;
            assembly {
                let m := mload(0x40)
                mstore(m, shl(224, 0x23b872dd))
                mstore(add(m, 4), caller())
                mstore(add(m, 36), address())
                mstore(add(m, 68), amount)
                mstore(0, 0)
                ok := call(gas(), token, 0, m, 100, 0, 0x20)
                rs := returndatasize()
                v := mload(0)
            }
            require(ok, "SafeERC20: low-level call failed");
            if (rs > 0) {
                if (rs < 32 || v > 1) {
                    assembly { revert(0, 0) }
                }
                require(v == 1, "SafeERC20: ERC20 operation did not succeed");
            }
        }
        assembly {
            mstore(0, amount)
            log2(0, 32, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
        }
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        uint256 p = _p;
        uint256 rpt;
        (p, rpt) = _accrue(p);
        (uint256 bal, uint256 rew) = _user(rpt);
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply = ((p >> 72) & M96) - amount;
        bal = bal - amount;
        p = (p & ~(M96 << 72)) | (supply << 72);
        _p = p;
        _u[msg.sender] = bal | (rew << 128);
        _send(address(stakingToken), msg.sender, amount);
        assembly {
            mstore(0, amount)
            log2(0, 32, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
        }
        _leave();
    }

    function getReward() public {
        _enter();
        uint256 p = _p;
        uint256 rpt;
        (p, rpt) = _accrue(p);
        _p = p;
        (uint256 bal, uint256 rew) = _user(rpt);
        if (rew > 0) {
            _u[msg.sender] = bal;
            _send(address(rewardsToken), msg.sender, rew);
            assembly {
                mstore(0, rew)
                log2(0, 32, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            }
        } else if (rew != (_u[msg.sender] >> 128)) {
            _u[msg.sender] = bal;
        }
        _leave();
    }

    function exit() external {
        _enter();
        uint256 p = _p;
        uint256 rpt;
        (p, rpt) = _accrue(p);
        (uint256 amount, uint256 rew) = _user(rpt);
        require(amount > 0, "Cannot withdraw 0");
        p = (p & ~(M96 << 72)) | ((((p >> 72) & M96) - amount) << 72);
        _p = p;
        _u[msg.sender] = rew << 128;
        _send(address(stakingToken), msg.sender, amount);
        assembly {
            mstore(0, amount)
            log2(0, 32, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
        }
        if (rew > 0) {
            _u[msg.sender] = 0;
            _send(address(rewardsToken), msg.sender, rew);
            assembly {
                mstore(0, rew)
                log2(0, 32, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            }
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 p;
        uint256 rpt;
        (p, rpt) = _accrue(_p);
        if (rpt != rewardPerTokenStored) rewardPerTokenStored = rpt;
        uint256 rate;
        uint256 f = (p >> 32) & M40;
        uint256 dur = rewardsDuration;
        if (block.timestamp >= f) {
            rate = reward / dur;
        } else {
            uint256 remaining = f - block.timestamp;
            uint256 leftover = remaining * ((p >> 168) & M80);
            rate = (reward + leftover) / dur;
        }
        require(rate <= M80, "Provided reward too high");
        p = (p & ~(M80 << 168)) | (rate << 168);
        _p = p;

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");

        uint256 nf = block.timestamp + dur;
        require(block.timestamp <= M32 && nf <= M40, "Timestamp too large");
        p = _p;
        p = (p & ~(M32 | (M40 << 32))) | block.timestamp | (nf << 32);
        _p = p;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _send(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            ((_p >> 32) & M40) == 0 || block.timestamp > ((_p >> 32) & M40),
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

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
