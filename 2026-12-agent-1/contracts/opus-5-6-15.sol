// SPDX-License-Identifier: MIT
// Synthetix StakingRewards (npm synthetix@2.27.2, MIT), moved from Solidity 0.5.16 to 0.8.28.
// Changes: SafeMath became built-in checked maths, and the re-entry guard is OpenZeppelin's current design.
// Gas: state used by every action is bit-packed (see "PACKED STATE" in StakingRewards) and the four user actions are
// written in assembly around it. Behaviour, errors and events are those of the original.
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

// https://docs.synthetix.io/contracts/Pausable (the paused flag itself lives in StakingRewards' packed state)
abstract contract Pausable is Owned {
    uint public lastPauseTime;

    event PauseChanged(bool isPaused);
}

contract StakingRewards is RewardsDistributionRecipient, Pausable {
    using SafeERC20 for IERC20;

    /* ========== PACKED STATE ========== */

    // _hot, rewritten by every action:
    //   bits 166-255 total supply | 134-165 lastUpdateTime | 71-133 see below | 70 compact flag | 69 re-entry lock
    //   | 0-68 rewardPerTokenStored, low bits
    // - compact form, bits 71-133: 106-133 periodFinish - lastUpdateTime | 82-105 reward in whole tokens (1e18)
    //   | 71-81 period in days. These give rewardRate and periodFinish, so user actions needn't load _config.
    //   Used when they give them exactly, rewardPerTokenStored has no more bits and the contract isn't paused.
    // - wide form, bits 71-133: rewardPerTokenStored, middle bits. rewardRate and periodFinish come from _config.
    // _config, always up to date:
    //   bits 144-255 rewardPerTokenStored, high bits | 97-128 periodFinish | 96 paused | 0-95 rewardRate
    // Account word, at slot ~account:
    //   bits 166-255 balance | 78-165 rewards, low bits | 77 spill flag | 0-76 userRewardPerTokenPaid, low bits
    // Account spill word, at slot ~account ^ (1 << 255), only used while the flag is set:
    //   bits 160-255 rewards, high bits | 0-159 userRewardPerTokenPaid, high bits
    // Account slots are all 2^254 or more, so they can't meet the ordinary slots 0, 1, 2...
    //
    // Nothing is ever truncated:
    // - stake refuses a total supply of 2^90 or more, and no balance exceeds the total supply;
    // - notifyRewardAmount refuses rewardRate >= 2^96 and periodFinish >= 2^32. The time rewarded over the contract's
    //   life is then under 2^32 s, so rewardPerTokenStored < 2^(32+96+60) and any account's rewards < 2^(32+96).
    //   An account's balance never exceeds the supply while it accrues, so balance * (reward per token) < 2^188 too.
    //   Those bounds are why the unchecked maths below can't overflow.
    uint256 private _hot;
    uint256 private _config;

    uint256 private constant LOCK = 0x200000000000000000; // 1 << 69
    uint256 private constant COMPACT = 0x400000000000000000; // 1 << 70
    uint256 private constant PAUSED = 0x1000000000000000000000000; // 1 << 96
    uint256 private constant SPILLED = 0x20000000000000000000; // 1 << 77
    uint256 private constant MASK_11 = 0x7ff;
    uint256 private constant MASK_24 = 0xffffff;
    uint256 private constant MASK_28 = 0xfffffff;
    uint256 private constant MASK_32 = 0xffffffff;
    uint256 private constant MASK_63 = 0x7fffffffffffffff;
    uint256 private constant MASK_69 = 0x1fffffffffffffffff;
    uint256 private constant MASK_77 = 0x1fffffffffffffffffff;
    uint256 private constant MASK_88 = 0xffffffffffffffffffffff;
    uint256 private constant MASK_96 = 0xffffffffffffffffffffffff;

    // keccak256 of the event signatures
    uint256 private constant STAKED = 0x9e71bc8eea02a63969f509818f2dafb9254532904319f9dbda79b67bd34a5f3d;
    uint256 private constant WITHDRAWN = 0x7084f5476618d8e60b11ef0d7d3f06914655adb8793e28ff7f018d4c76d505d5;
    uint256 private constant REWARD_PAID = 0xe2403640ba68fed3a2f88b7557551d1993f84b99bb10ff833f0cf8db0c5e0486;

    /* ========== STATE VARIABLES ========== */

    IERC20 public immutable rewardsToken;
    IERC20 public immutable stakingToken;
    uint256 public rewardsDuration = 7 days;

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

    function totalSupply() external view returns (uint256) {
        return _hot >> 166;
    }

    function balanceOf(address account) external view returns (uint256) {
        (uint256 balance, , ) = _account(account);
        return balance;
    }

    function rewards(address) external view returns (uint256) {
        (, uint256 reward, ) = _account(address(uint160(uint256(bytes32(msg.data[4:36])))));
        return reward;
    }

    function userRewardPerTokenPaid(address) external view returns (uint256) {
        (, , uint256 paid) = _account(address(uint160(uint256(bytes32(msg.data[4:36])))));
        return paid;
    }

    function paused() public view returns (bool) {
        return _config & PAUSED != 0;
    }

    function periodFinish() public view returns (uint256) {
        return (_config >> 97) & MASK_32;
    }

    function rewardRate() public view returns (uint256) {
        return _config & MASK_96;
    }

    function lastUpdateTime() public view returns (uint256) {
        return (_hot >> 134) & MASK_32;
    }

    function rewardPerTokenStored() public view returns (uint256) {
        uint256 hot = _hot;
        uint256 stored = hot & MASK_69;
        // The compact form has no higher bits
        if (hot & COMPACT == 0) stored |= (((hot >> 71) & MASK_63) << 69) | ((_config >> 144) << 132);
        return stored;
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        uint256 finish = periodFinish();
        return block.timestamp < finish ? block.timestamp : finish;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = _hot >> 166;
        if (supply == 0) {
            return rewardPerTokenStored();
        }
        return
            rewardPerTokenStored() + (((lastTimeRewardApplicable() - lastUpdateTime()) * rewardRate() * 1e18) / supply);
    }

    function earned(address account) public view returns (uint256) {
        (uint256 balance, uint256 reward, uint256 paid) = _account(account);
        return (balance * (rewardPerToken() - paid)) / 1e18 + reward;
    }

    function getRewardForDuration() external view returns (uint256) {
        return rewardRate() * rewardsDuration;
    }

    /* ========== MUTATIVE FUNCTIONS ========== */

    // The four actions share these steps, repeated in each because an internal call would cost gas:
    // 1. load the two words and bring rewardPerToken and the caller's rewards up to date;
    // 2. one branch for all refusals, sorted out in the original's order by a _refuse function;
    // 3. store the new state with the lock set, call the token, then clear the lock.
    // They end in stop(), so they may overwrite Solidity's reserved memory (_checkTransfer handles the pointer).

    function stake(uint256 amount) external {
        uint256 hot = _hot;
        uint256 next = hot; // _hot with time and rewardPerTokenStored brought up to date
        uint256 perToken = hot & MASK_69;
        uint256 word;
        uint256 reward;
        uint256 rare;
        assembly {
            word := sload(not(caller()))
            // Assume the compact form and an unspilled account; if not, _recompute replaces these results
            let elapsed := sub(timestamp(), and(shr(134, hot), MASK_32))
            let remaining := and(shr(106, hot), MASK_28)
            if gt(elapsed, remaining) { elapsed := remaining }
            // div gives 0 when nothing is staked
            let added := div(
                mul(
                    mul(
                        elapsed,
                        div(
                            mul(and(shr(82, hot), MASK_24), 1000000000000000000),
                            mul(and(shr(71, hot), MASK_11), 86400)
                        )
                    ),
                    1000000000000000000
                ),
                shr(166, hot)
            )
            perToken := add(perToken, added)
            // lastUpdateTime += elapsed, remaining time -= elapsed
            next := add(add(next, added), shl(106, mul(elapsed, MASK_28)))
            reward := add(
                and(shr(78, word), MASK_88),
                div(mul(shr(166, word), sub(perToken, and(word, MASK_77))), 1000000000000000000)
            )
            // spilled account, not compact, or no longer able to be
            rare := or(or(and(word, SPILLED), iszero(and(hot, COMPACT))), shr(69, perToken))
        }
        if (rare != 0) {
            if (hot & COMPACT == 0) _refuseIfPaused(hot); // a paused contract is never in compact form
            (next, perToken, reward) = _recompute(hot, word, next, perToken);
        }
        uint256 supply;
        bool refused;
        assembly {
            supply := add(shr(166, hot), amount)
            // locked, zero or too large
            refused := or(and(hot, LOCK), or(iszero(amount), shr(90, or(amount, supply))))
        }
        if (refused) _refuseStake(hot, amount);
        // low: the account word without its balance.
        uint256 low = (reward << 78) | perToken;
        if (rare | (reward >> 88) != 0) low = _spill(word, reward, perToken);
        address token = address(stakingToken);
        uint256 success;
        assembly {
            sstore(_hot.slot, or(add(next, shl(166, amount)), LOCK))
            sstore(not(caller()), or(shl(166, add(shr(166, word), amount)), low))
            mstore(0x00, 0x23b872dd) // transferFrom(address,address,uint256)
            mstore(0x20, caller())
            mstore(0x40, address())
            mstore(0x60, amount)
            success := call(gas(), token, 0, 0x1c, 0x64, 0x00, 0x20)
            // mload is 1 only if a full word was returned: a shorter answer leaves the selector's last byte
            low := and(success, eq(mload(0x00), 1))
        }
        if (low == 0) _checkTransfer(token, success);
        assembly {
            // reloaded, as the token may have had the owner or rewardsDistribution change it
            sstore(_hot.slot, xor(sload(_hot.slot), LOCK))
            log2(0x60, 0x20, STAKED, caller())
            stop()
        }
    }

    function withdraw(uint256 amount) external {
        uint256 hot = _hot;
        uint256 next = hot; // _hot with time and rewardPerTokenStored brought up to date
        uint256 perToken = hot & MASK_69;
        uint256 word;
        uint256 reward;
        uint256 rare;
        assembly {
            word := sload(not(caller()))
            // Assume the compact form and an unspilled account; if not, _recompute replaces these results
            let elapsed := sub(timestamp(), and(shr(134, hot), MASK_32))
            let remaining := and(shr(106, hot), MASK_28)
            if gt(elapsed, remaining) { elapsed := remaining }
            // div gives 0 when nothing is staked
            let added := div(
                mul(
                    mul(
                        elapsed,
                        div(
                            mul(and(shr(82, hot), MASK_24), 1000000000000000000),
                            mul(and(shr(71, hot), MASK_11), 86400)
                        )
                    ),
                    1000000000000000000
                ),
                shr(166, hot)
            )
            perToken := add(perToken, added)
            // lastUpdateTime += elapsed, remaining time -= elapsed
            next := add(add(next, added), shl(106, mul(elapsed, MASK_28)))
            reward := add(
                and(shr(78, word), MASK_88),
                div(mul(shr(166, word), sub(perToken, and(word, MASK_77))), 1000000000000000000)
            )
            // spilled account, not compact, or no longer able to be
            rare := or(or(and(word, SPILLED), iszero(and(hot, COMPACT))), shr(69, perToken))
        }
        if (rare != 0) (next, perToken, reward) = _recompute(hot, word, next, perToken);
        bool refused;
        assembly {
            // locked, zero or more than the balance
            refused := or(and(hot, LOCK), or(iszero(amount), gt(amount, shr(166, word))))
        }
        if (refused) _refuseWithdraw(hot, amount);
        // low: the account word without its balance.
        uint256 low = (reward << 78) | perToken;
        if (rare | (reward >> 88) != 0) low = _spill(word, reward, perToken);
        address token = address(stakingToken);
        uint256 success;
        assembly {
            sstore(_hot.slot, or(sub(next, shl(166, amount)), LOCK))
            sstore(not(caller()), or(shl(166, sub(shr(166, word), amount)), low))
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            low := and(success, eq(mload(0x00), 1))
        }
        if (low == 0) _checkTransfer(token, success);
        assembly {
            // reloaded, as the token may have had the owner or rewardsDistribution change it
            sstore(_hot.slot, xor(sload(_hot.slot), LOCK))
            log2(0x40, 0x20, WITHDRAWN, caller())
            stop()
        }
    }

    function getReward() external {
        uint256 hot = _hot;
        uint256 next = hot; // _hot with time and rewardPerTokenStored brought up to date
        uint256 perToken = hot & MASK_69;
        uint256 word;
        uint256 reward;
        uint256 rare;
        assembly {
            word := sload(not(caller()))
            // Assume the compact form and an unspilled account; if not, _recompute replaces these results
            let elapsed := sub(timestamp(), and(shr(134, hot), MASK_32))
            let remaining := and(shr(106, hot), MASK_28)
            if gt(elapsed, remaining) { elapsed := remaining }
            // div gives 0 when nothing is staked
            let added := div(
                mul(
                    mul(
                        elapsed,
                        div(
                            mul(and(shr(82, hot), MASK_24), 1000000000000000000),
                            mul(and(shr(71, hot), MASK_11), 86400)
                        )
                    ),
                    1000000000000000000
                ),
                shr(166, hot)
            )
            perToken := add(perToken, added)
            // lastUpdateTime += elapsed, remaining time -= elapsed
            next := add(add(next, added), shl(106, mul(elapsed, MASK_28)))
            reward := add(
                and(shr(78, word), MASK_88),
                div(mul(shr(166, word), sub(perToken, and(word, MASK_77))), 1000000000000000000)
            )
            // spilled account, not compact, or no longer able to be
            rare := or(or(and(word, SPILLED), iszero(and(hot, COMPACT))), shr(69, perToken))
        }
        if (rare != 0) (next, perToken, reward) = _recompute(hot, word, next, perToken);
        if (hot & LOCK != 0) _refuseReentry();
        // low: the account word without its balance.
        uint256 low = perToken;
        if (rare != 0) low = _spill(word, 0, perToken);
        assembly {
            sstore(not(caller()), or(shl(166, shr(166, word)), low))
            if iszero(reward) {
                sstore(_hot.slot, next)
                stop()
            }
        }
        address token = address(rewardsToken);
        uint256 success;
        assembly {
            sstore(_hot.slot, or(next, LOCK))
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, reward)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            low := and(success, eq(mload(0x00), 1))
        }
        if (low == 0) _checkTransfer(token, success);
        assembly {
            // reloaded, as the token may have had the owner or rewardsDistribution change it
            sstore(_hot.slot, xor(sload(_hot.slot), LOCK))
            log2(0x40, 0x20, REWARD_PAID, caller())
            stop()
        }
    }

    // withdraw(whole balance), then getReward(). No time passes between them, so the second half has nothing to accrue
    function exit() external {
        uint256 hot = _hot;
        uint256 next = hot; // _hot with time and rewardPerTokenStored brought up to date
        uint256 perToken = hot & MASK_69;
        uint256 word;
        uint256 reward;
        uint256 rare;
        assembly {
            word := sload(not(caller()))
            // Assume the compact form and an unspilled account; if not, _recompute replaces these results
            let elapsed := sub(timestamp(), and(shr(134, hot), MASK_32))
            let remaining := and(shr(106, hot), MASK_28)
            if gt(elapsed, remaining) { elapsed := remaining }
            // div gives 0 when nothing is staked
            let added := div(
                mul(
                    mul(
                        elapsed,
                        div(
                            mul(and(shr(82, hot), MASK_24), 1000000000000000000),
                            mul(and(shr(71, hot), MASK_11), 86400)
                        )
                    ),
                    1000000000000000000
                ),
                shr(166, hot)
            )
            perToken := add(perToken, added)
            // lastUpdateTime += elapsed, remaining time -= elapsed
            next := add(add(next, added), shl(106, mul(elapsed, MASK_28)))
            reward := add(
                and(shr(78, word), MASK_88),
                div(mul(shr(166, word), sub(perToken, and(word, MASK_77))), 1000000000000000000)
            )
            // spilled account, not compact, or no longer able to be
            rare := or(or(and(word, SPILLED), iszero(and(hot, COMPACT))), shr(69, perToken))
        }
        if (rare != 0) (next, perToken, reward) = _recompute(hot, word, next, perToken);
        uint256 amount = word >> 166;
        bool refused;
        assembly {
            refused := or(and(hot, LOCK), iszero(amount))
        }
        if (refused) _refuseWithdraw(hot, amount);
        // low: the account word without its balance.
        uint256 low = (reward << 78) | perToken;
        if (rare | (reward >> 88) != 0) low = _spill(word, reward, perToken);
        address token = address(stakingToken);
        uint256 success;
        assembly {
            sstore(_hot.slot, or(sub(next, shl(166, amount)), LOCK))
            // the staking token's transfer still sees the reward as owed, as in the original
            sstore(not(caller()), low)
            mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
            mstore(0x20, caller())
            mstore(0x40, amount)
            success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
            low := and(success, eq(mload(0x00), 1))
        }
        if (low == 0) _checkTransfer(token, success);
        assembly {
            log2(0x40, 0x20, WITHDRAWN, caller())
        }
        if (reward != 0) {
            low = perToken;
            if (rare | (reward >> 88) != 0) {
                // the first half may just have spilled the reward
                low = _spill(reward >> 88 != 0 ? SPILLED : word, 0, perToken);
            }
            token = address(rewardsToken);
            assembly {
                sstore(not(caller()), low)
                mstore(0x00, 0xa9059cbb) // transfer(address,uint256)
                mstore(0x20, caller())
                mstore(0x40, reward)
                success := call(gas(), token, 0, 0x1c, 0x44, 0x00, 0x20)
                low := and(success, eq(mload(0x00), 1))
            }
            if (low == 0) _checkTransfer(token, success);
            assembly {
                log2(0x40, 0x20, REWARD_PAID, caller())
            }
        }
        assembly {
            // reloaded, as the token may have had the owner or rewardsDistribution change it
            sstore(_hot.slot, xor(sload(_hot.slot), LOCK))
            stop()
        }
    }

    /* ========== RARE PATHS OF THE ACTIONS ========== */

    function _refuseReentry() private pure {
        revert("ReentrancyGuard: reentrant call");
    }

    function _refuseIfPaused(uint256 hot) private view {
        if (hot & LOCK != 0) _refuseReentry();
        require(!paused(), "This action cannot be performed while the contract is paused");
    }

    function _refuseStake(uint256 hot, uint256 amount) private pure {
        if (hot & LOCK != 0) _refuseReentry();
        require(amount > 0, "Cannot stake 0");
        _overflow(); // total supply too large to store
    }

    function _refuseWithdraw(uint256 hot, uint256 amount) private pure {
        if (hot & LOCK != 0) _refuseReentry();
        require(amount > 0, "Cannot withdraw 0");
        _overflow(); // more than the balance
    }

    // Panic(0x11), as checked maths gives
    function _overflow() private pure {
        assembly {
            mstore(0x00, 0x4e487b71)
            mstore(0x20, 0x11)
            revert(0x1c, 0x24)
        }
    }

    // SafeERC20's checks, for any call that didn't both succeed and return true
    function _checkTransfer(address token, uint256 success) private view {
        uint256 saved;
        uint256 size;
        uint256 returned;
        assembly {
            saved := mload(0x40)
            mstore(0x40, 0x80) // the caller used this word; restore the free memory pointer for the errors
            size := returndatasize()
            returned := mload(0x00)
        }
        require(token.code.length > 0, "SafeERC20: call to non-contract");
        require(success != 0, "SafeERC20: low-level call failed");
        if (size > 0) {
            // Not a bool: abi.decode reverts without data
            if (size < 32 || returned > 1) {
                assembly {
                    revert(0, 0)
                }
            }
            require(returned != 0, "SafeERC20: ERC20 operation did not succeed");
        }
        assembly {
            mstore(0x40, saved)
        }
    }

    function _spillSlot(address account) private pure returns (uint256 slot) {
        assembly {
            slot := xor(not(shr(96, shl(96, account))), shl(255, 1))
        }
    }

    function _loadSpill(address account, uint256 lowReward, uint256 lowPaid) private view returns (uint256, uint256) {
        uint256 slot = _spillSlot(account);
        uint256 high;
        assembly {
            high := sload(slot)
        }
        return (lowReward | ((high >> 160) << 88), lowPaid | (uint256(uint160(high)) << 77));
    }

    // Returns the low part of the caller's account word (all but the balance), and stores the high bits of the reward
    // and paid value if there are any, or were in the word given
    function _spill(uint256 word, uint256 reward, uint256 perToken) private returns (uint256 low) {
        uint256 slot = _spillSlot(msg.sender);
        uint256 high = ((reward >> 88) << 160) | (perToken >> 77);
        if ((word & SPILLED) | high != 0) {
            assembly {
                sstore(slot, high)
            }
        }
        low = ((reward & MASK_88) << 78) | (perToken & MASK_77);
        if (high != 0) low |= SPILLED;
    }

    // The actions' first step when their fast one doesn't apply
    function _recompute(uint256 hot, uint256 word, uint256 next, uint256 perToken)
        private
        returns (uint256, uint256, uint256)
    {
        if (hot & COMPACT == 0 || perToken > MASK_69) (next, perToken) = _advanceWide(hot);
        (uint256 balance, uint256 reward, uint256 paid) = _decode(msg.sender, word);
        return (next, perToken, reward + (balance * (perToken - paid)) / 1e18);
    }

    // Brings _hot up to date when it isn't compact or can't stay so. The new _hot is wide
    function _advanceWide(uint256 hot) private returns (uint256 next, uint256 perToken) {
        uint256 config = _config;
        uint256 time = lastTimeRewardApplicable();
        perToken = rewardPerToken();
        if (config >> 144 != perToken >> 132) {
            _config = ((perToken >> 132) << 144) | (config & ((1 << 144) - 1));
        }
        next = _wide(hot, time, perToken);
    }

    // _hot in wide form, with the supply and lock of the given one
    function _wide(uint256 hot, uint256 time, uint256 perToken) private pure returns (uint256) {
        return
            ((hot >> 166) << 166) | (time << 134) | (((perToken >> 69) & MASK_63) << 71) | (hot & LOCK) | (perToken & MASK_69);
    }

    // Stores _hot in compact form if it can represent the state and the contract isn't paused, else in wide form.
    // _config must be up to date
    function _storeHot(uint256 time, uint256 perToken) private {
        uint256 hot = _wide(_hot, time, perToken);
        uint256 duration = rewardsDuration;
        uint256 remaining = periodFinish() - time;
        if (
            !paused() &&
            perToken <= MASK_69 &&
            remaining <= MASK_28 &&
            duration != 0 &&
            duration % 1 days == 0 &&
            duration / 1 days <= MASK_11
        ) {
            // The whole number of tokens that gives this rate, if there is one
            uint256 rate = rewardRate();
            uint256 tokens = (rate * duration + 1e18 - 1) / 1e18;
            if (tokens <= MASK_24 && (tokens * 1e18) / duration == rate) {
                hot |= (remaining << 106) | (tokens << 82) | ((duration / 1 days) << 71) | COMPACT;
            }
        }
        _hot = hot;
    }

    function _account(address account) private view returns (uint256 balance, uint256 reward, uint256 paid) {
        uint256 word;
        assembly {
            word := sload(not(shr(96, shl(96, account))))
        }
        return _decode(account, word);
    }

    function _decode(address account, uint256 word)
        private
        view
        returns (uint256 balance, uint256 reward, uint256 paid)
    {
        balance = word >> 166;
        reward = (word >> 78) & MASK_88;
        paid = word & MASK_77;
        if (word & SPILLED != 0) (reward, paid) = _loadSpill(account, reward, paid);
    }

    /* ========== RESTRICTED FUNCTIONS ========== */

    function notifyRewardAmount(uint256 reward) external override onlyRewardsDistribution {
        uint256 perToken = rewardPerToken();
        uint256 finish = periodFinish();
        uint256 duration = rewardsDuration;
        uint256 rate;
        if (block.timestamp >= finish) {
            rate = reward / duration;
        } else {
            uint256 remaining = finish - block.timestamp;
            uint256 leftover = remaining * rewardRate();
            rate = (reward + leftover) / duration;
        }

        // Ensure the provided reward amount is not more than the balance in the contract.
        // This keeps the reward rate in the right range, preventing overflows due to
        // very high values of rewardRate in the earned and rewardsPerToken functions;
        // Reward + leftover must be less than 2^256 / 10^18 to avoid overflow.
        uint balance = rewardsToken.balanceOf(address(this));
        require(rate <= balance / duration, "Provided reward too high");
        // Must also fit the packed state
        require(rate <= MASK_96, "Provided reward too high");
        finish = block.timestamp + duration;
        if (finish > MASK_32) _overflow();

        // Supply and lock are kept: this can be called from inside a token transfer
        _config = ((perToken >> 132) << 144) | (finish << 97) | (_config & PAUSED) | rate;
        _storeHot(block.timestamp, perToken);
        emit RewardAdded(reward);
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

        // Set our paused state.
        _config ^= PAUSED;
        _storeHot(lastUpdateTime(), rewardPerTokenStored());

        // If applicable, set the last pause time.
        if (_paused) {
            lastPauseTime = block.timestamp;
        }

        // Let everyone know that our pause state has changed.
        emit PauseChanged(_paused);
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
        uint256 finish = periodFinish();
        require(
            finish == 0 || block.timestamp > finish,
            "Previous rewards period must be complete before changing the duration for the new period"
        );
        rewardsDuration = _rewardsDuration;
        emit RewardsDurationUpdated(rewardsDuration);
    }

    /* ========== EVENTS ========== */

    event RewardAdded(uint256 reward);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event RewardsDurationUpdated(uint256 newDuration);
    event Recovered(address token, uint256 amount);
}
