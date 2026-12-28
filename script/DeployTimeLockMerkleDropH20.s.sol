// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH20} from "../src/TimeLockMerkleDropH20.sol";

/// @notice Reference deployment for review and local rehearsal. The production launch is performed by
///         the IdentityMD factory from the built bytecode; this script is never run by a worker and
///         reads no environment. It exists so the zero-argument deployment can be exercised directly
///         from tests.
contract DeployTimeLockMerkleDropH20 is Script {
    /// @notice Deploys the vault. There is nothing to configure: every parameter is a constant.
    function deploy() public returns (TimeLockMerkleDropH20 drop) {
        drop = new TimeLockMerkleDropH20();
    }

    /// @notice Broadcast entry point for a manual rehearsal (`forge script ... --broadcast`).
    function run() external returns (TimeLockMerkleDropH20 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }
}
