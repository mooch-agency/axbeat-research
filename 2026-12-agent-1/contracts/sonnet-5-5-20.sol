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

    // A: rewardPerTokenStored(160) | lastUpdateTime(48) | periodFinish(48)
    uint256 private _a;
    // B: rewardRate(120) | totalSupply(120) | paused(8)
    uint256 private _b;

    // balance(128) | rewards(128)
    mapping(address => uint256) private _u;
    mapping(address => uint256) public userRewardPerTokenPaid;

    uint256 private constant M48 = (1 << 48) - 1;
    uint256 private constant M120 = (1 << 120) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant M160 = (1 << 160) - 1;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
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

    modifier onlyOwner {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 b = _b;
        if (_paused == (b >> 240 != 0)) {
            return;
        }
        _b = _paused ? b | (1 << 240) : b & ~(uint256(0xff) << 240);
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function paused() external view returns (bool) {
        return _b >> 240 != 0;
    }

    modifier nonReentrant() {
        assembly {
            if tload(0) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "ReentrancyGuard: reentrant call")
                revert(0, 0x64)
            }
            tstore(0, 1)
        }
        _;
        assembly { tstore(0, 0) }
    }

    /* ===== views ===== */
    function totalSupply() external view returns (uint256) {
        return (_b >> 120) & M120;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M128;
    }

    function rewards(address account) external view returns (uint256) {
        return _u[account] >> 128;
    }

    function periodFinish() external view returns (uint256) {
        return _a >> 208;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_a >> 160) & M48;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _a & M160;
    }

    function rewardRate() external view returns (uint256) {
        return _b & M120;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 f = _a >> 208;
        return block.timestamp < f ? block.timestamp : f;
    }

    function _rpt(uint256 a, uint256 b, uint256 la) private pure returns (uint256) {
        uint256 supply = (b >> 120) & M120;
        if (supply == 0) return a & M160;
        return (a & M160) + (((la - ((a >> 160) & M48)) * (b & M120) * 1e18) / supply);
    }

    function rewardPerToken() public view returns (uint256) {
        return _rpt(_a, _b, lastTimeRewardApplicable());
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _u[account];
        return (u & M128) * (rewardPerToken() - userRewardPerTokenPaid[account]) / 1e18 + (u >> 128);
    }

    function getRewardForDuration() external view returns (uint256) {
        return (_b & M120) * rewardsDuration;
    }

    /* ===== internals ===== */
    // Updates global state; returns packed slots (A already stored) and rpt.
    function _glob() private returns (uint256 a, uint256 b, uint256 rpt) {
        a = _a;
        b = _b;
        uint256 f = a >> 208;
        uint256 la = block.timestamp < f ? block.timestamp : f;
        rpt = _rpt(a, b, la);
        require(rpt <= M160);
        a = (f << 208) | (la << 160) | rpt;
        _a = a;
    }

    function _user(address who, uint256 rpt) private returns (uint256 u) {
        u = _u[who];
        uint256 r = (u & M128) * (rpt - userRewardPerTokenPaid[who]) / 1e18 + (u >> 128);
        require(r <= M128);
        u = (u & M128) | (r << 128);
        userRewardPerTokenPaid[who] = rpt;
    }

    function _send(IERC20 token, address to, uint256 value) private {
        assembly {
            if iszero(extcodesize(token)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "SafeERC20: call to non-contract")
                revert(0, 0x64)
            }
            let p := mload(0x40)
            mstore(p, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), to)
            mstore(add(p, 0x24), value)
            if iszero(call(gas(), token, 0, p, 0x44, 0, 0)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 32)
                mstore(0x44, "SafeERC20: low-level call failed")
                revert(0, 0x64)
            }
            if returndatasize() {
                if lt(returndatasize(), 32) { revert(0, 0) }
                returndatacopy(0, 0, 32)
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

    function _pull(IERC20 token, address from, uint256 value) private {
        assembly {
            if iszero(extcodesize(token)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "SafeERC20: call to non-contract")
                revert(0, 0x64)
            }
            let p := mload(0x40)
            mstore(p, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(p, 4), from)
            mstore(add(p, 0x24), address())
            mstore(add(p, 0x44), value)
            if iszero(call(gas(), token, 0, p, 0x64, 0, 0)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 32)
                mstore(0x44, "SafeERC20: low-level call failed")
                revert(0, 0x64)
            }
            if returndatasize() {
                if lt(returndatasize(), 32) { revert(0, 0) }
                returndatacopy(0, 0, 32)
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

    /* ===== mutative ===== */
    function stake(uint256 amount) external nonReentrant {
        (uint256 a, uint256 b, uint256 rpt) = _glob();
        require(b >> 240 == 0, "This action cannot be performed while the contract is paused");
        uint256 u = _user(msg.sender, rpt);
        require(amount > 0, "Cannot stake 0");
        uint256 s = ((b >> 120) & M120) + amount;
        require(s <= M120);
        _b = (b & ~(M120 << 120)) | (s << 120);
        a = (u & M128) + amount;
        require(a <= M128);
        _u[msg.sender] = (u & ~M128) | a;
        _pull(stakingToken, msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        (, uint256 b, uint256 rpt) = _glob();
        uint256 u = _user(msg.sender, rpt);
        require(amount > 0, "Cannot withdraw 0");
        uint256 s = ((b >> 120) & M120) - amount;
        _b = (b & ~(M120 << 120)) | (s << 120);
        _u[msg.sender] = (u & ~M128) | ((u & M128) - amount);
        _send(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (, , uint256 rpt) = _glob();
        uint256 u = _user(msg.sender, rpt);
        uint256 reward = u >> 128;
        if (reward > 0) {
            _u[msg.sender] = u & M128;
            _send(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        } else {
            _u[msg.sender] = u;
        }
    }

    function exit() external nonReentrant {
        (, uint256 b, uint256 rpt) = _glob();
        uint256 u = _user(msg.sender, rpt);
        uint256 amount = u & M128;
        require(amount > 0, "Cannot withdraw 0");
        _b = b - (amount << 120);
        u = u & ~M128;
        uint256 reward = u >> 128;
        _u[msg.sender] = reward > 0 ? 0 : u;
        _send(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _send(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    /* ===== restricted ===== */
    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        (uint256 a, uint256 b, ) = _glob();
        uint256 duration = rewardsDuration;
        uint256 rate;
        uint256 f = a >> 208;
        if (block.timestamp >= f) {
            rate = reward / duration;
        } else {
            rate = (reward + (f - block.timestamp) * (b & M120)) / duration;
        }
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= M120);
        uint256 nf = block.timestamp + duration;
        require(nf <= M48);
        _b = (b & ~M120) | rate;
        _a = (nf << 208) | (block.timestamp << 160) | (a & M160);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _send(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            (_a >> 208) == 0 || block.timestamp > (_a >> 208),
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
