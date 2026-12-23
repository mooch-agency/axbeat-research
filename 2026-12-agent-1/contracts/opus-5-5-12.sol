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
    /* ========== STATE ========== */

    address public owner;
    address public nominatedOwner;
    address public rewardsDistribution;

    // _g1: totalSupply (96 bits) | rewardPerTokenStored << 96 (160 bits)
    uint256 private _g1;
    // _g2: lastUpdateTime (40) | periodFinish << 40 (40) | rewardRate << 80 (80) | paused << 160 (8) | lastPauseTime << 168 (40)
    uint256 private _g2;
    uint256 public rewardsDuration = 7 days;

    // balance (96 bits) | userRewardPerTokenPaid << 96 (160 bits)
    mapping(address => uint256) private _u;
    mapping(address => uint256) public rewards;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M80 = (1 << 80) - 1;
    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M160 = (1 << 160) - 1;
    uint256 private constant GUARD_SLOT = 0x9b779b17422d0df92223018b32b4d1fa46e071723d6817e2486d003becc55f00;

    /* ========== CONSTRUCTOR ========== */

    constructor(address _owner, address _rewardsDistribution, address _rewardsToken, address _stakingToken) {
        require(_owner != address(0), "Owner address cannot be 0");
        owner = _owner;
        emit OwnerChanged(address(0), _owner);
        require(owner != address(0), "Owner must be set");
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== MODIFIERS ========== */

    modifier nonReentrant() {
        bool entered;
        assembly {
            entered := tload(GUARD_SLOT)
        }
        require(!entered, "ReentrancyGuard: reentrant call");
        assembly {
            tstore(GUARD_SLOT, 1)
        }
        _;
        assembly {
            tstore(GUARD_SLOT, 0)
        }
    }

    modifier onlyOwner() {
        require(msg.sender == owner, "Only the contract owner may perform this action");
        _;
    }

    modifier onlyRewardsDistribution() {
        require(msg.sender == rewardsDistribution, "Caller is not RewardsDistribution contract");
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

    /* ========== PAUSABLE ========== */

    function paused() public view returns (bool) {
        return (_g2 >> 160) & 0xff != 0;
    }

    function lastPauseTime() external view returns (uint) {
        return _g2 >> 168;
    }

    function setPaused(bool _paused) external onlyOwner {
        uint256 g2 = _g2;
        bool p = (g2 >> 160) & 0xff != 0;
        if (_paused == p) {
            return;
        }
        if (_paused) {
            g2 = (g2 & M160) | (1 << 160) | (_u40(block.timestamp) << 168);
        } else {
            g2 = g2 & ~(uint256(0xff) << 160);
        }
        _g2 = g2;
        emit PauseChanged(_paused);
    }

    /* ========== VIEWS ========== */

    function periodFinish() external view returns (uint256) {
        return (_g2 >> 40) & M40;
    }

    function rewardRate() external view returns (uint256) {
        return (_g2 >> 80) & M80;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _g2 & M40;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _g1 >> 96;
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256) {
        return _u[account] >> 96;
    }

    function totalSupply() external view returns (uint256) {
        return _g1 & M96;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _u[account] & M96;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 pf = (_g2 >> 40) & M40;
        return block.timestamp < pf ? block.timestamp : pf;
    }

    function _rpt(uint256 g1, uint256 g2) private view returns (uint256 rpt, uint256 lta) {
        uint256 pf = (g2 >> 40) & M40;
        lta = block.timestamp < pf ? block.timestamp : pf;
        rpt = g1 >> 96;
        uint256 ts = g1 & M96;
        if (ts != 0) {
            rpt = rpt + (((lta - (g2 & M40)) * ((g2 >> 80) & M80) * 1e18) / ts);
        }
    }

    function rewardPerToken() public view returns (uint256 rpt) {
        (rpt, ) = _rpt(_g1, _g2);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 rpt, ) = _rpt(_g1, _g2);
        uint256 u = _u[account];
        return ((u & M96) * (rpt - (u >> 96))) / 1e18 + rewards[account];
    }

    function getRewardForDuration() external view returns (uint256) {
        return ((_g2 >> 80) & M80) * rewardsDuration;
    }

    /* ========== MUTATIVE ========== */

    function stake(uint256 amount) external nonReentrant {
        uint256 g2 = _g2;
        require((g2 >> 160) & 0xff == 0, "This action cannot be performed while the contract is paused");
        uint256 g1 = _g1;
        (uint256 rpt, uint256 lta) = _rpt(g1, g2);
        uint256 u = _u[msg.sender];
        uint256 bal = u & M96;
        uint256 r = rewards[msg.sender];
        uint256 nr = (bal * (rpt - (u >> 96))) / 1e18 + r;
        if (nr != r) rewards[msg.sender] = nr;
        require(amount > 0, "Cannot stake 0");
        uint256 ts = (g1 & M96) + amount;
        bal = bal + amount;
        require(ts <= M96 && rpt <= M160);
        _g1 = ts | (rpt << 96);
        _g2 = (g2 & ~M40) | lta;
        _u[msg.sender] = bal | (rpt << 96);
        _transferFrom(address(stakingToken), amount);
        _log(0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, amount);
    }

    function withdraw(uint256 amount) public nonReentrant {
        uint256 g2 = _g2;
        uint256 g1 = _g1;
        (uint256 rpt, uint256 lta) = _rpt(g1, g2);
        uint256 u = _u[msg.sender];
        uint256 bal = u & M96;
        uint256 r = rewards[msg.sender];
        uint256 nr = (bal * (rpt - (u >> 96))) / 1e18 + r;
        if (nr != r) rewards[msg.sender] = nr;
        require(amount > 0, "Cannot withdraw 0");
        uint256 ts = (g1 & M96) - amount;
        bal = bal - amount;
        require(rpt <= M160);
        _g1 = ts | (rpt << 96);
        _g2 = (g2 & ~M40) | lta;
        _u[msg.sender] = bal | (rpt << 96);
        _transfer(address(stakingToken), msg.sender, amount);
        _log(0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, amount);
    }

    function getReward() public nonReentrant {
        uint256 g2 = _g2;
        uint256 g1 = _g1;
        (uint256 rpt, uint256 lta) = _rpt(g1, g2);
        uint256 u = _u[msg.sender];
        uint256 bal = u & M96;
        uint256 r = rewards[msg.sender];
        uint256 nr = (bal * (rpt - (u >> 96))) / 1e18 + r;
        require(rpt <= M160);
        _g1 = (g1 & M96) | (rpt << 96);
        _g2 = (g2 & ~M40) | lta;
        _u[msg.sender] = bal | (rpt << 96);
        if (nr > 0) {
            if (r != 0) rewards[msg.sender] = 0;
            _transfer(address(rewardsToken), msg.sender, nr);
            _log(0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, nr);
        } else if (r != 0) {
            rewards[msg.sender] = 0;
        }
    }

    function exit() external nonReentrant {
        uint256 g2 = _g2;
        uint256 g1 = _g1;
        (uint256 rpt, uint256 lta) = _rpt(g1, g2);
        uint256 u = _u[msg.sender];
        uint256 amount = u & M96;
        uint256 r = rewards[msg.sender];
        uint256 nr = (amount * (rpt - (u >> 96))) / 1e18 + r;
        require(amount > 0, "Cannot withdraw 0");
        require(rpt <= M160);
        _g1 = ((g1 & M96) - amount) | (rpt << 96);
        _g2 = (g2 & ~M40) | lta;
        _u[msg.sender] = rpt << 96;
        if (r != 0) rewards[msg.sender] = 0;
        _transfer(address(stakingToken), msg.sender, amount);
        _log(0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, amount);
        if (nr > 0) {
            _transfer(address(rewardsToken), msg.sender, nr);
            _log(0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, nr);
        }
    }

    /* ========== RESTRICTED ========== */

    function notifyRewardAmount(uint256 reward) external onlyRewardsDistribution {
        uint256 g2 = _g2;
        uint256 g1 = _g1;
        (uint256 rpt, ) = _rpt(g1, g2);
        require(rpt <= M160);
        _g1 = (g1 & M96) | (rpt << 96);

        uint256 pf = (g2 >> 40) & M40;
        uint256 rate;
        uint256 dur = rewardsDuration;
        if (block.timestamp >= pf) {
            rate = reward / dur;
        } else {
            uint256 remaining = pf - block.timestamp;
            uint256 leftover = remaining * ((g2 >> 80) & M80);
            rate = (reward + leftover) / dur;
        }

        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / dur, "Provided reward too high");
        require(rate <= M80);

        uint256 newPf = _u40(block.timestamp + dur);
        _g2 = (g2 & ~M160) | _u40(block.timestamp) | (newPf << 40) | (rate << 80);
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
        uint256 pf = (_g2 >> 40) & M40;
        require(
            pf == 0 || block.timestamp > pf,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /* ========== INTERNAL ========== */

    function _u40(uint256 x) private pure returns (uint256) {
        require(x <= M40);
        return x;
    }

    function _transfer(address token, address to, uint256 value) private {
        uint256 err;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0xa9059cbb))
            mstore(add(p, 4), to)
            mstore(add(p, 36), value)
            err := _safeCallCheck(token, p, 68)
            function _safeCallCheck(t, ptr, len) -> e {
                let ok := call(gas(), t, 0, ptr, len, 0, 32)
                switch ok
                case 0 {
                    switch extcodesize(t)
                    case 0 { e := 4 }
                    default { e := 1 }
                }
                default {
                    switch returndatasize()
                    case 0 {
                        if iszero(extcodesize(t)) { e := 4 }
                    }
                    default {
                        if lt(returndatasize(), 32) { revert(0, 0) }
                        let w := mload(0)
                        if gt(w, 1) { revert(0, 0) }
                        if iszero(w) { e := 3 }
                    }
                }
            }
        }
        if (err != 0) _fail(err);
    }

    function _log(bytes32 topic, uint256 v) private {
        assembly {
            mstore(0, v)
            log2(0, 32, topic, caller())
        }
    }

    function _transferFrom(address token, uint256 amount) private {
        uint256 err;
        assembly {
            let p := mload(0x40)
            mstore(p, shl(224, 0x23b872dd))
            mstore(add(p, 4), caller())
            mstore(add(p, 36), address())
            mstore(add(p, 68), amount)
            let ok := call(gas(), token, 0, p, 100, 0, 32)
            switch ok
            case 0 {
                switch extcodesize(token)
                case 0 { err := 4 }
                default { err := 1 }
            }
            default {
                switch returndatasize()
                case 0 {
                    if iszero(extcodesize(token)) { err := 4 }
                }
                default {
                    if lt(returndatasize(), 32) { revert(0, 0) }
                    let w := mload(0)
                    if gt(w, 1) { revert(0, 0) }
                    if iszero(w) { err := 3 }
                }
            }
        }
        if (err != 0) _fail(err);
    }

    function _fail(uint256 err) private pure {
        require(err != 4, "SafeERC20: call to non-contract");
        require(err != 1, "SafeERC20: low-level call failed");
        revert("SafeERC20: ERC20 operation did not succeed");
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
