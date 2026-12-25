// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice One lock per contract, kept in transient storage: it costs almost nothing and clears itself
///         at the end of the transaction.
abstract contract Guard {
    error Reentered();

    modifier lock() {
        assembly ("memory-safe") {
            if tload(0) {
                mstore(0x00, 0xb5dfd9e5) // Reentered()
                revert(0x1c, 0x04)
            }
            tstore(0, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(0, 0)
        }
    }

    function _locked() internal view returns (bool on) {
        assembly ("memory-safe") {
            on := tload(0)
        }
    }
}
