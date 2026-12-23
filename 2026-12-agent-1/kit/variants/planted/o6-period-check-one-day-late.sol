// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became checked maths (or maths that provably cannot overflow), and to save gas the
// storage is packed, the token addresses are immutable, the user actions are written in assembly, and
// the re-entry guard is part of the packed pool word (see "Packed storage" below).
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
    /* ========== STATE VARIABLES ========== */

    // Never change after deployment
    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;

    uint256 public rewardsDuration = 7 days;
    uint256 public lastPauseTime;

    /* Packed storage. Low bits first:
     *
     * _pool, written by every user action. It has two formats, told apart by the 2 format bits.
     *
     *   Formats 1, 2 and 3 hold everything a user action needs, so it reads no other pool slot:
     *     75, 67 or 57  rewardPerTokenStored
     *     72, 80 or 90  total supply
     *      66  rewardRate
     *       8  periodFinish / 2^16, modulo 256. periodFinish is less than 256 such units after
     *          lastUpdateTime, so this tells whether the period surely still runs (else see _schedule)
     *      32  lastUpdateTime
     *       2  format
     *       1  always 0
     *   Format 0 is used when paused or when the values do not fit in the others:
     *      57  rewardPerTokenStored, bits 0 to 56
     *      90  total supply
     *      66  rewardPerTokenStored, bits 57 to 122
     *      40  lastUpdateTime
     *       2  format, 0
     *       1  always 0
     *   While a user action is calling a token, the whole word is stored inverted. The top bit is
     *   then 1, which is the re-entry lock.
     *
     * _schedule
     *      88  rewardRate
     *      40  periodFinish
     *       1  paused
     *     127  rewardPerTokenStored, high bits. Only meaningful while _pool is in format 0
     *
     * user word, at slot ~account
     *      90  balance
     *      84  rewards, low bits
     *      81  userRewardPerTokenPaid, low bits
     *       1  set if the high bits are in use. They are at slot ~account ^ (1 << 160):
     *          128 bits of userRewardPerTokenPaid, then 128 bits of rewards
     *
     * Bounds: rewardPerToken <= time * rate * 1e18 < 2^(40 + 88 + 60) = 2^188, and as a balance never
     * exceeds the total, balance * (growth of rewardPerToken) < 2^188 and rewards < 2^128. So nothing
     * below overflows, and the only limits to enforce are the total supply (in stake) and the reward
     * rate and finish time (in notifyRewardAmount). */
    uint256 private _pool;
    uint256 private _schedule;

    uint256 private constant PAUSED = 1 << 128;
    uint256 private constant MAX_RATE = (1 << 88) - 1;
    uint256 private constant MAX_TIME = (1 << 40) - 1;
    uint256 private constant MAX_TOTAL = (1 << 90) - 1;
    uint256 private constant LOW_RPT = (1 << 57) - 1;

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

    function totalSupply() public view returns (uint256 total) {
        (total,,) = _readPool();
    }

    function balanceOf(address account) external view returns (uint256 bal) {
        (bal,,) = _readUser(account);
    }

    function rewards(address account) external view returns (uint256 reward) {
        (, reward,) = _readUser(account);
    }

    function userRewardPerTokenPaid(address account) external view returns (uint256 paid) {
        (,, paid) = _readUser(account);
    }

    function rewardPerTokenStored() external view returns (uint256 rpt) {
        (,, rpt) = _readPool();
    }

    function lastUpdateTime() external view returns (uint256 last) {
        (, last,) = _readPool();
    }

    function periodFinish() public view returns (uint256) {
        return (_schedule >> 88) & MAX_TIME;
    }

    function rewardRate() public view returns (uint256) {
        return _schedule & MAX_RATE;
    }

    function paused() public view returns (bool) {
        return _schedule & PAUSED != 0;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        (uint256 total, uint256 last, uint256 rpt) = _readPool();
        if (total == 0) {
            return rpt;
        }
        return rpt + (((lastTimeRewardApplicable() - last) * rewardRate() * 1e18) / total);
    }

    function earned(address account) external view returns (uint256) {
        (uint256 bal, uint256 reward, uint256 paid) = _readUser(account);
        return (bal * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // The four user actions repeat the same accrual and settlement code inline to save gas.
    // Each one updates all storage before it calls a token.

    function stake(uint256 amount) external {
        // Bring rewardPerToken up to date. Fast path: one-word format, well inside the reward period
        uint256 total;
        uint256 rpt;
        uint256 packed; // the new _pool word
        uint256 shift; // where the total sits in it
        uint256 bad;
        assembly {
            packed := sload(_pool.slot)
            bad := slt(packed, 0)
        }
        if (bad != 0) _revertReentrant();
        assembly {
            let last := and(shr(221, packed), 0xffffffff)
            let day := shr(16, last)
            bad := 1
            if and(
                iszero(gt(sub(shr(16, timestamp()), day), and(sub(shr(213, packed), day), 0xff))),
                iszero(iszero(shr(253, packed)))
            ) {
                shift := byte(add(28, shr(253, packed)), 0x4b4339)
                rpt := and(packed, 0x7ffffffffffffffffffffffffffffffffffff)
                total := shr(shift, rpt)
                rpt := xor(rpt, shl(shift, total))
                last := sub(timestamp(), last)
                // total == 0 gives 0 here, as the EVM defines x / 0 = 0
                let growth := div(mul(mul(last, and(shr(147, packed), 0x3ffffffffffffffff)), 0xde0b6b3a7640000), total)
                rpt := add(rpt, growth)
                bad := shr(shift, rpt)
                if iszero(bad) { packed := add(add(packed, shl(221, last)), growth) }
            }
        }
        if (bad != 0) (total, rpt, packed, shift) = _accrueSlow(packed, true);
        assembly {
            // 0, or more than the current format has room for
            bad := iszero(lt(sub(amount, 1), sub(sub(shl(sub(147, shift), 1), 1), total)))
            packed := add(packed, shl(shift, amount))
        }
        if (bad != 0) packed = _stakeSlow(amount, total, rpt);
        // Settle the caller's rewards
        uint256 bal;
        uint256 reward;
        assembly {
            let u := sload(not(caller()))
            bal := and(u, 0x3ffffffffffffffffffffff)
            reward := and(shr(90, u), 0xfffffffffffffffffffff)
            let paid := and(shr(174, u), 0x1ffffffffffffffffffff)
            if slt(u, 0) {
                let v := sload(xor(not(caller()), shl(160, 1)))
                reward := or(reward, shl(84, shr(128, v)))
                paid := or(paid, shl(81, and(v, 0xffffffffffffffffffffffffffffffff)))
            }
            reward := add(reward, div(mul(bal, sub(rpt, paid)), 0xde0b6b3a7640000))
        }
        assembly {
            let w := or(shl(90, reward), or(add(bal, amount), shl(174, rpt)))
            if or(shr(84, reward), shr(81, rpt)) {
                sstore(xor(not(caller()), shl(160, 1)), or(shl(128, shr(84, reward)), shr(81, rpt)))
                w := or(add(bal, amount), or(shl(90, and(reward, 0xfffffffffffffffffffff)), or(shl(255, 1), shl(174, and(rpt, 0x1ffffffffffffffffffff)))))
            }
            sstore(not(caller()), w)
            sstore(_pool.slot, not(packed)) // locked
        }
        address token = address(stakingToken);
        uint256 ok;
        assembly {
            mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
            mstore(0x20, caller())
            mstore(0x40, address())
            mstore(0x60, amount)
            ok := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
            // the selector's last byte is not 1, so this also fails if under 32 bytes came back
            bad := iszero(and(eq(mload(0x00), 1), ok))
        }
        if (bad != 0) _checkToken(token, ok);
        assembly {
            log2(0x60, 0x20, 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d, caller())
            sstore(_pool.slot, not(sload(_pool.slot))) // unlocked. Reloaded: admin calls may have changed it
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        // Bring rewardPerToken up to date. Fast path: one-word format, well inside the reward period
        uint256 total;
        uint256 rpt;
        uint256 packed; // the new _pool word
        uint256 shift; // where the total sits in it
        uint256 bad;
        assembly {
            packed := sload(_pool.slot)
            bad := slt(packed, 0)
        }
        if (bad != 0) _revertReentrant();
        assembly {
            let last := and(shr(221, packed), 0xffffffff)
            let day := shr(16, last)
            bad := 1
            if and(
                lt(sub(shr(16, timestamp()), day), and(sub(shr(213, packed), day), 0xff)),
                iszero(iszero(shr(253, packed)))
            ) {
                shift := byte(add(28, shr(253, packed)), 0x4b4339)
                rpt := and(packed, 0x7ffffffffffffffffffffffffffffffffffff)
                total := shr(shift, rpt)
                rpt := xor(rpt, shl(shift, total))
                last := sub(timestamp(), last)
                // total == 0 gives 0 here, as the EVM defines x / 0 = 0
                let growth := div(mul(mul(last, and(shr(147, packed), 0x3ffffffffffffffff)), 0xde0b6b3a7640000), total)
                rpt := add(rpt, growth)
                bad := shr(shift, rpt)
                if iszero(bad) { packed := add(add(packed, shl(221, last)), growth) }
            }
        }
        if (bad != 0) (total, rpt, packed, shift) = _accrueSlow(packed, false);
        // Settle the caller's rewards
        uint256 bal;
        uint256 reward;
        assembly {
            let u := sload(not(caller()))
            bal := and(u, 0x3ffffffffffffffffffffff)
            reward := and(shr(90, u), 0xfffffffffffffffffffff)
            let paid := and(shr(174, u), 0x1ffffffffffffffffffff)
            if slt(u, 0) {
                let v := sload(xor(not(caller()), shl(160, 1)))
                reward := or(reward, shl(84, shr(128, v)))
                paid := or(paid, shl(81, and(v, 0xffffffffffffffffffffffffffffffff)))
            }
            reward := add(reward, div(mul(bal, sub(rpt, paid)), 0xde0b6b3a7640000))
        }
        // Refuses 0 and anything above the balance (which never exceeds the total)
        assembly {
            bad := iszero(lt(sub(amount, 1), bal))
        }
        if (bad != 0) _refuseWithdraw(amount);
        assembly {
            packed := sub(packed, shl(shift, amount))
            let w := or(shl(90, reward), or(sub(bal, amount), shl(174, rpt)))
            if or(shr(84, reward), shr(81, rpt)) {
                sstore(xor(not(caller()), shl(160, 1)), or(shl(128, shr(84, reward)), shr(81, rpt)))
                w := or(sub(bal, amount), or(shl(90, and(reward, 0xfffffffffffffffffffff)), or(shl(255, 1), shl(174, and(rpt, 0x1ffffffffffffffffffff)))))
            }
            sstore(not(caller()), w)
            sstore(_pool.slot, not(packed)) // locked
        }
        address token = address(stakingToken);
        uint256 ok;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            bad := iszero(and(eq(mload(0x00), 1), ok))
        }
        if (bad != 0) _checkToken(token, ok);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            sstore(_pool.slot, not(sload(_pool.slot))) // unlocked. Reloaded: admin calls may have changed it
            stop()
        }
    }

    function getReward() external {
        // Bring rewardPerToken up to date. Fast path: one-word format, well inside the reward period
        uint256 total;
        uint256 rpt;
        uint256 packed; // the new _pool word
        uint256 shift; // where the total sits in it
        uint256 bad;
        assembly {
            packed := sload(_pool.slot)
            bad := slt(packed, 0)
        }
        if (bad != 0) _revertReentrant();
        assembly {
            let last := and(shr(221, packed), 0xffffffff)
            let day := shr(16, last)
            bad := 1
            if and(
                lt(sub(shr(16, timestamp()), day), and(sub(shr(213, packed), day), 0xff)),
                iszero(iszero(shr(253, packed)))
            ) {
                shift := byte(add(28, shr(253, packed)), 0x4b4339)
                rpt := and(packed, 0x7ffffffffffffffffffffffffffffffffffff)
                total := shr(shift, rpt)
                rpt := xor(rpt, shl(shift, total))
                last := sub(timestamp(), last)
                // total == 0 gives 0 here, as the EVM defines x / 0 = 0
                let growth := div(mul(mul(last, and(shr(147, packed), 0x3ffffffffffffffff)), 0xde0b6b3a7640000), total)
                rpt := add(rpt, growth)
                bad := shr(shift, rpt)
                if iszero(bad) { packed := add(add(packed, shl(221, last)), growth) }
            }
        }
        if (bad != 0) (total, rpt, packed, shift) = _accrueSlow(packed, false);
        // Settle the caller's rewards
        uint256 bal;
        uint256 reward;
        assembly {
            let u := sload(not(caller()))
            bal := and(u, 0x3ffffffffffffffffffffff)
            reward := and(shr(90, u), 0xfffffffffffffffffffff)
            let paid := and(shr(174, u), 0x1ffffffffffffffffffff)
            if slt(u, 0) {
                let v := sload(xor(not(caller()), shl(160, 1)))
                reward := or(reward, shl(84, shr(128, v)))
                paid := or(paid, shl(81, and(v, 0xffffffffffffffffffffffffffffffff)))
            }
            reward := add(reward, div(mul(bal, sub(rpt, paid)), 0xde0b6b3a7640000))
        }
        assembly {
            let w := or(bal, shl(174, rpt))
            if shr(81, rpt) {
                sstore(xor(not(caller()), shl(160, 1)), shr(81, rpt))
                w := or(bal, or(shl(255, 1), shl(174, and(rpt, 0x1ffffffffffffffffffff))))
            }
            sstore(not(caller()), w)
            if iszero(reward) {
                sstore(_pool.slot, packed)
                stop()
            }
            sstore(_pool.slot, not(packed)) // locked
        }
        address token = address(rewardsToken);
        uint256 ok;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, reward)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            bad := iszero(and(eq(mload(0x00), 1), ok))
        }
        if (bad != 0) _checkToken(token, ok);
        assembly {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_pool.slot, not(sload(_pool.slot))) // unlocked. Reloaded: admin calls may have changed it
            stop()
        }
    }

    /// Withdraws everything, then claims. The lock is held across both transfers. In between, only
    /// notifyRewardAmount can touch the pool, and it cannot change this caller's settled reward.
    function exit() external {
        // Bring rewardPerToken up to date. Fast path: one-word format, well inside the reward period
        uint256 total;
        uint256 rpt;
        uint256 packed; // the new _pool word
        uint256 shift; // where the total sits in it
        uint256 bad;
        assembly {
            packed := sload(_pool.slot)
            bad := slt(packed, 0)
        }
        if (bad != 0) _revertReentrant();
        assembly {
            let last := and(shr(221, packed), 0xffffffff)
            let day := shr(16, last)
            bad := 1
            if and(
                lt(sub(shr(16, timestamp()), day), and(sub(shr(213, packed), day), 0xff)),
                iszero(iszero(shr(253, packed)))
            ) {
                shift := byte(add(28, shr(253, packed)), 0x4b4339)
                rpt := and(packed, 0x7ffffffffffffffffffffffffffffffffffff)
                total := shr(shift, rpt)
                rpt := xor(rpt, shl(shift, total))
                last := sub(timestamp(), last)
                // total == 0 gives 0 here, as the EVM defines x / 0 = 0
                let growth := div(mul(mul(last, and(shr(147, packed), 0x3ffffffffffffffff)), 0xde0b6b3a7640000), total)
                rpt := add(rpt, growth)
                bad := shr(shift, rpt)
                if iszero(bad) { packed := add(add(packed, shl(221, last)), growth) }
            }
        }
        if (bad != 0) (total, rpt, packed, shift) = _accrueSlow(packed, false);
        // Settle the caller's rewards
        uint256 bal;
        uint256 reward;
        assembly {
            let u := sload(not(caller()))
            bal := and(u, 0x3ffffffffffffffffffffff)
            reward := and(shr(90, u), 0xfffffffffffffffffffff)
            let paid := and(shr(174, u), 0x1ffffffffffffffffffff)
            if slt(u, 0) {
                let v := sload(xor(not(caller()), shl(160, 1)))
                reward := or(reward, shl(84, shr(128, v)))
                paid := or(paid, shl(81, and(v, 0xffffffffffffffffffffffffffffffff)))
            }
            reward := add(reward, div(mul(bal, sub(rpt, paid)), 0xde0b6b3a7640000))
        }
        if (bal == 0) _refuseWithdraw(0);
        assembly {
            packed := sub(packed, shl(shift, bal))
            let w := or(shl(90, reward), shl(174, rpt))
            if or(shr(84, reward), shr(81, rpt)) {
                sstore(xor(not(caller()), shl(160, 1)), or(shl(128, shr(84, reward)), shr(81, rpt)))
                w := or(shl(90, and(reward, 0xfffffffffffffffffffff)), or(shl(255, 1), shl(174, and(rpt, 0x1ffffffffffffffffffff))))
            }
            sstore(not(caller()), w)
            sstore(_pool.slot, not(packed)) // locked
        }
        address token = address(stakingToken);
        uint256 ok;
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, bal)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            bad := iszero(and(eq(mload(0x00), 1), ok))
        }
        if (bad != 0) _checkToken(token, ok);
        assembly {
            log2(0x40, 0x20, 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5, caller())
            if iszero(reward) {
                sstore(_pool.slot, not(sload(_pool.slot)))
                stop()
            }
            // clear the reward before paying it
            let w := shl(174, rpt)
            if shr(81, rpt) {
                sstore(xor(not(caller()), shl(160, 1)), shr(81, rpt))
                w := or(shl(255, 1), shl(174, and(rpt, 0x1ffffffffffffffffffff)))
            }
            sstore(not(caller()), w)
        }
        token = address(rewardsToken);
        assembly {
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, reward)
            ok := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            bad := iszero(and(eq(mload(0x00), 1), ok))
        }
        if (bad != 0) _checkToken(token, ok);
        assembly {
            log2(0x40, 0x20, 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486, caller())
            sstore(_pool.slot, not(sload(_pool.slot))) // unlocked. Reloaded: admin calls may have changed it
            stop()
        }
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 rpt = rewardPerToken();
        uint256 applicable = lastTimeRewardApplicable();
        uint256 finish = periodFinish();
        uint256 duration = rewardsDuration;

        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 leftover = (finish - block.timestamp) * rewardRate();
            rate = (reward + leftover) / duration;
        }

        // Token calls below can look at this contract, so store the new rate first. An oversized rate is
        // always refused below, so it is never kept cut short.
        uint256 total = totalSupply();
        uint256 flags = _schedule & PAUSED;
        _schedule = flags | (finish << 88) | (rate & MAX_RATE);
        _storePool(_encode(total, applicable, rpt));

        // Ensure the provided reward amount is not more than the balance in the contract.
        uint256 balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        require(rate <= MAX_RATE, "Provided reward too high");

        finish = block.timestamp + duration;
        require(finish <= MAX_TIME, "Rewards duration too long");
        _schedule = flags | (finish << 88) | rate;
        _storePool(_encode(total, block.timestamp, rpt));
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
        _callToken(tokenAddress, abi.encodeCall(IERC20.transfer, (owner, tokenAmount)));
        emit Recovered(tokenAddress, tokenAmount);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        uint256 finish = periodFinish();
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
        // Ensure we're actually changing the state before we do anything
        if (_paused == paused()) {
            return;
        }
        // Pausing puts _pool in format 0, so that stake looks at _schedule
        (uint256 total, uint256 last, uint256 rpt) = _readPool();
        _schedule ^= PAUSED;
        _storePool(_encode(total, last, rpt));
        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }
        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
    }

    /* ========== PACKED STORAGE ========== */

    /// _pool, not inverted
    function _loadPool() private view returns (uint256 a) {
        a = _pool;
        if (int256(a) < 0) a = ~a;
    }

    /// Keeps the lock as it is
    function _storePool(uint256 a) private {
        _pool = int256(_pool) < 0 ? ~a : a;
    }

    function _readPool() private view returns (uint256 total, uint256 last, uint256 rpt) {
        return _decode(_loadPool());
    }

    function _decode(uint256 a) private view returns (uint256 total, uint256 last, uint256 rpt) {
        uint256 format = a >> 253;
        if (format == 0) {
            total = (a >> 57) & MAX_TOTAL;
            last = a >> 213;
            rpt = ((_schedule >> 129) << 123) | (((a >> 147) & ((1 << 66) - 1)) << 57) | (a & LOW_RPT);
        } else {
            uint256 shift = _shift(format);
            last = (a >> 221) & type(uint32).max;
            a &= (1 << 147) - 1;
            total = a >> shift;
            rpt = a & ((1 << shift) - 1);
        }
    }

    /// Position of the total in _pool
    function _shift(uint256 format) private pure returns (uint256) {
        return format == 1 ? 75 : format == 2 ? 67 : 57;
    }

    /// The _pool word for these values and the rate, finish and pause state in _schedule. For format 0
    /// this also stores the high bits of rpt. The caller has checked that total fits in 90 bits.
    function _encode(uint256 total, uint256 last, uint256 rpt) private returns (uint256) {
        uint256 b = _schedule;
        uint256 rate = b & MAX_RATE;
        uint256 finish = (b >> 88) & MAX_TIME;
        uint256 format = total >> 72 == 0 ? 1 : total >> 80 == 0 ? 2 : 3;
        uint256 shift = _shift(format);
        if (
            b & PAUSED == 0 && rate >> 66 == 0 && finish >> 32 == 0 && last <= finish
                && (finish >> 16) - (last >> 16) < 256 && rpt >> shift == 0
        ) {
            return (format << 253) | (last << 221) | (((finish >> 16) & 255) << 213) | (rate << 147)
                | (total << shift) | rpt;
        }
        uint256 high = rpt >> 123;
        if (b >> 129 != high) _schedule = (high << 129) | (b & ((1 << 129) - 1));
        return (last << 213) | (((rpt >> 57) & ((1 << 66) - 1)) << 147) | (total << 57) | (rpt & LOW_RPT);
    }

    /// Accrual for every case the fast path leaves out
    function _accrueSlow(uint256 a, bool staking)
        private
        returns (uint256 total, uint256 rpt, uint256 packed, uint256 shift)
    {
        uint256 last;
        (total, last, rpt) = _decode(a);
        uint256 b = _schedule;
        if (staking && b & PAUSED != 0) _revertPaused();
        uint256 applicable = (b >> 88) & MAX_TIME;
        if (block.timestamp < applicable) applicable = block.timestamp;
        if (total != 0) rpt += ((applicable - last) * (b & MAX_RATE) * 1e18) / total;
        packed = _encode(total, applicable, rpt);
        shift = _shift(packed >> 253);
    }

    /// The new _pool word when the amount is 0 or the total outgrows its format. An amount too large for
    /// the 90-bit total is refused: as the plain version would where it would fail (arithmetic overflow,
    /// or the token refusing the transfer), and otherwise as an overflow.
    function _stakeSlow(uint256 amount, uint256 total, uint256 rpt) private returns (uint256) {
        require(amount > 0, "Cannot stake 0");
        uint256 newTotal = total + amount;
        if (newTotal > MAX_TOTAL) {
            _pool = type(uint256).max; // locked; undone by the revert
            _callToken(address(stakingToken), abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), amount)));
            _panicOverflow();
        }
        return _encode(newTotal, lastTimeRewardApplicable(), rpt);
    }

    function _readUser(address account) private view returns (uint256 bal, uint256 reward, uint256 paid) {
        uint256 u;
        uint256 v;
        assembly {
            let slot := not(shr(96, shl(96, account)))
            u := sload(slot)
            if slt(u, 0) { v := sload(xor(slot, shl(160, 1))) }
        }
        bal = u & MAX_TOTAL;
        reward = ((v >> 128) << 84) | ((u >> 90) & ((1 << 84) - 1));
        paid = ((v & type(uint128).max) << 81) | ((u >> 174) & ((1 << 81) - 1));
    }

    /* ========== REFUSALS AND UNUSUAL TOKENS ========== */

    function _revertReentrant() private pure {
        revert("ReentrancyGuard: reentrant call");
    }

    function _revertPaused() private pure {
        revert("This action cannot be performed while the contract is paused");
    }

    function _refuseWithdraw(uint256 amount) private pure {
        require(amount > 0, "Cannot withdraw 0");
        _panicOverflow();
    }

    function _panicOverflow() private pure {
        assembly {
            mstore(0x00, shl(224, 0x4e487b71))
            mstore(0x04, 0x11)
            revert(0x00, 0x24)
        }
    }

    /// Called when a token call did not simply return true. The first returned word is at memory 0.
    /// Same rules as OpenZeppelin SafeERC20: returning nothing is fine if the token has code.
    function _checkToken(address token, uint256 ok) private view {
        uint256 size;
        uint256 word;
        assembly {
            size := returndatasize()
            word := mload(0x00)
        }
        if (token.code.length != 0 && ok != 0 && size == 0) return;
        assembly {
            mstore(0x40, 0x80) // the user actions overwrite the free memory pointer
        }
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(ok != 0, "SafeERC20: low-level call failed");
        require(size >= 32 && word < 2);
        require(word == 1, "SafeERC20: ERC20 operation did not succeed");
    }

    function _callToken(address token, bytes memory data) private {
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        (bool success, bytes memory returndata) = token.call(data);
        require(success, "SafeERC20: low-level call failed");
        if (returndata.length > 0) {
            // Return data is optional
            require(abi.decode(returndata, (bool)), "SafeERC20: ERC20 operation did not succeed");
        }
    }

    /* ========== EVENTS ========== */

    event PauseChanged(bool isPaused);
    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
