// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH20} from "../../src/TimeLockMerkleDropH20.sol";

/// @notice Test-only subclass that swaps the Merkle root for one whose leaves the test knows.
///         Every other constant and all logic are inherited unchanged. Not part of the launch.
contract TimeLockMerkleDropH20Harness is TimeLockMerkleDropH20 {
    bytes32 private immutable _testRoot;

    constructor(bytes32 testRoot) {
        _testRoot = testRoot;
    }

    function _root() internal view override returns (bytes32) {
        return _testRoot;
    }
}
