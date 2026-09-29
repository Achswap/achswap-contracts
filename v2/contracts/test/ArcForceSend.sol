pragma solidity =0.5.16;

// Test helper. Pushes its whole native balance to `to` via SELFDESTRUCT, which
// credits `to` without executing any of its code. On Arc that native credit is
// also visible through the 0x3600 ERC-20 interface (balanceOf), so it is the
// canonical way a *non-payable* contract such as a pair receives unsolicited USDC.
contract ArcForceSend {
    constructor(address payable to) public payable {
        selfdestruct(to);
    }
}
