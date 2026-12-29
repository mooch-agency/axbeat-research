// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import {Base, IStaking, Vm} from "./Base.sol";
import {Token} from "../src/Mocks.sol";

/// Check 1 and 3: random sequences run on the original and the candidate side by side.
/// Every result, refusal, event, payout and getter must match, and the money must add up.
/// Run twice: normally (all steps in one transaction) and with --isolate (each step its own transaction).
contract SameTest is Base {
    World R; World C;
    address[] who;
    uint256 rnd;
    uint256 notified;
    uint256 maxStake; uint256 maxReward; uint256 maxWarp;
    bool funded;

    function _next(uint256 n) internal returns (uint256) { rnd = uint256(keccak256(abi.encode(rnd))); return n == 0 ? 0 : rnd % n; }

    /// Amounts spread over every size from 1 to max, with exact edges often.
    function _amt(uint256 max) internal returns (uint256) {
        if (max == 0) return 0;
        uint256 k = _next(10);
        if (k == 0) return 1;
        if (k == 1) return max;
        if (k < 6) return 1 + _next(max);
        uint256 e = 10 ** _next(28);
        return 1 + _next(e < max ? e : max);
    }

    function _setup(uint256 seed) internal {
        rnd = seed;
        // start anywhere from now to close to 2100
        uint256 k = _next(4);
        vm.warp(k == 0 ? END - 400 days - _next(2000 days) : 1766300000 + _next(1000 days));
        for (uint256 i; i < 4; i++) who.push(address(uint160(uint256(keccak256(abi.encode(seed, "user", i))))));
        owner = address(uint160(uint256(keccak256(abi.encode(seed, "owner")))));
        dist = address(uint160(uint256(keccak256(abi.encode(seed, "dist")))));
        R = _world("REF"); C = _world("CAND");
        k = _next(5);
        maxStake = k == 0 ? 10 : k == 1 ? 1e18 : k == 2 ? 1e24 : CAP;
        k = _next(5);
        maxReward = k == 0 ? 1e6 : k == 1 ? 1e20 : CAP;
        k = _next(4);
        maxWarp = k == 0 ? 1 hours : k == 1 ? 3 days : k == 2 ? 60 days : 900 days;
        funded = _next(3) != 0;
        _compare("start");
    }
    function _world(string memory w) internal returns (World memory x) {
        x.stk = new Token("STK"); x.rwd = new Token("RWD"); x.stray = new Token(_isSnxSeed() ? "SNX" : "STRAY");
        x.s = _create(w, abi.encode(owner, dist, address(x.rwd), address(x.stk)));
        require(x.s != address(0), "deploy failed");
        for (uint256 i; i < who.length; i++) {
            x.stk.mint(who[i], CAP);
            vm.prank(who[i]); x.stk.approve(x.s, type(uint256).max);
        }
        x.stray.mint(x.s, 1000);
    }
    function _isSnxSeed() internal view returns (bool) { return uint256(keccak256(abi.encode(who[0]))) % 4 == 0; }

    function _swap(address a) internal view returns (address) {
        if (a == R.s) return C.s; if (a == address(R.stk)) return address(C.stk);
        if (a == address(R.rwd)) return address(C.rwd); if (a == address(R.stray)) return address(C.stray);
        return a;
    }
    /// Hash the logs from one emitter, with the original's addresses mapped to the candidate's.
    function _logs(Vm.Log[] memory l, address emitter, bool map) internal view returns (bytes32 h, uint256 n) {
        for (uint256 i; i < l.length; i++) {
            if (l[i].emitter != emitter) continue;
            n++;
            bytes memory d = l[i].data;
            h = keccak256(abi.encode(h, l[i].topics.length));
            for (uint256 t; t < l[i].topics.length; t++) h = keccak256(abi.encode(h, map && t > 0 ? _mapWord(l[i].topics[t]) : l[i].topics[t]));
            for (uint256 o; o < d.length; o += 32) {
                bytes32 w; assembly { w := mload(add(add(d, 32), o)) }
                h = keccak256(abi.encode(h, map ? _mapWord(w) : w));
            }
        }
    }
    function _mapWord(bytes32 w) internal view returns (bytes32) {
        if (uint256(w) >> 160 != 0) return w;
        return bytes32(uint256(uint160(_swap(address(uint160(uint256(w)))))));
    }

    function _both(address from, bytes memory dr, bytes memory dc, string memory tag) internal returns (bool ok) {
        vm.recordLogs();
        vm.prank(from); (bool a, bytes memory ra) = R.s.call(dr);
        Vm.Log[] memory lr = vm.getRecordedLogs();
        vm.recordLogs();
        vm.prank(from); (bool b, bytes memory rb) = C.s.call(dc);
        Vm.Log[] memory lc = vm.getRecordedLogs();
        if (a != b) revert(string.concat(tag, a ? ": original allows it, candidate refuses" : ": original refuses it, candidate allows it"));
        require(_sameOutcome(a, ra, b, rb), string.concat(tag, ": different refusal message or result"));
        _logsMatch(lr, lc, tag);
        _compare(tag);
        return a;
    }
    function _logsMatch(Vm.Log[] memory lr, Vm.Log[] memory lc, string memory tag) internal view {
        address[4] memory em = [R.s, address(R.stk), address(R.rwd), address(R.stray)];
        uint256 total;
        for (uint256 i; i < 4; i++) {
            (bytes32 x, uint256 nx) = _logs(lr, em[i], true); (bytes32 y, uint256 ny) = _logs(lc, _swap(em[i]), false);
            require(nx == ny && x == y, string.concat(tag, i == 0 ? ": events differ" : ": token movements differ"));
            total += ny;
        }
        require(total == lc.length, string.concat(tag, ": events from an unknown contract"));
    }
    function _get(address s, bytes memory d) internal view returns (bytes32) { (bool ok, bytes memory r) = s.staticcall(d); return keccak256(abi.encode(ok, ok ? r : bytes(""))); }
    function _eq(bytes memory d, string memory name, string memory tag) internal view {
        require(_get(R.s, d) == _get(C.s, d), string.concat(tag, ": ", name, "() differs"));
    }
    function _compare(string memory tag) internal view {
        _eq(abi.encodeCall(IStaking.totalSupply, ()), "totalSupply", tag);
        _eq(abi.encodeCall(IStaking.rewardPerToken, ()), "rewardPerToken", tag);
        _eq(abi.encodeCall(IStaking.rewardPerTokenStored, ()), "rewardPerTokenStored", tag);
        _eq(abi.encodeCall(IStaking.lastUpdateTime, ()), "lastUpdateTime", tag);
        _eq(abi.encodeCall(IStaking.lastTimeRewardApplicable, ()), "lastTimeRewardApplicable", tag);
        _eq(abi.encodeCall(IStaking.periodFinish, ()), "periodFinish", tag);
        _eq(abi.encodeCall(IStaking.rewardRate, ()), "rewardRate", tag);
        _eq(abi.encodeCall(IStaking.rewardsDuration, ()), "rewardsDuration", tag);
        _eq(abi.encodeCall(IStaking.getRewardForDuration, ()), "getRewardForDuration", tag);
        _eq(abi.encodeCall(IStaking.paused, ()), "paused", tag);
        _eq(abi.encodeCall(IStaking.lastPauseTime, ()), "lastPauseTime", tag);
        _eq(abi.encodeCall(IStaking.owner, ()), "owner", tag);
        _eq(abi.encodeCall(IStaking.nominatedOwner, ()), "nominatedOwner", tag);
        _eq(abi.encodeCall(IStaking.rewardsDistribution, ()), "rewardsDistribution", tag);
        require(IStaking(C.s).rewardsToken() == address(C.rwd) && IStaking(C.s).stakingToken() == address(C.stk), string.concat(tag, ": token getters differ"));
        uint256 sum;
        for (uint256 i; i <= who.length; i++) {
            address u = i == who.length ? address(0) : who[i];
            _eq(abi.encodeCall(IStaking.balanceOf, (u)), "balanceOf", tag);
            _eq(abi.encodeCall(IStaking.earned, (u)), "earned", tag);
            _eq(abi.encodeCall(IStaking.rewards, (u)), "rewards", tag);
            _eq(abi.encodeCall(IStaking.userRewardPerTokenPaid, (u)), "userRewardPerTokenPaid", tag);
            require(R.stk.balanceOf(u) == C.stk.balanceOf(u) && R.rwd.balanceOf(u) == C.rwd.balanceOf(u), string.concat(tag, ": a user's tokens differ"));
            sum += IStaking(C.s).balanceOf(u);
        }
        require(R.rwd.balanceOf(R.s) == C.rwd.balanceOf(C.s), string.concat(tag, ": reward tokens held differ"));
        // money adds up
        require(sum == IStaking(C.s).totalSupply(), string.concat(tag, ": stakes don't match the total"));
        require(C.stk.balanceOf(C.s) == sum, string.concat(tag, ": staked tokens held don't match the total"));
    }

    function _step() internal {
        address u = who[_next(who.length)];
        uint256 k = _next(100);
        IStaking r = IStaking(R.s);
        if (k < 22) {
            uint256 room = CAP - r.totalSupply(); if (room > maxStake) room = maxStake;
            uint256 a = _next(25) == 0 ? 0 : _amt(room);
            bytes memory d = abi.encodeCall(IStaking.stake, (a)); _both(u, d, d, "stake");
        } else if (k < 38) {
            uint256 b = r.balanceOf(u);
            uint256 j = _next(12);
            uint256 a = j == 0 ? 0 : j == 1 ? b + 1 : j == 2 ? b : _amt(b);
            bytes memory d = abi.encodeCall(IStaking.withdraw, (a)); _both(u, d, d, "withdraw");
        } else if (k < 50) { bytes memory d = abi.encodeCall(IStaking.getReward, ()); _both(u, d, d, "getReward");
        } else if (k < 58) { bytes memory d = abi.encodeCall(IStaking.exit, ()); _both(u, d, d, "exit");
        } else if (k < 68) { _notify();
        } else if (k < 86) { _warp();
        } else if (k < 89) { bytes memory d = abi.encodeCall(IStaking.setPaused, (_next(3) == 0)); _both(_admin(), d, d, "setPaused");
        } else if (k < 93) {
            uint256 dur = _dur();
            bytes memory d = abi.encodeCall(IStaking.setRewardsDuration, (dur)); _both(_admin(), d, d, "setRewardsDuration");
        } else if (k < 95) { _recover();
        } else if (k < 96) {
            address n = _next(3) == 0 ? who[_next(4)] : dist;
            bytes memory d = abi.encodeCall(IStaking.setRewardsDistribution, (n)); _both(_admin(), d, d, "setRewardsDistribution");
        } else if (k < 98) {
            bytes memory d = abi.encodeCall(IStaking.nominateNewOwner, (_next(2) == 0 ? owner : u)); _both(_admin(), d, d, "nominateNewOwner");
        } else { address n = r.nominatedOwner(); bytes memory d = abi.encodeCall(IStaking.acceptOwnership, ()); _both(_next(4) == 0 || n == address(0) ? u : n, d, d, "acceptOwnership"); }
    }
    function _dur() internal returns (uint256) { uint256 j = _next(4); return j == 0 ? 1 days : j == 1 ? 1825 days : 1 days + _next(j == 2 ? 30 days : 1824 days); }
    function _admin() internal returns (address) { return _next(5) == 0 ? who[_next(4)] : IStaking(R.s).owner(); }
    function _notify() internal {
        uint256 room = CAP - notified; if (room > maxReward) room = maxReward;
        uint256 a = _next(20) == 0 ? 0 : _amt(room);
        if (block.timestamp + IStaking(R.s).rewardsDuration() > END) return;
        if (funded || _next(2) == 0) { R.rwd.mint(R.s, a); C.rwd.mint(C.s, a); }
        address d_ = IStaking(R.s).rewardsDistribution();
        bytes memory d = abi.encodeCall(IStaking.notifyRewardAmount, (a));
        if (_both(_next(8) == 0 ? _admin() : d_, d, d, "notifyRewardAmount")) notified += a;
    }
    function _recover() internal {
        uint256 j = _next(4); uint256 a = _next(400);
        address tr = j == 0 ? address(R.stk) : j == 1 ? address(R.rwd) : address(R.stray);
        _both(_admin(), abi.encodeCall(IStaking.recoverERC20, (tr, a)), abi.encodeCall(IStaking.recoverERC20, (_swap(tr), a)), "recoverERC20");
    }
    function _warp() internal {
        uint256 pf = IStaking(R.s).periodFinish(); uint256 j = _next(10); uint256 t;
        if (j == 0 && pf > block.timestamp) t = pf;                 // exactly at the end
        else if (j == 1 && pf > block.timestamp) t = pf + 1;
        else if (j == 2) t = block.timestamp + 1;
        else t = block.timestamp + _next(maxWarp);
        if (t > END) return;
        vm.warp(t); _compare("time passes");
    }

    function testFuzz_random_sequence(uint256 seed) public {
        _setup(seed);
        for (uint256 i; i < 60; i++) _step();
    }
    /// Pushed to the edges of the range stated in the prompt.
    function testFuzz_edges(uint256 seed) public {
        _setup(seed);
        maxStake = CAP; maxReward = CAP; funded = true; maxWarp = 900 days;
        address a = who[0];
        bytes memory d = abi.encodeCall(IStaking.setRewardsDuration, (_next(2) == 0 ? 1 days : 1825 days)); _both(owner, d, d, "setRewardsDuration");
        d = abi.encodeCall(IStaking.stake, (1)); _both(a, d, d, "stake 1 wei");
        uint256 rw = _next(2) == 0 ? CAP : CAP / 2;
        if (block.timestamp + IStaking(R.s).rewardsDuration() <= END) {
            R.rwd.mint(R.s, rw); C.rwd.mint(C.s, rw);
            d = abi.encodeCall(IStaking.notifyRewardAmount, (rw)); if (_both(dist, d, d, "notify the most rewards")) notified += rw;
        }
        uint256 pf = IStaking(R.s).periodFinish();
        if (pf > block.timestamp) { vm.warp(block.timestamp + (_next(2) == 0 ? pf - block.timestamp : _next(pf - block.timestamp))); _compare("time passes"); }
        if (_next(2) == 0) { d = abi.encodeCall(IStaking.stake, (CAP - 1)); _both(_next(2) == 0 ? a : who[1], d, d, "stake up to the most"); }
        for (uint256 i; i < 25; i++) _step();
        for (uint256 i; i < 4; i++) { d = abi.encodeCall(IStaking.exit, ()); _both(who[i], d, d, "everyone exits"); }
    }
    /// Amounts around where compact storage layouts run out of room and switch to wider ones.
    function testFuzz_layout_switch(uint256 seed) public {
        _setup(seed);
        uint256 k = _next(6); maxStake = k == 0 ? 1e20 : k == 1 ? 1e21 : k == 2 ? 5e21 : k == 3 ? 1e23 : k == 4 ? 1e25 : 3e26;
        k = _next(5); maxReward = k == 0 ? 1e22 : k == 1 ? 1e23 : k == 2 ? 3e24 : k == 3 ? 1e26 : CAP;
        funded = true;
        for (uint256 i; i < 60; i++) _step();
    }
    /// Total stakes of exactly 2^n - 1, 2^n and 2^n + 1 wei, reached by staking up and by withdrawing down, with rewards running.
    function test_exact_powers_of_two_small() public { _powers(0, 50, 70); }
    function test_exact_powers_of_two_large() public { _powers(1, 70, 90); }
    function _powers(uint256 part, uint256 from, uint256 to) internal {
        _setup(part + 1); funded = true; // never set the clock back: a contract may rely on time only moving forward
        bytes memory d;
        R.rwd.mint(R.s, 7e23); C.rwd.mint(C.s, 7e23);
        d = abi.encodeCall(IStaking.notifyRewardAmount, (7e23)); _both(dist, d, d, "powers notify");
        for (uint256 n = from; n < to; n++) {
            for (uint256 j; j < 3; j++) {
                uint256 want = (uint256(1) << n) + j - 1; if (want > CAP) break;
                uint256 have = IStaking(R.s).totalSupply();
                vm.warp(block.timestamp + 600);
                if (want > have) { d = abi.encodeCall(IStaking.stake, (want - have)); _both(who[(n + part) % 2], d, d, "stake to a power of two"); }
                if (j == 1) { // away and back down to it
                    d = abi.encodeCall(IStaking.stake, (5)); _both(who[0], d, d, "stake past a power of two");
                    d = abi.encodeCall(IStaking.withdraw, (5)); _both(who[0], d, d, "withdraw to a power of two");
                }
                if (j == 1) { d = abi.encodeCall(IStaking.getReward, ()); _both(who[1], d, d, "claim at a power of two"); }
            }
        }
        for (uint256 i; i < 2; i++) { d = abi.encodeCall(IStaking.exit, ()); _both(who[i], d, d, "exit after powers of two"); }
    }
    /// The gas script's own steps, people and amounts, at each pool size: nothing may be skipped just for the script.
    function test_gas_script_steps() public {
        _scriptSteps(100 ether, 100_000 ether);
        _scriptSteps(100_000 ether, 1_000_000 ether);
        _scriptSteps(100_000_000 ether, 10_000_000 ether);
    }
    function _scriptSteps(uint256 unit, uint256 rewards) internal {
        owner = address(0xA11CE); dist = address(0xD157);
        who = [address(0x1001), address(0x1002), address(0x1003), address(0x1004)];
        vm.warp(1766300000);
        R = _world("REF"); C = _world("CAND");
        bytes memory d;
        R.rwd.mint(R.s, rewards); C.rwd.mint(C.s, rewards);
        d = abi.encodeCall(IStaking.notifyRewardAmount, (rewards)); _both(dist, d, d, "gas script notify");
        d = abi.encodeCall(IStaking.stake, (unit)); _both(who[0], d, d, "gas script stake"); _both(who[1], d, d, "gas script stake");
        skip(1 days); _both(who[2], d, d, "gas script stake");
        d = abi.encodeCall(IStaking.stake, (unit / 2)); skip(1 hours); _both(who[2], d, d, "gas script stake again");
        d = abi.encodeCall(IStaking.withdraw, (unit * 3 / 10)); skip(1 hours); _both(who[2], d, d, "gas script withdraw");
        d = abi.encodeCall(IStaking.getReward, ()); skip(1 hours); _both(who[2], d, d, "gas script claim");
        d = abi.encodeCall(IStaking.exit, ()); skip(1 hours); _both(who[2], d, d, "gas script exit");
    }
}
