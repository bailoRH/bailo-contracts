// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice EIP-1167 minimal proxies: every bond is a small copy that forwards to one body. A copy has no owner and cannot be
///         pointed at another body.
library Clones {
    error CloneFailed();

    function cloneDeterministic(address implementation, bytes32 salt) internal returns (address instance) {
        assembly ("memory-safe") {
            mstore(0x00, or(shr(0xe8, shl(0x60, implementation)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, implementation), 0x5af43d82803e903d91602b57fd5bf3))
            instance := create2(0, 0x09, 0x37, salt)
        }
        if (instance == address(0)) revert CloneFailed();
    }
}
