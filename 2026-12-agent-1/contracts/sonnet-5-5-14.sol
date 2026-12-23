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
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    // _p: bits 0-63 periodFinish, 64-127 lastUpdateTime, 128-223 rewardRate, 224-231 status, 232 paused
    uint256 private _p = uint256(1) << 224;
    // _q: bits 0-159 rewardPerTokenStored, 160-255 totalSupply
    uint256 private _q;

    mapping(address => uint256) public userRewardPerTokenPaid;
    // low 128 bits balance, high 128 bits rewards
    mapping(address => uint256) private _u;

    uint256 private constant M64 = type(uint64).max;
    uint256 private constant M128 = type(uint128).max;
    uint256 private constant M160 = type(uint160).max;

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 p = _p;
        if (_paused == ((p >> 232) & 1 == 1)) {
            return;
        }
        if (_paused) {
            _p = p | (uint256(1) << 232);
            lastPauseTime = block.timestamp;
        } else {
            _p = p & ~(uint256(1) << 232);
        }
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return (_p >> 232) & 1 == 1;
    }

    function periodFinish() external view returns (uint256) {
        return _p & M64;
    }

    function lastUpdateTime() external view returns (uint256) {
        return (_p >> 64) & M64;
    }

    function rewardRate() external view returns (uint256) {
        return (_p >> 128) & type(uint96).max;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _q & M160;
    }

    function rewards(address account) external view returns (uint256) {
        return _u[account] >> 128;
    }

    function totalSupply() external view returns (uint256) {
        return _q >> 160;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M128;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = _p & M64;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (, rpt) = _accrue(_p, _q);
    }

    function _accrue(uint256 p, uint256 q) private view returns (uint256 lta, uint256 rpt) {
        lta = p & M64;
        if (block.timestamp < lta) lta = block.timestamp;
        rpt = q & M160;
        uint256 supply = q >> 160;
        if (supply != 0) {
            rpt += ((lta - ((p >> 64) & M64)) * ((p >> 128) & type(uint96).max) * 1e18) / supply;
            require(rpt <= M160);
        }
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _u[account];
        return ((u & M128) * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + (u >> 128);
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_p >> 128) & type(uint96).max) * rewardsDuration;
    }

    /* ========== MUTATIVE ========== */

    function stake(uint256 amount) external {
        uint256 p = _p;
        require((p >> 224) & 0xff != 2, "ReentrancyGuard: reentrant call");
        require((p >> 232) & 1 == 0, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        uint256 q = _q;
        (uint256 lta, uint256 rpt) = _accrue(p, q);
        uint256 u = _u[msg.sender];
        uint256 bal = u & M128;
        uint256 rew = (bal * (rpt - userRewardPerTokenPaid[msg.sender])) / 1e18 + (u >> 128);
        uint256 supply = (q >> 160) + amount;
        bal += amount;
        require(supply < (1 << 96) && rew <= M128);
        _q = rpt | (supply << 160);
        _u[msg.sender] = bal | (rew << 128);
        userRewardPerTokenPaid[msg.sender] = rpt;
        p = (p & ~((M64 << 64) | (uint256(0xff) << 224))) | (lta << 64);
        _p = p | (uint256(2) << 224);
        _pull(address(stakingToken), msg.sender, amount);
        _p = p | (uint256(1) << 224);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public {
        uint256 p = _p;
        require((p >> 224) & 0xff != 2, "ReentrancyGuard: reentrant call");
        uint256 q = _q;
        (uint256 lta, uint256 rpt) = _accrue(p, q);
        require(amount > 0, "Cannot withdraw 0");
        uint256 u = _u[msg.sender];
        uint256 bal = u & M128;
        uint256 rew = (bal * (rpt - userRewardPerTokenPaid[msg.sender])) / 1e18 + (u >> 128);
        uint256 supply = (q >> 160) - amount;
        bal -= amount;
        require(rew <= M128);
        _q = rpt | (supply << 160);
        _u[msg.sender] = bal | (rew << 128);
        userRewardPerTokenPaid[msg.sender] = rpt;
        p = (p & ~((M64 << 64) | (uint256(0xff) << 224))) | (lta << 64);
        _p = p | (uint256(2) << 224);
        _push(address(stakingToken), msg.sender, amount);
        _p = p | (uint256(1) << 224);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public {
        uint256 p = _p;
        require((p >> 224) & 0xff != 2, "ReentrancyGuard: reentrant call");
        uint256 q = _q;
        (uint256 lta, uint256 rpt) = _accrue(p, q);
        uint256 u = _u[msg.sender];
        uint256 reward = ((u & M128) * (rpt - userRewardPerTokenPaid[msg.sender])) / 1e18 + (u >> 128);
        if (rpt != (q & M160)) _q = rpt | ((q >> 160) << 160);
        userRewardPerTokenPaid[msg.sender] = rpt;
        p = (p & ~((M64 << 64) | (uint256(0xff) << 224))) | (lta << 64);
        if (reward > 0) {
            _u[msg.sender] = u & M128;
            _p = p | (uint256(2) << 224);
            _push(address(rewardsToken), msg.sender, reward);
            _p = p | (uint256(1) << 224);
            emit RewardPaid(msg.sender, reward);
        } else {
            require(reward <= M128);
            _u[msg.sender] = (u & M128) | (reward << 128);
            _p = p | (uint256(1) << 224);
        }
    }

    function exit() external {
        uint256 p = _p;
        require((p >> 224) & 0xff != 2, "ReentrancyGuard: reentrant call");
        uint256 q = _q;
        (uint256 lta, uint256 rpt) = _accrue(p, q);
        uint256 u = _u[msg.sender];
        uint256 amount = u & M128;
        require(amount > 0, "Cannot withdraw 0");
        uint256 reward = (amount * (rpt - userRewardPerTokenPaid[msg.sender])) / 1e18 + (u >> 128);
        _q = rpt | (((q >> 160) - amount) << 160);
        _u[msg.sender] = 0;
        userRewardPerTokenPaid[msg.sender] = rpt;
        p = (p & ~((M64 << 64) | (uint256(0xff) << 224))) | (lta << 64);
        _p = p | (uint256(2) << 224);
        _push(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        if (reward > 0) {
            _push(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _p = p | (uint256(1) << 224);
    }

    /* ========== RESTRICTED ========== */

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 p = _p;
        uint256 q = _q;
        (uint256 lta, uint256 rpt) = _accrue(p, q);
        _q = rpt | ((q >> 160) << 160);
        uint256 pf = p & M64;
        uint256 rate = (p >> 128) & type(uint96).max;
        uint256 duration = rewardsDuration;
        uint256 newRate;
        if (block.timestamp >= pf) {
            newRate = reward / duration;
        } else {
            newRate = (reward + (pf - block.timestamp) * rate) / duration;
        }
        // external call happens with lastUpdateTime already stored, as in the original
        p = (p & ~(M64 << 64)) | (lta << 64);
        _p = p;
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(newRate <= balance / duration, "Provided reward too high");
        require(newRate < (1 << 96));
        uint256 newFinish = block.timestamp + duration;
        require(newFinish <= M64);
        // re-read: state may have been touched during the external call
        p = _p;
        p = (p & ~(M64 | (M64 << 64) | (uint256(type(uint96).max) << 128)));
        _p = p | newFinish | (block.timestamp << 64) | (newRate << 128);
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _push(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = _p & M64;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== TOKEN CALLS ========== */

    function _push(address token, address to, uint256 value) private {
        uint256 r;
        assembly {
            let m := mload(0x40)
            mstore(m, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), and(to, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 36), value)
            switch extcodesize(token)
            case 0 { r := 1 }
            default {
                switch call(gas(), token, 0, m, 68, 0, 0)
                case 0 { r := 2 }
                default {
                    switch returndatasize()
                    case 0 {}
                    default {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(m, 0, 32)
                        let v := mload(m)
                        if gt(v, 1) { revert(0, 0) }
                        if iszero(v) { r := 3 }
                    }
                }
            }
        }
        _check(r);
    }

    function _pull(address token, address from, uint256 value) private {
        uint256 r;
        assembly {
            let m := mload(0x40)
            mstore(m, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(m, 4), and(from, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(m, 36), address())
            mstore(add(m, 68), value)
            switch extcodesize(token)
            case 0 { r := 1 }
            default {
                switch call(gas(), token, 0, m, 100, 0, 0)
                case 0 { r := 2 }
                default {
                    switch returndatasize()
                    case 0 {}
                    default {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        returndatacopy(m, 0, 32)
                        let v := mload(m)
                        if gt(v, 1) { revert(0, 0) }
                        if iszero(v) { r := 3 }
                    }
                }
            }
        }
        _check(r);
    }

    function _check(uint256 r) private pure {
        if (r != 0) {
            if (r == 1) revert("SafeERC20: call to non-contract");
            if (r == 2) revert("SafeERC20: low-level call failed");
            revert("SafeERC20: ERC20 operation did not succeed");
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
