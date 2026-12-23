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

// https://docs.synthetix.io/contracts/Owned
contract Owned {
    address public owner;
    address public nominatedOwner;

    constructor(address _owner) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    event OwnerNominated(address newOwner);
    event OwnerChanged(address oldOwner, address newOwner);
}


contract StakingRewards is Owned {
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M64 = (1 << 64) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M160 = (1 << 160) - 1;

    address public rewardsDistribution;
    uint public lastPauseTime;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // rpt [0,160) | lastUpdateTime [160,200) | periodFinish [200,240) | paused [240,248)
    uint256 private _s1;
    // rewardRate [0,96) | totalSupply [96,192) | rewardsDuration [192,256)
    uint256 private _s2;
    // paid [0,160) | balance [160,256)
    mapping(address => uint256) private _u;
    mapping(address => uint256) public rewards;

    uint256 private constant _LOCK = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) Owned(_owner) {
        require(owner != address(0), "Owner must be set");
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
        _s2 = uint256(7 days) << 192;
    }

    /* ========== GUARD ========== */

    modifier nonReentrant() {
        assembly {
            if tload(_LOCK) {
                mstore(0, shl(229, 4594637))
                mstore(4, 32)
                mstore(36, 31)
                mstore(68, "ReentrancyGuard: reentrant call")
                revert(0, 100)
            }
            tstore(_LOCK, 1)
        }
        _;
        assembly {
            tstore(_LOCK, 0)
        }
    }

    /* ========== OWNER-ISH ========== */

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function paused() public view returns (bool) {
        return (_s1 >> 240) & 1 == 1;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 s1 = _s1;
        if (_paused == ((s1 >> 240) & 1 == 1)) {
            return;
        }
        if (_paused) {
            _s1 = s1 | (uint256(1) << 240);
            lastPauseTime = block.timestamp;
        } else {
            _s1 = s1 & ~(uint256(1) << 240);
        }
        emit PauseChanged(_paused);
    }

    event PauseChanged(bool isPaused);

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
        return _s2 & M96;
    }

    function rewardsDuration() external view returns (uint256) {
        return _s2 >> 192;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account] & M160;
    }

    function totalSupply() external view returns (uint256) {
        return (_s2 >> 96) & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] >> 160;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_s1 >> 200) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 s1, uint256 s2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (s1 >> 200) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = s1 & M160;
        uint256 ts = (s2 >> 96) & M96;
        if (ts != 0) {
            rpt = rpt + (((lta - ((s1 >> 160) & M40)) * (s2 & M96) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_s1, _s2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_s1, _s2);
        uint256 u = _u[account];
        return ((u >> 160) * (rpt - (u & M160))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        uint256 s2 = _s2;
        return (s2 & M96) * (s2 >> 192);
    }

    /* ========== INTERNAL ========== */

    // Updates global state; returns new s1 written, s2 and rpt.
    function _updateGlobal() private returns (uint256 s1, uint256 s2, uint256 rpt) {
        s1 = _s1;
        s2 = _s2;
        uint256 lta;
        (rpt, lta) = _rpt(s1, s2);
        if (rpt > M160) _overflow();
        s1 = (s1 & ~((uint256(1) << 200) - 1)) | (lta << 160) | rpt;
        _s1 = s1;
    }

    // Updates user, returns (balance, rewards)
    function _updateUser(address account, uint256 rpt) private returns (uint256 bal, uint256 rew) {
        uint256 u = _u[account];
        bal = u >> 160;
        uint256 old = rewards[account];
        rew = (bal * (rpt - (u & M160))) / 1e18 + old;
        if (rew != old) rewards[account] = rew;
    }

    function _overflow() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 36)
        }
    }

    function _transfer(address token, address to, uint256 value) private {
        _call(token, 0xa9059cbb, to, value, 0, 0x44);
    }

    function _transferFrom(address token, address from, uint256 value) private {
        _call(token, 0x23b872dd, from, uint256(uint160(address(this))), value, 0x64);
    }

    function _call(address token, uint256 sel, address a1, uint256 a2, uint256 a3, uint256 len) private {
        assembly {
            let fmp := mload(0x40)
            mstore(0x00, sel)
            mstore(0x20, a1)
            mstore(0x40, a2)
            mstore(0x60, a3)
            let ok := call(gas(), token, 0, 0x1c, len, 0, 32)
            mstore(0x60, 0)
            mstore(0x40, fmp)
            if iszero(ok) {
                mstore(0, shl(229, 4594637))
                mstore(4, 32)
                mstore(36, 32)
                mstore(68, "SafeERC20: low-level call failed")
                revert(0, 100)
            }
            let rds := returndatasize()
            switch rds
            case 0 {
                if iszero(extcodesize(token)) {
                    mstore(0, shl(229, 4594637))
                    mstore(4, 32)
                    mstore(36, 31)
                    mstore(68, "SafeERC20: call to non-contract")
                    revert(0, 100)
                }
            }
            default {
                let v := mload(0)
                if or(lt(rds, 32), gt(v, 1)) { revert(0, 0) }
                if iszero(v) {
                    mstore(0, shl(229, 4594637))
                    mstore(4, 32)
                    mstore(36, 42)
                    mstore(68, "SafeERC20: ERC20 operation did n")
                    mstore(100, "ot succeed")
                    revert(0, 132)
                }
            }
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        (uint256 s1, uint256 s2, uint256 rpt) = _updateGlobal();
        require((s1 >> 240) & 1 == 0, "This action cannot be performed while the contract is paused");
        (uint256 bal, ) = _updateUser(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 ts = ((s2 >> 96) & M96) + amount;
        if (ts > M96) _overflow();
        _s2 = (s2 & ~(M96 << 96)) | (ts << 96);
        bal = bal + amount; // bal <= ts
        _u[msg.sender] = (bal << 160) | rpt;
        _transferFrom(address(stakingToken), msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    function _withdraw(uint256 amount, uint256 s2, uint256 rpt, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (s2 >> 96) & M96;
        if (amount > ts || amount > bal) _overflow();
        unchecked {
            ts -= amount;
            bal -= amount;
        }
        _s2 = (s2 & ~(M96 << 96)) | (ts << 96);
        _u[msg.sender] = (bal << 160) | rpt;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 reward) private {
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function withdraw(uint256 amount) external nonReentrant {
        (, uint256 s2, uint256 rpt) = _updateGlobal();
        (uint256 bal, ) = _updateUser(msg.sender, rpt);
        _withdraw(amount, s2, rpt, bal);
    }

    function getReward() external nonReentrant {
        (, , uint256 rpt) = _updateGlobal();
        uint256 u = _u[msg.sender];
        uint256 bal = u >> 160;
        uint256 reward = (bal * (rpt - (u & M160))) / 1e18 + rewards[msg.sender];
        _u[msg.sender] = (bal << 160) | rpt;
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _transfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external nonReentrant {
        (, uint256 s2, uint256 rpt) = _updateGlobal();
        uint256 u = _u[msg.sender];
        uint256 bal = u >> 160;
        uint256 reward = (bal * (rpt - (u & M160))) / 1e18 + rewards[msg.sender];
        require(bal > 0, "Cannot withdraw 0");
        uint256 ts = ((s2 >> 96) & M96) - bal;
        _s2 = (s2 & ~(M96 << 96)) | (ts << 96);
        _u[msg.sender] = rpt;
        _transfer(address(stakingToken), msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        _payReward(reward);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external onlyRewardsDistribution {
        (uint256 s1, uint256 s2, ) = _updateGlobal();
        uint256 pf = (s1 >> 200) & M40;
        uint256 dur = s2 >> 192;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * (s2 & M96);
            rate = (reward + leftover) / dur;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        if (rate > M96) _overflow();
        uint256 npf = block.timestamp + dur;
        if (npf > M40) _overflow();

        _s1 = (s1 & ~((uint256(1) << 240) - (uint256(1) << 160))) | (block.timestamp << 160) | (npf << 200);
        _s2 = (s2 & ~M96) | rate;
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
        uint256 pf = (_s1 >> 200) & M40;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        if (_rewardsDuration > M64) _overflow();
        _s2 = (_s2 & ((uint256(1) << 192) - 1)) | (_rewardsDuration << 192);
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
