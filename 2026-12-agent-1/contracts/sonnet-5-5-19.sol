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
    // transient-storage guard (slot 0x01)
    modifier nonReentrant() {
        uint256 s;
        assembly { s := tload(1) }
        require(s != _ENTERED, "ReentrancyGuard: reentrant call");
        assembly { tstore(1, 2) }
        _;
        assembly { tstore(1, 0) }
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

// https://docs.synthetix.io/contracts/Pausable
abstract contract Pausable is Owned {
    event PauseChanged(bool isPaused);
}

contract StakingRewards is RewardsDistributionRecipient, ReentrancyGuard, Pausable {
    // S1
    uint160 private _rpt;
    uint40 private _lastUpdateTime;
    uint40 private _periodFinish;
    bool private _paused;
    // S2
    uint96 private _totalSupply;
    IERC20 private _stakingToken;
    // S3
    uint96 private _rewardRate;
    uint64 private _rewardsDuration = 7 days;
    IERC20 private _rewardsToken;
    uint256 private _lastPauseTime;

    // low 96: balance, high 160: paid rpt
    mapping(address => uint256) private _u1;
    mapping(address => uint256) private _rew;

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsTokenA,
        address _stakingTokenA
    ) Owned(_owner) {
        _rewardsToken = IERC20(_rewardsTokenA);
        _stakingToken = IERC20(_stakingTokenA);
        rewardsDistribution = _rewardsDistribution;
    }

    function paused() external view returns (bool) { return _paused; }
    function lastPauseTime() external view returns (uint256) { return _lastPauseTime; }

    function setPaused(bool p) external onlyOwner {
        if (p == _paused) return;
        _paused = p;
        if (p) _lastPauseTime = block.timestamp;
        emit PauseChanged(p);
    }

    function rewardsToken() external view returns (IERC20) { return _rewardsToken; }
    function stakingToken() external view returns (IERC20) { return _stakingToken; }
    function periodFinish() external view returns (uint256) { return _periodFinish; }
    function rewardRate() external view returns (uint256) { return _rewardRate; }
    function rewardsDuration() external view returns (uint256) { return _rewardsDuration; }
    function lastUpdateTime() external view returns (uint256) { return _lastUpdateTime; }
    function rewardPerTokenStored() external view returns (uint256) { return _rpt; }
    function userRewardPerTokenPaid(address a) external view returns (uint256) { return _u1[a] >> 96; }
    function rewards(address a) external view returns (uint256) { return _rew[a]; }

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return uint96(_u1[account]);
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _periodFinish;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = _totalSupply;
        if (supply == 0) {
            return _rpt;
        }
        return _rpt + (((lastTimeRewardApplicable() - _lastUpdateTime) * _rewardRate * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _u1[account];
        return (uint96(u) * (rewardPerToken() - (u >> 96))) / 1e18 + _rew[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return uint256(_rewardRate) * _rewardsDuration;
    }

    /* ========== INTERNAL ========== */

    // updates global state; returns (user slot1 with paid updated, earned rewards total)
    function _update(uint256 supply) private returns (uint256 u, uint256 e) {
        uint256 s1;
        assembly { s1 := sload(_rpt.slot) }
        uint256 rpt = uint160(s1);
        uint256 lut = uint40(s1 >> 160);
        uint256 pf = uint40(s1 >> 200);
        uint256 lat = block.timestamp < pf ? block.timestamp : pf;
        if (supply != 0) {
            uint256 dt = lat - lut;
            if (dt != 0) {
                rpt += (dt * _rewardRate * 1e18) / supply;
                if (rpt > type(uint160).max) revert();
            }
        }
        if (lat != lut || rpt != uint160(s1)) {
            assembly { sstore(_rpt.slot, or(and(s1, not(0xffffffffffffffffffffffffffffffffffffffffffffffffff)), or(rpt, shl(160, lat)))) }
        }
        u = _u1[msg.sender];
        e = (uint96(u) * (rpt - (u >> 96))) / 1e18 + _rew[msg.sender];
        u = uint96(u) | (rpt << 96);
    }

    function _send(IERC20 token, address to, uint256 value) private {
        bool nc; bool ok; uint256 rl; uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), to)
            mstore(add(m, 36), value)
            nc := iszero(extcodesize(token))
            if iszero(nc) {
                ok := call(gas(), token, 0, m, 68, 0, 0)
                rl := returndatasize()
                if gt(rl, 0) { if gt(rl, 31) { returndatacopy(m, 0, 32) rv := mload(m) } }
            }
        }
        require(!nc, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        if (rl > 0) {
            if (rl < 32 || rv > 1) revert();
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _pull(IERC20 token, uint256 value) private {
        bool nc; bool ok; uint256 rl; uint256 rv;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), caller())
            mstore(add(m, 36), address())
            mstore(add(m, 68), value)
            nc := iszero(extcodesize(token))
            if iszero(nc) {
                ok := call(gas(), token, 0, m, 100, 0, 0)
                rl := returndatasize()
                if gt(rl, 0) { if gt(rl, 31) { returndatacopy(m, 0, 32) rv := mload(m) } }
            }
        }
        require(!nc, "SafeERC20: call to non-contract");
        require(ok, "SafeERC20: low-level call failed");
        if (rl > 0) {
            if (rl < 32 || rv > 1) revert();
            require(rv == 1, "SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _setRew(uint256 old, uint256 e) private {
        if (e != old) _rew[msg.sender] = e;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external nonReentrant {
        require(!_paused, "This action cannot be performed while the contract is paused");
        uint256 supply = _totalSupply;
        (uint256 u, uint256 e) = _update(supply);
        require(amount > 0, "Cannot stake 0");
        if (amount > type(uint96).max) revert();
        uint256 ns = supply + amount;
        if (ns > type(uint96).max) revert();
        _totalSupply = uint96(ns);
        uint256 nb = uint96(u) + amount;
        if (nb > type(uint96).max) revert();
        _u1[msg.sender] = (u >> 96 << 96) | nb;
        _setRew(0, e);
        _pull(_stakingToken, amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        uint256 supply = _totalSupply;
        (uint256 u, uint256 e) = _update(supply);
        _withdraw(supply, u, amount);
        _setRew(0, e);
    }

    function _withdraw(uint256 supply, uint256 u, uint256 amount) private {
        require(amount > 0, "Cannot withdraw 0");
        _totalSupply = uint96(supply - amount);
        _u1[msg.sender] = (u >> 96 << 96) | (uint96(u) - amount);
        _send(_stakingToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant {
        (uint256 u, uint256 e) = _update(_totalSupply);
        _u1[msg.sender] = u;
        _reward(e);
    }

    function _reward(uint256 e) private {
        if (e > 0) {
            _rew[msg.sender] = 0;
            _send(_rewardsToken, msg.sender, e);
            emit RewardPaid(msg.sender, e);
        }
    }

    function exit() external nonReentrant {
        uint256 supply = _totalSupply;
        (uint256 u, uint256 e) = _update(supply);
        _withdraw(supply, u, uint96(u));
        _reward(e);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 supply = _totalSupply;
        uint256 pf = _periodFinish;
        if (supply != 0) {
            uint256 lat = block.timestamp < pf ? block.timestamp : pf;
            uint256 r = _rpt + (((lat - _lastUpdateTime) * _rewardRate * 1e18) / supply);
            if (r > type(uint160).max) revert();
            _rpt = uint160(r);
        }
        uint256 dur = _rewardsDuration;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            rate = (reward + (pf - block.timestamp) * _rewardRate) / dur;
        }
        uint256 balance = _rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        if (rate > type(uint96).max) revert();
        _rewardRate = uint96(rate);
        _lastUpdateTime = uint40(block.timestamp);
        _periodFinish = uint40(block.timestamp + dur);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(_stakingToken) && tokenAddress != address(_rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _send(IERC20(tokenAddress), owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _d) external onlyOwner {
        require(
            _periodFinish == 0 || block.timestamp > _periodFinish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        require(_d <= type(uint64).max);
        _rewardsDuration = uint64(_d);
        emit RewardsDurationUpdated(_d);
    }

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
