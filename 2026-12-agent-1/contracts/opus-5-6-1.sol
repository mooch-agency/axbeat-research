// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas-optimised: packed storage, see the layout notes on StakingRewards.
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

/**
 * Storage layout
 *
 * _global (one word, the only pool word an action normally touches). Bit 255 is the re-entry lock.
 *   Compact form (bit 254 set):
 *     bit 253       d: rewardPerToken has 60 + 10d bits, totalSupply has 90 - 10d bits. Chosen by the size of
 *                   totalSupply, whose changes of size are rare, whereas rewardPerToken always grows
 *     bits 248-252  low 5 bits of H, where H * 2^16 <= periodFinish and 0 < H - (lastUpdate >> 16) < 32.
 *                   While block.timestamp < H * 2^16 the period is known to be running.
 *     bits 216-247  lastUpdateTime
 *     bits 150-215  copy of rewardRate
 *     bits 0-149    totalSupply then rewardPerTokenStored (low)
 *   Wide form (bit 254 clear), for whatever does not fit, when paused, and when no period is running:
 *     bits 214-253 lastUpdateTime, bits 124-213 totalSupply, bits 0-123 low part of rewardPerTokenStored
 *   Invariant: compact implies not paused, and that the high part of rewardPerTokenStored is zero.
 *
 * _config: bits 0-87 rewardRate, 88-127 periodFinish, 128 paused, 129-255 rewardPerTokenStored >> 124
 *
 * Per user, at slot ~account (keccak-free; cannot meet the small slots of the declared variables):
 *   bits 0-89 balance, 90-179 rewards, 180-254 userRewardPerTokenPaid, 255 spilled
 *   When spilled, slot ~account ^ 2^255 holds (paid >> 75) << 128 | (rewards >> 90).
 *
 * Bounds: rate < 2^88 and time < 2^40, so rewardPerToken and balance * rewardPerToken growth stay below 2^188
 * and accrued rewards below 2^129. No unchecked expression below can overflow.
 */
