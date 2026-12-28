// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";

/// @notice Minimal Merkle tree builder for tests. Pairs adjacent nodes with OpenZeppelin's
///         commutative keccak256; an odd node at any level is carried up unchanged. Proofs
///         built here verify with `MerkleProof.verify`.
library Merkle {
    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        require(leaves.length > 0, "Merkle: empty");
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            level = _nextLevel(level);
        }
        return level[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory out) {
        require(index < leaves.length, "Merkle: index");
        // Worst case depth is ceil(log2(n)); 256 is a safe upper bound for the scratch buffer.
        bytes32[] memory scratch = new bytes32[](256);
        uint256 depth;
        bytes32[] memory level = leaves;
        uint256 pos = index;
        while (level.length > 1) {
            uint256 sibling = pos ^ 1;
            if (sibling < level.length) {
                scratch[depth++] = level[sibling];
            }
            level = _nextLevel(level);
            pos >>= 1;
        }
        out = new bytes32[](depth);
        for (uint256 i; i < depth; ++i) {
            out[i] = scratch[i];
        }
    }

    function _nextLevel(bytes32[] memory level) private pure returns (bytes32[] memory next) {
        uint256 n = level.length;
        next = new bytes32[]((n + 1) / 2);
        for (uint256 i; i < n; i += 2) {
            if (i + 1 < n) {
                next[i / 2] = Hashes.commutativeKeccak256(level[i], level[i + 1]);
            } else {
                next[i / 2] = level[i];
            }
        }
    }
}
