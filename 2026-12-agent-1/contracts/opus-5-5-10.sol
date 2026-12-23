// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Gas-optimised: packed storage, transient re-entry guard, inlined token calls.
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
    /* ========== STORAGE ========== */
    // slot 0..
    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;
    uint256 public lastPauseTime;
    uint256 public rewardsDuration = 7 days;

    // _g1: [rewardPerTokenStored:160][totalSupply:96]
    uint256 private _g1;
    // _g2: [paused:8 @208][rewardRate:128 @80][periodFinish:40 @40][lastUpdateTime:40 @0]
    uint256 private _g2;
    // user: [userRewardPerTokenPaid:160][balance:96]
    mapping(address => uint256) private _user;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M128 = (1 << 128) - 1;
    uint256 private constant PAUSED_BIT = 1 << 208;
    uint256 private constant GUARD_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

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

    /* ========== INTERNAL HELPERS ========== */

    function _panic() private pure {
        assembly {
            mstore(0, shl(224, 0x4e487b71))
            mstore(4, 0x11)
            revert(0, 0x24)
        }
    }

    function _enter() private {
        uint256 s;
        assembly {
            s := tload(GUARD_SLOT)
        }
        require(s == 0, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(GUARD_SLOT, 1)
        }
    }

    function _leave() private {
        assembly {
            tstore(GUARD_SLOT, 0)
        }
    }

    function _call(address token, uint256 len) private {
        uint256 code;
        assembly {
            let p := mload(0x40)
            let ok := call(gas(), token, 0, p, len, 0, 32)
            switch ok
            case 0 { code := 1 }
            default {
                switch returndatasize()
                case 0 {
                    if iszero(extcodesize(token)) { code := 2 }
                }
                default {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    let v := mload(0)
                    if gt(v, 1) { revert(0, 0) }
                    if iszero(v) { code := 3 }
                }
            }
        }
        if (code != 0) {
            if (code == 1) revert("SafeERC20: low-level call failed");
            if (code == 2) revert("SafeERC20: call to non-contract");
            revert("SafeERC20: ERC20 operation did not succeed");
        }
    }

    function _safeTransfer(address token, address to, uint256 value) private {
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0xa9059cbb))
            mstore(add(p, 4), to)
            mstore(add(p, 36), value)
        }
        _call(token, 68);
    }

    function _safeTransferFrom(address token, address from, address to, uint256 value) private {
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0x23b872dd))
            mstore(add(p, 4), from)
            mstore(add(p, 36), to)
            mstore(add(p, 68), value)
        }
        _call(token, 100);
    }

    /// returns (rewardPerToken, lastTimeRewardApplicable)
    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (g2 >> 40) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = g1 >> 96;
        uint256 ts = g1 & M96;
        if (ts != 0) {
            uint256 dt = lta - (g2 & M40);
            unchecked {
                rpt += (dt * ((g2 >> 80) & M128) * 1e18) / ts;
            }
        }
    }

    /// Updates global state for an account; returns (g1 with new rpt, g2 with new lut, user word, pending delta)
    function _update(address account)
        private
        view
        returns (uint256 g1, uint256 g2, uint256 rpt, uint256 bal, uint256 delta)
    {
        g1 = _g1;
        g2 = _g2;
        uint256 lta;
        (rpt, lta) = _rpt(g1, g2);
        if (rpt >> 160 != 0) _panic();
        g2 = (g2 & ~M40) | lta;
        uint256 u = _user[account];
        bal = u & M96;
        delta = (bal * (rpt - (u >> 96))) / 1e18;
    }

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return _g2 & PAUSED_BIT != 0;
    }

    function periodFinish() external view returns (uint256) {
        return (_g2 >> 40) & M40;
    }

    function rewardRate() external view returns (uint256) {
        return (_g2 >> 80) & M128;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _g2 & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 >> 96;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _user[account] >> 96;
    }

    function totalSupply() external view returns (uint256) {
        return _g1 & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _user[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_g2 >> 40) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_g1, _g2);
    }

    function earned(address account) public view returns (uint256) {
        uint256 u = _user[account];
        return ((u & M96) * (rewardPerToken() - (u >> 96))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_g2 >> 80) & M128) * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    function stake(uint256 amount) external {
        _enter();
        require(_g2 & PAUSED_BIT == 0, "This action cannot be performed while the contract is paused");
        (uint256 g1, uint256 g2, uint256 rpt, uint256 bal, uint256 delta) = _update(msg.sender);
        if (delta != 0) rewards[msg.sender] += delta;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g1 & M96) + amount;
        if (ts > M96) _panic();
        unchecked {
            bal += amount;
        }
        _g1 = (rpt << 96) | ts;
        _g2 = g2;
        _user[msg.sender] = (rpt << 96) | bal;
        _safeTransferFrom(address(stakingToken), msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
        _leave();
    }

    function withdraw(uint256 amount) public {
        _enter();
        (uint256 g1, uint256 g2, uint256 rpt, uint256 bal, uint256 delta) = _update(msg.sender);
        if (delta != 0) rewards[msg.sender] += delta;
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (g1 & M96) - amount;
        bal = bal - amount;
        _g1 = (rpt << 96) | ts;
        _g2 = g2;
        _user[msg.sender] = (rpt << 96) | bal;
        _safeTransfer(address(stakingToken), msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
        _leave();
    }

    function getReward() public {
        _enter();
        (uint256 g1, uint256 g2, uint256 rpt, uint256 bal, uint256 delta) = _update(msg.sender);
        _g1 = (rpt << 96) | (g1 & M96);
        _g2 = g2;
        _user[msg.sender] = (rpt << 96) | bal;
        uint256 stored = rewards[msg.sender];
        uint256 reward = stored + delta;
        if (reward > 0) {
            if (stored != 0) rewards[msg.sender] = 0;
            _safeTransfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    function exit() external {
        _enter();
        (uint256 g1, uint256 g2, uint256 rpt, uint256 bal, uint256 delta) = _update(msg.sender);
        require(bal > 0, "Cannot withdraw 0");
        unchecked {
            _g1 = (rpt << 96) | ((g1 & M96) - bal);
        }
        _g2 = g2;
        _user[msg.sender] = rpt << 96;
        uint256 stored = rewards[msg.sender];
        uint256 reward = stored + delta;
        if (stored != 0) rewards[msg.sender] = 0;
        _safeTransfer(address(stakingToken), msg.sender, bal);
        emit Withdrawn(msg.sender, bal);
        if (reward > 0) {
            _safeTransfer(address(rewardsToken), msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
        _leave();
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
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

    function setRewardsDistribution(address _rewardsDistribution) external onlyOwner {
        rewardsDistribution = _rewardsDistribution;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g2 = _g2;
        if (_paused == (g2 & PAUSED_BIT != 0)) {
            return;
        }
        if (_paused) {
            _g2 = g2 | PAUSED_BIT;
            lastPauseTime = block.timestamp;
        } else {
            _g2 = g2 & ~PAUSED_BIT;
        }
        emit PauseChanged(_paused);
    }

    function notifyRewardAmount(uint256 reward) external {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
        uint256 g1 = _g1;
        uint256 g2 = _g2;
        (uint256 rpt, ) = _rpt(g1, g2);
        if (rpt >> 160 != 0) _panic();
        uint256 duration = rewardsDuration;
        uint256 pf = (g2 >> 40) & M40;
        uint256 rate;
        if (block.timestamp >= pf) {
            rate = reward / duration;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((g2 >> 80) & M128);
            rate = (reward + leftover) / duration;
        }

        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");

        uint256 newPf = block.timestamp + duration;
        if (rate > M128 || newPf > M40) _panic();
        _g1 = (rpt << 96) | (g1 & M96);
        _g2 = (g2 & PAUSED_BIT) | (rate << 80) | (newPf << 40) | block.timestamp;
        emit RewardAdded(reward);
    }

    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        _safeTransfer(tokenAddress, owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 pf = (_g2 >> 40) & M40;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }
}