contract StakingRewards is RewardsDistributionRecipient {
    using SafeERC20 for IERC20;

    /* ========== STATE VARIABLES ========== */

    uint256 private constant LOCK = 1 << 255;
    uint256 private constant COMPACT = 1 << 254;
    uint256 private constant PAUSED = 1 << 128;

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 private _global;
    uint256 private _config;
    uint256 public rewardsDuration = 7 days;
    uint public lastPauseTime;

    /* ========== CONSTRUCTOR ========== */

    constructor(
        address _owner,
        address _rewardsDistribution,
        address _rewardsToken,
        address _stakingToken
    ) Owned(_owner) {
        rewardsToken = IERC20(_rewardsToken);
        stakingToken = IERC20(_stakingToken);
        rewardsDistribution = _rewardsDistribution;
    }

    /* ========== VIEWS ========== */

    function paused() external view returns (bool) {
        return _config & PAUSED != 0;
    }

    function periodFinish() external view returns (uint256) {
        return _load().finish;
    }

    function rewardRate() external view returns (uint256) {
        return _load().rate;
    }

    function lastUpdateTime() external view returns (uint256) {
        return _load().last;
    }

    function rewardPerTokenStored() external view returns (uint256) {
        return _load().rpt;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        (, , uint256 paid) = _user(_accountArg());
        return paid;
    }

    function rewards(address) external view returns (uint256) {
        (, uint256 reward, ) = _user(_accountArg());
        return reward;
    }

    function totalSupply() external view returns (uint256) {
        return _load().supply;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 bal, , ) = _user(account);
        return bal;
    }

    function lastTimeRewardApplicable() external view returns (uint256) {
        return _applicable(_load().finish);
    }

    function rewardPerToken() public view returns (uint256) {
        Pool memory p = _load();
        _accrue(p);
        return p.rpt;
    }

    function earned(address account) external view returns (uint256) {
        (uint256 bal, uint256 reward, uint256 paid) = _user(account);
        return (bal * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return _load().rate * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // Each action first tries a fast path: one read and one write of the pool word and of the user's word.
    // Whatever that path cannot handle, including every refusal, leaves storage untouched and goes to the slow one.
    // Both paths return with the new state stored and the lock set.

    function stake(uint256 amount) external {
        uint256 done;
        uint256 good;
        assembly {
            let g := sload(_global.slot)
            let w := add(40, mul(10, shr(253, g)))
            let elapsed := sub(timestamp(), and(shr(216, g), 0xffffffff))
            let supply := shr(w, shr(106, shl(106, g)))
            let u := sload(not(caller()))
            let m := 0x3ffffffffffffffffffffff
            let bal := and(u, m)
            // Growth of rewardPerToken; dividing by a zero supply yields 0, as required
            let grown := div(mul(mul(elapsed, shr(190, shl(40, g))), 0xde0b6b3a7640000), supply)
            let rpt := add(sub(g, shl(w, shr(w, g))), grown)
            let reward := add(and(shr(90, u), m), div(mul(bal, sub(rpt, shr(180, u))), 0xde0b6b3a7640000))
            let last := and(shr(232, g), 0xffff) // lastUpdateTime >> 16
            if gt(
                and(
                    // period surely running
                    lt(sub(shr(16, timestamp()), last), and(sub(shr(248, g), last), 31)),
                    // compact and not locked
                    eq(shr(254, g), 1)
                ),
                // anything that does not fit, or needs an error message
                or(or(iszero(amount), shr(sub(150, w), or(amount, add(supply, amount)))), or(shr(255, u), or(shr(90, reward), shr(w, rpt))))
            ) {
                sstore(
                    _global.slot,
                    add(
                        // sets the lock, and moves lastUpdateTime and rewardPerTokenStored forward in place
                        add(or(g, shl(255, 1)), shl(216, elapsed)),
                        add(grown, shl(w, amount))
                    )
                )
                sstore(not(caller()), or(shl(180, rpt), or(shl(90, reward), add(bal, amount))))
                done := 1
            }
        }
        if (done == 0) _stakeSlow(amount);
        IERC20 token = stakingToken;
        assembly {
            mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
            mstore(0x20, caller())
            mstore(0x40, address())
            mstore(0x60, amount)
            // The word at 0x00 reads 1 only if the token returned it in full
            done := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
            good := and(done, eq(mload(0x00), 1))
        }
        if (good == 0) _checkToken(token, done);
        assembly {
            log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
            // Reload: the owner or distributor may have changed the word during the token call
            // It still holds the lock, so adding the top bit clears it.
            sstore(_global.slot, add(sload(_global.slot), shl(255, 1)))
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        uint256 done;
        uint256 good;
        assembly {
            let g := sload(_global.slot)
            let w := add(40, mul(10, shr(253, g)))
            let elapsed := sub(timestamp(), and(shr(216, g), 0xffffffff))
            let supply := shr(w, shr(106, shl(106, g)))
            let u := sload(not(caller()))
            let m := 0x3ffffffffffffffffffffff
            let bal := and(u, m)
            // Growth of rewardPerToken; dividing by a zero supply yields 0, as required
            let grown := div(mul(mul(elapsed, shr(190, shl(40, g))), 0xde0b6b3a7640000), supply)
            let rpt := add(sub(g, shl(w, shr(w, g))), grown)
            let reward := add(and(shr(90, u), m), div(mul(bal, sub(rpt, shr(180, u))), 0xde0b6b3a7640000))
            let last := and(shr(232, g), 0xffff) // lastUpdateTime >> 16
            if gt(
                and(
                    // period surely running
                    lt(sub(shr(16, timestamp()), last), and(sub(shr(248, g), last), 31)),
                    // compact and not locked
                    eq(shr(254, g), 1)
                ),
                // anything that does not fit, or needs an error message
                or(or(iszero(amount), gt(amount, bal)), or(shr(255, u), or(shr(90, reward), shr(w, rpt))))
            ) {
                sstore(
                    _global.slot,
                    add(
                        // sets the lock, and moves lastUpdateTime and rewardPerTokenStored forward in place
                        add(or(g, shl(255, 1)), shl(216, elapsed)),
                        sub(grown, shl(w, amount))
                    )
                )
                sstore(not(caller()), or(shl(180, rpt), or(shl(90, reward), sub(bal, amount))))
                done := 1
            }
        }
        if (done == 0) _withdrawSlow(amount);
        IERC20 token = stakingToken;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            // The word at 0x00 reads 1 only if the token returned it in full
            done := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            good := and(done, eq(mload(0x00), 1))
        }
        if (good == 0) _checkToken(token, done);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            // Reload: the owner or distributor may have changed the word during the token call
            // It still holds the lock, so adding the top bit clears it.
            sstore(_global.slot, add(sload(_global.slot), shl(255, 1)))
            stop()
        }
    }

    function getReward() external {
        uint256 done;
        uint256 good;
        uint256 reward;
        assembly {
            let g := sload(_global.slot)
            let w := add(40, mul(10, shr(253, g)))
            let elapsed := sub(timestamp(), and(shr(216, g), 0xffffffff))
            let supply := shr(w, shr(106, shl(106, g)))
            let u := sload(not(caller()))
            let m := 0x3ffffffffffffffffffffff
            let bal := and(u, m)
            // Growth of rewardPerToken; dividing by a zero supply yields 0, as required
            let grown := div(mul(mul(elapsed, shr(190, shl(40, g))), 0xde0b6b3a7640000), supply)
            let rpt := add(sub(g, shl(w, shr(w, g))), grown)
            reward := add(and(shr(90, u), m), div(mul(bal, sub(rpt, shr(180, u))), 0xde0b6b3a7640000))
            let last := and(shr(232, g), 0xffff) // lastUpdateTime >> 16
            if gt(
                and(
                    // period surely running
                    lt(sub(shr(16, timestamp()), last), and(sub(shr(248, g), last), 31)),
                    // compact and not locked
                    eq(shr(254, g), 1)
                ),
                // anything that does not fit, or needs an error message
                or(iszero(reward), or(shr(255, u), or(shr(90, reward), shr(w, rpt))))
            ) {
                sstore(
                    _global.slot,
                    add(
                        // sets the lock, and moves lastUpdateTime and rewardPerTokenStored forward in place
                        add(or(g, shl(255, 1)), shl(216, elapsed)),
                        grown
                    )
                )
                sstore(not(caller()), or(shl(180, rpt), bal))
                done := 1
            }
        }
        if (done == 0) {
            reward = _getRewardSlow();
            if (reward == 0) return;
        }
        IERC20 token = rewardsToken;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, reward)
            // The word at 0x00 reads 1 only if the token returned it in full
            done := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            good := and(done, eq(mload(0x00), 1))
        }
        if (good == 0) _checkToken(token, done);
        assembly {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            // Reload: the owner or distributor may have changed the word during the token call
            // It still holds the lock, so adding the top bit clears it.
            sstore(_global.slot, add(sload(_global.slot), shl(255, 1)))
            stop()
        }
    }

    function exit() external {
        uint256 done;
        uint256 good;
        uint256 amount;
        uint256 reward;
        uint256 rpt;
        assembly {
            let g := sload(_global.slot)
            let w := add(40, mul(10, shr(253, g)))
            let elapsed := sub(timestamp(), and(shr(216, g), 0xffffffff))
            let supply := shr(w, shr(106, shl(106, g)))
            let u := sload(not(caller()))
            let m := 0x3ffffffffffffffffffffff
            amount := and(u, m)
            // Growth of rewardPerToken; dividing by a zero supply yields 0, as required
            let grown := div(mul(mul(elapsed, shr(190, shl(40, g))), 0xde0b6b3a7640000), supply)
            rpt := add(sub(g, shl(w, shr(w, g))), grown)
            reward := add(and(shr(90, u), m), div(mul(amount, sub(rpt, shr(180, u))), 0xde0b6b3a7640000))
            let last := and(shr(232, g), 0xffff) // lastUpdateTime >> 16
            if gt(
                and(
                    // period surely running
                    lt(sub(shr(16, timestamp()), last), and(sub(shr(248, g), last), 31)),
                    // compact and not locked
                    eq(shr(254, g), 1)
                ),
                // anything that does not fit, or needs an error message
                or(iszero(amount), or(shr(255, u), or(shr(90, reward), shr(w, rpt))))
            ) {
                sstore(
                    _global.slot,
                    add(
                        // sets the lock, and moves lastUpdateTime and rewardPerTokenStored forward in place
                        add(or(g, shl(255, 1)), shl(216, elapsed)),
                        sub(grown, shl(w, amount))
                    )
                )
                sstore(not(caller()), or(shl(180, rpt), shl(90, reward)))
                done := 1
            }
        }
        if (done == 0) (amount, reward, rpt) = _exitSlow();
        IERC20 token = stakingToken;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            // The word at 0x00 reads 1 only if the token returned it in full
            done := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            good := and(done, eq(mload(0x00), 1))
        }
        if (good == 0) _checkToken(token, done);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
        }
        if (reward != 0) {
            if (rpt >> 75 != 0) {
                _setUser(msg.sender, 0, 0, rpt);
            } else {
                assembly {
                    sstore(not(caller()), shl(180, rpt))
                }
            }
            token = rewardsToken;
            assembly {
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                // The word at 0x00 reads 1 only if the token returned it in full
                done := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                good := and(done, eq(mload(0x00), 1))
            }
            if (good == 0) _checkToken(token, done);
            assembly {
                log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            }
        }
        assembly {
            // Reload: the owner or distributor may have changed the word during the token call
            // It still holds the lock, so adding the top bit clears it.
            sstore(_global.slot, add(sload(_global.slot), shl(255, 1)))
            stop()
        }
    }

    /* ========== SLOW PATHS ========== */

    function _stakeSlow(uint256 amount) private {
        (Pool memory p, uint256 bal, uint256 reward) = _enter();
        require(!p.paused, "This action cannot be performed while the contract is paused");
        require(amount > 0, "Cannot stake 0");
        unchecked {
            p.supply += amount;
        }
        if ((amount | p.supply) >> 90 != 0) _refuseOversized(amount, p.supply);
        _save(p, bal + amount, reward);
    }

    function _withdrawSlow(uint256 amount) private {
        (Pool memory p, uint256 bal, uint256 reward) = _enter();
        require(amount > 0, "Cannot withdraw 0");
        p.supply -= amount;
        _save(p, bal - amount, reward);
    }

    /// With nothing to pay, there is no token call and the lock is left open.
    function _getRewardSlow() private returns (uint256) {
        (Pool memory p, uint256 bal, uint256 reward) = _enter();
        _save(p, bal, 0);
        if (reward == 0) _global &= ~LOCK;
        return reward;
    }

    function _exitSlow() private returns (uint256, uint256, uint256) {
        (Pool memory p, uint256 bal, uint256 reward) = _enter();
        require(bal > 0, "Cannot withdraw 0");
        p.supply -= bal;
        _save(p, 0, reward);
        return (bal, reward, p.rpt);
    }

    /// Refuses re-entry, then returns the pool and the caller's balance and rewards, brought up to now.
    function _enter() private view returns (Pool memory p, uint256 bal, uint256 reward) {
        require(_global & LOCK == 0, "ReentrancyGuard: reentrant call");
        p = _load();
        _accrue(p);
        uint256 paid;
        (bal, reward, paid) = _user(msg.sender);
        reward += (bal * (p.rpt - paid)) / 1e18;
    }

    function _save(Pool memory p, uint256 bal, uint256 reward) private {
        _store(p);
        _global |= LOCK;
        _setUser(msg.sender, bal, reward, p.rpt);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        Pool memory p = _load();
        _accrue(p);
        uint256 duration = rewardsDuration;
        if (block.timestamp >= p.finish) {
            p.rate = reward / duration;
        } else {
            uint256 remaining = p.finish - block.timestamp;
            uint256 leftover = remaining * p.rate;
            p.rate = (reward + leftover) / duration;
        }
        // Rates and dates beyond the packed range are refused, never truncated
        bool fits = p.rate >> 88 == 0;
        if (fits) _store(p);

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(p.rate <= balance / duration, "Provided reward too high");

        p.last = block.timestamp;
        p.finish = block.timestamp + duration;
        if (!fits || p.finish >> 40 != 0) _overflow();
        _store(p);
        emit RewardAdded(reward);
    }

    // Added to support recovering LP Rewards from other systems to be distributed to holders
    function recoverERC20(address tokenAddress, uint256 tokenAmount) external onlyOwner {
        // If it's SNX we have to query the token symbol to ensure its not a proxy or underlying
        bool isSNX = (keccak256(bytes("SNX")) == keccak256(bytes(ERC20Detailed(tokenAddress).symbol())));
        // Cannot recover the staking token or the rewards token
        require(
            tokenAddress != address(stakingToken) && tokenAddress != address(rewardsToken) && !isSNX,
            "Cannot withdraw the staking or rewards tokens"
        );
        IERC20(tokenAddress).safeTransfer(owner, tokenAmount);
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = _load().finish;
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(_rewardsDuration);
    }

    /**
     * @notice Change the paused state of the contract
     * @dev Only the contract owner may call this.
     */
    function setPaused(bool _paused) external onlyOwner {
        Pool memory p = _load();
        // Ensure we're actually changing the state before we do anything
        if (_paused == p.paused) {
            return;
        }

        // Set our paused state.
        p.paused = _paused;
        _store(p);

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== POOL STATE ========== */

    struct Pool {
        uint256 supply;
        uint256 rpt;
        uint256 last;
        uint256 rate;
        uint256 finish;
        bool paused;
    }

    function _load() private view returns (Pool memory p) {
        uint256 g = _global;
        uint256 c = _config;
        p.rate = c & 0xffffffffffffffffffffff;
        p.finish = (c >> 88) & 0xffffffffff;
        p.paused = c & PAUSED != 0;
        if (g & COMPACT != 0) {
            uint256 w = 60 + 10 * ((g >> 253) & 1);
            p.supply = (g & 0x3fffffffffffffffffffffffffffffffffffff) >> w;
            p.rpt = g & ((1 << w) - 1);
            p.last = (g >> 216) & 0xffffffff;
        } else {
            p.supply = (g >> 124) & 0x3ffffffffffffffffffffff;
            p.rpt = (g & 0xfffffffffffffffffffffffffffffff) | ((c >> 129) << 124);
            p.last = (g >> 214) & 0xffffffffff;
        }
    }

    /// Writes the whole pool state, leaving the re-entry lock as it is.
    function _store(Pool memory p) private {
        uint256 c = p.rate | (p.finish << 88) | (p.paused ? PAUSED : 0) | ((p.rpt >> 124) << 129);
        if (c != _config) _config = c;
        _global = (_global & LOCK) | _pack(_header(p), p.supply, p.rpt);
    }

    function _applicable(uint256 finish) private view returns (uint256) {
        return block.timestamp < finish ? block.timestamp : finish;
    }

    /// Brings rpt and last up to now, as the original updateReward modifier does.
    function _accrue(Pool memory p) private view {
        uint256 applicable = _applicable(p.finish);
        if (p.supply != 0) p.rpt += ((applicable - p.last) * p.rate * 1e18) / p.supply;
        p.last = applicable;
    }

    /// The global word without supply, rpt and d: compact when the header allows it, otherwise wide.
    function _header(Pool memory p) private pure returns (uint256) {
        uint256 from = p.last >> 16;
        uint256 to = p.finish >> 16;
        if (!p.paused && p.rate >> 66 == 0 && p.finish >> 32 == 0 && from < to) {
            if (to > from + 31) to = from + 31;
            return COMPACT | ((to & 31) << 248) | (p.last << 216) | (p.rate << 150);
        }
        return p.last << 214;
    }

    function _pack(uint256 header, uint256 supply, uint256 rpt) private pure returns (uint256) {
        uint256 d = supply >> 80 == 0 ? 1 : 0;
        uint256 w = 60 + 10 * d;
        if (header & COMPACT != 0) {
            if (rpt >> w == 0 && supply >> (150 - w) == 0) return header | (d << 253) | (supply << w) | rpt;
            header = ((header >> 216) & 0xffffffff) << 214;
        }
        return header | (supply << 124) | (rpt & 0xfffffffffffffffffffffffffffffff);
    }

    /* ========== USER STATE ========== */

    /// The first calldata argument, for getters whose parameter is unnamed as in the original ABI.
    /// Solidity has already checked that it is a clean address.
    function _accountArg() private pure returns (address account) {
        assembly {
            account := calldataload(4)
        }
    }

    function _user(address account) private view returns (uint256 bal, uint256 reward, uint256 paid) {
        uint256 u;
        assembly {
            u := sload(not(and(account, 0xffffffffffffffffffffffffffffffffffffffff)))
        }
        bal = u & 0x3ffffffffffffffffffffff;
        reward = (u >> 90) & 0x3ffffffffffffffffffffff;
        paid = u >> 180;
        if (paid > 0x7ffffffffffffffffff) (reward, paid) = _unspill(account, reward, paid);
    }

    function _unspill(address account, uint256 reward, uint256 paid) private view returns (uint256, uint256) {
        uint256 high;
        uint256 slot = ~uint256(uint160(account)) ^ (1 << 255);
        assembly {
            high := sload(slot)
        }
        return (reward | ((high & ((1 << 128) - 1)) << 90), (paid & 0x7ffffffffffffffffff) | ((high >> 128) << 75));
    }

    function _setUser(address account, uint256 bal, uint256 reward, uint256 paid) private {
        uint256 slot = ~uint256(uint160(account));
        uint256 word = ((paid & 0x7ffffffffffffffffff) << 180) | ((reward & 0x3ffffffffffffffffffffff) << 90) | bal;
        uint256 high = ((paid >> 75) << 128) | (reward >> 90);
        if (high != 0) {
            word |= 1 << 255;
            assembly {
                sstore(xor(slot, shl(255, 1)), high)
            }
        }
        assembly {
            sstore(slot, word)
        }
    }

    /* ========== REFUSALS ========== */

    function _overflow() private pure {
        assembly {
            mstore(0x00, 0x4e487b71) // Panic(uint256)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    /// Always reverts. An amount the token itself refuses fails with the usual token error.
    function _refuseOversized(uint256 amount, uint256 newSupply) private {
        if (newSupply >= amount) stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        _overflow();
    }

    /// SafeERC20's checks, for a call that did not plainly return true. Returns if the call is acceptable.
    /// Expects the first returned word at memory 0x00, and keeps memory 0x40 intact.
    function _checkToken(IERC20 token, uint256 ok) private view {
        uint256 size;
        uint256 word;
        uint256 saved;
        assembly {
            size := returndatasize()
            word := mload(0x00)
            saved := mload(0x40)
            mstore(0x40, 0x80)
        }
        require(address(token).code.length > 0, "SafeERC20: call to non-contract");
        require(ok != 0, "SafeERC20: low-level call failed");
        if (size > 0) {
            // Return data is optional
            if (size < 32 || word > 1) revert();
            require(word != 0, "SafeERC20: ERC20 operation did not succeed");
        }
        assembly {
            mstore(0x40, saved)
        }
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
    event PauseChanged(bool isPaused);
}
