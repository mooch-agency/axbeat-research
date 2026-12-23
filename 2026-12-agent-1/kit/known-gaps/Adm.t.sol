// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Base, IStaking} from "./Base.sol";
import {Token, HookToken} from "../src/Mocks.sol";
import {console2} from "forge-std/Test.sol";

contract Adm {
    IStaking s; bool armed; bytes inner; bool public got; bytes public ret; bool public tried;
    constructor(IStaking s_, Token a) { s = s_; a.approve(address(s_), type(uint256).max); }
    function arm(bytes calldata i) external { inner = i; armed = true; }
    function go(bytes calldata outer) external returns (bool ok, bytes memory r) { (ok, r) = address(s).call(outer); }
    function onToken() external {
        if (!armed) return;
        armed = false; tried = true;
        (got, ret) = address(s).call(inner);
    }
}

contract AdmTest is Base {
    address alice = makeAddr("alice");
    function _views(address s, address a) internal view returns (bytes memory) {
        return abi.encode(_v1(IStaking(s), a), _v2(IStaking(s), a), _v3(IStaking(s)), _v4(IStaking(s), a));
    }
    function _v1(IStaking x, address a) internal view returns (bytes memory) { return abi.encode(x.totalSupply(), x.balanceOf(a), x.balanceOf(alice), x.earned(a), x.earned(alice), x.rewards(a), x.rewards(alice)); }
    function _v2(IStaking x, address a) internal view returns (bytes memory) { return abi.encode(x.userRewardPerTokenPaid(a), x.userRewardPerTokenPaid(alice), x.rewardPerTokenStored(), x.rewardPerToken(), x.lastUpdateTime()); }
    function _v3(IStaking x) internal view returns (bytes memory) { return abi.encode(x.rewardRate(), x.periodFinish(), x.paused(), x.rewardsDuration(), x.lastPauseTime()); }
    function _v4(IStaking x, address a) internal view returns (bytes memory) { return abi.encode(x.getRewardForDuration(), x.lastTimeRewardApplicable(), x.rewardsDistribution() == a, x.nominatedOwner() == alice, x.owner() == a); }
    function _must(address s, address from, bytes memory d) internal { vm.prank(from); (bool ok,) = s.call(d); require(ok, "setup step refused"); }
    struct Out { bool ok; bool tried; bool got; bytes32 ret; bytes32 v1; bytes32 v2; bytes32 later; bytes32 v3; bytes32 bal; }
    struct W { HookToken stk; HookToken rwd; Token stray; address s; Adm a; }
    function _setup(string memory w, bool ended) internal returns (W memory x) {
        x.stk = new HookToken(); x.rwd = new HookToken(); x.stray = new Token("STRAY");
        address pre = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        x.s = _create(w, abi.encode(pre, pre, address(x.rwd), address(x.stk)));
        x.a = new Adm(IStaking(x.s), x.stk); require(address(x.a) == pre, "address guess");
        x.stk.mint(address(x.a), 1000 ether); x.stk.mint(alice, 1000 ether); x.stray.mint(x.s, 5 ether);
        vm.prank(alice); x.stk.approve(x.s, type(uint256).max);
        _must(x.s, alice, abi.encodeCall(IStaking.stake, (500 ether)));
        (bool ok0,) = x.a.go(abi.encodeCall(IStaking.stake, (100 ether))); require(ok0, "setup stake refused");
        x.rwd.mint(x.s, 3000 ether); _must(x.s, address(x.a), abi.encodeCall(IStaking.notifyRewardAmount, (1000 ether)));
        vm.warp(block.timestamp + (ended ? 8 days : 1 days));
        x.stk.setHook(address(x.a)); x.rwd.setHook(address(x.a));
    }
    function _run(string memory w, uint256 outer, uint256 inner, bool ended) internal returns (Out memory z) {
        W memory x = _setup(w, ended);
        bytes memory i = inner == 0 ? abi.encodeCall(IStaking.notifyRewardAmount, (700 ether)) : inner == 1 ? abi.encodeCall(IStaking.setPaused, (true))
            : inner == 2 ? abi.encodeCall(IStaking.setRewardsDuration, (3 days)) : inner == 3 ? abi.encodeCall(IStaking.recoverERC20, (address(x.stray), 2 ether))
            : abi.encodeCall(IStaking.nominateNewOwner, (alice));
        x.a.arm(i);
        bytes memory o = outer == 0 ? abi.encodeCall(IStaking.stake, (10 ether)) : outer == 1 ? abi.encodeCall(IStaking.withdraw, (10 ether)) : outer == 2 ? abi.encodeCall(IStaking.getReward, ()) : abi.encodeCall(IStaking.exit, ());
        bytes memory r;
        (z.ok, r) = x.a.go(o);
        z.tried = x.a.tried(); z.got = x.a.got(); z.ret = keccak256(abi.encode(r, x.a.ret()));
        z.v1 = keccak256(_views(x.s, address(x.a)));
        vm.warp(block.timestamp + 2 days);
        z.v2 = keccak256(_views(x.s, address(x.a)));
        z.later = _later(x);
        z.v3 = keccak256(_views(x.s, address(x.a)));
        z.bal = keccak256(abi.encode(x.stk.balanceOf(address(x.a)), x.rwd.balanceOf(address(x.a)), x.rwd.balanceOf(alice), x.stk.balanceOf(alice), x.stray.balanceOf(address(x.a))));
    }
    function _later(W memory x) internal returns (bytes32) {
        vm.prank(alice); (bool ok2, bytes memory r2) = x.s.call(abi.encodeCall(IStaking.getReward, ()));
        (bool ok3, bytes memory r3) = x.a.go(abi.encodeCall(IStaking.withdraw, (1 ether)));
        vm.prank(alice); (bool ok4, bytes memory r4) = x.s.call(abi.encodeCall(IStaking.exit, ()));
        return keccak256(abi.encode(ok2, r2, ok3, r3, ok4, r4));
    }
    function testZ_admin_mid() public {
        vm.warp(1766300000); uint256 t0 = block.timestamp;
        string[4] memory on = ["stake", "withdraw", "getReward", "exit"];
        string[5] memory inn = ["notify", "pause", "setDuration", "recover", "nominate"];
        for (uint256 e; e < 2; e++) for (uint256 o; o < 4; o++) for (uint256 i; i < 5; i++) {
            vm.warp(t0); Out memory r = _run("REF", o, i, e == 1);
            vm.warp(t0); Out memory c = _run("CAND", o, i, e == 1);
            if (keccak256(abi.encode(r)) != keccak256(abi.encode(c))) {
                string memory what = string.concat(r.ok != c.ok ? " outer" : "", (r.tried != c.tried || r.got != c.got) ? " inner" : "", r.ret != c.ret ? " returndata" : "", r.v1 != c.v1 ? " viewsAfter" : "", r.v2 != c.v2 ? " viewsLater" : "");
                what = string.concat(what, r.later != c.later ? " laterCalls" : "", r.v3 != c.v3 ? " viewsEnd" : "", r.bal != c.bal ? " BALANCES" : "");
                console2.log(string.concat("ADM ", e == 1 ? "ended " : "running ", on[o], "+", inn[i], ":", what));
            }
            if (i == 0 && o == 0) console2.log("ADMREF", r.ok, r.tried, r.got);
        }
    }
}
