// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

contract Guestbook {
    string public constant BOOK_ID = "__CODE__";
    struct Entry { address from; string text; }
    Entry[] public entries;

    event Signed(address indexed from, string text);

    function sign(string calldata text) external {
        entries.push(Entry(msg.sender, text));
        emit Signed(msg.sender, text);
    }

    function count() external view returns (uint256) {
        return entries.length;
    }
}
