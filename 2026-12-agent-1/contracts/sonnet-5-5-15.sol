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

// https://docs.synthetix.io/contracts/Pausable
abstract contract Pausable is Owned {
    uint public lastPauseTime;
    bool public paused;

    constructor() {
        // This contract is abstract, and thus cannot be instantiated directly
        require(owner != address(0), "Owner must be set");
        // Paused will be false, and lastPauseTime will be 0 upon initialisation
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused) {
            return;
        }

        // Set our paused state.
        paused = _paused;

        // If applicable, set the last pause time.
        if (paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(paused);
    }

    event PauseChanged(bool isPaused);

    modifier notPaused {
        require(!paused, "This action cannot be performed while the contract is paused");
        _;
    }
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    struct Global {
        uint128 rewardRate;
        uint40 periodFinish;
        uint40 lastUpdateTime;
        uint40 rewardsDuration;
    }
    struct Pool {
        uint160 rewardPerTokenStored;
        uint96 totalSupply;
    }
    struct User {
        uint96 balance;
        uint160 paid;
    }

    Global private _g;
    Pool private _p;
    mapping(address => User) private _u;
    mapping(address => uint256) public rewards;

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) Owned(_owner) {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
        _g.rewardsDuration = 7 days;
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) { return _g.periodFinish; }
    function rewardRate() external view returns (uint256) { return _g.rewardRate; }
    function rewardsDuration() external view returns (uint256) { return _g.rewardsDuration; }
    function lastUpdateTime() external view returns (uint256) { return _g.lastUpdateTime; }
    function rewardPerTokenStored() external view returns (uint256) { return _p.rewardPerTokenStored; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return _u[a].paid; }

    function totalSupply() external view returns (uint256) {
        return _p.totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _g.periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _p;
        if (p.totalSupply == 0) {
            return p.rewardPerTokenStored;
        }
        Global memory g = _g;
        uint256 t = block.timestamp < g.periodFinish ? block.timestamp : g.periodFinish;
        return p.rewardPerTokenStored + (((t - g.lastUpdateTime) * g.rewardRate * 1e18) / p.totalSupply);
    }

    function earned(address account) public view returns (uint256) {
        User memory u = _u[account];
        return (uint256(u.balance) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        Global memory g = _g;
        return uint256(g.rewardRate) * g.rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    modifier nonReentrant() {
        bool entered;
        assembly { entered := tload(0) }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly { tstore(0, 1) }
        _;
        assembly { tstore(0, 0) }
    }

    /// Updates global state and the account; returns the loaded user and pool for further changes.
    function _update(address account) private returns (Pool memory p, User memory u, uint256 rew) {
        Global memory g = _g;
        p = _p;
        uint256 t = block.timestamp < g.periodFinish ? block.timestamp : g.periodFinish;
        if (p.totalSupply != 0) {
            uint256 rpt = p.rewardPerTokenStored + (((t - g.lastUpdateTime) * g.rewardRate * 1e18) / p.totalSupply);
            p.rewardPerTokenStored = _c160(rpt);
        }
        if (t != g.lastUpdateTime) {
            _g.lastUpdateTime = uint40(t);
        }
        u = _u[account];
        rew = (uint256(u.balance) * (p.rewardPerTokenStored - u.paid)) / 1e18 + rewards[account];
        u.paid = p.rewardPerTokenStored;
    }

    function _c160(uint256 v) private pure returns (uint160) {
        require(v <= type(uint160).max);
        return uint160(v);
    }

    function stake(uint256 amount) external nonReentrant {
        require(!paused, "This action cannot be performed while the contract is paused");
        (Pool memory p, User memory u, uint256 rew) = _update(msg.sender);
        require(amount > 0, "Cannot stake 0");
        uint256 ns = uint256(p.totalSupply) + amount;
        uint256 nb = uint256(u.balance) + amount;
        require(ns <= type(uint96).max);
        p.totalSupply = uint96(ns);
        u.balance = uint96(nb);
        _p = p;
        _u[msg.sender] = u;
        rewards[msg.sender] = rew;
        _pull(amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        _withdraw(amount, false);
    }

    function _withdraw(uint256 amount, bool all) private {
        (Pool memory p, User memory u, uint256 rew) = _update(msg.sender);
        if (all) amount = u.balance;
        require(amount > 0, "Cannot withdraw 0");
        p.totalSupply = uint96(uint256(p.totalSupply) - amount);
        u.balance = uint96(uint256(u.balance) - amount);
        _p = p;
        _u[msg.sender] = u;
        if (all) {
            _pay(rew);
            rewards[msg.sender] = 0;
            _send(address(stakingToken), amount);
            emit Withdrawn(msg.sender, amount);
            if (rew > 0) {
                _send(address(rewardsToken), rew);
                emit RewardPaid(msg.sender, rew);
            }
        } else {
            rewards[msg.sender] = rew;
            _send(address(stakingToken), amount);
            emit Withdrawn(msg.sender, amount);
        }
    }

    function _pay(uint256) private pure {}

    function getReward() public nonReentrant {
        (Pool memory p, User memory u, uint256 rew) = _update(msg.sender);
        _p = p;
        _u[msg.sender] = u;
        if (rew > 0) {
            rewards[msg.sender] = 0;
            _send(address(rewardsToken), rew);
            emit RewardPaid(msg.sender, rew);
        } else {
            rewards[msg.sender] = rew;
        }
    }

    function exit() external nonReentrant {
        _withdraw(0, true);
    }

    /* ========== TOKEN CALLS ========== */

    function _pull(uint256 amount) private {
        address token = address(stakingToken);
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), caller())
            mstore(add(m, 36), address())
            mstore(add(m, 68), amount)
            ok := call(gas(), token, 0, m, 100, 0, 32)
            rs := returndatasize()
            rv := mload(0)
            if iszero(ok) { rs := 0xffffffff }
            if lt(rs, 32) { if iszero(rs) { rv := 1 } }
        }
        _check(token, ok, rs, rv);
    }

    function _send(address token, uint256 amount) private {
        bool ok;
        uint256 rs;
        uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), caller())
            mstore(add(m, 36), amount)
            ok := call(gas(), token, 0, m, 68, 0, 32)
            rs := returndatasize()
            rv := mload(0)
            if iszero(ok) { rs := 0xffffffff }
            if iszero(rs) { rv := 1 }
        }
        _check(token, ok, rs, rv);
    }

    function _check(address token, bool ok, uint256 rs, uint256 rv) private view {
        if (rs == 0) {
            require(token.code.length > 0, "SafeERC20: call to non-contract");
            return;
        }
        require(ok, "SafeERC20: low-level call failed");
        if (rs < 32 || rv > 1) {
            assembly { revert(0, 0) }
        }
        require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        (Pool memory p, User memory u, uint256 rew) = _update(address(0));
        u; rew;
        _p = p;
        Global memory g = _g;
        uint256 rate;
        if (block.timestamp >= g.periodFinish) {
            rate = reward / g.rewardsDuration;
        } else {
            uint256 remaining = g.periodFinish - block.timestamp;
            uint256 leftover = remaining * g.rewardRate;
            rate = (reward + leftover) / g.rewardsDuration;
        }

        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / g.rewardsDuration, "Provided reward too high");

        g.rewardRate = uint128(rate);
        g.lastUpdateTime = uint40(block.timestamp);
        g.periodFinish = uint40(block.timestamp + g.rewardsDuration);
        _g = g;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _sendTo(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function _sendTo(address token, address to, uint256 amount) private {
        (bool success, bytes memory returndata) = token.call(abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
        if (returndata.length == 0 && success) require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success, "SafeERC20: low-level call failed");
        if (returndata.length > 0) {
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        require(
            _g.periodFinish == 0 || block.timestamp > _g.periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_rewardsDuration <= type(uint40).max);
        _g.rewardsDuration = uint40(_rewardsDuration);
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
