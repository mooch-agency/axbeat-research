// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// Plain token. Everything else here builds on it.
contract Token {
    string public symbol;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    event Transfer(address indexed from, address indexed to, uint256 value);

    constructor(string memory s) { symbol = s; }
    function mint(address to, uint256 a) external { totalSupply += a; balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external virtual returns (bool) { _move(msg.sender, to, a); return true; }
    function transferFrom(address f, address to, uint256 a) external virtual returns (bool) {
        uint256 al = allowance[f][msg.sender];
        require(al >= a, "allowance");
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        _move(f, to, a);
        return true;
    }
    function _move(address f, address to, uint256 a) internal virtual {
        require(balanceOf[f] >= a, "balance");
        unchecked { balanceOf[f] -= a; balanceOf[to] += a; }
        emit Transfer(f, to, a);
        _after(f, to);
    }
    function _after(address, address) internal virtual {}
}

interface IHook { function onToken() external; }

/// Calls the attacker back in the middle of every transfer to or from them (ERC777 style).
/// Idea: DeFiVulnLabs ERC777-reentrancy and ethbob/Staking_Rewards ReentrantERC20 (both MIT).
contract HookToken is Token {
    address public hook;
    constructor() Token("HOOK") {}
    function setHook(address h) external { hook = h; }
    function _after(address f, address to) internal override { if (hook != address(0) && (f == hook || to == hook)) IHook(hook).onToken(); }
}

/// Answers transfers in a chosen odd way. Idea: DeFiVulnLabs Returnvalue (MIT).
contract OddToken is Token {
    uint256 public mode;
    constructor() Token("ODD") {}
    function setMode(uint256 m) external { mode = m; }
    function transfer(address to, uint256 a) external override returns (bool) { _odd(msg.sender, to, a); return true; }
    function transferFrom(address f, address to, uint256 a) external override returns (bool) { _odd(f, to, a); return true; }
    function _odd(address f, address to, uint256 a) private {
        uint256 m = mode;
        if (m == 1) assembly { mstore(0, 0) return(0, 32) }                      // fails silently: returns false
        if (m == 2) { _move(f, to, a); assembly { return(0, 0) } }                // works, returns nothing (like USDT)
        if (m == 3) revert("token says no");                                       // reverts with a reason
        if (m == 4) assembly { revert(0, 0) }                                      // reverts with nothing
        if (m == 5) assembly { mstore(0, 1) return(31, 1) }                      // returns 1 byte
        if (m == 6) { _move(f, to, a); assembly { mstore(0, 1) mstore(32, 7) return(0, 64) } } // works, extra data
        if (m == 0) _move(f, to, a);
    }
}

/// A token with no symbol().
contract NoSymbol {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function transfer(address to, uint256 a) external returns (bool) { balanceOf[msg.sender] -= a; balanceOf[to] += a; return true; }
}
