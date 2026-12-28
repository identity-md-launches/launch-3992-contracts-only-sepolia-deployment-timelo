// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";
import {TimeLockMerkleDropH20Harness} from "./harness/TimeLockMerkleDropH20Harness.sol";
import {KnownDropTree} from "./utils/KnownDropTree.sol";
import {TimeLockMerkleDropH20Handler} from "./handlers/TimeLockMerkleDropH20Handler.sol";
import {RecordingSweepReceiver} from "./utils/SweepActors.sol";

/// @notice Stateful, multi-actor checks of the vault with an independent ghost ledger.
/// @dev The harness changes only the root, so the handler can make claims that succeed.
/// forge-config: default.invariant.runs = 256
/// forge-config: default.invariant.depth = 128
contract TimeLockMerkleDropH20InvariantTest is Test {
    uint64 internal constant UNLOCK = 1_798_722_000;
    uint64 internal constant EXPIRY = 1_798_808_400;
    bytes32 internal constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;

    TimeLockMerkleDropH20 internal drop;
    TimeLockMerkleDropH20Handler internal handler;

    function setUp() public {
        vm.warp(UNLOCK - 2);
        drop = new TimeLockMerkleDropH20Harness(KnownDropTree.root());
        handler = new TimeLockMerkleDropH20Handler(drop);
        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = handler.deposit.selector;
        selectors[1] = handler.forceDeposit.selector;
        selectors[2] = handler.claimValid.selector;
        selectors[3] = handler.claimInvalid.selector;
        selectors[4] = handler.advanceTime.selector;
        selectors[5] = handler.sweepOwner.selector;
        selectors[6] = handler.sweepUnauthorized.selector;
        selectors[7] = handler.sweepInvalidRecipient.selector;
        selectors[8] = handler.nominateOwner.selector;
        selectors[9] = handler.acceptOwner.selector;
        selectors[10] = handler.renounce.selector;
        // Weight actual successful claim attempts alongside the time/ownership transitions.
        selectors[11] = handler.claimValid.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    function invariant_everyWeiIsEitherInTheVaultOrAtTheIntendedRecipient() public view {
        assertEq(address(drop).balance + handler.totalSwept(), handler.totalDeposited(), "ETH conservation");
        uint256 paid;
        for (uint256 i; i < 2; ++i) {
            RecordingSweepReceiver recipient = handler.recipients(i);
            assertEq(address(recipient).balance, handler.expectedReceived(i), "wrong payment destination/amount");
            assertEq(recipient.received(), handler.expectedReceived(i), "recipient callback did not run");
            paid += address(recipient).balance;
        }
        assertEq(paid, handler.totalSwept());
        assertEq(address(handler.rejectingRecipient()).balance, 0, "rejected transfers roll back");
    }

    function invariant_bitmapRecordsAndCountAgreeWithSuccessfulCalls() public view {
        uint256 counted;
        for (uint256 i; i < 18; ++i) {
            uint256 index = handler.indices(i);
            (bool expectedClaimed, address expectedClaimant, uint64 expectedTime, bytes32 expectedLeaf) =
                handler.expectedClaims(index);
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
            assertEq(drop.isClaimed(index), expectedClaimed, "independent indices must not alias");
            assertEq(claimant, expectedClaimant, "record must keep its original claimant");
            assertEq(claimedAt, expectedTime, "record must keep its original time");
            assertEq(leaf, expectedLeaf, "record must keep its original leaf");
            if (expectedClaimed) {
                ++counted;
                assertGe(claimedAt, UNLOCK);
                assertLt(claimedAt, EXPIRY);
            }
        }
        assertEq(drop.claimCount(), counted);
        assertEq(drop.claimCount(), handler.expectedClaimCount());
        assertEq(drop.claimCount(), handler.successfulClaims());
    }

    function invariant_successAndRevertPathsMatchTheSpecification() public view {
        assertFalse(handler.violated(), "handler observed unexpected success, revert, return data or ETH change");
        assertEq(drop.owner(), handler.expectedOwner());
        assertEq(drop.pendingOwner(), handler.expectedPendingOwner());
        assertNotEq(drop.owner(), address(0), "the only ETH exit must always have an owner");
    }

    function invariant_windowNeverReopensAndMetadataIsConstant() public view {
        assertEq(drop.DROP_HOUR(), 20);
        assertEq(drop.UNLOCK_AT(), UNLOCK);
        assertEq(drop.EXPIRES_AT(), EXPIRY);
        assertEq(drop.MERKLE_ROOT(), ROOT);
        assertEq(drop.symbol(), "TLMD20");
        assertEq(drop.totalSupply(), 0);
        assertEq(block.timestamp, handler.lastTimestamp());
        assertEq(drop.isWindowOpen(), block.timestamp >= UNLOCK && block.timestamp < EXPIRY);
        if (handler.expired()) assertFalse(drop.isWindowOpen());
        if (block.timestamp < EXPIRY) assertEq(handler.totalSwept(), 0, "no ETH leaves before expiry");
    }

    /// @dev Proves the handler can reach both successful and failing operations. This is separate
    ///      from invariants: an arbitrary random sequence need not contain every action.
    function test_handlerExercisesClaimsSweepsFailuresAndOwnershipChanges() public {
        handler.deposit(3 ether, 0);
        handler.claimValid(4, 0); // too early
        handler.sweepOwner(0); // too early
        handler.advanceTime(2, 0); // exactly UNLOCK
        handler.claimValid(4, 0); // index 255
        handler.claimInvalid(4, 1, 0); // duplicate precedes proof
        handler.claimInvalid(5, 1, 0); // zero leaf
        handler.claimInvalid(5, 1, 1); // another leaf's proof
        handler.claimInvalid(5, 1, 2); // real leaf, empty proof
        handler.claimInvalid(5, 1, 3); // root as leaf, empty proof
        handler.claimValid(5, 1); // index 256
        handler.advanceTime(3, 0); // EXPIRY - 1
        handler.claimValid(17, 2); // maximum index
        handler.sweepOwner(1); // still too early
        handler.advanceTime(4, 0); // exactly EXPIRY
        handler.claimValid(0, 0); // expired
        handler.sweepUnauthorized(0, 0);
        handler.sweepInvalidRecipient(0); // zero address
        handler.sweepInvalidRecipient(1); // the vault itself
        handler.sweepInvalidRecipient(2); // refuses ETH
        handler.sweepOwner(0);
        handler.sweepOwner(0); // empty
        handler.forceDeposit(1);
        handler.nominateOwner(1, true);
        handler.acceptOwner(0, true);
        handler.sweepOwner(1);
        handler.deposit(2, 2);
        handler.nominateOwner(2, true);
        handler.renounce(true); // refused, and must not clear the nomination
        handler.renounce(false);
        handler.sweepOwner(0); // later deposits are still recoverable

        assertEq(handler.successfulClaims(), 3);
        assertEq(handler.rejectedClaims(), 7);
        assertEq(handler.successfulSweeps(), 3);
        assertEq(handler.rejectedSweeps(), 7);
        assertEq(handler.rejectedRenounces(), 2);
        assertEq(handler.handovers(), 1);
        assertEq(handler.ordinaryDeposits(), 2);
        assertEq(handler.forcedDeposits(), 1);
        invariant_everyWeiIsEitherInTheVaultOrAtTheIntendedRecipient();
        invariant_bitmapRecordsAndCountAgreeWithSuccessfulCalls();
        invariant_successAndRevertPathsMatchTheSpecification();
        invariant_windowNeverReopensAndMetadataIsConstant();
    }
}
