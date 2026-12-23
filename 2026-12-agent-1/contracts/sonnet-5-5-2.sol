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

// OpenZeppelin SafeERC20 (MIT)
library SafeERC20 {
    function safeTransfer(IERC20 token, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transfer.selector, to, value));
    }

    function safeTransferFrom(IERC20 token, address from, address to, uint256 value) internal {
        callOptionalReturn(token, abi.encodeWithSelector(token.transferFrom.selector, from, to, value));
    }

    function callOptionalReturn(IERC20 token, bytes memory data) private {
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");

        (bool success, bytes memory returndata) = address(token).call(data);
        require(success, "SafeERC20: low-level call failed");

        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }
}

// OpenZeppelin ReentrancyGuard (MIT)
abstract contract ReentrancyGuard {
    uint256 private constant _NOT_ENTERED = 1;
    uint256 private constant _ENTERED = 2;
    uint256 private _status;

    constructor() {
        _status = _NOT_ENTERED;
    }

    modifier nonReentrant() {
        require(_status != _ENTERED, "ReentrancyGuard: reentrant call");
        _status = _ENTERED;
        _;
        _status = _NOT_ENTERED;
    }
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

abstract contract Pausable is Owned {
    uint public lastPauseTime;
    function paused() external view virtual returns (bool);
    function setPaused(bool _paused) external virtual;
    event PauseChanged(bool isPaused);
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;
    struct A { address stakingToken; bool paused_; uint40 periodFinish; uint40 lastUpdateTime; }
    struct B { address rewardsToken; uint96 rewardRate; }
    struct C { uint160 rpts; uint96 supply; }
    struct U { uint96 bal; uint160 paid; }

    A private sA;
    B private sB;
    C private sC;
    uint256 public rewardsDuration = 7 days;
    mapping(address => U) private us;
    mapping(address => uint256) public rewards;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) Owned(_owner) {
        sB.rewardsToken = _rewardsToken;
        sA.stakingToken = _stakingToken;
        rewardsDistribution = _rewardsDistribution;
    }

    modifier nonReentrant() {
        bool e;
        assembly { e := tload(0) }
        require(!e, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    function rewardsToken() external view returns (IERC20) { return IERC20(sB.rewardsToken); }
    function stakingToken() external view returns (IERC20) { return IERC20(sA.stakingToken); }
    function periodFinish() external view returns (uint256) { return sA.periodFinish; }
    function rewardRate() external view returns (uint256) { return sB.rewardRate; }
    function lastUpdateTime() external view returns (uint256) { return sA.lastUpdateTime; }
    function rewardPerTokenStored() external view returns (uint256) { return sC.rpts; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return us[a].paid; }
    function totalSupply() external view returns (uint256) { return sC.supply; }
    function balanceOf(address a) external view returns (uint256) { return us[a].bal; }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = sA.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        C memory c = sC;
        if (c.supply == 0) return c.rpts;
        A memory a = sA;
        uint256 lt = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
        return c.rpts + (((lt - a.lastUpdateTime) * sB.rewardRate * 1e18) / c.supply);
    }

    function earned(address account) public view returns (uint256) {
        return (uint256(us[account].bal) * (rewardPerToken() - us[account].paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return sB.rewardRate * rewardsDuration;
    }

    function _upd(A memory a, C memory c, U memory u, address acct) private returns (uint256 r) {
        uint256 rpt = c.rpts;
        uint256 lt = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
        if (c.supply != 0) {
            rpt += ((lt - a.lastUpdateTime) * sB.rewardRate * 1e18) / c.supply;
            require(rpt <= type(uint160).max, "Provided reward too high");
            c.rpts = uint160(rpt);
        }
        a.lastUpdateTime = uint40(lt);
        r = (uint256(u.bal) * (rpt - u.paid)) / 1e18 + rewards[acct];
        u.paid = uint160(rpt);
    }

    function _pull(address token, bytes memory data) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        (bool ok, bytes memory ret) = token.call(data);
        require(ok, "SafeERC20: low-level call failed");
        if (ret.length > 0) require(abi.decode(ret, (bool)), "SafeERC20: ERC20 operation did not succeed");
    }

    function stake(uint256 amount) external nonReentrant {
        A memory a = sA;
        require(!a.paused_, "This action cannot be performed while the contract is paused");
        C memory c = sC;
        U memory u = us[msg.sender];
        rewards[msg.sender] = _upd(a, c, u, msg.sender);
        require(amount > 0, "Cannot stake 0");
        uint256 ns = uint256(c.supply) + amount;
        uint256 nb = uint256(u.bal) + amount;
        require(ns <= type(uint96).max, "Cannot stake 0");
        c.supply = uint96(ns);
        u.bal = uint96(nb);
        sA = a; sC = c; us[msg.sender] = u;
        _pull(a.stakingToken, abi.encodeWithSelector(IERC20.transferFrom.selector, msg.sender, address(this), amount));
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        _withdraw(amount);
    }

    function _withdraw(uint256 amount) private {
        A memory a = sA;
        C memory c = sC;
        U memory u = us[msg.sender];
        rewards[msg.sender] = _upd(a, c, u, msg.sender);
        require(amount > 0, "Cannot withdraw 0");
        c.supply = uint96(uint256(c.supply) - amount);
        u.bal = uint96(uint256(u.bal) - amount);
        sA = a; sC = c; us[msg.sender] = u;
        _pull(a.stakingToken, abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, amount));
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        _getReward(false);
    }

    function _getReward(bool skipUpdate) private {
        A memory a = sA;
        C memory c = sC;
        U memory u = us[msg.sender];
        uint256 reward = _upd(a, c, u, msg.sender);
        sA = a; sC = c; us[msg.sender] = u;
        if (reward > 0) {
            rewards[msg.sender] = 0;
            _pull(sB.rewardsToken, abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, reward));
            emit RewardPaid(msg.sender, reward);
        } else {
            rewards[msg.sender] = reward;
        }
        skipUpdate;
    }

    function exit() external nonReentrant {
        A memory a = sA;
        C memory c = sC;
        U memory u = us[msg.sender];
        uint256 reward = _upd(a, c, u, msg.sender);
        uint256 amount = u.bal;
        require(amount > 0, "Cannot withdraw 0");
        c.supply = uint96(uint256(c.supply) - amount);
        u.bal = 0;
        sA = a; sC = c; us[msg.sender] = u;
        rewards[msg.sender] = 0;
        _pull(a.stakingToken, abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, amount));
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _pull(sB.rewardsToken, abi.encodeWithSelector(IERC20.transfer.selector, msg.sender, reward));
            emit RewardPaid(msg.sender, reward);
        }
    }

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        A memory a = sA;
        C memory c = sC;
        // updateReward(address(0))
        {
            uint256 lt = block.timestamp < a.periodFinish ? block.timestamp : a.periodFinish;
            if (c.supply != 0) {
                uint256 rpt = c.rpts + ((lt - a.lastUpdateTime) * sB.rewardRate * 1e18) / c.supply;
                require(rpt <= type(uint160).max, "Provided reward too high");
                c.rpts = uint160(rpt);
            }
            a.lastUpdateTime = uint40(lt);
        }
        uint256 dur = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= a.periodFinish) {
            rate = reward / dur;
        } else {
            rate = (reward + (a.periodFinish - block.timestamp) * sB.rewardRate) / dur;
        }
        address rt = sB.rewardsToken;
        uint256 balance = IERC20(rt).balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= type(uint96).max, "Provided reward too high");
        sB.rewardRate = uint96(rate);
        a.lastUpdateTime = uint40(block.timestamp);
        uint256 pf = block.timestamp + dur;
        require(pf <= type(uint40).max, "Provided reward too high");
        a.periodFinish = uint40(pf);
        sA = a; sC = c;
        emit RewardAdded(reward);
    }

    function setPaused(bool _paused) external override onlyOwner {
        if (_paused == sA.paused_) return;
        sA.paused_ = _paused;
        if (_paused) lastPauseTime = block.timestamp;
        emit PauseChanged(_paused);
    }

    function paused() external view override returns (bool) { return sA.paused_; }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != sA.stakingToken && tokenAddress != sB.rewardsToken && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            sA.periodFinish == 0 || block.timestamp > sA.periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
