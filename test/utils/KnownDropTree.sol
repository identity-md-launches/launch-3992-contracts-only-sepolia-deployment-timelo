// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Merkle} from "./Merkle.sol";

/// @notice Small public tree for claim tests. The production leaves were not supplied, and the vault
///         refuses empty proofs, so successful claims need the root-only test harness and this tree.
/// @dev Five leaves: an odd leaf is carried up twice, so proofs have different, always nonzero, lengths.
library KnownDropTree {
    uint256 internal constant COUNT = 5;

    function leaves() internal pure returns (bytes32[] memory out) {
        out = new bytes32[](COUNT);
        for (uint256 i; i < COUNT; ++i) {
            out[i] = keccak256(bytes.concat(keccak256(abi.encode("known-drop-leaf", i))));
        }
    }

    function root() internal pure returns (bytes32) {
        return Merkle.root(leaves());
    }

    function leaf(uint256 i) internal pure returns (bytes32) {
        return leaves()[i];
    }

    function proof(uint256 i) internal pure returns (bytes32[] memory) {
        return Merkle.proof(leaves(), i);
    }
}
