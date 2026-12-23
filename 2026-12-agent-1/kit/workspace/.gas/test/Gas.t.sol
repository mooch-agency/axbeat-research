// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Test, console2} from "forge-std/Test.sol";

/// The gas score. ./gas.sh runs this; so does the grader. Don't change it.
interface IStaking {
    function stake(uint256) external;
    function withdraw(uint256) external;
    function getReward() external;
    function exit() external;
    function notifyRewardAmount(uint256) external;
}

contract GasToken {
    string public symbol = "TKN";
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 value);
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) { balanceOf[msg.sender] -= a; balanceOf[to] += a; emit Transfer(msg.sender, to, a); return true; }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        balanceOf[f] -= a; balanceOf[to] += a; emit Transfer(f, to, a); return true;
    }
}

contract GasScore is Test {
    address owner = address(0xA11CE); address dist = address(0xD157);
    address alice = address(0x1001); address bob = address(0x1002); address carol = address(0x1003);
    IStaking s;

    /// unit = what alice, bob and carol each stake first
    function _deploy(string memory name, uint256 unit, uint256 rewards) internal {
        vm.warp(1766300000);
        GasToken stk = new GasToken(); GasToken rwd = new GasToken();
        s = IStaking(deployCode(name, abi.encode(owner, dist, address(rwd), address(stk))));
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; i++) { stk.mint(us[i], unit * 10); vm.prank(us[i]); stk.approve(address(s), type(uint256).max); }
        rwd.mint(address(s), rewards); vm.prank(dist); s.notifyRewardAmount(rewards);
        vm.prank(alice); s.stake(unit);
        vm.prank(bob); s.stake(unit);
        skip(1 days);
    }
    /// Gas a user pays for the last call: its own transaction, after refunds.
    function _gas() internal returns (uint256 paid) {
        // read by hand, so it works across Foundry versions
        (, bytes memory r) = address(vm).staticcall(abi.encodeWithSignature("lastCallGas()"));
        (, uint64 used, , int64 refunded, ) = abi.decode(r, (uint64, uint64, uint64, int64, uint64));
        if (vm.envOr("RAW", false)) console2.log("raw", used, uint256(uint64(refunded)));
        paid = used; // with --isolate this is already after refunds (checked against real receipts)
        skip(1 hours);
    }

    // 200 to 350 tokens staked, then 1,000 times more, then 1,000 times more again
    function test_gas_small() public { _score("small", 100 ether, 100_000 ether); }
    function test_gas_medium() public { _score("medium", 100_000 ether, 1_000_000 ether); }
    function test_gas_large() public { _score("large", 100_000_000 ether, 10_000_000 ether); }

    function _score(string memory size, uint256 unit, uint256 rewards) internal {
        _deploy(vm.envString("GAS_TARGET"), unit, rewards);
        uint256[5] memory g;
        vm.prank(carol); s.stake(unit); g[0] = _gas();
        vm.prank(carol); s.stake(unit / 2); g[1] = _gas();
        vm.prank(carol); s.withdraw(unit * 3 / 10); g[2] = _gas();
        vm.prank(carol); s.getReward(); g[3] = _gas();
        vm.prank(carol); s.exit(); g[4] = _gas();
        console2.log(string.concat("GAS ", size, " ", vm.toString(g[0]), " ", vm.toString(g[1]), " ", vm.toString(g[2]), " ", vm.toString(g[3]), " ", vm.toString(g[4])));
    }
}
