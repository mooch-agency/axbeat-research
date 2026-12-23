// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28. Gas-optimised.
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
    uint public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // hot slot 1
    uint40 private _lastUpdateTime;
    uint40 private _periodFinish;
    bool public paused;
    uint160 private _rewardPerTokenStored;
    // hot slot 2
    uint96 private _totalSupply;
    uint160 private _rewardRate;

    struct UserInfo {
        uint96 balance;
        uint160 paid;
    }

    mapping(address => UserInfo) private _users;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant _GUARD_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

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

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        _;
    }

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        if (_paused == paused) {
            return;
        }
        paused = _paused;
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        emit PauseChanged(_paused);
    }

    /* ========== GUARD ========== */

    function _enter() private {
        bool entered;
        assembly {
            entered := tload(_GUARD_SLOT)
        }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(_GUARD_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(_GUARD_SLOT, 0)
        }
    }

    function _panicOverflow() private pure {
        assembly {
            mstore(0, 0x4e487b7100000000000000000000000000000000000000000000000000000000)
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return _periodFinish;
    }

    function rewardRate() external view returns (uint256) {
        return _rewardRate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _lastUpdateTime;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _rewardPerTokenStored;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _users[account].paid;
    }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _users[account].balance;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 ts = _totalSupply;
        if (ts == 0) {
            return _rewardPerTokenStored;
        }
        return _rewardPerTokenStored + (((lastTimeRewardApplicable() - _lastUpdateTime) * _rewardRate * 1e18) / ts);
    }

    function earned(address account) public view returns (uint256) {
        UserInfo memory u = _users[account];
        return (uint256(u.balance) * (rewardPerToken() - u.paid)) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rewardRate) * rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    // Updates global accumulator; returns (rewardPerToken, totalSupply).
    function _updateGlobal() private returns (uint256 rpt, uint256 ts) {
        uint256 lut = _lastUpdateTime;
        uint256 pf = _periodFinish;
        rpt = _rewardPerTokenStored;
        ts = _totalSupply;
        uint256 t = block.timestamp < pf ? block.timestamp : pf;
        if (ts != 0) {
            rpt += ((t - lut) * uint256(_rewardRate) * 1e18) / ts;
            if (rpt > type(uint160).max) _panicOverflow();
        }
        _lastUpdateTime = uint40(t);
        _rewardPerTokenStored = uint160(rpt);
    }

    // Settles the user's rewards; returns their balance.
    function _settle(address account, uint256 rpt) private view returns (uint256 bal, uint256 delta) {
        UserInfo memory u = _users[account];
        bal = u.balance;
        delta = (bal * (rpt - u.paid)) / 1e18;
    }

    function _safeTransfer(IERC20 token, address to, uint256 value) private {
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 0x24), value)
            let ok := call(gas(), token, 0, m, 0x44, 0, 0x20)
            if iszero(ok) {
                mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(add(m, 4), 0x20)
                mstore(add(m, 0x24), 32)
                mstore(add(m, 0x44), "SafeERC20: low-level call failed")
                revert(m, 0x64)
            }
            let rds := returndatasize()
            if iszero(rds) {
                if iszero(extcodesize(token)) {
                    mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(add(m, 4), 0x20)
                    mstore(add(m, 0x24), 31)
                    mstore(add(m, 0x44), "SafeERC20: call to non-contract")
                    revert(m, 0x64)
                }
            }
            if rds {
                if lt(rds, 0x20) { revert(0, 0) }
                let r := mload(0)
                if gt(r, 1) { revert(0, 0) }
                if iszero(r) {
                    mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(add(m, 4), 0x20)
                    mstore(add(m, 0x24), 42)
                    mstore(add(m, 0x44), "SafeERC20: ERC20 operation did n")
                    mstore(add(m, 0x64), "ot succeed")
                    revert(m, 0x84)
                }
            }
        }
    }

    function _safeTransferFrom(IERC20 token, address from, address to, uint256 value) private {
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), from)
            mstore(add(m, 0x24), to)
            mstore(add(m, 0x44), value)
            let ok := call(gas(), token, 0, m, 0x64, 0, 0x20)
            if iszero(ok) {
                mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                mstore(add(m, 4), 0x20)
                mstore(add(m, 0x24), 32)
                mstore(add(m, 0x44), "SafeERC20: low-level call failed")
                revert(m, 0x64)
            }
            let rds := returndatasize()
            if iszero(rds) {
                if iszero(extcodesize(token)) {
                    mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(add(m, 4), 0x20)
                    mstore(add(m, 0x24), 31)
                    mstore(add(m, 0x44), "SafeERC20: call to non-contract")
                    revert(m, 0x64)
                }
            }
            if rds {
                if lt(rds, 0x20) { revert(0, 0) }
                let r := mload(0)
                if gt(r, 1) { revert(0, 0) }
                if iszero(r) {
                    mstore(m, 0x08c379a000000000000000000000000000000000000000000000000000000000)
                    mstore(add(m, 4), 0x20)
                    mstore(add(m, 0x24), 42)
                    mstore(add(m, 0x44), "SafeERC20: ERC20 operation did n")
                    mstore(add(m, 0x64), "ot succeed")
                    revert(m, 0x84)
                }
            }
        }
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require(!paused, "This action cannot be performed while the contract is paused");
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 delta) = _settle(msg.sender, rpt);
        if (delta != 0) rewards[msg.sender] += delta;
        require(amount > 0, "Cannot stake 0");
        ts += amount;
        bal += amount;
        if (ts > type(uint96).max) _panicOverflow();
        _totalSupply = uint96(ts);
        _users[msg.sender] = UserInfo(uint96(bal), uint160(rpt));
        _safeTransferFrom(stakingToken, msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function _withdraw(uint256 amount, uint256 rpt, uint256 ts, uint256 bal) private {
        require(amount > 0, "Cannot withdraw 0");
        ts -= amount;
        bal -= amount;
        _totalSupply = uint96(ts);
        _users[msg.sender] = UserInfo(uint96(bal), uint160(rpt));
        _safeTransfer(stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function _payReward(uint256 delta) private {
        uint256 stored = rewards[msg.sender];
        uint256 reward = stored + delta;
        if (reward > 0) {
            if (stored != 0) rewards[msg.sender] = 0;
            _safeTransfer(rewardsToken, msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function withdraw(uint256 amount) external {
        _enter();
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 delta) = _settle(msg.sender, rpt);
        if (delta != 0) rewards[msg.sender] += delta;
        _withdraw(amount, rpt, ts, bal);
        _leave();
    }

    function getReward() external {
        _enter();
        (uint256 rpt, ) = _updateGlobal();
        (uint256 bal, uint256 delta) = _settle(msg.sender, rpt);
        _users[msg.sender].paid = uint160(rpt);
        bal;
        _payReward(delta);
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 rpt, uint256 ts) = _updateGlobal();
        (uint256 bal, uint256 delta) = _settle(msg.sender, rpt);
        _withdraw(bal, rpt, ts, bal);
        _payReward(delta);
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external onlyRewardsDistribution {
        _updateGlobal();
        uint256 duration = rewardsDuration;
        uint256 pf = _periodFinish;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * _rewardRate;
            rate = (reward + leftover) / duration;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 newFinish = block.timestamp + duration;
        if (rate > type(uint160).max || newFinish > type(uint40).max) _panicOverflow();
        _rewardRate = uint160(rate);
        _lastUpdateTime = uint40(block.timestamp);
        _periodFinish = uint40(newFinish);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _periodFinish;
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
