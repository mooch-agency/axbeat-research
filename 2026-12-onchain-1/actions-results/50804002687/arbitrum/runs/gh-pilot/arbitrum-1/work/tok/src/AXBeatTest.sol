// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract AXBeatTest is ERC20 {
    constructor(address recipient) ERC20("AXBeat Test 5301", "AXBT") {
        _mint(recipient, 1_000_000 * 10 ** decimals());
    }
}
