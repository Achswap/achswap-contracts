// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

contract Create2Factory {
    event Deployed(address indexed deployed, bytes32 indexed salt);

    function deploy(bytes32 salt, bytes calldata creationCode) external payable returns (address deployed) {
        bytes memory code = creationCode;
        assembly ("memory-safe") {
            deployed := create2(callvalue(), add(code, 0x20), mload(code), salt)
        }
        require(deployed != address(0), "CREATE2_FAILED");
        emit Deployed(deployed, salt);
    }

    function computeAddress(bytes32 salt, bytes32 initCodeHash) external view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))));
    }
}
