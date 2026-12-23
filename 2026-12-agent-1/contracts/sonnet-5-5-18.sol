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

// https://docs.synthetix.io/contracts/RewardsDistributionRecipient
abstract contract RewardsDistributionRecipient is Owned {
    address public rewardsDistribution;

    function notifyRewardAmount(uint256 reward) external virtual;

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }
}

contract StakingRewards is RewardsDistributionRecipient {
    struct A { uint96 totalSupply; uint96 rewardRate; uint40 periodFinish; bool paused; }
    struct B { uint192 rpt; uint40 lastUpdate; }
    struct U { uint128 balance; uint128 reward; }

    A private _a;
    B private _b;
    mapping(address => U) private _u;
    mapping(address => uint256) private _paid;
    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken)
        Owned(_owner)
    {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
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

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) { return _a.paused; }
    function periodFinish() external view returns (uint256) { return _a.periodFinish; }
    function rewardRate() external view returns (uint256) { return _a.rewardRate; }
    function lastUpdateTime() external view returns (uint256) { return _b.lastUpdate; }
    function rewardPerTokenStored() external view returns (uint256) { return _b.rpt; }
    function userRewardPerTokenPaid(address account) external view returns (uint256) { return _paid[account]; }
    function rewards(address account) external view returns (uint256) { return _u[account].reward; }
    function totalSupply() external view returns (uint256) { return _a.totalSupply; }
    function balanceOf(address account) external view returns (uint256) { return _u[account].balance; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _a.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        A memory a = _a;
        B memory b = _b;
        return _rpt(a, b);
    }

    function _rpt(A memory a, B memory b) private view returns (uint256) {
        if (a.totalSupply == 0) {
            return b.rpt;
        }
        uint256 last = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
        return b.rpt + (((last - b.lastUpdate) * a.rewardRate * 1e18) / a.totalSupply);
    }

    function earned(address account) public view returns (uint256) {
        A memory a = _a;
        B memory b = _b;
        U memory u = _u[account];
        return (uint256(u.balance) * (_rpt(a, b) - _paid[account])) / 1e18 + u.reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _a.rewardRate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // updates global state (storage written), returns the new rpt
    function _sync(A memory a, B memory b) private returns (uint256 r) {
        r = _rpt(a, b);
        uint256 last = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
        if (r != b.rpt || last != b.lastUpdate) {
            b.rpt = uint192(r);
            require(uint256(b.rpt) == r);
            b.lastUpdate = uint40(last);
            _b = b;
        }
    }

    function stake(uint256 amount) external nonReentrant {
        A memory a = _a;
        require(!a.paused, "This action cannot be performed while the contract is paused");
        B memory b = _b;
        uint256 r = _sync(a, b);
        U memory u = _u[msg.sender];
        uint256 paid = _paid[msg.sender];
        uint256 e = (uint256(u.balance) * (r - paid)) / 1e18 + u.reward;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = a.totalSupply + amount;
        uint256 nb = u.balance + amount;
        require(ts <= type(uint96).max && nb <= type(uint128).max && e <= type(uint128).max);
        a.totalSupply = uint96(ts);
        _a = a;
        u.balance = uint128(nb);
        u.reward = uint128(e);
        _u[msg.sender] = u;
        if (paid != r) _paid[msg.sender] = r;
        _transferFrom(address(stakingToken), msg.sender, amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        A memory a = _a;
        B memory b = _b;
        uint256 r = _sync(a, b);
        U memory u = _u[msg.sender];
        uint256 paid = _paid[msg.sender];
        uint256 e = (uint256(u.balance) * (r - paid)) / 1e18 + u.reward;
        require(amount > 0, "Cannot withdraw 0");
        a.totalSupply = uint96(a.totalSupply - amount);
        u.balance = uint128(u.balance - amount);
        require(e <= type(uint128).max);
        u.reward = uint128(e);
        _a = a;
        _u[msg.sender] = u;
        if (paid != r) _paid[msg.sender] = r;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() external nonReentrant {
        A memory a = _a;
        B memory b = _b;
        uint256 r = _sync(a, b);
        U memory u = _u[msg.sender];
        uint256 paid = _paid[msg.sender];
        uint256 e = (uint256(u.balance) * (r - paid)) / 1e18 + u.reward;
        if (paid != r) _paid[msg.sender] = r;
        if (e > 0) {
            u.reward = 0;
            _u[msg.sender] = u;
            _transfer(address(rewardsToken), msg.sender, e);
            emit RewardPaid(msg.sender, e);
        }
    }

    function exit() external nonReentrant {
        A memory a = _a;
        B memory b = _b;
        uint256 r = _sync(a, b);
        U memory u = _u[msg.sender];
        uint256 paid = _paid[msg.sender];
        uint256 amount = u.balance;
        uint256 e = (amount * (r - paid)) / 1e18 + u.reward;
        require(amount > 0, "Cannot withdraw 0");
        a.totalSupply = uint96(a.totalSupply - amount);
        u.balance = 0;
        u.reward = 0;
        _a = a;
        _u[msg.sender] = u;
        if (paid != r) _paid[msg.sender] = r;
        _transfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (e > 0) {
            _transfer(address(rewardsToken), msg.sender, e);
            emit RewardPaid(msg.sender, e);
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function setPaused(bool _paused) external onlyOwner {
        A memory a = _a;
        if (_paused == a.paused) {
            return;
        }
        a.paused = _paused;
        _a = a;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        A memory a = _a;
        B memory b = _b;
        _sync(a, b);
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= a.periodFinish) {
            rate = reward / duration;
        } else {
            uint256 remaining = a.periodFinish - block.timestamp;
            uint256 leftover = remaining * a.rewardRate;
            rate = (reward + leftover) / duration;
        }
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= type(uint96).max);
        a.rewardRate = uint96(rate);
        a.periodFinish = uint40(block.timestamp + duration);
        require(uint256(a.periodFinish) == block.timestamp + duration);
        _a = a;
        b.lastUpdate = uint40(block.timestamp);
        _b = b;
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
        uint256 pf = _a.periodFinish;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== TOKEN CALLS ========== */

    function _transfer(address token, address to, uint256 value) private {
        _call(token, 0xa9059cbb00000000000000000000000000000000000000000000000000000000, address(0), to, value, 0x44);
    }

    function _transferFrom(address token, address from, uint256 value) private {
        _call(token, 0x23b872dd00000000000000000000000000000000000000000000000000000000, from, address(this), value, 0x64);
    }

    function _call(address token, uint256 sel, address x, address y, uint256 z, uint256 len) private {
        assembly {
            if iszero(extcodesize(token)) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 31)
                mstore(0x44, "SafeERC20: call to non-contract")
                revert(0, 0x64)
            }
            let p := mload(0x40)
            mstore(p, sel)
            switch len
            case 0x44 {
                mstore(add(p, 4), y)
                mstore(add(p, 0x24), z)
            }
            default {
                mstore(add(p, 4), x)
                mstore(add(p, 0x24), y)
                mstore(add(p, 0x44), z)
            }
            let ok := call(gas(), token, 0, p, len, 0, 0x20)
            if iszero(ok) {
                mstore(0, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(4, 0x20)
                mstore(0x24, 32)
                mstore(0x44, "SafeERC20: low-level call failed")
                revert(0, 0x64)
            }
            let rds := returndatasize()
            if rds {
                if lt(rds, 32) { revert(0, 0) }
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

    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
