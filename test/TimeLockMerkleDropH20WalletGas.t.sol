// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";
import {TimeLockMerkleDropH20Harness} from "./harness/TimeLockMerkleDropH20Harness.sol";
import {KnownDropTree} from "./utils/KnownDropTree.sol";
import {WalletGas} from "./utils/WalletGas.sol";
import {RecordingSweepReceiver, RefundingSweepOwner} from "./utils/SweepActors.sol";

/// @notice Wallet-estimate gas and generous gas must produce the same outcomes and logs.
/// @dev The harness changes only the root, so that claims with a real, non-empty proof can succeed.
contract TimeLockMerkleDropH20WalletGasTest is WalletGas {
    TimeLockMerkleDropH20 internal drop;
    address internal owner;
    address internal claimant;
    bytes32 internal validLeaf;
    bytes32[] internal validProof;

    function setUp() public {
        drop = new TimeLockMerkleDropH20Harness(KnownDropTree.root());
        validLeaf = KnownDropTree.leaf(0);
        validProof = KnownDropTree.proof(0);
        owner = drop.owner();
        claimant = makeAddr("wallet-gas-claimant");
    }

    function test_walletGasSweepToEOA() public {
        _fundAndExpire();
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(claimant))));
        assertEq(address(drop).balance, 1 ether, "helper restores funded starting state");
        assertEq(claimant.balance, 0);
    }

    function test_walletGasSweepToStorageWritingReceiver() public {
        RecordingSweepReceiver receiver = new RecordingSweepReceiver();
        _fundAndExpire();
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(receiver)))));
        vm.prank(owner);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(receiver.received(), 1 ether);
        assertEq(receiver.calls(), 1);
        assertEq(address(drop).balance, 0);
    }

    function test_walletGasSweepWithRefundAndCaughtReentry() public {
        RecordingSweepReceiver sink = new RecordingSweepReceiver();
        RefundingSweepOwner receiver = new RefundingSweepOwner(drop, payable(address(sink)));
        vm.prank(owner);
        drop.transferOwnership(address(receiver));
        receiver.acceptOwnership();
        _fundAndExpire();
        assertSameAtWalletGas(
            address(receiver), address(drop), abi.encodeCall(drop.sweepAfterExpiry, (payable(address(receiver))))
        );
        assertEq(receiver.callbacks(), 0);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_walletGasFirstClaim() public {
        vm.warp(drop.UNLOCK_AT());
        assertSameAtWalletGas(claimant, address(drop), abi.encodeCall(drop.claim, (255, validLeaf, validProof)));
        assertFalse(drop.isClaimed(255));
        assertEq(drop.claimCount(), 0);
    }

    function test_walletGasClaimInExistingBitmapWord() public {
        vm.warp(drop.UNLOCK_AT());
        drop.claim(254, validLeaf, validProof);
        assertSameAtWalletGas(claimant, address(drop), abi.encodeCall(drop.claim, (255, validLeaf, validProof)));
        assertTrue(drop.isClaimed(254));
        assertFalse(drop.isClaimed(255));
        assertEq(drop.claimCount(), 1);
    }

    function test_walletGasClaimInNewBitmapWord() public {
        vm.warp(drop.EXPIRES_AT() - 1);
        drop.claim(255, validLeaf, validProof);
        assertSameAtWalletGas(claimant, address(drop), abi.encodeCall(drop.claim, (256, validLeaf, validProof)));
        assertFalse(drop.isClaimed(256));
        assertEq(drop.claimCount(), 1);
    }

    function _fundAndExpire() internal {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        vm.warp(drop.EXPIRES_AT());
    }
}
