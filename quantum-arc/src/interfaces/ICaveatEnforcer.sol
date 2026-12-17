// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ICaveatEnforcer
/// @notice Exact MetaMask Delegation Framework v1.3.0 caveat enforcer interface
///         verified against Arc Mainnet bytecode (0xdb9B1e94B5b69Df7e401DDbedE43491141047dB3).
///         Selectors:
///           beforeAllHook: 0x414c3e33
///           beforeHook:    0xa145832a
///           afterHook:     0xd3eddcc5
///           afterAllHook:  0xed463367
interface ICaveatEnforcer {
    function beforeAllHook(
        bytes calldata _terms,
        bytes calldata _args,
        bytes32 _mode,
        bytes calldata _executionCalldata,
        bytes32 _delegationHash,
        address _delegator,
        address _redeemer
    ) external;

    function beforeHook(
        bytes calldata _terms,
        bytes calldata _args,
        bytes32 _mode,
        bytes calldata _executionCalldata,
        bytes32 _delegationHash,
        address _delegator,
        address _redeemer
    ) external;

    function afterHook(
        bytes calldata _terms,
        bytes calldata _args,
        bytes32 _mode,
        bytes calldata _executionCalldata,
        bytes32 _delegationHash,
        address _delegator,
        address _redeemer
    ) external;

    function afterAllHook(
        bytes calldata _terms,
        bytes calldata _args,
        bytes32 _mode,
        bytes calldata _executionCalldata,
        bytes32 _delegationHash,
        address _delegator,
        address _redeemer
    ) external;
}
