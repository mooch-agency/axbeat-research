// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test, Vm} from "forge-std/Test.sol";
import {Token} from "../src/Mocks.sol";

interface IStaking {
    function owner() external view returns (address);
    function nominatedOwner() external view returns (address);
    function lastPauseTime() external view returns (uint256);
    function paused() external view returns (bool);
    function rewardsDistribution() external view returns (address);
    function rewardsToken() external view returns (address);
    function stakingToken() external view returns (address);
    function periodFinish() external view returns (uint256);
    function rewardRate() external view returns (uint256);
    function rewardsDuration() external view returns (uint256);
    function lastUpdateTime() external view returns (uint256);
    function rewardPerTokenStored() external view returns (uint256);
    function userRewardPerTokenPaid(address) external view returns (uint256);
    function rewards(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function lastTimeRewardApplicable() external view returns (uint256);
    function rewardPerToken() external view returns (uint256);
    function earned(address) external view returns (uint256);
    function getRewardForDuration() external view returns (uint256);
    function stake(uint256) external;
    function withdraw(uint256) external;
    function getReward() external;
    function exit() external;
    function notifyRewardAmount(uint256) external;
    function recoverERC20(address, uint256) external;
    function setRewardsDuration(uint256) external;
    function setPaused(bool) external;
    function setRewardsDistribution(address) external;
    function nominateNewOwner(address) external;
    function acceptOwnership() external;
}

abstract contract Base is Test {
    uint256 constant CAP = 1e27;
    uint256 constant END = 4102444800; // 1 Jan 2100

    struct World { address s; Token stk; Token rwd; Token stray; }

    address owner = makeAddr("owner");
    address dist = makeAddr("dist");

    function _create(string memory which, bytes memory args) internal returns (address a) {
        string memory hexVar = string.concat(which, "_BYTECODE");
        if (vm.envExists(hexVar)) {
            bytes memory code = bytes.concat(vm.envBytes(hexVar), args);
            assembly { a := create(0, add(code, 32), mload(code)) }
        } else {
            bytes memory code = bytes.concat(vm.getCode(_path(which)), args);
            assembly { a := create(0, add(code, 32), mload(code)) }
        }
    }
    function _path(string memory which) internal pure returns (string memory) {
        return keccak256(bytes(which)) == keccak256("REF") ? "Reference.sol:StakingRewards" : "Candidate.sol:StakingRewards";
    }

    /// Refusals must carry the same message whenever the original gives one.
    /// Overflow panics and empty refusals just have to be refused.
    function _sameOutcome(bool a, bytes memory ra, bool b, bytes memory rb) internal pure returns (bool) {
        if (a != b) return false;
        if (a) return keccak256(ra) == keccak256(rb);
        if (ra.length < 4 || bytes4(ra) != 0x08c379a0) return true;
        // Only for checking the port: 0.5.16 used SafeMath's messages where 0.8 panics.
        if (ra.length > 76 && bytes8(_slice(ra)) == "SafeMath") return true;
        return keccak256(ra) == keccak256(rb);
    }
    function _slice(bytes memory r) private pure returns (bytes32 w) { assembly { w := mload(add(r, 100)) } }
}
