// SPDX-License-Identifier: MIT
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
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // g1: rewardPerTokenStored(192) | lastUpdateTime(48) | paused(8)
    uint256 private _g1;
    // g2: periodFinish(48) | rewardRate(104) | totalSupply(104)
    uint256 private _g2;
    // user: balance(128) | rewards(128)
    mapping(address => uint256) private _user;
    mapping(address => uint256) private _paid;

    uint256 private constant M48 = (1 << 48) - 1;
    uint256 private constant M104 = (1 << 104) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M192 = (1 << 192) - 1;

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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g1 = _g1;
        bool p = (g1 >> 240) & 1 == 1;
        if (_paused == p) {
            return;
        }
        _g1 = _paused ? (g1 | (1 << 240)) : (g1 & ~(uint256(1) << 240));
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    modifier nonReentrant() {
        uint256 s;
        assembly { s := tload(0) }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return (_g1 >> 240) & 1 == 1;
    }

    function periodFinish() external view returns (uint256) {
        return _g2 & M48;
    }

    function rewardRate() external view returns (uint256) {
        return (_g2 >> 48) & M104;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_g1 >> 192) & M48;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 & M192;
    }

    function userRewardPerTokenPaid(address a) external view returns (uint256) {
        return _paid[a];
    }

    function rewards(address a) external view returns (uint256) {
        return _user[a] >> 128;
    }

    function totalSupply() external view returns (uint256) {
        return _g2 >> 152;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _user[account] & M128;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _g2 & M48;
        return block.timestamp < f ? block.timestamp : f;
    }

    function rewardPerToken() public view returns (uint256 r) {
        (r, ) = _rpt(_g1, _g2);
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 r, uint256 t) {
        uint256 f = g2 & M48;
        t = block.timestamp < f ? block.timestamp : f;
        r = g1 & M192;
        uint256 supply = g2 >> 152;
        if (supply != 0) {
            r += ((t - ((g1 >> 192) & M48)) * ((g2 >> 48) & M104) * 1e18) / supply;
        }
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _user[account];
        return (u & M128) * (rewardPerToken() - _paid[account]) / 1e18 + (u >> 128);
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_g2 >> 48) & M104) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g1 = _g1;
        require((g1 >> 240) & 1 == 0, "This action cannot be performed while the contract is paused");
        uint256 g2 = _g2;
        (uint256 r, uint256 t) = _rpt(g1, g2);
        uint256 u = _user[msg.sender];
        uint256 rew = (u & M128) * (r - _paid[msg.sender]) / 1e18 + (u >> 128);
        require(amount > 0, "Cannot stake 0");
        uint256 supply = (g2 >> 152) + amount;
        require(supply <= M104, "Overflow");
        uint256 bal = (u & M128) + amount;
        _g1 = (g1 & (uint256(0xff) << 240)) | (t << 192) | _chk192(r);
        _g2 = (g2 & ((1 << 152) - 1)) | (supply << 152);
        require(rew <= M128, "Overflow");
        _user[msg.sender] = (rew << 128) | bal;
        _paid[msg.sender] = r;
        _transferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function _chk192(uint256 r) private pure returns (uint256) {
        require(r <= M192, "Overflow");
        return r;
    }

    function withdraw(uint256 amount) public nonReentrant {
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 r, uint256 t) = _rpt(g1, g2);
        uint256 u = _user[msg.sender];
        uint256 rew = (u & M128) * (r - _paid[msg.sender]) / 1e18 + (u >> 128);
        require(amount > 0, "Cannot withdraw 0");
        uint256 supply = (g2 >> 152) - amount;
        uint256 bal = (u & M128) - amount;
        _g1 = (g1 & (uint256(0xff) << 240)) | (t << 192) | _chk192(r);
        _g2 = (g2 & ((1 << 152) - 1)) | (supply << 152);
        require(rew <= M128, "Overflow");
        _user[msg.sender] = (rew << 128) | bal;
        _paid[msg.sender] = r;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 r, uint256 t) = _rpt(g1, g2);
        uint256 u = _user[msg.sender];
        uint256 rew = (u & M128) * (r - _paid[msg.sender]) / 1e18 + (u >> 128);
        _g1 = (g1 & (uint256(0xff) << 240)) | (t << 192) | _chk192(r);
        _paid[msg.sender] = r;
        if (rew > 0) {
            _user[msg.sender] = u & M128;
            _transfer(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        } else {
            _user[msg.sender] = u & M128;
        }
    }

    function exit() external nonReentrant {
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 r, uint256 t) = _rpt(g1, g2);
        uint256 u = _user[msg.sender];
        uint256 amount = u & M128;
        uint256 rew = amount * (r - _paid[msg.sender]) / 1e18 + (u >> 128);
        require(amount > 0, "Cannot withdraw 0");
        _g1 = (g1 & (uint256(0xff) << 240)) | (t << 192) | _chk192(r);
        _g2 = (g2 & ((1 << 152) - 1)) | (((g2 >> 152) - amount) << 152);
        _user[msg.sender] = 0;
        _paid[msg.sender] = r;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (rew > 0) {
            _transfer(address(rewardsToken), msg.sender, rew);
            emit RewardPaid(msg.sender, rew);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 r, ) = _rpt(g1, g2);
        uint256 finish = g2 & M48;
        uint256 rate = (g2 >> 48) & M104;
        uint256 duration = rewardsDuration;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            rate = (reward + (finish - block.timestamp) * rate) / duration;
        }
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        uint256 newFinish = block.timestamp + duration;
        require(rate <= M104 && newFinish <= M48, "Overflow");
        _g1 = (g1 & (uint256(0xff) << 240)) | (block.timestamp << 192) | _chk192(r);
        _g2 = (g2 & ~(M48 | (M104 << 48))) | newFinish | (rate << 48);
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
        uint256 f = _g2 & M48;
        require(
            f == 0 || block.timestamp > f,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== TOKEN CALLS ========== */

    function _transfer(address token, address to, uint256 value) private {
        uint256 m;
        assembly {
            m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), value)
        }
        _call(token, m, 68);
    }

    function _transferFrom(address token, address from, address to, uint256 value) private {
        uint256 m;
        assembly {
            m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 36), to)
            mstore(add(m, 68), value)
        }
        _call(token, m, 100);
    }

    function _call(address token, uint256 m, uint256 n) private {
        bool ok;
        uint256 size;
        uint256 rs;
        uint256 rv;
        assembly {
            size := extcodesize(token)
            if size {
                ok := call(gas(), token, 0, m, n, 0, 32)
                rs := returndatasize()
                rv := mload(0)
            }
        }
        require(size > 0, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        if (rs > 0) {
            if (rs < 32 || rv > 1) {
                assembly { revert(0, 0) }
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
