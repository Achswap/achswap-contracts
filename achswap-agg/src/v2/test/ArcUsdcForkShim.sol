// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {MockArcUsdc} from "../../mocks/MockArcNative.sol";

/// @dev Fork testing only. Emulates ERC20 balance movement without Arc's 0x1800
///      native-transfer precompile while preserving the original implementation's
///      read-only compliance interface used by live Arc assets such as WETH.
contract ArcUsdcForkShim is MockArcUsdc {
    address private immutable originalImplementation;
    constructor(address implementation) { originalImplementation = implementation; }
    // Hardhat also lacks Arc's 0x1800...01 blacklist precompile. This fixture
    // models non-blacklisted test accounts only; real policy runs in public eth_call.
    function isBlacklisted(address) external pure returns (bool) { return false; }
    fallback() external {
        address target = originalImplementation;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), target, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok case 0 { revert(0, returndatasize()) } default { return(0, returndatasize()) }
        }
    }
}
