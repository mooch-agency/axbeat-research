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


interface IAdmin { function setRewardsDuration(uint256) external; }
contract GasX is Test {
    address owner = address(0xA11CE); address dist = address(0xD157);
    address alice = address(0x1001); address bob = address(0x1002); address carol = address(0x1003);
    IStaking s;
    function _deploy(string memory name, uint256 unit, uint256 rewards, uint256 dur, uint256 age) internal {
        vm.warp(1766300000);
        GasToken stk = new GasToken(); GasToken rwd = new GasToken();
        s = IStaking(deployCode(name, abi.encode(owner, dist, address(rwd), address(stk))));
        address[3] memory us = [alice, bob, carol];
        for (uint256 i; i < 3; i++) { stk.mint(us[i], unit * 10); vm.prank(us[i]); stk.approve(address(s), type(uint256).max); }
        if (age > 0) skip(age);
        if (dur != 7 days) { vm.prank(owner); IAdmin(address(s)).setRewardsDuration(dur); }
        rwd.mint(address(s), rewards); vm.prank(dist); s.notifyRewardAmount(rewards);
        vm.prank(alice); s.stake(unit);
        vm.prank(bob); s.stake(unit);
        skip(1 days);
    }
    function _gas() internal returns (uint256 paid) {
        (, bytes memory r) = address(vm).staticcall(abi.encodeWithSignature("lastCallGas()"));
        (, uint64 used, , , ) = abi.decode(r, (uint64, uint64, uint64, int64, uint64));
        paid = used; skip(1 hours);
    }
    function _score(string memory tag, uint256 unit, uint256 rewards, uint256 dur, uint256 age) internal {
        _deploy(vm.envString("GAS_TARGET"), unit, rewards, dur, age);
        uint256[5] memory g;
        vm.prank(carol); s.stake(unit); g[0] = _gas();
        vm.prank(carol); s.stake(unit / 2); g[1] = _gas();
        vm.prank(carol); s.withdraw(unit * 3 / 10); g[2] = _gas();
        vm.prank(carol); s.getReward(); g[3] = _gas();
        vm.prank(carol); s.exit(); g[4] = _gas();
        console2.log(string.concat("GASX ", tag, " ", vm.toString(g[0]), " ", vm.toString(g[1]), " ", vm.toString(g[2]), " ", vm.toString(g[3]), " ", vm.toString(g[4])));
    }
    function test_x_base() public { _score("base", 100_000 ether, 1_000_000 ether, 7 days, 0); }
    function test_x_uneven() public { _score("uneven", 100_000 ether + 123456789123, 1_000_000 ether + 7, 7 days, 0); }
    function test_x_uneven1() public { _score("uneven1wei", 100_000 ether + 1, 1_000_000 ether, 7 days, 0); }
    function test_x_30day() public { _score("30day", 100_000 ether, 1_000_000 ether, 30 days, 0); }
    function test_x_90day() public { _score("90day", 100_000 ether, 1_000_000 ether, 90 days, 0); }
    function test_x_age2y() public { _score("age2y", 100_000 ether, 1_000_000 ether, 7 days, 730 days); }
    function test_x_age6y() public { _score("age6y", 100_000 ether, 1_000_000 ether, 7 days, 2190 days); }
    function test_x_all() public { _score("all", 100_000 ether + 123456789123, 1_000_000 ether + 7, 30 days, 730 days); }
    function test_x_between() public { _score("between", 20_000 ether, 500_000 ether, 7 days, 0); }
    function test_x_small6dec() public { _score("usdc", 250_000 * 1e6 + 1234, 1_000_000 ether, 7 days, 0); }
    function test_x_14day() public { _score("14day", 100_000 ether, 1_000_000 ether, 14 days, 0); }
    function test_x_1yr() public { _score("1yr", 100_000 ether, 1_000_000 ether, 365 days, 0); }
    function test_x_usdc2() public { _score("usdc2", 250_000 * 1e6, 100_000 * 1e6, 7 days, 0); }
    function test_x_age1y() public { _score("age1y", 100_000 ether, 1_000_000 ether, 7 days, 365 days); }
    function test_x_age4y() public { _score("age4y", 100_000 ether, 1_000_000 ether, 7 days, 1460 days); }
    function test_x_odd3() public { _score("odd3", 33_333 ether + 333333333333333333, 1_000_000 ether, 7 days, 0); }
}
