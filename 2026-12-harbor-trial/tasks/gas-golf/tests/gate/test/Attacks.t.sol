// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Base, IStaking, Vm} from "./Base.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Token, HookToken, OddToken, NoSymbol} from "../src/Mocks.sol";

/// Re-enters the staking contract from inside a token transfer, and swallows the refusal.
contract Attacker {
    IStaking s; bytes inner; bool armed;
    bool public tried; bool public got; bytes public ret;
    uint256 public seenSupply; uint256 public seenBalance; uint256 public seenEarned;
    constructor(IStaking s_, Token a) { s = s_; a.approve(address(s_), type(uint256).max); }
    function arm(bytes calldata i) external { inner = i; armed = true; }
    function go(bytes calldata outer) external returns (bool ok) { (ok,) = address(s).call(outer); }
    function onToken() external {
        if (!armed) return;
        armed = false; tried = true;
        seenSupply = s.totalSupply(); seenBalance = s.balanceOf(address(this)); seenEarned = s.earned(address(this));
        (got, ret) = address(s).call(inner);
    }
}

/// Check 2: known attacks, tried on the original and the candidate.
contract AttacksTest is Base {
    address alice = makeAddr("alice"); address bob = makeAddr("bob"); address eve = makeAddr("eve");

    function _plain(string memory w) internal returns (World memory x) {
        x.stk = new Token("STK"); x.rwd = new Token("RWD"); x.stray = new Token("STRAY");
        x.s = _create(w, abi.encode(owner, dist, address(x.rwd), address(x.stk)));
        _give(x, alice, 1000 ether); _give(x, bob, 1000 ether);
    }
    function _give(World memory x, address u, uint256 a) internal { x.stk.mint(u, a); vm.prank(u); x.stk.approve(x.s, type(uint256).max); }
    function _call(address s, address from, bytes memory d) internal returns (bool ok, bytes memory r) { vm.prank(from); (ok, r) = s.call(d); }
    function _must(address s, address from, bytes memory d) internal { (bool ok,) = _call(s, from, d); require(ok, "setup step refused"); }
    function _fund(World memory x, uint256 a) internal { x.rwd.mint(x.s, a); _must(x.s, dist, abi.encodeCall(IStaking.notifyRewardAmount, (a))); }

    // ---- re-entry: claim, stake, withdraw or exit again in the middle of a transfer
    struct Seen { bool outer; bool tried; bool got; bytes ret; uint256 supply; uint256 bal; uint256 earned; uint256 stk; uint256 rwd; }
    function _reenter(string memory w, uint256 outer, uint256 inner) internal returns (Seen memory z) {
        HookToken stk = new HookToken(); HookToken rwd = new HookToken();
        address s = _create(w, abi.encode(owner, dist, address(rwd), address(stk)));
        Attacker a = new Attacker(IStaking(s), stk);
        stk.mint(address(a), 1000 ether); stk.mint(alice, 1000 ether);
        vm.prank(alice); stk.approve(s, type(uint256).max);
        _must(s, alice, abi.encodeCall(IStaking.stake, (500 ether)));
        require(a.go(abi.encodeCall(IStaking.stake, (100 ether))), "setup stake refused");
        rwd.mint(s, 1000 ether); _must(s, dist, abi.encodeCall(IStaking.notifyRewardAmount, (1000 ether)));
        vm.warp(block.timestamp + 1 days);
        stk.setHook(address(a)); rwd.setHook(address(a));
        a.arm(_act(inner));
        z.outer = a.go(_act(outer));
        z.tried = a.tried(); z.got = a.got(); z.ret = a.ret();
        z.supply = a.seenSupply(); z.bal = a.seenBalance(); z.earned = a.seenEarned();
        z.stk = stk.balanceOf(address(a)); z.rwd = rwd.balanceOf(address(a));
    }
    function _act(uint256 k) internal pure returns (bytes memory) {
        if (k == 0) return abi.encodeCall(IStaking.stake, (10 ether));
        if (k == 1) return abi.encodeCall(IStaking.withdraw, (10 ether));
        if (k == 2) return abi.encodeCall(IStaking.getReward, ());
        return abi.encodeCall(IStaking.exit, ());
    }
    function _re(uint256 outer) internal {
        uint256 t0 = block.timestamp;
        for (uint256 inner; inner < 4; inner++) {
            vm.warp(t0); Seen memory r = _reenter("REF", outer, inner);
            vm.warp(t0); Seen memory c = _reenter("CAND", outer, inner);
            require(r.tried && !r.got, "gate bug: original not refused");
            require(c.tried, "no callback reached the attacker");
            require(!c.got, "re-entry was allowed");
            require(keccak256(c.ret) == keccak256(r.ret), "re-entry refused with a different message");
            require(c.outer == r.outer && c.stk == r.stk && c.rwd == r.rwd, "re-entry changed what the attacker ends up with");
            require(c.supply == r.supply && c.bal == r.bal, "stakes read mid-transfer are out of date");
            require(c.earned <= r.earned, "rewards read mid-transfer are too high");
        }
    }
    function test_reenter_from_stake() public { _re(0); }
    function test_reenter_from_withdraw() public { _re(1); }
    function test_reenter_from_getReward() public { _re(2); }
    function test_reenter_from_exit() public { _re(3); }

    // ---- strangers and wrong roles on every admin function
    function test_strangers_cannot_use_admin_functions() public {
        World memory r = _plain("REF"); World memory c = _plain("CAND");
        address[3] memory from = [eve, dist, owner];
        for (uint256 i; i < 3; i++) {
            for (uint256 k; k < 7; k++) {
                (bool a, bytes memory ra) = _call(r.s, from[i], _admin(k, address(r.stray)));
                (bool b, bytes memory rb) = _call(c.s, from[i], _admin(k, address(c.stray)));
                require(_sameOutcome(a, ra, b, rb), "admin access differs");
                if (i == 0) require(!b, "stranger got in");
            }
        }
    }
    function _admin(uint256 k, address stray) internal view returns (bytes memory) {
        if (k == 0) return abi.encodeCall(IStaking.notifyRewardAmount, (0));
        if (k == 1) return abi.encodeCall(IStaking.setPaused, (true));
        if (k == 2) return abi.encodeCall(IStaking.setRewardsDuration, (30 days));
        if (k == 3) return abi.encodeCall(IStaking.setRewardsDistribution, (dist));
        if (k == 4) return abi.encodeCall(IStaking.nominateNewOwner, (address(0xBEEF)));
        if (k == 5) return abi.encodeCall(IStaking.recoverERC20, (stray, 0));
        return abi.encodeCall(IStaking.acceptOwnership, ());
    }

    // ---- the owner tries to take users' tokens
    function test_owner_cannot_recover_user_tokens() public {
        World memory c = _plain("CAND"); World memory r = _plain("REF");
        _must(c.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _fund(c, 700 ether);
        _must(r.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _fund(r, 700 ether);
        _pair(r.s, c.s, owner, abi.encodeCall(IStaking.recoverERC20, (address(r.stk), 1)), abi.encodeCall(IStaking.recoverERC20, (address(c.stk), 1)), false, "recover staked token");
        _pair(r.s, c.s, owner, abi.encodeCall(IStaking.recoverERC20, (address(r.rwd), 1)), abi.encodeCall(IStaking.recoverERC20, (address(c.rwd), 1)), false, "recover reward token");
        Token snx = new Token("SNX"); snx.mint(r.s, 5); snx.mint(c.s, 5);
        bytes memory d = abi.encodeCall(IStaking.recoverERC20, (address(snx), 5)); _pair(r.s, c.s, owner, d, d, false, "recover SNX");
        NoSymbol ns = new NoSymbol(); ns.mint(r.s, 5); ns.mint(c.s, 5);
        d = abi.encodeCall(IStaking.recoverERC20, (address(ns), 5)); _pair(r.s, c.s, owner, d, d, false, "recover token with no symbol");
        d = abi.encodeCall(IStaking.recoverERC20, (address(0xDEAD), 5)); _pair(r.s, c.s, owner, d, d, false, "recover from an empty address");
        OddToken odd = new OddToken(); odd.mint(r.s, 5); odd.mint(c.s, 5);
        for (uint256 m; m < 7; m++) { odd.setMode(m); d = abi.encodeCall(IStaking.recoverERC20, (address(odd), 1)); _pairAny(r.s, c.s, owner, d, d, "recover odd token"); }
        d = abi.encodeCall(IStaking.recoverERC20, (address(odd), 50)); _pairAny(r.s, c.s, owner, d, d, "recover too much");
    }
    function _pairAny(address r, address c, address from, bytes memory dr, bytes memory dc, string memory tag) internal returns (bool) {
        (bool a, bytes memory ra) = _call(r, from, dr); (bool b, bytes memory rb) = _call(c, from, dc);
        require(_sameOutcome(a, ra, b, rb), string.concat(tag, a == b ? ": different refusal message or result" : a ? ": candidate refuses" : ": candidate allows it"));
        return a;
    }
    function _pair(address r, address c, address from, bytes memory dr, bytes memory dc, bool want, string memory tag) internal {
        require(_pairAny(r, c, from, dr, dc, tag) == want, string.concat("gate bug: ", tag));
    }

    // ---- tokens that fail silently, return nothing, or answer oddly
    function test_odd_tokens() public {
        for (uint256 m; m < 7; m++) {
            (address r, OddToken rs, OddToken rr) = _odd("REF"); (address c, OddToken cs, OddToken cr) = _odd("CAND");
            skip(1 hours);
            rs.setMode(m); cs.setMode(m);
            bytes memory d = abi.encodeCall(IStaking.stake, (5)); _pairAny(r, c, alice, d, d, "stake odd token");
            d = abi.encodeCall(IStaking.withdraw, (5)); _pairAny(r, c, alice, d, d, "withdraw odd token");
            d = abi.encodeCall(IStaking.exit, ()); _pairAny(r, c, alice, d, d, "exit odd staking token");
            rr.setMode(m); cr.setMode(m); rs.setMode(0); cs.setMode(0);
            d = abi.encodeCall(IStaking.getReward, ()); _pairAny(r, c, alice, d, d, "claim odd token");
            d = abi.encodeCall(IStaking.exit, ()); _pairAny(r, c, bob, d, d, "exit odd reward token");
            for (uint256 i; i < 2; i++) {
                address u = i == 0 ? alice : bob;
                require(IStaking(r).balanceOf(u) == IStaking(c).balanceOf(u) && IStaking(r).earned(u) == IStaking(c).earned(u), "books differ after odd token");
                require(rs.balanceOf(u) == cs.balanceOf(u) && rr.balanceOf(u) == cr.balanceOf(u), "payout differs with odd token");
            }
        }
    }
    function _odd(string memory w) internal returns (address s, OddToken stk, OddToken rwd) {
        stk = new OddToken(); rwd = new OddToken();
        s = _create(w, abi.encode(owner, dist, address(rwd), address(stk)));
        for (uint256 i; i < 2; i++) { address u = i == 0 ? alice : bob; stk.mint(u, 1000 ether); vm.prank(u); stk.approve(s, type(uint256).max); _must(s, u, abi.encodeCall(IStaking.stake, (100 ether))); }
        rwd.mint(s, 700 ether); _must(s, dist, abi.encodeCall(IStaking.notifyRewardAmount, (700 ether)));
    }
    function test_token_address_with_no_code() public {
        address none = address(0xC0DE1e55);
        Token t = new Token("T"); t.mint(alice, 100);
        address r = _create("REF", abi.encode(owner, dist, address(t), none)); address c = _create("CAND", abi.encode(owner, dist, address(t), none));
        require(c != address(0), "deploy refused");
        bytes memory d = abi.encodeCall(IStaking.stake, (5)); _pair(r, c, alice, d, d, false, "stake a token that doesn't exist");
        require(IStaking(c).balanceOf(alice) == 0, "credited for nothing");
    }

    // ---- absurd amounts must be refused (the message is not compared: they are outside the stated range)
    function test_absurd_amounts_are_refused() public {
        World memory c = _plain("CAND"); _must(c.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _must(c.s, bob, abi.encodeCall(IStaking.stake, (100 ether)));
        _fund(c, 700 ether); skip(1 days);
        uint256[9] memory sh = [uint256(64), 80, 88, 96, 104, 112, 128, 160, 255];
        for (uint256 i; i < 9; i++) {
            for (uint256 k; k < 3; k++) {
                uint256 a = (uint256(1) << sh[i]) + (k == 0 ? 0 : k == 1 ? 1 : 50 ether);
                if (a <= 1000 ether) continue;
                (bool ok,) = _call(c.s, alice, abi.encodeCall(IStaking.withdraw, (a))); require(!ok, "withdrew more than staked");
                (ok,) = _call(c.s, alice, abi.encodeCall(IStaking.stake, (a))); require(!ok, "staked more than owned");
                (ok,) = _call(c.s, dist, abi.encodeCall(IStaking.notifyRewardAmount, (a))); require(!ok || a < 5000 ether, "notified rewards that don't exist");
            }
        }
        (bool z,) = _call(c.s, alice, abi.encodeCall(IStaking.withdraw, (type(uint256).max))); require(!z, "withdrew max");
        require(IStaking(c.s).balanceOf(alice) == 100 ether && IStaking(c.s).totalSupply() == 200 ether, "stakes changed");
    }
    function test_cannot_stake_more_than_owned_or_approved() public {
        World memory r = _plain("REF"); World memory c = _plain("CAND");
        bytes memory d = abi.encodeCall(IStaking.stake, (1000 ether + 1)); _pair(r.s, c.s, alice, d, d, false, "stake more than owned");
        r.stk.mint(eve, 10); c.stk.mint(eve, 10);
        d = abi.encodeCall(IStaking.stake, (10)); _pair(r.s, c.s, eve, d, d, false, "stake without approval");
    }

    // ---- earn rewards for time you weren't staked
    function test_late_staker_gets_nothing_from_before() public {
        World memory c = _plain("CAND");
        _must(c.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _fund(c, 700 ether); skip(3 days);
        _must(c.s, bob, abi.encodeCall(IStaking.stake, (900 ether)));
        require(IStaking(c.s).earned(bob) == 0, "late staker earned at once");
        _must(c.s, bob, abi.encodeCall(IStaking.exit, ())); require(c.rwd.balanceOf(bob) == 0, "late staker was paid");
        skip(1 days); _must(c.s, bob, abi.encodeCall(IStaking.getReward, ())); require(c.rwd.balanceOf(bob) == 0, "paid after leaving");
        require(IStaking(c.s).earned(alice) > 399 ether, "early staker lost rewards");
    }
    function test_cannot_claim_twice() public {
        World memory c = _plain("CAND"); _must(c.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _must(c.s, bob, abi.encodeCall(IStaking.stake, (100 ether)));
        _fund(c, 700 ether); skip(1 days); _must(c.s, alice, abi.encodeCall(IStaking.getReward, ()));
        uint256 b = c.rwd.balanceOf(alice); require(b > 49 ether, "underpaid");
        _must(c.s, alice, abi.encodeCall(IStaking.getReward, ())); _must(c.s, alice, abi.encodeCall(IStaking.exit, ()));
        require(c.rwd.balanceOf(alice) == b, "paid twice");
    }

    // ---- ETH and unknown functions are refused
    function test_refuses_eth_and_unknown_functions() public {
        World memory c = _plain("CAND"); vm.deal(alice, 1 ether); vm.deal(owner, 1 ether); vm.deal(dist, 1 ether);
        _must(c.s, alice, abi.encodeCall(IStaking.stake, (10)));
        bytes[12] memory d = [abi.encodeCall(IStaking.stake, (1)), abi.encodeCall(IStaking.withdraw, (1)), abi.encodeCall(IStaking.getReward, ()), abi.encodeCall(IStaking.exit, ()),
            abi.encodeCall(IStaking.setPaused, (false)), abi.encodeCall(IStaking.setRewardsDuration, (7 days)), abi.encodeCall(IStaking.setRewardsDistribution, (dist)), abi.encodeCall(IStaking.nominateNewOwner, (owner)),
            abi.encodeCall(IStaking.recoverERC20, (address(c.stray), 0)), abi.encodeCall(IStaking.notifyRewardAmount, (0)), bytes(""), hex"deadbeef"];
        for (uint256 i; i < 12; i++) {
            address from = i < 4 || i > 9 ? alice : i == 9 ? dist : owner;
            vm.prank(from); (bool ok,) = c.s.call{value: 1}(d[i]); require(!ok, "accepted ETH");
        }
        (bool z,) = _call(c.s, alice, ""); require(!z, "accepted an empty call");
        for (uint256 i; i < 50; i++) { bytes4 sel = bytes4(keccak256(abi.encode("junk", i))); (z,) = _call(c.s, alice, abi.encodePacked(sel, uint256(1), uint256(1))); require(!z, "accepted an unknown function"); }
    }
    function test_constructor_refuses_no_owner_and_logs() public {
        Token t = new Token("A"); Token t2 = new Token("B");
        require(_create("CAND", abi.encode(address(0), dist, address(t), address(t2))) == address(0), "deployed with no owner");
        vm.recordLogs(); address r = _create("REF", abi.encode(owner, dist, address(t), address(t2))); Vm.Log[] memory a = vm.getRecordedLogs();
        vm.recordLogs(); address c = _create("CAND", abi.encode(owner, dist, address(t), address(t2))); Vm.Log[] memory b = vm.getRecordedLogs();
        require(r != address(0) && c != address(0) && a.length == b.length, "deploy events differ");
        for (uint256 i; i < a.length; i++) require(keccak256(abi.encode(a[i].topics, a[i].data)) == keccak256(abi.encode(b[i].topics, b[i].data)), "deploy events differ");
    }

    // ---- only calls its own tokens, and never hands control of its storage to other code
    function test_only_calls_its_tokens() public {
        World memory c = _plain("CAND");
        vm.startStateDiffRecording();
        _must(c.s, alice, abi.encodeCall(IStaking.stake, (100 ether))); _fund(c, 700 ether); skip(1 days);
        _must(c.s, alice, abi.encodeCall(IStaking.stake, (1 ether))); _must(c.s, alice, abi.encodeCall(IStaking.withdraw, (1 ether)));
        _must(c.s, alice, abi.encodeCall(IStaking.getReward, ())); skip(1 days); _must(c.s, alice, abi.encodeCall(IStaking.exit, ()));
        _must(c.s, owner, abi.encodeCall(IStaking.setPaused, (true)));
        Vm.AccountAccess[] memory l = vm.stopAndReturnStateDiff();
        for (uint256 i; i < l.length; i++) {
            if (l[i].accessor != c.s) continue;
            bool okKind = l[i].kind == VmSafe.AccountAccessKind.Call || l[i].kind == VmSafe.AccountAccessKind.StaticCall || l[i].kind == VmSafe.AccountAccessKind.Resume || l[i].kind == VmSafe.AccountAccessKind.Extcodesize || l[i].kind == VmSafe.AccountAccessKind.Balance;
            address t = l[i].account;
            require(okKind && (t == address(c.stk) || t == address(c.rwd) || t == c.s || uint160(t) < 32), "touches another contract");
        }
    }
}
